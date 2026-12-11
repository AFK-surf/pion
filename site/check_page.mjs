// Checks the generated page against its sources. Used by site/run_e2e.sh.
//   node site/check_page.mjs <dist> <site dir> <live check.json> <results.json> <tool outputs dir>
// Fails (exit 1) when any visible copy of a source drifts from the source itself.
import fs from 'fs';
import path from 'path';

const [dist, siteDir, liveCheckPath, resultsPath, toolsDir] = process.argv.slice(2);
const html = fs.readFileSync(path.join(dist, 'index.html'), 'utf8');
const fails = [];
const fail = (msg) => fails.push(msg);

const unescape = (s) => s.replace(/&lt;/g, '<').replace(/&gt;/g, '>').replace(/&quot;/g, '"').replace(/&#39;/g, "'").replace(/&amp;/g, '&');
const text = (s) => unescape(s.replace(/<[^>]*>/g, ''));

// 1-2. "At work": the facts the page script plays (#aw-data) are exactly what the two sources say,
//      and so is the end state written into the page and the comparison under the window.
const results = JSON.parse(fs.readFileSync(resultsPath, 'utf8'));
const errs = Object.entries(results.dim2_diagnostics.errors);
const casTable = {};
for (const m of html.matchAll(/<div class="cas-row[^"]*"><span class="c-name">([^<]*)<\/span>[\s\S]*?class="c-mb[^"]*">([^<]*)<\/span>[\s\S]*?class="c-time[^"]*">([^<]*)<\/span>/g)) casTable[m[1].toLowerCase()] = { mb: parseFloat(m[2]), ms: parseFloat(m[3].replace(/,/g, '')) };
{
  const dm = html.match(/<script type="application\/json" id="aw-data">([\s\S]*?)<\/script>/);
  if (!dm) fail('no #aw-data on the page');
  const data = dm ? JSON.parse(dm[1]) : { classes: [], build: {}, fix: {} };
  const outcome = (x) => (!x.applicable ? 'inexpressible' : !x.caught_compile_time ? 'missed' : x.machine_applicable_fix ? (x.edit_recheck_clean ? 'fixed' : 'offered') : 'nofix');
  if (data.classes.length !== errs.length) fail(`#aw-data has ${data.classes.length} classes, results.json has ${errs.length}`);
  errs.forEach(([key, e], i) => {
    const c = data.classes[i];
    if (!c || c.key !== key || c.n !== i + 1) { fail(`#aw-data class ${i + 1} is ${c && c.key}, results.json has ${key}`); return; }
    for (const lang of ['pion', 'rust', 'go', 'moonbit']) {
      const want = outcome(e[lang]), got = c.by[lang];
      if (got.outcome !== want) fail(`${key} ${lang}: the scene says ${got.outcome}, results.json says ${want}`);
      const ms = e[lang].latency ? e[lang].latency.median_ms : null;
      if (got.check_ms !== ms) fail(`${key} ${lang}: the scene's check time ${got.check_ms} ms, results.json ${ms} ms`);
    }
  });
  for (const lang of ['pion', 'rust', 'go', 'moonbit']) if (data.median_check_ms[lang] !== results.summary.dim2[lang].median_check_ms) fail(`median check time of ${lang} differs from results.json`);
  for (const lang of ['pion', 'rust', 'go']) {
    const b = data.build[lang], t = casTable[lang];
    if (!b || !t || b.ms !== t.ms || b.mb !== t.mb) fail(`${lang} build in the scene (${JSON.stringify(b)}) differs from the build table (${JSON.stringify(t)})`);
  }
  // The one edit shown with real text is the compiler's own, live and committed.
  const live = JSON.parse(fs.readFileSync(liveCheckPath, 'utf8'));
  const committed = JSON.parse(fs.readFileSync(path.join(siteDir, 'samples/fix/check.json'), 'utf8'));
  const broken = fs.readFileSync(path.join(siteDir, 'samples/fix/broken/src/main.pion'), 'utf8').split('\n');
  for (const [name, rep] of [['live', live], ['check.json', committed]]) {
    const d = rep.diagnostics && rep.diagnostics[0];
    const e = d && d.edits && d.edits[0];
    if (!e) { fail(`${name}: no diagnostic with an edit`); continue; }
    const word = broken[e.line - 1].slice(e.col - 1, e.end_col - 1);
    if (word !== data.fix.bad) fail(`the scene's fix replaces ${JSON.stringify(data.fix.bad)}, ${name} points at ${JSON.stringify(word)}`);
    if (e.replacement !== data.fix.good) fail(`the scene's fix writes ${JSON.stringify(data.fix.good)}, ${name} says ${JSON.stringify(e.replacement)}`);
    if (d.code !== data.fix.code) fail(`the scene's fix is for ${data.fix.code}, ${name} says ${d.code}`);
  }
  for (const w of [data.fix.bad, data.fix.good]) if (!html.includes(`<span class="tok">${data.fix.prefix}${w}</span>`)) fail(`the end state does not show ${data.fix.prefix}${w}`);
  // The section's first picture is that same edit: the misspelled field (class 3) beside Pion's fix,
  // and one measured line whose numbers are Pion's outcomes in results.json.
  {
    const ex = html.match(/<div class="awx">([\s\S]*?)<\/div><\/div>/);
    if (!ex) fail('no fix example (.awx) on the page');
    else {
      // One line, written as the fix (that is what a copy gets); the mistake is where its letters start.
      const code = ex[1].match(/<code class="awx-code" data-from="([^"]*)">([\s\S]*?)<\/code>/) || [];
      const shown = text((code[2] || '').replace(/<span class="awx-was"[^>]*>[^<]*<\/span>/g, ''));
      if (shown !== data.fix.prefix + data.fix.good) fail(`the fix example reads ${JSON.stringify(shown)}, pionc writes ${data.fix.prefix + data.fix.good}`);
      if (unescape(code[1] || '') !== data.fix.prefix + data.fix.bad) fail(`the fix example starts from ${JSON.stringify(code[1])}, the sample has ${data.fix.prefix + data.fix.bad}`);
      const [b, g] = [data.fix.bad, data.fix.good]; let i = 0; while (i < b.length && b[i] === g[i]) i++; let j = 0; while (j < b.length - i && j < g.length - i && b[b.length - 1 - j] === g[g.length - 1 - j]) j++;
      const bm = b.slice(i, b.length - j), gm = g.slice(i, g.length - j);
      const swap = /class="awx-slot is-swap"/.test(code[2] || '');
      if (swap !== (bm.length === 2 && gm.length === 2 && bm[0] === gm[1] && bm[1] === gm[0])) fail(`the fix example ${swap ? 'swaps' : 'replaces'} ${bm} → ${gm}`);
      if (swap) {
        const chs = [...(code[2] || '').matchAll(/<span class="awx-ch" style="--d:(-?\d+);--up:(-?\d+)">([^<]*)<\/span>/g)];
        const from = []; chs.forEach((m, k) => { from[k + +m[1]] = m[3]; });
        if (chs.length !== 2 || from.join('') !== bm || chs[0][2] === chs[1][2]) fail(`the fix example's letters do not start as ${bm} (or both take the same side): ${JSON.stringify(chs.map((m) => m.slice(1)))}`);
      } else if (!(code[2] || '').includes(`<span class="awx-was" aria-hidden="true">${bm}</span><span class="awx-ch">${gm}</span>`)) fail(`the fix example does not replace ${bm} with ${gm} in place`);
      const c3 = data.classes[2];
      if (c3.key !== 'e03_unknown_field' || !ex[1].includes(`<span class="awx-bad" aria-hidden="true"><span data-en="${c3.en}" data-zh="${c3.zh}">`)) fail(`the fix example's mistake is not class 3 (${c3.key}) as named in #aw-data`);
      if (c3.by.pion.outcome !== 'fixed' || !ex[1].includes('data-en="Check passed" data-zh="复查通过"')) fail(`the fix example says the check passed after Pion's fix; results.json says ${c3.by.pion.outcome}`);
    }
    const sum = html.match(/<p class="awx-sum reveal" data-en="([^"]*)" data-zh="([^"]*)">/);
    const by = (o) => errs.filter(([, e]) => outcome(e.pion) === o).length;
    const caught = errs.length - by('missed') - by('inexpressible');
    if (!sum) fail('no measured line under the fix example');
    else {
      const en = unescape(sum[1]), zh = unescape(sum[2]);
      const nums = (s) => (s.match(/\d+/g) || []).map(Number);
      const want = [errs.length, ...(caught === errs.length ? [] : [caught]), ...(by('fixed') ? [by('fixed')] : []), ...(by('offered') ? [by('offered')] : []), ...(by('nofix') ? [by('nofix')] : [])];
      if (JSON.stringify(nums(en)) !== JSON.stringify(want) || JSON.stringify(nums(zh)) !== JSON.stringify(want)) fail(`the measured line says ${JSON.stringify(nums(en))} / ${JSON.stringify(nums(zh))}, results.json gives ${JSON.stringify(want)} (kinds, caught when not all, fixed, offered, no fix)`);
      if ((caught === errs.length) !== (en.includes('every one') && zh.includes('全部拦下'))) fail('the measured line says "every one" only when Pion caught them all');
      if (by('offered') && !(/suggested a fix/.test(en) && zh.includes('给出修改建议'))) fail('the measured line must tell offered fixes from fixed ones');
    }
  }
  // End state (Pion): one result line per caught mistake, each as results.json has it, and the count.
  const rows = [...html.matchAll(/<div class="aw-cr" data-aw-class="([^"]+)" data-aw-result="(\w+)">/g)];
  for (const m of html.matchAll(/<div class="aw-cr" data-aw-class="([^"]+)"[^>]*><span class="ag">\d+<\/span><span class="nm" data-en="([^"]*)" data-zh="([^"]*)">/g)) { const c = data.classes.find((x) => x.key === m[1]); if (!c || unescape(m[2]) !== c.en || unescape(m[3]) !== c.zh) fail(`end state: ${m[1]} is not named as #aw-data names it in both languages`); }
  const pionCaught = errs.filter(([, e]) => !['missed', 'inexpressible'].includes(outcome(e.pion)));
  if (rows.length !== pionCaught.length + errs.filter(([, e]) => outcome(e.pion) === 'missed').length) fail(`the end state lists ${rows.length} checks`);
  for (const [, key, res] of rows) { const want = outcome(results.dim2_diagnostics.errors[key].pion); if (res !== want) fail(`end state: ${key} shows ${res}, results.json says ${want}`); }
  if (!html.includes(`<span class="n" style="width:2ch">${pionCaught.length}</span> / ${errs.length}</b>`)) fail('end state count does not match results.json');
  // The comparison: every bar's value and its label.
  for (const lang of ['pion', 'rust', 'go']) {
    const Name = lang[0].toUpperCase() + lang.slice(1);
    const caught = errs.filter(([, e]) => !['missed', 'inexpressible'].includes(outcome(e[lang]))).length;
    const fixes = errs.filter(([, e]) => ['fixed', 'offered'].includes(outcome(e[lang]))).length;
    if (caught !== results.summary.dim2[lang].caught_compile_time || fixes !== results.summary.dim2[lang].machine_applicable_fix_when_caught) fail(`${lang}: per-class results disagree with results.json's summary`);
    const bar = (kind) => (html.match(new RegExp(`data-aw-bar="${kind}" data-lang="${Name}" data-value="([^"]*)"(?: data-fixes="(\\d+)")?>[\\s\\S]*?<span class="vl">([\\s\\S]*?)</span></div>`)) || []);
    const c = bar('caught'), b = bar('built'), l = bar('left');
    if (+c[1] !== caught || +c[2] !== fixes || !text(c[3] || '').startsWith(`${caught} / ${errs.length}${fixes} with a fix`)) fail(`${Name} caught bar says ${c[1]} / ${c[2]} (${text(c[3] || '')}), results.json ${caught} caught, ${fixes} with a fix`);
    if (+b[1] !== casTable[lang].ms || text(b[3] || '') !== `${Math.round(casTable[lang].ms).toLocaleString('en-US')} ms`) fail(`${Name} build bar says ${b[1]} (${text(b[3] || '')}), the table ${casTable[lang].ms} ms`);
    const mbText = casTable[lang].mb === 0 ? '0 MB' : `${casTable[lang].mb.toFixed(1)} MB`;
    if (+l[1] !== casTable[lang].mb || text(l[3] || '') !== mbText) fail(`${Name} worktree bar says ${l[1]} (${text(l[3] || '')}), the table ${casTable[lang].mb} MB`);
  }
}

// 3. Every copyable command: the text shown (without the $ prompts) is exactly what is copied.
const copies = [...html.matchAll(/data-copy="([^"]*)"[^>]*><code class="cmd-text">([\s\S]*?)<\/code>/g)];
const copyAttrs = (html.match(/data-copy="/g) || []).length;
const cmdTexts = (html.match(/class="cmd-text"/g) || []).length;
if (copies.length === 0) fail('no copyable commands found');
if (copies.length !== copyAttrs || copies.length !== cmdTexts) fail(`every data-copy must wrap exactly one cmd-text (${copyAttrs} data-copy, ${cmdTexts} cmd-text, ${copies.length} pairs)`);
for (const [, attr, body] of copies) {
  const shownCmd = text(body.replace(/<span class="prompt"[^>]*>\$<\/span>/g, ''));
  if (shownCmd !== unescape(attr)) fail(`copy text differs from shown text: ${JSON.stringify(shownCmd)} vs ${JSON.stringify(unescape(attr))}`);
}


// 6. Compile speed and binary size: every number on the page is the build data's (#cs-data), and every
//    rank, factor and sentence is counted from it.
{
  const m = html.match(/<script type="application\/json" id="cs-data">([\s\S]*?)<\/script>/);
  if (!m) fail('no #cs-data on the page');
  const D = m ? JSON.parse(m[1]) : { race: { '50k': [], '50k-incr': [] }, sizes: [], hello_bytes: 0 };
  const incr = D.race['50k-incr'], cold = D.race['50k'];
  const val = (rows, lang) => (rows.find((r) => r[0] === lang) || [])[2];
  const x1 = (a, b) => `${(a / b).toFixed(1)}×`;
  const fmt = (v) => (v < 1000 ? `${v.toFixed(1)} ms` : `${(v / 1000).toFixed(1)} s`);
  const claim = (id) => { const c = html.match(new RegExp(`data-claim="${id}"[^>]*>([^<]*)<`)); return c ? unescape(c[1]) : null; };
  const expect = (what, ok) => { if (!ok) fail(what); };
  const pIncr = val(incr, 'Pion'), pCold = val(cold, 'Pion');
  expect(`compile title is not "Rebuilt in ${pIncr.toFixed(1)} ms."`, html.includes(`data-en="Rebuilt in ${pIncr.toFixed(1)} ms."`) && html.includes(`data-zh="${pIncr.toFixed(1)} ms 重新编完。"`));
  expect('Pion is not the fastest one-line rebuild, yet the section leads with it', Math.min(...incr.map((r) => r[2])) === pIncr);
  expect(`hero cold build is not ${pCold.toFixed(1)} ms`, html.includes(`<a class="dock-stat" href="#race"><strong class="num">${pCold.toFixed(1)} ms</strong>`));
  for (const [key, rows] of [['50k-incr', incr], ['50k', cold]]) {
    const sorted = [...rows].sort((a, b) => a[2] - b[2]).map((r) => r[0]).join();
    if (rows.map((r) => r[0]).join() !== sorted) fail(`race ${key} is not listed fastest first`);
    for (const [lang, , v] of rows) {
      const r = html.match(new RegExp(`data-race="${key} ${lang}" data-ms="([^"]*)">[\\s\\S]*?<i class="cut" style="opacity:(\\d)"></i></div><span class="vl">([^<]*)</span>`));
      if (!r) { fail(`no ${key} bar for ${lang}`); continue; }
      if (+r[1] !== v || r[3] !== fmt(v) || (r[2] === '1') !== (v > 1000)) fail(`${key} ${lang}: bar says ${r[1]} (${r[3]}, cut ${r[2]}), the data ${v} ms`);
    }
  }
  const ahead = cold.slice(0, cold.findIndex((r) => r[0] === 'Pion')).map((r) => r[0]);
  const count = ['', 'one', 'two', 'three', 'four', 'five', 'six'][cold.length];
  const lead = ahead.length ? `From scratch: ${['first', 'second', 'third', 'fourth', 'fifth', 'sixth'][ahead.length]} of ${count}, behind ${ahead.join(' and ')}.` : `From scratch: first of ${count}.`;
  expect(`cold-build line is not ${JSON.stringify(lead)}`, html.includes(`<p class="cs-lead">${lead}</p>`));
  // Sizes: every program's stripped bytes, added up per language, straight from the measured file
  // (benchmarks/results/v2-sizes.darwin-arm64.json).
  const tpl = fs.readFileSync(path.join(siteDir, 'web/index.html'), 'utf8');
  const B = JSON.parse((tpl.match(/<script type="application\/json" id="build-data">([\s\S]*?)<\/script>/) || [, '{}'])[1]);
  const V2 = JSON.parse(fs.readFileSync(path.join(siteDir, '../benchmarks/results/v2-sizes.darwin-arm64.json'), 'utf8'));
  const names = { c: 'C', moonbit: 'MoonBit', zig: 'Zig', rust: 'Rust', go: 'Go', pion: 'Pion' };
  const sum = {};
  for (const e of V2.binary_sizes || []) sum[names[e.lang]] = (sum[names[e.lang]] || 0) + e.stripped_bytes;
  const bytes = (lang) => sum[lang];
  for (const [lang, b] of D.sizes) if (b !== bytes(lang)) fail(`${lang}: the page script gets ${b} bytes, the measured file adds up to ${bytes(lang)}`);
  const fmtB = (b) => (b >= 1048576 ? `${(b / 1048576).toFixed(2)} MB` : `${(b / 1024).toFixed(1)} KB`);
  const want = { 'size-x-rust': x1(bytes('Rust'), bytes('Pion')), 'size-x-go': x1(bytes('Go'), bytes('Pion')) };
  for (const [id, w] of Object.entries(want)) if (claim(id) !== w) fail(`headline ${id} says ${claim(id)}, the bytes say ${w}`);
  const bars = [...html.matchAll(/data-size="([^"]+)" data-bytes="([^"]+)">[\s\S]*?<span class="vl">([^<]*)<\/span>/g)];
  const asc = Object.keys(sum).sort((a, b) => sum[a] - sum[b]);
  if (bars.map((b) => b[1]).join() !== asc.join()) fail(`size bars are ${bars.map((b) => b[1]).join()}, smallest first by bytes is ${asc.join()}`);
  for (const [, lang, b, txt] of bars) if (+b !== bytes(lang) || txt !== fmtB(bytes(lang))) fail(`size bar ${lang} says ${b} (${txt}), the measured file ${bytes(lang)} bytes (${fmtB(bytes(lang))})`);
  const hello = (D.hello_bytes / 1024).toFixed(1);
  if (D.hello_bytes !== B.hello_bytes) fail(`hello world: the page script gets ${D.hello_bytes} bytes, the build data says ${B.hello_bytes}`);
  expect(`hello world is not ${hello} KB in the title, the terminal and the hero`, html.includes(`data-en="Hello world: ${hello} KB."`) && html.includes(`<em>hello</em><b>${hello} KB</b>`) && html.includes(`<a class="dock-stat" href="#size"><strong class="num">${hello} KB</strong>`));
}

// The install section's package count is the catalog snapshot's (site/data/packages.json), in both languages.
{
  const snap = JSON.parse(fs.readFileSync(path.join(siteDir, 'data/packages.json'), 'utf8'));
  const pkgs = snap.catalog.packages;
  if (snap.catalog.package_count !== pkgs.length) fail(`catalog snapshot: package_count ${snap.catalog.package_count}, list ${pkgs.length}`);
  if (!html.includes(`data-en="${pkgs.length} pure-Pion packages, no outside dependencies:" data-zh="${pkgs.length} 个纯 Pion 包，零外部依赖：">${pkgs.length} pure-Pion packages`)) fail(`install section does not say ${pkgs.length} packages`);
  if (/id="ecosystem"|class="wall|<i[^>]*>[^<]*\d×/.test(html)) fail('the page still has a package section or a package badge');
}

// "Hand it to your agent": the page hands an agent the repository's README, so the README's "For agents"
// section must hold up: every command it names is in this pionc (its --help usage), every file and script
// it names is in the repository, and its PATH line is the one scripts/install.sh prints. The page's
// sentence names the README and links the repository in both languages; the install by hand is the
// README's clone, install and PATH line.
{
  const root = path.join(siteDir, '..');
  const help = fs.readFileSync(path.join(toolsDir, 'help.txt'), 'utf8');
  const usage = help.split('\n').map((l) => l.trim()).filter((l) => l.startsWith('pionc '));
  const install = fs.readFileSync(path.join(root, 'scripts/install.sh'), 'utf8');
  const readme = fs.readFileSync(path.join(root, 'README.md'), 'utf8');
  const sec = (readme.match(/^## For agents\n([\s\S]*?)\n## /m) || [])[1] || '';
  if (!sec) fail('README.md has no "## For agents" section');
  const PATH_LINE = 'export PATH="$HOME/.pion/bin:$PATH"';
  const hasCmd = (cmd) => {
    const [sub, ...flags] = cmd.split(' ').slice(1);
    const line = usage.find((u) => u.split(' ')[1].split('|').includes(sub));
    return !!line && flags.every((f) => line.includes(f));
  };
  const named = [...sec.matchAll(/`([^`]+)`/g)].map((m) => m[1]);
  for (const n of named) {
    for (const part of n.split(' && ')) {
      if (part.startsWith('pionc ')) { if (!hasCmd(part)) fail(`README "For agents" names ${part}, which pionc --help does not have`); }
      else if (part.startsWith('sh ')) { if (!fs.existsSync(path.join(root, part.slice(3)))) fail(`README "For agents" runs ${part}, which is not in the repository`); }
      else if (part.startsWith('export PATH=')) { if (part !== PATH_LINE || !install.includes('export PATH=\\"$PREFIX/bin:\\$PATH\\"') || !install.includes('PREFIX="${HOME:-/tmp}/.pion"')) fail(`README "For agents" sets ${part}, not the PATH line scripts/install.sh prints`); }
      else if (part.startsWith('git clone ')) { if (part !== 'git clone https://github.com/AFK-surf/pion') fail(`README "For agents" clones ${part}`); }
      else if (part === 'cd pion') {}
      else if (/^[\w./-]+\.\w+$/.test(part)) { if (!fs.existsSync(path.join(root, part))) fail(`README "For agents" names ${part}, which is not in the repository`); }
      else fail(`README "For agents" names ${part}, which this check does not know how to verify`);
    }
  }
  for (const [, href] of sec.matchAll(/\]\(([^)]+)\)/g)) if (!/^https:/.test(href) && !fs.existsSync(path.join(root, href))) fail(`README "For agents" links ${href}, which is not in the repository`);
  for (const must of ['sh scripts/install.sh', PATH_LINE, 'BEST_PRACTICES.md', 'pionc docs', 'pionc check --json', 'pionc search', 'pionc add']) if (!named.some((n) => n.split(' && ').includes(must))) fail(`README "For agents" no longer names ${must}`);
  // The page's sentence.
  const say = (lang) => { const m = html.match(new RegExp(`<p class="say-text" lang="${lang}">([\\s\\S]*?)</p>`)); return m ? m[1] : ''; };
  for (const [lang, word] of [['en', 'README'], ['zh-CN', 'README']]) {
    const body = say(lang);
    const links = [...body.matchAll(/<a href="([^"]*)"[^>]*>([^<]*)<\/a>/g)];
    if (!body.includes(word) || links.length !== 1 || links[0][1] !== 'https://github.com/AFK-surf/pion' || links[0][2] !== links[0][1]) fail(`the ${lang} sentence must name the README and link https://github.com/AFK-surf/pion, shown as written`);
    if (/[`*]/.test(text(body))) fail('the sentence copies as plain text: no Markdown marks');
  }
  // The install by hand: the README's commands.
  const hand = html.match(/<span class="hand-cmd" role="group" data-copy="([^"]*)">/);
  const handCmds = hand ? unescape(hand[1]).split(' && ') : [];
  if (handCmds.join(' && ') !== `git clone https://github.com/AFK-surf/pion && cd pion && sh scripts/install.sh && ${PATH_LINE}` || !named.includes('git clone https://github.com/AFK-surf/pion && cd pion && sh scripts/install.sh') || !named.includes(PATH_LINE)) fail(`the install by hand is ${JSON.stringify(handCmds)}, not the README's clone, install and PATH line`);
  for (const old of ['class="start-grid', 'class="doc-links', 'class="st-ln']) if (html.includes(old)) fail(`the old install section's ${old.slice(7)} is still on the page`);
}

// Build & disk (Section 03): every number is benchmarks/results/ci-loop.linux-x86_64.json's:
// totals.rust_7 and per_library.pairs for the 7 Rust libraries' cold build & disk, and only the
// like-for-like semver pair of run_like_for_like for run time.
{
  const loop = JSON.parse(fs.readFileSync(path.join(siteDir, '../benchmarks/results/ci-loop.linux-x86_64.json'), 'utf8'));
  if (fs.existsSync(path.join(dist, 'assets/ci-day.json'))) fail('obsolete assets/ci-day.json was still emitted');
  const t = loop.totals.rust_7;
  const stage = html.match(/<div class="ci-stage reveal" id="ci-stage" data-pion-s="([^"]*)" data-rust-s="([^"]*)" data-pion-bytes="(\d+)" data-rust-bytes="(\d+)" data-libs="(\d+)">/);
  if (!stage) fail('CI stage #ci-stage missing or malformed');
  else if (+stage[5] !== t.libraries.length) fail(`CI stage data-libs is ${stage[5]}, want ${t.libraries.length}`);
  if (html.includes('ci-win') || html.includes('ci-dots')) fail('fake window chrome still present in Section 03');
  const libOrder = [
    ['semver', 'semver'], ['glob', 'glob'], ['csv', 'csv'], ['toml_rs', 'toml'],
    ['url', 'url'], ['markdown', 'markdown'], ['unicode_segment', 'unicode_segment'],
  ];
  const byId = Object.fromEntries(loop.per_library.pairs.map((p) => [p.id, p]));
  const libSec = (v) => (v < 10 ? `${v.toFixed(2)} s` : `${v.toFixed(1)} s`);
  const rows = [...html.matchAll(/<div class="ci-lrow" data-lib="([^"]+)" data-ps="([^"]+)" data-rs="([^"]+)" data-pb="(\d+)" data-rb="(\d+)">[\s\S]*?<span class="nm">([^<]*)<\/span>[\s\S]*?<b class="vp">([^<]*)<\/b><span class="sep">\/<\/span><span class="vr">([^<]*)<\/span>/g)]
    .map((r) => ({ lib: r[1], ps: +r[2], rs: +r[3], pb: +r[4], rb: +r[5], nm: r[6], vp: r[7], vr: r[8] }));
  if (rows.length !== 7) fail(`CI per-library list has ${rows.length} rows, want 7`);
  else libOrder.forEach(([id, pkg], i) => {
    const pair = byId[id];
    const row = rows[i];
    const ps = pair.pion.build_only_cold.median_s, pb = pair.pion.build_bytes_cold;
    const rs = pair.other.build_only_cold.median_s, rb = pair.other.build_bytes_cold;
    if (row.lib !== pkg || row.nm !== pkg || Math.abs(row.ps - ps) > 1e-6 || Math.abs(row.rs - rs) > 1e-6 || row.pb !== pb || row.rb !== rb || row.vp !== libSec(ps) || row.vr !== libSec(rs)) {
      fail(`CI library row ${i} (${row.lib}) disagrees with ci-loop.json ${id}`);
    }
  });
  const bx = t.build_only_cold.cargo / t.build_only_cold.pion, dx = t.build_bytes.cargo / t.build_bytes.pion;
  const fx = (x) => (x >= 100 ? `${Math.round(x)}×` : `${x.toFixed(1)}×`);
  const secs = (v) => (v < 1 ? `${Math.round(v * 1000)} ms` : `${v.toFixed(v < 10 ? 2 : 1)} s`);
  const bytes = (v) => (v >= 1e9 ? `${(v / 1e9).toFixed(1)} GB` : v >= 1e6 ? `${(v / 1e6).toFixed(1)} MB` : `${Math.round(v / 1e3)} KB`);
  if (!html.includes(`data-ci-title="${Math.round(bx)} ${Math.round(dx)}"`) || !html.includes(`data-en="${Math.round(bx)}× faster builds."`) || !html.includes(`data-zh="编译快 ${Math.round(bx)} 倍，"`) || !html.includes(`data-en="${Math.round(dx)}× less on disk."`)) fail(`CI title is not ${Math.round(bx)}× / ${Math.round(dx)}×`);
  const groups = [...html.matchAll(/<div class="ci-g"><div class="x num">([^<]*)<\/div>[\s\S]*?<span class="vl">([^<]*)<\/span>[\s\S]*?<span class="vl">([^<]*)<\/span>/g)].map((m) => m.slice(1));
  const wantG = [[fx(bx), secs(t.build_only_cold.pion), secs(t.build_only_cold.cargo)], [fx(dx), bytes(t.build_bytes.pion), bytes(t.build_bytes.cargo)]];
  if (JSON.stringify(groups) !== JSON.stringify(wantG)) fail(`CI build groups say ${JSON.stringify(groups)}, the file ${JSON.stringify(wantG)}`);
  if (!html.includes(`, ${t.libraries.length} libraries"`)) fail(`CI build groups do not say ${t.libraries.length} libraries`);
  const sv = loop.run_like_for_like.pairs.find((p) => p.id === 'semver');
  if (!sv || !sv.like_for_like) fail('ci-loop: no like-for-like semver pair');
  const ex = [...html.matchAll(/<div class="ci-er( par| fast| slow)" data-ratio="([^"]*)">[\s\S]*?<span class="vl"><span data-en="([^"]*)"/g)].map((m) => [m[1].trim(), +m[2], m[3]]);
  const fr = (x) => (x >= 10 ? `${Math.round(x)}×` : `${x.toFixed(1)}×`);
  const wantE = (sv ? sv.runs : []).map((r) => { const q = r.rust_over_pion; return q >= 0.95 && q <= 1.05 ? ['par', q, 'Even'] : q >= 1 ? ['fast', q, `${fr(q)} faster`] : ['slow', q, `${fr(1 / q)} slower`]; });
  if (JSON.stringify(ex) !== JSON.stringify(wantE)) fail(`CI run time says ${JSON.stringify(ex)}, the file ${JSON.stringify(wantE)}`);
  if (/toml|glob|unicode_segment/.test((html.match(/<div class="ci-ex"[\s\S]*?<\/div><\/div><\/div>/) || [''])[0])) fail('CI run time shows a pair other than semver');
}

// Runtime: every dot, the two named ends, the range sentence and the startup time are the classic
// benchmark's fastest rounds (C's min_ms over Pion's); the title holds only within 0.5× to 1.5×.
{
  const J = JSON.parse(fs.readFileSync(path.join(siteDir, '../benchmarks/results/classic.linux-x86_64.json'), 'utf8'));
  const min = (b, l) => (J.execution.find((e) => e.bench === b && e.lang === l) || {}).min_ms;
  const dots = [...html.matchAll(/class="rt-dot" style="left:[^"]*" data-rt="([^"]+)" data-speed="([^"]+)"/g)];
  if (dots.length !== 7) fail(`runtime shows ${dots.length} programs, the page names seven`);
  const sp = dots.map(([, b, v]) => {
    const want = +(min(b, 'c') / min(b, 'pion')).toFixed(2);
    if (+v !== want) fail(`runtime ${b}: the page says ${v}×, the fastest rounds give ${want.toFixed(2)}×`);
    if (want < 0.5 || want > 1.5) fail(`runtime ${b} at ${want}× is outside 0.5× to 1.5×: "in C's class" no longer holds`);
    return [b, want];
  });
  const lo = sp.reduce((a, b) => (b[1] < a[1] ? b : a)), hi = sp.reduce((a, b) => (b[1] > a[1] ? b : a));
  if (!html.includes(`class="rt-endlab is-lo" data-for="${lo[0]}"`) || !html.includes(`class="rt-endlab is-hi" data-for="${hi[0]}"`)) fail(`runtime names the wrong ends (want ${lo[0]} and ${hi[0]})`);
  if (!html.includes(`data-en="Seven classic programs: between ${lo[1].toFixed(2)}× and ${hi[1].toFixed(2)}× C’s speed."`)) fail('runtime range sentence does not match the data');
  if (!html.includes(`data-rt-start>${min('hello_startup', 'pion').toFixed(2)} ms</strong>`) || !html.includes(`(C: ${min('hello_startup', 'c').toFixed(2)} ms)`)) fail('runtime startup does not match hello_startup');
}

// Built for agents: each line's answer, checked against the command's real output. `check`, `query`
// and `docs` were just re-run by run_e2e.sh (into the tool outputs dir); `search` and `add` need the
// registry and come from the committed snapshots; the check time is the measured median.
{
  const ans = [...html.matchAll(/<div class="ba-ln" data-ba="\d+">[\s\S]*?<span class="ob">([^<]*)<\/span><span class="rs"><span(?: class="is-num")? data-en="([^"]*)" data-zh="([^"]*)">/g)].map((m) => ({ cmd: unescape(m[1]), en: unescape(m[2]), zh: unescape(m[3]) }));
  const want = ['pionc check', 'pionc query callers examples/text_stats', 'pionc docs fs_read', 'pionc check .', 'pionc search quic', 'pionc add quic'];
  if (ans.map((a) => a.cmd).join('|') !== want.join('|')) fail(`tool lines are ${ans.map((a) => a.cmd).join(', ')}`);
  const at = (c) => ans.find((a) => a.cmd === c) || {};
  const read = (f) => fs.readFileSync(path.join(toolsDir, f), 'utf8');
  const ms = results.summary.dim2.pion.median_check_ms;
  if (at('pionc check').en !== `${ms.toFixed(1)} ms`) fail(`tool line check says ${at('pionc check').en}, results.json says ${ms} ms`);
  const callers = JSON.parse(read('query-callers.json')).callers || [];
  if (!callers.length || at('pionc query callers examples/text_stats').en !== 'who calls what') fail('pionc query callers examples/text_stats no longer lists callers');
  if (!/^== world\/fs_read/.test(read('docs-fs_read.txt')) || at('pionc docs fs_read').en !== 'offline') fail('pionc docs fs_read no longer starts with == world/fs_read');
  const e10 = JSON.parse(read('check-e10.json'));
  if (((e10.diagnostics || [])[0] || {}).code !== 'E_CAPABILITY_MISSING' || at('pionc check .').en !== 'no IO without permission') fail('pionc check . on agent_eval e10 no longer reports E_CAPABILITY_MISSING');
  const found = (fs.readFileSync(path.join(siteDir, 'data/registry/search-quic.txt'), 'utf8').match(/^(\d+) packages/m) || [])[1];
  if (!found || at('pionc search quic').en !== `${found} found` || at('pionc search quic').zh !== `找到 ${found} 个`) fail(`tool line search says ${at('pionc search quic').en}, the snapshot found ${found}`);
  if (!/^added `quic`/.test(fs.readFileSync(path.join(siteDir, 'data/registry/add-quic.txt'), 'utf8')) || at('pionc add quic').en !== 'added') fail('pionc add quic snapshot does not say added');
}

// The hero's line is the same in the page title and the headline.
{
  const h1 = html.match(/<h1 data-en="([^"]+)" data-zh="([^"]+)">([^<]+)<\/h1>/);
  const title = (html.match(/<title>([^<]*)<\/title>/) || [])[1] || '';
  if (!h1 || h1[1] !== unescape(h1[3]) || title !== `Pion — ${unescape(h1[1])} Built for agents.`) fail(`hero line: title ${JSON.stringify(title)}, headline ${JSON.stringify(h1 && h1[1])}`);
}

// 5. Build-time data blocks are gone, and every image the page names was bundled.
if (html.includes('showcase-data')) fail('showcase JSON block left in the output');
for (const f of ['at-work.mjs', 'sections.mjs']) if (/·/.test(fs.readFileSync(path.join(dist, f), 'utf8'))) fail(`middle dot in ${f} (set parts apart by space instead)`);
for (const [, src] of html.matchAll(/(?:src|data-[a-z]+-src)="\.\/(assets\/[^"]+)"/g)) {
  if (!fs.existsSync(path.join(dist, src))) fail(`page names ${src}, which is not in the build`);
}

if (fails.length) {
  for (const f of fails) console.error(`FAIL: ${f}`);
  process.exit(1);
}
console.log(`PASS: page matches its sources (at work: ${errs.length} mistakes in Pion, Rust and Go, the real fix, the build table; built for agents against the real command output; compile speed, binary size and runtime from their data; the package count; the README's agent section and its commands; build & disk from the 7-library cold build loop; ${copies.length} copy commands)`);
