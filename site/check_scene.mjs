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
// The page ships the final timeline (site/src/agents.pion); site.mjs plays it with plan()'s timing.
// Every part on the page must sit where plan() puts it: same order, start, end and axis position,
// a built part as a segment with a width and the class of its kind, a reused part as a dot.
const { TASKS } = await import(pathToFileURL(path.join(dist, 'at-work-scene.mjs')).href);
const span = Math.ceil(Math.max(...['pion', 'rust', 'go'].map((m) => data.build[m].ms)) / 1000);
const pctOf = (sec) => Math.max(0, Math.min(100, (sec / span) * 100));
const partsOf = (inner) => [...inner.matchAll(/<span class="ar-tl-(seg|hit)([^"]*)" style="left:([\d.]+)%(?:;width:([\d.]+)%)?" data-s="([\d.]+)" data-e="([\d.]+)"/g)]
  .map((x) => ({ tag: x[1], cls: x[2].trim().split(/\s+/).filter(Boolean), left: +x[3], width: x[4] === undefined ? null : +x[4], s: +x[5], e: +x[6] }));
const near = (a, b, eps) => Math.abs(a - b) <= eps;
// The class a part must carry: a change is is-own; a shared part is is-dup with Cargo, is-once otherwise.
const kindCls = (mode, part) => (part === 'change' ? 'is-own' : mode === 'rust' ? 'is-dup' : 'is-once');
const rowCls = (part) => (part === 'runtime' ? 'is-rt' : part === 'packages' ? 'is-pk' : null);

function checkTimeline(page, { goRows = true } = {}) {
  const bad = [];
  let n = 0;
  const comparePart = (where, got, want, Tb, mode, inLane) => {
    if (!got) { bad.push(`${where}: missing on the page`); return; }
    n++;
    const s = (want.s - Tb) * 1000, e = (want.e - Tb) * 1000;
    if (want.kind === 'reused') {
      if (got.tag !== 'hit' || got.width !== null) bad.push(`${where}: a reused part is a dot with no width, the page has ${got.tag}${got.width === null ? '' : ' width ' + got.width + '%'}`);
      if (!got.cls.includes('is-on') || (inLane && !got.cls.includes(rowCls(want.part)))) bad.push(`${where}: dot classes ${got.cls.join(' ')}`);
    } else {
      if (got.tag !== 'seg' || got.width === null) bad.push(`${where}: a built part is a segment with a width, the page has ${got.tag}${got.width === null ? ' without width' : ''}`);
      const want1 = kindCls(mode, want.part);
      const others = ['is-own', 'is-dup', 'is-once'].filter((c) => c !== want1);
      if (!got.cls.includes(want1) || others.some((c) => got.cls.includes(c))) bad.push(`${where}: classes ${got.cls.join(' ')}, want ${want1}`);
      if (inLane && rowCls(want.part) && !got.cls.includes(rowCls(want.part))) bad.push(`${where}: classes ${got.cls.join(' ')}, want ${rowCls(want.part)}`);
    }
    if (!near(got.s, s, 0.002) || !near(got.e, e, 0.002)) bad.push(`${where}: page ${got.s}..${got.e} ms vs plan() ${s.toFixed(3)}..${e.toFixed(3)} ms`);
    if (!near(got.left, pctOf(want.s - Tb), 0.002) || (got.width !== null && !near(got.width, pctOf(want.e - want.s), 0.002))) bad.push(`${where}: drawn at the wrong place on the axis`);
  };
  for (const mode of ['pion', 'rust']) {
    const P = plan(data, mode);
    for (const [a, ag] of P.agents.entries()) {
      const lane = page.match(new RegExp(`<span class="ar-tl-name mono"[^>]*>wt-0${a + 1} <b>([^<]*)</b></span><span class="ar-tl-track"[^>]*data-mode="${mode}" data-wt="${a}">([\\s\\S]*?)</span><span class="ar-tl-val`));
      if (!lane) { bad.push(`${mode} worktree ${a + 1}: no lane on the page`); continue; }
      if (lane[1] !== TASKS[a].stem) bad.push(`${mode} worktree ${a + 1} is labeled ${lane[1]}, plan() says ${TASKS[a].stem}`);
      const got = partsOf(lane[2]);
      if (got.length !== ag.build.length) bad.push(`${mode} worktree ${a + 1}: ${got.length} parts on the page, plan() has ${ag.build.length}`);
      ag.build.forEach((b, k) => comparePart(`${mode} worktree ${a + 1} ${b.part}`, got[k], b, P.Tb, mode, true));
    }
  }
  if (goRows) {
    const P = plan(data, 'go');
    const lines = [...page.matchAll(/<span class="ar-go-line" data-wt="(\d)">([\s\S]*?)<\/span><\/span>(?=<span class="ar-go-line"|<\/span>)/g)];
    if (lines.length !== 5) bad.push(`go: ${lines.length} lines on the page, want 5`);
    for (const [a, ag] of P.agents.entries()) {
      const line = lines.find((x) => +x[1] === a);
      if (!line) continue;
      const got = partsOf(line[2] + '</span>');
      const want = ag.build.filter((b) => b.kind === 'built');
      if (got.length !== want.length) bad.push(`go worktree ${a + 1}: ${got.length} parts on the page, plan() builds ${want.length}`);
      want.forEach((b, k) => comparePart(`go worktree ${a + 1} ${b.part}`, got[k], b, P.Tb, 'go', false));
    }
  }
  if (n !== 37) bad.push(`checked ${n} parts, want 37 (15 Pion, 15 Rust, 7 Go builds)`);
  return { bad, n };
}

const { bad, n: partsChecked } = checkTimeline(html);
for (const b of bad) fails.push(b);

// Self-test: the check must catch a built part that lost its width and a part drawn with the wrong class.
const firstSeg = html.match(/<span class="ar-tl-seg is-once is-rt" style="left:[\d.]+%;width:[\d.]+%"/);
const firstOwn = html.match(/<span class="ar-tl-seg is-own" style="left:[\d.]+%;width:[\d.]+%" data-s="[\d.]+" data-e="[\d.]+"><i><\/i><\/span><\/span><span class="ar-tl-val mono"[^>]*data-mode="rust"/);
if (!firstSeg || !firstOwn) {
  fails.push('self-test: the page has no Pion runtime segment or Rust change segment to mutate');
} else {
  const noWidth = html.replace(firstSeg[0], firstSeg[0].replace(/;width:[\d.]+%/, ''));
  if (!checkTimeline(noWidth).bad.some((b) => b.includes('with a width'))) fails.push('self-test: a built segment without a width went unnoticed');
  const wrongCls = html.replace(firstOwn[0], firstOwn[0].replace('ar-tl-seg is-own', 'ar-tl-seg is-dup'));
  if (!checkTimeline(wrongCls).bad.some((b) => b.includes('want is-own'))) fails.push('self-test: a Rust change drawn as a rebuilt part went unnoticed');
  const asDot = html.replace(firstSeg[0], firstSeg[0].replace('ar-tl-seg', 'ar-tl-hit'));
  if (!checkTimeline(asDot).bad.some((b) => b.includes('a built part is a segment'))) fails.push('self-test: a built part drawn as a dot went unnoticed');
}

if (fails.length) {
  for (const f of fails) console.error(`FAIL: scene ${f}`);
  process.exit(1);
}
console.log(`PASS: at-work scene keeps its invariants (${ends.join(', ')}); the page's timeline matches plan() part for part (${partsChecked} parts, kinds and classes; 3 mutations caught)`);
