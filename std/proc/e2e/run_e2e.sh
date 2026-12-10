#!/bin/sh
set -eu

# std/proc E2E:
# 1. (all platforms) std/proc/e2e/app: exec_replace (same PID on POSIX, cwd /
#    env / stdio / exit code), spawn_detached outliving its parent with
#    redirected files and stopped by PID, byte-exact Stdio redirection,
#    new_process_group, every child_spawn child leading its own process group
#    (200 children, PION_PROC_E2E_STRESS=<n> for a stress run; see
#    scripts/e2e-stress-env.sh), PID operations on exited / foreign PIDs,
#    look_path; output (multi-MiB interleaved stdout / stderr, stdin written while
#    reading, max_bytes, a timeout ending a process tree), signal
#    dispositions and masks in children, a CLI exiting 127 / 126 / the
#    child's status, child_wait_event (PION_PROC_E2E_REPEAT rounds of its
#    exit / signal / timeout races, 1 unless set; see scripts/e2e-stress-env.sh).
# 2. (POSIX) streaming Child + PtyChild + kill_tree + ASan/LSan + fd-leak
#    conservation regression.
PIONC="${1:-}"
if [ -z "$PIONC" ] || [ ! -x "$PIONC" ]; then
  echo "usage: $0 <path-to-pionc>" >&2
  exit 1
fi

case "${PION_PROC_E2E_STRESS:-200}" in
  '' | *[!0-9]*) echo "PION_PROC_E2E_STRESS must be a positive integer, got '${PION_PROC_E2E_STRESS:-}'" >&2; exit 1 ;;
esac
# Decimal, without leading zeros (the app echoes the count it parsed).
GROUPS_N=$(printf '%s' "${PION_PROC_E2E_STRESS:-200}" | sed 's/^0*//')
if [ -z "$GROUPS_N" ]; then
  echo "PION_PROC_E2E_STRESS must be a positive integer, got '${PION_PROC_E2E_STRESS:-}'" >&2
  exit 1
fi
export PION_PROC_E2E_STRESS="$GROUPS_N"

ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)

# Every Child is reaped in one function, reap_now (proc_posix.c), so that
# kill_group_on_reap holds on every path that reaps: `waitpid(` may appear
# elsewhere only in the launch paths that reap a child before it has a handle.
bad=$(awk '/^[A-Za-z].*\(/ { fn = $0; sub(/\(.*/, "", fn); sub(/.*[ *]/, "", fn) }
  /waitpid\(/ && $0 !~ /^ *\*/ && fn !~ /^(reap_now|spawn_core|pion_proc_pty_spawn|pion_proc_spawn_detached)$/ { print FILENAME ":" NR ": " fn }' \
  "$ROOT_DIR/std/proc/csrc/proc_posix.c")
if [ -n "$bad" ]; then
  echo "[FAIL] waitpid outside reap_now (reap through reap_now so kill_group_on_reap applies):" >&2
  echo "$bad" >&2
  exit 1
fi
echo "[PASS] std/proc reaps every Child in reap_now"
CC_BIN="${CC:-cc}"
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

# err_buf holds an ioerr record (kind, code, then the text): std/proc's Pion
# side reads it only through take_err / take_msg, never as a C string.
if grep -n 'cstr_to_str(err_buf' "$ROOT_DIR/std/proc/proc.pion"; then
  echo "FAIL: std/proc reads an ioerr record as a C string (use take_err / take_msg)" >&2
  exit 1
fi

APP_START=$(date +%s)
APP="$TMP_DIR/proc_app_e2e.exe"
"$PIONC" build -o "$APP" "$ROOT_DIR/std/proc/e2e/app"
mkdir -p "$TMP_DIR/app"
APP_OUT=$("$APP" drive "$TMP_DIR/app" </dev/null 2>"$TMP_DIR/app_stderr.txt" | tr -d '\r') || {
  echo "FAIL: std/proc app e2e driver exited non-zero" >&2
  printf '%s\n' "$APP_OUT" >&2
  cat "$TMP_DIR/app_stderr.txt" >&2
  exit 1
}
if [ "$APP_OUT" != "std_proc_app_e2e ok" ] || [ -s "$TMP_DIR/app_stderr.txt" ]; then
  echo "FAIL: std/proc app e2e output mismatch (stdout / stderr must hold only the ok line)" >&2
  printf 'stdout:\n%s\nstderr:\n' "$APP_OUT" >&2
  cat "$TMP_DIR/app_stderr.txt" >&2
  exit 1
fi
case "$(uname -s)" in
  MINGW* | MSYS* | CYGWIN*) GROUPS_DONE="" ;;
  *) GROUPS_DONE=" $GROUPS_N child_spawn groups + setpgid failure," ;;
esac
echo "[PASS] std/proc app e2e (exec_replace, spawn_detached, Stdio redirection, new_process_group,$GROUPS_DONE pid_*, look_path; output, signals in children, shell 127 / 126, child_wait_event races x${PION_PROC_E2E_REPEAT:-1}) in $(( $(date +%s) - APP_START ))s"

case "$(uname -s)" in
  MINGW*|MSYS*|CYGWIN*)
    echo "PASS: std/proc E2E (Windows: app e2e only)"
    exit 0
    ;;
esac

APP_DIR="$TMP_DIR/proc_e2e_app"
mkdir -p "$APP_DIR/src"

cat > "$APP_DIR/pion.toml" <<EOF
[package]
name = "proc_e2e_app"
version = "0.1.0"

[dependencies]
proc = { path = "$ROOT_DIR/std/proc" }
EOF

cat > "$APP_DIR/src/main.pion" <<'EOF'
import "proc"

fn count_open_fds(w : World) -> Int {
  let linux_fds = fs_list_dir(w, "/proc/self/fd")
  if linux_fds.length() > 0 {
    return linux_fds.length()
  }
  let mac_fds = fs_list_dir(w, "/dev/fd")
  mac_fds.length()
}

fn drain_out(w : World, c : proc::Child) -> String {
  let sb = StringBuilder()
  while true {
    match proc::child_read_stdout(w, c, 4096) {
      Ok(proc::ReadChunk::Data(b)) => sb.write_string(b.to_string())
      Ok(proc::ReadChunk::Eof) => break
      Ok(proc::ReadChunk::Timeout) => ()
      Err(e) => panic("child_read_stdout: " + e.message)
    }
  }
  sb.to_string()
}

fn drain_pty(w : World, p : proc::PtyChild) -> String {
  let sb = StringBuilder()
  while true {
    match proc::pty_read(w, p, 4096) {
      Ok(proc::ReadChunk::Data(b)) => sb.write_string(b.to_string())
      Ok(proc::ReadChunk::Eof) => break
      Ok(proc::ReadChunk::Timeout) => ()
      Err(e) => panic("pty_read: " + e.message)
    }
  }
  sb.to_string()
}

fn run_cycle(w : World, iter : Int) -> Unit {
  // 1. Streaming Child with stdin + stdout + stderr + Channel worker
  let c = match proc::child_spawn(w, ["/bin/sh", "-c", "cat; printf 'err_%d\n' 1 >&2"], proc::spawn_options()) {
    Ok(ch) => ch
    Err(e) => panic("spawn failed: " + e.message)
  }
  let msg = "iter_" + iter.to_string() + "\n"
  match proc::child_write_stdin_str(w, c, msg) {
    Ok(_) => ()
    Err(e) => panic("write_stdin: " + e.message)
  }
  proc::child_close_stdin(w, c)
  let ch : Channel[String] = Channel::new(8)
  scope(w, fn(sc : Scope) -> Unit {
    spawn(sc, fn() -> Unit {
      let child = move c
      let out = drain_out(w, child)
      let mut err_seen = false
      while true {
        match proc::child_read_stderr(w, child, 1024) {
          Ok(proc::ReadChunk::Data(b)) =>
            if b.to_string().contains("err_1") {
              err_seen = true
            }
          Ok(proc::ReadChunk::Eof) => break
          Ok(proc::ReadChunk::Timeout) => ()
          Err(e) => panic("read_stderr: " + e.message)
        }
      }
      if !err_seen {
        panic("missing stderr")
      }
      let _ = proc::child_wait(w, child)
      proc::child_close(w, child)
      proc::child_close(w, child)
      let _ = ch.send(out)
      ch.close()
    })
    match ch.recv() {
      Some(s) =>
        if !s.contains("iter_" + iter.to_string()) {
          panic("stream mismatch: " + s)
        }
      None => panic("missing streamed output")
    }
  })

  // 2. Child tree kill (grandchild cleanup)
  let ct = match proc::child_spawn(w, ["/bin/sh", "-c", "sleep 30 & echo rdy; wait"], proc::spawn_options()) {
    Ok(x) => x
    Err(e) => panic("spawn tree: " + e.message)
  }
  let mut rdy = false
  let mut tries = 0
  while !rdy && tries < 40 {
    match proc::child_read_stdout_timeout(w, ct, 1024, 100) {
      Ok(proc::ReadChunk::Data(b)) =>
        if b.to_string().contains("rdy") {
          rdy = true
        }
      Ok(proc::ReadChunk::Timeout) => ()
      _ => break
    }
    tries = tries + 1
  }
  if !rdy {
    panic("tree did not become ready")
  }
  let _ = proc::child_kill_tree(w, ct)
  match proc::child_wait(w, ct) {
    Ok(proc::ExitStatus::Signaled(9)) => ()
    _ => panic("expected Signaled(9)")
  }
  proc::child_close(w, ct)

  // 3. PTY spawn + resize + write + clean EOF
  let p = match proc::pty_spawn(w, ["/bin/sh", "-c", "stty size; read ln; echo P:$ln; stty size"], 88, 26, proc::spawn_options()) {
    Ok(x) => x
    Err(e) => panic("pty_spawn: " + e.message)
  }
  let psb = StringBuilder()
  let mut pinit = false
  let mut ptries = 0
  while !pinit && ptries < 40 {
    match proc::pty_read_timeout(w, p, 4096, 100) {
      Ok(proc::ReadChunk::Data(b)) => {
        psb.write_string(b.to_string())
        if psb.to_string().contains("26 88") {
          pinit = true
        }
      }
      Ok(proc::ReadChunk::Timeout) => ()
      _ => break
    }
    ptries = ptries + 1
  }
  if !pinit {
    panic("pty init size missing: " + psb.to_string())
  }
  match proc::pty_resize(w, p, 110, 35) {
    Ok(_) => ()
    Err(e) => panic("pty_resize: " + e.message)
  }
  match proc::pty_write_str(w, p, "hi\n") {
    Ok(_) => ()
    Err(e) => panic("pty_write_str: " + e.message)
  }
  psb.write_string(drain_pty(w, p))
  let pout = psb.to_string()
  if !pout.contains("P:hi") || !pout.contains("35 110") {
    panic("pty output mismatch: " + pout)
  }
  let _ = proc::pty_wait(w, p)
  proc::pty_close(w, p)
  proc::pty_close(w, p)
}

extern "C" fn c_unreaped() -> Int = "pion_proc_test_unreaped"

// 4. Second-generation failure paths: every launch error, a size limit and a
// timeout must leave no descriptor and no zombie behind.
fn run_failures(w : World) -> Unit {
  let gone = "/nonexistent/pion-proc-e2e-missing"
  if proc::start(w, [gone], proc::spawn_options()) is Ok(_) {
    panic("start of a missing program")
  }
  let bad_cwd = proc::SpawnOptions::{ ..proc::spawn_options(), cwd: gone }
  if proc::output(w, ["/bin/sh", "-c", "exit 0"], bad_cwd, proc::output_options()) is Ok(_) {
    panic("output with a missing cwd")
  }
  if proc::start(w, ["/etc/hosts"], proc::SpawnOptions::{ ..proc::spawn_options(), stdout: proc::Stdio::Pipe, stderr: proc::Stdio::Pipe }) is Ok(_) {
    panic("start of a non-executable file")
  }
  if proc::spawn_detached(w, [gone], proc::spawn_options()) is Ok(_) {
    panic("spawn_detached of a missing program")
  }
  if proc::exec_replace(w, [gone], proc::SpawnOptions::{ ..proc::spawn_options(), cwd: "/" }) is Ok(_) {
    panic("exec_replace of a missing program")
  }
  let big = proc::OutputOptions::{ ..proc::output_options(), max_bytes: 1000 }
  if proc::output(w, ["/bin/sh", "-c", "while :; do echo yyyyyyyyyyyyyyy; done"], proc::spawn_options(), big) is Ok(_) {
    panic("output past max_bytes")
  }
  let slow = proc::OutputOptions::{ ..proc::output_options(), timeout_ms: 100 }
  // `exec`: without new_process_group only the child is killed, so a
  // backgrounded grandchild would outlive the test.
  if proc::output(w, ["/bin/sh", "-c", "exec sleep 30"], proc::spawn_options(), slow) is Ok(_) {
    panic("output past its timeout")
  }
  let c = match proc::start(w, ["/bin/sh", "-c", "exec sleep 30"], proc::spawn_options()) {
    Ok(c) => c
    Err(e) => panic("start sleeper: " + e.message)
  }
  if !(proc::child_wait_event(w, c, 10) is Ok(proc::WaitEvent::Timeout)) {
    panic("child_wait_event timeout")
  }
  if !(proc::child_terminate(w, c, 1000) is Ok(_)) {
    panic("child_terminate")
  }
  proc::child_close(w, c)
}

pub fn main(world : World) -> Int {
  // Warm up one cycle so any one-time OS/thread state is initialized
  run_cycle(world, 0)
  run_failures(world)
  let fd_before = count_open_fds(world)
  let mut i = 1
  while i <= 6 {
    run_cycle(world, i)
    run_failures(world)
    i = i + 1
  }
  let fd_after = count_open_fds(world)
  if fd_before > 0 && fd_after != fd_before {
    panic("fd leak detected: before=" + fd_before.to_string() + " after=" + fd_after.to_string())
  }
  if c_unreaped() != 0 {
    panic("a child was left unreaped (zombie)")
  }
  io_println(world, "std_proc_e2e ok fds=" + fd_before.to_string() + "->" + fd_after.to_string())
  0
}
EOF

echo "=== std/proc E2E: Native Release ==="
"$PIONC" build --release -o "$TMP_DIR/proc_e2e_rel" "$APP_DIR"
REL_OUT=$("$TMP_DIR/proc_e2e_rel")
echo "std/proc native release -> $REL_OUT"
echo "$REL_OUT" | grep -q "^std_proc_e2e ok "

echo "=== std/proc E2E: ASan/LSan (0 leak / 0 UAF / fd conservation) ==="
if "$CC_BIN" -fsanitize=address -x c - -o "$TMP_DIR/asan_probe" >/dev/null 2>&1 <<'CEOF'
int main(void) { return 0; }
CEOF
then
  CC="$CC_BIN" sh "$ROOT_DIR/scripts/san-rt.sh" address "$TMP_DIR/libpionrt_asan.a"
  cat > "$TMP_DIR/asan-cc" <<CEOF
#!/bin/sh
exec "$CC_BIN" -fsanitize=address -fno-omit-frame-pointer "\$@"
CEOF
  chmod +x "$TMP_DIR/asan-cc"
  CC="$TMP_DIR/asan-cc" PION_RT_LIB="$TMP_DIR/libpionrt_asan.a" PION_CACHE_DIR="$TMP_DIR/cas_asan" \
    "$PIONC" build --release -o "$TMP_DIR/proc_e2e_asan" "$APP_DIR"
  ASAN_OPTS="halt_on_error=1"
  if [ "$(uname -s)" = "Linux" ]; then
    ASAN_OPTS="detect_leaks=1:halt_on_error=1"
  fi
  ASAN_OUT=$(ASAN_OPTIONS="$ASAN_OPTS" "$TMP_DIR/proc_e2e_asan")
  echo "std/proc ASan/LSan -> $ASAN_OUT"
  echo "$ASAN_OUT" | grep -q "^std_proc_e2e ok "
else
  echo "NOTE: ASan unavailable on this toolchain; skipping ASan/LSan step"
fi

echo "PASS: std/proc E2E (Child + PtyChild + kill_tree + MT Channel + ASan/LSan + fd conservation)"
