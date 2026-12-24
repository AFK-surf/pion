# Shared fixtures of run_e2e.sh [4/6] and [6/6] (POSIX hosts, sanitizers) and
# run_windows.sh (native Windows x64 host): the same Pion packages, the same C
# hosts and the same abort assertions. Source it after setting TMP_DIR:
#   . "$SCRIPT_DIR/fixtures.sh"
# The C hosts start their OS threads through mgo_thread.h: pthread_create /
# pthread_join on POSIX, CreateThread / WaitForSingleObject / CloseHandle on
# Windows, where SetErrorMode keeps an abort from opening a crash dialog (as
# runtime/test_rt.c does for its own abort children).

MGO_HO_EXPECTED="handoff_and_owner_ok hits=3"
MGO_PC_EXPECTED="param_owner_ok"

# mgo_write_thread_h <dir>: mgo_thread.h, included by both hosts.
mgo_write_thread_h() {
  cat > "$1/mgo_thread.h" <<'EOF'
#ifndef MGO_THREAD_H
#define MGO_THREAD_H
#ifdef _WIN32
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>
#else
#include <pthread.h>
#endif

typedef void (*mgo_body_t)(void *);
typedef struct {
    mgo_body_t fn;
    void *arg;
} MgoJob;

#ifdef _WIN32
static DWORD WINAPI mgo_tramp(LPVOID p) {
    MgoJob *j = (MgoJob *)p;
    j->fn(j->arg);
    return 0;
}
#else
static void *mgo_tramp(void *p) {
    MgoJob *j = (MgoJob *)p;
    j->fn(j->arg);
    return NULL;
}
#endif

/* Runs fn(arg) on a new raw OS thread (lazy tid 0) and waits for it: 0 on success. */
static int mgo_run_thread(mgo_body_t fn, void *arg) {
    MgoJob j = { fn, arg };
#ifdef _WIN32
    HANDLE th = CreateThread(NULL, 0, mgo_tramp, &j, 0, NULL);
    if (th == NULL) return -1;
    DWORD wr = WaitForSingleObject(th, INFINITE);
    CloseHandle(th);
    return wr == WAIT_OBJECT_0 ? 0 : -1;
#else
    pthread_t th;
    if (pthread_create(&th, NULL, mgo_tramp, &j) != 0) return -1;
    return pthread_join(th, NULL) == 0 ? 0 : -1;
#endif
}

/* An abort must end the process with its stderr, never wait on a dialog. */
static void mgo_host_init(void) {
#ifdef _WIN32
    SetErrorMode(SEM_FAILCRITICALERRORS | SEM_NOGPFAULTERRORBOX);
#endif
}
#endif
EOF
}

# mgo_write_owned <dir>: a struct with a mutable field, a private array and
# a public static table. The two tables have separate owner/foreign modes.
mgo_write_owned() {
  mgo_write_thread_h "$1"
  cat > "$1/owned.pion" <<'PION'
struct State {
  mut hits : Int
  name : String
}

let STATE : State = State::{ hits: 0, name: "state_" + (7).to_string() }

pub let TABLE : FixedArray[Int] = [17, 23]

pub extern "C" fn ffi_static() -> Int = "pion_mgo_static" {
  TABLE[1]
}

let COUNTS : Array[Int] = [0]

pub extern "C" fn ffi_array(delta : Int) -> Int = "pion_mgo_array" {
  if delta != 0 { COUNTS[0] = COUNTS[0] + delta }
  COUNTS[0]
}

fn private_read_hits() -> Int {
  STATE.hits
}

pub extern "C" fn ffi_state_len() -> Int = "pion_mgo_state_len" {
  STATE.hits = STATE.hits + 1
  STATE.name.length()
}

pub extern "C" fn ffi_state_hits() -> Int = "pion_mgo_state_hits" {
  private_read_hits()
}

pub extern "C" fn ffi_state_touch() -> Int = "pion_mgo_state_touch" {
  let held = [STATE.name, STATE.name]
  held.length() + held[0].length()
}

extern "C" fn cb_state_hits() -> Int {
  private_read_hits()
}

pub extern "C" fn ffi_state_cb_ptr() -> Ptr = "pion_mgo_state_cb_ptr" {
  unsafe { c_fn_ptr(cb_state_hits) }
}
PION
  cat > "$1/owned_host.c" <<'EOF'
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include "pion_rt.h"
#include "mgo_thread.h"

extern int32_t pion_mgo_static(void);
extern int32_t pion_mgo_array(int32_t delta);
extern int32_t pion_mgo_state_len(void);
extern int32_t pion_mgo_state_hits(void);
extern int32_t pion_mgo_state_touch(void);
extern void *pion_mgo_state_cb_ptr(void);

typedef int32_t (*cb_fn_t)(void);
static int32_t g_res = 0;

static void st_handoff_thread(void *p) {
    (void)p;
    /* Sequential ST handoff before pion_enter_mt() is allowed. */
    int32_t h = pion_mgo_state_hits();
    int32_t l = pion_mgo_state_len();
    g_res = h + l;
}

static void host_static_thread(void *p) {
    (void)p;
    g_res = pion_mgo_static();
}

static void host_array_thread(void *p) {
    (void)p;
    g_res = pion_mgo_array(0);
}

static void host_scalar_thread(void *p) {
    (void)p;
    g_res = pion_mgo_state_hits();
}

static void host_cb_thread(void *p) {
    cb_fn_t cb = (cb_fn_t)p;
    g_res = cb();
}

static void host_touch_thread(void *p) {
    (void)p;
    g_res = pion_mgo_state_touch();
}

int main(int argc, char **argv) {
    const char *mode = argc > 1 ? argv[1] : "touch";
    mgo_host_init();
    /* Each table mode touches only its own scalar export. */
    if (strcmp(mode, "static_owner") == 0 || strcmp(mode, "static_foreign") == 0) {
        pion_enter_mt();
        if (strcmp(mode, "static_owner") == 0) {
            if (pion_mgo_static() != 23) return 2;
            puts("static_owner_ok");
            return 0;
        }
        if (mgo_run_thread(host_static_thread, NULL) != 0) return 1;
        printf("SURVIVED mode=%s res=%d\n", mode, g_res);
        return 0;
    }
    if (strcmp(mode, "array_owner") == 0 || strcmp(mode, "array_foreign") == 0) {
        if (pion_mgo_array(1) != 1) return 1;
        pion_enter_mt();
        if (strcmp(mode, "array_owner") == 0) {
            if (pion_mgo_array(2) != 3 || pion_mgo_array(0) != 3) return 2;
            puts("array_owner_ok");
            return 0;
        }
        if (mgo_run_thread(host_array_thread, NULL) != 0) return 1;
        printf("SURVIVED mode=%s res=%d\n", mode, g_res);
        return 0;
    }
    /* Single-threaded warm-up: STATE belongs to tid 1. */
    if (pion_mgo_state_len() != 7 || pion_mgo_state_hits() != 1) return 1;
    if (strcmp(mode, "handoff") == 0) {
        if (mgo_run_thread(st_handoff_thread, NULL) != 0) return 1;
        if (g_res != 8) return 2; /* hits=1 + len=7 (and hits is now 2) */
        pion_enter_mt();
        /* Owner (tid 1) may still read and mutate STATE after pion_enter_mt(). */
        if (pion_mgo_state_hits() != 2 || pion_mgo_state_len() != 7 || pion_mgo_state_hits() != 3) return 3;
        printf("handoff_and_owner_ok hits=%d\n", pion_mgo_state_hits());
        return 0;
    }
    cb_fn_t cb = (cb_fn_t)pion_mgo_state_cb_ptr();
    if (!cb || cb() != 1) return 1;
    pion_enter_mt();
    mgo_body_t fn = host_touch_thread;
    void *arg = NULL;
    if (strcmp(mode, "scalar") == 0) {
        fn = host_scalar_thread;
    } else if (strcmp(mode, "cb") == 0) {
        fn = host_cb_thread;
        arg = (void *)cb;
    }
    if (mgo_run_thread(fn, arg) != 0) return 1;
    /* Reached only if the foreign read went through. */
    printf("SURVIVED mode=%s res=%d len=%d\n", mode, g_res, pion_mgo_state_len());
    return 0;
}
EOF
}

# mgo_write_pc <dir>: pc.pion (bodied C exports taking a borrowed String,
# and Int/Ptr/Double) and its host pc_host.c (modes: ok, foreign).
mgo_write_pc() {
  mgo_write_thread_h "$1"
  cat > "$1/pc.pion" <<'PION'
pub extern "C" fn pc_make(n : Int) -> String = "pion_pc_make" {
  "pc_" + n.to_string()
}

pub extern "C" fn pc_len(s : String) -> Int = "pion_pc_len" {
  s.length()
}

pub extern "C" fn pc_scalar(k : Int, p : Ptr, d : Double) -> Int = "pion_pc_scalar" {
  let _ = p
  let _ = d
  k + 1
}
PION
  cat > "$1/pc_host.c" <<'EOF'
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include "pion_rt.h"
#include "mgo_thread.h"

extern void *pion_pc_make(int32_t n);
extern int32_t pion_pc_len(void *s);
extern int32_t pion_pc_scalar(int32_t k, void *p, double d);

static int32_t g_res;

static void call_len(void *p) {
    g_res = pion_pc_len(p);
}

/* Non-object params: a Ptr value is passed through, never dereferenced. */
static void call_scalar(void *p) {
    (void)p;
    g_res = pion_pc_scalar(41, (void *)(uintptr_t)0x10, 2.5);
}

static int32_t run(mgo_body_t fn, void *arg) {
    g_res = -1;
    if (mgo_run_thread(fn, arg) != 0) return -2;
    return g_res;
}

static uint32_t local_rc(void *o) { return (((PionHeader *)o) - 1)->local_rc; }

int main(int argc, char **argv) {
    const char *mode = argc > 1 ? argv[1] : "ok";
    mgo_host_init();
    void *live = pion_pc_make(5); /* owned by tid 1, local_rc 1 */
    void *frozen = pion_pc_make(123);
    pion_rc_freeze(frozen);
    if (pion_pc_len(live) != 4 || local_rc(live) != 1u) return 1;
    /* Sequential single-threaded handoff to another OS thread. */
    if (run(call_len, live) != 4 || local_rc(live) != 1u) return 2;
    pion_enter_mt();
    if (pion_pc_len(live) != 4 || local_rc(live) != 1u) return 3;
    if (run(call_len, frozen) != 6) return 4;
    if (run(call_scalar, NULL) != 42) return 5;
    if (strcmp(mode, "foreign") == 0) {
        int32_t r = run(call_len, live);
        printf("SURVIVED foreign res=%d local_rc=%u\n", r, local_rc(live));
        return 0;
    }
    pion_rc_dec(live);
    pion_rc_dec(frozen);
    printf("param_owner_ok\n");
    return 0;
}
EOF
}

# mgo_out <binary> <args...>: the binary's stdout without CR (Windows CRT text
# mode), failing as the binary fails.
mgo_out() {
  "$@" >"$TMP_DIR/mgo_out.raw" || return $?
  tr -d '\r' <"$TMP_DIR/mgo_out.raw"
}

# mgo_expect_abort <label> <message> <out-prefix> <binary> <mode> [env...]:
# non-zero exit, <message> on stderr and no sanitizer report.
mgo_expect_abort() {
  _ea_label="$1"
  _ea_msg="$2"
  _ea_pre="$3"
  _ea_bin="$4"
  _ea_mode="$5"
  shift 5
  _ea_rc=0
  env "$@" "$_ea_bin" "$_ea_mode" >"$_ea_pre.out" 2>"$_ea_pre.err" || _ea_rc=$?
  if [ "$_ea_rc" -eq 0 ] || ! grep -q "$_ea_msg" "$_ea_pre.err" ||
    grep -q 'Sanitizer' "$_ea_pre.err"; then
    return 1
  fi
  echo "  $_ea_label ($_ea_mode): aborted (exit $_ea_rc): $(grep -m1 "$_ea_msg" "$_ea_pre.err" | tr -d '\r')"
}

# mgo_expect_table_owners <label> <binary> [env...]
mgo_expect_table_owners() {
  _ao_label="$1"
  _ao_bin="$2"
  shift 2
  for _ao_mode in array_owner static_owner; do
    _ao_out="$(mgo_out env "$@" "$_ao_bin" "$_ao_mode")"
    [ "$_ao_out" = "${_ao_mode}_ok" ] || { echo "FAIL: $_ao_label $_ao_mode '$_ao_out'" >&2; exit 1; }
    echo "  $_ao_label ($_ao_mode): $_ao_out"
  done
}

# mgo_expect_mg_owner <label> <binary> <mode> [env...]: early mutable-global
# abort of owned_host.
mgo_expect_mg_owner() {
  _mo_label="$1"
  _mo_bin="$2"
  _mo_mode="$3"
  shift 3
  mgo_expect_abort "$_mo_label" 'wrong thread for global' "$TMP_DIR/owned" \
    "$_mo_bin" "$_mo_mode" "$@" || {
    echo "FAIL: $_mo_label ($_mo_mode): foreign access to ST mutable global must abort early (exit $_ea_rc)" >&2
    cat "$TMP_DIR/owned.out" "$TMP_DIR/owned.err" >&2
    exit 1
  }
}

# mgo_expect_param_owner <label> <binary> [env...]: pc_host foreign aborts on
# entry of the export.
mgo_expect_param_owner() {
  _po_label="$1"
  _po_bin="$2"
  shift 2
  mgo_expect_abort "$_po_label" 'rc on non-owning thread' "$TMP_DIR/pc" "$_po_bin" foreign "$@" || {
    echo "FAIL: $_po_label: a host thread passing the main thread's unfrozen String must abort on entry (exit $_ea_rc)" >&2
    cat "$TMP_DIR/pc.out" "$TMP_DIR/pc.err" >&2
    exit 1
  }
}
