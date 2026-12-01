// Drain mode: while paused only the Chief of Staff starts runs, so a deploy can wait for in-flight runs to finish.
import assert from 'node:assert/strict';
import { test } from 'node:test';
import { settled, startServer } from './helpers.mjs';

const status = async (s, id) => (await s.api('GET', `/api/threads/${id}`)).body.thread.status;
const create = async (s, bot, text) => (await s.api('POST', '/api/threads', { bot, text, title: `${bot} run` })).body.id;

test('while paused only the Chief of Staff starts; resume starts the rest; health shows the pause', async () => {
  const s = await startServer();
  try {
    assert.equal((await s.api('GET', '/api/health')).body.paused, null);
    const paused = await s.api('POST', '/api/pause', { minutes: 10, reason: 'deploy abc1234' });
    assert.equal(paused.status, 200);
    assert.equal(paused.body.reason, 'deploy abc1234');
    assert.ok(Date.parse(paused.body.pausedUntil) > Date.now() + 9 * 60_000);
    const health = (await s.api('GET', '/api/health')).body;
    assert.deepEqual(health.paused, { until: paused.body.pausedUntil, reason: 'deploy abc1234' });

    const lead = await create(s, 'acme-lead', 'SAY:lead');
    const cos = await create(s, 'chief-of-staff', 'SAY:from Alex');
    assert.equal((await settled(s, cos)).thread.status, 'idle', 'the Chief of Staff still runs');
    assert.equal(await status(s, lead), 'queued', 'other bots wait');

    const resumed = await s.api('POST', '/api/resume');
    assert.deepEqual(resumed.body, { pausedUntil: null });
    assert.equal((await s.api('GET', '/api/health')).body.paused, null);
    assert.equal((await settled(s, lead)).thread.status, 'idle', 'resume starts the queued run');
  } finally {
    await s.close();
  }
});

test('while paused a run that another run waits for (--wait) still starts', async () => {
  const s = await startServer();
  try {
    await s.api('POST', '/api/pause', { minutes: 10 });
    const waited = await s.api('POST', '/api/runs', { bot: 'acme-lead', text: 'SAY:answer', source: 'bot:chief-of-staff', wait: true });
    assert.equal(waited.status, 200);
    assert.equal(waited.body.reply, 'answer');
    const plain = await create(s, 'acme-lead', 'SAY:not waited for');
    assert.equal(await status(s, plain), 'queued', 'runs nobody waits for still wait');
  } finally {
    await s.close();
  }
});

test('a pause expires by itself and starts what waited', async () => {
  const s = await startServer();
  try {
    // A long pause first, so the thread is surely queued however busy the machine is; then a short
    // pause replaces it and expires by itself.
    assert.equal((await s.api('POST', '/api/pause', { minutes: 10 })).status, 200);
    const id = await create(s, 'brief', 'SAY:waited');
    assert.equal(await status(s, id), 'queued');
    assert.equal((await s.api('POST', '/api/pause', { minutes: 0.001 })).status, 200);
    assert.equal((await settled(s, id)).thread.status, 'idle');
    assert.equal((await s.api('GET', '/api/health')).body.paused, null);
  } finally {
    await s.close();
  }
});

test('pause and resume are local only, and pause checks its input', async () => {
  const s = await startServer();
  try {
    const remote = { 'Tailscale-User-Login': 'alex@example.com' };
    assert.equal((await s.api('POST', '/api/pause', { minutes: 5 }, remote)).status, 403);
    assert.equal((await s.api('POST', '/api/resume', {}, remote)).status, 403);
    assert.equal((await s.api('GET', '/api/health')).body.paused, null);
    assert.equal((await s.api('POST', '/api/pause', { minutes: 500 })).status, 400);
    assert.equal((await s.api('POST', '/api/pause', { minutes: 'soon' })).status, 400);
    const defaults = await s.api('POST', '/api/pause', {});
    assert.ok(Date.parse(defaults.body.pausedUntil) > Date.now() + 59 * 60_000, 'defaults to 60 minutes');
  } finally {
    await s.close();
  }
});
