// Voice notes: attachments with a `voice` field are transcribed first; the bot's run starts once the transcript is in.
// The fake transcriber (fake-transcribe.mjs) reads its instructions from the "audio" file's text; GATE:<file>
// holds a transcription until the test opens the gate, so ordering checks never depend on timing.
import assert from 'node:assert/strict';
import { chmodSync, existsSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { request } from 'node:http';
import { tmpdir } from 'node:os';
import { basename, dirname, join } from 'node:path';
import { describe, mock, test } from 'node:test';
import { fileURLToPath } from 'node:url';
import { buildPrompt } from '../runner.mjs';
import { Store } from '../store.mjs';
import { Transcriber, formatDuration, parseVoice } from '../voice.mjs';
import { collectEvents, settled, startServer, waitFor } from './helpers.mjs';

const FAKE_TRANSCRIBE = join(dirname(fileURLToPath(import.meta.url)), 'fake-transcribe.mjs');
const FAKE_LEVEL = join(dirname(fileURLToPath(import.meta.url)), 'fake-level.mjs');
chmodSync(FAKE_TRANSCRIBE, 0o755);
chmodSync(FAKE_LEVEL, 0o755);
const TRANSCRIBE_LOG = join(mkdtempSync(join(tmpdir(), 'pingu-voice-')), 'transcribe.log');
process.env.FAKE_TRANSCRIBE_LOG = TRANSCRIBE_LOG;

async function withServer(config, fn) {
  const s = await startServer({ config: { transcribeCmd: FAKE_TRANSCRIBE, transcribeTimeoutMs: 10_000, ...config } });
  try {
    await fn(s);
  } finally {
    await s.close();
  }
}

const calls = (s) => {
  try {
    return s.calls(); // the log file appears with the first spawn
  } catch {
    return [];
  }
};
const starts = (s) => calls(s).filter((c) => c.event === 'start');
const received = (s, needle) => waitFor(() => calls(s).some((c) => c.event === 'received' && c.text.includes(needle)), { message: `claude to receive ${needle}` });
const note = (content, voice = { durationSec: 42 }) => ({ name: 'voice-note.m4a', mime: 'audio/mp4', dataBase64: Buffer.from(content).toString('base64'), voice });
const gateFile = (s, name = 'gate') => join(s.root, name);
const open = (file) => writeFileSync(file, 'open');
const tick = (ms) => new Promise((r) => setTimeout(r, ms));
const messageOf = (s, threadId, pick = (m) => m.role === 'user') => s.pingu.store.getMessages(threadId).filter(pick).at(-1);
const voiceOf = (message) => message.meta.attachments[0].voice;

describe('voice notes', () => {
  test('a voice-only thread starts its run only once the transcript is in, with the transcript and path in the prompt', async () => {
    await withServer({}, async (s) => {
      const events = await collectEvents(s.url);
      const gate = gateFile(s);
      const created = await s.api('POST', '/api/threads', { bot: 'brief', text: '', attachments: [note(`TEXT:please_book_the_dentist GATE:${gate}`, { durationSec: 42, levels: [0.1, 0.9] })] });
      assert.equal(created.status, 201);
      const id = created.body.id;
      assert.equal(created.body.title, 'Voice note');
      assert.equal(created.body.preview, '🎤 Voice note (0:42)');

      const waiting = messageOf(s, id);
      assert.equal(waiting.text, '');
      const att = waiting.meta.attachments[0];
      assert.equal(att.url, `/api/attachments/${id}/${att.path.split('/').pop()}`);
      assert.deepEqual(att.voice, { durationSec: 42, levels: [0.1, 0.9], status: 'transcribing' });
      await tick(250);
      assert.equal(starts(s).length, 0, 'no run while transcribing');

      open(gate);
      const { messages } = await settled(s, id);
      const done = voiceOf(messages.find((m) => m.role === 'user'));
      assert.equal(done.status, 'done');
      assert.equal(done.transcript, 'please book the dentist');
      assert.equal(messages.find((m) => m.role === 'user').text, '', 'the message text stays what Alex typed');
      assert.equal(starts(s).length, 1);
      assert.ok(starts(s)[0].prompt.includes(`[Voice note, 0:42] please book the dentist\n- ${att.path} (audio/mp4)`), starts(s)[0].prompt);

      await events.stop();
      const updated = events.events.filter((e) => e.type === 'message.updated');
      assert.equal(updated.length, 1);
      assert.equal(updated[0].data.id, waiting.id);
      assert.equal(voiceOf(updated[0].data).status, 'done');
    });
  });

  test('a chief-of-staff thread created from only a voice note is the owner\'s: source steve, the voice note on the first message, and a run that ends idle with a reply', async () => {
    await withServer({}, async (s) => {
      const statuses = [];
      s.pingu.bus.on('thread.updated', (t) => statuses.push([t.id, t.status]));
      const levels = [0.2, 0.8, 0.4];
      const created = await s.api('POST', '/api/threads', { bot: 'chief-of-staff', text: '', attachments: [note('TEXT:what_is_on_today DUR:8', { durationSec: 8, levels })] });
      assert.equal(created.status, 201);
      const id = created.body.id;
      assert.equal(created.body.bot, 'chief-of-staff');
      assert.equal(created.body.source, 'steve');

      const { thread, messages } = await settled(s, id);
      const first = messages.find((m) => m.role === 'user');
      assert.equal(first.text, '');
      assert.equal(first.meta.source, 'steve');
      assert.equal(first.meta.attachments.length, 1);
      assert.deepEqual(voiceOf(first), { durationSec: 8, levels, status: 'done', transcript: 'what is on today' });

      assert.equal(thread.source, 'steve');
      assert.equal(thread.status, 'idle');
      assert.ok(statuses.some(([threadId, status]) => threadId === id && status === 'running'), 'the thread went running');
      assert.equal(starts(s).length, 1);
      assert.match(starts(s)[0].prompt, /^\[Voice note, 0:08\] what is on today\n- \S+ \(audio\/mp4\)/);
      assert.equal(messages.filter((m) => m.role === 'assistant').at(-1).text, 'Hello world');
    });
  });

  test('typed text and a voice note are both kept, typed text first', async () => {
    await withServer({}, async (s) => {
      const created = await s.api('POST', '/api/threads', { bot: 'brief', text: 'SAY:ok END_SAY', attachments: [note('TEXT:and_the_second_part DUR:5', { durationSec: 5 })] });
      assert.equal(created.body.title, 'SAY:ok END_SAY');
      const { messages } = await settled(s, created.body.id);
      assert.equal(messages.find((m) => m.role === 'user').text, 'SAY:ok END_SAY');
      const { prompt } = starts(s)[0];
      assert.ok(prompt.startsWith('SAY:ok END_SAY\n\n[Voice note, 0:05] and the second part'), prompt);
    });
  });

  test('a failed transcription still starts the run, telling the bot', async () => {
    await withServer({}, async (s) => {
      const events = await collectEvents(s.url);
      const created = await s.api('POST', '/api/threads', { bot: 'brief', text: '', attachments: [note('FAIL', { durationSec: 7 })] });
      const { messages } = await settled(s, created.body.id);
      const failed = voiceOf(messages.find((m) => m.role === 'user'));
      assert.equal(failed.status, 'failed');
      assert.match(failed.error, /boom/);
      assert.equal(failed.transcript, undefined);
      assert.match(starts(s)[0].prompt, /^\[Voice note, 0:07, transcription failed: boom\]\n- \S+ \(audio\/mp4\)/);
      await events.stop();
      assert.equal(events.events.filter((e) => e.type === 'message.updated').length, 1);
    });
  });

  test('bad transcriber output and a timeout fail the note instead of hanging it', async () => {
    await withServer({ transcribeTimeoutMs: 300 }, async (s) => {
      const bad = await s.api('POST', '/api/threads', { bot: 'brief', text: '', attachments: [note('BADJSON')] });
      const slow = await s.api('POST', '/api/threads', { bot: 'brief', text: '', attachments: [note('SLEEP:5000')] });
      const first = voiceOf(messageOf(s, (await settled(s, bad.body.id)).thread.id));
      const second = voiceOf(messageOf(s, (await settled(s, slow.body.id)).thread.id));
      assert.match(first.error, /not the expected JSON/);
      assert.match(second.error, /timed out/);
      assert.equal(first.status, 'failed');
      assert.equal(second.status, 'failed');
    });
  });

  test('transcription is one job at a time, in order', async () => {
    await withServer({}, async (s) => {
      const a = await s.api('POST', '/api/threads', { bot: 'brief', text: '', attachments: [note('SLEEP:150')] });
      const b = await s.api('POST', '/api/threads', { bot: 'brief', text: '', attachments: [note('SLEEP:150')] });
      await settled(s, a.body.id);
      await settled(s, b.body.id);
      const marks = readFileSync(TRANSCRIBE_LOG, 'utf8').trim().split('\n').map((l) => l.split(' ')[0]).slice(-4);
      assert.deepEqual(marks, ['start', 'end', 'start', 'end']);
    });
  });

  test('a typed message sent after a voice note waits for it and runs after it', async () => {
    await withServer({}, async (s) => {
      const first = await s.api('POST', '/api/threads', { bot: 'brief', text: 'SAY:one' });
      const id = first.body.id;
      await settled(s, id);
      const gate = gateFile(s);
      await s.api('POST', `/api/threads/${id}/messages`, { text: '', attachments: [note(`TEXT:voice_first DUR:3 GATE:${gate}`, { durationSec: 3 })] });
      await s.api('POST', `/api/threads/${id}/messages`, { text: 'SAY:typed second' });
      await tick(250);
      assert.equal(starts(s).length, 1, 'neither message runs while the transcript is missing');
      assert.equal(s.pingu.store.hasPending(id), false);
      assert.deepEqual(s.pingu.store.pendingThreads(), []);

      open(gate);
      const { messages } = await settled(s, id);
      const prompts = calls(s).flatMap((c) => (c.event === 'turn' ? [c.prompt] : c.event === 'start' ? [c.prompt] : []));
      const voiceAt = prompts.findIndex((p) => p.includes('[Voice note, 0:03] voice first'));
      const typedAt = prompts.findIndex((p) => p.includes('SAY:typed second'));
      assert.ok(voiceAt >= 0 && typedAt >= voiceAt, `voice note first: ${JSON.stringify(prompts)}`);
      if (typedAt === voiceAt) assert.ok(prompts[voiceAt].indexOf('voice first') < prompts[voiceAt].indexOf('typed second'));
      assert.equal(messages.filter((m) => m.role === 'assistant').length >= 2, true);
    });
  });

  test('a voice note sent into a running thread goes in live only after its transcript', async () => {
    await withServer({}, async (s) => {
      const runGate = gateFile(s, 'run-gate');
      const transcribeGate = gateFile(s, 'transcribe-gate');
      const created = await s.api('POST', '/api/threads', { bot: 'brief', text: `GATE:${runGate} SAY:one` });
      const id = created.body.id;
      await waitFor(() => starts(s).length === 1, { message: 'claude to start' });
      await s.api('POST', `/api/threads/${id}/messages`, { text: '', attachments: [note(`TEXT:live_voice DUR:9 GATE:${transcribeGate}`, { durationSec: 9 })] });
      await tick(250);
      assert.ok(!calls(s).some((c) => c.event === 'received' && c.text.includes('Voice note')), 'not written to the process yet');
      assert.equal(s.pingu.store.getMessages(id).filter((m) => m.role === 'user').at(-1).meta.deliveredLive, undefined);

      open(transcribeGate);
      await received(s, '[Voice note, 0:09] live voice');
      open(runGate);
      const { messages } = await settled(s, id);
      assert.equal(starts(s).length, 1, 'same process');
      assert.equal(messages.filter((m) => m.role === 'user').at(-1).meta.deliveredLive, true);
      assert.equal(s.pingu.store.waitingTranscripts().length, 0);
    });
  });

  test('stopping a thread cancels a note still being transcribed', async () => {
    await withServer({}, async (s) => {
      const gate = gateFile(s);
      const created = await s.api('POST', '/api/threads', { bot: 'brief', text: '', attachments: [note(`GATE:${gate}`)] });
      await s.api('POST', `/api/threads/${created.body.id}/stop`);
      open(gate);
      await waitFor(() => voiceOf(messageOf(s, created.body.id)).status === 'done', { message: 'transcript' });
      await tick(150);
      assert.equal(starts(s).length, 0);
    });
  });

  test('after a restart a note still waiting for its transcript is transcribed and run', async () => {
    await withServer({}, async (s) => {
      const { store } = s.pingu;
      const thread = store.createThread({ bot: 'brief', title: 'Voice note', model: 'claude-sonnet-5-5', effort: 'low', source: 'steve', sessionId: crypto.randomUUID() });
      const path = join(s.root, 'left-behind.m4a');
      writeFileSync(path, 'TEXT:left_behind');
      const attachments = [{ name: 'voice-note.m4a', mime: 'audio/mp4', path, url: '/x', voice: { durationSec: 4, status: 'transcribing' } }];
      store.addMessage({ threadId: thread.id, role: 'user', text: '', meta: { source: 'steve', attachments }, pending: 'transcript' });
      s.pingu.runner.recover();
      await waitFor(() => starts(s).length === 1, { message: 'claude to start' });
      await settled(s, thread.id);
      assert.match(starts(s)[0].prompt, /\[Voice note, 0:42\] left behind/);
      assert.equal(voiceOf(messageOf(s, thread.id)).status, 'done');
    });
  });

  test('after a restart the voice-only thread still gets its title from the transcript', async () => {
    await withServer({ generateTitles: true }, async (s) => {
      const { store } = s.pingu;
      const thread = store.createThread({ bot: 'brief', title: 'Voice note', titleSource: 'auto', model: 'claude-sonnet-5-5', effort: 'low', source: 'steve', sessionId: crypto.randomUUID() });
      const path = join(s.root, 'left-behind.m4a');
      writeFileSync(path, 'RAW:TITLE_SAYS:Boiler_repair');
      const attachments = [{ name: 'voice-note.m4a', mime: 'audio/mp4', path, url: '/x', voice: { durationSec: 4, status: 'transcribing' } }];
      store.addMessage({ threadId: thread.id, role: 'user', text: '', meta: { source: 'steve', attachments }, pending: 'transcript' });
      s.pingu.runner.recover(); // the restart: the transcription starts again, and so must the title wait for it
      await settled(s, thread.id);
      await waitFor(() => store.getThread(thread.id).title === 'Boiler repair', { message: 'generated title' });
      assert.match(starts(s).find((c) => c.args.includes('claude-haiku-5-5')).prompt, /TITLE_SAYS:Boiler_repair/);
      // A thread whose title was set by hand is left alone.
      const named = store.createThread({ bot: 'brief', title: 'Mine', titleSource: 'renamed', model: 'claude-sonnet-5-5', effort: 'low', source: 'steve', sessionId: crypto.randomUUID() });
      store.addMessage({ threadId: named.id, role: 'user', text: '', meta: { source: 'steve', attachments }, pending: 'transcript' });
      const before = starts(s).filter((c) => c.args.includes('claude-haiku-5-5')).length;
      s.pingu.runner.recover();
      await settled(s, named.id);
      assert.equal(starts(s).filter((c) => c.args.includes('claude-haiku-5-5')).length, before);
    });
  });

  test('an audio file attached without a voice field is not transcribed', async () => {
    await withServer({}, async (s) => {
      const before = (() => {
        try {
          return readFileSync(TRANSCRIBE_LOG, 'utf8').length;
        } catch {
          return 0;
        }
      })();
      const { name, mime, dataBase64 } = note('TEXT:ignored');
      const created = await s.api('POST', '/api/threads', { bot: 'brief', text: 'SAY:fine', attachments: [{ name, mime, dataBase64 }] });
      const { messages } = await settled(s, created.body.id);
      const att = messages.find((m) => m.role === 'user').meta.attachments[0];
      assert.equal(att.voice, undefined);
      assert.ok(att.url.startsWith(`/api/attachments/${created.body.id}/`));
      assert.match(starts(s)[0].prompt, /Attachments \(saved on Pingu Box/);
      assert.equal(readFileSync(TRANSCRIBE_LOG, 'utf8').length, before);
    });
  });

  test('the Haiku title is made from the transcript of a voice-only thread', async () => {
    await withServer({ generateTitles: true }, async (s) => {
      const created = await s.api('POST', '/api/threads', { bot: 'brief', text: '', attachments: [note('RAW:TITLE_SAYS:Dentist_booking')] });
      assert.equal(created.body.title, 'Voice note');
      await settled(s, created.body.id);
      await waitFor(async () => (await s.api('GET', `/api/threads/${created.body.id}`)).body.thread.title === 'Dentist booking', { message: 'generated title' });
      const titleCall = starts(s).find((c) => c.args.includes('claude-haiku-5-5'));
      assert.match(titleCall.prompt, /TITLE_SAYS:Dentist_booking/);
    });
  });
});

describe('GET /api/attachments/:threadId/:file', () => {
  const rawGet = (s, path, headers = {}) =>
    new Promise((resolve, reject) => {
      const req = request({ host: '127.0.0.1', port: new URL(s.url).port, path, headers }, (res) => {
        const chunks = [];
        res.on('data', (c) => chunks.push(c));
        res.on('end', () => resolve({ status: res.statusCode, headers: res.headers, body: Buffer.concat(chunks) }));
      });
      req.on('error', reject);
      req.end();
    });

  test('serves the stored bytes with their mime, supports ranges and refuses anything else', async () => {
    await withServer({}, async (s) => {
      const created = await s.api('POST', '/api/threads', { bot: 'brief', text: 'SAY:hi', attachments: [note('0123456789')] });
      const id = created.body.id;
      const other = await s.api('POST', '/api/threads', { bot: 'brief', text: 'SAY:hi', attachments: [note('other')] });
      await settled(s, id);
      const { url } = messageOf(s, id).meta.attachments[0];

      const whole = await rawGet(s, url);
      assert.equal(whole.status, 200);
      assert.equal(whole.headers['content-type'], 'audio/mp4');
      assert.equal(whole.headers['content-length'], '10');
      assert.equal(whole.body.toString(), '0123456789');

      const part = await rawGet(s, url, { range: 'bytes=2-4' });
      assert.equal(part.status, 206);
      assert.equal(part.headers['content-range'], 'bytes 2-4/10');
      assert.equal(part.body.toString(), '234');
      assert.equal((await rawGet(s, url, { range: 'bytes=-3' })).body.toString(), '789');
      assert.equal((await rawGet(s, url, { range: 'bytes=50-' })).status, 416);

      const file = url.split('/').pop();
      const otherFile = messageOf(s, other.body.id).meta.attachments[0].url.split('/').pop();
      for (const bad of [`/api/attachments/${id}/..%2f..%2fbots.json`, `/api/attachments/${id}/%2e%2e`, `/api/attachments/${id}/${file}%00`, `/api/attachments/${id}/missing.m4a`, `/api/attachments/${id}/${otherFile}`, `/api/attachments/thr_nope/${file}`, `/api/attachments/${id}/..\\x`]) {
        assert.equal((await rawGet(s, bad)).status, 404, bad);
      }
      const proxied = await rawGet(s, url, { 'tailscale-user-login': 'stranger@example.com' });
      assert.equal(proxied.status, 403);
    });
  });
});

describe('voice helpers', () => {
  test('parseVoice keeps good levels, trims long ones and drops invalid ones', () => {
    assert.deepEqual(parseVoice({ durationSec: 12.5, levels: [0, 0.5, 2, -1] }), { durationSec: 12.5, levels: [0, 0.5, 1, 0] });
    assert.equal(parseVoice({ durationSec: 1, levels: Array(300).fill(0.5) }).levels.length, 120);
    assert.deepEqual(parseVoice({ durationSec: 3, levels: [0.1, 'x'] }), { durationSec: 3 });
    assert.deepEqual(parseVoice({ durationSec: 'soon', levels: 'no' }), { durationSec: 0 });
    assert.equal(parseVoice('yes'), undefined);
  });

  test('parseVoice keeps the watch diagnostics as a string, cut to 2000 characters, and leaves them out otherwise', () => {
    const diag = JSON.stringify({ dev: 'Watch7,1', cat: 'playAndRecord', db: { min: -52, max: -12 } });
    assert.deepEqual(parseVoice({ durationSec: 4, diag }), { durationSec: 4, diag });
    assert.equal(parseVoice({ durationSec: 4, diag: 'x'.repeat(5000) }).diag.length, 2000);
    assert.deepEqual(parseVoice({ durationSec: 4 }), { durationSec: 4 });
    assert.deepEqual(parseVoice({ durationSec: 4, diag: '' }), { durationSec: 4 });
    assert.deepEqual(parseVoice({ durationSec: 4, diag: { dev: 'Watch7,1' } }), { durationSec: 4 });
  });

  test('durations read m:ss and the bot prompt names failures and silence', () => {
    assert.equal(formatDuration(42.4), '0:42');
    assert.equal(formatDuration(75), '1:15');
    const att = (voice) => ({ meta: { attachments: [{ path: '/a.m4a', mime: 'audio/mp4', voice }] }, text: '' });
    assert.equal(buildPrompt(att({ durationSec: 3, status: 'done', transcript: '' })), '[Voice note, 0:03] (no speech heard)\n- /a.m4a (audio/mp4)');
    assert.equal(buildPrompt(att({ durationSec: 3, status: 'transcribing' })), '[Voice note, 0:03, transcription unavailable: no transcript]\n- /a.m4a (audio/mp4)');
  });
});

describe('transcriber warm-up', () => {
  test('POST /api/voice/warm starts the transcriber with --warm at most once per 30 s, and jobs get PINGU_ASR_AUTOSTART', async () => {
    const marker = join(mkdtempSync(join(tmpdir(), 'pingu-warm-')), 'warm.log');
    process.env.FAKE_TRANSCRIBE_WARM = marker;
    await withServer({}, async (s) => {
      const first = await s.api('POST', '/api/voice/warm');
      const second = await s.api('POST', '/api/voice/warm');
      assert.deepEqual([first.status, first.body, second.body], [200, { ok: true }, { ok: true }]);
      await waitFor(() => existsSync(marker), { message: 'warm marker' });
      await tick(150);
      assert.equal(readFileSync(marker, 'utf8'), 'warm autostart=1\n');

      const created = await s.api('POST', '/api/threads', { bot: 'brief', text: '', attachments: [note('TEXT:hi')] });
      await settled(s, created.body.id);
      assert.match(readFileSync(TRANSCRIBE_LOG, 'utf8').trim().split('\n').findLast((l) => l.startsWith('start')), /autostart=1$/);
      assert.equal((await s.api('POST', '/api/voice/warm', null, { 'tailscale-user-login': 'stranger@example.com' })).status, 403);
    });
  });
});

describe('held-back voice notes', () => {
  test('the drain does not start an empty run while a voice note is about to take the held reports', async () => {
    await withServer({}, async (s) => {
      const { store, runner } = s.pingu;
      const thread = store.createThread({ bot: 'chief-of-staff', title: 'CoS', model: 'claude-sonnet-5-5', effort: 'low', source: 'steve', sessionId: crypto.randomUUID() });
      store.addMessage({ threadId: thread.id, role: 'user', text: 'report', meta: { source: 'bot:brief' }, pending: 'held' });
      const attachments = [{ name: 'v.m4a', mime: 'audio/mp4', path: '/nowhere', voice: { durationSec: 1, status: 'transcribing' } }];
      store.addMessage({ threadId: thread.id, role: 'user', text: '', meta: { source: 'steve', attachments }, pending: 'transcript' });
      assert.deepEqual(runner.drain().threads, []);
      store.clearPending(thread.id);
      assert.equal(runner.drain().threads.length, 1);
    });
  });

  test('a voice note still transcribing moves behind a restart continuation with the other waiting messages', () => {
    const store = new Store(':memory:');
    const thread = store.createThread({ bot: 'brief', title: 't', model: 'm', effort: 'low', source: 'steve', sessionId: 'x' });
    const note = store.addMessage({ threadId: thread.id, role: 'user', text: '', pending: 'transcript' });
    const typed = store.addMessage({ threadId: thread.id, role: 'user', text: 'typed', pending: true });
    const cont = store.addMessage({ threadId: thread.id, role: 'user', text: 'continue', pending: true });
    store.moveWaitingToEnd(thread.id, cont.id);
    assert.deepEqual(store.getMessages(thread.id).map((m) => m.id), [cont.id, note.id, typed.id]);
    assert.equal(store.nextPending(thread.id).id, cont.id);
    store.releaseTranscript(note.id);
    store.takePending(cont.id);
    assert.equal(store.nextPending(thread.id).id, note.id);
    store.close();
  });
});

describe('the transcriber process', () => {
  const script = (body) => {
    const dir = mkdtempSync(join(tmpdir(), 'pingu-script-'));
    const file = join(dir, 'transcribe.sh');
    writeFileSync(file, `#!/bin/bash\n${body}\n`);
    chmodSync(file, 0o755);
    return file;
  };

  test('a timeout that is not a positive number falls back to the default and says so once', async () => {
    const logs = mock.method(console, 'log', () => {});
    try {
      const audio = join(mkdtempSync(join(tmpdir(), 'pingu-audio-')), 'a.m4a');
      writeFileSync(audio, 'TEXT:fine');
      for (const bad of [Number('ten'), 0, -5]) {
        const t = new Transcriber({ cmd: FAKE_TRANSCRIBE, timeoutMs: bad });
        assert.equal(t.timeoutMs, 120_000);
        assert.deepEqual(await t.run(audio), { text: 'fine', durationSec: 42.1 });
      }
      assert.equal(new Transcriber({ cmd: FAKE_TRANSCRIBE, timeoutMs: 5000 }).timeoutMs, 5000);
      assert.equal(logs.mock.calls.filter((c) => /not a positive number/.test(c.arguments.join(' '))).length, 3, 'one line per bad value, none for a good one');
    } finally {
      logs.mock.restore();
    }
  });

  test("a spawn that throws leaves no timeout timer behind", async () => {
    const timers = mock.method(globalThis, 'setTimeout');
    try {
      const t = new Transcriber({ cmd: 'bad\0command', timeoutMs: 7777 });
      await assert.rejects(t.run('/nonexistent.m4a'));
      assert.ok(!timers.mock.calls.some((c) => c.arguments[1] === 7777), 'no 7777 ms timer was started');
    } finally {
      timers.mock.restore();
    }
  });

  test('warm-up failures are logged once per streak, and again when it breaks after working', async () => {
    const logs = mock.method(console, 'log', () => {});
    try {
      const cmd = script('[ -f "$0.fail" ] && exit 1\nexit 0');
      const t = new Transcriber({ cmd, timeoutMs: 1000 });
      const failures = () => logs.mock.calls.filter((c) => /warm-up failed/.test(c.arguments.join(' '))).length;
      const warm = async (until) => {
        t.warmedAt = 0; // skip the 30 s spacing
        t.warm();
        await waitFor(until, { message: 'warm-up to finish' });
      };
      writeFileSync(`${cmd}.fail`, '');
      await warm(() => failures() === 1);
      await warm(() => t.warmFailed); // fails again: same streak
      await tick(200);
      assert.equal(failures(), 1);
      rmSync(`${cmd}.fail`);
      await warm(() => !t.warmFailed); // works: the streak is over
      writeFileSync(`${cmd}.fail`, '');
      await warm(() => failures() === 2);
    } finally {
      logs.mock.restore();
    }
  });

  // A bash wrapper that leaves a long-running child behind, like transcribe.sh around a Python model.
  const wrapper = () => {
    const dir = mkdtempSync(join(tmpdir(), 'pingu-wrapper-'));
    const script = join(dir, 'transcribe.sh');
    writeFileSync(script, '#!/bin/bash\nsleep 30 &\necho $! > "$1.pid"\nwait\n');
    chmodSync(script, 0o755);
    const audio = join(dir, 'a.m4a');
    writeFileSync(audio, 'x');
    const pid = () =>
      waitFor(
        () => {
          try {
            return Number(readFileSync(`${audio}.pid`, 'utf8')) || false;
          } catch {
            return false;
          }
        },
        { message: 'child pid' },
      );
    return { script, audio, pid };
  };
  const gone = (pid) =>
    waitFor(
      () => {
        try {
          process.kill(pid, 0);
          return false;
        } catch {
          return true;
        }
      },
      { message: `pid ${pid} to exit` },
    );

  test('a timeout kills the whole process group, not just the wrapper', async () => {
    const { script, audio, pid } = wrapper();
    const t = new Transcriber({ cmd: script, timeoutMs: 300 });
    await assert.rejects(t.run(audio), /timed out/);
    await gone(await pid());
  });

  test('deleting a thread drops its queued jobs and kills its running one; closing kills the rest', async () => {
    const { script, audio, pid } = wrapper();
    const t = new Transcriber({ cmd: script, timeoutMs: 30_000 });
    const running = t.run(audio, 'thr_a').catch((e) => e.message);
    const queued = t.run(audio, 'thr_a').catch((e) => e.message);
    const other = t.run(audio, 'thr_b').catch((e) => e.message);
    const first = await pid();
    t.cancel('thr_a');
    assert.equal(await running, 'cancelled');
    assert.equal(await queued, 'cancelled');
    await gone(first);
    // thr_b's job takes over; closing kills it too.
    const second = await waitFor(() => pid().then((p) => p !== first && p), { message: 'second child' });
    t.close();
    await gone(second);
    assert.equal(await other, 'cancelled');
  });
});

describe('voice levelling', () => {
  const logLength = () => (existsSync(TRANSCRIBE_LOG) ? readFileSync(TRANSCRIBE_LOG, 'utf8').length : 0);
  const marksSince = (from) => readFileSync(TRANSCRIBE_LOG, 'utf8').slice(from).trim().split('\n').filter(Boolean).map((l) => l.split(' ')[0]);
  const levelled = (config = {}) => ({ voiceLevelCmd: FAKE_LEVEL, ...config });
  const attachmentFor = async (s, content) => {
    const created = await s.api('POST', '/api/threads', { bot: 'brief', text: '', attachments: [note(content)] });
    const before = messageOf(s, created.body.id).meta.attachments[0];
    const { messages } = await settled(s, created.body.id);
    return { threadId: created.body.id, before, attachment: messages.find((m) => m.role === 'user').meta.attachments[0] };
  };
  const voiceFor = async (s, content) => (await attachmentFor(s, content)).attachment.voice;

  test('the level command runs before the transcriber and its numbers land on the voice note', async () => {
    await withServer(levelled(), async (s) => {
      const from = logLength();
      const voice = await voiceFor(s, 'LEVEL:-45.6:22.6 LOUDER:the_louder_copy');
      assert.equal(voice.status, 'done');
      assert.equal(voice.transcript, 'the louder copy', 'the transcriber saw the file the level command left');
      assert.equal(voice.lufs, -45.6);
      assert.equal(voice.gainDb, 22.6);
      assert.deepEqual(marksSince(from), ['level-start', 'level-end', 'start', 'end']);
    });
  });

  test('a levelled note points at the -lvl file, which is served, and the original stays as it was', async () => {
    await withServer(levelled(), async (s) => {
      const events = await collectEvents(s.url);
      const { threadId, before, attachment } = await attachmentFor(s, 'LEVEL:-45.6:22.6 LOUDER:the_louder_copy');
      assert.match(before.path, /-voice-note\.m4a$/);
      assert.equal(attachment.path, before.path.replace(/\.m4a$/, '-lvl.m4a'));
      assert.equal(attachment.url, `/api/attachments/${threadId}/${basename(attachment.path)}`);
      assert.notEqual(attachment.url, before.url);
      assert.equal(readFileSync(before.path, 'utf8'), 'LEVEL:-45.6:22.6 LOUDER:the_louder_copy', 'the original is untouched');
      assert.equal(readFileSync(attachment.path, 'utf8'), 'TEXT:the_louder_copy');
      assert.equal(attachment.mime, before.mime);

      const served = await fetch(s.url + attachment.url);
      assert.equal(served.status, 200);
      assert.equal(await served.text(), 'TEXT:the_louder_copy');

      await events.stop();
      const updated = events.events.filter((e) => e.type === 'message.updated');
      assert.equal(updated.length, 1);
      assert.equal(updated[0].data.meta.attachments[0].url, attachment.url, 'apps learn the new url from the existing event');

      await s.api('DELETE', `/api/threads/${threadId}`);
      assert.equal(existsSync(attachment.path), false, 'deleted with the thread');
      assert.equal(existsSync(before.path), false);
    });
  });

  test('a note that was loud enough reports gainDb 0 and keeps its path and url', async () => {
    await withServer(levelled(), async (s) => {
      const { before, attachment } = await attachmentFor(s, 'LEVEL:-23.7:0 TEXT:loud_already');
      const { voice } = attachment;
      assert.equal(voice.transcript, 'loud already');
      assert.equal(voice.lufs, -23.7);
      assert.equal(voice.gainDb, 0);
      assert.equal(attachment.path, before.path);
      assert.equal(attachment.url, before.url);
      assert.equal(existsSync(before.path.replace(/\.m4a$/, '-lvl.m4a')), false);
    });
  });

  test('a note whose voice already has gainDb is not levelled again after a restart', async () => {
    await withServer(levelled(), async (s) => {
      const { store } = s.pingu;
      const thread = store.createThread({ bot: 'brief', title: 'Voice note', model: 'claude-sonnet-5-5', effort: 'low', source: 'steve', sessionId: crypto.randomUUID() });
      const path = join(s.root, 'already-levelled-lvl.m4a');
      writeFileSync(path, 'TEXT:already_loud LEVEL:-40:17 LOUDER:must_not_run');
      const attachments = [{ name: 'voice-note.m4a', mime: 'audio/mp4', path, url: '/x', voice: { durationSec: 4, status: 'transcribing', lufs: -40, gainDb: 17 } }];
      store.addMessage({ threadId: thread.id, role: 'user', text: '', meta: { source: 'steve', attachments }, pending: 'transcript' });
      const from = logLength();
      s.pingu.runner.recover();
      await waitFor(() => starts(s).length === 1, { message: 'claude to start' });
      await settled(s, thread.id);
      const done = messageOf(s, thread.id).meta.attachments[0];
      assert.equal(done.voice.transcript, 'already loud');
      assert.equal(done.path, path);
      assert.equal(done.url, '/x');
      assert.deepEqual(marksSince(from), ['start', 'end']);
    });
  });

  test('a level command that fails, gives bad output or is missing still lets the note be transcribed, without level fields', async () => {
    const logs = mock.method(console, 'log', () => {});
    try {
      for (const [config, content] of [
        [levelled(), 'LEVELERR TEXT:still_heard'],
        [levelled(), 'LEVELBAD TEXT:still_heard'],
        [{ voiceLevelCmd: join(tmpdir(), 'no-such-level-command') }, 'TEXT:still_heard'],
      ]) {
        await withServer(config, async (s) => {
          const { before, attachment } = await attachmentFor(s, content);
          const { voice } = attachment;
          assert.equal(attachment.path, before.path);
          assert.equal(attachment.url, before.url);
          assert.equal(voice.status, 'done');
          assert.equal(voice.transcript, 'still heard');
          assert.equal('lufs' in voice, false);
          assert.equal('gainDb' in voice, false);
        });
      }
      const said = logs.mock.calls.map((c) => c.arguments.join(' ')).filter((l) => /voice level failed/.test(l));
      assert.equal(said.length, 3);
    } finally {
      logs.mock.restore();
    }
  });

  test('an empty level command turns levelling off', async () => {
    await withServer(levelled({ voiceLevelCmd: '' }), async (s) => {
      const from = logLength();
      const voice = await voiceFor(s, 'LEVEL:-45.6:22.6 LOUDER:changed TEXT:untouched');
      assert.equal(voice.transcript, 'untouched');
      assert.equal('gainDb' in voice, false);
      assert.deepEqual(marksSince(from), ['start', 'end']);
    });
  });

  test('level and transcribe jobs never overlap, across notes', async () => {
    await withServer(levelled(), async (s) => {
      const from = logLength();
      const a = await s.api('POST', '/api/threads', { bot: 'brief', text: '', attachments: [note('LEVEL:-40:17 SLEEP:120')] });
      const b = await s.api('POST', '/api/threads', { bot: 'brief', text: '', attachments: [note('LEVEL:-41:18 SLEEP:120')] });
      await settled(s, a.body.id);
      await settled(s, b.body.id);
      const marks = marksSince(from).map((m) => m.replace('level-', ''));
      assert.equal(marks.length, 8);
      assert.deepEqual(marks, ['start', 'end', 'start', 'end', 'start', 'end', 'start', 'end']);
    });
  });

  test('the level command has its own timeout', async () => {
    const audio = join(mkdtempSync(join(tmpdir(), 'pingu-audio-')), 'a.m4a');
    writeFileSync(audio, 'SLEEP:5000');
    const t = new Transcriber({ cmd: FAKE_TRANSCRIBE, timeoutMs: 10_000, levelCmd: FAKE_LEVEL, levelTimeoutMs: 300 });
    await assert.rejects(t.level(audio, `${audio}-lvl.m4a`), /timed out/);
    writeFileSync(audio, 'LEVEL:-50:25');
    assert.deepEqual(await t.level(audio, `${audio}-lvl.m4a`), { lufs: -50, gainDb: 25 });
  });
});
