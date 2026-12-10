import { createHash } from 'node:crypto';
import { existsSync, lstatSync, mkdirSync, readFileSync, realpathSync, renameSync, rmSync, statSync, watch, writeFileSync } from 'node:fs';
import { basename, dirname, isAbsolute, join, normalize, relative, resolve, sep } from 'node:path';
import { BoardError, checkAllow, checkSource, checkViewUrl, ownPorts, parseUpstream, sharePrefix } from './boards.mjs';
import { DEFAULT_LEAD_BOT, boardPorts } from './config.mjs';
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
const isBoard = (row) => row?.kind === 'board';
const boardNote = (row) => `# ${row.title}\n\nThis artifact is a live board, not a document. Open it at ${row.board?.viewUrl ?? 'its address'}, or update the Pingu app to see it here.\n`;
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
    this.shareCount = () => 0;
    this.onGone = () => {};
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

  view(row, content, abs = isBoard(row) ? null : this.resolvePathQuiet(row.path)) {
    if (isBoard(row)) {
      return {
        id: row.id,
        kind: 'board',
        title: row.title,
        path: '',
        absPath: null,
        bot: row.bot,
        version: row.version,
        sha: '',
        size: 0,
        updatedAt: row.updatedAt,
        updatedBy: row.updatedBy,
        createdAt: row.createdAt,
        chatThreadId: row.chatThreadId && this.store.getThread(row.chatThreadId) ? row.chatThreadId : null,
        archived: row.archived,
        preview: previewOf(`Live board: ${row.board?.viewUrl ?? ''}`),
        viewUrl: row.board?.viewUrl ?? null,
        upstream: row.board?.upstream ?? null,
        allow: row.board?.allow ?? [],
        source: row.board?.source ?? null,
        shareable: row.shareable,
        activeShares: this.shareCount(row.id),
      };
    }
    return {
      kind: 'doc',
      shareable: row.shareable,
      activeShares: this.shareCount(row.id),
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
    if (isBoard(row)) return { row, content: boardNote(row) };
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
    if (isBoard(this.load(id).row)) return { versions: [] };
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
    return { ...loaded, abs: isBoard(row) ? null : this.resolvePathQuiet(row.path) };
  }

  boardCall(fn) {
    try {
      return fn();
    } catch (error) {
      if (error instanceof BoardError) throw new ArtifactError(error.status, error.message);
      throw error;
    }
  }

  checkBoardFields(id, { upstream, viewUrl, allow, source, shareable }, current = {}) {
    return this.boardCall(() => {
      const parsed = parseUpstream(upstream, { ports: boardPorts(this.config), forbiddenPorts: ownPorts(this.config) });
      if (parsed.type === 'static') this.checkStaticRoot(parsed);
      const board = {
        upstream: parsed.type === 'proxy' ? parsed.url : `${parsed.path}${parsed.folder ? '/' : ''}`,
        viewUrl: checkViewUrl(viewUrl),
        allow: allow === undefined ? (current.allow ?? (parsed.type === 'static' ? ['/**'] : [])) : checkAllow(allow),
        source: source === undefined ? (current.source ?? null) : checkSource(source),
      };
      if (shareable && parsed.type === 'proxy' && !board.allow.length) throw new BoardError('a proxied board needs an allow list before it can be shared');
      const prefix = sharePrefix({ id, board });
      if (parsed.type === 'proxy') {
        for (const other of this.store.artifactRows({ archived: 'all' })) {
          if (!isBoard(other) || other.id === id) continue;
          const theirs = sharePrefix(other);
          if (theirs && (theirs.startsWith(prefix) || prefix.startsWith(theirs))) throw new BoardError(`upstream prefix ${prefix} overlaps board ${other.id} (${theirs})`, 409);
        }
      }
      return board;
    });
  }

  checkStaticRoot({ path }) {
    const root = this.root();
    let real;
    try {
      real = realpathSync(join(root, path));
    } catch {
      throw new BoardError(`static board path ${path} does not exist in the data dir`);
    }
    const within = (child, parent) => {
      const rel = relative(parent, child);
      return rel === '' || (!rel.startsWith('..') && !isAbsolute(rel));
    };
    const boards = join(root, 'boards');
    if (real === boards || !within(real, boards)) throw new BoardError('static board path must resolve inside boards/ in the data dir');
    if (relative(root, real).split(sep).some((s) => s === 'state' || s.startsWith('.'))) throw new BoardError('static board path resolves into state/, .git or a dotfile');
    for (const dir of [this.config.stateDir, dirname(this.config.dbFile ?? '')].filter(Boolean)) {
      let realDir;
      try {
        realDir = realpathSync(dir);
      } catch {
        continue;
      }
      if (within(realDir, real) || within(real, realDir)) throw new BoardError('static board path overlaps the state directory');
    }
  }

  createBoard({ title, id, bot, upstream, viewUrl, allow, shareable, source, by }) {
    if (shareable !== undefined && typeof shareable !== 'boolean') throw new ArtifactError(400, 'shareable must be true or false');
    if (id === undefined) {
      const slug = slugOf(title);
      for (let n = 1; ; n++) {
        id = n === 1 ? slug : `${slug.slice(0, 56)}-${n}`;
        if (!this.store.getArtifactRow(id)) break;
      }
    }
    const board = this.checkBoardFields(id, { upstream, viewUrl, allow, source, shareable });
    const row = this.store.insertBoard({ id, title, bot: bot ?? this.config.leadBot ?? DEFAULT_LEAD_BOT, board, shareable: shareable === true, by: by ?? OWNER_SOURCE });
    const content = boardNote(row);
    this.emitUpdated(row, content);
    return { artifact: this.view(row, content), content };
  }

  checkBot(bot) {
    if (typeof bot !== 'string' || !Object.hasOwn(this.loadBots(), bot)) throw new ArtifactError(400, 'unknown bot');
  }

  create({ title, id, path, bot, content, by, kind, upstream, viewUrl, allow, shareable, source }) {
    if (typeof title !== 'string' || !title.trim()) throw new ArtifactError(400, 'title is required');
    title = title.trim().slice(0, 200);
    if (kind !== undefined && kind !== 'doc' && kind !== 'board') throw new ArtifactError(400, 'kind must be doc or board');
    if (id !== undefined && (typeof id !== 'string' || !ID.test(id))) throw new ArtifactError(400, 'id must be 1 to 60 characters of a-z, 0-9 and -');
    if (bot !== undefined) this.checkBot(bot);
    if (id !== undefined && this.store.getArtifactRow(id)) throw new ArtifactError(409, 'an artifact with this id exists');
    if (kind === 'board') {
      if (path !== undefined || content !== undefined) throw new ArtifactError(400, 'a board has no path or content: give upstream and viewUrl');
      return this.createBoard({ title, id, bot, upstream, viewUrl, allow, shareable, source, by });
    }
    if ([upstream, viewUrl, allow, source].some((v) => v !== undefined)) throw new ArtifactError(400, 'upstream, viewUrl, allow and source are for boards (kind: "board")');
    if (shareable !== undefined && typeof shareable !== 'boolean') throw new ArtifactError(400, 'shareable must be true or false');
    if (content !== undefined && typeof content !== 'string') throw new ArtifactError(400, 'content must be a string');
    if (path !== undefined && typeof path !== 'string') throw new ArtifactError(400, 'path must be a string');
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
    let row = this.store.insertArtifact({ id, title, path, bot: bot ?? this.config.leadBot ?? DEFAULT_LEAD_BOT, content: text, sha: sha256(text), by: by ?? OWNER_SOURCE });
    if (shareable === false) row = this.store.updateArtifact(id, { shareable: false });
    this.watchDir(abs);
    this.emitUpdated(row, text);
    return { artifact: this.view(row, text), content: text };
  }

  write(id, { content, baseVersion, by }) {
    if (typeof content !== 'string') throw new ArtifactError(400, 'content must be a string');
    if (baseVersion === undefined || baseVersion === null) throw new ArtifactError(400, 'baseVersion is required');
    if (!Number.isInteger(baseVersion) || baseVersion < 1) throw new ArtifactError(400, 'baseVersion must be a positive integer');
    const { row, content: current } = this.load(id);
    if (isBoard(row)) throw new ArtifactError(400, `${id} is a board: it has no Markdown content to save`);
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

  patch(id, { title, bot, archived, shareable, upstream, viewUrl, allow, source }) {
    const { row, content } = this.load(id);
    const fields = {};
    if (shareable !== undefined && typeof shareable !== 'boolean') throw new ArtifactError(400, 'shareable must be true or false');
    if (!isBoard(row) && [upstream, viewUrl, allow, source].some((v) => v !== undefined)) throw new ArtifactError(400, 'upstream, viewUrl, allow and source are for boards');
    if (isBoard(row) && [upstream, viewUrl, allow, source, shareable].some((v) => v !== undefined)) {
      const next = this.checkBoardFields(id, { upstream: upstream ?? row.board.upstream, viewUrl: viewUrl ?? row.board.viewUrl, allow, source, shareable: shareable ?? row.shareable }, row.board);
      if (JSON.stringify(next) !== JSON.stringify(row.board)) fields.board = next;
    }
    if (shareable !== undefined && shareable !== row.shareable) fields.shareable = shareable;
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
    let updated = this.store.updateArtifact(id, fields);
    const moved = fields.board && fields.board.upstream !== row.board.upstream;
    if (fields.archived === true || fields.shareable === false || moved) this.onGone(id, { revoke: true });
    else if (fields.board) this.onGone(id, { revoke: false });
    if (isBoard(updated) && (fields.board || fields.title)) updated = this.store.touchArtifact(id, updated.updatedBy);
    const shown = isBoard(updated) ? boardNote(updated) : content;
    if (Object.keys(fields).length) this.emitUpdated(updated, shown);
    return this.view(updated, shown);
  }

  setChatThread(id, threadId) {
    const { content } = this.load(id);
    const updated = this.store.updateArtifact(id, { chatThreadId: threadId });
    this.emitUpdated(updated, content);
    return this.view(updated, content);
  }

  remove(id) {
    const row = this.row(id);
    this.onGone(id, { revoke: true });
    this.store.deleteArtifact(id);
    if (!isBoard(row)) {
      const dir = dirname(this.resolvePathQuiet(row.path));
      if (!this.store.artifactRows({ archived: 'all' }).some((r) => !isBoard(r) && dirname(this.resolvePathQuiet(r.path)) === dir)) this.unwatchDir(dir);
    }
    this.bus.emit('artifact.deleted', { id });
  }

  start() {
    for (const row of this.store.artifactRows({ archived: 'all' })) {
      if (isBoard(row)) continue;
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
    return this.store.artifactRows({ archived: 'all' }).filter((row) => !isBoard(row) && dirname(this.resolvePathQuiet(row.path)) === dir);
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
