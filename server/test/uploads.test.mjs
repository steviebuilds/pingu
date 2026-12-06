import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { createHash, randomBytes } from 'node:crypto';
import { chmodSync, existsSync, mkdtempSync, readFileSync, readdirSync, rmSync, statSync, utimesSync, writeFileSync } from 'node:fs';
import { request } from 'node:http';
import { PassThrough } from 'node:stream';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { after, describe, test } from 'node:test';
import { buildPrompt } from '../runner.mjs';
import { Uploads } from '../uploads.mjs';
import { probeVideo } from '../video.mjs';
import { settled, startServer, waitFor } from './helpers.mjs';

const CHUNK = 8 * 1024 * 1024;
const sha = (bytes) => createHash('sha256').update(bytes).digest('hex');

const haveFfmpeg = (() => {
  try {
    execFileSync('ffprobe', ['-version'], { stdio: 'ignore' });
    execFileSync('ffmpeg', ['-version'], { stdio: 'ignore' });
    return true;
  } catch {
    return false;
  }
})();

const clipDir = mkdtempSync(join(tmpdir(), 'pingu-clip-'));
const clip = join(clipDir, 'clip.mp4');
if (haveFfmpeg) {
  execFileSync('ffmpeg', ['-v', 'error', '-f', 'lavfi', '-i', 'testsrc=size=320x240:rate=10', '-f', 'lavfi', '-i', 'sine=frequency=440', '-t', '3', '-c:v', 'libx264', '-pix_fmt', 'yuv420p', '-c:a', 'aac', '-shortest', clip]);
}

after(() => rmSync(clipDir, { recursive: true, force: true }));

async function withServer(fn, overrides = {}) {
  const s = await startServer({ ...overrides, config: { minFreeDiskBytes: 0, ...overrides.config } });
  try {
    await fn(s);
  } finally {
    await s.close();
  }
}

const create = (s, fields) => s.api('POST', '/api/uploads', fields);
const put = async (s, id, offset, bytes, headers = {}) => {
  const res = await fetch(`${s.url}/api/uploads/${id}`, { method: 'PUT', headers: { 'content-type': 'application/octet-stream', 'upload-offset': String(offset), ...headers }, body: bytes });
  const text = await res.text();
  return { status: res.status, body: text ? JSON.parse(text) : null };
};
const putAll = async (s, id, bytes) => {
  let offset = 0;
  while (offset < bytes.length) {
    const end = Math.min(offset + CHUNK, bytes.length);
    const res = await put(s, id, offset, bytes.subarray(offset, end));
    assert.equal(res.status, 200);
    assert.equal(res.body.received, end);
    offset = end;
  }
};
const newUpload = async (s, bytes, extra = {}) => {
  const res = await create(s, { name: 'big.bin', mime: 'application/octet-stream', size: bytes.length, ...extra });
  assert.equal(res.status, 201);
  return res.body;
};

describe('chunked uploads', () => {
  test('create, resume, send: the stored file is byte-identical and the upload is spent', async () => {
    await withServer(async (s) => {
      const bytes = randomBytes(2 * CHUNK + 12345);
      const made = await create(s, { name: 'IMG 1.MOV', mime: 'video/quicktime', size: bytes.length, sha256: sha(bytes) });
      assert.equal(made.status, 201);
      assert.deepEqual({ ...made.body, id: 'x' }, { id: 'x', name: 'IMG 1.MOV', mime: 'video/quicktime', size: bytes.length, received: 0, chunkBytes: CHUNK });
      const { id } = made.body;

      assert.equal((await put(s, id, 0, bytes.subarray(0, CHUNK))).body.received, CHUNK);
      const wrong = await put(s, id, 100, bytes.subarray(CHUNK, 2 * CHUNK));
      assert.equal(wrong.status, 409);
      assert.deepEqual(wrong.body, { id, size: bytes.length, received: CHUNK, error: 'wrong offset' });
      const status = await s.api('GET', `/api/uploads/${id}`);
      assert.deepEqual(status.body, { id, name: 'IMG 1.MOV', mime: 'video/quicktime', size: bytes.length, received: CHUNK });
      assert.equal((await put(s, id, CHUNK, bytes.subarray(CHUNK, 2 * CHUNK))).body.received, 2 * CHUNK);
      assert.deepEqual((await put(s, id, 2 * CHUNK, bytes.subarray(2 * CHUNK))).body, { id, size: bytes.length, received: bytes.length });

      const sent = await s.api('POST', '/api/threads', { bot: 'brief', text: 'Here it is', attachments: [{ uploadId: id }] });
      assert.equal(sent.status, 201);
      const { messages } = await settled(s, sent.body.id);
      const file = messages[0].meta.attachments[0];
      assert.equal(file.name, 'IMG 1.MOV');
      assert.equal(file.mime, 'video/quicktime');
      assert.equal(file.size, bytes.length);
      assert.equal(file.sha256, sha(bytes));
      assert.ok(file.path.startsWith(join(s.stateDir, 'attachments', sent.body.id)));
      assert.equal(sha(readFileSync(file.path)), sha(bytes));
      assert.equal(file.url, `/api/attachments/${sent.body.id}/${file.path.split('/').pop()}`);

      assert.equal((await s.api('GET', `/api/uploads/${id}`)).status, 404);
      assert.deepEqual(readdirSync(join(s.stateDir, 'uploads')), []);
      const again = await s.api('POST', `/api/threads/${sent.body.id}/messages`, { text: 'again', attachments: [{ uploadId: id }] });
      assert.equal(again.status, 404);
      assert.equal((await put(s, id, 0, Buffer.from('x'))).status, 404);
    });
  });

  test('uploads work in follow-up messages and for the name and mime override', async () => {
    await withServer(async (s) => {
      const first = await s.api('POST', '/api/threads', { bot: 'brief', text: 'hi' });
      await settled(s, first.body.id);
      const bytes = Buffer.from('some pdf bytes');
      const up = await newUpload(s, bytes);
      await putAll(s, up.id, bytes);
      const sent = await s.api('POST', `/api/threads/${first.body.id}/messages`, { text: 'doc', attachments: [{ uploadId: up.id, name: 'report.pdf', mime: 'application/pdf' }] });
      assert.equal(sent.status, 201);
      const file = sent.body.meta.attachments[0];
      assert.equal(file.name, 'report.pdf');
      assert.equal(file.mime, 'application/pdf');
      assert.match(file.path, /-0-report\.pdf$/);
      assert.equal(readFileSync(file.path, 'utf8'), 'some pdf bytes');
      assert.equal(file.video, undefined);
    });
  });

  test('a chunk over 8 MiB is rejected with 413 and nothing is stored', async () => {
    await withServer(async (s) => {
      const bytes = Buffer.alloc(CHUNK + 1, 7);
      const up = await newUpload(s, bytes);
      const res = await put(s, up.id, 0, bytes);
      assert.equal(res.status, 413);
      assert.equal((await s.api('GET', `/api/uploads/${up.id}`)).body.received, 0);
      assert.equal(statSync(join(s.stateDir, 'uploads', `${up.id}.part`)).size, 0);
      assert.equal((await put(s, up.id, 0, bytes.subarray(0, CHUNK))).status, 200);
    });
  });

  test('a chunk that would pass the size is 400, a bad offset header is 400, an empty chunk is 400', async () => {
    await withServer(async (s) => {
      const up = await newUpload(s, Buffer.alloc(10));
      assert.equal((await put(s, up.id, 0, Buffer.alloc(11))).status, 400);
      assert.equal((await put(s, up.id, 'abc', Buffer.alloc(5))).status, 400);
      assert.equal((await put(s, up.id, 0, Buffer.alloc(0))).status, 400);
      assert.equal((await s.api('GET', `/api/uploads/${up.id}`)).body.received, 0);
      assert.equal((await put(s, up.id, 0, Buffer.alloc(10))).body.received, 10);
    });
  });

  test('sending an incomplete upload is 409 with what is missing, and the upload stays usable', async () => {
    await withServer(async (s) => {
      const bytes = randomBytes(1000);
      const up = await newUpload(s, bytes);
      await put(s, up.id, 0, bytes.subarray(0, 400));
      const sent = await s.api('POST', '/api/threads', { bot: 'brief', text: 'early', attachments: [{ uploadId: up.id }] });
      assert.equal(sent.status, 409);
      assert.deepEqual(sent.body, { error: 'upload incomplete', uploadId: up.id, received: 400, size: 1000 });
      assert.equal((await s.api('GET', '/api/threads')).body.length, 0);
      await put(s, up.id, 400, bytes.subarray(400));
      const ok = await s.api('POST', '/api/threads', { bot: 'brief', text: 'now', attachments: [{ uploadId: up.id }] });
      assert.equal(ok.status, 201);
    });
  });

  test('a sha256 that does not match is 422 and the upload is deleted', async () => {
    await withServer(async (s) => {
      const bytes = randomBytes(2000);
      const up = await newUpload(s, bytes, { sha256: sha(Buffer.from('other')) });
      await putAll(s, up.id, bytes);
      const sent = await s.api('POST', '/api/threads', { bot: 'brief', text: 'x', attachments: [{ uploadId: up.id }] });
      assert.equal(sent.status, 422);
      assert.equal((await s.api('GET', `/api/uploads/${up.id}`)).status, 404);
      assert.deepEqual(readdirSync(join(s.stateDir, 'uploads')), []);
    });
  });

  test('size and metadata are validated: 400 bad size or sha256, 413 over the limit, 507 when the disk would run low', async () => {
    await withServer(async (s) => {
      for (const size of [undefined, 0, -5, 1.5, '10', null]) assert.equal((await create(s, { name: 'a', mime: 'a/b', size })).status, 400, `size ${size}`);
      assert.equal((await create(s, { name: 'a', mime: 'a/b', size: 10, sha256: 'ABC' })).status, 400);
      assert.equal((await create(s, { name: 'a', mime: 'a/b', size: 1001 })).status, 413);
      assert.equal((await create(s, { name: 'a', mime: 'a/b', size: 1000 })).status, 201);
    }, { config: { maxUploadBytes: 1000 } });
    await withServer(async (s) => {
      assert.equal((await create(s, { name: 'a', mime: 'a/b', size: 100 })).status, 201);
      const low = await create(s, { name: 'a', mime: 'a/b', size: 300 });
      assert.equal(low.status, 507);
      assert.ok(low.body.error);
      assert.equal(readdirSync(join(s.stateDir, 'uploads')).filter((f) => f.endsWith('.json')).length, 1);
    }, { config: { minFreeDiskBytes: 1000, freeDiskBytes: () => 1200 } });
  });

  test('the free-disk guard counts the bytes open uploads still owe', async () => {
    await withServer(async (s) => {
      const first = await create(s, { name: 'a', mime: 'a/b', size: 100 });
      assert.equal(first.status, 201);
      assert.equal((await create(s, { name: 'a', mime: 'a/b', size: 100 })).status, 201);
      assert.equal((await create(s, { name: 'a', mime: 'a/b', size: 100 })).status, 507);
      await put(s, first.body.id, 0, Buffer.alloc(60));
      assert.equal((await create(s, { name: 'a', mime: 'a/b', size: 111 })).status, 507);
      assert.equal((await create(s, { name: 'a', mime: 'a/b', size: 110 })).status, 201);
    }, { config: { minFreeDiskBytes: 1000, freeDiskBytes: () => 1250 } });
  });

  test('DELETE cancels an upload; unknown and malformed ids are 404', async () => {
    await withServer(async (s) => {
      const up = await newUpload(s, Buffer.alloc(10));
      assert.deepEqual((await s.api('DELETE', `/api/uploads/${up.id}`)).body, { ok: true });
      assert.equal((await s.api('GET', `/api/uploads/${up.id}`)).status, 404);
      assert.equal((await s.api('DELETE', `/api/uploads/${up.id}`)).status, 404);
      assert.equal((await s.api('GET', '/api/uploads/not-an-id')).status, 404);
      assert.equal((await put(s, 'ffffffffffffffffffffffff', 0, Buffer.alloc(1))).status, 404);
    });
  });

  test('an upload survives a server restart in the middle', async () => {
    await withServer(async (s) => {
      const bytes = randomBytes(5000);
      const up = await newUpload(s, bytes);
      await put(s, up.id, 0, bytes.subarray(0, 3000));
      const reopened = new Uploads({ dir: join(s.stateDir, 'uploads') });
      assert.equal(reopened.status(up.id).received, 3000);
      await put(s, up.id, 3000, bytes.subarray(3000));
      assert.equal(sha(readFileSync(join(s.stateDir, 'uploads', `${up.id}.part`))), sha(bytes));
    });
  });

  test('the sweep removes uploads 24 hours after their last chunk, and orphaned parts, and nothing newer', async () => {
    await withServer(async (s) => {
      const stale = await newUpload(s, Buffer.alloc(10));
      const fresh = await newUpload(s, Buffer.alloc(10));
      const dir = join(s.stateDir, 'uploads');
      const old = new Date(Date.now() - 25 * 3600 * 1000);
      for (const ext of ['json', 'part']) utimesSync(join(dir, `${stale.id}.${ext}`), old, old);
      writeFileSync(join(dir, 'aaaaaaaaaaaaaaaaaaaaaaaa.part'), 'orphan');
      utimesSync(join(dir, 'aaaaaaaaaaaaaaaaaaaaaaaa.part'), old, old);
      assert.equal(s.pingu.sweepUploads(), 1);
      assert.equal((await s.api('GET', `/api/uploads/${stale.id}`)).status, 404);
      assert.equal((await s.api('GET', `/api/uploads/${fresh.id}`)).status, 200);
      assert.deepEqual(readdirSync(dir).sort(), [`${fresh.id}.json`, `${fresh.id}.part`]);
    });
  });
});

describe('upload claims and dropped connections', () => {
  const dropMidChunk = (s, id, offset, { destroy }) =>
    new Promise((resolve) => {
      const req = request(`${s.url}/api/uploads/${id}`, { method: 'PUT', headers: { 'upload-offset': String(offset), 'content-length': '1000', 'content-type': 'application/octet-stream' } });
      req.on('error', () => {});
      req.on('close', resolve);
      req.write(Buffer.alloc(100), async () => {
        await waitFor(() => s.pingu.uploads.claimed(id), { message: 'the server to take the chunk' });
        if (destroy) req.destroy();
      });
    });

  test('a PUT whose client drops mid-chunk frees the upload, and the next PUT at the same offset works', async () => {
    await withServer(async (s) => {
      const bytes = randomBytes(1000);
      const up = await newUpload(s, bytes);
      await dropMidChunk(s, up.id, 0, { destroy: true });
      await waitFor(() => !s.pingu.uploads.claimed(up.id), { message: 'the dropped chunk to release the upload' });
      assert.equal((await s.api('GET', `/api/uploads/${up.id}`)).body.received, 0);
      const retry = await put(s, up.id, 0, bytes);
      assert.equal(retry.status, 200);
      assert.equal(retry.body.received, 1000);
    });
  });

  test('a PUT that stalls with no bytes is cut after the idle time and the upload is usable again', async () => {
    await withServer(async (s) => {
      const bytes = randomBytes(1000);
      const up = await newUpload(s, bytes);
      await dropMidChunk(s, up.id, 0, { destroy: false });
      await waitFor(() => !s.pingu.uploads.claimed(up.id), { message: 'the stalled chunk to release the upload' });
      assert.equal((await put(s, up.id, 0, bytes)).status, 200);
    }, { config: { uploadIdleMs: 150 } });
  });

  test('a request already dropped when append starts is refused at once and leaves no claim', async () => {
    await withServer(async (s) => {
      const up = await newUpload(s, Buffer.alloc(10));
      const req = new PassThrough();
      req.headers = { 'upload-offset': '0', 'content-length': '10' };
      req.destroy();
      await assert.rejects(s.pingu.uploads.append(up.id, req), { status: 400 });
      assert.equal(s.pingu.uploads.claimed(up.id), false);
      assert.equal((await put(s, up.id, 0, Buffer.alloc(10))).status, 200);
    });
  });

  test('claim, remove and sweep respect each other', () => {
    const dir = mkdtempSync(join(tmpdir(), 'pingu-claims-'));
    try {
      const uploads = new Uploads({ dir, minFreeBytes: 0 });
      const { id } = uploads.create({ size: 10 });
      assert.equal(uploads.claim(id), true);
      assert.equal(uploads.claim(id), false);
      assert.throws(() => uploads.remove(id), { status: 409 });
      assert.equal(uploads.sweep({ now: Date.now() + 48 * 3600 * 1000 }), 0);
      assert.ok(existsSync(uploads.partPath(id)));
      uploads.release(id);
      uploads.remove(id);
      assert.equal(existsSync(uploads.partPath(id)), false);
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });
});

describe('video attachments', { skip: !haveFfmpeg && 'ffprobe or ffmpeg not found' }, () => {
  test('an uploaded video gets probe data and a poster, served by the attachments route', async () => {
    await withServer(async (s) => {
      const bytes = readFileSync(clip);
      const up = await newUpload(s, bytes, { name: 'IMG_0420.MOV', mime: 'video/quicktime' });
      await putAll(s, up.id, bytes);
      const sent = await s.api('POST', '/api/threads', { bot: 'brief', text: 'watch', attachments: [{ uploadId: up.id, video: { original: true, durationSec: 99, width: 1, height: 1 } }] });
      const { messages } = await settled(s, sent.body.id);
      const file = messages[0].meta.attachments[0];
      assert.equal(file.size, bytes.length);
      assert.equal(file.sha256, sha(bytes));
      assert.equal(file.video.original, true);
      assert.equal(file.video.codec, 'h264');
      assert.equal(file.video.width, 320);
      assert.equal(file.video.height, 240);
      assert.ok(Math.abs(file.video.durationSec - 3) < 0.5, `duration ${file.video.durationSec}`);
      assert.equal(file.video.posterUrl, `${file.url}-poster.jpg`);
      assert.ok(existsSync(`${file.path}-poster.jpg`));

      const poster = await fetch(s.url + file.video.posterUrl);
      assert.equal(poster.status, 200);
      assert.equal(poster.headers.get('content-type'), 'image/jpeg');
      const jpeg = Buffer.from(await poster.arrayBuffer());
      assert.deepEqual([...jpeg.subarray(0, 3)], [0xff, 0xd8, 0xff]);
      const dims = execFileSync('ffprobe', ['-v', 'error', '-select_streams', 'v:0', '-show_entries', 'stream=width,height', '-of', 'csv=p=0', `${file.path}-poster.jpg`], { encoding: 'utf8' }).trim();
      assert.equal(dims, '640,480');

      const video = await fetch(s.url + file.url, { headers: { range: 'bytes=0-99' } });
      assert.equal(video.status, 206);
      assert.equal((await video.arrayBuffer()).byteLength, 100);
      assert.equal((await fetch(`${s.url}${file.url}-other.jpg`)).status, 404);

      const call = s.calls().find((c) => c.event === 'start' && c.env.PINGU_THREAD_ID === sent.body.id);
      assert.ok(call.prompt.includes(`- ${file.path} (video/quicktime, ${Math.round(bytes.length / 1024)} KB, 0:03, 320×240, original file as sent)`), call.prompt);
      assert.ok(call.prompt.includes(`Videos: use ffmpeg/ffprobe to look at frames or pull the audio; the poster is ${file.path}-poster.jpg.`));
    });
  });

  test('a poster path is only served for a video attachment that has one', async () => {
    await withServer(async (s) => {
      const sent = await s.api('POST', '/api/threads', { bot: 'brief', text: 'img', attachments: [{ name: 'a.txt', mime: 'text/plain', dataBase64: Buffer.from('hi').toString('base64') }] });
      const { messages } = await settled(s, sent.body.id);
      const file = messages[0].meta.attachments[0];
      writeFileSync(`${file.path}-poster.jpg`, 'not a poster');
      assert.equal((await fetch(`${s.url}${file.url}-poster.jpg`)).status, 404);
      assert.equal(file.size, 2);
    });
  });

  test('a base64 video is probed too, and the app\'s original flag is kept', async () => {
    await withServer(async (s) => {
      const bytes = readFileSync(clip);
      const sent = await s.api('POST', '/api/threads', { bot: 'brief', text: 'v', attachments: [{ name: 'small.mp4', mime: 'video/mp4', dataBase64: bytes.toString('base64'), video: { original: false } }] });
      const { messages } = await settled(s, sent.body.id);
      const { video, size } = messages[0].meta.attachments[0];
      assert.equal(size, bytes.length);
      assert.equal(video.original, false);
      assert.equal(video.codec, 'h264');
      assert.ok(video.posterUrl);
      const call = s.calls().find((c) => c.event === 'start' && c.env.PINGU_THREAD_ID === sent.body.id);
      assert.match(call.prompt, /\(video\/mp4, \d+ KB, 0:03, 320×240, compressed copy for watching and transcribing\)/);
    });
  });

  test('probe and poster failures never fail the send', async () => {
    await withServer(async (s) => {
      const sent = await s.api('POST', '/api/threads', { bot: 'brief', text: 'v', attachments: [{ name: 'broken.mp4', mime: 'video/mp4', dataBase64: Buffer.from('not a video').toString('base64'), video: { durationSec: 12, width: 640, height: 360 } }] });
      assert.equal(sent.status, 201);
      const { messages } = await settled(s, sent.body.id);
      const { video } = messages[0].meta.attachments[0];
      assert.deepEqual(video, { original: true, durationSec: 12, width: 640, height: 360 });
    });
    await withServer(async (s) => {
      const sent = await s.api('POST', '/api/threads', { bot: 'brief', text: 'v', attachments: [{ name: 'a.mp4', mime: 'video/mp4', dataBase64: readFileSync(clip).toString('base64') }] });
      assert.equal(sent.status, 201);
      const { messages } = await settled(s, sent.body.id);
      assert.deepEqual(messages[0].meta.attachments[0].video, { original: true });
    }, { config: { ffprobeBin: '/nonexistent/ffprobe', ffmpegBin: '/nonexistent/ffmpeg' } });
  });

  const slowProbe = (name) => {
    const started = join(clipDir, `${name}.started`);
    const bin = join(clipDir, `${name}-ffprobe`);
    writeFileSync(bin, `#!/bin/sh\ntouch '${started}'\nsleep 1\nexec ffprobe "$@"\n`);
    chmodSync(bin, 0o755);
    return { bin, started };
  };
  const sendVideo = (s, path, body) => s.api('POST', path, body);

  test('DELETE and the sweep leave an upload alone while its send is under way, and the send succeeds', async () => {
    const probe = slowProbe('claim');
    await withServer(async (s) => {
      const bytes = readFileSync(clip);
      const up = await newUpload(s, bytes, { name: 'a.mov', mime: 'video/quicktime' });
      await putAll(s, up.id, bytes);
      const sending = sendVideo(s, '/api/threads', { bot: 'brief', text: 'watch', attachments: [{ uploadId: up.id }] });
      await waitFor(() => existsSync(probe.started), { message: 'the send to reach ffprobe' });
      assert.equal((await s.api('DELETE', `/api/uploads/${up.id}`)).status, 409);
      assert.equal(s.pingu.sweepUploads({ now: Date.now() + 48 * 3600 * 1000 }), 0);
      const sent = await sending;
      assert.equal(sent.status, 201);
      const { messages } = await settled(s, sent.body.id);
      assert.equal(sha(readFileSync(messages[0].meta.attachments[0].path)), sha(bytes));
      assert.equal(s.pingu.uploads.claimed(up.id), false);
    }, { config: { ffprobeBin: probe.bin } });
  });

  test('a text sent right after a video is stored after it', async () => {
    const probe = slowProbe('order');
    await withServer(async (s) => {
      const bytes = readFileSync(clip);
      const up = await newUpload(s, bytes, { name: 'a.mov', mime: 'video/quicktime' });
      await putAll(s, up.id, bytes);
      const thread = await s.api('POST', '/api/threads', { bot: 'brief', text: 'first' });
      await settled(s, thread.body.id);
      const video = sendVideo(s, `/api/threads/${thread.body.id}/messages`, { text: 'the video', attachments: [{ uploadId: up.id }] });
      await waitFor(() => existsSync(probe.started), { message: 'the send to reach ffprobe' });
      const text = await s.api('POST', `/api/threads/${thread.body.id}/messages`, { text: 'then this' });
      assert.equal(text.status, 201);
      assert.equal((await video).status, 201);
      const { messages } = await settled(s, thread.body.id);
      const users = messages.filter((m) => m.role === 'user').map((m) => m.text);
      assert.deepEqual(users, ['first', 'the video', 'then this']);
    }, { config: { ffprobeBin: probe.bin } });
  });

  test('a thread deleted while its video is being prepared answers 404 and leaves no files behind', async () => {
    const probe = slowProbe('gone');
    await withServer(async (s) => {
      const bytes = readFileSync(clip);
      const up = await newUpload(s, bytes, { name: 'a.mov', mime: 'video/quicktime' });
      await putAll(s, up.id, bytes);
      const thread = await s.api('POST', '/api/threads', { bot: 'brief', text: 'first' });
      await settled(s, thread.body.id);
      const sending = sendVideo(s, `/api/threads/${thread.body.id}/messages`, { text: 'the video', attachments: [{ uploadId: up.id }] });
      await waitFor(() => existsSync(probe.started), { message: 'the send to reach ffprobe' });
      assert.equal((await s.api('DELETE', `/api/threads/${thread.body.id}`)).status, 204);
      assert.equal((await sending).status, 404);
      const dir = join(s.stateDir, 'attachments', thread.body.id);
      assert.deepEqual(existsSync(dir) ? readdirSync(dir) : [], []);
    }, { config: { ffprobeBin: probe.bin } });
  });

  test('a refused item later in the list leaves earlier uploads usable and stores nothing', async () => {
    await withServer(async (s) => {
      const bytes = randomBytes(2000);
      const up = await newUpload(s, bytes, { name: 'a.bin', mime: 'application/octet-stream' });
      await putAll(s, up.id, bytes);
      const thread = await s.api('POST', '/api/threads', { bot: 'brief', text: 'first' });
      await settled(s, thread.body.id);
      const dir = join(s.stateDir, 'attachments', thread.body.id);
      const bad = await s.api('POST', `/api/threads/${thread.body.id}/messages`, { text: 'x', attachments: [{ uploadId: up.id }, { name: 'n', dataBase64: 5 }] });
      assert.equal(bad.status, 400);
      assert.equal((await s.api('GET', `/api/uploads/${up.id}`)).body.received, 2000);
      assert.deepEqual(existsSync(dir) ? readdirSync(dir) : [], []);
    });
  });

  test('probeVideo reads the displayed size of a rotated clip', async () => {
    const rotated = join(clipDir, 'rotated.mp4');
    execFileSync('ffmpeg', ['-v', 'error', '-y', '-display_rotation', '90', '-i', clip, '-c', 'copy', rotated]);
    const probed = await probeVideo(rotated);
    assert.equal(probed.width, 240);
    assert.equal(probed.height, 320);
  });
});

describe('what the bot is told about attachments', () => {
  const msg = (attachments) => ({ text: 'look', meta: { attachments } });
  const video = (extra) => ({ name: 'v.mov', mime: 'video/quicktime', path: '/s/a/v.mov', size: 312456789, ...extra });

  test('an original and a compressed video, with one trailing note', () => {
    const prompt = buildPrompt(msg([video({ video: { original: true, durationSec: 151.4, width: 1920, height: 1080, posterUrl: '/x' } }), video({ path: '/s/a/w.mp4', mime: 'video/mp4', size: 22000000, video: { original: false, durationSec: 151.4, width: 1280, height: 720 } })]), [], '', { host: 'pingu-box' });
    const lines = prompt.split('\n');
    assert.ok(lines.includes('- /s/a/v.mov (video/quicktime, 298 MB, 2:31, 1920×1080, original file as sent)'), prompt);
    assert.ok(lines.includes('- /s/a/w.mp4 (video/mp4, 21 MB, 2:31, 1280×720, compressed copy for watching and transcribing)'), prompt);
    assert.equal(lines.filter((l) => l.startsWith('Videos:')).length, 1);
    assert.equal(lines.at(-1), 'Videos: use ffmpeg/ffprobe to look at frames or pull the audio; the poster is /s/a/v.mov-poster.jpg.');
  });

  test('missing facts are left out, other attachments keep their line', () => {
    const prompt = buildPrompt(msg([{ name: 'a.png', mime: 'image/png', path: '/s/a.png', size: 5 }, video({ size: undefined })]));
    assert.ok(prompt.includes('- /s/a.png (image/png)\n'));
    assert.ok(prompt.includes('- /s/a/v.mov (video/quicktime, original file as sent)\nVideos: use ffmpeg/ffprobe to look at frames or pull the audio.'));
  });
});
