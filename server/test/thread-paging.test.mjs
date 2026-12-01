import assert from 'node:assert/strict';
import { after, before, describe, test } from 'node:test';
import { startServer } from './helpers.mjs';

describe('thread paging', () => {
  let s;
  before(async () => {
    s = await startServer();
  });
  after(() => s.close());

  const store = () => s.pingu.store;
  let seeded = 0;
  const makeThread = () => store().createThread({ bot: 'brief', title: 'Paging', model: 'm', effort: 'low', source: 'steve', sessionId: `s-paging-${++seeded}` });
  const ROLES = { u: 'user', a: 'assistant', t: 'activity', e: 'error' };
  const seed = (letters) => {
    const thread = makeThread();
    const ids = [...letters].map((letter, i) => store().addMessage({ threadId: thread.id, role: ROLES[letter], text: String(i) }).id);
    return { id: thread.id, ids };
  };
  const page = async (id, query = '') => (await s.api('GET', `/api/threads/${id}${query}`)).body;
  const indexes = (body, ids) => body.messages.map((m) => ids.indexOf(m.id));
  const range = (from, to) => Array.from({ length: to - from }, (_, i) => from + i);
  const countedIn = (messages) => messages.filter((m) => m.role !== 'activity').length;

  test('no parameters: every message, no hasMore, as before', async () => {
    const { id, ids } = seed('uatatua');
    const body = await page(id);
    assert.deepEqual(indexes(body, ids), range(0, 7));
    assert.equal('hasMore' in body, false);
    assert.equal(body.thread.id, id);
  });

  test('limit returns the newest N counted messages with the activity before the oldest one', async () => {
    const { id, ids } = seed('utttattua');
    const two = await page(id, '?limit=2');
    assert.deepEqual(indexes(two, ids), [5, 6, 7, 8]);
    assert.equal(two.hasMore, true);
    assert.equal(two.thread.id, id);
    assert.deepEqual(indexes(await page(id, '?limit=1'), ids), [8]);
    assert.deepEqual(indexes(await page(id, '?limit=3'), ids), range(1, 9));
  });

  test('activity newer than the oldest counted message is included', async () => {
    const { id, ids } = seed('uatttttt');
    const body = await page(id, '?limit=1');
    assert.deepEqual(indexes(body, ids), range(1, 8));
    assert.equal(body.hasMore, true);
  });

  test('a thread with fewer counted messages than the limit is returned whole, hasMore false', async () => {
    const { id, ids } = seed('ttuta');
    const whole = await page(id, '?limit=30');
    assert.deepEqual(indexes(whole, ids), range(0, 5));
    assert.equal(whole.hasMore, false);
    const exact = await page(id, '?limit=2');
    assert.deepEqual([exact.messages.length, exact.hasMore], [5, false], 'activity before the first counted message belongs to the page');
  });

  test('an empty thread', async () => {
    const { id } = seed('');
    const { messages, hasMore } = await page(id, '?limit=30');
    assert.deepEqual({ messages, hasMore }, { messages: [], hasMore: false });
  });

  test('before walks the whole thread with no overlap and no gaps', async () => {
    const letters = Array.from({ length: 137 }, (_, i) => (i % 7 === 0 ? 'u' : i % 11 === 0 ? 'e' : i % 3 === 0 ? 'a' : 't')).join('');
    const { id } = seed(letters);
    const full = (await page(id)).messages.map((m) => m.id);
    assert.equal(full.length, 137);
    for (const limit of [1, 3, 10, 30]) {
      let body = await page(id, `?limit=${limit}`);
      let collected = body.messages.map((m) => m.id);
      let steps = 0;
      while (body.hasMore) {
        body = await page(id, `?limit=${limit}&before=${body.messages[0].id}`);
        const ids = body.messages.map((m) => m.id);
        assert.equal(ids.some((m) => collected.includes(m)), false, `limit ${limit}: no overlap`);
        assert.ok(countedIn(body.messages) <= limit);
        collected = [...ids, ...collected];
        assert.ok(++steps < 200);
      }
      assert.deepEqual(collected, full, `limit ${limit}`);
    }
  });

  test('before applies the page rule to older messages only, and the first message ends it', async () => {
    const { id, ids } = seed('uatuatua');
    const body = await page(id, `?limit=2&before=${ids[6]}`);
    assert.deepEqual(indexes(body, ids), [2, 3, 4, 5]);
    assert.equal(body.hasMore, true);
    const first = await page(id, `?limit=5&before=${ids[1]}`);
    assert.deepEqual([indexes(first, ids), first.hasMore], [[0], false]);
    const none = await page(id, `?limit=5&before=${ids[0]}`);
    assert.deepEqual([none.messages, none.hasMore], [[], false]);
  });

  test('through reaches the target plus 5 earlier counted messages and is never shorter than the limit page', async () => {
    const { id, ids } = seed(`u${'at'.repeat(25)}ua`);
    const last = ids.length - 1;
    const body = await page(id, `?limit=2&through=${ids[11]}`);
    const at = body.messages.findIndex((m) => m.id === ids[11]);
    assert.ok(at >= 0);
    assert.equal(body.messages.at(-1).id, ids[last]);
    assert.equal(countedIn(body.messages.slice(0, at)), 5);
    assert.deepEqual(indexes(body, ids), range(1, last + 1));
    assert.equal(body.hasMore, true);

    const newest = await page(id, `?limit=30&through=${ids[last]}`);
    const plain = await page(id, '?limit=30');
    assert.ok(newest.messages.length >= plain.messages.length);
    const contiguous = indexes(newest, ids);
    assert.deepEqual(contiguous, range(contiguous[0], last + 1));
  });

  test('through a target near the start returns from the first message with hasMore false', async () => {
    const { id, ids } = seed('uatuatuatuat');
    const body = await page(id, `?limit=2&through=${ids[3]}`);
    assert.deepEqual(indexes(body, ids), range(0, 12));
    assert.equal(body.hasMore, false);
  });

  test('through an activity message includes it', async () => {
    const { id, ids } = seed('uatatatatatatatat');
    const body = await page(id, `?limit=1&through=${ids[2]}`);
    assert.ok(body.messages.some((m) => m.id === ids[2]));
  });

  test('400: a bad limit, before with through, before or through without limit', async () => {
    const { id, ids } = seed('uatua');
    for (const query of ['?limit=0', '?limit=201', '?limit=abc', '?limit=1.5', '?limit=-1', '?limit=', '?limit=%2B5', '?limit=1e2']) {
      assert.equal((await s.api('GET', `/api/threads/${id}${query}`)).status, 400, query);
    }
    assert.equal((await s.api('GET', `/api/threads/${id}?limit=5&before=${ids[1]}&through=${ids[2]}`)).status, 400);
    assert.equal((await s.api('GET', `/api/threads/${id}?before=${ids[1]}`)).status, 400);
    assert.equal((await s.api('GET', `/api/threads/${id}?through=${ids[1]}`)).status, 400);
    assert.equal((await s.api('GET', `/api/threads/${id}?limit=200`)).status, 200);
    assert.equal((await s.api('GET', `/api/threads/${id}?limit=1`)).status, 200);
  });

  test('before walks two threads whose seq values interleave', async () => {
    const a = makeThread();
    const b = makeThread();
    const letters = Array.from({ length: 60 }, (_, i) => (i % 5 === 0 ? 'u' : i % 4 === 0 ? 'a' : 't'));
    for (const letter of letters) {
      store().addMessage({ threadId: a.id, role: ROLES[letter], text: 'a' });
      store().addMessage({ threadId: b.id, role: ROLES[letter === 't' ? 'a' : 't'], text: 'b' });
    }
    for (const { id } of [a, b]) {
      const full = (await page(id)).messages.map((m) => m.id);
      assert.equal(full.length, 60);
      for (const limit of [1, 4, 30]) {
        let body = await page(id, `?limit=${limit}`);
        let collected = body.messages.map((m) => m.id);
        let steps = 0;
        while (body.hasMore) {
          body = await page(id, `?limit=${limit}&before=${body.messages[0].id}`);
          collected = [...body.messages.map((m) => m.id), ...collected];
          assert.ok(++steps < 200);
        }
        assert.deepEqual(collected, full, `${id} limit ${limit}`);
      }
    }
  });

  test('a thread with only activity rows is returned whole, hasMore false', async () => {
    const { id, ids } = seed('tttttt');
    const body = await page(id, '?limit=1');
    assert.deepEqual(indexes(body, ids), range(0, 6));
    assert.equal(body.hasMore, false);
  });

  test('404 when the before cursor was deleted', async () => {
    const { id, ids } = seed('uatuatua');
    assert.equal((await s.api('GET', `/api/threads/${id}?limit=2&before=${ids[5]}`)).status, 200);
    store().deleteMessage(ids[5]);
    const gone = await s.api('GET', `/api/threads/${id}?limit=2&before=${ids[5]}`);
    assert.equal(gone.status, 404);
    assert.equal(gone.body.error, 'message not found');
    assert.equal((await s.api('GET', `/api/threads/${id}?limit=2&through=${ids[5]}`)).status, 404);
  });

  test('404: an unknown message id, a message of another thread, an unknown thread', async () => {
    const a = seed('uatua');
    const b = seed('uatua');
    for (const key of ['before', 'through']) {
      const unknown = await s.api('GET', `/api/threads/${a.id}?limit=5&${key}=msg_nope`);
      assert.equal(unknown.status, 404);
      assert.equal(unknown.body.error, 'message not found');
      assert.equal((await s.api('GET', `/api/threads/${a.id}?limit=5&${key}=${b.ids[2]}`)).status, 404);
    }
    assert.equal((await s.api('GET', '/api/threads/thr_nope?limit=5')).status, 404);
  });

  test('live text, reactions and question state are overlaid on a page', async () => {
    const { id, ids } = seed('uaua');
    const card = { id: 'Q1', title: 'Go?', options: [{ text: 'Yes' }, { text: 'No' }] };
    const oldCard = store().addMessage({ threadId: id, role: 'assistant', text: 'old card', meta: { questions: [card] } });
    for (let i = 0; i < 6; i++) store().addMessage({ threadId: id, role: 'user', text: `later ${i}` });
    const newCard = store().addMessage({ threadId: id, role: 'assistant', text: 'new card', meta: { questions: [card] } });
    const reacted = store().addMessage({ threadId: id, role: 'assistant', text: 'reacted' });
    store().registerQuestions(id, ['Q1']);
    store().answerQuestion(id, 'Q1', 'Yes');
    store().addReaction(id, reacted.id, 'steve', '👍');
    store().addReaction(id, ids[0], 'steve', '🎉');
    const original = s.pingu.runner.liveText;
    s.pingu.runner.liveText = (messageId) => (messageId === reacted.id ? 'live words' : undefined);
    try {
      const body = await page(id, '?limit=3');
      const byId = new Map(body.messages.map((m) => [m.id, m]));
      assert.deepEqual([...byId.keys()].length, 3);
      assert.equal(byId.has(oldCard.id) || byId.has(ids[0]), false, 'older messages are not on the newest page');
      assert.equal(byId.get(reacted.id).text, 'live words');
      assert.deepEqual(byId.get(reacted.id).reactions, [{ emoji: '👍', count: 1, by: ['steve'] }]);
      assert.equal(byId.get(newCard.id).meta.questions[0].state, 'answered');
      assert.equal(byId.get(newCard.id).meta.questions[0].answer, 'Yes');

      const through = await page(id, `?limit=1&through=${oldCard.id}`);
      const shown = through.messages.find((m) => m.id === oldCard.id);
      assert.equal(shown.meta.questions[0].state, 'answered', 'an older card on the page shares the question state');
      assert.deepEqual(through.messages.find((m) => m.id === ids[0]).reactions, [{ emoji: '🎉', count: 1, by: ['steve'] }]);
      assert.equal(through.messages.find((m) => m.id === reacted.id).text, 'live words');
    } finally {
      s.pingu.runner.liveText = original;
    }
  });
});
