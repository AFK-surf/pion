/* std/tls test-only entries (POSIX), linked only by `pionc test std/tls`
 * (`[link.test.linux]` / `[link.test.macos]`). */
#include <stdint.h>

/* Windows-only WSAEADDRINUSE retry state-machine test. */
int32_t pion_tls_test_win_addrinuse_retry(void) {
  return 0;
}
