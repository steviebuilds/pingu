import { homedir } from 'node:os';
import { realpathSync, readFileSync, writeFileSync, renameSync, mkdirSync, existsSync, openSync, closeSync, statSync, unlinkSync, appendFileSync, readdirSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { spawn } from 'node:child_process';

export const HERE = dirname(fileURLToPath(import.meta.url));
export const ENGINE = resolve(HERE, '..', '..');
export const DATA = realpathOrSelf(process.env.NOTICE_ROOT || process.env.PINGU_DATA_DIR || process.env.PINGU_CREW_DIR || join(homedir(), '.pingu'));
export const ROOT = DATA;

function realpathOrSelf(p) {
  try { return realpathSync(p); } catch { return resolve(p); }
}

// Defaults for config.filter. config.json may override any of them.
export const FILTER_DEFAULTS = {
  immediateScore: 0.45,       // score = urgency x confidence x impact/3
  immediateConfidence: 0.6,
  digestScore: 0.15,
  digestMinImpact: 2,         // a customer-facing contradiction with no deadline still reaches the daily digest
  digestMinConfidence: 0.6,
  urgentHours: 12,
  wanderPerPass: 1,
  wanderRunsPerDay: 3,
  wanderRecheckDays: 14,      // an unchanged surface is not deep-checked again for this long
  wanderMaxDays: 30,
  maxBundlesPerPass: 2,
  maxItemsPerBundle: 12,
  pendingCap: 30,
  feedRunsPerDayPerBusiness: 8,
  bundleMaxBytes: 150000,
  readerModel: 'claude-opus-5-5',
  readerEffort: 'medium',
  readerTimeoutMin: 25,
  lockStaleMin: 40,
  bundleKeepDays: 14,
  attemptsBeforeQueue: 2,     // failed reads before an item is queued instead of retried
  fixedGraceHours: 24,
  logKeepDays: 30,
  jsonlKeepLines: 2000,
};

export function loadConfig(file = process.env.NOTICE_CONFIG || join(DATA, 'notice.json')) {
  const cfg = JSON.parse(readFileSync(file, 'utf8'));
  cfg.filter = { ...FILTER_DEFAULTS, ...(cfg.filter || {}) };
  return cfg;
}

export function stateDir() {
  return process.env.NOTICE_STATE || join(ROOT, 'state', 'notice');
}

// All files under one state dir, so a replay can point everything at a temp dir.
export function statePaths(dir = stateDir()) {
  return {
    dir,
    feed: join(dir, 'feed'),
    pending: join(dir, 'pending'),
    bundles: join(dir, 'bundles'),
    logs: join(dir, 'logs'),
    wander: join(dir, 'wander.json'),
    ledger: join(dir, 'ledger.json'),
    dropped: join(dir, 'dropped.jsonl'),
    runs: join(dir, 'runs.jsonl'),
    outbox: join(dir, 'outbox'),
    digest: join(dir, 'digest.md'),
    queuePending: join(dir, 'queue-pending.txt'),
  };
}

export function readJson(file, fallback) {
  try { return JSON.parse(readFileSync(file, 'utf8')); } catch { return fallback; }
}

export function writeJsonAtomic(file, data) {
  mkdirSync(dirname(file), { recursive: true });
  const tmp = `${file}.${process.pid}.tmp`;
  writeFileSync(tmp, JSON.stringify(data, null, 2) + '\n');
  renameSync(tmp, file);
}

export function appendLine(file, line) {
  mkdirSync(dirname(file), { recursive: true });
  appendFileSync(file, line.endsWith('\n') ? line : line + '\n');
}

// For files that pruneJsonl also rewrites (runs.jsonl, dropped.jsonl).
export function appendLocked(file, line) { withLock(file, () => appendLine(file, line)); }

// pruneJsonl(file, now, { days, lines }): keeps lines whose "at" is within `days` and at most the last `lines`.
export function pruneJsonl(file, now, { days = 30, lines = 2000 } = {}) {
  if (!existsSync(file)) return 0;
  return withLock(file, () => {
    const all = readFileSync(file, 'utf8').split('\n').filter(Boolean);
    const cutoff = now.getTime() - days * DAY;
    const keep = all.filter((l) => { try { const t = new Date(JSON.parse(l).at).getTime(); return !Number.isFinite(t) || t >= cutoff; } catch { return false; } }).slice(-lines);
    if (keep.length !== all.length) writeFileSync(file, keep.length ? keep.join('\n') + '\n' : '');
    return all.length - keep.length;
  });
}

export function readText(file, fallback = '') {
  try { return readFileSync(file, 'utf8'); } catch { return fallback; }
}

// withLock(file, fn): runs fn while holding file.lock (O_EXCL), waiting up to 10 s; a lock older
// than 30 s is stale. Synchronous fn only: every state file is small.
export function withLock(file, fn) {
  const lock = `${file}.lock`;
  mkdirSync(dirname(lock), { recursive: true });
  const t0 = Date.now();
  for (;;) {
    try { closeSync(openSync(lock, 'wx')); break; } catch (e) {
      if (e.code !== 'EEXIST') throw e;
      try { if (Date.now() - statSync(lock).mtimeMs > 30000) unlinkSync(lock); } catch { /* raced */ }
      if (Date.now() - t0 > 10000) throw new Error(`lock timeout: ${lock}`);
      Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 25);
    }
  }
  try { return fn(); } finally { try { unlinkSync(lock); } catch { /* gone */ } }
}

export const HOUR = 3600_000;
export const DAY = 24 * HOUR;

export function tz() { return process.env.PINGU_TZ || 'UTC'; }

export function fmtZone(d, zone = tz()) {
  const date = d instanceof Date ? d : new Date(d);
  if (Number.isNaN(date.getTime())) return String(d);
  try {
    return new Intl.DateTimeFormat('en-GB', { timeZone: zone, weekday: 'short', day: 'numeric', month: 'short', hour: '2-digit', minute: '2-digit', hourCycle: 'h23', timeZoneName: 'short' }).format(date);
  } catch { return date.toISOString(); }
}

// inHours(date, now): "in 21 h", "3 h ago", "now".
export function inHours(d, now) {
  const h = (new Date(d).getTime() - now.getTime()) / HOUR;
  if (!Number.isFinite(h)) return '';
  if (Math.abs(h) < 1) return h >= 0 ? 'in under 1 h' : 'under 1 h ago';
  const r = Math.round(Math.abs(h));
  if (r >= 72) { const days = Math.round(r / 24); return h >= 0 ? `in ${days} days` : `${days} days ago`; }
  return h >= 0 ? `in ${r} h` : `${r} h ago`;
}

export function stamp(d) {
  return d.toISOString().replace(/[-:]/g, '').replace(/\.\d+Z$/, 'Z');
}

export function dayStr(d, zone = tz()) {
  try { return new Intl.DateTimeFormat('en-CA', { timeZone: zone, year: 'numeric', month: '2-digit', day: '2-digit' }).format(d); }
  catch { return d.toISOString().slice(0, 10); }
}

export function fmtClock(d, zone = tz()) {
  try { return new Intl.DateTimeFormat('en-GB', { timeZone: zone, hour: '2-digit', minute: '2-digit', hourCycle: 'h23', timeZoneName: 'short' }).format(d); }
  catch { return d.toISOString().slice(11, 16) + ' UTC'; }
}

export function hourIn(d, zone = tz()) {
  try { return Number(new Intl.DateTimeFormat('en-GB', { timeZone: zone, hour: '2-digit', hourCycle: 'h23' }).format(d)); }
  catch { return d.getUTCHours(); }
}

export function quietNow(now = new Date()) {
  if (process.env.NOTICE_QUIET === '1') return true;
  const h = hourIn(now);
  return h >= Number(process.env.QUIET_FROM ?? 22) || h < Number(process.env.QUIET_TO ?? 7);
}
export function awayFile() {
  const home = process.env.HOME || '/nonexistent';
  const raw = process.env.PINGU_AWAY_FILE || join(home, '.pingu-away');
  return raw.replace(/^(~|\$HOME|\$\{HOME\})(?=\/|$)/, home);
}
export function awayNow() {
  if (process.env.NOTICE_AWAY === '1') return true;
  return existsSync(awayFile());
}

// Text written by the reader is data. Before it goes into a message, outbox, digest or queue it is
// flattened to one line, stripped of control characters, length-capped and stripped of anything
// that could close or open an HTML comment.
export function clean(s, max = 200) {
  let t = String(s ?? '').replace(/[\u0000-\u001f\u007f\u200b-\u200f\u2028\u2029\ufeff]+/g, ' ').replace(/\s+/g, ' ').trim();
  t = t.replace(/<!--/g, '&lt;!--').replace(/-->/g, '--&gt;');
  return t.length > max ? t.slice(0, max - 1) + '…' : t;
}

// cleanBlock(s, max): for a draft message. Keeps line breaks, drops control characters, neutralises
// comment markers, code fences and headings (so it cannot fake structure around it).
export function cleanBlock(s, max = 1500) {
  let t = String(s ?? '').replace(/\r\n?/g, '\n').replace(/[\u0000-\u0008\u000b-\u001f\u007f\u200b-\u200f\u2028\u2029\ufeff]+/g, ' ');
  t = t.replace(/<!--/g, '&lt;!--').replace(/-->/g, '--&gt;').replace(/```/g, "'''").replace(/^([ \t]*)#/gm, '$1 #').trim();
  return t.length > max ? t.slice(0, max - 1) + '…' : t;
}

export function safeOwner(s) {
  const t = String(s ?? '').trim();
  return /^[\w .@'+-]{1,80}$/.test(t) ? t : null;
}

// run(cmd, args, { input, timeoutMs, env, cwd }) → { code, stdout, stderr }. Never throws.
// This is the runner handed to collectFeed (an assumption about its `run` contract; see the notes).
export function run(cmd, args = [], { input, timeoutMs = 60000, env, cwd } = {}) {
  return new Promise((resolveRun) => {
    let stdout = '', stderr = '', done = false, timer;
    const finish = (r) => { if (!done) { done = true; clearTimeout(timer); resolveRun(r); } };
    let child;
    try { child = spawn(cmd, args, { env: env ? { ...process.env, ...env } : process.env, cwd, stdio: ['pipe', 'pipe', 'pipe'] }); }
    catch (e) { return finish({ code: -1, stdout, stderr: String(e.message) }); }
    timer = setTimeout(() => { try { child.kill('SIGKILL'); } catch { /* gone */ } finish({ code: -2, stdout, stderr: stderr + '\n(timeout)' }); }, timeoutMs);
    child.stdout.on('data', (c) => { stdout += c; });
    child.stderr.on('data', (c) => { stderr += c; });
    child.on('error', (e) => finish({ code: -1, stdout, stderr: String(e.message) }));
    child.on('close', (code) => finish({ code: code ?? -1, stdout, stderr }));
    child.stdin.on('error', () => {});
    child.stdin.end(input ?? '');
  });
}

// Seeded RNG (mulberry32) for deterministic wander picks in tests.
export function seededRng(seed) {
  let a = seed >>> 0;
  return () => {
    a = (a + 0x6D2B79F5) >>> 0;
    let t = a;
    t = Math.imul(t ^ (t >>> 15), t | 1);
    t ^= t + Math.imul(t ^ (t >>> 7), t | 61);
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

export function listDir(dir) { try { return readdirSync(dir); } catch { return []; } }
export { existsSync, join, resolve, dirname, mkdirSync, writeFileSync, readFileSync };
