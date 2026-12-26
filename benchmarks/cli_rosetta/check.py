#!/usr/bin/env python3
"""Checks that a relman-min implementation behaves as SPEC.md says.

    python3 benchmarks/cli_rosetta/check.py <relman-min executable>...

Every case runs against a local HTTP server started here. What each case
compares (stdout or a file byte for byte, a file as parsed JSON, an exit
code, or only that stderr is not empty) is listed case by case in SPEC.md
("What check.py compares"). Exits 1 when any implementation fails a case;
prints the failures.
"""
import http.server
import json
import re
import os
import shutil
import signal
import socketserver
import subprocess
import sys
import tempfile
import threading
import time

# Output is UTF-8 whatever the locale says (a Windows console or pipe
# defaults to cp1252, and a caller decodes this output as UTF-8).
sys.stdout.reconfigure(encoding="utf-8")
sys.stderr.reconfigure(encoding="utf-8")

BLOB = bytes((i * 7 + i // 251) & 0xFF for i in range(1 << 20))


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def send(self, status, body):
        self.send_response(status)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Content-Type", "text/plain")
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path == "/hello":
            self.send(200, b'hello "world"\n')
        elif self.path == "/auth":
            self.send(200, ("auth=" + (self.headers.get("Authorization") or "") + "\n").encode())
        elif self.path == "/blob":
            self.send(200, BLOB)
        elif self.path.startswith("/big/"):
            n = int(self.path[5:])
            self.send_response(200)
            self.send_header("Content-Length", str(n))
            self.end_headers()
            chunk = bytes(65536)
            while n > 0:
                k = min(n, len(chunk))
                self.wfile.write(chunk[:k])
                n -= k
        else:
            self.send(404, b"not found\n")


class Server(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True


def start_server():
    srv = Server(("127.0.0.1", 0), Handler)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    return srv, "http://127.0.0.1:%d" % srv.server_address[1]


def run(exe, args, env=None, timeout=30):
    e = {k: v for k, v in os.environ.items() if k not in ("RELMAN_TOKEN", "RELMAN_MIN_CONFIG", "http_proxy", "HTTP_PROXY", "no_proxy", "NO_PROXY")}
    e.update(env or {})
    p = subprocess.run([exe] + args, env=e, capture_output=True, timeout=timeout)
    return p.returncode, p.stdout, p.stderr


def slurp(path):
    """The file's bytes, or None when it is not there (a program that
    never wrote it fails the comparison instead of stopping the check)."""
    try:
        with open(path, "rb") as fh:
            return fh.read()
    except FileNotFoundError:
        return None


def check(exe, base):
    fails = []

    def expect(what, got, want):
        if got != want:
            fails.append("%s: got %r, want %r" % (what, got, want))

    def case(args, code, stdout=None, stderr_nonempty=None, env=None):
        c, o, e = run(exe, args, env)
        label = " ".join(args)
        expect(label + " (exit)", c, code)
        if stdout is not None:
            expect(label + " (stdout)", o, stdout)
        if stderr_nonempty is not None:
            expect(label + " (stderr non-empty)", len(e) > 0, stderr_nonempty)

    for a in (["-V"], ["--version"]):
        case(a, 0, b"relman-min 0.1.0\n")
    for a in (["-h"], ["--help"]):
        c, o, _ = run(exe, a)
        expect(" ".join(a) + " (exit)", c, 0)
        expect(" ".join(a) + " (stdout non-empty)", len(o) > 0, True)
    for a in ([], ["frob"], ["api"], ["config"], ["config", "a", "b", "c"], ["run"], ["--nope"]):
        case(a, 2, b"", True)
    case(["api", base + "/hello"], 0, b'hello "world"\n')
    case(["api", base + "/auth", "--token", "abc"], 0, b"auth=Bearer abc\n")
    case(["api", base + "/auth"], 0, b"auth=Bearer xyz\n", env={"RELMAN_TOKEN": "xyz"})
    case(["api", base + "/auth", "--token", "abc"], 0, b"auth=Bearer abc\n", env={"RELMAN_TOKEN": "xyz"})
    want_json = b'{"status":200,"body":"hello \\"world\\"\\n"}\n'
    case(["--json", "api", base + "/hello"], 0, want_json)
    case(["api", base + "/hello", "--json"], 0, want_json)
    case(["api", base + "/missing"], 1, b"not found\n")
    case(["--json", "api", base + "/missing"], 1, b'{"status":404,"body":"not found\\n"}\n')
    case(["api", "http://127.0.0.1:1/"], 1, b"", True)

    tmp = tempfile.mkdtemp(prefix="rosetta-")
    try:
        f = os.path.join(tmp, "f.bin")
        case(["download", base + "/blob", "-o", f], 0, b"")
        expect("download content", slurp(f), BLOB)
        g = os.path.join(tmp, "g.bin")
        case(["download", base + "/missing", "-o", g], 1)
        expect("download 404 leaves no file", os.path.exists(g), False)
        # The last step fails (the target is a directory, which the rename
        # cannot replace): non-zero, the directory as it was, and no
        # temporary file left beside it.
        last = os.path.join(tmp, "last")
        os.makedirs(os.path.join(last, "d.bin"))
        with open(os.path.join(last, "d.bin", "inside"), "wb") as fh:
            fh.write(b"keep")
        case(["download", base + "/blob", "-o", os.path.join(last, "d.bin")], 1)
        expect("download whose rename fails: the target as it was", os.listdir(os.path.join(last, "d.bin")), ["inside"])
        expect("download whose rename fails: nothing left beside it", sorted(os.listdir(last)), ["d.bin"])

        cfg = {"RELMAN_MIN_CONFIG": os.path.join(tmp, "sub", "config.json")}
        for kv in (["a", "1"], ["b", "2"], ["a", "3"]):
            case(["config"] + kv, 0, b"", env=cfg)
        expect("config file", slurp(cfg["RELMAN_MIN_CONFIG"]), b'{"b":"2","a":"3"}')
        case(["config", "a"], 0, b'"3"\n', env=cfg)
        case(["--json", "config", "a"], 0, b'"3"\n', env=cfg)
        case(["config", "zz"], 1, b"", True, env=cfg)
        case(["config", "q", 'x"y\\z'], 0, b"", env=cfg)
        expect("config file escapes", slurp(cfg["RELMAN_MIN_CONFIG"]), b'{"b":"2","a":"3","q":"x\\"y\\\\z"}')
        case(["config", "q"], 0, b'"x\\"y\\\\z"\n', env=cfg)
        # A config file that exists but cannot be read is an error, not an
        # empty config: non-zero exit, and the file is left as it was.
        if os.geteuid() != 0:
            ro = os.path.join(tmp, "unreadable.json")
            with open(ro, "wb") as fh:
                fh.write(b'{"original":"kept"}')
            os.chmod(ro, 0o200)
            try:
                c, _, e = run(exe, ["config", "new", "value"], {"RELMAN_MIN_CONFIG": ro})
            finally:
                if os.path.exists(ro):  # a program may have removed it
                    os.chmod(ro, 0o600)
            expect("config unreadable (exit non-zero)", c != 0, True)
            expect("config unreadable (stderr non-empty)", len(e) > 0, True)
            expect("config unreadable (file unchanged)", slurp(ro), b'{"original":"kept"}')

        # Temporary files: a file beside the target whose name a careless
        # program would pick (`.part`, `.tmp`) is never written or removed, and
        # nothing is left behind.
        nb = os.path.join(tmp, "nb")
        os.makedirs(nb)
        neighbours = ["f.bin.part", "f.bin.tmp", ".f.bin.part", "f.bin.0.part",
                      ".config.json.tmp", "config.json.tmp", "config.json.part", "config.json.0.tmp"]
        for n in neighbours:
            with open(os.path.join(nb, n), "wb") as fh:
                fh.write(b"keep")
        case(["download", base + "/blob", "-o", os.path.join(nb, "f.bin")], 0, b"")
        case(["config", "a", "1"], 0, b"", env={"RELMAN_MIN_CONFIG": os.path.join(nb, "config.json")})
        for n in neighbours:
            np_ = os.path.join(nb, n)
            expect("neighbour %s untouched" % n, slurp(np_), b"keep")
        expect("nothing left beside the targets", sorted(os.listdir(nb)), sorted(neighbours + ["f.bin", "config.json"]))

        # A config of 300 keys, in JSON with whitespace: every key kept, in order.
        big = os.path.join(tmp, "big", "config.json")
        os.makedirs(os.path.dirname(big))
        keys300 = ["k%03d" % i for i in range(300)]
        with open(big, "w", encoding="utf-8") as fh:
            fh.write("{\n" + ",\n".join('  "%s" : "v%s"' % (k, k) for k in keys300) + "\n}\n")
        case(["config", "k150"], 0, b'"vk150"\n', env={"RELMAN_MIN_CONFIG": big})
        case(["config", "new", "x"], 0, b"", env={"RELMAN_MIN_CONFIG": big})
        try:
            doc = json.loads(slurp(big))
        except (ValueError, TypeError):
            doc = None
        got = list(doc.items()) if isinstance(doc, dict) else None
        want = [(k, "v" + k) for k in keys300] + [("new", "x")]
        expect("300 keys + 1 after an update, in order", True if got == want else "%s keys, first difference at %s" % (len(got) if got else None,
                                                                         next((i for i, (x, y) in enumerate(zip(got or [], want)) if x != y), None)), True)

        # Two writers at once: both succeed and the file stays one valid object
        # holding the whole previous snapshot, every key with its value (one of
        # the two new keys may lose the race, not both).
        try:
            prev = json.loads(slurp(big))
        except (ValueError, TypeError):
            prev = None
        for round_ in range(3):
            new_keys = ["w%d_%d" % (round_, i) for i in range(2)]
            procs = [subprocess.Popen([exe, "config", k, "v"], env=dict(os.environ, RELMAN_MIN_CONFIG=big),
                                      stdout=subprocess.DEVNULL, stderr=subprocess.PIPE) for k in new_keys]
            codes = []
            for pr in procs:
                try:
                    pr.communicate(timeout=30)
                except subprocess.TimeoutExpired:
                    pr.kill()
                    pr.communicate()
                codes.append(pr.returncode)
            try:
                doc = json.loads(slurp(big))
            except (ValueError, TypeError):
                doc = None
            expect("two writers at once (round %d): exit codes" % round_, codes, [0, 0])
            expect("two writers at once (round %d): snapshot kept" % round_, snapshot_kept(prev, doc, new_keys, "v"), None)
            prev = doc
        expect("nothing left beside the config after the races", sorted(os.listdir(os.path.dirname(big))), ["config.json"])

        # A NUL character (\u0000) in a value: either kept whole when another
        # key is written (no truncation at the NUL), or the write refused with
        # the file unchanged.
        np2 = os.path.join(tmp, "nul.json")
        with open(np2, "wb") as fh:
            fh.write(NUL_BEFORE)
        c, _, e = run(exe, ["config", "b", "z"], {"RELMAN_MIN_CONFIG": np2})
        expect("config with \\u0000 in a value: kept whole or refused", judge_nul(c, e, slurp(np2)), None)

        # A config that is not a JSON object of strings is not overwritten.
        for bad in (b'{"a": ', b'["a", "b"]', b'{"a":"1"} trailing'):
            bp = os.path.join(tmp, "bad.json")
            with open(bp, "wb") as fh:
                fh.write(bad)
            c, _, e = run(exe, ["config", "x", "y"], {"RELMAN_MIN_CONFIG": bp})
            expect("corrupt config %r (exit non-zero, stderr)" % bad, (c != 0, len(e) > 0), (True, True))
            expect("corrupt config %r (file unchanged)" % bad, slurp(bp), bad)

        # A config with a value that is not a string (a big integer, a long
        # fraction): setting another key either keeps that value byte for
        # byte or fails and leaves the file as it was. Never a rewritten
        # number.
        for raw in NUMBERS:
            bp = os.path.join(tmp, "num.json")
            text = number_config(raw)
            with open(bp, "wb") as fh:
                fh.write(text)
            c, _, e = run(exe, ["config", "a", "2"], {"RELMAN_MIN_CONFIG": bp})
            expect("config with %s in another key: kept or refused" % raw.decode(), judge_number(raw, c, e, slurp(bp)), None)

        # What is to be written is checked too. A value that is not UTF-8,
        # and a key that is not UTF-8 and would turn into U+FFFD, the name of
        # a key already there: refused with the file unchanged, or written
        # with every earlier key still readable and unchanged.
        for name, before, args, new_key, new_value in UTF8_CASES:
            bp = os.path.join(tmp, "u8.json")
            with open(bp, "wb") as fh:
                fh.write(before)
            c, _, e = run(exe, args, {"RELMAN_MIN_CONFIG": bp})
            expect("config with %s: done or refused" % name, judge_utf8(before, c, e, slurp(bp), new_key, new_value), None)

        case(["run", "--", "sh", "-c", "exit 7"], 7)
        case(["run", "--", "sh", "-c", "echo out; echo err >&2"], 0, b"out\n")
        case(["run", "--", "/nonexistent/program"], 1, None, True)
        for sig, code in ((signal.SIGTERM, 143), (signal.SIGINT, 130)):
            pidf = os.path.join(tmp, "child.pid")
            if os.path.exists(pidf):
                os.remove(pidf)
            p = subprocess.Popen([exe, "run", "--", "sh", "-c", "echo $$ > %s; exec sleep 30" % pidf], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
            deadline = time.time() + 10
            while time.time() < deadline and not (os.path.exists(pidf) and open(pidf, encoding="utf-8").read().endswith("\n")):
                time.sleep(0.01)
            if not os.path.exists(pidf):
                p.kill()
                p.wait()
                fails.append("run -- sh ... (signal %s): the command never started" % sig.name)
                continue
            child = int(open(pidf, encoding="utf-8").read())
            p.send_signal(sig)
            try:
                c = p.wait(timeout=10)
            except subprocess.TimeoutExpired:
                p.kill()
                c = None
            expect("run killed by %s (exit)" % sig.name, c, code)
            gone = False
            for _ in range(200):
                try:
                    os.kill(child, 0)
                    time.sleep(0.01)
                except ProcessLookupError:
                    gone = True
                    break
            expect("run killed by %s (child gone)" % sig.name, gone, True)
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    return fails


def snapshot_kept(prev, doc, new_keys, value):
    """None when `doc` is an object holding every key of `prev` with the same
    value and at least one of `new_keys` (with `value`), nothing else; else
    what is wrong."""
    if not isinstance(prev, dict):
        return "no previous snapshot"
    if not isinstance(doc, dict):
        return "the file is not a JSON object"
    dropped = [k for k in prev if k not in doc]
    changed = [k for k in prev if k in doc and doc[k] != prev[k]]
    added = [k for k in doc if k not in prev]
    if dropped or changed:
        return "dropped %s, changed %s" % (dropped[:5], changed[:5])
    if not added or any(k not in new_keys or doc[k] != value for k in added):
        return "added %s, want one or both of %s" % (added[:5], new_keys)
    return None


NUMBERS = (b'18446744073709551615', b'9007199254740993.0', b'0.123456789012345678901')


def number_config(raw):
    return b'{"big":' + raw + b',"a":"1"}'


def strict_json(data):
    """`data` as one JSON object of a valid UTF-8 text, numbers kept as their
    text (`("num", "...")`), no key twice and no string (key or value) with
    a lone surrogate escape (`"\\udcff"`: not a Unicode text) at any depth,
    arrays included, and no `NaN` / `Infinity` (not JSON); None when it is
    not that, or when there is no file (`data` None)."""
    def text(x):
        if isinstance(x, str):
            x.encode("utf-8")  # a lone surrogate raises UnicodeEncodeError, a ValueError
        elif isinstance(x, list):
            for y in x:
                text(y)
        return x

    def constant(t):
        raise ValueError("not JSON: " + t)

    def pairs(ps):
        keys = [text(k) for k, _ in ps]
        for _, v in ps:
            text(v)
        if len(keys) != len(set(keys)):
            raise ValueError("a key twice")
        return dict(ps)
    if data is None:
        return None
    try:
        doc = json.loads(data.decode("utf-8"), object_pairs_hook=pairs,
                         parse_int=lambda t: ("num", t), parse_float=lambda t: ("num", t),
                         parse_constant=constant)
    except (UnicodeDecodeError, ValueError):
        return None
    return doc if isinstance(doc, dict) else None


def refused(code, stderr, after, before):
    """None when the command failed, said why on stderr and left the file
    as it was; else what is wrong."""
    if code == 0:
        return "it did not fail"
    if not stderr:
        return "it failed without saying why on stderr"
    if after != before:
        return "it failed but changed the file"
    return None


def judge_number(raw, code, stderr, after):
    """`config a 2` on `number_config(raw)`. Refused: see `refused`. Done:
    exactly the keys big and a, a = "2", and big the number `raw` as written
    (from the same parse; a key twice is not done). Anything else, "it
    succeeded and nothing happened" included, is wrong."""
    before = number_config(raw)
    if code != 0:
        return refused(code, stderr, after, before)
    if after is None:
        return "it exited 0 and the file is gone"
    doc = strict_json(after)
    if doc is None:
        return "written, but not one JSON object of Unicode text, or a key twice"
    if sorted(doc) != ["a", "big"] or doc["a"] != "2":
        return "written, but not exactly big and a = \"2\""
    if doc["big"] != ("num", raw.decode()):
        return "written, but big is %r, not %s" % (doc["big"], raw.decode())
    return None


UTF8_CASES = (
    # (name, file before, arguments, the new key's name or None for any one
    #  new key, the new value or None for any string)
    ("a value that is not UTF-8", b'{"keep":"before"}', ["config", "other", b"\xff"], "other", None),
    ("a key that is not UTF-8, U+FFFD once written", '{"�":"x","a":"1"}'.encode(), ["config", b"\xff", "y"], None, "y"),
)


def judge_utf8(before, code, stderr, after, new_key, new_value):
    """Refused: see `refused`. Done: a valid UTF-8 JSON object with every
    key of `before` and its value, plus exactly one new key (`new_key` when
    given; another than every earlier key) holding a string (`new_value`
    when given). Anything else, "it succeeded and nothing happened"
    included, is wrong."""
    if code != 0:
        return refused(code, stderr, after, before)
    if after is None:
        return "it exited 0 and the file is gone"
    doc = strict_json(after)
    if doc is None:
        return "written, but not one JSON object of Unicode text (UTF-8, no lone surrogate), or a key twice"
    old = strict_json(before)
    if any(doc.get(k) != v for k, v in old.items()):
        return "written, but an earlier key is gone or changed"
    added = [k for k in doc if k not in old]
    if len(added) != 1:
        return "written, but %d new keys, not 1" % len(added)
    k = added[0]
    if new_key is not None and k != new_key:
        return "written, but the new key is %r, not %r" % (k, new_key)
    if not isinstance(doc[k], str) or (new_value is not None and doc[k] != new_value):
        return "written, but the new value is %r" % (doc[k],)
    return None


NUL_BEFORE = b'{"a": "x\\u0000y"}'


def judge_nul(code, stderr, after):
    """`config b z` on `NUL_BEFORE`. Refused: see `refused`. Done: exactly
    a = "x\\x00y" (whole) and b = "z"."""
    if code != 0:
        return refused(code, stderr, after, NUL_BEFORE)
    if after is None:
        return "it exited 0 and the file is gone"
    doc = strict_json(after)
    if doc != {"a": "x\x00y", "b": "z"}:
        return "written, but not exactly a = \"x\\u0000y\" and b = \"z\": %r" % (doc,)
    return None


def self_test_judges():
    """Every judge against fake implementations: a right refusal and a right
    result must pass; "exit 0, nothing written", "written wrong" and the
    other wrong ones must fail."""
    raw = NUMBERS[0]
    good_kept = b'{"big":' + raw + b',"a":"2"}'
    u0, u1 = UTF8_CASES
    J = lambda c, code, err, after: judge_utf8(c[1], code, err, after, c[3], c[4])
    parsed = lambda doc: None if doc is not None else "refused by strict_json"
    cases = [
        # judge_number
        (lambda: judge_number(raw, 1, b"refused", number_config(raw)), True),
        (lambda: judge_number(raw, 0, b"", good_kept), True),
        (lambda: judge_number(raw, 0, b"", number_config(raw)), False),                       # exit 0, nothing written
        (lambda: judge_number(raw, 0, b"", b'{"big":1.8446744073709552e+19,"a":"2"}'), False),  # written wrong: number rewritten
        (lambda: judge_number(raw, 0, b"", b'{"big":' + raw + b'0,"a":"2"}'), False),          # a longer number
        (lambda: judge_number(raw, 0, b"", b'{"big":' + raw + b',"big":0,"a":"2"}'), False),   # a key twice
        (lambda: judge_number(raw, 0, b"", b'{"a":"2"}'), False),                              # number dropped
        (lambda: judge_number(raw, 1, b"", number_config(raw)), False),                       # refused without saying why
        (lambda: judge_number(raw, 1, b"no", b'{}'), False),                                   # refused, file changed
        # judge_utf8, value case
        (lambda: J(u0, 1, b"refused", u0[1]), True),
        (lambda: J(u0, 0, b"", b'{"keep":"before","other":"\\ufffd"}'), True),                 # accepted, replaced
        (lambda: J(u0, 0, b"", u0[1]), False),                                                 # exit 0, nothing written
        (lambda: J(u0, 0, b"", b'{"keep":"before","other":"\xff"}'), False),                   # written wrong: not UTF-8
        (lambda: J(u0, 0, b"", b'{"other":"?"}'), False),                                      # keep lost
        (lambda: J(u0, 0, b"", b'{"keep":"before","other":1}'), False),                       # not a string
        (lambda: J(u0, 0, b"", b'{"keep":"before","other":"\\udcff"}'), False),                # written wrong: a lone surrogate
        # judge_utf8, key case
        (lambda: J(u1, 1, b"refused", u1[1]), True),
        (lambda: J(u1, 0, b"", '{"�":"x","a":"1","\\u00ff":"y"}'.encode()), True),       # kept, another key
        (lambda: J(u1, 0, b"", u1[1]), False),                                                 # exit 0, nothing written
        (lambda: J(u1, 0, b"", '{"�":"y","a":"1"}'.encode()), False),                    # written wrong: merged
        (lambda: J(u1, 0, b"", '{"�":"x","a":"1","k":"z"}'.encode()), False),            # wrong value
        (lambda: J(u1, 0, b"", '{"\ufffd":"x","a":"1","\\udcff":"y"}'.encode()), False),     # written wrong: a lone surrogate key
        (lambda: J(u1, 1, b"", u1[1]), False),                                                 # refused without saying why
        # strict_json itself
        (lambda: parsed(strict_json(b'{"a":"1"}')), True),
        (lambda: parsed(strict_json(b'{"a":"1","l":["x",{"y":"z"}]}')), True),
        (lambda: parsed(strict_json(None)), False),                                            # no file
        (lambda: parsed(strict_json(b'{"x":NaN}')), False),                                    # not JSON
        (lambda: parsed(strict_json(b'{"x":-Infinity}')), False),
        (lambda: parsed(strict_json(b'{"x":["ok","\\udcff"]}')), False),                     # a lone surrogate in an array
        (lambda: parsed(strict_json(b'{"x":[{"\\udcff":"y"}]}')), False),                    # ... as a key inside an array
        # the program deleted the file and exited 0
        (lambda: judge_number(raw, 0, b"", None), False),
        (lambda: J(u0, 0, b"", None), False),
        (lambda: J(u1, 0, b"", None), False),
        (lambda: judge_nul(0, b"", None), False),
        (lambda: judge_number(raw, 1, b"refused", None), False),                              # refused, but deleted it
        # judge_nul
        (lambda: judge_nul(1, b"refused", NUL_BEFORE), True),
        (lambda: judge_nul(0, b"", b'{"a":"x\\u0000y","b":"z"}'), True),
        (lambda: judge_nul(0, b"", NUL_BEFORE), False),                                        # exit 0, nothing written
        (lambda: judge_nul(0, b"", b'{"a":"x","b":"z"}'), False),                              # written wrong: truncated
        # snapshot_kept (two writers at once)
        (lambda: snapshot_kept({"a": "1"}, {"a": "1", "n0": "v"}, ["n0", "n1"], "v"), True),
        (lambda: snapshot_kept({"a": "1"}, {"a": "1"}, ["n0", "n1"], "v"), False),            # nothing written
        (lambda: snapshot_kept({"a": "1"}, {"a": "2", "n0": "v"}, ["n0", "n1"], "v"), False),  # written wrong
    ]
    bad = [i for i, (f, ok) in enumerate(cases) if (f() is None) != ok]
    for i in bad:
        print("[FAIL] check.py self-test: judge case %d should be %s" % (i, "accepted" if cases[i][1] else "refused"))
    return not bad


def self_test():
    """snapshot_kept against snapshots it must refuse (and two it accepts)."""
    prev = {"a": "1", "b": "2"}
    cases = [
        ({"a": "1", "b": "2", "n0": "v"}, True),
        ({"a": "1", "b": "2", "n0": "v", "n1": "v"}, True),
        ({"a": "1", "n0": "v"}, False),             # a key dropped
        ({"a": "1", "b": "X", "n0": "v"}, False),   # a value changed
        ({"a": "1", "b": "2"}, False),              # both new keys lost
        ({"a": "1", "b": "2", "zz": "v"}, False),   # a key nobody wrote
        ({"a": "1", "b": "2", "n0": "w"}, False),   # a new key with another value
        (None, False),                               # not an object
    ]
    bad = [(doc, ok) for doc, ok in cases if (snapshot_kept(prev, doc, ["n0", "n1"], "v") is None) != ok]
    for doc, ok in bad:
        print("[FAIL] check.py self-test: %r should be %s" % (doc, "accepted" if ok else "refused"))
    return not bad


def main():
    if not self_test() or not self_test_judges():
        sys.exit(1)
    srv, base = start_server()
    bad = 0
    for exe in sys.argv[1:]:
        try:
            fails = check(os.path.abspath(exe), base)
        except Exception as ex:  # a program that removed or replaced what a check reads fails, and the rest still run
            fails = ["check.py could not go on: %s: %s" % (type(ex).__name__, ex)]
        print("%-50s %s" % (exe, "ok" if not fails else "%d FAILED" % len(fails)))
        for f in fails:
            print("    " + f)
        bad += bool(fails)
    srv.shutdown()
    sys.exit(1 if bad else 0)


if __name__ == "__main__":
    main()
