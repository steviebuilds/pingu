import { createHash, randomBytes } from 'node:crypto';
import { chmodSync, closeSync, fsyncSync, mkdirSync, openSync, readFileSync, renameSync, rmSync, statSync, writeSync } from 'node:fs';
import { join } from 'node:path';

export const MAX_NAME = 40;
export const MAX_EMOJI_BYTES = 32;
export const MAX_AVATAR_BYTES = 1024 * 1024;
export const MIN_AVATAR_PX = 16;
export const MAX_AVATAR_PX = 1024;
const EXTENSIONS = { 'image/png': 'png', 'image/jpeg': 'jpg' };
const MIME_BY_EXT = { png: 'image/png', jpg: 'image/jpeg' };
const SAFE_ID = /^[A-Za-z0-9][A-Za-z0-9._-]*$/;
const CONTROL = /[\p{Cc}\p{Zl}\p{Zp}]/u;
const FORMAT_EXCEPT_ZWJ = /(?![\u200d])\p{Cf}/u; // invisible/bidi format characters, except ZWJ (emoji in names)
const VISIBLE = /[^\s\p{Cf}\p{Variation_Selector}]/u;
const EMOJI = /^\p{RGI_Emoji}$/v; // exactly one recommended-for-general-interchange emoji (flags, keycaps, ZWJ sequences)
const BASE64 = /^[A-Za-z0-9+/]*={0,2}$/;

export class BotError extends Error {
  constructor(status, message) {
    super(message);
    this.status = status;
  }
}

export function validateName(name) {
  if (typeof name !== 'string') throw new BotError(400, 'name must be a string');
  if (CONTROL.test(name) || FORMAT_EXCEPT_ZWJ.test(name)) throw new BotError(400, 'name must not contain control, newline or invisible formatting characters');
  const trimmed = name.trim();
  if (!VISIBLE.test(trimmed)) throw new BotError(400, 'name must contain a visible character');
  const length = [...trimmed].length;
  if (length < 1 || length > MAX_NAME) throw new BotError(400, `name must be 1 to ${MAX_NAME} characters`);
  return trimmed;
}

// Returns the emoji to store, or null to remove it.
export function validateEmoji(emoji) {
  if (emoji === null || emoji === '') return null;
  if (typeof emoji !== 'string') throw new BotError(400, 'emoji must be a string or null');
  if (!EMOJI.test(emoji)) throw new BotError(400, 'emoji must be a single emoji');
  if (Buffer.byteLength(emoji, 'utf8') > MAX_EMOJI_BYTES) throw new BotError(400, `emoji must be at most ${MAX_EMOJI_BYTES} bytes`);
  return emoji;
}

// validateEmoji, but the variation selector U+FE0F is fixed up so both spellings group into one pill: a heart, tick or warning
// sign typed without it ("❤", "✔", "⚠") is stored with it ("❤️"), and a star, coffee or bolt typed with one it doesn't take
// ("⭐️", "☕️", "⚡️", which bots and keyboards often write) is stored without it. Anything else still fails as validateEmoji does.
export function normalizeEmoji(emoji) {
  try {
    return validateEmoji(emoji);
  } catch (error) {
    if (!(error instanceof BotError) || typeof emoji !== 'string') throw error;
    try {
      return validateEmoji(emoji.endsWith('\uFE0F') ? emoji.slice(0, -1) : `${emoji}\uFE0F`);
    } catch {
      throw error;
    }
  }
}

// PNG: signature then an IHDR chunk with width and height as big-endian uint32.
function pngSize(buf) {
  const signature = [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a];
  if (buf.length < 8 || signature.some((byte, i) => buf[i] !== byte)) return null;
  if (buf.length < 24 || buf.toString('latin1', 12, 16) !== 'IHDR') return { width: 0, height: 0 };
  return { width: buf.readUInt32BE(16), height: buf.readUInt32BE(20) };
}

// JPEG: walk marker segments until a start-of-frame (SOF0..SOF15 except DHT, JPG and DAC).
function jpegSize(buf) {
  if (buf.length < 3 || buf[0] !== 0xff || buf[1] !== 0xd8 || buf[2] !== 0xff) return null;
  let pos = 2;
  while (pos + 3 < buf.length) {
    if (buf[pos] !== 0xff) return { width: 0, height: 0 };
    const marker = buf[pos + 1];
    if (marker === 0xff) {
      pos += 1; // fill byte
      continue;
    }
    if (marker === 0x01 || (marker >= 0xd0 && marker <= 0xd8)) {
      pos += 2; // standalone marker, no length
      continue;
    }
    if (marker === 0xd9 || marker === 0xda) break; // end of image / scan before any frame header
    const length = buf.readUInt16BE(pos + 2);
    if (marker >= 0xc0 && marker <= 0xcf && ![0xc4, 0xc8, 0xcc].includes(marker)) {
      if (length < 8 || pos + 9 > buf.length) break;
      return { height: buf.readUInt16BE(pos + 5), width: buf.readUInt16BE(pos + 7) };
    }
    if (length < 2) break;
    pos += 2 + length;
  }
  return { width: 0, height: 0 };
}

// Checks { data, mime } and returns { bytes, ext }. Size is judged before decoding.
export function validateAvatar(avatar) {
  if (!avatar || typeof avatar !== 'object' || Array.isArray(avatar)) throw new BotError(400, 'avatar must be null or { data, mime }');
  const ext = EXTENSIONS[avatar.mime];
  if (!ext) throw new BotError(400, 'avatar mime must be image/png or image/jpeg');
  if (typeof avatar.data !== 'string' || !avatar.data) throw new BotError(400, 'avatar data must be a base64 string');
  const data = avatar.data.replace(/\s+/g, '');
  if (data.length % 4 !== 0 || !BASE64.test(data)) throw new BotError(400, 'avatar data is not valid base64');
  const padding = data.endsWith('==') ? 2 : data.endsWith('=') ? 1 : 0;
  if ((data.length / 4) * 3 - padding > MAX_AVATAR_BYTES) throw new BotError(413, 'avatar is larger than 1 MB');
  const bytes = Buffer.from(data, 'base64');
  const png = pngSize(bytes);
  const size = png ?? jpegSize(bytes);
  if (!size) throw new BotError(400, 'avatar is not a PNG or JPEG image');
  if ((png ? 'png' : 'jpg') !== ext) throw new BotError(400, 'avatar mime does not match the image data');
  const { width, height } = size;
  if (width < MIN_AVATAR_PX || height < MIN_AVATAR_PX || width > MAX_AVATAR_PX || height > MAX_AVATAR_PX) {
    throw new BotError(400, `avatar must be ${MIN_AVATAR_PX} to ${MAX_AVATAR_PX} px wide and tall`);
  }
  return { bytes, ext };
}

// Writes content to a temp file next to `file` and fsyncs it; the caller renames it into place.
function stageFile(file, content, mode) {
  const tmp = `${file}.tmp-${process.pid}-${randomBytes(4).toString('hex')}`;
  try {
    const fd = openSync(tmp, 'w', mode ?? 0o644);
    try {
      writeSync(fd, content);
      fsyncSync(fd);
    } finally {
      closeSync(fd);
    }
    if (mode !== undefined) chmodSync(tmp, mode);
  } catch (error) {
    rmSync(tmp, { force: true });
    throw error;
  }
  return { tmp, file };
}

function writeFileAtomic(file, content, mode) {
  const { tmp } = stageFile(file, content, mode);
  try {
    renameSync(tmp, file);
  } catch (error) {
    rmSync(tmp, { force: true });
    throw error;
  }
}

const hashOf = (bytes) => createHash('sha1').update(bytes).digest('hex').slice(0, 12);

export function createBotEditor({ dataDir, stateDir }) {
  const botsFile = join(dataDir, 'bots.json');
  const avatarDir = join(stateDir, 'avatars');
  const versions = new Map(); // path -> { mtimeMs, size, version }
  let chain = Promise.resolve();

  const readRaw = () => {
    try {
      const raw = JSON.parse(readFileSync(botsFile, 'utf8'));
      if (raw && typeof raw === 'object' && !Array.isArray(raw)) return raw;
    } catch {}
    throw new Error('bots.json is unreadable');
  };

  const isBot = (raw, id) => typeof id === 'string' && SAFE_ID.test(id) && !id.startsWith('_') && Object.hasOwn(raw, id) && raw[id] && typeof raw[id] === 'object';

  const avatarFile = (id) => {
    if (!SAFE_ID.test(id)) return null;
    let best = null;
    for (const ext of Object.keys(MIME_BY_EXT)) {
      const path = join(avatarDir, `${id}.${ext}`);
      try {
        const st = statSync(path);
        if (st.isFile() && (!best || st.mtimeMs > best.mtimeMs)) best = { path, mime: MIME_BY_EXT[ext], mtimeMs: st.mtimeMs, size: st.size };
      } catch {}
    }
    return best;
  };

  // First 12 hex chars of the file's sha1, cached by path + mtime + size.
  const avatarVersion = (id) => {
    const file = avatarFile(id);
    if (!file) return null;
    const cached = versions.get(file.path);
    if (cached && cached.mtimeMs === file.mtimeMs && cached.size === file.size) return cached.version;
    try {
      const version = hashOf(readFileSync(file.path));
      versions.set(file.path, { mtimeMs: file.mtimeMs, size: file.size, version });
      return version;
    } catch {
      return null;
    }
  };

  // The avatar bytes with their mime type and version, or null when the bot has none.
  const readAvatar = (id) => {
    const file = avatarFile(id);
    if (!file) return null;
    try {
      const bytes = readFileSync(file.path);
      return { bytes, mime: file.mime, version: hashOf(bytes) };
    } catch {
      return null;
    }
  };

  const rememberVersion = (path, bytes) => {
    try {
      const st = statSync(path);
      versions.set(path, { mtimeMs: st.mtimeMs, size: st.size, version: hashOf(bytes) });
    } catch {}
  };

  // Order: avatar temp file (written and fsynced), then bots.json, then the avatar rename. Anything that
  // can plausibly fail (bad avatars dir, full disk) fails before bots.json changes. If a step after
  // bots.json fails, the error carries `partial` (the entry as written) so the caller can still announce it.
  const apply = (id, patch) => {
    const raw = readRaw();
    if (!isBot(raw, id)) throw new BotError(404, 'bot not found');
    const upload = patch.avatar ? patch.avatar : null;
    let staged = null;
    try {
      if (upload) {
        mkdirSync(avatarDir, { recursive: true });
        staged = stageFile(join(avatarDir, `${id}.${upload.ext}`), upload.bytes);
      }
      let wroteBots = false;
      if (patch.name !== undefined || patch.emoji !== undefined) {
        const bot = raw[id];
        if (patch.name !== undefined) bot.name = patch.name;
        if (patch.emoji === null) delete bot.emoji;
        else if (patch.emoji !== undefined) bot.emoji = patch.emoji;
        let mode;
        try {
          mode = statSync(botsFile).mode & 0o7777;
        } catch {}
        writeFileAtomic(botsFile, `${JSON.stringify(raw, null, 2)}\n`, mode);
        wroteBots = true;
      }
      try {
        if (upload) {
          renameSync(staged.tmp, staged.file);
          staged = null;
          for (const other of Object.keys(MIME_BY_EXT)) if (other !== upload.ext) rmSync(join(avatarDir, `${id}.${other}`), { force: true });
          rememberVersion(join(avatarDir, `${id}.${upload.ext}`), upload.bytes);
        } else if (patch.avatar === null) {
          for (const ext of Object.keys(MIME_BY_EXT)) rmSync(join(avatarDir, `${id}.${ext}`), { force: true });
        }
      } catch (error) {
        if (wroteBots) error.partial = raw[id];
        throw error;
      }
    } finally {
      if (staged) rmSync(staged.tmp, { force: true });
    }
    return raw[id];
  };

  // Validates the whole patch, then writes. Resolves to the updated raw bot entry.
  const update = async (id, body) => {
    if (!isBot(readRaw(), id)) throw new BotError(404, 'bot not found');
    if (!['name', 'emoji', 'avatar'].some((key) => Object.hasOwn(body, key))) throw new BotError(400, 'send at least one of name, emoji, avatar');
    const patch = {};
    if (Object.hasOwn(body, 'name')) patch.name = validateName(body.name);
    if (Object.hasOwn(body, 'emoji')) patch.emoji = validateEmoji(body.emoji);
    if (Object.hasOwn(body, 'avatar')) patch.avatar = body.avatar === null ? null : validateAvatar(body.avatar);
    const run = chain.then(() => apply(id, patch));
    chain = run.catch(() => {});
    return run;
  };

  return { update, avatarVersion, readAvatar };
}
