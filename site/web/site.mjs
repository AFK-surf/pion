import { mountHeroSculpture } from './sculpture-hero.mjs?v=__ASSETS_VER__';
import { TASKS, EXT, CHECK, plan } from './at-work-scene.mjs?v=__ASSETS_VER__';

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
  let heroCtrl = null;
  let manualVoidOverride = null;
  let currentVoidProgress = 0;
  let arMode = 'pion';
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
    for (const btn of $$('[data-lang-btn]')) {
      btn.classList.toggle('is-on', btn.dataset.langBtn === currentLang);
    }
    mountAgentRuntime();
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

  const heroCanvas = $('#hero-canvas');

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

  // ── Section 02: 60fps Live Agent Runtime Driven by at-work-scene.mjs plan() ──
  function buildAgentModel(mode) {
    const zh = currentLang === 'zh';
    const ext = EXT[mode];
    const cmd = CHECK[mode];
    const medMs = awData.median_check_ms[mode];
    const b = awData.build[mode];
    const classes = awData.classes;
    const sc = plan(awData, mode);
    const missed = classes.filter((c) => c.by[mode].outcome === 'missed').length;
    const caught = classes.length - missed;
    const allMed = Object.values(awData.median_check_ms).filter((v) => typeof v === 'number');
    const allBuilds = Object.values(awData.build);
    const maxCheck = Math.max(...allMed, 1);
    const maxBuild = Math.max(...allBuilds.map((x) => x.ms), 1);
    const maxMb = Math.max(...allBuilds.map((x) => x.mb), 1);
    const checkStr = medMs < 20 ? `${Number(medMs).toFixed(1)} ms` : `${Math.round(medMs)} ms`;
    const cacheFmt = (mb) => (zh ? `源码树 ${Number(mb).toFixed(2)} MB` : `${Number(mb).toFixed(2)} MB in checkouts`);
    const finalPill = missed > 0
      ? (zh ? `${missed} 项漏过` : `${missed} not caught`)
      : (zh ? `${caught}/${classes.length} 拦住` : `${caught}/${classes.length} caught`);

    // Exact per-class reveal timestamps from plan(awData, mode)
    const classTimeline = {};
    for (const ag of sc.agents) {
      for (const n of ag.task.classes) {
        const caughtStep = ag.steps.find((s) => s.result === 'caught' && s.cls === n);
        const fixStep = ag.steps.find((s) => s.fixes === n || s.retries === n);
        const surf = ag.run.surfaces.find((s) => s.cls === n);
        if (surf) {
          classTimeline[n] = { showAt: surf.at, outcome: 'missed' };
        } else if (caughtStep) {
          const resolveAt = fixStep ? fixStep.at + fixStep.dur * 0.5 : caughtStep.at + 0.18;
          classTimeline[n] = { showAt: resolveAt, outcome: classes[n - 1].by[mode].outcome };
        } else {
          classTimeline[n] = { showAt: sc.Tb, outcome: classes[n - 1].by[mode].outcome };
        }
      }
    }

    const ag0 = sc.agents[0];
    const stepFor = (clsNum) => {
      const cls = classes[clsNum - 1];
      const label = zh ? cls.zh : cls.en;
      const o = cls.by[mode].outcome;
      const editStep = ag0.steps.find((s) => s.introduces === clsNum);
      const caughtStep = ag0.steps.find((s) => s.result === 'caught' && s.cls === clsNum);
      const hideStep = ag0.steps.find((s) => s.hides === clsNum);
      const fixStep = ag0.steps.find((s) => s.fixes === clsNum || s.retries === clsNum);
      const surf = ag0.run.surfaces.find((s) => s.cls === clsNum);
      const startAt = editStep ? editStep.at : 0.3;
      const checkEndAt = hideStep ? hideStep.at + hideStep.dur : (caughtStep ? caughtStep.at + caughtStep.dur : sc.Tb);
      const doneAt = surf ? surf.at : (fixStep ? fixStep.at + fixStep.dur : checkEndAt);
      let res, clsName;
      if (o === 'fixed') { res = zh ? `${label} → 编译器自动修复（0 次重试）` : `${label} → Fixed by compiler (0 retries)`; clsName = 'is-ok'; }
      else if (o === 'offered') { res = zh ? `${label} → 提供改法 / 复查通过` : `${label} → Fix offered / recheck`; clsName = 'is-warn'; }
      else if (o === 'missed') { res = zh ? `${label} → 未拦住 / 按原样交付` : `${label} → not caught / ships as written`; clsName = 'is-err'; }
      else { res = zh ? `${label} → 无自动改法 / agent 需重试` : `${label} → No machine edit / agent retries`; clsName = 'is-warn'; }
      return {
        cmd: `${zh ? '运行' : 'Ran'} ${cmd} / ${checkStr}`,
        ms: `E${String(clsNum).padStart(2, '0')}`,
        res,
        cls: clsName,
        startAt,
        checkEndAt,
        doneAt,
        isMissed: o === 'missed',
        isBuild: false,
      };
    };

    const buildRes = mode === 'pion'
      ? { res: zh ? '5 个工作区全绿 / 源码树 0.00 MB 残留' : 'All 5 green / 0.00 MB left in checkouts', cls: 'is-ok' }
      : mode === 'rust'
        ? { res: zh ? `工作区残留 ${Number(b.mb).toFixed(2)} MB 构建产物` : `${Number(b.mb).toFixed(2)} MB build artifacts in checkouts`, cls: 'is-warn' }
        : { res: zh ? `${missed} 类错误未拦住 / 按原样交付` : `${missed} classes not caught / ship as written`, cls: 'is-err' };
    const buildCmd = mode === 'pion'
      ? (zh ? '构建 5 工作区 / 共享 CAS' : 'Built 5 checkouts / shared CAS')
      : mode === 'rust'
        ? (zh ? '构建 5 工作区 / 各自 target/' : 'Built 5 checkouts / per-tree target/')
        : (zh ? '构建 5 工作区 / Go 共享缓存' : 'Built 5 checkouts / shared Go cache');

    return {
      mode, zh, ext, cmd, sc, b, checkStr, cacheFmt, finalPill,
      missed, caught,
      pillWarn: missed > 0,
      checkFrac: Math.max(0.04, medMs / maxCheck),
      buildFrac: Math.max(0.08, b.ms / maxBuild),
      cacheFrac: b.mb > 0 ? Math.max(0.06, b.mb / maxMb) : 0,
      cacheHeavy: b.mb > 0,
      isSlow: mode !== 'pion',
      classTimeline,
      steps: [
        stepFor(1),
        stepFor(9),
        stepFor(3),
        { cmd: buildCmd, ms: fmtBuildMs(b.ms), ...buildRes, startAt: sc.Tb, doneAt: sc.Te, isBuild: true },
      ],
    };
  }

  function mountAgentRuntime() {
    if (!awData) return;
    arModel = buildAgentModel(arMode);
    const m = arModel;
    for (const b of $$('[data-ar-mode]')) {
      b.classList.toggle('is-active', b.dataset.arMode === arMode);
    }
    $('#ar-feed-file').textContent = `agent-1 / upload.${m.ext}`;

    $('#ar-wt-list').innerHTML = TASKS.map((wt, idx) => {
      const sel = idx === 0 ? ' is-selected' : '';
      const lbl = m.zh ? wt.zh : wt.en;
      const id = `wt-0${idx + 1}`;
      return `<div class="ar-wt${sel}" data-wt-idx="${idx}">
        <span class="ar-wt-dot"></span>
        <div>
          <div class="ar-wt-top"><span class="ar-wt-name mono">${id} / ${wt.stem}</span><span class="ar-wt-badge mono"></span></div>
          <div class="ar-wt-task">${lbl}</div>
          <div class="ar-wt-prog"><i></i></div>
        </div>
      </div>`;
    }).join('');

    const taskTitle = m.zh
      ? `任务：${TASKS[0].zh} (upload.${m.ext})`
      : `Task: ${TASKS[0].en} (upload.${m.ext})`;
    $('#ar-feed').innerHTML = `<div class="ar-task-bubble">${taskTitle}</div>` + m.steps.map((st, idx) => (
      `<div class="ar-step" data-step-idx="${idx}">
        <div class="ar-step-top mono"><span class="ar-step-cmd">${st.cmd}</span><span class="ar-step-ms">${st.ms}</span></div>
        <div class="ar-step-res">${st.res}</div>
      </div>`
    )).join('');

    $('#ar-checks').innerHTML = awData.classes.map((cls) => {
      const o = cls.by[arMode].outcome;
      const num = String(cls.n).padStart(2, '0');
      const label = m.zh ? cls.short_zh : cls.short_en;
      return `<div class="ar-chk mono" data-ar-class="${cls.key}" data-ar-n="${cls.n}" data-ar-outcome="${o}">
        <span class="ar-chk-name">${num} ${label}</span>
        <span class="ar-chk-st is-pending">…</span>
      </div>`;
    }).join('');

    const lbls = m.zh ? ['检查', '5 工作区', '源码残留'] : ['Check', '5 builds', 'In-tree'];
    $('#ar-bars').innerHTML = `
      <div class="ar-bar-row"><span>${lbls[0]}</span><span class="ar-bar-track"><i style="width:100%" class="${m.isSlow ? 'is-slow' : ''}"></i></span><span class="ar-bar-val">${m.checkStr}</span></div>
      <div class="ar-bar-row"><span>${lbls[1]}</span><span class="ar-bar-track"><i style="width:100%" class="${m.isSlow ? 'is-slow' : ''}"></i></span><span class="ar-bar-val">${fmtBuildMs(m.b.ms)}</span></div>
      <div class="ar-bar-row"><span>${lbls[2]}</span><span class="ar-bar-track"><i style="width:100%" class="${m.cacheHeavy ? 'is-slow' : ''}"></i></span><span class="ar-bar-val">0.00 MB</span></div>
    `;

    arDom = {
      clock: $('#ar-clock'),
      dot: $('#ar-live-dot'),
      pill: $('#ar-feed-pill'),
      cache: $('#ar-cache-val'),
      chkCount: $('#ar-chk-count'),
      wts: $$('#ar-wt-list .ar-wt').map((el) => ({
        el,
        badge: el.querySelector('.ar-wt-badge'),
        bar: el.querySelector('.ar-wt-prog i'),
      })),
      steps: $$('#ar-feed .ar-step').map((el) => ({
        el,
        ms: el.querySelector('.ar-step-ms'),
        res: el.querySelector('.ar-step-res'),
      })),
      chks: $$('#ar-checks .ar-chk').map((el) => ({
        el,
        n: Number(el.dataset.arN),
        st: el.querySelector('.ar-chk-st'),
      })),
      bars: $$('#ar-bars .ar-bar-row').map((el) => ({
        fill: el.querySelector('.ar-bar-track i'),
        val: el.querySelector('.ar-bar-val'),
      })),
    };

    arTime = Math.min(arTime, m.sc.end);
    updateAgentFrame(arTime);
  }

  function updateAgentFrame(tRaw) {
    if (!arModel || !arDom) return;
    const m = arModel;
    const sc = m.sc;
    const zh = m.zh;
    const t = Math.max(0, Math.min(sc.end, tRaw));
    const doneAll = t >= sc.end - 0.85;

    if (arDom.clock) arDom.clock.textContent = `${t.toFixed(1)} s / ${sc.end.toFixed(1)} s`;
    if (arDom.dot) {
      arDom.dot.className = `ar-live-dot ${doneAll ? (m.pillWarn ? 'is-warn' : 'is-ok') : 'is-run'}`;
    }

    if (arDom.pill) {
      let pillText, warn = false;
      if (t < sc.Tb) {
        pillText = zh ? '检查并修复' : 'Checking';
      } else if (t < sc.Te) {
        pillText = zh ? '并行构建中' : 'Building';
      } else if (!doneAll) {
        pillText = zh ? '运行测试' : 'Testing';
      } else {
        pillText = m.finalPill;
        warn = m.pillWarn;
      }
      arDom.pill.textContent = pillText;
      arDom.pill.classList.toggle('is-warn', warn);
    }

    const buildFrac = Math.max(0, Math.min(1, (t - sc.Tb) / Math.max(0.01, sc.Te - sc.Tb)));
    const curMb = m.b.mb * buildFrac;
    if (arDom.cache) {
      arDom.cache.textContent = m.cacheFmt(curMb);
      arDom.cache.classList.toggle('is-heavy', curMb > 0.05);
    }

    // Col 1: 5 parallel worktree lanes with real CAS reuse sweeps
    for (let idx = 0; idx < sc.agents.length; idx++) {
      const ag = sc.agents[idx];
      const w = arDom.wts[idx];
      if (!w) continue;
      const startAt = ag.steps[0].at;
      let prog = 0;
      let cls = idx === 0 ? 'ar-wt is-selected' : 'ar-wt';
      let badge = zh ? '排队' : 'queue';

      if (t < startAt) {
        prog = 0;
      } else if (t < sc.Tb) {
        const cf = Math.max(0, Math.min(1, (t - startAt) / Math.max(0.05, ag.writeEnd - startAt)));
        prog = 0.06 + cf * 0.49;
        cls += ' is-run';
        badge = zh ? '检查中' : 'check';
      } else if (t < ag.built) {
        // 3 build parts: runtime (0.15), packages (0.15), change (0.15)
        const weights = [0.15, 0.15, 0.15];
        let bProg = 0;
        let casFlash = false;
        for (let pi = 0; pi < ag.build.length; pi++) {
          const bp = ag.build[pi];
          if (bp.kind === 'reused') {
            if (t >= bp.s) {
              bProg += weights[pi];
              if (t < bp.s + 0.52) casFlash = true;
            }
          } else if (t >= bp.e) {
            bProg += weights[pi];
          } else if (t > bp.s) {
            bProg += weights[pi] * ((t - bp.s) / Math.max(0.01, bp.e - bp.s));
          }
        }
        prog = 0.55 + bProg;
        if (casFlash) {
          cls += ' is-cas';
          badge = zh ? 'CAS 复用' : 'CAS hit';
        } else {
          cls += ' is-build';
          badge = zh ? '构建中' : 'build';
        }
      } else {
        prog = 1;
        const surfaced = ag.run.surfaces.some((s) => t >= s.at);
        if (surfaced) {
          cls += ' is-warn';
          badge = '⚠';
        } else {
          cls += ' is-ok';
          badge = '✓';
        }
      }
      w.el.className = cls;
      w.badge.textContent = badge;
      w.bar.style.transform = `scaleX(${prog.toFixed(4)})`;
    }

    // Col 2: Agent 1 live execution feed
    for (let i = 0; i < m.steps.length; i++) {
      const st = m.steps[i];
      const d = arDom.steps[i];
      if (!d) continue;
      if (t < st.startAt) {
        d.el.className = 'ar-step';
        d.ms.textContent = st.isBuild ? '0 ms' : st.ms;
        d.res.className = 'ar-step-res is-idle';
        d.res.textContent = zh ? '等待执行…' : 'Queued…';
      } else if (st.isMissed && t >= st.checkEndAt && t < st.doneAt) {
        d.el.className = 'ar-step is-shown';
        d.ms.textContent = st.ms;
        d.res.className = 'ar-step-res is-idle';
        d.res.textContent = zh ? '未报错（静默放行）' : 'No compiler error (slipped past)';
      } else if (t < st.doneAt) {
        d.el.className = 'ar-step is-active';
        if (st.isBuild) {
          d.ms.textContent = fmtBuildMs(m.b.ms * buildFrac);
          d.res.className = 'ar-step-res is-live';
          d.res.textContent = zh
            ? (m.mode === 'pion' ? '共享全局 CAS 并行构建中…' : '5 个工作区独立编译中…')
            : (m.mode === 'pion' ? 'Building 5 checkouts via shared CAS…' : 'Compiling 5 checkouts…');
        } else {
          d.ms.textContent = st.ms;
          d.res.className = 'ar-step-res is-live';
          d.res.textContent = zh ? '编译器检查并生成改法…' : 'Checking & computing fix-it…';
        }
      } else {
        d.el.className = 'ar-step is-shown';
        d.ms.textContent = st.ms;
        d.res.className = `ar-step-res ${st.cls}`;
        d.res.textContent = st.res;
      }
    }

    // Col 3: 12 checks synced 1:1 with plan() timestamps + 3 scaleX() comparison bars
    const stText = zh
      ? { fixed: '已自动修复', offered: '提供改法', nofix: '需重试', missed: '未拦住' }
      : { fixed: 'fixed', offered: 'offered', nofix: 'retry', missed: 'not caught' };
    let caughtNow = 0;
    for (const row of arDom.chks) {
      const info = m.classTimeline[row.n];
      const vis = !!(info && t >= info.showAt);
      if (vis && info.outcome !== 'missed') caughtNow++;
      row.el.classList.toggle('is-pending', !vis);
      row.st.className = `ar-chk-st is-${vis ? info.outcome : 'pending'}`;
      row.st.textContent = vis ? stText[info.outcome] : '…';
    }
    if (arDom.chkCount) arDom.chkCount.textContent = `${caughtNow}/12`;

    const checkGrowth = Math.max(0, Math.min(1, t / Math.max(0.2, sc.Tb)));
    if (arDom.bars.length === 3) {
      arDom.bars[0].fill.style.transform = `scaleX(${(m.checkFrac * checkGrowth).toFixed(4)})`;
      arDom.bars[0].val.textContent = checkGrowth > 0.05 ? m.checkStr : '0 ms';
      arDom.bars[1].fill.style.transform = `scaleX(${(m.buildFrac * buildFrac).toFixed(4)})`;
      arDom.bars[1].val.textContent = buildFrac > 0.01 ? fmtBuildMs(m.b.ms * buildFrac) : '0 ms';
      arDom.bars[2].fill.style.transform = `scaleX(${(m.cacheFrac * buildFrac).toFixed(4)})`;
      arDom.bars[2].val.textContent = `${curMb.toFixed(2)} MB`;
    }
  }

  function stopAgentLoop() {
    if (arRafId) {
      cancelAnimationFrame(arRafId);
      arRafId = 0;
    }
  }

  function startAgentLoop() {
    if (arRafId || !arModel || !arInView || document.hidden || isReducedMotion() || arManualHold) return;
    arLastFrameMs = performance.now();
    const tick = (now) => {
      arRafId = 0;
      if (!arModel || !arInView || document.hidden || isReducedMotion() || arManualHold) return;
      const dt = Math.min(0.05, Math.max(0.001, (now - arLastFrameMs) / 1000));
      arLastFrameMs = now;
      const loopDur = arModel.sc.end + 0.9;
      arTime += dt;
      if (arTime >= loopDur) arTime = 0;
      updateAgentFrame(arTime);
      arRafId = requestAnimationFrame(tick);
    };
    arRafId = requestAnimationFrame(tick);
  }

  function setAgentMode(mode, replay = true) {
    arMode = ['pion', 'rust', 'go'].includes(mode) ? mode : 'pion';
    arManualHold = false;
    stopAgentLoop();
    mountAgentRuntime();
    if (isReducedMotion() || !replay) {
      arTime = arModel ? arModel.sc.end : 0;
      updateAgentFrame(arTime);
    } else {
      arTime = 0;
      arHasAutoStarted = true;
      updateAgentFrame(0);
      startAgentLoop();
    }
  }

  for (const b of $$('[data-ar-mode]')) {
    b.addEventListener('click', () => setAgentMode(b.dataset.arMode, true));
  }
  $('#btn-ar-replay').addEventListener('click', () => setAgentMode(arMode, true));

  // Initial mount at final state (so pre-scroll contrast/no-JS parity is crisp); starts from 0.0s on scroll into view
  mountAgentRuntime();
  if (arModel) {
    arTime = arModel.sc.end;
    updateAgentFrame(arTime);
  }

  const chassisWrap = $('#laptop-chassis-wrap');
  if (chassisWrap && typeof IntersectionObserver !== 'undefined') {
    const arObs = new IntersectionObserver((entries) => {
      const vis = entries.some((e) => e.isIntersecting);
      arInView = vis;
      if (vis && !isReducedMotion() && !arManualHold) {
        if (!arHasAutoStarted) {
          arHasAutoStarted = true;
          arTime = 0;
          updateAgentFrame(0);
        }
        startAgentLoop();
      } else {
        stopAgentLoop();
      }
    }, { threshold: 0.2 });
    arObs.observe(chassisWrap);
  }
  document.addEventListener('visibilitychange', () => {
    if (document.hidden) stopAgentLoop();
    else startAgentLoop();
  });
  if (reducedMotionMQ && reducedMotionMQ.addEventListener) {
    reducedMotionMQ.addEventListener('change', () => {
      if (isReducedMotion()) {
        stopAgentLoop();
        if (arModel) { arTime = arModel.sc.end; updateAgentFrame(arTime); }
      } else {
        startAgentLoop();
      }
    });
  }

  // ── Subtle Anti-Reflective Glass Sheen on Front-Facing Laptop ───────────
  const glassGlare = $('#laptop-glass-glare');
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

  // ── Section 04: Equal-Size Real Software Horizontal Carousel ────────────
  const swTrack = $('#sw-track');
  const swPrev = $('#btn-sw-prev');
  const swNext = $('#btn-sw-next');
  function syncSwNav() {
    if (!swTrack || !swPrev || !swNext) return;
    const maxScroll = Math.max(0, swTrack.scrollWidth - swTrack.clientWidth);
    swPrev.disabled = swTrack.scrollLeft <= 2;
    swNext.disabled = swTrack.scrollLeft >= maxScroll - 2;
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
    if (isReducedMotion() || (info && (info.webgl === false || info.reducedMotion))) {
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

  const readyPromise = (async () => {
    heroCtrl = await mountHeroSculpture({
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
    syncScrollState();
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
    setSplit: (p) => setSplit(p),
    setAgentMode: (m, replay = true) => setAgentMode(m, replay),
    setAgentProgress: (p) => {
      arManualHold = true;
      stopAgentLoop();
      if (arModel) {
        arTime = Math.max(0, Math.min(1, p)) * arModel.sc.end;
        updateAgentFrame(arTime);
      }
    },
    setAgentTime: (sec) => {
      arManualHold = true;
      stopAgentLoop();
      if (arModel) {
        arTime = Math.max(0, Math.min(arModel.sc.end, sec));
        updateAgentFrame(arTime);
      }
    },
    stepHero: (dt = 1 / 60) => heroCtrl && heroCtrl.stepDeterministic(dt),
    getStats: () => ({
      hero: heroCtrl ? heroCtrl.getStats() : null,
      lang: currentLang,
      splitPct,
      arMode,
      arTime: +arTime.toFixed(3),
      arEnd: arModel ? arModel.sc.end : 0,
      arRafActive: arRafId !== 0,
    }),
  };
}
