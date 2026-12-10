#!/bin/sh
# Libraries written in Pion (AFK-surf/pion-packages) against the native implementations people
# already use: the same input, the same output, each program run for at least 100 ms.
#
#   PIONC=<pionc> PKGS=<pion-packages checkout> sh scripts/bench-packages.sh
#
# Builds each package's own `bench/` programs (the Pion one and its Rust / C / Go counterpart),
# runs them in turn through the checkout's scripts/bench_compare.py (1 warmup + ROUNDS timed
# rounds, identical stdout required), and writes out/packages-results.json
# (benchmarks/packages/assemble.py holds what each comparison is and what differs between the
# two sides). The runs differ from each package's run_bench.sh only in how long they last:
# several of those finish in 20-40 ms.
#
# Needs: cc, cargo, go, python3, SQLite headers; node with KATEX_PATH=<node_modules/katex>
# (texmath against KaTeX), cwebp and libwebp headers (webp). A missing optional tool skips
# its comparison and says so. Nothing is written into the pion-packages checkout.
set -eu
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
PIONC="${PIONC:-$ROOT_DIR/out/pionc2}"
: "${PKGS:?set PKGS to a checkout of AFK-surf/pion-packages}"
OUT="${OUT:-$ROOT_DIR/out/packages-bench}"
ROUNDS="${BENCH_RUNS:-9}"
SCALE=1
export PYTHONDONTWRITEBYTECODE=1
W="$OUT/work"; R="$OUT/res"; B="$W/bin"
rm -rf "$R"; mkdir -p "$W" "$R" "$B"
CMP="python3 $PKGS/scripts/bench_compare.py --warmup 1 --rounds $ROUNDS"
load() { cut -d' ' -f1-3 /proc/loadavg 2>/dev/null || echo unknown; }
note() { echo "## $1 | load $(load)" | tee -a "$R/run.log"; }
rust_build() { # <crate dir> <bin name> <out name>
  rm -rf "$W/crate-$3"; cp -r "$1" "$W/crate-$3"   # build a copy: cargo may write Cargo.lock
  CARGO_TARGET_DIR="$W/target-$3" cargo build -q --release --manifest-path "$W/crate-$3/Cargo.toml" >> "$R/build.log" 2>&1
  cp "$W/target-$3/release/$2" "$B/$3"
}
rust_build_all() { # <crate dir> <target name> <bin>...
  d="$1"; t="$2"; shift 2
  rm -rf "$W/crate-$t"; cp -r "$d" "$W/crate-$t"
  CARGO_TARGET_DIR="$W/target-$t" cargo build -q --release --manifest-path "$W/crate-$t/Cargo.toml" >> "$R/build.log" 2>&1
  for b in "$@"; do cp "$W/target-$t/release/$b" "$B/${t}_$b"; done
}
pion_build() { "$PIONC" build --release -o "$B/$2" "$1" >> "$R/build.log" 2>&1; }
{
  echo "pionc: $("$PIONC" --version)"
  echo "pion_commit: ${PION_COMMIT:-$(git -C "$ROOT_DIR" rev-parse HEAD 2>/dev/null || echo unknown)}"
  echo "pion_packages_commit: $(git -C "$PKGS" rev-parse HEAD 2>/dev/null || echo unknown)"
  echo "rustc: $(rustc --version)"
  echo "go: $(go version 2>/dev/null || echo none)"
  echo "node: $(node --version 2>/dev/null || echo none)"
  echo "cc: $(cc --version | head -1)"
  echo "libwebp: $(pkg-config --modversion libwebp 2>/dev/null || echo none)"
  echo "cpu: $(grep -m1 'model name' /proc/cpuinfo 2>/dev/null | cut -d: -f2- | sed 's/^ //' | grep . || sysctl -n machdep.cpu.brand_string 2>/dev/null || uname -m)"
  echo "cores: $(getconf _NPROCESSORS_ONLN)"
  echo "os: $(uname -srm)"
  echo "date: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
} > "$R/env.txt"

# ---------------------------------------------------------------- wgsl vs naga
note wgsl
P="$PKGS/packages/wgsl/bench"
WG="$W/wgsl"; mkdir -p "$WG"
WG_BYTES=$(python3 "$P/gen_corpus.py" "$WG")
WG_IT=$((400 * SCALE))
pion_build "$P/pion_bench" pion_wgsl
rust_build "$P/rust_bench" wgsl_bench_naga rust_naga
$CMP --title "wgsl: parse + validate + MSL + GLSL, $WG_IT x 3 shaders" \
  --impl "pion=$B/pion_wgsl $WG $WG_IT" --impl "rust_naga=$B/rust_naga $WG $WG_IT" \
  --baseline rust_naga --bytes $((WG_BYTES * WG_IT)) --ops $((7 * WG_IT)) \
  --json-out "$R/wgsl.json" >> "$R/run.log"

# ---------------------------------------------------------------- fts vs SQLite FTS5
note fts
P="$PKGS/packages/fts/bench"
FT="$W/fts"; mkdir -p "$FT"
pion_build "$P/pion_bench" pion_fts
cc -O3 -Wall "$P/sqlite_c/main.c" -lsqlite3 -o "$B/sqlite_fts5"
# The same baseline with FTS5's documented fast path for ranked queries (ORDER BY rank).
sed 's/ORDER BY bm25(docs), rowid ASC LIMIT 20;/ORDER BY rank LIMIT 20;/' "$P/sqlite_c/main.c" > "$FT/main_rank.c"
grep -q 'ORDER BY rank LIMIT 20' "$FT/main_rank.c"
cc -O3 -Wall "$FT/main_rank.c" -lsqlite3 -o "$B/sqlite_fts5_rank"
python3 - > "$R/sqlite_version.txt" <<'EOF'
import sqlite3
c = sqlite3.connect(":memory:")
print(sqlite3.sqlite_version)
print("\n".join(r[0] for r in c.execute("pragma compile_options")))
EOF
for docs in 10000 100000; do
  "$B/pion_fts" prepare "$docs" "$FT/raw$docs.tsv" "$FT/fts5$docs.tsv" "$FT/q_raw.txt" "$FT/q_fts5.txt"
  for reps in 1 20 100; do
    [ "$docs" = 100000 ] && [ "$reps" = 100 ] && continue
    reps_s=$((reps * SCALE))
    extra=""
    a=$("$B/sqlite_fts5" "$FT/fts5$docs.tsv" "$FT/q_fts5.txt" 1 | sha256sum)
    b=$("$B/sqlite_fts5_rank" "$FT/fts5$docs.tsv" "$FT/q_fts5.txt" 1 | sha256sum)
    if [ "$a" = "$b" ]; then
      extra="sqlite_fts5_rank=$B/sqlite_fts5_rank $FT/fts5$docs.tsv $FT/q_fts5.txt $reps_s"
    else
      echo "fts: ORDER BY rank output differs at docs=$docs (tie order), left out" | tee -a "$R/run.log"
    fi
    $CMP --title "fts: index $docs docs + $((30 * reps_s)) queries" \
      --impl "pion=$B/pion_fts run $FT/raw$docs.tsv $FT/q_raw.txt $reps_s" \
      --impl "sqlite_fts5=$B/sqlite_fts5 $FT/fts5$docs.tsv $FT/q_fts5.txt $reps_s" \
      ${extra:+--impl "$extra"} \
      --baseline sqlite_fts5 --bytes "$(wc -c < "$FT/raw$docs.tsv")" --ops $((30 * reps_s)) \
      --json-out "$R/fts_${docs}_${reps}.json" >> "$R/run.log"
  done
done

# ---------------------------------------------------------------- sql vs sqlparser
note sql
P="$PKGS/packages/sql/bench"
SQ="$W/sql"; mkdir -p "$SQ"
python3 "$P/gen_data.py" queries "$SQ/queries.sql"
python3 "$P/gen_data.py" script "$SQ/script.sql" 400
pion_build "$P/pion_bench" pion_sql
rust_build "$P/rust_bench" sql_bench_rust rust_sql
# Same program with mimalloc instead of the system allocator.
rm -rf "$SQ/rust_mi"; cp -r "$P/rust_bench" "$SQ/rust_mi"
python3 - "$SQ/rust_mi" <<'EOF'
import sys, pathlib
d = pathlib.Path(sys.argv[1])
t = (d / "Cargo.toml").read_text()
t = t.replace('sqlparser = "=0.53.0"\n', 'sqlparser = "=0.53.0"\nmimalloc = { version = "=0.1.52", default-features = false }\n')
assert "mimalloc" in t
(d / "Cargo.toml").write_text(t)
m = (d / "src/main.rs").read_text()
(d / "src/main.rs").write_text("#[global_allocator]\nstatic GLOBAL: mimalloc::MiMalloc = mimalloc::MiMalloc;\n" + m)
lock = d / "Cargo.lock"
if lock.exists():
    lock.unlink()
EOF
rust_build "$SQ/rust_mi" sql_bench_rust rust_sql_mimalloc
QB=$(wc -c < "$SQ/queries.sql"); SB=$(wc -c < "$SQ/script.sql")
PR=$((2000 * SCALE)); TR=$((10 * SCALE)); RR=$((1000 * SCALE))
for m in "parse queries.sql $PR $((QB * PR)) $((PR * 10))" "tokenize script.sql $TR $((SB * TR)) $TR" "roundtrip queries.sql $RR $((QB * RR)) $((RR * 10))"; do
  set -- $m
  $CMP --title "sql: $1 x $3" \
    --impl "pion=$B/pion_sql $1 $SQ/$2 $3" \
    --impl "rust_sqlparser=$B/rust_sql $1 $SQ/$2 $3" \
    --impl "rust_sqlparser_mimalloc=$B/rust_sql_mimalloc $1 $SQ/$2 $3" \
    --baseline rust_sqlparser --bytes "$4" --ops "$5" \
    --json-out "$R/sql_$1.json" >> "$R/run.log"
done

# ---------------------------------------------------------------- json5 vs Rust json5
note json5
P="$PKGS/packages/json5/bench"
J5="$W/json5"; mkdir -p "$J5"
python3 "$P/gen_data.py" corpus "$J5/corpus.json5" 180
python3 "$P/gen_data.py" patch "$J5/doc.json" "$J5/patch.json"
pion_build "$P/pion_bench" pion_json5
rust_build "$P/rust_bench" json5_bench_rust rust_json5
FB=$(wc -c < "$J5/corpus.json5")
PI=$((300 * SCALE)); RI=$((200 * SCALE)); PO=$((50000 * SCALE))
$CMP --title "json5: parse $PI x $FB B" \
  --impl "pion=$B/pion_json5 parse $J5/corpus.json5 $PI" --impl "rust_json5=$B/rust_json5 parse $J5/corpus.json5 $PI" \
  --baseline rust_json5 --bytes $((FB * PI)) --ops "$PI" --json-out "$R/json5_parse.json" >> "$R/run.log"
$CMP --title "json5: parse + serialize to JSON $RI x $FB B" \
  --impl "pion=$B/pion_json5 roundtrip $J5/corpus.json5 $RI" --impl "rust_json5=$B/rust_json5 roundtrip $J5/corpus.json5 $RI" \
  --baseline rust_json5 --bytes $((FB * RI)) --ops "$RI" --json-out "$R/json5_roundtrip.json" >> "$R/run.log"
$CMP --title "json5: pointer + patch $((PO * 2)) ops" \
  --impl "pion=$B/pion_json5 patch $J5/doc.json $J5/patch.json $PO" --impl "rust_json_patch=$B/rust_json5 patch $J5/doc.json $J5/patch.json $PO" \
  --baseline rust_json_patch --ops $((PO * 2)) --json-out "$R/json5_patch.json" >> "$R/run.log"

# ---------------------------------------------------------------- markdown vs pulldown-cmark
note markdown
P="$PKGS/packages/markdown/bench"
MD="$W/markdown"; mkdir -p "$MD"
pion_build "$P/pion_bench" pion_markdown
rust_build "$P/rust_bench" rust_markdown_bench rust_pulldown
# The corpus of run_bench.sh (its embedded generator), 10x as long so one run lasts > 100 ms.
python3 - "$P/run_bench.sh" "$MD/gen.py" <<'EOF'
import sys
s = open(sys.argv[1]).read()
a = s.index("<< 'PYEOF'\n") + len("<< 'PYEOF'\n")
b = s.index("\nPYEOF\n", a)
g = s[a:b]
assert "2500000 //" in g
open(sys.argv[2], "w").write(g.replace("2500000 //", f"{2500000 * 10} //"))
EOF
python3 "$MD/gen.py" "$MD/corpus_gfm.md"
MB=$(wc -c < "$MD/corpus_gfm.md")
$CMP --title "markdown: GFM to HTML, $MB B" \
  --impl "pion=$B/pion_markdown $MD/corpus_gfm.md gfm" --impl "rust_pulldown_cmark=$B/rust_pulldown $MD/corpus_gfm.md gfm" \
  --baseline rust_pulldown_cmark --bytes "$MB" --json-out "$R/markdown_html.json" >> "$R/run.log"
$CMP --title "markdown: parse_document tree AST, $MB B (no counterpart)" \
  --impl "pion=$B/pion_markdown $MD/corpus_gfm.md ast" \
  --bytes "$MB" --json-out "$R/markdown_ast.json" >> "$R/run.log"

# ---------------------------------------------------------------- texmath vs KaTeX (Node) and math-core (Rust)
note texmath
P="$PKGS/packages/texmath/bench"
pion_build "$P/pion_bench" pion_texmath
rm -rf "$W/crate-mathcore"; cp -r "$P/rust_bench" "$W/crate-mathcore"
CARGO_TARGET_DIR="$W/target-mathcore" cargo build -q --release --locked --manifest-path "$W/crate-mathcore/Cargo.toml" >> "$R/build.log" 2>&1
cp "$W/target-mathcore/release/texmath-rust-bench" "$B/rust_mathcore"
TI=$((1000 * SCALE))
$CMP --title "texmath: 61 common formulas x $TI to MathML" \
  --stdout-normalizer "python3 $P/normalize_mathml.py" \
  --impl "pion=$B/pion_texmath $P/rust_corpus.txt $TI" --impl "rust_math_core=$B/rust_mathcore $P/rust_corpus.txt $TI" \
  --baseline rust_math_core --ops $((61 * TI)) --json-out "$R/texmath_mathcore.json" >> "$R/run.log"
if [ -n "${KATEX_PATH:-}" ] && command -v node >/dev/null 2>&1; then
  KI=$((100 * SCALE))
  $CMP --title "texmath: 500 formulas x $KI to MathML" \
    --impl "pion=$B/pion_texmath $P/corpus.txt $KI" \
    --impl "node_katex=KATEX_PATH=$KATEX_PATH node $P/katex_bench.mjs $P/corpus.txt $KI" \
    --baseline node_katex --ops $((500 * KI)) --json-out "$R/texmath_katex.json" >> "$R/run.log"
else
  echo "texmath: node or KATEX_PATH missing, KaTeX run skipped" | tee -a "$R/run.log"
fi
# ---------------------------------------------------------------- unicode_segment vs unicode-segmentation
note unicode_segment
P="$PKGS/packages/unicode_segment/bench"
US="$W/useg"; mkdir -p "$US"
python3 "$P/gen_corpus.py" "$US" >> "$R/build.log"
pion_build "$P/pion_bench" pion_segment
rust_build_all "$P/rust_bench" useg unicode_segment_rust_bench
"$B/pion_segment" diff "$US/diff_corpus.txt" > "$US/pion.diff"
"$B/useg_unicode_segment_rust_bench" diff "$US/diff_corpus.txt" > "$US/rust.diff"
cmp "$US/pion.diff" "$US/rust.diff" && echo "unicode_segment: $(wc -l < "$US/diff_corpus.txt") differential cases identical" | tee -a "$R/run.log"
IT=400
for c in multilingual technical; do
  CB=$(wc -c < "$US/bench_$c.txt")
  $CMP --title "unicode_segment: graphemes + words + unicode words + sentences, $c corpus x $IT" \
    --impl "pion=$B/pion_segment bench $US/bench_$c.txt $IT" \
    --impl "rust_unicode_segmentation=$B/useg_unicode_segment_rust_bench bench $US/bench_$c.txt $IT" \
    --baseline rust_unicode_segmentation --bytes $((CB * IT * 4)) --json-out "$R/useg_$c.json" >> "$R/run.log"
done

# ---------------------------------------------------------------- html vs scraper (html5ever), ammonia, Go x/net/html
note html
P="$PKGS/packages/html/bench"
HT="$W/html"; mkdir -p "$HT"
# The corpora of gen_data.py, 6x as many sections / comments, so 20 rounds over them last > 100 ms.
python3 - "$P" "$HT" <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
import gen_data
print(gen_data.gen_mixed_pages(sys.argv[2] + "/mixed_pages.html", 720), gen_data.gen_ugc_xss(sys.argv[2] + "/ugc_xss.html", 1200))
PY
pion_build "$P/pion_parse" pion_html_parse
pion_build "$P/pion_select" pion_html_select
pion_build "$P/pion_sanitize" pion_html_sanitize
rust_build_all "$P/rust" html bench_parse bench_select bench_sanitize
GO_OK=0
if command -v go >/dev/null 2>&1; then
  rm -rf "$HT/go"; mkdir -p "$HT/go"; cp "$P/go/go.mod" "$P/go/main.go" "$HT/go/"
  (cd "$HT/go" && go mod tidy >> "$R/build.log" 2>&1 && go build -o "$B/go_html_parse" . >> "$R/build.log" 2>&1) && GO_OK=1
fi
PB=$(wc -c < "$HT/mixed_pages.html"); UB=$(wc -c < "$HT/ugc_xss.html")
goimpl=""
[ "$GO_OK" = 1 ] && goimpl="go_net_html=$B/go_html_parse $HT/mixed_pages.html"
$CMP --title "html: parse a document to a tree + walk it, 20 x $PB B" \
  --impl "pion=$B/pion_html_parse $HT/mixed_pages.html" \
  --impl "rust_scraper=$B/html_bench_parse $HT/mixed_pages.html" \
  ${goimpl:+--impl "$goimpl"} \
  --baseline rust_scraper --bytes $((PB * 20)) --json-out "$R/html_parse.json" >> "$R/run.log"
$CMP --title "html: 250 CSS selector queries on one parsed document ($PB B)" \
  --impl "pion=$B/pion_html_select $HT/mixed_pages.html" \
  --impl "rust_scraper=$B/html_bench_select $HT/mixed_pages.html" \
  --baseline rust_scraper --ops 250 --json-out "$R/html_select.json" >> "$R/run.log"
$CMP --title "html: sanitize user content, 20 x $UB B" \
  --impl "pion=$B/pion_html_sanitize $HT/ugc_xss.html" \
  --impl "rust_ammonia=$B/html_bench_sanitize $HT/ugc_xss.html" \
  --baseline rust_ammonia --bytes $((UB * 20)) --json-out "$R/html_sanitize.json" >> "$R/run.log"

# ---------------------------------------------------------------- css vs cssparser
note css
P="$PKGS/packages/css"
CS="$W/css"; mkdir -p "$CS"
python3 "$P/bench/gen_data.py" "$CS/design_system.css" 6000 >> "$R/build.log"
# The four other corpora of audit/scripts/perf.py (its generator functions, unchanged).
python3 - "$P/audit/scripts/perf.py" "$CS" <<'PY'
import ast, sys
src = open(sys.argv[1]).read()
ns = {}
for node in ast.parse(src).body:
    if isinstance(node, ast.FunctionDef) and node.name.startswith("corpus_"):
        exec(compile(ast.Module([node], []), "perf", "exec"), ns)
for name, n in (("color_heavy", 12000), ("selector_heavy", 8000), ("nesting_heavy", 15000), ("custom_props", 2500)):
    open(f"{sys.argv[2]}/{name}.css", "w").write(ns["corpus_" + name.split("_")[0]](n))
PY
pion_build "$P/bench/pion_bench" pion_css
pion_build "$P/audit/probe" pion_css_probe
rust_build_all "$P/bench/rust_bench" css css_bench_rust
rust_build_all "$P/audit/rust" cssaudit oracle
for c in design_system color_heavy selector_heavy nesting_heavy custom_props; do
  CB=$(wc -c < "$CS/$c.css")
  $CMP --title "css: count tokens, $c x 10" \
    --impl "pion=$B/pion_css tokenize $CS/$c.css 10" --impl "rust_cssparser=$B/css_css_bench_rust tokenize $CS/$c.css 10" \
    --baseline rust_cssparser --bytes $((CB * 10)) --json-out "$R/css_tokenize_$c.json" >> "$R/run.log" 2>> "$R/run.err" \
    || echo "css tokenize $c: outputs differ or failed" | tee -a "$R/run.log"
  # Tree against tree: Pion parse_stylesheet vs the audit's owned rule tree built on cssparser.
  # The two print different totals, so stdout is reduced to its "ok" prefix; that the trees agree
  # is checked by the package audit (struct_diff.py), not here.
  $CMP --title "css: parse to a rule tree, $c x 10" \
    --stdout-normalizer "cut -c1-2" \
    --impl "pion=$B/pion_css_probe one $CS/$c.css parse 10" --impl "rust_cssparser_tree=$B/cssaudit_oracle one $CS/$c.css sheet 10" \
    --baseline rust_cssparser_tree --bytes $((CB * 10)) --json-out "$R/css_tree_$c.json" >> "$R/run.log" 2>> "$R/run.err" \
    || echo "css tree $c: failed" | tee -a "$R/run.log"
done

# ---------------------------------------------------------------- gif vs Go image/gif
if command -v go >/dev/null 2>&1; then
  note gif
  P="$PKGS/packages/gif/bench"
  GF="$W/gif"; mkdir -p "$GF"
  rm -rf "$W/go-gif"; cp -r "$P/go" "$W/go-gif"
  (cd "$W/go-gif" && go build -o "$B/go_gif" . >> "$R/build.log" 2>&1)
  "$B/go_gif" gen "$GF" >> "$R/build.log"
  pion_build "$P/pion_bench" pion_gif
  $CMP --title "gif: decode a 512x512 still to RGBA x 180" \
    --impl "pion=$B/pion_gif decode_first $GF/static_512x512.gif 180" --impl "go_image_gif=$B/go_gif decode_first $GF/static_512x512.gif 180" \
    --baseline go_image_gif --bytes $((512 * 512 * 4 * 180)) --json-out "$R/gif_static.json" >> "$R/run.log"
  $CMP --title "gif: decode + composite 24 frames of 256x256 x 90" \
    --impl "pion=$B/pion_gif decode_all $GF/anim_256x256_24f.gif 90" --impl "go_image_gif=$B/go_gif decode_all $GF/anim_256x256_24f.gif 90" \
    --baseline go_image_gif --bytes $((256 * 256 * 4 * 24 * 90)) --json-out "$R/gif_anim.json" >> "$R/run.log"
fi

# ---------------------------------------------------------------- webp vs Go x/image/webp and libwebp
if command -v go >/dev/null 2>&1 && command -v cwebp >/dev/null 2>&1; then
  note webp
  P="$PKGS/packages/webp/bench"
  WP="$W/webp"; mkdir -p "$WP"
  rm -rf "$W/go-webp"; cp -r "$P/go" "$W/go-webp"
  (cd "$W/go-webp" && go build -o "$B/go_webp" . >> "$R/build.log" 2>&1)
  "$B/go_webp" gen "$WP" >> "$R/build.log"
  pion_build "$P/pion_bench" pion_webp
  WEBP_CFLAGS=$(pkg-config --cflags libwebp 2>/dev/null || true)
  WEBP_LIBS=$(pkg-config --libs libwebp 2>/dev/null || echo -lwebp)
  # shellcheck disable=SC2086
  cc -O2 $WEBP_CFLAGS "$ROOT_DIR/benchmarks/packages/libwebp_decode_bench.c" -o "$B/libwebp_decode" $WEBP_LIBS
  # shellcheck disable=SC2086
  cc -O2 $WEBP_CFLAGS "$P/c/libwebp_encode_bench.c" -o "$B/libwebp_encode" $WEBP_LIBS
  IT=30
  for f in vp8l_512x512 vp8_512x512 vp8x_alph_512x512; do
    # libwebp joins the comparison where its pixels are the same; where they are not (its own
    # chroma upsampling on lossy images) it is timed separately, as a reference only.
    a=$("$B/go_webp" decode "$WP/$f.webp" 1 | sha256sum); b=$("$B/libwebp_decode" "$WP/$f.webp" 1 | sha256sum)
    extra=""
    if [ "$a" = "$b" ]; then
      extra="libwebp=$B/libwebp_decode $WP/$f.webp $IT"
    else
      echo "webp $f: libwebp pixels differ from Go/Pion, timed separately" | tee -a "$R/run.log"
      $CMP --title "webp: libwebp alone, $f x $IT (different pixels)" \
        --impl "libwebp=$B/libwebp_decode $WP/$f.webp $IT" --bytes $((512 * 512 * 4 * IT)) \
        --json-out "$R/webp_${f}_libwebp.json" >> "$R/run.log"
    fi
    $CMP --title "webp: decode $f to RGBA x $IT" \
      --impl "pion=$B/pion_webp $WP/$f.webp $IT" --impl "go_x_image_webp=$B/go_webp decode $WP/$f.webp $IT" \
      ${extra:+--impl "$extra"} \
      --baseline go_x_image_webp --bytes $((512 * 512 * 4 * IT)) --json-out "$R/webp_$f.json" >> "$R/run.log"
  done
  # Lossless encode: the outputs are different files, so sizes are recorded next to the times.
  "$B/pion_webp" encode "$WP/alpha_512.rgba" 512 512 1 exact "$WP/pion.webp" > /dev/null
  for z in 0 4 6; do "$B/libwebp_encode" "$WP/alpha_512.rgba" 512 512 "$z" 1 exact "$WP/libwebp_z$z.webp" > /dev/null; done
  ls -l "$WP"/pion.webp "$WP"/libwebp_z*.webp | awk '{print "webp encode size", $5, $NF}' | tee -a "$R/run.log"
  for z in 0 4 6; do
    $CMP --title "webp: lossless encode 512x512 x 10, libwebp method $z (output sizes differ)" \
      --stdout-normalizer "echo ok" \
      --impl "pion=$B/pion_webp encode $WP/alpha_512.rgba 512 512 10 exact $WP/p.webp" \
      --impl "libwebp_z$z=$B/libwebp_encode $WP/alpha_512.rgba 512 512 $z 10 exact $WP/l.webp" \
      --baseline "libwebp_z$z" --bytes $((512 * 512 * 4 * 10)) --json-out "$R/webp_encode_z$z.json" >> "$R/run.log" 2>> "$R/run.err" \
      || echo "webp encode z$z failed" | tee -a "$R/run.log"
  done
else
  echo "webp: go or cwebp missing, skipped" | tee -a "$R/run.log"
fi
note done
python3 "$ROOT_DIR/benchmarks/packages/assemble.py" "$ROOT_DIR/out/packages-results.json" "$R"
echo "JSON results written to: $ROOT_DIR/out/packages-results.json"
