// Lays the generated page out in headless Chrome and checks what only a real layout shows:
// commands and code lines never wrap, terminal lines fit their card, nothing overflows the
// page sideways; the "at work" window holds together in every end state and while it plays. Used by site/run_e2e.sh.
//   node site/check_layout.mjs <dist>
// The browser is $PION_SITE_CHROME, else the first Chrome or Chromium found on this machine.
// Set SITE_SKIP_LAYOUT=1 to skip (the run says so); otherwise a missing browser is a failure.
// Two pages run side by side, each in its own browser context (no shared storage): one lays the page out
// at its end states, the other scrolls, waits and plays in real time. Both then take fresh page loads.
import fs from 'fs';
import http from 'http';
import os from 'os';
import path from 'path';
import { spawn } from 'child_process';
import { probe, moved, contrast, firstLine, multilineCentred, geometry } from './at_work_probe.mjs';

// Print each part's time and the total from node's start to exit by default on GitHub Actions.
// Set SITE_LAYOUT_TIMES=1 to enable timing anywhere, or 0 to turn it off.
const TIMES = process.env.SITE_LAYOUT_TIMES === undefined
  ? process.env.GITHUB_ACTIONS === 'true'
  : process.env.SITE_LAYOUT_TIMES === '1';
if (TIMES) process.on('exit', (code) => console.error(`time: total ${(performance.now() / 1000).toFixed(1)} s (node start to exit, code ${code})`));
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
  fs.readFile(f, (e, d) => {
    if (e) { s.writeHead(404); s.end(); return; }
    // This server and profile see one fixed dist. Keep documents and the scene module off the
    // cache so the checks that block its request always measure the window as written.
    const ext = path.extname(f);
    const cache = ext === '.html' || path.basename(f) === 'at-work.mjs' ? 'no-store' : 'private, max-age=3600';
    s.writeHead(200, { 'content-type': types[ext] || 'application/octet-stream', 'cache-control': cache });
    s.end(d);
  });
});
await new Promise((ok) => server.listen(0, '127.0.0.1', ok));
const base = `http://127.0.0.1:${server.address().port}/`;

// Each page keeps its own clock: they run at the same time.
const lapper = (who) => { let at = performance.now(); return (name) => { const now = performance.now(); if (TIMES) console.error(`time: ${who} ${name} ${((now - at) / 1000).toFixed(1)} s`); at = now; }; };

const profile = fs.mkdtempSync(path.join(os.tmpdir(), 'pion-site-layout-'));
let proc = null, exited = Promise.resolve(), ws = null, cleaning = null;
const cleanup = () => cleaning || (cleaning = (async () => {
  try { if (ws) ws.close(); } catch {}
  try { if (proc) proc.kill('SIGKILL'); } catch {}
  if (server.closeAllConnections) server.closeAllConnections();
  server.close();
  // Chrome may still be writing its profile while it dies: wait for it to exit, at most 3 s (the timer
  // is cleared as soon as it is gone, so it never holds the process open), and never fail on the temp dir.
  let t = null;
  try { await Promise.race([exited, new Promise((ok) => { t = setTimeout(ok, 3000); })]); } finally { clearTimeout(t); }
  try { fs.rmSync(profile, { recursive: true, force: true, maxRetries: 5, retryDelay: 100 }); } catch {}
})());
const die = async (msg) => { console.error(`FAIL: ${msg}`); await cleanup(); process.exit(1); };
const watchdog = setTimeout(() => die('layout check timed out'), 170000);

// One DevTools connection to the browser; every page is a flat session on it. A command that fails
// fails the run with its message, and so does an exception thrown in the page.
let seq = 0;
const pending = new Map(), listeners = new Map();
const cdp = (sessionId, method, params = {}) => new Promise((ok, fail) => {
  const id = ++seq;
  pending.set(id, { ok, fail, method });
  ws.send(JSON.stringify(sessionId ? { id, method, params, sessionId } : { id, method, params }));
});
// Starts Chrome and connects to it. The DevTools URL counts once its line has ended (stderr arrives in
// chunks); Chrome failing to start, exiting first, or refusing the connection fails the run.
const connect = async () => {
  // Both pages must keep drawing frames (requestAnimationFrame, IntersectionObserver) as a tab in front does.
  proc = spawn(chrome, ['--headless=new', '--no-sandbox', '--disable-gpu', '--hide-scrollbars', '--no-first-run', '--no-default-browser-check',
    '--disable-background-timer-throttling', '--disable-renderer-backgrounding', '--disable-backgrounding-occluded-windows',
    '--remote-debugging-port=0', '--use-mock-keychain', `--user-data-dir=${profile}`, 'about:blank'], { stdio: ['ignore', 'ignore', 'pipe'] });
  exited = new Promise((ok) => { proc.once('exit', ok); proc.once('error', ok); });
  const url = await new Promise((ok, fail) => {
    let err = '';
    proc.once('error', (e) => fail(new Error(`cannot start ${chrome}: ${e.message}`)));
    proc.stderr.on('data', (c) => { err += c; const m = err.match(/DevTools listening on (ws:\/\/127\.0\.0\.1:\d+\/\S+)\r?\n/); if (m) ok(m[1]); });
    proc.once('exit', (code) => fail(new Error(`chrome exited ${code}: ${err}`)));
  });
  ws = new WebSocket(url);
  ws.onmessage = (e) => {
    const m = JSON.parse(e.data);
    if (m.id) {
      const p = pending.get(m.id); if (!p) return;
      pending.delete(m.id);
      if (m.error) p.fail(new Error(`${p.method}: ${m.error.message}`)); else p.ok(m.result);
      return;
    }
    const ls = listeners.get(m.sessionId || ''); if (ls) for (const f of [...ls]) f(m);
  };
  ws.onclose = () => { for (const p of pending.values()) p.fail(new Error(`${p.method}: the DevTools connection closed`)); pending.clear(); };
  await new Promise((ok, fail) => { ws.onopen = ok; ws.onerror = () => fail(new Error(`cannot connect to ${url}`)); });
};

// A page in a fresh browser context (its own storage), in its own window so it is never a background tab.
// navigate() waits for the load event of exactly the document it asked for (matched by loader id, the
// listener set before the request), and fails at once on a network error or after 15 s.
const NAV_MS = 15000;
const openPage = async (name) => {
  const { browserContextId } = await cdp('', 'Target.createBrowserContext', { disposeOnDetach: true });
  const { targetId } = await cdp('', 'Target.createTarget', { url: 'about:blank', browserContextId, newWindow: true });
  const { sessionId } = await cdp('', 'Target.attachToTarget', { targetId, flatten: true });
  const ls = new Set();
  listeners.set(sessionId, ls);
  const call = (method, params) => cdp(sessionId, method, params);
  const on = (f) => { ls.add(f); return () => ls.delete(f); };
  const pg = {
    name, call,
    async evaluate(expr) {
      const r = await call('Runtime.evaluate', { expression: expr, awaitPromise: true, returnByValue: true });
      if (r.exceptionDetails) throw new Error(`${name} page: ${(r.exceptionDetails.exception && r.exceptionDetails.exception.description) || r.exceptionDetails.text}`);
      return r.result.value;
    },
    viewport: (width, height, mobile) => call('Emulation.setDeviceMetricsOverride', { width, height, deviceScaleFactor: 1, mobile }),
    scripts: (on) => call('Emulation.setScriptExecutionDisabled', { value: !on }),
    motion: (value) => call('Emulation.setEmulatedMedia', { features: [{ name: 'prefers-reduced-motion', value }] }),
    async navigate(url) {
      // One 15 s limit from before the request to the load event; the listener is set before the request.
      const loaded = new Set();
      let want = null, done = null, t = null;
      const off = on((m) => { if (m.method === 'Page.lifecycleEvent' && m.params.name === 'load') { loaded.add(m.params.loaderId); if (want && loaded.has(want)) done(); } });
      try {
        await new Promise((ok, fail) => {
          done = ok;
          t = setTimeout(() => fail(new Error(`${name} page: ${url} did not load in ${NAV_MS / 1000} s`)), NAV_MS);
          call('Page.navigate', { url }).then((r) => {
            if (r.errorText) return fail(new Error(`${name} page: ${url} did not load: ${r.errorText}`));
            if (!r.loaderId) return fail(new Error(`${name} page: ${url} only moved within the document; nothing loaded`));
            want = r.loaderId;
            if (loaded.has(want)) ok();
          }, fail);
        });
      } finally { clearTimeout(t); off(); }
    },
  };
  await call('Page.enable');
  await call('Page.setLifecycleEventsEnabled', { enabled: true });
  await call('Network.enable');
  // Normal motion whatever the host's accessibility settings say; the reduced-motion check sets it for itself.
  await pg.motion('no-preference');
  return pg;
};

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

// In-page helpers. settle2: two frames after a change, as the page draws it. untilJs: a condition polled in
// the page every 10 ms, false once `ms` have passed.
const settle2 = (js) => `new Promise((ok) => requestAnimationFrame(() => requestAnimationFrame(() => ok(${js}))))`;
const untilJs = (cond, ms) => `new Promise((ok) => { const t0 = performance.now(); const f = () => { let v = false; try { v = ${cond}; } catch {} if (v || performance.now() - t0 > ${ms}) ok(!!v); else setTimeout(f, 10); }; f(); })`;
// Opens the full scene and waits (8 s at most) for it and every replayed section to mount; a page that
// never mounts them fails the run here.
const mount = async (pg, url) => {
  if (!(await pg.evaluate(`(document.getElementById('aw-live').open = true, ${untilJs(`window.__aw && window.__aw.plan && window.__cs && window.__cs.size && window.__cs.runtime && window.__cs.tools && window.__cs.ci`, 8000)})`))) throw new Error(`${pg.name} page: ${url}: the scene and the replayed sections did not mount in 8 s`);
};
// A page loaded for the end-state checks: the full scene opened and every replayed section mounted.
const load = async (pg, url, js = true) => {
  await pg.scripts(js);
  await pg.navigate(url);
  // The full scene sits in a closed <details> under the fix example: every check here opens it first.
  if (js) await mount(pg, url);
  await pg.evaluate('document.fonts.ready.then(() => true)');
};
// A page loaded as a reader gets it (scrolls jump, they do not glide, unless a check says otherwise).
const go = async (pg, url, open = false) => {
  await pg.navigate(url);
  await pg.evaluate(`document.documentElement.style.scrollBehavior = 'auto', document.fonts.ready.then(() => true)`);
  if (open) await pg.evaluate(`document.getElementById('aw-live').open = true`);
};
// In snap mode the scene is requested immediately. Check for a mount in the very frame we measure.
const asWritten = async (pg, url, expr) => {
  await pg.call('Network.setBlockedURLs', { urls: ['*at-work.mjs*'] });
  try {
    await go(pg, url, true);
    const [mounted, result] = await pg.evaluate(settle2(`[!!window.__aw, ${expr}]`));
    if (mounted) throw new Error(`${pg.name} page: ${url}: the scene mounted despite blocking at-work.mjs`);
    return result;
  } finally {
    await pg.call('Network.setBlockedURLs', { urls: [] });
  }
};
const words = `[...document.querySelectorAll('#aw, #aw-cmp, #ba, #ci, #cs-race, #cs-race2, #cs-size, #cs-size2, #rt-line')].map((e) => e.textContent.replace(/\\s+/g, ' ').trim()).join(' | ')`;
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
// The fix example at one width, with or without script: at its end, clean, the full scene folded; on a
// phone, title, fix, measured line and the button to the scene fit the first screen of the section.
const fixAt = async (pg, fails, w, h, lang, js) => {
  const tag = `fix example ${w}px ${lang}${js ? '' : ' without script'}`;
  const r = await pg.evaluate(`[${example}, ${probe('#agents .awx')}, ${probe('#agents .awx-sum')}, document.getElementById('aw-live').open]`);
  for (const o of [...r[0], ...r[1].over, ...r[2].over]) fails.push(`${tag}: ${o}`);
  if (r[3]) fails.push(`${tag}: the full scene must start folded`);
  if (js && w <= 390 && h >= 812) {
    const fit = await pg.evaluate(`(() => { const top = document.querySelector('#agents .aw-head').getBoundingClientRect().top, b = document.querySelector('#aw-live > summary').getBoundingClientRect().bottom; return { need: b - top, have: innerHeight - document.querySelector('.topbar').getBoundingClientRect().height }; })()`);
    if (fit.need > fit.have) fails.push(`${tag}: title, fix, measured line and the button need ${fit.need.toFixed(0)}px, the screen under the nav has ${fit.have.toFixed(0)}px`);
  }
};
// Every At work mode at its end, and the replayed sections at theirs.
const allEnds = (mode) => `window.__aw.start('${mode}', false); window.__aw.setT(window.__aw.end); for (const k of ['tools', 'ci', 'race', 'size', 'runtime']) { window.__cs[k].start(); window.__cs[k].setT(window.__cs[k].end); }`;
const SIZES = [[1440, 900], [1024, 768], [390, 844], [375, 812], [320, 640]];

// ───────────── The layout page: end states, laid out; nothing here waits on a clock. ─────────────
const layoutChecks = async (pg, fails) => {
  const lap = lapper('layout:');
  // Commands and code lines at five widths, EN and ZH, and on the same pages the fix example at its end.
  let drawn = null;
  for (const [w, h] of SIZES) {
    for (const lang of ['en', 'zh']) {
      await pg.viewport(w, h, w < 900);
      await pg.navigate(`${base}?snap=1&lang=${lang}`);
      for (const f of await pg.evaluate(MEASURE)) fails.push(`${w}px ${lang}: ${f}`);
      await pg.evaluate(`document.documentElement.style.scrollBehavior = 'auto', document.fonts.ready.then(() => true)`);
      await fixAt(pg, fails, w, h, lang, true);
      // "At work": the window the script draws ends exactly where the page's own end state (no script) is.
      if (w === 1440 && lang === 'en') {
        await mount(pg, `${base}?snap=1&lang=en`);
        await pg.evaluate('document.fonts.ready.then(() => true)');
        drawn = await pg.evaluate(words);
      }
    }
  }
  lap('commands + fix example');
  // Without script: one page per language laid out at each width (with no script nothing reacts to a new
  // width, so the page at that width is what a fresh load shows).
  let still = null;
  await pg.scripts(false);
  for (const lang of ['en', 'zh']) {
    await pg.viewport(...SIZES[0], false);
    await pg.navigate(`${base}?snap=1&lang=${lang}`);
    await pg.evaluate(`document.fonts.ready.then(() => true)`);
    if (lang === 'en') still = await pg.evaluate(words);
    for (const [w, h] of SIZES) {
      await pg.viewport(w, h, w < 900);
      await fixAt(pg, fails, w, h, lang, false);
    }
  }
  await pg.scripts(true);
  if (still !== drawn) {
    let i = 0; while (i < still.length && still[i] === drawn[i]) i++;
    fails.push(`at work / compile / size: the end state written into the page differs from the one the script draws, from ${JSON.stringify(still.slice(Math.max(0, i - 40), i + 60))} vs ${JSON.stringify(drawn.slice(Math.max(0, i - 40), i + 60))}`);
  }
  if (!still.includes('12 / 12')) fails.push('at work: no end state without script');
  lap('without script + static-vs-drawn');
  // Every end state (Pion, Rust, Go x EN, ZH x dark, light x desktop, phone) has no clipped, overlapping
  // or stray text. Page geometry runs here too, at every width, as desktop dark EN and light ZH (geometry
  // in at_work_probe.mjs): one text line per section, no text cut, chart labels inside their axis and on
  // their dots, bar groups aligned, no line opening with a full-width bracket. On the same pages: marks on
  // the first line (1440 and 390 px, both themes), contrast (1440 px EN), and, on the fresh 1440 px page, the runs.
  const geoSecs = ['#agents', '#tools', '#ci', '#race', '#size', '#runtime', '#built', '#start'];
  // Marks beside text that may wrap sit on its first line: every row of this list, at desktop and phone
  // widths, both languages, every At work mode, at the end state.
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
  // Contrast in the three replayed sections, both themes, at their end: information 4.5:1, decoration 3:1.
  const roots = ['#agents .awx', '#agents .awx-sum', '#aw-live > summary', '#agents .aw-stage', '#agents .aw-under', '#tools', '#race', '#size .cs-head', '#cs-size', '#cs-size2', '#size .cs-foot', '#runtime', '#ci', '#start .say', '#start .start-pkgs', '#start .st-hand'];
  const deco = '.awx-l, .awx-p, .eyebrow, .ci-ex-ax, .ci-dots, .cs-scale, .cs-tbar, .aw-dots, .aw-crumb, .aw-dr .ln, .aw-h em, .aw-mx .hd, .aw-tog .label, .aw-under-h .label, .aw-comp .ph, .aw-comp .chip, .aw-wr .br, .aw-dr .sg, .ba-bar span';
  for (const [w, mobile] of [[1440, false], [1024, false], [768, true], [390, true]]) {
    await pg.viewport(w, 900, mobile);
    await load(pg, `${base}?snap=1&capture=1&lang=en`);
    if (w === 1440) { await playing(pg, fails); lap('playing (at work, sections, build & disk)'); }
    // every mode at desktop and phone widths; the in-between widths check the Pion run
    const modes = w === 1440 || w === 390 ? ['pion', 'rust', 'go'] : ['pion'];
    for (const lang of ['en', 'zh']) {
      await pg.evaluate(`document.querySelector('[data-lang-btn="${lang}"]').click(), true`);
      for (const light of [false, true]) {
        await pg.evaluate(`document.documentElement.classList.toggle('in-light', ${light}), true`);
        // One pair of frames per mode, the replayed sections at their end too: the window, marks on the
        // first line (1440 and 390 px) and contrast (1440 px EN), in this theme.
        const theme = light ? 'light' : 'dark', marks = w === 1440 || w === 390, inks = w === 1440 && lang === 'en';
        for (const mode of modes) {
          const p = await pg.evaluate(`(() => { ${allEnds(mode)} return ${settle2(`[${probe('#aw')}, ${probe('.aw-under')}, ${marks ? `[...${firstLine(rows)}, ...${multilineCentred(['main'])}]` : '[]'}, ${inks ? contrast(roots, deco) : '[]'}]`)}; })()`);
          for (const o of [...p[0].over, ...p[1].over]) fails.push(`at work ${w}px ${lang} ${theme} ${mode}: ${o}`);
          for (const b of p[2]) fails.push(`first line ${w}px ${lang} ${theme} (${mode}): ${b}`);
          for (const l of p[3]) fails.push(`contrast ${theme} (${mode}): ${l}`);
        }
        // Built for agents, CI, compile speed, binary size and runtime, at their end.
        const q = await pg.evaluate(`(() => { for (const k of ['tools', 'ci', 'race', 'size', 'runtime']) { window.__cs[k].start(); window.__cs[k].setT(window.__cs[k].end); } return ${settle2(`[${probe('#tools')}, ${probe('#ci .ci-hero-pair')}, ${probe('#ci .ci-detail')}, ${probe('#race')}, ${probe('#size .cs-head')}, ${probe('#cs-size')}, ${probe('#cs-size2')}, ${probe('#runtime')}]`)}; })()`);
        for (const o of q.flatMap((x) => x.over)) fails.push(`sections ${w}px ${lang} ${light ? 'light' : 'dark'}: ${o}`);
        if (light === (lang === 'zh')) {
          const bad = await pg.evaluate(`(() => { window.__aw.start('pion', false); window.__aw.setT(window.__aw.end); return ${settle2(geometry(geoSecs))}; })()`);
          for (const b of bad) fails.push(`geometry ${w}px ${lang} ${light ? 'light' : 'dark'}: ${b}`);
        }
      }
    }
  }
  lap('end states + geometry + first line + contrast');
  // The full scene, opened: a new width inside the stacked window lays it out as a fresh load at that width
  // does. The narrowest phones (fresh at 320 and 360 px): every mode's end state clean in both languages,
  // and the window written into the page (before its script mounts) clean too.
  const rowsApart = `(() => { const rs = [...document.querySelectorAll('#aw .aw-cr')].map((r) => r.getBoundingClientRect()); const ck = document.querySelector('#aw .aw-ck').getBoundingClientRect(); const bad = [];
    for (let i = 1; i < rs.length; i++) if (rs[i].top < rs[i - 1].bottom - 0.5) bad.push('check rows ' + i + ' and ' + (i + 1) + ' overlap');
    if (rs.length && rs.at(-1).bottom > ck.bottom + 0.5) bad.push('the last check row runs out of its list'); return bad; })()`;
  const narrowModes = async (w, lang) => {
    for (const mode of ['pion', 'rust', 'go']) {
      const p = await pg.evaluate(`(() => { window.__aw.start('${mode}', false); window.__aw.setT(window.__aw.end); return ${settle2(`[${probe('#aw')}, ${probe('.aw-under')}]`)}; })()`);
      for (const o of [...p[0].over, ...p[1].over]) fails.push(`at work ${w}px ${lang} ${mode}: ${o}`);
    }
  };
  for (const lang of ['en', 'zh']) {
    const lay = `[${probe('#aw')}.over.sort(), ${rowsApart}, (() => { const last = document.querySelector('#aw .aw-txi').lastElementChild.getBoundingClientRect(), box = document.querySelector('#aw .aw-tx').getBoundingClientRect(); return last.bottom <= box.bottom + 0.5 && last.top >= box.top - 0.5; })(), [...document.querySelectorAll('#aw .aw-cr, #aw .aw-it')].map((n) => Math.round(n.getBoundingClientRect().height))]`;
    const fresh = {};
    for (const [w, h] of [[320, 640], [844, 390], [390, 844]]) {
      await pg.viewport(w, h, true);
      await load(pg, `${base}?snap=1&capture=1&lang=${lang}`);
      fresh[w] = await pg.evaluate(`(() => { window.__aw.start('pion', false); window.__aw.setT(window.__aw.end); return ${settle2(lay)}; })()`);
      if (w === 320) await narrowModes(w, lang);
    }
    await pg.viewport(430, 932, true);
    await load(pg, `${base}?snap=1&capture=1&lang=${lang}`);
    await pg.evaluate(`(window.__aw.start('pion', false), window.__aw.setT(window.__aw.end), true)`);
    for (const [w, h] of [[320, 640], [844, 390], [390, 844]]) {
      await pg.viewport(w, h, true);
      const r = await pg.evaluate(settle2(lay));
      const tag = `at work ${lang} 430px → ${w}×${h}`;
      if (JSON.stringify(r[0]) !== JSON.stringify(fresh[w][0])) fails.push(`${tag}: after the resize ${JSON.stringify(r[0])}, a fresh load ${JSON.stringify(fresh[w][0])}`);
      if (JSON.stringify(r[3]) !== JSON.stringify(fresh[w][3])) fails.push(`${tag}: rows and session lines are laid out unlike a fresh load at this width`);
      for (const o of r[1]) fails.push(`${tag}: ${o}`);
      if (!r[2]) fails.push(`${tag}: the session's last line is not in view at the end`);
    }
  }
  // render() reads no layout: a frame is writes only.
  const reads = await pg.evaluate(`(() => { let n = 0; const g = Element.prototype.getBoundingClientRect; Element.prototype.getBoundingClientRect = function () { n++; return g.call(this); };
    try { for (let i = 0; i <= 40; i++) window.__aw.setT(window.__aw.end * i / 40); } finally { Element.prototype.getBoundingClientRect = g; } return n; })()`);
  if (reads) fails.push(`at work: render() reads the layout ${reads} times in 41 frames`);
  for (const [w, h] of [[360, 740], [320, 640]]) {
    await pg.viewport(w, h, true);
    for (const lang of ['en', 'zh']) {
      const written = await asWritten(pg, `${base}?snap=1&lang=${lang}`, probe('#aw'));
      for (const o of written.over) fails.push(`at work ${w}px ${lang}, as written into the page: ${o}`);
      if (w === 360) { await load(pg, `${base}?snap=1&capture=1&lang=${lang}`); await narrowModes(w, lang); }
    }
  }
  lap('re-laid on a new width + narrowest phones');
};

// The runs, frame by frame on the frame checker's clock (?capture=1), each scrubbed inside the page.
const playing = async (pg, fails) => {
  // While Pion's run plays, no text jumps sideways.
  const aw = await pg.evaluate(`(() => { const moved = ${moved.toString()}; const end = (window.__aw.start('pion', false), window.__aw.end);
    let prev = null; const jumps = new Set(), overs = new Set();
    for (let t = 0; t <= end + 1e-9; t += 0.1) {
      window.__aw.setT(+t.toFixed(3)); const p = ${probe('#aw')};
      for (const o of p.over) overs.add(o + ' at ' + t.toFixed(1) + ' s');
      if (prev) for (const m of moved(prev, p.out)) jumps.add(m + ' at ' + t.toFixed(1) + ' s');
      prev = p.out;
    }
    return [[...jumps], [...overs]]; })()`);
  for (const j of aw[0]) fails.push(`at work, playing: text jumps sideways: ${j}`);
  for (const o of aw[1]) fails.push(`at work, playing: ${o}`);
  for (const k of ['tools', 'ci', 'race', 'size', 'runtime']) {
    const r = await pg.evaluate(`(() => { const moved = ${moved.toString()}; const end = (window.__cs.${k}.start(), window.__cs.${k}.end);
      let prev = null; const jumps = new Set(), overs = new Set();
      for (let t = 0; t <= end + 1e-9; t += 0.1) {
        window.__cs.${k}.setT(+t.toFixed(3));
        const p2 = [${probe(k === 'runtime' ? '#rt-line' : k === 'tools' ? '#ba' : k === 'ci' ? '#ci .ci-hero-pair' : '#cs-' + k)}, ${probe(k === 'runtime' ? '#runtime .rt-facts' : k === 'tools' ? '#tools .ba-copy' : k === 'ci' ? '#ci .ci-detail' : '#cs-' + k + '2')}];
        const p = { out: { ...p2[0].out, ...p2[1].out }, over: [...p2[0].over, ...p2[1].over] };
        for (const o of p.over) overs.add(o + ' at ' + t.toFixed(1) + ' s');
        if (prev) for (const m of moved(prev, p.out)) jumps.add(m + ' at ' + t.toFixed(1) + ' s');
        prev = p.out;
      }
      return [[...jumps], [...overs]]; })()`);
    for (const j of r[0]) fails.push(`${k}, playing: text jumps sideways: ${j}`);
    for (const o of r[1]) fails.push(`${k}, playing: ${o}`);
  }
  // Section 03 (Build & disk), playing: restrained 1.2 s ease-out bar expansion, all 7 per-library
  // rows strictly stationary (Δy <= 0.1 px), bars expand smoothly from 0% to their target data-w.
  const end = await pg.evaluate(`(window.__cs.ci.start(), window.__cs.ci.end)`);
  const bad = await pg.evaluate(`(() => {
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
};

const reader = (pg) => {
  const scrollTo = (sel, where) => pg.evaluate(`(() => { const r = document.querySelector(${JSON.stringify(sel)}).getBoundingClientRect(); scrollTo(0, ${where === 'past' ? 'scrollY + r.bottom + 40' : where === 'top' ? '0' : 'scrollY + r.top - 40'}); return true; })()`);
  const until = (cond, ms = 4000) => pg.evaluate(untilJs(cond, ms));
  const S = (k) => `window.__aw && window.__aw.plan && window.__aw.${k}`;
  return { scrollTo, until, S };
};

// ───────────── The reading page: scrolls, waits and plays as a reader sees it, in real time. ─────────────
// "At work" opens on one real fix: the misspelled field beside Pion's fix and the measured line. It plays
// only once the line and its status show below the top bar; the full scene, opened, plays only while its
// transcript shows, waits when scrolled back up, settles once scrolled past, fills the comparison when
// scrolled to, and closing and opening again keeps it working.
const readingChecks = async (pg, fails) => {
  const lap = lapper('reading:');
  const wait = (ms) => pg.evaluate(`new Promise((ok) => setTimeout(ok, ${ms}))`);
  const { scrollTo, until, S } = reader(pg);
  const pairState = `(() => { const e = document.querySelector('#agents .awx'), op = (q) => +getComputedStyle(e.querySelector(q)).opacity, r = e.querySelector('.awx-pair').getBoundingClientRect();
    const moved = [...e.querySelectorAll('.awx-ch')].every((ch) => Math.abs(new DOMMatrixReadOnly(getComputedStyle(ch).transform).e) > 1);
    return { ok: op('.awx-ok'), bad: op('.awx-bad'), task: op('.awx-task'), line: op('.awx-code'), moved, top: r.top, bottom: r.bottom, bar: document.querySelector('.topbar').getBoundingClientRect().bottom, h: innerHeight }; })()`;
  const fixed = `[...document.querySelectorAll('#agents .awx .awx-code, #agents .awx .awx-st, #agents .awx .awx-task')].map((n) => n.getBoundingClientRect().top + scrollY)`;
  const placePair = (js) => pg.evaluate(`(() => { const r = document.querySelector('#agents .awx-pair').getBoundingClientRect(), bar = document.querySelector('.topbar').getBoundingClientRect().bottom; scrollTo(0, scrollY + (${js})); return true; })()`);
  // The page has seen where the pair is now: an observer of the pair, made after the page's own, reports in
  // the same frame as it does (observers report in the order they were made); two frames more for what it set off.
  const seen = () => pg.evaluate(`new Promise((ok) => { const bar = document.querySelector('.topbar'); const io = new IntersectionObserver(() => { io.disconnect(); requestAnimationFrame(() => requestAnimationFrame(() => ok(true))); }, { rootMargin: '-' + (bar ? Math.ceil(bar.getBoundingClientRect().height) : 0) + 'px 0px 0px 0px', threshold: 0.99 }); io.observe(document.querySelector('#agents .awx-pair')); })`);
  // The trigger (a scroll or a click) and, in the same evaluation, the run: `before` holds just before the
  // trigger (it has not started), `peek` is read right after it (before any frame); then the run starts
  // (its class and its animations there) and every one of its animations plays at normal speed and ends
  // within 2.4 s of the trigger, on the page's clock (performance.now() and the document timeline share
  // an origin). `natural`: the page plays it to its real end (an animation paused or cancelled on the way
  // fails); otherwise, once all that holds, it is finished at once.
  const played = (trigger, { peek = 'null', before = 'true', natural = false } = {}) => pg.evaluate(`(async () => { const ex = document.querySelector('#agents .awx');
    const out = [], anims = () => ex.classList.contains('is-play') ? ex.getAnimations({ subtree: true }) : [];
    if (!(${before})) out.push('it had started before it was set off');
    const name = (a) => a.animationName || a.transitionProperty || 'an animation';
    // Observe this run when the page sets is-play. By the time every animation is ready,
    // the short dash may already have ended. A replay must supply new animations.
    const previous = new Set(anims());
    let t0, seen;
    const as = await new Promise((ok) => {
      const done = (run) => { observer.disconnect(); clearTimeout(timer); ok(run); };
      const observer = new MutationObserver(() => {
        const run = anims().filter((a) => !previous.has(a));
        if (!run.length) return;
        for (const a of run) {
          if (a.playState !== 'running' || a.playbackRate !== 1) out.push(name(a) + ' is ' + a.playState + ' at rate ' + a.playbackRate);
        }
        done(run);
      });
      observer.observe(ex, { attributeFilter: ['class'] });
      t0 = performance.now();
      const timer = setTimeout(() => done([]), 2400);
      ${trigger}; seen = ${peek};
    });
    if (!as.length) return [[...out, 'it does not play within 2400 ms'], seen];
    if (out.length) return [out, seen];
    const finished = ${natural} && as.map((a) => a.finished.then(() => performance.now() - t0, () => name(a) + ' was cancelled'));
    await Promise.all(as.map((a) => a.ready));
    for (const a of as) {
      if (a.startTime === null || !['running', 'finished'].includes(a.playState) || a.playbackRate !== 1) { out.push(name(a) + ' is ' + a.playState + ' at rate ' + a.playbackRate); continue; }
      const end = a.startTime + a.effect.getComputedTiming().endTime - t0;
      if (!(end <= 2400)) out.push(name(a) + ' ends ' + Math.round(end) + ' ms after it was set off, later than 2400 ms'); }
    if (out.length) return [out, seen];
    if (!${natural}) { as.forEach((a) => a.finish()); return [out, seen]; }
    const ends = await Promise.all(as.map((a, i) => Promise.race([finished[i],
      new Promise((ok) => setTimeout(() => ok(name(a) + ' is ' + a.playState + ', not over 2400 ms after it was set off'), Math.max(0, t0 + 2400 - performance.now())))])));
    for (const e of ends) {
      if (typeof e === 'string') out.push(e);
      else if (e > 2400) out.push('animation finished after ' + Math.round(e) + ' ms, later than 2400 ms');
    }
    return [out, seen]; })()`);
  const pairTo = (js) => `(() => { const r = document.querySelector('#agents .awx-pair').getBoundingClientRect(), bar = document.querySelector('.topbar').getBoundingClientRect().bottom; scrollTo(0, scrollY + (${js})); })()`;
  const again = `document.querySelector('#agents .awx-again').click()`;
  // Played in once the line and its status are both in view below the top bar, not before, coming from
  // above or from below; meanwhile the task and the line are there, its letters where the mistake had
  // them; nothing around it moves. Only partly in view it waits the full 2 s.
  await pg.viewport(390, 844, true);
  for (const [dir, start, part] of [['from above', '0', 'r.top - (innerHeight - 60)'], ['from below', 'r.bottom + 600', 'r.bottom - bar - 30']]) {
    await go(pg, `${base}?lang=zh`);
    await placePair(start); await seen();
    const x0 = await pg.evaluate(fixed);
    // Partly in view: the page has seen it and waits, and still waits 2 s later.
    const armed = `document.querySelector('#agents .awx').classList.contains('is-armed') && !document.querySelector('#agents .awx').classList.contains('is-play')`;
    await placePair(part); await seen();
    if (!(await pg.evaluate(armed))) fails.push(`fix example ${dir}: partly in view, it starts at once`);
    await wait(2000);
    if (!(await pg.evaluate(armed))) fails.push(`fix example ${dir}: partly in view, it starts within 2 s`);
    const w8 = await pg.evaluate(pairState);
    if (!(w8.ok === 0 && w8.bad === 1 && w8.task === 1 && w8.line === 1 && w8.moved && (w8.top < w8.bar || w8.bottom > w8.h))) fails.push(`fix example ${dir}: only partly in view it must wait, its letters where the mistake had them: ${JSON.stringify(w8)}`);
    // From above it plays to its real end; from below the run is checked, then finished.
    for (const o of (await played(pairTo('r.top - bar - 40'), { before: armed, natural: dir === 'from above' }))[0]) fails.push(`fix example ${dir}, played in: ${o}`);
    for (const o of await pg.evaluate(example)) fails.push(`fix example ${dir}, played in: ${o}`);
    const x1 = await pg.evaluate(fixed);
    if (JSON.stringify(x0) !== JSON.stringify(x1)) fails.push(`fix example ${dir}: its lines moved ${JSON.stringify(x0)} → ${JSON.stringify(x1)}`);
  }
  lap('fix example from above and below');
  // Frame by frame through the run (its animations held and stepped by 10 ms): the two letters keep
  // 0.88ch apart across or 0.78em apart up and down at every moment, the line never wraps, and nothing
  // else on it moves. Then the button plays it again from the start.
  for (const [w, h] of [[390, 844], [1440, 900]]) {
    await pg.viewport(w, h, w < 900);
    await go(pg, `${base}?lang=en`);
    await placePair('r.top - bar - 40');
    await until(`document.querySelector('#agents .awx').classList.contains('is-play') && document.querySelector('#agents .awx').getAnimations({ subtree: true }).length > 0`, 3000);
    const steps = await pg.evaluate(`(() => { const ex = document.querySelector('#agents .awx'), c = ex.querySelector('.awx-code'), slot = ex.querySelector('.awx-slot'), chs = [...ex.querySelectorAll('.awx-ch')];
      if (!ex.classList.contains('is-play') || !ex.getAnimations({ subtree: true }).length) return ['it has not started'];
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
    // The button: back at the mistake at once (read in the same evaluation as the click), then the run.
    const [run, restart] = await played(again, { peek: pairState });
    if (!(restart.moved && restart.bad === 1 && restart.ok === 0)) fails.push(`fix example ${w}px: the button does not start it again: ${JSON.stringify(restart)}`);
    for (const o of run) fails.push(`fix example ${w}px, played again: ${o}`);
    for (const o of await pg.evaluate(example)) fails.push(`fix example ${w}px, played again: ${o}`);
  }
  await pg.viewport(390, 120, true);
  await go(pg, `${base}?lang=en`);
  await placePair('r.top - bar - 10'); await seen();
  for (const o of await pg.evaluate(example)) fails.push(`fix example on a 120px-high screen (it does not fit): ${o}`);
  if (await pg.evaluate(`document.querySelector('#agents .awx').classList.contains('is-armed')`)) fails.push('fix example on a 120px-high screen: armed although it cannot be seen whole');
  lap('fix example frame by frame + short screen');
  // Playback by what shows, on a short phone screen (the window is taller than the screen).
  await pg.viewport(390, 560, true);
  await go(pg, `${base}?lang=en`);
  await scrollTo('#aw-live');
  await wait(400);
  if (await pg.evaluate(`!!window.__aw`)) fails.push('at work: the scene loads although it is folded');
  await pg.evaluate(`(document.querySelector('#aw-live > summary').click(), true)`);
  await until(`!!(${S('plan')})`);
  await scrollTo('#aw .aw-tx');
  if (!(await until(S('playing')))) fails.push('at work 390×560: opened, the scene does not start with its transcript in view');
  await wait(400);
  await scrollTo('#agents', 'top');
  const waited = await until(`${S('t')} > 0 && !window.__aw.playing`);
  const tA = await pg.evaluate(`window.__aw.t`);
  await wait(400);
  const tB = await pg.evaluate(`window.__aw.t`);
  if (!waited || tB !== tA || tA >= await pg.evaluate(`window.__aw.end`)) fails.push(`at work 390×560: scrolled back up, the scene must wait where it was (t ${tA} → ${tB})`);
  await scrollTo('#aw .aw-tx');
  if (!(await until(`${S('playing')} && window.__aw.t > ${tA}`))) fails.push('at work 390×560: back in view, the scene does not go on');
  await scrollTo('#aw .aw-tx', 'past');
  if (!(await until(`!window.__aw.playing && window.__aw.t === window.__aw.end`))) fails.push('at work 390×560: scrolled past, the scene does not settle on its end');
  // Closed and opened again: the replay plays from the start, in view.
  await scrollTo('#aw-live');
  await pg.evaluate(`(document.querySelector('#aw-live > summary').click(), true)`);
  await wait(200);
  await pg.evaluate(`(document.querySelector('#aw-live > summary').click(), true)`);
  await scrollTo('#agents .aw-bar');
  await pg.evaluate(`(document.getElementById('aw-replay').click(), true)`);
  if (!(await until(`${S('playing')} && window.__aw.t > 0.2 && window.__aw.t < window.__aw.end`))) fails.push('at work 390×560: closed and opened again, the replay does not play');
  // Folded while it plays: the clock stops where it is; unfolded, it goes on from there.
  await pg.evaluate(`(document.querySelector('#aw-live > summary').scrollIntoView({ block: 'center' }), document.querySelector('#aw-live > summary').click(), true)`);
  await wait(500);
  const f0 = await pg.evaluate(`[window.__aw.playing, window.__aw.t]`);
  await wait(550);
  const f1 = await pg.evaluate(`[window.__aw.playing, window.__aw.t]`);
  if (f0[0] || f1[0] || f0[1] !== f1[1] || !(f0[1] > 0)) fails.push(`at work: folded while playing, the scene runs on (${JSON.stringify(f0)} → ${JSON.stringify(f1)})`);
  await pg.evaluate(`(document.querySelector('#aw-live > summary').click(), true)`);
  await scrollTo('#aw .aw-tx');
  if (!(await until(`${S('playing')} && window.__aw.t > ${f1[1]}`))) fails.push('at work: unfolded, the scene does not go on');
  else { const t2 = await pg.evaluate(`window.__aw.t`); if (t2 > f1[1] + 1.5) fails.push(`at work: unfolded, the scene jumped from ${f1[1]} to ${t2}`); }
  const geo = await pg.evaluate(settle2(`[${probe('#aw')}.over, document.querySelector('#aw .aw-tx').clientHeight]`));
  for (const o of geo[0]) fails.push(`at work, opened again: ${o}`);
  if (!(geo[1] > 100)) fails.push(`at work, opened again: the transcript is ${geo[1]}px tall`);
  // Straight to the comparison: it fills although the scene never played.
  await go(pg, `${base}?lang=en`, true);
  await scrollTo('#aw-cmp');
  if (!(await until(`window.__aw && [...document.querySelectorAll('#aw-cmp .aw-row .vl')].every((v) => +getComputedStyle(v).opacity === 1)`))) fails.push('at work 390×560: the comparison stays empty when scrolled to before the scene reaches it');
  lap('scene playback');
  // Arriving below the transcript (straight to #cas, or a jump that leaves only a sliver of it): the
  // checks show their end, 12 / 12 and every row, not an empty list waiting for a run nobody sees.
  const checksShown = `(() => { const rows = [...document.querySelectorAll('#aw .aw-cr')]; return { n: document.querySelector('#aw .aw-cnt .n').textContent, rows: rows.length, shown: rows.filter((r) => +getComputedStyle(r).opacity === 1).length, end: window.__aw && window.__aw.t === window.__aw.end }; })()`;
  // A fragment can finish scrolling before load, or pause after its first few pixels.
  // Observe just this navigation, then require three still frames at the open table.
  const watchCas = `
    if (window === top && location.hash === '#cas') {
      const state = window.__casScroll = { moved: false, ended: false, quiet: 0 };
      addEventListener('scroll', () => { state.quiet = 0; state.moved = true; state.ended = false; }, { passive: true });
      addEventListener('scrollend', () => { state.ended = true; }, { passive: true });
    }`;
  const quietScroll = `new Promise((ok) => {
    const state = window.__casScroll;
    if (!state) throw new Error('missing scroll observer for the direct #cas navigation');
    const t0 = performance.now();
    let frame;
    const sample = () => {
      const table = document.getElementById('cas'), fold = document.getElementById('aw-live');
      if (!table || !fold) return { top: null, bottom: null, h: innerHeight, open: false, missing: !table ? '#cas' : '#aw-live' };
      const r = table.getBoundingClientRect();
      return { top: Math.round(r.top), bottom: Math.round(r.bottom), h: innerHeight, open: fold.open };
    };
    const timer = setTimeout(() => { cancelAnimationFrame(frame); ok({ settled: false, at: sample() }); }, 6000);
    const check = () => {
      if (state.moved && state.ended && ++state.quiet >= 3) {
        const at = sample();
        if (at.open && at.top < at.h && at.bottom > 0 && performance.now() - t0 <= 6000) {
          clearTimeout(timer); ok({ settled: true, at }); return;
        }
      }
      frame = requestAnimationFrame(check);
    };
    frame = requestAnimationFrame(check);
  })`;
  await pg.viewport(390, 844, true);
  for (const how of ['#cas', 'jump']) {
    if (how === '#cas') {
      const { identifier } = await pg.call('Page.addScriptToEvaluateOnNewDocument', { source: watchCas });
      try { await pg.navigate(`${base}?lang=zh#cas`); }
      finally { await pg.call('Page.removeScriptToEvaluateOnNewDocument', { identifier }); }
    } else await pg.navigate(`${base}?lang=zh`);
    await pg.evaluate(`document.fonts.ready.then(() => true)`);
    if (how === 'jump') await pg.evaluate(`(document.documentElement.style.scrollBehavior = 'auto', document.getElementById('aw-live').open = true, true)`);
    else {
      // Straight to #cas: the page lands on it (its fold opened) before the check scrolls on.
      const { settled, at } = await pg.evaluate(quietScroll);
      if (!(at.open && at.top < at.h && at.bottom > 0)) fails.push(`at work 390×844 zh via #cas: the page does not land on the build table: ${JSON.stringify(at)}`);
      else if (!settled) fails.push(`at work 390×844 zh via #cas: the page's scrolling never came to rest in 6 s`);
      // A smooth scroll can pass the scene on the way to #cas. Let it mount if so, but a
      // direct landing can miss it entirely. Only the jump to the checks requires a mount.
      await until(`!!(${S('plan')})`, 3000);
    }
    // The page already has the checks. Jump there even if the scene hasn't loaded yet.
    await pg.evaluate(`(() => { document.documentElement.style.scrollBehavior = 'auto'; const c = document.querySelector('#aw .aw-cnt').getBoundingClientRect(); scrollTo(0, scrollY + c.top - 120); return true; })()`);
    const got = await until(`window.__aw && window.__aw.plan && (() => { const r = ${checksShown}; return r.end && r.n === '12' && r.shown === r.rows && r.rows === 12; })()`, 3000);
    if (!got) fails.push(`at work 390×844 zh via ${how}: the checks above a transcript nobody saw play stay empty: ${JSON.stringify(await pg.evaluate(checksShown))}`);
  }
  // Opened above the fold, then one jump to the checks: the transcript never crossed the screen, and the
  // checks still show their end.
  await go(pg, `${base}?lang=zh`);
  await pg.evaluate(`(() => { const r = document.getElementById('aw-live').getBoundingClientRect(); scrollTo(0, scrollY + r.top - 670); return true; })()`);
  await pg.evaluate(`(document.querySelector('#aw-live > summary').click(), true)`);
  if (!(await until(`!!(${S('plan')})`, 3000))) fails.push('at work 390×844 zh, opened then one jump to the checks: the scene did not mount before the jump');
  await wait(200);
  await pg.evaluate(`(() => { const r = document.querySelector('#aw .aw-ck').getBoundingClientRect(); scrollTo(0, scrollY + r.top - 75); return true; })()`);
  if (!(await until(`(() => { const r = ${checksShown}; return r.end && r.n === '12' && r.shown === 12; })()`, 2200))) fails.push(`at work 390×844 zh, opened then one jump to the checks: they stay empty: ${JSON.stringify(await pg.evaluate(checksShown))}`);
  // The fix example played from its button while still waiting: it plays, stops waiting, and reads out
  // the passed check, not the mistake.
  await go(pg, `${base}?lang=zh`);
  await placePair('r.bottom + 600'); await seen();
  await placePair('r.top - 40'); await seen();
  const pre = await pg.evaluate(`[document.querySelector('#agents .awx').classList.contains('is-play'), document.querySelector('#agents .awx-bad').getAttribute('aria-hidden')]`);
  if (!(pre[0] === false && pre[1] === 'false')) fails.push(`fix example, top 40px under the bar: it should still wait and read the mistake: ${JSON.stringify(pre)}`);
  for (const o of (await played(again))[0]) fails.push(`fix example played from its button while waiting: ${o}`);
  for (const o of await pg.evaluate(example)) fails.push(`fix example played from its button while waiting: ${o}`);
  const said = await pg.evaluate(`[document.querySelector('#agents .awx-bad').getAttribute('aria-hidden'), document.querySelector('#agents .awx-ok').getAttribute('aria-hidden')]`);
  if (!(said[0] === 'true' && said[1] === 'false')) fails.push(`fix example played from its button: a screen reader still hears the mistake: ${JSON.stringify(said)}`);
  // Watch the animations themselves: a queued animationstart can still belong to the run just finished.
  const rerun = await pg.evaluate(`new Promise((ok) => { const ex = document.querySelector('#agents .awx'), began = new Set();
    const sample = () => {
      for (const a of ex.getAnimations({ subtree: true })) {
        if (a.pending || a.playState === 'running') began.add(a.animationName || a.transitionProperty || 'an animation');
      }
    };
    ${pairTo('r.top - bar - 40')};
    let frame;
    const tick = () => { sample(); frame = requestAnimationFrame(tick); };
    tick();
    setTimeout(() => { cancelAnimationFrame(frame); sample(); ok([...began]); }, 300); })`);
  if (rerun.length) fails.push(`fix example: played from its button, it starts again when it comes into view: ${rerun.slice(0, 4).join(', ')}`);
  // The fix example waiting, then the screen turns too short for its pair: it shows, never stays blank.
  await go(pg, `${base}?lang=en`);
  await placePair('r.top - (innerHeight - 50)'); await seen();
  const armed0 = await pg.evaluate(`[document.querySelector('#agents .awx').classList.contains('is-armed'), document.querySelector('#agents .awx').classList.contains('is-play')]`);
  if (!(armed0[0] && !armed0[1])) fails.push(`fix example: half in view it must be waiting before the resize: ${JSON.stringify(armed0)}`);
  await pg.viewport(844, 120, true);
  // The resize reaches the page in its next frame (the page re-aims or gives up there); then it has seen the pair.
  await pg.evaluate(settle2('true')); await seen();
  if (await pg.evaluate(`document.querySelector('#agents .awx').classList.contains('is-armed')`)) fails.push('fix example: still waiting after a resize left no room for it');
  for (const o of await pg.evaluate(example)) fails.push(`fix example, waiting, then a screen too short for it: ${o}`);
  lap('arrivals below the transcript + fix example button and resize');
  await pg.viewport(390, 560, true);
  // Reduced motion: the fix example and the opened scene at their end at once, nothing plays.
  await pg.motion('reduce');
  await go(pg, `${base}?lang=zh`);
  await scrollTo('#agents .awx');
  for (const o of await pg.evaluate(example)) fails.push(`fix example, reduced motion: ${o}`);
  await pg.evaluate(`(document.getElementById('aw-live').open = true)`);
  await scrollTo('#aw .aw-tx');
  if (!(await until(`${S('end')} && window.__aw.t === window.__aw.end && !window.__aw.playing && [...document.querySelectorAll('#aw-cmp .aw-row .vl')].every((v) => +getComputedStyle(v).opacity === 1)`))) fails.push('at work, reduced motion: the window and the comparison must show their end at once');
  await pg.motion('no-preference');
  lap('reduced motion');
};

// Each case starts at its own viewport and URL. Neither page saves a theme preference.
const windowHeight = async (pg, fails, w, lang) => {
  const { scrollTo, until, S } = reader(pg);
  // The window written into the page is as tall as the one the script mounts over it (in the page's
  // language), so nothing below it moves when the script arrives (a link to #cas would land off target).
  const geom = `(() => { const q = (x) => Math.round(document.querySelector(x).getBoundingClientRect().height * 2) / 2; return { win: q('#aw'), ck: q('#aw .aw-ck'), cas: Math.round((document.getElementById('cas').getBoundingClientRect().top + scrollY) * 2) / 2 }; })()`;
  // On a normal page the scene loads only as it nears the viewport. Once asWritten lifts
  // the block, scroll it into view and measure the same document again.
  const before = await asWritten(pg, `${base}?lang=${lang}`, geom);
  await scrollTo('#aw');
  if (!(await until(`!!(${S('plan')})`))) throw new Error(`${pg.name} page: ${w}px ${lang}: the at-work scene did not mount in 4 s after scrolling to #aw`);
  const after = await pg.evaluate(`(window.__aw.start('pion', false), window.__aw.setT(window.__aw.end), ${settle2(geom)})`);
  if (JSON.stringify(before) !== JSON.stringify(after)) fails.push(`${w}px ${lang}: the at-work window changes height when its script mounts: ${JSON.stringify(before)} → ${JSON.stringify(after)}`);
};

const heroScroll = async (pg, fails, w, lang) => {
  // The hero's 0 MB, tapped with the page's own smooth scrolling: once the scroll has come to rest (it
  // moved, it ended, and three frames passed with no scroll), Pion's 0.00 MB in the build table (folded
  // twice) is readable below the top bar.
  await pg.navigate(`${base}?lang=${lang}`);
  await pg.evaluate('document.fonts.ready.then(() => true)');
  const rest = await pg.evaluate(`new Promise((ok) => { const y0 = scrollY; let moved = false, ended = false, quiet = 0; const t0 = performance.now();
    addEventListener('scroll', () => { quiet = 0; ended = false; if (scrollY !== y0) moved = true; }, { passive: true });
    addEventListener('scrollend', () => { ended = true; });
    document.querySelector('a.dock-stat[href="#cas"]').click();
    const f = () => { quiet++; if ((moved && ended && quiet >= 3) || performance.now() - t0 > 6000) { const m = document.querySelector('#cas .cas-row.is-pion .c-mb').getBoundingClientRect(), bar = document.querySelector('.topbar').getBoundingClientRect();
      ok({ top: m.top, bottom: m.bottom, bar: bar.bottom, h: innerHeight, text: document.querySelector('#cas .cas-row.is-pion .c-mb').textContent, moved, ended, quiet }); } else requestAnimationFrame(f); };
    requestAnimationFrame(f); })`);
  if (!(rest.moved && rest.ended && rest.quiet >= 3 && rest.top >= rest.bar && rest.bottom <= rest.h && rest.text === '0.00 MB')) fails.push(`${w}px ${lang}: after the hero's 0 MB scrolls to rest, Pion's 0.00 MB is not readable below the top bar: ${JSON.stringify(rest)}`);
};

// Both pages consume the same iterators. The next case is taken synchronously, before any
// await, so neither page waits for the other or takes part of a pair already in progress.
const cases = (sizes, langs) => sizes.flatMap(([w, h]) => langs.map((lang) => [w, h, lang])).values();
const shared = [
  ['written window as tall as the mounted one', windowHeight, cases([[390, 844], [320, 640], [1440, 900]], ['en', 'zh'])],
  ['hero 0 MB to the build table', heroScroll, cases([[390, 844], [1440, 900]], ['zh', 'en'])],
];
const runPage = async (pg, fails, checks) => {
  await checks(pg, fails);
  for (const [title, check, remaining] of shared) {
    const lap = lapper(pg.name + ':');
    let ran = false;
    for (const [w, h, lang] of remaining) {
      const start = performance.now();
      await pg.viewport(w, h, w < 900);
      await check(pg, fails, w, lang);
      if (TIMES) console.error(`case: ${pg.name}: ${title} ${w}×${h} ${lang} ${((performance.now() - start) / 1000).toFixed(3)} s`);
      ran = true;
    }
    if (ran) lap(title);
  }
};

const mainLap = lapper('main:');
let layoutFails = [], readingFails = [];
try {
  await connect();
  const [a, b] = await Promise.all([openPage('layout'), openPage('reading')]);
  mainLap('chrome up, two pages open');
  await Promise.all([runPage(a, layoutFails, layoutChecks), runPage(b, readingFails, readingChecks)]);
} catch (e) {
  await die(e && e.stack || String(e));
}
clearTimeout(watchdog);
await cleanup();
mainLap('both pages done, chrome closed');
const fails = [...layoutFails, ...readingFails];
if (fails.length) {
  for (const f of fails) console.error(`FAIL: ${f}`);
  process.exit(1);
}
console.log('PASS: layout (commands fully visible and unwrapped, terminal card fits, no sideways scroll) at 1440, 1024, 390, 375 and 320 px, EN and ZH; at work, built for agents, compile speed, binary size, runtime: the page\'s end states are the drawn ones, every end state clean at 1440, 1024, 768 and 390 px (32 + 16), the runs without sideways jumps; in every build & disk frame all 14 library rows stationary at 60fps with linear shared clock; marks on the first line of multi-line text; one text line per section, no text cut, chart labels inside their axis and on their dots, bar groups aligned, no line opening with a full-width bracket (1440, 1024, 768, 390 px, dark EN and light ZH); contrast in both themes (information 4.5:1, decoration 3:1); the fix example at its end on one line at every width with and without script, played in only once its line and status show below the top bar, from above and from below (the line shown while it waits), the letters never meeting frame by frame, nothing else moving, played again from its button, at its end at once on a screen too short for it, on a phone\'s first screen with the button to the scene; the scene loaded only when opened, every end state and the written one clean at 360 and 320 px, re-laid on a new width, played only in view, replayed after closing and opening, stopped while folded and going on when unfolded, the comparison filled when scrolled to, the hero\'s 0 MB opening the build table, the checks at their end when arrived at below the transcript (#cas, a jump, or opened and then one jump to them), the fix example played from its button while waiting (and then read as passed, not started again), the fix example shown when a resize leaves no room for it, reduced motion at its end');
process.exit(0);
