import assert from 'node:assert/strict';
import { test } from 'node:test';
import { processReply } from '../runner.mjs';
import { OWNER_SOURCE } from '../thread-rules.mjs';
import { settled, startServer } from './helpers.mjs';

test('POST /api/runs takes source "owner" as an alias for the v1 wire value "steve"', async () => {
  const s = await startServer();
  try {
    assert.equal(OWNER_SOURCE, 'steve');
    for (const source of ['owner', 'steve']) {
      const run = await s.api('POST', '/api/runs', { bot: 'brief', text: 'SAY:hello', source });
      assert.equal(run.status, 200, `source ${source} is accepted`);
      const done = await settled(s, run.body.threadId);
      assert.equal(done.thread.source, 'steve', `a thread started with ${source} is stored with the v1 name`);
      assert.equal(done.messages.find((m) => m.role === 'user').meta.source, 'steve');
    }
  } finally {
    await s.close();
  }
});

test('an unknown source is still refused, and the message lists the owner spelling', async () => {
  const s = await startServer();
  try {
    const run = await s.api('POST', '/api/runs', { bot: 'brief', text: 'hi', source: 'somebody' });
    assert.equal(run.status, 400);
    assert.match(run.body.error, /source must be owner, schedule, heartbeat or bot:<bot-id>/);
  } finally {
    await s.close();
  }
});

test('a thread started by source "owner" counts as the owner\'s own: it is not deleted by NO_REPLY', async () => {
  const s = await startServer();
  try {
    const run = await s.api('POST', '/api/runs', { bot: 'brief', text: 'SAY:NO_REPLY', source: 'owner' });
    await settled(s, run.body.threadId);
    assert.equal((await s.api('GET', `/api/threads/${run.body.threadId}`)).status, 200);
  } finally {
    await s.close();
  }
});

test('a reply that ends with NEEDS_OWNER, or its legacy owner alias, flags the thread', () => {
  for (const word of ['NEEDS_OWNER', 'NEEDS_STEVE']) {
    const reply = processReply(`Done.\n\n${word}\n`);
    assert.equal(reply.needsYou, true, word);
    assert.equal(reply.text, 'Done.', `${word} is taken off the text`);
    assert.equal(reply.flaggedBy, 'NEEDS_OWNER');
  }
});
