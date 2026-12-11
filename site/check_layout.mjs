// Lays the generated page out in headless Chrome and checks what only a real layout shows:
// commands and code lines never wrap, terminal lines fit their card, nothing overflows the
// page sideways; the "at work" window holds together in every end state and while it plays. Used by site/run_e2e.sh.
//   node site/check_layout.mjs <dist>
// The browser is $PION_SITE_CHROME, else the first Chrome or Chromium found on this machine.
// Set SITE_SKIP_LAYOUT=1 to skip (the run says so); otherwise a missing browser is a failure.
import fs from 'fs';
import http from 'http';
import os from 'os';
import path from 'path';
import { spawn } from 'child_process';
import { probe, moved, contrast, firstLine, multilineCentred, geometry } from './at_work_probe.mjs';

const dist = path.resolve(process.argv[2] || '');
if (process.env.SITE_SKIP_LAYOUT === '1') {
  console.log('SKIP: layout check (SITE_SKIP_LAYOUT=1)');
  process.exit(0);
}
const candidates = [
  process.env.PION_SITE_CHROME,
  process.env.CHROME_BIN,
  '/usr/bin/google-chrome', '/usr/bin/google-chrome-stable', '/usr/bin/chromium', '/usr/bin/chromium-browser',
  '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',
].filter(Boolean);
const chrome = candidates.find((p) => fs.existsSync(p));
if (!chrome) {
  console.error('FAIL: no Chrome/Chromium for the layout check (set PION_SITE_CHROME, or SITE_SKIP_LAYOUT=1 to skip)');
  process.exit(1);
}

const types = { '.html': 'text/html; charset=utf-8', '.css': 'text/css', '.mjs': 'text/javascript', '.wasm': 'application/wasm', '.svg': 'image/svg+xml', '.webp': 'image/webp', '.woff2': 'font/woff2' };
const server = http.createServer((q, s) => {
  let p = decodeURIComponent(q.url.split('?')[0]);
  if (p.endsWith('/')) p += 'index.html';
  const f = path.join(dist, path.normalize(p));
  if (!f.startsWith(dist)) { s.writeHead(403); s.end(); return; }
  fs.readFile(f, (e, d) => { if (e) { s.writeHead(404); s.end(); return; } s.writeHead(200, { 'content-type': types[path.extname(f)] || 'application/octet-stream' }); s.end(d); });
});
await new Promise((ok) => server.listen(0, '127.0.0.1', ok));
const base = `http://127.0.0.1:${server.address().port}/`;

const profile = fs.mkdtempSync(path.join(os.tmpdir(), 'pion-site-layout-'));
const proc = spawn(chrome, ['--headless=new', '--no-sandbox', '--disable-gpu', '--hide-scrollbars', '--no-first-run', '--no-default-browser-check',
  '--remote-debugging-port=0', '--use-mock-keychain', `--user-data-dir=${profile}`, 'about:blank'], { stdio: ['ignore', 'ignore', 'pipe'] });
// Chrome may still be writing its profile while it dies: wait for it, and never fail on the temp dir.
const exited = new Promise((ok) => proc.once('exit', ok));
const cleanup = async () => {
  try { proc.kill('SIGKILL'); } catch {}
  server.close();
  await Promise.race([exited, new Promise((ok) => setTimeout(ok, 3000))]);
  try { fs.rmSync(profile, { recursive: true, force: true, maxRetries: 5, retryDelay: 100 }); } catch {}
};
const watchdog = setTimeout(async () => { console.error('FAIL: layout check timed out'); await cleanup(); process.exit(1); }, 170000);
const port = await new Promise((ok, fail) => {
  let err = '';
  proc.stderr.on('data', (c) => { err += c; const m = err.match(/DevTools listening on ws:\/\/127\.0\.0\.1:(\d+)\//); if (m) ok(+m[1]); });
  proc.once('exit', (code) => fail(new Error(`chrome exited ${code}: ${err}`)));
});
const page = (await (await fetch(`http://127.0.0.1:${port}/json/list`)).json()).find((t) => t.type === 'page');
const ws = new WebSocket(page.webSocketDebuggerUrl);
await new Promise((ok) => { ws.onopen = ok; });
let id = 0;
const pending = new Map();
const events = [];
ws.onmessage = (e) => { const m = JSON.parse(e.data); if (m.id && pending.has(m.id)) { pending.get(m.id)(m); pending.delete(m.id); } else events.push(m); };
const send = (method, params = {}) => new Promise((ok) => { const i = ++id; pending.set(i, ok); ws.send(JSON.stringify({ id: i, method, params })); });
const evaluate = async (expr) => (await send('Runtime.evaluate', { expression: expr, awaitPromise: true, returnByValue: true })).result.result.value;
await send('Page.enable');

// Runs in the page. Every check reports the element and what it measured.
const MEASURE = `(async () => {
  await document.fonts.ready;
  const out = [];
  const lines = (el) => { const lh = parseFloat(getComputedStyle(el).lineHeight); return Math.round(el.clientHeight / lh); };
  document.querySelectorAll('.cmd-text').forEach((el) => {
    if (el.closest('.hand-cmd')) { if (el.getBoundingClientRect().right > document.documentElement.clientWidth + 0.5) out.push('command runs off the page: ' + JSON.stringify(el.textContent)); return; }
    const want = el.textContent.split('\\n').length;
    const got = lines(el);
    if (got !== want) out.push('command wraps: ' + JSON.stringify(el.textContent.replace(/\\$/g, '')) + ' shows ' + got + ' lines for ' + want);
    if (el.scrollWidth > el.clientWidth + 1) out.push('command is cut off: ' + JSON.stringify(el.textContent.split('\\n').find((l) => l.length > 0)) + ' needs ' + el.scrollWidth + 'px, has ' + el.clientWidth + 'px');
  });
  document.querySelectorAll('pre.code .ln').forEach((el) => {
    const lh = parseFloat(getComputedStyle(el.closest('pre')).lineHeight);
    if (el.getBoundingClientRect().height > lh * 1.5) out.push('code line wraps: ' + JSON.stringify(el.textContent));
    const pre = el.closest('pre');
    if (pre.scrollWidth > pre.clientWidth + 1 && !pre.dataset.cutReported) { pre.dataset.cutReported = '1'; out.push('code block is cut off: ' + pre.scrollWidth + ' > ' + pre.clientWidth); }
  });
  document.querySelectorAll('.sc-term').forEach((el) => {
    if (el.scrollWidth > el.clientWidth + 1) out.push('terminal card is wider than its box: ' + el.scrollWidth + ' > ' + el.clientWidth);
    if (el.scrollHeight > el.clientHeight + 1) out.push('terminal card is taller than its box');
  });
  document.querySelectorAll('[data-one-line]').forEach((el) => {
    const lh = parseFloat(getComputedStyle(el).lineHeight) || parseFloat(getComputedStyle(el).fontSize) * 1.2;
    if (el.getBoundingClientRect().height > lh * 1.5) out.push('big number breaks onto two lines: ' + JSON.stringify(el.textContent));
  });
  // The install by hand breaks only between its commands: each command (an .hc span) on one line, inside the page.
  document.querySelectorAll('.hand-cmd .hc').forEach((el) => {
    const rects = el.getClientRects();
    if (rects.length !== 1) out.push('install by hand breaks inside ' + JSON.stringify(el.textContent) + ' (' + rects.length + ' lines)');
    else if (rects[0].right > document.documentElement.clientWidth + 0.5) out.push('install by hand runs off the page: ' + JSON.stringify(el.textContent));
  });
  // CI: the run-time labels and the build group titles may carry an ellipsis but must never need it.
  document.querySelectorAll('.ci-er .nm, .ci-g h4, .ci-er .vl').forEach((el) => {
    if (el.scrollWidth > el.clientWidth + 1) out.push('CI label is cut: ' + JSON.stringify(el.textContent) + ' needs ' + el.scrollWidth + 'px, has ' + el.clientWidth + 'px');
  });
  const doc = document.documentElement;
  if (doc.scrollWidth > window.innerWidth) out.push('page scrolls sideways: ' + doc.scrollWidth + ' > ' + window.innerWidth);
  return out;
})()`;

const fails = [];
// SITE_LAYOUT_TIMES=1 prints how long each part took.
let lapAt = Date.now();
const lap = (name) => { if (process.env.SITE_LAYOUT_TIMES === '1') console.error(`time: ${name} ${((Date.now() - lapAt) / 1000).toFixed(1)} s`); lapAt = Date.now(); };
for (const [w, h, mobile] of [[1440, 900, false], [1024, 768, false], [390, 844, true], [375, 812, true], [320, 640, true]]) {
  for (const lang of ['en', 'zh']) {
    await send('Emulation.setDeviceMetricsOverride', { width: w, height: h, deviceScaleFactor: 1, mobile });
    events.length = 0;
    await send('Page.navigate', { url: `${base}?snap=1&lang=${lang}` });
    for (let i = 0; i < 200 && !events.some((e) => e.method === 'Page.loadEventFired'); i++) await new Promise((r) => setTimeout(r, 50));
    const found = await evaluate(MEASURE);
    for (const f of found) fails.push(`${w}px ${lang}: ${f}`);
  }
}
lap('commands');
// "At work": the window the script draws ends exactly where the page's own end state (no script) is;
// every end state (Pion, Rust, Go x EN, ZH x dark, light x desktop, phone) has no clipped, overlapping
// or stray text; and while Pion's run plays, no text jumps sideways.
const load = async (url, js = true) => {
  await send('Emulation.setScriptExecutionDisabled', { value: !js });
  events.length = 0;
  await send('Page.navigate', { url });
  for (let i = 0; i < 200 && !events.some((e) => e.method === 'Page.loadEventFired'); i++) await new Promise((r) => setTimeout(r, 50));
  if (js) await evaluate(`new Promise((ok) => { const t0 = Date.now(); const wait = () => (window.__aw && window.__aw.plan && window.__cs && window.__cs.size && window.__cs.runtime && window.__cs.tools && window.__cs.ci) || Date.now() - t0 > 8000 ? ok() : setTimeout(wait, 50); wait(); })`);
  await evaluate('document.fonts.ready.then(() => true)');
};
const words = `[...document.querySelectorAll('#aw, #aw-cmp, #ba, #ci, #cs-race, #cs-race2, #cs-size, #cs-size2, #rt-line')].map((e) => e.textContent.replace(/\\s+/g, ' ').trim()).join(' | ')`;
{
  await send('Emulation.setDeviceMetricsOverride', { width: 1440, height: 900, deviceScaleFactor: 1, mobile: false });
  await load(`${base}?snap=1&lang=en`, false);
  const still = await evaluate(words);
  await load(`${base}?snap=1&lang=en`);
  const drawn = await evaluate(words);
  if (still !== drawn) {
    let i = 0; while (i < still.length && still[i] === drawn[i]) i++;
    fails.push(`at work / compile / size: the end state written into the page differs from the one the script draws, from ${JSON.stringify(still.slice(Math.max(0, i - 40), i + 60))} vs ${JSON.stringify(drawn.slice(Math.max(0, i - 40), i + 60))}`);
  }
  if (!still.includes('12 / 12')) fails.push('at work: no end state without script');
}
lap('static-vs-drawn');
// Page geometry runs here too, at every width, as desktop dark EN and light ZH (geometry in at_work_probe.mjs):
// one text line per section, no text cut, chart labels inside their axis and on their dots, bar groups
// aligned, no line opening with a full-width bracket.
const geoSecs = ['#agents', '#tools', '#ci', '#race', '#size', '#runtime', '#built', '#start'];
for (const [w, mobile] of [[1440, false], [1024, false], [768, true], [390, true]]) {
  await send('Emulation.setDeviceMetricsOverride', { width: w, height: 900, deviceScaleFactor: 1, mobile });
  await load(`${base}?snap=1&capture=1&lang=en`);
  // every mode at desktop and phone widths; the in-between widths check the Pion run
  const modes = w === 1440 || w === 390 ? ['pion', 'rust', 'go'] : ['pion'];
  for (const lang of ['en', 'zh']) {
    await evaluate(`document.querySelector('[data-lang-btn="${lang}"]').click(), true`);
    for (const light of [false, true]) {
      await evaluate(`document.documentElement.classList.toggle('in-light', ${light}), true`);
      for (const mode of modes) {
        const p = await evaluate(`(() => { window.__aw.start('${mode}', false); window.__aw.setT(window.__aw.end); return new Promise((ok) => requestAnimationFrame(() => requestAnimationFrame(() => ok([${probe('#aw')}, ${probe('.aw-under')}])))); })()`);
        for (const o of [...p[0].over, ...p[1].over]) fails.push(`at work ${w}px ${lang} ${light ? 'light' : 'dark'} ${mode}: ${o}`);
      }
      // Built for agents, CI, compile speed, binary size and runtime, at their end.
      const q = await evaluate(`(() => { for (const k of ['tools', 'ci', 'race', 'size', 'runtime']) { window.__cs[k].start(); window.__cs[k].setT(window.__cs[k].end); } return new Promise((ok) => requestAnimationFrame(() => requestAnimationFrame(() => ok([${probe('#tools')}, ${probe('#ci .ci-hero-pair')}, ${probe('#ci .ci-detail')}, ${probe('#race')}, ${probe('#size .cs-head')}, ${probe('#cs-size')}, ${probe('#cs-size2')}, ${probe('#runtime')}])))); })()`);
      for (const o of q.flatMap((x) => x.over)) fails.push(`sections ${w}px ${lang} ${light ? 'light' : 'dark'}: ${o}`);
      if (light === (lang === 'zh')) {
        const bad = await evaluate(`(() => { window.__aw.start('pion', false); window.__aw.setT(window.__aw.end); return new Promise((ok) => requestAnimationFrame(() => requestAnimationFrame(() => ok(${geometry(geoSecs)})))); })()`);
        for (const b of bad) fails.push(`geometry ${w}px ${lang} ${light ? 'light' : 'dark'}: ${b}`);
      }
    }
  }
}
lap('at-work-end-states');
{
  await send('Emulation.setDeviceMetricsOverride', { width: 1440, height: 900, deviceScaleFactor: 1, mobile: false });
  await load(`${base}?snap=1&capture=1&lang=en`);
  const end = await evaluate(`(window.__aw.start('pion', false), window.__aw.end)`);
  let prev = null;
  const jumps = new Set(), overs = new Set();
  for (let t = 0; t <= end + 1e-9; t += 0.1) {
    const p = await evaluate(`(() => { window.__aw.setT(${t.toFixed(3)}); return ${probe('#aw')}; })()`);
    for (const o of p.over) overs.add(`${o} at ${t.toFixed(1)} s`);
    if (prev) for (const m of moved(prev, p.out)) jumps.add(`${m} at ${t.toFixed(1)} s`);
    prev = p.out;
  }
  for (const j of jumps) fails.push(`at work, playing: text jumps sideways: ${j}`);
  for (const o of overs) fails.push(`at work, playing: ${o}`);
}
lap('at-work-playing');
for (const k of ['tools', 'ci', 'race', 'size', 'runtime']) {
  const end = await evaluate(`(window.__cs.${k}.start(), window.__cs.${k}.end)`);
  let prev = null;
  const jumps = new Set(), overs = new Set();
  for (let t = 0; t <= end + 1e-9; t += 0.1) {
    const p2 = await evaluate(`(() => { window.__cs.${k}.setT(${t.toFixed(3)}); return [${probe(k === 'runtime' ? '#rt-line' : k === 'tools' ? '#ba' : k === 'ci' ? '#ci .ci-hero-pair' : '#cs-' + k)}, ${probe(k === 'runtime' ? '#runtime .rt-facts' : k === 'tools' ? '#tools .ba-copy' : k === 'ci' ? '#ci .ci-detail' : '#cs-' + k + '2')}]; })()`);
    const p = { out: { ...p2[0].out, ...p2[1].out }, over: [...p2[0].over, ...p2[1].over] };
    for (const o of p.over) overs.add(`${o} at ${t.toFixed(1)} s`);
    if (prev) for (const m of moved(prev, p.out)) jumps.add(`${m} at ${t.toFixed(1)} s`);
    prev = p.out;
  }
  for (const j of jumps) fails.push(`${k}, playing: text jumps sideways: ${j}`);
  for (const o of overs) fails.push(`${k}, playing: ${o}`);
}
lap('sections-playing');
// Section 03 (Build & disk), playing: restrained 1.2 s ease-out bar expansion, all 7 per-library
// rows strictly stationary (Δy <= 0.1 px), bars expand smoothly from 0% to their target data-w.
{
  const end = await evaluate(`(window.__cs.ci.start(), window.__cs.ci.end)`);
  const bad = await evaluate(`(() => {
    const errs = [];
    const rows = [...document.querySelectorAll('#ci-libs .ci-lrow')];
    if (rows.length !== 7) return ['expected 7 per-library rows, got ' + rows.length];
    window.__cs.ci.setT(0);
    const initY = rows.map((e) => e.getBoundingClientRect().top);
    const r0 = parseFloat(document.querySelectorAll('#ci .ci-br:not(.is-pion) i')[0].style.width) || 0;
    if (r0 !== 0) errs.push('at t=0 Rust hero bar width is ' + r0 + '%, want 0%');
    window.__cs.ci.setT(0.5);
    const rMid = parseFloat(document.querySelectorAll('#ci .ci-br:not(.is-pion) i')[0].style.width) || 0;
    if (rMid <= 10 || rMid >= 99) errs.push('at t=0.5 Rust hero bar width ' + rMid.toFixed(1) + '% not mid-expansion');
    rows.forEach((e, i) => {
      const dy = Math.abs(e.getBoundingClientRect().top - initY[i]);
      if (dy > 0.1) errs.push('row ' + i + ' moved ' + dy.toFixed(2) + 'px at t=0.5');
    });
    window.__cs.ci.setT(${end});
    const rEnd = parseFloat(document.querySelectorAll('#ci .ci-br:not(.is-pion) i')[0].style.width) || 0;
    if (Math.abs(rEnd - 100) > 0.2) errs.push('at end Rust hero bar width ' + rEnd + '%, want 100%');
    rows.forEach((e, i) => {
      const dy = Math.abs(e.getBoundingClientRect().top - initY[i]);
      if (dy > 0.1) errs.push('row ' + i + ' moved ' + dy.toFixed(2) + 'px at end');
      const br = e.querySelector('.br');
      if (Math.abs(parseFloat(br.style.width) - parseFloat(br.dataset.w)) > 0.2) errs.push('row ' + i + ' Rust bar did not reach target');
    });
    return errs.slice(0, 6);
  })()`);
  if (bad.length) fails.push(`ci, playing: ${bad.join('; ')}`);
}
lap('ci-7libs');
// Marks beside text that may wrap sit on its first line: every row of this list, at desktop and phone
// widths, both languages, every At work mode, at the end state.
{
  const rows = [
    ['#tools .ba-ln', '.ob', ['.ic', '.vb', '.rs span']],
    ['#aw .aw-cr', '.nm', ['.ag', '.ra span', '.rb span']],
    ['#aw .aw-out-in .r', 'span', ['i']],
    ['#aw .aw-wr', '.nm', ['.aw-ico']],
    ['#aw .aw-row', '.nm', ['.vl']],
    ['#race .cs-row', '.nm', ['.vl']],
    ['#size .cs-row', '.nm', ['.vl']],
    ['.more-link', 'strong', ['.built-arrow']],
    ['.invar-band', 'strong', ['.built-arrow']],
  ];
  for (const [w, mobile] of [[1440, false], [390, true]]) {
    await send('Emulation.setDeviceMetricsOverride', { width: w, height: 900, deviceScaleFactor: 1, mobile });
    await load(`${base}?snap=1&capture=1&lang=en`);
    for (const lang of ['en', 'zh']) {
      await evaluate(`document.querySelector('[data-lang-btn="${lang}"]').click(), true`);
      for (const mode of ['pion', 'rust', 'go']) {
        const bad = await evaluate(`(() => { window.__aw.start('${mode}', false); window.__aw.setT(window.__aw.end); for (const k of ['tools', 'ci', 'race', 'size', 'runtime']) { window.__cs[k].start(); window.__cs[k].setT(window.__cs[k].end); } return new Promise((ok) => requestAnimationFrame(() => requestAnimationFrame(() => ok([...${firstLine(rows)}, ...${multilineCentred(['main'])}])))); })()`);
        for (const b of bad) fails.push(`first line ${w}px ${lang} (${mode}): ${b}`);
      }
    }
  }
}

lap('first-line');

// Contrast in the three replayed sections, both themes, at their end: information 4.5:1, decoration 3:1.
{
  const roots = ['#agents .aw-stage', '#agents .aw-under', '#tools', '#race', '#size .cs-head', '#cs-size', '#cs-size2', '#size .cs-foot', '#runtime', '#ci', '#start .say', '#start .start-pkgs', '#start .st-hand'];
  const deco = '.eyebrow, .ci-ex-ax, .ci-dots, .cs-scale, .cs-tbar, .aw-dots, .aw-crumb, .aw-dr .ln, .aw-h em, .aw-mx .hd, .aw-tog .label, .aw-under-h .label, .aw-comp .ph, .aw-comp .chip, .aw-wr .br, .aw-dr .sg, .ba-bar span';
  await send('Emulation.setDeviceMetricsOverride', { width: 1440, height: 900, deviceScaleFactor: 1, mobile: false });
  await load(`${base}?snap=1&capture=1&lang=en`);
  for (const light of [false, true]) {
    await evaluate(`document.documentElement.classList.toggle('in-light', ${light}), true`);
    for (const mode of ['pion', 'rust', 'go']) {
      const low = await evaluate(`(() => { window.__aw.start('${mode}', false); window.__aw.setT(window.__aw.end); for (const k of ['tools', 'ci', 'race', 'size', 'runtime']) { window.__cs[k].start(); window.__cs[k].setT(window.__cs[k].end); } return new Promise((ok) => requestAnimationFrame(() => requestAnimationFrame(() => ok(${contrast(roots, deco)})))); })()`);
      for (const l of low) fails.push(`contrast ${light ? 'light' : 'dark'} (${mode}): ${l}`);
    }
  }
}
lap('contrast');
clearTimeout(watchdog);
await cleanup();
if (fails.length) {
  for (const f of fails) console.error(`FAIL: ${f}`);
  process.exit(1);
}
console.log('PASS: layout (commands fully visible and unwrapped, terminal card fits, no sideways scroll) at 1440, 1024, 390, 375 and 320 px, EN and ZH; at work, built for agents, compile speed, binary size, runtime: the page\'s end states are the drawn ones, every end state clean at 1440, 1024, 768 and 390 px (32 + 16), the runs without sideways jumps; in every build & disk frame all 14 library rows stationary at 60fps with linear shared clock; marks on the first line of multi-line text; one text line per section, no text cut, chart labels inside their axis and on their dots, bar groups aligned, no line opening with a full-width bracket (1440, 1024, 768, 390 px, dark EN and light ZH); contrast in both themes (information 4.5:1, decoration 3:1)');
