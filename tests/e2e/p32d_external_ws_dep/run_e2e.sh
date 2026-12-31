#!/bin/sh
# P32-D E2E: `{ workspace = true }` in an external path/git dependency inherits from
# the `[workspace]` enclosing *that* package, never from the consumer's workspace.
#   1. consumer [workspace] -> nested independent workspace `deps/ext/packages/a`
#      (consumer also declares a decoy `b` that must NOT be picked)
#   2. consumer [workspace] -> sibling independent workspace `../ext/packages/a`
#   3. single-package consumer -> independent workspace `../ext/packages/a`
#   4. negative: an orphan package (member of no workspace) writing `{ workspace = true }`
#      fails even though the consumer's [workspace.dependencies] defines the same name
#      (both outside and nested inside the consumer directory)
#   5. git dependency whose checkout is its own [workspace] (consumer decoy `b` again)
#   6. external workspace member reached through an outward symlink
# Each positive case runs `pionc check` and `pionc build`; case 1 also drives
# `pionc check --server` `reload` after editing the external workspace manifest.
set -eu

PIONC="${1:-}"
if [ -z "$PIONC" ]; then
  echo "usage: $0 <pionc>" >&2
  exit 1
fi
case "$PIONC" in
  /*) ;;
  *) PIONC="$(pwd)/$PIONC" ;;
esac

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
export PION_CACHE_DIR="$TMP_DIR/cas"
mkdir -p "$PION_CACHE_DIR"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

# write_pkg <dir> <name> <lib-body> [<deps-toml>]
write_pkg() {
  mkdir -p "$1/src"
  {
    printf '[package]\nname = "%s"\nversion = "0.1.0"\n' "$2"
    if [ -n "${4:-}" ]; then
      printf '\n[dependencies]\n%s\n' "$4"
    fi
  } > "$1/pion.toml"
  printf '%s\n' "$3" > "$1/src/lib.pion"
}

# write_ext_ws <dir>: independent workspace with packages/a -> b = { workspace = true }.
write_ext_ws() {
  mkdir -p "$1"
  cat > "$1/pion.toml" <<'EOF'
[workspace]
members = ["packages/*"]

[workspace.dependencies]
b = { path = "packages/b" }
EOF
  write_pkg "$1/packages/a" a 'import "b" as b

pub fn get() -> Int {
  b::value() + 1
}' 'b = { workspace = true }'
  write_pkg "$1/packages/b" b 'pub fn value() -> Int {
  41
}'
}

# write_app <dir> <a-dep-toml>
write_app() {
  mkdir -p "$1/src"
  printf '[package]\nname = "app"\nversion = "0.1.0"\n\n[dependencies]\n%s\n' "$2" > "$1/pion.toml"
  cat > "$1/src/main.pion" <<'EOF'
import "a" as a

pub fn main(world : World) -> Int {
  io_println(world, "a=" + a::get().to_string())
  0
}
EOF
}

# write_consumer_ws <dir>: consumer [workspace] with member `app` and a decoy `b`.
write_consumer_ws() {
  mkdir -p "$1"
  cat > "$1/pion.toml" <<'EOF'
[workspace]
members = ["app"]

[workspace.dependencies]
b = { path = "decoy_b" }
EOF
  write_pkg "$1/decoy_b" b 'pub fn value() -> Int {
  998
}'
}

# expect_ok <label> <app-dir> <build-cwd>
expect_ok() {
  out="$(cd "$2" && "$PIONC" check --json)" || fail "$1: pionc check failed: $out"
  printf '%s' "$out" | grep -q '"ok":true' || fail "$1: pionc check not ok: $out"
  bin="$TMP_DIR/bin_$1"
  (cd "$3" && "$PIONC" build -o "$bin" "$2") || fail "$1: pionc build failed"
  got="$("$bin")"
  [ "$got" = "a=42" ] || fail "$1: expected 'a=42' (external workspace b), got '$got'"
  echo "  [$1] check + build: OK"
}

# expect_orphan_err <label> <app-dir>
expect_orphan_err() {
  set +e
  err="$(cd "$2" && "$PIONC" check 2>&1)"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "$1: orphan { workspace = true } must fail, got rc=0: $err"
  printf '%s' "$err" | grep -q "marked workspace = true but no enclosing \[workspace\] pion.toml found for .*orphan" ||
    fail "$1: unexpected orphan error: $err"
  set +e
  err="$(cd "$2" && "$PIONC" build -o "$TMP_DIR/bin_$1" . 2>&1)"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "$1: orphan build must fail, got rc=0"
  echo "  [$1] orphan rejected: OK"
}

# 1. Consumer workspace -> nested independent workspace (decoy `b` in consumer).
S1="$TMP_DIR/s1/consumer"
write_consumer_ws "$S1"
write_ext_ws "$S1/deps/ext"
write_app "$S1/app" 'a = { path = "../deps/ext/packages/a" }'
expect_ok nested "$S1/app" "$S1"
# Building from the consumer workspace root with --package must agree.
(cd "$S1" && "$PIONC" build --package app -o "$TMP_DIR/bin_nested_ws") || fail "nested: build --package app failed"
[ "$("$TMP_DIR/bin_nested_ws")" = "a=42" ] || fail "nested: build --package app picked the wrong b"

# 1b. Editing only the external workspace manifest must be seen by `pionc check`
#     and by `pionc check --server` `reload`.
write_pkg "$S1/deps/ext/packages/b2" b 'pub fn value() -> String {
  "not an int"
}'
python3 -S - "$PIONC" "$S1" <<'PY'
import json, os, subprocess, sys

pionc, consumer = sys.argv[1], sys.argv[2]
app = os.path.join(consumer, "app")
ext_mf = os.path.join(consumer, "deps", "ext", "pion.toml")
good = open(ext_mf).read()
bad = good.replace('b = { path = "packages/b" }', 'b = { path = "packages/b2" }')
assert bad != good

def check_cli():
    p = subprocess.run([pionc, "check", "--json", app], capture_output=True, text=True)
    return p.returncode

srv = subprocess.Popen([pionc, "check", "--server", app], stdin=subprocess.PIPE,
                       stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)

def rpc(line):
    srv.stdin.write(line + "\n")
    srv.stdin.flush()
    out = srv.stdout.readline()
    assert out, f"server exited early: {srv.stderr.read()}"
    return json.loads(out)

try:
    r0 = rpc('{"id":"s0"}')
    assert r0["ok"] is True, f"server initial check failed: {r0}"
    with open(ext_mf, "w") as f:
        f.write(bad)
    assert check_cli() == 1, "pionc check ignored the external workspace manifest edit"
    r1 = rpc('{"id":"s1","reload":true}')
    assert r1.get("reloaded") is True and r1["ok"] is False and r1["diagnostics"], \
        f"reload ignored the external workspace manifest edit: {r1}"
    with open(ext_mf, "w") as f:
        f.write(good)
    assert check_cli() == 0, "pionc check did not recover after reverting the external manifest"
    r2 = rpc('{"id":"s2","reload":true}')
    assert r2.get("reloaded") is True and r2["ok"] is True, f"reload did not recover: {r2}"
    r3 = rpc('{"id":"q","quit":true}')
    assert r3.get("quit") is True
    assert srv.wait(timeout=30) == 0
finally:
    if srv.poll() is None:
        srv.kill()
        srv.wait()
print("  [nested] check --server reload tracks external workspace pion.toml: OK")
PY

# 2. Consumer workspace -> sibling independent workspace.
S2="$TMP_DIR/s2"
write_consumer_ws "$S2/consumer"
write_ext_ws "$S2/ext"
write_app "$S2/consumer/app" 'a = { path = "../../ext/packages/a" }'
expect_ok sibling "$S2/consumer/app" "$S2/consumer"

# 3. Single-package consumer -> independent workspace.
S3="$TMP_DIR/s3"
write_ext_ws "$S3/ext"
write_app "$S3/app" 'a = { path = "../ext/packages/a" }'
expect_ok single "$S3/app" "$S3/app"

# 4. Orphan package outside / inside the consumer workspace directory.
S4="$TMP_DIR/s4"
write_consumer_ws "$S4/consumer"
write_pkg "$S4/orphan" a 'import "b" as b

pub fn get() -> Int {
  b::value() + 1
}' 'b = { workspace = true }'
mkdir -p "$S4/consumer/app/src"
cat > "$S4/consumer/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
a = { path = "../../orphan" }
EOF
cp "$S1/app/src/main.pion" "$S4/consumer/app/src/main.pion"
expect_orphan_err orphan_outside "$S4/consumer/app"
mkdir -p "$S4/consumer/deps"
cp -R "$S4/orphan" "$S4/consumer/deps/orphan"
sed 's#"../../orphan"#"../deps/orphan"#' "$S4/consumer/app/pion.toml" > "$S4/consumer/app/pion.toml.new"
mv "$S4/consumer/app/pion.toml.new" "$S4/consumer/app/pion.toml"
expect_orphan_err orphan_nested "$S4/consumer/app"

# 5. Git dependency whose checkout is an independent workspace.
S5="$TMP_DIR/s5"
write_ext_ws "$S5/ext_repo"
git -C "$S5/ext_repo" init -q
git -C "$S5/ext_repo" config user.name "pion-test"
git -C "$S5/ext_repo" config user.email "pion-test@example.com"
git -C "$S5/ext_repo" add .
git -C "$S5/ext_repo" commit -q -m "init ext workspace"
EXT_REV="$(git -C "$S5/ext_repo" rev-parse HEAD)"
# The consumer declares a decoy `b`: the git package's inherited `b` must neither
# resolve against it nor be redirected onto it as a root pin.
write_consumer_ws "$S5/consumer"
write_app "$S5/consumer/app" "a = { git = \"file://$S5/ext_repo\", rev = \"$EXT_REV\", subdir = \"packages/a\" }"
expect_ok git "$S5/consumer/app" "$S5/consumer"

# 6. External workspace whose member is an outward symlink (`ext/packages/a -> ../../real_a`):
#    the enclosing workspace is found through the literal (non-canonical) ancestors.
S6="$TMP_DIR/s6"
write_ext_ws "$S6/ext"
mv "$S6/ext/packages/a" "$S6/real_a"
ln -s ../../real_a "$S6/ext/packages/a"
write_app "$S6/app" 'a = { path = "../ext/packages/a" }'
expect_ok symlink "$S6/app" "$S6/app"

# 7. Git remote fetch resilience: default low-speed timeout env injection,
#    caller override passthrough, bounded retry on transient network errors,
#    zero-retry fast-fail on permanent auth errors, and no full-fetch avalanche.
S7="$(cd "$TMP_DIR" && pwd -P)/s7"
unset PION_GIT_CACHE_DIR PION_DEP_CACHE_DIR
REAL_GIT="$(command -v git)"
mkdir -p "$S7/fakebin"
cat > "$S7/fakebin/git" <<'FAKEGIT'
#!/bin/sh
set -eu
is_fetch=0
for arg in "$@"; do
  if [ "$arg" = "fetch" ]; then
    is_fetch=1
    break
  fi
done
if [ "$is_fetch" -eq 0 ]; then
  exec "$REAL_GIT" "$@"
fi
if [ -n "${FAKE_GIT_ENV_LOG:-}" ]; then
  printf 'LIMIT=%s TIME=%s PROMPT=%s\n' \
    "${GIT_HTTP_LOW_SPEED_LIMIT-__UNSET__}" \
    "${GIT_HTTP_LOW_SPEED_TIME-__UNSET__}" \
    "${GIT_TERMINAL_PROMPT-__UNSET__}" >> "$FAKE_GIT_ENV_LOG"
fi
count=0
if [ -f "$FAKE_GIT_COUNT_FILE" ]; then
  count="$(cat "$FAKE_GIT_COUNT_FILE")"
fi
count=$((count + 1))
printf '%s\n' "$count" > "$FAKE_GIT_COUNT_FILE"
case "${FAKE_GIT_MODE:-pass}" in
  pass)
    exec "$REAL_GIT" "$@"
    ;;
  transient_then_ok)
    if [ "$count" -eq 1 ]; then
      printf 'fatal: unable to access: Operation too slow. Less than 1000 bytes/sec transferred the last 30 seconds\n' >&2
      exit 128
    elif [ "$count" -eq 2 ]; then
      printf 'fatal: unable to access '\''https://example.invalid/repo.git/'\'': LibreSSL SSL_connect: SSL_ERROR_SYSCALL in connection to example.invalid:443\n' >&2
      exit 128
    fi
    exec "$REAL_GIT" "$@"
    ;;
  perm_auth)
    printf 'fatal: Authentication failed for https://example.invalid/repo.git/\n' >&2
    exit 128
    ;;
  non_transient_url)
    printf 'fatal: unable to update url base from redirection: https://example.invalid/rustls-openssl-gnutls-schannel-timeout.git/\n' >&2
    exit 128
    ;;
  perm_cert)
    printf 'fatal: unable to access '\''https://example.invalid/repo.git/'\'': SSL certificate problem: self-signed certificate\n' >&2
    exit 128
    ;;
  shallow_rejected)
    for arg in "$@"; do
      if [ "$arg" = "--depth=1" ]; then
        printf 'fatal: shallow fetch is not allowed\n' >&2
        exit 128
      fi
    done
    exec "$REAL_GIT" "$@"
    ;;
  transient_always)
    printf 'fatal: unable to access: Operation too slow. Less than 1000 bytes/sec transferred the last 30 seconds\n' >&2
    exit 128
    ;;
  hang_always)
    { echo started; exec sleep 20; } > "$FAKE_GIT_CHILDREN" &
    wait
    exit 128
    ;;
  hang_once_then_ok)
    if [ "$count" -eq 1 ]; then
      { echo started; exec sleep 20; } > "$FAKE_GIT_CHILDREN" &
      wait
      exit 128
    fi
    exec "$REAL_GIT" "$@"
    ;;
  *)
    exec "$REAL_GIT" "$@"
    ;;
esac
FAKEGIT
chmod +x "$S7/fakebin/git"

write_pkg "$S7/lib_repo" a 'pub fn get() -> Int {
  42
}'
git -C "$S7/lib_repo" init -q
git -C "$S7/lib_repo" config user.name "pion-test"
git -C "$S7/lib_repo" config user.email "pion-test@example.com"
git -C "$S7/lib_repo" add .
git -C "$S7/lib_repo" commit -q -m "init lib"
S7_REV="$(git -C "$S7/lib_repo" rev-parse HEAD)"

# 7a. Default GIT_HTTP_LOW_SPEED_* env injection (LIMIT=1000, TIME=30, PROMPT=0).
write_app "$S7/app_default" "a = { git = \"file://$S7/lib_repo\", rev = \"$S7_REV\" }"
out="$(
  unset GIT_HTTP_LOW_SPEED_LIMIT GIT_HTTP_LOW_SPEED_TIME
  export PION_CACHE_DIR="$S7/cas_default"
  export PION_GIT_RETRY_BACKOFF_MS=0
  export REAL_GIT="$REAL_GIT"
  export FAKE_GIT_MODE=pass
  export FAKE_GIT_COUNT_FILE="$S7/count_default"
  export FAKE_GIT_ENV_LOG="$S7/env_default"
  export PATH="$S7/fakebin:$PATH"
  cd "$S7/app_default" && "$PIONC" check --json
)" || fail "git_resilience_default: pionc check failed: $out"
printf '%s' "$out" | grep -q '"ok":true' || fail "git_resilience_default: not ok: $out"
grep -q '^LIMIT=1000 TIME=30 PROMPT=0$' "$S7/env_default" ||
  fail "git_resilience_default: unexpected env log: $(cat "$S7/env_default")"
echo "  [git_resilience] default low-speed env injection: OK"

# 7b. Caller override passthrough (LIMIT=4096, TIME=0 preserved verbatim).
write_app "$S7/app_override" "a = { git = \"file://$S7/lib_repo\", rev = \"$S7_REV\" }"
out="$(
  export GIT_HTTP_LOW_SPEED_LIMIT=4096
  export GIT_HTTP_LOW_SPEED_TIME=0
  export PION_CACHE_DIR="$S7/cas_override"
  export PION_GIT_RETRY_BACKOFF_MS=0
  export REAL_GIT="$REAL_GIT"
  export FAKE_GIT_MODE=pass
  export FAKE_GIT_COUNT_FILE="$S7/count_override"
  export FAKE_GIT_ENV_LOG="$S7/env_override"
  export PATH="$S7/fakebin:$PATH"
  cd "$S7/app_override" && "$PIONC" check --json
)" || fail "git_resilience_override: pionc check failed: $out"
printf '%s' "$out" | grep -q '"ok":true' || fail "git_resilience_override: not ok: $out"
grep -q '^LIMIT=4096 TIME=0 PROMPT=0$' "$S7/env_override" ||
  fail "git_resilience_override: unexpected env log: $(cat "$S7/env_override")"
echo "  [git_resilience] explicit override passthrough: OK"

# 7c. Transient network errors (Operation too slow, HTTP 502) auto-retry and succeed on attempt 3.
write_app "$S7/app_retry_ok" "a = { git = \"file://$S7/lib_repo\", rev = \"$S7_REV\" }"
out="$(
  unset GIT_HTTP_LOW_SPEED_LIMIT GIT_HTTP_LOW_SPEED_TIME
  export PION_CACHE_DIR="$S7/cas_retry_ok"
  export PION_GIT_RETRY_BACKOFF_MS=0
  export REAL_GIT="$REAL_GIT"
  export FAKE_GIT_MODE=transient_then_ok
  export FAKE_GIT_COUNT_FILE="$S7/count_retry_ok"
  export PATH="$S7/fakebin:$PATH"
  cd "$S7/app_retry_ok" && "$PIONC" check --json
)" || fail "git_resilience_retry_ok: pionc check failed: $out"
printf '%s' "$out" | grep -q '"ok":true' || fail "git_resilience_retry_ok: not ok: $out"
cnt="$(cat "$S7/count_retry_ok")"
[ "$cnt" = "3" ] || fail "git_resilience_retry_ok: expected fetch count 3, got '$cnt'"
echo "  [git_resilience] transient retry recovery (3 attempts): OK"

# 7d. Permanent auth error fails fast with zero retries (count == 1).
write_app "$S7/app_perm" "a = { git = \"file://$S7/lib_repo\", rev = \"$S7_REV\" }"
set +e
err="$(
  unset GIT_HTTP_LOW_SPEED_LIMIT GIT_HTTP_LOW_SPEED_TIME
  export PION_CACHE_DIR="$S7/cas_perm"
  export PION_GIT_RETRY_BACKOFF_MS=0
  export REAL_GIT="$REAL_GIT"
  export FAKE_GIT_MODE=perm_auth
  export FAKE_GIT_COUNT_FILE="$S7/count_perm"
  export PATH="$S7/fakebin:$PATH"
  cd "$S7/app_perm" && "$PIONC" check 2>&1
)"
rc=$?
set -e
[ "$rc" -ne 0 ] || fail "git_resilience_perm: expected failure, got rc=0: $err"
cnt="$(cat "$S7/count_perm")"
[ "$cnt" = "1" ] || fail "git_resilience_perm: expected fetch count 1 (no retry), got '$cnt'"
echo "  [git_resilience] permanent error zero-retry fast-fail (1 attempt): OK"

# 7d2. Non-transient error whose URL contains vendor/timeout substrings
#      ("rustls-openssl-gnutls-schannel-timeout") must not be misclassified as
#      transient (short rev skips shallow -> 1 fetch).
S7_SHORT_REV="$(printf '%s' "$S7_REV" | cut -c1-12)"
write_app "$S7/app_url_substr" "a = { git = \"file://$S7/lib_repo\", rev = \"$S7_SHORT_REV\" }"
set +e
err="$(
  unset GIT_HTTP_LOW_SPEED_LIMIT GIT_HTTP_LOW_SPEED_TIME
  export PION_CACHE_DIR="$S7/cas_url_substr"
  export PION_GIT_RETRY_BACKOFF_MS=0
  export REAL_GIT="$REAL_GIT"
  export FAKE_GIT_MODE=non_transient_url
  export FAKE_GIT_COUNT_FILE="$S7/count_url_substr"
  export PATH="$S7/fakebin:$PATH"
  cd "$S7/app_url_substr" && "$PIONC" check 2>&1
)"
rc=$?
set -e
[ "$rc" -ne 0 ] || fail "git_resilience_url_substr: expected failure, got rc=0: $err"
cnt="$(cat "$S7/count_url_substr")"
[ "$cnt" = "1" ] || fail "git_resilience_url_substr: expected fetch count 1 (no false transient match), got '$cnt'"
echo "  [git_resilience] vendor/timeout URL not misclassified as transient (1 attempt): OK"

# 7d3. Permanent TLS certificate error fails fast with zero retries (count == 1).
write_app "$S7/app_perm_cert" "a = { git = \"file://$S7/lib_repo\", rev = \"$S7_SHORT_REV\" }"
set +e
err="$(
  unset GIT_HTTP_LOW_SPEED_LIMIT GIT_HTTP_LOW_SPEED_TIME
  export PION_CACHE_DIR="$S7/cas_perm_cert"
  export PION_GIT_RETRY_BACKOFF_MS=0
  export REAL_GIT="$REAL_GIT"
  export FAKE_GIT_MODE=perm_cert
  export FAKE_GIT_COUNT_FILE="$S7/count_perm_cert"
  export PATH="$S7/fakebin:$PATH"
  cd "$S7/app_perm_cert" && "$PIONC" check 2>&1
)"
rc=$?
set -e
[ "$rc" -ne 0 ] || fail "git_resilience_perm_cert: expected failure, got rc=0: $err"
cnt="$(cat "$S7/count_perm_cert")"
[ "$cnt" = "1" ] || fail "git_resilience_perm_cert: expected fetch count 1 (no cert retry), got '$cnt'"
echo "  [git_resilience] permanent cert error zero-retry fast-fail (1 attempt): OK"

# 7d4. Server rejecting shallow fetch ("shallow fetch is not allowed") must not
#      be misclassified as fatal and must still fall back to full-history fetch.
write_app "$S7/app_shallow_fb" "a = { git = \"file://$S7/lib_repo\", rev = \"$S7_REV\" }"
out="$(
  unset GIT_HTTP_LOW_SPEED_LIMIT GIT_HTTP_LOW_SPEED_TIME
  export PION_CACHE_DIR="$S7/cas_shallow_fb"
  export PION_GIT_RETRY_BACKOFF_MS=0
  export REAL_GIT="$REAL_GIT"
  export FAKE_GIT_MODE=shallow_rejected
  export FAKE_GIT_COUNT_FILE="$S7/count_shallow_fb"
  export PATH="$S7/fakebin:$PATH"
  cd "$S7/app_shallow_fb" && "$PIONC" check --json
)" || fail "git_resilience_shallow_fb: pionc check failed: $out"
printf '%s' "$out" | grep -q '"ok":true' || fail "git_resilience_shallow_fb: not ok: $out"
cnt="$(cat "$S7/count_shallow_fb")"
[ "$cnt" = "2" ] || fail "git_resilience_shallow_fb: expected fetch count 2 (shallow + full fallback), got '$cnt'"
echo "  [git_resilience] shallow-rejected falls back to full fetch (2 attempts): OK"

# 7e. Persistent transient error stops at exactly 3 attempts (no full-fetch avalanche).
write_app "$S7/app_exhaust" "a = { git = \"file://$S7/lib_repo\", rev = \"$S7_REV\" }"
set +e
err="$(
  unset GIT_HTTP_LOW_SPEED_LIMIT GIT_HTTP_LOW_SPEED_TIME
  export PION_CACHE_DIR="$S7/cas_exhaust"
  export PION_GIT_RETRY_BACKOFF_MS=0
  export REAL_GIT="$REAL_GIT"
  export FAKE_GIT_MODE=transient_always
  export FAKE_GIT_COUNT_FILE="$S7/count_exhaust"
  export PATH="$S7/fakebin:$PATH"
  cd "$S7/app_exhaust" && "$PIONC" check 2>&1
)"
rc=$?
set -e
[ "$rc" -ne 0 ] || fail "git_resilience_exhaust: expected failure, got rc=0: $err"
cnt="$(cat "$S7/count_exhaust")"
[ "$cnt" = "3" ] || fail "git_resilience_exhaust: expected fetch count 3 (no fallback avalanche), got '$cnt'"
echo "  [git_resilience] transient exhaustion capped at 3 attempts: OK"

# The child of a hung fetch writes `started` to the FIFO $FAKE_GIT_CHILDREN and
# holds it open until it is gone. `children_watched` opens the FIFO here, and
# `children_gone` reads it to its end: at once if all of them were killed, else
# only after their `sleep 20`, which is over the time limit of the case.
# (`kill -0` right after the kill may still find one that is about to end.)
children_watched() {
  mkfifo "$1"
  exec 8<>"$1" 9<"$1"
}
children_gone() {
  exec 8>&-
  children="$(grep -c started <&9 || true)"
  exec 9<&-
}

# 7f. Hard wall-clock timeout: hung git + descendant process group killed cleanly
#     across all 3 attempts within < 5s, with zero orphan child processes left.
write_app "$S7/app_hang_all" "a = { git = \"file://$S7/lib_repo\", rev = \"$S7_REV\" }"
children_watched "$S7/children_hang_all"
t0="$(date +%s)"
set +e
err="$(
  unset GIT_HTTP_LOW_SPEED_LIMIT GIT_HTTP_LOW_SPEED_TIME
  export PION_CACHE_DIR="$S7/cas_hang_all"
  export PION_GIT_TIMEOUT_MS=400
  export PION_GIT_RETRY_BACKOFF_MS=0
  export REAL_GIT="$REAL_GIT"
  export FAKE_GIT_MODE=hang_always
  export FAKE_GIT_COUNT_FILE="$S7/count_hang_all"
  export FAKE_GIT_CHILDREN="$S7/children_hang_all"
  export PATH="$S7/fakebin:$PATH"
  cd "$S7/app_hang_all" && "$PIONC" check 2>&1 8>&- 9<&-
)"
rc=$?
set -e
children_gone
t1="$(date +%s)"
elapsed=$((t1 - t0))
[ "$rc" -ne 0 ] || fail "git_timeout_hang_all: expected failure, got rc=0: $err"
[ "$elapsed" -lt 5 ] || fail "git_timeout_hang_all: took ${elapsed}s (>= 5s), or a child of the hung git was left: $err"
printf '%s' "$err" | grep -q 'timed out after 400ms' ||
  fail "git_timeout_hang_all: expected 'timed out after 400ms' in error: $err"
cnt="$(cat "$S7/count_hang_all")"
[ "$cnt" = "3" ] || fail "git_timeout_hang_all: expected fetch count 3, got '$cnt'"
[ "$children" -gt 0 ] || fail "git_timeout_hang_all: no hung git had started its child"
echo "  [git_resilience] hard wall-clock timeout fail-fast + process-group cleanup (${elapsed}s, 3 attempts): OK"

# 7g. Hard wall-clock timeout recovery: attempt 1 hangs and is killed, attempt 2 succeeds.
write_app "$S7/app_hang_recover" "a = { git = \"file://$S7/lib_repo\", rev = \"$S7_REV\" }"
children_watched "$S7/children_hang_recover"
t0="$(date +%s)"
out="$(
  unset GIT_HTTP_LOW_SPEED_LIMIT GIT_HTTP_LOW_SPEED_TIME
  export PION_CACHE_DIR="$S7/cas_hang_recover"
  export PION_GIT_TIMEOUT_MS=400
  export PION_GIT_RETRY_BACKOFF_MS=0
  export REAL_GIT="$REAL_GIT"
  export FAKE_GIT_MODE=hang_once_then_ok
  export FAKE_GIT_COUNT_FILE="$S7/count_hang_recover"
  export FAKE_GIT_CHILDREN="$S7/children_hang_recover"
  export PATH="$S7/fakebin:$PATH"
  cd "$S7/app_hang_recover" && "$PIONC" check --json 8>&- 9<&-
)" || fail "git_timeout_hang_recover: pionc check failed: $out"
children_gone
t1="$(date +%s)"
elapsed=$((t1 - t0))
[ "$elapsed" -lt 5 ] || fail "git_timeout_hang_recover: took ${elapsed}s (>= 5s), or a child of the hung git was left"
printf '%s' "$out" | grep -q '"ok":true' || fail "git_timeout_hang_recover: not ok: $out"
cnt="$(cat "$S7/count_hang_recover")"
[ "$cnt" = "2" ] || fail "git_timeout_hang_recover: expected fetch count 2, got '$cnt'"
[ "$children" -gt 0 ] || fail "git_timeout_hang_recover: the hung git had not started its child"
echo "  [git_resilience] hard wall-clock timeout retry recovery (${elapsed}s, 2 attempts): OK"

# 7h. Real git against a local TCP blackhole listener (accepts connection, never
#     sends bytes): must abort via hard wall-clock timeout well before libcurl's
#     30s low-speed timer.
if command -v python3 >/dev/null 2>&1; then
  BH_PORT_FILE="$S7/bh_port"
  python3 -S - "$BH_PORT_FILE" <<'PYEOF' &
import socket, sys, time
srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
srv.bind(("127.0.0.1", 0))
srv.listen(8)
port = srv.getsockname()[1]
with open(sys.argv[1], "w") as f:
    f.write(str(port) + "\n")
srv.settimeout(0.5)
conns = []
deadline = time.monotonic() + 15.0
while time.monotonic() < deadline:
    try:
        c, _ = srv.accept()
        conns.append(c)
    except socket.timeout:
        pass
    except OSError:
        break
for c in conns:
    try:
        c.close()
    except OSError:
        pass
srv.close()
PYEOF
  BH_PID=$!
  bh_wait=0
  while [ ! -s "$BH_PORT_FILE" ] && [ "$bh_wait" -lt 50 ]; do
    sleep 0.05
    bh_wait=$((bh_wait + 1))
  done
  BH_PORT="$(cat "$BH_PORT_FILE" 2>/dev/null || true)"
  if [ -z "$BH_PORT" ]; then
    kill "$BH_PID" 2>/dev/null || true
    wait "$BH_PID" 2>/dev/null || true
    fail "git_timeout_blackhole: failed to start local TCP blackhole"
  fi
  write_app "$S7/app_blackhole" "a = { git = \"http://127.0.0.1:$BH_PORT/repo.git\", rev = \"$S7_REV\" }"
  t0="$(date +%s)"
  set +e
  err="$(
    unset GIT_HTTP_LOW_SPEED_LIMIT GIT_HTTP_LOW_SPEED_TIME
    export PION_CACHE_DIR="$S7/cas_blackhole"
    export PION_GIT_TIMEOUT_MS=400
    export PION_GIT_RETRY_BACKOFF_MS=0
    cd "$S7/app_blackhole" && "$PIONC" check 2>&1
  )"
  rc=$?
  set -e
  t1="$(date +%s)"
  elapsed=$((t1 - t0))
  kill "$BH_PID" 2>/dev/null || true
  wait "$BH_PID" 2>/dev/null || true
  [ "$rc" -ne 0 ] || fail "git_timeout_blackhole: expected failure, got rc=0: $err"
  [ "$elapsed" -lt 5 ] || fail "git_timeout_blackhole: took ${elapsed}s (>= 5s): $err"
  printf '%s' "$err" | grep -q 'timed out after 400ms' ||
    fail "git_timeout_blackhole: expected 'timed out after 400ms' in error: $err"
  echo "  [git_resilience] real git TCP blackhole hard timeout (${elapsed}s): OK"
fi

# 8. CAS-ANCHOR-1: External local `path` dependencies belonging to an external
#    enclosing `[workspace]` (non-root members, resolved from physical norm_dir)
#    re-anchor onto that workspace root, with production-before-dev layering,
#    order-independent collision fallback, and matching SSA/CAS identity.
S8="$TMP_DIR/s8"
mkdir -p "$S8/ws_lib/packages/a/src" "$S8/ws_lib/packages/b/src"
cat > "$S8/ws_lib/pion.toml" <<'EOF'
[workspace]
members = ["packages/*"]
EOF
write_pkg "$S8/ws_lib/packages/a" ext_a 'pub fn base() -> Int {
  19
}'
write_pkg "$S8/ws_lib/packages/b" ext_b 'import "ext_a" as a

pub fn value() -> Int {
  a::base() * 2 + 4
}' 'ext_a = { path = "../a" }'

CAS8="$S8/cas"
mkdir -p "$CAS8"

# 8a. Warm ws_lib first; external depth1 and depth3 apps must add 0 new .o / .sig
#     for ext_a and ext_b and match ws_lib's SSA symbol prefixes byte-for-byte.
mkdir -p "$S8/ws_lib/packages/runner/src"
cat > "$S8/ws_lib/packages/runner/pion.toml" <<'EOF'
[package]
name = "ws_runner"
version = "0.1.0"

[dependencies]
ext_b = { path = "../b" }
EOF
cat > "$S8/ws_lib/packages/runner/src/main.pion" <<'EOF'
import "ext_b" as b

pub fn main(world : World) -> Int {
  io_println(world, "v=" + b::value().to_string())
  0
}
EOF
PION_CACHE_DIR="$CAS8" PION_CAS_TRACE=1 "$PIONC" build -o "$S8/bin_ws" "$S8/ws_lib/packages/runner" >"$S8/ws_lib.out" 2>"$S8/ws_lib.trace"
[ "$("$S8/bin_ws")" = "v=42" ] || fail "cas_anchor_ws runner: unexpected output"
PION_CACHE_DIR="$CAS8" "$PIONC" build --emit-ssa "$S8/ws_runner.ssa" "$S8/ws_lib/packages/runner"
count_cas_objs() {
  find "$CAS8" -type f \( -name '*.o' -o -name '*.sig' -o -name '*.pionsig' \) | sort
}
count_cas_objs > "$S8/cas_after_ws.txt"

mkdir -p "$S8/depth1/app/src" "$S8/depth3/x/y/app/src"
cat > "$S8/depth1/app/pion.toml" <<'EOF'
[package]
name = "depth_app"
version = "0.1.0"

[dependencies]
ext_b = { path = "../../ws_lib/packages/b" }
EOF
cp "$S8/ws_lib/packages/runner/src/main.pion" "$S8/depth1/app/src/main.pion"
cat > "$S8/depth3/x/y/app/pion.toml" <<'EOF'
[package]
name = "depth_app"
version = "0.1.0"

[dependencies]
ext_b = { path = "../../../../ws_lib/packages/b" }
EOF
cp "$S8/depth1/app/src/main.pion" "$S8/depth3/x/y/app/src/main.pion"

PION_CACHE_DIR="$CAS8" PION_CAS_TRACE=1 "$PIONC" build -o "$S8/bin_d1" "$S8/depth1/app" >"$S8/d1.out" 2>"$S8/d1.trace"
[ "$("$S8/bin_d1")" = "v=42" ] || fail "cas_anchor_ws depth1: unexpected output"
count_cas_objs > "$S8/cas_after_d1.txt"

PION_CACHE_DIR="$CAS8" PION_CAS_TRACE=1 "$PIONC" build -o "$S8/bin_d3" "$S8/depth3/x/y/app" >"$S8/d3.out" 2>"$S8/d3.trace"
[ "$("$S8/bin_d3")" = "v=42" ] || fail "cas_anchor_ws depth3: unexpected output"
count_cas_objs > "$S8/cas_after_d3.txt"

PION_CACHE_DIR="$CAS8" "$PIONC" build --emit-ssa "$S8/d1.ssa" "$S8/depth1/app"
PION_CACHE_DIR="$CAS8" "$PIONC" build --emit-ssa "$S8/d3.ssa" "$S8/depth3/x/y/app"

python3 -S - "$S8" <<'PY'
import hashlib, os, re, sys

s8 = sys.argv[1]
def h8(sid):
    return hashlib.sha256(sid.encode()).hexdigest()[:8]

def parse_events(name):
    tr = open(os.path.join(s8, name)).read()
    ev = {}
    for m in re.finditer(r"\[cas\] pkg=([A-Za-z0-9_]+) (HIT|MISS) key=([A-Za-z0-9_]+)", tr):
        ev.setdefault(m.group(1), []).append((m.group(2), m.group(3)))
    return ev, tr

ws_ev, ws_tr = parse_events("ws_lib.trace")
d1_ev, d1_tr = parse_events("d1.trace")
d3_ev, d3_tr = parse_events("d3.trace")

for pkg in ("ext_a", "ext_b"):
    assert len(ws_ev.get(pkg, [])) == 1 and ws_ev[pkg][0][0] == "MISS", f"ws_lib {pkg} expected single MISS:\n{ws_tr}"
    ws_key = ws_ev[pkg][0][1]
    assert d1_ev.get(pkg) == [("HIT", ws_key)], f"d1 {pkg} expected [('HIT', {ws_key})], got {d1_ev.get(pkg)}\n{d1_tr}"
    assert d3_ev.get(pkg) == [("HIT", ws_key)], f"d3 {pkg} expected [('HIT', {ws_key})], got {d3_ev.get(pkg)}\n{d3_tr}"

def read_set(name):
    return set(open(os.path.join(s8, name)).read().splitlines())

ws_files = read_set("cas_after_ws.txt")
d1_files = read_set("cas_after_d1.txt")
d3_files = read_set("cas_after_d3.txt")
d1_new = sorted(d1_files - ws_files)
d3_new = sorted(d3_files - d1_files)
assert not d3_new, f"d3 unexpectedly created new CAS objects: {d3_new}"
d1_new_o = [p for p in d1_new if p.endswith(".o")]
assert len(d1_ev.get("depth_app", [])) == 1 and d1_ev["depth_app"][0][0] == "MISS", f"d1 depth_app expected single MISS:\n{d1_tr}"
app_key = d1_ev["depth_app"][0][1]
ext_keys = [ws_ev["ext_a"][0][1], ws_ev["ext_b"][0][1]]
d1_new_sig = [p for p in d1_new if p.endswith(".sig")]
d1_new_pionsig = [p for p in d1_new if p.endswith(".pionsig")]
assert len(d1_new_o) == 1 and app_key in os.path.basename(d1_new_o[0]), f"d1 new .o must belong to depth_app ({app_key}): {d1_new_o}"
assert len(d1_new_sig) <= 1 and len(d1_new_pionsig) <= 1, f"d1 added unexpected sig files: sig={d1_new_sig} pionsig={d1_new_pionsig}"
for p in d1_new:
    bn = os.path.basename(p)
    assert "ext_a" not in p and "ext_b" not in p, f"d1 added ext artifact: {p}"
    for ek in ext_keys:
        assert ek not in bn, f"d1 artifact unexpectedly carries ext key {ek}: {p}"
    if p.endswith(".o") or p.endswith(".sig") or p.endswith(".pionsig"):
        assert bn.startswith(app_key), f"d1 artifact does not match depth_app key {app_key}: {p}"

# Verify SSA canon_id hashes match ws_runner byte-for-byte. Note: `--emit-ssa`
# emits unsplit package SSA and `drv_ssa_chunk_plan` only prefixes chunk-split
# locals (`pion_pkg_u<h8(canon_id|0)>_`) for units >= 64 KiB, so matching the
# exact `canon_id` symbols across ws_runner/d1/d3 guarantees identical
# `drv_chunk_prefix(canon_id, 0)` values as well.
cid_a = f"ext_a__{h8('path|packages/a|ext_a')}"
cid_b = f"ext_b__{h8('path|packages/b|ext_b')}"
for ssa_name in ("ws_runner.ssa", "d1.ssa", "d3.ssa"):
    txt = open(os.path.join(s8, ssa_name)).read()
    assert h8("path|packages/a|ext_a") in txt, f"{ssa_name} missing canonical hash for {cid_a}"
    assert h8("path|packages/b|ext_b") in txt, f"{ssa_name} missing canonical hash for {cid_b}"

ha = h8("path|packages/a|ext_a")
hb = h8("path|packages/b|ext_b")
sym_re = re.compile(rf"\$([A-Za-z0-9_]*(?:{ha}|{hb})[A-Za-z0-9_]*)")
def ext_syms(name):
    txt = open(os.path.join(s8, name)).read()
    return sorted(set(sym_re.findall(txt)))

ws_s = ext_syms("ws_runner.ssa")
d1_s = ext_syms("d1.ssa")
d3_s = ext_syms("d3.ssa")
assert ws_s and ws_s == d1_s == d3_s, f"SSA ext symbols differ: ws={ws_s} d1={d1_s} d3={d3_s}"
print(f"  [cas_anchor] ws_lib shared across depth1/depth3 (0 ext MISS, matching keys & SSA {cid_a}, {cid_b}): OK")
PY

# 8a2. Finding a dependency's own workspace asks whether that one directory is a
#      member and never lists the others: with `packages` searchable but not
#      listable, ext_a and ext_b still resolve to ws_lib and HIT its artifacts.
chmod 0311 "$S8/ws_lib/packages"
if [ -r "$S8/ws_lib/packages" ]; then
  echo "  [cas_anchor_ws] member lookup without listing: SKIPPED (this user or file system ignores mode 0311)"
else
  nolist_rc=0
  mkdir -p "$S8/nolist/app/src"
  cp "$S8/depth1/app/pion.toml" "$S8/nolist/app/pion.toml"
  cp "$S8/depth1/app/src/main.pion" "$S8/nolist/app/src/main.pion"
  PION_CACHE_DIR="$CAS8" PION_CAS_TRACE=1 "$PIONC" build -o "$S8/bin_nolist" "$S8/nolist/app" >"$S8/nolist.out" 2>"$S8/nolist.trace" || nolist_rc=$?
  chmod 0755 "$S8/ws_lib/packages"
  [ "$nolist_rc" -eq 0 ] || fail "cas_anchor_ws nolist: build failed: $(cat "$S8/nolist.out" "$S8/nolist.trace")"
  [ "$("$S8/bin_nolist")" = "v=42" ] || fail "cas_anchor_ws nolist: unexpected output"
  for pkg in ext_a ext_b; do
    want="$(grep -o "pkg=$pkg MISS key=[A-Za-z0-9_]*" "$S8/ws_lib.trace" | sed 's/.*key=//')"
    grep -Eq "pkg=$pkg HIT key=$want([^A-Za-z0-9_]|\$)" "$S8/nolist.trace" ||
      fail "cas_anchor_ws nolist: $pkg must HIT ws_lib's $want without listing packages/: $(cat "$S8/nolist.trace")"
  done
  echo "  [cas_anchor_ws] member lookup without listing the workspace: OK"
fi
chmod 0755 "$S8/ws_lib/packages"

# 8b. Negative invariant: standalone external packages (no [workspace]) are NOT
#     re-anchored (keep caller-relative rel_loc), and adding/removing a same-named
#     standalone sibling never flips canon_id or CAS key (SPEC.md:353).
write_pkg "$S8/ext_solo" solo 'pub fn num() -> Int {
  77
}'
write_pkg "$S8/ext_solo2" solo 'pub fn num() -> Int {
  99
}'
mkdir -p "$S8/solo_d1/app/src" "$S8/solo_d1_two/app/src" "$S8/solo_d3/x/y/app/src"
cat > "$S8/solo_d1/app/pion.toml" <<'EOF'
[package]
name = "solo_app"
version = "0.1.0"

[dependencies]
solo = { path = "../../ext_solo" }
EOF
cat > "$S8/solo_d1/app/src/main.pion" <<'EOF'
import "solo" as solo

pub fn main(world : World) -> Int {
  io_println(world, "s=" + solo::num().to_string())
  0
}
EOF
cat > "$S8/solo_d1_two/app/pion.toml" <<'EOF'
[package]
name = "solo_app"
version = "0.1.0"

[dependencies]
solo = { path = "../../ext_solo" }
solo2 = { package = "solo", path = "../../ext_solo2" }
EOF
cat > "$S8/solo_d1_two/app/src/main.pion" <<'EOF'
import "solo" as solo
import "solo2" as solo2

pub fn main(world : World) -> Int {
  io_println(world, "s=" + solo::num().to_string() + "," + solo2::num().to_string())
  0
}
EOF
cat > "$S8/solo_d3/x/y/app/pion.toml" <<'EOF'
[package]
name = "solo_app"
version = "0.1.0"

[dependencies]
solo = { path = "../../../../ext_solo" }
EOF
cp "$S8/solo_d1/app/src/main.pion" "$S8/solo_d3/x/y/app/src/main.pion"

CAS_SOLO="$S8/cas_solo"
mkdir -p "$CAS_SOLO"
PION_CACHE_DIR="$CAS_SOLO" PION_CAS_TRACE=1 "$PIONC" build -o "$S8/solo_bin1" "$S8/solo_d1/app" >"$S8/s1.out" 2>"$S8/s1.trace"
[ "$("$S8/solo_bin1")" = "s=77" ] || fail "cas_anchor_solo depth1: unexpected output"
PION_CACHE_DIR="$CAS_SOLO" PION_CAS_TRACE=1 "$PIONC" build -o "$S8/solo_bin2" "$S8/solo_d1_two/app" >"$S8/s2.out" 2>"$S8/s2.trace"
[ "$("$S8/solo_bin2")" = "s=77,99" ] || fail "cas_anchor_solo sibling: unexpected output"
mkdir -p "$S8/solo_d1_back/app/src"
cp "$S8/solo_d1/app/pion.toml" "$S8/solo_d1_back/app/pion.toml"
cp "$S8/solo_d1/app/src/main.pion" "$S8/solo_d1_back/app/src/main.pion"
PION_CACHE_DIR="$CAS_SOLO" PION_CAS_TRACE=1 "$PIONC" build -o "$S8/solo_bin_back" "$S8/solo_d1_back/app" >"$S8/s2b.out" 2>"$S8/s2b.trace"
[ "$("$S8/solo_bin_back")" = "s=77" ] || fail "cas_anchor_solo delete-back: unexpected output"
PION_CACHE_DIR="$CAS_SOLO" PION_CAS_TRACE=1 "$PIONC" build -o "$S8/solo_bin3" "$S8/solo_d3/x/y/app" >"$S8/s3.out" 2>"$S8/s3.trace"
[ "$("$S8/solo_bin3")" = "s=77" ] || fail "cas_anchor_solo depth3: unexpected output"
PION_CACHE_DIR="$CAS_SOLO" "$PIONC" build --emit-ssa "$S8/solo_d1.ssa" "$S8/solo_d1/app"
PION_CACHE_DIR="$CAS_SOLO" "$PIONC" build --emit-ssa "$S8/solo_d1_two.ssa" "$S8/solo_d1_two/app"
PION_CACHE_DIR="$CAS_SOLO" "$PIONC" build --emit-ssa "$S8/solo_d3.ssa" "$S8/solo_d3/x/y/app"
python3 -S - "$S8" <<'PY'
import hashlib, os, re, sys
s8 = sys.argv[1]
def h8(sid):
    return hashlib.sha256(sid.encode()).hexdigest()[:8]

def events(name):
    tr = open(os.path.join(s8, name)).read()
    return re.findall(r"\[cas\] pkg=solo (HIT|MISS) key=([A-Za-z0-9_]+)", tr), tr

h_dot = h8("path|.|solo")
h_base = h8("path|ext_solo|solo")
h_d1 = h8("path|../../ext_solo|solo")
h_d1_two = h8("path|../../ext_solo2|solo")
h_d3 = h8("path|../../../../ext_solo|solo")

ssa1 = open(os.path.join(s8, "solo_d1.ssa")).read()
ssa2 = open(os.path.join(s8, "solo_d1_two.ssa")).read()
ssa3 = open(os.path.join(s8, "solo_d3.ssa")).read()
assert h_d1 in ssa1 and h_dot not in ssa1 and h_base not in ssa1, "solo_d1 did not keep ../../ext_solo"
assert h_d1 in ssa2 and h_d1_two in ssa2 and h_dot not in ssa2 and h_base not in ssa2, "solo_d1_two flipped solo"
assert h_d3 in ssa3 and h_d1 not in ssa3 and h_dot not in ssa3 and h_base not in ssa3, "solo_d3 did not keep ../../../../ext_solo"

e1, t1 = events("s1.trace")
e2, t2 = events("s2.trace")
e2b, t2b = events("s2b.trace")
assert len(e1) == 1 and e1[0][0] == "MISS", t1
k_solo = e1[0][1]
assert len(e2) == 2 and ("HIT", k_solo) in e2 and sum(1 for st, _ in e2 if st == "MISS") == 1, f"unexpected s2 events: {e2}\n{t2}"
assert e2b == [("HIT", k_solo)], f"delete-back flipped ext_solo: {e2b}\n{t2b}"
print(f"  [cas_anchor] standalone ext_solo stays caller-relative & stable under sibling add+delete (key={k_solo}): OK")
PY

# 8c. Collision isolation 3a: two external workspaces both exporting packages/core.
mkdir -p "$S8/ws1/packages/core/src" "$S8/ws2/packages/core/src" "$S8/col3a_ab/src" "$S8/col3a_ba/src"
cat > "$S8/ws1/pion.toml" <<'EOF'
[workspace]
members = ["packages/*"]
EOF
cat > "$S8/ws2/pion.toml" <<'EOF'
[workspace]
members = ["packages/*"]
EOF
write_pkg "$S8/ws1/packages/core" core 'pub struct Tag { x : Int }
pub fn make(n : Int) -> Tag { Tag::{ x: n + 1 } }
pub fn get(t : Tag) -> Int { t.x }'
write_pkg "$S8/ws2/packages/core" core 'pub struct Tag { x : Int }
pub fn make(n : Int) -> Tag { Tag::{ x: n + 100 } }
pub fn get(t : Tag) -> Int { t.x }'

cat > "$S8/col3a_ab/pion.toml" <<'EOF'
[package]
name = "col3a"
version = "0.1.0"

[dependencies]
c1 = { package = "core", path = "../ws1/packages/core" }
c2 = { package = "core", path = "../ws2/packages/core" }
EOF
cat > "$S8/col3a_ba/pion.toml" <<'EOF'
[package]
name = "col3a"
version = "0.1.0"

[dependencies]
c2 = { package = "core", path = "../ws2/packages/core" }
c1 = { package = "core", path = "../ws1/packages/core" }
EOF
cat > "$S8/col3a_ab/src/main.pion" <<'EOF'
import "c1"
import "c2"

pub fn main(world : World) -> Int {
  io_println(world, "c=" + c1::get(c1::make(5)).to_string() + "," + c2::get(c2::make(5)).to_string())
  0
}
EOF
cp "$S8/col3a_ab/src/main.pion" "$S8/col3a_ba/src/main.pion"
PION_CACHE_DIR="$S8/cas_3a" "$PIONC" build -o "$S8/bin_3a_ab" "$S8/col3a_ab"
PION_CACHE_DIR="$S8/cas_3a" "$PIONC" build -o "$S8/bin_3a_ba" "$S8/col3a_ba"
[ "$("$S8/bin_3a_ab")" = "c=6,105" ] || fail "cas_anchor col3a_ab mismatch"
[ "$("$S8/bin_3a_ba")" = "c=6,105" ] || fail "cas_anchor col3a_ba mismatch"
PION_CACHE_DIR="$S8/cas_3a" "$PIONC" build --emit-ssa "$S8/col3a_ab.ssa" "$S8/col3a_ab"
PION_CACHE_DIR="$S8/cas_3a" "$PIONC" build --emit-ssa "$S8/col3a_ba.ssa" "$S8/col3a_ba"
python3 -S - "$S8" <<'PY'
import hashlib, os, re, sys
s8 = sys.argv[1]
h1 = hashlib.sha256(b"path|../ws1/packages/core|core").hexdigest()[:8]
h2 = hashlib.sha256(b"path|../ws2/packages/core|core").hexdigest()[:8]
h_pref = hashlib.sha256(b"path|packages/core|core").hexdigest()[:8]
assert h1 != h2 and h1 != h_pref and h2 != h_pref
for name in ("col3a_ab.ssa", "col3a_ba.ssa"):
    txt = open(os.path.join(s8, name)).read()
    assert h1 in txt and h2 in txt, f"{name} missing fallback hashes {h1}, {h2}"
    assert h_pref not in txt, f"{name} unexpectedly upgraded colliding core to {h_pref}"
print(f"  [cas_anchor] collision 3a (ws1 vs ws2 fallback, order-independent): OK")
PY

# 8d. Collision isolation 3b: local ./packages/core vs external ../ws1/packages/core.
mkdir -p "$S8/col3b_le/packages/core/src" "$S8/col3b_le/src" \
         "$S8/col3b_el/packages/core/src" "$S8/col3b_el/src"
write_pkg "$S8/col3b_le/packages/core" core 'pub struct Tag { x : Int }
pub fn make(n : Int) -> Tag { Tag::{ x: n + 10 } }
pub fn get(t : Tag) -> Int { t.x }'
cp -R "$S8/col3b_le/packages" "$S8/col3b_el/"
cat > "$S8/col3b_le/pion.toml" <<'EOF'
[package]
name = "col3b"
version = "0.1.0"

[dependencies]
local_c = { package = "core", path = "packages/core" }
ext_c = { package = "core", path = "../ws1/packages/core" }
EOF
cat > "$S8/col3b_el/pion.toml" <<'EOF'
[package]
name = "col3b"
version = "0.1.0"

[dependencies]
ext_c = { package = "core", path = "../ws1/packages/core" }
local_c = { package = "core", path = "packages/core" }
EOF
cat > "$S8/col3b_le/src/main.pion" <<'EOF'
import "local_c"
import "ext_c"

pub fn main(world : World) -> Int {
  io_println(world, "c=" + local_c::get(local_c::make(5)).to_string() + "," + ext_c::get(ext_c::make(5)).to_string())
  0
}
EOF
cp "$S8/col3b_le/src/main.pion" "$S8/col3b_el/src/main.pion"
PION_CACHE_DIR="$S8/cas_3b" "$PIONC" build -o "$S8/bin_3b_le" "$S8/col3b_le"
PION_CACHE_DIR="$S8/cas_3b" "$PIONC" build -o "$S8/bin_3b_el" "$S8/col3b_el"
[ "$("$S8/bin_3b_le")" = "c=15,6" ] || fail "cas_anchor col3b_le mismatch"
[ "$("$S8/bin_3b_el")" = "c=15,6" ] || fail "cas_anchor col3b_el mismatch"
PION_CACHE_DIR="$S8/cas_3b" "$PIONC" build --emit-ssa "$S8/col3b_le.ssa" "$S8/col3b_le"
PION_CACHE_DIR="$S8/cas_3b" "$PIONC" build --emit-ssa "$S8/col3b_el.ssa" "$S8/col3b_el"
python3 -S - "$S8" <<'PY'
import hashlib, os, sys
s8 = sys.argv[1]
h_local = hashlib.sha256(b"path|packages/core|core").hexdigest()[:8]
h_ext = hashlib.sha256(b"path|../ws1/packages/core|core").hexdigest()[:8]
assert h_local != h_ext
for name in ("col3b_le.ssa", "col3b_el.ssa"):
    txt = open(os.path.join(s8, name)).read()
    assert h_local in txt and h_ext in txt, f"{name} missing expected hashes {h_local}, {h_ext}"
print(f"  [cas_anchor] collision 3b (local vs ext fallback, order-independent): OK")
PY

# 8e. External hybrid [workspace]: root package (ext_rel == ".") keeps caller-relative
#     locator (never collides with bare root name or promotes to a fake root), while
#     non-root member packages/sub re-anchors and hits hybrid_ws's own CAS.
mkdir -p "$S8/hybrid_ws/src" "$S8/hybrid_ws/packages/sub/src" "$S8/hyb_app/src"
cat > "$S8/hybrid_ws/pion.toml" <<'EOF'
[package]
name = "hroot"
version = "0.1.0"

[workspace]
members = [".", "packages/sub"]
EOF
cat > "$S8/hybrid_ws/src/lib.pion" <<'EOF'
pub fn root_val() -> Int { 31 }
EOF
write_pkg "$S8/hybrid_ws/packages/sub" hsub 'pub fn sub_val() -> Int { 11 }'
cat > "$S8/hybrid_ws/src/main.pion" <<'EOF'
import "hsub" as hsub
pub fn main(world : World) -> Int {
  io_println(world, "h=" + (root_val() + hsub::sub_val()).to_string())
  0
}
EOF
cat > "$S8/hybrid_ws/pion.toml" <<'EOF'
[package]
name = "hroot"
version = "0.1.0"

[workspace]
members = [".", "packages/sub"]

[dependencies]
hsub = { path = "packages/sub" }
EOF
CAS_HYB="$S8/cas_hyb"
mkdir -p "$CAS_HYB"
PION_CACHE_DIR="$CAS_HYB" PION_CAS_TRACE=1 "$PIONC" build -o "$S8/bin_hyb_ws" "$S8/hybrid_ws" >"$S8/hyb_ws.out" 2>"$S8/hyb_ws.trace"
[ "$("$S8/bin_hyb_ws")" = "h=42" ] || fail "cas_anchor hybrid_ws mismatch"
cat > "$S8/hyb_app/pion.toml" <<'EOF'
[package]
name = "hyb_consumer"
version = "0.1.0"

[dependencies]
hroot = { path = "../hybrid_ws" }
hsub = { path = "../hybrid_ws/packages/sub" }
EOF
cat > "$S8/hyb_app/src/main.pion" <<'EOF'
import "hroot" as hroot
import "hsub" as hsub
pub fn main(world : World) -> Int {
  io_println(world, "hc=" + (hroot::root_val() + hsub::sub_val()).to_string())
  0
}
EOF
PION_CACHE_DIR="$CAS_HYB" PION_CAS_TRACE=1 "$PIONC" build -o "$S8/bin_hyb_app" "$S8/hyb_app" >"$S8/hyb_app.out" 2>"$S8/hyb_app.trace"
[ "$("$S8/bin_hyb_app")" = "hc=42" ] || fail "cas_anchor hyb_app mismatch"
PION_CACHE_DIR="$CAS_HYB" "$PIONC" build --emit-ssa "$S8/hyb_app.ssa" "$S8/hyb_app"
python3 -S - "$S8" <<'PY'
import hashlib, os, re, sys
s8 = sys.argv[1]
def h8(sid):
    return hashlib.sha256(sid.encode()).hexdigest()[:8]
h_root_fb = h8("path|../hybrid_ws|hroot")
h_root_dot = h8("path|.|hroot")
h_sub_ws = h8("path|packages/sub|hsub")
ssa = open(os.path.join(s8, "hyb_app.ssa")).read()
assert h_root_fb in ssa and h_root_dot not in ssa, f"hybrid root did not keep ../hybrid_ws ({h_root_fb}, dot={h_root_dot})"
assert h_sub_ws in ssa, f"hybrid sub did not re-anchor to packages/sub ({h_sub_ws})"
ws_tr = open(os.path.join(s8, "hyb_ws.trace")).read()
app_tr = open(os.path.join(s8, "hyb_app.trace")).read()
m_ws = re.findall(r"\[cas\] pkg=hsub (HIT|MISS) key=([A-Za-z0-9_]+)", ws_tr)
m_app = re.findall(r"\[cas\] pkg=hsub (HIT|MISS) key=([A-Za-z0-9_]+)", app_tr)
assert len(m_ws) == 1 and m_ws[0][0] == "MISS" and m_app == [("HIT", m_ws[0][1])], f"hsub CAS mismatch: ws={m_ws} app={m_app}"
print(f"  [cas_anchor] hybrid workspace (root stays ../hybrid_ws, sub HITs key={m_ws[0][1]}): OK")
PY

# Also verify nested hybrid workspace root (outer_hyb declares inner_hyb as a
# member, while inner_hyb is itself a hybrid [workspace]): external consumers
# referencing inner_hyb keep caller-relative path|../outer_hyb/inner_hyb|nhroot
# (not path|inner_hyb|nhroot), while inner_hyb/packages/sub re-anchors onto
# inner_hyb and hits inner_hyb's own CAS.
mkdir -p "$S8/outer_hyb/inner_hyb/src" "$S8/outer_hyb/inner_hyb/packages/sub/src" "$S8/nhyb_app/src"
cat > "$S8/outer_hyb/pion.toml" <<'EOF'
[workspace]
members = ["inner_hyb"]
EOF
cat > "$S8/outer_hyb/inner_hyb/pion.toml" <<'EOF'
[package]
name = "nhroot"
version = "0.1.0"

[workspace]
members = [".", "packages/sub"]

[dependencies]
nhsub = { path = "packages/sub" }
EOF
cat > "$S8/outer_hyb/inner_hyb/src/lib.pion" <<'EOF'
pub fn root_num() -> Int { 40 }
EOF
write_pkg "$S8/outer_hyb/inner_hyb/packages/sub" nhsub 'pub fn sub_num() -> Int { 2 }'
cat > "$S8/outer_hyb/inner_hyb/src/main.pion" <<'EOF'
import "nhsub" as nhsub
pub fn main(world : World) -> Int {
  io_println(world, "nh=" + (root_num() + nhsub::sub_num()).to_string())
  0
}
EOF
CAS_NHYB="$S8/cas_nhyb"
mkdir -p "$CAS_NHYB"
PION_CACHE_DIR="$CAS_NHYB" PION_CAS_TRACE=1 "$PIONC" build -o "$S8/bin_nhyb_ws" "$S8/outer_hyb/inner_hyb" >"$S8/nhyb_ws.out" 2>"$S8/nhyb_ws.trace"
[ "$("$S8/bin_nhyb_ws")" = "nh=42" ] || fail "cas_anchor nested hybrid_ws mismatch"
cat > "$S8/nhyb_app/pion.toml" <<'EOF'
[package]
name = "nhyb_consumer"
version = "0.1.0"

[dependencies]
nhroot = { path = "../outer_hyb/inner_hyb" }
nhsub = { path = "../outer_hyb/inner_hyb/packages/sub" }
EOF
cat > "$S8/nhyb_app/src/main.pion" <<'EOF'
import "nhroot" as nhroot
import "nhsub" as nhsub
pub fn main(world : World) -> Int {
  io_println(world, "nhc=" + (nhroot::root_num() + nhsub::sub_num()).to_string())
  0
}
EOF
PION_CACHE_DIR="$CAS_NHYB" PION_CAS_TRACE=1 "$PIONC" build -o "$S8/bin_nhyb_app" "$S8/nhyb_app" >"$S8/nhyb_app.out" 2>"$S8/nhyb_app.trace"
[ "$("$S8/bin_nhyb_app")" = "nhc=42" ] || fail "cas_anchor nhyb_app mismatch"
PION_CACHE_DIR="$CAS_NHYB" "$PIONC" build --emit-ssa "$S8/nhyb_app.ssa" "$S8/nhyb_app"
python3 -S - "$S8" <<'PY'
import hashlib, os, re, sys
s8 = sys.argv[1]
def h8(sid):
    return hashlib.sha256(sid.encode()).hexdigest()[:8]
h_root_fb = h8("path|../outer_hyb/inner_hyb|nhroot")
h_root_outer = h8("path|inner_hyb|nhroot")
h_root_dot = h8("path|.|nhroot")
h_sub_inner = h8("path|packages/sub|nhsub")
ssa = open(os.path.join(s8, "nhyb_app.ssa")).read()
assert h_root_fb in ssa, f"nested hybrid root did not keep ../outer_hyb/inner_hyb ({h_root_fb})"
assert h_root_outer not in ssa, f"nested hybrid root wrongly re-anchored to outer_hyb ({h_root_outer})"
assert h_root_dot not in ssa, f"nested hybrid root wrongly promoted to dot ({h_root_dot})"
assert h_sub_inner in ssa, f"nested hybrid sub did not re-anchor to inner_hyb packages/sub ({h_sub_inner})"
m_ws = re.findall(r"\[cas\] pkg=nhsub (HIT|MISS) key=([A-Za-z0-9_]+)", open(os.path.join(s8, "nhyb_ws.trace")).read())
m_app = re.findall(r"\[cas\] pkg=nhsub (HIT|MISS) key=([A-Za-z0-9_]+)", open(os.path.join(s8, "nhyb_app.trace")).read())
assert len(m_ws) == 1 and m_ws[0][0] == "MISS" and m_app == [("HIT", m_ws[0][1])], f"nhsub CAS mismatch: ws={m_ws} app={m_app}"
print(f"  [cas_anchor] nested hybrid workspace (root stays ../outer_hyb/inner_hyb, sub HITs key={m_ws[0][1]}): OK")
PY

# 8f. P0 regression: raw canon_id collision between root package named
#     `core__<h8("path|../ws1/packages/core|core")>` and external `../ws1/packages/core`
#     (reached via helper -> ..) must fail before re-anchoring with original source_ids.
P0_ROOT_NAME="$(python3 -S -c 'import hashlib; print("core__" + hashlib.sha256(b"path|../ws1/packages/core|core").hexdigest()[:8])')"
mkdir -p "$S8/col_p0/src" "$S8/col_p0/helper/src"
cat > "$S8/col_p0/pion.toml" <<EOF
[package]
name = "$P0_ROOT_NAME"
version = "0.1.0"

[dependencies]
core = { path = "../ws1/packages/core" }
helper = { path = "helper" }
EOF
cat > "$S8/col_p0/src/main.pion" <<'EOF'
pub fn main(world : World) -> Int { io_println(world, "no"); 0 }
EOF
cat > "$S8/col_p0/helper/pion.toml" <<EOF
[package]
name = "helper"
version = "0.1.0"

[dependencies]
back = { package = "$P0_ROOT_NAME", path = ".." }
EOF
cat > "$S8/col_p0/helper/src/lib.pion" <<'EOF'
pub fn noop() -> Int { 0 }
EOF
set +e
P0_ERR="$(PION_CACHE_DIR="$S8/cas_p0" "$PIONC" build -o "$S8/bin_p0" "$S8/col_p0" 2>&1)"
P0_RC=$?
set -e
[ "$P0_RC" -ne 0 ] || fail "cas_anchor P0 collision unexpectedly succeeded"
printf '%s' "$P0_ERR" | grep -Fq "duplicate canonical package id '$P0_ROOT_NAME'" || fail "cas_anchor P0 missing dup error: $P0_ERR"
printf '%s' "$P0_ERR" | grep -Fq "path|.|${P0_ROOT_NAME}" || fail "cas_anchor P0 missing root source_id: $P0_ERR"
printf '%s' "$P0_ERR" | grep -Fq "path|../ws1/packages/core|core" || fail "cas_anchor P0 missing original ext source_id: $P0_ERR"
echo "  [cas_anchor] P0 raw canon_id collision caught before re-anchor: OK"

# 8g. P1 regression: dev-dependencies (test_only) layering never perturbs
#     production source_id / canon_id / CAS key, including when a LOCAL
#     non-escaping dev-dependency shares `path|packages/core|core` with a
#     frozen re-anchored external production dependency (`dev|` disambiguation),
#     while non-colliding dev-deps still re-anchor and hit external workspace CAS.
mkdir -p "$S8/dev_layer/src" "$S8/dev_layer/packages/core/src"
write_pkg "$S8/dev_layer/packages/core" core 'pub struct Tag { x : Int }
pub fn make(n : Int) -> Tag { Tag::{ x: n + 20 } }
pub fn get(t : Tag) -> Int { t.x }'
cat > "$S8/dev_layer/pion.toml" <<'EOF'
[package]
name = "dev_layer_app"
version = "0.1.0"

[dependencies]
c1 = { package = "core", path = "../ws1/packages/core" }

[dev-dependencies]
c2_local = { package = "core", path = "packages/core" }
c2_ext = { package = "core", path = "../ws2/packages/core" }
d_a = { package = "ext_a", path = "../ws_lib/packages/a" }
EOF
cat > "$S8/dev_layer/src/main.pion" <<'EOF'
import "c1"
pub fn main(world : World) -> Int {
  io_println(world, "p=" + c1::get(c1::make(5)).to_string())
  0
}
EOF
cat > "$S8/dev_layer/src/app_test.pion" <<'EOF'
import "c1"
import "c2_local"
import "c2_ext"
import "d_a"
test "dev_layer_ok" {
  debug_assert(c1::get(c1::make(5)) == 6, "c1")
  debug_assert(c2_local::get(c2_local::make(5)) == 25, "c2_local")
  debug_assert(c2_ext::get(c2_ext::make(5)) == 105, "c2_ext")
  debug_assert(d_a::base() == 19, "d_a")
}
EOF
# Warm c1 via normal production build into CAS8 (which already holds ws_lib's ext_a).
PION_CACHE_DIR="$CAS8" PION_CAS_TRACE=1 "$PIONC" build -o "$S8/bin_dev_prod" "$S8/dev_layer" >"$S8/dev_prod.out" 2>"$S8/dev_prod.trace"
[ "$("$S8/bin_dev_prod")" = "p=6" ] || fail "cas_anchor dev_layer prod output mismatch"
PION_CACHE_DIR="$CAS8" "$PIONC" check --include-tests --json "$S8/dev_layer" >"$S8/dev_check.json" 2>"$S8/dev_check.err"
PION_CACHE_DIR="$CAS8" PION_CAS_TRACE=1 "$PIONC" test --json "$S8/dev_layer" >"$S8/dev_test.json" 2>"$S8/dev_test.trace"
python3 -S - "$S8" <<'PY'
import json, os, re, sys
s8 = sys.argv[1]
dc = json.load(open(os.path.join(s8, "dev_check.json")))
assert dc.get("ok") is True, dc
d = json.load(open(os.path.join(s8, "dev_test.json")))
assert d["ok"] is True and d["passed"] == 1 and d["failed"] == 0, d
def ev(name, pkg):
    tr = open(os.path.join(s8, name)).read()
    return re.findall(rf"\[cas\] pkg={re.escape(pkg)} (HIT|MISS) key=([A-Za-z0-9_]+)", tr), tr
ws_a, _ = ev("ws_lib.trace", "ext_a")
prod_c, pt = ev("dev_prod.trace", "core")
test_c, tt = ev("dev_test.trace", "core")
test_a, _ = ev("dev_test.trace", "ext_a")
assert len(prod_c) == 1 and prod_c[0][0] == "MISS", pt
c1_key = prod_c[0][1]
assert ("HIT", c1_key) in test_c and sum(1 for st, _ in test_c if st == "MISS") == 2, f"c1 perturbed or local/ext dev core collided: prod={prod_c} test={test_c}\n{tt}"
assert test_a == [("HIT", ws_a[0][1])], f"non-colliding dev-dep d_a did not hit ws_lib CAS: ws={ws_a} test={test_a}\n{tt}"
print(f"  [cas_anchor] P1 dev-dep layering (c1 HIT {c1_key}, local c2_local disambiguated, c2_ext isolated, d_a HIT {ws_a[0][1]}): OK")
PY

# 8h. P1 symlink diamond (physical norm_dir only), inward symlink, nested workspace,
#     and intermediate pion.toml registration. Place consumers one level deeper
#     (sym_deep/ab, sym_deep/ba) so caller-relative path is ../../ext_plain/ma
#     and cannot be confused with ../ext_plain/ma.
mkdir -p "$S8/ext_plain/ma/src" "$S8/ws_sym" "$S8/sym_deep/ab/src" "$S8/sym_deep/ba/src"
write_pkg "$S8/ext_plain/ma" ma 'pub fn num() -> Int { 53 }'
cat > "$S8/ws_sym/pion.toml" <<'EOF'
[workspace]
members = ["ma"]
EOF
ln -s ../ext_plain/ma "$S8/ws_sym/ma"
cat > "$S8/sym_deep/ab/pion.toml" <<'EOF'
[package]
name = "sym_d"
version = "0.1.0"

[dependencies]
m1 = { package = "ma", path = "../../ws_sym/ma" }
m2 = { package = "ma", path = "../../ext_plain/ma" }
EOF
cat > "$S8/sym_deep/ba/pion.toml" <<'EOF'
[package]
name = "sym_d"
version = "0.1.0"

[dependencies]
m2 = { package = "ma", path = "../../ext_plain/ma" }
m1 = { package = "ma", path = "../../ws_sym/ma" }
EOF
cat > "$S8/sym_deep/ab/src/main.pion" <<'EOF'
import "m1"
import "m2"
pub fn main(world : World) -> Int {
  io_println(world, "sd=" + (m1::num() + m2::num()).to_string())
  0
}
EOF
cp "$S8/sym_deep/ab/src/main.pion" "$S8/sym_deep/ba/src/main.pion"
PION_CACHE_DIR="$S8/cas_sym" PION_CAS_TRACE=1 "$PIONC" build -o "$S8/bin_sym_ab" "$S8/sym_deep/ab" >"$S8/sym_ab.out" 2>"$S8/sym_ab.trace"
PION_CACHE_DIR="$S8/cas_sym" PION_CAS_TRACE=1 "$PIONC" build -o "$S8/bin_sym_ba" "$S8/sym_deep/ba" >"$S8/sym_ba.out" 2>"$S8/sym_ba.trace"
[ "$("$S8/bin_sym_ab")" = "sd=106" ] || fail "cas_anchor sym_ab mismatch"
[ "$("$S8/bin_sym_ba")" = "sd=106" ] || fail "cas_anchor sym_ba mismatch"
PION_CACHE_DIR="$S8/cas_sym" "$PIONC" build --emit-ssa "$S8/sym_ab.ssa" "$S8/sym_deep/ab"
PION_CACHE_DIR="$S8/cas_sym" "$PIONC" build --emit-ssa "$S8/sym_ba.ssa" "$S8/sym_deep/ba"

# Inward symlink view_in/a -> ws_lib/packages/a hits ws_lib CAS.
mkdir -p "$S8/view_in" "$S8/in_app/src"
ln -s ../ws_lib/packages/a "$S8/view_in/a"
cat > "$S8/in_app/pion.toml" <<'EOF'
[package]
name = "in_app"
version = "0.1.0"

[dependencies]
ext_a = { path = "../view_in/a" }
EOF
cat > "$S8/in_app/src/main.pion" <<'EOF'
import "ext_a" as a
pub fn main(world : World) -> Int {
  io_println(world, "in=" + a::base().to_string())
  0
}
EOF
PION_CACHE_DIR="$CAS8" PION_CAS_TRACE=1 "$PIONC" build -o "$S8/bin_in_app" "$S8/in_app" >"$S8/in_app.out" 2>"$S8/in_app.trace"
[ "$("$S8/bin_in_app")" = "in=19" ] || fail "cas_anchor inward symlink mismatch"

# Nested workspace outer_ws/inner_ws/packages/n re-anchors to nearest inner_ws.
mkdir -p "$S8/outer_ws/inner_ws/packages/n/src" "$S8/nest_app/src"
cat > "$S8/outer_ws/pion.toml" <<'EOF'
[workspace]
members = ["inner_ws/packages/*"]
EOF
cat > "$S8/outer_ws/inner_ws/pion.toml" <<'EOF'
[workspace]
members = ["packages/*"]
EOF
write_pkg "$S8/outer_ws/inner_ws/packages" mid_pkg 'pub fn mid() -> Int { 0 }'
write_pkg "$S8/outer_ws/inner_ws/packages/n" nested_n 'pub fn num() -> Int { 88 }'
cat > "$S8/nest_app/pion.toml" <<'EOF'
[package]
name = "nest_app"
version = "0.1.0"

[dependencies]
nested_n = { path = "../outer_ws/inner_ws/packages/n" }
EOF
cat > "$S8/nest_app/src/main.pion" <<'EOF'
import "nested_n" as n
pub fn main(world : World) -> Int {
  io_println(world, "n=" + n::num().to_string())
  0
}
EOF
PION_CACHE_DIR="$S8/cas_nest" "$PIONC" build -o "$S8/bin_nest" "$S8/nest_app"
[ "$("$S8/bin_nest")" = "n=88" ] || fail "cas_anchor nested workspace mismatch"
PION_CACHE_DIR="$S8/cas_nest" "$PIONC" build --emit-ssa "$S8/nest.ssa" "$S8/nest_app"

python3 -S - "$S8" <<'PY'
import hashlib, os, re, sys
s8 = sys.argv[1]
def h8(sid):
    return hashlib.sha256(sid.encode()).hexdigest()[:8]

# Outward symlink diamond order independence
h_sym_ws = h8("path|ma|ma")
h_phys_shallow = h8("path|../ext_plain/ma|ma")
h_phys = h8("path|../../ext_plain/ma|ma")
ssa_ab = open(os.path.join(s8, "sym_ab.ssa")).read()
ssa_ba = open(os.path.join(s8, "sym_ba.ssa")).read()
assert h_phys in ssa_ab and h_phys in ssa_ba, f"symlink diamond missing physical fallback hash {h_phys}"
assert h_phys_shallow not in ssa_ab and h_phys_shallow not in ssa_ba, f"symlink diamond unexpectedly carried shallow hash {h_phys_shallow}"
assert h_sym_ws not in ssa_ab and h_sym_ws not in ssa_ba, "symlink diamond wrongly anchored to ws_sym"
e_ab = re.findall(r"\[cas\] pkg=ma (HIT|MISS) key=([A-Za-z0-9_]+)", open(os.path.join(s8, "sym_ab.trace")).read())
e_ba = re.findall(r"\[cas\] pkg=ma (HIT|MISS) key=([A-Za-z0-9_]+)", open(os.path.join(s8, "sym_ba.trace")).read())
assert len(e_ab) == 1 and e_ab[0][0] == "MISS" and e_ba == [("HIT", e_ab[0][1])], f"symlink diamond CAS mismatch: ab={e_ab} ba={e_ba}"

# Inward symlink hits ws_lib CAS
ws_a = re.findall(r"\[cas\] pkg=ext_a (HIT|MISS) key=([A-Za-z0-9_]+)", open(os.path.join(s8, "ws_lib.trace")).read())
in_a = re.findall(r"\[cas\] pkg=ext_a (HIT|MISS) key=([A-Za-z0-9_]+)", open(os.path.join(s8, "in_app.trace")).read())
assert in_a == [("HIT", ws_a[0][1])], f"inward symlink missed ws_lib CAS: ws={ws_a} in={in_a}"

# Nested workspace uses nearest inner_ws
h_inner = h8("path|packages/n|nested_n")
h_outer = h8("path|inner_ws/packages/n|nested_n")
nest_ssa = open(os.path.join(s8, "nest.ssa")).read()
assert h_inner in nest_ssa and h_outer not in nest_ssa, f"nested ws did not pick inner_ws ({h_inner} vs {h_outer})"
print(f"  [cas_anchor] P1 symlink diamond (order-independent key={e_ab[0][1]}), inward symlink (HIT {ws_a[0][1]}), nested ws (inner_ws): OK")
PY

# 9. CAS-GIT-REV-1: single-rev git deps drop `rev` from `canon_id` (keeping `source_id`
#    intact for provenance and diagnostics); multi-rev diamonds fall back symmetrically;
#    prod vs `[dev-dependencies]` dual-rev stays isolated.
S9="$TMP_DIR/s9"
mkdir -p "$S9/git_repo/packages/pkg_a/src" "$S9/git_repo/packages/pkg_b/src"
write_pkg "$S9/git_repo/packages/pkg_b" pkg_b 'pub struct BTag { v : Int }
pub fn mk(v : Int) -> BTag { BTag::{ v: v + 10 } }
pub fn get(t : BTag) -> Int { t.v }'
write_pkg "$S9/git_repo/packages/pkg_a" pkg_a 'import "pkg_b" as b
pub fn run(x : Int) -> Int { b::get(b::mk(x)) + 1 }' 'pkg_b = { path = "../pkg_b" }'
git -C "$S9/git_repo" init -q
git -C "$S9/git_repo" config user.name "pion-test"
git -C "$S9/git_repo" config user.email "pion-test@example.com"
git -C "$S9/git_repo" add .
git -C "$S9/git_repo" commit -q -m "rev1"
G9_REV1="$(git -C "$S9/git_repo" rev-parse HEAD)"

# Only edit pkg_a; pkg_b is byte-for-byte unchanged in rev2.
write_pkg "$S9/git_repo/packages/pkg_a" pkg_a 'import "pkg_b" as b
pub fn run(x : Int) -> Int { b::get(b::mk(x)) + 2 }' 'pkg_b = { path = "../pkg_b" }'
git -C "$S9/git_repo" add packages/pkg_a/src/lib.pion
git -C "$S9/git_repo" commit -q -m "rev2 edit pkg_a only"
G9_REV2="$(git -C "$S9/git_repo" rev-parse HEAD)"
G9_URL="https://example.invalid/cas_git_rev.git"
CAS9="$S9/cas"
mkdir -p "$CAS9"
g9_run() {
  env GIT_CONFIG_COUNT=1 \
    GIT_CONFIG_KEY_0="url.file://$S9/git_repo.insteadOf" \
    GIT_CONFIG_VALUE_0="$G9_URL" \
    "$@"
}

# 9a. Single-rev bump rev1 -> rev2: pkg_b keeps canon_id and HITs CAS; provenance records rev2.
write_app_g9() {
  mkdir -p "$1/src"
  cat > "$1/pion.toml" <<EOF
[package]
name = "g9_app"
version = "0.1.0"

[dependencies]
pkg_a = { git = "$G9_URL", rev = "$2", subdir = "packages/pkg_a" }
pkg_b = { git = "$G9_URL", rev = "$2", subdir = "packages/pkg_b" }
EOF
  cat > "$1/src/main.pion" <<'EOF'
import "pkg_a" as a
import "pkg_b" as b
pub fn main(world : World) -> Int {
  io_println(world, "g9=" + a::run(5).to_string() + "," + b::get(b::mk(5)).to_string())
  0
}
EOF
}
write_app_g9 "$S9/app_r1" "$G9_REV1"
write_app_g9 "$S9/app_r2" "$G9_REV2"
g9_run env PION_CACHE_DIR="$CAS9" PION_CAS_TRACE=1 "$PIONC" build -o "$S9/bin_r1" "$S9/app_r1" >"$S9/r1.out" 2>"$S9/r1.trace"
[ "$("$S9/bin_r1")" = "g9=16,15" ] || fail "cas_git_rev 9a rev1 output mismatch"
g9_run env PION_CACHE_DIR="$CAS9" "$PIONC" build --emit-ssa "$S9/r1.ssa" "$S9/app_r1"
g9_run env PION_CACHE_DIR="$CAS9" PION_CAS_TRACE=1 "$PIONC" build -o "$S9/bin_r2" "$S9/app_r2" >"$S9/r2.out" 2>"$S9/r2.trace"
[ "$("$S9/bin_r2")" = "g9=17,15" ] || fail "cas_git_rev 9a rev2 output mismatch"
g9_run env PION_CACHE_DIR="$CAS9" "$PIONC" build --emit-ssa "$S9/r2.ssa" "$S9/app_r2"
"$PIONC" provenance --json "$S9/bin_r2" >"$S9/r2.prov.json"

# 9b. Diamond dual-rev (rev1 + rev2 coexist): distinct canon_ids, runs cleanly, W_DUPLICATE_PACKAGE lists both revs.
mkdir -p "$S9/diamond/src"
cat > "$S9/diamond/pion.toml" <<EOF
[package]
name = "g9_diamond"
version = "0.1.0"

[dependencies]
a1 = { package = "pkg_a", git = "$G9_URL", rev = "$G9_REV1", subdir = "packages/pkg_a" }
a2 = { package = "pkg_a", git = "$G9_URL", rev = "$G9_REV2", subdir = "packages/pkg_a" }
EOF
cat > "$S9/diamond/src/main.pion" <<'EOF'
import "a1"
import "a2"
pub fn main(world : World) -> Int {
  io_println(world, "dm=" + a1::run(5).to_string() + "," + a2::run(5).to_string())
  0
}
EOF
g9_run env PION_CACHE_DIR="$CAS9" "$PIONC" check --json "$S9/diamond" >"$S9/dm.check.json"
g9_run env PION_CACHE_DIR="$CAS9" "$PIONC" build -o "$S9/bin_dm" "$S9/diamond"
[ "$("$S9/bin_dm")" = "dm=16,17" ] || fail "cas_git_rev 9b diamond output mismatch"
g9_run env PION_CACHE_DIR="$CAS9" "$PIONC" build --emit-ssa "$S9/dm.ssa" "$S9/diamond"

# 9c. Prod pins rev1 + [dev-dependencies] pins rev2: prod canon_id & CAS key stay byte-identical to prod-only.
mkdir -p "$S9/prod_only/src" "$S9/prod_dev/src"
cat > "$S9/prod_only/pion.toml" <<EOF
[package]
name = "g9_pd"
version = "0.1.0"

[dependencies]
pkg_a = { git = "$G9_URL", rev = "$G9_REV1", subdir = "packages/pkg_a" }
EOF
cat > "$S9/prod_only/src/main.pion" <<'EOF'
import "pkg_a" as a
pub fn main(world : World) -> Int { io_println(world, "pd=" + a::run(5).to_string()); 0 }
EOF
cat > "$S9/prod_dev/pion.toml" <<EOF
[package]
name = "g9_pd"
version = "0.1.0"

[dependencies]
pkg_a = { git = "$G9_URL", rev = "$G9_REV1", subdir = "packages/pkg_a" }

[dev-dependencies]
pkg_a_new = { package = "pkg_a", git = "$G9_URL", rev = "$G9_REV2", subdir = "packages/pkg_a" }
EOF
cp "$S9/prod_only/src/main.pion" "$S9/prod_dev/src/main.pion"
cat > "$S9/prod_dev/src/app_test.pion" <<'EOF'
import "pkg_a"
import "pkg_a_new"
test "prod_dev_git_iso" {
  assert(pkg_a::run(5) == 16)
  assert(pkg_a_new::run(5) == 17)
}
EOF
CAS9_PD="$S9/cas_pd"
mkdir -p "$CAS9_PD"
g9_run env PION_CACHE_DIR="$CAS9_PD" PION_CAS_TRACE=1 "$PIONC" build -o "$S9/bin_pd_only" "$S9/prod_only" >"$S9/pd_only.out" 2>"$S9/pd_only.trace"
g9_run env PION_CACHE_DIR="$CAS9_PD" "$PIONC" build --emit-ssa "$S9/pd_only.ssa" "$S9/prod_only"
g9_run env PION_CACHE_DIR="$CAS9_PD" PION_CAS_TRACE=1 "$PIONC" test --json "$S9/prod_dev" >"$S9/pd_dev.test.json" 2>"$S9/pd_dev.trace"
g9_run env PION_CACHE_DIR="$CAS9_PD" "$PIONC" build --emit-ssa "$S9/pd_dev.ssa" "$S9/prod_dev"

# 9d. Prod dual-rev (rev1 + rev2) + dev 3rd rev (rev3): `pionc fetch --json` reports
#     exact rev-bearing `canon_id`s for all 3 revs (dev must not claim revless slot).
write_pkg "$S9/git_repo/packages/pkg_a" pkg_a 'import "pkg_b" as b
pub fn run(x : Int) -> Int { b::get(b::mk(x)) + 3 }' 'pkg_b = { path = "../pkg_b" }'
git -C "$S9/git_repo" add packages/pkg_a/src/lib.pion
git -C "$S9/git_repo" commit -q -m "rev3 edit pkg_a only"
G9_REV3="$(git -C "$S9/git_repo" rev-parse HEAD)"
mkdir -p "$S9/prod_dm_dev/src"
cat > "$S9/prod_dm_dev/pion.toml" <<EOF
[package]
name = "g9_pdd"
version = "0.1.0"

[dependencies]
a1 = { package = "pkg_a", git = "$G9_URL", rev = "$G9_REV1", subdir = "packages/pkg_a" }
a2 = { package = "pkg_a", git = "$G9_URL", rev = "$G9_REV2", subdir = "packages/pkg_a" }

[dev-dependencies]
a3 = { package = "pkg_a", git = "$G9_URL", rev = "$G9_REV3", subdir = "packages/pkg_a" }
EOF
cat > "$S9/prod_dm_dev/src/main.pion" <<'EOF'
import "a1"
import "a2"
pub fn main(world : World) -> Int {
  io_println(world, "pdd=" + a1::run(5).to_string() + "," + a2::run(5).to_string())
  0
}
EOF
g9_run env PION_CACHE_DIR="$CAS9" "$PIONC" fetch --json "$S9/prod_dm_dev" >"$S9/pdd.fetch.json"

python3 -S - "$S9" "$G9_URL" "$G9_REV1" "$G9_REV2" "$G9_REV3" <<'PY'
import hashlib, json, os, re, sys
s9, url, r1, r2, r3 = sys.argv[1:6]
def h8(sid):
    return hashlib.sha256(sid.encode()).hexdigest()[:8]
def ev(name, pkg):
    tr = open(os.path.join(s9, name)).read()
    return re.findall(rf"\[cas\] pkg={re.escape(pkg)} (HIT|MISS) key=([A-Za-z0-9_]+)", tr), tr

# 9a checks
ha_rl = h8(f"git|{url}||packages/pkg_a|pkg_a")
hb_rl = h8(f"git|{url}||packages/pkg_b|pkg_b")
ha_r1 = h8(f"git|{url}|{r1}|packages/pkg_a|pkg_a")
ha_r2 = h8(f"git|{url}|{r2}|packages/pkg_a|pkg_a")
hb_r1 = h8(f"git|{url}|{r1}|packages/pkg_b|pkg_b")
hb_r2 = h8(f"git|{url}|{r2}|packages/pkg_b|pkg_b")
ssa1 = open(os.path.join(s9, "r1.ssa")).read()
ssa2 = open(os.path.join(s9, "r2.ssa")).read()
assert ha_rl in ssa1 and hb_rl in ssa1 and ha_r1 not in ssa1 and hb_r1 not in ssa1, "9a r1 did not use revless canon_id"
assert ha_rl in ssa2 and hb_rl in ssa2 and ha_r2 not in ssa2 and hb_r2 not in ssa2, "9a r2 did not use revless canon_id"
b1, t1 = ev("r1.trace", "pkg_b")
b2, t2 = ev("r2.trace", "pkg_b")
assert len(b1) == 1 and b1[0][0] == "MISS", t1
assert b2 == [("HIT", b1[0][1])], f"9a pkg_b did not HIT CAS on rev bump: r1={b1} r2={b2}\n{t2}"
a1, _ = ev("r1.trace", "pkg_a")
a2, _ = ev("r2.trace", "pkg_a")
assert len(a1) == 1 and a1[0][0] == "MISS" and len(a2) == 1 and a2[0][0] == "MISS", f"9a pkg_a expected rebuild: a1={a1} a2={a2}"
prov = json.load(open(os.path.join(s9, "r2.prov.json")))
git_pkgs = {p["name"]: p["source"] for p in prov["packages"] if p["source"]["kind"] == "git"}
assert git_pkgs["pkg_a"]["rev"] == r2 and git_pkgs["pkg_b"]["rev"] == r2, f"9a provenance lost rev2: {git_pkgs}"

# 9b checks
dm_chk = json.load(open(os.path.join(s9, "dm.check.json")))
assert dm_chk["ok"] is True, dm_chk
dups = [w for w in dm_chk.get("warnings", []) if w.get("code") == "W_DUPLICATE_PACKAGE" and w.get("package") == "pkg_a"]
assert len(dups) == 1, f"9b missing W_DUPLICATE_PACKAGE for pkg_a: {dm_chk.get('warnings')}"
srcs = " ".join(dups[0].get("sources", []))
assert f"@{r1[:12]}" in srcs and f"@{r2[:12]}" in srcs, f"9b W_DUPLICATE_PACKAGE missing revs: {dups[0]}"
dm_ssa = open(os.path.join(s9, "dm.ssa")).read()
assert ha_r1 in dm_ssa and ha_r2 in dm_ssa and ha_rl not in dm_ssa, "9b diamond did not fall back symmetrically to rev'd canon_ids"
assert hb_r1 in dm_ssa and hb_r2 in dm_ssa and hb_rl not in dm_ssa, "9b diamond pkg_b did not fall back symmetrically"

# 9c checks
pd_res = json.load(open(os.path.join(s9, "pd_dev.test.json")))
assert pd_res["ok"] is True and pd_res["passed"] == 1 and pd_res["failed"] == 0, pd_res
pd_o_ssa = open(os.path.join(s9, "pd_only.ssa")).read()
pd_d_ssa = open(os.path.join(s9, "pd_dev.ssa")).read()
assert ha_rl in pd_o_ssa and ha_rl in pd_d_ssa and hb_rl in pd_o_ssa and hb_rl in pd_d_ssa, "9c prod did not stay revless"
assert ha_r1 not in pd_d_ssa and ha_r2 not in pd_d_ssa and hb_r1 not in pd_d_ssa and hb_r2 not in pd_d_ssa, "9c dev perturbed prod SSA"
pa_o, _ = ev("pd_only.trace", "pkg_a")
pa_d, td = ev("pd_dev.trace", "pkg_a")
assert len(pa_o) == 1 and pa_o[0][0] == "MISS"
assert ("HIT", pa_o[0][1]) in pa_d, f"9c prod pkg_a did not HIT CAS with dev rev2 present: o={pa_o} d={pa_d}\n{td}"

# 9d checks: prod dual-rev + dev 3rd rev via `pionc fetch --json`
pdd_fetch = json.load(open(os.path.join(s9, "pdd.fetch.json")))
assert pdd_fetch["ok"] is True, pdd_fetch
ha_r3 = h8(f"git|{url}|{r3}|packages/pkg_a|pkg_a")
hb_r3 = h8(f"git|{url}|{r3}|packages/pkg_b|pkg_b")
got_a = {p["canon_id"] for p in pdd_fetch["packages"] if p["name"] == "pkg_a"}
got_b = {p["canon_id"] for p in pdd_fetch["packages"] if p["name"] == "pkg_b"}
exp_a = {f"pkg_a__{ha_r1}", f"pkg_a__{ha_r2}", f"pkg_a__{ha_r3}"}
exp_b = {f"pkg_b__{hb_r1}", f"pkg_b__{hb_r2}", f"pkg_b__{hb_r3}"}
assert got_a == exp_a, f"9d pkg_a canon_ids mismatch: got={got_a} exp={exp_a}"
assert got_b == exp_b, f"9d pkg_b canon_ids mismatch: got={got_b} exp={exp_b}"
print(f"  [cas_git_rev] 9a single-rev HIT ({b1[0][1]}) + prov rev2, 9b diamond fallback + W_DUPLICATE_PACKAGE, 9c prod/dev isolation, 9d fetch 3-rev exact canon_ids: OK")
PY

# 10. Issue #1459: [workspace.overrides] root-only transitive git overrides,
#     subdir preservation, external override ignore, lockfile/--locked consistency,
#     canonical drv_git_repo_key conflict error, W_UNUSED_OVERRIDE, and fix-it text.
OV_DIR="$TMP_DIR/ws_overrides_1459"
OV_CACHE="$TMP_DIR/ws_overrides_cache"
mkdir -p "$OV_DIR" "$OV_CACHE"
KIT_REPO="$OV_DIR/kit_repo"
mkdir -p "$KIT_REPO/kit/src" "$KIT_REPO/kit_extra/src" "$KIT_REPO/unrelated/src"
cat > "$KIT_REPO/kit/pion.toml" <<'EOF'
[package]
name = "kit"
version = "0.1.0"
EOF
cat > "$KIT_REPO/kit/src/lib.pion" <<'EOF'
pub struct Token { n : Int }
pub fn make_token() -> Token { Token::{ n: 11 } }
pub fn token_val(t : Token) -> Int { t.n }
EOF
cat > "$KIT_REPO/kit_extra/pion.toml" <<'EOF'
[package]
name = "kit_extra"
version = "0.1.0"
EOF
cat > "$KIT_REPO/kit_extra/src/lib.pion" <<'EOF'
pub fn extra_val() -> Int { 100 }
EOF
cat > "$KIT_REPO/unrelated/pion.toml" <<'EOF'
[package]
name = "unrelated"
version = "0.1.0"
EOF
cat > "$KIT_REPO/unrelated/src/lib.pion" <<'EOF'
pub fn u() -> Int { 0 }
EOF
git -C "$KIT_REPO" init -q
git -C "$KIT_REPO" config user.email test@example.com
git -C "$KIT_REPO" config user.name test
git -C "$KIT_REPO" add .
git -C "$KIT_REPO" commit -q -m "rev A"
git -C "$KIT_REPO" tag v1
KIT_REV_A="$(git -C "$KIT_REPO" rev-parse HEAD)"

cat > "$KIT_REPO/kit/src/lib.pion" <<'EOF'
pub struct Token { n : Int }
pub fn make_token() -> Token { Token::{ n: 22 } }
pub fn token_val(t : Token) -> Int { t.n }
EOF
cat > "$KIT_REPO/kit_extra/src/lib.pion" <<'EOF'
pub fn extra_val() -> Int { 200 }
EOF
git -C "$KIT_REPO" add .
git -C "$KIT_REPO" commit -q -m "rev B"
git -C "$KIT_REPO" tag v2
KIT_REV_B="$(git -C "$KIT_REPO" rev-parse HEAD)"

# Unused repo for W_UNUSED_OVERRIDE
UNUSED_REPO="$OV_DIR/unused_repo"
mkdir -p "$UNUSED_REPO/src"
cat > "$UNUSED_REPO/pion.toml" <<'EOF'
[package]
name = "unused_dep"
version = "0.1.0"
EOF
cat > "$UNUSED_REPO/src/lib.pion" <<'EOF'
pub fn x() -> Int { 0 }
EOF
git -C "$UNUSED_REPO" init -q
git -C "$UNUSED_REPO" config user.email test@example.com
git -C "$UNUSED_REPO" config user.name test
git -C "$UNUSED_REPO" add .
git -C "$UNUSED_REPO" commit -q -m "init"
UNUSED_REV="$(git -C "$UNUSED_REPO" rev-parse HEAD)"

# External repo widget_ws: inherits kit via { workspace = true }, also declares
# kit_extra in another subdir AND has its own [workspace.overrides] pinning REV_A
# (must be ignored by consumer, and must not force full checkout).
WIDGET_WS_REPO="$OV_DIR/widget_ws_repo"
mkdir -p "$WIDGET_WS_REPO/widget/src"
cat > "$WIDGET_WS_REPO/pion.toml" <<EOF
[workspace]
members = ["widget"]

[workspace.dependencies]
kit = { git = "file://$KIT_REPO", rev = "$KIT_REV_A", subdir = "kit" }

[workspace.overrides]
"file://$KIT_REPO" = { rev = "$KIT_REV_A" }
EOF
cat > "$WIDGET_WS_REPO/widget/pion.toml" <<EOF
[package]
name = "widget"
version = "0.1.0"

[dependencies]
kit = { workspace = true }
kit_extra = { git = "file://$KIT_REPO", rev = "$KIT_REV_A", subdir = "kit_extra" }
EOF
cat > "$WIDGET_WS_REPO/widget/src/lib.pion" <<'EOF'
import "kit"
import "kit_extra"
pub fn use_tok(t : kit::Token) -> Int { kit::token_val(t) + kit_extra::extra_val() }
EOF
git -C "$WIDGET_WS_REPO" init -q
git -C "$WIDGET_WS_REPO" config user.email test@example.com
git -C "$WIDGET_WS_REPO" config user.name test
git -C "$WIDGET_WS_REPO" add .
git -C "$WIDGET_WS_REPO" commit -q -m "widget ws"
WIDGET_WS_REV="$(git -C "$WIDGET_WS_REPO" rev-parse HEAD)"

# External repo widget_direct: direct [dependencies] git URL with `.git` suffix.
ln -s "$KIT_REPO" "$KIT_REPO.git"
WIDGET_DIR_REPO="$OV_DIR/widget_dir_repo"
mkdir -p "$WIDGET_DIR_REPO/src"
cat > "$WIDGET_DIR_REPO/pion.toml" <<EOF
[package]
name = "widget"
version = "0.1.0"

[dependencies]
kit = { git = "file://$KIT_REPO.git", rev = "$KIT_REV_A", subdir = "kit" }
EOF
cat > "$WIDGET_DIR_REPO/src/lib.pion" <<'EOF'
import "kit"
pub fn use_tok(t : kit::Token) -> Int { kit::token_val(t) }
EOF
git -C "$WIDGET_DIR_REPO" init -q
git -C "$WIDGET_DIR_REPO" config user.email test@example.com
git -C "$WIDGET_DIR_REPO" config user.name test
git -C "$WIDGET_DIR_REPO" add .
git -C "$WIDGET_DIR_REPO" commit -q -m "widget direct"
WIDGET_DIR_REV="$(git -C "$WIDGET_DIR_REPO" rev-parse HEAD)"

# 10a: Without override (widget_ws with { workspace = true }) -> E_TYPE_MISMATCH + W_DUPLICATE_PACKAGE + override fix-it
APP_NO_OV="$OV_DIR/app_no_ov"
mkdir -p "$APP_NO_OV/src"
cat > "$APP_NO_OV/pion.toml" <<EOF
[package]
name = "app"
version = "0.1.0"

[dependencies]
kit = { git = "file://$KIT_REPO", rev = "$KIT_REV_B", subdir = "kit" }
widget = { git = "file://$WIDGET_WS_REPO", rev = "$WIDGET_WS_REV", subdir = "widget" }
EOF
cat > "$APP_NO_OV/src/main.pion" <<'EOF'
import "kit"
import "widget"
pub fn main(world : World) -> Int {
  let t = kit::make_token()
  io_println(world, widget::use_tok(t).to_string())
  0
}
EOF
set +e
PION_CACHE_DIR="$OV_CACHE" "$PIONC" check --json "$APP_NO_OV" > "$OV_DIR/no_ov.json" 2> "$OV_DIR/no_ov.err"
NO_OV_RC=$?
set -e
[ "$NO_OV_RC" -ne 0 ] || { echo "FAIL 10a: expected type mismatch without override"; exit 1; }

# 10b: Without override (widget_direct) -> E_TYPE_MISMATCH + W_DUPLICATE_PACKAGE + override fix-it
APP_NO_OV_DIR="$OV_DIR/app_no_ov_dir"
mkdir -p "$APP_NO_OV_DIR/src"
cat > "$APP_NO_OV_DIR/pion.toml" <<EOF
[package]
name = "app"
version = "0.1.0"

[dependencies]
kit = { git = "file://$KIT_REPO", rev = "$KIT_REV_B", subdir = "kit" }
widget = { git = "file://$WIDGET_DIR_REPO", rev = "$WIDGET_DIR_REV" }
EOF
cp "$APP_NO_OV/src/main.pion" "$APP_NO_OV_DIR/src/main.pion"
set +e
PION_CACHE_DIR="$OV_CACHE" "$PIONC" check --json "$APP_NO_OV_DIR" > "$OV_DIR/no_ov_dir.json" 2> "$OV_DIR/no_ov_dir.err"
NO_OV_DIR_RC=$?
set -e
[ "$NO_OV_DIR_RC" -ne 0 ] || { echo "FAIL 10b: expected type mismatch without override"; exit 1; }

# 10c: With [workspace.overrides] on widget_ws (checks { workspace = true }, subdir kept, external override ignored, sparse kept, lockfile, --locked)
APP_OV="$OV_DIR/app_ov"
mkdir -p "$APP_OV/src"
cat > "$APP_OV/pion.toml" <<EOF
[package]
name = "app"
version = "0.1.0"

[dependencies]
kit = { git = "file://$KIT_REPO", rev = "$KIT_REV_B", subdir = "kit" }
widget = { git = "file://$WIDGET_WS_REPO", rev = "$WIDGET_WS_REV", subdir = "widget" }

[workspace.overrides]
"file://$KIT_REPO" = { rev = "$KIT_REV_B" }
EOF
cp "$APP_NO_OV/src/main.pion" "$APP_OV/src/main.pion"
PION_CACHE_DIR="$OV_CACHE" "$PIONC" check --json "$APP_OV" > "$OV_DIR/ov_ws.json" 2> "$OV_DIR/ov_ws.err"
PION_CACHE_DIR="$OV_CACHE" "$PIONC" fetch --json "$APP_OV" > "$OV_DIR/ov_ws_fetch.json" 2> "$OV_DIR/ov_ws_fetch.err"
PION_CACHE_DIR="$OV_CACHE" "$PIONC" run "$APP_OV" > "$OV_DIR/ov_ws.out" 2> "$OV_DIR/ov_ws_run.err"
PION_CACHE_DIR="$OV_CACHE" "$PIONC" check --locked --json "$APP_OV" > "$OV_DIR/ov_ws_locked.json" 2> "$OV_DIR/ov_ws_locked.err"

# Changing override rev without updating pion.lock must fail --locked
cp "$APP_OV/pion.toml" "$OV_DIR/app_ov.toml.bak"
cat > "$APP_OV/pion.toml" <<EOF
[package]
name = "app"
version = "0.1.0"

[dependencies]
kit = { git = "file://$KIT_REPO", rev = "$KIT_REV_B", subdir = "kit" }
widget = { git = "file://$WIDGET_WS_REPO", rev = "$WIDGET_WS_REV", subdir = "widget" }

[workspace.overrides]
"file://$KIT_REPO" = { rev = "$KIT_REV_A" }
EOF
set +e
PION_CACHE_DIR="$OV_CACHE" "$PIONC" check --locked --json "$APP_OV" > "$OV_DIR/ov_locked_fail.json" 2> "$OV_DIR/ov_locked_fail.err"
OV_LOCK_FAIL_RC=$?
set -e
[ "$OV_LOCK_FAIL_RC" -ne 0 ] || { echo "FAIL 10c: changed override must fail --locked"; exit 1; }
mv "$OV_DIR/app_ov.toml.bak" "$APP_OV/pion.toml"

# Tampered pion.lock (same ref = rev:REV_B, wrong rev = REV_A) must fail --locked
sed "s/^rev = \"$KIT_REV_B\"/rev = \"$KIT_REV_A\"/" "$APP_OV/pion.lock" > "$OV_DIR/tampered.lock"
cp "$APP_OV/pion.lock" "$OV_DIR/orig.lock"
cp "$OV_DIR/tampered.lock" "$APP_OV/pion.lock"
set +e
PION_CACHE_DIR="$OV_CACHE" "$PIONC" check --locked --json "$APP_OV" > "$OV_DIR/ov_tamper_fail.json" 2> "$OV_DIR/ov_tamper_fail.err"
OV_TAMPER_RC=$?
set -e
[ "$OV_TAMPER_RC" -ne 0 ] || { echo "FAIL 10c: tampered lock rev must fail --locked"; exit 1; }
mv "$OV_DIR/orig.lock" "$APP_OV/pion.lock"

# 10d: With [workspace.overrides] on widget_direct (.git suffix normalized via drv_git_repo_key)
APP_OV_DIR="$OV_DIR/app_ov_dir"
mkdir -p "$APP_OV_DIR/src"
cat > "$APP_OV_DIR/pion.toml" <<EOF
[package]
name = "app"
version = "0.1.0"

[dependencies]
kit = { git = "file://$KIT_REPO", rev = "$KIT_REV_B", subdir = "kit" }
widget = { git = "file://$WIDGET_DIR_REPO", rev = "$WIDGET_DIR_REV" }

[workspace.overrides]
"file://$KIT_REPO" = { rev = "$KIT_REV_B" }
EOF
cp "$APP_NO_OV/src/main.pion" "$APP_OV_DIR/src/main.pion"
PION_CACHE_DIR="$OV_CACHE" "$PIONC" check --json "$APP_OV_DIR" > "$OV_DIR/ov_dir.json" 2> "$OV_DIR/ov_dir.err"

# 10e: Override using tag = "v2"
APP_OV_TAG="$OV_DIR/app_ov_tag"
mkdir -p "$APP_OV_TAG/src"
cat > "$APP_OV_TAG/pion.toml" <<EOF
[package]
name = "app"
version = "0.1.0"

[dependencies]
kit = { git = "file://$KIT_REPO", rev = "$KIT_REV_B", subdir = "kit" }
widget = { git = "file://$WIDGET_DIR_REPO", rev = "$WIDGET_DIR_REV" }

[workspace.overrides]
"file://$KIT_REPO" = { tag = "v2" }
EOF
cp "$APP_NO_OV/src/main.pion" "$APP_OV_TAG/src/main.pion"
PION_CACHE_DIR="$OV_CACHE" "$PIONC" check --json "$APP_OV_TAG" > "$OV_DIR/ov_tag.json" 2> "$OV_DIR/ov_tag.err"
# Also confirm changing tag override fails --locked.
cat > "$APP_OV_TAG/pion.toml" <<EOF
[package]
name = "app"
version = "0.1.0"

[dependencies]
kit = { git = "file://$KIT_REPO", rev = "$KIT_REV_B", subdir = "kit" }
widget = { git = "file://$WIDGET_DIR_REPO", rev = "$WIDGET_DIR_REV" }

[workspace.overrides]
"file://$KIT_REPO" = { tag = "v1" }
EOF
set +e
PION_CACHE_DIR="$OV_CACHE" "$PIONC" check --locked --json "$APP_OV_TAG" > "$OV_DIR/ov_tag_fail.json" 2> "$OV_DIR/ov_tag_fail.err"
OV_TAG_FAIL_RC=$?
set -e
[ "$OV_TAG_FAIL_RC" -ne 0 ] || { echo "FAIL 10e: changed tag override must fail --locked"; exit 1; }

# 10f: Symlink duplicate drv_git_repo_key conflict error
KIT_LINK="$OV_DIR/kit_link"
ln -s "$KIT_REPO" "$KIT_LINK"
APP_DUP_KEY="$OV_DIR/app_dup_key"
mkdir -p "$APP_DUP_KEY/src"
cat > "$APP_DUP_KEY/pion.toml" <<EOF
[package]
name = "app"
version = "0.1.0"

[dependencies]
kit = { git = "file://$KIT_REPO", rev = "$KIT_REV_B", subdir = "kit" }

[workspace.overrides]
"file://$KIT_REPO" = { rev = "$KIT_REV_B" }
"file://$KIT_LINK" = { rev = "$KIT_REV_A" }
EOF
echo 'pub fn main() -> Int { 0 }' > "$APP_DUP_KEY/src/main.pion"
set +e
PION_CACHE_DIR="$OV_CACHE" "$PIONC" check --json "$APP_DUP_KEY" > "$OV_DIR/ov_dup.json" 2> "$OV_DIR/ov_dup.err"
OV_DUP_RC=$?
set -e
[ "$OV_DUP_RC" -ne 0 ] || { echo "FAIL 10f: duplicate repo key via symlink must fail"; exit 1; }

# 10g: Multi-member workspace W_UNUSED_OVERRIDE (emitted only on full workspace load)
OV_WS="$OV_DIR/multi_ws"
mkdir -p "$OV_WS/uses_kit/src" "$OV_WS/plain_foo/src"
cat > "$OV_WS/pion.toml" <<EOF
[workspace]
members = ["uses_kit", "plain_foo"]

[workspace.overrides]
"file://$KIT_REPO" = { rev = "$KIT_REV_B" }
"file://$UNUSED_REPO" = { rev = "$UNUSED_REV" }
EOF
cat > "$OV_WS/uses_kit/pion.toml" <<EOF
[package]
name = "uses_kit"
version = "0.1.0"
[dependencies]
kit = { git = "file://$KIT_REPO", rev = "$KIT_REV_A", subdir = "kit" }
EOF
cat > "$OV_WS/uses_kit/src/lib.pion" <<'EOF'
import "kit"
pub fn v() -> Int { kit::token_val(kit::make_token()) }
EOF
cat > "$OV_WS/uses_kit/src/main.pion" <<'EOF'
import "kit"
pub fn main(world : World) -> Int {
  io_println(world, kit::token_val(kit::make_token()).to_string())
  0
}
EOF
cat > "$OV_WS/plain_foo/pion.toml" <<'EOF'
[package]
name = "plain_foo"
version = "0.1.0"
EOF
cat > "$OV_WS/plain_foo/src/lib.pion" <<'EOF'
pub fn v() -> Int { 1 }
EOF
PION_CACHE_DIR="$OV_CACHE" "$PIONC" check --json "$OV_WS" > "$OV_DIR/multi_root.json" 2> "$OV_DIR/multi_root.err"
rm -f "$OV_WS/pion.lock"
PION_CACHE_DIR="$OV_CACHE" "$PIONC" check --json "$OV_WS/plain_foo" > "$OV_DIR/multi_foo.json" 2> "$OV_DIR/multi_foo.err"
# 10g(1): explicit_roots (-p) subset silences W_UNUSED_OVERRIDE
PION_CACHE_DIR="$OV_CACHE" "$PIONC" check --json "$OV_WS" -p plain_foo > "$OV_DIR/multi_p_foo.json" 2> "$OV_DIR/multi_p_foo.err"
# 10g(2): single-member load silences W_UNUSED_OVERRIDE while still applying KIT_REV_B override
rm -f "$OV_WS/pion.lock"
PION_CACHE_DIR="$OV_CACHE" "$PIONC" check --json "$OV_WS/uses_kit" > "$OV_DIR/multi_uses_kit.json" 2> "$OV_DIR/multi_uses_kit.err"
PION_CACHE_DIR="$OV_CACHE" "$PIONC" run "$OV_WS/uses_kit" > "$OV_DIR/multi_uses_kit.out" 2> "$OV_DIR/multi_uses_kit_run.err"

# 10g(3): default-members subset silences W_UNUSED_OVERRIDE; --workspace reports it
OV_DM_WS="$OV_DIR/dm_ws"
mkdir -p "$OV_DM_WS/uses_kit/src" "$OV_DM_WS/plain_foo/src"
cat > "$OV_DM_WS/pion.toml" <<EOF
[workspace]
members = ["uses_kit", "plain_foo"]
default-members = ["plain_foo"]

[workspace.overrides]
"file://$KIT_REPO" = { rev = "$KIT_REV_B" }
"file://$UNUSED_REPO" = { rev = "$UNUSED_REV" }
EOF
cp "$OV_WS/uses_kit/pion.toml" "$OV_DM_WS/uses_kit/pion.toml"
cp "$OV_WS/uses_kit/src/lib.pion" "$OV_DM_WS/uses_kit/src/lib.pion"
cp "$OV_WS/plain_foo/pion.toml" "$OV_DM_WS/plain_foo/pion.toml"
cp "$OV_WS/plain_foo/src/lib.pion" "$OV_DM_WS/plain_foo/src/lib.pion"
PION_CACHE_DIR="$OV_CACHE" "$PIONC" check --json "$OV_DM_WS" > "$OV_DIR/dm_partial.json" 2> "$OV_DIR/dm_partial.err"
PION_CACHE_DIR="$OV_CACHE" "$PIONC" check --workspace --json "$OV_DM_WS" > "$OV_DIR/dm_full.json" 2> "$OV_DIR/dm_full.err"

# 10g(4): dev_skipped ([dev-dependencies] skipped on check) silences W_UNUSED_OVERRIDE
OV_DEV_PKG="$OV_DIR/dev_pkg"
mkdir -p "$OV_DEV_PKG/src"
cat > "$OV_DEV_PKG/pion.toml" <<EOF
[package]
name = "dev_pkg"
version = "0.1.0"

[dev-dependencies]
unused_dep = { git = "file://$UNUSED_REPO", rev = "$UNUSED_REV" }

[workspace.overrides]
"file://$UNUSED_REPO" = { rev = "$UNUSED_REV" }
EOF
cat > "$OV_DEV_PKG/src/lib.pion" <<'EOF'
pub fn ok() -> Int { 1 }
EOF
PION_CACHE_DIR="$OV_CACHE" "$PIONC" check --json "$OV_DEV_PKG" > "$OV_DIR/dev_skipped.json" 2> "$OV_DIR/dev_skipped.err"

python3 - "$OV_DIR" "$KIT_REPO" "$KIT_REV_A" "$KIT_REV_B" "$UNUSED_REPO" <<'PY'
import json, os, sys
ov, kit_repo, rev_a, rev_b, unused_repo = sys.argv[1:6]

def load_j(name):
    return json.load(open(os.path.join(ov, name)))

def load_t(name):
    return open(os.path.join(ov, name)).read()

# 10a & 10b: E_TYPE_MISMATCH + W_DUPLICATE_PACKAGE + [workspace.overrides] fix-it (no [workspace.dependencies])
for lbl, jf in [("10a", "no_ov.json"), ("10b", "no_ov_dir.json")]:
    d = load_j(jf)
    assert d["ok"] is False, (lbl, d)
    tm = [x for x in d["diagnostics"] if x.get("code") == "E_TYPE_MISMATCH"]
    assert tm, (lbl, d)
    tm_txt = json.dumps(tm)
    assert "[workspace.overrides]" in tm_txt, (lbl, tm_txt)
    assert "[workspace.dependencies]" not in tm_txt, (lbl, tm_txt)
    dups = [w for w in d.get("warnings", []) if w.get("code") == "W_DUPLICATE_PACKAGE" and w.get("package") == "kit"]
    assert len(dups) == 1, (lbl, d.get("warnings"))
    assert "[workspace.overrides]" in dups[0]["fixit"], (lbl, dups[0])
    assert "[workspace.dependencies]" not in dups[0]["fixit"], (lbl, dups[0])

# 10c: override on widget_ws
d = load_j("ov_ws.json")
assert d["ok"] is True and not d.get("warnings"), d
assert load_t("ov_ws.out").strip() == "222", repr(load_t("ov_ws.out"))
fetch_d = load_j("ov_ws_fetch.json")
assert fetch_d["ok"] is True, fetch_d
widget_entries = [g for g in fetch_d["git"] if g["name"] == "widget"]
assert len(widget_entries) == 1 and "full_checkout" not in widget_entries[0], widget_entries
lock_txt = load_t(os.path.join("app_ov", "pion.lock"))
assert rev_a not in lock_txt and rev_b in lock_txt, lock_txt
assert 'subdir = "kit"' in lock_txt and 'subdir = "kit_extra"' in lock_txt, lock_txt
assert load_j("ov_ws_locked.json")["ok"] is True
assert load_j("ov_locked_fail.json")["ok"] is False
assert load_j("ov_tamper_fail.json")["ok"] is False

# 10d: .git suffix unified
d = load_j("ov_dir.json")
assert d["ok"] is True and not d.get("warnings"), d

# 10e: tag override
d = load_j("ov_tag.json")
assert d["ok"] is True and not d.get("warnings"), d
tag_lock = load_t(os.path.join("app_ov_tag", "pion.lock"))
assert 'ref = "tag:v2"' in tag_lock and rev_b in tag_lock, tag_lock
assert load_j("ov_tag_fail.json")["ok"] is False

# 10f: symlink duplicate repo key error
dup_d = load_j("ov_dup.json")
assert dup_d["ok"] is False and "duplicate [workspace.overrides]" in dup_d["error"] and "line " in dup_d["error"], dup_d

# 10g: W_UNUSED_OVERRIDE JSON + stderr, exit 0 (full workspace load only)
mr = load_j("multi_root.json")
assert mr["ok"] is True, mr
mw = [w for w in mr.get("warnings", []) if w.get("code") == "W_UNUSED_OVERRIDE"]
assert len(mw) == 1 and unused_repo in mw[0]["git"], mw
assert "W_UNUSED_OVERRIDE" in load_t("multi_root.err") and unused_repo in load_t("multi_root.err"), load_t("multi_root.err")

for lbl in ("multi_foo", "multi_p_foo", "multi_uses_kit", "dm_partial", "dev_skipped"):
    jd = load_j(lbl + ".json")
    assert jd["ok"] is True, (lbl, jd)
    ws = [w for w in jd.get("warnings", []) if w.get("code") == "W_UNUSED_OVERRIDE"]
    assert len(ws) == 0, (lbl, ws)
    err = load_t(lbl + ".err")
    assert "W_UNUSED_OVERRIDE" not in err, (lbl, err)

# Single-member load must still apply KIT_REV_B override (token_val == 22, not 11)
assert load_t("multi_uses_kit.out").strip() == "22", repr(load_t("multi_uses_kit.out"))
multi_lock = load_t(os.path.join("multi_ws", "pion.lock"))
assert rev_a not in multi_lock and rev_b in multi_lock, multi_lock

dmf = load_j("dm_full.json")
assert dmf["ok"] is True, dmf
dmw = [w for w in dmf.get("warnings", []) if w.get("code") == "W_UNUSED_OVERRIDE"]
assert len(dmw) == 1 and unused_repo in dmw[0]["git"], dmw
assert "W_UNUSED_OVERRIDE" in load_t("dm_full.err") and unused_repo in load_t("dm_full.err"), load_t("dm_full.err")
print("  [workspace.overrides #1459] 10a-10g: OK")
PY

# 10h (R2 P1-1): local workspace member with [workspace.overrides] (including branch)
# must NOT hijack workspace root, lockfile, { workspace = true }, or check --workspace.
MEM_WS="$OV_DIR/mem_ov_ws"
mkdir -p "$MEM_WS/shared/src" "$MEM_WS/mem_a/src" "$MEM_WS/mem_b/src"
cat > "$MEM_WS/pion.toml" <<'EOF'
[workspace]
members = ["shared", "mem_a", "mem_b"]

[workspace.dependencies]
shared = { path = "shared" }
EOF
cat > "$MEM_WS/shared/pion.toml" <<'EOF'
[package]
name = "shared"
version = "0.1.0"
EOF
cat > "$MEM_WS/shared/src/lib.pion" <<'EOF'
pub fn num() -> Int { 7 }
EOF
cat > "$MEM_WS/mem_a/pion.toml" <<EOF
[package]
name = "mem_a"
version = "0.1.0"

[dependencies]
shared = { workspace = true }
kit = { git = "file://$KIT_REPO", rev = "$KIT_REV_A", subdir = "kit" }

[workspace.overrides]
"file://$KIT_REPO" = { branch = "main" }
EOF
cat > "$MEM_WS/mem_a/src/lib.pion" <<'EOF'
import "shared"
import "kit"
pub fn a() -> Int { shared::num() + kit::token_val(kit::make_token()) }
EOF
cat > "$MEM_WS/mem_b/pion.toml" <<'EOF'
[package]
name = "mem_b"
version = "0.1.0"
EOF
cat > "$MEM_WS/mem_b/src/lib.pion" <<'EOF'
pub fn bad() -> Int { "not-an-int" }
EOF
PION_CACHE_DIR="$OV_CACHE" "$PIONC" check --json "$MEM_WS/mem_a" > "$OV_DIR/mem_a.json" 2> "$OV_DIR/mem_a.err"
[ ! -e "$MEM_WS/mem_a/pion.lock" ] || { echo "FAIL 10h: member hijacked pion.lock"; exit 1; }
[ -f "$MEM_WS/pion.lock" ] || { echo "FAIL 10h: workspace pion.lock missing"; exit 1; }
set +e
PION_CACHE_DIR="$OV_CACHE" "$PIONC" check --workspace --json "$MEM_WS/mem_a" > "$OV_DIR/mem_ws.json" 2> "$OV_DIR/mem_ws.err"
MEM_WS_RC=$?
set -e
[ "$MEM_WS_RC" -ne 0 ] || { echo "FAIL 10h: check --workspace missed sibling mem_b error"; exit 1; }

# 10i (R2 P1-1): standalone package with only [workspace.overrides] is NOT a workspace.
SOLO_OV="$OV_DIR/solo_ov"
mkdir -p "$SOLO_OV/src"
cat > "$SOLO_OV/pion.toml" <<EOF
[package]
name = "solo_ov"
version = "0.1.0"

[workspace.overrides]
"file://$KIT_REPO" = { rev = "$KIT_REV_B" }
EOF
cat > "$SOLO_OV/src/main.pion" <<'EOF'
pub fn main() -> Int { 0 }
EOF
set +e
PION_CACHE_DIR="$OV_CACHE" "$PIONC" check --workspace --json "$SOLO_OV" > "$OV_DIR/solo_ws.json" 2> "$OV_DIR/solo_ws.err"
SOLO_WS_RC=$?
set -e
[ "$SOLO_WS_RC" -ne 0 ] || { echo "FAIL 10i: standalone package accepted --workspace"; exit 1; }
printf '%s\n' '{"id":1}' | PION_CACHE_DIR="$OV_CACHE" "$PIONC" check --server "$SOLO_OV" > "$OV_DIR/solo_srv.json" 2> "$OV_DIR/solo_srv.err"

# 10j (R2 P1-1): external git workspace root with branch override + member with override
# must both be ignored, preserve { workspace = true }, and stay sparse.
EXT_BR_REPO="$OV_DIR/ext_br_repo"
mkdir -p "$EXT_BR_REPO/ext_w/src" "$EXT_BR_REPO/extra_pkg/src"
cat > "$EXT_BR_REPO/pion.toml" <<EOF
[workspace]
members = ["ext_w"]

[workspace.dependencies]
kit = { git = "file://$KIT_REPO", rev = "$KIT_REV_A", subdir = "kit" }

[workspace.overrides]
"file://$KIT_REPO" = { branch = "main" }
EOF
cat > "$EXT_BR_REPO/ext_w/pion.toml" <<EOF
[package]
name = "ext_w"
version = "0.1.0"

[dependencies]
kit = { workspace = true }

[workspace.overrides]
"file://$KIT_REPO" = { rev = "$KIT_REV_A" }
EOF
cat > "$EXT_BR_REPO/ext_w/src/lib.pion" <<'EOF'
import "kit"
pub fn ext_val() -> Int { kit::token_val(kit::make_token()) }
EOF
cat > "$EXT_BR_REPO/extra_pkg/pion.toml" <<'EOF'
[package]
name = "extra_pkg"
version = "0.1.0"
EOF
cat > "$EXT_BR_REPO/extra_pkg/src/lib.pion" <<'EOF'
pub fn unused() -> Int { 0 }
EOF
git -C "$EXT_BR_REPO" init -q
git -C "$EXT_BR_REPO" config user.email test@example.com
git -C "$EXT_BR_REPO" config user.name test
git -C "$EXT_BR_REPO" add .
git -C "$EXT_BR_REPO" commit -q -m "ext branch override"
EXT_BR_REV="$(git -C "$EXT_BR_REPO" rev-parse HEAD)"

APP_EXT_BR="$OV_DIR/app_ext_br"
mkdir -p "$APP_EXT_BR/src"
cat > "$APP_EXT_BR/pion.toml" <<EOF
[package]
name = "app_ext_br"
version = "0.1.0"

[dependencies]
ext_w = { git = "file://$EXT_BR_REPO", rev = "$EXT_BR_REV", subdir = "ext_w" }
EOF
cat > "$APP_EXT_BR/src/main.pion" <<'EOF'
import "ext_w"
pub fn main(world : World) -> Int {
  io_println(world, ext_w::ext_val().to_string())
  0
}
EOF
PION_CACHE_DIR="$OV_CACHE" "$PIONC" check --json "$APP_EXT_BR" > "$OV_DIR/ext_br.json" 2> "$OV_DIR/ext_br.err"
PION_CACHE_DIR="$OV_CACHE" "$PIONC" fetch --json "$APP_EXT_BR" > "$OV_DIR/ext_br_fetch.json" 2> "$OV_DIR/ext_br_fetch.err"

# 10k (R2 P1-2 + P2-1): pack-ci --locks <pion.toml> without pion.lock keeps
# transitive dep added inside overridden rev's subdir; short-hex rev rejects tampered lock.
LEAF_REPO="$OV_DIR/leaf_repo"
mkdir -p "$LEAF_REPO/src"
cat > "$LEAF_REPO/pion.toml" <<'EOF'
[package]
name = "leaf"
version = "0.1.0"
EOF
cat > "$LEAF_REPO/src/lib.pion" <<'EOF'
pub fn leaf_val() -> Int { 300 }
EOF
git -C "$LEAF_REPO" init -q
git -C "$LEAF_REPO" config user.email test@example.com
git -C "$LEAF_REPO" config user.name test
git -C "$LEAF_REPO" add .
git -C "$LEAF_REPO" commit -q -m "leaf init"
LEAF_REV="$(git -C "$LEAF_REPO" rev-parse HEAD)"

PACK_KIT_REPO="$OV_DIR/pack_kit_repo"
mkdir -p "$PACK_KIT_REPO/pkg/src"
cat > "$PACK_KIT_REPO/pkg/pion.toml" <<'EOF'
[package]
name = "pkg"
version = "0.1.0"
EOF
cat > "$PACK_KIT_REPO/pkg/src/lib.pion" <<'EOF'
pub fn p() -> Int { 10 }
EOF
git -C "$PACK_KIT_REPO" init -q
git -C "$PACK_KIT_REPO" config user.email test@example.com
git -C "$PACK_KIT_REPO" config user.name test
git -C "$PACK_KIT_REPO" add .
git -C "$PACK_KIT_REPO" commit -q -m "pkg A"
PACK_REV_A="$(git -C "$PACK_KIT_REPO" rev-parse HEAD)"

cat > "$PACK_KIT_REPO/pkg/pion.toml" <<EOF
[package]
name = "pkg"
version = "0.1.0"

[dependencies]
leaf = { git = "file://$LEAF_REPO", rev = "$LEAF_REV" }
EOF
cat > "$PACK_KIT_REPO/pkg/src/lib.pion" <<'EOF'
import "leaf"
pub fn p() -> Int { 20 + leaf::leaf_val() }
EOF
git -C "$PACK_KIT_REPO" add .
git -C "$PACK_KIT_REPO" commit -q -m "pkg B with leaf"
PACK_REV_B="$(git -C "$PACK_KIT_REPO" rev-parse HEAD)"

OV_PACK_CACHE="$TMP_DIR/ws_ov_pack_cache"
mkdir -p "$OV_PACK_CACHE"
APP_PACK="$OV_DIR/app_pack"
mkdir -p "$APP_PACK/src"
cat > "$APP_PACK/pion.toml" <<EOF
[package]
name = "app_pack"
version = "0.1.0"

[dependencies]
pkg = { git = "file://$PACK_KIT_REPO", rev = "$PACK_REV_A", subdir = "pkg" }

[workspace.overrides]
"file://$PACK_KIT_REPO" = { rev = "$PACK_REV_B" }
EOF
cat > "$APP_PACK/src/main.pion" <<'EOF'
import "pkg"
pub fn main(world : World) -> Int {
  io_println(world, pkg::p().to_string())
  0
}
EOF
PION_CACHE_DIR="$OV_PACK_CACHE" "$PIONC" check --json "$APP_PACK" > "$OV_DIR/pack_chk.json" 2> "$OV_DIR/pack_chk.err"
mv "$APP_PACK/pion.lock" "$OV_DIR/app_pack.lock.bak"
PION_CACHE_DIR="$OV_PACK_CACHE" "$PIONC" cache pack-ci --cache-dir "$OV_PACK_CACHE" --max-mb 0 --locks "$APP_PACK/pion.toml" --json > "$OV_DIR/pack_ci.json" 2> "$OV_DIR/pack_ci.err"
mv "$OV_DIR/app_pack.lock.bak" "$APP_PACK/pion.lock"
PION_CACHE_DIR="$OV_PACK_CACHE" "$PIONC" run --locked --offline "$APP_PACK" > "$OV_DIR/pack_run.out" 2> "$OV_DIR/pack_run.err"

# Short-hex rev prefix mismatch under --locked must fail.
SHORT_B="$(printf '%s' "$PACK_REV_B" | cut -c1-12)"
APP_SHORT="$OV_DIR/app_short"
mkdir -p "$APP_SHORT/src"
cat > "$APP_SHORT/pion.toml" <<EOF
[package]
name = "app_short"
version = "0.1.0"

[dependencies]
pkg = { git = "file://$PACK_KIT_REPO", rev = "$PACK_REV_A", subdir = "pkg" }

[workspace.overrides]
"file://$PACK_KIT_REPO" = { rev = "$SHORT_B" }
EOF
cp "$APP_PACK/src/main.pion" "$APP_SHORT/src/main.pion"
PION_CACHE_DIR="$OV_PACK_CACHE" "$PIONC" check --json "$APP_SHORT" > "$OV_DIR/short_ok.json" 2> "$OV_DIR/short_ok.err"
sed "s/^rev = \"$PACK_REV_B\"/rev = \"$PACK_REV_A\"/" "$APP_SHORT/pion.lock" > "$OV_DIR/short_tampered.lock"
cp "$OV_DIR/short_tampered.lock" "$APP_SHORT/pion.lock"
set +e
PION_CACHE_DIR="$OV_PACK_CACHE" "$PIONC" check --locked --json "$APP_SHORT" > "$OV_DIR/short_fail.json" 2> "$OV_DIR/short_fail.err"
SHORT_FAIL_RC=$?
set -e
[ "$SHORT_FAIL_RC" -ne 0 ] || { echo "FAIL 10k: tampered short-hex override lock must fail --locked"; exit 1; }

python3 - "$OV_DIR" <<'PY'
import json, os, sys
ov = sys.argv[1]
def load_j(name):
    return json.load(open(os.path.join(ov, name)))
def load_t(name):
    return open(os.path.join(ov, name)).read()

# 10h
assert load_j("mem_a.json")["ok"] is True, load_j("mem_a.json")
mw = load_j("mem_ws.json")
assert mw["ok"] is False and ("mem_b" in json.dumps(mw) or "String" in json.dumps(mw)), mw

# 10i
assert load_j("solo_ws.json")["ok"] is False, load_j("solo_ws.json")
srv_lines = [json.loads(line) for line in load_t("solo_srv.json").splitlines() if line.strip()]
srv_resp = [obj for obj in srv_lines if obj.get("id") == 1]
assert len(srv_resp) == 1 and srv_resp[0].get("ok") is True and "virtual workspace" not in json.dumps(srv_lines), srv_lines

# 10j
assert load_j("ext_br.json")["ok"] is True, load_j("ext_br.json")
ef = load_j("ext_br_fetch.json")
ext_e = [g for g in ef["git"] if g["name"] == "ext_w"]
assert len(ext_e) == 1 and "full_checkout" not in ext_e[0], ext_e

# 10k
assert load_j("pack_chk.json")["ok"] is True, load_j("pack_chk.json")
assert load_j("pack_ci.json")["ok"] is True, load_j("pack_ci.json")
assert load_t("pack_run.out").strip() == "320", repr(load_t("pack_run.out"))
assert load_j("short_ok.json")["ok"] is True, load_j("short_ok.json")
sf = load_j("short_fail.json")
assert sf["ok"] is False and "does not match [workspace.overrides]" in sf["error"], sf
print("  [workspace.overrides #1459 R2] 10h-10k: OK")
PY

# 10l (R3 P1): pack-ci --locks with two independent root manifests isolates
# override_revs per manifest (both argument orders keep both leaf_a and leaf_b).
LEAF_A_REPO="$OV_DIR/leaf_a_repo"
mkdir -p "$LEAF_A_REPO/src"
cat > "$LEAF_A_REPO/pion.toml" <<'EOF'
[package]
name = "leaf_a"
version = "0.1.0"
EOF
cat > "$LEAF_A_REPO/src/lib.pion" <<'EOF'
pub fn v() -> Int { 111 }
EOF
git -C "$LEAF_A_REPO" init -q
git -C "$LEAF_A_REPO" config user.email test@example.com
git -C "$LEAF_A_REPO" config user.name test
git -C "$LEAF_A_REPO" add .
git -C "$LEAF_A_REPO" commit -q -m "leaf_a"
LEAF_A_REV="$(git -C "$LEAF_A_REPO" rev-parse HEAD)"

ISOL_REPO="$OV_DIR/isol_repo"
mkdir -p "$ISOL_REPO/pkg/src"
cat > "$ISOL_REPO/pkg/pion.toml" <<EOF
[package]
name = "pkg"
version = "0.1.0"

[dependencies]
leaf_a = { git = "file://$LEAF_A_REPO", rev = "$LEAF_A_REV" }
EOF
cat > "$ISOL_REPO/pkg/src/lib.pion" <<'EOF'
import "leaf_a"
pub fn p() -> Int { leaf_a::v() }
EOF
git -C "$ISOL_REPO" init -q
git -C "$ISOL_REPO" config user.email test@example.com
git -C "$ISOL_REPO" config user.name test
git -C "$ISOL_REPO" add .
git -C "$ISOL_REPO" commit -q -m "isol A with leaf_a"
ISOL_REV_A="$(git -C "$ISOL_REPO" rev-parse HEAD)"

cat > "$ISOL_REPO/pkg/pion.toml" <<EOF
[package]
name = "pkg"
version = "0.1.0"

[dependencies]
leaf = { git = "file://$LEAF_REPO", rev = "$LEAF_REV" }
EOF
cat > "$ISOL_REPO/pkg/src/lib.pion" <<'EOF'
import "leaf"
pub fn p() -> Int { leaf::leaf_val() }
EOF
git -C "$ISOL_REPO" add .
git -C "$ISOL_REPO" commit -q -m "isol B with leaf"
ISOL_REV_B="$(git -C "$ISOL_REPO" rev-parse HEAD)"

APP_LEFT="$OV_DIR/app_left"
APP_RIGHT="$OV_DIR/app_right"
mkdir -p "$APP_LEFT/src" "$APP_RIGHT/src"
cat > "$APP_LEFT/pion.toml" <<EOF
[package]
name = "app_left"
version = "0.1.0"

[dependencies]
pkg = { git = "file://$ISOL_REPO", rev = "$ISOL_REV_A", subdir = "pkg" }

[workspace.overrides]
"file://$ISOL_REPO" = { rev = "$ISOL_REV_B" }
EOF
cat > "$APP_LEFT/src/main.pion" <<'EOF'
import "pkg"
pub fn main(world : World) -> Int {
  io_println(world, pkg::p().to_string())
  0
}
EOF
cat > "$APP_RIGHT/pion.toml" <<EOF
[package]
name = "app_right"
version = "0.1.0"

[dependencies]
pkg = { git = "file://$ISOL_REPO", rev = "$ISOL_REV_A", subdir = "pkg" }
EOF
cp "$APP_LEFT/src/main.pion" "$APP_RIGHT/src/main.pion"

for ord in fwd rev; do
  ISOL_CACHE="$TMP_DIR/ws_ov_isol_$ord"
  mkdir -p "$ISOL_CACHE"
  rm -f "$APP_LEFT/pion.lock" "$APP_RIGHT/pion.lock"
  PION_CACHE_DIR="$ISOL_CACHE" "$PIONC" check --json "$APP_LEFT" > "$OV_DIR/isol_l_chk_$ord.json"
  PION_CACHE_DIR="$ISOL_CACHE" "$PIONC" check --json "$APP_RIGHT" > "$OV_DIR/isol_r_chk_$ord.json"
  mv "$APP_LEFT/pion.lock" "$OV_DIR/isol_l_$ord.lock"
  mv "$APP_RIGHT/pion.lock" "$OV_DIR/isol_r_$ord.lock"
  if [ "$ord" = "fwd" ]; then
    LOCKS_ARG="$APP_LEFT/pion.toml,$APP_RIGHT/pion.toml"
  else
    LOCKS_ARG="$APP_RIGHT/pion.toml,$APP_LEFT/pion.toml"
  fi
  PION_CACHE_DIR="$ISOL_CACHE" "$PIONC" cache pack-ci --cache-dir "$ISOL_CACHE" --max-mb 0 --locks "$LOCKS_ARG" --json > "$OV_DIR/isol_pack_$ord.json"
  mv "$OV_DIR/isol_l_$ord.lock" "$APP_LEFT/pion.lock"
  mv "$OV_DIR/isol_r_$ord.lock" "$APP_RIGHT/pion.lock"
  PION_CACHE_DIR="$ISOL_CACHE" "$PIONC" run --locked --offline "$APP_LEFT" > "$OV_DIR/isol_l_$ord.out"
  PION_CACHE_DIR="$ISOL_CACHE" "$PIONC" run --locked --offline "$APP_RIGHT" > "$OV_DIR/isol_r_$ord.out"
done

# 10m (R3 P1): pack-ci --locks with workspace root + member carrying branch override must succeed.
PION_CACHE_DIR="$OV_CACHE" "$PIONC" cache pack-ci --cache-dir "$OV_CACHE" --max-mb 0 --locks "$MEM_WS/pion.toml,$MEM_WS/mem_a/pion.toml" --json > "$OV_DIR/mem_pack.json"

# 10n (R3 P2): uppercase 10-char and 40-char hex rev overrides survive fetch + check --locked --offline.
UPPER40="$(printf '%s' "$PACK_REV_B" | tr 'a-f' 'A-F')"
UPPER10="$(printf '%s' "$UPPER40" | cut -c1-10)"
for tag in u40 u10; do
  if [ "$tag" = "u40" ]; then UREV="$UPPER40"; else UREV="$UPPER10"; fi
  UDIR="$OV_DIR/app_$tag"
  mkdir -p "$UDIR/src"
  cat > "$UDIR/pion.toml" <<EOF
[package]
name = "app_$tag"
version = "0.1.0"

[dependencies]
pkg = { git = "file://$PACK_KIT_REPO", rev = "$PACK_REV_A", subdir = "pkg" }

[workspace.overrides]
"file://$PACK_KIT_REPO" = { rev = "$UREV" }
EOF
  cp "$APP_PACK/src/main.pion" "$UDIR/src/main.pion"
  PION_CACHE_DIR="$OV_PACK_CACHE" "$PIONC" fetch --json "$UDIR" > "$OV_DIR/${tag}_fetch.json"
  PION_CACHE_DIR="$OV_PACK_CACHE" "$PIONC" check --locked --offline --json "$UDIR" > "$OV_DIR/${tag}_chk.json"
done

python3 - "$OV_DIR" <<'PY'
import json, os, sys
ov = sys.argv[1]
def load_j(name):
    return json.load(open(os.path.join(ov, name)))
def load_t(name):
    return open(os.path.join(ov, name)).read()

for ord in ("fwd", "rev"):
    assert load_j(f"isol_pack_{ord}.json")["ok"] is True, ord
    assert load_t(f"isol_l_{ord}.out").strip() == "300", (ord, load_t(f"isol_l_{ord}.out"))
    assert load_t(f"isol_r_{ord}.out").strip() == "111", (ord, load_t(f"isol_r_{ord}.out"))
assert load_j("mem_pack.json")["ok"] is True, load_j("mem_pack.json")
for tag in ("u40", "u10"):
    assert load_j(f"{tag}_fetch.json")["ok"] is True, load_j(f"{tag}_fetch.json")
    assert load_j(f"{tag}_chk.json")["ok"] is True, load_j(f"{tag}_chk.json")
print("  [workspace.overrides #1459 R3] 10l-10n: OK")
PY

# 10o (R4 P1): pack-ci --locks <member>/pion.toml alone expands { workspace = true }
# git deps with subdir (with root pion.lock, without root pion.lock, and paired in
# both orders with an independent app that has no override).
WS_MEM_OV="$OV_DIR/ws_mem_ov"
mkdir -p "$WS_MEM_OV/member/src"
cat > "$WS_MEM_OV/pion.toml" <<EOF
[workspace]
members = ["member"]

[workspace.dependencies]
pkg = { git = "file://$ISOL_REPO", rev = "$ISOL_REV_A", subdir = "pkg" }

[workspace.overrides]
"file://$ISOL_REPO" = { rev = "$ISOL_REV_B" }
EOF
cat > "$WS_MEM_OV/member/pion.toml" <<'EOF'
[package]
name = "member"
version = "0.1.0"

[dependencies]
pkg = { workspace = true }
EOF
cat > "$WS_MEM_OV/member/src/main.pion" <<'EOF'
import "pkg"
pub fn main(world : World) -> Int {
  io_println(world, pkg::p().to_string())
  0
}
EOF

# 10o(a): member/pion.toml alone with root pion.lock present.
WSM_CACHE_A="$TMP_DIR/ws_ov_wsm_a"
mkdir -p "$WSM_CACHE_A"
rm -f "$WS_MEM_OV/pion.lock" "$WS_MEM_OV/member/pion.lock"
PION_CACHE_DIR="$WSM_CACHE_A" "$PIONC" check --json "$WS_MEM_OV/member" > "$OV_DIR/wsm_a_chk.json"
PION_CACHE_DIR="$WSM_CACHE_A" "$PIONC" cache pack-ci --cache-dir "$WSM_CACHE_A" --max-mb 0 --locks "$WS_MEM_OV/member/pion.toml" --json > "$OV_DIR/wsm_a_pack.json"
PION_CACHE_DIR="$WSM_CACHE_A" "$PIONC" run --locked --offline "$WS_MEM_OV/member" > "$OV_DIR/wsm_a.out"

# 10o(b): member/pion.toml alone with root pion.lock temporarily moved away.
WSM_CACHE_B="$TMP_DIR/ws_ov_wsm_b"
mkdir -p "$WSM_CACHE_B"
rm -f "$WS_MEM_OV/pion.lock" "$WS_MEM_OV/member/pion.lock"
PION_CACHE_DIR="$WSM_CACHE_B" "$PIONC" check --json "$WS_MEM_OV/member" > "$OV_DIR/wsm_b_chk.json"
mv "$WS_MEM_OV/pion.lock" "$OV_DIR/wsm_b.lock"
PION_CACHE_DIR="$WSM_CACHE_B" "$PIONC" cache pack-ci --cache-dir "$WSM_CACHE_B" --max-mb 0 --locks "$WS_MEM_OV/member/pion.toml" --json > "$OV_DIR/wsm_b_pack.json"
mv "$OV_DIR/wsm_b.lock" "$WS_MEM_OV/pion.lock"
PION_CACHE_DIR="$WSM_CACHE_B" "$PIONC" run --locked --offline "$WS_MEM_OV/member" > "$OV_DIR/wsm_b.out"

# 10o(c): member/pion.toml paired with independent non-overridden app in both orders (no lockfiles during pack-ci).
for ord in fwd rev; do
  WSM_CACHE_C="$TMP_DIR/ws_ov_wsm_c_$ord"
  mkdir -p "$WSM_CACHE_C"
  rm -f "$WS_MEM_OV/pion.lock" "$WS_MEM_OV/member/pion.lock" "$APP_RIGHT/pion.lock"
  PION_CACHE_DIR="$WSM_CACHE_C" "$PIONC" check --json "$WS_MEM_OV/member" > "$OV_DIR/wsm_c_m_chk_$ord.json"
  PION_CACHE_DIR="$WSM_CACHE_C" "$PIONC" check --json "$APP_RIGHT" > "$OV_DIR/wsm_c_o_chk_$ord.json"
  mv "$WS_MEM_OV/pion.lock" "$OV_DIR/wsm_c_m_$ord.lock"
  mv "$APP_RIGHT/pion.lock" "$OV_DIR/wsm_c_o_$ord.lock"
  if [ "$ord" = "fwd" ]; then
    LOCKS_ARG="$WS_MEM_OV/member/pion.toml,$APP_RIGHT/pion.toml"
  else
    LOCKS_ARG="$APP_RIGHT/pion.toml,$WS_MEM_OV/member/pion.toml"
  fi
  PION_CACHE_DIR="$WSM_CACHE_C" "$PIONC" cache pack-ci --cache-dir "$WSM_CACHE_C" --max-mb 0 --locks "$LOCKS_ARG" --json > "$OV_DIR/wsm_c_pack_$ord.json"
  mv "$OV_DIR/wsm_c_m_$ord.lock" "$WS_MEM_OV/pion.lock"
  mv "$OV_DIR/wsm_c_o_$ord.lock" "$APP_RIGHT/pion.lock"
  PION_CACHE_DIR="$WSM_CACHE_C" "$PIONC" run --locked --offline "$WS_MEM_OV/member" > "$OV_DIR/wsm_c_m_$ord.out"
  PION_CACHE_DIR="$WSM_CACHE_C" "$PIONC" run --locked --offline "$APP_RIGHT" > "$OV_DIR/wsm_c_o_$ord.out"
done

python3 - "$OV_DIR" "$WS_MEM_OV" <<'PY'
import json, os, sys
ov, wsm = sys.argv[1], sys.argv[2]
def load_j(name):
    return json.load(open(os.path.join(ov, name)))
def load_t(name):
    return open(os.path.join(ov, name)).read()

assert not os.path.exists(os.path.join(wsm, "member", "pion.lock"))
for tag in ("a", "b"):
    assert load_j(f"wsm_{tag}_chk.json")["ok"] is True, tag
    assert load_j(f"wsm_{tag}_pack.json")["ok"] is True, tag
    assert load_t(f"wsm_{tag}.out").strip() == "300", (tag, load_t(f"wsm_{tag}.out"))
for ord in ("fwd", "rev"):
    assert load_j(f"wsm_c_m_chk_{ord}.json")["ok"] is True, ord
    assert load_j(f"wsm_c_o_chk_{ord}.json")["ok"] is True, ord
    assert load_j(f"wsm_c_pack_{ord}.json")["ok"] is True, ord
    assert load_t(f"wsm_c_m_{ord}.out").strip() == "300", (ord, load_t(f"wsm_c_m_{ord}.out"))
    assert load_t(f"wsm_c_o_{ord}.out").strip() == "111", (ord, load_t(f"wsm_c_o_{ord}.out"))
print("  [workspace.overrides #1459 R4] 10o: OK")
PY

echo "p32d_external_ws_dep: ALL PASSED (nested, sibling, single, orphan x2, git, symlinked member, check --server reload, cas_anchor, cas_git_rev, workspace.overrides)"
