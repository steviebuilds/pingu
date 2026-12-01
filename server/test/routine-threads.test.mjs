import assert from 'node:assert/strict';
import { execFile } from 'node:child_process';
import { existsSync, mkdtempSync, writeFileSync } from 'node:fs';
import { createServer } from 'node:http';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import { fileURLToPath } from 'node:url';
import { DatabaseSync } from 'node:sqlite';
import { Store } from '../store.mjs';
import { isInRoutines, SQL_NOT_IN_ROUTINES } from '../thread-rules.mjs';
import { routineEntry, routineTitle } from '../routines.mjs';
import { settled, startServer, waitFor } from './helpers.mjs';

const PINGU_PROMOTE = fileURLToPath(new URL('../../bin/pingu-promote', import.meta.url));
const PINGU_SEND = fileURLToPath(new URL('../../bin/pingu-send', import.meta.url));
const FENCE = '```';
const card = (id) => `${FENCE}question\n${JSON.stringify({ id, title: 'Send it?', options: [{ text: 'Yes, send it', recommended: true }, { text: 'No, hold it' }] })}\n${FENCE}`;

const SCHEDULES = {
  _note: 'test',
  heartbeat: { name: 'Heartbeat', bot: 'chief-of-staff', description: 'Checks things.', when: 'hourly', script: 'scripts/heartbeat.sh' },
  brief: { name: 'Morning brief', bot: 'brief', description: 'Writes the brief.', when: 'Mon..Fri 07:30', title: 'Morning brief', prompt: 'Write it.', deliver: 'list' },
  watch: { name: 'Pingu Box watch', bot: 'chief-of-staff', description: 'Watches Pingu Box.', when: 'hourly', script: 'scripts/pingu-box-watch.sh' },
};

const withServer = (config, fn) => async () => {
  const s = await startServer({ config });
  writeFileSync(join(s.dataDir, 'schedules.json'), JSON.stringify(SCHEDULES));
  writeFileSync(join(s.dataDir, 'pingu.env'), 'PINGU_TZ=UTC\n');
  try {
    await fn(s);
  } finally {
    await s.close();
  }
};

// A routine run through POST /api/runs, as pingu-send does it.
const routineRun = async (s, text, extra = {}) => {
  const res = await s.api('POST', '/api/runs', { bot: 'brief', text, source: 'heartbeat', routine: 'heartbeat', ...extra });
  assert.equal(res.status, 200, JSON.stringify(res.body));
  return res.body.threadId;
};
const get = async (s, id) => (await s.api('GET', `/api/threads/${id}`)).body.thread;
const raw = (s, id) => s.pingu.store.getThread(id);
const titlesDone = (s) => waitFor(() => s.pingu.titler.inflight.size === 0, { message: 'title calls to finish' });
const promoteCli = (s, args, env = {}) =>
  new Promise((resolve) =>
    execFile(PINGU_PROMOTE, args, { env: { ...process.env, PINGU_URL: s.url, PINGU_THREAD_ID: '', ...env } }, (error, stdout, stderr) => resolve({ code: error?.code ?? 0, stdout: stdout.trim(), stderr: stderr.trim() })),
  );

test('routine placement: a heartbeat run tagged with a routine is In Routines with a provisional title', withServer({}, async (s) => {
  const id = await routineRun(s, 'SAY:All quiet.');
  const start = await get(s, id);
  assert.deepEqual([start.routine, start.promoted, start.promotedAt], ['heartbeat', false, null]);
  assert.match(start.title, /^Heartbeat \d\d:\d\d$/, 'the routine name and the time in PINGU_TZ');
  assert.equal(raw(s, id).titleSource, 'routine');
  const done = await settled(s, id);
  assert.deepEqual([done.thread.routine, done.thread.promoted, done.thread.status], ['heartbeat', false, 'idle']);
  assert.equal(done.thread.title, start.title, 'a plain reply neither promotes nor retitles');
  assert.equal(raw(s, id).titleSource, 'routine');
  assert.equal(done.thread.unread, true);

  // A title given with the run is kept (still In Routines).
  const titled = await routineRun(s, 'SAY:ok', { title: 'Heartbeat 09:03' });
  assert.equal((await get(s, titled)).title, 'Heartbeat 09:03');
  assert.equal((await get(s, titled)).promoted, false);
  await settled(s, titled);
  assert.equal(isInRoutines(raw(s, id)), true);
}));

test('routine placement: unknown routines, other sources, ephemeral and non-routine threads are left alone', withServer({}, async (s) => {
  const unknown = await routineRun(s, 'SAY:ok', { routine: 'nope' });
  assert.deepEqual([(await get(s, unknown)).routine, (await get(s, unknown)).promoted], [null, false]);
  assert.equal(raw(s, unknown).titleSource, 'auto');
  const note = await routineRun(s, 'SAY:ok', { routine: '_note' });
  assert.equal((await get(s, note)).routine, null, 'a _ key is not a routine');
  const fromOwner = await routineRun(s, 'SAY:ok', { source: 'steve' });
  assert.equal((await get(s, fromOwner)).routine, null, 'only heartbeat and schedule runs are tagged');
  const bot = await routineRun(s, 'SAY:ok', { source: 'bot:brief' });
  assert.equal((await get(s, bot)).routine, null);
  const wrong = await s.api('POST', '/api/runs', { bot: 'brief', text: 'SAY:ok', source: 'heartbeat', routine: 7 });
  assert.equal(wrong.status, 400);

  const eph = await s.api('POST', '/api/runs', { bot: 'brief', text: 'SAY:ok', source: 'heartbeat', routine: 'heartbeat', ephemeral: true, readOnly: true, wait: true });
  assert.equal(eph.status, 200);
  assert.equal(s.pingu.store.listThreads({ routine: 'any' }).filter((t) => t.id === eph.body.threadId).length, 0);

  // POST /api/threads (the apps) can't set it, and an existing thread keeps what it has.
  const created = await s.api('POST', '/api/threads', { bot: 'brief', text: 'SAY:ok', routine: 'heartbeat' });
  assert.equal(created.status, 201);
  assert.equal(created.body.routine, null);
  const followUp = await s.api('POST', '/api/runs', { threadId: unknown, text: 'SAY:more', source: 'heartbeat', routine: 'heartbeat' });
  assert.equal(followUp.status, 200);
  assert.equal((await get(s, unknown)).routine, null, 'routine is for new threads only');
  for (const t of [unknown, note, fromOwner, bot, created.body.id, unknown]) await settled(s, t);
}));

test('routine placement: deliver "list" routines and alarm titles start promoted', withServer({}, async (s) => {
  const brief = await routineRun(s, 'SAY:Good morning.', { routine: 'brief' });
  const first = await get(s, brief);
  assert.deepEqual([first.routine, first.promoted], ['brief', true]);
  assert.ok(first.promotedAt, 'promotedAt is set at creation');
  assert.equal(first.promotedAt, first.createdAt);
  assert.equal(raw(s, brief).titleSource, 'auto', 'promoted at creation: titled like any thread');
  await settled(s, brief);

  const alarm = await routineRun(s, 'SAY:Sign-up is down.', { title: '🚨 CUSTOMERS BROKEN: sign-up' });
  assert.deepEqual([(await get(s, alarm)).routine, (await get(s, alarm)).promoted], ['heartbeat', true]);
  assert.equal((await get(s, alarm)).title, '🚨 CUSTOMERS BROKEN: sign-up');
  await settled(s, alarm);

  const plain = await routineRun(s, 'SAY:ok', { title: 'Heartbeat' });
  assert.equal((await get(s, plain)).promoted, false, 'a title that is not an alarm changes nothing');
  await settled(s, plain);
}));

test('routine placement: the Opus handover inherits the routine and its promoted state', withServer({}, async (s) => {
  const parent = await routineRun(s, 'SAY:Looking.');
  await settled(s, parent);
  const handover = async (extra = {}) => {
    const res = await s.api('POST', '/api/runs', { bot: 'brief', text: 'SAY:Deeper.', source: 'heartbeat', model: 'claude-opus-5-5', parentThreadId: parent, ...extra });
    assert.equal(res.status, 200);
    return res.body.threadId;
  };
  const child = await handover();
  const a = await get(s, child);
  assert.deepEqual([a.routine, a.promoted, a.parentThreadId], ['heartbeat', false, parent]);
  assert.equal(raw(s, child).titleSource, 'routine');
  await settled(s, child);

  // The routine inherited wins over nothing, but an explicit known routine wins over the parent's.
  const other = await handover({ routine: 'watch' });
  assert.equal((await get(s, other)).routine, 'watch');
  await settled(s, other);

  // A promoted parent hands its promotion on.
  assert.equal((await s.api('POST', `/api/threads/${parent}/promote`, {})).status, 200);
  const promotedChild = await handover();
  assert.deepEqual([(await get(s, promotedChild)).routine, (await get(s, promotedChild)).promoted], ['heartbeat', true]);
  await settled(s, promotedChild);

  // A bot's own child thread (source bot:*) is not a heartbeat or schedule thread: no routine.
  const botChild = await handover({ source: 'bot:brief' });
  assert.equal((await get(s, botChild)).routine, null);
  await settled(s, botChild);
}));

test('promotion: NEEDS_OWNER, a question card, FAILED and a failed run each promote', withServer({}, async (s) => {
  const needs = await routineRun(s, 'SAY:Draft ready.\nNEEDS_OWNER');
  const done = await settled(s, needs);
  assert.deepEqual([done.thread.promoted, done.thread.needsYou], [true, true]);
  assert.ok(done.thread.promotedAt);
  assert.equal(done.thread.routine, 'heartbeat', 'it stays one of the routine\'s runs');

  const cardRun = await routineRun(s, `SAY:Which one?\n${card('Q901')} END_SAY`);
  const asked = await settled(s, cardRun);
  assert.equal(asked.thread.promoted, true);
  assert.equal(asked.thread.openQuestions, 1);

  const failedReply = await routineRun(s, 'SAY:FAILED: the thing is broken');
  assert.equal((await settled(s, failedReply)).thread.promoted, true);

  const crash = await routineRun(s, 'CRASH');
  const crashed = await settled(s, crash);
  assert.deepEqual([crashed.thread.status, crashed.thread.promoted], ['failed', true]);

  const quiet = await routineRun(s, 'SAY:Nothing to report.');
  assert.equal((await settled(s, quiet)).thread.promoted, false);
}));

test('promotion: an alert note promotes (local scripts only); a plain note does not', withServer({}, async (s) => {
  const id = await routineRun(s, 'SAY:Watching.');
  await settled(s, id);
  const plain = await s.api('POST', `/api/threads/${id}/notes`, { text: 'Just so you know.' });
  assert.equal(plain.status, 200);
  assert.equal((await get(s, id)).promoted, false);
  const alert = await s.api('POST', `/api/threads/${id}/notes`, { text: 'Login expired.', alert: true });
  assert.equal(alert.status, 200);
  const after = await get(s, id);
  assert.deepEqual([after.promoted, after.needsYou], [true, true]);
  assert.equal(raw(s, id).titleSource === 'routine', false, 'the promotion started a retitle');
}));

test('promotion: Alex writing in the thread promotes it, and a bot message does not', withServer({}, async (s) => {
  const id = await routineRun(s, 'SAY:Watching.');
  await settled(s, id);
  const feed = [];
  s.pingu.bus.on('thread.updated', (t) => t.id === id && feed.push(t));
  const botMsg = await s.api('POST', '/api/runs', { threadId: id, text: 'SAY:Still fine.', source: 'heartbeat' });
  assert.equal(botMsg.status, 200);
  await settled(s, id);
  assert.equal((await get(s, id)).promoted, false, 'a script writing into it is not Alex');

  const reply = await s.api('POST', `/api/threads/${id}/messages`, { text: 'SAY:Thanks.' });
  assert.equal(reply.status, 201);
  assert.equal((await get(s, id)).promoted, true);
  assert.ok(feed.some((t) => t.promoted === true), 'thread.updated tells the apps it left Routines');
  await settled(s, id);
  assert.equal((await get(s, id)).promoted, true);

  const other = await routineRun(s, 'SAY:Watching.');
  await settled(s, other);
  await s.api('POST', '/api/runs', { threadId: other, text: 'SAY:Hi.', source: 'steve' });
  assert.equal((await get(s, other)).promoted, true);
  await settled(s, other);
}));

test('POST /api/threads/:id/promote: with and without a title, idempotent, renames win', withServer({}, async (s) => {
  const id = await routineRun(s, 'SAY:Priya asked about the delivery price.');
  await settled(s, id);
  const bad = await s.api('POST', `/api/threads/${id}/promote`, { title: '  ' });
  assert.equal(bad.status, 400);
  assert.equal((await get(s, id)).promoted, false);

  const titled = await s.api('POST', `/api/threads/${id}/promote`, { title: 'Priya: wholesale delivery quote' });
  assert.equal(titled.status, 200);
  assert.deepEqual([titled.body.thread.promoted, titled.body.thread.title, titled.body.thread.routine], [true, 'Priya: wholesale delivery quote', 'heartbeat']);
  assert.ok(titled.body.thread.promotedAt);
  assert.equal(raw(s, id).titleSource, 'explicit');
  const at = titled.body.thread.promotedAt;

  // Already promoted: unchanged, except that a title is still taken.
  const again = await s.api('POST', `/api/threads/${id}/promote`, {});
  assert.deepEqual([again.status, again.body.thread.promotedAt, again.body.thread.title], [200, at, 'Priya: wholesale delivery quote']);
  const retitled = await s.api('POST', `/api/threads/${id}/promote`, { title: 'Priya: delivery quote again' });
  assert.equal(retitled.body.thread.title, 'Priya: delivery quote again');
  assert.equal(retitled.body.thread.promotedAt, at);

  await s.api('PATCH', `/api/threads/${id}`, { title: 'My name' });
  const lost = await s.api('POST', `/api/threads/${id}/promote`, { title: 'Bot name' });
  assert.equal(lost.body.thread.title, 'My name');

  // Without a title: titled from the newest assistant text at once.
  const bare = await routineRun(s, 'SAY:Northwind sign-in errors are up.\nMore detail.');
  await settled(s, bare);
  const res = await s.api('POST', `/api/threads/${bare}/promote`, {});
  assert.equal(res.body.thread.promoted, true);
  assert.equal(res.body.thread.title, 'Northwind sign-in errors are up.');
  assert.doesNotMatch(res.body.thread.title, /^Heartbeat/);

  // A thread with no routine: 200, unchanged. Unknown thread: 404.
  const mine = await s.api('POST', '/api/threads', { bot: 'brief', text: 'SAY:ok' });
  await settled(s, mine.body.id);
  const plain = await s.api('POST', `/api/threads/${mine.body.id}/promote`, { title: 'Nope' });
  assert.deepEqual([plain.status, plain.body.thread.promoted, plain.body.thread.routine, plain.body.thread.title], [200, false, null, 'SAY:ok']);
  assert.equal((await s.api('POST', '/api/threads/thr_nope/promote', {})).status, 404);
}));

test('NO_REPLY still deletes a routine thread, promoted or not', withServer({}, async (s) => {
  const id = await routineRun(s, 'SAY:NO_REPLY');
  assert.equal((await settled(s, id)).deleted, true);
  assert.equal((await s.api('GET', `/api/threads/${id}`)).status, 404);
  assert.equal(s.pingu.store.listThreads({ routine: 'any' }).length, 0);
}));

test('retitle: a promoted routine thread is titled from the report (generated, then the fallback, never over a rename)', withServer({ generateTitles: true }, async (s) => {
  const id = await routineRun(s, 'SAY:Priya wants a wholesale delivery quote.\nTITLE_SAYS:Priya:_wholesale_delivery_quote\nNEEDS_OWNER');
  assert.match((await get(s, id)).title, /^Heartbeat/, 'before the run ends');
  await settled(s, id);
  await titlesDone(s);
  await waitFor(async () => (await get(s, id)).title === 'Priya: wholesale delivery quote', { message: 'the generated title' });
  assert.equal(raw(s, id).titleSource, 'generated');
  const reportCalls = s.calls().filter((c) => c.event === 'start' && c.args.includes('--no-session-persistence'));
  assert.equal(reportCalls.length, 1);
  assert.match(reportCalls[0].prompt, /Priya wants a wholesale delivery quote/);
  assert.match(reportCalls[0].prompt, /newest report/);

  // 2. The title call fails: the first line of the reply stays, never the routine name and time.
  const failing = await routineRun(s, 'SAY:Deposit order 4411 is late.\nTITLE_FAIL\nNEEDS_OWNER');
  await settled(s, failing);
  await titlesDone(s);
  const f = await get(s, failing);
  assert.equal(f.title, 'Deposit order 4411 is late.');
  assert.equal(raw(s, failing).titleSource, 'auto');

  // 3. A refusal is not a title either.
  const refused = await routineRun(s, 'SAY:Acme stock is low.\nTITLE_REFUSE\nNEEDS_OWNER');
  await settled(s, refused);
  await titlesDone(s);
  assert.equal((await get(s, refused)).title, 'Acme stock is low.');

  const racing = await routineRun(s, 'SAY:Something happened.\nTITLE_DELAY:400\nTITLE_SAYS:Bot_title\nNEEDS_OWNER');
  await settled(s, racing);
  await s.api('PATCH', `/api/threads/${racing}`, { title: 'Alex called this' });
  await titlesDone(s);
  assert.equal((await get(s, racing)).title, 'Alex called this');
  assert.equal(raw(s, racing).titleSource, 'renamed');

  // 5. Promoted with no run going (a bot's promote call): at once from the newest assistant text, then generated.
  const calm = await routineRun(s, 'SAY:Northwind sign-in errors are up.\nTITLE_SAYS:Northwind_sign-in_errors');
  await settled(s, calm);
  assert.match((await get(s, calm)).title, /^Heartbeat/);
  const res = await s.api('POST', `/api/threads/${calm}/promote`, {});
  assert.equal(res.body.thread.title, 'Northwind sign-in errors are up.');
  await titlesDone(s);
  await waitFor(async () => (await get(s, calm)).title === 'Northwind sign-in errors', { message: 'the generated title' });
  assert.equal(raw(s, calm).titleSource, 'generated');

  // 6. A thread promoted with a title is not retitled.
  const given = await routineRun(s, 'SAY:Report.\nTITLE_SAYS:Other_title');
  await settled(s, given);
  await s.api('POST', `/api/threads/${given}/promote`, { title: 'My topic' });
  await titlesDone(s);
  assert.equal((await get(s, given)).title, 'My topic');

  // 7. A plain run in Routines never calls the titler.
  const before = s.calls().filter((c) => c.args?.includes('--no-session-persistence')).length;
  const idle = await routineRun(s, 'SAY:Nothing new.');
  await settled(s, idle);
  assert.equal(s.calls().filter((c) => c.args?.includes('--no-session-persistence')).length, before);
}));

test('retitle: Alex writing into the thread titles it from the newest report', withServer({ generateTitles: true }, async (s) => {
  const id = await routineRun(s, 'SAY:Customer X cannot sign in.\nTITLE_SAYS:Customer_X_sign-in');
  await settled(s, id);
  await s.api('POST', `/api/threads/${id}/messages`, { text: 'SAY:Looking into it.' });
  assert.equal((await get(s, id)).promoted, true);
  await settled(s, id);
  await titlesDone(s);
  const title = (await get(s, id)).title;
  assert.doesNotMatch(title, /^Heartbeat/);
}));

test('retitle: PATCH needsYou on an In-Routines thread promotes it and titles it from the newest reply', withServer({ generateTitles: true }, async (s) => {
  const id = await routineRun(s, 'SAY:Priya wants a wholesale delivery quote.\nTITLE_SAYS:Priya:_wholesale_delivery_quote');
  await settled(s, id);
  assert.deepEqual([(await get(s, id)).promoted, raw(s, id).titleSource], [false, 'routine']);
  const res = await s.api('PATCH', `/api/threads/${id}`, { needsYou: true });
  assert.equal(res.status, 200);
  assert.equal(res.body.promoted, true);
  assert.equal((await get(s, id)).title, 'Priya wants a wholesale delivery quote.', 'the newest reply, at once');
  await titlesDone(s);
  await waitFor(async () => (await get(s, id)).title === 'Priya: wholesale delivery quote', { message: 'the generated title' });
  assert.equal(raw(s, id).titleSource, 'generated');
}));

test('retitle: a restart-failed routine run is titled "<routine title> failed", without a Titler call', withServer({ generateTitles: true, resumeInterrupted: false }, async (s) => {
  const { store, runner } = s.pingu;
  const thread = store.createThread({ bot: 'brief', title: 'Heartbeat 09:03', titleSource: 'routine', routine: 'heartbeat', model: 'claude-sonnet-5-5', effort: 'low', source: 'heartbeat', sessionId: crypto.randomUUID() });
  store.addMessage({ threadId: thread.id, role: 'user', text: 'SAY:original', meta: { source: 'heartbeat' }, pending: false });
  store.updateThread(thread.id, { status: 'running' });
  runner.recover();
  const t = raw(s, thread.id);
  assert.deepEqual([t.title, t.titleSource, t.promoted, t.status], ['Heartbeat 09:03 failed', 'generated', true, 'failed']);
  assert.equal(s.pingu.titler.inflight.size, 0, 'no title call');
  assert.equal(existsSync(join(s.root, 'claude.log')), false, 'claude was never started');
}));

test('a report whose routine parent was deleted starts In Routines, and an urgent run still promotes it', withServer({}, async (s) => {
  const parent = await routineRun(s, 'SAY:Delegating.');
  await settled(s, parent);
  const gate = join(s.root, 'gate-routine-child');
  const res = await s.api('POST', '/api/runs', { bot: 'acme-lead', text: `GATE:${gate} SAY:The final result.`, source: 'bot:brief', parentThreadId: parent });
  assert.equal(res.status, 200, JSON.stringify(res.body));
  const childId = res.body.threadId;
  await waitFor(() => s.pingu.runner.active.has(childId), { message: 'child running' });
  assert.equal(raw(s, childId).parentRoutine, 'heartbeat');
  assert.equal(raw(s, childId).routine, null, 'the child itself is no routine thread');
  await s.api('DELETE', `/api/threads/${parent}`);
  writeFileSync(gate, 'open');
  const child = await settled(s, childId);
  const replacement = child.thread.parentThreadId;
  assert.notEqual(replacement, parent);
  await settled(s, replacement);
  const r = raw(s, replacement);
  assert.deepEqual([r.routine, r.promoted, r.titleSource, r.bot], ['heartbeat', false, 'routine', 'brief']);
  assert.match(r.title, /^Report from /);
  assert.ok(s.pingu.store.listThreads({ routine: 'heartbeat' }).some((t) => t.id === replacement));
  assert.ok(!(await s.api('GET', '/api/inbox')).body.some((t) => t.id === replacement));

  await s.api('POST', '/api/runs', { bot: 'brief', threadId: replacement, text: 'SAY:Needs a decision.\nNEEDS_OWNER', source: 'heartbeat' });
  assert.equal((await settled(s, replacement)).thread.promoted, true);
}));

test('listing: ?routine=<id> and ?routine=any, newest first, promoted or not', withServer({}, async (s) => {
  const a = await routineRun(s, 'SAY:one');
  await settled(s, a);
  const b = await routineRun(s, 'SAY:two\nNEEDS_OWNER');
  await settled(s, b);
  const c = await routineRun(s, 'SAY:three', { routine: 'watch' });
  await settled(s, c);
  const plain = await s.api('POST', '/api/threads', { bot: 'brief', text: 'SAY:mine' });
  await settled(s, plain.body.id);
  // Spread the times so the order doesn't depend on the clock.
  s.pingu.store.updateThread(a, { updatedAt: '2026-11-21T01:00:00.000Z' });
  s.pingu.store.updateThread(b, { updatedAt: '2026-11-21T02:00:00.000Z' });
  s.pingu.store.updateThread(c, { updatedAt: '2026-11-21T03:00:00.000Z' });

  const ids = async (query) => (await s.api('GET', `/api/threads?${query}`)).body.map((t) => t.id);
  assert.deepEqual(await ids('routine=heartbeat'), [b, a]);
  assert.deepEqual(await ids('routine=watch'), [c]);
  assert.deepEqual(await ids('routine=any'), [c, b, a]);
  assert.deepEqual(await ids('routine=heartbeat&limit=1'), [b]);
  assert.deepEqual(await ids('routine=nope'), []);
  assert.ok((await ids('')).includes(plain.body.id), 'the plain list still has the thread without a routine');

  s.pingu.store.updateThread(a, { archived: true });
  assert.deepEqual(await ids('routine=heartbeat'), [b], 'archived ones are left out unless asked for');
  assert.deepEqual(await ids('routine=heartbeat&archived=true'), [a], 'archived=1 lists the archived ones');
}));

test('GET /api/routines: unread counts In-Routines, unread, non-archived threads', withServer({}, async (s) => {
  const find = async (id) => (await s.api('GET', '/api/routines')).body.find((r) => r.id === id);
  assert.equal((await find('heartbeat')).unread, 0);
  const a = await routineRun(s, 'SAY:one');
  const b = await routineRun(s, 'SAY:two');
  await settled(s, a);
  await settled(s, b);
  const watch = await routineRun(s, 'SAY:three', { routine: 'watch' });
  await settled(s, watch);
  assert.equal((await find('heartbeat')).unread, 2);
  assert.equal((await find('watch')).unread, 1);
  assert.equal((await find('brief')).unread, 0);

  await s.api('PATCH', `/api/threads/${a}`, { unread: false });
  assert.equal((await find('heartbeat')).unread, 1, 'read ones are not counted');
  await s.api('POST', `/api/threads/${b}/promote`, {});
  assert.equal((await find('heartbeat')).unread, 0, 'a promoted thread is in a bot list, not In Routines');
  assert.equal((await find('heartbeat')).lastThreadId, null, 'lastThreadId still comes from the recorded last run, not from threads');
}));

test('GET /api/watch: In-Routines threads are left out of cos and the unread list until promoted', withServer({}, async (s) => {
  const id = await routineRun(s, 'SAY:All quiet.', { bot: 'chief-of-staff' });
  await settled(s, id);
  const mine = await s.api('POST', '/api/threads', { bot: 'chief-of-staff', text: 'SAY:mine' });
  await settled(s, mine.body.id);
  const watch = async () => (await s.api('GET', '/api/watch')).body;
  let w = await watch();
  assert.deepEqual(w.cos.map((r) => r.id), [mine.body.id]);
  assert.ok(!w.threads.some((r) => r.id === id));

  await s.api('POST', `/api/threads/${id}/promote`, { title: 'Priya: wholesale delivery quote' });
  w = await watch();
  assert.deepEqual(w.cos.map((r) => r.id).sort(), [id, mine.body.id].sort());
  assert.ok(w.threads.some((r) => r.id === id), 'unread and promoted: in the unread list too');
}));

test('the run preamble tells an In-Routines run about Routines and bin/pingu-promote', withServer({}, async (s) => {
  const a = await routineRun(s, 'SAY:ok');
  await settled(s, a);
  const mine = await s.api('POST', '/api/threads', { bot: 'brief', text: 'SAY:ok' });
  await settled(s, mine.body.id);
  const promoted = await routineRun(s, 'SAY:ok', { routine: 'brief' });
  await settled(s, promoted);
  const starts = s.calls().filter((c) => c.event === 'start');
  const system = (threadId) => JSON.stringify(starts.find((c) => c.env.PINGU_THREAD_ID === threadId).args);
  assert.match(system(a), /Routines view/);
  assert.match(system(a), /pingu-promote/);
  assert.match(system(a), /NO_REPLY still deletes it/);
  assert.doesNotMatch(system(mine.body.id), /Routines view/);
  assert.doesNotMatch(system(promoted), /Routines view/, 'a promoted thread is not In Routines');
}));

test('thread rules and helpers agree', () => {
  assert.equal(isInRoutines({ routine: 'x', promoted: false }), true);
  assert.equal(isInRoutines({ routine: 'x', promoted: true }), false);
  assert.equal(isInRoutines({ routine: null, promoted: false }), false);
  assert.equal(isInRoutines(undefined), false);
  const store = new Store(':memory:');
  const make = (title, fields) => store.createThread({ bot: 'brief', title, model: 'm', effort: 'low', source: 'schedule', sessionId: title, ...fields });
  const plain = make('plain', {});
  const inside = make('inside', { routine: 'heartbeat' });
  const outside = make('outside', { routine: 'heartbeat', promoted: true });
  const sql = store.db.prepare(`SELECT t.id FROM threads t WHERE ${SQL_NOT_IN_ROUTINES}`).all().map((r) => r.id).sort();
  assert.deepEqual(sql, [plain.id, outside.id].sort());
  for (const t of [plain, inside, outside]) assert.equal(sql.includes(t.id), !isInRoutines(store.getThread(t.id)));
  // promoteThread is idempotent, only for routine threads.
  assert.equal(store.promoteThread(plain.id, 'flag'), false);
  assert.equal(store.promoteThread(outside.id, 'flag'), false);
  assert.equal(store.promoteThread(inside.id, 'flag'), true);
  assert.equal(store.promoteThread(inside.id, 'flag'), false);
  assert.equal(store.getThread(plain.id).promoted, false);
  assert.equal(store.getThread(inside.id).promoted, true);
  assert.ok(store.getThread(inside.id).promotedAt);
  // needsYou promotes through updateThread, whoever sets it.
  const second = make('second', { routine: 'watch' });
  store.updateThread(second.id, { needsYou: true });
  assert.equal(store.getThread(second.id).promoted, true);
  store.close();
});

test('routine helpers: schedules.json lookup and the provisional title', () => {
  const dir = mkdtempSync(join(tmpdir(), 'pingu-routine-'));
  writeFileSync(join(dir, 'schedules.json'), JSON.stringify(SCHEDULES));
  writeFileSync(join(dir, 'pingu.env'), 'PINGU_TZ=Europe/Lisbon\n');
  assert.equal(routineEntry(dir, 'heartbeat').name, 'Heartbeat');
  assert.equal(routineEntry(dir, '_note'), null);
  assert.equal(routineEntry(dir, 'nope'), null);
  assert.equal(routineEntry(dir, '../x'), null);
  assert.equal(routineEntry(join(dir, 'missing'), 'heartbeat'), null);
  assert.equal(routineTitle(dir, 'brief', routineEntry(dir, 'brief'), new Date('2031-06-21T02:03:00Z')), 'Morning brief 03:03');
  assert.equal(routineTitle(dir, 'x', null, new Date('2031-06-21T02:03:00Z')), 'x 03:03');
});

test('migration: a database from before routines keeps its threads unchanged', () => {
  const dir = mkdtempSync(join(tmpdir(), 'pingu-db-'));
  const file = join(dir, 'old.db');
  const old = new DatabaseSync(file);
  old.exec(`CREATE TABLE threads (
    id TEXT PRIMARY KEY, bot TEXT NOT NULL, title TEXT NOT NULL, model TEXT NOT NULL, effort TEXT NOT NULL,
    status TEXT NOT NULL DEFAULT 'idle', unread INTEGER NOT NULL DEFAULT 0, needsYou INTEGER NOT NULL DEFAULT 0,
    archived INTEGER NOT NULL DEFAULT 0, pinned INTEGER NOT NULL DEFAULT 0, source TEXT NOT NULL,
    account TEXT, preview TEXT NOT NULL DEFAULT '', createdAt TEXT NOT NULL, updatedAt TEXT NOT NULL,
    sessionId TEXT NOT NULL, sessionDir TEXT, parentThreadId TEXT, fast INTEGER NOT NULL DEFAULT 0
  )`);
  old.exec(`INSERT INTO threads (id, bot, title, model, effort, source, needsYou, createdAt, updatedAt, sessionId) VALUES ('thr_old', 'brief', 'Old', 'm', 'low', 'heartbeat', 1, 'x', 'x', 's')`);
  old.close();
  const store = new Store(file);
  const thread = store.getThread('thr_old');
  assert.deepEqual([thread.routine, thread.promoted, thread.promotedAt], [null, false, null]);
  assert.equal(isInRoutines(thread), false, 'an existing thread is never In Routines');
  assert.equal(thread.needsYou, true);
  assert.deepEqual(store.listThreads({}).map((t) => t.id), ['thr_old']);
  assert.deepEqual(store.listThreads({ routine: 'any' }), []);
  assert.equal(store.promoteThread('thr_old', 'flag'), false);
  store.close();
  new Store(file).close(); // opening it again is fine
});

test('bin/pingu-promote: usage, thread default, title, exit codes', withServer({}, async (s) => {
  const help = await promoteCli(s, ['--help']);
  assert.deepEqual([help.code, help.stdout], [0, 'usage: pingu-promote [--thread <id>] [--title <what it is about>]']);
  assert.equal((await promoteCli(s, [])).code, 2, 'no thread outside a run');
  assert.equal((await promoteCli(s, ['--bogus'])).code, 2);
  assert.equal((await promoteCli(s, ['--thread', 'x', '--title', ' '])).code, 2);
  assert.equal((await promoteCli(s, ['--thread', 'thr_nope'])).code, 4);

  const id = await routineRun(s, 'SAY:Priya asked.');
  await settled(s, id);
  const out = await promoteCli(s, ['--thread', id, '--title', 'Priya: wholesale delivery quote']);
  assert.deepEqual([out.code, out.stdout], [0, 'Priya: wholesale delivery quote']);
  assert.equal((await get(s, id)).promoted, true);

  // Inside a run the thread comes from $PINGU_THREAD_ID.
  const second = await routineRun(s, 'SAY:Another.');
  await settled(s, second);
  const env = await promoteCli(s, ['--title', 'Northwind sign-in errors'], { PINGU_THREAD_ID: second });
  assert.deepEqual([env.code, env.stdout], [0, 'Northwind sign-in errors']);
  assert.equal((await get(s, second)).promoted, true);
  const again = await promoteCli(s, [], { PINGU_THREAD_ID: second });
  assert.deepEqual([again.code, again.stdout], [0, 'Northwind sign-in errors'], 'idempotent');
}));

test('bin/pingu-send --routine, and the PINGU_ROUTINE default outside a bot run', async () => {
  const bodies = [];
  const stub = createServer((req, res) => {
    let data = '';
    req.on('data', (c) => (data += c));
    req.on('end', () => {
      if (req.method === 'POST' && data) bodies.push(JSON.parse(data));
      res.end(JSON.stringify({ threadId: 'thr_x' }));
    });
  });
  await new Promise((resolve) => stub.listen(0, '127.0.0.1', resolve));
  const send = (args, env = {}) =>
    new Promise((resolve) => {
      const child = execFile(PINGU_SEND, args, { env: { ...process.env, PINGU_URL: `http://127.0.0.1:${stub.address().port}`, PINGU_BOT: '', PINGU_THREAD_ID: '', PINGU_ROUTINE: '', ...env } }, (error, stdout, stderr) =>
        resolve({ code: error?.code ?? 0, stdout: stdout.trim(), stderr }),
      );
      child.stdin.end('hi');
    });
  try {
    assert.equal((await send(['brief', '--source', 'schedule', '--routine', 'brief'])).code, 0);
    assert.equal(bodies.at(-1).routine, 'brief');
    assert.equal((await send(['brief'], { PINGU_ROUTINE: 'heartbeat' })).code, 0);
    assert.equal(bodies.at(-1).routine, 'heartbeat', 'default from PINGU_ROUTINE');
    assert.equal((await send(['brief', '--routine', 'watch'], { PINGU_ROUTINE: 'heartbeat' })).code, 0);
    assert.equal(bodies.at(-1).routine, 'watch', 'the flag wins');
    assert.equal((await send(['brief'])).code, 0);
    assert.equal(bodies.at(-1).routine, undefined, 'no routine without either');
    await send(['brief'], { PINGU_ROUTINE: 'heartbeat', PINGU_BOT: 'chief-of-staff' });
    assert.equal(bodies.at(-1).routine, undefined, 'inside a bot run the default does not apply');
    await send(['brief', '--thread', 'thr_1'], { PINGU_ROUTINE: 'heartbeat' });
    assert.equal(bodies.at(-1).routine, undefined, 'a follow-up to a thread is never tagged');
    const help = await send(['--help']);
    assert.match(help.stdout + help.stderr, /--routine ID/);
  } finally {
    stub.close();
  }
});
