// "Compile speed" and "Binary size": a real terminal session next to the measured numbers, replayed
// (and "Built for agents": tool calls one after another; "Runtime": the classic programs' dots dropping onto the axis),
// as a pure function of t. Every number comes from the page's #cs-data block, written at build time
// from the template's build-data block (site/src/sections.pion), which also writes each section's end
// state into the page, so it reads without this script. The commands and their output are real:
// pionc build prints nothing when it succeeds; `pionc init hello` and `./hello` print what is shown.
// ?capture=1 holds t at 0 for the frame checker (window.__cs.race / window.__cs.size / window.__cs.ci).

const clamp = (x, a = 0, b = 1) => Math.min(b, Math.max(a, x));
const ease = (x) => 1 - Math.pow(1 - clamp(x), 3);
const io = (x) => { x = clamp(x); return x < 0.5 ? 4 * x * x * x : 1 - Math.pow(-2 * x + 2, 3) / 2; };
const el = (tag, cls, html) => { const e = document.createElement(tag); if (cls) e.className = cls; if (html != null) e.innerHTML = html; return e; };
const esc = (s) => String(s).replace(/&/g, '&amp;').replace(/</g, '&lt;');
const TYPE = 0.022; // seconds per typed character

// A terminal session: commands typed out, their output, a prompt with a caret, and a note under it.
function session(SC, title, note, onCmd) {
  const term = el('div', 'cs-term');
  term.append(el('div', 'cs-tbar', `<i></i><i></i><i></i><span>${esc(title[0])}</span><span class="dim">${esc(title[1])}</span>`));
  const body = el('div', 'cs-tbody'); term.append(body);
  const lines = [];
  SC.forEach((s) => {
    const ln = el('div', 'cs-ln');
    if (s.kind === 'cmd') { ln.innerHTML = '<span class="pr">$</span><span class="cs-cmd" data-moves></span>'; onCmd(s, ln); }
    else ln.innerHTML = `<span class="cs-out">${s.html}</span>`;
    body.append(ln); lines.push({ s, ln, cmdEl: ln.querySelector('.cs-cmd'), tEl: ln.querySelector('.t b') });
  });
  const last = el('div', 'cs-ln', '<span class="pr">$</span><span class="cs-caret"></span>'); body.append(last);
  body.append(el('div', 'cs-note', esc(note)));
  return { term, lines, last };
}

// Typing, the caret and the prompt, shared by both sessions; `busy` is true while a command runs.
function renderSession(S, SC, t, promptAt, busy) {
  S.lines.forEach(({ s, ln, cmdEl }) => {
    ln.style.opacity = t >= s.at ? 1 : 0;
    if (s.kind === 'cmd') {
      const n = Math.max(0, Math.min(s.text.length, Math.floor((t - s.at) / TYPE)));
      const txt = s.text.slice(0, n);
      if (cmdEl._t !== txt) { cmdEl.textContent = txt; cmdEl._t = txt; }
    }
  });
  const next = SC.find((s) => t < s.at);
  S.last.style.display = 'flex';
  S.last.style.opacity = !next && t >= promptAt ? 1 : 0;
  // The caret is on the line being typed, else on the bottom prompt; hidden while a command runs.
  S.lines.forEach(({ s, ln }) => {
    const c = ln.querySelector('.cs-caret');
    const on = s.kind === 'cmd' && t >= s.at && t < s.typed + 0.12 && !busy;
    if (on && !c) ln.querySelector('.cs-cmd').after(el('span', 'cs-caret'));
    if (!on && c) c.remove();
  });
  S.last.querySelector('.cs-caret').style.opacity = Math.floor(t * 2) % 2 === 0 ? 1 : 0.15;
}

function timeline() {
  const SC = [];
  let t = 0.35;
  const cmd = (text, extra = {}) => { const s = { kind: 'cmd', text, at: t, typed: t + text.length * TYPE, ...extra }; SC.push(s); t = s.typed + 0.12; return s; };
  const out = (html, gap = 0.04) => { const s = { kind: 'out', html, at: t }; SC.push(s); t += gap; return s; };
  return { SC, cmd, out, get t() { return t; }, set t(v) { t = v; } };
}

// ── Compile speed: a one-line change rebuilt, then everything from scratch, in real time.
function compileScene(data, root, root2) {
  const incr = data.race['50k-incr'], cold = data.race['50k'];
  const ms = (rows, lang) => rows.find((r) => r[0] === lang)[2];
  const P_INCR = ms(incr, 'Pion'), P_COLD = ms(cold, 'Pion');
  const fmt = (v) => (v < 1000 ? `${v.toFixed(1)} ms` : `${(v / 1000).toFixed(1)} s`);
  const ORD = { en: ['', 'first', 'second', 'third', 'fourth', 'fifth', 'sixth'], zh: ['', '第一', '第二', '第三', '第四', '第五', '第六'] };
  const COUNT = { en: ['', 'one', 'two', 'three', 'four', 'five', 'six'], zh: ['', '一', '两', '三', '四', '五', '六'] };
  const TT = {
    en: {
      g1: 'Change one line, rebuild', g1s: '50,000 lines, one line changed', g2: 'Build from scratch', g2s: '50,000 lines in 50 packages, nothing built yet',
      termTitle: ['scale50k', '50,000 lines, 50 packages'],
      lead: (ahead, n) => (ahead.length ? `From scratch: ${ORD.en[ahead.length + 1]} of ${COUNT.en[n]}, behind ${ahead.join(' and ')}.` : `From scratch: first of ${COUNT.en[n]}.`),
      note: 'pionc build prints nothing when it succeeds. Times: the benchmark below.',
    },
    zh: {
      g1: '改一行，重新编译', g1s: '50,000 行代码，改了其中一行', g2: '从头构建', g2s: '50 个包共 50,000 行，什么都还没编过',
      termTitle: ['scale50k', '50,000 行，50 个包'],
      lead: (ahead, n) => (ahead.length ? `从头构建：${COUNT.zh[n]}家${ORD.zh[ahead.length + 1]}，仅次于 ${ahead.join(' 和 ')}。` : `从头构建：${COUNT.zh[n]}家第一。`),
      note: 'pionc build 成功时什么都不打印。耗时取自下方基准。',
    },
  };
  const tl = timeline();
  tl.cmd('git diff --stat');
  tl.out(' core00/src/core00.pion | 2 <span class="add">+</span><span class="del">-</span>');
  tl.out(' 1 file changed, 1 insertion(+), 1 deletion(-)', 0.5);
  const b1 = tl.cmd('pionc build --release', { build: P_INCR, hero: true, group: 0 }); tl.t = b1.typed + P_INCR / 1000 + 0.55;
  tl.cmd('pionc clean'); tl.t += 0.25;
  const b2 = tl.cmd('pionc build --release', { build: P_COLD, group: 1 }); tl.t = b2.typed + P_COLD / 1000 + 0.2;
  const SC = tl.SC, promptAt = tl.t;
  // Each group races in real time from the moment its build starts, on a 0 to 1 s scale; past 1 s it is cut.
  const CAP = 1000;
  const raceStart = [b1.typed, b2.typed];
  const end = Math.max(b2.typed + 1.0 + 0.6, promptAt + 0.9);
  let V;
  const build = (lang) => {
    const T = TT[lang];
    root.innerHTML = ''; root2.innerHTML = '';
    const S = session(SC, T.termTitle, T.note, (s, ln) => {
      if (!s.build) return;
      ln.insertAdjacentHTML('afterbegin', '<i class="hl"></i>');
      ln.insertAdjacentHTML('beforeend', `<span class="t${s.hero ? ' is-hero' : ''}"><b style="width:${fmt(s.build).length}ch"></b></span>`);
    });
    S.lines.forEach((l) => { l.tEl = l.ln.querySelector('.t b'); });
    root.append(S.term);
    const bars = el('div', 'cs-bars');
    const groups = [[incr, T.g1, T.g1s], [cold, T.g2, T.g2s]].map(([rows, h, sub], gi) => {
      const host = gi === 0 ? bars : root2;
      const g = el('div', 'cs-g');
      g.append(el('h3', '', esc(h)), el('p', '', esc(sub)));
      const box = el('div', 'cs-rows');
      const rs = rows.map(([lang2, tool, v]) => {
        const r = el('div', 'cs-row' + (lang2 === 'Pion' ? ' is-pion' : ''));
        r.innerHTML = `<span class="nm">${lang2}</span><div class="tr"><i class="br"></i><i class="cut"></i></div><span class="vl"></span>`;
        r.title = tool; box.append(r);
        return { v, br: r.querySelector('.br'), cut: r.querySelector('.cut'), vl: r.querySelector('.vl') };
      });
      g.append(box, el('div', 'cs-scale', '<i></i><div class="ax"><u style="left:0">0</u><u style="left:50%">0.5 s</u><u style="left:100%">1 s</u></div><i></i>'));
      host.append(g);
      rs.live = el('i', 'cs-live'); g.append(rs.live);
      return rs;
    });
    root.append(bars);
    const place = cold.findIndex((r) => r[0] === 'Pion') + 1;
    const side = el('div', 'cs-side');
    side.append(el('p', 'cs-lead', esc(T.lead(cold.slice(0, place - 1).map((r) => r[0]), cold.length))));
    root2.prepend(side);
    root.style.position = 'relative'; bars.style.position = 'relative';
    V = { S, groups };
  };
  const render = (t) => {
    const { S, groups } = V;
    const busy = SC.some((s) => s.build && t >= s.typed && t < s.typed + s.build / 1000);
    renderSession(S, SC, t, promptAt, busy);
    S.lines.forEach(({ s, tEl }) => {
      if (!tEl) return;
      const run = clamp((t - s.typed) * 1000 / s.build) * s.build;
      tEl.textContent = t >= s.typed ? fmt(t >= s.typed + s.build / 1000 ? s.build : run) : '';
      tEl.style.opacity = t >= s.typed ? 1 : 0;
    });
    // A build and its bar group are one event: both light while it runs and fade together after.
    SC.filter((s) => s.build).forEach((s) => {
      const stop = s.typed + Math.min(Math.max(...(s.group === 0 ? incr : cold).map((r) => r[2])), CAP) / 1000;
      const on = t < s.typed ? 0 : t <= stop ? ease((t - s.typed) / 0.15) : 1 - ease((t - stop) / 0.6);
      S.lines.find((l) => l.s === s).ln.querySelector('.hl').style.opacity = on;
      groups[s.group].live.style.opacity = on;
    });
    groups.forEach((rs, gi) => {
      const run = Math.max(0, (t - raceStart[gi]) * 1000);
      rs.forEach((r) => {
        r.br.style.width = (Math.min(run, r.v, CAP) / CAP * 100) + '%';
        const done = run >= r.v || (r.v > CAP && run >= CAP);
        r.cut.style.opacity = r.v > CAP && run >= CAP ? 1 : 0;
        r.vl.textContent = done ? fmt(r.v) : '';
        r.vl.style.opacity = done ? 1 : 0;
      });
    });
  };
  return { root, build, render, end, threshold: 0.4 };
}

// ── Binary size: a new package built and run; the three-program comparison grows once the binary exists.
function sizeScene(data, root, root2) {
  // Sizes are bytes (three stripped programs per language, added up), shown with 1 KB = 1024 bytes.
  const fmtBytes = (b) => (b >= 1048576 ? `${(b / 1048576).toFixed(2)} MB` : `${(b / 1024).toFixed(1)} KB`);
  const BINS = [...data.sizes].sort((p, q) => p[1] - q[1]).map(([lang, bytes]) => ({ lang, bytes }));
  const fmtSize = (b) => fmtBytes(b.bytes);
  const by = (lang) => BINS.find((b) => b.lang === lang);
  const hello = fmtBytes(data.hello_bytes);
  const x = (a) => `${(by(a).bytes / by('Pion').bytes).toFixed(1)}×`;
  const smaller = BINS.slice(0, BINS.findIndex((b) => b.lang === 'Pion'));
  const TT = {
    en: {
      g1: 'Three real programs, added up',
      termTitle: ['hello', 'a new package'],
      note: `Size of the stripped binary: ${hello}, as measured for this page.`,
      lead: smaller.length === 0 ? 'Pion is the smallest.' : smaller.length === 1 ? `${smaller[0].lang} is the only one smaller, at ${fmtSize(smaller[0])}.` : `Smaller: ${smaller.map((b) => `${b.lang} (${fmtSize(b)})`).join(', ')}.`,
      facts: [[x('Rust'), 'smaller than Rust, same three programs'], [x('Go'), 'smaller than Go, same three programs']],
    },
    zh: {
      g1: '三个真实程序的合计',
      termTitle: ['hello', '一个新建的包'],
      note: `去符号后的二进制体积：${hello}，取自本页实测。`,
      lead: smaller.length === 0 ? 'Pion 最小。' : smaller.length === 1 ? `只有 ${smaller[0].lang} 更小，${fmtSize(smaller[0])}。` : `更小的有：${smaller.map((b) => `${b.lang}（${fmtSize(b)}）`).join('、')}。`,
      facts: [[x('Rust'), '小于 Rust（同样三个程序）'], [x('Go'), '小于 Go（同样三个程序）']],
    },
  };
  const tl = timeline();
  tl.cmd('pionc init hello');
  tl.out('created package `hello` (hello) in hello', 0.3);
  tl.cmd('cd hello');
  const b1 = tl.cmd('pionc build --release --strip -o hello', { size: hello }); tl.t = b1.typed + 0.45;
  tl.cmd('./hello');
  tl.out('Hello, hello!', 0.3);
  const SC = tl.SC, promptAt = tl.t;
  const growAt = b1.typed + 0.3;
  const CAP = by('Rust').bytes; // Go is cut
  const end = Math.max(growAt + 1.6, promptAt + 0.9);
  let V;
  const build = (lang) => {
    const T = TT[lang];
    root.innerHTML = ''; root2.innerHTML = '';
    const S = session(SC, T.termTitle, T.note, (s, ln) => {
      if (s.size) ln.insertAdjacentHTML('beforeend', `<span class="t is-hero"><em>hello</em><b>${s.size}</b></span>`);
    });
    root.append(S.term);
    const bars = el('div', 'cs-bars');
    const g = el('div', 'cs-g');
    g.append(el('h3', '', esc(T.g1)));
    const box = el('div', 'cs-rows');
    const rows = BINS.map((b) => {
      const r = el('div', 'cs-row' + (b.lang === 'Pion' ? ' is-pion' : ''));
      r.innerHTML = `<span class="nm">${b.lang}</span><div class="tr"><i class="br"></i><i class="cut"></i></div><span class="vl">${fmtSize(b)}</span>`;
      box.append(r);
      return { b, br: r.querySelector('.br'), cut: r.querySelector('.cut'), vl: r.querySelector('.vl') };
    });
    g.append(box); bars.append(g);
    const facts = el('div', 'cs-facts', T.facts.map(([n, txt]) => `<div><b>${esc(n)}</b><span>${esc(txt)}</span></div>`).join(''));
    bars.append(facts);
    root.append(bars);
    root2.append(el('p', 'cs-lead', esc(T.lead)));
    V = { S, rows, facts };
  };
  const render = (t) => {
    const { S, rows, facts } = V;
    renderSession(S, SC, t, promptAt, SC.some((s) => s.size && t >= s.typed && t < s.typed + 0.3));
    S.lines.forEach(({ s, ln }) => { const tt = ln.querySelector('.t'); if (s.size && tt) tt.style.opacity = t >= s.typed + 0.3 ? 1 : 0; });
    rows.forEach((r, i) => {
      const q = io((t - growAt - i * 0.06) / 0.9);
      r.br.style.width = (Math.min(r.b.bytes, CAP) / CAP * q * 100) + '%';
      r.cut.style.opacity = r.b.bytes > CAP && q >= 1 ? 1 : 0;
      r.vl.style.opacity = clamp((q - 0.6) / 0.4);
    });
    facts.style.opacity = clamp((t - growAt - 0.9) / 0.4);
  };
  return { root, build, render, end, threshold: 0.4 };
}

// ── Built for agents: one tool call after another; each line spins, then settles on its answer.
function toolsScene(data, root) {
  const RUN = 0.45, GAP = 0.25;
  const lines = [...root.querySelectorAll('.ba-ln')].map((ln, i) => {
    const at = 0.3 + i * (RUN + GAP);
    const [sp, dt] = ln.querySelectorAll('.ic svg');
    return { ln, at, done: at + RUN, sp, dt, ob: ln.querySelector('.ob'), rs: ln.querySelector('.rs span') };
  });
  const end = lines.length ? lines[lines.length - 1].done + 0.8 : 0;
  const render = (t) => {
    lines.forEach((l) => {
      const on = ease((t - l.at) / 0.2), active = t >= l.at && t < l.done;
      l.ln.style.opacity = on; l.ln.style.transform = `translateY(${(1 - on) * 6}px)`;
      l.sp.style.opacity = active ? 1 : 0; l.dt.style.opacity = t >= l.done ? 1 : 0;
      l.sp.querySelector('.arc').setAttribute('transform', `rotate(${(t * 420) % 360} 8 8)`);
      l.ob.classList.toggle('shimmer', active);
      if (active) l.ob.style.backgroundPosition = `${100 - (((t - l.at) / 0.8) % 1) * 100}% 0`;
      const r = ease((t - l.done) / 0.25); l.rs.style.opacity = r; l.rs.style.transform = `translateY(${(1 - r) * 50}%)`;
    });
  };
  return { root, build: () => {}, render, end, threshold: 0.4, replay: document.getElementById('ba-replay') };
}

// ── Runtime: the end state is written by the generator; the dots drop onto the axis one after another.
function runtimeScene(data, root) {
  const dots = [...root.querySelectorAll('.rt-dot')].map((d, i) => ({ d, at: 0.3 + i * 0.12, lab: root.querySelector(`.rt-endlab[data-for="${d.dataset.rt}"]`) }));
  const sentence = root.querySelector('.rt-sentence');
  const end = 0.3 + dots.length * 0.12 + 0.9;
  // A label kept inside the axis may sit off its dot: mark it so its leader shows.
  const labs = [...root.querySelectorAll('.rt-endlab')];
  const mark = () => labs.forEach((b) => { const r = b.getBoundingClientRect(), l = b.querySelector('.rt-lab').getBoundingClientRect(); b.classList.toggle('is-moved', Math.abs((l.left + l.right) / 2 - (r.left + r.right) / 2) > 1); });
  addEventListener('resize', mark);
  const build = (lang) => { dots.forEach(({ d }) => d.setAttribute('aria-label', lang === 'zh' ? d.dataset.ariaZh : d.dataset.ariaEn)); requestAnimationFrame(mark); };
  const render = (t) => {
    dots.forEach(({ d, at, lab }) => {
      const q = ease((t - at) / 0.35);
      d.style.opacity = q; d.style.transform = `translate(-50%, ${(1 - q) * -18}px)`;
      if (lab) lab.style.opacity = clamp((t - at - 0.25) / 0.3);
    });
    sentence.style.opacity = clamp((t - (end - 0.6)) / 0.4);
  };
  return { root, build, render, end, threshold: 0.4 };
}

// ── Build & disk (Section 03): restrained 1.2 s ease-out expansion for the hero bars,
// 7 per-library paired bars, and 4 semver runtime rows. End state matches the static HTML.
function ciScene(data, root) {
  const cmpBars = [...root.querySelectorAll('.ci-br i')].map((i) => ({ i, w: parseFloat(i.dataset.w) }));
  const libRows = [...root.querySelectorAll('.ci-lrow')].map((row, idx) => {
    const bp = row.querySelector('.bp');
    const br = row.querySelector('.br');
    return { bp, pw: parseFloat(bp.dataset.w), br, rw: parseFloat(br.dataset.w), idx };
  });
  const exBars = [...root.querySelectorAll('.ci-er i')].map((i) => (i.dataset.dot ? { i, dot: true } : { i, w: parseFloat(i.dataset.w) }));

  const T0 = 0.08, DUR = 1.12;
  const end = T0 + DUR;

  const render = (t) => {
    const g = ease(clamp((t - T0) / DUR));
    cmpBars.forEach((b) => {
      b.i.style.width = `${(b.w * g).toFixed(2)}%`;
      b.i.style.opacity = g > 0 ? 1 : 0;
    });
    libRows.forEach((r) => {
      const gl = ease(clamp((t - T0 - r.idx * 0.035) / 0.85));
      r.bp.style.width = `${(r.pw * gl).toFixed(2)}%`;
      r.br.style.width = `${(r.rw * gl).toFixed(2)}%`;
      r.bp.style.opacity = gl > 0 ? 1 : 0;
      r.br.style.opacity = gl > 0 ? 1 : 0;
    });
    const ge = ease(clamp((t - T0 - 0.08) / 0.96));
    exBars.forEach((b) => {
      if (b.dot) b.i.style.opacity = ge;
      else { b.i.style.width = `${(b.w * ge).toFixed(2)}%`; b.i.style.opacity = ge > 0 ? 1 : 0; }
    });
  };
  return { root, build: () => {}, render, end, threshold: 0.35, replay: document.getElementById('ci-replay') };
}

export async function initSections({ getLang, langHooks, still }) {
  const dataEl = document.getElementById('cs-data');
  if (!dataEl) return;
  const data = JSON.parse(dataEl.textContent);
  const Q = new URLSearchParams(location.search);
  const make = [['tools', toolsScene], ['ci', ciScene], ['race', compileScene], ['size', sizeScene], ['runtime', runtimeScene]];
  const scenes = {};
  if (document.fonts && document.fonts.ready) await document.fonts.ready;
  for (const [key, fn] of make) {
    const root = key === 'runtime' ? document.getElementById('rt-line') : key === 'tools' ? document.getElementById('ba') : key === 'ci' ? document.getElementById('ci-stage') : document.getElementById(`cs-${key}`);
    const root2 = document.getElementById(`cs-${key}2`);
    if (!root || (!root2 && key !== 'runtime' && key !== 'tools' && key !== 'ci')) continue;
    const sc = fn(data, root, root2);
    let raf = 0, cur = 0, started = false;
    const show = (t) => { cur = t; sc.render(t); };
    const play = () => {
      started = true; cancelAnimationFrame(raf);
      let t0 = null;
      const step = (now) => { if (t0 == null) t0 = now; const t = (now - t0) / 1000; show(Math.min(t, sc.end)); if (t < sc.end) raf = requestAnimationFrame(step); };
      raf = requestAnimationFrame(step);
    };
    sc.build(getLang());
    langHooks.push(() => { sc.build(getLang()); show(cur); });
    scenes[key] = { setT: show, end: sc.end, plan: true, start: () => { sc.build(getLang()); show(0); } };
    if (sc.replay) sc.replay.addEventListener('click', play);
    if (Q.get('capture') === '1') show(0);
    else if (still || !('IntersectionObserver' in window)) show(sc.end);
    else {
      show(0);
      const ob = new IntersectionObserver((es) => { if (es[0].isIntersecting) { ob.disconnect(); if (!started) play(); } }, { threshold: sc.threshold });
      ob.observe(root);
    }
  }
  window.__cs = scenes;
}
