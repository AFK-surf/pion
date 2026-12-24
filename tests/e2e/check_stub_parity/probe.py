#!/usr/bin/env python3
"""Compare diagnostics of dependencies loaded from stubs and from sources.

Each package gets two `pionc check --server` processes over one source tree:
one starts on an empty cache (every dependency is checked from its sources),
one on a warm cache (every dependency comes from its `.pionstub`). Each
variant is an in-memory overlay sent to both, and the two raw responses are
compared byte for byte.

usage: probe.py <pionc> <repo> <work> [--jobs N] [--only SUBSTR] [--random N] [--cap N] [--quiet]
"""
import argparse, collections, json, os, pathlib, random, re, shutil, subprocess, sys
from concurrent.futures import ProcessPoolExecutor

import hand

ap = argparse.ArgumentParser()
ap.add_argument("pionc"); ap.add_argument("repo"); ap.add_argument("work")
ap.add_argument("--jobs", type=int, default=8)
ap.add_argument("--only", default="")
ap.add_argument("--random", type=int, default=400)
ap.add_argument("--cap", type=int, default=4000)
ap.add_argument("--quiet", action="store_true", help="only differences and the totals")
A = ap.parse_args()
PIONC = os.path.abspath(A.pionc); REPO = pathlib.Path(A.repo).resolve(); WORK = pathlib.Path(A.work).resolve()
HERE = "tests/e2e/check_stub_parity/ws"

REAL = """std/cmdtest std/dial std/fetch std/fs std/os std/proc std/rand std/term std/tls std/udp
examples/cli-guide examples/http_event_server examples/http_kv_service examples/http_loopback examples/https_server
examples/pion_station examples/pion_station/packages/router examples/pion_station/packages/store
examples/sqlite_indexer examples/text_stats site tools/qbe_tv_cli benchmarks/cli_rosetta/pion_noargs
benchmarks/derive_json/pion benchmarks/related_post_gen/bitset_con tests/lean/algos
tests/e2e/p_pub_use/app_lib tests/e2e/p_pub_use/app tests/e2e/p_pub_use/facade tests/e2e/p_weak_ref/app
tests/e2e/p_trait_method_defaults/ws/app tests/e2e/p35a_verify_mut/app
tests/e2e/p_static_trait_methods/ws/app tests/e2e/p115_cross_pkg_struct_lit_probe/app""".split()

DECL = re.compile(r'^(?P<pub>pub )?(?:val )?(?:unsafe )?(?P<kind>struct|enum|trait|let|fn|extern "C" fn|unsafe extern "C" fn) (?P<name>[A-Za-z_][\w]*(?:::[\w]+)?)', re.M)


def manifest(d):
    deps, name, sec = {}, "", ""
    for line in (d / "pion.toml").read_text().splitlines():
        line = line.strip()
        if line.startswith("["):
            sec = line
        elif "=" in line:
            k, v = [x.strip() for x in line.split("=", 1)]
            if sec == "[package]" and k == "name":
                name = v.strip('"')
            if sec == "[dependencies]":
                deps[k] = v
    return name, deps


def sources(d):
    # production files, as the loader finds them: the root and src/ (no nested packages)
    out = []
    for base in (d, d / "src"):
        if base.is_dir():
            out += sorted(p for p in base.glob("*.pion"))
    return out


def dep_dir(tree, d, spec):
    m = re.search(r'path\s*=\s*"([^"]+)"', spec)
    if m:
        return (d / m.group(1)).resolve()
    return None


def params_of(text, pos):
    i = text.find("(", pos)
    if i < 0 or "\n\n" in text[pos:i]:
        return []
    depth, cur, out = 0, "", []
    for c in text[i:]:
        if c in "([{":
            depth += 1
            if depth == 1:
                continue
        if c in ")]}":
            depth -= 1
            if depth == 0:
                break
        if c == "," and depth == 1:
            out.append(cur.strip()); cur = ""
        else:
            cur += c
    if cur.strip():
        out.append(cur.strip())
    return out


def consumer_variants(alias, ddir):
    """One error template per declaration (public and private) of a dependency."""
    seen = set()
    for f in sources(ddir):
        if f.name.endswith("_test.pion"):
            continue
        t = f.read_text()
        for m in DECL.finditer(t):
            kind, name, pub = m["kind"].split()[-1], m["name"], bool(m["pub"])
            if (kind, name) in seen:
                continue
            seen.add((kind, name))
            q = f"{alias}::{name}"
            v = "pub" if pub else "priv"
            body = t[m.start():t.find("\n}", m.start())]
            head = f'import "{alias}"\n'
            wrap = lambda b, attr="": head + f"\n{attr}pub fn zz_probe(w : World) -> Unit {{\n  {b}\n}}\n"
            if kind == "fn":
                ps = params_of(t, m.end())
                n = len(ps)
                pos = ", ".join("1" for p in ps if "~" not in p.split(":")[0] and "?" not in p.split(":")[0])
                inst = "::" in name and ps and ps[0].split(":")[0].replace("mut ", "").replace("move ", "").strip() == "self"
                ty, _, meth = name.rpartition("::")
                T = {
                    "call0": f"let _ = {q}()",
                    "extra": f"let _ = {q}({', '.join(['()'] * (n + 1))})",
                    "badty": f"let _ = {q}({', '.join(['()'] * n)})",
                    "label": f"let _ = {q}(zz_label=1)",
                    "badret": f"let _zz : Map[Unit, Unit] = {q}({', '.join(['0'] * n)})",
                    "discard": f"{q}({', '.join(['0'] * n)})",
                    "value": f"let _zz : Unit = {q}",
                    "typo": f"let _ = {q}z(1)",
                    "dflt": f"let _zz : Unit = {q}({pos})",
                    "dfltspawn": f"scope(w, fn(s : Scope) -> Unit {{\n    spawn(s, fn() {{\n      let _ = {q}({pos})\n    }})\n  }})",
                    "spawn": f"let xs : Array[Int] = []\n  scope(w, fn(s : Scope) -> Unit {{\n    spawn(s, fn() {{\n      xs.push(1)\n      let _ = {q}({', '.join(['0'] * n)})\n    }})\n  }})",
                    "generic": f"let _ = {q}[Unit, Unit, Unit]({', '.join(['0'] * n)})",
                }
                labels = [p.split("~")[0].split("?")[0].strip() for p in ps if "~" in p.split(":")[0] or "?" in p.split(":")[0]]
                if labels:
                    T["labels"] = f"let _ = {q}({', '.join(l + '=()' for l in labels)}, {labels[0]}=1)"
                    T["labeltypo"] = f"let _ = {q}({labels[0]}z=1)"
                for k, b in T.items():
                    yield f"fn/{v}/{k}", q, wrap(b)
                yield f"fn/{v}/verify", q, head + f"\n#verify\npub fn zz_probe(a : Int) -> Int {{\n  let _ = {q}({', '.join(['a'] * n)})\n  a\n}}\n"
                yield f"fn/{v}/verifydflt", q, head + f"\n#verify\npub fn zz_probe(a : Int) -> Int {{\n  let _ = {q}({pos.replace('1', 'a')})\n  a\n}}\n"
                yield f"fn/{v}/noiodflt", q, head + f"\n#no_io\npub fn zz_probe(a : Int) -> Int {{\n  let _ = {q}({pos.replace('1', 'a')})\n  a\n}}\n"
                yield f"fn/{v}/noio", q, head + f"\n#no_io\npub fn zz_probe(a : Int) -> Int {{\n  let _ = {q}({', '.join(['a'] * n)})\n  a\n}}\n"
                yield f"fn/{v}/dup", q, head + f"\npub fn {name.replace('::', '_')}() -> Int {{ {q}(1, 2, 3, 4, 5, 6, 7, 8, 9) }}\npub fn {name.replace('::', '_')}() -> Int {{ 1 }}\n"
                if "::" not in name:
                    yield f"fn/{v}/use", q, head + f"\npub use {q}\npub use {q} as zz_two\npub use {q} as zz_two\n"
                    yield f"fn/{v}/unqualified", q, wrap(f"let _ = {name}()")
                if inst:
                    for k, a in (("m0", ""), ("mbad", ", ".join(["()"] * (n - 1))), ("mextra", ", ".join(["()"] * n)), ("mlabel", "zz=1")):
                        yield f"method/{v}/{k}", q, head + f"\npub fn zz_probe(x : {alias}::{ty}) -> Unit {{\n  let _ = x.{meth}({a})\n}}\n"
                    yield f"method/{v}/mtypo", q, head + f"\npub fn zz_probe(x : {alias}::{ty}) -> Unit {{\n  let _ = x.{meth}z()\n}}\n"
                    yield f"method/{v}/mdiscard", q, head + f"\npub fn zz_probe(x : {alias}::{ty}) -> Int {{\n  x.{meth}({', '.join(['0'] * (n - 1))})\n}}\n"
            elif kind == "let":
                T = {
                    "badty": f"let _zz : Map[Unit, Unit] = {q}",
                    "assign": f"{q} = 1",
                    "call": f"let _ = {q}(1)",
                    "field": f"let _ = {q}.zz_field",
                    "method": f"{q}.push(()); {q}.zz_method(1)",
                    "spawn": f"scope(w, fn(s : Scope) -> Unit {{\n    spawn(s, fn() {{\n      let _ = {q}\n    }})\n  }})",
                    "typo": f"let _ = {q}Z",
                }
                for k, b in T.items():
                    yield f"let/{v}/{k}", q, wrap(b.replace("; ", "\n  "))
                yield f"let/{v}/use", q, head + f"\npub use {q}\n"
                yield f"let/{v}/const", q, head + f"\npub let ZZ : Unit = {q}\n"
            elif kind in ("struct", "enum"):
                gm = re.match(r".*?" + re.escape(name) + r"\[([^\]]*)\]", body.split("{")[0], re.S)
                ga = "[" + ", ".join(["Int"] * (gm.group(1).count(",") + 1)) + "]" if gm else ""
                X = f"{q}{ga}"
                T = {
                    "badinit": f"let _zz : {X} = 1",
                    "arity": f"let _zz : Array[{q}[Int, Int, Int]] = []",
                    "eq": "let _ = x == x", "ord": "let _ = x < x", "interp": 'let _ = "a\\{x}"', "concat": "let _ = x + x",
                    "field": "let _ = x.zz_field", "assign": "x.zz_field = 1", "method": "let _ = x.zz_method()",
                    "match": "match x {\n  }", "matchbad": f"match x {{\n    {q}::ZzNope(_) => ()\n  }}",
                    "channel": f"let c : Channel[{X}] = Channel::new(1)\n  let _ = c.send(x)",
                    "mutex": "let _ = Mutex::new(x)",
                    "spawn": "scope(w, fn(s : Scope) -> Unit {\n    spawn(s, fn() {\n      let _ = x\n    })\n  })",
                    "map": f"let m : Map[{X}, Int] = Map::new()\n  m.set(x, 1)",
                    "contains": "let _ = [x].contains(x)",
                    "move": "let y = move x\n  let _ = x",
                    "static": f"let _ = {q}::zz_static(1)",
                    "lit0": f"let _ = {q}::{{}}", "litbad": f"let _ = {q}::{{ zz_field: 1 }}",
                    "spread": f"let _ = {q}::{{ ..x, zz_field: 1 }}",
                }
                if kind == "struct":
                    fields = re.findall(r"^  (priv )?(mut )?(\w+)\s*:\s*(.+)$", body, re.M)
                    for pr, mu, fn, fty in fields[:12]:
                        k = "priv" if pr else ("mut" if mu else "ro")
                        T[f"get_{k}_{fn}"] = f"let _zz : Map[Unit, Unit] = x.{fn}"
                        T[f"set_{k}_{fn}"] = f"x.{fn} = ()"
                        T[f"near_{k}_{fn}"] = f"let _ = x.{fn}z"
                    if fields:
                        T["litmiss"] = f"let _ = {q}::{{ {fields[0][2]}: () }}"
                        T["litall"] = f"let _ = {q}::{{ {', '.join(x[2] + ': ()' for x in fields)} }}"
                        T["litpat"] = f"let {q}::{{ {fields[0][2]}, .. }} = x"
                else:
                    vs = re.findall(r"^  ([A-Z]\w*)(\([^\n]*\))?", body, re.M)
                    for vn, va in vs[:8]:
                        T[f"ctor_{vn}"] = f"let _ = {q}::{vn}((), (), (), ())"
                        T[f"ctor0_{vn}"] = f"let _zz : Unit = {q}::{vn}"
                    if vs:
                        vn, va = vs[0]
                        T["nonexh"] = f"match x {{\n    {q}::{vn}{'(' + ', '.join(['_'] * (va.count(',') + 1)) + ')' if va else ''} => ()\n  }}"
                        T["patarity"] = f"match x {{\n    {q}::{vn}(_, _, _, _, _) => ()\n    _ => ()\n  }}"
                for k, b in T.items():
                    yield f"{kind}/{v}/{re.sub('_[^_].*', '', k) if k.startswith('ctor') else '_'.join(k.split('_')[:2])}", q, head + f"\npub fn zz_probe(w : World, x : {X}) -> Unit {{\n  {b}\n}}\n"
                for der in ("Eq", "Json", "Show"):
                    yield f"{kind}/{v}/derive{der}", q, head + f'\n#derive({der})\npub struct Zz {{\n  a : {X}\n}}\n'
                yield f"{kind}/{v}/use", q, head + f"\npub use {q}\n"
                yield f"{kind}/{v}/extern", q, head + f'\nextern "C" fn zz_c(x : {X}) -> {X} = "zz_c"\n'
                yield f"{kind}/{v}/let", q, head + f"\npub let ZZ : {X} = 1\n"
                yield f"{kind}/{v}/verify", q, head + f"\n#verify\npub fn zz_probe(x : {X}, y : {X}) -> Bool {{\n  let z = x\n  x == y\n}}\n"
                yield f"{kind}/{v}/inherent", q, head + f"\npub fn {q}::zz(self : {X}) -> Int {{ 1 }}\nstruct {name} {{ a : Int }}\nstruct {name} {{ a : Int }}\n"
                yield f"{kind}/{v}/into", q, head + f"\n#into\npub fn zz_into(v : {X}) -> Int {{ 1 }}\n\nfn zz_i(a~ : {X}) -> Int {{ 1 }}\npub fn zz_j() -> Int {{ zz_i(a=1) }}\n"
            elif kind == "trait":
                ms = re.findall(r"^  (?:fn )?(\w+)\(", body, re.M)
                yield f"trait/{v}/noimpl", q, head + f"\nstruct Zz {{ a : Int }}\nfn zz_g[T : {q}](x : T) -> Unit {{ () }}\npub fn zz_probe() -> Unit {{ zz_g(Zz::{{ a: 1 }}) }}\n"
                yield f"trait/{v}/emptyimpl", q, head + f"\nstruct Zz {{ a : Int }}\nimpl {q} for Zz {{\n}}\n"
                yield f"trait/{v}/badimpl", q, head + f"\nstruct Zz {{ a : Int }}\nimpl {q} for Zz {{\n" + "".join(f"  fn {x}(a : Unit, b : Unit, c : Unit) -> Unit {{ () }}\n" for x in ms) + "  fn zz_extra() -> Int { 1 }\n}\n"
                yield f"trait/{v}/dupimpl", q, head + f"\nimpl {q} for Int {{\n}}\nimpl {q} for Int {{\n}}\nimpl {q} for String {{\n}}\n"
                yield f"trait/{v}/dyn", q, head + f"\nstruct Zz {{ a : Int }}\npub fn zz_probe(x : dyn {q}) -> Unit {{ x.zz_nope() }}\npub fn zz_two() -> Unit {{ zz_probe(Zz::{{ a: 1 }}) }}\n"
                yield f"trait/{v}/use", q, head + f"\npub use {q}\n"
                yield f"trait/{v}/typo", q, head + f"\nfn zz_g[T : {q}z](x : T) -> Unit {{ () }}\n"


TOK = re.compile(r'"(?:[^"\\\n]|\\.)*"|//[^\n]*|[A-Za-z_]\w*|\d+L?|::|->|=>|==|!=|<=|>=|&&|\|\||\.\.|\S')


def site_variants(text, aliases, rnd):
    """Cross-package uses of a real file, each broken in one way."""
    for al in aliases:
        for m in re.finditer(r"\b" + re.escape(al) + r"::(\w+)((?:::\w+)?)", text):
            line = text.rfind("\n", 0, m.start()) + 1
            if text[line:m.start()].lstrip().startswith("//"):
                continue
            s, e = m.span()
            yield "site/typo", m[0], text[:e] + "zz" + text[e:]
            yield "site/nopkg", m[0], text[:s] + m[1] + m[2] + text[e:]
            yield "site/swapcase", m[0], text[:s] + al + "::" + (m[1][0].swapcase() + m[1][1:]) + m[2] + text[e:]
            if e < len(text) and text[e] == "(":
                close = text.find(")", e)
                yield "site/extraarg", m[0], text[:e + 1] + "(), " + text[e + 1:]
                yield "site/badlabel", m[0], text[:e + 1] + "zz_label=1, " + text[e + 1:]
                yield "site/noargs", m[0], text[:e + 1] + text[close:]
                yield "site/droparg", m[0], text[:e + 1] + (text[e + 1:].split(",", 1)[1] if "," in text[e + 1:close] else text[close:])
                yield "site/value", m[0], text[:e] + ".zz" + text[e:]


def random_variants(text, n, rnd):
    toks = [m for m in TOK.finditer(text) if not m[0].startswith("//")]
    idents = sorted({m[0] for m in toks if re.match(r"[A-Za-z_]\w*$", m[0])})
    if not idents:
        return
    for _ in range(n):
        m = rnd.choice(toks); op = rnd.choice(["del", "dup", "ident", "ident", "ident", "lit"])
        if op == "ident" and not re.match(r"[A-Za-z_]", m[0]):
            op = "del"
        r = {"del": "", "dup": m[0] + " " + m[0], "ident": rnd.choice(idents), "lit": rnd.choice(["1", '"s"', "()", "true", "[]", "None"])}[op]
        yield f"random/{op}", m[0], text[:m.start()] + r + text[m.end():]


class Server:
    def __init__(self, cache, target):
        self.cache, self.target = cache, target
        self.start()

    def start(self):
        env = dict(os.environ, PION_CACHE_DIR=str(self.cache), PION_CAS_TRACE="1")
        self.err = open(str(self.cache) + ".err", "ab")
        self.p = subprocess.Popen([PIONC, "check", "--server", str(self.target)], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=self.err, env=env)

    def ask(self, line):
        self.p.stdin.write(line); self.p.stdin.flush()
        return self.p.stdout.readline()

    def restart(self):
        self.p.kill(); self.p.wait(); self.start()


def diff_fields(a, b):
    """[(code, field, detail)] of two diagnostics lists (a: stub, b: source)."""
    if len(a) != len(b) or any(x["code"] != y["code"] or (x["file"], x["line"], x["col"]) != (y["file"], y["line"], y["col"]) for x, y in zip(a, b)):
        ka = collections.Counter(json.dumps(x, sort_keys=True) for x in a); kb = collections.Counter(json.dumps(x, sort_keys=True) for x in b)
        if ka == kb:
            return [("*", "order", "same diagnostics, other order")]
        out = [(json.loads(k)["code"], "presence", "only with stubs") for k in (ka - kb).elements()]
        return out + [(json.loads(k)["code"], "presence", "only with sources") for k in (kb - ka).elements()]
    out = []
    for x, y in zip(a, b):
        for k in sorted(set(x) | set(y)):
            if x.get(k) != y.get(k):
                d = ""
                if k == "edits":
                    ea, eb = x.get(k) or [], y.get(k) or []
                    miss = [e for e in eb if e not in ea]; more = [e for e in ea if e not in eb]
                    d = f"{x['message'].split(' ')[0]}: missing with stubs: {sorted({e['replacement'] for e in miss})}, extra with stubs: {sorted({e['replacement'] for e in more})}"
                out.append((x["code"], k, d))
    return out


def run_pkg(rel):
    rnd = random.Random(rel)
    slot = WORK / rel.replace("/", "_"); shutil.rmtree(slot, ignore_errors=True); slot.mkdir(parents=True)
    root = WORK / "tree" / rel
    name, deps = manifest(root)
    res = dict(pkg=rel, variants=0, clean=0, diffs=0, diags=collections.Counter(), cross=collections.Counter(), kinds=collections.Counter(), diff=collections.Counter(), examples={}, sample={}, errors=[], skipped=[])
    warm, cold = slot / "warm", slot / "cold"; warm.mkdir(); cold.mkdir()
    p = subprocess.run([PIONC, "check", "--json", str(root)], env=dict(os.environ, PION_CACHE_DIR=str(warm)), capture_output=True, text=True)
    if '"ok":true' not in p.stdout:
        res["errors"].append("baseline not clean: " + (p.stdout + p.stderr)[:600]); return res
    st, src = Server(warm, root), Server(cold, root)
    base = [s.ask(b'{"id":0}\n') for s in (st, src)]
    if base[0] != base[1]:
        res["errors"].append("baseline differs")
    trace = [open(str(c) + ".err").read() for c in (warm, cold)]
    res["trace"] = dict(stub_hit=trace[0].count(" HIT "), stub_miss=trace[0].count(" MISS "), src_hit=trace[1].count(" HIT "), src_miss=trace[1].count(" MISS "))
    files = [f for f in sources(root)]
    prod = [f for f in files if not f.name.endswith("_test.pion")]
    tests = [f for f in files if f.name.endswith("_test.pion")]
    newdir = "src/" if (root / "src").is_dir() else ""
    aliases = {}
    for al, spec in deps.items():
        dd = dep_dir(WORK / "tree", root, spec) or (WORK / "tree" / "std" / al if "std = true" in spec else None)
        if dd and dd.is_dir():
            aliases[al] = dd
        else:
            res["skipped"].append(al)  # a git dependency: no templates from its sources

    def gen():
        if rel.startswith(HERE + "/app"):
            for k, txt, wt, *at in hand.cases():
                if (at or ["app3"])[0] != rel[len(HERE) + 1:]:
                    continue
                yield True, "hand/" + k, k, {newdir + ("zz_probe_test.pion" if wt else "zz_probe.pion"): txt}, wt
        for al, dd in aliases.items():
            if rel.startswith(HERE) and dd.parent.name == "std":
                continue  # the packages of REAL have these
            for k, q, txt in consumer_variants(al, dd):
                yield True, k, q, {newdir + "zz_probe.pion": txt}, False
        for f in prod:
            t = f.read_text(); r = str(f.relative_to(root)).replace(os.sep, "/")
            vs = list(site_variants(t, aliases, rnd))
            if len(vs) > A.cap:
                vs = rnd.sample(vs, A.cap)
            for k, q, txt in vs:
                yield True, k, q, {r: txt}, False
            for k, q, txt in random_variants(t, A.random // len(prod) + 1, rnd):
                yield False, k, q, {r: txt}, False
        for f in tests:
            t = f.read_text(); r = str(f.relative_to(root)).replace(os.sep, "/")
            for k, q, txt in random_variants(t, A.random // 4 // len(tests) + 1, rnd):
                yield False, "test-" + k, q, {r: txt}, True

    for i, (cross, kind, q, fs, wt) in enumerate(gen(), 1):
        req = dict(id=i, files=fs)
        if wt:
            req["include_tests"] = True
        line = (json.dumps(req) + "\n").encode()
        ra, rb = st.ask(line), src.ask(line)
        res["variants"] += 1; res["kinds"][kind] += 1
        if not ra or not rb:
            res["errors"].append(f"server died on {kind} {q}: stub={bool(ra)} src={bool(rb)}"); st.restart(); src.restart(); continue
        if b'.pionstub"' in ra:
            res["errors"].append(f"a position in a stub on {kind} {q}")
        a, b = json.loads(ra), json.loads(rb)
        if "protocol_error" in b:
            res["errors"].append(b["protocol_error"]); break
        if b["ok"] and a["ok"]:
            res["clean"] += 1
        for c in {d["code"] for d in b["diagnostics"]}:
            res["diags"][c] += 1
            if cross:
                res["cross"][c] += 1
            key = f"{c}|{kind}"
            if key not in res["sample"]:
                res["sample"][key] = dict(files=fs, tests=wt)
        if ra != rb:
            res["diffs"] += 1
            if a["ok"] != b["ok"]:
                res["diff"][f"flip|ok|{'accepted' if a['ok'] else 'rejected'} only with stubs"] += 1
            for code, field, detail in (diff_fields(a["diagnostics"], b["diagnostics"]) or [("?", "raw", "raw bytes")]):
                key = f"{code}|{field}|{detail}"
                res["diff"][key] += 1
                ex = res["examples"].setdefault(key, [])
                if len(ex) < 3:
                    ex.append(dict(kind=kind, sym=q, stub=[d for d in a["diagnostics"] if d not in b["diagnostics"]][:2], src=[d for d in b["diagnostics"] if d not in a["diagnostics"]][:2], files=fs, tests=wt))
    for s in (st, src):
        s.p.stdin.close(); s.p.wait()
    return res


def main():
    WORK.mkdir(parents=True, exist_ok=True)
    tree = WORK / "tree"; shutil.rmtree(tree, ignore_errors=True)
    for d in ("std", "examples", "benchmarks", "tools", "site", "tests/lean/algos", "tests/e2e"):
        shutil.copytree(REPO / d, tree / d, symlinks=True)
    pk = [HERE + "/app", HERE + "/app2", HERE + "/app3", HERE + "/app4", HERE + "/lib"] + REAL
    pk = [p for p in pk if A.only in p]
    with ProcessPoolExecutor(A.jobs) as ex:
        rs = list(ex.map(run_pkg, pk))
    (WORK / "result.json").write_text(json.dumps(rs, indent=1))
    tot = collections.Counter(); diags = collections.Counter(); cross = collections.Counter(); diff = collections.Counter()
    for r in rs:
        tot["variants"] += r["variants"]; tot["clean"] += r["clean"]; tot["diffs"] += r["diffs"]
        diags += r["diags"]; cross += r["cross"]; diff += r["diff"]
        if not A.quiet or r["diffs"] or r["errors"]:
            print(r["pkg"], r["variants"], "clean", r["clean"], "diffs", r["diffs"], r.get("trace"), sorted(set(r["errors"]))[:3], *(["no templates for", *r["skipped"]] if r["skipped"] else []))
    for r in rs:
        by = collections.defaultdict(list)
        for key in r["sample"]:
            c, k = key.split("|")
            if k.startswith("hand/"):
                by[k[5:]].append(c)
        if by and not A.quiet:
            print("HAND", json.dumps(by), "no diagnostic:", sorted({c[0] for c in hand.cases()} - set(by)))
    print("TOTAL", dict(tot))
    if not A.quiet:
        print("CODES (variants, cross-package)", {k: (v, cross[k]) for k, v in diags.most_common()})
    for k, v in diff.most_common():
        print("DIFF", v, k)
    assert tot["variants"] > tot["clean"] > 0, "no variants"
    # Every package needs a warm side with stubs and a cold side without them.
    bad = [r["pkg"] for r in rs if r["diffs"] or r["errors"] or r["trace"]["stub_miss"] or r["trace"]["src_hit"] or not r["trace"]["stub_hit"]]
    if bad:
        sys.exit(f"FAIL: {bad}")
    print("[PASS] stub and source diagnostics agree")


if __name__ == "__main__":
    main()
