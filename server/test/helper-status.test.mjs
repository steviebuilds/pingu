import assert from 'node:assert/strict';
import { writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { describe, test } from 'node:test';
import { HelperTracker } from '../helper-status.mjs';
import { collectEvents, settled, startServer, waitFor } from './helpers.mjs';

async function withServer(fn) {
  const s = await startServer({ config: { stallWatchdog: true, stallCheckMs: 50 } });
  try {
    await fn(s);
  } finally {
    await s.close();
  }
}

const helpersOf = async (s, id) => (await s.api('GET', `/api/threads/${id}`)).body.thread.helpers;
const states = (helpers) => helpers?.items.map((i) => `${i.description} ${i.state}`);
const until = (s, id, check, message) => waitFor(async () => {
  const helpers = await helpersOf(s, id);
  return helpers && check(helpers) ? helpers : null;
}, { message });
const open = (s, name) => {
  const file = join(s.root, `gate-${name}`);
  return { file, release: () => writeFileSync(file, '') };
};
const replies = (s, id) => s.pingu.store.getMessages(id).filter((m) => m.role === 'assistant').map((m) => m.text);

describe('Thread.helpers', () => {
  test('one foreground and two background agents: running, then done, waiting while held, null once the run ends', async () => {
    await withServer(async (s) => {
      const critic = open(s, 'critic');
      const builder = open(s, 'builder');
      const tester = open(s, 'tester');
      const events = await collectEvents(s.url);
      const id = (await s.api('POST', '/api/threads', { bot: 'brief', text: `HELPERS:fg~Critic~${critic.file},bg~Builder~${builder.file},bg~Tester~${tester.file} BG_REPLY:all_done SAY:started helpers` })).body.id;

      const first = await until(s, id, (h) => h.items.length === 1, 'the foreground agent');
      assert.deepEqual(states(first), ['Critic running']);
      assert.equal(first.waiting, false);
      assert.equal(first.items[0].kind, 'agent');
      assert.equal(first.items[0].background, false);
      assert.equal(first.items[0].id, 'toolu_h0');
      assert.equal(first.items[0].endedAt, null);
      assert.match(first.items[0].startedAt, /^\d{4}-\d\d-\d\dT/);
      assert.equal((await s.api('GET', '/api/threads')).body.find((t) => t.id === id).helpers.items.length, 1, 'the list carries it too');

      critic.release();
      const held = await until(s, id, (h) => h.waiting, 'the run holding for the background agents');
      assert.deepEqual(states(held), ['Critic done', 'Builder running', 'Tester running']);
      assert.deepEqual(held.items.map((i) => [i.kind, i.background]), [['agent', false], ['agent', true], ['agent', true]]);
      assert.notEqual(held.items[0].endedAt, null);
      assert.equal(held.items[1].endedAt, null);
      assert.equal(s.pingu.store.getThread(id).status, 'running');

      builder.release();
      const half = await until(s, id, (h) => h.items[1].state === 'done', 'Builder done');
      assert.deepEqual(states(half), ['Critic done', 'Builder done', 'Tester running']);
      assert.equal(half.waiting, true, 'still held for Tester');

      tester.release();
      await settled(s, id);
      assert.equal(await helpersOf(s, id), null, 'cleared when the run ends');
      assert.equal((await s.api('GET', '/api/threads')).body.find((t) => t.id === id).helpers, null);
      assert.deepEqual(replies(s, id), ['started helpers', 'all done']);

      await events.stop();
      const seen = events.events.filter((e) => e.type === 'thread.updated' && e.data.id === id).map((e) => e.data.helpers);
      assert.equal(seen.at(-1), null, 'the last thread.updated has helpers null');
      const withItems = seen.filter(Boolean);
      assert.ok(withItems.length >= 2 && withItems.length <= 8, `bounded updates (${withItems.length})`);
      assert.ok(withItems.every((h) => h.items.length <= 3), 'subagent traffic never adds items');
      assert.deepEqual(states(withItems.at(-1)), ['Critic done', 'Builder done', 'Tester done']);
    });
  });

  test('a failed foreground agent is failed, not done', async () => {
    await withServer(async (s) => {
      const gate = open(s, 'g');
      const id = (await s.api('POST', '/api/threads', { bot: 'brief', text: `HELPER_FAIL HELPERS:fg~Critic~${gate.file} SAY:ok` })).body.id;
      await until(s, id, (h) => h.items.length === 1, 'the agent');
      gate.release();
      const failed = await until(s, id, (h) => h.items[0].state !== 'running', 'the agent to end');
      assert.deepEqual(states(failed), ['Critic failed']);
      await settled(s, id);
      assert.equal(await helpersOf(s, id), null);
    });
  });

  test('a thread whose run starts no helpers has helpers null throughout', async () => {
    await withServer(async (s) => {
      const id = (await s.api('POST', '/api/threads', { bot: 'brief', text: 'SAY:plain' })).body.id;
      assert.equal(await helpersOf(s, id), null);
      await settled(s, id);
      assert.equal(await helpersOf(s, id), null);
    });
  });

  test('a stopped run clears its helpers', async () => {
    await withServer(async (s) => {
      const gate = open(s, 'never');
      const id = (await s.api('POST', '/api/threads', { bot: 'brief', text: `HELPERS:fg~Critic~${gate.file} SAY:ok` })).body.id;
      await until(s, id, (h) => h.items.length === 1, 'the agent');
      await s.api('POST', `/api/threads/${id}/stop`);
      await settled(s, id);
      assert.equal(await helpersOf(s, id), null);
    });
  });
});

describe('the tracker on the CLI\'s event shapes', () => {
  const agent = (id, input) => ({ type: 'assistant', message: { content: [{ type: 'tool_use', id, name: 'Agent', input }] }, parent_tool_use_id: null });
  const clock = () => {
    let n = 0;
    return () => `2026-12-06T10:00:0${n++}.000Z`;
  };

  test('older CLIs call the tool Task; a background shell is a shell item; task lists and notifications end them', () => {
    const t = new HelperTracker({ now: clock() });
    t.handle({ type: 'assistant', message: { content: [{ type: 'tool_use', id: 'a', name: 'Task', input: { description: 'old style' } }] }, parent_tool_use_id: null });
    t.handle({ type: 'assistant', message: { content: [{ type: 'tool_use', id: 'b', name: 'Bash', input: { command: 'sleep 5; echo hi', run_in_background: true } }] }, parent_tool_use_id: null });
    t.handle({ type: 'assistant', message: { content: [{ type: 'tool_use', id: 'c', name: 'Bash', input: { command: 'ls' } }] }, parent_tool_use_id: null });
    assert.deepEqual(t.snapshot().items.map((i) => [i.id, i.kind, i.background, i.description]), [['a', 'agent', false, 'old style'], ['b', 'shell', true, 'sleep 5; echo hi']]);
    t.handle({ type: 'system', subtype: 'background_tasks_changed', tasks: [{ task_id: 'x1', task_type: 'local_bash', description: 'sleep 5; echo hi' }] });
    t.handle({ type: 'system', subtype: 'task_started', task_id: 'x1', tool_use_id: 'b', is_backgrounded: true, task_type: 'local_bash', description: 'sleep 5; echo hi' });
    t.handle({ type: 'system', subtype: 'background_tasks_changed', tasks: [] });
    assert.deepEqual(t.snapshot().items.map((i) => i.state), ['running', 'done']);
    t.handle({ type: 'system', subtype: 'task_notification', task_id: 'zz', status: 'completed' });
    assert.equal(t.snapshot().items.length, 2);
  });

  test('a task only the list knows adds nothing; a launch error fails a background agent; subagent events are ignored', () => {
    const t = new HelperTracker({ now: clock() });
    t.handle({ type: 'system', subtype: 'background_tasks_changed', tasks: [{ task_id: 'q', task_type: 'local_agent', description: 'from list' }] });
    t.handle(agent('r', { description: 'bad launch', run_in_background: true }));
    t.handle({ type: 'user', message: { content: [{ type: 'tool_result', tool_use_id: 'r', is_error: true, content: 'nope' }] }, parent_tool_use_id: null });
    t.handle({ ...agent('s', { description: 'inner' }), parent_tool_use_id: 'r' });
    assert.deepEqual(t.snapshot(true), {
      waiting: true,
      items: [
        { id: 'r', description: 'bad launch', kind: 'agent', background: true, state: 'failed', startedAt: '2026-12-06T10:00:00.000Z', endedAt: '2026-12-06T10:00:01.000Z' },
      ],
    });
  });

  test('no helpers, no snapshot', () => {
    assert.equal(new HelperTracker().snapshot(true), null);
  });

  const bgAgent = (id, description) => ({ type: 'assistant', parent_tool_use_id: null, message: { content: [{ type: 'tool_use', id, name: 'Agent', input: { description, prompt: 'x', run_in_background: true } }] } });
  const list = (...tasks) => ({ type: 'system', subtype: 'background_tasks_changed', tasks });
  const started = (task_id, tool_use_id, description, extra = {}) => ({ type: 'system', subtype: 'task_started', task_id, tool_use_id, task_type: 'local_agent', is_backgrounded: true, description, ...extra });
  const states = (t) => t.snapshot()?.items.map((i) => `${i.id}:${i.state}`) ?? [];

  test('a subagent\'s own background shell, listed with parent_task_id, adds no item', () => {
    const t = new HelperTracker();
    t.handle(bgAgent('toolu_A', 'builder'));
    t.handle(list({ task_id: 'tA', task_type: 'local_agent', description: 'builder' }));
    t.handle(started('tA', 'toolu_A', 'builder'));
    t.handle(list({ task_id: 'tA', task_type: 'local_agent', description: 'builder' }, { task_id: 'bsub', task_type: 'local_bash', description: 'npm run dev', parent_task_id: 'tA' }));
    assert.deepEqual(states(t), ['toolu_A:running']);
  });

  test('an ambient task adds no item', () => {
    const t = new HelperTracker();
    t.handle(list({ task_id: 'w1', task_type: 'local_bash', description: 'watcher', ambient: true }));
    assert.equal(t.snapshot(), null);
  });

  test('a main-thread foreground Bash that the CLI registers as a task is not a helper', () => {
    const t = new HelperTracker();
    t.handle({ type: 'assistant', parent_tool_use_id: null, message: { content: [{ type: 'tool_use', id: 'toolu_B', name: 'Bash', input: { command: 'bin/heavy -- npm test', description: 'Run tests' } }] } });
    t.handle(started('b1', 'toolu_B', 'Run tests', { task_type: 'local_bash', is_backgrounded: false }));
    assert.equal(t.snapshot(), null);
  });

  test('two background agents with the same description, listed out of launch order, end independently', () => {
    const t = new HelperTracker();
    t.handle({ type: 'assistant', parent_tool_use_id: null, message: { content: [bgAgent('toolu_A', 'critic').message.content[0], bgAgent('toolu_B', 'critic').message.content[0]] } });
    t.handle(list({ task_id: 'tB', task_type: 'local_agent', description: 'critic' }));
    t.handle(started('tB', 'toolu_B', 'critic'));
    t.handle(list({ task_id: 'tB', task_type: 'local_agent', description: 'critic' }, { task_id: 'tA', task_type: 'local_agent', description: 'critic' }));
    t.handle(started('tA', 'toolu_A', 'critic'));
    t.handle({ type: 'system', subtype: 'task_updated', task_id: 'tA', patch: { status: 'completed' } });
    assert.deepEqual(states(t), ['toolu_A:done', 'toolu_B:running']);
  });

  test('handle() never throws on a malformed task list', () => {
    const t = new HelperTracker();
    assert.doesNotThrow(() => t.handle(list(null)));
  });

  test('a foreground agent moved to the background keeps running until its task ends', () => {
    const t = new HelperTracker();
    t.handle({ type: 'assistant', parent_tool_use_id: null, message: { content: [{ type: 'tool_use', id: 'toolu_F', name: 'Agent', input: { description: 'slow', prompt: 'x' } }] } });
    t.handle(started('tF', 'toolu_F', 'slow', { is_backgrounded: false }));
    t.handle({ type: 'system', subtype: 'task_updated', task_id: 'tF', patch: { is_backgrounded: true } });
    assert.equal(t.snapshot().items[0].background, true);
    t.handle({ type: 'user', message: { content: [{ type: 'tool_result', tool_use_id: 'toolu_F', content: 'moved' }] }, parent_tool_use_id: null });
    assert.deepEqual(states(t), ['toolu_F:running']);
  });

  test('abandon() fails the running items of a replaced process', () => {
    const t = new HelperTracker();
    t.handle(bgAgent('toolu_A', 'one'));
    t.abandon();
    assert.deepEqual(states(t), ['toolu_A:failed']);
  });
});
