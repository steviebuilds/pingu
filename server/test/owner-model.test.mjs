import assert from 'node:assert/strict';
import { test } from 'node:test';
import { settled, startServer } from './helpers.mjs';

const SONNET = 'claude-sonnet-5-5';
const OPUS = 'claude-opus-5-5';

test('a Alex message moves a Sonnet thread to its bot default; a model Alex picked stays, and bots never move it', async () => {
  const s = await startServer();
  try {
    const lastRun = (threadId) => {
      const call = s.calls().filter((c) => c.event === 'start' && c.env.PINGU_THREAD_ID === threadId).at(-1);
      return { model: call.args[call.args.indexOf('--model') + 1], effort: call.args[call.args.indexOf('--effort') + 1] };
    };
    const send = async (path, body) => {
      const res = await s.api('POST', path, body);
      assert.equal(res.status < 300, true, JSON.stringify(res.body));
      return res.body;
    };
    const botRun = async (threadId, text, extra = {}) => {
      await send('/api/runs', { bot: 'acme-lead', source: 'schedule', threadId, text, ...extra });
      return settled(s, threadId);
    };

    const { threadId } = await send('/api/runs', { bot: 'acme-lead', source: 'schedule', text: 'SAY:routine', model: SONNET, effort: 'medium' });
    let { thread } = await settled(s, threadId);
    assert.equal(thread.model, SONNET);
    assert.equal(Object.hasOwn(thread, 'modelPinned'), false);

    await send(`/api/threads/${threadId}/messages`, { text: 'SAY:owner one' });
    let state = await settled(s, threadId);
    assert.deepEqual(lastRun(threadId), { model: OPUS, effort: 'high' });
    assert.equal(state.messages.at(-1).meta.model, OPUS);
    assert.equal(state.thread.model, OPUS);
    assert.equal(state.thread.effort, 'high');

    await botRun(threadId, 'SAY:bot follow-up');
    assert.deepEqual(lastRun(threadId), { model: OPUS, effort: 'high' });

    state = await botRun(threadId, 'SAY:bot picks sonnet', { model: SONNET, effort: 'medium' });
    assert.deepEqual(lastRun(threadId), { model: SONNET, effort: 'medium' });
    assert.equal(state.thread.model, SONNET);

    await send(`/api/threads/${threadId}/messages`, { text: 'SAY:owner moves it to opus' });
    state = await settled(s, threadId);
    assert.equal(state.thread.model, OPUS);
    const patched = await s.api('PATCH', `/api/threads/${threadId}`, { model: SONNET });
    assert.equal(patched.body.model, SONNET);
    assert.equal(Object.hasOwn(patched.body, 'modelPinned'), false);
    await send(`/api/threads/${threadId}/messages`, { text: 'SAY:owner two' });
    state = await settled(s, threadId);
    assert.equal(lastRun(threadId).model, SONNET);
    assert.equal(state.thread.model, SONNET);

    await botRun(threadId, 'SAY:bot unpins', { model: SONNET });
    await send(`/api/threads/${threadId}/messages`, { text: 'SAY:owner three' });
    state = await settled(s, threadId);
    assert.equal(lastRun(threadId).model, OPUS);

    await send('/api/runs', { bot: 'acme-lead', source: 'steve', threadId, text: 'SAY:owner via runs', model: SONNET });
    state = await settled(s, threadId);
    assert.equal(lastRun(threadId).model, SONNET, 'an explicit model on a Alex run is his choice');

    const created = await send('/api/threads', { bot: 'acme-lead', text: 'SAY:new', model: SONNET });
    state = await settled(s, created.id);
    assert.equal(state.thread.model, SONNET);
    await send(`/api/threads/${created.id}/messages`, { text: 'SAY:owner again' });
    state = await settled(s, created.id);
    assert.equal(lastRun(created.id).model, SONNET, 'a model chosen when Alex created the thread is his choice');
  } finally {
    await s.close();
  }
});

test("a PATCH repeating the thread's current model does not pin it", async () => {
  const s = await startServer();
  try {
    const lastRun = (threadId) => {
      const call = s.calls().filter((c) => c.event === 'start' && c.env.PINGU_THREAD_ID === threadId).at(-1);
      return { model: call.args[call.args.indexOf('--model') + 1], effort: call.args[call.args.indexOf('--effort') + 1] };
    };
    const send = async (path, body) => {
      const res = await s.api('POST', path, body);
      assert.equal(res.status < 300, true, JSON.stringify(res.body));
      return res.body;
    };
    const { threadId } = await send('/api/runs', { bot: 'acme-lead', source: 'schedule', text: 'SAY:routine', model: SONNET, effort: 'medium' });
    await settled(s, threadId);

    const patched = await s.api('PATCH', `/api/threads/${threadId}`, { model: SONNET });
    assert.equal(patched.status, 200);
    assert.equal(patched.body.model, SONNET);

    await send(`/api/threads/${threadId}/messages`, { text: 'SAY:owner one' });
    const state = await settled(s, threadId);
    assert.deepEqual(lastRun(threadId), { model: OPUS, effort: 'high' });
    assert.equal(state.thread.model, OPUS);
  } finally {
    await s.close();
  }
});
