// POST /api/threads/:id/questions/:qid/answer takes any of option, text and one voice note (server 1.20.0).
import assert from 'node:assert/strict';
import { chmodSync, writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { after, before, describe, test } from 'node:test';
import { fileURLToPath } from 'node:url';
import { settled, startServer } from './helpers.mjs';

const FAKE_TRANSCRIBE = join(dirname(fileURLToPath(import.meta.url)), 'fake-transcribe.mjs');
chmodSync(FAKE_TRANSCRIBE, 0o755);

const FENCE = '```';
const block = (q) => `${FENCE}question\n${JSON.stringify(q)}\n${FENCE}`;
const card = (id) => ({ id, title: `Title of ${id}?`, options: [{ text: `Yes ${id}`, recommended: true, reason: 'It fits.' }, { text: `No ${id}` }] });
const note = (content, voice = { durationSec: 5 }) => ({ name: 'voice-note.m4a', mime: 'audio/mp4', dataBase64: Buffer.from(content).toString('base64'), voice });
const DASH = ' — ';

describe('answer endpoint: option, words and a voice note', () => {
  let s;
  before(async () => {
    s = await startServer({ config: { transcribeCmd: FAKE_TRANSCRIBE, transcribeTimeoutMs: 10_000 } });
  });
  after(() => s.close());

  const get = async (id) => (await s.api('GET', `/api/threads/${id}`)).body;
  const answer = (id, qid, body) => s.api('POST', `/api/threads/${id}/questions/${encodeURIComponent(qid)}/answer`, body);
  // A thread with one open card (fake claude replies with exactly the block).
  const ask = async (qid) => {
    const created = await s.api('POST', '/api/threads', { bot: 'brief', text: `SAY:${block(card(qid))}END_SAY`, title: `Cards ${qid}` });
    await settled(s, created.body.id);
    return created.body.id;
  };
  const cardOf = async (id, qid) => (await get(id)).messages.find((m) => m.meta.questions)?.meta.questions.find((q) => q.id === qid);
  const userMessages = async (id) => (await get(id)).messages.filter((m) => m.role === 'user');
  const prompts = (id) => s.calls().filter((c) => c.event === 'start' && c.env.PINGU_THREAD_ID === id).map((c) => c.prompt);

  test('option and words: "<qid>: <option> — <words>", the card answer is the same line, the words are trimmed', async () => {
    const id = await ask('Q1');
    const res = await answer(id, 'Q1', { option: 0, text: '  go ahead, but copy Bob in\n' });
    assert.equal(res.status, 201);
    assert.equal(res.body.text, `Q1: Yes Q1${DASH}go ahead, but copy Bob in`);
    assert.equal(res.body.meta.answers, 'Q1');
    assert.equal(res.body.meta.source, 'steve');
    const q = await cardOf(id, 'Q1');
    assert.deepEqual([q.state, q.answer], ['answered', `Yes Q1${DASH}go ahead, but copy Bob in`]);
    await settled(s, id);
    assert.equal(prompts(id).at(-1), `Q1: Yes Q1${DASH}go ahead, but copy Bob in`);
  });

  test('option alone and words alone are unchanged; a blank text next to an option is no text', async () => {
    const a = await ask('Q2');
    const optionOnly = await answer(a, 'Q2', { option: 1 });
    assert.equal(optionOnly.status, 201);
    assert.equal(optionOnly.body.text, 'Q2: No Q2');
    assert.equal((await cardOf(a, 'Q2')).answer, 'No Q2');

    const b = await ask('Q3');
    const wordsOnly = await answer(b, 'Q3', { text: ' Do it tomorrow instead ' });
    assert.equal(wordsOnly.status, 201);
    assert.equal(wordsOnly.body.text, 'Q3: Do it tomorrow instead');
    assert.equal((await cardOf(b, 'Q3')).answer, 'Do it tomorrow instead');

    const c = await ask('Q4');
    const blankNextToOption = await answer(c, 'Q4', { option: 0, text: '   ' });
    assert.equal(blankNextToOption.status, 201);
    assert.equal(blankNextToOption.body.text, 'Q4: Yes Q4');
    assert.equal((await cardOf(c, 'Q4')).answer, 'Yes Q4');
  });

  test('an option and a voice note: the text is the option, the note follows it and is transcribed; the card is answered at once', async () => {
    const id = await ask('Q5');
    const gate = join(s.root, 'gate-q5');
    const startsBefore = prompts(id).length;
    const res = await answer(id, 'Q5', { option: 0, attachments: [note(`TEXT:and_please_cc_the_team DUR:5 GATE:${gate}`)] });
    assert.equal(res.status, 201);
    assert.equal(res.body.text, 'Q5: Yes Q5');
    assert.equal(res.body.meta.answers, 'Q5');
    assert.equal(res.body.meta.attachments.length, 1);
    assert.equal(res.body.meta.attachments[0].voice.status, 'transcribing');
    assert.deepEqual([(await cardOf(id, 'Q5')).state, (await cardOf(id, 'Q5')).answer], ['answered', 'Yes Q5 + voice note']);
    await new Promise((r) => setTimeout(r, 300));
    assert.equal(prompts(id).length, startsBefore, 'held: no run while the note is being transcribed');
    writeFileSync(gate, 'open');
    await settled(s, id);
    const [user] = (await userMessages(id)).slice(-1);
    assert.deepEqual([user.meta.attachments[0].voice.status, user.meta.attachments[0].voice.transcript], ['done', 'and please cc the team']);
    assert.ok(prompts(id).at(-1).startsWith('Q5: Yes Q5\n\n[Voice note, 0:05] and please cc the team'), prompts(id).at(-1));
  });

  test('a voice note alone: "<qid>: (voice note)" and the answer "Voice note"', async () => {
    const id = await ask('Q6');
    const res = await answer(id, 'Q6', { attachments: [note('TEXT:just_do_the_second_one DUR:7', { durationSec: 7 })] });
    assert.equal(res.status, 201);
    assert.equal(res.body.text, 'Q6: (voice note)');
    assert.deepEqual([(await cardOf(id, 'Q6')).state, (await cardOf(id, 'Q6')).answer], ['answered', 'Voice note']);
    await settled(s, id);
    assert.ok(prompts(id).at(-1).startsWith('Q6: (voice note)\n\n[Voice note, 0:07] just do the second one'), prompts(id).at(-1));
  });

  test('option, words and a voice note together', async () => {
    const id = await ask('Q7');
    const res = await answer(id, 'Q7', { option: 1, text: 'not before Monday', attachments: [note('TEXT:thanks DUR:3', { durationSec: 3 })] });
    assert.equal(res.status, 201);
    assert.equal(res.body.text, `Q7: No Q7${DASH}not before Monday`);
    assert.equal((await cardOf(id, 'Q7')).answer, `No Q7${DASH}not before Monday + voice note`);
    await settled(s, id);
    assert.ok(prompts(id).at(-1).startsWith(`Q7: No Q7${DASH}not before Monday\n\n[Voice note, 0:03] thanks`), prompts(id).at(-1));
  });

  test('words and a voice note with no option', async () => {
    const id = await ask('Q8');
    const res = await answer(id, 'Q8', { text: 'see the note', attachments: [note('TEXT:details DUR:2', { durationSec: 2 })] });
    assert.equal(res.status, 201);
    assert.equal(res.body.text, 'Q8: see the note');
    assert.equal((await cardOf(id, 'Q8')).answer, 'see the note + voice note');
    await settled(s, id);
  });

  test('bad bodies are 400 and leave the card open: nothing usable, blank text only, a non-voice or second attachment, a broken one', async () => {
    const id = await ask('Q9');
    const stored = async () => (await get(id)).messages.length;
    const before = await stored();
    const plainFile = { name: 'notes.txt', mime: 'text/plain', dataBase64: Buffer.from('hello').toString('base64') };
    const bad = [
      {},
      { text: '   ' },
      { text: '' },
      { attachments: [] },
      { text: 5 },
      { option: 2 },
      { option: '0' },
      { option: 0, text: 5 },
      { attachments: [plainFile] },
      { option: 0, attachments: [plainFile] },
      { text: 'words', attachments: [plainFile] },
      { option: 0, attachments: [note('a'), note('b')] },
      { option: 0, attachments: 'voice' },
      { option: 0, attachments: [{ name: 'v.m4a', mime: 'audio/mp4', voice: { durationSec: 3 } }] },
    ];
    for (const body of bad) assert.equal((await answer(id, 'Q9', body)).status, 400, JSON.stringify(body).slice(0, 80));
    assert.equal((await cardOf(id, 'Q9')).state, 'open');
    assert.equal(await stored(), before, 'no message was stored');
    assert.equal((await get(id)).thread.openQuestions, 1);
    assert.equal((await answer(id, 'Q9', { option: 0, text: 'x' })).status, 201, 'option and text together are fine now');
    assert.equal((await answer(id, 'Q9', { option: 0, text: 'x' })).status, 409, 'and a second answer is still 409');
  });

  test('a "Q…:" line inside the words answers that other card too, as the bot will read it', async () => {
    const created = await s.api('POST', '/api/threads', { bot: 'brief', text: `SAY:${block(card('Q30'))}\n\n${block(card('Q31'))}END_SAY`, title: 'Two cards' });
    await settled(s, created.body.id);
    const id = created.body.id;
    const res = await answer(id, 'Q30', { option: 0, text: 'ok\nQ31: No, leave it' });
    assert.equal(res.status, 201);
    const first = await cardOf(id, 'Q30');
    assert.equal(first.state, 'answered');
    assert.ok(first.answer.startsWith(`Yes Q30${DASH}ok`), first.answer);
    const other = await cardOf(id, 'Q31');
    assert.deepEqual([other.state, other.answer], ['answered', 'No, leave it']);
    assert.equal((await get(id)).thread.openQuestions, 0);
  });
});
