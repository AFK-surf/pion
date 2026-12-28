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
static void *watched;
static int retired;
/* Requested size of the block starting at each 16 B granule (realloc copies
 * only the old request; the tests check what the runtime asked for). */
static size_t g_req[sizeof(g_arena) / 16u];

static void *bump(size_t sz) {
    size_t a = ((sz > 0 ? sz : 1u) + 15u) & ~(size_t)15u;
    size_t off = atomic_fetch_add_explicit(&g_used, a, memory_order_relaxed);
    if (off + a > sizeof(g_arena)) {
        fprintf(stderr, "FAIL: bump arena exhausted\n");
        abort();
    }
    g_req[off / 16u] = sz;
    return g_arena + off;
}

static int in_arena(const void *p) {
    return (const unsigned char *)p >= g_arena && (const unsigned char *)p < g_arena + sizeof(g_arena);
}

static size_t req_size(const void *p) {
    size_t off = (size_t)((const unsigned char *)p - g_arena);
    if (!in_arena(p) || (off & 15u) != 0) {
        fprintf(stderr, "FAIL: %p is not the start of an arena block\n", p);
        abort();
    }
    return g_req[off / 16u];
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
        if (ptr == watched) retired++;
        size_t old = req_size(ptr);
        memcpy(p, ptr, sz < old ? sz : old);
    }
    return p;
}

void pion_test_hook_free(void *ptr) {
    if (ptr && ptr == watched) retired++;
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
    /* Both layouts have data == sb + 1 here. Only a separate buffer can be
     * stolen or retired independently by realloc/free. */
    for (int separate = 0; separate <= 1; separate++) {
        for (int grow = 0; grow <= 1; grow++) {
            PionStrBuf *sb = pion_strbuf_new(separate ? 256 : 80);
            assert(sb->data == (char *)(sb + 1));
            assert((((PionHeader *)sb - 1)->drop_fn != NULL) == separate);
            watched = sb->data;
            retired = 0;
            int64_t n = grow ? sb->cap : 48;
            for (int64_t j = 0; j < n; j++) pion_strbuf_push_byte(sb, (int32_t)j);
            assert(retired == (separate && grow));
            uint8_t *data = (uint8_t *)sb->data;
            PionBytes *out = pion_strbuf_take_bytes(sb);
            assert((out->data == data) == (separate || grow));
            assert(sb->len == 0 && out->len == n);
            pion_rc_dec(sb);
            assert(retired == (separate && grow));
            for (int64_t j = 0; j < n; j++) assert(out->data[j] == (uint8_t)j);
            pion_rc_dec(out);
            assert(retired == separate);
            watched = NULL;
        }
    }
    /* Arrays tell inline elements by address (data == a + 1): every PionArray
     * allocation reserves bytes past the struct, so a separate buffer placed
     * right after the object never starts at a + 1, and take_imm steals it. */
    const size_t min_obj = sizeof(PionHeader) + sizeof(PionArray) + 8u;
    static const int64_t caps[] = {0, 58, 64, 128, 192, 250, 600};
    for (size_t i = 0; i < sizeof(caps) / sizeof(caps[0]); i++) {
        PionArray *a = (PionArray *)pion_arr_new(caps[i], 0);
        /* What the runtime asked for, not the 16 B-rounded block: the 8 B
         * past the struct are reserved whatever the allocator rounds to. */
        assert(req_size((PionHeader *)a - 1) >= min_obj);
        if (caps[i] * 8 > 0 && (caps[i] * 8 > 1992 || (((caps[i] * 8 - 1) & 511) >= 456))) {
            assert(a->data != (int64_t *)(a + 1)); /* separate from the start */
        }
        for (int64_t j = 0; j < 700; j++) pion_arr_push(a, j * 3 + 1);
        assert(a->data != (int64_t *)(a + 1) && ((PionHeader *)a - 1)->drop_fn != NULL);
        int64_t *orig = a->data;
        PionArray *out = (PionArray *)pion_arr_take_imm(a);
        assert(req_size((PionHeader *)out - 1) >= min_obj);
        assert(out->data == orig && a->cap == 0); /* stolen, not copied */
        assert(out->len == 700 && a->len == 0);
        pion_rc_dec(a);
        for (int64_t j = 0; j < 700; j++) assert(pion_arr_get(out, j) == j * 3 + 1);
        pion_rc_dec(out);
    }
    PionArray *ai = (PionArray *)pion_arr_new(4, 0);
    assert(ai->data == (int64_t *)(ai + 1) && ((PionHeader *)ai - 1)->drop_fn == NULL);
    pion_arr_push(ai, 5);
    PionArray *aic = (PionArray *)pion_arr_take_imm(ai);
    assert(aic->data != ai->data && pion_arr_get(aic, 0) == 5 && ai->len == 0);
    pion_rc_dec(ai);
    pion_rc_dec(aic);
    printf("[PASS] test_bytes_adjacent: take_imm steals a separate buffer placed right after its Bytes (465/512/977/4096 B), copies inline (16 B); StrBuf adjacent grow/take; Array separate buffers never at a + 1\n");
    return 0;
}
