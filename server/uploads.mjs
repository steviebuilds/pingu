import { createHash, randomBytes } from 'node:crypto';
import { createReadStream, mkdirSync, readFileSync, readdirSync, renameSync, rmSync, statSync, statfsSync, writeFileSync } from 'node:fs';
import { open } from 'node:fs/promises';
import { join } from 'node:path';

export const CHUNK_BYTES = 8 * 1024 * 1024;
export const DEFAULT_MAX_UPLOAD_BYTES = 4 * 1024 ** 3;
export const DEFAULT_MIN_FREE_BYTES = 5 * 1024 ** 3;
export const UPLOAD_TTL_MS = 24 * 60 * 60 * 1000;
export const UPLOAD_IDLE_MS = 30 * 1000;

const ID = /^[0-9a-f]{24}$/;
const SHA256 = /^[0-9a-f]{64}$/;

export class UploadError extends Error {
  constructor(status, message, body, { close = false } = {}) {
    super(message);
    Object.assign(this, { status, body: body ?? { error: message }, close });
  }
}

const publicRecord = (r) => ({ id: r.id, name: r.name, mime: r.mime, size: r.size, received: r.received });

export async function sha256File(path) {
  const hash = createHash('sha256');
  for await (const chunk of createReadStream(path)) hash.update(chunk);
  return hash.digest('hex');
}

export class Uploads {
  constructor({ dir, maxBytes = DEFAULT_MAX_UPLOAD_BYTES, minFreeBytes = DEFAULT_MIN_FREE_BYTES, freeBytes, idleMs = UPLOAD_IDLE_MS } = {}) {
    this.dir = dir;
    this.maxBytes = maxBytes;
    this.minFreeBytes = minFreeBytes;
    this.idleMs = idleMs;
    this.freeBytes = freeBytes ?? (() => {
      const fs = statfsSync(this.dir);
      return Number(fs.bavail) * Number(fs.bsize);
    });
    this.claims = new Set();
  }

  claim(id) {
    if (this.claims.has(id)) return false;
    this.claims.add(id);
    return true;
  }

  release(id) {
    this.claims.delete(id);
  }

  claimed(id) {
    return this.claims.has(id);
  }

  owed() {
    let names;
    try {
      names = readdirSync(this.dir);
    } catch {
      return 0;
    }
    let owed = 0;
    for (const name of names) {
      if (!name.endsWith('.json')) continue;
      const record = this.read(name.slice(0, -5));
      if (record) owed += Math.max(0, record.size - record.received);
    }
    return owed;
  }

  sidecar(id) {
    return join(this.dir, `${id}.json`);
  }

  partPath(id) {
    return join(this.dir, `${id}.part`);
  }

  read(id) {
    if (!ID.test(String(id))) return null;
    try {
      const record = JSON.parse(readFileSync(this.sidecar(id), 'utf8'));
      return record && record.id === id ? record : null;
    } catch {
      return null;
    }
  }

  write(record) {
    const file = this.sidecar(record.id);
    writeFileSync(`${file}.tmp`, JSON.stringify(record));
    renameSync(`${file}.tmp`, file);
  }

  require(id) {
    const record = this.read(id);
    if (!record) throw new UploadError(404, 'upload not found');
    return record;
  }

  create({ name, mime, size, sha256 }) {
    if (typeof size !== 'number' || !Number.isSafeInteger(size) || size <= 0) throw new UploadError(400, 'size must be a positive whole number of bytes');
    if (name !== undefined && (typeof name !== 'string' || !name.trim())) throw new UploadError(400, 'name must be a non-empty string');
    if (mime !== undefined && (typeof mime !== 'string' || !mime.trim())) throw new UploadError(400, 'mime must be a non-empty string');
    if (sha256 !== undefined && (typeof sha256 !== 'string' || !SHA256.test(sha256))) throw new UploadError(400, 'sha256 must be 64 lowercase hex characters');
    if (size > this.maxBytes) throw new UploadError(413, `upload too large (limit ${this.maxBytes} bytes)`);
    mkdirSync(this.dir, { recursive: true });
    let free;
    try {
      free = this.freeBytes();
    } catch {}
    if (free !== undefined && free - this.owed() - size < this.minFreeBytes) throw new UploadError(507, 'not enough free disk space for this upload');
    const record = { id: randomBytes(12).toString('hex'), name: name?.trim() || 'upload', mime: mime?.trim() || 'application/octet-stream', size, ...(sha256 ? { sha256 } : {}), received: 0, createdAt: Date.now() };
    writeFileSync(this.partPath(record.id), '');
    this.write(record);
    return { ...publicRecord(record), chunkBytes: CHUNK_BYTES };
  }

  status(id) {
    return publicRecord(this.require(id));
  }

  remove(id) {
    if (!ID.test(String(id))) throw new UploadError(404, 'upload not found');
    if (this.claims.has(id)) throw new UploadError(409, 'upload is in use');
    if (!this.read(id)) throw new UploadError(404, 'upload not found');
    this.discard(id);
  }

  discard(id) {
    rmSync(this.partPath(id), { force: true });
    rmSync(this.sidecar(id), { force: true });
  }

  async append(id, req) {
    const record = this.require(id);
    const state = () => ({ id: record.id, size: record.size, received: record.received });
    if (this.claims.has(id)) throw new UploadError(409, 'another chunk is being written', state());
    const header = req.headers['upload-offset'];
    if (typeof header !== 'string' || !/^\d+$/.test(header)) throw new UploadError(400, 'Upload-Offset must be a whole number of bytes');
    if (Number(header) !== record.received) throw new UploadError(409, 'wrong offset', { ...state(), error: 'wrong offset' });
    const declared = req.headers['content-length'] === undefined ? undefined : Number(req.headers['content-length']);
    if (declared !== undefined && declared > CHUNK_BYTES) throw new UploadError(413, `chunk too large (limit ${CHUNK_BYTES} bytes)`, undefined, { close: true });
    if (declared !== undefined && record.received + declared > record.size) throw new UploadError(400, 'chunk passes the declared size');
    const interrupted = () => new UploadError(400, 'upload interrupted', undefined, { close: true });
    const dropped = () => req.destroyed || req.readableAborted;
    if (dropped()) throw interrupted();
    if (!this.claim(id)) throw new UploadError(409, 'another chunk is being written', state());
    let lost = false;
    const onLost = () => {
      if (!req.complete) lost = true;
    };
    req.on('close', onLost);
    req.on('error', onLost);
    let file;
    try {
      try {
        file = await open(this.partPath(id), 'r+');
      } catch {
        this.discard(id);
        throw new UploadError(404, 'upload not found');
      }
      if (lost || dropped()) throw interrupted();
      let total;
      try {
        total = await this.stream(req, file, record);
      } catch (error) {
        await file.truncate(record.received).catch(() => {});
        throw error instanceof UploadError ? error : interrupted();
      }
      if (!total) throw new UploadError(400, 'empty chunk');
      await file.truncate(record.received + total);
      record.received += total;
      record.updatedAt = Date.now();
      this.write(record);
      return { id: record.id, size: record.size, received: record.received };
    } finally {
      req.off('close', onLost);
      req.off('error', onLost);
      await file?.close().catch(() => {});
      this.release(id);
    }
  }

  stream(req, file, record) {
    return new Promise((resolve, reject) => {
      let total = 0;
      let done = false;
      let writing = false;
      let ended = false;
      let idle;
      const finish = (error) => {
        if (done) return;
        done = true;
        clearTimeout(idle);
        req.removeAllListeners('data');
        if (error) req.pause();
        return error ? reject(error) : resolve(total);
      };
      const arm = () => {
        clearTimeout(idle);
        idle = setTimeout(() => {
          if (done) return;
          if (writing) return arm();
          finish(new UploadError(408, 'upload stalled', undefined, { close: true }));
          req.destroy();
        }, this.idleMs);
      };
      if (req.destroyed || req.readableAborted) return reject(new UploadError(400, 'upload interrupted', undefined, { close: true }));
      req.on('data', (chunk) => {
        if (done) return;
        arm();
        if (total + chunk.length > CHUNK_BYTES) return finish(new UploadError(413, `chunk too large (limit ${CHUNK_BYTES} bytes)`, undefined, { close: true }));
        if (record.received + total + chunk.length > record.size) return finish(new UploadError(400, 'chunk passes the declared size', undefined, { close: true }));
        req.pause();
        writing = true;
        file.write(chunk, 0, chunk.length, record.received + total).then(() => {
          total += chunk.length;
          writing = false;
          if (ended) return finish();
          if (!done) {
            arm();
            req.resume();
          }
        }, finish);
      });
      req.on('end', () => {
        ended = true;
        if (!writing) finish();
      });
      req.on('error', () => finish(new UploadError(400, 'upload interrupted', undefined, { close: true })));
      req.on('close', () => {
        if (!req.complete) finish(new UploadError(400, 'upload interrupted', undefined, { close: true }));
      });
      arm();
    });
  }

  complete(id) {
    const record = this.require(id);
    let onDisk = -1;
    try {
      onDisk = statSync(this.partPath(id)).size;
    } catch {}
    if (record.received !== record.size || onDisk !== record.size) {
      throw new UploadError(409, 'upload incomplete', { error: 'upload incomplete', uploadId: id, received: Math.min(record.received, Math.max(onDisk, 0)), size: record.size });
    }
    return record;
  }

  sweep({ now = Date.now(), ttlMs = UPLOAD_TTL_MS } = {}) {
    let names;
    try {
      names = readdirSync(this.dir);
    } catch {
      return 0;
    }
    let removed = 0;
    for (const name of names) {
      const id = name.split('.')[0];
      if (this.claims.has(id)) continue;
      try {
        const age = now - statSync(join(this.dir, name)).mtimeMs;
        if (age < ttlMs) continue;
        rmSync(join(this.dir, name), { force: true });
        if (name.endsWith('.json')) removed++;
      } catch {}
    }
    return removed;
  }
}
