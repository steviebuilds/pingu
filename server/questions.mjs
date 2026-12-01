import { readFileSync, statSync } from 'node:fs';
import { join } from 'node:path';
import { identity, resolveDataDir } from './config.mjs';

export const QID_RE = /^Q\??\d{1,5}$/;
const TITLE_MAX = 300;
const CONTEXT_MAX = 600;
const OPTION_MAX = 200;
const REASON_MAX = 200;
const BUSINESS_MAX = 60;
const MAX_OPTIONS = 6;

const DATE_ONLY = /^\d{4}-\d{2}-\d{2}$/;
const DATE_TIME_OFFSET = /^\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}(:\d{2}(\.\d+)?)?(Z|[+-]\d{2}:?\d{2})$/i;

// Cuts at whole characters (an emoji with its modifiers is one) within `max` UTF-16 units, so a clipped
// field never ends in half a surrogate pair, which Apple's JSON decoders reject.
const graphemes = new Intl.Segmenter(undefined, { granularity: 'grapheme' });
const clip = (s, max) => {
  if (s.length <= max) return s;
  let out = '';
  for (const { segment } of graphemes.segment(s)) {
    if (out.length + segment.length > max) break;
    out += segment;
  }
  return out.trimEnd();
};
// Every field is one line: a newline in a title would break the fallback's bold header.
const str = (v) => (typeof v === 'string' ? v.toWellFormed().replace(/\s+/g, ' ').trim() : '');

// A due date is kept as written when it is a real date-only value or an ISO datetime with an offset.
function parseDue(value) {
  const due = str(value);
  if (!due) return null;
  if (DATE_ONLY.test(due)) {
    const day = new Date(`${due}T00:00:00Z`);
    return !Number.isNaN(day.getTime()) && day.toISOString().slice(0, 10) === due ? due : null;
  }
  if (DATE_TIME_OFFSET.test(due) && !Number.isNaN(Date.parse(due))) return due;
  return null;
}

function parseOptions(value) {
  if (!Array.isArray(value)) return { error: 'options is not a list' };
  const options = [];
  let recommendedSeen = false;
  for (const entry of value) {
    const raw = typeof entry === 'string' ? { text: entry } : entry;
    if (!raw || typeof raw !== 'object' || Array.isArray(raw)) continue;
    const text = clip(str(raw.text), OPTION_MAX);
    if (!text) continue;
    const recommended = raw.recommended === true && !recommendedSeen;
    if (recommended) recommendedSeen = true;
    const reason = recommended ? clip(str(raw.reason), REASON_MAX) || null : null;
    options.push({ text, recommended, reason });
  }
  if (options.length < 2) return { error: `needs at least 2 options, found ${options.length}` };
  return { options: options.slice(0, MAX_OPTIONS).map((o, index) => ({ index, ...o })) };
}

// Validates one block's JSON text. Returns { question } or { error }.
export function parseQuestionJson(json) {
  let data;
  try {
    data = JSON.parse(json);
  } catch (err) {
    return { error: `bad JSON (${err.message})` };
  }
  if (!data || typeof data !== 'object' || Array.isArray(data)) return { error: 'not a JSON object' };
  const id = str(data.id);
  if (!QID_RE.test(id)) return { error: id ? `bad id "${clip(id, 20)}"` : 'missing id' };
  const title = clip(str(data.title), TITLE_MAX);
  if (!title) return { error: `${id}: missing title` };
  const { options, error } = parseOptions(data.options);
  if (error) return { error: `${id}: ${error}` };
  const business = clip(str(data.business), BUSINESS_MAX) || null;
  return {
    question: {
      id,
      title,
      context: clip(str(data.context), CONTEXT_MAX) || null,
      due: parseDue(data.due),
      business,
      options,
      state: 'open',
      answer: null,
      answeredAt: null,
      snoozeUntil: null,
      closedAt: null,
    },
  };
}

const businessCache = new Map();
function businessLabels(dataDir) {
  const file = join(dataDir, 'businesses.json');
  let mtime = 0;
  try {
    mtime = statSync(file).mtimeMs;
  } catch {
    return {};
  }
  const hit = businessCache.get(file);
  if (hit && hit.mtime === mtime) return hit.labels;
  let labels = {};
  try {
    const parsed = JSON.parse(readFileSync(file, 'utf8'));
    if (parsed && typeof parsed === 'object' && !Array.isArray(parsed)) {
      labels = Object.fromEntries(Object.entries(parsed).filter(([id, label]) => !id.startsWith('_') && typeof label === 'string' && label.trim()));
    }
  } catch {}
  businessCache.set(file, { mtime, labels });
  return labels;
}

function formatParts(date, options, timeZone) {
  const parts = Object.fromEntries(new Intl.DateTimeFormat('en-GB', { ...options, timeZone }).formatToParts(date).map((p) => [p.type, p.value]));
  return parts;
}

export function formatDue(due, tz = identity().tz) {
  if (!due) return null;
  if (DATE_ONLY.test(due)) {
    const p = formatParts(new Date(`${due}T00:00:00Z`), { weekday: 'short', day: 'numeric', month: 'short' }, 'UTC');
    return `${p.weekday} ${p.day} ${p.month}`;
  }
  const date = new Date(due);
  if (Number.isNaN(date.getTime())) return null;
  const p = formatParts(date, { weekday: 'short', day: 'numeric', month: 'short', hour: '2-digit', minute: '2-digit', hourCycle: 'h23' }, tz);
  return `${p.weekday} ${p.day} ${p.month} ${p.hour}:${p.minute}`;
}

export function businessName(business, dataDir) {
  if (!business) return null;
  dataDir ??= resolveDataDir();
  const labels = businessLabels(dataDir);
  const id = business.toLowerCase();
  return Object.hasOwn(labels, id) ? labels[id] : business;
}

export function fallbackMarkdown(q, where = {}) {
  const lines = [`**${q.id} · ${q.title}**`];
  const due = formatDue(q.due, where.tz);
  const meta = [due ? `Due ${due}` : null, businessName(q.business, where.dataDir)].filter(Boolean);
  if (meta.length) lines.push(meta.join(' · '));
  if (q.context) lines.push(q.context);
  for (const o of q.options) {
    if (!o.recommended) lines.push(`- ${o.text}`);
    else lines.push(`- **${o.text}** (recommended${o.reason ? `: ${o.reason}` : ''})`);
  }
  return lines.join('\n');
}

const OPEN_FENCE = /^ {0,3}(`{3,}|~{3,})[ \t]*([^\s`]*)[^`]*$/;

// Walks the text line by line and finds ```question blocks. Fences of other kinds are skipped to their
// close, so a question fence quoted inside an outer code block is not picked up.
function findBlocks(lines) {
  const blocks = [];
  let i = 0;
  while (i < lines.length) {
    const open = OPEN_FENCE.exec(lines[i]);
    if (!open) {
      i += 1;
      continue;
    }
    const [, fence, info] = open;
    const char = fence[0];
    let close = -1;
    for (let j = i + 1; j < lines.length; j += 1) {
      const m = /^ {0,3}(`{3,}|~{3,})[ \t]*$/.exec(lines[j]);
      if (m && m[1][0] === char && m[1].length >= fence.length) {
        close = j;
        break;
      }
    }
    if (info.toLowerCase() === 'question') blocks.push({ start: i, end: close === -1 ? lines.length - 1 : close, closed: close !== -1 });
    i = close === -1 ? (info.toLowerCase() === 'question' ? lines.length : i + 1) : close + 1;
  }
  return blocks;
}

function collapse(text) {
  return text.replace(/\n{3,}/g, '\n\n').trim();
}

// parseQuestions(text) -> { text, body, questions }
//   text:      the reply with each valid block replaced by its fallback markdown
//   body:      the reply with the valid blocks removed (null when there are none)
//   questions: valid questions in block order
// Invalid blocks stay in place, unchanged, and are logged.
export function parseQuestions(text, { quiet = false, log = (message) => console.log('pingu:', message), where } = {}) {
  const source = String(text ?? '');
  if (!/^ {0,3}(`{3,}|~{3,})[ \t]*question/im.test(source)) return { text: source, body: null, questions: [] };
  const lines = source.replace(/\r\n?/g, '\n').split('\n');
  const questions = [];
  const withFallbacks = [];
  const withoutBlocks = [];
  let cursor = 0;
  for (const block of findBlocks(lines)) {
    const before = lines.slice(cursor, block.start);
    withFallbacks.push(...before);
    withoutBlocks.push(...before);
    cursor = block.end + 1;
    const raw = lines.slice(block.start, block.end + 1);
    const fail = (why) => {
      if (!quiet) log(`question block skipped: ${why}`);
      withFallbacks.push(...raw);
      withoutBlocks.push(...raw);
    };
    if (!block.closed) {
      fail('fence is never closed');
      continue;
    }
    const { question, error } = parseQuestionJson(raw.slice(1, -1).join('\n'));
    if (error) {
      fail(error);
      continue;
    }
    if (questions.some((q) => q.id === question.id)) {
      fail(`${question.id} appears twice in one reply`);
      continue;
    }
    questions.push(question);
    // Keep blank lines around the fallback so it reads as its own paragraph.
    if (withFallbacks.length && withFallbacks.at(-1).trim() !== '') withFallbacks.push('');
    withFallbacks.push(...fallbackMarkdown(question, where).split('\n'));
    if (cursor < lines.length && lines[cursor].trim() !== '') withFallbacks.push('');
  }
  if (!questions.length) return { text: source, body: null, questions };
  const rest = lines.slice(cursor);
  withFallbacks.push(...rest);
  withoutBlocks.push(...rest);
  return { text: withFallbacks.join('\n'), body: collapse(withoutBlocks.join('\n')), questions };
}

// True when a reply holds a question block (a valid one, or its fallback header from a stored text).
export function hasQuestionBlock(text) {
  const t = String(text ?? '');
  if (/^ {0,3}(`{3,}|~{3,})[ \t]*question/im.test(t) && parseQuestions(t, { quiet: true }).questions.length) return true;
  return /^\*\*Q\??\d{1,5} · .+\*\*$/m.test(t);
}

const ANSWER_LINE = /^\s*\**(Q\??\d+)\**\s*[:\-–—.]\s*(.+)/i;

// Typed answers in a normal message: one { qid, answer } per line that starts with a qid.
export function answerLines(text) {
  const out = [];
  for (const line of String(text ?? '').split('\n')) {
    const m = ANSWER_LINE.exec(line);
    if (!m) continue;
    const answer = (/^\s*\*/.test(line) ? m[2].replace(/^[*\s]+/, '') : m[2]).trim();
    if (answer) out.push({ qid: m[1].toUpperCase(), answer });
  }
  return out;
}
