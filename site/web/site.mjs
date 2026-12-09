// Every number below is a measured result from the public benchmark suite
// (AFK-surf/pion main@6948ac1, Apple M5 Max 18-core, 2026-12-09). Nothing is synthesised.
const RACE = {
  '50k': [
    ['Go', 'go build (warm stdlib)', 264.0],
    ['Pion', 'pionc build --release', 355.5],
    ['C', 'clang -O2, make -j18', 884.6],
    ['Rust', 'cargo build --release', 899.9],
    ['MoonBit', 'moon build --release', 12372.1],
    ['Zig', 'zig -OReleaseFast', 15069.3],
  ],
  '50k-incr': [
    ['Pion', 'pionc build --release', 74.6],
    ['Go', 'go build', 169.3],
    ['C', 'clang -O2, make -j18', 219.7],
    ['Rust', 'cargo build --release', 556.9],
    ['MoonBit', 'moon build --release', 12217.7],
    ['Zig', 'zig -OReleaseFast', 15591.6],
  ],
};
const RACE_SCOPE = {
  '50k': ['50,000 LOC, 50 packages (cold)', '50,000 行，50 个包（冷编译）'],
  '50k-incr': ['50,000 LOC, 1-line core body edit', '50,000 行，修改 core 函数体 1 行'],
};
// Median ms, V2 real workloads (1 warmup + 5 runs). Order: C, MoonBit, Zig, Rust, Go, Pion.
const EXEC_LANGS = ['C', 'MoonBit', 'Zig', 'Rust', 'Go', 'Pion'];
const EXEC = [
  ['bytecode_vm', '', [51.79, 56.42, 45.67, 49.52, 42.02, 41.51]],
  ['mt_log_pipeline', ['4 threads', '4 线程'], [39.68, null, 40.63, 40.66, 25.85, 32.73]],
  ['mt_log_pipeline', ['1 thread', '单线程'], [47.38, 72.10, 46.69, 47.34, 35.54, 46.21]],
  ['json_query', '11.6 MB', [47.05, 68.59, 46.94, 41.56, 50.01, 50.52]],
];
// Agent-in-the-loop evaluation: [language, classes caught before running (of 12), machine-applicable edits, median check --json ms].
const AGENT = [['Pion', 12, 12, 10.6], ['Rust', 10, 4, 126.0], ['MoonBit', 10, 0, 75.8], ['Go', 8, 0, 228.6]];

const clamp01 = (v) => Math.max(0, Math.min(1, v));
const fmtMs = (v) => (v < 1000 ? `${v.toFixed(1)} ms` : `${Math.round(v).toLocaleString('en-US')} ms`);
const fmtX = (v, base) => { const r = v / base; return Math.abs(r - 1) < 0.005 ? '1×' : (r < 1 ? `${r.toFixed(2)}×` : (r >= 10 ? `${Math.round(r)}×` : `${r.toFixed(1)}×`)); };

export async function initSite({ sculpture, brandKey }) {
  const root = document.documentElement;
  const qs = new URLSearchParams(location.search);
  const isSnap = qs.has('snap');
  if (isSnap) {
    root.classList.add('snap-mode');
    document.body.classList.add('snap-mode');
  }
  const langHooks = [];
  const themeHooks = [];

  // ── Language (EN default, instant ZH toggle)
  const savedLang = (() => { try { return localStorage.getItem('pi_lang'); } catch { return null; } })();
  let lang = qs.get('lang') || savedLang || 'en';
  if (lang !== 'en' && lang !== 'zh') lang = 'en';
  const applyLang = (next) => {
    lang = next;
    root.lang = lang === 'zh' ? 'zh-CN' : 'en';
    document.querySelectorAll('[data-en][data-zh]').forEach((el) => {
      el.textContent = lang === 'zh' ? el.dataset.zh : el.dataset.en;
    });
    document.querySelectorAll('[data-lang-btn]').forEach((b) => b.classList.toggle('is-on', b.dataset.langBtn === lang));
    try { localStorage.setItem('pi_lang', lang); } catch {}
    langHooks.forEach((fn) => fn());
  };
  applyLang(lang);
  document.querySelectorAll('[data-lang-btn]').forEach((b) => b.addEventListener('click', () => applyLang(b.dataset.langBtn)));

  // ── Theme: auto follows the OS, dark / daylight are explicit. One polarity for the whole page.
  const qsTheme = qs.get('theme');
  const savedTheme = (() => { try { return localStorage.getItem('pi_theme'); } catch { return null; } })();
  const validTheme = (t) => t === 'dark' || t === 'daylight' || t === 'auto';
  let themeMode = validTheme(qsTheme) ? qsTheme : (validTheme(savedTheme) ? savedTheme : 'auto');
  const lightMQ = window.matchMedia ? window.matchMedia('(prefers-color-scheme: light)') : null;
  const resolveLight = (mode) => (mode === 'daylight' ? true : (mode === 'dark' ? false : Boolean(lightMQ && lightMQ.matches)));
  let currentLightUI = resolveLight(themeMode);
  let backdropCtrl = null;
  const themeBtn = document.querySelector('[data-theme-cycle]');
  const themeLabel = () => {
    if (!themeBtn) return;
    const map = lang === 'zh' ? { auto: '主题：跟随系统', dark: '主题：暗场', daylight: '主题：亮场' } : { auto: 'Theme: auto', dark: 'Theme: dark', daylight: 'Theme: light' };
    themeBtn.setAttribute('aria-label', map[themeMode]);
    themeBtn.title = map[themeMode];
  };
  langHooks.push(themeLabel);
  const applyThemeMode = (next, persist) => {
    themeMode = next;
    currentLightUI = resolveLight(themeMode);
    root.dataset.themeMode = themeMode;
    root.classList.toggle('in-light', currentLightUI);
    // Themed screenshots carry no `src` in the markup: only the file for the current polarity is ever fetched.
    document.querySelectorAll('img[data-dark-src][data-light-src]').forEach((img) => {
      const want = currentLightUI ? img.dataset.lightSrc : img.dataset.darkSrc;
      if (img.getAttribute('src') !== want) img.src = want;
    });
    themeLabel();
    if (persist) { try { localStorage.setItem('pi_theme', themeMode); } catch {} }
    if (backdropCtrl) backdropCtrl.setTheme(currentLightUI ? 'daylight' : 'dark');
    themeHooks.forEach((fn) => fn());
  };
  applyThemeMode(themeMode, false);
  if (lightMQ && lightMQ.addEventListener) lightMQ.addEventListener('change', () => { if (themeMode === 'auto') applyThemeMode('auto', false); });
  let themeVt = null;
  let themeAsked = themeMode;
  const reducedMotion = Boolean(window.matchMedia && window.matchMedia('(prefers-reduced-motion: reduce)').matches);
  if (themeBtn) {
    const order = ['auto', 'dark', 'daylight'];
    themeBtn.addEventListener('click', () => {
      // Step from the mode already asked for: a second click inside a running reveal must advance, not repeat.
      const wasLight = resolveLight(themeAsked);
      const next = order[(order.indexOf(themeAsked) + 1) % order.length];
      themeAsked = next;
      // Same polarity (auto -> dark on a dark OS): nothing visible changes, so nothing animates.
      // Otherwise the new polarity opens as a circle from this button (View Transitions API): the DOM and
      // the 3D backdrop change as one image. Without the API, or with reduced motion, it is an instant swap.
      const flips = resolveLight(next) !== wasLight;
      if (!flips || reducedMotion || isSnap || typeof document.startViewTransition !== 'function') { applyThemeMode(next, true); return; }
      const r = themeBtn.getBoundingClientRect();
      const cx = r.left + r.width / 2, cy = r.top + r.height / 2;
      const vw = window.innerWidth, vh = window.innerHeight;
      root.style.setProperty('--vt-x', `${cx.toFixed(1)}px`);
      root.style.setProperty('--vt-y', `${cy.toFixed(1)}px`);
      root.style.setProperty('--vt-r', `${Math.ceil(Math.hypot(Math.max(cx, vw - cx), Math.max(cy, vh - cy)))}px`);
      root.classList.add('is-theme-vt');
      const vt = document.startViewTransition(async () => {
        // Apply the latest request, not the one this click captured: a skipped transition still runs its
        // callback, possibly after a newer click was already applied.
        applyThemeMode(themeAsked, true);
        // Images of the other polarity (plates, themed screenshots) are fetched only now. Hold the reveal until
        // the ones on screen have pixels (600 ms at most), so the circle never opens onto an empty frame.
        const vh = window.innerHeight;
        const pending = Array.from(document.querySelectorAll('.mobile-plate-img, img[data-dark-src][data-light-src]')).filter((img) => {
          if (img.offsetParent === null || (img.complete && img.naturalWidth > 0)) return false;
          const box = img.getBoundingClientRect();
          return box.bottom > 0 && box.top < vh;
        });
        if (pending.length) {
          pending.forEach((img) => { img.loading = 'eager'; });
          await Promise.race([Promise.all(pending.map((img) => img.decode().catch(() => {}))), new Promise((done) => setTimeout(done, 600))]);
        }
      });
      themeVt = vt;
      // A second click before the reveal ends skips this transition: that rejects `ready`, which is expected.
      vt.ready.catch(() => {});
      vt.finished.finally(() => { if (themeVt === vt) { themeVt = null; root.classList.remove('is-theme-vt'); } });
    });
  }

  // ── Copy buttons
  const copyText = async (text) => {
    try {
      if (navigator.clipboard && window.isSecureContext) { await navigator.clipboard.writeText(text); return true; }
    } catch {}
    try {
      const back = document.activeElement;
      const ta = document.createElement('textarea');
      ta.value = text;
      ta.setAttribute('readonly', '');
      ta.style.cssText = 'position:fixed;top:0;left:0;opacity:0';
      document.body.appendChild(ta);
      ta.select();
      const ok = document.execCommand('copy');
      ta.remove();
      if (back && typeof back.focus === 'function') back.focus({ preventScroll: true });
      return ok;
    } catch { return false; }
  };
  // The visible tag swap is decoration (aria-hidden); assistive tech hears it from this status region.
  const copyStatus = document.createElement('div');
  copyStatus.className = 'sr-only';
  copyStatus.setAttribute('role', 'status');
  document.body.appendChild(copyStatus);
  document.querySelectorAll('[data-copy]').forEach((btn) => {
    let timer = 0;
    btn.addEventListener('click', async () => {
      // Only say "Copied" when something reached the clipboard.
      if (!(await copyText(btn.dataset.copy))) return;
      btn.classList.add('is-copied');
      copyStatus.textContent = lang === 'zh' ? '已复制' : 'Copied';
      clearTimeout(timer);
      timer = setTimeout(() => { btn.classList.remove('is-copied'); copyStatus.textContent = ''; }, 1400);
    });
  });

  // ── Segmented controls: one selection pill that slides between segments (never two pills cross-fading).
  // A clipped overlay repeats the labels in the selected colours, so text inverts exactly where the pill is.
  const segs = [];
  const measureSeg = (seg) => {
    const on = seg.el.querySelector(':scope > .is-on');
    if (!on) return;
    // Fractional boxes: offsetLeft/offsetWidth round each side on its own and leave the pill a pixel off.
    const box = seg.el.getBoundingClientRect();
    const r = on.getBoundingClientRect();
    seg.el.style.setProperty('--seg-l', `${(r.left - box.left).toFixed(2)}px`);
    seg.el.style.setProperty('--seg-r', `${(box.right - r.right).toFixed(2)}px`);
  };
  const syncSegs = () => segs.forEach(measureSeg);
  document.querySelectorAll('.seg').forEach((el) => {
    const items = Array.from(el.children);
    const hi = document.createElement('div');
    hi.className = 'seg-hi';
    hi.setAttribute('aria-hidden', 'true');
    for (const it of items) {
      const sp = document.createElement('span');
      sp.textContent = it.textContent;
      if (it.dataset.en && it.dataset.zh) { sp.dataset.en = it.dataset.en; sp.dataset.zh = it.dataset.zh; }
      hi.appendChild(sp);
    }
    el.appendChild(hi);
    const seg = { el };
    segs.push(seg);
    measureSeg(seg);
    el.classList.add('has-thumb');
    new MutationObserver(() => measureSeg(seg)).observe(el, { subtree: true, attributes: true, attributeFilter: ['class'] });
    if ('ResizeObserver' in window) new ResizeObserver(() => measureSeg(seg)).observe(el);
  });
  langHooks.push(syncSegs);
  if (document.fonts && document.fonts.ready) document.fonts.ready.then(syncSegs);
  // The first placement is a fact, not an event: arm the slide only after it has been painted.
  requestAnimationFrame(() => requestAnimationFrame(() => segs.forEach((seg) => seg.el.classList.add('is-armed'))));

  const onceVisible = (el, fn, threshold = 0.35) => {
    if (!el) return;
    if (isSnap || !('IntersectionObserver' in window)) { fn(); return; }
    const io = new IntersectionObserver((es) => { if (es.some((e) => e.isIntersecting)) { io.disconnect(); fn(); } }, { threshold });
    io.observe(el);
  };
  const whileVisible = (el, onChange) => {
    if (!el || !('IntersectionObserver' in window)) { onChange(true); return; }
    new IntersectionObserver((es) => onChange(es[es.length - 1].isIntersecting), { threshold: 0.2 }).observe(el);
  };

  // ── Pion 01: compiler race, true linear scale, real wall times
  const raceRoot = document.getElementById('compiler-race');
  if (raceRoot) {
    const body = raceRoot.querySelector('.race-body');
    const clockEl = raceRoot.querySelector('[data-race-clock]');
    const scopeEl = raceRoot.querySelector('[data-race-scope]');
    const tabs = raceRoot.querySelectorAll('[data-race-mode]');
    let key = '50k';
    let raf = 0;
    const syncScope = () => {
      if (!scopeEl) return;
      const pair = RACE_SCOPE[key] || RACE_SCOPE['50k'];
      scopeEl.dataset.en = pair[0];
      scopeEl.dataset.zh = pair[1];
      scopeEl.textContent = lang === 'zh' ? pair[1] : pair[0];
    };
    langHooks.push(syncScope);
    const niceStep = (max) => { const raw = max / 4.2; const p = 10 ** Math.floor(Math.log10(raw)); const m = raw / p; return (m < 1.5 ? 1 : m < 3.5 ? 2 : m < 7.5 ? 5 : 10) * p; };
    const build = () => {
      syncScope();
      const rows = RACE[key];
      const pionRow = rows.find((r) => r[0] === 'Pion') || rows[0];
      const base = pionRow[2];
      const max = rows[rows.length - 1][2];
      const step = niceStep(max);
      let ticks = '';
      for (let v = 0; v <= max; v += step) {
        ticks += `<i class="race-tick" style="left:${(v / max * 100).toFixed(2)}%"><span>${max >= 10000 ? `${v / 1000} s` : `${v} ms`}</span></i>`;
      }
      body.innerHTML = rows.map(([n, tool, v]) => `<div class="lane${n === 'Pion' ? ' is-pion' : ''}">
          <span class="lane-name"><strong>${n}</strong>${tool ? `<em>${tool}</em>` : ''}</span>
          <div class="lane-track"><div class="lane-fill"></div></div>
          <span class="lane-val mono num"><span class="lane-ms">${fmtMs(v)}</span><span class="lane-x">${fmtX(v, base)}</span></span>
        </div>`).join('') +
        `<div class="race-axis"></div><div class="race-overlay">${ticks}<i class="race-mark" style="left:${(base / max * 100).toFixed(2)}%"><span>${fmtMs(base)}</span></i></div>`;
      return { rows, base, max };
    };
    const paint = (state, sim, final) => {
      const lanes = body.querySelectorAll('.lane');
      state.rows.forEach(([, , v], i) => {
        const done = sim >= v;
        lanes[i].querySelector('.lane-fill').style.width = `${(Math.min(sim, v) / state.max * 100).toFixed(2)}%`;
        lanes[i].classList.toggle('is-done', done);
        lanes[i].querySelector('.lane-ms').textContent = done ? fmtMs(v) : fmtMs(sim);
      });
      body.querySelector('.race-mark').classList.toggle('is-on', sim >= state.base);
      if (clockEl) {
        clockEl.textContent = final || sim <= 0 ? '' : `t = ${Math.round(sim).toLocaleString('en-US')} ms`;
        clockEl.classList.toggle('is-live', !final && sim > 0);
      }
    };
    const run = (animate) => {
      cancelAnimationFrame(raf);
      const state = build();
      if (!animate || isSnap) { paint(state, state.max, true); return; }
      // Slow-motion opening so the sub-second finishes are visible, then real fast-forward. The clock always shows true simulated ms.
      const msA = Math.min(state.max, state.base * 4.6);
      const tA = 1500, tB = 1900;
      const t0 = performance.now();
      const tick = (now) => {
        const t = now - t0;
        let sim;
        if (t <= tA) sim = (t / tA) * msA;
        else { const u = clamp01((t - tA) / tB); sim = msA + (state.max - msA) * (u * u * (3 - 2 * u)); }
        paint(state, sim, false);
        if (t < tA + tB) raf = requestAnimationFrame(tick); else paint(state, state.max, true);
      };
      raf = requestAnimationFrame(tick);
    };
    tabs.forEach((b) => b.addEventListener('click', () => {
      key = b.dataset.raceMode;
      tabs.forEach((x) => x.classList.toggle('is-on', x === b));
      run(true);
    }));
    const replay = raceRoot.querySelector('[data-race-run]');
    if (replay) replay.addEventListener('click', () => run(true));
    run(false);
    if (!isSnap) { const pionRow = RACE[key].find((r) => r[0] === 'Pion') || RACE[key][0]; paint({ rows: RACE[key], base: pionRow[2], max: RACE[key][RACE[key].length - 1][2] }, 0, false); onceVisible(raceRoot, () => run(true), 0.3); }
  }

  // ── Pion 04: execution dot plot (every language, every workload, including the ones Pion loses)
  const dp = document.getElementById('exec-plot');
  if (dp) {
    const lo = 22, hi = 74;
    const x = (v) => `${((v - lo) / (hi - lo) * 100).toFixed(2)}%`;
    dp.innerHTML = EXEC.map(([name, sub, vals]) => {
      const pion = vals[5];
      let bi = 0;
      vals.forEach((v, i) => { if (v != null && v < vals[bi]) bi = i; });
      const dots = vals.map((v, i) => (v == null ? '' : `<i class="dp-dot${i === 5 ? ' is-pion' : ''}" style="--x:${x(v)};--i:${i}" title="${EXEC_LANGS[i]} ${v.toFixed(2)} ms"></i>`)).join('');
      const bestText = `${EXEC_LANGS[bi]} ${vals[bi].toFixed(2)}`;
      const pionText = `Pion ${pion.toFixed(2)}`;
      const best = bi === 5 ? '' : `<span class="dp-tag is-best" style="--x:${x(vals[bi])};--n:${bestText.length}">${bestText}</span>`;
      const note = Array.isArray(sub) ? `<small data-en="${sub[0]}" data-zh="${sub[1]}">${lang === 'zh' ? sub[1] : sub[0]}</small>` : (sub ? `<small>${sub}</small>` : '');
      return `<div class="dp-row"><div class="dp-name mono">${name}${note}</div>
        <div class="dp-axis">${dots}<span class="dp-tag is-pion" style="--x:${x(pion)};--n:${pionText.length}">${pionText}</span>${best}</div></div>`;
    }).join('') + `<div class="dp-scale"><span></span><div class="dp-scale-in">${[25, 35, 45, 55, 65].map((v) => `<span style="--x:${x(v)}">${v}</span>`).join('')}</div></div>`;
  }

  // ── Pion 05: agent matrix (12 error classes per language)
  const mx = document.getElementById('agent-matrix');
  if (mx) {
    mx.innerHTML = AGENT.map(([n, caught, fix, ms]) => {
      let cells = '';
      for (let i = 0; i < 12; i++) cells += `<i class="mx-cell${i < fix ? ' is-fix' : (i < caught ? ' is-caught' : '')}" style="--i:${i}"></i>`;
      return `<div class="mx-row${n === 'Pion' ? ' is-pion' : ''}"><span>${n}</span><div class="mx-cells">${cells}</div><span class="mx-ms mono num">${ms.toFixed(1)} ms</span></div>`;
    }).join('');
  }

  // ── Marquees & decorative loops: pause completely whenever offscreen (0% idle CPU/GPU)
  if (!isSnap) {
    document.querySelectorAll('.cas-svg, .frames-strip').forEach((el) => {
      whileVisible(el, (v) => el.classList.toggle('is-live', v));
    });
  }

  // ── Scroll-triggered reveals
  const reveals = Array.from(document.querySelectorAll('.reveal'));
  if (isSnap || !('IntersectionObserver' in window)) {
    reveals.forEach((el) => el.classList.add('is-in'));
  } else {
    const io = new IntersectionObserver((entries) => {
      for (const e of entries) if (e.isIntersecting) { e.target.classList.add('is-in'); io.unobserve(e.target); }
    }, { rootMargin: '0px 0px -8% 0px', threshold: 0.06 });
    reveals.forEach((el) => io.observe(el));
  }

  // ── Primary nav: mark the section under the reading line (sections without a nav entry mark nothing)
  const spyLinks = new Map();
  document.querySelectorAll('.nav-links a[href^="#"]').forEach((a) => {
    const sec = document.getElementById(a.getAttribute('href').slice(1));
    if (sec) spyLinks.set(sec, a);
  });
  if (spyLinks.size && 'IntersectionObserver' in window && !isSnap) {
    const stops = Array.from(document.querySelectorAll('main > section, .mid > section'));
    const live = new Set();
    const spy = new IntersectionObserver((es) => {
      for (const e of es) { if (e.isIntersecting) live.add(e.target); else live.delete(e.target); }
      let cur = null;
      for (const sec of stops) if (live.has(sec)) cur = sec;
      spyLinks.forEach((a, sec) => {
        const on = sec === cur;
        a.classList.toggle('is-current', on);
        if (on) a.setAttribute('aria-current', 'location'); else a.removeAttribute('aria-current');
      });
    }, { rootMargin: '-42% 0px -57% 0px' });
    stops.forEach((sec) => spy.observe(sec));
  }

  // ── Scroll choreography (rAF-coalesced, zero layout reads during scroll)
  const heroEl = document.getElementById('top');
  const progressEl = document.querySelector('.topbar-progress');
  let lastY = -1, scrollRaf = 0, cachedMaxS = 1;
  const refreshDocH = () => { cachedMaxS = Math.max(1, root.scrollHeight - (window.innerHeight || 900)); };
  const updateScrollChoreo = () => {
    scrollRaf = 0;
    const sy = window.scrollY;
    if (Math.abs(sy - lastY) < 0.5) return;
    lastY = sy;
    const vh = window.innerHeight || 900;
    root.classList.toggle('is-scrolled', sy > 24);
    if (progressEl) progressEl.style.setProperty('--scroll-p', clamp01(sy / cachedMaxS).toFixed(4));
    if (heroEl && sy < vh * 1.2) heroEl.style.setProperty('--hero-p', clamp01(sy / (vh * 0.9)).toFixed(3));
  };
  const scheduleScroll = () => { if (!scrollRaf) scrollRaf = requestAnimationFrame(updateScrollChoreo); };
  window.addEventListener('scroll', scheduleScroll, { passive: true });
  window.addEventListener('resize', () => { refreshDocH(); lastY = -1; scheduleScroll(); }, { passive: true });
  refreshDocH();
  updateScrollChoreo();

  // ── Backdrop. Phones and narrow windows show the pre-rendered studio plates and never download the WebGL
  // sculpture module; everything else mounts the live 3D backdrop (locked v18 obsidian sculpture + v24 lensing).
  // The inline boot script in <head> already made this choice before first paint; the same test runs here
  // only when that script did not.
  const bootChoice = root.dataset.backdrop;
  const coarse = Boolean(window.matchMedia && window.matchMedia('(pointer: coarse)').matches) || /Android|iPhone|iPad|iPod|Mobile/i.test(navigator.userAgent);
  const usePlates = bootChoice ? bootChoice === 'plates' : (qs.get('plate') !== '1' && (coarse || window.innerWidth <= 900));
  const canvas = document.getElementById('bg-canvas');
  const mountWebgl = async () => {
    if (!canvas) return;
    const { mountSculptureBackdrop } = await import('./sculpture-hero.mjs');
    const mountedLight = currentLightUI;
    const ctrl = await mountSculptureBackdrop({
      canvas,
      sculpture,
      wasmUrl: './assets/brand_rt.wasm',
      initialTheme: mountedLight ? 'daylight' : 'dark',
      onScrollFrame: () => updateScrollChoreo(),
      onReady: ({ firstFrameMs, sizeKB, wasmActive, mode }) => { window.__siteReady = { brandKey, firstFrameMs, sizeKB, wasmActive, mode }; },
    });
    backdropCtrl = ctrl;
    // The theme may have been switched while the module and its Wasm were still loading.
    if (currentLightUI !== mountedLight) ctrl.setTheme(currentLightUI ? 'daylight' : 'dark');
  };
  if (usePlates) {
    const t0 = performance.now();
    root.classList.add('is-mobile-plates');
    const plateEls = Array.from(document.querySelectorAll('.mobile-plate-img'));
    let scheduled = false;
    const drift = () => {
      scheduled = false;
      if (reducedMotion) return;
      const vh = window.innerHeight || 844;
      for (const img of plateEls) {
        const r = img.parentElement.getBoundingClientRect();
        const p = Math.max(-1, Math.min(1, (r.top + r.height * 0.5 - vh * 0.5) / vh));
        img.style.transform = `translate3d(0, ${(p * -14).toFixed(1)}px, 0) scale(${(1.03 - Math.abs(p) * 0.03).toFixed(3)})`;
      }
    };
    const scheduleDrift = () => { if (!scheduled) { scheduled = true; requestAnimationFrame(drift); } };
    window.addEventListener('scroll', scheduleDrift, { passive: true });
    window.addEventListener('resize', scheduleDrift, { passive: true });
    drift();
    // A plate that was display:none has no box until its polarity is shown: place it when the theme changes.
    backdropCtrl = { setTheme() { drift(); } };
    window.__siteReady = { brandKey, firstFrameMs: Math.round(performance.now() - t0), sizeKB: '0.0', wasmActive: false, mode: 'mobile-plates' };
    // A desktop window that merely started narrow: once it is widened past the breakpoint the plates give way
    // to the live backdrop (their <picture> sources go blank there), instead of leaving the hero empty.
    if (!coarse) {
      const widen = () => {
        if (window.innerWidth <= 900) return;
        window.removeEventListener('resize', widen);
        window.removeEventListener('scroll', scheduleDrift);
        window.removeEventListener('resize', scheduleDrift);
        root.classList.remove('is-mobile-plates');
        root.dataset.backdrop = 'webgl';
        mountWebgl();
      };
      window.addEventListener('resize', widen, { passive: true });
    }
  } else {
    await mountWebgl();
  }
}
