import { DEFAULT_LEAD_BOT, identity } from './config.mjs';
import { SQL_COUNTS_CARDS, SQL_NOT_CHILD, SQL_NOT_IN_ROUTINES } from './thread-rules.mjs';

export const SHORT_MAX = 100;
export const COS_BOT = DEFAULT_LEAD_BOT;
const WATCH_MAX_THREADS = 25;
const WATCH_MAX_UNREAD = 10;
const WATCH_MAX_COS = 12;
const WATCH_MAX_QUESTIONS = 20;
const ANSWERED_WINDOW_MS = 6 * 3600 * 1000;

const asMs = (iso) => {
  const ms = Date.parse(iso ?? '');
  return Number.isNaN(ms) ? null : ms;
};

// Whitespace collapsed, split into user-perceived characters (an emoji, with its modifiers or ZWJ parts, is one),
// so a cut never leaves half an emoji or a lone surrogate. Length limits below count these characters.
const segmenter = new Intl.Segmenter(undefined, { granularity: 'grapheme' });
const graphemes = (text) => Array.from(segmenter.segment(String(text ?? '').replace(/\s+/g, ' ').trim()), (s) => s.segment);

// Cuts text to at most `max` characters, ending in "…" when something was cut.
export function truncate(text, max) {
  const chars = graphemes(text);
  return chars.length <= max ? chars.join('') : `${chars.slice(0, max - 1).join('').trimEnd()}…`;
}

// Cuts text to at most `max` characters on a word boundary, ending in "…" when something was cut.
export function cutWords(text, max = SHORT_MAX) {
  const chars = graphemes(text);
  if (chars.length <= max) return chars.join('');
  const cut = chars.slice(0, max - 1);
  const space = cut.lastIndexOf(' ');
  return `${(space > max * 0.6 ? cut.slice(0, space) : cut).join('').replace(/[\s.,;:!?-]+$/, '')}…`;
}

// A table row starts with a pipe (after optional spaces); a separator row is dashes, colons and pipes. A pipe inside a sentence is just text.
const isTableRow = (line) => /^\s*\|/.test(line) || /^\s*\|?[\s:|-]*-[\s:|-]*\|?\s*$/.test(line);
const isHeading = (line) => /^\s{0,3}#{1,6}\s+/.test(line);
const isListItem = (line) => /^\s*([-*+]|\d{1,3}[.)])\s+/.test(line);

function stripInline(line) {
  return line
    .replace(/!\[([^\]]*)\]\([^)]*\)/g, '$1')
    .replace(/\[([^\]]+)\]\([^)]*\)/g, '$1')
    .replace(/^\s{0,3}#{1,6}\s+/, '')
    .replace(/^\s*>\s?/, '')
    .replace(/^\s*([-*+]|\d{1,3}[.)])\s+/, '')
    .replace(/\*\*|__|~~|`/g, '')
    .replace(/(^|[\s(])[*_]([^*_\s][^*_]*?)[*_](?=[\s).,!?:;]|$)/g, '$1$2')
    .replace(/<[^>]+>/g, '')
    .replace(/\s+/g, ' ')
    .trim();
}

// The first sentence of a markdown message as one plain line, without a length limit. Code fences (and what is
// inside them) and table separator rows are dropped; the first paragraph is used, and headings only when there
// is nothing else.
export function firstSentence(markdown) {
  const lines = [];
  let fenced = false;
  for (const raw of String(markdown ?? '').split('\n')) {
    // Code fences (and what is inside them), table rows and rules are skipped. A skipped line is kept as a blank one, so
    // it ends the paragraph around it instead of joining the lines on either side.
    if (/^\s*(```|~~~)/.test(raw)) {
      fenced = !fenced;
      lines.push('');
      continue;
    }
    lines.push(fenced || isTableRow(raw) || /^\s*([-*_])(\s*\1){2,}\s*$/.test(raw) ? '' : raw);
  }
  const paragraph = (candidates) => {
    const out = [];
    for (const line of candidates) {
      const text = stripInline(line);
      if (!text) {
        if (out.length) break;
        continue;
      }
      if (out.length && (isListItem(line) || isHeading(line))) break;
      out.push(text);
      if (isListItem(line) || isHeading(line)) break; // one line is its own block
    }
    return out.join(' ');
  };
  const body = paragraph(lines.map((l) => (isHeading(l) ? '' : l))) || paragraph(lines);
  const sentence = /^(.+?[.!?])(?=\s|$)/.exec(body);
  return (sentence ? sentence[1] : body).trim();
}

// The thread's one line: the first open question's title, else the first sentence of the latest assistant
// message (meta.body when present), else the thread title. At most 100 characters.
export function shortLine({ question, message, title }) {
  if (question?.title) return cutWords(question.title);
  if (message) {
    const text = typeof message.meta?.body === 'string' ? message.meta.body : message.text;
    if (String(text ?? '').trim() !== 'NO_REPLY') {
      const sentence = firstSentence(text);
      if (sentence) return cutWords(sentence);
    }
  }
  return cutWords(title);
}

// ---- question state ----

// The newest card per question id, in the order those newest cards were written, each with the message that holds
// it and its position among that message's cards: [{ card, message, index }]. `messages` is any list of { meta } in
// thread order.
export function latestCardEntries(messages) {
  const byId = new Map();
  for (const message of messages) {
    const cards = Array.isArray(message.meta?.questions) ? message.meta.questions : [];
    cards.forEach((card, index) => {
      if (!card || typeof card.id !== 'string') return;
      byId.delete(card.id);
      byId.set(card.id, { card, message, index });
    });
  }
  return [...byId.values()];
}

// The newest card per question id, in the order those newest cards were written.
export const latestCards = (messages) => latestCardEntries(messages).map((entry) => entry.card);

export const isOpenCard = (card) => (card.state ?? 'open') === 'open';

// The open questions among a thread's messages (state already overlaid), first one first.
export const openQuestions = (messages) => latestCards(messages).filter(isOpenCard);

// A card in the shape the watch reads (the contract's, every key present).
export const watchQuestion = (card) => ({
  id: card.id,
  title: card.title ?? '',
  context: card.context ?? null,
  due: card.due ?? null,
  business: card.business ?? null,
  options: (card.options ?? []).map((o, i) => ({ index: o.index ?? i, text: o.text ?? '', recommended: o.recommended === true, reason: o.reason ?? null })),
  state: card.state ?? 'open',
  answer: card.answer ?? null,
  answeredAt: card.answeredAt ?? null,
  snoozeUntil: card.snoozeUntil ?? null,
  closedAt: card.closedAt ?? null,
});

// ---- reads (a thread's own messages only: the threadId index) ----

// Messages of one thread that carry question cards, oldest first ({ id, createdAt, meta }), with the live state of each
// question overlaid (message.meta.questions[].state is stored as 'open' and never changes; the questions table holds the truth).
export function questionMessages(store, threadId) {
  const messages = store.db
    .prepare(`SELECT id, createdAt, meta FROM messages WHERE threadId = ? AND role = 'assistant' AND json_extract(meta, '$.questions') IS NOT NULL ORDER BY seq`)
    .all(threadId)
    .map((row) => ({ id: row.id, createdAt: row.createdAt, meta: JSON.parse(row.meta || '{}') }));
  return store.withQuestionState(threadId, messages);
}

export const openQuestionsOf = (store, threadId) => openQuestions(questionMessages(store, threadId));

function latestAssistant(store, threadId) {
  const row = store.db.prepare(`SELECT text, meta FROM messages WHERE threadId = ? AND role = 'assistant' AND trim(text) <> '' ORDER BY seq DESC LIMIT 1`).get(threadId);
  return row && { text: row.text, meta: JSON.parse(row.meta || '{}') };
}

// A thread's row in the summary, without its question cards. `cards` are the thread's newest card per question id.
function watchRow(store, thread, bots, cards) {
  const open = cards.filter(isOpenCard);
  const bot = bots[thread.bot];
  return {
    id: thread.id,
    bot: thread.bot,
    botName: bot?.name ?? thread.bot,
    emoji: bot?.emoji ?? '🐧',
    short: shortLine({ question: open[0], message: open.length ? null : latestAssistant(store, thread.id), title: thread.title }),
    needsYou: thread.needsYou,
    unread: thread.unread,
    openQuestions: open.length,
    updatedAt: thread.updatedAt,
  };
}

// The cards the watch lists for a thread: every open and snoozed one, and the ones answered in the last 6 hours.
const watchCards = (cards, now) =>
  cards.filter((card) => card.state !== 'closed' && (card.state !== 'answered' || (asMs(card.answeredAt) ?? 0) >= now - ANSWERED_WINDOW_MS)).map(watchQuestion);

// GET /api/watch: `threads` are the Inbox threads (pinned first, as /api/inbox orders them), then up to 10 of the most recent
// unread threads that are not children and not In Routines (server 1.30.0) not already listed, at most 25 in all, each with its question cards. `cos` is the Chief of Staff's 12
// most recent threads that are not children and not In Routines (server 1.30.0), the same rows without cards. `questions` is the first 20 open items of GET /api/questions, and
// openQuestions the number of open questions across all threads whose cards count, not just the listed ones.
export function watchSummary({ store, bots, now = Date.now(), leadBot = COS_BOT, tz }) {
  const listed = store.listThreads({ inbox: true, limit: WATCH_MAX_THREADS });
  const room = Math.min(WATCH_MAX_UNREAD, WATCH_MAX_THREADS - listed.length);
  if (room > 0) {
    // needsYou = 0: the inbox ones are all listed above (there is room, so the inbox wasn't cut).
    const rows = store.db
      .prepare(`SELECT t.id FROM threads t WHERE t.unread = 1 AND t.needsYou = 0 AND t.archived = 0 AND t.ephemeral = 0 AND ${SQL_NOT_CHILD} AND ${SQL_NOT_IN_ROUTINES} ORDER BY updatedAt DESC LIMIT ?`)
      .all(room);
    for (const { id } of rows) listed.push(store.getThread(id));
  }
  const cosThreads = store.db
    .prepare(`SELECT t.id FROM threads t WHERE t.bot = ? AND t.archived = 0 AND t.ephemeral = 0 AND ${SQL_NOT_CHILD} AND ${SQL_NOT_IN_ROUTINES} ORDER BY updatedAt DESC LIMIT ?`)
    .all(leadBot, WATCH_MAX_COS)
    .map(({ id }) => store.getThread(id));
  // A thread in both lists is read once.
  const read = new Map();
  const entry = (thread) => {
    if (!read.has(thread.id)) {
      const cards = latestCards(questionMessages(store, thread.id));
      read.set(thread.id, { cards, row: watchRow(store, thread, bots, cards) });
    }
    return read.get(thread.id);
  };
  const threads = listed.map((thread) => {
    const { cards, row } = entry(thread);
    return { ...row, questions: watchCards(cards, now) };
  });
  const cos = cosThreads.map((thread) => entry(thread).row);
  // The open items come first in the list, so the snoozed ones after them are the ones left out.
  const { open, questions } = questionsList({ store, bots, tz });
  return { openQuestions: open, threads, cos, questions: questions.filter((item) => item.question.state === 'open').slice(0, WATCH_MAX_QUESTIONS) };
}

// ---- GET /api/questions ----

const QUESTIONS_MAX = 200;
const DATE_ONLY = /^\d{4}-\d{2}-\d{2}$/;

function zoneOffsetMs(tz, instantMs) {
  const p = Object.fromEntries(new Intl.DateTimeFormat('en-GB', { timeZone: tz, hourCycle: 'h23', year: 'numeric', month: '2-digit', day: '2-digit', hour: '2-digit', minute: '2-digit', second: '2-digit' }).formatToParts(new Date(instantMs)).map((x) => [x.type, x.value]));
  return Date.UTC(p.year, p.month - 1, p.day, p.hour, p.minute, p.second) - Math.floor(instantMs / 1000) * 1000;
}

export function dueMs(due, tz) {
  if (typeof due !== 'string' || !due) return null;
  if (!DATE_ONLY.test(due)) return asMs(due);
  const wall = asMs(`${due}T23:59:59Z`);
  if (wall === null) return null;
  const guess = wall - zoneOffsetMs(tz, wall);
  return wall - zoneOffsetMs(tz, guess);
}

const compareText = (a, b) => (a < b ? -1 : a > b ? 1 : 0);

// Open items: those with a due first, earliest first (overdue ones lead); then those without, newest askedAt first. Ties
// keep the cards' order in their message; two messages with the same time go by thread and message id, so the order
// never depends on how the rows came out of the database.
function compareOpen(a, b) {
  if (a.due !== b.due) return a.due === null ? 1 : b.due === null ? -1 : a.due - b.due;
  return b.askedAtMs - a.askedAtMs || compareText(a.threadId, b.threadId) || compareText(a.messageId, b.messageId) || a.index - b.index;
}

// GET /api/questions: every open and snoozed question card across the threads whose cards count (thread-rules.mjs), newest
// card per question id, live state overlaid. Open ones first (see compareOpen), then snoozed ones, soonest return first, at most
// 200 in all (open ones are never dropped for snoozed ones). open and snoozed count every such item, before the cut.
export function questionsList({ store, bots, tz }) {
  tz ??= identity().tz;
  const threadIds = store.db
    .prepare(
      `SELECT DISTINCT q.threadId FROM questions q JOIN threads t ON t.id = q.threadId
       WHERE q.state IN ('open', 'snoozed') AND ${SQL_COUNTS_CARDS} ORDER BY q.threadId`,
    )
    .all()
    .map((row) => row.threadId);
  const open = [];
  const snoozed = [];
  for (const threadId of threadIds) {
    const thread = store.getThread(threadId);
    const bot = bots[thread.bot];
    for (const { card, message, index } of latestCardEntries(questionMessages(store, threadId))) {
      if (card.state !== 'open' && card.state !== 'snoozed') continue;
      const item = {
        threadId,
        threadTitle: thread.title,
        bot: thread.bot,
        botName: bot?.name ?? thread.bot,
        emoji: bot?.emoji ?? '🐧',
        messageId: message.id,
        askedAt: message.createdAt,
        question: watchQuestion(card),
      };
      const sort = { due: dueMs(card.due, tz), askedAtMs: asMs(message.createdAt) ?? 0, threadId, messageId: message.id, index };
      (card.state === 'snoozed' ? snoozed : open).push({ item, sort });
    }
  }
  open.sort((a, b) => compareOpen(a.sort, b.sort));
  snoozed.sort((a, b) => a.item.question.snoozeUntil.localeCompare(b.item.question.snoozeUntil) || compareOpen(a.sort, b.sort));
  return {
    open: open.length,
    snoozed: snoozed.length,
    questions: [...open, ...snoozed].slice(0, QUESTIONS_MAX).map((entry) => entry.item),
  };
}
