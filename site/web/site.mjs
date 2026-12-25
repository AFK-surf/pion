// Pion's site: language, the race, the picture lists, copying. Every page is complete without it.

const root = document.documentElement;
const $$ = (q, el = document) => [...el.querySelectorAll(q)];
const still = matchMedia('(prefers-reduced-motion: reduce)');
const INOUT = 'cubic-bezier(.65, 0, .35, 1)';

// ── Language ────────────────────────────────────────────────────────────────
// Each element holds its English; `data-zh` holds its Chinese (index.html's last script sets it before the first
// paint for who reads Chinese).
const langButton = document.querySelector('.lang');
function setLanguage(zh) {
  window.__say(zh);
  try { localStorage.setItem('pi_lang', zh ? 'zh' : 'en'); } catch {}
  for (const show of refreshers) show();
}
const refreshers = [];
let turns = 0;
langButton?.addEventListener('click', () => {
  const to = root.lang !== 'zh-CN';
  if (!document.startViewTransition || still.matches) return setLanguage(to);
  // A second press ends the first turn early: only the last one takes the mark away.
  const me = ++turns;
  root.classList.add('plain');
  document.startViewTransition(() => setLanguage(to)).finished.finally(() => { if (me === turns) root.classList.remove('plain'); });
});

// ── The race: three builds on one clock, at the speed they were measured ────
const race = document.getElementById('race');
if (race) {
  const times = JSON.parse(race.dataset.race);
  const longest = Math.max(...times);
  const lanes = $$('.lane', race).map((el, i) => ({ bar: el.querySelector('i'), num: el.querySelector('b'), ms: times[i], end: el.querySelector('b').textContent }));
  const say = (ms) => (ms < 1000 ? `${Math.round(ms)} ms` : `${(ms / 1000).toFixed(2)} s`);
  let run = 0;
  const start = () => {
    const me = ++run, t0 = performance.now();
    for (const l of lanes) {
      l.bar.getAnimations().forEach((a) => a.cancel());
      l.bar.animate([{ transform: 'scaleX(0)' }, { transform: `scaleX(${l.ms / longest})` }], { duration: l.ms, easing: 'linear' });
    }
    const step = () => {
      if (me !== run) return;
      const t = performance.now() - t0;
      for (const l of lanes) l.num.textContent = t >= l.ms ? l.end : say(t);
      if (t < longest) requestAnimationFrame(step);
    };
    step();
  };
  document.getElementById('race-again').addEventListener('click', start);
  if (!still.matches) {
    const seen = new IntersectionObserver((e) => {
      if (!e[0].isIntersecting) return;
      seen.disconnect();
      start();
    }, { threshold: 0.9 });
    seen.observe(race);
  }
}

// ── A list and what it shows: the next one is uncovered over the last ───────
for (const sec of $$('.work')) {
  const tabs = $$('[role=tab]', sec), stage = sec.querySelector('.stage'), cap = sec.querySelector('.cap');
  const scenes = $$('.mock', stage);
  let at = 0, turn = 0;
  const zh = () => root.lang === 'zh-CN';
  const words = () => {
    if (!cap) return;
    const d = tabs[at].dataset, [what, where, go] = cap.children;
    what.textContent = zh() ? d.zhWhat : d.what;
    where.textContent = zh() ? d.zhWhere : d.where;
    const a = go.firstElementChild;
    a.href = d.href;
    a.firstElementChild.textContent = zh() ? `打开 ${tabs[at].textContent}` : `Open ${tabs[at].textContent}`;
  };
  // A product's window is in the page already, its pictures are not: they are fetched as it is pointed at or chosen.
  const load = (scene) => Promise.all($$('img', scene).map((img) => { img.loading = 'eager'; return img.decode().catch(() => {}); }));
  const play = (scene, on) => {
    for (const v of $$('video', scene)) {
      if (!on || still.matches) { v.pause(); continue; }
      if (!v.src) v.src = v.dataset.src;
      v.play().catch(() => {});
    }
  };
  const picture = (i) => {
    if (scenes.length) return [scenes[i], load(scenes[i])];
    const img = new Image();
    img.src = sec.dataset.assets + tabs[i].dataset.shot;
    img.alt = tabs[i].dataset.alt;
    return [img, img.decode().catch(() => {})];
  };
  const away = (el) => {
    if (!scenes.length) return el.remove();
    play(el, false);
    el.hidden = true;
    el.className = 'mock';
    el.style.zIndex = '';
    el.getAnimations().forEach((a) => a.cancel());
  };
  const show = async (i) => {
    const down = i > at, me = ++turn;
    tabs[at].setAttribute('aria-selected', 'false');
    tabs[at].tabIndex = -1;
    at = i;
    tabs[i].setAttribute('aria-selected', 'true');
    tabs[i].tabIndex = 0;
    words();
    const [next, ready] = picture(i);
    await ready;
    if (me !== turn) return;
    // What is still there lies in the order it came, the last one shown on top, and the next one over it all.
    const old = [...stage.children].filter((o) => o !== next && !o.hidden).sort((a, b) => a.style.zIndex - b.style.zIndex);
    old.forEach((o, z) => { o.classList.remove('is-new'); o.style.zIndex = z; });
    next.getAnimations().forEach((a) => a.cancel());
    next.classList.add('is-new');
    next.style.zIndex = old.length;
    if (scenes.length) { next.hidden = false; play(next, true); } else stage.append(next);
    if (!still.matches) {
      const time = { duration: 760, easing: INOUT };
      old.at(-1)?.animate([{ transform: 'none' }, { transform: `translateY(${down ? -7 : 7}%)` }], { ...time, fill: 'forwards' });
      next.animate([{ transform: `translateY(${down ? 7 : -7}%)` }, { transform: 'none' }], time);
      await next.animate([{ clipPath: down ? 'inset(93% 0 0 0)' : 'inset(0 0 93% 0)' }, { clipPath: 'inset(0 0 0 0)' }], time).finished.catch(() => {});
      if (me !== turn) return;
    }
    old.forEach(away);
  };
  tabs.forEach((t, i) => {
    t.addEventListener('click', () => {
      if (i !== at) show(i);
      t.scrollIntoView({ block: 'nearest', inline: 'center', behavior: still.matches ? 'auto' : 'smooth' });
    });
    if (scenes.length) t.addEventListener('pointerenter', () => load(scenes[i]), { once: true });
    else t.addEventListener('pointerenter', () => { new Image().src = sec.dataset.assets + t.dataset.shot; }, { once: true });
  });
  sec.querySelector('[role=tablist]').addEventListener('keydown', (e) => {
    const by = { ArrowDown: 1, ArrowRight: 1, ArrowUp: -1, ArrowLeft: -1 }[e.key];
    const to = e.key === 'Home' ? 0 : e.key === 'End' ? tabs.length - 1 : by ? (at + by + tabs.length) % tabs.length : -1;
    if (to < 0) return;
    e.preventDefault();
    if (to !== at) show(to);
    tabs[to].focus();
  });
  refreshers.push(words);
  if (zh()) words();
}

// ── Copying ─────────────────────────────────────────────────────────────────
for (const b of $$('.copy-btn')) {
  let back = 0;
  b.addEventListener('click', async () => {
    try { await navigator.clipboard.writeText(document.getElementById(b.dataset.from).textContent); } catch { return; }
    b.classList.add('done');
    b.querySelector('[role=status]').textContent = root.lang === 'zh-CN' ? '已复制' : 'Copied';
    clearTimeout(back);
    back = setTimeout(() => { b.classList.remove('done'); b.querySelector('[role=status]').textContent = ''; }, 1800);
  });
}
