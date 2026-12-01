import { join } from 'node:path';
import { readFileSync } from 'node:fs';
import { buildBundle } from './dots.mjs';
import { readText } from './util.mjs';

export function buildFixtureBundle(fixtureDir, destDir, config) {
  const fx = JSON.parse(readFileSync(join(fixtureDir, 'fixture.json'), 'utf8'));
  const now = new Date(fx.now);
  const business = fx.business;
  const surface = fx.surface ? config.surfaces.find((s) => s.id === fx.surface) : null;
  if (fx.surface && !surface) throw new Error(`fixture surface "${fx.surface}" is not in config.json`);
  const items = (fx.items || []).map((it, i) => ({
    id: it.id ?? `fixture-${i + 1}`, source: it.source, kind: it.kind ?? 'new', title: it.title, url: it.url ?? null,
    when: it.when ?? fx.now, owner: it.owner ?? null, text: readText(join(fixtureDir, it.file)), diff: it.diff ?? '',
  }));
  const factsText = fx.facts ? readText(join(fixtureDir, fx.facts)) : '';
  const kind = fx.kind || (surface ? (items.some((i) => i.source !== 'site') ? 'mixed' : 'wander') : 'feed');
  const bundle = buildBundle({
    dir: destDir, business, bot: config.businesses[business]?.bot ?? config.crossBusinessBot, kind, now, items,
    events: fx.events || [], factsText, factsRel: config.businesses[business]?.facts ?? '', surface, filter: config.filter,
  });
  const findingsFile = join(fixtureDir, 'findings.json');
  return { fx, now, bundle, dir: destDir, findingsText: readText(findingsFile, '') };
}
