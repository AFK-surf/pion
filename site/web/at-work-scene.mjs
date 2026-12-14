// "Agents at work" scene model: what happens, to whom, when. No pixels here.
// The renderer draws a pure function of (plan, t); the scene checker reads the same plan.
// Inputs: the page's #aw-data block, written at build time from the five-checkout build table
// (#cas-source) and the 50k-line build race (#build-data) by site/src/agents.pion.

export const TASKS = [
  { en: 'Add retry to uploads', zh: '给上传加重试', branch: 'agent/retry-uploads', stem: 'upload' },
  { en: 'Parse the config file', zh: '解析配置文件', branch: 'agent/config-parser', stem: 'config' },
  { en: 'Make thumbnails parallel', zh: '缩略图改成并行', branch: 'agent/parallel-thumbs', stem: 'thumbs' },
  { en: 'Split the billing module', zh: '拆分计费模块', branch: 'agent/split-billing', stem: 'billing' },
  { en: 'Add a cache to storage', zh: '给存储加一层缓存', branch: 'agent/storage-cache', stem: 'storage' },
];
export const EXT = { pion: 'pion', rust: 'rs', go: 'go' };
export const BUILD_CMD = { pion: 'pionc build --release', rust: 'cargo build --release', go: 'go build' };

// Screen time of the steps that have no measured length (seconds). The five-checkout build and the
// one-line incremental build are played at their measured length.
export const PACE = {
  start: 0.3, stagger: 0.09,
  edit: 0.5,        // each agent writes its change
  beforeBuild: 0.12,
  beforeIncr: 0.16,
  hold: 1.2,
};

// Parts every worktree needs: the runtime, the shared packages, and its own change. With a shared
// cache (Pion's CAS, Go's build cache) identical parts are built once and the other worktrees take
// them the moment they exist; with a target/ per worktree (Cargo) every worktree builds every part.
const SHARED_SPLIT = { runtime: 0.36, packages: 0.53, lag: 0.045 };
const OWN = [[0.36, 0.86], [0.06, 0.7], [0.53, 1], [0.06, 0.76], [0.06, 0.66]];

export function plan(data, mode) {
  const P = PACE;
  const agents = TASKS.map((task, a) => {
    const t0 = +(P.start + a * P.stagger).toFixed(4);
    const file = `${task.stem}.${EXT[mode]}`;
    const steps = [{ kind: 'edit', at: t0, dur: P.edit, file }];
    return { a, task, file, steps, writeEnd: t0 + P.edit };
  });

  const B = data.build[mode];
  const dur = B.ms / 1000;
  const Tb = +(Math.max(...agents.map((x) => x.writeEnd)) + P.beforeBuild).toFixed(4);
  const shared = mode !== 'rust';
  if (shared) {
    const rEnd = Tb + dur * SHARED_SPLIT.runtime, pEnd = Tb + dur * SHARED_SPLIT.packages;
    agents.forEach((ag, a) => {
      ag.build = [
        a === 0
          ? { part: 'runtime', s: Tb, e: rEnd, kind: 'built' }
          : { part: 'runtime', s: rEnd + a * SHARED_SPLIT.lag, e: rEnd + a * SHARED_SPLIT.lag, kind: 'reused', from: 0 },
        a === 2
          ? { part: 'packages', s: Tb, e: pEnd, kind: 'built' }
          : { part: 'packages', s: pEnd + Math.abs(a - 2) * SHARED_SPLIT.lag, e: pEnd + Math.abs(a - 2) * SHARED_SPLIT.lag, kind: 'reused', from: 2 },
        { part: 'change', s: Tb + dur * OWN[a][0], e: Tb + dur * OWN[a][1], kind: 'built' },
      ];
    });
  } else {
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
  agents.forEach((ag) => { ag.built = Math.max(...ag.build.map((b) => b.e)); });
  const Te = Tb + dur;

  // Then agent 1 changes one line of the 50k-line project and rebuilds the release binary.
  const incrMs = data.incr_ms[mode];
  const Ti = +(Te + P.beforeIncr).toFixed(4);
  const Tie = Ti + incrMs / 1000;
  agents[0].steps.push({ kind: 'incr', at: Ti, dur: incrMs / 1000, file: agents[0].file });

  const reused = agents.reduce((n, ag) => n + ag.build.filter((b) => b.kind === 'reused').length, 0);
  const end = +(Tie + P.hold).toFixed(4);
  return { mode, agents, Tb, Te, Ti, Tie, dur, incrMs, reused, end, build: B };
}

// Invariants the scene must keep; returns a list of problems (empty when fine).
export function verify(data, P) {
  const bad = [];
  if (P.agents.length !== 5) bad.push(`${P.agents.length} worktrees, want 5`);
  for (const ag of P.agents) {
    const spans = [...ag.steps.filter((s) => s.kind === 'edit').map((s) => [s.at, s.at + s.dur]),
      [Math.min(...ag.build.map((b) => b.s)), ag.built],
      ...ag.steps.filter((s) => s.kind === 'incr').map((s) => [s.at, s.at + s.dur])].sort((x, y) => x[0] - y[0]);
    for (let i = 1; i < spans.length; i++) {
      if (spans[i][0] < spans[i - 1][1] - 1e-6) bad.push(`worktree ${ag.a + 1} steps overlap at ${i}`);
    }
    for (const b of ag.build) if (b.e < b.s - 1e-9 || b.s < P.Tb - 1e-9 || b.e > P.Te + 1e-9) bad.push(`worktree ${ag.a + 1} ${b.part} outside the build`);
  }
  if (Math.abs(P.Te - P.Tb - data.build[P.mode].ms / 1000) > 1e-9) bad.push('build is not played at its measured length');
  if (Math.abs(Math.max(...P.agents.map((a) => a.built)) - P.Te) > 1e-6) bad.push('last worktree does not finish exactly at the measured build time');
  if (Math.abs(P.Tie - P.Ti - data.incr_ms[P.mode] / 1000) > 1e-9) bad.push('incremental build is not played at its measured length');
  if (P.mode === 'pion' && P.reused === 0) bad.push('pion reuses nothing from the shared CAS');
  if (P.mode === 'rust' && P.reused !== 0) bad.push('rust reuses parts across separate target/ dirs');
  if (P.mode === 'pion' && P.end > 5.0) bad.push('pion run is longer than 5 s: ' + P.end);
  return bad;
}
