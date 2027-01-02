/* Test helpers for the std/tls e2e. */
#include <stdint.h>

/* A socket's file status flags (POSIX F_GETFL), or -1 where there are none to
 * read (Windows). */
#ifdef _WIN32
int32_t tls_e2e_fd_flags(int32_t fd) {
  (void)fd;
  return -1;
}
#else
#include <fcntl.h>
int32_t tls_e2e_fd_flags(int32_t fd) {
  return (int32_t)fcntl((int)fd, F_GETFL);
}
#endif

/* Raises the limit of every later `tls_close` to `ms` on macOS; 0 leaves the one
 * that programs get. Returns the limit a close has to keep now, in ms. */
#ifdef __APPLE__
#include <TargetConditionals.h>
#endif
#if defined(__APPLE__) && TARGET_OS_OSX
void pion_tls_test_close_limit(int32_t ms);
int32_t tls_e2e_close_limit(int32_t ms) {
  if (ms == 0) {
    return 500;
  }
  pion_tls_test_close_limit(ms);
  return ms;
}

/* The limits of the background delivery: see tls_macos.c. */
void pion_tls_test_close_limits(int32_t stall_ms, int32_t max_waiting, int32_t answer_ms);
void tls_e2e_close_limits(int32_t stall_ms, int32_t max_waiting, int32_t answer_ms) {
  pion_tls_test_close_limits(stall_ms, max_waiting, answer_ms);
}

/* Opt-in per-process diagnostics dumped only when `duplex` fails. */
void pion_tls_test_diag_enable(void);
void pion_tls_test_diag_dump(int32_t code);
int32_t pion_tls_test_wait_relay_eof(int32_t timeout_ms);
void pion_tls_test_arm_ready_hold(void);
int32_t pion_tls_test_check_defer_order(int32_t need_ready);
int32_t pion_tls_test_macos_resilience(void);
void tls_e2e_diag_enable(void) {
  pion_tls_test_diag_enable();
}
void tls_e2e_diag_dump(int32_t code) {
  pion_tls_test_diag_dump(code);
}
int32_t tls_e2e_wait_relay_eof(int32_t timeout_ms) {
  return pion_tls_test_wait_relay_eof(timeout_ms);
}
void tls_e2e_arm_ready_hold(void) {
  pion_tls_test_arm_ready_hold();
}
int32_t tls_e2e_check_defer_order(int32_t need_ready) {
  return pion_tls_test_check_defer_order(need_ready);
}
int32_t tls_e2e_macos_resilience(void) {
  return pion_tls_test_macos_resilience();
}
#else
int32_t tls_e2e_close_limit(int32_t ms) {
  (void)ms;
  return 500;
}

void tls_e2e_close_limits(int32_t stall_ms, int32_t max_waiting, int32_t answer_ms) {
  (void)stall_ms;
  (void)max_waiting;
  (void)answer_ms;
}

void tls_e2e_diag_enable(void) {}
void tls_e2e_diag_dump(int32_t code) {
  (void)code;
}
int32_t tls_e2e_wait_relay_eof(int32_t timeout_ms) {
  (void)timeout_ms;
  return 0;
}
void tls_e2e_arm_ready_hold(void) {}
int32_t tls_e2e_check_defer_order(int32_t need_ready) {
  (void)need_ready;
  return 0;
}
int32_t tls_e2e_macos_resilience(void) {
  return 0;
}
#endif

/* Only this E2E client links the writer's test hook. */
#ifdef _WIN32
#include <windows.h>
static volatile LONG write_waiting;
void pion_tls_e2e_note_write_wait(void) { InterlockedExchange(&write_waiting, 1); }
int32_t pion_tls_e2e_write_waiting(void) { return InterlockedCompareExchange(&write_waiting, 0, 0); }
#else
static int write_waiting;
void pion_tls_e2e_note_write_wait(void) { __atomic_store_n(&write_waiting, 1, __ATOMIC_RELEASE); }
int32_t pion_tls_e2e_write_waiting(void) { return __atomic_load_n(&write_waiting, __ATOMIC_ACQUIRE); }
#endif
