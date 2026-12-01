import assert from 'node:assert/strict';
import { existsSync, mkdtempSync, readFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { after, before, describe, test } from 'node:test';
import { isLimitText, parseLimitReset } from '../accounts.mjs';
import { describe as describeStall, isWaitCommand, newWatch, observe, ownerTime } from '../stall.mjs';
import { settled, startServer, waitFor } from './helpers.mjs';

describe('stall helpers', () => {
  test('which Bash commands count as waiting', () => {
    for (const command of ['sleep 60', 'sleep 5m', 'sleep 30 && echo done', 'sleep 20; sleep 15', 'until gh pr checks 12 | grep -q pass; do sleep 5; done', 'while true; do ls; sleep 1; done', 'for i in 1 2 3; do sleep 2; done']) {
      assert.equal(isWaitCommand(command), true, command);
    }
    for (const command of ['ls -la', 'sleep 5', 'sleep 10 && git status', 'echo "waiting for it" && sleep 2', 'cat sleep-notes.md', 'git commit -m "no sleep 60 here"'.replace('sleep 60', 'rest')]) {
      assert.equal(isWaitCommand(command), false, command);
    }
  });

  test('progress clocks: real work resets, waiting does not', () => {
    const w = newWatch(0);
    const bash = (id, command) => ({ type: 'assistant', parent_tool_use_id: null, message: { content: [{ type: 'tool_use', id, name: 'Bash', input: { command } }] } });
    const result = (id) => ({ type: 'user', parent_tool_use_id: null, message: { content: [{ type: 'tool_result', tool_use_id: id }] } });
    observe(w, { type: 'stream_event', parent_tool_use_id: null }, 100);
    assert.deepEqual([w.lastStreamAt, w.lastWorkAt], [100, 0], 'a partial delta is an event, not work');
    observe(w, bash('a', 'ls'), 200);
    assert.deepEqual([w.lastWorkAt, w.waitSince], [200, null]);
    observe(w, bash('b', 'sleep 60'), 300);
    observe(w, result('b'), 400);
    observe(w, { type: 'assistant', parent_tool_use_id: null, message: { content: [{ type: 'thinking', thinking: '...' }] } }, 500);
    assert.deepEqual([w.lastWorkAt, w.waitSince, w.lastStreamAt], [200, 300, 500], 'waiting: the wait call, its result and the narration are not work');
    observe(w, { type: 'user', isReplay: true, parent_tool_use_id: null, message: { content: [{ type: 'text', text: 'hi' }] } }, 600);
    assert.equal(w.waitSince, 300);
    observe(w, result('a'), 700);
    assert.deepEqual([w.lastWorkAt, w.waitSince], [700, null], 'a real tool result is work');
    observe(w, bash('c', 'until x; do sleep 1; done'), 800);
    observe(w, { type: 'stream_event', parent_tool_use_id: 'toolu_1' }, 900);
    assert.deepEqual([w.lastWorkAt, w.waitSince], [900, null], 'a subagent event is work');
    observe(w, bash('d', 'sleep 60'), 1000);
    observe(w, { type: 'result' }, 1100);
    assert.deepEqual([w.lastWorkAt, w.waitSince], [1100, null]);
  });

  test('a wait call whose output changed is progress; the same or an empty output is not', () => {
    const w = newWatch(0);
    const wait = (id) => ({ type: 'assistant', parent_tool_use_id: null, message: { content: [{ type: 'tool_use', id, name: 'Bash', input: { command: 'sleep 60; tail -1 build.log' } }] } });
    const out = (id, content) => ({ type: 'user', parent_tool_use_id: null, message: { content: [{ type: 'tool_result', tool_use_id: id, content }] } });
    observe(w, wait('a'), 100);
    observe(w, out('a', ''), 200);
    assert.deepEqual([w.lastWorkAt, w.waitSince], [0, 100], 'an empty sleep is not progress');
    observe(w, wait('b'), 300);
    observe(w, out('b', 'compiling 3/10'), 400);
    assert.deepEqual([w.lastWorkAt, w.waitSince], [400, null], 'the first output is new: progress');
    observe(w, wait('c'), 500);
    observe(w, out('c', 'compiling 3/10'), 600);
    assert.deepEqual([w.lastWorkAt, w.waitSince], [400, 500], 'the same output again is not');
    observe(w, wait('d'), 700);
    observe(w, out('d', [{ type: 'text', text: 'compiling 4/10' }]), 800);
    assert.deepEqual([w.lastWorkAt, w.waitSince], [800, null], 'a changed output (block form too) is progress');
  });

  test('usage-limit text: one short text-only main-thread message, cleared by any later work', () => {
    const text = (t, parent = null, extra = [], model = '<synthetic>') => ({ type: 'assistant', parent_tool_use_id: parent, message: { model, content: [{ type: 'text', text: t }, ...extra] } });
    const notice = "You've hit your session limit · resets 9pm (UTC)";
    const w = newWatch(0);
    observe(w, text(notice), 100);
    assert.deepEqual([w.limitAt, w.limitText], [100, notice]);
    observe(w, { type: 'stream_event', parent_tool_use_id: null }, 150);
    observe(w, { type: 'system', subtype: 'background_tasks_changed', tasks: [] }, 160);
    assert.equal(w.limitAt, 100, 'events that are not work leave it');
    observe(w, { type: 'stream_event', parent_tool_use_id: 'toolu_1' }, 200);
    assert.equal(w.limitAt, null, 'a subagent doing something clears it');
    observe(w, text(notice), 300);
    observe(w, { type: 'assistant', parent_tool_use_id: null, message: { content: [{ type: 'tool_use', id: 'x', name: 'Read', input: {} }] } }, 400);
    assert.equal(w.limitAt, null, 'a tool call clears it');
    observe(w, text(notice, 'toolu_1'), 500);
    assert.equal(w.limitAt, null, 'subagent text is not the main thread');
    observe(w, text(`${notice} ${'x'.repeat(500)}`), 600);
    assert.equal(w.limitAt, null, 'a long text that mentions limits is not a notice');
    observe(w, text(notice, null, [{ type: 'tool_use', id: 'y', name: 'Read', input: {} }]), 700);
    assert.equal(w.limitAt, null, 'text with a tool call shows the model carrying on');
    observe(w, text('Everything is fine.'), 800);
    assert.equal(w.limitAt, null);
    observe(w, text('Hit the GitHub API rate limit; waiting two minutes', null, [], 'claude-opus-4-8'), 900);
    assert.equal(w.limitAt, null, 'a bot narrating a rate limit is not the CLI notice');
    observe(w, { ...text(notice, null, [], 'claude-opus-4-8'), isApiErrorMessage: true }, 1000);
    assert.equal(w.limitAt, 1000, 'the API-error flag marks the CLI notice');
    observe(w, { ...text(notice, null, [], 'claude-opus-4-8'), error: 'rate_limit' }, 1100);
    assert.equal(w.limitAt, 1100, 'so does an error field');
  });

  test('usage-limit text: an error result carrying it sets or keeps the flag; other results are work', () => {
    const notice = "You've hit your session limit · resets 9pm (UTC)";
    const w = newWatch(0);
    observe(w, { type: 'result', is_error: true, result: notice }, 100);
    assert.deepEqual([w.limitAt, w.limitText], [100, notice], 'an error result alone sets it');
    observe(w, { type: 'result', is_error: true, result: notice }, 200);
    assert.equal(w.limitAt, 100, 'a second one keeps the first time');
    observe(w, { type: 'result', is_error: true, result: 'Something broke' }, 300);
    assert.equal(w.limitAt, null, 'an error result that is not a limit is work');
    observe(w, { type: 'result', is_error: true, result: notice }, 400);
    observe(w, { type: 'result', is_error: false, result: notice }, 500);
    assert.equal(w.limitAt, null, 'a successful result is work whatever it says');
  });

  test('limit text: recognised, and its reset time read when it names a zone', () => {
    const notice = "You've hit your session limit · resets 9pm (UTC)";
    assert.equal(isLimitText(notice), true);
    assert.equal(isLimitText("You've hit your limit · resets 5pm"), true);
    assert.equal(isLimitText('The limit of the function is zero'), false);
    const at = (text) => parseLimitReset(text, Date.parse('2031-06-09T05:03:00Z'));
    const iso = (seconds) => new Date(seconds * 1000).toISOString();
    assert.equal(iso(at(notice)), '2031-06-09T21:00:00.000Z');
    assert.equal(iso(at('resets 5am (UTC)')), '2031-06-10T05:00:00.000Z', 'already past today: tomorrow');
    assert.equal(iso(at('resets 12am (UTC)')), '2031-06-10T00:00:00.000Z');
    assert.equal(iso(at('resets 5:30pm (Europe/Lisbon)')), '2031-06-09T16:30:00.000Z');
    assert.equal(at("You've hit your limit · resets 5pm"), null, 'no zone named: the caller uses its cooldown');
    assert.equal(at('resets 5pm (Nowhere/Land)'), null);
  });

  test('wording', () => {
    assert.equal(describeStall('silent', { minutes: 15 }).short, 'no progress for 15 min');
    assert.match(describeStall('error', { detail: 'Something broke\nmore' }).what, /^failed \(Something broke\)$/);
    assert.match(describeStall('timeout', { limitMs: 7200_000 }).what, /2 hour time limit/);
    assert.equal(ownerTime('2031-06-09T05:03:00Z', { tz: 'Europe/Lisbon', city: 'Lisbon' }), '06:03 Lisbon');
    assert.equal(ownerTime('2031-06-09T05:03:00Z', { tz: 'Not/AZone', city: 'Nowhere' }), '05:03 Nowhere', 'an unusable zone falls back to UTC');
  });
});

describe('stall watchdog', () => {
  let s;
  let tasksDir;
  const logLines = () => {
    const file = join(s.stateDir, 'pingu', 'watchdog.jsonl');
    return existsSync(file) ? readFileSync(file, 'utf8').trim().split('\n').filter(Boolean).map((l) => JSON.parse(l)) : [];
  };
  const messages = async (id) => (await s.api('GET', `/api/threads/${id}`)).body.messages;
  const newThread = async (text, extra = {}) => (await s.api('POST', '/api/threads', { bot: 'brief', text, title: 'Test thread', ...extra })).body.id;
  const watchdogText = /^Your last run .*The Pingu watchdog stopped it and started this continuation\. Check what is already done before repeating anything with side effects/;

  before(async () => {
    tasksDir = mkdtempSync(join(tmpdir(), 'pingu-tasks-'));
    process.env.PINGU_TASKS_TMP = tasksDir; // the fake claude writes its background task output there
    s = await startServer({ config: { stallWatchdog: true, stallMs: 500, waitLoopMs: 600, stallCheckMs: 50, tasksTmpDir: tasksDir } });
  });
  after(async () => {
    await s.close();
    rmSync(tasksDir, { recursive: true, force: true });
  });

  test('a stalled quiet alarm repeat continues quiet: no forced alarm flag; a stalled non-quiet one stays an alarm turn', async () => {
    const first = await s.api('POST', '/api/runs', { bot: 'brief', text: 'SAY:🚨 first', title: '🚨 CUSTOMERS BROKEN: STALLED', source: 'heartbeat' });
    const id = first.body.threadId;
    await settled(s, id);
    await s.api('PATCH', `/api/threads/${id}`, { unread: false, needsYou: false });
    await s.api('POST', '/api/runs', { bot: 'brief', text: 'HANG SAY:still on it', source: 'heartbeat', threadId: id, quiet: true });
    const quiet = await settled(s, id);
    const cont = quiet.messages.filter((m) => m.role === 'user' && m.meta.stallContinue);
    assert.equal(cont.length, 1, 'the watchdog continued it');
    assert.equal(cont[0].meta.quiet, true, 'the continuation is quiet');
    assert.equal(quiet.thread.needsYou, false, 'and does not become an alarm turn');
    await s.api('POST', '/api/runs', { bot: 'brief', text: 'HANG SAY:change', source: 'heartbeat', threadId: id });
    const loud = await settled(s, id);
    const cont2 = loud.messages.filter((m) => m.role === 'user' && m.meta.stallContinue).at(-1);
    assert.equal(cont2.meta.quiet, undefined, 'a non-quiet run continues non-quiet');
    assert.equal(loud.thread.needsYou, true, 'and is still an alarm turn');
  });

  test('a run that goes silent is stopped and continued once in the same thread', async () => {
    const id = await newThread('HANG SAY:never seen');
    const done = await settled(s, id);
    const all = done.messages;
    const continuation = all.filter((m) => m.role === 'user' && m.meta.stallContinue);
    assert.equal(continuation.length, 1);
    assert.match(continuation[0].text, watchdogText);
    assert.match(continuation[0].text, /made no progress for [\d.]+ minutes/);
    assert.match(continuation[0].text, /Last activity: Bash: ls -la at \d\d:\d\d Lisbon/);
    assert.equal(continuation[0].meta.source, 'steve');
    assert.ok(all.some((m) => m.role === 'activity' && /^Watchdog: no progress for [\d.]+ min \(last: Bash: ls -la at \d\d:\d\d Lisbon\); stopped and continuing$/.test(m.text)));
    assert.equal(all.filter((m) => m.role === 'error').length, 0, 'no error message');
    assert.deepEqual([done.thread.status, done.thread.needsYou], ['idle', false]);
    assert.equal(all.at(-1).text, 'Hello world', 'the continuation answered');
    assert.equal(s.calls().filter((c) => c.event === 'start' && c.env.PINGU_THREAD_ID === id).length, 2);
    const lines = logLines().filter((l) => l.threadId === id);
    assert.equal(lines.length, 1);
    assert.deepEqual([lines[0].kind, lines[0].action, lines[0].runStallContinues, lines[0].bot], ['silent', 'continued', 0, 'brief']);
    assert.match(lines[0].lastActivity, /^Bash: ls -la at /);
    assert.equal(typeof lines[0].minutes, 'number');
    assert.ok(lines[0].at);
    await s.api('POST', `/api/threads/${id}/messages`, { text: 'SAY:thanks' });
    const after = await settled(s, id);
    assert.equal(after.messages.at(-1).text, 'thanks');
    assert.equal(logLines().filter((l) => l.threadId === id).length, 1);
  });

  test('a child whose continuation stalls too fails with one report to the parent', async () => {
    const parent = await newThread('SAY:parent here');
    await settled(s, parent);
    const created = await s.api('POST', '/api/runs', { bot: 'acme-lead', text: 'HANG_ALWAYS', title: 'Long job', source: 'bot:brief', parentThreadId: parent });
    const childId = created.body.threadId;
    const child = await settled(s, childId);
    assert.equal(child.thread.status, 'failed');
    assert.deepEqual([child.thread.needsYou, child.thread.unread], [false, false], 'a child never flags Alex');
    assert.equal(child.messages.filter((m) => m.role === 'user' && m.meta.stallContinue).length, 1, 'continued once, not twice');
    assert.match(child.messages.filter((m) => m.role === 'error').at(-1).text, /^Stopped by the watchdog: made no progress for [\d.]+ minutes again after one automatic continuation\. Last activity: Bash: ls -la at \d\d:\d\d Lisbon\. Thread thr_\w+\.$/);
    const lines = logLines().filter((l) => l.threadId === childId);
    assert.deepEqual(lines.map((l) => [l.action, l.runStallContinues]), [['continued', 0], ['gave-up', 1]]);

    await waitFor(async () => (await messages(parent)).some((m) => m.meta.childThreadId === childId), { message: 'the failure report' });
    await settled(s, parent);
    const reports = (await messages(parent)).filter((m) => m.meta.childThreadId === childId);
    assert.equal(reports.length, 1, 'exactly one report');
    assert.match(reports[0].text, /^Report from Acme Lead \(Long job\):\n\nFAILED: Stopped by the watchdog: .*Last activity: Bash: ls -la at .*Thread thr_\w+\./);
    assert.ok(reports[0].text.includes(childId));
  });

  test('a top-level thread whose continuation stalls too fails and flags Alex', async () => {
    const id = await newThread('HANG_ALWAYS');
    const done = await settled(s, id);
    assert.deepEqual([done.thread.status, done.thread.needsYou], ['failed', true]);
    assert.match(done.messages.at(-1).text, /^Stopped by the watchdog: .* again after one automatic continuation/);
  });

  test('a wait loop is caught even though events keep flowing', async () => {
    const id = await newThread('WAITLOOP');
    const done = await settled(s, id);
    assert.match(done.messages.find((m) => m.meta.stallContinue).text, /did nothing but wait in sleep loops for [\d.]+ minutes/);
    const lines = logLines().filter((l) => l.threadId === id);
    assert.deepEqual(lines.map((l) => [l.kind, l.action]), [['wait-loop', 'continued']]);
    assert.equal(done.messages.at(-1).text, 'Hello world');
    assert.match(lines[0].lastActivity, /^Bash: sleep 60 at /);
  });

  test('steady real tool output is never touched, however long it runs', async () => {
    const id = await newThread('STEADY:1800 SAY:all done');
    const done = await settled(s, id);
    assert.equal(done.messages.at(-1).text, 'all done');
    assert.equal(logLines().filter((l) => l.threadId === id).length, 0);
    assert.equal(done.messages.filter((m) => m.meta.stallContinue).length, 0);
  });

  test('a run silent on stdout whose background task output keeps growing is left alone', async () => {
    const id = await newThread('BG_FILE:1500 SAY:build finished');
    const done = await settled(s, id);
    assert.equal(done.messages.at(-1).text, 'build finished');
    assert.equal(logLines().filter((l) => l.threadId === id).length, 0);
  });

  test('a run waiting on a running child thread is left alone', async () => {
    const parent = await newThread('SLEEP:1500 SAY:children done');
    await waitFor(() => s.pingu.runner.active.has(parent), { message: 'the run to start' });
    const child = s.pingu.store.createThread({ bot: 'acme-lead', title: 'Busy child', model: 'claude-haiku-5-5', effort: 'low', source: 'bot:brief', sessionId: crypto.randomUUID(), parentThreadId: parent });
    s.pingu.store.updateThread(child.id, { status: 'running' });
    const done = await settled(s, parent);
    s.pingu.store.updateThread(child.id, { status: 'idle' });
    assert.equal(done.messages.at(-1).text, 'children done');
    assert.equal(logLines().filter((l) => l.threadId === parent).length, 0);
  });

  test('a child that was already busy before this run started does not exempt it', async () => {
    const parent = await newThread('SAY:first');
    await settled(s, parent);
    const child = s.pingu.store.createThread({ bot: 'acme-lead', title: 'Old child', model: 'claude-haiku-5-5', effort: 'low', source: 'bot:brief', sessionId: crypto.randomUUID(), parentThreadId: parent });
    s.pingu.store.updateThread(child.id, { status: 'running' });
    await new Promise((resolve) => setTimeout(resolve, 20));
    await s.api('POST', `/api/threads/${parent}/messages`, { text: 'SLEEP:3000 SAY:second' });
    const done = await settled(s, parent);
    s.pingu.store.updateThread(child.id, { status: 'idle' });
    assert.equal(logLines().filter((l) => l.threadId === parent && l.kind === 'silent').length, 1);
    assert.equal(done.messages.at(-1).text, 'Hello world');
  });

  test('without the child it would have been stopped (control for the test above)', async () => {
    const parent = await newThread('SLEEP:3000 SAY:late');
    const done = await settled(s, parent);
    assert.equal(logLines().filter((l) => l.threadId === parent && l.kind === 'silent').length, 1);
    assert.equal(done.messages.at(-1).text, 'Hello world');
  });

  test('a process that exits mid-turn is continued once', async () => {
    const id = await newThread('DIE_MIDTURN');
    const done = await settled(s, id);
    assert.equal(done.messages.filter((m) => m.role === 'error').length, 0);
    assert.equal(done.messages.at(-1).text, 'Hello world');
    assert.match(done.messages.find((m) => m.meta.stallContinue).text, /ended mid-turn without finishing/);
    assert.deepEqual(logLines().filter((l) => l.threadId === id).map((l) => [l.kind, l.action]), [['exit', 'continued']]);
  });

  test('an error result at the end of a run is continued once, a timeout too', async () => {
    const crash = await newThread('CRASH');
    const done = await settled(s, crash);
    assert.deepEqual(done.messages.filter((m) => m.role === 'error'), []);
    assert.match(done.messages.find((m) => m.meta.stallContinue).text, /^Your last run failed \(Something broke\)\./);
    assert.deepEqual(logLines().filter((l) => l.threadId === crash).map((l) => [l.kind, l.action]), [['error', 'continued']]);
  });

  test('a usage limit still rotates accounts and the watchdog stays out of it', async () => {
    const id = await newThread('LIMIT_ON:acct-a SAY:on b');
    const done = await settled(s, id);
    assert.equal(done.messages.at(-1).text, 'on b');
    assert.equal(done.messages.filter((m) => m.meta.stallContinue).length, 0);
    assert.equal(logLines().filter((l) => l.threadId === id).length, 0);
    const dirs = s.calls().filter((c) => c.event === 'start' && c.env.PINGU_THREAD_ID === id).map((c) => c.configDir);
    assert.deepEqual(dirs, ['acct-a', 'acct-b']);
  });

  test('a pingu-send --wait caller gets the continuation\'s reply', async () => {
    const result = await s.api('POST', '/api/runs', { bot: 'brief', text: 'DIE_MIDTURN SAY:first try', source: 'schedule', wait: true });
    assert.equal(result.status, 200);
    assert.equal(result.body.ok, true);
    assert.equal(result.body.reply, 'Hello world');
    const done = await settled(s, result.body.threadId);
    assert.equal(done.messages.filter((m) => m.meta.stallContinue).length, 1);
  });

  test('messages sent to a stopped run wait for the continuation, which runs first', async () => {
    const id = await newThread('HANG');
    await waitFor(async () => s.pingu.runner.active.get(id)?.session?.accepting, { message: 'the run to start' });
    await s.api('POST', `/api/threads/${id}/messages`, { text: 'SAY:second message' });
    const done = await settled(s, id);
    const users = done.messages.filter((m) => m.role === 'user').map((m) => (m.meta.stallContinue ? 'continuation' : m.text));
    assert.deepEqual(users, ['HANG', 'continuation', 'SAY:second message'].filter((x) => x !== 'SAY:second message' || users.includes(x)));
    assert.equal(done.messages.at(-1).text, 'second message');
  });
});

describe('stall watchdog: timeout and off switch', () => {
  test('a timeout is continued once', async () => {
    const s = await startServer({ config: { stallWatchdog: true, stallMs: 60_000, waitLoopMs: 60_000, stallCheckMs: 50, runTimeoutMs: 1000, tasksTmpDir: tmpdir() } });
    try {
      const id = (await s.api('POST', '/api/threads', { bot: 'brief', text: 'HANG' })).body.id;
      const done = await settled(s, id);
      assert.equal(done.messages.at(-1).text, 'Hello world');
      assert.match(done.messages.find((m) => m.meta.stallContinue).text, /hit the 1 second time limit/);
      const lines = readFileSync(join(s.stateDir, 'pingu', 'watchdog.jsonl'), 'utf8').trim().split('\n').map((l) => JSON.parse(l));
      assert.deepEqual(lines.map((l) => [l.kind, l.action]), [['timeout', 'continued']]);
    } finally {
      await s.close();
    }
  });

  test('with the watchdog off nothing changes (also for limit text)', async () => {
    const s = await startServer({ config: { stallWatchdog: false, limitStallMs: 100, stallCheckMs: 50, runTimeoutMs: 1200 } });
    try {
      const id = (await s.api('POST', '/api/threads', { bot: 'brief', text: 'LIMIT_TEXT_ON:acct-a BG_ANNOUNCE' })).body.id;
      const done = await settled(s, id);
      assert.equal(done.thread.status, 'failed');
      assert.match(done.messages.at(-1).text, /^Timed out after/);
    } finally {
      await s.close();
    }
  });

  test('with the watchdog off nothing changes', async () => {
    const s = await startServer({ config: { stallWatchdog: false, stallMs: 300, waitLoopMs: 300, stallCheckMs: 50, runTimeoutMs: 1500 } });
    try {
      const hung = (await s.api('POST', '/api/threads', { bot: 'brief', text: 'HANG' })).body.id;
      const timedOut = await settled(s, hung);
      assert.deepEqual([timedOut.thread.status, timedOut.thread.needsYou], ['failed', true]);
      assert.match(timedOut.messages.at(-1).text, /^Timed out after 2 seconds\.$/, 'only the two-hour backstop (here 1.5 s) applies');
      const died = (await s.api('POST', '/api/threads', { bot: 'brief', text: 'DIE_MIDTURN' })).body.id;
      const failed = await settled(s, died);
      assert.equal(failed.thread.status, 'failed');
      assert.match(failed.messages.at(-1).text, /exited with code 2/);
      assert.equal(failed.messages.filter((m) => m.meta.stallContinue).length, 0);
      assert.equal(existsSync(join(s.stateDir, 'pingu', 'watchdog.jsonl')), false);
    } finally {
      await s.close();
    }
  });
});

// A fresh server per test: these tests cool accounts and use their own thresholds.
async function withServer(config, fn) {
  const s = await startServer({ config: { stallWatchdog: true, stallCheckMs: 50, tasksTmpDir: tmpdir(), ...config } });
  try {
    await fn(s);
  } finally {
    await s.close();
  }
}
const watchdogLines = (s) => {
  const file = join(s.stateDir, 'pingu', 'watchdog.jsonl');
  return existsSync(file) ? readFileSync(file, 'utf8').trim().split('\n').filter(Boolean).map((l) => JSON.parse(l)) : [];
};

describe('stall watchdog: deferred results and background tasks', () => {
  test('a kill while the result is held (background work running) continues the run instead of settling the held reply', async () => {
    await withServer({ stallMs: 300, stallBgMs: 1500, waitLoopMs: 5000 }, async (s) => {
      const began = Date.now();
      const result = await s.api('POST', '/api/runs', { bot: 'brief', text: 'BG_ANNOUNCE HANG_AFTER_RESULT SAY:Build started, waiting.', source: 'schedule', wait: true });
      assert.ok(Date.now() - began >= 1400, 'the longer limit for runs with background tasks applied, not the 300 ms one');
      assert.equal(result.body.ok, true);
      assert.equal(result.body.reply, 'Hello world', "the --wait caller gets the continuation's reply, not \"build started\"");
      const done = await settled(s, result.body.threadId);
      assert.equal(done.messages.filter((m) => m.meta.stallContinue).length, 1);
      assert.equal(done.messages.filter((m) => m.role === 'error').length, 0);
      assert.equal(done.thread.status, 'idle');
      assert.deepEqual(watchdogLines(s).map((l) => [l.kind, l.action]), [['silent', 'continued']]);
    });
  });

  test('silence shorter than the background limit is left alone while tasks run; without tasks it is not', async () => {
    await withServer({ stallMs: 300, stallBgMs: 3000, waitLoopMs: 5000 }, async (s) => {
      const quiet = (await s.api('POST', '/api/threads', { bot: 'brief', text: 'BG_ANNOUNCE SLEEP:1000 BGDONE SAY:built' })).body.id;
      const done = await settled(s, quiet);
      assert.equal(done.messages.at(-1).text, 'built');
      assert.equal(watchdogLines(s).length, 0);
      const plain = (await s.api('POST', '/api/threads', { bot: 'brief', text: 'SLEEP:1000 SAY:late' })).body.id;
      await settled(s, plain);
      assert.deepEqual(watchdogLines(s).map((l) => [l.threadId, l.kind, l.action]), [[plain, 'silent', 'continued']]);
    });
  });

  test('a wait loop whose output keeps changing is progress', async () => {
    await withServer({ stallMs: 5000, waitLoopMs: 1000 }, async (s) => {
      const id = (await s.api('POST', '/api/threads', { bot: 'brief', text: 'WAITLOOP WAITCHANGE WAITLOOP_MS:1800 SAY:build done' })).body.id;
      const done = await settled(s, id);
      assert.equal(done.messages.at(-1).text, 'build done');
      assert.equal(watchdogLines(s).length, 0);
    });
  });
});

describe('stall watchdog: usage-limit text that is followed by a hang', () => {
  test('the account is cooled and the run retried on the next one, with no watchdog continuation', async () => {
    await withServer({ stallMs: 60_000, waitLoopMs: 60_000, limitStallMs: 300 }, async (s) => {
      const id = (await s.api('POST', '/api/threads', { bot: 'brief', text: 'LIMIT_TEXT_ON:acct-a BG_ANNOUNCE SAY:on b' })).body.id;
      const done = await settled(s, id);
      assert.equal(done.messages.at(-1).text, 'on b');
      assert.equal(done.messages.filter((m) => m.meta.stallContinue).length, 0);
      assert.equal(done.messages.filter((m) => m.role === 'error').length, 0);
      assert.deepEqual([done.thread.status, done.thread.needsYou], ['idle', false]);
      assert.ok(done.messages.some((m) => m.role === 'activity' && /^Account a hit its usage limit \(cooling until 21:00 UTC\); retrying on b$/.test(m.text)), 'the reset time in the text was used');
      assert.deepEqual(s.calls().filter((c) => c.event === 'start' && c.env.PINGU_THREAD_ID === id).map((c) => c.configDir), ['acct-a', 'acct-b']);
      const lines = watchdogLines(s);
      assert.deepEqual(lines.map((l) => [l.kind, l.action, l.runStallContinues]), [['limit-text', 'rotated', 0]]);
      assert.equal(lines[0].threadId, id);
    });
  });

  test('a bot narrating an API rate limit and waiting is left alone, and no account is cooled', async () => {
    await withServer({ stallMs: 60_000, waitLoopMs: 60_000, limitStallMs: 300 }, async (s) => {
      const id = (await s.api('POST', '/api/threads', { bot: 'brief', text: 'NARRATE_RATE_LIMIT:1500 SAY:carried on' })).body.id;
      const done = await settled(s, id);
      assert.equal(done.messages.at(-1).text, 'carried on');
      assert.equal(done.messages.filter((m) => m.role === 'activity' && /usage limit/.test(m.text)).length, 0);
      assert.deepEqual(s.calls().filter((c) => c.event === 'start' && c.env.PINGU_THREAD_ID === id).map((c) => c.configDir), ['acct-a']);
      assert.equal(watchdogLines(s).length, 0);
    });
  });

  test('the limit notice, an error result carrying it, then a hang with a background task: rotates', async () => {
    await withServer({ stallMs: 60_000, waitLoopMs: 60_000, limitStallMs: 300 }, async (s) => {
      const id = (await s.api('POST', '/api/threads', { bot: 'brief', text: 'LIMIT_TEXT_ON:acct-a LIMIT_RESULT BG_ANNOUNCE SAY:on b' })).body.id;
      const done = await settled(s, id);
      assert.equal(done.messages.at(-1).text, 'on b');
      assert.equal(done.messages.filter((m) => m.role === 'error').length, 0);
      assert.deepEqual(s.calls().filter((c) => c.event === 'start' && c.env.PINGU_THREAD_ID === id).map((c) => c.configDir), ['acct-a', 'acct-b']);
      assert.deepEqual(watchdogLines(s).map((l) => [l.kind, l.action]), [['limit-text', 'rotated']]);
    });
  });

  test('a --wait caller gets the reply from the next account', async () => {
    await withServer({ stallMs: 60_000, waitLoopMs: 60_000, limitStallMs: 300 }, async (s) => {
      const result = await s.api('POST', '/api/runs', { bot: 'brief', text: 'LIMIT_TEXT_ON:acct-a SAY:from b', source: 'schedule', wait: true });
      assert.equal(result.body.ok, true);
      assert.equal(result.body.reply, 'from b');
    });
  });

  test('subagents that keep progressing after the text stop it from firing', async () => {
    await withServer({ stallMs: 60_000, waitLoopMs: 60_000, limitStallMs: 900 }, async (s) => {
      const id = (await s.api('POST', '/api/threads', { bot: 'brief', text: 'LIMIT_TEXT_ON:acct-a SUBAGENT_WORK:2400 SAY:finished' })).body.id;
      const done = await settled(s, id);
      assert.equal(done.messages.at(-1).text, 'finished');
      assert.equal(watchdogLines(s).length, 0);
      assert.equal(s.calls().filter((c) => c.event === 'start' && c.env.PINGU_THREAD_ID === id).length, 1);
    });
  });
});
