import { spawn } from 'node:child_process';
import { mkdirSync, readFileSync, renameSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { benchLogin, clearLoginBench, everyAccountBenched, expandHome, extendLoginBench, loadAccounts, loginBenched, readCooling, tokenFor, usableAccounts } from './accounts.mjs';
import { cleanEnv, startClaude } from './claude.mjs';
import { DEFAULT_LEAD_BOT, identity } from './config.mjs';
import { ownerTime } from './stall.mjs';

const log = (...args) => console.log('pingu:', ...args);
const PROBE_TIMEOUT_MS = 90_000;
const EMPTY = () => ({ threadId: null, accounts: {}, allBenchedNoted: false, expiring: {} });
const DAY_MS = 86_400_000;
const LAST_WARNING_DAYS = 2;
const CHECK_MS = 3_600_000;

export const fixCommand = (method = 'login', sshHost = identity().sshHost, configDir = '~/.claude') =>
  method === 'token' ? `ssh -t ${sshHost} 'CLAUDE_CONFIG_DIR=$(mktemp -d) claude setup-token'` : `ssh -t ${sshHost} 'CLAUDE_CONFIG_DIR=${configDir} claude /login'`;
const APP_HINT = 'Or tap Re-sign-in on the banner in the Pingu app.';
const FLOW_MS = 10 * 60_000; // an in-app re-sign-in is killed after this
const URL_WAIT_MS = 30_000;
const EXIT_WAIT_MS = 60_000;
const OAUTH_URL = /^https:\/\/(?:[\w-]+\.)*(?:claude\.com|claude\.ai|anthropic\.com)\//;

// A login flow's error carries the HTTP status the route sends.
export class LoginError extends Error {
  constructor(status, message) {
    super(message);
    this.status = status;
  }
}

// The authorize URL in the CLI's pty output: inside an OSC 8 hyperlink (ESC ] 8 ; ; url BEL), or plain text once escapes are stripped.
export function findAuthUrl(output) {
  const osc = /\x1b\]8;[^;\x07\x1b]*;(https:\/\/[^\x07\x1b]+)(?:\x07|\x1b\\)/g;
  for (const m of output.matchAll(osc)) if (OAUTH_URL.test(m[1])) return m[1].trim();
  const plain = output.replace(/\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)/g, ' ').replace(/\x1b\[[0-9;?]*[ -/]*[@-~]/g, '');
  const m = plain.match(/https:\/\/\S+/);
  return m && OAUTH_URL.test(m[0]) ? m[0] : null;
}
const shellQuote = (text) => `'${String(text).replace(/'/g, `'\\''`)}'`;

export function ownerWhen(date, now = new Date(), where) {
  const zone = where?.tz ? where : identity();
  const day = (d) => {
    try {
      return new Intl.DateTimeFormat('en-GB', { timeZone: zone.tz, weekday: 'short', day: 'numeric', month: 'short' }).format(d);
    } catch {
      return new Intl.DateTimeFormat('en-GB', { timeZone: 'UTC', weekday: 'short', day: 'numeric', month: 'short' }).format(d);
    }
  };
  const then = new Date(date);
  return day(then) === day(now) ? ownerTime(then, zone) : `${day(then)}, ${ownerTime(then, zone)}`;
}

export class LoginAlerts {
  // createThread({ bot, text, title, source }) and postNote(thread, { text, alert?, resolve?, title? }) come from app.mjs
  // (the same code as POST /api/threads and POST /api/threads/:id/notes).
  constructor({ config, store, bus, createThread, postNote }) {
    Object.assign(this, { config, store, bus, createThread, postNote });
    this.flows = new Map(); // account name -> in-app re-sign-in flow
    this.expiry = new Map(); // account name -> refreshTokenExpiresAt (ms) as last read, or null (login seats only)
    this.lastAt = new Map(); // account name -> the effective expiry (token or login) as of the last check, to notice a renewal
    this.file = join(config.stateDir, 'login-alerts.json');
  }

  load() {
    let state;
    try {
      state = JSON.parse(readFileSync(this.file, 'utf8'));
    } catch {
      state = null;
    }
    if (!state || typeof state !== 'object') state = EMPTY();
    if (!state.accounts || typeof state.accounts !== 'object') state.accounts = {};
    if (!state.expiring || typeof state.expiring !== 'object') state.expiring = {};
    if (state.threadId && !this.store.getThread(state.threadId)) Object.assign(state, EMPTY());
    return state;
  }

  save(state) {
    mkdirSync(this.config.stateDir, { recursive: true });
    writeFileSync(`${this.file}.tmp`, `${JSON.stringify(state, null, 2)}\n`);
    renameSync(`${this.file}.tmp`, this.file);
  }

  accountsFile() {
    return loadAccounts(this.config.dataDir);
  }

  label(name) {
    const email = this.accountsFile().pool?.find((a) => a.name === name)?.email;
    return email ? `${name} (${email})` : name;
  }

  title(names) {
    return `🚨 CLAUDE LOGIN EXPIRED: ${names.join(', ')}`.slice(0, 200);
  }

  // The thread's title follows what is open: dead logins first, else the ones about to expire.
  titleFor(state) {
    const dead = Object.keys(state.accounts);
    return dead.length ? this.title(dead) : `🚨 CLAUDE LOGIN EXPIRING: ${Object.keys(state.expiring).join(', ')}`.slice(0, 200);
  }

  // Benches a dead login and alerts once per account per outage. `next`: the account the run moves to, if the caller knows.
  bench(name, errorText, { next } = {}) {
    const bench = benchLogin(this.config.stateDir, name, errorText);
    log(`account ${name} login expired; benched until ${bench.coolingUntil}`);
    try {
      this.alert(name, bench.since, next);
    } catch (error) {
      log(`login alert for ${name} failed: ${error.message}`); // never let the alert stop the run
    }
    this.emitLogins();
    return bench;
  }

  // The first usable account (pool order) that isn't `name`, or null.
  firstUsable(except) {
    const accounts = this.accountsFile();
    return usableAccounts({ accounts, cooling: readCooling(this.config.stateDir), bot: null }).find((a) => a.name !== except)?.name ?? null;
  }

  email(name) {
    return this.accountsFile().pool?.find((a) => a.name === name)?.email ?? null;
  }

  // 'token' when the seat has a usable setup-token file (read fresh), else 'login'.
  methodOf(name) {
    const account = this.accountsFile().pool?.find((a) => a.name === name);
    return account && tokenFor(account, this.config) ? 'token' : 'login';
  }

  configDirOf(name) {
    return this.accountsFile().pool?.find((a) => a.name === name)?.configDir ?? '~/.claude';
  }

  fix(name) {
    return fixCommand(this.methodOf(name), this.config.sshHost, this.configDirOf(name));
  }

  tokenHint(names) {
    const tokens = names.filter((n) => this.methodOf(n) === 'token');
    return tokens.length ? `Then save the token it prints as ${tokens.map((n) => `${n}.env`).join(', ')} in ${this.config.tokenDir} (docs/ACCOUNTS.md).\n\n` : '';
  }

  fixes(names) {
    return names.map((n) => `${this.label(n)}:\n\n\`\`\`\n${this.fix(n)}\n\`\`\``).join('\n\n');
  }

  // The Re-sign-in hint is only true for seats on their login: a setup-token seat is fixed by the command alone.
  appHint(names) {
    return names.some((n) => this.methodOf(n) === 'login') ? `${APP_HINT}\n\n` : '';
  }

  allBenched() {
    return everyAccountBenched({ accounts: this.accountsFile(), cooling: readCooling(this.config.stateDir) });
  }

  // Posts an alert note (pushes), opening the outage's thread first when there is none.
  post(state, { text, title }) {
    if (!state.threadId) {
      const thread = this.createThread({ bot: this.config.leadBot ?? DEFAULT_LEAD_BOT, text: '', title, source: 'heartbeat' });
      state.threadId = thread.id;
    }
    this.postNote(this.store.getThread(state.threadId), { text, alert: true, title });
  }

  alert(name, since, next) {
    const state = this.load();
    if (state.accounts[name]?.alertedAt) return; // one alert per account per outage, not per failed run or re-bench
    const cooling = readCooling(this.config.stateDir);
    const dead = loginBenched(cooling);
    const all = this.allBenched();
    const target = next ?? this.firstUsable(name);
    const parts = [`${this.methodOf(name) === 'token' ? 'Claude setup-token rejected or expired' : 'Claude login expired'}: ${this.label(name)}, since ${ownerWhen(since, undefined, this.config)}.`];
    if (all) {
      parts.push('Every Claude account is benched: no bot can run until one is fixed.', `Fix it from your laptop, one command per account:\n\n${this.fixes(dead)}`);
      state.allBenchedNoted = true;
    } else {
      parts.push(target ? `Runs have moved to ${target}.` : 'No other account is free right now.', `Fix it from your laptop:\n\n\`\`\`\n${this.fix(name)}\n\`\`\``);
    }
    const hint = this.tokenHint(all ? dead : [name]).trim();
    parts.push(...(hint ? [hint] : []), ...(this.appHint(all ? dead : [name]) ? [APP_HINT] : []), 'Pingu clears the bench by itself within the hour once the login works.');
    const added = [];
    const mark = (n, at) => {
      if (state.accounts[n]) return;
      state.accounts[n] = { since: at, alertedAt: new Date().toISOString() };
      added.push(n);
    };
    mark(name, since);
    const hadExpiring = state.expiring[name];
    delete state.expiring[name]; // dead now: the expired alert covers it
    if (all) for (const other of dead) mark(other, cooling[other].since ?? since); // (this note carries every fix command)
    try {
      this.post(state, { text: parts.join('\n\n'), title: this.titleFor(state) });
    } catch (error) {
      // Not alerted after all: keep a thread that was just created, but let the next failure try again.
      for (const n of added) delete state.accounts[n];
      if (hadExpiring) state.expiring[name] = hadExpiring;
      state.allBenchedNoted = false;
      this.save(state);
      throw error;
    }
    this.save(state);
  }

  // A run found no usable account while a login bench is part of the reason: says so once per outage.
  // Returns true when the pool is empty because of a dead login (the caller fails its run quietly then).
  noteAllBenched() {
    const cooling = readCooling(this.config.stateDir);
    const dead = loginBenched(cooling);
    if (!dead.length || !this.allBenched()) return false;
    const state = this.load();
    if (!state.allBenchedNoted) {
      const added = [];
      for (const name of dead) if (!state.accounts[name]) {
        state.accounts[name] = { since: cooling[name].since, alertedAt: new Date().toISOString() };
        added.push(name);
      }
      try {
        this.post(state, {
          text: `Every Claude account is benched: no bot can run until one is fixed.\n\nFix it from your laptop, one command per account:\n\n${this.fixes(dead)}\n\n${this.tokenHint(dead)}${this.appHint(dead)}Pingu clears the bench by itself within the hour once a login works.`,
          title: this.titleFor(state),
        });
      } catch (error) {
        for (const name of added) delete state.accounts[name];
        this.save(state);
        throw error;
      }
      state.allBenchedNoted = true;
      this.save(state);
    }
    return true;
  }

  // Where the alert thread is, for the failed run's error text.
  threadId() {
    return this.load().threadId;
  }

  // One tiny real call on the account's own config dir. `claude auth status` says loggedIn even when the session is
  // dead, so it is never used. Passes on exit 0 and a result that is not an error.
  async probe(account) {
    const cwd = join(tmpdir(), 'pingu-titles'); // outside the repo: the CLI finds no AGENTS.md to load
    mkdirSync(cwd, { recursive: true });
    const handle = startClaude({
      bin: this.config.probeBin ?? this.config.claudeBin,
      args: ['-p', 'say ok', '--model', this.config.probeModel ?? 'haiku', '--output-format', 'json', '--no-session-persistence', '--strict-mcp-config', '--tools', '', '--disable-slash-commands'],
      cwd,
      env: cleanEnv(process.env, { CLAUDE_CONFIG_DIR: expandHome(account.configDir), CLAUDE_CODE_DISABLE_CLAUDE_MDS: '1', CLAUDE_CODE_DISABLE_AUTO_MEMORY: '1' }),
      oauthToken: tokenFor(account, this.config)?.token, // a setup-token seat probes with its token: a new token passes at once
      prompt: null, // stdin from /dev/null
      timeoutMs: this.config.probeTimeoutMs ?? PROBE_TIMEOUT_MS,
    });
    const res = await handle.done;
    if (res.timedOut) return { ok: false, detail: 'timed out' };
    const r = res.result;
    if (res.code === 0 && r && !r.is_error) return { ok: true, detail: 'ok' };
    return { ok: false, detail: String(r?.result || res.stderr || `exit ${res.code}`).split('\n')[0].slice(0, 200) };
  }

  // Probes one account and applies the result to its bench: a pass clears it (quiet "Fixed" note), a fail keeps it 24 h more.
  async probeOne(account) {
    let result;
    try {
      result = await this.probe(account);
    } catch (error) {
      result = { ok: false, detail: error.message };
    }
    if (result.ok) {
      if (clearLoginBench(this.config.stateDir, account.name)) this.fixed(account.name);
    } else if (extendLoginBench(this.config.stateDir, account.name)) {
      log(`login probe: ${account.name} still dead; bench extended 24 h`);
    }
    return result;
  }

  // Probes the given accounts (default: every login-benched one), one after another. A pass removes the login bench and
  // posts the quiet "Fixed" note; a fail keeps the bench for another 24 h. Returns [{ name, ok, detail }].
  async probeAccounts(names) {
    const pool = this.accountsFile().pool ?? [];
    const targets = names?.length ? names : loginBenched(readCooling(this.config.stateDir));
    const out = [];
    for (const name of targets) {
      const account = pool.find((a) => a.name === name);
      if (!account) {
        out.push({ name, ok: false, detail: 'unknown account' });
        continue;
      }
      const result = await this.probeOne(account);
      out.push({ name, ...result });
    }
    return out;
  }

  // The account logs in again: a quiet note, and the last one closes the outage (needsYou cleared, no push).
  fixed(name, { expiring = false, dropped = false } = {}) {
    log(expiring ? `login ${name}: renewed` : `login probe: ${name} works again; bench cleared`);
    this.dropFlow(name);
    // A fresh login wrote a new expiry: read it now, or the old (past) one lists the account as expiring until the hourly
    // check. As there, a setup-token seat's login expiry isn't read: effective() reads its token file fresh anyway.
    const account = dropped ? null : this.accountsFile().pool?.find((a) => a.name === name);
    if (account) this.expiry.set(name, tokenFor(account, this.config) ? null : this.readExpiry(account));
    const state = this.load();
    const had = Boolean(state.accounts[name]);
    const hadExpiring = Boolean(state.expiring[name]);
    delete state.accounts[name];
    state.allBenchedNoted = false;
    const remaining = loginBenched(readCooling(this.config.stateDir));
    delete state.expiring[name];
    const closing = !remaining.length && !Object.keys(state.expiring).length;
    const thread = state.threadId ? this.store.getThread(state.threadId) : null;
    try {
      if (thread && (had || hadExpiring)) {
        const text = dropped ? `Closed: ${name} is no longer in use, so its expiry warning is cancelled.` : expiring ? `Fixed: ${name} ${this.methodOf(name) === 'token' ? 'has a new setup-token' : 'is signed in again'} (expires ${ownerWhen(this.effective(name).at, undefined, this.config)}).` : `Fixed: ${name} logs in again (${ownerWhen(new Date(), undefined, this.config)}).`;
        this.postNote(thread, closing ? { text, resolve: true } : { text, title: this.titleFor(state) });
      }
    } catch (error) {
      log(`login fixed note for ${name} failed: ${error.message}`);
    }
    this.save(closing ? EMPTY() : state);
    this.emitLogins();
  }

  // ---- In-app re-sign-in (POST /api/accounts/:name/login, see API.md) -------------------------------------------------
  // `claude auth login` runs in a pty (script(1)), prints the authorize URL, and waits for the code the sign-in page
  // shows. Nothing from its output, the URL or the code is ever logged; only the state names below. The CLI alone
  // writes the credentials: this server never touches them.

  logins() {
    const cooling = readCooling(this.config.stateDir);
    const state = this.load();
    const iso = (ms) => (Number.isFinite(ms) ? new Date(ms).toISOString() : null);
    const dead = loginBenched(cooling).map((name) => ({
      account: name,
      email: this.email(name),
      kind: 'dead',
      method: this.methodOf(name),
      since: cooling[name].since ?? null,
      expiresAt: iso(this.effective(name).at),
      alertThreadId: state.accounts[name] ? state.threadId : null,
      flow: this.publicFlow(this.flows.get(name)),
    }));
    const deadNames = new Set(dead.map((l) => l.account));
    const expiring = this.expiringNames().filter((name) => !deadNames.has(name)).map((name) => ({
      account: name,
      email: this.email(name),
      kind: 'expiring',
      method: this.methodOf(name),
      since: null,
      expiresAt: iso(this.effective(name).at),
      alertThreadId: state.expiring[name] ? state.threadId : null,
      flow: this.publicFlow(this.flows.get(name)),
    }));
    return [...dead, ...expiring];
  }

  // ---- Expiring logins (part of the same alert thread) ----------------------------------------------------------------

  warnDays() {
    return this.config.loginWarnDays ?? 5;
  }

  // The pool accounts the server may use (enabled, not past their switchBy date).
  liveAccounts(now = new Date()) {
    const today = now.toISOString().slice(0, 10);
    return (this.accountsFile().pool ?? []).filter((a) => a.enabled !== false && !(a.switchBy && today >= a.switchBy));
  }

  // The expiry that counts for a seat: a setup-token seat's token (CREATED + tokenDays, read fresh), else the login's
  // refreshTokenExpiresAt as last read (null until the first check). `days`: the warning thresholds, largest first.
  effective(name) {
    const account = this.accountsFile().pool?.find((a) => a.name === name);
    const t = account && tokenFor(account, this.config);
    if (t) return { at: t.createdAt + (this.config.tokenDays ?? 365) * DAY_MS, method: 'token', days: this.config.tokenWarnDays ?? [30, 14, 3] };
    const at = this.expiry.get(name);
    return { at: Number.isFinite(at) ? at : null, method: 'login', days: [this.warnDays(), LAST_WARNING_DAYS] };
  }

  // The one number this server reads from an account's credentials file: refreshTokenExpiresAt. The rest is dropped on the
  // spot and never logged, stored or returned. Missing, unreadable or not a number: null.
  readExpiry(account) {
    try {
      const value = JSON.parse(readFileSync(join(expandHome(account.configDir), '.credentials.json'), 'utf8'))?.claudeAiOauth?.refreshTokenExpiresAt;
      return typeof value === 'number' && Number.isFinite(value) && value > 0 ? value : null;
    } catch {
      return null;
    }
  }

  // Enabled, not dead, with a known expiry inside the warning window (or already past it), soonest first.
  expiringNames(now = Date.now()) {
    const dead = new Set(loginBenched(readCooling(this.config.stateDir)));
    return this.liveAccounts(new Date(now))
      .filter((a) => !dead.has(a.name))
      .map((a) => ({ name: a.name, ...this.effective(a.name) }))
      .filter((e) => Number.isFinite(e.at) && e.at - now <= Math.max(...e.days) * DAY_MS)
      .sort((x, y) => x.at - y.at)
      .map((e) => e.name);
  }

  // Reads every account's expiry, sends the 5-day and 2-day warnings that are due (each once per account and expiry, kept
  // in the state file so a restart repeats nothing), closes a warning whose login was renewed, and lets a dead account whose
  // expiry moved into the future try a real probe. Never throws.
  async checkExpiry(now = Date.now()) {
    try {
      const before = JSON.stringify(this.logins());
      const accounts = this.liveAccounts(new Date(now));
      const moved = [];
      for (const account of accounts) {
        // A token seat's login expiry is not read at all: the token is what runs use.
        const next = tokenFor(account, this.config) ? null : this.readExpiry(account);
        this.expiry.set(account.name, next);
        const at = this.effective(account.name).at;
        const previous = this.lastAt.get(account.name);
        this.lastAt.set(account.name, at);
        if (at !== null && at > now && at !== previous) moved.push(account);
      }
      for (const name of [...this.expiry.keys()]) if (!accounts.some((a) => a.name === name)) (this.expiry.delete(name), this.lastAt.delete(name));
      // A dead account whose expiry now lies ahead may have been logged in again: the real probe decides.
      const cooling = readCooling(this.config.stateDir);
      for (const account of moved) if (cooling[account.name]?.login === true) await this.probeOne(account);
      this.warnExpiring(now);
      if (JSON.stringify(this.logins()) !== before) this.emitLogins();
    } catch (error) {
      log(`login expiry check failed: ${error.message}`);
    }
  }

  warnExpiring(now = Date.now()) {
    const state = this.load();
    let changed = false;
    // Renewed (expiry moved out of the window): the warning closes with a quiet Fixed note.
    // An account that is disabled, past its switchBy or gone from the pool is not watched any more: its warning closes quietly.
    const live = new Set(this.liveAccounts(new Date(now)).map((a) => a.name));
    for (const name of Object.keys(state.expiring).filter((n) => !live.has(n))) {
      this.fixed(name, { expiring: true, dropped: true });
      changed = true;
    }
    const renewed = Object.keys(this.load().expiring).filter((name) => {
      const { at, days } = this.effective(name);
      return Number.isFinite(at) && at - now > Math.max(...days) * DAY_MS && at !== state.expiring[name].expiresAt;
    });
    for (const name of renewed) {
      this.fixed(name, { expiring: true });
      changed = true;
    }
    const fresh = this.load();
    const due = [];
    for (const name of this.expiringNames(now)) {
      const { at, method, days: thresholds } = this.effective(name);
      let entry = fresh.expiring[name];
      if (!entry || entry.expiresAt !== at) entry = fresh.expiring[name] = { expiresAt: at, method, sent: [] };
      const left = at - now;
      // The smallest crossed threshold not yet sent speaks for every larger one (first seen at 1 day: one note, both marked).
      const crossed = thresholds.filter((t) => left <= t * DAY_MS);
      if (crossed.every((t) => entry.sent.includes(t))) continue;
      entry.sent = [...new Set([...entry.sent, ...crossed])];
      due.push({ name, at, left, method });
      changed = true;
    }
    if (!changed) return;
    this.save(fresh);
    for (const { name, at, left, method } of due) {
      const days = Math.ceil(left / DAY_MS);
      const when = left <= 0 ? 'has expired' : left < DAY_MS ? `expires in ${Math.max(1, Math.round(left / 3_600_000))} hours, ${ownerWhen(at, undefined, this.config)}` : `expires ${ownerWhen(at, undefined, this.config)} (${days} ${days === 1 ? 'day' : 'days'} left)`;
      const token = method === 'token';
      const text = [
        `${token ? 'Claude setup-token expiring' : 'Claude login expiring'}: ${this.label(name)} ${when}.`,
        token ? 'Runs keep working until then. Create a new token before it lapses:' : 'Runs keep working until then. Sign in again before it lapses:',
        `\`\`\`\n${fixCommand(method, this.config.sshHost, this.configDirOf(name))}\n\`\`\``,
        ...(token ? [this.tokenHint([name]).trim()] : [APP_HINT]),
        `Pingu closes this by itself once the ${token ? 'token' : 'login'} is renewed.`,
      ].join('\n\n');
      try {
        this.post(fresh, { text, title: this.titleFor(fresh) });
      } catch (error) {
        log(`login expiry alert for ${name} failed: ${error.message}`);
      }
    }
    this.save(fresh);
  }

  // Hourly, unref'd and model-free: nothing here starts a claude run.
  startWatch() {
    this.stopWatch();
    this.firstCheck = setTimeout(() => this.checkExpiry(), this.config.loginFirstCheckMs ?? 2000);
    this.firstCheck.unref();
    this.watch = setInterval(() => this.checkExpiry(), this.config.loginCheckMs ?? CHECK_MS);
    this.watch.unref();
  }

  stopWatch() {
    clearTimeout(this.firstCheck);
    clearInterval(this.watch);
  }

  publicFlow(flow) {
    return flow ? { state: flow.state, url: flow.url, error: flow.error, startedAt: flow.startedAt, expiresAt: flow.expiresAt } : null;
  }

  emitLogins() {
    try {
      this.bus?.emit('accounts.logins', { logins: this.logins() });
    } catch (error) {
      log(`accounts.logins event failed: ${error.message}`);
    }
  }

  login(name) {
    return this.logins().find((l) => l.account === name);
  }

  poolAccount(name) {
    const account = this.accountsFile().pool?.find((a) => a.name === name);
    if (!account) throw new LoginError(400, `unknown account ${JSON.stringify(String(name)).slice(0, 60)}`);
    return account;
  }

  // The pool account `name` that has a dead login, or a LoginError (400 unknown account, 409 not a dead login).
  deadAccount(name) {
    const account = this.poolAccount(name);
    if (tokenFor(account, this.config)) throw new LoginError(409, 'This seat uses a setup-token; run the fix command');
    if (readCooling(this.config.stateDir)[name]?.login !== true && !this.expiringNames().includes(name)) throw new LoginError(409, `${name} has neither a dead nor an expiring login`);
    return account;
  }

  setFlow(name, flow, state, extra = {}) {
    const { reason, ...fields } = extra;
    Object.assign(flow, { state }, fields);
    log(`login ${name}: ${state}${reason ? ` (${reason})` : ''}`);
    this.emitLogins();
  }

  endProcess(flow) {
    clearTimeout(flow.timer);
    clearTimeout(flow.urlTimer);
    const { child } = flow;
    if (child && child.exitCode === null && child.signalCode === null) {
      try {
        process.kill(-child.pid, 'SIGTERM');
      } catch {}
      const hard = setTimeout(() => {
        try {
          process.kill(-child.pid, 'SIGKILL');
        } catch {}
      }, 3000);
      hard.unref();
    }
  }

  failFlow(name, flow, error, reason) {
    this.endProcess(flow);
    this.setFlow(name, flow, 'failed', { error, url: null, reason });
  }

  // Starts the flow (or returns the one already running) and waits up to 30 s for the URL.
  async startLogin(name) {
    const account = this.deadAccount(name);
    const old = this.flows.get(name);
    if (old && old.state !== 'failed') {
      await old.ready;
      return this.login(name);
    }
    if (old) this.dropFlow(name);
    const flow = { state: 'starting', url: null, error: null, startedAt: new Date().toISOString(), expiresAt: new Date(Date.now() + (this.config.loginFlowMs ?? FLOW_MS)).toISOString(), child: null, output: '', timer: null, urlTimer: null };
    let resolveReady;
    flow.ready = new Promise((r) => (resolveReady = r));
    flow.exited = new Promise((r) => (flow.resolveExit = r));
    this.flows.set(name, flow);
    log(`login ${name}: started`);
    const cmd = [this.config.loginBin ?? this.config.claudeBin, 'auth', 'login', ...(account.email ? ['--email', account.email] : [])].map(shellQuote).join(' ');
    const child = spawn('script', ['-qefc', cmd, '/dev/null'], {
      cwd: tmpdir(),
      detached: true,
      stdio: ['pipe', 'pipe', 'pipe'],
      env: cleanEnv(process.env, { CLAUDE_CONFIG_DIR: expandHome(account.configDir) }),
    });
    flow.child = child;
    child.stdin.on('error', () => {});
    child.stderr.resume();
    child.stdout.setEncoding('utf8');
    child.stdout.on('data', (chunk) => {
      if (flow.state !== 'starting') return;
      flow.output = (flow.output + chunk).slice(-20_000);
      const url = findAuthUrl(flow.output);
      if (!url) return;
      flow.output = '';
      this.setFlow(name, flow, 'waiting-code', { url });
      resolveReady();
    });
    child.on('error', () => {
      flow.resolveExit(-1);
    });
    child.on('close', (code) => {
      flow.resolveExit(code);
      if (flow.state === 'starting') {
        this.failFlow(name, flow, 'The sign-in could not start. Try again.', 'no-url');
        resolveReady();
      }
    });
    flow.urlTimer = setTimeout(() => {
      if (flow.state !== 'starting') return;
      this.failFlow(name, flow, 'The sign-in link did not appear. Try again.', 'no-url');
      resolveReady();
    }, this.config.loginUrlWaitMs ?? URL_WAIT_MS);
    flow.timer = setTimeout(() => {
      if (this.flows.get(name) !== flow) return;
      this.failFlow(name, flow, 'Timed out', 'timeout');
      resolveReady();
    }, this.config.loginFlowMs ?? FLOW_MS);
    flow.timer.unref();
    this.emitLogins();
    await flow.ready;
    return this.login(name);
  }

  // The code from the sign-in page: written to the CLI, then the CLI's exit and the probe decide.
  async submitCode(name, rawCode) {
    this.deadAccount(name);
    const code = typeof rawCode === 'string' ? rawCode.trim() : '';
    if (!code || code.length > 500 || /[\r\n]/.test(code)) throw new LoginError(400, 'code must be a non-empty single line of at most 500 characters');
    const flow = this.flows.get(name);
    if (flow?.state !== 'waiting-code') throw new LoginError(409, `no sign-in is waiting for a code for ${name}`);
    this.setFlow(name, flow, 'verifying');
    flow.child.stdin.write(`${code}\r`);
    let timer;
    const exit = await Promise.race([flow.exited, new Promise((r) => (timer = setTimeout(() => r('timeout'), this.config.loginExitWaitMs ?? EXIT_WAIT_MS)))]);
    clearTimeout(timer);
    // Cancelled or expired while waiting: the flow is gone or already failed.
    if (this.flows.get(name) !== flow || flow.state !== 'verifying') return this.login(name) ?? { account: name, fixed: true };
    if (exit !== 0) {
      this.failFlow(name, flow, exit === 'timeout' ? 'The sign-in did not finish. Start again.' : 'The code was rejected. Start again.', exit === 'timeout' ? 'timeout' : 'rejected');
      return this.login(name);
    }
    clearTimeout(flow.timer);
    const account = this.poolAccount(name);
    const wasDead = readCooling(this.config.stateDir)[name]?.login === true;
    const result = await this.probeOne(account);
    if (!result.ok) {
      if (this.flows.get(name) === flow) this.failFlow(name, flow, 'Signed in, but the account still fails a test call. Start again.', 'probe');
      return this.login(name);
    }
    // An expiring (not dead) account: the sign-in only counts once the refresh token's expiry has moved out of the window.
    if (!wasDead) {
      const next = this.readExpiry(account);
      if (!Number.isFinite(next) || next - Date.now() <= this.warnDays() * DAY_MS) {
        if (this.flows.get(name) === flow) this.failFlow(name, flow, "Signed in, but the login's expiry did not change. Start again.", 'probe');
        return this.login(name);
      }
      this.expiry.set(name, next);
      this.fixed(name, { expiring: true });
      this.emitLogins();
    }
    log(`login ${name}: fixed`);
    return { account: name, email: account.email ?? null, since: null, alertThreadId: null, flow: null, fixed: true };
  }

  // Cancel: kills the process and forgets the flow.
  cancelLogin(name) {
    this.poolAccount(name);
    if (this.flows.has(name)) {
      this.dropFlow(name);
      log(`login ${name}: cancelled`);
      this.emitLogins();
    }
    return { ok: true };
  }

  dropFlow(name) {
    const flow = this.flows.get(name);
    if (!flow) return;
    this.flows.delete(name);
    this.endProcess(flow);
  }

  shutdown() {
    this.stopWatch();
    for (const name of [...this.flows.keys()]) this.dropFlow(name);
  }
}
