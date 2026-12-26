// Lays the generated page out in headless Chrome / Chromium: nothing overflows or is cut, in English and Chinese, at
// every width from a small phone to a large display; every picture loads; and what a visitor can press does its work.
//   node site/check_layout.mjs <dist>
// The browser is $PION_SITE_CHROME, else the first Chrome/Chromium found on this machine.
// Set SITE_SKIP_LAYOUT=1 to skip (the run says so); otherwise a missing browser is a failure.
import fs from 'fs';
import http from 'http';
import os from 'os';
import path from 'path';
import { spawn } from 'child_process';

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
  '.svg': 'image/svg+xml',
  '.webp': 'image/webp',
  '.mp4': 'video/mp4',
  '.woff2': 'font/woff2',
};

// What stands in for invar.style: it says what it was asked for, and what it is told. This check asks nothing of the net.
const WALL = '<!doctype html><title>wall</title><script>onmessage = (e) => { document.title = e.data.invarLang; parent.postMessage({ told: e.data.invarLang }, "*"); }; parent.postMessage({ asked: location.search }, "*"); if (!/quiet/.test(location.search)) parent.postMessage({ invar: "drawn" }, "*");</script>';

const server = http.createServer((q, s) => {
  let p = decodeURIComponent(q.url.split('?')[0]);
  if (p === '/__wall') { s.writeHead(200, { 'content-type': types['.html'] }); s.end(WALL); return; }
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

const fails = [];
const fail = (msg) => fails.push(msg);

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
const die = async (msg) => { console.error(`FAIL: ${msg}`); await cleanup(); process.exit(1); };
const watchdog = setTimeout(() => die(['layout check timed out', ...fails].join('\n  ')), 60000);

let seq = 0;
const pending = new Map(), listeners = new Map();
const cdp = (sessionId, method, params = {}) => new Promise((ok, fail) => {
  const id = ++seq;
  pending.set(id, { ok, fail, method });
  ws.send(JSON.stringify(sessionId ? { id, method, params, sessionId } : { id, method, params }));
});

const connect = async () => {
  const isHeadlessShell = path.basename(chrome).includes('headless-shell');
  const args = [
    ...(isHeadlessShell ? [] : ['--headless=new']),
    '--no-sandbox',
    '--disable-gpu',
    '--hide-scrollbars',
    '--no-first-run',
    '--no-default-browser-check',
    '--disable-background-timer-throttling',
    '--disable-renderer-backgrounding',
    '--disable-backgrounding-occluded-windows',
    '--remote-debugging-port=0',
    '--use-mock-keychain',
    '--host-resolver-rules=MAP * ~NOTFOUND, EXCLUDE 127.0.0.1, EXCLUDE localhost',
    `--user-data-dir=${profile}`,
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

// A page of its own: `ev` runs an expression in it, `open` loads a path and waits until its fonts are in.
const openPage = async () => {
  const { targetId } = await cdp(null, 'Target.createTarget', { url: 'about:blank', newWindow: true });
  const { sessionId } = await cdp(null, 'Target.attachToTarget', { targetId, flatten: true });
  const c = (m, p) => cdp(sessionId, m, p);
  const waits = [];
  listeners.set(sessionId, [(m) => {
    if (m.method === 'Runtime.exceptionThrown') fail(`a script failed: ${m.params.exceptionDetails.exception?.description || m.params.exceptionDetails.text}`);
    if (m.method === 'Page.loadEventFired') waits.splice(0).forEach((ok) => ok());
  }]);
  await c('Page.enable');
  await c('Runtime.enable');
  await c('Emulation.setFocusEmulationEnabled', { enabled: true });
  const ev = async (expression) => {
    const r = await c('Runtime.evaluate', { expression, awaitPromise: true, returnByValue: true });
    if (r.exceptionDetails) throw new Error(`${expression.slice(0, 80)}: ${r.exceptionDetails.exception?.description || r.exceptionDetails.text}`);
    return r.result.value;
  };
  const loaded = () => new Promise((ok) => waits.push(ok));
  const open = async (at) => {
    const done = loaded();
    await c('Page.navigate', { url: base + at });
    await done;
    await ev('document.fonts.ready.then(() => 1)');
  };
  const size = (width, height = 900) => c('Emulation.setDeviceMetricsOverride', { width, height, deviceScaleFactor: 1, mobile: false });
  const motion = (value) => c('Emulation.setEmulatedMedia', { features: [{ name: 'prefers-reduced-motion', value }] });
  // Waits for `expression` to hold, looking again on every frame.
  const until = (expression, what) => ev(`new Promise((ok) => { const end = Date.now() + 8000; const look = () => { if (${expression}) ok(true); else if (Date.now() > end) ok(false); else setTimeout(look, 16); }; look(); })`)
    .then((ok) => { if (!ok) fail(what); });
  return { c, ev, open, loaded, size, motion, until };
};

// What is wrong with the page as it is laid out now.
const LAYOUT = `(() => {
  const out = [], W = innerWidth, name = (e) => e.tagName.toLowerCase() + (e.className ? '.' + e.className : '') + ' ' + JSON.stringify(e.textContent.trim().slice(0, 40));
  if (document.documentElement.scrollWidth > W) out.push('scrolls sideways: ' + document.documentElement.scrollWidth);
  for (const e of document.querySelectorAll('h1, h2, p, td, th, a, button, summary, span')) {
    const r = e.getBoundingClientRect();
    if (!r.width || e.closest('.sr, .was, .mock, [role=tablist]')) continue;
    if (r.left < -0.5 || r.right > W + 0.5) out.push('leaves the page: ' + name(e));
  }
  for (const e of document.querySelectorAll('.figures td, .lane span, .lane b, nav a')) {
    const g = document.createRange(); g.selectNodeContents(e);
    if (g.getBoundingClientRect().height > 1.6 * parseFloat(getComputedStyle(e).lineHeight)) out.push('wraps: ' + name(e));
  }
  // Each product's window fills the stage, its top edge in sight, and what stands over a window is whole.
  const stage = document.querySelector('#work .stage');
  if (stage) {
    const S = stage.getBoundingClientRect(), scenes = [...stage.querySelectorAll('.mock')], was = scenes.map((m) => m.hidden);
    for (const m of scenes) {
      scenes.forEach((o) => { o.hidden = o !== m; });
      const what = m.getAttribute('aria-label') + ': ', wins = [...m.querySelectorAll('.win')];
      if (!wins.length || !wins.every((w) => w.querySelector('img, video'))) out.push(what + 'shows no picture of it');
      let seen = 0;
      for (const w of wins) {
        const r = w.getBoundingClientRect();
        seen += Math.max(0, Math.min(r.right, S.right) - Math.max(r.left, S.left)) * Math.max(0, Math.min(r.bottom, S.bottom) - Math.max(r.top, S.top));
        if (w.matches('.pop') && W > 760 && (r.left < S.left || r.right > S.right || r.top < S.top || r.bottom > S.bottom)) out.push(what + 'cut by the stage');
      }
      if (seen < 0.4 * S.width * S.height) out.push(what + 'fills ' + Math.round(100 * seen / S.width / S.height) + ' % of the stage');
    }
    scenes.forEach((o, i) => { o.hidden = was[i]; });
  }
  for (const row of document.querySelectorAll('.figures tr')) {
    let end = -1;
    for (const cell of row.children) {
      const g = document.createRange(); g.selectNodeContents(cell);
      const r = g.getBoundingClientRect();
      if (r.width && r.left < end + 4) out.push('runs into its neighbour: ' + name(cell));
      if (r.width) end = r.right;
    }
  }
  // On a phone what is pressed at the top is 44 high, and no two of them share a place.
  if (W <= 760) {
    const at = [...document.querySelectorAll('.top a, .top button')].map((e) => [name(e), e.getBoundingClientRect()]);
    for (const [i, [n, r]] of at.entries()) {
      if (r.height < 43.5) out.push('is ' + r.height + ' high for a finger: ' + n);
      for (const [m, q] of at.slice(i + 1)) if (Math.min(r.right, q.right) - Math.max(r.left, q.left) > 0.5 && Math.min(r.bottom, q.bottom) - Math.max(r.top, q.top) > 0.5) out.push('lies over another: ' + n + ', ' + m);
    }
  }
  if (!document.fonts.check('400 16px Inter')) out.push('Inter is not in');
  return out;
})()`;

const WIDTHS = [1920, 1440, 1024, 768, 390, 320];

const layouts = async () => {
  const p = await openPage();
  await p.motion('reduce');
  for (const lang of ['en', 'zh']) {
    await p.size(WIDTHS[0]);
    await p.open(`?lang=${lang}`);
    const where = lang;
    if ((await p.ev('document.documentElement.lang')) !== (lang === 'zh' ? 'zh-CN' : 'en')) fail(`${where}: opened in another language`);
    for (const w of WIDTHS) {
      await p.size(w);
      for (const f of await p.ev(LAYOUT)) fail(`${where} at ${w}: ${f}`);
    }
    await p.ev("document.querySelectorAll('img').forEach((i) => { i.loading = 'eager'; })");
    await p.until("[...document.images].every((i) => i.complete && i.naturalWidth)", `${where}: a picture did not load`);
    // Every answer opened.
    await p.size(390);
    await p.ev("document.querySelectorAll('details').forEach((d) => { d.removeAttribute('name'); d.open = true; })");
    for (const f of await p.ev(LAYOUT)) fail(`${where} at 390, answers open: ${f}`);
  }
};

const presses = async () => {
  const p = await openPage();
  await p.motion('reduce');
  await p.size(1440);
  await p.open('?lang=en');
  const press = (q) => p.ev(`document.querySelector(${JSON.stringify(q)}).click()`);

  // Every product: its own picture, words and link, and one tab in the way of the keyboard.
  const n = await p.ev("document.querySelectorAll('#work [role=tab]').length");
  for (let i = 1; i <= n; i++) {
    const q = `document.querySelectorAll('#work [role=tab]')[${i % n}]`;
    await p.ev(`${q}.click()`);
    await p.until(`(() => { const t = ${q}, s = document.querySelectorAll('#work .mock:not([hidden])'), a = document.querySelector('#work .cap a'); return s.length === 1 && s[0] === document.querySelectorAll('#work .mock')[${i % n}] && a.href === new URL(t.dataset.href).href && document.querySelector('#work .cap p').textContent === t.dataset.what && document.querySelectorAll('#work [aria-selected=true]').length === 1 && document.querySelectorAll('#work [role=tab][tabindex="0"], #work [role=tab]:not([tabindex])').length === 1; })()`, `product ${i % n} does not show its drawing, words and link`);
  }
  // The keys of a list of tabs.
  await p.ev("document.querySelector('#work [role=tab]').focus(); document.activeElement.dispatchEvent(new KeyboardEvent('keydown', { key: 'End', bubbles: true }))");
  await p.until("document.activeElement === [...document.querySelectorAll('#work [role=tab]')].at(-1) && document.activeElement.getAttribute('aria-selected') === 'true'", 'End does not go to the last product');

  // Language, kept for the next time.
  await press('.lang');
  await p.until("document.documentElement.lang === 'zh-CN' && document.querySelector('#work .cap a').textContent.startsWith('打开 ') && /系统编程语言/.test(document.title)", 'the page does not turn to Chinese');
  await p.open('');
  if ((await p.ev('document.documentElement.lang')) !== 'zh-CN') fail('the language is not kept');
  await press('.lang');
  await p.until("document.documentElement.lang === 'en' && document.querySelector('h1').textContent.startsWith('Pion is')", 'the page does not turn back to English');

  // Copying.
  await p.open('?lang=en');
  await p.ev("window.__copied = []; Object.defineProperty(navigator, 'clipboard', { value: { writeText: async (s) => { __copied.push(s); } } })");
  for (const id of ['prompt', 'cli']) {
    await press(`[data-from=${id}]`);
    await p.until(`__copied.at(-1) === document.getElementById('${id}').textContent && document.querySelector('[data-from=${id}] [role=status]').textContent === 'Copied'`, `${id} is not copied`);
  }
};

// The components of Invar UI: asked for as the reader comes near, over their picture once they are drawn, and told the
// language as it is turned.
const invar = async () => {
  const p = await openPage();
  await p.motion('reduce');
  await p.size(1440);
  const wall = "document.querySelector('#invar iframe')";
  const near = async (src) => {
    await p.open('?lang=en');
    await p.ev(`window.__said = []; addEventListener('message', (e) => __said.push(e.data)); ${wall}.dataset.src = ${JSON.stringify(base.replace('127.0.0.1', 'localhost'))} + ${JSON.stringify(src)}`);
    if (await p.ev(`${wall}.hasAttribute('src')`)) fail('the components are asked for before the reader comes near');
    await p.ev(`${wall}.scrollIntoView({ block: 'center', behavior: 'instant' })`);
  };
  await near('__wall?wall=warm-paper');
  await p.until(`${wall}.classList.contains('is-live') && getComputedStyle(${wall}).opacity === '1'`, 'the components do not come once they are drawn');
  await p.until("__said.some((m) => m.asked === '?wall=warm-paper&lang=en')", 'the components are asked for in another language or look');
  const hit = await p.ev(`(() => { const r = ${wall}.getBoundingClientRect(); return document.elementFromPoint(r.left + r.width / 2, r.top + r.height / 2) === ${wall}; })()`);
  if (!hit) fail('something lies over the components');
  await p.ev("__said.length = 0; document.querySelector('.lang').click()");
  await p.until("__said.some((m) => m.told === 'zh')", 'the components are not told the language');
  // At every width their picture has as many columns as they run in: three from 860, two from 540, else one.
  for (const w of [320, 390, 579, 580, 760, 761, 791, 792, 1024, 1253, 1254, 1440, 1640, 1920]) {
    await p.size(w);
    const [room, of] = JSON.parse(await p.ev(`(() => {
      const on = [...document.querySelectorAll('#invar source')].find((s) => matchMedia(s.media).matches);
      return JSON.stringify([document.querySelector('.plate').getBoundingClientRect().width, (on ? on.srcset : document.querySelector('#invar img').getAttribute('src')).match(/invar-ui-([a-z]+)/)[1]]);
    })()`));
    const want = room >= 860 ? 'mid wide' : room >= 540 ? 'tablet' : 'narrow';
    if (!want.split(' ').includes(of)) fail(`at ${w} the components have ${room}, and their picture is the ${of} one`);
  }
  await p.size(1440);
  // Until they are drawn, and where they cannot be, their picture is there and nothing over it is pressed.
  await near('__wall?wall=quiet');
  await p.until("__said.some((m) => m.asked)", 'the quiet wall is not asked for');
  // (nor by another who says so, nor told anything yet)
  await p.ev("postMessage({ invar: 'drawn' }, '*'); document.querySelector('.lang').click(); new Promise((r) => setTimeout(r, 100))");
  if (await p.ev("__said.some((m) => m.told)")) fail('the components are told the language before they are drawn');
  if ((await p.ev(`getComputedStyle(${wall}).opacity + ${wall}.inert`)) !== '0true') fail('the components are shown before they are drawn');
  await p.until("(() => { const i = document.querySelector('#invar .plate img'); return i.complete && i.naturalWidth > 0; })()", 'there is no picture of the components');
};

// With motion: the race runs for as long as the slowest build took, and a wipe leaves one product.
const moves = async () => {
  const p = await openPage();
  await p.motion('no-preference');
  await p.size(1440);
  await p.open('?lang=en');
  const said = "[...document.querySelectorAll('.lane b')].map((b) => b.textContent).join()";
  // (as the page is served: the race may be seen, and run, as soon as the page opens)
  const end = await p.ev("fetch(location.href).then((r) => r.text()).then((t) => [...new DOMParser().parseFromString(t, 'text/html').querySelectorAll('.lane b')].map((b) => b.textContent).join())");
  await p.ev("document.getElementById('race').scrollIntoView({ block: 'center', behavior: 'instant' })");
  await p.until(`${said} !== ${JSON.stringify(end)}`, 'the race does not start when it is seen');
  await p.ev("document.getElementById('race-again').click()");
  const t0 = Date.now();
  await p.until(`${said} === ${JSON.stringify(end)}`, 'the race does not end on its measured times');
  const longest = Math.max(...JSON.parse(await p.ev("document.getElementById('race').dataset.race")));
  if (Date.now() - t0 < longest - 800) fail(`the race took ${Date.now() - t0} ms, the slowest build ${longest} ms`);
  await p.ev("document.querySelectorAll('#work [role=tab]')[1].click(); document.querySelectorAll('#work [role=tab]')[2].click()");
  await p.until("(() => { const s = document.querySelectorAll('#work .mock:not([hidden])'); return s.length === 1 && s[0] === document.querySelectorAll('#work .mock')[2] && !s[0].getAnimations().some((a) => a.playState === 'running'); })()", 'two quick choices do not end on the second drawing');

  // Going back and on before the first wipe is over: what was shown last lies right under what comes.
  const zs = "[...document.querySelectorAll('#work .mock')].map((m) => (m.hidden ? -1 : +getComputedStyle(m).zIndex || 0))";
  const pick = async (i) => {
    await p.ev(`document.querySelectorAll('#work [role=tab]')[${i}].click()`);
    await p.until(`document.querySelectorAll('#work .mock')[${i}].classList.contains('is-new')`, `product ${i} does not come`);
  };
  const rest = "document.querySelectorAll('#work .mock:not([hidden])').length === 1";
  await pick(5);
  await p.until(rest, 'the sixth product does not come to rest');
  // The wipes are held, so that a slow machine sees the same three layers.
  await p.ev("window.__animate = Element.prototype.animate; Element.prototype.animate = function (k, t) { const a = __animate.call(this, k, t); a.pause(); return a; }");
  await pick(1);
  await pick(2);
  const z = await p.ev(zs);
  if (!(z[2] > z[1] && z[1] > z[5] && z[5] >= 0)) fail(`products 5, 1, 2 lie at ${z[5]}, ${z[1]}, ${z[2]}`);
  await p.ev("Element.prototype.animate = __animate; document.getAnimations().forEach((a) => { if (a.playState === 'paused') a.finish(); })");
  await p.until(rest, 'three quick choices do not end on one drawing');
  // The key of the product already shown changes nothing.
  await p.ev("(() => { const t = [...document.querySelectorAll('#work [role=tab]')]; t[0].click(); })()");
  await p.until(`${rest} && !document.querySelector('#work .mock').hidden`, 'the first product does not come back');
  await p.ev("document.querySelector('#work [role=tab]').dispatchEvent(new KeyboardEvent('keydown', { key: 'Home', bubbles: true })); new Promise((r) => setTimeout(r, 50))");
  if (await p.ev("document.querySelector('#work .mock').getAnimations().length")) fail('Home on the first product plays it again');

  // On a phone a swipe goes to the next one, a finger on the code's own words too, and the page does not move for it.
  await p.size(390, 844);
  await p.open('?lang=en');
  const swipe = (q, dx) => p.ev(`(() => {
    const e = ${q}, r = document.createRange(); r.selectNode(e);
    const b = r.getBoundingClientRect(), y = b.top + 4, x = 200;
    const say = (type, x, on) => { const t = new Touch({ identifier: 7, target: e, clientX: x, clientY: y }); e.dispatchEvent(new TouchEvent(type, { bubbles: true, touches: on ? [t] : [], changedTouches: [t] })); };
    say('touchstart', x, true); say('touchend', x + ${dx}, false);
  })()`);
  for (const [id, q] of [['language', "document.querySelector('#language .mock:not([hidden]) code').lastChild"], ['work', "document.querySelector('#work .mock:not([hidden])')"]]) {
    const at = `[...document.querySelectorAll('#${id} [role=tab]')].findIndex((t) => t.ariaSelected === 'true')`;
    // (its list out of sight over the window's top)
    await p.ev(`document.querySelector('#${id} .stage').scrollIntoView({ block: 'start', behavior: 'instant' })`);
    const y = await p.ev('scrollY');
    await swipe(q, -90);
    await p.until(`${at} === 1 && document.querySelectorAll('#${id} .mock:not([hidden])').length === 1`, `a swipe on #${id} does not go on`);
    // (a sample wider than the screen scrolls under the finger instead: the way back is beside it)
    const wide = await p.ev(`(() => { const e = document.querySelector('#${id} .mock:not([hidden]) pre'); return !!e && e.scrollWidth > e.clientWidth; })()`);
    if (wide) {
      await swipe(q, 90);
      if ((await p.ev(at)) !== 1) fail(`a swipe over code that scrolls on #${id} goes back`);
    }
    await swipe(wide ? `document.querySelector('#${id} .stage')` : q, 90);
    await p.until(`${at} === 0 && document.querySelectorAll('#${id} .mock:not([hidden])').length === 1`, `a swipe back on #${id} does not go back`);
    await swipe(q, 20);
    if ((await p.ev(at)) !== 0) fail(`a finger barely moved on #${id} goes on`);
    if (Math.abs((await p.ev('scrollY')) - y) > 1) fail(`a swipe on #${id} moves the page`);
  }

  // At the end of the page, in a tall window too, every line is drawn whole.
  for (const [w, h] of [[1440, 900], [1440, 1440], [1440, 2160], [390, 844]]) {
    await p.size(w, h);
    await p.open('?lang=en');
    await p.ev("scrollTo({ top: document.documentElement.scrollHeight, behavior: 'instant' }); new Promise((r) => requestAnimationFrame(() => requestAnimationFrame(r)))");
    const short = await p.ev("[...document.querySelectorAll('.faq details')].flatMap((d) => ['::before', '::after'].map((q) => getComputedStyle(d, q)).filter((s) => s.content !== 'none').map((s) => new DOMMatrix(s.transform).a)).filter((x) => x < 0.999)");
    if (short.length) fail(`the page at ${w} by ${h} ends with lines drawn to ${short.join(', ')}`);
  }
};

// The language, turned with motion: a page of its own after the others, as the pages share what is kept.
const turns = async () => {
  const p = await openPage();
  await p.motion('no-preference');
  await p.size(1440);
  await p.open('?lang=en');
  // The language pressed twice at once: the second turn cuts the first short, and nothing is left behind.
  await p.ev("(() => { const b = document.querySelector('.lang'); b.click(); setTimeout(() => b.click(), 15); })()");
  await p.until("document.documentElement.lang === 'en' && !document.getAnimations().some((a) => a.effect.pseudoElement?.startsWith('::view-transition'))", 'two quick turns of the language do not end');
};

// Without the script the page still says everything.
const unscripted = async () => {
  const p = await openPage();
  await p.c('Emulation.setScriptExecutionDisabled', { value: true });
  await p.size(1440);
  await p.open('');
  const hidden = await p.ev("[...document.querySelectorAll('h1, h2, main p')].filter((e) => !e.closest('details') && (!e.getBoundingClientRect().height || getComputedStyle(e).visibility === 'hidden')).map((e) => e.textContent.slice(0, 40))");
  if (hidden.length) fail(`the page without scripts hides ${JSON.stringify(hidden)}`);
};

try {
  await connect();
  await Promise.all([layouts(), presses(), invar(), moves(), unscripted()]);
  await turns();
} catch (e) {
  await die(e.stack || String(e));
}
clearTimeout(watchdog);
await cleanup();
if (fails.length) {
  for (const f of new Set(fails)) console.error(`FAIL: ${f}`);
  process.exit(1);
}
console.log(`PASS: the page lays out at ${WIDTHS.join(', ')} px in English and Chinese; products, language, the components of Invar UI, copying, the race and the page without scripts`);
