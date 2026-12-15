import { mountHeroSculpture } from './sculpture-hero.mjs?v=__ASSETS_VER__';
import { TASKS, EXT, BUILD_CMD, plan } from './at-work-scene.mjs?v=__ASSETS_VER__';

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

  // ── Section 02: 60fps live run of 5 parallel worktrees driven by at-work-scene.mjs plan() ──
  const fmtMs = (ms) => (ms >= 1000 ? `${(ms / 1000).toFixed(2)} s` : `${ms.toFixed(1)} ms`);
  const clamp01 = (x) => Math.max(0, Math.min(1, x));

  function buildAgentModel(mode) {
    const zh = currentLang === 'zh';
    const sc = plan(awData, mode);
    const b = awData.build[mode];
    const pion = awData.build.pion;
    const incr = awData.incr_ms[mode];
    const cold = awData.cold_ms[mode];
    const langs = ['pion', 'rust', 'go'];
    const maxBuild = Math.max(...langs.map((l) => awData.build[l].ms));
    const maxIncr = Math.max(...langs.map((l) => awData.incr_ms[l]));
    const maxMb = Math.max(...langs.map((l) => awData.build[l].mb), 0.01);
    const shared = mode !== 'rust';
    const mbStr = `${b.mb.toFixed(2)} MB`;
    const slower = (b.ms / pion.ms).toFixed(1);

    let finalPill, pillWarn = false;
    if (b.mb > 0) { finalPill = zh ? `残留 ${mbStr}` : `${mbStr} target/`; pillWarn = true; }
    else if (mode !== 'pion') finalPill = zh ? `慢 ${slower} 倍` : `${slower}× slower`;
    else finalPill = zh ? `源码树 ${mbStr}` : `${mbStr} in-tree`;

    // When the shared parts are in place in every worktree.
    const partsDone = Math.max(...sc.agents.flatMap((ag) => ag.build.filter((p) => p.part !== 'change').map((p) => p.e)));
    const builtOnce = (part) => sc.agents.filter((ag) => ag.build.some((p) => p.part === part && p.kind === 'built')).length;
    const reusedOf = (part) => sc.agents.filter((ag) => ag.build.some((p) => p.part === part && p.kind === 'reused')).length;
    const partValue = (part) => {
      if (mode === 'rust') return zh ? `重复编 ${builtOnce(part)} 次` : `${builtOnce(part)}× rebuilt`;
      if (mode === 'go') return zh ? '已缓存' : 'cached';
      return zh ? `${builtOnce(part)} 编 / ${reusedOf(part)} 复用` : `${builtOnce(part)} built / ${reusedOf(part)} hit`;
    };
    const dirsLeft = b.mb > 0 ? sc.agents.length : 0;
    const rows = [
      { key: 'runtime', name: zh ? '运行库编译' : 'Runtime build', value: partValue('runtime'), cls: shared ? 'is-good' : 'is-warn', at: partsDone },
      { key: 'pkgs', name: zh ? '公共依赖' : 'Shared pkgs', value: partValue('packages'), cls: shared ? 'is-good' : 'is-warn', at: partsDone },
      { key: 'lock', name: zh ? '构建锁等待' : 'Lock wait', value: mode === 'rust' ? (zh ? '各自目录' : 'per-tree') : mode === 'go' ? (zh ? '共享缓存' : 'shared') : (zh ? '无锁' : 'lock-free'), cls: mode === 'rust' ? 'is-mid' : 'is-good', at: sc.Tb },
      { key: 'target', name: zh ? '工作区产物' : 'target/ dirs', value: `${dirsLeft} (${mbStr})`, cls: b.mb > 0 ? 'is-warn' : 'is-good', at: sc.Te },
      { key: 'incr', name: zh ? '5 万行改一行' : '1-line edit', value: fmtMs(incr), cls: incr > awData.incr_ms.pion ? 'is-warn' : 'is-good', at: sc.Tie },
      { key: 'cold', name: zh ? '5 万行冷构建' : '50k cold', value: fmtMs(cold), cls: cold > awData.cold_ms.pion ? 'is-warn' : 'is-good', at: sc.Tie },
    ];

    const partRes = mode === 'pion'
      ? (zh ? 'CAS 只编一次 / 4 个工作区无锁复用' : 'Built once in CAS / 4 worktrees reuse lock-free')
      : mode === 'rust'
        ? (zh ? '在 5 个独立 target/ 中重复编译 5 次' : 'Rebuilt 5× in separate target/ dirs')
        : (zh ? '共享 GOCACHE / 跨工作区复用' : 'Shared GOCACHE / reused across checkouts');
    const buildRes = b.mb > 0
      ? (zh ? `5 个全部完成 / target/ 残留 ${mbStr}` : `All 5 built / ${mbStr} in target/ dirs`)
      : mode === 'pion'
        ? (zh ? `5 个全部完成 / 源码树 ${mbStr} 残留` : `All 5 built / ${mbStr} left in checkouts`)
        : (zh ? `5 个全部完成 / 比 Pion 慢 ${slower} 倍` : `All 5 built / ${slower}× slower than Pion`);
    const steps = [
      { cmd: zh ? '5 个 git 工作区就绪' : '5 git worktrees active', startAt: sc.agents[0].steps[0].at, doneAt: Math.max(...sc.agents.map((ag) => ag.writeEnd)), kind: 'edit',
        live: zh ? '5 个模块并行修改中…' : 'Editing 5 modules in parallel…', res: zh ? '5 个模块并行修改完成' : '5 modules edited in parallel', cls: 'is-ok' },
      { cmd: zh ? '共享运行库与依赖' : 'Shared runtime & packages', startAt: sc.Tb, doneAt: partsDone, kind: 'parts',
        tag: mode === 'pion' ? 'CAS' : mode === 'rust' ? 'target/' : 'GOCACHE',
        live: shared ? (zh ? '内容寻址复用中…' : 'Reusing by content hash…') : (zh ? '每个工作区各编一遍…' : 'Every worktree compiles its own copy…'),
        res: partRes, cls: shared ? 'is-ok' : 'is-warn' },
      { cmd: zh ? '5 工作区并行构建' : '5-checkout parallel build', startAt: sc.Tb, doneAt: sc.Te, kind: 'build',
        live: zh ? '5 个工作区同时构建中…' : 'Building 5 checkouts at once…', res: buildRes, cls: b.mb > 0 ? 'is-warn' : 'is-ok' },
      { cmd: zh ? '5 万行改一行增量构建' : '50k-LOC 1-line incremental', startAt: sc.Ti, doneAt: sc.Tie, kind: 'incr',
        live: zh ? `${BUILD_CMD[mode]} 增量重建中…` : `${BUILD_CMD[mode]}…`, res: zh ? 'release 二进制已重建 / 可进 CI' : 'Release binary rebuilt / Ready for CI', cls: 'is-ok' },
    ];

    return {
      mode, zh, sc, b, incr, rows, steps, finalPill, pillWarn,
      buildFrac: Math.max(0.06, b.ms / maxBuild),
      incrFrac: Math.max(0.06, incr / maxIncr),
      cacheFrac: b.mb > 0 ? Math.max(0.06, b.mb / maxMb) : 0,
      buildSlow: b.ms > pion.ms,
      incrSlow: incr > awData.incr_ms.pion,
      casWin: Math.min(0.35, sc.dur * 0.4),
    };
  }

  function mountAgentRuntime() {
    if (!awData) return;
    arModel = buildAgentModel(arMode);
    const m = arModel;
    for (const b of $$('[data-ar-mode]')) {
      b.classList.toggle('is-active', b.dataset.arMode === arMode);
    }
    $('#ar-feed-file').textContent = m.zh ? `5 工作区 / .${EXT[arMode]}` : `5 worktrees / .${EXT[arMode]}`;

    $('#ar-wt-list').innerHTML = TASKS.map((wt, idx) => (
      `<div class="ar-wt" data-wt-idx="${idx}">
        <span class="ar-wt-dot"></span>
        <div>
          <div class="ar-wt-top"><span class="ar-wt-name mono">wt-0${idx + 1} / ${wt.stem}</span><span class="ar-wt-badge mono"></span></div>
          <div class="ar-wt-task">${m.zh ? wt.zh : wt.en}</div>
          <div class="ar-wt-prog"><i></i></div>
        </div>
      </div>`
    )).join('');

    $('#ar-feed').innerHTML = m.steps.map((st, idx) => (
      `<div class="ar-step" data-step-idx="${idx}">
        <div class="ar-step-top mono"><span class="ar-step-cmd">${st.cmd}</span><span class="ar-step-ms"></span></div>
        <div class="ar-step-res"></div>
      </div>`
    )).join('');

    $('#ar-checks').innerHTML = m.rows.map((r) => (
      `<div class="ar-chk mono" data-ar-row="${r.key}"><span class="ar-chk-name">${r.name}</span><span class="ar-chk-st"></span></div>`
    )).join('');

    const lbls = m.zh ? ['5 工作区', '改一行', '源码残留'] : ['5 builds', '1-line edit', 'In-tree'];
    $('#ar-bars').innerHTML = `
      <div class="ar-bar-row"><span>${lbls[0]}</span><span class="ar-bar-track"><i style="width:100%" class="${m.buildSlow ? 'is-slow' : ''}"></i></span><span class="ar-bar-val"></span></div>
      <div class="ar-bar-row"><span>${lbls[1]}</span><span class="ar-bar-track"><i style="width:100%" class="${m.incrSlow ? 'is-slow' : ''}"></i></span><span class="ar-bar-val"></span></div>
      <div class="ar-bar-row"><span>${lbls[2]}</span><span class="ar-bar-track"><i style="width:100%" class="${m.cacheFrac > 0 ? 'is-slow' : ''}"></i></span><span class="ar-bar-val"></span></div>
    `;

    arDom = {
      clock: $('#ar-clock'),
      dot: $('#ar-live-dot'),
      pill: $('#ar-feed-pill'),
      cache: $('#ar-cache-val'),
      wts: $$('#ar-wt-list .ar-wt').map((el) => ({ el, badge: el.querySelector('.ar-wt-badge'), bar: el.querySelector('.ar-wt-prog i') })),
      steps: $$('#ar-feed .ar-step').map((el) => ({ el, ms: el.querySelector('.ar-step-ms'), res: el.querySelector('.ar-step-res') })),
      rows: $$('#ar-checks .ar-chk').map((el) => ({ el, st: el.querySelector('.ar-chk-st') })),
      bars: $$('#ar-bars .ar-bar-row').map((el) => ({ fill: el.querySelector('.ar-bar-track i'), val: el.querySelector('.ar-bar-val') })),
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
    const done = t >= sc.Tie;
    const buildFrac = clamp01((t - sc.Tb) / Math.max(0.001, sc.Te - sc.Tb));
    const incrFrac = clamp01((t - sc.Ti) / Math.max(0.001, sc.Tie - sc.Ti));

    if (arDom.clock) arDom.clock.textContent = `${t.toFixed(1)} s / ${sc.end.toFixed(1)} s`;
    if (arDom.dot) arDom.dot.className = `ar-live-dot ${done ? (m.pillWarn ? 'is-warn' : 'is-ok') : 'is-run'}`;
    if (arDom.pill) {
      let text, warn = false;
      if (t < sc.Tb) text = zh ? '编辑中' : 'Editing';
      else if (t < sc.Te) text = zh ? '并行构建中' : 'Building';
      else if (!done) text = zh ? '增量构建' : 'Incremental';
      else { text = m.finalPill; warn = m.pillWarn; }
      arDom.pill.textContent = text;
      arDom.pill.classList.toggle('is-warn', warn);
    }
    const curMb = m.b.mb * buildFrac;
    if (arDom.cache) {
      arDom.cache.textContent = `${curMb.toFixed(2)} MB`;
      arDom.cache.classList.toggle('is-heavy', curMb > 0.05);
    }

    // Col 1: the five worktrees
    for (let idx = 0; idx < sc.agents.length; idx++) {
      const ag = sc.agents[idx];
      const w = arDom.wts[idx];
      if (!w) continue;
      const edit = ag.steps[0];
      const incrStep = ag.steps.find((s) => s.kind === 'incr');
      let prog = 0, cls = 'ar-wt', badge = zh ? '排队' : 'queue';
      if (t < edit.at) {
        prog = 0;
      } else if (t < sc.Tb) {
        prog = 0.04 + 0.36 * clamp01((t - edit.at) / edit.dur);
        cls += ' is-run';
        badge = zh ? '编辑' : 'edit';
      } else if (t < ag.built) {
        let bp = 0, hit = false;
        for (const part of ag.build) {
          if (part.kind === 'reused') {
            if (t >= part.s) { bp += 1 / 3; if (t < part.s + m.casWin) hit = true; }
          } else if (t >= part.e) bp += 1 / 3;
          else if (t > part.s) bp += (t - part.s) / Math.max(0.001, part.e - part.s) / 3;
        }
        prog = 0.4 + 0.45 * bp;
        cls += hit ? ' is-cas' : ' is-build';
        badge = hit
          ? (m.mode === 'pion' ? (zh ? 'CAS 命中' : 'CAS hit') : (zh ? '缓存命中' : 'cache hit'))
          : (zh ? '构建' : 'build');
      } else if (incrStep && t >= incrStep.at && t < incrStep.at + incrStep.dur) {
        prog = 0.85 + 0.15 * clamp01((t - incrStep.at) / Math.max(0.001, incrStep.dur));
        cls += ' is-run';
        badge = zh ? '增量' : 'incr';
      } else {
        prog = incrStep && t < incrStep.at ? 0.85 : 1;
        cls += ' is-ok';
        badge = '✓';
      }
      w.el.className = cls;
      w.badge.textContent = badge;
      w.bar.style.transform = `scaleX(${prog.toFixed(4)})`;
    }

    // Col 2: the four stages of the run
    for (let i = 0; i < m.steps.length; i++) {
      const st = m.steps[i];
      const d = arDom.steps[i];
      if (!d) continue;
      let msText;
      if (st.kind === 'edit') msText = `${sc.agents.filter((ag) => t >= ag.writeEnd).length}/5`;
      else if (st.kind === 'parts') msText = st.tag;
      else if (st.kind === 'build') msText = buildFrac > 0 ? fmtBuildMs(m.b.ms * buildFrac) : '0 ms';
      else msText = incrFrac > 0 ? fmtMs(m.incr * incrFrac) : '0.0 ms';
      d.ms.textContent = msText;
      if (t < st.startAt) {
        d.el.className = 'ar-step';
        d.res.className = 'ar-step-res is-idle';
        d.res.textContent = zh ? '等待中…' : 'Queued…';
      } else if (t < st.doneAt) {
        d.el.className = 'ar-step is-active';
        d.res.className = 'ar-step-res is-live';
        d.res.textContent = st.live;
      } else {
        d.el.className = 'ar-step is-shown';
        d.res.className = `ar-step-res ${st.cls}`;
        d.res.textContent = st.res;
      }
    }

    // Col 3: six cache and speed rows + three scaleX() bars
    for (let i = 0; i < m.rows.length; i++) {
      const r = m.rows[i];
      const d = arDom.rows[i];
      if (!d) continue;
      const vis = t >= r.at;
      d.el.classList.toggle('is-pending', !vis);
      d.st.className = `ar-chk-st ${vis ? r.cls : 'is-pending'}`;
      d.st.textContent = vis ? r.value : '…';
    }
    if (arDom.bars.length === 3) {
      arDom.bars[0].fill.style.transform = `scaleX(${(m.buildFrac * buildFrac).toFixed(4)})`;
      arDom.bars[0].val.textContent = buildFrac > 0 ? fmtBuildMs(m.b.ms * buildFrac) : '0 ms';
      arDom.bars[1].fill.style.transform = `scaleX(${(m.incrFrac * incrFrac).toFixed(4)})`;
      arDom.bars[1].val.textContent = incrFrac > 0 ? fmtMs(m.incr * incrFrac) : '0.0 ms';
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
      wtStep,
      arMode,
      arTime: +arTime.toFixed(3),
      arEnd: arModel ? arModel.sc.end : 0,
      arRafActive: arRafId !== 0,
    }),
  };
}
