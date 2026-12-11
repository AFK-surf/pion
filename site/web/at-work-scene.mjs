// "Agents at work" scene model: what happens, to whom, when. No pixels here.
// The renderer draws a pure function of (plan, t); the frame checker and the dump read the same plan.
// Inputs: the page's #aw-data block, written at build time from benchmarks/agent_eval/results.json and the five-checkout build table (site/src/agents.pion).

export const TASKS = [
  // agent, task, file stem, the error classes this agent makes (in order); 3 + 3 + 2 + 2 + 2 = 12
  { en: 'Add retry to uploads', zh: '给上传加重试', branch: 'agent/retry-uploads', stem: 'upload', classes: [1, 9, 3] },
  { en: 'Parse the config file', zh: '解析配置文件', branch: 'agent/config-parser', stem: 'config', classes: [2, 11, 4] },
  { en: 'Make thumbnails parallel', zh: '缩略图改成并行', branch: 'agent/parallel-thumbs', stem: 'thumbs', classes: [8, 12] },
  { en: 'Split the billing module', zh: '拆分计费模块', branch: 'agent/split-billing', stem: 'billing', classes: [5, 10] },
  { en: 'Add a cache to storage', zh: '给存储加一层缓存', branch: 'agent/storage-cache', stem: 'storage', classes: [6, 7] },
];
export const EXT = { pion: 'pion', rust: 'rs', go: 'go' };
export const CHECK = { pion: 'pionc check', rust: 'cargo check', go: 'go build' };

// Screen time of each step (seconds). Real durations (check ms, build ms) are carried as data and shown as text;
// only the build is played at its real length.
export const PACE = {
  start: 0.3, stagger: 0.09,
  edit: 0.28,       // the agent writes a change
  check: 0.15,      // the check command runs (its real time is the class's median, shown as text)
  read: 0.38,       // a caught error stays on screen long enough to read
  fix: 0.2,         // the compiler's edit is applied
  recheck: 0.15,
  gap: 0.04,
  beforeBuild: 0.12,
  afterBuild: 0.2,  // the program runs (tests); misses surface here
  surfaceStep: 0.14,
  hold: 0.9,
};

export function plan(data, mode) {
  const byN = Object.fromEntries(data.classes.map(c => [c.n, c]));
  const P = PACE;
  const agents = TASKS.map((task, a) => {
    let t = P.start + a * P.stagger;
    const steps = [];
    const file = `${task.stem}.${EXT[mode]}`;
    const push = (kind, dur, extra = {}) => { const s = { kind, at: +t.toFixed(4), dur, ...extra }; steps.push(s); t += dur + P.gap; return s; };
    // agents with two mistakes also write one change that checks clean first, so all five finish writing together
    if (task.classes.length === 2) {
      push('edit', P.edit, { by: 'agent', file });
      push('check', P.check, { result: 'clean', ms: data.median_check_ms[mode] });
    }
    for (const n of task.classes) {
      const c = byN[n], o = c.by[mode].outcome, ms = c.by[mode].check_ms;
      push('edit', P.edit, { by: 'agent', file, introduces: n });
      if (o === 'missed') { push('check', P.check, { result: 'clean', ms: ms ?? data.median_check_ms[mode], hides: n }); continue; }
      push('check', P.check + P.read, { result: 'caught', cls: n, ms });
      if (o === 'fixed') {
        push('edit', P.fix, { by: 'compiler', file, fixes: n, outcome: 'fixed' });
        push('check', P.recheck, { result: 'clean', ms });
      } else if (o === 'offered') {
        push('edit', P.fix, { by: 'compiler', file, fixes: n, outcome: 'offered' });
        push('check', P.recheck, { result: 'one-more-step', cls: n, ms });
        push('edit', P.edit, { by: 'agent', file, finishes: n });
        push('check', P.recheck, { result: 'clean', ms });
      } else if (o === 'nofix') {
        push('edit', P.edit, { by: 'agent', file, retries: n });
        push('check', P.recheck, { result: 'clean', ms });
      }
    }
    return { a, task, file, steps, writeEnd: t };
  });

  // five worktrees built at once, at the measured wall time
  const B = data.build[mode];
  const Tb = +(Math.max(...agents.map(x => x.writeEnd)) + P.beforeBuild).toFixed(4);
  const dur = B.ms / 1000;
  const parts = ['runtime', 'packages', 'change'];
  const sweeps = [];
  if (mode === 'pion') {
    // identical inputs are built once in the shared cache: agent 1 builds the runtime, agent 3 the packages,
    // the others take them the moment they exist; each agent builds only its own change
    const rEnd = Tb + 0.30, pEnd = Tb + 0.44, lag = 0.045;
    sweeps.push({ part: 0, src: 0, at: rEnd }, { part: 1, src: 2, at: pEnd });
    const own = [[0.30, 0.70], [0.05, 0.58], [0.44, 0.827], [0.05, 0.62], [0.05, 0.54]];
    agents.forEach((ag, a) => {
      ag.build = [
        a === 0 ? { part: 'runtime', s: Tb, e: rEnd, kind: 'built' } : { part: 'runtime', s: rEnd + a * lag, e: rEnd + a * lag, kind: 'reused', from: 0 },
        a === 2 ? { part: 'packages', s: Tb, e: pEnd, kind: 'built' } : { part: 'packages', s: pEnd + Math.abs(a - 2) * lag, e: pEnd + Math.abs(a - 2) * lag, kind: 'reused', from: 2 },
        { part: 'change', s: Tb + own[a][0], e: Tb + own[a][1], kind: 'built' },
      ];
    });
  } else {
    // every worktree builds every part itself
    agents.forEach((ag, a) => {
      const j = [0, 0.03, -0.02, 0.05, 0.01][a];
      const f1 = 0.33 + j, f2 = 0.66 + j / 2, f3 = a === 3 ? 1 : 0.97 + 0.006 * a;
      ag.build = [
        { part: 'runtime', s: Tb, e: Tb + dur * f1, kind: 'built' },
        { part: 'packages', s: Tb + dur * f1, e: Tb + dur * f2, kind: 'built' },
        { part: 'change', s: Tb + dur * f2, e: Tb + dur * f3, kind: 'built' },
      ];
    });
  }
  agents.forEach(ag => { ag.built = Math.max(...ag.build.map(b => b.e)); });
  const Te = Tb + dur;

  // the tests run; what the compiler let through is listed as not caught
  let k = 0;
  agents.forEach(ag => {
    const hidden = ag.steps.filter(s => s.hides).map(s => s.hides);
    // tests pass either way (nothing says they would fail); what the compiler let through ships as written
    ag.run = { at: Te + P.afterBuild, result: hidden.length ? 'passed-not-caught' : 'passed', surfaces: hidden.map(n => ({ cls: n, at: Te + P.afterBuild + 0.2 + (k++) * P.surfaceStep })) };
  });
  const lastSurface = k ? Te + P.afterBuild + 0.2 + (k - 1) * P.surfaceStep : Te + P.afterBuild;

  // the status bar counts from the same steps
  const caughtAt = agents.flatMap(ag => ag.steps.filter(s => s.result === 'caught').map(s => s.at)).sort((x, y) => x - y);
  const end = +(lastSurface + P.hold).toFixed(4);
  return { mode, agents, Tb, Te, dur, parts, sweeps, caughtAt, end, build: B };
}

// Invariants the scene must keep; returns a list of problems (empty when fine).
export function verify(data, P) {
  const bad = [];
  const seen = P.agents.flatMap(ag => ag.task.classes);
  if (seen.length !== 12 || new Set(seen).size !== 12) bad.push('classes are not exactly 01..12 once');
  const counts = P.agents.map(ag => ag.task.classes.length).join('+');
  if (counts !== '3+3+2+2+2') bad.push('split is ' + counts);
  for (const ag of P.agents) {
    for (let i = 1; i < ag.steps.length; i++) { const p = ag.steps[i - 1]; if (ag.steps[i].at < p.at + p.dur - 1e-6) bad.push(`agent ${ag.a + 1} steps overlap at ${i}`); }
    if (ag.steps.length > 18) bad.push(`agent ${ag.a + 1} has ${ag.steps.length} steps`);
    for (const n of ag.task.classes) {
      const o = data.classes[n - 1].by[P.mode].outcome;
      const caught = ag.steps.some(s => s.result === 'caught' && s.cls === n);
      const fix = ag.steps.find(s => s.fixes === n);
      const miss = ag.run.surfaces.some(s => s.cls === n);
      if ((o === 'missed') !== miss || (o === 'missed') === caught) bad.push(`class ${n} caught/miss wrong for ${P.mode}`);
      if (['fixed', 'offered'].includes(o) !== !!fix || (fix && fix.outcome !== o)) bad.push(`class ${n} fix wrong for ${P.mode}`);
      if (o === 'nofix' && !ag.steps.some(s => s.retries === n)) bad.push(`class ${n} has no retry round`);
    }
    if (ag.steps.at(-1).at + ag.steps.at(-1).dur > P.Tb) bad.push(`agent ${ag.a + 1} still writing when build starts`);
  }
  if (Math.abs(P.Te - P.Tb - data.build[P.mode].ms / 1000) > 1e-9) bad.push('build is not played at its measured length');
  if (Math.abs(Math.max(...P.agents.map(a => a.built)) - P.Te) > 1e-6) bad.push('last agent does not finish exactly at the measured build time');
  if (P.mode === 'pion' && P.end > 7.0) bad.push('pion run is longer than 7 s: ' + P.end);
  const caught = P.caughtAt.length, want = data.classes.filter(c => !['missed', 'inexpressible'].includes(c.by[P.mode].outcome)).length;
  if (caught !== want) bad.push(`caught counter ends at ${caught}, results.json says ${want}`);
  return bad;
}
