import { lstatSync, realpathSync, statSync } from 'node:fs';
import { extname, isAbsolute, join, normalize, relative, sep } from 'node:path';

export const RESERVED_PREFIXES = ['/s/', '/d/', '/b/', '/robots.txt'];
const MAX_PATTERNS = 64;
const MAX_PATTERN_LENGTH = 200;
const MAX_URL_LENGTH = 2048;
const MAX_SOURCE_LENGTH = 500;
const LOOPBACK_HOSTS = new Map([
  ['127.0.0.1', '127.0.0.1'],
  ['localhost', '127.0.0.1'],
  ['[::1]', '[::1]'],
]);

export class BoardError extends Error {
  constructor(message, status = 400) {
    super(message);
    this.status = status;
  }
}

export function parsePorts(value) {
  return new Set(
    String(value ?? '')
      .split(',')
      .map((s) => s.trim())
      .filter((s) => /^\d{1,5}$/.test(s))
      .map(Number)
      .filter((n) => n >= 1 && n <= 65535),
  );
}

/**
 * Splits a path into decoded segments, or returns null when it is not canonical: it must start with "/", have no empty,
 * "." or ".." segments (raw or percent-encoded), no "/" or "\" inside a segment once decoded, no control characters.
 */
export function canonicalSegments(path, { maxLength = MAX_URL_LENGTH } = {}) {
  if (typeof path !== 'string' || !path.startsWith('/') || path.length > maxLength) return null;
  if (path.includes('\\') || /[\0-\x1f\x7f]/.test(path)) return null;
  if (path === '/') return [];
  const raw = path.slice(1).split('/');
  const out = [];
  for (let i = 0; i < raw.length; i++) {
    const part = raw[i];
    if (part === '') {
      if (i === raw.length - 1) {
        out.push('');
        continue;
      }
      return null;
    }
    let decoded;
    try {
      decoded = decodeURIComponent(part);
    } catch {
      return null;
    }
    if (decoded === '.' || decoded === '..' || /[/\\\0-\x1f\x7f]/.test(decoded)) return null;
    out.push(decoded);
  }
  return out;
}

function segmentMatches(pattern, text) {
  let states = new Set([0]);
  const close = (set) => {
    for (const p of [...set]) {
      let q = p;
      while (pattern[q] === '*') set.add(++q);
    }
    return set;
  };
  states = close(states);
  for (const ch of text) {
    const next = new Set();
    for (const p of states) {
      const token = pattern[p];
      if (token === undefined) continue;
      if (token === '*') next.add(p);
      else if (token === '#') {
        if (ch >= '0' && ch <= '9') {
          next.add(p);
          next.add(p + 1);
        }
      } else if (token === ch) next.add(p + 1);
    }
    states = close(next);
    if (!states.size) return false;
  }
  for (const p of states) {
    if (p === pattern.length) return true;
  }
  return false;
}

export function validPattern(pattern) {
  if (typeof pattern !== 'string' || !pattern.startsWith('/') || pattern.length > MAX_PATTERN_LENGTH) return false;
  if (/[\0-\x1f\x7f\\?]/.test(pattern)) return false;
  const parts = pattern.slice(1).split('/');
  return parts.every((part, i) => {
    if (part === '**') return i === parts.length - 1;
    if (part.includes('**')) return false;
    if (part === '.' || part === '..') return false;
    return part !== '' || i === parts.length - 1;
  });
}

/**
 * Whether decoded path segments match one allow pattern: literal text, `*` (any run inside a segment), `#` (one or more
 * digits) and a final `**`. A pattern also matches the path with one trailing slash added. Linear, never backtracks.
 */
export function patternMatches(pattern, segments) {
  const parts = pattern === '/' ? [] : pattern.slice(1).split('/');
  const text = segments.at(-1) === '' && parts.at(-1) !== '' ? segments.slice(0, -1) : segments;
  for (let i = 0; i < parts.length; i++) {
    if (parts[i] === '**') return true;
    if (i >= text.length || !segmentMatches(parts[i], text[i])) return false;
  }
  return parts.length === text.length;
}

export const allowed = (patterns, segments) => Array.isArray(patterns) && patterns.some((p) => patternMatches(p, segments));

/** A proxied board's upstream, http://<loopback>:<port>/<prefix>/, checked against the allowed ports. */
export function parseUpstreamUrl(value, { ports, forbiddenPorts = [] } = {}) {
  if (typeof value !== 'string' || value.length > MAX_URL_LENGTH) throw new BoardError('upstream must be a loopback URL or a path in the data dir');
  let url;
  try {
    url = new URL(value);
  } catch {
    throw new BoardError('upstream is not a valid URL');
  }
  if (url.protocol !== 'http:') throw new BoardError('upstream must be http:// on 127.0.0.1');
  if (url.username || url.password) throw new BoardError('upstream must not carry credentials');
  if (url.search || url.hash || value.includes('?') || value.includes('#')) throw new BoardError('upstream must not have a query or fragment');
  const host = LOOPBACK_HOSTS.get(url.hostname.toLowerCase());
  if (!host) throw new BoardError('upstream must be on 127.0.0.1 (loopback only)');
  if (!url.port) throw new BoardError('upstream needs an explicit port');
  const port = Number(url.port);
  if (!ports?.has(port)) throw new BoardError(`upstream port ${port} is not in PINGU_BOARD_UPSTREAMS`);
  if (forbiddenPorts.includes(port)) throw new BoardError(`upstream port ${port} is Pingu's own`);
  const prefix = url.pathname;
  const written = /^[a-z][a-z0-9+.-]*:\/\/[^/?#]*(\/[^?#]*)?/i.exec(value)?.[1] ?? '';
  if (written !== prefix || canonicalSegments(written) === null) throw new BoardError('upstream path must be written canonically (no . or .. segments, no //)');
  const segments = canonicalSegments(prefix);
  if (!segments || prefix === '/' || !prefix.endsWith('/') || segments.slice(0, -1).some((s) => !s)) throw new BoardError('upstream needs a path prefix such as /board/ (canonical, ending in /)');
  if (!/^(\/[A-Za-z0-9._~-]+)+\/$/.test(prefix)) throw new BoardError('upstream prefix segments may use only letters, digits, ".", "_", "~" and "-"');
  if (RESERVED_PREFIXES.some((r) => prefix.startsWith(r) || r.startsWith(prefix))) throw new BoardError(`upstream prefix ${prefix} clashes with a share route`);
  return { origin: `http://${host}:${port}`, host: host.replace(/^\[|\]$/g, ''), port, prefix, url: `http://${host}:${port}${prefix}` };
}

const forbiddenSegments = (segments) => segments[0] === 'state' || segments.includes('.git') || segments.some((s) => s.startsWith('.'));

/** A static board's path relative to the data dir: a folder (ending in /) or one .html file. */
export function parseStaticPath(value) {
  if (typeof value !== 'string' || !value || value.length > 500) throw new BoardError('upstream must be a loopback URL or a path in the data dir');
  if (isAbsolute(value) || value.includes('\\') || value.includes('\0')) throw new BoardError('a static board path must be relative to the data dir');
  const folder = value.endsWith('/');
  const bare = folder ? value.slice(0, -1) : value;
  if (!bare || normalize(bare) !== bare || bare.split('/').includes('..')) throw new BoardError('a static board path must be canonical and inside the data dir');
  if (forbiddenSegments(bare.split('/'))) throw new BoardError('a static board path may not be in state/, .git or a dotfile');
  if (bare.split('/')[0] !== 'boards' || bare === 'boards') throw new BoardError('a static board lives under boards/ in the data dir (boards/<name>/ or boards/<name>.html)');
  if (!folder && !/\.html?$/i.test(bare)) throw new BoardError('a static board is a folder (ending in /) or an .html file');
  return { path: bare, folder };
}

export function parseUpstream(value, options) {
  if (typeof value === 'string' && /^[a-z]+:\/\//i.test(value)) return { type: 'proxy', ...parseUpstreamUrl(value, options) };
  return { type: 'static', ...parseStaticPath(value) };
}

export function checkViewUrl(value) {
  if (typeof value !== 'string' || value.length > MAX_URL_LENGTH) throw new BoardError('viewUrl must be an http(s) URL');
  let url;
  try {
    url = new URL(value);
  } catch {
    throw new BoardError('viewUrl is not a valid URL');
  }
  if (!['https:', 'http:'].includes(url.protocol)) throw new BoardError('viewUrl must be an http(s) URL');
  if (url.username || url.password) throw new BoardError('viewUrl must not carry credentials');
  return url.href;
}

export function checkAllow(value) {
  if (value === undefined || value === null) return [];
  if (!Array.isArray(value) || value.length > MAX_PATTERNS) throw new BoardError(`allow must be a list of at most ${MAX_PATTERNS} path patterns`);
  for (const pattern of value) {
    if (!validPattern(pattern)) throw new BoardError(`invalid allow pattern ${JSON.stringify(String(pattern)).slice(0, 80)}: a path starting with /, segments of text, * and #, and ** only at the end`);
  }
  return [...new Set(value)];
}

export function checkSource(value) {
  if (value === undefined || value === null || value === '') return null;
  if (typeof value !== 'string' || value.length > MAX_SOURCE_LENGTH || /[\0-\x1f\x7f]/.test(value)) throw new BoardError(`source must be one line of at most ${MAX_SOURCE_LENGTH} characters`);
  return value.trim();
}

/** Where a share viewer reaches a board: a proxied board's own prefix, or /b/<id>/ for a static one. */
export function sharePrefix(row) {
  const up = row.board?.upstream;
  if (!up) return null;
  if (/^[a-z]+:\/\//i.test(up)) {
    try {
      return new URL(up).pathname;
    } catch {
      return null;
    }
  }
  return `/b/${row.id}/`;
}

/** Pingu's own ports (configured and actually bound): a board may never proxy to them. */
export const ownPorts = (config) => [config.port, config.sharePort, config.boundPort, config.boundSharePort].filter(Boolean).map(Number);

export const covers = (prefix, path) => Boolean(prefix) && (path === prefix.slice(0, -1) || path.startsWith(prefix));

const TYPES = {
  '.html': 'text/html; charset=utf-8',
  '.htm': 'text/html; charset=utf-8',
  '.css': 'text/css; charset=utf-8',
  '.js': 'text/javascript; charset=utf-8',
  '.mjs': 'text/javascript; charset=utf-8',
  '.json': 'application/json; charset=utf-8',
  '.txt': 'text/plain; charset=utf-8',
  '.svg': 'image/svg+xml',
  '.png': 'image/png',
  '.jpg': 'image/jpeg',
  '.jpeg': 'image/jpeg',
  '.gif': 'image/gif',
  '.webp': 'image/webp',
  '.avif': 'image/avif',
  '.ico': 'image/x-icon',
  '.woff': 'font/woff',
  '.woff2': 'font/woff2',
  '.ttf': 'font/ttf',
  '.otf': 'font/otf',
  '.mp4': 'video/mp4',
  '.webm': 'video/webm',
  '.mp3': 'audio/mpeg',
};

/**
 * The file a static board serves for the segments after its prefix, or null. The board's root and every file must
 * resolve inside the data dir and inside the board's own folder; dotfiles, state/ and .git never resolve.
 */
export function staticFile(dataDir, board, rest, privateDirs = []) {
  let root;
  try {
    root = realpathSync(dataDir);
  } catch {
    return null;
  }
  const { path, folder } = parseStaticPath(board.folder ? `${board.path}/` : board.path);
  const base = join(root, path);
  let realBase;
  try {
    realBase = realpathSync(base);
  } catch {
    return null;
  }
  const inside = (child, parent) => {
    const rel = relative(parent, child);
    return rel === '' || (!rel.startsWith('..') && !isAbsolute(rel));
  };
  if (!inside(realBase, root) || forbiddenSegments(relative(root, realBase).split(sep))) return null;
  let target;
  if (!folder) {
    if (rest.length && !(rest.length === 1 && rest[0] === '')) return null;
    target = realBase;
  } else {
    const parts = rest.at(-1) === '' ? [...rest.slice(0, -1), 'index.html'] : rest.length ? rest : ['index.html'];
    if (parts.some((s) => !s || s.startsWith('.'))) return null;
    let real;
    try {
      lstatSync(join(realBase, ...parts));
      real = realpathSync(join(realBase, ...parts));
    } catch {
      return null;
    }
    if (!inside(real, realBase) || forbiddenSegments(relative(root, real).split(sep))) return null;
    target = real;
  }
  let stat;
  try {
    stat = statSync(target);
  } catch {
    return null;
  }
  if (!stat.isFile()) return null;
  for (const dir of privateDirs.filter(Boolean)) {
    let realDir;
    try {
      realDir = realpathSync(dir);
    } catch {
      continue;
    }
    if (inside(target, realDir)) return null;
  }
  if (!inside(target, join(root, 'boards'))) return null;
  return { file: target, size: stat.size, mtime: stat.mtime, type: TYPES[extname(target).toLowerCase()] ?? 'application/octet-stream' };
}
