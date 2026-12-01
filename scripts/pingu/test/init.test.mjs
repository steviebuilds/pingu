import assert from 'node:assert/strict';
import { test } from 'node:test';
import { gatherAnswers, renderAccounts, renderEnv, validateAnswers } from '../init.mjs';
import { readEnvFile } from '../lib.mjs';
import { tempDir, writeTree } from './helpers.mjs';
import { join } from 'node:path';

const answers = {
  owner: 'Alex Smith',
  zone: 'Europe/London',
  city: 'London',
  login: 'alex@example.com',
  lead: 'chief-of-staff',
  host: 'pingu-box',
  dirs: ['~/.claude', '~/.claude-second'],
};

test('gatherAnswers --yes takes answers from the environment, then defaults', async () => {
  const env = {
    HOME: '/home/alex',
    PINGU_OWNER_NAME: 'Alex',
    PINGU_TZ: 'Europe/London',
    PINGU_ALLOWED_LOGINS: 'alex@example.com',
    PINGU_HOST_NAME: 'pingu-box',
    PINGU_CLAUDE_CONFIG_DIRS: '~/.claude, ~/.claude-second',
    PATH: '/nonexistent',
  };
  const got = await gatherAnswers({ yes: true, env });
  assert.equal(got.owner, 'Alex');
  assert.equal(got.city, 'London');
  assert.equal(got.lead, 'chief-of-staff');
  assert.deepEqual(got.dirs, ['~/.claude', '~/.claude-second']);
  const bare = await gatherAnswers({ yes: true, env: { HOME: '/home/alex', PATH: '/nonexistent' } });
  assert.ok(bare.zone.length > 0);
  assert.equal(bare.login, '');
});

test('validateAnswers names each problem', () => {
  assert.deepEqual(validateAnswers(answers), []);
  const bad = validateAnswers({ ...answers, zone: 'Mars/Olympus', lead: 'Chief Of Staff', dirs: [], owner: '' });
  assert.equal(bad.length, 4);
  assert.ok(bad.some((line) => line.includes('Mars/Olympus')));
  assert.ok(validateAnswers({ ...answers, lead: 'brief' }).length === 1);
});

test('renderEnv writes a file the env reader and a shell can both read', () => {
  const dir = tempDir('pingu-env');
  writeTree(dir, { 'pingu.env': renderEnv(answers, new Date('2026-12-01T00:00:00Z')) });
  const values = readEnvFile(join(dir, 'pingu.env'));
  assert.equal(values.PINGU_OWNER_NAME, 'Alex Smith');
  assert.equal(values.PINGU_TZ, 'Europe/London');
  assert.equal(values.PINGU_ALLOWED_LOGINS, 'alex@example.com');
  assert.equal(values.PINGU_LEAD_BOT, 'chief-of-staff');
  assert.match(renderEnv(answers), /^# Pingu configuration/);
});

test('renderAccounts lists one enabled account per config dir with unique names', () => {
  const parsed = JSON.parse(renderAccounts(['~/.claude', '~/.claude-second', '/srv/seat/.claude-second']));
  assert.equal(parsed.pool.length, 3);
  assert.equal(parsed.pool[0].name, 'main');
  assert.equal(new Set(parsed.pool.map((entry) => entry.name)).size, 3);
  assert.ok(parsed.pool.every((entry) => entry.enabled === true && entry.configDir));
});
