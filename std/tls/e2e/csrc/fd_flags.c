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
void tls_e2e_diag_enable(void) {
  pion_tls_test_diag_enable();
}
void tls_e2e_diag_dump(int32_t code) {
  pion_tls_test_diag_dump(code);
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
#endif
