import { isNeedsOwnerLine } from './thread-rules.mjs';
import { parseQuestions } from './questions.mjs';

const FENCE_OPEN = /^ {0,3}(`{3,}|~{3,})/;
const NO_REPLY_LINE = /^(\*\*)?NO_REPLY(\*\*)?$/;
const REACT_LINE = /^REACT:\s*\S+/;
const QUESTION_TABLE = /^\s*\|\s*#\s*\|\s*Question\s*\|/i;
const CLOCK = /(?<![\w:])(?:[01]?\d|2[0-3]):[0-5]\d(?::[0-5]\d)?(?!\d)/g;
const UTC_MARK = /^(?:\s*(?:[Uu][Tt][Cc]|[Gg][Mm][Tt])|Z)\b(?![+\-−]\d)/;
const RANGE_GAP = /^\s*(?:[-–—]|to|until)\s*$/i;
const DECORATED_NO_REPLY = /^[*_`~\s]*NO_REPLY[*_`~.!\s]*$/;
const QUOTE_OR_CODE_LINE = /^(?: {0,3}>| {4}|\t)/;
const SHOW_LINES = 3;
const SHOW_CHARS = 90;

function proseLines(text) {
  const out = [];
  let fence = null;
  for (const line of text.replace(/\r\n?/g, '\n').split('\n')) {
    if (fence) {
      const close = /^ {0,3}(`{3,}|~{3,})[ \t]*$/.exec(line);
      if (close && close[1][0] === fence[0] && close[1].length >= fence.length) fence = null;
      continue;
    }
    const open = FENCE_OPEN.exec(line);
    if (open) {
      fence = open[1];
      continue;
    }
    out.push(line.replace(/``+[^`]*``+|`[^`\n]*`/g, ''));
  }
  return out;
}

const clip = (line, n = SHOW_CHARS) => {
  const one = line.replace(/\s+/g, ' ').trim();
  return one.length > n ? `${one.slice(0, n - 1)}…` : one;
};

function noReplyMixed(text, prose, ctx) {
  if (!prose.some((line) => NO_REPLY_LINE.test(line.trim()))) return [];
  const others = text
    .replace(/\r\n?/g, '\n')
    .split('\n')
    .map((line) => line.trim())
    .filter((line) => line && !NO_REPLY_LINE.test(line) && !REACT_LINE.test(line) && !isNeedsOwnerLine(line));
  if (!others.length) return [];
  return [{
    rule: 'no-reply-mixed',
    message: `your reply has a NO_REPLY line and other text, so it would be shown to ${ctx.ownerName}, not dropped. If nothing needs ${ctx.ownerName}, reply with exactly NO_REPLY and nothing else; otherwise remove the NO_REPLY line.`,
  }];
}

function zoneLabel(ctx) {
  const segment = String(ctx.tz ?? '').split('/').pop().replace(/_/g, ' ');
  const city = String(ctx.city ?? '').trim();
  return { city: city && city !== ctx.tz ? city : segment, names: [city, segment].filter((n) => n && n !== ctx.tz).map((n) => n.toLowerCase()) };
}

function zoneIsUtcNow(ctx) {
  try {
    const parts = new Intl.DateTimeFormat('en-US', { timeZone: ctx.tz, timeZoneName: 'shortOffset' }).formatToParts(ctx.now ?? new Date());
    const offset = parts.find((p) => p.type === 'timeZoneName')?.value;
    return offset === 'GMT' || /^GMT[+\-−]0(?::00)?$/.test(offset ?? '');
  } catch {
    return false;
  }
}

function hasUtcOnlyTime(line) {
  const clocks = [...line.matchAll(CLOCK)].map((m) => ({ start: m.index, end: m.index + m[0].length }));
  if (!clocks.length) return false;
  const marked = clocks.map((c) => UTC_MARK.test(line.slice(c.end)));
  for (let i = clocks.length - 2; i >= 0; i--) {
    if (!marked[i] && marked[i + 1] && RANGE_GAP.test(line.slice(clocks[i].end, clocks[i + 1].start))) marked[i] = true;
  }
  return marked.some(Boolean) && marked.every(Boolean);
}

function utcTimes(prose, ctx) {
  if (zoneIsUtcNow(ctx)) return [];
  const { city, names } = zoneLabel(ctx);
  const bad = prose.filter((line) => !QUOTE_OR_CODE_LINE.test(line) && hasUtcOnlyTime(line) && !names.some((n) => line.toLowerCase().includes(n)));
  if (!bad.length) return [];
  const shown = bad.slice(0, SHOW_LINES).map((line) => `"${clip(line)}"`).join('; ');
  return [{
    rule: 'utc-time',
    message: `times for ${ctx.ownerName} go in ${city} time, not UTC. Found: ${shown}. Write "21:38 ${city}", or give both ("14:38 UTC, 21:38 ${city}").`,
  }];
}

function noReplyExact(text, ctx) {
  const whole = text.trim();
  if (whole === 'NO_REPLY' || !DECORATED_NO_REPLY.test(whole)) return [];
  return [{
    rule: 'no-reply-exact',
    message: `your whole reply is a decorated NO_REPLY ("${clip(whole)}"), which may be shown to ${ctx.ownerName} as text. If nothing needs ${ctx.ownerName}, reply with exactly NO_REPLY: no formatting, no punctuation, nothing else.`,
  }];
}

function questionProblems(text, prose, ctx) {
  const out = [];
  const skipped = [];
  const { questions } = parseQuestions(text, { log: (message) => skipped.push(message) });
  for (const message of skipped) {
    out.push({
      rule: 'question-block',
      message: `a question block was rejected (${message.replace(/^question block skipped: /, '')}) and would show as raw code. Fix the block: valid JSON, an id, a title and 2 to 6 options, a closed fence, and each id used once.`,
    });
  }
  if (prose.some((line) => QUESTION_TABLE.test(line))) {
    out.push({ rule: 'question-table', message: 'questions go in ```question blocks (one per question), not in a markdown table.' });
  }
  if (ctx.topLevel) {
    const provisional = questions.filter((q) => q.id.includes('?')).map((q) => q.id);
    if (provisional.length) {
      out.push({
        rule: 'question-id',
        message: `this thread reaches ${ctx.ownerName} directly, so question ids must be real ones from next-q, not provisional ones (${provisional.join(', ')}).`,
      });
    }
  }
  return out;
}

/**
 * Format checks on a bot's final reply: [{ rule, message }], empty when the reply is fine.
 * ctx is { city, tz, ownerName, topLevel, now? }; now (a Date) is for tests; topLevel means the thread reaches the owner directly (not a bot child thread).
 */
export function checkReply(text, ctx = {}) {
  const source = String(text ?? '');
  const c = { ownerName: 'the owner', tz: 'UTC', ...ctx };
  const prose = proseLines(source);
  return [...noReplyExact(source, c), ...noReplyMixed(source, prose, c), ...utcTimes(prose, c), ...questionProblems(source, prose, c)];
}

export const HOOK_TAG = 'reply-check:';
const HOOK_TAIL = 'Send the whole reply again with these fixed. If a flag is wrong, send it again unchanged: the check only runs once.';

/** The reason the Stop hook gives the bot, listing each problem. */
export function feedbackFor(problems) {
  const rules = [...new Set(problems.map((p) => p.rule))];
  return `${HOOK_TAG} fix before this run ends (${rules.join(', ')}):\n${problems.map((p) => `- ${p.message}`).join('\n')}\n${HOOK_TAIL}`;
}

/** The rule names in a feedback text made by feedbackFor. */
export function rulesInFeedback(text) {
  const match = /reply-check: [^\n(]*\(([a-z-]+(?:, [a-z-]+)*)\)/.exec(String(text ?? ''));
  return match ? match[1].split(', ') : [];
}
