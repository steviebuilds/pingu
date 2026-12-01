import assert from 'node:assert/strict';
import { execFileSync, spawnSync } from 'node:child_process';
import { mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { describe, test } from 'node:test';
import { fileURLToPath } from 'node:url';

const LEVEL = join(dirname(fileURLToPath(import.meta.url)), '..', '..', 'scripts', 'asr', 'level.sh');
const hasFfmpeg = spawnSync('ffmpeg', ['-version']).status === 0;

const tone = (dir, name, volumeDb) => {
  const file = join(dir, name);
  execFileSync('ffmpeg', ['-nostdin', '-v', 'error', '-f', 'lavfi', '-i', `sine=f=300:d=3:r=44100,volume=${volumeDb}dB`, '-ac', '1', '-c:a', 'aac', '-b:a', '64k', file]);
  return file;
};
const level = (file, out = file.replace(/\.m4a$/, '-lvl.m4a')) => {
  const r = spawnSync(LEVEL, [file, out], { encoding: 'utf8' });
  return { status: r.status, stderr: r.stderr, out: r.status === 0 ? JSON.parse(r.stdout.trim()) : undefined };
};
const lufs = (file) => {
  const r = spawnSync('ffmpeg', ['-nostdin', '-hide_banner', '-i', file, '-af', 'ebur128=framelog=quiet', '-f', 'null', '-'], { encoding: 'utf8' });
  return Number(r.stderr.match(/Integrated loudness:\s+I:\s+(-?[\d.]+) LUFS/)?.[1]);
};

describe('scripts/asr/level.sh', { skip: !hasFfmpeg }, () => {
  const withDir = (fn) => {
    const dir = mkdtempSync(join(tmpdir(), 'pingu-level-'));
    try {
      fn(dir);
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  };

  test('a quiet note is levelled into the output file, the input is never touched, and a repeat reuses the output', () =>
    withDir((dir) => {
      const file = tone(dir, 'quiet.m4a', -32);
      const out = join(dir, 'quiet-lvl.m4a');
      const original = readFileSync(file);
      const before = lufs(file);
      assert.ok(before < -45, `generated tone is quiet: ${before}`);

      const first = level(file);
      assert.equal(first.status, 0, first.stderr);
      assert.ok(Math.abs(first.out.lufs - before) < 0.2, JSON.stringify(first.out));
      assert.ok(first.out.gainDb > 20 && first.out.gainDb <= 30, JSON.stringify(first.out));
      assert.ok(lufs(out) > -30 && lufs(out) < -20, `after: ${lufs(out)}`);
      assert.deepEqual(readFileSync(file), original);
      assert.deepEqual(readdirSync(dir).sort(), ['quiet-lvl.m4a', 'quiet.m4a'], 'no temp files left behind');

      const levelled = readFileSync(out);
      const second = level(file);
      assert.equal(second.status, 0, second.stderr);
      assert.deepEqual(second.out, first.out);
      assert.deepEqual(readFileSync(out), levelled);
      assert.deepEqual(readFileSync(file), original);
    }));

  test('a loud enough note gets no output file', () =>
    withDir((dir) => {
      const file = tone(dir, 'loud.m4a', -6);
      const bytes = readFileSync(file);
      const run = level(file);
      assert.equal(run.status, 0, run.stderr);
      assert.equal(run.out.gainDb, 0);
      assert.ok(run.out.lufs > -30);
      assert.deepEqual(readFileSync(file), bytes);
      assert.deepEqual(readdirSync(dir), ['loud.m4a']);
    }));

  test('digital silence gets no output file and gainDb 0', () =>
    withDir((dir) => {
      const file = join(dir, 'silent.m4a');
      execFileSync('ffmpeg', ['-nostdin', '-v', 'error', '-f', 'lavfi', '-i', 'anullsrc=r=44100:cl=mono', '-t', '2', '-c:a', 'aac', file]);
      const bytes = readFileSync(file);
      const run = level(file);
      assert.equal(run.status, 0, run.stderr);
      assert.equal(run.out.gainDb, 0);
      assert.deepEqual(readFileSync(file), bytes);
      assert.deepEqual(readdirSync(dir), ['silent.m4a']);
    }));

  test('a file that is not audio, or missing, is an error on stderr', () =>
    withDir((dir) => {
      const junk = join(dir, 'junk.m4a');
      writeFileSync(junk, 'not audio at all');
      const bad = level(junk);
      assert.notEqual(bad.status, 0);
      assert.match(bad.stderr, /^level: /);
      assert.deepEqual(readdirSync(dir), ['junk.m4a']);
      assert.notEqual(level(join(dir, 'missing.m4a')).status, 0);
      assert.notEqual(level(junk, junk).status, 0);
      assert.notEqual(level(junk, join(dir, 'out.wav')).status, 0);
    }));
});
