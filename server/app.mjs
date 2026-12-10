// HTTP API (see API.md): routes, Tailscale/localhost auth and the SSE event stream.
import { EventEmitter } from 'node:events';
import { createReadStream, existsSync, mkdirSync, readFileSync, renameSync, rmSync, rmdirSync, statSync, writeFileSync } from 'node:fs';
import { copyFile, unlink } from 'node:fs/promises';
import { createServer } from 'node:http';
import { hostname } from 'node:os';
import { pipeline } from 'node:stream';
import { basename, dirname, join } from 'node:path';
import { ArtifactError, Artifacts, validBy } from './artifacts.mjs';
import { BotError, createBotEditor, normalizeEmoji } from './bots.mjs';
import { EFFORTS, MODELS, VERSION, identity, runCaps } from './config.mjs';
import { LoginAlerts, LoginError } from './login-alerts.mjs';
import { Notifier } from './push.mjs';
import { listRoutines, routineEntry, routineTitle } from './routines.mjs';
import { QID_RE, answerLines } from './questions.mjs';
import { Runner, botDefaults, isAlarm, isChildThread, memAvailableMb, newSessionId } from './runner.mjs';
import { ShareError, Shares, createShareServer } from './share.mjs';
import { MAX_OWNER_REACTIONS, Store, publicThread } from './store.mjs';
import { Titler, titleFrom } from './titles.mjs';
import { DEFAULT_MAX_UPLOAD_BYTES, DEFAULT_MIN_FREE_BYTES, Uploads, UploadError, sha256File } from './uploads.mjs';
import { makePoster, probeVideo } from './video.mjs';
import { OWNER_SOURCE } from './thread-rules.mjs';
import { questionsList, watchSummary } from './watch.mjs';
import { Voice, formatDuration, hasVoice, parseVoice } from './voice.mjs';

const MAX_BODY = 40 * 1024 * 1024;
const SOURCE = new RegExp(`^(${OWNER_SOURCE}|owner|schedule|heartbeat|bot:[a-z0-9-]+)$`);
const MODEL = /^[a-z0-9][a-z0-9.\-[\]]*$/i;
const TOKEN = /^[0-9a-f]{32,400}$/i;
const REPORT_MAX = 20_000;
const BUNDLE = /^[A-Za-z0-9][A-Za-z0-9.-]{0,200}$/;
const PROXY_HEADERS = ['x-forwarded-for', 'x-forwarded-proto', 'x-forwarded-host', 'forwarded', 'tailscale-headers-info', 'tailscale-user-name'];
const STORED_FILE = /^\w[\w.-]*$/; // what saveAttachments produces; no separators, no leading dot
const MIME = /^[\w.+-]+\/[\w.+-]+(;[ \w=.+"-]+)?$/;
const LOOPBACK = new Set(['127.0.0.1', '::1', '::ffff:127.0.0.1']);

class HttpError extends Error {
  constructor(status, message, body) {
    super(message);
    this.status = status;
    this.body = body;
  }
}

const UPLOAD_SWEEP_MS = 60 * 60 * 1000;
const finitePositive = (value) => (typeof value === 'number' && Number.isFinite(value) && value > 0 ? value : undefined);

// Requests through Tailscale Serve carry Tailscale-User-Login (user devices) or at least proxy
// headers (tagged devices); only allowed logins get in. Plain localhost requests are local scripts.
export function authorize(req, allowedLogins) {
  if (!LOOPBACK.has(req.socket.remoteAddress) || 'x-pingu-share' in req.headers) return { ok: false, via: 'network' };
  const login = req.headers['tailscale-user-login'];
  const proxied = login !== undefined || PROXY_HEADERS.some((h) => h in req.headers);
  if (!proxied) return { ok: true, via: 'local' };
  const user = String(login ?? '').trim().toLowerCase();
  return { ok: Boolean(user) && allowedLogins.includes(user), via: 'tailscale', user: user || null };
}

// Bot list from bots.json, with a description from the first line under "## Job" in roles/<id>.md.
export function loadBots(dataDir) {
  let raw = {};
  try {
    raw = JSON.parse(readFileSync(join(dataDir, 'bots.json'), 'utf8'));
  } catch {}
  return Object.fromEntries(Object.entries(raw).filter(([id, bot]) => !id.startsWith('_') && bot && typeof bot === 'object'));
}

function describe(dataDir, id) {
  try {
    const lines = readFileSync(join(dataDir, 'roles', `${id}.md`), 'utf8').split('\n');
    const job = lines.findIndex((l) => /^##\s+Job/.test(l));
    const line = lines.slice(job + 1).find((l) => l.trim() && !l.startsWith('#'));
    return (line ?? '').replace(/\*\*/g, '').trim();
  } catch {
    return '';
  }
}

const publicBot = (dataDir, id, bot, avatarVersion = null) => ({
  id,
  name: bot.name ?? id,
  description: bot.description ?? describe(dataDir, id),
  model: bot.model ?? 'claude-sonnet-5-5',
  effort: bot.effort ?? 'medium',
  fast: bot.fast === true,
  emoji: bot.emoji ?? '🐧',
  avatarVersion,
});

// A route handler returns one of these to send raw bytes (the avatar) instead of JSON.
class Raw {
  constructor(status, headers, body) {
    Object.assign(this, { status, headers, body });
  }
}

const etagMatches = (header, etag) =>
  String(header ?? '')
    .split(',')
    .some((tag) => ['*', etag].includes(tag.trim().replace(/^W\//, '')));

// One `Range: bytes=…` value against a file of `size` bytes: [start, end] inclusive, or null when unsatisfiable.
// Several ranges are not supported (the whole file is sent).
function byteRange(header, size) {
  const m = /^bytes=(\d*)-(\d*)$/.exec(String(header ?? '').trim());
  if (!m || (!m[1] && !m[2])) return undefined;
  let start = m[1] ? Number(m[1]) : Math.max(size - Number(m[2]), 0);
  const end = m[1] && m[2] ? Math.min(Number(m[2]), size - 1) : size - 1;
  if (start >= size || start > end) return null;
  return [start, end];
}

export function createPingu(config) {
  for (const [key, value] of Object.entries(identity({ ...process.env, PINGU_DATA_DIR: config.dataDir }))) config[key] ??= value;
  if (config.liveIdentity) {
    const env = { ...process.env, PINGU_DATA_DIR: config.dataDir };
    for (const key of ['ownerName', 'hostName', 'sshHost', 'tz', 'city', 'awayFile']) {
      Object.defineProperty(config, key, { get: () => identity(env)[key], set: (value) => Object.defineProperty(config, key, { value, writable: true, enumerable: true, configurable: true }), enumerable: true, configurable: true });
    }
  }
  const store = new Store(config.dbFile);
  const bus = new EventEmitter();
  bus.setMaxListeners(0);
  const bots = () => loadBots(config.dataDir);
  const botEditor = createBotEditor({ dataDir: config.dataDir, stateDir: config.stateDir });
  const publicBotOf = (id, bot) => publicBot(config.dataDir, id, bot, botEditor.avatarVersion(id));
  const runner = new Runner({ config, store, bus, loadBots: bots });
  const notifier = new Notifier({ config, store, bus, loadBots: bots });
  const titler = new Titler({ config, store, bus, loadBots: bots, memAvailableMb });
  const voice = new Voice({ config, store, bus, runner });
  const artifacts = new Artifacts({ config, store, bus, loadBots: bots });
  runner.artifacts = artifacts;
  const shares = new Shares({ config, store, bus, artifacts });
  artifacts.shareCount = (id) => shares.count(id);
  artifacts.onGone = (id, { revoke }) => (revoke ? shares.revokeArtifact(id, { emit: false }) : shares.cutArtifact(id));
  bus.on('thread.deleted', ({ id }) => titler.cancel(id));
  const clients = new Set();

  for (const type of ['thread.updated', 'thread.deleted', 'message.created', 'message.delta', 'message.completed', 'message.updated', 'message.deleted', 'bot.updated', 'artifact.updated', 'artifact.deleted', 'server.status', 'accounts.logins']) {
    bus.on(type, (data) => {
      const frame = `event: ${type}\ndata: ${JSON.stringify(data)}\n\n`;
      for (const res of clients) res.write(frame);
    });
  }
  const ping = setInterval(() => {
    for (const res of clients) res.write('event: ping\ndata: {}\n\n');
  }, 20_000);
  ping.unref();

  const getThread = (id) => {
    const thread = store.getThread(id);
    if (!thread) throw new HttpError(404, 'thread not found');
    return thread;
  };

  const flagsOwner = (thread) => !isChildThread(thread) && !thread.ephemeral;

  // Snoozed questions come back by themselves: one unref'd timer, armed for the earliest snoozeUntil (at startup
  // and after every change). A question that comes back flags the thread and sends thread.updated; there is no push.
  let snoozeTimer;
  let closed = false;
  const armSnooze = () => {
    clearTimeout(snoozeTimer);
    if (closed) return;
    const next = store.nextSnooze();
    if (!next) return;
    // setTimeout cannot wait longer than 2^31-1 ms; a snooze can be 60 days, so it re-checks when it fires.
    snoozeTimer = setTimeout(expireSnoozes, Math.min(Math.max(Date.parse(next) - Date.now(), 0), 2 ** 31 - 1));
    snoozeTimer.unref();
  };
  const expireSnoozes = () => {
    if (closed) return;
    try {
      const byThread = new Map();
      for (const { threadId, qid } of store.reopenExpired()) byThread.set(threadId, [...(byThread.get(threadId) ?? []), qid]);
      for (const [threadId, qids] of byThread) {
        const thread = store.getThread(threadId);
        if (!thread) continue;
        runner.emitQuestionMessages(threadId, qids);
        if (flagsOwner(thread)) store.updateThread(threadId, { needsYou: true });
        runner.emitThread(threadId);
        retitleWhenIdle(threadId); // a flag promoted a routine thread
      }
    } catch (error) {
      console.error('pingu: snooze expiry failed', error);
    }
    armSnooze();
  };

  // The newest message card with this question id in the thread (the live one), or a 404.
  const liveCard = (threadId, rawQid) => {
    let qid = '';
    try {
      qid = decodeURIComponent(rawQid);
    } catch {}
    const message = QID_RE.test(qid) ? store.questionMessages(threadId, qid).at(-1) : undefined;
    const card = message?.meta.questions.find((q) => q.id === qid);
    if (!card) throw new HttpError(404, 'question not found');
    return card;
  };

  const checkModel = (model) => {
    if (model !== undefined && (typeof model !== 'string' || !MODEL.test(model))) throw new HttpError(400, `invalid model ${JSON.stringify(String(model)).slice(0, 60)}`);
  };
  const checkEffort = (effort) => {
    if (effort !== undefined && !EFFORTS.includes(effort)) throw new HttpError(400, `effort ${JSON.stringify(String(effort)).slice(0, 60)} is not one of ${EFFORTS.join(', ')}`);
  };
  const checkFast = (fast) => {
    if (fast !== undefined && typeof fast !== 'boolean') throw new HttpError(400, 'fast must be true or false');
  };

  // Routine threads (server 1.30.0). A new thread of source heartbeat or schedule may be tagged with a routine (a key of
  // schedules.json): it then sits In Routines until it is promoted. Returns the fields createThread stores.
  //  - `routine` that is not a schedules.json key is ignored (logged); ephemeral threads and other sources ignore it.
  //  - A thread started from a routine thread (the Sonnet to Opus handover) inherits its routine and promoted.
  //  - A routine with "deliver": "list" in schedules.json, or an alarm title, starts promoted.
  const routinePlacement = ({ routine, source, parentThreadId, title, ephemeral }) => {
    if (ephemeral || !['heartbeat', 'schedule'].includes(source)) return null;
    if (routine !== undefined && routine !== null && typeof routine !== 'string') throw new HttpError(400, 'routine must be a string');
    const parent = parentThreadId ? store.getThread(parentThreadId) : undefined;
    let id = null;
    let entry = null;
    if (routine) {
      entry = routineEntry(config.dataDir, routine);
      if (entry) id = routine;
      else console.log(`pingu: routine ${JSON.stringify(routine.slice(0, 60))} ignored: not a key of schedules.json`);
    }
    let promoted = false;
    if (!id && parent?.routine) {
      id = parent.routine;
      entry = routineEntry(config.dataDir, id);
    }
    if (!id) return null;
    if (parent?.routine === id) promoted = parent.promoted;
    if (entry?.deliver === 'list' || isAlarm({ source, title })) promoted = true;
    return { routine: id, promoted, entry };
  };

  const retitleRoutine = (threadId, reply) => {
    const thread = store.getThread(threadId);
    if (!thread?.promoted || thread.titleSource !== 'routine') return;
    const clean = String(reply ?? '').trim();
    const text = clean && clean !== 'NO_REPLY' ? clean : store.latestAssistantText(threadId);
    // A failed run has no subject to title: "Heartbeat 09:03 failed", and no Titler call (its source is an error message).
    if (text?.trimStart().startsWith('FAILED:')) {
      const failed = `${thread.title} failed`.slice(0, 200);
      if (store.setRoutineTitle(threadId, failed, 'generated')) {
        console.log(`pingu: routine: ${threadId} titled "${failed}"`);
        runner.emitThread(threadId);
      }
      return;
    }
    const title = text ? titleFrom(text, '') : '';
    if (!title || !store.setRoutineTitle(threadId, title, 'auto')) return;
    console.log(`pingu: routine: ${threadId} titled "${title}"`);
    titler.startReport(runner.emitThread(threadId), text);
  };
  // Right now when no run is going; otherwise the run's end does it (the run.ended listener below), from its final reply.
  const retitleWhenIdle = (threadId) => {
    if (!runner.active.has(threadId)) retitleRoutine(threadId);
  };
  bus.on('run.ended', ({ threadId, outcome }) => retitleRoutine(threadId, outcome?.reply));

  const sendChains = new Map();

  // Stores a user message (with attachments) and queues its run.
  // `answers` ({ qid, answer }): this message answers one question card (POST .../questions/:qid/answer).
  const addUserMessage = async (threadId, options) => {
    const { text, attachments } = options;
    if (typeof text !== 'string') throw new HttpError(400, 'text is required');
    if (!text.trim() && !attachments?.length) throw new HttpError(400, 'text is required');
    const pending = sendChains.get(threadId);
    if (!pending && (attachments === undefined || (Array.isArray(attachments) && !attachments.length))) return commitUserMessage(threadId, options, []);
    const send = (async () => {
      await pending;
      const files = await saveAttachments(threadId, attachments);
      if (!store.getThread(threadId)) {
        discardFiles(files);
        throw new HttpError(404, 'thread not found');
      }
      try {
        return commitUserMessage(threadId, options, files);
      } catch (error) {
        discardFiles(files);
        throw error;
      }
    })();
    const tail = send.then(
      () => {},
      () => {},
    );
    sendChains.set(threadId, tail);
    tail.then(() => {
      if (sendChains.get(threadId) === tail) sendChains.delete(threadId);
    });
    return send;
  };

  const commitUserMessage = (threadId, { text, source, answers, quiet, ownerAsk }, files) => {
    if (source === OWNER_SOURCE) {
      const current = store.getThread(threadId);
      const bot = bots()[current?.bot];
      if (current && bot && !current.modelPinned && /sonnet/i.test(current.model)) {
        const defaults = botDefaults(bot);
        if (defaults.model !== current.model) {
          store.updateThread(threadId, { model: defaults.model, effort: defaults.effort });
          runner.emitThread(threadId);
        }
      }
    }
    const parentThreadId = store.getThread(threadId)?.parentThreadId;
    const ownerWaiting = ownerAsk === true || (Boolean(parentThreadId) && source === `bot:${store.getThread(parentThreadId)?.bot}` && runner.servesOwner(parentThreadId));
    const meta = { source, ...(quiet ? { quiet: true } : {}), ...(ownerWaiting ? { steveWaiting: true } : {}), ...(files.length ? { attachments: files } : {}), ...(answers ? { answers: answers.qid } : {}) };
    // A voice note waits for its transcript before it (and anything sent after it) can run.
    const transcribing = files.some((f) => f.voice);
    const message = store.addMessage({ threadId, role: 'user', text, meta, pending: transcribing ? 'transcript' : true });
    if (transcribing && !text.trim()) store.updateThread(threadId, { preview: `🎤 Voice note (${formatDuration(files.find((f) => f.voice).voice.durationSec)})` });
    const answered = [];
    if (answers && store.answerQuestion(threadId, answers.qid, answers.answer)) answered.push(answers.qid);
    if (source === OWNER_SOURCE) {
      for (const line of answerLines(text)) {
        if (line.qid !== answers?.qid && store.answerQuestion(threadId, line.qid, line.answer)) answered.push(line.qid);
      }
    }
    const promoted = source === OWNER_SOURCE && store.promoteThread(threadId, OWNER_SOURCE);
    const before = store.getThread(threadId);
    if (source === OWNER_SOURCE && (before.unread || before.needsYou)) {
      store.updateThread(threadId, { unread: false, needsYou: before.needsYou && flagsOwner(before) && answered.length > 0 && store.openQuestionCount(threadId) > 0 });
      runner.emitThread(threadId);
    } else if (answered.length || promoted) {
      runner.emitThread(threadId); // the open count changed, or the thread left Routines
    }
    if (promoted) retitleWhenIdle(threadId);
    bus.emit('message.created', message);
    runner.emitQuestionMessages(threadId, answered);
    if (ownerWaiting) runner.refreshOwnerWaiting(threadId);
    if (transcribing) voice.start(message);
    return message;
  };

  // The generated title comes from the first message. For a voice-only one that is the transcript, so it waits for it.
  const startTitle = (thread, message) => {
    const attachments = message.meta.attachments ?? [];
    if (!attachments.some((a) => a.voice) || message.text.trim()) return titler.start(thread, { text: message.text, attachments });
    voice
      .whenDone(message.id)
      .then((done) => {
        const transcript = done?.meta.attachments.find((a) => a.voice?.status === 'done')?.voice.transcript;
        if (transcript) titler.start(thread, { text: transcript, attachments: [] });
      })
      .catch((error) => console.log(`pingu: voice title for ${thread.id} skipped: ${error.message}`));
  };

  // A restart loses the in-memory wait in startTitle: a voice-only thread whose note is transcribed again after it gets
  // its generated title then, from the new transcript. (Listens after Voice's own 'recovered' handler has restarted the jobs.)
  bus.on('recovered', () => {
    for (const message of store.waitingTranscripts()) {
      const thread = store.getThread(message.threadId);
      if (thread?.titleSource !== 'auto' || message.text.trim() || store.getMessages(thread.id).find((m) => m.role === 'user')?.id !== message.id) continue;
      startTitle(thread, message);
    }
  });

  const uploads = new Uploads({
    dir: join(config.stateDir, 'uploads'),
    maxBytes: config.maxUploadBytes ?? DEFAULT_MAX_UPLOAD_BYTES,
    minFreeBytes: config.minFreeDiskBytes ?? DEFAULT_MIN_FREE_BYTES,
    freeBytes: config.freeDiskBytes,
    idleMs: config.uploadIdleMs,
  });
  const sweepUploads = (options) => {
    const removed = uploads.sweep(options);
    if (removed) console.log(`pingu: removed ${removed} stale upload${removed === 1 ? '' : 's'}`);
    return removed;
  };
  sweepUploads();
  const uploadSweep = setInterval(sweepUploads, UPLOAD_SWEEP_MS);
  uploadSweep.unref();

  const freshPath = (dir, index, safe) => {
    let stamp = Date.now();
    for (;;) {
      const path = join(dir, `${stamp.toString(36)}-${index}-${safe}`);
      if (!existsSync(path) && !existsSync(`${path}-poster.jpg`)) return path;
      stamp++;
    }
  };

  const moveInto = async (from, to) => {
    try {
      renameSync(from, to);
    } catch (error) {
      if (error.code !== 'EXDEV') throw error;
      await copyFile(from, to);
      await unlink(from);
    }
  };

  const discardFiles = (files) => {
    for (const file of files) {
      rmSync(file.path, { force: true });
      rmSync(`${file.path}-poster.jpg`, { force: true });
    }
    if (files.length) {
      try {
        rmdirSync(dirname(files[0].path));
      } catch {}
    }
  };

  const describeVideo = async (path, url, hint) => {
    const probed = await probeVideo(path, config.ffprobeBin ?? 'ffprobe');
    const durationSec = probed?.durationSec ?? finitePositive(hint?.durationSec);
    const poster = await makePoster(path, `${path}-poster.jpg`, { bin: config.ffmpegBin ?? 'ffmpeg', durationSec });
    const width = probed?.width ?? finitePositive(hint?.width);
    const height = probed?.height ?? finitePositive(hint?.height);
    return {
      original: typeof hint?.original === 'boolean' ? hint.original : true,
      ...(durationSec ? { durationSec } : {}),
      ...(width && height ? { width, height } : {}),
      ...(probed?.codec ? { codec: probed.codec } : {}),
      ...(poster ? { posterUrl: `${url}-poster.jpg` } : {}),
    };
  };

  const saveAttachments = async (threadId, attachments) => {
    if (attachments === undefined) return [];
    if (!Array.isArray(attachments)) throw new HttpError(400, 'attachments must be an array');
    const claimed = [];
    const stored = [];
    const moved = [];
    try {
      const items = [];
      for (const [index, a] of attachments.entries()) {
        if (a && typeof a.uploadId === 'string') {
          if (claimed.includes(a.uploadId)) throw new HttpError(400, 'an upload can be attached once');
          if (!uploads.claim(a.uploadId)) throw new HttpError(409, 'upload is in use');
          claimed.push(a.uploadId);
          let record;
          try {
            record = uploads.complete(a.uploadId);
          } catch (error) {
            if (error instanceof UploadError) throw new HttpError(error.status, error.message, error.body);
            throw error;
          }
          const sha256 = await sha256File(uploads.partPath(record.id));
          if (record.sha256 && record.sha256 !== sha256) {
            uploads.discard(record.id);
            throw new HttpError(422, 'sha256 does not match the uploaded file; the upload was deleted');
          }
          items.push({ index, a, upload: record, sha256, name: a.name ?? record.name, mime: a.mime ?? record.mime });
        } else if (a && typeof a.dataBase64 === 'string') {
          items.push({ index, a, name: a.name, mime: a.mime });
        } else {
          throw new HttpError(400, 'each attachment needs name, mime and dataBase64');
        }
      }
      const dir = join(config.stateDir, 'attachments', threadId);
      for (const { index, a, upload, sha256, name, mime } of items) {
        const safe = basename(String(name ?? `file-${index + 1}`)).replace(/[^\w.\-]+/g, '_').slice(-100) || `file-${index + 1}`;
        mkdirSync(dir, { recursive: true });
        const path = freshPath(dir, index, safe);
        let size;
        if (upload) {
          await moveInto(uploads.partPath(upload.id), path);
          moved.push({ path, upload });
          size = upload.size;
        } else {
          const bytes = Buffer.from(a.dataBase64, 'base64');
          writeFileSync(path, bytes);
          moved.push({ path });
          size = bytes.length;
        }
        const url = `/api/attachments/${threadId}/${basename(path)}`;
        const file = { name: String(name ?? safe), mime: String(mime ?? ''), path, url, size, ...(sha256 ? { sha256 } : {}) };
        if (file.mime.toLowerCase().startsWith('video/')) file.video = await describeVideo(path, url, a.video);
        const parsed = parseVoice(a.voice);
        stored.push(parsed ? { ...file, voice: { ...parsed, status: 'transcribing' } } : file);
      }
      for (const { upload } of moved) if (upload) rmSync(uploads.sidecar(upload.id), { force: true });
      return stored;
    } catch (error) {
      for (const { path, upload } of moved) {
        rmSync(`${path}-poster.jpg`, { force: true });
        if (!upload) {
          rmSync(path, { force: true });
          continue;
        }
        try {
          await moveInto(path, uploads.partPath(upload.id));
        } catch {
          rmSync(path, { force: true });
          uploads.discard(upload.id);
        }
      }
      throw error;
    } finally {
      for (const id of claimed) uploads.release(id);
    }
  };

  const uploadCall = async (fn) => {
    try {
      return await fn();
    } catch (error) {
      if (!(error instanceof UploadError)) throw error;
      const headers = { 'content-type': 'application/json; charset=utf-8', 'cache-control': 'no-store', ...(error.close ? { connection: 'close' } : {}) };
      return new Raw(error.status, headers, JSON.stringify(error.body));
    }
  };

  const checkFlag = (value, name) => {
    if (value !== undefined && typeof value !== 'boolean') throw new HttpError(400, `${name} must be true or false`);
  };

  const createThread = ({ bot: botId, text, title, model, effort, fast, source, parentThreadId, attachments, readOnly, ephemeral, routine }, { artifactId = null } = {}) => {
    const bot = bots()[botId];
    if (!bot) throw new HttpError(400, `unknown bot ${botId}`);
    if (typeof text !== 'string') throw new HttpError(400, 'text is required');
    checkModel(model);
    checkEffort(effort);
    checkFast(fast);
    if (title !== undefined && (typeof title !== 'string' || !title.trim())) throw new HttpError(400, 'invalid title');
    const defaults = botDefaults(bot);
    const placed = routinePlacement({ routine, source, parentThreadId, title, ephemeral: ephemeral === true });
    // In Routines the title stays provisional: a promotion replaces it with one that says what the report is about.
    const inRoutines = Boolean(placed) && !placed.promoted;
    const thread = store.createThread({
      bot: botId,
      title: title?.trim().slice(0, 200) || (inRoutines ? routineTitle(config.dataDir, placed.routine, placed.entry, new Date(), config.tz) : titleFrom(text, hasVoice(attachments) ? 'Voice note' : 'New thread')),
      titleSource: inRoutines ? 'routine' : title?.trim() ? 'explicit' : 'auto',
      routine: placed?.routine ?? null,
      promoted: placed?.promoted ?? false,
      model: model ?? defaults.model,
      effort: effort ?? defaults.effort,
      modelPinned: source === OWNER_SOURCE && model !== undefined,
      fast: fast ?? defaults.fast,
      source,
      sessionId: newSessionId(),
      parentThreadId: parentThreadId ?? null,
      steveWaiting: parentThreadId ? runner.servesOwner(parentThreadId) : false,
      readOnly: readOnly === true,
      ephemeral: ephemeral === true,
      artifactId,
    });
    bus.emit('thread.updated', publicThread(thread));
    return thread;
  };

  // A model-free assistant line (POST /api/threads/:id/notes, and the login alerts): never touches the claude session or
  // starts a run. `alert` flags and pushes, `resolve` clears needsYou (no push), `title` renames. Returns the stored thread.
  const postNote = (thread, { text, alert, resolve, title }) => {
    const routed = Boolean(alert) && runner.viaLead(thread);
    if (routed) runner.escalate(thread, text);
    const flags = Boolean(alert) && !routed && flagsOwner(thread);
    const message = store.addMessage({ threadId: thread.id, role: 'assistant', text: text.trim(), meta: { source: 'note', ...(flags ? { flaggedBy: 'alarm' } : {}), ...(resolve ? { resolve: true } : {}) } });
    const fields = { unread: true };
    if (title) Object.assign(fields, { title: title.trim().slice(0, 200), titleSource: 'renamed' });
    if (flags) Object.assign(fields, { archived: false, needsYou: true });
    if (resolve) fields.needsYou = false;
    store.updateThread(thread.id, fields);
    bus.emit('message.created', message);
    const updated = runner.emitThread(thread.id);
    if (flags) retitleWhenIdle(thread.id); // the alert flagged it, which promoted a routine thread
    // The alert goes out like a finished run's: after the short wait, skipped if the thread was dealt with meanwhile.
    if (flags) notifier.onRunEnded({ threadId: thread.id, outcome: { ok: true, reply: message.text } });
    return updated;
  };

  const loginAlerts = new LoginAlerts({ config, store, bus, createThread: (fields) => createThread(fields), postNote });
  runner.loginAlerts = loginAlerts;
  titler.loginAlerts = loginAlerts;
  loginAlerts.startWatch(); // hourly, model-free read of each account's login expiry
  // Login routes answer with the status a LoginError carries.
  const loginCall = async (fn) => {
    try {
      return await fn();
    } catch (error) {
      if (error instanceof LoginError) throw new HttpError(error.status, error.message);
      throw error;
    }
  };

  const artifactCall = (fn) => {
    try {
      return fn();
    } catch (error) {
      if (error instanceof ArtifactError) throw new HttpError(error.status, error.message);
      throw error;
    }
  };
  const shareCall = (fn) => {
    try {
      return fn();
    } catch (error) {
      if (error instanceof ShareError || error instanceof ArtifactError) throw new HttpError(error.status, error.message);
      throw error;
    }
  };
  const artifactBy = (body, auth) => {
    if (body.by === undefined || auth.via !== 'local') return OWNER_SOURCE;
    if (!validBy(body.by)) throw new HttpError(400, 'by must be steve or bot:<bot-id>');
    return body.by;
  };

  const routes = [
    ['GET', /^\/api\/bots$/, () => Object.entries(bots()).map(([id, bot]) => publicBotOf(id, bot))],
    [
      'PATCH',
      /^\/api\/bots\/([^/]+)$/,
      async ({ params, body }) => {
        const id = params[0];
        let entry;
        try {
          entry = await botEditor.update(id, body);
        } catch (error) {
          // Something was written before the failure: still tell the apps.
          if (error.partial) bus.emit('bot.updated', publicBot(config.dataDir, id, error.partial, botEditor.avatarVersion(id)));
          if (error instanceof BotError) throw new HttpError(error.status, error.message);
          throw error;
        }
        const bot = publicBot(config.dataDir, id, entry, botEditor.avatarVersion(id));
        bus.emit('bot.updated', bot);
        return bot;
      },
    ],
    [
      'GET',
      /^\/api\/bots\/([^/]+)\/avatar$/,
      ({ params, query, req }) => {
        const avatar = Object.hasOwn(bots(), params[0]) ? botEditor.readAvatar(params[0]) : null;
        if (!avatar) throw new HttpError(404, 'avatar not found');
        const etag = `"${avatar.version}"`;
        const headers = {
          'content-type': avatar.mime,
          etag,
          'cache-control': query.get('v') === avatar.version ? 'private, max-age=31536000, immutable' : 'private, no-cache',
        };
        if (etagMatches(req.headers['if-none-match'], etag)) return new Raw(304, headers, null);
        return new Raw(200, { ...headers, 'content-length': avatar.bytes.length }, avatar.bytes);
      },
    ],
    [
      'POST',
      /^\/api\/uploads$/,
      ({ body }) => uploadCall(() => [201, uploads.create(body)]),
    ],
    [
      'PUT',
      /^\/api\/uploads\/([\w-]+)$/,
      ({ params, req }) => uploadCall(async () => [200, await uploads.append(params[0], req)]),
    ],
    ['GET', /^\/api\/uploads\/([\w-]+)$/, ({ params }) => uploadCall(() => uploads.status(params[0]))],
    [
      'DELETE',
      /^\/api\/uploads\/([\w-]+)$/,
      ({ params }) =>
        uploadCall(() => {
          uploads.remove(params[0]);
          return { ok: true };
        }),
    ],
    [
      'GET',
      /^\/api\/attachments\/([\w-]+)\/([^/]+)$/,
      ({ params, req }) => {
        let file;
        try {
          file = decodeURIComponent(params[1]);
        } catch {}
        // Only files a message of this thread refers to, looked up by their exact saved path.
        const path = file && STORED_FILE.test(file) ? join(config.stateDir, 'attachments', params[0], file) : null;
        const mime = path && store.attachmentMime(params[0], path);
        let size;
        try {
          size = mime === undefined ? undefined : statSync(path).size;
        } catch {}
        if (size === undefined) throw new HttpError(404, 'attachment not found');
        const headers = { 'content-type': MIME.test(mime) ? mime : 'application/octet-stream', 'accept-ranges': 'bytes', 'cache-control': 'private, max-age=31536000, immutable', 'x-content-type-options': 'nosniff' };
        const range = byteRange(req.headers.range, size);
        if (range === null) return new Raw(416, { 'content-range': `bytes */${size}` }, null);
        if (!range) return new Raw(200, { ...headers, 'content-length': size }, size ? createReadStream(path) : null);
        return new Raw(206, { ...headers, 'content-range': `bytes ${range[0]}-${range[1]}/${size}`, 'content-length': range[1] - range[0] + 1 }, createReadStream(path, { start: range[0], end: range[1] }));
      },
    ],
    [
      'POST',
      /^\/api\/voice\/warm$/,
      () => {
        voice.warm();
        return { ok: true };
      },
    ],
    ['GET', /^\/api\/models$/, () => ({ models: MODELS, efforts: EFFORTS })],
    ['GET', /^\/api\/routines$/, () => listRoutines({ dataDir: config.dataDir, engineDir: config.engineDir, tz: config.tz, stateDir: config.stateDir, systemctl: config.systemctlBin ?? 'systemctl', store })],
    [
      'GET',
      /^\/api\/threads$/,
      ({ query }) => {
        const archived = query.get('archived');
        return store
          .listThreads({ bot: query.get('bot') || undefined, archived: archived === 'all' ? 'all' : archived === 'true', limit: query.get('limit') ?? 100, routine: query.get('routine') || undefined })
          .map(publicThread);
      },
    ],
    ['GET', /^\/api\/inbox$/, () => store.listThreads({ inbox: true, limit: 500 }).map(publicThread)],
    ['GET', /^\/api\/watch$/, () => watchSummary({ store, bots: bots(), leadBot: config.leadBot, tz: config.tz })],
    ['GET', /^\/api\/questions$/, () => questionsList({ store, bots: bots(), tz: config.tz })],
    [
      'GET',
      /^\/api\/artifacts$/,
      ({ query }) => {
        const archived = query.get('archived') ?? 'false';
        if (!['false', 'true', 'all'].includes(archived)) throw new HttpError(400, 'archived must be false, true or all');
        return artifactCall(() => artifacts.list({ archived: archived === 'all' ? 'all' : archived === 'true' }));
      },
    ],
    [
      'POST',
      /^\/api\/artifacts$/,
      ({ body, auth }) => artifactCall(() => [201, artifacts.create({ ...body, by: artifactBy(body, auth) })]),
    ],
    ['GET', /^\/api\/artifacts\/([^/]+)$/, ({ params }) => artifactCall(() => artifacts.get(params[0]))],
    [
      'GET',
      /^\/api\/artifacts\/([^/]+)\/versions$/,
      ({ params, query }) => {
        const limit = query.get('limit') ?? '50';
        if (!/^\d+$/.test(limit) || +limit < 1 || +limit > 200) throw new HttpError(400, 'limit must be an integer from 1 to 200');
        return artifactCall(() => artifacts.versions(params[0], +limit));
      },
    ],
    [
      'GET',
      /^\/api\/artifacts\/([^/]+)\/versions\/(\d+)$/,
      ({ params }) => artifactCall(() => artifacts.version(params[0], +params[1])),
    ],
    [
      'PUT',
      /^\/api\/artifacts\/([^/]+)$/,
      ({ params, body, auth }) =>
        artifactCall(() => {
          const { conflict, ...result } = artifacts.write(params[0], { content: body.content, baseVersion: body.baseVersion, by: artifactBy(body, auth) });
          return conflict ? [409, { error: 'conflict', ...result }] : result;
        }),
    ],
    ['PATCH', /^\/api\/artifacts\/([^/]+)$/, ({ params, body }) => artifactCall(() => artifacts.patch(params[0], body))],
    [
      'DELETE',
      /^\/api\/artifacts\/([^/]+)$/,
      ({ params }) =>
        artifactCall(() => {
          artifacts.remove(params[0]);
          return [204, null];
        }),
    ],
    [
      'POST',
      /^\/api\/artifacts\/([^/]+)\/shares$/,
      ({ params, body, auth }) => shareCall(() => [201, shares.create(params[0], { days: body.days, label: body.label, by: artifactBy(body, auth) })]),
    ],
    ['GET', /^\/api\/artifacts\/([^/]+)\/shares$/, ({ params }) => shareCall(() => shares.list(params[0]))],
    [
      'DELETE',
      /^\/api\/artifacts\/([^/]+)\/shares$/,
      ({ params }) =>
        shareCall(() => {
          shares.artifactRow(params[0]);
          return { revoked: shares.revokeArtifact(params[0]) };
        }),
    ],
    [
      'DELETE',
      /^\/api\/shares\/([^/]+)$/,
      ({ params }) =>
        shareCall(() => {
          shares.revoke(params[0]);
          return [204, null];
        }),
    ],
    [
      'POST',
      /^\/api\/artifacts\/([^/]+)\/chat$/,
      async ({ params, body }) => {
        const { artifact } = artifactCall(() => artifacts.get(params[0]));
        const { text, attachments } = body;
        if (typeof text !== 'string') throw new HttpError(400, 'text is required');
        if (attachments !== undefined && !Array.isArray(attachments)) throw new HttpError(400, 'attachments must be an array');
        if (!text.trim() && !attachments?.length) throw new HttpError(400, 'text is required');
        let thread = artifact.chatThreadId ? store.getThread(artifact.chatThreadId) : undefined;
        const created = !thread;
        if (created) {
          thread = createThread({ bot: artifact.bot, text, title: artifact.title, attachments, source: OWNER_SOURCE }, { artifactId: artifact.id });
          artifactCall(() => artifacts.setChatThread(artifact.id, thread.id));
        }
        let message;
        try {
          message = await addUserMessage(thread.id, { text, attachments, source: OWNER_SOURCE });
        } catch (error) {
          if (created && !store.countUserMessages(thread.id)) runner.removeThread(thread.id);
          throw error;
        }
        runner.enqueue(thread.id);
        return [201, { thread: publicThread(store.getThread(thread.id)), message }];
      },
    ],
    [
      'POST',
      /^\/api\/threads$/,
      async ({ body }) => {
        const { readOnly, ephemeral, routine, ...rest } = body; // run options for POST /api/runs only
        const thread = createThread({ ...rest, source: OWNER_SOURCE });
        let message;
        try {
          message = await addUserMessage(thread.id, { text: body.text, attachments: body.attachments, source: OWNER_SOURCE });
        } catch (error) {
          runner.removeThread(thread.id);
          throw error;
        }
        runner.enqueue(thread.id);
        startTitle(thread, message);
        return [201, publicThread(store.getThread(thread.id))];
      },
    ],
    [
      'GET',
      /^\/api\/threads\/([\w-]+)$/,
      ({ params, query }) => {
        const thread = getThread(params[0]);
        const overlay = (m) => {
          const live = runner.liveText(m.id);
          return live === undefined ? m : { ...m, text: live };
        };
        const [limit, before, through] = [query.get('limit'), query.get('before'), query.get('through')];
        if (limit === null) {
          if (before !== null || through !== null) throw new HttpError(400, 'before and through need limit');
          return { thread: publicThread(thread), messages: store.getMessages(thread.id).map(overlay) };
        }
        if (!/^\d+$/.test(limit) || +limit < 1 || +limit > 200) throw new HttpError(400, 'limit must be an integer from 1 to 200');
        if (before !== null && through !== null) throw new HttpError(400, 'before and through can not be combined');
        const page = store.getMessagePage(thread.id, { limit: +limit, before: before ?? undefined, through: through ?? undefined });
        if (!page) throw new HttpError(404, 'message not found');
        return { thread: publicThread(thread), messages: page.messages.map(overlay), hasMore: page.hasMore };
      },
    ],
    [
      'PATCH',
      /^\/api\/threads\/([\w-]+)$/,
      ({ params, body }) => {
        const current = getThread(params[0]);
        const fields = {};
        if (body.title !== undefined) {
          if (typeof body.title !== 'string' || !body.title.trim()) throw new HttpError(400, 'invalid title');
          fields.title = body.title.trim().slice(0, 200);
          fields.titleSource = 'renamed';
        }
        checkModel(body.model);
        checkEffort(body.effort);
        if (body.model !== undefined && body.model !== current.model) {
          fields.model = body.model;
          fields.modelPinned = true;
        }
        if (body.effort !== undefined) fields.effort = body.effort;
        for (const key of ['archived', 'unread', 'needsYou', 'pinned', 'fast']) {
          if (body[key] === undefined) continue;
          if (typeof body[key] !== 'boolean') throw new HttpError(400, `${key} must be true or false`);
          fields[key] = body[key];
        }
        store.updateThread(params[0], fields);
        const patched = publicThread(runner.emitThread(params[0]));
        if (fields.needsYou) retitleWhenIdle(params[0]); // flagging promoted a routine thread
        return patched;
      },
    ],
    [
      'POST',
      /^\/api\/threads\/([\w-]+)\/messages$/,
      async ({ params, body }) => {
        getThread(params[0]);
        const message = await addUserMessage(params[0], { text: body.text, attachments: body.attachments, source: OWNER_SOURCE });
        runner.enqueue(params[0]);
        return [201, message];
      },
    ],
    [
      'POST',
      /^\/api\/threads\/([\w-]+)\/messages\/([\w-]+)\/reactions$/,
      ({ params, body, auth }) => {
        if (body.bot !== undefined && auth.via !== 'local') throw new HttpError(403, '"bot" is for local scripts only');
        const thread = getThread(params[0]);
        const stored = store.rawMessage(params[1]);
        if (!stored || stored.threadId !== thread.id) throw new HttpError(404, 'message not found');
        if (stored.role !== 'user' && stored.role !== 'assistant') throw new HttpError(400, 'only user and assistant messages take reactions');
        checkFlag(body.remove, 'remove');
        let who = OWNER_SOURCE;
        if (body.bot !== undefined) {
          if (typeof body.bot !== 'string' || !Object.hasOwn(bots(), body.bot)) throw new HttpError(400, 'unknown bot');
          who = body.bot;
        }
        let emoji;
        try {
          emoji = normalizeEmoji(body.emoji);
        } catch (error) {
          if (error instanceof BotError) throw new HttpError(error.status, error.message);
          throw error;
        }
        if (!emoji) throw new HttpError(400, 'emoji is required');
        let changed;
        if (body.remove) changed = store.removeReaction(stored.id, who, emoji);
        else {
          if (who === OWNER_SOURCE && store.reactionCount(stored.id, who) >= MAX_OWNER_REACTIONS && !store.hasReaction(stored.id, who, emoji)) {
            throw new HttpError(400, `at most ${MAX_OWNER_REACTIONS} different emoji on one message`);
          }
          changed = store.addReaction(thread.id, stored.id, who, emoji);
        }
        const message = store.getMessage(stored.id);
        const live = runner.liveText(stored.id);
        const served = live === undefined ? message : { ...message, text: live };
        if (changed) bus.emit('message.updated', served);
        return { message: served };
      },
    ],
    [
      // A model-free assistant line from a local script (bin/pingu-note): never touches the claude session or starts a run.
      'POST',
      /^\/api\/threads\/([\w-]+)\/notes$/,
      ({ params, body, auth }) => {
        if (auth.via !== 'local') throw new HttpError(403, '/api/threads/:id/notes is for local scripts only');
        const thread = getThread(params[0]);
        if (typeof body.text !== 'string' || !body.text.trim()) throw new HttpError(400, 'text is required');
        checkFlag(body.alert, 'alert');
        checkFlag(body.resolve, 'resolve');
        if (body.alert && body.resolve) throw new HttpError(400, 'alert and resolve can\'t both be set');
        if (body.title !== undefined && (typeof body.title !== 'string' || !body.title.trim())) throw new HttpError(400, 'invalid title');
        return publicThread(postNote(thread, body));
      },
    ],
    [
      'POST',
      /^\/api\/threads\/([\w-]+)\/questions\/([^/]+)\/answer$/,
      async ({ params, body }) => {
        const thread = getThread(params[0]);
        const card = liveCard(thread.id, params[1]);
        if (card.state === 'answered') throw new HttpError(409, `${card.id} is already answered`);
        // Any of option, text and one voice note; at least one of them (a blank text counts as none).
        if (body.text !== undefined && typeof body.text !== 'string') throw new HttpError(400, 'text must be a string');
        const words = (body.text ?? '').trim();
        const { attachments } = body;
        if (attachments !== undefined && !Array.isArray(attachments)) throw new HttpError(400, 'attachments must be an array');
        if (attachments?.length > 1) throw new HttpError(400, 'send one voice note');
        if (attachments?.length && !parseVoice(attachments[0]?.voice)) throw new HttpError(400, 'only a voice note can go with an answer');
        const voiceNote = Boolean(attachments?.length);
        let optionText;
        if (body.option !== undefined) {
          if (!Number.isInteger(body.option) || body.option < 0 || body.option >= card.options.length) throw new HttpError(400, `option must be a whole number from 0 to ${card.options.length - 1}`);
          optionText = card.options[body.option].text;
        } else if (!words && !voiceNote) {
          throw new HttpError(400, 'send an option (an index), a non-blank text or a voice note');
        }
        // "<option> — <words>", or whichever of the two there is. A voice note follows the text as in any message.
        const lead = optionText === undefined ? words : words ? `${optionText} — ${words}` : optionText;
        const answer = voiceNote ? (lead ? `${lead} + voice note` : 'Voice note') : lead;
        const message = await addUserMessage(thread.id, { text: `${card.id}: ${lead || '(voice note)'}`, attachments: voiceNote ? attachments : undefined, source: OWNER_SOURCE, answers: { qid: card.id, answer } });
        runner.enqueue(thread.id);
        armSnooze();
        return [201, message];
      },
    ],
    [
      'POST',
      /^\/api\/threads\/([\w-]+)\/questions\/([^/]+)\/snooze$/,
      ({ params, body }) => {
        const thread = getThread(params[0]);
        const card = liveCard(thread.id, params[1]);
        if (card.state === 'answered') throw new HttpError(409, `${card.id} is already answered`);
        if (body.until === undefined) throw new HttpError(400, 'until is required: an ISO time, or null to bring the question back');
        let until = null;
        if (body.until !== null) {
          const at = typeof body.until === 'string' && /^\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}(:\d{2}(\.\d+)?)?(Z|[+-]\d{2}:?\d{2})$/i.test(body.until) ? Date.parse(body.until) : NaN;
          if (Number.isNaN(at)) throw new HttpError(400, 'until must be an ISO 8601 time with an offset, or null');
          if (at <= Date.now()) throw new HttpError(400, 'until is in the past');
          if (at > Date.now() + 60 * 86_400_000) throw new HttpError(400, 'until is more than 60 days ahead');
          until = body.until;
        }
        store.snoozeQuestion(thread.id, card.id, until);
        runner.emitQuestionMessages(thread.id, [card.id]);
        // Nothing left to answer clears the flag; bringing a question back flags the thread again.
        const open = store.openQuestionCount(thread.id);
        if (flagsOwner(thread) && (open === 0 || until === null)) store.updateThread(thread.id, { needsYou: open > 0 });
        armSnooze();
        const snoozed = publicThread(runner.emitThread(thread.id));
        retitleWhenIdle(thread.id); // bringing a question back flagged the thread, which promoted a routine thread
        return { thread: snoozed };
      },
    ],
    [
      'POST',
      /^\/api\/threads\/([\w-]+)\/questions\/([^/]+)\/close$/,
      ({ params }) => {
        const thread = getThread(params[0]);
        const card = liveCard(thread.id, params[1]);
        if (card.state === 'answered') throw new HttpError(409, `${card.id} is already answered`);
        if (card.state === 'closed') return { thread: publicThread(thread) };
        store.closeQuestion(thread.id, card.id);
        runner.emitQuestionMessages(thread.id, [card.id]);
        if (flagsOwner(thread) && store.openQuestionCount(thread.id) === 0) store.updateThread(thread.id, { needsYou: false });
        armSnooze();
        return { thread: publicThread(runner.emitThread(thread.id)) };
      },
    ],
    [
      'POST',
      /^\/api\/threads\/([\w-]+)\/promote$/,
      ({ params, body }) => {
        const thread = getThread(params[0]);
        if (body.title !== undefined && (typeof body.title !== 'string' || !body.title.trim())) throw new HttpError(400, 'invalid title');
        if (!thread.routine) return { thread: publicThread(thread) };
        const promoted = store.promoteThread(thread.id, 'bot');
        const title = body.title?.trim().slice(0, 200);
        if (title && thread.titleSource !== 'renamed') store.updateThread(thread.id, { title, titleSource: 'explicit' });
        if (promoted || title) runner.emitThread(thread.id);
        if (!title) retitleWhenIdle(thread.id);
        return { thread: publicThread(store.getThread(thread.id)) };
      },
    ],
    [
      'POST',
      /^\/api\/threads\/([\w-]+)\/report$/,
      ({ params, body }) => {
        const thread = getThread(params[0]);
        if (typeof body.text !== 'string' || !body.text.trim()) throw new HttpError(400, 'text is required');
        if (body.text.length > REPORT_MAX) throw new HttpError(400, `text is over ${REPORT_MAX} characters`);
        const parentThreadId = runner.update(thread.id, body.text);
        if (!parentThreadId) throw new HttpError(409, 'not a child thread, or its report has nowhere to go');
        return { parentThreadId };
      },
    ],
    [
      'POST',
      /^\/api\/threads\/([\w-]+)\/stop$/,
      async ({ params }) => {
        getThread(params[0]);
        return publicThread(await runner.stop(params[0]));
      },
    ],
    [
      'DELETE',
      /^\/api\/threads\/([\w-]+)$/,
      ({ params }) => {
        getThread(params[0]);
        runner.deleteThread(params[0]);
        return [204, null];
      },
    ],
    [
      'POST',
      /^\/api\/devices$/,
      ({ body }) => {
        const { token, platform, bundleId, environment } = body;
        if (typeof token !== 'string' || !TOKEN.test(token)) throw new HttpError(400, 'token must be the hex APNs device token');
        if (!['ios', 'macos'].includes(platform)) throw new HttpError(400, 'platform must be ios or macos');
        if (typeof bundleId !== 'string' || !BUNDLE.test(bundleId)) throw new HttpError(400, 'invalid bundleId');
        if (environment !== undefined && environment !== null && !['development', 'production'].includes(environment)) {
          throw new HttpError(400, 'environment must be development or production');
        }
        store.upsertDevice({ token: token.toLowerCase(), platform, bundleId, environment });
        console.log(`pingu: device registered: ${platform} ${bundleId} (${environment ?? 'environment unknown'}) …${token.slice(-6).toLowerCase()}`);
        // Apps keep their local banners until push is live, to avoid doubles.
        return { apnsConfigured: notifier.apns.ready };
      },
    ],
    [
      'GET',
      /^\/api\/devices$/,
      ({ auth }) => {
        if (auth.via !== 'local') throw new HttpError(403, 'GET /api/devices is for local scripts only');
        return store.listDevices().map(({ platform, bundleId, environment, updatedAt, presence, presenceAt }) => ({ platform, bundleId, environment, updatedAt, presence, presenceAt }));
      },
    ],
    [
      'POST',
      /^\/api\/presence$/,
      ({ body }) => {
        const { token, state } = body;
        if (typeof token !== 'string' || !TOKEN.test(token)) throw new HttpError(400, 'token must be the hex APNs device token');
        if (!['active', 'away'].includes(state)) throw new HttpError(400, 'state must be active or away');
        if (!notifier.setPresence(token.toLowerCase(), state)) throw new HttpError(404, 'not a registered macos device');
        return [204, null];
      },
    ],
    [
      'GET',
      /^\/api\/presence$/,
      ({ auth }) => {
        if (auth.via !== 'local') throw new HttpError(403, 'GET /api/presence is for local scripts only');
        return {
          macPresent: notifier.macPresent(),
          devices: store.listDevices().map(({ platform, token, presence, presenceAt }) => ({ platform, token: `…${token.slice(-6)}`, presence, presenceAt })),
          held: store.heldAlerts().map((row) => row.threadId),
        };
      },
    ],
    [
      'DELETE',
      /^\/api\/devices\/([0-9a-fA-F]+)$/,
      ({ params }) => {
        store.deleteDevice(params[0].toLowerCase());
        return [204, null];
      },
    ],
    [
      'POST',
      /^\/api\/push\/test$/,
      async ({ body, auth }) => {
        if (auth.via !== 'local') throw new HttpError(403, '/api/push/test is for local scripts only');
        if (body.bot !== undefined && (typeof body.bot !== 'string' || !Object.hasOwn(bots(), body.bot))) throw new HttpError(404, 'bot not found');
        return notifier.test({ title: body.title, body: body.body, bot: body.bot });
      },
    ],
    ['POST', /^\/api\/drain$/, () => runner.drain()],
    [
      // Probes dead-login benches with a real tiny claude call (see API.md, "Dead Claude logins").
      'POST',
      /^\/api\/accounts\/probe$/,
      async ({ body, auth }) => {
        if (auth.via !== 'local') throw new HttpError(403, '/api/accounts/probe is for local scripts only');
        if (body.account !== undefined && (typeof body.account !== 'string' || !body.account)) throw new HttpError(400, 'account must be an account name');
        if (body.account !== undefined && !loginAlerts.accountsFile().pool?.some((a) => a.name === body.account)) throw new HttpError(404, `unknown account ${JSON.stringify(body.account.slice(0, 60))}`);
        return { results: await loginAlerts.probeAccounts(body.account ? [body.account] : undefined) };
      },
    ],
    ['GET', /^\/api\/accounts\/logins$/, () => ({ logins: loginAlerts.logins() })],
    ['POST', /^\/api\/accounts\/([^/]+)\/login$/, ({ params }) => loginCall(() => loginAlerts.startLogin(params[0]))],
    ['POST', /^\/api\/accounts\/([^/]+)\/login\/code$/, ({ params, body }) => loginCall(() => loginAlerts.submitCode(params[0], body.code))],
    ['DELETE', /^\/api\/accounts\/([^/]+)\/login$/, ({ params }) => loginCall(() => loginAlerts.cancelLogin(params[0]))],
    [
      'POST',
      /^\/api\/pause$/,
      ({ body, auth }) => {
        if (auth.via !== 'local') throw new HttpError(403, '/api/pause is for local scripts only');
        if (body.minutes !== undefined && !(typeof body.minutes === 'number' && body.minutes > 0 && body.minutes <= 180)) throw new HttpError(400, 'minutes must be a number above 0 and at most 180');
        if (body.reason !== undefined && typeof body.reason !== 'string') throw new HttpError(400, 'reason must be a string');
        const paused = runner.pause({ minutes: body.minutes, reason: body.reason });
        return { pausedUntil: paused.until, reason: paused.reason };
      },
    ],
    [
      'POST',
      /^\/api\/resume$/,
      ({ auth }) => {
        if (auth.via !== 'local') throw new HttpError(403, '/api/resume is for local scripts only');
        runner.resume();
        return { pausedUntil: null };
      },
    ],
    [
      'POST',
      /^\/api\/runs$/,
      async ({ body, auth }) => {
        if (auth.via !== 'local') throw new HttpError(403, '/api/runs is for local scripts only');
        const wanted = body.source ?? 'schedule';
        if (!SOURCE.test(wanted)) throw new HttpError(400, 'source must be owner, schedule, heartbeat or bot:<bot-id>');
        const source = wanted === 'owner' ? OWNER_SOURCE : wanted;
        checkFlag(body.readOnly, 'readOnly');
        checkFlag(body.ephemeral, 'ephemeral');
        checkFlag(body.quiet, 'quiet');
        checkFlag(body.steveWaiting, 'steveWaiting');
        if (body.steveWaiting && !source.startsWith('bot:')) throw new HttpError(400, 'steveWaiting is for bot:<bot-id> sources only (a message from the owner is already first in the queue)');
        if (body.quiet && !body.threadId) throw new HttpError(400, 'quiet is for follow-ups only (needs threadId)');
        if (body.ephemeral && !body.wait) throw new HttpError(400, 'ephemeral needs wait: true (the reply is the only thing kept)');
        if (body.ephemeral && body.readOnly !== true) throw new HttpError(400, 'ephemeral needs readOnly: true');
        if (body.ephemeral && source === OWNER_SOURCE) throw new HttpError(400, 'ephemeral threads can\'t have source owner');
        if (body.ephemeral && body.threadId) throw new HttpError(400, 'ephemeral is for new threads only (threadId would delete an existing thread)');
        let thread;
        if (body.threadId) {
          thread = getThread(body.threadId);
          // Read-only is set when the thread is created: adding it later could race a live, full-tools process.
          if (thread.readOnly !== (body.readOnly ?? thread.readOnly)) throw new HttpError(400, `readOnly can only be set when the thread is created (thread ${thread.id} is ${thread.readOnly ? '' : 'not '}read-only)`);
          if (body.bot && body.bot !== thread.bot) throw new HttpError(400, `thread ${thread.id} belongs to ${thread.bot}`);
          checkModel(body.model);
          checkEffort(body.effort);
          checkFast(body.fast);
          const fields = {};
          if (body.model) Object.assign(fields, { model: body.model, modelPinned: source === OWNER_SOURCE });
          if (body.effort) fields.effort = body.effort;
          if (body.fast !== undefined) fields.fast = body.fast;
          if (body.title) Object.assign(fields, { title: String(body.title).slice(0, 200), titleSource: 'renamed' });
          const unarchive = thread.archived && !body.quiet && ['heartbeat', 'schedule'].includes(source) && isAlarm({ ...thread, ...fields });
          if (unarchive) fields.archived = false;
          store.updateThread(thread.id, fields);
          if (unarchive) runner.emitThread(thread.id);
        } else {
          // The parent is fixed when the thread is created; follow-ups to an existing thread keep it.
          const parentThreadId = body.parentThreadId || undefined;
          if (parentThreadId !== undefined && (typeof parentThreadId !== 'string' || !store.getThread(parentThreadId))) {
            throw new HttpError(400, `unknown parentThreadId ${parentThreadId}`);
          }
          thread = createThread({ ...body, source, parentThreadId });
        }
        let message;
        try {
          message = await addUserMessage(thread.id, { text: body.text, attachments: body.attachments, source, quiet: body.quiet, ownerAsk: body.steveWaiting });
        } catch (error) {
          if (!body.threadId) runner.removeThread(thread.id);
          throw error;
        }
        const outcome = body.wait ? runner.waitFor(message.id) : null;
        runner.enqueue(thread.id);
        if (!body.threadId && !body.ephemeral) startTitle(thread, message);
        if (!outcome) return [200, { threadId: thread.id, messageId: message.id }];
        const result = { messageId: message.id, ...(await outcome) };
        if (body.ephemeral) result.deleted = true;
        // The thread is deleted once its reply is in hand (thread.deleted fires). A NO_REPLY or a delete may have removed it already.
        if (body.ephemeral && store.getThread(thread.id)) runner.deleteThread(thread.id);
        return [200, result];
      },
    ],
  ];

  const server = createServer(async (req, res) => {
    const url = new URL(req.url, 'http://localhost');
    const auth = authorize(req, config.allowedLogins);
    const send = (status, data) => {
      if (res.headersSent) return res.end();
      if (status === 204 || data === null) {
        res.writeHead(status);
        return res.end();
      }
      const body = JSON.stringify(data);
      res.writeHead(status, { 'content-type': 'application/json; charset=utf-8', 'cache-control': 'no-store' });
      res.end(body);
    };
    try {
      if ('x-pingu-share' in req.headers) throw new HttpError(403, 'forbidden');
      if (req.method === 'GET' && url.pathname === '/api/health') {
        return send(200, { ok: true, version: VERSION, hostName: config.hostName ?? hostname(), via: auth.via, user: auth.user ?? null, authorized: auth.ok, paused: runner.paused(), draining: runner.paused() !== null, ...(auth.ok ? { activeRuns: [...runner.active.keys()], runCaps: runCaps(config), sharing: shares.status().on } : {}) });
      }
      if (!auth.ok) throw new HttpError(403, auth.via === 'tailscale' ? 'this Tailscale login is not allowed' : 'forbidden');
      if (req.method === 'GET' && url.pathname === '/api/events') return openStream(req, res);
      for (const [method, pattern, handler] of routes) {
        const match = url.pathname.match(pattern);
        if (!match) continue;
        if (req.method !== method) continue;
        const jsonBody = method === 'POST' || method === 'PATCH' || (method === 'PUT' && !url.pathname.startsWith('/api/uploads/'));
        const body = jsonBody ? await readBody(req) : {};
        const out = await handler({ params: match.slice(1), query: url.searchParams, body, auth, req });
        if (out instanceof Raw) {
          res.writeHead(out.status, out.headers);
          if (typeof out.body?.pipe === 'function') return pipeline(out.body, res, () => {}); // a file: streamed, torn down if the client goes
          return res.end(out.body);
        }
        return Array.isArray(out) && typeof out[0] === 'number' ? send(out[0], out[1]) : send(200, out);
      }
      const known = routes.some(([, pattern]) => pattern.test(url.pathname));
      throw new HttpError(known ? 405 : 404, known ? 'method not allowed' : 'not found');
    } catch (error) {
      if (!(error instanceof HttpError)) console.error('pingu: request failed', req.method, url.pathname, error);
      else if (url.pathname.startsWith('/api/devices') || url.pathname.startsWith('/api/presence')) console.log(`pingu: ${req.method} ${url.pathname.slice(0, 13)} rejected: ${error.status} ${error.message}`);
      send(error.status ?? 500, error instanceof HttpError ? (error.body ?? { error: error.message }) : { error: 'internal error' });
    }
  });
  server.requestTimeout = 0; // /api/runs with wait can take hours (localhost only)
  server.headersTimeout = 60_000;

  function openStream(req, res) {
    res.writeHead(200, {
      'content-type': 'text/event-stream; charset=utf-8',
      'cache-control': 'no-cache, no-transform',
      connection: 'keep-alive',
      'x-accel-buffering': 'no',
    });
    res.write('retry: 3000\n\n');
    res.write('event: ping\ndata: {}\n\n');
    res.write(`event: server.status\ndata: ${JSON.stringify(runner.serverStatus())}\n\n`);
    res.write(`event: accounts.logins\ndata: ${JSON.stringify({ logins: loginAlerts.logins() })}\n\n`);
    clients.add(res);
    req.on('close', () => clients.delete(res));
  }

  async function readBody(req) {
    let size = 0;
    const chunks = [];
    for await (const chunk of req) {
      size += chunk.length;
      if (size > MAX_BODY) throw new HttpError(413, 'body too large');
      chunks.push(chunk);
    }
    if (!size) return {};
    try {
      const body = JSON.parse(Buffer.concat(chunks).toString('utf8'));
      if (!body || typeof body !== 'object' || Array.isArray(body)) throw new Error();
      return body;
    } catch {
      throw new HttpError(400, 'body must be a JSON object');
    }
  }

  armSnooze();
  artifacts.start();
  const shareServer = createShareServer({ config, store, shares, artifacts });

  return {
    server,
    store,
    runner,
    titler,
    voice,
    uploads,
    sweepUploads,
    artifacts,
    shares,
    shareServer,
    bus,
    notifier,
    listen(port = config.port, host = config.host) {
      return new Promise((resolve) =>
        server.listen(port, host, () => {
          config.boundPort = server.address().port;
          resolve(config.boundPort);
        }),
      );
    },
    listenShare(port = config.sharePort) {
      return new Promise((resolve, reject) => {
        shareServer.once('error', reject);
        shareServer.listen(port, '127.0.0.1', () => {
          config.boundSharePort = shareServer.address().port;
          resolve(config.boundSharePort);
        });
      });
    },
    close() {
      closed = true;
      clearTimeout(snoozeTimer);
      clearInterval(ping);
      clearInterval(uploadSweep);
      runner.shutdown();
      titler.shutdown();
      loginAlerts.shutdown();
      voice.close();
      notifier.close();
      artifacts.close();
      shares.close();
      shareServer.closeAllConnections?.();
      if (shareServer.listening) shareServer.close();
      for (const res of clients) res.end();
      clients.clear();
      server.closeAllConnections?.();
      return new Promise((resolve) => server.close(() => {
        store.close();
        resolve();
      }));
    },
  };
}
