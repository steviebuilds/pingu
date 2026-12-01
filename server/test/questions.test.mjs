// Question cards: ```question blocks in a reply become stored questions with answer and snooze state.
import assert from 'node:assert/strict';
import { execFile } from 'node:child_process';
import { mkdtempSync, utimesSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { after, before, describe, test } from 'node:test';
import { fileURLToPath } from 'node:url';
import { answerLines, formatDue, hasQuestionBlock, parseQuestions } from '../questions.mjs';
import { isUrgentReport, processReply } from '../runner.mjs';
import { collectEvents, settled, startServer, waitFor } from './helpers.mjs';

const PINGU_SEND = fileURLToPath(new URL('../../bin/pingu-send', import.meta.url));

const FENCE = '```';
const block = (q) => `${FENCE}question\n${typeof q === 'string' ? q : JSON.stringify(q)}\n${FENCE}`;
const card = (id, extra = {}) => ({ id, title: `Title of ${id}?`, options: [{ text: `Yes ${id}`, recommended: true, reason: 'It fits.' }, { text: `No ${id}` }], ...extra });
const BUSINESS_DIR = mkdtempSync(join(tmpdir(), 'pingu-businesses-'));
writeFileSync(join(BUSINESS_DIR, 'businesses.json'), JSON.stringify({ northwind: 'Northwind Bakery', robotics: 'Acme Robotics' }));
const WHERE = { dataDir: BUSINESS_DIR, tz: 'Europe/Lisbon' };
const parse = (text) => parseQuestions(text, { quiet: true, where: WHERE });

describe('parsing', () => {
  test('a valid block becomes a question, the fallback and a body without the block', () => {
    const q = card('Q71', { title: 'Move the print run to Friday?', context: 'The printer needs an answer by midday.', due: '2031-06-05T17:00:00+01:00', business: 'northwind' });
    const r = parse(`Morning.\n\n${block(q)}\n\nBack to you.`);
    assert.equal(r.questions.length, 1);
    assert.deepEqual(r.questions[0], {
      id: 'Q71',
      title: 'Move the print run to Friday?',
      context: 'The printer needs an answer by midday.',
      due: '2031-06-05T17:00:00+01:00',
      business: 'northwind',
      options: [
        { index: 0, text: 'Yes Q71', recommended: true, reason: 'It fits.' },
        { index: 1, text: 'No Q71', recommended: false, reason: null },
      ],
      state: 'open',
      answer: null,
      answeredAt: null,
      snoozeUntil: null,
      closedAt: null,
    });
    assert.equal(
      r.text,
      'Morning.\n\n**Q71 · Move the print run to Friday?**\nDue Thu 5 Jun 17:00 · Northwind Bakery\nThe printer needs an answer by midday.\n- **Yes Q71** (recommended: It fits.)\n- No Q71\n\nBack to you.',
    );
    assert.equal(r.body, 'Morning.\n\nBack to you.');
  });

  test('the fallback leaves out the due/business line when neither is set, and shows a date-only due', () => {
    assert.equal(parse(block(card('Q1'))).text, '**Q1 · Title of Q1?**\n- **Yes Q1** (recommended: It fits.)\n- No Q1');
    assert.equal(parse(block(card('Q2', { due: '2026-11-06', business: 'robotics' }))).text.split('\n')[1], 'Due Fri 6 Nov · Acme Robotics');
    assert.equal(parse(block(card('Q3', { business: 'somebody-new' }))).text.split('\n')[1], 'somebody-new');
    assert.equal(parse(block(card('Q4', { options: [{ text: 'A', recommended: true }, 'B'] }))).text.split('\n').at(-2), '- **A** (recommended)');
  });

  test('times are shown in PINGU_TZ, then UTC', () => {
    const was = { PINGU_TZ: process.env.PINGU_TZ, PINGU_DATA_DIR: process.env.PINGU_DATA_DIR };
    const dataDir = mkdtempSync(join(tmpdir(), 'pingu-tz-'));
    try {
      process.env.PINGU_DATA_DIR = dataDir;
      delete process.env.PINGU_TZ;
      assert.equal(formatDue('2031-06-05T17:00:00+01:00'), 'Thu 5 Jun 16:00', 'nothing set: UTC');
      process.env.PINGU_TZ = 'Europe/Lisbon';
      assert.equal(formatDue('2031-06-05T17:00:00+01:00'), 'Thu 5 Jun 17:00', 'PINGU_TZ from the environment');
      process.env.PINGU_TZ = 'Not/AZone';
      assert.equal(formatDue('2031-06-05T17:00:00+01:00'), 'Thu 5 Jun 16:00', 'an unusable zone falls back to UTC');
      assert.equal(formatDue('2031-06-05T17:00:00+01:00', 'Europe/Athens'), 'Thu 5 Jun 19:00', 'a zone passed in beats the environment');
      delete process.env.PINGU_TZ;
      writeFileSync(join(dataDir, 'pingu.env'), 'PINGU_TZ=Europe/Lisbon\n');
      assert.equal(formatDue('2031-06-05T17:00:00+01:00'), 'Thu 5 Jun 17:00', 'pingu.env is read too');
    } finally {
      for (const [key, value] of Object.entries(was)) {
        if (value === undefined) delete process.env[key];
        else process.env[key] = value;
      }
    }
  });

  test('business labels come from businesses.json in the data dir; no file or an unknown id shows the id', () => {
    const dataDir = mkdtempSync(join(tmpdir(), 'pingu-biz-'));
    const label = (business) => parseQuestions(block(card('Q1', { business })), { quiet: true, where: { dataDir, tz: 'UTC' } }).text.split('\n')[1];
    assert.equal(label('robotics'), 'robotics', 'no businesses.json: the raw id');
    writeFileSync(join(dataDir, 'businesses.json'), JSON.stringify({ _note: 'x', robotics: 'Acme Robotics', acme: 'Acme Ltd' }));
    assert.equal(label('robotics'), 'Acme Robotics');
    assert.equal(label('ACME'), 'Acme Ltd', 'ids match in lower case');
    assert.equal(label('somebody-new'), 'somebody-new', 'unknown id: shown as written');
    assert.equal(label('_note'), '_note', 'underscore keys are notes, not labels');
    writeFileSync(join(dataDir, 'businesses.json'), '{ not json');
    assert.equal(label('robotics'), 'robotics', 'unreadable file: the raw id');
    writeFileSync(join(dataDir, 'businesses.json'), JSON.stringify({ robotics: 'Acme Robotics (live)' }));
    utimesSync(join(dataDir, 'businesses.json'), new Date(), new Date(Date.now() + 5000));
    assert.equal(label('robotics'), 'Acme Robotics (live)', 'edits show on the next card without a restart');
  });


  test('several blocks keep their order; an invalid one stays in the text unchanged', () => {
    const bad = block('{"id": "Q9", "title": "Only one option", "options": ["Yes"]}');
    const r = parse(`One.\n\n${block(card('Q1'))}\n\nTwo.\n${bad}\n${block(card('Q?2'))}\n${block('{not json')}\nEnd.`);
    assert.deepEqual(r.questions.map((q) => q.id), ['Q1', 'Q?2']);
    assert.ok(r.text.includes(`${bad}\n`), 'the invalid block is unchanged');
    assert.ok(r.text.includes(`${FENCE}question\n{not json\n${FENCE}`));
    assert.ok(!r.text.includes('"id":"Q1"'));
    assert.ok(r.body.includes(bad), 'only valid blocks are taken out of the body');
    assert.ok(!r.body.includes('Title of Q1'));
  });

  test('nothing valid: the text is returned as it was', () => {
    const text = `Hello\n\n${block('{"id": "Q1", "title": "x"}')}\n\n${block('{"id": "q1", "title": "x", "options": ["a", "b"]}')}`;
    assert.deepEqual(parse(text), { text, body: null, questions: [] });
    assert.deepEqual(parse('No blocks here.'), { text: 'No blocks here.', body: null, questions: [] });
  });

  test('validation: ids, titles, options, due, recommended', () => {
    const one = (q) => parse(block(q)).questions[0];
    assert.equal(one({ ...card('Q12345') }).id, 'Q12345');
    assert.equal(one({ ...card('Q123456') }), undefined, 'ids have at most five digits');
    assert.equal(one({ ...card('Q1'), title: '  ' }), undefined);
    assert.equal(one({ ...card('Q1'), options: ['Only one'] }), undefined);
    assert.equal(one({ ...card('Q1'), title: 'x'.repeat(400) }).title.length, 300);
    assert.equal(one({ ...card('Q1'), extra: 1 }).extra, undefined, 'extra keys are ignored');
    assert.deepEqual(one({ ...card('Q1'), options: ['A', { text: '' }, { text: 'B' }, 7] }).options.map((o) => o.text), ['A', 'B']);
    assert.equal(one({ ...card('Q1'), options: Array.from({ length: 9 }, (_, i) => `Option ${i}`) }).options.length, 6);
    // due: kept as written when it parses, dropped (the question stays) when it doesn't
    assert.equal(one({ ...card('Q1'), due: '2026-11-06' }).due, '2026-11-06');
    assert.equal(one({ ...card('Q1'), due: 'next Tuesday' }).due, null);
    assert.equal(one({ ...card('Q1'), due: '2026-11-05T17:00:00' }).due, null, 'a time without an offset is dropped');
    assert.equal(one({ ...card('Q1'), due: '2026-13-45' }).due, null);
    // At most one recommended option, the first; the reason only on that one.
    const two = one({ ...card('Q1'), options: [{ text: 'A' }, { text: 'B', recommended: true, reason: 'Best.' }, { text: 'C', recommended: true, reason: 'Also.' }] });
    assert.deepEqual(two.options.map((o) => [o.index, o.recommended, o.reason]), [[0, false, null], [1, true, 'Best.'], [2, false, null]]);
  });

  test('fences inside another code block, and tilde fences, are handled as markdown does', () => {
    const quoted = `${'````'}\n${block(card('Q1'))}\n${'````'}`;
    assert.equal(parse(quoted).questions.length, 0, 'a question block quoted inside a larger fence is not asked');
    const tilde = parse(`~~~question\n${JSON.stringify(card('Q1'))}\n~~~`);
    assert.equal(tilde.questions.length, 1);
    assert.equal(parse(`${FENCE}question\n${JSON.stringify(card('Q1'))}`).questions.length, 0, 'a fence that never closes is left alone');
  });

  test('typed answer lines, the stored fallback header and urgent reports', () => {
    assert.deepEqual(answerLines('Thanks.\nQ71: yes please\n**Q?3** - hold it\n  q7. later\nQ1\nQ2:'), [
      { qid: 'Q71', answer: 'yes please' },
      { qid: 'Q?3', answer: 'hold it' },
      { qid: 'Q7', answer: 'later' },
    ]);
    const asked = parse(block(card('Q5'))).text;
    assert.ok(hasQuestionBlock(asked));
    assert.ok(hasQuestionBlock(block(card('Q5'))));
    assert.ok(!hasQuestionBlock(block('{"id": "Q5"}')));
    assert.ok(!hasQuestionBlock('A **bold** line'));
    assert.equal(isUrgentReport(`Done.\n\n${block(card('Q?1'))}`), true);
    assert.equal(isUrgentReport(`Done.\n\n${block(card('Q71'))}`), true, 'any question card counts, not only Q?n');
    assert.equal(isUrgentReport(`Done.\n\n${block('{"id": "Q1"}')}`), true, 'an invalid block was still meant as a question');
    assert.deepEqual(answerLines('**Q71:** yes, send it'), [{ qid: 'Q71', answer: 'yes, send it' }]);
    assert.deepEqual(answerLines('Q71: *not now*'), [{ qid: 'Q71', answer: '*not now*' }]);
  });

  test('a repeated id in one reply stays as written', () => {
    const r = parse(`${block(card('Q9'))}\n\n${block(card('Q9', { title: 'Again?' }))}`);
    assert.deepEqual(r.questions.map((q) => q.title), ['Title of Q9?']);
    assert.ok(r.text.includes('"Again?"'));
  });

  test('CRLF replies parse, and every field is one line', () => {
    const r = parse(`Hi.\n\n${block(card('Q8', { title: 'Two\nlines?', context: 'One\n\ntwo.' }))}`.replace(/\n/g, '\r\n'));
    assert.equal(r.questions.length, 1);
    assert.equal(r.questions[0].title, 'Two lines?');
    assert.equal(r.questions[0].context, 'One two.');
    assert.equal(r.text.split('\n')[2], '**Q8 · Two lines?**');
  });

  test('over-long fields are cut at whole characters, never half an emoji', () => {
    const title = `${'a'.repeat(299)}😀 and more`;
    const option = `${'b'.repeat(199)}👍🏽 yes`;
    const [q] = parse(block(card('Q9', { title, options: [{ text: option, recommended: true }, { text: 'No' }] }))).questions;
    assert.equal(q.title, 'a'.repeat(299));
    assert.equal(q.options[0].text, 'b'.repeat(199));
    assert.ok(q.title.isWellFormed() && q.options[0].text.isWellFormed());
    const [lone] = parse(block(JSON.stringify(card('Q10')).replace('Title of Q10?', 'Broken \\ud83d?'))).questions;
    assert.ok(lone.title.isWellFormed());
  });

  test('processReply: questions flag the thread, NEEDS_OWNER is stripped, plain replies are unchanged', () => {
    const r = processReply(`Hello.\n\n${block(card('Q1'))}\n\nNEEDS_OWNER`);
    assert.equal(r.needsYou, true);
    assert.equal(r.flaggedBy, 'NEEDS_OWNER');
    assert.equal(r.questions.length, 1);
    assert.ok(!r.text.includes('NEEDS_OWNER') && !r.body.includes('NEEDS_OWNER'));
    assert.ok(r.raw.endsWith('NEEDS_OWNER'), 'the raw reply keeps the line for the report to a parent');
    assert.ok(r.raw.includes('**Q1 · Title of Q1?**'));
    const plain = processReply(block(card('Q1')));
    assert.deepEqual([plain.needsYou, plain.flaggedBy, plain.body], [true, 'questions', '']);
    assert.deepEqual(processReply('Done.\n\nNEEDS_OWNER\n'), { text: 'Done.', needsYou: true, noReply: false, flaggedBy: 'NEEDS_OWNER' });
  });
});

describe('question cards on the server', () => {
  let s;
  const get = async (id) => (await s.api('GET', `/api/threads/${id}`)).body;
  const cardsOf = (message) => message.meta.questions;
  const lastAssistant = (messages) => messages.filter((m) => m.role === 'assistant').at(-1);
  const answer = (id, qid, body) => s.api('POST', `/api/threads/${id}/questions/${encodeURIComponent(qid)}/answer`, body);
  const snooze = (id, qid, until) => s.api('POST', `/api/threads/${id}/questions/${encodeURIComponent(qid)}/snooze`, { until });
  const inHours = (h) => new Date(Date.now() + h * 3600_000).toISOString();

  // A thread whose first reply is exactly `reply` (fake claude: SAY: ... END_SAY).
  const ask = async (reply, title = 'Cards') => {
    const created = await s.api('POST', '/api/threads', { bot: 'brief', text: `SAY:${reply}END_SAY`, title });
    const id = created.body.id;
    await settled(s, id);
    return id;
  };

  before(async () => {
    s = await startServer();
  });
  after(() => s.close());

  test('3 valid blocks and 1 invalid: stored questions, fallbacks, needsYou and openQuestions', async () => {
    const invalid = block('{"id": "Q4", "title": "Missing its options"}');
    const reply = `Morning.\n\n${block(card('Q71', { business: 'northwind' }))}\n\nProse between.\n\n${block(card('Q72'))}\n${block(card('Q73'))}\n\n${invalid}\n\nThat is all.`;
    const id = await ask(reply);
    const { thread, messages } = await get(id);
    const message = lastAssistant(messages);

    assert.deepEqual(cardsOf(message).map((q) => q.id), ['Q71', 'Q72', 'Q73']);
    for (const q of cardsOf(message)) {
      assert.deepEqual(q.options.map((o) => o.index), [0, 1]);
      assert.equal(q.state, 'open');
    }
    assert.ok(!/"id": ?"Q2[45]\d"/.test(message.meta.body) && !message.meta.body.includes('Title of Q'), 'no valid block is left in the body');
    assert.equal(message.meta.body, `Morning.\n\nProse between.\n\n${invalid}\n\nThat is all.`);
    assert.equal((message.text.match(/^\*\*Q\d+ · /gm) ?? []).length, 3, 'three fallbacks');
    assert.ok(message.text.includes(`${invalid}\n`), 'the invalid block is unchanged in the text');
    assert.ok(!message.text.includes('"id": "Q71"') && !message.text.includes('"id":"Q71"'));
    assert.equal(message.meta.flaggedBy, 'questions');
    assert.deepEqual([thread.needsYou, thread.openQuestions, thread.unread], [true, 3, true]);
    assert.equal(thread.preview.startsWith('Morning. **Q71 · Title of Q71?**'), true, 'the preview reads the fallback');
    const listed = (await s.api('GET', '/api/threads')).body.find((t) => t.id === id);
    assert.equal(listed.openQuestions, 3);
    assert.ok((await s.api('GET', '/api/inbox')).body.some((t) => t.id === id && t.openQuestions === 3));
  });

  test('answering by option: the reply is stored as Alex, the run is queued, state changes and message.updated is sent', async () => {
    const id = await ask(`${block(card('Q71'))}\n${block(card('Q72'))}\n${block(card('Q73'))}`);
    const stream = await collectEvents(s.url);
    try {
      const res = await answer(id, 'Q72', { option: 1 });
      assert.equal(res.status, 201);
      assert.equal(res.body.role, 'user');
      assert.equal(res.body.text, 'Q72: No Q72');
      assert.deepEqual(res.body.meta, { source: 'steve', answers: 'Q72' });
      let { thread, messages } = await get(id);
      assert.deepEqual([thread.needsYou, thread.openQuestions], [true, 2], 'two of three are still waiting');
      const states = Object.fromEntries(cardsOf(messages.find((m) => m.meta.questions)).map((q) => [q.id, q]));
      assert.equal(states.Q72.state, 'answered');
      assert.equal(states.Q72.answer, 'No Q72');
      assert.ok(Date.parse(states.Q72.answeredAt) <= Date.now());
      assert.equal(states.Q71.state, 'open');

      await waitFor(() => stream.events.some((e) => e.type === 'message.updated' && e.data.meta.questions?.some((q) => q.id === 'Q72' && q.state === 'answered')), { message: 'message.updated' });
      await settled(s, id);
      assert.match(s.calls().filter((c) => c.event === 'start' && c.env.PINGU_THREAD_ID === id).at(-1).prompt, /^Q72: No Q72$/);
      ({ thread } = await get(id));
      assert.deepEqual([thread.needsYou, thread.openQuestions], [true, 2], "the bot's reply does not drop the thread out of the Inbox while questions are open");

      assert.equal((await answer(id, 'Q72', { option: 0 })).status, 409, 'already answered');
      assert.equal((await answer(id, 'Q71', { text: 'Do it tomorrow instead' })).status, 201);
      await settled(s, id);
      ({ thread, messages } = await get(id));
      assert.equal(cardsOf(messages.find((m) => m.meta.questions)).find((q) => q.id === 'Q71').answer, 'Do it tomorrow instead');
      assert.equal(thread.openQuestions, 1);
    } finally {
      await stream.stop();
    }
  });

  test('answer and snooze endpoints check their input', async () => {
    const id = await ask(`${block(card('Q?7'))}\n${block(card('Q8'))}`);
    const status = async (p) => (await p).status;
    assert.equal(await status(answer(id, 'Q99', { option: 0 })), 404);
    assert.equal(await status(answer(id, 'nonsense', { option: 0 })), 404);
    assert.equal(await status(answer('thr_missing', 'Q8', { option: 0 })), 404);
    assert.equal(await status(answer(id, 'Q8', {})), 400);
    assert.equal(await status(answer(id, 'Q8', { option: 2 })), 400);
    assert.equal(await status(answer(id, 'Q8', { option: -1 })), 400);
    assert.equal(await status(answer(id, 'Q8', { option: '1' })), 400);
    assert.equal(await status(answer(id, 'Q8', { text: '   ' })), 400);
    assert.equal(await status(snooze(id, 'Q99', inHours(1))), 404);
    assert.equal(await status(s.api('POST', `/api/threads/${id}/questions/Q8/snooze`, {})), 400, 'until is required');
    assert.equal(await status(snooze(id, 'Q8', 'tomorrow')), 400);
    assert.equal(await status(snooze(id, 'Q8', '2026-11-05T17:00:00')), 400, 'an offset is required');
    assert.equal(await status(snooze(id, 'Q8', new Date(Date.now() - 1000).toISOString())), 400, 'in the past');
    assert.equal(await status(snooze(id, 'Q8', inHours(61 * 24))), 400, 'more than 60 days ahead');
    assert.equal(await status(snooze(id, 'Q8', inHours(59 * 24))), 200);
    assert.equal((await get(id)).thread.openQuestions, 1);

    // The provisional id is URL-encoded in the path.
    const res = await answer(id, 'Q?7', { option: 0 });
    assert.equal(res.status, 201);
    assert.equal(res.body.text, 'Q?7: Yes Q?7');
    await settled(s, id);
    assert.equal(await status(snooze(id, 'Q?7', inHours(1))), 409, 'an answered question cannot be snoozed');
    assert.equal(await status(snooze(id, 'Q?7', null)), 409);
  });

  test('snoozing every open question clears needsYou; until null brings them back', async () => {
    const id = await ask(`${block(card('Q1'))}\n${block(card('Q2'))}\n${block(card('Q3'))}`);
    assert.equal((await answer(id, 'Q1', { option: 0 })).status, 201);
    await settled(s, id);
    assert.deepEqual([(await get(id)).thread.needsYou, (await get(id)).thread.openQuestions], [true, 2]);

    const stream = await collectEvents(s.url);
    try {
      const first = await snooze(id, 'Q2', inHours(5));
      assert.equal(first.status, 200);
      assert.deepEqual([first.body.thread.needsYou, first.body.thread.openQuestions], [true, 1]);
      const second = await snooze(id, 'Q3', inHours(30));
      assert.deepEqual([second.body.thread.needsYou, second.body.thread.openQuestions], [false, 0], 'nothing is waiting for Alex any more');
      assert.ok(!(await s.api('GET', '/api/inbox')).body.some((t) => t.id === id));
      const cards = Object.fromEntries(cardsOf((await get(id)).messages.find((m) => m.meta.questions)).map((q) => [q.id, q]));
      assert.equal(cards.Q2.state, 'snoozed');
      assert.equal(cards.Q2.snoozeUntil, new Date(cards.Q2.snoozeUntil).toISOString());
      assert.ok(stream.events.some((e) => e.type === 'message.updated' && e.data.meta.questions?.some((q) => q.id === 'Q3' && q.state === 'snoozed')));
      assert.ok(stream.events.some((e) => e.type === 'thread.updated' && e.data.id === id && e.data.openQuestions === 0 && e.data.needsYou === false));

      const back = await snooze(id, 'Q2', null);
      assert.deepEqual([back.body.thread.needsYou, back.body.thread.openQuestions], [true, 1], 'bringing one back puts the thread in the Inbox again');
      assert.equal(cardsOf((await get(id)).messages.find((m) => m.meta.questions)).find((q) => q.id === 'Q2').state, 'open');
    } finally {
      await stream.stop();
    }
  });

  test('a snooze that runs out flags the thread and sends thread.updated, with no run and no new message', async () => {
    const id = await ask(block(card('Q1')));
    const stream = await collectEvents(s.url);
    try {
      assert.equal((await snooze(id, 'Q1', new Date(Date.now() + 1200).toISOString())).status, 200);
      assert.deepEqual([(await get(id)).thread.needsYou, (await get(id)).thread.openQuestions], [false, 0]);
      const count = (await get(id)).messages.length;
      await waitFor(async () => (await get(id)).thread.openQuestions === 1, { message: 'the snooze to run out' });
      const { thread, messages } = await get(id);
      assert.equal(thread.needsYou, true);
      assert.equal(messages.length, count);
      assert.equal(cardsOf(messages.find((m) => m.meta.questions))[0].state, 'open');
      assert.equal(cardsOf(messages.find((m) => m.meta.questions))[0].snoozeUntil, null);
      await waitFor(() => stream.events.some((e) => e.type === 'thread.updated' && e.data.id === id && e.data.needsYou === true), { message: 'thread.updated' });
      assert.ok(stream.events.some((e) => e.type === 'message.updated' && e.data.meta.questions?.[0].state === 'open'));
    } finally {
      await stream.stop();
    }
  });

  test('typed "Q71: ..." lines answer open and snoozed questions in the thread, and nothing else', async () => {
    const id = await ask(`${block(card('Q71'))}\n${block(card('Q72'))}\n${block(card('Q73'))}`);
    assert.equal((await snooze(id, 'Q73', inHours(3))).status, 200);
    const stream = await collectEvents(s.url);
    try {
      const sent = await s.api('POST', `/api/threads/${id}/messages`, { text: 'Thanks both.\nQ71: yes, go ahead\n**q73** - later is fine\nQ777: nobody asked this\n' });
      assert.equal(sent.status, 201);
      assert.deepEqual(sent.body.meta, { source: 'steve' }, 'no extra message and no answers marker');
      const { thread, messages } = await get(id);
      const cards = Object.fromEntries(cardsOf(messages.find((m) => m.meta.questions)).map((q) => [q.id, q]));
      assert.deepEqual([cards.Q71.state, cards.Q71.answer], ['answered', 'yes, go ahead']);
      assert.deepEqual([cards.Q73.state, cards.Q73.answer], ['answered', 'later is fine']);
      assert.equal(cards.Q72.state, 'open');
      assert.deepEqual([thread.needsYou, thread.openQuestions], [true, 1]);
      assert.equal(messages.filter((m) => m.role === 'user').length, 2, 'the first message and this one');
      await waitFor(() => stream.events.filter((e) => e.type === 'message.updated').length >= 1, { message: 'message.updated' });
      await settled(s, id);
    } finally {
      await stream.stop();
    }
  });

  test('a question asked again after it was answered is open again, and every card shares the state', async () => {
    const id = await ask(block(card('Q71')));
    assert.equal((await answer(id, 'Q71', { option: 0 })).status, 201);
    await settled(s, id);
    assert.equal((await get(id)).thread.openQuestions, 0);

    const stream = await collectEvents(s.url);
    try {
      await s.api('POST', `/api/threads/${id}/messages`, { text: `SAY:Not quite.\n\n${block(card('Q71', { title: 'Asking again' }))}END_SAY` });
      await settled(s, id);
      const { thread, messages } = await get(id);
      const withCards = messages.filter((m) => m.meta.questions);
      assert.equal(withCards.length, 2);
      assert.deepEqual(withCards.map((m) => m.meta.questions[0].state), ['open', 'open'], 'the older card is open again too');
      assert.equal(withCards[1].meta.questions[0].title, 'Asking again');
      assert.deepEqual([thread.needsYou, thread.openQuestions], [true, 1]);
      assert.ok(stream.events.some((e) => e.type === 'message.updated' && e.data.id === withCards[0].id && e.data.meta.questions[0].state === 'open'));
      // Answering once answers both cards.
      assert.equal((await answer(id, 'Q71', { option: 1 })).status, 201);
      await settled(s, id);
      const after = (await get(id)).messages.filter((m) => m.meta.questions);
      assert.deepEqual(after.map((m) => m.meta.questions[0].state), ['answered', 'answered']);
    } finally {
      await stream.stop();
    }
  });

  test("a free reply clears needsYou even with cards open; a snoozed question asked again is open again", async () => {
    const id = await ask(`${block(card('Q74'))}\n${block(card('Q75'))}`);
    await s.api('POST', `/api/threads/${id}/messages`, { text: 'SAY:Noted.' });
    await settled(s, id);
    const { thread } = await get(id);
    assert.deepEqual([thread.needsYou, thread.openQuestions], [false, 2], 'a reply in their own words leaves the Inbox');

    assert.equal((await snooze(id, 'Q75', inHours(5))).status, 200);
    await s.api('POST', `/api/threads/${id}/messages`, { text: `SAY:Changed.\n\n${block(card('Q75', { title: 'Asking again' }))}END_SAY` });
    await settled(s, id);
    const again = await get(id);
    assert.deepEqual(again.messages.filter((m) => m.meta.questions).map((m) => m.meta.questions.at(-1).state), ['open', 'open']);
    assert.deepEqual([again.thread.needsYou, again.thread.openQuestions], [true, 2]);
  });

  test('deleting the thread drops its question state', async () => {
    const id = await ask(block(card('Q1')));
    assert.equal(s.pingu.store.questionState(id, 'Q1').state, 'open');
    assert.equal((await s.api('DELETE', `/api/threads/${id}`)).status, 204);
    assert.equal(s.pingu.store.questionState(id, 'Q1'), undefined);
  });
});

describe('question cards in a child thread', () => {
  let s;
  const sendFrom = (parentId, callerBot, args, input) =>
    new Promise((resolve) => {
      const env = { ...process.env, PINGU_URL: s.url, PINGU_THREAD_ID: parentId, PINGU_BOT: callerBot };
      const child = execFile(PINGU_SEND, args, { env }, (error, stdout) => resolve({ code: error?.code ?? 0, stdout: stdout.trim() }));
      child.stdin.end(input);
    });
  const starts = (id) => s.calls().filter((c) => c.event === 'start' && c.env.PINGU_THREAD_ID === id);

  before(async () => {
    s = await startServer({ config: { batchReportBots: ['chief-of-staff'] } });
  });
  after(() => s.close());

  test("a child's report with a question block starts the parent now, carries the fallback, and never flags Alex", async () => {
    const created = await s.api('POST', '/api/runs', { bot: 'chief-of-staff', text: 'SAY:On it', title: 'CoS', source: 'heartbeat' });
    const parent = created.body.threadId;
    await settled(s, parent);
    // Routine reports are held for the hourly drain ...
    const routine = await sendFrom(parent, 'chief-of-staff', ['acme-lead', '--title', 'Routine'], 'SAY:All quiet.');
    await settled(s, routine.stdout);
    await waitFor(() => s.pingu.store.heldCount(parent) === 1, { message: 'held report' });
    const before = starts(parent).length;
    // ... but one with a question card is not.
    const sent = await sendFrom(parent, 'chief-of-staff', ['acme-lead', '--title', 'Asks'], `SAY:Need a call.\n\n${block(card('Q?1', { title: 'Send the quote?' }))}END_SAY`);
    const childId = sent.stdout;
    const child = await settled(s, childId);
    assert.deepEqual([child.thread.needsYou, child.thread.unread], [false, false], 'a child never flags Alex');
    assert.ok(!child.messages.some((m) => m.meta.questions), 'a child keeps the fallback text, not cards');
    assert.equal(child.thread.openQuestions, 0);
    assert.match(child.messages.at(-1).text, /\*\*Q\?1 · Send the quote\?\*\*/);
    await waitFor(() => starts(parent).length === before + 1, { message: 'parent run' });
    await settled(s, parent);
    const prompt = starts(parent).at(-1).prompt;
    assert.match(prompt, /held for batching:[\s\S]*All quiet\.[\s\S]*Report from Acme Lead \(Asks\)/);
    assert.match(prompt, /\*\*Q\?1 · Send the quote\?\*\*\n- \*\*Yes Q\?1\*\* \(recommended: It fits\.\)\n- No Q\?1/);
    assert.ok(!prompt.includes(`${FENCE}question`), 'the report carries the fallback, not the block');
    assert.equal(s.pingu.store.heldCount(parent), 0);
  });

});
