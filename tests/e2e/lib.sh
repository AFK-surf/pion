# Shared helpers for E2E scripts: `. "$(dirname -- "$0")/../lib.sh"` right after `set -eu`.
# Each run_e2e.sh still runs alone (`sh run_e2e.sh <pionc>`).

# wf: write a here-document to a file through the shell itself,
#   wf > "$f" <<'EOF' ... EOF        (same bytes as `cat > "$f" <<'EOF'`)
# without a process per file: a fork + exec of cat costs ~4 ms on macOS, and
# some suites write hundreds of fixture files.
wf() {
  while IFS= read -r _wf_line; do printf '%s\n' "$_wf_line"; done
}

# e2e_seed_ccver <cas_dir>: copy pre-warmed immutable compiler/linker probe
# files from $PION_E2E_CCVER_SEED into <cas_dir>/ccver so isolated caches skip
# cold `cc --version` / `-dumpmachine` / libSystem probes.
# Copies rather than hardlinks so suites that copy one seeded CAS onto another
# never hit `cp: are the same file`.
# Never call on caches that assert empty or exact `ccver/` counts.
e2e_seed_ccver() {
  [ -z "${TOOLCHAINS:-}" ] || return 0
  [ -n "${PION_E2E_CCVER_SEED:-}" ] && [ -d "$PION_E2E_CCVER_SEED" ] || return 0
  [ ! -e "$1/ccver" ] || return 0
  _e2e_cv_dst="$1/ccver"
  _e2e_cv_src="$PION_E2E_CCVER_SEED"
  set --
  for _e2e_cvf in "$_e2e_cv_src"/*; do
    [ -f "$_e2e_cvf" ] && [ ! -L "$_e2e_cvf" ] && set -- "$@" "$_e2e_cvf"
  done
  [ "$#" -gt 0 ] || return 0
  mkdir -p "$_e2e_cv_dst" 2>/dev/null || return 0
  cp -f "$@" "$_e2e_cv_dst/" 2>/dev/null || true
}

# unit_recs_open <cas>: the records of its `usig/*.rec` as files in `<cas>.recs`
# (`<source sha256>.sig`, `<unit key>.objs`, ... see unit_recs.py).
# unit_recs_close <cas>: put the files of `<cas>.recs` back.
E2E_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
unit_recs_open() { python3 -S "$E2E_DIR/unit_recs.py" unpack "$1" "$1.recs"; }
unit_recs_close() { python3 -S "$E2E_DIR/unit_recs.py" pack "$1.recs" "$1"; }

# Run two independent fixture groups. Keep the Linux pool serial within a
# suite. On Darwin overlap subprocess waits, with private work and cache
# directories. Call as a simple command under set -e (never in an if/||).
e2e_pair() {
  if [ "$(uname -s)" != Darwin ] || [ "$(/usr/sbin/sysctl -n hw.logicalcpu)" -lt 2 ]; then
    "$1"
    "$2"
    return
  fi
  mkdir -p "$TMP_DIR/a/cas" "$TMP_DIR/b/cas"
  (
    TMP_DIR="$TMP_DIR/a"
    export PION_CACHE_DIR="$TMP_DIR/cas"
    "$1"
  ) > "$TMP_DIR/a.log" 2>&1 &
  _pair_a=$!
  (
    TMP_DIR="$TMP_DIR/b"
    export PION_CACHE_DIR="$TMP_DIR/cas"
    "$2"
  ) > "$TMP_DIR/b.log" 2>&1 &
  _pair_b=$!
  _pair_rc=0
  wait "$_pair_a" || _pair_rc=$?
  wait "$_pair_b" || _pair_rc=$?
  cat "$TMP_DIR/a.log" "$TMP_DIR/b.log"
  return "$_pair_rc"
}

# git_fixture_init <dir>: a fixture repository without background maintenance
# (`git maintenance` / auto-gc), whose lock files come and go under `cp -R` of a
# fresh repository. Set per repository, not through `GIT_CONFIG_*`: pionc's own
# git child processes keep their own settings. The two settings are appended to
# .git/config as `git config` writes them (one git process instead of three).
git_fixture_init() {
  git -C "$1" init -q
  printf '[maintenance]\n\tauto = false\n[gc]\n\tauto = 0\n' >> "$1/.git/config"
}

# A Darwin link signs on MISS, while a bin HIT re-signs with codesign.
# Compare LC_UUID and every file-backed code/data byte outside __LINKEDIT.
# The Mach-O header and load commands include signature offsets and lengths.
same_linked_image() {
  if [ "$(uname -s)" != Darwin ]; then
    cmp -s "$1" "$2"
    return $?
  fi
  python3 -S - "$1" "$2" <<'PY'
import struct, sys

def macho_sig(path):
    data = open(path, "rb").read()
    magic, _, _, _, ncmds, sizeofcmds, _, _ = struct.unpack_from("<IIIIIIII", data, 0)
    if magic != 0xFEEDFACF:
        sys.exit(2)
    hdr_end = 32 + sizeofcmds
    if hdr_end > len(data):
        sys.exit(2)
    off = 32
    uuid = None
    segs = []
    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack_from("<II", data, off)
        if cmdsize < 8 or off + cmdsize > hdr_end:
            sys.exit(2)
        if cmd == 0x1B:  # LC_UUID
            if uuid is not None or cmdsize != 24:
                sys.exit(2)
            uuid = data[off + 8 : off + 24]
        elif cmd == 0x19:  # LC_SEGMENT_64
            if cmdsize < 72:
                sys.exit(2)
            name = data[off + 8 : off + 24].split(b"\0", 1)[0]
            fileoff, filesize = struct.unpack_from("<QQ", data, off + 40)
            if name != b"__LINKEDIT":
                if fileoff + filesize > len(data):
                    sys.exit(2)
                start = max(fileoff, hdr_end)
                segs.append((name, fileoff, filesize, data[start : fileoff + filesize]))
        off += cmdsize
    if off != hdr_end or uuid is None or not any(seg[-1] for seg in segs):
        sys.exit(2)
    return (uuid, segs)

sys.exit(0 if macho_sig(sys.argv[1]) == macho_sig(sys.argv[2]) else 1)
PY
}

cas_bin_trace_key() {
  awk -v st="$1" '$1=="[cas]" && $2 ~ /^bin=/ && $3==st { for (i=4; i<=NF; i++) if ($i ~ /^key=/) { sub(/^key=/, "", $i); print $i; exit } }' "$2"
}

# Capture a signed HIT before switching modes, so both HIT binaries can
# also be compared in full. Use the same basename for all three outputs.
record_darwin_bin_hit() (
  [ "$(uname -s)" = Darwin ] || exit 0
  cache=$1; out=$2; key=$3; expected=$4; shift 4
  mkdir -p "$(dirname "$out")"
  PION_CACHE_DIR="$cache" PION_CAS_TRACE=1 "$PIONC" build --release -o "$out" "$@" 2>"$out.trace" || {
    cat "$out.trace" >&2
    exit 1
  }
  hit=$(cas_bin_trace_key HIT "$out.trace")
  [ -n "$key" ] && [ "$hit" = "$key" ] || {
    echo "FAIL: expected pre-switch bin HIT $key" >&2
    cat "$out.trace" >&2
    exit 1
  }
  actual=$("$out")
  [ "$actual" = "$expected" ] || { echo "FAIL: pre-switch bin HIT output: $actual" >&2; exit 1; }
  echo "Darwin pre-switch bin HIT: $hit"
)

# Cold default, pre-switch HIT (Darwin only), switch-back HIT.
same_bin_after_switch() {
  same_linked_image "$1" "$3" || return 1
  if [ "$(uname -s)" = Darwin ]; then
    cmp -s "$2" "$3" || { echo "FAIL: signed HIT binaries differ" >&2; return 1; }
    echo "Darwin cold/HIT UUID and segments match; both HITs byte-identical"
  fi
}

# strip_json_files [path_prefix...]: read compiler output on stdin and drop
# every JSON `"file"` field (including nested `edits[].file`) so random temp
# directory names never collide with negative assertions on diagnostic text or
# symbols. Non-JSON lines (e.g. plain-text `ICE:` panics) pass through with any
# non-empty path_prefix arguments replaced by `<PATH>`.
strip_json_files() {
  python3 -S -c '
import json, os, sys

def strip(v):
    if isinstance(v, dict):
        return {k: strip(x) for k, x in v.items() if k != "file"}
    if isinstance(v, list):
        return [strip(x) for x in v]
    return v

def emit_json(obj):
    sys.stdout.buffer.write((json.dumps(strip(obj), ensure_ascii=False, separators=(",", ":")) + "\n").encode("utf-8"))

prefixes = []
for p in sys.argv[1:]:
    if len(p) <= 1:
        continue
    if p not in prefixes:
        prefixes.append(p)
    rp = os.path.realpath(p)
    if len(rp) > 1 and rp not in prefixes:
        prefixes.append(rp)
prefixes.sort(key=len, reverse=True)

raw = sys.stdin.buffer.read().decode("utf-8", "replace")
s = raw.strip()
if s.startswith(("{", "[")):
    try:
        emit_json(json.loads(s))
        sys.exit(0)
    except ValueError:
        pass
for line in raw.splitlines(True):
    ls = line.strip()
    if ls.startswith(("{", "[")):
        try:
            emit_json(json.loads(ls))
            continue
        except ValueError:
            pass
    for p in prefixes:
        line = line.replace(p, "<PATH>")
    sys.stdout.buffer.write(line.encode("utf-8"))
' "$@"
}
