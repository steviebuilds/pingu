import { createHash } from 'node:crypto';
import { existsSync, lstatSync, mkdirSync, readFileSync, realpathSync, renameSync, rmSync, statSync, watch, writeFileSync } from 'node:fs';
import { basename, dirname, isAbsolute, join, normalize, relative, resolve, sep } from 'node:path';
import { DEFAULT_LEAD_BOT } from './config.mjs';
import { merge3 } from './merge.mjs';
import { previewOf } from './store.mjs';
import { OWNER_SOURCE } from './thread-rules.mjs';

export const MAX_VERSIONS = 200;
const WATCH_DEBOUNCE_MS = 300;
const WATCH_RETRY_MS = 500;
const WATCH_RETRY_MAX_MS = 30_000;
const ID = /^[a-z0-9-]{1,60}$/;
const BY = new RegExp(`^(${OWNER_SOURCE}|bot:[a-z0-9-]+)$`);
export const validBy = (by) => typeof by === 'string' && BY.test(by);

export class ArtifactError extends Error {
  constructor(status, message) {
    super(message);
    this.status = status;
  }
}

const sha256 = (text) => createHash('sha256').update(text).digest('hex');
const slugOf = (title) => title.toLowerCase().replace(/[^a-z0-9]+/g, '-').replace(/^-+|-+$/g, '').slice(0, 60).replace(/-+$/, '') || 'artifact';
const isFile = (path) => {
  try {
    return statSync(path).isFile();
  } catch {
    return false;
  }
};

export class Artifacts {
  constructor({ config, store, bus, loadBots }) {
    Object.assign(this, { config, store, bus, loadBots });
    this.watchers = new Map();
    this.closed = false;
  }

  root() {
    try {
      return realpathSync(this.config.dataDir);
    } catch {
      return resolve(this.config.dataDir);
    }
  }

  resolvePath(rel) {
    const bad = (why) => new ArtifactError(400, `invalid path: ${why}`);
    if (typeof rel !== 'string' || !rel || rel.includes('\0') || rel.includes('\\')) throw bad('must be a relative path');
    if (isAbsolute(rel) || normalize(rel) !== rel || rel.split('/').includes('..')) throw bad('must be relative, inside the data directory');
    if (!/[^/]\.md$/i.test(rel)) throw bad('must end in .md');
    const forbidden = (segments) => segments[0] === 'state' || segments.includes('.git');
    if (forbidden(rel.split('/'))) throw bad('state/ and .git are not allowed');
    const root = this.root();
    const abs = join(root, rel);
    let probe = abs;
    for (;;) {
      try {
        lstatSync(probe);
        break;
      } catch {
        if (probe === root) break;
        probe = dirname(probe);
      }
    }
    let real;
    try {
      real = realpathSync(probe);
    } catch {
      throw bad('does not resolve');
    }
    const inside = relative(root, real);
    if (inside.startsWith('..') || isAbsolute(inside)) throw bad('resolves outside the data directory');
    if (forbidden(inside.split(sep))) throw bad('resolves into state/ or .git');
    return abs;
  }

  view(row, content, abs = this.resolvePathQuiet(row.path)) {
    return {
      id: row.id,
      title: row.title,
      path: row.path,
      absPath: abs,
      bot: row.bot,
      version: row.version,
      sha: row.sha,
      size: Buffer.byteLength(content),
      updatedAt: row.updatedAt,
      updatedBy: row.updatedBy,
      createdAt: row.createdAt,
      chatThreadId: row.chatThreadId && this.store.getThread(row.chatThreadId) ? row.chatThreadId : null,
      archived: row.archived,
      preview: previewOf(content.replace(/^#{1,6}\s*/gm, '')),
    };
  }

  resolvePathQuiet(rel) {
    try {
      return this.resolvePath(rel);
    } catch {
      return join(this.root(), rel);
    }
  }

  emitUpdated(row, content) {
    this.bus.emit('artifact.updated', { artifact: this.view(row, content) });
  }

  row(id) {
    const row = this.store.getArtifactRow(id);
    if (!row) throw new ArtifactError(404, 'artifact not found');
    return row;
  }

  latestContent(row) {
    return this.store.artifactVersion(row.id, row.version)?.content ?? '';
  }

  sync(row) {
    let abs;
    let text;
    try {
      abs = this.resolvePath(row.path);
      text = readFileSync(abs, 'utf8');
    } catch {
      return { row, content: this.latestContent(row) };
    }
    const sha = sha256(text);
    if (sha === row.sha) return { row, content: text };
    const updated = this.store.addArtifactVersion(row.id, { content: text, sha, by: 'file' }, MAX_VERSIONS);
    this.emitUpdated(updated, text);
    return { row: updated, content: text };
  }

  load(id) {
    return this.sync(this.row(id));
  }

  list({ archived = false } = {}) {
    return this.store.artifactRows({ archived }).map((row) => {
      const loaded = this.sync(row);
      return this.view(loaded.row, loaded.content);
    }).sort((a, b) => (a.updatedAt < b.updatedAt ? 1 : a.updatedAt > b.updatedAt ? -1 : 0));
  }

  get(id) {
    const { row, content } = this.load(id);
    return { artifact: this.view(row, content), content };
  }

  versions(id, limit = 50) {
    this.load(id);
    return { versions: this.store.artifactVersions(id, limit) };
  }

  version(id, n) {
    this.load(id);
    const found = this.store.artifactVersion(id, n);
    if (!found) throw new ArtifactError(404, 'version not found');
    return { version: found.version, content: found.content, updatedBy: found.updatedBy, createdAt: found.createdAt };
  }

  snapshot(id) {
    const row = this.store.getArtifactRow(id);
    if (!row) return null;
    const loaded = this.sync(row);
    return { ...loaded, abs: this.resolvePathQuiet(row.path) };
  }

  checkBot(bot) {
    if (typeof bot !== 'string' || !Object.hasOwn(this.loadBots(), bot)) throw new ArtifactError(400, 'unknown bot');
  }

  create({ title, id, path, bot, content, by }) {
    if (typeof title !== 'string' || !title.trim()) throw new ArtifactError(400, 'title is required');
    title = title.trim().slice(0, 200);
    if (content !== undefined && typeof content !== 'string') throw new ArtifactError(400, 'content must be a string');
    if (id !== undefined && (typeof id !== 'string' || !ID.test(id))) throw new ArtifactError(400, 'id must be 1 to 60 characters of a-z, 0-9 and -');
    if (path !== undefined && typeof path !== 'string') throw new ArtifactError(400, 'path must be a string');
    if (bot !== undefined) this.checkBot(bot);
    if (id !== undefined && this.store.getArtifactRow(id)) throw new ArtifactError(409, 'an artifact with this id exists');
    if (id === undefined) {
      const slug = slugOf(title);
      for (let n = 1; ; n++) {
        id = n === 1 ? slug : `${slug.slice(0, 56)}-${n}`;
        if (!this.store.getArtifactRow(id) && (path !== undefined || !isFile(this.resolvePathQuiet(`artifacts/${id}.md`)))) break;
      }
    }
    path ??= `artifacts/${id}.md`;
    const abs = this.resolvePath(path);
    if (this.store.artifactRowByPath(path)) throw new ArtifactError(409, 'this path is already an artifact');
    let text;
    if (existsSync(abs)) {
      if (!isFile(abs)) throw new ArtifactError(400, 'invalid path: not a file');
      if (content !== undefined) throw new ArtifactError(409, 'a file already exists at this path');
      text = readFileSync(abs, 'utf8');
    } else {
      text = content ?? '';
      writeAtomic(abs, text);
    }
    const row = this.store.insertArtifact({ id, title, path, bot: bot ?? this.config.leadBot ?? DEFAULT_LEAD_BOT, content: text, sha: sha256(text), by: by ?? OWNER_SOURCE });
    this.watchDir(abs);
    this.emitUpdated(row, text);
    return { artifact: this.view(row, text), content: text };
  }

  write(id, { content, baseVersion, by }) {
    if (typeof content !== 'string') throw new ArtifactError(400, 'content must be a string');
    if (baseVersion === undefined || baseVersion === null) throw new ArtifactError(400, 'baseVersion is required');
    if (!Number.isInteger(baseVersion) || baseVersion < 1) throw new ArtifactError(400, 'baseVersion must be a positive integer');
    const { row, content: current } = this.load(id);
    if (baseVersion > row.version) throw new ArtifactError(400, `baseVersion ${baseVersion} is ahead of version ${row.version}`);
    const shown = (r, text) => this.view(r, text);
    if (content === current) return { artifact: shown(row, current), content: current, merged: false };
    let next = content;
    let merged = false;
    if (baseVersion < row.version) {
      const base = this.store.artifactVersion(id, baseVersion);
      const result = base ? merge3(base.content, content, current) : null;
      if (result === null) return { conflict: true, artifact: shown(row, current), content: current };
      if (result === current) return { artifact: shown(row, current), content: current, merged: true };
      next = result;
      merged = true;
    }
    const abs = this.resolvePath(row.path);
    writeAtomic(abs, next);
    this.watchDir(abs);
    const updated = this.store.addArtifactVersion(id, { content: next, sha: sha256(next), by: by ?? OWNER_SOURCE }, MAX_VERSIONS);
    this.emitUpdated(updated, next);
    return { artifact: shown(updated, next), content: next, merged };
  }

  patch(id, { title, bot, archived }) {
    const { row, content } = this.load(id);
    const fields = {};
    if (title !== undefined) {
      if (typeof title !== 'string' || !title.trim()) throw new ArtifactError(400, 'invalid title');
      fields.title = title.trim().slice(0, 200);
    }
    if (bot !== undefined) {
      this.checkBot(bot);
      fields.bot = bot;
    }
    if (archived !== undefined) {
      if (typeof archived !== 'boolean') throw new ArtifactError(400, 'archived must be true or false');
      fields.archived = archived;
    }
    const updated = this.store.updateArtifact(id, fields);
    if (Object.keys(fields).length) this.emitUpdated(updated, content);
    return this.view(updated, content);
  }

  setChatThread(id, threadId) {
    const { content } = this.load(id);
    const updated = this.store.updateArtifact(id, { chatThreadId: threadId });
    this.emitUpdated(updated, content);
    return this.view(updated, content);
  }

  remove(id) {
    const row = this.row(id);
    const dir = dirname(this.resolvePathQuiet(row.path));
    this.store.deleteArtifact(id);
    if (!this.store.artifactRows({ archived: 'all' }).some((r) => dirname(this.resolvePathQuiet(r.path)) === dir)) this.unwatchDir(dir);
    this.bus.emit('artifact.deleted', { id });
  }

  start() {
    for (const row of this.store.artifactRows({ archived: 'all' })) {
      this.sync(row);
      this.watchDir(this.resolvePathQuiet(row.path));
    }
  }

  watchDir(abs) {
    const dir = dirname(abs);
    if (this.closed) return;
    const existing = this.watchers.get(dir);
    if (existing) {
      if (!existing.watcher) this.rearm(dir, existing);
      return;
    }
    const entry = { timer: null, watcher: null, ino: null, retry: null, delay: WATCH_RETRY_MS };
    this.watchers.set(dir, entry);
    this.arm(dir, entry);
  }

  arm(dir, entry) {
    if (this.closed || this.watchers.get(dir) !== entry) return;
    entry.watcher?.close();
    entry.watcher = null;
    try {
      entry.ino = statSync(dir).ino;
      entry.watcher = watch(dir, { persistent: false }, (event, filename) => {
        if (event === 'rename' && (filename === basename(dir) || this.moved(dir, entry))) this.rearm(dir, entry);
        else this.touched(dir, entry, filename);
      });
      entry.watcher.on('error', () => this.rearm(dir, entry));
      entry.delay = WATCH_RETRY_MS;
    } catch {
      entry.watcher?.close();
      entry.watcher = null;
      this.scheduleRetry(dir, entry);
    }
  }

  moved(dir, entry) {
    try {
      return statSync(dir).ino !== entry.ino;
    } catch {
      return true;
    }
  }

  rearm(dir, entry) {
    this.arm(dir, entry);
    if (entry.watcher) this.touched(dir, entry, null);
  }

  scheduleRetry(dir, entry) {
    clearTimeout(entry.retry);
    entry.retry = setTimeout(() => this.rearm(dir, entry), entry.delay);
    entry.retry.unref();
    entry.delay = Math.min(entry.delay * 2, WATCH_RETRY_MAX_MS);
  }

  unwatchDir(dir) {
    const entry = this.watchers.get(dir);
    if (!entry) return;
    clearTimeout(entry.timer);
    clearTimeout(entry.retry);
    entry.watcher?.close();
    this.watchers.delete(dir);
  }

  inDir(dir) {
    return this.store.artifactRows({ archived: 'all' }).filter((row) => dirname(this.resolvePathQuiet(row.path)) === dir);
  }

  touched(dir, entry, filename) {
    if (filename && !this.inDir(dir).some((row) => basename(row.path) === String(filename))) return;
    clearTimeout(entry.timer);
    entry.timer = setTimeout(() => {
      if (this.closed) return;
      try {
        for (const row of this.inDir(dir)) this.sync(this.store.getArtifactRow(row.id) ?? row);
      } catch (error) {
        console.error('pingu: artifact watch failed', error);
      }
    }, WATCH_DEBOUNCE_MS);
    entry.timer.unref();
  }

  close() {
    this.closed = true;
    for (const dir of [...this.watchers.keys()]) this.unwatchDir(dir);
  }
}

function writeAtomic(abs, text) {
  mkdirSync(dirname(abs), { recursive: true });
  const temp = join(dirname(abs), `.${basename(abs)}.${process.pid}.${Date.now().toString(36)}.tmp`);
  try {
    writeFileSync(temp, text);
    renameSync(temp, abs);
  } catch (error) {
    rmSync(temp, { force: true });
    throw error;
  }
}
