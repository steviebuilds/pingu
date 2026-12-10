import { createHash, randomBytes, timingSafeEqual } from 'node:crypto';
import { appendFileSync, createReadStream, mkdirSync, renameSync, statSync } from 'node:fs';
import { createServer, request as httpRequest } from 'node:http';
import { isIP } from 'node:net';
import { dirname, join } from 'node:path';
import { pipeline } from 'node:stream';
import { allowed, canonicalSegments, covers, ownPorts, parseUpstreamUrl, sharePrefix, staticFile } from './boards.mjs';
import { boardPorts, shareBaseUrl } from './config.mjs';
import { PAGE_CSP, documentPage } from './markdown.mjs';
import { newId } from './store.mjs';

export const COOKIE = '__Secure-pingu-share';
export const DEFAULT_DAYS = 7;
export const MAX_DAYS = 90;
const DAY_MS = 24 * 60 * 60 * 1000;
const SESSION_MS = 12 * 60 * 60 * 1000;
const TOKEN = /^[A-Za-z0-9_-]{43}$/;
const MAX_LIVE_LINKS = 50;
const SESSIONS_PER_LINK = 500;
const OPENS_PER_LINK = 300;
const OPENS_PER_ADDRESS = 10;
const MAX_RENDER_BYTES = 256 * 1024;
const OPENS_WINDOW_MS = 10 * 60 * 1000;
const SOCKET_IDLE_MS = 120_000;
const AUDIT_GENERATIONS = 3;
const MAX_COOKIES = 8;
const MAX_QUERY = 4096;
const FAIL_WINDOW_MS = 10 * 60 * 1000;
const FAILS_PER_WINDOW = 10;
const BLOCK_START_MS = 60 * 1000;
const BLOCK_MAX_MS = 60 * 60 * 1000;
const GLOBAL_FAILS_PER_MINUTE = 120;
const BUCKET_RATE = 20;
const BUCKET_BURST = 400;
const INFLIGHT_PER_LINK = 24;
const STREAMS_PER_LINK = 4;
const INFLIGHT_GLOBAL = 256;
const UPSTREAM_HEADERS_MS = 10_000;
const UPSTREAM_IDLE_MS = 60_000;
const UPSTREAM_TOTAL_MS = 10 * 60 * 1000;
const SWEEP_MS = 15_000;
const USED_WRITE_MS = 60_000;
const VIEW_LOG_MS = 60_000;
const AUDIT_MAX_BYTES = 5 * 1024 * 1024;
const LOOPBACK = new Set(['127.0.0.1', '::1', '::ffff:127.0.0.1']);
const FORWARD_REQUEST = ['accept', 'accept-language', 'accept-encoding', 'range', 'if-range', 'if-none-match', 'if-modified-since'];
const KEEP_RESPONSE = ['content-type', 'content-length', 'content-encoding', 'content-range', 'accept-ranges', 'etag', 'last-modified', 'vary'];
const BARE = 'Not found\n';
const BOARD_CSP = "frame-ancestors 'none'; base-uri 'self'; form-action 'none'; object-src 'none'; worker-src 'none'";
const HARDENING = {
  'cache-control': 'no-store',
  'referrer-policy': 'no-referrer',
  'x-robots-tag': 'noindex, nofollow',
  'x-content-type-options': 'nosniff',
  'x-frame-options': 'DENY',
  'cross-origin-resource-policy': 'same-origin',
  'cross-origin-opener-policy': 'same-origin',
};

export class ShareError extends Error {
  constructor(status, message) {
    super(message);
    this.status = status;
  }
}

const sha256 = (text) => createHash('sha256').update(text).digest('hex');
const iso = (ms) => new Date(ms).toISOString();

/** The client's address: the socket's, or behind a loopback proxy (Tailscale Serve or Funnel) the right-most X-Forwarded-For entry. */
export function clientAddress(req) {
  const peer = req.socket.remoteAddress ?? '';
  if (!LOOPBACK.has(peer)) return peer;
  const forwarded = String(req.headers['x-forwarded-for'] ?? '').split(',').map((s) => s.trim()).filter(Boolean).at(-1);
  return forwarded && isIP(forwarded) ? forwarded : peer;
}

function ipv6Groups(address) {
  const [head, tail = ''] = address.split('::');
  const a = head ? head.split(':') : [];
  const b = address.includes('::') ? (tail ? tail.split(':') : []) : [];
  return [...a, ...Array(Math.max(0, 8 - a.length - b.length)).fill('0'), ...b].map((g) => g.toLowerCase());
}

/** The address cut down for the audit log (IPv4 /24, IPv6 /48) and for the limiter (IPv4 whole, IPv6 /48). */
export function coarse(address, { forLimit = false } = {}) {
  const v4 = /^(?:::ffff:)?(\d+)\.(\d+)\.(\d+)\.(\d+)$/i.exec(address);
  if (v4) return forLimit ? v4.slice(1).join('.') : `${v4[1]}.${v4[2]}.${v4[3]}.0`;
  if (isIP(address) === 6) {
    const groups = ipv6Groups(address.split('%')[0]);
    return `${groups.slice(0, 3).join(':')}::/48`;
  }
  return 'unknown';
}

const publicShare = (row) => ({
  id: row.id,
  artifactId: row.artifactId,
  label: row.label,
  createdBy: row.createdBy,
  createdAt: row.createdAt,
  expiresAt: row.expiresAt,
  revokedAt: row.revokedAt ?? null,
  lastUsedAt: row.lastUsedAt ?? null,
  useCount: row.useCount,
});

export class Shares {
  constructor({ config, store, bus, artifacts, now = () => Date.now() }) {
    Object.assign(this, { config, store, bus, artifacts, now });
    this.fails = new Map();
    this.globalFails = { minute: 0, count: 0 };
    this.buckets = new Map();
    this.inflight = new Map();
    this.streams = new Map();
    this.active = new Map();
    this.inflightTotal = 0;
    this.usedAt = new Map();
    this.viewedAt = new Map();
    this.opens = new Map();
    this.openLogged = new Map();
    this.auditFile = join(config.stateDir, 'pingu', 'share-access.jsonl');
    this.sweeper = setInterval(() => this.sweep(), SWEEP_MS);
    this.sweeper.unref();
  }

  status() {
    const base = shareBaseUrl(this.config.shareBaseUrl);
    if (!this.config.sharePort) return { on: false, error: 'sharing is off: set PINGU_SHARE_PORT and PINGU_SHARE_BASE_URL in pingu.env' };
    return base.error ? { on: false, error: base.error } : { on: true, origin: base.origin };
  }

  artifactRow(id) {
    const row = this.store.getArtifactRow(id);
    if (!row) throw new ShareError(404, 'artifact not found');
    return row;
  }

  shareable(row) {
    if (!row || row.archived || !row.shareable) return false;
    if (row.kind !== 'board') return true;
    return Boolean(sharePrefix(row)) && (!/^[a-z]+:\/\//i.test(row.board?.upstream ?? '') || Boolean(row.board?.allow?.length));
  }

  emitArtifact(id) {
    try {
      const { artifact } = this.artifacts.get(id);
      this.bus.emit('artifact.updated', { artifact });
    } catch {}
  }

  create(artifactId, { days, label, by }) {
    const status = this.status();
    if (!status.on) throw new ShareError(409, status.error);
    const row = this.artifactRow(artifactId);
    if (row.archived) throw new ShareError(409, 'an archived artifact cannot be shared');
    if (!this.shareable(row)) throw new ShareError(400, row.kind === 'board' ? 'this board is not shareable (set shareable: true and an allow list)' : 'this artifact is not shareable');
    if (days !== undefined && !(Number.isInteger(days) && days >= 1 && days <= MAX_DAYS)) throw new ShareError(400, `days must be a whole number from 1 to ${MAX_DAYS}`);
    if (label !== undefined && (typeof label !== 'string' || label.length > 80 || /[\0-\x1f\x7f]/.test(label))) throw new ShareError(400, 'label must be one line of at most 80 characters');
    if (this.store.liveShareLinks(artifactId, iso(this.now())).length >= MAX_LIVE_LINKS) throw new ShareError(409, `this artifact already has ${MAX_LIVE_LINKS} live links; revoke some first`);
    const token = randomBytes(32).toString('base64url');
    const scope = row.kind === 'board' ? row.board?.allow ?? [] : null;
    const link = this.store.insertShareLink({ id: newId('shr'), artifactId, tokenHash: sha256(token), label: label?.trim() ?? '', createdBy: by, expiresAt: iso(this.now() + (days ?? DEFAULT_DAYS) * DAY_MS), scope });
    this.emitArtifact(artifactId);
    return { share: publicShare(link), url: `${status.origin}/s/${token}` };
  }

  list(artifactId) {
    this.artifactRow(artifactId);
    return { shares: this.store.liveShareLinks(artifactId, iso(this.now())).map(publicShare) };
  }

  count(artifactId) {
    return this.store.liveShareLinks(artifactId, iso(this.now())).length;
  }

  revoke(linkId) {
    const link = typeof linkId === 'string' ? this.store.shareLink(linkId) : undefined;
    if (!link) throw new ShareError(404, 'share link not found');
    for (const id of this.store.revokeShareLinks({ id: link.id })) this.cut(id);
    this.emitArtifact(link.artifactId);
  }

  revokeArtifact(artifactId, { emit = true } = {}) {
    const ids = this.store.revokeShareLinks({ artifactId });
    for (const id of ids) this.cut(id);
    if (emit && ids.length) this.emitArtifact(artifactId);
    return ids.length;
  }

  cutArtifact(artifactId) {
    for (const entry of this.active.values()) if (entry.artifactId === artifactId) entry.stop();
  }

  cut(linkId) {
    for (const entry of this.active.values()) if (entry.linkId === linkId) entry.stop();
  }

  liveLink(link, at = this.now()) {
    if (!link || link.revokedAt || Date.parse(link.expiresAt) <= at) return null;
    const row = this.store.getArtifactRow(link.artifactId);
    return this.shareable(row) ? row : null;
  }

  contentPath(link, row) {
    return row.kind === 'board' ? sharePrefix(row) : `/d/${link.id}/`;
  }

  redeem(token, address = '') {
    const candidate = String(token).slice(0, 128);
    const hash = sha256(candidate);
    const link = this.store.shareLinkByHash(hash);
    if (!TOKEN.test(candidate) || !link || !timingSafeEqual(Buffer.from(hash, 'hex'), Buffer.from(link.tokenHash, 'hex'))) return null;
    const at = this.now();
    const row = this.liveLink(link, at);
    if (!row) return null;
    const recent = (key) => (this.opens.get(key) ?? []).filter((t) => at - t < OPENS_WINDOW_MS);
    const byLink = recent(link.id);
    const byAddress = recent(`${link.id} ${coarse(address)}`);
    if (byLink.length >= OPENS_PER_LINK || byAddress.length >= OPENS_PER_ADDRESS) return { limited: true };
    this.opens.set(link.id, [...byLink, at]);
    this.opens.set(`${link.id} ${coarse(address)}`, [...byAddress, at]);
    const sid = randomBytes(32).toString('base64url');
    const expires = Math.min(at + SESSION_MS, Date.parse(link.expiresAt));
    this.store.insertShareSession({ idHash: sha256(sid), linkId: link.id, expiresAt: iso(expires), keep: SESSIONS_PER_LINK });
    this.store.markShareUsed(link.id, { opened: true });
    this.usedAt.set(link.id, at);
    const path = this.contentPath(link, row);
    return { link, row, sid, path, cookiePath: path.slice(0, -1), maxAge: Math.max(1, Math.floor((expires - at) / 1000)) };
  }

  sessionFor(cookieHeader, path) {
    const values = [];
    for (const part of String(cookieHeader ?? '').split(';')) {
      const eq = part.indexOf('=');
      if (eq < 0 || part.slice(0, eq).trim() !== COOKIE) continue;
      values.push(part.slice(eq + 1).trim());
      if (values.length >= MAX_COOKIES) break;
    }
    if (!values.length) {
      this.store.shareSession(sha256(path));
      return null;
    }
    const at = this.now();
    for (const value of values) {
      const idHash = sha256(value.slice(0, 128));
      const session = this.store.shareSession(idHash);
      if (!TOKEN.test(value) || !session || Date.parse(session.expiresAt) <= at) continue;
      const link = this.store.shareLink(session.linkId);
      const row = this.liveLink(link, at);
      if (!row) continue;
      const prefix = this.contentPath(link, row);
      if (!covers(prefix, path)) continue;
      return { link, row, idHash, prefix };
    }
    return null;
  }

  sessionLive(idHash, linkId) {
    const session = this.store.shareSession(idHash);
    if (!session || session.linkId !== linkId || Date.parse(session.expiresAt) <= this.now()) return false;
    return Boolean(this.liveLink(this.store.shareLink(linkId)));
  }

  touch(linkId) {
    const at = this.now();
    if (at - (this.usedAt.get(linkId) ?? 0) < USED_WRITE_MS) return;
    this.usedAt.set(linkId, at);
    try {
      this.store.markShareUsed(linkId);
    } catch {}
  }

  blocked(address) {
    const at = this.now();
    const minute = Math.floor(at / 60_000);
    if (this.globalFails.minute === minute && this.globalFails.count >= GLOBAL_FAILS_PER_MINUTE) return true;
    const entry = this.fails.get(coarse(address, { forLimit: true }));
    return Boolean(entry && entry.blockedUntil > at);
  }

  failed(address) {
    const at = this.now();
    const minute = Math.floor(at / 60_000);
    if (this.globalFails.minute !== minute) this.globalFails = { minute, count: 0 };
    this.globalFails.count++;
    const key = coarse(address, { forLimit: true });
    let entry = this.fails.get(key);
    if (!entry) {
      if (this.fails.size >= 10_000) this.pruneFails(true);
      entry = { count: 0, windowStart: at, blockedUntil: 0, strikes: 0, seen: at };
      this.fails.set(key, entry);
    }
    entry.seen = at;
    if (at - entry.windowStart > FAIL_WINDOW_MS) Object.assign(entry, { count: 0, windowStart: at });
    if (++entry.count >= FAILS_PER_WINDOW) {
      entry.strikes++;
      entry.blockedUntil = at + Math.min(BLOCK_START_MS * 2 ** (entry.strikes - 1), BLOCK_MAX_MS);
      Object.assign(entry, { count: 0, windowStart: at });
    }
  }

  pruneFails(force = false) {
    const at = this.now();
    for (const [key, entry] of this.fails) {
      if (entry.blockedUntil < at && at - entry.seen > (force ? 0 : BLOCK_MAX_MS)) this.fails.delete(key);
    }
  }

  take(linkId) {
    const at = this.now();
    const bucket = this.buckets.get(linkId) ?? { tokens: BUCKET_BURST, at };
    bucket.tokens = Math.min(BUCKET_BURST, bucket.tokens + ((at - bucket.at) / 1000) * BUCKET_RATE);
    bucket.at = at;
    this.buckets.set(linkId, bucket);
    if (bucket.tokens < 1) return false;
    bucket.tokens -= 1;
    return true;
  }

  audit(event, { link, req, idHash }) {
    const at = this.now();
    if (event === 'view') {
      if (at - (this.viewedAt.get(idHash) ?? 0) < VIEW_LOG_MS) return;
      this.viewedAt.set(idHash, at);
    }
    if (event === 'open') {
      const key = `${link.id} ${coarse(clientAddress(req))}`;
      if (at - (this.openLogged.get(key) ?? 0) < VIEW_LOG_MS) return;
      this.openLogged.set(key, at);
    }
    const line = { at: iso(at), event, linkId: link?.id ?? null, artifactId: link?.artifactId ?? null, addr: coarse(clientAddress(req)), ua: String(req.headers['user-agent'] ?? '').replace(/[\0-\x1f\x7f]/g, ' ').slice(0, 120) };
    try {
      mkdirSync(dirname(this.auditFile), { recursive: true });
      try {
        if (statSync(this.auditFile).size > AUDIT_MAX_BYTES) {
          for (let n = AUDIT_GENERATIONS - 1; n >= 1; n--) {
            try {
              renameSync(n === 1 ? this.auditFile : `${this.auditFile}.${n - 1}`, `${this.auditFile}.${n}`);
            } catch {}
          }
        }
      } catch {}
      appendFileSync(this.auditFile, `${JSON.stringify(line)}\n`);
    } catch {
      console.error('pingu: share audit write failed');
    }
  }

  sweep() {
    try {
      this.store.pruneShareSessions(iso(this.now()));
      const now = this.now();
      for (const entry of this.active.values()) {
        if (!this.sessionLive(entry.idHash, entry.linkId)) {
          entry.stop();
          continue;
        }
        const written = entry.res?.socket?.bytesWritten;
        if (entry.res && !entry.streaming && written !== undefined) {
          if (written !== entry.written) Object.assign(entry, { written, progressAt: now });
          else if (now - (entry.progressAt ?? now) > UPSTREAM_IDLE_MS) entry.stop();
        }
      }
      this.pruneFails();
      const at = this.now();
      for (const [key, last] of this.viewedAt) if (at - last > VIEW_LOG_MS) this.viewedAt.delete(key);
      for (const [key, bucket] of this.buckets) if (at - bucket.at > 60_000) this.buckets.delete(key);
      for (const [key, last] of this.usedAt) if (at - last > USED_WRITE_MS) this.usedAt.delete(key);
      for (const [key, last] of this.openLogged) if (at - last > VIEW_LOG_MS) this.openLogged.delete(key);
      for (const [key, times] of this.opens) if (!times.some((t) => at - t < OPENS_WINDOW_MS)) this.opens.delete(key);
    } catch {
      console.error('pingu: share sweep failed');
    }
  }

  close() {
    clearInterval(this.sweeper);
    for (const entry of this.active.values()) entry.stop();
  }
}

const headersFor = (extra = {}) => ({ ...HARDENING, ...extra });
const scopeOf = (link, board) => {
  try {
    return link.scope ? JSON.parse(link.scope) : board.allow;
  } catch {
    return [];
  }
};

function bare(res, status = 404, extra = {}) {
  if (res.headersSent) return res.destroy();
  const body = status === 404 ? BARE : `${status === 405 ? 'Method not allowed' : status === 429 ? 'Too many requests' : status === 413 ? 'Request too large' : status === 503 ? 'Busy' : 'Bad gateway'}\n`;
  res.writeHead(status, headersFor({ 'content-type': 'text/plain; charset=utf-8', 'content-length': Buffer.byteLength(body), 'content-security-policy': "default-src 'none'; frame-ancestors 'none'", ...extra }));
  res.end(res.req?.method === 'HEAD' ? undefined : body);
}

const updatedText = (iso8601, tz) => {
  try {
    return new Intl.DateTimeFormat('en-GB', { day: 'numeric', month: 'long', year: 'numeric', timeZone: tz || 'UTC' }).format(new Date(iso8601));
  } catch {
    return iso8601.slice(0, 10);
  }
};

/** The share listener: /robots.txt, /s/<token>, and the content a session's link covers. Nothing else, ever. */
export function createShareServer({ config, store, shares, artifacts }) {
  const begin = (entry) => {
    const key = Symbol('share');
    shares.active.set(key, entry);
    return () => shares.active.delete(key);
  };

  const pages = new Map();
  const serveDocument = (req, res, session, segments) => {
    if (segments.length > 3 || (segments.length === 3 && segments[2] !== '') || segments[1] !== session.link.id) return bare(res);
    const { artifact, content } = artifacts.get(session.row.id);
    const key = `${artifact.id}\0${artifact.sha}\0${artifact.title}\0${artifact.updatedAt}`;
    let body = pages.get(key);
    if (body === undefined) {
      body = documentPage({ title: artifact.title, markdown: content, updated: updatedText(artifact.updatedAt, config.tz), plain: Buffer.byteLength(content) > MAX_RENDER_BYTES });
      for (const old of [...pages.keys()].filter((k) => k.startsWith(`${artifact.id}\0`))) pages.delete(old);
      if (pages.size >= 32) pages.delete(pages.keys().next().value);
      pages.set(key, body);
    }
    shares.audit('view', { link: session.link, req, idHash: session.idHash });
    res.writeHead(200, headersFor({ 'content-type': 'text/html; charset=utf-8', 'content-length': Buffer.byteLength(body), 'content-security-policy': PAGE_CSP }));
    res.end(req.method === 'HEAD' ? undefined : body);
  };

  const serveStatic = (req, res, session, segments) => {
    const rest = segments.slice(2);
    const board = session.row.board;
    const folder = board.upstream.endsWith('/');
    if (!allowed(board.allow, rest) || !allowed(scopeOf(session.link, board), rest)) return bare(res);
    const linkId = session.link.id;
    if ((shares.inflight.get(linkId) ?? 0) >= INFLIGHT_PER_LINK || shares.inflightTotal >= INFLIGHT_GLOBAL) return bare(res, 503);
    const found = staticFile(config.dataDir, { path: folder ? board.upstream.slice(0, -1) : board.upstream, folder }, rest, [config.stateDir, dirname(config.dbFile ?? '')]);
    if (!found) return bare(res);
    const html = found.type.startsWith('text/html');
    if (html) shares.audit('view', { link: session.link, req, idHash: session.idHash });
    res.writeHead(200, headersFor({ 'content-type': found.type, 'content-length': found.size, ...(html ? { 'content-security-policy': BOARD_CSP } : {}) }));
    if (req.method === 'HEAD' || !found.size) return res.end();
    shares.inflight.set(linkId, (shares.inflight.get(linkId) ?? 0) + 1);
    shares.inflightTotal++;
    let released = false;
    const release = () => {
      if (released) return;
      released = true;
      const n = (shares.inflight.get(linkId) ?? 1) - 1;
      if (n > 0) shares.inflight.set(linkId, n);
      else shares.inflight.delete(linkId);
      shares.inflightTotal = Math.max(0, shares.inflightTotal - 1);
    };
    const stop = begin({ linkId, artifactId: session.row.id, idHash: session.idHash, res, progressAt: shares.now(), stop: () => res.destroy() });
    pipeline(createReadStream(found.file), res, () => {
      release();
      stop();
    });
  };

  const serveProxy = (req, res, session, segments, rawPath, rawQuery) => {
    const board = session.row.board;
    let up;
    try {
      up = parseUpstreamUrl(board.upstream, { ports: boardPorts(config), forbiddenPorts: ownPorts(config) });
    } catch {
      return bare(res, 502);
    }
    if (!covers(up.prefix, rawPath) || !allowed(board.allow, segments) || !allowed(scopeOf(session.link, board), segments)) return bare(res);
    const linkId = session.link.id;
    if ((shares.inflight.get(linkId) ?? 0) >= INFLIGHT_PER_LINK || shares.inflightTotal >= INFLIGHT_GLOBAL) return bare(res, 503);
    const headers = { host: `${up.host.includes(':') ? `[${up.host}]` : up.host}:${up.port}`, 'x-pingu-share': '1' };
    for (const name of FORWARD_REQUEST) {
      const value = req.headers[name];
      if (typeof value === 'string' && value.length <= 1024) headers[name] = value;
    }
    shares.inflight.set(linkId, (shares.inflight.get(linkId) ?? 0) + 1);
    shares.inflightTotal++;
    let streaming = false;
    let released = false;
    const release = () => {
      if (released) return;
      released = true;
      shares.inflight.set(linkId, Math.max(0, (shares.inflight.get(linkId) ?? 1) - 1));
      if (!shares.inflight.get(linkId)) shares.inflight.delete(linkId);
      shares.inflightTotal = Math.max(0, shares.inflightTotal - 1);
      if (streaming) {
        const n = (shares.streams.get(linkId) ?? 1) - 1;
        if (n > 0) shares.streams.set(linkId, n);
        else shares.streams.delete(linkId);
      }
    };
    let total;
    let upstream;
    const onResponse = (upRes) => {
      clearTimeout(headersTimer);
      const status = upRes.statusCode ?? 502;
      const type = String(upRes.headers['content-type'] ?? '');
      const finish = () => {
        upRes.resume();
        release();
        stop();
      };
      if (!(status >= 200 && status < 400)) {
        finish();
        return bare(res, status === 404 ? 404 : status >= 400 && status < 500 && [405, 410, 416, 429].includes(status) ? status : 502);
      }
      const out = {};
      for (const name of KEEP_RESPONSE) if (upRes.headers[name] !== undefined) out[name] = upRes.headers[name];
      if (upRes.headers.location !== undefined) {
        let target;
        try {
          target = new URL(String(upRes.headers.location), `${up.origin}${rawPath}`);
        } catch {}
        if (!target || target.origin !== up.origin || !covers(up.prefix, target.pathname) || !canonicalSegments(target.pathname)) {
          finish();
          return bare(res, 502);
        }
        out.location = `${target.pathname}${target.search}`;
      }
      if (/^text\/event-stream/i.test(type)) {
        if ((shares.streams.get(linkId) ?? 0) >= STREAMS_PER_LINK) {
          finish();
          return bare(res, 503);
        }
        streaming = true;
        shares.streams.set(linkId, (shares.streams.get(linkId) ?? 0) + 1);
        clearTimeout(total);
        upstream.setTimeout(0);
        req.socket.setTimeout(0);
        entry.streaming = true;
      }
      const html = /^text\/html/i.test(type);
      if (html) shares.audit('view', { link: session.link, req, idHash: session.idHash });
      res.writeHead(status, headersFor({ ...out, ...(html ? { 'content-security-policy': BOARD_CSP } : {}) }));
      pipeline(upRes, res, () => {
        release();
        stop();
      });
    };
    try {
      upstream = httpRequest({ host: up.host, port: up.port, family: up.host.includes(':') ? 6 : 4, method: req.method, path: `${rawPath}${rawQuery}`, headers, agent: false, setHost: false }, (upRes) => {
        try {
          onResponse(upRes);
        } catch {
          upRes.destroy();
          release();
          stop();
          if (!res.headersSent) bare(res, 502);
          else res.destroy();
        }
      });
    } catch {
      release();
      return bare(res, 502);
    }
    const entry = {
      linkId,
      artifactId: session.row.id,
      idHash: session.idHash,
      res,
      progressAt: shares.now(),
      stop: () => {
        upstream.destroy();
        res.destroy();
        release();
      },
    };
    const stop = begin(entry);
    upstream.setTimeout(UPSTREAM_IDLE_MS, () => upstream.destroy(new Error('upstream idle')));
    const headersTimer = setTimeout(() => upstream.destroy(new Error('upstream headers timeout')), UPSTREAM_HEADERS_MS);
    total = setTimeout(() => {
      upstream.destroy();
      res.destroy();
    }, UPSTREAM_TOTAL_MS);
    headersTimer.unref();
    total.unref();
    const done = () => {
      clearTimeout(headersTimer);
      clearTimeout(total);
      release();
      stop();
    };
    upstream.on('error', () => {
      done();
      if (!res.headersSent) bare(res, 502);
      else res.destroy();
    });
    res.on('close', () => {
      upstream.destroy();
      done();
    });
    upstream.end();
  };

  const handle = (req, res) => {
    const raw = req.url ?? '';
    const q = raw.indexOf('?');
    const rawPath = q < 0 ? raw : raw.slice(0, q);
    const rawQuery = q < 0 ? '' : raw.slice(q);
    const segments = raw.startsWith('/') && rawQuery.length <= MAX_QUERY ? canonicalSegments(rawPath) : null;
    if (!segments) {
      shares.sessionFor('', String(raw).slice(0, 64));
      return bare(res);
    }
    const declaresBody = (req.headers['content-length'] !== undefined && req.headers['content-length'] !== '0') || req.headers['transfer-encoding'] !== undefined;
    const readOnly = req.method === 'GET' || req.method === 'HEAD';
    if (rawPath === '/robots.txt' && readOnly) {
      const body = 'User-agent: *\nDisallow: /\n';
      res.writeHead(200, headersFor({ 'content-type': 'text/plain; charset=utf-8', 'content-length': Buffer.byteLength(body), 'content-security-policy': "default-src 'none'" }));
      return res.end(req.method === 'HEAD' ? undefined : body);
    }
    if (segments[0] === 's' && segments.length === 2 && readOnly && !declaresBody) {
      const address = clientAddress(req);
      const opened = shares.redeem(segments[1], address);
      if (!opened) {
        if (shares.blocked(address)) return bare(res, 429, { 'retry-after': '60' });
        shares.failed(address);
        shares.audit('refused', { link: null, req });
        return bare(res);
      }
      if (opened.limited) return bare(res, 429, { 'retry-after': '60' });
      shares.audit('open', { link: opened.link, req });
      res.writeHead(303, headersFor({ location: opened.path, 'set-cookie': `${COOKIE}=${opened.sid}; Path=${opened.cookiePath}; Max-Age=${opened.maxAge}; HttpOnly; Secure; SameSite=Lax`, 'content-length': 0, 'content-security-policy': "default-src 'none'" }));
      return res.end();
    }
    const session = shares.sessionFor(req.headers.cookie, rawPath);
    if (!session || req.headers['service-worker'] !== undefined) return bare(res);
    if (!readOnly) return bare(res, 405, { allow: 'GET, HEAD' });
    if (declaresBody) return bare(res, 413, { connection: 'close' });
    if (!shares.take(session.link.id)) return bare(res, 429, { 'retry-after': '5' });
    shares.touch(session.link.id);
    if (session.row.kind !== 'board') return serveDocument(req, res, session, segments);
    if (session.prefix.startsWith('/b/')) return serveStatic(req, res, session, segments);
    return serveProxy(req, res, session, segments, rawPath, rawQuery);
  };

  const server = createServer({ maxHeaderSize: 16 * 1024, headersTimeout: 10_000, requestTimeout: 15_000, keepAliveTimeout: 5_000 }, (req, res) => {
    try {
      handle(req, res);
    } catch {
      console.error('pingu: share request failed');
      if (!res.headersSent) bare(res, 502);
      else res.destroy();
    }
  });
  server.maxConnections = 512;
  server.setTimeout(SOCKET_IDLE_MS, (socket) => socket.destroy());
  server.maxRequestsPerSocket = 1000;
  server.on('clientError', (_error, socket) => {
    if (socket.writable) socket.end('HTTP/1.1 400 Bad Request\r\nConnection: close\r\nContent-Length: 0\r\n\r\n');
    else socket.destroy();
  });
  return server;
}
