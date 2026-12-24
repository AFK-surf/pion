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
#    conservation regression; a PTY child that never reads (pty_write_timeout
#    ends TimedOut, a blocked pty_write is released, kill_group_on_reap ends
#    the grandchild on the reap).
# 3. (POSIX) job control: a command in its parent's process group reads the
#    terminal, one in a group of its own stops (SIGTTIN) and ends once its
#    group is orphaned; a stopped kill_group_on_reap child is alive, not exited.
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
# Darwin's waitid() reports a stopped child even when only WEXITED is asked
# for (Linux does not): an exit check is exited_peek or exit_waitid_block
# (and the P_ALL test hook), which neither take that report for an exit nor
# consume it. A waitid(... WEXITED ...) anywhere else is a stopped child taken
# for an exited one on macOS.
bad=$(awk '/^[A-Za-z].*\(/ { fn = $0; sub(/\(.*/, "", fn); sub(/.*[ *]/, "", fn) }
  /[^_]waitid\(.*WEXITED/ && $0 !~ /^ *\*/ && $0 !~ /^ *\/\*/ &&
  fn !~ /^(exited_peek|exit_waitid_block|pion_proc_test_unreaped)$/ { print FILENAME ":" NR ": " fn }' \
  "$ROOT_DIR/std/proc/csrc/proc_posix.c")
if [ -n "$bad" ]; then
  echo "[FAIL] waitid(WEXITED) outside exited_peek / exit_waitid_block (a stop would read as an exit on macOS):" >&2
  echo "$bad" >&2
  exit 1
fi
echo "[PASS] std/proc checks exits only through exited_peek / exit_waitid_block"
CC_BIN="${CC:-cc}"
TMP_DIR=$(mktemp -d)
PROC_BG_PIDS=""
cleanup() {
  for _p in $PROC_BG_PIDS; do
    kill "$_p" 2>/dev/null || true
    wait "$_p" 2>/dev/null || true
  done
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# err_buf holds an ioerr record (kind, code, then the text): std/proc's Pion
# side reads it only through take_err / take_msg, never as a C string.
if grep -n 'cstr_to_str(err_buf' "$ROOT_DIR/std/proc/proc.pion"; then
  echo "FAIL: std/proc reads an ioerr record as a C string (use take_err / take_msg)" >&2
  exit 1
fi

run_proc_app() {
  APP_START=$(date +%s)
  APP="$TMP_DIR/proc_app_e2e.exe"
  "$PIONC" build -o "$APP" "$ROOT_DIR/std/proc/e2e/app"
  mkdir -p "$TMP_DIR/app"
  "$APP" drive "$TMP_DIR/app" </dev/null >"$TMP_DIR/app_stdout.txt" 2>"$TMP_DIR/app_stderr.txt" || {
    rc=$?
    echo "FAIL: std/proc app e2e driver exited non-zero" >&2
    cat "$TMP_DIR/app_stdout.txt" "$TMP_DIR/app_stderr.txt" >&2
    exit "$rc"
  }
  APP_OUT=$(tr -d '\r' <"$TMP_DIR/app_stdout.txt")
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
}

case "$(uname -s)" in
  MINGW*|MSYS*|CYGWIN*)
    run_proc_app
    echo "PASS: std/proc E2E (Windows: app e2e only)"
    exit 0
    ;;
esac

# Overlap the independent POSIX sub-suites (app driver, ASan/LSan, and native
# release + C tests + job control) so I/O and process-wait latencies hide each other.
run_proc_app > "$TMP_DIR/group_app.log" 2>&1 &
PID_APP=$!
PROC_BG_PIDS="$PROC_BG_PIDS $PID_APP"

APP_DIR="$TMP_DIR/proc_e2e_app"
mkdir -p "$APP_DIR/src"

cat > "$APP_DIR/pion.toml" <<EOF
[package]
name = "proc_e2e_app"
version = "0.1.0"

[dependencies]
proc = { path = "$ROOT_DIR/std/proc" }
ioerr = { path = "$ROOT_DIR/std/ioerr" }
EOF

cat > "$APP_DIR/src/main.pion" <<'EOF'
import "proc"
import "ioerr"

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
  let ct = match proc::child_spawn(w, ["/bin/sh", "-c", "sleep 30 & echo rdy; exec sleep 30"], proc::spawn_options()) {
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
    Ok(proc::ExitStatus::Signaled(s)) => panic("expected Signaled(9), got Signaled(" + s.to_string() + ")")
    Ok(proc::ExitStatus::Exited(c)) => panic("expected Signaled(9), got Exited(" + c.to_string() + ")")
    Err(e) => panic("expected Signaled(9), got Err: " + e.message)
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
  run_pty_bounded(w)
}

fn pty_until(w : World, p : proc::PtyChild, needle : String) -> String {
  let sb = StringBuilder()
  while !sb.to_string().contains(needle) {
    match proc::pty_read_timeout(w, p, 4096, 5000) {
      Ok(proc::ReadChunk::Data(b)) => sb.write_string(b.to_string())
      Ok(proc::ReadChunk::Eof) => panic("pty eof before " + needle + ": " + sb.to_string())
      Ok(proc::ReadChunk::Timeout) => panic("pty timeout before " + needle + ": " + sb.to_string())
      Err(e) => panic("pty read: " + e.message)
    }
  }
  sb.to_string()
}

// 3b. A PTY child that never reads its terminal (a stuck child):
//     pty_write_timeout ends with TimedOut instead of hanging, and the
//     reap (kill_group_on_reap) ends the TERM/HUP-ignoring grandchild the
//     killed session leader left. Then a plain pty_write blocked on a
//     full PTY in another thread is released (an error or a short count,
//     never a hang) once the child, the terminal's only holder, is killed.
fn fill_pty(w : World, p : proc::PtyChild) -> Unit {
  let chunk = Bytes::new(65536)
  let mut rounds = 0
  while rounds < 64 {
    match proc::pty_write_timeout(w, p, chunk, 20) {
      Ok(_) => ()
      Err(e) =>
        if e.kind == ioerr::ErrorKind::TimedOut {
          return
        } else {
          panic("pty_write_timeout: " + e.message)
        }
    }
    rounds = rounds + 1
  }
  panic("pty_write_timeout never timed out on a child that does not read")
}

fn run_pty_bounded(w : World) -> Unit {
  let kg = proc::SpawnOptions::{ ..proc::spawn_options(), kill_group_on_reap: true }
  // The grandchild prints its pid only after its traps are set, and the
  // command substitution returns once it has closed that pipe (exec with
  // stdout on /dev/null): no window where it could die of the HUP first.
  let script = "g=$( (trap '' TERM HUP; sh -c 'echo $PPID'; exec sleep 30 >/dev/null 2>&1) & ) && echo gc=$g && stty raw -echo && echo raw_rdy && exec sleep 30"
  let p = match proc::pty_spawn(w, ["/bin/sh", "-c", script], 80, 24, kg) {
    Ok(x) => x
    Err(e) => panic("pty_spawn kill_group_on_reap: " + e.message)
  }
  let head = pty_until(w, p, "raw_rdy")
  let at = head.index_of("gc=")
  let gc = if at >= 0 { head.slice(at + 3, head.length()).split("\n")[0].trim().to_int().unwrap_or(0) } else { 0 }
  if gc <= 0 {
    panic("grandchild pid missing: " + head)
  }
  fill_pty(w, p)
  match proc::pid_signal(w, proc::pty_pid(p), 9) {
    Ok(_) => ()
    Err(e) => panic("kill the session leader: " + e.message)
  }
  match proc::pty_wait(w, p) {
    Ok(proc::ExitStatus::Signaled(9)) => ()
    Ok(st) => panic("leader status: " + st.shell_code().to_string())
    Err(e) => panic("pty_wait: " + e.message)
  }
  match proc::pid_wait_exit(w, gc, 5000) {
    Ok(true) => ()
    Ok(false) => panic("grandchild " + gc.to_string() + " survived the reap")
    Err(e) => panic("pid_wait_exit: " + e.message)
  }
  proc::pty_close(w, p)

  let b = match proc::pty_spawn(w, ["/bin/sh", "-c", "stty raw -echo && echo raw_rdy && exec sleep 30"], 80, 24, proc::spawn_options()) {
    Ok(x) => x
    Err(e) => panic("pty_spawn: " + e.message)
  }
  let _ = pty_until(w, b, "raw_rdy")
  fill_pty(w, b)
  let leader = proc::pty_pid(b)
  let ch : Channel[Int] = Channel::new(2)
  scope(w, fn(sc : Scope) -> Unit {
    spawn(sc, fn() -> Unit {
      let q = move b
      let _ = ch.send(0)
      // Waits in poll() (the PTY is full) until the terminal goes.
      let _ = proc::pty_write(w, q, Bytes::new(65536))
      match proc::pty_wait(w, q) {
        Ok(proc::ExitStatus::Signaled(9)) => ()
        Ok(st) => panic("blocked writer's child status: " + st.shell_code().to_string())
        Err(e) => panic("pty_wait: " + e.message)
      }
      proc::pty_close(w, q)
      let _ = ch.send(1)
    })
    let _ = ch.recv()
    match proc::pid_signal(w, leader, 9) {
      Ok(_) => ()
      Err(e) => panic("kill the blocked writer's child: " + e.message)
    }
    match ch.recv() {
      Some(_) => ()
      None => panic("blocked pty_write never returned")
    }
  })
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

// 5. Multithreaded pipe/pty + fork FD_CLOEXEC race regression:
//    Long-lived `cat` children are spawned concurrently with high-frequency
//    short-lived piped children and PTY children, and kept alive until all
//    short-lived/PTY waves finish. Any leaked ctl_p / stdio pipe / pty fd
//    inherited without FD_CLOEXEC would block EOF / spawn forever.
fn run_mt_cloexec_stress(w : World) -> Unit {
  let short_done : Channel[Int] = Channel::new(8)
  let release_holders : Channel[Int] = Channel::new(8)
  scope(w, fn(sc : Scope) -> Unit {
    // 2 holder threads: each spawns 10 long-lived `cat` children while other
    // threads hammer pipe/pty/fork, then holds them open until all burst
    // workers finish.
    let mut h = 0
    while h < 2 {
      spawn(sc, fn() -> Unit {
        let held : Array[proc::Child] = []
        let mut i = 0
        while i < 10 {
          match proc::child_spawn(w, ["cat"], proc::spawn_options()) {
            Ok(c) => held.push(c)
            Err(e) => panic("mt holder spawn cat: " + e.message)
          }
          i = i + 1
        }
        let _ = release_holders.recv()
        let mut j = 0
        while j < held.length() {
          let c = held[j]
          proc::child_close_stdin(w, c)
          while true {
            match proc::child_read_stdout_timeout(w, c, 1024, 5000) {
              Ok(proc::ReadChunk::Data(_)) => ()
              Ok(proc::ReadChunk::Eof) => break
              Ok(proc::ReadChunk::Timeout) => panic("mt holder stdout timeout (possible leaked pipe fd)")
              Err(e) => panic("mt holder stdout: " + e.message)
            }
          }
          match proc::child_wait_timeout(w, c, 5000) {
            Ok(Some(proc::ExitStatus::Exited(0))) => ()
            Ok(Some(st)) => panic("mt holder cat exit: " + st.shell_code().to_string())
            Ok(None) => {
              let _ = proc::child_kill_tree(w, c)
              let _ = proc::child_wait(w, c)
              panic("mt holder cat wait timeout")
            }
            Err(e) => panic("mt holder cat wait: " + e.message)
          }
          proc::child_close(w, c)
          j = j + 1
        }
      })
      h = h + 1
    }

    // 3 short-lived spawner threads: 25 piped `echo ok` each.
    let mut t = 0
    while t < 3 {
      spawn(sc, fn() -> Unit {
        let mut i = 0
        while i < 25 {
          let c = match proc::child_spawn(w, ["echo", "ok"], proc::spawn_options()) {
            Ok(ch) => ch
            Err(e) => panic("mt short spawn: " + e.message)
          }
          let sb = StringBuilder()
          while true {
            match proc::child_read_stdout_timeout(w, c, 1024, 5000) {
              Ok(proc::ReadChunk::Data(b)) => sb.write_string(b.to_string())
              Ok(proc::ReadChunk::Eof) => break
              Ok(proc::ReadChunk::Timeout) => panic("mt short stdout timeout (possible leaked pipe fd)")
              Err(e) => panic("mt short stdout: " + e.message)
            }
          }
          while true {
            match proc::child_read_stderr_timeout(w, c, 1024, 5000) {
              Ok(proc::ReadChunk::Data(_)) => ()
              Ok(proc::ReadChunk::Eof) => break
              Ok(proc::ReadChunk::Timeout) => panic("mt short stderr timeout (possible leaked pipe fd)")
              Err(e) => panic("mt short stderr: " + e.message)
            }
          }
          if !sb.to_string().contains("ok") {
            panic("mt short stdout mismatch: " + sb.to_string())
          }
          match proc::child_wait_timeout(w, c, 5000) {
            Ok(Some(proc::ExitStatus::Exited(0))) => ()
            Ok(Some(st)) => panic("mt short exit: " + st.shell_code().to_string())
            Ok(None) => panic("mt short wait timeout")
            Err(e) => panic("mt short wait: " + e.message)
          }
          proc::child_close(w, c)
          i = i + 1
        }
        let _ = short_done.send(1)
      })
      t = t + 1
    }

    // 1 PTY spawner thread: 8 concurrent PTY spawns racing with forks.
    // `read ln` keeps the slave open until the parent observes `pty_ok` and
    // replies `\n`, avoiding Darwin ttyclose drain races under high load.
    spawn(sc, fn() -> Unit {
      let mut i = 0
      while i < 8 {
        let p = match proc::pty_spawn(w, ["/bin/sh", "-c", "echo pty_ok; read ln"], 80, 24, proc::spawn_options()) {
          Ok(x) => x
          Err(e) => panic("mt pty_spawn: " + e.message)
        }
        let sb = StringBuilder()
        let mut replied = false
        while true {
          match proc::pty_read_timeout(w, p, 4096, 5000) {
            Ok(proc::ReadChunk::Data(b)) => {
              sb.write_string(b.to_string())
              if !replied && sb.to_string().contains("pty_ok") {
                replied = true
                match proc::pty_write_str(w, p, "\n") {
                  Ok(_) => ()
                  Err(e) => panic("mt pty_write_str: " + e.message)
                }
              }
            }
            Ok(proc::ReadChunk::Eof) => break
            Ok(proc::ReadChunk::Timeout) => panic("mt pty read timeout (possible leaked pty fd)")
            Err(e) => panic("mt pty read: " + e.message)
          }
        }
        if !sb.to_string().contains("pty_ok") {
          panic("mt pty output mismatch: " + sb.to_string())
        }
        let _ = proc::pty_wait(w, p)
        proc::pty_close(w, p)
        i = i + 1
      }
      let _ = short_done.send(1)
    })

    // Coordinator: wait for all 3 short-lived + 1 PTY workers, then release holders.
    let mut done_cnt = 0
    while done_cnt < 4 {
      let _ = short_done.recv()
      done_cnt = done_cnt + 1
    }
    let _ = release_holders.send(1)
    let _ = release_holders.send(1)
  })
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
  run_mt_cloexec_stress(world)
  let fd_after = count_open_fds(world)
  if fd_before > 0 && fd_after != fd_before {
    panic("fd leak detected: before=" + fd_before.to_string() + " after=" + fd_after.to_string())
  }
  if (unsafe { c_unreaped() }) != 0 {
    panic("a child was left unreaped (zombie)")
  }
  io_println(world, "std_proc_e2e ok fds=" + fd_before.to_string() + "->" + fd_after.to_string())
  0
}
EOF

cp -R "$APP_DIR" "$TMP_DIR/proc_e2e_app_asan"
(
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
    "$PIONC" build --release -o "$TMP_DIR/proc_e2e_asan" "$TMP_DIR/proc_e2e_app_asan"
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
) > "$TMP_DIR/group_asan.log" 2>&1 &
PID_ASAN=$!
PROC_BG_PIDS="$PROC_BG_PIDS $PID_ASAN"

(
echo "=== std/proc E2E: Native Release ==="
"$PIONC" build --release -o "$TMP_DIR/proc_e2e_rel" "$APP_DIR"
REL_OUT=$("$TMP_DIR/proc_e2e_rel")
echo "std/proc native release -> $REL_OUT"
echo "$REL_OUT" | grep -q "^std_proc_e2e ok "

# Reopening /dev/stderr can truncate the parallel runner's log. Write to
# the inherited descriptor and check the test's status before taking its last line.
run_last_line() {
  out="$1.stdout"
  rc=0
  "$@" >"$out" || rc=$?
  log_rc=0
  cat "$out" >&2 || log_rc=$?
  [ "$rc" -eq 0 ] || return "$rc"
  [ "$log_rc" -eq 0 ] || return "$log_rc"
  tail -n 1 "$out"
}

# send_close uses Linux pipe2 and /proc/self/fd. Exercise both pipe and PTY.
if [ "$(uname -s)" = Linux ]; then
  "$CC_BIN" -pthread -DSEND_CLOSE_ROUNDS=4 -I"$ROOT_DIR/std/ioerr/csrc" "$ROOT_DIR/std/proc/e2e/send_close.c" -lutil -o "$TMP_DIR/send_close"
  "$TMP_DIR/send_close"
  echo "[PASS] std/proc concurrent stream close and fd reuse"
fi

if [ "$(uname -s)" = Darwin ]; then
  "$CC_BIN" -pthread -I"$ROOT_DIR/std/ioerr/csrc" "$ROOT_DIR/std/proc/e2e/group_exit.c" -o "$TMP_DIR/group_exit"
  "$TMP_DIR/group_exit"
fi

echo "=== std/proc E2E: a stopped child's stop report (C, csrc/proc_posix.c) ==="
# Darwin's waitid() reports a stopped child even when only WEXITED is asked
# for. std/proc's exit checks neither take that report for an exit nor
# consume it (waitpid(WUNTRACED) still gets it afterwards), the blocking one
# waits past it to the exit, and the P_ALL test hook is not misled by it.
# The test includes proc_posix.c for its static functions; alarm(30) inside
# ends a broken run.
"$CC_BIN" -pthread -I"$ROOT_DIR/std/ioerr/csrc" "$ROOT_DIR/std/proc/e2e/stop_report.c" -o "$TMP_DIR/stop_report"
SR_OUT=$(run_last_line "$TMP_DIR/stop_report")
[ "$SR_OUT" = "std/proc stop report ok" ]
echo "[PASS] std/proc stop report (exit checks leave a stopped child's report; the blocking wait waits past it)"
echo "=== std/proc E2E: job control (process groups on a terminal, stopped children) ==="
# A command run in a process group of its own (new_process_group, as a CLI's
# `run` does without `--foreground`) is not the terminal's foreground group:
# reading the terminal stops it (SIGTTIN) and the answer never arrives; once
# its parent and the terminal are gone, its stopped group is orphaned and the
# system ends it (SIGHUP, then SIGCONT). The same command in its parent's
# group reads the answer. And a stopped child is not an exited one: Darwin's
# waitid() reports stops even when only WEXITED is asked for, which made
# kill_group_on_reap kill a merely stopped child's group and pid_alive report
# it gone (csrc/proc_posix.c exited_peek / exit_waitid_block). Every check
# waits for an observed event (a pid file, the process state `T` from ps);
# every wait has a limit (10 s, or 5 s after on_tty's) after which the run
# fails, so a broken run ends without the job's time limit. Offline, on
# every POSIX host.
JC_DIR="$TMP_DIR/proc_jobctl_app"
mkdir -p "$JC_DIR/src"
cat > "$JC_DIR/pion.toml" <<EOF
[package]
name = "proc_jobctl_app"
version = "0.1.0"

[dependencies]
proc = { path = "$ROOT_DIR/std/proc" }
cmdtest = { path = "$ROOT_DIR/std/cmdtest" }
EOF
cat > "$JC_DIR/src/main.pion" <<'EOF'
import "proc"
import "cmdtest"

// `run fg|bg <cmd...>`: the command in this process's group (fg) or in one of
// its own that is killed when the command is reaped (bg); its exit code.
fn run_cmd(w : World, fg : Bool, cmd : Array[String]) -> Int {
  let opts = proc::SpawnOptions::{ ..proc::spawn_options(), new_process_group: !fg, kill_group_on_reap: !fg }
  let c = match proc::start(w, cmd, opts) {
    Ok(c) => c
    Err(e) => return proc::exit_code_for_spawn_error(e)
  }
  let code = match proc::child_wait(w, c) {
    Ok(st) => st.shell_code()
    Err(_) => 125
  }
  proc::child_close(w, c)
  code
}

// A process's state letters from ps (`T...` = stopped, on Linux and macOS);
// empty once it is gone.
fn ps_state(w : World, pid : Int) -> String {
  let opts = proc::OutputOptions::{ ..proc::output_options(), timeout_ms: 10000 }
  match proc::output(w, ["/bin/ps", "-o", "state=", "-p", pid.to_string()], proc::spawn_options(), opts) {
    Ok(o) => o.stdout.to_string().trim()
    Err(e) => "ps failed: " + e.message
  }
}

fn pid_in(w : World, path : String) -> Int {
  fs_read(w, path).unwrap_or("").trim().to_int().unwrap_or(0)
}

// Runs argv on a pseudo-terminal, typing answer once a `?` appears, until it
// ends (limit_ms, then 5 s for its exit: bounds for a broken run only); what
// it printed and its exit code (-1: killed at the limit, by pty_end).
fn on_tty(w : World, argv : Array[String], answer : String, limit_ms : Int) -> (String, Int) {
  let pty = match proc::pty_spawn(w, argv, 100, 30, proc::spawn_options()) {
    Ok(p) => p
    Err(e) => panic("pty_spawn: " + e.message)
  }
  let sb = StringBuilder()
  let mut typed = false
  let deadline = proc::deadline_after(w, limit_ms)
  while proc::monotonic_ms(w) < deadline {
    if !typed && sb.to_string().contains("?") {
      typed = true
      let _ = proc::pty_write_str(w, pty, answer)
    }
    match proc::pty_read_timeout(w, pty, 65536, 200) {
      Ok(proc::ReadChunk::Data(b)) => sb.write_string(b.to_string())
      Ok(proc::ReadChunk::Timeout) => ()
      _ => break
    }
  }
  let mut code = -1
  let stop = proc::deadline_after(w, 5000)
  while proc::monotonic_ms(w) < stop {
    match proc::pty_try_wait(w, pty) {
      Ok(Some(proc::ExitStatus::Exited(c))) => {
        code = c
        break
      }
      Ok(Some(_)) | Err(_) => break
      Ok(None) => match proc::pty_read_timeout(w, pty, 65536, 50) {
        Ok(proc::ReadChunk::Data(b)) => sb.write_string(b.to_string())
        _ => ()
      }
    }
  }
  if code == -1 {
    if !pty_end(w, pty) {
      panic("on_tty: " + argv.join(" ") + " did not end within 10 s of pty_kill_tree")
    }
  } else {
    proc::pty_close(w, pty)
  }
  (sb.to_string(), code)
}

// Kills the PTY child's group, then reads the terminal while it waits for
// the child to be reaped (limit 10 s, for a broken run only), and closes it;
// false if it did not end. The reading: in this test on macOS, waiting
// without reading what is left on the terminal (`name? ` and the echoed
// answer) did not end.
fn pty_end(w : World, pty : proc::PtyChild) -> Bool {
  match proc::pty_kill_tree(w, pty) {
    Ok(_) => ()
    Err(e) => panic("pty_kill_tree: " + e.message)
  }
  let mut ended = false
  let stop = proc::deadline_after(w, 10000)
  while !ended && proc::monotonic_ms(w) < stop {
    match proc::pty_try_wait(w, pty) {
      Ok(Some(_)) => ended = true
      Ok(None) => {
        let _ = proc::pty_read_timeout(w, pty, 65536, 50)
      }
      Err(e) => panic("pty_try_wait: " + e.message)
    }
  }
  proc::pty_close(w, pty)
  ended
}

pub fn main(w : World) -> Int {
  let args = world_args(w)
  if args.length() >= 4 && args[1] == "run" {
    let cmd : Array[String] = []
    let mut i = 3
    while i < args.length() {
      cmd.push(args[i])
      i = i + 1
    }
    return run_cmd(w, args[2] == "fg", cmd)
  }
  let me = args[0]
  let dir = args[1]

  io_println(w, "jobctl: 1 foreground group")
  // 1. In its parent's group the command reads the terminal (it ends by itself).
  let (fg, c1) = on_tty(w, [me, "run", "fg", "sh", "-c", "printf 'name? '; read x; echo \"got $x\""], "pion\n", 10000)
  if c1 != 0 || !fg.contains("got pion") {
    panic("fg: the command in its parent's group did not read the terminal: exit " + c1.to_string() + ", " + fg)
  }

  io_println(w, "jobctl: 2 group of its own")
  // 2. In a group of its own: started (pid file), then stopped (state T), and
  // only then is the answer typed; a stopped process cannot read it.
  let pidf = dir + "/bg.pid"
  let readf = dir + "/read.txt"
  let bg_cmd = "echo $$ > '" + pidf + "'; printf 'name? '; read x; printf '%s' \"$x\" > '" + readf + "'; echo \"got $x\""
  let pty = match proc::pty_spawn(w, [me, "run", "bg", "sh", "-c", bg_cmd], 100, 30, proc::spawn_options()) {
    Ok(p) => p
    Err(e) => panic("pty_spawn: " + e.message)
  }
  if !cmdtest::wait_until(w, 10000, fn() -> Bool { pid_in(w, pidf) > 0 }) {
    panic("bg: the command did not start within 10 s")
  }
  let pid = pid_in(w, pidf)
  if !cmdtest::wait_until(w, 10000, fn() -> Bool { ps_state(w, pid).starts_with("T") }) {
    panic("bg: the command in a group of its own was not stopped (SIGTTIN) when it read the terminal: state `" + ps_state(w, pid) + "`")
  }
  match proc::pty_write_str(w, pty, "pion\n") {
    Ok(5) => ()
    Ok(n) => panic("bg: pty_write_str wrote " + n.to_string() + " of 5 bytes")
    Err(e) => panic("bg: pty_write_str: " + e.message)
  }
  if fs_exists(w, readf) || !ps_state(w, pid).starts_with("T") || !proc::pid_alive(w, pid) {
    panic("bg: a command in a group of its own read the terminal or did not stay stopped: state `" + ps_state(w, pid) + "`")
  }
  // The runner and the terminal go away: only the runner's own group is
  // signalled (pty_kill_tree: the PTY child's group); nothing signals the
  // command's group, so its end is the system's (orphaned and stopped).
  if !pty_end(w, pty) {
    panic("bg: the runner did not end within 10 s of pty_kill_tree")
  }
  if !cmdtest::wait_until(w, 10000, fn() -> Bool { !proc::pid_alive(w, pid) }) {
    panic("bg: the stopped command " + pid.to_string() + " did not end once its terminal was gone")
  }
  if fs_exists(w, readf) {
    panic("bg: the command read the terminal after it was continued: " + fs_read(w, readf).unwrap_or(""))
  }

  io_println(w, "jobctl: 3 stopped kill_group_on_reap child")
  // 3. A stopped kill_group_on_reap child is alive, not exited: try_wait and
  // pid_alive say so and its group is left alone; continued, it runs to its end.
  let donef = dir + "/done.txt"
  let opts = proc::SpawnOptions::{ ..proc::spawn_options(), new_process_group: true, kill_group_on_reap: true }
  let c = match proc::start(w, ["/bin/sh", "-c", "kill -STOP $$; echo done > '" + donef + "'"], opts) {
    Ok(c) => c
    Err(e) => panic("start: " + e.message)
  }
  let cpid = proc::child_pid(c)
  if cpid <= 0 {
    panic("stopped child: child_pid " + cpid.to_string())
  }
  if !cmdtest::wait_until(w, 10000, fn() -> Bool { ps_state(w, cpid).starts_with("T") }) {
    panic("stopped child: it did not stop: state `" + ps_state(w, cpid) + "`")
  }
  match proc::child_try_wait(w, c) {
    Ok(None) => ()
    Ok(Some(_)) => panic("stopped child: child_try_wait reported it ended")
    Err(e) => panic("stopped child: child_try_wait: " + e.message)
  }
  if !proc::pid_alive(w, cpid) || !ps_state(w, cpid).starts_with("T") {
    panic("stopped child: gone after child_try_wait / pid_alive (its group was killed): state `" + ps_state(w, cpid) + "`")
  }
  let kopts = proc::OutputOptions::{ ..proc::output_options(), timeout_ms: 10000 }
  match proc::output(w, ["/bin/kill", "-CONT", cpid.to_string()], proc::spawn_options(), kopts) {
    Ok(o) => if o.status.shell_code() != 0 {
      let _ = proc::child_kill_tree(w, c)
      panic("kill -CONT exited " + o.status.shell_code().to_string() + ": " + o.stderr.to_string())
    }
    Err(e) => {
      let _ = proc::child_kill_tree(w, c)
      panic("kill -CONT: " + e.message)
    }
  }
  match proc::child_wait_timeout(w, c, 10000) {
    Ok(Some(proc::ExitStatus::Exited(0))) => ()
    Ok(Some(st)) => panic("stopped child: continued, it ended with " + st.shell_code().to_string())
    Ok(None) => {
      let _ = proc::child_kill_tree(w, c)
      panic("stopped child: continued, it did not end within 10 s")
    }
    Err(e) => {
      let _ = proc::child_kill_tree(w, c)
      panic("stopped child: child_wait_timeout: " + e.message)
    }
  }
  proc::child_close(w, c)
  if !fs_exists(w, donef) {
    panic("stopped child: continued, it did not run to its end")
  }
  io_println(w, "std_proc_jobctl ok")
  0
}
EOF
"$PIONC" build -o "$TMP_DIR/proc_jobctl" "$JC_DIR"
mkdir -p "$TMP_DIR/jobctl_run"
JC_OUT=$(run_last_line "$TMP_DIR/proc_jobctl" "$TMP_DIR/jobctl_run")
echo "std/proc job control -> $JC_OUT"
[ "$JC_OUT" = "std_proc_jobctl ok" ]
echo "[PASS] std/proc job control (the parent's group reads the terminal; a group of its own stops on SIGTTIN and ends once orphaned; a stopped kill_group_on_reap child stays alive and runs on after SIGCONT)"
) > "$TMP_DIR/group_main.log" 2>&1 &
PID_MAIN=$!
PROC_BG_PIDS="$PROC_BG_PIDS $PID_MAIN"

RC_APP=0; wait "$PID_APP" || RC_APP=$?
RC_MAIN=0; wait "$PID_MAIN" || RC_MAIN=$?
RC_ASAN=0; wait "$PID_ASAN" || RC_ASAN=$?
PROC_BG_PIDS=""
cat "$TMP_DIR/group_app.log"
cat "$TMP_DIR/group_main.log"
cat "$TMP_DIR/group_asan.log"
[ "$RC_APP" -eq 0 ] || exit "$RC_APP"
[ "$RC_MAIN" -eq 0 ] || exit "$RC_MAIN"
[ "$RC_ASAN" -eq 0 ] || exit "$RC_ASAN"

echo "PASS: std/proc E2E (Child + PtyChild + kill_tree + MT Channel + ASan/LSan + fd conservation)"
