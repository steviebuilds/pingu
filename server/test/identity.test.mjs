import assert from 'node:assert/strict';
import { chmodSync, mkdirSync, mkdtempSync, realpathSync, symlinkSync, utimesSync, writeFileSync } from 'node:fs';
import { homedir, hostname, tmpdir } from 'node:os';
import { delimiter, join } from 'node:path';
import { test } from 'node:test';
import { ENGINE_DIR, checkConfig, configFileFor, expandPath, identity, loadConfig, resolveDataDir } from '../config.mjs';
import { buildPreamble, buildPrompt, clockLine, runPaths } from '../runner.mjs';
import { ownerTime } from '../stall.mjs';
import { dueMs } from '../watch.mjs';
import { settled, startServer } from './helpers.mjs';

const dataWith = (envLines = '') => {
  const dir = mkdtempSync(join(tmpdir(), 'pingu-id-'));
  if (envLines !== null) writeFileSync(join(dir, 'pingu.env'), envLines);
  return dir;
};

test('the data dir is PINGU_DATA_DIR, then PINGU_CREW_DIR, then ~/.pingu', () => {
  const root = realpathSync(mkdtempSync(join(tmpdir(), 'pingu-resolve-')));
  const [first, second] = ['first', 'second'].map((name) => {
    mkdirSync(join(root, name));
    return join(root, name);
  });
  assert.equal(resolveDataDir({ PINGU_DATA_DIR: first, PINGU_CREW_DIR: second }), first);
  assert.equal(resolveDataDir({ PINGU_CREW_DIR: second }), second, 'the legacy name still works');
  assert.equal(resolveDataDir({ PINGU_DATA_DIR: '  ', PINGU_CREW_DIR: second }), second, 'a blank value counts as unset');
  assert.equal(resolveDataDir({ HOME: root }), join(homedir(), '.pingu'));
  assert.equal(loadConfig({ PINGU_DATA_DIR: first, PINGU_CREW_DIR: second }).dataDir, first);
});

test('the data dir is realpath-ed, so bots run in the path Claude keys transcripts by', () => {
  const root = realpathSync(mkdtempSync(join(tmpdir(), 'pingu-real-')));
  mkdirSync(join(root, 'actual'));
  symlinkSync(join(root, 'actual'), join(root, 'link'));
  assert.equal(resolveDataDir({ PINGU_DATA_DIR: join(root, 'link') }), join(root, 'actual'));
  assert.equal(loadConfig({ PINGU_DATA_DIR: join(root, 'link') }).dataDir, join(root, 'actual'));
  const missing = join(root, 'not-yet');
  assert.equal(resolveDataDir({ PINGU_DATA_DIR: missing }), missing, 'a dir that does not exist yet is used as written');
});

test('the engine dir is the checkout the server code lives in, whatever the data dir is', () => {
  assert.equal(loadConfig({ PINGU_DATA_DIR: dataWith('') }).engineDir, ENGINE_DIR);
  assert.ok(ENGINE_DIR.length > 1 && ENGINE_DIR === realpathSync(ENGINE_DIR));
  assert.equal(loadConfig({ PINGU_DATA_DIR: dataWith('') }).transcribeCmd, join(ENGINE_DIR, 'scripts', 'asr', 'transcribe.sh'));
  assert.equal(loadConfig({ PINGU_DATA_DIR: dataWith('') }).voiceLevelCmd, join(ENGINE_DIR, 'scripts', 'asr', 'level.sh'));
});

test('pingu.env beats crew.env, which is read only when pingu.env is missing', () => {
  const both = dataWith('PINGU_OWNER_NAME=Ada\n');
  writeFileSync(join(both, 'crew.env'), 'PINGU_OWNER_NAME=Legacy\nPINGU_HOST_NAME=LegacyBox\n');
  const config = loadConfig({ PINGU_DATA_DIR: both });
  assert.equal(config.ownerName, 'Ada');
  assert.equal(config.hostName, hostname(), 'nothing is merged in from the legacy file');
  assert.equal(configFileFor(both), join(both, 'pingu.env'));

  const legacy = dataWith(null);
  writeFileSync(join(legacy, 'crew.env'), 'PINGU_OWNER_NAME=Legacy\n');
  assert.equal(configFileFor(legacy), join(legacy, 'crew.env'));
  assert.equal(loadConfig({ PINGU_DATA_DIR: legacy }).ownerName, 'Legacy');
  assert.equal(loadConfig({ PINGU_DATA_DIR: legacy, PINGU_OWNER_NAME: 'Env' }).ownerName, 'Env', 'the environment beats either file');
});

test('a missing data dir stops the server with a message that says how to create one', () => {
  const missing = join(tmpdir(), `pingu-missing-${process.pid}-${Date.now()}`);
  const config = loadConfig({ PINGU_DATA_DIR: missing, PINGU_ALLOWED_LOGINS: 'me@example.com' });
  assert.throws(() => checkConfig(config), (error) => /does not exist/.test(error.message) && /pingu init/.test(error.message) && error.message.includes(missing));
});

test('generic defaults: nothing about any one owner is assumed', () => {
  const config = loadConfig({ PINGU_DATA_DIR: dataWith('') });
  assert.equal(config.ownerName, 'the owner');
  assert.equal(config.hostName, hostname());
  assert.equal(config.tz, 'UTC');
  assert.equal(config.city, 'UTC');
  assert.equal(config.awayFile, join(homedir(), '.pingu-away'));
  assert.equal(config.leadBot, 'chief-of-staff');
  assert.deepEqual(config.reservedBots, ['chief-of-staff']);
  assert.deepEqual(config.batchReportBots, ['chief-of-staff']);
  assert.deepEqual(config.allowedLogins, []);
  assert.equal(config.apns.teamId, '');
});

test('the lead bot is the default for the reserved and the batching bots', () => {
  const config = loadConfig({ PINGU_DATA_DIR: dataWith('PINGU_LEAD_BOT=captain\n') });
  assert.equal(config.leadBot, 'captain');
  assert.deepEqual(config.reservedBots, ['captain']);
  assert.deepEqual(config.batchReportBots, ['captain']);
  const explicit = loadConfig({ PINGU_DATA_DIR: dataWith('PINGU_LEAD_BOT=captain\n'), PINGU_RESERVED_BOTS: 'a, b', PINGU_BATCH_REPORT_BOTS: '' });
  assert.deepEqual(explicit.reservedBots, ['a', 'b']);
  assert.deepEqual(explicit.batchReportBots, [], 'an explicit empty list still means none');
});

test('the server refuses to start without an allowed login, and says which setting', () => {
  assert.throws(() => checkConfig(loadConfig({ PINGU_DATA_DIR: dataWith('') })), /PINGU_ALLOWED_LOGINS is empty/);
  assert.throws(() => checkConfig(loadConfig({ PINGU_DATA_DIR: dataWith(''), PINGU_ALLOWED_LOGINS: ' , ' })), /PINGU_ALLOWED_LOGINS is empty/);
  const ok = loadConfig({ PINGU_DATA_DIR: dataWith('PINGU_ALLOWED_LOGINS=A@Example.com, b@example.com\n') });
  assert.deepEqual(ok.allowedLogins, ['a@example.com', 'b@example.com']);
  assert.doesNotThrow(() => checkConfig(ok));
  assert.deepEqual(loadConfig({ PINGU_DATA_DIR: dataWith(''), PINGU_ALLOWED_LOGINS: 'me@example.com' }).allowedLogins, ['me@example.com'], 'the environment works too');
});

test('push needs a team id: there is no default', () => {
  assert.equal(loadConfig({ PINGU_DATA_DIR: dataWith('') }).apns.teamId, '');
  assert.equal(loadConfig({ PINGU_DATA_DIR: dataWith('PINGU_APNS_TEAM_ID=ABCDE12345\n') }).apns.teamId, 'ABCDE12345');
});

test('time zone and city: PINGU_TZ and PINGU_CITY, then UTC (environment before pingu.env for the same key)', () => {
  const tz = (env, file = '') => loadConfig({ PINGU_DATA_DIR: dataWith(file), ...env });
  assert.equal(tz({}).tz, 'UTC');
  assert.equal(tz({}, 'PINGU_TZ=Europe/London\n').tz, 'Europe/London');
  assert.equal(tz({ PINGU_TZ: 'Asia/Tokyo' }, 'PINGU_TZ=Europe/London\n').tz, 'Asia/Tokyo', 'the environment beats pingu.env');
  assert.equal(tz({ PINGU_TZ: ' ' }, 'PINGU_TZ=Asia/Tokyo\n').tz, 'UTC', 'a blank value is not a zone');
  assert.equal(tz({ PINGU_TZ: 'Not/AZone' }).tz, 'UTC', 'an unusable zone falls back to UTC');
  assert.equal(tz({ PINGU_TZ: 'Europe/London' }).city, 'Europe/London', 'no city: the zone name');
  assert.equal(tz({ PINGU_TZ: 'Europe/London', PINGU_CITY: 'London' }).city, 'London');
});

test('the older owner-specific zone and active-hours keys are no longer read', () => {
  const old = ['STEVE_TZ=Asia/Tokyo', 'STEVE_CITY=Osaka', 'PINGU_STEVE_ACTIVE_HOURS=9'].join('\n');
  const config = loadConfig({ PINGU_DATA_DIR: dataWith(`${old}\n`) });
  assert.deepEqual([config.tz, config.city, config.ownerActiveHours], ['UTC', 'UTC', 3]);
  const env = loadConfig({ PINGU_DATA_DIR: dataWith(''), STEVE_TZ: 'Asia/Tokyo', STEVE_CITY: 'Osaka' });
  assert.deepEqual([env.tz, env.city], ['UTC', 'UTC']);
});

test('identity() reads the same keys for code without a config object', () => {
  const dataDir = dataWith('PINGU_TZ=Europe/Lisbon\nPINGU_CITY=Lisbon\nPINGU_OWNER_NAME=Ada\nPINGU_HOST_NAME=Box\nPINGU_AWAY_FILE=~/.away\n');
  const who = identity({ PINGU_DATA_DIR: dataDir });
  assert.deepEqual([who.tz, who.city, who.ownerName, who.hostName, who.awayFile], ['Europe/Lisbon', 'Lisbon', 'Ada', 'Box', join(homedir(), '.away')]);
  assert.equal(identity({ PINGU_DATA_DIR: dataDir, PINGU_OWNER_NAME: 'Bo' }).ownerName, 'Bo');
  assert.equal(expandPath('$HOME/x'), join(homedir(), 'x'));
  assert.equal(expandPath('/abs/x'), '/abs/x');
});

test('PINGU_OWNER_ACTIVE_HOURS sets how long the owner counts as active', () => {
  const hours = (file) => loadConfig({ PINGU_DATA_DIR: dataWith(file) }).ownerActiveHours;
  assert.equal(hours(''), 3);
  assert.equal(hours('PINGU_OWNER_ACTIVE_HOURS=2\n'), 2);
  assert.equal(hours('PINGU_OWNER_ACTIVE_HOURS=0\n'), 0);
});

const bots = { 'chief-of-staff': { name: 'Chief of Staff' }, brief: { name: 'Brief' } };
const preamble = (extra, names) =>
  buildPreamble({ botId: 'brief', bot: bots.brief, bots, thread: { id: 't1' }, parent: null, message: { meta: { source: 'steve' } }, ...extra, ...names });

test('the bot preamble names the owner and the host it is configured with', () => {
  const ada = preamble({}, { owner: 'Ada', host: 'Box' });
  assert.match(ada, /^You are the Brief in Pingu, Ada's agent team\. Your role file is roles\/brief\.md\. You run on the Pingu server on Box, not in T3 Code/);
  assert.match(ada, /This run was started by Ada, in the Pingu app\./);
  assert.match(ada, /Your reply appears in the Pingu app on Ada's Mac and phone\./);
  assert.match(ada, /If you need Ada to decide or do something, end your reply with a line that says only NEEDS_OWNER\./);

  const child = preamble({ parent: { id: 'p1', bot: 'chief-of-staff' }, message: { meta: { source: 'bot:chief-of-staff' } } }, { owner: 'Ada', host: 'Box' });
  assert.match(child, /not to Ada, so write it for the Chief of Staff\. Questions for Ada go at the end as question blocks/);
  const gone = preamble({ parent: { id: 'p1', bot: 'chief-of-staff', gone: true }, message: { meta: { source: 'bot:chief-of-staff' } } }, { owner: 'Ada', host: 'Box' });
  assert.match(gone, /as a report in a new thread, not to Ada, so write it/);

  const generic = preamble({});
  assert.match(generic, /in Pingu, the owner's agent team\./);
  assert.match(generic, new RegExp(`on the Pingu server on ${hostname()}, not in T3 Code`));
});

test('the bot preamble says where the data directory is and calls the tools by bare name', () => {
  const text = preamble({}, { owner: 'Ada', host: 'Box', dataDir: '/srv/ada-pingu' });
  assert.match(text, /Your working directory is Ada's Pingu data directory \(\/srv\/ada-pingu\)/);
  assert.match(text, /the Pingu tools are on your PATH/);
  assert.ok(!/bin\/pingu-(send|react|promote)/.test(text), 'tools are named, not given as repo paths');
  assert.match(text, /\bpingu-send\b/);
});

test('runPaths: the data dir and engine dir go into the environment, data/bin before engine/bin on PATH', () => {
  const root = realpathSync(mkdtempSync(join(tmpdir(), 'pingu-paths-')));
  mkdirSync(join(root, 'real'));
  symlinkSync(join(root, 'real'), join(root, 'link'));
  const env = runPaths({ dataDir: join(root, 'link'), engineDir: '/srv/engine' }, '/usr/bin:/bin');
  assert.equal(env.PINGU_DATA_DIR, join(root, 'real'), 'realpath-ed');
  assert.equal(env.PINGU_ENGINE_DIR, '/srv/engine');
  assert.equal(env.PATH, ['/srv/engine/bin'].reduce((rest, engine) => [join(root, 'real', 'bin'), engine, '/usr/bin:/bin'].join(delimiter), ''));
});

test('a bot run starts in the data dir with the data and engine dirs in its environment', async () => {
  const s = await startServer();
  try {
    const created = await s.api('POST', '/api/threads', { bot: 'brief', text: 'SAY:Hello' });
    await settled(s, created.body.id);
    const call = s.calls().find((c) => c.event === 'start' && c.env.PINGU_THREAD_ID === created.body.id);
    const data = realpathSync(s.dataDir);
    assert.equal(realpathSync(call.cwd), data);
    assert.equal(call.env.PINGU_DATA_DIR, data);
    assert.equal(call.env.PINGU_ENGINE_DIR, s.config.engineDir);
    assert.equal(call.env.PINGU_BOT, 'brief');
    const path = call.env.PATH.split(delimiter);
    assert.deepEqual(path.slice(0, 2), [join(data, 'bin'), join(s.config.engineDir, 'bin')]);
    const text = call.args[call.args.indexOf('--append-system-prompt') + 1];
    assert.ok(text.includes(data), 'the prompt says where the data dir is');
  } finally {
    await s.close();
  }
});

test('the attachment line and the window-text fence name the host and the owner', () => {
  const dir = dataWith(null);
  const wt = join(dir, 'wt.md');
  writeFileSync(wt, 'hello');
  const message = { text: 'Look', meta: { attachments: [{ name: 'Window text 1.md', mime: 'text/markdown', path: wt }, { name: 'a.png', mime: 'image/png', path: '/x/a.png' }] } };
  const prompt = buildPrompt(message, [], '', { owner: 'Ada', host: 'Box' });
  assert.match(prompt, /Attachments \(saved on Box; open them with the Read tool/);
  assert.match(prompt, /Window text captured with Ada's screenshot/);
});

test('a running server puts the configured owner and host into the claude prompt and /api/health', async () => {
  const s = await startServer({ config: { ownerName: 'Ada', hostName: 'Box' } });
  try {
    const created = await s.api('POST', '/api/threads', { bot: 'brief', text: 'SAY:Hello' });
    await settled(s, created.body.id);
    const call = s.calls().find((c) => c.event === 'start' && c.env.PINGU_THREAD_ID === created.body.id);
    const text = call.args[call.args.indexOf('--append-system-prompt') + 1];
    assert.match(text, /in Pingu, Ada's agent team/);
    assert.match(text, /server on Box,/);
    assert.equal((await s.api('GET', '/api/health')).body.hostName, 'Box');
  } finally {
    await s.close();
  }
});

test('/api/health names the host: the OS hostname when none is configured', async () => {
  const s = await startServer({ config: { hostName: undefined } });
  try {
    const dataDirHost = (await s.api('GET', '/api/health')).body.hostName;
    assert.equal(typeof dataDirHost, 'string');
    assert.ok(dataDirHost.length > 0);
  } finally {
    await s.close();
  }
});

test('a date-only due sorts at the end of that day in the configured zone', () => {
  const at = (due, tz) => new Date(dueMs(due, tz)).toISOString();
  assert.equal(at('2031-06-06', 'Europe/Lisbon'), '2031-06-06T22:59:59.000Z');
  assert.equal(at('2026-11-06', 'UTC'), '2026-11-06T23:59:59.000Z');
  assert.equal(at('2026-07-06', 'Europe/London'), '2026-07-06T22:59:59.000Z', 'summer time');
  assert.equal(at('2026-11-06', 'Europe/London'), '2026-11-06T23:59:59.000Z', 'winter time');
  assert.equal(at('2026-11-06', 'America/New_York'), '2026-11-07T04:59:59.000Z');
  assert.equal(at('2031-06-06T17:00:00+01:00', 'Europe/London'), '2031-06-06T16:00:00.000Z', 'a timed due is its instant');
  assert.equal(dueMs('', 'UTC'), null);
  assert.equal(dueMs(null, 'UTC'), null);
});

test('a config from loadConfig follows pingu.env while the server runs (zone, owner and host, no restart)', async () => {
  const s = await startServer({ config: { liveIdentity: true } });
  try {
    const systemctl = join(s.root, 'systemctl');
    writeFileSync(systemctl, "#!/bin/sh\nprintf 'NextElapseUSecRealtime=\\nLastTriggerUSec=n/a\\nActiveState=inactive\\n'\n");
    chmodSync(systemctl, 0o755);
    s.config.systemctlBin = systemctl;
    writeFileSync(join(s.dataDir, 'schedules.json'), JSON.stringify({ brief: { name: 'Brief', bot: 'brief', description: 'x', when: 'Mon..Fri 07:30', title: 'Brief', prompt: 'Go.' } }));
    const envFile = join(s.dataDir, 'pingu.env');
    const zone = async () => (await s.api('GET', '/api/routines')).body[0].timeZone;
    let mtime = Date.now() / 1000;
    const write = (text) => {
      writeFileSync(envFile, text);
      mtime += 5;
      utimesSync(envFile, mtime, mtime);
    };
    write('PINGU_TZ=Europe/Lisbon\n');
    assert.equal(await zone(), 'Europe/Lisbon');
    write('PINGU_TZ=Europe/London\nPINGU_HOST_NAME=Box2\n');
    assert.equal(await zone(), 'Europe/London', 'the heartbeat rewrote PINGU_TZ: the next request uses it');
    assert.equal((await s.api('GET', '/api/health')).body.hostName, 'Box2');
    assert.equal(s.config.sshHost, 'box2');
    assert.equal(s.config.tz, 'Europe/London');
    assert.match(ownerTime(new Date('2026-07-01T12:00:00Z'), s.config), /^13:00 /, 'what the runner passes as `where` is live too');
    write('PINGU_TZ=Asia/Tokyo\n');
    assert.equal(await zone(), 'Asia/Tokyo');
  } finally {
    await s.close();
  }
});

test('the clock line gives the time now, the run start and its stop in the owner\'s zone, and the stall limit', () => {
  const start = Date.parse('2026-12-10T10:05:00Z');
  const where = { tz: 'Asia/Tokyo', city: 'Tokyo' };
  assert.equal(
    clockLine({ now: start + 30 * 60_000, startedAt: start, deadline: start + 2 * 3600_000, stallMs: 20 * 60_000, stallBgMs: 45 * 60_000 }, where),
    "Clock: this message was sent at 19:35 Tokyo; run `date` for the time now. This run started at 19:05 Tokyo and is stopped at 21:05 Tokyo (a 2-hour limit). Plan to finish and check your work before then; if it won't fit, commit what you have and report. A run that shows no output or sign of work for 20 minutes (45 minutes while background helpers run) is also stopped.",
  );
  assert.match(clockLine({ now: start, startedAt: start, deadline: start + 90 * 60_000, stallMs: null }, where), /\(a 90-minute limit\)\. Plan to finish and check your work before then; if it won't fit, commit what you have and report\.$/);
  assert.equal(clockLine({}, where), '');
  assert.equal(buildPrompt({ text: 'Hi', meta: {} }, [], '', { clock: 'Clock: now' }), 'Clock: now\n\n---\n\nHi');
});
