import { join } from 'node:path';
import { evaluate } from './filter.mjs';
import { loadLedger, applyFinding, updateLedger } from './ledger.mjs';
import { deliver } from './deliver.mjs';
import { appendLocked, readJson, clean } from './util.mjs';

export function loadBundle(dir) {
  const b = readJson(join(dir, 'bundle.json'), null);
  if (!b) throw new Error(`no bundle.json in ${dir}`);
  b.dir = dir;
  return b;
}

// routeFindings({ findings, bundleDir, paths, now, filter, dryRun, send, quiet, away, zone })
// → { decisions, counts, delivery, bundle }
// decision: { status: raised|repeat|dropped, action?, id?, tier?, score?, urgency?, title, reason?, finding? }
export async function routeFindings({ findings, bundleDir, paths, now, filter, dryRun = false, send = null, quiet = false, away = false, zone }) {
  const bundle = loadBundle(bundleDir);
  const evaluated = evaluate(findings, { bundleDir, now, filter });
  const decisions = [];

  const apply = (ledger) => {
    for (const ev of evaluated) {
      if (!ev.ok) {
        decisions.push({ status: 'dropped', reason: ev.reason, title: clean(ev.raw?.title ?? '(untitled)', 120) });
        continue;
      }
      const { action, entry } = applyFinding(ledger, ev.finding, { business: bundle.business, tier: ev.tier, title: ev.finding.title }, now, { fixedGraceHours: filter.fixedGraceHours });
      decisions.push({
        status: action === 'repeat' ? 'repeat' : 'raised', action, id: entry.id, tier: ev.tier, score: ev.score, urgency: ev.urgency,
        title: ev.finding.title, finding: ev.finding,
      });
    }
  };

  if (dryRun) {
    apply(structuredClone(loadLedger(paths)));
  } else {
    updateLedger(paths, apply);
    for (const d of decisions) {
      if (d.status === 'dropped') appendLocked(paths.dropped, JSON.stringify({ at: now.toISOString(), business: bundle.business, bundle: bundle.id, reason: d.reason, title: d.title }));
    }
  }

  const raised = decisions.filter((d) => d.status === 'raised');
  const counts = { immediate: 0, digest: 0, queue: 0, dropped: 0, repeat: 0 };
  for (const d of decisions) {
    if (d.status === 'raised') counts[d.tier]++;
    else counts[d.status]++;
  }
  const delivery = dryRun || !raised.length ? null : await deliver({ decisions: raised, bundle, paths, now, send, quiet, away, zone, filter });
  return { decisions, counts, delivery, bundle };
}

export function describeDecision(d) {
  if (d.status === 'dropped') return `DROPPED   ${d.title} — ${d.reason}`;
  const num = `score ${d.score.toFixed(2)} (urgency ${d.urgency}, confidence ${d.finding.confidence}, impact ${d.finding.impact})`;
  if (d.status === 'repeat') return `REPEAT    ${d.id} ${d.title} — suppressed by the ledger; ${num}`;
  const tag = d.action === 'new' ? '' : ` [${d.action}]`;
  return `${d.tier.toUpperCase().padEnd(10)}${d.id}${tag} ${d.title} — ${num}`;
}
