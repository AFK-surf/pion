// The measured numbers live in the page (the build-data block, the five-checkout build table and
// benchmarks/agent_eval/results.json) and are written into it at build time (site/src); the sections
// that replay them load their own scripts (at-work.mjs, sections.mjs) when they come near.
const clamp01 = (v) => Math.max(0, Math.min(1, v));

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
    document.querySelectorAll('[data-title-en][data-title-zh]').forEach((el) => {
      el.title = lang === 'zh' ? el.dataset.titleZh : el.dataset.titleEn;
      if (el.hasAttribute('aria-label')) el.setAttribute('aria-label', el.title);
    });
    // Screenshots with an English and a Chinese interface follow the page language.
    document.querySelectorAll('img[data-en-src][data-zh-src]').forEach((img) => {
      const want = lang === 'zh' ? img.dataset.zhSrc : img.dataset.enSrc;
      if (img.getAttribute('src') !== want) img.src = want;
    });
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
      // Otherwise the new polarity blooms from this button (View Transitions API): the DOM and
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
        // the ones on screen have pixels (600 ms at most), so the front never opens onto an empty frame.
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
  // [data-copy-say] copies the paragraph shown in the current language, as plain text.
  const sayText = (box) => {
    const p = box.querySelector(`.say-text[lang="${lang === 'zh' ? 'zh-CN' : 'en'}"]`);
    return p ? p.textContent.replace(/\s+/g, ' ').trim() : '';
  };
  document.querySelectorAll('[data-copy], [data-copy-say]').forEach((btn) => {
    let timer = 0;
    btn.addEventListener('click', async (ev) => {
      // A link inside the block is followed, not copied.
      if (ev.target.closest('a')) return;
      // A drag-select inside a multi-line block is the reader copying part of it by hand.
      if (btn.classList.contains('is-multi') && !ev.target.closest('.copy-tag') && String(window.getSelection() || '').length) return;
      // Only say "Copied" when something reached the clipboard.
      if (!(await copyText(btn.hasAttribute('data-copy-say') ? sayText(btn) : btn.dataset.copy))) return;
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

  // ── Compile speed and binary size: written into the page in their end state; the script replays the
  // terminal sessions in the page's language as each section comes near.
  const csCards = ['ba', 'cs-race', 'cs-size', 'rt-line'].map((id) => document.getElementById(id)).filter(Boolean);
  if (csCards.length) {
    const loadSections = () => import('./sections.mjs').then((m) => m.initSections({ getLang: () => lang, langHooks, still: isSnap || reducedMotion }));
    if (isSnap || !('IntersectionObserver' in window)) loadSections();
    else {
      const io = new IntersectionObserver((es) => { if (es.some((e) => e.isIntersecting)) { io.disconnect(); loadSections(); } }, { rootMargin: '200px 0px' });
      csCards.forEach((c) => io.observe(c));
    }
  }

  // ── At work: the generator wrote Pion's end state into the page; the scene script loads as the section
  // comes near, redraws the window in the page's language and plays it (the end state at once when motion is reduced).
  const awWin = document.getElementById('aw');
  if (awWin) {
    const loadAtWork = () => import('./at-work.mjs').then((m) => m.initAtWork({ getLang: () => lang, langHooks, still: isSnap || reducedMotion }));
    if (isSnap || !('IntersectionObserver' in window)) loadAtWork();
    else {
      const io = new IntersectionObserver((es) => { if (es.some((e) => e.isIntersecting)) { io.disconnect(); loadAtWork(); } }, { rootMargin: '200px 0px' });
      io.observe(awWin);
    }
  }

  // The hero's 0 MB links to the build table (#cas), folded inside the at-work scene: open what folds it
  // (for browsers that do not open <details> for a fragment themselves).
  const openCas = () => {
    const t = location.hash === '#cas' && document.getElementById('cas');
    if (!t) return;
    let shut = false;
    for (let d = t.parentElement; d; d = d.parentElement) if (d.tagName === 'DETAILS' && !d.open) { d.open = true; shut = true; }
    if (shut) t.scrollIntoView();
  };
  window.addEventListener('hashchange', openCas);
  openCas();

  // ── The fix example plays once, when its line and the status under it are in view below the top bar
  // (the task and the word are simply there meanwhile), and again from its button. On a screen too short
  // to hold them it is simply at its end. The waiting state is armed here,
  // so a page whose script never got this far shows the end state too.
  const fixEx = document.querySelector('.awx');
  if (fixEx) {
    const pair = fixEx.querySelector('.awx-pair');
    const bar = document.querySelector('.topbar');
    const barH = () => (bar ? Math.ceil(bar.getBoundingClientRect().height) : 0);
    const fits = () => pair.getBoundingClientRect().height <= innerHeight - barH();
    if (isSnap || reducedMotion || !pair || !('IntersectionObserver' in window) || !fits()) fixEx.classList.add('is-play');
    else {
      // Only the status on screen is read out: the mistake while it waits, the passed check once it plays.
      const say = (passed) => { fixEx.querySelector('.awx-bad').setAttribute('aria-hidden', String(passed)); fixEx.querySelector('.awx-ok').setAttribute('aria-hidden', String(!passed)); };
      fixEx.classList.add('is-armed');
      say(false);
      // While it waits, a new window size or top bar re-aims the observer; no longer fitting, it just shows.
      let io = null, ro = null;
      const done = () => { if (io) io.disconnect(); if (ro) ro.disconnect(); removeEventListener('resize', aim); fixEx.classList.add('is-play'); say(true); };
      function aim() {
        if (io) io.disconnect();
        if (!fits()) { fixEx.classList.remove('is-armed'); done(); return; } // no room: the end, at once
        io = new IntersectionObserver((es) => { if (es.some((e) => e.isIntersecting && e.intersectionRatio >= 0.99)) done(); }, { rootMargin: `-${barH()}px 0px 0px 0px`, threshold: 0.99 });
        io.observe(pair);
      }
      // Play it again: back to the start for one frame, then the same run.
      const again = fixEx.querySelector('.awx-again');
      if (again) again.addEventListener('click', () => { fixEx.classList.remove('is-play'); void fixEx.offsetWidth; done(); });
      addEventListener('resize', aim);
      if (bar && 'ResizeObserver' in window) { let first = true; ro = new ResizeObserver(() => { if (first) { first = false; return; } aim(); }); ro.observe(bar); }
      aim();
    }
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
      wasmUrl: './assets/brand_rt.wasm?v=__BRAND_RT_VERSION__',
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
