#!/usr/bin/env python3
"""Seeded single-edit differential oracle for the warm CAS and `pionc check --server`.

usage: oracle.py <pionc> <work dir>   (run through run_e2e.sh)

A self-contained workspace (package `lib`: core.pion + shapes.pion +
waits.pion + an include_str data file; package `app`: main.pion + util.pion +
kernel.pion + later.pion + app_test.pion, and an optional extra.pion) is
rendered from templates with named edit sites. Every site belongs to one of
nine edit classes:

  body     a function body (same signature, same effects)
  sig      a function signature (parameter / return types)
  decl     a top-level fn / let / struct / enum (or a whole file) added or removed
  effect   the inferred effect summary of a function (a mutable global write,
           reached or not from `spawn`)
  generic  a generic function body or one of its instantiation points
  attr     `#no_io` / `#derive` attributes
  data     an include_str data file, its path, or a constant dependency chain
  async    a generic `async fn` of `lib`, the `async` mark of what it waits for,
           and the `async fn` of `app` that waits for it
  trivia   comments and blank lines only

A seeded RNG (PION_ORACLE_SEED, default 20261218) draws one edit per round:
a site of the round's class (classes visited in shuffled round-robin order, so
every class is drawn) and a variant other than the current one. Rounds may
reach states that do not compile: their diagnostics are compared like any other.

Layer 1, check: one long-lived `pionc check --server --include-tests app` session
over a warm CAS answers every round (app edits as overlays, lib edits written to
disk followed by `reload`); each round is also checked by a fresh
`pionc check --json --include-tests app` in its own copy of the workspace with an
empty CAS. `ok` and the diagnostics (workspace path prefix replaced by `<WS>`,
nothing else touched) must be byte-identical.

Layer 2, build: one workspace edited in place and one warm CAS build every
round (native executable, release and dev, and wasm32 module, release); each
round is also built in its own copy with an empty CAS. Per round:
  - the warm and the cold executables are the same image (byte-identical, or on
    Darwin the same LC_UUID and segment bytes outside __LINKEDIT, since a cache
    HIT is re-signed), the .wasm modules are byte-identical;
  - both executables print the same stdout and exit with the same code, and the
    wasm32 module run through node prints the same stdout and exit code too;
  - every .pionsig / .pionstub / .o / .ssa / .wasm entry the cold build wrote
    into its empty CAS exists in the warm CAS under the same key with the same
    bytes (the warm build looked up exactly the keys a cold build derives).
Build rounds draw only variants that compile (all nine classes, twice).

Exit status 0 when both layers agree on every round; 1 with the first
disagreement and a reproducer (seed, round, edit history) otherwise.
"""

import concurrent.futures
import json
import os
import platform
import random
import shutil
import struct
import subprocess
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
PIONC = os.path.abspath(sys.argv[1])
WORK = os.path.abspath(sys.argv[2])
ROOT = os.path.dirname(os.path.dirname(os.path.dirname(HERE)))
WASM_RT = os.path.join(ROOT, "runtime", "pion_wasm_rt.mjs")
DEFAULT_WITNESS_FILE = os.path.join(HERE, "witnesses.json")
SEED = int(os.environ.get("PION_ORACLE_SEED", "20261218"))
CHECK_ROUNDS = int(os.environ.get("PION_ORACLE_CHECK_ROUNDS", "63"))
BUILD_ROUNDS = int(os.environ.get("PION_ORACLE_BUILD_ROUNDS", "18"))
SHRINK = os.environ.get("PION_ORACLE_SHRINK", "1") != "0"
SHRINK_MAX_STEPS = int(os.environ.get("PION_ORACLE_SHRINK_MAX_STEPS", "48"))
WITNESS_FILE = os.environ.get("PION_ORACLE_WITNESS_FILE", DEFAULT_WITNESS_FILE)
SAVE_WITNESS = os.environ.get("PION_ORACLE_SAVE_WITNESS", "")
CLASSES = ("body", "sig", "decl", "effect", "generic", "attr", "data", "async", "trivia")
NODE = shutil.which("node")
JOBS = max(1, min(os.cpu_count() or 1, 8))
# Self-test of the oracle itself (run_e2e.sh): a known-bad warm side must be caught.
#   stale-reload  lib edits are neither written nor reloaded: the server answers
#                 from a stale dependency snapshot;
#   drop-overlay  app edits are omitted from the check overlay: the server checks
#                 the unmodified on-disk app sources;
#   corrupt-cas   a string literal in the warm-CAS objects is altered after the
#                 first build, so later warm HITs link stale bytes;
#   stale-wasm    warm wasm32 outputs are replaced with the initial build's wasm
#                 bytes, testing the wasm32 module comparison independently.
INJECT = os.environ.get("PION_ORACLE_INJECT", "")

# ---------------------------------------------------------------- the project

FILES = {
    "pion.toml": '[workspace]\nmembers = ["lib", "app"]\n',
    "lib/pion.toml": '[package]\nname = "lib"\nversion = "0.1.0"\n',
    "app/pion.toml": '[package]\nname = "app"\nversion = "0.1.0"\n\n[dependencies]\nlib = { path = "../lib" }\n',
    "lib/src/table.txt": "@@lib_table@@",
    "lib/src/core.pion": """@@lib_head@@let LOG : Array[Int] = []

let BASE : Int = @@lib_base@@

let STEP : Int = BASE + 2

let TABLE : String = include_str("@@lib_embed@@")

@@lib_count_sig@@ {
@@lib_count_body@@
}

pub fn pick[T](xs : Array[T], i : Int, d : T) -> T {
  @@lib_pick@@
}

pub fn table_len() -> Int {
  TABLE.length()
}
@@lib_extra@@""",
    "lib/src/shapes.pion": """@@lib_derive@@
pub struct Pt {
  pub x : Int
  pub y : Int
}

pub enum Shape {
  Dot(Pt)
  Box(Pt, Pt)
}

pub fn area(s : Shape) -> Int {
  match s {
    Dot(_) => 0
    Box(a, b) => @@lib_area@@
  }
}
""",
    "lib/src/waits.pion": """#try
pub enum Got[T] {
  Val(T)
  Gone(String)
}

pub struct Later {
  parked : Array[() -> Unit]
}

pub fn Later::new() -> Later {
  Later::{ parked: [] }
}

pub fn Later::nap(self : Later, @@lib_async_mark@@ : () -> Unit) -> Unit {
  self.parked.push(k)
}

pub fn Later::run(self : Later) -> Unit {
  while self.parked.length() > 0 {
    let k = self.parked.remove(0)
    k()
  }
}

pub async fn made[T](t : Later, make : () -> T, ok : Bool) -> Got[T] {
@@lib_async_body@@
}
""",
    "app/src/main.pion": """import "lib" as l
@@app_head@@
pub fn main(world : World) -> Int {
  let p = l::Pt::{ x: 1, y: 2 }
  let q = l::Pt::{ x: 4, y: 6 }
  io_println(world, "area=" + l::area(l::Box(p, q)).to_string())
  io_println(world, "pick=" + @@app_pick@@)
  io_println(world, "eq=" + (p == q).to_string())
  io_println(world, "helper=" + helper(3).to_string())
  io_println(world, "tbl=" + l::table_len().to_string() + " step=" + l::count().to_string())
  io_println(world, "clamp=" + clamp(9, 0, 5).to_string() + " k=" + K.to_string())
  io_println(world, "later=" + later())
  scope(world, fn(s : Scope) -> Unit {
    spawn(s, fn() -> Unit {
      let _ = @@app_spawn@@
    })
  })
  @@app_exit@@
}
""",
    "app/src/util.pion": """let HITS : Array[Int] = []

@@app_helper_sig@@ {
  @@app_helper_body@@
}

let K : Int = @@app_k@@
@@app_extra@@""",
    "app/src/kernel.pion": """@@app_attr@@
pub fn clamp(x : Int, lo : Int, hi : Int) -> Int {
  @@app_clamp@@
}

fn plain(x : Int) -> Int {
  x + 1
}
""",
    "app/src/later.pion": """import "lib" as l

struct Kept {
  f : () -> Int
}

async fn both(t : l::Later) -> l::Got[Int] {
  let xs = l::made(t, fn() { [4] }, true).await?
  let k = l::made(t, fn() { Kept::{ f: fn() { xs.length() } } }, @@app_async@@).await?
  l::Got::Val(xs[0] + (k.f)())
}

fn later() -> String {
  let t = l::Later::new()
  let mut out = "never"
  both(t, fn(r) {
    out = match r {
      l::Got::Val(v) => v.to_string()
      l::Got::Gone(why) => why
    }
  })
  t.run()
  out
}
""",
    "app/src/app_test.pion": """test "clamp" {
@@app_test@@
}
""",
    "app/src/extra.pion": "@@app_file@@",
}

# site -> (class, [(variant text, builds)]); variant 0 is the initial state.
# `builds` False marks a variant that does not compile, or does not compile
# together with some other variant: build rounds never draw it.
SITES = {
    # body
    "app_helper_body": ("body", [("x * 2 + K", True), ("x * 3 + K", True), ("(x + K) * 2", True),
                                 ('x * 2 + "s"', False)]),
    "lib_area": ("body", [("(b.x - a.x) * (b.y - a.y)", True), ("(b.x - a.x) + (b.y - a.y)", True),
                          ("b.x * b.y - a.x * a.y", True), ("a", False)]),
    "app_exit": ("body", [("0", True), ("3", True), ("helper(0) - K - K", True)]),
    # sig
    "app_helper_sig": ("sig", [("fn helper(x : Int) -> Int", True),
                               ("fn helper(x : Int, y~ : Int = 1) -> Int", True),
                               ("fn helper(x : String) -> Int", False),
                               ("fn helper(x : Int) -> String", False)]),
    "lib_count_sig": ("sig", [("pub fn count() -> Int", True),
                              ("pub fn count(bump~ : Int = 0) -> Int", True),
                              ("pub fn count(bump : Int) -> Int", False),
                              ("pub fn count() -> Bool", False)]),
    # decl
    "app_extra": ("decl", [("", True), ("\nfn unused_a() -> Int {\n  1\n}\n", True),
                           ("\nstruct Unused {\n  v : Int\n}\n", True),
                           ("\nenum Mode {\n  On\n  Off\n}\n", True),
                           ("\nlet EXTRA : Int = 5\n", True),
                           ("\nfn helper(x : Int) -> Int {\n  x\n}\n", False)]),
    "lib_extra": ("decl", [("", True), ("\npub fn added(x : Int) -> Int {\n  x + STEP\n}\n", True),
                           ("\npub struct Added {\n  pub v : Int\n}\n", True),
                           ("\npub fn table_len() -> Int {\n  0\n}\n", False)]),
    "app_file": ("decl", [(None, True), ("fn extra_fn() -> Int {\n  3\n}\n", True),
                          ("pub enum Extra {\n  A\n  B(Int)\n}\n", True),
                          ("fn clamp(x : Int) -> Int {\n  x\n}\n", False)]),
    # effect
    "lib_count_body": ("effect", [("  STEP", True), ("  LOG.push(1)\n  STEP + LOG.length() - 1", True)]),
    "app_spawn": ("effect", [("l::table_len()", True), ("l::count()", False), ("helper(1)", False)]),
    "app_helper_body_eff": ("effect", None),  # placeholder, see EFFECT_HELPER below
    # generic
    "lib_pick": ("generic", [("if i < xs.length() { xs[i] } else { d }", True),
                             ("if i >= 0 && i < xs.length() { xs[i] } else { d }", True),
                             ("if i + 1 < xs.length() { xs[i + 1] } else { d }", True),
                             ("xs[i] + d", False)]),
    "app_pick": ("generic", [("l::pick([3, 5, 7], 1, 0).to_string()", True),
                             ('l::pick(["a", "b"], 1, "z")', True),
                             ("l::pick([true, false], 0, false).to_string()", True),
                             ('l::pick([1], "x", 0).to_string()', False)]),
    # attr
    "app_attr": ("attr", [("#no_io", True), ("", True)]),
    "app_clamp": ("attr", [("if x < lo { lo } else if x > hi { hi } else { x }", True),
                             ("if x > hi { hi } else if x < lo { lo } else { x }", True),
                             ("plain(if x < lo { lo } else if x > hi { hi } else { x }) - 1", True),
                             ("let f = 1.5 * 2.0\n  if f > 0.0 { x } else { lo }", True)]),
    "lib_derive": ("attr", [("#derive(Eq)", True), ("", False)]),
    # data
    "lib_table": ("data", [("alpha\nbeta\n", True), ("alpha\nbeta\ngamma\n", True), ("x", True)]),
    "lib_embed": ("data", [("table.txt", True), ("missing.txt", False)]),
    "lib_base": ("data", [("40", True), ("41", True), ("-7", True)]),
    "app_k": ("data", [("1", True), ("2", True), ("STEP_K * 2", False)]),
    # async
    "lib_async_body": ("async", [
        ('  let v = make()\n  t.nap().await\n  if ok { Got::Val(v) } else { Got::Gone("no") }', True),
        ('  t.nap().await\n  t.nap().await\n  if ok { Got::Val(make()) } else { Got::Gone("no") }', True),
        ('  let again = async fn() -> T { t.nap().await; make() }\n  let v = again().await\n  if ok { Got::Val(v) } else { Got::Gone("no") }', True)]),
    "lib_async_mark": ("async", [("async k", True), ("k", False)]),
    "app_async": ("async", [("true", True), ("false", True), ("t.parked.length() == 0", True)]),
    # trivia
    "app_head": ("trivia", [("", True), ("// a comment line\n", True), ("\n\n// after blank lines\n", True)]),
    "lib_head": ("trivia", [("", True), ("// lib: a comment\n\n", True), ("\n", True)]),
    "app_test": ("trivia", [('  debug_assert(clamp(5, 0, 3) == 3, "clamp")', True),
                            ('  // keep\n  debug_assert(clamp(5, 0, 3) == 3, "clamp")', True),
                            ('\n  debug_assert(clamp(5, 0, 3) == 3, "clamp")\n', True)]),
}
# A body that also writes a mutable global (its effect summary changes): drawn
# as the `effect` class on the same text slot as `app_helper_body`.
EFFECT_HELPER = "HITS.push(x)\n  x * 2 + K + HITS.length() - 1"
del SITES["app_helper_body_eff"]

LIB_FILES = ("lib/src/core.pion", "lib/src/shapes.pion", "lib/src/waits.pion", "lib/src/table.txt")


def render(state):
    out = {}
    for path, tpl in FILES.items():
        if path == "app/src/extra.pion":
            v = SITES["app_file"][1][state["app_file"]][0]
            if v is not None:
                out[path] = v
            continue
        text = tpl
        for site, (_, variants) in SITES.items():
            key = "@@" + site + "@@"
            if key in text:
                if site == "app_helper_body" and state.get("helper_eff"):
                    val = EFFECT_HELPER
                else:
                    val = variants[state[site]][0]
                text = text.replace(key, val)
        out[path] = text
    return out


def initial_state():
    s = {site: 0 for site in SITES}
    s["helper_eff"] = 0
    return s


def describe(site, idx):
    if site == "helper_eff":
        return "effect:app_helper_body<-%s" % ("HITS write" if idx else "pure")
    return "%s:%s#%d" % (SITES[site][0], site, idx)


def edit_class(site):
    return "effect" if site == "helper_eff" else SITES[site][0]


def apply_edit(state, site, idx):
    """Apply (site, idx) to state; returns (new_state, changed_text)."""
    if not isinstance(site, str):
        raise ValueError("edit site must be a string: %r" % (site,))
    if not isinstance(idx, int) or isinstance(idx, bool):
        raise ValueError("edit index must be an int: %r" % (idx,))
    nxt = dict(state)
    if site == "helper_eff":
        if idx not in (0, 1):
            raise ValueError("invalid helper_eff idx: %r" % (idx,))
        nxt["helper_eff"] = idx
        if idx:
            nxt["app_helper_body"] = 0
    else:
        if site not in SITES:
            raise ValueError("unknown site: %r" % (site,))
        variants = SITES[site][1]
        if not (0 <= idx < len(variants)):
            raise ValueError("invalid idx %r for site %s" % (idx, site))
        nxt[site] = idx
        # One slot, one owner: drawing a body variant drops the effect variant.
        if site == "app_helper_body":
            nxt["helper_eff"] = 0
    return nxt, (render(nxt) != render(state))


def buildable_state(state):
    return all(vs[state[st]][1] for st, (_, vs) in SITES.items())


def ops_to_steps(ops, require_buildable=False):
    """Validate and expand [(site, idx), ...] into [(state, desc, cls, (site, idx))].

    Returns None when any step changes no rendered text or (for build) is unbuildable.
    """
    state = initial_state()
    steps = []
    for site, idx in ops:
        nxt, changed = apply_edit(state, site, idx)
        if not changed:
            return None
        if require_buildable and not buildable_state(nxt):
            return None
        steps.append((nxt, describe(site, idx), edit_class(site), (site, idx)))
        state = nxt
    return steps


def load_witnesses(path):
    if not path:
        return []
    with open(path, encoding="utf-8") as f:
        doc = json.load(f)
    if not isinstance(doc, dict) or doc.get("version") != 1 or not isinstance(doc.get("witnesses"), list):
        raise ValueError("%s: expected object with version=1 and witnesses list" % path)
    out = []
    for k, w in enumerate(doc["witnesses"]):
        if not isinstance(w, dict):
            raise ValueError("%s: witness[%d] must be an object" % (path, k))
        wid = w.get("id")
        layer = w.get("layer")
        edits = w.get("edits")
        cause = w.get("cause")
        note = w.get("note", "")
        if not isinstance(wid, str) or not wid:
            raise ValueError("%s: witness[%d] requires non-empty string id" % (path, k))
        if layer not in ("check", "build"):
            raise ValueError("%s: witness %r invalid layer %r" % (path, wid, layer))
        if not isinstance(edits, list) or not edits:
            raise ValueError("%s: witness %r requires non-empty edits list" % (path, wid))
        if not isinstance(cause, str) or not cause:
            raise ValueError("%s: witness %r requires non-empty string cause" % (path, wid))
        if not isinstance(note, str):
            raise ValueError("%s: witness %r note must be a string" % (path, wid))
        ops = []
        for pair in edits:
            if not isinstance(pair, list) or len(pair) != 2:
                raise ValueError("%s: witness %r edit must be [site, idx]: %r" % (path, wid, pair))
            ops.append((pair[0], pair[1]))
        if ops_to_steps(ops, require_buildable=(layer == "build")) is None:
            raise ValueError("%s: witness %r contains no-op or unbuildable edit sequence" % (path, wid))
        out.append({"id": wid, "layer": layer, "edits": ops, "cause": cause, "note": note})
    return out


def witness_entry_dict(wid, layer, ops, cause, note):
    return {
        "id": wid,
        "layer": layer,
        "edits": [[s, i] for s, i in ops],
        "cause": cause,
        "note": note,
    }


def save_witness(path, entry):
    parent = os.path.dirname(os.path.abspath(path))
    os.makedirs(parent, exist_ok=True)
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump({"version": 1, "witnesses": [entry]}, f, indent=2)
        f.write("\n")
    os.replace(tmp, path)


def gen_rounds(rng, n, build_only):
    """n single edits; returns [(state, edit description, class, (site, idx))]."""
    state = initial_state()
    rounds = []
    order = []
    while len(order) < n:
        cls = list(CLASSES)
        rng.shuffle(cls)
        order.extend(cls)
    for cls in order[:n]:
        cands = []
        broken = [st for st, (_, vs) in SITES.items() if not vs[state[st]][1]]
        reverts = [st for st in broken if SITES[st][0] == cls]
        for site, (c, variants) in SITES.items():
            if c != cls or (reverts and site not in reverts):
                continue
            # At most one site that does not compile at a time, and one of this
            # class is edited back first: the rounds keep alternating between
            # clean and broken states instead of piling errors up.
            # `app_helper_body` shares its text slot with the effect variant
            # (helper_eff): while that one is rendered, every variant is an edit.
            cur = -1 if site == "app_helper_body" and state["helper_eff"] else state[site]
            ok = [i for i, (_, b) in enumerate(variants)
                  if i != cur and (b or (not build_only and not broken))]
            # In build rounds, every currently selected variant compiles, so any
            # build-safe variant keeps the state buildable.
            if ok:
                cands.append((site, ok))
        if cls == "effect" and not reverts and "app_helper_body" not in broken:
            cands.append(("helper_eff", [1 - state["helper_eff"]]))
        site, ok = cands[rng.randrange(len(cands))]
        idx = ok[rng.randrange(len(ok))]
        nxt, changed = apply_edit(state, site, idx)
        if not changed:
            raise SystemExit("oracle.py: round %d (%s) changes no text" % (len(rounds), describe(site, idx)))
        state = nxt
        rounds.append((state, describe(site, idx), cls, (site, idx)))
    return rounds


def write_tree(root, files, prev=None):
    """Write `files` under `root`; with `prev`, touch only what changed."""
    for path, text in files.items():
        if prev is not None and prev.get(path) == text:
            continue
        full = os.path.join(root, path)
        os.makedirs(os.path.dirname(full), exist_ok=True)
        with open(full, "w") as f:
            f.write(text)
    if prev is not None:
        for path in prev:
            if path not in files:
                os.remove(os.path.join(root, path))


# ---------------------------------------------------------------- helpers

class Mismatch(Exception):
    def __init__(self, msg, cause="unknown", history_ops=None, layer=None, round_idx=None):
        super().__init__(msg)
        self.cause = cause
        self.history_ops = history_ops
        self.layer = layer
        self.round_idx = round_idx


def env_for(cas):
    e = dict(os.environ)
    e["PION_CACHE_DIR"] = cas
    for k in ("PION_TRACE_CAS", "PION_CAS_TRACE"):
        e.pop(k, None)
    return e


def norm_check(raw, ws):
    """`ok` + diagnostics of one check answer, workspace prefix replaced."""
    try:
        doc = json.loads(raw)
    except ValueError:
        raise Mismatch("not one JSON document: %r" % raw[:400], cause="check:protocol-error", layer="check")
    if "protocol_error" in doc:
        raise Mismatch("protocol_error: %s" % doc["protocol_error"], cause="check:protocol-error", layer="check")
    diags = json.dumps(doc.get("diagnostics"), separators=(",", ":"), ensure_ascii=False)
    for prefix in (os.path.realpath(ws), ws):
        diags = diags.replace(prefix + "/", "<WS>/").replace(prefix, "<WS>")
    return '{"ok":%s,"diagnostics":%s}' % (json.dumps(doc.get("ok")), diags)


def macho_image(path):
    data = open(path, "rb").read()
    magic, _, _, _, ncmds, sizeofcmds, _, _ = struct.unpack_from("<IIIIIIII", data, 0)
    if magic != 0xFEEDFACF:
        return None
    hdr_end = 32 + sizeofcmds
    off = 32
    uuid = None
    segs = []
    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack_from("<II", data, off)
        if cmd == 0x1B:
            uuid = data[off + 8: off + 24]
        elif cmd == 0x19:
            name = data[off + 8: off + 24].split(b"\0", 1)[0]
            fileoff, filesize = struct.unpack_from("<QQ", data, off + 40)
            if name != b"__LINKEDIT":
                start = max(fileoff, hdr_end)
                segs.append((name, fileoff, filesize, data[start: fileoff + filesize]))
        off += cmdsize
    return (uuid, segs)


def same_image(a, b):
    if open(a, "rb").read() == open(b, "rb").read():
        return True
    if platform.system() != "Darwin":
        return False
    ia, ib = macho_image(a), macho_image(b)
    return ia is not None and ia == ib


CAS_KINDS = (("sig", (".pionsig", ".pionstub")), ("obj", (".o",)), ("ssa", (".ssa",)), ("bin", (".wasm",)))


def cas_entries(cas):
    out = {}
    for sub, exts in CAS_KINDS:
        d = os.path.join(cas, sub)
        if not os.path.isdir(d):
            continue
        for name in os.listdir(d):
            if name.endswith(exts):
                out[sub + "/" + name] = os.path.join(d, name)
    return out


def run_exe(argv):
    p = subprocess.run(argv, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=60)
    return p.returncode, p.stdout.decode("utf-8", "replace")


# ---------------------------------------------------------------- layer 1

def cold_check(tag, i, files):
    ws = os.path.join(WORK, "cc", tag, str(i))
    write_tree(ws, files)
    cas = os.path.join(WORK, "cc", tag, "cas%d" % i)
    p = subprocess.run([PIONC, "check", "--json", "--include-tests", "app"], cwd=ws, env=env_for(cas),
                       stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=120)
    out = p.stdout.decode("utf-8", "replace").strip()
    try:
        res = norm_check(out, ws)
    except Mismatch as e:
        res = "COLD-ERROR rc=%d %s stderr=%s" % (p.returncode, e, p.stderr.decode()[-400:])
    shutil.rmtree(ws, ignore_errors=True)
    shutil.rmtree(cas, ignore_errors=True)
    return res


def run_check_sequence(steps, pool, tag):
    futs = [pool.submit(cold_check, tag, i, render(st)) for i, (st, _, _, _) in enumerate(steps)]
    ws = os.path.join(WORK, "srv_" + tag)
    cas = os.path.join(WORK, "cas_srv_" + tag)
    cur = render(initial_state())
    write_tree(ws, cur)
    srv = subprocess.Popen([PIONC, "check", "--server", "--include-tests", "app"], cwd=ws,
                           env=env_for(cas), stdin=subprocess.PIPE,
                           stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    try:
        def rpc(obj):
            srv.stdin.write((json.dumps(obj) + "\n").encode())
            srv.stdin.flush()
            line = srv.stdout.readline()
            if not line:
                raise Mismatch("check --server exited: %s" % srv.stderr.read().decode()[-800:],
                               cause="check:server-exit", layer="check")
            return line.decode("utf-8").rstrip("\n")

        first = rpc({"id": 0})
        if '"ok":true' not in first:
            raise Mismatch("initial state does not check clean: %s" % first,
                           cause="check:init-fail", layer="check")
        history = []
        history_ops = []
        stats = {c: 0 for c in CLASSES}
        errs = 0
        for i, (st, what, cls, op) in enumerate(steps):
            files = render(st)
            history.append(what)
            history_ops.append(op)
            stats[cls] += 1
            lib_changed = any(cur.get(p) != files.get(p) for p in LIB_FILES)
            if lib_changed and INJECT != "stale-reload":
                write_tree(ws, {p: files[p] for p in LIB_FILES}, {p: cur[p] for p in LIB_FILES})
                r = json.loads(rpc({"id": "reload-%d" % i, "reload": True}))
                if "protocol_error" in r:
                    # The previous snapshot is kept; the check below then differs.
                    pass
            if INJECT == "drop-overlay":
                req = {"id": i}
            else:
                overlay = {p[len("app/"):]: t for p, t in files.items() if p.startswith("app/src/")}
                req = {"id": i, "files": overlay}
            try:
                warm = norm_check(rpc(req), ws)
            except Mismatch as e:
                raise Mismatch("check round %d (%s)\n  edits so far: %s\n  server: %s"
                               % (i, what, " ; ".join(history), e),
                               cause=e.cause, history_ops=list(history_ops),
                               layer="check", round_idx=i)
            cold = futs[i].result()
            cur = files
            if warm != cold:
                cause = "check:protocol-error" if cold.startswith("COLD-ERROR") else "check:diag-diff"
                raise Mismatch("check round %d (%s)\n  edits so far: %s\n  server: %s\n  cold:   %s"
                               % (i, what, " ; ".join(history), warm, cold),
                               cause=cause, history_ops=list(history_ops),
                               layer="check", round_idx=i)
            if '"ok":false' in warm:
                errs += 1
        rpc({"quit": True})
        srv.wait(timeout=30)
        return len(steps), stats, errs
    finally:
        for f in futs:
            f.cancel()
        if srv.poll() is None:
            srv.kill()
            try:
                srv.wait(timeout=10)
            except subprocess.TimeoutExpired:
                pass
        shutil.rmtree(ws, ignore_errors=True)
        shutil.rmtree(cas, ignore_errors=True)
        shutil.rmtree(os.path.join(WORK, "cc", tag), ignore_errors=True)


def check_layer(pool):
    if CHECK_ROUNDS <= 0:
        return 0, {c: 0 for c in CLASSES}, 0
    rng = random.Random(SEED)
    rounds = gen_rounds(rng, CHECK_ROUNDS, build_only=False)
    return run_check_sequence(rounds, pool, "main")


# ---------------------------------------------------------------- layer 2

def dev_of(exe):
    """The dev build beside the release build `exe`."""
    return os.path.join(os.path.dirname(exe), "dev", os.path.basename(exe))


def build_pair(ws, cas, tag):
    """Native (release and dev) + wasm32 builds of `app` in `ws` with CAS `cas`, side by side."""
    # One basename for every build: a Darwin link signs with it (and its LC_UUID
    # follows), so only the directory names the round.
    out_dir = os.path.join(WORK, "bo", tag)
    os.makedirs(out_dir, exist_ok=True)
    exe = os.path.join(out_dir, "app")
    dev = dev_of(exe)
    os.makedirs(os.path.dirname(dev), exist_ok=True)
    wasm = os.path.join(out_dir, "app.wasm")
    e = env_for(cas)
    procs = [(argv, subprocess.Popen(argv, cwd=ws, env=e, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE))
             for argv in ([PIONC, "build", "--release", "-o", exe, "app"],
                          [PIONC, "build", "--dev", "-o", dev, "app"],
                          [PIONC, "build", "--release", "--target", "wasm32", "-o", wasm, "app"])]
    err = None
    for argv, p in procs:
        stderr = p.communicate(timeout=300)[1]
        if p.returncode != 0 and err is None:
            err = "BUILD-FAIL %s rc=%d: %s" % (" ".join(argv[1:5]), p.returncode, stderr.decode()[-800:])
    return (err, exe, wasm)


def cold_build(tag, i, files):
    ws = os.path.join(WORK, "cb", tag, str(i))
    cas = os.path.join(WORK, "cb", tag, "cas%d" % i)
    write_tree(ws, files)
    err, exe, wasm = build_pair(ws, cas, "%s_cold%d" % (tag, i))
    res = {"err": err, "exe": exe, "wasm": wasm, "cas": cas}
    if err is None:
        res["run"] = run_exe([exe])
        if NODE:
            res["node"] = run_exe([NODE, WASM_RT, wasm])
    shutil.rmtree(ws, ignore_errors=True)
    return res


def run_build_sequence(steps, pool, tag):
    futs = [pool.submit(cold_build, tag, i, render(st)) for i, (st, _, _, _) in enumerate(steps)]
    ws = os.path.join(WORK, "bw_" + tag)
    cas = os.path.join(WORK, "cas_build_" + tag)
    cur = render(initial_state())
    write_tree(ws, cur)
    try:
        err, _, init_wasm = build_pair(ws, cas, "%s_warm_init" % tag)
        if err:
            raise Mismatch("initial state does not build: %s" % err, cause="build:init-fail", layer="build")
        init_wasm_bytes = open(init_wasm, "rb").read() if INJECT == "stale-wasm" else None
        if INJECT == "corrupt-cas":
            for rel, path in cas_entries(cas).items():
                if rel.endswith(".o"):
                    with open(path, "r+b") as f:
                        data = f.read()
                        # String literals (main's, the embedded table): the binary
                        # still links and runs, only its bytes are stale.
                        bad = data.replace(b"area=", b"arex=").replace(b"alpha", b"alphz")
                        f.seek(0)
                        f.write(bad)
        history = []
        history_ops = []
        stats = {c: 0 for c in CLASSES}
        warm = []
        for i, (st, what, cls, op) in enumerate(steps):
            files = render(st)
            history.append(what)
            history_ops.append(op)
            stats[cls] += 1
            write_tree(ws, files, cur)
            cur = files
            werr, wexe, wwasm = build_pair(ws, cas, "%s_warm%d" % (tag, i))
            where = "build round %d (%s)\n  edits so far: %s" % (i, what, " ; ".join(history))
            if werr:
                raise Mismatch("%s\n  warm: %s" % (where, werr),
                               cause="build:warm-build-fail", history_ops=list(history_ops),
                               layer="build", round_idx=i)
            if init_wasm_bytes is not None:
                with open(wwasm, "wb") as f:
                    f.write(init_wasm_bytes)
            warm.append((i, where, list(history_ops), wexe, wwasm, pool.submit(run_exe, [wexe])))
        compared = 0
        warm_entries = cas_entries(cas)
        for i, where, h_ops, wexe, wwasm, wrun in warm:
            c = futs[i].result()
            if c["err"]:
                raise Mismatch("%s\n  cold: %s" % (where, c["err"]),
                               cause="build:cold-build-fail", history_ops=h_ops,
                               layer="build", round_idx=i)
            for w, k in ((wexe, c["exe"]), (dev_of(wexe), dev_of(c["exe"]))):
                if not same_image(w, k):
                    raise Mismatch("%s\n  native executables differ: %s vs %s" % (where, w, k),
                                   cause="build:native-image-diff", history_ops=h_ops,
                                   layer="build", round_idx=i)
            if open(wwasm, "rb").read() != open(c["wasm"], "rb").read():
                raise Mismatch("%s\n  wasm32 modules differ: %s vs %s" % (where, wwasm, c["wasm"]),
                               cause="build:wasm-diff", history_ops=h_ops,
                               layer="build", round_idx=i)
            if wrun.result() != c["run"]:
                raise Mismatch("%s\n  run differs: warm %r cold %r" % (where, wrun.result(), c["run"]),
                               cause="build:run-diff", history_ops=h_ops,
                               layer="build", round_idx=i)
            if NODE and c["node"] != c["run"]:
                raise Mismatch("%s\n  wasm32 run %r differs from native run %r" % (where, c["node"], c["run"]),
                               cause="build:wasm-run-diff", history_ops=h_ops,
                               layer="build", round_idx=i)
            # Every key the cold build derived was looked up by the warm builds
            # (a HIT, or a MISS that stored it) with the same bytes.
            for rel, path in sorted(cas_entries(c["cas"]).items()):
                w = warm_entries.get(rel)
                if w is None:
                    raise Mismatch("%s\n  cold CAS entry %s is not in the warm CAS (another key derivation)" % (where, rel),
                                   cause="build:cas-entry-missing", history_ops=h_ops,
                                   layer="build", round_idx=i)
                if open(w, "rb").read() != open(path, "rb").read():
                    raise Mismatch("%s\n  CAS entry %s: warm bytes differ from cold bytes" % (where, rel),
                                   cause="build:cas-entry-diff", history_ops=h_ops,
                                   layer="build", round_idx=i)
                compared += 1
        return len(steps), stats, compared
    finally:
        for f in futs:
            f.cancel()
        if tag != "main":
            shutil.rmtree(ws, ignore_errors=True)
            shutil.rmtree(cas, ignore_errors=True)
            shutil.rmtree(os.path.join(WORK, "cb", tag), ignore_errors=True)
            bo_root = os.path.join(WORK, "bo")
            if os.path.isdir(bo_root):
                prefix = tag + "_"
                for name in os.listdir(bo_root):
                    if name.startswith(prefix):
                        shutil.rmtree(os.path.join(bo_root, name), ignore_errors=True)


def build_layer(pool):
    if BUILD_ROUNDS <= 0:
        return 0, {c: 0 for c in CLASSES}, 0
    rng = random.Random(SEED ^ 0x5EED)
    rounds = gen_rounds(rng, BUILD_ROUNDS, build_only=True)
    return run_build_sequence(rounds, pool, "main")


def ddmin_shrink(layer, ops, target_cause, pool):
    """Same-cause-locked ddmin over edit sequence [(site, idx), ...]."""
    cur = list(ops)
    cache = {}
    probes = 0
    runner = run_check_sequence if layer == "check" else run_build_sequence
    require_buildable = (layer == "build")

    def repros(cand):
        nonlocal probes
        key = tuple(cand)
        if key in cache:
            return cache[key]
        steps = ops_to_steps(cand, require_buildable=require_buildable)
        if steps is None:
            cache[key] = None
            return None
        probes += 1
        try:
            runner(steps, pool, "sh%s_%d" % (layer[0], probes))
        except Mismatch as e:
            if e.cause == target_cause and e.history_ops:
                res = list(e.history_ops)
                cache[key] = res
                return res
        cache[key] = None
        return None

    n = 2
    while len(cur) >= 2 and probes < SHRINK_MAX_STEPS:
        size = len(cur)
        reduced = False
        for k in range(n):
            if probes >= SHRINK_MAX_STEPS:
                break
            start = (size * k) // n
            end = (size * (k + 1)) // n
            if start == end:
                continue
            cand = cur[:start] + cur[end:]
            if not cand or tuple(cand) in cache:
                continue
            hit = repros(cand)
            if hit is not None and len(hit) < len(cur):
                cur = hit
                n = max(n - 1, 2)
                reduced = True
                break
        if not reduced:
            if n >= len(cur):
                break
            n = min(len(cur), n * 2)
    return cur, probes


def replay_witnesses(witnesses, layer, pool):
    for k, w in enumerate(witnesses):
        steps = ops_to_steps(w["edits"], require_buildable=(layer == "build"))
        runner = run_check_sequence if layer == "check" else run_build_sequence
        try:
            runner(steps, pool, "w%s_%d" % (layer[0], k))
        except Mismatch as e:
            raise _WitnessFailure(w, e)


class _WitnessFailure(Exception):
    def __init__(self, witness, mismatch):
        self.witness = witness
        self.mismatch = mismatch


def report_failure(e, pool, witness=None):
    layer = e.layer or "unknown"
    cause = e.cause
    if witness is not None:
        print("FAIL (cas_incremental_oracle, witness %s): %s [cause=%s]" % (witness["id"], e, cause),
              file=sys.stderr)
        entry = witness_entry_dict(witness["id"], witness["layer"], e.history_ops or witness["edits"],
                                   cause, witness["note"])
        if SAVE_WITNESS:
            save_witness(SAVE_WITNESS, entry)
        return 1
    print("FAIL (cas_incremental_oracle, seed %d): %s [cause=%s]" % (SEED, e, cause), file=sys.stderr)
    if e.history_ops and layer in ("check", "build"):
        orig_len = len(e.history_ops)
        min_ops = list(e.history_ops)
        probes = 0
        if SHRINK and orig_len >= 2 and cause not in ("check:init-fail", "build:init-fail", "check:server-exit"):
            min_ops, probes = ddmin_shrink(layer, e.history_ops, cause, pool)
            print("  shrunk: %d -> %d edits (probes=%d, cause=%s)" % (orig_len, len(min_ops), probes, cause),
                  file=sys.stderr)
        elif orig_len == 1:
            print("  shrunk: 1 -> 1 edits (already minimal, cause=%s)" % cause, file=sys.stderr)
        print("  minimal edits: %s" % json.dumps([[s, i] for s, i in min_ops], separators=(",", ":")),
              file=sys.stderr)
        wid = "%s-seed%d-r%d" % (layer, SEED, e.round_idx if e.round_idx is not None else orig_len - 1)
        note = "minimized from %d edits (seed %d, round %s)" % (orig_len, SEED, e.round_idx)
        entry = witness_entry_dict(wid, layer, min_ops, cause, note)
        print("  witness JSON:\n%s" % json.dumps(entry, separators=(",", ":")), file=sys.stderr)
        if SAVE_WITNESS:
            save_witness(SAVE_WITNESS, entry)
    return 1


def main():
    t0 = time.time()
    try:
        witnesses = load_witnesses(WITNESS_FILE)
    except (OSError, ValueError) as e:
        print("FAIL (cas_incremental_oracle): invalid witness file %s: %s" % (WITNESS_FILE, e), file=sys.stderr)
        return 1
    check_w = [w for w in witnesses if w["layer"] == "check"]
    build_w = [w for w in witnesses if w["layer"] == "build"]
    with concurrent.futures.ThreadPoolExecutor(max_workers=JOBS) as pool:
        try:
            tw0 = time.time()
            replay_witnesses(check_w, "check", pool)
            tw1 = time.time()
            n1, s1, e1 = check_layer(pool)
            t1 = time.time()
            replay_witnesses(build_w, "build", pool)
            tw2 = time.time()
            n2, s2, c2 = build_layer(pool)
        except _WitnessFailure as wf:
            return report_failure(wf.mismatch, pool, witness=wf.witness)
        except Mismatch as e:
            return report_failure(e, pool)
    t2 = time.time()
    for name, stats in (("check", s1), ("build", s2)):
        missing = [c for c in CLASSES if stats[c] == 0]
        if missing and sum(stats.values()) >= len(CLASSES):
            print("FAIL (cas_incremental_oracle): %s rounds never drew %s" % (name, missing), file=sys.stderr)
            return 1
    if witnesses:
        print("witness replay: %d check, %d build passed (%.2fs)"
              % (len(check_w), len(build_w), (tw1 - tw0) + (tw2 - tw1)))
    if n1:
        print("check: %d rounds (%d with errors), server == cold check --json, %s, %.2fs"
              % (n1, e1, " ".join("%s=%d" % (c, s1[c]) for c in CLASSES), t1 - tw1))
    if n2:
        print("build: %d rounds native%s, warm == cold (image, outputs, %d CAS entries), %s, %.2fs"
              % (n2, " + wasm32" if NODE else " (no node: wasm32 bytes only)", c2,
                 " ".join("%s=%d" % (c, s2[c]) for c in CLASSES), t2 - tw2))
    return 0


if __name__ == "__main__":
    sys.exit(main())
