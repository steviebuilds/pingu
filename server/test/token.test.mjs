// Setup-token seats: a 1-year `claude setup-token` token in <tokenDir>/<name>.env replaces a seat's ~28-day login for runs.
// The fake claude reads the token the way the real CLI does (inherited socket named by CLAUDE_CODE_OAUTH_TOKEN_FILE_DESCRIPTOR,
// closed after the read) and logs only the source and a short hash, never the value. Tokens here are made up.
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { createHash, randomBytes } from 'node:crypto';
import { chmodSync, existsSync, mkdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { after, before, describe, test } from 'node:test';
import { tokenFor } from '../accounts.mjs';
import { redactTokens, startClaude } from '../claude.mjs';
import { LoginAlerts, fixCommand } from '../login-alerts.mjs';
import { FAKE_CLAUDE, settled, startServer } from './helpers.mjs';

const DAY = 86_400_000;
const newToken = (tag = '') => `sk-ant-oat01-${tag}${randomBytes(24).toString('hex')}`;
const hash = (token) => createHash('sha256').update(token).digest('hex').slice(0, 10);
const POOL = (root) => ({
  pool: [
    { name: 'a', configDir: join(root, 'acct-a'), enabled: true, email: 'a@example.com' },
    { name: 'b', configDir: join(root, 'acct-b'), enabled: true, email: 'b@example.com' },
  ],
  cooldownMinutes: 60,
});

function writeToken(s, name, token, { createdAt = Date.now(), mode = 0o600, body } = {}) {
  mkdirSync(s.config.tokenDir, { recursive: true, mode: 0o700 });
  const file = join(s.config.tokenDir, `${name}.env`);
  rmSync(file, { force: true });
  writeFileSync(file, body ?? `# claude setup-token for ${name} (test). Keep private.\nCREATED=${new Date(createdAt).toISOString().replace(/\.\d+Z$/, 'Z')}\nCLAUDE_CODE_OAUTH_TOKEN=${token}\n`, { mode });
  chmodSync(file, mode);
  return file;
}
const removeToken = (s, name) => rmSync(join(s.config.tokenDir, `${name}.env`), { force: true });

async function start() {
  const s = await startServer({ config: { loginBin: FAKE_CLAUDE, loginUrlWaitMs: 5000, loginExitWaitMs: 5000 } });
  writeFileSync(join(s.dataDir, 'accounts.json'), JSON.stringify(POOL(s.root)));
  return s;
}
const alertThreads = (s) => s.pingu.store.listThreads?.().filter((t) => /^🚨 CLAUDE LOGIN/.test(t.title)) ?? [];
const notesOf = async (s, id) => (await s.api('GET', `/api/threads/${id}`)).body.messages.filter((m) => m.role === 'assistant');
const loginsOf = async (s) => (await s.api('GET', '/api/accounts/logins')).body.logins;
const cooling = (s) => {
  try {
    return JSON.parse(readFileSync(join(s.stateDir, 'accounts.json'), 'utf8'));
  } catch {
    return {};
  }
};
const startsOf = (s) => s.calls().filter((c) => c.event === 'start');

// Everything the server prints while these tests run, and every API body we read, is searched for the tokens at the end.
const printed = [];
const apiSeen = [];
const origs = {};
before(() => {
  for (const k of ['log', 'error', 'warn', 'info']) {
    origs[k] = console[k];
    console[k] = (...a) => printed.push(a.map((x) => (typeof x === 'string' ? x : JSON.stringify(x))).join(' '));
  }
});
after(() => Object.assign(console, origs));
const track = (s) => {
  const orig = s.api;
  s.api = async (...a) => {
    const res = await orig(...a);
    apiSeen.push(JSON.stringify(res.body));
    return res;
  };
  return s;
};
const secrets = [];
const mint = (tag) => {
  const t = newToken(tag);
  secrets.push(t);
  return t;
};

describe('tokenFor', () => {
  let s;
  before(async () => {
    s = await start();
  });
  after(() => s.close());

  test('no file: null; a good 0600 file: token and createdAt, read fresh on every call', () => {
    assert.equal(tokenFor({ name: 'a' }, s.config), null);
    const t1 = mint('one');
    writeToken(s, 'a', t1, { createdAt: Date.parse('2026-11-12T10:00:00Z') });
    assert.deepEqual(tokenFor({ name: 'a' }, s.config), { token: t1, createdAt: Date.parse('2026-11-12T10:00:00Z') });
    const t2 = mint('two');
    writeToken(s, 'a', t2);
    assert.equal(tokenFor({ name: 'a' }, s.config).token, t2, 'a rewritten file is used straight away');
    removeToken(s, 'a');
    assert.equal(tokenFor({ name: 'a' }, s.config), null, 'a deleted file ends it straight away');
  });

  test('a group- or world-readable file is refused, once in the log, without its content', () => {
    const t = mint('perm');
    for (const mode of [0o644, 0o640, 0o604]) {
      writeToken(s, 'a', t, { mode });
      const before = printed.length;
      assert.equal(tokenFor({ name: 'a' }, s.config), null);
      assert.equal(tokenFor({ name: 'a' }, s.config), null);
      const lines = printed.slice(before).filter((l) => /token file for a ignored/.test(l));
      assert.ok(lines.length <= 1, 'logged once, not per call');
      assert.ok(lines.every((l) => /readable by group or others/.test(l) && !l.includes(t)));
      removeToken(s, 'a'); // gone: the next bad file is news again
      tokenFor({ name: 'a' }, s.config);
    }
    writeToken(s, 'a', t, { mode: 0o600 });
    assert.equal(tokenFor({ name: 'a' }, s.config).token, t, 'fixed permissions work again');
    removeToken(s, 'a');
  });

  test('garbled files are ignored: no token line, short token, whitespace in it, no or bad CREATED, binary junk', () => {
    const good = mint('g');
    const cases = {
      'no token': 'CREATED=2026-11-12T10:00:00Z\n',
      'not a setup token': `CREATED=2026-11-12T10:00:00Z\nCLAUDE_CODE_OAUTH_TOKEN=sk-ant-api03-${'x'.repeat(40)}\n`,
      'too short': 'CREATED=2026-11-12T10:00:00Z\nCLAUDE_CODE_OAUTH_TOKEN=sk-ant-oat01-abc\n',
      'inner space': `CREATED=2026-11-12T10:00:00Z\nCLAUDE_CODE_OAUTH_TOKEN=${good.slice(0, 30)} ${good.slice(30)}\n`,
      'no CREATED': `CLAUDE_CODE_OAUTH_TOKEN=${good}\n`,
      'bad CREATED': `CREATED=yesterday\nCLAUDE_CODE_OAUTH_TOKEN=${good}\n`,
      junk: '\u0000\u0001\u0002 not an env file ￿',
      empty: '',
    };
    for (const [name, body] of Object.entries(cases)) {
      writeToken(s, 'a', good, { body });
      assert.equal(tokenFor({ name: 'a' }, s.config), null, name);
    }
    writeToken(s, 'a', good, { body: 'x'.repeat(10_000) });
    assert.equal(tokenFor({ name: 'a' }, s.config), null, 'oversize');
    removeToken(s, 'a');
  });

  test('a FIFO (or anything not a regular file) in its place is ignored and cannot block', () => {
    const file = join(s.config.tokenDir, 'a.env');
    mkdirSync(s.config.tokenDir, { recursive: true });
    rmSync(file, { force: true });
    execFileSync('mkfifo', ['-m', '600', file]);
    try {
      assert.equal(tokenFor({ name: 'a' }, s.config), null);
    } finally {
      rmSync(file, { force: true });
    }
  });

  test('odd account names cannot point outside the token dir', () => {
    for (const name of ['../a', 'a/b', '', '.hidden/../../x', undefined]) assert.equal(tokenFor({ name }, s.config), null);
  });
});

describe('stderr kept from a claude run never holds a token', () => {
  const run = async (script) => {
    const handle = startClaude({ bin: process.execPath, args: ['-e', script], cwd: '/tmp', env: { PATH: process.env.PATH }, prompt: null, timeoutMs: 15000 });
    return (await handle.done).stderr;
  };
  const wait = "const w = (ms) => new Promise((r) => setTimeout(r, ms));";

  test('a token split across two stderr chunks is redacted whole', async () => {
    const token = mint('split');
    const out = await run(`${wait} (async () => { process.stderr.write('auth failed: ${token.slice(0, 17)}'); await w(150); process.stderr.write('${token.slice(17)} bad\\n'); })()`);
    assert.match(out, /auth failed: <token> bad/);
    assert.ok(!out.includes(token.slice(0, 17)) && !out.includes(token.slice(17)));
  });

  test('a token cut by the 4000-character tail leaves no fragment, whichever side of the cut it is on', async () => {
    const token = mint('edge');
    for (const pad of [3600, 3900, 3990, 4000, 4100, 5500, 5990]) {
      const out = await run(`process.stderr.write('x '.repeat(${pad / 2}) + '${token} ' + 'y '.repeat(40)); `);
      assert.ok(!out.includes(token.slice(14)), `pad ${pad}`);
      assert.ok(!/sk-ant-oat/.test(out) && out.length <= 4000, `pad ${pad}`);
      for (const part of [token.slice(0, 20), token.slice(20, 40), token.slice(-20)]) assert.ok(!out.includes(part), `pad ${pad}: fragment`);
    }
  });

  test('redactTokens: whole tokens, and a leading half-token only when the text was cut', () => {
    const t = mint('r');
    assert.equal(redactTokens(`a ${t} b ${t}`), 'a <token> b <token>');
    assert.equal(redactTokens(`${t.slice(20)} rest`, true), ' rest');
    assert.equal(redactTokens('plain words', false), 'plain words');
  });
});

describe('spawned env: runs, titles and the probe', () => {
  let s;
  before(async () => {
    s = track(await start());
  });
  after(() => s.close());

  test('a seat with a token file gets it over an inherited socket, not in the environment', async () => {
    const token = mint('run');
    writeToken(s, 'a', token);
    const created = await s.api('POST', '/api/threads', { bot: 'brief', text: 'SAY:hi' });
    const { thread } = await settled(s, created.body.id);
    assert.equal(thread.account, 'a');
    assert.equal(thread.status, 'idle');
    const start = startsOf(s).at(-1);
    assert.equal(start.configDir, 'acct-a');
    assert.equal(start.auth.source, 'fd', 'the CLI read it from the descriptor, not from CLAUDE_CODE_OAUTH_TOKEN');
    assert.equal(start.auth.fdWasSocket, true, 'the real CLI only closes the descriptor after reading when it is a socket');
    assert.equal(start.auth.tokenHash, hash(token));
    assert.equal(start.auth.envFdLeft, null);
    assert.equal(start.env.ANTHROPIC_API_KEY, undefined, 'other credentials are still stripped');
  });

  test('no file: nothing is set, even with a stray CLAUDE_CODE_OAUTH_TOKEN in the server environment', async () => {
    removeToken(s, 'a');
    process.env.CLAUDE_CODE_OAUTH_TOKEN = 'sk-ant-oat01-from-the-server-environment-must-not-pass';
    process.env.CLAUDE_CODE_OAUTH_TOKEN_FILE_DESCRIPTOR = '7';
    try {
      const created = await s.api('POST', '/api/threads', { bot: 'brief', text: 'SAY:hi again' });
      await settled(s, created.body.id);
    } finally {
      delete process.env.CLAUDE_CODE_OAUTH_TOKEN;
      delete process.env.CLAUDE_CODE_OAUTH_TOKEN_FILE_DESCRIPTOR;
    }
    const start = startsOf(s).at(-1);
    assert.equal(start.auth.source, 'none');
    assert.equal(start.auth.tokenHash, null);
  });

  test('a 0644 token file is ignored: the seat runs on its login', async () => {
    writeToken(s, 'a', mint('open'), { mode: 0o644 });
    const created = await s.api('POST', '/api/threads', { bot: 'brief', text: 'SAY:hi 3' });
    await settled(s, created.body.id);
    assert.equal(startsOf(s).at(-1).auth.source, 'none');
    removeToken(s, 'a');
  });

  test('the token goes to titles, the probe and compaction as well', async () => {
    const token = mint('all');
    writeToken(s, 'a', token);
    s.pingu.titler.config.generateTitles = true;
    const created = await s.api('POST', '/api/threads', { bot: 'brief', text: 'Please fix the signup bug' });
    await settled(s, created.body.id);
    s.pingu.titler.config.generateTitles = false;
    const title = startsOf(s).find((c) => c.args.includes('--system-prompt') && c.auth.source === 'fd');
    assert.ok(title, 'the title call carried the token');
    assert.equal(title.auth.tokenHash, hash(token));

    await s.pingu.runner.loginAlerts.probeAccounts(['a']);
    const probe = startsOf(s).findLast((c) => c.args.includes('say ok'));
    assert.equal(probe.auth.source, 'fd');
    assert.equal(probe.auth.tokenHash, hash(token));
    await s.pingu.runner.loginAlerts.probeAccounts(['b']);
    assert.equal(startsOf(s).findLast((c) => c.args.includes('say ok')).auth.source, 'none', 'the other seat is untouched');
    removeToken(s, 'a');
  });
});

describe('a rejected token benches like a dead login; a new token fixes it', () => {
  let s;
  before(async () => {
    s = track(await start());
  });
  after(() => s.close());

  test('REVOKED token: bench, rotate to b, one alert with the token fix command and no Re-sign-in hint', async () => {
    writeToken(s, 'a', mint('REVOKED'));
    const created = await s.api('POST', '/api/threads', { bot: 'brief', text: 'SAY:hi' });
    const { thread } = await settled(s, created.body.id);
    assert.equal(thread.account, 'b');
    assert.equal(cooling(s).a.login, true);
    const [alert] = alertThreads(s);
    const [note] = await notesOf(s, alert.id);
    assert.match(note.text, /Claude setup-token rejected or expired: a \(a@example\.com\)/);
    assert.ok(note.text.includes(`\`\`\`\n${fixCommand('token', 'pingu-box')}\n\`\`\``));
    assert.equal(fixCommand('token', 'pingu-box'), "ssh -t pingu-box 'CLAUDE_CONFIG_DIR=$(mktemp -d) claude setup-token'");
    assert.doesNotMatch(note.text, /Re-sign-in/);
    const [login] = await loginsOf(s);
    assert.equal(login.kind, 'dead');
    assert.equal(login.method, 'token');
  });

  test('a new token and the probe: the bench clears with a quiet Fixed note and the thread closes', async () => {
    const [alert] = alertThreads(s);
    writeToken(s, 'a', mint('fresh'));
    const res = await s.api('POST', '/api/accounts/probe', { account: 'a' });
    assert.deepEqual(res.body.results.map((r) => [r.name, r.ok]), [['a', true]]);
    assert.equal(cooling(s).a, undefined);
    const t = (await s.api('GET', `/api/threads/${alert.id}`)).body;
    assert.match(t.messages.at(-1).text, /^Fixed: a logs in again/);
    assert.equal(t.thread.needsYou, false);
  });

  test('a dead interactive login does not matter to a seat with a working token', async () => {
    mkdirSync(join(s.root, 'acct-a'), { recursive: true });
    writeFileSync(join(s.root, 'acct-a', 'DEAD_LOGIN'), '');
    const created = await s.api('POST', '/api/threads', { bot: 'brief', text: 'SAY:still fine' });
    const { thread } = await settled(s, created.body.id);
    assert.equal(thread.account, 'a');
    assert.equal(thread.status, 'idle');
    assert.equal(cooling(s).a, undefined);
    rmSync(join(s.root, 'acct-a', 'DEAD_LOGIN'));
  });
});

describe('a fixed token seat whose old token had lapsed', () => {
  let s;
  before(async () => {
    s = track(await start());
  });
  after(() => s.close());
  const la = () => s.pingu.runner.loginAlerts;

  test('a new token and a passing probe: it drops out of the list at once, and its login expiry is still not read', async () => {
    writeToken(s, 'a', mint('REVOKED'), { createdAt: Date.now() - 366 * DAY });
    mkdirSync(join(s.root, 'acct-a'), { recursive: true });
    writeFileSync(join(s.root, 'acct-a', '.credentials.json'), JSON.stringify({ claudeAiOauth: { refreshTokenExpiresAt: Date.now() - DAY } }));
    await la().checkExpiry();
    la().bench('a', 'Failed to authenticate');
    assert.deepEqual((await loginsOf(s)).map((l) => [l.account, l.kind, l.method]), [['a', 'dead', 'token']]);
    writeToken(s, 'a', mint('fresh'));
    const res = await s.api('POST', '/api/accounts/probe', { account: 'a' });
    assert.deepEqual(res.body.results.map((r) => [r.name, r.ok]), [['a', true]]);
    assert.deepEqual(await loginsOf(s), []);
    assert.equal(la().expiry.get('a'), null);
  });
});

describe('expiry warnings: 30, 14 and 3 days before a token lapses', () => {
  let s;
  const la = () => s.pingu.runner.loginAlerts;
  const pushes = [];
  before(async () => {
    s = track(await start());
    const orig = la().postNote;
    la().postNote = (thread, note) => {
      pushes.push({ alert: Boolean(note.alert), resolve: Boolean(note.resolve), text: note.text });
      return orig(thread, note);
    };
  });
  after(() => s.close());
  const created = (daysLeft) => Date.now() + daysLeft * DAY - 365 * DAY; // CREATED so that createdAt + 365 days is `daysLeft` away

  test('a fresh token (364 days left) and a login that is about to die: nothing is listed, nothing sent', async () => {
    writeToken(s, 'a', mint('w'), { createdAt: Date.now() - DAY });
    // the login's own refresh token expires in 1 day: ignored for a token seat
    mkdirSync(join(s.root, 'acct-a'), { recursive: true });
    writeFileSync(join(s.root, 'acct-a', '.credentials.json'), JSON.stringify({ claudeAiOauth: { refreshTokenExpiresAt: Date.now() + DAY } }));
    await la().checkExpiry();
    assert.deepEqual(await loginsOf(s), []);
    assert.equal(alertThreads(s).length, 0);
    assert.equal(la().expiry.get('a'), null, "the login's expiry is not even read for a token seat");
  });

  test('29 days left: one thread and one push with the token fix command; a repeat check adds nothing', async () => {
    writeToken(s, 'a', mint('w'), { createdAt: created(29) });
    await la().checkExpiry();
    await la().checkExpiry();
    const alerts = alertThreads(s);
    assert.equal(alerts.length, 1);
    assert.equal(alerts[0].title, '🚨 CLAUDE LOGIN EXPIRING: a');
    assert.equal(alerts[0].needsYou, true);
    const notes = await notesOf(s, alerts[0].id);
    assert.equal(notes.length, 1);
    assert.match(notes[0].text, /Claude setup-token expiring: a \(a@example\.com\) expires .*Lisbon.* \(29 days left\)/);
    assert.ok(notes[0].text.includes("```\nssh -t pingu-box 'CLAUDE_CONFIG_DIR=$(mktemp -d) claude setup-token'\n```"));
    assert.doesNotMatch(notes[0].text, /Re-sign-in|--email/);
    const [login] = await loginsOf(s);
    assert.equal(login.method, 'token');
    assert.equal(login.kind, 'expiring');
    assert.equal(login.account, 'a');
    assert.ok(Math.abs(Date.parse(login.expiresAt) - (Date.now() + 29 * DAY)) < 60_000);
    assert.deepEqual(pushes.filter((p) => p.alert).length, 1);
    assert.deepEqual(JSON.parse(readFileSync(join(s.stateDir, 'login-alerts.json'), 'utf8')).expiring.a.sent, [30]);
  });

  test('13 days: the 14-day warning, same thread; 2.5 days: the 3-day warning; each once, also after a restart', async () => {
    const [alert] = alertThreads(s);
    writeToken(s, 'a', mint('w'), { createdAt: created(13) });
    await la().checkExpiry();
    await la().checkExpiry();
    assert.equal((await notesOf(s, alert.id)).length, 2);
    const { config, store, bus, createThread, postNote } = la();
    const again = new LoginAlerts({ config, store, bus, createThread, postNote }); // a restart: same state file
    await again.checkExpiry();
    assert.equal((await notesOf(s, alert.id)).length, 2, 'a restart repeats nothing');
    writeToken(s, 'a', mint('w'), { createdAt: created(2.5) });
    await again.checkExpiry();
    await again.checkExpiry();
    const notes = await notesOf(s, alert.id);
    assert.equal(notes.length, 3);
    assert.match(notes[1].text, /\(13 days left\)/);
    assert.match(notes[2].text, /\(3 days left\)/);
    assert.equal(alertThreads(s).length, 1, 'one thread for the whole outage');
    assert.equal(pushes.filter((p) => p.alert).length, 3, 'a push exactly at each new threshold');
  });

  test('POST login on a token seat is a 409 and starts nothing; an unknown seat is still a 400', async () => {
    const res = await s.api('POST', '/api/accounts/a/login');
    assert.equal(res.status, 409);
    assert.deepEqual(res.body, { error: 'This seat uses a setup-token; run the fix command' });
    assert.equal((await s.api('POST', '/api/accounts/a/login/code', { code: 'good' })).status, 409);
    assert.equal((await s.api('POST', '/api/accounts/nope/login')).status, 400);
    assert.ok(!existsSync(process.env.FAKE_CLAUDE_LOG) || !s.calls().some((c) => c.event === 'auth-login'), 'nothing was spawned');
  });

  test('a renewed token closes the warning with a quiet Fixed note (no push) and a new thread is not opened', async () => {
    const [alert] = alertThreads(s);
    const before = pushes.length;
    writeToken(s, 'a', mint('renewed'), { createdAt: Date.now() });
    await la().checkExpiry();
    const t = (await s.api('GET', `/api/threads/${alert.id}`)).body;
    assert.match(t.messages.at(-1).text, /^Fixed: a has a new setup-token \(expires /);
    assert.equal(t.thread.needsYou, false);
    assert.equal(t.messages.at(-1).meta.resolve, true);
    assert.deepEqual(pushes.slice(before).map((p) => [p.alert, p.resolve]), [[false, true]]);
    assert.deepEqual(await loginsOf(s), []);
    assert.equal(alertThreads(s).length, 1);
  });

  test('removing the token puts the seat back on its login: a near-expiry login now warns, with the login fix command', async () => {
    removeToken(s, 'a');
    writeFileSync(join(s.root, 'acct-a', '.credentials.json'), JSON.stringify({ claudeAiOauth: { refreshTokenExpiresAt: Date.now() + 4.5 * DAY } }));
    await la().checkExpiry();
    const [login] = await loginsOf(s);
    assert.equal(login.method, 'login');
    const open = alertThreads(s).find((t) => t.needsYou);
    const notes = await notesOf(s, open.id);
    assert.match(notes.at(-1).text, /Claude login expiring: a/);
    assert.ok(notes.at(-1).text.includes(fixCommand('login', 'pingu-box', join(s.root, 'acct-a'))));
    assert.match(notes.at(-1).text, /Re-sign-in/);
    assert.equal((await s.api('POST', '/api/accounts/a/login')).status, 200, 'the in-app sign-in works for a login seat again');
    await s.api('DELETE', '/api/accounts/a/login');
  });
});

describe('the token never leaks', () => {
  test('not in the server log, any API body, the thread notes, or a run record', async () => {
    const s = track(await start());
    try {
      const token = mint('leak');
      writeToken(s, 'a', token, { createdAt: Date.now() - 360 * DAY });
      const created = await s.api('POST', '/api/threads', { bot: 'brief', text: 'SAY:hello' });
      await settled(s, created.body.id);
      await s.pingu.runner.loginAlerts.checkExpiry();
      await s.pingu.runner.loginAlerts.probeAccounts(['a']);
      for (const path of ['/api/threads', `/api/threads/${created.body.id}`, '/api/accounts/logins', '/api/accounts/a/login']) await s.api(path.endsWith('/login') ? 'POST' : 'GET', path);
      for (const t of alertThreads(s)) await s.api('GET', `/api/threads/${t.id}`);
      writeToken(s, 'b', mint('perm'), { mode: 0o644 }); // the refusal is logged too
      await s.pingu.runner.loginAlerts.checkExpiry();
      const rest = readFileSync(join(s.stateDir, 'login-alerts.json'), 'utf8');
      assert.ok(!rest.includes(token), 'the alert state file');
      for (const file of ['accounts.json']) assert.ok(!(() => { try { return readFileSync(join(s.stateDir, file), 'utf8'); } catch { return ''; } })().includes(token));
      assert.ok(s.calls().length > 0);
      assert.ok(!JSON.stringify(s.calls()).includes(token), "the fake CLI's own log (it logs only a hash)");
    } finally {
      await s.close();
    }
    for (const secret of secrets) {
      assert.ok(!printed.some((l) => l.includes(secret)), 'the server log');
      assert.ok(!apiSeen.some((l) => l.includes(secret)), 'an API response');
    }
    assert.ok(printed.length > 0 && apiSeen.length > 0, 'something was actually captured');
  });
});
