// "At work": five agents in one repository, replayed with Pion, Rust or Go. The interface is
// illustrative; every check result and time comes from the page's #aw-data block, which the generator
// writes from benchmarks/agent_eval/results.json and the five-checkout build table (site/src/agents.pion).
// The generator also writes Pion's end state into the page, so the section reads without this script;
// the script rebuilds the window in the page's language and plays it as a pure function of t.
// ?mode=rust|go picks the starting mode and ?capture=1 holds t at 0 for the frame checker (at_work_frames.mjs).
import { plan, CHECK, PACE } from './at-work-scene.mjs';

export async function initAtWork({ getLang, langHooks, still }) {
  const root = document.getElementById('aw');
  const dataEl = document.getElementById('aw-data');
  if (!root || !dataEl) return;
  const data = JSON.parse(dataEl.textContent);
  const Q = new URLSearchParams(location.search);
  let LANG = getLang();
  const NAME = n => data.classes[n - 1][LANG];
  const BUILDCMD = { pion: 'pionc build', rust: 'cargo build', go: 'go build' };
  const TESTCMD = { pion: 'pionc test', rust: 'cargo test', go: 'go test' };
  const TT = {
    en: {
      eyebrow: 'At work', title1: 'Five agents, one repository.', title2: 'Mistakes fixed before anything runs.',
      lede: 'The compiler catches what an agent got wrong and writes the fix. Work one agent has built, the others reuse.',
      underH: 'Same five tasks, measured', sameJob: 'Replay in',
      note: 'Interface is illustrative. Check results and times: benchmarks/agent_eval. Build times and sizes: the five-worktree build on this page.',
      workspaces: 'Workspaces', cacheL: 'Build output', cacheIn: 'in worktrees', shared: 'shared cache', follow: 'Ask for a follow-up',
      task: 'Add retry with backoff to uploads, and keep the tests passing.',
      intro: "I'll wrap the upload call in a retry loop with backoff, then check and test it.",
      explored: ['Explored', '3 files'], edited: 'Edited', editing: 'Editing', ran: 'Ran', running: 'Running', thought: 'Thought', thinking: 'Thinking',
      mistake: n => ['1 mistake', n], errNoFix: n => ['1 error', n, 'no fix offered'],
      tailMistake: '1 mistake', tailNoErr: 'no errors', tailNoFix: 'no fix', tailPassed: 'passed',
      tailReused: 'Cache hit',
      fixedBy: 'Auto-fixed', offeredBy: 'Fix offered',
      notCaught: n => ['not caught', n, 'ships as written'],
      sumOk: 'Done. Uploads now retry with backoff, and the tests pass.',
      b_caughtFixed: k => `${k} mistakes caught by the compiler and fixed before anything ran`,
      b_caughtNoFix: k => `${k} mistakes caught without a fix; I rewrote them myself`,
      b_found: k => `${k} mistake${k > 1 ? 's' : ''} not caught: ${k > 1 ? 'they ship' : 'it ships'} as written`,
      b_cache: 'Nothing written to this worktree: builds live in the shared cache',
      b_tree: 'Build output written into this worktree',
      checks: 'Checks', caughtBefore: 'caught before running', atRun: k => `${k} not caught`,
      st: { writing: 'writing', checking: 'checking', building: 'building', ready: 'ready', warn: 'not caught' },
      r_caught: ['caught', ''], r_fixed: ms => ['fixed', `${ms} ms`], r_offered: ms => ['fix offered', `${ms} ms`], r_nofix: ['no fix', 'retrying'], r_retried: ['no fix', 'retried'], r_found: ['not caught', ''],
      build: 'Build', parts: ['runtime', 'packages', 'change'],
      cap: ['<b>Runtime</b> built by agent 1, reused by four', '<b>Packages</b> built by agent 3, reused by four', 'Shared parts <b>built once</b>, reused by the rest'], capOther: 'Five worktrees building',
      ready: k => `${k} ready to merge`, failing: k => `${k} not caught`,
      g1: 'Caught before running', g2: 'All five built', g3: 'Left in the worktrees', withFix: 'with a fix',
      colAgent: 'agent', colMistake: 'mistake', colResult: 'result', legFix: 'caught, with a fix', legNoFix: 'caught, no fix',
    },
    zh: {
      eyebrow: '工作现场', title1: '五个 agent，一个仓库。', title2: '错在运行前就改好。',
      lede: '编译器找出 agent 写错的地方，并把改法写好。一个 agent 构建过的部分，其余 agent 直接复用。',
      underH: '同样五个任务的实测', sameJob: '换成',
      note: '界面为示意。检查结果与耗时来自 benchmarks/agent_eval；构建时间与体积来自本页的五份 worktree 构建基准。',
      workspaces: '工作区', cacheL: '构建产物', cacheIn: '留在工作目录里', shared: '共享缓存', follow: '继续追问…',
      task: '给上传加带退避的重试，测试要保持通过。',
      intro: '我会给上传调用包一层带退避的重试，然后检查并跑测试。',
      explored: ['看了', '3 个文件'], edited: '改了', editing: '正在改', ran: '运行', running: '正在运行', thought: '想了一下', thinking: '思考中',
      mistake: n => ['1 处错误', n], errNoFix: n => ['1 处错误', n, '没给改法'],
      tailMistake: '1 处错误', tailNoErr: '没有错误', tailNoFix: '没给改法', tailPassed: '通过',
      tailReused: '缓存命中',
      fixedBy: '已自动改好', offeredBy: '给出改法',
      notCaught: n => ['没拦住', n, '原样放行'],
      sumOk: '完成。上传失败会带退避重试，测试通过。',
      b_caughtFixed: k => `${k} 处错误被编译器拦下，并在运行前改好`,
      b_caughtNoFix: k => `${k} 处错误被拦下但没给改法，我自己重写了`,
      b_found: k => `${k} 处错误没拦住，原样放行`,
      b_cache: '工作目录里没有写入任何构建产物，都在共享缓存里',
      b_tree: '构建产物写进了这个工作目录',
      checks: '检查', caughtBefore: '运行前拦下', atRun: k => `${k} 个没拦住`,
      st: { writing: '编写中', checking: '检查中', building: '构建中', ready: '可合并', fails: '运行出错' },
      r_caught: ['已拦下', ''], r_fixed: ms => ['已改好', `${ms} ms`], r_offered: ms => ['给出改法', `${ms} ms`], r_nofix: ['没给改法', '重试中'], r_retried: ['没给改法', '已重试'], r_found: ['没拦住', ''],
      build: '构建', parts: ['运行时', '依赖包', '本次改动'],
      cap: ['<b>运行时</b>：agent 1 构建，其余四个复用', '<b>依赖包</b>：agent 3 构建，其余四个复用', '共享的部分<b>只构建一次</b>，其余直接复用'], capOther: '五个工作目录在构建',
      ready: k => `${k} 个可合并`, failing: k => `${k} 处错误没拦住`,
      g1: '运行前拦下', g2: '五个全部编完', g3: '留在工作目录里', withFix: '带改法',
      colAgent: 'agent', colMistake: '错误', colResult: '结果', legFix: '拦下并带改法', legNoFix: '拦下但没给改法',
    },
  };
  let T = TT[LANG];

  // ---------- helpers ----------
  const clamp = (x, a = 0, b = 1) => Math.min(b, Math.max(a, x));
  const ease = x => 1 - Math.pow(1 - clamp(x), 3);
  const io = x => { x = clamp(x); return x < 0.5 ? 4 * x * x * x : 1 - Math.pow(-2 * x + 2, 3) / 2; };
  const el = (tag, cls, html) => { const e = document.createElement(tag); if (cls) e.className = cls; if (html != null) e.innerHTML = html; return e; };
  const parts = (arr, cls) => arr.map((x, i) => `<span class="${cls}${i === 1 ? ' pn' : ''}">${esc(x)}</span>`).join('');
  const esc = s => String(s).replace(/&/g, '&amp;').replace(/</g, '&lt;');
  const group = n => n.toLocaleString('en-US');
  const fmtMs = v => (Math.round(v * 10) / 10).toFixed(1);
  const fmtMB = v => v === 0 ? '0' : v.toFixed(1);
  const SVG = {
    spin: '<svg viewBox="0 0 16 16"><circle cx="8" cy="8" r="6" fill="none" stroke="rgba(var(--ink-rgb), 0.14)" stroke-width="1.6"/><path class="arc" d="M8 2a6 6 0 0 1 6 6" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round"/></svg>',
    ok: '<svg viewBox="0 0 16 16"><circle cx="8" cy="8" r="7" style="fill:color-mix(in srgb, var(--ok) 16%, transparent)"/><path d="M5 8.2l2 2 4-4.4" fill="none" style="stroke:var(--ok)" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round"/></svg>',
    bad: '<svg viewBox="0 0 16 16"><circle cx="8" cy="8" r="7" style="fill:color-mix(in srgb, var(--hot) 16%, transparent)"/><path d="M5.8 5.8l4.4 4.4M10.2 5.8l-4.4 4.4" fill="none" style="stroke:var(--hot)" stroke-width="1.6" stroke-linecap="round"/></svg>',
    dot: '<svg viewBox="0 0 14 14"><circle cx="7" cy="7" r="2.2" fill="rgba(var(--ink-rgb), 0.28)"/></svg>',
    file: '<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.3"><path d="M4 1.75h5.25L12.5 5v9.25H4z" stroke-linejoin="round"/><path d="M9 1.75V5.25h3.5" stroke-linejoin="round"/></svg>',
    warn: '<svg viewBox="0 0 16 16"><circle cx="8" cy="8" r="7" style="fill:color-mix(in srgb, var(--hot) 16%, transparent)"/><path d="M8 4.6v4.2" style="stroke:var(--hot)" stroke-width="1.7" stroke-linecap="round"/><circle cx="8" cy="11.2" r="1" style="fill:var(--hot)"/></svg>',
    bang: '<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round"><path d="M8 3.5v6"/><path d="M8 12.4v.1"/></svg>',
    check: '<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round"><path d="M3.5 8.3l3 3 6-6.6"/></svg>',
    cross: '<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round"><path d="M4.5 4.5l7 7M11.5 4.5l-7 7"/></svg>',
    up: '<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round"><path d="M8 13V3.5M3.75 7.5L8 3.25l4.25 4.25"/></svg>',
  };

  // Swap: changing text leaves, then the new text arrives (never both in one frame)
  function makeSwap(host) { const a = el('span'), b = el('span'); host.append(a, b); return { a, b }; }
  function setSwap(sw, events, t) {
    let k = -1; for (let i = 0; i < events.length; i++) if (t >= events[i].at) k = i;
    const D = 0.22, cur = k >= 0 ? events[k] : null, prev = k > 0 ? events[k - 1] : null;
    const raw = cur ? clamp((t - cur.at) / D) : 1;
    const put = (s, ev, y, o) => {
      const html = ev ? (ev.html ?? esc(ev.text)) : '', cls = ev ? ev.cls || '' : '';
      if (s._h !== html) { s.innerHTML = html; s._h = html; }
      if (s._c !== cls) { s.className = cls; s._c = cls; }
      s.style.transform = `translateY(${y}%)`; s.style.opacity = o;
    };
    if (!prev) { put(sw.a, cur, (1 - ease(raw)) * 50, cur ? ease(raw) : 0); put(sw.b, null, 0, 0); return; }
    const pOut = ease(clamp(raw * 2)), pIn = ease(clamp(raw * 2 - 1));
    put(sw.b, raw < 0.5 ? prev : null, -pOut * 60, raw < 0.5 ? 1 - pOut : 0);
    put(sw.a, cur, (1 - pIn) * 60, raw < 0.5 ? 0 : pIn);
  }

  // ---------- scene ----------
  const cmpHost = document.getElementById('aw-cmp');
  const segBtns = Array.from(document.querySelectorAll('.aw-seg button'));
  let P, V, mode, curT = 0, onBuild = null;

  function stateOf(ag, t) {
    if (t >= ag.run.at) return ag.run.surfaces.length ? 'warn' : 'ready';
    return 'busy';
  }

  function build(m) {
    mode = m;
    P = plan(data, mode);
    root.innerHTML = '';
    segBtns.forEach(b => { b.classList.toggle('is-on', b.dataset.mode === mode); b.setAttribute('aria-pressed', String(b.dataset.mode === mode)); });
    const ag0 = P.agents[0];
    // title bar
    const title = el('div', 'aw-title');
    title.append(el('div', 'aw-dots', '<i></i><i></i><i></i>'),
      el('div', 'aw-crumb', `<b>pion-app</b><span class="sl">/</span><span class="mono">${ag0.task.branch}</span>`));
    const pillSlot = el('div', 'aw-pill-slot'); const pill = el('span', 'aw-pill'); pillSlot.append(pill); title.append(pillSlot);
    const body = el('div', 'aw-body');
    // left
    const left = el('div', 'aw-col aw-left');
    left.append(el('div', 'aw-h', `<span>${T.workspaces}</span><em>5</em>`));
    const ws = el('div', 'aw-ws');
    const wsRows = P.agents.map((ag, a) => {
      const r = el('div', 'aw-wr' + (a === 0 ? ' is-sel' : ''));
      const ic = el('div', 'aw-ico', SVG.spin + SVG.ok + SVG.warn);
      const mid = el('div', '', `<span class="no">${a + 1}</span><div class="nm">${esc(ag.task[LANG])}</div><div class="br">${ag.task.branch}</div>`);
      r.append(ic, mid); ws.append(r);
      const [sp, ok, bad] = ic.querySelectorAll('svg');
      // status words, only where they change
      const ev = [{ at: -1, text: T.st.writing, cls: 'c-dim' }];
      ag.steps.forEach(s => { if (s.kind === 'check') { ev.push({ at: s.at, text: T.st.checking, cls: 'c-dim' }); ev.push({ at: s.at + s.dur, text: T.st.writing, cls: 'c-dim' }); } });
      const evs = ev.filter(e => e.at < P.Tb);
      evs.push({ at: P.Tb, text: T.st.building, cls: 'c-dim' });
      const stEv = evs.filter((e, i) => i === 0 || e.text !== evs[i - 1].text);
      return { r, sp, ok, bad };
    });
    left.append(ws);
    const cache = el('div', 'aw-cache');
    cache.innerHTML = `<div class="l">${T.cacheL}<em>${mode === 'pion' ? T.shared : ''}</em></div><div class="v"><b><span class="n"></span></b><small>MB</small><span>${T.cacheIn}</span></div>`;
    left.append(cache);
    // center
    const mid = el('div', 'aw-col aw-mid');
    const tx = el('div', 'aw-tx'), txi = el('div', 'aw-txi'); tx.append(txi);
    const comp = el('div', 'aw-comp', `<div class="ph">${T.follow}</div><div class="row"><span class="chip">${ag0.task.branch}</span><span class="send">${SVG.up}</span></div>`);
    mid.append(tx, comp);
    // right
    const right = el('div', 'aw-col aw-right');
    right.append(el('div', 'aw-h', `<span>${T.checks}</span><em>${CHECK[mode]}</em>`));
    const cnt = el('div', 'aw-cnt'); cnt.innerHTML = `<b><span class="n"></span> / 12</b><span>${T.caughtBefore}</span><em class="ex"></em>`;
    right.append(cnt);
    right.append(el('div', 'aw-ckh', `<span>${T.colAgent}</span><span>${T.colMistake}</span><span>${T.colResult}</span>`));
    const ck = el('div', 'aw-ck'); right.append(ck);
    const bd = el('div', 'aw-bd');
    bd.append(el('div', 'aw-h', `<span>${T.build}</span><em><span class="n"></span> ms</em>`));
    const mx = el('div', 'aw-mx');
    mx.append(el('span', ''));
    for (let a = 0; a < 5; a++) mx.append(el('span', 'hd', String(a + 1)));
    const cells = T.parts.map(p => { mx.append(el('span', 'pt', p)); return P.agents.map(() => { const c = el('div', 'cell'), i = el('i'); c.append(i); mx.append(c); return { c, i }; }); });
    const sweeps = P.sweeps.flatMap(sw => [1, -1].map(dir => { const s = el('i', 'aw-sweep'); mx.append(s); return { ...sw, dir, s }; }));
    const cap = el('div', 'aw-cap');
    const cache2 = el('div', 'aw-cache2', `<b><span class="n"></span> MB</b><span>${T.cacheIn}</span>`);
    bd.append(mx, cap, cache2); right.append(bd);
    body.append(left, mid, right);
    root.append(title, body);

    // transcript of the selected agent, from its steps
    const items = [];
    const add = it => { items.push(it); txi.append(it.wrap); return it; };
    const mk = cls => { const wrap = el('div', 'aw-it'); const inner = el('div', cls); wrap.append(inner); return { wrap, inner }; };
    { const x = mk('aw-bub'); x.inner.innerHTML = `<div>${esc(T.task)}</div>`; add({ ...x, at: -1, kind: 'bub' }); }
    { const x = mk('aw-txt'); x.inner.textContent = T.intro; add({ ...x, at: 0.04, kind: 'txt' }); }
    const toolLine = (at, done, verb, verbing, obj, msTxt, tails, opts = {}) => {
      verbing = verb; // the verb never changes width: activity shows as the spinner and the shimmer
      const x = mk('');
      const line = el('div', 'aw-tl');
      const ic = el('span', 'ic', SVG.spin + SVG.dot);
      const vb = el('span', 'vb', `<span>${esc(verbing)}</span><span>${esc(verb)}</span>`); const ob = el('span', 'ob' + (opts.mono ? ' mono' : ''), esc(obj));
      const ms = el('span', 'ms', msTxt || '');
      const tail = el('span', 'tail');
      line.append(ic, vb, ob, ms, tail); x.inner.append(line);
      let out = null;
      if (opts.out) { out = el('div', 'aw-out'); const oi = el('div', 'aw-out-in'); oi.innerHTML = opts.out; out.append(oi); x.inner.append(out); }
      const [sp, dt] = ic.querySelectorAll('svg');
      return add({ ...x, kind: 'tool', at, done, verb, verbing, vb, vIng: vb.children[0], vEd: vb.children[1], ob, sp, dt, tail: makeSwap(tail), tails, out, outOpen: opts.outOpen || [] });
    };
    toolLine(0.12, 0.28, T.explored[0], T.explored[0], T.explored[1], '', []);
    const steps = ag0.steps;
    for (let i = 0; i < steps.length; i++) {
      const s = steps[i], next = steps[i + 1];
      if (s.kind === 'edit' && s.by === 'agent') {
        if (s.retries) { toolLine(s.at, s.at + 0.12, T.thought, T.thinking, '', '', []); toolLine(s.at + 0.12, s.at + s.dur, T.edited, T.editing, s.file, '', [], { mono: true }); }
        else toolLine(s.at, s.at + s.dur, T.edited, T.editing, s.file, '', [], { mono: true });
      } else if (s.kind === 'check' && s.result === 'caught') {
        const o = data.classes[s.cls - 1].by[mode].outcome;
        const done = s.at + PACE.check;
        if (o === 'nofix') {
          toolLine(s.at, done, T.ran, T.running, CHECK[mode], `${fmtMs(s.ms)} ms`, [{ at: done, text: T.tailNoFix, cls: 'c-hot' }],
            { mono: true, out: `<div class="r"><i></i>${parts(T.errNoFix(NAME(s.cls)), 'c-hot')}</div>`, outOpen: [[done, 1e9]] });
        } else {
          toolLine(s.at, done, T.ran, T.running, CHECK[mode], `${fmtMs(s.ms)} ms`, [{ at: done, text: T.tailMistake, cls: 'c-hot' }],
            { mono: true, out: `<div class="r"><i></i>${parts(T.mistake(NAME(s.cls)), 'c-hot')}</div>`, outOpen: [[done, next.at + 0.02]] });
        }
      } else if (s.kind === 'check') {
        if (s.result === 'clean' && steps[i - 1] && steps[i - 1].by === 'compiler') continue; // the re-check after the compiler's edit is folded into the diff
        toolLine(s.at, s.at + PACE.check, T.ran, T.running, CHECK[mode], `${fmtMs(s.ms)} ms`, [{ at: s.at + PACE.check, text: T.tailNoErr, cls: 'c-dim' }], { mono: true });
      } else if (s.kind === 'edit' && s.by === 'compiler') {
        const x = mk('aw-diff');
        const real = s.fixes === 3; // the one class shown with real text: site/samples/fix (data.fix, from pionc check --json)
        x.inner.innerHTML = `<div class="aw-dh">${SVG.file}<span class="f">${s.file}</span><span class="p">+1</span><span class="m">−1</span><span class="by"></span></div>`;
        const rows = el('div');
        const ln = 12 + i * 3;
        const code = () => real
          ? `<span class="bar" style="width:84px"></span><span class="tok">${esc(data.fix.prefix)}${'__K__'}</span><span class="bar" style="width:96px"></span>`
          : `<span class="bar" style="width:${70 + (i * 13) % 40}px"></span><span class="bar" style="width:${46 + (i * 7) % 30}px"></span><span class="bar" style="width:${58 + (i * 11) % 36}px"></span>`;
        rows.innerHTML = `<div class="aw-dr ctx"><span class="ln">${ln - 1}</span><span class="sg"></span><span class="code"><span class="bar" style="width:120px"></span><span class="bar" style="width:60px"></span></span></div>`
          + `<div class="aw-dr del"><span class="ln">${ln}</span><span class="sg">−</span><span class="code">${code().replace('__K__', esc(data.fix.bad))}</span></div>`
          + `<div class="aw-dr add"><span class="ln">${ln}</span><span class="sg">+</span><span class="code">${code().replace('__K__', esc(data.fix.good))}</span></div>`;
        x.inner.append(rows);
        add({ ...x, kind: 'diff', at: s.at, s, by: makeSwap(x.inner.querySelector('.by')), addr: rows.children[2], outcome: s.outcome });
      }
    }
    toolLine(P.Tb, ag0.built, T.ran, T.running, BUILDCMD[mode], '', mode === 'pion' ? [{ at: ag0.built, text: T.tailReused, cls: 'c-dim' }] : [], { mono: true });
    toolLine(ag0.run.at, ag0.run.at + 0.12, T.ran, T.running, TESTCMD[mode], '', [{ at: ag0.run.at + 0.12, text: T.tailPassed, cls: 'c-ok' }], { mono: true });
    if (ag0.run.surfaces.length) {
      // the check said nothing, the tests pass: the mistake ships as written
      const x = mk('aw-warnbox');
      x.inner.innerHTML = `<div class="aw-out-in aw-warn">${ag0.run.surfaces.map(u => `<div class="r"><i></i>${parts(T.notCaught(NAME(u.cls)), 'c-hot')}</div>`).join('')}</div>`;
      add({ ...x, kind: 'warn', at: ag0.run.surfaces[0].at });
    }
    {
      const x = mk('aw-sum');
      const outs = ag0.task.classes.map(n => data.classes[n - 1].by[mode].outcome);
      const fixedK = outs.filter(o => o === 'fixed' || o === 'offered').length, nofixK = outs.filter(o => o === 'nofix').length, missK = outs.filter(o => o === 'missed').length;
      const li = [];
      if (fixedK) li.push(T.b_caughtFixed(fixedK));
      if (nofixK) li.push(T.b_caughtNoFix(nofixK));
      if (missK) li.push(T.b_found(missK));
      if (mode === 'pion') li.push(T.b_cache); else if (data.build[mode].mb > 0) li.push(T.b_tree);
      x.inner.innerHTML = `${esc(T.sumOk)}<ul>${li.map(s => `<li>${esc(s)}</li>`).join('')}</ul>`;
      add({ ...x, kind: 'sum', at: (ag0.run.surfaces.length ? ag0.run.surfaces.at(-1).at : ag0.run.at) + 0.3 });
    }

    // checks list across all five agents
    const rowsData = [];
    P.agents.forEach((ag, a) => {
      ag.steps.forEach((s, i) => {
        if (s.result !== 'caught') return;
        const o = data.classes[s.cls - 1].by[mode].outcome;
        const ev = [{ at: s.at + PACE.check, v: T.r_caught, cls: 'c-hot' }];
        const nx = ag.steps[i + 1];
        if (o === 'fixed') ev.push({ at: nx.at + 0.12, v: T.r_fixed(fmtMs(s.ms)), cls: 'c-ok' });
        if (o === 'offered') ev.push({ at: nx.at + 0.12, v: T.r_offered(fmtMs(s.ms)), cls: 'c-ok2' });
        if (o === 'nofix') { ev.push({ at: nx.at, v: T.r_nofix, cls: 'c-hot' }); ev.push({ at: nx.at + nx.dur, v: T.r_retried, cls: 'c-hot' }); }
        rowsData.push({ a, cls: s.cls, at: s.at + PACE.check, ev });
      });
      ag.run.surfaces.forEach(x => rowsData.push({ a, cls: x.cls, at: x.at, ev: [{ at: x.at, v: T.r_found, cls: 'c-hot' }] }));
    });
    rowsData.sort((x, y) => x.at - y.at);
    const ckRows = rowsData.map((d, k) => {
      const r = el('div', 'aw-cr');
      r.innerHTML = `<span class="ag">${d.a + 1}</span><span class="nm">${esc(NAME(d.cls))}</span>`;
      const rs = el('span', 'rs'); const ra = el('span', 'ra'), rb = el('span', 'rb'); rs.append(ra, rb); r.append(rs); ck.append(r);
      // status word and number in their own columns; each changes on its own, without a separator
      const evA = [], evB = [];
      d.ev.forEach(e => { if (!evA.length || evA.at(-1).text !== e.v[0]) evA.push({ at: e.at, text: e.v[0], cls: e.cls }); if (!evB.length || evB.at(-1).text !== e.v[1]) evB.push({ at: e.at, text: e.v[1], cls: e.cls === 'c-hot' ? 'c-hot' : e.cls }); });
      return { ...d, r, ra: makeSwap(ra), rb: makeSwap(rb), evA, evB };
    });

    // under the window: one measure, three languages
    cmpHost.innerHTML = '';
    const LANGS = ['pion', 'rust', 'go'], NM = { pion: 'Pion', rust: 'Rust', go: 'Go' };
    const outsOf = m => data.classes.map(c => c.by[m].outcome);
    const caughtOf = m => outsOf(m).filter(o => !['missed', 'inexpressible'].includes(o)).length;
    const fixOf = m => outsOf(m).filter(o => o === 'fixed' || o === 'offered').length;
    const G = [
      { h: T.g1, max: 12, v: caughtOf, v2: fixOf, txt: m => `<span>${caughtOf(m)} / 12</span><em>${fixOf(m)} ${T.withFix}</em>` },
      { h: T.g2, max: Math.max(...LANGS.map(m => data.build[m].ms)), v: m => data.build[m].ms, txt: m => `${group(data.build[m].ms)} ms` },
      { h: T.g3, max: Math.max(...LANGS.map(m => data.build[m].mb)), v: m => data.build[m].mb, txt: m => `${fmtMB(data.build[m].mb)} MB` },
    ];
    const groups = G.map(g => {
      const box = el('div', 'aw-g'); box.append(el('h4', '', esc(g.h)));
      if (g.v2) box.append(el('div', 'aw-leg', `<span><i class="s2"></i>${esc(T.legFix)}</span><span><i class="s1"></i>${esc(T.legNoFix)}</span>`));
      else box.append(el('div', 'aw-leg is-empty', '&nbsp;'));
      const rows = LANGS.map(m => {
        const r = el('div', 'aw-row' + (m === 'pion' ? ' is-pion' : ''));
        const tr = el('div', 'tr', '<i class="b1"></i><i class="b2"></i><i class="zd"></i>');
        const vl = el('span', 'vl', g.txt(m));
        r.append(el('span', 'nm', NM[m]), tr, vl); box.append(r);
        return { b1: tr.children[0], b2: tr.children[1], zd: tr.children[2], vl, v: g.v(m), v2: g.v2 ? g.v2(m) : null, max: g.max };
      });
      cmpHost.append(box);
      return rows;
    });

    V = { pill, wsRows, cache, cache2, items, tx, txi, cnt, cntN: cnt.querySelector('.n'), cntB: cnt.querySelector('b'), cntEx: cnt.querySelector('.ex'),
      cacheN: cache.querySelector('.n'), cache2N: cache2.querySelector('.n'), bdN: bd.querySelector('.aw-h .n'), ckRows, bd, cells, sweeps, capSw: makeSwap(cap), groups, mx };
    V.ck = ck;
    measure();
    cache2.querySelector('.n').style.width = fmtMB(data.build[mode].mb).length + 'ch';
    cache.querySelector('.n').style.width = fmtMB(data.build[mode].mb).length + 'ch';
    cnt.querySelector('.n').style.width = '2ch';
    bd.querySelector('.aw-h .n').style.width = group(data.build[mode].ms).length + 'ch';
    if (onBuild) onBuild();
  }

  // Everything render() takes from the layout, read at once: after a build, and again whenever the
  // window's width changes (a phone turning, a narrower column) since lines may wrap differently.
  function measure() {
    V.txH = V.tx.clientHeight; V.compact = root.classList.contains('is-compact');
    V.items.forEach(it => {
      if (it.out) it.out.style.height = ''; // its natural height, not the one render() gave it
      const cs = getComputedStyle(it.inner);
      it.full = it.inner.offsetHeight + parseFloat(cs.marginTop) + parseFloat(cs.marginBottom);
      it.outH = it.out ? it.out.offsetHeight : 0;
      it.lineH = it.full - it.outH;
    });
    let top = 4; V.ckRows.forEach(r => { r.r.style.top = top + 'px'; top += r.r.offsetHeight; });
    V.ck.style.height = V.compact ? (top + 6) + 'px' : '';
    measureSweeps();
  }

  // Where the sweeps run, read once per layout (never inside render: a read there after the writes forces a layout each frame).
  function measureSweeps() {
    const mr = V.mx.getBoundingClientRect();
    const box = c => { const r = c.getBoundingClientRect(); return { l: r.left - mr.left, r: r.right - mr.left, cx: r.left - mr.left + r.width / 2, cy: r.top - mr.top + r.height / 2 }; };
    V.geo = V.cells.map(row => row.map(x => box(x.c)));
  }

  // ---------- render: a pure function of t ----------
  function render(t) {
    curT = t;
    const rot = (t * 420) % 360;
    P.agents.forEach((ag, a) => {
      const w = V.wsRows[a], st = stateOf(ag, t);
      w.sp.style.opacity = st === 'busy' ? 1 : 0; w.ok.style.opacity = st === 'ready' ? 1 : 0; w.bad.style.opacity = st === 'warn' ? 1 : 0;
      w.sp.querySelector('.arc').setAttribute('transform', `rotate(${(rot + a * 47) % 360} 8 8)`);
      w.sp.style.color = 'rgba(var(--ink-rgb), 0.8)';
    });
    const bp = clamp((t - P.Tb) / P.dur);
    V.cacheN.textContent = V.cache2N.textContent = fmtMB(data.build[mode].mb * bp);
    // transcript: items grow in; the view follows the bottom like a real session
    let y = 0;
    V.items.forEach(it => {
      const g = it.at < 0 ? 1 : ease((t - it.at) / 0.22);
      let outF = 0;
      if (it.out) for (const [s, e] of it.outOpen) outF = Math.max(outF, Math.min(ease((t - s) / 0.22), 1 - ease((t - e) / 0.22)));
      const h = (it.lineH + it.outH * outF) * g;
      it.wrap.style.height = h + 'px'; it.wrap.style.opacity = g;
      if (it.out) { it.out.style.height = (it.outH * outF) + 'px'; it.out.style.opacity = outF; }
      y += h;
      if (it.kind === 'tool') {
        const active = t >= it.at && t < it.done;
        it.vIng.style.opacity = active ? 1 : 0; it.vEd.style.opacity = active ? 0 : 1;
        it.sp.style.opacity = active ? 1 : 0; it.dt.style.opacity = active ? 0 : 1;
        it.sp.querySelector('.arc').setAttribute('transform', `rotate(${rot} 8 8)`);
        it.sp.style.color = 'rgba(var(--ink-rgb), 0.85)';
        if (it._sh !== active) { it.vIng.classList.toggle('shimmer', active); it.ob.classList.toggle('shimmer', active); it._sh = active; }
        if (active) { const p = ((t - it.at) / 0.8) % 1; it.vIng.style.backgroundPosition = it.ob.style.backgroundPosition = `${100 - p * 100}% 0`; }
        setSwap(it.tail, it.tails, t);
      } else if (it.kind === 'diff') {
        setSwap(it.by, [{ at: it.s.at + 0.1, text: it.outcome === 'fixed' ? T.fixedBy : T.offeredBy, cls: it.outcome === 'fixed' ? 'c-ok' : 'c-ok2' }], t);
        const p = ease((t - it.s.at - 0.1) / 0.2); // the red line shows first, then the green one replaces it
        it.addr.style.opacity = clamp(p * 3); it.addr.style.clipPath = `inset(0 ${(1 - p) * 100}% 0 0)`;
      }
    });
    V.txi.style.transform = `translateY(${-Math.max(0, y + (V.compact ? 24 : 44) - V.txH)}px)`;
    // checks
    const caught = P.caughtAt.filter(x => t >= x + PACE.check).length;
    V.cntN.textContent = String(caught);
    V.cntB.style.color = caught ? '' : 'var(--dim)';
    const misses = P.agents.reduce((n, ag) => n + ag.run.surfaces.filter(x => t >= x.at).length, 0);
    V.cntEx.textContent = misses ? T.atRun(misses) : '';
    V.ckRows.forEach(r => {
      const g = ease((t - r.at) / 0.22);
      r.r.style.opacity = g; r.r.style.transform = `translateY(${(1 - g) * 6}px)`;
      r.r.style.background = t >= r.at ? `rgba(var(--ink-rgb), ${0.06 * Math.exp(-(t - r.at) / 0.5)})` : 'transparent';
      setSwap(r.ra, r.evA, t); setSwap(r.rb, r.evB, t);
    });
    // build
    V.bdN.textContent = group(Math.round(data.build[mode].ms * bp));
    P.agents.forEach((ag, a) => ag.build.forEach((b, k) => {
      const c = V.cells[k][a];
      if (b.kind === 'reused') {
        const on = t >= b.s, glow = on ? Math.exp(-(t - b.s) / 0.4) : 0;
        c.i.style.width = on ? '100%' : '0'; c.i.style.background = 'var(--fg)';
        c.i.style.boxShadow = on ? `0 0 ${6 + 12 * glow}px rgba(var(--glow-rgb), ${0.3 + 0.6 * glow})` : 'none';
      } else {
        const f = clamp((t - b.s) / (b.e - b.s));
        c.i.style.width = (f * 100) + '%'; c.i.style.background = 'rgba(var(--ink-rgb), 0.3)'; c.i.style.boxShadow = 'none';
      }
    }));
    V.sweeps.forEach(sw => {
      const u = (t - sw.at) / 0.26;
      if (u < 0 || u > 1 || (sw.dir > 0 && sw.src === 4) || (sw.dir < 0 && sw.src === 0)) { sw.s.style.opacity = 0; return; }
      const row = V.geo[sw.part], src = row[sw.src];
      const endX = sw.dir > 0 ? row[4].r : row[0].l;
      sw.s.style.left = (src.cx + (endX - src.cx) * u) + 'px';
      sw.s.style.top = src.cy + 'px';
      sw.s.style.opacity = Math.sin(Math.PI * u);
    });
    setSwap(V.capSw, mode === 'pion'
      ? [{ at: P.sweeps[0].at, html: T.cap[0] }, { at: P.sweeps[1].at, html: T.cap[1] }, { at: P.Te, html: T.cap[2] }]
      : [{ at: P.Tb, text: T.capOther }], t);
    // title pill
    const ready = P.agents.filter(ag => !ag.run.surfaces.length).length, bad = P.agents.reduce((n, ag) => n + ag.run.surfaces.length, 0);
    const pOn = ease((t - Math.max(...P.agents.map(ag => ag.run.at))) / 0.3);
    V.pill.style.opacity = pOn; V.pill.style.transform = `translateY(${(1 - pOn) * 4}px)`;
    const html = bad ? `${SVG.bang} ${esc(T.failing(bad))}` : `${SVG.check} ${esc(T.ready(ready))}`;
    if (V.pill._h !== html) { V.pill.innerHTML = html; V.pill._h = html; V.pill.classList.toggle('is-bad', !!bad); }
    // the comparison arrives as the build ends
    // The comparison is the same for every mode: once shown (by the scene or by being scrolled to) it stays.
    const gp = Math.max(io((t - P.Te) / 0.6), cmpG);
    if (gp >= 1 && sticky) cmpG = 1;
    V.groups.forEach(rows => rows.forEach(r => {
      r.b1.style.width = (r.v / r.max * gp * 100) + '%';
      r.b2.style.width = r.v2 != null ? (r.v2 / r.max * gp * 100) + '%' : '0';
      r.zd.style.opacity = r.v === 0 ? clamp(gp * 3) : 0;
      r.vl.style.opacity = clamp((gp - 0.5) / 0.5);
    }));
  }

  // ---------- playback ----------
  // The scene plays only while its transcript is on screen: it starts when enough of it shows, pauses
  // when it leaves below (scrolled back up) and keeps its place while the tab is hidden, and settles on
  // its end state once scrolled past. Time advances by frame steps, so a long gap never skips ahead.
  let raf = 0, playing = false, started = false, cmpG = 0, cmpAnim = null, lastNow = null;
  const sticky = !still && Q.get('capture') !== '1'; // the frame checker scrubs t freely
  function tick(now) {
    raf = 0;
    const dt = lastNow == null ? 0 : Math.min(0.05, (now - lastNow) / 1000);
    lastNow = now;
    let t = curT;
    if (playing) { t = Math.min(curT + dt, P.end); if (t >= P.end) playing = false; }
    if (cmpAnim) { cmpAnim.u = Math.min(1, cmpAnim.u + dt / 0.6); cmpG = Math.max(cmpG, io(cmpAnim.u)); if (cmpAnim.u >= 1) cmpAnim = null; }
    render(t);
    if (playing || cmpAnim) raf = requestAnimationFrame(tick); else lastNow = null;
  }
  // The scene sits in a <details> under the fix example: folded, nothing runs and nothing is drawn.
  const live = root.closest('details');
  const shown = () => !live || live.open;
  const kick = () => { if (!raf && shown()) { lastNow = null; raf = requestAnimationFrame(tick); } };
  function compactNow() { const c = root.clientWidth < 1160; root.classList.toggle('is-compact', c); return c; }
  function start(m, autoplay = true) {
    compactNow();
    build(m);
    cancelAnimationFrame(raf); raf = 0; playing = false;
    if (!autoplay || still) { render(autoplay ? P.end : 0); return; }
    started = true; playing = true;
    render(0); kick();
  }
  function settle() { playing = false; render(P.end); }
  // The comparison under the window is data: scrolled to before the scene gets there, it fills on its own.
  function showCmp() { if (cmpG >= 1 || cmpAnim) return; cmpAnim = { u: 0 }; kick(); }
  // A new language or a new width rebuilds the window and shows the same moment again.
  const rebuild = () => { const t = curT; compactNow(); build(mode); render(t); };
  segBtns.forEach(b => b.addEventListener('click', () => { start(b.dataset.mode); placeThumb(); }));
  document.getElementById('aw-replay').addEventListener('click', () => start(mode));
  langHooks.push(() => { LANG = getLang(); T = TT[LANG]; rebuild(); placeThumb(); });
  // The mode switch: one thumb slides to the selected mode (armed after its first placement is painted).
  const seg = document.querySelector('.aw-seg');
  function placeThumb() {
    if (!seg) return;
    const on = seg.querySelector('.is-on'); if (!on) return;
    const box = seg.getBoundingClientRect(), r = on.getBoundingClientRect();
    seg.style.setProperty('--th-x', (r.left - box.left - seg.clientLeft).toFixed(2) + 'px');
    seg.style.setProperty('--th-w', r.width.toFixed(2) + 'px');
  }
  // Only a new width re-lays the window (lines may wrap differently); a height change alone does not.
  let compact = null, lastW = -1;
  if ('ResizeObserver' in window) new ResizeObserver(() => {
    const w = root.clientWidth;
    if (w === lastW) return;
    lastW = w;
    const c = w < 1160;
    if (compact !== null && c !== compact) rebuild(); else if (V) { measure(); render(curT); }
    compact = c; placeThumb();
  }).observe(root);
  const m0 = ['pion', 'rust', 'go'].includes(Q.get('mode')) ? Q.get('mode') : 'pion';
  if (document.fonts && document.fonts.ready) await document.fonts.ready;
  if (seg) { placeThumb(); seg.classList.add('has-thumb'); requestAnimationFrame(() => requestAnimationFrame(() => seg.classList.add('is-armed'))); }
  window.__aw = { setT: t => render(t), get end() { return P.end; }, get plan() { return P; }, start, get playing() { return playing; }, get t() { return curT; } };
  if (Q.get('capture') === '1') start(m0, false);
  else if (still || !('IntersectionObserver' in window)) start(m0);
  else {
    start(m0, false);
    // Judge by the transcript (what plays) and the viewport, not a share of the whole window: on a short
    // screen a fixed share of a tall window is never reached.
    const tx = () => V.tx;
    const enough = e => { const vh = e.rootBounds ? e.rootBounds.height : innerHeight, h = e.boundingClientRect.height; return shown() && e.isIntersecting && h > 0 && e.intersectionRect.height > 0 && e.intersectionRect.height >= Math.min(h * 0.5, vh * 0.35); };
    const th = Array.from({ length: 21 }, (_, i) => i / 20);
    let watched = null, watchedChecks = null;
    // The checks or the comparison in view with the transcript wholly above the screen (a jump past it
    // that never crossed it): the run nobody saw shows its end.
    const passedBy = () => {
      if (!shown() || !V || curT >= P.end) return;
      const r = V.tx.getBoundingClientRect();
      if (r.height > 0 && r.bottom <= 0) { started = true; settle(); }
    };
    const ob = new IntersectionObserver(es => {
      for (const e of es) {
        if (e.target === cmpHost || e.target === watchedChecks) {
          if (shown() && e.isIntersecting) passedBy();
          if (e.target === cmpHost && shown() && e.isIntersecting && e.intersectionRect.height > 24) showCmp();
          continue;
        }
        if (e.target !== watched) continue;
        // Arrived with the transcript's top already above the screen and too little of it left to play
        // (a jump to the checks or to #cas): it shows its end rather than starting where nobody looks.
        const top0 = e.rootBounds ? e.rootBounds.top : 0;
        if (!started && shown() && e.isIntersecting && e.boundingClientRect.height > 0 && e.boundingClientRect.top < top0 && !enough(e)) { started = true; settle(); continue; }
        if (enough(e)) { if (!started) start(mode); else if (!playing && curT < P.end) { playing = true; kick(); } }
        else if (shown() && !e.isIntersecting && e.boundingClientRect.height > 0) {
          // Scrolled past (even before it ever played, as after a jump to #cas): the end. Below the screen
          // again: wait where it is.
          const top = e.rootBounds ? e.rootBounds.top : 0;
          if (e.boundingClientRect.bottom <= top) { if (curT < P.end) { started = true; settle(); } }
          else playing = false;
        }
      }
    }, { threshold: th });
    // build() makes a new transcript box: follow it.
    const follow = () => {
      if (watched !== tx()) { if (watched) ob.unobserve(watched); watched = tx(); ob.observe(watched); }
      const ck = V.cnt.parentElement;
      if (watchedChecks !== ck) { if (watchedChecks) ob.unobserve(watchedChecks); watchedChecks = ck; ob.observe(ck); }
    };
    follow(); ob.observe(cmpHost);
    onBuild = follow;
    // Folding stops the clock where it is (the comparison's fill too); unfolding observes afresh, and the
    // scene goes on from there once its transcript shows again.
    if (live) live.addEventListener('toggle', () => {
      if (!live.open) { playing = false; cancelAnimationFrame(raf); raf = 0; return; }
      for (const n of [watched, watchedChecks, cmpHost]) { ob.unobserve(n); ob.observe(n); }
      if (cmpAnim) kick();
    });
  }
}
