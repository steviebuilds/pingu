import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { test } from 'node:test';
import { settled, startServer } from './helpers.mjs';

test('usage log: one line per settled turn with model, effort, account and token usage by billing class', async () => {
  const s = await startServer();
  try {
    const created = await s.api('POST', '/api/threads', { bot: 'brief', text: 'SAY:hello' });
    assert.equal(created.status, 201);
    await settled(s, created.body.id);
    const lines = readFileSync(join(s.stateDir, 'pingu', 'usage-runs.jsonl'), 'utf8').trim().split('\n').map((l) => JSON.parse(l));
    const row = lines.find((l) => l.threadId === created.body.id);
    assert.ok(row, 'a usage line for the thread');
    assert.equal(row.bot, 'brief');
    assert.equal(typeof row.model, 'string');
    assert.equal(typeof row.effort, 'string');
    assert.equal(typeof row.account, 'string');
    assert.equal(row.ended, 'success');
    assert.equal(row.input, 1);
    assert.equal(row.output, 1);
    assert.equal(row.cacheRead, 0);
    assert.equal(row.cacheWrite, 0);
    assert.equal(row.costUsd, 0.001);
  } finally {
    await s.close();
  }
});
