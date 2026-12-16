// Lays the generated page out in headless Chrome / Chromium and verifies layout, zero overflow,
// zero text clipping/overlap, WCAG 2.1 contrast, static no-JS completeness, localized assets,
// prefers-reduced-motion idle stop, and all interactive controls across 5 viewports (EN & ZH).
// Used by site/run_e2e.sh:
//   node site/check_layout.mjs <dist>
// The browser is $PION_SITE_CHROME, else the first Chrome/Chromium found on this machine.
// Set SITE_SKIP_LAYOUT=1 to skip (the run says so); otherwise a missing browser is a failure.
import fs from 'fs';
import http from 'http';
import os from 'os';
import path from 'path';
import { spawn } from 'child_process';

const TIMES = process.env.SITE_LAYOUT_TIMES === undefined
  ? process.env.GITHUB_ACTIONS === 'true'
  : process.env.SITE_LAYOUT_TIMES === '1';
const tStart = performance.now();
if (TIMES) process.on('exit', (code) => console.error(`time: layout total ${((performance.now() - tStart) / 1000).toFixed(1)} s (code ${code})`));

const dist = path.resolve(process.argv[2] || '');
if (process.env.SITE_SKIP_LAYOUT === '1') {
  console.log('SKIP: layout check (SITE_SKIP_LAYOUT=1)');
  process.exit(0);
}

const candidates = [
  process.env.PION_SITE_CHROME,
  process.env.CHROME_BIN,
  '/usr/bin/google-chrome',
  '/usr/bin/google-chrome-stable',
  '/usr/bin/chromium',
  '/usr/bin/chromium-browser',
  '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',
].filter(Boolean);
const chrome = candidates.find((p) => fs.existsSync(p));
if (!chrome) {
  console.error('FAIL: no Chrome/Chromium for the layout check (set PION_SITE_CHROME, or SITE_SKIP_LAYOUT=1 to skip)');
  process.exit(1);
}

const types = {
  '.html': 'text/html; charset=utf-8',
  '.css': 'text/css; charset=utf-8',
  '.mjs': 'text/javascript; charset=utf-8',
  '.wasm': 'application/wasm',
  '.svg': 'image/svg+xml',
  '.webp': 'image/webp',
  '.mp4': 'video/mp4',
  '.woff2': 'font/woff2',
};

const server = http.createServer((q, s) => {
  let p = decodeURIComponent(q.url.split('?')[0]);
  if (p.endsWith('/')) p += 'index.html';
  const f = path.join(dist, path.normalize(p));
  if (!f.startsWith(dist)) { s.writeHead(403); s.end(); return; }
  fs.readFile(f, (e, d) => {
    if (e) { s.writeHead(404); s.end(); return; }
    const ext = path.extname(f);
    s.writeHead(200, {
      'content-type': types[ext] || 'application/octet-stream',
      'cache-control': ext === '.html' ? 'no-store' : 'private, max-age=3600',
    });
    s.end(d);
  });
});
await new Promise((ok) => server.listen(0, '127.0.0.1', ok));
const base = `http://127.0.0.1:${server.address().port}/`;

const profile = fs.mkdtempSync(path.join(os.tmpdir(), 'pion-site-layout-'));
let proc = null, exited = Promise.resolve(), ws = null, cleaning = null;
const cleanup = () => cleaning || (cleaning = (async () => {
  try { if (ws) ws.close(); } catch {}
  try { if (proc) proc.kill('SIGKILL'); } catch {}
  if (server.closeAllConnections) server.closeAllConnections();
  server.close();
  let t = null;
  try { await Promise.race([exited, new Promise((ok) => { t = setTimeout(ok, 3000); })]); } finally { clearTimeout(t); }
  try { fs.rmSync(profile, { recursive: true, force: true, maxRetries: 5, retryDelay: 100 }); } catch {}
})());
// Ends the current browser (the page server keeps running for the next one).
const closeBrowser = async () => {
  try { if (ws) ws.close(); } catch {}
  try { if (proc) proc.kill('SIGKILL'); } catch {}
  let t = null;
  try { await Promise.race([exited, new Promise((ok) => { t = setTimeout(ok, 3000); })]); } finally { clearTimeout(t); }
  ws = null; proc = null;
};
const die = async (msg) => { console.error(`FAIL: ${msg}`); await cleanup(); process.exit(1); };
const watchdog = setTimeout(() => die('layout check timed out'), 120000);

let seq = 0;
const pending = new Map(), listeners = new Map();
const cdp = (sessionId, method, params = {}) => new Promise((ok, fail) => {
  const id = ++seq;
  pending.set(id, { ok, fail, method });
  ws.send(JSON.stringify(sessionId ? { id, method, params, sessionId } : { id, method, params }));
});

// webgl: software WebGL 2 (SwiftShader) for the hero scene; every other check runs without a GPU, which keeps it fast.
const connect = async ({ webgl = false } = {}) => {
  const isHeadlessShell = path.basename(chrome).includes('headless-shell');
  const args = [
    ...(isHeadlessShell ? [] : ['--headless=new']),
    '--no-sandbox',
    ...(webgl ? ['--use-angle=swiftshader', '--enable-unsafe-swiftshader'] : ['--disable-gpu']),
    '--hide-scrollbars',
    '--no-first-run',
    '--no-default-browser-check',
    '--disable-background-timer-throttling',
    '--disable-renderer-backgrounding',
    '--disable-backgrounding-occluded-windows',
    '--remote-debugging-port=0',
    '--use-mock-keychain',
    `--user-data-dir=${path.join(profile, webgl ? 'webgl' : 'plain')}`,
    'about:blank',
  ];
  proc = spawn(chrome, args, { stdio: ['ignore', 'ignore', 'pipe'] });
  exited = new Promise((ok) => { proc.once('exit', ok); proc.once('error', ok); });
  const url = await new Promise((ok, fail) => {
    let err = '';
    proc.once('error', (e) => fail(new Error(`cannot start ${chrome}: ${e.message}`)));
    proc.stderr.on('data', (c) => {
      err += c;
      const m = err.match(/DevTools listening on (ws:\/\/127\.0\.0\.1:\d+\/\S+)\r?\n/);
      if (m) ok(m[1]);
    });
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
    const ls = listeners.get(m.sessionId || '');
    if (ls) for (const f of [...ls]) f(m);
  };
  ws.onclose = () => {
    for (const p of pending.values()) p.fail(new Error(`${p.method}: DevTools connection closed`));
    pending.clear();
  };
  await new Promise((ok, fail) => { ws.onopen = ok; ws.onerror = () => fail(new Error(`cannot connect to ${url}`)); });
};

const NAV_MS = 15000;
const openPage = async (name) => {
  const { browserContextId } = await cdp('', 'Target.createBrowserContext', { disposeOnDetach: true });
  const { targetId } = await cdp('', 'Target.createTarget', { url: 'about:blank', browserContextId, newWindow: true });
  const { sessionId } = await cdp('', 'Target.attachToTarget', { targetId, flatten: true });
  const ls = new Set();
  listeners.set(sessionId, ls);
  const call = (method, params) => cdp(sessionId, method, params);
  const on = (f) => { ls.add(f); return () => ls.delete(f); };
  const pageErrors = [];
  const badResponses = [];
  const requests = [];
  on((m) => {
    if (m.method === 'Network.requestWillBeSent') requests.push(m.params.request.url);
    if (m.method === 'Runtime.exceptionThrown') {
      const d = m.params.exceptionDetails;
      pageErrors.push((d.exception && d.exception.description) || d.text || 'uncaught exception');
    } else if (m.method === 'Network.responseReceived') {
      const r = m.params.response;
      if (r.status >= 400 && r.url.startsWith(base)) badResponses.push(`${r.status} ${r.url}`);
    }
  });
  const pg = {
    name, call, pageErrors, badResponses, requests,
    async close() {
      listeners.delete(sessionId);
      await cdp('', 'Target.disposeBrowserContext', { browserContextId });
    },
    onEvent: on,
    async evaluate(expr) {
      const r = await call('Runtime.evaluate', { expression: expr, awaitPromise: true, returnByValue: true });
      if (r.exceptionDetails) throw new Error(`${name} page: ${(r.exceptionDetails.exception && r.exceptionDetails.exception.description) || r.exceptionDetails.text}`);
      return r.result.value;
    },
    viewport: (width, height, mobile) => call('Emulation.setDeviceMetricsOverride', { width, height, deviceScaleFactor: 1, mobile }),
    scripts: (on) => call('Emulation.setScriptExecutionDisabled', { value: !on }),
    motion: (value) => call('Emulation.setEmulatedMedia', { features: [{ name: 'prefers-reduced-motion', value }] }),
    async navigate(url) {
      const loaded = new Set();
      let want = null, done = null, t = null;
      const off = on((m) => {
        if (m.method === 'Page.lifecycleEvent' && m.params.name === 'load') {
          loaded.add(m.params.loaderId);
          if (want && loaded.has(want)) done();
        }
      });
      try {
        await new Promise((ok, fail) => {
          done = ok;
          t = setTimeout(() => fail(new Error(`${name} page: ${url} did not load in ${NAV_MS / 1000} s`)), NAV_MS);
          call('Page.navigate', { url }).then((r) => {
            if (r.errorText) return fail(new Error(`${name} page: ${url} did not load: ${r.errorText}`));
            if (!r.loaderId) return fail(new Error(`${name} page: ${url} had no loaderId`));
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
  await call('Runtime.enable');
  await pg.motion('no-preference');
  return pg;
};

const SIZES = [[1440, 900], [1024, 768], [390, 844], [375, 812], [320, 640]];

// Zero truncation in the dense rows: every child stays inside its row and siblings never overlap.
const CONTAIN = `(() => {
  const out = [];
  const rowsSel = '#ar-app .ar-band-head, #ar-app .ar-tl-foot, #ar-app .ar-bar, #wf-window .wf-win-bar, #wt-panel .wt-bar-row, #wt-panel .wt-lane, #wt-panel .lk-head, #wt-panel .par-head, #ci-gate .gate-row, #speed .metric-head, #speed .scale-line, #software .sw-name-row';
  const vis = (el) => { const cs = getComputedStyle(el); const r = el.getBoundingClientRect(); return cs.display !== 'none' && cs.visibility !== 'hidden' && r.width > 0.5 && r.height > 0.5; };
  for (const row of document.querySelectorAll(rowsSel)) {
    if (!vis(row)) continue;
    const rr = row.getBoundingClientRect();
    const kids = [...row.children].filter(vis);
    for (const k of kids) {
      const kr = k.getBoundingClientRect();
      if (kr.left < rr.left - 1 || kr.right > rr.right + 1) out.push('truncated ' + JSON.stringify(k.textContent.trim().slice(0, 28)) + ' runs out of its row (' + Math.round(kr.right - rr.right) + 'px)');
      if (k.scrollWidth > k.clientWidth + 1 && getComputedStyle(k).overflow !== 'visible') out.push('clipped text ' + JSON.stringify(k.textContent.trim().slice(0, 28)));
    }
    for (let i = 0; i < kids.length; i++) for (let j = i + 1; j < kids.length; j++) {
      const a = kids[i].getBoundingClientRect(), b = kids[j].getBoundingClientRect();
      if (a.right > b.left + 1 && b.right > a.left + 1 && a.bottom > b.top + 1 && b.bottom > a.top + 1) out.push('overlap in row: ' + JSON.stringify(kids[i].textContent.trim().slice(0, 20)) + ' & ' + JSON.stringify(kids[j].textContent.trim().slice(0, 20)));
    }
  }
  return out;
})()`;

const MEASURE_VIEWPORT = `(async () => {
  await document.fonts.ready;
  await new Promise((ok) => requestAnimationFrame(() => requestAnimationFrame(ok)));
  const out = [];
  const doc = document.documentElement;
  if (doc.scrollWidth > window.innerWidth + 1) {
    out.push('page overflows horizontally: ' + doc.scrollWidth + ' > ' + window.innerWidth);
  }
  for (const id of ['hero-stage', 'workflow', 'tooling', 'speed', 'software', 'handoff']) {
    const el = document.getElementById(id);
    if (!el) { out.push('missing section #' + id); continue; }
    const r = el.getBoundingClientRect();
    if (r.width < 100 || r.height < 100) out.push('section #' + id + ' collapsed: ' + Math.round(r.width) + 'x' + Math.round(r.height));
  }

  // Zero text clipping in critical controls (nav items, buttons, run window bar, pills, metric heads)
  const clipSel = '#site-nav a, #site-nav button, .btn-pill, .hero-ctrl, .ar-replay, .ar-title, .win-pill, .copy-btn, .copy-btn-mini, .ar-band-tag, .wt-bar-name, .lk-head b';
  for (const el of document.querySelectorAll(clipSel)) {
    const cs = getComputedStyle(el);
    if (cs.display === 'none' || cs.visibility === 'hidden' || parseFloat(cs.opacity) < 0.1) continue;
    const r = el.getBoundingClientRect();
    if (r.width < 1 || r.height < 1) continue;
    if (el.scrollWidth > el.clientWidth + 2) {
      out.push('clipped control ' + JSON.stringify(el.textContent.trim()) + ': scrollW=' + el.scrollWidth + ' > clientW=' + el.clientWidth);
    }
    if (r.right > window.innerWidth + 1.5) {
      out.push('control runs off viewport ' + JSON.stringify(el.textContent.trim()) + ': right=' + r.right.toFixed(1));
    }
  }

  // Section 02 run window: native (transform:none, no device photo), as wide as the section's
  // content column (1240 px at 1440), inside the viewport, and its timeline fills the window width.
  {
    const app = document.getElementById('ar-app');
    const inner = document.querySelector('#tooling .sec-inner');
    if (app && inner) {
      const ar = app.getBoundingClientRect();
      const cs = getComputedStyle(inner);
      const content = inner.clientWidth - parseFloat(cs.paddingLeft) - parseFloat(cs.paddingRight);
      if (getComputedStyle(app).transform !== 'none') out.push('#ar-app must use native transform:none (no matrix3d blur)');
      if (document.querySelector('#tooling img')) out.push('Section 02 must not frame the run window in a device photo');
      if (Math.abs(ar.width - content) > 1) out.push('#ar-app is ' + Math.round(ar.width) + 'px wide, the section content is ' + Math.round(content) + 'px');
      if (window.innerWidth >= 1440 && ar.width < 1239) out.push('#ar-app is narrower than 1240px at ' + window.innerWidth + 'px: ' + Math.round(ar.width));
      if (ar.left < -0.5 || ar.right > window.innerWidth + 0.5) out.push('#ar-app runs off the viewport');
      const tl = document.getElementById('ar-tl');
      if (tl && !tl.hidden) {
        const tr = tl.getBoundingClientRect();
        // Two CAS / cache hits in one lane never cover each other (centres at least a diameter apart).
        for (const [li, lane] of [...tl.querySelectorAll('.ar-tl-track')].entries()) {
          const dots = [...lane.querySelectorAll('.ar-tl-hit')].map((d) => d.getBoundingClientRect()).filter((r) => r.width > 0.5);
          for (let i = 0; i < dots.length; i++) for (let j = i + 1; j < dots.length; j++) {
            const a = dots[i], b = dots[j];
            const d = Math.hypot(a.left + a.width / 2 - b.left - b.width / 2, a.top + a.height / 2 - b.top - b.height / 2);
            if (d < Math.min(a.width, b.width) - 0.5) out.push('timeline lane ' + (li + 1) + ': two hits overlap (' + d.toFixed(1) + 'px apart)');
          }
        }
        if (Math.abs(tr.width - ar.width) > 1) out.push('#ar-tl does not span the run window');
        // Phones: the whole section in about one screen.
        if (window.innerWidth === 390) {
          const sec = document.getElementById('tooling').getBoundingClientRect();
          if (ar.height >= 460) out.push('#ar-app is ' + Math.round(ar.height) + 'px tall at 390px (budget < 460)');
          if (sec.height >= 900) out.push('#tooling is ' + Math.round(sec.height) + 'px tall at 390px (budget < 900)');
        }
        for (const n of tl.querySelectorAll('.ar-tl-tl, .ar-tl-note > span')) {
          const r = n.getBoundingClientRect();
          if (r.width < 0.5) continue; // hidden on narrow screens
          if (r.left < tr.left - 0.5 || r.right > tr.right + 0.5) out.push('timeline label ' + JSON.stringify(n.textContent) + ' runs out of the window');
        }
      }
    }
  }

  // Section 04 equal-size horizontal carousel: all 12 .sw-item cards must match width & height (<= 2px),
  // and every card shows a real screenshot or a real clip (with its poster), never a text-only stand-in.
  const swItems = [...document.querySelectorAll('#sw-track .sw-item')];
  if (document.querySelector('#sw-track .sw-terminal')) out.push('Section 04 still has a text-only .sw-terminal card');
  for (const [i, it] of swItems.entries()) {
    const img = it.querySelector('.sw-figure img');
    const v = it.querySelector('.sw-figure video');
    if (v) {
      const poster = it.querySelector('.sw-figure img.sw-poster');
      if (!v.dataset.poster || !v.dataset.videoSrc || !v.dataset.videoSrc.endsWith('.mp4')) out.push('sw-item #' + i + ' video lacks data-poster or data-video-src');
      if (!poster || poster.getAttribute('src') !== v.dataset.poster) out.push('sw-item #' + i + ' video has no poster <img> matching its data-poster');
      if (v.getAttribute('preload') !== 'none' || !v.muted || !v.loop || !v.hasAttribute('playsinline')) out.push('sw-item #' + i + ' video must be muted, loop, playsinline, preload="none"');
      if (getComputedStyle(v).pointerEvents !== 'none') out.push('sw-item #' + i + ' video takes pointer events (it would block dragging the track)');
      if (!it.querySelector('.sw-media-badge')) out.push('sw-item #' + i + ' video has no VIDEO badge');
    } else if (!img || !img.getAttribute('src')) {
      out.push('sw-item #' + i + ' has neither an image nor a video');
    }
  }
  if (swItems.length !== 12) {
    out.push('expected 12 .sw-item cards in #sw-track, got ' + swItems.length);
  } else {
    const r0 = swItems[0].getBoundingClientRect();
    for (let i = 1; i < swItems.length; i++) {
      const ri = swItems[i].getBoundingClientRect();
      if (Math.abs(ri.width - r0.width) > 2 || Math.abs(ri.height - r0.height) > 2) {
        out.push('sw-item #' + i + ' size mismatch: ' + Math.round(ri.width) + 'x' + Math.round(ri.height) + ' vs ' + Math.round(r0.width) + 'x' + Math.round(r0.height));
      }
    }
  }

  // The navbar, gallery and inline status marks must survive text replacement in both languages.
  const textNodes = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
  for (let node; (node = textNodes.nextNode());) {
    if (!node.parentElement.closest('script, style') && /[←→↑↓↗↘↙↖↻↺✓✔]/u.test(node.data)) {
      out.push('font-dependent icon: ' + node.data.trim());
    }
  }
  const icons = [...document.querySelectorAll('svg.icon')];
  if (icons.length !== 14 || document.querySelectorAll('.icon-out').length !== 6) out.push('missing inline icons');
  for (const svg of icons) {
    const ref = svg.querySelector('use')?.getAttribute('href');
    if (!ref?.startsWith('#icon-') || document.querySelectorAll(ref).length !== 1 ||
        svg.getAttribute('aria-hidden') !== 'true' || getComputedStyle(svg).stroke !== getComputedStyle(svg).color) {
      out.push('invalid local icon ' + ref);
    }
  }
  const arrows = [...document.querySelectorAll('.sw-nav-btn')];
  const checkArrows = () => {
    for (const [i, btn] of arrows.entries()) {
      const svg = btn.querySelector('svg');
      const use = svg?.querySelector('use');
      if (use?.getAttribute('href') !== '#icon-arrow') { out.push('missing shared arrow'); continue; }
      const r = btn.getBoundingClientRect(), box = svg.getBoundingClientRect();
      const ink = use.getBBox(), m = use.getScreenCTM();
      const near = (a, b) => Math.abs(a - b) < 0.05;
      const label = doc.dataset.lang === 'zh' ? ['上一个产品', '下一个产品'] : ['Previous product', 'Next product'];
      if (btn.getAttribute('aria-label') !== label[i] || r.width !== 40 || r.height !== 40 ||
          box.width !== 16 || box.height !== 16 || !near(box.x + 8, r.x + 20) || !near(box.y + 8, r.y + 20) ||
          !near(m.a, i ? 1 : -1) || !near(m.d, 1) || !near(m.b, 0) || !near(m.c, 0) ||
          !near(ink.x + ink.width / 2, 8) || !near(ink.y + ink.height / 2, 8) ||
          !near(ink.width + parseFloat(getComputedStyle(use).strokeWidth), 11.5) ||
          !near(ink.height + parseFloat(getComputedStyle(use).strokeWidth), 10)) out.push('gallery arrow ' + i);
    }
  };
  checkArrows();
  const fallback = document.createElement('style');
  fallback.textContent = '.sw-nav-btn { font-family: monospace !important; font-size: 0 !important }';
  document.head.append(fallback);
  try { checkArrows(); } finally { fallback.remove(); }

  // The gallery counter reads 01 at the start and the last card's number once the track is at its end.
  {
    const track = document.getElementById('sw-track');
    const cur = document.getElementById('sw-count-cur');
    if (!track || !cur) out.push('missing #sw-track or #sw-count-cur');
    else {
      const total = String(swItems.length).padStart(2, '0');
      const saved = track.scrollLeft;
      const settle = () => new Promise((ok) => requestAnimationFrame(() => requestAnimationFrame(ok)));
      track.scrollLeft = 0;
      track.dispatchEvent(new Event('scroll'));
      await settle();
      if (!arrows[0].disabled || arrows[1].disabled) out.push('gallery disabled state at start');
      if (cur.textContent !== '01') out.push('gallery counter at the start reads ' + cur.textContent);
      track.scrollLeft = track.scrollWidth;
      track.dispatchEvent(new Event('scroll'));
      await settle();
      if (arrows[0].disabled) out.push('previous disabled at end');
      if (cur.textContent !== total) out.push('gallery counter at the end reads ' + cur.textContent + ', want ' + total);
      if (!document.getElementById('btn-sw-next').disabled) out.push('next arrow still enabled at the end of the track');
      track.scrollLeft = saved;
      track.dispatchEvent(new Event('scroll'));
      await settle();
    }
  }

  // Sibling overlap check inside key containers
  const overlapGroups = [
    ['nav', '#site-nav .nav-inner > *'],
    ['hero-ctas', '.hero-ctas > *'],
    ['hero-bottom', '.hero-bottom > *'],
    ['ar-bar', '.ar-bar > *'],
    ['speed-metrics', '.metric-rows > .metric-row'],
    ['wt-lanes', '#wt-lanes > *'],
    ['wt-bars', '#wt-bars > *'],
    ['par-head', '#wt-panel .par-head > *'],
    ['sw-nav', '#software .sw-nav > *'],
    ['ci-gate', '#ci-gate > *'],
    ['ar-band-pion', '#ar-tl .ar-band-head.is-pion > *'],
    ['ar-band-rust', '#ar-tl .ar-band-head.is-rust > *'],
    ['ar-foot', '#ar-tl .ar-tl-foot > *'],
    ['handoff', '.handoff-inner > :not(footer):not(.sec-bg-img)'],
    ['footer', '.footer-inner > *'],
  ];
  const overlap = (a, b) => a.right > b.left + 1 && b.right > a.left + 1 && a.bottom > b.top + 1 && b.bottom > a.top + 1;
  for (const [label, sel] of overlapGroups) {
    const els = [...document.querySelectorAll(sel)].filter((el) => {
      const cs = getComputedStyle(el);
      if (cs.display === 'none' || cs.visibility === 'hidden') return false;
      const r = el.getBoundingClientRect();
      return r.width > 1 && r.height > 1;
    });
    for (let i = 0; i < els.length; i++) {
      const ra = els[i].getBoundingClientRect();
      for (let j = i + 1; j < els.length; j++) {
        const rb = els[j].getBoundingClientRect();
        if (overlap(ra, rb)) {
          out.push(label + ' siblings overlap: ' + JSON.stringify(els[i].textContent.trim().slice(0, 24)) + ' & ' + JSON.stringify(els[j].textContent.trim().slice(0, 24)));
        }
      }
    }
  }
  return out.concat(${CONTAIN});
})()`;

const CHECK_CONTRAST = `(() => {
  const parseRgb = (s) => {
    const m = s && s.match(/rgba?\\((\\d+(?:\\.\\d+)?),\\s*(\\d+(?:\\.\\d+)?),\\s*(\\d+(?:\\.\\d+)?)(?:,\\s*(\\d+(?:\\.\\d+)?))?\\)/);
    return m ? [+m[1], +m[2], +m[3], m[4] === undefined ? 1 : +m[4]] : null;
  };
  const blend = (fg, bg) => {
    const a = fg[3];
    return [fg[0] * a + bg[0] * (1 - a), fg[1] * a + bg[1] * (1 - a), fg[2] * a + bg[2] * (1 - a), 1];
  };
  const lum = (c) => {
    const f = (v) => { const x = v / 255; return x <= 0.03928 ? x / 12.92 : Math.pow((x + 0.055) / 1.055, 2.4); };
    return 0.2126 * f(c[0]) + 0.7152 * f(c[1]) + 0.0722 * f(c[2]);
  };
  const ratio = (c1, c2) => { const l1 = lum(c1), l2 = lum(c2); return (Math.max(l1, l2) + 0.05) / (Math.min(l1, l2) + 0.05); };
  const effectiveBg = (el) => {
    const stack = [];
    for (let cur = el; cur && cur.nodeType === 1; cur = cur.parentElement) {
      const c = parseRgb(getComputedStyle(cur).backgroundColor);
      if (c && c[3] > 0.001) {
        stack.push(c);
        if (c[3] >= 0.999) break;
      }
    }
    let bg = [242, 241, 237, 1];
    for (let i = stack.length - 1; i >= 0; i--) bg = blend(stack[i], bg);
    return bg;
  };
  const decoSel = '.sec-kicker, .ar-title, .ar-tl-name, .ar-tl-tl, .win-title, .monolith-caption, .tool-cli-strip, .sw-cli-pills, .scale-name, .scale-num, .footer-links, .gate-title, .gate-note, .par-foot, .ar-tl-legend';
  const roots = ['#tooling', '#speed', '#software', '.wf-copy', '.wf-window', '.ar-app', '.command-monolith', '.copy-box', '.handoff-hand', '.site-footer'];
  const out = [];
  for (const rSel of roots) {
    const root = document.querySelector(rSel);
    if (!root) continue;
    const tw = document.createTreeWalker(root, NodeFilter.SHOW_TEXT);
    let node;
    while ((node = tw.nextNode())) {
      if (!node.nodeValue || !node.nodeValue.trim()) continue;
      const el = node.parentElement;
      if (!el || el.closest('[hidden], .sr-only, [aria-hidden="true"]')) continue;
      const cs = getComputedStyle(el);
      if (cs.display === 'none' || cs.visibility === 'hidden' || parseFloat(cs.opacity) < 0.2) continue;
      const rect = el.getBoundingClientRect();
      if (rect.width < 1 || rect.height < 1) continue;
      const fgRaw = parseRgb(cs.color);
      if (!fgRaw) continue;
      const bg = effectiveBg(el);
      const fg = blend([fgRaw[0], fgRaw[1], fgRaw[2], fgRaw[3] * parseFloat(cs.opacity)], bg);
      const cr = ratio(fg, bg);
      const isDeco = !!el.closest(decoSel);
      const fs = parseFloat(cs.fontSize);
      const minCr = isDeco ? 3.0 : (fs >= 24 ? 3.0 : 4.5);
      if (cr < minCr) {
        out.push(rSel + ' low contrast (' + cr.toFixed(2) + ' < ' + minCr + '): ' + JSON.stringify(node.nodeValue.trim().slice(0, 32)));
        if (out.length >= 12) return out;
      }
    }
  }
  return out;
})()`;

// A nonzero duration on every descendant can animate inherited color one level
// per frame. Inspect the state change itself, before a later paint can hide it.
function watchReducedMotion() {
  const failures = new Set(), seen = new Set();
  const ink = 'rgb(17, 17, 19)', paper = 'rgb(242, 241, 237)';
  const check = (button, phase, color, background) => {
    const key = button.id + ' ' + phase;
    seen.add(key);
    for (const el of [button, ...button.querySelectorAll('*')]) {
      const style = getComputedStyle(el);
      for (const pseudo of [null, '::before', '::after']) {
        const s = pseudo ? getComputedStyle(el, pseudo) : style;
        if (s.transitionProperty !== 'none' && [s.transitionDuration, s.transitionDelay].some(v => v.split(',').some(t => parseFloat(t) !== 0)))
          failures.add(key + ' transition on ' + el.localName + (pseudo || ''));
      }
      if (el.closest('.cp-idle')) continue;
      if (style.color !== color || (el instanceof SVGElement && style.stroke !== color))
        failures.add(key + ' stale ' + el.localName + ' ' + style.color + '/' + style.stroke);
      if (style.visibility !== 'visible' || !Number(style.opacity) || !el.getBoundingClientRect().width)
        failures.add(key + ' hidden ' + el.localName);
    }
    const bg = getComputedStyle(button).backgroundColor;
    if (bg !== background) failures.add(key + ' background ' + bg);
  };
  const arrow = (btn, phase) => {
    const hover = !btn.disabled && btn.matches(':hover');
    check(btn, phase, btn.disabled ? 'rgb(98, 98, 105)' : hover ? paper : ink,
      btn.disabled ? 'rgba(242, 241, 237, 0.52)' : hover ? ink : 'rgba(242, 241, 237, 0.92)');
  };
  const observe = (node, attr, fn) => new MutationObserver(fn).observe(node, {attributeFilter:[attr]});
  for (const btn of document.querySelectorAll('.sw-nav-btn')) {
    arrow(btn, 'initial');
    for (const event of ['mouseenter', 'mouseleave']) btn.addEventListener(event, () => arrow(btn, event));
    observe(btn, 'disabled', () => arrow(btn, btn.disabled ? 'disabled' : 'enabled'));
  }
  for (const btn of document.querySelectorAll('.copy-btn, .copy-btn-mini')) {
    observe(btn, 'class', () => {
      if (btn.classList.contains('is-copied')) check(btn, 'copied', 'rgb(255, 255, 255)', 'rgb(35, 134, 84)');
    });
  }
  const hero = document.querySelector('#hero-bottom');
  const theme = () => {
    const dark = hero.dataset.theme === 'dark';
    check(hero.querySelector('.hero-ctrl'), hero.dataset.theme, dark ? paper : ink,
      dark ? 'rgba(18, 18, 22, 0.72)' : 'rgba(242, 241, 237, 0.78)');
  };
  theme();
  observe(hero, 'data-theme', theme);
  window.motionFailures = () => {
    for (const id of ['btn-sw-prev', 'btn-sw-next']) {
      for (const event of ['mouseenter', 'mouseleave']) if (!seen.has(id + ' ' + event)) failures.add(id + ' missed ' + event);
    }
    for (const phase of ['btn-sw-prev enabled', 'btn-sw-prev disabled', 'btn-copy copied', 'btn-copy-hand copied', 'btn-explore dark', 'btn-explore light'])
      if (!seen.has(phase)) failures.add('missing ' + phase);
    return [...failures];
  };
}

async function checkGallery() {
  const pg = await openPage('gallery');
  try {
    await pg.viewport(1440, 900, false);
    await pg.motion('reduce');
    await pg.navigate(base);
    const point = await pg.evaluate(`(async () => {
      await window.__pionSite.ready();
      await document.fonts.ready;
      const track = document.querySelector('#sw-track'), next = document.querySelector('#btn-sw-next');
      const cards = track.querySelectorAll('.sw-item');
      const frame = () => new Promise(resolve => requestAnimationFrame(resolve));
      const deadline = performance.now() + 3000;
      const stable = async read => {
        let last;
        do {
          await frame();
          const now = read();
          if (now && now === last) return;
          last = now;
        } while (performance.now() < deadline);
        throw new Error('gallery desktop layout did not settle');
      };
      await stable(() => innerWidth === 1440 && innerHeight === 900 && cards[0].offsetWidth === 520 &&
        [track.clientWidth, cards[0].offsetLeft, cards[1].offsetLeft].join(','));
      (${watchReducedMotion})();
      next.scrollIntoView({block:'center', behavior:'instant'});
      next.focus({preventScroll:true});
      await stable(() => {
        const r = next.getBoundingClientRect();
        return document.elementFromPoint(r.x + r.width/2, r.y + r.height/2) === next && [r.x,r.y].join(',');
      });
      if (track.scrollLeft !== 0 || document.activeElement !== next) throw new Error('gallery initial position / focus');
      const r = next.getBoundingClientRect();
      return {x:r.x + r.width / 2, y:r.y + r.height / 2};
    })()`);
    await pg.call('Input.dispatchMouseEvent', {type:'mouseMoved', ...point});
    await pg.evaluate(`(async () => {
      const track = document.querySelector('#sw-track');
      const deadline = performance.now() + 3000;
      while (!document.querySelector('#btn-sw-next:focus:hover')) {
        if (performance.now() >= deadline) throw new Error('gallery focus / hover');
        await new Promise(resolve => requestAnimationFrame(resolve));
      }
      // Arm before input so even synchronous scrolling cannot outrun the listener.
      window.waitGalleryScroll = () => new Promise(resolve => {
        const timer = setTimeout(() => resolve(false), 3000);
        track.addEventListener('scroll', () => requestAnimationFrame(() => requestAnimationFrame(() => {
          clearTimeout(timer);
          resolve(true);
        })), {once:true});
      });
      window.galleryAdvance = window.waitGalleryScroll();
    })()`);
    for (const type of ['keyDown', 'keyUp']) {
      await pg.call('Input.dispatchKeyEvent', {type, key:'Enter', code:'Enter', windowsVirtualKeyCode:13, text:type === 'keyDown' ? String.fromCharCode(13) : ''});
    }
    const previous = await pg.evaluate(`(async () => {
      if (!await window.galleryAdvance) throw new Error('Enter scroll timeout');
      const r = document.querySelector('#btn-sw-prev').getBoundingClientRect();
      return {x:r.x + r.width / 2, y:r.y + r.height / 2};
    })()`);
    await pg.call('Input.dispatchMouseEvent', {type:'mouseMoved', ...previous});
    await pg.call('Input.dispatchMouseEvent', {type:'mouseMoved', x:1, y:1});
    const iconFails = await pg.evaluate(`(async () => {
      const out = [], track = document.querySelector('#sw-track');
      const prev = document.querySelector('#btn-sw-prev'), next = document.querySelector('#btn-sw-next');
      const settle = () => new Promise(ok => requestAnimationFrame(() => requestAnimationFrame(ok)));
      const cards = track.querySelectorAll('.sw-item');
      const step = cards[1].offsetLeft - cards[0].offsetLeft;
      const count = document.getElementById('sw-count');
      if (step <= 0 || track.scrollLeft !== step || count.innerText !== '02 / 12' ||
          prev.disabled || next.disabled) out.push('Enter did not advance one card: ' + [step, track.scrollLeft, count.innerText, prev.disabled, next.disabled]);
      const back = window.waitGalleryScroll();
      prev.click();
      if (!await back) throw new Error('previous scroll timeout');
      if (track.scrollLeft > 2 || !prev.disabled || next.disabled || count.innerText !== '01 / 12') out.push('previous did not return to start');
      const original = document.documentElement.dataset.lang, stored = localStorage.getItem('pi_lang');
      // Exercise the real handlers without touching the system clipboard.
      let copied;
      Object.defineProperty(navigator, 'clipboard', {configurable:true, value:{writeText: async s => { copied = s; }}});
      try {
        for (const [id, source] of [['btn-copy', 'copy-prompt'], ['btn-copy-hand', 'hand-install-cmd']]) {
          const btn = document.getElementById(id);
          btn.click();
          await settle();
          if (copied !== document.getElementById(source).textContent.trim()) out.push('copy payload ' + id);
          const mark = btn.querySelector('.cp-done svg');
          for (const lang of ['en', 'zh']) {
            document.querySelector('[data-lang-btn="' + lang + '"]').click();
            if (!mark?.isConnected || !mark.getBoundingClientRect().width ||
                mark.querySelector('use').getAttribute('href') !== '#icon-check' ||
                !btn.innerText.includes(lang === 'zh' ? '已复制' : 'Copied')) out.push('copy feedback ' + id + ' ' + lang);
          }
        }

      } finally {
        delete navigator.clipboard;
        try { window.__pionSite.setLang(original); }
        finally {
          if (stored === null) localStorage.removeItem('pi_lang');
          else localStorage.setItem('pi_lang', stored);
        }
      }
      if (document.documentElement.dataset.lang !== original || localStorage.getItem('pi_lang') !== stored ||
          Object.hasOwn(navigator, 'clipboard')) out.push('gallery did not restore page state');
      return out;
    })()`);
    fails.push(...iconFails, ...await pg.evaluate('window.motionFailures()'));
    for (const e of pg.pageErrors) fails.push('gallery page console/runtime error: ' + e);
    for (const r of pg.badResponses) fails.push('gallery page failed request: ' + r);
  } finally {
    await pg.close();
  }
}

const fails = [];
try {
  await connect();
  const pg = await openPage('layout');

  // 1. Load at 1440x900, verify all images load & warp transit clears, then settle warp and check all 5 viewports x EN & ZH.
  await pg.viewport(1440, 900, false);
  await pg.navigate(base);
  await pg.evaluate(`(async () => {
    await document.fonts.ready;
    if (window.__pionSite) await window.__pionSite.ready();
    return true;
  })()`);
  const transitCleared = await pg.evaluate(`(() => {
    const d = document.documentElement;
    const tr = document.getElementById('hero-transit');
    if (d.classList.contains('is-warp-transit')) return 'is-warp-transit still set after ready()';
    if (tr) {
      const cs = getComputedStyle(tr);
      if (cs.display !== 'none' && cs.visibility !== 'hidden' && parseFloat(cs.opacity) > 0.05) {
        return '#hero-transit still visible after ready()';
      }
    }
    if (window.__pionSite && window.__pionSite.settleWarp) window.__pionSite.settleWarp();
    return '';
  })()`);
  if (transitCleared) fails.push(`warp transit: ${transitCleared}`);
  // Every request of the first screen, before anything below forces lazy images or scrolls.
  const firstScreen = [...pg.requests];

  const imgFails = await pg.evaluate(`(async () => {
    const imgs = [...document.querySelectorAll('img')];
    for (const img of imgs) img.loading = 'eager';
    await Promise.all(imgs.map((img) => img.complete ? Promise.resolve() : new Promise((ok) => { img.onload = ok; img.onerror = ok; setTimeout(ok, 4000); })));
    return imgs.filter((img) => !img.complete || img.naturalWidth === 0).map((img) => img.getAttribute('src'));
  })()`);
  for (const src of imgFails) fails.push(`image failed to load: ${src}`);

  // 1b. Section 04 clips cost the first screen nothing: no .mp4 request until the gallery nears the viewport.
  {
    const early = firstScreen.filter((u) => /\.mp4(\?|$)/.test(u));
    if (early.length) fails.push(`first screen requested ${early.length} video(s): ${early.join(', ')}`);
    // Nothing of Section 04 (screenshots, posters, clips) is fetched while the page sits on its first screen.
    const showcaseFiles = new Set(await pg.evaluate(`[...document.querySelectorAll('#sw-track img, #sw-track video')].flatMap((e) => [e.getAttribute('src'), e.dataset.poster, e.dataset.videoSrc]).filter(Boolean).map((u) => new URL(u, location.href).pathname)`));
    const earlyShowcase = firstScreen.filter((u) => showcaseFiles.has(new URL(u).pathname));
    if (earlyShowcase.length) fails.push(`first screen fetched Section 04 files: ${earlyShowcase.join(', ')}`);
    const staticSrc = await pg.evaluate(`[...document.querySelectorAll('#sw-track video')].filter((v) => v.getAttribute('src') || v.getAttribute('poster')).length`);
    if (staticSrc) fails.push(`${staticSrc} Section 04 video(s) mounted src or poster before scrolling to #software`);
    const clip = await pg.evaluate(`(async () => {
      const out = { fails: [] };
      const vids = [...document.querySelectorAll('#sw-track .sw-video')];
      if (vids.length !== 3) out.fails.push('expected 3 Section 04 clips, got ' + vids.length);
      const posters = new Set();
      for (const v of vids) {
        for (const a of ['data-poster', 'data-poster-en', 'data-poster-zh']) if (v.getAttribute(a)) posters.add(v.getAttribute(a));
      }
      const loads = await Promise.all([...posters].map((u) => new Promise((ok) => {
        const im = new Image();
        im.onload = () => ok(im.naturalWidth > 0 ? '' : u);
        im.onerror = () => ok(u);
        im.src = u;
        setTimeout(() => ok(u + ' (timeout)'), 5000);
      })));
      for (const u of loads) if (u) out.fails.push('video poster failed to load: ' + u);
      const track = document.getElementById('sw-track');
      document.getElementById('software').scrollIntoView({ behavior: 'instant', block: 'start' });
      window.dispatchEvent(new Event('scroll'));
      // Bring every clip into view in turn: each must mount its file and decode real frames.
      for (const v of vids) {
        const item = v.closest('.sw-item');
        track.scrollLeft = item.offsetLeft - track.firstElementChild.offsetLeft;
        const deadline = performance.now() + 6000;
        while (!(v.getAttribute('src') && v.readyState >= 2 && v.videoWidth > 0) && performance.now() < deadline) {
          await new Promise((ok) => setTimeout(ok, 50));
        }
        if (!v.getAttribute('src')) out.fails.push('clip ' + v.dataset.videoSrc + ' was not mounted once in view');
        else if (!(v.videoWidth > 0 && v.videoHeight > 0)) out.fails.push('clip ' + v.dataset.videoSrc + ' did not decode (videoWidth=' + v.videoWidth + ', readyState=' + v.readyState + ', error=' + (v.error && v.error.code) + ')');
        else if (v.videoWidth * 10 !== v.videoHeight * 16) out.fails.push('clip ' + v.dataset.videoSrc + ' is not 16:10: ' + v.videoWidth + 'x' + v.videoHeight);
        else {
          const t0 = v.currentTime;
          const playDeadline = performance.now() + 3000;
          while (v.currentTime === t0 && performance.now() < playDeadline) await new Promise((ok) => setTimeout(ok, 50));
          if (v.paused || v.currentTime === t0) out.fails.push('clip ' + v.dataset.videoSrc + ' is in view but not playing');
        }
      }
      // A clip scrolled out of view pauses.
      track.scrollLeft = track.scrollWidth;
      const first = vids[0];
      const pauseDeadline = performance.now() + 2000;
      while (first && !first.paused && performance.now() < pauseDeadline) await new Promise((ok) => setTimeout(ok, 50));
      if (first && !first.paused) out.fails.push('clip ' + first.dataset.videoSrc + ' kept playing after leaving the view');
      track.scrollLeft = 0;
      window.scrollTo({ top: 0, behavior: 'instant' });
      window.dispatchEvent(new Event('scroll'));
      return out;
    })()`);
    for (const f of clip.fails) fails.push(`Section 04 clips: ${f}`);
  }

  for (const [w, h] of SIZES) {
    await pg.viewport(w, h, w < 900);
    for (const lang of ['en', 'zh']) {
      await pg.evaluate(`document.querySelector('[data-lang-btn="${lang}"]').click(), true`);
      for (const f of await pg.evaluate(MEASURE_VIEWPORT)) fails.push(`${w}px ${lang}: ${f}`);
      // The longest states too: every language's final run window and every worktree tab.
      for (const [moment, step] of [['1.0', 'wt10'], ['end', 'lock']]) {
        const f2 = await pg.evaluate(`(async () => {
          const api = window.__pionSite;
          if ('${moment}' === 'end') api.setAgentProgress(1); else api.setAgentTime(${moment === 'end' ? 0 : 1});
          api.selectWorkflow('${step}');
          await new Promise((ok) => requestAnimationFrame(() => requestAnimationFrame(ok)));
          return ${CONTAIN};
        })()`);
        for (const f of f2) fails.push(`${w}px ${lang} ${moment}/${step}: ${f}`);
      }
      await pg.evaluate(`(() => { const api = window.__pionSite; api.resumeAgents(); api.selectWorkflow('wt5'); return true; })()`);
    }
  }

  // 2. WCAG 2.1 contrast gate at 1440x900 EN.
  await pg.viewport(1440, 900, false);
  await pg.evaluate(`document.querySelector('[data-lang-btn="en"]').click(), true`);
  await pg.evaluate(`new Promise((ok) => setTimeout(() => ok(true), 400))`);
  for (const f of await pg.evaluate(CHECK_CONTRAST)) fails.push(`contrast: ${f}`);

  // 3. Full interactive checks at 1440x900 (EN & ZH).
  const interFails = await pg.evaluate(`(async () => {
    const out = [];
    const api = window.__pionSite;
    if (!api) return ['window.__pionSite API missing'];

    // Hero void transition + confirm 3D view & sound controls are removed
    if (document.getElementById('btn-sound') || document.getElementById('btn-3d-view') || document.getElementById('view3d-hud')) {
      out.push('removed hero controls (#btn-sound / #btn-3d-view / #view3d-hud) still exist');
    }
    api.setVoid(1);
    await new Promise((ok) => requestAnimationFrame(() => requestAnimationFrame(ok)));
    if (document.getElementById('site-nav').dataset.theme !== 'dark') out.push('hero void=1 did not switch nav to dark');
    api.setVoid(0);
    await new Promise((ok) => requestAnimationFrame(() => requestAnimationFrame(ok)));
    if (document.getElementById('site-nav').dataset.theme !== 'light') out.push('hero void=0 did not switch nav back to light');

    // Section 04 horizontal carousel next/prev scrolling
    const swTrack = document.getElementById('sw-track');
    const swNext = document.getElementById('btn-sw-next');
    if (!swTrack || !swNext) {
      out.push('missing #sw-track or #btn-sw-next');
    } else {
      swTrack.scrollIntoView({ behavior: 'instant', block: 'center' });
      window.dispatchEvent(new Event('scroll'));
      await new Promise((ok) => requestAnimationFrame(() => requestAnimationFrame(ok)));
      swNext.click();
      const deadline = performance.now() + 2500;
      while (swTrack.scrollLeft <= 0 && performance.now() < deadline) {
        await new Promise((ok) => setTimeout(ok, 50));
      }
      if (!(swTrack.scrollLeft > 0)) out.push('clicking #btn-sw-next did not scroll #sw-track (scrollLeft=' + swTrack.scrollLeft + ')');
      if (document.documentElement.scrollWidth > window.innerWidth + 1) out.push('carousel scroll caused horizontal page overflow');
      swTrack.scrollLeft = 0;
      window.scrollTo(0, 0);
      window.dispatchEvent(new Event('scroll'));
    }

    // Section 01: the three worktree tabs redraw the window from #wt-data (EN & ZH), and wt5 redraws exactly the static HTML
    const staticBars = document.getElementById('wt-bars').textContent.replace(/\s+/g, ' ').trim();
    const staticPill = document.getElementById('wf-win-time').textContent;
    const tab = (k) => document.querySelector('[data-wf-step="' + k + '"]').click();
    tab('wt10');
    if (document.querySelectorAll('#wt-lanes .wt-lane').length !== 10) out.push('wt10 tab did not draw 10 lanes');
    if (!document.getElementById('wf-win-time').textContent.startsWith(document.getElementById('wt-metric').textContent)) out.push('wt10 pill and metric disagree');
    if (document.querySelector('[data-wf-step="wt10"]').getAttribute('aria-selected') !== 'true') out.push('wt10 tab not selected');
    tab('lock');
    if (document.querySelectorAll('#wt-lanes .lk-cells i').length !== 20) out.push('lock tab did not draw 10 + 10 cells');
    if (document.querySelectorAll('#wt-lanes .lk-cells i.is-wait').length !== 9) out.push('lock tab must show 9 worktrees waiting for the lock');
    if (!document.getElementById('wt-lanes').textContent.includes('waiting for lock')) out.push('lock tab does not say waiting for lock');
    if (!/faster than one shared TARGET_DIR$/.test(document.getElementById('wt-sub').textContent)) out.push('lock tab sub line: ' + document.getElementById('wt-sub').textContent);
    document.querySelector('[data-lang-btn="zh"]').click();
    if (!document.getElementById('wt-lanes').textContent.includes('路等锁')) out.push('ZH lock tab not localized');
    tab('wt10');
    if (!document.getElementById('wf-win-title').textContent.includes('× 10 工作区')) out.push('ZH wt10 title not localized: ' + document.getElementById('wf-win-title').textContent);
    document.querySelector('[data-lang-btn="en"]').click();
    tab('wt5');
    if (document.getElementById('wt-bars').textContent.replace(/\s+/g, ' ').trim() !== staticBars) out.push('wt5 tab redraws bars differently from the static HTML');
    if (document.getElementById('wf-win-time').textContent !== staticPill) out.push('wt5 pill differs from static: ' + document.getElementById('wf-win-time').textContent + ' vs ' + staticPill);

    // Section 03: three static rows, Pion / Go / Rust each
    if (document.querySelectorAll('#ci-rows .metric-row').length !== 3 || document.querySelectorAll('#ci-rows .scale-line').length !== 9) out.push('Section 03 must show 3 rows of Pion / Go / Rust bars');
    if (document.querySelector('[data-speed-ref]')) out.push('the vs Rust / vs Go switch must be gone');

    // Section 02 run window 60fps Live Agent Runtime (auto-play on scroll-in + Pion / Rust / Go in EN & ZH)
    const runWindow = document.getElementById('ar-app');
    if (runWindow) {
      runWindow.scrollIntoView({ behavior: 'instant', block: 'center' });
      window.dispatchEvent(new Event('scroll'));
      await new Promise((ok) => setTimeout(ok, 380));
      const liveSt = api.getStats();
      if (!(liveSt.arTime > liveSt.arStart && liveSt.arTime < liveSt.arEnd)) {
        out.push('Section 02 live runtime did not advance automatically on scroll-in (arTime=' + liveSt.arTime + ')');
      }
    }
    // No language switch: Pion, Go and Rust play side by side, every number visible without a click.
    if (document.querySelector('#tooling [data-ar-mode], #tooling [role="tablist"]')) out.push('Section 02 must not have a language switch');
    api.setAgentProgress(1);
    const stat = (k) => (document.querySelector('#ar-tl [data-stat="' + k + '"]') || {}).textContent;
    const tlText = document.getElementById('ar-tl').textContent;
    if (stat('pion-ms') !== '827 ms' || stat('pion-mb') !== '0.00 MB in-tree' || stat('pion-hits') !== '8 CAS hits') out.push('Pion band: ' + stat('pion-ms') + ' / ' + stat('pion-mb') + ' / ' + stat('pion-hits'));
    if (stat('go-ms') !== '1.54 s') out.push('Go row: ' + stat('go-ms'));
    if (stat('rust-ms') !== '4.73 s' || stat('rust-mb') !== '18.34 MB in target/') out.push('Rust band: ' + stat('rust-ms') + ' / ' + stat('rust-mb'));
    if (!tlText.includes('Pion 74.6 ms') || !tlText.includes('Go 169.3 ms') || !tlText.includes('Rust 556.9 ms')) out.push('50k one-line edit line: ' + tlText);
    const lanes = (mode) => [...document.querySelectorAll('#ar-tl .ar-tl-track[data-mode="' + mode + '"][data-wt]')];
    const bandEnd = (mode) => Math.max(...lanes(mode).flatMap((l) => [...l.querySelectorAll('.ar-tl-seg')].map((x) => x.getBoundingClientRect().right)));
    if (lanes('pion').length !== 5 || lanes('rust').length !== 5 || document.querySelectorAll('#ar-tl .ar-go-line').length !== 5) out.push('Section 02 must show 5 Pion lanes, 5 Go lines and 5 Rust lanes');
    if (document.querySelectorAll('#ar-tl .ar-tl-hit.is-on').length !== 8 || document.querySelectorAll('#ar-tl .ar-tl-seg.is-once[class*="is-rt"], #ar-tl .ar-tl-seg.is-once[class*="is-pk"]').length !== 2) out.push('Pion must build runtime and packages once and show 8 CAS hits');
    if (lanes('rust').some((l) => l.querySelector('.ar-tl-hit')) || document.querySelectorAll('#ar-tl .ar-tl-seg.is-dup').length !== 10) out.push('Rust must rebuild runtime and packages in all 5 lanes');
    if (!(bandEnd('pion') < bandEnd('rust') - 100)) out.push('Pion does not end visibly before Rust on the shared axis');
    // Mid-run at 1.0 s: Pion done, Go still building, Rust in its first quarter.
    api.setAgentTime(1.0);
    if (stat('pion-ms') !== '827 ms' || stat('go-ms') !== '1.00 s' || stat('rust-ms') !== '1.00 s') out.push('mid-run clocks: ' + stat('pion-ms') + ' / ' + stat('go-ms') + ' / ' + stat('rust-ms'));
    if (!document.querySelector('#ar-tl .ar-tl-head-line.is-on')) out.push('mid-run shows no playhead');
    api.setAgentTime(0.2);
    if (document.querySelector('#ar-tl .ar-tl-note.is-on') || document.querySelectorAll('#ar-tl .ar-tl-hit.is-on').length !== 0) out.push('at 0.2 s Pion must not be done nor have taken any CAS hit');
    document.getElementById('btn-ar-replay').click();
    api.setAgentProgress(1);

    // ZH localization + dynamic run window strings + localized screenshot
    document.querySelector('[data-lang-btn="zh"]').click();
    if (stat('pion-mb') !== '源码树 0.00 MB' || stat('pion-hits') !== '8 次复用' || stat('rust-mb') !== '残留 18.34 MB') out.push('ZH band stats not localized: ' + stat('pion-mb') + ' / ' + stat('pion-hits') + ' / ' + stat('rust-mb'));
    const pinImg = document.querySelector('img[data-src-zh*="pinshot"]');
    if (!pinImg || !pinImg.getAttribute('src').includes('zh')) out.push('ZH toggle did not swap PinShot image');
    const prismImg = document.querySelector('img[data-src-zh*="prismvr"]');
    if (!prismImg || !prismImg.getAttribute('src').includes('prismvr-zh')) out.push('ZH toggle did not swap PrismVR image');
    const srVid = document.querySelector('video[data-poster-zh*="screenreplay"]');
    const srPoster = srVid && srVid.parentElement.querySelector('img.sw-poster');
    const srZh = './assets/screenreplay-clips-zh.webp', srEn = './assets/screenreplay-clips-en.webp';
    if (!srVid || !srVid.getAttribute('src')) out.push('ScreenReplay clip is not mounted for the language check');
    if (!srVid || srVid.getAttribute('poster') !== srZh || srVid.dataset.poster !== srZh) out.push('ZH toggle did not swap the ScreenReplay video poster: ' + (srVid && srVid.getAttribute('poster')) + ' / ' + (srVid && srVid.dataset.poster));
    if (!srPoster || srPoster.getAttribute('src') !== srZh) out.push('ZH toggle did not swap the ScreenReplay poster image: ' + (srPoster && srPoster.getAttribute('src')));
    document.querySelector('[data-lang-btn="en"]').click();
    if (!pinImg || !pinImg.getAttribute('src').includes('-en')) out.push('EN toggle did not swap PinShot image back');
    if (!prismImg || !prismImg.getAttribute('src').includes('prismvr-en')) out.push('EN toggle did not swap PrismVR image back');
    if (!srVid || srVid.getAttribute('poster') !== srEn || srVid.dataset.poster !== srEn) out.push('EN toggle did not swap the ScreenReplay video poster back: ' + (srVid && srVid.getAttribute('poster')));
    if (!srPoster || srPoster.getAttribute('src') !== srEn) out.push('EN toggle did not swap the ScreenReplay poster image back: ' + (srPoster && srPoster.getAttribute('src')));
    window.scrollTo({ top: 0, behavior: 'instant' });
    window.dispatchEvent(new Event('scroll'));

    return out;
  })()`);
  for (const f of interFails) fails.push(`interactive: ${f}`);

  // 3a. Section 02 runs on the real clock (no slow motion at a low frame rate), plays once and stops
  // its rAF on the final state, and Replay works from the keyboard.
  {
    const clock = await pg.evaluate(`(() => { const api = window.__pionSite; return [api.stepAgentFrames(10, 100), api.stepAgentFrames(30, 33.3)]; })()`);
    if (Math.abs(clock[0] - 1.0) > 1e-6) fails.push(`Section 02: 10 frames 100 ms apart advanced the clock ${clock[0]} s, want 1.000 s`);
    if (Math.abs(clock[1] - 0.999) > 1e-6) fails.push(`Section 02: 30 frames 33.3 ms apart advanced the clock ${clock[1]} s, want 0.999 s`);
    const focused = await pg.evaluate(`(() => {
      window.__pionSite.resumeAgents();
      const b = document.getElementById('btn-ar-replay');
      b.scrollIntoView({ block: 'center', behavior: 'instant' });
      window.dispatchEvent(new Event('scroll'));
      b.focus();
      return document.activeElement === b && b.tagName === 'BUTTON';
    })()`);
    if (!focused) fails.push('Section 02: Replay is not a focusable button');
    await pg.evaluate(`new Promise((ok) => setTimeout(() => ok(true), 300))`);
    await pg.call('Input.dispatchKeyEvent', { type: 'keyDown', key: 'Enter', code: 'Enter', windowsVirtualKeyCode: 13, text: '\r' });
    await pg.call('Input.dispatchKeyEvent', { type: 'keyUp', key: 'Enter', code: 'Enter', windowsVirtualKeyCode: 13 });
    const run = await pg.evaluate(`(async () => {
      const api = window.__pionSite;
      const st0 = api.getStats();
      const t0 = performance.now();
      while (api.getStats().arRafActive && performance.now() - t0 < 9000) await new Promise((ok) => setTimeout(ok, 100));
      const ms = Math.round(performance.now() - t0);
      const done = api.getStats();
      await new Promise((ok) => setTimeout(ok, 400));
      const later = api.getStats();
      return { started: st0.arRafActive && st0.arTime < 1, ms, done, later };
    })()`);
    if (!run.started) fails.push('Section 02: Enter on Replay did not start the run');
    if (run.done.arRafActive || run.done.arTime !== run.done.arEnd) fails.push(`Section 02: the run did not settle on its final state with rAF stopped (arTime=${run.done.arTime}, rAF ${run.done.arRafActive})`);
    if (run.later.arRafActive || run.later.arTime !== run.done.arTime) fails.push('Section 02: the run started again by itself after it ended');
    if (run.ms < 4000 || run.ms > 8000) fails.push(`Section 02: the run took ${run.ms} ms of real time, want the measured 4.73 s plus the lead-in`);
    await pg.evaluate(`(window.scrollTo({ top: 0, behavior: 'instant' }), true)`);
  }

  // 3b. Real desktop mouse drag on Section 04 #sw-track (CDP Input.dispatchMouseEvent), from an image card and from a clip card
  for (const [kind, sel] of [['image', '.sw-item img'], ['video', '.sw-item video']]) {
    const dragInfo = await pg.evaluate(`(async () => {
      const swTrack = document.getElementById('sw-track');
      const img = swTrack && swTrack.querySelector('${sel}');
      if (!swTrack || !img) return { err: 'missing #sw-track or ${sel}' };
      swTrack.scrollIntoView({ behavior: 'instant', block: 'center' });
      const card = img.closest('.sw-item');
      window.__swBase = Math.max(0, card.offsetLeft - swTrack.firstElementChild.offsetLeft);
      swTrack.scrollLeft = window.__swBase;
      await new Promise((ok) => requestAnimationFrame(() => requestAnimationFrame(ok)));
      window.__swDragStartFired = false;
      const onDragStart = () => { window.__swDragStartFired = true; };
      document.addEventListener('dragstart', onDragStart, true);
      const r = img.getBoundingClientRect();
      const x = Math.round(r.left + r.width * 0.55), y = Math.round(r.top + r.height * 0.5);
      // Nothing inside the figure may catch the pointer: the hit lands on the card link itself.
      const hit = document.elementFromPoint(x, y);
      if (!hit || hit.tagName === 'VIDEO' || hit.tagName === 'IMG' && '${kind}' === 'video') return { err: 'pointer hit ' + (hit ? hit.tagName : 'nothing') + ' over the ${kind} card' };
      return { x, y, base: swTrack.scrollLeft };
    })()`);
    if (dragInfo.err) {
      fails.push(`sw-track ${kind} drag: ${dragInfo.err}`);
    } else {
      const { x, y, base: dragBase } = dragInfo;
      // 3b-1: Plain hover move (buttons: 0) must not scroll #sw-track
      await pg.call('Input.dispatchMouseEvent', { type: 'mouseMoved', x, y, button: 'none', buttons: 0 });
      await pg.call('Input.dispatchMouseEvent', { type: 'mouseMoved', x: x - 140, y, button: 'none', buttons: 0 });
      const hoverLeft = await pg.evaluate(`document.getElementById('sw-track').scrollLeft`);
      if (hoverLeft !== dragBase) fails.push(`sw-track ${kind} hover move (buttons: 0) unexpectedly scrolled to ${hoverLeft}`);

      // 3b-2: Plain click (no drag) must NOT be defaultPrevented so card links still open
      await pg.evaluate(`(() => {
        window.__swPlainClickPrevented = null;
        const item = document.querySelector('#sw-track ${sel}').closest('.sw-item');
        item.addEventListener('click', (e) => { window.__swPlainClickPrevented = e.defaultPrevented; e.preventDefault(); }, { once: true });
      })()`);
      await pg.call('Input.dispatchMouseEvent', { type: 'mouseMoved', x, y, button: 'none', buttons: 0 });
      await pg.call('Input.dispatchMouseEvent', { type: 'mousePressed', x, y, button: 'left', buttons: 1, clickCount: 1 });
      await pg.call('Input.dispatchMouseEvent', { type: 'mouseReleased', x, y, button: 'left', buttons: 0, clickCount: 1 });
      const plainClickPrevented = await pg.evaluate(`window.__swPlainClickPrevented`);
      if (plainClickPrevented !== false) fails.push(`sw-track ${kind} plain click was unexpectedly prevented (got ${plainClickPrevented})`);

      // 3b-3: Dragging left 240px scrolls > 80px, fires zero native dragstart, and suppresses the post-drag click
      await pg.evaluate(`(() => {
        window.__swPostDragClickReachedItem = false;
        const item = document.querySelector('#sw-track ${sel}').closest('.sw-item');
        if (item) item.addEventListener('click', (e) => { window.__swPostDragClickReachedItem = true; e.preventDefault(); }, { once: true });
      })()`);
      await pg.call('Input.dispatchMouseEvent', { type: 'mouseMoved', x, y, button: 'none', buttons: 0 });
      await pg.call('Input.dispatchMouseEvent', { type: 'mousePressed', x, y, button: 'left', buttons: 1, clickCount: 1 });
      for (let step = 1; step <= 8; step++) {
        await pg.call('Input.dispatchMouseEvent', { type: 'mouseMoved', x: x - Math.round((240 * step) / 8), y, button: 'left', buttons: 1 });
      }
      await pg.call('Input.dispatchMouseEvent', { type: 'mouseReleased', x: x - 240, y, button: 'left', buttons: 0, clickCount: 1 });
      const dragRes = await pg.evaluate(`(() => {
        const swTrack = document.getElementById('sw-track');
        const left = swTrack ? swTrack.scrollLeft - window.__swBase : 0;
        if (swTrack) swTrack.scrollLeft = 0;
        window.scrollTo({ top: 0, behavior: 'instant' });
        return { left, nativeDrag: !!window.__swDragStartFired, postDragClickReachedItem: !!window.__swPostDragClickReachedItem };
      })()`);
      if (!(dragRes.left > 80)) fails.push(`sw-track ${kind} mouse drag did not scroll > 80px (got ${dragRes.left})`);
      if (dragRes.nativeDrag) fails.push(`sw-track ${kind} mouse drag triggered native HTML5 dragstart`);
      if (dragRes.postDragClickReachedItem) fails.push(`sw-track ${kind} post-drag click was not suppressed`);
    }
  }

  // 3c. Hero CTAs take real pointer hits and clicks once landed (desktop + phone, EN + ZH): no invisible layer
  // (the hidden State B column above all) may sit on top of "Get started", "GitHub" or "Explore".
  const landHero = async (pg) => {
    await pg.navigate(base);
    await pg.evaluate(`(async () => {
      await document.fonts.ready;
      if (window.__pionSite) await window.__pionSite.ready();
      window.__pionSite.settleWarp();
      window.scrollTo({ top: 0, behavior: 'instant' });
      // The landing drop-in of the hero copy, buttons and nav (finite animations only; the scene loops forever).
      const landing = document.getAnimations().filter((a) => {
        const t = a.effect && a.effect.getComputedTiming();
        return t && Number.isFinite(t.endTime);
      });
      await Promise.race([Promise.all(landing.map((a) => a.finished.catch(() => {}))), new Promise((ok) => setTimeout(ok, 3000))]);
      await new Promise((ok) => requestAnimationFrame(() => requestAnimationFrame(ok)));
      return true;
    })()`);
  };
  for (const [w, h] of [[1440, 900], [390, 844]]) {
    await pg.viewport(w, h, w < 900);
    await landHero(pg);
    for (const lang of ['en', 'zh']) {
      const hit = await pg.evaluate(`(() => {
        document.querySelector('[data-lang-btn="${lang}"]').click();
        const out = [];
        for (const sel of ['#hero-light-layer .btn-primary', '#hero-light-layer .btn-ghost', '#btn-explore']) {
          const el = document.querySelector(sel);
          if (!el) { out.push('missing ' + sel); continue; }
          const r = el.getBoundingClientRect();
          const x = r.left + r.width / 2, y = r.top + r.height / 2;
          const top = document.elementFromPoint(x, y);
          if (!top || !(top === el || el.contains(top))) {
            out.push(sel + ' is covered by ' + (top ? top.tagName.toLowerCase() + (top.id ? '#' + top.id : '') + (top.className && typeof top.className === 'string' ? '.' + top.className.trim().split(/\s+/).join('.') : '') : 'nothing'));
          }
        }
        return out;
      })()`);
      for (const f of hit) fails.push(`${w}px ${lang} hero hit-test: ${f}`);
    }
    const btn = await pg.evaluate(`(() => {
      const r = document.querySelector('#hero-light-layer .btn-primary').getBoundingClientRect();
      return { x: Math.round(r.left + r.width / 2), y: Math.round(r.top + r.height / 2) };
    })()`);
    await pg.call('Input.dispatchMouseEvent', { type: 'mouseMoved', x: btn.x, y: btn.y, button: 'none', buttons: 0 });
    await pg.call('Input.dispatchMouseEvent', { type: 'mousePressed', x: btn.x, y: btn.y, button: 'left', buttons: 1, clickCount: 1 });
    await pg.call('Input.dispatchMouseEvent', { type: 'mouseReleased', x: btn.x, y: btn.y, button: 'left', buttons: 0, clickCount: 1 });
    const scrolled = await pg.evaluate(`(async () => {
      const target = document.getElementById('handoff');
      const deadline = performance.now() + 6000;
      const inView = () => { const r = target.getBoundingClientRect(); return r.top < window.innerHeight * 0.5 && r.bottom > 0; };
      while (!(window.scrollY > window.innerHeight && inView()) && performance.now() < deadline) {
        await new Promise((ok) => setTimeout(ok, 50));
      }
      const res = { y: Math.round(window.scrollY), top: Math.round(target.getBoundingClientRect().top), ok: window.scrollY > window.innerHeight && inView() };
      window.scrollTo({ top: 0, behavior: 'instant' });
      return res;
    })()`);
    if (!scrolled.ok) fails.push(`${w}px hero "Get started" real click did not scroll to #handoff (scrollY=${scrolled.y}, #handoff top=${scrolled.top})`);
  }

  // 4. URL ?lang=zh direct load opens in Chinese.
  await pg.navigate(`${base}?lang=zh`);
  const zhUrlOk = await pg.evaluate(`document.documentElement.dataset.lang === 'zh' && document.querySelector('#ar-tl [data-stat="pion-mb"]').textContent === '源码树 0.00 MB' && document.getElementById('wt-sub').textContent.startsWith('比 Cargo 快')`);
  if (!zhUrlOk) fails.push('?lang=zh did not initialize page and run window runtime in Chinese');

  // 5. prefers-reduced-motion: reduce stops continuous rAF after initial settle.
  await pg.motion('reduce');
  await pg.navigate(base);
  const rmCheck = await pg.evaluate(`(async () => {
    if (window.__pionSite) await window.__pionSite.ready();
    await new Promise((ok) => setTimeout(ok, 250));
    const st = window.__pionSite ? window.__pionSite.getStats() : null;
    const noTransit = !document.documentElement.classList.contains('is-warp-transit');
    window.__pionSite.selectWorkflow('lock');
    const run = document.querySelector('#wt-lanes .lk-cells i.is-run');
    const cssStill = !!run && getComputedStyle(run, '::after').animationName === 'none'
      && [...document.querySelectorAll('#wt-lanes .lk-cells i')].every((i) => getComputedStyle(i, '::after').transitionDuration === '0s');
    window.__pionSite.selectWorkflow('wt5');
    const lanesStill = [...document.querySelectorAll('#wt-lanes .wt-track i, #wt-bars .wt-bar-track i')].every((i) => getComputedStyle(i).transitionDuration === '0s');
    return !!(cssStill && lanesStill && noTransit && st && st.hero && st.hero.reducedMotion === true && st.hero.rafActive === false && st.arRafActive === false);
  })()`);
  if (!rmCheck) fails.push('prefers-reduced-motion: reduce left a rAF loop or a Section 01 CSS animation/transition running');

  // 5b. Under reduced motion each clip card, scrolled into the middle of the track, keeps its poster: no clip is
  // mounted or fetched. Turning reduced motion on while clips play unmounts them (the localized poster <img>
  // shows again); turning it off resumes only the clips in view.
  {
    const SW = `(async (idx) => {
      const track = document.getElementById('sw-track');
      track.scrollIntoView({ behavior: 'instant', block: 'center' });
      const v = track.querySelectorAll('.sw-video')[idx];
      const item = v.closest('.sw-item');
      track.scrollLeft = item.offsetLeft - track.firstElementChild.offsetLeft - (track.clientWidth - item.offsetWidth) / 2;
      window.dispatchEvent(new Event('scroll'));
      await new Promise((ok) => setTimeout(ok, 350));
      const r = v.getBoundingClientRect(), t = track.getBoundingClientRect();
      const inView = r.right > t.left && r.left < t.right && r.bottom > 0 && r.top < window.innerHeight;
      return { inView, paused: v.paused, src: v.getAttribute('src'), poster: v.getAttribute('poster'), t: v.currentTime };
    })`;
    const at = async (idx) => pg.evaluate(`${SW}(${idx})`);
    const mp4s = () => pg.requests.filter((u) => /\.mp4(\?|$)/.test(u)).length;
    const before = mp4s();
    for (let i = 0; i < 3; i++) {
      const s = await at(i);
      if (!s.inView) fails.push(`reduced motion: clip #${i} did not scroll into view`);
      if (!s.paused || s.src || s.poster) fails.push(`reduced motion: clip #${i} is mounted or playing (src=${s.src}, poster=${s.poster})`);
    }
    if (mp4s() !== before) fails.push(`reduced motion: ${mp4s() - before} clip request(s) while scrolling through the clips`);

    await pg.motion('no-preference');
    await pg.navigate(base);
    await pg.evaluate(`(async () => { if (window.__pionSite) await window.__pionSite.ready(); return true; })()`);
    const playing = await pg.evaluate(`(async () => {
      const s = await ${SW}(0);
      const v = document.querySelectorAll('#sw-track .sw-video')[0];
      const deadline = performance.now() + 5000;
      while ((v.paused || v.currentTime === 0) && performance.now() < deadline) await new Promise((ok) => setTimeout(ok, 50));
      return !v.paused && v.currentTime > 0 && !!v.getAttribute('src');
    })()`);
    if (!playing) fails.push('reduced motion toggle: clip #0 did not play before the toggle');
    await pg.motion('reduce');
    const off = await pg.evaluate(`(async () => {
      const vids = [...document.querySelectorAll('#sw-track .sw-video')];
      const isOff = () => vids.every((v) => v.paused && !v.getAttribute('src') && !v.getAttribute('poster'));
      // The media-query change event arrives asynchronously after the emulation switch.
      const deadline = performance.now() + 3000;
      while (!isOff() && performance.now() < deadline) await new Promise((ok) => setTimeout(ok, 50));
      const unmounted = isOff();
      document.querySelector('[data-lang-btn="zh"]').click();
      const img = vids[0].parentElement.querySelector('img.sw-poster');
      const zh = img.getAttribute('src');
      await (img.complete ? Promise.resolve() : new Promise((ok) => { img.onload = img.onerror = ok; }));
      const shown = img.naturalWidth > 0 && !vids[0].getAttribute('src');
      document.querySelector('[data-lang-btn="en"]').click();
      return { unmounted, zh, shown };
    })()`);
    if (!off.unmounted) fails.push('reduced motion toggle: playing clips were not paused and unmounted');
    if (off.zh !== './assets/screenreplay-clips-zh.webp' || !off.shown) fails.push(`reduced motion toggle: the ZH poster did not show (${off.zh})`);
    await pg.motion('no-preference');
    const back = await pg.evaluate(`(async () => {
      const vids = [...document.querySelectorAll('#sw-track .sw-video')];
      const track = document.getElementById('sw-track');
      const t = track.getBoundingClientRect();
      const inView = (v) => { const r = v.getBoundingClientRect(); return r.right > t.left - 220 && r.left < t.right + 220; };
      const deadline = performance.now() + 5000;
      while ((vids[0].paused || !vids[0].getAttribute('src')) && performance.now() < deadline) await new Promise((ok) => setTimeout(ok, 50));
      return { first: !vids[0].paused && !!vids[0].getAttribute('src'), strays: vids.filter((v) => !inView(v) && (v.getAttribute('src') || !v.paused)).length };
    })()`);
    if (!back.first) fails.push('reduced motion off: the clip in view did not resume');
    if (back.strays) fails.push(`reduced motion off: ${back.strays} clip(s) out of view were mounted or played`);
    await pg.evaluate(`(window.scrollTo({ top: 0, behavior: 'instant' }), true)`);
  }

  // 6. Static no-JS check: page renders complete real numbers and all 6 static cache and speed rows without JS.
  await pg.scripts(false);
  await pg.viewport(1440, 900, false);
  await pg.navigate(base);
  const noJsFails = await pg.evaluate(`(() => {
    const out = [];
    const body = document.body.textContent;
    for (const token of ['Pion', '2.93 s', '69.6×', '10.3 MB', '13.84 GB', '204.1 s', '27.67 GB', '5.2×', '72.9 KB', '50.1 KB', '28.4×', '58.4×', '568×', '7.5×', '74.6 ms', '827 ms', '9,275', '21.8 s', '0.75 ms', '147 pure-Pion packages', 'Hand it', '8 CAS hits', '18.34 MB in target/', '1.54 s', '4.73 s', 'Go 169.3 ms (2.3×)', '32× Go', 'Go 8.09 s (30.0×)', 'Rust 802.7 MB', '1.9× faster than Go']) {
      if (!body.includes(token)) out.push('no-JS static HTML missing ' + JSON.stringify(token));
    }
    if (document.querySelectorAll('#ar-tl .ar-tl-track[data-wt]').length !== 10 || document.querySelectorAll('#ar-tl .ar-go-line').length !== 5) out.push('no-JS Section 02 must show 5 Pion lanes, 5 Go lines and 5 Rust lanes');
    if (document.querySelectorAll('#ar-tl .ar-tl-hit.is-on').length !== 8) out.push('no-JS Section 02 must show the 8 Pion CAS hits');
    if (document.querySelectorAll('#wt-lanes .wt-lane').length !== 5) out.push('no-JS Section 01 must show 5 worktree lanes');
    const t0 = document.querySelector('#wt-lanes .wt-track i');
    if (!t0 || getComputedStyle(t0).transform === 'matrix(0, 0, 0, 1, 0, 0)') out.push('no-JS worktree lanes are empty (panel not in its final state)');
    if (document.documentElement.classList.contains('is-warp-transit')) out.push('no-JS page must not have is-warp-transit');
    if (document.documentElement.scrollWidth > window.innerWidth + 1) {
      out.push('no-JS page overflows horizontally: ' + document.documentElement.scrollWidth + ' > ' + window.innerWidth);
    }
    return out;
  })()`);
  for (const f of noJsFails) fails.push(`no-JS: ${f}`);
  await pg.scripts(true);

  for (const e of pg.pageErrors) fails.push(`console/runtime error: ${e}`);
  for (const r of pg.badResponses) fails.push(`failed request: ${r}`);

  await checkGallery();

  // 7. Grounded in the daylight valley the sculpture is part of the landscape: sweeping the pointer must neither
  // move nor turn it. Frames are stepped deterministically, so the only pixels allowed to change are the valley
  // mist and the singularity ripple. In deep space the same sweep must still turn the ring.
  {
    await closeBrowser();
    await connect({ webgl: true });
    const pg = await openPage('hero');
    // The smallest desktop layout (wider than 820 px) keeps software rendering cheap.
    const [VW, VH] = [960, 600];
    await pg.viewport(VW, VH, false);
    await landHero(pg);
    const stepAndPose = (frames) => pg.evaluate(`(() => {
      const api = window.__pionSite;
      for (let i = 0; i < ${frames}; i++) api.stepHero(0.075);
      const st = api.getStats().hero;
      const c = document.getElementById('hero-canvas');
      const cr = c ? c.getBoundingClientRect() : null;
      return { ring: st && st.ring, canvas: cr && { x: cr.left, y: cr.top, w: cr.width, h: cr.height } };
    })()`);
    const sweep = async () => {
      for (let i = 0; i <= 16; i++) {
        const t = i / 16;
        const x = Math.round(VW * (0.03 + 0.94 * (i % 2 ? 1 - t : t)));
        const y = Math.round(VH * (0.07 + 0.86 * t));
        await pg.call('Input.dispatchMouseEvent', { type: 'mouseMoved', x, y, button: 'none', buttons: 0 });
      }
    };
    const shot = async (clip) => (await pg.call('Page.captureScreenshot', { format: 'png', clip: { ...clip, scale: 1 } })).data;
    await pg.evaluate(`(window.__pionSite.setVoid(0, true), true)`);
    const a = await stepAndPose(6);
    if (!a.ring || !a.canvas) {
      fails.push('hero ground lock: no hero canvas or ring pose in __pionSite.getStats().hero: ' + JSON.stringify(await pg.evaluate(`JSON.stringify(window.__pionSite.getStats().hero)`)));
    } else {
      const { canvas: cv, ring } = a;
      const minDim = Math.min(cv.w, cv.h);
      const cx = cv.x + (ring.anchorX + 1) * 0.5 * cv.w;
      const cy = cv.y + cv.h * 0.5 - ring.anchorY * 0.5 * minDim;
      const half = 0.36 * minDim;
      const x0 = Math.max(0, Math.round(cx - half)), y0 = Math.max(0, Math.round(cy - half));
      const clip = { x: x0, y: y0, width: Math.min(VW - x0, Math.round(2 * half)), height: Math.min(VH - y0, Math.round(2 * half)) };
      const imgA = await shot(clip);
      await sweep();
      const b = await stepAndPose(20);
      const imgB = await shot(clip);
      if (process.env.SITE_LAYOUT_SHOTS) {
        fs.writeFileSync(path.join(process.env.SITE_LAYOUT_SHOTS, 'ground-a.png'), Buffer.from(imgA, 'base64'));
        fs.writeFileSync(path.join(process.env.SITE_LAYOUT_SHOTS, 'ground-b.png'), Buffer.from(imgB, 'base64'));
      }
      const keys = ['anchorX', 'anchorY', 'yaw', 'pitch', 'spin'];
      const drift = keys.filter((k) => Math.abs(b.ring[k] - a.ring[k]) > 1e-9);
      if (drift.length) fails.push(`hero ground lock: grounded ring pose changed under the pointer: ${drift.map((k) => `${k} ${a.ring[k].toFixed(5)} -> ${b.ring[k].toFixed(5)}`).join(', ')}`);
      const diff = await pg.evaluate(`(async () => {
        const load = async (b64) => {
          const bmp = await createImageBitmap(await (await fetch('data:image/png;base64,' + b64)).blob());
          const c = new OffscreenCanvas(bmp.width, bmp.height);
          const g = c.getContext('2d');
          g.drawImage(bmp, 0, 0);
          return g.getImageData(0, 0, bmp.width, bmp.height).data;
        };
        const [p, q] = await Promise.all([load(${JSON.stringify(imgA)}), load(${JSON.stringify(imgB)})]);
        let strong = 0, sum = 0;
        const n = p.length / 4;
        for (let i = 0; i < p.length; i += 4) {
          const d = Math.max(Math.abs(p[i] - q[i]), Math.abs(p[i + 1] - q[i + 1]), Math.abs(p[i + 2] - q[i + 2]));
          sum += d;
          if (d > 48) strong++;
        }
        return { strongPct: 100 * strong / n, mean: sum / n };
      })()`);
      // A ring that slides or turns repaints its whole silhouette edge (several % of the box at > 48 levels).
      if (diff.strongPct > 0.4 || diff.mean > 6) fails.push(`hero ground lock: ring area changed under the pointer (${diff.strongPct.toFixed(2)}% of pixels by > 48 levels, mean ${diff.mean.toFixed(2)})`);
      if (TIMES) console.error(`hero ground lock: ${diff.strongPct.toFixed(3)}% strong, mean ${diff.mean.toFixed(2)}`);
    }
    await pg.evaluate(`(window.__pionSite.setVoid(1, true), true)`);
    const v0 = await stepAndPose(4);
    await pg.call('Input.dispatchMouseEvent', { type: 'mouseMoved', x: VW - 40, y: 40, button: 'none', buttons: 0 });
    const v1 = await stepAndPose(12);
    const turned = v0.ring && v1.ring ? Math.abs(v1.ring.pitch - v0.ring.pitch) + Math.abs(v1.ring.yaw - v0.ring.yaw) : 0;
    if (!v1.ring || !(v1.ring.floatSpace > 0.999) || turned < 0.03) {
      fails.push(`hero deep space: the floating ring no longer follows the pointer (yaw + pitch moved ${turned.toFixed(4)} rad)`);
    }
    // Deep-space dots do not change with time: the same lattice after 2 s and after 5 minutes (it used to
    // wind into fine rings within minutes, then blur away). Daylight is untouched by the lattice.
    {
      const probe = await pg.evaluate(`(() => {
        const api = window.__pionSite;
        api.setVoid(1, true);
        const d2 = api.probeHero(2), d300 = api.probeHero(300), d36000 = api.probeHero(36000);
        const dBig = api.probeHero(1048576), dBig2 = api.probeHero(1048576.5);
        api.setVoid(0, true);
        const l2 = api.probeHero(2), l300 = api.probeHero(300);
        api.releaseVoid();
        return { d2, d300, d36000, dBig, dBig2, l2, l300 };
      })()`);
      const { d2, d300, d36000, dBig, dBig2, l2, l300 } = probe;
      if (!d2 || !d300 || !d36000 || !dBig || !dBig2 || !l2 || !l300) fails.push('hero stars: no probe from __pionSite.probeHero');
      else {
        for (const [name, d] of [['5 min', d300], ['10 h', d36000], ['12 days', dBig]]) {
          if (!(d.bright > d2.bright * 0.7 && d.bright < d2.bright * 1.4) || Math.abs(d.std - d2.std) > d2.std * 0.25) {
            fails.push(`hero stars: deep space after ${name} differs from 2 s (bright ${d2.bright} -> ${d.bright}, std ${d2.std} -> ${d.std})`);
          }
        }
        if (!(d2.bright > 0)) fails.push('hero stars: no dots in deep space at 2 s');
        // Half a second later, 12 days in, the drift has still moved by exactly half a second's worth.
        const cell = 0.21, wrap = (x) => ((x % cell) + cell) % cell;
        const dx = wrap(dBig2.drift[0] - dBig.drift[0]), dy = wrap(dBig2.drift[1] - dBig.drift[1]);
        if (Math.abs(dx - 0.044) > 1e-6 || Math.abs(dy - wrap(-0.016)) > 1e-6) fails.push(`hero stars: the drift 12 days in moved (${dx.toFixed(6)}, ${dy.toFixed(6)}) in 0.5 s, want (0.044000, ${wrap(-0.016).toFixed(6)})`);
        if (Math.abs(l300.mean - l2.mean) > 1.5 || Math.abs(l300.std - l2.std) > 1.5) fails.push(`hero daylight changed with time (mean ${l2.mean} -> ${l300.mean}, std ${l2.std} -> ${l300.std})`);
      }
      if (TIMES) console.error('hero stars: ' + JSON.stringify(probe));
    }

    // Opening the page below the hero's top: a reload in deep space and a #section link land there
    // directly, with no daylight wormhole entry over it.
    {
      const reload = async () => {
        let off = null, t = null;
        try {
          await new Promise((ok, fail) => {
            t = setTimeout(() => fail(new Error('hero page: reload did not load in 15 s')), 15000);
            off = pg.onEvent((m) => { if (m.method === 'Page.lifecycleEvent' && m.params.name === 'load') ok(); });
            pg.call('Page.reload', {}).catch(fail);
          });
        } finally { clearTimeout(t); if (off) off(); }
      };
      const openState = `(() => {
        const d = document.documentElement;
        return {
          transit: d.classList.contains('is-warp-transit'), landed: d.classList.contains('is-warp-landed'), settled: d.classList.contains('is-warp-settled'),
          dark: document.getElementById('hero-dark-layer').classList.contains('is-visible'),
          lightHidden: document.getElementById('hero-light-layer').classList.contains('is-hidden'),
          y: Math.round(window.scrollY),
          toolingTop: location.hash === '#tooling' ? Math.round(document.getElementById('tooling').getBoundingClientRect().top) : null,
        };
      })()`;
      const readyState = (waitAnim) => `(async () => {
        await window.__pionSite.ready();
        const deadline = performance.now() + 4000;
        await new Promise((ok) => setTimeout(ok, 400));
        const heroStats = () => window.__pionSite.getStats().hero || {};
        let h = heroStats();
        // Slow software rendering can leave the animation clock short of its threshold at 400 ms.
        if (${waitAnim}) {
          while (h.rafActive === true && !(h.frames > 2 && h.ambientT > 0.05)) {
            const remaining = deadline - performance.now();
            if (remaining <= 0) break;
            await new Promise((ok) => setTimeout(ok, Math.min(50, remaining)));
            h = heroStats();
          }
        }
        const d = document.documentElement;
        return { landed: d.classList.contains('is-warp-landed'), transit: d.classList.contains('is-warp-transit'), voidCur: h.voidCur, worm: h.wormholeActive, skipped: h.skippedWarp, raf: h.rafActive, frames: h.frames, ambientT: h.ambientT };
      })()`;
      const expectDeep = (where, a, b) => {
        if (a.transit || a.landed || !a.settled) fails.push(`hero ${where}: opened with warp classes transit=${a.transit} landed=${a.landed} settled=${a.settled}`);
        if (!a.dark || !a.lightHidden) fails.push(`hero ${where}: daylight layer showing on the first frame (dark ${a.dark}, light hidden ${a.lightHidden}, scrollY ${a.y})`);
        if (b.landed || b.transit || !(b.voidCur >= 0.95) || b.worm !== false || b.skipped !== true) fails.push(`hero ${where}: after ready ${JSON.stringify(b)}`);
        if (where === 'reload in deep space' && (b.raf !== true || !(b.frames > 2) || !(b.ambientT > 0.05))) fails.push(`hero ${where}: deep space is not animating with no input (rAF ${b.raf}, frames ${b.frames}, ambientT ${b.ambientT})`);
        if (a.toolingTop !== null && Math.abs(a.toolingTop) >= 80) fails.push(`hero ${where}: #tooling is ${a.toolingTop}px from the top on the first check`);
      };
      // In deep space ("Build. Share. Ship."), then a real reload.
      await pg.viewport(1440, 900, false);
      await landHero(pg);
      const top = await pg.evaluate(`(window.__pionSite.getStats().hero || {}).skippedWarp`);
      if (top !== false) fails.push(`hero: a visit at the top skipped the daylight entry (skippedWarp ${top})`);
      await pg.evaluate(`(async () => {
        const hs = document.getElementById('hero-stage');
        window.scrollTo({ top: hs.offsetTop + (hs.offsetHeight - window.innerHeight) * 0.8, behavior: 'instant' });
        window.dispatchEvent(new Event('scroll'));
        await new Promise((ok) => setTimeout(ok, 300));
        return true;
      })()`);
      await reload();
      expectDeep('reload in deep space', await pg.evaluate(openState), await pg.evaluate(readyState(true)));
      // A link straight to a section below the hero.
      await pg.navigate(`${base}?link=1#tooling`);
      expectDeep('#tooling link', await pg.evaluate(openState), await pg.evaluate(readyState(false)));
      // A hash that names no section below the hero keeps the daylight entry.
      await pg.navigate(`${base}?link=2#missing`);
      const missing = await pg.evaluate(`(async () => { await window.__pionSite.ready(); return (window.__pionSite.getStats().hero || {}).skippedWarp; })()`);
      if (missing !== false) fails.push(`hero #missing: skipped the daylight entry (skippedWarp ${missing})`);
      // Reduced motion: a reload in deep space is dark from the start and draws without a loop.
      await pg.motion('reduce');
      await pg.navigate(base);
      await pg.evaluate(`(async () => {
        await window.__pionSite.ready();
        const hs = document.getElementById('hero-stage');
        window.scrollTo({ top: hs.offsetTop + (hs.offsetHeight - window.innerHeight) * 0.8, behavior: 'instant' });
        window.dispatchEvent(new Event('scroll'));
        await new Promise((ok) => setTimeout(ok, 300));
        return true;
      })()`);
      await reload();
      const rm = await pg.evaluate(`(async () => {
        const bg = () => getComputedStyle(document.getElementById('hero-sticky')).backgroundColor;
        const first = bg();
        await window.__pionSite.ready();
        await new Promise((ok) => requestAnimationFrame(() => requestAnimationFrame(() => setTimeout(ok, 300))));
        const h = window.__pionSite.getStats().hero || {};
        return { first, after: bg(), canvas: getComputedStyle(document.getElementById('hero-canvas')).opacity, raf: h.rafActive, skipped: h.skippedWarp };
      })()`);
      if (rm.first !== 'rgb(6, 6, 8)' || rm.after !== 'rgb(6, 6, 8)' || rm.canvas !== '1' || rm.raf !== false || rm.skipped !== true) fails.push(`hero reduced-motion reload in deep space: ${JSON.stringify(rm)}`);
      await pg.motion('no-preference');
      await pg.evaluate(`(Object.keys(sessionStorage).filter((k) => k.startsWith('pi_scroll')).forEach((k) => sessionStorage.removeItem(k)), window.scrollTo({ top: 0, behavior: 'instant' }), true)`);
    }

    for (const e of pg.pageErrors) fails.push(`hero page console/runtime error: ${e}`);
    for (const r of pg.badResponses) fails.push(`hero page failed request: ${r}`);
  }
} catch (err) {
  fails.push(err.message || String(err));
} finally {
  clearTimeout(watchdog);
  await cleanup();
}

if (fails.length) {
  for (const f of fails) console.error(`FAIL: ${f}`);
  process.exit(1);
}
console.log(`PASS: layout, contrast, overlap, zero truncation, no-JS (5 lanes, Pion / Go / Rust timeline), reduced-motion idle, Section 02 real clock / play once / keyboard Replay, ?lang=zh, hero CTA hits and real click, grounded ring lock, deep-space dots stable over time, deep-space reload and #section link without the daylight entry, and interactive controls verified across 5 viewports (1440..320px, EN & ZH) in ${((performance.now() - tStart) / 1000).toFixed(1)} s`);
