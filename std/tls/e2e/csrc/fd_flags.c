/* Test helper for the std/tls e2e: a socket's file status flags (POSIX
 * F_GETFL), or -1 where there are none to read (Windows). */
#include <stdint.h>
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
