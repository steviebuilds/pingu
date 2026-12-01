import assert from 'node:assert/strict';
import { after, before, describe, test } from 'node:test';
import { collectEvents, settled, startServer } from './helpers.mjs';

const FENCE = '```';
const block = (q) => `${FENCE}question\n${JSON.stringify(q)}\n${FENCE}`;
const card = (id) => ({ id, title: `Title of ${id}?`, options: [{ text: `Yes ${id}`, recommended: true, reason: 'It fits.' }, { text: `No ${id}` }] });

describe('closing a question card', () => {
  let s;
  before(async () => {
    s = await startServer();
  });
  after(() => s.close());

  const path = (id, qid, action) => `/api/threads/${id}/questions/${encodeURIComponent(qid)}/${action}`;
  const get = async (id) => (await s.api('GET', `/api/threads/${id}`)).body;
  const cardOf = async (id, qid) => (await get(id)).messages.findLast((m) => m.meta.questions)?.meta.questions.find((q) => q.id === qid);
  const ask = async (...qids) => {
    const created = await s.api('POST', '/api/threads', { bot: 'brief', text: `SAY:${qids.map((q) => block(card(q))).join('\n')}END_SAY`, title: `Cards ${qids}` });
    await settled(s, created.body.id);
    return created.body.id;
  };
  const prompts = (id) => s.calls().filter((c) => c.event === 'start' && c.env.PINGU_THREAD_ID === id).map((c) => c.prompt);
  const CLOSED = (q) => `Alex closed ${q} ("Title of ${q}?") as no longer relevant. Don't ask it again or act on it.`;

  test('closing the last open question clears needsYou and sends events, with no message and no run', async () => {
    const id = await ask('Q1', 'Q2');
    const start = await get(id);
    assert.deepEqual([start.thread.openQuestions, start.thread.needsYou], [2, true]);
    const events = await collectEvents(s.url);
    const runs = s.calls().length;

    const first = await s.api('POST', path(id, 'Q1', 'close'), {});
    assert.equal(first.status, 200);
    assert.deepEqual([first.body.thread.openQuestions, first.body.thread.needsYou], [1, true], 'another question is still open');
    const second = await s.api('POST', path(id, 'Q2', 'close'), {});
    assert.deepEqual([second.body.thread.openQuestions, second.body.thread.needsYou], [0, false]);
    assert.equal(second.body.thread.updatedAt, start.thread.updatedAt);
    assert.equal(second.body.thread.preview, start.thread.preview);

    const q = await cardOf(id, 'Q1');
    assert.deepEqual([q.state, q.answer, q.answeredAt, q.snoozeUntil], ['closed', null, null, null]);
    assert.match(q.closedAt, /^\d{4}-\d{2}-\d{2}T/);
    assert.equal((await get(id)).messages.length, start.messages.length);
    await new Promise((r) => setTimeout(r, 100));
    await events.stop();
    assert.equal(events.events.filter((e) => e.type === 'message.updated' && e.data.meta.questions).length, 2);
    assert.equal(events.events.filter((e) => e.type === 'thread.updated' && e.data.id === id).length, 2);
    assert.equal(events.events.some((e) => e.type === 'message.created'), false);
    assert.equal(s.calls().length, runs, 'no run was started');
  });

  test('closing again changes nothing; unknown ids are 404; an answered question is 409', async () => {
    const id = await ask('Q3', 'Q4');
    await s.api('POST', path(id, 'Q3', 'close'), {});
    const closedAt = (await cardOf(id, 'Q3')).closedAt;
    const again = await s.api('POST', path(id, 'Q3', 'close'), {});
    assert.equal(again.status, 200);
    assert.equal((await cardOf(id, 'Q3')).closedAt, closedAt);
    assert.equal((await s.api('POST', path(id, 'Q99', 'close'), {})).status, 404);
    assert.equal((await s.api('POST', path('thr_nope', 'Q3', 'close'), {})).status, 404);
    await s.api('POST', path(id, 'Q4', 'answer'), { option: 0 });
    await settled(s, id);
    assert.equal((await s.api('POST', path(id, 'Q4', 'close'), {})).status, 409);
  });

  test('closed questions are in neither the counts nor the lists', async () => {
    const id = await ask('Q5', 'Q6');
    const read = async () => ({ list: (await s.api('GET', '/api/questions')).body, watch: (await s.api('GET', '/api/watch')).body });
    const ids = (r) => [r.list.questions.filter((x) => x.threadId === id).map((x) => x.question.id), r.watch.questions.filter((x) => x.threadId === id).map((x) => x.question.id)];
    const base = await read();
    assert.deepEqual(ids(base), [['Q5', 'Q6'], ['Q5', 'Q6']]);
    await s.api('POST', path(id, 'Q5', 'close'), {});
    const now = await read();
    assert.deepEqual(ids(now), [['Q6'], ['Q6']]);
    assert.equal(now.list.open, base.list.open - 1);
    assert.equal(now.list.snoozed, base.list.snoozed);
    assert.equal(now.watch.openQuestions, base.watch.openQuestions - 1);
    const row = now.watch.threads.find((t) => t.id === id);
    assert.deepEqual(row.questions.map((q) => q.id), ['Q6']);
    assert.equal(row.openQuestions, 1);
  });

  test('answer, typed line, snooze and snooze null all work on a closed card; asking again opens it', async () => {
    const id = await ask('Q7', 'Q8', 'Q9', 'Q10');
    for (const q of ['Q7', 'Q8', 'Q9', 'Q10']) await s.api('POST', path(id, q, 'close'), {});
    assert.equal((await get(id)).thread.openQuestions, 0);

    assert.equal((await s.api('POST', path(id, 'Q7', 'answer'), { option: 1 })).status, 201);
    await settled(s, id);
    const q7 = await cardOf(id, 'Q7');
    assert.deepEqual([q7.state, q7.closedAt, q7.answer], ['answered', null, 'No Q7']);

    await s.api('POST', `/api/threads/${id}/messages`, { text: 'Q8: do it after all' });
    await settled(s, id);
    const q8 = await cardOf(id, 'Q8');
    assert.deepEqual([q8.state, q8.answer], ['answered', 'do it after all']);

    const later = new Date(Date.now() + 3600_000).toISOString();
    assert.equal((await s.api('POST', path(id, 'Q9', 'snooze'), { until: later })).status, 200);
    const q9 = await cardOf(id, 'Q9');
    assert.deepEqual([q9.state, q9.closedAt], ['snoozed', null]);

    const back = await s.api('POST', path(id, 'Q10', 'snooze'), { until: null });
    assert.deepEqual([back.body.thread.openQuestions, back.body.thread.needsYou], [1, true]);
    const q10 = await cardOf(id, 'Q10');
    assert.deepEqual([q10.state, q10.closedAt], ['open', null]);

    const id2 = await ask('Q11');
    await s.api('POST', path(id2, 'Q11', 'close'), {});
    await s.api('POST', `/api/threads/${id2}/messages`, { text: 'SAY:thinking about it' });
    await settled(s, id2);
    assert.equal((await cardOf(id2, 'Q11')).state, 'closed', 'a plain message does not reopen it');
  });

  test('a bot that asks the question again reopens a closed card', async () => {
    const store = s.pingu.store;
    const id = await ask('Q14');
    await s.api('POST', path(id, 'Q14', 'close'), {});
    const message = store.addMessage({ threadId: id, role: 'assistant', text: 'Again', meta: { questions: [{ ...card('Q14'), state: 'open', answer: null, answeredAt: null, snoozeUntil: null }] } });
    assert.deepEqual(store.registerQuestions(id, ['Q14']), ['Q14']);
    const q = store.getMessage(message.id).meta.questions[0];
    assert.deepEqual([q.state, q.closedAt], ['open', null]);
    assert.equal(store.undeliveredClosedQuestions(id).length, 0);
  });

  test('the bot hears about a close once, at the start of its next turn, with any reaction note', async () => {
    const id = await ask('Q12', 'Q13');
    const runs = s.calls().length;
    await s.api('POST', path(id, 'Q12', 'close'), {});
    await s.api('POST', path(id, 'Q13', 'close'), {});
    assert.equal(s.calls().length, runs, 'nothing runs just to tell it');

    const store = s.pingu.store;
    const reply = (await get(id)).messages.findLast((m) => m.role === 'assistant');
    store.addReaction(id, reply.id, 'steve', '👍');
    await s.api('POST', `/api/threads/${id}/messages`, { text: 'SAY:ok' });
    await settled(s, id);
    const told = prompts(id).at(-1);
    assert.match(told, /^Since your last turn Alex reacted in this thread/);
    assert.ok(told.endsWith(`${CLOSED('Q12')}\n${CLOSED('Q13')}\n\n---\n\nSAY:ok`), told);

    await s.api('POST', `/api/threads/${id}/messages`, { text: 'SAY:again' });
    await settled(s, id);
    assert.equal(prompts(id).at(-1), 'SAY:again');

    await s.api('POST', path(id, 'Q12', 'snooze'), { until: null });
    await s.api('POST', path(id, 'Q12', 'close'), {});
    await s.api('POST', `/api/threads/${id}/messages`, { text: 'SAY:third' });
    await settled(s, id);
    assert.equal(prompts(id).at(-1), `${CLOSED('Q12')}\n\n---\n\nSAY:third`, 'a reopened and closed question is told again');
  });
});
