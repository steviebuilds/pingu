// Automatic continuation of runs that a server restart interrupted (Runner.recover).
// Long turns are held open with GATE:<file> (the fake claude waits until the file exists). Nothing here sleeps for a
// fixed time: recover() and kick() are synchronous, so a held-back thread can be inspected straight afterwards.
import assert from 'node:assert/strict';
import { mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { describe, test } from 'node:test';
import { DatabaseSync } from 'node:sqlite';
import { createPingu } from '../app.mjs';
import { loadConfig } from '../config.mjs';
import { CONTINUE_TEXT } from '../runner.mjs';
import { Store } from '../store.mjs';
import { settled, startServer, waitFor } from './helpers.mjs';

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
const startedIds = (s) => calls(s).filter((c) => c.event === 'start').map((c) => c.env.PINGU_THREAD_ID);
const spawned = (s, id) => waitFor(() => starts(s, id).length > 0, { message: 'claude to start' });
const replies = (messages) => messages.filter((m) => m.role === 'assistant').map((m) => m.text);
const newThread = (s, text, bot = 'brief') => s.api('POST', '/api/threads', { bot, text }).then((r) => r.body.id);
// While paused nothing but the Chief of Staff starts, so a continuation stays queued and can be looked at.
const pause = (s) => s.api('POST', '/api/pause', { minutes: 10 });
const resume = (s) => s.api('POST', '/api/resume');

// A thread whose run was cut off by a restart: status running, with the message that started it already read.
function interrupted(s, { source = 'steve', autoContinue, parentThreadId = null, bot = 'brief', legacy = false, quiet = false } = {}) {
  const { store } = s.pingu;
  const thread = store.createThread({ bot, title: 'Cut off', model: 'claude-sonnet-5-5', effort: 'low', source, sessionId: crypto.randomUUID(), parentThreadId });
  const meta = { source, ...(autoContinue ? { autoContinue } : {}), ...(quiet ? { quiet: true } : {}) };
  const first = store.addMessage({ threadId: thread.id, role: 'user', text: 'SAY:original', meta, pending: false });
  store.updateThread(thread.id, { status: 'running', ...(legacy ? {} : { runSource: source, runContinues: autoContinue ?? 0, runFirstId: first.id }) });
  return thread.id;
}
const lastUser = (s, id) => s.pingu.store.getMessages(id).filter((m) => m.role === 'user').at(-1);

describe('ephemeral threads', () => {
  test('a restart deletes an ephemeral thread left behind: its caller is gone', async () => {
    await withServer({}, async (s) => {
      const { store } = s.pingu;
      const make = (ephemeral) => {
        const t = store.createThread({ bot: 'brief', title: 'Reader', model: 'claude-sonnet-5-5', effort: 'low', source: 'schedule', sessionId: crypto.randomUUID(), readOnly: true, ephemeral });
        store.addMessage({ threadId: t.id, role: 'user', text: 'SAY:original', meta: { source: 'schedule' }, pending: false });
        store.updateThread(t.id, { status: 'running' });
        return t.id;
      };
      const [gone, kept] = [make(true), make(false)];
      s.pingu.runner.recover();
      assert.equal(store.getThread(gone), undefined);
      assert.ok(store.getThread(kept), 'other threads are handled as before');
    });
  });
});

describe('interrupted runs', () => {
  test('a restart continues the run: a message from the original source is queued and the bot resumes', async () => {
    await withServer({}, async (s) => {
      const id = interrupted(s, { source: 'schedule' });
      s.pingu.runner.recover();
      const { thread, messages } = await settled(s, id);
      assert.deepEqual(messages.filter((m) => m.role !== 'activity').map((m) => m.role), ['user', 'user', 'assistant'], 'no error message for a run that continues');
      assert.equal(messages.find((m) => m.role === 'activity').text, 'Server restarted; continuing', 'a neutral line in the history');
      const cont = messages.filter((m) => m.role === 'user')[1];
      assert.equal(cont.text, CONTINUE_TEXT);
      assert.deepEqual(cont.meta, { source: 'schedule', autoContinue: 1 });
      assert.equal(thread.status, 'idle', 'not failed');
      assert.equal(thread.needsYou, false);
      const [first] = starts(s, id);
      assert.equal(first.prompt, CONTINUE_TEXT);
      assert.match(first.args[first.args.indexOf('--append-system-prompt') + 1], /started by a schedule/);
    });
  });

  test('a restart continuation of a quiet run is quiet too, and stays so through a second restart', async () => {
    await withServer({}, async (s) => {
      const id = interrupted(s, { source: 'heartbeat', quiet: true });
      const plain = interrupted(s, { source: 'heartbeat' });
      await pause(s);
      s.pingu.runner.recover();
      assert.deepEqual(lastUser(s, id).meta, { source: 'heartbeat', autoContinue: 1, quiet: true });
      assert.deepEqual(lastUser(s, plain).meta, { source: 'heartbeat', autoContinue: 1 }, 'a run that was not quiet stays as it was');
      // Cut off again: the run began with the continuation, which carries the flag on.
      const { store } = s.pingu;
      const cont = lastUser(s, id);
      store.updateThread(id, { status: 'running', runSource: 'heartbeat', runContinues: 1, runFirstId: cont.id });
      s.pingu.runner.recover();
      // (Look the new continuation up by its count: the queue order isn't the point here.)
      const second = store.getMessages(id).filter((m) => m.role === 'user').find((m) => m.meta.autoContinue === 2);
      assert.deepEqual(second.meta, { source: 'heartbeat', autoContinue: 2, quiet: true });
      // A thread from before runFirstId was recorded falls back to the last message the run read.
      const old = interrupted(s, { source: 'heartbeat', quiet: true, legacy: true });
      s.pingu.runner.recover();
      assert.equal(lastUser(s, old).meta.quiet, true);
      await resume(s);
    });
  });

  test("a continuation is quiet when the run began quiet and read no non-quiet heartbeat or schedule message; other sources don't matter", async () => {
    await withServer({}, async (s) => {
      const { store } = s.pingu;
      await pause(s);
      const withRead = (opts, ...metas) => {
        const id = interrupted(s, { source: 'heartbeat', ...opts });
        for (const meta of metas) store.addMessage({ threadId: id, role: 'user', text: 'SAY:read live', meta, pending: false });
        return id;
      };
      const lead = withRead({ quiet: true }, { source: 'bot:acme-lead' });
      const drain = withRead({ quiet: true }, { source: 'drain', reports: 1 });
      const fromOwner = withRead({ quiet: true }, { source: 'steve' });
      // A change (non-quiet heartbeat or schedule) read into the quiet run makes it an alarm turn: loud, so its push isn't lost.
      const change = withRead({ quiet: true }, { source: 'heartbeat' });
      const scheduled = withRead({ quiet: true }, { source: 'schedule' });
      const changeLast = withRead({ quiet: true }, { source: 'bot:acme-lead' }, { source: 'heartbeat' }, { source: 'drain' });
      // A change began the run and a quiet repeat was read after it: loud as well.
      const changeFirst = withRead({}, { source: 'heartbeat', quiet: true });
      // Two quiet messages stay quiet.
      const both = withRead({ quiet: true }, { source: 'heartbeat', quiet: true });
      s.pingu.runner.recover();
      const quietOf = (id) => lastUser(s, id).meta.quiet === true;
      assert.deepEqual([lead, drain, fromOwner, both].map(quietOf), [true, true, true, true], 'other sources read into a quiet run keep it quiet');
      assert.deepEqual([change, scheduled, changeLast, changeFirst].map(quietOf), [false, false, false, false], 'a change makes the continuation loud');
      for (const id of [lead, drain, fromOwner, change]) assert.equal(lastUser(s, id).meta.source, 'heartbeat', 'the source is still the run\'s');
      await resume(s);
    });
  });

  test('a quiet (NO_REPLY) continuation of a drain run removes the restart line, itself and the cut-off drain message', async () => {
    await withServer({}, async (s) => {
      const { store } = s.pingu;
      const id = interrupted(s, { source: 'drain' });
      store.updateThread(id, { source: 'steve' }); // a kept thread: NO_REPLY must not delete it
      store.addMessage({ threadId: id, role: 'user', text: 'Report from Brief (x):\n\nSAY:NO_REPLY END_SAY', meta: { source: 'bot:brief' }, pending: 'held' });
      s.pingu.runner.recover();
      const { messages } = await settled(s, id);
      assert.ok(!messages.some((m) => m.meta.autoContinue || m.role === 'activity'));
      assert.deepEqual(messages.map((m) => m.meta.source), ['bot:brief']); // the drain turn never said anything, so its message goes too
    });
  });

  test('a thread from before runFirstId was recorded keeps the original drain message when the continuation is quiet', async () => {
    await withServer({}, async (s) => {
      const { store } = s.pingu;
      const id = interrupted(s, { source: 'drain', legacy: true });
      store.updateThread(id, { source: 'steve', runSource: 'drain', runContinues: 0 });
      store.addMessage({ threadId: id, role: 'user', text: 'Report from Brief (x):\n\nSAY:NO_REPLY END_SAY', meta: { source: 'bot:brief' }, pending: 'held' });
      s.pingu.runner.recover();
      const { messages } = await settled(s, id);
      assert.deepEqual(messages.map((m) => m.meta.source), ['drain', 'bot:brief']);
    });
  });

  test("the continuation lists the cut-off drain message for cleanup only while the bot hadn't replied after it", async () => {
    await withServer({}, async (s) => {
      await pause(s); // the continuation stays queued so its meta can be read
      const { store, runner } = s.pingu;
      const silent = interrupted(s, { source: 'drain' });
      const replied = interrupted(s, { source: 'drain' });
      store.addMessage({ threadId: replied, role: 'assistant', text: 'Handled the first report' });
      runner.recover();
      const note = (id) => store.getMessages(id).find((m) => m.role === 'activity').id;
      assert.deepEqual(lastUser(s, silent).meta.cleanupIds, [store.getMessages(silent)[0].id, note(silent)]);
      assert.deepEqual(lastUser(s, replied).meta.cleanupIds, [note(replied)], 'a reply was stored, so the drain message stays');
    });
  });

  test("a second restart chains from the run's own first message, not the newest continuation stored", async () => {
    await withServer({}, async (s) => {
      await pause(s);
      const { store, runner } = s.pingu;
      const id = interrupted(s, { source: 'drain' });
      const [original] = store.getMessages(id);
      // First restart's continuation (what the interrupted run began with), then a stray newer one a run had read.
      const first = store.addMessage({ threadId: id, role: 'user', text: CONTINUE_TEXT, meta: { source: 'drain', autoContinue: 1, cleanupIds: [original.id, 'msg_note1'] }, pending: false });
      store.addMessage({ threadId: id, role: 'user', text: CONTINUE_TEXT, meta: { source: 'drain', autoContinue: 1, cleanupIds: ['msg_stray'] }, pending: false });
      store.updateThread(id, { status: 'running', runSource: 'drain', runContinues: 1, runFirstId: first.id });
      runner.recover();
      const note = store.getMessages(id).filter((m) => m.role === 'activity').at(-1);
      assert.deepEqual(lastUser(s, id).meta.cleanupIds, [original.id, 'msg_note1', first.id, note.id]);
      assert.equal(lastUser(s, id).meta.autoContinue, 2);
    });
  });

  test('a restart cutting off a later turn of a drain run keeps the drain message and its reply', async () => {
    await withServer({}, async (s) => {
      const { store } = s.pingu;
      const id = interrupted(s, { source: 'drain' });
      store.updateThread(id, { source: 'steve' });
      store.addMessage({ threadId: id, role: 'assistant', text: 'Handled the batch' });
      store.addMessage({ threadId: id, role: 'user', text: 'Report from Brief (late):\n\nlate', meta: { source: 'bot:brief' }, pending: false }); // turn 2, live, cut off
      store.addMessage({ threadId: id, role: 'user', text: 'Report from Brief (x):\n\nSAY:NO_REPLY END_SAY', meta: { source: 'bot:brief' }, pending: 'held' });
      s.pingu.runner.recover();
      const { messages } = await settled(s, id);
      assert.deepEqual(messages.map((m) => m.role), ['user', 'assistant', 'user', 'user']);
      assert.equal(messages[0].meta.source, 'drain');
      assert.equal(messages[1].text, 'Handled the batch');
    });
  });

  test('a real restart: the run is cut off mid-turn, a new server continues it', async () => {
    const s = await startServer();
    try {
      const gate = join(s.root, 'gate');
      const id = await newThread(s, `GATE:${gate} SAY:never finished`);
      await spawned(s, id);
      await s.pingu.close(); // the restart: the process is killed, the thread is still `running` in the database
      const next = createPingu(s.config);
      try {
        assert.equal(next.store.getThread(id).status, 'running');
        assert.deepEqual([next.store.getThread(id).runSource, next.store.getThread(id).runContinues], ['steve', 0]);
        writeFileSync(gate, 'open'); // the continuation must not wait
        next.runner.recover();
        await waitFor(() => next.store.getThread(id).status === 'idle' && !next.runner.active.has(id), { message: 'the continuation to finish' });
        assert.equal(starts(s, id).length, 2);
        assert.equal(starts(s, id)[1].prompt, CONTINUE_TEXT);
        assert.equal(next.store.getMessages(id).filter((m) => m.role === 'error').length, 0);
      } finally {
        await next.close();
      }
    } finally {
      rmSync(s.root, { recursive: true, force: true }); // s.close() would close the first server a second time
    }
  });

  test('a continued run does not flag Alex or report FAILED to a parent', async () => {
    await withServer({}, async (s) => {
      const { store, runner } = s.pingu;
      await pause(s); // keep the continuation queued so the thread state can be looked at
      const parent = await newThread(s, 'SAY:parent', 'chief-of-staff');
      await settled(s, parent);
      const top = interrupted(s, { source: 'steve' });
      const child = interrupted(s, { source: 'bot:chief-of-staff', parentThreadId: parent });
      runner.recover();
      for (const id of [top, child]) {
        const t = store.getThread(id);
        assert.deepEqual([t.status, t.needsYou, t.unread], ['queued', false, false]);
        assert.equal(lastUser(s, id).text, CONTINUE_TEXT);
      }
      assert.ok(!store.getMessages(parent).some((m) => m.meta.childThreadId), 'no FAILED report to the parent');
    });
  });

  test("a child doing work Alex waits on keeps that flag on its continuation; other threads don't get it", async () => {
    await withServer({}, async (s) => {
      const { store, runner } = s.pingu;
      await pause(s);
      const parent = await newThread(s, 'SAY:parent', 'chief-of-staff');
      await settled(s, parent);
      const waited = interrupted(s, { source: 'bot:chief-of-staff', parentThreadId: parent });
      store.updateThread(waited, { steveWaiting: true });
      const routine = interrupted(s, { source: 'bot:chief-of-staff', parentThreadId: parent });
      const top = interrupted(s, { source: 'steve' });
      store.updateThread(top, { steveWaiting: true }); // not a child: the flag means nothing there
      runner.recover();
      assert.equal(lastUser(s, waited).meta.steveWaiting, true);
      for (const id of [routine, top]) assert.equal(lastUser(s, id).meta.steveWaiting, undefined);
    });
  });

  test('a run interrupted again is continued once more, then left failed', async () => {
    await withServer({}, async (s) => {
      const { store, runner } = s.pingu;
      await pause(s); // nothing really runs: each round only simulates the next restart
      const parent = await newThread(s, 'SAY:parent', 'chief-of-staff');
      await settled(s, parent);
      const id = interrupted(s, { source: 'bot:chief-of-staff', parentThreadId: parent });
      const cutOff = () => {
        // The continuation was read by a run, which the next restart then cut off.
        const next = store.nextPending(id);
        store.takePending(next.id);
        store.updateThread(id, { status: 'running', runSource: next.meta.source, runContinues: next.meta.autoContinue });
        runner.recover();
      };
      runner.recover();
      assert.equal(lastUser(s, id).meta.autoContinue, 1);
      cutOff();
      assert.equal(lastUser(s, id).meta.autoContinue, 2, 'one more automatic continuation');
      assert.equal(store.getThread(id).status, 'queued');
      cutOff();
      assert.equal(lastUser(s, id).meta.autoContinue, 2, 'no third one');
      const t = store.getThread(id);
      assert.deepEqual([t.status, t.needsYou], ['failed', false], 'failed, as before; a child does not flag Alex');
      assert.equal(store.hasPending(id), false);
      assert.match(store.getMessages(parent).find((m) => m.meta.childThreadId === id).text, /FAILED: Interrupted/, 'the parent hears about it now');
    });
  });

  test('a run that starts from a fresh message resets the count', async () => {
    await withServer({}, async (s) => {
      const id = interrupted(s);
      s.pingu.store.updateThread(id, { status: 'idle', runSource: 'steve', runContinues: 2 }); // its last run was a second continuation
      await s.api('POST', `/api/threads/${id}/messages`, { text: 'SAY:fresh' });
      await settled(s, id);
      assert.equal(s.pingu.store.getThread(id).runContinues, 0, 'a new message starts a new chain');
    });
  });

  test('a top-level run left failed after the limit flags Alex as before', async () => {
    await withServer({}, async (s) => {
      const id = interrupted(s, { autoContinue: 2 });
      let ended;
      s.pingu.bus.on('run.ended', (e) => (ended = e));
      s.pingu.runner.recover();
      const t = s.pingu.store.getThread(id);
      assert.deepEqual([t.status, t.needsYou, t.unread], ['failed', true, true]);
      assert.equal(ended.outcome.ok, false);
      assert.equal(s.pingu.store.getMessages(id).filter((m) => m.role === 'user').length, 1, 'nothing was queued');
      assert.equal(s.pingu.store.getMessages(id).at(-1).role, 'error');
    });
  });

  test('only runs the restart interrupted are continued', async () => {
    await withServer({}, async (s) => {
      const { store, runner } = s.pingu;
      await pause(s);
      const failed = interrupted(s);
      store.updateThread(failed, { status: 'failed' });
      const stopped = interrupted(s);
      store.updateThread(stopped, { status: 'idle' });
      const bare = store.createThread({ bot: 'brief', title: 'No message', model: 'm', effort: 'low', source: 'steve', sessionId: 'x' });
      store.updateThread(bare.id, { status: 'running' });
      runner.recover();
      assert.equal(lastUser(s, failed).text, 'SAY:original');
      assert.equal(lastUser(s, stopped).text, 'SAY:original');
      assert.equal(store.getThread(failed).status, 'failed');
      assert.equal(store.getThread(stopped).status, 'idle');
      assert.equal(store.getThread(bare.id).status, 'failed', 'no message to continue from');
    });
  });

  test('the continuation runs before messages that were waiting, in their order', async () => {
    await withServer({}, async (s) => {
      const { store, runner } = s.pingu;
      await pause(s);
      const id = interrupted(s, { source: 'steve' });
      const one = store.addMessage({ threadId: id, role: 'user', text: 'SAY:queued one', meta: { source: 'steve' }, pending: true });
      store.addMessage({ threadId: id, role: 'user', text: 'SAY:queued two', meta: { source: 'steve' }, pending: true });
      runner.recover();
      assert.equal(store.nextPending(id).text, CONTINUE_TEXT);
      assert.deepEqual(store.getMessages(id).filter((m) => m.role === 'user').map((m) => m.text), ['SAY:original', CONTINUE_TEXT, 'SAY:queued one', 'SAY:queued two']);
      assert.equal(store.getMessage(one.id).meta.source, 'steve', 'same id and content');
      await resume(s);
      const { messages } = await settled(s, id);
      assert.equal(starts(s, id)[0].prompt, CONTINUE_TEXT, 'the first run is the continuation');
      assert.ok(replies(messages).length >= 1);
    });
  });

  test('a message that was written live and never read comes back behind the continuation', async () => {
    await withServer({}, async (s) => {
      const { store, runner } = s.pingu;
      await pause(s);
      const id = interrupted(s, { source: 'steve' });
      const written = store.addMessage({ threadId: id, role: 'user', text: 'SAY:written live', meta: { source: 'steve', deliveredLive: true }, pending: false });
      store.markWritten(written.id); // in the dead process's stdin, never read
      store.addMessage({ threadId: id, role: 'user', text: 'SAY:waiting', meta: { source: 'steve' }, pending: true });
      runner.recover();
      const order = [];
      for (let m = store.nextPending(id); m; m = store.nextPending(id)) {
        order.push(m.text);
        store.takePending(m.id);
      }
      assert.deepEqual(order, [CONTINUE_TEXT, 'SAY:written live', 'SAY:waiting'], 'nothing lost, continuation first');
    });
  });

  test('held reports taken by the cut-off run are held again and ride in the continuation prompt', async () => {
    await withServer({}, async (s) => {
      const { store, runner } = s.pingu;
      const id = await newThread(s, 'SAY:hi', 'chief-of-staff');
      await settled(s, id);
      store.addMessage({ threadId: id, role: 'user', text: 'Report from Brief (Digest):\n\nHELD ONE', meta: { source: 'bot:brief' }, pending: 'held' });
      store.takeHeld(id); // the run that is about to be cut off had taken it (in flight)
      store.addMessage({ threadId: id, role: 'user', text: 'SAY:original', meta: { source: 'drain' }, pending: false });
      store.updateThread(id, { status: 'running', runSource: 'drain', runContinues: 0 });
      runner.recover();
      await settled(s, id);
      const last = starts(s, id).at(-1);
      assert.match(last.prompt, /HELD ONE/, 'the continuation run absorbed it');
      assert.ok(last.prompt.endsWith(CONTINUE_TEXT));
      assert.equal(store.heldCount(id), 0, 'and settled it as delivered');
      assert.match(last.args[last.args.indexOf('--append-system-prompt') + 1], /hourly drain/);
    });
  });

  test("the continuation takes the run's own starting source, not an absorbed held report's", async () => {
    await withServer({}, async (s) => {
      const { store, runner } = s.pingu;
      await pause(s);
      const id = interrupted(s, { source: 'schedule' });
      // A held report the run absorbed was delivered (pending 0) after the run's own message.
      store.addMessage({ threadId: id, role: 'user', text: 'Report from Brief', meta: { source: 'bot:brief', childThreadId: 'thr_x' }, pending: false });
      runner.recover();
      assert.equal(lastUser(s, id).meta.source, 'schedule');
    });
  });

  test('a thread whose run began before runSource was recorded falls back to the last read message', async () => {
    await withServer({}, async (s) => {
      await pause(s);
      const id = interrupted(s, { source: 'heartbeat', legacy: true });
      s.pingu.runner.recover();
      assert.equal(lastUser(s, id).meta.source, 'heartbeat');
    });
  });

  test('start() records the run source and continuation count', async () => {
    await withServer({}, async (s) => {
      const created = await s.api('POST', '/api/runs', { bot: 'brief', text: 'SAY:hi', source: 'heartbeat' });
      await settled(s, created.body.threadId);
      const t = s.pingu.store.getThread(created.body.threadId);
      assert.deepEqual([t.runSource, t.runContinues], ['heartbeat', 0]);
      assert.equal(t.runFirstId, s.pingu.store.getMessages(t.id).find((m) => m.role === 'user').id, "and the run's first message");
    });
  });

  test('the usage-limit retry line of a drain turn that ends NO_REPLY is cleaned up with the rest', async () => {
    await withServer({}, async (s) => {
      const { store } = s.pingu;
      const created = await s.api('POST', '/api/runs', { bot: 'chief-of-staff', text: 'SAY:On it', title: 'Drain limit', source: 'heartbeat' });
      await settled(s, created.body.threadId);
      const id = created.body.threadId;
      // Account a is out when the drain turn starts: it fails over to b, which has nothing to say.
      store.addMessage({ threadId: id, role: 'user', text: 'Report from Brief (x):\n\nLIMIT_ON:acct-a SAY:NO_REPLY END_SAY', meta: { source: 'bot:brief' }, pending: 'held' });
      await s.api('POST', '/api/drain');
      await waitFor(() => starts(s, id).length === 3, { message: 'drain run to fail over' });
      await settled(s, id);
      assert.deepEqual(starts(s, id).map((c) => c.configDir), ['acct-a', 'acct-a', 'acct-b']);
      const messages = store.getMessages(id);
      assert.ok(!messages.some((m) => m.role === 'activity' && /usage limit/.test(m.text)), 'the retry line is gone');
      assert.ok(!messages.some((m) => m.meta.source === 'drain'));
      assert.equal(messages.filter((m) => m.meta.source === 'bot:brief').length, 1);
    });
  });

  test('a continued routine thread that replies NO_REPLY is still deleted', async () => {
    await withServer({}, async (s) => {
      const { store, runner } = s.pingu;
      const thread = store.createThread({ bot: 'brief', title: 'Routine', model: 'claude-sonnet-5-5', effort: 'low', source: 'schedule', sessionId: crypto.randomUUID() });
      store.addMessage({ threadId: thread.id, role: 'user', text: 'SAY:NO_REPLY', meta: { source: 'schedule' }, pending: false });
      store.updateThread(thread.id, { status: 'running', runSource: 'schedule', runContinues: 0 });
      await pause(s); // keep the continuation from running: the fake claude can't be told to answer NO_REPLY to it
      runner.recover();
      assert.equal(store.countUserMessages(thread.id), 1, 'the continuation is not a message anyone sent');
      const outcome = runner.finish(thread.id, { last: null }, { result: 'NO_REPLY' }, {});
      assert.deepEqual([outcome.deleted, store.getThread(thread.id)], [true, undefined]);
    });
  });

  test('PINGU_RESUME_INTERRUPTED=0 leaves interrupted runs failed', async () => {
    const dataDir = mkdtempSync(join(tmpdir(), 'pingu-cfg-'));
    assert.equal(loadConfig({ PINGU_DATA_DIR: dataDir }).resumeInterrupted, true);
    assert.equal(loadConfig({ PINGU_DATA_DIR: dataDir, PINGU_RESUME_INTERRUPTED: '1' }).resumeInterrupted, true);
    assert.equal(loadConfig({ PINGU_DATA_DIR: dataDir, PINGU_RESUME_INTERRUPTED: '0' }).resumeInterrupted, false);
    await withServer({ config: { resumeInterrupted: false } }, async (s) => {
      const id = interrupted(s);
      s.pingu.runner.recover();
      assert.equal(s.pingu.store.getThread(id).status, 'failed');
      assert.equal(lastUser(s, id).text, 'SAY:original');
      assert.deepEqual(startedIds(s), []);
    });
  });
});

describe('a child report in its parent across a restart', () => {
  async function restarted(s, fn) {
    await s.pingu.close();
    const next = createPingu(s.config);
    try {
      next.runner.recover();
      await fn(next);
    } finally {
      await next.close();
      rmSync(s.root, { recursive: true, force: true }); // s.close() would close the first server a second time
    }
  }
  const idle = (next, id) => waitFor(() => next.store.getThread(id).status === 'idle' && !next.runner.active.has(id) && !next.store.hasPending(id), { message: 'the parent run to finish' });
  const report = (store, parent, text, pending) =>
    store.addMessage({ threadId: parent, role: 'user', text: `Report from Acme Lead (Survivor):\n\n${text}`, meta: { source: 'bot:acme-lead', from: 'acme-lead', childThreadId: 'thr_child' }, pending });

  test('a report that was held for the Chief of Staff is run by the first drain after the restart', async () => {
    const s = await startServer();
    const parent = (await s.api('POST', '/api/runs', { bot: 'chief-of-staff', text: 'SAY:On it', title: 'CoS', source: 'heartbeat' })).body.threadId;
    await settled(s, parent);
    const child = (await s.api('POST', '/api/runs', { bot: 'acme-lead', text: 'SAY:Final report text', title: 'Survivor', source: 'bot:chief-of-staff', parentThreadId: parent })).body.threadId;
    await settled(s, child);
    await waitFor(() => s.pingu.store.heldCount(parent) === 1, { message: 'report held' });
    await restarted(s, async (next) => {
      assert.equal(next.store.heldCount(parent), 1, 'still held after the restart');
      assert.equal(starts(s, parent).length, 1, 'recovery does not run it by itself');
      assert.deepEqual(next.runner.drain().threads, [{ id: parent, reports: 1 }]);
      await idle(next, parent);
      assert.equal(starts(s, parent).length, 2);
      assert.match(starts(s, parent)[1].prompt, /Report from Acme Lead \(Survivor\):\n\nFinal report text/);
      assert.equal(next.store.heldCount(parent), 0, 'delivered');
    });
  });

  test('a report that was queued for a lead is run right after the restart', async () => {
    const s = await startServer();
    const parent = await newThread(s, 'SAY:Lead here', 'acme-lead');
    await settled(s, parent);
    report(s.pingu.store, parent, 'Queued across the restart', true); // posted, run not yet started when the server stopped
    await restarted(s, async (next) => {
      await waitFor(() => starts(s, parent).length === 2, { message: 'the parent run after the restart' });
      await idle(next, parent);
      assert.match(starts(s, parent)[1].prompt, /Queued across the restart/);
    });
  });
});

describe('store', () => {
  test('moveWaitingToEnd is all or nothing', () => {
    const store = new Store(':memory:');
    const t = store.createThread({ bot: 'brief', title: 'T', model: 'm', effort: 'low', source: 'steve', sessionId: 's' });
    const add = (text) => store.addMessage({ threadId: t.id, role: 'user', text, pending: true });
    const a = add('a');
    add('b');
    const c = add('c');
    const texts = () => store.getMessages(t.id).map((m) => m.text);
    store.moveWaitingToEnd(t.id, c.id);
    assert.deepEqual(texts(), ['c', 'a', 'b'], 'c first, the others keep their order behind it');
    assert.throws(() =>
      store.transaction(() => {
        store.moveWaitingToEnd(t.id, a.id);
        throw new Error('crash in the middle');
      }),
    );
    assert.deepEqual(texts(), ['c', 'a', 'b'], 'rolled back: nothing deleted, nothing reordered');
    assert.equal(store.db.prepare('SELECT COUNT(*) AS n FROM messages').get().n, 3);
    store.close();
  });

  test('a database from before runSource/runContinues is migrated', () => {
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
    old.exec(`INSERT INTO threads (id, bot, title, model, effort, source, createdAt, updatedAt, sessionId) VALUES ('thr_old', 'brief', 'Old', 'm', 'low', 'steve', 'x', 'x', 's')`);
    old.close();
    const store = new Store(file);
    const thread = store.getThread('thr_old');
    assert.deepEqual([thread.runSource, thread.runContinues, thread.runFirstId], [null, 0, null]);
    store.updateThread('thr_old', { runSource: 'schedule', runContinues: 1 });
    assert.deepEqual([store.getThread('thr_old').runSource, store.getThread('thr_old').runContinues], ['schedule', 1]);
    store.close();
    new Store(file).close(); // opening it again is fine
  });

  test('countUserMessages ignores automatic continuations', () => {
    const store = new Store(':memory:');
    const t = store.createThread({ bot: 'brief', title: 'T', model: 'm', effort: 'low', source: 'schedule', sessionId: 's' });
    store.addMessage({ threadId: t.id, role: 'user', text: 'hi' });
    store.addMessage({ threadId: t.id, role: 'user', text: 'carry on', meta: { autoContinue: 1 } });
    assert.equal(store.countUserMessages(t.id), 1);
    store.close();
  });
});
