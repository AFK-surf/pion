// Checks the generated page against its sources. Used by site/run_e2e.sh.
//   node site/check_page.mjs <dist> <site dir> <tool outputs dir>
// Fails (exit 1) when any visible copy of a source drifts from the source itself.
import fs from 'fs';
import path from 'path';

const [dist, siteDir, toolsDir] = process.argv.slice(2);
const html = fs.readFileSync(path.join(dist, 'index.html'), 'utf8');
const fails = [];
const fail = (msg) => fails.push(msg);

const unescape = (s) => s.replace(/&lt;/g, '<').replace(/&gt;/g, '>').replace(/&quot;/g, '"').replace(/&#39;/g, "'").replace(/&amp;/g, '&');
const text = (s) => unescape(s.replace(/<[^>]*>/g, ''));
const byIdText = (id) => {
  const m = html.match(new RegExp(`id="${id}"[^>]*>([\\s\\S]*?)<\\/`));
  return m ? text(m[1]).trim() : null;
};

// 1. "At work" (Section 02): #aw-data matches the five-checkout table (#cas-source) and the 50k build race (#build-data).
const tplSrc = fs.readFileSync(path.join(siteDir, 'web/index.html'), 'utf8');
const BD = JSON.parse((tplSrc.match(/<script type="application\/json" id="build-data">([\s\S]*?)<\/script>/) || [, '{}'])[1]);
const casTable = {};
for (const m of html.matchAll(/<div class="cas-row[^"]*"><span class="c-name">([^<]*)<\/span>[\s\S]*?class="c-mb[^"]*">([^<]*)<\/span>[\s\S]*?class="c-time[^"]*">([^<]*)<\/span>/g)) {
  casTable[m[1].toLowerCase()] = { mb: parseFloat(m[2]), ms: parseFloat(m[3].replace(/,/g, '')) };
}
const race = (key, lang) => ((BD.race && BD.race[key]) || []).find((r) => r[0] === lang)?.[2];
const LANG = { pion: 'Pion', rust: 'Rust', go: 'Go' };
const fmtMs = (ms) => (ms >= 1000 ? `${(ms / 1000).toFixed(2)} s` : `${ms.toFixed(1)} ms`);
let aw = null;
{
  const dm = html.match(/<script type="application\/json" id="aw-data">([\s\S]*?)<\/script>/);
  if (!dm) fail('no #aw-data on the page');
  aw = dm ? JSON.parse(dm[1]) : { build: {}, incr_ms: {}, cold_ms: {} };
  for (const lang of ['pion', 'rust', 'go']) {
    const b = aw.build[lang], t = casTable[lang];
    if (!b || !t || b.ms !== t.ms || b.mb !== t.mb) fail(`${lang} build in the scene (${JSON.stringify(b)}) differs from the build table (${JSON.stringify(t)})`);
    if (aw.incr_ms[lang] !== race('50k-incr', LANG[lang])) fail(`${lang} 1-line edit in the scene (${aw.incr_ms[lang]}) differs from build-data (${race('50k-incr', LANG[lang])})`);
    if (aw.cold_ms[lang] !== race('50k', LANG[lang])) fail(`${lang} 50k cold build in the scene (${aw.cold_ms[lang]}) differs from build-data (${race('50k', LANG[lang])})`);
  }
  if (aw.build.pion.mb !== 0) fail('Pion leaves build output in the checkouts, the page says 0.00 MB');
  const pionMs = `${Math.round(casTable.pion.ms)} ms`;
  const incrStr = `${aw.incr_ms.pion.toFixed(1)} ms`;
  const tool = html.slice(html.indexOf('id="tooling"'), html.indexOf('id="speed"'));
  // No language switch: the three languages' final timeline ships in the page, every number in it.
  if (/data-ar-mode=|role="tablist"/.test(tool)) fail('Section 02 must not have a language switch');
  const fmtBuild = (ms) => (ms >= 1000 ? `${(ms / 1000).toFixed(2)} s` : `${Math.round(ms)} ms`);
  const tl = text(tool.slice(tool.indexOf('id="ar-tl"')));
  for (const want of [`${fmtBuild(aw.build.pion.ms)}0.00 MB in-tree8 CAS hits`, `${fmtBuild(aw.build.go.ms)}0.00 MB`, `${fmtBuild(aw.build.rust.ms)}${aw.build.rust.mb.toFixed(2)} MB in target/0 shared`,
    `Pion ${fmtMs(aw.incr_ms.pion)} / Go ${fmtMs(aw.incr_ms.go)} / Rust ${fmtMs(aw.incr_ms.rust)}`, `5/5 done / ${fmtBuild(aw.build.pion.ms)}`]) {
    if (!tl.includes(want)) fail(`Section 02 timeline does not say ${JSON.stringify(want)}`);
  }
  if ((tool.match(/class="ar-tl-track" [^>]*data-mode="(pion|rust)"/g) || []).length !== 10 || (tool.match(/class="ar-go-line"/g) || []).length !== 5) fail('Section 02 timeline must ship 5 Pion lanes, 5 Go lines and 5 Rust lanes');
  if (aw.build.go.mb !== 0) fail('the page says Go leaves 0.00 MB in the checkouts, the build table differs');
  for (const want of [pionMs, incrStr, `(${(casTable.go.ms / casTable.pion.ms).toFixed(1)}× faster than Go, ${(casTable.rust.ms / casTable.pion.ms).toFixed(1)}× faster than Rust)`, `vs ${casTable.rust.mb.toFixed(2)} MB across 5 Rust checkouts`, `${(aw.incr_ms.go / aw.incr_ms.pion).toFixed(1)}× faster than Go and ${(aw.incr_ms.rust / aw.incr_ms.pion).toFixed(1)}× faster than Rust`]) {
    if (!tool.includes(want)) fail(`Section 02 does not say ${JSON.stringify(want)}`);
  }
}

// 1b. Parallel worktrees (Section 01): #wt-data and every number in the section match ci-loop worktrees_build_only.
const loopJson = JSON.parse(fs.readFileSync(path.join(siteDir, '../benchmarks/results/ci-loop.linux-x86_64.json'), 'utf8'));
{
  const wb = loopJson.worktrees_build_only;
  const CFG = { pion: 'one shared CAS (the default)', shared: 'one shared CARGO_TARGET_DIR', cargo: 'default: target/ in each crate directory' };
  const cell = (dirs, key) => {
    const rows = wb.rows.filter((r) => r.concurrent === true && r.dirs === dirs && r.config === CFG[key]);
    if (rows.length !== 1) { fail(`worktrees_build_only: ${rows.length} concurrent rows for ${dirs} dirs, ${key}`); return { wall_s: 1, bytes_in_working_dirs: 0, bytes_shared_cache: 0 }; }
    if (rows[0].failed.length) fail(`worktrees_build_only: ${dirs} dirs ${key} has failed builds`);
    return rows[0];
  };
  const wm = html.match(/<script type="application\/json" id="wt-data">([\s\S]*?)<\/script>/);
  if (!wm) fail('no #wt-data on the page');
  const wt = wm ? JSON.parse(wm[1]) : { dirs: {} };
  for (const dirs of [1, 5, 10]) {
    for (const key of ['pion', 'shared', 'cargo']) {
      const r = cell(dirs, key), d = (wt.dirs[String(dirs)] || {})[key];
      if (!d || d.s !== r.wall_s || d.in_tree !== r.bytes_in_working_dirs || d.shared !== r.bytes_shared_cache) fail(`#wt-data ${dirs}/${key} is ${JSON.stringify(d)}, the result file has ${r.wall_s} s ${r.bytes_in_working_dirs}+${r.bytes_shared_cache} B`);
    }
  }
  if (wt.libraries !== wb.libraries.length || wt.cores !== wb.host.cores) fail('#wt-data libraries/cores differ from worktrees_build_only');
  const bytes = (r) => r.bytes_in_working_dirs + r.bytes_shared_cache;
  const p5 = cell(5, 'pion'), c5 = cell(5, 'cargo'), s5 = cell(5, 'shared');
  const p10 = cell(10, 'pion'), c10 = cell(10, 'cargo'), s10 = cell(10, 'shared');
  const sec = html.slice(html.indexOf('id="workflow"'), html.indexOf('id="tooling"'));
  const want = [
    `in ${p5.wall_s.toFixed(2)} s against a ${(p5.bytes_shared_cache / 1e6).toFixed(1)} MB global CAS — ${(c5.wall_s / p5.wall_s).toFixed(1)}× faster than Cargo’s ${(bytes(c5) / 1e9).toFixed(2)} GB.`,
    `stays flat at ${p10.wall_s.toFixed(2)} s and ${(p10.bytes_shared_cache / 1e6).toFixed(1)} MB shared CAS — while per-tree Cargo balloons to ${(bytes(c10) / 1e9).toFixed(2)} GB and ${c10.wall_s.toFixed(1)} s.`,
    `still weighs ${(bytes(s10) / 1e9).toFixed(2)} GB and serializes behind one build lock (${s10.wall_s.toFixed(1)} s)`,
    `${wb.libraries.length} OSS libraries built concurrently from clean / ${wb.host.cores}-core Linux x86_64`,
  ];
  for (const w of want) if (!sec.includes(w)) fail(`Section 01 does not say ${JSON.stringify(w)}`);
  const pill = `${p5.wall_s.toFixed(2)} s / ${(p5.bytes_in_working_dirs / 1e9).toFixed(2)} GB in-tree`;
  if (byIdText('wf-win-time') !== pill) fail(`#wf-win-time is ${JSON.stringify(byIdText('wf-win-time'))}, want ${JSON.stringify(pill)}`);
  if (byIdText('wt-metric') !== `${p5.wall_s.toFixed(2)} s`) fail(`#wt-metric is ${byIdText('wt-metric')}`);
  if (byIdText('wt-sub') !== `${(c5.wall_s / p5.wall_s).toFixed(1)}× faster than Cargo`) fail(`#wt-sub is ${byIdText('wt-sub')}`);
  if (byIdText('wt-cas') !== `${(p5.bytes_shared_cache / 1e6).toFixed(1)} MB`) fail(`#wt-cas is ${byIdText('wt-cas')}`);
  const bars = [...sec.matchAll(/data-wt-key="(\w+)"[\s\S]*?<span class="wt-bar-val mono"><b>([^<]*)<\/b><span>([^<]*)<\/span>/g)].map((m) => [m[1], m[2], m[3]]);
  const wantBars = [['pion', `${p5.wall_s.toFixed(2)} s`, `${(bytes(p5) / 1e6).toFixed(1)} MB`], ['shared', `${s5.wall_s.toFixed(1)} s`, `${(bytes(s5) / 1e9).toFixed(2)} GB`], ['cargo', `${c5.wall_s.toFixed(1)} s`, `${(bytes(c5) / 1e9).toFixed(2)} GB`]];
  if (JSON.stringify(bars) !== JSON.stringify(wantBars)) fail(`Section 01 static bars are ${JSON.stringify(bars)}, want ${JSON.stringify(wantBars)}`);
  if ((sec.match(/class="wt-lane"/g) || []).length !== 5) fail('Section 01 static panel must show 5 worktree lanes');
}

// 2. Compile speed & binary size: #cs-data matches v2-sizes.darwin-arm64.json and build-data hello_bytes.
{
  const m = html.match(/<script type="application\/json" id="cs-data">([\s\S]*?)<\/script>/);
  if (!m) fail('no #cs-data on the page');
  const D = m ? JSON.parse(m[1]) : { race: { '50k': [], '50k-incr': [] }, sizes: [], hello_bytes: 0 };
  const B = BD;
  const V2 = JSON.parse(fs.readFileSync(path.join(siteDir, '../benchmarks/results/v2-sizes.darwin-arm64.json'), 'utf8'));
  const names = { c: 'C', moonbit: 'MoonBit', zig: 'Zig', rust: 'Rust', go: 'Go', pion: 'Pion' };
  const sum = {};
  for (const e of V2.binary_sizes || []) sum[names[e.lang]] = (sum[names[e.lang]] || 0) + e.stripped_bytes;
  for (const [lang, b] of D.sizes) {
    if (b !== sum[lang]) fail(`${lang}: #cs-data has ${b} bytes, v2-sizes adds up to ${sum[lang]}`);
  }
  if (D.hello_bytes !== B.hello_bytes) fail(`hello_bytes: #cs-data has ${D.hello_bytes}, build-data has ${B.hello_bytes}`);
  const wantBin = `${(sum.Pion / 3 / 1024).toFixed(1)} KB (${(sum.Rust / sum.Pion).toFixed(1)}× Rust / ${Math.round(sum.Go / sum.Pion)}× Go)`;
  if (byIdText('g-bin') !== wantBin) fail(`Section 03 #g-bin is ${JSON.stringify(byIdText('g-bin'))}, want ${JSON.stringify(wantBin)}`);
  const note = `hello ${(D.hello_bytes / 1024).toFixed(1)} KB`;
  if (!(html.match(/<div class="gate-note"[^>]*>([^<]*)</) || [])[1]?.includes(note)) fail(`CI gate note does not say ${note}`);
}

// 3. Build & disk (Section 03): matches benchmarks/results/ci-loop.linux-x86_64.json totals.rust_7.
{
  const loop = loopJson;
  if (fs.existsSync(path.join(dist, 'assets/ci-day.json'))) fail('obsolete assets/ci-day.json was still emitted');
  const t = loop.totals.rust_7;
  const bx = t.build_only_cold.cargo / t.build_only_cold.pion;
  // The 7-library totals live in the CI gate readout.
  const wantLibs = `${t.build_only_cold.pion.toFixed(2)} s vs ${t.build_only_cold.cargo.toFixed(1)} s (${bx.toFixed(1)}×)`;
  if (byIdText('g-libs') !== wantLibs) fail(`#g-libs is ${JSON.stringify(byIdText('g-libs'))}, want ${JSON.stringify(wantLibs)}`);
  // The three rows: one toml library (toml_go + toml_rs, the same Pion run) and the 50k-line edit, Pion / Go / Rust each.
  const pair = (id, lang) => {
    const ps = loop.per_library.pairs.filter((p) => p.id === id);
    if (ps.length !== 1 || ps[0].package !== 'toml' || ps[0].language !== lang) { fail(`per_library must hold exactly one ${id} toml pair in ${lang}`); return null; }
    return ps[0];
  };
  const tg = pair('toml_go', 'go'), tr = pair('toml_rs', 'rust');
  const ip = race('50k-incr', 'Pion'), ig = race('50k-incr', 'Go'), ir = race('50k-incr', 'Rust');
  if (tg && tr) {
    const P = tg.pion, G = tg.other, R = tr.other;
    if (P.build_only_cold.median_s !== tr.pion.build_only_cold.median_s || P.build_bytes_cold !== tr.pion.build_bytes_cold) fail('toml_go and toml_rs hold different Pion runs');
    const ps = P.build_only_cold.median_s, gs = G.build_only_cold.median_s, rs = R.build_only_cold.median_s;
    const pb = P.build_bytes_cold, gb = G.build_bytes_cold, rb = R.build_bytes_cold;
    const pct = (v, m) => (Math.round(v * 1000 / m) / 10).toFixed(1);
    const mb = (b) => `${(b / 1e6).toFixed(1)} MB`;
    const want = {
      cold: { value: `${(rs / ps).toFixed(1)}×`, en: `toml from clean (empty cache) / ${ps.toFixed(2)} s vs Go ${gs.toFixed(2)} s (${(gs / ps).toFixed(1)}×) & Rust ${rs.toFixed(1)} s`,
        bars: [['Pion', 'is-pion', pct(ps, rs), `${ps.toFixed(2)} s`], ['Go', 'is-go', pct(gs, rs), `${gs.toFixed(2)} s`], ['Rust', 'is-other', '100.0', `${rs.toFixed(1)} s`]] },
      cache: { value: `${Math.round(rb / pb)}×`, en: `toml cold cache / ${mb(pb)} CAS vs Go ${mb(gb)} (${(gb / pb).toFixed(1)}×) & Rust ${mb(rb)}`,
        bars: [['Pion', 'is-pion', pct(pb, rb), mb(pb)], ['Go', 'is-go', pct(gb, rb), mb(gb)], ['Rust', 'is-other', '100.0', mb(rb)]] },
      incr: { value: `${(ir / ip).toFixed(1)}×`, en: `50k-LOC 1-line edit / ${ip.toFixed(1)} ms vs Go ${ig.toFixed(1)} ms (${(ig / ip).toFixed(1)}×) & Rust ${ir.toFixed(1)} ms`,
        bars: [['Pion', 'is-pion', pct(ip, ir), `${ip.toFixed(1)} ms`], ['Go', 'is-go', pct(ig, ir), `${ig.toFixed(1)} ms`], ['Rust', 'is-other', '100.0', `${ir.toFixed(1)} ms`]] },
    };
    for (const [k, w] of Object.entries(want)) {
      if (byIdText(`m-${k}-ratio`) !== w.value) fail(`Section 03 #m-${k}-ratio is ${byIdText(`m-${k}-ratio`)}, want ${w.value}`);
      if (byIdText(`m-${k}-detail`) !== w.en) fail(`Section 03 #m-${k}-detail is ${JSON.stringify(byIdText(`m-${k}-detail`))}, want ${JSON.stringify(w.en)}`);
      const bi = html.indexOf(`id="bars-${k}">`);
      const got = [...html.slice(bi, html.indexOf('</div></div>', bi)).matchAll(/<span class="scale-name mono">(\w+)<\/span><span class="scale-track"><i class="(is-\w+)" style="width:([\d.]+)%"><\/i><\/span><span class="scale-num mono"[^>]*>([^<]*)</g)].map((m) => [m[1], m[2], m[3], m[4]]);
      if (JSON.stringify(got) !== JSON.stringify(w.bars)) fail(`Section 03 ${k} bars are ${JSON.stringify(got)}, want ${JSON.stringify(w.bars)}`);
    }
  }
  if (html.includes('ci-go-data') || html.includes('data-speed-ref') || html.includes('speed-ref')) fail('the vs Rust / vs Go switch is gone; its markup must not come back');
  // The full pion-packages gate, 12 jobs: one empty-CAS run and one warm run.
  const g = loop.package_gate;
  const runs = g.runs.filter((r) => r.jobs === 12);
  const cold = runs.filter((r) => r.cache === 'empty'), warm = runs.filter((r) => r.cache === 'warm');
  if (cold.length !== 1 || warm.length !== 1) fail(`package_gate: ${cold.length} empty and ${warm.length} warm runs with 12 jobs`);
  else {
    for (const r of [cold[0], warm[0]]) if (r.passed !== r.tests || r.packages !== 160 || r.tests !== 9275) fail(`package_gate run ${r.cache}: ${r.passed}/${r.tests} tests, ${r.packages} packages`);
    if (g.checkout.files_changed_by_the_runs !== 0) fail('package_gate changed files in the checkout');
    const tests = cold[0].tests.toLocaleString('en-US');
    const gate = html.slice(html.indexOf('id="ci-gate"'), html.indexOf('</aside>', html.indexOf('id="ci-gate"')));
    for (const w of [`FULL CI GATE / ${cold[0].packages} PACKAGES`, `${tests} tests (cold)`, `${tests} tests (warm)`, `pionc check (${cold[0].packages} pkgs)`]) if (!gate.includes(w)) fail(`CI gate readout does not say ${JSON.stringify(w)}`);
    if (byIdText('g-cold') !== `${cold[0].test_s.toFixed(1)} s`) fail(`#g-cold is ${byIdText('g-cold')}, want ${cold[0].test_s.toFixed(1)} s`);
    if (byIdText('g-warm') !== `${warm[0].test_s.toFixed(1)} s`) fail(`#g-warm is ${byIdText('g-warm')}, want ${warm[0].test_s.toFixed(1)} s`);
    if (byIdText('g-check') !== `${cold[0].check_s.toFixed(2)} s / ${warm[0].check_s.toFixed(2)} s`) fail(`#g-check is ${byIdText('g-check')}`);
  }
}

// 4. Runtime startup (Section 04): matches benchmarks/results/classic.linux-x86_64.json hello_startup.
{
  const J = JSON.parse(fs.readFileSync(path.join(siteDir, '../benchmarks/results/classic.linux-x86_64.json'), 'utf8'));
  const startMs = (J.execution.find((e) => e.bench === 'hello_startup' && e.lang === 'pion') || {}).min_ms;
  if (typeof startMs !== 'number') fail('classic.linux-x86_64.json missing hello_startup for pion');
  else if (!html.includes(`${startMs.toFixed(2)} ms startup`)) fail(`Section 04 missing startup time ${startMs.toFixed(2)} ms startup`);
}

// 5. Package count: matches site/data/packages.json in both languages.
{
  const snap = JSON.parse(fs.readFileSync(path.join(siteDir, 'data/packages.json'), 'utf8'));
  const pkgs = snap.catalog.packages;
  if (snap.catalog.package_count !== pkgs.length) fail(`catalog snapshot: package_count ${snap.catalog.package_count}, list ${pkgs.length}`);
  if (!html.includes(`data-en="${pkgs.length} pure-Pion packages, zero outside dependencies." data-zh="${pkgs.length} 个纯 Pion 包，零外部依赖。"`)) {
    fail(`handoff section does not say ${pkgs.length} packages in EN and ZH`);
  }
}

// 6. "Hand it to your agent": root README's "For agents" section + page prompt + By hand install command.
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
  for (const [, href] of sec.matchAll(/\]\(([^)]+)\)/g)) {
    if (!/^https:/.test(href) && !fs.existsSync(path.join(root, href))) fail(`README "For agents" links ${href}, which is not in the repository`);
  }
  for (const must of ['sh scripts/install.sh', PATH_LINE, 'BEST_PRACTICES.md', 'pionc docs', 'pionc check --json', 'pionc search', 'pionc add']) {
    if (!named.some((n) => n.split(' && ').includes(must))) fail(`README "For agents" no longer names ${must}`);
  }
  const promptMatch = html.match(/id="copy-prompt"[^>]*data-en="([^"]*)"[^>]*data-zh="([^"]*)"/);
  if (!promptMatch) fail('handoff #copy-prompt missing');
  else {
    for (const [lang, raw] of [['en', unescape(promptMatch[1])], ['zh', unescape(promptMatch[2])]]) {
      if (!raw.includes('README') || !raw.includes('https://github.com/AFK-surf/pion')) {
        fail(`handoff ${lang} prompt must name README and https://github.com/AFK-surf/pion`);
      }
      if (/[`*]/.test(raw)) fail(`handoff ${lang} prompt must copy as plain text without Markdown marks`);
    }
  }
  const handCmd = byIdText('hand-install-cmd');
  const wantHand = `git clone https://github.com/AFK-surf/pion && cd pion && sh scripts/install.sh && ${PATH_LINE}`;
  if (handCmd !== wantHand) fail(`#hand-install-cmd is ${JSON.stringify(handCmd)}, want ${JSON.stringify(wantHand)}`);
}

// 7. Offline CLI commands checked by run_e2e.sh still hold.
{
  const read = (f) => fs.readFileSync(path.join(toolsDir, f), 'utf8');
  const callers = JSON.parse(read('query-callers.json')).callers || [];
  if (!callers.length) fail('pionc query callers examples/text_stats returned no callers');
  if (!/^== world\/fs_read/.test(read('docs-fs_read.txt'))) fail('pionc docs fs_read no longer starts with == world/fs_read');
  const found = (fs.readFileSync(path.join(siteDir, 'data/registry/search-quic.txt'), 'utf8').match(/^(\d+) packages/m) || [])[1];
  if (!found) fail('data/registry/search-quic.txt missing package count');
  if (!/^added `quic`/.test(fs.readFileSync(path.join(siteDir, 'data/registry/add-quic.txt'), 'utf8'))) fail('data/registry/add-quic.txt does not say added');
}

// 8. Hero title and subtitle share the same tagline.
{
  const sub = html.match(/<p class="hero-sub"[^>]*data-en="([^"]+)"[^>]*>([^<]+)<\/p>/);
  const title = (html.match(/<title>([^<]*)<\/title>/) || [])[1] || '';
  if (!sub || unescape(sub[1]) !== unescape(sub[2]) || title !== `Pion — ${unescape(sub[1])}`) {
    fail(`hero line mismatch: title=${JSON.stringify(title)} sub=${JSON.stringify(sub && sub[1])}`);
  }
}

// 9. Build-time data blocks stripped, zero middots, zero unsourced numbers, and all referenced assets exist.
if (html.includes('showcase-data')) fail('showcase-data JSON block left in the output');
if (html.includes('build-data')) fail('build-data JSON block left in the output');
if (/·/.test(html)) fail('forbidden middot in dist/index.html');
for (const f of ['site.mjs', 'at-work-scene.mjs']) {
  if (/·/.test(fs.readFileSync(path.join(dist, f), 'utf8'))) fail(`middle dot in ${f} (use / or space instead)`);
}
const siteJs = fs.readFileSync(path.join(dist, 'site.mjs'), 'utf8');
for (const banned of ['5.99', '80.6', '13.5×']) {
  if (html.includes(banned)) fail(`unsourced number ${JSON.stringify(banned)} found in dist/index.html`);
  if (siteJs.includes(banned)) fail(`unsourced number ${JSON.stringify(banned)} found in dist/site.mjs`);
}
// 10. The page no longer tells the error-fixing story: none of its words survive in the page or its scripts.
{
  const banned = ['E_TYPE_MISMATCH', 'retires', '12/12', 'not caught', 'machine-applicable', 'Machine-applicable', 'fix-it', 'fixit', 'Check. Fix. Ship.', 'wf-compare', 'agent_eval', '修报错', '修复前', '编译器自动修复'];
  for (const f of ['index.html', 'site.mjs', 'at-work-scene.mjs']) {
    const body = fs.readFileSync(path.join(dist, f), 'utf8');
    for (const w of banned) if (body.includes(w)) fail(`${f} still says ${JSON.stringify(w)} (the error-fixing story was removed)`);
  }
}
for (const [, src] of html.matchAll(/(?:src|data-src-[a-z]+|poster|data-poster-[a-z]+|data-video-src)="\.\/(assets\/[^"]+)"/g)) {
  if (!fs.existsSync(path.join(dist, src))) fail(`page names ${src}, which is not in the build`);
}
// Every file kept in web/assets ships (nothing unreferenced lingers in the repository), and the gallery clips
// stay inside their byte budget: 600 KB each, 1.8 MB together.
{
  const used = html + fs.readFileSync(path.join(dist, 'styles.css'), 'utf8');
  for (const f of fs.readdirSync(path.join(siteDir, 'web/assets'))) {
    if (!fs.existsSync(path.join(dist, 'assets', f))) fail(`web/assets/${f} is not shipped (delete it or reference it)`);
    else if (!used.includes(`assets/${f}`)) fail(`web/assets/${f} is shipped but neither dist/index.html nor dist/styles.css names it`);
  }
}
{
  const clips = [...html.matchAll(/data-video-src="\.\/(assets\/[^"]+\.mp4)"/g)].map((m) => m[1]);
  if (clips.length !== 3) fail(`expected 3 Section 04 clips, found ${clips.length}`);
  let total = 0;
  for (const c of clips) {
    const p = path.join(dist, c);
    if (!fs.existsSync(p)) continue;
    const n = fs.statSync(p).size;
    total += n;
    if (n > 600 * 1024) fail(`${c} is ${(n / 1024).toFixed(1)} KB (budget 600 KB)`);
  }
  if (total > 1.8 * 1024 * 1024) fail(`Section 04 clips total ${(total / 1024).toFixed(1)} KB (budget 1.8 MB)`);
  if (/<video[^>]*\s(?:src|poster)=/.test(html)) fail('a <video> ships with src or poster (a poster is fetched at once): clips mount only near the viewport');
  if ((html.match(/<video[^>]*preload="none"/g) || []).length !== clips.length) fail('every Section 04 <video> must be preload="none"');
  if ((html.match(/<img class="sw-poster"[^>]*loading="lazy"/g) || []).length !== clips.length) fail('every Section 04 clip needs a lazy poster <img class="sw-poster">');
}
for (const plate of [
  'assets/bg-hero-basalt-light.webp',
  'assets/bg-hero-basalt-depth.webp',
  'assets/bg-workflow-horizon-dark.webp',
  'assets/bg-footer-ridges-light.webp',
]) {
  if (!fs.existsSync(path.join(dist, plate))) fail(`required visual plate ${plate} is missing from dist`);
}

if (fails.length) {
  for (const f of fails) console.error(`FAIL: ${f}`);
  process.exit(1);
}
console.log(`PASS: page matches its sources (parallel worktrees 1/5/10 x 3 set-ups; at work: 5-checkout build & 50k race; 7-lib CI build & disk; full CI gate; v2 binary sizes; classic startup; ${JSON.parse(fs.readFileSync(path.join(siteDir, 'data/packages.json'), 'utf8')).catalog.package_count} packages; README agent section & install command; 4 WebP plates; 3 lazy clips within budget)`);
