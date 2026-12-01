import assert from 'node:assert/strict';
import { mkdirSync, symlinkSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { test } from 'node:test';
import { UsageError, loadConfig, parseArgs, quoteEnvValue, readEnvFile, resolveDataDir, unitNames, versionAtLeast } from '../lib.mjs';
import { isLoggedIn } from '../checks.mjs';
import { tempDir, writeTree } from './helpers.mjs';

test('resolveDataDir prefers the flag, then PINGU_DATA_DIR, then PINGU_CREW_DIR, then ~/.pingu', () => {
  const root = tempDir('pingu-paths');
  const a = join(root, 'a');
  const b = join(root, 'b');
  const c = join(root, 'c');
  for (const dir of [a, b, c]) mkdirSync(dir);
  assert.equal(resolveDataDir(a, { PINGU_DATA_DIR: b, PINGU_CREW_DIR: c }), a);
  assert.equal(resolveDataDir(undefined, { PINGU_DATA_DIR: b, PINGU_CREW_DIR: c }), b);
  assert.equal(resolveDataDir(undefined, { PINGU_CREW_DIR: c }), c);
  assert.match(resolveDataDir(undefined, {}), /\.pingu$/);
});

test('resolveDataDir returns the real path of a symlinked data dir', () => {
  const root = tempDir('pingu-paths');
  mkdirSync(join(root, 'real'));
  symlinkSync(join(root, 'real'), join(root, 'link'));
  assert.equal(resolveDataDir(join(root, 'link'), {}), join(root, 'real'));
});

test('parseArgs separates flags from words and rejects unknown options', () => {
  const parsed = parseArgs(['--limit', '3', 'two words', '--json', '--path-glob=roles/*'], { booleans: ['json'], values: ['limit', 'path-glob'] });
  assert.deepEqual(parsed.flags, { limit: '3', json: true, 'path-glob': 'roles/*' });
  assert.deepEqual(parsed.positional, ['two words']);
  assert.throws(() => parseArgs(['--nope'], { booleans: [], values: [] }), UsageError);
  assert.throws(() => parseArgs(['--limit'], { booleans: [], values: ['limit'] }), /needs a value/);
});

test('versionAtLeast compares dotted versions', () => {
  assert.ok(versionAtLeast('22.13.0', '22.13'));
  assert.ok(versionAtLeast('24.0.1', '22.13'));
  assert.ok(!versionAtLeast('22.12.9', '22.13'));
  assert.ok(!versionAtLeast('20.19.0', '22.13'));
});

test('quoteEnvValue keeps simple values bare and quotes the rest', () => {
  assert.equal(quoteEnvValue('alex@example.com'), 'alex@example.com');
  assert.equal(quoteEnvValue('Northwind Bakery'), "'Northwind Bakery'");
  assert.equal(quoteEnvValue("Alex's Bakery"), '"Alex\'s Bakery"');
  assert.throws(() => quoteEnvValue('a\nb'), UsageError);
  assert.throws(() => quoteEnvValue('it\'s $HOME'), UsageError);
});

test('loadConfig reads pingu.env, falls back to crew.env, and lets the environment win', () => {
  const dir = tempDir('pingu-config');
  writeTree(dir, { 'crew.env': 'PINGU_PORT=7001\nPINGU_OWNER_NAME="Alex"\n' });
  assert.match(loadConfig(dir, {}).file, /crew\.env$/);
  writeTree(dir, { 'pingu.env': "export PINGU_PORT=7002\nPINGU_OWNER_NAME='Alex Smith'\n# note\n" });
  const loaded = loadConfig(dir, { PINGU_PORT: '7003' });
  assert.match(loaded.file, /pingu\.env$/);
  assert.equal(loaded.config.PINGU_PORT, '7003');
  assert.equal(loaded.config.PINGU_OWNER_NAME, 'Alex Smith');
  assert.deepEqual(readEnvFile(join(dir, 'missing.env')), {});
});

test('unitNames follows schedules.json, the prefix and the platform', () => {
  const dir = tempDir('pingu-units');
  writeTree(dir, { 'schedules.json': JSON.stringify({ heartbeat: {}, 'morning-brief': {} }) });
  const linux = unitNames(dir, {}, { PINGU_INSTALL_OS: 'Linux' });
  assert.equal(linux.server, 'pingu-server.service');
  assert.deepEqual(linux.timers, ['pingu-heartbeat.timer', 'pingu-morning-brief.timer']);
  const mac = unitNames(dir, { PINGU_BUNDLE_PREFIX: 'org.example' }, { PINGU_INSTALL_OS: 'Darwin' });
  assert.equal(mac.server, 'org.example.pingu-server');
  assert.deepEqual(mac.timers, ['org.example.pingu-heartbeat', 'org.example.pingu-morning-brief']);
});

test('isLoggedIn sees credentials or an oauth marker without reading either', () => {
  const root = tempDir('pingu-login');
  writeTree(root, { 'a/.credentials.json': '{}', 'b/.claude.json': '{"oauthAccount":{}}', 'c/.claude.json': '{}' });
  assert.ok(isLoggedIn(join(root, 'a'), root));
  assert.ok(isLoggedIn(join(root, 'b'), root));
  assert.ok(!isLoggedIn(join(root, 'c'), root));
  assert.ok(!isLoggedIn(join(root, 'nothing'), root));
  writeFileSync(join(root, 'x'), '');
});
