import assert from 'node:assert/strict';
import { execFile } from 'node:child_process';
import { writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { after, before, describe, test } from 'node:test';
import { fileURLToPath } from 'node:url';
import { isUrgentReport } from '../runner.mjs';
import { settled, startServer, waitFor } from './helpers.mjs';

const PINGU_SEND = fileURLToPath(new URL('../../bin/pingu-send', import.meta.url));

test('isUrgentReport', () => {
  assert.equal(isUrgentReport('Done. All green.'), false);
  assert.equal(isUrgentReport('  FAILED: Something broke'), true);
  assert.equal(isUrgentReport('Result\n\nNEEDS_OWNER'), true);
  assert.equal(isUrgentReport('| # | Question | My recommendation |\n|---|---|---|\n| Q?1 | Send? | Yes |'), true);
  assert.equal(isUrgentReport('| Q?12|x|'), true);
  assert.equal(isUrgentReport('Not failed: FAILED: later in the text'), false);
  assert.equal(isUrgentReport('A Q?1 mention without a table'), false);
  assert.equal(isUrgentReport(undefined), false);
});

test("the drain prompt names the Chief of Staff's step 5 only in the Chief of Staff's thread", async () => {
  const s = await startServer({ config: { batchReportBots: ['chief-of-staff', 'acme-lead'] } });
  try {
    const drainPrompt = async (bot) => {
      const created = await s.api('POST', '/api/runs', { bot, text: 'SAY:On it', title: `Drain ${bot}`, source: 'heartbeat' });
      const id = created.body.threadId;
      await settled(s, id);
      s.pingu.store.addMessage({ threadId: id, role: 'user', text: 'Report from Brief (x):\n\nSAY:Handled END_SAY', meta: { source: 'bot:brief' }, pending: 'held' });
      await s.api('POST', '/api/drain');
      await waitFor(() => s.calls().filter((c) => c.event === 'start' && c.env.PINGU_THREAD_ID === id).length === 2, { message: 'drain run' });
      await settled(s, id);
      return s.calls().filter((c) => c.event === 'start' && c.env.PINGU_THREAD_ID === id).at(-1).prompt;
    };
    assert.match(await drainPrompt('chief-of-staff'), /Handle them together \(roles\/chief-of-staff\.md step 5\)\.$/);
    const lead = await drainPrompt('acme-lead');
    assert.match(lead, /Drain: 1 report arrived since the last run\. Handle them together\.$/);
    assert.ok(!lead.includes('chief-of-staff.md'));
  } finally {
    await s.close();
  }
});

describe('batched reports to the Chief of Staff', () => {
  let s;

  const sendFrom = (parentId, callerBot, args, input) =>
    new Promise((resolve) => {
      const env = { ...process.env, PINGU_URL: s.url, PINGU_THREAD_ID: parentId, PINGU_BOT: callerBot };
      const child = execFile(PINGU_SEND, args, { env }, (error, stdout) => resolve({ code: error?.code ?? 0, stdout: stdout.trim() }));
      child.stdin.end(input);
    });
  const quiet = (ms = 300) => new Promise((r) => setTimeout(r, ms));
  const getThread = async (id) => (await s.api('GET', `/api/threads/${id}`)).body;
  const held = async (id) => (await getThread(id)).thread.pendingReports;
  const starts = (id) => s.calls().filter((c) => c.event === 'start' && c.env.PINGU_THREAD_ID === id);
  const systemPrompt = (call) => call.args[call.args.indexOf('--append-system-prompt') + 1];
  const newCos = async (title) => {
    const created = await s.api('POST', '/api/runs', { bot: 'chief-of-staff', text: 'SAY:On it', title, source: 'heartbeat' });
    await settled(s, created.body.threadId);
    return created.body.threadId;
  };
  // A CoS run that stays active for `ms` answering `source`; resolves with the thread id once it is running.
  const busyCos = async (title, source, ms = 4000) => {
    const text = `SLEEP:${ms} SAY:Working`;
    let id;
    if (source === 'steve') id = (await s.api('POST', '/api/threads', { bot: 'chief-of-staff', text, title })).body.id;
    else id = (await s.api('POST', '/api/runs', { bot: 'chief-of-staff', text, title, source })).body.threadId;
    await waitFor(() => s.pingu.runner.active.has(id) && starts(id).length > 0, { message: 'cos run active' });
    return id;
  };
  const age = (id, hours) =>
    s.pingu.store.db.prepare(`UPDATE messages SET createdAt = ? WHERE threadId = ? AND json_extract(meta, '$.source') = 'steve'`).run(new Date(Date.now() - hours * 3600_000).toISOString(), id);
  // Runs a child to completion and returns its id.
  const child = async (parent, bot, input, title) => {
    const sent = await sendFrom(parent, 'chief-of-staff', [bot, '--title', title], input);
    assert.equal(sent.code, 0);
    await settled(s, sent.stdout);
    return sent.stdout;
  };

  before(async () => {
    s = await startServer();
  });
  after(() => s.close());

  test('a routine report is held: no parent run, message stored, count shown', async () => {
    const parent = await newCos('Hold one');
    const before = starts(parent).length;
    const events = [];
    const onUpdate = (t) => events.push(t);
    s.pingu.bus.on('thread.updated', onUpdate);
    const childId = await child(parent, 'acme-lead', 'SAY:All quiet in Acme.', 'Weekly check');
    await quiet();
    s.pingu.bus.off('thread.updated', onUpdate);

    assert.equal(starts(parent).length, before, 'no parent run started');
    const { thread, messages } = await getThread(parent);
    assert.equal(thread.pendingReports, 1);
    assert.equal(thread.status, 'idle');
    assert.ok(messages.some((m) => m.meta.childThreadId === childId && /All quiet in Acme/.test(m.text)));
    assert.ok(events.some((t) => t.id === parent && t.pendingReports === 1), 'thread.updated carries the count');
    assert.equal((await s.api('GET', '/api/threads')).body.find((t) => t.id === parent).pendingReports, 1);
    s.pingu.store.takeHeld(parent);
    s.pingu.store.settleHeld(parent, true);
  });

  test('held reports go back to held when the run that took them fails or the server restarts', async () => {
    const parent = await newCos('Hold through failure');
    await child(parent, 'acme-lead', 'SAY:Report gamma', 'G');
    assert.equal(await held(parent), 1);
    await s.api('POST', `/api/threads/${parent}/messages`, { text: 'CRASH' });
    const failed = await settled(s, parent);
    assert.equal(failed.thread.status, 'failed');
    assert.match(starts(parent).at(-1).prompt, /Report gamma/, 'the failed run did see them');
    assert.equal(failed.thread.pendingReports, 1, 'but they are held again for the next run');

    // A restart mid-run: in-flight reports are held again by recover().
    assert.equal(s.pingu.store.takeHeld(parent).length, 1);
    assert.equal(await held(parent), 0);
    s.pingu.store.settleHeld(null, false);
    assert.equal(await held(parent), 1);
    s.pingu.store.takeHeld(parent);
    s.pingu.store.settleHeld(parent, true);
  });

  test('Alex sending a message absorbs held reports', async () => {
    const parent = await newCos('Hold two');
    await child(parent, 'acme-lead', 'SAY:Report alpha', 'A');
    await child(parent, 'brief', 'SAY:Report beta', 'B');
    assert.equal(await held(parent), 2);
    await s.api('POST', `/api/threads/${parent}/messages`, { text: 'SAY:Thanks' });
    await settled(s, parent);
    const prompt = starts(parent).at(-1).prompt;
    assert.match(prompt, /^Reports that arrived since your last run \(2\), held for batching:/);
    assert.match(prompt, /Report alpha[\s\S]*---[\s\S]*Report beta/);
    assert.match(prompt, /SAY:Thanks$/);
    assert.equal(await held(parent), 0);
    // Absorbed reports stay in the thread's history and don't come back.
    assert.equal((await getThread(parent)).messages.filter((m) => m.meta.childThreadId).length, 2);
  });

  const urgent = [
    ['a FAILED child', 'CRASH', /FAILED: Something broke/],
    ['a NEEDS_OWNER report', 'SAY:Need a call.\nNEEDS_OWNER', /Need a call\./],
    ['a provisional question table', 'SAY:Options.\n\n| # | Question | My recommendation |\n|---|---|---|\n| Q?1 | Ship? | Yes |', /\| Q\?1 \| Ship\? \| Yes \|/],
  ];
  for (const [name, input, expected] of urgent) {
    test(`${name} starts a parent run now and brings the held reports with it`, async () => {
      const parent = await newCos(`Urgent: ${name}`);
      await child(parent, 'acme-lead', 'SAY:Routine earlier', 'Routine');
      assert.equal(await held(parent), 1);
      const before = starts(parent).length;
      const childId = await child(parent, 'acme-lead', input, 'Urgent one');
      await waitFor(async () => (await getThread(parent)).messages.some((m) => m.meta.childThreadId === childId), { message: 'report' });
      await settled(s, parent);
      const runs = starts(parent);
      assert.equal(runs.length, before + 1);
      assert.match(runs.at(-1).prompt, /held for batching:[\s\S]*Routine earlier[\s\S]*---[\s\S]*Report from Acme Lead \(Urgent one\)/);
      assert.match(runs.at(-1).prompt, expected);
      assert.equal(await held(parent), 0);
    });
  }

  test('POST /api/drain starts one run per thread with held reports', async () => {
    const empty = await s.api('POST', '/api/drain');
    assert.deepEqual([empty.status, empty.body], [200, { threads: [] }]);

    const one = await newCos('Drain one');
    const three = await newCos('Drain three');
    await child(one, 'acme-lead', 'SAY:Solo report', 'Solo');
    for (const n of [1, 2, 3]) await child(three, 'brief', `SAY:Triple ${n}`, `T${n}`);
    const [beforeOne, beforeThree] = [starts(one).length, starts(three).length];

    const res = await s.api('POST', '/api/drain');
    assert.equal(res.status, 200);
    const byId = Object.fromEntries(res.body.threads.map((t) => [t.id, t.reports]));
    assert.equal(byId[one], 1);
    assert.equal(byId[three], 3);
    await settled(s, one);
    await settled(s, three);

    assert.equal(starts(one).length, beforeOne + 1);
    assert.equal(starts(three).length, beforeThree + 1);
    const call = starts(three).at(-1);
    assert.match(call.prompt, /^Reports that arrived since your last run \(3\)/);
    assert.match(call.prompt, /Triple 1[\s\S]*Triple 2[\s\S]*Triple 3/);
    assert.match(call.prompt, /Drain: 3 reports arrived since the last run\. Handle them together \(roles\/chief-of-staff\.md step 5\)\.$/);
    assert.match(systemPrompt(call), /hourly drain of batched reports/);
    assert.equal(await held(three), 0);
    const { thread, messages } = await getThread(three);
    const drainMessage = messages.find((m) => m.meta.source === 'drain');
    assert.equal(drainMessage.role, 'user');
    assert.equal(thread.status, 'idle');

    const again = await s.api('POST', '/api/drain');
    assert.deepEqual(again.body, { threads: [] });
  });

  // A held report whose text makes the fake answer the drain turn (END_SAY stops the reply before the drain text).
  const holdReport = (threadId, say) =>
    s.pingu.store.addMessage({ threadId, role: 'user', text: `Report from Acme Lead (Held):\n\n${say} END_SAY`, meta: { source: 'bot:acme-lead' }, pending: 'held' });
  const watch = (name) => {
    const seen = [];
    const on = (e) => seen.push(e);
    s.pingu.bus.on(name, on);
    return { seen, stop: () => s.pingu.bus.off(name, on) };
  };

  test('the drain message carries its report count and never becomes the preview', async () => {
    const parent = await newCos('Drain meta');
    holdReport(parent, 'SAY:Handled');
    holdReport(parent, 'SAY:Handled');
    await s.api('POST', '/api/drain');
    await settled(s, parent);
    const { thread, messages } = await getThread(parent);
    assert.equal(messages.find((m) => m.meta.source === 'drain').meta.reports, 2);
    assert.equal(thread.preview, 'Handled'); // the run's reply, not the "Drain: 2 reports" prompt
  });

  test('a drain turn that answers NO_REPLY removes the drain message and its activity, keeps held reports', async () => {
    const parent = await newCos('Drain quiet');
    holdReport(parent, 'NARRATE SAY:NO_REPLY');
    const preview = (await getThread(parent)).thread.preview; // the held report's, as for any stored report
    const created = watch('message.created');
    const deleted = watch('message.deleted');
    const updates = watch('thread.updated');
    await s.api('POST', '/api/drain');
    await waitFor(() => starts(parent).length === 2, { message: 'drain run' });
    await settled(s, parent);
    created.stop();
    deleted.stop();
    updates.stop();
    const { thread, messages } = await getThread(parent);
    const mine = created.seen.filter((m) => m.threadId === parent && (m.role === 'activity' || m.meta.source === 'drain'));
    const narration = created.seen.filter((m) => m.threadId === parent && m.role === 'assistant');
    assert.ok(mine.some((m) => m.role === 'activity') && mine.some((m) => m.meta.source === 'drain') && narration.length, 'the turn left drain, activity and narration');
    mine.push(...narration);
    for (const m of mine) {
      assert.ok(deleted.seen.some((d) => d.id === m.id && d.threadId === parent), `${m.role} deleted`);
      assert.ok(!messages.some((x) => x.id === m.id));
    }
    assert.equal(messages.filter((m) => m.meta.source === 'bot:acme-lead').length, 1); // the held report stays
    assert.ok(!messages.some((m) => m.role === 'assistant' && m.text === 'Reading the reports.'));
    assert.equal(thread.preview, preview);
    assert.equal(thread.status, 'idle');
    assert.equal(updates.seen.at(-1).preview, preview, 'thread.updated carries the restored preview');
  });

  test('a drain turn with a real reply keeps the drain message and the activity', async () => {
    const parent = await newCos('Drain loud');
    const before = (await getThread(parent)).messages.length;
    holdReport(parent, 'SAY:Handled');
    await s.api('POST', '/api/drain');
    await waitFor(() => starts(parent).length === 2, { message: 'drain run' });
    await settled(s, parent);
    const added = (await getThread(parent)).messages.slice(before);
    assert.deepEqual(added.map((m) => m.role), ['user', 'user', 'activity', 'assistant']); // held report, drain, activity, reply
    assert.equal(added[1].meta.source, 'drain');
  });

  test('drain skips a thread that already has a runnable message', async () => {
    const parent = await newCos('Busy');
    await child(parent, 'acme-lead', 'SAY:Held while busy', 'Held');
    const before = starts(parent).length;
    s.pingu.store.addMessage({ threadId: parent, role: 'user', text: 'SAY:Queued by Alex', meta: { source: 'steve' }, pending: true });
    const res = await s.api('POST', '/api/drain');
    assert.ok(!res.body.threads.some((t) => t.id === parent));
    s.pingu.runner.enqueue(parent);
    await settled(s, parent);
    assert.equal(starts(parent).length, before + 1);
    assert.match(starts(parent).at(-1).prompt, /Held while busy/);
  });

  test('Stop keeps held reports', async () => {
    const parent = await newCos('Stop keeps');
    await child(parent, 'acme-lead', 'SAY:Keep me', 'Keep');
    await s.api('POST', `/api/threads/${parent}/stop`);
    assert.equal(await held(parent), 1);
  });

  test('a restart leaves held reports held', async () => {
    const parent = await newCos('Restart');
    await child(parent, 'acme-lead', 'SAY:Still held', 'Held');
    const before = starts(parent).length;
    s.pingu.runner.recover();
    await quiet();
    assert.equal(starts(parent).length, before);
    assert.equal(await held(parent), 1);
  });

  test('a lead parent still gets an immediate run for a routine report', async () => {
    const created = await s.api('POST', '/api/threads', { bot: 'acme-lead', text: 'SAY:Lead here', title: 'Lead thread' });
    const lead = created.body.id;
    await settled(s, lead);
    const before = starts(lead).length;
    const childId = await child(lead, 'brief', 'SAY:Routine from brief', 'Routine');
    await waitFor(() => starts(lead).length === before + 1, { message: 'lead run' });
    await settled(s, lead);
    assert.match(starts(lead).at(-1).prompt, /Report from Brief \(Routine\):\n\nRoutine from brief$/);
    assert.equal(await held(lead), 0);
    assert.ok((await getThread(lead)).messages.some((m) => m.meta.childThreadId === childId));
  });

  test('a report into a thread Alex wrote in within the window is delivered at once', async () => {
    const created = await s.api('POST', '/api/threads', { bot: 'chief-of-staff', text: 'SAY:Hello Alex', title: 'Alex is here' });
    const parent = created.body.id;
    await settled(s, parent);
    const before = starts(parent).length;
    const childId = await child(parent, 'acme-lead', 'SAY:It is live.', 'Live check');
    await waitFor(() => starts(parent).length === before + 1, { message: 'parent run' });
    await settled(s, parent);
    assert.match(starts(parent).at(-1).prompt, /Report from Acme Lead \(Live check\):\n\nIt is live\.$/);
    assert.equal(await held(parent), 0);
    assert.equal((await getThread(childId)).thread.steveWaiting, false, 'no run was answering Alex');
    // Outside the window the same report is held again.
    age(parent, 4);
    const after = starts(parent).length;
    await child(parent, 'acme-lead', 'SAY:Later.', 'Later check');
    await quiet();
    assert.equal(starts(parent).length, after);
    assert.equal(await held(parent), 1);
    s.pingu.store.takeHeld(parent);
    s.pingu.store.settleHeld(parent, true);
  });

  test('work begun while a run answers Alex is reported at once, even when his message is old', async () => {
    const parent = await busyCos('Alex asked', 'steve');
    age(parent, 5);
    const gate = join(s.root, 'gate-for-owner');
    const sent = await sendFrom(parent, 'chief-of-staff', ['acme-lead', '--title', 'For Alex'], `GATE:${gate} SAY:Done for Alex.`);
    assert.equal(sent.code, 0);
    const childId = sent.stdout;
    assert.equal((await getThread(childId)).thread.steveWaiting, true, 'the thread flag is on while the flagged message is unsettled');
    assert.equal((await getThread(childId)).messages.find((m) => m.role === 'user').meta.steveWaiting, true);
    writeFileSync(gate, 'open');
    await settled(s, childId);
    await settled(s, parent);
    assert.equal(await held(parent), 0);
    const run = starts(parent).at(-1);
    assert.equal(starts(parent).length, 2, 'a second parent run took the report');
    assert.match(run.prompt, /Report from Acme Lead \(For Alex\):\n\nDone for Alex\.$/);
    assert.equal((await getThread(childId)).thread.steveWaiting, false, 'settled: nobody is waiting any more');
    await sendFrom(parent, 'chief-of-staff', ['acme-lead', '--thread', childId], 'SAY:More.');
    await settled(s, childId);
    assert.ok((await getThread(childId)).messages.filter((m) => m.role === 'user').every((m, i) => Boolean(m.meta.steveWaiting) === (i === 0)));
    const idle = await child(parent, 'acme-lead', 'SAY:Idle parent', 'From idle');
    assert.equal((await getThread(idle)).thread.steveWaiting, false);
  });

  test('a routine follow-up from the parent does not clear the Alex-waiting message answered in the same turn', async () => {
    const parent = await busyCos('Alex asked again', 'steve', 1500);
    const gate = join(s.root, 'gate-followup');
    // INTERJECT: the follow-up is read at the tool boundary and answered in the same turn as the first message.
    const sent = await sendFrom(parent, 'chief-of-staff', ['acme-lead', '--title', 'Tell me when done'], `GATE:${gate} INTERJECT SAY:All done.`);
    const childId = sent.stdout;
    await settled(s, parent);
    age(parent, 5);
    const before = starts(parent).length;
    await sendFrom(parent, 'chief-of-staff', ['acme-lead', '--thread', childId], 'SAY:Tell me when it is done.');
    assert.equal((await getThread(childId)).thread.steveWaiting, true, 'the earlier flagged message is still unsettled');
    const follow = (await getThread(childId)).messages.filter((m) => m.role === 'user').at(-1);
    assert.equal(follow.meta.steveWaiting, undefined, 'the follow-up itself is routine');
    await waitFor(() => s.calls().some((c) => c.event === 'received' && c.text.includes('Tell me when it is done')), { message: 'follow-up read by the child' });
    writeFileSync(gate, 'open');
    await settled(s, childId);
    await settled(s, parent);
    assert.equal(starts(parent).length, before + 1, 'the final report started a parent run at once');
    assert.equal(await held(parent), 0, 'not held for the drain');
    assert.match(starts(parent).at(-1).prompt, /Report from Acme Lead \(Tell me when done\):\n\nAll done\.\nTell me when it is done\.$/);
    assert.equal((await getThread(childId)).thread.steveWaiting, false);
  });

  test('routine work from a heartbeat run is still held', async () => {
    const parent = await busyCos('Heartbeat sweep', 'heartbeat');
    const sent = await sendFrom(parent, 'chief-of-staff', ['acme-lead', '--title', 'Routine sweep'], 'SAY:Nothing to see.');
    assert.equal(sent.code, 0);
    assert.equal((await getThread(sent.stdout)).thread.steveWaiting, false);
    await settled(s, sent.stdout);
    await settled(s, parent);
    assert.equal(starts(parent).length, 1, 'no second parent run');
    assert.equal(await held(parent), 1);
    s.pingu.store.takeHeld(parent);
    s.pingu.store.settleHeld(parent, true);
  });

  test('a Alex message waiting behind a routine run does not flag work begun by that run', async () => {
    const parent = await busyCos('Sweep then Alex', 'heartbeat');
    await s.api('POST', `/api/threads/${parent}/messages`, { text: 'SAY:Quick one' }); // a different source class: waits for its own run
    assert.equal(s.pingu.runner.servesOwner(parent), false);
    const sent = await sendFrom(parent, 'chief-of-staff', ['acme-lead', '--title', 'Still routine'], 'SAY:Routine result.');
    assert.equal((await getThread(sent.stdout)).thread.steveWaiting, false);
    await settled(s, sent.stdout);
    await settled(s, parent);
    assert.equal(s.pingu.runner.servesOwner(parent), false, 'idle thread');
    s.pingu.store.takeHeld(parent);
    s.pingu.store.settleHeld(parent, true);
  });

  test('deleting the parent removes its held reports', async () => {
    const parent = await newCos('Delete me');
    await child(parent, 'acme-lead', 'SAY:Bye', 'Bye');
    await s.api('DELETE', `/api/threads/${parent}`);
    assert.equal(s.pingu.store.heldCount(parent), 0);
    assert.ok(!s.pingu.store.heldThreads().includes(parent));
  });
});
