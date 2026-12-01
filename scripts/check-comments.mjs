#!/usr/bin/env node
// Fails when a commit or branch adds a code comment that pstack's /no-comments rules do not allow.
// Usage: check-comments.mjs [--staged | --base <ref>] [--verbose] [--help]
// Old comments on lines you did not touch are never flagged. Run with --help for the full rules.

import { execFileSync } from 'node:child_process';
import { readFileSync, realpathSync } from 'node:fs';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';

const SCOPE_DIRS = ['server', 'scripts', 'bin', 'checks.d', 'apps/pingu'];
const EXCLUDED_PATH = /(^|\/)(node_modules|__pycache__)\/|\.min\.js$|\.xcodeproj\/|\.xcassets\/|(^|\/)(package-lock\.json|pnpm-lock\.yaml|yarn\.lock|Package\.resolved|[^/]*\.lock)$/;
const EXTENSION_LANGUAGES = {
  mjs: 'js', js: 'js', cjs: 'js', ts: 'js', tsx: 'js', jsx: 'js',
  swift: 'swift',
  sh: 'sh', bash: 'sh',
  py: 'py',
};
const SHEBANG_LANGUAGES = [
  [/^(node|deno|bun)$/, 'js'],
  [/^(bash|sh|zsh|dash|ksh)$/, 'sh'],
  [/^python[\d.]*$/, 'py'],
];
const LANGUAGE_ALIASES = { clike: 'js', hash: 'sh', bash: 'sh', python: 'py' };
const REGEX_PRECEDING_PUNCTUATION = new Set('(,=:[!&|?{};+-*%<>~^'.split(''));
const REGEX_PRECEDING_KEYWORDS = new Set([
  'return', 'typeof', 'case', 'do', 'else', 'in', 'of', 'void', 'yield', 'await', 'delete', 'throw', 'new',
]);
const LICENCE_PATTERN = /SPDX-License-Identifier|copyright|licen[cs]e/i;
const RULE_TEXT = 'New comments must explain something code can\'t: delete narration, rename/extract instead. '
  + 'Allowed: licence headers, `external:` comments for behaviour forced by a dependency, platform, vendor or protocol, '
  + 'issue/RFC/doc URLs, public API doc comments, script usage headers, prettier-ignore.';

const HELP_TEXT = `check-comments.mjs: fail when a commit or branch adds a code comment that pstack's /no-comments rules do not allow.

Usage
  scripts/check-comments.mjs              branch mode: everything changed since the merge-base with main
                                          (committed and uncommitted, plus new untracked files)
  scripts/check-comments.mjs --base REF   branch mode against another base
  scripts/check-comments.mjs --staged     staged mode, used by the pre-commit hook: index against HEAD
  --verbose                               print one line on success
  --help                                  this text

Exit codes: 0 pass, 1 new comments found, 2 usage or git error.

Ratchet
  Only comments that touch an ADDED line are checked. Old comments on lines you did not change are left alone,
  and a pure file move adds no lines, so it passes.

Scope
  Paths: server/, scripts/, bin/, apps/pingu/. Excluded: node_modules/, __pycache__/, *.min.js, lockfiles,
  *.xcodeproj/ and *.xcassets/.
  Files: .mjs .js .cjs .ts .tsx .jsx .swift .sh .bash .py, and extensionless files with a shebang
  (node, bash/sh or python). Markdown, JSON, plist, yaml and the rest are ignored.

Allowed comments (they pass even when added)
  - the shebang on line 1
  - a comment whose first line starts with "external:" (see the escape hatch below)
  - a comment containing an http:// or https:// URL (issue, RFC or vendor doc)
  - a licence header: the first comment in a file, mentioning SPDX-License-Identifier, copyright or licence
  - prettier-ignore
  - Python encoding modelines (coding: or coding=) on lines 1 and 2
  - public API doc comments: a JS/TS /** */ block directly before an export; a Swift /// block or /** */
    directly before a public or open declaration
  - a script usage header: the comment block starting on line 2 (or 3 if line 2 is blank) of a file whose
    line 1 is a shebang
Everything else fails: narration, TODO/FIXME, banners, MARK:, commented-out code, and suppressions such as
eslint-disable, @ts-ignore, @ts-expect-error, swiftlint:disable, noqa, type: ignore and shellcheck disable=.
Suppressions pass only with "external:" or a URL in the same comment.

Escape hatch
  Start the comment with lowercase "external:" when the behaviour is forced by something outside our code
  (a dependency, platform, vendor or protocol):
    // external: launchd drops PATH, so spell out node's path
    # external: curl 8.4 exits 0 on a 429 unless --fail-with-body is set

Install the hook
  git config core.hooksPath .githooks
`;

class UsageError extends Error {}

export function languageFor(path, firstLine = '') {
  const base = path.split('/').pop();
  const dot = base.lastIndexOf('.');
  if (dot > 0) return EXTENSION_LANGUAGES[base.slice(dot + 1)] ?? null;
  if (!firstLine.startsWith('#!')) return null;
  const words = firstLine.slice(2).trim().split(/\s+/);
  let interpreter = words[0].split('/').pop();
  if (interpreter === 'env') {
    const command = words.slice(1).find((word) => !word.startsWith('-') && !word.includes('='));
    interpreter = (command ?? '').split('/').pop();
  }
  return SHEBANG_LANGUAGES.find(([pattern]) => pattern.test(interpreter))?.[1] ?? null;
}

export function inScope(path) {
  return SCOPE_DIRS.some((dir) => path.startsWith(`${dir}/`)) && !EXCLUDED_PATH.test(path);
}

export function parseDiff(diffText) {
  const files = new Map();
  let current = null;
  let oldRemaining = 0;
  let newRemaining = 0;
  for (const line of diffText.split('\n')) {
    if (oldRemaining > 0 || newRemaining > 0) {
      if (line.startsWith('-')) {
        oldRemaining--;
        current?.removed.push(line.slice(1));
      } else if (line.startsWith('+')) {
        current?.added.add(current.nextLine++);
        newRemaining--;
      }
      continue;
    }
    if (line.startsWith('+++ ')) {
      const path = parseDiffPath(line.slice(4));
      current = null;
      if (path) {
        if (!files.has(path)) files.set(path, { added: new Set(), removed: [], nextLine: 0 });
        current = files.get(path);
      }
      continue;
    }
    const hunk = /^@@ -\d+(?:,(\d+))? \+(\d+)(?:,(\d+))? @@/.exec(line);
    if (hunk && current) {
      oldRemaining = hunk[1] === undefined ? 1 : Number(hunk[1]);
      newRemaining = hunk[3] === undefined ? 1 : Number(hunk[3]);
      current.nextLine = Number(hunk[2]);
    }
  }
  for (const file of files.values()) delete file.nextLine;
  return files;
}

export function parseAddedLines(diffText) {
  return new Map([...parseDiff(diffText)].map(([path, file]) => [path, file.added]));
}

function parseDiffPath(raw) {
  let path = raw.replace(/\t.*$/, '');
  if (path === '/dev/null') return null;
  if (path.startsWith('"')) {
    try {
      path = JSON.parse(path);
    } catch {
      path = path.slice(1, -1);
    }
  }
  return path.replace(/^b\//, '');
}

export function findComments(source, lang) {
  const language = LANGUAGE_ALIASES[lang] ?? lang;
  const lineStarts = [0];
  for (let index = source.indexOf('\n'); index !== -1; index = source.indexOf('\n', index + 1)) {
    lineStarts.push(index + 1);
  }
  const lineOf = (index) => {
    let low = 0;
    let high = lineStarts.length - 1;
    while (low < high) {
      const middle = (low + high + 1) >> 1;
      if (lineStarts[middle] <= index) low = middle;
      else high = middle - 1;
    }
    return low + 1;
  };
  const raw = [];
  const record = (kind, start, end) => {
    const startLine = lineOf(start);
    raw.push({
      kind,
      startLine,
      endLine: lineOf(Math.max(start, end - 1)),
      trailing: source.slice(lineStarts[startLine - 1], start).trim() !== '',
      text: source.slice(start, end),
    });
  };
  const firstCodeIndex = source.startsWith('#!')
    ? (source.indexOf('\n') === -1 ? source.length : source.indexOf('\n'))
    : 0;
  if (language === 'js' || language === 'swift') scanCLike(source, firstCodeIndex, language === 'swift', record);
  else if (language === 'sh') scanShell(source, firstCodeIndex, record);
  else if (language === 'py') scanPython(source, firstCodeIndex, record);
  else throw new UsageError(`Unknown comment language: ${lang}`);
  const comments = groupLineComments(raw).map(describeComment);
  if (comments.length > 0) comments[0].isFirst = true;
  return comments;
}

function groupLineComments(raw) {
  const grouped = [];
  for (const comment of raw) {
    const previous = grouped[grouped.length - 1];
    const continuesBlock = previous
      && previous.kind === 'line' && comment.kind === 'line'
      && !previous.trailing && !comment.trailing
      && comment.startLine === previous.endLine + 1;
    if (continuesBlock) {
      previous.endLine = comment.endLine;
      previous.text += `\n${comment.text}`;
    } else {
      grouped.push({ ...comment });
    }
  }
  return grouped;
}

function describeComment(comment) {
  const cleanedLines = comment.text.split('\n').map((line) => (comment.kind === 'block'
    ? line.replace(/^\s*\/\*+/, '').replace(/\*+\/\s*$/, '').replace(/^\s*\*+/, '').trim()
    : line.replace(/^\s*(\/\/+|#+)/, '').trim()));
  const rawFirstLine = comment.text.split('\n')[0].trim();
  return {
    ...comment,
    isFirst: false,
    firstText: cleanedLines.find((line) => line !== '') ?? '',
    summary: rawFirstLine.slice(0, 80),
  };
}

function scanCLike(source, startIndex, swift, record) {
  const length = source.length;
  const identifier = /[\p{L}_$][\p{L}\p{N}_$]*/uy;
  const number = /\d[\w.]*/y;
  const START = { type: 'start', text: '' };
  const VALUE = { type: 'value', text: '' };
  let i = startIndex;

  const lineEnd = (from) => {
    const end = source.indexOf('\n', from);
    return end === -1 ? length : end;
  };

  const scanBlockComment = () => {
    const start = i;
    if (swift) {
      let depth = 0;
      while (i < length) {
        if (source.startsWith('/*', i)) { depth++; i += 2; }
        else if (source.startsWith('*/', i)) { depth--; i += 2; if (depth === 0) break; }
        else i++;
      }
    } else {
      const close = source.indexOf('*/', i + 2);
      i = close === -1 ? length : close + 2;
    }
    record('block', start, i);
  };

  const scanQuoted = (quote) => {
    i++;
    while (i < length) {
      const char = source[i];
      if (char === '\\') { i += 2; continue; }
      if (char === quote) { i++; return; }
      if (char === '\n') return;
      i++;
    }
  };

  const scanTemplate = () => {
    while (i < length) {
      const char = source[i];
      if (char === '\\') { i += 2; continue; }
      if (char === '`') { i++; return; }
      if (char === '$' && source[i + 1] === '{') { i += 2; scanCode('}'); continue; }
      i++;
    }
  };

  const scanSwiftString = (hashes) => {
    const multiline = source.startsWith('"""', i);
    i += multiline ? 3 : 1;
    const hashRun = '#'.repeat(hashes);
    const terminator = (multiline ? '"""' : '"') + hashRun;
    const escape = `\\${hashRun}`;
    while (i < length) {
      if (source.startsWith(terminator, i)) { i += terminator.length; return; }
      if (source.startsWith(escape, i)) {
        i += escape.length;
        if (source[i] === '(') { i++; scanCode(')'); } else i++;
        continue;
      }
      if (!multiline && source[i] === '\n') return;
      i++;
    }
  };

  const regexEnd = (start) => {
    let inClass = false;
    for (let j = start + 1; j < length; j++) {
      const char = source[j];
      if (char === '\n') return -1;
      if (char === '\\') { j++; continue; }
      if (inClass) { if (char === ']') inClass = false; continue; }
      if (char === '[') { inClass = true; continue; }
      if (char === '/') {
        let end = j + 1;
        while (/[a-z]/i.test(source[end] ?? '')) end++;
        return end;
      }
    }
    return -1;
  };

  const regexAllowedAfter = (previous) => {
    if (previous.type === 'start') return true;
    if (previous.type === 'punct') return REGEX_PRECEDING_PUNCTUATION.has(previous.text);
    if (previous.type === 'word') return REGEX_PRECEDING_KEYWORDS.has(previous.text);
    return false;
  };

  function scanCode(closer) {
    const opener = closer === '}' ? '{' : '(';
    let depth = 0;
    let previous = START;
    while (i < length) {
      const char = source[i];
      if (char === ' ' || char === '\t' || char === '\n' || char === '\r') { i++; continue; }
      if (char === '/' && source[i + 1] === '/') {
        const end = lineEnd(i);
        record('line', i, end);
        i = end;
        continue;
      }
      if (char === '/' && source[i + 1] === '*') { scanBlockComment(); continue; }
      if (char === '"' && swift) { scanSwiftString(0); previous = VALUE; continue; }
      if (char === '"' || (char === "'" && !swift)) { scanQuoted(char); previous = VALUE; continue; }
      if (char === '`' && !swift) { i++; scanTemplate(); previous = VALUE; continue; }
      if (char === '#' && swift) {
        let end = i;
        while (source[end] === '#') end++;
        if (source[end] === '"') {
          const hashes = end - i;
          i = end;
          scanSwiftString(hashes);
          previous = VALUE;
          continue;
        }
      }
      if (char === '/' && !swift && regexAllowedAfter(previous) && !(previous.text === '<' && source[i - 1] === '<')) {
        const end = regexEnd(i);
        if (end !== -1) { i = end; previous = VALUE; continue; }
      }
      if (closer) {
        if (char === opener) depth++;
        else if (char === closer) {
          if (depth === 0) { i++; return; }
          depth--;
        }
      }
      identifier.lastIndex = i;
      const word = identifier.exec(source);
      if (word) { i += word[0].length; previous = { type: 'word', text: word[0] }; continue; }
      number.lastIndex = i;
      const digits = number.exec(source);
      if (digits) { i += digits[0].length; previous = VALUE; continue; }
      previous = { type: 'punct', text: char };
      i++;
    }
  }

  scanCode(null);
}

function scanShell(source, startIndex, record) {
  const length = source.length;
  const pendingHeredocs = [];
  let i = startIndex;

  const lineEnd = (from) => {
    const end = source.indexOf('\n', from);
    return end === -1 ? length : end;
  };

  const startsComment = (index) => index === 0 || ' \t\r\n;|&('.includes(source[index - 1]);

  const skipSingleQuoted = () => {
    const close = source.indexOf("'", i + 1);
    i = close === -1 ? length : close + 1;
  };

  const skipAnsiCQuoted = () => {
    i += 2;
    while (i < length) {
      if (source[i] === '\\') { i += 2; continue; }
      if (source[i] === "'") { i++; return; }
      i++;
    }
  };

  const skipBackticks = () => {
    i++;
    while (i < length) {
      if (source[i] === '\\') { i += 2; continue; }
      if (source[i] === '`') { i++; return; }
      i++;
    }
  };

  const scanDoubleQuoted = () => {
    i++;
    while (i < length) {
      const char = source[i];
      if (char === '\\') { i += 2; continue; }
      if (char === '"') { i++; return; }
      if (char === '$' && source[i + 1] === '(') { i += 2; scanCode(')'); continue; }
      if (char === '$' && source[i + 1] === '{') { i += 2; scanCode('}'); continue; }
      if (char === '`') { skipBackticks(); continue; }
      i++;
    }
  };

  const readHeredocBodies = () => {
    for (const heredoc of pendingHeredocs) {
      let lineStart = i;
      while (lineStart < length) {
        const end = lineEnd(lineStart);
        let line = source.slice(lineStart, end).replace(/\r$/, '');
        if (heredoc.stripTabs) line = line.replace(/^\t+/, '');
        if (line === heredoc.word) { i = Math.min(end + 1, length); break; }
        lineStart = end + 1;
      }
    }
    pendingHeredocs.length = 0;
  };

  const startHeredoc = () => {
    let j = i + 2;
    const stripTabs = source[j] === '-';
    if (stripTabs) j++;
    while (source[j] === ' ' || source[j] === '\t') j++;
    let word;
    const quote = source[j];
    if (quote === "'" || quote === '"') {
      const close = source.indexOf(quote, j + 1);
      if (close === -1) return false;
      word = source.slice(j + 1, close);
      j = close + 1;
    } else {
      const match = /^\\?[A-Za-z_][^\s;|&<>()'"]*/.exec(source.slice(j, j + 256));
      if (!match) return false;
      word = match[0].replace(/\\/g, '');
      j += match[0].length;
    }
    pendingHeredocs.push({ word, stripTabs });
    i = j;
    return true;
  };

  function scanCode(closer) {
    const opener = closer === '}' ? '{' : '(';
    let depth = 0;
    while (i < length) {
      const char = source[i];
      if (char === '\n') {
        i++;
        if (pendingHeredocs.length > 0) readHeredocBodies();
        continue;
      }
      if (char === '\\') { i += 2; continue; }
      if (char === "'") { skipSingleQuoted(); continue; }
      if (char === '"') { scanDoubleQuoted(); continue; }
      if (char === '`') { skipBackticks(); continue; }
      if (char === '$') {
        const next = source[i + 1];
        if (next === "'") { skipAnsiCQuoted(); continue; }
        if (next === '(') { i += 2; scanCode(')'); continue; }
        if (next === '{') { i += 2; scanCode('}'); continue; }
        i += next !== undefined && '#?!$@*-0123456789'.includes(next) ? 2 : 1;
        continue;
      }
      if (char === '#' && closer !== '}' && startsComment(i)) {
        const end = lineEnd(i);
        record('line', i, end);
        i = end;
        continue;
      }
      if (char === '<' && source[i + 1] === '<') {
        if (source[i + 2] === '<') { i += 3; continue; }
        if (startHeredoc()) continue;
        i += 2;
        continue;
      }
      if (closer) {
        if (char === opener) depth++;
        else if (char === closer) {
          if (depth === 0) { i++; return; }
          depth--;
        }
      }
      i++;
    }
  }

  scanCode(null);
}

function scanPython(source, startIndex, record) {
  const length = source.length;
  let i = startIndex;
  while (i < length) {
    const char = source[i];
    if (char === '#') {
      const newline = source.indexOf('\n', i);
      const end = newline === -1 ? length : newline;
      record('line', i, end);
      i = end;
      continue;
    }
    if (char === '"' || char === "'") {
      const triple = char.repeat(3);
      if (source.startsWith(triple, i)) {
        i += 3;
        while (i < length && !source.startsWith(triple, i)) i += source[i] === '\\' ? 2 : 1;
        i += 3;
      } else {
        i++;
        while (i < length) {
          if (source[i] === '\\') { i += 2; continue; }
          if (source[i] === char) { i++; break; }
          if (source[i] === '\n') break;
          i++;
        }
      }
      continue;
    }
    i++;
  }
}

function nextNonBlankLine(lines, afterLine) {
  for (let index = afterLine; index < lines.length; index++) {
    if (lines[index].trim() !== '') return lines[index].trim();
  }
  return '';
}

function isPublicApiDoc(comment, ctx) {
  const declaration = nextNonBlankLine(ctx.lines, comment.endLine);
  if (ctx.lang === 'js') {
    return comment.kind === 'block' && comment.text.startsWith('/**') && /^export\b/.test(declaration);
  }
  if (ctx.lang === 'swift') {
    const isDoc = comment.text.startsWith('///') || comment.text.startsWith('/**');
    if (!isDoc) return false;
    const attributeFree = nextNonBlankLineSkippingAttributes(ctx.lines, comment.endLine);
    return /^(public|open)\s/.test(attributeFree);
  }
  return false;
}

function nextNonBlankLineSkippingAttributes(lines, afterLine) {
  for (let index = afterLine; index < lines.length; index++) {
    let line = lines[index].trim();
    while (/^@\w+(\([^)]*\))?\s*/.test(line)) line = line.replace(/^@\w+(\([^)]*\))?\s*/, '');
    if (line !== '') return line;
  }
  return '';
}

function isScriptUsageHeader(comment, ctx) {
  if (!ctx.lines[0]?.startsWith('#!') || comment.trailing) return false;
  return comment.startLine === 2 || (comment.startLine === 3 && ctx.lines[1].trim() === '');
}

export function isAllowed(comment, ctx) {
  const language = LANGUAGE_ALIASES[ctx.lang] ?? ctx.lang;
  const context = { lang: language, lines: ctx.lines };
  if (comment.startLine === 1 && comment.text.startsWith('#!')) return true;
  if (comment.firstText.startsWith('external:')) return true;
  if (/https?:\/\/\S/.test(comment.text)) return true;
  const lastHeaderLine = ctx.lines[0]?.startsWith('#!') ? 4 : 3;
  if (comment.isFirst && comment.startLine <= lastHeaderLine && LICENCE_PATTERN.test(comment.text)) return true;
  if (comment.firstText.startsWith('prettier-ignore')) return true;
  if (language === 'py' && comment.startLine <= 2 && /coding[:=]|-\*-/.test(comment.text)) return true;
  if (isPublicApiDoc(comment, context)) return true;
  return isScriptUsageHeader(comment, context);
}

function isMovedOrReindented(comment, ctx, addedLines, removedLines) {
  const removed = removedLines.map((line) => line.trim());
  const removedSet = new Set(removed);
  const firstLineText = comment.text.split('\n')[0].trim();
  for (let line = comment.startLine; line <= comment.endLine; line++) {
    if (!addedLines.has(line)) continue;
    const text = (ctx.lines[line - 1] ?? '').trim();
    if (text === '' || removedSet.has(text)) continue;
    const trailingMatch = comment.trailing && line === comment.startLine
      && removed.some((old) => old.endsWith(firstLineText));
    if (!trailingMatch) return false;
  }
  return true;
}

export function checkSource(source, lang, addedLines, removedLines = []) {
  const language = LANGUAGE_ALIASES[lang] ?? lang;
  const ctx = { lang: language, lines: source.split(/\r?\n/) };
  return findComments(source, language).filter((comment) => {
    let touched = false;
    for (let line = comment.startLine; line <= comment.endLine && !touched; line++) touched = addedLines.has(line);
    return touched && !isAllowed(comment, ctx) && !isMovedOrReindented(comment, ctx, addedLines, removedLines);
  });
}

function git(cwd, args, input) {
  try {
    return execFileSync('git', ['-c', 'core.quotepath=off', ...args], {
      cwd,
      encoding: 'utf8',
      input,
      maxBuffer: 256 * 1024 * 1024,
      stdio: ['pipe', 'pipe', 'pipe'],
    });
  } catch (error) {
    const detail = String(error.stderr ?? error.message).trim();
    throw new UsageError(`git ${args.join(' ')} failed: ${detail}`);
  }
}

function gitSucceeds(cwd, args) {
  try {
    execFileSync('git', args, { cwd, stdio: 'ignore' });
    return true;
  } catch {
    return false;
  }
}

const DIFF_FLAGS = ['-U0', '--no-color', '--no-ext-diff', '-M', '--diff-filter=AMR', '--src-prefix=a/', '--dst-prefix=b/'];

function stagedChanges(top) {
  const base = gitSucceeds(top, ['rev-parse', '--verify', '-q', 'HEAD'])
    ? 'HEAD'
    : git(top, ['hash-object', '-t', 'tree', '--stdin'], '').trim();
  const diff = git(top, ['diff', '--cached', ...DIFF_FLAGS, base]);
  return {
    files: parseDiff(diff),
    readFile: (path) => git(top, ['show', `:${path}`]),
  };
}

function branchChanges(top, baseRef) {
  let base = baseRef;
  if (!base) {
    const candidates = ['main', 'origin/main'].filter((ref) => gitSucceeds(top, ['rev-parse', '--verify', '-q', ref]));
    if (candidates.length === 0) throw new UsageError('No main branch to compare with. Pass --base <ref>.');
    base = git(top, ['merge-base', 'HEAD', candidates[0]]).trim();
  }
  const diff = git(top, ['diff', ...DIFF_FLAGS, base]);
  const files = parseDiff(diff);
  const untracked = git(top, ['ls-files', '--others', '--exclude-standard', '-z', '--', ...SCOPE_DIRS])
    .split('\0')
    .filter((path) => path && !path.endsWith('/'));
  for (const path of untracked) files.set(path, { added: null, removed: [] });
  return {
    files,
    readFile: (path) => readFileSync(join(top, path), 'utf8'),
  };
}

function parseArguments(argv) {
  const options = { staged: false, base: null, verbose: false, help: false };
  for (let index = 0; index < argv.length; index++) {
    const argument = argv[index];
    if (argument === '--staged') options.staged = true;
    else if (argument === '--verbose') options.verbose = true;
    else if (argument === '--help' || argument === '-h') options.help = true;
    else if (argument === '--base') {
      options.base = argv[++index];
      if (!options.base) throw new UsageError('--base needs a ref.');
    } else if (argument.startsWith('--base=')) options.base = argument.slice('--base='.length);
    else throw new UsageError(`Unknown argument: ${argument}`);
  }
  if (options.staged && options.base) throw new UsageError('--staged and --base cannot be combined.');
  return options;
}

function allLines(source) {
  return new Set(source.split('\n').map((_, index) => index + 1));
}

export function run(argv) {
  const options = parseArguments(argv);
  if (options.help) return { code: 0, stdout: HELP_TEXT, stderr: '' };
  const top = git(process.cwd(), ['rev-parse', '--show-toplevel']).trim();
  const changes = options.staged ? stagedChanges(top) : branchChanges(top, options.base);
  const offenders = [];
  let checkedFiles = 0;
  const removedEverywhere = [...changes.files.values()].flatMap((file) => file.removed);
  for (const [path, { added: addedLines, removed }] of changes.files) {
    if (!inScope(path)) continue;
    let source;
    try {
      source = changes.readFile(path);
    } catch (error) {
      if (error.code === 'ENOENT' || error.code === 'EISDIR') continue;
      throw error;
    }
    const lang = languageFor(path, source.slice(0, source.indexOf('\n') === -1 ? undefined : source.indexOf('\n')));
    if (!lang) continue;
    checkedFiles++;
    for (const comment of checkSource(source, lang, addedLines ?? allLines(source), removedEverywhere)) {
      offenders.push({ path, line: comment.startLine, summary: comment.summary });
    }
  }
  if (offenders.length === 0) {
    const stdout = options.verbose ? `check-comments: ok (${checkedFiles} changed files checked)\n` : '';
    return { code: 0, stdout, stderr: '' };
  }
  offenders.sort((a, b) => (a.path < b.path ? -1 : a.path > b.path ? 1 : a.line - b.line));
  const lines = offenders.map(({ path, line, summary }) => `${path}:${line}: ${summary}`);
  const noun = offenders.length === 1 ? 'new comment' : 'new comments';
  lines.push('', `${offenders.length} ${noun} not allowed. ${RULE_TEXT}`, 'Run scripts/check-comments.mjs --help for details.');
  return { code: 1, stdout: '', stderr: `${lines.join('\n')}\n` };
}

function isExecutedDirectly() {
  if (!process.argv[1]) return false;
  try {
    return import.meta.url === pathToFileURL(realpathSync(process.argv[1])).href;
  } catch {
    return false;
  }
}

if (isExecutedDirectly()) {
  try {
    const result = run(process.argv.slice(2));
    process.stdout.write(result.stdout);
    process.stderr.write(result.stderr);
    process.exitCode = result.code;
  } catch (error) {
    const message = String(error?.message ?? error).split('\n')[0];
    process.stderr.write(`check-comments: ${message}\n`);
    if (process.argv.includes('--verbose') && error?.stack) process.stderr.write(`${error.stack}\n`);
    process.exitCode = 2;
  }
}
