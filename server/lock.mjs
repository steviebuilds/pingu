import { closeSync, existsSync, mkdirSync, openSync, readFileSync, unlinkSync, writeSync } from 'node:fs';
import { dirname } from 'node:path';

export const lockFileFor = (dbFile) => `${dbFile}.server.lock`;

export class ServerLockError extends Error {
  constructor(pid, dbFile) {
    super(`another server (pid ${pid}) is using ${dbFile}; refusing to start`);
    this.name = 'ServerLockError';
    this.pid = pid;
  }
}

const isAlive = (pid) => {
  if (!Number.isInteger(pid) || pid <= 0) return false;
  try {
    process.kill(pid, 0);
  } catch (error) {
    if (error.code !== 'EPERM') return false;
  }
  try {
    // external: /proc tells a recycled pid (an unrelated program) from a server; without /proc a live pid counts.
    return /node|index\.mjs/.test(readFileSync(`/proc/${pid}/cmdline`, 'utf8'));
  } catch (error) {
    return error.code !== 'ENOENT' || !existsSync('/proc/self');
  }
};

const readHolder = (file) => {
  try {
    return Number.parseInt(readFileSync(file, 'utf8').trim(), 10);
  } catch {
    return null;
  }
};

export function acquireServerLock(dbFile, pid = process.pid) {
  const file = lockFileFor(dbFile);
  mkdirSync(dirname(file), { recursive: true });
  for (let attempt = 0; attempt < 3; attempt++) {
    try {
      const fd = openSync(file, 'wx', 0o600);
      try {
        writeSync(fd, `${pid}\n`);
      } finally {
        closeSync(fd);
      }
      return () => {
        if (readHolder(file) !== pid) return;
        try {
          unlinkSync(file);
        } catch {}
      };
    } catch (error) {
      if (error.code !== 'EEXIST') throw error;
    }
    const holder = readHolder(file);
    if (holder === pid) return () => {};
    if (holder !== null && Number.isFinite(holder) && isAlive(holder)) throw new ServerLockError(holder, dbFile);
    try {
      unlinkSync(file);
    } catch {}
  }
  throw new Error(`could not take the server lock ${file}`);
}
