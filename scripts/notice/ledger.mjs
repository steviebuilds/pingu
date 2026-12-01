import { normalize, sha } from './text.mjs';
import { readJson, writeJsonAtomic, withLock, DAY } from './util.mjs';

export const TIER_RANK = { queue: 0, digest: 1, immediate: 2 };
const STATUS_FOR_TIER = { immediate: 'raised', digest: 'digest', queue: 'queued' };

export function findingKey(f) {
  const values = (f.values || []).map((v) => normalize(String(v))).sort();
  return sha([f.check, normalize(f.entity || ''), ...values].join('|'), 40);
}

export function contentHash(f) {
  const quotes = (f.evidence || []).map((e) => normalize(String(e.quote || ''))).sort();
  return sha(quotes.join('\n'), 16);
}

export function findingId(f) { return 'N-' + findingKey(f).slice(0, 6); }

export function loadLedger(paths) {
  const l = readJson(paths.ledger, null);
  return l && l.entries ? l : { version: 1, entries: {} };
}

// quoteSet(f): the finding's normalized quotes, hashed, for the secondary match.
export function quoteSet(f) {
  return [...new Set((f.evidence || []).map((e) => sha(normalize(String(e.quote || '')), 10)))];
}

// Overlap of two quote sets: shared / union.
function overlap(a, b) {
  if (!a.length || !b.length) return 0;
  const B = new Set(b);
  const shared = a.filter((x) => B.has(x)).length;
  return shared / (a.length + b.length - shared);
}

export const MIN_SHARED_QUOTE = 25; // normalised characters a lone shared quote needs to count
export const ENTITY_SIMILARITY = 0.8; // Jaccard on word sets: 4 of 5 words, so short entities must be equal
export const QUOTES_CAP = 20; // quotes kept per entry
const VALUES_CAP = 40; // values remembered per entry

// Hashes of the finding's quotes that are long enough to match on their own.
function longQuoteSet(f) {
  const out = new Set();
  for (const e of f.evidence || []) {
    const q = normalize(String(e.quote || ''));
    if (q.length >= MIN_SHARED_QUOTE) out.add(sha(q, 10));
  }
  return out;
}

const words = (s) => new Set(normalize(String(s || '')).split(/[^\p{L}\p{N}]+/u).filter(Boolean));
export const QUOTE_ENTITY_MIN = 0.25; // a shared quote merges only entities with this much word overlap

const MONTHS = ['january', 'february', 'march', 'april', 'may', 'june', 'july', 'august', 'september', 'october', 'november', 'december'];
const HEDGE_WORDS = new Set(['about', 'around', 'approx', 'approximately', 'roughly', 'circa', 'c', 'up', 'to', 'of', 'the', 'a', 'an', 'by', 'order', 'orders']);
function valueWords(v) {
  const out = new Set();
  const spaced = String(v).replace(/(\d),(?=\d{3}\b)/g, '$1').replace(/(\d+)(?:st|nd|rd|th)\b/gi, '$1')
    .replace(/(\d)(\p{L})/gu, '$1 $2').replace(/(\p{L})(\d)/gu, '$1 $2');
  for (let w of words(spaced)) {
    const m = w.length >= 3 && MONTHS.find((mo) => mo.startsWith(w));
    if (m) w = m;
    if (!HEDGE_WORDS.has(w)) out.add(w);
  }
  return out;
}
const hasDigit = (v) => /\d/.test(String(v));
const subset = (a, b) => [...a].every((w) => b.has(w));
export function seenValues(e) { return [...(e.seenValues || []), ...(e.values || [])].map(String); }
// novelValue(entry, finding) → true when the finding brings a number or date the entry has never had.
export function novelValue(e, f) {
  const seen = seenValues(e).filter(hasDigit).map(valueWords);
  return (f.values || []).map(String).filter(hasDigit).map(valueWords)
    .some((w) => w.size && !seen.some((s) => subset(w, s) || subset(s, w)));
}
function entityScore(a, b) {
  const na = normalize(String(a || '')), nb = normalize(String(b || ''));
  if (!na || !nb) return 0;
  if (na === nb) return 1;
  const A = words(na), B = words(nb);
  const shared = [...A].filter((w) => B.has(w)).length;
  return shared / (A.size + B.size - shared);
}

// Match kinds, strongest first. The first three keep the old behaviour; the last two are the loose ones.
const KIND_RANK = { key: 5, hash: 4, overlap: 3, quote: 2, entity: 1 };
export const LOOSE_KINDS = new Set(['quote', 'entity']);

// locateMatch(ledger, f, business) → { entry, kind } or null. kind: key | hash | overlap | quote | entity.
// The exact key first; then, in the same business, an entry with the same content hash or at least half
// of its quotes (shared / union), so a reader that paraphrases the entity or values does not turn an old
// finding into a new one; then, same business and same check, the two loose matches described above.
// With several candidates the strongest kind wins, then the higher score, then the most recently seen.
export function locateMatch(ledger, f, business) {
  const exact = ledger.entries[findingKey(f)];
  if (exact) return { entry: exact, kind: 'key' };
  const hash = contentHash(f), quotes = quoteSet(f), long = longQuoteSet(f);
  let best = null;
  for (const e of Object.values(ledger.entries)) {
    if (e.business !== business) continue;
    const have = e.quotes || [];
    const haveLoose = [...have, ...(e.looseQuotes || [])];
    const ov = e.contentHash === hash ? 1 : overlap(quotes, have);
    let kind = null, score = 0;
    if (ov >= 0.5) { kind = e.contentHash === hash ? 'hash' : 'overlap'; score = ov; }
    else if (e.check === f.check) {
      const sharedLong = haveLoose.filter((h) => long.has(h)).length;
      const ent = entityScore(e.entity, f.entity);
      if (sharedLong && ent >= QUOTE_ENTITY_MIN) { kind = 'quote'; score = sharedLong; }
      else if (ent >= ENTITY_SIMILARITY) { kind = 'entity'; score = ent; }
    }
    if (!kind) continue;
    const better = !best || KIND_RANK[kind] > KIND_RANK[best.kind]
      || (kind === best.kind && (score > best.score || (score === best.score && String(e.lastSeen) > String(best.entry.lastSeen))));
    if (better) best = { entry: e, kind, score };
  }
  return best && { entry: best.entry, kind: best.kind };
}

// locate(ledger, f, business) → the existing entry for this finding, or null (see locateMatch for the kind).
export function locate(ledger, f, business) { return locateMatch(ledger, f, business)?.entry ?? null; }

// applyFinding(ledger, finding, { business, tier, title }, now, { fixedGraceHours }) → { action, entry, match }.
// action: new | reraise | escalate | repeat; also match (how the entry was found, null for new).
// Mutates the in-memory ledger only.
// Rules, in order: snoozed → repeat; dismissed (ignored) → repeat whatever the quotes say;
// fixed → repeat for the grace period, then reraise (it is back); unchanged evidence → repeat unless the
// tier has gone up (escalate); changed evidence or an ended snooze → reraise. A loose match (quote,
// entity) counts as changed evidence only when it brings a number or date the entry never had; otherwise
// it is a repeat or an escalation. Its quotes go to looseQuotes and its values to seenValues (the entry's
// own hash and quotes stay, so its own surface still reads as unchanged).
export function applyFinding(ledger, f, { business, tier, title }, now, { fixedGraceHours = 24 } = {}) {
  const key = findingKey(f), hash = contentHash(f), iso = now.toISOString(), quotes = quoteSet(f);
  const m = locateMatch(ledger, f, business);
  const e = m?.entry;
  const loose = Boolean(m && LOOSE_KINDS.has(m.kind));
  if (!e) {
    const entry = {
      id: 'N-' + key.slice(0, 6), key, check: f.check, entity: f.entity, values: f.values || [], business, title,
      tier, status: STATUS_FOR_TIER[tier], firstSeen: iso, lastSeen: iso, contentHash: hash, quotes, seenValues: [], snoozeUntil: null,
      feedback: [], repeats: 0, reraised: 0,
    };
    ledger.entries[key] = entry;
    return { action: 'new', entry, match: null };
  }

  const snoozeActive = e.status === 'snoozed' && e.snoozeUntil && new Date(e.snoozeUntil) > now;
  const snoozeEnded = e.status === 'snoozed' && !snoozeActive;
  // A loose match counts as unchanged unless the finding brings a number or date the entry has never had.
  const sameHash = loose ? !novelValue(e, f) : e.contentHash === hash;
  const absorb = () => {
    e.seenValues = [...new Set([...seenValues(e), ...(f.values || []).map(String)])].slice(-VALUES_CAP);
    if (loose) e.looseQuotes = [...new Set([...(e.looseQuotes || []), ...quotes.filter((h) => !(e.quotes || []).includes(h))])].slice(-QUOTES_CAP);
  };
  const repeat = () => {
    e.lastSeen = iso; e.repeats = (e.repeats || 0) + 1;
    absorb();
    return { action: 'repeat', entry: e, match: m.kind };
  };
  const raise = (action) => {
    Object.assign(e, { title, tier, status: STATUS_FOR_TIER[tier], lastSeen: iso, snoozeUntil: null });
    if (!loose) Object.assign(e, { contentHash: hash, quotes, values: f.values || e.values });
    absorb();
    if (action === 'reraise') e.reraised = (e.reraised || 0) + 1;
    return { action, entry: e, match: m.kind };
  };

  if (snoozeActive) return repeat();
  if (e.status === 'dismissed') return repeat();
  if (e.status === 'fixed') {
    const fixedAt = [...(e.feedback || [])].reverse().find((x) => x.verdict === 'fixed')?.at;
    const since = fixedAt ? now.getTime() - new Date(fixedAt).getTime() : Infinity;
    return since < fixedGraceHours * 3600_000 ? repeat() : raise('reraise');
  }
  if (!sameHash || snoozeEnded) return raise('reraise');
  if (TIER_RANK[tier] > TIER_RANK[e.tier]) return raise('escalate');
  return repeat();
}

const VERDICTS = {
  useful: { feedback: 'useful' },
  ignore: { feedback: 'ignored', status: 'dismissed' },
  dismiss: { feedback: 'dismissed', status: 'dismissed' },
  fixed: { feedback: 'fixed', status: 'fixed' },
  snooze: { feedback: 'snoozed', status: 'snoozed' },
};

// applyFeedback(ledger, id, verdict, { until }, now) → entry, or null when the id is unknown.
export function applyFeedback(ledger, id, verdict, { until } = {}, now = new Date()) {
  const v = VERDICTS[verdict];
  if (!v) throw new Error(`unknown verdict "${verdict}" (useful|ignore|snooze|fixed|dismiss)`);
  const e = Object.values(ledger.entries).find((x) => x.id.toLowerCase() === String(id).toLowerCase());
  if (!e) return null;
  const rec = { verdict: v.feedback, at: now.toISOString() };
  if (v.status) e.status = v.status;
  if (verdict === 'snooze') {
    const end = until ? new Date(`${until}T00:00:00Z`) : new Date(now.getTime() + 7 * DAY);
    if (Number.isNaN(end.getTime())) throw new Error(`bad --until "${until}" (use YYYY-MM-DD)`);
    e.snoozeUntil = end.toISOString();
    rec.until = e.snoozeUntil;
  }
  e.feedback.push(rec);
  return e;
}

// update(paths, fn): load, let fn change the ledger, save atomically, return fn's result.
export function updateLedger(paths, fn) {
  return withLock(paths.ledger, () => {
    const ledger = loadLedger(paths);
    const result = fn(ledger);
    writeJsonAtomic(paths.ledger, ledger);
    return result;
  });
}

// hitRates(ledger, sinceMs) → { check: { useful, ignored, rate } } from feedback verdicts.
// useful + fixed count as hits; ignored + dismissed as misses; snoozed is neutral.
export function hitRates(ledger, since) {
  const out = {};
  for (const e of Object.values(ledger.entries)) {
    for (const fb of e.feedback || []) {
      if (new Date(fb.at) < since) continue;
      const r = (out[e.check] ||= { useful: 0, ignored: 0, snoozed: 0, rate: null });
      if (fb.verdict === 'useful' || fb.verdict === 'fixed') r.useful++;
      else if (fb.verdict === 'ignored' || fb.verdict === 'dismissed') r.ignored++;
      else r.snoozed++;
    }
  }
  for (const r of Object.values(out)) r.rate = r.useful + r.ignored ? r.useful / (r.useful + r.ignored) : null;
  return out;
}
