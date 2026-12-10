// SQLite store (node:sqlite) for threads and messages.
import { randomBytes } from 'node:crypto';
import { mkdirSync } from 'node:fs';
import { dirname } from 'node:path';
import { DatabaseSync } from 'node:sqlite';
import { OWNER_SOURCE, countsCards } from './thread-rules.mjs';

export const newId = (prefix) => `${prefix}_${Date.now().toString(36)}${randomBytes(5).toString('hex')}`;
const now = () => new Date().toISOString();
const POSTER_SUFFIX = '-poster.jpg';
const BOOLS = ['unread', 'needsYou', 'archived', 'pinned', 'fast', 'steveWaiting', 'readOnly', 'ephemeral', 'promoted', 'modelPinned'];
const PUBLIC = ['id', 'bot', 'title', 'model', 'effort', 'status', 'unread', 'needsYou', 'archived', 'pinned', 'source', 'parentThreadId', 'fast', 'steveWaiting', 'readOnly', 'account', 'preview', 'pendingReports', 'openQuestions', 'lastAlertAt', 'routine', 'promoted', 'promotedAt', 'artifactId', 'createdAt', 'updatedAt'];
const CONTEXT_COUNTED = 5;
const PREVIEW_ROLES = new Set(['user', 'assistant', 'error']);
export const MAX_OWNER_REACTIONS = 8;

// pending = 5: a voice note still being transcribed. It holds back every later message on its thread
// (see UNBLOCKED), so messages run in the order they were sent. (4 is taken: written to a live process, unread.)
const UNBLOCKED = 'seq < COALESCE((SELECT MIN(w.seq) FROM messages w WHERE w.threadId = messages.threadId AND w.pending = 5), 9223372036854775807)';

export const previewOf = (text) => String(text ?? '').replace(/\s+/g, ' ').trim().slice(0, 140);

export class Store {
  constructor(file) {
    if (file !== ':memory:') mkdirSync(dirname(file), { recursive: true });
    this.db = new DatabaseSync(file);
    // Databases from before parent/child threads lack the column.
    try {
      this.db.exec('ALTER TABLE threads ADD COLUMN parentThreadId TEXT');
    } catch {}
    this.db.exec(`
      PRAGMA journal_mode = WAL;
      PRAGMA busy_timeout = 5000;
      CREATE TABLE IF NOT EXISTS threads (
        id TEXT PRIMARY KEY, bot TEXT NOT NULL, title TEXT NOT NULL, model TEXT NOT NULL, effort TEXT NOT NULL,
        status TEXT NOT NULL DEFAULT 'idle', unread INTEGER NOT NULL DEFAULT 0, needsYou INTEGER NOT NULL DEFAULT 0,
        archived INTEGER NOT NULL DEFAULT 0, pinned INTEGER NOT NULL DEFAULT 0, source TEXT NOT NULL,
        account TEXT, preview TEXT NOT NULL DEFAULT '', createdAt TEXT NOT NULL, updatedAt TEXT NOT NULL,
        sessionId TEXT NOT NULL, sessionDir TEXT, parentThreadId TEXT, fast INTEGER NOT NULL DEFAULT 0,
        titleSource TEXT NOT NULL DEFAULT 'explicit'
      );
      CREATE TABLE IF NOT EXISTS messages (
        seq INTEGER PRIMARY KEY AUTOINCREMENT, id TEXT NOT NULL UNIQUE, threadId TEXT NOT NULL, role TEXT NOT NULL,
        text TEXT NOT NULL DEFAULT '', createdAt TEXT NOT NULL, meta TEXT NOT NULL DEFAULT '{}', pending INTEGER NOT NULL DEFAULT 0
      );
      CREATE INDEX IF NOT EXISTS messages_thread ON messages (threadId, seq);
      CREATE INDEX IF NOT EXISTS messages_pending ON messages (pending, seq);
      CREATE INDEX IF NOT EXISTS threads_parent ON threads (parentThreadId);
      CREATE TABLE IF NOT EXISTS devices (
        token TEXT PRIMARY KEY, platform TEXT NOT NULL, bundleId TEXT NOT NULL, environment TEXT,
        createdAt TEXT NOT NULL, updatedAt TEXT NOT NULL
      );
      CREATE TABLE IF NOT EXISTS held_alerts (
        threadId TEXT PRIMARY KEY, heldAt TEXT NOT NULL
      );
      CREATE TABLE IF NOT EXISTS questions (
        threadId TEXT NOT NULL, qid TEXT NOT NULL, state TEXT NOT NULL DEFAULT 'open', answer TEXT, answeredAt TEXT,
        snoozeUntil TEXT, PRIMARY KEY (threadId, qid)
      );
      CREATE TABLE IF NOT EXISTS reactions (
        messageId TEXT NOT NULL, threadId TEXT NOT NULL, who TEXT NOT NULL, emoji TEXT NOT NULL, createdAt TEXT NOT NULL,
        deliveredAt TEXT, PRIMARY KEY (messageId, who, emoji)
      );
      CREATE INDEX IF NOT EXISTS reactions_thread ON reactions (threadId);
    `);
    // Mac presence ('active' | 'away') and when the Mac last said so. Checked, not swallowed.
    for (const [name, type] of [['presence', 'TEXT'], ['presenceAt', 'TEXT']]) {
      if (!this.db.prepare('PRAGMA table_info(devices)').all().some((c) => c.name === name)) this.db.exec(`ALTER TABLE devices ADD COLUMN ${name} ${type}`);
    }
    // Databases from before fast mode lack the column. Checked, not swallowed: without it every new thread fails.
    if (!this.db.prepare('PRAGMA table_info(threads)').all().some((c) => c.name === 'fast')) {
      this.db.exec('ALTER TABLE threads ADD COLUMN fast INTEGER NOT NULL DEFAULT 0');
    }
    // Where the title came from: 'explicit' (given at creation), 'auto' (first-line fallback, a generated
    // title may still replace it), 'generated', or 'renamed' (changed afterwards). Threads from before
    // generated titles count as explicit, so they are never retitled.
    if (!this.db.prepare('PRAGMA table_info(threads)').all().some((c) => c.name === 'titleSource')) {
      this.db.exec("ALTER TABLE threads ADD COLUMN titleSource TEXT NOT NULL DEFAULT 'explicit'");
    }
    // What the thread's latest run was started with (the source of its first message, and how many automatic
    // continuations led to it), so a restart can continue an interrupted run from the right source. Null on
    // threads whose latest run began before these columns existed. runFirstId is the id of that first message itself,
    // so a continuation can tell which restart lines and which drain message belong to this run. Checked, not swallowed.
    for (const [name, type] of [['runSource', 'TEXT'], ['runContinues', 'INTEGER NOT NULL DEFAULT 0'], ['runFirstId', 'TEXT'], ['runStallContinues', 'INTEGER NOT NULL DEFAULT 0']]) {
      if (!this.db.prepare('PRAGMA table_info(threads)').all().some((c) => c.name === name)) this.db.exec(`ALTER TABLE threads ADD COLUMN ${name} ${type}`);
    }

    if (!this.db.prepare('PRAGMA table_info(threads)').all().some((c) => c.name === 'steveWaiting')) {
      this.db.exec('ALTER TABLE threads ADD COLUMN steveWaiting INTEGER NOT NULL DEFAULT 0');
    }
    if (!this.db.prepare('PRAGMA table_info(threads)').all().some((c) => c.name === 'lastAlertAt')) this.db.exec('ALTER TABLE threads ADD COLUMN lastAlertAt TEXT');
    for (const name of ['readOnly', 'ephemeral']) {
      if (!this.db.prepare('PRAGMA table_info(threads)').all().some((c) => c.name === name)) {
        this.db.exec(`ALTER TABLE threads ADD COLUMN ${name} INTEGER NOT NULL DEFAULT 0`);
      }
    }
    for (const [name, type] of [['routine', 'TEXT'], ['promoted', 'INTEGER NOT NULL DEFAULT 0'], ['promotedAt', 'TEXT']]) {
      if (!this.db.prepare('PRAGMA table_info(threads)').all().some((c) => c.name === name)) this.db.exec(`ALTER TABLE threads ADD COLUMN ${name} ${type}`);
    }
    for (const name of ['closedAt', 'closedDeliveredAt']) {
      if (!this.db.prepare('PRAGMA table_info(questions)').all().some((c) => c.name === name)) this.db.exec(`ALTER TABLE questions ADD COLUMN ${name} TEXT`);
    }
    if (!this.db.prepare('PRAGMA table_info(threads)').all().some((c) => c.name === 'modelPinned')) {
      this.db.exec('ALTER TABLE threads ADD COLUMN modelPinned INTEGER NOT NULL DEFAULT 0');
    }
    if (!this.db.prepare('PRAGMA table_info(threads)').all().some((c) => c.name === 'artifactId')) this.db.exec('ALTER TABLE threads ADD COLUMN artifactId TEXT');
    this.db.exec(`
      CREATE TABLE IF NOT EXISTS artifacts (
        id TEXT PRIMARY KEY, title TEXT NOT NULL, path TEXT NOT NULL UNIQUE, bot TEXT NOT NULL, version INTEGER NOT NULL,
        sha TEXT NOT NULL, updatedAt TEXT NOT NULL, updatedBy TEXT NOT NULL, createdAt TEXT NOT NULL, chatThreadId TEXT,
        archived INTEGER NOT NULL DEFAULT 0
      );
      CREATE TABLE IF NOT EXISTS artifact_versions (
        artifactId TEXT NOT NULL, version INTEGER NOT NULL, content TEXT NOT NULL, sha TEXT NOT NULL, updatedBy TEXT NOT NULL,
        createdAt TEXT NOT NULL, PRIMARY KEY (artifactId, version)
      );
    `);
    for (const [name, type] of [['kind', "TEXT NOT NULL DEFAULT 'doc'"], ['board', 'TEXT'], ['shareable', 'INTEGER NOT NULL DEFAULT 1']]) {
      if (!this.db.prepare('PRAGMA table_info(artifacts)').all().some((c) => c.name === name)) this.db.exec(`ALTER TABLE artifacts ADD COLUMN ${name} ${type}`);
    }
    this.db.exec(`
      CREATE TABLE IF NOT EXISTS share_links (
        id TEXT PRIMARY KEY, artifactId TEXT NOT NULL, tokenHash TEXT NOT NULL UNIQUE, label TEXT NOT NULL DEFAULT '',
        createdBy TEXT NOT NULL, createdAt TEXT NOT NULL, expiresAt TEXT NOT NULL, revokedAt TEXT, lastUsedAt TEXT,
        useCount INTEGER NOT NULL DEFAULT 0, scope TEXT
      );
      CREATE INDEX IF NOT EXISTS share_links_artifact ON share_links (artifactId);
      CREATE TABLE IF NOT EXISTS share_sessions (
        idHash TEXT PRIMARY KEY, linkId TEXT NOT NULL, createdAt TEXT NOT NULL, expiresAt TEXT NOT NULL
      );
      CREATE INDEX IF NOT EXISTS share_sessions_link ON share_sessions (linkId, createdAt);
    `);
    if (!this.db.prepare('PRAGMA table_info(share_links)').all().some((c) => c.name === 'scope')) this.db.exec('ALTER TABLE share_links ADD COLUMN scope TEXT');
    this.db.exec('CREATE INDEX IF NOT EXISTS threads_routine ON threads (routine) WHERE routine IS NOT NULL');
    // parentRoutine: the routine of the parent thread when this thread was created, so a report whose parent was deleted
    // (a routine run that delegated and replied NO_REPLY) can start its replacement thread In Routines. Checked, not swallowed.
    if (!this.db.prepare('PRAGMA table_info(threads)').all().some((c) => c.name === 'parentRoutine')) this.db.exec('ALTER TABLE threads ADD COLUMN parentRoutine TEXT');
  }

  close() {
    this.db.close();
  }

  // Runs fn as one all-or-nothing step (re-entrant: an inner call joins the outer one).
  transaction(fn) {
    if (this.inTransaction) return fn();
    this.db.exec('BEGIN IMMEDIATE');
    this.inTransaction = true;
    try {
      const result = fn();
      this.db.exec('COMMIT');
      return result;
    } catch (error) {
      this.db.exec('ROLLBACK');
      throw error;
    } finally {
      this.inTransaction = false;
    }
  }

  // Threads

  // routine: a key of schedules.json (the caller has checked it); promoted: it starts in its bot's list instead of In Routines.
  // parentRoutine is recorded from the parent row (see the column's comment).
  createThread({ bot, title, model, effort, source, sessionId, parentThreadId = null, fast = false, titleSource = 'explicit', steveWaiting = false, readOnly = false, ephemeral = false, routine = null, promoted = false, modelPinned = false, artifactId = null }) {
    const id = newId('thr');
    const t = now();
    const isPromoted = Boolean(routine) && promoted;
    const parentRoutine = (parentThreadId ? this.db.prepare('SELECT routine FROM threads WHERE id = ?').get(parentThreadId)?.routine : null) ?? null;
    this.db
      .prepare(`INSERT INTO threads (id, bot, title, model, effort, source, createdAt, updatedAt, sessionId, parentThreadId, fast, titleSource, steveWaiting, readOnly, ephemeral, routine, promoted, promotedAt, parentRoutine, modelPinned, artifactId) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`)
      .run(id, bot, title, model, effort, source, t, t, sessionId, parentThreadId, fast ? 1 : 0, titleSource, steveWaiting ? 1 : 0, readOnly ? 1 : 0, ephemeral ? 1 : 0, routine || null, isPromoted ? 1 : 0, isPromoted ? t : null, parentRoutine, modelPinned ? 1 : 0, artifactId);
    return this.getThread(id);
  }


  artifactRows({ archived = false } = {}) {
    const where = archived === 'all' ? '' : `WHERE archived = ${archived ? 1 : 0}`;
    return this.db.prepare(`SELECT * FROM artifacts ${where} ORDER BY updatedAt DESC, id`).all().map(toArtifactRow);
  }

  getArtifactRow(id) {
    const row = this.db.prepare('SELECT * FROM artifacts WHERE id = ?').get(id);
    return row && toArtifactRow(row);
  }

  artifactRowByPath(path) {
    const row = this.db.prepare('SELECT * FROM artifacts WHERE path = ?').get(path);
    return row && toArtifactRow(row);
  }

  insertArtifact({ id, title, path, bot, content, sha, by }) {
    const t = now();
    return this.transaction(() => {
      this.db.prepare('INSERT INTO artifacts (id, title, path, bot, version, sha, updatedAt, updatedBy, createdAt, archived) VALUES (?, ?, ?, ?, 1, ?, ?, ?, ?, 0)').run(id, title, path, bot, sha, t, by, t);
      this.db.prepare('INSERT INTO artifact_versions (artifactId, version, content, sha, updatedBy, createdAt) VALUES (?, 1, ?, ?, ?, ?)').run(id, content, sha, by, t);
      return this.getArtifactRow(id);
    });
  }

  insertBoard({ id, title, bot, board, shareable, by }) {
    const t = now();
    this.db
      .prepare("INSERT INTO artifacts (id, title, path, bot, version, sha, updatedAt, updatedBy, createdAt, archived, kind, board, shareable) VALUES (?, ?, ?, ?, 1, '', ?, ?, ?, 0, 'board', ?, ?)")
      .run(id, title, `board:${id}`, bot, t, by, t, JSON.stringify(board), shareable ? 1 : 0);
    return this.getArtifactRow(id);
  }

  touchArtifact(id, by) {
    this.db.prepare('UPDATE artifacts SET updatedAt = ?, updatedBy = ? WHERE id = ?').run(now(), by, id);
    return this.getArtifactRow(id);
  }

  insertShareLink({ id, artifactId, tokenHash, label, createdBy, expiresAt, scope = null }) {
    this.db.prepare('INSERT INTO share_links (id, artifactId, tokenHash, label, createdBy, createdAt, expiresAt, scope) VALUES (?, ?, ?, ?, ?, ?, ?, ?)').run(id, artifactId, tokenHash, label, createdBy, now(), expiresAt, scope ? JSON.stringify(scope) : null);
    return this.shareLink(id);
  }

  shareLink(id) {
    return this.db.prepare('SELECT * FROM share_links WHERE id = ?').get(id);
  }

  shareLinkByHash(tokenHash) {
    return this.db.prepare('SELECT * FROM share_links WHERE tokenHash = ?').get(tokenHash);
  }

  liveShareLinks(artifactId, at = now()) {
    return this.db.prepare('SELECT * FROM share_links WHERE artifactId = ? AND revokedAt IS NULL AND expiresAt > ? ORDER BY createdAt DESC, id').all(artifactId, at);
  }

  liveShareCounts(at = now()) {
    return new Map(this.db.prepare('SELECT artifactId, COUNT(*) AS n FROM share_links WHERE revokedAt IS NULL AND expiresAt > ? GROUP BY artifactId').all(at).map((row) => [row.artifactId, row.n]));
  }

  revokeShareLinks({ id, artifactId }) {
    const t = now();
    return this.transaction(() => {
      const where = id ? 'id = ?' : 'artifactId = ?';
      const ids = this.db.prepare(`SELECT id FROM share_links WHERE ${where} AND revokedAt IS NULL`).all(id ?? artifactId).map((row) => row.id);
      this.db.prepare(`UPDATE share_links SET revokedAt = ? WHERE ${where} AND revokedAt IS NULL`).run(t, id ?? artifactId);
      for (const linkId of ids) this.db.prepare('DELETE FROM share_sessions WHERE linkId = ?').run(linkId);
      return ids;
    });
  }

  markShareUsed(id, { opened = false } = {}) {
    this.db.prepare(`UPDATE share_links SET lastUsedAt = ?${opened ? ', useCount = useCount + 1' : ''} WHERE id = ?`).run(now(), id);
  }

  insertShareSession({ idHash, linkId, expiresAt, keep }) {
    this.transaction(() => {
      this.db.prepare('INSERT INTO share_sessions (idHash, linkId, createdAt, expiresAt) VALUES (?, ?, ?, ?)').run(idHash, linkId, now(), expiresAt);
      this.db.prepare('DELETE FROM share_sessions WHERE linkId = ? AND idHash NOT IN (SELECT idHash FROM share_sessions WHERE linkId = ? ORDER BY createdAt DESC, rowid DESC LIMIT ?)').run(linkId, linkId, keep);
    });
  }

  shareSession(idHash) {
    return this.db.prepare('SELECT * FROM share_sessions WHERE idHash = ?').get(idHash);
  }

  pruneShareSessions(at = now()) {
    return this.db.prepare('DELETE FROM share_sessions WHERE expiresAt <= ?').run(at).changes;
  }

  addArtifactVersion(id, { content, sha, by }, keep = 200) {
    const t = now();
    return this.transaction(() => {
      const version = this.getArtifactRow(id).version + 1;
      this.db.prepare('INSERT INTO artifact_versions (artifactId, version, content, sha, updatedBy, createdAt) VALUES (?, ?, ?, ?, ?, ?)').run(id, version, content, sha, by, t);
      this.db.prepare('UPDATE artifacts SET version = ?, sha = ?, updatedAt = ?, updatedBy = ? WHERE id = ?').run(version, sha, t, by, id);
      this.db.prepare('DELETE FROM artifact_versions WHERE artifactId = ? AND version <= ?').run(id, version - keep);
      return this.getArtifactRow(id);
    });
  }

  updateArtifact(id, fields) {
    const entries = Object.entries(fields);
    if (entries.length) {
      const stored = (key, value) => (key === 'archived' || key === 'shareable' ? (value ? 1 : 0) : key === 'board' ? JSON.stringify(value) : value);
      this.db.prepare(`UPDATE artifacts SET ${entries.map(([key]) => `${key} = ?`).join(', ')} WHERE id = ?`).run(...entries.map(([key, value]) => stored(key, value)), id);
    }
    return this.getArtifactRow(id);
  }

  deleteArtifact(id) {
    this.transaction(() => {
      this.db.prepare('DELETE FROM artifact_versions WHERE artifactId = ?').run(id);
      this.db.prepare('DELETE FROM artifacts WHERE id = ?').run(id);
    });
  }

  artifactVersion(id, version) {
    return this.db.prepare('SELECT * FROM artifact_versions WHERE artifactId = ? AND version = ?').get(id, version);
  }

  artifactVersions(id, limit) {
    return this.db.prepare('SELECT version, sha, updatedBy, createdAt, length(CAST(content AS BLOB)) AS size FROM artifact_versions WHERE artifactId = ? ORDER BY version DESC LIMIT ?').all(id, limit);
  }

  // Full row including internal fields (sessionId, sessionDir).
  getThread(id) {
    const row = this.db.prepare('SELECT * FROM threads WHERE id = ?').get(id);
    if (!row) return undefined;
    const thread = { ...row };
    for (const key of BOOLS) thread[key] = Boolean(row[key]);
    thread.pendingReports = this.heldCount(id);
    thread.openQuestions = countsCards(thread) ? this.openQuestionCount(id) : 0; // the card rule: thread-rules.mjs
    return thread;
  }

  ephemeralThreads() {
    return this.db.prepare('SELECT id FROM threads WHERE ephemeral = 1').all();
  }

  // Updates fields; `touch` bumps updatedAt (which orders the thread list).
  updateThread(id, fields, { touch = false } = {}) {
    const entries = Object.entries(fields).filter(([key]) => key !== 'id');
    if (touch) entries.push(['updatedAt', now()]);
    if (!entries.length) return this.getThread(id);
    const values = entries.map(([key, value]) => (BOOLS.includes(key) ? (value ? 1 : 0) : value));
    this.db.prepare(`UPDATE threads SET ${entries.map(([key]) => `${key} = ?`).join(', ')} WHERE id = ?`).run(...values, id);
    if (fields.needsYou) this.promoteThread(id, 'flag');
    return this.getThread(id);
  }

  // Moves a routine thread from Routines into its bot's list (idempotent: no routine, or already promoted, changes nothing).
  // Returns true when this call promoted it. The caller emits thread.updated.
  promoteThread(id, reason) {
    const { changes } = this.db.prepare('UPDATE threads SET promoted = 1, promotedAt = ? WHERE id = ? AND routine IS NOT NULL AND promoted = 0').run(now(), id);
    if (changes > 0) console.log(`pingu: routine: promoted ${id} (${reason})`);
    return changes > 0;
  }

  setRoutineTitle(id, title, source) {
    const { changes } = this.db.prepare("UPDATE threads SET title = ?, titleSource = ? WHERE id = ? AND titleSource = 'routine'").run(title, source, id);
    return changes > 0;
  }

  // Sets a generated title only while the title is still the first-line fallback, so a rename or an
  // explicit title is never overwritten. One statement, so there is no gap between check and write.
  // Returns true when the title changed.
  setGeneratedTitle(id, title) {
    const { changes } = this.db.prepare("UPDATE threads SET title = ?, titleSource = 'generated' WHERE id = ? AND titleSource = 'auto'").run(title, id);
    return changes > 0;
  }

  // routine: one routine's threads (promoted or not), or 'any' for every routine thread.
  listThreads({ bot, archived = false, limit = 100, inbox = false, routine } = {}) {
    const where = [];
    const params = [];
    if (bot) {
      where.push('bot = ?');
      params.push(bot);
    }
    if (routine === 'any') where.push('routine IS NOT NULL');
    else if (routine) {
      where.push('routine = ?');
      params.push(routine);
    }
    if (archived !== 'all') {
      where.push('archived = ?');
      params.push(archived ? 1 : 0);
    }
    if (inbox) where.push('needsYou = 1');
    const sql = `SELECT id FROM threads ${where.length ? `WHERE ${where.join(' AND ')}` : ''} ORDER BY pinned DESC, updatedAt DESC LIMIT ?`;
    return this.db
      .prepare(sql)
      .all(...params, Math.max(1, Math.min(Number(limit) || 100, 1000)))
      .map((row) => this.getThread(row.id));
  }

  // The text of the thread's newest assistant message that has any (what a bot last said), or undefined.
  latestAssistantText(threadId) {
    return this.db.prepare(`SELECT text FROM messages WHERE threadId = ? AND role = 'assistant' AND trim(text) <> '' ORDER BY seq DESC LIMIT 1`).get(threadId)?.text;
  }

  // How many threads of this routine are In Routines (not promoted), unread and not archived.
  unreadInRoutine(routine) {
    return this.db.prepare('SELECT COUNT(*) AS n FROM threads WHERE routine = ? AND promoted = 0 AND unread = 1 AND archived = 0').get(routine).n;
  }

  // Same set as GET /api/inbox.
  inboxCount() {
    return this.db.prepare('SELECT COUNT(*) AS n FROM threads WHERE archived = 0 AND needsYou = 1').get().n;
  }

  // Does the thread have a child that is running or queued and was updated after `since` (an ISO time: the run's start)?
  // (The stall watchdog: a run waiting on a child isn't stuck. An old child of a long-lived thread doesn't count.)
  hasActiveChild(threadId, since = '') {
    return Boolean(this.db.prepare(`SELECT 1 FROM threads WHERE parentThreadId = ? AND status IN ('running', 'queued') AND updatedAt > ? LIMIT 1`).get(threadId, since));
  }

  // The newest tool activity line ("Bash: ...") the bot wrote after the message `afterId` (a run's first message), or undefined.
  lastToolActivity(threadId, afterId) {
    const row = this.db
      .prepare(`SELECT text, createdAt FROM messages WHERE threadId = ? AND role = 'activity' AND json_extract(meta, '$.tool') IS NOT NULL AND seq > COALESCE((SELECT seq FROM messages WHERE id = ?), 0) ORDER BY seq DESC LIMIT 1`)
      .get(threadId, afterId ?? '');
    return row && { text: row.text, at: row.createdAt };
  }

  threadsWithStatus(status) {
    return this.db.prepare('SELECT id FROM threads WHERE status = ?').all(status).map((row) => row.id);
  }

  deleteThread(id) {
    this.db.prepare('DELETE FROM messages WHERE threadId = ?').run(id);
    this.db.prepare('DELETE FROM questions WHERE threadId = ?').run(id);
    this.db.prepare('DELETE FROM reactions WHERE threadId = ?').run(id);
    this.db.prepare('DELETE FROM threads WHERE id = ?').run(id);
  }

  // Push devices (APNs). environment: 'development' | 'production' | null (not yet known).

  upsertDevice({ token, platform, bundleId, environment }) {
    const t = now();
    this.db
      .prepare(
        `INSERT INTO devices (token, platform, bundleId, environment, createdAt, updatedAt) VALUES (?, ?, ?, ?, ?, ?)
         ON CONFLICT (token) DO UPDATE SET platform = excluded.platform, bundleId = excluded.bundleId,
           environment = COALESCE(excluded.environment, devices.environment), updatedAt = excluded.updatedAt`,
      )
      .run(token, platform, bundleId, environment ?? null, t, t);
  }

  setDeviceEnvironment(token, environment) {
    this.db.prepare('UPDATE devices SET environment = ? WHERE token = ?').run(environment, token);
  }

  deleteDevice(token) {
    this.db.prepare('DELETE FROM devices WHERE token = ?').run(token);
  }

  listDevices() {
    return this.db.prepare('SELECT * FROM devices ORDER BY createdAt').all().map((row) => ({ ...row }));
  }

  getDevice(token) {
    const row = this.db.prepare('SELECT * FROM devices WHERE token = ?').get(token);
    return row ? { ...row } : null;
  }

  // Records a device's presence ('active' | 'away'); at defaults to now.
  setDevicePresence(token, presence, at = now()) {
    this.db.prepare('UPDATE devices SET presence = ?, presenceAt = ? WHERE token = ?').run(presence, at, token);
  }

  // Alerts held back from the iPhone while the Mac was in use (see push.mjs).

  holdAlert(threadId) {
    this.db
      .prepare('INSERT INTO held_alerts (threadId, heldAt) VALUES (?, ?) ON CONFLICT (threadId) DO UPDATE SET heldAt = excluded.heldAt')
      .run(threadId, now());
  }

  // Newest first.
  heldAlerts() {
    return this.db.prepare('SELECT threadId, heldAt FROM held_alerts ORDER BY heldAt DESC, rowid DESC').all().map((row) => ({ ...row }));
  }

  clearHeld(threadId) {
    this.db.prepare('DELETE FROM held_alerts WHERE threadId = ?').run(threadId);
  }

  clearAllHeld() {
    this.db.exec('DELETE FROM held_alerts');
  }

  // Messages

  addMessage({ threadId, role, text = '', meta = {}, pending = false }) {
    // pending: false (0), true (1, waiting for a run), 'held' (2, a batched report; 3 while a run has it)
    // or 'transcript' (5, a voice note waiting for its transcript)
    const id = newId('msg');
    const createdAt = now();
    this.db
      .prepare('INSERT INTO messages (id, threadId, role, text, createdAt, meta, pending) VALUES (?, ?, ?, ?, ?, ?, ?)')
      .run(id, threadId, role, text, createdAt, JSON.stringify(meta), pending === 'held' ? 2 : pending === 'transcript' ? 5 : pending ? 1 : 0);
    // The drain message is the server's own prompt, not part of the conversation: it never becomes the preview.
    const fields = PREVIEW_ROLES.has(role) && text.trim() && meta.source !== 'drain' ? { preview: previewOf(text) } : {};
    this.updateThread(threadId, fields, { touch: true });
    return this.getMessage(id);
  }

  updateMessage(id, { text, meta }) {
    const current = this.rawMessage(id);
    if (!current) return undefined;
    const nextText = text ?? current.text;
    const nextMeta = meta ? { ...current.meta, ...meta } : current.meta;
    this.db.prepare('UPDATE messages SET text = ?, meta = ? WHERE id = ?').run(nextText, JSON.stringify(nextMeta), id);
    if (text !== undefined && PREVIEW_ROLES.has(current.role) && nextText.trim()) {
      this.updateThread(current.threadId, { preview: previewOf(nextText) }, { touch: true });
    }
    return this.getMessage(id);
  }

  // Removes one message. Returns true when it existed.
  deleteMessage(id) {
    const current = this.rawMessage(id);
    const deleted = this.db.prepare('DELETE FROM messages WHERE id = ?').run(id).changes > 0;
    if (deleted) this.db.prepare('DELETE FROM reactions WHERE messageId = ?').run(id);
    if (deleted && current?.meta.questions) this.pruneQuestions(current.threadId);
    return deleted;
  }

  // The message as stored, without the live question state or reactions overlaid (see questionStates).
  rawMessage(id) {
    const row = this.db.prepare('SELECT * FROM messages WHERE id = ?').get(id);
    return row && toMessage(row);
  }

  getMessage(id) {
    const message = this.rawMessage(id);
    return message && this.served(message.threadId, [message])[0];
  }

  getMessages(threadId) {
    return this.served(threadId, this.db.prepare('SELECT * FROM messages WHERE threadId = ? ORDER BY seq').all(threadId).map(toMessage));
  }

  getMessagePage(threadId, { limit, before, through }) {
    const seqOf = (id) => {
      const row = this.db.prepare('SELECT seq, threadId FROM messages WHERE id = ?').get(id);
      return row?.threadId === threadId ? row.seq : undefined;
    };
    let upper = Number.MAX_SAFE_INTEGER;
    if (before !== undefined) upper = seqOf(before);
    let target;
    if (through !== undefined) target = seqOf(through);
    if (upper === undefined || (through !== undefined && target === undefined)) return undefined;
    let start = this.pageStart(threadId, upper, limit);
    if (target !== undefined) start = Math.min(start, this.pageStart(threadId, target, CONTEXT_COUNTED));
    const rows = this.db.prepare('SELECT * FROM messages WHERE threadId = ? AND seq >= ? AND seq < ? ORDER BY seq').all(threadId, start, upper);
    const hasMore = start > 0 && !!this.db.prepare('SELECT 1 FROM messages WHERE threadId = ? AND seq < ? LIMIT 1').get(threadId, start);
    return { messages: this.served(threadId, rows.map(toMessage)), hasMore };
  }

  pageStart(threadId, upper, n) {
    const oldest = this.db.prepare("SELECT seq FROM messages WHERE threadId = ? AND seq < ? AND role <> 'activity' ORDER BY seq DESC LIMIT 1 OFFSET ?").get(threadId, upper, n - 1);
    if (!oldest) return 0;
    const previous = this.db.prepare("SELECT MAX(seq) AS seq FROM messages WHERE threadId = ? AND seq < ? AND role <> 'activity'").get(threadId, oldest.seq).seq;
    return previous === null ? 0 : previous + 1;
  }

  // The overlays every served message carries: live question state and reactions.
  served(threadId, messages) {
    return this.withReactions(threadId, this.withQuestionState(threadId, messages));
  }


  // Sets message.reactions on each given message that has any: [{ emoji, count, by }], one entry per emoji in
  // the order of its first reaction, `by` in reaction order. One query per thread; absent when there are none.
  withReactions(threadId, messages) {
    if (!messages.length) return messages;
    const rows = this.db.prepare('SELECT messageId, who, emoji FROM reactions WHERE threadId = ? ORDER BY createdAt, rowid').all(threadId);
    if (!rows.length) return messages;
    const byMessage = new Map();
    for (const { messageId, who, emoji } of rows) {
      if (!byMessage.has(messageId)) byMessage.set(messageId, new Map());
      const groups = byMessage.get(messageId);
      if (!groups.has(emoji)) groups.set(emoji, []);
      groups.get(emoji).push(who);
    }
    for (const message of messages) {
      const groups = byMessage.get(message.id);
      if (groups) message.reactions = [...groups].map(([emoji, by]) => ({ emoji, count: by.length, by }));
    }
    return messages;
  }

  // Adds the reaction. Returns false when it was already there. A bot's new reaction replaces its earlier one on
  // the message (the caller sends message.updated either way, so a replaced one is not a no-op).
  addReaction(threadId, messageId, who, emoji) {
    return this.transaction(() => {
      if (this.db.prepare('SELECT 1 FROM reactions WHERE messageId = ? AND who = ? AND emoji = ?').get(messageId, who, emoji)) return false;
      if (who !== OWNER_SOURCE) this.db.prepare('DELETE FROM reactions WHERE messageId = ? AND who = ?').run(messageId, who);
      this.db.prepare('INSERT INTO reactions (messageId, threadId, who, emoji, createdAt) VALUES (?, ?, ?, ?, ?)').run(messageId, threadId, who, emoji, now());
      return true;
    });
  }

  // Removes the reaction. Returns true when it existed.
  removeReaction(messageId, who, emoji) {
    return this.db.prepare('DELETE FROM reactions WHERE messageId = ? AND who = ? AND emoji = ?').run(messageId, who, emoji).changes > 0;
  }

  hasReaction(messageId, who, emoji) {
    return Boolean(this.db.prepare('SELECT 1 FROM reactions WHERE messageId = ? AND who = ? AND emoji = ?').get(messageId, who, emoji));
  }

  // How many emoji `who` has on the message.
  reactionCount(messageId, who) {
    return this.db.prepare('SELECT COUNT(*) AS n FROM reactions WHERE messageId = ? AND who = ?').get(messageId, who).n;
  }

  undeliveredOwnerReactions(threadId) {
    return this.db
      .prepare(
        `SELECT r.messageId, r.emoji, m.role, m.text, m.meta FROM reactions r JOIN messages m ON m.id = r.messageId
         WHERE r.threadId = ? AND r.who = '${OWNER_SOURCE}' AND r.deliveredAt IS NULL ORDER BY r.createdAt, r.rowid`,
      )
      .all(threadId)
      .map((row) => ({ messageId: row.messageId, emoji: row.emoji, role: row.role, text: row.text, meta: JSON.parse(row.meta || '{}') }));
  }

  markReactionsDelivered(threadId, pairs) {
    const stmt = this.db.prepare(`UPDATE reactions SET deliveredAt = ? WHERE threadId = ? AND messageId = ? AND who = '${OWNER_SOURCE}' AND emoji = ? AND deliveredAt IS NULL`);
    const at = now();
    this.transaction(() => {
      for (const { messageId, emoji } of pairs) stmt.run(at, threadId, messageId, emoji);
    });
  }

  // Questions (question cards). Content lives in message.meta.questions; the state of each question, one
  // per (threadId, qid), lives in the questions table and is overlaid on every message served.

  // Overlays the live state on each card of the given messages (one query per thread).
  withQuestionState(threadId, messages) {
    if (!messages.some((m) => Array.isArray(m.meta.questions))) return messages;
    const rows = new Map(this.db.prepare('SELECT * FROM questions WHERE threadId = ?').all(threadId).map((row) => [row.qid, row]));
    const at = now();
    for (const message of messages) {
      if (!Array.isArray(message.meta.questions)) continue;
      message.meta.questions = message.meta.questions.map((q) => ({ ...q, ...overlay(rows.get(q.id), at) }));
    }
    return messages;
  }

  // Makes sure every question id of a newly stored message has a state row. A question asked again after it
  // was answered or snoozed is open again (the bot asks again only when something changed). Returns those ids
  // (their older cards change state, so the caller sends message.updated for them).
  registerQuestions(threadId, qids) {
    const reopened = [];
    for (const qid of new Set(qids)) {
      const row = this.db.prepare('SELECT state, snoozeUntil FROM questions WHERE threadId = ? AND qid = ?').get(threadId, qid);
      if (!row) {
        this.db.prepare("INSERT INTO questions (threadId, qid, state) VALUES (?, ?, 'open')").run(threadId, qid);
        continue;
      }
      if (row.state === 'open') continue;
      reopened.push(qid);
      this.db.prepare("UPDATE questions SET state = 'open', answer = NULL, answeredAt = NULL, snoozeUntil = NULL, closedAt = NULL, closedDeliveredAt = NULL WHERE threadId = ? AND qid = ?").run(threadId, qid);
    }
    return reopened;
  }

  questionState(threadId, qid) {
    const row = this.db.prepare('SELECT * FROM questions WHERE threadId = ? AND qid = ?').get(threadId, qid);
    return row && { ...row, ...overlay(row, now()) };
  }

  // Marks a question answered. False when it was already answered or has no row.
  answerQuestion(threadId, qid, answer) {
    return (
      this.db
        .prepare("UPDATE questions SET state = 'answered', answer = ?, answeredAt = ?, snoozeUntil = NULL, closedAt = NULL, closedDeliveredAt = NULL WHERE threadId = ? AND qid = ? AND state <> 'answered'")
        .run(answer, now(), threadId, qid).changes > 0
    );
  }

  // Snoozes a question until the ISO time (stored as UTC, so times compare as text), or brings it back with
  // null. False when it is answered or has no row.
  snoozeQuestion(threadId, qid, until) {
    const [state, at] = until ? ['snoozed', new Date(until).toISOString()] : ['open', null];
    return this.db.prepare("UPDATE questions SET state = ?, snoozeUntil = ?, closedAt = NULL, closedDeliveredAt = NULL WHERE threadId = ? AND qid = ? AND state <> 'answered'").run(state, at, threadId, qid).changes > 0;
  }

  closeQuestion(threadId, qid) {
    return this.db.prepare("UPDATE questions SET state = 'closed', closedAt = ?, closedDeliveredAt = NULL, answer = NULL, answeredAt = NULL, snoozeUntil = NULL WHERE threadId = ? AND qid = ? AND state IN ('open', 'snoozed')").run(now(), threadId, qid).changes > 0;
  }

  undeliveredClosedQuestions(threadId) {
    return this.db
      .prepare("SELECT qid FROM questions WHERE threadId = ? AND state = 'closed' AND closedDeliveredAt IS NULL ORDER BY closedAt, rowid")
      .all(threadId)
      .map(({ qid }) => ({ qid, title: this.questionMessages(threadId, qid).at(-1)?.meta.questions.find((q) => q.id === qid)?.title ?? '' }));
  }

  markClosedDelivered(threadId, qids) {
    const stmt = this.db.prepare("UPDATE questions SET closedDeliveredAt = ? WHERE threadId = ? AND qid = ? AND state = 'closed' AND closedDeliveredAt IS NULL");
    const at = now();
    this.transaction(() => {
      for (const qid of qids) stmt.run(at, threadId, qid);
    });
  }

  openQuestionCount(threadId) {
    return this.db.prepare("SELECT COUNT(*) AS n FROM questions WHERE threadId = ? AND (state = 'open' OR (state = 'snoozed' AND snoozeUntil <= ?))").get(threadId, now()).n;
  }

  // The thread's messages that carry a card with this id, oldest first, with state overlaid.
  questionMessages(threadId, qid) {
    const rows = this.db
      .prepare(
        `SELECT * FROM messages WHERE threadId = ? AND EXISTS (SELECT 1 FROM json_each(messages.meta, '$.questions') q WHERE json_extract(q.value, '$.id') = ?) ORDER BY seq`,
      )
      .all(threadId, qid);
    return this.served(threadId, rows.map(toMessage));
  }

  // The earliest time a snoozed question comes back, or null.
  nextSnooze() {
    return this.db.prepare("SELECT MIN(snoozeUntil) AS at FROM questions WHERE state = 'snoozed'").get().at ?? null;
  }

  // Opens every snoozed question whose time has come. Returns [{ threadId, qid }].
  reopenExpired(at = now()) {
    const due = this.db.prepare("SELECT threadId, qid FROM questions WHERE state = 'snoozed' AND snoozeUntil <= ?").all(at).map((row) => ({ ...row }));
    if (due.length) this.db.prepare("UPDATE questions SET state = 'open', snoozeUntil = NULL WHERE state = 'snoozed' AND snoozeUntil <= ?").run(at);
    return due;
  }

  // Drops state rows whose question no longer appears in any message of the thread.
  pruneQuestions(threadId) {
    this.db
      .prepare(
        `DELETE FROM questions WHERE threadId = ? AND NOT EXISTS (
           SELECT 1 FROM messages m, json_each(m.meta, '$.questions') q WHERE m.threadId = questions.threadId AND json_extract(q.value, '$.id') = questions.qid)`,
      )
      .run(threadId);
  }

  countUserMessages(threadId) {
    // Automatic continuations (after a restart, or by the stall watchdog) are not messages anyone sent.
    return this.db.prepare(`SELECT COUNT(*) AS n FROM messages WHERE threadId = ? AND role = 'user' AND json_extract(meta, '$.autoContinue') IS NULL AND json_extract(meta, '$.stallContinue') IS NULL`).get(threadId).n;
  }

  // Queue: user messages still waiting for their run.

  nextPending(threadId) {
    const row = this.db.prepare(`SELECT * FROM messages WHERE threadId = ? AND pending = 1 AND ${UNBLOCKED} ORDER BY seq LIMIT 1`).get(threadId);
    return row && toMessage(row);
  }

  hasPending(threadId) {
    return Boolean(this.db.prepare(`SELECT 1 FROM messages WHERE threadId = ? AND pending = 1 AND ${UNBLOCKED} LIMIT 1`).get(threadId));
  }

  pendingThreads() {
    const ownerFirst = `(json_extract(meta, '$.source') = '${OWNER_SOURCE}' OR json_extract(meta, '$.steveWaiting') = 1)`;
    return this.db
      .prepare(`SELECT threadId, MIN(seq) AS first, IFNULL(MAX(${ownerFirst}), 0) AS priority FROM messages WHERE pending = 1 AND ${UNBLOCKED} GROUP BY threadId ORDER BY priority DESC, first`)
      .all()
      .map((row) => row.threadId);
  }

  // Moves the thread's waiting messages behind everything stored so far, keeping their order, ids and content
  // (used after adding a message that must run before them). Voice notes still transcribing move too. One transaction: a crash in the middle loses nothing.
  moveWaitingToEnd(threadId, exceptId) {
    this.transaction(() => {
      const rows = this.db.prepare('SELECT * FROM messages WHERE threadId = ? AND pending IN (1, 5) AND id != ? ORDER BY seq').all(threadId, exceptId);
      for (const r of rows) {
        this.db.prepare('DELETE FROM messages WHERE id = ?').run(r.id);
        this.db
          .prepare('INSERT INTO messages (id, threadId, role, text, createdAt, meta, pending) VALUES (?, ?, ?, ?, ?, ?, ?)')
          .run(r.id, r.threadId, r.role, r.text, r.createdAt, r.meta, r.pending);
      }
    });
  }

  // The newest user message a run has read (not waiting, not written-unread, not a held report). Only the
  // fallback for threads whose run began before runSource was recorded.
  lastReadUserMessage(threadId) {
    const row = this.db.prepare(`SELECT * FROM messages WHERE threadId = ? AND role = 'user' AND pending = 0 ORDER BY seq DESC LIMIT 1`).get(threadId);
    return row && toMessage(row);
  }

  // The newest user message a run could have answered: one somebody actually sent when there is one (the drain message and
  // the restart and stall continuations are the server's own prompts), and not one still waiting, transcribing or held.
  latestUserMessage(threadId) {
    const base = `SELECT * FROM messages WHERE threadId = ? AND role = 'user' AND pending NOT IN (1, 2, 5)`;
    const sent = `AND json_extract(meta, '$.source') IS NOT 'drain' AND json_extract(meta, '$.autoContinue') IS NULL AND json_extract(meta, '$.stallContinue') IS NULL`;
    const row = this.db.prepare(`${base} ${sent} ORDER BY seq DESC LIMIT 1`).get(threadId) ?? this.db.prepare(`${base} ORDER BY seq DESC LIMIT 1`).get(threadId);
    return row && toMessage(row);
  }

  // The user messages a run has read, from the message it began with onwards (the cut-off turn's messages, for the quiet rule).
  readUserMessagesFrom(threadId, firstId) {
    const rows = this.db.prepare(`SELECT * FROM messages WHERE threadId = ? AND role = 'user' AND pending = 0 AND seq >= (SELECT seq FROM messages WHERE id = ?) ORDER BY seq`).all(threadId, firstId);
    return rows.map(toMessage);
  }

  // Has the bot stored any assistant text in the thread since the given message? (Used to tell whether a drain turn
  // that a restart cut off had already said something: it is then kept; with nothing stored its drain message goes.)
  hasReplyAfter(threadId, messageId) {
    const row = this.db
      .prepare(`SELECT 1 AS found FROM messages WHERE threadId = ? AND role = 'assistant' AND trim(text) <> '' AND seq > (SELECT seq FROM messages WHERE id = ?) LIMIT 1`)
      .get(threadId, messageId);
    return Boolean(row);
  }

  // The newest restart continuation of a drain run that a run has read. Only the fallback for threads whose run
  // began before runFirstId was recorded.
  lastDrainContinuation(threadId) {
    const row = this.db.prepare(`SELECT * FROM messages WHERE threadId = ? AND role = 'user' AND pending = 0 AND json_extract(meta, '$.source') = 'drain' AND json_extract(meta, '$.autoContinue') IS NOT NULL ORDER BY seq DESC LIMIT 1`).get(threadId);
    return row && toMessage(row);
  }

  // Points the preview back at the newest real message, after messages were deleted (the drain never counts).
  // Leaves updatedAt alone: deleting a message is not new activity.
  restorePreview(threadId) {
    const roles = [...PREVIEW_ROLES].map((r) => `'${r}'`).join(',');
    const row = this.db
      .prepare(`SELECT text FROM messages WHERE threadId = ? AND role IN (${roles}) AND trim(text) <> '' AND NOT (role = 'assistant' AND trim(text) = 'NO_REPLY') AND COALESCE(json_extract(meta, '$.source'), '') <> 'drain' ORDER BY seq DESC LIMIT 1`)
      .get(threadId);
    return this.updateThread(threadId, { preview: row ? previewOf(row.text) : '' });
  }

  takePending(id) {
    this.db.prepare('UPDATE messages SET pending = 0 WHERE id = ?').run(id);
  }

  hasFlaggedPending(threadId) {
    return Boolean(this.db.prepare(`SELECT 1 FROM messages WHERE threadId = ? AND pending IN (1, 4) AND json_extract(meta, '$.steveWaiting') = 1 LIMIT 1`).get(threadId));
  }

  ownerWroteSince(threadId, sinceIso) {
    return Boolean(
      this.db
        .prepare(`SELECT 1 FROM messages WHERE threadId = ? AND role = 'user' AND createdAt >= ? AND json_extract(meta, '$.source') = '${OWNER_SOURCE}' AND json_extract(meta, '$.stallContinue') IS NULL LIMIT 1`)
        .get(threadId, sinceIso),
    );
  }

  lastOwnerMessageAt(threadId) {
    const row = this.db
      .prepare(`SELECT MAX(createdAt) AS at FROM messages WHERE threadId = ? AND role = 'user' AND json_extract(meta, '$.source') = '${OWNER_SOURCE}' AND json_extract(meta, '$.autoContinue') IS NULL AND json_extract(meta, '$.stallContinue') IS NULL`)
      .get(threadId);
    return row?.at ?? null;
  }

  // Voice notes (pending = 5): kept out of every queue query above until their transcript is in.

  waitingTranscripts() {
    return this.db.prepare('SELECT * FROM messages WHERE pending = 5 ORDER BY seq').all().map(toMessage);
  }

  // The mime of the attachment saved at exactly this path in one of the thread's messages, or undefined.
  attachmentMime(threadId, path) {
    const row = this.db
      .prepare(`SELECT json_extract(a.value, '$.mime') AS mime FROM messages m, json_each(m.meta, '$.attachments') a WHERE m.threadId = ? AND json_extract(a.value, '$.path') = ? LIMIT 1`)
      .get(threadId, path);
    if (row) return row.mime ?? '';
    const poster = path.endsWith(POSTER_SUFFIX)
      ? this.db
          .prepare(`SELECT 1 AS found FROM messages m, json_each(m.meta, '$.attachments') a WHERE m.threadId = ? AND json_extract(a.value, '$.path') = ? AND json_extract(a.value, '$.video.posterUrl') IS NOT NULL LIMIT 1`)
          .get(threadId, path.slice(0, -POSTER_SUFFIX.length))
      : null;
    return poster ? 'image/jpeg' : undefined;
  }

  // True while a voice note on the thread is still being transcribed.
  hasTranscribing(threadId) {
    return Boolean(this.db.prepare('SELECT 1 FROM messages WHERE threadId = ? AND pending = 5 LIMIT 1').get(threadId));
  }

  // Lets a transcribed voice note join the queue. False when it was already released or cancelled (Stop, delete).
  releaseTranscript(id) {
    return this.db.prepare('UPDATE messages SET pending = 1 WHERE id = ? AND pending = 5').run(id).changes > 0;
  }

  // Held reports (pending = 2): child reports kept back for batching. They never start a run on their
  // own (every queue query above looks at pending = 1); the next run on the thread absorbs them.

  heldCount(threadId) {
    return this.db.prepare('SELECT COUNT(*) AS n FROM messages WHERE threadId = ? AND pending = 2').get(threadId).n;
  }

  // Hands the thread's held reports to a run (pending = 3, in flight) and returns them in the order
  // they arrived. settleHeld marks them delivered when the run finishes, or holds them again when it
  // fails, is stopped or the server restarts, so a run that never ends can't lose them.
  takeHeld(threadId) {
    const rows = this.db.prepare('SELECT * FROM messages WHERE threadId = ? AND pending = 2 ORDER BY seq').all(threadId);
    if (rows.length) this.db.prepare('UPDATE messages SET pending = 3 WHERE threadId = ? AND pending = 2').run(threadId);
    return rows.map(toMessage);
  }

  // Returns true when the thread had in-flight reports. Without a thread id, holds every in-flight
  // report again (after a restart).
  settleHeld(threadId, delivered) {
    const next = delivered ? 0 : 2;
    const { changes } = threadId
      ? this.db.prepare('UPDATE messages SET pending = ? WHERE threadId = ? AND pending = 3').run(next, threadId)
      : this.db.prepare('UPDATE messages SET pending = ? WHERE pending = 3').run(next);
    return changes > 0;
  }

  // Thread ids with held reports, oldest held report first.
  heldThreads() {
    return this.db
      .prepare('SELECT threadId, MIN(seq) AS first FROM messages WHERE pending = 2 GROUP BY threadId ORDER BY first')
      .all()
      .map((row) => row.threadId);
  }

  // Live input: a message written to a running claude process stays pending = 4 until the process reads it
  // (so a restart, which kills the process, puts it back in the queue instead of losing it).
  // markWritten: written, unread. takePending (above): read. requeue: back in the queue.
  markWritten(id) {
    this.db.prepare('UPDATE messages SET pending = 4 WHERE id = ?').run(id);
  }

  requeue(id) {
    this.db.prepare('UPDATE messages SET pending = 1 WHERE id = ?').run(id);
  }

  // After a restart: every message written to a process that is now gone and never read goes back in the queue.
  requeueWritten() {
    this.db.prepare('UPDATE messages SET pending = 1 WHERE pending = 4').run();
  }

  clearPending(threadId) {
    const ids = this.db.prepare('SELECT id FROM messages WHERE threadId = ? AND pending IN (1, 5)').all(threadId).map((row) => row.id);
    this.db.prepare('UPDATE messages SET pending = 0 WHERE threadId = ? AND pending IN (1, 5)').run(threadId);
    return ids;
  }
}

// The state fields a card shows for its question's state row. A snooze that has run out reads as open.
function overlay(row, at) {
  if (!row || row.state === 'open') return { state: 'open', answer: null, answeredAt: null, snoozeUntil: null, closedAt: null };
  if (row.state === 'answered') return { state: 'answered', answer: row.answer, answeredAt: row.answeredAt, snoozeUntil: null, closedAt: null };
  if (row.state === 'closed') return { state: 'closed', answer: null, answeredAt: null, snoozeUntil: null, closedAt: row.closedAt };
  if (row.snoozeUntil > at) return { state: 'snoozed', answer: null, answeredAt: null, snoozeUntil: row.snoozeUntil, closedAt: null };
  return { state: 'open', answer: null, answeredAt: null, snoozeUntil: null, closedAt: null };
}

function toArtifactRow(row) {
  let board = null;
  try {
    board = row.board ? JSON.parse(row.board) : null;
  } catch {}
  return { ...row, kind: row.kind ?? 'doc', board, shareable: Boolean(row.shareable), archived: Boolean(row.archived) };
}

function toMessage(row) {
  return { id: row.id, threadId: row.threadId, role: row.role, text: row.text, createdAt: row.createdAt, meta: JSON.parse(row.meta || '{}') };
}

export const liveHelpers = new Map();

export function publicThread(thread) {
  if (!thread) return thread;
  return { ...Object.fromEntries(PUBLIC.map((key) => [key, thread[key] ?? null])), helpers: liveHelpers.get(thread.id) ?? null };
}
