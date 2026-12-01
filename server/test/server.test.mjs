import assert from 'node:assert/strict';
import { execFile } from 'node:child_process';
import { createServer } from 'node:http';
import { existsSync, readFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { after, before, describe, test } from 'node:test';
import { fileURLToPath } from 'node:url';
import { collectEvents, settled, startServer, waitFor } from './helpers.mjs';

const PINGU_SEND = fileURLToPath(new URL('../../bin/pingu-send', import.meta.url));

describe('pingu server', () => {
  let s;
  before(async () => {
    s = await startServer();
  });
  after(() => s.close());

  test('bots, models and health', async () => {
    const bots = await s.api('GET', '/api/bots');
    assert.deepEqual(bots.body[0], { id: 'brief', name: 'Brief', description: 'Write the morning brief.', model: 'claude-sonnet-5-5', effort: 'medium', fast: false, emoji: '🐧', avatarVersion: null });
    const models = await s.api('GET', '/api/models');
    assert.deepEqual(models.body.efforts, ['low', 'medium', 'high', 'xhigh', 'max']);
    assert.equal((await s.api('GET', '/api/health')).body.ok, true);
  });

  test('a new thread streams deltas, activity and a final reply over SSE', async () => {
    const stream = await collectEvents(s.url);
    const created = await s.api('POST', '/api/threads', { bot: 'brief', text: 'Morning check\nmore detail', model: 'claude-haiku-5-5', effort: 'low' });
    assert.equal(created.status, 201);
    assert.equal(created.body.title, 'Morning check');
    const { thread, messages } = await settled(s, created.body.id);
    await stream.stop();

    assert.deepEqual(messages.map((m) => m.role), ['user', 'activity', 'assistant']);
    assert.equal(messages[1].text, 'Bash: ls -la');
    assert.equal(messages[2].text, 'Hello world');
    assert.equal(messages[2].meta.account, 'a');
    assert.equal(messages[2].meta.model, 'claude-haiku-5-5');
    assert.equal(typeof messages[2].meta.costUsd, 'number');
    assert.equal(thread.status, 'idle');
    assert.equal(thread.unread, true);
    assert.equal(thread.account, 'a');
    assert.equal(thread.preview, 'Hello world');
    assert.equal(thread.needsYou, false);
    assert.ok(!(await s.api('GET', '/api/inbox')).body.some((t) => t.id === thread.id), 'a plain reply is unread, not in the inbox');

    const mine = stream.events.filter((e) => (e.data.threadId ?? e.data.id) === thread.id);
    const deltas = mine.filter((e) => e.type === 'message.delta');
    assert.equal(deltas.map((e) => e.data.text).join(''), 'Hello world');
    assert.ok(deltas.length >= 2);
    assert.ok(mine.some((e) => e.type === 'message.created' && e.data.role === 'activity'));
    assert.ok(mine.some((e) => e.type === 'message.completed' && e.data.text === 'Hello world'));
    assert.ok(mine.some((e) => e.type === 'thread.updated' && e.data.status === 'running'));
    assert.ok(!mine.some((e) => e.type === 'message.delta' && e.data.text.includes('SUBAGENT')));

    const call = s.calls().find((c) => c.event === 'start' && c.env.PINGU_THREAD_ID === thread.id);
    assert.ok(call.args.includes('--session-id'));
    assert.ok(call.args.includes('--dangerously-skip-permissions'));
    assert.equal(call.env.PINGU_BOT, 'brief');
    assert.equal(call.env.ANTHROPIC_API_KEY, undefined, 'API keys never reach claude');
    assert.equal(call.env.CLAUDE_CODE_AUTO_COMPACT_WINDOW, '200000', 'sessions compact at 150k');
    assert.equal(call.env.CLAUDE_AUTOCOMPACT_PCT_OVERRIDE, '83.3333');
    const preamble = call.args[call.args.indexOf('--append-system-prompt') + 1];
    assert.match(preamble, /You are the Brief in Pingu/);
    assert.match(preamble, /Pingu app on Alex's Mac and phone/);

    // Second message resumes the same session; reading clears unread.
    await s.api('PATCH', `/api/threads/${thread.id}`, { unread: false });
    await s.api('POST', `/api/threads/${thread.id}/messages`, { text: 'SAY:Second' });
    const second = await settled(s, thread.id);
    assert.equal(second.messages.at(-1).text, 'Second');
    const resumed = s.calls().filter((c) => c.event === 'start' && c.env.PINGU_THREAD_ID === thread.id).at(-1);
    assert.equal(resumed.args[resumed.args.indexOf('--resume') + 1], call.args[call.args.indexOf('--session-id') + 1]);
  });

  test('queued messages on one thread run one at a time, in order (live input off)', async () => {
    s.config.liveInput = false; // with live input on, the second message goes into the running process instead (live-input.test.mjs)
    const created = await s.api('POST', '/api/threads', { bot: 'brief', text: 'SLEEP:200 SAY:one' });
    await s.api('POST', `/api/threads/${created.body.id}/messages`, { text: 'SAY:two' });
    const { messages } = await settled(s, created.body.id);
    delete s.config.liveInput;
    assert.deepEqual(messages.filter((m) => m.role === 'assistant').map((m) => m.text), ['one', 'two']);
    const starts = s.calls().filter((c) => c.event === 'start' && c.env.PINGU_THREAD_ID === created.body.id);
    const firstEnd = s.calls().find((c) => c.event === 'end' && c.start === starts[0].start);
    assert.ok(starts[1].start >= firstEnd.end, 'second run starts after the first ends');
  });

  test('NO_REPLY deletes threads not started by Alex; Alex threads stay', async () => {
    const run = await s.api('POST', '/api/runs', { bot: 'brief', text: 'SAY:NO_REPLY', source: 'heartbeat' });
    assert.equal(run.status, 200);
    assert.deepEqual(await settled(s, run.body.threadId), { deleted: true });

    const mine = await s.api('POST', '/api/threads', { bot: 'brief', text: 'SAY:NO_REPLY' });
    const { thread } = await settled(s, mine.body.id);
    assert.equal(thread.source, 'steve');
  });

  test('a NO_REPLY in a longer thread is never stored or shown', async () => {
    const created = await s.api('POST', '/api/threads', { bot: 'brief', text: 'SAY:First answer' });
    await settled(s, created.body.id);
    await s.api('PATCH', `/api/threads/${created.body.id}`, { unread: false });
    const stream = await collectEvents(s.url);
    await s.api('POST', `/api/threads/${created.body.id}/messages`, { text: 'SAY:NO_REPLY' });
    const { thread, messages } = await settled(s, created.body.id);
    assert.deepEqual(messages.filter((m) => m.role === 'assistant').map((m) => m.text), ['First answer']);
    assert.equal(thread.preview, 'SAY:NO_REPLY', 'preview is the last real message, not NO_REPLY');
    assert.deepEqual([thread.unread, thread.needsYou], [false, false]);
    await stream.stop();
    const deleted = stream.events.filter((e) => e.type === 'message.deleted');
    assert.equal(deleted.length, 1);
    assert.equal(deleted[0].data.threadId, created.body.id);
    assert.ok(!messages.some((m) => m.id === deleted[0].data.id));
    assert.ok(!stream.events.some((e) => e.type === 'message.completed' && e.data.text === 'NO_REPLY'));
  });

  test('NO_REPLY seen only by the final check is dropped; a real final reply replaces a NO_REPLY block', async () => {
    const created = await s.api('POST', '/api/threads', { bot: 'brief', text: 'SAY:First answer' });
    await settled(s, created.body.id);
    const stream = await collectEvents(s.url);
    await s.api('POST', `/api/threads/${created.body.id}/messages`, { text: 'SAY:NO_REPLY\nNEEDS_OWNER' });
    let state = await settled(s, created.body.id);
    assert.deepEqual(state.messages.filter((m) => m.role === 'assistant').map((m) => m.text), ['First answer']);
    assert.equal(stream.events.filter((e) => e.type === 'message.deleted').length, 1);

    // The block streams as a bare NO_REPLY (and is dropped) but the run's result is a real reply.
    await s.api('POST', `/api/threads/${created.body.id}/messages`, { text: 'FINAL:Actual answer SAY:NO_REPLY' });
    state = await settled(s, created.body.id);
    await stream.stop();
    assert.deepEqual(state.messages.filter((m) => m.role === 'assistant').map((m) => m.text), ['First answer', 'Actual answer']);
    assert.equal(state.thread.preview, 'Actual answer');
    assert.ok(stream.events.some((e) => e.type === 'message.completed' && e.data.text === 'Actual answer'));
  });

  test('needsYou from NEEDS_OWNER (line stripped) and from failures', async () => {
    const run = await s.api('POST', '/api/runs', { bot: 'brief', text: 'SAY:Draft ready.\nNEEDS_OWNER', source: 'schedule', title: 'Draft' });
    const done = await settled(s, run.body.threadId);
    assert.equal(done.thread.needsYou, true);
    assert.equal(done.thread.unread, true);
    assert.equal(done.thread.title, 'Draft');
    assert.equal(done.messages.at(-1).text, 'Draft ready.');
    const inbox = await s.api('GET', '/api/inbox');
    assert.ok(inbox.body.some((t) => t.id === run.body.threadId));

    await s.api('POST', `/api/threads/${run.body.threadId}/messages`, { text: 'SAY:Sent.' });
    assert.equal((await s.api('GET', `/api/threads/${run.body.threadId}`)).body.thread.needsYou, false);
    const answered = await settled(s, run.body.threadId);
    assert.deepEqual([answered.thread.needsYou, answered.thread.unread], [false, true]);
    assert.ok(!(await s.api('GET', '/api/inbox')).body.some((t) => t.id === run.body.threadId));

    // Answering a running thread goes in live (no status change) but still tells the apps it left the inbox.
    const busy = await s.api('POST', '/api/threads', { bot: 'brief', text: 'SLEEP:3000 SAY:busy' });
    await waitFor(async () => (await s.api('GET', `/api/threads/${busy.body.id}`)).body.thread.status === 'running');
    await s.api('PATCH', `/api/threads/${busy.body.id}`, { needsYou: true });
    const stream = await collectEvents(s.url);
    await s.api('POST', `/api/threads/${busy.body.id}/messages`, { text: 'SAY:yes' });
    await waitFor(() => stream.events.some((e) => e.type === 'thread.updated' && e.data.id === busy.body.id && e.data.status === 'running' && e.data.needsYou === false), { timeout: 1000, message: 'thread.updated with needsYou false before the turn ends' });
    await stream.stop();
    await settled(s, busy.body.id);

    const crash = await s.api('POST', '/api/runs', { bot: 'brief', text: 'CRASH', source: 'schedule' });
    const failed = await settled(s, crash.body.threadId);
    assert.equal(failed.thread.status, 'failed');
    assert.equal(failed.thread.needsYou, true);
    assert.equal(failed.messages.at(-1).role, 'error');
    assert.match(failed.messages.at(-1).text, /Something broke/);
  });

  test('usage limit cools the account, copies the transcript and resumes on the next one', async () => {
    const created = await s.api('POST', '/api/threads', { bot: 'brief', text: 'SAY:first' });
    await settled(s, created.body.id);
    await s.api('POST', `/api/threads/${created.body.id}/messages`, { text: 'LIMIT_ON:acct-a SAY:moved' });
    const { thread, messages } = await settled(s, created.body.id);

    assert.equal(thread.account, 'b');
    assert.equal(thread.status, 'idle');
    assert.equal(messages.at(-1).text, 'moved');
    assert.ok(messages.some((m) => m.role === 'activity' && /Account a hit its usage limit.*retrying on b/.test(m.text)));
    const cooling = JSON.parse(readFileSync(join(s.stateDir, 'accounts.json'), 'utf8'));
    assert.ok(new Date(cooling.a.coolingUntil) > new Date());
    const onB = s.calls().filter((c) => c.event === 'start' && c.env.PINGU_THREAD_ID === thread.id && c.configDir === 'acct-b');
    assert.ok(onB[0].args.includes('--resume'), 'resumed on b from the copied transcript');

    writeFileSync(join(s.stateDir, 'accounts.json'), JSON.stringify({ a: cooling.a, b: cooling.a }));
    await s.api('POST', `/api/threads/${thread.id}/messages`, { text: 'SAY:nope' });
    const failed = await settled(s, thread.id);
    assert.equal(failed.thread.status, 'failed');
    assert.match(failed.messages.at(-1).text, /cooling down or unavailable/);
    writeFileSync(join(s.stateDir, 'accounts.json'), '{}');
  });

  test('an expired login benches the account and moves the run on, without a watchdog retry', async () => {
    const gaugeFile = join(s.stateDir, 'usage-limits.json');
    const gaugeBefore = readFileSync(gaugeFile, 'utf8'); // the limit test above left account a at 100% (which would put b first); the gauge test below reads that
    writeFileSync(gaugeFile, '{}');
    const created = await s.api('POST', '/api/threads', { bot: 'brief', text: 'SAY:first' });
    await settled(s, created.body.id);
    await s.api('POST', `/api/threads/${created.body.id}/messages`, { text: 'AUTH_FAIL_ON:acct-a SAY:moved' });
    const { thread, messages } = await settled(s, created.body.id);

    assert.equal(thread.account, 'b');
    assert.equal(thread.status, 'idle');
    assert.equal(messages.at(-1).text, 'moved');
    assert.ok(messages.some((m) => m.role === 'activity' && /Account a: Claude login expired.*retrying on b/.test(m.text)));
    assert.ok(!messages.some((m) => /Watchdog/.test(m.text)), 'no watchdog continuation on the dead login');
    const cooling = JSON.parse(readFileSync(join(s.stateDir, 'accounts.json'), 'utf8'));
    assert.ok(new Date(cooling.a.coolingUntil) > new Date(Date.now() + 20 * 3600_000));
    assert.match(cooling.a.reason, /^login expired/);
    writeFileSync(join(s.stateDir, 'accounts.json'), '{}');
    writeFileSync(gaugeFile, gaugeBefore);
  });

  test('a resumed thread over 60k and quiet for an hour is compacted first; recent, small or compacted ones are not', async () => {
    const created = await s.api('POST', '/api/threads', { bot: 'brief', text: 'CTX:90000 CTX_AGO:120 SAY:one' });
    const id = created.body.id;
    await settled(s, id);
    const mine = () => s.calls().filter((c) => c.event === 'start' && c.env.PINGU_THREAD_ID === id);
    await s.api('POST', `/api/threads/${id}/messages`, { text: 'SAY:two' });
    const second = await settled(s, id);
    assert.equal(second.messages.at(-1).text, 'two');
    const starts = mine();
    assert.equal(starts.length, 3);
    const [, compact, run] = starts;
    assert.equal(compact.prompt, '/compact');
    assert.ok(compact.args.includes('--resume') && compact.args.includes('--strict-mcp-config'));
    assert.equal(compact.args[compact.args.indexOf('--resume') + 1], run.args[run.args.indexOf('--resume') + 1], 'same session');
    assert.ok(!compact.args.includes('--append-system-prompt'));
    assert.equal(compact.env.CLAUDE_AUTOCOMPACT_PCT_OVERRIDE, '83.3333', 'same env as the run');
    assert.ok(compact.start < run.start, 'compacts before the run starts');
    assert.ok(second.messages.some((m) => m.role === 'activity' && m.text === 'Compacted the conversation before resuming (was 90k)'));

    // The boundary is now the last context (3k): no second compaction.
    await s.api('POST', `/api/threads/${id}/messages`, { text: 'SAY:three' });
    await settled(s, id);
    assert.equal(mine().filter((c) => c.prompt === '/compact').length, 1);

    // Over 60k but the cache is still warm: no compaction.
    const recent = await s.api('POST', '/api/threads', { bot: 'brief', text: 'CTX:90000 CTX_AGO:5 SAY:one' });
    await settled(s, recent.body.id);
    await s.api('POST', `/api/threads/${recent.body.id}/messages`, { text: 'SAY:two' });
    await settled(s, recent.body.id);
    // Quiet but small: no compaction.
    const small = await s.api('POST', '/api/threads', { bot: 'brief', text: 'CTX:50000 CTX_AGO:120 SAY:one' });
    await settled(s, small.body.id);
    await s.api('POST', `/api/threads/${small.body.id}/messages`, { text: 'SAY:two' });
    await settled(s, small.body.id);
    const prompts = s.calls().filter((c) => c.event === 'start' && [recent.body.id, small.body.id].includes(c.env.PINGU_THREAD_ID)).map((c) => c.prompt);
    assert.ok(!prompts.includes('/compact'));

    // A compaction that fails leaves the run to go ahead on the full transcript.
    const broken = await s.api('POST', '/api/threads', { bot: 'brief', text: 'CTX:90000 CTX_AGO:120 COMPACT_BREAKS SAY:one' });
    await settled(s, broken.body.id);
    await s.api('POST', `/api/threads/${broken.body.id}/messages`, { text: 'SAY:still here' });
    const after = await settled(s, broken.body.id);
    assert.equal(after.thread.status, 'idle');
    assert.equal(after.messages.at(-1).text, 'still here');
    assert.ok(after.messages.some((m) => m.role === 'activity' && m.text === "Couldn't compact the conversation (Compaction failed); resuming in full"));
    assert.equal(s.calls().filter((c) => c.event === 'start' && c.env.PINGU_THREAD_ID === broken.body.id && c.prompt === '/compact').length, 1);

    // Stop during the compaction: no run starts after it.
    const slow = await s.api('POST', '/api/threads', { bot: 'brief', text: 'CTX:90000 CTX_AGO:120 COMPACT_SLOW SAY:one' });
    await settled(s, slow.body.id);
    await s.api('POST', `/api/threads/${slow.body.id}/messages`, { text: 'SAY:never' });
    await waitFor(async () => (await s.api('GET', `/api/threads/${slow.body.id}`)).body.messages.some((m) => /^Compacting the conversation/.test(m.text)), { message: 'compacting' });
    await waitFor(() => s.calls().some((c) => c.event === 'start' && c.env.PINGU_THREAD_ID === slow.body.id && c.prompt === '/compact'), { message: 'the compact process' });
    const stop = await s.api('POST', `/api/threads/${slow.body.id}/stop`);
    assert.equal(stop.body.status, 'idle');
    const slowStarts = s.calls().filter((c) => c.event === 'start' && c.env.PINGU_THREAD_ID === slow.body.id);
    assert.deepEqual(slowStarts.map((c) => c.prompt === '/compact'), [false, true], 'the run itself never started');
    const end = (await s.api('GET', `/api/threads/${slow.body.id}`)).body.messages;
    assert.equal(end.at(-1).text, 'Stopped');
    assert.ok(end.some((m) => m.role === 'activity' && m.text === 'Compaction cancelled'));
    assert.ok(!end.some((m) => m.text === 'never' && m.role === 'assistant'));
  });

  test('plan gauge: every run records utilisation; an account at 90% is passed over, a resumed thread stays put below it', async () => {
    // The usage-limit test above marked a's five_hour window full (a rejection records 100%).
    assert.equal(JSON.parse(readFileSync(join(s.stateDir, 'usage-limits.json'), 'utf8')).a.five_hour.utilization, 1);
    writeFileSync(join(s.stateDir, 'usage-limits.json'), '{}');
    const poolFile = join(s.stateDir, '..', 'accounts.json');
    const original = readFileSync(poolFile, 'utf8');
    const pool = JSON.parse(original);
    for (const acct of pool.pool) if (acct.name !== 'g') acct.group = 'seats';
    writeFileSync(poolFile, JSON.stringify(pool));
    const first = await s.api('POST', '/api/runs', { bot: 'brief', text: 'GAUGE:0.5 SAY:one', source: 'schedule' });
    const one = await settled(s, first.body.threadId);
    assert.equal(one.thread.account, 'a');
    const gauge = () => JSON.parse(readFileSync(join(s.stateDir, 'usage-limits.json'), 'utf8'));
    assert.equal(gauge().a.five_hour.utilization, 0.5);
    assert.ok(new Date(gauge().a.five_hour.resetsAt) > new Date() && gauge().a.five_hour.seenAt);

    // b busier than a: the thread stays on a (sticky) even though a new thread would also pick a.
    writeFileSync(join(s.stateDir, 'usage-limits.json'), JSON.stringify({ ...gauge(), b: { seven_day: { utilization: 0.2, resetsAt: new Date(Date.now() + 86400e3).toISOString() } } }));
    await s.api('POST', `/api/threads/${one.thread.id}/messages`, { text: 'GAUGE:0.85 SAY:still' });
    assert.equal((await settled(s, one.thread.id)).thread.account, 'a', 'resumed thread keeps its account under 90%');
    const fresh = await s.api('POST', '/api/runs', { bot: 'brief', text: 'SAY:fresh', source: 'schedule' });
    assert.equal((await settled(s, fresh.body.threadId)).thread.account, 'b', 'a new thread takes the least-used account');

    // a reaches 90%: the resumed thread moves to b, with its conversation.
    await s.api('POST', `/api/threads/${one.thread.id}/messages`, { text: 'GAUGE:0.92 SAY:last on a' });
    await settled(s, one.thread.id);
    await s.api('POST', `/api/threads/${one.thread.id}/messages`, { text: 'SAY:moved by gauge' });
    const moved = await settled(s, one.thread.id);
    assert.equal(moved.thread.account, 'b');
    assert.equal(moved.messages.at(-1).text, 'moved by gauge');
    const onB = s.calls().filter((c) => c.event === 'start' && c.env.PINGU_THREAD_ID === one.thread.id && c.configDir === 'acct-b');
    assert.ok(onB.at(-1).args.includes('--resume'), 'resumed on b from the copied transcript');
    writeFileSync(join(s.stateDir, 'usage-limits.json'), '{}');
    writeFileSync(poolFile, original);
  });

  test('auth over Tailscale Serve; /api/runs is local only', async () => {
    assert.equal((await s.api('GET', '/api/threads', null, { 'Tailscale-User-Login': 'alex@example.com' })).status, 200);
    assert.equal((await s.api('GET', '/api/threads', null, { 'Tailscale-User-Login': 'eve@example.com' })).status, 403);
    assert.equal((await s.api('GET', '/api/threads', null, { 'X-Forwarded-For': '203.0.113.2' })).status, 403);
    const events = await collectEvents(s.url, { 'Tailscale-User-Login': 'eve@example.com' });
    assert.equal(events.status, 403);
    await events.stop();
    const run = await s.api('POST', '/api/runs', { bot: 'brief', text: 'hi', source: 'schedule' }, { 'Tailscale-User-Login': 'alex@example.com' });
    assert.equal(run.status, 403);
    const health = await s.api('GET', '/api/health', null, { 'Tailscale-User-Login': 'alex@example.com' });
    assert.deepEqual([health.body.via, health.body.user, health.body.authorized], ['tailscale', 'alex@example.com', true]);
  });

  test('stop kills the whole process group and leaves the thread idle', async () => {
    const pidFile = join(s.root, 'grandchild.pid');
    const created = await s.api('POST', '/api/threads', { bot: 'brief', text: `CHILD_PID:${pidFile} SLEEP:20000` });
    await waitFor(() => existsSync(pidFile) && readFileSync(pidFile, 'utf8'), { message: 'grandchild pid' });
    await s.api('POST', `/api/threads/${created.body.id}/messages`, { text: 'SAY:queued behind the stop' });
    const stopped = await s.api('POST', `/api/threads/${created.body.id}/stop`);
    assert.equal(stopped.status, 200);
    assert.equal(stopped.body.status, 'idle', 'stop answers once the run is gone');
    const { thread, messages } = await settled(s, created.body.id);
    assert.equal(thread.status, 'idle');
    assert.equal(messages.at(-1).role, 'error');
    assert.equal(messages.at(-1).text, 'Stopped');
    assert.ok(!messages.some((m) => m.text === 'queued behind the stop'), 'queued messages are dropped');
    const pid = Number(readFileSync(pidFile, 'utf8'));
    await waitFor(() => {
      try {
        process.kill(pid, 0);
        return false;
      } catch {
        return true;
      }
    }, { message: 'grandchild to die' });
  });

  test('attachments are saved and listed in the prompt; delete removes them', async () => {
    const created = await s.api('POST', '/api/threads', {
      bot: 'brief',
      text: 'Look at this',
      attachments: [{ name: '../shot one.png', mime: 'image/png', dataBase64: Buffer.from('png-bytes').toString('base64') }],
    });
    const { messages } = await settled(s, created.body.id);
    const file = messages[0].meta.attachments[0];
    assert.equal(file.name, '../shot one.png');
    assert.ok(file.path.startsWith(join(s.stateDir, 'attachments', created.body.id)));
    assert.equal(readFileSync(file.path, 'utf8'), 'png-bytes');
    const call = s.calls().find((c) => c.event === 'start' && c.env.PINGU_THREAD_ID === created.body.id);
    assert.match(call.prompt, new RegExp(`${file.path.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')} \\(image/png\\)`));

    assert.equal((await s.api('DELETE', `/api/threads/${created.body.id}`)).status, 204);
    assert.equal((await s.api('GET', `/api/threads/${created.body.id}`)).status, 404);
    assert.equal(existsSync(file.path), false);
  });

  test('pingu-send --wait prints the joined report text when the server gives it, else the reply', async () => {
    const run = async (answer) => {
      const stub = createServer((req, res) => {
        req.resume();
        req.on('end', () => res.end(JSON.stringify(answer)));
      });
      await new Promise((resolve) => stub.listen(0, '127.0.0.1', resolve));
      try {
        return await new Promise((resolve) => {
          const child = execFile(PINGU_SEND, ['brief', '--wait'], { env: { ...process.env, PINGU_URL: `http://127.0.0.1:${stub.address().port}`, PINGU_BOT: '', PINGU_THREAD_ID: '' } }, (error, stdout, stderr) =>
            resolve({ code: error?.code ?? 0, stdout: stdout.trim(), stderr }),
          );
          child.stdin.end('hi');
        });
      } finally {
        stub.close();
      }
    };
    assert.deepEqual(await run({ ok: true, reply: 'last', reportText: 'held\n\nlast' }).then((r) => [r.code, r.stdout]), [0, 'held\n\nlast']);
    assert.deepEqual(await run({ ok: true, reply: 'last' }).then((r) => [r.code, r.stdout]), [0, 'last']);
    const failed = await run({ ok: false, reply: 'FAILED: Timed out.', reportText: 'FAILED: Timed out.\n\nEarlier in this run it replied:\n\nheld' });
    assert.equal(failed.code, 1);
    assert.match(failed.stdout, /Earlier in this run it replied:\n\nheld$/);
    assert.match(failed.stderr, /^pingu-send: FAILED: Timed out\.$/m);
  });

  test('a server error that escapes a run fails it with the "Pingu server error:" opening', async () => {
    const { runner } = s.pingu;
    const execute = runner.execute.bind(runner);
    runner.execute = async () => {
      runner.execute = execute;
      throw new Error('boom');
    };
    const out = await s.api('POST', '/api/runs', { bot: 'brief', text: 'SAY:never', source: 'heartbeat', wait: true });
    assert.equal(out.body.ok, false);
    assert.equal(out.body.reply, 'FAILED: Pingu server error: boom', 'the opening scripts/notice/reader.mjs reads as infrastructure');
    const { messages } = await settled(s, out.body.threadId);
    assert.equal(messages.find((m) => m.role === 'error').text, 'Pingu server error: boom');
  });

  test('pingu-send --wait prints the reply; failures exit 1', async () => {
    const send = (args, input) =>
      new Promise((resolve) => {
        const child = execFile(PINGU_SEND, args, { env: { ...process.env, PINGU_URL: s.url, PINGU_BOT: '', PINGU_THREAD_ID: '' } }, (error, stdout, stderr) =>
          resolve({ code: error?.code ?? 0, stdout: stdout.trim(), stderr }),
        );
        child.stdin.end(input);
      });
    const ok = await send(['brief', '--wait', '--title', 'Ping', '--model', 'claude-haiku-5-5', '--effort', 'low'], 'SAY:pong');
    assert.deepEqual([ok.code, ok.stdout], [0, 'pong']);
    const bad = await send(['brief', '--wait'], 'CRASH');
    assert.equal(bad.code, 1);
    assert.match(bad.stdout, /^FAILED: Something broke/);
    assert.match(bad.stderr, /^pingu-send: FAILED: Something broke/m, 'the first line of a failed reply is also on stderr');
    const fast = await send(['brief', '--wait', '--fast'], 'SAY:quick');
    const fastThread = (await s.api('GET', '/api/threads?archived=all')).body.find((t) => t.preview === 'quick');
    assert.deepEqual([fast.code, fastThread.fast], [0, true]);
    await send(['brief', '--wait', '--no-fast', '--thread', fastThread.id], 'SAY:slow');
    assert.equal((await s.api('GET', `/api/threads/${fastThread.id}`)).body.thread.fast, false, '--no-fast switches an existing thread');
    const plain = await send(['brief', '--source', 'heartbeat'], 'SAY:hello');
    assert.match(plain.stdout, /^thr_/);
    const { thread: plainThread } = await settled(s, plain.stdout);
    assert.equal(plainThread.fast, false, "fast is off unless asked for");
  });
});

describe('limits', () => {
  test('global run limit queues threads; low memory holds runs until it recovers', async () => {
    const s = await startServer({ config: { maxRuns: 1, minAvailableMb: 1536 } });
    try {
      writeFileSync(s.config.memInfoFile, 'MemTotal: 16000000 kB\nMemAvailable:  8000000 kB\n');
      const first = await s.api('POST', '/api/threads', { bot: 'brief', text: 'SLEEP:300 SAY:first' });
      const second = await s.api('POST', '/api/threads', { bot: 'brief', text: 'SAY:second' });
      assert.equal(first.body.status, 'running');
      assert.equal(second.body.status, 'queued');
      await settled(s, first.body.id);
      await settled(s, second.body.id);

      writeFileSync(s.config.memInfoFile, 'MemAvailable:  1000000 kB\n');
      const held = await s.api('POST', '/api/threads', { bot: 'brief', text: 'SAY:later' });
      await new Promise((r) => setTimeout(r, 300));
      assert.equal((await s.api('GET', `/api/threads/${held.body.id}`)).body.thread.status, 'queued');
      writeFileSync(s.config.memInfoFile, 'MemAvailable:  8000000 kB\n');
      const { messages } = await settled(s, held.body.id);
      assert.equal(messages.at(-1).text, 'later');
    } finally {
      await s.close();
    }
  });

  test('runs time out and the thread fails', async () => {
    const s = await startServer({ config: { runTimeoutMs: 300 } });
    try {
      const created = await s.api('POST', '/api/threads', { bot: 'brief', text: 'SLEEP:10000' });
      const { thread, messages } = await settled(s, created.body.id);
      assert.equal(thread.status, 'failed');
      assert.match(messages.at(-1).text, /Timed out/);
    } finally {
      await s.close();
    }
  });

  test('a restart marks interrupted runs failed and requeues waiting messages', async () => {
    const s = await startServer();
    try {
      const { store, runner } = s.pingu;
      const t = store.createThread({ bot: 'brief', title: 't', model: 'm', effort: 'low', source: 'steve', sessionId: 'x' });
      store.updateThread(t.id, { status: 'running' });
      const q = store.createThread({ bot: 'brief', title: 'q', model: 'claude-haiku-5-5', effort: 'low', source: 'steve', sessionId: crypto.randomUUID() });
      store.addMessage({ threadId: q.id, role: 'user', text: 'SAY:back', meta: { source: 'steve' }, pending: true });
      runner.recover();
      assert.equal(store.getThread(t.id).status, 'failed');
      assert.match(store.getMessages(t.id).at(-1).text, /Interrupted/);
      const { messages } = await settled(s, q.id);
      assert.equal(messages.at(-1).text, 'back');
    } finally {
      await s.close();
    }
  });
});
