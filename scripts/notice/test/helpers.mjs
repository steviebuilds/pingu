// Shared test helpers for the noticer tests.
import { mkdtempSync, mkdirSync, writeFileSync, readFileSync, existsSync, chmodSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';
import { spawnSync } from 'node:child_process';
import { loadConfig, statePaths } from '../util.mjs';
import { buildBundle } from '../dots.mjs';

export const HERE = dirname(fileURLToPath(import.meta.url));
export const NOTICE = join(HERE, '..', 'notice.mjs');
export const FIXTURES = join(HERE, 'fixtures');
export const EXAMPLE_CONFIG = join(HERE, '..', '..', '..', 'examples', 'instance', 'notice.json');
process.env.NOTICE_CONFIG ||= EXAMPLE_CONFIG;

export function tmp(prefix = 'notice-test-') { return mkdtempSync(join(tmpdir(), prefix)); }

export function cfg() { return loadConfig(); }

// A bundle with the given files, for filter tests: items are [{ source, title, url?, text }].
export function makeBundle({ items = [], facts = '', events = [], now = new Date('2031-05-13T20:30:00Z'), business = 'northwind', kind = 'feed' } = {}) {
  const root = tmp();
  const paths = statePaths(join(root, 'state'));
  const dir = join(paths.bundles, 'b1');
  const config = cfg();
  const bundle = buildBundle({
    dir, business, bot: config.businesses[business].bot, kind, now,
    items: items.map((it, i) => ({ id: `t${i}`, kind: 'new', when: now.toISOString(), ...it })),
    events, factsText: facts, factsRel: config.businesses[business].facts, filter: config.filter,
  });
  return { root, paths, dir, bundle, now, config };
}

export function finding(over = {}) {
  return {
    check: 'date-mismatch', entity: 'Launch date', title: 'Launch date differs', values: ['Enrolment opens Monday 6 May at 10AM', 'Summer enrolment opens: Thursday 15 May'],
    evidence: [{ source: '1-drive.txt', quote: 'Enrolment opens Monday 6 May at 10AM' }, { source: 'facts.md', quote: 'Summer enrolment opens: Thursday 15 May' }],
    deadline: '2031-05-14T17:30:00Z', confidence: 0.9, impact: 3, owner: 'alex@nw.example.com', why: 'x', draft: 'Hi Alex', ...over,
  };
}

// Run the CLI. env overrides are merged over a clean test environment.
export function cli(args, env = {}, input) {
  const r = spawnSync(process.execPath, [NOTICE, ...args], {
    encoding: 'utf8', input,
    env: { ...process.env, NOTICE_NO_SYSTEMD: '1', NOTICE_SKIP_VERSION_CHECK: '1', INVOCATION_ID: '', PINGU_TZ: '', PINGU_AWAY_FILE: '', QUIET_FROM: '25', QUIET_TO: '0', HOME: tmp('notice-home-'), ...env },
  });
  return { code: r.status, stdout: r.stdout, stderr: r.stderr };
}

export function writeExec(file, body) {
  mkdirSync(dirname(file), { recursive: true });
  writeFileSync(file, body);
  chmodSync(file, 0o755);
}

export { join, readFileSync, writeFileSync, existsSync, mkdirSync };
