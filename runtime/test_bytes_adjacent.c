/* Regression test: Bytes::take_imm must tell an inline Bytes from one with a
 * separate buffer by its drop_fn, not by address. Built with -DPION_TEST_NO_SLAB
 * and gap-free bump PION_RT_{MALLOC,CALLOC,REALLOC,FREE} hooks, so the 48-byte
 * header + PionBytes block and the separate data buffer allocated right after it
 * are adjacent (data == (uint8_t *)(b + 1)); the steal must still happen.
 *
 *   cc -std=c11 -O2 -DPION_TEST_NO_SLAB '-DPION_RT_ALLOC_HEADER="test_alloc_hooks.h"' \
 *      -DPION_RT_MALLOC=pion_test_hook_malloc -DPION_RT_CALLOC=pion_test_hook_calloc \
 *      -DPION_RT_REALLOC=pion_test_hook_realloc -DPION_RT_FREE=pion_test_hook_free \
 *      -Iruntime runtime/pion_rt.c runtime/test_bytes_adjacent.c -lm -lpthread
 */
#include "test_alloc_hooks.h"
#include "pion_rt.h"

#include <assert.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static _Alignas(16) unsigned char g_arena[1u << 22];
static _Atomic size_t g_used = 0;

static void *bump(size_t sz) {
    size_t a = ((sz > 0 ? sz : 1u) + 15u) & ~(size_t)15u;
    size_t off = atomic_fetch_add_explicit(&g_used, a, memory_order_relaxed);
    if (off + a > sizeof(g_arena)) {
        fprintf(stderr, "FAIL: bump arena exhausted\n");
        abort();
    }
    return g_arena + off;
}

static int in_arena(const void *p) {
    return (const unsigned char *)p >= g_arena && (const unsigned char *)p < g_arena + sizeof(g_arena);
}

void *pion_test_hook_malloc(size_t sz) { return bump(sz); }

void *pion_test_hook_calloc(size_t n, size_t sz) {
    if (sz != 0 && n > SIZE_MAX / sz) return NULL;
    void *p = bump(n * sz);
    memset(p, 0, n * sz);
    return p;
}

void *pion_test_hook_realloc(void *ptr, size_t sz) {
    void *p = bump(sz);
    if (ptr) {
        if (!in_arena(ptr)) abort();
        size_t avail = (size_t)(g_arena + sizeof(g_arena) - (unsigned char *)ptr);
        memcpy(p, ptr, sz < avail ? sz : avail);
    }
    return p;
}

void pion_test_hook_free(void *ptr) {
    if (ptr && !in_arena(ptr)) {
        fprintf(stderr, "FAIL: hook_free received a non-arena pointer %p\n", ptr);
        abort();
    }
}

int main(void) {
    static const int64_t lens[] = {465, 512, 977, 4096};
    for (size_t i = 0; i < sizeof(lens) / sizeof(lens[0]); i++) {
        int64_t n = lens[i];
        PionBytes *b = (PionBytes *)pion_bytes_new(n);
        assert(((PionHeader *)b - 1)->drop_fn != NULL);
        /* The case under test: a separate buffer placed right after the object. */
        assert(b->data == (uint8_t *)(b + 1));
        for (int64_t j = 0; j < n; j++) b->data[j] = (uint8_t)(j * 13 + 5);
        uint8_t *orig = b->data;
        PionBytes *out = (PionBytes *)pion_bytes_take_imm(b);
        assert(out->data == orig && out->len == n);
        assert(b->data == NULL && b->len == 0 && b->cap == 0);
        pion_rc_dec(b);
        for (int64_t j = 0; j < n; j++) assert(out->data[j] == (uint8_t)(j * 13 + 5));
        pion_rc_dec(out);
    }
    /* An inline Bytes still copies. */
    PionBytes *in = (PionBytes *)pion_bytes_new(16);
    assert(((PionHeader *)in - 1)->drop_fn == NULL && in->data == (uint8_t *)(in + 1));
    in->data[3] = 0x77;
    PionBytes *imm = (PionBytes *)pion_bytes_take_imm(in);
    assert(imm->data != in->data && imm->data[3] == 0x77 && in->len == 0);
    pion_rc_dec(in);
    pion_rc_dec(imm);
    printf("[PASS] test_bytes_adjacent: take_imm steals a separate buffer placed right after its Bytes (465/512/977/4096 B), copies inline (16 B)\n");
    return 0;
}
