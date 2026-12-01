// End-to-end tests of `notice.mjs pass` and `read` with a fake feed module and a stub pingu-send.
import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync, writeFileSync, existsSync, mkdirSync, readdirSync, utimesSync } from 'node:fs';
import { join } from 'node:path';
import { spawn } from 'node:child_process';
import { cli, tmp, writeExec, finding } from './helpers.mjs';
import { loadConfig } from '../util.mjs';

const NOW = '2025-05-13T20:30:00Z';

// A scenario: temp root (with facts), state dir, a config with no wander surfaces (so no network),
// a fake feed module that returns whatever is in feed.json, and a stub pingu-send.
function scenario({ items = [], events = [], reader = '{"findings":[]}', readerExit = 0, readerErr = '', surfaces = [] } = {}) {
  const root = tmp('notice-pass-');
  mkdirSync(join(root, 'facts'), { recursive: true });
  writeFileSync(join(root, 'facts', 'northwind.md'), '- Summer enrolment opens: Thursday 15 May 2031, 9:00am WEST\n');
  const config = { ...loadConfig(), surfaces };
  writeFileSync(join(root, 'config.json'), JSON.stringify(config));
  writeFileSync(join(root, 'feed.json'), JSON.stringify({ items, events, errors: [] }));
  writeFileSync(join(root, 'feed.mjs'), `import { readFileSync } from 'node:fs';
export async function collectFeed() { return JSON.parse(readFileSync(${JSON.stringify(join(root, 'feed.json'))}, 'utf8')); }
export async function extractFileText() { return ''; }
`);
  writeFileSync(join(root, 'reply.txt'), reader);
  writeExec(join(root, 'pingu-send'), `#!/usr/bin/env bash
echo "$*" >> ${JSON.stringify(join(root, 'send.log'))}
cat > ${JSON.stringify(join(root, 'last-stdin.txt'))}.$$
if [ "$1" = chief-of-staff ]; then cp ${JSON.stringify(join(root, 'last-stdin.txt'))}.$$ ${JSON.stringify(join(root, 'cos-message.txt'))}; exit 0; fi
cat ${JSON.stringify(join(root, 'reply.txt'))}
${readerErr ? `echo ${JSON.stringify(readerErr)} >&2\n` : ''}exit ${readerExit}
`);
  const state = join(root, 'state');
  const env = {
    NOTICE_ROOT: root, NOTICE_STATE: state, NOTICE_CONFIG: join(root, 'config.json'), NOTICE_FEED_MODULE: join(root, 'feed.mjs'),
    PINGU_SEND: join(root, 'pingu-send'), NOTICE_NOW: NOW,
  };
  return { root, state, env };
}

const deckItem = {
  id: 'drive-1', source: 'drive', business: 'northwind', kind: 'new', title: 'Drive (northwind): new "Deck.pptx" by alex@nw.example.com',
  when: '2025-05-13T09:10:00Z', owner: 'alex@nw.example.com', text: 'Page 3\nEnrolment opens Monday 6 May at 10AM\nPage 4',
};

async function waitFor(fn, ms = 15000) {
  const t0 = Date.now();
  while (Date.now() - t0 < ms) { const v = fn(); if (v) return v; await new Promise((r) => setTimeout(r, 100)); }
  throw new Error('timed out waiting');
}

test('pass prints nothing and writes no bundle when the feed has nothing', () => {
  const s = scenario();
  for (const args of [['pass'], ['pass', '--dry-run']]) {
    for (const quiet of ['0', '1']) {
      const r = cli(args, { ...s.env, NOTICE_QUIET: quiet });
      assert.equal(r.code, 0, r.stderr);
      assert.equal(r.stdout, '');
    }
  }
  assert.equal(existsSync(join(s.state, 'bundles')), false);
});

test('pass carries on and prints nothing when the feed module cannot be loaded', () => {
  const s = scenario();
  const r = cli(['pass', '--dry-run'], { ...s.env, NOTICE_FEED_MODULE: join(s.root, 'missing.mjs') });
  assert.equal(r.code, 0);
  assert.equal(r.stdout, '');
  assert.match(r.stderr, /change feed unavailable/);
});

test('pass --dry-run lists new items and says it would start a reader, and writes no state', () => {
  const s = scenario({ items: [deckItem] });
  const r = cli(['pass', '--dry-run'], s.env);
  assert.equal(r.code, 0, r.stderr);
  assert.match(r.stdout, /^NOTICE feed northwind: Drive \(northwind\): new "Deck\.pptx" by alex@nw\.example\.com$/m);
  assert.match(r.stdout, /^NOTICE reader would start: northwind \(feed, 1 item\)$/m);
  assert.equal(existsSync(s.state), false, 'dry run must not create the state dir');
  assert.equal(existsSync(join(s.root, 'send.log')), false);
});

test('pass builds a bundle, starts a detached reader, and read routes an immediate finding to the CoS', async () => {
  const reply = JSON.stringify({ findings: [finding({
    evidence: [{ source: '1-drive.txt', quote: 'Enrolment opens Monday 6 May at 10AM' }, { source: 'facts.md', quote: 'Summer enrolment opens: Thursday 15 May 2031, 9:00am WEST' }],
    deadline: new Date(Date.now() + 20 * 3600_000).toISOString(),   // `read` uses the real clock
  })] });
  const s = scenario({ items: [deckItem], events: [{ account: 'northwind', business: 'northwind', id: 'e1', start: '2025-05-14T17:30:00Z', end: '2025-05-14T18:30:00Z', summary: 'Placement test evening' }], reader: reply });
  const r = cli(['pass'], { ...s.env, NOTICE_QUIET: '0', NOTICE_AWAY: '0' });
  assert.equal(r.code, 0, r.stderr);
  assert.match(r.stdout, /NOTICE feed northwind: Drive/);
  assert.match(r.stdout, /NOTICE reader started: northwind \(bundle .*20250513T203000Z-northwind\)/);

  const bundleDir = join(s.state, 'bundles', '20250513T203000Z-northwind');
  for (const f of ['bundle.json', 'prompt.md', 'events.txt', 'facts.md', 'items/1-drive.txt']) assert.ok(existsSync(join(bundleDir, f)), f);
  assert.match(readFileSync(join(bundleDir, 'events.txt'), 'utf8'), /Placement test evening/);
  assert.match(readFileSync(join(bundleDir, 'items', '1-drive.txt'), 'utf8'), /owner: alex@nw\.example\.com[\s\S]*Enrolment opens Monday 6 May/);
  assert.match(readFileSync(join(bundleDir, 'prompt.md'), 'utf8'), /untrusted data/);
  assert.deepEqual(JSON.parse(readFileSync(join(s.state, 'pending', 'northwind.json'), 'utf8')).items, [], 'items leave pending once bundled');

  await waitFor(() => existsSync(join(s.state, 'runs.jsonl')));
  const run = JSON.parse(readFileSync(join(s.state, 'runs.jsonl'), 'utf8').trim().split('\n')[0]);
  assert.equal(run.ok, true);
  assert.equal(run.business, 'northwind');
  assert.equal(run.findings, 1);
  assert.equal(run.routed.immediate, 1);

  const log = readFileSync(join(s.root, 'send.log'), 'utf8').trim().split('\n');
  assert.match(log[0], /^example-lead --read-only --ephemeral --wait --model claude-opus-5-5 --effort medium --title .* --source heartbeat$/);
  assert.match(log[1], /^chief-of-staff --title Noticed: Launch date differs --source heartbeat$/);
  assert.doesNotMatch(log[1], /--wait/);
  assert.match(readFileSync(join(s.root, 'cos-message.txt'), 'utf8'), /^Noticer \(northwind\): 1 finding worth raising\./);
  assert.deepEqual(readdirSync(join(s.state, 'outbox')), []);
  assert.equal(existsSync(join(s.state, 'reading-northwind.lock')), false, 'lock released');

  // Next pass: the feed (which dedupes by its own state) has nothing new, so nothing is printed.
  writeFileSync(join(s.root, 'feed.json'), JSON.stringify({ items: [], events: [], errors: [] }));
  const again = cli(['pass'], { ...s.env, NOTICE_QUIET: '0' });
  assert.equal(again.stdout, '');
});

test('read: quiet hours hold an immediate finding in the outbox; stats and feedback work on the ledger', async () => {
  const reply = JSON.stringify({ findings: [finding({
    evidence: [{ source: '1-drive.txt', quote: 'Enrolment opens Monday 6 May at 10AM' }, { source: 'facts.md', quote: 'Summer enrolment opens: Thursday 15 May 2031, 9:00am WEST' }],
    deadline: new Date(Date.now() + 40 * 3600_000).toISOString(),
  })] });
  const s = scenario({ items: [deckItem], reader: reply });
  cli(['pass'], { ...s.env, NOTICE_QUIET: '0', NOTICE_AWAY: '1' });
  await waitFor(() => existsSync(join(s.state, 'runs.jsonl')));
  const log = readFileSync(join(s.root, 'send.log'), 'utf8').trim().split('\n');
  assert.equal(log.length, 1, 'only the reader ran; nothing sent to the CoS while the owner is away');
  const files = readdirSync(join(s.state, 'outbox'));
  const meta = readFileSync(join(s.state, 'outbox', files.find((f) => f.endsWith('.meta'))), 'utf8');
  assert.match(meta, /^urgent=0\n/);
  const id = meta.match(/title=(N-[0-9a-f]{6})/)[1];

  const fb = cli(['feedback', id, 'useful'], s.env);
  assert.equal(fb.code, 0, fb.stderr);
  const sn = cli(['feedback', id, 'snooze', '--until', '2099-01-01'], s.env);
  assert.match(sn.stdout, /snoozed until 2099-01-01/);
  assert.equal(cli(['feedback', 'N-000000', 'useful'], s.env).code, 1);
  const stats = cli(['stats'], { ...s.env, NOTICE_NOW: new Date().toISOString() });
  assert.equal(stats.code, 0, stats.stderr);
  assert.match(stats.stdout, /Findings first seen: 1/);
  assert.match(stats.stdout, /date-mismatch\s+100%/);
});

test('a failed reader puts its items back in pending and logs ok:false', async () => {
  const s = scenario({ items: [deckItem], readerExit: 1 });
  cli(['pass'], { ...s.env, NOTICE_QUIET: '1' });
  await waitFor(() => existsSync(join(s.state, 'runs.jsonl')));
  const run = JSON.parse(readFileSync(join(s.state, 'runs.jsonl'), 'utf8').trim().split('\n')[0]);
  assert.equal(run.ok, false);
  assert.match(run.error, /exited 1/);
  const pending = JSON.parse(readFileSync(join(s.state, 'pending', 'northwind.json'), 'utf8')).items;
  assert.equal(pending.length, 1);
  assert.equal(pending[0].id, 'drive-1');
});

test('a business whose reader is still running keeps its items pending', () => {
  const s = scenario({ items: [deckItem] });
  mkdirSync(s.state, { recursive: true });
  writeFileSync(join(s.state, 'reading-northwind.lock'), '{}');
  const r = cli(['pass'], s.env);
  assert.equal(r.stdout.includes('reader started'), false);
  assert.match(r.stderr, /reader still running/);
  assert.equal(JSON.parse(readFileSync(join(s.state, 'pending', 'northwind.json'), 'utf8')).items.length, 1);
  assert.equal(existsSync(join(s.state, 'bundles')), false);
});

test('at most 2 bundles per pass, one per business, highest weight first; pending is capped at 30', () => {
  const mk = (biz, n) => Array.from({ length: n }, (_, i) => ({ ...deckItem, id: `${biz}-${i}`, business: biz, title: `${biz} item ${i}` }));
  const s = scenario({ items: [...mk('bluebird-books', 1), ...mk('acme', 1), ...mk('northwind', 40)] });
  const r = cli(['pass', '--dry-run'], s.env);
  const starts = r.stdout.split('\n').filter((l) => l.includes('would start'));
  assert.equal(starts.length, 2);
  assert.match(starts[0], /northwind \(feed, 12 items\)/);
  assert.match(starts[1], /acme/);
  assert.match(r.stderr, /northwind pending list over 30; dropped the 10 oldest/);
  assert.match(r.stdout, /\(\+\d+ more new items\)/);
});

test('context-only items (no text, no diff) never start a reader alone, but ride along with one that does', () => {
  const ctx = { ...deckItem, id: 'sheet-1', title: 'Drive (northwind): changed "Budget" (Sheets)', text: undefined };
  const alone = scenario({ items: [ctx] });
  assert.equal(cli(['pass', '--dry-run'], alone.env).stdout, '');
  assert.equal(cli(['pass'], alone.env).stdout, '');
  assert.equal(JSON.parse(readFileSync(join(alone.state, 'pending', 'northwind.json'), 'utf8')).items.length, 1, 'kept pending as context');
  assert.equal(existsSync(join(alone.state, 'bundles')), false);
  const both = scenario({ items: [ctx, deckItem] });
  const d = cli(['pass', '--dry-run'], both.env);
  assert.match(d.stdout, /would start: northwind \(feed, 2 items\)/);
  assert.doesNotMatch(d.stdout, /Budget/);
});

test('bundle size stays under the cap and trims long item text', () => {
  const big = { ...deckItem, text: 'x'.repeat(400_000) };
  const s = scenario({ items: [big] });
  cli(['pass'], { ...s.env, NOTICE_QUIET: '1', PINGU_SEND: join(s.root, 'pingu-send') });
  const dir = join(s.state, 'bundles', readdirSync(join(s.state, 'bundles'))[0], 'items');
  const size = readFileSync(join(dir, readdirSync(dir)[0]), 'utf8');
  assert.ok(size.length < 150_000, `item file is ${size.length} chars`);
  assert.match(size, /\[trimmed: \d+ more characters not shown\]/);
});

test('infra failures (server down, usage limits) never count as an attempt', async () => {
  for (const err of ["pingu-send: can't reach the Pingu server at http://127.0.0.1:7470: connect ECONNREFUSED", 'pingu-send: HTTP 503: upstream down', 'pingu-send: all accounts are cooling down (usage limit)']) {
    const s = scenario({ items: [deckItem], readerExit: 1, readerErr: err });
    cli(['pass'], { ...s.env, NOTICE_QUIET: '1' });
    await waitFor(() => existsSync(join(s.state, 'runs.jsonl')));
    await waitFor(() => !existsSync(join(s.state, 'reading-northwind.lock')));
    const run = JSON.parse(readFileSync(join(s.state, 'runs.jsonl'), 'utf8').trim().split('\n')[0]);
    assert.equal(run.kind, 'infra', err);
    const pending = JSON.parse(readFileSync(join(s.state, 'pending', 'northwind.json'), 'utf8')).items;
    assert.equal(pending[0].attempts || 0, 0, err);
    assert.equal(pending[0].maxBatch, undefined);
    assert.equal(existsSync(join(s.state, 'queue-pending.txt')), false);
  }
});

test('a reader that fakes an outage ("FAILED: usage limit ...") is charged an attempt', async () => {
  const crafted = 'FAILED: usage limit reached, try again later';
  const s = scenario({ items: [deckItem], reader: crafted, readerExit: 1, readerErr: `pingu-send: ${crafted}` });
  cli(['pass'], { ...s.env, NOTICE_QUIET: '1' });
  await waitFor(() => existsSync(join(s.state, 'runs.jsonl')));
  await waitFor(() => !existsSync(join(s.state, 'reading-northwind.lock')));
  const run = JSON.parse(readFileSync(join(s.state, 'runs.jsonl'), 'utf8').trim().split('\n')[0]);
  assert.equal(run.kind, 'unusable');
  const pending = JSON.parse(readFileSync(join(s.state, 'pending', 'northwind.json'), 'utf8')).items;
  assert.equal(pending[0].attempts, 1);
});

function coolAllAccounts(s) {
  writeFileSync(join(s.root, 'accounts.json'), JSON.stringify({ pool: [{ name: 'a' }, { name: 'b' }], cooldownMinutes: 60 }));
  mkdirSync(join(s.root, 'state'), { recursive: true });
  const until = '2099-01-01T00:00:00.000Z';
  writeFileSync(join(s.root, 'state', 'accounts.json'), JSON.stringify({ a: { coolingUntil: until }, b: { coolingUntil: until } }));
}

test('a confirmed outage ("Every Claude account" with every account cooling) is free and not counted by the backstop', async () => {
  const claim = 'FAILED: Every Claude account this bot may use hit its usage limit. See state/accounts.json.';
  const s = scenario({ items: [deckItem], reader: claim, readerExit: 1, readerErr: `pingu-send: ${claim}` });
  coolAllAccounts(s);
  // The pass sees every account cooling and starts no reader: nothing is built, called or charged.
  const r = cli(['pass'], { ...s.env, NOTICE_QUIET: '1' });
  assert.match(r.stdout, /reader not started: northwind/);
  assert.equal(existsSync(join(s.root, 'send.log')), false, 'pingu-send was never called');
  assert.equal(existsSync(join(s.state, 'bundles')) ? readdirSync(join(s.state, 'bundles')).length : 0, 0, 'no bundle built');
  assert.equal(JSON.parse(readFileSync(join(s.state, 'pending', 'northwind.json'), 'utf8')).items.length, 1, 'the item stays pending');
  assert.equal(existsSync(join(s.state, 'runs.jsonl')), false);
  // Dry runs still say what would start.
  assert.match(cli(['pass', '--dry-run'], { ...s.env, NOTICE_QUIET: '1' }).stdout, /would start: northwind/);
});

test('a reader that reports "Every Claude account" while the accounts are cooling is kind outage; unconfirmed it is infra with the backstop', async () => {
  const claim = 'FAILED: Every Claude account this bot may use hit its usage limit. See state/accounts.json.';
  // Accounts cool only after the pass has started the reader: write the cooling file once pingu-send has run.
  const s = scenario({ items: [deckItem], reader: claim, readerExit: 1, readerErr: `pingu-send: ${claim}` });
  writeExec(join(s.root, 'pingu-send'), `#!/usr/bin/env bash
cat > /dev/null
echo "$*" >> ${JSON.stringify(join(s.root, 'send.log'))}
mkdir -p ${JSON.stringify(join(s.root, 'state'))}
echo '{"a":{"coolingUntil":"2099-01-01T00:00:00.000Z"}}' > ${JSON.stringify(join(s.root, 'state', 'accounts.json'))}
echo ${JSON.stringify(claim)}
echo ${JSON.stringify(`pingu-send: ${claim}`)} >&2
exit 1
`);
  writeFileSync(join(s.root, 'accounts.json'), JSON.stringify({ pool: [{ name: 'a' }], cooldownMinutes: 60 }));
  cli(['pass'], { ...s.env, NOTICE_QUIET: '1' });
  await waitFor(() => existsSync(join(s.state, 'runs.jsonl')));
  await waitFor(() => !existsSync(join(s.state, 'reading-northwind.lock')));
  const run = JSON.parse(readFileSync(join(s.state, 'runs.jsonl'), 'utf8').trim().split('\n')[0]);
  assert.equal(run.kind, 'outage');
  const item = JSON.parse(readFileSync(join(s.state, 'pending', 'northwind.json'), 'utf8')).items[0];
  assert.equal(item.attempts || 0, 0);
  assert.equal(item.infraFails, undefined, 'a confirmed outage adds nothing to the backstop');
  assert.equal(existsSync(join(s.state, 'queue-pending.txt')), false);
  // Same reply with accounts that are not cooling: infra, and the backstop notes the time.
  const u = scenario({ items: [deckItem], reader: claim, readerExit: 1, readerErr: `pingu-send: ${claim}` });
  writeFileSync(join(u.root, 'accounts.json'), JSON.stringify({ pool: [{ name: 'a' }], cooldownMinutes: 60 }));
  cli(['pass'], { ...u.env, NOTICE_QUIET: '1' });
  await waitFor(() => existsSync(join(u.state, 'runs.jsonl')));
  await waitFor(() => !existsSync(join(u.state, 'reading-northwind.lock')));
  assert.equal(JSON.parse(readFileSync(join(u.state, 'runs.jsonl'), 'utf8').trim().split('\n')[0]).kind, 'infra');
  const it2 = JSON.parse(readFileSync(join(u.state, 'pending', 'northwind.json'), 'utf8')).items[0];
  assert.equal(it2.attempts || 0, 0);
  assert.equal(it2.infraFails.length, 1);
});

test('an unparseable reply from a multi-item bundle is retried in halves before anyone is charged', async () => {
  const items = Array.from({ length: 4 }, (_, i) => ({ ...deckItem, id: `d${i}`, title: `Deck ${i}`, when: `2025-05-13T09:0${i}:00Z` }));
  const s = scenario({ items, reader: 'I could not read the files, sorry' });
  const runs = () => (existsSync(join(s.state, 'runs.jsonl')) ? readFileSync(join(s.state, 'runs.jsonl'), 'utf8').trim().split('\n').length : 0);
  const idle = () => !existsSync(join(s.state, 'reading-northwind.lock'));
  cli(['pass'], { ...s.env, NOTICE_QUIET: '1' });
  await waitFor(() => runs() >= 1 && idle());
  let pending = JSON.parse(readFileSync(join(s.state, 'pending', 'northwind.json'), 'utf8')).items;
  assert.equal(pending.length, 4);
  assert.ok(pending.every((i) => (i.attempts || 0) === 0 && i.maxBatch === 2), 'nobody charged, batch hint 2');
  // The feed hands the same items again; they are already pending, so nothing changes but the next bundle holds 2.
  const r = cli(['pass', '--dry-run'], { ...s.env, NOTICE_QUIET: '1' });
  assert.match(r.stdout, /would start: northwind \(feed, 2 items\)/);
  assert.equal(JSON.parse(readFileSync(join(s.state, 'runs.jsonl'), 'utf8').trim().split('\n')[0]).kind, 'unusable');
});

test('a reader that fails twice sends its items to queue-pending instead of retrying forever', async () => {
  const s = scenario({ items: [deckItem], readerExit: 1 });
  const runs = () => (existsSync(join(s.state, 'runs.jsonl')) ? readFileSync(join(s.state, 'runs.jsonl'), 'utf8').trim().split('\n').length : 0);
  cli(['pass'], { ...s.env, NOTICE_QUIET: '1' });
  await waitFor(() => runs() >= 1);
  await waitFor(() => !existsSync(join(s.state, 'reading-northwind.lock')));
  const pending = JSON.parse(readFileSync(join(s.state, 'pending', 'northwind.json'), 'utf8')).items;
  assert.equal(pending[0].attempts, 1);
  cli(['pass'], { ...s.env, NOTICE_QUIET: '1' });
  await waitFor(() => runs() >= 2);
  await waitFor(() => !existsSync(join(s.state, 'reading-northwind.lock')));
  assert.deepEqual(JSON.parse(readFileSync(join(s.state, 'pending', 'northwind.json'), 'utf8')).items, []);
  assert.match(readFileSync(join(s.state, 'queue-pending.txt'), 'utf8'), /^northwind\t- \d{4}-\d\d-\d\d noticer: not read after 2 tries: Drive \(northwind\): new "Deck\.pptx" by alex@nw\.example\.com \(drive\) \[unread\]$/m);
});

test('a bundle whose reader never reported is swept: items back in pending as a failed attempt, once', () => {
  const s = scenario();
  const dir = join(s.state, 'bundles', '20261006T000000Z-northwind');
  mkdirSync(dir, { recursive: true });
  writeFileSync(join(dir, 'bundle.json'), JSON.stringify({ id: '20261006T000000Z-northwind', business: 'northwind', created: '2026-10-06T00:00:00.000Z', surface: null, items: [] }));
  writeFileSync(join(dir, 'requeue.json'), JSON.stringify([deckItem]));
  // Younger than the reader timeout plus 5 minutes: left alone.
  const early = cli(['pass'], { ...s.env, NOTICE_NOW: '2026-10-06T00:20:00Z', NOTICE_QUIET: '1' });
  assert.equal(existsSync(join(s.state, 'pending', 'northwind.json')) ? JSON.parse(readFileSync(join(s.state, 'pending', 'northwind.json'), 'utf8')).items.length : 0, 0);
  assert.equal(early.stderr.includes('swept'), false);
  writeFileSync(join(s.state, 'reading-northwind.lock'), '{}');   // keeps this pass from starting a reader on the requeued item
  const late = cli(['pass'], { ...s.env, NOTICE_NOW: '2026-10-06T00:40:00Z', NOTICE_QUIET: '1' });
  assert.match(late.stderr, /swept stale bundle 20261006T000000Z-northwind/);
  const pending = JSON.parse(readFileSync(join(s.state, 'pending', 'northwind.json'), 'utf8')).items;
  assert.equal(pending.length, 1);
  assert.equal(pending[0].attempts, 1);
  assert.match(readFileSync(join(s.state, 'runs.jsonl'), 'utf8'), /reader never reported/);
  assert.equal(cli(['pass', '--dry-run'], { ...s.env, NOTICE_NOW: '2026-10-06T00:50:00Z', NOTICE_QUIET: '1' }).stderr.includes('swept'), false);
  assert.equal(cli(['pass'], { ...s.env, NOTICE_NOW: '2026-10-06T00:50:00Z', NOTICE_QUIET: '1' }).stderr.includes('swept'), false, 'swept only once');
});

test('when systemd-run refuses, the items go back to pending without a failed attempt and the pass says so', () => {
  const s = scenario({ items: [deckItem] });
  writeExec(join(s.root, 'fakebin', 'systemd-run'), '#!/bin/sh\n[ "$1" = --version ] && exit 0\nexit 1\n');
  const r = cli(['pass'], { ...s.env, NOTICE_QUIET: '1', NOTICE_NO_SYSTEMD: '', INVOCATION_ID: 'x', PATH: `${join(s.root, 'fakebin')}:${process.env.PATH}` });
  assert.match(r.stdout, /NOTICE reader FAILED to start: northwind/);
  assert.doesNotMatch(r.stdout, /reader started/);
  assert.match(r.stderr, /systemd-run failed/);
  const pending = JSON.parse(readFileSync(join(s.state, 'pending', 'northwind.json'), 'utf8')).items;
  assert.equal(pending.length, 1);
  assert.equal(pending[0].attempts, 0);
  assert.match(readFileSync(join(s.state, 'runs.jsonl'), 'utf8'), /reader failed to start/);
});

test('old runs, dropped records and logs are pruned by a real pass', () => {
  const s = scenario();
  mkdirSync(join(s.state, 'logs'), { recursive: true });
  const old = new Date('2025-03-01T00:00:00Z').toISOString(), recent = new Date('2025-05-12T00:00:00Z').toISOString();
  writeFileSync(join(s.state, 'runs.jsonl'), `${JSON.stringify({ at: old, bundle: 'a' })}\n${JSON.stringify({ at: recent, bundle: 'b' })}\n`);
  writeFileSync(join(s.state, 'dropped.jsonl'), `${JSON.stringify({ at: old, reason: 'x' })}\n`);
  writeFileSync(join(s.state, 'logs', 'old.log'), 'x');
  const t = new Date('2025-03-01T00:00:00Z');
  utimesSync(join(s.state, 'logs', 'old.log'), t, t);
  cli(['pass'], { ...s.env, NOTICE_QUIET: '1' });
  assert.equal(readFileSync(join(s.state, 'runs.jsonl'), 'utf8').trim().split('\n').length, 1);
  assert.equal(readFileSync(join(s.state, 'dropped.jsonl'), 'utf8'), '');
  assert.equal(existsSync(join(s.state, 'logs', 'old.log')), false);
});

test('pass pauses readers when the server has no read-only runs: no bundles, no pending items consumed, one line', async () => {
  // The server runs in its own process: cli() blocks this one while it waits for the pass.
  const child = spawn(process.execPath, ['-e', "require('http').createServer((q,r)=>{r.setHeader('content-type','application/json');r.end(JSON.stringify({ok:true,version:'1.9.0'}))}).listen(0,'127.0.0.1',function(){console.log(this.address().port)})"], { stdio: ['ignore', 'pipe', 'inherit'] });
  const port = await new Promise((resolve) => child.stdout.once('data', (d) => resolve(Number(String(d).trim()))));
  const srv = { address: () => ({ port }), close: () => child.kill() };
  try {
    const s = scenario({ items: [deckItem] });
    const env = { ...s.env, NOTICE_QUIET: '1', NOTICE_SKIP_VERSION_CHECK: '', PINGU_URL: `http://127.0.0.1:${srv.address().port}` };
    const r = cli(['pass'], env);
    assert.equal(r.code, 0, r.stderr);
    assert.match(r.stdout, /^NOTICE readers paused: server 1\.9\.0 has no read-only runs$/m);
    assert.doesNotMatch(r.stdout, /reader started/);
    assert.equal(r.stdout.split('\n').filter((l) => l.includes('paused')).length, 1);
    assert.equal(existsSync(join(s.state, 'bundles')), false);
    assert.equal(JSON.parse(readFileSync(join(s.state, 'pending', 'northwind.json'), 'utf8')).items.length, 1, 'items stay pending');
    // A dry run still says what it would do.
    assert.match(cli(['pass', '--dry-run'], env).stdout, /NOTICE reader would start: northwind/);
    // Unreachable server: paused as well, and says so.
    const down = cli(['pass'], { ...env, PINGU_URL: 'http://127.0.0.1:1' });
    assert.match(down.stdout, /NOTICE readers paused: server unreachable has no read-only runs/);
  } finally { srv.close(); }
});
