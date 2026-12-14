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
  on((m) => {
    if (m.method === 'Runtime.exceptionThrown') {
      const d = m.params.exceptionDetails;
      pageErrors.push((d.exception && d.exception.description) || d.text || 'uncaught exception');
    } else if (m.method === 'Network.responseReceived') {
      const r = m.params.response;
      if (r.status >= 400 && r.url.startsWith(base)) badResponses.push(`${r.status} ${r.url}`);
    }
  });
  const pg = {
    name, call, pageErrors, badResponses,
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
  const rowsSel = '#ar-app .ar-chk, #ar-app .ar-step-top, #ar-app .ar-wt-top, #ar-app .ar-bar-row, #ar-app .ar-col-head, #ar-app .ar-cache-foot, #wf-window .wf-win-bar, #wt-panel .wt-bar-row, #wt-panel .wt-lane, #wt-panel .lk-head, #wt-panel .par-head, #ci-gate .gate-row, #speed .metric-head, #speed .scale-line';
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
  for (const col of document.querySelectorAll('#ar-app .ar-col')) {
    if (!vis(col)) continue;
    if (col.scrollHeight > col.clientHeight + 1) out.push('laptop column ' + col.className + ' overflows vertically: ' + col.scrollHeight + ' > ' + col.clientHeight);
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

  // Zero text clipping in critical controls (nav items, buttons, laptop bar, pills, metric heads)
  const clipSel = '#site-nav a, #site-nav button, .btn-pill, .hero-ctrl, .ar-mode, .ar-replay, .ar-title, .win-pill, .copy-btn, .copy-btn-mini, .ar-feed-pill, .wt-bar-name, .lk-head b';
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

  // Desktop studio laptop screen containment: native transform:none #ar-app must sit strictly inside #laptop-chassis-wrap
  if (window.innerWidth > 860) {
    const wrap = document.getElementById('laptop-chassis-wrap');
    const app = document.getElementById('ar-app');
    if (wrap && app) {
      const wr = wrap.getBoundingClientRect(), ar = app.getBoundingClientRect();
      if (getComputedStyle(app).transform !== 'none') out.push('desktop #ar-app must use native transform:none (no matrix3d blur)');
      if (ar.left < wr.left - 1 || ar.right > wr.right + 1 || ar.top < wr.top - 1 || ar.bottom > wr.bottom + 1) {
        out.push('desktop #ar-app escapes #laptop-chassis-wrap bounds');
      }
    }
  }

  // Section 04 equal-size horizontal carousel: all 5 .sw-item cards must match width & height (<= 2px)
  const swItems = [...document.querySelectorAll('#sw-track .sw-item')];
  if (swItems.length !== 5) {
    out.push('expected 5 .sw-item cards in #sw-track, got ' + swItems.length);
  } else {
    const r0 = swItems[0].getBoundingClientRect();
    for (let i = 1; i < swItems.length; i++) {
      const ri = swItems[i].getBoundingClientRect();
      if (Math.abs(ri.width - r0.width) > 2 || Math.abs(ri.height - r0.height) > 2) {
        out.push('sw-item #' + i + ' size mismatch: ' + Math.round(ri.width) + 'x' + Math.round(ri.height) + ' vs ' + Math.round(r0.width) + 'x' + Math.round(r0.height));
      }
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
    ['ci-gate', '#ci-gate > *'],
    ['ar-rows', '#ar-checks > *'],
    ['ar-feed', '#ar-feed > *'],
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
  const decoSel = '.sec-kicker, .ar-col-head, .ar-bar-row, .ar-title, .ar-wt-task, .win-title, .monolith-caption, .tool-cli-strip, .sw-cli-pills, .scale-name, .scale-num, .ar-step-ms, .footer-links, .gate-title, .gate-note, .par-foot';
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

  const imgFails = await pg.evaluate(`(async () => {
    const imgs = [...document.querySelectorAll('img')];
    for (const img of imgs) img.loading = 'eager';
    await Promise.all(imgs.map((img) => img.complete ? Promise.resolve() : new Promise((ok) => { img.onload = ok; img.onerror = ok; setTimeout(ok, 4000); })));
    return imgs.filter((img) => !img.complete || img.naturalWidth === 0).map((img) => img.getAttribute('src'));
  })()`);
  for (const src of imgFails) fails.push(`image failed to load: ${src}`);

  for (const [w, h] of SIZES) {
    await pg.viewport(w, h, w < 900);
    for (const lang of ['en', 'zh']) {
      await pg.evaluate(`document.querySelector('[data-lang-btn="${lang}"]').click(), true`);
      for (const f of await pg.evaluate(MEASURE_VIEWPORT)) fails.push(`${w}px ${lang}: ${f}`);
      // The longest states too: every language's final laptop screen and every worktree tab.
      for (const [mode, step] of [['rust', 'wt10'], ['go', 'lock']]) {
        const f2 = await pg.evaluate(`(async () => {
          const api = window.__pionSite;
          api.setAgentMode('${mode}', false);
          api.setAgentProgress(1);
          api.selectWorkflow('${step}');
          await new Promise((ok) => requestAnimationFrame(() => requestAnimationFrame(ok)));
          return ${CONTAIN};
        })()`);
        for (const f of f2) fails.push(`${w}px ${lang} ${mode}/${step}: ${f}`);
      }
      await pg.evaluate(`(() => { const api = window.__pionSite; api.setAgentMode('pion', false); api.selectWorkflow('wt5'); return true; })()`);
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

    // Section 02 Front Laptop 60fps Live Agent Runtime (auto-play on scroll-in + Pion / Rust / Go in EN & ZH)
    const laptopWrap = document.getElementById('laptop-chassis-wrap');
    if (laptopWrap) {
      laptopWrap.scrollIntoView({ behavior: 'instant', block: 'center' });
      window.dispatchEvent(new Event('scroll'));
      await new Promise((ok) => setTimeout(ok, 380));
      const liveSt = api.getStats();
      if (!(liveSt.arTime > 0 && liveSt.arTime < liveSt.arEnd)) {
        out.push('Section 02 live runtime did not advance automatically on scroll-in (arTime=' + liveSt.arTime + ')');
      }
    }
    const arText = (id) => document.getElementById(id).textContent;
    document.querySelector('[data-ar-mode="rust"]').click();
    api.setAgentProgress(1);
    if (arText('ar-cache-val') !== '18.34 MB') out.push('Rust in-tree clutter: ' + arText('ar-cache-val'));
    if (arText('ar-feed-pill') !== '18.34 MB target/') out.push('Rust pill: ' + arText('ar-feed-pill'));
    if (!arText('ar-checks').includes('5× rebuilt') || !arText('ar-checks').includes('5 (18.34 MB)') || !arText('ar-checks').includes('556.9 ms')) out.push('Rust rows: ' + arText('ar-checks'));
    if (!arText('ar-feed').includes('4.73 s')) out.push('Rust 5-checkout build does not end at 4.73 s');
    document.querySelector('[data-ar-mode="go"]').click();
    api.setAgentProgress(1);
    if (arText('ar-feed-pill') !== '1.9× slower') out.push('Go pill: ' + arText('ar-feed-pill'));
    if (!arText('ar-checks').includes('cached') || !arText('ar-feed').includes('169.3 ms')) out.push('Go rows/feed: ' + arText('ar-checks'));
    if (!arText('ar-feed').includes('Shared GOCACHE / reused across checkouts') || arText('ar-feed').includes('rebuilding')) out.push('Go shared-parts step: ' + arText('ar-feed'));
    api.setAgentTime(1.95);
    if (/CAS/.test(document.getElementById('ar-wt-list').textContent)) out.push('Go worktrees must not be labeled CAS hits: ' + document.getElementById('ar-wt-list').textContent);
    if (!/cache hit/.test(document.getElementById('ar-wt-list').textContent)) out.push('Go mid-run shows no cache hit: ' + document.getElementById('ar-wt-list').textContent);
    api.setAgentProgress(1);
    document.querySelector('[data-ar-mode="pion"]').click();
    api.setAgentProgress(1);
    if (arText('ar-feed-pill') !== '0.00 MB in-tree') out.push('Pion pill: ' + arText('ar-feed-pill'));
    if (!arText('ar-checks').includes('1 built / 4 hit') || !arText('ar-feed').includes('827 ms') || !arText('ar-feed').includes('74.6 ms') || !arText('ar-feed').includes('Ready for CI')) out.push('Pion rows/feed: ' + arText('ar-checks') + ' / ' + arText('ar-feed'));
    // Mid-run: the build counts up and the worktrees take shared parts from the CAS.
    api.setAgentTime(1.5);
    if (!document.querySelector('#ar-wt-list .ar-wt.is-cas, #ar-wt-list .ar-wt.is-build')) out.push('Pion mid-run shows no building or CAS-hit worktree');
    document.getElementById('btn-ar-replay').click();
    api.setAgentProgress(1);

    // ZH localization + dynamic laptop strings + localized screenshot
    document.querySelector('[data-lang-btn="zh"]').click();
    if (arText('ar-feed-pill') !== '源码树 0.00 MB') out.push('ZH Pion pill not localized: ' + arText('ar-feed-pill'));
    if (!arText('ar-checks').includes('1 编 / 4 复用')) out.push('ZH rows not localized: ' + arText('ar-checks'));
    document.querySelector('[data-ar-mode="rust"]').click();
    api.setAgentProgress(1);
    if (arText('ar-feed-pill') !== '残留 18.34 MB') out.push('ZH Rust pill not localized: ' + arText('ar-feed-pill'));
    const pinImg = document.querySelector('img[data-src-zh*="pinshot"]');
    if (!pinImg || !pinImg.getAttribute('src').includes('zh')) out.push('ZH toggle did not swap PinShot image');
    document.querySelector('[data-ar-mode="pion"]').click();
    api.setAgentProgress(1);
    document.querySelector('[data-lang-btn="en"]').click();
    window.scrollTo({ top: 0, behavior: 'instant' });
    window.dispatchEvent(new Event('scroll'));

    return out;
  })()`);
  for (const f of interFails) fails.push(`interactive: ${f}`);

  // 3b. Real desktop mouse drag on Section 04 #sw-track image (CDP Input.dispatchMouseEvent)
  {
    const dragInfo = await pg.evaluate(`(async () => {
      const swTrack = document.getElementById('sw-track');
      const img = swTrack && swTrack.querySelector('.sw-item img');
      if (!swTrack || !img) return { err: 'missing #sw-track or .sw-item img' };
      swTrack.scrollIntoView({ behavior: 'instant', block: 'center' });
      swTrack.scrollLeft = 0;
      await new Promise((ok) => requestAnimationFrame(() => requestAnimationFrame(ok)));
      window.__swDragStartFired = false;
      const onDragStart = () => { window.__swDragStartFired = true; };
      swTrack.addEventListener('dragstart', onDragStart);
      const r = img.getBoundingClientRect();
      return { x: Math.round(r.left + r.width * 0.55), y: Math.round(r.top + r.height * 0.5) };
    })()`);
    if (dragInfo.err) {
      fails.push(`sw-track drag: ${dragInfo.err}`);
    } else {
      const { x, y } = dragInfo;
      // 3b-1: Plain hover move (buttons: 0) must not scroll #sw-track
      await pg.call('Input.dispatchMouseEvent', { type: 'mouseMoved', x, y, button: 'none', buttons: 0 });
      await pg.call('Input.dispatchMouseEvent', { type: 'mouseMoved', x: x - 140, y, button: 'none', buttons: 0 });
      const hoverLeft = await pg.evaluate(`document.getElementById('sw-track').scrollLeft`);
      if (hoverLeft !== 0) fails.push(`sw-track hover move (buttons: 0) unexpectedly scrolled to ${hoverLeft}`);

      // 3b-2: Plain click (no drag) must NOT be defaultPrevented so card links still open
      await pg.evaluate(`(() => {
        window.__swPlainClickPrevented = null;
        const item = document.querySelector('#sw-track .sw-item');
        item.addEventListener('click', (e) => { window.__swPlainClickPrevented = e.defaultPrevented; e.preventDefault(); }, { once: true });
      })()`);
      await pg.call('Input.dispatchMouseEvent', { type: 'mouseMoved', x, y, button: 'none', buttons: 0 });
      await pg.call('Input.dispatchMouseEvent', { type: 'mousePressed', x, y, button: 'left', buttons: 1, clickCount: 1 });
      await pg.call('Input.dispatchMouseEvent', { type: 'mouseReleased', x, y, button: 'left', buttons: 0, clickCount: 1 });
      const plainClickPrevented = await pg.evaluate(`window.__swPlainClickPrevented`);
      if (plainClickPrevented !== false) fails.push(`sw-track plain click was unexpectedly prevented (got ${plainClickPrevented})`);

      // 3b-3: Dragging left 240px scrolls > 80px, fires zero native dragstart, and suppresses the post-drag click
      await pg.evaluate(`(() => {
        window.__swPostDragClickReachedItem = false;
        const item = document.querySelector('#sw-track .sw-item');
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
        const left = swTrack ? swTrack.scrollLeft : 0;
        if (swTrack) swTrack.scrollLeft = 0;
        window.scrollTo({ top: 0, behavior: 'instant' });
        return { left, nativeDrag: !!window.__swDragStartFired, postDragClickReachedItem: !!window.__swPostDragClickReachedItem };
      })()`);
      if (!(dragRes.left > 80)) fails.push(`sw-track mouse drag did not scroll > 80px (got ${dragRes.left})`);
      if (dragRes.nativeDrag) fails.push('sw-track mouse drag triggered native HTML5 dragstart');
      if (dragRes.postDragClickReachedItem) fails.push('sw-track post-drag click was not suppressed');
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
  const zhUrlOk = await pg.evaluate(`document.documentElement.dataset.lang === 'zh' && document.getElementById('ar-feed-pill').textContent === '源码树 0.00 MB' && document.getElementById('wt-sub').textContent.startsWith('比 Cargo 快')`);
  if (!zhUrlOk) fails.push('?lang=zh did not initialize page and laptop runtime in Chinese');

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
  await pg.motion('no-preference');

  // 6. Static no-JS check: page renders complete real numbers and all 6 static cache and speed rows without JS.
  await pg.scripts(false);
  await pg.viewport(1440, 900, false);
  await pg.navigate(base);
  const noJsFails = await pg.evaluate(`(() => {
    const out = [];
    const body = document.body.textContent;
    for (const token of ['Pion', '2.93 s', '69.6×', '10.3 MB', '13.84 GB', '204.1 s', '27.67 GB', '5.2×', '72.9 KB', '50.1 KB', '28.4×', '58.4×', '568×', '7.5×', '74.6 ms', '827 ms', '9,275', '21.8 s', '0.75 ms', '147 pure-Pion packages', 'Hand it', '1 built / 4 hit', 'Go 169.3 ms (2.3×)', '32× Go', 'Go 8.09 s (30.0×)', 'Rust 802.7 MB', '1.9× faster than Go']) {
      if (!body.includes(token)) out.push('no-JS static HTML missing ' + JSON.stringify(token));
    }
    const staticRows = document.querySelectorAll('#ar-checks .ar-chk').length;
    if (staticRows !== 6) out.push('no-JS static #ar-checks has ' + staticRows + ' rows, want 6');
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
console.log(`PASS: layout, contrast, overlap, zero truncation, no-JS (5 lanes, 6 static rows), reduced-motion idle, ?lang=zh, hero CTA hits and real click, grounded ring lock, and interactive controls verified across 5 viewports (1440..320px, EN & ZH) in ${((performance.now() - tStart) / 1000).toFixed(1)} s`);
