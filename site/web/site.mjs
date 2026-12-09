import { mountSculptureBackdrop } from './sculpture-hero.mjs';

// Every number below is a measured result from the public benchmark suite
// (AFK-surf/pion compile 1b03e9d / exec PR #556 over f3021bd, Apple M5 Max 18-core, 2026-12-09). Nothing is synthesised.
const RACE = {
  '50k': [
    ['Go', 'go build (warm stdlib)', 496.2],
    ['Pion', 'pionc build --release', 509.8],
    ['C', 'clang -O2, make -j18', 768.0],
    ['Rust', 'cargo build --release', 1553.5],
    ['MoonBit', 'moon build --release', 12259.0],
    ['Zig', 'zig -OReleaseFast', 16440.7],
  ],
  '50k-incr': [
    ['Pion', 'pionc build --release', 196.8],
    ['C', 'clang -O2, make -j18', 340.0],
    ['Go', 'go build', 428.6],
    ['Rust', 'cargo build --release', 607.7],
    ['MoonBit', 'moon build --release', 13107.6],
    ['Zig', 'zig -OReleaseFast', 16273.5],
  ],
};
const RACE_SCOPE = {
  '50k': ['50,000 LOC, 50 packages (cold)', '50,000 行，50 个包（冷编译）'],
  '50k-incr': ['50,000 LOC, 1-line core body edit', '50,000 行，修改 core 函数体 1 行'],
};
// Median ms, V2 real workloads (1 warmup + 5 runs). Order: C, MoonBit, Zig, Rust, Go, Pion.
const EXEC_LANGS = ['C', 'MoonBit', 'Zig', 'Rust', 'Go', 'Pion'];
const EXEC = [
  ['bytecode_vm', '', [50.80, 55.73, 44.57, 49.02, 40.85, 41.32]],
  ['mt_log_pipeline', ['4 threads', '4 线程'], [37.92, null, 37.49, 38.63, 24.82, 32.19]],
  ['mt_log_pipeline', ['1 thread', '单线程'], [43.85, 71.71, 43.74, 44.63, 34.81, 44.03]],
  ['json_query', '11.6 MB', [46.68, 67.50, 45.63, 39.56, 48.54, 48.02]],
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
  if (themeBtn) {
    const order = ['auto', 'dark', 'daylight'];
    themeBtn.addEventListener('click', () => applyThemeMode(order[(order.indexOf(themeMode) + 1) % order.length], true));
  }

  // ── Copy buttons
  document.querySelectorAll('[data-copy]').forEach((btn) => {
    btn.addEventListener('click', async () => {
      try { await navigator.clipboard.writeText(btn.dataset.copy); } catch {}
      const tag = btn.querySelector('.copy-tag');
      if (!tag) return;
      tag.textContent = lang === 'zh' ? '已复制' : 'Copied';
      setTimeout(() => { tag.textContent = lang === 'zh' ? tag.dataset.zh : tag.dataset.en; }, 1400);
    });
  });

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
      const best = bi === 5 ? '' : `<span class="dp-tag is-best" style="--x:${x(vals[bi])}">${EXEC_LANGS[bi]} ${vals[bi].toFixed(2)}</span>`;
      const note = Array.isArray(sub) ? `<small data-en="${sub[0]}" data-zh="${sub[1]}">${lang === 'zh' ? sub[1] : sub[0]}</small>` : (sub ? `<small>${sub}</small>` : '');
      return `<div class="dp-row"><div class="dp-name mono">${name}${note}</div>
        <div class="dp-axis">${dots}<span class="dp-tag is-pion" style="--x:${x(pion)}">Pion ${pion.toFixed(2)}</span>${best}</div></div>`;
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

  // ── Persistent 3D backdrop (locked v18 obsidian sculpture + v24 lensing)
  const canvas = document.getElementById('bg-canvas');
  if (canvas) {
    backdropCtrl = await mountSculptureBackdrop({
      canvas,
      sculpture,
      wasmUrl: './assets/brand_rt.wasm',
      initialTheme: currentLightUI ? 'daylight' : 'dark',
      onScrollFrame: () => updateScrollChoreo(),
      onReady: ({ firstFrameMs, sizeKB, wasmActive, mode }) => { window.__siteReady = { brandKey, firstFrameMs, sizeKB, wasmActive, mode }; },
    });
  }
}
