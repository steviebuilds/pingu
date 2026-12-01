import assert from 'node:assert/strict';
import { test } from 'node:test';
import { collectEvents, startServer, waitFor } from './helpers.mjs';

test('server.status: sent on connect, on pause and on resume; health reports draining', async () => {
  const s = await startServer();
  try {
    const stream = await collectEvents(s.url);
    const statuses = () => stream.events.filter((e) => e.type === 'server.status').map((e) => e.data.draining);
    await waitFor(() => statuses().length >= 1);
    assert.deepEqual(statuses(), [false], 'current status on connect');
    assert.equal((await s.api('GET', '/api/health')).body.draining, false);

    await s.api('POST', '/api/pause', { minutes: 5, reason: 'deploy test' });
    await waitFor(() => statuses().length >= 2);
    const on = stream.events.filter((e) => e.type === 'server.status').at(-1).data;
    assert.equal(on.draining, true);
    assert.ok(on.since && on.until);
    assert.equal((await s.api('GET', '/api/health')).body.draining, true);

    await s.api('POST', '/api/resume');
    await waitFor(() => statuses().length >= 3);
    assert.deepEqual(statuses(), [false, true, false]);
    assert.equal((await s.api('GET', '/api/health')).body.draining, false);
    await stream.stop();
  } finally {
    await s.close();
  }
});
