#!/usr/bin/env node
// The noticer : joins the dots across Drive, calendar, email, the live sites and deploys so
// that a stale launch deck or a homepage that contradicts the product page reaches the owner (via the
// lead bot) before it bites, and little else does.
//
//   pass [--dry-run]            heartbeat entry: change feed + wandering check -> bundles -> detached readers
//   read <bundleDir>            run the read-only reader for a bundle, then filter + ledger + delivery
//   filter <bundleDir> [--findings FILE] [--now ISO] [--apply | --state DIR]   (dry run unless --apply or --state)
//   feedback <id> useful|ignore|snooze|fixed|dismiss [--until YYYY-MM-DD]
//   stats [--days 7]
//   replay <fixtureDir> [--live] [--again] [--keep]
//   wander [--surface ID] [--live] [--dry-run] [--real-ledger]
//
// The pass itself is model-free. Reader runs are Opus with only Read/Grep/Glob. Nothing is ever
// sent to anyone but the lead bot, and drafts for other people stay text in a code block.
import { mkdirSync, mkdtempSync, openSync, writeFileSync, rmSync, existsSync, statSync, unlinkSync } from 'node:fs';
import { spawn, spawnSync } from 'node:child_process';
import { tmpdir } from 'node:os';
import { join, resolve, isAbsolute } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import {
  loadConfig, statePaths, readJson, writeJsonAtomic, appendLocked, pruneJsonl, readText, listDir, seededRng,
  stamp, DAY, tz, ROOT, quietNow, awayNow,
} from './util.mjs';
import {
  buildBundle, bundleDirFor, loadPending, mergePending, addPending, removePending, requeueItems, takeBatch, pruneBundles, bundlesToday, itemKey,
} from './dots.mjs';
import { loadBundle, routeFindings, describeDecision } from './route.mjs';
import { parseReply } from './filter.mjs';
import { loadLedger, applyFeedback, updateLedger, hitRates } from './ledger.mjs';
import { makeSender } from './deliver.mjs';
import { runReader, pinguSendPath, readOnlySupport, accountsExhausted } from './reader.mjs';
import { pickSurfaces, businessesWithEventSoon, fetchSurface, unchangedRecently, daysSince, readFacts } from './wander.mjs';
import { buildFixtureBundle } from './replay.mjs';

const SELF = fileURLToPath(import.meta.url);
const oneLine = (s, n = 160) => { const t = String(s ?? '').replace(/\s+/g, ' ').trim(); return t.length > n ? t.slice(0, n - 1) + '…' : t; };
const err = (msg) => process.stderr.write(msg.endsWith('\n') ? msg : msg + '\n');

function parseArgs(argv, valueFlags = []) {
  const flags = {}, rest = [];
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (a.startsWith('--')) {
      const name = a.slice(2);
      if (valueFlags.includes(name)) flags[name] = argv[++i];
      else flags[name] = true;
    } else rest.push(a);
  }
  return { flags, rest };
}

function nowFrom(flag) {
  const v = flag || process.env.NOTICE_NOW;
  const d = v ? new Date(v) : new Date();
  if (Number.isNaN(d.getTime())) throw new Error(`bad time "${v}"`);
  return d;
}

// An item with neither text nor diff (a Sheets edit, a PDF without pdftotext, an over-budget download)
// is context only: it rides along in a bundle something else triggered but never starts a reader.
const triggers = (it) => Boolean((it.text && it.text.trim()) || (it.diff && it.diff.trim()));

const bizOf = (config, b) => (config.businesses[b] ? b : 'personal');

function withTimeout(promise, ms, what) {
  let t;
  return Promise.race([promise, new Promise((_, rej) => { t = setTimeout(() => rej(new Error(`${what} timed out after ${ms / 1000} s`)), ms); })]).finally(() => clearTimeout(t));
}

async function loadFeedModule() {
  const spec = process.env.NOTICE_FEED_MODULE || './feed.mjs';
  const url = isAbsolute(spec) ? pathToFileURL(spec).href : new URL(spec, import.meta.url).href;
  return import(url);
}

// --- per-business reader lock -----------------------------------------------------------------

function lockFile(paths, biz) { return join(paths.dir, `reading-${biz}.lock`); }

function lockActive(paths, biz, config) {
  try {
    const age = Date.now() - statSync(lockFile(paths, biz)).mtimeMs;
    return age < config.filter.lockStaleMin * 60_000;
  } catch { return false; }
}

function takeLock(paths, biz, config) {
  const f = lockFile(paths, biz);
  mkdirSync(paths.dir, { recursive: true });
  for (let i = 0; i < 2; i++) {
    try { writeFileSync(f, JSON.stringify({ pid: process.pid, at: new Date().toISOString() }), { flag: 'wx' }); return true; } catch (e) {
      if (e.code !== 'EEXIST') throw e;
      if (lockActive(paths, biz, config)) return false;
      try { unlinkSync(f); } catch { /* raced */ }
    }
  }
  return false;
}

function dropLock(paths, biz) { try { unlinkSync(lockFile(paths, biz)); } catch { /* gone */ } }

// --- starting a detached reader ----------------------------------------------------------------

// Under a systemd oneshot service (the heartbeat) children are killed when the service ends, so a
// plain detached child would die with the pass. systemd-run --user puts the reader in its own unit;
// it is run synchronously (it returns as soon as the unit is queued) so a refusal is seen and the
// caller can requeue the items. Returns true when the reader was started.
function spawnReader(paths, bundleDir, bundleId) {
  mkdirSync(paths.logs, { recursive: true });
  const out = openSync(join(paths.logs, `${bundleId}.log`), 'a');
  const underSystemd = process.env.INVOCATION_ID && !process.env.NOTICE_NO_SYSTEMD && spawnSync('systemd-run', ['--version'], { stdio: 'ignore' }).status === 0;
  if (underSystemd) {
    const keep = ['NOTICE_STATE', 'NOTICE_ROOT', 'NOTICE_QUIET', 'NOTICE_AWAY', 'PINGU_AWAY_FILE', 'PINGU_TZ', 'QUIET_FROM', 'QUIET_TO', 'PINGU_SEND', 'NOTICE_CONFIG', 'NOTICE_DATA_DIR', 'PINGU_GWS_RUNNER', 'PINGU_DATA_DIR', 'PINGU_CREW_DIR', 'PINGU_URL', 'PATH', 'HOME'];
    const setenv = keep.filter((k) => process.env[k] !== undefined).map((k) => `--setenv=${k}=${process.env[k]}`);
    const r = spawnSync('systemd-run', ['--user', '--collect', '--quiet', `--unit=notice-read-${bundleId}`, `--working-directory=${ROOT}`, ...setenv, process.execPath, SELF, 'read', bundleDir], { stdio: ['ignore', out, out], timeout: 15_000 });
    if (r.status !== 0) err(`notice pass: systemd-run failed (status ${r.status}${r.error ? `, ${r.error.message}` : ''}); see ${join(paths.logs, `${bundleId}.log`)}`);
    return r.status === 0;
  }
  const child = spawn(process.execPath, [SELF, 'read', bundleDir], { detached: true, stdio: ['ignore', out, out], env: process.env });
  child.on('error', () => {});
  child.unref();
  return Boolean(child.pid);
}

// Put a bundle's items (and a wander surface's previous state) back after a reader that did not finish.
// countAttempt: the reader really ran and failed (a lock-busy or failed start does not count).
// infra: it ran and failed like an outage (free, but requeueItems counts these towards a backstop).
function requeueBundle(paths, dir, bundle, config, now, { countAttempt, infra = false }) {
  const F = config.filter;
  const items = readJson(join(dir, 'requeue.json'), []);
  if (items.length) requeueItems(paths, bundle.business, items, { cap: F.pendingCap, now, countAttempt, infra, maxAttempts: F.attemptsBeforeQueue });
  if (bundle.surface) {
    const st = readJson(paths.wander, {});
    if (bundle.surface.prev) st[bundle.surface.id] = bundle.surface.prev; else delete st[bundle.surface.id];
    writeJsonAtomic(paths.wander, st);
  }
}

// Bundles whose reader never reported (killed, power loss, systemd-run lost): older than the reader
// timeout plus 5 minutes with no runs.jsonl record. Their items go back, counted as a failed attempt.
function sweepStale(paths, config, now) {
  const F = config.filter;
  const done = new Set(readText(paths.runs).split('\n').filter(Boolean).map((l) => { try { return JSON.parse(l).bundle; } catch { return null; } }));
  let n = 0;
  for (const name of listDir(paths.bundles)) {
    const dir = join(paths.bundles, name);
    const bundle = readJson(join(dir, 'bundle.json'), null);
    if (!bundle || done.has(bundle.id) || existsSync(join(dir, '.swept'))) continue;
    if (now.getTime() - new Date(bundle.created).getTime() < (F.readerTimeoutMin + 5) * 60_000) continue;
    writeFileSync(join(dir, '.swept'), now.toISOString());
    requeueBundle(paths, dir, bundle, config, now, { countAttempt: true });
    appendLocked(paths.runs, JSON.stringify({ at: now.toISOString(), business: bundle.business, bundle: bundle.id, ok: false, ms: 0, error: 'reader never reported (swept)', findings: 0, kept: 0, routed: null }));
    err(`notice pass: swept stale bundle ${bundle.id}; its items went back to pending`);
    n++;
  }
  return n;
}

// Old logs, runs and dropped records.
function pruneState(paths, now, F) {
  pruneJsonl(paths.runs, now, { days: F.logKeepDays, lines: F.jsonlKeepLines });
  pruneJsonl(paths.dropped, now, { days: F.logKeepDays, lines: F.jsonlKeepLines });
  const archive = join(paths.dir, 'outbox-archive');
  for (const f of listDir(archive)) {
    try { if (now.getTime() - statSync(join(archive, f)).mtimeMs > 14 * DAY) rmSync(join(archive, f), { recursive: true, force: true }); } catch { /* raced */ }
  }
  for (const f of listDir(paths.logs)) {
    try { if (now.getTime() - statSync(join(paths.logs, f)).mtimeMs > F.logKeepDays * DAY) unlinkSync(join(paths.logs, f)); } catch { /* raced */ }
  }
}


// --- pass --------------------------------------------------------------------------------------

async function cmdPass({ dryRun }) {
  const watchdog = setTimeout(() => { err('notice pass: still running after 90 s, giving up'); process.exit(0); }, 90_000);
  watchdog.unref();
  const now = nowFrom();
  const config = loadConfig();
  const F = config.filter;
  const paths = statePaths();
  const quiet = process.env.NOTICE_QUIET === '1';
  const lines = [];

  // 0. Readers that never reported go back to pending (a failed attempt each).
  if (!dryRun) sweepStale(paths, config, now);

  // 1. The change feed.
  let feed = { items: [], events: [], errors: [] };
  try {
    const mod = await loadFeedModule();
    const got = await withTimeout(mod.collectFeed({ config, stateDir: paths.feed, now, dryRun, log: (m) => err(`feed: ${m}`) }), 70_000, 'collectFeed');
    feed = { items: got?.items ?? [], events: got?.events ?? [], errors: got?.errors ?? [] };
  } catch (e) {
    err(`notice pass: change feed unavailable: ${e.message}`);
  }
  for (const m of feed.errors) err(`feed error: ${m}`);

  // 2. Merge new items into each business's pending list (survives until a reader has them).
  const incomingBy = {};
  for (const it of feed.items) (incomingBy[bizOf(config, it.business)] ||= []).push({ ...it, business: bizOf(config, it.business) });
  const pending = {};
  let shown = 0, more = 0;
  for (const biz of Object.keys(config.businesses)) {
    const existing = loadPending(paths, biz);
    const incoming = incomingBy[biz] || [];
    const had = new Set(existing.map(itemKey));
    const fresh = incoming.filter((it) => !had.has(itemKey(it)));
    const merged = dryRun ? mergePending(existing, incoming, F.pendingCap) : addPending(paths, biz, incoming, F.pendingCap);
    if (merged.dropped) err(`notice pass: ${biz} pending list over ${F.pendingCap}; dropped the ${merged.dropped} oldest`);
    pending[biz] = merged.items;
    for (const it of fresh.filter(triggers)) { if (shown < 10) { lines.push(`NOTICE feed ${biz}: ${oneLine(it.title)}`); shown++; } else more++; }
  }
  if (more) lines.push(`NOTICE feed: (+${more} more new items)`);

  // 3. Wandering check: pick the stalest, most important surface and fetch it.
  const wanderState = readJson(paths.wander, {});
  const wanderCands = [];
  const todayBundles = bundlesToday(paths, now, tz());
  const wanderToday = todayBundles.filter((b) => b.kind !== 'feed').length;
  const room = Math.min(F.wanderPerPass, F.wanderRunsPerDay - wanderToday);
  if (!quiet && room > 0) {
    const rng = process.env.NOTICE_SEED ? seededRng(Number(process.env.NOTICE_SEED)) : Math.random;
    const marks = new Set(feed.items.flatMap((i) => i.marks || []));
    const picks = pickSurfaces({ surfaces: config.surfaces, state: wanderState, config, now, marks, soon: businessesWithEventSoon(feed.events, now), rng, n: room });
    for (const p of picks) {
      const res = await fetchSurface({ surface: p.surface, config, events: feed.events, now });
      const prev = wanderState[p.surface.id] ?? null;
      if (res.skip || unchangedRecently(prev, res.hash, now, config)) {
        if (!dryRun) wanderState[p.surface.id] = { ...(prev || {}), lastChecked: now.toISOString() };
        if (res.skip) err(`notice pass: wander ${p.surface.id} skipped: ${res.skip}`);
        continue;
      }
      wanderCands.push({ ...p, res, prev });
    }
    if (!dryRun) writeJsonAtomic(paths.wander, wanderState);
  }

  // 4. Choose at most maxBundlesPerPass bundles: feed businesses first (by weight, then count),
  //    a wander surface joins its business's feed bundle ("mixed") or stands alone.
  const feedRunsToday = {};
  for (const b of todayBundles) if (b.kind !== 'wander') feedRunsToday[b.business] = (feedRunsToday[b.business] || 0) + 1;
  const plan = [];
  const feedBiz = Object.keys(config.businesses)
    .filter((b) => pending[b].some(triggers) && (feedRunsToday[b] || 0) < F.feedRunsPerDayPerBusiness)
    .sort((a, b) => config.businesses[b].weight - config.businesses[a].weight || pending[b].length - pending[a].length);
  for (const biz of feedBiz) plan.push({ business: biz, items: takeBatch(pending[biz], F.maxItemsPerBundle, triggers), wander: wanderCands.find((c) => c.surface.business === biz) || null });
  for (const c of wanderCands) if (!plan.some((p) => p.business === c.surface.business)) plan.push({ business: c.surface.business, items: [], wander: c });
  const chosen = [];
  for (const p of plan) {
    if (chosen.length >= F.maxBundlesPerPass) break;
    if (chosen.some((c) => c.business === p.business)) continue;
    if (lockActive(paths, p.business, config)) { err(`notice pass: ${p.business} reader still running; leaving its items pending`); continue; }
    chosen.push(p);
  }

  // 5. Build each bundle and start its reader (dry run: only say so). A server without read-only runs would
  //    give the reader every tool, so no bundles are built and no caps are used until it is upgraded.
  let paused = false;
  if (!dryRun && chosen.length) {
    const support = await readOnlySupport();
    if (!support.ok) {
      paused = true;
      lines.push(`NOTICE readers paused: server ${support.version ?? 'unreachable'} has no read-only runs`);
    }
  }
  for (const p of paused ? [] : chosen) {
    // Every account this business's bot may use is cooling: a reader would fail at once. Leave the items in
    // pending and the wander state alone (nothing built yet), and try again on the next pass.
    if (!dryRun && accountsExhausted(config.businesses[p.business].bot, now)) {
      lines.push(`NOTICE reader not started: ${p.business} (every Claude account for ${config.businesses[p.business].bot} is cooling down; items stay pending)`);
      continue;
    }
    const kind = p.wander && p.items.length ? 'mixed' : p.wander ? 'wander' : 'feed';
    if (p.wander) lines.push(`NOTICE wander ${p.wander.surface.id} (${p.wander.days == null ? 'never checked' : `${Math.round(p.wander.days)} d since last check`})`);
    if (dryRun) { lines.push(`NOTICE reader would start: ${p.business} (${kind}, ${p.items.length} item${p.items.length === 1 ? '' : 's'})`); continue; }
    const items = [...p.items, ...(p.wander?.res.items ?? [])];
    const dir = bundleDirFor(paths, now, p.business);
    const bundle = buildBundle({
      dir, business: p.business, bot: config.businesses[p.business].bot, kind, now, items,
      events: feed.events.filter((e) => e.business === p.business),
      factsText: p.wander?.res.factsText ?? readFacts(config, p.business).text, factsRel: config.businesses[p.business].facts,
      surface: p.wander ? { ...p.wander.surface, prev: p.wander.prev } : null, filter: F,
    });
    if (p.items.length) {
      writeJsonAtomic(join(dir, 'requeue.json'), p.items);
      removePending(paths, p.business, p.items);
    }
    if (p.wander) {
      wanderState[p.wander.surface.id] = { ...(wanderState[p.wander.surface.id] || {}), lastChecked: now.toISOString(), lastDeepChecked: now.toISOString(), hash: p.wander.res.hash };
      writeJsonAtomic(paths.wander, wanderState);
    }
    if (spawnReader(paths, dir, bundle.id)) {
      lines.push(`NOTICE reader started: ${p.business} (bundle ${dir})`);
    } else {
      requeueBundle(paths, dir, bundle, config, now, { countAttempt: false });
      appendLocked(paths.runs, JSON.stringify({ at: now.toISOString(), business: p.business, bundle: bundle.id, ok: false, ms: 0, error: 'reader failed to start', findings: 0, kept: 0, routed: null }));
      lines.push(`NOTICE reader FAILED to start: ${p.business} (items back in pending)`);
    }
  }
  if (!dryRun) { pruneBundles(paths, now, F.bundleKeepDays); pruneState(paths, now, F); }

  if (lines.length) console.log(lines.join('\n'));
}

// --- read --------------------------------------------------------------------------------------

async function cmdRead(bundleDir) {
  if (!bundleDir) throw new Error('usage: read <bundleDir>');
  const dir = resolve(bundleDir);
  const config = loadConfig(), F = config.filter, paths = statePaths();
  const bundle = loadBundle(dir);
  const now = new Date();
  const record = (extra) => appendLocked(paths.runs, JSON.stringify({ at: new Date().toISOString(), business: bundle.business, bundle: bundle.id, ...extra }));
  const requeue = (countAttempt = true, infra = false) => requeueBundle(paths, dir, bundle, config, now, { countAttempt, infra });
  if (!takeLock(paths, bundle.business, config)) {
    err(`read: ${bundle.business} already has a reader running`);
    requeue(false);
    record({ ok: false, ms: 0, error: 'busy', findings: 0, kept: 0, routed: null });
    return;
  }
  try {
    const r = await runReader({ bundle, dir, filter: F });
    // outage (every account confirmed out) is free and not counted by the backstop; infra is free but counted.
    if (!r.ok) { requeue(r.kind === 'unusable' || r.kind === 'timeout', r.kind === 'infra' && r.ran !== false); record({ ok: false, ms: r.ms, kind: r.kind, error: r.error, findings: 0, kept: 0, routed: null }); return; }
    const parsed = parseReply(r.reply);
    if (parsed.error) { requeue(true); record({ ok: false, ms: r.ms, kind: 'unusable', error: parsed.error, findings: 0, kept: 0, routed: null }); return; }
    const res = await routeFindings({
      findings: parsed.findings, bundleDir: dir, paths, now: new Date(), filter: F,
      send: makeSender({ pinguSend: pinguSendPath(), bot: config.crossBusinessBot }),
      // Quiet hours and away mode are checked again at send time: the reader can run for 25 minutes.
      quiet: () => quietNow(new Date()), away: () => awayNow(), zone: tz(),
    });
    for (const d of res.decisions) console.log(describeDecision(d));
    const c = res.counts;
    record({ ok: true, ms: r.ms, findings: parsed.findings.length, kept: c.immediate + c.digest + c.queue + c.repeat, routed: c });
  } catch (e) {
    requeue();
    record({ ok: false, ms: 0, error: String(e.message ?? e), findings: 0, kept: 0, routed: null });
    throw e;
  } finally {
    dropLock(paths, bundle.business);
  }
}

// --- filter / replay / wander ------------------------------------------------------------------

function printOutcome(res, { showMessage = true } = {}) {
  for (const d of res.decisions) console.log(describeDecision(d));
  const del = res.delivery;
  if (!del) return;
  if (del.message && showMessage) {
    console.log(`\n--- message to the lead bot (title: ${del.title}${del.sent ? ', sent' : ''}) ---\n${del.message}--- end of message ---`);
  }
  if (del.digest) console.log(`(${del.digest} finding${del.digest === 1 ? '' : 's'} added to the daily digest)`);
  if (del.queue) console.log(`(${del.queue} finding${del.queue === 1 ? '' : 's'} added to the business queue)`);
}

async function cmdFilter(bundleDir, flags) {
  if (!bundleDir) throw new Error('usage: filter <bundleDir> [--findings FILE] [--now ISO] [--apply | --state DIR]');
  // A dry run unless told otherwise: --apply writes the real ledger, outbox, digest and queue files;
  // --state DIR writes them under DIR (a scratch copy). Nothing is ever sent from here.
  const apply = Boolean(flags.apply || flags.state);
  const dir = resolve(bundleDir), config = loadConfig(), paths = statePaths(flags.state ? resolve(flags.state) : undefined);
  const file = flags.findings ? resolve(flags.findings) : existsSync(join(dir, 'reply.txt')) ? join(dir, 'reply.txt') : join(dir, 'findings.json');
  const parsed = parseReply(readText(file));
  if (parsed.error) throw new Error(`${file}: ${parsed.error}`);
  const res = await routeFindings({ findings: parsed.findings, bundleDir: dir, paths, now: nowFrom(flags.now), filter: config.filter, dryRun: !apply, zone: tz() });
  printOutcome(res);
  return res;
}

async function liveFindings({ bundle, dir, config }) {
  const r = await runReader({ bundle, dir, filter: config.filter });
  if (!r.ok) throw new Error(`reader failed: ${r.error}`);
  const parsed = parseReply(r.reply);
  if (parsed.error) throw new Error(`reader reply: ${parsed.error}\n${r.reply.slice(0, 500)}`);
  return parsed.findings;
}

async function cmdReplay(fixtureDir, flags) {
  if (!fixtureDir) throw new Error('usage: replay <fixtureDir> [--live] [--again] [--keep]');
  const config = loadConfig();
  const tmp = mkdtempSync(join(tmpdir(), 'notice-replay-'));
  try {
    const paths = statePaths(tmp);
    const built = buildFixtureBundle(resolve(fixtureDir), join(paths.bundles, 'replay'), config);
    const { bundle } = built;
    console.log(`Replay of ${fixtureDir}: ${bundle.business} (${bundle.kind}), now ${built.now.toISOString()}`);
    console.log(`Bundle: ${built.dir} (${bundle.items.length} item${bundle.items.length === 1 ? '' : 's'}, ${bundle.events} event${bundle.events === 1 ? '' : 's'})`);
    const findings = flags.live ? await liveFindings({ bundle, dir: built.dir, config }) : (() => {
      const p = parseReply(built.findingsText);
      if (p.error) throw new Error(`findings.json: ${p.error}`);
      return p.findings;
    })();
    console.log(`Reader findings: ${findings.length}${flags.live ? ' (live reader)' : ' (recorded in findings.json)'}\n`);
    const common = { findings, bundleDir: built.dir, paths, now: built.now, filter: config.filter, send: null, quiet: false, away: false, zone: tz() };
    printOutcome(await routeFindings(common));
    for (const [label, file] of [['daily digest file', paths.digest], ['queue lines for the heartbeat', paths.queuePending]]) {
      const t = readText(file).trim();
      if (t) console.log(`\n--- ${label} ---\n${t}`);
    }
    if (flags.again) { console.log('\n== second run, same findings, same ledger =='); printOutcome(await routeFindings(common)); }
    if (flags.keep) console.log(`\n(temp state kept in ${tmp})`);
  } finally {
    if (!flags.keep) rmSync(tmp, { recursive: true, force: true });
  }
}

async function cmdWander(flags) {
  const config = loadConfig(), F = config.filter;
  const real = statePaths();
  const now = nowFrom();
  let events = [];
  try {
    const mod = await loadFeedModule();
    const got = await withTimeout(mod.collectFeed({ config, stateDir: join(tmpdir(), 'notice-wander-feed'), now, dryRun: true, log: () => {} }), 70_000, 'collectFeed');
    events = got?.events ?? [];
  } catch (e) { err(`wander: events unavailable (${e.message}); continuing without them`); }
  let pick;
  if (flags.surface) {
    const s = config.surfaces.find((x) => x.id === flags.surface);
    if (!s) throw new Error(`no surface "${flags.surface}" (have: ${config.surfaces.map((x) => x.id).join(', ')})`);
    pick = { surface: s, days: daysSince(readJson(real.wander, {})[s.id]?.lastChecked, now), score: null };
  } else {
    [pick] = pickSurfaces({ surfaces: config.surfaces, state: readJson(real.wander, {}), config, now, soon: businessesWithEventSoon(events, now), n: 1 });
    if (!pick) { console.log('No surface to check.'); return; }
  }
  const res = await fetchSurface({ surface: pick.surface, config, events, now });
  if (res.skip) { console.log(`Nothing to check on ${pick.surface.id}: ${res.skip}`); return; }
  const tmp = mkdtempSync(join(tmpdir(), 'notice-wander-'));
  const biz = pick.surface.business;
  const paths = flags['real-ledger'] ? real : statePaths(tmp);
  const dir = join(tmp, `${stamp(now)}-${biz}`);
  const bundle = buildBundle({
    dir, business: biz, bot: config.businesses[biz].bot, kind: 'wander', now, items: res.items, events: events.filter((e) => e.business === biz),
    factsText: res.factsText, factsRel: config.businesses[biz].facts, surface: pick.surface, filter: F,
  });
  console.log(`Wander check: ${pick.surface.id} (${pick.surface.title}); ${pick.days == null ? 'never checked' : `${Math.round(pick.days)} d since last check`}; content hash ${res.hash || '(none)'}`);
  console.log(`Bundle: ${dir}  bot: ${bundle.bot}  kind: ${bundle.kind}`);
  let total = 0;
  for (const f of ['prompt.md', 'bundle.json', 'facts.md', 'events.txt', ...bundle.items.map((i) => i.file)]) {
    const size = statSync(join(dir, f)).size; total += size;
    const it = bundle.items.find((i) => i.file === f);
    console.log(`  ${f.padEnd(34)} ${String(size).padStart(7)} bytes${it ? `  ${it.title}` : ''}`);
  }
  console.log(`  total ${total} bytes, ${bundle.events} calendar events in the next 7 days, facts: ${res.factsText.trim() ? res.factsText.length + ' chars' : '(no facts sheet yet)'}`);
  if (res.note) console.log(`  note: ${res.note}`);
  if (!flags.live) { console.log('(no model run; use --live for the read-only reader)'); if (!flags.keep) console.log(`(bundle is in ${tmp})`); return; }
  const findings = await liveFindings({ bundle, dir, config });
  console.log(`\nReader findings: ${findings.length}\n`);
  const out = await routeFindings({ findings, bundleDir: dir, paths, now, filter: F, send: null, zone: tz(), dryRun: false });
  printOutcome(out);
  if (flags['real-ledger']) {
    const st = readJson(real.wander, {});
    st[pick.surface.id] = { lastChecked: now.toISOString(), lastDeepChecked: now.toISOString(), hash: res.hash };
    writeJsonAtomic(real.wander, st);
  }
}

// --- feedback / stats --------------------------------------------------------------------------

function cmdFeedback(rest, flags) {
  const [id, verdict] = rest;
  if (!id || !verdict) throw new Error('usage: feedback <id> useful|ignore|snooze|fixed|dismiss [--until YYYY-MM-DD]');
  const paths = statePaths();
  const entry = updateLedger(paths, (ledger) => applyFeedback(ledger, id, verdict, { until: flags.until }, new Date()));
  if (!entry) throw new Error(`no finding ${id} in the ledger`);
  console.log(`${entry.id} "${entry.title}": ${verdict} recorded; status ${entry.status}${entry.snoozeUntil ? ` until ${entry.snoozeUntil.slice(0, 10)}` : ''}`);
}

function cmdStats(flags) {
  const days = Number(flags.days || 7);
  const paths = statePaths(), now = nowFrom();
  const since = new Date(now.getTime() - days * DAY);
  const ledger = loadLedger(paths);
  const entries = Object.values(ledger.entries);
  const recent = entries.filter((e) => new Date(e.firstSeen) >= since);
  const tiers = { immediate: 0, digest: 0, queue: 0 };
  for (const e of recent) tiers[e.tier] = (tiers[e.tier] || 0) + 1;
  console.log(`Noticer, last ${days} days (to ${now.toISOString().slice(0, 16)}Z)`);
  console.log(`Findings first seen: ${recent.length} (immediate ${tiers.immediate}, digest ${tiers.digest}, queue ${tiers.queue}); repeats suppressed: ${recent.reduce((n, e) => n + (e.repeats || 0), 0)}`);
  const runs = readText(paths.runs).split('\n').filter(Boolean).map((l) => { try { return JSON.parse(l); } catch { return null; } }).filter((r) => r && new Date(r.at) >= since);
  const perDay = {};
  for (const r of runs) { const d = r.at.slice(0, 10); perDay[d] = (perDay[d] || 0) + 1; }
  console.log(`Reader runs: ${runs.length} (${runs.filter((r) => !r.ok).length} failed); per day: ${Object.entries(perDay).sort().map(([d, n]) => `${d} ${n}`).join(', ') || 'none'}`);
  const dropped = readText(paths.dropped).split('\n').filter(Boolean).map((l) => { try { return JSON.parse(l); } catch { return null; } }).filter((r) => r && new Date(r.at) >= since);
  console.log(`Dropped by the filter: ${dropped.length}${dropped.length ? ' (' + Object.entries(dropped.reduce((m, r) => { const k = r.reason.split(':')[0]; m[k] = (m[k] || 0) + 1; return m; }, {})).map(([k, n]) => `${n} ${k}`).join(', ') + ')' : ''}`);
  const rates = hitRates(ledger, since);
  const checks = Object.keys(rates).sort();
  console.log('Hit rate per check type (useful / (useful + ignored)); per-check caps in config filter.checks:');
  if (!checks.length) console.log('  no feedback yet');
  for (const c of checks) {
    const r = rates[c];
    console.log(`  ${c.padEnd(16)} ${r.rate == null ? 'n/a' : `${Math.round(r.rate * 100)}%`}  (useful ${r.useful}, ignored ${r.ignored}, snoozed ${r.snoozed})`);
  }
}

// --- main --------------------------------------------------------------------------------------

async function main() {
  const [cmd, ...argv] = process.argv.slice(2);
  const { flags, rest } = parseArgs(argv, ['findings', 'now', 'until', 'days', 'surface', 'state']);
  switch (cmd) {
    case 'pass': return cmdPass({ dryRun: Boolean(flags['dry-run']) });
    case 'read': return cmdRead(rest[0]);
    case 'filter': return cmdFilter(rest[0], flags);
    case 'feedback': return cmdFeedback(rest, flags);
    case 'stats': return cmdStats(flags);
    case 'replay': return cmdReplay(rest[0], flags);
    case 'wander': return cmdWander(flags);
    default:
      console.error('usage: notice.mjs pass [--dry-run] | read <bundleDir> | filter <bundleDir> [--findings F] [--now ISO] [--apply | --state DIR] | feedback <id> <verdict> [--until D] | stats [--days N] | replay <fixtureDir> [--live] [--again] | wander [--surface ID] [--live] [--dry-run]');
      process.exit(2);
  }
}

main().then(() => process.exit(process.exitCode ?? 0)).catch((e) => { err(`notice: ${e.message ?? e}`); process.exit(1); });
