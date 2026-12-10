// Live input: a message sent while a thread's run is going is written into the running claude process.
// Long turns are held open with a GATE:<file> marker (the fake waits until the file exists) rather than a timer.
import assert from 'node:assert/strict';
import { mkdtempSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { describe, test } from 'node:test';
import { loadConfig } from '../config.mjs';
import { settled, startServer, waitFor } from './helpers.mjs';

// A fresh server per test: usage-limit tests cool accounts, and the spawn log is per server.
async function withServer(options, fn) {
  const s = await startServer(options);
  try {
    await fn(s);
  } finally {
    await s.close();
  }
}

const calls = (s) => {
  try {
    return s.calls(); // the log file appears with the first spawn
  } catch {
    return [];
  }
};
const starts = (s, threadId) => calls(s).filter((c) => c.event === 'start' && c.env.PINGU_THREAD_ID === threadId);
const turns = (s) => calls(s).filter((c) => c.event === 'turn');
const replies = (messages) => messages.filter((m) => m.role === 'assistant').map((m) => m.text);
const post = (s, id, text) => s.api('POST', `/api/threads/${id}/messages`, { text });
const spawned = (s, id) => waitFor(() => starts(s, id).length > 0, { message: 'claude to start' });
// The fake logs every stdin line it parses: once it has seen one, it is certain to read it at its next opportunity.
const received = (s, needle) => waitFor(() => calls(s).some((c) => c.event === 'received' && c.text.includes(needle)), { message: `claude to receive ${needle}` });
const gateFile = (s, name = 'gate') => join(s.root, name);
const open = (file) => writeFileSync(file, 'open');
const unreadInDb = (s) => s.pingu.store.db.prepare('SELECT COUNT(*) AS n FROM messages WHERE pending = 4').get().n;

describe('live input', () => {
  test('the first message and each live message carry the clock: now, the run start and its stop', async () => {
    await withServer({ config: { tz: 'Asia/Tokyo', city: 'Tokyo', runTimeoutMs: 3 * 3600_000 } }, async (s) => {
      const gate = gateFile(s);
      const created = await s.api('POST', '/api/threads', { bot: 'brief', text: `GATE:${gate} SAY:one` });
      const id = created.body.id;
      await spawned(s, id);
      await post(s, id, 'SAY:two');
      await received(s, 'SAY:two');
      open(gate);
      await settled(s, id);
      const clock = /^Clock: this message was sent at (\d\d:\d\d) Tokyo; run `date` for the time now\. This run started at (\d\d:\d\d) Tokyo and is stopped at (\d\d:\d\d) Tokyo \(a 3-hour limit\)\./;
      const first = starts(s, id)[0].clock;
      const live = calls(s).find((c) => c.event === 'received' && c.text.includes('SAY:two')).clock;
      const [, now, started, stop] = first.match(clock);
      assert.equal(now, started);
      assert.equal(Number(stop.slice(0, 2)), (Number(started.slice(0, 2)) + 3) % 24);
      assert.equal(live.match(clock)[2], started, 'a live message keeps the run\'s own start and stop');
      assert.equal(live.match(clock)[3], stop);
    });
  });

  test('a message sent during a long turn goes into the same process and gets its own reply', async () => {
    await withServer({}, async (s) => {
      const gate = gateFile(s);
      const created = await s.api('POST', '/api/threads', { bot: 'brief', text: `GATE:${gate} SAY:one` });
      const id = created.body.id;
      await spawned(s, id);
      const second = await post(s, id, 'SAY:two');
      assert.equal(second.status, 201);
      await received(s, 'SAY:two');
      open(gate);

      const { thread, messages } = await settled(s, id);
      assert.equal(starts(s, id).length, 1, 'only one claude spawn');
      assert.ok(starts(s, id)[0].args.includes('--input-format'));
      assert.deepEqual(replies(messages), ['one', 'two']);
      assert.equal(thread.status, 'idle');
      assert.equal(thread.unread, true);
      assert.equal(thread.preview, 'two');
      assert.equal(s.pingu.store.hasPending(id), false);
      assert.equal(unreadInDb(s), 0);

      const user = messages.filter((m) => m.role === 'user');
      assert.equal(user[0].meta.deliveredLive, undefined);
      assert.equal(user[1].meta.deliveredLive, true, 'the app can tell it was delivered live');
      assert.ok(messages.some((m) => m.role === 'activity' && m.meta.deliveredLive && m.meta.messageId === user[1].id));
      const order = messages.map((m) => m.text);
      assert.ok(order.indexOf(`SAY:two`) < order.indexOf('two'));
      const assistant = messages.filter((m) => m.role === 'assistant');
      assert.deepEqual(assistant.map((m) => Math.round(m.meta.costUsd * 1000)), [1, 1], 'each turn reports its own share of the cumulative cost');
      assert.ok(assistant.every((m) => m.meta.durationMs !== undefined && m.meta.account === 'a'));
      assert.equal(turns(s).length, 2);
      assert.ok(calls(s).some((c) => c.event === 'end' && !c.title), 'stdin was closed and the process exited');
      // Every stdin line carries a uuid the CLI echoes back.
      assert.ok(calls(s).filter((c) => c.event === 'received').every((c) => typeof c.uuid === 'string'));
    });
  });

  test('a message read at a tool boundary is answered in the same turn', async () => {
    await withServer({}, async (s) => {
      const gate = gateFile(s);
      const created = await s.api('POST', '/api/threads', { bot: 'brief', text: `INTERJECT GATE:${gate} SAY:one` });
      const id = created.body.id;
      await spawned(s, id);
      const run = s.api('POST', '/api/runs', { threadId: id, text: 'SAY:two', source: 'steve', wait: true });
      await received(s, 'SAY:two');
      open(gate);
      const outcome = await run;
      assert.equal(outcome.status, 200);
      assert.equal(outcome.body.reply, 'one\ntwo', 'the --wait caller gets the reply of the turn that read its message');

      const { thread, messages } = await settled(s, id);
      assert.equal(starts(s, id).length, 1);
      assert.deepEqual(replies(messages), ['one\ntwo']);
      assert.equal(turns(s).length, 1, 'one turn covered both messages');
      assert.equal(thread.status, 'idle');
      assert.equal(messages.filter((m) => m.meta.deliveredLive).length, 2, 'the user message and its activity line');
      assert.equal(unreadInDb(s), 0);
    });
  });

  test('messages that wait are batched into one turn and each one is settled', async () => {
    await withServer({}, async (s) => {
      const gate = gateFile(s);
      const created = await s.api('POST', '/api/threads', { bot: 'brief', text: `GATE:${gate} SAY:one` });
      const id = created.body.id;
      await spawned(s, id);
      await post(s, id, 'SAY:two');
      await post(s, id, 'SAY:three');
      await received(s, 'SAY:three');
      open(gate);
      const { messages } = await settled(s, id);
      assert.equal(starts(s, id).length, 1);
      assert.deepEqual(replies(messages), ['one', 'two\nthree']);
      assert.equal(s.pingu.runner.waiters.size, 0);
      assert.equal(unreadInDb(s), 0);
    });
  });

  test('replays for messages we never wrote are ignored', async () => {
    await withServer({}, async (s) => {
      const gate = gateFile(s);
      const created = await s.api('POST', '/api/threads', { bot: 'brief', text: `STRAY_REPLAY GATE:${gate} SAY:one` });
      const id = created.body.id;
      await spawned(s, id);
      const second = s.api('POST', '/api/runs', { threadId: id, text: 'SAY:two', source: 'steve', wait: true });
      await received(s, 'SAY:two');
      open(gate);
      assert.equal((await second).body.reply, 'two', 'the stray replay did not count as reading our message');
      const { messages } = await settled(s, id);
      assert.deepEqual(replies(messages), ['one', 'two']);
    });
  });

  test('an interim result (stdin open, subagents still running) is not the reply; the last one is', async () => {
    await withServer({}, async (s) => {
      const events = [];
      s.pingu.bus.on('run.ended', (e) => events.push(e));
      const run = await s.api('POST', '/api/runs', { bot: 'brief', text: 'INTERIM SAY:final answer', source: 'steve', wait: true });
      assert.equal(run.body.reply, 'final answer', '--wait gets the final reply, not the interim one');
      const { thread, messages } = await settled(s, run.body.threadId);
      assert.equal(messages.filter((m) => m.role === 'assistant').at(-1).text, 'final answer');
      assert.equal(thread.preview, 'final answer');
      assert.equal(events.length, 1, 'one push for the one run');
      assert.equal(events[0].outcome.reply, 'final answer');
      assert.equal(starts(s, run.body.threadId).length, 1);
    });
  });

  test('a child whose first result is interim reports only its final reply to the parent', async () => {
    await withServer({}, async (s) => {
      const parent = (await s.api('POST', '/api/threads', { bot: 'brief', text: 'SAY:On it' })).body.id;
      await settled(s, parent);
      const child = (await s.api('POST', '/api/runs', { bot: 'acme-lead', text: 'INTERIM SAY:child final', source: 'bot:brief', parentThreadId: parent })).body.threadId;
      await settled(s, child);
      await waitFor(() => s.pingu.store.getMessages(parent).some((m) => m.meta.childThreadId === child), { message: 'report' });
      await settled(s, parent);
      const reports = s.pingu.store.getMessages(parent).filter((m) => m.meta.childThreadId === child);
      assert.equal(reports.length, 1);
      assert.match(reports[0].text, /\n\nchild final$/);
    });
  });

  test('stop kills the process, drops undelivered messages and resolves waiters of delivered ones', async () => {
    await withServer({}, async (s) => {
      const created = await s.api('POST', '/api/threads', { bot: 'brief', text: 'SLEEP:20000 SAY:long' });
      const id = created.body.id;
      await spawned(s, id);
      const delivered = s.api('POST', '/api/runs', { threadId: id, text: 'SAY:delivered', source: 'steve', wait: true });
      await waitFor(() => s.pingu.store.getMessages(id).some((m) => m.meta.deliveredLive), { message: 'live delivery' });
      const deliveredId = s.pingu.store.getMessages(id).find((m) => m.meta.deliveredLive).id;
      // From here the process is not taking input (as after a result or during a retry): messages queue.
      s.pingu.runner.active.get(id).session.accepting = false;
      const queued = await post(s, id, 'SAY:undelivered');
      assert.equal(s.pingu.store.hasPending(id), true);
      assert.equal(s.pingu.store.getMessage(queued.body.id).meta.deliveredLive, undefined);

      const stopped = await s.api('POST', `/api/threads/${id}/stop`);
      assert.equal(stopped.body.status, 'idle');
      assert.deepEqual([(await delivered).body.reply, (await delivered).body.ok], ['Stopped', false]);
      const { thread, messages } = await settled(s, id);
      assert.equal(thread.status, 'idle');
      assert.equal(messages.at(-1).text, 'Stopped');
      assert.equal(s.pingu.store.hasPending(id), false, 'the undelivered message was dropped');
      assert.equal(unreadInDb(s), 0, 'and so was the delivered-but-unread one');
      assert.equal(s.pingu.store.getMessage(deliveredId).meta.deliveredLive, false, 'a message the process never read is not marked delivered');
      assert.equal(starts(s, id).length, 1, 'nothing ran after the stop');
      assert.deepEqual(replies(messages), []);
    });
  });

  test('a message that cannot go in live is queued and runs afterwards, once', async () => {
    await withServer({}, async (s) => {
      const gate = gateFile(s);
      const created = await s.api('POST', '/api/threads', { bot: 'brief', text: `GATE:${gate} SAY:one` });
      const id = created.body.id;
      await spawned(s, id);
      s.pingu.runner.active.get(id).session.accepting = false;
      const queued = await post(s, id, 'SAY:two');
      open(gate);
      const { messages } = await settled(s, id);
      assert.equal(starts(s, id).length, 2);
      assert.deepEqual(replies(messages), ['one', 'two']);
      assert.equal(s.pingu.store.getMessage(queued.body.id).meta.deliveredLive, undefined);
      assert.equal(starts(s, id)[1].args.includes('--resume'), true);
    });
  });

  test("a message from a different kind of source than the run's waits for its own run", async () => {
    await withServer({}, async (s) => {
      const gate = gateFile(s);
      const created = await s.api('POST', '/api/threads', { bot: 'brief', text: `GATE:${gate} SAY:one` });
      const id = created.body.id;
      await spawned(s, id);
      await s.api('POST', '/api/runs', { threadId: id, text: 'SAY:beat', source: 'heartbeat' });
      await post(s, id, 'SAY:behind it');
      assert.equal(s.pingu.store.nextPending(id).text, 'SAY:beat');
      open(gate);
      const { messages } = await settled(s, id);
      assert.equal(starts(s, id).length, 3, "one process per side of the line, in order");
      assert.match(starts(s, id)[1].args[starts(s, id)[1].args.indexOf('--append-system-prompt') + 1], /the heartbeat/);
      assert.deepEqual(replies(messages), ['one', 'beat', 'behind it']);
      assert.ok(messages.every((m) => !m.meta.deliveredLive));
    });
  });

  test('no live input when the run is close to its deadline', async () => {
    await withServer({}, async (s) => {
      const gate = gateFile(s);
      const created = await s.api('POST', '/api/threads', { bot: 'brief', text: `GATE:${gate} SAY:one` });
      const id = created.body.id;
      await spawned(s, id);
      s.pingu.runner.active.get(id).session.deadline = Date.now() + 1000; // the cut-off is a quarter of the 30 s test timeout
      const second = await post(s, id, 'SAY:two');
      assert.equal(s.pingu.store.getMessage(second.body.id).meta.deliveredLive, undefined);
      open(gate);
      const { messages } = await settled(s, id);
      assert.equal(starts(s, id).length, 2);
      assert.deepEqual(replies(messages), ['one', 'two']);
    });
  });

  test('a usage limit still moves the run to the next account', async () => {
    await withServer({}, async (s) => {
      const created = await s.api('POST', '/api/threads', { bot: 'brief', text: 'SAY:first' });
      await settled(s, created.body.id);
      await post(s, created.body.id, 'LIMIT_ON:acct-a SAY:moved');
      const { thread, messages } = await settled(s, created.body.id);
      assert.equal(thread.account, 'b');
      assert.equal(thread.status, 'idle');
      assert.equal(messages.at(-1).text, 'moved');
      assert.equal(messages.at(-1).meta.account, 'b');
      assert.ok(messages.some((m) => m.role === 'activity' && /Account a hit its usage limit.*retrying on b/.test(m.text)));
      assert.ok(!messages.some((m) => m.role === 'error'));
    });
  });

  test('messages unread by a process that hit its limit move to the next account and run once', async () => {
    // Two messages waiting at start (low memory held the run): one is the prompt, one is written right after.
    await withServer({ config: { minAvailableMb: 1536 } }, async (s) => {
      writeFileSync(s.config.memInfoFile, 'MemAvailable:  1000000 kB\n');
      const created = await s.api('POST', '/api/threads', { bot: 'brief', text: 'LIMIT_ON:acct-a SAY:one' });
      const id = created.body.id;
      await post(s, id, 'SAY:two');
      assert.equal(s.pingu.store.nextPending(id).text, 'LIMIT_ON:acct-a SAY:one');
      writeFileSync(s.config.memInfoFile, 'MemAvailable:  8000000 kB\n');
      const { thread, messages } = await settled(s, id);
      assert.equal(thread.account, 'b');
      assert.deepEqual(replies(messages), ['one', 'two']);
      assert.deepEqual(starts(s, id).map((c) => c.configDir), ['acct-a', 'acct-b']);
      assert.ok(!messages.some((m) => m.role === 'error'));
      // The first process kept reading stdin after its limit error; it was killed before it could run the second message too.
      await new Promise((r) => setTimeout(r, 300));
      assert.equal(turns(s).filter((c) => c.prompt.includes('SAY:two')).length, 1, 'the second message ran once');
    });
  });

  test('a failed turn requeues unread messages and kills the process, so they run once', async () => {
    await withServer({ config: { minAvailableMb: 1536 } }, async (s) => {
      writeFileSync(s.config.memInfoFile, 'MemAvailable:  1000000 kB\n');
      const created = await s.api('POST', '/api/threads', { bot: 'brief', text: 'CRASH' });
      const id = created.body.id;
      const second = await post(s, id, 'SAY:after the crash');
      writeFileSync(s.config.memInfoFile, 'MemAvailable:  8000000 kB\n');
      const { messages } = await settled(s, id);
      assert.equal(messages.filter((m) => m.role === 'error').length, 1);
      assert.deepEqual(replies(messages), ['after the crash']);
      assert.equal(starts(s, id).length, 2);
      assert.equal(s.pingu.store.getMessage(second.body.id).meta.deliveredLive, false);
      await new Promise((r) => setTimeout(r, 300));
      assert.equal(turns(s).filter((c) => c.prompt.includes('after the crash')).length, 1, 'ran once, not also in the first process');
    });
  });

  test('NO_REPLY on a live second turn keeps the thread and its unread state, and is not shown', async () => {
    await withServer({}, async (s) => {
      const gate = gateFile(s);
      const run = await s.api('POST', '/api/runs', { bot: 'brief', text: `GATE:${gate} SAY:Done, see PR`, source: 'heartbeat' });
      const id = run.body.threadId;
      await spawned(s, id);
      await s.api('POST', '/api/runs', { threadId: id, text: 'SAY:NO_REPLY', source: 'heartbeat' });
      await received(s, 'NO_REPLY');
      open(gate);
      const { thread, messages } = await settled(s, id);
      assert.equal(starts(s, id).length, 1);
      assert.deepEqual(replies(messages), ['Done, see PR'], 'the NO_REPLY turn leaves no message');
      assert.equal(thread.unread, true, 'the first reply marked it unread; the NO_REPLY turn leaves that alone');
    });
  });

  test('NO_REPLY on the only exchange still deletes the thread and ends the process', async () => {
    await withServer({}, async (s) => {
      const run = await s.api('POST', '/api/runs', { bot: 'brief', text: 'SAY:NO_REPLY', source: 'heartbeat' });
      assert.deepEqual(await settled(s, run.body.threadId), { deleted: true });
      await waitFor(() => s.pingu.runner.active.size === 0, { message: 'the process to exit' });
      assert.equal(s.pingu.store.listThreads({ archived: 'all' }).length, 0);
    });
  });

  test('a child thread reports to its parent for every turn', async () => {
    await withServer({}, async (s) => {
      const parent = (await s.api('POST', '/api/threads', { bot: 'brief', text: 'SAY:On it' })).body.id;
      await settled(s, parent);
      const gate = gateFile(s);
      const child = (await s.api('POST', '/api/runs', { bot: 'acme-lead', text: `GATE:${gate} SAY:first result`, source: 'bot:brief', parentThreadId: parent })).body.threadId;
      await spawned(s, child);
      await s.api('POST', '/api/runs', { threadId: child, text: 'SAY:second result', source: 'bot:brief' });
      await received(s, 'second result');
      open(gate);
      await settled(s, child);
      await waitFor(() => s.pingu.store.getMessages(parent).filter((m) => m.meta.childThreadId === child).length === 2, { message: 'two reports' });
      const after = await settled(s, parent);
      assert.equal(starts(s, child).length, 1, 'one process for the child');
      const reports = after.messages.filter((m) => m.meta.childThreadId === child).map((m) => m.text);
      assert.match(reports[0], /^Report from Acme Lead[^\n]*:\n\nfirst result$/);
      assert.match(reports[1], /\n\nsecond result$/);
      const childThread = s.pingu.store.getThread(child);
      assert.deepEqual([childThread.unread, childThread.needsYou, childThread.status], [false, false, 'idle'], 'the child never flags Alex');
    });
  });

  test('a process that dies mid-turn fails that turn and requeues the unread message', async () => {
    await withServer({}, async (s) => {
      const gate = gateFile(s);
      const created = await s.api('POST', '/api/threads', { bot: 'brief', text: `DIE_MIDTURN GATE:${gate}` });
      const id = created.body.id;
      await spawned(s, id);
      const second = await post(s, id, 'SAY:still here');
      await received(s, 'still here');
      open(gate);
      const { thread, messages } = await settled(s, id);
      assert.equal(messages.filter((m) => m.role === 'error').length, 1);
      assert.match(messages.find((m) => m.role === 'error').text, /exited with code 2/);
      assert.equal(starts(s, id).length, 2, 'the unread message ran in a fresh process');
      assert.deepEqual(replies(messages), ['still here']);
      assert.equal(s.pingu.store.getMessage(second.body.id).meta.deliveredLive, false);
      assert.equal(thread.status, 'idle');
    });
  });

  test('a message the process never reads is put back after the idle timeout, not left to hold the thread', async () => {
    await withServer({ config: { liveIdleMs: 300 } }, async (s) => {
      const gate = gateFile(s);
      const created = await s.api('POST', '/api/threads', { bot: 'brief', text: `GATE:${gate} SAY:one` });
      const id = created.body.id;
      await spawned(s, id);
      await post(s, id, 'IGNORE_ME SAY:late'); // read by the process, never echoed or answered
      await received(s, 'IGNORE_ME');
      open(gate);
      const { thread, messages } = await settled(s, id, 8000);
      assert.equal(thread.status, 'idle');
      assert.deepEqual(replies(messages), ['one', 'late'], 'the message ran in a fresh process');
      assert.equal(starts(s, id).length, 2);
      assert.equal(unreadInDb(s), 0);
    });
  });

  test('a message written live but unread when the server restarts runs again', async () => {
    await withServer({}, async (s) => {
      const { store, runner } = s.pingu;
      const thread = store.createThread({ bot: 'brief', title: 'Restarted', model: 'claude-sonnet-5-5', effort: 'low', source: 'steve', sessionId: crypto.randomUUID() });
      const message = store.addMessage({ threadId: thread.id, role: 'user', text: 'SAY:survived', meta: { source: 'steve', deliveredLive: true }, pending: true });
      store.markWritten(message.id); // written to a process that the restart killed
      store.updateThread(thread.id, { status: 'running' });
      assert.equal(store.hasPending(thread.id), false);
      runner.recover();
      const { messages } = await settled(s, thread.id);
      assert.deepEqual(replies(messages), ['survived']);
      assert.equal(unreadInDb(s), 0);
    });
  });

  test('held reports are taken by the first prompt and settled by the first successful turn, never re-delivered', async () => {
    await withServer({}, async (s) => {
      const { store } = s.pingu;
      const created = await s.api('POST', '/api/threads', { bot: 'chief-of-staff', text: 'SAY:hi' });
      const id = created.body.id;
      await settled(s, id);
      store.addMessage({ threadId: id, role: 'user', text: 'Report from Brief (Digest):\n\nHELD-REPORT-TEXT', meta: { source: 'bot:brief' }, pending: 'held' });
      assert.equal(store.heldCount(id), 1);
      const gate = gateFile(s);
      await post(s, id, `GATE:${gate} SAY:one`);
      await waitFor(() => starts(s, id).length === 2, { message: 'second run' });
      assert.match(starts(s, id)[1].prompt, /HELD-REPORT-TEXT/);
      await post(s, id, 'SAY:two');
      await received(s, 'SAY:two');
      open(gate);
      const { messages } = await settled(s, id);
      assert.deepEqual(replies(messages), ['hi', 'one', 'two']);
      assert.equal(store.heldCount(id), 0);
      assert.equal(store.db.prepare('SELECT COUNT(*) AS n FROM messages WHERE pending = 3').get().n, 0);
      assert.ok(!turns(s).some((c) => c.prompt.includes('HELD-REPORT-TEXT') && c.index > 0), 'not delivered again in a later turn');
    });
  });

  test('a drain message is never delivered live: it needs a new run to pick up the held reports', async () => {
    await withServer({}, async (s) => {
      const { store, runner } = s.pingu;
      const gate = gateFile(s);
      const run = await s.api('POST', '/api/runs', { bot: 'chief-of-staff', text: `GATE:${gate} SAY:one`, source: 'heartbeat' });
      const id = run.body.threadId;
      await spawned(s, id);
      store.addMessage({ threadId: id, role: 'user', text: 'Report from Brief (Digest):\n\nDRAINED-REPORT', meta: { source: 'bot:brief' }, pending: 'held' });
      assert.deepEqual(runner.drain().threads, [{ id, reports: 1 }]);
      const drainMessage = store.getMessages(id).find((m) => m.meta.source === 'drain');
      assert.equal(store.getMessage(drainMessage.id).meta.deliveredLive, undefined);
      assert.equal(store.hasPending(id), true, 'queued');
      open(gate);
      const { messages } = await settled(s, id);
      assert.equal(starts(s, id).length, 2);
      assert.match(starts(s, id)[1].prompt, /DRAINED-REPORT/);
      assert.equal(store.heldCount(id), 0);
      assert.equal(replies(messages).length, 2);
    });
  });

  test('a handler crash after an earlier turn requeues the unread message and fails the run', async () => {
    await withServer({}, async (s) => {
      const { runner } = s.pingu;
      const [g1, g2] = [gateFile(s, 'g1'), gateFile(s, 'g2')];
      const complete = runner.completeTurn.bind(runner);
      let n = 0;
      runner.completeTurn = (...args) => {
        if (++n === 2) throw new Error('boom');
        return complete(...args);
      };
      const created = await s.api('POST', '/api/threads', { bot: 'brief', text: `GATE:${g1} SAY:one` });
      const id = created.body.id;
      await spawned(s, id);
      await post(s, id, `GATE:${g2} SAY:two`);
      await received(s, 'SAY:two');
      open(g1);
      await waitFor(() => turns(s).length === 2, { message: 'the second turn' });
      const third = await post(s, id, 'SAY:three');
      await received(s, 'SAY:three');
      open(g2);
      const { messages } = await settled(s, id);
      assert.equal(messages.filter((m) => m.role === 'error').length, 1);
      assert.match(messages.find((m) => m.role === 'error').text, /Pingu server error: boom/);
      assert.equal(starts(s, id).length, 2, 'the unread message got a fresh process');
      assert.equal(replies(messages).at(-1), 'three');
      assert.equal(s.pingu.store.getMessage(third.body.id).meta.deliveredLive, false);
      await new Promise((r) => setTimeout(r, 300));
      assert.equal(turns(s).filter((c) => c.prompt.includes('SAY:three')).length, 1, 'ran once');
    });
  });

  test('a result that arrives while background tasks run and input is unread is held and settled with the next', async () => {
    await withServer({}, async (s) => {
      const events = [];
      s.pingu.bus.on('run.ended', (e) => events.push(e));
      const gate = gateFile(s);
      const first = s.api('POST', '/api/runs', { bot: 'brief', text: `BGTASK GATE:${gate} SAY:waiting for the task`, source: 'steve', wait: true });
      const id = await waitFor(() => s.pingu.store.listThreads({ archived: 'all' })[0]?.id, { message: 'thread' });
      await spawned(s, id);
      await post(s, id, 'BGDONE SAY:task finished');
      await received(s, 'BGDONE');
      open(gate);
      const outcome = await first;
      assert.equal(outcome.body.reply, 'task finished', 'the first message is answered by the final result, not the interim one');
      const { messages } = await settled(s, id);
      assert.deepEqual(replies(messages), ['waiting for the task', 'task finished']);
      assert.equal(events.length, 1, 'one push, for the final reply');
      assert.equal(starts(s, id).length, 1);
    });
  });

  describe("a child's report after turns were settled together", () => {
    // A child of a (non-batching) brief parent; its first turn is held open by a gate, with a background task running.
    const heldTurnChild = async (s, first, second) => {
      const parent = (await s.api('POST', '/api/threads', { bot: 'brief', text: 'SAY:parent' })).body.id;
      await settled(s, parent);
      const gate = gateFile(s);
      const child = (await s.api('POST', '/api/runs', { bot: 'acme-lead', text: `BGTASK GATE:${gate} SAY:${first}`, title: 'Held work', source: 'bot:brief', parentThreadId: parent })).body.threadId;
      await spawned(s, child);
      await s.api('POST', '/api/runs', { bot: 'acme-lead', threadId: child, text: second, source: 'bot:brief' });
      await received(s, 'BGDONE');
      open(gate);
      await settled(s, child);
      await waitFor(() => s.pingu.store.getMessages(parent).some((m) => m.meta.childThreadId === child), { message: 'report' });
      await settled(s, parent);
      return { parent, child, report: s.pingu.store.getMessages(parent).find((m) => m.meta.childThreadId === child) };
    };

    test('the report carries the held turn\'s reply, then the latest one', async () => {
      await withServer({}, async (s) => {
        const { child, report } = await heldTurnChild(s, 'the real first reply', 'BGDONE SAY:the report above is still final');
        assert.equal(starts(s, child).length, 1, 'one process: the first turn was held, not settled alone');
        assert.equal(report.text, 'Report from Acme Lead (Held work):\n\nthe real first reply\n\nthe report above is still final');
        assert.deepEqual(replies(s.pingu.store.getMessages(child)), ['the real first reply', 'the report above is still final'], "the child's own messages were already right");
      });
    });

    test('a NO_REPLY later turn still reports the held turn; identical replies appear once', async () => {
      await withServer({}, async (s) => {
        const { report } = await heldTurnChild(s, 'only this one', 'BGDONE SAY:NO_REPLY');
        assert.ok(report.text.endsWith('):\n\nonly this one'), report.text);
      });
      await withServer({}, async (s) => {
        const { report } = await heldTurnChild(s, 'same words', 'BGDONE SAY:same words');
        assert.ok(report.text.endsWith('):\n\nsame words'), report.text);
      });
    });

    test('a failed later turn still reports the held turn after the failure', async () => {
      await withServer({}, async (s) => {
        const { report } = await heldTurnChild(s, 'the real answer', 'BGDONE CRASH');
        assert.ok(report.text.includes('FAILED: Something broke'), report.text);
        assert.ok(report.text.endsWith('Earlier in this run it replied:\n\nthe real answer'), report.text);
      });
    });
  });

  // Held replies on every fail path (server 1.22.0): the report after a timeout, a server crash or a process that
  // exits mid-turn carries the held turn's reply, as the ordinary failed-turn path does (the test above).
  describe("a child's report when the run ends without a result after turns were held", () => {
    const paths = [
      ['times out', { config: { runTimeoutMs: 4000 } }, 'SLEEP:20000 SAY:never', /Timed out after 4 seconds/, () => {}],
      ['crashes in the server', {}, 'SAY:second', /Pingu server error: boom/, (s) => {
        const { runner } = s.pingu;
        const finish = runner.finish.bind(runner);
        let n = 0;
        runner.finish = (...args) => {
          if (++n === 1) throw new Error('boom'); // after completeTurn took the held replies
          return finish(...args);
        };
      }],
      ['exits mid-turn', {}, 'DIE_MIDTURN', /exited with code 2/, () => {}],
    ];
    for (const [name, options, second, failure, prepare] of paths) {
      test(`a run that ${name} reports the held turn's reply after the failure`, async () => {
        await withServer(options, async (s) => {
          const parent = (await s.api('POST', '/api/threads', { bot: 'brief', text: 'SAY:parent' })).body.id;
          await settled(s, parent);
          prepare(s); // after the parent's own run
          const gate = gateFile(s);
          const child = (await s.api('POST', '/api/runs', { bot: 'acme-lead', text: `BGTASK GATE:${gate} SAY:the held answer`, title: 'Held work', source: 'bot:brief', parentThreadId: parent })).body.threadId;
          await spawned(s, child);
          await s.api('POST', '/api/runs', { bot: 'acme-lead', threadId: child, text: second, source: 'bot:brief' });
          await received(s, second.split(' ')[0]);
          open(gate);
          await waitFor(() => s.pingu.store.getMessages(parent).some((m) => m.meta.childThreadId === child), { message: 'report', timeout: 15000 });
          const report = s.pingu.store.getMessages(parent).find((m) => m.meta.childThreadId === child);
          assert.match(report.text, /\):\n\nFAILED: /, report.text);
          assert.match(report.text, failure);
          assert.ok(report.text.endsWith('Earlier in this run it replied:\n\nthe held answer'), report.text);
        });
      });
    }

    test('--wait callers get the joined report text beside the last reply', async () => {
      await withServer({}, async (s) => {
        const parent = (await s.api('POST', '/api/threads', { bot: 'brief', text: 'SAY:parent' })).body.id;
        await settled(s, parent);
        const gate = gateFile(s);
        const waited = s.api('POST', '/api/runs', { bot: 'acme-lead', text: `BGTASK GATE:${gate} SAY:held one`, source: 'bot:brief', parentThreadId: parent, wait: true });
        const child = await waitFor(() => s.pingu.store.listThreads({ archived: 'all' }).find((t) => t.parentThreadId === parent)?.id, { message: 'child' });
        await spawned(s, child);
        await s.api('POST', '/api/runs', { bot: 'acme-lead', threadId: child, text: 'BGDONE SAY:last one', source: 'bot:brief' });
        await received(s, 'BGDONE');
        open(gate);
        const out = await waited;
        assert.equal(out.body.reply, 'last one');
        assert.equal(out.body.reportText, 'held one\n\nlast one');
      });
    });
  });

  test('messages are written as one JSON user line each, whatever they contain', async () => {
    await withServer({}, async (s) => {
      const gate = gateFile(s);
      const created = await s.api('POST', '/api/threads', { bot: 'brief', text: `GATE:${gate} SAY:one` });
      const id = created.body.id;
      await spawned(s, id);
      await post(s, id, 'SAY:line one\nline two "quoted"   end');
      await received(s, 'line two');
      open(gate);
      const { messages } = await settled(s, id);
      assert.equal(starts(s, id).length, 1);
      assert.deepEqual(replies(messages), ['one', 'line one\nline two "quoted"   end']);
    });
  });
});

describe('PINGU_LIVE_INPUT=0', () => {
  test('is read from the environment, on by default', () => {
    const dataDir = mkdtempSync(join(tmpdir(), 'pingu-cfg-'));
    assert.equal(loadConfig({ PINGU_DATA_DIR: dataDir }).liveInput, true);
    assert.equal(loadConfig({ PINGU_DATA_DIR: dataDir, PINGU_LIVE_INPUT: '0' }).liveInput, false);
    assert.equal(loadConfig({ PINGU_DATA_DIR: dataDir, PINGU_LIVE_INPUT: '1' }).liveInput, true);
  });

  test('restores the queue: one process per message, text-mode stdin', async () => {
    await withServer({ config: { liveInput: false } }, async (s) => {
      const gate = gateFile(s);
      const created = await s.api('POST', '/api/threads', { bot: 'brief', text: `GATE:${gate} SAY:one` });
      const id = created.body.id;
      await spawned(s, id);
      await post(s, id, 'SAY:two');
      assert.equal(s.pingu.store.hasPending(id), true, 'queued, not delivered');
      open(gate);
      const { messages } = await settled(s, id);
      assert.deepEqual(replies(messages), ['one', 'two']);
      const runs = starts(s, id);
      assert.equal(runs.length, 2);
      assert.ok(runs.every((c) => !c.args.includes('--input-format') && !c.args.includes('--replay-user-messages')));
      assert.ok(messages.every((m) => !m.meta.deliveredLive));
      assert.ok(!messages.some((m) => m.role === 'activity' && m.meta.deliveredLive));
    });
  });
});
