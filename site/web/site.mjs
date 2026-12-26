// Pion's site: language, the race, the lists, Invar UI, copying. The page is complete without it.

const root = document.documentElement;
const $$ = (q, el = document) => [...el.querySelectorAll(q)];
const still = matchMedia('(prefers-reduced-motion: reduce)');
const narrow = matchMedia('(max-width: 760px)');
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
let zhNow = root.lang === 'zh-CN';
langButton?.addEventListener('click', () => {
  // What was asked for last, not what is shown: that comes a frame later.
  const to = zhNow = !zhNow;
  if (!document.startViewTransition || still.matches) return setLanguage(to);
  // (a second press ends the first turn early)
  document.startViewTransition(() => setLanguage(to)).ready.catch(() => {});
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
  const scenes = $$('.mock', stage), list = sec.querySelector('[role=tablist]');
  stage.id = `${sec.id}-shown`;
  stage.setAttribute('role', 'tabpanel');
  tabs.forEach((t, i) => { t.id = `${sec.id}-tab-${i}`; t.setAttribute('aria-controls', stage.id); });
  stage.setAttribute('aria-labelledby', tabs[0].id);
  const lie = () => list.setAttribute('aria-orientation', narrow.matches ? 'horizontal' : 'vertical');
  narrow.addEventListener('change', lie);
  lie();
  let at = 0, turn = 0;
  const zh = () => root.lang === 'zh-CN';
  const words = () => {
    if (!cap) return;
    const d = tabs[at].dataset, [what, where, go] = cap.children;
    what.textContent = zh() ? d.zhWhat : d.what;
    where.textContent = zh() ? d.zhWhere : d.where;
    const a = go.firstElementChild;
    a.href = d.href;
    const name = tabs[at].textContent;
    // (a space only between Chinese and Latin)
    a.firstElementChild.textContent = zh() ? `打开${/^[!-~]/.test(name) ? ' ' : ''}${name}` : `Open ${name}`;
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
  const away = (el) => {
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
    stage.setAttribute('aria-labelledby', tabs[i].id);
    words();
    const next = scenes[i];
    await load(next);
    if (me !== turn) return;
    // What is still there lies in the order it came, the last one shown on top, and the next one over it all.
    const old = [...stage.children].filter((o) => o !== next && !o.hidden).sort((a, b) => a.style.zIndex - b.style.zIndex);
    old.forEach((o, z) => { o.classList.remove('is-new'); o.style.zIndex = z; });
    next.getAnimations().forEach((a) => a.cancel());
    next.classList.add('is-new');
    next.style.zIndex = old.length;
    next.hidden = false;
    play(next, true);
    if (!still.matches) {
      // The way the list runs: down beside it, across under it on a phone.
      const x = narrow.matches, time = { duration: x ? 520 : 760, easing: INOUT }, by = (n) => `translate${x ? 'X' : 'Y'}(${n}%)`;
      const from = x ? (down ? 'inset(0 0 0 100%)' : 'inset(0 100% 0 0)') : (down ? 'inset(93% 0 0 0)' : 'inset(0 0 93% 0)');
      old.at(-1)?.animate([{ transform: 'none' }, { transform: by(down ? -7 : 7) }], { ...time, fill: 'forwards' });
      next.animate([{ transform: by(down ? 7 : -7) }, { transform: 'none' }], time);
      await next.animate([{ clipPath: from }, { clipPath: 'inset(0 0 0 0)' }], time).finished.catch(() => {});
      if (me !== turn) return;
    }
    old.forEach(away);
  };
  tabs.forEach((t, i) => {
    t.addEventListener('click', () => {
      if (i !== at) show(i);
      // (the list alone: the page stays where it is)
      list.scrollTo({ left: list.scrollLeft + t.getBoundingClientRect().left - (list.clientWidth - t.offsetWidth) / 2, behavior: still.matches ? 'auto' : 'smooth' });
    });
    t.addEventListener('pointerenter', () => load(scenes[i]), { once: true });
  });
  // On a phone the next one is a swipe away, but where the swipe scrolls code that is wider than the screen.
  let from = null;
  stage.addEventListener('touchstart', (e) => {
    // (a finger on a word is on its text, not on an element, in Safari)
    const el = e.target instanceof Element ? e.target : e.target.parentElement;
    const pre = el?.closest('pre'), one = e.touches.length === 1;
    from = one && narrow.matches && !(pre && pre.scrollWidth > pre.clientWidth) ? e.touches[0] : null;
  }, { passive: true });
  stage.addEventListener('touchend', (e) => {
    const to = from && [...e.changedTouches].find((t) => t.identifier === from.identifier);
    if (!to) return;
    const dx = to.clientX - from.clientX, dy = to.clientY - from.clientY;
    from = null;
    if (Math.abs(dx) > 48 && Math.abs(dx) > 1.5 * Math.abs(dy)) tabs[at + (dx < 0 ? 1 : -1)]?.click();
  });
  stage.addEventListener('touchcancel', () => { from = null; });
  list.addEventListener('keydown', (e) => {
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

// ── Invar UI, running ───────────────────────────────────────────────────────
// invar.style with nothing but its wall of components, over a picture of the same wall: asked for as the reader comes
// near, shown once it says that it is drawn. Where it cannot run, or is not to be fetched, the picture stays.
const wall = document.querySelector('.plate iframe');
if (wall && !navigator.connection?.saveData) {
  const home = () => new URL(wall.dataset.src).origin;
  const zh = () => root.lang === 'zh-CN';
  const say = () => { if (!wall.inert) wall.contentWindow.postMessage({ invarLang: zh() ? 'zh' : 'en' }, home()); };
  addEventListener('message', (e) => {
    if (e.source !== wall.contentWindow || e.origin !== home() || e.data?.invar !== 'drawn') return;
    wall.inert = false;
    // (the language may have been turned on its way here)
    say();
    wall.classList.add('is-live');
  });
  refreshers.push(say);
  const near = new IntersectionObserver((e) => {
    if (!e.some((x) => x.isIntersecting)) return;
    near.disconnect();
    wall.src = `${wall.dataset.src}&lang=${zh() ? 'zh' : 'en'}`;
  }, { rootMargin: '400px 0px' });
  near.observe(wall);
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
