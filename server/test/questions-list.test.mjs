import assert from 'node:assert/strict';
import { after, before, describe, test } from 'node:test';
import { startServer } from './helpers.mjs';

// GET /api/questions (server 1.20.0): every open and snoozed question card across the top-level threads.

const card = (id, title, extra = {}) => ({
  id,
  title,
  context: null,
  due: null,
  business: null,
  options: [
    { index: 0, text: `Yes, ${title}`, recommended: true, reason: 'It is the safe choice.' },
    { index: 1, text: 'No, leave it', recommended: false, reason: null },
  ],
  ...extra,
});

describe('GET /api/questions', () => {
  let s;
  let store;
  let n = 0;
  before(async () => {
    s = await startServer();
    store = s.pingu.store;
  });
  after(() => s.close());

  // Starts from nothing: every test removes the threads it made.
  const wipe = () => {
    for (const { id } of store.db.prepare('SELECT id FROM threads').all()) store.deleteThread(id);
  };
  const list = async () => (await s.api('GET', '/api/questions')).body;
  const ids = (body) => body.questions.map((x) => x.question.id);

  const thread = (fields = {}, { bot = 'brief', title = `Thread ${++n}`, parentThreadId = null, ephemeral = false, source = 'steve' } = {}) => {
    const t = store.createThread({ bot, title, model: 'm', effort: 'low', source, sessionId: `s-${n}-${title}`, parentThreadId, ephemeral });
    return Object.keys(fields).length ? store.updateThread(t.id, fields) : t;
  };

  // Stores an assistant message with cards the way the server does: meta.questions keeps state 'open' for good, the live
  // state goes in the questions table. `at` sets the message's createdAt; each card's `state` hint sets its live state.
  const ask = (threadId, questions, at) => {
    const stored = questions.map(({ state, answer, snoozeUntil, ...q }) => ({ ...q, state: 'open', answer: null, answeredAt: null, snoozeUntil: null }));
    const message = store.addMessage({ threadId, role: 'assistant', text: 'Some questions.', meta: { questions: stored } });
    if (at) store.db.prepare('UPDATE messages SET createdAt = ? WHERE id = ?').run(new Date(at).toISOString(), message.id);
    store.registerQuestions(threadId, stored.map((q) => q.id));
    for (const q of questions) {
      if (q.state === 'answered') store.answerQuestion(threadId, q.id, q.answer ?? 'No, leave it');
      if (q.state === 'snoozed') store.snoozeQuestion(threadId, q.id, q.snoozeUntil);
      if (q.state === 'expired') store.db.prepare("UPDATE questions SET state = 'snoozed', snoozeUntil = ? WHERE threadId = ? AND qid = ?").run(new Date(Date.now() - 60_000).toISOString(), threadId, q.id);
    }
    return store.getMessage(message.id);
  };

  test('auth, and an empty list when nothing is open', async () => {
    wipe();
    assert.equal((await s.api('GET', '/api/questions', null, { 'Tailscale-User-Login': 'eve@example.com' })).status, 403);
    const res = await s.api('GET', '/api/questions');
    assert.equal(res.status, 200);
    assert.deepEqual(res.body, { open: 0, snoozed: 0, questions: [] });
  });

  test('cards open in three threads: three items in the contract shape, and open equals the sum of openQuestions', async () => {
    wipe();
    const a = thread({}, { title: 'Needs you: all questions', bot: 'chief-of-staff' });
    const b = thread({}, { title: 'Acme refunds', bot: 'acme-lead' });
    const c = thread({}, { title: 'Unknown bot', bot: 'gone-bot' });
    const ma = ask(a.id, [card('Q1', 'Send the quote?', { business: 'northwind', context: 'She asked for it.' })], '2026-11-05T01:00:00Z');
    ask(b.id, [card('Q2', 'Refund it?')], '2026-11-05T02:00:00Z');
    ask(c.id, [card('Q3', 'Anything else?')], '2026-11-05T03:00:00Z');

    const body = await list();
    assert.deepEqual(Object.keys(body), ['open', 'snoozed', 'questions']);
    assert.deepEqual([body.open, body.snoozed, body.questions.length], [3, 0, 3]);
    assert.deepEqual(ids(body), ['Q3', 'Q2', 'Q1'], 'no due: newest asked first');
    const q1 = body.questions[2];
    assert.deepEqual(Object.keys(q1), ['threadId', 'threadTitle', 'bot', 'botName', 'emoji', 'messageId', 'askedAt', 'question']);
    assert.deepEqual(
      { ...q1, question: undefined },
      { threadId: a.id, threadTitle: 'Needs you: all questions', bot: 'chief-of-staff', botName: 'Chief of Staff', emoji: '🐧', messageId: ma.id, askedAt: '2026-11-05T01:00:00.000Z', question: undefined },
    );
    assert.deepEqual(Object.keys(q1.question), ['id', 'title', 'context', 'due', 'business', 'options', 'state', 'answer', 'answeredAt', 'snoozeUntil', 'closedAt']);
    assert.deepEqual(Object.keys(q1.question.options[0]), ['index', 'text', 'recommended', 'reason']);
    assert.deepEqual([q1.question.id, q1.question.title, q1.question.context, q1.question.business, q1.question.state, q1.question.snoozeUntil], ['Q1', 'Send the quote?', 'She asked for it.', 'northwind', 'open', null]);
    assert.deepEqual(q1.question.options.map((o) => [o.index, o.recommended, o.reason]), [[0, true, 'It is the safe choice.'], [1, false, null]]);
    assert.deepEqual([body.questions[0].botName, body.questions[0].emoji], ['gone-bot', '🐧'], 'a bot that is not in bots.json falls back to its id');

    const sum = [a, b, c].reduce((total, t) => total + store.getThread(t.id).openQuestions, 0);
    assert.equal(body.open, sum);
  });

  test('answered cards are absent; snoozed ones follow the open ones, soonest return first; an expired snooze is open', async () => {
    wipe();
    const t = thread();
    const u = thread();
    const soon = new Date(Date.now() + 3_600_000).toISOString();
    const later = new Date(Date.now() + 2 * 3_600_000).toISOString();
    ask(t.id, [
      card('Q1', 'later snooze', { state: 'snoozed', snoozeUntil: later }),
      card('Q2', 'answered', { state: 'answered', answer: 'Yes, answered' }),
      card('Q3', 'open'),
      card('Q4', 'expired snooze', { state: 'expired' }),
    ]);
    ask(u.id, [card('Q5', 'sooner snooze', { state: 'snoozed', snoozeUntil: soon })]);

    const body = await list();
    assert.deepEqual([body.open, body.snoozed], [2, 2]);
    assert.deepEqual(ids(body), ['Q3', 'Q4', 'Q5', 'Q1'], 'open ones in card order, then snoozed ones by snoozeUntil');
    assert.deepEqual(body.questions.map((x) => x.question.state), ['open', 'open', 'snoozed', 'snoozed']);
    assert.deepEqual(body.questions.map((x) => x.question.snoozeUntil), [null, null, soon, later]);
    assert.ok(!ids(body).includes('Q2'));
    assert.equal(body.open, store.getThread(t.id).openQuestions + store.getThread(u.id).openQuestions);

    // A thread whose only card is snoozed is still listed.
    wipe();
    const only = thread();
    ask(only.id, [card('Q9', 'snoozed only', { state: 'snoozed', snoozeUntil: soon })]);
    const snoozedOnly = await list();
    assert.deepEqual([snoozedOnly.open, snoozedOnly.snoozed, snoozedOnly.questions.length], [0, 1, 1]);
    assert.equal(snoozedOnly.questions[0].question.snoozeUntil, soon);
  });

  test('archived, ephemeral and child threads are left out, and an archived thread comes back when unarchived', async () => {
    wipe();
    const shown = thread();
    const archived = thread();
    const ephemeral = thread({}, { ephemeral: true });
    const child = thread({}, { parentThreadId: shown.id, source: 'bot:brief' });
    for (const t of [shown, archived, ephemeral, child]) ask(t.id, [card(`Q${++n}`, 'A question?')]);
    store.updateThread(archived.id, { archived: true });

    let body = await list();
    assert.deepEqual(body.questions.map((x) => x.threadId), [shown.id]);
    assert.equal(body.open, 1);

    store.updateThread(archived.id, { archived: false });
    body = await list();
    assert.deepEqual(body.questions.map((x) => x.threadId).sort(), [shown.id, archived.id].sort());
    assert.equal(body.open, store.getThread(shown.id).openQuestions + store.getThread(archived.id).openQuestions);

    store.deleteThread(archived.id);
    assert.deepEqual((await list()).questions.map((x) => x.threadId), [shown.id]);
  });

  test('a question asked again in a later message is listed once, with the later message', async () => {
    wipe();
    const t = thread();
    const first = ask(t.id, [card('Q1', 'First wording?'), card('Q2', 'Stays?')], '2026-11-05T01:00:00Z');
    const second = ask(t.id, [card('Q1', 'Second wording?')], '2026-11-05T02:00:00Z');

    const body = await list();
    assert.deepEqual(body.questions.map((x) => [x.question.id, x.question.title, x.messageId, x.askedAt]), [
      ['Q1', 'Second wording?', second.id, '2026-11-05T02:00:00.000Z'],
      ['Q2', 'Stays?', first.id, '2026-11-05T01:00:00.000Z'],
    ]);
    assert.equal(body.open, 2);
    assert.equal(body.open, store.getThread(t.id).openQuestions);

    // Answered, then asked again: open again, one item.
    store.answerQuestion(t.id, 'Q1', 'Yes, Second wording?');
    assert.deepEqual(ids(await list()), ['Q2']);
    const third = ask(t.id, [card('Q1', 'Third wording?')], '2026-11-05T03:00:00Z');
    const again = await list();
    assert.deepEqual(again.questions.map((x) => [x.question.id, x.messageId]), [['Q1', third.id], ['Q2', first.id]]);
  });

  test('order: timed due first by instant (overdue leads), a date-only due after timed ones that day, then no due, newest first', async () => {
    wipe();
    const t = thread();
    const u = thread();
    ask(t.id, [card('N1', 'no due, oldest')], '2031-06-01T00:00:00Z');
    ask(u.id, [card('D4', 'date only, 6 Jun', { due: '2031-06-06' })], '2031-06-01T00:00:00Z');
    ask(t.id, [card('D3', 'timed, 6 Jun 17:00 Lisbon', { due: '2031-06-06T17:00:00+01:00' })], '2031-06-01T00:00:00Z');
    ask(u.id, [card('N2', 'no due, newest')], '2031-06-04T00:00:00Z');
    ask(t.id, [card('D1', 'overdue, 4 Jun 09:00 UTC', { due: '2031-06-04T09:00:00Z' }), card('D2', 'date only, 5 Jun', { due: '2031-06-05' })], '2031-06-02T00:00:00Z');
    ask(u.id, [card('D5', 'date only, 7 Jun', { due: '2031-06-07' })], '2031-06-01T00:00:00Z');
    ask(t.id, [card('N3', 'no due, middle')], '2031-06-02T00:00:00Z');

    assert.deepEqual(ids(await list()), ['D1', 'D2', 'D3', 'D4', 'D5', 'N2', 'N3', 'N1']);
  });

  test('order: ties keep the cards in their message order, and a date-only due sorts after a timed one the same day', async () => {
    wipe();
    const t = thread();
    ask(t.id, [card('A', 'a'), card('B', 'b'), card('C', 'c')], '2031-06-05T01:00:00Z');
    assert.deepEqual(ids(await list()), ['A', 'B', 'C']);

    wipe();
    const u = thread();
    ask(u.id, [
      card('E', 'date only', { due: '2031-06-06' }),
      card('F', 'timed late', { due: '2031-06-06T23:00:00+01:00' }),
      card('G', 'timed early', { due: '2031-06-06T08:00:00+01:00' }),
      card('H', 'same instant as F, other offset', { due: '2031-06-06T22:00:00Z' }),
    ]);
    assert.deepEqual(ids(await list()), ['G', 'F', 'H', 'E'], 'timed ones by instant (F and H tie: message order), the date-only one last');
  });

  test('at most 200 items, open ones are never dropped for snoozed ones, and the counts cover every item', async () => {
    wipe();
    const t = thread();
    const until = new Date(Date.now() + 3_600_000).toISOString();
    ask(t.id, Array.from({ length: 100 }, (_, i) => card(`S${i}`, `snoozed ${i}`, { state: 'snoozed', snoozeUntil: until })), '2026-11-05T01:00:00Z');
    ask(t.id, Array.from({ length: 150 }, (_, i) => card(`O${i}`, `open ${i}`)), '2026-11-05T02:00:00Z');

    const body = await list();
    assert.equal(body.questions.length, 200);
    assert.equal(body.questions.filter((x) => x.question.state === 'open').length, 150);
    assert.equal(body.questions.filter((x) => x.question.state === 'snoozed').length, 50);
    assert.deepEqual([body.open, body.snoozed], [150, 100]);
    assert.equal(body.open, store.getThread(t.id).openQuestions);
  });
});
