// Checks the "at work" scene's timeline against the facts it plays, for Pion, Rust and Go
// (verify() in at-work-scene.mjs: five worktrees, no overlapping steps, the five-checkout build and the
// one-line incremental build played at their measured length, shared-cache reuse for Pion and none
// across Rust's separate target/ dirs). Used by site/run_e2e.sh.
//   node site/check_scene.mjs <dist>
import fs from 'fs';
import path from 'path';
import { pathToFileURL } from 'url';

const dist = path.resolve(process.argv[2] || '');
const { plan, verify } = await import(pathToFileURL(path.join(dist, 'at-work-scene.mjs')).href);
const html = fs.readFileSync(path.join(dist, 'index.html'), 'utf8');
const m = html.match(/<script type="application\/json" id="aw-data">([\s\S]*?)<\/script>/);
if (!m) { console.error('FAIL: no #aw-data in the page'); process.exit(1); }
const data = JSON.parse(m[1]);
const fails = [];
const ends = [];
for (const mode of ['pion', 'rust', 'go']) {
  const P = plan(data, mode);
  for (const bad of verify(data, P)) fails.push(`${mode}: ${bad}`);
  ends.push(`${mode} ${P.end.toFixed(1)} s`);
}
if (fails.length) {
  for (const f of fails) console.error(`FAIL: scene ${f}`);
  process.exit(1);
}
console.log(`PASS: at-work scene keeps its invariants (${ends.join(', ')})`);
