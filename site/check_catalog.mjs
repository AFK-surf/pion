// Compares the package catalog snapshot the site is built from (site/data/packages.json) with the
// registry's live catalog.json, and prints what differs. Needs the network, so it is not part of the
// required checks: run it by hand or on a schedule.
//   node site/check_catalog.mjs           report, exit 1 when the snapshot is out of date
//   node site/check_catalog.mjs --write   refresh the snapshot (with the registry's current commit)
import fs from 'fs';
import path from 'path';
import { execFileSync } from 'child_process';
import { fileURLToPath } from 'url';

const here = path.dirname(fileURLToPath(import.meta.url));
const file = path.join(here, 'data/packages.json');
const snap = JSON.parse(fs.readFileSync(file, 'utf8'));
const res = await fetch(snap.source);
if (!res.ok) { console.error(`FAIL: ${snap.source}: HTTP ${res.status}`); process.exit(2); }
const live = await res.json();
const key = (p) => `${p.name} ${p.category} ${p.version}`;
const a = new Set(snap.catalog.packages.map(key)), b = new Set(live.packages.map(key));
const gone = [...a].filter((k) => !b.has(k)), added = [...b].filter((k) => !a.has(k));
if (!gone.length && !added.length && JSON.stringify(live) === JSON.stringify(snap.catalog)) {
  console.log(`PASS: the snapshot (${snap.commit.slice(0, 8)}) matches the live catalog: ${live.package_count} packages`);
  process.exit(0);
}
for (const k of gone) console.log(`- ${k}`);
for (const k of added) console.log(`+ ${k}`);
if (!gone.length && !added.length) console.log('names, categories and versions are the same; other catalog fields differ');
if (process.argv.includes('--write')) {
  const commit = execFileSync('git', ['ls-remote', live.registry, 'refs/heads/main'], { encoding: 'utf8' }).split(/\s/)[0];
  fs.writeFileSync(file, JSON.stringify({ ...snap, commit, fetched_at: new Date().toISOString().replace(/\.\d+Z$/, 'Z'), catalog: live }, null, 1) + '\n');
  console.log(`wrote ${path.relative(process.cwd(), file)} at ${commit.slice(0, 8)}: ${live.package_count} packages`);
  process.exit(0);
}
console.error(`FAIL: the snapshot (${snap.commit.slice(0, 8)}, ${snap.catalog.package_count} packages) is out of date: live has ${live.package_count}; run node site/check_catalog.mjs --write`);
process.exit(1);
