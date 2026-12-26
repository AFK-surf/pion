// Checks the generated pages against their sources. Used by site/run_e2e.sh.
//   node site/check_page.mjs <dist> <site dir> <tool outputs dir>
// Fails (exit 1) when anything a page says drifts from where it was measured or written.
import fs from 'fs';
import path from 'path';

const [dist, siteDir, toolsDir] = process.argv.slice(2);
const root = path.join(siteDir, '..');
const read = (...p) => fs.readFileSync(path.join(...p), 'utf8');
const json = (...p) => JSON.parse(read(...p));
const home = read(dist, 'index.html');
const invar = read(dist, 'invar/index.html');
const fails = [];
const fail = (msg) => fails.push(msg);

const unescape = (s) => s.replace(/&lt;/g, '<').replace(/&gt;/g, '>').replace(/&quot;/g, '"').replace(/&#39;/g, "'").replace(/&amp;/g, '&');
const text = (s) => unescape(s.replace(/<[^>]*>/g, ''));

// 1. The race and the table, worked out here from the results' own files.
{
  const builds = json(siteDir, 'data/builds.json').race;
  const langs = ['Pion', 'Go', 'Rust'];
  const ms = (key, lang) => builds[key].find((r) => r[0] === lang)[2];
  const five = langs.map((l) => ms('50k-five', l));
  const race = (home.match(/data-race='([^']*)'/) || [])[1];
  if (JSON.stringify(JSON.parse(race || 'null')) !== JSON.stringify(five)) fail(`the race runs ${race}, builds.json has ${JSON.stringify(five)}`);
  const lanes = [...home.matchAll(/<div class="lane"[^>]*><span>([^<]*)<\/span><b>([^<]*)<\/b>/g)].map((m) => [m[1], m[2]]);
  const said = (x) => (x >= 1000 ? `${(x / 1000).toFixed(2)} s` : `${Math.round(x)} ms`);
  if (JSON.stringify(lanes) !== JSON.stringify(langs.map((l, i) => [l, said(five[i])]))) fail(`the race's lanes say ${JSON.stringify(lanes)}`);

  // The same builds as the root README tells them.
  const bench = read(root, 'README.md').replace(/,(?=\d{3})/g, '');
  for (const key of Object.keys(builds)) for (const l of langs) {
    if (!bench.includes(ms(key, l).toFixed(1))) fail(`builds.json ${key} ${l} ${ms(key, l)} ms is not in README.md`);
  }

  const pairs = json(root, 'benchmarks/results/ci-loop.linux-x86_64.json').per_library.pairs;
  const go = pairs.find((p) => p.id === 'toml_go'), rust = pairs.find((p) => p.id === 'toml_rs');
  const sides = [go.pion, go.other, rust.other];
  const sizes = json(root, 'benchmarks/results/v2-sizes.darwin-arm64.json').binary_sizes;
  const runs = json(root, 'benchmarks/results/classic.linux-x86_64.json').execution;
  const t = (x) => (x >= 1000 ? `${(x / 1000).toFixed(2)} s` : `${x.toFixed(1)} ms`);
  const s = (x) => (x < 1 ? `${Math.round(x * 1000)} ms` : `${x.toFixed(1)} s`);
  const mb = (x) => { const m = x / 1024 / 1024; return `${m.toFixed(m >= 100 ? 0 : m >= 10 ? 1 : 2)} MB`; };
  const size = (l) => {
    const of = sizes.filter((x) => x.lang === l).map((x) => x.stripped_bytes);
    const kb = of.reduce((a, b) => a + b, 0) / of.length / 1024;
    return kb >= 1024 ? `${(kb / 1024).toFixed(1)} MB` : `${Math.round(kb)} KB`;
  };
  const low = langs.map((l) => l.toLowerCase());
  const want = [
    langs.map((l) => t(ms('50k-incr', l))),
    langs.map((l) => t(ms('50k', l))),
    sides.map((x) => s(x.build_only_cold.median_s)),
    sides.map((x) => mb(x.build_bytes_cold)),
    low.map(size),
    low.map((l) => `${runs.find((r) => r.bench === 'hello_startup' && r.lang === l).min_ms.toFixed(2)} ms`),
  ];
  const got = [...home.matchAll(/<tr><th scope="row"[^>]*>[^<]*<\/th>(.*?)<\/tr>/g)].map((m) => [...m[1].matchAll(/<td>([^<]*)<\/td>/g)].map((c) => c[1]));
  if (JSON.stringify(got) !== JSON.stringify(want)) fail(`the table says ${JSON.stringify(got)}, the results say ${JSON.stringify(want)}`);
}

// 2. How many packages there are, in both languages, and which ones the rows name.
{
  const { catalog } = json(siteDir, 'data/packages.json');
  const n = catalog.packages.length;
  if (catalog.package_count !== n) fail(`catalog snapshot: package_count ${catalog.package_count}, list ${n}`);
  if (!home.includes(`<strong>${n} packages, all written in Pion`) || !home.includes(`<strong>${n} 个现成的包`)) fail(`the packages section does not say ${n} packages in English and Chinese`);
  // Each row names packages of one category, and every category has its row.
  const category = new Map(catalog.packages.map((p) => [p.name, p.category]));
  const rows = [...(home.match(/id="packages">[\s\S]*?<\/section>/) || [''])[0].matchAll(/<dt[^>]*>([^<]*)<\/dt><dd>([^<]*)<\/dd>/g)].map(([, name, list]) => [name, [...new Set(list.split(', ').map((p) => category.get(p) || `no package ${p}`))]]);
  for (const [name, of] of rows) if (of.length !== 1 || of[0].startsWith('no package')) fail(`the packages row ${JSON.stringify(name)} mixes or misses: ${of.join(', ')}`);
  const shown = JSON.stringify(rows.map(([, of]) => of[0]).sort()), all = JSON.stringify([...new Set(category.values())].sort());
  if (shown !== all) fail(`the packages rows show ${shown}, the catalog has ${all}`);
}

// 3. What the page hands over: the README's "For agents" section, the prompt and the install command.
{
  const usage = read(toolsDir, 'help.txt').split('\n').map((l) => l.trim()).filter((l) => l.startsWith('pionc '));
  const install = read(root, 'scripts/install.sh');
  const sec = (read(root, 'README.md').match(/^## For agents\n([\s\S]*?)\n## /m) || [])[1] || '';
  if (!sec) fail('README.md has no "## For agents" section');
  const PATH_LINE = 'export PATH="$HOME/.pion/bin:$PATH"';
  const hasCmd = (cmd) => {
    const [sub, ...flags] = cmd.split(' ').slice(1);
    const line = usage.find((u) => u.split(' ')[1].split('|').includes(sub));
    return !!line && flags.every((f) => line.includes(f));
  };
  const here = (f) => fs.existsSync(path.join(root, f));
  const named = [...sec.matchAll(/`([^`]+)`/g)].flatMap((m) => m[1].split(' && '));
  for (const part of named) {
    if (part.startsWith('pionc ')) { if (!hasCmd(part)) fail(`README "For agents" names ${part}, which pionc --help does not have`); }
    else if (part.startsWith('sh ')) { if (!here(part.slice(3))) fail(`README "For agents" runs ${part}, which is not in the repository`); }
    else if (part.startsWith('export PATH=')) { if (part !== PATH_LINE || !install.includes('export PATH=\\"$PREFIX/bin:\\$PATH\\"') || !install.includes('PREFIX="${HOME:-/tmp}/.pion"')) fail(`README "For agents" sets ${part}, not the PATH line scripts/install.sh prints`); }
    else if (part.startsWith('git clone ')) { if (part !== 'git clone https://github.com/AFK-surf/pion') fail(`README "For agents" clones ${part}`); }
    else if (part === 'cd pion') {}
    else if (/^[\w./-]+\.\w+$/.test(part)) { if (!here(part)) fail(`README "For agents" names ${part}, which is not in the repository`); }
    else fail(`README "For agents" names ${part}, which this check does not know how to verify`);
  }
  for (const [, href] of sec.matchAll(/\]\(([^)]+)\)/g)) {
    if (!/^https:/.test(href) && !here(href)) fail(`README "For agents" links ${href}, which is not in the repository`);
  }
  for (const must of ['sh scripts/install.sh', PATH_LINE, 'BEST_PRACTICES.md', 'pionc docs', 'pionc check --json', 'pionc search', 'pionc add']) {
    if (!named.includes(must)) fail(`README "For agents" no longer names ${must}`);
  }
  const prompt = home.match(/id="prompt" data-zh="([^"]*)">([^<]*)</) || [];
  for (const raw of [prompt[1], prompt[2]]) {
    if (!raw || !raw.includes('README') || !raw.includes('https://github.com/AFK-surf/pion')) fail(`the prompt ${JSON.stringify(raw)} must name the README and the repository`);
    else if (/[`*]/.test(raw)) fail(`the prompt ${JSON.stringify(raw)} must copy as plain text`);
  }
  const cli = text((home.match(/id="cli">([^<]*)</) || [])[1] || '');
  const want = `git clone https://github.com/AFK-surf/pion && cd pion && sh scripts/install.sh && ${PATH_LINE}`;
  if (cli !== want) fail(`the install command is ${JSON.stringify(cli)}, want ${JSON.stringify(want)}`);
  // The commands the questions name.
  for (const [, c] of home.matchAll(/<code>(pionc [^<]*)<\/code>/g)) if (!hasCmd(c)) fail(`the page names ${c}, which pionc --help does not have`);
}

// 4. The commands run_e2e.sh ran offline still answer.
{
  if (!(json(toolsDir, 'query-callers.json').callers || []).length) fail('pionc query callers examples/text_stats returned no callers');
  if (!/^== world\/fs_read/.test(read(toolsDir, 'docs-fs_read.txt'))) fail('pionc docs fs_read no longer starts with == world/fs_read');
}

// 5. Words: everything said in English is said in Chinese, and neither page sets a middle dot or an em dash.
for (const [name, html] of [['/', home], ['/invar/', invar]]) {
  if (/[·—]/.test(html)) fail(`${name} has a middle dot or an em dash`);
  const body = html.slice(html.indexOf('<body>')).replace(/<script>[\s\S]*?<\/script>/g, '');
  for (const [, attrs, inner] of body.matchAll(/<(?:p|h1|h2|summary|td|th)\b([^>]*)>([^<]+)</g)) {
    if (/[a-z]{3}/i.test(inner) && !/data-zh=/.test(attrs) && !/id="cli"|class="cmd"/.test(attrs) && !/scope="col"/.test(attrs)) fail(`${name} says ${JSON.stringify(inner.trim())} in English alone`);
  }
  for (const [, attrs, inner] of body.matchAll(/<(?:div|span|b)\b([^>]*)>([^<]+)</g)) {
    if (/^[^A-Z]*[A-Z]?[a-z]+ [a-z]/.test(inner) && !/data-zh=/.test(attrs)) fail(`${name} draws ${JSON.stringify(inner.trim())} in English alone`);
  }
  for (const [, zh] of html.matchAll(/data-zh="([^"]*)"/g)) if (!zh.trim()) fail(`${name} has an empty Chinese text`);
}

// 6. Files: every one a page names is in the build, and every one in web/assets and web/mocks is used.
{
  const pages = [['', home], ['invar', invar]];
  const used = new Set();
  for (const [dir, html] of pages) {
    for (const [, u] of html.matchAll(/(?:src|href)="(\.{1,2}\/[^"?#]*)/g)) {
      const f = path.join(dist, dir, u);
      const file = u.endsWith('/') ? path.join(f, 'index.html') : f;
      if (!fs.existsSync(file)) fail(`${dir || '/'} names ${u}, which is not in the build`);
      used.add(path.basename(file));
    }
    // Also what only the other language, the dark look or a playing clip asks for.
    const more = [...html.matchAll(/data-shot="([^"]+)"/g), ...html.matchAll(/\.\/assets\/([\w.-]+)/g)];
    for (const [, f] of more) {
      if (!fs.existsSync(path.join(dist, 'assets', f))) fail(`${dir || '/'} names ${f}, which is not in the build`);
      used.add(f);
    }
    // The picture a link is shown with: asked for whole, from outside, and as big as the page says.
    const say = (k) => html.match(new RegExp(`<meta property="og:image${k}" content="([^"]+)">`))?.[1] ?? '';
    const pic = say('').match(/^https:\/\/pion\.run\/assets\/([\w-]+\.png)(?:\?v=\d+)?$/)?.[1];
    if (!pic || !fs.existsSync(path.join(dist, 'assets', pic))) fail(`${dir || '/'} has no link picture in the build`);
    else {
      const b = fs.readFileSync(path.join(dist, 'assets', pic));
      if (`${b.readUInt32BE(16)}x${b.readUInt32BE(20)}` !== `${say(':width')}x${say(':height')}`) fail(`${pic} is not as big as ${dir || '/'} says`);
      used.add(pic);
    }
  }
  for (const [, f] of read(dist, 'styles.css').matchAll(/assets\/([^)"']+)/g)) used.add(f);
  for (const f of fs.readdirSync(path.join(siteDir, 'web/assets'))) {
    if (!fs.existsSync(path.join(dist, 'assets', f))) fail(`web/assets/${f} is not shipped (delete it or use it)`);
    else if (!used.has(f)) fail(`web/assets/${f} is shipped, and nothing names it`);
  }
  for (const f of fs.readdirSync(path.join(siteDir, 'web/mocks'))) {
    if (!home.includes(read(siteDir, 'web/mocks', f))) fail(`web/mocks/${f} is not on the home page (delete it or name it in showcase.json)`);
  }
}

if (fails.length) {
  for (const f of fails) console.error(`FAIL: ${f}`);
  process.exit(1);
}
console.log('PASS: the pages match their sources (race, table, package count, README agent section, install command, both languages, files)');
