import { test } from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, readFileSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { recordGauge } from '../accounts.mjs';
import { usagePct } from '../../scripts/lib/usage-pct.mjs';

const info = (five, seven, reset5 = 1_800_000_000, reset7 = 1_800_500_000) => ({ unifiedWindows: { five_hour: { utilization: five, resetsAt: reset5 }, seven_day: { utilization: seven, resetsAt: reset7 } } });
const history = (dir) => readFileSync(join(dir, 'usage-history.jsonl'), 'utf8').trim().split('\n').map((l) => JSON.parse(l));

test('usage history dedupes, throttles, keeps threshold crossings and prunes', () => {
  const dir = mkdtempSync(join(tmpdir(), 'hist-'));
  const t0 = new Date('2026-11-16T00:00:00Z');
  const at = (min) => new Date(t0.getTime() + min * 60_000);
  recordGauge(dir, 'a', info(0.1, 0.1), at(0));
  recordGauge(dir, 'a', info(0.1, 0.1), at(1)); // unchanged
  recordGauge(dir, 'a', info(0.2, 0.1), at(2)); // changed, within 10 min: skipped
  recordGauge(dir, 'a', info(0.3, 0.1), at(12)); // changed, past the gap
  recordGauge(dir, 'a', info(0.85, 0.1), at(13)); // crosses 80%
  recordGauge(dir, 'a', info(0.05, 0.1, 1_800_100_000), at(14)); // new window
  assert.deepEqual(history(dir).filter((r) => r.window === 'five_hour').map((r) => r.utilization), [0.1, 0.3, 0.85, 0.05]);
  assert.equal(history(dir).filter((r) => r.window === 'seven_day').length, 1);

  const r = usagePct({ root: dir, stateDir: dir, days: 7, tz: 'Europe/Lisbon', now: at(20).getTime() });
  const row = r.rows.find((x) => x.account === 'a');
  assert.equal(row.windows5h, 2);
  assert.equal(row.ge80, 1);
  assert.equal(row.full, 0);
  assert.equal(row.peakWeekly, 0.1);
});

test('usage history prunes lines older than 60 days', () => {
  const dir = mkdtempSync(join(tmpdir(), 'hist-'));
  writeFileSync(join(dir, 'usage-history.jsonl'), `${JSON.stringify({ t: '2026-01-01T00:00:00Z', account: 'old', window: 'seven_day', utilization: 0.5, resetsAt: null })}\n`);
  recordGauge(dir, 'b', info(0.1, 0.1), new Date('2026-11-16T00:00:00Z'));
  assert.deepEqual([...new Set(history(dir).map((r) => r.account))], ['b']);
});
