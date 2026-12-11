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
  // The full scene sits in a closed <details> under the fix example: every check here opens it first.
  if (js) await evaluate(`document.getElementById('aw-live').open = true`);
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
    ['.sc-card', 'h3', ['.built-arrow']],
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

// "At work" opens on one real fix: the misspelled field beside Pion's fix and the measured line, at its
// end state on one line each, inside the page, with the full scene folded under it (on a phone the fix,
// the check and the button that opens the scene fit the first screen of the section). Opened, the scene
// plays only while its transcript shows, waits when scrolled back up, settles once scrolled past, fills
// the comparison when scrolled to, re-lays on a new width (a narrower column, the phone turned), and
// closing and opening again keeps it working.
{
  const settle2 = (js) => `new Promise((ok) => requestAnimationFrame(() => requestAnimationFrame(() => ok(${js}))))`;
  const go = async (url, open = false) => {
    events.length = 0;
    await send('Page.navigate', { url });
    for (let i = 0; i < 200 && !events.some((e) => e.method === 'Page.loadEventFired'); i++) await new Promise((r) => setTimeout(r, 50));
    await evaluate(`document.documentElement.style.scrollBehavior = 'auto', document.fonts.ready.then(() => true)`);
    if (open) await evaluate(`document.getElementById('aw-live').open = true`);
  };
  // The example's end: one line, the corrected word in its own colour and nowhere else, the dash gone, the
  // status line saying the check passed; what a copy gets is the corrected line.
  const example = `(() => { const out = [];
    const ex = document.querySelector('#agents .awx'), c = ex.querySelector('.awx-code'), cs = (q) => getComputedStyle(ex.querySelector(q));
    const lh = parseFloat(getComputedStyle(c).lineHeight); if (c.getBoundingClientRect().height > lh * 1.5) out.push('the line wraps: ' + c.textContent);
    if (c.getBoundingClientRect().right > innerWidth - 8) out.push('the line runs off the page: ' + c.textContent);
    ex.querySelectorAll('.awx-ch').forEach((ch) => { const m = new DOMMatrixReadOnly(getComputedStyle(ch).transform); if (Math.abs(m.e) > 0.01 || Math.abs(m.f) > 0.01) out.push('a letter is not in place: ' + ch.textContent); if (getComputedStyle(ch).color === cs('.awx-bad').color) out.push('a letter is still red: ' + ch.textContent); });
    if (+getComputedStyle(ex.querySelector('.awx-slot'), '::after').opacity !== 0) out.push('the dash is still there');
    if (+cs('.awx-ok').opacity !== 1 || +cs('.awx-bad').opacity !== 0) out.push('the status line does not say the check passed');
    const copy = c.cloneNode(true); copy.querySelectorAll('[aria-hidden]').forEach((n) => n.remove());
    const fix = JSON.parse(document.getElementById('aw-data').textContent).fix; if (copy.textContent !== fix.prefix + fix.good) out.push('a copy reads ' + copy.textContent);
    return out; })()`;
  for (const [w, h] of [[1440, 900], [1024, 768], [390, 844], [375, 812], [320, 640]]) {
    await send('Emulation.setDeviceMetricsOverride', { width: w, height: h, deviceScaleFactor: 1, mobile: w < 900 });
    for (const lang of ['en', 'zh']) {
      for (const js of [true, false]) {
        await send('Emulation.setScriptExecutionDisabled', { value: !js });
        await go(`${base}?snap=1&lang=${lang}`);
        const tag = `fix example ${w}px ${lang}${js ? '' : ' without script'}`;
        const r = await evaluate(`[${example}, ${probe('#agents .awx')}, ${probe('#agents .awx-sum')}, document.getElementById('aw-live').open]`);
        for (const o of [...r[0], ...r[1].over, ...r[2].over]) fails.push(`${tag}: ${o}`);
        if (r[3]) fails.push(`${tag}: the full scene must start folded`);
        if (js && w <= 390 && h >= 812) {
          const fit = await evaluate(`(() => { const top = document.querySelector('#agents .aw-head').getBoundingClientRect().top, b = document.querySelector('#aw-live > summary').getBoundingClientRect().bottom; return { need: b - top, have: innerHeight - document.querySelector('.topbar').getBoundingClientRect().height }; })()`);
          if (fit.need > fit.have) fails.push(`${tag}: title, fix, measured line and the button need ${fit.need.toFixed(0)}px, the screen under the nav has ${fit.have.toFixed(0)}px`);
        }
      }
    }
  }
  await send('Emulation.setScriptExecutionDisabled', { value: false });
  // Played in once the line and its status are both in view below the top bar, not before, coming from
  // above or from below; meanwhile the task and the line are there, its letters where the mistake had
  // them; nothing around it moves. A screen too short to hold it shows the end at once.
  const pairState = `(() => { const e = document.querySelector('#agents .awx'), op = (q) => +getComputedStyle(e.querySelector(q)).opacity, r = e.querySelector('.awx-pair').getBoundingClientRect();
    const moved = [...e.querySelectorAll('.awx-ch')].every((ch) => Math.abs(new DOMMatrixReadOnly(getComputedStyle(ch).transform).e) > 1);
    return { ok: op('.awx-ok'), bad: op('.awx-bad'), task: op('.awx-task'), line: op('.awx-code'), moved, top: r.top, bottom: r.bottom, bar: document.querySelector('.topbar').getBoundingClientRect().bottom, h: innerHeight }; })()`;
  const fixed = `[...document.querySelectorAll('#agents .awx .awx-code, #agents .awx .awx-st, #agents .awx .awx-task')].map((n) => n.getBoundingClientRect().top + scrollY)`;
  const wait = (ms) => evaluate(`new Promise((ok) => setTimeout(ok, ${ms}))`);
  const until = (cond, ms = 4000) => evaluate(`new Promise((ok) => { const t0 = performance.now(); const f = () => { let v = false; try { v = ${cond}; } catch {} if (v || performance.now() - t0 > ${ms}) ok(!!v); else setTimeout(f, 30); }; f(); })`);
  const placePair = (js) => evaluate(`(() => { const r = document.querySelector('#agents .awx-pair').getBoundingClientRect(), bar = document.querySelector('.topbar').getBoundingClientRect().bottom; scrollTo(0, scrollY + (${js})); return true; })()`);
  await send('Emulation.setDeviceMetricsOverride', { width: 390, height: 844, deviceScaleFactor: 1, mobile: true });
  for (const [dir, start, part] of [['from above', '0', 'r.top - (innerHeight - 60)'], ['from below', 'r.bottom + 600', 'r.bottom - bar - 30']]) {
    await go(`${base}?lang=zh`);
    await placePair(start); await wait(300);
    const x0 = await evaluate(fixed);
    await placePair(part); await wait(2000);
    const w8 = await evaluate(pairState);
    if (!(w8.ok === 0 && w8.bad === 1 && w8.task === 1 && w8.line === 1 && w8.moved && (w8.top < w8.bar || w8.bottom > w8.h))) fails.push(`fix example ${dir}: only partly in view it must wait, its letters where the mistake had them: ${JSON.stringify(w8)}`);
    await placePair('r.top - bar - 40'); await wait(2400);
    for (const o of await evaluate(example)) fails.push(`fix example ${dir}, played in: ${o}`);
    const x1 = await evaluate(fixed);
    if (JSON.stringify(x0) !== JSON.stringify(x1)) fails.push(`fix example ${dir}: its lines moved ${JSON.stringify(x0)} → ${JSON.stringify(x1)}`);
  }
  // Frame by frame through the run (its animations held and stepped by 10 ms): the two letters keep
  // 0.88ch apart across or 0.78em apart up and down at every moment, the line never wraps, and nothing
  // else on it moves. Then the button plays it again from the start.
  for (const [w, h] of [[390, 844], [1440, 900]]) {
    await send('Emulation.setDeviceMetricsOverride', { width: w, height: h, deviceScaleFactor: 1, mobile: w < 900 });
    await go(`${base}?lang=en`);
    await placePair('r.top - bar - 40');
    await until(`document.querySelector('#agents .awx').classList.contains('is-play') && document.querySelector('#agents .awx').getAnimations({ subtree: true }).length > 0`, 3000);
    const steps = await evaluate(`(() => { const ex = document.querySelector('#agents .awx'), c = ex.querySelector('.awx-code'), slot = ex.querySelector('.awx-slot'), chs = [...ex.querySelectorAll('.awx-ch')];
      if (!ex.classList.contains('is-play')) return ['it has not started'];
      const anims = ex.getAnimations({ subtree: true }); anims.forEach((a) => a.pause());
      const em = parseFloat(getComputedStyle(c).fontSize), chw = slot.getBoundingClientRect().width / chs.length, lh = parseFloat(getComputedStyle(c).lineHeight);
      const still = () => [c.getBoundingClientRect().height, slot.getBoundingClientRect().left, ex.querySelector('.awx-p').getBoundingClientRect().left, c.lastChild.nodeType === 3 ? c.getBoundingClientRect().right : 0, ex.querySelector('.awx-st').getBoundingClientRect().top].map((v) => Math.round(v * 10) / 10).join();
      const base = still(), out = [];
      for (let t = 0; t <= 2100; t += 10) {
        anims.forEach((a) => { a.currentTime = t; });
        const m = chs.map((ch) => new DOMMatrixReadOnly(getComputedStyle(ch).transform));
        const across = Math.abs(chw + m[1].e - m[0].e) / chw, upDown = Math.abs(m[0].f - m[1].f) / em;
        if (across < 0.88 - 1e-3 && upDown < 0.78 - 1e-3) out.push(t + ' ms: the letters meet (' + across.toFixed(2) + 'ch across, ' + upDown.toFixed(2) + 'em apart)');
        if (c.getBoundingClientRect().height > lh * 1.5) out.push(t + ' ms: the line wraps');
        if (still() !== base) out.push(t + ' ms: the line or the status moved: ' + base + ' → ' + still());
      }
      anims.forEach((a) => a.finish());
      return out.slice(0, 6); })()`);
    for (const o of steps) fails.push(`fix example ${w}px, frame by frame: ${o}`);
    await evaluate(`(document.querySelector('#agents .awx-again').click(), true)`);
    const again = await evaluate(pairState);
    if (!(again.moved && again.bad === 1 && again.ok === 0)) fails.push(`fix example ${w}px: the button does not start it again: ${JSON.stringify(again)}`);
    await wait(2400);
    for (const o of await evaluate(example)) fails.push(`fix example ${w}px, played again: ${o}`);
  }
  await send('Emulation.setDeviceMetricsOverride', { width: 390, height: 120, deviceScaleFactor: 1, mobile: true });
  await go(`${base}?lang=en`);
  await placePair('r.top - bar - 10'); await wait(150);
  for (const o of await evaluate(example)) fails.push(`fix example on a 120px-high screen (it does not fit): ${o}`);
  if (await evaluate(`document.querySelector('#agents .awx').classList.contains('is-armed')`)) fails.push('fix example on a 120px-high screen: armed although it cannot be seen whole');
  // The full scene, opened: a new width inside the stacked window lays it out as a fresh load at that width does.
  const rowsApart = `(() => { const rs = [...document.querySelectorAll('#aw .aw-cr')].map((r) => r.getBoundingClientRect()); const ck = document.querySelector('#aw .aw-ck').getBoundingClientRect(); const bad = [];
    for (let i = 1; i < rs.length; i++) if (rs[i].top < rs[i - 1].bottom - 0.5) bad.push('check rows ' + i + ' and ' + (i + 1) + ' overlap');
    if (rs.length && rs.at(-1).bottom > ck.bottom + 0.5) bad.push('the last check row runs out of its list'); return bad; })()`;
  for (const lang of ['en', 'zh']) {
    const lay = `[${probe('#aw')}.over.sort(), ${rowsApart}, (() => { const last = document.querySelector('#aw .aw-txi').lastElementChild.getBoundingClientRect(), box = document.querySelector('#aw .aw-tx').getBoundingClientRect(); return last.bottom <= box.bottom + 0.5 && last.top >= box.top - 0.5; })(), [...document.querySelectorAll('#aw .aw-cr, #aw .aw-it')].map((n) => Math.round(n.getBoundingClientRect().height))]`;
    const fresh = {};
    for (const [w, h] of [[320, 640], [844, 390], [390, 844]]) {
      await send('Emulation.setDeviceMetricsOverride', { width: w, height: h, deviceScaleFactor: 1, mobile: true });
      await load(`${base}?snap=1&capture=1&lang=${lang}`);
      fresh[w] = await evaluate(`(() => { window.__aw.start('pion', false); window.__aw.setT(window.__aw.end); return ${settle2(lay)}; })()`);
    }
    await send('Emulation.setDeviceMetricsOverride', { width: 430, height: 932, deviceScaleFactor: 1, mobile: true });
    await load(`${base}?snap=1&capture=1&lang=${lang}`);
    await evaluate(`(window.__aw.start('pion', false), window.__aw.setT(window.__aw.end), true)`);
    for (const [w, h] of [[320, 640], [844, 390], [390, 844]]) {
      await send('Emulation.setDeviceMetricsOverride', { width: w, height: h, deviceScaleFactor: 1, mobile: true });
      const r = await evaluate(settle2(lay));
      const tag = `at work ${lang} 430px → ${w}×${h}`;
      if (JSON.stringify(r[0]) !== JSON.stringify(fresh[w][0])) fails.push(`${tag}: after the resize ${JSON.stringify(r[0])}, a fresh load ${JSON.stringify(fresh[w][0])}`);
      if (JSON.stringify(r[3]) !== JSON.stringify(fresh[w][3])) fails.push(`${tag}: rows and session lines are laid out unlike a fresh load at this width`);
      for (const o of r[1]) fails.push(`${tag}: ${o}`);
      if (!r[2]) fails.push(`${tag}: the session's last line is not in view at the end`);
    }
  }
  // render() reads no layout: a frame is writes only.
  const reads = await evaluate(`(() => { let n = 0; const g = Element.prototype.getBoundingClientRect; Element.prototype.getBoundingClientRect = function () { n++; return g.call(this); };
    try { for (let i = 0; i <= 40; i++) window.__aw.setT(window.__aw.end * i / 40); } finally { Element.prototype.getBoundingClientRect = g; } return n; })()`);
  if (reads) fails.push(`at work: render() reads the layout ${reads} times in 41 frames`);
  // Playback by what shows, on a short phone screen (the window is taller than the screen).
  const scrollTo = (sel, where) => evaluate(`(() => { const r = document.querySelector(${JSON.stringify(sel)}).getBoundingClientRect(); scrollTo(0, ${where === 'past' ? 'scrollY + r.bottom + 40' : where === 'top' ? '0' : 'scrollY + r.top - 40'}); return true; })()`);
  const S = (k) => `window.__aw && window.__aw.plan && window.__aw.${k}`;
  await send('Emulation.setDeviceMetricsOverride', { width: 390, height: 560, deviceScaleFactor: 1, mobile: true });
  await go(`${base}?lang=en`);
  await scrollTo('#aw-live');
  await evaluate(`new Promise((ok) => setTimeout(ok, 400))`);
  if (await evaluate(`!!window.__aw`)) fails.push('at work: the scene loads although it is folded');
  await evaluate(`(document.querySelector('#aw-live > summary').click(), true)`);
  await until(`!!(${S('plan')})`);
  await scrollTo('#aw .aw-tx');
  if (!(await until(S('playing')))) fails.push('at work 390×560: opened, the scene does not start with its transcript in view');
  await evaluate(`new Promise((ok) => setTimeout(ok, 400))`);
  await scrollTo('#agents', 'top');
  const waited = await until(`${S('t')} > 0 && !window.__aw.playing`);
  const tA = await evaluate(`window.__aw.t`);
  await evaluate(`new Promise((ok) => setTimeout(ok, 400))`);
  const tB = await evaluate(`window.__aw.t`);
  if (!waited || tB !== tA || tA >= await evaluate(`window.__aw.end`)) fails.push(`at work 390×560: scrolled back up, the scene must wait where it was (t ${tA} → ${tB})`);
  await scrollTo('#aw .aw-tx');
  if (!(await until(`${S('playing')} && window.__aw.t > ${tA}`))) fails.push('at work 390×560: back in view, the scene does not go on');
  await scrollTo('#aw .aw-tx', 'past');
  if (!(await until(`!window.__aw.playing && window.__aw.t === window.__aw.end`))) fails.push('at work 390×560: scrolled past, the scene does not settle on its end');
  // Closed and opened again: the replay plays from the start, in view.
  await scrollTo('#aw-live');
  await evaluate(`(document.querySelector('#aw-live > summary').click(), true)`);
  await evaluate(`new Promise((ok) => setTimeout(ok, 200))`);
  await evaluate(`(document.querySelector('#aw-live > summary').click(), true)`);
  await scrollTo('#agents .aw-bar');
  await evaluate(`(document.getElementById('aw-replay').click(), true)`);
  if (!(await until(`${S('playing')} && window.__aw.t > 0.2 && window.__aw.t < window.__aw.end`))) fails.push('at work 390×560: closed and opened again, the replay does not play');
  // Folded while it plays: the clock stops where it is; unfolded, it goes on from there.
  await evaluate(`(document.querySelector('#aw-live > summary').scrollIntoView({ block: 'center' }), document.querySelector('#aw-live > summary').click(), true)`);
  await evaluate(`new Promise((ok) => setTimeout(ok, 500))`);
  const f0 = await evaluate(`[window.__aw.playing, window.__aw.t]`);
  await evaluate(`new Promise((ok) => setTimeout(ok, 550))`);
  const f1 = await evaluate(`[window.__aw.playing, window.__aw.t]`);
  if (f0[0] || f1[0] || f0[1] !== f1[1] || !(f0[1] > 0)) fails.push(`at work: folded while playing, the scene runs on (${JSON.stringify(f0)} → ${JSON.stringify(f1)})`);
  await evaluate(`(document.querySelector('#aw-live > summary').click(), true)`);
  await scrollTo('#aw .aw-tx');
  if (!(await until(`${S('playing')} && window.__aw.t > ${f1[1]}`))) fails.push('at work: unfolded, the scene does not go on');
  else { const t2 = await evaluate(`window.__aw.t`); if (t2 > f1[1] + 1.5) fails.push(`at work: unfolded, the scene jumped from ${f1[1]} to ${t2}`); }
  const geo = await evaluate(settle2(`[${probe('#aw')}.over, document.querySelector('#aw .aw-tx').clientHeight]`));
  for (const o of geo[0]) fails.push(`at work, opened again: ${o}`);
  if (!(geo[1] > 100)) fails.push(`at work, opened again: the transcript is ${geo[1]}px tall`);
  // Straight to the comparison: it fills although the scene never played.
  await go(`${base}?lang=en`, true);
  await scrollTo('#aw-cmp');
  if (!(await until(`window.__aw && [...document.querySelectorAll('#aw-cmp .aw-row .vl')].every((v) => +getComputedStyle(v).opacity === 1)`))) fails.push('at work 390×560: the comparison stays empty when scrolled to before the scene reaches it');
  // Arriving below the transcript (straight to #cas, or a jump that leaves only a sliver of it): the
  // checks show their end, 12 / 12 and every row, not an empty list waiting for a run nobody sees.
  const checksShown = `(() => { const rows = [...document.querySelectorAll('#aw .aw-cr')]; return { n: document.querySelector('#aw .aw-cnt .n').textContent, rows: rows.length, shown: rows.filter((r) => +getComputedStyle(r).opacity === 1).length, end: window.__aw && window.__aw.t === window.__aw.end }; })()`;
  await send('Emulation.setDeviceMetricsOverride', { width: 390, height: 844, deviceScaleFactor: 1, mobile: true });
  for (const how of ['#cas', 'jump']) {
    events.length = 0;
    await send('Page.navigate', { url: `${base}?lang=zh${how === '#cas' ? '#cas' : ''}` });
    for (let i = 0; i < 200 && !events.some((e) => e.method === 'Page.loadEventFired'); i++) await new Promise((r) => setTimeout(r, 50));
    await evaluate(`document.fonts.ready.then(() => true)`);
    if (how === 'jump') await evaluate(`(document.documentElement.style.scrollBehavior = 'auto', document.getElementById('aw-live').open = true, true)`);
    else await wait(1500);
    await until(`!!(${S('plan')})`, 3000);
    await evaluate(`(() => { document.documentElement.style.scrollBehavior = 'auto'; const c = document.querySelector('#aw .aw-cnt').getBoundingClientRect(); scrollTo(0, scrollY + c.top - 120); return true; })()`);
    const got = await until(`(() => { const r = ${checksShown}; return r.end && r.n === '12' && r.shown === r.rows && r.rows === 12; })()`, 3000);
    if (!got) fails.push(`at work 390×844 zh via ${how}: the checks above a transcript nobody saw play stay empty: ${JSON.stringify(await evaluate(checksShown))}`);
  }
  // Opened above the fold, then one jump to the checks: the transcript never crossed the screen, and the
  // checks still show their end.
  await go(`${base}?lang=zh`);
  await evaluate(`(() => { const r = document.getElementById('aw-live').getBoundingClientRect(); scrollTo(0, scrollY + r.top - 670); return true; })()`);
  await evaluate(`(document.querySelector('#aw-live > summary').click(), true)`);
  await until(`!!(${S('plan')})`, 3000); await wait(200);
  await evaluate(`(() => { const r = document.querySelector('#aw .aw-ck').getBoundingClientRect(); scrollTo(0, scrollY + r.top - 75); return true; })()`);
  if (!(await until(`(() => { const r = ${checksShown}; return r.end && r.n === '12' && r.shown === 12; })()`, 2200))) fails.push(`at work 390×844 zh, opened then one jump to the checks: they stay empty: ${JSON.stringify(await evaluate(checksShown))}`);
  // The fix example played from its button while still waiting: it plays, stops waiting, and reads out
  // the passed check, not the mistake.
  await go(`${base}?lang=zh`);
  await placePair('r.bottom + 600'); await wait(200);
  await placePair('r.top - 40'); await wait(400);
  const pre = await evaluate(`[document.querySelector('#agents .awx').classList.contains('is-play'), document.querySelector('#agents .awx-bad').getAttribute('aria-hidden')]`);
  if (!(pre[0] === false && pre[1] === 'false')) fails.push(`fix example, top 40px under the bar: it should still wait and read the mistake: ${JSON.stringify(pre)}`);
  await evaluate(`(document.querySelector('#agents .awx-again').click(), true)`);
  await wait(2400);
  for (const o of await evaluate(example)) fails.push(`fix example played from its button while waiting: ${o}`);
  const said = await evaluate(`[document.querySelector('#agents .awx-bad').getAttribute('aria-hidden'), document.querySelector('#agents .awx-ok').getAttribute('aria-hidden')]`);
  if (!(said[0] === 'true' && said[1] === 'false')) fails.push(`fix example played from its button: a screen reader still hears the mistake: ${JSON.stringify(said)}`);
  await placePair('r.top - bar - 40'); await wait(300);
  if (await evaluate(`document.querySelector('#agents .awx').getAnimations({ subtree: true }).some((x) => x.playState === 'running')`)) fails.push('fix example: played from its button, it starts again when it comes into view');
  // The fix example waiting, then the screen turns too short for its pair: it shows, never stays blank.
  await go(`${base}?lang=en`);
  await placePair('r.top - (innerHeight - 50)'); await wait(300);
  const armed0 = await evaluate(`[document.querySelector('#agents .awx').classList.contains('is-armed'), document.querySelector('#agents .awx').classList.contains('is-play')]`);
  if (!(armed0[0] && !armed0[1])) fails.push(`fix example: half in view it must be waiting before the resize: ${JSON.stringify(armed0)}`);
  await send('Emulation.setDeviceMetricsOverride', { width: 844, height: 120, deviceScaleFactor: 1, mobile: true });
  await wait(300);
  if (await evaluate(`document.querySelector('#agents .awx').classList.contains('is-armed')`)) fails.push('fix example: still waiting after a resize left no room for it');
  for (const o of await evaluate(example)) fails.push(`fix example, waiting, then a screen too short for it: ${o}`);
  await send('Emulation.setDeviceMetricsOverride', { width: 390, height: 844, deviceScaleFactor: 1, mobile: true });
  // The narrowest phones: every mode's end state clean in both languages, and the window written into
  // the page (before its script mounts) clean too.
  for (const [w, h] of [[360, 740], [320, 640]]) {
    await send('Emulation.setDeviceMetricsOverride', { width: w, height: h, deviceScaleFactor: 1, mobile: true });
    for (const lang of ['en', 'zh']) {
      await send('Network.enable');
      await send('Network.setBlockedURLs', { urls: ['*at-work.mjs*'] });
      await go(`${base}?snap=1&lang=${lang}`, true);
      for (const o of (await evaluate(settle2(probe('#aw')))).over) fails.push(`at work ${w}px ${lang}, as written into the page: ${o}`);
      await send('Network.setBlockedURLs', { urls: [] });
      await load(`${base}?snap=1&capture=1&lang=${lang}`);
      for (const mode of ['pion', 'rust', 'go']) {
        const p = await evaluate(`(() => { window.__aw.start('${mode}', false); window.__aw.setT(window.__aw.end); return ${settle2(`[${probe('#aw')}, ${probe('.aw-under')}]`)}; })()`);
        for (const o of [...p[0].over, ...p[1].over]) fails.push(`at work ${w}px ${lang} ${mode}: ${o}`);
      }
    }
  }
  // The window written into the page is as tall as the one the script mounts over it (in the page's
  // language), so nothing below it moves when the script arrives (a link to #cas would land off target).
  const geom = `(() => { const q = (x) => Math.round(document.querySelector(x).getBoundingClientRect().height * 2) / 2; return { win: q('#aw'), ck: q('#aw .aw-ck'), cas: Math.round((document.getElementById('cas').getBoundingClientRect().top + scrollY) * 2) / 2 }; })()`;
  for (const [w, h] of [[390, 844], [320, 640], [1440, 900]]) {
    await send('Emulation.setDeviceMetricsOverride', { width: w, height: h, deviceScaleFactor: 1, mobile: w < 900 });
    for (const lang of ['en', 'zh']) {
      await send('Network.enable');
      await send('Network.setBlockedURLs', { urls: ['*at-work.mjs*'] });
      await go(`${base}?lang=${lang}`, true);
      const before = await evaluate(settle2(geom));
      await send('Network.setBlockedURLs', { urls: [] });
      await go(`${base}?lang=${lang}`, true);
      await scrollTo('#aw');
      await until(`!!(${S('plan')})`);
      const after = await evaluate(`(window.__aw.start('pion', false), window.__aw.setT(window.__aw.end), ${settle2(geom)})`);
      if (JSON.stringify(before) !== JSON.stringify(after)) fails.push(`${w}px ${lang}: the at-work window changes height when its script mounts: ${JSON.stringify(before)} → ${JSON.stringify(after)}`);
    }
  }
  // The hero's 0 MB, tapped with the page's own smooth scrolling: once the scroll has come to rest,
  // Pion's 0.00 MB in the build table (folded twice) is readable below the top bar.
  for (const [w, h] of [[390, 844], [1440, 900]]) {
    for (const lang of ['zh', 'en']) {
      await send('Emulation.setDeviceMetricsOverride', { width: w, height: h, deviceScaleFactor: 1, mobile: w < 900 });
      events.length = 0;
      await send('Page.navigate', { url: `${base}?lang=${lang}` });
      for (let i = 0; i < 200 && !events.some((e) => e.method === 'Page.loadEventFired'); i++) await new Promise((r) => setTimeout(r, 50));
      await evaluate('document.fonts.ready.then(() => true)');
      await evaluate(`(document.querySelector('a.dock-stat[href="#cas"]').click(), true)`);
      const rest = await evaluate(`new Promise((ok) => { let y = -1, still = 0; const t0 = performance.now(); const f = () => { if (scrollY === y) still++; else { still = 0; y = scrollY; } if (still >= 30 || performance.now() - t0 > 6000) { const m = document.querySelector('#cas .cas-row.is-pion .c-mb').getBoundingClientRect(), bar = document.querySelector('.topbar').getBoundingClientRect();
        ok({ top: m.top, bottom: m.bottom, bar: bar.bottom, h: innerHeight, text: document.querySelector('#cas .cas-row.is-pion .c-mb').textContent }); } else setTimeout(f, 20); }; setTimeout(f, 50); })`);
      if (!(rest.top >= rest.bar && rest.bottom <= rest.h && rest.text === '0.00 MB')) fails.push(`${w}px ${lang}: after the hero's 0 MB scrolls to rest, Pion's 0.00 MB is not readable below the top bar: ${JSON.stringify(rest)}`);
    }
  }
  await send('Emulation.setDeviceMetricsOverride', { width: 390, height: 560, deviceScaleFactor: 1, mobile: true });
  // Reduced motion: the fix example and the opened scene at their end at once, nothing plays.
  await send('Emulation.setEmulatedMedia', { features: [{ name: 'prefers-reduced-motion', value: 'reduce' }] });
  await go(`${base}?lang=zh`);
  await scrollTo('#agents .awx');
  for (const o of await evaluate(example)) fails.push(`fix example, reduced motion: ${o}`);
  await evaluate(`(document.getElementById('aw-live').open = true)`);
  await scrollTo('#aw .aw-tx');
  if (!(await until(`${S('end')} && window.__aw.t === window.__aw.end && !window.__aw.playing && [...document.querySelectorAll('#aw-cmp .aw-row .vl')].every((v) => +getComputedStyle(v).opacity === 1)`))) fails.push('at work, reduced motion: the window and the comparison must show their end at once');
  await send('Emulation.setEmulatedMedia', { features: [] });
}
lap('at-work-phone');

// Contrast in the three replayed sections, both themes, at their end: information 4.5:1, decoration 3:1.
{
  const roots = ['#agents .awx', '#agents .awx-sum', '#aw-live > summary', '#agents .aw-stage', '#agents .aw-under', '#tools', '#race', '#size .cs-head', '#cs-size', '#cs-size2', '#size .cs-foot', '#runtime', '#ci', '#start .say', '#start .start-pkgs', '#start .st-hand'];
  const deco = '.awx-l, .awx-p, .eyebrow, .ci-ex-ax, .ci-dots, .cs-scale, .cs-tbar, .aw-dots, .aw-crumb, .aw-dr .ln, .aw-h em, .aw-mx .hd, .aw-tog .label, .aw-under-h .label, .aw-comp .ph, .aw-comp .chip, .aw-wr .br, .aw-dr .sg, .ba-bar span';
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
console.log('PASS: layout (commands fully visible and unwrapped, terminal card fits, no sideways scroll) at 1440, 1024, 390, 375 and 320 px, EN and ZH; at work, built for agents, compile speed, binary size, runtime: the page\'s end states are the drawn ones, every end state clean at 1440, 1024, 768 and 390 px (32 + 16), the runs without sideways jumps; in every build & disk frame all 14 library rows stationary at 60fps with linear shared clock; marks on the first line of multi-line text; one text line per section, no text cut, chart labels inside their axis and on their dots, bar groups aligned, no line opening with a full-width bracket (1440, 1024, 768, 390 px, dark EN and light ZH); contrast in both themes (information 4.5:1, decoration 3:1); the fix example at its end on one line at every width with and without script, played in only once its line and status show below the top bar, from above and from below (the line shown while it waits), the letters never meeting frame by frame, nothing else moving, played again from its button, at its end at once on a screen too short for it, on a phone\'s first screen with the button to the scene; the scene loaded only when opened, every end state and the written one clean at 360 and 320 px, re-laid on a new width, played only in view, replayed after closing and opening, stopped while folded and going on when unfolded, the comparison filled when scrolled to, the hero\'s 0 MB opening the build table, the checks at their end when arrived at below the transcript (#cas, a jump, or opened and then one jump to them), the fix example played from its button while waiting (and then read as passed, not started again), the fix example shown when a resize leaves no room for it, reduced motion at its end');
