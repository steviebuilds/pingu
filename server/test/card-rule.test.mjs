import assert from 'node:assert/strict';
import { after, before, describe, test } from 'node:test';
import { SQL_COUNTS_CARDS, countsCards, isChildThread } from '../thread-rules.mjs';
import { startServer } from './helpers.mjs';

// One rule for whether a thread's question cards count (thread-rules.mjs): the thread list badge (thread.openQuestions),
// GET /api/questions and GET /api/watch must agree for every shape of thread.

const card = (id) => ({
  id,
  title: `Question ${id}?`,
  context: null,
  due: null,
  business: null,
  options: [
    { index: 0, text: 'Yes, do it', recommended: true, reason: 'Safe.' },
    { index: 1, text: 'No, leave it', recommended: false, reason: null },
  ],
});

describe('question cards count by one rule', () => {
  let s;
  let store;
  let n = 0;
  before(async () => {
    s = await startServer();
    store = s.pingu.store;
  });
  after(() => s.close());

  // Every shape of thread, with whether its cards should count.
  const SHAPES = [
    ['top-level steve', { source: 'steve' }, true],
    ['heartbeat with a parent (handed over to Opus)', { source: 'heartbeat', parent: true }, true],
    ['schedule with a parent', { source: 'schedule', parent: true }, true],
    ['bot child', { source: 'bot:brief', parent: true }, false],
    ['bot source without a parent', { source: 'bot:brief' }, true],
    ['ephemeral', { source: 'steve', ephemeral: true }, false],
    ['archived', { source: 'steve', archived: true }, false],
  ];

  const make = (bot, { source, parent = false, ephemeral = false, archived = false }, parentId) => {
    const t = store.createThread({ bot, title: `Thread ${++n}`, model: 'm', effort: 'low', source, sessionId: `s-card-rule-${n}`, parentThreadId: parent ? parentId : null, ephemeral });
    if (archived) store.updateThread(t.id, { archived: true });
    const stored = [{ ...card(`Q${n}`), state: 'open', answer: null, answeredAt: null, snoozeUntil: null }];
    store.addMessage({ threadId: t.id, role: 'assistant', text: 'A question.', meta: { questions: stored } });
    store.registerQuestions(t.id, [`Q${n}`]);
    return store.getThread(t.id);
  };

  test('the JS predicate and the SQL fragment agree, and the badge, panel and watch follow them', async () => {
    const root = store.createThread({ bot: 'chief-of-staff', title: 'Parent', model: 'm', effort: 'low', source: 'steve', sessionId: 's-card-rule-root' });
    const made = SHAPES.map(([name, shape, counts]) => ({ name, counts, thread: make('chief-of-staff', shape, root.id) }));
    const sqlCounts = (id) => store.db.prepare(`SELECT COUNT(*) AS n FROM threads t WHERE t.id = ? AND ${SQL_COUNTS_CARDS}`).get(id).n === 1;

    for (const { name, counts, thread } of made) {
      assert.equal(countsCards(thread), counts, `${name}: predicate`);
      assert.equal(sqlCounts(thread.id), counts, `${name}: SQL fragment`);
      assert.equal(isChildThread(thread), name === 'bot child', `${name}: child`);
      assert.equal(thread.openQuestions > 0, counts, `${name}: badge`);
    }

    const panel = (await s.api('GET', '/api/questions')).body;
    const watch = (await s.api('GET', '/api/watch')).body;
    const panelIds = new Set(panel.questions.map((x) => x.threadId));
    const watchIds = new Set(watch.questions.map((x) => x.threadId));
    for (const { name, counts, thread } of made) {
      assert.equal(panelIds.has(thread.id), counts, `${name}: panel`);
      assert.equal(watchIds.has(thread.id), counts, `${name}: watch`);
    }

    // The global count is the sum of the badges over the non-archived threads.
    const badges = store.listThreads({}).filter((t) => !t.archived).reduce((sum, t) => sum + t.openQuestions, 0);
    assert.equal(panel.open, badges);
    assert.equal(watch.openQuestions, badges);
    assert.equal(panel.open, made.filter((m) => m.counts).length);

    // A Chief of Staff thread with a parent (a heartbeat handed over to Opus) is on the watch's cos list; a bot child is not.
    const cosIds = watch.cos.map((x) => x.id);
    for (const { name, counts, thread } of made) {
      if (!thread.ephemeral && !thread.archived) assert.equal(cosIds.includes(thread.id), name !== 'bot child', `${name}: cos`);
    }
  });

  test('an archived thread keeps needsYou and its cards through a snooze round trip, and is back in the Inbox when unarchived', async () => {
    const t = store.createThread({ bot: 'brief', title: 'Archived flagged', model: 'm', effort: 'low', source: 'steve', sessionId: 's-card-rule-archived' });
    const stored = ['Q9001', 'Q9002'].map((id) => ({ ...card(id), state: 'open', answer: null, answeredAt: null, snoozeUntil: null }));
    store.addMessage({ threadId: t.id, role: 'assistant', text: 'Two questions.', meta: { questions: stored } });
    store.registerQuestions(t.id, ['Q9001', 'Q9002']);
    store.updateThread(t.id, { needsYou: true, archived: true });
    assert.equal(store.getThread(t.id).openQuestions, 0, 'no badge while archived');

    const later = new Date(Date.now() + 3_600_000).toISOString();
    assert.equal((await s.api('POST', `/api/threads/${t.id}/questions/Q9001/snooze`, { until: later })).status, 200);
    assert.equal((await s.api('POST', `/api/threads/${t.id}/questions/Q9001/snooze`, { until: null })).status, 200);
    assert.equal(store.getThread(t.id).needsYou, true, 'still flagged');

    await s.api('PATCH', `/api/threads/${t.id}`, { archived: false });
    const inbox = (await s.api('GET', '/api/inbox')).body;
    assert.equal(inbox.find((x) => x.id === t.id)?.openQuestions, 2);
  });
});
