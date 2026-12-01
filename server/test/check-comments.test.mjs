import { test } from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { copyFileSync, existsSync, mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import {
  checkSource, findComments, inScope, languageFor, parseAddedLines, parseDiff,
} from '../../scripts/check-comments.mjs';

const repoRoot = resolve(dirname(fileURLToPath(import.meta.url)), '../..');
const checkerPath = join(repoRoot, 'scripts/check-comments.mjs');
const hooksPath = join(repoRoot, '.githooks');

const cleanEnv = () => Object.fromEntries(Object.entries(process.env).filter(([key]) => !key.startsWith('GIT_')));

const everyLine = (source) => new Set(source.split('\n').map((_, index) => index + 1));
const offenders = (source, lang) => checkSource(source, lang, everyLine(source)).map((comment) => comment.firstText);
const commentLines = (source, lang) => findComments(source, lang).map((comment) => comment.startLine);

function makeRepo(t) {
  const dir = mkdtempSync(join(tmpdir(), 'check-comments-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const run = (args, env = cleanEnv()) => spawnSync('git', args, { cwd: dir, env, encoding: 'utf8' });
  run(['init', '-q', '-b', 'main']);
  run(['config', 'user.name', 'Test']);
  run(['config', 'user.email', 'test@example.com']);
  run(['config', 'commit.gpgsign', 'false']);
  const write = (path, content) => {
    mkdirSync(dirname(join(dir, path)), { recursive: true });
    writeFileSync(join(dir, path), content);
  };
  const commitAll = (message) => {
    run(['add', '-A']);
    const result = run(['commit', '-q', '--no-verify', '-m', message]);
    assert.equal(result.status, 0, result.stderr);
  };
  const check = (...args) => spawnSync(process.execPath, [checkerPath, ...args], {
    cwd: dir, env: cleanEnv(), encoding: 'utf8',
  });
  return { dir, run, write, commitAll, check };
}

test('added narration comments fail in every supported language', () => {
  const cases = [
    ['js', '// loop over the items\nfor (const x of xs) go(x);\n'],
    ['js', '/* loop over\n   the items */\nfor (const x of xs) go(x);\n'],
    ['sh', '#!/usr/bin/env bash\nset -e\n# loop over the files\nfor f in *; do echo "$f"; done\n'],
    ['swift', 'let x = 1\n// bump the counter\nx += 1\n'],
    ['py', 'x = 1\n# bump the counter\nx += 1\n'],
  ];
  for (const [lang, source] of cases) {
    assert.equal(offenders(source, lang).length, 1, `${lang}: ${source}`);
  }
});

test('suppressions, TODOs and banners fail unless they carry external: or a URL', () => {
  const failing = [
    '// eslint-disable-next-line no-console\nconsole.log(1);\n',
    '// TODO tidy this\nfoo();\n',
    '// @ts-ignore\nfoo();\n',
    '// MARK: - Helpers\nfoo()\n',
    '// ==========\nfoo();\n',
    '// const old = compute(1);\nfoo();\n',
  ];
  for (const source of failing) assert.equal(offenders(source, 'js').length, 1, source);
  assert.equal(offenders('# shellcheck disable=SC2086\necho $x\n', 'sh').length, 1);
  assert.equal(offenders('x = 1  # type: ignore\n', 'py').length, 1);
  assert.equal(offenders('import os  # noqa\n', 'py').length, 1);
  assert.equal(offenders('// swiftlint:disable force_cast\nfoo()\n', 'swift').length, 1);
  assert.deepEqual(offenders('// external: eslint cannot see the global\n// eslint-disable-next-line no-undef\nfoo();\n', 'js'), []);
  assert.deepEqual(offenders('# shellcheck disable=SC2086 https://www.shellcheck.net/wiki/SC2086\necho $x\n', 'sh'), []);
});

test('allowed comments pass even when added', () => {
  const allowed = [
    ['js', '// SPDX-License-Identifier: MIT\nexport const a = 1;\n'],
    ['js', '/* Copyright 2026 Alex */\nexport const a = 1;\n'],
    ['sh', '#!/bin/bash\necho hi\n'],
    ['js', '// see https://github.com/nodejs/node/issues/1234\nfoo();\n'],
    ['sh', 'echo hi\n# RFC 7231 section 6.5: https://www.rfc-editor.org/rfc/rfc7231\n'],
    ['js', 'foo(); // external: launchd drops PATH, so spell out the path\n'],
    ['py', 'x = 1\n# external: the vendor API returns 200 with an error body\n'],
    ['js', 'const a = 1;\n\n/**\n * Adds two numbers.\n */\nexport function add(a, b) { return a + b; }\n'],
    ['js', 'const a = 1;\n// prettier-ignore\nconst m = [1,0,0,\n 0,1,0];\n'],
    ['py', '# -*- coding: utf-8 -*-\nx = 1\n'],
    ['swift', 'import Foundation\n\n/// A thing.\n@MainActor\npublic final class Thing {}\n'],
    ['swift', 'import Foundation\n\n/** A thing. */\nopen class Thing {}\n'],
  ];
  for (const [lang, source] of allowed) assert.deepEqual(offenders(source, lang), [], `${lang}: ${source}`);
});

test('doc comments on non-public declarations and later licence mentions fail', () => {
  assert.equal(offenders('/** Adds. */\nfunction add() {}\n', 'js').length, 1);
  assert.equal(offenders('import Foundation\n\n/// Adds.\nfunc add() {}\n', 'swift').length, 1);
  assert.equal(offenders('foo(); // x\n// this is not a licence header\n', 'js').length, 2);
  assert.equal(offenders('// External: wrong case\nfoo();\n', 'js').length, 1);
});

test('script usage header is allowed only straight after the shebang', () => {
  const bash = '#!/usr/bin/env bash\n# Usage: tool [--flag]\n# Does the thing.\nset -e\n';
  const spaced = '#!/usr/bin/env bash\n\n# Usage: tool [--flag]\nset -e\n';
  const late = '#!/usr/bin/env bash\nset -e\n# Usage: tool [--flag]\n';
  const node = '#!/usr/bin/env node\n// Usage: tool [--flag]\nimport fs from "node:fs";\n';
  assert.deepEqual(offenders(bash, 'sh'), []);
  assert.deepEqual(offenders(spaced, 'sh'), []);
  assert.equal(offenders(late, 'sh').length, 1);
  assert.deepEqual(offenders(node, 'js'), []);
});

test('consecutive full-line comments form one block; a trailing comment stands alone', () => {
  const source = 'a=1\n# one\n# two\n# three\nb=2 # trailing\nc=3 # another\n';
  const comments = findComments(source, 'sh');
  assert.deepEqual(comments.map((c) => [c.startLine, c.endLine, c.trailing]), [
    [2, 4, false], [5, 5, true], [6, 6, true],
  ]);
});

test('JS strings, templates and regex literals do not hide or fake comments', () => {
  const source = [
    'const a = "http://x";',
    "const b = 'a // b';",
    'const c = `${"#"} // x`;',
    'const d = `outer ${`inner ${"/* y */"} // z`} // w`;',
    'const e = /\\/\\//;',
    'const f = x.split(/[/]/); // real one',
    'const g = a / b; // real two',
    'const h = "it\'s"; /* real three */',
  ].join('\n');
  assert.deepEqual(commentLines(source, 'js'), [6, 7, 8]);
});

test('bash strings, parameter expansions and heredocs are not comments', () => {
  const source = [
    'echo "# not a comment"',
    "echo '# nor this'",
    'echo ${#arr[@]} $# ${var#pat} ${var##pat}',
    'echo "$(echo "# inner")"',
    'cat <<EOF',
    '# heading',
    'EOF',
    "cat <<-'END'",
    '\t# tabbed',
    '\tEND',
    'grep x <<< "# here string"',
    '# real one',
  ].join('\n');
  assert.deepEqual(commentLines(source, 'sh'), [12]);
});

test('Python strings and docstrings are not comments', () => {
  const source = [
    '"""Module docstring',
    '# not a comment',
    '"""',
    'a = "# x"',
    "b = '''# x'''",
    "c = rb'# x'",
    'd = 1  # real one',
  ].join('\n');
  assert.deepEqual(commentLines(source, 'py'), [7]);
});

test('Swift strings, raw strings and interpolation are not comments', () => {
  const source = [
    'let a = "// x"',
    'let b = """',
    '// x',
    '"""',
    'let c = #"// x"#',
    'let d = "a\\(f("//"))b"',
    'let e = ##"a "# // b"##',
    'let f = 1 // real one',
  ].join('\n');
  assert.deepEqual(commentLines(source, 'swift'), [8]);
});

test('parseAddedLines reads added line numbers per file from a zero-context diff', () => {
  const diff = [
    'diff --git a/server/a.mjs b/server/a.mjs',
    '--- a/server/a.mjs',
    '+++ b/server/a.mjs',
    '@@ -3,0 +4,2 @@ context',
    '+x',
    '+y',
    '@@ -10 +12 @@',
    '-old',
    '+new',
    '@@ -20 +21,0 @@',
    '-gone',
    'diff --git a/old.sh b/bin/new.sh',
    'similarity index 100%',
    'rename from old.sh',
    'rename to bin/new.sh',
    'diff --git a/bin/s.sh b/bin/s.sh',
    '--- /dev/null',
    '+++ b/bin/s.sh\t',
    '@@ -0,0 +1,3 @@',
    '+a',
    '+b',
    '+c',
  ].join('\n');
  const added = parseAddedLines(diff);
  assert.deepEqual([...added.get('server/a.mjs')], [4, 5, 12]);
  assert.deepEqual([...added.get('bin/s.sh')], [1, 2, 3]);
  assert.equal(added.has('bin/new.sh'), false);
});

test('scope and language detection', () => {
  assert.equal(inScope('server/index.mjs'), true);
  assert.equal(inScope('apps/pingu/Shared/A.swift'), true);
  assert.equal(inScope('memory/x.md'), false);
  assert.equal(inScope('server/node_modules/x/index.js'), false);
  assert.equal(inScope('server/public/app.min.js'), false);
  assert.equal(inScope('apps/pingu/App.xcodeproj/project.pbxproj'), false);
  assert.equal(languageFor('server/a.mjs'), 'js');
  assert.equal(languageFor('server/README.md'), null);
  assert.equal(languageFor('bin/pingu-send', '#!/usr/bin/env bash'), 'sh');
  assert.equal(languageFor('bin/tool', '#!/usr/bin/env -S node --no-warnings'), 'js');
  assert.equal(languageFor('bin/tool', '#!/usr/bin/python3'), 'py');
  assert.equal(languageFor('bin/data', 'plain text'), null);
});

test('staged mode ratchets: old comments pass, a newly added narration comment fails', (t) => {
  const repo = makeRepo(t);
  repo.write('server/x.mjs', '// old narration from before the check existed\nexport const a = 1;\n');
  repo.commitAll('base');
  repo.write('server/x.mjs', '// old narration from before the check existed\nexport const a = 1;\nexport const b = 2;\n');
  repo.run(['add', '-A']);
  assert.equal(repo.check('--staged').status, 0);
  repo.write('server/x.mjs', '// old narration from before the check existed\nexport const a = 1;\nexport const b = 2;\n// set b\nexport const c = 3;\n');
  repo.run(['add', '-A']);
  const result = repo.check('--staged');
  assert.equal(result.status, 1);
  assert.match(result.stderr, /^server\/x\.mjs:4: \/\/ set b$/m);
  assert.match(result.stderr, /1 new comment not allowed\./);
  assert.match(result.stderr, /--help/);
});

test('staged mode works in a repository with no commits and ignores out-of-scope files', (t) => {
  const repo = makeRepo(t);
  repo.write('notes/readme.md', '<!-- narration -->\n');
  repo.write('server/y.mjs', 'export const a = 1;\n');
  repo.run(['add', '-A']);
  assert.equal(repo.check('--staged').status, 0);
  repo.write('server/y.mjs', 'export const a = 1; // the answer\n');
  repo.run(['add', '-A']);
  assert.equal(repo.check('--staged').status, 1);
});

test('a pure rename adds no lines, so it passes', (t) => {
  const repo = makeRepo(t);
  const body = Array.from({ length: 12 }, (_, i) => `export const v${i} = ${i}; // narration ${i}`).join('\n');
  repo.write('server/old.mjs', `${body}\n`);
  repo.commitAll('base');
  repo.run(['mv', 'server/old.mjs', 'bin/new.mjs']);
  assert.equal(repo.check('--staged').status, 0);
});

test('branch mode checks committed, uncommitted and untracked additions against main', (t) => {
  const repo = makeRepo(t);
  repo.write('scripts/a.sh', '#!/usr/bin/env bash\n# old narration\necho 1\n');
  repo.commitAll('base');
  assert.equal(repo.check().status, 0);
  repo.run(['checkout', '-q', '-b', 'feature']);
  repo.write('scripts/a.sh', '#!/usr/bin/env bash\n# old narration\necho 1\necho 2\n');
  repo.commitAll('code only');
  assert.equal(repo.check().status, 0);
  repo.write('scripts/b.sh', '#!/usr/bin/env bash\necho 3\n# say three\n');
  const result = repo.check();
  assert.equal(result.status, 1);
  assert.match(result.stderr, /^scripts\/b\.sh:3: # say three$/m);
  assert.equal(repo.check('--base', 'main').status, 1);
  assert.equal(repo.check('--bogus').status, 2);
});

test('--help documents the escape hatch and how to install the hook', () => {
  const result = spawnSync(process.execPath, [checkerPath, '--help'], { encoding: 'utf8' });
  assert.equal(result.status, 0);
  assert.match(result.stdout, /external:/);
  assert.match(result.stdout, /git config core\.hooksPath \.githooks/);
});

function hookRepo(t) {
  const repo = makeRepo(t);
  repo.run(['config', 'core.hooksPath', hooksPath]);
  mkdirSync(join(repo.dir, 'scripts'));
  copyFileSync(checkerPath, join(repo.dir, 'scripts/check-comments.mjs'));
  repo.write('memory/x.md', 'first\n');
  repo.write('server/x.mjs', 'export const a = 1;\n');
  const base = repo.run(['add', 'memory', 'server']);
  assert.equal(base.status, 0, base.stderr);
  const initial = repo.run(['commit', '-q', '--no-verify', '-m', 'base']);
  assert.equal(initial.status, 0, initial.stderr);
  return repo;
}

function pathWithoutNode() {
  const git = spawnSync('sh', ['-c', 'command -v git'], { encoding: 'utf8' }).stdout.trim();
  const path = `${dirname(git)}:/usr/bin:/bin`;
  const node = spawnSync('sh', ['-c', 'command -v node'], { encoding: 'utf8', env: { PATH: path } });
  return node.status === 0 ? null : path;
}

test('hook lets non-code commits through without node, even with a bad comment staged elsewhere', (t) => {
  const path = pathWithoutNode();
  if (!path) return t.skip('node lives in a directory that cannot be left off PATH');
  const repo = hookRepo(t);
  const env = { ...cleanEnv(), PATH: path };
  repo.write('memory/x.md', 'second\n');
  repo.run(['add', 'memory/x.md'], env);
  const memoryOnly = repo.run(['commit', '-q', '-m', 'notes'], env);
  assert.equal(memoryOnly.status, 0, memoryOnly.stderr);
  repo.write('server/x.mjs', 'export const a = 1; // narration\n');
  repo.run(['add', 'server/x.mjs'], env);
  repo.write('memory/x.md', 'third\n');
  const scoped = repo.run(['commit', '-q', '-m', 'notes again', '--', 'memory'], env);
  assert.equal(scoped.status, 0, scoped.stderr);
  const code = repo.run(['commit', '-q', '-m', 'code'], env);
  assert.equal(code.status, 0, 'fails open with a warning when node is missing');
  assert.match(code.stderr, /node is not on PATH/);
});

test('hook blocks an added narration comment in server/ and accepts the commit once it is removed', (t) => {
  if (!existsSync(checkerPath)) return t.skip('checker missing');
  const repo = hookRepo(t);
  repo.write('server/x.mjs', 'export const a = 1;\n// set b\nexport const b = 2;\n');
  repo.run(['add', 'server/x.mjs']);
  const blocked = repo.run(['commit', '-q', '-m', 'add b']);
  assert.notEqual(blocked.status, 0);
  assert.match(`${blocked.stdout}${blocked.stderr}`, /server\/x\.mjs:2: \/\/ set b/);
  repo.write('server/x.mjs', 'export const a = 1;\nexport const b = 2;\n');
  repo.run(['add', 'server/x.mjs']);
  const accepted = repo.run(['commit', '-q', '-m', 'add b']);
  assert.equal(accepted.status, 0, accepted.stderr);
});

test('parseDiff collects removed lines per file, following renames and ignoring look-alike headers', () => {
  const diff = [
    'diff --git a/old.sh b/bin/new.sh',
    'similarity index 90%',
    'rename from old.sh',
    'rename to bin/new.sh',
    '--- a/old.sh',
    '+++ b/bin/new.sh',
    '@@ -2,2 +2,2 @@',
    '--- a dashed removed line',
    '-plain removed',
    '+++ a plus-ish added line',
    '+plain added',
  ].join('\n');
  const file = parseDiff(diff).get('bin/new.sh');
  assert.deepEqual(file.removed, ['-- a dashed removed line', 'plain removed']);
  assert.deepEqual([...file.added], [2, 3]);
});

test('moved or re-indented code does not make its old comments new', () => {
  const wrapped = 'if (on) {\n  f();\n  // explain the tricky bit\n}\n';
  const allAdded = new Set([1, 2, 3, 4]);
  const removed = ['f();', '// explain the tricky bit'];
  assert.equal(checkSource(wrapped, 'js', allAdded).length, 1);
  assert.equal(checkSource(wrapped, 'js', allAdded, removed).length, 0);
  assert.equal(checkSource('const a = 3; // old\n', 'js', new Set([1]), ['const a = 2; // old']).length, 0);
  assert.equal(checkSource('const a = 3; // new\n', 'js', new Set([1]), ['const a = 2; // old']).length, 1);
  const block = '  // one\n  // two\n';
  assert.equal(checkSource(block, 'js', new Set([1, 2]), ['// one', '// two']).length, 0);
  assert.equal(checkSource(block, 'js', new Set([1, 2]), ['// one']).length, 1);
});

test('wrapping old commented code in a block passes in staged mode, a new comment still fails', (t) => {
  const repo = makeRepo(t);
  repo.write('server/x.mjs', 'f();\n// explain the tricky bit\nexport const a = 2; // old\n');
  repo.commitAll('base');
  repo.write('server/x.mjs', 'if (on) {\n  f();\n  // explain the tricky bit\n}\nexport const a = 3; // old\n');
  repo.run(['add', '-A']);
  assert.equal(repo.check('--staged').status, 0);
  repo.write('server/x.mjs', 'if (on) {\n  f();\n  // explain the tricky bit\n  // and one more thing\n}\nexport const a = 3; // old\n');
  repo.run(['add', '-A']);
  assert.equal(repo.check('--staged').status, 1);
});

test('moving a file into scope from outside it does not flag its old comments', (t) => {
  const repo = makeRepo(t);
  repo.write('reports/tool.sh', 'echo 1\n# old\necho 2\n');
  repo.commitAll('base');
  mkdirSync(join(repo.dir, 'scripts'));
  repo.run(['mv', 'reports/tool.sh', 'scripts/tool.sh']);
  assert.equal(repo.check('--staged').status, 0);
  repo.write('scripts/tool.sh', 'echo 1\n# old\necho 2\necho 3\n');
  repo.run(['add', '-A']);
  assert.equal(repo.check('--staged').status, 0);
  assert.equal(repo.check('--base', 'HEAD').status, 0);
});

test('licence headers must sit at the top of the file and doc rules need a real export', () => {
  const late = `${'const a = 1;\n'.repeat(9)}// Copyright 2026 Alex\n`;
  assert.equal(offenders(late, 'js').length, 1);
  assert.deepEqual(offenders('#!/usr/bin/env bash\n\n# Copyright 2026 Alex\necho 1\n', 'sh'), []);
  assert.equal(offenders('/** Adds. */\nexportable();\n', 'js').length, 1);
  assert.deepEqual(offenders('/** Adds. */\nexport default function add() {}\n', 'js'), []);
});

test('a ${ } expansion never starts a bash comment', () => {
  const source = 'x=${line%% #*}\ny=${line% #*} # real one\nz="${line%% #*}"\n';
  assert.deepEqual(commentLines(source, 'sh'), [2]);
});

test('branch mode skips untracked nested repositories instead of crashing', (t) => {
  const repo = makeRepo(t);
  repo.write('scripts/a.sh', 'echo 1\n');
  repo.commitAll('base');
  mkdirSync(join(repo.dir, 'scripts/nested'));
  spawnSync('git', ['init', '-q'], { cwd: join(repo.dir, 'scripts/nested'), env: cleanEnv() });
  writeFileSync(join(repo.dir, 'scripts/nested/x.sh'), 'echo 2\n');
  const result = repo.check();
  assert.equal(result.status, 0, result.stderr);
});

test('an unexpected checker failure exits 2 with one line and no stack trace', (t) => {
  const dir = mkdtempSync(join(tmpdir(), 'check-comments-nogit-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const result = spawnSync(process.execPath, [checkerPath], { cwd: dir, env: cleanEnv(), encoding: 'utf8' });
  assert.equal(result.status, 2);
  assert.equal(result.stderr.trim().split('\n').length, 1);
  assert.doesNotMatch(result.stderr, /\n\s+at /);
});

test('the hook passes a real failure through but skips the check when the checker itself errors', (t) => {
  const repo = hookRepo(t);
  repo.write('server/x.mjs', 'export const a = 1;\nexport const b = 2;\n');
  repo.run(['add', 'server/x.mjs']);
  writeFileSync(join(repo.dir, 'scripts/check-comments.mjs'), 'process.exit(1);\n');
  const failing = repo.run(['commit', '-q', '-m', 'one']);
  assert.notEqual(failing.status, 0);
  writeFileSync(join(repo.dir, 'scripts/check-comments.mjs'), 'process.exit(2);\n');
  const errored = repo.run(['commit', '-q', '-m', 'two']);
  assert.equal(errored.status, 0, errored.stderr);
  assert.match(errored.stderr, /pre-commit: comment check errored \(exit 2\), so it was skipped/);
});

test('a comment moved from another file is not new', (t) => {
  const repo = hookRepo(t);
  repo.write('server/old.mjs', 'export const o = 1;\n// external: the vendor needs this order\nexport const p = 2;\n');
  repo.write('server/x.mjs', 'export const a = 1;\n// the clamp keeps the value in range\nexport const q = 3;\n');
  repo.run(['add', 'server']);
  assert.equal(repo.run(['commit', '-q', '--no-verify', '-m', 'two files']).status, 0);
  repo.write('server/x.mjs', 'export const a = 1;\nexport const q = 3;\n');
  repo.write('server/new.mjs', '// the clamp keeps the value in range\nexport const r = 4;\n');
  repo.run(['add', 'server']);
  const moved = repo.run(['commit', '-q', '-m', 'move comment to a new file']);
  assert.equal(moved.status, 0, moved.stderr);
  repo.write('server/other.mjs', '// fresh narration\nexport const s = 5;\n');
  repo.run(['add', 'server']);
  assert.notEqual(repo.run(['commit', '-q', '-m', 'new comment']).status, 0);
});

test('hook skips with a loud warning when the checker itself has a syntax error', (t) => {
  const repo = hookRepo(t);
  repo.write('scripts/check-comments.mjs', 'export const broken = ;\n');
  repo.write('server/x.mjs', 'export const a = 1;\n// narration\n');
  repo.run(['add', 'server']);
  const result = repo.run(['commit', '-q', '-m', 'code']);
  assert.equal(result.status, 0, result.stderr);
  assert.match(result.stderr, /syntax error.*SKIPPED/);
});

test('hook skips while a conflicted merge is being finished, and still blocks a normal commit', (t) => {
  const repo = hookRepo(t);
  const quiet = (args) => assert.equal(repo.run(args).status, 0);
  repo.run(['checkout', '-q', '-b', 'side']);
  repo.write('server/x.mjs', 'export const a = 2;\n// incoming narration from the other branch\n');
  quiet(['commit', '-q', '--no-verify', '-am', 'side']);
  repo.run(['checkout', '-q', '-']);
  repo.write('server/x.mjs', 'export const a = 3;\n');
  quiet(['commit', '-q', '--no-verify', '-am', 'main']);
  assert.notEqual(repo.run(['merge', '--no-commit', 'side']).status, 0, 'merge conflicts');
  repo.write('server/x.mjs', 'export const a = 4;\n// incoming narration from the other branch\n');
  repo.run(['add', 'server/x.mjs']);
  const merged = repo.run(['commit', '-q', '-m', 'merge side']);
  assert.equal(merged.status, 0, merged.stderr);
  repo.write('server/x.mjs', 'export const a = 5;\n// fresh narration\n');
  repo.run(['add', 'server/x.mjs']);
  assert.notEqual(repo.run(['commit', '-q', '-m', 'normal']).status, 0);
});
