import { mountHeroSculpture } from './sculpture-hero.mjs';
import { TASKS, EXT, CHECK, plan } from './at-work-scene.mjs';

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
  let currentLang = 'en';
  let soundPlaying = false;
  let audioCtx = null;
  let audioGain = null;
  let audioFilter = null;
  let heroCtrl = null;
  let view3DActive = false;
  let manualVoidOverride = null;
  let currentVoidProgress = 0;
  let arMode = 'pion';
  let arProgress = 1.0;
  let arReplayTimer = 0;

  // ── Bilingual EN / ZH Switcher ──────────────────────────────────────────
  function updateSoundLabel() {
    const lbl = $('#btn-sound .sound-label');
    if (!lbl) return;
    lbl.textContent = soundPlaying
      ? (currentLang === 'zh' ? '声音已开' : 'Sound off')
      : (currentLang === 'zh' ? '开启声音' : 'Sound on');
  }

  function update3DPolarityLabel() {
    const b = $('#btn-3d-polarity');
    if (!b) return;
    const isDark = (manualVoidOverride ?? currentVoidProgress) > 0.5;
    b.textContent = isDark
      ? (currentLang === 'zh' ? '浅色山脊' : 'Light basalt')
      : (currentLang === 'zh' ? '深空态' : 'Deep void');
  }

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
    for (const img of $$('img[data-src-en]')) {
      img.src = currentLang === 'zh' ? img.dataset.srcZh : img.dataset.srcEn;
    }
    for (const btn of $$('[data-lang-btn]')) {
      btn.classList.toggle('is-on', btn.dataset.langBtn === currentLang);
    }
    updateSoundLabel();
    update3DPolarityLabel();
    renderAgentRuntime();
  }

  for (const btn of $$('[data-lang-btn]')) {
    btn.addEventListener('click', () => setLanguage(btn.dataset.langBtn, true));
  }

  // ── Web Audio Procedural Gravity Ambient Synth ──────────────────────────
  function toggleSound() {
    const btn = $('#btn-sound');
    if (!soundPlaying) {
      const AC = window.AudioContext || window.webkitAudioContext;
      if (AC) {
        if (!audioCtx) {
          audioCtx = new AC();
          const master = audioCtx.createGain();
          master.gain.value = 0.0001;
          const filter = audioCtx.createBiquadFilter();
          filter.type = 'lowpass';
          filter.frequency.value = 240;
          filter.Q.value = 1.4;
          const freqs = [55, 82.41, 110.2, 164.81];
          const types = ['sine', 'triangle', 'sine', 'sine'];
          const gains = [0.28, 0.10, 0.09, 0.04];
          freqs.forEach((f, i) => {
            const osc = audioCtx.createOscillator();
            const g = audioCtx.createGain();
            osc.type = types[i];
            osc.frequency.value = f;
            g.gain.value = gains[i];
            osc.connect(g);
            g.connect(filter);
            osc.start();
          });
          const lfo = audioCtx.createOscillator();
          const lfoGain = audioCtx.createGain();
          lfo.frequency.value = 0.14;
          lfoGain.gain.value = 65;
          lfo.connect(lfoGain);
          lfoGain.connect(filter.frequency);
          lfo.start();
          filter.connect(master);
          master.connect(audioCtx.destination);
          audioGain = master;
          audioFilter = filter;
        }
        if (audioCtx.state === 'suspended') audioCtx.resume().catch(() => {});
        audioGain.gain.cancelScheduledValues(audioCtx.currentTime);
        audioGain.gain.setTargetAtTime(0.18, audioCtx.currentTime, 0.35);
      }
      soundPlaying = true;
      btn.classList.add('is-playing');
      btn.setAttribute('aria-pressed', 'true');
    } else {
      if (audioCtx && audioGain) {
        audioGain.gain.cancelScheduledValues(audioCtx.currentTime);
        audioGain.gain.setTargetAtTime(0.0001, audioCtx.currentTime, 0.22);
      }
      soundPlaying = false;
      btn.classList.remove('is-playing');
      btn.setAttribute('aria-pressed', 'false');
    }
    updateSoundLabel();
  }
  $('#btn-sound').addEventListener('click', toggleSound);

  // ── Hero Black Hole Singularity Transition + 3D View ────────────────────
  function applyHeroVoidState(v, snap = false) {
    currentVoidProgress = Math.max(0, Math.min(1, v));
    if (heroCtrl) heroCtrl.setVoidTarget(currentVoidProgress, snap);

    const hideLight = currentVoidProgress > 0.34;
    const showDark = currentVoidProgress > 0.68;
    $('#hero-light-layer').classList.toggle('is-hidden', hideLight);
    $('#hero-dark-layer').classList.toggle('is-visible', showDark);
    $('#hero-dark-layer').setAttribute('aria-hidden', String(!showDark));
    $('#hero-bottom').dataset.theme = currentVoidProgress > 0.48 ? 'dark' : 'light';
    update3DPolarityLabel();

    if (audioFilter && audioCtx && soundPlaying) {
      audioFilter.frequency.setTargetAtTime(showDark ? 170 : 270, audioCtx.currentTime, 0.3);
    }
  }

  function syncScrollState() {
    const heroStage = $('#hero-stage');
    const rect = heroStage.getBoundingClientRect();
    const scrollable = Math.max(1, heroStage.offsetHeight - window.innerHeight);
    const heroProgress = Math.max(0, Math.min(1, -rect.top / scrollable));

    if (heroCtrl) heroCtrl.setPaused(rect.bottom < -40);
    if (manualVoidOverride === null) {
      const voidP = Math.max(0, Math.min(1, (heroProgress - 0.22) / 0.48));
      applyHeroVoidState(voidP);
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

  window.addEventListener('scroll', syncScrollState, { passive: true });
  window.addEventListener('resize', syncScrollState, { passive: true });

  $('#btn-explore').addEventListener('click', () => {
    if (currentVoidProgress < 0.5) {
      const heroStage = $('#hero-stage');
      const targetY = heroStage.offsetTop + (heroStage.offsetHeight - window.innerHeight) * 0.85;
      window.scrollTo({ top: targetY, behavior: 'smooth' });
    } else {
      $('#workflow').scrollIntoView({ behavior: 'smooth' });
    }
  });

  function set3DView(active) {
    view3DActive = !!active;
    document.body.classList.toggle('is-3d-view', view3DActive);
    $('#btn-3d-view').setAttribute('aria-pressed', String(view3DActive));
    $('#view3d-hud').classList.toggle('is-open', view3DActive);
    $('#view3d-hud').setAttribute('aria-hidden', String(!view3DActive));
    if (!view3DActive) manualVoidOverride = null;
    if (heroCtrl) heroCtrl.setView3D(view3DActive);
    syncScrollState();
  }

  $('#btn-3d-view').addEventListener('click', () => set3DView(!view3DActive));
  $('#btn-3d-exit').addEventListener('click', () => set3DView(false));
  $('#btn-3d-polarity').addEventListener('click', () => {
    const next = (manualVoidOverride ?? currentVoidProgress) > 0.5 ? 0 : 1;
    manualVoidOverride = next;
    applyHeroVoidState(next);
    syncScrollState();
  });

  const heroCanvas = $('#hero-canvas');
  let dragging3D = false, lastDragX = 0, lastDragY = 0;
  heroCanvas.addEventListener('pointerdown', (e) => {
    if (!view3DActive) return;
    dragging3D = true;
    lastDragX = e.clientX;
    lastDragY = e.clientY;
    heroCanvas.setPointerCapture(e.pointerId);
  });
  heroCanvas.addEventListener('pointermove', (e) => {
    if (!dragging3D || !heroCtrl) return;
    heroCtrl.setOrbitDelta((e.clientX - lastDragX) * 0.011, (e.clientY - lastDragY) * 0.009);
    lastDragX = e.clientX;
    lastDragY = e.clientY;
  });
  heroCanvas.addEventListener('pointerup', () => { dragging3D = false; });
  heroCanvas.addEventListener('pointercancel', () => { dragging3D = false; });

  // ── Section 01: Workflow Steps + Split Comparison Slider ────────────────
  const wfCompare = $('#wf-compare');
  const wfParallel = $('#wf-parallel');
  const cmpHandle = $('#cmp-handle');
  let splitPct = 70;

  function setSplit(pct) {
    splitPct = Math.max(8, Math.min(92, pct));
    wfCompare.style.setProperty('--split', `${splitPct.toFixed(1)}%`);
    cmpHandle.setAttribute('aria-valuenow', String(Math.round(splitPct)));
  }
  setSplit(70);

  let draggingSplit = false;
  function updateSplitFromClientX(clientX) {
    const r = wfCompare.getBoundingClientRect();
    if (r.width <= 0) return;
    setSplit(((clientX - r.left) / r.width) * 100);
  }
  wfCompare.addEventListener('pointerdown', (e) => {
    draggingSplit = true;
    wfCompare.setPointerCapture(e.pointerId);
    updateSplitFromClientX(e.clientX);
  });
  wfCompare.addEventListener('pointermove', (e) => {
    if (draggingSplit) updateSplitFromClientX(e.clientX);
  });
  wfCompare.addEventListener('pointerup', () => { draggingSplit = false; });
  wfCompare.addEventListener('pointercancel', () => { draggingSplit = false; });
  cmpHandle.addEventListener('keydown', (e) => {
    if (e.key === 'ArrowLeft') { e.preventDefault(); setSplit(splitPct - 4); }
    else if (e.key === 'ArrowRight') { e.preventDefault(); setSplit(splitPct + 4); }
    else if (e.key === 'Home') { e.preventDefault(); setSplit(8); }
    else if (e.key === 'End') { e.preventDefault(); setSplit(92); }
  });

  function selectWorkflowStep(step) {
    for (const btn of $$('[data-wf-step]')) {
      const on = btn.dataset.wfStep === step;
      btn.classList.toggle('is-active', on);
      btn.setAttribute('aria-selected', String(on));
    }
    const dragHint = $('#wf-drag-hint');
    const checkMs = `${Number(awData.median_check_ms.pion).toFixed(1)} ms`;
    const buildMs = fmtBuildMs(awData.build.pion.ms);
    if (step === 'parallel') {
      wfCompare.hidden = true;
      wfParallel.hidden = false;
      if (dragHint) dragHint.hidden = true;
      $('#wf-win-title').textContent = 'pionc build --worktrees 5 / global CAS';
      $('#wf-win-time').textContent = buildMs;
      requestAnimationFrame(() => wfParallel.classList.add('is-live'));
    } else {
      wfParallel.hidden = true;
      wfParallel.classList.remove('is-live');
      wfCompare.hidden = false;
      if (dragHint) dragHint.hidden = false;
      $('#wf-win-title').textContent = step === 'fix'
        ? 'pionc check --json / after machine edit'
        : 'pionc check --json / src/main.pion';
      $('#wf-win-time').textContent = checkMs;
      setSplit(step === 'fix' ? 24 : 72);
    }
  }
  for (const btn of $$('[data-wf-step]')) {
    btn.addEventListener('click', () => selectWorkflowStep(btn.dataset.wfStep));
  }

  // ── Section 02: 3D Laptop Running 3-Column Agent Runtime (Live from #aw-data + at-work-scene.mjs) ──
  function modeSummary(mode) {
    const zh = currentLang === 'zh';
    const ext = EXT[mode];
    const cmd = CHECK[mode];
    const medMs = awData.median_check_ms[mode];
    const b = awData.build[mode];
    const classes = awData.classes;
    const modePlan = plan(awData, mode);
    const missed = classes.filter((c) => c.by[mode].outcome === 'missed').length;
    const caught = classes.length - missed;
    const allMed = Object.values(awData.median_check_ms).filter((v) => typeof v === 'number');
    const allBuilds = Object.values(awData.build);
    const maxCheck = Math.max(...allMed, 1);
    const maxBuild = Math.max(...allBuilds.map((x) => x.ms), 1);
    const maxMb = Math.max(...allBuilds.map((x) => x.mb), 1);
    const checkStr = medMs < 20 ? `${Number(medMs).toFixed(1)} ms` : `${Math.round(medMs)} ms`;
    const cacheLabel = zh ? `源码树 ${Number(b.mb).toFixed(2)} MB` : `${Number(b.mb).toFixed(2)} MB in checkouts`;
    const cacheShort = `${Number(b.mb).toFixed(2)} MB`;
    const pill = missed > 0
      ? (zh ? `${missed} 项漏过` : `${missed} not caught`)
      : (zh ? `${caught}/${classes.length} 拦住` : `${caught}/${classes.length} caught`);
    const stepFor = (idx) => {
      const cls = classes[idx];
      const label = zh ? cls.zh : cls.en;
      const o = cls.by[mode].outcome;
      if (o === 'fixed') return { res: zh ? `${label} → 编译器自动修复（0 次重试）` : `${label} → Fixed by compiler (0 retries)`, cls: 'is-ok' };
      if (o === 'offered') return { res: zh ? `${label} → 提供改法 / 复查通过` : `${label} → Fix offered / recheck`, cls: 'is-warn' };
      if (o === 'missed') return { res: zh ? `${label} → 未拦住 / 按原样交付` : `${label} → not caught / ships as written`, cls: 'is-err' };
      return { res: zh ? `${label} → 无自动改法 / agent 需重试` : `${label} → No machine edit / agent retries`, cls: 'is-warn' };
    };
    const buildRes = mode === 'pion'
      ? { res: zh ? '5 个工作区全绿 / 源码树 0.00 MB 残留' : 'All 5 green / 0.00 MB left in checkouts', cls: 'is-ok' }
      : mode === 'rust'
        ? { res: zh ? `工作区残留 ${Number(b.mb).toFixed(2)} MB 构建产物` : `${Number(b.mb).toFixed(2)} MB build artifacts in checkouts`, cls: 'is-warn' }
        : { res: zh ? `${missed} 类错误未拦住 / 按原样交付` : `${missed} classes not caught / ship as written`, cls: 'is-err' };
    const runPrefix = zh ? '运行' : 'Ran';
    const buildCmd = mode === 'pion'
      ? (zh ? '构建 5 工作区 / 共享 CAS' : 'Built 5 checkouts / shared CAS')
      : mode === 'rust'
        ? (zh ? '构建 5 工作区 / 各自 target/' : 'Built 5 checkouts / per-tree target/')
        : (zh ? '构建 5 工作区 / Go 共享缓存' : 'Built 5 checkouts / shared Go cache');
    const agentMissed = modePlan.agents.map((ag) => ag.steps.some((s) => s.hides != null));
    return {
      ext, cmd, checkStr,
      checkPct: Math.max(4, Math.round((medMs / maxCheck) * 100)),
      buildStr: fmtBuildMs(b.ms),
      buildPct: Math.max(8, Math.round((b.ms / maxBuild) * 100)),
      cacheLabel, cacheShort,
      cachePct: b.mb > 0 ? Math.max(6, Math.round((b.mb / maxMb) * 100)) : 0,
      cacheHeavy: b.mb > 0,
      pill, pillWarn: missed > 0,
      agentMissed,
      steps: [
        { cmd: `${runPrefix} ${cmd} / ${checkStr}`, ms: 'E01', ...stepFor(0) },
        { cmd: `${runPrefix} ${cmd} / ${checkStr}`, ms: 'E09', ...stepFor(8) },
        { cmd: `${runPrefix} ${cmd} / ${checkStr}`, ms: 'E03', ...stepFor(2) },
        { cmd: buildCmd, ms: fmtBuildMs(b.ms), ...buildRes },
      ],
    };
  }

  function renderAgentRuntime() {
    if (!awData) return;
    const m = modeSummary(arMode);
    for (const b of $$('[data-ar-mode]')) {
      b.classList.toggle('is-active', b.dataset.arMode === arMode);
    }
    $('#ar-feed-file').textContent = `agent-1 / upload.${m.ext}`;
    const pill = $('#ar-feed-pill');
    pill.textContent = m.pill;
    pill.classList.toggle('is-warn', m.pillWarn);

    const cacheVal = $('#ar-cache-val');
    cacheVal.textContent = m.cacheLabel;
    cacheVal.classList.toggle('is-heavy', m.cacheHeavy);

    $('#ar-wt-list').innerHTML = TASKS.map((wt, idx) => {
      const doneAt = 0.22 + idx * 0.16;
      const isDone = arProgress >= doneAt;
      const isRun = !isDone && arProgress >= doneAt - 0.18;
      const hasMiss = isDone && m.agentMissed[idx];
      const stCls = hasMiss ? 'is-warn' : isDone ? 'is-ok' : isRun ? 'is-run' : '';
      const sel = idx === 0 ? ' is-selected' : '';
      const lbl = currentLang === 'zh' ? wt.zh : wt.en;
      const id = `wt-0${idx + 1}`;
      return `<div class="ar-wt ${stCls}${sel}">
        <span class="ar-wt-dot"></span>
        <div>
          <div class="ar-wt-name mono">${id} / ${wt.stem}</div>
          <div class="ar-wt-task">${lbl}</div>
        </div>
      </div>`;
    }).join('');

    const taskTitle = currentLang === 'zh'
      ? `任务：${TASKS[0].zh} (upload.${m.ext})`
      : `Task: ${TASKS[0].en} (upload.${m.ext})`;
    $('#ar-feed').innerHTML = `<div class="ar-task-bubble">${taskTitle}</div>` + m.steps.map((st, idx) => {
      const shown = arProgress >= 0.15 + idx * 0.22 ? ' is-shown' : '';
      return `<div class="ar-step${shown}">
        <div class="ar-step-top mono"><span class="ar-step-cmd">${st.cmd}</span><span class="ar-step-ms">${st.ms}</span></div>
        <div class="ar-step-res ${st.cls}">${st.res}</div>
      </div>`;
    }).join('');

    const stText = currentLang === 'zh'
      ? { fixed: '已自动修复', offered: '提供改法', nofix: '需重试', missed: '未拦住' }
      : { fixed: 'fixed', offered: 'offered', nofix: 'retry', missed: 'not caught' };
    $('#ar-checks').innerHTML = awData.classes.map((cls, idx) => {
      const o = cls.by[arMode].outcome;
      const vis = arProgress >= 0.1 + (idx / awData.classes.length) * 0.78;
      const num = String(cls.n).padStart(2, '0');
      const label = currentLang === 'zh' ? cls.short_zh : cls.short_en;
      return `<div class="ar-chk mono" data-ar-class="${cls.key}" data-ar-outcome="${o}">
        <span class="ar-chk-name">${num} ${label}</span>
        <span class="ar-chk-st is-${vis ? o : 'pending'}">${vis ? stText[o] : '…'}</span>
      </div>`;
    }).join('');

    const isSlow = arMode !== 'pion';
    const lbls = currentLang === 'zh' ? ['检查', '5 工作区', '源码残留'] : ['Check', '5 builds', 'In-tree'];
    $('#ar-bars').innerHTML = `
      <div class="ar-bar-row"><span>${lbls[0]}</span><span class="ar-bar-track"><i class="${isSlow ? 'is-slow' : ''}" style="width:${m.checkPct}%"></i></span><span class="ar-bar-val">${m.checkStr}</span></div>
      <div class="ar-bar-row"><span>${lbls[1]}</span><span class="ar-bar-track"><i class="${isSlow ? 'is-slow' : ''}" style="width:${m.buildPct}%"></i></span><span class="ar-bar-val">${m.buildStr}</span></div>
      <div class="ar-bar-row"><span>${lbls[2]}</span><span class="ar-bar-track"><i class="${m.cacheHeavy ? 'is-slow' : ''}" style="width:${m.cachePct}%"></i></span><span class="ar-bar-val">${m.cacheShort}</span></div>
    `;
  }

  function setAgentMode(mode, replay = false) {
    arMode = ['pion', 'rust', 'go'].includes(mode) ? mode : 'pion';
    clearInterval(arReplayTimer);
    if (replay) {
      arProgress = 0.05;
      renderAgentRuntime();
      arReplayTimer = setInterval(() => {
        arProgress = Math.min(1.0, arProgress + 0.12);
        renderAgentRuntime();
        if (arProgress >= 1.0) clearInterval(arReplayTimer);
      }, 180);
    } else {
      arProgress = 1.0;
      renderAgentRuntime();
    }
  }

  for (const b of $$('[data-ar-mode]')) {
    b.addEventListener('click', () => setAgentMode(b.dataset.arMode, false));
  }
  $('#btn-ar-replay').addEventListener('click', () => setAgentMode(arMode, true));
  renderAgentRuntime();

  // ── Exact Projective matrix3d() Screen Mapping onto Studio Laptop Chassis ──
  // Measured inset black-glass corners [TL, TR, BR, BL] on laptop-studio-chassis.webp (966x674)
  const SCREEN_UV = [
    [0.067692, 0.105326],
    [0.594465, 0.071764],
    [0.651348, 0.584880],
    [0.125220, 0.683527],
  ];
  const SCREEN_W = 760;
  const SCREEN_H = 475;

  function solveHomographyMatrix3d(w, h, dst) {
    const src = [[0, 0], [w, 0], [w, h], [0, h]];
    const A = [];
    const b = [];
    for (let i = 0; i < 4; i++) {
      const [sx, sy] = src[i];
      const [dx, dy] = dst[i];
      A.push([sx, sy, 1, 0, 0, 0, -dx * sx, -dx * sy]);
      b.push(dx);
      A.push([0, 0, 0, sx, sy, 1, -dy * sx, -dy * sy]);
      b.push(dy);
    }
    // 8x8 Gaussian elimination with partial pivoting
    const n = 8;
    const M = A.map((row, i) => [...row, b[i]]);
    for (let col = 0; col < n; col++) {
      let piv = col;
      for (let r = col + 1; r < n; r++) {
        if (Math.abs(M[r][col]) > Math.abs(M[piv][col])) piv = r;
      }
      [M[col], M[piv]] = [M[piv], M[col]];
      const diag = M[col][col];
      if (Math.abs(diag) < 1e-12) return null;
      for (let c = col; c <= n; c++) M[col][c] /= diag;
      for (let r = 0; r < n; r++) {
        if (r === col) continue;
        const f = M[r][col];
        for (let c = col; c <= n; c++) M[r][c] -= f * M[col][c];
      }
    }
    const [h0, h1, h2, h3, h4, h5, h6, h7] = M.map((row) => row[n]);
    // CSS matrix3d is column-major 4x4: [m11,m12,m13,m14, m21,m22,m23,m24, m31,m32,m33,m34, m41,m42,m43,m44]
    const m = [
      h0, h3, 0, h6,
      h1, h4, 0, h7,
      0,  0,  1, 0,
      h2, h5, 0, 1,
    ];
    return `matrix3d(${m.map((v) => Number(v.toFixed(8))).join(',')})`;
  }

  const chassisWrap = $('#laptop-chassis-wrap');
  const arApp = $('#ar-app');
  const glassGlare = $('#laptop-glass-glare');

  function updateLaptopScreenTransform() {
    if (!chassisWrap || !arApp) return;
    if (window.innerWidth <= 860) {
      arApp.classList.remove('is-mapped');
      arApp.style.transform = '';
      return;
    }
    const cw = chassisWrap.clientWidth;
    const ch = chassisWrap.clientHeight;
    if (cw < 40 || ch < 40) return;
    const dst = SCREEN_UV.map(([u, v]) => [u * cw, v * ch]);
    const mat = solveHomographyMatrix3d(SCREEN_W, SCREEN_H, dst);
    if (mat) {
      arApp.classList.add('is-mapped');
      arApp.style.transform = mat;
    }
  }

  updateLaptopScreenTransform();
  if (typeof ResizeObserver !== 'undefined' && chassisWrap) {
    new ResizeObserver(updateLaptopScreenTransform).observe(chassisWrap);
  }
  window.addEventListener('resize', updateLaptopScreenTransform, { passive: true });

  const reducedMotionMQ = window.matchMedia ? window.matchMedia('(prefers-reduced-motion: reduce)') : null;
  if (chassisWrap && glassGlare) {
    chassisWrap.addEventListener('pointermove', (e) => {
      if (reducedMotionMQ && reducedMotionMQ.matches) return;
      const r = chassisWrap.getBoundingClientRect();
      const nx = ((e.clientX - r.left) / Math.max(1, r.width)) * 2 - 1;
      glassGlare.style.setProperty('--glare-angle', `${(122 + nx * 14).toFixed(1)}deg`);
    }, { passive: true });
    chassisWrap.addEventListener('pointerleave', () => {
      glassGlare.style.setProperty('--glare-angle', '122deg');
    });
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
  const copyStatus = $('#copy-status');
  let copyTimer = 0;
  copyBtn.addEventListener('click', async () => {
    const text = $('#copy-prompt').textContent.trim();
    const ok = await copyText(text);
    if (!ok) return;
    copyBtn.classList.add('is-copied');
    if (copyStatus) copyStatus.textContent = currentLang === 'zh' ? '已复制到剪贴板' : 'Copied to clipboard';
    clearTimeout(copyTimer);
    copyTimer = setTimeout(() => {
      copyBtn.classList.remove('is-copied');
      if (copyStatus) copyStatus.textContent = '';
    }, 1800);
  });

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

  const readyPromise = (async () => {
    heroCtrl = await mountHeroSculpture({
      canvas: heroCanvas,
      wasmUrl: WASM_URL,
      heroBgUrl: './assets/bg-hero-basalt-light.webp',
      heroDepthUrl: './assets/bg-hero-basalt-depth.webp',
    });
    syncScrollState();
  })();

  window.__pionSite = {
    ready: () => readyPromise,
    setLang: (l) => setLanguage(l, true),
    setVoid: (v, snap = false) => { manualVoidOverride = v; applyHeroVoidState(v, snap); syncScrollState(); },
    releaseVoid: () => { manualVoidOverride = null; syncScrollState(); },
    set3DView: (a) => set3DView(a),
    orbit: (dyaw, dpitch) => heroCtrl && heroCtrl.setOrbitDelta(dyaw, dpitch),
    selectWorkflow: (s) => selectWorkflowStep(s),
    setSplit: (p) => setSplit(p),
    setAgentMode: (m, replay = false) => setAgentMode(m, replay),
    setAgentProgress: (p) => { arProgress = Math.max(0, Math.min(1, p)); renderAgentRuntime(); },
    toggleSound: () => toggleSound(),
    stepHero: (dt = 1 / 60) => heroCtrl && heroCtrl.stepDeterministic(dt),
    getStats: () => ({
      hero: heroCtrl ? heroCtrl.getStats() : null,
      lang: currentLang,
      soundPlaying,
      view3DActive,
      splitPct,
      arMode,
    }),
  };
}
