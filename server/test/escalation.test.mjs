import assert from 'node:assert/strict';
import { test } from 'node:test';
import { settled, startServer, waitFor } from './helpers.mjs';

const routedConfig = { config: { ownerFlagBots: ['chief-of-staff'], batchReportBots: [] } };

const leadThreads = async (s) => (await s.api('GET', '/api/threads')).body.filter((t) => t.bot === 'chief-of-staff');

test('a lead run that would flag the owner goes to the lead bot instead', async () => {
  const s = await startServer(routedConfig);
  try {
    const run = await s.api('POST', '/api/runs', { bot: 'acme-lead', text: 'SAY:FAILED: duplicate story', source: 'schedule' });
    const done = await settled(s, run.body.threadId);
    assert.equal(done.thread.needsYou, false);
    const [escalation] = await waitFor(async () => {
      const list = await leadThreads(s);
      return list.length ? list : null;
    });
    assert.match(escalation.title, /^Acme Lead: /);
    assert.equal(escalation.source, 'bot:acme-lead');
    const messages = (await s.api('GET', `/api/threads/${escalation.id}`)).body.messages;
    const note = messages.find((m) => m.role === 'user');
    assert.match(note.text, /^Escalation from Acme Lead/);
    assert.match(note.text, /FAILED: duplicate story/);
  } finally {
    await s.close();
  }
});

test('a crashed lead run is escalated, not flagged', async () => {
  const s = await startServer(routedConfig);
  try {
    const run = await s.api('POST', '/api/runs', { bot: 'acme-lead', text: 'CRASH', source: 'schedule' });
    const done = await settled(s, run.body.threadId);
    assert.equal(done.thread.needsYou, false);
    await waitFor(async () => (await leadThreads(s)).length > 0);
  } finally {
    await s.close();
  }
});

test('the owner\'s own thread with a lead, and the lead bot itself, still flag the owner', async () => {
  const s = await startServer(routedConfig);
  try {
    const own = await s.api('POST', '/api/runs', { bot: 'acme-lead', text: 'SAY:Pick one?\n\nNEEDS_STEVE', source: 'owner' });
    assert.equal((await settled(s, own.body.threadId)).thread.needsYou, true);
    const lead = await s.api('POST', '/api/runs', { bot: 'chief-of-staff', text: 'SAY:Pick one?\n\nNEEDS_STEVE', source: 'schedule' });
    assert.equal((await settled(s, lead.body.threadId)).thread.needsYou, true);
  } finally {
    await s.close();
  }
});

test('by default every bot may flag the owner', async () => {
  const s = await startServer();
  try {
    const run = await s.api('POST', '/api/runs', { bot: 'acme-lead', text: 'SAY:FAILED: broke', source: 'schedule' });
    assert.equal((await settled(s, run.body.threadId)).thread.needsYou, true);
  } finally {
    await s.close();
  }
});
