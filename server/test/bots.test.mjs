import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { readFileSync, readdirSync, rmSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { after, before, describe, test } from 'node:test';
import { collectEvents, startServer, waitFor } from './helpers.mjs';

// Smallest "valid enough" images: the server only reads the header (no CRC, no pixel data).
function png(width, height) {
  const b = Buffer.alloc(33);
  Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]).copy(b, 0);
  b.writeUInt32BE(13, 8);
  b.write('IHDR', 12, 'latin1');
  b.writeUInt32BE(width, 16);
  b.writeUInt32BE(height, 20);
  b[24] = 8; // bit depth
  b[25] = 6; // RGBA
  b.writeUInt32BE(0, 29); // CRC (unchecked)
  return b;
}

function jpeg(width, height) {
  const app0 = Buffer.from([0xff, 0xe0, 0x00, 0x10, 0x4a, 0x46, 0x49, 0x46, 0x00, 0x01, 0x01, 0x00, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00]);
  const sof = Buffer.alloc(19);
  sof.set([0xff, 0xc0, 0x00, 0x11, 0x08]);
  sof.writeUInt16BE(height, 5);
  sof.writeUInt16BE(width, 7);
  sof.set([0x03, 0x01, 0x22, 0x00, 0x02, 0x11, 0x01, 0x03, 0x11, 0x01], 9);
  return Buffer.concat([Buffer.from([0xff, 0xd8]), app0, sof, Buffer.from([0xff, 0xd9])]);
}

const png64 = (w = 64, h = 64) => ({ data: png(w, h).toString('base64'), mime: 'image/png' });
const jpeg64 = (w = 64, h = 64) => ({ data: jpeg(w, h).toString('base64'), mime: 'image/jpeg' });

describe('bots: rename, emoji and avatar', () => {
  let s;
  const botsFile = () => join(s.dataDir, 'bots.json');
  const readBots = () => readFileSync(botsFile(), 'utf8');
  const patch = (id, body) => s.api('PATCH', `/api/bots/${id}`, body);
  const getBot = async (id) => (await s.api('GET', '/api/bots')).body.find((b) => b.id === id);
  const avatarGet = (id, query = '', headers = {}) => fetch(`${s.url}/api/bots/${id}/avatar${query}`, { headers });
  const list = (dir) => {
    try {
      return readdirSync(dir);
    } catch {
      return [];
    }
  };
  const leftovers = () => [...list(s.dataDir), ...list(join(s.stateDir, 'avatars'))].filter((f) => f.includes('.tmp-'));

  before(async () => {
    s = await startServer();
    // Use the repo's file format: 2-space JSON with a trailing newline, extra keys and an emoji on one bot.
    writeFileSync(
      botsFile(),
      `${JSON.stringify(
        {
          _note: 'keep me',
          brief: { name: 'Brief', model: 'claude-sonnet-5-5', effort: 'medium', fast: true, custom: { a: [1, 2] } },
          'acme-lead': { name: 'Acme Lead', model: 'claude-opus-5-5', effort: 'high', emoji: '🌱' },
          'chief-of-staff': { name: 'Chief of Staff', model: 'claude-sonnet-5-5', effort: 'medium' },
        },
        null,
        2,
      )}\n`,
    );
  });
  after(() => s.close());

  test('rename writes bots.json and changes nothing else', async () => {
    const before = readBots();
    const res = await patch('brief', { name: '  Morning Brief  ' });
    assert.equal(res.status, 200);
    assert.equal(res.body.name, 'Morning Brief');
    assert.equal(res.body.id, 'brief');
    assert.equal(res.body.avatarVersion, null);
    assert.equal(res.body.emoji, '🐧');
    assert.equal(res.body.fast, true);
    assert.equal(readBots(), before.replace('"name": "Brief"', '"name": "Morning Brief"'));
    assert.equal((await getBot('brief')).name, 'Morning Brief');
    assert.deepEqual(leftovers(), []);
  });

  test('emoji: set, replace with a flag and a ZWJ sequence, clear with null and ""', async () => {
    const before = readBots();
    assert.equal((await patch('chief-of-staff', { emoji: '🦊' })).body.emoji, '🦊');
    assert.equal(JSON.parse(readBots())['chief-of-staff'].emoji, '🦊');
    assert.equal((await patch('chief-of-staff', { emoji: '🇬🇧' })).body.emoji, '🇬🇧');
    assert.equal((await patch('chief-of-staff', { emoji: '👩‍💻' })).body.emoji, '👩‍💻');
    assert.equal((await patch('chief-of-staff', { emoji: null })).body.emoji, '🐧');
    assert.ok(!('emoji' in JSON.parse(readBots())['chief-of-staff']));
    assert.equal(readBots(), before, 'setting then clearing returns the file to how it was');
    assert.equal((await patch('acme-lead', { emoji: '' })).body.emoji, '🐧');
    assert.ok(!('emoji' in JSON.parse(readBots())['acme-lead']));
    assert.equal(JSON.parse(readBots())._note, 'keep me');
    await patch('acme-lead', { emoji: '🌱' });
    assert.deepEqual(leftovers(), []);
  });

  test('name and emoji together in one write', async () => {
    const res = await patch('chief-of-staff', { name: 'CoS', emoji: '🧭' });
    assert.deepEqual([res.body.name, res.body.emoji], ['CoS', '🧭']);
    const file = JSON.parse(readBots());
    assert.deepEqual(file['chief-of-staff'], { name: 'CoS', model: 'claude-sonnet-5-5', effort: 'medium', emoji: '🧭' });
    await patch('chief-of-staff', { name: 'Chief of Staff', emoji: null });
  });

  test('validation: nothing is written on a 400', async () => {
    const before = readBots();
    const bad = [
      {},
      { other: 1 },
      { name: '' },
      { name: '   ' },
      { name: 'x'.repeat(41) },
      { name: 'two\nlines' },
      { name: 'tab\there' },
      { name: 42 },
      { name: '\u200b' }, // zero-width space
      { name: '\u202eevil' }, // right-to-left override
      { name: '\u200d' }, // ZWJ alone: nothing visible
      { name: '\ufe0f ' },
      { emoji: 'a' },
      { emoji: 'hello' },
      { emoji: '🐧🐧' },
      { emoji: '🐧 ' },
      { emoji: 7 },
      { emoji: '©' }, // text-default symbol, not an emoji presentation
      { emoji: '🇦' }, // lone regional indicator
      { emoji: '1' },
      { emoji: '🐧'.repeat(1) + '‍' + 'abc' },
      { avatar: 'nope' },
      { avatar: {} },
      { name: 'Fine', emoji: 'nope' }, // a bad field stops the good one being written too
      { name: 'Fine', avatar: { data: 'AAAA', mime: 'image/png' } },
    ];
    for (const body of bad) {
      const res = await patch('brief', body);
      assert.equal(res.status, 400, JSON.stringify(body));
      assert.ok(res.body.error);
    }
    assert.equal(readBots(), before);
    assert.equal((await patch('brief', { name: 'x'.repeat(40) })).status, 200);
    assert.equal((await patch('brief', { name: 'Morning Brief' })).status, 200);
  });

  test('emoji: keycaps and flags are accepted, ZWJ is fine inside a name', async () => {
    assert.equal((await patch('chief-of-staff', { emoji: '1️⃣' })).body.emoji, '1️⃣');
    assert.equal((await patch('chief-of-staff', { emoji: '🇬🇧' })).body.emoji, '🇬🇧');
    await patch('chief-of-staff', { emoji: null });
    assert.equal((await patch('chief-of-staff', { name: 'Dev 👩‍💻' })).body.name, 'Dev 👩‍💻');
    await patch('chief-of-staff', { name: 'Chief of Staff' });
  });

  test('unknown ids 404', async () => {
    for (const id of ['nope', '_note', '__proto__', 'constructor', '..%2Fx', '.hidden', 'a%20b']) {
      const res = await patch(id, { name: 'X' });
      assert.equal(res.status, 404, id);
    }
    assert.equal((await patch('nope', {})).status, 404);
    assert.equal((await avatarGet('nope')).status, 404);
    assert.equal((await s.api('GET', '/api/bots/_note/avatar')).status, 404);
  });

  test('avatar: PNG then JPEG, bytes, etag, caching and 304', async () => {
    assert.equal((await avatarGet('brief')).status, 404, 'no avatar yet');
    const one = await patch('brief', { avatar: png64() });
    assert.equal(one.status, 200);
    assert.match(one.body.avatarVersion, /^[0-9a-f]{12}$/);
    assert.deepEqual(list(join(s.stateDir, 'avatars')), ['brief.png']);
    assert.ok(!readBots().includes('image'), 'avatar is not stored in bots.json');
    assert.equal((await getBot('brief')).avatarVersion, one.body.avatarVersion);

    const res = await avatarGet('brief', `?v=${one.body.avatarVersion}`);
    assert.equal(res.status, 200);
    assert.equal(res.headers.get('content-type'), 'image/png');
    assert.equal(res.headers.get('etag'), `"${one.body.avatarVersion}"`);
    assert.equal(res.headers.get('cache-control'), 'private, max-age=31536000, immutable');
    assert.deepEqual(Buffer.from(await res.arrayBuffer()), png(64, 64));

    const stale = await avatarGet('brief', '?v=oldversion');
    assert.equal(stale.headers.get('cache-control'), 'private, no-cache');
    await stale.arrayBuffer();
    const none = await avatarGet('brief');
    assert.equal(none.headers.get('cache-control'), 'private, no-cache');
    await none.arrayBuffer();

    const notModified = await avatarGet('brief', '', { 'if-none-match': `"${one.body.avatarVersion}"` });
    assert.equal(notModified.status, 304);
    assert.equal(notModified.headers.get('etag'), `"${one.body.avatarVersion}"`);
    assert.equal((await avatarGet('brief', '', { 'if-none-match': '"other"' })).status, 200);

    // Replace with a JPEG: the png goes, the version changes, the content type follows.
    const two = await patch('brief', { avatar: jpeg64(100, 80) });
    assert.equal(two.status, 200);
    assert.notEqual(two.body.avatarVersion, one.body.avatarVersion);
    assert.deepEqual(list(join(s.stateDir, 'avatars')), ['brief.jpg']);
    const jpg = await avatarGet('brief');
    assert.equal(jpg.headers.get('content-type'), 'image/jpeg');
    assert.deepEqual(Buffer.from(await jpg.arrayBuffer()), jpeg(100, 80));
    assert.equal((await avatarGet('brief', '', { 'if-none-match': `"${one.body.avatarVersion}"` })).status, 200, 'old etag no longer matches');

    // Same dimensions, different bytes: still a new version.
    const three = await patch('brief', { avatar: jpeg64(101, 80) });
    assert.notEqual(three.body.avatarVersion, two.body.avatarVersion);
    assert.equal((await patch('brief', { avatar: jpeg64(101, 80) })).body.avatarVersion, three.body.avatarVersion);
    assert.deepEqual(leftovers(), []);
  });

  test('avatar: null removes it and the GET 404s', async () => {
    assert.equal((await patch('brief', { avatar: png64() })).status, 200);
    const res = await patch('brief', { avatar: null });
    assert.equal(res.status, 200);
    assert.equal(res.body.avatarVersion, null);
    assert.deepEqual(list(join(s.stateDir, 'avatars')), []);
    assert.equal((await avatarGet('brief')).status, 404);
    assert.equal((await getBot('brief')).avatarVersion, null);
    assert.equal((await patch('brief', { avatar: null })).status, 200, 'removing nothing is fine');
  });

  test('avatar validation: magic bytes, mime, size and dimensions', async () => {
    const reject = async (avatar, status) => {
      const res = await patch('acme-lead', { avatar });
      assert.equal(res.status, status, JSON.stringify(avatar).slice(0, 80));
    };
    await reject({ data: Buffer.from('GIF89a plus some padding bytes here').toString('base64'), mime: 'image/png' }, 400);
    await reject({ data: Buffer.from('not an image at all, really not').toString('base64'), mime: 'image/jpeg' }, 400);
    await reject({ data: png(64, 64).toString('base64'), mime: 'image/jpeg' }, 400); // png data, jpeg mime
    await reject({ data: jpeg(64, 64).toString('base64'), mime: 'image/png' }, 400);
    await reject({ data: png(64, 64).toString('base64'), mime: 'image/gif' }, 400);
    await reject({ data: png(64, 64).toString('base64') }, 400);
    await reject({ data: '***not base64***', mime: 'image/png' }, 400);
    await reject({ data: png(64, 64).subarray(0, 20).toString('base64'), mime: 'image/png' }, 400); // truncated header
    await reject(png64(2000, 2000), 400);
    await reject(png64(1025, 64), 400);
    await reject(png64(64, 1025), 400);
    await reject(png64(15, 64), 400);
    await reject(png64(64, 0), 400);
    await reject(jpeg64(2000, 64), 400);
    await reject(jpeg64(64, 15), 400);
    // Big enough to be over 1 MB once decoded.
    const big = Buffer.concat([png(64, 64), Buffer.alloc(1024 * 1024)]);
    await reject({ data: big.toString('base64'), mime: 'image/png' }, 413);
    assert.equal((await s.api('GET', '/api/bots/acme-lead/avatar')).status, 404);

    // Boundaries are inclusive; exactly 1 MB is fine.
    assert.equal((await patch('acme-lead', { avatar: png64(16, 16) })).status, 200);
    assert.equal((await patch('acme-lead', { avatar: png64(1024, 1024) })).status, 200);
    const exact = Buffer.concat([png(64, 64), Buffer.alloc(1024 * 1024 - 33)]);
    assert.equal(exact.length, 1024 * 1024);
    assert.equal((await patch('acme-lead', { avatar: { data: exact.toString('base64'), mime: 'image/png' } })).status, 200);
    await patch('acme-lead', { avatar: null });
    assert.deepEqual(leftovers(), []);
  });

  test('JPEG header parsing skips other segments and non-baseline frames', async () => {
    const progressive = jpeg(300, 200);
    progressive[progressive.indexOf(0xc0, 20)] = 0xc2; // SOF2
    assert.equal((await patch('acme-lead', { avatar: { data: progressive.toString('base64'), mime: 'image/jpeg' } })).status, 200);
    const noFrame = Buffer.from([0xff, 0xd8, 0xff, 0xe0, 0x00, 0x04, 0x00, 0x00, 0xff, 0xd9]);
    assert.equal((await patch('acme-lead', { avatar: { data: noFrame.toString('base64'), mime: 'image/jpeg' } })).status, 400);
    await patch('acme-lead', { avatar: null });
  });

  test('a PATCH that fails on the avatar leaves bots.json untouched and announces nothing', async () => {
    const dir = join(s.stateDir, 'avatars');
    rmSync(dir, { recursive: true, force: true });
    writeFileSync(dir, 'not a directory'); // mkdir/open under it will fail
    const before = readBots();
    const stream = await collectEvents(s.url);
    try {
      const res = await patch('brief', { name: 'Should Not Land', avatar: png64() });
      assert.equal(res.status, 500);
      assert.equal(readBots(), before);
      await new Promise((r) => setTimeout(r, 50));
      assert.ok(!stream.events.some((e) => e.type === 'bot.updated'));
      assert.deepEqual(leftovers(), []);
    } finally {
      await stream.stop();
      rmSync(dir, { force: true });
    }
    // Recovers once the folder can be created again.
    assert.equal((await patch('brief', { name: 'Morning Brief', avatar: png64() })).status, 200);
    await patch('brief', { avatar: null });
  });

  test('the avatar version cache is seeded by the write', async () => {
    const res = await patch('brief', { avatar: png64(48, 48) });
    const expected = createHash('sha1').update(png(48, 48)).digest('hex').slice(0, 12);
    assert.equal(res.body.avatarVersion, expected);
    assert.equal((await getBot('brief')).avatarVersion, expected);
    await patch('brief', { avatar: null });
  });

  test('two quick saves do not lose each other', async () => {
    const results = await Promise.all([
      patch('brief', { name: 'Brief A' }),
      patch('chief-of-staff', { name: 'Chief B' }),
      patch('acme-lead', { emoji: '🚀' }),
      patch('brief', { emoji: '📰' }),
    ]);
    assert.deepEqual(results.map((r) => r.status), [200, 200, 200, 200]);
    const file = JSON.parse(readBots());
    assert.equal(file.brief.name, 'Brief A');
    assert.equal(file.brief.emoji, '📰');
    assert.equal(file['chief-of-staff'].name, 'Chief B');
    assert.equal(file['acme-lead'].emoji, '🚀');
    assert.deepEqual(leftovers(), []);
  });

  test('bot.updated is broadcast over SSE with the public bot', async () => {
    const stream = await collectEvents(s.url);
    try {
      const res = await patch('brief', { name: 'Live Brief', avatar: png64(32, 32) });
      const event = await waitFor(() => stream.events.find((e) => e.type === 'bot.updated'), { message: 'bot.updated' });
      assert.deepEqual(event.data, res.body);
      assert.equal(event.data.name, 'Live Brief');
      assert.match(event.data.avatarVersion, /^[0-9a-f]{12}$/);
      const before = stream.events.length;
      await patch('brief', {}); // a rejected patch emits nothing
      await patch('nope', { name: 'X' });
      await new Promise((r) => setTimeout(r, 50));
      assert.equal(stream.events.length, before);
    } finally {
      await stream.stop();
    }
  });

  test('a rename shows up in the next run report and push title (read from bots.json at write time)', async () => {
    assert.equal(s.pingu.notifier.botName('brief'), 'Live Brief');
    assert.equal(s.pingu.notifier.botName('unknown-bot'), 'unknown-bot');
  });

  test('routes need the same auth as the rest of /api', async () => {
    const headers = { 'Tailscale-User-Login': 'stranger@example.com' };
    assert.equal((await s.api('PATCH', '/api/bots/brief', { name: 'X' }, headers)).status, 403);
    assert.equal((await avatarGet('brief', '', headers)).status, 403);
    assert.equal((await s.api('PATCH', '/api/bots/brief', { name: 'X' }, { 'Tailscale-User-Login': 'alex@example.com' })).status, 200);
    await patch('brief', { name: 'Live Brief' });
  });

  test('no temp files are left behind', () => {
    assert.deepEqual(leftovers(), []);
    assert.deepEqual(readdirSync(s.dataDir).sort(), ['accounts.json', 'bots.json', 'roles', 'state']);
  });
});
