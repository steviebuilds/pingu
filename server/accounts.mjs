// Claude account pool (accounts.json), cooling state (state/accounts.json), the plan gauge
// (state/usage-limits.json) and moving session transcripts between config dirs so `--resume` works on
// another account.
import { appendFileSync, closeSync, constants, cpSync, existsSync, fstatSync, mkdirSync, openSync, readFileSync, readSync, renameSync, statSync, writeFileSync } from 'node:fs';
import { homedir } from 'node:os';
import { dirname, join } from 'node:path';

export const expandHome = (path) => String(path).replace(/^~(?=$|\/)/, homedir());

const readJson = (file, fallback) => {
  try {
    return JSON.parse(readFileSync(file, 'utf8'));
  } catch {
    return fallback;
  }
};

export const loadAccounts = (dataDir) => readJson(join(dataDir, 'accounts.json'), { pool: [], cooldownMinutes: 60 });
export const readCooling = (stateDir) => readJson(join(stateDir, 'accounts.json'), {});

// A 1-year `claude setup-token` token (scope user:inference) that the CLI prefers over .credentials.json. Its expiry is not
// stored anywhere, so CREATED is ours. The file is read fresh on every call, so writing or deleting it takes effect on the next
// run. The token value is returned only to the code that hands it to the CLI: never logged, never in an error or API response.
export const defaultTokenDir = () => join(homedir(), '.config', 'pingu', 'claude-tokens');
export const TOKEN_RE = /^sk-ant-oat[A-Za-z0-9_-]{20,500}$/;
const tokenNotes = new Set();
const tokenNoteOnce = (key, text) => {
  if (tokenNotes.has(key)) return;
  tokenNotes.add(key);
  console.log(`pingu: ${text}`);
};

// { token, createdAt (ms) } for the account, or null (no file, unreadable, garbled, or readable by group/others: all ignored
// with one log line per account and reason, never the content). null means the seat runs on its normal login.
export function tokenFor(account, config = {}) {
  const name = String(account?.name ?? '');
  if (!/^[A-Za-z0-9][A-Za-z0-9._-]*$/.test(name)) return null;
  const file = join(config.tokenDir ?? defaultTokenDir(), `${name}.env`);
  let fd;
  try {
    fd = openSync(file, constants.O_RDONLY | constants.O_NONBLOCK); // non-blocking: a FIFO put there cannot hang a run; it is not a regular file, so ignored below
  } catch {
    tokenNotes.delete(`${name}:perm`); // gone: a later bad file is news again
    return null;
  }
  try {
    const st = fstatSync(fd);
    if (!st.isFile()) return null;
    if (st.mode & 0o077) {
      tokenNoteOnce(`${name}:perm`, `token file for ${name} ignored: it is readable by group or others (chmod 600 it, or save a new token for ${name})`);
      return null;
    }
    if (st.size > 4096) {
      tokenNoteOnce(`${name}:bad`, `token file for ${name} ignored: unexpected size`);
      return null;
    }
    const values = {};
    for (const line of readFileSync(fd, 'utf8').split('\n')) {
      const m = line.match(/^(CREATED|CLAUDE_CODE_OAUTH_TOKEN)=(.*)$/);
      if (m) values[m[1]] = m[2].trim();
    }
    const createdAt = Date.parse(values.CREATED ?? '');
    if (!TOKEN_RE.test(values.CLAUDE_CODE_OAUTH_TOKEN ?? '') || !Number.isFinite(createdAt)) {
      tokenNoteOnce(`${name}:bad`, `token file for ${name} ignored: it is missing a valid CREATED or token line`);
      return null;
    }
    tokenNotes.delete(`${name}:bad`);
    return { token: values.CLAUDE_CODE_OAUTH_TOKEN, createdAt };
  } catch {
    tokenNoteOnce(`${name}:bad`, `token file for ${name} ignored: unreadable`);
    return null;
  } finally {
    closeSync(fd);
  }
}

// Accounts this bot may use now, in order of preference.
export function usableAccounts({ accounts, cooling, bot, now = new Date() }) {
  const today = now.toISOString().slice(0, 10);
  return (accounts.pool ?? []).filter(
    (a) =>
      a.enabled !== false &&
      !(a.switchBy && today >= a.switchBy) &&
      !(cooling[a.name]?.coolingUntil && new Date(cooling[a.name].coolingUntil) > now) &&
      !(Array.isArray(a.onlyFor) && !a.onlyFor.includes(bot)),
  );
}

export const GAUGE_SKIP = 0.9; // accounts at or over this in any live window go to the back of the queue
const isMap = (v) => Boolean(v) && typeof v === 'object' && !Array.isArray(v);
export const readGauge = (stateDir) => {
  const gauge = readJson(join(stateDir, 'usage-limits.json'), {});
  return isMap(gauge) ? gauge : {};
};
const WINDOW_SPAN = { five_hour: 5 * 3600_000, seven_day: 7 * 24 * 3600_000 };

const epochIso = (s) => {
  const n = Number(s);
  return Number.isFinite(n) && n > 0 ? new Date(n * 1000).toISOString() : null;
};

export function gaugeWindows(info) {
  const out = {};
  for (const [window, v] of Object.entries(info?.unifiedWindows ?? {})) {
    const utilization = v?.utilization;
    if (/^[\w-]{1,40}$/.test(window) && typeof utilization === 'number' && Number.isFinite(utilization)) out[window] = { utilization, resetsAt: epochIso(v.resetsAt) };
  }
  if (info?.status === 'rejected' && /^[\w-]{1,40}$/.test(String(info.rateLimitType ?? ''))) {
    out[info.rateLimitType] = { utilization: 1, resetsAt: epochIso(info.resetsAt) };
  }
  return out;
}

export const HISTORY_FILE = 'usage-history.jsonl';
const HISTORY_GAP_MS = 10 * 60_000;
const HISTORY_KEEP_MS = 60 * 86400_000;
const historyLast = new Map(); // `${dir}|${account}|${window}` -> {t, utilization, resetsAt}
const historyPruned = new Map(); // dir -> ms of the last prune check
const readHistory = (file) => {
  try {
    return readFileSync(file, 'utf8').split('\n').flatMap((l) => { try { return l ? [JSON.parse(l)] : []; } catch { return []; } });
  } catch { return []; }
};
export function appendHistory(stateDir, name, windows, now = new Date()) {
  const file = join(stateDir, HISTORY_FILE);
  const t = now.getTime();
  if (!historyPruned.has(stateDir)) {
    for (const r of readHistory(file)) historyLast.set(`${stateDir}|${r.account}|${r.window}`, { t: Date.parse(r.t), utilization: r.utilization, resetsAt: r.resetsAt });
    historyPruned.set(stateDir, 0);
  }
  const lines = [];
  for (const [window, v] of Object.entries(windows)) {
    const key = `${stateDir}|${name}|${window}`;
    const last = historyLast.get(key);
    if (last && last.utilization === v.utilization && last.resetsAt === v.resetsAt) continue;
    const crossed = last && last.resetsAt === v.resetsAt && [0.8, 1].some((x) => last.utilization < x && v.utilization >= x);
    if (last && !crossed && last.resetsAt === v.resetsAt && t - last.t < HISTORY_GAP_MS) continue;
    historyLast.set(key, { t, utilization: v.utilization, resetsAt: v.resetsAt });
    lines.push(JSON.stringify({ t: now.toISOString(), account: name, window, utilization: v.utilization, resetsAt: v.resetsAt }));
  }
  if (lines.length) appendFileSync(file, `${lines.join('\n')}\n`);
  if (t - historyPruned.get(stateDir) > 86400_000) {
    historyPruned.set(stateDir, t);
    const all = readHistory(file);
    const kept = all.filter((r) => Date.parse(r.t) >= t - HISTORY_KEEP_MS);
    if (kept.length < all.length) {
      writeFileSync(`${file}.tmp`, kept.map((r) => `${JSON.stringify(r)}\n`).join(''));
      renameSync(`${file}.tmp`, file);
    }
  }
}

// Merges one event's windows into the gauge file. Keeps other accounts' entries and windows.
export function recordGauge(stateDir, name, info, now = new Date()) {
  const windows = gaugeWindows(info);
  if (!Object.keys(windows).length) return false;
  const file = join(stateDir, 'usage-limits.json');
  const gauge = readGauge(stateDir);
  const entry = isMap(gauge[name]) ? gauge[name] : {};
  for (const [window, v] of Object.entries(windows)) entry[window] = { ...v, seenAt: now.toISOString() };
  gauge[name] = entry;
  mkdirSync(stateDir, { recursive: true });
  writeFileSync(`${file}.tmp`, `${JSON.stringify(gauge, null, 2)}\n`);
  renameSync(`${file}.tmp`, file);
  try { appendHistory(stateDir, name, windows, now); } catch { /* history is best effort */ }
  return true;
}

// An account's load: its highest utilisation over the windows that haven't reset yet (0 when unknown).
// A window without a valid reset time counts only until one window length (7 days if unknown) after
// it was seen, so a bad entry can't hide an account for ever.
export function accountLoad(entry, now = new Date()) {
  let load = 0;
  for (const [window, v] of Object.entries(isMap(entry) ? entry : {})) {
    if (!isMap(v) || typeof v.utilization !== 'number' || !Number.isFinite(v.utilization)) continue;
    const reset = Date.parse(v.resetsAt);
    const until = Number.isFinite(reset) ? reset : Date.parse(v.seenAt) + (WINDOW_SPAN[window] ?? WINDOW_SPAN.seven_day);
    if (!(until > now.getTime())) continue;
    load = Math.max(load, v.utilization);
  }
  return load;
}

export function orderAccounts({ accounts, gauge = {}, now = new Date(), sticky = null, skipAt = GAUGE_SKIP }) {
  const tiers = new Map();
  accounts.forEach((a, i) => {
    const key = a.group ? `group:${a.group}` : `name:${a.name}`;
    if (!tiers.has(key)) tiers.set(key, []);
    tiers.get(key).push({ a, i, load: accountLoad(isMap(gauge) ? gauge[a.name] : undefined, now) });
  });
  const open = (s) => s.a.switchBy || s.load < skipAt;
  const byLoad = (x, y) => x.load - y.load || x.i - y.i;
  const ready = [...tiers.values()].map((t) => t.filter(open).sort(byLoad).map((s) => s.a));
  const full = [...tiers.values()].flatMap((t) => t.filter((s) => !open(s)).sort(byLoad).map((s) => s.a));
  const first = ready.find((t) => t.length);
  const at = first && sticky ? first.findIndex((a) => a.name === sticky) : -1;
  if (at > 0) first.unshift(...first.splice(at, 1));
  return [...ready.flat(), ...full];
}

const writeCooling = (stateDir, cooling) => {
  const file = join(stateDir, 'accounts.json');
  mkdirSync(stateDir, { recursive: true });
  writeFileSync(`${file}.tmp`, `${JSON.stringify(cooling, null, 2)}\n`);
  renameSync(`${file}.tmp`, file);
};

// Records that an account is cooling. Keeps other entries (the Chief of Staff edits this file too).
export function coolAccount(stateDir, name, until, reason) {
  const cooling = readCooling(stateDir);
  cooling[name] = { coolingUntil: until.toISOString(), reason: String(reason).slice(0, 200) };
  writeCooling(stateDir, cooling);
}

// A dead login (the Claude login expired or was revoked) is benched with `login: true` and `since`, the time of the
// first failure (kept while it stays dead, so a re-bench never moves it). coolingUntil is only the 24 h fallback: the
// probe (POST /api/accounts/probe) extends it while the login is still dead and clears the entry once it works.
export const LOGIN_BENCH_MS = 24 * 3600_000;
export function benchLogin(stateDir, name, errorText, now = new Date()) {
  const cooling = readCooling(stateDir);
  const old = cooling[name];
  const since = old?.login === true && Number.isFinite(Date.parse(old.since)) ? old.since : now.toISOString();
  cooling[name] = {
    coolingUntil: new Date(now.getTime() + LOGIN_BENCH_MS).toISOString(),
    reason: `login expired: ${errorText || 'authentication failed'}`.slice(0, 200),
    login: true,
    since,
  };
  writeCooling(stateDir, cooling);
  return { since, coolingUntil: cooling[name].coolingUntil };
}

// The accounts whose entry is a login bench, in file order.
export const loginBenched = (cooling) => Object.entries(cooling ?? {}).filter(([, e]) => e && e.login === true).map(([name]) => name);

// Keeps a login bench alive for another 24 h (the probe still fails). false when the account has no login bench.
export function extendLoginBench(stateDir, name, now = new Date()) {
  const cooling = readCooling(stateDir);
  if (cooling[name]?.login !== true) return false;
  cooling[name] = { ...cooling[name], coolingUntil: new Date(now.getTime() + LOGIN_BENCH_MS).toISOString() };
  writeCooling(stateDir, cooling);
  return true;
}

// Removes an account's login bench (never a usage-limit entry). false when there was none.
export function clearLoginBench(stateDir, name) {
  const cooling = readCooling(stateDir);
  if (cooling[name]?.login !== true) return false;
  delete cooling[name];
  writeCooling(stateDir, cooling);
  return true;
}

// True when no account in the pool can run any bot: every enabled one (before its switchBy date) is benched or cooling.
export function everyAccountBenched({ accounts, cooling, now = new Date() }) {
  const today = now.toISOString().slice(0, 10);
  const live = (accounts.pool ?? []).filter((a) => a.enabled !== false && !(a.switchBy && today >= a.switchBy));
  return live.length > 0 && live.every((a) => cooling[a.name]?.coolingUntil && new Date(cooling[a.name].coolingUntil) > now);
}

// Claude keeps each conversation at <config dir>/projects/<cwd, non-alphanumerics as dashes>/<id>.jsonl,
// plus an optional <id>/ folder (subagent transcripts, saved tool output).
export const projectDir = (configDir, cwd) => join(configDir, 'projects', cwd.replace(/[^a-zA-Z0-9]/g, '-'));
export const transcriptPath = (configDir, cwd, sessionId) => join(projectDir(configDir, cwd), `${sessionId}.jsonl`);

// Copies the transcript when the destination is missing or older. Returns true if the
// destination has a transcript afterwards.
export function copyTranscript(fromDir, toDir, cwd, sessionId) {
  const from = transcriptPath(fromDir, cwd, sessionId);
  const to = transcriptPath(toDir, cwd, sessionId);
  if (fromDir !== toDir && existsSync(from) && (!existsSync(to) || statSync(from).mtimeMs > statSync(to).mtimeMs)) {
    mkdirSync(dirname(to), { recursive: true });
    cpSync(from, to);
    const folder = join(projectDir(fromDir, cwd), sessionId);
    if (existsSync(folder)) cpSync(folder, join(projectDir(toDir, cwd), sessionId), { recursive: true });
  }
  return existsSync(to);
}

// The context the session's last model call carried (input + cache read + cache write, the main conversation only)
// and when that call was made, from the transcript's last `tail` bytes. A compact boundary after it counts as its
// post-compact size. { tokens: 0, at: 0 } when there is no transcript or no call in the tail.
export function transcriptContext(file, tail = 2_000_000) {
  let text = '';
  try {
    const fd = openSync(file, 'r');
    try {
      const size = statSync(file).size;
      const buf = Buffer.alloc(Math.min(size, tail));
      readSync(fd, buf, 0, buf.length, size - buf.length);
      text = buf.toString('utf8');
    } finally {
      closeSync(fd);
    }
  } catch {
    return { tokens: 0, at: 0 };
  }
  const lines = text.split('\n');
  for (let i = lines.length - 1; i >= 0; i--) {
    let e;
    try {
      e = JSON.parse(lines[i]);
    } catch {
      continue; // the cut-off first line, or a line still being written
    }
    if (e.isSidechain) continue;
    if (e.type === 'system' && e.subtype === 'compact_boundary') {
      const m = e.compactMetadata ?? {};
      return { tokens: m.postTokens ?? 0, at: Date.parse(e.timestamp) || 0 };
    }
    const u = e.type === 'assistant' && e.message?.model !== '<synthetic>' ? e.message?.usage : null;
    if (u) return { tokens: (u.input_tokens ?? 0) + (u.cache_read_input_tokens ?? 0) + (u.cache_creation_input_tokens ?? 0), at: Date.parse(e.timestamp) || 0 };
  }
  return { tokens: 0, at: 0 };
}

const LIMIT = /usage limit|hit your (?:[a-z]+ )?limit|limit reached|out of extra usage|rate[ _-]?limit|too many requests/i;

// True when a failed run was caused by the account running out of usage.
export function isUsageLimit({ errorText = '', apiStatus, rejected }) {
  return Boolean(rejected) || apiStatus === 429 || LIMIT.test(errorText);
}

// The account's login is dead ("Failed to authenticate: OAuth session expired and could not be refreshed", 401, a
// revoked token). Only the CLI's own wording counts (the real text is "Failed to authenticate: OAuth session expired and
// could not be refreshed"); an MCP server's "failed to authenticate" or a tool's "token could not be refreshed" does not. The callers
// pass text only from an error result or a failed process, never a normal reply. Retrying on the same account can't help: it is benched and the run moves on, like a usage limit.
const AUTH = /oauth (?:session|token) (?:has )?expired|oauth token (?:has been )?revoked|^\s*(?:api error: \d+ )?failed to authenticate\b.*(?:401|oauth|authentication_error)|authentication_error|invalid api key|please run \/login/im;
export function isAuthFailure({ errorText = '', apiStatus }) {
  return apiStatus === 401 || AUTH.test(errorText);
}

// "You've hit your session limit · resets 9pm (UTC)": the CLI's limit text.
export const isLimitText = (text) => LIMIT.test(String(text ?? ''));

export function parseLimitReset(text, now = Date.now()) {
  const m = String(text ?? '').match(/resets\s+(\d{1,2})(?::(\d{2}))?\s*([ap]m)\s*\(([A-Za-z_]+(?:\/[A-Za-z_]+)*)\)/i);
  if (!m) return null;
  let hour = Number(m[1]) % 12;
  if (m[3].toLowerCase() === 'pm') hour += 12;
  const minute = Number(m[2] ?? 0);
  if (Number(m[1]) > 12 || minute > 59) return null;
  const zone = /^(utc|gmt)$/i.test(m[4]) ? 'UTC' : m[4];
  let format;
  try {
    format = new Intl.DateTimeFormat('en-GB', { timeZone: zone, hour: '2-digit', minute: '2-digit', hour12: false });
  } catch {
    return null;
  }
  const want = `${String(hour).padStart(2, '0')}:${String(minute).padStart(2, '0')}`;
  const start = Math.ceil((now + 1) / 60_000) * 60_000;
  for (let t = start; t <= start + 24 * 3600_000; t += 60_000) {
    if (format.format(new Date(t)) === want) return Math.floor(t / 1000);
  }
  return null;
}

// Reset time from the CLI (epoch seconds), if it's believable; otherwise now + cooldown.
export function coolingUntil({ resetsAt, cooldownMinutes = 60, now = Date.now() }) {
  const reset = Number(resetsAt) * 1000;
  if (reset > now && reset < now + 8 * 24 * 3600_000) return new Date(reset);
  return new Date(now + cooldownMinutes * 60_000);
}
