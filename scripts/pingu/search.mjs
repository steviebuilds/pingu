import { lstatSync, mkdirSync, readFileSync, readdirSync, rmSync, statSync } from 'node:fs';
import { join } from 'node:path';

const SCHEMA_VERSION = '1';
const MAX_FILE_BYTES = 2 * 1024 * 1024;
const TEXT_FILE = /\.(md|txt)$/i;
const SKIP_DIRS = new Set(['.git', 'node_modules']);

export class SearchError extends Error {}

export function indexPath(dataDir) {
  return join(dataDir, 'state', 'search', 'index.db');
}

function skipDirectory(rel) {
  return rel === 'state' || rel === '.claude/worktrees' || /^reports\/(.+\/)?raw$/.test(rel) || SKIP_DIRS.has(rel.split('/').pop());
}

export function scanFiles(dataDir) {
  const found = new Map();
  const walk = (dir, rel) => {
    let entries;
    try {
      entries = readdirSync(dir, { withFileTypes: true });
    } catch {
      return;
    }
    for (const entry of entries) {
      const childRel = rel ? `${rel}/${entry.name}` : entry.name;
      const full = join(dir, entry.name);
      if (entry.isDirectory()) {
        if (!skipDirectory(childRel)) walk(full, childRel);
        continue;
      }
      if (!TEXT_FILE.test(entry.name)) continue;
      try {
        const st = entry.isSymbolicLink() ? statSync(full) : lstatSync(full);
        if (!st.isFile() || st.size > MAX_FILE_BYTES) continue;
        found.set(childRel, { mtimeMs: Math.floor(st.mtimeMs), size: st.size });
      } catch {}
    }
  };
  walk(dataDir, '');
  return found;
}

export function chunkText(text) {
  const lines = text.split('\n');
  const chunks = [];
  let start = 0;
  let size = 0;
  const flush = (end) => {
    const body = lines.slice(start, end).join('\n');
    if (body.trim()) chunks.push({ startLine: start + 1, body });
    start = end;
    size = 0;
  };
  for (let i = 0; i < lines.length; i++) {
    size += lines[i].length + 1;
    const next = i + 1;
    if (size >= 700 || next - start >= 16 || (lines[i].trim() === '' && size >= 200)) flush(next);
  }
  flush(lines.length);
  return chunks;
}

async function openDatabase(file) {
  let sqlite;
  try {
    sqlite = await import('node:sqlite');
  } catch {
    throw new SearchError(`this Node (${process.version}) has no node:sqlite; Node 22.13 or later is needed. Meanwhile: grep -rniI "<words>" --include='*.md' <data dir>`);
  }
  return new sqlite.DatabaseSync(file);
}

function createSchema(db) {
  try {
    db.exec(`
      CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY, value TEXT);
      CREATE TABLE IF NOT EXISTS files(path TEXT PRIMARY KEY, mtime_ms INTEGER NOT NULL, size INTEGER NOT NULL);
      CREATE VIRTUAL TABLE IF NOT EXISTS chunks USING fts5(body, path UNINDEXED, start_line UNINDEXED, tokenize = 'porter unicode61 remove_diacritics 2');
    `);
  } catch (error) {
    if (/fts5/i.test(String(error?.message))) {
      throw new SearchError('this Node\'s SQLite was built without FTS5, so pingu search cannot index. Use grep instead: grep -rniI "<words>" --include=\'*.md\' <data dir>');
    }
    throw error;
  }
}

export async function refreshIndex(dataDir, { rebuild = false } = {}) {
  const file = indexPath(dataDir);
  mkdirSync(join(dataDir, 'state', 'search'), { recursive: true });
  if (rebuild) {
    for (const suffix of ['', '-wal', '-shm', '-journal']) rmSync(file + suffix, { force: true });
  }
  let db = await openDatabase(file);
  try {
    createSchema(db);
  } catch (error) {
    if (error instanceof SearchError) throw error;
    db.close();
    for (const suffix of ['', '-wal', '-shm', '-journal']) rmSync(file + suffix, { force: true });
    db = await openDatabase(file);
    createSchema(db);
  }
  const version = db.prepare("SELECT value FROM meta WHERE key = 'schema'").get()?.value;
  if (version !== SCHEMA_VERSION) {
    db.exec('DELETE FROM chunks; DELETE FROM files;');
    db.prepare("INSERT OR REPLACE INTO meta(key, value) VALUES ('schema', ?)").run(SCHEMA_VERSION);
  }
  const seen = scanFiles(dataDir);
  const known = new Map(db.prepare('SELECT path, mtime_ms, size FROM files').all().map((row) => [row.path, row]));
  const stale = [];
  const fresh = [];
  for (const [path, info] of seen) {
    const old = known.get(path);
    if (!old) fresh.push(path);
    else if (old.mtime_ms !== info.mtimeMs || old.size !== info.size) {
      stale.push(path);
      fresh.push(path);
    }
  }
  let removed = 0;
  for (const path of known.keys()) {
    if (seen.has(path)) continue;
    stale.push(path);
    removed++;
  }
  db.exec('BEGIN');
  try {
    for (let i = 0; i < stale.length; i += 400) {
      const group = stale.slice(i, i + 400);
      const marks = group.map(() => '?').join(',');
      db.prepare(`DELETE FROM chunks WHERE path IN (${marks})`).run(...group);
      db.prepare(`DELETE FROM files WHERE path IN (${marks})`).run(...group);
    }
    const insertChunk = db.prepare('INSERT INTO chunks(body, path, start_line) VALUES (?, ?, ?)');
    const insertFile = db.prepare('INSERT OR REPLACE INTO files(path, mtime_ms, size) VALUES (?, ?, ?)');
    for (const path of fresh) {
      let text;
      try {
        text = readFileSync(join(dataDir, path), 'utf8');
      } catch {
        continue;
      }
      for (const chunk of chunkText(text)) insertChunk.run(chunk.body, path, chunk.startLine);
      const info = seen.get(path);
      insertFile.run(path, info.mtimeMs, info.size);
    }
    db.exec('COMMIT');
  } catch (error) {
    db.exec('ROLLBACK');
    db.close();
    throw error;
  }
  return { db, files: seen.size, changed: fresh.length, removed };
}

export function queryTerms(query) {
  const terms = [];
  const pattern = /"([^"]*)"|(\S+)/g;
  let match;
  while ((match = pattern.exec(query))) {
    const phrase = match[1] !== undefined;
    const raw = match[1] ?? match[2];
    const prefix = !phrase && raw.endsWith('*');
    const words = raw.split(/[^\p{L}\p{N}_]+/u).filter(Boolean);
    if (words.length === 0) continue;
    terms.push({ words, prefix: prefix && words.length === 1 });
  }
  return terms;
}

export function buildMatch(terms, joiner) {
  return terms.map((term) => `"${term.words.join(' ')}"${term.prefix ? '*' : ''}`).join(` ${joiner} `);
}

export function globToRegExp(glob) {
  let source = '';
  for (let i = 0; i < glob.length; i++) {
    const c = glob[i];
    if (c === '*') {
      if (glob[i + 1] === '*') {
        i++;
        if (glob[i + 1] === '/') {
          i++;
          source += '(?:.*/)?';
        } else source += '.*';
      } else source += '[^/]*';
    } else if (c === '?') source += '[^/]';
    else source += c.replace(/[.+^${}()|[\]\\]/g, '\\$&');
  }
  const anchored = glob.includes('/') ? `^${source}$` : `(?:^|/)${source}$`;
  return new RegExp(anchored, 'i');
}

function pickLine(chunk, terms) {
  const lines = chunk.body.split('\n');
  const stems = terms.flatMap((term) => term.words).map((word) => word.toLowerCase().slice(0, Math.max(3, Math.min(word.length, 5)))).filter((s) => s.length >= 2);
  for (let i = 0; i < lines.length; i++) {
    const lower = lines[i].toLowerCase();
    if (stems.some((stem) => lower.includes(stem))) return { line: chunk.startLine + i, text: lines[i] };
  }
  const first = lines.findIndex((line) => line.trim() !== '');
  return { line: chunk.startLine + Math.max(first, 0), text: lines[Math.max(first, 0)] ?? '' };
}

function tidy(text) {
  const flat = text.trim().replace(/\s+/g, ' ');
  return flat.length > 200 ? `${flat.slice(0, 197)}...` : flat;
}

export function runQuery(db, query, { limit = 10, pathGlob } = {}) {
  const terms = queryTerms(query);
  if (terms.length === 0) throw new SearchError('the query has no searchable words');
  const glob = pathGlob ? globToRegExp(pathGlob) : null;
  const fetchCount = glob ? 2000 : Math.min(500, Math.max(50, limit * 8));
  const statement = db.prepare('SELECT path, start_line, body, bm25(chunks) AS score FROM chunks WHERE chunks MATCH ? ORDER BY score LIMIT ?');
  let rows = statement.all(buildMatch(terms, 'AND'), fetchCount);
  if (rows.length === 0 && terms.length > 1) rows = statement.all(buildMatch(terms, 'OR'), fetchCount);
  const results = [];
  const used = new Set();
  for (const row of rows) {
    if (used.has(row.path)) continue;
    if (glob && !glob.test(row.path)) continue;
    used.add(row.path);
    const picked = pickLine({ body: row.body, startLine: Number(row.start_line) }, terms);
    results.push({ path: row.path, line: picked.line, score: Math.round(-row.score * 1000) / 1000, snippet: tidy(picked.text) });
    if (results.length >= limit) break;
  }
  return results;
}

export async function search(dataDir, query, options = {}) {
  const index = await refreshIndex(dataDir, { rebuild: options.rebuild });
  try {
    return { results: runQuery(index.db, query, options), files: index.files, changed: index.changed };
  } finally {
    index.db.close();
  }
}
