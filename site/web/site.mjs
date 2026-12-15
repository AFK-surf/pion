import { mountHeroSculpture } from './sculpture-hero.mjs?v=__ASSETS_VER__';
import { plan } from './at-work-scene.mjs?v=__ASSETS_VER__';

const $ = (s, r = document) => r.querySelector(s);
const $$ = (s, r = document) => Array.from(r.querySelectorAll(s));

const WASM_URL = './assets/brand_rt.wasm?v=__BRAND_RT_VERSION__';

function readJsonBlock(id) {
  const el = document.getElementById(id);
  if (!el) return null;
  try { return JSON.parse(el.textContent || ''); } catch { return null; }
}

function fmtBuildMs(ms) {
  return ms >= 1000 ? `${(ms / 1000).toFixed(2)} s` : `${Math.round(ms)} ms`;
}

export function initSite() {
  const awData = readJsonBlock('aw-data');
  const wtData = readJsonBlock('wt-data');
  let currentLang = 'en';
  let heroCtrl = null;
  let manualVoidOverride = null;
  let currentVoidProgress = 0;
  let arTime = 0;
  let arInView = false;
  let arHasAutoStarted = false;
  let arManualHold = false;
  let arRafId = 0;
  let arLastFrameMs = 0;
  let arModel = null;
  let arDom = null;
  const reducedMotionMQ = window.matchMedia ? window.matchMedia('(prefers-reduced-motion: reduce)') : null;
  const isReducedMotion = () => !!(reducedMotionMQ && reducedMotionMQ.matches);

  // ── Bilingual EN / ZH Switcher ──────────────────────────────────────────
  function setLanguage(lang, persist = true) {
    currentLang = lang === 'zh' ? 'zh' : 'en';
    document.documentElement.lang = currentLang === 'zh' ? 'zh-CN' : 'en';
    document.documentElement.dataset.lang = currentLang;
    if (persist) {
      try { localStorage.setItem('pi_lang', currentLang); } catch {}
    }

    for (const el of $$('[data-en]')) {
      el.textContent = currentLang === 'zh' ? el.dataset.zh : el.dataset.en;
    }
    for (const el of $$('[data-aria-en]')) {
      el.setAttribute('aria-label', currentLang === 'zh' ? el.dataset.ariaZh : el.dataset.ariaEn);
    }
    for (const img of $$('img[data-src-en]')) {
      img.src = currentLang === 'zh' ? img.dataset.srcZh : img.dataset.srcEn;
    }
    for (const v of $$('video[data-poster-en]')) {
      v.dataset.poster = currentLang === 'zh' ? v.dataset.posterZh : v.dataset.posterEn;
      if (v.getAttribute('poster')) v.poster = v.dataset.poster;
    }
    for (const btn of $$('[data-lang-btn]')) {
      btn.classList.toggle('is-on', btn.dataset.langBtn === currentLang);
    }
    mountAgentRuntime();
    renderWorktrees(wtStep);
  }

  for (const btn of $$('[data-lang-btn]')) {
    btn.addEventListener('click', () => setLanguage(btn.dataset.langBtn, true));
  }

  // ── Hero Black Hole Singularity Transition ──────────────────────────────
  function applyHeroVoidState(v, snap = false) {
    currentVoidProgress = Math.max(0, Math.min(1, v));
    if (heroCtrl) heroCtrl.setVoidTarget(currentVoidProgress, snap);

    const hideLight = currentVoidProgress > 0.34;
    const showDark = currentVoidProgress > 0.68;
    $('#hero-light-layer').classList.toggle('is-hidden', hideLight);
    $('#hero-dark-layer').classList.toggle('is-visible', showDark);
    $('#hero-dark-layer').setAttribute('aria-hidden', String(!showDark));
    $('#hero-bottom').dataset.theme = currentVoidProgress > 0.48 ? 'dark' : 'light';
    // The hero's own ground under the canvas (and under the no-WebGL fallback) follows it too.
    $('#hero-sticky').dataset.theme = currentVoidProgress > 0.48 ? 'dark' : 'light';
  }

  // How far the hero has scrolled, and the void progress that position means.
  function readHeroVoid() {
    const heroStage = $('#hero-stage');
    const rect = heroStage.getBoundingClientRect();
    const scrollable = Math.max(1, heroStage.offsetHeight - window.innerHeight);
    const heroProgress = Math.max(0, Math.min(1, -rect.top / scrollable));
    return { rect, heroProgress, voidP: Math.max(0, Math.min(1, (heroProgress - 0.22) / 0.48)) };
  }

  // snap: jump to the void state of the current position (page open, scroll restored) instead of easing.
  function syncScrollState(snap = false) {
    const { rect, voidP } = readHeroVoid();

    if (heroCtrl) heroCtrl.setPaused(rect.bottom < -40);
    if (manualVoidOverride === null) {
      applyHeroVoidState(voidP, snap === true);
    }

    const nav = $('#site-nav');
    const wfRect = $('#workflow').getBoundingClientRect();
    const toolRect = $('#tooling').getBoundingClientRect();
    const speedRect = $('#speed').getBoundingClientRect();
    const swRect = $('#software').getBoundingClientRect();
    let navDark = false;
    if (rect.bottom > 60) navDark = currentVoidProgress > 0.48;
    else if (wfRect.bottom > 60) navDark = true;
    else if (toolRect.bottom > 60) navDark = false;
    else if (speedRect.bottom > 60) navDark = true;
    else if (swRect.bottom > 60) navDark = false;
    nav.dataset.theme = navDark ? 'dark' : 'light';
  }

  // A scroll during the daylight entry, or the browser restoring a scrolled page late (reload,
  // back/forward, #section link), puts the page in deep space: end the entry and jump there.
  const bootMs = performance.now();
  function onScroll() {
    const d = document.documentElement;
    const inEntry = d.classList.contains('is-warp-transit') || d.classList.contains('is-warp-landed');
    const restoring = !!window.__heroSkipWarp && performance.now() - bootMs < 3000;
    if ((inEntry || restoring) && (readHeroVoid().voidP > 0.08 || window.scrollY > 60)) {
      if (inEntry) settleWarpNow();
      syncScrollState(true);
      return;
    }
    syncScrollState();
  }
  window.addEventListener('scroll', onScroll, { passive: true });
  window.addEventListener('resize', () => syncScrollState(), { passive: true });

  $('#btn-explore').addEventListener('click', () => {
    if (currentVoidProgress < 0.5) {
      const heroStage = $('#hero-stage');
      const targetY = heroStage.offsetTop + (heroStage.offsetHeight - window.innerHeight) * 0.85;
      window.scrollTo({ top: targetY, behavior: 'smooth' });
    } else {
      $('#workflow').scrollIntoView({ behavior: 'smooth' });
    }
  });

  const heroCanvas = $('#hero-canvas');

  // ── Section 01: Parallel worktrees against one global CAS (#wt-data) ─────
  const wtWindow = $('#wf-window');
  const wtPanel = $('#wt-panel');
  let wtStep = 'wt5';
  const gb = (bytes) => `${(bytes / 1e9).toFixed(2)} GB`;
  const mb1 = (bytes) => `${(bytes / 1e6).toFixed(1)} MB`;
  const wtBytes = (c) => c.in_tree + c.shared;
  const wtS = (key, c) => (key === 'pion' ? `${c.s.toFixed(2)} s` : `${c.s.toFixed(1)} s`);
  const wtB = (key, c) => (key === 'pion' ? mb1(wtBytes(c)) : gb(wtBytes(c)));
  const pad2 = (n) => String(n).padStart(2, '0');

  function renderWorktrees(step) {
    if (!wtData || !wtPanel) return;
    wtStep = ['wt5', 'wt10', 'lock'].includes(step) ? step : 'wt5';
    const zh = currentLang === 'zh';
    const dirs = wtStep === 'wt5' ? 5 : 10;
    const row = wtData.dirs[String(dirs)];
    const pion = row.pion, cargo = row.cargo, shared = row.shared;
    const libs = wtData.libraries;
    const pionS = wtS('pion', pion);
    const inTree = gb(pion.in_tree);

    if (wtStep === 'lock') {
      $('#wf-win-title').textContent = zh
        ? `全局 CAS 对比共享 CARGO_TARGET_DIR / ${dirs} 工作区`
        : `global CAS vs one CARGO_TARGET_DIR / ${dirs} worktrees`;
    } else {
      $('#wf-win-title').textContent = zh
        ? `pionc test --no-run / ${libs} 个开源库 × ${dirs} 工作区`
        : `pionc test --no-run / ${libs} libraries × ${dirs} worktrees`;
    }
    $('#wf-win-time').textContent = zh ? `${pionS} / 源码树 ${inTree}` : `${pionS} / ${inTree} in-tree`;
    $('#wt-metric').textContent = pionS;
    const vs = wtStep === 'lock' ? shared : cargo;
    const x = (vs.s / pion.s).toFixed(1);
    $('#wt-sub').textContent = wtStep === 'lock'
      ? (zh ? `比共享 TARGET_DIR 快 ${x} 倍` : `${x}× faster than one shared TARGET_DIR`)
      : (zh ? `比 Cargo 快 ${x} 倍` : `${x}× faster than Cargo`);
    $('#wt-intree').textContent = inTree;
    $('#wt-cas').textContent = mb1(pion.shared);

    const lanes = $('#wt-lanes');
    lanes.dataset.layout = wtStep;
    if (wtStep === 'lock') {
      const cells = (cls) => Array.from({ length: dirs }, (_, i) => `<i class="${cls(i)}" style="--d:${i * 45}ms"></i>`).join('');
      lanes.innerHTML = `
        <div class="lk-group is-pion">
          <div class="lk-head mono"><span>${zh ? 'Pion / 全局 CAS' : 'Pion / global CAS'}</span><b>${zh ? `${dirs} 路并行 / 无锁` : `${dirs} building / lock-free`}</b></div>
          <div class="lk-cells">${cells(() => 'is-ok')}</div>
        </div>
        <div class="lk-group is-cargo">
          <div class="lk-head mono"><span>${zh ? 'Cargo / 共享 CARGO_TARGET_DIR' : 'Cargo / shared CARGO_TARGET_DIR'}</span><b>${zh ? `1 路构建 / ${dirs - 1} 路等锁` : `1 building / ${dirs - 1} waiting for lock`}</b></div>
          <div class="lk-cells">${cells((i) => (i === 0 ? 'is-run' : 'is-wait'))}</div>
        </div>`;
    } else {
      const per = gb(pion.in_tree / dirs);
      lanes.innerHTML = Array.from({ length: dirs }, (_, i) => (
        `<div class="wt-lane"><span class="mono wt-id">wt-${pad2(i + 1)}</span><span class="wt-track"><i style="--d:${i * 40}ms"></i></span><span class="mono wt-val">${per}</span></div>`
      )).join('');
    }

    const keys = ['pion', 'shared', 'cargo'];
    const maxS = Math.max(...keys.map((k) => row[k].s));
    const maxB = Math.max(...keys.map((k) => wtBytes(row[k])));
    const pct = (v, m) => Math.max(1.5, (v * 100) / m).toFixed(1);
    for (const el of $$('#wt-bars .wt-bar-row')) {
      const k = el.dataset.wtKey;
      const c = row[k];
      const [tTime, tDisk] = el.querySelectorAll('.wt-bar-track i');
      tTime.style.width = `${pct(c.s, maxS)}%`;
      tDisk.style.width = `${pct(wtBytes(c), maxB)}%`;
      el.querySelector('.wt-bar-val b').textContent = wtS(k, c);
      el.querySelector('.wt-bar-val span').textContent = wtB(k, c);
    }

    if (wtWindow) wtWindow.dataset.wtStep = wtStep;
    wtPanel.classList.remove('is-live');
    if (isReducedMotion()) {
      wtPanel.classList.add('is-live');
    } else {
      void wtPanel.offsetWidth;
      requestAnimationFrame(() => wtPanel.classList.add('is-live'));
    }
  }

  function selectWorkflowStep(step) {
    for (const btn of $$('[data-wf-step]')) {
      const on = btn.dataset.wfStep === step;
      btn.classList.toggle('is-active', on);
      btn.setAttribute('aria-selected', String(on));
    }
    renderWorktrees(step);
  }
  for (const btn of $$('[data-wf-step]')) {
    btn.addEventListener('click', () => selectWorkflowStep(btn.dataset.wfStep));
  }

  const clamp01 = (x) => Math.max(0, Math.min(1, x));

  // ── Section 02: Pion, Go and Rust build the same 5 worktrees side by side on one clock ──
  // The page ships the final timeline (site/src/agents.pion); every part's timing comes from
  // at-work-scene.mjs plan() (check_scene.mjs keeps the two equal). This only plays it.
  const AR_LEAD = 0.35;
  const AR_HOLD = 1.6;

  function buildAgentModel() {
    if (!awData) return null;
    const modes = {};
    for (const mode of ['pion', 'go', 'rust']) {
      const sc = plan(awData, mode);
      const agents = sc.agents.map((ag) => ({
        parts: ag.build.map((b) => ({ kind: b.kind, s: b.s - sc.Tb, e: b.e - sc.Tb })),
        end: ag.built - sc.Tb,
      }));
      modes[mode] = { agents, dur: sc.dur, mb: awData.build[mode].mb };
    }
    const maxDur = Math.max(...Object.values(modes).map((x) => x.dur));
    return { modes, maxDur, span: Math.max(1, Math.ceil(maxDur)), end: maxDur + AR_HOLD };
  }

  function mountAgentRuntime() {
    arModel = buildAgentModel();
    if (!arModel) return;
    const bind = [];
    for (const track of $$('#ar-tl .ar-tl-track[data-wt]')) {
      const ag = arModel.modes[track.dataset.mode].agents[+track.dataset.wt];
      [...track.children].forEach((el, k) => bind.push({ el, fill: el.querySelector('i'), p: ag.parts[k] }));
    }
    for (const line of $$('#ar-tl .ar-go-line')) {
      const built = arModel.modes.go.agents[+line.dataset.wt].parts.filter((p) => p.kind === 'built');
      [...line.children].forEach((el, k) => bind.push({ el, fill: el.querySelector('i'), p: built[k] }));
    }
    const vals = $$('#ar-tl .ar-tl-val[data-wt]').map((el) => ({ el, end: arModel.modes[el.dataset.mode].agents[+el.dataset.wt].end }));
    const stat = (k) => $(`#ar-tl [data-stat="${k}"]`);
    arDom = {
      bind: bind.filter((b) => b.p),
      vals,
      clock: $('#ar-clock'),
      dot: $('#ar-live-dot'),
      head: $('#ar-tl .ar-tl-head-line'),
      note: $('#ar-tl .ar-tl-note'),
      pionMs: stat('pion-ms'), pionMb: stat('pion-mb'), pionHits: stat('pion-hits'),
      goMs: stat('go-ms'), rustMs: stat('rust-ms'), rustMb: stat('rust-mb'),
    };
    arTime = Math.min(arTime, arModel.end);
    updateAgentFrame(arTime);
  }

  function updateAgentFrame(tRaw) {
    if (!arModel || !arDom) return;
    const m = arModel;
    const zh = currentLang === 'zh';
    const t = Math.max(-AR_LEAD, Math.min(m.end, tRaw));
    const running = t < m.maxDur;
    const upTo = (dur) => fmtBuildMs(Math.max(0, Math.min(t, dur)) * 1000);
    const mbAt = (x) => (x.mb * clamp01(t / x.dur)).toFixed(2);

    if (arDom.clock) arDom.clock.textContent = `${Math.max(0, Math.min(t, m.maxDur)).toFixed(2)} s`;
    if (arDom.dot) arDom.dot.className = `ar-live-dot ${running ? 'is-run' : 'is-ok'}`;
    for (const b of arDom.bind) {
      if (b.p.kind === 'reused') b.el.classList.toggle('is-on', t >= b.p.s);
      else b.fill.style.transform = `scaleX(${clamp01((t - b.p.s) / Math.max(0.001, b.p.e - b.p.s)).toFixed(4)})`;
    }
    for (const v of arDom.vals) {
      v.el.textContent = t <= 0 ? '' : fmtBuildMs(Math.min(t, v.end) * 1000);
      v.el.classList.toggle('is-done', t >= v.end);
    }
    const P = m.modes.pion, R = m.modes.rust, G = m.modes.go;
    const hits = P.agents.reduce((n, ag) => n + ag.parts.filter((p) => p.kind === 'reused' && t >= p.s).length, 0);
    if (arDom.pionMs) arDom.pionMs.textContent = upTo(P.dur);
    if (arDom.pionMb) arDom.pionMb.textContent = zh ? `源码树 ${mbAt(P)} MB` : `${mbAt(P)} MB in-tree`;
    if (arDom.pionHits) arDom.pionHits.textContent = zh ? `${hits} 次复用` : `${hits} CAS hits`;
    if (arDom.goMs) arDom.goMs.textContent = upTo(G.dur);
    if (arDom.rustMs) arDom.rustMs.textContent = upTo(R.dur);
    if (arDom.rustMb) arDom.rustMb.textContent = zh ? `残留 ${mbAt(R)} MB` : `${mbAt(R)} MB in target/`;
    if (arDom.note) arDom.note.classList.toggle('is-on', t >= P.dur);
    if (arDom.head) {
      arDom.head.style.left = `${(clamp01(t / m.span) * 100).toFixed(3)}%`;
      arDom.head.classList.toggle('is-on', t > 0 && running);
    }
  }

  function stopAgentLoop() {
    if (arRafId) {
      cancelAnimationFrame(arRafId);
      arRafId = 0;
    }
    arLastFrameMs = 0;
  }

  // One frame: advance by the real time since the previous visible frame (nothing on the first one,
  // so time spent hidden or scrolled away is not played). The run plays once and settles on its end.
  function agentFrame(now) {
    const dt = arLastFrameMs ? Math.max(0, now - arLastFrameMs) / 1000 : 0;
    arLastFrameMs = now;
    arTime += dt;
    if (arTime >= arModel.maxDur) {
      arTime = arModel.end;
      updateAgentFrame(arTime);
      return false;
    }
    updateAgentFrame(arTime);
    return true;
  }

  function startAgentLoop() {
    if (arRafId || !arModel || !arInView || document.hidden || isReducedMotion() || arManualHold || arTime >= arModel.maxDur) return;
    arLastFrameMs = 0;
    const tick = (now) => {
      arRafId = 0;
      if (!arModel || !arInView || document.hidden || isReducedMotion() || arManualHold) { arLastFrameMs = 0; return; }
      if (agentFrame(now)) arRafId = requestAnimationFrame(tick);
    };
    arRafId = requestAnimationFrame(tick);
  }

  function replayAgents() {
    arManualHold = false;
    stopAgentLoop();
    if (!arModel) return;
    arTime = isReducedMotion() ? arModel.end : -AR_LEAD;
    arHasAutoStarted = true;
    updateAgentFrame(arTime);
    startAgentLoop();
  }
  $('#btn-ar-replay').addEventListener('click', replayAgents);

  // Mounted at the final state (as the static page shows it); plays from the start on scroll into view.
  mountAgentRuntime();
  if (arModel) {
    arTime = arModel.end;
    updateAgentFrame(arTime);
  }

  const arWindow = $('#ar-app');
  if (arWindow && typeof IntersectionObserver !== 'undefined') {
    const arObs = new IntersectionObserver((entries) => {
      const vis = entries.some((e) => e.isIntersecting);
      arInView = vis;
      if (vis && !isReducedMotion() && !arManualHold) {
        if (!arHasAutoStarted) {
          arHasAutoStarted = true;
          arTime = -AR_LEAD;
          updateAgentFrame(arTime);
        }
        startAgentLoop();
      } else {
        stopAgentLoop();
      }
    }, { threshold: 0.2 });
    arObs.observe(arWindow);
  }
  document.addEventListener('visibilitychange', () => {
    if (document.hidden) stopAgentLoop();
    else startAgentLoop();
  });
  if (reducedMotionMQ && reducedMotionMQ.addEventListener) {
    reducedMotionMQ.addEventListener('change', () => {
      if (isReducedMotion()) {
        stopAgentLoop();
        if (arModel) { arTime = arModel.end; updateAgentFrame(arTime); }
      } else {
        startAgentLoop();
      }
    });
  }

  // ── Section 04: Equal-Size Real Software Horizontal Carousel ────────────
  const swTrack = $('#sw-track');
  const swPrev = $('#btn-sw-prev');
  const swNext = $('#btn-sw-next');
  const swCountCur = $('#sw-count-cur');
  function syncSwNav() {
    if (!swTrack || !swPrev || !swNext) return;
    const maxScroll = Math.max(0, swTrack.scrollWidth - swTrack.clientWidth);
    swPrev.disabled = swTrack.scrollLeft <= 2;
    swNext.disabled = swTrack.scrollLeft >= maxScroll - 2;
    if (swCountCur) {
      // The first card whose middle is still in view.
      const cards = swTrack.querySelectorAll('.sw-item');
      let idx = 0;
      if (cards.length && maxScroll > 0 && swTrack.scrollLeft >= maxScroll - 2) {
        // At the end the last card is in full view and "next" is disabled: count it.
        idx = cards.length - 1;
      } else if (cards.length) {
        const base = cards[0].offsetLeft;
        idx = cards.length - 1;
        for (let i = 0; i < cards.length; i++) {
          if (cards[i].offsetLeft - base + cards[i].offsetWidth / 2 > swTrack.scrollLeft) { idx = i; break; }
        }
      }
      const label = String(idx + 1).padStart(2, '0');
      if (swCountCur.textContent !== label) swCountCur.textContent = label;
    }
  }
  function scrollSwBy(dir) {
    if (!swTrack) return;
    const cards = Array.from(swTrack.querySelectorAll('.sw-item'));
    const cur = swTrack.scrollLeft;
    const maxScroll = Math.max(0, swTrack.scrollWidth - swTrack.clientWidth);
    const instant = !!(reducedMotionMQ && reducedMotionMQ.matches);
    let target;
    if (cards.length) {
      const baseLeft = cards[0].offsetLeft;
      const positions = cards.map((c) => Math.max(0, Math.min(maxScroll, c.offsetLeft - baseLeft)));
      if (dir > 0) {
        const next = positions.find((p) => p > cur + 8);
        target = next !== undefined ? next : maxScroll;
      } else {
        let prev = 0;
        for (const p of positions) {
          if (p < cur - 8) prev = p;
        }
        target = prev;
      }
    } else {
      target = Math.max(0, Math.min(maxScroll, cur + dir * 462));
    }
    swTrack.scrollTo({ left: target, behavior: instant ? 'auto' : 'smooth' });
  }
  if (swTrack && swPrev && swNext) {
    swPrev.addEventListener('click', () => scrollSwBy(-1));
    swNext.addEventListener('click', () => scrollSwBy(1));
    swTrack.addEventListener('scroll', syncSwNav, { passive: true });
    window.addEventListener('resize', syncSwNav, { passive: true });
    window.addEventListener('load', syncSwNav, { once: true });

    let swDrag = false, swDragged = false, swCaptured = false, swPointerId = -1, swStartX = 0, swStartLeft = 0;
    swTrack.addEventListener('dragstart', (e) => e.preventDefault());
    swTrack.addEventListener('pointerdown', (e) => {
      if (e.pointerType === 'touch' || e.button !== 0) return;
      e.preventDefault();
      swDrag = true;
      swDragged = false;
      swCaptured = false;
      swPointerId = e.pointerId;
      swStartX = e.clientX;
      swStartLeft = swTrack.scrollLeft;
    });
    const endSwDrag = (e) => {
      if (!swDrag || (e && e.pointerId !== undefined && e.pointerId !== swPointerId)) return;
      swDrag = false;
      if (swCaptured) {
        try { swTrack.releasePointerCapture(swPointerId); } catch {}
        swCaptured = false;
      }
      swPointerId = -1;
      swTrack.classList.remove('is-dragging');
      if (swDragged) setTimeout(() => { swDragged = false; }, 0);
      syncSwNav();
    };
    swTrack.addEventListener('pointermove', (e) => {
      if (!swDrag || e.pointerId !== swPointerId) return;
      if (!(e.buttons & 1)) { endSwDrag(e); return; }
      const dx = e.clientX - swStartX;
      if (!swDragged && Math.abs(dx) > 4) {
        swDragged = true;
        swTrack.classList.add('is-dragging');
        if (!swCaptured) {
          try { swTrack.setPointerCapture(e.pointerId); swCaptured = true; } catch {}
        }
      }
      if (swDragged) {
        swTrack.scrollLeft = swStartLeft - dx;
      }
    });
    swTrack.addEventListener('pointerup', endSwDrag);
    swTrack.addEventListener('pointercancel', endSwDrag);
    swTrack.addEventListener('lostpointercapture', endSwDrag);
    swTrack.addEventListener('click', (e) => {
      if (swDragged) { e.preventDefault(); e.stopPropagation(); swDragged = false; }
    }, true);
    syncSwNav();
  }

  // ── Section 04 clips: nothing is fetched until a card nears the viewport ──
  // The page ships each <video> without src and with preload="none", so the first screen pays 0 bytes
  // for them. A clip mounts its file once, plays while near the viewport and pauses when it leaves;
  // with prefers-reduced-motion every clip stays paused on its poster.
  const swVideos = swTrack ? Array.from(swTrack.querySelectorAll('.sw-video')) : [];
  if (swVideos.length) {
    const nearby = new Set();
    const playClip = (v) => {
      if (isReducedMotion()) return;
      if (!v.getAttribute('src') && v.dataset.videoSrc) {
        // The lazy <img> under the clip has already loaded this poster; as the video's own poster it
        // covers the gap until the first frame decodes.
        if (v.dataset.poster) v.poster = v.dataset.poster;
        v.src = v.dataset.videoSrc;
      }
      const p = v.play();
      if (p && p.catch) p.catch(() => {});
    };
    if (typeof IntersectionObserver !== 'undefined') {
      const clipObs = new IntersectionObserver((entries) => {
        for (const entry of entries) {
          const v = entry.target;
          if (entry.isIntersecting) {
            nearby.add(v);
            playClip(v);
          } else {
            nearby.delete(v);
            v.pause();
          }
        }
      }, { rootMargin: '220px 220px' });
      for (const v of swVideos) clipObs.observe(v);
    }
    const onMotionPref = () => {
      if (isReducedMotion()) {
        // Unmount: drop the decoded frame so the lazy (localized) poster <img> underneath shows again.
        for (const v of swVideos) {
          v.pause();
          if (v.getAttribute('src') || v.getAttribute('poster')) {
            v.removeAttribute('src');
            v.removeAttribute('poster');
            v.load();
          }
        }
      } else {
        for (const v of nearby) playClip(v);
      }
    };
    if (reducedMotionMQ) {
      if (reducedMotionMQ.addEventListener) reducedMotionMQ.addEventListener('change', onMotionPref);
      else if (reducedMotionMQ.addListener) reducedMotionMQ.addListener(onMotionPref);
    }
  }

  // ── Below-the-Fold Background Plate Lazy Loading (saves ~73 KB on cold hero load) ──
  const lazyBgSections = [$('#workflow'), $('#handoff')].filter(Boolean);
  if (lazyBgSections.length) {
    if (typeof IntersectionObserver !== 'undefined') {
      const bgObs = new IntersectionObserver((entries) => {
        for (const entry of entries) {
          if (entry.isIntersecting) {
            entry.target.classList.add('has-bg-loaded');
            bgObs.unobserve(entry.target);
          }
        }
      }, { rootMargin: '900px 0px' });
      for (const sec of lazyBgSections) bgObs.observe(sec);
    } else {
      for (const sec of lazyBgSections) sec.classList.add('has-bg-loaded');
    }
  }

  // ── Command Monolith Subtle Metallic Rim Pointer Tracking (0 rAF, pure CSS vars) ──
  const monolith = $('#command-monolith');
  if (monolith) {
    monolith.addEventListener('pointermove', (e) => {
      if (isReducedMotion()) return;
      const r = monolith.getBoundingClientRect();
      monolith.style.setProperty('--mx', `${(e.clientX - r.left).toFixed(1)}px`);
      monolith.style.setProperty('--my', `${(e.clientY - r.top).toFixed(1)}px`);
    }, { passive: true });
  }

  // ── Copy Button (Fixed-Width Copy -> Copied, verified write + sr-only status) ──
  async function copyText(text) {
    try {
      if (navigator.clipboard && navigator.clipboard.writeText) {
        await navigator.clipboard.writeText(text);
        return true;
      }
    } catch {}
    try {
      const ta = document.createElement('textarea');
      ta.value = text;
      ta.setAttribute('readonly', '');
      ta.style.cssText = 'position:fixed;left:-9999px;top:0;opacity:0';
      document.body.appendChild(ta);
      ta.select();
      const ok = document.execCommand('copy');
      document.body.removeChild(ta);
      return !!ok;
    } catch {
      return false;
    }
  }
  const copyBtn = $('#btn-copy');
  const copyHandBtn = $('#btn-copy-hand');
  const copyStatus = $('#copy-status');
  function wireCopyButton(btn, targetSel) {
    if (!btn) return;
    let timer = 0;
    btn.addEventListener('click', async () => {
      const target = $(targetSel);
      if (!target) return;
      const ok = await copyText(target.textContent.trim());
      if (!ok) return;
      btn.classList.add('is-copied');
      if (copyStatus) copyStatus.textContent = currentLang === 'zh' ? '已复制到剪贴板' : 'Copied to clipboard';
      clearTimeout(timer);
      timer = setTimeout(() => {
        btn.classList.remove('is-copied');
        if (copyStatus) copyStatus.textContent = '';
      }, 1800);
    });
  }
  wireCopyButton(copyBtn, '#copy-prompt');
  wireCopyButton(copyHandBtn, '#hand-install-cmd');

  // Initialize language from URL (?lang=en|zh) or localStorage('pi_lang')
  let initLang = 'en';
  try {
    const qLang = new URLSearchParams(window.location.search).get('lang');
    if (qLang === 'zh' || qLang === 'en') initLang = qLang;
    else {
      const saved = localStorage.getItem('pi_lang');
      if (saved === 'zh' || saved === 'en') initLang = saved;
    }
  } catch {}
  if (initLang !== 'en') setLanguage(initLang, false);

  let warpSettleTimer = 0;
  function landWarpFromTransit(info) {
    if (window.__warpFailOpen) { clearTimeout(window.__warpFailOpen); window.__warpFailOpen = 0; }
    clearTimeout(warpSettleTimer);
    const d = document.documentElement;
    d.classList.remove('is-warp-transit');
    if (isReducedMotion() || (info && (info.webgl === false || info.reducedMotion || info.skippedWarp)) || currentVoidProgress > 0.05) {
      d.classList.remove('is-warp-landed');
      d.classList.add('is-warp-settled');
      return;
    }
    d.classList.remove('is-warp-settled', 'is-warp-landed');
    void d.offsetWidth;
    d.classList.add('is-warp-landed');
    warpSettleTimer = setTimeout(() => {
      d.classList.remove('is-warp-landed');
      d.classList.add('is-warp-settled');
    }, 1300);
  }

  function settleWarpNow() {
    if (window.__warpFailOpen) { clearTimeout(window.__warpFailOpen); window.__warpFailOpen = 0; }
    clearTimeout(warpSettleTimer);
    const d = document.documentElement;
    d.classList.remove('is-warp-transit', 'is-warp-landed');
    d.classList.add('is-warp-settled');
    if (heroCtrl) heroCtrl.settleWarp();
  }

  // Where the page opens. A reload or back/forward of a scrolled page (index.html's head script saw
  // the scroll saved at pagehide) or a #section link opens below the hero's top: no daylight entry,
  // and the hero starts in the void state of that position from the first frame.
  // Saved per page (path and query) with whether the hero showed deep space; read back only by a
  // reload or a back/forward to this same page (index.html's head script reads it the same way).
  const pageKey = location.pathname + location.search;
  const scrollKey = 'pi_scroll:' + pageKey;
  window.addEventListener('pagehide', () => {
    try { sessionStorage.setItem(scrollKey, JSON.stringify({ k: pageKey, y: Math.round(window.scrollY), d: currentVoidProgress > 0.68 })); } catch {}
  });
  if (window.__heroSkipWarp && window.scrollY < 1) {
    let saved = 0;
    try {
      const nav = performance.getEntriesByType('navigation')[0];
      const st = JSON.parse(sessionStorage.getItem(scrollKey) || 'null');
      if (nav && (nav.type === 'reload' || nav.type === 'back_forward') && st && st.k === pageKey) saved = +st.y || 0;
    } catch {}
    if (saved > 40) window.scrollTo({ top: saved, behavior: 'instant' });
  }
  // A link to a section below the hero (the same list as index.html's head script). The browser may
  // scroll there only after load: go now.
  const BELOW_HERO = ['workflow', 'tooling', 'speed', 'software', 'handoff'];
  let hashTarget = null;
  try {
    const id = decodeURIComponent(location.hash.slice(1));
    if (BELOW_HERO.includes(id)) hashTarget = document.getElementById(id);
  } catch {}
  const hashBelow = !!hashTarget;
  if (hashBelow && window.scrollY < 1) hashTarget.scrollIntoView({ block: 'start', behavior: 'instant' });
  const heroStart = readHeroVoid();
  const skipWarp = !!window.__heroSkipWarp || hashBelow || window.scrollY > 40 || heroStart.voidP > 0.05
    || heroStart.rect.bottom < window.innerHeight * 0.5;
  if (skipWarp) {
    window.__heroSkipWarp = true;
    if (window.__warpFailOpen) { clearTimeout(window.__warpFailOpen); window.__warpFailOpen = 0; }
    document.documentElement.classList.remove('is-warp-transit', 'is-warp-landed');
    document.documentElement.classList.add('is-warp-settled');
  }
  syncScrollState(true);
  // The head script's boot classes kept the first paint dark and without fades: the layers now carry
  // the state of the position, so hand back to the normal transitions after it is painted.
  requestAnimationFrame(() => requestAnimationFrame(() => {
    document.documentElement.classList.remove('is-hero-deep-boot', 'is-hero-boot-instant');
  }));

  const readyPromise = (async () => {
    heroCtrl = await mountHeroSculpture({
      initialVoid: currentVoidProgress,
      skipWarp,
      canvas: heroCanvas,
      wasmUrl: WASM_URL,
      heroBgUrl: './assets/bg-hero-basalt-light.webp',
      heroDepthUrl: './assets/bg-hero-basalt-depth.webp',
      onReady: () => {
        // WebGL2 live 3D deep space has painted its first frame (~40ms): hide solid #060608 cover immediately
        document.documentElement.classList.add('is-warp-webgl');
      },
      onPortalOpen: (info) => landWarpFromTransit(info),
    });
    syncScrollState(true);
  })();

  window.__pionSite = {
    ready: async () => {
      await readyPromise;
      if (heroCtrl && heroCtrl.waitPlates) await heroCtrl.waitPlates();
    },
    setLang: (l) => setLanguage(l, true),
    setVoid: (v, snap = false) => { manualVoidOverride = v; applyHeroVoidState(v, snap); syncScrollState(); },
    releaseVoid: () => { manualVoidOverride = null; syncScrollState(); },
    replayWarp: () => {
      if (heroCtrl) heroCtrl.replayWarp();
      landWarpFromTransit({ webgl: true });
    },
    settleWarp: () => settleWarpNow(),
    selectWorkflow: (s) => selectWorkflowStep(s),
    // Seconds on the shared build clock: 0 = all three start building, arEnd = the held final state.
    setAgentProgress: (p) => {
      arManualHold = true;
      stopAgentLoop();
      if (arModel) {
        arTime = Math.max(0, Math.min(1, p)) * arModel.end;
        updateAgentFrame(arTime);
      }
    },
    // Plays n frames dt ms apart through the real frame step from 0 s; returns the clock (s).
    stepAgentFrames: (n, dtMs) => {
      arManualHold = true;
      stopAgentLoop();
      if (!arModel) return 0;
      arTime = 0;
      let now = 1000;
      agentFrame(now);
      for (let i = 0; i < n && arTime < arModel.maxDur; i++) { now += dtMs; agentFrame(now); }
      return arTime;
    },
    // Back to the final state with the scroll-in autoplay armed again (after setAgentProgress / setAgentTime).
    resumeAgents: () => {
      arManualHold = false;
      stopAgentLoop();
      if (arModel) {
        arTime = arModel.end;
        updateAgentFrame(arTime);
      }
    },
    setAgentTime: (sec) => {
      arManualHold = true;
      stopAgentLoop();
      if (arModel) {
        arTime = Math.max(-AR_LEAD, Math.min(arModel.end, sec));
        updateAgentFrame(arTime);
      }
    },
    stepHero: (dt = 1 / 60) => heroCtrl && heroCtrl.stepDeterministic(dt),
    // One hero frame at ambient time t (s): luminance of a centred probe.
    probeHero: (t) => (heroCtrl && heroCtrl.probeAt ? heroCtrl.probeAt(t) : null),
    getStats: () => ({
      hero: heroCtrl ? heroCtrl.getStats() : null,
      lang: currentLang,
      wtStep,
      arTime: +arTime.toFixed(3),
      arStart: -AR_LEAD,
      arEnd: arModel ? arModel.end : 0,
      arRafActive: arRafId !== 0,
    }),
  };
}
