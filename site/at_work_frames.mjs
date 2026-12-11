// Frame-by-frame capture and check of a replayed section: the scene is a pure function of t (setT).
// Too slow for every run (check_layout.mjs checks the end states); use it after changing the scene.
// usage: node site/at_work_frames.mjs URL OUTDIR WIDTH DPR video|still|peek [fps | t1,t2,...]
//   URL is the built page (add mode=rust or mode=go, lang=zh, theme=daylight as needed)
//   video: every frame at 1/fps, checked (see probe below), encoded to OUTDIR/video.mp4, plus OUTDIR/final.png
//   still: the end state only (OUTDIR/final.png) + one probe; peek: PNGs at the given times
// env: ROOT_SEL (element the probe checks, default #aw; use .aw-sec to include the comparison under the window)
//      CLIP_SEL (crop screenshots to this element, e.g. #aw for a phone video), CHROME_BIN
// SCENE names the scene: window.__aw (at work, the default), __cs.race (compile speed) or __cs.size (binary size);
// each is { setT(t), end, plan } and renders a pure function of t. Example, compile speed:
//   SCENE=__cs.race ROOT_SEL=#race CLIP_SEL=#race node site/at_work_frames.mjs URL out 1440 2 video
import { spawn, spawnSync } from 'node:child_process';
import { mkdirSync, writeFileSync, rmSync, mkdtempSync } from 'node:fs';
import { join } from 'node:path';
import { homedir, tmpdir } from 'node:os';
import { probe, moved as movedBetween } from './at_work_probe.mjs';

const [url, outDir, wArg = '1440', dprArg = '2', kind = 'video', fpsArg = '60'] = process.argv.slice(2);
const W = +wArg, DPR = +dprArg, FPS = kind === 'peek' ? 60 : +fpsArg;
mkdirSync(outDir, { recursive: true });
const bin = process.env.CHROME_BIN || join(homedir(), 'Library/Caches/ms-playwright/chromium_headless_shell-1255/chrome-headless-shell-mac-arm64/chrome-headless-shell');
const prof = mkdtempSync(join(outDir, '.prof-'));
const chrome = spawn(bin, ['--remote-debugging-port=0', '--use-mock-keychain', `--user-data-dir=${prof}`, '--hide-scrollbars', '--no-first-run',
  '--use-angle=metal', '--enable-gpu', '--ignore-gpu-blocklist', '--enable-gpu-rasterization', '--force-color-profile=srgb',
  `--window-size=${W},900`, 'about:blank'], { stdio: ['ignore', 'ignore', 'pipe'], detached: true });
const killChrome = () => { try { process.kill(-chrome.pid, 'SIGKILL'); } catch {} };
process.on('exit', killChrome);
for (const sig of ['SIGINT', 'SIGTERM', 'SIGHUP']) process.on(sig, () => { killChrome(); process.exit(130); });
console.log('chrome pid', chrome.pid);
let ws;
try {
  const port = await new Promise((ok, fail) => {
    let e = ''; const tm = setTimeout(() => fail(new Error('no devtools ' + e)), 20000);
    chrome.stderr.on('data', c => { e += c; const m = e.match(/ws:\/\/127\.0\.0\.1:(\d+)\//); if (m) { clearTimeout(tm); ok(+m[1]); } });
  });
  const tg = (await (await fetch(`http://127.0.0.1:${port}/json/list`)).json()).find(x => x.type === 'page');
  ws = new WebSocket(tg.webSocketDebuggerUrl);
  await new Promise(r => ws.onopen = r);
  let id = 0; const pend = new Map(); const errs = [];
  ws.onmessage = ev => { const m = JSON.parse(ev.data); if (m.id && pend.has(m.id)) { const p = pend.get(m.id); pend.delete(m.id); m.error ? p[1](new Error(m.error.message)) : p[0](m.result); } else if (m.method === 'Runtime.exceptionThrown') errs.push(m.params.exceptionDetails); else if (m.method === 'Runtime.consoleAPICalled' && m.params.type === 'error') errs.push(m.params.args.map(a => a.value).join(' ')); };
  const send = (method, params = {}) => new Promise((a, b) => { const i = ++id; pend.set(i, [a, b]); ws.send(JSON.stringify({ id: i, method, params })); });
  const ev = async (expr) => { const r = await send('Runtime.evaluate', { expression: expr, awaitPromise: true, returnByValue: true }); if (r.exceptionDetails) throw new Error(JSON.stringify(r.exceptionDetails)); return r.result.value; };
  await send('Runtime.enable'); await send('Page.enable');
  await send('Emulation.setDeviceMetricsOverride', { width: W, height: 900, deviceScaleFactor: DPR, mobile: W < 600 });
  const u = url + (url.includes('?') ? '&' : '?') + 'snap=1&capture=1';
  await send('Page.navigate', { url: u });
  await new Promise(r => setTimeout(r, 300));
  const SC = 'window.' + (process.env.SCENE || '__aw');
  for (let i = 0; i < 100; i++) { if (await ev(`!!(${SC.split('.').slice(0, 2).join('.')} && ${SC} && ${SC}.plan)`).catch(() => false)) break; await new Promise(r => setTimeout(r, 100)); }
  await ev(`(document.getElementById('aw-live') && (document.getElementById('aw-live').open = true), true)`); // the scene is folded under the fix example
  await ev('document.fonts.ready.then(() => true)');
  const gpu = await ev(`(() => { const c = document.createElement('canvas'); const g = c.getContext('webgl'); if (!g) return 'no webgl'; const d = g.getExtension('WEBGL_debug_renderer_info'); return d ? g.getParameter(d.UNMASKED_RENDERER_WEBGL) : g.getParameter(g.RENDERER); })()`);
  console.log('renderer:', gpu);
  // With CLIP_SEL the viewport is just that element (scrolled to the top), not the whole page.
  const H = process.env.CLIP_SEL
    ? await ev(`(() => { const r = document.querySelector(${JSON.stringify(process.env.CLIP_SEL)}).getBoundingClientRect(); window.scrollTo(0, r.top + scrollY - 12); return Math.ceil(r.height + 24); })()`)
    : await ev('Math.ceil(document.documentElement.scrollHeight)');
  await send('Emulation.setDeviceMetricsOverride', { width: W, height: H, deviceScaleFactor: DPR, mobile: W < 600 });
  await ev('new Promise(r => requestAnimationFrame(() => requestAnimationFrame(r)))');
  const end = await ev(`${SC}.end`);
  console.log('page height', H, 'end', end);
  const frame = async (t, file) => {
    await ev(`${SC}.setT(${t}); new Promise(r => requestAnimationFrame(() => requestAnimationFrame(r)))`);
    let clip;
    if (process.env.CLIP_SEL) { const r = await ev(`(() => { const r = document.querySelector(${JSON.stringify(process.env.CLIP_SEL)}).getBoundingClientRect(); const pad = 12; return { x: Math.max(0, r.left - pad), y: Math.max(0, r.top + scrollY - pad), width: r.width + pad * 2, height: r.height + pad * 2 }; })()`); clip = { ...r, scale: 1 }; }
    const shot = await send('Page.captureScreenshot', { format: 'png', fromSurface: true, ...(clip ? { clip, captureBeyondViewport: true } : {}) });
    writeFileSync(file, Buffer.from(shot.data, 'base64'));
  };
  // geometry probe: every element under the window; x/width must never change, text must never overflow
  // Frame checker, independent of the renderer's class names: every visible text leaf under ROOT_SEL.
  //  moved:   same element, same text, visible in both frames, left/right edge changed (sideways jump)
  //  clipped: text cut horizontally by an overflow ancestor (designed reveals carry data-moves)
  //  overlap: two visible texts drawn on top of each other
  //  outside: text outside the root's box
  const probeSrc = probe(process.env.ROOT_SEL || '#aw');
  if (kind === 'peek') {
    for (const t of fpsArg.split(',').map(Number)) await frame(t, join(outDir, `t${t.toFixed(2)}.png`));
  } else if (kind === 'still') {
    await frame(end, join(outDir, 'final.png'));
    const p = await ev(probeSrc);
    console.log('overflow issues:', p.over.length ? p.over : 'none');
  } else {
    const N = Math.ceil(end * FPS) + 1;
    const fdir = join(outDir, 'frames'); rmSync(fdir, { recursive: true, force: true }); mkdirSync(fdir);
    let base = null; const moved = new Set(); const overs = new Set();
    for (let i = 0; i < N; i++) {
      await frame(i / FPS, join(fdir, `f${String(i).padStart(4, '0')}.png`));
      const p = await ev(probeSrc);
      p.over.forEach(o => overs.add(o + ' @frame ' + i));
      if (base) for (const m of movedBetween(base, p.out)) moved.add(`${m} @frame ${i}`);
      base = p.out; continue;
    }
    console.log('frames', N);
    console.log('sideways moves:', moved.size ? [...moved].slice(0, 30) : 'none', moved.size);
    console.log('clipped/overlap/outside:', overs.size ? [...overs].slice(0, 30) : 'none', overs.size);
    const r = spawnSync('ffmpeg', ['-y', '-loglevel', 'error', '-framerate', String(FPS), '-i', join(fdir, 'f%04d.png'), '-c:v', 'libx264', '-preset', 'medium', '-threads', '4', '-crf', '14', '-vf', 'pad=ceil(iw/2)*2:ceil(ih/2)*2', '-pix_fmt', 'yuv420p', '-movflags', '+faststart', join(outDir, 'video.mp4')], { stdio: 'inherit' });
    if (r.status) throw new Error('ffmpeg failed');
    writeFileSync(join(outDir, 'final.png'), '');
    await frame(end, join(outDir, 'final.png'));
  }
  if (errs.length) console.log('page errors:', JSON.stringify(errs).slice(0, 2000));
} finally {
  try { ws?.close(); } catch {}
  killChrome();
  setTimeout(() => { try { rmSync(prof, { recursive: true, force: true }); } catch {} }, 500);
}
