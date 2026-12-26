/* Included by exactly one platform backend. Each synchronous call borrows
 * and releases on the same thread. Nested calls own separate heap records. */
#ifndef PION_FS_SCRATCH_H
#define PION_FS_SCRATCH_H

#ifdef _MSC_VER
#define FS_TLS __declspec(thread)
#else
#define FS_TLS __thread
#endif

static FS_TLS char tls_err_buf[PION_IOERR_RECORD_CAP];
static FS_TLS int64_t tls_meta_buf[16];
static FS_TLS int tls_err_in_use, tls_meta_in_use;

#undef FS_TLS

/* Match ptr_alloc's fail-fast behavior on allocation failure. */
static void *nested_buffer(size_t count, size_t size) {
    void *p = calloc(count, size);
    if (!p) abort();
    return p;
}

void *pion_fs_err_acquire(void) {
    if (tls_err_in_use) return nested_buffer(1, PION_IOERR_RECORD_CAP);
    tls_err_in_use = 1;
    return tls_err_buf;
}

void pion_fs_err_release(void *p, int32_t clear_hdr) {
    if (p != tls_err_buf) {
        free(p);
        return;
    }
    /* Restore the zero record, including the empty message terminator. */
    if (clear_hdr) memset(tls_err_buf, 0, PION_IOERR_HDR + 1);
    tls_err_in_use = 0;
}

/* fill_meta (POSIX) and fill_common (Windows) overwrite all 16 slots
 * before success. A failed call never reads the output. */
void *pion_fs_meta_acquire(void) {
    if (tls_meta_in_use) return nested_buffer(16, sizeof(int64_t));
    tls_meta_in_use = 1;
    return tls_meta_buf;
}

void pion_fs_meta_release(void *p) {
    if (p == tls_meta_buf) tls_meta_in_use = 0;
    else free(p);
}

#endif
