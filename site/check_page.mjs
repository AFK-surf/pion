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
const byIdText = (id) => {
  const m = html.match(new RegExp(`id="${id}"[^>]*>([\\s\\S]*?)<\\/`));
  return m ? text(m[1]).trim() : null;
};

// 1. "At work" & Section 01/02: #aw-data matches benchmarks/agent_eval/results.json, #cas-source, and live fix sample.
const results = JSON.parse(fs.readFileSync(resultsPath, 'utf8'));
const errs = Object.entries(results.dim2_diagnostics.errors);
const casTable = {};
for (const m of html.matchAll(/<div class="cas-row[^"]*"><span class="c-name">([^<]*)<\/span>[\s\S]*?class="c-mb[^"]*">([^<]*)<\/span>[\s\S]*?class="c-time[^"]*">([^<]*)<\/span>/g)) {
  casTable[m[1].toLowerCase()] = { mb: parseFloat(m[2]), ms: parseFloat(m[3].replace(/,/g, '')) };
}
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
  for (const lang of ['pion', 'rust', 'go', 'moonbit']) {
    if (data.median_check_ms[lang] !== results.summary.dim2[lang].median_check_ms) {
      fail(`median check time of ${lang} differs from results.json`);
    }
  }
  for (const lang of ['pion', 'rust', 'go']) {
    const b = data.build[lang], t = casTable[lang];
    if (!b || !t || b.ms !== t.ms || b.mb !== t.mb) {
      fail(`${lang} build in the scene (${JSON.stringify(b)}) differs from the build table (${JSON.stringify(t)})`);
    }
  }
  // Verify the live fix sample matches the split comparison slider in Section 01.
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
  if (!html.includes(`<mark>${data.fix.good}</mark>`) || !html.includes(`<mark>${data.fix.bad}</mark>`)) {
    fail(`Section 01 split slider must show <mark>${data.fix.bad}</mark> and <mark>${data.fix.good}</mark>`);
  }
  if (!html.includes(`<span class="meta-err">${data.fix.code}</span>`)) {
    fail(`Section 01 split slider missing diagnostic code ${data.fix.code}`);
  }
  const medStr = `${results.summary.dim2.pion.median_check_ms.toFixed(1)} ms`;
  if (byIdText('wf-win-time') !== medStr) {
    fail(`Section 01 pill #wf-win-time is ${JSON.stringify(byIdText('wf-win-time'))}, want ${JSON.stringify(medStr)}`);
  }
  // Verify Section 01 Parallel panel (#wf-parallel) numbers strictly match #cas-source.
  const wantParMs = `${Math.round(casTable.pion.ms)} ms`;
  const wantParRatio = `${(casTable.rust.ms / casTable.pion.ms).toFixed(1)}× faster than Rust`;
  const wantRustMb = `${casTable.rust.mb.toFixed(2)} MB`;
  if (byIdText('par-total-ms') !== wantParMs) fail(`#par-total-ms is ${JSON.stringify(byIdText('par-total-ms'))}, want ${JSON.stringify(wantParMs)}`);
  if (byIdText('par-rust-ratio') !== wantParRatio) fail(`#par-rust-ratio is ${JSON.stringify(byIdText('par-rust-ratio'))}, want ${JSON.stringify(wantParRatio)}`);
  const parFoot = byIdText('par-foot') || '';
  if (!parFoot.includes(wantRustMb)) fail(`#par-foot (${JSON.stringify(parFoot)}) missing Rust ${wantRustMb}`);
  // Verify Section 02 static no-JS #ar-checks lists all 12 classes matching results.json.
  const arStaticRows = [...html.matchAll(/<div class="ar-chk mono" data-ar-class="([^"]+)" data-ar-outcome="(\w+)">/g)];
  if (arStaticRows.length !== errs.length) {
    fail(`Section 02 static #ar-checks has ${arStaticRows.length} rows, want ${errs.length}`);
  } else {
    arStaticRows.forEach(([, key, gotOut], idx) => {
      const [wantKey, wantEntry] = errs[idx];
      const wantOut = outcome(wantEntry.pion);
      if (key !== wantKey || gotOut !== wantOut) {
        fail(`Section 02 static check ${idx + 1}: got ${key}/${gotOut}, want ${wantKey}/${wantOut}`);
      }
    });
  }
}

// 2. Compile speed & binary size: #cs-data matches v2-sizes.darwin-arm64.json and build-data hello_bytes.
{
  const m = html.match(/<script type="application\/json" id="cs-data">([\s\S]*?)<\/script>/);
  if (!m) fail('no #cs-data on the page');
  const D = m ? JSON.parse(m[1]) : { race: { '50k': [], '50k-incr': [] }, sizes: [], hello_bytes: 0 };
  const tpl = fs.readFileSync(path.join(siteDir, 'web/index.html'), 'utf8');
  const B = JSON.parse((tpl.match(/<script type="application\/json" id="build-data">([\s\S]*?)<\/script>/) || [, '{}'])[1]);
  const V2 = JSON.parse(fs.readFileSync(path.join(siteDir, '../benchmarks/results/v2-sizes.darwin-arm64.json'), 'utf8'));
  const names = { c: 'C', moonbit: 'MoonBit', zig: 'Zig', rust: 'Rust', go: 'Go', pion: 'Pion' };
  const sum = {};
  for (const e of V2.binary_sizes || []) sum[names[e.lang]] = (sum[names[e.lang]] || 0) + e.stripped_bytes;
  for (const [lang, b] of D.sizes) {
    if (b !== sum[lang]) fail(`${lang}: #cs-data has ${b} bytes, v2-sizes adds up to ${sum[lang]}`);
  }
  if (D.hello_bytes !== B.hello_bytes) fail(`hello_bytes: #cs-data has ${D.hello_bytes}, build-data has ${B.hello_bytes}`);
  const wantRatio = `${(sum.Rust / sum.Pion).toFixed(1)}×`;
  const wantPionAvg = `${(sum.Pion / 3 / 1024).toFixed(1)} KB`;
  const wantRustAvg = `${Math.round(sum.Rust / 3 / 1024)} KB`;
  const wantHelloKb = `${(D.hello_bytes / 1024).toFixed(1)} KB`;
  if (byIdText('m-bin-size') !== wantRatio) fail(`Section 03 #m-bin-size is ${JSON.stringify(byIdText('m-bin-size'))}, want ${JSON.stringify(wantRatio)}`);
  if (byIdText('b-bin-pion') !== wantPionAvg) fail(`Section 03 #b-bin-pion is ${JSON.stringify(byIdText('b-bin-pion'))}, want ${JSON.stringify(wantPionAvg)}`);
  if (byIdText('b-bin-rust') !== wantRustAvg) fail(`Section 03 #b-bin-rust is ${JSON.stringify(byIdText('b-bin-rust'))}, want ${JSON.stringify(wantRustAvg)}`);
  const binDetail = byIdText('m-bin-detail') || '';
  if (!binDetail.includes(wantPionAvg) || !binDetail.includes(wantRustAvg) || !binDetail.includes(`hello: ${wantHelloKb}`)) {
    fail(`Section 03 #m-bin-detail (${JSON.stringify(binDetail)}) must cite ${wantPionAvg}, ${wantRustAvg}, and hello: ${wantHelloKb}`);
  }
}

// 3. Build & disk (Section 03): matches benchmarks/results/ci-loop.linux-x86_64.json totals.rust_7.
{
  const loop = JSON.parse(fs.readFileSync(path.join(siteDir, '../benchmarks/results/ci-loop.linux-x86_64.json'), 'utf8'));
  if (fs.existsSync(path.join(dist, 'assets/ci-day.json'))) fail('obsolete assets/ci-day.json was still emitted');
  const t = loop.totals.rust_7;
  const bx = t.build_only_cold.cargo / t.build_only_cold.pion;
  const dx = t.build_bytes.cargo / t.build_bytes.pion;
  const wantColdRatio = `${bx.toFixed(1)}×`;
  const wantCacheRatio = `${Math.round(dx)}×`;
  const wantColdPion = `${t.build_only_cold.pion.toFixed(2)} s`;
  const wantColdRust = `${t.build_only_cold.cargo.toFixed(1)} s`;
  const wantCachePion = `${(t.build_bytes.pion / 1e6).toFixed(1)} MB`;
  const wantCacheRust = `${(t.build_bytes.cargo / 1e9).toFixed(1)} GB`;
  if (byIdText('m-cold-ratio') !== wantColdRatio) fail(`#m-cold-ratio is ${byIdText('m-cold-ratio')}, want ${wantColdRatio}`);
  if (byIdText('b-cold-pion') !== wantColdPion) fail(`#b-cold-pion is ${byIdText('b-cold-pion')}, want ${wantColdPion}`);
  if (byIdText('b-cold-rust') !== wantColdRust) fail(`#b-cold-rust is ${byIdText('b-cold-rust')}, want ${wantColdRust}`);
  if (byIdText('m-cache-ratio') !== wantCacheRatio) fail(`#m-cache-ratio is ${byIdText('m-cache-ratio')}, want ${wantCacheRatio}`);
  if (byIdText('b-cache-pion') !== wantCachePion) fail(`#b-cache-pion is ${byIdText('b-cache-pion')}, want ${wantCachePion}`);
  if (byIdText('b-cache-rust') !== wantCacheRust) fail(`#b-cache-rust is ${byIdText('b-cache-rust')}, want ${wantCacheRust}`);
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
  const e10 = JSON.parse(read('check-e10.json'));
  if (((e10.diagnostics || [])[0] || {}).code !== 'E_CAPABILITY_MISSING') fail('pionc check . on agent_eval e10 no longer reports E_CAPABILITY_MISSING');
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
for (const [, src] of html.matchAll(/(?:src|data-src-[a-z]+)="\.\/(assets\/[^"]+)"/g)) {
  if (!fs.existsSync(path.join(dist, src))) fail(`page names ${src}, which is not in the build`);
}
for (const plate of [
  'assets/bg-hero-basalt-light.webp',
  'assets/bg-hero-basalt-depth.webp',
  'assets/bg-workflow-horizon-dark.webp',
  'assets/bg-footer-ridges-light.webp',
  'assets/laptop-studio-chassis.webp',
]) {
  if (!fs.existsSync(path.join(dist, plate))) fail(`required visual plate ${plate} is missing from dist`);
}

if (fails.length) {
  for (const f of fails) console.error(`FAIL: ${f}`);
  process.exit(1);
}
console.log(`PASS: page matches its sources (at work: ${errs.length} mistake classes & live fix sample; 7-lib CI build & disk; v2 binary sizes; classic startup; ${JSON.parse(fs.readFileSync(path.join(siteDir, 'data/packages.json'), 'utf8')).catalog.package_count} packages; README agent section & install command; 4 WebP plates)`);
