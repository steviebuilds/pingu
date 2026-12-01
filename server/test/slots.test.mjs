// Run slots: one of maxRuns is kept for the Chief of Staff, and no other bot runs more than maxRunsPerBot at once.
import assert from 'node:assert/strict';
import { writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { test } from 'node:test';
import { settled, startServer, waitFor } from './helpers.mjs';

const status = async (s, id) => (await s.api('GET', `/api/threads/${id}`)).body.thread.status;
const create = async (s, bot, text) => (await s.api('POST', '/api/threads', { bot, text, title: `${bot} run` })).body.id;

test('the last free slot is kept for the Chief of Staff', async () => {
  const s = await startServer({ config: { maxRuns: 3, maxRunsPerBot: 3 } });
  try {
    const gate = join(s.root, 'gate-a');
    const leads = [await create(s, 'acme-lead', `GATE:${gate} SAY:a`), await create(s, 'brief', `GATE:${gate} SAY:b`)];
    await waitFor(async () => (await Promise.all(leads.map((id) => status(s, id)))).every((st) => st === 'running'), { message: 'two lead runs' });
    const third = await create(s, 'acme-lead', 'SAY:c');
    const cos = await create(s, 'chief-of-staff', 'SAY:from Alex');
    assert.equal((await settled(s, cos)).thread.status, 'idle', 'the Chief of Staff ran in the kept slot');
    assert.equal(await status(s, third), 'queued', 'a third non-CoS run waits');
    writeFileSync(gate, '');
    assert.equal((await settled(s, third)).thread.status, 'idle', 'it starts once a slot frees');
  } finally {
    await s.close();
  }
});

test('the kept slot stays free while a Chief of Staff run is already going', async () => {
  const s = await startServer({ config: { maxRuns: 3, maxRunsPerBot: 3 } });
  try {
    const gate = join(s.root, 'gate-d');
    const background = await create(s, 'chief-of-staff', `GATE:${gate} SAY:drain`);
    const lead = await create(s, 'acme-lead', `GATE:${gate} SAY:a`);
    await waitFor(async () => (await status(s, background)) === 'running' && (await status(s, lead)) === 'running', { message: 'CoS + lead running' });
    const second = await create(s, 'brief', 'SAY:b');
    const fromOwner = await create(s, 'chief-of-staff', 'SAY:from Alex');
    assert.equal((await settled(s, fromOwner)).thread.status, 'idle', "Alex's thread ran in the kept slot");
    assert.equal(await status(s, second), 'queued', 'another lead run would have taken the last slot');
    writeFileSync(gate, '');
    await settled(s, second);
  } finally {
    await s.close();
  }
});

test('one bot runs at most maxRunsPerBot threads at once; other bots still start', async () => {
  const s = await startServer({ config: { maxRuns: 4, maxRunsPerBot: 2 } });
  try {
    const gate = join(s.root, 'gate-b');
    const first = [await create(s, 'acme-lead', `GATE:${gate} SAY:1`), await create(s, 'acme-lead', `GATE:${gate} SAY:2`)];
    await waitFor(async () => (await Promise.all(first.map((id) => status(s, id)))).every((st) => st === 'running'), { message: 'two acme runs' });
    const capped = await create(s, 'acme-lead', 'SAY:3');
    const other = await create(s, 'brief', 'SAY:other bot');
    assert.equal((await settled(s, other)).thread.status, 'idle', 'another bot is not held up by the capped one');
    assert.equal(await status(s, capped), 'queued');
    writeFileSync(gate, '');
    assert.equal((await settled(s, capped)).thread.status, 'idle');
  } finally {
    await s.close();
  }
});

test('with no reserved bots every slot is shared', async () => {
  const s = await startServer({ config: { maxRuns: 2, maxRunsPerBot: 2, reservedBots: [] } });
  try {
    const gate = join(s.root, 'gate-c');
    const ids = [await create(s, 'acme-lead', `GATE:${gate} SAY:1`), await create(s, 'acme-lead', `GATE:${gate} SAY:2`)];
    await waitFor(async () => (await Promise.all(ids.map((id) => status(s, id)))).every((st) => st === 'running'), { message: 'both slots used' });
    writeFileSync(gate, '');
    for (const id of ids) await settled(s, id);
  } finally {
    await s.close();
  }
});

const queueBehindCap = async (s, bot) => {
  const gates = [join(s.root, 'gate-run1'), join(s.root, 'gate-run2')];
  const running = [await create(s, bot, `GATE:${gates[0]} SAY:1`), await create(s, bot, `GATE:${gates[1]} SAY:2`)];
  await waitFor(async () => (await Promise.all(running.map((id) => status(s, id)))).every((st) => st === 'running'), { message: 'the bot is at its cap' });
  const ordinary = (await s.api('POST', '/api/runs', { bot, text: 'SAY:ordinary', source: 'schedule' })).body.threadId;
  return { gates, running, ordinary };
};

test("a queued relay of Alex's ask starts before an older ordinary thread of the same bot", async () => {
  const s = await startServer({ config: { maxRuns: 4, maxRunsPerBot: 2 } });
  try {
    const { gates, running, ordinary } = await queueBehindCap(s, 'acme-lead');
    const hold = join(s.root, 'gate-relay');
    const relay = await s.api('POST', '/api/runs', { bot: 'acme-lead', text: `GATE:${hold} SAY:relayed`, source: 'bot:chief-of-staff', steveWaiting: true });
    assert.equal(relay.status, 200);
    const detail = (await s.api('GET', `/api/threads/${relay.body.threadId}`)).body;
    assert.equal(detail.thread.steveWaiting, true);
    assert.equal(detail.messages.find((m) => m.role === 'user').meta.steveWaiting, true);
    writeFileSync(gates[0], '');
    await waitFor(async () => (await status(s, relay.body.threadId)) === 'running', { message: 'the relay takes the freed slot' });
    assert.equal(await status(s, ordinary), 'queued', 'the older ordinary thread keeps waiting');
    writeFileSync(hold, '');
    writeFileSync(gates[1], '');
    for (const id of [relay.body.threadId, ordinary, ...running]) await settled(s, id);
  } finally {
    await s.close();
  }
});

test('a message from Alex starts before an older scheduled thread of the same bot', async () => {
  const s = await startServer({ config: { maxRuns: 4, maxRunsPerBot: 2 } });
  try {
    const { gates, running, ordinary } = await queueBehindCap(s, 'acme-lead');
    const hold = join(s.root, 'gate-owner');
    const fromOwner = await create(s, 'acme-lead', `GATE:${hold} SAY:from Alex`);
    writeFileSync(gates[0], '');
    await waitFor(async () => (await status(s, fromOwner)) === 'running', { message: "Alex's thread takes the freed slot" });
    assert.equal(await status(s, ordinary), 'queued');
    writeFileSync(hold, '');
    writeFileSync(gates[1], '');
    for (const id of [fromOwner, ordinary, ...running]) await settled(s, id);
  } finally {
    await s.close();
  }
});

test('steveWaiting on /api/runs is a boolean and only for bot sources', async () => {
  const s = await startServer();
  try {
    const own = await s.api('POST', '/api/runs', { bot: 'brief', text: 'SAY:x', source: 'steve', steveWaiting: true });
    assert.equal(own.status, 400);
    assert.match(own.body.error, /steveWaiting/);
    assert.equal((await s.api('POST', '/api/runs', { bot: 'brief', text: 'SAY:x', source: 'schedule', steveWaiting: true })).status, 400);
    const text = await s.api('POST', '/api/runs', { bot: 'brief', text: 'SAY:x', source: 'bot:chief-of-staff', steveWaiting: 'yes' });
    assert.equal(text.status, 400);
  } finally {
    await s.close();
  }
});
