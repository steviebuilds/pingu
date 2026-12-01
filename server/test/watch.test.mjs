import assert from 'node:assert/strict';
import { after, before, describe, test } from 'node:test';
import { fitPayload } from '../push.mjs';
import { cutWords, firstSentence, latestCards, openQuestions, shortLine, truncate } from '../watch.mjs';
import { startServer } from './helpers.mjs';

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
  state: 'open',
  answer: null,
  answeredAt: null,
  snoozeUntil: null,
  closedAt: null,
  ...extra,
});

// Stores an assistant message with cards the way the server does: meta.questions keeps state 'open' for good, and the
// live state goes in the questions table (registerQuestions, then answerQuestion / snoozeQuestion from each card's
// state hints: state, answer, answeredAt, snoozeUntil).
function addCards(store, threadId, questions, { text = 'Reply text. More.', body } = {}) {
  const stored = questions.map((q) => ({ ...q, state: 'open', answer: null, answeredAt: null, snoozeUntil: null }));
  store.addMessage({ threadId, role: 'assistant', text, meta: { questions: stored, ...(body !== undefined ? { body } : {}) } });
  store.registerQuestions(threadId, stored.map((q) => q.id));
  for (const q of questions) {
    if (q.state === 'answered') {
      store.answerQuestion(threadId, q.id, q.answer);
      store.db.prepare('UPDATE questions SET answeredAt = ? WHERE threadId = ? AND qid = ?').run(q.answeredAt ?? new Date().toISOString(), threadId, q.id);
    }
    if (q.state === 'snoozed') store.snoozeQuestion(threadId, q.id, q.snoozeUntil);
  }
}

describe('watch: short line', () => {
  test('an open question title wins over the message text', () => {
    assert.equal(shortLine({ question: { title: 'Move the print run to Friday?' }, message: { text: 'Something else. More.' }, title: 'T' }), 'Move the print run to Friday?');
  });

  test('markdown is stripped and the first sentence is taken', () => {
    assert.equal(firstSentence('## Done\n\n**Merged** [PR #12](https://x.y/12) and ran `npm test`. Then more.\n- one'), 'Merged PR #12 and ran npm test.');
    assert.equal(firstSentence('```\ncode here. not this\n```\n_All_ green! Next.'), 'All green!');
    assert.equal(firstSentence('| # | Question |\n|---|---|\n| Q1 | Ship it? |'), '', 'a table alone gives nothing');
    assert.equal(firstSentence('| # | Question |\n|---|---|\n| Q1 | Ship it? |\n\nAll checked. Done.'), 'All checked.');
    assert.equal(firstSentence('Name | Value\n--- | ---\na | b\nThen text here.'), 'Name | Value', 'only a line starting with a pipe is a table row; the separator row ends the paragraph');
    assert.equal(firstSentence('Intro line\n| a | b |\n|---|---|\ncontinues here.'), 'Intro line', 'a table row mid-paragraph ends it');
    assert.equal(firstSentence('Ran `ps aux | grep node` and found\nthe leak in the worker. Fixed it.'), 'Ran ps aux | grep node and found the leak in the worker.');
    assert.equal(firstSentence('A|B test is live. More.'), 'A|B test is live.');
    assert.equal(firstSentence('Acme | Globex | Northwind all green. Next.'), 'Acme | Globex | Northwind all green.');
    assert.equal(firstSentence('  | a | b |\n|---|---|\n| 1 | 2 |\n\nTable done. Next.'), 'Table done.');
    assert.equal(shortLine({ message: { text: '| # | Question |\n|---|---|\n| Q1 | Ship it? |' }, title: 'Fix it' }), 'Fix it');
    assert.equal(firstSentence('- first item here\n- second'), 'first item here');
    assert.equal(firstSentence('## Only a heading'), 'Only a heading');
    assert.equal(firstSentence('Version 1.2 shipped to prod\nand it works. Bye'), 'Version 1.2 shipped to prod and it works.');
    assert.equal(shortLine({ message: { text: '**Hello** there. Second.' }, title: 'T' }), 'Hello there.');
  });

  test('meta.body is used when present, even when empty', () => {
    const meta = { body: 'Body line. More.' };
    assert.equal(shortLine({ message: { text: '**Q1 · fallback**\n- a', meta }, title: 'Title' }), 'Body line.');
    assert.equal(shortLine({ message: { text: '**Q1 · fallback**', meta: { body: '' } }, title: 'Title' }), 'Title');
  });

  test('over 100 characters: cut on a word boundary with an ellipsis', () => {
    const line = shortLine({ message: { text: `${'alpha beta gamma delta '.repeat(10)}end.` }, title: 'T' });
    assert.ok(line.length <= 100, `${line.length}`);
    assert.ok(line.endsWith('…'));
    assert.ok(!line.includes('alph…') && /(alpha|beta|gamma|delta)…$/.test(line), line);
    assert.equal(shortLine({ question: { title: 'x'.repeat(250) }, title: 'T' }).length, 100, 'one long word is cut hard');
    assert.equal(shortLine({ message: { text: 'y'.repeat(100) + '.' }, title: 'T' }).length, 100);
  });

  test('empty and NO_REPLY fall back to the thread title', () => {
    assert.equal(shortLine({ message: { text: 'NO_REPLY' }, title: 'Fix the bug' }), 'Fix the bug');
    assert.equal(shortLine({ message: { text: '```\nonly code\n```' }, title: 'Fix the bug' }), 'Fix the bug');
    assert.equal(shortLine({ message: null, title: 'Fix the bug' }), 'Fix the bug');
  });
});

describe('watch: question state', () => {
  test('the newest card per id is the live one; only cards whose (overlaid) state is open count', () => {
    const past = new Date(Date.now() - 60_000).toISOString();
    const future = new Date(Date.now() + 3_600_000).toISOString();
    const messages = [
      { meta: { questions: [card('Q1', 'old ask'), card('Q2', 'two')] } },
      { meta: {} },
      { meta: { questions: [card('Q1', 'asked again', { state: 'answered', answer: 'x', answeredAt: past }), card('Q3', 'three', { state: 'snoozed', snoozeUntil: future }), card('Q4', 'four')] } },
    ];
    assert.deepEqual(latestCards(messages).map((c) => c.id), ['Q2', 'Q1', 'Q3', 'Q4']);
    assert.deepEqual(openQuestions(messages).map((c) => c.id), ['Q2', 'Q4']);
  });

  test('truncation counts whole characters: an emoji is never split', () => {
    const emoji = '😀'.repeat(150);
    for (const out of [cutWords(emoji, 100), truncate(emoji, 100), truncate(`a ${emoji}`, 3), cutWords('x'.repeat(98) + '👨‍👩‍👧‍👦 tail', 100)]) {
      assert.ok(!/[\ud800-\udbff](?![\udc00-\udfff])|(?<![\ud800-\udbff])[\udc00-\udfff]/.test(out), `lone surrogate in ${JSON.stringify(out)}`);
      assert.ok(out.endsWith('…'));
    }
    assert.equal([...new Intl.Segmenter().segment(cutWords(emoji, 100))].length, 100);
    assert.equal(truncate('a 😀😀', 3), 'a…');
    assert.equal(cutWords('x'.repeat(98) + '👨‍👩‍👧‍👦 tail', 100), `${'x'.repeat(98)}👨‍👩‍👧‍👦…`, 'a ZWJ family stays whole');
  });
});

describe('watch: push payload and /api/watch', () => {
  let s;
  let n = 0;
  before(async () => {
    s = await startServer();
  });
  after(() => s.close());

  // A thread with an assistant message holding question cards.
  function seed({ bot = 'brief', title = `Thread ${++n}`, text = 'Reply text. More.', questions, body, needsYou = false, unread = false, archived = false, pinned = false, parentThreadId = null, source = 'steve', role = 'assistant' } = {}) {
    const { store } = s.pingu;
    const thread = store.createThread({ bot, title, model: 'm', effort: 'low', source, sessionId: `sess-${n}`, parentThreadId });
    store.addMessage({ threadId: thread.id, role: 'user', text: 'hi', meta: { source: 'steve' } });
    if (questions) addCards(store, thread.id, questions, { text, body });
    else store.addMessage({ threadId: thread.id, role, text, meta: body !== undefined ? { body } : {} });
    return store.updateThread(thread.id, { needsYou, unread, archived, pinned }, { touch: true });
  }

  const sixLong = (id = 'Q9') =>
    card(id, 'T'.repeat(400), {
      context: 'C'.repeat(600),
      options: Array.from({ length: 6 }, (_, i) => ({ index: i, text: `${i}${'o'.repeat(260)}`, recommended: i === 2, reason: i === 2 ? 'R'.repeat(300) : null })),
    });

  test('alert payload without questions is the plain one plus the bot id', () => {
    const thread = seed({ needsYou: true, title: 'Plain' });
    const payload = s.pingu.notifier.alertPayload(thread, 'Hello world');
    assert.deepEqual(payload, { aps: { alert: { title: 'Brief needs you', subtitle: 'Plain', body: 'Hello world' }, sound: 'default', badge: payload.aps.badge, 'thread-id': thread.id }, threadId: thread.id, bot: 'brief' });
  });

  test('alert payload with questions: q, qCount, body, mutable-content, category; answered and snoozed ones do not count', () => {
    const future = new Date(Date.now() + 3_600_000).toISOString();
    const thread = seed({
      needsYou: true,
      questions: [card('Q5', 'Send the quote?', { context: 'ctx' }), card('Q6', 'Book the flight?'), card('Q7', 'done', { state: 'answered', answer: 'a', answeredAt: new Date().toISOString() }), card('Q8', 'later', { state: 'snoozed', snoozeUntil: future })],
    });
    const payload = s.pingu.notifier.alertPayload(thread, 'preview text that is ignored');
    assert.equal(payload.aps.alert.body, 'Q5: Send the quote? (+1 more)');
    assert.equal(payload.aps['mutable-content'], 1);
    assert.equal(payload.aps.category, 'pingu.q');
    assert.equal(payload.aps['thread-id'], thread.id);
    assert.equal(payload.threadId, thread.id);
    assert.equal(payload.bot, 'brief');
    assert.equal(payload.qCount, 2);
    assert.deepEqual(payload.q, {
      id: 'Q5',
      title: 'Send the quote?',
      options: [
        { index: 0, text: 'Yes, Send the quote?', recommended: true, reason: 'It is the safe choice.' },
        { index: 1, text: 'No, leave it', recommended: false },
      ],
    });
    assert.ok(!('context' in payload.q));
    const single = s.pingu.notifier.alertPayload(seed({ needsYou: true, questions: [card('Q1', 'Only one?')] }), 'x');
    assert.equal(single.aps.alert.body, 'Q1: Only one?');
    assert.equal(single.qCount, 1);
  });

  test('six long options stay under 4096 bytes and are trimmed to 300 and 200 characters', () => {
    const payload = s.pingu.notifier.alertPayload(seed({ needsYou: true, questions: [sixLong()] }), 'x');
    const bytes = Buffer.byteLength(JSON.stringify(payload));
    assert.ok(bytes < 4096, `${bytes} bytes`);
    assert.equal(payload.q.title.length, 300);
    assert.equal(payload.q.options.length, 6);
    assert.ok(payload.q.options.every((o) => o.text.length === 200));
    assert.equal(payload.q.options[2].reason.length, 200);
    assert.ok(payload.q.options.filter((o) => 'reason' in o).length === 1);
    // Multi-byte text (4 bytes a character) is shrunk to fit rather than refused by APNs.
    const wide = card('Q9', '🐧'.repeat(300), { options: Array.from({ length: 6 }, (_, i) => ({ index: i, text: '🐧'.repeat(200), recommended: i === 0, reason: '🐧'.repeat(200) })) });
    const big = s.pingu.notifier.alertPayload(seed({ needsYou: true, questions: [wide] }), 'x');
    assert.ok(Buffer.byteLength(JSON.stringify(big)) < 4096);
    assert.equal(big.q.options.length, 6);
  });

  test('alarm threads keep their capitals and time-sensitive level, and carry the question too', () => {
    const thread = seed({ needsYou: true, title: '🚨 CUSTOMERS BROKEN: checkout', source: 'heartbeat', questions: [card('Q2', 'Roll back the release?')] });
    const payload = s.pingu.notifier.alertPayload(thread, 'x');
    assert.equal(payload.aps.alert.title, '🚨 CUSTOMERS BROKEN: CHECKOUT');
    assert.equal(payload.aps.alert.body, 'Q2: ROLL BACK THE RELEASE?');
    assert.equal(payload.aps['interruption-level'], 'time-sensitive');
    assert.equal(payload.q.id, 'Q2');
  });

  test('live state from the questions table: answered and snoozed questions are not open, in the push and in /api/watch', async () => {
    const future = new Date(Date.now() + 3_600_000).toISOString();
    const thread = seed({ needsYou: true, questions: [card('Q1', 'First?'), card('Q2', 'Second?'), card('Q3', 'Third?')] });
    const { store } = s.pingu;
    assert.ok(store.answerQuestion(thread.id, 'Q1', 'Yes, First?'));
    assert.ok(store.snoozeQuestion(thread.id, 'Q2', future));
    // meta.questions[].state is still 'open' as stored: only the overlay knows better.
    assert.deepEqual(store.db.prepare('SELECT meta FROM messages WHERE threadId = ? AND role = ?').all(thread.id, 'assistant').map((r) => JSON.parse(r.meta).questions.map((q) => q.state)), [['open', 'open', 'open']]);

    const payload = s.pingu.notifier.alertPayload(store.getThread(thread.id), 'x');
    assert.equal(payload.q.id, 'Q3', 'the push carries the one question still open');
    assert.equal(payload.qCount, 1);
    assert.equal(payload.aps.alert.body, 'Q3: Third?');

    const watch = (await s.api('GET', '/api/watch')).body.threads.find((x) => x.id === thread.id);
    assert.deepEqual(watch.questions.map((c) => [c.id, c.state, c.answer]), [['Q1', 'answered', 'Yes, First?'], ['Q2', 'snoozed', null], ['Q3', 'open', null]]);
    assert.equal(watch.questions[1].snoozeUntil, future);
    assert.ok(watch.questions[0].answeredAt, 'answered within 6 hours is listed');
    assert.deepEqual([watch.openQuestions, watch.short], [1, 'Third?']);

    // Everything answered or snoozed: no q in the push, (thread.openQuestions is 0).
    store.answerQuestion(thread.id, 'Q3', 'No, leave it');
    const none = s.pingu.notifier.alertPayload(store.getThread(thread.id), 'Preview text');
    assert.equal(none.aps.alert.body, 'Preview text');
    assert.ok(!('q' in none) && !('qCount' in none) && !('category' in none.aps));
    // An expired snooze reads as open again.
    store.db.prepare("UPDATE questions SET snoozeUntil = ? WHERE threadId = ? AND qid = 'Q2'").run(new Date(Date.now() - 1000).toISOString(), thread.id);
    assert.equal(s.pingu.notifier.alertPayload(store.getThread(thread.id), 'x').q.id, 'Q2');
  });

  test('the 4 KB guard is a hard guarantee: CJK, an alarm title, and the question dropped as a last resort', () => {
    const cjk = (n, c = '漢') => c.repeat(n);
    const hard = card('Q1', cjk(300), { options: Array.from({ length: 6 }, (_, i) => ({ index: i, text: cjk(200, '字'), recommended: i === 0, reason: cjk(200, '理') })) });
    const thread = seed({ needsYou: true, title: `🚨 CUSTOMERS BROKEN: ${cjk(900)}`, source: 'heartbeat', questions: [hard] });
    const alarm = s.pingu.notifier.alertPayload(thread, 'x');
    const bytes = Buffer.byteLength(JSON.stringify(alarm));
    assert.ok(bytes <= 4096, `${bytes} bytes`);
    assert.equal(alarm.q.id, 'Q1');
    assert.equal(alarm.bot, 'brief', 'the bot id survives the size guard');
    assert.equal(alarm.q.options.length, 6);
    assert.ok(alarm.aps.alert.title.startsWith('🚨 CUSTOMERS BROKEN') && alarm.aps.alert.title.endsWith('…'), 'the alarm title is shortened too');
    assert.ok(alarm.q.options.every((o) => !('reason' in o)));

    // Nothing left to shorten but the question: it goes, the alert stays.
    const payload = { aps: { alert: { title: 't', subtitle: 's', body: 'Q1: x' }, 'mutable-content': 1, category: 'pingu.q' }, threadId: 'x'.repeat(5000), bot: 'chief-of-staff', q: pushQ(), qCount: 1 };
    const fitted = fitPayload(payload);
    assert.ok(!('q' in fitted) && !('qCount' in fitted) && !('mutable-content' in fitted.aps) && !('category' in fitted.aps));
    assert.equal(fitted.aps.alert.body, 'Q1: x');
    assert.equal(fitted.bot, 'chief-of-staff');
    function pushQ() {
      return { id: 'Q1', title: 'x', options: [{ index: 0, text: 'a', recommended: false }, { index: 1, text: 'b', recommended: false }] };
    }
  });

  test('GET /api/watch: auth, membership, order and limits', async () => {
    const t = await startServer();
    try {
      const { store } = t.pingu;
      const make = (title, fields, questions) => {
        const thread = store.createThread({ bot: 'brief', title, model: 'm', effort: 'low', source: fields.source ?? 'steve', sessionId: `s-${title}`, parentThreadId: fields.parentThreadId ?? null });
        if (questions) addCards(store, thread.id, questions, { text: `${title} says hello. Second.`, body: '' });
        else store.addMessage({ threadId: thread.id, role: 'assistant', text: `${title} says hello. Second.` });
        return store.updateThread(thread.id, fields, { touch: true });
      };
      assert.equal((await t.api('GET', '/api/watch', null, { 'Tailscale-User-Login': 'eve@example.com' })).status, 403);
      assert.equal((await t.api('GET', '/api/watch')).status, 200);
      assert.deepEqual((await t.api('GET', '/api/watch')).body, { openQuestions: 0, threads: [], cos: [], questions: [] });

      make('quiet', {});
      const unread1 = make('unread1', { unread: true });
      const inboxQ = make('inboxQ', { needsYou: true, unread: true }, [card('Q11', 'Ship it?'), card('Q12', 'Tell Bob?')]);
      const inboxPlain = make('inboxPlain', { needsYou: true });
      const pinned = make('pinned', { needsYou: true, pinned: true });
      make('archived', { needsYou: true, archived: true });
      make('archivedUnread', { unread: true, archived: true });
      make('childUnread', { unread: true, parentThreadId: unread1.id, source: 'bot:brief' });
      const unread2 = make('unread2', { unread: true });

      const res = await t.api('GET', '/api/watch');
      assert.equal(res.status, 200);
      const ids = res.body.threads.map((x) => x.id);
      const inboxIds = (await t.api('GET', '/api/inbox')).body.map((x) => x.id);
      assert.equal(inboxIds[0], pinned.id, 'pinned first');
      assert.deepEqual(ids.slice(0, 3), inboxIds, 'the inbox first, in /api/inbox order');
      assert.deepEqual(ids.slice(3).sort(), [unread1.id, unread2.id].sort(), 'then unread top-level threads; no quiet, archived or child ones');
      assert.equal(ids.length, 5);
      assert.equal(res.body.openQuestions, 2);
      const q = res.body.threads.find((x) => x.id === inboxQ.id);
      assert.deepEqual(Object.keys(q), ['id', 'bot', 'botName', 'emoji', 'short', 'needsYou', 'unread', 'openQuestions', 'updatedAt', 'questions']);
      assert.deepEqual([q.bot, q.botName, q.emoji, q.short, q.needsYou, q.unread, q.openQuestions], ['brief', 'Brief', '🐧', 'Ship it?', true, true, 2]);
      assert.deepEqual(Object.keys(q.questions[0]), ['id', 'title', 'context', 'due', 'business', 'options', 'state', 'answer', 'answeredAt', 'snoozeUntil', 'closedAt']);
      assert.deepEqual(Object.keys(q.questions[0].options[0]), ['index', 'text', 'recommended', 'reason']);
      const plain = res.body.threads.find((x) => x.id === inboxPlain.id);
      assert.deepEqual([plain.short, plain.openQuestions, plain.questions], ['inboxPlain says hello.', 0, []]);

      // Questions: open and snoozed stay, answered only for 6 hours.
      const now = Date.now();
      const iso = (ms) => new Date(now + ms).toISOString();
      make('mixed', { needsYou: true }, [
        card('Q20', 'open'),
        card('Q21', 'snoozed', { state: 'snoozed', snoozeUntil: iso(3_600_000) }),
        card('Q22', 'fresh answer', { state: 'answered', answer: 'Yes', answeredAt: iso(-3_600_000) }),
        card('Q23', 'old answer', { state: 'answered', answer: 'No', answeredAt: iso(-7 * 3_600_000) }),
      ]);
      const mixed = (await t.api('GET', '/api/watch')).body.threads.find((x) => x.questions.some((c) => c.id === 'Q20'));
      assert.deepEqual(mixed.questions.map((c) => [c.id, c.state]), [['Q20', 'open'], ['Q21', 'snoozed'], ['Q22', 'answered']]);
      assert.equal(mixed.openQuestions, 1);
      assert.equal(mixed.short, 'open');
      assert.equal(mixed.questions[2].answer, 'Yes');

      // Limits: 10 unread beyond the inbox, 25 in all.
      for (let i = 0; i < 15; i++) make(`more-unread-${i}`, { unread: true });
      let list = (await t.api('GET', '/api/watch')).body.threads;
      assert.equal(list.length, 4 + 10, 'the 4 inbox threads plus at most 10 unread');
      assert.equal(list.filter((x) => !x.needsYou).length, 10);
      for (let i = 0; i < 30; i++) make(`more-inbox-${i}`, { needsYou: true });
      list = (await t.api('GET', '/api/watch')).body.threads;
      assert.equal(list.length, 25);
      assert.ok(list.every((x) => x.needsYou), 'a full inbox leaves no room for unread threads');
    } finally {
      await t.close();
    }
  });

  // Threads for the cos and questions tests: `minute` sets updatedAt by hand (an hour ago plus that many minutes), so the
  // order doesn't depend on the clock.
  const makeOn = (server, bot, title, minute, { questions, ephemeral = false, parentThreadId = null, source = 'steve', ...fields } = {}) => {
    const { store } = server.pingu;
    const thread = store.createThread({ bot, title, model: 'm', effort: 'low', source, sessionId: `s-${title}`, parentThreadId, ephemeral });
    if (questions) addCards(store, thread.id, questions, { text: `${title} says hello. Second.` });
    else store.addMessage({ threadId: thread.id, role: 'assistant', text: `${title} says hello. Second.` });
    return store.updateThread(thread.id, { ...fields, updatedAt: new Date(Date.now() - 3_600_000 + minute * 60_000).toISOString() });
  };

  test('GET /api/watch: cos is the Chief of Staff\'s newest top-level threads, without cards', async () => {
    const t = await startServer();
    try {
      const cos = Array.from({ length: 14 }, (_, i) =>
        makeOn(t, 'chief-of-staff', `cos-${i}`, i, i === 5 ? { needsYou: true, unread: true, questions: [card('Q1', 'Ship it?')] } : {}),
      );
      // Newer than all of them, but not for this list: another bot, and archived, ephemeral and child threads.
      makeOn(t, 'brief', 'other bot', 20);
      makeOn(t, 'chief-of-staff', 'archived', 21, { archived: true });
      makeOn(t, 'chief-of-staff', 'ephemeral', 22, { ephemeral: true });
      makeOn(t, 'chief-of-staff', 'child', 23, { parentThreadId: cos[13].id, source: 'bot:chief-of-staff' });

      const { cos: rows, threads } = (await t.api('GET', '/api/watch')).body;
      assert.deepEqual(rows.map((x) => x.id), cos.slice(2).reverse().map((x) => x.id), 'the 12 newest, newest first');
      for (const row of rows) {
        assert.deepEqual(Object.keys(row), ['id', 'bot', 'botName', 'emoji', 'short', 'needsYou', 'unread', 'openQuestions', 'updatedAt']);
        assert.deepEqual([row.bot, row.botName], ['chief-of-staff', 'Chief of Staff']);
      }
      // A thread in both lists has the same row, minus the cards.
      const { questions, ...inbox } = threads.find((x) => x.id === cos[5].id);
      assert.deepEqual(rows.find((x) => x.id === cos[5].id), inbox);
      assert.deepEqual([inbox.short, inbox.openQuestions, questions.length], ['Ship it?', 1, 1]);
      assert.equal(rows.find((x) => x.id === cos[6].id).short, 'cos-6 says hello.');
    } finally {
      await t.close();
    }
  });

  test('GET /api/watch: questions are the open items of GET /api/questions, at most 20; openQuestions counts them all', async () => {
    const t = await startServer();
    try {
      const future = new Date(Date.now() + 3_600_000).toISOString();
      const parent = makeOn(t, 'brief', 'parent', 0);
      makeOn(t, 'chief-of-staff', 'cos', 1, {
        needsYou: true,
        questions: [card('Q1', 'first'), card('Q2', 'answered', { state: 'answered', answer: 'Yes', answeredAt: new Date().toISOString() }), card('Q3', 'snoozed', { state: 'snoozed', snoozeUntil: future })],
      });
      makeOn(t, 'brief', 'brief', 2, { questions: [card('Q4', 'due first', { due: '2026-11-01' }), card('Q5', 'later')] });
      makeOn(t, 'brief', 'archived', 3, { archived: true, questions: [card('Q6', 'x')] });
      makeOn(t, 'brief', 'ephemeral', 4, { ephemeral: true, questions: [card('Q7', 'x')] });
      makeOn(t, 'brief', 'child', 5, { parentThreadId: parent.id, source: 'bot:brief', questions: [card('Q8', 'x')] });

      const openItems = async () => (await t.api('GET', '/api/questions')).body.questions.filter((item) => item.question.state === 'open');
      let body = (await t.api('GET', '/api/watch')).body;
      assert.equal((await t.api('GET', '/api/questions')).body.snoozed, 1, 'the snoozed one is in /api/questions');
      assert.deepEqual(body.questions, await openItems(), 'the same items, order and shape as /api/questions, without snoozed and answered ones');
      assert.deepEqual(body.questions.map((x) => x.question.id).sort(), ['Q1', 'Q4', 'Q5']);
      assert.equal(body.questions[0].question.id, 'Q4', 'due first');
      assert.deepEqual(Object.keys(body.questions[0]), ['threadId', 'threadTitle', 'bot', 'botName', 'emoji', 'messageId', 'askedAt', 'question']);
      assert.equal(body.openQuestions, 3);

      // 22 more in a thread the Inbox doesn't list: still counted, and the list stops at 20.
      makeOn(t, 'brief', 'bulk', 6, { questions: Array.from({ length: 22 }, (_, i) => card(`Q${10 + i}`, `bulk ${i}`)) });
      body = (await t.api('GET', '/api/watch')).body;
      assert.equal(body.openQuestions, 25);
      assert.equal(body.threads.reduce((sum, x) => sum + x.openQuestions, 0), 1, 'the listed threads hold only one of them: openQuestions is not their total');
      assert.equal(body.questions.length, 20);
      assert.deepEqual(body.questions, (await openItems()).slice(0, 20));
      assert.equal(body.questions[0].question.id, 'Q4');
    } finally {
      await t.close();
    }
  });

  test('short line of a plain thread comes from the latest assistant message; NO_REPLY gives the title', async () => {
    const t = await startServer();
    try {
      const { store } = t.pingu;
      const thread = store.createThread({ bot: 'brief', title: 'My title', model: 'm', effort: 'low', source: 'steve', sessionId: 'x' });
      store.addMessage({ threadId: thread.id, role: 'assistant', text: 'First reply.' });
      store.updateThread(thread.id, { needsYou: true });
      store.addMessage({ threadId: thread.id, role: 'assistant', text: '## Update\n\n**Deployed** the fix to [prod](http://x). Checked it.' });
      assert.equal((await t.api('GET', '/api/watch')).body.threads[0].short, 'Deployed the fix to prod.');
      store.addMessage({ threadId: thread.id, role: 'assistant', text: 'NO_REPLY' });
      assert.equal((await t.api('GET', '/api/watch')).body.threads[0].short, 'My title');
    } finally {
      await t.close();
    }
  });
});
