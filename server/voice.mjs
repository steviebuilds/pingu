// Voice notes: attachments with a `voice` field are transcribed locally (PINGU_TRANSCRIBE_CMD, one job at a
// time) before the bot's run starts. See "Voice notes" in API.md.
import { spawn } from 'node:child_process';
import { basename, extname } from 'node:path';

const log = (...args) => console.log('pingu:', ...args);

const MAX_LEVELS = 120;
const MAX_DIAG = 2000;
const MAX_DURATION_SEC = 24 * 3600;
const STDERR_TAIL = 300;
const MAX_OUTPUT = 1024 * 1024;
const WARM_EVERY_MS = 30_000;
const DEFAULT_TIMEOUT_MS = 120_000;
const DEFAULT_LEVEL_TIMEOUT_MS = 30_000;

// The script may start a resident model daemon on demand.
const scriptEnv = () => ({ ...process.env, PINGU_ASR_AUTOSTART: '1' });

export function parseVoice(voice) {
  if (!voice || typeof voice !== 'object' || Array.isArray(voice)) return undefined;
  const sec = Number(voice.durationSec);
  const durationSec = Number.isFinite(sec) ? Math.min(Math.max(sec, 0), MAX_DURATION_SEC) : 0;
  const { levels, diag } = voice;
  const valid = Array.isArray(levels) && levels.length > 0 && levels.every((n) => typeof n === 'number' && Number.isFinite(n));
  return {
    durationSec,
    ...(valid ? { levels: levels.slice(0, MAX_LEVELS).map((n) => Math.min(Math.max(n, 0), 1)) } : {}),
    ...(typeof diag === 'string' && diag ? { diag: diag.slice(0, MAX_DIAG) } : {}),
  };
}

export const hasVoice = (attachments) => Array.isArray(attachments) && attachments.some((a) => parseVoice(a?.voice));

const levelledPath = (path) => {
  const ext = extname(path);
  return `${path.slice(0, path.length - ext.length)}-lvl${ext}`;
};

const levelledFile = (path, threadId) => {
  const levelled = levelledPath(path);
  return { path: levelled, url: `/api/attachments/${threadId}/${basename(levelled)}` };
};

export function formatDuration(sec) {
  const total = Math.max(0, Math.round(Number(sec) || 0));
  return `${Math.floor(total / 60)}:${String(total % 60).padStart(2, '0')}`;
}

// What the bot reads for one voice attachment (its path goes on the next line).
export function voiceLine(voice) {
  const label = `Voice note, ${formatDuration(voice.durationSec)}`;
  if (voice.status === 'done') return `[${label}] ${voice.transcript?.trim() || '(no speech heard)'}`;
  return `[${label}, transcription ${voice.status === 'failed' ? 'failed' : 'unavailable'}: ${voice.error || 'no transcript'}]`;
}

const parseTranscript = (lines) => {
  const out = JSON.parse(lines[lines.length - 1]);
  if (typeof out?.text !== 'string') throw new Error('no text');
  return { text: out.text, durationSec: out.durationSec };
};

const parseLevel = (lines) => {
  const { lufs, gainDb } = JSON.parse(lines[lines.length - 1]);
  if (!Number.isFinite(gainDb)) throw new Error('no gainDb');
  return { ...(Number.isFinite(lufs) ? { lufs } : {}), gainDb };
};

// Runs the transcriber command, one job at a time, oldest first.
export class Transcriber {
  constructor({ cmd, timeoutMs = DEFAULT_TIMEOUT_MS, levelCmd = '', levelTimeoutMs = DEFAULT_LEVEL_TIMEOUT_MS }) {
    // A non-numeric or non-positive timeout (a typo in PINGU_TRANSCRIBE_TIMEOUT_MS) would time every job out at once.
    if (!Number.isFinite(timeoutMs) || timeoutMs <= 0) {
      log(`transcribe timeout ${JSON.stringify(timeoutMs)} is not a positive number of milliseconds; using ${DEFAULT_TIMEOUT_MS}`);
      timeoutMs = DEFAULT_TIMEOUT_MS;
    }
    Object.assign(this, { cmd, timeoutMs, levelCmd, levelTimeoutMs });
    this.jobs = [];
    this.current = null;
    this.closed = false;
    this.warmedAt = 0;
    this.warmFailed = false;
  }

  // Resolves { text, durationSec? } or rejects with an Error whose message is short enough to show.
  // `key` (a thread id) lets cancel() drop the job.
  run(audioPath, key) {
    return this.enqueue({ audioPath, key, cmd: this.cmd, timeoutMs: this.timeoutMs, what: 'transcribe', parse: parseTranscript });
  }

  level(audioPath, outPath, key) {
    return this.enqueue({ audioPath, args: [audioPath, outPath], key, cmd: this.levelCmd, timeoutMs: this.levelTimeoutMs, what: 'level', parse: parseLevel });
  }

  enqueue(job) {
    return new Promise((resolve, reject) => {
      this.jobs.push({ ...job, resolve, reject });
      this.pump();
    });
  }

  pump() {
    if (this.current || this.closed) return;
    const job = this.jobs.shift();
    if (!job) return;
    this.current = job;
    this.exec(job)
      .then(job.resolve, job.reject)
      .finally(() => {
        this.current = null;
        this.pump();
      });
  }

  // Own process group, so a wrapper script's children (the model) die with it, as with the claude runs.
  // (execFile ignores `detached`, hence spawn.) The model daemon the script may start lives in its own session.
  exec(job) {
    return new Promise((resolve, reject) => {
      let stdout = '';
      let stderr = '';
      let settled = false;
      const finish = (error) => {
        if (settled) return;
        settled = true;
        clearTimeout(job.timer);
        const tail = stderr.trim().slice(-STDERR_TAIL);
        if (error) {
          if (tail) log(`${job.what} failed: ${tail}`);
          if (job.cancelled) return reject(new Error('cancelled'));
          if (error.code === 'ENOENT' || error.code === 'EACCES') return reject(new Error(`${job.what === 'level' ? 'level command' : 'transcriber'} not runnable (${error.code})`));
          if (job.timedOut) return reject(new Error(`timed out after ${Math.round(job.timeoutMs / 1000)}s${tail ? `: ${tail}` : ''}`));
          return reject(new Error(tail || error.message));
        }
        try {
          const lines = stdout.trim().split('\n');
          resolve(job.parse(lines));
        } catch {
          log(`${job.what} gave unusable output: ${stdout.slice(0, 200)}`);
          reject(new Error(`${job.what === 'level' ? 'level command' : 'transcriber'} output was not the expected JSON`));
        }
      };
      const child = spawn(job.cmd, job.args ?? [job.audioPath], { detached: true, env: scriptEnv(), stdio: ['ignore', 'pipe', 'pipe'] });
      job.child = child;
      // Only once the process exists: a spawn that throws would otherwise leave this timer running with nothing to kill.
      job.timer = setTimeout(() => {
        job.timedOut = true;
        this.kill(job);
      }, job.timeoutMs);
      child.stdout.on('data', (d) => (stdout = (stdout + d).slice(-MAX_OUTPUT)));
      child.stderr.on('data', (d) => (stderr = (stderr + d).slice(-MAX_OUTPUT)));
      child.on('error', finish);
      // 'close' waits for every holder of the pipes; a daemon that inherited them must not stall the queue.
      child.on('exit', (code, signal) => {
        const failure = code === 0 ? undefined : Object.assign(new Error(`exited with code ${code ?? signal}`), { code });
        setTimeout(() => finish(failure), 500).unref();
        child.on('close', () => finish(failure));
      });
    });
  }

  // Fire and forget: `cmd --warm` loads the model ahead of the first note. At most once per WARM_EVERY_MS.
  // A failure is logged once per streak: a clean exit ends the streak, so a later breakage is logged again.
  warm() {
    if (this.closed || Date.now() - this.warmedAt < WARM_EVERY_MS) return;
    this.warmedAt = Date.now();
    const complain = (why) => {
      if (this.warmFailed) return;
      this.warmFailed = true;
      log(`transcriber warm-up failed: ${why}`);
    };
    try {
      const child = spawn(this.cmd, ['--warm'], { detached: true, env: scriptEnv(), stdio: 'ignore' });
      child.on('error', (error) => complain(error.message));
      child.on('exit', (code) => {
        if (code) complain(`exit ${code}`);
        else if (code === 0) this.warmFailed = false;
      });
      child.unref();
    } catch (error) {
      complain(error.message);
    }
  }

  kill(job) {
    try {
      process.kill(-job.child.pid, 'SIGKILL');
    } catch {
      job.child?.kill('SIGKILL');
    }
  }

  // Drops the queued jobs with this key and kills the running one.
  cancel(key) {
    for (const job of this.jobs.filter((j) => j.key === key)) {
      this.jobs.splice(this.jobs.indexOf(job), 1);
      job.reject(new Error('cancelled'));
    }
    if (this.current?.key === key) {
      this.current.cancelled = true;
      this.kill(this.current);
    }
  }

  close() {
    this.closed = true;
    for (const job of this.jobs.splice(0)) job.reject(new Error('server shutting down'));
    if (this.current) {
      this.current.cancelled = true;
      this.kill(this.current);
    }
  }
}

// Ties transcription to messages: updates the attachment's meta, announces it, and releases the message
// to the run queue (pending 5 -> 1) once every voice attachment on it is done or failed.
export class Voice {
  constructor({ config, store, bus, runner }) {
    Object.assign(this, { store, bus, runner });
    this.transcriber = new Transcriber({ cmd: config.transcribeCmd, timeoutMs: config.transcribeTimeoutMs, levelCmd: config.voiceLevelCmd });
    this.running = new Map(); // messageId -> promise of the message once its transcription is over
    this.closed = false;
    // After a restart, notes that were mid-transcription go through again.
    bus.on('recovered', () => this.resume());
    bus.on('thread.deleted', ({ id }) => this.transcriber.cancel(id));
  }

  // Starts a job per attachment still transcribing. Never rejects.
  start(message) {
    const jobs = (message.meta.attachments ?? []).flatMap((a, index) =>
      a.voice?.status === 'transcribing' ? [this.transcribe(message, index).catch((error) => log(`voice note ${message.id} not recorded: ${error.message}`))] : [],
    );
    const done = Promise.all(jobs).then(() => this.settle(message.id));
    this.running.set(message.id, done);
    done.finally(() => this.running.delete(message.id));
    return done;
  }

  // Resolves with the message once its transcription is over (at once when it isn't transcribing).
  whenDone(messageId) {
    return this.running.get(messageId) ?? Promise.resolve(this.store.getMessage(messageId));
  }

  resume() {
    for (const message of this.store.waitingTranscripts()) if (!this.running.has(message.id)) this.start(message);
  }

  async level({ path, voice }, threadId) {
    if (!this.transcriber.levelCmd || Number.isFinite(voice?.gainDb)) return {};
    try {
      return await this.transcriber.level(path, levelledPath(path), threadId);
    } catch (error) {
      if (['cancelled', 'server shutting down'].includes(error.message)) throw error;
      log(`voice level failed for ${path}: ${error.message}`);
      return {};
    }
  }

  async transcribe({ id: messageId, threadId, meta }, index) {
    let voice;
    let file;
    try {
      const level = await this.level(meta.attachments[index], threadId);
      if (level.gainDb > 0) file = levelledFile(meta.attachments[index].path, threadId);
      const { text, durationSec } = await this.transcriber.run(file?.path ?? meta.attachments[index].path, threadId);
      voice = { status: 'done', transcript: text.trim(), ...level, ...(Number(durationSec) > 0 ? { durationSec: Number(durationSec) } : {}) };
    } catch (error) {
      log(`voice note ${messageId} failed: ${error.message}`);
      voice = { status: 'failed', error: error.message.slice(0, 200) };
    }
    if (this.closed) return; // shutting down: the note stays waiting and is transcribed again on the next start
    const message = this.store.getMessage(messageId);
    if (!message) return; // the thread was deleted meanwhile
    const attachments = message.meta.attachments.map((a, i) => (i === index ? { ...a, ...file, voice: { ...a.voice, ...voice } } : a));
    this.bus.emit('message.updated', this.store.updateMessage(messageId, { meta: { attachments } }));
  }

  // Every job is over (done, failed or not recordable): the message joins the queue exactly as a new message
  // would, whatever went wrong on the way, so a note is never stuck.
  settle(messageId) {
    if (this.closed) return undefined;
    try {
      const message = this.store.getMessage(messageId);
      if (message && this.store.releaseTranscript(messageId)) this.runner.enqueue(message.threadId);
      return this.store.getMessage(messageId);
    } catch (error) {
      log(`voice note ${messageId} could not be released: ${error.message}`);
      return undefined;
    }
  }

  warm() {
    this.transcriber.warm();
  }

  close() {
    this.closed = true;
    this.transcriber.close();
  }
}
