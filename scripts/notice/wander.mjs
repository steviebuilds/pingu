import { join } from 'node:path';
import { sha, fetchPage as realFetchPage } from './text.mjs';
import { readText, ROOT, DAY, HOUR } from './util.mjs';

export const SUPPORTED_KINDS = new Set(['pages', 'facts']);

export function daysSince(iso, now) {
  if (!iso) return null;
  const t = new Date(iso).getTime();
  return Number.isFinite(t) ? Math.max(0, (now.getTime() - t) / DAY) : null;
}

// businessesWithEventSoon(events, now) → Set of businesses with an event starting within 48 h.
export function businessesWithEventSoon(events, now) {
  const set = new Set();
  for (const e of events || []) {
    const dt = new Date(e.start).getTime() - now.getTime();
    if (Number.isFinite(dt) && dt >= -2 * HOUR && dt <= 48 * HOUR) set.add(e.business);
  }
  return set;
}

// pickSurfaces({ surfaces, state, config, now, marks, soon, rng, n }) → [{ surface, score, days, boosted }] best first.
export function pickSurfaces({ surfaces, state = {}, config, now, marks = new Set(), soon = new Set(), rng = Math.random, n = 1 }) {
  const maxDays = config.filter.wanderMaxDays;
  const scored = [];
  for (const surface of surfaces) {
    if (!SUPPORTED_KINDS.has(surface.kind)) continue;
    const weight = config.businesses[surface.business]?.weight ?? 0.5;
    const days = daysSince(state[surface.id]?.lastChecked, now);
    const base = Math.min(days ?? maxDays, maxDays);
    const boosted = marks.has(surface.id) || soon.has(surface.business);
    const jitter = 0.75 + 0.5 * rng();
    scored.push({ surface, days, boosted, score: base * weight * jitter * (boosted ? 3 : 1) });
  }
  scored.sort((a, b) => b.score - a.score || a.surface.id.localeCompare(b.surface.id));
  return scored.slice(0, n);
}

export function unchangedRecently(entry, hash, now, config) {
  if (!entry || !hash || entry.hash !== hash || !entry.lastDeepChecked) return false;
  return (daysSince(entry.lastDeepChecked, now) ?? Infinity) < config.filter.wanderRecheckDays;
}

export function factsPath(config, business) {
  const rel = config.businesses[business]?.facts;
  return rel ? join(ROOT, rel) : null;
}

export function readFacts(config, business) {
  const p = factsPath(config, business);
  return { text: p ? readText(p) : '', rel: config.businesses[business]?.facts ?? '' };
}

// fetchSurface({ surface, config, events, now, fetch }) → { items, hash, factsText, factsRel, note? }
// items is empty (and `skip` set) when there is nothing to check.
export async function fetchSurface({ surface, config, events = [], now, fetch = realFetchPage }) {
  const facts = readFacts(config, surface.business);
  if (surface.kind === 'facts') {
    if (!facts.text.trim()) return { items: [], hash: '', factsText: '', factsRel: facts.rel, skip: 'no facts sheet yet' };
    const ev = (events || []).filter((e) => e.business === surface.business).map((e) => `${e.start} ${e.summary}`).sort().join('\n');
    return { items: [], hash: sha(facts.text + '\n--\n' + ev), factsText: facts.text, factsRel: facts.rel };
  }
  const pages = await Promise.all((surface.urls || []).map((u) => fetch(u)));
  const ok = pages.filter((p) => p.status === 200 && p.text);
  const failed = pages.filter((p) => !(p.status === 200 && p.text)).map((p) => `${p.url} (${p.error || `HTTP ${p.status}`})`);
  if (!ok.length) return { items: [], hash: '', factsText: facts.text, factsRel: facts.rel, skip: `no page could be fetched: ${failed.join('; ')}` };
  const items = ok.map((p) => ({
    id: `site:${p.url}`, source: 'site', kind: 'changed', title: `Page: ${p.url}`, url: p.url, when: now.toISOString(), owner: null, text: p.text,
  }));
  const hash = sha(ok.map((p) => `${p.url}\n${p.hash}`).sort().join('\n'));
  return { items, hash, factsText: facts.text, factsRel: facts.rel, note: failed.length ? `not fetched: ${failed.join('; ')}` : undefined };
}
