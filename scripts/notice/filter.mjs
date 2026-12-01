import { readFileSync, readdirSync } from 'node:fs';
import { join, basename } from 'node:path';
import { normalize } from './text.mjs';
import { HOUR, DAY, safeOwner, loadConfig } from './util.mjs';
import { NO_FACTS } from './dots.mjs';

export const CHECKS = ['date-mismatch', 'spec-mismatch', 'price-mismatch', 'offer-mismatch', 'stale-content', 'broken-promise', 'other'];

export const LIMITS = { findings: 8, reply: 100_000, title: 120, entity: 120, why: 300, quote: 300, draft: 1500, values: 6, value: 80, gap: 300, pieces: 3 };

const SECRET_PATTERNS = [
  /sk-[\w-]{20,}/, /gh[pousr]_\w{30,}/, /github_pat_/, /(AKIA|ASIA)[0-9A-Z]{16}/, /xox[abposr]-/, /AIza[\w-]{35}/,
  /eyJ[\w-]+\.[\w-]+\.[\w-]+/, /-----BEGIN [A-Z ]*PRIVATE KEY/, /Bearer\s+\S{20,}/, /\w+:\/\/[^\s/:@]+:[^\s@]+@/,
  /(password|passwd|secret|token|api[_-]?key|client[_-]?secret)\s*[:=]\s*\S{6,}/i,
];

const ISO_DATETIME = /^\d{4}-\d{2}-\d{2}(?:[T ]\d{2}(?::\d{2}(?::\d{2}(?:\.\d+)?)?)?(?:Z|[+-]\d{2}:?\d{2})?)?$/;

const HEDGE = /^(?:~|≈|approx\.?|approximately|about|around|roughly|up to|circa|c\.)\s*/;
const escapeRe = (w) => w.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
const B_BEFORE = '(?<![\\p{L}\\p{N}])(?<!\\d[.,])', B_AFTER = '(?=[^\\p{L}\\p{N}]|$)(?![.,]\\d)';
const bounded = (w, flags = 'u') => new RegExp(`${B_BEFORE}${escapeRe(w)}${B_AFTER}`, flags);
/** True when the value appears in the quote as whole words, ignoring a leading hedge such as "about" or "up to". */
export function valueInQuote(value, q) {
  const whole = normalize(value);
  if (whole && bounded(whole).test(q)) return true;
  const v = whole.replace(HEDGE, '').replace(/^["'(\[]+|["').,;:\]]+$/g, '').trim();
  if (v.length >= 2 && bounded(v).test(q)) return true;
  const words = v.split(/\s+/).filter(Boolean);
  if (!words.length) return false;
  let at = 0, prev = null;
  for (const w of words) {
    const re = bounded(w, 'gu');
    re.lastIndex = at;
    const m = re.exec(q);
    if (!m) return false;
    const k = m.index;
    if (prev !== null && k - at > (/\d/.test(prev) ? 2 : 60)) return false;
    at = k + w.length; prev = w;
  }
  return true;
}

export function siteHosts(sites = {}) {
  const hosts = new Set();
  for (const urls of Object.values(sites)) for (const u of urls) { try { hosts.add(new URL(u).hostname.replace(/^www\./, '')); } catch { /* skip */ } }
  return hosts;
}

const WORD_SEGMENT = /^(?:\p{Ll}+|\p{Lu}\p{Ll}+|\p{Lu}+)$/u;
const MAX_WORD_SEGMENT = 24;
const SEGMENT_BREAK = /[-'’\/–—]+/;
const PATH_SUFFIX = /\.(?:md|html?)$/i;
function wordShaped(tok) {
  if (!/[\p{L}\p{N}]/u.test(tok)) return true; // punctuation only (a "-----" rule line) carries nothing
  const segs = tok.replace(PATH_SUFFIX, '').split(SEGMENT_BREAK).filter(Boolean);
  return segs.every((s) => s.length <= MAX_WORD_SEGMENT && WORD_SEGMENT.test(s));
}

function exemptToken(tok, hosts, raw = tok) {
  if (ISO_DATETIME.test(tok)) return true;
  if (/^https?:\/\//i.test(tok)) {
    try { const u = new URL(tok); return hosts.has(u.hostname.replace(/^www\./, '')) && !u.search && !u.hash && !raw.includes('?') && !raw.includes('#'); } catch { return false; }
  }
  return wordShaped(tok);
}

export function foreignToken(text, bundleRaw, hosts = new Set()) {
  for (const raw of String(text).split(/\s+/)) {
    const tok = raw.replace(/^[("'<\[`‘“]+|[)"'>\].,;:!?`’”]+$/g, '');
    if (tok.length >= 20 && !bundleRaw.includes(tok) && !exemptToken(tok, hosts, raw)) return tok;
  }
  return null;
}

// The raw text of every file in the bundle (headers included), for the foreign-token rule.
export function bundleRawText(bundleDir) {
  const parts = [];
  const read = (rel) => { try { parts.push(readFileSync(join(bundleDir, rel), 'utf8')); } catch { /* absent */ } };
  read('facts.md'); read('events.txt');
  try { for (const f of readdirSync(join(bundleDir, 'items'))) read(join('items', f)); } catch { /* none */ }
  return parts.join('\n');
}

// parseReply(text) → { findings, error? }. Tolerates NO_REPLY, a fenced ```json block and prose around the JSON.
export function parseReply(text) {
  const t = String(text ?? '').trim();
  if (!t || t === 'NO_REPLY') return { findings: [] };
  if (t.length > LIMITS.reply) return { findings: [], error: `reply is ${t.length} characters; the limit is ${LIMITS.reply}` };
  const candidates = [t];
  const fence = t.match(/```(?:json)?\s*([\s\S]*?)```/i);
  if (fence) candidates.push(fence[1].trim());
  const a = t.indexOf('{'), b = t.lastIndexOf('}');
  if (a >= 0 && b > a) candidates.push(t.slice(a, b + 1));
  for (const c of candidates) {
    try {
      const v = JSON.parse(c);
      if (Array.isArray(v)) return { findings: v };
      if (v && Array.isArray(v.findings)) return { findings: v.findings };
    } catch { /* try the next form */ }
  }
  return { findings: [], error: 'reply is not a JSON object with a findings array' };
}

// Verifiable content of one file, by kind.
function itemBody(text) {
  const i = text.indexOf('\n---\n');
  return i < 0 ? '' : text.slice(i + 5);
}
function eventRows(text) {
  return text.split('\n').filter((l) => l.startsWith('- ')).join('\n');
}

// bundleSources(bundleDir) → Map(basename → verifiable content): facts.md, events.txt and items/*.
export function bundleSources(bundleDir) {
  const map = new Map();
  const read = (rel) => { try { return readFileSync(join(bundleDir, rel), 'utf8'); } catch { return null; } };
  const facts = read('facts.md');
  if (facts !== null) map.set('facts.md', facts.trim() === NO_FACTS ? '' : facts);
  const events = read('events.txt');
  if (events !== null) map.set('events.txt', eventRows(events));
  try {
    for (const f of readdirSync(join(bundleDir, 'items'))) {
      const t = read(join('items', f));
      if (t !== null) map.set(basename(f), itemBody(t));
    }
  } catch { /* none */ }
  return map;
}

function resolveSource(cited, sources) {
  const s = String(cited || '').trim();
  const base = basename(s.replace(/\\/g, '/'));
  if (sources.has(base)) return base;
  for (const name of sources.keys()) if (s.includes(name)) return name;
  return null;
}

// quoteCheck(quote, text) → null when found, else the reason. "a … b" is checked piece by piece:
// at most 3 pieces of at least 3 characters, in order, each starting within 300 characters of the
// end of the previous one.
export function quoteCheck(quote, text) {
  const hay = normalize(text);
  const raw = String(quote).split(/…|\.{3}/).map(normalize);
  while (raw.length && raw[0] === '') raw.shift();
  while (raw.length && raw[raw.length - 1] === '') raw.pop();
  if (!raw.length) return 'quote too short to verify';
  if (raw.length > LIMITS.pieces) return `quote has more than ${LIMITS.pieces} ellipsis pieces`;
  if (raw.some((p) => p.length < 3)) return 'an ellipsis piece is shorter than 3 characters';
  if (!raw.some((p) => p.length >= 8)) return 'quote too short to verify';
  const place = (i, from, limit) => {
    let at = hay.indexOf(raw[i], from);
    while (at >= 0 && at <= limit) {
      if (i === raw.length - 1) return true;
      if (place(i + 1, at + raw[i].length, at + raw[i].length + LIMITS.gap)) return true;
      at = hay.indexOf(raw[i], at + 1);
    }
    return false;
  };
  if (!place(0, 0, Infinity)) return raw.length > 1 ? `pieces not found in order within ${LIMITS.gap} characters` : 'not found';
  return null;
}

function clamp(n, lo, hi) { return Math.min(hi, Math.max(lo, n)); }
const cap = (s, n) => String(s ?? '').trim().slice(0, n);

// verifyFinding(f, sources) → { ok, reason?, finding? } with a cleaned, capped copy of the finding.
export function verifyFinding(f, sources, bundleRaw = '', hosts = new Set()) {
  if (!f || typeof f !== 'object') return { ok: false, reason: 'malformed: not an object' };
  const title = cap(f.title, LIMITS.title);
  const entity = cap(f.entity, LIMITS.entity);
  if (!title) return { ok: false, reason: 'malformed: no title' };
  if (!entity) return { ok: false, reason: 'malformed: no entity' };
  const check = CHECKS.includes(f.check) ? f.check : 'other';
  const confidence = Number(f.confidence), impact = Math.round(Number(f.impact));
  if (!Number.isFinite(confidence) || !Number.isFinite(impact)) return { ok: false, reason: 'malformed: confidence or impact is not a number' };
  let deadline = null;
  if (f.deadline) {
    const d = new Date(f.deadline);
    if (Number.isNaN(d.getTime())) return { ok: false, reason: `malformed: bad deadline "${cap(f.deadline, 40)}"` };
    deadline = d.toISOString();
  }
  const evidence = Array.isArray(f.evidence) ? f.evidence : [];
  if (evidence.length < 2) return { ok: false, reason: 'fewer than 2 evidence entries' };
  if (evidence.length > 8) return { ok: false, reason: 'more than 8 evidence entries' };
  const cleaned = [];
  for (const e of evidence) {
    const source = resolveSource(e?.source, sources);
    if (!source) return { ok: false, reason: `evidence cites a file that is not in the bundle: "${cap(e?.source, 60)}"` };
    const quote = cap(e?.quote, LIMITS.quote);
    const why = quoteCheck(quote, sources.get(source));
    if (why) return { ok: false, reason: why === 'not found' ? `quote not found in ${source}: "${quote.slice(0, 120)}"` : `quote rejected for ${source} (${why}): "${quote.slice(0, 120)}"` };
    cleaned.push({ source, quote });
  }
  if (new Set(cleaned.map((e) => e.source)).size < 2) return { ok: false, reason: 'evidence comes from fewer than 2 different sources' };

  const rawValues = Array.isArray(f.values) ? f.values : [];
  if (rawValues.length > LIMITS.values) return { ok: false, reason: `more than ${LIMITS.values} values` };
  const values = rawValues.map((v) => String(v).trim()).filter(Boolean);
  const quoted = cleaned.map((e) => normalize(e.quote));
  for (const v of values) {
    if (v.length > LIMITS.value) return { ok: false, reason: `a value is longer than ${LIMITS.value} characters` };
    if (!quoted.some((q) => valueInQuote(v, q))) return { ok: false, reason: `value "${v}" does not appear in any verified quote` };
  }

  const out = {
    check, entity, title, values, evidence: cleaned, deadline,
    confidence: clamp(confidence, 0, 1), impact: clamp(impact, 1, 3),
    owner: safeOwner(f.owner),
    why: cap(f.why, LIMITS.why),
    draft: f.draft ? cap(f.draft, LIMITS.draft) : null,
  };
  const unverified = [out.title, out.entity, out.why, out.draft ?? '', out.owner ?? ''].join('\n');
  if (SECRET_PATTERNS.some((re) => re.test(unverified))) return { ok: false, reason: 'contains a secret-like string' };
  const foreign = foreignToken(unverified, bundleRaw, hosts);
  if (foreign) return { ok: false, reason: `contains a long token that is not in the bundle: "${foreign.slice(0, 12)}…"` };
  return { ok: true, finding: out };
}

export function urgencyFor(deadline, now) {
  if (!deadline) return 0.3;
  const dt = new Date(deadline).getTime() - now.getTime();
  if (dt >= 0 && dt <= 48 * HOUR) return 1.0;
  if (dt < 0 && dt >= -DAY) return 1.0;
  if (dt > 48 * HOUR && dt <= 7 * DAY) return 0.6;
  return 0.3;
}

export function scoreFinding(f, now) {
  const urgency = urgencyFor(f.deadline, now);
  return { urgency, score: urgency * f.confidence * (f.impact / 3) };
}

const TIERS = ['queue', 'digest', 'immediate'];

export function tierFor(f, score, cfg, now = new Date()) {
  const rule = cfg.checks?.[f.check] ?? {};
  if (rule.minConfidence !== undefined && f.confidence < rule.minConfidence) return 'queue';
  let tier = 'queue';
  if (score >= cfg.immediateScore && f.confidence >= cfg.immediateConfidence) tier = 'immediate';
  else if (score >= cfg.digestScore || (f.impact >= cfg.digestMinImpact && f.confidence >= cfg.digestMinConfidence)) tier = 'digest';
  const dueIn = f.deadline ? new Date(f.deadline).getTime() - now.getTime() : NaN;
  const due = rule.keepTierWithinHours !== undefined && dueIn >= 0 && dueIn <= rule.keepTierWithinHours * HOUR;
  if (!due && TIERS.includes(rule.maxTier) && TIERS.indexOf(tier) > TIERS.indexOf(rule.maxTier)) tier = rule.maxTier;
  return tier;
}

// evaluate(findings, { bundleDir, now, filter }) → [{ raw, ok, reason, finding, urgency, score, tier }]
// Only the first 8 findings are considered; the rest are dropped with a reason.
export function evaluate(findings, { bundleDir, now, filter }) {
  const sources = bundleSources(bundleDir);
  const raw = bundleRawText(bundleDir);
  let hosts = new Set();
  try { hosts = siteHosts(loadConfig().sites); } catch { /* no config: no exempt hosts */ }
  return findings.map((raw0, i) => {
    if (i >= LIMITS.findings) return { raw: raw0, ok: false, reason: `over the ${LIMITS.findings}-finding cap per reply` };
    const v = verifyFinding(raw0, sources, raw, hosts);
    if (!v.ok) return { raw: raw0, ok: false, reason: v.reason };
    const { urgency, score } = scoreFinding(v.finding, now);
    return { raw: raw0, ok: true, finding: v.finding, urgency, score, tier: tierFor(v.finding, score, filter, now) };
  });
}
