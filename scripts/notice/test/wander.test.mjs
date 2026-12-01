import test from 'node:test';
import assert from 'node:assert/strict';
import { pickSurfaces, unchangedRecently, businessesWithEventSoon, fetchSurface } from '../wander.mjs';
import { seededRng } from '../util.mjs';
import { cfg } from './helpers.mjs';

const NOW = new Date('2026-10-30T09:00:00Z');
const daysAgo = (d) => new Date(NOW.getTime() - d * 86400_000).toISOString();
const config = cfg();
const surfaces = [
  { id: 'a', business: 'northwind', kind: 'pages', urls: [] },
  { id: 'b', business: 'acme', kind: 'pages', urls: [] },
  { id: 'c', business: 'bluebird-books', kind: 'pages', urls: [] },
  { id: 'd', business: 'northwind', kind: 'drive-recent' },   // unsupported kind: never picked
];

test('picks are deterministic for a seeded rng and ordered by staleness x weight', () => {
  const state = { a: { lastChecked: daysAgo(2) }, b: { lastChecked: daysAgo(20) }, c: { lastChecked: daysAgo(20) } };
  const run = () => pickSurfaces({ surfaces, state, config, now: NOW, rng: seededRng(7), n: 3 }).map((p) => p.surface.id);
  assert.deepEqual(run(), run());
  assert.deepEqual(run(), ['b', 'c', 'a']);
});

test('never-checked counts as 30 days; the cap is 30 days', () => {
  const [p] = pickSurfaces({ surfaces: [surfaces[0]], state: {}, config, now: NOW, rng: () => 0.5, n: 1 });
  assert.equal(p.score, 30 * 1.0 * 1.0);
  const [q] = pickSurfaces({ surfaces: [surfaces[0]], state: { a: { lastChecked: daysAgo(400) } }, config, now: NOW, rng: () => 0.5, n: 1 });
  assert.equal(q.score, 30);
});

test('jitter stays within 0.75 to 1.25', () => {
  const lo = pickSurfaces({ surfaces: [surfaces[0]], state: {}, config, now: NOW, rng: () => 0, n: 1 })[0].score;
  const hi = pickSurfaces({ surfaces: [surfaces[0]], state: {}, config, now: NOW, rng: () => 0.999999, n: 1 })[0].score;
  assert.ok(Math.abs(lo - 22.5) < 1e-9);
  assert.ok(hi > 37 && hi <= 37.5);
});

test('a mark from a deploy, or an event within 48 h for the business, triples the score', () => {
  const state = { a: { lastChecked: daysAgo(10) }, b: { lastChecked: daysAgo(10) } };
  const two = surfaces.slice(0, 2);
  const base = pickSurfaces({ surfaces: two, state, config, now: NOW, rng: () => 0.5, n: 2 });
  assert.equal(base[0].surface.id, 'a'); // tie broken by id
  const marked = pickSurfaces({ surfaces: two, state, config, now: NOW, rng: () => 0.5, marks: new Set(['b']), n: 2 });
  assert.equal(marked[0].surface.id, 'b');
  assert.equal(marked[0].score, 30);
  const soon = businessesWithEventSoon([{ business: 'acme', start: new Date(NOW.getTime() + 30 * 3600_000).toISOString() }, { business: 'northwind', start: new Date(NOW.getTime() + 60 * 3600_000).toISOString() }], NOW);
  assert.deepEqual([...soon], ['acme']);
  const byEvent = pickSurfaces({ surfaces: two, state, config, now: NOW, rng: () => 0.5, soon, n: 2 });
  assert.equal(byEvent[0].surface.id, 'b');
});

test('an unchanged surface checked under 14 days ago is skipped; changed or older is not', () => {
  const entry = { hash: 'h1', lastDeepChecked: daysAgo(3) };
  assert.equal(unchangedRecently(entry, 'h1', NOW, config), true);
  assert.equal(unchangedRecently(entry, 'h2', NOW, config), false);
  assert.equal(unchangedRecently({ ...entry, lastDeepChecked: daysAgo(15) }, 'h1', NOW, config), false);
  assert.equal(unchangedRecently(undefined, 'h1', NOW, config), false);
});

test('fetchSurface builds page items with an injected fetcher and a stable hash', async () => {
  const pages = { 'https://x.test/1': 'one', 'https://x.test/2': 'two' };
  const fetch = async (url) => (pages[url] ? { url, status: 200, text: pages[url], hash: `h-${pages[url]}` } : { url, status: 0, text: '', hash: '', error: 'boom' });
  const s = { id: 's', business: 'northwind', kind: 'pages', urls: ['https://x.test/1', 'https://x.test/2', 'https://x.test/3'] };
  const a = await fetchSurface({ surface: s, config, now: NOW, fetch });
  assert.equal(a.items.length, 2);
  assert.match(a.note, /x\.test\/3/);
  const b = await fetchSurface({ surface: { ...s, urls: [...s.urls].reverse() }, config, now: NOW, fetch });
  assert.equal(a.hash, b.hash);
  const none = await fetchSurface({ surface: { ...s, urls: ['https://x.test/3'] }, config, now: NOW, fetch });
  assert.ok(none.skip);
});
