// The frame checker for the "at work" window, independent of how it is drawn: every visible text leaf
// under \`root\` is checked, and the result can be compared frame to frame.
//   out:  per element, its left and right edge, text and visibility (compare two frames for sideways jumps)
//   over: clipped (text cut by an overflow ancestor or its own box), outside (beyond the root),
//         overlap (two visible texts on top of each other)
// Elements whose movement is designed carry data-moves and are skipped. Used by check_layout.mjs and
// at_work_frames.mjs.
export const probe = (root) => `(() => { const root = document.querySelector(${JSON.stringify(root)}); const rr = root.getBoundingClientRect();
    const out = {}, over = []; const leaves = [];
    root.querySelectorAll('*').forEach(n => {
      const own = [...n.childNodes].some(c => c.nodeType === 3 && c.textContent.trim());
      if (!own) return;
      let op = 1, x0 = -1e9, x1 = 1e9, y0 = -1e9, y1 = 1e9, moves = false;
      for (let e = n; e && e !== document.body; e = e.parentElement) {
        const cs = getComputedStyle(e); op *= +cs.opacity; if (cs.visibility === 'hidden' || cs.display === 'none') op = 0;
        if (e.dataset.moves != null) moves = true;
        if (e !== n && cs.overflow !== 'visible') { const q = e.getBoundingClientRect(); x0 = Math.max(x0, q.left); x1 = Math.min(x1, q.right); y0 = Math.max(y0, q.top); y1 = Math.min(y1, q.bottom); }
      }
      const r = n.getBoundingClientRect();
      const vx0 = Math.max(r.left, x0), vx1 = Math.min(r.right, x1), vy0 = Math.max(r.top, y0), vy1 = Math.min(r.bottom, y1);
      const vis = op > 0.02 && vx1 - vx0 > 0.5 && vy1 - vy0 > 0.5;
      const id = n.dataset.pid || (n.dataset.pid = Math.random().toString(36).slice(2, 10));
      const text = n.textContent.trim();
      out[id] = [Math.round(r.left * 10) / 10, Math.round(r.right * 10) / 10, text.slice(0, 40), vis, moves];
      if (!vis) return;
      if (!moves && n.scrollWidth > n.clientWidth + 1 && getComputedStyle(n).overflow !== 'visible' && getComputedStyle(n).textOverflow !== 'ellipsis') over.push('clipped: "' + text.slice(0, 40) + '" (own box)');
      if (!moves && r.width - (vx1 - vx0) > 0.75) over.push('clipped: "' + text.slice(0, 40) + '" by ' + (r.width - (vx1 - vx0)).toFixed(1) + 'px');
      if (r.left < rr.left - 0.5 || r.right > rr.right + 0.5) over.push('outside: "' + text.slice(0, 40) + '"');
      if (op > 0.15) leaves.push({ n, text, b: [vx0, vy0, vx1, vy1] });
    });
    for (let i = 0; i < leaves.length; i++) for (let j = i + 1; j < leaves.length; j++) {
      const A = leaves[i], B = leaves[j]; if (A.n.contains(B.n) || B.n.contains(A.n)) continue;
      const w = Math.min(A.b[2], B.b[2]) - Math.max(A.b[0], B.b[0]), h = Math.min(A.b[3], B.b[3]) - Math.max(A.b[1], B.b[1]);
      if (w > 1 && h > 1) over.push('overlap: "' + A.text.slice(0, 30) + '" × "' + B.text.slice(0, 30) + '"');
    }
    return { out, over }; })()`;

// A sideways jump between two probes: same element, same text, visible in both, an edge moved.
export const moved = (a, b) => {
  const out = [];
  for (const [k, v] of Object.entries(b)) { const p = a[k]; if (p && p[3] && v[3] && !v[4] && p[2] === v[2] && (Math.abs(p[0] - v[0]) > 0.05 || Math.abs(p[1] - v[1]) > 0.05)) out.push(`"${v[2]}" ${p[0]},${p[1]} -> ${v[0]},${v[1]}`); }
  return out;
};

// Contrast of every visible text in `roots` against what is drawn behind it (backgrounds composited,
// opacity applied). Text that carries information needs 4.5:1; decoration (axis ticks, line numbers,
// window chrome, control labels: elements matching `deco`) needs 3:1. Returns the texts below their floor.
export const contrast = (roots, deco) => `(() => {
  const rgba = (s) => { const m = (s.match(/[\\d.]+/g) || []).map(Number); return m.length < 3 ? [0, 0, 0, 0] : [m[0], m[1], m[2], m.length > 3 ? m[3] : 1]; };
  const over = (top, bot) => { const a = top[3]; return [0, 1, 2].map((i) => top[i] * a + bot[i] * (1 - a)).concat(1); };
  const lin = (c) => { c /= 255; return c <= 0.03928 ? c / 12.92 : Math.pow((c + 0.055) / 1.055, 2.4); };
  const lum = (c) => 0.2126 * lin(c[0]) + 0.7152 * lin(c[1]) + 0.0722 * lin(c[2]);
  const page = rgba(getComputedStyle(document.body).backgroundColor);
  const out = [];
  for (const sel of ${JSON.stringify(roots)}) document.querySelectorAll(sel + ' *').forEach((n) => {
    if (![...n.childNodes].some((c) => c.nodeType === 3 && c.textContent.trim())) return;
    if (n.getClientRects().length === 0) return;
    let op = 1, hidden = false;
    for (let e = n; e; e = e.parentElement) { const cs = getComputedStyle(e); op *= +cs.opacity; if (cs.visibility === 'hidden' || cs.display === 'none') hidden = true; }
    if (hidden || op < 0.3) return;
    const layers = [];
    for (let e = n; e; e = e.parentElement) { const b = rgba(getComputedStyle(e).backgroundColor); if (b[3] > 0) layers.push(b); if (b[3] >= 0.99) break; }
    let bg = page[3] >= 0.99 ? page : [0, 0, 0, 1];
    for (let i = layers.length - 1; i >= 0; i--) bg = over(layers[i], bg);
    const c = rgba(getComputedStyle(n).color);
    const fg = over([c[0], c[1], c[2], c[3] * op], bg);
    const l1 = lum(fg), l2 = lum(bg), cr = (Math.max(l1, l2) + 0.05) / (Math.min(l1, l2) + 0.05);
    const isDeco = n.closest(${JSON.stringify(deco)}) !== null;
    // Large text (24 px, or 18.66 px bold) needs 3:1, as WCAG has it.
    const cs2 = getComputedStyle(n), size = parseFloat(cs2.fontSize), large = size >= 24 || (size >= 18.66 && +cs2.fontWeight >= 700);
    const floor = isDeco || large ? 3 : 4.5;
    if (cr < floor - 0.005) out.push((isDeco ? 'decoration ' : '') + JSON.stringify(n.textContent.trim().slice(0, 30)) + ' is ' + cr.toFixed(2) + ':1, needs ' + floor + ':1');
  });
  return [...new Set(out)];
})()`;

// First-line alignment: in a row of a leading mark or a trailing answer beside text that may wrap, every
// mark sits on the text's first line (its vertical middle within 1.5 px of the first line's), never centred
// on the whole block. rows: [row selector, body selector, [mark selectors]].
export const firstLine = (rows) => `(() => {
  const mid = (el) => {
    const r = document.createRange(); r.selectNodeContents(el);
    const rects = [...r.getClientRects()].filter((q) => q.width > 0 && q.height > 0);
    const q = rects.length && el.textContent.trim() ? rects[0] : el.getBoundingClientRect();
    return q.top + q.height / 2;
  };
  const out = [];
  for (const [row, body, marks] of ${JSON.stringify(rows)}) document.querySelectorAll(row).forEach((r) => {
    const b = r.querySelector(body); if (!b || b.getClientRects().length === 0) return;
    const bm = mid(b);
    const bb = b.getBoundingClientRect();
    for (const m of marks) { const e = r.querySelector(m); if (!e || e.getClientRects().length === 0 || getComputedStyle(e).display === 'none') continue;
      const er = e.getBoundingClientRect();
      // Only marks beside the text: an empty slot, or one laid out under the text (a phone's second row), is not beside it.
      if (er.width === 0 || er.height === 0 || (er.left < bb.right - 0.5 && er.right > bb.left + 0.5)) continue;
      const d = mid(e) - bm; if (Math.abs(d) > 1.5) out.push(row + ' ' + m + ' sits ' + d.toFixed(1) + ' px off the first line of ' + JSON.stringify(b.textContent.trim().slice(0, 30))); }
  });
  return [...new Set(out)];
})()`;

// A flex or grid row that centres its items must not hold a text item that wraps: centring a multi-line
// block puts the marks beside it off its first line ("multiline-centred").
export const multilineCentred = (roots) => `(() => {
  const out = [];
  for (const sel of ${JSON.stringify(roots)}) document.querySelectorAll(sel + ' *').forEach((row) => {
    const cs = getComputedStyle(row);
    if (!/flex|grid/.test(cs.display) || cs.alignItems !== 'center' || row.getClientRects().length === 0) return;
    for (const k of row.children) {
      if (!k.textContent.trim() || [...k.querySelectorAll('*')].some((d) => getComputedStyle(d).display !== 'inline')) continue;
      const kc = getComputedStyle(k); if (kc.display === 'none' || kc.position === 'absolute') continue;
      if (k.closest('details:not([open])')) continue;
      // Lines of text, not the box: a button's padding is not a second line.
      const rg = document.createRange(); rg.selectNodeContents(k);
      const tops = new Set([...rg.getClientRects()].filter((q) => q.width > 0.5 && q.height > 0.5).map((q) => Math.round(q.top)));
      if (tops.size > 1) out.push('multiline-centred: ' + JSON.stringify(k.textContent.trim().slice(0, 30)) + ' in ' + (row.className || row.tagName));
    }
  });
  return [...new Set(out)];
})()`;

// Page geometry at the current width (run on the finished page, every scene at its end). Returns failures:
// - edge: on a phone (≤ 720 px) every text block in the sections below the hero starts on the page's one
//   text line (the left of its section's eyebrow); text on a surface (a window, terminal, card, badge or
//   button: anything with a fill, shadow or frame) is measured by that surface's own padding instead;
// - cut: no text runs out of the viewport or is cut by an ancestor that clips sideways (a title cut with an
//   ellipsis on purpose counts by its box);
// - chart: chart labels stay inside their axis, an end label is centred on its dot or, moved to fit, shows
//   its leader; dots on one axis do not cover each other;
// - groups: bar groups side by side in one section share their left edge and bar width;
// - paren: no line starts with a full-width opening bracket.
export const geometry = (sections) => `(() => {
  const out = [];
  const W = document.documentElement.clientWidth;
  // Styles and verdicts per element are read once: the page holds thousands of text nodes.
  const CS = new Map(); const st = (e) => { let c = CS.get(e); if (!c) { c = getComputedStyle(e); CS.set(e, c); } return c; };
  const HID = new Map();
  const hidden = (el) => { if (!el) return false; if (HID.has(el)) return HID.get(el); const cs = st(el);
    const h = cs.display === 'none' || cs.visibility === 'hidden' || +cs.opacity === 0 || el.matches('details:not([open]) > :not(summary)') || hidden(el.parentElement); HID.set(el, h); return h; };
  const surfaceOf = (el, stop) => { for (let e = el; e && e !== stop; e = e.parentElement) { const cs = st(e);
    const fill = cs.backgroundColor !== 'rgba(0, 0, 0, 0)' && cs.backgroundColor !== 'transparent';
    const frame = ['Top', 'Right', 'Bottom', 'Left'].filter((s) => parseFloat(cs['border' + s + 'Width']) > 0 && !/rgba\\(.*, 0\\)$/.test(cs['border' + s + 'Color'])).length >= 3;
    if (fill || cs.backgroundImage !== 'none' || cs.boxShadow !== 'none' || frame || e.tagName === 'BUTTON') return e; } return null; };
  const texts = (root) => { const r = []; const tw = document.createTreeWalker(root, NodeFilter.SHOW_TEXT); let n; while ((n = tw.nextNode())) { if (!n.textContent.trim() || hidden(n.parentElement)) continue; r.push(n); } return r; };
  const rectsOf = (n) => { const g = document.createRange(); g.selectNodeContents(n); return [...g.getClientRects()].filter((q) => q.width > 0.5 && q.height > 0.5); };
  const say = (n) => JSON.stringify(n.textContent.trim().slice(0, 32));
  const blockOf = (el) => { let e = el; while (e.parentElement && st(e).display === 'inline') e = e.parentElement; return e; };
  for (const sel of ${JSON.stringify(sections)}) {
    const sec = document.querySelector(sel); if (!sec) continue;
    const eb = sec.querySelector('.eyebrow, .kicker');
    const line = eb ? eb.getBoundingClientRect().left : null;
    // edge
    if (line !== null) for (const n of texts(sec)) {
      if (surfaceOf(n.parentElement, sec)) continue;
      const b = blockOf(n.parentElement); const cs = st(b); const r = b.getBoundingClientRect();
      const left = r.left + parseFloat(cs.borderLeftWidth) + parseFloat(cs.paddingLeft);
      if (Math.abs(left - line) > 0.5 && left > line - 12 && left < line + 16) out.push('edge: ' + sel + ' ' + say(n) + ' starts at ' + left.toFixed(1) + ' px, the text line is ' + line.toFixed(1) + ' px');
    }
    // chart
    sec.querySelectorAll('.rt-axis').forEach((ax) => {
      const a = ax.getBoundingClientRect();
      for (const n of texts(ax)) for (const q of rectsOf(n)) if (q.left < a.left - 0.5 || q.right > a.right + 0.5) out.push('chart: ' + say(n) + ' leaves its axis (' + q.left.toFixed(1) + '..' + q.right.toFixed(1) + ' of ' + a.left.toFixed(1) + '..' + a.right.toFixed(1) + ')');
      ax.querySelectorAll('.rt-endlab').forEach((b) => {
        const d = ax.querySelector('.rt-dot[data-rt="' + b.dataset.for + '"]'); const l = b.querySelector('.rt-lab') || b;
        if (!d || hidden(b)) return;
        const dr = d.getBoundingClientRect(), lr = l.getBoundingClientRect();
        const off = (lr.left + lr.right) / 2 - (dr.left + dr.right) / 2;
        const lc = getComputedStyle(b, '::before'); const leader = lc.display !== 'none' && lc.content !== 'none' && +lc.opacity > 0 && parseFloat(lc.height) > 0;
        if (Math.abs(off) > 1 && !leader) out.push('chart: label ' + JSON.stringify(l.textContent.trim()) + ' sits ' + off.toFixed(1) + ' px off its dot with no leader');
      });
      const dots = [...ax.querySelectorAll('.rt-dot')].map((d) => [d, d.getBoundingClientRect()]);
      for (let i = 0; i < dots.length; i++) for (let j = i + 1; j < dots.length; j++) { const [p, q] = [dots[i][1], dots[j][1]];
        if (Math.min(p.right, q.right) - Math.max(p.left, q.left) > 0.5 && Math.min(p.bottom, q.bottom) - Math.max(p.top, q.top) > 0.5) out.push('chart: dots ' + dots[i][0].dataset.rt + ' and ' + dots[j][0].dataset.rt + ' cover each other'); }
    });
    // groups
    const tracks = [...sec.querySelectorAll('.cs-rows .cs-row .tr')].filter((t) => !hidden(t)).map((t) => t.getBoundingClientRect());
    if (tracks.length && tracks.some((t) => Math.abs(t.left - tracks[0].left) > 0.5 || Math.abs(t.width - tracks[0].width) > 0.5)) out.push('groups: ' + sel + ' bar groups differ: ' + [...new Set(tracks.map((t) => t.left.toFixed(1) + '+' + t.width.toFixed(1)))].join(', '));
  }
  // cut
  const all = texts(document.body);
  for (const n of all) {
    let rs = rectsOf(n); if (!rs.length) continue;
    // A title cut on purpose (text-overflow: ellipsis) is measured by its box: the browser draws the ellipsis.
    if (st(n.parentElement).textOverflow === 'ellipsis') rs = [n.parentElement.getBoundingClientRect()];
    const L = Math.min(...rs.map((q) => q.left)), R = Math.max(...rs.map((q) => q.right));
    if (L < -0.5 || R > W + 0.5) { out.push('cut: ' + say(n) + ' runs out of the viewport (' + L.toFixed(1) + '..' + R.toFixed(1) + ' of ' + W + ')'); continue; }
    for (let e = n.parentElement.parentElement; e && e !== document.body; e = e.parentElement) {
      const cs = st(e); if (cs.overflowX === 'visible') continue;
      const c = e.getBoundingClientRect();
      const cl = c.left + parseFloat(cs.borderLeftWidth), cr = c.right - parseFloat(cs.borderRightWidth);
      if (L < cl - 0.5 || R > cr + 0.5) { out.push('cut: ' + say(n) + ' is cut by ' + (e.className || e.tagName) + ' (' + L.toFixed(1) + '..' + R.toFixed(1) + ' of ' + cl.toFixed(1) + '..' + cr.toFixed(1) + ')'); break; }
    }
  }
  // paren
  for (const n of all) {
    const t = n.textContent; if (!/[（「『《〈【〔]/.test(t)) continue;
    for (let i = 0; i < t.length; i++) { if (!'（「『《〈【〔'.includes(t[i])) continue;
      const g = document.createRange(); g.setStart(n, i); g.setEnd(n, i + 1); const q = g.getClientRects()[0]; if (!q) continue;
      let start;
      if (i > 0) { const h = document.createRange(); h.setStart(n, i - 1); h.setEnd(n, i); const p = h.getClientRects()[0]; start = !p || q.top > p.top + 2; }
      else { const b = blockOf(n.parentElement); const cs = st(b); start = Math.abs(q.left - (b.getBoundingClientRect().left + parseFloat(cs.borderLeftWidth) + parseFloat(cs.paddingLeft))) < 1.5; }
      if (start) out.push('paren: a line starts with ' + t[i] + ' in ' + say(n));
    }
  }
  return [...new Set(out)];
})()`;
