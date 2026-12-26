#ifndef PION_FS_LOCK_RANGE_H
#define PION_FS_LOCK_RANGE_H

#include <stdint.h>

/* Both backends take forward ranges. A negative length names bytes before
 * the supplied offset, and zero leaves the range open ended. */
static inline int fs_normalize_lock_range(int64_t *offset, int64_t *len) {
    if (*offset < 0 || *len < -*offset) return 0;
    if (*len < 0) {
        *offset += *len;
        *len = -*len;
    }
    return *len == 0 || *len - 1 <= INT64_MAX - *offset;
}

#endif
