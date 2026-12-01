import assert from 'node:assert/strict';
import { existsSync, rmSync, utimesSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { test } from 'node:test';
import { buildMatch, chunkText, globToRegExp, indexPath, queryTerms, refreshIndex, scanFiles, search } from '../search.mjs';
import { tempDir, writeTree } from './helpers.mjs';

function dataDir() {
  const dir = tempDir('pingu-search');
  writeTree(dir, {
    'memory/MEMORY.md': '# Memory\n\nNorthwind Bakery pays invoices on the last Friday of the month.\n',
    'roles/chief-of-staff.md': '# Chief of staff\n\nYou answer Alex and keep the gates list current.\n',
    'notes/acme.txt': 'Acme Robotics asked for a quote on the warehouse arm.\n',
    'state/pingu/hidden.md': 'quokka in state\n',
    '.git/info/note.md': 'quokka in git\n',
    'node_modules/pkg/README.md': 'quokka in node_modules\n',
    '.claude/worktrees/a/x.md': 'quokka in a worktree\n',
    'reports/2026/raw/dump.md': 'quokka in raw\n',
    'reports/2026/summary.md': 'The quarterly summary mentions a quokka once.\n',
    'image.png': 'quokka but not text',
  });
  return dir;
}

test('chunkText keeps line numbers and splits long files', () => {
  const text = Array.from({ length: 120 }, (_, i) => `line ${i + 1} word${i}`).join('\n');
  const chunks = chunkText(text);
  assert.ok(chunks.length > 1);
  assert.equal(chunks[0].startLine, 1);
  assert.ok(chunks.every((chunk) => chunk.body.length > 0));
  assert.ok(chunks[1].startLine > 1);
});

test('queryTerms handles phrases, prefixes and punctuation', () => {
  assert.deepEqual(queryTerms('northwind "last friday" invoi*'), [
    { words: ['northwind'], prefix: false },
    { words: ['last', 'friday'], prefix: false },
    { words: ['invoi'], prefix: true },
  ]);
  assert.equal(queryTerms('   ').length, 0);
  assert.equal(queryTerms('a-b').length, 1);
  assert.equal(buildMatch(queryTerms('a "b c" d*'), 'AND'), '"a" AND "b c" AND "d"*');
});

test('globToRegExp supports * and **', () => {
  assert.ok(globToRegExp('roles/*').test('roles/a.md'));
  assert.ok(!globToRegExp('roles/*').test('roles/a/b.md'));
  assert.ok(globToRegExp('memory/**').test('memory/x/y.md'));
});

test('scanFiles skips state, .git, node_modules, worktrees, raw dirs and non-text files', () => {
  const dir = dataDir();
  const found = [...scanFiles(dir).keys()].sort();
  assert.deepEqual(found, ['memory/MEMORY.md', 'notes/acme.txt', 'reports/2026/summary.md', 'roles/chief-of-staff.md']);
});

test('search finds a planted word with path, line and snippet', async () => {
  const dir = dataDir();
  const outcome = await search(dir, 'invoices friday');
  assert.equal(outcome.results.length, 1);
  assert.equal(outcome.results[0].path, 'memory/MEMORY.md');
  assert.equal(outcome.results[0].line, 3);
  assert.match(outcome.results[0].snippet, /Northwind/);
  assert.ok(existsSync(indexPath(dir)));
});

test('search ranks by relevance, falls back to any word, and matches stems', async () => {
  const dir = dataDir();
  const any = await search(dir, 'warehouse unicorn');
  assert.equal(any.results[0].path, 'notes/acme.txt');
  const stem = await search(dir, 'answering');
  assert.equal(stem.results[0].path, 'roles/chief-of-staff.md');
  const none = await search(dir, 'zzzzqqqq');
  assert.equal(none.results.length, 0);
});

test('search never returns excluded files', async () => {
  const dir = dataDir();
  const outcome = await search(dir, 'quokka', { limit: 20 });
  assert.deepEqual(outcome.results.map((r) => r.path), ['reports/2026/summary.md']);
});

test('--path-glob and --limit narrow the results', async () => {
  const dir = dataDir();
  const all = await search(dir, 'alex acme northwind', { limit: 20 });
  assert.ok(all.results.length >= 2);
  const only = await search(dir, 'acme', { pathGlob: 'notes/*' });
  assert.deepEqual(only.results.map((r) => r.path), ['notes/acme.txt']);
  const limited = await search(dir, 'alex northwind acme', { limit: 1 });
  assert.equal(limited.results.length, 1);
});

test('the index follows edits, additions and deletions incrementally', async () => {
  const dir = dataDir();
  await search(dir, 'northwind');
  writeFileSync(join(dir, 'memory/new.md'), 'The pangolin report is ready.\n');
  assert.equal((await search(dir, 'pangolin')).results[0].path, 'memory/new.md');
  const edited = join(dir, 'memory/MEMORY.md');
  writeFileSync(edited, '# Memory\n\nNow talking about capybaras.\n');
  utimesSync(edited, new Date(), new Date(Date.now() + 5000));
  assert.equal((await search(dir, 'capybaras')).results[0].path, 'memory/MEMORY.md');
  assert.equal((await search(dir, 'northwind')).results.length, 0);
  rmSync(join(dir, 'memory/new.md'));
  assert.equal((await search(dir, 'pangolin')).results.length, 0);
});

test('an unchanged tree does not reindex, and --rebuild does', async () => {
  const dir = dataDir();
  const first = await refreshIndex(dir);
  first.db.close();
  assert.ok(first.changed > 0);
  const second = await refreshIndex(dir);
  second.db.close();
  assert.equal(second.changed, 0);
  const third = await refreshIndex(dir, { rebuild: true });
  third.db.close();
  assert.ok(third.changed > 0);
});

test('a deleted index is rebuilt silently', async () => {
  const dir = dataDir();
  await search(dir, 'northwind');
  rmSync(indexPath(dir));
  assert.equal((await search(dir, 'northwind')).results.length, 1);
});
