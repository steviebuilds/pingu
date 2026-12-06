import assert from 'node:assert/strict';
import { spawn, spawnSync } from 'node:child_process';
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import { checkConfig, loadConfig } from '../config.mjs';
import { acquireServerLock, lockFileFor, ServerLockError } from '../lock.mjs';
import { startServer } from './helpers.mjs';

const tmp = () => mkdtempSync(join(tmpdir(), 'pingu-lock-'));
const sleeper = (cmd = process.execPath) => spawn(cmd, cmd === process.execPath ? ['-e', 'setTimeout(() => {}, 60000)'] : ['60'], { stdio: 'ignore' });
const deadPid = () => {
  const child = spawnSync(process.execPath, ['-e', '']);
  return child.pid;
};

test('a lock held by a live server refuses a second one, with the pid and the database in the message', async () => {
  const dir = tmp();
  const db = join(dir, 'pingu.db');
  const holder = sleeper();
  try {
    const release = acquireServerLock(db, holder.pid);
    assert.equal(readFileSync(lockFileFor(db), 'utf8').trim(), String(holder.pid));
    assert.throws(
      () => acquireServerLock(db),
      (error) => error instanceof ServerLockError && error.pid === holder.pid && error.message === `another server (pid ${holder.pid}) is using ${db}; refusing to start`,
    );
    assert.equal(readFileSync(lockFileFor(db), 'utf8').trim(), String(holder.pid), 'the holder keeps its lock');
    release();
  } finally {
    holder.kill();
    rmSync(dir, { recursive: true, force: true });
  }
});

test('a lock left by a dead pid, or by a recycled pid that is not a server, is taken over', () => {
  const dir = tmp();
  const db = join(dir, 'sub', 'pingu.db');
  const other = sleeper('sleep');
  try {
    mkdirSync(join(dir, 'sub'));
    writeFileSync(lockFileFor(db), `${deadPid()}\n`);
    const release = acquireServerLock(db);
    assert.equal(readFileSync(lockFileFor(db), 'utf8').trim(), String(process.pid));
    release();
    writeFileSync(lockFileFor(db), `${other.pid}\n`);
    const again = acquireServerLock(db);
    assert.equal(readFileSync(lockFileFor(db), 'utf8').trim(), String(process.pid));
    again();
    writeFileSync(lockFileFor(db), 'garbage\n');
    acquireServerLock(db)();
  } finally {
    other.kill();
    rmSync(dir, { recursive: true, force: true });
  }
});

test('release removes only the lock this process holds', () => {
  const dir = tmp();
  const db = join(dir, 'pingu.db');
  try {
    const release = acquireServerLock(db);
    assert.ok(existsSync(lockFileFor(db)));
    writeFileSync(lockFileFor(db), '999999\n');
    release();
    assert.ok(existsSync(lockFileFor(db)), 'a lock that now names another pid stays');
    rmSync(lockFileFor(db));
    acquireServerLock(db)();
    assert.ok(!existsSync(lockFileFor(db)));
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test('server/index.mjs refuses a database another server holds, before it opens it', async () => {
  const dir = tmp();
  const dataDir = join(dir, 'data');
  const stateDir = join(dataDir, 'state');
  mkdirSync(join(stateDir, 'pingu'), { recursive: true });
  const db = join(stateDir, 'pingu', 'pingu.db');
  const holder = sleeper();
  try {
    writeFileSync(lockFileFor(db), `${holder.pid}\n`);
    const env = { PATH: process.env.PATH, HOME: dir, PINGU_DATA_DIR: dataDir, PINGU_STATE_DIR: stateDir, PINGU_ALLOWED_LOGINS: 'a@example.com', PINGU_PORT: '0' };
    const out = spawnSync(process.execPath, ['--disable-warning=ExperimentalWarning', new URL('../index.mjs', import.meta.url).pathname], { env, encoding: 'utf8', timeout: 20_000 });
    assert.equal(out.status, 1);
    assert.match(out.stderr, new RegExp(`pingu: another server \\(pid ${holder.pid}\\) is using ${db.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')}; refusing to start`));
    assert.ok(!existsSync(db), 'the database was never created');
  } finally {
    holder.kill();
    rmSync(dir, { recursive: true, force: true });
  }
});

test('a server started inside a bot run with a state dir from outside its data dir is refused', () => {
  const data = tmp();
  const elsewhere = tmp();
  try {
    const base = { PINGU_DATA_DIR: data, PINGU_ALLOWED_LOGINS: 'a@example.com' };
    const refuse = (env) => assert.throws(() => checkConfig(loadConfig(env)), /inherited PINGU_STATE_DIR .* outside the data directory/);
    refuse({ ...base, PINGU_THREAD_ID: 'thr_1', PINGU_STATE_DIR: elsewhere });
    assert.throws(() => checkConfig(loadConfig({ ...base, PINGU_THREAD_ID: 'thr_1', PINGU_DB: join(elsewhere, 'x.db') })), /inherited PINGU_DB/);
    checkConfig(loadConfig({ ...base, PINGU_STATE_DIR: elsewhere }));
    checkConfig(loadConfig({ ...base, PINGU_THREAD_ID: 'thr_1', PINGU_STATE_DIR: join(data, 'state') }));
    checkConfig(loadConfig({ ...base, PINGU_THREAD_ID: 'thr_1' }));
  } finally {
    rmSync(data, { recursive: true, force: true });
    rmSync(elsewhere, { recursive: true, force: true });
  }
});

test('/api/health lists the thread ids of runs in memory, ids only', async () => {
  const s = await startServer();
  try {
    assert.deepEqual((await s.api('GET', '/api/health')).body.activeRuns, []);
    assert.equal(typeof (await s.api('GET', '/api/health')).body.runCaps.maxRunsPerBot, 'number');
    const { body } = await s.api('POST', '/api/threads', { bot: 'acme-lead', text: 'SLEEP:30000', title: 'held' });
    const health = async () => (await s.api('GET', '/api/health')).body.activeRuns;
    const until = Date.now() + 10_000;
    while (!(await health()).length && Date.now() < until) await new Promise((r) => setTimeout(r, 50));
    assert.deepEqual(await health(), [body.id]);
    const outsider = await s.api('GET', '/api/health', null, { 'X-Forwarded-For': '203.0.113.2' });
    assert.equal(outsider.status, 200);
    assert.equal('activeRuns' in outsider.body, false, 'not shown to a caller that is not allowed in');
  } finally {
    await s.close();
  }
});
