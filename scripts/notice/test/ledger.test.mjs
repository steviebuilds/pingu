import test from 'node:test';
import assert from 'node:assert/strict';
import { applyFinding, applyFeedback, novelValue, locate, locateMatch, findingKey, contentHash, findingId, hitRates, loadLedger, updateLedger } from '../ledger.mjs';
import { statePaths } from '../util.mjs';
import { tmp, finding } from './helpers.mjs';

const T0 = new Date('2031-05-13T20:30:00Z');
const later = (h) => new Date(T0.getTime() + h * 3600_000);
const meta = (tier = 'immediate') => ({ business: 'northwind', tier, title: 'Launch date differs' });

test('key ignores case, dashes, multiplication signs and value order; id is N- plus 6 hex', () => {
  const a = finding({ entity: 'Room 2 size', values: ['6 × 4.5 m', '5 x 4 m'] });
  const b = finding({ entity: 'room  2  SIZE', values: ['5 x 4 m', '6 x 4.5 m'] });
  assert.equal(findingKey(a), findingKey(b));
  assert.match(findingId(a), /^N-[0-9a-f]{6}$/);
  assert.notEqual(findingKey(a), findingKey(finding({ check: 'spec-mismatch', entity: 'Room 2 size', values: a.values })));
});

test('a repeat is suppressed and only bumps lastSeen', () => {
  const ledger = { entries: {} };
  const f = finding();
  assert.equal(applyFinding(ledger, f, meta(), T0).action, 'new');
  const r = applyFinding(ledger, f, meta(), later(1));
  assert.equal(r.action, 'repeat');
  assert.equal(r.entry.lastSeen, later(1).toISOString());
  assert.equal(r.entry.firstSeen, T0.toISOString());
  assert.equal(r.entry.repeats, 1);
});

test('changed evidence re-raises the same key', () => {
  const ledger = { entries: {} };
  applyFinding(ledger, finding(), meta(), T0);
  const changed = finding({ evidence: [{ source: '1-drive.txt', quote: 'Enrolment opens Tuesday 7 May at 10AM' }, { source: 'facts.md', quote: 'Summer enrolment opens: Thursday 15 May' }] });
  assert.equal(findingKey(changed), findingKey(finding()));
  assert.notEqual(contentHash(changed), contentHash(finding()));
  const r = applyFinding(ledger, changed, meta(), later(2));
  assert.equal(r.action, 'reraise');
  assert.equal(r.entry.reraised, 1);
});

const changedEvidence = () => finding({ evidence: [{ source: '1-drive.txt', quote: 'Enrolment opens Friday 16 May' }, { source: 'facts.md', quote: 'Summer enrolment opens' }] });

test('an ignored finding stays suppressed for the same key whatever the quotes say', () => {
  const ledger = { entries: {} };
  const f = finding();
  const { entry } = applyFinding(ledger, f, meta(), T0);
  applyFeedback(ledger, entry.id, 'ignore', {}, later(1));
  assert.equal(entry.status, 'dismissed');
  assert.equal(applyFinding(ledger, f, meta('immediate'), later(2)).action, 'repeat');
  assert.equal(applyFinding(ledger, changedEvidence(), meta('immediate'), later(50)).action, 'repeat');
  assert.equal(entry.status, 'dismissed');
});

test('a fixed finding is quiet for the grace period, then comes back if it is seen again', () => {
  const ledger = { entries: {} };
  const f = finding();
  const { entry } = applyFinding(ledger, f, meta(), T0);
  applyFeedback(ledger, entry.id, 'fixed', {}, later(3));
  assert.equal(applyFinding(ledger, f, meta(), later(4)).action, 'repeat');
  assert.equal(applyFinding(ledger, changedEvidence(), meta(), later(20)).action, 'repeat');
  const r = applyFinding(ledger, f, meta(), later(3 + 25));
  assert.equal(r.action, 'reraise');
  assert.equal(r.entry.status, 'raised');
});

test('a paraphrased entity still matches the old finding in the same business (same hash or half the quotes)', () => {
  const ledger = { entries: {} };
  const first = applyFinding(ledger, finding(), meta(), T0).entry;
  const paraphrase = finding({ entity: 'When summer enrolment starts', values: ['Enrolment opens Monday 6 May at 10AM'], title: 'Different words' });
  assert.notEqual(findingKey(paraphrase), findingKey(finding()));
  const r = applyFinding(ledger, paraphrase, meta(), later(1));
  assert.equal(r.action, 'repeat');
  assert.equal(r.entry.id, first.id);
  assert.equal(Object.keys(ledger.entries).length, 1);
  // Three of four quotes shared (union 4... 3/4) matches; one of three (1/5) does not; another business never does.
  let n = 0; const q = (...qs) => finding({ entity: 'x' + (n++), values: [], evidence: qs.map((quote, i) => ({ source: i ? 'facts.md' : '1-drive.txt', quote })) });
  const base = applyFinding(ledger, q('quote aaa', 'quote bbb', 'quote ccc'), meta(), T0).entry;
  assert.equal(applyFinding(ledger, q('quote aaa', 'quote bbb', 'quote ddd'), meta(), later(1)).entry.id, base.id);
  assert.notEqual(applyFinding(ledger, q('quote aaa', 'quote xxx', 'quote yyy'), meta(), later(1)).entry.id, base.id);
  assert.notEqual(applyFinding(ledger, q('quote aaa', 'quote bbb', 'quote ccc'), { ...meta(), business: 'acme' }, later(1)).entry.id, base.id);
});

test('snooze suppresses even changed evidence until the date, then re-raises', () => {
  const ledger = { entries: {} };
  const f = finding();
  const { entry } = applyFinding(ledger, f, meta(), T0);
  applyFeedback(ledger, entry.id, 'snooze', { until: '2031-05-16' }, later(1));
  assert.equal(entry.status, 'snoozed');
  assert.equal(applyFinding(ledger, f, meta(), later(24)).action, 'repeat');
  const changed = finding({ evidence: [{ source: '1-drive.txt', quote: 'Enrolment opens Friday 16 May' }, { source: 'facts.md', quote: 'Summer enrolment opens' }] });
  assert.equal(applyFinding(ledger, changed, meta(), later(30)).action, 'repeat');
  const after = new Date('2031-05-16T01:00:00Z');
  const r = applyFinding(ledger, f, meta(), after);
  assert.equal(r.action, 'reraise');
  assert.equal(r.entry.status, 'raised');
  assert.equal(r.entry.snoozeUntil, null);
});

test('same evidence with a higher tier escalates (a digest item whose deadline is now close)', () => {
  const ledger = { entries: {} };
  const f = finding();
  applyFinding(ledger, f, meta('digest'), T0);
  assert.equal(applyFinding(ledger, f, meta('digest'), later(1)).action, 'repeat');
  const r = applyFinding(ledger, f, meta('immediate'), later(2));
  assert.equal(r.action, 'escalate');
  assert.equal(r.entry.tier, 'immediate');
  assert.equal(applyFinding(ledger, f, meta('digest'), later(3)).action, 'repeat');
});

test('feedback records verdicts apart from status; unknown ids return null; hit rate per check', () => {
  const ledger = { entries: {} };
  const a = applyFinding(ledger, finding(), meta(), T0).entry;
  const ev = (q) => [{ source: '1-drive.txt', quote: `${q} one` }, { source: 'facts.md', quote: `${q} two` }];
  const b = applyFinding(ledger, finding({ entity: 'Other', check: 'spec-mismatch', values: [], evidence: ev('other') }), meta('digest'), T0).entry;
  const c = applyFinding(ledger, finding({ entity: 'Third', check: 'spec-mismatch', values: [], evidence: ev('third') }), meta('digest'), T0).entry;
  applyFeedback(ledger, a.id, 'useful', {}, later(1));
  assert.equal(a.status, 'raised');
  assert.equal(a.feedback[0].verdict, 'useful');
  applyFeedback(ledger, b.id, 'useful', {}, later(1));
  applyFeedback(ledger, c.id, 'ignore', {}, later(1));
  assert.equal(applyFeedback(ledger, 'N-000000', 'useful'), null);
  assert.throws(() => applyFeedback(ledger, a.id, 'bogus'));
  const rates = hitRates(ledger, T0);
  assert.equal(rates['date-mismatch'].rate, 1);
  assert.equal(rates['spec-mismatch'].rate, 0.5);
});

test('updateLedger persists atomically and reloads', () => {
  const paths = statePaths(tmp());
  updateLedger(paths, (l) => applyFinding(l, finding(), meta(), T0));
  const l = loadLedger(paths);
  assert.equal(Object.keys(l.entries).length, 1);
  updateLedger(paths, (led2) => applyFinding(led2, finding(), meta(), later(1)));
  assert.equal(Object.values(loadLedger(paths).entries)[0].repeats, 1);
});

// --- loose matches: the same problem seen from another surface -------------------------------------

const spec = (o) => ({ check: 'spec-mismatch', entity: 'Spanish A2 class size', deadline: null, confidence: 0.85, impact: 2, owner: 'Alex Rowan', why: 'x', draft: null, ...o });
const q = (quote, source = '3-site.txt') => ({ source, quote });
const A = spec({
  title: 'Course page says at most 8 students per class; homepage says up to 10 students in every group',
  values: ['At most 8 students per class', '~8 students', 'up to 10 students in every group with one teacher'],
  evidence: [
    q('At most 8 students per class'),
    q('How big are the classes? At most 8 students per class, so everyone gets time to speak.'),
    q('up to 10 students in every group with one teacher', '1-site.txt'),
    q('Same course page\'s Class facts and FAQ still say "at most 8 students" (catalogue copy)', 'facts.md'),
  ],
});
const B = spec({
  title: 'Course page still says at most 8 students per class, but its own room notes and the facts sheet say up to 10 students',
  values: ['At most 8 students per class', 'up to 10 students'],
  evidence: [
    q('At most 8 students per class'),
    q('Room 2: "6 × 4 m, seats up to 10 on chairs" (Sam, 3 May; course page, home, rooms)', 'facts.md'),
  ],
});

test('replay of a two-surface pair: the second surface is a repeat, not a new finding', () => {
  assert.equal(findingId(A), 'N-c9625c');
  assert.equal(contentHash(A), 'cdf6ebb06697b857');
  assert.equal(findingId(B), 'N-39d5d8');
  const ledger = { entries: {} };
  const first = applyFinding(ledger, A, meta('digest'), T0).entry;
  assert.equal(locateMatch(ledger, B, 'northwind').kind, 'quote');
  assert.equal(locate(ledger, B, 'northwind'), first, 'locate still returns the entry');
  const r = applyFinding(ledger, B, meta('digest'), later(0.3));
  assert.equal(r.action, 'repeat');
  assert.equal(r.match, 'quote');
  assert.equal(r.entry.id, 'N-c9625c');
  assert.equal(r.entry.repeats, 1);
  assert.equal(r.entry.reraised, 0);
  assert.equal(r.entry.lastSeen, later(0.3).toISOString());
  assert.equal(Object.keys(ledger.entries).length, 1);
  // The entry took the new quote, kept its own hash, and the original surface still reads as unchanged.
  assert.equal(r.entry.quotes.length, 4, 'the entry\'s own quotes are untouched');
  assert.equal(r.entry.looseQuotes.length, 1, 'the new quote is kept apart, for the quote match only');
  assert.equal(r.entry.contentHash, 'cdf6ebb06697b857');
  assert.equal(applyFinding(ledger, A, meta('digest'), later(1)).action, 'repeat');
  // A third surface that shares only the quote B brought still matches.
  const C = spec({ entity: 'Spanish A2 class size (docs page)', evidence: [q('Room 2: "6 × 4 m, seats up to 10 on chairs" (Sam, 3 May; course page, home, rooms)', 'facts.md'), q('A new line on the course page')] });
  assert.equal(applyFinding(ledger, C, meta('digest'), later(2)).entry.id, 'N-c9625c');
});

test('loose matches keep snooze, dismissed, fixed and tier escalation rules', () => {
  const run = (setup) => { const l = { entries: {} }; const e = applyFinding(l, A, meta('digest'), T0).entry; setup(l, e); return l; };
  const dismissed = run((l, e) => applyFeedback(l, e.id, 'ignore', {}, later(1)));
  assert.equal(applyFinding(dismissed, B, meta('immediate'), later(2)).action, 'repeat');
  const snoozed = run((l, e) => applyFeedback(l, e.id, 'snooze', { until: '2031-05-16' }, later(1)));
  assert.equal(applyFinding(snoozed, B, meta('digest'), later(2)).action, 'repeat');
  const ended = applyFinding(snoozed, B, meta('digest'), new Date('2031-05-16T01:00:00Z'));
  assert.equal(ended.action, 'reraise');
  assert.equal(ended.entry.status, 'digest');
  const fixed = run((l, e) => applyFeedback(l, e.id, 'fixed', {}, later(1)));
  assert.equal(applyFinding(fixed, B, meta('digest'), later(5)).action, 'repeat');
  assert.equal(applyFinding(fixed, B, meta('digest'), later(1 + 25)).action, 'reraise');
  const esc = run(() => {});
  assert.equal(applyFinding(esc, B, meta('digest'), later(1)).action, 'repeat');
  const r = applyFinding(esc, B, meta('immediate'), later(2));
  assert.equal(r.action, 'escalate');
  assert.equal(r.entry.tier, 'immediate');
  assert.equal(r.entry.contentHash, 'cdf6ebb06697b857', 'a loose escalation does not swap the entry\'s evidence');
});

test('loose matches need the same business and the same check, and a long enough shared quote', () => {
  const base = () => { const l = { entries: {} }; applyFinding(l, A, meta('digest'), T0); return l; };
  const ids = (l) => Object.keys(l.entries).length;
  // Different check: same entity and same quote, but another kind of problem.
  const led1 = base();
  assert.equal(applyFinding(led1, { ...B, check: 'price-mismatch' }, meta('digest'), later(1)).action, 'new');
  assert.equal(ids(led1), 2);
  // Different business.
  const led2 = base();
  assert.equal(applyFinding(led2, B, { ...meta('digest'), business: 'acme' }, later(1)).action, 'new');
  // Only a short quote in common (and an unrelated entity): too generic to merge.
  const short = spec({ entity: 'Reply time', values: ['2 days'], evidence: [q('about 8 students'), q('Replies within 2 days', 'facts.md')] });
  const l3 = { entries: {} };
  applyFinding(l3, spec({ entity: 'Headcount', values: ['8 students'], evidence: [q('about 8 students'), q('At most 8 students per class', 'facts.md')] }), meta('digest'), T0);
  assert.equal(locateMatch(l3, short, 'northwind'), null);
  assert.equal(applyFinding(l3, short, meta('digest'), later(1)).action, 'new');
  // 24 characters is still short, 25 counts.
  const mk = (s) => spec({ entity: 'first ' + s.length, values: [], evidence: [q(s), q('other ' + s.length, 'facts.md')] });
  const base24 = 'a'.repeat(24), base25 = 'a'.repeat(25);
  const l4 = { entries: {} };
  applyFinding(l4, spec({ entity: 'first', values: [], evidence: [q(base24), q(base25, 'facts.md')] }), meta('digest'), T0);
  assert.equal(locateMatch(l4, mk(base24), 'northwind'), null);
  assert.equal(locateMatch(l4, mk(base25), 'northwind').kind, 'quote');
  // Unrelated entity and no shared quote: nothing.
  assert.equal(locateMatch(base(), spec({ entity: 'Wi-Fi speed', values: ['x'], evidence: [q('one two three four five six seven eight'), q('nine ten', 'facts.md')] }), 'northwind'), null);
});

test('entity match: equal after normalising, or 80% alike by words; same check and business only', () => {
  const ev = (t) => [q(`unrelated quote text ${t} that is long enough`), q(`another quote ${t} long enough to count`, 'facts.md')];
  const entry = spec({ entity: 'Spanish A2 weekly class length', values: ['a'], evidence: ev('one') });
  const mkLedger = () => { const l = { entries: {} }; applyFinding(l, entry, meta('digest'), T0); return l; };
  const kind = (f, l = mkLedger(), b = 'northwind') => locateMatch(l, f, b)?.kind ?? null;
  assert.equal(kind(spec({ entity: '  SPANISH  A2 weekly CLASS length', values: ['b'], evidence: ev('two') })), 'entity');
  assert.equal(kind(spec({ entity: 'Spanish A2 weekly class length (evening)', values: ['b'], evidence: ev('two') })), 'entity', '5 of 6 words');
  assert.equal(kind(spec({ entity: 'Spanish A2 weekly', values: ['b'], evidence: ev('two') })), null, '3 of 5 words is 0.6');
  assert.equal(kind(spec({ entity: 'Spanish A2 weekly class length', check: 'price-mismatch', values: ['b'], evidence: ev('two') })), null);
  assert.equal(kind(spec({ entity: 'Spanish A2 weekly class length', values: ['b'], evidence: ev('two') }), mkLedger(), 'acme'), null);
  const r = applyFinding(mkLedger(), spec({ entity: 'spanish a2 weekly class length', values: ['b'], evidence: ev('two') }), meta('digest'), later(1));
  assert.equal(r.action, 'repeat');
  assert.equal(r.match, 'entity');
  assert.equal(r.entry.looseQuotes.length, 2);
});

test('exact key, equal hash and half-overlap matches keep reraising on changed evidence', () => {
  const l = { entries: {} };
  applyFinding(l, finding(), meta(), T0);
  const r = applyFinding(l, changedEvidence(), meta(), later(2));
  assert.equal(r.action, 'reraise');
  assert.equal(r.match, 'key');
  // Half overlap (3 of 4 quotes) with new words still reraises as before.
  const led2 = { entries: {} };
  const mk = (...qs) => finding({ entity: 'x' + qs.join(''), values: [], evidence: qs.map((quote, i) => ({ source: i ? 'facts.md' : '1-drive.txt', quote })) });
  applyFinding(led2, mk('quote aaa', 'quote bbb', 'quote ccc'), meta(), T0);
  const r2 = applyFinding(led2, mk('quote aaa', 'quote bbb', 'quote ddd'), meta(), later(1));
  assert.equal(r2.action, 'reraise');
  assert.equal(r2.match, 'overlap');
});

test('quotes accumulate to a cap of 20, newest kept', () => {
  const l = { entries: {} };
  const long = (i) => `a long enough quote number ${i} for the shared rule`;
  const first = applyFinding(l, spec({ values: ['v'], evidence: [q(long(0)), q(long(1), 'facts.md')] }), meta('digest'), T0).entry;
  for (let i = 1; i <= 15; i++) {
    const f = spec({ values: ['w' + i], evidence: [q(long(0)), q(long(2 * i), 'facts.md'), q(long(2 * i + 1))] });
    assert.equal(applyFinding(l, f, meta('digest'), later(i)).entry.id, first.id);
  }
  assert.equal(first.looseQuotes.length, 20);
  assert.equal(first.quotes.length, 2);
});

test('a shared section heading alone does not merge two problems (quote match needs entity overlap)', () => {
  const heading = 'Section 4. Keeping your records';
  const dated = spec({ check: 'stale-content', entity: "Cookie Notice 'Last Reviewed' date", values: ['3 March 2031'], evidence: [q(heading), q('Last Reviewed: 3 March 2031', 'facts.md')] });
  const other = spec({ check: 'stale-content', entity: 'Facts sheet: cookie notice retention section', values: ['no section yet'], evidence: [q(heading), q('cookie notice has no retention section yet', 'facts.md')] });
  const l = { entries: {} };
  applyFinding(l, dated, meta('digest'), T0);
  assert.equal(locateMatch(l, other, 'northwind'), null);
  assert.equal(applyFinding(l, other, meta('digest'), later(1)).action, 'new');
  // The same quote with a related entity does merge.
  const related = { ...other, entity: "Cookie Notice 'Last Reviewed' date and retention section", values: ['x'] };
  const led2 = { entries: {} };
  applyFinding(led2, dated, meta('digest'), T0);
  assert.equal(locateMatch(led2, related, 'northwind').kind, 'quote');
});

test('absorbed quotes feed only the same-check quote match, never the hash or overlap matches', () => {
  const l = { entries: {} };
  applyFinding(l, A, meta('digest'), T0);
  applyFinding(l, B, meta('digest'), later(1)); // B's facts quote is absorbed into looseQuotes
  const entry = Object.values(l.entries)[0];
  assert.equal(entry.looseQuotes.length, 1);
  // Another check, another entity, but exactly B's quotes: the old design would overlap-match on the absorbed one.
  const D = { ...B, check: 'price-mismatch', entity: 'Something unrelated', values: ['x'], evidence: [q(B.evidence[1].quote, 'facts.md'), q('one more line entirely', 'facts.md')] };
  assert.equal(locateMatch(l, D, 'northwind'), null);
  // Only the entry's own quotes count for hash / overlap, so B alone (own quote 1 of 4 shared) is not an overlap match.
  assert.equal(locateMatch(l, { ...D, check: 'spec-mismatch', entity: 'Spanish A2 class size' }, 'northwind').kind, 'quote');
});

test('a loose match that brings a number or date the entry never had reraises; a known one is a repeat', () => {
  const cut = (o) => spec({ check: 'stale-content', entity: 'Autumn term fee payment deadline', ...o });
  const payLine = 'fees paid by 29 aug 2031 secure a place in the autumn term; later payments join a waiting list';
  const E1 = cut({ values: ['15 August', '29 August'], evidence: [q('pay by 15 august to hold your place in autumn term'), q(payLine, 'facts.md')] });
  const same = cut({ entity: 'Autumn Term payment deadline for fees', values: ['Pay by 15 August', 'payments by 29 August', '29 Aug 2031'], evidence: [q('pay by 15 august to hold your place in autumn term'), q('another line', 'facts.md')] });
  const moved = cut({ values: ['15 September', '29 Aug 2031'], evidence: [q('pay by 15 september to hold your place in autumn term'), q(payLine, 'facts.md')] });
  const l = { entries: {} };
  const first = applyFinding(l, E1, meta('digest'), T0).entry;
  const r1 = applyFinding(l, same, meta('digest'), later(1));
  assert.equal(r1.action, 'repeat', 'hedged and abbreviated forms of known values are not new');
  assert.equal(r1.match, 'quote');
  const r2 = applyFinding(l, moved, meta('digest'), later(2));
  assert.equal(r2.action, 'reraise');
  assert.equal(r2.match, 'quote');
  assert.equal(r2.entry, first);
  assert.equal(r2.entry.reraised, 1);
  assert.equal(r2.entry.contentHash, contentHash(E1), 'the entry keeps its own evidence');
  assert.equal(applyFinding(l, moved, meta('digest'), later(3)).action, 'repeat', 'now known, so quiet again');
  // Entity-kind matches get the same guard.
  const e2 = { entries: {} };
  const P = spec({ entity: 'Spanish A2 fee', values: ['€240'], evidence: [q('Fee is €240 for ten weeks of Spanish A2'), q('facts fee 240 euros', 'facts.md')] });
  applyFinding(e2, P, meta('digest'), T0);
  const P2 = spec({ entity: 'spanish a2 FEE', values: ['€260'], evidence: [q('Now €260 on the course page for Spanish A2')] });
  const rp = applyFinding(e2, P2, meta('digest'), later(1));
  assert.equal(rp.match, 'entity');
  assert.equal(rp.action, 'reraise');
});

test('novelValue: forms of a known value are known, other numbers are not', () => {
  const e = { values: ['30 October 2031', 'At most 8 students per class', '3 lessons of 90 minutes'], seenValues: [] };
  const nv = (...v) => novelValue(e, { values: v });
  assert.equal(nv('October 30, 2031'), false, 'word order and commas');
  assert.equal(nv('30th Oct 2031'), false, 'ordinal and month abbreviation');
  assert.equal(nv('~8 students'), false, 'hedge and subset');
  assert.equal(nv('about 8 students per class'), false);
  assert.equal(nv('8 students per term'), true, 'a different unit is a different value');
  assert.equal(nv('80 students'), true, '8 students is not 80 students');
  assert.equal(nv('31 October 2031'), true);
  assert.equal(nv('3 lessons of 90 minutes'), false);
  assert.equal(nv('3 lessons of 60 minutes'), true);
  assert.equal(nv('every term', 'no section yet'), false, 'prose values without a digit are never compared');
  assert.equal(nv(), false);
  // The same value spelt another way.
  const u = { values: ['8 students', '£1,299', '8am', '30 Sept'], seenValues: [] };
  for (const v of ['8students', '£1299', '8 am', '30 September', '30 Sep']) assert.equal(novelValue(u, { values: [v] }), false, v);
  assert.equal(novelValue(u, { values: ['£1,399'] }), true);
});

test('a novel value on a loose match still obeys dismissed, snoozed and fixed', () => {
  const E1 = spec({ values: ['8 students per class'], evidence: [q('At most 8 students per class, depending on the room'), q('facts line about class size', 'facts.md')] });
  const N = spec({ values: ['12 students per class'], evidence: [q('At most 8 students per class, depending on the room')] });
  const run = (setup) => { const l = { entries: {} }; const e = applyFinding(l, E1, meta('digest'), T0).entry; setup(l, e); return l; };
  assert.equal(applyFinding(run(() => {}), N, meta('digest'), later(1)).action, 'reraise');
  assert.equal(applyFinding(run((l, e) => applyFeedback(l, e.id, 'dismiss', {}, later(1))), N, meta('digest'), later(2)).action, 'repeat');
  assert.equal(applyFinding(run((l, e) => applyFeedback(l, e.id, 'snooze', { until: '2031-05-27' }, later(1))), N, meta('digest'), later(2)).action, 'repeat');
  assert.equal(applyFinding(run((l, e) => applyFeedback(l, e.id, 'fixed', {}, later(1))), N, meta('digest'), later(5)).action, 'repeat');
});
