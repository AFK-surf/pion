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
python3 - "$PIONC" "$S1" <<'PY'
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
    sleep 60 &
    child_pid=$!
    if [ -n "${FAKE_GIT_CHILD_PIDS:-}" ]; then
      printf '%s\n' "$child_pid" >> "$FAKE_GIT_CHILD_PIDS"
    fi
    wait
    exit 128
    ;;
  hang_once_then_ok)
    if [ "$count" -eq 1 ]; then
      sleep 60 &
      child_pid=$!
      if [ -n "${FAKE_GIT_CHILD_PIDS:-}" ]; then
        printf '%s\n' "$child_pid" >> "$FAKE_GIT_CHILD_PIDS"
      fi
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

# 7f. Hard wall-clock timeout: hung git + descendant process group killed cleanly
#     across all 3 attempts within < 5s, with zero orphan child processes left.
write_app "$S7/app_hang_all" "a = { git = \"file://$S7/lib_repo\", rev = \"$S7_REV\" }"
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
  export FAKE_GIT_CHILD_PIDS="$S7/pids_hang_all"
  export PATH="$S7/fakebin:$PATH"
  cd "$S7/app_hang_all" && "$PIONC" check 2>&1
)"
rc=$?
set -e
t1="$(date +%s)"
elapsed=$((t1 - t0))
[ "$rc" -ne 0 ] || fail "git_timeout_hang_all: expected failure, got rc=0: $err"
[ "$elapsed" -lt 5 ] || fail "git_timeout_hang_all: took ${elapsed}s (>= 5s): $err"
printf '%s' "$err" | grep -q 'timed out after 400ms' ||
  fail "git_timeout_hang_all: expected 'timed out after 400ms' in error: $err"
cnt="$(cat "$S7/count_hang_all")"
[ "$cnt" = "3" ] || fail "git_timeout_hang_all: expected fetch count 3, got '$cnt'"
[ -s "$S7/pids_hang_all" ] || fail "git_timeout_hang_all: child pid file missing/empty"
while IFS= read -r cpid; do
  [ -n "$cpid" ] || continue
  if kill -0 "$cpid" 2>/dev/null; then
    kill -9 "$cpid" 2>/dev/null || true
    fail "git_timeout_hang_all: orphan descendant pid $cpid still alive after timeout"
  fi
done < "$S7/pids_hang_all"
echo "  [git_resilience] hard wall-clock timeout fail-fast + process-group cleanup (${elapsed}s, 3 attempts): OK"

# 7g. Hard wall-clock timeout recovery: attempt 1 hangs and is killed, attempt 2 succeeds.
write_app "$S7/app_hang_recover" "a = { git = \"file://$S7/lib_repo\", rev = \"$S7_REV\" }"
t0="$(date +%s)"
out="$(
  unset GIT_HTTP_LOW_SPEED_LIMIT GIT_HTTP_LOW_SPEED_TIME
  export PION_CACHE_DIR="$S7/cas_hang_recover"
  export PION_GIT_TIMEOUT_MS=400
  export PION_GIT_RETRY_BACKOFF_MS=0
  export REAL_GIT="$REAL_GIT"
  export FAKE_GIT_MODE=hang_once_then_ok
  export FAKE_GIT_COUNT_FILE="$S7/count_hang_recover"
  export FAKE_GIT_CHILD_PIDS="$S7/pids_hang_recover"
  export PATH="$S7/fakebin:$PATH"
  cd "$S7/app_hang_recover" && "$PIONC" check --json
)" || fail "git_timeout_hang_recover: pionc check failed: $out"
t1="$(date +%s)"
elapsed=$((t1 - t0))
[ "$elapsed" -lt 5 ] || fail "git_timeout_hang_recover: took ${elapsed}s (>= 5s)"
printf '%s' "$out" | grep -q '"ok":true' || fail "git_timeout_hang_recover: not ok: $out"
cnt="$(cat "$S7/count_hang_recover")"
[ "$cnt" = "2" ] || fail "git_timeout_hang_recover: expected fetch count 2, got '$cnt'"
[ -s "$S7/pids_hang_recover" ] || fail "git_timeout_hang_recover: child pid file missing/empty"
while IFS= read -r cpid; do
  [ -n "$cpid" ] || continue
  if kill -0 "$cpid" 2>/dev/null; then
    kill -9 "$cpid" 2>/dev/null || true
    fail "git_timeout_hang_recover: orphan descendant pid $cpid still alive after retry"
  fi
done < "$S7/pids_hang_recover"
echo "  [git_resilience] hard wall-clock timeout retry recovery (${elapsed}s, 2 attempts): OK"

# 7h. Real git against a local TCP blackhole listener (accepts connection, never
#     sends bytes): must abort via hard wall-clock timeout well before libcurl's
#     30s low-speed timer.
if command -v python3 >/dev/null 2>&1; then
  BH_PORT_FILE="$S7/bh_port"
  python3 - "$BH_PORT_FILE" <<'PYEOF' &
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

echo "p32d_external_ws_dep: ALL PASSED (nested, sibling, single, orphan x2, git, symlinked member, check --server reload)"
