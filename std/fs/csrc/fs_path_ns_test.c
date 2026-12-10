/* std/fs test-only entries for `fs_path_ns.h`, linked on every platform by
 * `pionc test std/fs` (`[link.test]`): the ASCII path is widened unit by unit
 * (non-ASCII is not needed by these tests). */
#include <stdint.h>
#include <string.h>

#include "fs_path_ns.h"

static void widen(const char *s, uint16_t *out, size_t cap) {
    size_t n = strlen(s);
    if (n >= cap) n = cap - 1;
    for (size_t i = 0; i < n; i++) out[i] = (uint16_t)(unsigned char)s[i];
    for (size_t i = n; i < cap; i++) out[i] = 0;
}

int32_t pion_fs_test_path_ns(const char *s) {
    uint16_t w[512];
    widen(s, w, sizeof w / sizeof w[0]);
    return (pion_fs_path_is_device_or_verbatim(w) ? 1 : 0) | (pion_fs_path_is_pipe(w) ? 2 : 0);
}
