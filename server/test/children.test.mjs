import assert from 'node:assert/strict';
import { execFile } from 'node:child_process';
import { writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { after, before, describe, test } from 'node:test';
import { fileURLToPath } from 'node:url';
import { settled, startServer, waitFor } from './helpers.mjs';

const PINGU_SEND = fileURLToPath(new URL('../../bin/pingu-send', import.meta.url));

describe('parent and child threads', () => {
  let s;
  let parent;

  // pingu-send as a bot would call it from inside its run in `parentId`.
  const sendFrom = (parentId, callerBot, args, input) =>
    new Promise((resolve) => {
      const env = { ...process.env, PINGU_URL: s.url, PINGU_THREAD_ID: parentId, PINGU_BOT: callerBot };
      const child = execFile(PINGU_SEND, args, { env }, (error, stdout) => resolve({ code: error?.code ?? 0, stdout: stdout.trim() }));
      child.stdin.end(input);
    });
  const messages = async (id) => (await s.api('GET', `/api/threads/${id}`)).body.messages;
  const quiet = async (ms = 250) => new Promise((r) => setTimeout(r, ms));

  before(async () => {
    s = await startServer();
    const created = await s.api('POST', '/api/threads', { bot: 'brief', text: 'SAY:On it', title: 'CoS thread' });
    parent = created.body.id;
    await settled(s, parent);
    await s.api('PATCH', `/api/threads/${parent}`, { unread: false });
  });
  after(() => s.close());

  test("a child's reply comes back to the parent as a report and starts a parent run", async () => {
    const sent = await sendFrom(parent, 'brief', ['acme-lead', '--title', 'Draft emails'], 'SAY:Drafts ready.\n\n| # | Question | My recommendation |\n|---|---|---|\n| Q?1 | Send? | Yes |\nNEEDS_OWNER');
    assert.equal(sent.code, 0);
    const childId = sent.stdout;
    const child = await settled(s, childId);
    assert.equal(child.thread.parentThreadId, parent);
    assert.equal(child.thread.source, 'bot:brief');
    assert.equal(child.thread.unread, false);
    assert.equal(child.thread.needsYou, false, 'NEEDS_OWNER and question tables in a child never flag Alex');
    const inbox = await s.api('GET', '/api/inbox');
    assert.ok(!inbox.body.some((t) => t.id === childId));

    await waitFor(async () => (await messages(parent)).some((m) => m.meta.childThreadId === childId), { message: 'report' });
    const after = await settled(s, parent);
    const report = after.messages.find((m) => m.meta.childThreadId === childId);
    assert.equal(report.role, 'user');
    assert.deepEqual(report.meta, { source: 'bot:acme-lead', from: 'acme-lead', childThreadId: childId });
    assert.match(report.text, /^Report from Acme Lead \(Draft emails\):\n\nDrafts ready\./);
    assert.match(report.text, /\| Q\?1 \| Send\? \| Yes \|\nNEEDS_OWNER$/, 'the report carries the raw reply');
    assert.equal(after.messages.at(-1).role, 'assistant', 'the parent reacted');
    assert.equal(after.thread.unread, true, "the parent is Alex's thread, so its reply reaches him");

    const calls = s.calls().filter((c) => c.event === 'start');
    const childCall = calls.find((c) => c.env.PINGU_THREAD_ID === childId);
    assert.equal(childCall.env.PINGU_BOT, 'acme-lead');
    assert.match(childCall.args[childCall.args.indexOf('--append-system-prompt') + 1], new RegExp(`thread ${parent}\\) started this thread`));
    const parentCall = calls.filter((c) => c.env.PINGU_THREAD_ID === parent).at(-1);
    assert.match(parentCall.args[parentCall.args.indexOf('--append-system-prompt') + 1], /a report from the Acme Lead/);
  });

  test('NO_REPLY children are deleted and report nothing; --wait children report nothing', async () => {
    const before = (await messages(parent)).length;
    const sent = await sendFrom(parent, 'brief', ['acme-lead'], 'SAY:NO_REPLY');
    assert.deepEqual(await settled(s, sent.stdout), { deleted: true });
    const waited = await sendFrom(parent, 'brief', ['acme-lead', '--wait'], 'SAY:42');
    assert.deepEqual([waited.code, waited.stdout], [0, '42']);
    await quiet();
    assert.equal((await messages(parent)).length, before);
  });

  test('a failed child reports FAILED to the parent without flagging Alex', async () => {
    const sent = await sendFrom(parent, 'brief', ['acme-lead'], 'CRASH');
    const child = await settled(s, sent.stdout);
    assert.equal(child.thread.status, 'failed');
    assert.deepEqual([child.thread.unread, child.thread.needsYou], [false, false]);
    await waitFor(async () => (await messages(parent)).some((m) => m.meta.childThreadId === sent.stdout), { message: 'failure report' });
    const report = (await messages(parent)).find((m) => m.meta.childThreadId === sent.stdout);
    assert.match(report.text, /\n\nFAILED: Something broke/);
    await settled(s, parent);
  });

  test('explicit --parent, unknown parents, and children of a deleted parent', async () => {
    const bad = await s.api('POST', '/api/runs', { bot: 'acme-lead', text: 'hi', source: 'bot:brief', parentThreadId: 'thr_missing' });
    assert.equal(bad.status, 400);

    const top = await s.api('POST', '/api/runs', { bot: 'acme-lead', text: 'SAY:Morning', source: 'schedule' });
    const topThread = (await settled(s, top.body.threadId)).thread;
    assert.deepEqual([topThread.parentThreadId, topThread.unread], [null, true]);

    const tmp = await s.api('POST', '/api/threads', { bot: 'brief', text: 'SAY:tmp' });
    await settled(s, tmp.body.id);
    const sent = await sendFrom('', 'brief', ['acme-lead', '--parent', tmp.body.id], 'SLEEP:200 SAY:late result');
    await s.api('DELETE', `/api/threads/${tmp.body.id}`);
    const orphan = await settled(s, sent.stdout);
    assert.notEqual(orphan.thread.parentThreadId, tmp.body.id, 'repointed at the new thread');
    assert.deepEqual([orphan.thread.unread, orphan.thread.needsYou], [false, false]);
    assert.match((await messages(orphan.thread.parentThreadId)).find((m) => m.meta.childThreadId === sent.stdout).text, /late result/);
    await settled(s, orphan.thread.parentThreadId);
  });

  test('a restart reports interrupted children to their parent', async () => {
    const { store, runner } = s.pingu;
    const child = store.createThread({ bot: 'acme-lead', title: 'Long job', model: 'claude-haiku-5-5', effort: 'low', source: 'bot:brief', sessionId: crypto.randomUUID(), parentThreadId: parent });
    store.updateThread(child.id, { status: 'running' });
    runner.recover();
    assert.deepEqual([store.getThread(child.id).status, store.getThread(child.id).needsYou], ['failed', false]);
    const report = (await messages(parent)).find((m) => m.meta.childThreadId === child.id);
    assert.match(report.text, /^Report from Acme Lead \(Long job\):\n\nFAILED: Interrupted/);
    await settled(s, parent);
  });

  describe('a stopped child', () => {
    const reportsFor = async (parentId, childId) => (await messages(parentId)).filter((m) => m.meta.childThreadId === childId);
    const runningChild = async (parentId, args, text) => {
      const gate = join(s.root, `gate-${Math.random().toString(36).slice(2)}`);
      const sent = sendFrom(parentId, 'brief', args, `GATE:${gate} ${text}`);
      return { sent, gate };
    };
    const childByTitle = async (title) =>
      waitFor(async () => {
        const found = (await s.api('GET', '/api/threads')).body.find((t) => t.title === title);
        return found && (await s.api('GET', `/api/threads/${found.id}`)).body.thread.status === 'running' ? found.id : null;
      }, { message: `child "${title}" running` });

    test('reports once to the parent and starts a parent run', async () => {
      const created = await s.api('POST', '/api/threads', { bot: 'brief', text: 'SAY:Parent here', title: 'Stop parent' });
      const parentId = created.body.id;
      await settled(s, parentId);
      const { sent } = await runningChild(parentId, ['acme-lead', '--title', 'Stop me'], 'SAY:never finished');
      const childId = await childByTitle('Stop me');
      assert.equal((await sent).stdout, childId);
      const runs = () => s.calls().filter((c) => c.event === 'start' && c.env.PINGU_THREAD_ID === parentId).length;
      const before = runs();

      const stopped = await s.api('POST', `/api/threads/${childId}/stop`);
      assert.equal(stopped.body.status, 'idle');
      // stop() answers after the run has settled, so the report is already in the parent.
      const reports = await reportsFor(parentId, childId);
      assert.equal(reports.length, 1);
      assert.equal(reports[0].role, 'user');
      assert.deepEqual(reports[0].meta, { source: 'bot:acme-lead', from: 'acme-lead', childThreadId: childId });
      assert.equal(reports[0].text, 'Report from Acme Lead (Stop me):\n\nStopped by Alex before it finished.');
      const child = (await s.api('GET', `/api/threads/${childId}`)).body.thread;
      assert.deepEqual([child.status, child.unread, child.needsYou], ['idle', false, false]);

      await settled(s, parentId);
      assert.equal(runs(), before + 1, 'one parent run for the report');
      // Stopping the already stopped child again adds nothing.
      await s.api('POST', `/api/threads/${childId}/stop`);
      assert.equal((await reportsFor(parentId, childId)).length, 1);
    });

    test('a Chief of Staff parent gets the stop report at once, like a FAILED report', async () => {
      const created = await s.api('POST', '/api/threads', { bot: 'chief-of-staff', text: 'SAY:On it', title: 'CoS for stops' });
      const cos = created.body.id;
      await settled(s, cos);
      const runs = () => s.calls().filter((c) => c.event === 'start' && c.env.PINGU_THREAD_ID === cos).length;
      const before = runs();
      const env = { ...process.env, PINGU_URL: s.url, PINGU_THREAD_ID: cos, PINGU_BOT: 'chief-of-staff' };
      const gate = join(s.root, 'gate-cos-stop');
      const sent = new Promise((resolve) => execFile(PINGU_SEND, ['acme-lead', '--title', 'CoS child'], { env }, (e, out) => resolve(out.trim())).stdin.end(`GATE:${gate} SAY:x`));
      const childId = await childByTitle('CoS child');
      assert.equal(await sent, childId);
      await s.api('POST', `/api/threads/${childId}/stop`);
      assert.equal((await reportsFor(cos, childId)).length, 1);
      assert.equal((await s.api('GET', `/api/threads/${cos}`)).body.thread.pendingReports, 0, 'not held');
      await settled(s, cos);
      assert.equal(runs(), before + 1);
    });

    test('a queued child that is stopped before it starts still reports', async () => {
      const { store, runner } = s.pingu;
      const created = await s.api('POST', '/api/threads', { bot: 'brief', text: 'SAY:Parent here', title: 'Queued stop parent' });
      await settled(s, created.body.id);
      const child = store.createThread({ bot: 'acme-lead', title: 'Never started', model: 'claude-haiku-5-5', effort: 'low', source: 'bot:brief', sessionId: crypto.randomUUID(), parentThreadId: created.body.id });
      store.addMessage({ threadId: child.id, role: 'user', text: 'SAY:hi', meta: { source: 'bot:brief' }, pending: true });
      store.updateThread(child.id, { status: 'queued' });
      await runner.stop(child.id);
      assert.equal((await reportsFor(created.body.id, child.id)).length, 1);
      await settled(s, created.body.id);
    });

    test('a child the parent waited on with --wait reports nothing', async () => {
      const created = await s.api('POST', '/api/threads', { bot: 'brief', text: 'SAY:Parent here', title: 'Wait parent' });
      const parentId = created.body.id;
      await settled(s, parentId);
      const { sent } = await runningChild(parentId, ['acme-lead', '--title', 'Waited on', '--wait'], 'SAY:never finished');
      const childId = await childByTitle('Waited on');
      await s.api('POST', `/api/threads/${childId}/stop`);
      await sent; // the waiter is released by the stop
      assert.equal((await reportsFor(parentId, childId)).length, 0);
      assert.equal((await messages(parentId)).filter((m) => m.role === 'user').length, 1, 'the parent got no new message');
    });

    test('a stopped child whose parent was deleted starts no new thread and flags nobody', async () => {
      const created = await s.api('POST', '/api/threads', { bot: 'brief', text: 'SAY:tmp', title: 'Doomed parent' });
      await settled(s, created.body.id);
      const { sent } = await runningChild('', ['acme-lead', '--title', 'Orphan', '--parent', created.body.id], 'SAY:never finished');
      const childId = await childByTitle('Orphan');
      await sent;
      await s.api('DELETE', `/api/threads/${created.body.id}`);
      const before = s.pingu.store.listThreads({ archived: 'all' }).length;
      const stopped = await s.api('POST', `/api/threads/${childId}/stop`);
      assert.equal(stopped.status, 200);
      assert.equal(stopped.body.status, 'idle');
      assert.equal((await s.api('GET', `/api/threads/${created.body.id}`)).status, 404);
      assert.equal(stopped.body.parentThreadId, created.body.id, 'a stop report makes no replacement thread');
      assert.equal(s.pingu.store.listThreads({ archived: 'all' }).length, before);
      assert.deepEqual([stopped.body.unread, stopped.body.needsYou], [false, false]);
    });
  });
});

describe('a child whose parent thread was deleted', () => {
  let s;
  const messages = async (id) => (await s.api('GET', `/api/threads/${id}`)).body.messages;
  const preamble = (id) => {
    const call = s.calls().find((c) => c.event === 'start' && c.env.PINGU_THREAD_ID === id);
    return call.args[call.args.indexOf('--append-system-prompt') + 1];
  };
  // A child row with a parent that never existed (or was deleted), and a message that runs it.
  const orphan = (text, { source = 'bot:brief', title = 'Orphan work', status } = {}) => {
    const { store, runner } = s.pingu;
    const child = store.createThread({ bot: 'acme-lead', title, model: 'claude-haiku-5-5', effort: 'low', source, sessionId: crypto.randomUUID(), parentThreadId: 'thr_deleted' });
    if (status) store.updateThread(child.id, { status });
    if (text) {
      store.addMessage({ threadId: child.id, role: 'user', text, meta: { source }, pending: true });
      runner.enqueue(child.id);
    }
    return child.id;
  };
  const target = (childId) => s.pingu.store.getThread(childId).parentThreadId;

  before(async () => {
    s = await startServer();
  });
  after(() => s.close());

  test('its final report lands in a new thread for the parent bot, which runs; the child never flags Alex', async () => {
    const created = await s.api('POST', '/api/threads', { bot: 'brief', text: 'SAY:tmp', title: 'Doomed parent' });
    await settled(s, created.body.id);
    const gate = join(s.root, 'gate-orphan');
    const sent = new Promise((resolve) => {
      const env = { ...process.env, PINGU_URL: s.url, PINGU_THREAD_ID: created.body.id, PINGU_BOT: 'brief' };
      execFile(PINGU_SEND, ['acme-lead', '--title', 'Orphan work'], { env }, (e, out) => resolve(out.trim())).stdin.end(`GATE:${gate} SAY:The final result.`);
    });
    const childId = await sent;
    await waitFor(() => s.pingu.runner.active.has(childId), { message: 'child running' });
    const before = s.pingu.store.listThreads({ archived: 'all' }).length;
    await s.api('DELETE', `/api/threads/${created.body.id}`);
    assert.equal(s.pingu.store.listThreads({ archived: 'all' }).length, before - 1, 'no thread is made until a report is posted');
    const seen = [];
    s.pingu.bus.on('thread.updated', (t) => seen.push(t));
    writeFileSync(gate, 'open');
    const child = await settled(s, childId);

    const newId = child.thread.parentThreadId;
    assert.notEqual(newId, created.body.id);
    const fresh = await settled(s, newId);
    assert.deepEqual([fresh.thread.bot, fresh.thread.source, fresh.thread.parentThreadId], ['brief', 'bot:acme-lead', null]);
    assert.equal(fresh.thread.title, 'Report from Acme Lead (Orphan work)');
    assert.equal(fresh.thread.model, 'claude-sonnet-5-5', "the bot's own defaults");
    const report = fresh.messages.find((m) => m.meta.childThreadId === childId);
    assert.match(report.text, /^Report from Acme Lead \(Orphan work\):\n\n\(The thread that started this work, thr_\w+, was deleted, so this report starts a new thread\.\)\n\nThe final result\.$/);
    assert.ok(report.text.includes(created.body.id));
    assert.equal(fresh.messages.at(-1).role, 'assistant', 'the parent bot ran on it');
    assert.deepEqual([child.thread.unread, child.thread.needsYou], [false, false]);
    assert.ok(!(await s.api('GET', '/api/inbox')).body.some((t) => t.id === childId));
    assert.ok(seen.some((t) => t.id === newId), 'apps hear about the new thread');
    assert.ok(seen.some((t) => t.id === childId && t.parentThreadId === newId), 'and about the child pointing at it');

    // Later reports follow the repointed parent.
    await s.api('POST', '/api/runs', { bot: 'acme-lead', threadId: childId, text: 'SAY:Second result.', source: 'bot:brief' });
    await settled(s, childId);
    await waitFor(async () => (await messages(newId)).filter((m) => m.meta.childThreadId === childId).length === 2, { message: 'second report' });
    await settled(s, newId);
    assert.equal(s.pingu.store.listThreads({ archived: 'all' }).length, before, 'the deleted parent was replaced by exactly one thread');
  });

  test('a failure reaches the new thread too, urgent and not flagging the child', async () => {
    const childId = orphan('CRASH');
    const child = await settled(s, childId);
    assert.deepEqual([child.thread.status, child.thread.unread, child.thread.needsYou], ['failed', false, false]);
    assert.match(preamble(childId), /started this thread from thread thr_deleted, which has since been deleted/, 'the run starting after the delete names the parent bot from its source');
    const fresh = await settled(s, target(childId));
    assert.equal(fresh.thread.bot, 'brief');
    assert.match(fresh.messages.find((m) => m.meta.childThreadId === childId).text, /was deleted[\s\S]*FAILED: Something broke$/);
  });

  test('a restart that interrupts it reports FAILED: Interrupted to the new thread', async () => {
    const childId = orphan(null, { status: 'running' });
    s.pingu.runner.recover();
    const t = s.pingu.store.getThread(childId);
    assert.deepEqual([t.status, t.needsYou, t.unread], ['failed', false, false]);
    assert.match((await messages(t.parentThreadId)).find((m) => m.meta.childThreadId === childId).text, /FAILED: Interrupted/);
    await settled(s, t.parentThreadId);
  });

  test('a bot that no longer exists is replaced by the Chief of Staff, and a quiet NO_REPLY child makes no thread', async () => {
    const quiet = orphan('SAY:NO_REPLY');
    assert.deepEqual(await settled(s, quiet), { deleted: true });
    const childId = orphan('SAY:Report for nobody', { source: 'bot:retired-bot' });
    const child = await settled(s, childId);
    const fresh = await settled(s, child.thread.parentThreadId);
    assert.equal(fresh.thread.bot, 'chief-of-staff');
    assert.equal(fresh.thread.source, 'bot:acme-lead');
    assert.match(fresh.messages[0].text, /Report for nobody/);
    assert.equal(fresh.thread.pendingReports, 0, 'a Chief of Staff thread does not hold this report');
  });
});
