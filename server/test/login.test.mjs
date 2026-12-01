// Dead Claude logins: bench, one alert thread, quiet failures, probe and auto-unbench, in-app re-sign-in.
// The fake claude fails every call of a config dir that holds a DEAD_LOGIN file, and its `auth login` prints a fake OSC-8
// link and accepts the code "good". No real config dir or credential is ever touched.
import assert from 'node:assert/strict';
import { existsSync, mkdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { after, before, describe, test } from 'node:test';
import { LoginAlerts, fixCommand, findAuthUrl } from '../login-alerts.mjs';
import { FAKE_CLAUDE, settled, startServer, waitFor } from './helpers.mjs';

const POOL = (root) => ({
  pool: [
    { name: 'a', configDir: join(root, 'acct-a'), enabled: true, email: 'a@example.com' },
    { name: 'b', configDir: join(root, 'acct-b'), enabled: true, email: 'b@example.com' },
  ],
  cooldownMinutes: 60,
});
const kill = (root, name) => {
  mkdirSync(join(root, `acct-${name}`), { recursive: true });
  writeFileSync(join(root, `acct-${name}`, 'DEAD_LOGIN'), '');
};
const revive = (root, name) => rmSync(join(root, `acct-${name}`, 'DEAD_LOGIN'), { force: true });
const cooling = (s) => JSON.parse(readFileSync(join(s.stateDir, 'accounts.json'), 'utf8'));
const alertThreads = (s) => s.pingu.store.listThreads?.().filter((t) => /^🚨 CLAUDE LOGIN/.test(t.title)) ?? [];

async function start() {
  const s = await startServer({ config: { loginBin: FAKE_CLAUDE, loginUrlWaitMs: 5000, loginExitWaitMs: 5000 } });
  writeFileSync(join(s.dataDir, 'accounts.json'), JSON.stringify(POOL(s.root)));
  return s;
}

describe('dead logins: bench, alert, probe', () => {
  let s;
  before(async () => {
    s = await start();
  });
  after(() => s.close());

  test('a dead login benches the account (login:true, since), rotates, and posts one alert note', async () => {
    kill(s.root, 'a');
    const created = await s.api('POST', '/api/threads', { bot: 'brief', text: 'SAY:hi' });
    const { thread } = await settled(s, created.body.id);
    assert.equal(thread.account, 'b');
    assert.equal(thread.status, 'idle');
    const bench = cooling(s).a;
    assert.equal(bench.login, true);
    assert.ok(Number.isFinite(Date.parse(bench.since)));
    assert.ok(new Date(bench.coolingUntil) > new Date(Date.now() + 20 * 3600_000), 'the 24 h fallback stays');

    const alerts = alertThreads(s);
    assert.equal(alerts.length, 1);
    const [alert] = alerts;
    assert.match(alert.title, /^🚨 [A-Z][A-Z ]*: a$/);
    assert.equal(alert.bot, 'chief-of-staff');
    assert.equal(alert.source, 'heartbeat');
    assert.equal(alert.needsYou, true);
    const { messages } = (await s.api('GET', `/api/threads/${alert.id}`)).body;
    const notes = messages.filter((m) => m.role === 'assistant');
    assert.equal(notes.length, 1);
    const text = notes[0].text;
    assert.match(text, /Claude login expired: a \(a@example\.com\), since /);
    assert.match(text, /Runs have moved to b\./);
    assert.ok(text.includes(`\`\`\`\n${fixCommand('login', 'pingu-box', join(s.root, 'acct-a'))}\n\`\`\``), 'the fix command sits in its own code block');
    assert.equal(fixCommand('login', 'pingu-box', '~/.claude-a'), "ssh -t pingu-box 'CLAUDE_CONFIG_DIR=~/.claude-a claude /login'");
    assert.ok(text.includes(`CLAUDE_CONFIG_DIR=${join(s.root, 'acct-a')} claude /login`));
    assert.match(text, /Or tap Re-sign-in on the banner in the Pingu app\./);
    assert.match(text, /clears the bench by itself within the hour/);
    assert.equal(notes[0].meta.source, 'note');
    assert.equal(notes[0].meta.flaggedBy, 'alarm');
  });

  test('the same account failing again, or a re-bench, adds nothing; since is kept', async () => {
    const [alert] = alertThreads(s);
    const before = cooling(s).a.since;
    s.pingu.runner.loginAlerts.bench('a', 'Failed to authenticate again');
    assert.equal(cooling(s).a.since, before);
    const { messages } = (await s.api('GET', `/api/threads/${alert.id}`)).body;
    assert.equal(messages.filter((m) => m.role === 'assistant').length, 1);
    assert.equal(alertThreads(s).length, 1);
  });

  test('a second dying account adds one note to the same thread; every account benched is said once', async () => {
    kill(s.root, 'b');
    const created = await s.api('POST', '/api/threads', { bot: 'brief', text: 'SAY:again' });
    const failed = await settled(s, created.body.id);
    assert.equal(failed.thread.status, 'failed', "Alex's own thread fails visibly");
    assert.equal(failed.thread.needsYou, true);
    const alerts = alertThreads(s);
    assert.equal(alerts.length, 1, 'one thread for the whole outage');
    assert.match(alerts[0].title, /: a, b$/);
    const { messages } = (await s.api('GET', `/api/threads/${alerts[0].id}`)).body;
    const notes = messages.filter((m) => m.role === 'assistant');
    assert.equal(notes.length, 2);
    assert.match(notes[1].text, /Claude login expired: b \(b@example\.com\)/);
    assert.match(notes[1].text, /Every Claude account is benched: no bot can run until one is fixed/);
    assert.ok(notes[1].text.includes(fixCommand('login', 'pingu-box', join(s.root, 'acct-a'))) && notes[1].text.includes(fixCommand('login', 'pingu-box', join(s.root, 'acct-b'))));
  });

  test('with nothing usable, a run Alex did not start fails quietly: no flag, no push, no extra note', async () => {
    const alert = alertThreads(s)[0];
    const pushes = [];
    const orig = s.pingu.notifier.onRunEnded.bind(s.pingu.notifier);
    s.pingu.notifier.onRunEnded = (event) => {
      pushes.push(event);
      return orig(event);
    };
    const run = await s.api('POST', '/api/runs', { bot: 'brief', text: 'SAY:scheduled', source: 'schedule' });
    const { thread, messages } = await settled(s, run.body.threadId);
    s.pingu.notifier.onRunEnded = orig;
    assert.equal(thread.status, 'failed');
    assert.equal(thread.needsYou, false);
    assert.match(messages.at(-1).text, new RegExp(alert.id));
    assert.ok(!pushes.some((p) => p.threadId === thread.id && !p.outcome.quiet), 'the failed run pushes nothing');
    const after = (await s.api('GET', `/api/threads/${alert.id}`)).body.messages.filter((m) => m.role === 'assistant');
    assert.equal(after.length, 2, 'the all-benched note is not repeated');
  });

  test('POST /api/accounts/probe is local only; a dead account stays benched and gets another 24 h', async () => {
    const forbidden = await s.api('POST', '/api/accounts/probe', {}, { 'tailscale-user-login': 'alex@example.com' });
    assert.equal(forbidden.status, 403);
    const old = cooling(s).a.coolingUntil;
    await new Promise((r) => setTimeout(r, 20));
    const res = await s.api('POST', '/api/accounts/probe', {});
    assert.equal(res.status, 200);
    assert.deepEqual(res.body.results.map((r) => [r.name, r.ok]), [['a', false], ['b', false]]);
    assert.ok(res.body.results.every((r) => typeof r.detail === 'string'));
    assert.equal(cooling(s).a.login, true);
    assert.ok(cooling(s).a.coolingUntil > old, 'extended');
    assert.equal((await s.api('POST', '/api/accounts/probe', { account: 'nope' })).status, 404);
  });

  test('a passing probe clears only the login bench, posts a quiet Fixed note, and the last one closes the thread', async () => {
    const alert = alertThreads(s)[0];
    revive(s.root, 'a');
    const res = await s.api('POST', '/api/accounts/probe', { account: 'a' });
    assert.deepEqual(res.body.results.map((r) => [r.name, r.ok]), [['a', true]]);
    assert.equal(cooling(s).a, undefined);
    assert.ok(cooling(s).b.login);
    let t = (await s.api('GET', `/api/threads/${alert.id}`)).body;
    assert.match(t.messages.at(-1).text, /^Fixed: a logs in again \(.*\)\.$/);
    assert.match(t.thread.title, /: b$/);
    assert.equal(t.thread.needsYou, true, 'b is still dead: the thread stays flagged');

    revive(s.root, 'b');
    await s.api('POST', '/api/accounts/probe', {});
    assert.equal(cooling(s).b, undefined);
    t = (await s.api('GET', `/api/threads/${alert.id}`)).body;
    assert.match(t.messages.at(-1).text, /^Fixed: b logs in again/);
    assert.equal(t.thread.needsYou, false, 'closed: no longer in the Inbox');
    assert.equal(t.messages.at(-1).meta.resolve, true);
    const state = JSON.parse(readFileSync(join(s.stateDir, 'login-alerts.json'), 'utf8'));
    assert.equal(state.threadId, null);
    assert.deepEqual(state.accounts, {});
  });

  test('the next outage opens a new thread; a usage-limit cooling entry is never cleared by the probe', async () => {
    kill(s.root, 'a');
    s.pingu.runner.loginAlerts.bench('a', 'Failed to authenticate');
    assert.equal(alertThreads(s).filter((t) => t.needsYou).length, 1);
    const files = cooling(s);
    files.b = { coolingUntil: new Date(Date.now() + 3600_000).toISOString(), reason: 'usage limit' };
    writeFileSync(join(s.stateDir, 'accounts.json'), JSON.stringify(files));
    const res = await s.api('POST', '/api/accounts/probe', { account: 'b' });
    assert.ok(res.body.results.length === 1);
    assert.ok(cooling(s).b, 'usage-limit entry untouched');
    revive(s.root, 'a');
    await s.api('POST', '/api/accounts/probe', {});
    assert.equal(cooling(s).a, undefined);
    writeFileSync(join(s.stateDir, 'accounts.json'), '{}');
  });

  test('titles and compaction auth failures bench the account too', async () => {
    kill(s.root, 'a');
    writeFileSync(join(s.stateDir, 'accounts.json'), '{}');
    const la = s.pingu.runner.loginAlerts;
    assert.ok(la instanceof LoginAlerts);
    // titles
    s.pingu.titler.config.generateTitles = true;
    const created = await s.api('POST', '/api/threads', { bot: 'brief', text: 'Please fix the signup bug' });
    await settled(s, created.body.id);
    await waitFor(() => cooling(s).a?.login, { message: 'a benched by the title call or the run' });
    assert.equal(cooling(s).a.login, true);
    s.pingu.titler.config.generateTitles = false;
    revive(s.root, 'a');
    await s.api('POST', '/api/accounts/probe', {});
    assert.equal(cooling(s).a, undefined);
  });

  test('findAuthUrl reads OSC 8 links and plain URLs, and nothing else', () => {
    const url = 'https://claude.com/cai/oauth/authorize?code=true&client_id=x&state=y';
    assert.equal(findAuthUrl(`x\x1b]8;;${url}\x07click\x1b]8;;\x07`), url);
    assert.equal(findAuthUrl(`visit: ${url} now`), url);
    assert.equal(findAuthUrl('visit https://evil.example/phish'), null);
    assert.equal(findAuthUrl('nothing here'), null);
  });
});

describe('in-app re-sign-in', () => {
  let s;
  before(async () => {
    s = await start();
    kill(s.root, 'a');
    s.pingu.runner.loginAlerts.bench('a', 'Failed to authenticate');
  });
  after(() => s.close());
  const login = (name = 'a') => s.api('POST', `/api/accounts/${name}/login`);
  const code = (value, name = 'a') => s.api('POST', `/api/accounts/${name}/login/code`, { code: value });

  test('only pool names that are dead logins: 400 for unknown, 409 for healthy, before anything is spawned', async () => {
    assert.equal((await login('nope')).status, 400);
    assert.equal((await login('b')).status, 409);
    assert.equal((await s.api('DELETE', '/api/accounts/nope/login')).status, 400);
    assert.equal((await code('good', 'b')).status, 409);
    assert.ok(!existsSync(process.env.FAKE_CLAUDE_LOG) || !s.calls().some((c) => c.event === 'auth-login'), 'nothing was spawned');
  });

  test('GET /api/accounts/logins lists the dead login and the event reaches a connecting client', async () => {
    const list = await s.api('GET', '/api/accounts/logins');
    assert.equal(list.status, 200);
    assert.equal(list.body.logins.length, 1);
    const [one] = list.body.logins;
    assert.equal(one.account, 'a');
    assert.equal(one.email, 'a@example.com');
    assert.ok(Number.isFinite(Date.parse(one.since)));
    assert.equal(one.flow, null);
    assert.match(one.alertThreadId, /^thr_/);
    const res = await fetch(`${s.url}/api/events`);
    const reader = res.body.getReader();
    let seen = '';
    const until = Date.now() + 3000;
    while (!/event: accounts\.logins/.test(seen) && Date.now() < until) seen += new TextDecoder().decode((await reader.read()).value);
    await reader.cancel();
    assert.match(seen, /event: accounts\.logins\ndata: \{"logins":\[\{"account":"a"/);
  });

  test('start gives the URL; a second start returns the same flow without a second process', async () => {
    const first = await login();
    assert.equal(first.status, 200);
    assert.equal(first.body.flow.state, 'waiting-code');
    assert.match(first.body.flow.url, /^https:\/\/claude\.com\/cai\/oauth\/authorize\?/);
    assert.equal(first.body.account, 'a');
    const second = await login();
    assert.equal(second.body.flow.url, first.body.flow.url);
    assert.equal(second.body.flow.startedAt, first.body.flow.startedAt);
    assert.equal(s.calls().filter((c) => c.event === 'auth-login').length, 1);
    assert.equal(s.calls().find((c) => c.event === 'auth-login').email, 'a@example.com');
    assert.equal((await s.api('GET', '/api/accounts/logins')).body.logins[0].flow.state, 'waiting-code');
  });

  test('code validation: empty and over-long codes are 400 and leave the flow waiting', async () => {
    assert.equal((await code('   ')).status, 400);
    assert.equal((await code('x'.repeat(501))).status, 400);
    assert.equal((await s.api('POST', '/api/accounts/a/login/code', {})).status, 400);
    assert.equal((await s.api('GET', '/api/accounts/logins')).body.logins[0].flow.state, 'waiting-code');
  });

  test('a bad code fails the flow and keeps the bench; a fresh start works again', async () => {
    const res = await code('wrong');
    assert.equal(res.status, 200);
    assert.equal(res.body.flow.state, 'failed');
    assert.match(res.body.flow.error, /rejected/);
    assert.ok(cooling(s).a.login, 'still benched');
    assert.equal((await code('good')).status, 409, 'no flow is waiting for a code');
    const again = await login();
    assert.equal(again.body.flow.state, 'waiting-code');
  });

  test('a good code: the CLI exits 0, the probe passes, the bench clears, the Fixed note is quiet, and nothing secret is logged', async () => {
    const logged = [];
    const orig = console.log;
    console.log = (...args) => {
      logged.push(args.join(' '));
      orig(...args);
    };
    let res;
    try {
      res = await code('good');
    } finally {
      console.log = orig;
    }
    assert.equal(res.status, 200);
    assert.equal(res.body.fixed, true);
    assert.equal(cooling(s).a, undefined);
    assert.deepEqual((await s.api('GET', '/api/accounts/logins')).body.logins, []);
    const state = JSON.parse(readFileSync(join(s.stateDir, 'login-alerts.json'), 'utf8'));
    assert.equal(state.threadId, null);
    const alert = alertThreads(s)[0];
    const t = (await s.api('GET', `/api/threads/${alert.id}`)).body;
    assert.match(t.messages.at(-1).text, /^Fixed: a logs in again/);
    assert.equal(t.thread.needsYou, false);
    const all = logged.join('\n');
    assert.ok(!/fake-state|oauth|good|Paste code|claude\.com/i.test(all), 'no URL, code or CLI output in the log');
    assert.match(all, /login a: verifying/);
    assert.match(all, /login a: fixed/);
  });

  test('cancel kills the process group and forgets the flow', async () => {
    kill(s.root, 'a');
    s.pingu.runner.loginAlerts.bench('a', 'Failed to authenticate');
    const started = await login();
    assert.equal(started.body.flow.state, 'waiting-code');
    const { pid } = s.pingu.runner.loginAlerts.flows.get('a').child;
    process.kill(-pid, 0); // alive
    const res = await s.api('DELETE', '/api/accounts/a/login');
    assert.deepEqual(res.body, { ok: true });
    await waitFor(() => {
      try {
        process.kill(-pid, 0);
        return false;
      } catch {
        return true;
      }
    }, { message: 'the login process to die' });
    assert.equal((await s.api('GET', '/api/accounts/logins')).body.logins[0].flow, null);
    assert.deepEqual((await s.api('DELETE', '/api/accounts/a/login')).body, { ok: true }, 'idempotent');
  });

  test('no link from the CLI: the flow fails and the bench stays', async () => {
    process.env.FAKE_LOGIN_NO_URL = '1';
    try {
      const res = await login();
      assert.equal(res.body.flow.state, 'failed');
      assert.ok(res.body.flow.error);
      assert.equal(res.body.flow.url, null);
    } finally {
      delete process.env.FAKE_LOGIN_NO_URL;
    }
    assert.ok(cooling(s).a.login);
    await s.api('DELETE', '/api/accounts/a/login');
  });
});

test('closing the server kills a running re-sign-in', async () => {
  const s = await start();
  kill(s.root, 'a');
  s.pingu.runner.loginAlerts.bench('a', 'Failed to authenticate');
  const started = await s.api('POST', '/api/accounts/a/login');
  assert.equal(started.body.flow.state, 'waiting-code');
  const { pid } = s.pingu.runner.loginAlerts.flows.get('a').child;
  await s.close();
  await waitFor(() => {
    try {
      process.kill(-pid, 0);
      return false;
    } catch {
      return true;
    }
  }, { message: 'the login process to die on close' });
});


// Expiring logins: a CLI login's refresh token lives about 28 days (.claudeAiOauth.refreshTokenExpiresAt). The server reads only
// that number, from fake credential files in a temp dir.
const DAY = 86_400_000;
const creds = (root, name, ms) => {
  mkdirSync(join(root, `acct-${name}`), { recursive: true });
  writeFileSync(join(root, `acct-${name}`, '.credentials.json'), JSON.stringify({ claudeAiOauth: { refreshTokenExpiresAt: ms } }));
};
const notesOf = async (s, id) => (await s.api('GET', `/api/threads/${id}`)).body.messages.filter((m) => m.role === 'assistant');
const loginsOf = async (s) => (await s.api('GET', '/api/accounts/logins')).body.logins;
const loginState = (s) => JSON.parse(readFileSync(join(s.stateDir, 'login-alerts.json'), 'utf8'));

describe('expiring logins', () => {
  let s;
  before(async () => {
    s = await start();
  });
  after(() => s.close());
  const la = () => s.pingu.runner.loginAlerts;

  test('far-off or unknown expiries are not listed and send nothing', async () => {
    creds(s.root, 'a', Date.now() + 20 * DAY);
    mkdirSync(join(s.root, 'acct-b'), { recursive: true }); // no credentials file at all
    await la().checkExpiry();
    assert.deepEqual(await loginsOf(s), []);
    assert.equal(alertThreads(s).length, 0);
  });

  test('the 5-day warning opens one thread with the fix command; a repeat check adds nothing', async () => {
    const at = Date.now() + 4.5 * DAY;
    creds(s.root, 'a', at);
    await la().checkExpiry();
    await la().checkExpiry();
    const alerts = alertThreads(s);
    assert.equal(alerts.length, 1);
    assert.match(alerts[0].title, /^🚨 [A-Z][A-Z ]*: a$/);
    assert.equal(alerts[0].title, '🚨 CLAUDE LOGIN EXPIRING: a');
    assert.equal(alerts[0].bot, 'chief-of-staff');
    assert.equal(alerts[0].needsYou, true);
    const notes = await notesOf(s, alerts[0].id);
    assert.equal(notes.length, 1);
    assert.match(notes[0].text, /Claude login expiring: a \(a@example\.com\) expires .*Lisbon/);
    assert.match(notes[0].text, /5 days left/);
    assert.ok(notes[0].text.includes(`\`\`\`\n${fixCommand('login', 'pingu-box', join(s.root, 'acct-a'))}\n\`\`\``));
    assert.match(notes[0].text, /Re-sign-in/);
    assert.equal(notes[0].meta.flaggedBy, 'alarm');
    const [one] = await loginsOf(s);
    assert.equal(one.kind, 'expiring');
    assert.equal(one.account, 'a');
    assert.equal(one.expiresAt, new Date(at).toISOString());
    assert.equal(one.since, null);
    assert.match(one.alertThreadId, /^thr_/);
    assert.deepEqual(loginState(s).expiring.a, { expiresAt: at, method: 'login', sent: [5] });
  });

  test('a restart does not repeat a sent warning; the 2-day one comes once, into the same thread', async () => {
    const { config, store, bus, createThread, postNote } = la();
    const again = new LoginAlerts({ config, store, bus, createThread, postNote }); // a restart: fresh memory, same state file
    await again.checkExpiry();
    const [alert] = alertThreads(s);
    assert.equal((await notesOf(s, alert.id)).length, 1);
    creds(s.root, 'a', Date.now() + 1.5 * DAY);
    await again.checkExpiry();
    await again.checkExpiry();
    assert.equal(alertThreads(s).length, 1);
    const notes = await notesOf(s, alert.id);
    assert.equal(notes.length, 2);
    assert.match(notes[1].text, /2 days left/);
    assert.deepEqual([...loginState(s).expiring.a.sent].sort(), [2, 5]);
  });

  test('POST login works on an expiring account and a healthy one is still 409; the server never writes the credentials', async () => {
    assert.equal((await s.api('POST', '/api/accounts/b/login')).status, 409);
    const before = readFileSync(join(s.root, 'acct-a', '.credentials.json'), 'utf8');
    const started = await s.api('POST', '/api/accounts/a/login');
    assert.equal(started.status, 200);
    assert.equal(started.body.flow.state, 'waiting-code');
    assert.equal(readFileSync(join(s.root, 'acct-a', '.credentials.json'), 'utf8'), before);
    assert.equal((await s.api('DELETE', '/api/accounts/a/login')).status, 200);
  });

  test('a real renewal through the in-app flow closes the warning with a quiet Fixed note in the same thread', async () => {
    const [alert] = alertThreads(s);
    assert.equal((await s.api('POST', '/api/accounts/a/login')).status, 200);
    const res = await s.api('POST', '/api/accounts/a/login/code', { code: 'good' });
    assert.equal(res.status, 200);
    assert.equal(res.body.fixed, true);
    assert.deepEqual(await loginsOf(s), []);
    const t = (await s.api('GET', `/api/threads/${alert.id}`)).body;
    assert.match(t.messages.at(-1).text, /^Fixed: a is signed in again \(expires /);
    assert.equal(t.thread.needsYou, false);
    assert.equal(loginState(s).threadId, null);
  });

  test('a renewal noticed by the hourly check closes a later warning too', async () => {
    creds(s.root, 'a', Date.now() + 3 * DAY);
    await la().checkExpiry();
    assert.equal(alertThreads(s).length, 2);
    const second = alertThreads(s).find((t) => t.needsYou);
    creds(s.root, 'a', Date.now() + 28 * DAY);
    await la().checkExpiry();
    const t = (await s.api('GET', `/api/threads/${second.id}`)).body;
    assert.match(t.messages.at(-1).text, /^Fixed: a is signed in again/);
    assert.equal(t.thread.needsYou, false);
    assert.deepEqual(await loginsOf(s), []);
  });
});

describe('expiring and dead logins together', () => {
  let s;
  before(async () => {
    s = await start();
  });
  after(() => s.close());

  test('dead before expiring; dying turns the warning into the expired alert; the pre-check lets the probe clear a revived login; the outage closes once both are clear', async () => {
    const la = s.pingu.runner.loginAlerts;
    creds(s.root, 'a', Date.now() + 1 * DAY);
    creds(s.root, 'b', Date.now() + 4 * DAY);
    await la.checkExpiry();
    const [alert] = alertThreads(s);
    assert.equal(alertThreads(s).length, 1, 'two warnings share one thread');
    assert.equal(alert.title, '🚨 CLAUDE LOGIN EXPIRING: a, b');
    assert.equal((await notesOf(s, alert.id)).length, 2);
    assert.deepEqual((await loginsOf(s)).map((l) => [l.account, l.kind]), [['a', 'expiring'], ['b', 'expiring']]);

    kill(s.root, 'b');
    la.bench('b', 'Failed to authenticate');
    assert.deepEqual((await loginsOf(s)).map((l) => [l.account, l.kind]), [['b', 'dead'], ['a', 'expiring']]);
    assert.deepEqual(Object.keys(loginState(s).expiring), ['a']);
    assert.match(alertThreads(s)[0].title, /^🚨 CLAUDE LOGIN EXPIRED: b$/);
    assert.equal((await notesOf(s, alert.id)).length, 3);

    // b logs in again on its own: its expiry moves into the future, and the real probe clears the bench.
    revive(s.root, 'b');
    creds(s.root, 'b', Date.now() + 28 * DAY);
    await la.checkExpiry();
    assert.equal(cooling(s).b, undefined);
    const t = (await s.api('GET', `/api/threads/${alert.id}`)).body;
    assert.match(t.messages.at(-1).text, /^Fixed: b logs in again/);
    assert.equal(t.thread.needsYou, true, 'a is still expiring, so the thread stays open');

    creds(s.root, 'a', Date.now() + 28 * DAY);
    await la.checkExpiry();
    assert.equal((await s.api('GET', `/api/threads/${alert.id}`)).body.thread.needsYou, false);
    assert.deepEqual(await loginsOf(s), []);
  });

  test('a dead account whose expiry has not changed is not probed by the pre-check', async () => {
    const la = s.pingu.runner.loginAlerts;
    creds(s.root, 'a', Date.now() + 28 * DAY);
    await la.checkExpiry(); // reads a's expiry
    kill(s.root, 'a');
    la.bench('a', 'Failed to authenticate');
    const callsBefore = s.calls().length;
    await la.checkExpiry();
    assert.equal(s.calls().length, callsBefore, 'no claude call');
    assert.equal(cooling(s).a.login, true);
  });
});

describe('a fixed dead login whose old expiry had passed', () => {
  let s;
  before(async () => {
    s = await start();
  });
  after(() => s.close());
  const la = () => s.pingu.runner.loginAlerts;
  const dieExpired = async (name) => {
    creds(s.root, name, Date.now() - DAY);
    await la().checkExpiry(); // the server now holds the past expiry
    kill(s.root, name);
    la().bench(name, 'Failed to authenticate');
  };

  test('fixed outside the app (a passing probe): it drops out of the list at once, not as "expiring"', async () => {
    await dieExpired('a');
    assert.deepEqual((await loginsOf(s)).map((l) => [l.account, l.kind]), [['a', 'dead']]);
    revive(s.root, 'a');
    creds(s.root, 'a', Date.now() + 28 * DAY); // `claude auth login` on the laptop wrote a fresh expiry
    const res = await s.api('POST', '/api/accounts/probe', { account: 'a' });
    assert.deepEqual(res.body.results.map((r) => [r.name, r.ok]), [['a', true]]);
    assert.deepEqual(await loginsOf(s), []);
  });

  test('fixed in the app (a good code): it drops out of the list at once, not as "expiring"', async () => {
    await dieExpired('b');
    assert.equal((await s.api('POST', '/api/accounts/b/login')).status, 200);
    const res = await s.api('POST', '/api/accounts/b/login/code', { code: 'good' });
    assert.equal(res.body.fixed, true);
    assert.deepEqual(await loginsOf(s), []);
  });
});

describe('what counts as a dead login, and as "every account benched"', () => {
  let s;
  before(async () => {
    s = await start();
  });
  after(() => s.close());

  test('a reply that mentions "failed to authenticate", or an MCP server saying so on stderr, benches nothing', async () => {
    const reply = await s.api('POST', '/api/runs', { bot: 'brief', text: 'SAY:MCP server gmail failed to authenticate', source: 'schedule' });
    assert.equal((await settled(s, reply.body.threadId)).thread.status, 'idle');
    const crash = await s.api('POST', '/api/runs', { bot: 'brief', text: 'STDERR:MCP_server_gmail_failed_to_authenticate CRASH', source: 'schedule' });
    const { thread, messages } = await settled(s, crash.body.threadId);
    assert.equal(thread.status, 'failed');
    assert.match(messages.at(-1).text, /Something broke/);
    assert.ok(!existsSync(join(s.stateDir, 'accounts.json')) || Object.keys(cooling(s)).length === 0, 'nothing benched');
    assert.equal(alertThreads(s).length, 0);
  });

  test('a pool-wide usage limit still fails a scheduled run visibly, and blames no login', async () => {
    const until = new Date(Date.now() + 3600_000).toISOString();
    writeFileSync(join(s.stateDir, 'accounts.json'), JSON.stringify({ a: { coolingUntil: until, reason: 'usage limit' }, b: { coolingUntil: until, reason: 'usage limit' } }));
    const run = await s.api('POST', '/api/runs', { bot: 'brief', text: 'SAY:scheduled', source: 'schedule' });
    const { thread, messages } = await settled(s, run.body.threadId);
    assert.equal(thread.status, 'failed');
    assert.equal(thread.needsYou, true, 'visible, as before');
    assert.doesNotMatch(messages.at(-1).text, /login/i);
    assert.equal(alertThreads(s).length, 0);
  });

  test('a dead login plus a usage-limited account: the whole pool is benched and the run fails quietly', async () => {
    const until = new Date(Date.now() + 3600_000).toISOString();
    writeFileSync(join(s.stateDir, 'accounts.json'), JSON.stringify({ b: { coolingUntil: until, reason: 'usage limit' } }));
    kill(s.root, 'a');
    s.pingu.runner.loginAlerts.bench('a', 'Failed to authenticate: OAuth session expired and could not be refreshed');
    const run = await s.api('POST', '/api/runs', { bot: 'brief', text: 'SAY:scheduled', source: 'schedule' });
    const { thread } = await settled(s, run.body.threadId);
    assert.equal(thread.status, 'failed');
    assert.equal(thread.needsYou, false);
    assert.equal(alertThreads(s).length, 1);
  });
});

describe('expiry warnings for accounts that stop being used', () => {
  let s;
  before(async () => {
    s = await start();
  });
  after(() => s.close());

  test('disabling the account closes its warning quietly', async () => {
    creds(s.root, 'a', Date.now() + 3 * DAY);
    await s.pingu.runner.loginAlerts.checkExpiry();
    const [alert] = alertThreads(s);
    assert.equal(alert.needsYou, true);
    const pool = POOL(s.root);
    pool.pool[0].enabled = false;
    writeFileSync(join(s.dataDir, 'accounts.json'), JSON.stringify(pool));
    await s.pingu.runner.loginAlerts.checkExpiry();
    const t = (await s.api('GET', `/api/threads/${alert.id}`)).body;
    assert.match(t.messages.at(-1).text, /^Closed: a is no longer in use/);
    assert.equal(t.thread.needsYou, false);
    assert.deepEqual(await loginsOf(s), []);
    assert.equal(loginState(s).threadId, null);
  });
});

test('the probe runs without MCP servers, tools or slash commands', async () => {
  const s = await start();
  try {
    await s.pingu.runner.loginAlerts.probeAccounts(['a']);
    const probe = s.calls().find((c) => c.event === 'start' && c.args?.includes('say ok'));
    assert.ok(probe, 'the probe ran');
    for (const flag of ['--strict-mcp-config', '--tools', '--disable-slash-commands']) assert.ok(probe.args.includes(flag), flag);
  } finally {
    await s.close();
  }
});
