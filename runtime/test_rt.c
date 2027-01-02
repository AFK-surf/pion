#ifdef _WIN32
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include "pion_rt.h"
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>
#include <assert.h>
#include <direct.h>
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <io.h>
#include <math.h>
#include <process.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#define pion_test_getpid() ((int)_getpid())
#define pion_test_unlink(p) _unlink(p)
#define pion_test_rmdir(p) _rmdir(p)
static int pion_test_rmdir_u8(const char *p) {
    wchar_t w[1024];
    if (MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, p, -1, w, 1024) <= 0) return -1;
    return RemoveDirectoryW(w) ? 0 : -1;
}
#define PION_TEST_SH "sh"
#define PION_TEST_TRUE "true"
static const char *pion_test_tmpdir(void) {
    const char *t = getenv("TEMP");
    if (!t || !t[0]) t = getenv("TMP");
    return (t && t[0]) ? t : ".";
}
#else
#ifdef __linux__
#define _GNU_SOURCE
#endif
#define _POSIX_C_SOURCE 200809L
#ifdef __APPLE__
#define _DARWIN_C_SOURCE
#include <mach/mach_init.h>
#include <mach/mach_port.h>
#include <mach/task.h>
#include <mach/vm_map.h>
#endif

#include "pion_rt.h"

#include <arpa/inet.h>
#include <assert.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <pthread.h>
#include <sched.h>
#ifdef __linux__
#include <sys/stat.h>
#endif
#include <sys/mman.h>
#include <sys/resource.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <signal.h>
#include <sys/time.h>
#include <math.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#define pion_test_getpid() ((int)getpid())
#define pion_test_unlink(p) unlink(p)
#define pion_test_rmdir(p) rmdir(p)
#define pion_test_rmdir_u8(p) rmdir(p)
#define PION_TEST_SH "/bin/sh"
#define PION_TEST_TRUE "/usr/bin/true"
static const char *pion_test_tmpdir(void) {
    return "/tmp";
}
#endif

/* ============================================================================
 * Helpers & Tracking Destructor
 * ============================================================================ */

static _Atomic int64_t g_drop_count = 0;

typedef struct TestNode {
    int64_t id;
    void *child;
} TestNode;

static void test_node_drop(void *payload) {
    TestNode *n = (TestNode *)payload;
    if (n->child) {
        pion_rc_dec(n->child);
    }
    atomic_fetch_add_explicit(&g_drop_count, 1, memory_order_seq_cst);
}

static void *test_node_new(int64_t id, void *child) {
    TestNode *n = (TestNode *)pion_alloc((uint32_t)sizeof(TestNode), PION_TAG_STRUCT, test_node_drop);
    n->id = id;
    if (child) {
        pion_rc_inc(child);
    }
    n->child = child;
    return n;
}

static uint32_t pion_hdr_owner(void *obj) {
    return (((PionHeader *)obj) - 1)->owner_tid;
}

PION_STATIC_STRING_DEF(kImmortalHello, "hello immortal");
PION_STATIC_STRING_DEF(kImmortalEmpty, "");

static double monotonic_sec(void) {
#ifdef _WIN32
    LARGE_INTEGER freq, cnt;
    QueryPerformanceFrequency(&freq);
    QueryPerformanceCounter(&cnt);
    return (double)cnt.QuadPart / (double)freq.QuadPart;
#else
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec * 1e-9;
#endif
}

/* ============================================================================
 * 1. Unit Tests
 * ============================================================================ */

static void test_biased_rc_and_immortal(void) {
    atomic_store(&g_drop_count, 0);

    /* Immortal static string: inc/dec/freeze are no-ops */
    for (int i = 0; i < 100; i++) {
        pion_rc_inc(kImmortalHello);
        pion_rc_dec(kImmortalHello);
    }
    pion_rc_freeze(kImmortalHello);
    assert(pion_str_len(kImmortalHello) == 14);
    assert(pion_str_len(kImmortalEmpty) == 0);
    assert(pion_str_byte_at(kImmortalHello, 0) == 'h');

    /* Local biased RC lifecycle + nested drop */
    void *leaf = test_node_new(1, NULL);
    void *parent = test_node_new(2, leaf);
    pion_rc_inc(parent);
    pion_rc_dec(leaf);   /* leaf still held by parent */
    assert(atomic_load(&g_drop_count) == 0);
    pion_rc_dec(parent); /* rc 2 -> 1 */
    assert(atomic_load(&g_drop_count) == 0);
    pion_rc_dec(parent); /* rc 1 -> 0, drops parent and leaf */
    assert(atomic_load(&g_drop_count) == 2);

    /* ST frozen non-immortal RC lifecycle (pion_rc_{inc,dec}_slow ST path) */
    atomic_store(&g_drop_count, 0);
    void *fz = test_node_new(3, NULL);
    pion_rc_freeze(fz);
    assert(pion_hdr_owner(fz) == 0u);
    assert(((((PionHeader *)fz) - 1)->flags & PION_FLAG_IMMORTAL) == 0);
    pion_rc_inc(fz);
    assert(atomic_load(&g_drop_count) == 0);
    pion_rc_dec(fz);
    assert(atomic_load(&g_drop_count) == 0);
    pion_rc_dec(fz);
    assert(atomic_load(&g_drop_count) == 1);

    /* NULL safety */
    pion_rc_inc(NULL);
    pion_rc_dec(NULL);
    pion_rc_freeze(NULL);

    /* debug_assert true path */
    pion_debug_assert(1, kImmortalHello, __FILE__, __LINE__);
    printf("[PASS] biased_rc_and_immortal\n");
}

static void test_alloc_uninit(void) {
    atomic_store(&g_drop_count, 0);

    /* Slab-sized object with destructor + nested child */
    TestNode *leaf = (TestNode *)pion_alloc_uninit((uint32_t)sizeof(TestNode), PION_TAG_STRUCT, test_node_drop);
    leaf->id = 101;
    leaf->child = NULL;

    TestNode *parent = (TestNode *)pion_alloc_uninit((uint32_t)sizeof(TestNode), PION_TAG_STRUCT, test_node_drop);
    parent->id = 202;
    pion_rc_inc(leaf);
    parent->child = leaf;

    assert(parent->id == 202);
    assert(((TestNode *)parent->child)->id == 101);

    pion_rc_dec(leaf);
    assert(atomic_load(&g_drop_count) == 0);
    pion_rc_inc(parent);
    pion_rc_dec(parent);
    assert(atomic_load(&g_drop_count) == 0);
    pion_rc_dec(parent);
    assert(atomic_load(&g_drop_count) == 2);

    /* Large (> slab max) uninitialized allocation + full write/read + release */
    uint64_t *big = (uint64_t *)pion_alloc_uninit(512u, PION_TAG_STRUCT, NULL);
    for (int i = 0; i < 64; i++) {
        big[i] = (uint64_t)(i * 131 + 7);
    }
    for (int i = 0; i < 64; i++) {
        assert(big[i] == (uint64_t)(i * 131 + 7));
    }
    pion_rc_dec(big);

    /* Zero-byte uninitialized allocation */
    void *empty = pion_alloc_uninit(0u, PION_TAG_ENUM, NULL);
    assert(empty != NULL);
    pion_rc_dec(empty);

    printf("[PASS] alloc_uninit\n");
}

/* Compact constructors pion_box1..5: meta = tag | drop_mask << 4 | rc_mask << 9. */
#define TEST_HDR(o) (((PionHeader *)(o)) - 1)
static void test_box_ctors(void) {
    atomic_store(&g_drop_count, 0);
    /* Scalar boxes of every width: no drop, no retain, slots in order. */
    uint64_t *b1 = (uint64_t *)pion_box1(PION_TAG_STRUCT, 11u);
    uint64_t *b2 = (uint64_t *)pion_box2(PION_TAG_ENUM, 1u, 22u);
    uint64_t *b3 = (uint64_t *)pion_box3(PION_TAG_STRUCT, 1u, 2u, 3u);
    uint64_t *b4 = (uint64_t *)pion_box4(PION_TAG_STRUCT, 1u, 2u, 3u, 4u);
    uint64_t *b5 = (uint64_t *)pion_box5(PION_TAG_STRUCT, 1u, 2u, 3u, 4u, UINT64_MAX);
    assert(b1[0] == 11u && b2[0] == 1u && b2[1] == 22u && b3[2] == 3u && b4[3] == 4u && b5[4] == UINT64_MAX);
    assert(TEST_HDR(b2)->type_tag == PION_TAG_ENUM && TEST_HDR(b5)->type_tag == PION_TAG_STRUCT);
    assert(TEST_HDR(b5)->local_rc == 1u && TEST_HDR(b5)->drop_fn == NULL);
    assert((TEST_HDR(b5)->flags & PION_FLAG_DROP_MASK) == 0);
    pion_rc_dec(b1); pion_rc_dec(b2); pion_rc_dec(b3); pion_rc_dec(b4); pion_rc_dec(b5);
    /* Mask bits past the object's own slots are ignored (never read or retained). */
    uint64_t *hi = (uint64_t *)pion_box1(PION_TAG_STRUCT | (2u << 4) | (2u << 9), 5u);
    assert(hi[0] == 5u && TEST_HDR(hi)->drop_fn == NULL && (TEST_HDR(hi)->flags & PION_FLAG_DROP_MASK) == 0);
    pion_rc_dec(hi);

    /* Owned RC payload (Option::Some): the box takes the reference, drop releases it. */
    void *leaf = test_node_new(1, NULL);
    uint64_t *some = (uint64_t *)pion_box2(PION_TAG_ENUM | (2u << 4), 1u, (uint64_t)(uintptr_t)leaf);
    assert(TEST_HDR(some)->type_tag == PION_TAG_ENUM && (TEST_HDR(some)->flags & PION_FLAG_DROP_MASK));
    assert(TEST_HDR(some)->drop_fn == (PionDropFn)(uintptr_t)2u && TEST_HDR(leaf)->local_rc == 1u);
    pion_rc_dec(some);
    assert(atomic_load(&g_drop_count) == 1);

    /* Escaping closure, fn + 4 captures: borrowed a, b retained; NULL and immortal
     * captures in the masks are skipped; the drop releases the retains. */
    void *a = test_node_new(2, NULL);
    void *b = test_node_new(3, NULL);
    uint32_t m = PION_TAG_CLOSURE | (30u << 4) | (30u << 9);
    uint64_t *clo = (uint64_t *)pion_box5(m, (uint64_t)(uintptr_t)&test_box_ctors, (uint64_t)(uintptr_t)a,
                                          (uint64_t)(uintptr_t)b, 0u, (uint64_t)(uintptr_t)kImmortalHello);
    assert(TEST_HDR(clo)->type_tag == PION_TAG_CLOSURE && clo[0] == (uint64_t)(uintptr_t)&test_box_ctors);
    assert(TEST_HDR(a)->local_rc == 2u && TEST_HDR(b)->local_rc == 2u);
    pion_rc_dec(clo);
    assert(TEST_HDR(a)->local_rc == 1u && TEST_HDR(b)->local_rc == 1u && atomic_load(&g_drop_count) == 1);
    pion_rc_dec(a);
    pion_rc_dec(b);
    assert(atomic_load(&g_drop_count) == 3);

    /* Retain mask independent of the drop mask (struct with a borrowed field):
     * slots 0, 2 dropped, only slot 2 retained (slot 0 was moved in). */
    void *own = test_node_new(4, NULL);
    void *bor = test_node_new(5, NULL);
    uint64_t *st = (uint64_t *)pion_box3(PION_TAG_STRUCT | (5u << 4) | (4u << 9), (uint64_t)(uintptr_t)own, 7u,
                                         (uint64_t)(uintptr_t)bor);
    assert(TEST_HDR(own)->local_rc == 1u && TEST_HDR(bor)->local_rc == 2u);
    pion_rc_dec(st);
    assert(atomic_load(&g_drop_count) == 4 && TEST_HDR(bor)->local_rc == 1u);
    pion_rc_dec(bor);

    /* Frozen capture (owner_tid == 0): the retain goes to shared_rc. */
    void *fz = test_node_new(6, NULL);
    pion_rc_freeze(fz);
    uint32_t s0 = atomic_load(&TEST_HDR(fz)->shared_rc);
    uint64_t *cf = (uint64_t *)pion_box2(PION_TAG_CLOSURE | (2u << 4) | (2u << 9), 0u, (uint64_t)(uintptr_t)fz);
    assert(atomic_load(&TEST_HDR(fz)->shared_rc) == s0 + 1u);
    pion_rc_dec(cf);
    assert(atomic_load(&TEST_HDR(fz)->shared_rc) == s0);
    pion_rc_dec(fz);
    assert(atomic_load(&g_drop_count) == 6);
    printf("[PASS] box_ctors\n");
}

/* Constant-meta entries pion_box<n>_m<hex> (SPEC.md §4.2): each equals
 * pion_box<n>(0x<hex>, ...) and pion_box<n>_r(..., 0x<hex>). Slots in the drop or retain mask get a fresh RC
 * node, the others a scalar; the borrowed ones must be retained once, the
 * owned ones released by the box's drop. "st" runs the slab fast path
 * (meta < 512), "mt" the slow path of every entry. */
static void box_spec_prep(int n, uint32_t meta, uint64_t *v) {
    uint32_t m = (1u << n) - 1u, dm = (meta >> 4) & m, rc = (meta >> 9) & m;
    assert((rc & ~dm) == 0u);
    for (int i = 0; i < n; i++) {
        v[i] = ((dm | rc) >> i) & 1u ? (uint64_t)(uintptr_t)test_node_new(100 + i, NULL) : 0x1000u + (uint64_t)i;
    }
}

static void box_spec_verify(int n, uint32_t meta, const uint64_t *v, uint64_t *o) {
    uint32_t m = (1u << n) - 1u, dm = (meta >> 4) & m, rc = (meta >> 9) & m;
    assert(o != NULL && TEST_HDR(o)->type_tag == (meta & 15u) && TEST_HDR(o)->local_rc == 1u);
    assert(TEST_HDR(o)->drop_fn == (PionDropFn)(uintptr_t)dm);
    assert(((TEST_HDR(o)->flags & PION_FLAG_DROP_MASK) != 0) == (dm != 0u));
    for (int i = 0; i < n; i++) {
        assert(o[i] == v[i]);
        if ((dm >> i) & 1u) assert(TEST_HDR((void *)(uintptr_t)v[i])->local_rc == ((rc >> i) & 1u ? 2u : 1u));
    }
    int64_t before = atomic_load(&g_drop_count);
    pion_rc_dec(o);
    assert(atomic_load(&g_drop_count) == before + __builtin_popcount(dm & ~rc));
    for (int i = 0; i < n; i++) {
        if ((rc >> i) & 1u) {
            assert(TEST_HDR((void *)(uintptr_t)v[i])->local_rc == 1u);
            pion_rc_dec((void *)(uintptr_t)v[i]);
        }
    }
    assert(atomic_load(&g_drop_count) == before + __builtin_popcount(dm));
}

#define TEST_BOX_ARGS2 v[0], v[1]
#define TEST_BOX_ARGS3 v[0], v[1], v[2]
#define TEST_BOX_ARGS4 v[0], v[1], v[2], v[3]
#define TEST_BOX_ARGS5 v[0], v[1], v[2], v[3], v[4]
#define TEST_BOX_SPEC(n, hex, meta) do { \
        uint64_t v[5]; \
        box_spec_prep(n, meta, v); \
        box_spec_verify(n, meta, v, (uint64_t *)pion_box##n##_m##hex(TEST_BOX_ARGS##n)); \
        box_spec_prep(n, meta, v); \
        box_spec_verify(n, meta, v, (uint64_t *)pion_box##n(meta, TEST_BOX_ARGS##n)); \
        box_spec_prep(n, meta, v); \
        box_spec_verify(n, meta, v, (uint64_t *)pion_box##n##_r(TEST_BOX_ARGS##n, meta)); \
        count++; \
    } while (0)
/* The meta-last entry the compiler calls for metas without a stub. */
#define TEST_BOX_R(n, meta) do { \
        uint64_t v[5]; \
        box_spec_prep(n, meta, v); \
        box_spec_verify(n, meta, v, (uint64_t *)pion_box##n##_r(TEST_BOX_ARGS##n, meta)); \
        box_spec_prep(n, meta, v); \
        box_spec_verify(n, meta, v, (uint64_t *)pion_box##n(meta, TEST_BOX_ARGS##n)); \
        count_r++; \
    } while (0)

static void test_box_spec_stubs(const char *phase) {
    atomic_store(&g_drop_count, 0);
    int count = 0;
    for (int round = 0; round < 3; round++) {
        TEST_BOX_SPEC(2, 0004, 0x0004u);
        TEST_BOX_SPEC(2, 0005, 0x0005u);
        TEST_BOX_SPEC(2, 0006, 0x0006u);
        TEST_BOX_SPEC(2, 0014, 0x0014u);
        TEST_BOX_SPEC(2, 0025, 0x0025u);
        TEST_BOX_SPEC(2, 0034, 0x0034u);
        TEST_BOX_SPEC(2, 0426, 0x0426u);
        TEST_BOX_SPEC(3, 0045, 0x0045u);
        TEST_BOX_SPEC(3, 0065, 0x0065u);
        TEST_BOX_SPEC(3, 0074, 0x0074u);
        TEST_BOX_SPEC(3, 0c66, 0x0c66u);
        TEST_BOX_SPEC(4, 0004, 0x0004u);
        TEST_BOX_SPEC(4, 00e5, 0x00e5u);
        TEST_BOX_SPEC(4, 1ce6, 0x1ce6u);
        TEST_BOX_SPEC(5, 01e5, 0x01e5u);
        TEST_BOX_SPEC(5, 3de6, 0x3de6u);
    }
    assert(count == 48);
    /* 3 boxes per entry per round; every RC slot node dropped exactly once. */
    assert(atomic_load(&g_drop_count) == 3 * 3 * (0 + 0 + 0 + 1 + 1 + 2 + 1 + 1 + 2 + 3 + 2 + 0 + 3 + 3 + 4 + 4));
    /* Metas without a stub through pion_box<n>_r (and the pion_box<n> forwarder):
     * owned slots on the fast path (meta < 512), every slot borrowed on the slow
     * path, and the widest masks. */
    atomic_store(&g_drop_count, 0);
    int count_r = 0;
    for (int round = 0; round < 3; round++) {
        TEST_BOX_R(2, 0x0016u);
        TEST_BOX_R(2, 0x0634u);
        TEST_BOX_R(3, 0x0075u);
        TEST_BOX_R(3, 0x0e75u);
        TEST_BOX_R(4, 0x00f4u);
        TEST_BOX_R(4, 0x1ef4u);
        TEST_BOX_R(4, 0x0a54u);
        TEST_BOX_R(5, 0x01f4u);
        TEST_BOX_R(5, 0x3ff6u);
        TEST_BOX_R(5, 0x2b56u);
    }
    assert(count_r == 30);
    assert(atomic_load(&g_drop_count) == 3 * 2 * (1 + 2 + 3 + 3 + 4 + 4 + 2 + 5 + 5 + 3));
    printf("[PASS] box_spec_stubs (%s, 16 entries, 10 _r metas)\n", phase);
}
#undef TEST_BOX_SPEC
#undef TEST_BOX_R

static void box_mt_worker(void *env) {
    for (int i = 0; i < 1000; i++) {
        uint64_t *c = (uint64_t *)pion_box2(PION_TAG_CLOSURE | (2u << 4) | (2u << 9), 0u, (uint64_t)(uintptr_t)env);
        uint64_t *o = (uint64_t *)pion_box1(PION_TAG_STRUCT, (uint64_t)i);
        assert(c[1] == (uint64_t)(uintptr_t)env && o[0] == (uint64_t)i);
        pion_rc_dec(o);
        pion_rc_dec(c);
    }
}

/* MT: worker threads box a frozen shared capture; retains and releases balance. */
static void test_mt_box_ctors(void) {
    atomic_store(&g_drop_count, 0);
    void *fz = test_node_new(8, NULL);
    pion_rc_freeze(fz);
    uint32_t s0 = atomic_load(&TEST_HDR(fz)->shared_rc);
    void *sc = pion_scope_begin();
    for (int i = 0; i < 8; i++) pion_scope_spawn(sc, box_mt_worker, fz);
    pion_scope_end(sc);
    assert(atomic_load(&TEST_HDR(fz)->shared_rc) == s0 && atomic_load(&g_drop_count) == 0);
    pion_rc_dec(fz);
    assert(atomic_load(&g_drop_count) == 1);
    printf("[PASS] mt_box_ctors (8 threads)\n");
}

static void test_string_and_strbuf(void) {
    void *a = pion_str_from_cstr("hello", 5);
    void *b = pion_str_from_cstr(", pion!", -1);
    void *c = pion_str_concat(a, b);
    assert(pion_str_len(c) == 12);
    assert(pion_str_byte_at(c, 7) == 'p');

    void *expected = pion_str_from_cstr("hello, pion!", 12);
    assert(pion_str_eq(c, expected) == 1);
    assert(pion_str_cmp(c, expected) == 0);
    assert(pion_str_cmp(a, c) < 0);
    assert(pion_str_cmp(c, a) > 0);

    void *sl = pion_str_slice(c, 7, 11);
    void *pions = pion_str_from_cstr("pion", 4);
    assert(pion_str_eq(sl, pions) == 1);

    void *num_s = pion_int_to_str(-9876543210LL);
    int32_t ok = 0;
    assert(pion_str_to_int(num_s, &ok) == -9876543210LL && ok == 1);

    /* Force repeated growth on both single-byte and string writes. */
    void *empty = pion_str_from_cstr("", 0);
    pion_strbuf_push_byte(NULL, 'x');
    pion_strbuf_push_str(NULL, a);
    pion_strbuf_push_int(NULL, 1);
    for (int bytes = 0; bytes <= 1; bytes++) {
        PionStrBuf *buf = pion_strbuf_new(64);
        for (int i = 0; i < 512; i++) {
            pion_strbuf_push_str(buf, empty);
            pion_strbuf_push_str(buf, NULL);
            if (bytes) pion_strbuf_push_byte(buf, 0x178);
            else pion_strbuf_push_str(buf, a);
            assert(buf->len == (i + 1) * (bytes ? 1 : 5));
            assert(buf->data[buf->len] == '\0');
        }
        for (int i = 0; i < 512; i++) {
            if (bytes) assert(buf->data[i] == 'x');
            else assert(memcmp(buf->data + 5 * i, "hello", 5) == 0);
        }
        pion_rc_dec(buf);
    }
    pion_rc_dec(empty);

    /* Include the NUL in the capacity check: exact fit, then one byte over. */
    for (int extra = 0; extra <= 1; extra++) {
        PionStrBuf *buf = pion_strbuf_new(64);
        char *data = buf->data;
        int prefix = 75 + extra;
        for (int i = 0; i < prefix; i++) pion_strbuf_push_byte(buf, 'x');
        pion_strbuf_push_int(buf, 1061);
        if (extra == 0) {
            assert(buf->cap == 80 && buf->data == data);
        } else {
            assert(buf->cap >= 81 && buf->data != data);
        }
        assert(buf->len == prefix + 4 && buf->data[buf->len] == '\0');
        for (int i = 0; i < prefix; i++) assert(buf->data[i] == 'x');
        assert(strcmp(buf->data + prefix, "1061") == 0);
        pion_rc_dec(buf);
    }

    /* Native concat scratch has no PionObjHeader and must never grow. */
    {
        struct { unsigned char before; char stack_buf[24]; unsigned char after; } guard = { 0xa5, {0}, 0x5a };
        PionStrBuf stack_sb = { 0, 24, guard.stack_buf };
        const int64_t vals[] = { 0, 1061, -1, INT64_MIN, INT64_MAX };
        for (size_t i = 0; i < sizeof(vals) / sizeof(vals[0]); i++) {
            char want[24];
            int n = snprintf(want, sizeof(want), "%" PRId64, vals[i]);
            assert(n > 0 && n < (int)sizeof(want));
            stack_sb.len = 0;
            memset(guard.stack_buf, '!', sizeof(guard.stack_buf));
            pion_strbuf_push_int(&stack_sb, vals[i]);
            assert(stack_sb.data == guard.stack_buf && stack_sb.cap == 24);
            assert(stack_sb.len == n && stack_sb.data[n] == '\0');
            assert(memcmp(stack_sb.data, want, (size_t)n) == 0);
            assert(guard.before == 0xa5 && guard.after == 0x5a);
        }
    }

    /* Integer digit groups and signed limits, including consecutive writes. */
    const int64_t edge_vals[] = {
        0LL, 1LL, -1LL, 9LL, -9LL, 10LL, -10LL, 99LL, -99LL, 100LL, -100LL,
        999, 1000, 9999, 10000, 99999999, 100000000,
        9223372036854775807LL, (-9223372036854775807LL - 1LL)
    };
    const char *edge_strs[] = {
        "0", "1", "-1", "9", "-9", "10", "-10", "99", "-99", "100", "-100",
        "999", "1000", "9999", "10000", "99999999", "100000000",
        "9223372036854775807", "-9223372036854775808"
    };
    PionStrBuf *ints = pion_strbuf_new(64);
    for (size_t i = 0; i < sizeof(edge_vals) / sizeof(edge_vals[0]); i++) {
        void *es = pion_int_to_str(edge_vals[i]);
        void *ex = pion_str_from_cstr(edge_strs[i], -1);
        assert(pion_str_eq(es, ex) == 1);
        int64_t start = ints->len;
        pion_strbuf_push_int(ints, edge_vals[i]);
        assert(ints->len == start + (int64_t)strlen(edge_strs[i]));
        assert(strcmp(ints->data + start, edge_strs[i]) == 0);
        void *esb = pion_strbuf_new(8);
        pion_strbuf_push_int(esb, edge_vals[i]);
        void *esb_s = pion_strbuf_to_str(esb);
        assert(pion_str_eq(esb_s, ex) == 1);
        pion_rc_dec(es);
        pion_rc_dec(ex);
        pion_rc_dec(esb);
        pion_rc_dec(esb_s);
    }

    pion_rc_dec(ints);

    /* C ABI math sqrt fallback */
    assert(pion_math_sqrt(1764.0) == 42.0);
    assert(pion_math_sqrt(0.0) == 0.0);

    void *bad = pion_str_from_cstr("123abc", 6);
    assert(pion_str_to_int(bad, &ok) == 0 && ok == 0);
    void *ws = pion_str_from_cstr(" 42", 3);
    assert(pion_str_to_int(ws, &ok) == 0 && ok == 0);

    /* StringBuilder */
    void *sb = pion_strbuf_new(4);
    pion_strbuf_push_str(sb, a);
    pion_strbuf_push_byte(sb, ':');
    pion_strbuf_push_int(sb, 42);
    for (int i = 0; i < 40; i++) {
        pion_strbuf_push_byte(sb, 'x');
    }
    void *built = pion_strbuf_to_str(sb);
    assert(pion_str_len(built) == 5 + 1 + 2 + 40);
    assert(pion_str_byte_at(built, 5) == ':');
    assert(pion_str_byte_at(built, 6) == '4');
    assert(pion_str_byte_at(built, 7) == '2');

    /* StringBuilder reset + UTF-8 push_char */
    pion_strbuf_reset(sb);
    pion_strbuf_push_char(sb, 'A');       /* 1 byte */
    pion_strbuf_push_char(sb, 0x00E9);    /* é: 2 bytes */
    pion_strbuf_push_char(sb, 0x4E2D);    /* 中: 3 bytes */
    pion_strbuf_push_char(sb, 0x1F600);   /* 😀: 4 bytes */
    void *utf8_s = pion_strbuf_to_str(sb);
    assert(pion_str_len(utf8_s) == 10);
    assert(pion_str_byte_at(utf8_s, 0) == 'A');
    assert(pion_str_byte_at(utf8_s, 1) == 0xC3);
    assert(pion_str_byte_at(utf8_s, 2) == 0xA9);
    assert(pion_str_byte_at(utf8_s, 3) == 0xE4);
    assert(pion_str_byte_at(utf8_s, 6) == 0xF0);

    /* StringBuilder::to_bytes, take_bytes, write_builder */
    {
        /* 1. Empty sb */
        void *sb_empty = pion_strbuf_new(0);
        void *b0 = pion_strbuf_to_bytes(sb_empty);
        assert(pion_bytes_len(b0) == 0);
        void *b1 = pion_strbuf_take_bytes(sb_empty);
        assert(pion_bytes_len(b1) == 0);
        assert(((PionStrBuf *)sb_empty)->len == 0);
        pion_rc_dec(b0);
        pion_rc_dec(b1);
        pion_rc_dec(sb_empty);

        /* 2. Inline storage stays with the builder, even when uniquely owned. */
        PionStrBuf *small = pion_strbuf_new(32);
        for (int i = 0; i < 48; i++) pion_strbuf_push_byte(small, i + 1);
        assert(small->data == (char *)(small + 1) && small->cap == 80);
        assert(TEST_HDR(small)->drop_fn == NULL);
        PionBytes *copy = pion_strbuf_to_bytes(small);
        assert(copy->data != (uint8_t *)small->data && small->len == 48);
        PionBytes *taken = pion_strbuf_take_bytes(small);
        assert(taken->data != (uint8_t *)small->data && taken->data == (uint8_t *)(taken + 1));
        assert(small->len == 0 && small->data == (char *)(small + 1));
        pion_strbuf_push_byte(small, 'X');
        pion_rc_dec(small);
        assert(copy->len == 48 && taken->len == 48);
        for (int i = 0; i < 48; i++) {
            assert(copy->data[i] == i + 1 && taken->data[i] == i + 1);
        }
        pion_rc_dec(copy);
        pion_rc_dec(taken);

        PionStrBuf *frozen = pion_strbuf_new(80);
        pion_rc_freeze(frozen);
        for (int i = 0; i < 79; i++) pion_strbuf_push_byte(frozen, i);
        assert(frozen->data == (char *)(frozen + 1) && frozen->data[79] == '\0');
        for (int i = 79; i < 81; i++) pion_strbuf_push_byte(frozen, i);
        assert(frozen->data != (char *)(frozen + 1) && TEST_HDR(frozen)->drop_fn != NULL);
        assert(frozen->data[78] == 78 && frozen->data[81] == '\0');
        pion_rc_dec(frozen);

        /* Promoted buffers: non-destructive to_bytes, then zero-copy take_bytes. */
        const int64_t sizes[2] = { 128, 80000 };
        for (int si = 0; si < 2; si++) {
            int64_t n = sizes[si];
            PionStrBuf *sbu = pion_strbuf_new(32);
            assert(sbu->data == (char *)(sbu + 1) && TEST_HDR(sbu)->drop_fn == NULL);
            for (int64_t i = 0; i < n; i++) {
                pion_strbuf_push_byte(sbu, (int32_t)((i * 31 + 7) & 0xFF));
            }
            assert(sbu->data != (char *)(sbu + 1) && TEST_HDR(sbu)->drop_fn != NULL);
            void *cp = pion_strbuf_to_bytes(sbu);
            assert(pion_bytes_len(cp) == n);
            assert(sbu->len == n);
            assert(((PionBytes *)cp)->data != (uint8_t *)sbu->data);
            for (int64_t i = 0; i < n; i++) {
                assert(pion_bytes_get(cp, i) == (int32_t)((i * 31 + 7) & 0xFF));
            }
            pion_rc_dec(cp);

            /* Unique rc == 1 -> zero-copy buffer steal */
            char *orig_ptr = sbu->data;
            int64_t orig_cap = sbu->cap;
            void *tk = pion_strbuf_take_bytes(sbu);
            assert(pion_bytes_len(tk) == n);
            assert(((PionBytes *)tk)->data == (uint8_t *)orig_ptr);
            assert(((PionBytes *)tk)->cap == orig_cap);
            assert(sbu->len == 0);
            assert(sbu->cap == 0);
            assert(sbu->data == NULL);
            for (int64_t i = 0; i < n; i++) {
                assert(pion_bytes_get(tk, i) == (int32_t)((i * 31 + 7) & 0xFF));
            }
            pion_rc_dec(tk);

            /* Post-take_bytes (data == NULL, cap == 0, len == 0): all ops must be safe */
            assert(sbu->len == 0);
            pion_strbuf_reset(sbu);
            void *empty_s = pion_strbuf_to_str(sbu);
            assert(pion_str_len(empty_s) == 0);
            pion_rc_dec(empty_s);
            void *empty_b = pion_strbuf_to_bytes(sbu);
            assert(pion_bytes_len(empty_b) == 0);
            pion_rc_dec(empty_b);
            void *empty_tk = pion_strbuf_take_bytes(sbu);
            assert(pion_bytes_len(empty_tk) == 0);
            pion_rc_dec(empty_tk);
            pion_strbuf_push_buf(sbu, sbu);
            assert(sbu->len == 0);

            pion_strbuf_push_byte(sbu, 'X');
            pion_strbuf_push_char(sbu, 0x00E9);
            pion_strbuf_push_str(sbu, a);
            pion_strbuf_push_slice(sbu, a, 1, 4);
            pion_strbuf_push_int(sbu, 99);
            void *rebuilt = pion_strbuf_take_bytes(sbu);
            assert(pion_bytes_len(rebuilt) == 1 + 2 + 5 + 3 + 2);
            assert(sbu->len == 0);
            assert(pion_bytes_get(rebuilt, 0) == 'X');
            assert(pion_bytes_get(rebuilt, 1) == 0xC3);
            assert(pion_bytes_get(rebuilt, 2) == 0xA9);
            assert(pion_bytes_get(rebuilt, 3) == 'h');
            assert(pion_bytes_get(rebuilt, 12) == '9');
            pion_rc_dec(rebuilt);
            pion_rc_dec(sbu);
        }

        /* 3. Shared rc == 2: copy fallback + deterministic clear */
        void *sbs = pion_strbuf_new(256);
        pion_strbuf_push_str(sbs, a);
        pion_rc_inc(sbs); /* rc == 2 */
        char *shared_ptr = ((PionStrBuf *)sbs)->data;
        void *tk_shared = pion_strbuf_take_bytes(sbs);
        assert(pion_bytes_len(tk_shared) == 5);
        assert(((PionBytes *)tk_shared)->data != (uint8_t *)shared_ptr);
        assert(((PionStrBuf *)sbs)->len == 0);
        assert(pion_bytes_get(tk_shared, 0) == 'h');
        assert(pion_bytes_get(tk_shared, 4) == 'o');
        pion_rc_dec(tk_shared);
        pion_rc_dec(sbs);
        pion_rc_dec(sbs);

        /* 4. FROZEN & IMMORTAL: no pointer steal (cross-thread slab safety) + deterministic clear */
        void *sbf = pion_strbuf_new(256);
        pion_strbuf_push_str(sbf, a);
        pion_rc_freeze(sbf);
        char *frozen_ptr = ((PionStrBuf *)sbf)->data;
        void *tk_frozen = pion_strbuf_take_bytes(sbf);
        assert(pion_bytes_len(tk_frozen) == 5);
        assert(((PionBytes *)tk_frozen)->data != (uint8_t *)frozen_ptr);
        assert(((PionStrBuf *)sbf)->len == 0);
        assert(pion_bytes_get(tk_frozen, 0) == 'h');
        void *sbf_src = pion_strbuf_new(32);
        pion_strbuf_push_str(sbf_src, a);
        pion_strbuf_push_buf(sbf, sbf_src);
        assert(((PionStrBuf *)sbf)->len == 5);
        pion_strbuf_reset(sbf);
        assert(((PionStrBuf *)sbf)->len == 0);
        pion_rc_dec(tk_frozen);
        pion_rc_dec(sbf);

        void *sbi = pion_strbuf_new(256);
        pion_strbuf_push_str(sbi, a);
        pion_rc_freeze(sbi);
        pion_rc_immortalize(sbi);
        char *imm_ptr = ((PionStrBuf *)sbi)->data;
        void *tk_imm = pion_strbuf_take_bytes(sbi);
        assert(pion_bytes_len(tk_imm) == 5);
        assert(((PionBytes *)tk_imm)->data != (uint8_t *)imm_ptr);
        assert(((PionStrBuf *)sbi)->len == 0);
        assert(pion_bytes_get(tk_imm, 0) == 'h');
        pion_strbuf_push_buf(sbi, sbf_src);
        assert(((PionStrBuf *)sbi)->len == 5);
        pion_strbuf_reset(sbi);
        assert(((PionStrBuf *)sbi)->len == 0);
        pion_rc_dec(tk_imm);
        pion_rc_dec(sbf_src);
        /* Free immortal test object explicitly so LeakSanitizer stays clean */
        pion_destroy_obj(sbi);

        /* 5. write_builder: cross-builder + self-concatenation across realloc */
        void *sb1 = pion_strbuf_new(32);
        void *sb2 = pion_strbuf_new(32);
        pion_strbuf_push_str(sb1, a); /* "hello" */
        pion_strbuf_push_str(sb2, b); /* ", pion!" */
        pion_strbuf_push_buf(sb1, sb2);
        void *joined = pion_strbuf_to_str(sb1);
        assert(pion_str_eq(joined, expected) == 1);
        pion_rc_dec(joined);

        /* Self-concatenation triggering multiple growths (12 -> 24 -> 48 -> 96 -> ... -> 98304) */
        for (int k = 0; k < 13; k++) {
            pion_strbuf_push_buf(sb1, sb1);
        }
        int64_t expected_len = 12LL << 13;
        assert(((PionStrBuf *)sb1)->len == expected_len);
        void *self_b = pion_strbuf_take_bytes(sb1);
        assert(pion_bytes_len(self_b) == expected_len);
        assert(((PionStrBuf *)sb1)->len == 0);
        for (int64_t off = 0; off < expected_len; off += 12) {
            assert(pion_bytes_get(self_b, off) == 'h');
            assert(pion_bytes_get(self_b, off + 7) == 'p');
            assert(pion_bytes_get(self_b, off + 11) == '!');
        }
        /* Post-take_bytes write_builder from another builder */
        pion_strbuf_push_buf(sb1, sb2);
        assert(((PionStrBuf *)sb1)->len == 7);
        pion_rc_dec(self_b);
        pion_rc_dec(sb1);
        pion_rc_dec(sb2);

        /* 6. write_bytes lowers to pion_strbuf_push_buf(sb, Bytes): empty, inline (<= 464 B),
         * out-of-line and read-only mmap (cap < 0) Bytes, each NUL-terminated after the copy. */
        static const int64_t wb_sizes[] = {0, 1, 64, 464, 465, 4096, 70000};
        void *sbw = pion_strbuf_new(0);
        int64_t wb_total = 0;
        for (size_t si = 0; si < sizeof(wb_sizes) / sizeof(wb_sizes[0]); si++) {
            int64_t n = wb_sizes[si];
            void *bw = pion_bytes_new(n);
            for (int64_t i = 0; i < n; i++) pion_bytes_set(bw, i, (int32_t)((i * 31 + n) & 0xFF));
            int64_t saved_cap = ((PionBytes *)bw)->cap;
            if (si & 1) ((PionBytes *)bw)->cap = -n; /* fs_mmap_ro shape: cap is never read */
            pion_strbuf_push_buf(sbw, bw);
            ((PionBytes *)bw)->cap = saved_cap;
            PionStrBuf *s = (PionStrBuf *)sbw;
            assert(s->len == wb_total + n);
            assert(s->data[s->len] == '\0');
            for (int64_t i = 0; i < n; i++) {
                assert((uint8_t)s->data[wb_total + i] == (uint8_t)((i * 31 + n) & 0xFF));
            }
            wb_total += n;
            pion_rc_dec(bw);
        }
        void *wb_tk = pion_strbuf_take_bytes(sbw);
        assert(pion_bytes_len(wb_tk) == wb_total);
        /* After take_bytes (data == NULL, cap == 0) write_bytes must grow from scratch. */
        void *wb_small = pion_bytes_new(3);
        pion_bytes_set(wb_small, 0, 'x');
        pion_bytes_set(wb_small, 1, 0);
        pion_bytes_set(wb_small, 2, 'y');
        pion_strbuf_push_buf(sbw, wb_small);
        assert(((PionStrBuf *)sbw)->len == 3);
        assert(((PionStrBuf *)sbw)->data[0] == 'x' && ((PionStrBuf *)sbw)->data[1] == 0);
        assert(((PionStrBuf *)sbw)->data[2] == 'y' && ((PionStrBuf *)sbw)->data[3] == '\0');
        pion_rc_dec(wb_small);
        pion_rc_dec(wb_tk);
        pion_rc_dec(sbw);

        /* Strict aliasing (C11 6.5p7): push_buf must see a PionBytes' len / data written
         * through PionBytes lvalues right before the call, rewritten between two calls. */
        {
            PionBytes *ab = (PionBytes *)pion_bytes_new(8);
            void *asb = pion_strbuf_new(0);
            for (int i = 0; i < 8; i++) ab->data[i] = (uint8_t)('a' + i);
            ab->len = 3;
            pion_strbuf_push_buf(asb, ab);
            ab->len = 5;
            ab->data[0] = 'Z';
            pion_strbuf_push_buf(asb, ab);
            PionStrBuf *as = (PionStrBuf *)asb;
            assert(as->len == 8 && memcmp(as->data, "abcZbcde", 8) == 0 && as->data[8] == '\0');
            /* sb == other: self-append across a reallocation keeps the old bytes. */
            for (int k = 0; k < 6; k++) pion_strbuf_push_buf(asb, asb);
            assert(as->len == 8 * 64 && as->data[as->len] == '\0');
            for (int64_t off = 0; off < as->len; off += 8) assert(memcmp(as->data + off, "abcZbcde", 8) == 0);
            ab->len = 8;
            pion_rc_dec(ab);
            pion_rc_dec(asb);
        }
    }

    pion_rc_dec(a);
    pion_rc_dec(b);
    pion_rc_dec(c);
    pion_rc_dec(expected);
    pion_rc_dec(sl);
    pion_rc_dec(pions);
    pion_rc_dec(num_s);
    pion_rc_dec(bad);
    pion_rc_dec(ws);
    pion_rc_dec(sb);
    pion_rc_dec(built);
    pion_rc_dec(utf8_s);
    printf("[PASS] string_and_strbuf\n");
}

static void test_stdlib_string_bytes_math(void) {
    /* Math */
    assert(pion_math_abs(-3.5) == 3.5);
    assert(pion_math_abs(0.0) == 0.0);
    assert(pion_math_abs(7.25) == 7.25);
    assert(pion_math_floor(2.9) == 2.0);
    assert(pion_math_floor(-2.1) == -3.0);
    assert(pion_math_ceil(2.1) == 3.0);
    assert(pion_math_ceil(-2.9) == -2.0);
    assert(fabs(pion_math_sin(0.0)) < 1e-12);
    assert(fabs(pion_math_cos(0.0) - 1.0) < 1e-12);
    assert(fabs(pion_math_pow(2.0, 10.0) - 1024.0) < 1e-12);
    assert(fabs(pion_math_pow(9.0, 0.5) - 3.0) < 1e-12);

    /* starts_with / ends_with / contains / index_of */
    void *s = pion_str_from_cstr("hello, 世界! hello", -1);
    void *empty = pion_str_from_cstr("", 0);
    void *p_hello = pion_str_from_cstr("hello", -1);
    void *p_world = pion_str_from_cstr("世界", -1);
    void *p_bang = pion_str_from_cstr("!", 1);
    void *p_long = pion_str_from_cstr("hello, 世界! hello world", -1);
    void *p_miss = pion_str_from_cstr("xyz", 3);

    assert(pion_str_starts_with(s, p_hello) == 1);
    assert(pion_str_starts_with(s, empty) == 1);
    assert(pion_str_starts_with(s, p_long) == 0);
    assert(pion_str_starts_with(empty, empty) == 1);
    assert(pion_str_starts_with(empty, p_bang) == 0);
    assert(pion_str_starts_with(NULL, NULL) == 1);

    assert(pion_str_ends_with(s, p_hello) == 1);
    assert(pion_str_ends_with(s, empty) == 1);
    assert(pion_str_ends_with(s, p_long) == 0);
    assert(pion_str_ends_with(empty, p_bang) == 0);

    assert(pion_str_index_of(s, empty) == 0);
    assert(pion_str_index_of(empty, empty) == 0);
    assert(pion_str_index_of(s, p_hello) == 0);
    assert(pion_str_index_of(s, p_world) == 7);
    assert(pion_str_index_of(s, p_bang) == 13);
    assert(pion_str_index_of(s, p_miss) == -1);
    assert(pion_str_index_of(s, p_long) == -1);
    assert(pion_str_contains(s, p_world) == 1);
    assert(pion_str_contains(s, p_miss) == 0);
    assert(pion_str_contains(empty, empty) == 1);

    /* trim */
    void *ws1 = pion_str_from_cstr(" \t\r\n  hi \t there \r\n ", -1);
    void *tr1 = pion_str_trim(ws1);
    void *exp_tr1 = pion_str_from_cstr("hi \t there", -1);
    assert(pion_str_eq(tr1, exp_tr1) == 1);

    void *ws_all = pion_str_from_cstr(" \t\r\n ", -1);
    void *tr_all = pion_str_trim(ws_all);
    assert(pion_str_len(tr_all) == 0);

    void *tr_empty = pion_str_trim(empty);
    assert(pion_str_len(tr_empty) == 0);
    void *tr_null = pion_str_trim(NULL);
    assert(pion_str_len(tr_null) == 0);

    /* split */
    void *csv = pion_str_from_cstr(",a,,b,", -1);
    void *comma = pion_str_from_cstr(",", 1);
    void *parts = pion_str_split(csv, comma);
    assert(pion_arr_len(parts) == 5);
    const char *exp_parts[] = {"", "a", "", "b", ""};
    for (int i = 0; i < 5; i++) {
        void *ep = pion_str_from_cstr(exp_parts[i], -1);
        assert(pion_str_eq((void *)(uintptr_t)pion_arr_get(parts, i), ep) == 1);
        pion_rc_dec(ep);
    }

    /* split empty string with non-empty sep -> [""] */
    void *parts_empty = pion_str_split(empty, comma);
    assert(pion_arr_len(parts_empty) == 1);
    assert(pion_str_len((void *)(uintptr_t)pion_arr_get(parts_empty, 0)) == 0);

    /* split with empty sep -> per UTF-8 scalar (empty -> []) */
    void *abc = pion_str_from_cstr("abc", 3);
    void *parts_bytes = pion_str_split(abc, empty);
    assert(pion_arr_len(parts_bytes) == 3);
    assert(pion_str_byte_at((void *)(uintptr_t)pion_arr_get(parts_bytes, 0), 0) == 'a');
    assert(pion_str_byte_at((void *)(uintptr_t)pion_arr_get(parts_bytes, 2), 0) == 'c');
    void *parts_ee = pion_str_split(empty, empty);
    assert(pion_arr_len(parts_ee) == 0);
    void *parts_ne = pion_str_split(NULL, empty);
    assert(pion_arr_len(parts_ne) == 0);
    pion_rc_dec(parts_ne);

    /* split with empty sep -> one part per UTF-8 scalar; a byte that does not
     * start a well-formed scalar is its own 1-byte part (Go strings.Split). */
    {
        static const struct { const char *s; int64_t len; const char *want; } cases[] = {
            {"a\xc3\xb1", 3, "1,2"},                       /* "añ" */
            {"\xe4\xb8\xad\xe6\x96\x87", 6, "3,3"},          /* "中文" */
            {"a\xf0\x9f\x9a\x80" "b", 6, "1,4,1"},           /* "a🚀b" */
            {"\xc2\x80\xdf\xbf\xe0\xa0\x80\xef\xbf\xbf\xf0\x90\x80\x80\xf4\x8f\xbf\xbf", 18, "2,2,3,3,4,4"},
            {"\xc3", 1, "1"},                               /* truncated at end */
            {"\xe4\xb8", 2, "1,1"},                         /* truncated 3-byte */
            {"\xf0\x9f\x9a", 3, "1,1,1"},                   /* truncated 4-byte */
            {"\x80\xbf" "a", 3, "1,1,1"},                     /* lone continuation */
            {"\xc3" "a", 2, "1,1"},                           /* bad continuation */
            {"\xc0\x80\xc1\xbf", 4, "1,1,1,1"},              /* overlong 2-byte (C0/C1) */
            {"\xe0\x80\xaf", 3, "1,1,1"},                    /* overlong 3-byte */
            {"\xf0\x8f\xbf\xbf", 4, "1,1,1,1"},              /* overlong 4-byte */
            {"\xed\xa0\x80\xed\x9f\xbf", 6, "1,1,1,3"},      /* surrogate, then U+D7FF */
            {"\xf4\x90\x80\x80", 4, "1,1,1,1"},              /* > U+10FFFF */
            {"\xf5\x80\xf8\xff\xfe", 5, "1,1,1,1,1"},         /* invalid lead bytes */
            {"a\0" "b", 3, "1,1,1"},                         /* embedded NUL */
        };
        for (size_t ci = 0; ci < sizeof(cases) / sizeof(cases[0]); ci++) {
            void *src = pion_str_from_cstr(cases[ci].s, cases[ci].len);
            void *pr = pion_str_split(src, empty);
            char got[64];
            int gl = 0;
            int64_t off = 0;
            for (int64_t j = 0; j < pion_arr_len(pr); j++) {
                PionString *part = (PionString *)(uintptr_t)pion_arr_get(pr, j);
                assert(memcmp(part->data, cases[ci].s + off, (size_t)part->len) == 0);
                assert(part->data[part->len] == 0);
                off += part->len;
                gl += snprintf(got + gl, sizeof(got) - (size_t)gl, "%s%lld", j ? "," : "", (long long)part->len);
            }
            assert(off == cases[ci].len);
            if (strcmp(got, cases[ci].want) != 0) {
                fprintf(stderr, "split(\"\") case %zu: got %s want %s\n", ci, got, cases[ci].want);
                assert(0);
            }
            pion_rc_dec(pr);
            pion_rc_dec(src);
        }
    }

    /* split overlapping pattern */
    void *aaa = pion_str_from_cstr("aaa", 3);
    void *aa = pion_str_from_cstr("aa", 2);
    void *parts_ov = pion_str_split(aaa, aa);
    assert(pion_arr_len(parts_ov) == 2);
    assert(pion_str_len((void *)(uintptr_t)pion_arr_get(parts_ov, 0)) == 0);
    assert(pion_str_byte_at((void *)(uintptr_t)pion_arr_get(parts_ov, 1), 0) == 'a');

    /* replace */
    void *rep_grow = pion_str_replace(s, p_hello, p_world);
    void *exp_grow = pion_str_from_cstr("世界, 世界! 世界", -1);
    assert(pion_str_eq(rep_grow, exp_grow) == 1);

    void *rep_del = pion_str_replace(s, p_hello, empty);
    void *exp_del = pion_str_from_cstr(", 世界! ", -1);
    assert(pion_str_eq(rep_del, exp_del) == 1);

    /* replace empty from -> retain original without infinite loop */
    void *rep_empty_from = pion_str_replace(s, empty, p_bang);
    assert(rep_empty_from == s);
    assert(pion_str_eq(rep_empty_from, s) == 1);

    /* replace miss -> retain original */
    void *rep_miss = pion_str_replace(s, p_miss, p_bang);
    assert(rep_miss == s);

    /* Bytes: new / len / get / set / slice (clamped) / concat / str<->bytes */
    void *b0 = pion_bytes_new(0);
    assert(pion_bytes_len(b0) == 0);
    assert(pion_bytes_len(NULL) == 0);

    void *b = pion_bytes_new(6);
    assert(pion_bytes_len(b) == 6);
    for (int64_t i = 0; i < 6; i++) {
        assert(pion_bytes_get(b, i) == 0);
        pion_bytes_set(b, i, (int32_t)(i * 40 + 5));
    }
    pion_bytes_set(b, 5, 0x1AB); /* wraps to 0xAB */
    assert(pion_bytes_get(b, 0) == 5);
    assert(pion_bytes_get(b, 5) == 0xAB);

    void *bsl1 = pion_bytes_slice(b, -10, 3);
    assert(pion_bytes_len(bsl1) == 3);
    assert(pion_bytes_get(bsl1, 0) == 5 && pion_bytes_get(bsl1, 2) == 85);

    void *bsl2 = pion_bytes_slice(b, 4, 999);
    assert(pion_bytes_len(bsl2) == 2);
    assert(pion_bytes_get(bsl2, 0) == 165 && pion_bytes_get(bsl2, 1) == 0xAB);

    void *bsl3 = pion_bytes_slice(b, 5, 2); /* start > end -> empty */
    assert(pion_bytes_len(bsl3) == 0);
    void *bsl4 = pion_bytes_slice(b, 99, 100); /* start > len -> empty */
    assert(pion_bytes_len(bsl4) == 0);

    void *bcat = pion_bytes_concat(bsl1, bsl2);
    assert(pion_bytes_len(bcat) == 5);
    assert(pion_bytes_get(bcat, 0) == 5);
    assert(pion_bytes_get(bcat, 3) == 165);
    assert(pion_bytes_get(bcat, 4) == 0xAB);

    /* str <-> bytes roundtrip (including embedded NUL) */
    const char raw_nul[5] = {'a', '\0', 'b', (char)0xE4, 'z'};
    void *s_nul = pion_str_from_cstr(raw_nul, 5);
    void *b_nul = pion_str_to_bytes(s_nul);
    assert(pion_bytes_len(b_nul) == 5);
    assert(pion_bytes_get(b_nul, 1) == 0);
    assert(pion_bytes_get(b_nul, 3) == 0xE4);
    void *s_rt = pion_bytes_to_str(b_nul);
    assert(pion_str_eq(s_rt, s_nul) == 1);
    assert(((PionString *)s_rt)->data[5] == '\0');

    void *s_from_b0 = pion_bytes_to_str(b0);
    assert(pion_str_len(s_from_b0) == 0);

    pion_rc_dec(s); pion_rc_dec(empty); pion_rc_dec(p_hello); pion_rc_dec(p_world);
    pion_rc_dec(p_bang); pion_rc_dec(p_long); pion_rc_dec(p_miss);
    pion_rc_dec(ws1); pion_rc_dec(tr1); pion_rc_dec(exp_tr1);
    pion_rc_dec(ws_all); pion_rc_dec(tr_all); pion_rc_dec(tr_empty); pion_rc_dec(tr_null);
    pion_rc_dec(csv); pion_rc_dec(comma); pion_rc_dec(parts); pion_rc_dec(parts_empty);
    pion_rc_dec(abc); pion_rc_dec(parts_bytes); pion_rc_dec(parts_ee);
    pion_rc_dec(aaa); pion_rc_dec(aa); pion_rc_dec(parts_ov);
    pion_rc_dec(rep_grow); pion_rc_dec(exp_grow); pion_rc_dec(rep_del); pion_rc_dec(exp_del);
    pion_rc_dec(rep_empty_from); pion_rc_dec(rep_miss);
    pion_rc_dec(b0); pion_rc_dec(b); pion_rc_dec(bsl1); pion_rc_dec(bsl2);
    pion_rc_dec(bsl3); pion_rc_dec(bsl4); pion_rc_dec(bcat);
    pion_rc_dec(s_nul); pion_rc_dec(b_nul); pion_rc_dec(s_rt); pion_rc_dec(s_from_b0);
    printf("[PASS] stdlib_string_bytes_math\n");
}

static void *g_deferred_imm_arr;

static void test_array_and_map(void) {
    /* Primitive Array */
    void *arr = pion_arr_new(2, 0);
    for (int64_t i = 0; i < 100; i++) {
        pion_arr_push(arr, i * 3);
    }
    assert(pion_arr_len(arr) == 100);
    assert(pion_arr_get(arr, 50) == 150);
    pion_arr_set(arr, 50, 999);
    assert(pion_arr_get(arr, 50) == 999);
    assert(pion_arr_pop(arr) == 297);
    assert(pion_arr_len(arr) == 99);
    pion_rc_dec(arr);

    /* Object Array RC verification */
    atomic_store(&g_drop_count, 0);
    void *oarr = pion_arr_new(0, 1);
    for (int64_t i = 0; i < 20; i++) {
        void *n = test_node_new(i, NULL);
        pion_arr_push(oarr, (int64_t)(uintptr_t)n);
        pion_rc_dec(n);
    }
    void *rep = test_node_new(999, NULL);
    pion_arr_set(oarr, 5, (int64_t)(uintptr_t)rep);
    pion_rc_dec(rep);
    assert(atomic_load(&g_drop_count) == 1);
    void *popped = (void *)(uintptr_t)pion_arr_pop(oarr);
    assert(((TestNode *)popped)->id == 19);
    pion_rc_dec(popped);
    assert(atomic_load(&g_drop_count) == 2);

    /* pion_arr_copy retains object elements independently */
    void *oarr_cp = pion_arr_copy(oarr);
    assert(pion_arr_len(oarr_cp) == 19);
    assert(((TestNode *)(uintptr_t)pion_arr_get(oarr_cp, 5))->id == 999);
    pion_rc_dec(oarr);
    assert(atomic_load(&g_drop_count) == 2); /* elements still alive in copy */
    pion_rc_dec(oarr_cp);
    assert(atomic_load(&g_drop_count) == 21);

    /* pion_arr_take_imm: O(1) zero-copy steal when uniquely owned, copy+clear fallback otherwise. */
    {
        /* 1. Uniquely owned 4B Int array with a separate buffer (grown from empty):
         * O(1) backing steal + safe reuse after clear */
        void *ai = pion_arr_new(0, 4);
        for (int64_t k = 0; k < 8; k++) pion_arr_push(ai, k * 10 + 1);
        void *orig_ptr = ((PionArray *)ai)->data;
        void *imm = pion_arr_take_imm(ai);
        assert(((PionArray *)imm)->data == orig_ptr);
        assert(pion_arr_len(imm) == 8);
        assert(pion_arr_len(ai) == 0 && ((PionArray *)ai)->data == NULL && ((PionArray *)ai)->cap == 0);
        for (int64_t k = 0; k < 8; k++) assert(pion_arr_get(imm, k) == k * 10 + 1);
        pion_arr_push(ai, 999);
        assert(pion_arr_len(ai) == 1 && pion_arr_get(ai, 0) == 999);
        assert(pion_arr_get(imm, 0) == 1);
        pion_rc_dec(imm);
        pion_rc_dec(ai);

        /* 2. Uniquely owned 1B Byte array (separate buffer: grown past its 8
         * inline slots, then cleared): O(1) steal preserves elem_stride == 1 */
        void *ab = pion_arr_new(0, 2);
        for (int64_t k = 0; k < 9; k++) pion_arr_push(ab, k);
        pion_arr_clear(ab);
        pion_arr_push(ab, 10);
        pion_arr_push(ab, 255);
        void *orig_b = ((PionArray *)ab)->data;
        void *immb = pion_arr_take_imm(ab);
        assert(((PionArray *)immb)->data == orig_b && ((PionArray *)immb)->elem_stride == 1);
        assert(pion_arr_len(immb) == 2 && pion_arr_get(immb, 0) == 10 && pion_arr_get(immb, 1) == 255);
        assert(pion_arr_len(ab) == 0 && ((PionArray *)ab)->elem_stride == 1);
        pion_arr_push(ab, 7);
        assert(pion_arr_get(ab, 0) == 7 && pion_arr_get(immb, 0) == 10);
        pion_rc_dec(immb);
        pion_rc_dec(ab);

        /* 3. Uniquely owned Object array (Strings, separate buffer): O(1) steal conserves element RC */
        void *ao = pion_arr_new(0, 1);
        void *s0 = pion_str_from_cstr("alpha", 5);
        void *s1 = pion_str_from_cstr("beta", 4);
        pion_arr_push(ao, (int64_t)(uintptr_t)s0);
        pion_arr_push(ao, (int64_t)(uintptr_t)s1);
        pion_rc_dec(s0);
        pion_rc_dec(s1);
        void *orig_o = ((PionArray *)ao)->data;
        void *immo = pion_arr_take_imm(ao);
        assert(((PionArray *)immo)->data == orig_o && ((PionArray *)immo)->elem_is_obj == 1);
        assert(pion_arr_len(ao) == 0 && pion_arr_len(immo) == 2);
        assert(strcmp(((PionString *)(uintptr_t)pion_arr_get(immo, 0))->data, "alpha") == 0);
        assert(strcmp(((PionString *)(uintptr_t)pion_arr_get(immo, 1))->data, "beta") == 0);
        pion_rc_dec(ao);
        pion_rc_dec(immo);

        /* 3b. Inline elements (data == a + 1) are never stolen: copy + clear, the
         * receiver keeps its inline buffer, outlives or dies before the result. */
        {
            void *ain = pion_arr_new(8, 4);
            for (int64_t k = 0; k < 8; k++) pion_arr_push(ain, k + 100);
            assert(((PionArray *)ain)->data == (int64_t *)((PionArray *)ain + 1));
            void *immin = pion_arr_take_imm(ain);
            assert(((PionArray *)immin)->data == (int64_t *)((PionArray *)immin + 1));
            assert(((PionArray *)ain)->data == (int64_t *)((PionArray *)ain + 1));
            assert(pion_arr_len(ain) == 0 && pion_arr_len(immin) == 8);
            pion_arr_push(ain, 5);
            assert(pion_arr_get(ain, 0) == 5 && pion_arr_get(immin, 0) == 100);
            pion_rc_dec(ain);
            for (int64_t k = 0; k < 8; k++) assert(pion_arr_get(immin, k) == k + 100);
            pion_rc_dec(immin);

            void *aino = pion_arr_new(2, 1);
            void *t0 = pion_str_from_cstr("gamma", 5);
            pion_arr_push(aino, (int64_t)(uintptr_t)t0);
            void *immino = pion_arr_take_imm(aino);
            assert(((PionArray *)immino)->data != ((PionArray *)aino)->data);
            assert((((PionHeader *)t0) - 1)->local_rc == 2u); /* t0 + immino; aino was cleared */
            pion_rc_dec(aino);
            assert(strcmp(((PionString *)(uintptr_t)pion_arr_get(immino, 0))->data, "gamma") == 0);
            pion_rc_dec(immino);
            assert((((PionHeader *)t0) - 1)->local_rc == 1u);
            pion_rc_dec(t0);
        }

        /* 4-5. The guards below are checked on arrays with a separate buffer
         * (empty 4 B array: 2 inline slots, the third push grows to cap 4),
         * so take_imm reaches them instead of stopping at the inline check. */

        /* 4. Aliased (local_rc == 2): copy + clear fallback */
        void *al = pion_arr_new(0, 4);
        pion_arr_push(al, 11);
        pion_arr_push(al, 22);
        pion_arr_push(al, 0);
        pion_arr_truncate(al, 2);
        assert(((PionArray *)al)->data != (int64_t *)((PionArray *)al + 1) && ((PionArray *)al)->cap == 4);
        pion_rc_inc(al);
        void *orig_al = ((PionArray *)al)->data;
        void *immal = pion_arr_take_imm(al);
        assert(((PionArray *)immal)->data != orig_al);
        assert(pion_arr_len(al) == 0 && pion_arr_len(immal) == 2);
        assert(pion_arr_get(immal, 0) == 11 && pion_arr_get(immal, 1) == 22);
        pion_rc_dec(al);
        pion_rc_dec(al);
        pion_rc_dec(immal);

        /* 5. Frozen & immortal arrays: copy + clear fallback */
        void *af = pion_arr_new(0, 4);
        pion_arr_push(af, 33);
        pion_arr_push(af, 0);
        pion_arr_push(af, 0);
        pion_arr_truncate(af, 1);
        assert(((PionArray *)af)->data != (int64_t *)((PionArray *)af + 1) && ((PionArray *)af)->cap == 4);
        pion_rc_freeze(af);
        void *orig_af = ((PionArray *)af)->data;
        void *immaf = pion_arr_take_imm(af);
        assert(((PionArray *)immaf)->data != orig_af);
        assert(pion_arr_len(af) == 0 && pion_arr_len(immaf) == 1 && pion_arr_get(immaf, 0) == 33);
        pion_rc_dec(af);
        pion_rc_dec(immaf);

        void *aimm = pion_arr_new(0, 4);
        pion_arr_push(aimm, 44);
        pion_arr_push(aimm, 0);
        pion_arr_push(aimm, 0);
        pion_arr_truncate(aimm, 1);
        assert(((PionArray *)aimm)->data != (int64_t *)((PionArray *)aimm + 1) && ((PionArray *)aimm)->cap == 4);
        pion_rc_immortalize(aimm);
        void *orig_aimm = ((PionArray *)aimm)->data;
        void *out_aimm = pion_arr_take_imm(aimm);
        assert(((PionArray *)out_aimm)->data != orig_aimm);
        assert(pion_arr_len(aimm) == 0 && pion_arr_len(out_aimm) == 1 && pion_arr_get(out_aimm, 0) == 44);
        pion_rc_dec(out_aimm);
        /* The ST immortal root queue borrows aimm until the transition to MT. */
        assert(g_deferred_imm_arr == NULL);
        g_deferred_imm_arr = aimm;

        /* 6. Heavily over-allocated (cap > 64 && cap > 2 * len): copy+clear shrinks cap */
        void *abig = pion_arr_new(256, 4);
        for (int64_t k = 0; k < 200; k++) pion_arr_push(abig, k + 1);
        pion_arr_truncate(abig, 3);
        void *orig_big = ((PionArray *)abig)->data;
        void *immbig = pion_arr_take_imm(abig);
        assert(((PionArray *)immbig)->data != orig_big);
        assert(pion_arr_len(immbig) == 3 && ((PionArray *)immbig)->cap == 3);
        assert(pion_arr_get(immbig, 0) == 1 && pion_arr_get(immbig, 2) == 3);
        assert(pion_arr_len(abig) == 0);
        pion_rc_dec(abig);
        pion_rc_dec(immbig);

        /* 7. Empty & NULL */
        void *aemp = pion_arr_new(0, 2);
        void *out_emp = pion_arr_take_imm(aemp);
        assert(pion_arr_len(out_emp) == 0 && ((PionArray *)out_emp)->elem_stride == 1);
        pion_rc_dec(aemp);
        pion_rc_dec(out_emp);
        void *out_null = pion_arr_take_imm(NULL);
        assert(pion_arr_len(out_null) == 0);
        pion_rc_dec(out_null);
    }

    /* pion_bytes_to_imm & pion_bytes_take_imm (Issue #500 Phase 2) */
    {
        /* 1. Heap Bytes::to_imm -> independent copy */
        void *b1 = pion_bytes_new(8);
        pion_bytes_set(b1, 0, 0x41);
        pion_bytes_set(b1, 7, 0x5A);
        void *im1 = pion_bytes_to_imm(b1);
        assert(im1 != b1 && ((PionBytes *)im1)->data != ((PionBytes *)b1)->data);
        pion_bytes_set(b1, 0, 0xFF);
        assert(pion_bytes_len(im1) == 8 && pion_bytes_get(im1, 0) == 0x41 && pion_bytes_get(im1, 7) == 0x5A);
        pion_rc_dec(b1);
        pion_rc_dec(im1);

        /* 2. Unique heap Bytes::take_imm with a separate buffer (> 464 B) -> O(1) zero-copy steal */
        void *b2 = pion_bytes_new(8192);
        pion_bytes_set(b2, 3, 0x77);
        pion_bytes_set(b2, 8191, 0x78);
        uint8_t *orig_p = ((PionBytes *)b2)->data;
        assert(((PionHeader *)b2 - 1)->drop_fn != NULL);
        void *im2 = pion_bytes_take_imm(b2);
        assert(((PionBytes *)im2)->data == orig_p);
        assert(pion_bytes_len(im2) == 8192 && pion_bytes_get(im2, 3) == 0x77 && pion_bytes_get(im2, 8191) == 0x78);
        assert(pion_bytes_len(b2) == 0 && ((PionBytes *)b2)->data == NULL && ((PionBytes *)b2)->cap == 0);
        pion_rc_dec(b2);
        pion_rc_dec(im2);

        /* 2b. Unique inline Bytes::take_imm (<= 464 B) -> copy + clear: the inline
         * data dies with the receiver, so it is never handed to the result. */
        void *b2i = pion_bytes_new(16);
        pion_bytes_set(b2i, 3, 0x77);
        uint8_t *orig_i = ((PionBytes *)b2i)->data;
        assert(orig_i == (uint8_t *)((PionBytes *)b2i + 1) && ((PionHeader *)b2i - 1)->drop_fn == NULL);
        void *im2i = pion_bytes_take_imm(b2i);
        assert(((PionBytes *)im2i)->data != orig_i);
        assert(((PionBytes *)im2i)->data == (uint8_t *)((PionBytes *)im2i + 1));
        assert(pion_bytes_len(b2i) == 0);
        pion_rc_dec(b2i); /* frees the receiver and its inline data */
        assert(pion_bytes_len(im2i) == 16 && pion_bytes_get(im2i, 3) == 0x77);
        pion_rc_dec(im2i);

        /* 3. Heavily over-allocated heap Bytes (cap > 64 && cap > 2*len) -> copy+clear shrinks cap */
        void *sb = pion_strbuf_new(256);
        pion_strbuf_push_byte(sb, 0x11);
        pion_strbuf_push_byte(sb, 0x22);
        pion_strbuf_push_byte(sb, 0x33);
        void *b_over = pion_strbuf_take_bytes(sb);
        pion_rc_dec(sb);
        assert(((PionBytes *)b_over)->cap >= 256 && pion_bytes_len(b_over) == 3);
        uint8_t *orig_over = ((PionBytes *)b_over)->data;
        void *im_over = pion_bytes_take_imm(b_over);
        assert(((PionBytes *)im_over)->data != orig_over);
        assert(pion_bytes_len(im_over) == 3 && ((PionBytes *)im_over)->cap == 3);
        assert(pion_bytes_get(im_over, 0) == 0x11 && pion_bytes_get(im_over, 2) == 0x33);
        assert(pion_bytes_len(b_over) == 0);
        pion_rc_dec(b_over);
        pion_rc_dec(im_over);

        /* 4. Aliased heap Bytes::take_imm -> copy + clear */
        void *b_al = pion_bytes_new(4);
        pion_bytes_set(b_al, 1, 0x99);
        pion_rc_inc(b_al);
        uint8_t *orig_al = ((PionBytes *)b_al)->data;
        void *im_al = pion_bytes_take_imm(b_al);
        assert(((PionBytes *)im_al)->data != orig_al);
        assert(pion_bytes_len(im_al) == 4 && pion_bytes_get(im_al, 1) == 0x99);
        assert(pion_bytes_len(b_al) == 0);
        pion_rc_dec(b_al);
        pion_rc_dec(b_al);
        pion_rc_dec(im_al);

        /* 5. Frozen heap Bytes::take_imm -> copy + clear */
        void *b_fr = pion_bytes_new(4);
        pion_bytes_set(b_fr, 2, 0x55);
        pion_rc_freeze(b_fr);
        uint8_t *orig_fr = ((PionBytes *)b_fr)->data;
        void *im_fr = pion_bytes_take_imm(b_fr);
        assert(((PionBytes *)im_fr)->data != orig_fr);
        assert(pion_bytes_len(im_fr) == 4 && pion_bytes_get(im_fr, 2) == 0x55);
        assert(pion_bytes_len(b_fr) == 0);
        pion_rc_dec(b_fr);
        pion_rc_dec(im_fr);

        /* 5b. Immortal (frozen + immortalized) mutable Bytes::take_imm -> copy + clear */
        for (int big = 0; big < 2; big++) {
            int64_t n = big ? 512 : 4;
            void *b_imm = pion_bytes_new(n);
            pion_bytes_set(b_imm, 0, 0x33);
            pion_bytes_set(b_imm, n - 1, 0x77);
            pion_rc_freeze(b_imm);
            pion_rc_immortalize(b_imm);
            uint8_t *orig_imm = ((PionBytes *)b_imm)->data;
            void *im_imm = pion_bytes_take_imm(b_imm);
            assert(((PionBytes *)im_imm)->data != orig_imm);
            assert(pion_bytes_len(im_imm) == n);
            assert(pion_bytes_get(im_imm, 0) == 0x33 && pion_bytes_get(im_imm, n - 1) == 0x77);
            assert(pion_bytes_len(b_imm) == 0);
            pion_rc_dec(im_imm);
            pion_destroy_obj(b_imm);
        }

        /* 6. fs_mmap_ro -> O(1) to_imm (same pointer, works cleanly after drop of mm1) */
        const char *tmp_base = getenv("TMPDIR");
        if (!tmp_base || !tmp_base[0]) tmp_base = getenv("TEMP");
        if (!tmp_base || !tmp_base[0]) tmp_base = "/tmp";
        char mm_path[512];
        snprintf(mm_path, sizeof(mm_path), "%s/pion_rt_imm_bytes_mmap_%d.bin", tmp_base, (int)getpid());
        FILE *fp = fopen(mm_path, "wb");
        assert(fp != NULL);
        const char payload[] = "0123456789ABCDEF";
        assert(fwrite(payload, 1, 16, fp) == 16);
        fclose(fp);
        void *ps = pion_str_from_cstr(mm_path, (int64_t)strlen(mm_path));
        int32_t ok = 0;
        void *mm1 = pion_fs_mmap_ro(ps, &ok);
        assert(ok == 1 && pion_bytes_len(mm1) == 16 && ((PionBytes *)mm1)->cap == -16);
#ifdef _WIN32
        MEMORY_BASIC_INFORMATION mbi;
        assert(VirtualQuery(((PionBytes *)mm1)->data, &mbi, sizeof(mbi)) == sizeof(mbi) &&
               mbi.Type == MEM_MAPPED && mbi.Protect == PAGE_READONLY);
#endif
        void *imm_mm = pion_bytes_to_imm(mm1);
        assert(imm_mm == mm1);
        assert(pion_bytes_get(imm_mm, 0) == '0' && pion_bytes_get(imm_mm, 15) == 'F');
        pion_rc_dec(mm1);
        /* imm_mm remains valid after mm1 is dropped and munmaps cleanly on final dec */
        assert(pion_bytes_len(imm_mm) == 16 && pion_bytes_get(imm_mm, 15) == 'F');
        pion_rc_dec(imm_mm);
        pion_rc_dec(ps);
        assert(remove(mm_path) == 0);

        /* fs_mmap_ro boundary cases: empty file, directory, missing path, NUL device on Windows. */
        {
            char mm_empty[512], mm_dir[512], mm_missing[512];
            int mm_pid = pion_test_getpid();
            snprintf(mm_empty, sizeof(mm_empty), "%s/pion_rt_mmap_empty_%d.bin", tmp_base, mm_pid);
            snprintf(mm_dir, sizeof(mm_dir), "%s/pion_rt_mmap_dir_%d", tmp_base, mm_pid);
            snprintf(mm_missing, sizeof(mm_missing), "%s/pion_rt_mmap_missing_%d.bin", tmp_base, mm_pid);

            FILE *efp = fopen(mm_empty, "wb");
            assert(efp != NULL);
            assert(fclose(efp) == 0);
            void *es = pion_str_from_cstr(mm_empty, (int64_t)strlen(mm_empty));
            ok = 0;
            void *er = pion_fs_mmap_ro(es, &ok);
            assert(ok == 1 && pion_bytes_len(er) == 0 && ((PionBytes *)er)->cap == 0);
            pion_rc_dec(er);
            pion_rc_dec(es);
            assert(remove(mm_empty) == 0);

            (void)pion_test_rmdir(mm_dir);
#ifdef _WIN32
            assert(_mkdir(mm_dir) == 0);
#else
            assert(mkdir(mm_dir, 0700) == 0);
#endif
            void *ds = pion_str_from_cstr(mm_dir, (int64_t)strlen(mm_dir));
            ok = 1;
            void *dr = pion_fs_mmap_ro(ds, &ok);
            assert(ok == 0);
            pion_rc_dec(dr);
            pion_rc_dec(ds);
            assert(pion_test_rmdir(mm_dir) == 0);

            (void)remove(mm_missing);
            void *ms = pion_str_from_cstr(mm_missing, (int64_t)strlen(mm_missing));
            ok = 1;
            void *mr = pion_fs_mmap_ro(ms, &ok);
            assert(ok == 0);
            pion_rc_dec(mr);
            pion_rc_dec(ms);

#ifdef _WIN32
            void *ns = pion_str_from_cstr("NUL", 3);
            ok = 1;
            void *nr = pion_fs_mmap_ro(ns, &ok);
            assert(ok == 0);
            pion_rc_dec(nr);
            pion_rc_dec(ns);
#endif
        }

        /* 7. Empty & NULL */
        void *be = pion_bytes_new(0);
        void *ime = pion_bytes_to_imm(be);
        void *imt = pion_bytes_take_imm(be);
        void *imn1 = pion_bytes_to_imm(NULL);
        void *imn2 = pion_bytes_take_imm(NULL);
        assert(pion_bytes_len(ime) == 0 && pion_bytes_len(imt) == 0 && pion_bytes_len(imn1) == 0 && pion_bytes_len(imn2) == 0);
        pion_rc_dec(be);
        pion_rc_dec(ime);
        pion_rc_dec(imt);
        pion_rc_dec(imn1);
        pion_rc_dec(imn2);
    }

    /* Bytes storage boundaries: <= 464 B inline in the object (data == b + 1,
     * drop_fn NULL, one allocation in the 512 B slab class), > 464 B a separate
     * buffer freed by drop_fn (take_imm steals it in O(1)). Inline vs separate is
     * told by drop_fn, never by address: an allocator may place a separate buffer
     * right after its PionBytes. */
    {
        static const int64_t lens[] = {0, 1, 16, 232, 233, 464, 465, 512, 1024, 2048, 8192, 300000};
        for (size_t li = 0; li < sizeof(lens) / sizeof(lens[0]); li++) {
            int64_t n = lens[li];
            int inl = n <= 464;
            uint8_t *src = (uint8_t *)malloc((size_t)n + 1);
            assert(src);
            for (int64_t i = 0; i < n; i++) src[i] = (uint8_t)(i * 37 + 11);

            PionBytes *z = (PionBytes *)pion_bytes_new(n);
            assert(z->len == n && z->cap == n);
            assert((((PionHeader *)z - 1)->drop_fn == NULL) == inl);
            if (n == 0) {
                assert(z->data == NULL);
            } else if (inl) {
                assert(z->data == (uint8_t *)(z + 1));
            }
            for (int64_t i = 0; i < n; i++) assert(z->data[i] == 0);
            if (n > 0) {
                pion_bytes_set(z, 0, 0xA5);
                pion_bytes_set(z, n - 1, 0x5A);
                assert(pion_bytes_get(z, 0) == (n == 1 ? 0x5A : 0xA5) && pion_bytes_get(z, n - 1) == 0x5A);
            }

            PionBytes *fp = (PionBytes *)pion_bytes_from_ptr(src, n);
            assert(fp->len == n && fp->cap == n);
            assert((((PionHeader *)fp - 1)->drop_fn == NULL) == inl);
            assert(!inl || n == 0 || fp->data == (uint8_t *)(fp + 1));
            assert(n == 0 || memcmp(fp->data, src, (size_t)n) == 0);
            assert(n > 0 || fp->data == NULL);

            /* concat crosses the boundary (2n), slice comes back under it. */
            PionBytes *cat = (PionBytes *)pion_bytes_concat(fp, fp);
            assert(cat->len == 2 * n);
            assert((((PionHeader *)cat - 1)->drop_fn == NULL) == (2 * n <= 464));
            assert(n == 0 || (memcmp(cat->data, src, (size_t)n) == 0 && memcmp(cat->data + n, src, (size_t)n) == 0));
            PionBytes *sl = (PionBytes *)pion_bytes_slice(cat, n, 2 * n);
            assert(sl->len == n && (n == 0 || memcmp(sl->data, src, (size_t)n) == 0));

            /* take_imm: inline data is copied (receiver reset to len 0), a
             * separate buffer is stolen in O(1). */
            uint8_t *fp_data = fp->data;
            PionBytes *ti = (PionBytes *)pion_bytes_take_imm(fp);
            assert(ti->len == n && fp->len == 0);
            if (n > 0) {
                if (inl) {
                    assert(ti->data != fp_data && ti->data == (uint8_t *)(ti + 1));
                    assert(fp->data == fp_data);
                } else {
                    assert(ti->data == fp_data && fp->data == NULL && fp->cap == 0);
                }
            }
            pion_rc_dec(fp); /* the receiver dies before the result is read */
            assert(n == 0 || memcmp(ti->data, src, (size_t)n) == 0);

            /* to_imm of a synthetic read-only (cap < 0) Bytes shares the object
             * without copying (same branch as fs_mmap_ro). */
            if (n > 0) {
                sl->cap = -sl->len;
                PionBytes *ro = (PionBytes *)pion_bytes_to_imm(sl);
                assert(ro == sl);
                pion_rc_dec(ro);
            }

            pion_rc_dec(ti);
            pion_rc_dec(sl);
            pion_rc_dec(cat);
            pion_rc_dec(z);
            free(src);
        }
#ifndef _WIN32
        /* A write into a read-only Bytes (inline or separate buffer) panics with the
         * mmap_write message and aborts; freeing it afterwards is clean (inline: no
         * drop_fn; separate: drop frees |cap| bytes). */
        for (int big = 0; big < 2; big++) {
            for (int op = 0; op < 2; op++) {
                int64_t rlen = big ? 8192 : 64;
                PionBytes *ro = (PionBytes *)pion_bytes_new(rlen);
                ro->cap = -ro->len;
                int errp[2];
                assert(pipe(errp) == 0);
                fflush(stdout);
                fflush(stderr);
                pid_t pid = fork();
                assert(pid >= 0);
                if (pid == 0) {
                    close(errp[0]);
                    if (dup2(errp[1], 2) < 0) _exit(90);
                    if (op == 0) pion_bytes_set(ro, 0, 1);
                    else (void)pion_bytes_take_imm(ro);
                    _exit(0);
                }
                close(errp[1]);
                char ebuf[1024];
                size_t en = 0;
                for (;;) {
                    ssize_t r = read(errp[0], ebuf + en, sizeof(ebuf) - 1 - en);
                    if (r > 0) {
                        en += (size_t)r;
                        if (en == sizeof(ebuf) - 1) break;
                    } else if (r < 0 && errno == EINTR) {
                        continue;
                    } else {
                        break;
                    }
                }
                ebuf[en] = 0;
                close(errp[0]);
                int st = 0;
                assert(waitpid(pid, &st, 0) == pid);
                if (!(WIFSIGNALED(st) && WTERMSIG(st) == SIGABRT) ||
                    !strstr(ebuf, "cannot mutate read-only mmap Bytes")) {
                    fprintf(stderr, "FAIL read-only Bytes %s (%s): status=%d stderr:\n%s\n",
                            op == 0 ? "write" : "take_imm", big ? "separate" : "inline", st, ebuf);
                    exit(1);
                }
                assert(pion_bytes_len(ro) == rlen);
                assert(pion_bytes_get(ro, 0) == 0);
                pion_rc_dec(ro);
            }
        }
#endif
        printf("[PASS] Bytes inline (<= 464 B) / separate-buffer storage boundaries\n");
    }

    /* pion_arr_extend: 8B POD, 4B compact, 1B compact, RC objects, flat RC struct,
     * self-alias (dst == src), empty dst/src, and frozen dst adopting unfrozen src. */
    {
        /* 8B POD (Double/Int64) + empty src/dst + self-alias */
        void *a8 = pion_arr_new(0, 0);
        void *b8 = pion_arr_new(0, 0);
        pion_arr_extend(a8, b8);
        assert(pion_arr_len(a8) == 0);
        for (int64_t i = 0; i < 10; i++) pion_arr_push(b8, i * 100);
        pion_arr_extend(a8, b8); /* empty dst <- non-empty src */
        assert(pion_arr_len(a8) == 10);
        pion_arr_extend(a8, a8); /* self-alias causing realloc */
        assert(pion_arr_len(a8) == 20);
        for (int64_t i = 0; i < 20; i++) assert(pion_arr_get(a8, i) == (i % 10) * 100);
        pion_rc_dec(a8);
        pion_rc_dec(b8);

        /* 4B compact (Int/Float) + self-alias */
        void *a4 = pion_arr_new(2, 4);
        void *b4 = pion_arr_new(0, 4);
        pion_arr_push(a4, 11);
        pion_arr_push(b4, 22);
        pion_arr_push(b4, 33);
        pion_arr_push(b4, 44);
        pion_arr_extend(a4, b4);
        pion_arr_extend(a4, a4);
        assert(pion_arr_len(a4) == 8);
        int64_t exp4[8] = { 11, 22, 33, 44, 11, 22, 33, 44 };
        for (int64_t i = 0; i < 8; i++) assert(pion_arr_get(a4, i) == exp4[i]);
        pion_rc_dec(a4);
        pion_rc_dec(b4);

        /* 1B compact (Byte/Bool) + self-alias */
        void *a1 = pion_arr_new(1, 2);
        void *b1 = pion_arr_new(1, 2);
        pion_arr_push(a1, 7);
        pion_arr_push(b1, 250);
        pion_arr_push(b1, 1);
        pion_arr_extend(a1, b1);
        pion_arr_extend(a1, a1);
        assert(pion_arr_len(a1) == 6);
        int64_t exp1[6] = { 7, 250, 1, 7, 250, 1 };
        for (int64_t i = 0; i < 6; i++) assert(pion_arr_get(a1, i) == exp1[i]);
        pion_rc_dec(a1);
        pion_rc_dec(b1);

        /* 8B RC objects: retain, self-alias, and frozen dst adopting unfrozen src */
        atomic_store(&g_drop_count, 0);
        void *odst = pion_arr_new(0, 1);
        void *osrc = pion_arr_new(0, 1);
        for (int64_t i = 0; i < 5; i++) {
            void *n = test_node_new(i, NULL);
            pion_arr_push(osrc, (int64_t)(uintptr_t)n);
            pion_rc_dec(n);
        }
        pion_rc_freeze(odst);
        pion_arr_extend(odst, osrc);
        assert(pion_arr_len(odst) == 5);
        for (int64_t i = 0; i < 5; i++) {
            void *el = (void *)(uintptr_t)pion_arr_get(odst, i);
            assert((((PionHeader *)el) - 1)->owner_tid == 0u);
        }
        pion_arr_extend(odst, odst); /* self-alias on frozen RC array */
        assert(pion_arr_len(odst) == 10);
        pion_rc_dec(osrc);
        assert(atomic_load(&g_drop_count) == 0);
        pion_rc_dec(odst);
        assert(atomic_load(&g_drop_count) == 5);

        /* Flat inline RC struct (stride=16, elem_is_obj=mask 2: slot 0 int, slot 1 obj) */
        atomic_store(&g_drop_count, 0);
        void *fdst = pion_arr_new(0, 16 | (2 << 8));
        void *fsrc = pion_arr_new(2, 16 | (2 << 8));
        for (int64_t i = 0; i < 3; i++) {
            int64_t *slot = (int64_t *)pion_arr_push_flat_grow(fsrc);
            void *n = test_node_new(100 + i, NULL);
            slot[0] = 100 + i;
            slot[1] = (int64_t)(uintptr_t)n;
            ((PionArray *)fsrc)->len++;
        }
        pion_rc_freeze(fdst);
        pion_arr_extend(fdst, fsrc);
        pion_arr_extend(fdst, fdst);
        assert(pion_arr_len(fdst) == 6);
        int64_t *fdata = ((PionArray *)fdst)->data;
        for (int64_t i = 0; i < 6; i++) {
            assert(fdata[i * 2] == 100 + (i % 3));
            void *el = (void *)(uintptr_t)fdata[i * 2 + 1];
            assert((((PionHeader *)el) - 1)->owner_tid == 0u);
        }
        pion_rc_dec(fsrc);
        assert(atomic_load(&g_drop_count) == 0);
        pion_rc_dec(fdst);
        assert(atomic_load(&g_drop_count) == 3);
    }

    /* Map (primitive + object values + growth + remove + copy) */
    atomic_store(&g_drop_count, 0);
    void *map = pion_map_new(1);
    for (int64_t i = 0; i < 128; i++) {
        void *k = pion_int_to_str(i);
        void *v = test_node_new(i * 10, NULL);
        pion_map_set(map, k, (int64_t)(uintptr_t)v);
        pion_rc_dec(k);
        pion_rc_dec(v);
    }
    assert(pion_map_len(map) == 128);
    void *k42 = pion_str_from_cstr("42", 2);
    void *kmiss = pion_str_from_cstr("missing", 7);
    assert(pion_map_has(map, k42) == 1);
    assert(pion_map_has(map, kmiss) == 0);
    TestNode *v42 = (TestNode *)(uintptr_t)pion_map_get(map, k42);
    assert(v42->id == 420);

    /* Overwrite existing key releases old value */
    void *vnew = test_node_new(4242, NULL);
    pion_map_set(map, k42, (int64_t)(uintptr_t)vnew);
    pion_rc_dec(vnew);
    assert(atomic_load(&g_drop_count) == 1);
    assert(pion_map_len(map) == 128);

    /* Map copy + remove half the keys + re-verify remaining + re-insert */
    void *map_cp = pion_map_copy(map);
    assert(pion_map_len(map_cp) == 128);
    for (int64_t i = 0; i < 64; i++) {
        void *k = pion_int_to_str(i * 2);
        pion_map_remove(map, k);
        assert(pion_map_has(map, k) == 0);
        assert(pion_map_has(map_cp, k) == 1);
        pion_rc_dec(k);
    }
    assert(pion_map_len(map) == 64);
    for (int64_t i = 0; i < 64; i++) {
        void *k = pion_int_to_str(i * 2 + 1);
        assert(pion_map_has(map, k) == 1);
        assert(((TestNode *)(uintptr_t)pion_map_get(map, k))->id == (i * 2 + 1) * 10);
        pion_rc_dec(k);
    }
    pion_map_remove(map, kmiss); /* removing non-existent key is a no-op */
    assert(pion_map_len(map) == 64);

    void *keys = pion_map_keys(map_cp);
    assert(pion_arr_len(keys) == 128);
    pion_rc_dec(keys);
    pion_rc_dec(k42);
    pion_rc_dec(kmiss);
    pion_rc_dec(map);
    pion_rc_dec(map_cp);
    assert(atomic_load(&g_drop_count) == 129);

    printf("[PASS] array_and_map\n");
}

static void test_map_new_cap(void) {
    const struct { int64_t cap; int64_t want; } cases[] = {
        { INT64_MIN, 0 },
        { -5, 0 },
        { 0, 0 },
        { 1, 16 },
        { 11, 16 },
        { 12, 32 },
        { 22, 32 },
        { 23, 64 },
        { 1024, 2048 },
        { 23488103, 0 },
        { 1LL << 60, 0 },
        { INT64_MAX, 0 },
    };
    for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); i++) {
        for (int32_t flags = 0; flags < 4; flags++) {
            PionMap *m = (PionMap *)pion_map_new_cap(flags, cases[i].cap);
            assert(m->cap == cases[i].want);
            assert(m->len == 0);
            assert((m->entries != NULL) == (cases[i].want > 0));
            assert(m->val_is_obj == (flags & 1));
            assert(m->key_is_int == ((flags >> 1) & 1));
            pion_rc_dec(m);
        }
    }
    /* Stage-0 wrapper bit masking: non-0/1 val_is_obj must not leak into key_is_int. */
    PionMap *mw0 = (PionMap *)pion_map_new(2);
    assert(mw0->val_is_obj == 1 && mw0->key_is_int == 0 && mw0->cap == 0 && mw0->entries == NULL);
    pion_rc_dec(mw0);
    PionMap *mw1 = (PionMap *)pion_map_new_int(2);
    assert(mw1->val_is_obj == 1 && mw1->key_is_int == 1 && mw1->cap == 0 && mw1->entries == NULL);
    pion_rc_dec(mw1);
    /* Inserting cap distinct keys into preallocated maps must perform zero reallocations. */
    const int64_t fit_caps[] = { 11, 12, 22, 23, 1024 };
    for (size_t ci = 0; ci < sizeof(fit_caps) / sizeof(fit_caps[0]); ci++) {
        int64_t cap = fit_caps[ci];
        PionMap *m = (PionMap *)pion_map_new_cap(0, cap);
        PionMapEntry *orig = m->entries;
        int64_t orig_cap = m->cap;
        for (int64_t i = 0; i < cap; i++) {
            void *k = pion_int_to_str(i);
            pion_map_set(m, k, i + 1);
            pion_rc_dec(k);
        }
        assert(m->len == cap && m->cap == orig_cap && m->entries == orig);
        pion_rc_dec(m);
    }
    /* Inserting into an oversized-cap (empty fallback) map still grows normally. */
    PionMap *fb = (PionMap *)pion_map_new_cap(0, 1LL << 60);
    assert(fb->cap == 0 && fb->entries == NULL);
    void *kf = pion_str_from_cstr("ok", 2);
    pion_map_set(fb, kf, 7);
    assert(fb->len == 1 && fb->cap == 16 && pion_map_get(fb, kf) == 7);
    pion_rc_dec(kf);
    pion_rc_dec(fb);
    /* Object-value preallocated map releases values cleanly on drop. */
    atomic_store(&g_drop_count, 0);
    PionMap *om = (PionMap *)pion_map_new_cap(1, 16);
    PionMapEntry *om_orig = om->entries;
    for (int64_t i = 0; i < 16; i++) {
        void *k = pion_int_to_str(i);
        void *v = test_node_new(i, NULL);
        pion_map_set(om, k, (int64_t)(uintptr_t)v);
        pion_rc_dec(k);
        pion_rc_dec(v);
    }
    assert(om->cap == 32 && om->entries == om_orig && om->len == 16);
    pion_rc_dec(om);
    assert(atomic_load(&g_drop_count) == 16);
    printf("[PASS] map_new_cap\n");
}

static void test_map_try_get_and_100k(void) {
    /* Edge cases: NULL map, NULL key, empty map, NULL out_val */
    int64_t out = -999;
    void *k0 = pion_str_from_cstr("a", 1);
    assert(pion_map_try_get(NULL, k0, &out) == 0 && out == -999);
    void *empty_map = pion_map_new(0);
    assert(pion_map_try_get(empty_map, NULL, &out) == 0 && out == -999);
    assert(pion_map_try_get(empty_map, k0, &out) == 0 && out == -999);
    assert(pion_map_try_get(empty_map, k0, NULL) == 0);
    pion_rc_dec(k0);
    pion_rc_dec(empty_map);

    /* Hash length coverage (0..32 bytes: all tail branches + multi-block) + overwrite + remove */
    atomic_store(&g_drop_count, 0);
    void *omap = pion_map_new(1);
    const char *sample_keys[] = {
        "", "a", "ab", "abc", "abcd", "abcde", "abcdef", "abcdefg",
        "abcdefgh", "abcdefghi", "0123456789abcde", "0123456789abcdef",
        "0123456789abcdefX", "0123456789abcdef0123456789abcdef"
    };
    const size_t n_samples = sizeof(sample_keys) / sizeof(sample_keys[0]);
    for (size_t i = 0; i < n_samples; i++) {
        void *k = pion_str_from_cstr(sample_keys[i], -1);
        void *v = test_node_new((int64_t)(i + 1), NULL);
        pion_map_set(omap, k, (int64_t)(uintptr_t)v);
        pion_rc_dec(k);
        pion_rc_dec(v);
    }
    for (size_t i = 0; i < n_samples; i++) {
        void *k = pion_str_from_cstr(sample_keys[i], -1);
        int64_t val = 0;
        assert(pion_map_try_get(omap, k, &val) == 1);
        assert(((TestNode *)(uintptr_t)val)->id == (int64_t)(i + 1));
        assert(pion_map_try_get(omap, k, NULL) == 1);
        pion_rc_dec(k);
    }
    /* Overwrite & remove */
    void *k_ov = pion_str_from_cstr("abcde", 5);
    void *v_ov = test_node_new(9999, NULL);
    pion_map_set(omap, k_ov, (int64_t)(uintptr_t)v_ov);
    pion_rc_dec(v_ov);
    assert(atomic_load(&g_drop_count) == 1);
    int64_t ov_out = 0;
    assert(pion_map_try_get(omap, k_ov, &ov_out) == 1);
    assert(((TestNode *)(uintptr_t)ov_out)->id == 9999);

    pion_map_remove(omap, k_ov);
    ov_out = -777;
    assert(pion_map_try_get(omap, k_ov, &ov_out) == 0 && ov_out == -777);
    pion_rc_dec(k_ov);
    pion_rc_dec(omap);
    assert(atomic_load(&g_drop_count) == (int64_t)(n_samples + 1));

    /* 100k keys insert + growth + try_get verification + remove + throughput timing */
    const int64_t N = 100000;
    void **keys = (void **)malloc((size_t)N * sizeof(void *));
    assert(keys != NULL);
    void *big_map = pion_map_new(0);
    char kbuf[32];
    for (int64_t i = 0; i < N; i++) {
        int n = snprintf(kbuf, sizeof(kbuf), "pion_key_%06" PRId64, i);
        keys[i] = pion_str_from_cstr(kbuf, n);
        pion_map_set(big_map, keys[i], i * 7 + 3);
    }
    assert(pion_map_len(big_map) == N);

    /* Timed 100k pion_map_try_get lookups */
    double t0 = monotonic_sec();
    int64_t checksum = 0;
    for (int64_t i = 0; i < N; i++) {
        int64_t v = 0;
        int32_t hit = pion_map_try_get(big_map, keys[i], &v);
        assert(hit == 1);
        assert(v == i * 7 + 3);
        checksum += v;
    }
    double t1 = monotonic_sec();
    double ms = (t1 - t0) * 1000.0;
    assert(checksum == (N * (N - 1) / 2) * 7 + N * 3);

    /* Verify misses */
    for (int64_t i = 0; i < 1000; i++) {
        int n = snprintf(kbuf, sizeof(kbuf), "miss_key_%06" PRId64, i);
        void *mk = pion_str_from_cstr(kbuf, n);
        int64_t v = -1;
        assert(pion_map_try_get(big_map, mk, &v) == 0 && v == -1);
        pion_rc_dec(mk);
    }

    /* Remove every 4th key and re-verify hit/miss */
    for (int64_t i = 0; i < N; i += 4) {
        pion_map_remove(big_map, keys[i]);
    }
    assert(pion_map_len(big_map) == (N * 3) / 4);
    for (int64_t i = 0; i < N; i++) {
        int64_t v = 0;
        int32_t hit = pion_map_try_get(big_map, keys[i], &v);
        if ((i & 3) == 0) {
            assert(hit == 0);
        } else {
            assert(hit == 1 && v == i * 7 + 3);
        }
    }

    for (int64_t i = 0; i < N; i++) {
        pion_rc_dec(keys[i]);
    }
    free(keys);
    pion_rc_dec(big_map);

    printf("[PASS] map_try_get_100k (100k lookups: %.2f ms, %.1f ns/op)\n",
           ms, (ms * 1e6) / (double)N);

    /* Regressions: negative len with whole key, 0..33 B single-bit diffs, 1..3 B short keys */
    {
        void *rm = pion_map_new(0);
        void *wk = pion_str_from_cstr("hello", 5);
        void *wmiss = pion_str_from_cstr("world", 5);
        pion_map_set(rm, wk, 77);
        int64_t neg_lens[] = { -1, -2, -3, -999 };
        for (size_t i = 0; i < sizeof(neg_lens) / sizeof(neg_lens[0]); i++) {
            int64_t *hit = pion_map_scalar_entry((PionMap *)rm, NULL, neg_lens[i], (PionString *)wk);
            assert(hit != NULL && *hit == 77);
            assert(pion_map_scalar_entry((PionMap *)rm, NULL, neg_lens[i], (PionString *)wmiss) == NULL);
        }
        pion_rc_dec(wk);
        pion_rc_dec(wmiss);

        /* 0..33 B keys: single-bit difference at every byte offset must miss */
        char buf[34];
        for (size_t len = 0; len <= 33; len++) {
            for (size_t j = 0; j < len; j++) buf[j] = (char)('a' + ((len * 7 + j * 5) % 26));
            void *k = pion_str_from_cstr(buf, (int64_t)len);
            pion_map_set(rm, k, (int64_t)(1000 + len));
            void *keq = pion_str_from_cstr(buf, (int64_t)len);
            int64_t got = -1;
            assert(pion_map_try_get(rm, keq, &got) == 1 && got == (int64_t)(1000 + len));
            int64_t *sp = pion_map_scalar_entry((PionMap *)rm, buf, (int64_t)len, NULL);
            assert(sp != NULL && *sp == (int64_t)(1000 + len));
            pion_rc_dec(keq);
            for (size_t j = 0; j < len; j++) {
                buf[j] ^= 0x01;
                void *kf = pion_str_from_cstr(buf, (int64_t)len);
                assert(pion_map_try_get(rm, kf, &got) == 0);
                assert(pion_map_scalar_entry((PionMap *)rm, buf, (int64_t)len, NULL) == NULL);
                pion_rc_dec(kf);
                buf[j] ^= 0x01;
            }
            pion_map_remove(rm, k);
            pion_rc_dec(k);
        }

        /* 1..3 B short keys: every byte position distinguishes keys */
        void *sm = pion_map_new(0);
        int64_t scnt = 0;
        for (int b = 0; b < 32; b++) {
            char s1[1] = { (char)b };
            char s2a[2] = { (char)b, 'x' };
            char s2b[2] = { 'x', (char)b };
            char s3a[3] = { (char)b, 'm', 'z' };
            char s3b[3] = { 'a', (char)b, 'z' };
            char s3c[3] = { 'a', 'm', (char)b };
            const char *ss[6] = { s1, s2a, s2b, s3a, s3b, s3c };
            int64_t ls[6] = { 1, 2, 2, 3, 3, 3 };
            for (int t = 0; t < 6; t++) {
                void *sk = pion_str_from_cstr(ss[t], ls[t]);
                if (!pion_map_has(sm, sk)) {
                    pion_map_set(sm, sk, ++scnt);
                }
                int64_t v = 0;
                assert(pion_map_try_get(sm, sk, &v) == 1 && v >= 1);
                void *sk2 = pion_str_from_cstr(ss[t], ls[t]);
                int64_t v2 = 0;
                assert(pion_map_try_get(sm, sk2, &v2) == 1 && v2 == v);
                pion_rc_dec(sk2);
                pion_rc_dec(sk);
            }
        }
        /* Distinct middle/first/last byte check */
        void *ka = pion_str_from_cstr("abc", 3);
        void *kb = pion_str_from_cstr("axc", 3);
        void *kc = pion_str_from_cstr("xbc", 3);
        void *kd = pion_str_from_cstr("abx", 3);
        pion_map_set(sm, ka, 10001);
        pion_map_set(sm, kb, 10002);
        pion_map_set(sm, kc, 10003);
        pion_map_set(sm, kd, 10004);
        int64_t v = 0;
        assert(pion_map_try_get(sm, ka, &v) == 1 && v == 10001);
        assert(pion_map_try_get(sm, kb, &v) == 1 && v == 10002);
        assert(pion_map_try_get(sm, kc, &v) == 1 && v == 10003);
        assert(pion_map_try_get(sm, kd, &v) == 1 && v == 10004);
        pion_rc_dec(ka); pion_rc_dec(kb); pion_rc_dec(kc); pion_rc_dec(kd);
        pion_rc_dec(sm);
        pion_rc_dec(rm);
        printf("[PASS] map_lookup_regressions (neg len, 0..33B bit diffs, 1..3B short keys)\n");
    }
}

static void test_sha256(void) {
    struct {
        const char *in;
        const char *hex;
    } vecs[] = {
        {"", "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"},
        {"abc", "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"},
        {"abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq",
         "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1"},
        {"abcdefghbcdefghicdefghijdefghijkefghijklfghijklmghijklmnhijklmnoijklmnopjklmnopqklmnopqrlmnopqrsmnopqrstnopqrstu",
         "cf5b16a778af8380036ce59e7b0492370b249b11e8f07a51afac45037afee9d1"}
    };
    for (size_t i = 0; i < sizeof(vecs) / sizeof(vecs[0]); i++) {
        void *s = pion_str_from_cstr(vecs[i].in, -1);
        void *h = pion_sha256_hex(s);
        void *exp = pion_str_from_cstr(vecs[i].hex, 64);
        assert(pion_str_eq(h, exp) == 1);
        pion_rc_dec(s);
        pion_rc_dec(h);
        pion_rc_dec(exp);
    }
    /* Block-padding boundary lengths (55/56/63/64/65/119/120/128 bytes). */
    static const struct {
        int len;
        const char *hex;
    } bvecs[] = {
        {55,  "595615dbe4f0f407ae397d08b4c2cb870cb9b0e11937416f950c5160acf9c005"},
        {56,  "784f623b787495078e93ff28a25b581df0584055a7e71d8cd90c454716b92f51"},
        {63,  "5ca3e1ef5207490eac01a795e5cc94d59582a5118bf9534665c8668d87aa647c"},
        {64,  "2fcd5a0d60e4c941381fcc4e00a4bf8be422c3ddfafb93c809e8d1e2bfffae8e"},
        {65,  "1b3cd1877ab2f2f19f7be001722554f336cb799df0329de0bb4c118dc6abc06d"},
        {119, "faef67da856d6fd9c8d12f9ed0a4fefd3cf0ce085ab43e2907418d457e3c354b"},
        {120, "c9512b08619c19fbb503c7da6b46ef20301e5f7a7a5f43989182398536f5c5c8"},
        {128, "6c05be2c4268843ae47e68e611277ce62c02153f2f4d2e1e2a1a4b44f766cf74"}
    };
    char bbuf[128];
    for (int i = 0; i < 128; i++) bbuf[i] = (char)('a' + (i % 26));
    for (size_t i = 0; i < sizeof(bvecs) / sizeof(bvecs[0]); i++) {
        void *s = pion_str_from_cstr(bbuf, bvecs[i].len);
        void *h = pion_sha256_hex(s);
        void *exp = pion_str_from_cstr(bvecs[i].hex, 64);
        assert(pion_str_eq(h, exp) == 1);
        pion_rc_dec(s);
        pion_rc_dec(h);
        pion_rc_dec(exp);
    }
    printf("[PASS] sha256\n");
}

static void test_world(int argc, char **argv) {
    void *w = pion_world_init(argc, argv);
    PionHeader *wh = TEST_HDR(w);
    assert((wh->flags & PION_FLAG_FROZEN) && wh->owner_tid == 0 && wh->local_rc == 0);
    assert(atomic_load_explicit(&wh->shared_rc, memory_order_relaxed) == 1u);
    pion_rc_inc(w);
    assert(atomic_load_explicit(&wh->shared_rc, memory_order_relaxed) == 2u);
    pion_rc_dec(w);
    assert(atomic_load_explicit(&wh->shared_rc, memory_order_relaxed) == 1u);
    assert(pion_world_argc(w) == argc);
    if (argc > 0) {
        void *a0 = pion_world_argv(w, 0);
        assert(pion_str_len(a0) > 0);
        pion_rc_dec(a0);
    }

    int64_t t0 = pion_world_clock_ms(w);
    assert(t0 > 1700000000000LL);

    /* env_get */
    void *path_key = pion_str_from_cstr("PATH", 4);
    int32_t ok = 0;
    void *path_val = pion_world_env_get(w, path_key, &ok);
    assert(ok == 1 && pion_str_len(path_val) > 0);
    pion_rc_dec(path_key);
    pion_rc_dec(path_val);

    void *missing_key = pion_str_from_cstr("PION_NONEXISTENT_ENV_VAR_XYZ", -1);
    void *missing_val = pion_world_env_get(w, missing_key, &ok);
    assert(ok == 0 && pion_str_len(missing_val) == 0);
    pion_rc_dec(missing_key);
    pion_rc_dec(missing_val);

    /* fs_mkdir_p / fs_write / fs_exists / fs_size / fs_read / fs_rename / fs_list_dir / fs_remove */
    char dir_buf[256];
    snprintf(dir_buf, sizeof(dir_buf), "%s/pion_rt_test_%d/sub", pion_test_tmpdir(), pion_test_getpid());
    void *dir_s = pion_str_from_cstr(dir_buf, -1);
    assert(pion_world_fs_mkdir_p(w, dir_s) == 1);
    assert(pion_world_fs_exists(w, dir_s) == 1);

    char file_buf[300];
    snprintf(file_buf, sizeof(file_buf), "%s/zeta.tmp", dir_buf);
    void *file_tmp = pion_str_from_cstr(file_buf, -1);
    void *content = pion_str_from_cstr("pion world fs payload\n", -1);
    assert(pion_world_fs_write(w, file_tmp, content) == 1);
    assert(pion_world_fs_exists(w, file_tmp) == 1);
    assert(pion_world_fs_size(w, file_tmp) == 22);

    /* Atomic rename */
    char file_zeta[300];
    snprintf(file_zeta, sizeof(file_zeta), "%s/zeta.txt", dir_buf);
    void *zeta_s = pion_str_from_cstr(file_zeta, -1);
    assert(pion_world_fs_rename(w, file_tmp, zeta_s) == 1);
    assert(pion_world_fs_exists(w, file_tmp) == 0);
    assert(pion_world_fs_size(w, file_tmp) == -1);
    assert(pion_world_fs_exists(w, zeta_s) == 1);
    assert(pion_world_fs_size(w, zeta_s) == 22);

    void *read_back = pion_world_fs_read(w, zeta_s, &ok);
    assert(ok == 1 && pion_str_eq(read_back, content) == 1);

    /* Write unsorted filenames and verify deterministic lexicographical order */
    const char *extra_names[] = {"mid.txt", "alpha.txt", "beta.txt"};
    char extra_paths[3][300];
    for (int i = 0; i < 3; i++) {
        snprintf(extra_paths[i], sizeof(extra_paths[i]), "%s/%s", dir_buf, extra_names[i]);
        void *ps = pion_str_from_cstr(extra_paths[i], -1);
        assert(pion_world_fs_write(w, ps, content) == 1);
        pion_rc_dec(ps);
    }

    void *entries = pion_world_fs_list_dir(w, dir_s);
    assert(pion_world_fs_is_dir(w, dir_s) == 1);
    assert(pion_world_fs_is_dir(w, zeta_s) == 0);
    assert(pion_arr_len(entries) == 4);
    const char *sorted_expected[] = {"alpha.txt", "beta.txt", "mid.txt", "zeta.txt"};
    for (int i = 0; i < 4; i++) {
        void *exp = pion_str_from_cstr(sorted_expected[i], -1);
        assert(pion_str_eq((void *)(uintptr_t)pion_arr_get(entries, i), exp) == 1);
        pion_rc_dec(exp);
    }

    /* fs_remove */
    assert(pion_world_fs_remove(w, zeta_s) == 1);
    assert(pion_world_fs_exists(w, zeta_s) == 0);
    assert(pion_world_fs_remove(w, zeta_s) == 0);

    /* exec */
    void *cmd = pion_arr_new(3, 1);
    void *sh = pion_str_from_cstr(PION_TEST_SH, -1);
    void *flag = pion_str_from_cstr("-c", -1);
    void *script = pion_str_from_cstr("exit 42", -1);
    pion_arr_push(cmd, (int64_t)(uintptr_t)sh);
    pion_arr_push(cmd, (int64_t)(uintptr_t)flag);
    pion_arr_push(cmd, (int64_t)(uintptr_t)script);
    assert(pion_world_exec(w, cmd) == 42);

    /* fs_read_bytes / fs_write_bytes / fs_append / fs_mtime_ms */
    char bin_path_buf[300];
    snprintf(bin_path_buf, sizeof(bin_path_buf), "%s/bin.dat", dir_buf);
    void *bin_path = pion_str_from_cstr(bin_path_buf, -1);
    assert(pion_world_fs_mtime_ms(w, bin_path) == -1);
    void *raw_b = pion_bytes_new(256);
    for (int i = 0; i < 256; i++) {
        pion_bytes_set(raw_b, i, i);
    }
    assert(pion_world_fs_write_bytes(w, bin_path, raw_b) == 1);
    int64_t mtime = pion_world_fs_mtime_ms(w, bin_path);
    assert(mtime > 1700000000000LL);
    void *read_b = pion_world_fs_read_bytes(w, bin_path, &ok);
    assert(ok == 1 && pion_bytes_len(read_b) == 256);
    for (int i = 0; i < 256; i++) {
        assert(pion_bytes_get(read_b, i) == i);
    }
    void *missing_b_path = pion_str_from_cstr("/nonexistent_pion_bytes_file_xyz", -1);
    void *missing_b = pion_world_fs_read_bytes(w, missing_b_path, &ok);
    assert(ok == 0 && pion_bytes_len(missing_b) == 0);
    pion_test_unlink(bin_path_buf);

    /* fs_append */
    char app_path_buf[300];
    snprintf(app_path_buf, sizeof(app_path_buf), "%s/app.log", dir_buf);
    void *app_path = pion_str_from_cstr(app_path_buf, -1);
    void *line1 = pion_str_from_cstr("first\n", -1);
    void *line2 = pion_str_from_cstr("second\n", -1);
    assert(pion_world_fs_append(w, app_path, line1) == 1);
    assert(pion_world_fs_append(w, app_path, line2) == 1);
    void *app_read = pion_world_fs_read(w, app_path, &ok);
    void *app_exp = pion_str_from_cstr("first\nsecond\n", -1);
    assert(ok == 1 && pion_str_eq(app_read, app_exp) == 1);
    pion_test_unlink(app_path_buf);

    /* exec_capture: normal, non-zero exit, missing binary, and >64KB stdout (no pipe deadlock) */
    int32_t cap_code = -1;
    void *cap_cmd1 = pion_arr_new(3, 1);
    void *cap_s1 = pion_str_from_cstr("printf 'hello-capture'; exit 7", -1);
    pion_arr_push(cap_cmd1, (int64_t)(uintptr_t)sh);
    pion_arr_push(cap_cmd1, (int64_t)(uintptr_t)flag);
    pion_arr_push(cap_cmd1, (int64_t)(uintptr_t)cap_s1);
    void *cap_out1 = pion_world_exec_capture(w, cap_cmd1, &cap_code);
    void *cap_exp1 = pion_str_from_cstr("hello-capture", -1);
    assert(cap_code == 7 && pion_str_eq(cap_out1, cap_exp1) == 1);

    /* Large stdout (>128 KB, well over OS 64KB pipe buffer) */
    void *cap_cmd_big = pion_arr_new(3, 1);
    void *cap_s_big = pion_str_from_cstr("head -c 131072 /dev/zero | tr '\\0' 'A'", -1);
    pion_arr_push(cap_cmd_big, (int64_t)(uintptr_t)sh);
    pion_arr_push(cap_cmd_big, (int64_t)(uintptr_t)flag);
    pion_arr_push(cap_cmd_big, (int64_t)(uintptr_t)cap_s_big);
    void *cap_out_big = pion_world_exec_capture(w, cap_cmd_big, &cap_code);
    assert(cap_code == 0 && pion_str_len(cap_out_big) == 131072);
    assert(pion_str_byte_at(cap_out_big, 0) == 'A' && pion_str_byte_at(cap_out_big, 131071) == 'A');

    /* Missing binary -> exit 127 */
    void *cap_cmd_miss = pion_arr_new(1, 1);
    void *cap_s_miss = pion_str_from_cstr("/nonexistent_pion_cap_cmd_xyz", -1);
    pion_arr_push(cap_cmd_miss, (int64_t)(uintptr_t)cap_s_miss);
    void *cap_out_miss = pion_world_exec_capture(w, cap_cmd_miss, &cap_code);
    assert(cap_code == 127 && pion_str_len(cap_out_miss) == 0);

    pion_rc_dec(bin_path); pion_rc_dec(raw_b); pion_rc_dec(read_b);
    pion_rc_dec(missing_b_path); pion_rc_dec(missing_b);
    pion_rc_dec(app_path); pion_rc_dec(line1); pion_rc_dec(line2);
    pion_rc_dec(app_read); pion_rc_dec(app_exp);
    pion_rc_dec(cap_cmd1); pion_rc_dec(cap_s1); pion_rc_dec(cap_out1); pion_rc_dec(cap_exp1);
    pion_rc_dec(cap_cmd_big); pion_rc_dec(cap_s_big); pion_rc_dec(cap_out_big);
    pion_rc_dec(cap_cmd_miss); pion_rc_dec(cap_s_miss); pion_rc_dec(cap_out_miss);

    /* cleanup temp files */
    for (int i = 0; i < 3; i++) {
        pion_test_unlink(extra_paths[i]);
    }
    pion_test_rmdir(dir_buf);
    snprintf(dir_buf, sizeof(dir_buf), "%s/pion_rt_test_%d", pion_test_tmpdir(), pion_test_getpid());
    pion_test_rmdir(dir_buf);

    pion_rc_dec(sh);
    pion_rc_dec(flag);
    pion_rc_dec(script);
    pion_rc_dec(cmd);
    pion_rc_dec(entries);
    pion_rc_dec(read_back);
    pion_rc_dec(content);
    pion_rc_dec(zeta_s);
    pion_rc_dec(file_tmp);
    pion_rc_dec(dir_s);
    pion_rc_dec(w);
    printf("[PASS] world_capabilities\n");
}

/* ============================================================================
 * 2. Multithreaded Stress Tests (TSan / ASan clean)
 * ============================================================================ */

typedef struct SharedRcEnv {
    void *str;
    void *node;
    void *counter;
} SharedRcEnv;

static void shared_rc_env_drop(void *p) {
    SharedRcEnv *e = (SharedRcEnv *)p;
    pion_rc_dec(e->str);
    pion_rc_dec(e->node);
    pion_rc_dec(e->counter);
}

static void shared_rc_worker(void *arg) {
    SharedRcEnv *e = (SharedRcEnv *)arg;
    for (int i = 0; i < 2000; i++) {
        pion_rc_inc(e->str);
        pion_rc_inc(e->node);
        assert(pion_str_len(e->str) == 13);
        assert(((TestNode *)e->node)->id == 777);
        pion_rc_dec(e->node);
        pion_rc_dec(e->str);
    }
    /* MT worker local unfrozen RC + slab alloc + immortal fast path */
    void *local = test_node_new(778, NULL);
    assert(pion_hdr_owner(local) != 0u);
    pion_rc_inc(local);
    pion_rc_dec(local);
    pion_rc_dec(local);
    pion_rc_inc(kImmortalHello);
    pion_rc_dec(kImmortalHello);
    pion_atomic_fetch_add(e->counter, 1);
}


/* ============================================================================
 * #thread_local (pion_tl_get): lazy per-thread slots, exit drops, ST -> MT
 * ============================================================================ */

static _Atomic int g_tl_inits = 0;
static uint32_t g_tl_cell_int, g_tl_cell_obj, g_tl_cell_nest, g_tl_cell_rec;
static uint32_t g_tl_cells_many[20];
static void *g_tl_main_obj;

static uint64_t tl_init_int(void) {
    atomic_fetch_add(&g_tl_inits, 1);
    return 41u;
}

static uint64_t tl_init_obj(void) {
    atomic_fetch_add(&g_tl_inits, 1);
    return (uint64_t)(uintptr_t)test_node_new(5, NULL);
}

static uint64_t tl_init_small(void) {
    return 7u;
}

/* Initializer that creates 20 more slots: the slot array grows under it. */
static uint64_t tl_init_nest(void) {
    uint64_t sum = 0;
    for (int i = 0; i < 20; i++) sum += pion_tl_get(&g_tl_cells_many[i], tl_init_small, 0);
    return sum;
}

static uint64_t tl_init_rec(void) {
    return pion_tl_get(&g_tl_cell_rec, tl_init_rec, 0) + 1u;
}

static TestNode *tl_node(void) {
    return (TestNode *)(uintptr_t)pion_tl_get(&g_tl_cell_obj, tl_init_obj, 1);
}

/* Single-threaded: lazy init once per slot, stable objects, growth inside init. */
static void test_tl_st(void) {
    atomic_store(&g_tl_inits, 0);
    assert(pion_tl_get(&g_tl_cell_int, tl_init_int, 0) == 41u);
    assert(pion_tl_get(&g_tl_cell_int, tl_init_int, 0) == 41u);
    assert(g_tl_cell_int != 0u && atomic_load(&g_tl_inits) == 1);
    TestNode *n = tl_node();
    assert(n == tl_node() && n->id == 5 && atomic_load(&g_tl_inits) == 2);
    assert(pion_hdr_owner(n) == 1u);
    g_tl_main_obj = n;
    assert(pion_tl_get(&g_tl_cell_nest, tl_init_nest, 0) == 140u);
    assert(pion_tl_get(&g_tl_cell_nest, tl_init_nest, 0) == 140u);
    for (int i = 0; i < 20; i++) assert(pion_tl_get(&g_tl_cells_many[i], tl_init_small, 0) == 7u);
    printf("[PASS] tl_st (lazy init once, nested growth)\n");
}

static _Atomic int g_tl_ok;

static void tl_worker(void *env) {
    (void)env;
    TestNode *n = tl_node();
    for (int i = 0; i < 1000; i++) tl_node()->id++;
    int good = pion_tl_get(&g_tl_cell_int, tl_init_int, 0) == 41u && n == tl_node() && n->id == 1005 &&
        n != g_tl_main_obj && pion_hdr_owner(n) == (uint32_t)pion_cur_tid() && pion_hdr_owner(n) != 1u;
    if (good) atomic_fetch_add(&g_tl_ok, 1);
}

/* MT (after pion_enter_mt): the ST owner keeps its objects, 8 workers get
 * isolated slots, and every worker object is dropped when its thread exits. */
static void test_tl_mt(void) {
    assert(pion_cur_tid() == 1u && tl_node() == g_tl_main_obj && pion_hdr_owner(g_tl_main_obj) == 1u);
    atomic_store(&g_tl_inits, 0);
    int64_t drops0 = atomic_load(&g_drop_count);
    void *env = pion_alloc(8u, PION_TAG_STRUCT, NULL);
    void *sc = pion_scope_begin();
    for (int i = 0; i < 8; i++) pion_scope_spawn(sc, tl_worker, env);
    pion_scope_end(sc);
    pion_rc_dec(env);
    assert(atomic_load(&g_tl_ok) == 8 && atomic_load(&g_tl_inits) == 16);
    assert(atomic_load(&g_drop_count) - drops0 == 8);
    assert(((TestNode *)g_tl_main_obj)->id == 5 && tl_node() == g_tl_main_obj);
    printf("[PASS] tl_mt (8 threads isolated, 8 exit drops)\n");
}

#ifndef _WIN32
/* Return a process-lifetime success token. The slot object dies before join. */
static void *tl_foreign_thread(void *arg) {
    (void)arg;
    /* Second thread touching #thread_local while ST: forces MT with its own tid. */
    TestNode *n = tl_node();
    int good = pion_cur_tid() > 1u && pion_hdr_owner(n) == (uint32_t)pion_cur_tid() && n != g_tl_main_obj;
    return good ? &g_tl_cell_obj : NULL;
}
#endif

#ifndef _WIN32
static void *tl_enter_thread(void *arg) {
    (void)arg;
    /* A second host thread switching to MT itself must not take tid 1. */
    pion_enter_mt();
    TestNode *n = tl_node();
    int good = pion_cur_tid() > 1u && pion_hdr_owner(n) == (uint32_t)pion_cur_tid();
    return good ? &g_tl_cell_obj : NULL;
}
#endif

#ifndef _WIN32
static void *tl_owner_thread(void *arg) {
    int mt_first = *(const int *)arg;
    if (mt_first) pion_enter_mt();
    TestNode *n = tl_node();
    assert(pion_mt_flag == (uint32_t)mt_first);
    assert(pion_cur_tid() == 1u && pion_hdr_owner(n) == 1u);
    return NULL;
}

static void *tl_bystander_thread(void *mine) {
    /* The lists the owner left are its successor's: this thread has others,
     * and so another slab page. */
    void *p = pion_alloc_uninit(sizeof(TestNode), PION_TAG_STRUCT, NULL);
    int64_t st[2];
    pion_rt_allocator_stats(st, 2);
    assert(st[1] == 0 || ((uintptr_t)p ^ (uintptr_t)mine) >= 65536u);
    pion_rc_dec(p);
    return NULL;
}

static void *tl_successor_thread(void *arg) {
    int mt_first = *(const int *)arg;
    int64_t drops = atomic_load(&g_drop_count);
    /* Allocate before touching the same binding as the joined owner. */
    TestNode *mine = test_node_new(6, NULL);
    uint32_t tid = (uint32_t)pion_cur_tid();
    assert(pion_mt_flag == (uint32_t)mt_first);
    assert(mt_first ? tid > 1u : tid == 1u);
    assert(pion_hdr_owner(mine) == tid);
    TestNode *n = tl_node();
    assert(pion_mt_flag == (uint32_t)mt_first && pion_cur_tid() == tid);
    assert(pion_hdr_owner(mine) == tid && pion_hdr_owner(n) == tid);
    pion_enter_mt();
    assert(pion_mt_flag == 1u && pion_cur_tid() == tid);
    assert(pion_hdr_owner(mine) == tid && pion_hdr_owner(n) == tid);
    pthread_t th;
    assert(pthread_create(&th, NULL, tl_bystander_thread, mine) == 0);
    assert(pthread_join(th, NULL) == 0);
    pion_rc_freeze(mine);
    assert(pion_hdr_owner(mine) == 0u);
    pion_rc_dec(mine);
    assert(atomic_load(&g_drop_count) - drops == 1);
    return NULL;
}
#endif

/* Only an owner that exits in ST leaves tid 1 available to its successor. */
static int test_tl_owner_exit(int mt_first) {
#ifndef _WIN32
    int64_t drops0 = atomic_load(&g_drop_count);
    pthread_t th;
    assert(pthread_create(&th, NULL, tl_owner_thread, &mt_first) == 0);
    assert(pthread_join(th, NULL) == 0);
    assert(atomic_load(&g_tl_inits) == 1);
    assert(atomic_load(&g_drop_count) - drops0 == 1);
    assert(pion_mt_flag == (uint32_t)mt_first);
    assert(pthread_create(&th, NULL, tl_successor_thread, &mt_first) == 0);
    assert(pthread_join(th, NULL) == 0);
    assert(atomic_load(&g_tl_inits) == 2);
    assert(atomic_load(&g_drop_count) - drops0 == 3);
    void *s = pion_str_from_cstr("after", 5);
    pion_rc_dec(s);
#endif
    printf("[PASS] tl_owner_exit%s (exit drops and successor ownership)\n", mt_first ? " (MT first)" : "");
    return 0;
}

#ifndef _WIN32
static void *g_tl_handoff_obj;

static void *tl_handoff_thread(void *arg) {
    (void)arg;
    /* Sequential handoff (SPEC §4.2 (1)): the new thread continues in ST mode,
     * takes the #thread_local owner identity and then enters MT itself. */
    void *mine = pion_str_from_cstr("second", 6);
    TestNode *n = tl_node();
    pion_enter_mt();
    int good = pion_cur_tid() == 1u && pion_hdr_owner(n) == 1u &&
        pion_hdr_owner(mine) == 1u && pion_hdr_owner(g_tl_handoff_obj) == 1u;
    pion_rc_freeze(g_tl_handoff_obj);
    pion_rc_freeze(mine);
    pion_rc_dec(mine);
    return good ? &g_tl_cell_obj : NULL;
}
#endif

/* `--st-handoff-tid`: ST inc/dec/cur_tid on thread M must not leave t_pion_tid = 1
 * cached across sequential handoff when thread R calls pion_enter_mt() and claims tid 1. */
#ifndef _WIN32
typedef struct {
    pthread_mutex_t mu;
    pthread_cond_t cv;
    int r_entered;
    int m_checked;
    void *obj;
} StHandoffTidCtx;

static void *st_handoff_tid_r(void *arg) {
    StHandoffTidCtx *c = (StHandoffTidCtx *)arg;
    pion_enter_mt();
    assert(pion_cur_tid() == 1u);
    pthread_mutex_lock(&c->mu);
    c->r_entered = 1;
    pthread_cond_broadcast(&c->cv);
    while (!c->m_checked) {
        pthread_cond_wait(&c->cv, &c->mu);
    }
    pthread_mutex_unlock(&c->mu);
    pion_rc_dec(c->obj);
    return NULL;
}
#endif

static int test_st_handoff_no_stale_tid1(void) {
#ifndef _WIN32
    void *o = pion_alloc(16, 0, NULL);
    pion_rc_inc(o);
    pion_rc_dec(o);
    assert(pion_cur_tid() == 1u);
    pion_rc_inc_mask(&o, 1u);
    pion_rc_dec_mask(&o, 1u);
    StHandoffTidCtx c;
    assert(pthread_mutex_init(&c.mu, NULL) == 0);
    assert(pthread_cond_init(&c.cv, NULL) == 0);
    c.r_entered = 0;
    c.m_checked = 0;
    c.obj = o;
    pthread_t th;
    assert(pthread_create(&th, NULL, st_handoff_tid_r, &c) == 0);
    pthread_mutex_lock(&c.mu);
    while (!c.r_entered) {
        pthread_cond_wait(&c.cv, &c.mu);
    }
    pthread_mutex_unlock(&c.mu);
    uint64_t m_tid = pion_cur_tid();
    pthread_mutex_lock(&c.mu);
    c.m_checked = 1;
    pthread_cond_broadcast(&c.cv);
    pthread_mutex_unlock(&c.mu);
    assert(pthread_join(th, NULL) == 0);
    pthread_cond_destroy(&c.cv);
    pthread_mutex_destroy(&c.mu);
    assert(m_tid != 1u && m_tid >= 2u && m_tid <= 0x7FFFFFFFu);
#endif
    printf("[PASS] st_handoff_no_stale_tid1\n");
    return 0;
}

/* `--tl-seq-handoff`: ST objects handed from the main thread to one worker
 * stay valid when the worker uses #thread_local and enters MT. */
static int test_tl_seq_handoff(void) {
#ifndef _WIN32
    g_tl_handoff_obj = pion_str_from_cstr("first", 5);
    int64_t drops0 = atomic_load(&g_drop_count);
    pthread_t th;
    void *res = NULL;
    assert(pthread_create(&th, NULL, tl_handoff_thread, NULL) == 0);
    assert(pthread_join(th, &res) == 0);
    assert(res != NULL);
    assert(atomic_load(&g_drop_count) - drops0 == 1);
    pion_rc_dec(g_tl_handoff_obj);
#endif
    printf("[PASS] tl_seq_handoff (ST handoff, worker owns #thread_local and enters MT)\n");
    return 0;
}

/* `--tl-st-enter`: the ST #thread_local owner keeps tid 1 when another thread
 * calls pion_enter_mt directly. */
static int test_tl_st_enter(void) {
#ifndef _WIN32
    g_tl_main_obj = tl_node();
    pthread_t th;
    void *res = NULL;
    assert(pthread_create(&th, NULL, tl_enter_thread, NULL) == 0);
    assert(pthread_join(th, &res) == 0);
    assert(res != NULL);
    assert(pion_cur_tid() == 1u && tl_node() == g_tl_main_obj && pion_hdr_owner(g_tl_main_obj) == 1u);
    void *s = pion_str_from_cstr("after", 5);
    pion_rc_freeze(s);
    pion_rc_dec(s);
#endif
    printf("[PASS] tl_st_enter (ST owner kept tid 1, other thread entered MT with its own tid)\n");
    return 0;
}

#ifndef _WIN32
static _Atomic int g_mt_switch_freezing = 0;
static _Atomic int g_mt_switch_returned = 0;
static void *g_mt_switch_roots[2];

static int mt_switch_immortal(void *obj) {
    PionHeader *h = ((PionHeader *)obj) - 1;
    return (atomic_load((_Atomic uint16_t *)&h->flags) & PION_FLAG_IMMORTAL) != 0;
}

static void mt_switch_drop(void *obj) { (void)obj; }

/* Runs on the switching thread while its roots are still being frozen. Gives
 * the other pion_enter_mt() call time to return if it does not wait. */
static void mt_switch_freeze(void *obj) {
    (void)obj;
    atomic_store(&g_mt_switch_freezing, 1);
    for (int i = 0; i < 20000 && !atomic_load(&g_mt_switch_returned); i++) sched_yield();
}

static void *mt_switch_second(void *arg) {
    (void)arg;
    while (!atomic_load(&g_mt_switch_freezing)) sched_yield();
    pion_enter_mt();
    int good = mt_switch_immortal(g_mt_switch_roots[0]) && mt_switch_immortal(g_mt_switch_roots[1]);
    atomic_store(&g_mt_switch_returned, 1);
    /* What the wait is for: RC on a root from a thread that does not own it. */
    if (good) {
        for (int i = 0; i < 2; i++) {
            pion_rc_inc(g_mt_switch_roots[i]);
            pion_rc_dec(g_mt_switch_roots[i]);
        }
    }
    return good ? &g_mt_switch_roots : NULL;
}
#endif

/* `--mt-switch`: pion_enter_mt() called while another thread is switching
 * returns only once every deferred root is immortal. */
static int test_mt_switch(void) {
#ifndef _WIN32
    static const PionTypeOps ops = { mt_switch_drop, mt_switch_freeze };
    assert(pion_mt_flag == 0u);
    g_mt_switch_roots[0] = pion_alloc(16, (uint16_t)(PION_TAG_STRUCT | PION_FLAG_DROP_OPS),
                                      (PionDropFn)(const void *)&ops);
    g_mt_switch_roots[1] = pion_str_from_cstr("root", 4);
    for (int i = 0; i < 2; i++) {
        pion_rc_immortalize(g_mt_switch_roots[i]);
        assert(!mt_switch_immortal(g_mt_switch_roots[i])); /* deferred until MT */
    }
    pthread_t th;
    void *res = NULL;
    assert(pthread_create(&th, NULL, mt_switch_second, NULL) == 0);
    pion_enter_mt();
    assert(pthread_join(th, &res) == 0);
    if (res == NULL) {
        fprintf(stderr, "FAIL mt_switch: pion_enter_mt returned before every root was immortal\n");
        return 1;
    }
#endif
    printf("[PASS] mt_switch (a concurrent pion_enter_mt waits for the immortal roots)\n");
    return 0;
}

static void *g_imm_race_obj;

static void imm_race_worker(void *arg) {
    pion_rc_inc(arg);
    for (int i = 0; i < 2000; i++) {
        pion_rc_inc(g_imm_race_obj);
        if (i == 1000) pion_rc_immortalize(g_imm_race_obj);
        pion_rc_dec(g_imm_race_obj);
    }
    pion_rc_dec(arg);
}

/* Threads that share a frozen object may mark it immortal at once, while others
 * still count it (TSan checks the header accesses). */
static void test_mt_immortalize_race(void) {
    void *arg = pion_atomic_new(0);
    for (int round = 0; round < 8; round++) {
        g_imm_race_obj = pion_mutex_new(round, 0); /* frozen from birth */
        PionHeader *h = ((PionHeader *)g_imm_race_obj) - 1;
        assert(h->owner_tid == 0u && (h->flags & PION_FLAG_IMMORTAL) == 0u);
        void *sc = pion_scope_begin();
        for (int i = 0; i < 4; i++) pion_scope_spawn(sc, imm_race_worker, arg);
        pion_scope_end(sc);
        assert((h->flags & (PION_FLAG_IMMORTAL | PION_FLAG_FROZEN)) == (PION_FLAG_IMMORTAL | PION_FLAG_FROZEN));
        assert(h->owner_tid == 0u);
        assert(pion_mutex_lock(g_imm_race_obj) == round);
        pion_mutex_unlock(g_imm_race_obj);
        h->flags &= (uint16_t)~PION_FLAG_IMMORTAL; /* free it: LSan */
        atomic_store(&h->shared_rc, 1u);
        pion_rc_dec(g_imm_race_obj);
    }
    /* A static object is immortal already and may live in read-only memory. */
    static const struct { PionHeader h; int64_t v; } ro = {
        { 0, 0, 1, PION_TAG_STRUCT, PION_FLAG_FROZEN | PION_FLAG_IMMORTAL, NULL }, 7 };
    pion_rc_immortalize((void *)(uintptr_t)&ro.v);
    assert(ro.v == 7);
    pion_rc_dec(arg);
    printf("[PASS] mt_immortalize_race (concurrent immortalize + RC on a frozen object)\n");
}

static void *g_imm_read_objs[3]; /* frozen: a node with a drop_fn, a String, a Bytes */
static void *g_imm_read_lock;    /* guards the Bytes, as Mutex[Bytes] does */

static void imm_read_worker(void *arg) {
    pion_rc_inc(arg);
    void *map = pion_map_new(0);
    pion_map_set(map, g_imm_read_objs[1], 5);
    for (int i = 0; i < 200; i++) {
        void *arr = pion_arr_new(3, 1);
        for (int k = 0; k < 3; k++) pion_arr_push(arr, (int64_t)(uintptr_t)g_imm_read_objs[k]);
        pion_rc_dec(arr);
        assert(pion_map_get(map, g_imm_read_objs[1]) == 5);
        (void)pion_mutex_lock(g_imm_read_lock);
        void *im = pion_bytes_take_imm(g_imm_read_objs[2]);
        pion_mutex_unlock(g_imm_read_lock);
        pion_rc_dec(im);
        if (i == 100) {
            for (int k = 0; k < 3; k++) pion_rc_immortalize(g_imm_read_objs[k]);
        }
    }
    pion_rc_dec(map);
    pion_rc_dec(arg);
}

/* Every other place that reads the flags of a frozen object while a thread may
 * mark it immortal: array drop, the map lookup hint, Bytes::take_imm and the
 * walk of pion_rc_immortalize itself (TSan). */
static void test_mt_immortalize_readers(void) {
    void *arg = pion_atomic_new(0);
    for (int round = 0; round < 8; round++) {
        g_imm_read_objs[0] = test_node_new(round, NULL);
        g_imm_read_objs[1] = pion_str_from_cstr("shared", 6);
        g_imm_read_objs[2] = pion_bytes_new(4);
        g_imm_read_lock = pion_mutex_new(0, 0);
        for (int k = 0; k < 3; k++) pion_rc_freeze(g_imm_read_objs[k]);
        void *sc = pion_scope_begin();
        for (int i = 0; i < 4; i++) pion_scope_spawn(sc, imm_read_worker, arg);
        pion_scope_end(sc);
        for (int k = 0; k < 3; k++) {
            PionHeader *h = ((PionHeader *)g_imm_read_objs[k]) - 1;
            assert((h->flags & (PION_FLAG_IMMORTAL | PION_FLAG_FROZEN)) == (PION_FLAG_IMMORTAL | PION_FLAG_FROZEN));
            h->flags &= (uint16_t)~PION_FLAG_IMMORTAL; /* free it: LSan */
            atomic_store(&h->shared_rc, 1u);
            pion_rc_dec(g_imm_read_objs[k]);
        }
        pion_rc_dec(g_imm_read_lock);
    }
    pion_rc_dec(arg);
    printf("[PASS] mt_immortalize_readers (array drop, map hint, take_imm, freeze walk)\n");
}

/* `--tl-st-foreign`: a fresh ST process whose main thread owns #thread_local
 * objects; a raw foreign thread then forces MT without stealing tid 1. */
static int test_tl_st_foreign(void) {
#ifndef _WIN32
    g_tl_main_obj = tl_node();
    assert(pion_hdr_owner(g_tl_main_obj) == 1u && pion_cur_tid() == 1u);
    int64_t drops0 = atomic_load(&g_drop_count);
    pthread_t th;
    void *res = NULL;
    assert(pthread_create(&th, NULL, tl_foreign_thread, NULL) == 0);
    assert(pthread_join(th, &res) == 0);
    assert(res != NULL);
    assert(atomic_load(&g_drop_count) - drops0 == 1);
    assert(pion_cur_tid() == 1u && tl_node() == g_tl_main_obj && pion_hdr_owner(g_tl_main_obj) == 1u);
    void *s = pion_str_from_cstr("after", 5);
    pion_rc_freeze(s);
    pion_rc_dec(s);
#endif
    printf("[PASS] tl_st_foreign (ST owner kept, foreign thread forced MT)\n");
    return 0;
}

static void test_mt_shared_rc(void) {
    atomic_store(&g_drop_count, 0);
    void *str = pion_str_from_cstr("frozen-string", 13);
    void *node = test_node_new(777, NULL);
    void *counter = pion_atomic_new(0);
    pion_rc_freeze(str);
    pion_rc_freeze(node);

    SharedRcEnv *env = (SharedRcEnv *)pion_alloc((uint32_t)sizeof(SharedRcEnv),
                                               PION_TAG_STRUCT, shared_rc_env_drop);
    pion_rc_inc(str);
    pion_rc_inc(node);
    pion_rc_inc(counter);
    env->str = str;
    env->node = node;
    env->counter = counter;

    void *sc = pion_scope_begin();
    for (int i = 0; i < 8; i++) {
        pion_scope_spawn(sc, shared_rc_worker, env);
    }
    pion_scope_end(sc);

    assert(pion_atomic_load(counter) == 8);
    assert(atomic_load(&g_drop_count) == 8);
    pion_rc_dec(env);
    pion_rc_dec(str);
    pion_rc_dec(node);
    pion_rc_dec(counter);
    assert(atomic_load(&g_drop_count) == 9);
    /* MT main thread local unfrozen RC + slab alloc + immortal fast path */
    void *main_local = test_node_new(779, NULL);
    assert(pion_hdr_owner(main_local) == 1u);
    pion_rc_inc(main_local);
    assert(atomic_load(&g_drop_count) == 9);
    pion_rc_dec(main_local);
    assert(atomic_load(&g_drop_count) == 9);
    pion_rc_dec(main_local);
    assert(atomic_load(&g_drop_count) == 10);
    pion_rc_inc(kImmortalHello);
    pion_rc_dec(kImmortalHello);
    assert(pion_str_len(kImmortalHello) == 14);
    printf("[PASS] mt_shared_rc (8 threads)\n");
}

typedef struct ChanEnv {
    void *ch;
    void *sum_atomic;
    void *cnt_atomic;
    int64_t start;
    int64_t count;
} ChanEnv;

static void chan_env_drop(void *p) {
    ChanEnv *e = (ChanEnv *)p;
    pion_rc_dec(e->ch);
    pion_rc_dec(e->sum_atomic);
    pion_rc_dec(e->cnt_atomic);
}

static void chan_producer(void *arg) {
    ChanEnv *e = (ChanEnv *)arg;
    for (int64_t i = 0; i < e->count; i++) {
        void *n = test_node_new(e->start + i, NULL);
        int32_t ok = pion_chan_send(e->ch, (int64_t)(uintptr_t)n);
        assert(ok == 1);
        pion_rc_dec(n);
    }
}

static void chan_consumer(void *arg) {
    ChanEnv *e = (ChanEnv *)arg;
    int64_t local_sum = 0;
    int64_t local_cnt = 0;
    int64_t val = 0;
    while (pion_chan_recv(e->ch, &val)) {
        TestNode *n = (TestNode *)(uintptr_t)val;
        local_sum += n->id;
        local_cnt++;
        pion_rc_dec(n);
    }
    pion_atomic_fetch_add(e->sum_atomic, local_sum);
    pion_atomic_fetch_add(e->cnt_atomic, local_cnt);
}

/* Lost-wakeup stress for the channel handoff: capacity-1 channels flip between
 * empty and full on every message, so every send/recv crosses a waiter edge.
 * (a) 16 producers x 16 consumers of scalars through one cap-1 channel;
 * (b) a 32-thread ring of cap-1 channels passing one token 4,000 hops. */
typedef struct RingEnv {
    void *in;
    void *next;
    void *res;
    int64_t hops;
} RingEnv;

static void ring_env_drop(void *p) {
    RingEnv *e = (RingEnv *)p;
    pion_rc_dec(e->in);
    pion_rc_dec(e->next);
    pion_rc_dec(e->res);
}

static void ring_worker(void *arg) {
    RingEnv *e = (RingEnv *)arg;
    int64_t v = 0;
    while (pion_chan_recv(e->in, &v)) {
        int32_t ok = pion_chan_send(v >= e->hops ? e->res : e->next, v >= e->hops ? v : v + 1);
        assert(ok == 1);
        (void)ok;
    }
}

static void chan_scalar_producer(void *arg) {
    ChanEnv *e = (ChanEnv *)arg;
    for (int64_t i = 0; i < e->count; i++) {
        int32_t ok = pion_chan_send(e->ch, e->start + i);
        assert(ok == 1);
        (void)ok;
    }
}

static void chan_scalar_consumer(void *arg) {
    ChanEnv *e = (ChanEnv *)arg;
    int64_t local_sum = 0, local_cnt = 0, val = 0;
    while (pion_chan_recv(e->ch, &val)) {
        local_sum += val;
        local_cnt++;
    }
    pion_atomic_fetch_add(e->sum_atomic, local_sum);
    pion_atomic_fetch_add(e->cnt_atomic, local_cnt);
}

static void test_mt_channel_handoff_stress(void) {
    const int n = 16;
    const int64_t per = 2000;
    void *ch = pion_chan_new(1, 0);
    void *sum_a = pion_atomic_new(0);
    void *cnt_a = pion_atomic_new(0);
    void *cons = pion_scope_begin();
    void *prod = pion_scope_begin();
    for (int k = 0; k < 2 * n; k++) {
        ChanEnv *e = (ChanEnv *)pion_alloc((uint32_t)sizeof(ChanEnv), PION_TAG_STRUCT, chan_env_drop);
        pion_rc_inc(ch); pion_rc_inc(sum_a); pion_rc_inc(cnt_a);
        e->ch = ch; e->sum_atomic = sum_a; e->cnt_atomic = cnt_a;
        e->start = (k - n) * per + 1;
        e->count = per;
        if (k < n) pion_scope_spawn(cons, chan_scalar_consumer, e);
        else pion_scope_spawn(prod, chan_scalar_producer, e);
        pion_rc_dec(e);
    }
    pion_scope_end(prod);
    pion_chan_close(ch);
    pion_scope_end(cons);
    const int64_t total = n * per;
    assert(pion_atomic_load(cnt_a) == total);
    assert(pion_atomic_load(sum_a) == total * (total + 1) / 2);
    pion_rc_dec(ch); pion_rc_dec(sum_a); pion_rc_dec(cnt_a);

    enum { RING = 32 };
    const int64_t hops = 4000;
    void *ring[RING];
    for (int i = 0; i < RING; i++) ring[i] = pion_chan_new(1, 0);
    void *res = pion_chan_new(1, 0);
    void *sc = pion_scope_begin();
    for (int i = 0; i < RING; i++) {
        RingEnv *e = (RingEnv *)pion_alloc((uint32_t)sizeof(RingEnv), PION_TAG_STRUCT, ring_env_drop);
        pion_rc_inc(ring[i]); pion_rc_inc(ring[(i + 1) % RING]); pion_rc_inc(res);
        e->in = ring[i]; e->next = ring[(i + 1) % RING]; e->res = res; e->hops = hops;
        pion_scope_spawn(sc, ring_worker, e);
        pion_rc_dec(e);
    }
    int64_t out = -1;
    int32_t sent = pion_chan_send(ring[0], 0);
    int32_t got = pion_chan_recv(res, &out);
    assert(sent == 1 && got == 1 && out == hops);
    (void)sent; (void)got;
    for (int i = 0; i < RING; i++) pion_chan_close(ring[i]);
    pion_scope_end(sc);
    for (int i = 0; i < RING; i++) pion_rc_dec(ring[i]);
    pion_rc_dec(res);
    printf("[PASS] mt_channel_handoff_stress (16P16C cap-1 x 32000 msgs, 32-thread ring x %d hops)\n", (int)hops);
}

static void test_mt_channel_10k(void) {
    atomic_store(&g_drop_count, 0);
    const int64_t total_msgs = 10000;
    const int n_prod = 4;
    const int n_cons = 4;
    const int64_t per_prod = total_msgs / n_prod;

    void *ch = pion_chan_new(64, 1); /* bounded MPMC channel of frozen objects */
    void *sum_a = pion_atomic_new(0);
    void *cnt_a = pion_atomic_new(0);

    void *cons_scope = pion_scope_begin();
    for (int i = 0; i < n_cons; i++) {
        ChanEnv *e = (ChanEnv *)pion_alloc((uint32_t)sizeof(ChanEnv), PION_TAG_STRUCT, chan_env_drop);
        pion_rc_inc(ch); pion_rc_inc(sum_a); pion_rc_inc(cnt_a);
        e->ch = ch; e->sum_atomic = sum_a; e->cnt_atomic = cnt_a;
        pion_scope_spawn(cons_scope, chan_consumer, e);
        pion_rc_dec(e);
    }

    void *prod_scope = pion_scope_begin();
    for (int i = 0; i < n_prod; i++) {
        ChanEnv *e = (ChanEnv *)pion_alloc((uint32_t)sizeof(ChanEnv), PION_TAG_STRUCT, chan_env_drop);
        pion_rc_inc(ch); pion_rc_inc(sum_a); pion_rc_inc(cnt_a);
        e->ch = ch; e->sum_atomic = sum_a; e->cnt_atomic = cnt_a;
        e->start = i * per_prod + 1;
        e->count = per_prod;
        pion_scope_spawn(prod_scope, chan_producer, e);
        pion_rc_dec(e);
    }
    pion_scope_end(prod_scope);
    pion_chan_close(ch);
    pion_scope_end(cons_scope);

    int64_t expected_sum = total_msgs * (total_msgs + 1) / 2;
    assert(pion_atomic_load(cnt_a) == total_msgs);
    assert(pion_atomic_load(sum_a) == expected_sum);
    assert(pion_chan_send(ch, 0) == 0); /* closed channel rejects sends */

    pion_rc_dec(ch);
    pion_rc_dec(sum_a);
    pion_rc_dec(cnt_a);
    assert(atomic_load(&g_drop_count) == total_msgs);
    printf("[PASS] mt_channel_10k (4P4C, 10000 msgs, 0 leaks)\n");
}

typedef struct SyncEnv {
    void *mu_int;
    void *mu_obj;
    void *atom;
} SyncEnv;

static void sync_env_drop(void *p) {
    SyncEnv *e = (SyncEnv *)p;
    pion_rc_dec(e->mu_int);
    pion_rc_dec(e->mu_obj);
    pion_rc_dec(e->atom);
}

static void sync_worker(void *arg) {
    SyncEnv *e = (SyncEnv *)arg;
    for (int i = 0; i < 5000; i++) {
        int64_t v = pion_mutex_lock(e->mu_int);
        pion_mutex_set_and_unlock(e->mu_int, v + 1);
        pion_atomic_fetch_add(e->atom, 1);
    }
    for (int i = 0; i < 200; i++) {
        void *old_ptr = (void *)(uintptr_t)pion_mutex_lock(e->mu_obj);
        int64_t next_id = ((TestNode *)old_ptr)->id + 1;
        void *next_node = test_node_new(next_id, NULL);
        pion_mutex_set_and_unlock(e->mu_obj, (int64_t)(uintptr_t)next_node);
        pion_rc_dec(next_node);
    }
}

static void test_mt_mutex_and_atomic(void) {
    atomic_store(&g_drop_count, 0);
    void *mu_int = pion_mutex_new(0, 0);
    void *init_node = test_node_new(0, NULL);
    void *mu_obj = pion_mutex_new((int64_t)(uintptr_t)init_node, 1);
    pion_rc_dec(init_node);
    void *atom = pion_atomic_new(0);

    SyncEnv *env = (SyncEnv *)pion_alloc((uint32_t)sizeof(SyncEnv), PION_TAG_STRUCT, sync_env_drop);
    pion_rc_inc(mu_int); pion_rc_inc(mu_obj); pion_rc_inc(atom);
    env->mu_int = mu_int; env->mu_obj = mu_obj; env->atom = atom;

    void *sc = pion_scope_begin();
    for (int i = 0; i < 8; i++) {
        pion_scope_spawn(sc, sync_worker, env);
    }
    pion_scope_end(sc);

    int64_t final_int = pion_mutex_lock(mu_int);
    pion_mutex_unlock(mu_int);
    assert(final_int == 8 * 5000);
    assert(pion_atomic_load(atom) == 8 * 5000);

    TestNode *final_node = (TestNode *)(uintptr_t)pion_mutex_lock(mu_obj);
    assert(final_node->id == 8 * 200);
    pion_mutex_unlock(mu_obj);

    pion_rc_dec(env);
    pion_rc_dec(mu_int);
    pion_rc_dec(mu_obj);
    pion_rc_dec(atom);
    assert(atomic_load(&g_drop_count) == 1 + 8 * 200);
    printf("[PASS] mt_mutex_and_atomic (8 threads)\n");
}

/* P17-A: `Mutex[Array[String]]` and `Mutex[Map[String, Array[String]]]`.
 * Freezing a container freezes its elements recursively; every object stored
 * into a frozen container later (push / push_owned / set / map_set) is frozen
 * too, so strings created on one worker and released on another keep a
 * correct atomic RC (ASan/LSan: no leak, no double free; TSan: no race). */
typedef struct DeepEnv {
    void *mu_arr;
    void *mu_map;
} DeepEnv;

static void deep_env_drop(void *p) {
    DeepEnv *e = (DeepEnv *)p;
    pion_rc_dec(e->mu_arr);
    pion_rc_dec(e->mu_map);
}

static int is_frozen_obj(void *obj) {
    return ((PionHeader *)obj - 1)->owner_tid == 0;
}

static _Atomic int64_t g_deep_seq = 0;

static void deep_worker(void *arg) {
    DeepEnv *e = (DeepEnv *)arg;
    PION_STATIC_STRING_DEF(kKeyPrefix, "k");
    for (int i = 0; i < 2000; i++) {
        int64_t seq = atomic_fetch_add_explicit(&g_deep_seq, 1, memory_order_relaxed);
        void *s = pion_int_to_str(seq);
        void *arr = (void *)(uintptr_t)pion_mutex_lock(e->mu_arr);
        assert(is_frozen_obj(arr));
        if ((i & 3) == 3 && pion_arr_len(arr) > 0) {
            /* Release (on this thread) a string another worker created. */
            void *popped = (void *)(uintptr_t)pion_arr_pop(arr);
            assert(is_frozen_obj(popped));
            pion_rc_dec(popped);
        } else {
            if ((i & 7) == 5 && pion_arr_len(arr) > 0) {
                pion_arr_set(arr, 0, (int64_t)(uintptr_t)s);
            } else if ((i & 1) == 0) {
                pion_rc_inc(s);
                pion_arr_push_owned(arr, (int64_t)(uintptr_t)s);
            } else {
                pion_arr_push(arr, (int64_t)(uintptr_t)s);
            }
            assert(is_frozen_obj(s));
        }
        pion_mutex_unlock(e->mu_arr);
        pion_rc_dec(s);

        void *num = pion_int_to_str(i & 15);
        void *key = pion_str_concat(kKeyPrefix, num);
        pion_rc_dec(num);
        void *m = (void *)(uintptr_t)pion_mutex_lock(e->mu_map);
        int64_t got = 0;
        void *bucket;
        if (pion_map_try_get(m, key, &got)) {
            bucket = (void *)(uintptr_t)got;
        } else {
            void *fresh = pion_arr_new(0, 1);
            pion_map_set(m, key, (int64_t)(uintptr_t)fresh);
            assert(is_frozen_obj(fresh));
            pion_rc_dec(fresh);
            bucket = fresh;
        }
        void *v = pion_int_to_str(seq);
        pion_arr_push(bucket, (int64_t)(uintptr_t)v);
        assert(is_frozen_obj(v));
        pion_mutex_unlock(e->mu_map);
        pion_rc_dec(v);
        pion_rc_dec(key);
    }
}

/* Array storage: empty arrays and arrays that fit inside the 512..2048 B slab
 * classes without crossing a 512 B boundary (nbytes <= 456, or 513..968,
 * 1025..1480, 1537..1992) are one allocation (data == a + 1 when cap > 0) with
 * no drop_fn unless the elements hold RC; growth moves inline elements to a
 * separate buffer released by pion_arr_drop. Run under ASan/LSan this also
 * checks the inline bytes are never freed on their own and the separate buffer
 * is never leaked. */
static int test_arr_fits_inline(int64_t nbytes) {
    return nbytes == 0 || (nbytes <= 1992 && (((nbytes - 1) & 511) < 456));
}
static PionDropFn test_arr_drop_fn(void *a) {
    return (((PionHeader *)a) - 1)->drop_fn;
}

static int test_arr_inline(void *a) {
    return ((PionArray *)a)->data == (int64_t *)((PionArray *)a + 1);
}

static void test_arr_inline_storage(void) {
    void *gdrop = NULL; /* pion_arr_drop, read from an array that must carry it */
    {
        void *g = pion_arr_new(600, 0); /* 4800 B: separate buffer */
        assert(!test_arr_inline(g) && test_arr_drop_fn(g) != NULL);
        gdrop = (void *)test_arr_drop_fn(g);
        pion_rc_dec(g);
    }
    /* 1. Empty arrays: <= 8 B elements get the 8 inline bytes as first slots
     * (pion_arr_drop only for RC elements); wider ones no buffer, no drop_fn. */
    static const int32_t kinds[] = {0, 1, 2, 4, 16 | (2 << 8), 24};
    static const int64_t kcaps[] = {1, 1, 8, 2, 0, 0};
    for (size_t ki = 0; ki < sizeof(kinds) / sizeof(kinds[0]); ki++) {
        PionArray *e = (PionArray *)pion_arr_new(0, kinds[ki]);
        assert(e->len == 0 && e->cap == kcaps[ki]);
        assert(kcaps[ki] ? test_arr_inline(e) : e->data == NULL);
        assert((void *)test_arr_drop_fn(e) == (kinds[ki] == 1 ? gdrop : NULL));
        pion_rc_dec(e);
    }
    /* An empty array of wide RC-bearing elements (stride 16, slot 1 RC) has
     * no inline slots: its first write grows a separate buffer and installs
     * pion_arr_drop, which releases the element. */
    {
        PionArray *w = (PionArray *)pion_arr_new(0, 16 | (2 << 8));
        assert(w->cap == 0 && w->data == NULL && test_arr_drop_fn(w) == NULL);
        void *ws = pion_str_from_cstr("wide-rc-element-xxxxxxxxxxxxxxx", 31);
        int64_t *slot = (int64_t *)pion_arr_push_flat_grow(w);
        assert(w->cap == 4 && !test_arr_inline(w) && (void *)test_arr_drop_fn(w) == gdrop);
        slot[0] = 7;
        slot[1] = (int64_t)(uintptr_t)ws; /* the array takes this reference */
        w->len = 1;
        pion_rc_inc(ws);
        assert((((PionHeader *)ws) - 1)->local_rc == 2u);
        pion_rc_dec(w);
        assert((((PionHeader *)ws) - 1)->local_rc == 1u);
        pion_rc_dec(ws);
    }
    /* `let xs = []; xs.push(x)`: one allocation, no grow; the second push
     * grows 1 -> 4 (not 2). */
    {
        PionArray *one = (PionArray *)pion_arr_new(0, 1);
        void *s1 = pion_str_from_cstr("only-one-element-xxxxxxxxxxxxxx", 31);
        pion_arr_push(one, (int64_t)(uintptr_t)s1);
        assert(one->len == 1 && one->cap == 1 && test_arr_inline(one));
        pion_arr_push(one, (int64_t)(uintptr_t)s1);
        assert(one->len == 2 && one->cap == 4 && !test_arr_inline(one));
        assert((((PionHeader *)s1) - 1)->local_rc == 3u);
        pion_rc_dec(one);
        assert((((PionHeader *)s1) - 1)->local_rc == 1u);
        pion_rc_dec(s1);
        PionArray *b8 = (PionArray *)pion_arr_new(0, 2);
        for (int64_t i = 0; i < 8; i++) pion_arr_push(b8, i + 1);
        assert(b8->cap == 8 && test_arr_inline(b8) && test_arr_drop_fn(b8) == NULL);
        pion_arr_push(b8, 9);
        assert(b8->cap == 16 && !test_arr_inline(b8) && (void *)test_arr_drop_fn(b8) == gdrop);
        for (int64_t i = 0; i < 9; i++) assert(pion_arr_get(b8, i) == i + 1);
        pion_rc_dec(b8);
    }

    /* 2. Empty arrays that grow get a separate buffer and pion_arr_drop. */
    {
        void *e = pion_arr_new(0, 0);
        for (int64_t i = 0; i < 1000; i++) pion_arr_push(e, i * 3);
        assert(!test_arr_inline(e) && (void *)test_arr_drop_fn(e) == gdrop);
        for (int64_t i = 0; i < 1000; i++) assert(pion_arr_get(e, i) == i * 3);
        pion_rc_dec(e);

        void *eo = pion_arr_new(0, 1);
        void *s = pion_str_from_cstr("empty-then-obj", 14);
        pion_arr_push(eo, (int64_t)(uintptr_t)s);
        assert((void *)test_arr_drop_fn(eo) == gdrop);
        assert((((PionHeader *)s) - 1)->local_rc == 2u);
        pion_rc_dec(eo);
        assert((((PionHeader *)s) - 1)->local_rc == 1u);
        pion_rc_dec(s);
    }

    /* 3. Inline boundary per stride across the 512/1024/1536/2048 B slab classes;
     * zeroed arrays (bit 30) start at len == cap. */
    static const int32_t strides[][2] = {{0, 8}, {2, 1}, {4, 4}, {16, 16}, {24, 24}, {32, 32}};
    static const int64_t byte_edges[] = {456, 512, 968, 1024, 1480, 1536, 1992};
    for (size_t si = 0; si < sizeof(strides) / sizeof(strides[0]); si++) {
        int32_t fl = strides[si][0];
        int64_t st = strides[si][1];
        for (size_t ei = 0; ei < sizeof(byte_edges) / sizeof(byte_edges[0]); ei++) {
            int64_t base = byte_edges[ei] / st;
            for (int64_t d = 0; d <= 1; d++) {
                int64_t cap = base + d;
                if (cap <= 0) continue;
                int inl = test_arr_fits_inline(cap * st);
                PionArray *a = (PionArray *)pion_arr_new(cap, fl);
                assert(a->cap == cap && a->len == 0);
                assert(test_arr_inline(a) == inl);
                assert(((uintptr_t)a->data & 7u) == 0);
                assert((test_arr_drop_fn(a) == NULL) == inl);
                pion_rc_dec(a);

                PionArray *z = (PionArray *)pion_arr_new(cap, fl | 0x40000000);
                assert(z->cap == cap && z->len == cap && test_arr_inline(z) == inl);
                for (int64_t b = 0; b < cap * st; b++) assert(((uint8_t *)z->data)[b] == 0);
                pion_rc_dec(z);
            }
        }
    }

    /* 4. Inline scalar arrays grow out of their inline buffer with every
     * element preserved (1/4/8-byte and flat 24-byte strides). */
    {
        void *a8 = pion_arr_new(4, 0);
        void *a1 = pion_arr_new(4, 2);
        void *a4 = pion_arr_new(4, 4);
        assert(test_arr_inline(a8) && test_arr_inline(a1) && test_arr_inline(a4));
        assert(test_arr_drop_fn(a8) == NULL && test_arr_drop_fn(a1) == NULL && test_arr_drop_fn(a4) == NULL);
        for (int64_t i = 0; i < 3000; i++) {
            pion_arr_push(a8, i * 7 - 5);
            pion_arr_push(a1, (i * 13) & 0xFF);
            pion_arr_push(a4, (i * 11) & 0x7FFFFFFF);
        }
        assert(!test_arr_inline(a8) && !test_arr_inline(a1) && !test_arr_inline(a4));
        assert((void *)test_arr_drop_fn(a8) == gdrop && (void *)test_arr_drop_fn(a1) == gdrop &&
               (void *)test_arr_drop_fn(a4) == gdrop);
        for (int64_t i = 0; i < 3000; i++) {
            assert(pion_arr_get(a8, i) == i * 7 - 5);
            assert(pion_arr_get(a1, i) == ((i * 13) & 0xFF));
            assert(pion_arr_get(a4, i) == ((i * 11) & 0x7FFFFFFF));
        }
        pion_rc_dec(a8);
        pion_rc_dec(a1);
        pion_rc_dec(a4);

        PionArray *f = (PionArray *)pion_arr_new(2, 24);
        assert(test_arr_inline(f) && test_arr_drop_fn(f) == NULL);
        for (int64_t i = 0; i < 40; i++) {
            if (f->len == f->cap) {
                assert(i >= 2); /* the first two fit inline */
                int64_t *g = (int64_t *)pion_arr_push_flat_grow(f);
                assert(g == f->data + 3 * f->len);
            }
            int64_t *slot = f->data + 3 * f->len;
            slot[0] = i;
            slot[1] = -i;
            slot[2] = i * i;
            f->len++;
        }
        assert(!test_arr_inline(f) && (void *)test_arr_drop_fn(f) == gdrop);
        for (int64_t i = 0; i < 40; i++) {
            int64_t *slot = f->data + 3 * i;
            assert(slot[0] == i && slot[1] == -i && slot[2] == i * i);
        }
        pion_rc_dec(f);

        /* extend / copy / self-extend across the inline boundary (130*8=1040 B inline, 260*8=2080 B separate) */
        void *src = pion_arr_new(130, 0);
        for (int64_t i = 0; i < 130; i++) pion_arr_push(src, i);
        assert(test_arr_inline(src));
        void *cp = pion_arr_copy(src);
        assert(test_arr_inline(cp) && pion_arr_len(cp) == 130);
        pion_arr_extend(cp, cp); /* 260 slots: leaves the inline buffer */
        assert(!test_arr_inline(cp) && pion_arr_len(cp) == 260);
        for (int64_t i = 0; i < 260; i++) assert(pion_arr_get(cp, i) == i % 130);
        pion_rc_dec(cp);
        pion_rc_dec(src);
    }

    /* 5. Inline object arrays keep pion_arr_drop: elements are released, the
     * inline bytes are freed only with the object, before and after growth. */
    {
        void *s = pion_str_from_cstr("inline-element-xxxxxxxxxxxxxxxx", 31);
        void *ao = pion_arr_new(4, 1);
        assert(test_arr_inline(ao) && (void *)test_arr_drop_fn(ao) == gdrop);
        for (int i = 0; i < 4; i++) pion_arr_push(ao, (int64_t)(uintptr_t)s);
        assert((((PionHeader *)s) - 1)->local_rc == 5u);
        pion_rc_dec(ao);
        assert((((PionHeader *)s) - 1)->local_rc == 1u);

        void *ag = pion_arr_new(2, 1);
        for (int i = 0; i < 260; i++) pion_arr_push(ag, (int64_t)(uintptr_t)s);
        assert(!test_arr_inline(ag) && (((PionHeader *)s) - 1)->local_rc == 261u);
        pion_arr_truncate(ag, 10);
        assert((((PionHeader *)s) - 1)->local_rc == 11u);
        pion_rc_dec(ag);
        assert((((PionHeader *)s) - 1)->local_rc == 1u);

        /* flat RC struct (stride 16, slot 1 holds RC) inline */
        PionArray *fo = (PionArray *)pion_arr_new(3, 16 | (2 << 8));
        assert(test_arr_inline(fo) && (void *)test_arr_drop_fn(fo) == gdrop);
        for (int64_t i = 0; i < 3; i++) {
            int64_t *slot = (int64_t *)((char *)fo->data + (size_t)fo->len * 16);
            slot[0] = i;
            pion_rc_inc(s);
            slot[1] = (int64_t)(uintptr_t)s;
            fo->len++;
        }
        assert((((PionHeader *)s) - 1)->local_rc == 4u);
        pion_rc_dec(fo);
        assert((((PionHeader *)s) - 1)->local_rc == 1u);
        pion_rc_dec(s);
    }

    /* 6. Freeze of empty and inline arrays (drop_fn NULL: no
     * children to visit) and of an inline object array (its elements freeze). */
    {
        void *fe = pion_arr_new(0, 1);
        pion_rc_freeze(fe);
        assert(pion_hdr_owner(fe) == 0);
        pion_rc_dec(fe);

        void *fi = pion_arr_new(8, 0);
        for (int64_t i = 0; i < 8; i++) pion_arr_push(fi, i);
        pion_rc_freeze(fi);
        assert(pion_hdr_owner(fi) == 0 && test_arr_inline(fi));
        void *fic = pion_arr_take_imm(fi); /* frozen: copy, never steal */
        assert(test_arr_inline(fic) && pion_arr_len(fic) == 8 && pion_arr_get(fic, 7) == 7);
        pion_rc_dec(fic);
        pion_rc_dec(fi);

        void *s = pion_str_from_cstr("freeze-me-please-xxxxxxxxxxxxxxx", 32);
        void *fo = pion_arr_new(2, 1);
        pion_arr_push(fo, (int64_t)(uintptr_t)s);
        pion_rc_dec(s);
        pion_rc_freeze(fo);
        assert(pion_hdr_owner(fo) == 0 && pion_hdr_owner(s) == 0);
        pion_rc_dec(fo);
    }
    printf("[PASS] arr_inline_storage (empty / inline / grown, drop_fn, take_imm, freeze)\n");
}

/* Mutex[Array[T]] across threads: an empty object array, an inline object
 * array and an inline scalar array live frozen in mutexes; workers push past
 * the inline capacity (pion_arr_reserve sets drop_fn under the lock) and pop
 * strings other workers created. TSan: no race on drop_fn or data; ASan/LSan:
 * no UAF of the inline bytes and no leaked separate buffer. */
typedef struct ArrInlEnv {
    void *mu_empty;
    void *mu_inl_obj;
    void *mu_inl_int;
} ArrInlEnv;

static void arr_inl_env_drop(void *p) {
    ArrInlEnv *e = (ArrInlEnv *)p;
    pion_rc_dec(e->mu_empty);
    pion_rc_dec(e->mu_inl_obj);
    pion_rc_dec(e->mu_inl_int);
}

static void arr_inl_worker(void *arg) {
    ArrInlEnv *e = (ArrInlEnv *)arg;
    for (int i = 0; i < 1500; i++) {
        void *s = pion_int_to_str(i);
        void *mus[2] = {e->mu_empty, e->mu_inl_obj};
        for (int k = 0; k < 2; k++) {
            void *arr = (void *)(uintptr_t)pion_mutex_lock(mus[k]);
            if ((i & 3) == 3 && pion_arr_len(arr) > 0) {
                pion_rc_dec((void *)(uintptr_t)pion_arr_pop(arr));
            } else {
                pion_arr_push(arr, (int64_t)(uintptr_t)s);
            }
            pion_mutex_unlock(mus[k]);
        }
        pion_rc_dec(s);
        void *ai = (void *)(uintptr_t)pion_mutex_lock(e->mu_inl_int);
        pion_arr_push(ai, i);
        pion_mutex_unlock(e->mu_inl_int);
    }
}

static void test_mt_arr_inline_mutex(void) {
    void *a_empty = pion_arr_new(0, 1);
    void *a_inl_obj = pion_arr_new(4, 1);
    void *a_inl_int = pion_arr_new(8, 0);
    assert(test_arr_inline(a_empty) && test_arr_drop_fn(a_inl_int) == NULL);
    ArrInlEnv *env = (ArrInlEnv *)pion_alloc((uint32_t)sizeof(ArrInlEnv), PION_TAG_STRUCT, arr_inl_env_drop);
    env->mu_empty = pion_mutex_new((int64_t)(uintptr_t)a_empty, 1);
    env->mu_inl_obj = pion_mutex_new((int64_t)(uintptr_t)a_inl_obj, 1);
    env->mu_inl_int = pion_mutex_new((int64_t)(uintptr_t)a_inl_int, 1);
    pion_rc_dec(a_empty);
    pion_rc_dec(a_inl_obj);
    pion_rc_dec(a_inl_int);
    void *sc = pion_scope_begin();
    for (int t = 0; t < 8; t++) pion_scope_spawn(sc, arr_inl_worker, env);
    pion_scope_end(sc);
    void *ai = (void *)(uintptr_t)pion_mutex_lock(env->mu_inl_int);
    assert(pion_arr_len(ai) == 8 * 1500 && !test_arr_inline(ai) && test_arr_drop_fn(ai) != NULL);
    int64_t sum = 0;
    for (int64_t i = 0; i < pion_arr_len(ai); i++) sum += pion_arr_get(ai, i);
    assert(sum == 8 * (1499 * 1500 / 2));
    pion_mutex_unlock(env->mu_inl_int);
    void *ae = (void *)(uintptr_t)pion_mutex_lock(env->mu_empty);
    assert(test_arr_drop_fn(ae) != NULL && pion_arr_len(ae) == 8 * (1500 - 2 * 375)); /* 1125 pushes, 375 pops per worker */
    pion_mutex_unlock(env->mu_empty);
    pion_rc_dec(env);
    printf("[PASS] mt_arr_inline_mutex (8 threads, empty / inline arrays grown under Mutex)\n");
}

static void test_mt_mutex_deep_containers(void) {
    void *arr0 = pion_arr_new(0, 1);
    void *a = pion_int_to_str(-1);
    void *b = pion_int_to_str(-2);
    pion_arr_push(arr0, (int64_t)(uintptr_t)a);
    pion_arr_push(arr0, (int64_t)(uintptr_t)b);
    void *map0 = pion_map_new(1);
    void *inner = pion_arr_new(0, 1);
    pion_arr_push(inner, (int64_t)(uintptr_t)a);
    PION_STATIC_STRING_DEF(kSeed, "seed");
    pion_map_set(map0, kSeed, (int64_t)(uintptr_t)inner);
    void *mu_arr = pion_mutex_new((int64_t)(uintptr_t)arr0, 1);
    void *mu_map = pion_mutex_new((int64_t)(uintptr_t)map0, 1);
    /* Recursive freeze reaches array elements and map -> array -> string. */
    assert(is_frozen_obj(arr0) && is_frozen_obj(a) && is_frozen_obj(b));
    assert(is_frozen_obj(map0) && is_frozen_obj(inner));
    pion_rc_dec(a);
    pion_rc_dec(b);
    pion_rc_dec(inner);
    pion_rc_dec(arr0);
    pion_rc_dec(map0);

    DeepEnv *env = (DeepEnv *)pion_alloc((uint32_t)sizeof(DeepEnv), PION_TAG_STRUCT, deep_env_drop);
    pion_rc_inc(mu_arr);
    pion_rc_inc(mu_map);
    env->mu_arr = mu_arr;
    env->mu_map = mu_map;
    void *sc = pion_scope_begin();
    for (int t = 0; t < 8; t++) {
        pion_scope_spawn(sc, deep_worker, env);
    }
    pion_scope_end(sc);

    void *arr = (void *)(uintptr_t)pion_mutex_lock(mu_arr);
    int64_t n = pion_arr_len(arr);
    for (int64_t i = 0; i < n; i++) {
        assert(is_frozen_obj((void *)(uintptr_t)pion_arr_get(arr, i)));
    }
    pion_mutex_unlock(mu_arr);
    /* Per worker: 2000 ops, 1/4 pops (when non-empty), 1/8 sets, rest pushes. */
    assert(n > 0 && n <= 2 + 8 * 2000);
    void *m = (void *)(uintptr_t)pion_mutex_lock(mu_map);
    int64_t total = 0;
    void *keys = pion_map_keys(m);
    for (int64_t i = 0; i < pion_arr_len(keys); i++) {
        void *bucket = (void *)(uintptr_t)pion_map_get(m, (void *)(uintptr_t)pion_arr_get(keys, i));
        assert(is_frozen_obj(bucket));
        total += pion_arr_len(bucket);
    }
    pion_rc_dec(keys);
    pion_mutex_unlock(mu_map);
    assert(total == 1 + 8 * 2000);
    pion_rc_dec(env);
    pion_rc_dec(mu_arr);
    pion_rc_dec(mu_map);
    printf("[PASS] mt_mutex_deep_containers (8 threads, Mutex[Array[String]] n=%" PRId64
           ", Mutex[Map[String, Array[String]]] total=%" PRId64 ")\n", n, total);
}

/* pion_rc_slot_set: the native RC field / boxed-cell store (adopt into a
 * frozen container, store, release the old value). */
static void test_rc_slot_set(void) {
    atomic_store(&g_drop_count, 0);
    /* 1) Unfrozen container: the old value is released (dropped at 0), the new
     *    value is moved in (its RC unchanged), nothing is frozen. */
    void *old = test_node_new(1, NULL);
    uint64_t *st = (uint64_t *)pion_box2(PION_TAG_STRUCT | (2u << 4), 7u, (uint64_t)(uintptr_t)old);
    void *nw = test_node_new(2, NULL);
    pion_rc_slot_set(st, 8, (uint64_t)(uintptr_t)nw);
    assert(atomic_load(&g_drop_count) == 1);
    assert(st[0] == 7u && st[1] == (uint64_t)(uintptr_t)nw);
    assert(TEST_HDR(nw)->local_rc == 1u && pion_hdr_owner(nw) != 0u && pion_hdr_owner(st) != 0u);
    /* 2) val == 0 releases the old value; an empty (0) slot releases nothing. */
    pion_rc_slot_set(st, 8, 0u);
    assert(st[1] == 0u && atomic_load(&g_drop_count) == 2);
    void *n3 = test_node_new(3, NULL);
    pion_rc_slot_set(st, 8, (uint64_t)(uintptr_t)n3);
    assert(st[1] == (uint64_t)(uintptr_t)n3 && atomic_load(&g_drop_count) == 2);
    /* Slot 0 of a box (offset 0, the boxed `mut` cell shape) and an immortal value. */
    uint64_t *cell = (uint64_t *)pion_box1(PION_TAG_STRUCT | (1u << 4), 0u);
    pion_rc_slot_set(cell, 0, (uint64_t)(uintptr_t)kImmortalHello);
    pion_rc_slot_set(cell, 0, 0u);
    assert(cell[0] == 0u);
    pion_rc_dec(cell);
    pion_rc_dec(st);
    assert(atomic_load(&g_drop_count) == 3);

    /* 3) Frozen container (owner_tid == 0): the stored value is deep-frozen,
     *    including the objects it owns, before it becomes reachable. */
    uint64_t *fc = (uint64_t *)pion_box2(PION_TAG_STRUCT | (2u << 4), 1u, 0u);
    pion_rc_freeze(fc);
    assert(pion_hdr_owner(fc) == 0u);
    void *leaf = test_node_new(4, NULL);
    uint64_t *val = (uint64_t *)pion_box1(PION_TAG_STRUCT | (1u << 4), (uint64_t)(uintptr_t)leaf);
    assert(pion_hdr_owner(val) != 0u && pion_hdr_owner(leaf) != 0u);
    pion_rc_slot_set(fc, 8, (uint64_t)(uintptr_t)val);
    assert(fc[1] == (uint64_t)(uintptr_t)val);
    assert(pion_hdr_owner(val) == 0u && (TEST_HDR(val)->flags & PION_FLAG_FROZEN));
    assert(pion_hdr_owner(leaf) == 0u && (TEST_HDR(leaf)->flags & PION_FLAG_FROZEN));
    /* Replacing a frozen old value releases it through the shared count. */
    void *leaf2 = test_node_new(5, NULL);
    pion_rc_slot_set(fc, 8, (uint64_t)(uintptr_t)leaf2);
    assert(pion_hdr_owner(leaf2) == 0u && atomic_load(&g_drop_count) == 4);
    pion_rc_dec(fc);
    assert(atomic_load(&g_drop_count) == 5);
    printf("[PASS] rc_slot_set\n");
}

typedef struct {
    void *mu;
} SlotSetMtEnv;

static void slot_set_mt_env_drop(void *p) {
    SlotSetMtEnv *e = (SlotSetMtEnv *)p;
    if (e->mu) pion_rc_dec(e->mu);
}

static void slot_set_mt_worker(void *arg) {
    SlotSetMtEnv *e = (SlotSetMtEnv *)arg;
    for (int i = 0; i < 2000; i++) {
        /* A fresh value owned by this thread, stored into the struct a Mutex
         * shares (frozen): it is adopted, and the old value, created and
         * frozen by any thread, is released here. */
        void *s = pion_int_to_str(i);
        uint64_t *st = (uint64_t *)(uintptr_t)pion_mutex_lock(e->mu);
        pion_rc_slot_set(st, 8, (uint64_t)(uintptr_t)s);
        assert(is_frozen_obj(s));
        pion_mutex_unlock(e->mu);
    }
}

/* MT: 8 threads store thread-owned strings into a Mutex-shared struct. */
static void test_mt_rc_slot_set(void) {
    void *s0 = pion_int_to_str(-1);
    uint64_t *st = (uint64_t *)pion_box2(PION_TAG_STRUCT | (2u << 4), 9u, (uint64_t)(uintptr_t)s0);
    void *mu = pion_mutex_new((int64_t)(uintptr_t)st, 1);
    assert(is_frozen_obj(st) && is_frozen_obj(s0));
    pion_rc_dec(st);
    SlotSetMtEnv *env = (SlotSetMtEnv *)pion_alloc((uint32_t)sizeof(SlotSetMtEnv), PION_TAG_STRUCT,
                                                   slot_set_mt_env_drop);
    pion_rc_inc(mu);
    env->mu = mu;
    void *sc = pion_scope_begin();
    for (int t = 0; t < 8; t++) {
        pion_scope_spawn(sc, slot_set_mt_worker, env);
    }
    pion_scope_end(sc);
    pion_rc_dec(env);
    uint64_t *cur = (uint64_t *)(uintptr_t)pion_mutex_lock(mu);
    void *last = (void *)(uintptr_t)cur[1];
    assert(cur[0] == 9u && is_frozen_obj(last) && pion_str_len(last) >= 1);
    pion_mutex_unlock(mu);
    pion_rc_dec(mu);
    printf("[PASS] mt_rc_slot_set (8 threads x 2000 stores)\n");
}

typedef struct {
    void *mu;
    int role; /* 0 = unlocked set, 1 = lock+read+unlock, 2 = lock+set+unlock */
    _Atomic int64_t reads_ok;
} MutexSetRaceEnv;

static void mutex_set_race_drop(void *p) {
    MutexSetRaceEnv *e = (MutexSetRaceEnv *)p;
    if (e->mu) pion_rc_dec(e->mu);
}

static void mutex_set_race_worker(void *arg) {
    MutexSetRaceEnv *e = (MutexSetRaceEnv *)arg;
    PION_STATIC_STRING_DEF(kPref, "mx_race_val_");
    for (int i = 0; i < 4000; i++) {
        if (e->role == 0) {
            /* Standalone unlocked pion_mutex_set: MUST acquire mu internally so
             * concurrent readers holding mu never observe a freed old string. */
            void *num = pion_int_to_str(i);
            void *s = pion_str_concat(kPref, num);
            pion_rc_dec(num);
            pion_mutex_set(e->mu, (int64_t)(uintptr_t)s);
            pion_rc_dec(s);
        } else if (e->role == 1) {
            /* Reader borrowing m->val directly under the lock (no extra RC inc,
             * mirroring inlined Mutex::with_lock). */
            void *s = (void *)(uintptr_t)pion_mutex_lock(e->mu);
            int64_t len = pion_str_len(s);
            int32_t b0 = pion_str_byte_at(s, 0);
            assert(len >= 12 && b0 == 'm');
            pion_mutex_unlock(e->mu);
            atomic_fetch_add_explicit(&e->reads_ok, 1, memory_order_relaxed);
        } else {
            /* In-lock pion_mutex_set: MUST NOT deadlock and MUST keep lock owned
             * until pion_mutex_unlock. */
            void *num = pion_int_to_str(100000 + i);
            void *s = pion_str_concat(kPref, num);
            pion_rc_dec(num);
            void *cur = (void *)(uintptr_t)pion_mutex_lock(e->mu);
            assert(pion_str_len(cur) >= 12);
            pion_mutex_set(e->mu, (int64_t)(uintptr_t)s);
            pion_mutex_unlock(e->mu);
            pion_rc_dec(s);
        }
    }
}

static void test_mt_mutex_set_owner_safety(void) {
    PION_STATIC_STRING_DEF(kInit, "mx_race_val_init");
    void *mu = pion_mutex_new((int64_t)(uintptr_t)kInit, 1);
    /* Single-threaded standalone set (before MT) + in-lock set */
    void *s0 = pion_str_from_cstr("mx_race_val_0", 13);
    pion_mutex_set(mu, (int64_t)(uintptr_t)s0);
    pion_rc_dec(s0);
    void *got0 = (void *)(uintptr_t)pion_mutex_lock(mu);
    assert(pion_str_len(got0) == 13);
    void *s1 = pion_str_from_cstr("mx_race_val_1", 13);
    pion_mutex_set(mu, (int64_t)(uintptr_t)s1);
    pion_rc_dec(s1);
    pion_mutex_unlock(mu);

    MutexSetRaceEnv *envs[6];
    void *sc = pion_scope_begin();
    for (int t = 0; t < 6; t++) {
        envs[t] = (MutexSetRaceEnv *)pion_alloc(
            (uint32_t)sizeof(MutexSetRaceEnv), PION_TAG_STRUCT, mutex_set_race_drop);
        pion_rc_inc(mu);
        envs[t]->mu = mu;
        envs[t]->role = t % 3;
        atomic_store_explicit(&envs[t]->reads_ok, 0, memory_order_relaxed);
        pion_scope_spawn(sc, mutex_set_race_worker, envs[t]);
    }
    pion_scope_end(sc);
    int64_t reads = 0;
    for (int t = 0; t < 6; t++) {
        reads += atomic_load_explicit(&envs[t]->reads_ok, memory_order_relaxed);
        pion_rc_dec(envs[t]);
    }
    assert(reads == 8000);
    void *fin = (void *)(uintptr_t)pion_mutex_lock(mu);
    assert(pion_str_len(fin) >= 12);
    pion_mutex_unlock(mu);
    pion_rc_dec(mu);
    printf("[PASS] mt_mutex_set_owner_safety (6 threads x 4000 ops, reads=%" PRId64 ")\n", reads);
}

static void test_str_to_double(void) {
    int32_t ok = 7;
    PION_STATIC_STRING_DEF(kD1, "3.25");
    PION_STATIC_STRING_DEF(kD2, "-1e3");
    PION_STATIC_STRING_DEF(kD3, "+.5");
    PION_STATIC_STRING_DEF(kD4, "0.0");
    PION_STATIC_STRING_DEF(kD5, "-0.0");
    PION_STATIC_STRING_DEF(kD6, "1.7976931348623157e+308");
    PION_STATIC_STRING_DEF(kD7, "5e-324");
    PION_STATIC_STRING_DEF(kD8, "2.2250738585072014e-308");
    PION_STATIC_STRING_DEF(kD9, "9007199254740992.5"); /* exact halfway: rounds to even 9007199254740992 */
    PION_STATIC_STRING_DEF(kD10, "9007199254740993.0"); /* exact halfway: rounds to even 9007199254740992 */
    PION_STATIC_STRING_DEF(kD11, "1.2345678901234567890123456789e10"); /* >19 digits fallback */
    PION_STATIC_STRING_DEF(kD12, "1e400"); /* overflow -> +inf, ok=1 */
    PION_STATIC_STRING_DEF(kD13, "1e-400"); /* underflow -> +0.0, ok=1 */
    PION_STATIC_STRING_DEF(kBad1, "");
    PION_STATIC_STRING_DEF(kBad2, " 1.0");
    PION_STATIC_STRING_DEF(kBad3, "1.5x");
    PION_STATIC_STRING_DEF(kBad4, "-inf");
    PION_STATIC_STRING_DEF(kBad5, "nan");
    PION_STATIC_STRING_DEF(kBad6, "0x1p0");
    PION_STATIC_STRING_DEF(kBad7, "1.0 ");
    PION_STATIC_STRING_DEF(kBad8, ".");
    PION_STATIC_STRING_DEF(kBad9, "1e");
    PION_STATIC_STRING_DEF(kBad10, "1e+");
    assert(pion_str_to_double(kD1, &ok) == 3.25 && ok == 1);
    assert(pion_str_to_double(kD2, &ok) == -1000.0 && ok == 1);
    assert(pion_str_to_double(kD3, &ok) == 0.5 && ok == 1);
    assert(pion_str_to_double(kD4, &ok) == 0.0 && ok == 1);
    {
        double nz = pion_str_to_double(kD5, &ok);
        uint64_t nzb = 0;
        memcpy(&nzb, &nz, 8);
        assert(ok == 1 && nzb == 0x8000000000000000ULL);
    }
    assert(pion_str_to_double(kD6, &ok) == 1.7976931348623157e+308 && ok == 1);
    assert(pion_str_to_double(kD7, &ok) == 5e-324 && ok == 1);
    assert(pion_str_to_double(kD8, &ok) == 2.2250738585072014e-308 && ok == 1);
    assert(pion_str_to_double(kD9, &ok) == strtod("9007199254740992.5", NULL) && ok == 1);
    assert(pion_str_to_double(kD10, &ok) == strtod("9007199254740993.0", NULL) && ok == 1);
    assert(pion_str_to_double(kD11, &ok) == strtod("1.2345678901234567890123456789e10", NULL) && ok == 1);
    assert(isinf(pion_str_to_double(kD12, &ok)) && ok == 1);
    assert(pion_str_to_double(kD13, &ok) == 0.0 && ok == 1);
    void *bads[] = { kBad1, kBad2, kBad3, kBad4, kBad5, kBad6, kBad7, kBad8, kBad9, kBad10 };
    for (int i = 0; i < 10; i++) {
        ok = 7;
        assert(pion_str_to_double(bads[i], &ok) == 0.0 && ok == 0);
    }

    /* Slice parsing */
    PION_STATIC_STRING_DEF(kSliceSrc, "xx-123.456e-7yy");
    assert(pion_str_slice_to_double(kSliceSrc, 2, 13, &ok) == -123.456e-7 && ok == 1);
    assert(pion_str_slice_to_double(kSliceSrc, 0, 13, &ok) == 0.0 && ok == 0);
    assert(pion_str_slice_to_double(kSliceSrc, 2, 2, &ok) == 0.0 && ok == 0);

    /* Long literal (>128 B heap fallback via PION_RT_MALLOC/FREE) and huge exponent */
    {
        char long_buf[260];
        long_buf[0] = '3';
        long_buf[1] = '.';
        for (int i = 2; i < 200; i++) long_buf[i] = '1';
        memcpy(long_buf + 200, "e+0", 4);
        void *ls = pion_str_from_cstr(long_buf, 203);
        double lv = pion_str_to_double(ls, &ok);
        assert(ok == 1 && lv == strtod(long_buf, NULL));
        pion_rc_dec(ls);

        PION_STATIC_STRING_DEF(kHugeExpPos, "1e100000000");
        PION_STATIC_STRING_DEF(kHugeExpNeg, "1e-100000000");
        assert(isinf(pion_str_to_double(kHugeExpPos, &ok)) && ok == 1);
        assert(pion_str_to_double(kHugeExpNeg, &ok) == 0.0 && ok == 1);
    }

    /* E185: pion_parse_double_span edge cases (leading zeros, 18/19/20 digits,
     * trailing dot, long fractional zeros, invalid trailing chars). */
    {
        const char *exact_cases[] = {
            "0", "-0", "-0.0", ".5", "5.", "0.", "-0.",
            "00000000000000000000123",
            "-00000000000000000000123.5",
            "00000000000000000000.00000000000000000000",
            "-00000000000000000000.00000000000000000000",
            "0.0000000000000000000000000001",
            "999999999999999999",
            "9999999999999999999",
            "10000000000000000000",
            "12345678901234567895",
            "18446744073709551616",
            "99999999999999999999",
            "1234567890123456789.5",
            "123456789012345678.95",
            "0.9999999999999999999",
            "0.12345678901234567895",
            "1234567890123456789000000",
            "1234567890123456789000001",
            "137000.00100000002",
        };
        for (size_t i = 0; i < sizeof(exact_cases) / sizeof(exact_cases[0]); i++) {
            void *s = pion_str_from_cstr(exact_cases[i], -1);
            ok = 7;
            double got = pion_str_to_double(s, &ok);
            double want = strtod(exact_cases[i], NULL);
            uint64_t gb = 0, wb = 0;
            memcpy(&gb, &got, 8);
            memcpy(&wb, &want, 8);
            assert(ok == 1 && gb == wb);
            pion_rc_dec(s);
        }

        /* Long all-zero fraction & tiny exponent strtod fallback */
        char zfrac[320];
        zfrac[0] = '0';
        zfrac[1] = '.';
        memset(zfrac + 2, '0', 250);
        zfrac[252] = '\0';
        void *sz = pion_str_from_cstr(zfrac, 252);
        ok = 7;
        double dz = pion_str_to_double(sz, &ok);
        uint64_t dzb = 0;
        memcpy(&dzb, &dz, 8);
        assert(ok == 1 && dzb == 0ULL);
        pion_rc_dec(sz);

        memcpy(zfrac + 252, "1e-60", 6);
        void *szt = pion_str_from_cstr(zfrac, 257);
        ok = 7;
        double dzt = pion_str_to_double(szt, &ok);
        double wzt = strtod(zfrac, NULL);
        uint64_t dztb = 0, wztb = 0;
        memcpy(&dztb, &dzt, 8);
        memcpy(&wztb, &wzt, 8);
        assert(ok == 1 && dztb == wztb);
        pion_rc_dec(szt);

        const char *extra_bads[] = { "+", "-", "+.", "-.", "1..2", "123a", "1.2e3x", "1e-" };
        for (size_t i = 0; i < sizeof(extra_bads) / sizeof(extra_bads[0]); i++) {
            void *s = pion_str_from_cstr(extra_bads[i], -1);
            ok = 7;
            assert(pion_str_to_double(s, &ok) == 0.0 && ok == 0);
            pion_rc_dec(s);
        }
    }

    /* Formatting special values & boundary values */
    /* Exercise every pair of 1..8 integer and fractional digits, both signs. */
#define SIGNED_CASE(x) { x, #x }, { -x, "-" #x }
#define FRACTIONS(i) SIGNED_CASE(i ## .1), SIGNED_CASE(i ## .12), SIGNED_CASE(i ## .123), SIGNED_CASE(i ## .1234), \
                     SIGNED_CASE(i ## .12345), SIGNED_CASE(i ## .123456), SIGNED_CASE(i ## .1234567), SIGNED_CASE(i ## .12345678)
    struct { double v; const char *want; } fmt_cases[] = {
        FRACTIONS(1), FRACTIONS(12), FRACTIONS(123), FRACTIONS(1234),
        FRACTIONS(12345), FRACTIONS(123456), FRACTIONS(1234567), FRACTIONS(12345678),
        SIGNED_CASE(1.5), SIGNED_CASE(99999999.5),
        SIGNED_CASE(123456789.1), SIGNED_CASE(1.123456789), SIGNED_CASE(0.5),
#undef FRACTIONS
#undef SIGNED_CASE
        { 1e-10, "1e-10" },
        { 0.0, "0" },
        { -0.0, "-0" },
        { 1.0, "1" },
        { 10.0, "10" },
        { 100.0, "100" },
        { 1000.0, "1000" },
        { 1e10, "10000000000" },
        { 1e14, "100000000000000" },
        { INFINITY, "inf" },
        { -INFINITY, "-inf" },
        { 0.1, "0.1" },
        { 0.30000000000000004, "0.30000000000000004" },
        { 137000.00100000002, "137000.00100000002" },
        { 1e-5, "0.00001" },
        { -1.25e-5, "-0.0000125" },
        { -1.25e-6, "-1.25e-6" },
        { 1.25e15, "1250000000000000" },
        { 1.25e16, "1.25e+16" },
        { 1e-6, "1e-6" },
        { 1e-7, "1e-7" },
        { 1e-20, "1e-20" },
        { 1e15, "1000000000000000" },
        { 1e16, "1e+16" },
        { 1e17, "1e+17" },
        { 1e20, "1e+20" },
        { 1e22, "1e+22" },
        { 1e100, "1e+100" },
        { 9007199254740992.0, "9007199254740992" },
        { 18014398509481984.0, "1.8014398509481984e+16" },
        { 5e-324, "5e-324" },
        { 2.2250738585072014e-308, "2.2250738585072014e-308" },
        { NAN, "nan" },
        { -0.000012345678901234567, "-0.000012345678901234568" },
        { -1.2345678901234567e-308, "-1.2345678901234567e-308" },
        { -1.7976931348623157e+308, "-1.7976931348623157e+308" },
        { 1.7976931348623157e+308, "1.7976931348623157e+308" },
    };
    void *sb = pion_strbuf_new(64);
    for (size_t i = 0; i < sizeof(fmt_cases) / sizeof(fmt_cases[0]); i++) {
        void *s = pion_double_to_str(fmt_cases[i].v);
        int64_t len = (int64_t)strlen(fmt_cases[i].want);
        assert(pion_str_len(s) == len);
        assert(strcmp(((PionString *)s)->data, fmt_cases[i].want) == 0);
        pion_rc_dec(s);
        pion_strbuf_reset(sb);
        ((PionStrBuf *)sb)->data[len] = '!';
        pion_strbuf_push_double(sb, fmt_cases[i].v);
        assert(((PionStrBuf *)sb)->len == len);
        assert(((PionStrBuf *)sb)->data[len] == '\0');
        void *s2 = pion_strbuf_to_str(sb);
        assert(strcmp(((PionString *)s2)->data, fmt_cases[i].want) == 0);
        pion_rc_dec(s2);
    }
#if defined(__SIZEOF_INT128__)
    /* Exercise quotient boundaries, including s values outside the range
     * reachable from a binary64 significand. */
    const uint64_t cases[] = {10, 19, 20, 99999999999999999ULL, UINT64_MAX};
    for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); i++) {
        uint64_t s = cases[i];
        assert((uint64_t)(((__uint128_t)s * 0xcccccccccccccccdULL) >> 67) == s / 10);
    }
#endif
    pion_rc_dec(sb);

    /* 100,000 pseudo-random finite IEEE-754 bit patterns: exact bit round-trip
     * through both strtod(fmt(d)) and pion_str_to_double(fmt(d)). */
    uint64_t rng = 0x9e3779b97f4a7c15ULL;
    for (int i = 0; i < 100000; i++) {
        rng ^= rng >> 12;
        rng ^= rng << 25;
        rng ^= rng >> 27;
        uint64_t bits = rng * 0x2545f4914f6cdd1dULL;
        if (((bits >> 52) & 0x7ffu) == 0x7ffu) bits ^= (1ULL << 52);
        double d = 0.0;
        memcpy(&d, &bits, 8);
        void *s = pion_double_to_str(d);
        const char *cs = ((PionString *)s)->data;
        double rt_libc = strtod(cs, NULL);
        uint64_t rt_libc_bits = 0;
        memcpy(&rt_libc_bits, &rt_libc, 8);
        assert(rt_libc_bits == bits);
        double rt_pion = pion_str_to_double(s, &ok);
        uint64_t rt_pion_bits = 0;
        memcpy(&rt_pion_bits, &rt_pion, 8);
        assert(ok == 1 && rt_pion_bits == bits);
        pion_rc_dec(s);
    }
    printf("[PASS] str_to_double (specials, slices, 100k random bit round-trip)\n");
}

static void nested_leaf(void *arg) {
    pion_atomic_fetch_add(arg, 1);
}

static void nested_mid(void *arg) {
    void *inner = pion_scope_begin();
    for (int i = 0; i < 2; i++) {
        pion_scope_spawn(inner, nested_leaf, arg);
    }
    pion_scope_end(inner);
}

typedef struct ParentScopeEnv {
    void *parent_scope;
    void *atom;
} ParentScopeEnv;

static void parent_scope_env_drop(void *p) {
    ParentScopeEnv *e = (ParentScopeEnv *)p;
    pion_rc_dec(e->parent_scope);
    pion_rc_dec(e->atom);
}

static void child_spawning_into_parent(void *arg) {
    ParentScopeEnv *e = (ParentScopeEnv *)arg;
    for (int i = 0; i < 3; i++) {
        pion_scope_spawn(e->parent_scope, nested_leaf, e->atom);
    }
}

static void test_mt_nested_scope(void) {
    void *atom = pion_atomic_new(0);
    void *outer = pion_scope_begin();
    for (int i = 0; i < 4; i++) {
        pion_scope_spawn(outer, nested_mid, atom);
    }
    pion_scope_end(outer);
    assert(pion_atomic_load(atom) == 8);

    /* Child threads capturing parent scope & spawning into it concurrently */
    void *shared_scope = pion_scope_begin();
    ParentScopeEnv *penv = (ParentScopeEnv *)pion_alloc(
        (uint32_t)sizeof(ParentScopeEnv), PION_TAG_STRUCT, parent_scope_env_drop);
    pion_rc_inc(shared_scope);
    pion_rc_inc(atom);
    penv->parent_scope = shared_scope;
    penv->atom = atom;
    for (int i = 0; i < 4; i++) {
        pion_scope_spawn(shared_scope, child_spawning_into_parent, penv);
    }
    pion_rc_dec(penv);
    pion_scope_end(shared_scope);
    assert(pion_atomic_load(atom) == 8 + 4 * 3);

    pion_rc_dec(atom);
    printf("[PASS] mt_nested_scope (4x2 nested + 4x3 parent-scope spawn)\n");
}

/* A 3 MiB stack frame, every page written then read back: needs spawn
 * threads' 8 MiB stacks (macOS secondary pthreads default to 512 KiB and
 * would hit the guard page with SIGBUS). */
#if defined(__GNUC__) || defined(__clang__)
__attribute__((noinline))
#endif
static int64_t deep_stack_frame(int64_t seed) {
    volatile unsigned char buf[3u * 1024u * 1024u];
    for (size_t i = 0; i < sizeof(buf); i += 4096) buf[i] = (unsigned char)(seed + (int64_t)(i >> 12));
    buf[sizeof(buf) - 1] = (unsigned char)seed;
    int64_t sum = 0;
    for (size_t i = 0; i < sizeof(buf); i += 4096) sum += buf[i];
    return sum + buf[sizeof(buf) - 1];
}

static void deep_stack_worker(void *arg) {
    pion_atomic_fetch_add(arg, deep_stack_frame(7));
}

static void test_mt_spawn_stack_8mib(void) {
    int64_t want = 0;
    for (size_t i = 0; i < 3u * 1024u * 1024u; i += 4096) want += (unsigned char)(7 + (int64_t)(i >> 12));
    want += 7;
    void *atom = pion_atomic_new(0);
    void *sc = pion_scope_begin();
    for (int i = 0; i < 4; i++) pion_scope_spawn(sc, deep_stack_worker, atom);
    pion_scope_end(sc);
    assert(pion_atomic_load(atom) == 4 * want);
    pion_rc_dec(atom);
    printf("[PASS] mt_spawn_stack_8mib (4 spawn threads x 3 MiB stack frame)\n");
}

typedef struct SlabStressEnv {
    void *ch;
    int64_t count;
    int64_t tid_idx;
} SlabStressEnv;

static void slab_stress_env_drop(void *p) {
    SlabStressEnv *e = (SlabStressEnv *)p;
    pion_rc_dec(e->ch);
}

static void slab_obj_drop(void *payload) {
    (void)payload;
    atomic_fetch_add_explicit(&g_drop_count, 1, memory_order_relaxed);
}

static void slab_producer_worker(void *arg) {
    SlabStressEnv *e = (SlabStressEnv *)arg;
    /* Mix all 7 slab size classes (payload 0..224) + large (>224) */
    const uint32_t sizes[8] = { 8u, 16u, 32u, 64u, 96u, 160u, 224u, 512u };
    for (int64_t i = 0; i < e->count; i++) {
        /* Local alloc/free burst */
        uint32_t lsz = sizes[(size_t)(i + e->tid_idx) & 7u];
        int64_t *loc = (int64_t *)pion_alloc(lsz, PION_TAG_STRUCT, slab_obj_drop);
        assert(loc[0] == 0); /* Verify zero-initialization */
        loc[0] = i + 1;
        pion_rc_dec(loc);

        /* Cross-thread alloc -> freeze -> send -> remote free */
        uint32_t rsz = sizes[(size_t)i & 7u];
        int64_t *rem = (int64_t *)pion_alloc(rsz, PION_TAG_STRUCT, slab_obj_drop);
        assert(rem[0] == 0);
        rem[0] = (e->tid_idx << 32) | i;
        assert(pion_chan_send(e->ch, (int64_t)(uintptr_t)rem) == 1);
        pion_rc_dec(rem);
    }
}

static void slab_consumer_worker(void *arg) {
    SlabStressEnv *e = (SlabStressEnv *)arg;
    int64_t val = 0;
    while (pion_chan_recv(e->ch, &val)) {
        int64_t *obj = (int64_t *)(uintptr_t)val;
        assert(obj[0] >= 0);
        /* Also allocate locally to trigger draining g_slab_remote */
        int64_t *tmp = (int64_t *)pion_alloc(32u, PION_TAG_STRUCT, slab_obj_drop);
        assert(tmp[0] == 0);
        tmp[0] = obj[0];
        pion_rc_dec(tmp);
        pion_rc_dec(obj);
    }
}

static void test_mt_slab_stress(void) {
    atomic_store(&g_drop_count, 0);
    const int n_prod = 4;
    const int n_cons = 4;
    const int64_t per_prod = 5000;

    void *ch = pion_chan_new(128, 1);

    void *cons_scope = pion_scope_begin();
    for (int i = 0; i < n_cons; i++) {
        SlabStressEnv *e = (SlabStressEnv *)pion_alloc((uint32_t)sizeof(SlabStressEnv),
                                                     PION_TAG_STRUCT, slab_stress_env_drop);
        pion_rc_inc(ch);
        e->ch = ch;
        e->count = per_prod;
        e->tid_idx = i;
        pion_scope_spawn(cons_scope, slab_consumer_worker, e);
        pion_rc_dec(e);
    }

    void *prod_scope = pion_scope_begin();
    for (int i = 0; i < n_prod; i++) {
        SlabStressEnv *e = (SlabStressEnv *)pion_alloc((uint32_t)sizeof(SlabStressEnv),
                                                     PION_TAG_STRUCT, slab_stress_env_drop);
        pion_rc_inc(ch);
        e->ch = ch;
        e->count = per_prod;
        e->tid_idx = i;
        pion_scope_spawn(prod_scope, slab_producer_worker, e);
        pion_rc_dec(e);
    }

    pion_scope_end(prod_scope);
    pion_chan_close(ch);
    pion_scope_end(cons_scope);
    pion_rc_dec(ch);

    /* Expected drops: per producer: 1 local + 1 remote; per remote: 1 consumer local = 3 * n_prod * per_prod */
    int64_t expected_drops = 3LL * n_prod * per_prod;
    assert(atomic_load(&g_drop_count) == expected_drops);
    printf("[PASS] mt_slab_stress (8 threads, %" PRId64 " slab/large alloc+free, 0 leaks)\n", expected_drops);
}

static void med_frozen_env_drop(void *p) {
    void **env = (void **)p;
    pion_rc_dec(*env);
}

static void med_frozen_worker(void *env) {
    void *ch = *(void **)env;
    int64_t v = 0;
    while (pion_chan_recv(ch, &v)) {
        void *obj = (void *)(uintptr_t)v;
        /* Verify payload integrity across threads before freeing */
        uint8_t *bytes = (uint8_t *)obj;
        assert(bytes[0] == 0x5A);
        pion_rc_dec(obj);
    }
}

static void test_med_cache_and_mt_frozen(void) {
    /* 1. Single-thread medium-block object cache (4K / 8K / 16K / 32K / 64K) */
    const uint32_t tiers[] = { 3000u, 7000u, 15000u, 30000u, 60000u };
    const size_t n_tiers = sizeof(tiers) / sizeof(tiers[0]);
    for (size_t t = 0; t < n_tiers; t++) {
        uint32_t psz = tiers[t];
        /* Allocate > tier cap (16 for 4K..32K, 4 for 64K) to exercise hit + overflow free() */
        int cnt = (t < 4) ? 20 : 8;
        void *ptrs[20];
        for (int i = 0; i < cnt; i++) {
            ptrs[i] = pion_alloc_uninit(psz, PION_TAG_STRUCT, NULL);
            memset(ptrs[i], (int)(0xA0 + i), psz);
        }
        for (int i = 0; i < cnt; i++) {
            assert(((uint8_t *)ptrs[i])[0] == (uint8_t)(0xA0 + i));
            assert(((uint8_t *)ptrs[i])[psz - 1] == (uint8_t)(0xA0 + i));
            pion_rc_dec(ptrs[i]);
        }
        /* Repeated alloc/free should hit TLS cache without corruption */
        for (int r = 0; r < 64; r++) {
            void *p = pion_alloc_uninit(psz, PION_TAG_STRUCT, NULL);
            ((uint8_t *)p)[0] = (uint8_t)r;
            ((uint8_t *)p)[psz - 1] = (uint8_t)(r ^ 0xFF);
            assert(((uint8_t *)p)[0] == (uint8_t)r);
            assert(((uint8_t *)p)[psz - 1] == (uint8_t)(r ^ 0xFF));
            pion_rc_dec(p);
        }
    }

    /* 2. Single-thread burst allocation of 10,000 new 48B objects spanning multiple 256 KB chunks */
    {
        const int burst_n = 10000;
        void **burst = (void **)malloc((size_t)burst_n * sizeof(void *));
        assert(burst != NULL);
        for (int i = 0; i < burst_n; i++) {
            int64_t *obj = (int64_t *)pion_alloc_uninit(48u, PION_TAG_STRUCT, NULL);
            obj[0] = (int64_t)i;
            obj[5] = (int64_t)(i * 7 + 13);
            burst[i] = obj;
        }
        for (int i = 0; i < burst_n; i++) {
            int64_t *obj = (int64_t *)burst[i];
            assert(obj[0] == (int64_t)i);
            assert(obj[5] == (int64_t)(i * 7 + 13));
            pion_rc_dec(obj);
        }
        free(burst);
    }

    /* 3. Array and Map growth across 1K -> 2K -> 4K -> 8K -> 16K -> 32K -> 64K boundaries */
    for (int rep = 0; rep < 12; rep++) {
        void *arr = pion_arr_new(0, 0);
        for (int64_t i = 0; i < 9000; i++) {
            pion_arr_push(arr, i * 3 + rep);
        }
        assert(pion_arr_len(arr) == 9000);
        assert(pion_arr_get(arr, 0) == rep);
        assert(pion_arr_get(arr, 8999) == 8999 * 3 + rep);
        pion_rc_dec(arr);

        void *mp = pion_map_new_int(0);
        for (int64_t i = 0; i < 2100; i++) {
            pion_map_set(mp, (void *)(uintptr_t)(i + 1), i * 7 + rep);
        }
        assert(pion_map_len(mp) == 2100);
        assert(pion_map_get(mp, (void *)(uintptr_t)2100) == 2099 * 7 + rep);
        pion_rc_dec(mp);
    }

    /* 4. Cross-thread frozen medium-block release across all 6 tiers (TSan/ASan stress) */
    void *ch = pion_chan_new(32, 1);
    void *sc = pion_scope_begin();
    for (int w = 0; w < 4; w++) {
        void **env = (void **)pion_alloc((uint32_t)sizeof(void *), PION_TAG_STRUCT, med_frozen_env_drop);
        pion_rc_inc(ch);
        *env = ch;
        pion_scope_spawn(sc, med_frozen_worker, env);
        pion_rc_dec(env);
    }
    for (int i = 0; i < 120; i++) {
        uint32_t psz = tiers[i % n_tiers];
        void *obj = pion_alloc_uninit(psz, PION_TAG_STRUCT, NULL);
        ((uint8_t *)obj)[0] = 0x5A;
        ((uint8_t *)obj)[psz - 1] = (uint8_t)i;
        pion_chan_send(ch, (int64_t)(uintptr_t)obj);
        pion_rc_dec(obj);
    }
    pion_chan_close(ch);
    pion_scope_end(sc);
    pion_rc_dec(ch);
    printf("[PASS] med_cache_and_mt_frozen (4K..64K 5-tier TLS cache + 10k burst + Array/Map + MT frozen)\n");
}

static void record_unique_chunk(uintptr_t *seen, int *count, int cap, void *p) {
    uintptr_t page = (uintptr_t)p >> 18;
    for (int i = 0; i < *count; i++) {
        if (seen[i] == page) return;
    }
    if (*count < cap) {
        seen[(*count)++] = page;
    }
}

typedef struct MtMixedSlabRes {
    int obj_warm;
    int obj_c;
    int arr_warm;
    int arr_c;
} MtMixedSlabRes;

static void mt_mixed_slab_worker(void *arg) {
    MtMixedSlabRes *res = *(MtMixedSlabRes **)arg;
    uintptr_t obj_chunks[256];
    uintptr_t arr_chunks[256];
    int obj_c = 0, arr_c = 0;
    int obj_warm = 0, arr_warm = 0;

    /* Run on a fresh worker TLS slab: allocate 32 frozen objects of class A
     * (512B total) + 32 of class B (1024B total) + 32 raw array buffers
     * (1024B backing) per batch, then drop them to g_slab_remote[cls].
     * Also keep 1 fresh small 64B slot alive per batch (mimicking mixed
     * lifetimes so chunk_cur keeps advancing if remote lists are skipped).
     * After warmup (batch 7), remote-before-bump adds 0 chunks across the next
     * 56 batches, whereas bump-before-remote leaks >10 distinct 256 KiB chunks. */
    void *pins[64];
    for (int batch = 0; batch < 64; batch++) {
        void *objs_a[32];
        void *objs_b[32];
        void *arrs[32];
        pins[batch] = pion_alloc_uninit(24u, PION_TAG_STRUCT, NULL);
        for (int i = 0; i < 32; i++) {
            objs_a[i] = pion_alloc_uninit(480u, PION_TAG_STRUCT, NULL);
            ((uint8_t *)objs_a[i])[0] = (uint8_t)(batch ^ i);
            record_unique_chunk(obj_chunks, &obj_c, 256, objs_a[i]);
            pion_rc_freeze(objs_a[i]);

            objs_b[i] = pion_alloc_uninit(960u, PION_TAG_STRUCT, NULL);
            ((uint8_t *)objs_b[i])[0] = (uint8_t)(batch + i);
            record_unique_chunk(obj_chunks, &obj_c, 256, objs_b[i]);
            pion_rc_freeze(objs_b[i]);

            arrs[i] = pion_arr_new(120, 0);
            pion_arr_push(arrs[i], (int64_t)(batch * 100 + i));
            record_unique_chunk(arr_chunks, &arr_c, 256, ((PionArray *)arrs[i])->data);
            pion_rc_freeze(arrs[i]);
        }
        for (int i = 0; i < 32; i++) {
            pion_rc_dec(objs_a[i]);
            pion_rc_dec(objs_b[i]);
            pion_rc_dec(arrs[i]);
        }
        if (batch == 7) {
            obj_warm = obj_c;
            arr_warm = arr_c;
        }
    }
    for (int batch = 0; batch < 64; batch++) {
        pion_rc_dec(pins[batch]);
    }
    res->obj_warm = obj_warm;
    res->obj_c = obj_c;
    res->arr_warm = arr_warm;
    res->arr_c = arr_c;
}

static void test_mt_mixed_slab_recycle(void) {
    /* Must run in MT mode (g_pion_mt == 1): verify mixed-size frozen slab
     * objects and raw backing buffers reclaim g_slab_remote[cls] BEFORE
     * bump-allocating new 256 KiB chunks on a fresh worker thread. */
    assert(pion_mt_flag != 0);
    MtMixedSlabRes res = { 0, 0, 0, 0 };
    void *sc = pion_scope_begin();
    MtMixedSlabRes **env = (MtMixedSlabRes **)pion_alloc(
        (uint32_t)sizeof(MtMixedSlabRes *), PION_TAG_STRUCT, NULL);
    *env = &res;
    pion_scope_spawn(sc, mt_mixed_slab_worker, env);
    pion_rc_dec(env);
    pion_scope_end(sc);

#if !defined(__SANITIZE_ADDRESS__)
#if defined(__has_feature)
#if !__has_feature(address_sanitizer)
    if (res.obj_c - res.obj_warm > 2 || res.arr_c - res.arr_warm > 2) {
        fprintf(stderr, "FAIL mt_mixed_slab_recycle: obj_chunks=%d->%d arr_chunks=%d->%d\n",
                res.obj_warm, res.obj_c, res.arr_warm, res.arr_c);
        assert(res.obj_c - res.obj_warm <= 2);
        assert(res.arr_c - res.arr_warm <= 2);
    }
#endif
#else
    if (res.obj_c - res.obj_warm > 2 || res.arr_c - res.arr_warm > 2) {
        fprintf(stderr, "FAIL mt_mixed_slab_recycle: obj_chunks=%d->%d arr_chunks=%d->%d\n",
                res.obj_warm, res.obj_c, res.arr_warm, res.arr_c);
        assert(res.obj_c - res.obj_warm <= 2);
        assert(res.arr_c - res.arr_warm <= 2);
    }
#endif
#endif
    printf("[PASS] mt_mixed_slab_recycle (64 mixed batches on fresh MT worker: obj_chunks=%d->%d arr_chunks=%d->%d)\n",
           res.obj_warm, res.obj_c, res.arr_warm, res.arr_c);
}

typedef struct ExecStressEnv {
    void *world;
    void *done_cnt;
    int iters;
} ExecStressEnv;

static void exec_stress_env_drop(void *p) {
    ExecStressEnv *e = (ExecStressEnv *)p;
    pion_rc_dec(e->world);
    pion_rc_dec(e->done_cnt);
}

static void exec_stress_worker(void *arg) {
    ExecStressEnv *e = (ExecStressEnv *)arg;
    void *cmd_true = pion_arr_new(1, 1);
    void *s_true = pion_str_from_cstr(PION_TEST_TRUE, -1);
    pion_arr_push(cmd_true, (int64_t)(uintptr_t)s_true);

    void *cmd_missing = pion_arr_new(1, 1);
    void *s_missing = pion_str_from_cstr("/nonexistent_pion_exec_cmd_xyz_999", -1);
    pion_arr_push(cmd_missing, (int64_t)(uintptr_t)s_missing);

    void *cmd_cap = pion_arr_new(3, 1);
    void *s_sh = pion_str_from_cstr(PION_TEST_SH, -1);
    void *s_c = pion_str_from_cstr("-c", -1);
    void *s_echo = pion_str_from_cstr("printf 'mt-ok'", -1);
    pion_arr_push(cmd_cap, (int64_t)(uintptr_t)s_sh);
    pion_arr_push(cmd_cap, (int64_t)(uintptr_t)s_c);
    pion_arr_push(cmd_cap, (int64_t)(uintptr_t)s_echo);
    void *exp_ok = pion_str_from_cstr("mt-ok", -1);

    for (int i = 0; i < e->iters; i++) {
        assert(pion_world_exec(e->world, cmd_true) == 0);
        assert(pion_world_exec(e->world, cmd_missing) == 127);
        int32_t code = -1;
        void *out = pion_world_exec_capture(e->world, cmd_cap, &code);
        assert(code == 0 && pion_str_eq(out, exp_ok) == 1);
        pion_rc_dec(out);
    }

    pion_rc_dec(s_sh);
    pion_rc_dec(s_c);
    pion_rc_dec(s_echo);
    pion_rc_dec(cmd_cap);
    pion_rc_dec(exp_ok);
    pion_rc_dec(s_true);
    pion_rc_dec(cmd_true);
    pion_rc_dec(s_missing);
    pion_rc_dec(cmd_missing);
    pion_atomic_fetch_add(e->done_cnt, 1);
}

static void test_mt_world_exec(int argc, char **argv) {
    void *w = pion_world_init(argc, argv);
    void *done_cnt = pion_atomic_new(0);

    void *sc = pion_scope_begin();
    for (int i = 0; i < 8; i++) {
        ExecStressEnv *e = (ExecStressEnv *)pion_alloc_uninit(
            (uint32_t)sizeof(ExecStressEnv), PION_TAG_STRUCT, exec_stress_env_drop);
        pion_rc_inc(w);
        pion_rc_inc(done_cnt);
        e->world = w;
        e->done_cnt = done_cnt;
        e->iters = 4;
        pion_scope_spawn(sc, exec_stress_worker, e);
        pion_rc_dec(e);
    }
    pion_scope_end(sc);

    assert(pion_atomic_load(done_cnt) == 8);
    pion_rc_dec(done_cnt);
    pion_rc_dec(w);
    printf("[PASS] mt_world_exec (8 threads concurrent posix_spawnp)\n");
}

#ifndef _WIN32
/* Regression: a child spawned by one thread must not inherit another thread's
 * in-flight capture pipe (pipe() .. FD_CLOEXEC window), or that capture's
 * read() blocks until the unrelated child exits. Each capture child lists
 * its open fds; under 8-thread spawn/capture churn that set must always
 * equal the single-threaded baseline. */
#define FD_PROBE_SH "echo /dev/fd/*"

static void *fd_probe_cmd(void) {
    const char *parts[3] = {PION_TEST_SH, "-c", FD_PROBE_SH};
    void *cmd = pion_arr_new(3, 1);
    for (int i = 0; i < 3; i++) {
        void *s = pion_str_from_cstr(parts[i], -1);
        pion_arr_push(cmd, (int64_t)(uintptr_t)s);
        pion_rc_dec(s);
    }
    return cmd;
}

typedef struct FdLeakEnv {
    void *world;
    void *bad_cnt;
    const char *baseline; /* plain C copy: Pion strings stay thread-local */
    int iters;
} FdLeakEnv;

static void fd_leak_env_drop(void *p) {
    FdLeakEnv *e = (FdLeakEnv *)p;
    pion_rc_dec(e->world);
    pion_rc_dec(e->bad_cnt);
}

static void fd_leak_worker(void *arg) {
    FdLeakEnv *e = (FdLeakEnv *)arg;
    void *probe = fd_probe_cmd();
    void *cmd_true = pion_arr_new(1, 1);
    void *s_true = pion_str_from_cstr(PION_TEST_TRUE, -1);
    pion_arr_push(cmd_true, (int64_t)(uintptr_t)s_true);
    for (int i = 0; i < e->iters; i++) {
        int32_t code = -1;
        void *out = pion_world_exec_capture(e->world, probe, &code);
        if (code != 0 || strcmp(((PionString *)out)->data, e->baseline) != 0) {
            if (pion_atomic_fetch_add(e->bad_cnt, 1) == 0) {
                fprintf(stderr, "fd leak: child saw fds [%s], baseline [%s]\n",
                        ((PionString *)out)->data, e->baseline);
            }
        }
        pion_rc_dec(out);
        assert(pion_world_exec(e->world, cmd_true) == 0);
    }
    pion_rc_dec(s_true);
    pion_rc_dec(cmd_true);
    pion_rc_dec(probe);
}

static void test_mt_exec_capture_no_fd_leak(int argc, char **argv) {
    void *w = pion_world_init(argc, argv);
    void *probe = fd_probe_cmd();
    int32_t code = -1;
    void *base_s = pion_world_exec_capture(w, probe, &code);
    assert(code == 0 && pion_str_len(base_s) > 0 && pion_str_len(base_s) < 1024);
    char baseline[1024];
    memcpy(baseline, ((PionString *)base_s)->data, (size_t)pion_str_len(base_s) + 1);
    pion_rc_dec(base_s);
    pion_rc_dec(probe);
    void *bad_cnt = pion_atomic_new(0);

    void *sc = pion_scope_begin();
    for (int i = 0; i < 8; i++) {
        FdLeakEnv *e = (FdLeakEnv *)pion_alloc_uninit(
            (uint32_t)sizeof(FdLeakEnv), PION_TAG_STRUCT, fd_leak_env_drop);
        pion_rc_inc(w);
        pion_rc_inc(bad_cnt);
        e->world = w;
        e->baseline = baseline;
        e->bad_cnt = bad_cnt;
        e->iters = 40;
        pion_scope_spawn(sc, fd_leak_worker, e);
        pion_rc_dec(e);
    }
    pion_scope_end(sc);

    assert(pion_atomic_load(bad_cnt) == 0);
#ifdef __APPLE__
    /* Darwin POSIX_SPAWN_CLOEXEC_DEFAULT must close even an open non-CLOEXEC fd
     * (e.g. a concurrent accept()/3rd-party fd) and tolerate closed STDIN_FILENO. */
    {
        int raw_pfd[2];
        assert(pipe(raw_pfd) == 0);
        int fl0 = fcntl(raw_pfd[0], F_GETFD);
        assert(fl0 >= 0 && (fl0 & FD_CLOEXEC) == 0);
        void *probe2 = fd_probe_cmd();
        int32_t c2 = -1;
        void *out2 = pion_world_exec_capture(w, probe2, &c2);
        assert(c2 == 0 && strcmp(((PionString *)out2)->data, baseline) == 0);
        pion_rc_dec(out2);
        close(raw_pfd[0]);
        close(raw_pfd[1]);

        int saved_in = dup(STDIN_FILENO);
        int saved_out = dup(STDOUT_FILENO);
        if (saved_in >= 0) {
            assert(close(STDIN_FILENO) == 0);
            void *cmd_true = pion_arr_new(1, 1);
            void *s_true = pion_str_from_cstr(PION_TEST_TRUE, -1);
            pion_arr_push(cmd_true, (int64_t)(uintptr_t)s_true);
            int32_t rc_closed_in = pion_world_exec(w, cmd_true);

            /* Closed stdin must NOT inherit capture pipe's read end (fd 0). */
            int32_t c3 = -1;
            void *out3 = pion_world_exec_capture(w, probe2, &c3);

            void *cmd_cat = pion_arr_new(1, 1);
            void *s_cat = pion_str_from_cstr("/bin/cat", -1);
            pion_arr_push(cmd_cat, (int64_t)(uintptr_t)s_cat);
            int32_t c_cat = -1;
            void *out_cat = pion_world_exec_capture(w, cmd_cat, &c_cat);

            /* Closed stdin + stdout: pipe() gives pfd[1]==1; addinherit_np must still capture stdout. */
            int32_t c_echo = -1;
            void *out_echo = NULL;
            if (saved_out >= 0) {
                assert(close(STDOUT_FILENO) == 0);
                void *cmd_echo = pion_arr_new(2, 1);
                void *s_echo = pion_str_from_cstr("/bin/echo", -1);
                void *s_ok = pion_str_from_cstr("ok", -1);
                pion_arr_push(cmd_echo, (int64_t)(uintptr_t)s_echo);
                pion_arr_push(cmd_echo, (int64_t)(uintptr_t)s_ok);
                out_echo = pion_world_exec_capture(w, cmd_echo, &c_echo);
                assert(dup2(saved_out, STDOUT_FILENO) == STDOUT_FILENO);
                pion_rc_dec(s_ok);
                pion_rc_dec(s_echo);
                pion_rc_dec(cmd_echo);
            }

            assert(dup2(saved_in, STDIN_FILENO) == STDIN_FILENO);
            close(saved_in);
            if (saved_out >= 0) close(saved_out);

            assert(rc_closed_in == 0);
            assert(c3 == 0 && pion_str_len(out3) > 0);
            assert(c_cat != 0);
            if (out_echo) {
                assert(c_echo == 0 && strcmp(((PionString *)out_echo)->data, "ok\n") == 0);
                pion_rc_dec(out_echo);
            }
            pion_rc_dec(out_cat);
            pion_rc_dec(s_cat);
            pion_rc_dec(cmd_cat);
            pion_rc_dec(out3);
            pion_rc_dec(s_true);
            pion_rc_dec(cmd_true);
        } else if (saved_out >= 0) {
            close(saved_out);
        }
        pion_rc_dec(probe2);
    }
#endif
    pion_rc_dec(bad_cnt);
    pion_rc_dec(w);
    printf("[PASS] mt_exec_capture_no_fd_leak (8 threads x 40 capture+spawn, no inherited pipe fds)\n");
}
#else
typedef struct {
    void *world;
    void *bad_cnt;
    const char *exe_path;
    const char *ready_path;
    const char *stop_path;
    int use_capture;
} WinHoldChildEnv;

static void win_hold_child_env_drop(void *p) {
    WinHoldChildEnv *e = (WinHoldChildEnv *)p;
    if (e->world) pion_rc_dec(e->world);
    if (e->bad_cnt) pion_rc_dec(e->bad_cnt);
}

static void win_hold_child_worker(void *env) {
    WinHoldChildEnv *e = (WinHoldChildEnv *)env;
    void *cmd = pion_arr_new(4, 0);
    void *s0 = pion_str_from_cstr(e->exe_path, (int64_t)strlen(e->exe_path));
    void *s1 = pion_str_from_cstr("--win-exec-hold", 15);
    void *s2 = pion_str_from_cstr(e->ready_path, (int64_t)strlen(e->ready_path));
    void *s3 = pion_str_from_cstr(e->stop_path, (int64_t)strlen(e->stop_path));
    pion_arr_push_owned(cmd, (int64_t)(uintptr_t)s0);
    pion_arr_push_owned(cmd, (int64_t)(uintptr_t)s1);
    pion_arr_push_owned(cmd, (int64_t)(uintptr_t)s2);
    pion_arr_push_owned(cmd, (int64_t)(uintptr_t)s3);
    int32_t rc = -1;
    if (e->use_capture) {
        void *out = pion_world_exec_capture(e->world, cmd, &rc);
        pion_rc_dec(out);
    } else {
        rc = pion_world_exec(e->world, cmd);
    }
    pion_rc_dec(cmd);
    if (rc != 0) pion_atomic_fetch_add(e->bad_cnt, 1);
}

static void win_wait_file_exists(const char *path) {
    for (int i = 0; i < 2000; i++) {
        if (GetFileAttributesA(path) != INVALID_FILE_ATTRIBUTES) return;
        Sleep(2);
    }
    assert(0 && "timed out waiting for Windows child ready sentinel");
}

static void win_touch_file(const char *path) {
    FILE *f = fopen(path, "wbN");
    assert(f != NULL);
    fclose(f);
}

/* Deterministic Windows handle-inheritance regression test:
 * 1) Asserts CRT contract directly via GetHandleInformation: `_wfopen(..., L"wb")`
 *    sets HANDLE_FLAG_INHERIT != 0 while `L"wbN"`, `L"rbN"`, `L"abN"` clear it.
 * 2) Negative control (old behavior): holding a `L"wb"` handle across a live
 *    `pion_world_exec` child deterministically triggers ERROR_SHARING_VIOLATION on
 *    MoveFileExW after parent fclose() (proving the bug reproduces before fix).
 * 3) Positive proof (new behavior): holding a `L"wbN"` handle across a live
 *    `pion_world_exec` child + running concurrent `pion_world_fs_write`/`rename`/`read`
 *    while the child is alive succeeds with 0 sharing violations on the first attempt. */
static void test_win_mt_fs_write_rename_with_exec(int argc, char **argv) {
    void *w = pion_world_init(argc, argv);
    void *bad_cnt = pion_atomic_new(0);
    char dir_buf[384];
    snprintf(dir_buf, sizeof(dir_buf), "%s/pion_win_noinh_%d", pion_test_tmpdir(), pion_test_getpid());
    void *pdir = pion_str_from_cstr(dir_buf, (int64_t)strlen(dir_buf));
    assert(pion_world_fs_mkdir_p(w, pdir) == 1);

    /* 1. Deterministic CRT HANDLE_FLAG_INHERIT contract (negative + positive). */
    wchar_t wprobe[512];
    char probe_buf[440];
    snprintf(probe_buf, sizeof(probe_buf), "%s/probe.txt", dir_buf);
    assert(MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, probe_buf, -1, wprobe, 512) > 0);
    DWORD hflags = 0;

    FILE *f_inh = _wfopen(wprobe, L"wb");
    assert(f_inh != NULL);
    assert(GetHandleInformation((HANDLE)_get_osfhandle(_fileno(f_inh)), &hflags));
    assert((hflags & HANDLE_FLAG_INHERIT) != 0);
    fclose(f_inh);

    const wchar_t *noinh_modes[3] = { L"wbN", L"rbN", L"abN" };
    for (int m = 0; m < 3; m++) {
        FILE *f_ni = _wfopen(wprobe, noinh_modes[m]);
        assert(f_ni != NULL);
        hflags = 0xFFFFFFFFu;
        assert(GetHandleInformation((HANDLE)_get_osfhandle(_fileno(f_ni)), &hflags));
        assert((hflags & HANDLE_FLAG_INHERIT) == 0);
        fclose(f_ni);
    }
    (void)DeleteFileW(wprobe);

    /* 2. Prove PROC_THREAD_ATTRIBUTE_HANDLE_LIST blocks leaking even inheritable
     *    (`L"wb"`, HANDLE_FLAG_INHERIT != 0) handles across both `pion_world_exec`
     *    and `pion_world_exec_capture`, alongside `L"wbN"` runtime I/O. */
    for (int mode = 0; mode < 3; mode++) {
        int use_noinherit = (mode == 2);
        int use_capture = (mode == 1);
        char tmp_p[440], dst_p[440], ready_p[440], stop_p[440];
        wchar_t wtmp[512], wdst[512];
        snprintf(tmp_p, sizeof(tmp_p), "%s/case%d.tmp", dir_buf, mode);
        snprintf(dst_p, sizeof(dst_p), "%s/case%d.dst", dir_buf, mode);
        snprintf(ready_p, sizeof(ready_p), "%s/case%d.ready", dir_buf, mode);
        snprintf(stop_p, sizeof(stop_p), "%s/case%d.stop", dir_buf, mode);
        assert(MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, tmp_p, -1, wtmp, 512) > 0);
        assert(MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, dst_p, -1, wdst, 512) > 0);
        (void)DeleteFileA(ready_p);
        (void)DeleteFileA(stop_p);

        FILE *f = _wfopen(wtmp, use_noinherit ? L"wbN" : L"wb");
        assert(f != NULL);
        assert(fwrite("pion-ssa-unit", 1, 13, f) == 13);

        void *sc = pion_scope_begin();
        WinHoldChildEnv *ce = (WinHoldChildEnv *)pion_alloc_uninit(
            (uint32_t)sizeof(WinHoldChildEnv), PION_TAG_STRUCT, win_hold_child_env_drop);
        pion_rc_inc(w);
        pion_rc_inc(bad_cnt);
        ce->world = w;
        ce->bad_cnt = bad_cnt;
        ce->exe_path = argv[0];
        ce->ready_path = ready_p;
        ce->stop_path = stop_p;
        ce->use_capture = use_capture;
        pion_scope_spawn(sc, win_hold_child_worker, ce);
        pion_rc_dec(ce);

        /* Wait until the child is definitely running (past CreateProcessW), then close parent FILE*. */
        win_wait_file_exists(ready_p);
        assert(fclose(f) == 0);

        /* With PROC_THREAD_ATTRIBUTE_HANDLE_LIST, even an inheritable `L"wb"` handle
         * is NOT inherited by the child -> first-attempt MoveFileExW succeeds live! */
        BOOL moved = MoveFileExW(wtmp, wdst, MOVEFILE_REPLACE_EXISTING);
        assert(moved);
        if (use_noinherit) {
            /* Also exercise pion_world_fs_write + pion_world_fs_rename + pion_world_fs_read live. */
            char rt_tmp[440], rt_dst[440];
            snprintf(rt_tmp, sizeof(rt_tmp), "%s/rt_live.tmp", dir_buf);
            snprintf(rt_dst, sizeof(rt_dst), "%s/rt_live.dst", dir_buf);
            void *pt = pion_str_from_cstr(rt_tmp, (int64_t)strlen(rt_tmp));
            void *pd = pion_str_from_cstr(rt_dst, (int64_t)strlen(rt_dst));
            void *pay = pion_str_from_cstr("runtime-noinherit-ok", 20);
            assert(pion_world_fs_write(w, pt, pay) == 1);
            assert(pion_world_fs_rename(w, pt, pd) == 1);
            int32_t rd_ok = 0;
            void *rd = pion_world_fs_read(w, pd, &rd_ok);
            assert(rd_ok == 1 && pion_str_len(rd) == 20);
            pion_rc_dec(rd);
            assert(pion_world_fs_remove(w, pd) == 1);
            pion_rc_dec(pay);
            pion_rc_dec(pd);
            pion_rc_dec(pt);
        }

        win_touch_file(stop_p);
        pion_scope_end(sc);

        (void)DeleteFileW(wtmp);
        (void)DeleteFileW(wdst);
        (void)DeleteFileA(ready_p);
        (void)DeleteFileA(stop_p);
    }

    assert(pion_atomic_load(bad_cnt) == 0);
    assert(pion_fs_rmdir(dir_buf) == 0);
    pion_rc_dec(pdir);
    pion_rc_dec(bad_cnt);
    pion_rc_dec(w);
    printf("[PASS] win_mt_fs_write_rename_with_exec (HANDLE_LIST blocks inheritable wb in exec & exec_capture + wbN live I/O)\n");
}
#endif

/* mode: "st" in a fresh single-threaded process (--bench-only), "mt" after
 * the suite has put the process in MT mode (--bench): different alloc paths. */
static void run_slab_bench(const char *mode) {
    const int64_t N = 1000000;
    void *ring[64];
    memset(ring, 0, sizeof(ring));

    /* Warmup */
    for (int i = 0; i < 10000; i++) {
        void *p = pion_alloc(24u, PION_TAG_STRUCT, NULL);
        pion_rc_dec(p);
    }

    double t0 = monotonic_sec();
    for (int64_t i = 0; i < N; i++) {
        int slot = (int)(i & 63);
        if (ring[slot]) {
            pion_rc_dec(ring[slot]);
        }
        int64_t *node = (int64_t *)pion_alloc(24u, PION_TAG_STRUCT, NULL);
        node[0] = i;
        ring[slot] = node;
    }
    for (int i = 0; i < 64; i++) {
        if (ring[i]) {
            pion_rc_dec(ring[i]);
            ring[i] = NULL;
        }
    }
    double t1 = monotonic_sec();
    double ms = (t1 - t0) * 1000.0;
    printf("[BENCH] slab 1M pion_alloc+free (24B payload / 64B class, %s): %.2f ms (%.1f ns/op)\n",
           mode, ms, (ms * 1e6) / (double)N);

    double t2 = monotonic_sec();
    for (int64_t i = 0; i < N; i++) {
        int slot = (int)(i & 63);
        if (ring[slot]) {
            pion_rc_dec(ring[slot]);
        }
        int64_t *node = (int64_t *)pion_alloc_uninit(24u, PION_TAG_STRUCT, NULL);
        node[0] = i;
        ring[slot] = node;
    }
    for (int i = 0; i < 64; i++) {
        if (ring[i]) {
            pion_rc_dec(ring[i]);
            ring[i] = NULL;
        }
    }
    double t3 = monotonic_sec();
    double ms_uninit = (t3 - t2) * 1000.0;
    printf("[BENCH] slab 1M pion_alloc_uninit+free (24B payload / 64B class, %s): %.2f ms (%.1f ns/op)\n",
           mode, ms_uninit, (ms_uninit * 1e6) / (double)N);
}

/* ============================================================================
 * 3. Multi-Core Speedup Benchmark (4 cores, or one chunk per CPU on 2-3 CPUs, vs 1 core)
 * ============================================================================ */

typedef struct BenchChunk {
    uint64_t seed;
    uint64_t iters;
    void *acc_atomic;
} BenchChunk;

static void bench_chunk_drop(void *p) {
    BenchChunk *b = (BenchChunk *)p;
    pion_rc_dec(b->acc_atomic);
}

static uint64_t cpu_work(uint64_t seed, uint64_t iters) {
    uint64_t x = seed ^ 0x9e3779b97f4a7c15ULL;
    for (uint64_t i = 0; i < iters; i++) {
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        x += 0x2545F4914F6CDD1DULL;
    }
    return x;
}

static void bench_worker(void *arg) {
    BenchChunk *b = (BenchChunk *)arg;
    uint64_t r = cpu_work(b->seed, b->iters);
    pion_atomic_fetch_add(b->acc_atomic, (int64_t)(r & 0xFFFFFFFFULL));
}

static int pion_test_parse_pos_int(const char *s) {
    if (!s || !s[0]) return 0;
    long v = 0;
    for (const char *p = s; *p; p++) {
        if (*p < '0' || *p > '9') return 0;
        if (v < 1000000L) {
            v = v * 10L + (*p - '0');
            if (v > 1000000L) v = 1000000L;
        }
    }
    return (v > 0) ? (int)v : 0;
}

#ifdef __linux__
static int pion_test_cgroup_cpu_quota(const char *root_dir, const char *rel_path) {
    int best = 0;
    char cur[1024];
    if (!rel_path || rel_path[0] == '\0' || strcmp(rel_path, "/") == 0) {
        snprintf(cur, sizeof(cur), "%s", root_dir);
    } else if (rel_path[0] == '/') {
        snprintf(cur, sizeof(cur), "%s%s", root_dir, rel_path);
    } else {
        snprintf(cur, sizeof(cur), "%s/%s", root_dir, rel_path);
    }
    size_t root_len = strlen(root_dir);
    for (;;) {
        char path[1100];
        snprintf(path, sizeof(path), "%s/cpu.max", cur);
        FILE *f = fopen(path, "r");
        if (f) {
            long long quota = 0, period = 0;
            if (fscanf(f, "%lld %lld", &quota, &period) == 2 && quota > 0 && period > 0) {
                long long q = quota / period;
                if (q < 1) q = 1;
                if (q > 1000000) q = 1000000;
                if (best == 0 || (int)q < best) best = (int)q;
            }
            fclose(f);
        }
        if (strlen(cur) <= root_len) break;
        char *slash = strrchr(cur, '/');
        if (!slash || (size_t)(slash - cur) < root_len) break;
        *slash = '\0';
    }
    return best;
}

static int pion_test_linux_cgroup_cpus(void) {
    const char *cg_root = getenv("PION_TEST_CGROUP_ROOT");
    if (!cg_root || !cg_root[0]) cg_root = "/sys/fs/cgroup";
    const char *cg_file = getenv("PION_TEST_PROC_CGROUP");
    if (!cg_file || !cg_file[0]) cg_file = "/proc/self/cgroup";
    char rel[512] = "";
    FILE *pf = fopen(cg_file, "r");
    if (pf) {
        char line[600];
        while (fgets(line, sizeof(line), pf)) {
            if (strncmp(line, "0::", 3) == 0) {
                char *p = line + 3;
                size_t len = strcspn(p, "\r\n");
                if (len >= sizeof(rel)) len = sizeof(rel) - 1;
                memcpy(rel, p, len);
                rel[len] = '\0';
                break;
            }
        }
        fclose(pf);
    }
    return pion_test_cgroup_cpu_quota(cg_root, rel);
}
#endif

static int pion_test_avail_cpus(void) {
    int ov = pion_test_parse_pos_int(getenv("PION_BENCH_NCPUS"));
    if (ov > 0) return ov;
    int n = 1;
#ifdef _WIN32
    SYSTEM_INFO si;
    GetSystemInfo(&si);
    if (si.dwNumberOfProcessors > 0) n = (int)si.dwNumberOfProcessors;
#else
    long sc = sysconf(_SC_NPROCESSORS_ONLN);
    if (sc > 0) n = (int)sc;
#ifdef __linux__
    cpu_set_t set;
    CPU_ZERO(&set);
    if (sched_getaffinity(0, sizeof(set), &set) == 0) {
        int aff = CPU_COUNT(&set);
        if (aff > 0 && aff < n) n = aff;
    }
    int cg = pion_test_linux_cgroup_cpus();
    if (cg > 0 && cg < n) n = cg;
#endif
#endif
    return n;
}

static void test_avail_cpu_parsing_and_cgroup(void) {
    assert(pion_test_parse_pos_int("02") == 2);
    assert(pion_test_parse_pos_int("8") == 8);
    assert(pion_test_parse_pos_int("10000010") == 1000000);
    assert(pion_test_parse_pos_int("10000010x") == 0);
    assert(pion_test_parse_pos_int("0") == 0);
    assert(pion_test_parse_pos_int("-2") == 0);
    assert(pion_test_parse_pos_int("2x") == 0);
    assert(pion_test_parse_pos_int("") == 0);
    assert(pion_test_parse_pos_int(NULL) == 0);
#ifdef __linux__
    char base[256];
    snprintf(base, sizeof(base), "%s/pion_cg_test_%d", pion_test_tmpdir(), pion_test_getpid());
    char child[320];
    snprintf(child, sizeof(child), "%s/sub", base);
    char root_f[352], child_f[352];
    snprintf(root_f, sizeof(root_f), "%s/cpu.max", base);
    snprintf(child_f, sizeof(child_f), "%s/cpu.max", child);
    (void)mkdir(base, 0700);
    (void)mkdir(child, 0700);
    FILE *f = fopen(root_f, "w");
    assert(f != NULL);
    fputs("max 100000\n", f);
    fclose(f);
    /* 1.1 CPUs (110000/100000) must floor conservatively to 1, not ceil to 2 */
    f = fopen(child_f, "w");
    assert(f != NULL);
    fputs("110000 100000\n", f);
    fclose(f);
    assert(pion_test_cgroup_cpu_quota(base, "/sub") == 1);
    /* Ancestor 2.9 CPUs vs child 3.5 CPUs -> min(floor(2.9), floor(3.5)) == 2 */
    f = fopen(root_f, "w");
    assert(f != NULL);
    fputs("290000 100000\n", f);
    fclose(f);
    f = fopen(child_f, "w");
    assert(f != NULL);
    fputs("350000 100000\n", f);
    fclose(f);
    assert(pion_test_cgroup_cpu_quota(base, "/sub") == 2);
    /* Strict 1-core child under max root -> 1 */
    f = fopen(root_f, "w");
    assert(f != NULL);
    fputs("max 100000\n", f);
    fclose(f);
    f = fopen(child_f, "w");
    assert(f != NULL);
    fputs("100000 100000\n", f);
    fclose(f);
    assert(pion_test_cgroup_cpu_quota(base, "/sub") == 1);
    pion_test_unlink(child_f);
    pion_test_unlink(root_f);
    pion_test_rmdir(child);
    pion_test_rmdir(base);
#endif
}

/* One sequential and one parallel pass over the same `n_chunks` chunks; the
 * parallel checksum must equal the sequential one. Returns seq_ms / par_ms. */
static double multicore_bench_once(int n_chunks, uint64_t iters, int attempt) {
    /* 1-core sequential */
    double t0 = monotonic_sec();
    int64_t seq_sum = 0;
    for (int i = 0; i < n_chunks; i++) {
        seq_sum += (int64_t)(cpu_work((uint64_t)(i + 1) * 12345ULL, iters) & 0xFFFFFFFFULL);
    }
    double t1 = monotonic_sec();
    double seq_ms = (t1 - t0) * 1000.0;

    /* n_chunks-way parallel via pion_scope_begin/spawn/end */
    void *par_acc = pion_atomic_new(0);
    double t2 = monotonic_sec();
    void *sc = pion_scope_begin();
    for (int i = 0; i < n_chunks; i++) {
        BenchChunk *b = (BenchChunk *)pion_alloc((uint32_t)sizeof(BenchChunk), PION_TAG_STRUCT, bench_chunk_drop);
        b->seed = (uint64_t)(i + 1) * 12345ULL;
        b->iters = iters;
        pion_rc_inc(par_acc);
        b->acc_atomic = par_acc;
        pion_scope_spawn(sc, bench_worker, b);
        pion_rc_dec(b);
    }
    pion_scope_end(sc);
    double t3 = monotonic_sec();
    double par_ms = (t3 - t2) * 1000.0;

    int64_t par_sum = pion_atomic_load(par_acc);
    pion_rc_dec(par_acc);
    assert(par_sum == seq_sum);

    double speedup = seq_ms / par_ms;
    printf("[BENCH] 1-core: %.2f ms, %d-core: %.2f ms, speedup: %.2fx (attempt=%d, checksum=%" PRId64 ")\n",
           seq_ms, n_chunks, par_ms, speedup, attempt, par_sum);
    fflush(stdout);
    return speedup;
}

static void run_multicore_bench(void) {
    test_avail_cpu_parsing_and_cgroup();
    const uint64_t iters = 120000000ULL;
    const char *strict_env = getenv("PION_STRICT_PERF");
    const char *ci_env = getenv("CI");
    int strict = (strict_env && strcmp(strict_env, "1") == 0);
    int is_ci = (ci_env && ci_env[0] != '\0');
    int ncpus = pion_test_avail_cpus();
    /* Strict mode always measures 4 chunks on 4 threads. Otherwise a 2- or
     * 3-CPU host runs one chunk per CPU: 4 threads on 3 CPUs would measure
     * the scheduler's time slicing, not the runtime's parallelism. */
    int n_chunks = (!strict && ncpus >= 2 && ncpus < 4) ? ncpus : 4;
    /* A CI runner shares its host: one bad scheduling slice can sink a single
     * sample. Retry up to twice and keep the best; a runtime that really runs
     * the chunks serially stays near 1.0x on all three and still fails. */
    int attempts = (is_ci && !strict && ncpus >= 2) ? 3 : 1;
    const double ci_min_sp = 1.2;

    /* Warm up CPU clock before timing */
    volatile uint64_t warm = cpu_work(1ULL, 10000000ULL);
    (void)warm;

    double speedup = 0.0;
    for (int a = 1; a <= attempts; a++) {
        double sp = multicore_bench_once(n_chunks, iters, a);
        if (sp > speedup) speedup = sp;
        if (speedup > ci_min_sp) break;
    }
    printf("[BENCH] best speedup: %.2fx over %d chunks (ncpus=%d, ci=%d, strict=%d)\n",
           speedup, n_chunks, ncpus, is_ci, strict);
    fflush(stdout);
    if (strict) {
        assert(speedup > 3.0);
    } else if (ncpus <= 1) {
        /* 1-CPU host/container: correctness & checksum verified above. */
    } else if (is_ci) {
        assert(speedup > ci_min_sp);
    } else {
        /* A wall-clock bound: hard on a GitHub Actions runner (a machine of its
         * own), a warning on a shared machine whose load is not ours. */
        double min_sp = ncpus < 4 ? (double)ncpus * 0.6 : 3.0;
        const char *gha = getenv("GITHUB_ACTIONS");
        if (gha && strcmp(gha, "true") == 0) {
            assert(speedup > min_sp);
        } else if (!(speedup > min_sp)) {
            printf("[WARN] run_multicore_bench: speedup %.2f <= %.1f (not enforced outside CI)\n", speedup, min_sp);
            fflush(stdout);
        }
    }
}

static void test_arr_ergonomics_and_double_to_str(void) {
    /* pion_double_to_str */
    void *d1 = pion_double_to_str(3.14);
    void *d2 = pion_double_to_str(0.0);
    void *d3 = pion_double_to_str(-42.5);
    void *e1 = pion_str_from_cstr("3.14", -1);
    void *e2 = pion_str_from_cstr("0", -1);
    void *e3 = pion_str_from_cstr("-42.5", -1);
    assert(pion_str_eq(d1, e1) == 1);
    assert(pion_str_eq(d2, e2) == 1);
    assert(pion_str_eq(d3, e3) == 1);
    pion_rc_dec(d1); pion_rc_dec(d2); pion_rc_dec(d3);
    pion_rc_dec(e1); pion_rc_dec(e2); pion_rc_dec(e3);

    /* pion_arr_sort_int + pion_arr_reverse + pion_arr_clear (non-obj) */
    void *ai = pion_arr_new(8, 0);
    pion_arr_push(ai, 30);
    pion_arr_push(ai, -5);
    pion_arr_push(ai, 100);
    pion_arr_push(ai, 0);
    pion_arr_push(ai, 42);
    pion_arr_sort_int(ai);
    assert(pion_arr_get(ai, 0) == -5);
    assert(pion_arr_get(ai, 1) == 0);
    assert(pion_arr_get(ai, 2) == 30);
    assert(pion_arr_get(ai, 3) == 42);
    assert(pion_arr_get(ai, 4) == 100);
    pion_arr_reverse(ai);
    assert(pion_arr_get(ai, 0) == 100);
    assert(pion_arr_get(ai, 1) == 42);
    assert(pion_arr_get(ai, 2) == 30);
    assert(pion_arr_get(ai, 3) == 0);
    assert(pion_arr_get(ai, 4) == -5);
    pion_arr_clear(ai);
    assert(pion_arr_len(ai) == 0);
    pion_arr_reverse(ai);
    pion_arr_sort_int(ai);
    pion_rc_dec(ai);

    /* pion_arr_sort_int on compact 4B int32 array (incl. INT32_MIN / INT32_MAX overflow safety) */
    void *ai4 = pion_arr_new(8, 4);
    pion_arr_push(ai4, (int64_t)(uint32_t)2147483647);
    pion_arr_push(ai4, (int64_t)(uint32_t)(-1));
    pion_arr_push(ai4, (int64_t)(uint32_t)(-2147483647 - 1));
    pion_arr_push(ai4, 0);
    pion_arr_push(ai4, 42);
    pion_arr_sort_int(ai4);
    assert((int32_t)pion_arr_get(ai4, 0) == (-2147483647 - 1));
    assert((int32_t)pion_arr_get(ai4, 1) == -1);
    assert((int32_t)pion_arr_get(ai4, 2) == 0);
    assert((int32_t)pion_arr_get(ai4, 3) == 42);
    assert((int32_t)pion_arr_get(ai4, 4) == 2147483647);
    pion_rc_dec(ai4);

    /* pion_arr_sort_int on compact 1B uint8 array (unsigned order 0..255) */
    void *ai1 = pion_arr_new(8, 2);
    pion_arr_push(ai1, 255);
    pion_arr_push(ai1, 128);
    pion_arr_push(ai1, 0);
    pion_arr_push(ai1, 127);
    pion_arr_push(ai1, 1);
    pion_arr_sort_int(ai1);
    assert(pion_arr_get(ai1, 0) == 0);
    assert(pion_arr_get(ai1, 1) == 1);
    assert(pion_arr_get(ai1, 2) == 127);
    assert(pion_arr_get(ai1, 3) == 128);
    assert(pion_arr_get(ai1, 4) == 255);
    pion_rc_dec(ai1);

    /* pion_arr_sort_str + pion_arr_join + pion_arr_reverse + pion_arr_clear (obj RC safety) */
    void *as = pion_arr_new(4, 1);
    void *s_c = pion_str_from_cstr("cherry", -1);
    void *s_a = pion_str_from_cstr("apple", -1);
    void *s_b = pion_str_from_cstr("banana", -1);
    pion_arr_push(as, (int64_t)(uintptr_t)s_c);
    pion_arr_push(as, (int64_t)(uintptr_t)s_a);
    pion_arr_push(as, (int64_t)(uintptr_t)s_b);
    pion_rc_dec(s_c); pion_rc_dec(s_a); pion_rc_dec(s_b);

    pion_arr_sort_str(as);
    void *sep = pion_str_from_cstr(", ", -1);
    void *joined = pion_arr_join(as, sep);
    void *exp_j = pion_str_from_cstr("apple, banana, cherry", -1);
    assert(pion_str_eq(joined, exp_j) == 1);
    pion_rc_dec(joined);
    pion_rc_dec(exp_j);

    pion_arr_reverse(as);
    void *joined_rev = pion_arr_join(as, sep);
    void *exp_rev = pion_str_from_cstr("cherry, banana, apple", -1);
    assert(pion_str_eq(joined_rev, exp_rev) == 1);
    pion_rc_dec(joined_rev);
    pion_rc_dec(exp_rev);

    /* clear releases all object elements cleanly (verified by ASan) */
    pion_arr_clear(as);
    assert(pion_arr_len(as) == 0);
    void *empty_j = pion_arr_join(as, sep);
    void *exp_empty = pion_str_from_cstr("", -1);
    assert(pion_str_eq(empty_j, exp_empty) == 1);
    pion_rc_dec(empty_j);
    pion_rc_dec(exp_empty);
    pion_rc_dec(sep);
    pion_rc_dec(as);

    printf("[PASS] arr_ergonomics_and_double_to_str\n");
}

static void test_slab_48b_and_arr_growth(void) {
    /* 1. Empty array: one inline 8 B slot in its own allocation, then
     * 1 -> 4 -> 8 -> 16 -> 32 growth (never 1 -> 2). */
    PionArray *a = (PionArray *)pion_arr_new(0, 0);
    assert(a->len == 0 && a->cap == 1 && a->data == (int64_t *)(a + 1));
    pion_arr_push(a, 1);
    assert(a->len == 1 && a->cap == 1 && a->data == (int64_t *)(a + 1));

    for (int64_t i = 1; i < 4; i++) {
        pion_arr_push(a, i * 11 + 1);
        assert(a->len == i + 1);
        assert(a->cap == 4);
    }
    for (int64_t i = 4; i < 8; i++) {
        pion_arr_push(a, i * 11 + 1);
        assert(a->len == i + 1);
        assert(a->cap == 8);
    }
    for (int64_t i = 8; i < 16; i++) {
        pion_arr_push(a, i * 11 + 1);
        assert(a->len == i + 1);
        assert(a->cap == 16);
    }
    pion_arr_push(a, 16 * 11 + 1);
    assert(a->len == 17 && a->cap == 32);
    for (int64_t i = 0; i < 17; i++) {
        assert(pion_arr_get(a, i) == i * 11 + 1);
    }
    pion_rc_dec(a);

    /* Empty object array dropped without pushing */
    PionArray *empty_obj_arr = (PionArray *)pion_arr_new(0, 1);
    assert(empty_obj_arr->len == 0 && empty_obj_arr->cap == 1 && empty_obj_arr->data == (int64_t *)(empty_obj_arr + 1));
    pion_rc_dec(empty_obj_arr);

    /* 2. 24B PionHeader + 18-class Slab (32B..2048B, 16B payload -> 40B class 1) */
    assert(sizeof(PionHeader) == 24);
    const uint32_t payloads[] = {
        0u, 8u, 9u, 16u, 17u, 24u, 25u, 32u, 33u, 40u, 41u, 56u, 57u, 72u, 73u,
        88u, 89u, 104u, 105u, 136u, 137u, 168u, 169u, 232u, 233u,
        296u, 297u, 360u, 361u, 488u, 489u, 1000u, 1001u, 1512u, 1513u, 2024u, 2025u
    };
    const size_t n_payloads = sizeof(payloads) / sizeof(payloads[0]);
    void *ptrs[sizeof(payloads) / sizeof(payloads[0])];
    for (size_t i = 0; i < n_payloads; i++) {
        uint32_t sz = payloads[i];
        uint8_t *p = (uint8_t *)pion_alloc(sz, PION_TAG_STRUCT, NULL);
        assert(p != NULL);
        if (sz > 0) {
            assert(p[0] == 0 && p[sz - 1] == 0);
            p[0] = (uint8_t)(i + 1);
            p[sz - 1] = (uint8_t)(0xA0u + i);
        }
        PionHeader *hdr = ((PionHeader *)p) - 1;
        if (hdr->flags & PION_FLAG_SLAB) {
            uint32_t cls = (uint32_t)((hdr->flags >> PION_FLAG_SLAB_CLS_SHIFT) & PION_FLAG_SLAB_CLS_MASK);
            if (sz <= 8u) {
                assert(cls == 0u);  /* 32B class */
            } else if (sz <= 16u) {
                assert(cls == 1u);  /* 40B class */
            } else if (sz <= 24u) {
                assert(cls == 2u);  /* 48B class */
            } else if (sz <= 32u) {
                assert(cls == 3u);  /* 56B class */
            } else if (sz <= 40u) {
                assert(cls == 4u);  /* 64B class */
            } else if (sz <= 56u) {
                assert(cls == 5u);  /* 80B class */
            } else if (sz <= 72u) {
                assert(cls == 6u);  /* 96B class */
            } else if (sz <= 88u) {
                assert(cls == 7u);  /* 112B class */
            } else if (sz <= 104u) {
                assert(cls == 8u);  /* 128B class */
            } else if (sz <= 136u) {
                assert(cls == 9u);  /* 160B class */
            } else if (sz <= 168u) {
                assert(cls == 10u); /* 192B class */
            } else if (sz <= 232u) {
                assert(cls == 11u); /* 256B class */
            } else if (sz <= 296u) {
                assert(cls == 12u); /* 320B class */
            } else if (sz <= 360u) {
                assert(cls == 13u); /* 384B class */
            } else if (sz <= 488u) {
                assert(cls == 14u); /* 512B class */
            } else if (sz <= 1000u) {
                assert(cls == 15u); /* 1024B class */
            } else if (sz <= 1512u) {
                assert(cls == 16u); /* 1536B class */
            } else {
                assert(sz <= 2024u && cls == 17u); /* 2048B class */
            }
        } else if (pion_rt_allocator_slab_classes(NULL, 0)) {
            assert(sz > 2024u);
        }
        ptrs[i] = p;
    }
    for (size_t i = 0; i < n_payloads; i++) {
        uint32_t sz = payloads[i];
        uint8_t *p = (uint8_t *)ptrs[i];
        if (sz > 0) {
            assert(p[0] == (uint8_t)(i + 1));
            assert(p[sz - 1] == (uint8_t)(0xA0u + i));
        }
        pion_rc_dec(p);
    }

    /* Short strings (0..7 bytes -> 24B hdr + 8B len + <=8B = <=40B -> class 1) + concat_n */
    const char *keys[] = { "", "id", "role", "tags", "note", "metrics", "latency_ms", "user_00001_ap-northeast-1" };
    for (size_t i = 0; i < sizeof(keys) / sizeof(keys[0]); i++) {
        size_t klen = strlen(keys[i]);
        void *s = pion_str_from_cstr(keys[i], (int64_t)klen);
        PionHeader *shdr = ((PionHeader *)s) - 1;
        if ((shdr->flags & PION_FLAG_SLAB) && klen <= 7) {
            uint32_t cls = (uint32_t)((shdr->flags >> PION_FLAG_SLAB_CLS_SHIFT) & PION_FLAG_SLAB_CLS_MASK);
            assert(cls == 1u); /* 24B header + 8B len + (1..8B) data+NUL -> 40B class */
        }
        void *sl = pion_str_slice(s, 0, (int64_t)klen);
        assert(pion_str_eq(s, sl) == 1);
        void *sb = pion_strbuf_new(0);
        for (size_t j = 0; j < klen; j++) {
            pion_strbuf_push_char(sb, (unsigned char)keys[i][j]);
        }
        void *from_sb = pion_strbuf_to_str(sb);
        assert(pion_str_eq(s, from_sb) == 1);
        pion_rc_dec(s);
        pion_rc_dec(sl);
        pion_rc_dec(sb);
        pion_rc_dec(from_sb);
    }

    /* pion_str_concat_n: 0 parts, NULL/empty parts, multi-part */
    {
        void *c0 = pion_str_concat_n(0, NULL);
        assert(pion_str_len(c0) == 0);
        pion_rc_dec(c0);

        void *p0 = pion_str_from_cstr("ALERT|", 6);
        void *p1 = pion_str_from_cstr("auth", 4);
        void *p2 = pion_str_from_cstr("|", 1);
        void *p3 = pion_str_from_cstr("", 0);
        void *p4 = pion_str_from_cstr("ERR", 3);
        void *p5 = pion_str_from_cstr("|523|timeout", 12);
        void *parts[7] = { p0, p1, p2, NULL, p3, p4, p5 };
        void *joined = pion_str_concat_n(7, parts);
        void *want = pion_str_from_cstr("ALERT|auth|ERR|523|timeout", 26);
        assert(pion_str_len(joined) == 26);
        assert(pion_str_eq(joined, want) == 1);
        pion_rc_dec(joined);
        pion_rc_dec(want);
        pion_rc_dec(p0);
        pion_rc_dec(p1);
        pion_rc_dec(p2);
        pion_rc_dec(p3);
        pion_rc_dec(p4);
        pion_rc_dec(p5);
    }

    /* Verify pion_arr_push_owned transfers ownership without incrementing RC */
    void *owned_arr = pion_arr_new(0, 1);
    for (int i = 0; i < 16; i++) {
        void *s = pion_int_to_str((int64_t)i);
        PionHeader *sh = ((PionHeader *)s) - 1;
        assert(sh->local_rc == 1);
        pion_arr_push_owned(owned_arr, (int64_t)(uintptr_t)s);
        assert(sh->local_rc == 1);
    }
    assert(pion_arr_len(owned_arr) == 16);
    for (int i = 0; i < 16; i++) {
        void *s = (void *)(uintptr_t)pion_arr_get(owned_arr, (int64_t)i);
        void *exp = pion_int_to_str((int64_t)i);
        assert(pion_str_eq(s, exp) == 1);
        pion_rc_dec(exp);
    }
    pion_rc_dec(owned_arr);

    printf("[PASS] slab_48b_and_arr_growth\n");
}

static void test_ffi_ptr_and_cstr(void) {
    /* Zero-initialized allocation + typed read/write + offset + unaligned safety */
    void *p = pion_ptr_alloc(48);
    assert(p != NULL);
    assert(pion_ptr_read_i64(p, 0) == 0);
    assert(pion_ptr_read_i64(p, 40) == 0);

    pion_ptr_write_i32(p, 0, -123456789);
    pion_ptr_write_i32(p, 4, 0x7fffffff);
    assert(pion_ptr_read_i32(p, 0) == -123456789);
    assert(pion_ptr_read_i32(p, 4) == 0x7fffffff);

    /* Offset + i64 */
    void *p16 = pion_ptr_offset(p, 16);
    assert(p16 == (void *)((char *)p + 16));
    pion_ptr_write_i64(p16, 0, -987654321012345LL);
    assert(pion_ptr_read_i64(p, 16) == -987654321012345LL);

    /* Unaligned offset i32/i64 (memcpy alignment-safe) */
    pion_ptr_write_i32(p, 9, 0x12345678);
    assert(pion_ptr_read_i32(p, 9) == 0x12345678);
    pion_ptr_write_i64(p, 25, 0x1122334455667788LL);
    assert(pion_ptr_read_i64(p, 25) == 0x1122334455667788LL);

    /* Pointer roundtrip */
    pion_ptr_write_ptr(p, 32, p16);
    assert(pion_ptr_read_ptr(p, 32) == p16);
    assert(pion_ptr_offset(NULL, 8) == NULL);

    /* Zero-size alloc + NULL free safety */
    void *p0 = pion_ptr_alloc(0);
    assert(p0 != NULL);
    pion_ptr_free(p0);
    pion_ptr_free(NULL);
    pion_ptr_free(p);

    /* pion_cstr_to_str: NULL and non-NULL */
    void *s_null = pion_cstr_to_str(NULL);
    assert(pion_str_len(s_null) == 0);
    const char *raw = "hello ffi \xE4\xB8\x96\xE7\x95\x8C";
    void *s_raw = pion_cstr_to_str((void *)raw);
    void *s_exp = pion_str_from_cstr(raw, -1);
    assert(pion_str_eq(s_raw, s_exp) == 1);

    pion_rc_dec(s_null);
    pion_rc_dec(s_raw);
    pion_rc_dec(s_exp);
    printf("[PASS] ffi_ptr_and_cstr\n");
}

typedef struct TcpServerEnv {
    void *w;
    int32_t listen_fd; /* >= 0: accept n_clients connections; < 0: serve fixed_fd */
    int32_t fixed_fd;
    int32_t n_clients;
    void *handled_cnt;
} TcpServerEnv;

typedef struct TcpClientEnv {
    void *w;
    int32_t port;      /* > 0: pion_tcp_connect to 127.0.0.1/localhost; 0: use fixed_fd */
    int32_t fixed_fd;
    int32_t client_id;
    void *ok_cnt;
} TcpClientEnv;

/* Reads a 15-byte request, replies "echo:<req>" and closes (EOF for the peer). */
static void tcp_echo_serve(void *w, int32_t cfd) {
    void *sb = pion_strbuf_new(32);
    int64_t got = 0;
    while (got < 15) {
        void *chunk = pion_tcp_read(w, cfd, 64);
        int64_t clen = pion_str_len(chunk);
        if (clen == 0) {
            pion_rc_dec(chunk);
            break;
        }
        pion_strbuf_push_str(sb, chunk);
        got += clen;
        pion_rc_dec(chunk);
    }
    void *req = pion_strbuf_to_str(sb);
    pion_rc_dec(sb);
    void *prefix = pion_str_from_cstr("echo:", 5);
    void *resp = pion_str_concat(prefix, req);
    int32_t nw = pion_tcp_write(w, cfd, resp);
    assert(nw == (int32_t)pion_str_len(resp));
    pion_tcp_close(w, cfd);
    pion_rc_dec(req);
    pion_rc_dec(prefix);
    pion_rc_dec(resp);
}

static void assert_tcp_nodelay(int32_t fd) {
    int nd = 0;
#ifdef _WIN32
    int ndl = (int)sizeof(nd);
    assert(getsockopt((SOCKET)(uintptr_t)fd, IPPROTO_TCP, TCP_NODELAY, (char *)&nd, &ndl) == 0 && nd != 0);
#else
    socklen_t ndl = (socklen_t)sizeof(nd);
    assert(getsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &nd, &ndl) == 0 && nd != 0);
#ifdef SO_NOSIGPIPE
    int nsp = 0;
    socklen_t nspl = (socklen_t)sizeof(nsp);
    assert(getsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &nsp, &nspl) == 0 && nsp != 0);
#endif
#endif
}

static void tcp_server_worker(void *env_ptr) {
    TcpServerEnv *env = (TcpServerEnv *)env_ptr;
    if (env->listen_fd < 0) {
        tcp_echo_serve(env->w, env->fixed_fd);
        pion_atomic_fetch_add(env->handled_cnt, 1);
        return;
    }
    for (int32_t i = 0; i < env->n_clients; i++) {
        int32_t cfd = pion_tcp_accept(env->w, env->listen_fd);
        assert(cfd >= 0);
        assert_tcp_nodelay(cfd);
        tcp_echo_serve(env->w, cfd);
        pion_atomic_fetch_add(env->handled_cnt, 1);
    }
}

static void tcp_client_worker(void *env_ptr) {
    TcpClientEnv *env = (TcpClientEnv *)env_ptr;
    int32_t fd = env->fixed_fd;
    if (env->port > 0) {
        void *host = pion_str_from_cstr((env->client_id & 1) ? "localhost" : "127.0.0.1", -1);
        fd = pion_tcp_connect(env->w, host, env->port);
        int err = errno;
        pion_rc_dec(host);
        if (fd < 0) {
            fprintf(stderr, "tcp_client_worker %d: connect failed errno=%d (%s)\n",
                    (int)env->client_id, err, strerror(err));
        }
        assert(fd >= 0);
        assert_tcp_nodelay(fd);
    }
    assert(fd >= 0);

    char msg_buf[32];
    snprintf(msg_buf, sizeof(msg_buf), "ping-%d-hello-pion", (int)env->client_id);
    void *req = pion_str_from_cstr(msg_buf, 17);
    int32_t nw = pion_tcp_write(env->w, fd, req);
    assert(nw == 17);

    void *sb = pion_strbuf_new(32);
    for (;;) {
        void *chunk = pion_tcp_read(env->w, fd, 64);
        if (pion_str_len(chunk) == 0) {
            pion_rc_dec(chunk);
            break;
        }
        pion_strbuf_push_str(sb, chunk);
        pion_rc_dec(chunk);
    }
    void *resp = pion_strbuf_to_str(sb);
    void *prefix = pion_str_from_cstr("echo:", 5);
    void *exp = pion_str_concat(prefix, req);
    assert(pion_str_eq(resp, exp) == 1);

    pion_tcp_close(env->w, fd);
    pion_rc_dec(req);
    pion_rc_dec(sb);
    pion_rc_dec(resp);
    pion_rc_dec(prefix);
    pion_rc_dec(exp);
    pion_atomic_fetch_add(env->ok_cnt, 1);
}

/* Probes a 127.0.0.1 TCP connection to `port` with a 200 ms non-blocking connect.
 * Returns 0 when connected (the probe is accepted and closed on lfd), or the errno
 * that stopped it (ETIMEDOUT when nothing answered within 200 ms). */
static int tcp_loopback_probe(void *w, int32_t lfd, int32_t port) {
#ifdef _WIN32
    (void)w;
    (void)lfd;
    (void)port;
    return 0;
#else
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    assert(fd >= 0);
    int fl = fcntl(fd, F_GETFL, 0);
    assert(fl >= 0 && fcntl(fd, F_SETFL, fl | O_NONBLOCK) == 0);
    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
#ifdef __APPLE__
    addr.sin_len = (uint8_t)sizeof(addr);
#endif
    addr.sin_family = AF_INET;
    addr.sin_port = htons((uint16_t)port);
    assert(inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr) == 1);
    int err = 0;
    if (connect(fd, (struct sockaddr *)&addr, (socklen_t)sizeof(addr)) != 0) {
        err = errno;
        if (err == EINPROGRESS) {
            struct pollfd pfd;
            pfd.fd = fd;
            pfd.events = POLLOUT;
            pfd.revents = 0;
            int pr;
            do {
                pr = poll(&pfd, 1, 200);
            } while (pr < 0 && errno == EINTR);
            if (pr == 0) {
                err = ETIMEDOUT;
            } else {
                socklen_t len = (socklen_t)sizeof(err);
                assert(pr > 0 && getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len) == 0);
            }
        }
    }
    close(fd);
    if (err == 0) {
        int32_t pfd = pion_tcp_accept(w, lfd);
        assert(pfd >= 0);
        pion_tcp_close(w, pfd);
    }
    return err;
#endif
}

static void test_tcp_loopback_mt(int argc, char **argv) {
    void *w = pion_world_init(argc, argv);

    /* Error path checks */
    assert(pion_tcp_local_port(w, -1) == -1);
    assert(pion_tcp_accept(w, -1) == -1);
    void *bad_host = pion_str_from_cstr("999.999.999.999", -1);
    assert(pion_tcp_connect(w, bad_host, 80) == -1);
    assert(pion_tcp_listen(w, bad_host, 0) == -1);
    pion_rc_dec(bad_host);
    void *lo_host = pion_str_from_cstr("127.0.0.1", 9);
    assert(pion_tcp_listen(w, lo_host, 70000) == -1);
    assert(pion_tcp_connect(w, lo_host, 0) == -1);
    pion_tcp_close(w, -1);
    pion_sleep_ms(w, 0);
    pion_sleep_ms(w, 1);

    /* Bind ephemeral port on 127.0.0.1 */
    int32_t lfd = pion_tcp_listen(w, lo_host, 0);
    assert(lfd >= 0);
    int32_t port = pion_tcp_local_port(w, lfd);
    assert(port > 0 && port <= 65535);

    /* Binding the same port again without SO_REUSEPORT must fail with errno preserved. */
    errno = 0;
    assert(pion_tcp_listen(w, lo_host, port) == -1);
    assert(errno == EADDRINUSE);
    pion_rc_dec(lo_host);

    const int32_t N_CLIENTS = 4;
    int probe_err = tcp_loopback_probe(w, lfd, port);
    int use_tcp = probe_err == 0;
    if (!use_tcp) {
        if (probe_err != ETIMEDOUT && probe_err != EPERM && probe_err != EACCES) {
            fprintf(stderr, "FAIL: 127.0.0.1:%d loopback probe errno=%d (%s)\n", (int)port,
                    probe_err, strerror(probe_err));
            assert(0 && "unexpected loopback TCP error");
        }
        printf("NOTE: host firewall blocks 127.0.0.1 TCP for this unsigned binary "
               "(probe errno=%d %s); running the 4-way concurrent read/write/close "
               "test over socketpair(AF_UNIX) instead\n",
               probe_err, strerror(probe_err));
    }

    int sv[4][2];
    void *handled_cnt = pion_atomic_new(0);
    void *ok_cnt = pion_atomic_new(0);
    TcpServerEnv *senvs[4];
    TcpClientEnv *cenvs[4];
    int32_t n_servers = use_tcp ? 1 : N_CLIENTS;
    for (int32_t i = 0; i < n_servers; i++) {
#ifndef _WIN32
        if (!use_tcp) {
            assert(socketpair(AF_UNIX, SOCK_STREAM, 0, sv[i]) == 0);
        }
#else
        sv[i][0] = -1;
        sv[i][1] = -1;
#endif
        senvs[i] = (TcpServerEnv *)pion_alloc((uint32_t)sizeof(TcpServerEnv), PION_TAG_STRUCT, NULL);
        senvs[i]->w = w;
        senvs[i]->listen_fd = use_tcp ? lfd : -1;
        senvs[i]->fixed_fd = use_tcp ? -1 : (int32_t)sv[i][0];
        senvs[i]->n_clients = N_CLIENTS;
        senvs[i]->handled_cnt = handled_cnt;
    }

    void *scope = pion_scope_begin();
    for (int32_t i = 0; i < n_servers; i++) {
        pion_scope_spawn(scope, tcp_server_worker, senvs[i]);
    }
    for (int32_t i = 0; i < N_CLIENTS; i++) {
        cenvs[i] = (TcpClientEnv *)pion_alloc((uint32_t)sizeof(TcpClientEnv), PION_TAG_STRUCT, NULL);
        cenvs[i]->w = w;
        cenvs[i]->port = use_tcp ? port : 0;
        cenvs[i]->fixed_fd = use_tcp ? -1 : (int32_t)sv[i][1];
        cenvs[i]->client_id = i;
        cenvs[i]->ok_cnt = ok_cnt;
        pion_scope_spawn(scope, tcp_client_worker, cenvs[i]);
    }
    pion_scope_end(scope);

    assert(pion_atomic_load(handled_cnt) == N_CLIENTS);
    assert(pion_atomic_load(ok_cnt) == N_CLIENTS);

    pion_tcp_close(w, lfd);
    for (int32_t i = 0; i < n_servers; i++) {
        pion_rc_dec(senvs[i]);
    }
    for (int32_t i = 0; i < N_CLIENTS; i++) {
        pion_rc_dec(cenvs[i]);
    }
    pion_rc_dec(handled_cnt);
    pion_rc_dec(ok_cnt);
    pion_rc_dec(w);
    if (use_tcp) {
        printf("[PASS] tcp_loopback_mt (%d concurrent TCP clients on 127.0.0.1:%d)\n",
               (int)N_CLIENTS, (int)port);
    } else {
        printf("[PASS] tcp_loopback_mt (socketpair fallback: %d concurrent read/write/close pairs)\n",
               (int)N_CLIENTS);
    }
}

/* ============================================================================
 * Non-blocking IO + kqueue/epoll event loop (deterministic: socketpair always,
 * real 127.0.0.1 TCP when the host lets this binary reach loopback)
 * ============================================================================ */

static int32_t poll_one(void *w, int32_t pfd, void *fds, void *evs, int32_t timeout_ms,
                        int32_t want_fd, int32_t *mask_out) {
    int32_t n = pion_poll_wait(w, pfd, fds, evs, 64, timeout_ms);
    assert(n >= 0 && pion_arr_len(fds) == n && pion_arr_len(evs) == n);
    *mask_out = 0;
    for (int32_t i = 0; i < n; i++) {
        if ((int32_t)pion_arr_get(fds, i) == want_fd) {
            /* kqueue's READ and WRITE filters must come back merged into one entry */
            assert(*mask_out == 0);
            *mask_out = (int32_t)pion_arr_get(evs, i);
        }
    }
    return n;
}

static void test_event_loop_nb(int argc, char **argv) {
    void *w = pion_world_init(argc, argv);
    void *fds = pion_arr_new(0, 0);
    void *evs = pion_arr_new(0, 0);
    void *sb = pion_strbuf_new(16);
    int32_t mask = 0;

    /* Error paths */
#ifdef _WIN32
    const int bad_fd = WSAENOTSOCK, invalid = WSAEINVAL;
#else
    const int bad_fd = EBADF, invalid = EINVAL;
#endif
    assert(pion_poll_ctl(w, -1, 1, 0, 1) == 0);
    assert(pion_net_last_errno(w) == bad_fd);
    assert(pion_poll_wait(w, -1, fds, evs, 8, 0) == -1);
    assert(pion_net_last_errno(w) == bad_fd);
    assert(pion_tcp_set_nonblock(w, -1, 1) == 0);
    assert(pion_net_last_errno(w) == bad_fd);
    assert(pion_tcp_accept_nb(w, -1) == -1);
    assert(pion_tcp_read_nb(w, -1, sb, 16) == -1);
    void *hello = pion_str_from_cstr("hello", 5);
    assert(pion_tcp_write_nb(w, -1, hello, 0) == -1);
    pion_poll_close(w, -1);

    int32_t pfd = pion_poll_create(w);
    assert(pfd >= 0);
    assert(pion_poll_ctl(w, pfd, 99, 0, 1) == 0);
    assert(pion_net_last_errno(w) == invalid);
    assert(pion_poll_wait(w, pfd, NULL, evs, 8, 0) == -1);
    assert(pion_net_last_errno(w) == invalid);

    /* 1. connected pair: EAGAIN, readiness, read into StringBuilder */
#ifdef _WIN32
    void *pair_lo = pion_str_from_cstr("127.0.0.1", 9);
    int32_t plfd = pion_tcp_listen(w, pair_lo, 0);
    assert(plfd >= 0);
    int32_t pport = pion_tcp_local_port(w, plfd);
    int32_t a = pion_tcp_connect(w, pair_lo, pport);
    int32_t b = pion_tcp_accept(w, plfd);
    assert(a >= 0 && b >= 0);
    pion_tcp_close(w, plfd);
    pion_rc_dec(pair_lo);
    assert(pion_tcp_set_nonblock(w, a, 1) == 1 && pion_tcp_set_nonblock(w, b, 1) == 1);
    assert(pion_tcp_set_nonblock(w, a, 0) == 1);
    assert(pion_tcp_set_nonblock(w, a, 1) == 1);
#else
    int sv[2];
    assert(socketpair(AF_UNIX, SOCK_STREAM, 0, sv) == 0);
    int32_t a = sv[0], b = sv[1];
    assert(pion_tcp_set_nonblock(w, a, 1) == 1 && pion_tcp_set_nonblock(w, b, 1) == 1);
    assert((fcntl(a, F_GETFL, 0) & O_NONBLOCK) != 0);
    assert(pion_tcp_set_nonblock(w, a, 0) == 1 && (fcntl(a, F_GETFL, 0) & O_NONBLOCK) == 0);
    assert(pion_tcp_set_nonblock(w, a, 1) == 1);
#endif
    assert(pion_tcp_write_nb(w, b, hello, 5) == 0);
    assert(pion_tcp_write_nb(w, b, hello, -1) == -1);
    assert(pion_poll_ctl(w, pfd, 1, a, 1) == 1);
    assert(poll_one(w, pfd, fds, evs, 0, a, &mask) == 0);
    assert(pion_tcp_read_nb(w, a, sb, 16) == -2);
    assert(pion_tcp_write_nb(w, b, hello, 0) == 5);
    assert(poll_one(w, pfd, fds, evs, -1, a, &mask) == 1 && (mask & 1));
    assert(pion_tcp_read_nb(w, a, sb, 0) == 5);
    assert(pion_tcp_read_nb(w, a, sb, 0) == -2);
    assert(((PionStrBuf *)sb)->len == 5 && memcmp(((PionStrBuf *)sb)->data, "hello", 5) == 0);
    assert(pion_tcp_write_nb(w, b, hello, 3) == 2); /* resume mid-string */
    assert(pion_tcp_read_nb(w, a, sb, 1) == 1 && pion_tcp_read_nb(w, a, sb, 16) == 1);
    assert(((PionStrBuf *)sb)->len == 7 && memcmp(((PionStrBuf *)sb)->data, "hellolo", 7) == 0);

    /* 1b. pion_tcp_write_buf_nb: zero-copy send from StringBuilder & Bytes + empty/invalid edges */
    void *empty_sb = pion_strbuf_new(0);
    assert(pion_tcp_write_buf_nb(w, -1, empty_sb, 0) == -1);
    assert(pion_tcp_write_buf_nb(w, b, empty_sb, -1) == -1);
    assert(pion_tcp_write_buf_nb(w, b, empty_sb, 0) == 0);
    assert(pion_tcp_write_buf_nb(w, b, NULL, 0) == -1);
    void *tx_sb = pion_strbuf_new(16);
    pion_strbuf_push_str(tx_sb, hello);
    assert(pion_tcp_write_buf_nb(w, b, tx_sb, 5) == 0);
    assert(pion_tcp_write_buf_nb(w, b, tx_sb, 1) == 4); /* "ello" */
    void *rx_sb = pion_strbuf_new(16);
    assert(pion_tcp_read_nb(w, a, rx_sb, 16) == 4);
    assert(((PionStrBuf *)rx_sb)->len == 4 && memcmp(((PionStrBuf *)rx_sb)->data, "ello", 4) == 0);
    void *tx_bytes = pion_bytes_new(4);
    pion_bytes_set(tx_bytes, 0, 'w');
    pion_bytes_set(tx_bytes, 1, 'x');
    pion_bytes_set(tx_bytes, 2, 'y');
    pion_bytes_set(tx_bytes, 3, 'z');
    assert(pion_tcp_write_buf_nb(w, b, tx_bytes, 2) == 2); /* "yz" */
    assert(pion_tcp_read_nb(w, a, rx_sb, 16) == 2);
    assert(((PionStrBuf *)rx_sb)->len == 6 && memcmp(((PionStrBuf *)rx_sb)->data, "elloyz", 6) == 0);
    /* Verify pion_tcp_read heap-fallback path (>16 KiB) as well as stack path (<=16 KiB) */
    assert(pion_tcp_write_buf_nb(w, b, tx_bytes, 0) == 4);
    void *got_bigcap = pion_tcp_read(w, a, 32768);
    assert(((PionString *)got_bigcap)->len == 4 && memcmp(((PionString *)got_bigcap)->data, "wxyz", 4) == 0);
    pion_rc_dec(got_bigcap);
    pion_rc_dec(tx_bytes);
    pion_rc_dec(rx_sb);
    pion_rc_dec(tx_sb);
    pion_rc_dec(empty_sb);

    /* 2. MOD to READ|WRITE: writable, not readable */
    assert(pion_poll_ctl(w, pfd, 2, a, 3) == 1);
    assert(poll_one(w, pfd, fds, evs, -1, a, &mask) == 1 && mask == 2);

    /* 3. Partial writes of 4 MiB drained through EV_WRITE, interleaved with reads */
    const int64_t big_len = 4 * 1024 * 1024;
    char *raw = (char *)malloc((size_t)big_len);
    assert(raw);
    for (int64_t i = 0; i < big_len; i++) raw[i] = (char)('a' + (i * 7) % 26);
    void *big = pion_str_from_cstr(raw, big_len);
    void *rsb = pion_strbuf_new(64);
    int32_t off = 0;
    int partial = 0, again = 0;
    assert(pion_poll_ctl(w, pfd, 1, b, 1) == 1);
    while (off < big_len || ((PionStrBuf *)rsb)->len < big_len) {
        int32_t n = pion_poll_wait(w, pfd, fds, evs, 64, -1);
        assert(n > 0);
        for (int32_t i = 0; i < n; i++) {
            int32_t fd = (int32_t)pion_arr_get(fds, i);
            int32_t m = (int32_t)pion_arr_get(evs, i);
            if (fd == a && (m & 2) && off < big_len) {
                int32_t wr = pion_tcp_write_nb(w, a, big, off);
                assert(wr > 0 || wr == -2);
                if (wr > 0) {
                    off += wr;
                    if (off < big_len) partial++;
                } else {
                    again++;
                }
                if (off == big_len) assert(pion_poll_ctl(w, pfd, 2, a, 1) == 1);
            }
            if (fd == b && (m & 1)) {
                int32_t rd;
                while ((rd = pion_tcp_read_nb(w, b, rsb, 16384)) > 0) {
                }
                assert(rd == -2);
            }
        }
    }
#ifndef _WIN32
    assert(partial > 0);
#endif
    assert(pion_tcp_write_nb(w, a, big, off) == 0);
    assert(((PionStrBuf *)rsb)->len == big_len && memcmp(((PionStrBuf *)rsb)->data, raw, (size_t)big_len) == 0);

    /* 4. DEL, then peer close: EOF reads 0, writes fail with -1 (no SIGPIPE) */
    assert(pion_poll_ctl(w, pfd, 3, b, 0) == 1);
    assert(pion_poll_ctl(w, pfd, 2, a, 1) == 1);
    pion_tcp_close(w, b);
    assert(poll_one(w, pfd, fds, evs, -1, a, &mask) == 1 && (mask & 1));
    assert(pion_tcp_read_nb(w, a, sb, 16) == 0);
#ifndef _WIN32
    assert(pion_tcp_write_nb(w, a, hello, 0) == -1);
#endif
    assert(pion_poll_ctl(w, pfd, 3, a, 0) == 1);
    assert(poll_one(w, pfd, fds, evs, 0, a, &mask) == 0);
#ifdef _WIN32
    assert(pion_poll_ctl(w, pfd, 2, a, 1) == 0);
    assert(pion_net_last_errno(w) == WSAEINVAL);
#endif
    pion_tcp_close(w, a);
#ifndef _WIN32
    assert(pion_poll_ctl(w, pfd, 2, a, 1) == 0);
    assert(pion_net_last_errno(w) == EBADF);
#endif

    /* 5. TCP: SO_REUSEPORT listeners, non-blocking accept, TCP_NODELAY */
    void *lo = pion_str_from_cstr("127.0.0.1", 9);
    int32_t lfd = pion_tcp_listen_reuse(w, lo, 0);
    assert(lfd >= 0);
    int32_t port = pion_tcp_local_port(w, lfd);
    assert(port > 0);
    int32_t lfd2 = pion_tcp_listen_reuse(w, lo, port);
    assert(lfd2 >= 0 && pion_tcp_local_port(w, lfd2) == port);
    pion_tcp_close(w, lfd2);
    errno = 0;
    assert(pion_tcp_listen(w, lo, port) == -1 && errno == EADDRINUSE);
#ifdef _WIN32
    int werr = pion_net_last_errno(w);
    assert(werr == WSAEADDRINUSE || werr == WSAEACCES);
#else
    assert(pion_net_last_errno(w) == EADDRINUSE);
#endif
    int use_tcp = tcp_loopback_probe(w, lfd, port) == 0;
    assert(pion_tcp_set_nonblock(w, lfd, 1) == 1);
    assert(pion_tcp_accept_nb(w, lfd) == -2);
    if (use_tcp) {
        assert(pion_poll_ctl(w, pfd, 1, lfd, 1) == 1);
        int32_t cfd = pion_tcp_connect(w, lo, port);
        assert(cfd >= 0);
        assert_tcp_nodelay(cfd);
        assert(poll_one(w, pfd, fds, evs, -1, lfd, &mask) == 1 && (mask & 1));
        int32_t afd = pion_tcp_accept_nb(w, lfd);
        assert(afd >= 0);
        assert(pion_tcp_accept_nb(w, lfd) == -2);
#ifndef _WIN32
        assert((fcntl(afd, F_GETFL, 0) & O_NONBLOCK) != 0);
#endif
        assert_tcp_nodelay(afd);
        assert(pion_poll_ctl(w, pfd, 1, afd, 1) == 1);
        void *ping = pion_str_from_cstr("ping", 4);
        assert(pion_tcp_write(w, cfd, ping) == 4);
        assert(poll_one(w, pfd, fds, evs, -1, afd, &mask) == 1 && (mask & 1));
        pion_strbuf_reset(sb);
        assert(pion_tcp_read_nb(w, afd, sb, 0) == 4);
        assert(memcmp(((PionStrBuf *)sb)->data, "ping", 4) == 0);
        assert(pion_tcp_write_nb(w, afd, hello, 0) == 5);
        void *got = pion_tcp_read(w, cfd, 64);
        assert(pion_str_eq(got, hello) == 1);
        pion_tcp_close(w, cfd);
        assert(poll_one(w, pfd, fds, evs, -1, afd, &mask) == 1 && (mask & 1));
        assert(pion_tcp_read_nb(w, afd, sb, 0) == 0);
        assert(pion_poll_ctl(w, pfd, 3, afd, 0) == 1);
        pion_tcp_close(w, afd);
        pion_rc_dec(got);
        pion_rc_dec(ping);
    }
    pion_tcp_close(w, lfd);
    pion_poll_close(w, pfd);

    free(raw);
    pion_rc_dec(big);
    pion_rc_dec(rsb);
    pion_rc_dec(lo);
    pion_rc_dec(hello);
    pion_rc_dec(sb);
    pion_rc_dec(evs);
    pion_rc_dec(fds);
    pion_rc_dec(w);
    printf("[PASS] event_loop_nb (%s; socketpair EAGAIN/merge/%d partial writes/EOF%s)\n",
#if defined(_WIN32)
           "WSAPoll",
#elif defined(__APPLE__)
           "kqueue",
#else
           "epoll",
#endif
           partial, use_tcp ? "; 127.0.0.1 TCP accept_nb/TCP_NODELAY" : "; TCP blocked by host firewall");
    (void)again;
}

static void test_short_str_and_hash_edges(void) {
    /* Exhaustively test boundary lengths 0..32 (incl. 0,1,7,8,9,15,16,17,32) across
     * slice (unaligned offsets), from_cstr, concat_n, str_eq (first/mid/last diff),
     * and map set/try_get under heavy key overlap. */
    const char *base = "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ-_";
    void *base_s = pion_str_from_cstr(base, 64);
    const int64_t lens[] = {0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 12, 15, 16, 17, 24, 31, 32};
    const int64_t offs[] = {0, 1, 3, 7, 8, 15};
    void *m = pion_map_new(0);
    int64_t seq = 1;

    for (size_t oi = 0; oi < sizeof(offs) / sizeof(offs[0]); oi++) {
        int64_t off = offs[oi];
        for (size_t li = 0; li < sizeof(lens) / sizeof(lens[0]); li++) {
            int64_t len = lens[li];
            void *sl = pion_str_slice(base_s, off, off + len);
            void *fc = pion_str_from_cstr(base + off, len);
            assert(pion_str_len(sl) == len);
            assert(pion_str_eq(sl, fc) == 1);
            assert(((PionString *)sl)->data[len] == '\0');
            assert(((PionString *)fc)->data[len] == '\0');
            if (len > 0) {
                char buf[40];
                memcpy(buf, base + off, (size_t)len);
                /* Differ at first byte */
                buf[0] ^= 1;
                void *d0 = pion_str_from_cstr(buf, len);
                assert(pion_str_eq(sl, d0) == 0);
                pion_rc_dec(d0);
                buf[0] ^= 1;
                /* Differ at last byte */
                buf[len - 1] ^= 1;
                void *d1 = pion_str_from_cstr(buf, len);
                assert(pion_str_eq(sl, d1) == 0);
                pion_rc_dec(d1);
                buf[len - 1] ^= 1;
                /* Differ at middle byte */
                buf[len / 2] ^= 1;
                void *d2 = pion_str_from_cstr(buf, len);
                assert(pion_str_eq(sl, d2) == 0);
                pion_rc_dec(d2);
            }
            /* Test concat_n with 3 short parts */
            void *parts[3] = {sl, fc, sl};
            void *cat = pion_str_concat_n(3, parts);
            assert(pion_str_len(cat) == len * 3);
            if (len > 0) {
                void *mid = pion_str_slice(cat, len, len * 2);
                assert(pion_str_eq(mid, fc) == 1);
                pion_rc_dec(mid);
            }
            pion_rc_dec(cat);

            /* Map insert & lookup */
            pion_map_set(m, sl, seq);
            int64_t got = -1;
            assert(pion_map_try_get(m, fc, &got) == 1 && got == seq);
            seq++;
            pion_rc_dec(sl);
            pion_rc_dec(fc);
        }
    }
    pion_rc_dec(m);
    pion_rc_dec(base_s);
    printf("[PASS] short_str_and_hash_edges\n");
}

#ifndef _WIN32
static int g_stdin_intr_fd = -1;
static volatile sig_atomic_t g_stdin_intr_n = 0;
/* The first signal only interrupts; the second brings the rest of the line. */
static void stdin_intr_handler(int sig) {
    (void)sig;
    if (++g_stdin_intr_n == 2 && write(g_stdin_intr_fd, "tial\n", 5) != 5) _exit(1);
}

/* Registered before the first read_line, so it runs after the runtime's own handler
 * has put the input back: another thread's read at this point must leave it there. */
static void stdin_after_exit(void) {
    char c;
    int32_t ok = 1;
    void *line = pion_world_read_line(NULL, &ok);
    _exit(ok == 0 && pion_str_len(line) == 0 && pion_world_stdin_read(&c, 1, 0) == 0 &&
          lseek(STDIN_FILENO, 0, SEEK_CUR) == 4 ? 0 : 1);
}

static void test_stdin_after_exit(void) {
    FILE *f = tmpfile();
    assert(f && fputs("one\ntwo\n", f) >= 0 && fflush(f) == 0);
    fflush(NULL);
    pid_t pid = fork();
    assert(pid >= 0);
    if (pid == 0) {
        int32_t ok = 0;
        atexit(stdin_after_exit);
        if (lseek(fileno(f), 0, SEEK_SET) != 0 || dup2(fileno(f), STDIN_FILENO) < 0) _exit(2);
        pion_rc_dec(pion_world_read_line(NULL, &ok));
        exit(ok ? 3 : 4);
    }
    int st = 0;
    assert(waitpid(pid, &st, 0) == pid && WIFEXITED(st) && WEXITSTATUS(st) == 0);
    fclose(f);
    printf("[PASS] stdin_after_exit\n");
}
#endif

static void test_p22a_systems_io(int argc, char **argv) {
    void *w = pion_world_init(argc, argv);

    /* 1. ptr_read_u8 / ptr_write_u8 / bytes_from_ptr / bytes_copy_to_ptr */
    void *p = pion_ptr_alloc(16);
    pion_ptr_write_u8(p, 0, 0);
    pion_ptr_write_u8(p, 1, 127);
    pion_ptr_write_u8(p, 2, 128);
    pion_ptr_write_u8(p, 3, 255);
    assert(pion_ptr_read_u8(p, 0) == 0);
    assert(pion_ptr_read_u8(p, 1) == 127);
    assert(pion_ptr_read_u8(p, 2) == 128);
    assert(pion_ptr_read_u8(p, 3) == 255);

    void *b = pion_bytes_from_ptr(p, 4);
    assert(pion_bytes_len(b) == 4);
    assert(pion_bytes_get(b, 0) == 0);
    assert(pion_bytes_get(b, 1) == 127);
    assert(pion_bytes_get(b, 2) == 128);
    assert(pion_bytes_get(b, 3) == 255);

    void *b0 = pion_bytes_from_ptr(p, 0);
    assert(pion_bytes_len(b0) == 0);
    pion_rc_dec(b0);

    void *dst = pion_ptr_alloc(16);
    pion_bytes_copy_to_ptr(b, 1, dst, 2);
    assert(pion_ptr_read_u8(dst, 0) == 127);
    assert(pion_ptr_read_u8(dst, 1) == 128);
    pion_ptr_free(dst);
    pion_ptr_free(p);
    pion_rc_dec(b);

    /* Bulk copies past the inline sizes: 64 KiB (medium cache) and 300000 B (past the
     * medium classes): zeroed new, from_ptr, concat, overlapping blit, copy_to_ptr. */
    static const int64_t big_lens[2] = {65536, 300000};
    for (int k = 0; k < 2; k++) {
        int64_t n = big_lens[k];
        uint8_t *src = (uint8_t *)malloc((size_t)n);
        uint8_t *out = (uint8_t *)malloc((size_t)n);
        assert(src && out);
        for (int64_t i = 0; i < n; i++) src[i] = (uint8_t)(i * 131 + 7);
        PionBytes *z = (PionBytes *)pion_bytes_new(n);
        assert(z->len == n);
        for (int64_t i = 0; i < n; i++) assert(z->data[i] == 0);
        PionBytes *fp = (PionBytes *)pion_bytes_from_ptr(src, n);
        assert(fp->len == n && memcmp(fp->data, src, (size_t)n) == 0);
        PionBytes *cat = (PionBytes *)pion_bytes_concat(fp, fp);
        assert(cat->len == 2 * n);
        assert(memcmp(cat->data, src, (size_t)n) == 0 && memcmp(cat->data + n, src, (size_t)n) == 0);
        pion_bytes_blit(fp->data, fp->len, 0, z, 0, n);
        assert(memcmp(z->data, src, (size_t)n) == 0);
        pion_bytes_blit(z->data, z->len, 0, z, 1, n - 1); /* overlapping: memmove semantics */
        assert(z->data[0] == src[0] && memcmp(z->data + 1, src, (size_t)(n - 1)) == 0);
        pion_bytes_fill(z, 0, n, 0x15a);
        for (int64_t i = 0; i < n; i++) assert(z->data[i] == 0x5a);
        pion_bytes_fill(z, 17, 123, -1);
        assert(z->data[16] == 0x5a && z->data[17] == 0xff && z->data[139] == 0xff && z->data[140] == 0x5a);
        pion_bytes_fill(z, n, 0, 0x77);
        pion_bytes_copy_to_ptr(cat, n, out, n);
        assert(memcmp(out, src, (size_t)n) == 0);
        pion_rc_dec(cat);
        pion_rc_dec(fp);
        pion_rc_dec(z);
        free(out);
        free(src);
    }

    /* pion_bytes_fill: inline normal/partial/val-mask/zero-len, OOB, NULL, and read-only mmap trap */
    {
        PionBytes *bf = (PionBytes *)pion_bytes_new(10);
        pion_bytes_fill(bf, 0, 10, 0x41);
        assert(memcmp(bf->data, "AAAAAAAAAA", 10) == 0);
        pion_bytes_fill(bf, 2, 5, 0x142);
        assert(memcmp(bf->data, "AABBBBBAAA", 10) == 0);
        pion_bytes_fill(bf, 10, 0, 0x58);
        pion_bytes_fill(bf, 0, 0, 0x58);
        assert(memcmp(bf->data, "AABBBBBAAA", 10) == 0);
        PionBytes *be = (PionBytes *)pion_bytes_new(0);
        pion_bytes_fill(be, 0, 0, 0x59);
        assert(be->len == 0);
#ifndef _WIN32
        struct { void *p; int64_t off, len; const char *msg; } fill_cases[] = {
            { bf, -1, 1, "out of bounds" },
            { bf, 0, -1, "out of bounds" },
            { bf, 11, 0, "out of bounds" },
            { bf, 6, 5, "out of bounds" },
            { bf, 4, INT64_MAX, "out of bounds" },
            { bf, INT64_MAX, 1, "out of bounds" },
            { be, 1, 0, "out of bounds" },
            { NULL, 0, 0, "out of bounds" },
        };
        for (size_t ci = 0; ci < sizeof(fill_cases) / sizeof(fill_cases[0]); ci++) {
            int ep[2];
            assert(pipe(ep) == 0);
            fflush(stdout);
            fflush(stderr);
            pid_t pid = fork();
            assert(pid >= 0);
            if (pid == 0) {
                close(ep[0]);
                if (dup2(ep[1], 2) < 0) _exit(90);
                pion_bytes_fill(fill_cases[ci].p, fill_cases[ci].off, fill_cases[ci].len, 0x5a);
                _exit(0);
            }
            close(ep[1]);
            char eb[512];
            size_t en = 0;
            for (;;) {
                ssize_t r = read(ep[0], eb + en, sizeof(eb) - 1 - en);
                if (r > 0) { en += (size_t)r; if (en == sizeof(eb) - 1) break; }
                else if (r < 0 && errno == EINTR) continue;
                else break;
            }
            eb[en] = 0;
            close(ep[0]);
            int st = 0;
            assert(waitpid(pid, &st, 0) == pid);
            assert(WIFSIGNALED(st) && WTERMSIG(st) == SIGABRT && strstr(eb, fill_cases[ci].msg));
        }
        for (int big = 0; big < 2; big++) {
            for (int flen = 0; flen < 2; flen++) {
                PionBytes *ro = (PionBytes *)pion_bytes_new(big ? 8192 : 32);
                ro->cap = -ro->len;
                int ep[2];
                assert(pipe(ep) == 0);
                fflush(stdout);
                fflush(stderr);
                pid_t pid = fork();
                assert(pid >= 0);
                if (pid == 0) {
                    close(ep[0]);
                    if (dup2(ep[1], 2) < 0) _exit(90);
                    pion_bytes_fill(ro, 0, flen ? 4 : 0, 0x5a);
                    _exit(0);
                }
                close(ep[1]);
                char eb[512];
                size_t en = 0;
                for (;;) {
                    ssize_t r = read(ep[0], eb + en, sizeof(eb) - 1 - en);
                    if (r > 0) { en += (size_t)r; if (en == sizeof(eb) - 1) break; }
                    else if (r < 0 && errno == EINTR) continue;
                    else break;
                }
                eb[en] = 0;
                close(ep[0]);
                int st = 0;
                assert(waitpid(pid, &st, 0) == pid);
                assert(WIFSIGNALED(st) && WTERMSIG(st) == SIGABRT && strstr(eb, "cannot mutate read-only mmap Bytes"));
                pion_rc_dec(ro);
            }
        }
#endif
        pion_rc_dec(be);
        pion_rc_dec(bf);
    }

    /* 2. fs_symlink / fs_lstat / fs_readlink / fs_chmod / fs_read_range_nofollow */
    char dirbuf[256];
    snprintf(dirbuf, sizeof(dirbuf), "%s/pion_rt_p22a_%lld_%lld",
             pion_test_tmpdir(), (long long)pion_test_getpid(), (long long)pion_world_clock_ms(w));
    void *dir_s = pion_str_from_cstr(dirbuf, (int64_t)strlen(dirbuf));
    assert(pion_world_fs_mkdir_p(w, dir_s) == 1);

    char fbuf[300], lbuf[300], sbuf[300];
    snprintf(fbuf, sizeof(fbuf), "%s/data.bin", dirbuf);
    snprintf(lbuf, sizeof(lbuf), "%s/sym.bin", dirbuf);
    snprintf(sbuf, sizeof(sbuf), "%s/sub", dirbuf);
    void *f_s = pion_str_from_cstr(fbuf, (int64_t)strlen(fbuf));
    void *l_s = pion_str_from_cstr(lbuf, (int64_t)strlen(lbuf));
    void *sub_s = pion_str_from_cstr(sbuf, (int64_t)strlen(sbuf));
    void *content = pion_str_from_cstr("0123456789abcdefghij", 20);
    assert(pion_world_fs_write(w, f_s, content) == 1);
    assert(pion_world_fs_mkdir_p(w, sub_s) == 1);
    assert(pion_world_fs_chmod(w, f_s, 0644) == 1);

    int32_t ok = 0;
    void *ls_file = pion_world_fs_lstat(w, f_s, &ok);
    assert(ok == 1);
    assert(strncmp(((PionString *)ls_file)->data, "file|20|0|", 10) == 0);
    pion_rc_dec(ls_file);

#ifndef _WIN32
    assert(pion_world_fs_chmod(w, f_s, 0755) == 1);
    void *ls_exec = pion_world_fs_lstat(w, f_s, &ok);
    assert(ok == 1);
    assert(strncmp(((PionString *)ls_exec)->data, "file|20|1|", 10) == 0);
    pion_rc_dec(ls_exec);
#endif

    void *ls_dir = pion_world_fs_lstat(w, sub_s, &ok);
    assert(ok == 1);
    assert(strncmp(((PionString *)ls_dir)->data, "dir|", 4) == 0);
    pion_rc_dec(ls_dir);

    void *tgt_s = pion_str_from_cstr("data.bin", 8);
#ifndef _WIN32
    assert(pion_world_fs_symlink(w, tgt_s, l_s) == 1);
    void *ls_lnk = pion_world_fs_lstat(w, l_s, &ok);
    assert(ok == 1);
    assert(strncmp(((PionString *)ls_lnk)->data, "link|", 5) == 0);
    pion_rc_dec(ls_lnk);

    void *rl = pion_world_fs_readlink(w, l_s, &ok);
    assert(ok == 1 && pion_str_eq(rl, tgt_s) == 1);
    pion_rc_dec(rl);

    /* Symlink target longer than 256 bytes (below macOS 1 KiB PATH_MAX). */
    char long_tgt[501], long_lnk[320];
    memset(long_tgt, 'a', 500);
    long_tgt[500] = '\0';
    snprintf(long_lnk, sizeof(long_lnk), "%s/long_sym", dirbuf);
    assert(symlink(long_tgt, long_lnk) == 0);
    void *ll_s = pion_str_from_cstr(long_lnk, (int64_t)strlen(long_lnk));
    void *lt_s = pion_str_from_cstr(long_tgt, 500);
    void *rl_long = pion_world_fs_readlink(w, ll_s, &ok);
    assert(ok == 1 && pion_str_eq(rl_long, lt_s) == 1);
    pion_rc_dec(rl_long);
    pion_rc_dec(lt_s);
    pion_rc_dec(ll_s);
    assert(unlink(long_lnk) == 0);

    /* pion_fs_canon_path: symlink, dangling symlink, nonexistent dir + '..', cycle -> NULL & empty */
    char *cp_f = pion_fs_canon_path(fbuf);
    char *cp_l = pion_fs_canon_path(lbuf);
    assert(cp_f != NULL && cp_l != NULL && strcmp(cp_f, cp_l) == 0);
    free(cp_f);
    free(cp_l);
    assert(pion_fs_canon_path("") == NULL);

    char dlink[320], dne[320], bypass[340], cyca[320], cycb[320];
    snprintf(dlink, sizeof(dlink), "%s/dlink.mjs", dirbuf);
    snprintf(dne, sizeof(dne), "%s/nonexistent.mjs", dirbuf);
    assert(symlink("nonexistent.mjs", dlink) == 0);
    char *cp_dl = pion_fs_canon_path(dlink);
    char *cp_dne = pion_fs_canon_path(dne);
    assert(cp_dl != NULL && cp_dne != NULL && strcmp(cp_dl, cp_dne) == 0);
    free(cp_dl);
    free(cp_dne);

    snprintf(bypass, sizeof(bypass), "%s/nope/../sym.bin", dirbuf);
    char *cp_bp = pion_fs_canon_path(bypass);
    char *cp_real_f = pion_fs_canon_path(fbuf);
    assert(cp_bp != NULL && cp_real_f != NULL && strcmp(cp_bp, cp_real_f) == 0);
    free(cp_bp);
    free(cp_real_f);

    /* Non-existent dir + '..' followed by directory symlink + '..' must resolve the symlink first */
    char hop_sub[340], hop_lnk[340], hop_in[380], hop_exp[340];
    snprintf(hop_sub, sizeof(hop_sub), "%s/sub/inner", dirbuf);
    void *hop_sub_s = pion_str_from_cstr(hop_sub, (int64_t)strlen(hop_sub));
    assert(pion_world_fs_mkdir_p(w, hop_sub_s) == 1);
    pion_rc_dec(hop_sub_s);
    snprintf(hop_lnk, sizeof(hop_lnk), "%s/hop", dirbuf);
    assert(symlink(hop_sub, hop_lnk) == 0);
    snprintf(hop_in, sizeof(hop_in), "%s/nope/../hop/../out.mjs", dirbuf);
    snprintf(hop_exp, sizeof(hop_exp), "%s/sub/out.mjs", dirbuf);
    char *cp_hop_in = pion_fs_canon_path(hop_in);
    char *cp_hop_exp = pion_fs_canon_path(hop_exp);
    assert(cp_hop_in != NULL && cp_hop_exp != NULL && strcmp(cp_hop_in, cp_hop_exp) == 0);
    free(cp_hop_in);
    free(cp_hop_exp);
    assert(unlink(hop_lnk) == 0);
    assert(rmdir(hop_sub) == 0);

    snprintf(cyca, sizeof(cyca), "%s/cyc_a", dirbuf);
    snprintf(cycb, sizeof(cycb), "%s/cyc_b", dirbuf);
    assert(symlink("cyc_b", cyca) == 0);
    assert(symlink("cyc_a", cycb) == 0);
    assert(pion_fs_canon_path(cyca) == NULL);
    assert(unlink(dlink) == 0);
    assert(unlink(cyca) == 0);
    assert(unlink(cycb) == 0);
#else
    char jbuf[320], jcmd[768];
    snprintf(jbuf, sizeof(jbuf), "%s\\junc_sub", dirbuf);
    for (char *q = jbuf; *q; q++) {
        if (*q == '/') *q = '\\';
    }
    char sub_win[300];
    snprintf(sub_win, sizeof(sub_win), "%s", sbuf);
    for (char *q = sub_win; *q; q++) {
        if (*q == '/') *q = '\\';
    }
    snprintf(jcmd, sizeof(jcmd), "cmd /c mklink /J \"%s\" \"%s\" >nul 2>&1", jbuf, sub_win);
    assert(system(jcmd) == 0);
    void *j_s = pion_str_from_cstr(jbuf, (int64_t)strlen(jbuf));
    void *rl_j = pion_world_fs_readlink(w, j_s, &ok);
    assert(ok == 1 && pion_str_len(rl_j) > 0);
    assert(strstr(((PionString *)rl_j)->data, "sub") != NULL);
    pion_rc_dec(rl_j);
    char *cli_rl_j = pion_fs_readlink(jbuf);
    assert(cli_rl_j != NULL && strstr(cli_rl_j, "sub") != NULL);
    free(cli_rl_j);
    char *cli_rl_dir = pion_fs_readlink(sub_win);
    assert(cli_rl_dir == NULL);
    void *rl_dir = pion_world_fs_readlink(w, sub_s, &ok);
    assert(ok == 0 && pion_str_len(rl_dir) > 0);
    pion_rc_dec(rl_dir);

    /* Short-name parent must NOT make ordinary dir look like a reparse point,
       while pion_fs_canon_path must canonicalize short-name, junction, relative & drive-root paths identically */
    wchar_t sub_w[320], short_w[320];
    int sub_wl = MultiByteToWideChar(CP_UTF8, 0, sub_win, -1, sub_w, 320);
    if (sub_wl > 0) {
        DWORD swl = GetShortPathNameW(sub_w, short_w, 320);
        if (swl > 0 && swl < 320) {
            char short_u8[320];
            int su8 = WideCharToMultiByte(CP_UTF8, 0, short_w, (int)swl, short_u8, 319, NULL, NULL);
            if (su8 > 0) {
                short_u8[su8] = '\0';
                void *short_s = pion_str_from_cstr(short_u8, (int64_t)su8);
                void *rl_short = pion_world_fs_readlink(w, short_s, &ok);
                assert(ok == 0);
                pion_rc_dec(rl_short);
                char *cp_short = pion_fs_canon_path(short_u8);
                char *cp_sub = pion_fs_canon_path(sub_win);
                assert(cp_short != NULL && cp_sub != NULL && strcmp(cp_short, cp_sub) == 0);
                free(cp_short);
                free(cp_sub);
                pion_rc_dec(short_s);
            }
        }
    }
    char *cp_junc = pion_fs_canon_path(jbuf);
    char *cp_real = pion_fs_canon_path(sub_win);
    assert(cp_junc != NULL && cp_real != NULL && strcmp(cp_junc, cp_real) == 0);
    if (strlen(cp_real) >= 3 && cp_real[1] == ':') {
        char *cp_drel = pion_fs_canon_path(cp_real + 2);
        assert(cp_drel != NULL && strlen(cp_drel) > 0);
        free(cp_drel);
    }
    free(cp_junc);
    free(cp_real);
    pion_rc_dec(j_s);
    snprintf(jcmd, sizeof(jcmd), "cmd /c rmdir \"%s\" >nul 2>&1", jbuf);
    (void)system(jcmd);
#endif

    void *rl_err = pion_world_fs_readlink(w, f_s, &ok);
    assert(ok == 0 && pion_str_len(rl_err) > 0);
    pion_rc_dec(rl_err);

    /* fs_read_range_nofollow: normal, symlink reject, wrong size reject */
    void *rng = pion_world_fs_read_range_nofollow(w, f_s, 5, 10, 20, &ok);
    assert(ok == 1 && pion_bytes_len(rng) == 10);
    void *rng_s = pion_bytes_to_str(rng);
    void *want_s = pion_str_from_cstr("56789abcde", 10);
    assert(pion_str_eq(rng_s, want_s) == 1);
    pion_rc_dec(want_s);
    pion_rc_dec(rng_s);
    pion_rc_dec(rng);

#ifndef _WIN32
    void *rng_sym = pion_world_fs_read_range_nofollow(w, l_s, 0, 4, 20, &ok);
    assert(ok == 0 && strcmp(((PionString *)rng_sym)->data, "changed") == 0);
    pion_rc_dec(rng_sym);
#endif

    void *rng_sz = pion_world_fs_read_range_nofollow(w, f_s, 0, 4, 19, &ok);
    assert(ok == 0 && strcmp(((PionString *)rng_sz)->data, "changed") == 0);
    pion_rc_dec(rng_sz);

    /* 3. pion_world_exec_capture_bytes with NUL bytes and silenced stderr */
    void *argv_arr = pion_arr_new(4, 1);
    void *a0 = pion_str_from_cstr(PION_TEST_SH, (int64_t)strlen(PION_TEST_SH));
    void *a1 = pion_str_from_cstr("-c", 2);
    void *a2 = pion_str_from_cstr("printf 'a\\000b\\377'; echo err >&2", 33);
    pion_arr_push(argv_arr, (int64_t)(uintptr_t)a0);
    pion_arr_push(argv_arr, (int64_t)(uintptr_t)a1);
    pion_arr_push(argv_arr, (int64_t)(uintptr_t)a2);
    int32_t ec = -1;
    void *cap_b = pion_world_exec_capture_bytes(w, argv_arr, &ec);
    assert(ec == 0 && pion_bytes_len(cap_b) == 4);
    assert(pion_bytes_get(cap_b, 0) == 'a');
    assert(pion_bytes_get(cap_b, 1) == 0);
    assert(pion_bytes_get(cap_b, 2) == 'b');
    assert(pion_bytes_get(cap_b, 3) == 255);
    pion_rc_dec(cap_b);
    pion_rc_dec(a0);
    pion_rc_dec(a1);
    pion_rc_dec(a2);
    pion_rc_dec(argv_arr);

    /* 3b. Empty-argv & missing-binary contract across exec / capture / capture_bytes */
    void *empty_argv = pion_arr_new(0, 1);
    assert(pion_world_exec(w, empty_argv) == -1);
    ec = 99;
    void *emp_s = pion_world_exec_capture(w, empty_argv, &ec);
    assert(ec == -1 && pion_str_len(emp_s) == 0);
    pion_rc_dec(emp_s);
    ec = 99;
    void *emp_b = pion_world_exec_capture_bytes(w, empty_argv, &ec);
    assert(ec == -1 && pion_bytes_len(emp_b) == 0);
    pion_rc_dec(emp_b);
    pion_rc_dec(empty_argv);

    void *miss_argv = pion_arr_new(1, 1);
    void *miss_bin = pion_str_from_cstr("__pion_nonexistent_exec_cmd_w5__", -1);
    pion_arr_push(miss_argv, (int64_t)(uintptr_t)miss_bin);
    assert(pion_world_exec(w, miss_argv) == 127);
    ec = 0;
    void *miss_s = pion_world_exec_capture(w, miss_argv, &ec);
    assert(ec == 127 && pion_str_len(miss_s) == 0);
    pion_rc_dec(miss_s);
    ec = 0;
    void *miss_b = pion_world_exec_capture_bytes(w, miss_argv, &ec);
    assert(ec == 127 && pion_bytes_len(miss_b) == 0);
    pion_rc_dec(miss_b);
    pion_rc_dec(miss_bin);
    pion_rc_dec(miss_argv);

    /* 4. pion_world_read_line via redirected stdin pipe (CRLF, empty line, long line, EOF) */
#ifdef _WIN32
    int saved_stdin = _dup(0);
    assert(saved_stdin >= 0);
    int rpipe[2];
    assert(_pipe(rpipe, 8192, _O_BINARY) == 0);
    const char *p1 = "hello\r\n\n";
    assert(_write(rpipe[1], p1, (unsigned int)strlen(p1)) == (int)strlen(p1));
    char longbuf[5000];
    memset(longbuf, 'x', sizeof(longbuf));
    assert(_write(rpipe[1], longbuf, (unsigned int)sizeof(longbuf)) == (int)sizeof(longbuf));
    _close(rpipe[1]);
    assert(_dup2(rpipe[0], 0) >= 0);
    _close(rpipe[0]);
#else
    int saved_stdin = dup(STDIN_FILENO);
    assert(saved_stdin >= 0);
    int rpipe[2];
    assert(pipe(rpipe) == 0);
    const char *p1 = "hello\r\n\n";
    assert(write(rpipe[1], p1, strlen(p1)) == (ssize_t)strlen(p1));
    char longbuf[5000];
    memset(longbuf, 'x', sizeof(longbuf));
    assert(write(rpipe[1], longbuf, sizeof(longbuf)) == (ssize_t)sizeof(longbuf));
    close(rpipe[1]);
    assert(dup2(rpipe[0], STDIN_FILENO) >= 0);
    close(rpipe[0]);
#endif

    void *ln1 = pion_world_read_line(w, &ok);
    assert(ok == 1 && pion_str_len(ln1) == 5 && strcmp(((PionString *)ln1)->data, "hello") == 0);
    pion_rc_dec(ln1);

    void *ln2 = pion_world_read_line(w, &ok);
    assert(ok == 1 && pion_str_len(ln2) == 0);
    pion_rc_dec(ln2);

    void *ln3 = pion_world_read_line(w, &ok);
    assert(ok == 1 && pion_str_len(ln3) == 5000);
    pion_rc_dec(ln3);

    void *ln4 = pion_world_read_line(w, &ok);
    assert(ok == 0 && pion_str_len(ln4) == 0);
    pion_rc_dec(ln4);

#ifndef _WIN32
    /* The end of input stays the end until a read finds more: neither a non-sticky read
     * that sees the end again nor a failed one forgets it. A signal in the middle of a
     * line (no SA_RESTART) neither ends nor loses it. */
    int ipipe[2];
    char plus[2] = {0};
    assert(pion_world_stdin_read(plus, 1, 0) == 0);
    assert(pipe(ipipe) == 0 && write(ipipe[1], "+\npar", 5) == 5);
    assert(dup2(ipipe[1], STDIN_FILENO) >= 0 && pion_world_stdin_read(plus, 1, 0) == -1);
    assert(dup2(ipipe[0], STDIN_FILENO) >= 0);
    void *ln5 = pion_world_read_line(w, &ok);
    assert(ok == 0);
    pion_rc_dec(ln5);
    assert(pion_world_stdin_read(plus, 1, 1) == 0);
    assert(pion_world_stdin_read(plus, 2, 0) == 2 && memcmp(plus, "+\n", 2) == 0);
    g_stdin_intr_fd = ipipe[1];
    struct sigaction intr_sa, intr_old;
    memset(&intr_sa, 0, sizeof(intr_sa));
    intr_sa.sa_handler = stdin_intr_handler;
    assert(sigaction(SIGALRM, &intr_sa, &intr_old) == 0);
    struct itimerval soon = {{0, 20000}, {0, 20000}};
    assert(setitimer(ITIMER_REAL, &soon, NULL) == 0);
    void *ln6 = pion_world_read_line(w, &ok);
    assert(ok == 1 && strcmp(((PionString *)ln6)->data, "partial") == 0);
    pion_rc_dec(ln6);
    memset(&soon, 0, sizeof(soon));
    assert(setitimer(ITIMER_REAL, &soon, NULL) == 0);
    assert(sigaction(SIGALRM, &intr_old, NULL) == 0);
    close(ipipe[0]);
    close(ipipe[1]);
#endif

#ifdef _WIN32
    assert(_dup2(saved_stdin, 0) >= 0);
    _close(saved_stdin);
#else
    assert(dup2(saved_stdin, STDIN_FILENO) >= 0);
    close(saved_stdin);
#endif

#ifndef _WIN32
    assert(pion_world_fs_remove(w, l_s) == 1);
#endif
    assert(pion_world_fs_remove(w, f_s) == 1);
    assert(pion_test_rmdir(sbuf) == 0);
    assert(pion_test_rmdir(dirbuf) == 0);
    pion_rc_dec(tgt_s);
    pion_rc_dec(content);
    pion_rc_dec(sub_s);
    pion_rc_dec(l_s);
    pion_rc_dec(f_s);
    pion_rc_dec(dir_s);
    pion_rc_dec(w);
    printf("[PASS] p22a_systems_io\n");
}

static void st_frozen_mt_worker(void *arg) {
    void *ch = *(void **)arg;
    int64_t v = 0;
    while (pion_chan_recv(ch, &v)) {
        void *obj = (void *)(uintptr_t)v;
        assert(((uint64_t *)obj)[0] == 0xCAFEBABEULL);
        pion_rc_dec(obj);
    }
}

static void st_frozen_mt_env_drop(void *p) {
    void **env = (void **)p;
    pion_rc_dec(*env);
}

static void record_unique_ptr(void **seen, int *count, int max_seen, void *p) {
    int limit = (*count < max_seen) ? *count : max_seen;
    for (int k = 0; k < limit; k++) {
        if (seen[k] == p) return;
    }
    if (*count < max_seen) {
        seen[*count] = p;
    }
    (*count)++;
}

static void test_st_frozen_slab_recycle(void) {
    /* Must run while still in single-thread mode (g_pion_mt == 0) */
    assert(pion_mt_flag == 0);

    void *obj_seen[8];
    void *arr_seen[8];
    void *med_seen[8];
    int obj_uniq = 0, arr_uniq = 0, med_uniq = 0;

    for (int i = 0; i < 50000; i++) {
        void *obj = pion_alloc_uninit(48u, PION_TAG_STRUCT, NULL);
        ((uint64_t *)obj)[0] = (uint64_t)i;
        void *arr = pion_arr_new(8, 0);
        pion_arr_push(arr, (int64_t)i);
        void *med = pion_arr_new(4096, 0); /* 32 KB backing buffer */
        pion_arr_push(med, (int64_t)i);

        if (i >= 10) {
            record_unique_ptr(obj_seen, &obj_uniq, 8, obj);
            record_unique_ptr(arr_seen, &arr_uniq, 8, ((PionArray *)arr)->data);
            record_unique_ptr(med_seen, &med_uniq, 8, ((PionArray *)med)->data);
        }

        pion_rc_freeze(obj);
        pion_rc_freeze(arr);
        pion_rc_freeze(med);

        pion_rc_dec(obj);
        pion_rc_dec(arr);
        pion_rc_dec(med);
    }

#if !defined(__SANITIZE_ADDRESS__)
#if defined(__has_feature)
#if !__has_feature(address_sanitizer)
    assert(obj_uniq >= 1 && obj_uniq <= 4);
    assert(arr_uniq >= 1 && arr_uniq <= 4);
    assert(med_uniq >= 1 && med_uniq <= 4);
#endif
#else
    assert(obj_uniq >= 1 && obj_uniq <= 4);
    assert(arr_uniq >= 1 && arr_uniq <= 4);
    assert(med_uniq >= 1 && med_uniq <= 4);
#endif
#endif

    /* Transition ST -> MT (g_pion_mt = 1) right after ST frozen slab recycling
     * and verify cross-thread frozen slab release under ASan + TSan. */
    void *pre_objs[32];
    for (int i = 0; i < 32; i++) {
        pre_objs[i] = pion_alloc_uninit(48u, PION_TAG_STRUCT, NULL);
        ((uint64_t *)pre_objs[i])[0] = 0xCAFEBABEULL;
        pion_rc_freeze(pre_objs[i]);
    }
    void *ch = pion_chan_new(64, 1);
    void *sc = pion_scope_begin();
    void **env = (void **)pion_alloc((uint32_t)sizeof(void *), PION_TAG_STRUCT, st_frozen_mt_env_drop);
    pion_rc_inc(ch);
    *env = ch;
    pion_scope_spawn(sc, st_frozen_mt_worker, env);
    pion_rc_dec(env);
    for (int i = 0; i < 32; i++) {
        pion_chan_send(ch, (int64_t)(uintptr_t)pre_objs[i]);
        pion_rc_dec(pre_objs[i]);
    }
    for (int i = 0; i < 32; i++) {
        void *mt_obj = pion_alloc_uninit(48u, PION_TAG_STRUCT, NULL);
        ((uint64_t *)mt_obj)[0] = 0xCAFEBABEULL;
        pion_chan_send(ch, (int64_t)(uintptr_t)mt_obj);
        pion_rc_dec(mt_obj);
    }
    pion_chan_close(ch);
    pion_scope_end(sc);
    pion_rc_dec(ch);
    printf("[PASS] st_frozen_slab_recycle (50k ST frozen uniq: slab=%d arr=%d med32k=%d + ST->MT handoff)\n",
           obj_uniq, arr_uniq, med_uniq);
}

static void test_p57b_hot_str_and_split(void) {
    /* 1. pion_str_slice: 0B / 1B / 2..16B / >16B */
    void *base = pion_str_from_cstr("abcdefghijklmnopqrstuvwxyz0123456789", 36);
    void *s0 = pion_str_slice(base, 5, 5);
    assert(pion_str_len(s0) == 0 && strcmp(((PionString *)s0)->data, "") == 0);
    void *s1 = pion_str_slice(base, 3, 4);
    assert(pion_str_len(s1) == 1 && strcmp(((PionString *)s1)->data, "d") == 0);
    for (int len = 2; len <= 16; len++) {
        void *sk = pion_str_slice(base, 2, 2 + len);
        assert(pion_str_len(sk) == len);
        assert(memcmp(((PionString *)sk)->data, "cdefghijklmnopqrstuvwxyz", (size_t)len) == 0);
        assert(((PionString *)sk)->data[len] == '\0');
        pion_rc_dec(sk);
    }
    void *slong = pion_str_slice(base, 0, 26);
    assert(pion_str_len(slong) == 26 && strcmp(((PionString *)slong)->data, "abcdefghijklmnopqrstuvwxyz") == 0);
    pion_rc_dec(s0);
    pion_rc_dec(s1);
    pion_rc_dec(slong);
    pion_rc_dec(base);

    /* 2. pion_int_to_str: 0 / single digit / negative / INT64_MIN / INT64_MAX */
    struct { int64_t v; const char *exp; } icases[] = {
        { 0, "0" },
        { 7, "7" },
        { -9, "-9" },
        { -123456, "-123456" },
        { INT64_MIN, "-9223372036854775808" },
        { INT64_MAX, "9223372036854775807" },
    };
    for (size_t i = 0; i < sizeof(icases) / sizeof(icases[0]); i++) {
        void *si = pion_int_to_str(icases[i].v);
        assert(strcmp(((PionString *)si)->data, icases[i].exp) == 0);
        assert(pion_str_len(si) == (int64_t)strlen(icases[i].exp));
        pion_rc_dec(si);
    }

    /* 3. pion_str_concat: empty / NULL / short / long */
    void *emp = pion_str_from_cstr("", 0);
    void *sh1 = pion_str_from_cstr("foo", 3);
    void *sh2 = pion_str_from_cstr("bar!", 4);
    void *lg1 = pion_str_from_cstr("0123456789abcdef0123456789abcdef", 32);
    void *c_null = pion_str_concat(NULL, NULL);
    assert(pion_str_len(c_null) == 0 && strcmp(((PionString *)c_null)->data, "") == 0);
    void *c_emp = pion_str_concat(emp, sh1);
    assert(strcmp(((PionString *)c_emp)->data, "foo") == 0);
    void *c_sh = pion_str_concat(sh1, sh2);
    assert(strcmp(((PionString *)c_sh)->data, "foobar!") == 0);
    void *c_lg = pion_str_concat(lg1, sh2);
    assert(pion_str_len(c_lg) == 36 && strcmp(((PionString *)c_lg)->data, "0123456789abcdef0123456789abcdefbar!") == 0);
    pion_rc_dec(c_null);
    pion_rc_dec(c_emp);
    pion_rc_dec(c_sh);
    pion_rc_dec(c_lg);
    pion_rc_dec(emp);
    pion_rc_dec(sh1);
    pion_rc_dec(sh2);
    pion_rc_dec(lg1);

    /* 4. pion_str_split: >8KB multi-separator & >8KB zero-separator */
    size_t big_n = 12000;
    char *buf = (char *)malloc(big_n);
    assert(buf != NULL);
    for (size_t i = 0; i < big_n; i++) {
        buf[i] = (i % 5 == 4) ? ',' : (char)('a' + (i % 26));
    }
    void *big_multi = pion_str_from_cstr(buf, (int64_t)big_n);
    void *sep_comma = pion_str_from_cstr(",", 1);
    void *parts_multi = pion_str_split(big_multi, sep_comma);
    assert(pion_arr_len(parts_multi) == (int64_t)(big_n / 5 + 1));
    assert(((PionArray *)parts_multi)->cap >= pion_arr_len(parts_multi));
    pion_rc_dec(parts_multi);
    pion_rc_dec(big_multi);

    memset(buf, 'z', big_n);
    void *big_none = pion_str_from_cstr(buf, (int64_t)big_n);
    void *parts_none = pion_str_split(big_none, sep_comma);
    assert(pion_arr_len(parts_none) == 1);
    void *only = (void *)(uintptr_t)pion_arr_get(parts_none, 0);
    assert(pion_str_len(only) == (int64_t)big_n);
    pion_rc_dec(parts_none);
    pion_rc_dec(big_none);
    pion_rc_dec(sep_comma);
    free(buf);

    /* 5. pion_arr_new slab bump & recycle */
    void *arrs[64];
    for (int i = 0; i < 64; i++) {
        arrs[i] = pion_arr_new(4, 0);
        pion_arr_push(arrs[i], (int64_t)i * 3);
        assert(pion_arr_get(arrs[i], 0) == (int64_t)i * 3);
    }
    for (int i = 0; i < 64; i++) {
        pion_rc_dec(arrs[i]);
    }
    for (int i = 0; i < 64; i++) {
        void *a = pion_arr_new(4, 0);
        pion_arr_push(a, (int64_t)i + 100);
        assert(pion_arr_get(a, 0) == (int64_t)i + 100);
        pion_rc_dec(a);
    }
    printf("[PASS] p57b_hot_str_and_split\n");
}

static void *g_hint_fin_map;
static void *g_hint_fin_key;
static int g_hint_fin_lookup;

static void hint_fin_cb(void *p) {
    (void)p;
    if (g_hint_fin_lookup) {
        int64_t v = 0;
        (void)pion_map_try_get(g_hint_fin_map, g_hint_fin_key, &v);
    }
}

static void check_map_hint_sibling_finalizer(int is_array, int lookup) {
    g_hint_fin_lookup = lookup;
    void *m = pion_map_new(0);
    void *seed = pion_str_from_cstr("seed-entry-000", 14);
    pion_map_set(m, seed, 1);
    pion_rc_dec(seed);
    void *res = pion_alloc(8, PION_TAG_STRUCT, hint_fin_cb);
    void *key = pion_str_from_cstr("victim-key-0001", 15);
    g_hint_fin_map = m;
    g_hint_fin_key = key;
    uintptr_t old = (uintptr_t)key;
    if (is_array) {
        void *arr = pion_arr_new(2, 1);
        pion_arr_push(arr, (int64_t)(uintptr_t)res);
        pion_arr_push(arr, (int64_t)(uintptr_t)key);
        pion_rc_dec(res);
        pion_rc_dec(key);
        pion_rc_dec(arr);
    } else {
        void **box = (void **)pion_alloc(
            16, (uint16_t)(PION_TAG_STRUCT | PION_FLAG_DROP_MASK), (PionDropFn)(uintptr_t)3u);
        box[0] = res;
        box[1] = key;
        pion_rc_dec(box);
    }
    void *k2 = NULL;
    void *hold[64];
    int n = 0;
    for (; n < 64; n++) {
        void *s = pion_str_from_cstr("other-key-00002", 15);
        if ((uintptr_t)s == old) {
            k2 = s;
            break;
        }
        hold[n] = s;
    }
#if !defined(__SANITIZE_ADDRESS__) && !defined(PION_TEST_NO_SLAB)
#if defined(__has_feature)
#if !__has_feature(address_sanitizer)
    assert(k2 != NULL);
#endif
#else
    assert(k2 != NULL);
#endif
#endif
    if (k2) {
        pion_map_set(m, k2, 42);
        void *k3 = pion_str_from_cstr("other-key-00002", 15);
        int64_t v = -1;
        assert(pion_map_try_get(m, k3, &v) == 1 && v == 42);
        pion_rc_dec(k3);
        pion_rc_dec(k2);
    }
    while (n > 0) pion_rc_dec(hold[--n]);
    pion_rc_dec(m);
}

static void test_p61b_map_hint_hit_miss_aba(void) {
    /* 1. try_get hit -> set in-place update (Int and String obj RC) */
    void *mi = pion_map_new(0);
    void *k1 = pion_str_from_cstr("w12345", 6);
    pion_map_set(mi, k1, 10);
    int64_t v = 0;
    assert(pion_map_try_get(mi, k1, &v) == 1 && v == 10);
    pion_map_set(mi, k1, 42);
    assert(pion_map_get(mi, k1) == 42);
    assert(pion_map_len(mi) == 1);

    void *ms = pion_map_new(1);
    void *v1 = pion_str_from_cstr("val_one", 7);
    void *v2 = pion_str_from_cstr("val_two", 7);
    pion_map_set(ms, k1, (int64_t)(uintptr_t)v1);
    assert(pion_map_try_get(ms, k1, &v) == 1 && (void *)(uintptr_t)v == v1);
    pion_map_set(ms, k1, (int64_t)(uintptr_t)v2);
    assert((void *)(uintptr_t)pion_map_get(ms, k1) == v2);
    pion_rc_dec(v1);
    pion_rc_dec(v2);
    pion_rc_dec(ms);

    /* 2. try_get miss -> immediate set insert across grow boundary (cap=16 -> 32 -> 64) */
    char kbuf[32];
    for (int i = 0; i < 40; i++) {
        int n = snprintf(kbuf, sizeof(kbuf), "k_%02d", i);
        void *ki = pion_str_from_cstr(kbuf, n);
        assert(pion_map_try_get(mi, ki, &v) == 0);
        pion_map_set(mi, ki, (int64_t)(i * 7 + 1));
        assert(pion_map_get(mi, ki) == (int64_t)(i * 7 + 1));
        pion_rc_dec(ki);
    }
    assert(pion_map_len(mi) == 41);

    /* 3. ABA stress: try_get(m, s1), destroy s1, reallocate same-size s2 (reusing slab addr) */
    void *s1_orig = pion_str_from_cstr("alpha7", 6);
    pion_map_set(mi, s1_orig, 111);
    pion_rc_dec(s1_orig);

    int reused_addr = 0;
    for (int iter = 0; iter < 64; iter++) {
        void *s1 = pion_str_from_cstr("alpha7", 6);
        uintptr_t addr1 = (uintptr_t)s1;
        assert(pion_map_try_get(mi, s1, &v) == 1 && v == 111);
        pion_rc_dec(s1); /* triggers pion_destroy -> must invalidate g_map_hint */

        int n = snprintf(kbuf, sizeof(kbuf), "beta%02d", iter);
        void *s2 = pion_str_from_cstr(kbuf, n);
        if ((uintptr_t)s2 == addr1) reused_addr++;
        pion_map_set(mi, s2, 999 + iter);
        assert(pion_map_get(mi, s2) == 999 + iter);

        void *s1_copy = pion_str_from_cstr("alpha7", 6);
        assert(pion_map_get(mi, s1_copy) == 111);
        pion_rc_dec(s1_copy);
        pion_rc_dec(s2);
    }
    (void)reused_addr;

    /* 4. remove / clear followed immediately by set / get must not use stale hint */
    void *kr = pion_str_from_cstr("rmkey", 5);
    pion_map_set(mi, kr, 77);
    assert(pion_map_try_get(mi, kr, &v) == 1 && v == 77);
    pion_map_remove(mi, kr);
    assert(pion_map_try_get(mi, kr, &v) == 0);
    pion_map_set(mi, kr, 88);
    assert(pion_map_get(mi, kr) == 88);

    assert(pion_map_try_get(mi, kr, &v) == 1 && v == 88);
    pion_map_clear(mi);
    assert(pion_map_len(mi) == 0);
    assert(pion_map_try_get(mi, kr, &v) == 0);
    pion_map_set(mi, kr, 99);
    assert(pion_map_get(mi, kr) == 99);

    /* 5. DROP_MASK leaf child invalidates map_hint (tests ST leaf-free in pion_rc_mask*). */
    {
        void *dk = pion_str_from_cstr("drop_mask_key", 13);
        assert(pion_map_try_get(mi, dk, &v) == 0); /* caches (mi, dk) in map_hint */
        void *box = pion_box4_r((uint64_t)(uintptr_t)dk, 0, 0, 0, 0x0014u);
        pion_rc_dec(box); /* sole ref: frees dk via DROP_MASK leaf path -> invalidates map_hint */
        void *dk2 = pion_str_from_cstr("other_key_123", 13);
        pion_map_set(mi, dk2, 654);
        assert(pion_map_get(mi, dk2) == 654);
        void *dk_copy = pion_str_from_cstr("drop_mask_key", 13);
        assert(pion_map_try_get(mi, dk_copy, &v) == 0);
        pion_rc_dec(dk_copy);
        pion_rc_dec(dk2);
    }

    /* 5b. Sibling finalizer doing a Map lookup must not leave map_hint dangling
     * when a subsequent leaf child (DROP_MASK struct or Array[Obj]) is freed. */
    check_map_hint_sibling_finalizer(0, 0);
    check_map_hint_sibling_finalizer(0, 1);
    check_map_hint_sibling_finalizer(1, 0);
    check_map_hint_sibling_finalizer(1, 1);

    /* 6. Short string keys (lengths 0..24) exercise the 9..16 B hash fast path. */
    {
        void *ms = pion_map_new(0);
        void *ks[25];
        char sbuf[32];
        for (int len = 0; len <= 24; len++) {
            for (int j = 0; j < len; j++) sbuf[j] = (char)('a' + ((len * 7 + j) % 26));
            ks[len] = pion_str_from_cstr(sbuf, len);
            pion_map_set(ms, ks[len], (int64_t)(len * 100 + 17));
        }
        for (int len = 0; len <= 24; len++) {
            for (int j = 0; j < len; j++) sbuf[j] = (char)('a' + ((len * 7 + j) % 26));
            void *dup = pion_str_from_cstr(sbuf, len);
            assert(pion_map_try_get(ms, dup, &v) == 1 && v == (int64_t)(len * 100 + 17));
            pion_rc_dec(dup);
            pion_rc_dec(ks[len]);
        }
        pion_rc_dec(ms);
    }

    pion_rc_dec(kr);
    pion_rc_dec(k1);
    pion_rc_dec(mi);
    printf("[PASS] p61b_map_hint_hit_miss_aba\n");
}

static void test_p71c_hashdos_bit63_noncollision(void) {
    /* Construct 4096 bit-63 multi-collision keys (k=12 pairs of 16-byte blocks = 192B each).
     * Under the old `h ^= w; h *= K; h ^= h >> 32`, all 4096 keys had the exact same hash
     * regardless of random seed. With 128-bit dual-secret wymix, they distribute uniformly. */
    void *m = pion_map_new(0);
    const int k = 12;
    const int n = 1 << k;
    char buf[12 * 16 + 1];
    buf[k * 16] = '\0';
    double t0 = monotonic_sec();
    for (int idx = 0; idx < n; idx++) {
        for (int i = 0; i < k; i++) {
            int base = i * 16;
            for (int j = 0; j < 16; j++) {
                buf[base + j] = (char)('A' + ((i + j) % 26));
            }
            if ((idx >> i) & 1) {
                buf[base + 7] = (char)((unsigned char)buf[base + 7] ^ 0x80u);
                buf[base + 11] = (char)((unsigned char)buf[base + 11] ^ 0x80u);
                buf[base + 15] = (char)((unsigned char)buf[base + 15] ^ 0x80u);
            }
        }
        void *ks = pion_str_from_cstr(buf, (int64_t)(k * 16));
        pion_map_set(m, ks, (int64_t)(idx * 7 + 3));
        pion_rc_dec(ks);
    }
    assert(pion_map_len(m) == n);
    for (int idx = 0; idx < n; idx++) {
        for (int i = 0; i < k; i++) {
            int base = i * 16;
            for (int j = 0; j < 16; j++) {
                buf[base + j] = (char)('A' + ((i + j) % 26));
            }
            if ((idx >> i) & 1) {
                buf[base + 7] = (char)((unsigned char)buf[base + 7] ^ 0x80u);
                buf[base + 11] = (char)((unsigned char)buf[base + 11] ^ 0x80u);
                buf[base + 15] = (char)((unsigned char)buf[base + 15] ^ 0x80u);
            }
        }
        void *ks = pion_str_from_cstr(buf, (int64_t)(k * 16));
        int64_t out = 0;
        assert(pion_map_try_get(m, ks, &out) == 1);
        assert(out == (int64_t)(idx * 7 + 3));
        pion_rc_dec(ks);
    }
    double dt = (monotonic_sec() - t0) * 1000.0;
    pion_rc_dec(m);
    printf("[PASS] p71c_hashdos_bit63_noncollision (%d bit-63 attack keys insert+lookup: %.2f ms)\n", n, dt);
}

/* UTF-8 paths through every runtime file API (UTF-16 wide APIs on Windows),
 * and paths with an embedded NUL refused while their length is still known:
 * `<prefix>\0<suffix>` must fail and never touch `<prefix>` on disk. */
static void *u8s(const char *a, const char *b) {
    char buf[1400];
    int n = snprintf(buf, sizeof(buf), "%s%s", a, b);
    assert(n > 0 && (size_t)n < sizeof(buf));
    return pion_str_from_cstr(buf, n);
}

static void *u8s_nul(const char *prefix, const char *suffix) {
    char buf[1400];
    size_t pl = strlen(prefix), sl = strlen(suffix);
    assert(pl + 1 + sl < sizeof(buf));
    memcpy(buf, prefix, pl);
    buf[pl] = '\0';
    memcpy(buf + pl + 1, suffix, sl);
    return pion_str_from_cstr(buf, (int64_t)(pl + 1 + sl));
}

static int u8_str_is(void *s, const char *want) {
    void *w = pion_str_from_cstr(want, -1);
    int eq = pion_str_eq(s, w) == 1;
    pion_rc_dec(w);
    return eq;
}

#ifdef __APPLE__
typedef struct {
    const char *src_path;
    const char *other_path;
    atomic_int stop;
} PionEmbedHardlinkRaceArg;

static void *pion_test_embed_open_loop(void *vp) {
    PionEmbedHardlinkRaceArg *arg = (PionEmbedHardlinkRaceArg *)vp;
    while (!atomic_load_explicit(&arg->stop, memory_order_relaxed)) {
        int fd = open(arg->other_path, O_RDONLY | O_CLOEXEC);
        if (fd >= 0) close(fd);
    }
    return NULL;
}

static void *pion_test_embed_link_unlink_loop(void *vp) {
    PionEmbedHardlinkRaceArg *arg = (PionEmbedHardlinkRaceArg *)vp;
    while (!atomic_load_explicit(&arg->stop, memory_order_relaxed)) {
        if (link(arg->src_path, arg->other_path) == 0) {
            int fd = open(arg->other_path, O_RDONLY | O_CLOEXEC);
            if (fd >= 0) close(fd);
            (void)unlink(arg->other_path);
        }
    }
    return NULL;
}

/* Concurrent hardlink regression: XNU's vnode path cache can drift to
 * sibling aliases under concurrent open or link/unlink. */
static void test_embed_read_hardlink_race_apple(const char *croot) {
    char hl_pkg_a[700], hl_pkg_other[700];
    char hl_a[768], hl_other[768], hl_a2[768], hl_other2[768];
    assert(snprintf(hl_pkg_a, sizeof(hl_pkg_a), "%s/hl_a", croot) > 0);
    assert(snprintf(hl_pkg_other, sizeof(hl_pkg_other), "%s/hl_other", croot) > 0);
    assert(snprintf(hl_a, sizeof(hl_a), "%s/hl.txt", hl_pkg_a) > 0);
    assert(snprintf(hl_other, sizeof(hl_other), "%s/hl.txt", hl_pkg_other) > 0);
    assert(snprintf(hl_a2, sizeof(hl_a2), "%s/hl2.txt", hl_pkg_a) > 0);
    assert(snprintf(hl_other2, sizeof(hl_other2), "%s/hl2.tmp", hl_pkg_other) > 0);
    assert(mkdir(hl_pkg_a, 0700) == 0);
    assert(mkdir(hl_pkg_other, 0700) == 0);

    /* Sub-case A: concurrent reads of sibling hardlink in pkg_other. */
    static const char hl_pay_a[] = "hardlink-a";
    const int64_t hl_len_a = (int64_t)(sizeof(hl_pay_a) - 1u);
    FILE *f = fopen(hl_other, "wb");
    assert(f);
    assert(fwrite(hl_pay_a, 1, (size_t)hl_len_a, f) == (size_t)hl_len_a);
    fclose(f);
    assert(link(hl_other, hl_a) == 0);

    PionEmbedHardlinkRaceArg arg_a;
    arg_a.src_path = hl_a;
    arg_a.other_path = hl_other;
    atomic_init(&arg_a.stop, 0);
    pthread_t thr_a;
    assert(pthread_create(&thr_a, NULL, pion_test_embed_open_loop, &arg_a) == 0);
    for (int iter = 0; iter < 2000; iter++) {
        void *bh = pion_cli_embed_read_with_fp(hl_a, hl_pkg_a, 64, 0);
        assert(bh);
        int64_t hn = -9, hml = -9;
        memcpy(&hn, bh, sizeof(hn));
        if (hn != hl_len_a) {
            fprintf(stderr, "hardlink race A failed at iter %d: hn=%lld (want %lld)\n",
                    iter, (long long)hn, (long long)hl_len_a);
            assert(hn == hl_len_a);
        }
        memcpy(&hml, (char *)bh + sizeof(int64_t), sizeof(hml));
        assert(memcmp((char *)bh + 2 * sizeof(int64_t), hl_pay_a, (size_t)hl_len_a) == 0);
        assert(hml > 0);
        char *hmeta = (char *)malloc((size_t)hml + 1u);
        assert(hmeta);
        memcpy(hmeta, (char *)bh + 2 * sizeof(int64_t) + hn, (size_t)hml);
        hmeta[hml] = '\0';
        char *hnl = strchr(hmeta, '\n');
        assert(hnl && hmeta[0] == 's' && hmeta[1] == ':' && strcmp(hnl + 1, hl_a) == 0);
        free(hmeta);
        free(bh);
    }

    /* Sub-case A2: under concurrent sibling hardlink reads, verify:
     *   - in-root symlink to hardlink succeeds and reports hl_a
     *   - out-of-root symlink is rejected with -3
     *   - dotdot path back into root succeeds and reports hl_a */
    char hl_sub[768], hl_sym_in[768], hl_sym_out[768], hl_dotdot[800];
    assert(snprintf(hl_sub, sizeof(hl_sub), "%s/sub", hl_pkg_a) > 0);
    assert(snprintf(hl_sym_in, sizeof(hl_sym_in), "%s/sym_in.txt", hl_pkg_a) > 0);
    assert(snprintf(hl_sym_out, sizeof(hl_sym_out), "%s/sym_out.txt", hl_pkg_a) > 0);
    assert(snprintf(hl_dotdot, sizeof(hl_dotdot), "%s/sub/../hl.txt", hl_pkg_a) > 0);
    assert(mkdir(hl_sub, 0700) == 0);
    assert(symlink("hl.txt", hl_sym_in) == 0);
    assert(symlink("../hl_other/hl.txt", hl_sym_out) == 0);
    for (int iter = 0; iter < 500; iter++) {
        void *bh = pion_cli_embed_read_with_fp(hl_sym_in, hl_pkg_a, 64, 0);
        assert(bh);
        int64_t hn = -9, hml = -9;
        memcpy(&hn, bh, sizeof(hn));
        if (hn != hl_len_a) {
            fprintf(stderr, "hardlink sym_in failed at iter %d: hn=%lld (want %lld)\n",
                    iter, (long long)hn, (long long)hl_len_a);
            assert(hn == hl_len_a);
        }
        memcpy(&hml, (char *)bh + sizeof(int64_t), sizeof(hml));
        assert(memcmp((char *)bh + 2 * sizeof(int64_t), hl_pay_a, (size_t)hl_len_a) == 0);
        assert(hml > 0);
        char *hmeta = (char *)malloc((size_t)hml + 1u);
        assert(hmeta);
        memcpy(hmeta, (char *)bh + 2 * sizeof(int64_t) + hn, (size_t)hml);
        hmeta[hml] = '\0';
        char *hnl = strchr(hmeta, '\n');
        assert(hnl && hmeta[0] == 's' && hmeta[1] == ':' && strcmp(hnl + 1, hl_a) == 0);
        free(hmeta);
        free(bh);

        bh = pion_cli_embed_read_with_fp(hl_sym_out, hl_pkg_a, 64, 0);
        assert(bh);
        hn = -9;
        memcpy(&hn, bh, sizeof(hn));
        if (hn != -3) {
            fprintf(stderr, "hardlink sym_out failed at iter %d: hn=%lld (want -3)\n",
                    iter, (long long)hn);
            assert(hn == -3);
        }
        free(bh);

        bh = pion_cli_embed_read_with_fp(hl_dotdot, hl_pkg_a, 64, 0);
        assert(bh);
        hn = -9; hml = -9;
        memcpy(&hn, bh, sizeof(hn));
        if (hn != hl_len_a) {
            fprintf(stderr, "hardlink dotdot failed at iter %d: hn=%lld (want %lld)\n",
                    iter, (long long)hn, (long long)hl_len_a);
            assert(hn == hl_len_a);
        }
        memcpy(&hml, (char *)bh + sizeof(int64_t), sizeof(hml));
        assert(memcmp((char *)bh + 2 * sizeof(int64_t), hl_pay_a, (size_t)hl_len_a) == 0);
        assert(hml > 0);
        hmeta = (char *)malloc((size_t)hml + 1u);
        assert(hmeta);
        memcpy(hmeta, (char *)bh + 2 * sizeof(int64_t) + hn, (size_t)hml);
        hmeta[hml] = '\0';
        hnl = strchr(hmeta, '\n');
        assert(hnl && hmeta[0] == 's' && hmeta[1] == ':' && strcmp(hnl + 1, hl_a) == 0);
        free(hmeta);
        free(bh);
    }
    assert(unlink(hl_sym_in) == 0);
    assert(unlink(hl_sym_out) == 0);
    assert(rmdir(hl_sub) == 0);

    atomic_store_explicit(&arg_a.stop, 1, memory_order_relaxed);
    assert(pthread_join(thr_a, NULL) == 0);

    /* Sub-case A2b: concurrent opens of the IN-ROOT hardlink alias must not
     * let sym_out.txt slip through via F_GETPATH reporting the in-root name. */
    {
        PionEmbedHardlinkRaceArg arg_in;
        arg_in.src_path = hl_other;
        arg_in.other_path = hl_a;
        atomic_init(&arg_in.stop, 0);
        pthread_t thr_in;
        assert(pthread_create(&thr_in, NULL, pion_test_embed_open_loop, &arg_in) == 0);
        assert(symlink("hl.txt", hl_sym_in) == 0);
        assert(symlink("../hl_other/hl.txt", hl_sym_out) == 0);
        for (int iter = 0; iter < 2000; iter++) {
            void *bh = pion_cli_embed_read_with_fp(hl_sym_in, hl_pkg_a, 64, 0);
            assert(bh);
            int64_t hn = -9;
            memcpy(&hn, bh, sizeof(hn));
            if (hn != hl_len_a) {
                fprintf(stderr, "hardlink in-root opener sym_in failed at iter %d: hn=%lld (want %lld)\n",
                        iter, (long long)hn, (long long)hl_len_a);
                assert(hn == hl_len_a);
            }
            free(bh);

            bh = pion_cli_embed_read_with_fp(hl_sym_out, hl_pkg_a, 64, 0);
            assert(bh);
            hn = -9;
            memcpy(&hn, bh, sizeof(hn));
            if (hn != -3) {
                fprintf(stderr, "hardlink in-root opener sym_out failed at iter %d: hn=%lld (want -3)\n",
                        iter, (long long)hn);
                assert(hn == -3);
            }
            free(bh);
        }
        assert(unlink(hl_sym_in) == 0);
        assert(unlink(hl_sym_out) == 0);
        atomic_store_explicit(&arg_in.stop, 1, memory_order_relaxed);
        assert(pthread_join(thr_in, NULL) == 0);
    }

    /* Sub-case A2c: on a case-insensitive volume, opening a hardlinked file
     * with different letter case (HL.TXT) under concurrent sibling reads must
     * still report the on-disk leaf name (hl.txt). */
    {
        char hl_a_upper[768];
        assert(snprintf(hl_a_upper, sizeof(hl_a_upper), "%s/HL.TXT", hl_pkg_a) > 0);
        struct stat st_lo, st_up;
        if (stat(hl_a, &st_lo) == 0 && stat(hl_a_upper, &st_up) == 0 &&
            st_lo.st_dev == st_up.st_dev && st_lo.st_ino == st_up.st_ino) {
            PionEmbedHardlinkRaceArg arg_ci;
            arg_ci.src_path = hl_a;
            arg_ci.other_path = hl_other;
            atomic_init(&arg_ci.stop, 0);
            pthread_t thr_ci;
            assert(pthread_create(&thr_ci, NULL, pion_test_embed_open_loop, &arg_ci) == 0);
            for (int iter = 0; iter < 1000; iter++) {
                void *bh = pion_cli_embed_read_with_fp(hl_a_upper, hl_pkg_a, 64, 0);
                assert(bh);
                int64_t hn = -9, hml = -9;
                memcpy(&hn, bh, sizeof(hn));
                if (hn != hl_len_a) {
                    fprintf(stderr, "hardlink ci HL.TXT failed at iter %d: hn=%lld (want %lld)\n",
                            iter, (long long)hn, (long long)hl_len_a);
                    assert(hn == hl_len_a);
                }
                memcpy(&hml, (char *)bh + sizeof(int64_t), sizeof(hml));
                assert(hml > 0);
                char *hmeta = (char *)malloc((size_t)hml + 1u);
                assert(hmeta);
                memcpy(hmeta, (char *)bh + 2 * sizeof(int64_t) + hn, (size_t)hml);
                hmeta[hml] = '\0';
                char *hnl = strchr(hmeta, '\n');
                if (!(hnl && hmeta[0] == 's' && hmeta[1] == ':' && strcmp(hnl + 1, hl_a) == 0)) {
                    fprintf(stderr, "hardlink ci HL.TXT wrong path at iter %d: got '%s' (want '%s')\n",
                            iter, hnl ? (hnl + 1) : "(none)", hl_a);
                    assert(0);
                }
                free(hmeta);
                free(bh);
            }
            atomic_store_explicit(&arg_ci.stop, 1, memory_order_relaxed);
            assert(pthread_join(thr_ci, NULL) == 0);
        }
    }

    /* Sub-case B: concurrent link -> open -> unlink of sibling alias. */
    static const char hl_pay_b[] = "hardlink-b";
    const int64_t hl_len_b = (int64_t)(sizeof(hl_pay_b) - 1u);
    f = fopen(hl_a2, "wb");
    assert(f);
    assert(fwrite(hl_pay_b, 1, (size_t)hl_len_b, f) == (size_t)hl_len_b);
    fclose(f);

    PionEmbedHardlinkRaceArg arg_b;
    arg_b.src_path = hl_a2;
    arg_b.other_path = hl_other2;
    atomic_init(&arg_b.stop, 0);
    pthread_t thr_b;
    assert(pthread_create(&thr_b, NULL, pion_test_embed_link_unlink_loop, &arg_b) == 0);
    for (int iter = 0; iter < 2000; iter++) {
        void *bh = pion_cli_embed_read_with_fp(hl_a2, hl_pkg_a, 64, 0);
        assert(bh);
        int64_t hn = -9, hml = -9;
        memcpy(&hn, bh, sizeof(hn));
        if (hn != hl_len_b) {
            fprintf(stderr, "hardlink race B failed at iter %d: hn=%lld (want %lld)\n",
                    iter, (long long)hn, (long long)hl_len_b);
            assert(hn == hl_len_b);
        }
        memcpy(&hml, (char *)bh + sizeof(int64_t), sizeof(hml));
        assert(memcmp((char *)bh + 2 * sizeof(int64_t), hl_pay_b, (size_t)hl_len_b) == 0);
        if (hml > 0) {
            char *hmeta = (char *)malloc((size_t)hml + 1u);
            assert(hmeta);
            memcpy(hmeta, (char *)bh + 2 * sizeof(int64_t) + hn, (size_t)hml);
            hmeta[hml] = '\0';
            char *hnl = strchr(hmeta, '\n');
            assert(hnl && hmeta[0] == 's' && hmeta[1] == ':' && strcmp(hnl + 1, hl_a2) == 0);
            free(hmeta);
        }
        free(bh);
    }
    atomic_store_explicit(&arg_b.stop, 1, memory_order_relaxed);
    assert(pthread_join(thr_b, NULL) == 0);

    (void)unlink(hl_other2);
    assert(remove(hl_a2) == 0);
    assert(remove(hl_a) == 0);
    assert(remove(hl_other) == 0);
    assert(rmdir(hl_pkg_a) == 0);
    assert(rmdir(hl_pkg_other) == 0);
}
#endif

/* pion_fs_lstat_kind: 0 missing, 1 file, 2 dir, 3 symlink, -1 query error
 * (never "missing"): NULL/empty paths, and on POSIX a path below a 0000
 * directory (EACCES; as root, checked in a child running as nobody). */
static void test_fs_lstat_kind(void) {
    char base[600], missing[700], file[700], below[700];
    snprintf(base, sizeof(base), "%s/pion_lk_%d", pion_test_tmpdir(), pion_test_getpid());
    snprintf(missing, sizeof(missing), "%s/missing", base);
    snprintf(file, sizeof(file), "%s/file", base);
    snprintf(below, sizeof(below), "%s/file/below", base);
    assert(pion_fs_lstat_kind(NULL) == -1 && pion_fs_lstat_kind("") == -1);
    assert(pion_fs_mkdir_excl(base) == 0);
    assert(pion_fs_lstat_kind(base) == 2);
    assert(pion_fs_lstat_kind(missing) == 0);
    FILE *f = fopen(file, "w");
    assert(f);
    fputs("x", f);
    fclose(f);
    assert(pion_fs_lstat_kind(file) == 1);
    assert(pion_cli_is_exec_file(NULL) == 0 && pion_cli_is_exec_file("") == 0);
    assert(pion_cli_is_exec_file(base) == 0 && pion_cli_is_exec_file(missing) == 0);
    {
        char *self_exe = pion_cli_self_exe_path();
        assert(self_exe && pion_cli_is_exec_file(self_exe) == 1);
        free(self_exe);
    }
#ifndef _WIN32
    assert(chmod(file, 0644) == 0 && pion_cli_is_exec_file(file) == 0);
    assert(chmod(file, 0755) == 0 && pion_cli_is_exec_file(file) == 1);
    char link[700], locked[700], hidden[700];
    snprintf(link, sizeof(link), "%s/link", base);
    snprintf(locked, sizeof(locked), "%s/locked", base);
    snprintf(hidden, sizeof(hidden), "%s/locked/hidden", base);
    assert(pion_fs_lstat_kind(below) == -1); /* ENOTDIR, not "missing" */
    assert(symlink("missing", link) == 0);
    assert(pion_fs_lstat_kind(link) == 3); /* dangling: the link itself */
    assert(chmod(base, 0755) == 0);
    assert(mkdir(locked, 0700) == 0);
    f = fopen(hidden, "w");
    assert(f);
    fclose(f);
    assert(chmod(locked, 0000) == 0);
    if (geteuid() != 0) {
        assert(pion_fs_lstat_kind(hidden) == -1); /* EACCES */
    } else {
        pid_t pid = fork();
        assert(pid >= 0);
        if (pid == 0) {
            if (setgid(65534) != 0 || setuid(65534) != 0) _exit(2);
            _exit(pion_fs_lstat_kind(hidden) == -1 ? 0 : 1);
        }
        int st = 0;
        assert(waitpid(pid, &st, 0) == pid);
        assert(WIFEXITED(st) && WEXITSTATUS(st) == 0);
    }
    assert(chmod(locked, 0700) == 0);
    assert(unlink(hidden) == 0 && rmdir(locked) == 0 && unlink(link) == 0);
#else
    (void)below;
#endif
    assert(remove(file) == 0);
    assert(pion_fs_rmdir(base) == 0);
    assert(pion_fs_lstat_kind(base) == 0);
    printf("[PASS] fs_lstat_kind (missing / file / dir / symlink / query errors)\n");

    /* pion_cli_publish_file_excl: moves, never replaces */
    assert(pion_fs_mkdir_excl(base) == 0);
    {
        char pub_dst[700];
        snprintf(pub_dst, sizeof(pub_dst), "%s/published", base);
        for (int round = 0; round < 2; round++) {
            f = fopen(file, "wb");
            assert(f && fputc(round ? 'b' : 'a', f) != EOF && fclose(f) == 0);
            assert(pion_cli_publish_file_excl(file, pub_dst) == round);
            /* a published source is gone, a refused one stays */
            assert(pion_fs_lstat_kind(file) == round);
            f = fopen(pub_dst, "rb");
            assert(f && fgetc(f) == 'a' && fgetc(f) == EOF && fclose(f) == 0);
        }
        assert(remove(pub_dst) == 0);
        assert(pion_cli_publish_file_excl(missing, pub_dst) == -1);
        assert(pion_fs_mkdir_excl(pub_dst) == 0);
        assert(pion_cli_publish_file_excl(file, pub_dst) == 1);
        assert(pion_fs_rmdir(pub_dst) == 0);
#ifndef _WIN32
        assert(symlink("missing", pub_dst) == 0);
        assert(pion_cli_publish_file_excl(file, pub_dst) == 1);
        assert(pion_fs_lstat_kind(pub_dst) == 3 && remove(pub_dst) == 0);
#endif
        assert(remove(file) == 0);
    }
    assert(pion_fs_rmdir(base) == 0);
    printf("[PASS] cli_publish_file_excl (moves / never replaces)\n");

    /* pion_cli_sha256_file: empty, "abc", non-UTF-8 raw bytes, missing, directory */
    assert(pion_fs_mkdir_excl(base) == 0);
    assert(pion_cli_sha256_file(NULL) == NULL);
    assert(pion_cli_sha256_file("") == NULL);
    assert(pion_cli_sha256_file(missing) == NULL);
    assert(pion_cli_sha256_file(base) == NULL);
    f = fopen(file, "wb");
    assert(f);
    fclose(f);
    char *h_empty = pion_cli_sha256_file(file);
    assert(h_empty && strcmp(h_empty, "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855") == 0);
    free(h_empty);
    f = fopen(file, "wb");
    assert(f);
    assert(fwrite("abc", 1, 3, f) == 3);
    fclose(f);
    char *h_abc = pion_cli_sha256_file(file);
    assert(h_abc && strcmp(h_abc, "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad") == 0);
    free(h_abc);
    f = fopen(file, "wb");
    assert(f);
    unsigned char raw_b[128];
    for (int ri = 0; ri < 128; ri++) raw_b[ri] = (unsigned char)(128 + ri);
    assert(fwrite(raw_b, 1, 128, f) == 128);
    fclose(f);
    char *h_raw = pion_cli_sha256_file(file);
    assert(h_raw && strlen(h_raw) == 64);
    free(h_raw);
    /* Boundary lengths (SHA-256 block & 64 KiB read buffer edges) */
    static const struct { size_t len; const char *hex; } sha_cases[] = {
        { 0,     "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855" },
        { 1,     "ca358758f6d27e6cf45272937977a748fd88391db679ceda7dc7bf1f005ee879" },
        { 55,    "8aa994584139d128848eeebc4e815639ba5ab6e6e39574195a63ac4f14f7c43b" },
        { 56,    "ad574708f75c044c9b85de64cb568ee7711ff4f36448c6242f053ba8f6cc2b63" },
        { 63,    "280ed3e8ff1df845b2e7dfe6ac6cee817bef20e783cc65abc41b818b4d2fe076" },
        { 64,    "c6ab9724ade5b6a7a1edfffb12f3aa9181351355af8fd08c919952ad211339dd" },
        { 65,    "788367c73c7ddf4c53f65e68cc0d943e6227ab55b0e78ba63ace822b1c6301c0" },
        { 65537, "74f3260f4a9adaf7271c910ba2d111dbae7a176afb487e1b7f655897eadf1093" }
    };
    unsigned char *pat = (unsigned char *)malloc(65537);
    assert(pat != NULL);
    for (size_t pi = 0; pi < 65537; pi++) pat[pi] = (unsigned char)((pi * 31 + 7) & 0xff);
    for (size_t ci = 0; ci < sizeof(sha_cases) / sizeof(sha_cases[0]); ci++) {
        f = fopen(file, "wb");
        assert(f);
        if (sha_cases[ci].len > 0) {
            assert(fwrite(pat, 1, sha_cases[ci].len, f) == sha_cases[ci].len);
        }
        fclose(f);
        char *got = pion_cli_sha256_file(file);
        assert(got && strcmp(got, sha_cases[ci].hex) == 0);
        free(got);
        char *got_mem = pion_cli_sha256_bytes(pat, (int64_t)sha_cases[ci].len);
        assert(got_mem && strcmp(got_mem, sha_cases[ci].hex) == 0);
        free(got_mem);
    }
    /* pion_cli_embed_read: the opened file itself is checked (kind, final
     * path below the root, size) and read with a bound. */
    {
        f = fopen(file, "wb");
        assert(f);
        assert(fwrite("embed", 1, 5, f) == 5);
        fclose(f);
        char *croot = pion_fs_canon_path(base);
        char *cfile = pion_fs_canon_path(file);
        assert(croot && cfile);
        int64_t n = -9;
        void *blk = pion_cli_embed_read(cfile, croot, 5);
        assert(blk);
        memcpy(&n, blk, sizeof(n));
        assert(n == 5 && memcmp((char *)blk + sizeof(int64_t), "embed", 5) == 0);
        free(blk);
        static const struct { int which; int64_t cap; int64_t want; } er[] = {
            { 0, 4, -4 },   /* over the cap */
            { 1, 64, -3 },  /* root is the file's sibling, not its parent */
            { 2, 64, -1 },  /* missing */
            { 3, 64, -2 },  /* a directory */
            { 0, -1, -2 },  /* bad cap */
        };
        size_t rl = strlen(croot);
        char *sib = (char *)malloc(rl + 3);
        assert(sib);
        memcpy(sib, croot, rl);
        memcpy(sib + rl, "x", 2);
        char *miss = (char *)malloc(strlen(cfile) + 3);
        assert(miss);
        sprintf(miss, "%s.q", cfile);
        for (size_t ei = 0; ei < sizeof(er) / sizeof(er[0]); ei++) {
            const char *pth = er[ei].which == 2 ? miss : er[ei].which == 3 ? croot : cfile;
            const char *rt = er[ei].which == 1 ? sib : croot;
            void *b2 = pion_cli_embed_read(pth, rt, er[ei].cap);
            assert(b2);
            memcpy(&n, b2, sizeof(n));
            assert(n == er[ei].want);
            free(b2);
            void *b3 = pion_cli_embed_read_with_fp(pth, rt, er[ei].cap, 0);
            assert(b3);
            memcpy(&n, b3, sizeof(n));
            assert(n == er[ei].want);
            free(b3);
        }
        /* pion_cli_list_dir_stat: a file and a directory; no fingerprint on Windows. */
        {
            char ld[640], p1[700], p2[700];
            snprintf(ld, sizeof(ld), "%s/list_kind", croot);
            snprintf(p1, sizeof(p1), "%s/one", ld);
            snprintf(p2, sizeof(p2), "%s/sub", ld);
            assert(pion_fs_mkdir_excl(ld) == 0);
            char *l0 = pion_cli_list_dir_stat(ld, 0);
            assert(l0 && l0[0] == '\0');
            free(l0);
            f = fopen(p1, "wb");
            assert(f && fputs("abc", f) >= 0);
            fclose(f);
            assert(pion_fs_mkdir_excl(p2) == 0);
            char *ls = pion_cli_list_dir_stat(ld, 0);
            assert(ls && strstr(ls, ":1\t") && strstr(ls, "\tone\n") && strstr(ls, "6:2\t\tsub\n"));
#ifdef _WIN32
            assert(strstr(ls, "6:1\t\tone\n"));
#endif
            free(ls);
            assert(!pion_cli_list_dir_stat(p1, 0) && !pion_cli_list_dir_stat(miss, 0));
            remove(p1);
            pion_fs_rmdir(p2);
            pion_fs_rmdir(ld);
        }
#ifndef _WIN32
        /* pion_cli_list_dir_stat: every kind, the fingerprint of pion_cli_stat_fp,
         * racy files marked, never through a symlink to a directory. */
        {
            char ld[640], p1[700], p2[700], p3[700], p4[700];
            snprintf(ld, sizeof(ld), "%s/list_stat", croot);
            snprintf(p1, sizeof(p1), "%s/f\tone\n", ld);
            snprintf(p2, sizeof(p2), "%s/sub", ld);
            snprintf(p3, sizeof(p3), "%s/ln", ld);
            snprintf(p4, sizeof(p4), "%s/pipe", ld);
            assert(mkdir(ld, 0755) == 0);
            char *l0 = pion_cli_list_dir_stat(ld, 0);
            assert(l0 && l0[0] == '\0');
            free(l0);
            f = fopen(p1, "wb");
            assert(f && fputs("abc", f) >= 0);
            fclose(f);
            assert(mkdir(p2, 0755) == 0 && symlink("sub", p3) == 0 && mkfifo(p4, 0600) == 0);
            for (int racy = 0; racy <= 1; racy++) {
                char *ls = pion_cli_list_dir_stat(ld, racy ? 3600000 : 0);
                char *fp = pion_cli_stat_fp(p1, racy ? 3600000 : 0);
                assert(ls && fp && fp[0] == (racy ? 'r' : 's'));
                char w[256];
                snprintf(w, sizeof(w), "%zu:1\t%s\tf\tone\n\n", strlen(fp) + 9, fp);
                assert(strstr(ls, w));
                assert(strstr(ls, "6:2\t\tsub\n") && strstr(ls, "5:3\t\tln\n") && strstr(ls, "7:4\t\tpipe\n"));
                free(fp);
                free(ls);
            }
            assert(!pion_cli_list_dir_stat(p3, 0) && !pion_cli_list_dir_stat(p1, 0) && !pion_cli_list_dir_stat("", 0));
            unlink(p1); rmdir(p2); unlink(p3); unlink(p4); rmdir(ld);
        }
#endif
        /* pion_cli_list_dir_kinds: byte-order sorted, kinds, symlink-at-root followed,
         * and POSIX DT_UNKNOWN -> fstatat(AT_SYMLINK_NOFOLLOW) fallback. */
        {
            char ld[640], pZ[700], pa[700], psub[700];
            snprintf(ld, sizeof(ld), "%s/list_kinds_fast", croot);
            snprintf(pZ, sizeof(pZ), "%s/Z.pion", ld);
            snprintf(pa, sizeof(pa), "%s/a.pion", ld);
            snprintf(psub, sizeof(psub), "%s/sub", ld);
            assert(pion_fs_mkdir_excl(ld) == 0);
            char *k0 = pion_cli_list_dir_kinds(ld);
            assert(k0 && k0[0] == '\0');
            free(k0);
            f = fopen(pZ, "wb"); assert(f && fputs("x", f) >= 0); fclose(f);
            f = fopen(pa, "wb"); assert(f && fputs("y", f) >= 0); fclose(f);
            assert(pion_fs_mkdir_excl(psub) == 0);
            char *ks = pion_cli_list_dir_kinds(ld);
            assert(ks && strcmp(ks, "8:1\tZ.pion\n8:1\ta.pion\n5:2\tsub\n") == 0);
            free(ks);
            assert(!pion_cli_list_dir_kinds(pa) && !pion_cli_list_dir_kinds(miss) && !pion_cli_list_dir_kinds(""));
#ifndef _WIN32
            extern int32_t pion_cli_dirent_kind(int dfd, const char *name, int32_t d_type);
            char pf[700], plf[700], pld[700], pbrk[700], ptab[700], plroot[700];
            snprintf(pf, sizeof(pf), "%s/fifo", ld);
            snprintf(plf, sizeof(plf), "%s/ln_file.pion", ld);
            snprintf(pld, sizeof(pld), "%s/ln_dir.pion", ld);
            snprintf(pbrk, sizeof(pbrk), "%s/broken.pion", ld);
            snprintf(ptab, sizeof(ptab), "%s/t\tone\n", ld);
            snprintf(plroot, sizeof(plroot), "%s/list_kinds_root_ln", croot);
            assert(mkfifo(pf, 0600) == 0 && symlink("a.pion", plf) == 0 &&
                   symlink("sub", pld) == 0 && symlink("no_such_target", pbrk) == 0 &&
                   symlink(ld, plroot) == 0);
            f = fopen(ptab, "wb"); assert(f && fputs("z", f) >= 0); fclose(f);
            char *k2 = pion_cli_list_dir_kinds(plroot);
            const char *want =
                "8:1\tZ.pion\n8:1\ta.pion\n13:3\tbroken.pion\n6:4\tfifo\n"
                "13:3\tln_dir.pion\n14:3\tln_file.pion\n5:2\tsub\n8:1\tt\tone\n\n";
            assert(k2 && strcmp(k2, want) == 0);
            free(k2);
            int dfd = open(ld, O_RDONLY | O_DIRECTORY);
            assert(dfd >= 0);
#ifdef DT_UNKNOWN
            assert(pion_cli_dirent_kind(dfd, "a.pion", DT_REG) == 1);
            assert(pion_cli_dirent_kind(dfd, "sub", DT_DIR) == 2);
            assert(pion_cli_dirent_kind(dfd, "ln_file.pion", DT_LNK) == 3);
            assert(pion_cli_dirent_kind(dfd, "fifo", DT_FIFO) == 4);
            assert(pion_cli_dirent_kind(dfd, "a.pion", DT_UNKNOWN) == 1);
            assert(pion_cli_dirent_kind(dfd, "sub", DT_UNKNOWN) == 2);
            assert(pion_cli_dirent_kind(dfd, "ln_file.pion", DT_UNKNOWN) == 3);
            assert(pion_cli_dirent_kind(dfd, "broken.pion", DT_UNKNOWN) == 3);
            assert(pion_cli_dirent_kind(dfd, "fifo", DT_UNKNOWN) == 4);
            assert(pion_cli_dirent_kind(dfd, "missing_entry", DT_UNKNOWN) == -1);
#else
            assert(pion_cli_dirent_kind(dfd, "a.pion", -1) == 1);
            assert(pion_cli_dirent_kind(dfd, "missing_entry", -1) == -1);
#endif
            close(dfd);
            unlink(plroot); unlink(ptab); unlink(pbrk); unlink(pld); unlink(plf); unlink(pf);
#endif
            remove(pZ); remove(pa); pion_fs_rmdir(psub); pion_fs_rmdir(ld);
        }
        assert(pion_cli_mem_contains("xinclude_str", 12, "include_") == 1);
        assert(pion_cli_mem_contains("a\0_include_", 11, "include_") == 1);
        assert(pion_cli_mem_contains("include_", 7, "include_") == 0);
        assert(pion_cli_mem_contains("__include-_", 11, "include_") == 0);
        assert(pion_cli_mem_contains(NULL, 0, "a") == 0 && pion_cli_mem_contains("a", 1, "") == 0);
        assert(pion_cli_mem_has_nul_sym("\0a\0", 3, "a") == 1);
        assert(pion_cli_mem_has_nul_sym("x\0__errno_location\0y", 20, "__errno_location") == 1);
        assert(pion_cli_mem_has_nul_sym("x\0__errno_location\0y", 20, "__errno") == 0);
        assert(pion_cli_mem_has_nul_sym("z\0\0x\0__errno\0", 13, "__errno") == 1);
        assert(pion_cli_mem_has_nul_sym("__errno\0", 8, "__errno") == 0);
        assert(pion_cli_mem_has_nul_sym("\0__errno", 8, "__errno") == 0);
        assert(pion_cli_mem_has_nul_sym(NULL, 0, "a") == 0 && pion_cli_mem_has_nul_sym("\0a\0", 3, "") == 0);
        assert(pion_cli_mem_has_nul_sym("\0ab\0", 3, "ab") == 0 && pion_cli_mem_has_nul_sym("\0", 1, "a") == 0);
        /* pion_cli_qbe_src_id: chunk boundary, adjacent tags, duplicates, invalid/missing */
        {
            extern char *pion_cli_qbe_src_id(const char *path);
            static const char h1[65] = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
            static const char h2[65] = "fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210";
            static const char qtag[] = "\nPION-QBE-SRC-ID:";
            char qpath[640];
            snprintf(qpath, sizeof(qpath), "%s/qbe_src_id.bin", croot);
            const size_t qlen = 131072;
            char *qbuf = (char *)malloc(qlen);
            assert(qbuf);
            /* exact 82-byte marker at offset 0 */
            size_t ml = sizeof(qtag) - 1 + 65;
            memcpy(qbuf, qtag, sizeof(qtag) - 1);
            memcpy(qbuf + sizeof(qtag) - 1, h1, 64);
            qbuf[ml - 1] = '\n';
            f = fopen(qpath, "wb"); assert(f && fwrite(qbuf, 1, ml, f) == ml); fclose(f);
            char *qid = pion_cli_qbe_src_id(qpath);
            assert(qid && strcmp(qid, h1) == 0);
            free(qid);
            /* straddling 64 KiB boundary at three offsets */
            const size_t offs[3] = { 65536 - 81, 65536 - 40, 65536 - 1 };
            for (size_t k = 0; k < 3; k++) {
                memset(qbuf, 'X', qlen);
                memcpy(qbuf + offs[k], qtag, sizeof(qtag) - 1);
                memcpy(qbuf + offs[k] + sizeof(qtag) - 1, h1, 64);
                qbuf[offs[k] + ml - 1] = '\n';
                f = fopen(qpath, "wb"); assert(f && fwrite(qbuf, 1, qlen, f) == qlen); fclose(f);
                qid = pion_cli_qbe_src_id(qpath);
                assert(qid && strcmp(qid, h1) == 0);
                free(qid);
            }
            /* adjacent markers sharing '\n': identical accepted, distinct rejected */
            memset(qbuf, 'Q', qlen);
            memcpy(qbuf + 65500, qtag, sizeof(qtag) - 1);
            memcpy(qbuf + 65500 + sizeof(qtag) - 1, h1, 64);
            memcpy(qbuf + 65500 + ml - 1, qtag, sizeof(qtag) - 1);
            memcpy(qbuf + 65500 + ml - 1 + sizeof(qtag) - 1, h1, 64);
            qbuf[65500 + 2 * (ml - 1)] = '\n';
            f = fopen(qpath, "wb"); assert(f && fwrite(qbuf, 1, qlen, f) == qlen); fclose(f);
            qid = pion_cli_qbe_src_id(qpath);
            assert(qid && strcmp(qid, h1) == 0);
            free(qid);
            memcpy(qbuf + 65500 + ml - 1 + sizeof(qtag) - 1, h2, 64);
            f = fopen(qpath, "wb"); assert(f && fwrite(qbuf, 1, qlen, f) == qlen); fclose(f);
            assert(pion_cli_qbe_src_id(qpath) == NULL);
            /* distinct markers in separate chunks -> NULL */
            memset(qbuf, 0, qlen);
            memcpy(qbuf + 100, qtag, sizeof(qtag) - 1);
            memcpy(qbuf + 100 + sizeof(qtag) - 1, h1, 64);
            qbuf[100 + ml - 1] = '\n';
            memcpy(qbuf + 90000, qtag, sizeof(qtag) - 1);
            memcpy(qbuf + 90000 + sizeof(qtag) - 1, h2, 64);
            qbuf[90000 + ml - 1] = '\n';
            f = fopen(qpath, "wb"); assert(f && fwrite(qbuf, 1, qlen, f) == qlen); fclose(f);
            assert(pion_cli_qbe_src_id(qpath) == NULL);
            /* missing trailing newline, uppercase hex, absent, empty/missing/dir */
            memset(qbuf, 0, 200);
            memcpy(qbuf, qtag, sizeof(qtag) - 1);
            memcpy(qbuf + sizeof(qtag) - 1, h1, 64);
            qbuf[ml - 1] = 'x';
            f = fopen(qpath, "wb"); assert(f && fwrite(qbuf, 1, 200, f) == 200); fclose(f);
            assert(pion_cli_qbe_src_id(qpath) == NULL);
            qbuf[sizeof(qtag) - 1] = 'A';
            qbuf[ml - 1] = '\n';
            f = fopen(qpath, "wb"); assert(f && fwrite(qbuf, 1, 200, f) == 200); fclose(f);
            assert(pion_cli_qbe_src_id(qpath) == NULL);
            free(qbuf);
            remove(qpath);
            assert(pion_cli_qbe_src_id(qpath) == NULL);
            assert(pion_cli_qbe_src_id("") == NULL && pion_cli_qbe_src_id(NULL) == NULL);
            assert(pion_cli_qbe_src_id(croot) == NULL);
        }
        /* pion_cli_embed_read_with_fp: regular + embedded NUL + racy window + FIFO */
        {
            static const char emb_bin[7] = { 'a', 0, 'b', (char)0x80, (char)0xff, 'c', 'd' };
            char emb_fp_file[640];
            snprintf(emb_fp_file, sizeof(emb_fp_file), "%s/embed_bin.dat", croot);
            f = fopen(emb_fp_file, "wb");
            assert(f);
            assert(fwrite(emb_bin, 1, sizeof(emb_bin), f) == sizeof(emb_bin));
            fclose(f);
            void *bw0 = pion_cli_embed_read(emb_fp_file, croot, 64);
            void *bw1 = pion_cli_embed_read_with_fp(emb_fp_file, croot, 64, 0);
            assert(bw0 && bw1);
            int64_t n0 = -9, n1 = -9, ml = -9;
            memcpy(&n0, bw0, sizeof(n0));
            memcpy(&n1, bw1, sizeof(n1));
            memcpy(&ml, (char *)bw1 + sizeof(int64_t), sizeof(ml));
            assert(n0 == (int64_t)sizeof(emb_bin) && n1 == n0);
            assert(memcmp((char *)bw0 + sizeof(int64_t), emb_bin, sizeof(emb_bin)) == 0);
            assert(memcmp((char *)bw1 + 2 * sizeof(int64_t), emb_bin, sizeof(emb_bin)) == 0);
#ifndef _WIN32
            assert(ml > 0);
            char *meta = (char *)malloc((size_t)ml + 1u);
            assert(meta);
            memcpy(meta, (char *)bw1 + 2 * sizeof(int64_t) + n1, (size_t)ml);
            meta[ml] = '\0';
            char *nl = strchr(meta, '\n');
            assert(nl && meta[0] == 's' && meta[1] == ':' && strcmp(nl + 1, emb_fp_file) == 0);
            free(meta);
#else
            assert(ml == 0);
#endif
            free(bw0);
            free(bw1);
            /* Inside racy window: bytes still returned, meta_len suppressed to 0 */
            void *br = pion_cli_embed_read_with_fp(emb_fp_file, croot, 64, 60000);
            assert(br);
            memcpy(&n1, br, sizeof(n1));
            memcpy(&ml, (char *)br + sizeof(int64_t), sizeof(ml));
            assert(n1 == (int64_t)sizeof(emb_bin) && ml == 0);
            assert(memcmp((char *)br + 2 * sizeof(int64_t), emb_bin, sizeof(emb_bin)) == 0);
            free(br);
#ifndef _WIN32
            char efifo[640];
            snprintf(efifo, sizeof(efifo), "%s/embed.fifo", croot);
            assert(mkfifo(efifo, 0600) == 0);
            void *bf = pion_cli_embed_read_with_fp(efifo, croot, 64, 0);
            assert(bf);
            memcpy(&n1, bf, sizeof(n1));
            assert(n1 == -2);
            free(bf);
            assert(remove(efifo) == 0);
#endif
            assert(remove(emb_fp_file) == 0);
        }
#ifdef __APPLE__
        test_embed_read_hardlink_race_apple(croot);
#endif
        free(sib);
        free(miss);
        free(croot);
        free(cfile);
    }
    /* pion_cli_sha256_bytes: NULL/negative/zero -> empty, misaligned offsets match pion_sha256_hex */
    {
        char *h0 = pion_cli_sha256_bytes(NULL, 0);
        assert(h0 && strcmp(h0, "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855") == 0);
        free(h0);
        char *hn = pion_cli_sha256_bytes(pat, -5);
        assert(hn && strcmp(hn, "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855") == 0);
        free(hn);
        for (size_t off = 1; off <= 3; off++) {
            size_t sub_len = 4096 + off * 17;
            void *ps = pion_str_from_cstr((const char *)(pat + off), (int64_t)sub_len);
            void *ref = pion_sha256_hex(ps);
            char *got_u = pion_cli_sha256_bytes(pat + off, (int64_t)sub_len);
            assert(got_u && memcmp(got_u, ((PionString *)ref)->data, 64) == 0 && got_u[64] == '\0');
            free(got_u);
            pion_rc_dec(ref);
            pion_rc_dec(ps);
        }
    }
    /* pion_cli_sha256_slice_hex: bounds checks, empty EOF, misaligned slices, no aliasing */
    {
        extern const char *pion_cli_sha256_slice_hex(const void *data, int64_t data_len,
                                                     int64_t off, int64_t len);
        static const char EMPTY_SHA[] = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855";
        const char *s0 = pion_cli_sha256_slice_hex(NULL, 0, 0, 0);
        assert(s0 && strcmp(s0, EMPTY_SHA) == 0);
        const char *se = pion_cli_sha256_slice_hex(pat, 10, 10, 0);
        assert(se && strcmp(se, EMPTY_SHA) == 0);
        assert(pion_cli_sha256_slice_hex(NULL, 0, 0, 1) == NULL);
        assert(pion_cli_sha256_slice_hex(pat, -1, 0, 0) == NULL);
        assert(pion_cli_sha256_slice_hex(pat, 10, -1, 0) == NULL);
        assert(pion_cli_sha256_slice_hex(pat, 10, 0, -1) == NULL);
        assert(pion_cli_sha256_slice_hex(pat, 10, 11, 0) == NULL);
        assert(pion_cli_sha256_slice_hex(pat, 10, 5, 6) == NULL);
        assert(pion_cli_sha256_slice_hex(pat, 10, INT64_MAX, 1) == NULL);
        for (size_t off = 0; off <= 7; off++) {
            size_t sub_len = 4096 + off * 19;
            void *ref_s = pion_str_from_cstr((const char *)(pat + off), (int64_t)sub_len);
            void *ref = pion_sha256_hex(ref_s);
            const char *got_s = pion_cli_sha256_slice_hex(pat, (int64_t)(off + sub_len + 3), (int64_t)off, (int64_t)sub_len);
            assert(got_s && memcmp(got_s, ((PionString *)ref)->data, 64) == 0 && got_s[64] == '\0');
            pion_rc_dec(ref);
            pion_rc_dec(ref_s);
        }
    }
    /* pion_cli_sha256_framed_files: empty, single/multi (embedded NUL keys,
     * raw 0x80..0xFF bytes, boundaries 0..65537), and malformed/invalid rejection */
    {
        static const char EMPTY_SHA[] = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855";
        char *f0 = pion_cli_sha256_framed_files("", 0);
        assert(f0 && strcmp(f0, EMPTY_SHA) == 0);
        free(f0);
        char *fnull = pion_cli_sha256_framed_files(NULL, 0);
        assert(fnull && strcmp(fnull, EMPTY_SHA) == 0);
        free(fnull);

        /* Single file across all boundary lengths 0..65537 */
        char key_a[] = "pkg_a\0""0";
        size_t key_a_len = sizeof(key_a) - 1u;
        size_t file_plen = strlen(file);
        for (size_t ci = 0; ci < sizeof(sha_cases) / sizeof(sha_cases[0]); ci++) {
            size_t dlen = sha_cases[ci].len;
            f = fopen(file, "wb");
            assert(f);
            if (dlen > 0) assert(fwrite(pat, 1, dlen, f) == dlen);
            fclose(f);

            char sp[768];
            int sn = snprintf(sp, sizeof(sp), "%zu:", key_a_len);
            assert(sn > 0);
            size_t sp_pos = (size_t)sn;
            memcpy(sp + sp_pos, key_a, key_a_len);
            sp_pos += key_a_len;
            sn = snprintf(sp + sp_pos, sizeof(sp) - sp_pos, "%zu:", file_plen);
            assert(sn > 0);
            sp_pos += (size_t)sn;
            memcpy(sp + sp_pos, file, file_plen);
            sp_pos += file_plen;

            char sz_str[32];
            int szn = snprintf(sz_str, sizeof(sz_str), "%zu", dlen);
            assert(szn > 0);
            size_t frame_len = key_a_len + 1u + (size_t)szn + 1u + dlen;
            unsigned char *frame = (unsigned char *)malloc(frame_len);
            assert(frame != NULL);
            size_t fp_pos = 0;
            memcpy(frame + fp_pos, key_a, key_a_len);
            fp_pos += key_a_len;
            frame[fp_pos++] = 0;
            memcpy(frame + fp_pos, sz_str, (size_t)szn);
            fp_pos += (size_t)szn;
            frame[fp_pos++] = 0;
            if (dlen > 0) memcpy(frame + fp_pos, pat, dlen);

            char *want = pion_cli_sha256_bytes(frame, (int64_t)frame_len);
            char *got = pion_cli_sha256_framed_files(sp, (int64_t)sp_pos);
            assert(want && got && strcmp(got, want) == 0);
            free(want);
            free(got);
            free(frame);
        }

        /* Multi-file: raw 0x80..0xFF + embedded NUL keys + >64 KiB file */
        char file2[640];
        snprintf(file2, sizeof(file2), "%s/framed_raw.bin", base);
        f = fopen(file, "wb");
        assert(f);
        assert(fwrite(pat, 1, 65537, f) == 65537);
        fclose(f);
        f = fopen(file2, "wb");
        assert(f);
        assert(fwrite(raw_b, 1, sizeof(raw_b), f) == sizeof(raw_b));
        fclose(f);
        char key_b[] = "pkg_b\0""12";
        size_t key_b_len = sizeof(key_b) - 1u;
        size_t file2_plen = strlen(file2);
        char mspec[2048];
        size_t mp = 0;
        int mn = snprintf(mspec + mp, sizeof(mspec) - mp, "%zu:", key_a_len);
        assert(mn > 0); mp += (size_t)mn;
        memcpy(mspec + mp, key_a, key_a_len); mp += key_a_len;
        mn = snprintf(mspec + mp, sizeof(mspec) - mp, "%zu:", file_plen);
        assert(mn > 0); mp += (size_t)mn;
        memcpy(mspec + mp, file, file_plen); mp += file_plen;
        mn = snprintf(mspec + mp, sizeof(mspec) - mp, "%zu:", key_b_len);
        assert(mn > 0); mp += (size_t)mn;
        memcpy(mspec + mp, key_b, key_b_len); mp += key_b_len;
        mn = snprintf(mspec + mp, sizeof(mspec) - mp, "%zu:", file2_plen);
        assert(mn > 0); mp += (size_t)mn;
        memcpy(mspec + mp, file2, file2_plen); mp += file2_plen;

        size_t mf_cap = key_a_len + 16u + 65537u + key_b_len + 16u + sizeof(raw_b);
        unsigned char *mframe = (unsigned char *)malloc(mf_cap);
        assert(mframe != NULL);
        size_t mfp = 0;
        memcpy(mframe + mfp, key_a, key_a_len); mfp += key_a_len;
        mframe[mfp++] = 0; memcpy(mframe + mfp, "65537", 5); mfp += 5; mframe[mfp++] = 0;
        memcpy(mframe + mfp, pat, 65537); mfp += 65537;
        memcpy(mframe + mfp, key_b, key_b_len); mfp += key_b_len;
        mframe[mfp++] = 0; memcpy(mframe + mfp, "128", 3); mfp += 3; mframe[mfp++] = 0;
        memcpy(mframe + mfp, raw_b, sizeof(raw_b)); mfp += sizeof(raw_b);

        char *mwant = pion_cli_sha256_bytes(mframe, (int64_t)mfp);
        char *mgot = pion_cli_sha256_framed_files(mspec, (int64_t)mp);
        assert(mwant && mgot && strcmp(mgot, mwant) == 0);
        free(mwant);
        free(mgot);
        free(mframe);
        assert(remove(file2) == 0);

        /* Error rejections */
        assert(pion_cli_sha256_framed_files(NULL, 1) == NULL);
        assert(pion_cli_sha256_framed_files("x", -1) == NULL);
        assert(pion_cli_sha256_framed_files("+1:a1:x", 7) == NULL);
        assert(pion_cli_sha256_framed_files("-1:a1:x", 7) == NULL);
        assert(pion_cli_sha256_framed_files("a:b1:x", 6) == NULL);
        assert(pion_cli_sha256_framed_files(":1:x", 4) == NULL);
        assert(pion_cli_sha256_framed_files("123", 3) == NULL);
        assert(pion_cli_sha256_framed_files("999999999999999999999999999999:a", 32) == NULL);
        assert(pion_cli_sha256_framed_files("5:ab", 4) == NULL);
        assert(pion_cli_sha256_framed_files("1:a5:xy", 7) == NULL);
        assert(pion_cli_sha256_framed_files("1:a0:", 5) == NULL);
        assert(pion_cli_sha256_framed_files("01:a1:x", 7) == NULL);
        assert(pion_cli_sha256_framed_files("00:1:x", 6) == NULL);
        const char nul_path_spec[] = "1:a3:a\0b";
        assert(pion_cli_sha256_framed_files(nul_path_spec, (int64_t)(sizeof(nul_path_spec) - 1u)) == NULL);

        char bad_spec[1024];
        int bn = snprintf(bad_spec, sizeof(bad_spec), "1:a0%zu:%s", file_plen, file);
        assert(bn > 0 && pion_cli_sha256_framed_files(bad_spec, (int64_t)bn) == NULL);
        bn = snprintf(bad_spec, sizeof(bad_spec), "1:a%zu:%s!", file_plen, file);
        assert(bn > 0 && pion_cli_sha256_framed_files(bad_spec, (int64_t)bn) == NULL);
        bn = snprintf(bad_spec, sizeof(bad_spec), "1:a%zu:%s", strlen(missing), missing);
        assert(bn > 0 && pion_cli_sha256_framed_files(bad_spec, (int64_t)bn) == NULL);
        bn = snprintf(bad_spec, sizeof(bad_spec), "1:a%zu:%s", strlen(base), base);
        assert(bn > 0 && pion_cli_sha256_framed_files(bad_spec, (int64_t)bn) == NULL);

#ifndef _WIN32
        /* Heap path buffer (>= 512 bytes) via repeated "/./" segments */
        f = fopen(file, "wb");
        assert(f);
        assert(fwrite("longp", 1, 5, f) == 5);
        fclose(f);
        const char *slash = strrchr(file, '/');
        assert(slash != NULL);
        size_t dir_len = (size_t)(slash - file);
        char long_path[1024];
        assert(dir_len < 400);
        memcpy(long_path, file, dir_len);
        size_t lp_len = dir_len;
        while (lp_len < 520) {
            memcpy(long_path + lp_len, "/.", 2);
            lp_len += 2;
        }
        size_t tail_len = strlen(slash);
        assert(lp_len + tail_len + 1u < sizeof(long_path));
        memcpy(long_path + lp_len, slash, tail_len + 1u);
        lp_len += tail_len;
        assert(lp_len >= 512u);
        char long_spec[1200];
        int lsn = snprintf(long_spec, sizeof(long_spec), "0:%zu:%s", lp_len, long_path);
        assert(lsn > 0);
        const char long_frame[] = "\0" "5" "\0" "longp";
        char *lwant = pion_cli_sha256_bytes(long_frame, (int64_t)(sizeof(long_frame) - 1u));
        char *lgot = pion_cli_sha256_framed_files(long_spec, (int64_t)lsn);
        assert(lwant && lgot && strcmp(lgot, lwant) == 0);
        free(lwant);
        free(lgot);

        /* POSIX FIFO must fail immediately without blocking */
        char fifo_p[640];
        snprintf(fifo_p, sizeof(fifo_p), "%s/framed.fifo", base);
        assert(mkfifo(fifo_p, 0600) == 0);
        bn = snprintf(bad_spec, sizeof(bad_spec), "1:a%zu:%s", strlen(fifo_p), fifo_p);
        assert(bn > 0 && pion_cli_sha256_framed_files(bad_spec, (int64_t)bn) == NULL);
        assert(pion_cli_sha256_framed_files_with_fp(bad_spec, (int64_t)bn, 0) == NULL);
        assert(remove(fifo_p) == 0);
#endif
        /* pion_cli_sha256_framed_files_with_fp: empty, invalid, binary, racy window, parity */
        {
            static const char EMPTY_HEX[] = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855";
            char *ef0 = pion_cli_sha256_framed_files_with_fp("", 0, 0);
            assert(ef0 && strcmp(ef0, EMPTY_HEX) == 0);
            free(ef0);
            assert(pion_cli_sha256_framed_files_with_fp(NULL, 1, 0) == NULL);
            assert(pion_cli_sha256_framed_files_with_fp("1:a0:", 5, 0) == NULL);

            static const char bin_fp[6] = { 0, 1, (char)0x80, (char)0xff, 'z', '\n' };
            f = fopen(file, "wb");
            assert(f);
            assert(fwrite(bin_fp, 1, sizeof(bin_fp), f) == sizeof(bin_fp));
            fclose(f);
            char sp_fp[768];
            int sfn = snprintf(sp_fp, sizeof(sp_fp), "1:k%zu:%s", strlen(file), file);
            assert(sfn > 0);
            char *plain_h = pion_cli_sha256_framed_files(sp_fp, (int64_t)sfn);
            char *fp_stable = pion_cli_sha256_framed_files_with_fp(sp_fp, (int64_t)sfn, 0);
            char *fp_racy = pion_cli_sha256_framed_files_with_fp(sp_fp, (int64_t)sfn, 60000);
            assert(plain_h && strlen(plain_h) == 64 && fp_stable && fp_racy);
            assert(strcmp(fp_racy, plain_h) == 0);
#ifndef _WIN32
            assert(strncmp(fp_stable, plain_h, 64) == 0 && fp_stable[64] == '\n');
            assert(fp_stable[65] == 's' && fp_stable[66] == ':' && strchr(fp_stable + 67, '\n') == NULL);
            char *stat_fp = pion_cli_stat_fp(file, 0);
            assert(stat_fp && strcmp(fp_stable + 65, stat_fp) == 0);
            free(stat_fp);
#else
            assert(strcmp(fp_stable, plain_h) == 0);
#endif
            free(plain_h);
            free(fp_stable);
            free(fp_racy);
        }
#ifndef _WIN32

        /* Sparse file > INT32_MAX must be rejected (skip if filesystem refuses ftruncate) */
        char big_p[640];
        snprintf(big_p, sizeof(big_p), "%s/framed_over2g.bin", base);
        int bfd = open(big_p, O_RDWR | O_CREAT | O_TRUNC, 0600);
        assert(bfd >= 0);
        int ft_rc = ftruncate(bfd, (off_t)INT32_MAX + (off_t)1);
        close(bfd);
        if (ft_rc == 0) {
            bn = snprintf(bad_spec, sizeof(bad_spec), "1:a%zu:%s", strlen(big_p), big_p);
            assert(bn > 0 && pion_cli_sha256_framed_files(bad_spec, (int64_t)bn) == NULL);
        }
        assert(unlink(big_p) == 0);
#endif
    }
    free(pat);
    /* pion_cli_path_change_ms / pion_cli_lpath_change_ms */
    assert(pion_cli_path_change_ms(NULL) == -1);
    assert(pion_cli_path_change_ms("") == -1);
    assert(pion_cli_path_change_ms(missing) == -1);
    assert(pion_cli_lpath_change_ms(missing) == -1);
    int64_t f_chg = pion_cli_path_change_ms(file);
    int64_t f_lchg = pion_cli_lpath_change_ms(file);
    int64_t d_chg = pion_cli_path_change_ms(base);
    assert(f_chg > 0 && f_lchg > 0 && d_chg > 0);
#ifndef _WIN32
    char sym_chg[640];
    snprintf(sym_chg, sizeof(sym_chg), "%s/sym_chg", base);
    assert(symlink(file, sym_chg) == 0);
    assert(pion_cli_path_change_ms(sym_chg) >= f_chg);
    assert(pion_cli_lpath_change_ms(sym_chg) > 0);
    /* pion_cli_lpath_identity: dir identity stable across sibling creation, distinct across dirs/symlinks */
    char *id_dir1 = pion_cli_lpath_identity(base);
    char *id_file = pion_cli_lpath_identity(file);
    char *id_sym  = pion_cli_lpath_identity(sym_chg);
    assert(id_dir1 && id_dir1[0] == 'd');
    assert(id_file && id_file[0] == 'f');
    assert(id_sym  && id_sym[0]  == 'l');
    assert(pion_cli_lpath_identity(missing) == NULL);
    assert(pion_cli_lpath_identity(NULL) == NULL);
    char sib[640];
    snprintf(sib, sizeof(sib), "%s/sib.tmp", base);
    FILE *sf = fopen(sib, "wb");
    assert(sf != NULL);
    fputs("#!/bin/sh\necho hi\n", sf);
    fclose(sf);
    char *id_dir2 = pion_cli_lpath_identity(base);
    assert(id_dir2 && strcmp(id_dir1, id_dir2) == 0);
    /* pion_cli_stat_fp: regular files only; a just-written file is racy
     * ("r:") inside the window and stable ("s:") without one; a same-size
     * replacement changes the fingerprint (inode). */
    assert(pion_cli_stat_fp(NULL, 0) == NULL);
    assert(pion_cli_stat_fp("", 0) == NULL);
    assert(pion_cli_stat_fp(missing, 0) == NULL);
    assert(pion_cli_stat_fp(base, 0) == NULL);
    char *fp_r = pion_cli_stat_fp(sib, 60000);
    char *fp_s = pion_cli_stat_fp(sib, 0);
    assert(fp_r && fp_r[0] == 'r' && fp_r[1] == ':');
    assert(fp_s && fp_s[0] == 's' && strcmp(fp_r + 1, fp_s + 1) == 0);
    char sib_new[660];
    snprintf(sib_new, sizeof(sib_new), "%s.new", sib);
    sf = fopen(sib_new, "wb");
    assert(sf != NULL);
    fputs("#!/bin/sh\necho ho\n", sf);
    fclose(sf);
    assert(rename(sib_new, sib) == 0);
    char *fp_s2 = pion_cli_stat_fp(sib, 0);
    assert(fp_s2 && fp_s2[0] == 's' && strcmp(fp_s, fp_s2) != 0);
    /* So does a write in place at the same size, right after. */
    for (int i = 0; i < 20; i++) {
        char *was = pion_cli_stat_fp(sib, 0);
        int fd = open(sib, O_WRONLY | O_TRUNC);
        assert(fd >= 0 && write(fd, i % 2 ? "echo 1\n" : "echo 2\n", 7) == 7 && close(fd) == 0);
        char *is = pion_cli_stat_fp(sib, 0);
        assert(was && is && was[0] == 's' && is[0] == 's' && strcmp(was, is) != 0);
        free(was);
        free(is);
    }
    free(fp_r);
    free(fp_s);
    free(fp_s2);
    assert(pion_cli_is_native_exe(sib) == 0);
    assert(pion_cli_is_native_exe(missing) == 0);
    char *self_exe = pion_cli_self_exe_path();
    if (self_exe) {
        assert(pion_cli_is_native_exe(self_exe) == 1);
        free(self_exe);
    }
    free(id_dir1);
    free(id_dir2);
    free(id_file);
    free(id_sym);
    assert(remove(sib) == 0);
    assert(remove(sym_chg) == 0);
#endif
    assert(pion_cli_lpath_is_coarse(missing) == 1);
    assert(remove(file) == 0);
    assert(pion_fs_rmdir(base) == 0);
    printf("[PASS] pion_cli_sha256_file (boundaries 0..65537) + path_change_ms + identity\n");
}

/* pion_cli_uname_sm is what `uname -sm` prints (POSIX), or NULL on Windows
 * where the driver still runs MSYS `uname -sm`. */
static void test_cli_uname_sm(void) {
    char *u = pion_cli_uname_sm();
#ifdef _WIN32
    assert(u == NULL);
#else
    assert(u != NULL);
    const char *sp = strchr(u, ' ');
    assert(sp != NULL && sp > u && sp[1] != '\0');
    FILE *fp = popen("uname -sm", "r");
    if (fp) {
        char buf[512];
        size_t n = fread(buf, 1, sizeof(buf) - 1, fp);
        int rc = pclose(fp);
        buf[n] = '\0';
        while (n > 0 && (buf[n - 1] == '\n' || buf[n - 1] == '\r')) buf[--n] = '\0';
        if (rc == 0 && n > 0) assert(strcmp(u, buf) == 0);
    }
    free(u);
#endif
    printf("[PASS] pion_cli_uname_sm (matches `uname -sm`)\n");
}

static const char *g_lock_path;
static atomic_int g_lock_started;
static atomic_int g_lock_released;
static atomic_int g_lock_saw_released;

static void lock_waiter(void *env) {
    (void)env;
    atomic_store(&g_lock_started, 1);
    int64_t h = pion_fs_lock(g_lock_path);
    assert(h >= 0);
    /* Only granted once the main thread has released its lock. */
    atomic_store(&g_lock_saw_released, atomic_load(&g_lock_released));
    pion_fs_unlock(h);
}

/* The blocking lock excludes trylock and a second blocking locker until it
 * is released (a spawn worker takes it after the main thread). This checks
 * mutual exclusion and acquisition after release deterministically; with no
 * sleep it does not force the worker to be blocked inside flock first, so it
 * does not measure blocking timing. Runs with the MT tests: spawning
 * switches the runtime to multi-threaded mode. */
static void test_fs_lock_blocking(void) {
    char path[700];
    snprintf(path, sizeof(path), "%s/pion_lock_%d.flock", pion_test_tmpdir(), pion_test_getpid());
    g_lock_path = path;
    atomic_store(&g_lock_started, 0);
    atomic_store(&g_lock_released, 0);
    atomic_store(&g_lock_saw_released, 0);
    int64_t h = pion_fs_lock(path);
    assert(h >= 0);
    assert(pion_fs_trylock(path) == -1);
    void *sc = pion_scope_begin();
    pion_scope_spawn(sc, lock_waiter, NULL);
    while (!atomic_load(&g_lock_started)) {
    }
    atomic_store(&g_lock_released, 1);
    pion_fs_unlock(h);
    pion_scope_end(sc);
    assert(atomic_load(&g_lock_saw_released) == 1);
    int64_t t = pion_fs_trylock(path);
    assert(t >= 0);
    pion_fs_unlock(t);
    remove(path);
    printf("[PASS] fs_lock_blocking (pion_fs_lock excludes trylock and a waiting locker)\n");
}

static const char *g_slot_dir = NULL;
static _Atomic int g_slot_started = 0;
static _Atomic int g_slot_released = 0;
static _Atomic int g_slot_saw_released = 0;

static void slot_waiter(void *arg) {
    (void)arg;
    atomic_store(&g_slot_started, 1);
    int64_t h = pion_cli_slot_acquire(g_slot_dir, 1);
    assert(h >= 0);
    atomic_store(&g_slot_saw_released, atomic_load(&g_slot_released));
    pion_cli_slot_release(h);
}

/* Cross-process concurrency slot pool: bounded capacity, fail-open on bad
 * paths/limits, blocking acquire after release, and kernel auto-release on
 * child exit (all synchronized deterministically via atomics/pipes, no sleep). */
static void test_cli_proc_slots(void) {
    char dir[700], missing[750], f0[750], f1[750];
    snprintf(dir, sizeof(dir), "%s/pion_slots_%d", pion_test_tmpdir(), pion_test_getpid());
    snprintf(missing, sizeof(missing), "%s/no_such_dir", dir);
    snprintf(f0, sizeof(f0), "%s/s0.lock", dir);
    snprintf(f1, sizeof(f1), "%s/s1.lock", dir);
    assert(pion_fs_mkdir_excl(dir) == 0);

    /* Fail-open on bad inputs or missing directory. */
    assert(pion_cli_slot_try_acquire(NULL, 2) == -1);
    assert(pion_cli_slot_try_acquire("", 2) == -1);
    assert(pion_cli_slot_try_acquire(dir, 0) == -1);
    assert(pion_cli_slot_try_acquire(dir, -4) == -1);
    assert(pion_cli_slot_acquire(missing, 2) == -1);
    assert(pion_cli_slot_try_acquire(missing, 2) == -1);

    /* Bounded capacity = 2. */
    int64_t a = pion_cli_slot_try_acquire(dir, 2);
    int64_t b = pion_cli_slot_try_acquire(dir, 2);
    assert(a >= 0 && b >= 0);
    assert(pion_cli_slot_try_acquire(dir, 2) == -1);
    pion_cli_slot_release(a);
    int64_t c = pion_cli_slot_try_acquire(dir, 2);
    assert(c >= 0);
    assert(pion_cli_slot_try_acquire(dir, 2) == -1);
    pion_cli_slot_release(b);
    pion_cli_slot_release(c);

    /* Blocking acquire waits until the sole slot is released. */
    g_slot_dir = dir;
    atomic_store(&g_slot_started, 0);
    atomic_store(&g_slot_released, 0);
    atomic_store(&g_slot_saw_released, 0);
    int64_t h = pion_cli_slot_acquire(dir, 1);
    assert(h >= 0);
    assert(pion_cli_slot_try_acquire(dir, 1) == -1);
    void *sc = pion_scope_begin();
    pion_scope_spawn(sc, slot_waiter, NULL);
    while (!atomic_load(&g_slot_started)) {
    }
    atomic_store(&g_slot_released, 1);
    pion_cli_slot_release(h);
    pion_scope_end(sc);
    assert(atomic_load(&g_slot_saw_released) == 1);

#ifndef _WIN32
    /* Cross-process exclusion + OS kernel release on child exit. */
    int p_ready[2], p_go[2];
    assert(pipe(p_ready) == 0 && pipe(p_go) == 0);
    pid_t pid = fork();
    assert(pid >= 0);
    if (pid == 0) {
        close(p_ready[0]);
        close(p_go[1]);
        int64_t ch = pion_cli_slot_acquire(dir, 1);
        if (ch < 0) _exit(2);
        char tag = 'H';
        ssize_t nw = write(p_ready[1], &tag, 1);
        (void)nw;
        char go = 0;
        ssize_t nr = read(p_go[0], &go, 1);
        (void)nr;
        /* Deliberately do NOT call pion_cli_slot_release: kernel drops flock on exit. */
        _exit(0);
    }
    close(p_ready[1]);
    close(p_go[0]);
    char tag = 0;
    assert(read(p_ready[0], &tag, 1) == 1 && tag == 'H');
    assert(pion_cli_slot_try_acquire(dir, 1) == -1);
    close(p_ready[0]);
    close(p_go[1]);
    int st = 0;
    assert(waitpid(pid, &st, 0) == pid && WIFEXITED(st) && WEXITSTATUS(st) == 0);
    int64_t after = pion_cli_slot_try_acquire(dir, 1);
    assert(after >= 0);
    pion_cli_slot_release(after);
#endif

    remove(f0);
    remove(f1);
    assert(pion_fs_rmdir(dir) == 0);
    printf("[PASS] cli_proc_slots (bounded, fail-open, blocking wait, kernel auto-release)\n");
}

/* pion_fs_mkdir_excl_status: 0 created, 1 the name is taken (EEXIST /
 * ERROR_ALREADY_EXISTS, a directory or a file), -1 any other failure — so
 * pionc's staging-directory loops retry only a taken name and fail at once on
 * a real error (missing parent, no permission) without probing again. */
static void test_fs_mkdir_excl_status(void) {
    char base[600], sub[700], file[700], orphan[700];
    snprintf(base, sizeof(base), "%s/pion_mks_%d", pion_test_tmpdir(), pion_test_getpid());
    snprintf(sub, sizeof(sub), "%s/sub", base);
    snprintf(file, sizeof(file), "%s/file", base);
    snprintf(orphan, sizeof(orphan), "%s/missing/child", base);
    assert(pion_fs_mkdir_excl_status(NULL) == -1);
    assert(pion_fs_mkdir_excl_status("") == -1);
    assert(pion_fs_mkdir_excl_status(base) == 0);
    assert(pion_fs_mkdir_excl_status(base) == 1);
    assert(pion_fs_mkdir_excl(base) == -1); /* the 0 / -1 contract is unchanged */
    assert(pion_fs_mkdir_excl_status(sub) == 0);
    assert(pion_fs_mkdir_excl_status(sub) == 1);
    FILE *f = fopen(file, "w");
    assert(f);
    fclose(f);
    assert(pion_fs_mkdir_excl_status(file) == 1);
    assert(pion_fs_mkdir_excl_status(orphan) == -1); /* missing parent */
    assert(pion_fs_lstat_kind(orphan) == 0);
    char *sizes = pion_cli_cas_bucket_sizes_nofollow(base, "missing", "");
    assert(sizes && !*sizes);
    free(sizes);
    assert(!pion_cli_cas_bucket_sizes_nofollow(base, "missing", "file"));
    char item[740];
    snprintf(item, sizeof(item), "%s/item", sub);
    f = fopen(item, "wb");
    assert(f && fwrite("abc", 1, 3, f) == 3);
    fclose(f);
    sizes = pion_cli_cas_bucket_sizes_nofollow(base, "sub", "item\n\n..\n../file\nmissing\nitem");
    assert(sizes && !strcmp(sizes, "3\n-1\n-1\n-1\n-1\n3\n"));
    free(sizes);
#ifndef _WIN32
    char alias[740];
    snprintf(alias, sizeof(alias), "%s/alias", sub);
    assert(symlink("item", alias) == 0);
    sizes = pion_cli_cas_bucket_sizes_nofollow(base, "sub", "alias\nitem\n");
    assert(sizes && !strcmp(sizes, "-1\n3\n"));
    free(sizes);
    assert(unlink(alias) == 0);
#endif
    assert(remove(item) == 0);
#ifndef _WIN32
    char ro[700], ro_child[700];
    snprintf(ro, sizeof(ro), "%s/ro", base);
    snprintf(ro_child, sizeof(ro_child), "%s/ro/child", base);
    assert(chmod(base, 0755) == 0); /* only `ro` itself refuses the create */
    assert(mkdir(ro, 0555) == 0);
    if (geteuid() != 0) {
        assert(pion_fs_mkdir_excl_status(ro_child) == -1); /* EACCES */
    } else {
        pid_t pid = fork();
        assert(pid >= 0);
        if (pid == 0) {
            if (setgid(65534) != 0 || setuid(65534) != 0) _exit(2);
            _exit(pion_fs_mkdir_excl_status(ro_child) == -1 ? 0 : 1);
        }
        int st = 0;
        assert(waitpid(pid, &st, 0) == pid);
        assert(WIFEXITED(st) && WEXITSTATUS(st) == 0);
    }
    assert(pion_fs_lstat_kind(ro_child) == 0);
    assert(rmdir(ro) == 0);
#endif
    assert(remove(file) == 0);
    assert(pion_fs_rmdir(sub) == 0);
    assert(pion_fs_rmdir(base) == 0);
    printf("[PASS] fs_mkdir_excl_status (created 0 / taken 1 / error -1)\n");
}

/* pion_cli_next_seq: strictly increasing on one thread, and 8 threads taking
 * 4096 values each get 32768 distinct values (pionc names a staging
 * directory per call, so two threads of one process never share one). */
#define SEQ_THREADS 8
#define SEQ_PER_THREAD 4096
static int64_t g_seq_vals[SEQ_THREADS * SEQ_PER_THREAD];
static atomic_int g_seq_slot;

static void seq_worker(void *env) {
    (void)env;
    int slot = atomic_fetch_add(&g_seq_slot, 1);
    assert(slot >= 0 && slot < SEQ_THREADS);
    int64_t *out = g_seq_vals + (size_t)slot * SEQ_PER_THREAD;
    for (int i = 0; i < SEQ_PER_THREAD; i++) {
        out[i] = pion_cli_next_seq();
        if (i > 0) assert(out[i] > out[i - 1]);
    }
}

static int cmp_i64(const void *a, const void *b) {
    int64_t x = *(const int64_t *)a, y = *(const int64_t *)b;
    return (x > y) - (x < y);
}

static void test_mt_cli_next_seq(void) {
    int64_t a = pion_cli_next_seq();
    int64_t b = pion_cli_next_seq();
    assert(a >= 0 && b == a + 1);
    atomic_store(&g_seq_slot, 0);
    void *sc = pion_scope_begin();
    for (int i = 0; i < SEQ_THREADS; i++) {
        pion_scope_spawn(sc, seq_worker, NULL);
    }
    pion_scope_end(sc);
    assert(atomic_load(&g_seq_slot) == SEQ_THREADS);
    size_t n = (size_t)SEQ_THREADS * SEQ_PER_THREAD;
    qsort(g_seq_vals, n, sizeof(int64_t), cmp_i64);
    /* No duplicate and no gap: exactly b+1 .. b+n were handed out. */
    for (size_t i = 0; i < n; i++) {
        assert(g_seq_vals[i] == b + 1 + (int64_t)i);
    }
    assert(pion_cli_next_seq() == b + 1 + (int64_t)n);
    printf("[PASS] mt_cli_next_seq (%d threads x %d, all distinct)\n", SEQ_THREADS, SEQ_PER_THREAD);
}

static void test_utf8_paths_and_embedded_nul(int argc, char **argv) {
    void *w = pion_world_init(argc, argv);
    int32_t ok = 0;
    char root[600];
    snprintf(root, sizeof(root), "%s/pion_u8_%d", pion_test_tmpdir(), pion_test_getpid());
#ifdef _WIN32
    /* Exercise drive-letter paths spelled with forward slashes (C:/...). */
    if (root[0] && root[1] == ':') {
        for (char *q = root; *q; q++) if (*q == '\\') *q = '/';
    }
#endif
    /* Chinese, a space and a non-BMP emoji (a UTF-16 surrogate pair). */
    char dir[700];
    snprintf(dir, sizeof(dir), "%s/中文 目录 \xF0\x9F\x9A\x80", root);
    void *dir_s = pion_str_from_cstr(dir, -1);
    void *sub_s = u8s(dir, "/子目录");
    assert(pion_world_fs_mkdir_p(w, sub_s) == 1);
    assert(pion_world_fs_mkdir_p(w, sub_s) == 1);
    assert(pion_world_fs_is_dir(w, dir_s) == 1 && pion_world_fs_is_dir(w, sub_s) == 1);
    assert(pion_world_fs_exists(w, sub_s) == 1);

    /* File named with CJK Extension B U+20000 (also a surrogate pair). */
    char file[800];
    snprintf(file, sizeof(file), "%s/文件 \xF0\xA0\x80\x80.txt", dir);
    void *file_s = pion_str_from_cstr(file, -1);
    void *body = pion_str_from_cstr("héllo 🚀 world\n", -1);
    int64_t blen = pion_str_len(body);
    assert(pion_world_fs_mtime_ms(w, file_s) == -1);
    assert(pion_world_fs_write(w, file_s, body) == 1);
    assert(pion_world_fs_exists(w, file_s) == 1 && pion_world_fs_is_dir(w, file_s) == 0);
    assert(pion_world_fs_size(w, file_s) == blen);
    assert(pion_world_fs_mtime_ms(w, file_s) > 1700000000000LL);
    void *rd = pion_world_fs_read(w, file_s, &ok);
    assert(ok == 1 && pion_str_eq(rd, body) == 1);
    pion_rc_dec(rd);
    assert(pion_world_fs_append(w, file_s, body) == 1);
    assert(pion_world_fs_size(w, file_s) == 2 * blen);
    void *ls = pion_world_fs_lstat(w, file_s, &ok);
    assert(ok == 1 && strncmp(((PionString *)ls)->data, "file|", 5) == 0);
    pion_rc_dec(ls);
    ls = pion_world_fs_lstat(w, dir_s, &ok);
    assert(ok == 1 && strncmp(((PionString *)ls)->data, "dir|", 4) == 0);
    pion_rc_dec(ls);
    assert(pion_world_fs_chmod(w, file_s, 0644) == 1);

    /* Bytes, atomic replace, nofollow range read and read-only map. */
    void *bytes = pion_bytes_new(6);
    for (int i = 0; i < 6; i++) pion_bytes_set(bytes, i, 'A' + i);
    assert(pion_world_fs_write_bytes(w, file_s, bytes) == 1);
    void *rb = pion_world_fs_read_bytes(w, file_s, &ok);
    assert(ok == 1 && pion_bytes_len(rb) == 6 && pion_bytes_get(rb, 5) == 'F');
    pion_rc_dec(rb);
    for (int i = 0; i < 6; i++) pion_bytes_set(bytes, i, 'a' + i);
    assert(pion_fs_write_atomic_bytes(file_s, bytes) == 1);
    assert(pion_fs_write_atomic_bytes(file_s, bytes) == 1);
    void *rng = pion_world_fs_read_range_nofollow(w, file_s, 2, 3, 6, &ok);
    assert(ok == 1 && pion_bytes_len(rng) == 3 && pion_bytes_get(rng, 0) == 'c' &&
           pion_bytes_get(rng, 2) == 'e');
    pion_rc_dec(rng);
    void *mm = pion_fs_mmap_ro(file_s, &ok);
    assert(ok == 1 && pion_bytes_len(mm) == 6 && pion_bytes_get(mm, 1) == 'b');
    pion_rc_dec(mm);

    /* Listing converts names back to UTF-8 and sorts them by bytes. */
    const char *names[] = {"c.txt", "b-\xC3\xA9.txt", "a-\xF0\x9F\x9A\x80.txt"};
    for (int i = 0; i < 3; i++) {
        char nb[16];
        snprintf(nb, sizeof(nb), "/%s", names[i]);
        void *ps = u8s(dir, nb);
        assert(pion_world_fs_write(w, ps, body) == 1);
        pion_rc_dec(ps);
    }
    const char *sorted[] = {"a-\xF0\x9F\x9A\x80.txt", "b-\xC3\xA9.txt", "c.txt",
                            "子目录", "文件 \xF0\xA0\x80\x80.txt"};
#ifdef _WIN32
    /* An entry that is not valid UTF-16 (unpaired surrogate) is omitted. */
    wchar_t lone[1024];
    int wl = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, dir, -1, lone, 1000);
    assert(wl > 0);
    lone[wl - 1] = L'/';
    lone[wl] = L'x';
    lone[wl + 1] = (wchar_t)0xD800;
    lone[wl + 2] = L'\0';
    HANDLE lh = CreateFileW(lone, GENERIC_WRITE, 0, NULL, CREATE_NEW, FILE_ATTRIBUTE_NORMAL, NULL);
    if (lh != INVALID_HANDLE_VALUE) CloseHandle(lh);
#endif
    void *ents = pion_world_fs_list_dir(w, dir_s);
    assert(pion_arr_len(ents) == 5);
    for (int i = 0; i < 5; i++) {
        assert(u8_str_is((void *)(uintptr_t)pion_arr_get(ents, i), sorted[i]));
    }
    pion_rc_dec(ents);
#ifdef _WIN32
    if (lh != INVALID_HANDLE_VALUE) assert(DeleteFileW(lone));
#endif

    /* Exclusive mkdir, rmdir and the kernel file lock on UTF-8 names. */
    char excl[800], excl_rm[800], lockp[800];
    snprintf(excl, sizeof(excl), "%s/独占 \xF0\x9F\x94\x92", dir);
    snprintf(excl_rm, sizeof(excl_rm), "%s/删目录 \xF0\x9F\x94\x92", dir);
    snprintf(lockp, sizeof(lockp), "%s/锁 \xF0\x9F\x94\x92.flock", dir);
    assert(pion_fs_mkdir_excl(excl) == 0);
    assert(pion_fs_mkdir_excl(excl) == -1);
    void *excl_s = pion_str_from_cstr(excl, -1);
    assert(pion_world_fs_is_dir(w, excl_s) == 1);
    assert(pion_fs_mkdir_excl(excl_rm) == 0);
    void *excl_rm_s = pion_str_from_cstr(excl_rm, -1);
    assert(pion_world_fs_is_dir(w, excl_rm_s) == 1);
    assert(pion_fs_rmdir(excl_rm) == 0);
    assert(pion_fs_rmdir(excl_rm) == -1);
    assert(pion_world_fs_exists(w, excl_rm_s) == 0);
    pion_rc_dec(excl_rm_s);
    int64_t lk = pion_fs_trylock(lockp);
    assert(lk >= 0);
    assert(pion_fs_trylock(lockp) == -1);
    pion_fs_unlock(lk);
    lk = pion_fs_trylock(lockp);
    assert(lk >= 0);
    pion_fs_unlock(lk);
    void *lock_s = pion_str_from_cstr(lockp, -1);
    assert(pion_world_fs_exists(w, lock_s) == 1);
    /* NULL / empty paths never reach the OS; the pid names pionc temp files. */
    assert(pion_fs_mkdir_excl(NULL) == -1 && pion_fs_mkdir_excl("") == -1);
    assert(pion_fs_rmdir(NULL) == -1 && pion_fs_rmdir("") == -1);
    assert(pion_fs_trylock(NULL) == -1 && pion_fs_trylock("") == -1);
    pion_fs_unlock(-1);
    assert(pion_fs_lock(NULL) == -1 && pion_fs_lock("") == -1);
    assert(pion_cli_getpid() > 0);
#if defined(_WIN32) && (defined(_M_ARM64) || defined(__aarch64__))
    assert(pion_cli_is_windows() == 2);
#elif defined(_WIN32)
    assert(pion_cli_is_windows() == 1);
#else
    assert(pion_cli_is_windows() == 0);
#endif
#if defined(__linux__) && defined(__x86_64__)
    assert(pion_cli_linux_host_arch() == 1);
#elif defined(__linux__) && defined(__aarch64__)
    assert(pion_cli_linux_host_arch() == 2);
#elif defined(__linux__) && defined(__riscv) && defined(__riscv_xlen) && (__riscv_xlen == 64)
    assert(pion_cli_linux_host_arch() == 3);
#else
    assert(pion_cli_linux_host_arch() == 0);
#endif

    /* Rename between UTF-8 names (replacing an existing target), then delete. */
    void *moved_s = u8s(dir, "/移动 \xF0\x9F\x9A\x80.bin");
    assert(pion_world_fs_write(w, moved_s, body) == 1);
    assert(pion_world_fs_rename(w, file_s, moved_s) == 1);
    assert(pion_world_fs_exists(w, file_s) == 0 && pion_world_fs_size(w, moved_s) == 6);

    /* Embedded NUL: refused, and `<prefix>` is never created, read or removed. */
    void *real_s = u8s(dir, "/real");
    assert(pion_world_fs_write(w, real_s, body) == 1);
    char realp[800], ghost[800];
    snprintf(realp, sizeof(realp), "%s/real", dir);
    snprintf(ghost, sizeof(ghost), "%s/ghost", dir);
    void *ghost_s = pion_str_from_cstr(ghost, -1);
    void *real_nul = u8s_nul(realp, "junk");
    void *ghost_nul = u8s_nul(ghost, "x/y");
    void *dir_nul = u8s_nul(dir, "zz");
    assert(pion_world_fs_exists(w, real_nul) == 0);
    assert(pion_world_fs_is_dir(w, dir_nul) == 0);
    assert(pion_world_fs_size(w, real_nul) == -1);
    assert(pion_world_fs_mtime_ms(w, real_nul) == -1);
    void *r = pion_world_fs_read(w, real_nul, &ok);
    assert(ok == 0);
    pion_rc_dec(r);
    r = pion_world_fs_read_bytes(w, real_nul, &ok);
    assert(ok == 0);
    pion_rc_dec(r);
    r = pion_world_fs_lstat(w, real_nul, &ok);
    assert(ok == 0);
    pion_rc_dec(r);
    r = pion_world_fs_readlink(w, real_nul, &ok);
    assert(ok == 0);
    pion_rc_dec(r);
    r = pion_world_fs_read_range_nofollow(w, real_nul, 0, 1, blen, &ok);
    assert(ok == 0);
    pion_rc_dec(r);
    r = pion_fs_mmap_ro(real_nul, &ok);
    assert(ok == 0);
    pion_rc_dec(r);
    r = pion_world_fs_list_dir(w, dir_nul);
    assert(pion_arr_len(r) == 0);
    pion_rc_dec(r);
    assert(pion_world_fs_chmod(w, real_nul, 0644) == 0);
    assert(pion_world_fs_remove(w, real_nul) == 0);
    assert(pion_world_fs_exists(w, real_s) == 1);
    assert(pion_world_fs_rename(w, real_nul, ghost_s) == 0);
    assert(pion_world_fs_rename(w, real_s, ghost_nul) == 0);
    assert(pion_world_fs_exists(w, real_s) == 1);
    assert(pion_world_fs_write(w, ghost_nul, body) == 0);
    assert(pion_world_fs_write_bytes(w, ghost_nul, bytes) == 0);
    assert(pion_world_fs_append(w, ghost_nul, body) == 0);
    assert(pion_fs_write_atomic_bytes(ghost_nul, bytes) == 0);
    assert(pion_world_fs_mkdir_p(w, ghost_nul) == 0);
    assert(pion_world_fs_symlink(w, real_s, ghost_nul) == 0);
    assert(pion_world_fs_symlink(w, real_nul, ghost_s) == 0);
    /* The `const char *` entries are fed through pion_fs_cpath, which refuses
     * the NUL path; both entries refuse NULL. */
    PionString *gn = (PionString *)ghost_nul;
    PionString *gs = (PionString *)ghost_s;
    assert(pion_fs_cpath(gn->data, gn->len) == NULL);
    assert(pion_fs_cpath(gs->data, gs->len) == gs->data);
    assert(pion_fs_cpath(gs->data, 0) == NULL && pion_fs_cpath(NULL, 4) == NULL);
    assert(pion_fs_mkdir_excl(pion_fs_cpath(gn->data, gn->len)) == -1);
    assert(pion_fs_rmdir(pion_fs_cpath(gn->data, gn->len)) == -1);
    assert(pion_fs_trylock(pion_fs_cpath(gn->data, gn->len)) == -1);
    assert(pion_fs_canon_path(pion_fs_cpath(gn->data, gn->len)) == NULL);
    assert(pion_world_fs_exists(w, ghost_s) == 0);
    ls = pion_world_fs_lstat(w, ghost_s, &ok);
    assert(ok == 0);
    pion_rc_dec(ls);
    ents = pion_world_fs_list_dir(w, dir_s);
    for (int64_t i = 0; i < pion_arr_len(ents); i++) {
        void *e = (void *)(uintptr_t)pion_arr_get(ents, i);
        assert(!u8_str_is(e, "ghost"));
        assert(strncmp(((PionString *)e)->data, "ghost.piontmp", 13) != 0);
    }
    pion_rc_dec(ents);

#ifdef _WIN32
    /* Invalid UTF-8 never reaches the OS (no U+FFFD substitution). */
    const char *bad[] = {"/bad\xFF\xFE.txt", "/cesu\xED\xA0\x80.txt", "/over\xC0\xAF.txt",
                         "/cut\xF0\x9F\x9A.txt"};
    for (int i = 0; i < 4; i++) {
        void *bs = u8s(dir, bad[i]);
        assert(pion_world_fs_write(w, bs, body) == 0);
        assert(pion_world_fs_mkdir_p(w, bs) == 0);
        assert(pion_world_fs_exists(w, bs) == 0);
        pion_rc_dec(bs);
    }
    char badc[800];
    snprintf(badc, sizeof(badc), "%s/bad\xFF", dir);
    assert(pion_fs_mkdir_excl(badc) == -1);
    assert(pion_fs_rmdir(badc) == -1);
    assert(pion_fs_trylock(badc) == -1);
    assert(pion_fs_canon_path(badc) == NULL);
    ents = pion_world_fs_list_dir(w, dir_s);
    assert(pion_arr_len(ents) == 8);
    pion_rc_dec(ents);
#endif

#ifdef _WIN32
    /* UNC paths: mkdir_p starts after `\\server\share\` (either slash) and
     * accepts the share itself. The local admin share needs the runner to
     * expose it, so whether it ran is printed; PION_REQUIRE_WIN_UNC=1 makes
     * any skip (including a non-drive temp dir) a hard failure. */
    {
        const char *req = getenv("PION_REQUIRE_WIN_UNC");
        int require_unc = req && strcmp(req, "1") == 0;
        int unc_exercised = 0;
        if (dir[1] == ':') {
            char share[24], share_sl[32], probe[900], unc[960], local[960];
            snprintf(share, sizeof(share), "//127.0.0.1/%c$", dir[0]);
            snprintf(share_sl, sizeof(share_sl), "%s/", share);
            snprintf(probe, sizeof(probe), "%s%s", share, dir + 2);
            snprintf(unc, sizeof(unc), "%s/unc 目录/a/b", probe);
            snprintf(local, sizeof(local), "%s/unc 目录/a/b", dir);
            void *probe_s = pion_str_from_cstr(probe, -1);
            if (pion_world_fs_is_dir(w, probe_s)) {
                const char *roots[] = {share, share_sl};
                for (int i = 0; i < 2; i++) {
                    void *rs = pion_str_from_cstr(roots[i], -1);
                    assert(pion_world_fs_mkdir_p(w, rs) == 1);
                    pion_rc_dec(rs);
                }
                const char *missing[] = {"//127.0.0.1/__pion_no_such_share__",
                                         "//127.0.0.1/__pion_no_such_share__/", "//127.0.0.1", "//"};
                for (int i = 0; i < 4; i++) {
                    void *ms = pion_str_from_cstr(missing[i], -1);
                    assert(pion_world_fs_mkdir_p(w, ms) == 0);
                    pion_rc_dec(ms);
                }
                void *unc_s = pion_str_from_cstr(unc, -1);
                assert(pion_world_fs_mkdir_p(w, unc_s) == 1);
                assert(pion_world_fs_mkdir_p(w, unc_s) == 1);
                void *local_s = pion_str_from_cstr(local, -1);
                assert(pion_world_fs_is_dir(w, local_s) == 1);
                for (int i = 0; i < 3; i++) {
                    assert(pion_test_rmdir_u8(local) == 0);
                    *strrchr(local, '/') = '\0';
                }
                pion_rc_dec(local_s);
                pion_rc_dec(unc_s);
                unc_exercised = 1;
                printf("  utf8_paths: UNC mkdir_p via %s ok\n", share_sl);
            } else {
                printf("  utf8_paths: UNC path %s not reachable, UNC mkdir_p skipped\n", probe);
            }
            pion_rc_dec(probe_s);
        } else {
            printf("  utf8_paths: temp dir '%s' has no drive prefix, UNC mkdir_p skipped\n", dir);
        }
        if (require_unc && !unc_exercised) {
            fprintf(stderr, "FAIL: PION_REQUIRE_WIN_UNC=1 but UNC mkdir_p assertions did not run\n");
            exit(1);
        }
    }

    /* nofollow range read checks the opened object: a junction (a reparse
     * point, creatable without admin rights) is refused even for 0 bytes. */
    {
        char jp[800], jt[800];
        snprintf(jp, sizeof(jp), "%s/junc", dir);
        snprintf(jt, sizeof(jt), "%s/子目录", dir);
        wchar_t wj[1024], wt[1024], cmd[2200];
        assert(MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, jp, -1, wj, 1024) > 0);
        assert(MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, jt, -1, wt, 1024) > 0);
        for (wchar_t *q = wj; *q; q++) if (*q == L'/') *q = L'\\';
        for (wchar_t *q = wt; *q; q++) if (*q == L'/') *q = L'\\';
        swprintf(cmd, 2200, L"cmd /c mklink /J \"%ls\" \"%ls\" >NUL", wj, wt);
        assert(_wsystem(cmd) == 0);
        DWORD ja = GetFileAttributesW(wj);
        assert(ja != INVALID_FILE_ATTRIBUTES && (ja & FILE_ATTRIBUTE_REPARSE_POINT));
        void *j_s = pion_str_from_cstr(jp, -1);
        void *jr = pion_world_fs_read_range_nofollow(w, j_s, 0, 0, 0, &ok);
        assert(ok == 0);
        pion_rc_dec(jr);
        pion_rc_dec(j_s);
        assert(RemoveDirectoryW(wj));
    }
#endif

    /* A 0-byte regular file reads back as 0 bytes. */
    {
        void *z_s = u8s(dir, "/零.bin");
        void *zb = pion_bytes_new(0);
        assert(pion_world_fs_write_bytes(w, z_s, zb) == 1);
        void *zr = pion_world_fs_read_range_nofollow(w, z_s, 0, 0, 0, &ok);
        assert(ok == 1 && pion_bytes_len(zr) == 0);
        pion_rc_dec(zr);
        zr = pion_world_fs_read_range_nofollow(w, z_s, 0, 0, 1, &ok);
        assert(ok == 0);
        pion_rc_dec(zr);
        assert(pion_world_fs_remove(w, z_s) == 1);
        pion_rc_dec(zb);
        pion_rc_dec(z_s);
    }

    /* Atomic write never truncates or removes a file that already holds a
     * candidate temporary name (`<path>.piontmp.<pid>.<seq>`): sentinels
     * cover seq 0..63, so the first calls collide until a free name. */
    {
        char tgt[800], sen[900];
        snprintf(tgt, sizeof(tgt), "%s/atomic \xF0\x9F\x9A\x80.bin", dir);
        void *tgt_s = pion_str_from_cstr(tgt, -1);
        void *sent = pion_str_from_cstr("SENTINEL", 8);
        for (int i = 0; i < 64; i++) {
            snprintf(sen, sizeof(sen), "%s.piontmp.%d.%d", tgt, pion_test_getpid(), i);
            void *ss = pion_str_from_cstr(sen, -1);
            assert(pion_world_fs_write(w, ss, sent) == 1);
            pion_rc_dec(ss);
        }
        int wrote = 0;
        for (int tries = 0; tries < 80 && !wrote; tries++) {
            wrote = pion_fs_write_atomic_bytes(tgt_s, bytes);
        }
        assert(wrote == 1);
        void *tb = pion_world_fs_read_bytes(w, tgt_s, &ok);
        assert(ok == 1 && pion_bytes_len(tb) == 6 && pion_bytes_get(tb, 0) == 'a');
        pion_rc_dec(tb);
        for (int i = 0; i < 64; i++) {
            snprintf(sen, sizeof(sen), "%s.piontmp.%d.%d", tgt, pion_test_getpid(), i);
            void *ss = pion_str_from_cstr(sen, -1);
            void *sr = pion_world_fs_read(w, ss, &ok);
            assert(ok == 1 && pion_str_eq(sr, sent) == 1);
            pion_rc_dec(sr);
            assert(pion_world_fs_remove(w, ss) == 1);
            pion_rc_dec(ss);
        }
        ents = pion_world_fs_list_dir(w, dir_s);
        for (int64_t i = 0; i < pion_arr_len(ents); i++) {
            const char *en = ((PionString *)(uintptr_t)pion_arr_get(ents, i))->data;
            assert(strstr(en, ".piontmp.") == NULL);
        }
        pion_rc_dec(ents);
        assert(pion_world_fs_remove(w, tgt_s) == 1);
        pion_rc_dec(sent);
        pion_rc_dec(tgt_s);
    }

    /* A path longer than the stack conversion buffer (heap fallback), while
     * staying under macOS PATH_MAX (1024 bytes): 6 components of 88 ASCII +
     * 1 CJK char -> > 512 UTF-16 units (~540 + dir) and ~600-660 UTF-8 bytes. */
    char deep[1400];
    int dl = snprintf(deep, sizeof(deep), "%s", dir);
    for (int i = 0; i < 6; i++) {
        deep[dl++] = '/';
        memset(deep + dl, 'a', 88);
        dl += 88;
        memcpy(deep + dl, "\xE9\x95\xBF", 3);
        dl += 3;
    }
    deep[dl] = '\0';
    void *deep_s = pion_str_from_cstr(deep, dl);
    int deep_ok = pion_world_fs_mkdir_p(w, deep_s);
#ifndef _WIN32
    assert(deep_ok == 1);
#endif
    assert(pion_world_fs_is_dir(w, deep_s) == deep_ok);
    /* Windows without long-path support may stop part way: remove what exists. */
    while (dl > (int)strlen(dir)) {
        int rc = pion_test_rmdir_u8(deep);
#ifndef _WIN32
        assert(rc == 0);
#else
        (void)rc;
#endif
        while (deep[--dl] != '/') {}
        deep[dl] = '\0';
    }
    pion_rc_dec(deep_s);

    /* Cleanup. */
    assert(pion_world_fs_remove(w, moved_s) == 1);
    assert(pion_world_fs_exists(w, moved_s) == 0);
    assert(pion_world_fs_remove(w, real_s) == 1);
    assert(pion_world_fs_remove(w, lock_s) == 1);
    for (int i = 0; i < 3; i++) {
        char nb[16];
        snprintf(nb, sizeof(nb), "/%s", names[i]);
        void *ps = u8s(dir, nb);
        assert(pion_world_fs_remove(w, ps) == 1);
        pion_rc_dec(ps);
    }
    assert(pion_test_rmdir_u8(excl) == 0);
    char subp[800];
    snprintf(subp, sizeof(subp), "%s/子目录", dir);
    assert(pion_test_rmdir_u8(subp) == 0);
    assert(pion_test_rmdir_u8(dir) == 0);
    assert(pion_test_rmdir_u8(root) == 0);

    void *objs[] = {dir_s, sub_s, file_s, body, bytes, excl_s, lock_s, moved_s, real_s,
                    ghost_s, real_nul, ghost_nul, dir_nul};
    for (size_t i = 0; i < sizeof(objs) / sizeof(objs[0]); i++) pion_rc_dec(objs[i]);
    pion_rc_dec(w);
    printf("[PASS] utf8_paths_and_embedded_nul\n");
}

static int run_utf8_proc_echo(int argc, char **argv) {
    void *w = pion_world_init(argc, argv);
    int64_t n = pion_world_argc(w);
    assert(n >= 4);
    void *out_s = pion_world_argv(w, 2);
    void *mode_s = pion_world_argv(w, 3);
    const char *mode = ((PionString *)mode_s)->data;
    int with_exe = (strcmp(mode, "write") == 0);
    int rc = (strcmp(mode, "exit7") == 0) ? 7 : 0;

    size_t cap = 256, len = 0;
    char *buf = (char *)malloc(cap);
    assert(buf != NULL);
    int64_t start = with_exe ? 0 : 4;
    for (int64_t i = start; i < n; i++) {
        if (with_exe && i >= 1 && i <= 3) continue;
        if (len > 0 || (with_exe && i > 0) || (!with_exe && i > 4)) {
            if (len + 1 > cap) {
                cap *= 2;
                buf = (char *)realloc(buf, cap);
                assert(buf != NULL);
            }
            buf[len++] = '\x1f';
        }
        void *s = pion_world_argv(w, i);
        size_t sl = (size_t)pion_str_len(s);
        while (len + sl > cap) {
            cap *= 2;
            buf = (char *)realloc(buf, cap);
            assert(buf != NULL);
        }
        if (sl) memcpy(buf + len, ((PionString *)s)->data, sl);
        len += sl;
        pion_rc_dec(s);
    }

    if (with_exe) {
        void *pay = pion_str_from_cstr(buf, (int64_t)len);
        assert(pion_world_fs_write(w, out_s, pay) == 1);
        pion_rc_dec(pay);
    } else {
        if (strcmp(mode, "print-err") == 0) {
            fprintf(stderr, "noisy-stderr-\xE9\x9B\xAA\xF0\x9F\x8C\x8C\n");
            fflush(stderr);
        }
#ifdef _WIN32
        _setmode(_fileno(stdout), _O_BINARY);
#endif
        if (len) assert(fwrite(buf, 1, len, stdout) == len);
        fflush(stdout);
    }
    free(buf);
    pion_rc_dec(mode_s);
    pion_rc_dec(out_s);
    pion_rc_dec(w);
    return rc;
}

static void u8_proc_push_bytes(void *arr, const char *data, size_t len) {
    void *s = pion_str_from_cstr(data, (int64_t)len);
    pion_arr_push_owned(arr, (int64_t)(uintptr_t)s);
}

static void u8_proc_push_cstr(void *arr, const char *s) {
    u8_proc_push_bytes(arr, s, strlen(s));
}

static void test_utf8_proc_exec(int argc, char **argv) {
    void *w = pion_world_init(argc, argv);
    int32_t ok = 0;
    char root[512], dir[640], exe[768], outp[768], missing[768];
    snprintf(root, sizeof(root), "%s/pion_u8_proc_%d", pion_test_tmpdir(), pion_test_getpid());
#ifdef _WIN32
    if (root[0] && root[1] == ':') {
        for (char *q = root; *q; q++) if (*q == '\\') *q = '/';
    }
#endif
    snprintf(dir, sizeof(dir), "%s/\xE9\x9B\xAA\xF0\x9F\x8C\x8C \xE7\x9B\xAE\xE5\xBD\x95", root);
#ifdef _WIN32
    snprintf(exe, sizeof(exe), "%s/\xE5\xAD\x90\xE7\xA8\x8B\xE5\xBA\x8F \xE9\x9B\xAA.exe", dir);
#else
    snprintf(exe, sizeof(exe), "%s/\xE5\xAD\x90\xE7\xA8\x8B\xE5\xBA\x8F \xE9\x9B\xAA", dir);
#endif
    snprintf(outp, sizeof(outp), "%s/\xE8\xBE\x93\xE5\x87\xBA \xE9\x9B\xAA.txt", dir);
    snprintf(missing, sizeof(missing), "%s/\xE4\xB8\x8D\xE5\xAD\x98\xE5\x9C\xA8_\xE9\x9B\xAA\xF0\x9F\x8C\x8C", dir);

    void *dir_s = pion_str_from_cstr(dir, -1);
    void *exe_s = pion_str_from_cstr(exe, -1);
    void *out_s = pion_str_from_cstr(outp, -1);
    void *self_s = pion_world_argv(w, 0);
    assert(pion_world_fs_mkdir_p(w, dir_s) == 1);
    void *self_bytes = pion_world_fs_read_bytes(w, self_s, &ok);
    assert(ok == 1 && pion_bytes_len(self_bytes) > 0);
    assert(pion_world_fs_write_bytes(w, exe_s, self_bytes) == 1);
    assert(pion_world_fs_chmod(w, exe_s, 0755) == 1);
    pion_rc_dec(self_bytes);
    pion_rc_dec(self_s);

    /* Build a long UTF-8 argument (> 512 UTF-16 code units) to exercise heap conversion + pion_wfree. */
    const char *unit = "\xE9\x9B\xAA\xF0\x9F\x8C\x8C ";
    size_t ulen = strlen(unit);
    size_t long_len = ulen * 200u;
    char *long_arg = (char *)malloc(long_len + 1u);
    assert(long_arg != NULL);
    for (size_t i = 0; i < 200u; i++) memcpy(long_arg + i * ulen, unit, ulen);
    long_arg[long_len] = '\0';

    const char *arg_emoji = "\xE9\x9B\xAA\xF0\x9F\x8C\x8C";
    const char *arg_quote = "\xE4\xB8\xAD\xE6\x96\x87 \"\xE5\xBC\x95\xE5\x8F\xB7\" \xE7\xA9\xBA\xE6\xA0\xBC \xE9\x9B\xAA\xF0\x9F\x8C\x8C \\";
    const char *arg_empty = "";

    size_t want_len = strlen(arg_emoji) + 1 + strlen(arg_quote) + 1 + strlen(arg_empty) + 1 + long_len;
    char *want = (char *)malloc(want_len + 1u);
    assert(want != NULL);
    size_t wp = 0;
    memcpy(want + wp, arg_emoji, strlen(arg_emoji)); wp += strlen(arg_emoji); want[wp++] = '\x1f';
    memcpy(want + wp, arg_quote, strlen(arg_quote)); wp += strlen(arg_quote); want[wp++] = '\x1f';
    memcpy(want + wp, arg_empty, strlen(arg_empty)); wp += strlen(arg_empty); want[wp++] = '\x1f';
    memcpy(want + wp, long_arg, long_len); wp += long_len;
    want[wp] = '\0';
    assert(wp == want_len);

    /* Case 1-4: pion_world_exec with non-ASCII exe path, emoji, spaces+quotes+bs, empty arg, long arg. */
    (void)pion_world_fs_remove(w, out_s);
    void *cmd_w = pion_arr_new(8, 1);
    u8_proc_push_cstr(cmd_w, exe);
    u8_proc_push_cstr(cmd_w, "--utf8-proc-echo");
    u8_proc_push_cstr(cmd_w, outp);
    u8_proc_push_cstr(cmd_w, "write");
    u8_proc_push_cstr(cmd_w, arg_emoji);
    u8_proc_push_cstr(cmd_w, arg_quote);
    u8_proc_push_cstr(cmd_w, arg_empty);
    u8_proc_push_bytes(cmd_w, long_arg, long_len);
    assert(pion_world_exec(w, cmd_w) == 0);
    pion_rc_dec(cmd_w);

    size_t want_wlen = strlen(exe) + 1 + want_len;
    char *want_w = (char *)malloc(want_wlen + 1u);
    assert(want_w != NULL);
    memcpy(want_w, exe, strlen(exe));
    want_w[strlen(exe)] = '\x1f';
    memcpy(want_w + strlen(exe) + 1, want, want_len + 1u);
    void *fcontent = pion_world_fs_read(w, out_s, &ok);
    assert(ok == 1 && (size_t)pion_str_len(fcontent) == want_wlen);
    assert(memcmp(((PionString *)fcontent)->data, want_w, want_wlen) == 0);
    pion_rc_dec(fcontent);
    assert(pion_world_fs_remove(w, out_s) == 1);
    free(want_w);

    /* Case 5: pion_world_exec_capture and pion_world_exec_capture_bytes byte-for-byte parity (+ stderr silenced). */
    void *cmd_c = pion_arr_new(8, 1);
    u8_proc_push_cstr(cmd_c, exe);
    u8_proc_push_cstr(cmd_c, "--utf8-proc-echo");
    u8_proc_push_cstr(cmd_c, outp);
    u8_proc_push_cstr(cmd_c, "print");
    u8_proc_push_cstr(cmd_c, arg_emoji);
    u8_proc_push_cstr(cmd_c, arg_quote);
    u8_proc_push_cstr(cmd_c, arg_empty);
    u8_proc_push_bytes(cmd_c, long_arg, long_len);
    int32_t ec = -1;
    void *cap_s = pion_world_exec_capture(w, cmd_c, &ec);
    assert(ec == 0 && (size_t)pion_str_len(cap_s) == want_len);
    assert(memcmp(((PionString *)cap_s)->data, want, want_len) == 0);
    pion_rc_dec(cmd_c);

    void *cmd_b = pion_arr_new(8, 1);
    u8_proc_push_cstr(cmd_b, exe);
    u8_proc_push_cstr(cmd_b, "--utf8-proc-echo");
    u8_proc_push_cstr(cmd_b, outp);
    u8_proc_push_cstr(cmd_b, "print-err");
    u8_proc_push_cstr(cmd_b, arg_emoji);
    u8_proc_push_cstr(cmd_b, arg_quote);
    u8_proc_push_cstr(cmd_b, arg_empty);
    u8_proc_push_bytes(cmd_b, long_arg, long_len);
    ec = -1;
    void *cap_b = pion_world_exec_capture_bytes(w, cmd_b, &ec);
    assert(ec == 0 && (size_t)pion_bytes_len(cap_b) == want_len);
    assert(pion_bytes_len(cap_b) == pion_str_len(cap_s));
    assert(memcmp(((PionBytes *)cap_b)->data, ((PionString *)cap_s)->data, want_len) == 0);
    pion_rc_dec(cap_b);
    pion_rc_dec(cap_s);
    pion_rc_dec(cmd_b);

    /* Case 6: non-zero exit with UTF-8 stdout, empty argv, and missing non-ASCII executable. */
    void *cmd_e7 = pion_arr_new(5, 1);
    u8_proc_push_cstr(cmd_e7, exe);
    u8_proc_push_cstr(cmd_e7, "--utf8-proc-echo");
    u8_proc_push_cstr(cmd_e7, outp);
    u8_proc_push_cstr(cmd_e7, "exit7");
    u8_proc_push_cstr(cmd_e7, arg_emoji);
    ec = 0;
    void *e7_s = pion_world_exec_capture(w, cmd_e7, &ec);
    assert(ec == 7 && (size_t)pion_str_len(e7_s) == strlen(arg_emoji));
    assert(memcmp(((PionString *)e7_s)->data, arg_emoji, strlen(arg_emoji)) == 0);
    pion_rc_dec(e7_s);
    ec = 0;
    void *e7_b = pion_world_exec_capture_bytes(w, cmd_e7, &ec);
    assert(ec == 7 && (size_t)pion_bytes_len(e7_b) == strlen(arg_emoji));
    assert(memcmp(((PionBytes *)e7_b)->data, arg_emoji, strlen(arg_emoji)) == 0);
    pion_rc_dec(e7_b);
    pion_rc_dec(cmd_e7);

    void *empty_argv = pion_arr_new(0, 1);
    assert(pion_world_exec(w, empty_argv) == -1);
    ec = 99;
    void *emp_s = pion_world_exec_capture(w, empty_argv, &ec);
    assert(ec == -1 && pion_str_len(emp_s) == 0);
    pion_rc_dec(emp_s);
    ec = 99;
    void *emp_b = pion_world_exec_capture_bytes(w, empty_argv, &ec);
    assert(ec == -1 && pion_bytes_len(emp_b) == 0);
    pion_rc_dec(emp_b);
    pion_rc_dec(empty_argv);

    void *miss_argv = pion_arr_new(1, 1);
    u8_proc_push_cstr(miss_argv, missing);
    assert(pion_world_exec(w, miss_argv) == 127);
    ec = 0;
    void *miss_s = pion_world_exec_capture(w, miss_argv, &ec);
    assert(ec == 127 && pion_str_len(miss_s) == 0);
    pion_rc_dec(miss_s);
    ec = 0;
    void *miss_b = pion_world_exec_capture_bytes(w, miss_argv, &ec);
    assert(ec == 127 && pion_bytes_len(miss_b) == 0);
    pion_rc_dec(miss_b);
    pion_rc_dec(miss_argv);

#ifdef _WIN32
    /* Case 7: strict UTF-8 & embedded-NUL rejection on Windows (no U+FFFD replacement, no truncation). */
    const char bad_u8[2] = { (char)0xFF, (char)0xFE };
    void *cmd_bad = pion_arr_new(5, 1);
    u8_proc_push_cstr(cmd_bad, exe);
    u8_proc_push_cstr(cmd_bad, "--utf8-proc-echo");
    u8_proc_push_cstr(cmd_bad, outp);
    u8_proc_push_cstr(cmd_bad, "write");
    u8_proc_push_bytes(cmd_bad, bad_u8, 2);
    assert(pion_world_exec(w, cmd_bad) == 127);
    ec = 0;
    void *bad_s = pion_world_exec_capture(w, cmd_bad, &ec);
    assert(ec == 127 && pion_str_len(bad_s) == 0);
    pion_rc_dec(bad_s);
    ec = 0;
    void *bad_b = pion_world_exec_capture_bytes(w, cmd_bad, &ec);
    assert(ec == 127 && pion_bytes_len(bad_b) == 0);
    pion_rc_dec(bad_b);
    assert(pion_world_fs_exists(w, out_s) == 0);
    pion_rc_dec(cmd_bad);

    const char bad_nul[7] = { 'o', 'k', '\0', 'e', 'v', 'i', 'l' };
    void *cmd_nul = pion_arr_new(5, 1);
    u8_proc_push_cstr(cmd_nul, exe);
    u8_proc_push_cstr(cmd_nul, "--utf8-proc-echo");
    u8_proc_push_cstr(cmd_nul, outp);
    u8_proc_push_cstr(cmd_nul, "write");
    u8_proc_push_bytes(cmd_nul, bad_nul, sizeof(bad_nul));
    assert(pion_world_exec(w, cmd_nul) == 127);
    ec = 0;
    void *nul_s = pion_world_exec_capture(w, cmd_nul, &ec);
    assert(ec == 127 && pion_str_len(nul_s) == 0);
    pion_rc_dec(nul_s);
    ec = 0;
    void *nul_b = pion_world_exec_capture_bytes(w, cmd_nul, &ec);
    assert(ec == 127 && pion_bytes_len(nul_b) == 0);
    pion_rc_dec(nul_b);
    assert(pion_world_fs_exists(w, out_s) == 0);
    pion_rc_dec(cmd_nul);
#endif

    free(want);
    free(long_arg);
    assert(pion_world_fs_remove(w, exe_s) == 1);
    assert(pion_test_rmdir_u8(dir) == 0);
    assert(pion_test_rmdir_u8(root) == 0);
    pion_rc_dec(out_s);
    pion_rc_dec(exe_s);
    pion_rc_dec(dir_s);
    pion_rc_dec(w);
    printf("[PASS] utf8_proc_exec (CJK+emoji, spaces+quotes+bs, non-ASCII exe, long>512w, byte parity, exit/empty/missing/strict-utf8/NUL)\n");
}

/* String spans, scalar map entries and managed String file reads
 * (pion_str_slice_data / pion_str_concat_spans / pion_strbuf_push_slice /
 * pion_map_scalar_entry / pion_read_file_obj). */
static uint32_t w1_rc(const void *obj) {
    return ((const PionHeader *)obj - 1)->local_rc;
}

static void w1_write_file(const char *path, const char *data, size_t len) {
    FILE *f = fopen(path, "wb");
    assert(f != NULL);
    assert(len == 0 || fwrite(data, 1, len, f) == len);
    assert(fclose(f) == 0);
}

static void w1_check_read(void *path, int as_bytes, int32_t expected_ok, const char *data, size_t len) {
    int32_t ok = -1;
    void *out = as_bytes ? pion_world_fs_read_bytes(NULL, path, &ok) : pion_world_fs_read(NULL, path, &ok);
    assert(ok == expected_ok);
    if (as_bytes) {
        PionBytes *b = (PionBytes *)out;
        assert((size_t)b->len == len && (len == 0 || memcmp(b->data, data, len) == 0));
    } else {
        PionString *s = (PionString *)out;
        assert((size_t)s->len == len && s->data[len] == '\0');
        assert(len == 0 || memcmp(s->data, data, len) == 0);
        assert(w1_rc(s) == 1);
    }
    pion_rc_dec(out);
}

static void test_w1_string_span_map_entry(void) {
    /* 1. pion_str_slice_data: interior, empty and full-length spans. */
    static const char raw[] = {'a', 0, (char)0xe6, (char)0x97, (char)0xa5, 'z'};
    PionString *s = (PionString *)pion_str_from_cstr(raw, (int64_t)sizeof(raw));
    assert(pion_str_slice_data(s, 0, 6) == s->data);
    assert(pion_str_slice_data(s, 6, 6) == s->data + 6);
    assert(pion_str_slice_data(s, 0, 0) == s->data);
    const char *mid = pion_str_slice_data(s, 1, 5); /* "\0日" */

    /* 2. pion_str_concat_spans: zero parts, empty parts, embedded NUL, many parts. */
    PionString *none = (PionString *)pion_str_concat_spans(0, NULL);
    assert(none->len == 0 && none->data[0] == '\0');
    pion_rc_dec(none);
    PionStrSpan parts[] = {{mid, 4}, {NULL, 0}, {s->data, 1}, {mid, 4}, {s->data + 5, 1}};
    PionString *joined = (PionString *)pion_str_concat_spans(5, parts);
    assert(joined->len == 10 && joined->data[10] == '\0');
    assert(memcmp(joined->data, "\0\xe6\x97\xa5" "a" "\0\xe6\x97\xa5" "z", 10) == 0);
    assert(joined != s && w1_rc(s) == 1 && w1_rc(joined) == 1);
    pion_rc_dec(joined);
    PionStrSpan many[40];
    for (int i = 0; i < 40; i++) {
        many[i].data = s->data + (i % 6);
        many[i].len = 1;
    }
    PionString *wide = (PionString *)pion_str_concat_spans(40, many);
    assert(wide->len == 40 && wide->data[40] == '\0');
    for (int i = 0; i < 40; i++) assert(wide->data[i] == raw[i % 6]);
    pion_rc_dec(wide);

    /* 2b. pion_str_concat_mix: int parts (mask bits) spelled like pion_int_to_str,
     * at every width and sign, NULL / embedded-NUL string parts, bit 63, no RC change. */
    {
        int64_t vals[] = {0, 1, -1, 9, -9, 10, -10, 99, 100, 999999999999999999LL,
                          1000000000000000000LL, INT64_MAX, INT64_MIN, INT64_MIN + 1};
        for (size_t k = 0; k < sizeof(vals) / sizeof(vals[0]); k++) {
            int64_t mp[3] = {(int64_t)(intptr_t)s, vals[k], 0};
            PionString *got = (PionString *)pion_str_concat_mix(3, mp, 2);
            PionString *num = (PionString *)pion_int_to_str(vals[k]);
            assert(got->len == 6 + num->len && got->data[got->len] == '\0');
            assert(memcmp(got->data, s->data, 6) == 0 && memcmp(got->data + 6, num->data, (size_t)num->len) == 0);
            pion_rc_dec(num);
            pion_rc_dec(got);
        }
        PionString *empty = (PionString *)pion_str_concat_mix(0, NULL, 0);
        assert(empty->len == 0 && empty->data[0] == '\0');
        pion_rc_dec(empty);
        int64_t mp64[64];
        uint64_t mask = 0;
        for (int i = 0; i < 64; i++) {
            if (i % 2) {
                mp64[i] = i == 63 ? INT64_MIN : -i;
                mask |= 1ULL << i;
            } else {
                mp64[i] = (int64_t)(intptr_t)s;
            }
        }
        PionString *m64 = (PionString *)pion_str_concat_mix(64, mp64, mask);
        int64_t want = 0;
        for (int i = 0; i < 64; i++) want += (i % 2) ? (i == 63 ? 20 : (i < 10 ? 2 : 3)) : 6;
        assert(m64->len == want && m64->data[want] == '\0');
        assert(memcmp(m64->data + want - 20, "-9223372036854775808", 20) == 0);
        assert(memcmp(m64->data + 6, "-1", 2) == 0 && memcmp(m64->data, s->data, 6) == 0);
        assert(w1_rc(s) == 1 && w1_rc(m64) == 1);
        pion_rc_dec(m64);
    }

    /* 3. Builder appends of validated slices (sb.write_string(s.slice(lo, hi))):
     * pion_str_slice_data checks the bounds, pion_strbuf_push_slice appends them;
     * empty ranges are no-ops and growth keeps the prefix. */
    void *sb = pion_strbuf_new(2);
    assert(pion_str_slice_data(s, 3, 3) == s->data + 3);
    pion_strbuf_push_slice(sb, s, 3, 3);
    pion_strbuf_push_slice(sb, s, 1, 5);
    for (int i = 0; i < 64; i++) pion_strbuf_push_slice(sb, s, 5, 6);
    PionString *built = (PionString *)pion_strbuf_to_str(sb);
    assert(built->len == 68 && built->data[68] == '\0' && memcmp(built->data, "\0\xe6\x97\xa5", 4) == 0);
    for (int i = 4; i < 68; i++) assert(built->data[i] == 'z');
    pion_rc_dec(built);
    pion_rc_dec(sb);

    /* 4. pion_map_scalar_entry: a pure probe. Misses return NULL without
     * inserting (also on an unallocated map); hits return the value slot for span
     * and whole keys alike, the stored key sits in the slot's PionMapEntry, and
     * lookups stay right across rehashes and backward-shift removals. */
    PionMap *m = (PionMap *)pion_map_new(0);
    assert(pion_map_scalar_entry(m, mid, 4, NULL) == NULL && m->len == 0 && m->cap == 0);
    PionString *stored = (PionString *)pion_str_from_cstr(mid, 4);
    pion_map_set(m, stored, 7);
    assert(pion_map_scalar_entry(m, "\0\xe6\x97", 3, NULL) == NULL);
    int64_t *slot = pion_map_scalar_entry(m, mid, 4, NULL);
    assert(slot && *slot == 7);
    PionMapEntry *entry = (PionMapEntry *)(void *)((char *)slot - 16);
    assert(entry->key == stored && entry->hash != 0 && w1_rc(stored) == 2);
    PionString *same = (PionString *)pion_str_from_cstr(mid, 4);
    assert(pion_map_scalar_entry(m, NULL, 0, same) == slot);
    assert(pion_map_scalar_entry(m, NULL, 0, stored) == slot);
    *slot += 1;
    int64_t v = 0;
    assert(pion_map_try_get(m, same, &v) == 1 && v == 8 && pion_map_get(m, stored) == 8);
    pion_rc_dec(same);
    pion_rc_dec(stored);
    /* empty span key */
    assert(pion_map_scalar_entry(m, s->data, 0, NULL) == NULL);
    void *empty = pion_str_from_cstr("", 0);
    pion_map_set(m, empty, 3);
    pion_rc_dec(empty);
    slot = pion_map_scalar_entry(m, s->data + 6, 0, NULL);
    assert(slot && *slot == 3);
    /* drive several rehashes (16 -> 32 -> 64 -> 128) */
    char kbuf[32];
    for (int i = 0; i < 80; i++) {
        int n = snprintf(kbuf, sizeof(kbuf), "w1_%02d", i);
        assert(pion_map_scalar_entry(m, kbuf, n, NULL) == NULL);
        void *k = pion_str_from_cstr(kbuf, n);
        pion_map_set(m, k, i);
        pion_rc_dec(k);
    }
    assert(m->len == 82 && m->cap >= 128);
    for (int i = 0; i < 80; i++) {
        int n = snprintf(kbuf, sizeof(kbuf), "w1_%02d", i);
        slot = pion_map_scalar_entry(m, kbuf, n, NULL);
        assert(slot && *slot == i);
        entry = (PionMapEntry *)(void *)((char *)slot - 16);
        assert(entry->key->len == n && memcmp(entry->key->data, kbuf, (size_t)n) == 0);
        *slot = i * 3;
    }
    /* backward-shift removal, then probes of removed and kept keys */
    for (int i = 0; i < 80; i += 2) {
        int n = snprintf(kbuf, sizeof(kbuf), "w1_%02d", i);
        void *k = pion_str_from_cstr(kbuf, n);
        pion_map_remove(m, k);
        pion_rc_dec(k);
    }
    assert(m->len == 42);
    for (int i = 0; i < 80; i++) {
        int n = snprintf(kbuf, sizeof(kbuf), "w1_%02d", i);
        slot = pion_map_scalar_entry(m, kbuf, n, NULL);
        assert((slot != NULL) == (i % 2) && (!slot || *slot == i * 3));
    }
    pion_rc_dec(m);
    pion_rc_dec(s);

    /* 5. Managed String file reads: empty, text, binary/UTF-8, missing. */
    char path_buf[300];
    snprintf(path_buf, sizeof(path_buf), "%s/pion_rt_w1_%d.bin", pion_test_tmpdir(), pion_test_getpid());
    void *path = pion_str_from_cstr(path_buf, -1);
    w1_write_file(path_buf, "", 0);
    for (int b = 0; b < 2; b++) w1_check_read(path, b, 1, "", 0);
    static const char lines[] = "first line\nsecond line\n\nlast";
    w1_write_file(path_buf, lines, sizeof(lines) - 1);
    for (int b = 0; b < 2; b++) w1_check_read(path, b, 1, lines, sizeof(lines) - 1);
    static const char bin[] = {0, (char)0xff, (char)0xe6, (char)0x97, (char)0xa5, '\n', 0, (char)0x80};
    w1_write_file(path_buf, bin, sizeof(bin));
    for (int b = 0; b < 2; b++) w1_check_read(path, b, 1, bin, sizeof(bin));
    char big[5000];
    for (size_t i = 0; i < sizeof(big); i++) big[i] = (char)(i * 31u + 7u);
    w1_write_file(path_buf, big, sizeof(big));
    for (int b = 0; b < 2; b++) w1_check_read(path, b, 1, big, sizeof(big));
    assert(pion_test_unlink(path_buf) == 0);
    for (int b = 0; b < 2; b++) w1_check_read(path, b, 0, "", 0);
    pion_rc_dec(path);
    printf("  string spans, scalar map entries and managed String reads: OK\n");
}

static void assert_map_slots_zero_clean(const PionMap *m, int64_t expected_len) {
    int64_t live = 0;
    for (int64_t i = 0; i < m->cap; i++) {
        const PionMapEntry *e = &m->entries[i];
        if (e->hash == 0) {
            assert(e->key == NULL && e->val == 0 && e->_pad == 0);
        } else {
            live++;
        }
    }
    assert(live == expected_len && m->len == expected_len);
}

static void test_map_nostate_and_edges(void) {
    assert(sizeof(PionMapEntry) == 32);
    assert(offsetof(PionMapEntry, key) == 0);
    assert(offsetof(PionMapEntry, hash) == 8);
    assert(offsetof(PionMapEntry, val) == 16);

    /* 1. Int key 0 with empty-slot hash == 0 sentinel, hint paths, keys, copy, remove, clear */
    PionMap *im = (PionMap *)pion_map_new_int(0);
    assert(pion_map_has(im, (void *)0) == 0);
    int64_t out = -1;
    assert(pion_map_try_get(im, (void *)0, &out) == 0);
    pion_map_set(im, (void *)0, 1234);
    assert(pion_map_has(im, (void *)0) == 1 && pion_map_get(im, (void *)0) == 1234);
    assert(pion_map_try_get(im, (void *)0, &out) == 1 && out == 1234);
    pion_map_set(im, (void *)0, 5678);
    assert(pion_map_get(im, (void *)0) == 5678 && im->len == 1);
    for (int64_t i = 1; i <= 40; i++) {
        pion_map_set(im, (void *)(uintptr_t)i, i * 10);
    }
    assert_map_slots_zero_clean(im, 41);
    assert(pion_map_has(im, (void *)0) == 1 && pion_map_get(im, (void *)0) == 5678);
    void *ikeys = pion_map_keys(im);
    int saw_zero = 0;
    assert(pion_arr_len(ikeys) == 41);
    for (int64_t i = 0; i < pion_arr_len(ikeys); i++) {
        if (pion_arr_get(ikeys, i) == 0) saw_zero = 1;
    }
    assert(saw_zero == 1);
    pion_rc_dec(ikeys);

    PionMap *icp = (PionMap *)pion_map_copy(im);
    assert_map_slots_zero_clean(icp, 41);
    assert(pion_map_get(icp, (void *)0) == 5678);
    pion_map_remove(icp, (void *)0);
    assert(pion_map_has(icp, (void *)0) == 0);
    assert_map_slots_zero_clean(icp, 40);
    for (int64_t i = 1; i <= 40; i++) {
        assert(pion_map_get(icp, (void *)(uintptr_t)i) == i * 10);
    }
    /* Remove half to trigger backward-shift deletions, then re-verify key 0 and survivors */
    for (int64_t i = 2; i <= 40; i += 2) {
        pion_map_remove(im, (void *)(uintptr_t)i);
    }
    assert_map_slots_zero_clean(im, 21);
    assert(pion_map_get(im, (void *)0) == 5678);
    pion_map_clear(im);
    assert_map_slots_zero_clean(im, 0);
    assert(pion_map_has(im, (void *)0) == 0);
    pion_rc_dec(icp);
    pion_rc_dec(im);

    /* 2. String keys of lengths 0..40 with distinct pointers and single-byte diffs */
    PionMap *sm = (PionMap *)pion_map_new(0);
    void *empty_a = pion_str_from_cstr("", 0);
    void *empty_b = pion_str_from_cstr("", 0);
    pion_map_set(sm, empty_a, 99);
    assert(pion_map_has(sm, empty_b) == 1 && pion_map_get(sm, empty_b) == 99);
    char buf[48], mut[48];
    for (int n = 1; n <= 40; n++) {
        for (int j = 0; j < n; j++) buf[j] = (char)('a' + ((j + n) % 26));
        void *ka = pion_str_from_cstr(buf, n);
        void *kb = pion_str_from_cstr(buf, n);
        pion_map_set(sm, ka, 1000 + n);
        assert(pion_map_try_get(sm, kb, &out) == 1 && out == 1000 + n);
        /* Flip each byte position (covers head, middle, overlapping tail, last byte) */
        for (int pos = 0; pos < n; pos++) {
            memcpy(mut, buf, (size_t)n);
            mut[pos] ^= 1;
            void *km = pion_str_from_cstr(mut, n);
            assert(pion_map_has(sm, km) == 0);
            pion_rc_dec(km);
        }
        pion_rc_dec(ka);
        pion_rc_dec(kb);
    }
    assert_map_slots_zero_clean(sm, 41);

    /* 3. Hint invalidation across miss->other-insert->insert, remove, grow, and clear */
    void *hk = pion_str_from_cstr("hint_missing_12", 15);
    void *ok = pion_str_from_cstr("hint_other_1234", 15);
    assert(pion_map_has(sm, hk) == 0);
    pion_map_set(sm, ok, 777);
    pion_map_set(sm, hk, 888);
    assert(pion_map_get(sm, hk) == 888 && pion_map_get(sm, ok) == 777);
    pion_map_remove(sm, hk);
    assert(pion_map_has(sm, hk) == 0);
    pion_map_set(sm, hk, 999);
    assert(pion_map_get(sm, hk) == 999);
    /* Force multiple grows and backward-shift wraps */
    char kbuf[32];
    for (int i = 0; i < 200; i++) {
        int l = snprintf(kbuf, sizeof(kbuf), "sym_%04d_abc", i);
        void *k = pion_str_from_cstr(kbuf, l);
        pion_map_set(sm, k, i + 1);
        pion_rc_dec(k);
    }
    for (int i = 0; i < 200; i += 3) {
        int l = snprintf(kbuf, sizeof(kbuf), "sym_%04d_abc", i);
        void *k = pion_str_from_cstr(kbuf, l);
        pion_map_remove(sm, k);
        pion_rc_dec(k);
    }
    assert_map_slots_zero_clean(sm, sm->len);
    for (int i = 0; i < 200; i++) {
        int l = snprintf(kbuf, sizeof(kbuf), "sym_%04d_abc", i);
        void *k = pion_str_from_cstr(kbuf, l);
        int32_t present = pion_map_try_get(sm, k, &out);
        assert(present == (i % 3 != 0));
        if (present) assert(out == i + 1);
        pion_rc_dec(k);
    }
    pion_map_clear(sm);
    assert_map_slots_zero_clean(sm, 0);
    assert(pion_map_has(sm, empty_b) == 0 && pion_map_has(sm, hk) == 0);
    pion_rc_dec(hk);
    pion_rc_dec(ok);
    pion_rc_dec(empty_a);
    pion_rc_dec(empty_b);
    pion_rc_dec(sm);
    printf("  map nostate/zero-key/byte-eq/wrap/hint edges: OK\n");
}

extern int32_t pion_cli_read_line_bounded_fp(FILE *fp, int64_t max_bytes,
                                             void *out_buf_slot, void *out_len_slot);
extern void pion_cli_free_buf(void *buf);
extern int32_t pion_cli_write_line_fp(FILE *fp, const char *data, int64_t len);

static void test_cli_bounded_line_io(void) {
    /* 1. Normal LF, CRLF, empty lines, and final line without trailing LF */
    FILE *fp = tmpfile();
    assert(fp != NULL);
    const char *sample = "hello\nworld\r\n\n\r\nlast_no_lf";
    assert(fwrite(sample, 1, strlen(sample), fp) == strlen(sample));
    rewind(fp);

    char *buf = NULL;
    int64_t len = -1;
    assert(pion_cli_read_line_bounded_fp(fp, 64, &buf, &len) == 0);
    assert(len == 5 && buf != NULL && strcmp(buf, "hello") == 0);
    pion_cli_free_buf(buf);

    assert(pion_cli_read_line_bounded_fp(fp, 64, &buf, &len) == 0);
    assert(len == 5 && buf != NULL && strcmp(buf, "world") == 0);
    pion_cli_free_buf(buf);

    assert(pion_cli_read_line_bounded_fp(fp, 64, &buf, &len) == 0);
    assert(len == 0 && buf == NULL);

    assert(pion_cli_read_line_bounded_fp(fp, 64, &buf, &len) == 0);
    assert(len == 0 && buf == NULL);

    assert(pion_cli_read_line_bounded_fp(fp, 64, &buf, &len) == 0);
    assert(len == 10 && buf != NULL && strcmp(buf, "last_no_lf") == 0);
    pion_cli_free_buf(buf);

    /* Clean EOF */
    assert(pion_cli_read_line_bounded_fp(fp, 64, &buf, &len) == 1);
    assert(len == 0 && buf == NULL);
    fclose(fp);

    /* 2. Exact limit (LF, CRLF, EOF) and over-limit draining + recovery */
    fp = tmpfile();
    assert(fp != NULL);
    const char *exact = "12345\n12345\r\n123456\nok\n12345\r";
    assert(fwrite(exact, 1, strlen(exact), fp) == strlen(exact));
    rewind(fp);

    /* Exact 5 bytes + LF */
    assert(pion_cli_read_line_bounded_fp(fp, 5, &buf, &len) == 0);
    assert(len == 5 && buf != NULL && strcmp(buf, "12345") == 0);
    pion_cli_free_buf(buf);

    /* Exact 5 bytes + CRLF */
    assert(pion_cli_read_line_bounded_fp(fp, 5, &buf, &len) == 0);
    assert(len == 5 && buf != NULL && strcmp(buf, "12345") == 0);
    pion_cli_free_buf(buf);

    /* 6 bytes (> 5) -> status 2, drains cleanly so next frame "ok" is intact */
    assert(pion_cli_read_line_bounded_fp(fp, 5, &buf, &len) == 2);
    assert(len == 0 && buf == NULL);

    assert(pion_cli_read_line_bounded_fp(fp, 5, &buf, &len) == 0);
    assert(len == 2 && buf != NULL && strcmp(buf, "ok") == 0);
    pion_cli_free_buf(buf);

    /* 5 bytes + trailing CR at EOF (6 payload bytes > 5) -> status 2 */
    assert(pion_cli_read_line_bounded_fp(fp, 5, &buf, &len) == 2);
    assert(len == 0 && buf == NULL);

    assert(pion_cli_read_line_bounded_fp(fp, 5, &buf, &len) == 1);
    fclose(fp);

    /* 3. Exact limit at EOF without LF */
    fp = tmpfile();
    assert(fp != NULL);
    assert(fwrite("abcde", 1, 5, fp) == 5);
    rewind(fp);
    assert(pion_cli_read_line_bounded_fp(fp, 5, &buf, &len) == 0);
    assert(len == 5 && buf != NULL && strcmp(buf, "abcde") == 0);
    pion_cli_free_buf(buf);
    assert(pion_cli_read_line_bounded_fp(fp, 5, &buf, &len) == 1);
    fclose(fp);

    /* 4. I/O read error (status 3) on write-only stream */
#ifndef _WIN32
    {
        FILE *wfp = fopen("/dev/null", "w");
        assert(wfp != NULL);
        assert(pion_cli_read_line_bounded_fp(wfp, 64, &buf, &len) == 3);
        assert(len == 0 && buf == NULL);
        fclose(wfp);
    }
#endif
    fp = tmpfile();
    assert(fp != NULL);
    /* Write-only fd via /dev/null or ferror simulation: use freopen? Simpler:
     * invalid negative max_bytes returns 3, and write_line_fp round-trip. */
    assert(pion_cli_read_line_bounded_fp(fp, -1, &buf, &len) == 3);
    assert(pion_cli_write_line_fp(fp, "{\"ok\":true}", 11) == 0);
    assert(pion_cli_write_line_fp(fp, "", 0) == 0);
    rewind(fp);
    assert(pion_cli_read_line_bounded_fp(fp, 64, &buf, &len) == 0);
    assert(len == 11 && buf != NULL && strcmp(buf, "{\"ok\":true}") == 0);
    pion_cli_free_buf(buf);
    assert(pion_cli_read_line_bounded_fp(fp, 64, &buf, &len) == 0);
    assert(len == 0 && buf == NULL);
    fclose(fp);
}

static void test_cli_parallel_helpers(void) {
    int32_t cpus = pion_cli_cpu_count();
    assert(cpus >= 1 && cpus <= 1024);

    int64_t me = pion_cli_getpid();
    assert(me > 0);
    assert(pion_cli_pid_alive(me) == 1);
    assert(pion_cli_pid_alive(0) == 0);
    assert(pion_cli_pid_alive(-1) == 0);

    char *exe = pion_cli_self_exe_path();
    assert(exe != NULL && exe[0] != '\0');
    assert(pion_fs_lstat_kind(exe) == 1);
    free(exe);

    char *id1 = pion_cli_self_image_id();
    char *id2 = pion_cli_self_image_id();
    assert(id1 != NULL && id2 != NULL);
    assert(strlen(id1) > 8 && strcmp(id1, id2) == 0);
#ifdef __APPLE__
    assert(strncmp(id1, "macho-uuid:", 11) == 0 && strlen(id1) == 43);
#elif defined(__linux__)
    assert(strncmp(id1, "elf-bid:", 8) == 0 || strncmp(id1, "proc-exe:", 9) == 0);
#elif defined(_WIN32)
    assert(strncmp(id1, "pe-img:", 7) == 0);
#endif
    free(id1);
    free(id2);
    /* Verify out-of-range 64-bit PIDs are rejected as not alive. */
    assert(pion_cli_pid_alive((int64_t)1 << 40) == 0);

#ifndef _WIN32
    assert(pion_cli_getppid() >= (getpid() == 1 ? 0 : 1));
    /* Verify pion_cli_pid_alive reports 0 for a reaped child PID. */
    pid_t dead_pid = fork();
    assert(dead_pid >= 0);
    if (dead_pid == 0) {
        _exit(0);
    }
    int st = 0;
    assert(waitpid(dead_pid, &st, 0) == dead_pid);
    assert(pion_cli_pid_alive((int64_t)dead_pid) == 0);

#if defined(__APPLE__) || defined(__linux__)
    assert(pion_cli_watch_parent(0) == -1);
    assert(pion_cli_watch_parent(-1) == -1);
    {
        pid_t expected_parent = getpid();
        fflush(stdout);
        pid_t p1 = fork();
        assert(p1 >= 0);
        if (p1 == 0) {
            int32_t rc = pion_cli_watch_parent(1);
#ifdef __linux__
            if (expected_parent == 1) _exit(rc == 0 ? 0 : 9);
            _exit(rc == -1 ? 8 : 10);
#else
            (void)expected_parent;
            _exit(rc == -1 ? 0 : 9);
#endif
        }
        assert(waitpid(p1, &st, 0) == p1);
#ifdef __linux__
        assert(WIFEXITED(st) && WEXITSTATUS(st) == (expected_parent == 1 ? 0 : 1));
#else
        assert(WIFEXITED(st) && WEXITSTATUS(st) == 0);
#endif
    }

    /* Verify pion_cli_watch_parent terminates a child when its parent dies. */
    fflush(stdout);
    int pfd[2];
    assert(pipe(pfd) == 0);
    pid_t mid = fork();
    assert(mid >= 0);
    if (mid == 0) {
        close(pfd[0]);
        int syncfd[2];
        if (pipe(syncfd) != 0) _exit(2);
        pid_t mid_pid = getpid();
        pid_t gc = fork();
        if (gc == 0) {
            close(syncfd[0]);
            if (pion_cli_watch_parent(mid_pid) != 0) _exit(3);
            pion_cli_unwatch_parent();
            int64_t nested = pion_cli_fork_worker();
#if defined(__SANITIZE_THREAD__)
#define PION_TEST_TSAN_WATCH
#elif defined(__has_feature)
#if __has_feature(thread_sanitizer)
#define PION_TEST_TSAN_WATCH
#endif
#endif
#ifdef PION_TEST_TSAN_WATCH
            /* TSan keeps a helper thread even with the parent watch stopped. */
            assert(nested == -1);
#else
            if (nested == 0) pion_cli_exit_worker(42);
            if (nested < 0 || pion_cli_wait_worker(nested) != 42) _exit(4);
#endif
            if (pion_cli_watch_parent(mid_pid) != 0) _exit(5);
            if (write(syncfd[1], "R", 1) != 1) _exit(6);
            /* Keep pfd[1] open until the restored watch terminates us. */
            for (;;) pause();
        }
        close(syncfd[1]);
        char ready;
        _exit(read(syncfd[0], &ready, 1) == 1 && ready == 'R' ? 0 : 7);
    }
    close(pfd[1]);
    assert(waitpid(mid, &st, 0) == mid);
    assert(WIFEXITED(st) && WEXITSTATUS(st) == 0);
    char eof_buf;
    assert(read(pfd[0], &eof_buf, 1) == 0);
    close(pfd[0]);
#endif
#endif
    printf("  cli parallel helpers (self_exe, image_id, cpu_count, pid_alive, watch_parent): OK\n");
}

static _Atomic int g_batch_drop_count = 0;
static void batch_count_drop(void *obj) {
    (void)obj;
    atomic_fetch_add(&g_batch_drop_count, 1);
}

static void batch_nested_drop(void *obj) {
    /* Nested pion_rc_dec_mask inside pion_destroy (tests reentrancy + depth >= 64 worklist). */
    pion_rc_dec_mask(obj, 0x7ULL);
    atomic_fetch_add(&g_batch_drop_count, 1);
}

static void batch_mt_worker(void *env) {
    /* Worker thread exercises pion_rc_inc_mask/dec_mask on frozen shared slots
     * AND worker-owned local slots concurrently under g_pion_mt == 1. */
    void **shared = *(void ***)env;
    void *loc[3];
    loc[0] = pion_alloc(8, 4, batch_count_drop);
    loc[1] = shared[0];
    loc[2] = shared[1];
    for (int i = 0; i < 64; i++) {
        pion_rc_inc_mask(loc, 0x7ULL);
        pion_rc_dec_mask(loc, 0x7ULL);
    }
    pion_rc_dec_mask(loc, 0x1ULL);
}

static void test_rc_batch_mask_phase(const char *label) {
    atomic_store(&g_batch_drop_count, 0);
    void *slots[64];
    memset(slots, 0, sizeof(slots));
    void *a = pion_alloc(8, 4, batch_count_drop);
    void *b = pion_alloc(8, 4, batch_count_drop);
    void *frz = pion_alloc(8, 4, batch_count_drop);
    pion_rc_freeze(frz);
    void *hi = pion_alloc(8, 4, batch_count_drop);
    slots[0] = a;
    slots[1] = NULL;
    slots[2] = b;
    slots[5] = kImmortalHello;
    slots[10] = frz;
    slots[62] = hi;
    slots[63] = (void *)(uintptr_t)0xdeadbeefULL; /* unmasked bit: must not be touched */
    uint64_t mask = (1ULL << 0) | (1ULL << 1) | (1ULL << 2) | (1ULL << 5) | (1ULL << 10) | (1ULL << 62);
    pion_rc_inc_mask(NULL, mask);
    pion_rc_inc_mask(slots, 0);
    pion_rc_dec_mask(NULL, mask);
    pion_rc_dec_mask(slots, 0);

    pion_rc_inc_mask(slots, mask);
    pion_rc_dec_mask(slots, mask);
    assert(atomic_load(&g_batch_drop_count) == 0);
    pion_rc_dec_mask(slots, mask);
    /* a, b, frz, hi dropped (4); kImmortalHello untouched; NULL ignored; slot 63 untouched */
    assert(atomic_load(&g_batch_drop_count) == 4);
    assert(pion_str_len(kImmortalHello) == 14);

    /* Single-slot owned local_rc == 1u decremented by pion_rc_dec_mask drops cleanly. */
    atomic_store(&g_batch_drop_count, 0);
    void *one[1] = { pion_alloc(8, 4, batch_count_drop) };
    assert((((PionHeader *)one[0]) - 1)->local_rc == 1u);
    pion_rc_dec_mask(one, 1u);
    assert(atomic_load(&g_batch_drop_count) == 1);

    /* Nested mask drop + deep chain (depth 96 >= 64 worklist threshold). */
    atomic_store(&g_batch_drop_count, 0);
    void *head = NULL;
    for (int i = 0; i < 96; i++) {
        void **node = (void **)pion_alloc(24, 4, batch_nested_drop);
        node[0] = head;
        node[1] = pion_alloc(8, 4, batch_count_drop);
        node[2] = NULL;
        head = node;
    }
    pion_rc_dec(head);
    assert(atomic_load(&g_batch_drop_count) == 192);

    /* MT concurrent phase: 4 worker threads inc/dec mixed worker-owned + frozen shared slots. */
    if (strcmp(label, "mt") == 0) {
        atomic_store(&g_batch_drop_count, 0);
        void *mt_slots[2];
        mt_slots[0] = pion_alloc(8, 4, batch_count_drop);
        mt_slots[1] = pion_alloc(8, 4, batch_count_drop);
        pion_rc_freeze(mt_slots[0]);
        pion_rc_freeze(mt_slots[1]);
        void ***env = (void ***)pion_alloc((uint32_t)sizeof(void **), 4, NULL);
        *env = mt_slots;
        void *sc = pion_scope_begin();
        for (int w = 0; w < 4; w++) {
            pion_scope_spawn(sc, batch_mt_worker, env);
        }
        pion_scope_end(sc);
        pion_rc_dec(env);
        assert(atomic_load(&g_batch_drop_count) == 4); /* 4 worker-owned objects dropped */
        pion_rc_dec_mask(mt_slots, 0x3ULL);
        assert(atomic_load(&g_batch_drop_count) == 6); /* +2 frozen shared objects dropped */
    }
    printf("[PASS] rc_batch_mask (%s)\n", label);
}

typedef struct ChanTimeoutEnv {
    void *ch;
    void *gate;
    int close_instead;
} ChanTimeoutEnv;

static void chan_timeout_env_drop(void *p) {
    ChanTimeoutEnv *e = (ChanTimeoutEnv *)p;
    pion_rc_dec(e->ch);
    pion_rc_dec(e->gate);
}

static void chan_timeout_worker(void *arg) {
    ChanTimeoutEnv *e = (ChanTimeoutEnv *)arg;
    int64_t go = 0;
    assert(pion_chan_recv(e->gate, &go) == 1);
    if (e->close_instead) {
        pion_chan_close(e->ch);
    } else {
        void *s = pion_str_from_cstr("woke-payload", -1);
        assert(pion_chan_send(e->ch, (int64_t)(uintptr_t)s) == 1);
        pion_rc_dec(s);
    }
}

/* Channel::try_send: only successful sends retain a value and wake a receiver. */
static void test_chan_try_send(void) {
    int64_t v = 0;
    void *ch = pion_chan_new(1, 0);
    assert(pion_chan_try_send(ch, 11) == 1);
    assert(pion_chan_try_send(ch, 22) == -1);
    assert(pion_chan_recv(ch, &v) && v == 11);
    assert(pion_chan_try_send(ch, 22) == 1);
    pion_chan_close(ch);
    assert(pion_chan_try_send(ch, 33) == 0);
    assert(pion_chan_recv(ch, &v) && v == 22);
    assert(pion_chan_try_send(ch, 33) == 0);
    pion_rc_dec(ch);

    ch = pion_chan_new(0, 0);
    for (int i = 0; i < 256; i++) assert(pion_chan_try_send(ch, i) == 1);
    for (int i = 0; i < 256; i++) assert(pion_chan_recv(ch, &v) && v == i);
    pion_rc_dec(ch);

    atomic_store(&g_drop_count, 0);
    ch = pion_chan_new(1, 1);
    void *obj = test_node_new(7, NULL);
    PionHeader *hdr = TEST_HDR(obj);
    v = (int64_t)(uintptr_t)obj;
    assert(pion_chan_try_send(ch, v) == 1);
    assert(atomic_load(&hdr->shared_rc) == 2);
    assert(pion_chan_try_send(ch, v) == -1);
    assert(atomic_load(&hdr->shared_rc) == 2);
    pion_chan_close(ch);
    assert(pion_chan_try_send(ch, v) == 0);
    assert(atomic_load(&hdr->shared_rc) == 2);
    pion_rc_dec(obj);
    assert(atomic_load(&g_drop_count) == 0);
    pion_rc_dec(ch);
    assert(atomic_load(&g_drop_count) == 1);

    ch = pion_chan_new(1, 0);
    void *sum = pion_atomic_new(0), *cnt = pion_atomic_new(0);
    void *sc = pion_scope_begin();
    ChanEnv *e = (ChanEnv *)pion_alloc(sizeof(ChanEnv), PION_TAG_STRUCT, chan_env_drop);
    pion_rc_inc(ch);
    pion_rc_inc(sum);
    pion_rc_inc(cnt);
    e->ch = ch;
    e->sum_atomic = sum;
    e->cnt_atomic = cnt;
    pion_scope_spawn(sc, chan_scalar_consumer, e);
    pion_rc_dec(e);
    for (int i = 1; i <= 4096; i++) {
        int32_t rc;
        do { rc = pion_chan_try_send(ch, i); } while (rc == -1);
        assert(rc == 1);
    }
    pion_chan_close(ch);
    pion_scope_end(sc);
    assert(pion_atomic_load(cnt) == 4096);
    assert(pion_atomic_load(sum) == 4096 * 4097 / 2);
    pion_rc_dec(cnt);
    pion_rc_dec(sum);
    pion_rc_dec(ch);
}

/* Channel::try_drain: one lock, values (and their ring references) move onto dst. */
static void test_chan_try_drain(void) {
    /* Scalars into a 4-byte-stride Array[Int]: empty, max <= 0, max < count,
     * ring wrap-around, closed with data (Ok first), then closed & empty (-1). */
    void *ch = pion_chan_new(4, 0);
    PionArray *xs = (PionArray *)pion_arr_new(0, 4);
    pion_arr_push(xs, -1);
    assert(pion_chan_try_drain(ch, xs, 8) == 0);
    for (int64_t i = 0; i < 3; i++) assert(pion_chan_send(ch, i) == 1);
    assert(pion_chan_try_drain(ch, xs, 2) == 2);
    for (int64_t i = 3; i < 6; i++) assert(pion_chan_send(ch, i) == 1); /* tail wraps */
    assert(pion_chan_try_drain(ch, xs, 0) == 0 && pion_chan_try_drain(ch, xs, -7) == 0);
    pion_chan_close(ch);
    assert(pion_chan_try_drain(ch, xs, INT64_MAX) == 4);
    assert(pion_chan_try_drain(ch, xs, 1) == -1);
    assert(pion_chan_try_drain(ch, xs, 0) == 0); /* max <= 0 never reports close */
    assert(xs->len == 7);
    for (int64_t i = 0; i < 7; i++) assert((int32_t)pion_arr_get(xs, i) == i - 1); /* 4-byte slots */
    pion_rc_dec(xs);
    pion_rc_dec(ch);

    /* RC objects: the ring's reference moves into dst (no extra inc/dec). */
    atomic_store(&g_drop_count, 0);
    void *och = pion_chan_new(0, 1);
    for (int64_t i = 0; i < 5; i++) {
        void *n = test_node_new(i, NULL);
        assert(pion_chan_send(och, (int64_t)(uintptr_t)n) == 1);
        pion_rc_dec(n);
    }
    PionArray *os = (PionArray *)pion_arr_new(0, 1);
    assert(pion_chan_try_drain(och, os, 3) == 3 && pion_chan_try_drain(och, os, 3) == 2);
    assert(atomic_load(&g_drop_count) == 0);
    for (int64_t i = 0; i < 5; i++) assert(((TestNode *)(uintptr_t)pion_arr_get(os, i))->id == i);
    pion_rc_dec(os);
    assert(atomic_load(&g_drop_count) == 5);
    /* Values still buffered when the channel dies are released by its drop. */
    void *left = test_node_new(9, NULL);
    assert(pion_chan_send(och, (int64_t)(uintptr_t)left) == 1);
    pion_rc_dec(left);
    pion_rc_dec(och);
    assert(atomic_load(&g_drop_count) == 6);

    /* Flat `val struct { id : Int64, child : Obj }` array (stride 16, RC mask 0b10):
     * fields are copied out of the box, the RC field gains +1, the box is dropped. */
    atomic_store(&g_drop_count, 0);
    void *fch = pion_chan_new(2, 1);
    void *leaf = test_node_new(42, NULL);
    for (int64_t i = 0; i < 2; i++) {
        void *box = test_node_new(100 + i, leaf);
        assert(pion_chan_send(fch, (int64_t)(uintptr_t)box) == 1);
        pion_rc_dec(box);
    }
    PionArray *fs = (PionArray *)pion_arr_new(0, 16 | (2 << 8));
    assert(pion_chan_try_drain(fch, fs, 10) == 2);
    assert(atomic_load(&g_drop_count) == 2); /* both boxes, not the shared leaf */
    assert(fs->len == 2 && fs->data[0] == 100 && fs->data[2] == 101);
    assert(fs->data[1] == (int64_t)(uintptr_t)leaf && fs->data[3] == (int64_t)(uintptr_t)leaf);
    pion_rc_dec(leaf);
    assert(atomic_load(&g_drop_count) == 2);
    pion_rc_dec(fs); /* drops the last two references to leaf */
    assert(atomic_load(&g_drop_count) == 3);
    pion_rc_dec(fch);

    /* Bounded channel, several blocked senders: every drain wakes all of them. */
    enum { SENDERS = 4, PER = 5000 };
    void *bch = pion_chan_new(3, 0);
    void *sum = pion_atomic_new(0);
    void *cnt = pion_atomic_new(0);
    void *sc = pion_scope_begin();
    for (int k = 0; k < SENDERS; k++) {
        ChanEnv *e = (ChanEnv *)pion_alloc(sizeof(ChanEnv), PION_TAG_STRUCT, chan_env_drop);
        pion_rc_inc(bch);
        pion_rc_inc(sum);
        pion_rc_inc(cnt);
        e->ch = bch;
        e->sum_atomic = sum;
        e->cnt_atomic = cnt;
        e->start = (int64_t)k * PER;
        e->count = PER;
        pion_scope_spawn(sc, chan_scalar_producer, e);
        pion_rc_dec(e);
    }
    PionArray *got = (PionArray *)pion_arr_new(0, 0);
    int64_t v = 0;
    while (got->len < SENDERS * PER) {
        assert(pion_chan_recv(bch, &v) == 1);
        pion_arr_push(got, v);
        int32_t r = pion_chan_try_drain(bch, got, 64);
        assert(r >= 0 && r <= 3);
        (void)r;
    }
    pion_scope_end(sc);
    int64_t total = 0;
    for (int64_t i = 0; i < got->len; i++) total += got->data[i];
    assert(total == (int64_t)SENDERS * PER * (SENDERS * PER - 1) / 2);
    (void)total;
    pion_chan_close(bch);
    assert(pion_chan_try_drain(bch, got, 64) == -1);
    pion_rc_dec(got);
    pion_rc_dec(cnt);
    pion_rc_dec(sum);
    pion_rc_dec(bch);
    printf("  [PASS] Channel try_drain (FIFO wrap, close, RC move, flat val struct, MT wake)\n");
}

static void test_mt_chan_try_and_timeout(void) {
    /* 1. Non-blocking try_recv (ms=0 and ms=-5) on empty, buffered, and closed channels */
    void *ch = pion_chan_new(4, 0);
    int64_t out = 999;
    assert(pion_chan_recv_timeout(ch, 0, &out) == -1);
    assert(pion_chan_recv_timeout(ch, -5, &out) == -1);
    assert(pion_chan_send(ch, 42) == 1);
    assert(pion_chan_recv_timeout(ch, 0, &out) == 1 && out == 42);
    assert(pion_chan_recv_timeout(ch, 0, &out) == -1);

    /* Real timeout on empty open channel */
    int64_t t0 = pion_clock_monotonic_us();
    assert(pion_chan_recv_timeout(ch, 25, &out) == -1);
    int64_t dt_us = pion_clock_monotonic_us() - t0;
    assert(dt_us >= 15000 && dt_us < 5000000);

    /* Close drains buffered item first, then returns 0 (closed) */
    assert(pion_chan_send(ch, 77) == 1);
    pion_chan_close(ch);
    assert(pion_chan_recv_timeout(ch, 0, &out) == 1 && out == 77);
    assert(pion_chan_recv_timeout(ch, 0, &out) == 0);
    assert(pion_chan_recv_timeout(ch, 5000, &out) == 0);
    pion_rc_dec(ch);

    /* 2. Cross-thread wakeup on send (heap String RC integrity) */
    void *obj_ch = pion_chan_new(2, 1);
    void *gate1 = pion_chan_new(1, 0);
    void *sc = pion_scope_begin();
    ChanTimeoutEnv *e1 = (ChanTimeoutEnv *)pion_alloc(sizeof(ChanTimeoutEnv), PION_TAG_STRUCT, chan_timeout_env_drop);
    pion_rc_inc(obj_ch);
    pion_rc_inc(gate1);
    e1->ch = obj_ch;
    e1->gate = gate1;
    e1->close_instead = 0;
    pion_scope_spawn(sc, chan_timeout_worker, e1);
    pion_rc_dec(e1);
    assert(pion_chan_send(gate1, 1) == 1);
    int64_t val = 0;
    assert(pion_chan_recv_timeout(obj_ch, 5000, &val) == 1);
    void *exp = pion_str_from_cstr("woke-payload", -1);
    assert(pion_str_eq((void *)(uintptr_t)val, exp) == 1);
    pion_rc_dec((void *)(uintptr_t)val);
    pion_rc_dec(exp);
    pion_scope_end(sc);
    pion_rc_dec(gate1);
    pion_rc_dec(obj_ch);

    /* 3. Cross-thread immediate wakeup on close */
    void *c_ch = pion_chan_new(2, 0);
    void *gate2 = pion_chan_new(1, 0);
    void *sc2 = pion_scope_begin();
    ChanTimeoutEnv *e2 = (ChanTimeoutEnv *)pion_alloc(sizeof(ChanTimeoutEnv), PION_TAG_STRUCT, chan_timeout_env_drop);
    pion_rc_inc(c_ch);
    pion_rc_inc(gate2);
    e2->ch = c_ch;
    e2->gate = gate2;
    e2->close_instead = 1;
    pion_scope_spawn(sc2, chan_timeout_worker, e2);
    pion_rc_dec(e2);
    assert(pion_chan_send(gate2, 1) == 1);
    int64_t t_close0 = pion_clock_monotonic_us();
    assert(pion_chan_recv_timeout(c_ch, 10000, &out) == 0);
    assert(pion_clock_monotonic_us() - t_close0 < 5000000);
    pion_scope_end(sc2);
    pion_rc_dec(gate2);
    pion_rc_dec(c_ch);
    printf("[PASS] mt_chan_try_and_timeout (try_recv, real timeout, send/close wakeup)\n");
}

#ifdef PION_CHAN_TEST_GAPS
#include "test_chan.h"
#endif

static void rt_test_yield(void);

enum { CHAN_PREFIX = 16, CHAN_WORKERS = 4 };

typedef struct ChanCloseRaceEnv {
    void *ch;
    void *gate;
    void *sent;
    void *created;
    void *recv_cnt;
    void *sent_sum;
    void *recv_sum;
    int64_t id;
} ChanCloseRaceEnv;

static void chan_close_race_env_drop(void *p) {
    ChanCloseRaceEnv *e = (ChanCloseRaceEnv *)p;
    pion_rc_dec(e->ch);
    pion_rc_dec(e->gate);
    pion_rc_dec(e->sent);
    pion_rc_dec(e->created);
    pion_rc_dec(e->recv_cnt);
    pion_rc_dec(e->sent_sum);
    pion_rc_dec(e->recv_sum);
}

static void chan_close_race_sender(void *arg) {
    ChanCloseRaceEnv *e = (ChanCloseRaceEnv *)arg;
    for (int64_t i = 1; i <= 250; i++) {
        int64_t id = e->id * 1000 + i;
        void *n = test_node_new(id, NULL);
        pion_atomic_fetch_add(e->created, 1);
        int32_t ok = pion_chan_send(e->ch, (int64_t)(uintptr_t)n);
        pion_rc_dec(n);
        if (!ok) break;
        pion_atomic_fetch_add(e->sent, 1);
        pion_atomic_fetch_add(e->sent_sum, id);
        if (e->gate && i == CHAN_PREFIX) assert(pion_chan_recv(e->gate, NULL) == 0);
    }
}

static void chan_close_race_receiver(void *arg) {
    ChanCloseRaceEnv *e = (ChanCloseRaceEnv *)arg;
    int64_t v = 0;
    for (int i = 1;; ++i) {
        int32_t r = (e->id & 1) ? pion_chan_recv_timeout(e->ch, INT64_MAX, &v)
                                : pion_chan_recv(e->ch, &v);
        if (r == 0) break;
        assert(r == 1);
        TestNode *n = (TestNode *)(uintptr_t)v;
        pion_atomic_fetch_add(e->recv_sum, n->id);
        pion_atomic_fetch_add(e->recv_cnt, 1);
        pion_rc_dec(n);
        if (e->gate && i == CHAN_PREFIX) assert(pion_chan_recv(e->gate, NULL) == 0);
    }
}

static void test_chan_fast_edges(void) {
    /* 1. Bounded cap > inline cells (20 > 16): wrap past 16 and grow 16 -> 20. */
    void *ch = pion_chan_new(20, 0);
    int64_t out = -1;
    for (int64_t i = 0; i < 10; i++) assert(pion_chan_send(ch, i) == 1);
    for (int64_t i = 0; i < 5; i++) assert(pion_chan_recv(ch, &out) == 1 && out == i);
    for (int64_t i = 10; i < 25; i++) assert(pion_chan_try_send(ch, i) == 1);
    assert(pion_chan_try_send(ch, 25) == -1);
    for (int64_t i = 5; i < 25; i++) assert(pion_chan_recv(ch, &out) == 1 && out == i);
    assert(pion_chan_recv_timeout(ch, 0, &out) == -1);
    assert(pion_chan_recv_timeout(ch, INT64_MIN, &out) == -1);
    pion_rc_dec(ch);

    /* 2. INT64_MAX timeout woken immediately by send and by close (no overflow). */
    void *ich = pion_chan_new(2, 1);
    void *gate = pion_chan_new(1, 0);
    void *sc = pion_scope_begin();
    ChanTimeoutEnv *te = (ChanTimeoutEnv *)pion_alloc(sizeof(ChanTimeoutEnv), PION_TAG_STRUCT, chan_timeout_env_drop);
    pion_rc_inc(ich); pion_rc_inc(gate);
    te->ch = ich; te->gate = gate; te->close_instead = 0;
    pion_scope_spawn(sc, chan_timeout_worker, te);
    pion_rc_dec(te);
    assert(pion_chan_send(gate, 1) == 1);
    assert(pion_chan_recv_timeout(ich, INT64_MAX, &out) == 1);
    pion_rc_dec((void *)(uintptr_t)out);
    pion_scope_end(sc);
    void *sc2 = pion_scope_begin();
    ChanTimeoutEnv *te2 = (ChanTimeoutEnv *)pion_alloc(sizeof(ChanTimeoutEnv), PION_TAG_STRUCT, chan_timeout_env_drop);
    pion_rc_inc(ich); pion_rc_inc(gate);
    te2->ch = ich; te2->gate = gate; te2->close_instead = 1;
    pion_scope_spawn(sc2, chan_timeout_worker, te2);
    pion_rc_dec(te2);
    assert(pion_chan_send(gate, 1) == 1);
    assert(pion_chan_recv_timeout(ich, INT64_MAX, &out) == 0);
    pion_scope_end(sc2);
    pion_rc_dec(gate);
    pion_rc_dec(ich);

    /* A bounded channel cannot be both full and empty. After a real
     * transfer, hold one side at a gate so the other queues on the channel.
     * Also race close with both sides running, including unbounded sends. */
    const int64_t caps[] = {1, 4, 0};
    enum { FULL, EMPTY, RUNNING };
    for (int ci = 0; ci < 3; ci++) {
        for (int mode = caps[ci] ? FULL : RUNNING; mode <= RUNNING; mode++) {
            atomic_store(&g_drop_count, 0);
            void *rc_ch = pion_chan_new(caps[ci], 1);
            void *pause = mode == RUNNING ? NULL : pion_chan_new(1, 0);
            void *sent = pion_atomic_new(0), *created = pion_atomic_new(0);
            void *rcnt = pion_atomic_new(0), *ssum = pion_atomic_new(0), *rsum = pion_atomic_new(0);
            void *psc = pion_scope_begin();
            for (int k = 0; k < 2 * CHAN_WORKERS; k++) {
                int receiver = k < CHAN_WORKERS;
                ChanCloseRaceEnv *e = pion_alloc(sizeof(*e), PION_TAG_STRUCT, chan_close_race_env_drop);
                e->gate = (receiver ? mode == FULL : mode == EMPTY) ? pause : NULL;
                if (e->gate) pion_rc_inc(e->gate);
                pion_rc_inc(rc_ch); pion_rc_inc(sent); pion_rc_inc(created);
                pion_rc_inc(rcnt); pion_rc_inc(ssum); pion_rc_inc(rsum);
                e->ch = rc_ch; e->sent = sent; e->created = created;
                e->recv_cnt = rcnt; e->sent_sum = ssum; e->recv_sum = rsum;
                e->id = k + 1;
                pion_scope_spawn(psc, receiver ? chan_close_race_receiver : chan_close_race_sender, e);
                pion_rc_dec(e);
            }
            int64_t prefix = CHAN_WORKERS * CHAN_PREFIX;
            int64_t expected = prefix + (mode == FULL ? caps[ci] : 0);
            while (pion_atomic_load(rcnt) < prefix || pion_atomic_load(sent) < expected) rt_test_yield();
#ifdef PION_CHAN_TEST_GAPS
            /* Four on the gate, four on the full or empty channel. */
            if (pause) while (pion_test_chan_waiting() != 2 * CHAN_WORKERS) rt_test_yield();
#endif
            pion_chan_close(rc_ch);
            if (pause) pion_chan_close(pause);
            pion_scope_end(psc);
            assert(pion_atomic_load(sent) > 0);
            assert(pion_atomic_load(sent) == pion_atomic_load(rcnt));
            assert(pion_atomic_load(ssum) == pion_atomic_load(rsum));
            int64_t made = pion_atomic_load(created);
            if (pause) {
                assert(pion_atomic_load(sent) == expected);
                assert(made == expected + CHAN_WORKERS);
                pion_rc_dec(pause);
            }
            pion_rc_dec(rc_ch);
            pion_rc_dec(sent); pion_rc_dec(created); pion_rc_dec(rcnt);
            pion_rc_dec(ssum); pion_rc_dec(rsum);
            assert(atomic_load(&g_drop_count) == made);
        }
    }
    printf("[PASS] chan_fast_edges (cap=20 wrap/grow, INT64_MAX timeout, concurrent close RC)\n");
}

static void scope_reap_worker(void *arg) {
    void **ch_box = (void **)arg;
    assert(pion_chan_send(*ch_box, 1) == 1);
}

static void scope_reap_box_drop(void *p) {
    pion_rc_dec(*(void **)p);
}

#if defined(__has_feature)
#if __has_feature(address_sanitizer) || __has_feature(thread_sanitizer)
#define PION_TEST_UNDER_SAN 1
#endif
#endif
#if defined(__SANITIZE_ADDRESS__) || defined(__SANITIZE_THREAD__)
#define PION_TEST_UNDER_SAN 1
#endif


/* A test, or a check inside one, that needs the runtime's test hooks: a build
 * without them says that it was skipped. */
#ifdef PION_TEST_SCOPE_REAP_HOOK
extern pion_atomic_u32 pion_test_scope_done_total;
extern pion_atomic_u32 pion_test_scope_reaped_total;
#define HOOK_ONLY(what) ((void)0)
#else
#define HOOK_ONLY(what) printf("[SKIP] %s (needs -DPION_TEST_SCOPE_REAP_HOOK)\n", what)
#endif

static void test_mt_scope_auto_reap(void) {
    void *ch = pion_chan_new(8, 0);
    void *sc = pion_scope_begin();
#ifdef PION_TEST_SCOPE_REAP_HOOK
    /* Deterministic synchronization: wait until each worker has published
     * node->done = 1 before triggering the next spawn, so pion_scope_reap_pass
     * MUST join and free every prior finished worker before pion_scope_end. */
    uint32_t done0 = atomic_load_explicit(&pion_test_scope_done_total, memory_order_acquire);
    uint32_t reaped0 = atomic_load_explicit(&pion_test_scope_reaped_total, memory_order_acquire);
#if defined(_WIN32) && !defined(PION_TEST_UNDER_SAN)
    DWORD handles_before = 0;
    assert(GetProcessHandleCount(GetCurrentProcess(), &handles_before) != 0);
#endif
    const uint32_t N = 32u;
    for (uint32_t i = 0; i < N; i++) {
        void **box = (void **)pion_alloc(sizeof(void *), PION_TAG_STRUCT, scope_reap_box_drop);
        pion_rc_inc(ch);
        *box = ch;
        pion_scope_spawn(sc, scope_reap_worker, box);
        pion_rc_dec(box);
        int64_t v = 0;
        assert(pion_chan_recv(ch, &v) == 1 && v == 1);
        while ((uint32_t)(atomic_load_explicit(&pion_test_scope_done_total, memory_order_acquire) - done0) < (i + 1u)) {
#ifdef _WIN32
            SwitchToThread();
#else
            sched_yield();
#endif
        }
    }
    /* One more spawn triggers reaping of all N already-done workers while sc is still open. */
    {
        void **box = (void **)pion_alloc(sizeof(void *), PION_TAG_STRUCT, scope_reap_box_drop);
        pion_rc_inc(ch);
        *box = ch;
        pion_scope_spawn(sc, scope_reap_worker, box);
        pion_rc_dec(box);
        int64_t v = 0;
        assert(pion_chan_recv(ch, &v) == 1 && v == 1);
    }
    uint32_t reaped_before_end =
        (uint32_t)(atomic_load_explicit(&pion_test_scope_reaped_total, memory_order_acquire) - reaped0);
    assert(reaped_before_end == N);
#if defined(_WIN32) && !defined(PION_TEST_UNDER_SAN)
    DWORD handles_after = 0;
    assert(GetProcessHandleCount(GetCurrentProcess(), &handles_after) != 0);
    DWORD delta = handles_after > handles_before ? (handles_after - handles_before) : 0;
    assert(delta < 16);
#endif
    pion_scope_end(sc);
    uint32_t reaped_total =
        (uint32_t)(atomic_load_explicit(&pion_test_scope_reaped_total, memory_order_acquire) - reaped0);
    assert(reaped_total == N + 1u);
    pion_rc_dec(ch);
    printf("[PASS] mt_scope_auto_reap (deterministic hook: %u/%u reaped before scope_end, %u/%u total)\n",
           (unsigned)reaped_before_end, (unsigned)N, (unsigned)reaped_total, (unsigned)(N + 1u));
#else
    for (int i = 0; i < 160; i++) {
        void **box = (void **)pion_alloc(sizeof(void *), PION_TAG_STRUCT, scope_reap_box_drop);
        pion_rc_inc(ch);
        *box = ch;
        pion_scope_spawn(sc, scope_reap_worker, box);
        pion_rc_dec(box);
        int64_t v = 0;
        assert(pion_chan_recv(ch, &v) == 1 && v == 1);
    }
    pion_scope_end(sc);
    pion_rc_dec(ch);
    HOOK_ONLY("mt_scope_auto_reap: threads joined before scope_end");
    printf("[PASS] mt_scope_auto_reap (160 sequential threads in one open scope)\n");
#endif
}

typedef struct WakeTestEnv {
    void *world;
    void *gate;
    int32_t write_fd;
    int count;
} WakeTestEnv;

static void wake_test_env_drop(void *p) {
    WakeTestEnv *e = (WakeTestEnv *)p;
    pion_rc_dec(e->world);
    pion_rc_dec(e->gate);
}

static void wake_test_worker(void *arg) {
    WakeTestEnv *e = (WakeTestEnv *)arg;
    int64_t go = 0;
    assert(pion_chan_recv(e->gate, &go) == 1);
    for (int i = 0; i < e->count; i++) {
        assert(pion_poll_wakeup_signal(e->world, e->write_fd) == 1);
    }
}

typedef struct HalfCloseEnv {
    void *world;
    int32_t lfd;
} HalfCloseEnv;

static void half_close_env_drop(void *p) {
    HalfCloseEnv *e = (HalfCloseEnv *)p;
    pion_rc_dec(e->world);
}

static void assert_fd_noinherit(int32_t fd) {
#ifdef _WIN32
    DWORD flags = HANDLE_FLAG_INHERIT;
    BOOL ok = GetHandleInformation((HANDLE)(uintptr_t)(uint32_t)fd, &flags);
    assert(ok != 0);
    assert((flags & HANDLE_FLAG_INHERIT) == 0);
#else
    int flags = fcntl(fd, F_GETFD);
    assert(flags >= 0);
    assert((flags & FD_CLOEXEC) != 0);
#endif
}

static void half_close_server(void *arg) {
    HalfCloseEnv *e = (HalfCloseEnv *)arg;
    int32_t cfd = pion_tcp_accept(e->world, e->lfd);
    assert(cfd >= 0);
    assert_fd_noinherit(cfd);
    void *sb = pion_strbuf_new(0);
    for (;;) {
        void *chunk = pion_tcp_read(e->world, cfd, 128);
        int64_t len = pion_str_len(chunk);
        if (len == 0) {
            pion_rc_dec(chunk);
            break;
        }
        pion_strbuf_push_str(sb, chunk);
        pion_rc_dec(chunk);
    }
    void *got = pion_strbuf_to_str(sb);
    void *exp = pion_str_from_cstr("ping-half", -1);
    assert(pion_str_eq(got, exp) == 1);
    pion_rc_dec(got);
    pion_rc_dec(exp);
    pion_rc_dec(sb);

    /* Peer already half-closed its write side; server can still write response! */
    void *resp = pion_str_from_cstr("pong-after-fin", -1);
    assert(pion_tcp_write(e->world, cfd, resp) == 14);
    pion_rc_dec(resp);
    pion_tcp_close(e->world, cfd);
}

static void test_mt_poll_wakeup_and_tcp_half_close(int argc, char **argv) {
    void *w = pion_world_init(argc, argv);

    /* 1. Cross-thread poller wakeup bridge */
    int32_t pfd = pion_poll_create(w);
    assert(pfd >= 0);
#ifndef _WIN32
    assert_fd_noinherit(pfd);
#endif
    int64_t packed = pion_poll_wakeup_open(w);
    assert(packed >= 0);
    int32_t rfd = (int32_t)((packed >> 32) & 0x7FFFFFFF);
    int32_t wfd = (int32_t)(packed & 0x7FFFFFFF);
    assert(rfd >= 0 && wfd >= 0);
    assert_fd_noinherit(rfd);
    assert_fd_noinherit(wfd);
    assert(pion_poll_ctl(w, pfd, 1, rfd, 1) == 1);
    assert(pion_poll_wakeup_drain(w, rfd) == 0);

    void *fds = pion_arr_new(0, 0);
    void *evs = pion_arr_new(0, 0);
    assert(pion_poll_wait(w, pfd, fds, evs, 16, 0) == 0);

    void *gate = pion_chan_new(1, 0);
    void *sc = pion_scope_begin();
    WakeTestEnv *we = (WakeTestEnv *)pion_alloc(sizeof(WakeTestEnv), PION_TAG_STRUCT, wake_test_env_drop);
    pion_rc_inc(w);
    pion_rc_inc(gate);
    we->world = w;
    we->gate = gate;
    we->write_fd = wfd;
    we->count = 5;
    pion_scope_spawn(sc, wake_test_worker, we);
    pion_rc_dec(we);

    assert(pion_chan_send(gate, 1) == 1);
    int32_t n = pion_poll_wait(w, pfd, fds, evs, 16, 5000);
    assert(n == 1);
    assert(pion_arr_get(fds, 0) == (int64_t)rfd);
    assert((pion_arr_get(evs, 0) & 1) != 0);
    pion_scope_end(sc);
    assert(pion_poll_wakeup_drain(w, rfd) >= 1);
    assert(pion_poll_wakeup_drain(w, rfd) == 0);
    assert(pion_poll_wait(w, pfd, fds, evs, 16, 0) == 0);

    assert(pion_poll_ctl(w, pfd, 3, rfd, 0) == 1);
    pion_poll_wakeup_close(w, rfd, wfd);
    pion_poll_close(w, pfd);
    pion_rc_dec(gate);
    pion_rc_dec(fds);
    pion_rc_dec(evs);

    /* 2. TCP write half-close (FIN) */
    void *host = pion_str_from_cstr("127.0.0.1", -1);
    int32_t lfd = pion_tcp_listen(w, host, 0);
    assert(lfd >= 0);
    assert_fd_noinherit(lfd);
    int32_t port = pion_tcp_local_port(w, lfd);
    assert(port > 0);
    void *sc2 = pion_scope_begin();
    HalfCloseEnv *he = (HalfCloseEnv *)pion_alloc(sizeof(HalfCloseEnv), PION_TAG_STRUCT, half_close_env_drop);
    pion_rc_inc(w);
    he->world = w;
    he->lfd = lfd;
    pion_scope_spawn(sc2, half_close_server, he);
    pion_rc_dec(he);

    int32_t cfd = pion_tcp_connect(w, host, port);
    assert(cfd >= 0);
    assert_fd_noinherit(cfd);
    void *req = pion_str_from_cstr("ping-half", -1);
    assert(pion_tcp_write(w, cfd, req) == 9);
    pion_rc_dec(req);
    assert(pion_tcp_shutdown_write(w, cfd) == 0);

    void *rsb = pion_strbuf_new(0);
    for (;;) {
        void *chunk = pion_tcp_read(w, cfd, 128);
        if (pion_str_len(chunk) == 0) {
            pion_rc_dec(chunk);
            break;
        }
        pion_strbuf_push_str(rsb, chunk);
        pion_rc_dec(chunk);
    }
    void *resp = pion_strbuf_to_str(rsb);
    void *exp_resp = pion_str_from_cstr("pong-after-fin", -1);
    assert(pion_str_eq(resp, exp_resp) == 1);
    pion_rc_dec(resp);
    pion_rc_dec(exp_resp);
    pion_rc_dec(rsb);
    pion_tcp_close(w, cfd);
    pion_scope_end(sc2);
    pion_tcp_close(w, lfd);
    /* Negative control: plain socket() defaults to inheritable across exec/spawn */
    {
#ifdef _WIN32
        SOCKET raw_s = socket(AF_INET, SOCK_STREAM, 0);
        assert(raw_s != INVALID_SOCKET);
        DWORD raw_flags = 0;
        assert(GetHandleInformation((HANDLE)raw_s, &raw_flags) != 0);
        assert((raw_flags & HANDLE_FLAG_INHERIT) != 0);
        closesocket(raw_s);
#else
        int raw_s = socket(AF_INET, SOCK_STREAM, 0);
        assert(raw_s >= 0);
        int raw_flags = fcntl(raw_s, F_GETFD);
        assert(raw_flags >= 0);
        assert((raw_flags & FD_CLOEXEC) == 0);
        close(raw_s);
#endif
    }
    /* 3. Nonblocking listen_reuse + accept_nb also mark sockets non-inheritable */
    {
        int32_t nlfd = pion_tcp_listen_reuse(w, host, 0);
        assert(nlfd >= 0);
        assert_fd_noinherit(nlfd);
        assert(pion_tcp_set_nonblock(w, nlfd, 1) == 1);
        int32_t nport = pion_tcp_local_port(w, nlfd);
        assert(nport > 0);
        int32_t npfd = pion_poll_create(w);
        assert(npfd >= 0);
        assert(pion_poll_ctl(w, npfd, 1, nlfd, 1) == 1);
        void *nfds = pion_arr_new(0, 0);
        void *nevs = pion_arr_new(0, 0);
        int32_t ncfd = pion_tcp_connect(w, host, nport);
        assert(ncfd >= 0);
        assert_fd_noinherit(ncfd);
        assert(pion_poll_wait(w, npfd, nfds, nevs, 4, 2000) >= 1);
        int32_t nafd = pion_tcp_accept_nb(w, nlfd);
        assert(nafd >= 0);
        assert_fd_noinherit(nafd);
        assert(pion_poll_ctl(w, npfd, 3, nlfd, 0) == 1);
        pion_poll_close(w, npfd);
        pion_rc_dec(nfds);
        pion_rc_dec(nevs);
        pion_tcp_close(w, nafd);
        pion_tcp_close(w, ncfd);
        pion_tcp_close(w, nlfd);
    }
    pion_rc_dec(host);
    pion_rc_dec(w);
    printf("[PASS] mt_poll_wakeup_and_tcp_half_close (cross-thread wakeup + TCP FIN half-close)\n");
}

#if defined(__linux__) || defined(__APPLE__)
static volatile sig_atomic_t g_poll_eintr_hits = 0;
static void poll_eintr_handler(int sig) {
    (void)sig;
    g_poll_eintr_hits++;
}

typedef struct {
    pthread_t target;
    _Atomic int ready;
    _Atomic int stop;
} PollEintrCtx;

static void *poll_eintr_sender(void *arg) {
    PollEintrCtx *ctx = (PollEintrCtx *)arg;
    atomic_store_explicit(&ctx->ready, 1, memory_order_release);
    struct timespec ts = { 0, 3000000L };
    while (!atomic_load_explicit(&ctx->stop, memory_order_acquire)) {
        nanosleep(&ts, NULL);
        if (atomic_load_explicit(&ctx->stop, memory_order_acquire)) break;
        (void)pthread_kill(ctx->target, SIGUSR1);
    }
    return NULL;
}
#endif

static void test_poll_eintr_timeout(void *w) {
#if defined(__linux__) || defined(__APPLE__)
#if defined(__SANITIZE_THREAD__)
#define PION_TEST_POLL_TSAN 1
#elif defined(__has_feature)
#if __has_feature(thread_sanitizer)
#define PION_TEST_POLL_TSAN 1
#else
#define PION_TEST_POLL_TSAN 0
#endif
#else
#define PION_TEST_POLL_TSAN 0
#endif
    int32_t pfd = pion_poll_create(w);
    assert(pfd >= 0);
    void *fds = pion_arr_new(0, 8);
    void *evs = pion_arr_new(0, 8);

    struct sigaction sa, old_sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = poll_eintr_handler;
    sigemptyset(&sa.sa_mask);
    sa.sa_flags = 0;
    assert(sigaction(SIGUSR1, &sa, &old_sa) == 0);

    sigset_t unblock_set, old_mask;
    sigemptyset(&unblock_set);
    sigaddset(&unblock_set, SIGUSR1);
    assert(pthread_sigmask(SIG_UNBLOCK, &unblock_set, &old_mask) == 0);

    int got_eintr = 0;
    for (int attempt = 0; attempt < 3; attempt++) {
        g_poll_eintr_hits = 0;
        PollEintrCtx ctx;
        ctx.target = pthread_self();
        atomic_init(&ctx.ready, 0);
        atomic_init(&ctx.stop, 0);
        pthread_t helper;
        assert(pthread_create(&helper, NULL, poll_eintr_sender, &ctx) == 0);
        while (!atomic_load_explicit(&ctx.ready, memory_order_acquire)) {
            struct timespec y = { 0, 1000000L };
            nanosleep(&y, NULL);
        }

        int64_t t0 = pion_clock_monotonic_us();
        int32_t n = pion_poll_wait(w, pfd, fds, evs, 8, 120);
        int64_t elapsed_ms = (pion_clock_monotonic_us() - t0) / 1000;

        atomic_store_explicit(&ctx.stop, 1, memory_order_release);
        assert(pthread_join(helper, NULL) == 0);

        assert(n == 0);
        assert(elapsed_ms >= 80 && elapsed_ms < 2000);
#if PION_TEST_POLL_TSAN
        got_eintr = 1;
        break;
#else
        if (g_poll_eintr_hits >= 2) {
            got_eintr = 1;
            break;
        }
#endif
    }

    (void)sigaction(SIGUSR1, &old_sa, NULL);
    (void)pthread_sigmask(SIG_SETMASK, &old_mask, NULL);

    assert(got_eintr);
#undef PION_TEST_POLL_TSAN

    pion_poll_close(w, pfd);
    pion_rc_dec(fds);
    pion_rc_dec(evs);
#else
    (void)w;
#endif
}

static void test_w3_rt_refactors(int argc, char **argv) {
    void *w = pion_world_init(argc, argv);

    /* 1. pion_arr_reverse with flat POD stride > 64 bytes (80 B elements) */
    {
        void *a = pion_arr_new(0, 80);
        for (int i = 0; i < 5; i++) {
            uint8_t *slot = (uint8_t *)pion_arr_push_flat_grow(a);
            for (int k = 0; k < 80; k++) slot[k] = (uint8_t)(i * 31 + k);
            ((PionArray *)a)->len++;
        }
        pion_arr_reverse(a);
        const uint8_t *base = (const uint8_t *)((PionArray *)a)->data;
        for (int i = 0; i < 5; i++) {
            int orig = 4 - i;
            for (int k = 0; k < 80; k++) {
                assert(base[i * 80 + k] == (uint8_t)(orig * 31 + k));
            }
        }
        pion_rc_dec(a);
    }

    test_poll_eintr_timeout(w);

    /* 2. pion_poll_wait with 4-byte compact Array[Int] (elem_stride == 4) merging READ|WRITE */
    {
        int32_t pfd = pion_poll_create(w);
        assert(pfd >= 0);
        int64_t packed = pion_poll_wakeup_open(w);
        assert(packed >= 0);
        int32_t rfd = (int32_t)((packed >> 32) & 0x7FFFFFFF);
        int32_t wfd = (int32_t)(packed & 0x7FFFFFFF);
        assert(pion_poll_wakeup_signal(w, wfd) == 1);
        assert(pion_poll_ctl(w, pfd, 1, rfd, 3) == 1);
        void *fds4 = pion_arr_new(0, 4);
        void *evs4 = pion_arr_new(0, 4);
        int32_t n = pion_poll_wait(w, pfd, fds4, evs4, 16, 1000);
        assert(n == 1);
        assert(pion_arr_len(fds4) == 1 && pion_arr_len(evs4) == 1);
        assert(pion_arr_get(fds4, 0) == (int64_t)rfd);
        assert((pion_arr_get(evs4, 0) & 1) != 0);
#if defined(__APPLE__)
        /* macOS socketpair is simultaneously readable & writable; verify kqueue merges both filters */
        assert((pion_arr_get(evs4, 0) & 3) == 3);
        /* Aliased output arrays (out_fds == out_events) must produce [rfd, mask] without corruption */
        void *both4 = pion_arr_new(0, 4);
        assert(pion_poll_wait(w, pfd, both4, both4, 16, 1000) == 1);
        assert(pion_arr_len(both4) == 2);
        assert(pion_arr_get(both4, 0) == (int64_t)rfd);
        assert((pion_arr_get(both4, 1) & 3) == 3);
        pion_rc_dec(both4);
#endif
        assert(pion_poll_wakeup_drain(w, rfd) >= 1);
        assert(pion_poll_ctl(w, pfd, 3, rfd, 0) == 1);
        pion_poll_wakeup_close(w, rfd, wfd);
        pion_poll_close(w, pfd);
        pion_rc_dec(fds4);
        pion_rc_dec(evs4);
    }

    /* 3. pion_world_exec_capture / _bytes across multiple PionStrBuf growths (12288 B) */
    {
        void *args = pion_arr_new(3, 1);
        void *sh = pion_str_from_cstr(PION_TEST_SH, -1);
        void *dash_c = pion_str_from_cstr("-c", -1);
        void *cmd = pion_str_from_cstr(
            "s=0123456789abcdef; s=$s$s$s$s; s=$s$s$s$s; s=$s$s$s$s; s=$s$s$s$s; printf '%s%s%s' \"$s\" \"$s\" \"$s\"",
            -1);
        pion_arr_push(args, (int64_t)(uintptr_t)sh);
        pion_arr_push(args, (int64_t)(uintptr_t)dash_c);
        pion_arr_push(args, (int64_t)(uintptr_t)cmd);
        int32_t rc = -1;
        void *out_s = pion_world_exec_capture(w, args, &rc);
        assert(rc == 0);
        assert(pion_str_len(out_s) == 12288);
        assert(pion_str_byte_at(out_s, 0) == '0');
        assert(pion_str_byte_at(out_s, 4095) == 'f');
        assert(pion_str_byte_at(out_s, 4096) == '0');
        assert(pion_str_byte_at(out_s, 12287) == 'f');
        assert(((PionString *)out_s)->data[12288] == '\0');
        pion_rc_dec(out_s);

        rc = -1;
        void *out_b = pion_world_exec_capture_bytes(w, args, &rc);
        assert(rc == 0);
        assert(pion_bytes_len(out_b) == 12288);
        assert(pion_bytes_get(out_b, 0) == '0');
        assert(pion_bytes_get(out_b, 12287) == 'f');
        pion_rc_dec(out_b);

        /* Short 1-byte capture must return tight backing capacity (not an 8 KiB scratch buffer) */
        void *cmd1 = pion_str_from_cstr("printf x", -1);
        pion_arr_set(args, 2, (int64_t)(uintptr_t)cmd1);
        rc = -1;
        void *out_b1 = pion_world_exec_capture_bytes(w, args, &rc);
        assert(rc == 0);
        assert(pion_bytes_len(out_b1) == 1);
        assert(pion_bytes_get(out_b1, 0) == 'x');
        assert(((PionBytes *)out_b1)->cap == 1);
        pion_rc_dec(out_b1);
        pion_rc_dec(cmd1);

        pion_rc_dec(sh);
        pion_rc_dec(dash_c);
        pion_rc_dec(cmd);
        pion_rc_dec(args);
    }

    pion_rc_dec(w);
    printf("[PASS] w3_rt_refactors (flat-stride reverse, 4B Array[Int] poll merge, 12 KiB exec capture)\n");
}

static int g_test_clo_freeze_calls = 0;

static void test_clo_freeze_hook(void *clo) {
    g_test_clo_freeze_calls++;
    void **slots = (void **)clo;
    /* Freeze captured child at slot 2 and self-reference at slot 3 (cycle check). */
    if (slots[2]) pion_rc_freeze(slots[2]);
    if (slots[3]) pion_rc_freeze(slots[3]);
}

static void test_clo_freeze_drop(void *clo) {
    void **slots = (void **)clo;
    if (slots[2]) pion_rc_dec(slots[2]);
}

static inline PionHeader *test_clo_hdr(void *p) {
    return ((PionHeader *)p) - 1;
}

static void test_closure_freeze_and_immortalize(void) {
    g_test_clo_freeze_calls = 0;
    /* 1. Heap closure with PION_FLAG_CLO_FREEZE invokes slot-1 freeze_fn once,
     *    recursively freezes captured child, and terminates cleanly on self-cycle. */
    void *child = pion_str_from_cstr("clo_child", 9);
    void **clo = (void **)pion_alloc(32, PION_TAG_CLOSURE, test_clo_freeze_drop);
    test_clo_hdr(clo)->flags |= PION_FLAG_CLO_FREEZE;
    clo[0] = (void *)(uintptr_t)0x1234;
    clo[1] = (void *)(uintptr_t)test_clo_freeze_hook;
    clo[2] = child;
    clo[3] = clo; /* intentional cycle */
    assert(test_clo_hdr(child)->owner_tid != 0);
    pion_rc_freeze(clo);
    assert(g_test_clo_freeze_calls == 1);
    assert(test_clo_hdr(clo)->owner_tid == 0);
    assert(test_clo_hdr(child)->owner_tid == 0);
    /* Second freeze is idempotent and must not re-invoke freeze_fn. */
    pion_rc_freeze(clo);
    assert(g_test_clo_freeze_calls == 1);
    pion_rc_dec(clo);

    /* 2. Heap closure without PION_FLAG_CLO_FREEZE must NOT read slot 1 as a fn ptr. */
    void **plain = (void **)pion_alloc(16, PION_TAG_CLOSURE, NULL);
    plain[0] = (void *)(uintptr_t)0x5678;
    plain[1] = (void *)(uintptr_t)0xdeadbeef; /* non-callable scalar payload */
    pion_rc_freeze(plain);
    assert(test_clo_hdr(plain)->owner_tid == 0);
    assert(g_test_clo_freeze_calls == 1);
    pion_rc_dec(plain);

    /* 3. pion_rc_immortalize on a PION_FLAG_CLO_FREEZE closure invokes freeze_fn once
     *    to freeze its captures while marking the closure IMMORTAL. */
    void *c2 = pion_str_from_cstr("imm_child", 9);
    void **iclo = (void **)pion_alloc(32, PION_TAG_CLOSURE, test_clo_freeze_drop);
    test_clo_hdr(iclo)->flags |= PION_FLAG_CLO_FREEZE;
    iclo[0] = (void *)(uintptr_t)0x1234;
    iclo[1] = (void *)(uintptr_t)test_clo_freeze_hook;
    iclo[2] = c2;
    iclo[3] = iclo;
    assert(test_clo_hdr(c2)->owner_tid != 0);
    pion_rc_immortalize(iclo);
    assert(g_test_clo_freeze_calls == 2);
    assert((test_clo_hdr(iclo)->flags & PION_FLAG_IMMORTAL) != 0);
    assert(test_clo_hdr(c2)->owner_tid == 0);
    /* Re-immortalize and freeze on immortal closure are no-ops. */
    pion_rc_immortalize(iclo);
    pion_rc_freeze(iclo);
    assert(g_test_clo_freeze_calls == 2);
    /* Clean up iclo's child explicitly for LSan/ASan hygiene (iclo itself is immortal). */
    pion_rc_dec(c2);
    test_clo_hdr(iclo)->flags &= (uint16_t)~PION_FLAG_IMMORTAL;
    iclo[2] = NULL;
    atomic_store_explicit(&test_clo_hdr(iclo)->shared_rc, 1u, memory_order_relaxed);
    pion_rc_dec(iclo);

    /* 4. PION_FLAG_DROP_MASK (0x1000): unified recursive drop, freeze, and immortalize
     *    through raw 64-bit slot bitmasks in hdr->drop_fn (zero per-type helpers). */
    void *leaf_s = pion_str_from_cstr("mask_leaf", 9);
    void **inner = (void **)pion_alloc_uninit(16, (uint16_t)(PION_TAG_STRUCT | PION_FLAG_DROP_MASK),
                                              (PionDropFn)(uintptr_t)2u); /* slot 1 */
    inner[0] = (void *)(uintptr_t)42;
    inner[1] = leaf_s;
    void **outer = (void **)pion_alloc_uninit(32, (uint16_t)(PION_TAG_CLOSURE | PION_FLAG_DROP_MASK),
                                              (PionDropFn)(uintptr_t)0xAu); /* slots 1 & 3 (slot 3 = NULL) */
    outer[0] = (void *)(uintptr_t)0xBEEF;
    outer[1] = inner;
    outer[2] = (void *)(uintptr_t)99;
    outer[3] = NULL;
    assert(test_clo_hdr(outer)->type_tag == PION_TAG_CLOSURE);
    assert((test_clo_hdr(outer)->flags & PION_FLAG_DROP_MASK) != 0);
    assert(test_clo_hdr(inner)->owner_tid != 0 && test_clo_hdr(leaf_s)->owner_tid != 0);
    pion_rc_freeze(outer);
    assert(test_clo_hdr(outer)->owner_tid == 0);
    assert(test_clo_hdr(inner)->owner_tid == 0);
    assert(test_clo_hdr(leaf_s)->owner_tid == 0);
    /* Self-referential cycle under DROP_MASK terminates immediately without infinite recursion. */
    void **cyc = (void **)pion_alloc_uninit(16, (uint16_t)(PION_TAG_STRUCT | PION_FLAG_DROP_MASK),
                                            (PionDropFn)(uintptr_t)1u);
    cyc[0] = cyc;
    cyc[1] = NULL;
    pion_rc_freeze(cyc);
    assert(test_clo_hdr(cyc)->owner_tid == 0);
    cyc[0] = NULL;
    pion_rc_dec(cyc);
    /* Drop outer cascades through inner -> leaf_s cleanly. */
    pion_rc_dec(outer);

    /* 5. PION_FLAG_DROP_OPS (0x2000): custom PionTypeOps { drop, freeze } dispatch. */
    static const PionTypeOps custom_ops = { test_clo_freeze_drop, test_clo_freeze_hook };
    g_test_clo_freeze_calls = 0;
    void *oc = pion_str_from_cstr("ops_child", 9);
    void **opso = (void **)pion_alloc_uninit(32, (uint16_t)(PION_TAG_STRUCT | PION_FLAG_DROP_OPS),
                                             (PionDropFn)(const void *)&custom_ops);
    opso[0] = NULL;
    opso[1] = NULL;
    opso[2] = oc;
    opso[3] = opso;
    assert(test_clo_hdr(opso)->type_tag == PION_TAG_STRUCT);
    assert((test_clo_hdr(opso)->flags & PION_FLAG_DROP_OPS) != 0);
    pion_rc_freeze(opso);
    assert(g_test_clo_freeze_calls == 1);
    assert(test_clo_hdr(opso)->owner_tid == 0);
    assert(test_clo_hdr(oc)->owner_tid == 0);
    pion_rc_dec(opso);

    /* 6. pion_rc_immortalize on a DROP_MASK struct marks the root IMMORTAL while
     *    freezing (NOT immortalizing) its slot children so mutable fields stay reclaimable. */
    void *mchild = pion_str_from_cstr("mut_field", 9);
    void **mroot = (void **)pion_alloc_uninit(16, (uint16_t)(PION_TAG_STRUCT | PION_FLAG_DROP_MASK),
                                              (PionDropFn)(uintptr_t)1u);
    mroot[0] = mchild;
    mroot[1] = NULL;
    pion_rc_immortalize(mroot);
    assert((test_clo_hdr(mroot)->flags & PION_FLAG_IMMORTAL) != 0);
    assert(test_clo_hdr(mchild)->owner_tid == 0);
    assert((test_clo_hdr(mchild)->flags & PION_FLAG_FROZEN) != 0);
    assert((test_clo_hdr(mchild)->flags & PION_FLAG_IMMORTAL) == 0);
    /* Overwrite mutable slot and release old child (must actually free, no LSan leak). */
    mroot[0] = NULL;
    pion_rc_dec(mchild);
    test_clo_hdr(mroot)->flags &= (uint16_t)~PION_FLAG_IMMORTAL;
    atomic_store_explicit(&test_clo_hdr(mroot)->shared_rc, 1u, memory_order_relaxed);
    pion_rc_dec(mroot);

    /* 7. Custom high type_tag bits (e.g. 0x0104) survive DROP_MASK / DROP_OPS stripping
     *    on both fast slab and slow large allocation paths. */
    void *hi_fast = pion_alloc_uninit(16, (uint16_t)(0x0104u | PION_FLAG_DROP_MASK), NULL);
    assert(test_clo_hdr(hi_fast)->type_tag == 0x0104u);
    assert((test_clo_hdr(hi_fast)->flags & PION_FLAG_DROP_MASK) != 0);
    pion_rc_dec(hi_fast);
    void *hi_slow = pion_alloc_uninit(4096, (uint16_t)(0x0104u | PION_FLAG_DROP_OPS), NULL);
    assert(test_clo_hdr(hi_slow)->type_tag == 0x0104u);
    assert((test_clo_hdr(hi_slow)->flags & PION_FLAG_DROP_OPS) != 0);
    pion_rc_dec(hi_slow);
}

#if defined(__SANITIZE_THREAD__)
#define PION_TEST_DEEP_N 60000
#elif defined(__has_feature)
#if __has_feature(thread_sanitizer)
#define PION_TEST_DEEP_N 60000
#else
#define PION_TEST_DEEP_N 300000
#endif
#else
#define PION_TEST_DEEP_N 300000
#endif

static _Atomic int64_t g_deep_ops_freeze_calls = 0;

static void deep_ops_drop(void *p) {
    void **slots = (void **)p;
    if (slots[0]) pion_rc_dec(slots[0]);
}

static void deep_ops_freeze(void *p) {
    atomic_fetch_add_explicit(&g_deep_ops_freeze_calls, 1, memory_order_relaxed);
    void **slots = (void **)p;
    if (slots[0]) pion_rc_freeze(slots[0]);
}

static void test_deep_freeze_and_immortalize(void) {
    const int n_mask = PION_TEST_DEEP_N;

    /* 1. 300k-node DROP_MASK linked list: pion_rc_freeze must NOT stack-overflow. */
    void **head = NULL;
    void **tail_ref = NULL;
    for (int i = 0; i < n_mask; i++) {
        void **node = (void **)pion_alloc_uninit(
            16, (uint16_t)(PION_TAG_STRUCT | PION_FLAG_DROP_MASK),
            (PionDropFn)(uintptr_t)1u);
        node[0] = head;
        node[1] = (void *)(uintptr_t)(i + 1);
        if (i == 0) tail_ref = node;
        head = node;
    }
    pion_rc_freeze(head);
    assert(test_clo_hdr(head)->owner_tid == 0);
    assert((test_clo_hdr(head)->flags & PION_FLAG_FROZEN) != 0);
    assert(test_clo_hdr(tail_ref)->owner_tid == 0);
    assert((test_clo_hdr(tail_ref)->flags & PION_FLAG_FROZEN) != 0);
    assert((int)(uintptr_t)tail_ref[1] == 1);
    pion_rc_dec(head);

    /* 2. Shared-tail DAG crossing depth >= 64: shared node must freeze exactly once
     *    with shared_rc == 2 (no double-count, no freeze_owner panic). */
    void **shared = (void **)pion_alloc_uninit(
        16, (uint16_t)(PION_TAG_STRUCT | PION_FLAG_DROP_MASK),
        (PionDropFn)(uintptr_t)1u);
    shared[0] = pion_str_from_cstr("dag_leaf", 8);
    shared[1] = NULL;
    void **chain = shared;
    pion_rc_inc(shared); /* second ref held via root->slot1 */
    for (int i = 0; i < 200; i++) {
        void **node = (void **)pion_alloc_uninit(
            16, (uint16_t)(PION_TAG_STRUCT | PION_FLAG_DROP_MASK),
            (PionDropFn)(uintptr_t)1u);
        node[0] = chain;
        node[1] = NULL;
        chain = node;
    }
    void **dag_root = (void **)pion_alloc_uninit(
        16, (uint16_t)(PION_TAG_STRUCT | PION_FLAG_DROP_MASK),
        (PionDropFn)(uintptr_t)3u);
    dag_root[0] = chain;
    dag_root[1] = shared;
    pion_rc_freeze(dag_root);
    assert(test_clo_hdr(shared)->owner_tid == 0);
    assert(atomic_load_explicit(&test_clo_hdr(shared)->shared_rc, memory_order_relaxed) == 2u);
    assert(test_clo_hdr(shared[0])->owner_tid == 0);
    pion_rc_dec(dag_root);

    /* 3. Deep PION_FLAG_DROP_OPS custom freeze chain (50k nodes). */
    static const PionTypeOps deep_ops = { deep_ops_drop, deep_ops_freeze };
    const int n_ops = 50000;
    atomic_store_explicit(&g_deep_ops_freeze_calls, 0, memory_order_relaxed);
    void **ops_head = NULL;
    for (int i = 0; i < n_ops; i++) {
        void **node = (void **)pion_alloc_uninit(
            16, (uint16_t)(PION_TAG_STRUCT | PION_FLAG_DROP_OPS),
            (PionDropFn)(const void *)&deep_ops);
        node[0] = ops_head;
        node[1] = NULL;
        ops_head = node;
    }
    pion_rc_freeze(ops_head);
    assert(atomic_load_explicit(&g_deep_ops_freeze_calls, memory_order_relaxed) == n_ops);
    pion_rc_dec(ops_head);

    /* 4. Deep nested Array chain under pion_rc_immortalize (60k nodes),
     *    verifying root/mid/leaf IMMORTAL, then cleanly tearing down (0 LSan leaks). */
    const int n_arr = 60000;
    void **arr_nodes = (void **)malloc((size_t)n_arr * sizeof(void *));
    assert(arr_nodes != NULL);
    void *cur = NULL;
    for (int i = 0; i < n_arr; i++) {
        void *a = pion_arr_new(1, 1);
        if (cur) pion_arr_push(a, (int64_t)(uintptr_t)cur);
        arr_nodes[i] = a;
        cur = a;
    }
    pion_rc_immortalize(cur);
    assert((test_clo_hdr(arr_nodes[n_arr - 1])->flags & PION_FLAG_IMMORTAL) != 0);
    assert((test_clo_hdr(arr_nodes[n_arr / 2])->flags & PION_FLAG_IMMORTAL) != 0);
    assert((test_clo_hdr(arr_nodes[0])->flags & PION_FLAG_IMMORTAL) != 0);
    for (int i = 0; i < n_arr; i++) {
        PionHeader *h = test_clo_hdr(arr_nodes[i]);
        h->flags &= (uint16_t)~PION_FLAG_IMMORTAL;
        atomic_store_explicit(&h->shared_rc, 1u, memory_order_relaxed);
    }
    free(arr_nodes);
    pion_rc_dec(cur);

    printf("[PASS] deep_freeze_and_immortalize (mask=%d, ops=%d, arr=%d, dag)\n",
           n_mask, n_ops, n_arr);
}

static void mt_deep_freeze_consumer(void *arg) {
    void *ch = arg;
    int64_t val = 0;
    assert(pion_chan_recv(ch, &val) == 1);
    void **head = (void **)(uintptr_t)val;
    int count = 0;
    void **cur = head;
    while (cur) {
        assert(test_clo_hdr(cur)->owner_tid == 0);
        count++;
        cur = (void **)cur[0];
    }
    assert(count == PION_TEST_DEEP_N);
    pion_rc_dec(head);
}

static void mt_split_arr_worker(void *arg) {
    void *ch = arg;
    void *sep = pion_str_from_cstr(",", 1);
    void *src = pion_str_from_cstr("a,bb,ccc,dddd,eeeee,ffffff,ggggggg,hhhhhhhh,1,22,333", 51);
    for (int iter = 0; iter < 500; iter++) {
        void *parts = pion_str_split(src, sep);
        assert(pion_arr_len(parts) == 11);
        if ((iter & 31) == 0) {
            /* Freeze and send every 32nd split array across threads */
            assert(pion_chan_send(ch, (int64_t)(uintptr_t)parts) == 1);
        }
        pion_rc_dec(parts);
    }
    pion_rc_dec(src);
    pion_rc_dec(sep);
}

#ifndef _WIN32
static void *foreign_c_thread_fn(void *arg) {
    void *frozen_str = arg;
    /* Before any Pion allocation on this raw pthread, tls_state.tid == 0 and
     * tls_state.slab == NULL. RC on a frozen object (owner_tid == 0) must still
     * take the atomic shared_rc path, never local_rc. */
    for (int i = 0; i < 64; i++) {
        pion_rc_inc(frozen_str);
        pion_rc_dec(frozen_str);
    }
    /* First allocations lazily initialize tls_state.tid (>= 2) and slab. */
    void *small_obj = pion_alloc_uninit(32, PION_TAG_STRUCT, NULL);
    void *med_obj = pion_alloc_uninit(4096, PION_TAG_STRUCT, NULL);
    void *large_obj = pion_alloc_uninit(128 * 1024, PION_TAG_STRUCT, NULL);
    uint64_t tid = pion_cur_tid();
    assert(tid >= 2u);
    assert(test_clo_hdr(small_obj)->owner_tid == (uint32_t)tid);
    assert(test_clo_hdr(med_obj)->owner_tid == (uint32_t)tid);
    assert(test_clo_hdr(large_obj)->owner_tid == (uint32_t)tid);
    pion_rc_dec(small_obj);
    pion_rc_dec(med_obj);
    pion_rc_dec(large_obj);
    pion_rc_dec(frozen_str);
    return NULL;
}
#endif

/* A task goes on here: what it made is still its own, unfrozen. */
static void set_tid_body(void **task) { /* its tid, a map that was just asked for its key, the key, a string */
    uint64_t own = pion_cur_tid(), tid = (uint64_t)(uintptr_t)task[0];
    void *mine = tl_node();
    assert(own != tid && pion_hdr_owner(mine) == (uint32_t)own);
    pion_rc_set_tid(tid);
    assert(pion_cur_tid() == tid);
    int64_t v = 0;
    assert(pion_map_try_get(task[1], task[2], &v) == 1 && v == 1);
    for (int i = 0; i < 200; i++) { /* its entries move */
        void *k = pion_int_to_str(i);
        pion_map_set(task[1], k, i);
        pion_rc_dec(k);
    }
    pion_map_set(task[1], task[2], 2);
    pion_rc_inc(task[3]);
    pion_rc_dec(task[3]);
    pion_rc_dec(task[3]);
    task[3] = pion_int_to_str(4711);
    assert(pion_hdr_owner(task[3]) == (uint32_t)tid);
    pion_rc_set_tid(0);
    assert(pion_cur_tid() == own);
    assert(tl_node() == mine);
    pion_rc_inc(mine);
    pion_rc_dec(mine);
    pion_rc_set_tid(tid); /* the exit hook drops `mine` with the thread's own tid */
}
#ifdef _WIN32
static DWORD WINAPI set_tid_thread(LPVOID task) {
    set_tid_body(task);
    return 0;
}
#else
static void *set_tid_thread(void *task) {
    set_tid_body(task);
    return NULL;
}
#endif

static void test_mt_set_tid(void) {
    uint64_t own = pion_cur_tid(), tid = pion_rc_new_tid(), other = pion_rc_new_tid();
    assert(own == 1u && tid > 1u && other > tid);
    void *here = pion_str_from_cstr("the_thread's", 12);
    pion_rc_set_tid(tid);
    void *task[4] = {(void *)(uintptr_t)tid, pion_map_new(0), pion_str_from_cstr("asked_last", 10), pion_str_from_cstr("made_here", 9)};
    int64_t v = 0;
    pion_map_set(task[1], task[2], 1);
    assert(pion_map_try_get(task[1], task[2], &v) == 1 && v == 1);
    assert(pion_hdr_owner(task[1]) == (uint32_t)tid);
    pion_rc_set_tid(0); /* it leaves */
    assert(pion_cur_tid() == own);
    pion_rc_inc(here);
    pion_rc_dec(here);
#ifdef _WIN32
    HANDLE th = CreateThread(NULL, 0, set_tid_thread, task, 0, NULL);
    assert(th != NULL);
    assert(WaitForSingleObject(th, INFINITE) == WAIT_OBJECT_0);
    CloseHandle(th);
#else
    pthread_t th;
    assert(pthread_create(&th, NULL, set_tid_thread, task) == 0);
    assert(pthread_join(th, NULL) == 0);
#endif
    pion_rc_set_tid(tid); /* and is back */
    assert(pion_map_try_get(task[1], task[2], &v) == 1 && v == 2);
    assert(pion_map_len(task[1]) == 201);
    for (int i = 1; i < 4; i++) pion_rc_dec(task[i]);
    pion_rc_set_tid(0);
    pion_rc_dec(here);
    printf("[PASS] mt_set_tid (a task goes on at another thread with what it made)\n");
}

/* pion_mutex_try_lock never waits, says who is in the way, and leaves *out_val
 * alone unless it got the lock. */
#define TRY_LOCK_KEPT INT64_C(0x5a5a5a5a5a5a5a5a)

static void try_lock_says(void *mu, int32_t want, int64_t val) {
    int64_t out = TRY_LOCK_KEPT;
    int32_t got = pion_mutex_try_lock(mu, &out);
    assert(got == want);
    assert(out == (want == 1 ? val : TRY_LOCK_KEPT));
}

static void test_mutex_try_lock(const char *phase) {
    void *mu = pion_mutex_new(7, 0);
    try_lock_says(mu, 1, 7);
    try_lock_says(mu, -1, 0);
    pion_mutex_set(mu, 8); /* knows its owner, or this would wait for itself */
    pion_mutex_unlock(mu);
    assert(pion_mutex_lock(mu) == 8);
    try_lock_says(mu, -1, 0);
    pion_mutex_set_and_unlock(mu, 9);
    assert(pion_mutex_try_lock(mu, NULL) == 1);
    pion_mutex_unlock(mu);
    try_lock_says(mu, 1, 9);
    pion_mutex_unlock(mu);
    pion_rc_dec(mu);
    printf("[PASS] mutex_try_lock (%s)\n", phase);
}

static void try_lock_refused(void *mu) { try_lock_says(mu, 0, 0); }

static void try_lock_gets(void *mu) {
    try_lock_says(mu, 1, 10);
    pion_mutex_set_and_unlock(mu, 0);
}

enum { TRY_LOCK_THREADS = 4, TRY_LOCK_ROUNDS = 2000 };

static void try_lock_counts(void *mu) {
    for (int i = 0; i < TRY_LOCK_ROUNDS; i++) {
        int64_t v = 0;
        int32_t got;
        while ((got = pion_mutex_try_lock(mu, &v)) != 1) {
            assert(got == 0);
            rt_test_yield();
        }
        pion_mutex_set_and_unlock(mu, v + 1);
    }
}

static void try_lock_on(void (*fn)(void *), int threads, void *mu) {
    void *sc = pion_scope_begin();
    for (int i = 0; i < threads; i++) pion_scope_spawn(sc, fn, mu);
    pion_scope_end(sc);
}

static void test_mt_mutex_try_lock(void) {
    test_mutex_try_lock("mt");
    void *mu = pion_mutex_new(10, 0);
    /* Held by another thread. Were it to wait, the scope would never end. */
    (void)pion_mutex_lock(mu);
    try_lock_on(try_lock_refused, 1, mu);
    pion_mutex_unlock(mu);
    /* The same where that thread has not yet said that it is the owner: only
     * the lock inside is held, which is the first member. */
#ifdef _WIN32
    AcquireSRWLockExclusive((SRWLOCK *)mu);
    try_lock_on(try_lock_refused, 1, mu);
    ReleaseSRWLockExclusive((SRWLOCK *)mu);
#else
    assert(pthread_mutex_lock((pthread_mutex_t *)mu) == 0);
    try_lock_on(try_lock_refused, 1, mu);
    assert(pthread_mutex_unlock((pthread_mutex_t *)mu) == 0);
#endif
    try_lock_on(try_lock_gets, 1, mu);
    try_lock_on(try_lock_counts, TRY_LOCK_THREADS, mu);
    const int64_t all = (int64_t)TRY_LOCK_THREADS * TRY_LOCK_ROUNDS;
    /* Two tasks of this thread, each with a tid of its own. */
    uint64_t one = pion_rc_new_tid(), two = pion_rc_new_tid();
    pion_rc_set_tid(one);
    try_lock_says(mu, 1, all);
    pion_rc_set_tid(two);
    try_lock_says(mu, 0, 0);
    pion_rc_set_tid(one);
    try_lock_says(mu, -1, 0);
    pion_mutex_unlock(mu);
    pion_rc_set_tid(two);
    try_lock_says(mu, 1, all);
    pion_mutex_unlock(mu);
    pion_rc_set_tid(0);
    pion_rc_dec(mu);
    printf("[PASS] mt_mutex_try_lock (another thread, %d threads x %d rounds, two tasks of one thread)\n",
        (int)TRY_LOCK_THREADS, (int)TRY_LOCK_ROUNDS);
}

static void test_mt_deep_freeze_and_tls_hotpaths(void) {
    /* 1. Build 300k-node list on main thread, send through Channel (triggers pion_rc_freeze),
     *    receive and destroy on worker thread (triggers pion_destroy worklist in MT). */
    void *ch = pion_chan_new(4, 1);
    void **head = NULL;
    for (int i = 0; i < PION_TEST_DEEP_N; i++) {
        void **node = (void **)pion_alloc_uninit(
            16, (uint16_t)(PION_TAG_STRUCT | PION_FLAG_DROP_MASK),
            (PionDropFn)(uintptr_t)1u);
        node[0] = head;
        node[1] = (void *)(uintptr_t)i;
        head = node;
    }
    void *sc = pion_scope_begin();
    pion_scope_spawn(sc, mt_deep_freeze_consumer, ch);
    assert(pion_chan_send(ch, (int64_t)(uintptr_t)head) == 1);
    pion_rc_dec(head);
    pion_scope_end(sc);
    pion_rc_dec(ch);

    /* 2. Multi-threaded pion_str_split + pion_arr_drop + slab recycling stress. */
    void *q = pion_chan_new(256, 1);
    void *wsc = pion_scope_begin();
    for (int w = 0; w < 4; w++) {
        pion_scope_spawn(wsc, mt_split_arr_worker, q);
    }
    pion_scope_end(wsc);
    pion_chan_close(q);
    int recv_cnt = 0;
    int64_t v = 0;
    while (pion_chan_recv(q, &v)) {
        void *parts = (void *)(uintptr_t)v;
        assert(pion_arr_len(parts) == 11);
        pion_rc_dec(parts);
        recv_cnt++;
    }
    assert(recv_cnt == 4 * 16);
    pion_rc_dec(q);

#ifndef _WIN32
    /* 3. Foreign (non-pion_scope_spawn) pthread touching frozen RC before any
     *    Pion allocation, then lazily initializing TLS tid/slab across tiers. */
    void *fstr = pion_str_from_cstr("foreign_thread_frozen", 21);
    pion_rc_freeze(fstr);
    pion_rc_inc(fstr);
    pthread_t fth;
    assert(pthread_create(&fth, NULL, foreign_c_thread_fn, fstr) == 0);
    assert(pthread_join(fth, NULL) == 0);
    assert(atomic_load_explicit(&test_clo_hdr(fstr)->shared_rc, memory_order_acquire) == 1u);
    pion_rc_dec(fstr);
#endif

    printf("[PASS] mt_deep_freeze_and_tls_hotpaths (%d-node chan + 4-thread split/drop + foreign pthread)\n",
           PION_TEST_DEEP_N);
}

static void test_w4_slab_raw_realloc_tiers(void) {
    /* Exercise unified pion_slab_raw_realloc across slab (<= 2 KiB), medium
     * (4 KiB..256 KiB), and large (> 256 KiB, direct realloc) for both Array
     * and StringBuilder, preserving exact contents and NUL termination. */
    void *sb = pion_strbuf_new(16);
    void *chunk = pion_str_from_cstr("0123456789abcdef", 16);
    const int sb_iters = 20000; /* 320,000 B > 256 KiB PION_MED_MAX_BYTES */
    for (int i = 0; i < sb_iters; i++) {
        pion_strbuf_push_str(sb, chunk);
    }
    void *out_s = pion_strbuf_to_str(sb);
    assert(pion_str_len(out_s) == (int64_t)sb_iters * 16);
    assert(memcmp(((PionString *)out_s)->data, "0123456789abcdef", 16) == 0);
    assert(memcmp(((PionString *)out_s)->data + (sb_iters - 1) * 16, "0123456789abcdef", 16) == 0);
    assert(((PionString *)out_s)->data[sb_iters * 16] == '\0');
    pion_rc_dec(out_s);
    pion_rc_dec(sb);
    pion_rc_dec(chunk);

    /* Array growing across 0 -> slab -> medium -> large (> 256 KiB = 32,768 i64s). */
    void *arr = pion_arr_new(0, 0);
    const int arr_n = 40000; /* 320,000 B > 256 KiB */
    for (int i = 0; i < arr_n; i++) {
        pion_arr_push(arr, (int64_t)i * 3 + 1);
    }
    assert(pion_arr_len(arr) == arr_n);
    assert(pion_arr_get(arr, 0) == 1);
    assert(pion_arr_get(arr, 1024) == 1024 * 3 + 1);
    assert(pion_arr_get(arr, arr_n - 1) == (int64_t)(arr_n - 1) * 3 + 1);
    pion_rc_dec(arr);

    /* Frozen StringBuilder & Array growing across tiers in MT mode. */
    pion_enter_mt();
    void *fsb = pion_strbuf_new(16);
    pion_rc_freeze(fsb);
    void *fc = pion_str_from_cstr("abcd", 4);
    for (int i = 0; i < 70000; i++) {
        pion_strbuf_push_str(fsb, fc);
    }
    assert(((PionStrBuf *)fsb)->len == 280000);
    assert(((PionStrBuf *)fsb)->data[280000] == '\0');
    pion_rc_dec(fsb);
    pion_rc_dec(fc);

    void *farr = pion_arr_new(0, 0);
    pion_rc_freeze(farr);
    for (int i = 0; i < arr_n; i++) {
        pion_arr_push(farr, (int64_t)i * 5 + 2);
    }
    assert(pion_arr_len(farr) == arr_n);
    assert(pion_arr_get(farr, 0) == 2);
    assert(pion_arr_get(farr, arr_n - 1) == (int64_t)(arr_n - 1) * 5 + 2);
    pion_rc_dec(farr);

    printf("[PASS] w4_slab_raw_realloc_tiers (StringBuilder + Array across slab/med/large, ST + frozen MT)\n");
}

typedef struct {
    void **root;
    void *arr;
    void *map;
    void *sb;
    void *prefrozen;
    void *k1;
    void *leak_arr;
    void *leak_map;
    void *leak_k;
    void *deep_root;
    void *deep_leaf;
    void **mut_a;
    void *mut_b;
    void **clo_root;
    void *clo_cap;
} StDeferredMtArg;

static StDeferredMtArg g_st_deferred_arg;
static void *g_st_deferred_s_arr = NULL;
static void *g_st_deferred_s_map = NULL;
static void *g_st_deferred_new_slot = NULL;
static _Atomic int g_st_deferred_drops = 0;

static void st_deferred_cnt_drop(void *o) {
    (void)o;
    atomic_fetch_add_explicit(&g_st_deferred_drops, 1, memory_order_relaxed);
}
static const PionTypeOps g_st_deferred_cnt_ops = { st_deferred_cnt_drop, NULL };

static void st_deferred_clo_drop(void *o) {
    void **slots = (void **)o;
    if (slots[2]) pion_rc_dec(slots[2]);
}
static void st_deferred_clo_freeze(void *o) {
    void **slots = (void **)o;
    if (slots[2]) pion_rc_freeze(slots[2]);
}

static void st_deferred_mt_worker(void *arg) {
    (void)arg;
    StDeferredMtArg *a = &g_st_deferred_arg;
    /* All ST deferred roots must be FROZEN | IMMORTAL with DEFERRED_IMM cleared,
     * while ST-populated children must be FROZEN (NOT IMMORTAL) so they stay reclaimable. */
    assert(test_clo_hdr(a->root)->owner_tid == 0u);
    assert((test_clo_hdr(a->root)->flags & (PION_FLAG_FROZEN | PION_FLAG_IMMORTAL)) ==
           (PION_FLAG_FROZEN | PION_FLAG_IMMORTAL));
    assert((test_clo_hdr(a->root)->flags & PION_FLAG_DEFERRED_IMM) == 0u);
    assert(test_clo_hdr(a->arr)->owner_tid == 0u);
    assert((test_clo_hdr(a->arr)->flags & PION_FLAG_FROZEN) != 0u);
    assert((test_clo_hdr(a->arr)->flags & PION_FLAG_IMMORTAL) == 0u);
    assert(test_clo_hdr(a->map)->owner_tid == 0u);
    assert((test_clo_hdr(a->map)->flags & PION_FLAG_FROZEN) != 0u);
    assert((test_clo_hdr(a->map)->flags & PION_FLAG_IMMORTAL) == 0u);
    assert(test_clo_hdr(a->sb)->owner_tid == 0u);
    assert((test_clo_hdr(a->sb)->flags & PION_FLAG_IMMORTAL) != 0u);
    assert(test_clo_hdr(a->prefrozen)->owner_tid == 0u);
    assert((test_clo_hdr(a->prefrozen)->flags & (PION_FLAG_FROZEN | PION_FLAG_IMMORTAL)) ==
           (PION_FLAG_FROZEN | PION_FLAG_IMMORTAL));
    assert((test_clo_hdr(a->prefrozen)->flags & PION_FLAG_DEFERRED_IMM) == 0u);

    /* Deep 60k-level chain, mutually-referencing roots, and ST closure root. */
    assert(test_clo_hdr(a->deep_root)->owner_tid == 0u);
    assert((test_clo_hdr(a->deep_root)->flags & (PION_FLAG_FROZEN | PION_FLAG_IMMORTAL)) ==
           (PION_FLAG_FROZEN | PION_FLAG_IMMORTAL));
    assert((test_clo_hdr(a->deep_root)->flags & PION_FLAG_DEFERRED_IMM) == 0u);
    assert(test_clo_hdr(a->deep_leaf)->owner_tid == 0u);
    assert((test_clo_hdr(a->deep_leaf)->flags & PION_FLAG_FROZEN) != 0u);
    assert((test_clo_hdr(a->deep_leaf)->flags & PION_FLAG_IMMORTAL) == 0u);
    assert(test_clo_hdr(a->mut_a)->owner_tid == 0u);
    assert((test_clo_hdr(a->mut_a)->flags & (PION_FLAG_FROZEN | PION_FLAG_IMMORTAL)) ==
           (PION_FLAG_FROZEN | PION_FLAG_IMMORTAL));
    assert((test_clo_hdr(a->mut_a)->flags & PION_FLAG_DEFERRED_IMM) == 0u);
    assert(test_clo_hdr(a->mut_b)->owner_tid == 0u);
    assert((test_clo_hdr(a->mut_b)->flags & (PION_FLAG_FROZEN | PION_FLAG_IMMORTAL)) ==
           (PION_FLAG_FROZEN | PION_FLAG_IMMORTAL));
    assert((test_clo_hdr(a->mut_b)->flags & PION_FLAG_DEFERRED_IMM) == 0u);
    assert(test_clo_hdr(a->clo_root)->owner_tid == 0u);
    assert((test_clo_hdr(a->clo_root)->flags & (PION_FLAG_FROZEN | PION_FLAG_IMMORTAL)) ==
           (PION_FLAG_FROZEN | PION_FLAG_IMMORTAL));
    assert((test_clo_hdr(a->clo_root)->flags & PION_FLAG_DEFERRED_IMM) == 0u);
    assert(test_clo_hdr(a->clo_cap)->owner_tid == 0u);
    assert((test_clo_hdr(a->clo_cap)->flags & PION_FLAG_FROZEN) != 0u);
    assert((test_clo_hdr(a->clo_cap)->flags & PION_FLAG_IMMORTAL) == 0u);

    void *s_arr = (void *)(uintptr_t)pion_arr_get(a->arr, 0);
    assert(test_clo_hdr(s_arr)->owner_tid == 0u);
    assert((test_clo_hdr(s_arr)->flags & PION_FLAG_FROZEN) != 0u);
    assert((test_clo_hdr(s_arr)->flags & PION_FLAG_IMMORTAL) == 0u);
    int64_t mv = 0;
    assert(pion_map_try_get(a->map, a->k1, &mv) == 1);
    void *s_map = (void *)(uintptr_t)mv;
    assert(test_clo_hdr(s_map)->owner_tid == 0u);
    assert((test_clo_hdr(s_map)->flags & PION_FLAG_FROZEN) != 0u);
    assert((test_clo_hdr(s_map)->flags & PION_FLAG_IMMORTAL) == 0u);
    void *s_slot = a->root[2];
    assert(test_clo_hdr(s_slot)->owner_tid == 0u);
    assert((test_clo_hdr(s_slot)->flags & PION_FLAG_FROZEN) != 0u);
    assert((test_clo_hdr(s_slot)->flags & PION_FLAG_IMMORTAL) == 0u);

    for (int i = 0; i < 2000; i++) {
        pion_rc_inc(s_arr);
        pion_rc_inc(s_map);
        pion_rc_inc(s_slot);
        pion_rc_inc(a->clo_cap);
        pion_rc_dec(a->clo_cap);
        pion_rc_dec(s_slot);
        pion_rc_dec(s_map);
        pion_rc_dec(s_arr);
    }
}

static void test_st_deferred_immortal_setup(void) {
    assert(pion_mt_flag == 0u);
    atomic_store_explicit(&g_st_deferred_drops, 0, memory_order_relaxed);

    /* 1. Mutable global-like DROP_MASK struct holding Array, Map, and a String slot. */
    void *arr = pion_arr_new(4, 1);
    void *map = pion_map_new(1);
    void *init_slot = pion_str_from_cstr("init_slot", 9);
    void **root = (void **)pion_alloc_uninit(
        24, (uint16_t)(PION_TAG_STRUCT | PION_FLAG_DROP_MASK), (PionDropFn)(uintptr_t)7u);
    root[0] = arr;
    root[1] = map;
    root[2] = init_slot;

    pion_rc_immortalize(root);
    /* Idempotent second call in ST mode must not corrupt flags or duplicate root. */
    pion_rc_immortalize(root);
    assert(test_clo_hdr(root)->owner_tid == 1u);
    assert(test_clo_hdr(root)->local_rc == 0x40000000u);
    assert((test_clo_hdr(root)->flags & PION_FLAG_DEFERRED_IMM) != 0u);
    assert((test_clo_hdr(root)->flags & (PION_FLAG_FROZEN | PION_FLAG_IMMORTAL)) == 0u);
    /* Children stay thread-owned (no ST freeze contagion). */
    assert(test_clo_hdr(arr)->owner_tid == 1u);
    assert(test_clo_hdr(map)->owner_tid == 1u);
    assert(test_clo_hdr(init_slot)->owner_tid == 1u);

    /* 2. Storing new objects into the ST deferred-immortal root must NOT freeze them. */
    void *s_arr = pion_str_from_cstr("st_arr_elem", 11);
    pion_arr_push(arr, (int64_t)(uintptr_t)s_arr);
    pion_rc_dec(s_arr);
    assert(test_clo_hdr(s_arr)->owner_tid == 1u);
    assert((test_clo_hdr(s_arr)->flags & PION_FLAG_FROZEN) == 0u);

    void *k1 = pion_str_from_cstr("k1", 2);
    void *s_map = pion_str_from_cstr("st_map_val", 10);
    pion_map_set(map, k1, (int64_t)(uintptr_t)s_map);
    pion_rc_dec(s_map);
    assert(test_clo_hdr(k1)->owner_tid == 1u);
    assert(test_clo_hdr(s_map)->owner_tid == 1u);

    void *new_slot = pion_str_from_cstr("new_slot", 8);
    root[2] = new_slot;
    pion_rc_dec(init_slot);
    assert(test_clo_hdr(new_slot)->owner_tid == 1u);

    /* 3. ST deferred-immortal StringBuilder: take_bytes must still copy, never steal. */
    void *sb = pion_strbuf_new(256);
    pion_strbuf_push_str(sb, k1);
    pion_rc_immortalize(sb);
    assert(test_clo_hdr(sb)->owner_tid == 1u);
    char *sb_orig_buf = ((PionStrBuf *)sb)->data;
    void *tk = pion_strbuf_take_bytes(sb);
    assert(pion_bytes_len(tk) == 2);
    assert(((PionBytes *)tk)->data != (uint8_t *)sb_orig_buf);
    assert(((PionStrBuf *)sb)->len == 0);
    pion_rc_dec(tk);

    /* 4. Explicit pion_rc_freeze on a deferred root in ST mode clears DEFERRED_IMM
     *    and freezes immediately; pion_enter_mt() later upgrades it to IMMORTAL. */
    void *prefrozen = pion_str_from_cstr("prefrozen", 9);
    pion_rc_immortalize(prefrozen);
    assert((test_clo_hdr(prefrozen)->flags & PION_FLAG_DEFERRED_IMM) != 0u);
    pion_rc_freeze(prefrozen);
    assert(test_clo_hdr(prefrozen)->owner_tid == 0u);
    assert((test_clo_hdr(prefrozen)->flags & PION_FLAG_FROZEN) != 0u);
    assert((test_clo_hdr(prefrozen)->flags & PION_FLAG_DEFERRED_IMM) == 0u);
    assert((test_clo_hdr(prefrozen)->flags & PION_FLAG_IMMORTAL) == 0u);

    /* 5. Reclaimability regression: objects stored into deferred global Array/Map
     *    during ST must NOT become IMMORTAL at pion_enter_mt() and must drop on removal. */
    void *leak_arr = pion_arr_new(4, 1);
    pion_rc_immortalize(leak_arr);
    void *leak_map = pion_map_new(1);
    pion_rc_immortalize(leak_map);
    for (int i = 0; i < 1000; i++) {
        void *n = pion_alloc(16, (uint16_t)(PION_TAG_STRUCT | PION_FLAG_DROP_OPS),
                             (PionDropFn)(const void *)&g_st_deferred_cnt_ops);
        pion_arr_push(leak_arr, (int64_t)(uintptr_t)n);
        pion_rc_dec(n);
    }
    void *leak_k = pion_str_from_cstr("leak_k", 6);
    void *leak_v = pion_alloc(16, (uint16_t)(PION_TAG_STRUCT | PION_FLAG_DROP_OPS),
                              (PionDropFn)(const void *)&g_st_deferred_cnt_ops);
    pion_map_set(leak_map, leak_k, (int64_t)(uintptr_t)leak_v);
    pion_rc_dec(leak_v);

    /* 6. Deep 60k-level nested Array deferred root + mutually-referencing roots A <-> B
     *    + ST deferred legacy CLO_FREEZE closure root -> all materialized at pion_enter_mt(). */
    void *deep_cur = NULL;
    void *deep_leaf = NULL;
    for (int i = 0; i < 60000; i++) {
        void *a = pion_arr_new(1, 1);
        if (deep_cur) {
            pion_arr_push(a, (int64_t)(uintptr_t)deep_cur);
            pion_rc_dec(deep_cur);
        } else {
            deep_leaf = a;
        }
        deep_cur = a;
    }
    pion_rc_immortalize(deep_cur);

    void *mut_b = pion_arr_new(1, 1);
    void **mut_a = (void **)pion_alloc(
        16, (uint16_t)(PION_TAG_STRUCT | PION_FLAG_DROP_MASK), (PionDropFn)(uintptr_t)1u);
    pion_rc_inc(mut_b);
    mut_a[0] = mut_b;
    pion_arr_push(mut_b, (int64_t)(uintptr_t)mut_a);
    pion_rc_immortalize(mut_a);
    pion_rc_immortalize(mut_b);

    void *clo_cap = pion_str_from_cstr("st_clo_cap", 10);
    void **clo_root = (void **)pion_alloc(24, PION_TAG_CLOSURE, st_deferred_clo_drop);
    test_clo_hdr(clo_root)->flags |= PION_FLAG_CLO_FREEZE;
    clo_root[0] = NULL;
    clo_root[1] = (void *)(uintptr_t)st_deferred_clo_freeze;
    clo_root[2] = clo_cap;
    pion_rc_immortalize(clo_root);
    assert(test_clo_hdr(clo_cap)->owner_tid == 1u);

    g_st_deferred_arg.root = root;
    g_st_deferred_arg.arr = arr;
    g_st_deferred_arg.map = map;
    g_st_deferred_arg.sb = sb;
    g_st_deferred_arg.prefrozen = prefrozen;
    g_st_deferred_arg.k1 = k1;
    g_st_deferred_arg.leak_arr = leak_arr;
    g_st_deferred_arg.leak_map = leak_map;
    g_st_deferred_arg.leak_k = leak_k;
    g_st_deferred_arg.deep_root = deep_cur;
    g_st_deferred_arg.deep_leaf = deep_leaf;
    g_st_deferred_arg.mut_a = mut_a;
    g_st_deferred_arg.mut_b = mut_b;
    g_st_deferred_arg.clo_root = clo_root;
    g_st_deferred_arg.clo_cap = clo_cap;
    g_st_deferred_s_arr = s_arr;
    g_st_deferred_s_map = s_map;
    g_st_deferred_new_slot = new_slot;
}

static void test_st_deferred_immortal_verify_mt(void) {
    /* 7. After pion_enter_mt(), all deferred roots and their ST-populated subgraphs
     *    must already be frozen before spawning any worker thread; redundant
     *    pion_enter_mt() calls must be atomic no-ops. */
    assert(pion_mt_flag == 1u);
    pion_enter_mt();
    void *sc = pion_scope_begin();
    pion_scope_spawn(sc, st_deferred_mt_worker, NULL);
    for (int i = 0; i < 2000; i++) {
        pion_rc_inc(g_st_deferred_s_arr);
        pion_rc_inc(g_st_deferred_s_map);
        pion_rc_inc(g_st_deferred_new_slot);
        pion_rc_inc(g_st_deferred_arg.clo_cap);
        pion_rc_dec(g_st_deferred_arg.clo_cap);
        pion_rc_dec(g_st_deferred_new_slot);
        pion_rc_dec(g_st_deferred_s_map);
        pion_rc_dec(g_st_deferred_s_arr);
    }
    pion_scope_end(sc);

    /* 8. Verify ST-populated entries in deferred global Array/Map are reclaimed on removal. */
    for (int i = 0; i < 1000; i++) {
        int64_t x = pion_arr_pop(g_st_deferred_arg.leak_arr);
        pion_rc_dec((void *)(uintptr_t)x);
    }
    pion_map_remove(g_st_deferred_arg.leak_map, g_st_deferred_arg.leak_k);
    assert(atomic_load_explicit(&g_st_deferred_drops, memory_order_relaxed) == 1001);

    /* Tear down test-only immortal roots cleanly for LSan/ASan hygiene (children
     * are already non-immortal and drop naturally when their roots are released). */
    pion_rc_dec(g_st_deferred_arg.k1);
    pion_rc_dec(g_st_deferred_arg.leak_k);
    /* Break mut_a <-> mut_b cycle before tearing down both roots. */
    pion_arr_clear(g_st_deferred_arg.mut_b);
    g_st_deferred_arg.mut_a[0] = NULL;
    void *imm_objs[9] = {
        g_st_deferred_arg.root,
        g_st_deferred_arg.sb,
        g_st_deferred_arg.prefrozen,
        g_st_deferred_arg.leak_arr,
        g_st_deferred_arg.leak_map,
        g_st_deferred_arg.deep_root,
        g_st_deferred_arg.mut_a,
        g_st_deferred_arg.mut_b,
        g_st_deferred_arg.clo_root,
    };
    for (int i = 0; i < 9; i++) {
        PionHeader *h = test_clo_hdr(imm_objs[i]);
        h->flags &= (uint16_t)~PION_FLAG_IMMORTAL;
        atomic_store_explicit(&h->shared_rc, 1u, memory_order_relaxed);
    }
    for (int i = 0; i < 9; i++) {
        pion_rc_dec(imm_objs[i]);
    }

    printf("[PASS] st_deferred_immortal_to_mt (ST zero-freeze contagion + reclaimable MT handoff + 60k deep/cycle/closure)\n");
}

static void test_fs_tristate_strict(int argc, char **argv) {
    void *w = pion_world_init(argc, argv);
    char dir[440], sub[500], fpath[500], epath[500], bpath[500], notdir[540], miss[500], missp[540];
    snprintf(dir, sizeof(dir), "%s/pion_fs_tri_%d", pion_test_tmpdir(), pion_test_getpid());
    snprintf(sub, sizeof(sub), "%s/sub", dir);
    snprintf(fpath, sizeof(fpath), "%s/data.txt", dir);
    snprintf(epath, sizeof(epath), "%s/empty.txt", dir);
    snprintf(bpath, sizeof(bpath), "%s/bin.dat", dir);
    snprintf(notdir, sizeof(notdir), "%s/child", fpath);
    snprintf(miss, sizeof(miss), "%s/missing.txt", dir);
    snprintf(missp, sizeof(missp), "%s/no_parent/missing.txt", dir);

    void *s_dir = pion_str_from_cstr(dir, -1);
    void *s_sub = pion_str_from_cstr(sub, -1);
    void *s_f = pion_str_from_cstr(fpath, -1);
    void *s_e = pion_str_from_cstr(epath, -1);
    void *s_b = pion_str_from_cstr(bpath, -1);
    void *s_notdir = pion_str_from_cstr(notdir, -1);
    void *s_miss = pion_str_from_cstr(miss, -1);
    void *s_missp = pion_str_from_cstr(missp, -1);
    assert(pion_world_fs_mkdir_p(w, s_sub) == 1);

    void *body = pion_str_from_cstr("tri-state-payload", -1);
    assert(pion_world_fs_write(w, s_f, body) == 1);
    void *empty_body = pion_str_from_cstr("", 0);
    assert(pion_world_fs_write(w, s_e, empty_body) == 1);
    char bin_raw[5] = { 0, 'P', 'i', (char)0xff, 0 };
    void *bin_obj = pion_bytes_from_ptr(bin_raw, 5);
    assert(pion_world_fs_write_bytes(w, s_b, bin_obj) == 1);

    int32_t st = -99;
    void *r = pion_world_fs_read_strict(w, s_f, 0, &st);
    assert(st == 1 && r != NULL && pion_str_len(r) == 17 && memcmp(((PionString *)r)->data, "tri-state-payload", 17) == 0);
    pion_rc_dec(r);

    r = pion_world_fs_read_strict(w, s_b, 1, &st);
    assert(st == 1 && r != NULL && pion_bytes_len(r) == 5 && memcmp(((PionBytes *)r)->data, bin_raw, 5) == 0);
    pion_rc_dec(r);

    r = pion_world_fs_read_strict(w, s_e, 0, &st);
    assert(st == 1 && r != NULL && pion_str_len(r) == 0);
    pion_rc_dec(r);
    r = pion_world_fs_read_strict(w, s_e, 1, &st);
    assert(st == 1 && r != NULL && pion_bytes_len(r) == 0);
    pion_rc_dec(r);

    /* Strict ENOENT: missing leaf and missing parent -> status == 0, NULL */
    r = pion_world_fs_read_strict(w, s_miss, 0, &st);
    assert(st == 0 && r == NULL);
    r = pion_world_fs_read_strict(w, s_missp, 1, &st);
    assert(st == 0 && r == NULL);

    /* Real errors: directory, ENOTDIR (file-as-parent), embedded NUL -> status == -1, non-empty error string */
    r = pion_world_fs_read_strict(w, s_sub, 0, &st);
    assert(st == -1 && r != NULL && pion_str_len(r) > 0);
    pion_rc_dec(r);
    r = pion_world_fs_read_strict(w, s_notdir, 0, &st);
    assert(st == -1 && r != NULL && pion_str_len(r) > 0);
    pion_rc_dec(r);

    char nul_raw[540];
    size_t flen = strlen(fpath);
    memcpy(nul_raw, fpath, flen);
    nul_raw[flen] = '\0';
    memcpy(nul_raw + flen + 1, "tail", 4);
    void *s_nul = pion_str_from_cstr(nul_raw, (int64_t)(flen + 5));
    r = pion_world_fs_read_strict(w, s_nul, 0, &st);
    assert(st == -1 && r != NULL && pion_str_len(r) > 0);
    pion_rc_dec(r);

#ifdef _WIN32
    /* Windows non-disk character device (`NUL`) must fail strict regular-file check. */
    void *s_win_nul = pion_str_from_cstr("NUL", 3);
    r = pion_world_fs_read_strict(w, s_win_nul, 0, &st);
    assert(st == -1 && r != NULL && pion_str_len(r) > 0);
    pion_rc_dec(r);
    pion_rc_dec(s_win_nul);

    /* Windows FILE_SHARE_DELETE interop (ST, keeps pion_mt_flag == 0):
     * hold a shared handle across read/read_strict/read_bytes/write/append,
     * verify empty-truncate and empty-append semantics, and dir write/append -> 0. */
    {
        char hold_p[500], app_empty_p[500];
        wchar_t w_hold[512];
        snprintf(hold_p, sizeof(hold_p), "%s/share_hold.txt", dir);
        snprintf(app_empty_p, sizeof(app_empty_p), "%s/append_empty.txt", dir);
        assert(MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, hold_p, -1, w_hold, 512) > 0);
        void *s_hold = pion_str_from_cstr(hold_p, -1);
        void *s_app_empty = pion_str_from_cstr(app_empty_p, -1);
        void *init_val = pion_str_from_cstr("initial-hold-data", 17);
        void *tail_val = pion_str_from_cstr("-tail", 5);
        void *joined_val = pion_str_from_cstr("initial-hold-data-tail", 22);
        void *rewr_val = pion_str_from_cstr("rewritten", 9);

        assert(pion_world_fs_write(w, s_hold, init_val) == 1);
        HANDLE h_hold = CreateFileW(w_hold, GENERIC_READ,
                                    FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                                    NULL, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
        assert(h_hold != INVALID_HANDLE_VALUE);

        int32_t rok = 0;
        r = pion_world_fs_read(w, s_hold, &rok);
        assert(rok == 1 && r != NULL && pion_str_eq(r, init_val) == 1);
        pion_rc_dec(r);
        r = pion_world_fs_read_strict(w, s_hold, 0, &st);
        assert(st == 1 && r != NULL && pion_str_eq(r, init_val) == 1);
        pion_rc_dec(r);
        r = pion_world_fs_read_bytes(w, s_hold, &rok);
        assert(rok == 1 && r != NULL && pion_bytes_len(r) == 17 &&
               memcmp(((PionBytes *)r)->data, "initial-hold-data", 17) == 0);
        pion_rc_dec(r);

        assert(pion_world_fs_append(w, s_hold, empty_body) == 1);
        r = pion_world_fs_read_strict(w, s_hold, 0, &st);
        assert(st == 1 && r != NULL && pion_str_eq(r, init_val) == 1);
        pion_rc_dec(r);

        assert(pion_world_fs_append(w, s_hold, tail_val) == 1);
        r = pion_world_fs_read_strict(w, s_hold, 0, &st);
        assert(st == 1 && r != NULL && pion_str_eq(r, joined_val) == 1);
        pion_rc_dec(r);

        assert(pion_world_fs_write(w, s_hold, empty_body) == 1);
        r = pion_world_fs_read_strict(w, s_hold, 0, &st);
        assert(st == 1 && r != NULL && pion_str_len(r) == 0);
        pion_rc_dec(r);

        assert(pion_world_fs_write(w, s_hold, rewr_val) == 1);
        assert(pion_world_fs_append(w, s_hold, empty_body) == 1);
        r = pion_world_fs_read_strict(w, s_hold, 0, &st);
        assert(st == 1 && r != NULL && pion_str_eq(r, rewr_val) == 1);
        pion_rc_dec(r);

        /* POSIX rename-over-open: while h_hold remains open with FILE_SHARE_DELETE,
         * atomic replace must succeed immediately; h_hold still reads old bytes while
         * reopening the path sees the replacement. */
        void *atom_val = pion_str_from_cstr("atomic-over-open", 16);
        void *atom_bytes = pion_bytes_from_ptr("atomic-over-open", 16);
        assert(pion_fs_write_atomic_bytes(s_hold, atom_bytes) == 1);
        assert(SetFilePointer(h_hold, 0, NULL, FILE_BEGIN) == 0);
        char old_buf[32];
        DWORD old_got = 0;
        assert(ReadFile(h_hold, old_buf, sizeof(old_buf), &old_got, NULL));
        assert(old_got == 9 && memcmp(old_buf, "rewritten", 9) == 0);
        r = pion_world_fs_read_strict(w, s_hold, 0, &st);
        assert(st == 1 && r != NULL && pion_str_eq(r, atom_val) == 1);
        pion_rc_dec(r);
        pion_rc_dec(atom_bytes);
        pion_rc_dec(atom_val);

        assert(CloseHandle(h_hold));

        assert(pion_world_fs_write(w, s_sub, init_val) == 0);
        assert(pion_world_fs_append(w, s_sub, init_val) == 0);
        assert(pion_world_fs_append(w, s_app_empty, empty_body) == 1);
        r = pion_world_fs_read_strict(w, s_app_empty, 0, &st);
        assert(st == 1 && r != NULL && pion_str_len(r) == 0);
        pion_rc_dec(r);

        assert(pion_world_fs_remove_strict(w, s_hold, &st) == NULL && st == 1);
        assert(pion_world_fs_remove_strict(w, s_app_empty, &st) == NULL && st == 1);
        pion_rc_dec(rewr_val);
        pion_rc_dec(joined_val);
        pion_rc_dec(tail_val);
        pion_rc_dec(init_val);
        pion_rc_dec(s_app_empty);
        pion_rc_dec(s_hold);
    }
#else
    /* POSIX writerless FIFO must fail immediately (O_NONBLOCK + !S_ISREG), never hang. */
    char fifo_p[500], link_p[500], dlink_p[500];
    snprintf(fifo_p, sizeof(fifo_p), "%s/pipe.fifo", dir);
    snprintf(link_p, sizeof(link_p), "%s/link.txt", dir);
    snprintf(dlink_p, sizeof(dlink_p), "%s/dangling.txt", dir);
    assert(mkfifo(fifo_p, 0600) == 0);
    void *s_fifo = pion_str_from_cstr(fifo_p, -1);
    r = pion_world_fs_read_strict(w, s_fifo, 0, &st);
    assert(st == -1 && r != NULL && pion_str_len(r) > 0);
    pion_rc_dec(r);
    assert(pion_world_fs_remove_strict(w, s_fifo, &st) == NULL && st == 1);
    pion_rc_dec(s_fifo);

    assert(symlink(fpath, link_p) == 0);
    assert(symlink(miss, dlink_p) == 0);
    void *s_link = pion_str_from_cstr(link_p, -1);
    void *s_dlink = pion_str_from_cstr(dlink_p, -1);
    r = pion_world_fs_read_strict(w, s_link, 0, &st);
    assert(st == 1 && r != NULL && pion_str_len(r) == 17);
    pion_rc_dec(r);
    r = pion_world_fs_read_strict(w, s_dlink, 0, &st);
    assert(st == 0 && r == NULL);
    assert(pion_world_fs_remove_strict(w, s_link, &st) == NULL && st == 1);
    assert(pion_world_fs_remove_strict(w, s_dlink, &st) == NULL && st == 1);
    pion_rc_dec(s_link);
    pion_rc_dec(s_dlink);
#endif

    /* pion_world_fs_remove_strict: 1 once, 0 on repeat/ENOENT, -1 on dir/ENOTDIR/NUL */
    r = pion_world_fs_remove_strict(w, s_e, &st);
    assert(st == 1 && r == NULL);
    r = pion_world_fs_remove_strict(w, s_e, &st);
    assert(st == 0 && r == NULL);
    r = pion_world_fs_remove_strict(w, s_missp, &st);
    assert(st == 0 && r == NULL);
    r = pion_world_fs_remove_strict(w, s_sub, &st);
    assert(st == -1 && r != NULL && pion_str_len(r) > 0);
    pion_rc_dec(r);
    r = pion_world_fs_remove_strict(w, s_notdir, &st);
    assert(st == -1 && r != NULL && pion_str_len(r) > 0);
    pion_rc_dec(r);
    r = pion_world_fs_remove_strict(w, s_nul, &st);
    assert(st == -1 && r != NULL && pion_str_len(r) > 0);
    pion_rc_dec(r);

    assert(pion_world_fs_remove_strict(w, s_f, &st) == NULL && st == 1);
    assert(pion_world_fs_remove_strict(w, s_b, &st) == NULL && st == 1);
    assert(pion_fs_rmdir(sub) == 0);
    assert(pion_fs_rmdir(dir) == 0);

    pion_rc_dec(s_nul);
    pion_rc_dec(bin_obj);
    pion_rc_dec(empty_body);
    pion_rc_dec(body);
    pion_rc_dec(s_missp);
    pion_rc_dec(s_miss);
    pion_rc_dec(s_notdir);
    pion_rc_dec(s_b);
    pion_rc_dec(s_e);
    pion_rc_dec(s_f);
    pion_rc_dec(s_sub);
    pion_rc_dec(s_dir);
    pion_rc_dec(w);
    printf("[PASS] fs_tristate_strict (read/read_bytes/remove 1/0/-1, empty, ENOTDIR, dir, NUL, POSIX FIFO/symlink)\n");
}

#ifdef _WIN32
typedef struct {
    const char *path;
    _Atomic int started;
    _Atomic int stop;
    _Atomic int64_t reads;
    _Atomic int bad;
    int bad_mode;
    int bad_status;
    int64_t bad_len;
} WinShareRaceCtx;

static void win_share_fill_payload(char buf[4096], int gen) {
    char hdr[8];
    int hn = snprintf(hdr, sizeof(hdr), "P%04d:", gen);
    assert(hn == 6);
    memcpy(buf, hdr, 6);
    memset(buf + 6, (int)('a' + (gen % 26)), 4096 - 6);
}

static int win_share_payload_valid(const char *data, int64_t len) {
    if (len != 4096 || !data || data[0] != 'P' || data[5] != ':') return 0;
    int gen = 0;
    for (int i = 1; i <= 4; i++) {
        if (data[i] < '0' || data[i] > '9') return 0;
        gen = gen * 10 + (data[i] - '0');
    }
    char fill = (char)('a' + (gen % 26));
    for (int64_t i = 6; i < len; i++) {
        if (data[i] != fill) return 0;
    }
    return 1;
}

static DWORD WINAPI win_share_reader_thread(LPVOID arg) {
    WinShareRaceCtx *ctx = (WinShareRaceCtx *)arg;
    void *s_path = pion_str_from_cstr(ctx->path, -1);
    atomic_store_explicit(&ctx->started, 1, memory_order_release);
    int64_t iter = 0;
    while (!atomic_load_explicit(&ctx->stop, memory_order_acquire)) {
        int mode = (int)(iter & 3);
        int32_t st = -99;
        void *r = NULL;
        int valid = 0;
        int64_t rlen = -1;
        if (mode == 0) {
            r = pion_world_fs_read(NULL, s_path, &st);
            if (st == 1 && r) {
                rlen = pion_str_len(r);
                valid = win_share_payload_valid(((PionString *)r)->data, rlen);
            }
        } else if (mode == 1) {
            r = pion_world_fs_read_strict(NULL, s_path, 0, &st);
            if (st == 1 && r) {
                rlen = pion_str_len(r);
                valid = win_share_payload_valid(((PionString *)r)->data, rlen);
            }
        } else if (mode == 2) {
            r = pion_world_fs_read_strict(NULL, s_path, 1, &st);
            if (st == 1 && r) {
                rlen = pion_bytes_len(r);
                valid = win_share_payload_valid((const char *)((PionBytes *)r)->data, rlen);
            }
        } else {
            r = pion_world_fs_read_bytes(NULL, s_path, &st);
            if (st == 1 && r) {
                rlen = pion_bytes_len(r);
                valid = win_share_payload_valid((const char *)((PionBytes *)r)->data, rlen);
            }
        }
        if (!valid && atomic_fetch_add_explicit(&ctx->bad, 1, memory_order_relaxed) == 0) {
            ctx->bad_mode = mode;
            ctx->bad_status = (int)st;
            ctx->bad_len = rlen;
        }
        if (r) pion_rc_dec(r);
        atomic_fetch_add_explicit(&ctx->reads, 1, memory_order_relaxed);
        iter++;
    }
    pion_rc_dec(s_path);
    return 0;
}

static void test_win_mt_file_share_delete(int argc, char **argv) {
    void *w = pion_world_init(argc, argv);
    char dir[440], race[500];
    snprintf(dir, sizeof(dir), "%s/pion_win_share_%d", pion_test_tmpdir(), pion_test_getpid());
    snprintf(race, sizeof(race), "%s/share_race.txt", dir);
    void *s_dir = pion_str_from_cstr(dir, -1);
    void *s_race = pion_str_from_cstr(race, -1);
    assert(pion_world_fs_mkdir_p(w, s_dir) == 1);

    char payload[4096];
    win_share_fill_payload(payload, 0);
    void *b0 = pion_bytes_from_ptr(payload, (int64_t)sizeof(payload));
    assert(pion_fs_write_atomic_bytes(s_race, b0) == 1);
    pion_rc_dec(b0);

    WinShareRaceCtx ctx;
    memset(&ctx, 0, sizeof(ctx));
    ctx.path = race;
    HANDLE th = CreateThread(NULL, 0, win_share_reader_thread, &ctx, 0, NULL);
    assert(th != NULL);
    while (!atomic_load_explicit(&ctx.started, memory_order_acquire)) {
        SwitchToThread();
    }

    for (int gen = 1; gen <= 200; gen++) {
        win_share_fill_payload(payload, gen);
        void *bg = pion_bytes_from_ptr(payload, (int64_t)sizeof(payload));
        int32_t ok = pion_fs_write_atomic_bytes(s_race, bg);
        pion_rc_dec(bg);
        if (ok != 1) {
            fprintf(stderr, "FAIL win_mt_file_share_delete: atomic write failed at gen=%d\n", gen);
        }
        assert(ok == 1);
    }

    atomic_store_explicit(&ctx.stop, 1, memory_order_release);
    assert(WaitForSingleObject(th, INFINITE) == WAIT_OBJECT_0);
    CloseHandle(th);

    int bad = atomic_load_explicit(&ctx.bad, memory_order_relaxed);
    int64_t reads = atomic_load_explicit(&ctx.reads, memory_order_relaxed);
    if (bad != 0) {
        fprintf(stderr, "FAIL win_mt_file_share_delete: bad=%d reads=%" PRId64 " mode=%d status=%d len=%" PRId64 "\n",
                bad, reads, ctx.bad_mode, ctx.bad_status, ctx.bad_len);
    }
    assert(bad == 0 && reads > 0);

    int32_t st = -99;
    void *final_r = pion_world_fs_read_strict(w, s_race, 1, &st);
    assert(st == 1 && final_r != NULL && pion_bytes_len(final_r) == 4096 &&
           memcmp(((PionBytes *)final_r)->data, payload, 4096) == 0);
    pion_rc_dec(final_r);

    assert(pion_world_fs_remove_strict(w, s_race, &st) == NULL && st == 1);
    assert(pion_fs_rmdir(dir) == 0);
    pion_rc_dec(s_race);
    pion_rc_dec(s_dir);
    pion_rc_dec(w);
    printf("[PASS] win_mt_file_share_delete (200 atomic replaces vs %" PRId64 " concurrent reads)\n", reads);
}
#endif

typedef struct {
    void *left;
    void *right;
} FpfPairNode;

static int g_fpf_drops = 0;

static void fpf_pair_drop(void *obj) {
    FpfPairNode *n = (FpfPairNode *)obj;
    g_fpf_drops++;
    if (n->left) pion_rc_dec(n->left);
    if (n->right) pion_rc_dec(n->right);
}

static void test_st_slab_parent_first_reuse(void) {
    /* Verify single-threaded slab objects return their slot to the LIFO
     * freelist before recursively dropping children (so children are pushed
     * on top of parent, matching post-order struct allocation), and verify
     * depth >= 64 worklist deferral still drains cleanly without UAF/double-free. */
    g_fpf_drops = 0;
    FpfPairNode *left = (FpfPairNode *)pion_alloc_uninit((uint32_t)sizeof(FpfPairNode), PION_TAG_STRUCT, fpf_pair_drop);
    FpfPairNode *right = (FpfPairNode *)pion_alloc_uninit((uint32_t)sizeof(FpfPairNode), PION_TAG_STRUCT, fpf_pair_drop);
    FpfPairNode *parent = (FpfPairNode *)pion_alloc_uninit((uint32_t)sizeof(FpfPairNode), PION_TAG_STRUCT, fpf_pair_drop);
    assert(left && right && parent);
    left->left = NULL; left->right = NULL;
    right->left = NULL; right->right = NULL;
    parent->left = left; parent->right = right;
    void *orig_parent = parent;
    void *orig_left = left;
    void *orig_right = right;
    pion_rc_dec(parent);
    assert(g_fpf_drops == 3);

    FpfPairNode *a1 = (FpfPairNode *)pion_alloc_uninit((uint32_t)sizeof(FpfPairNode), PION_TAG_STRUCT, fpf_pair_drop);
    FpfPairNode *a2 = (FpfPairNode *)pion_alloc_uninit((uint32_t)sizeof(FpfPairNode), PION_TAG_STRUCT, fpf_pair_drop);
    FpfPairNode *a3 = (FpfPairNode *)pion_alloc_uninit((uint32_t)sizeof(FpfPairNode), PION_TAG_STRUCT, fpf_pair_drop);
    assert(a1 && a2 && a3);
    a1->left = NULL; a1->right = NULL;
    a2->left = NULL; a2->right = NULL;
    a3->left = NULL; a3->right = NULL;
#if defined(__SANITIZE_ADDRESS__)
#define PION_TEST_HAS_ASAN 1
#elif defined(__has_feature)
#define PION_TEST_HAS_ASAN __has_feature(address_sanitizer)
#else
#define PION_TEST_HAS_ASAN 0
#endif
#if !PION_TEST_HAS_ASAN && !defined(PION_PROF)
    /* Push order in pion_destroy: parent first, then left, then right (top). */
    assert((void *)a1 == orig_right);
    assert((void *)a2 == orig_left);
    assert((void *)a3 == orig_parent);
#endif
#undef PION_TEST_HAS_ASAN
    (void)orig_parent; (void)orig_left; (void)orig_right;
    pion_rc_dec(a1);
    pion_rc_dec(a2);
    pion_rc_dec(a3);
    assert(g_fpf_drops == 6);

    /* Depth > 64 chain exercises pion_wl_push + pion_drop_worklist_drain. */
    g_fpf_drops = 0;
    FpfPairNode *head = NULL;
    for (int i = 0; i < 160; i++) {
        FpfPairNode *n = (FpfPairNode *)pion_alloc_uninit((uint32_t)sizeof(FpfPairNode), PION_TAG_STRUCT, fpf_pair_drop);
        assert(n != NULL);
        n->left = head;
        n->right = NULL;
        head = n;
    }
    pion_rc_dec(head);
    assert(g_fpf_drops == 160);
    printf("  [PASS] test_st_slab_parent_first_reuse\n");
}

typedef struct RcInDropNode {
    struct RcInDropNode *next;
    int *drops;
    int *bad;
    int *nested_seen;
    int expect_nested;
} RcInDropNode;

static void rc_in_drop_check_fn(void *obj) {
    RcInDropNode *n = (RcInDropNode *)obj;
    if (pion_rc_in_drop() != 1) (*n->bad)++;
    (*n->drops)++;
    if (n->next) {
        int before = pion_rc_in_drop();
        if (before != 1) (*n->bad)++;
        pion_rc_dec(n->next);
        int after = pion_rc_in_drop();
        if (after != 1) (*n->bad)++;
        if (n->expect_nested && before == 1 && after == 1) (*n->nested_seen)++;
    }
}

static const PionTypeOps g_rc_in_drop_ops = { rc_in_drop_check_fn, NULL };

static void rc_in_drop_check_suite(int use_ops) {
    assert(pion_rc_in_drop() == 0);
    uint16_t tag = use_ops ? (uint16_t)(PION_TAG_STRUCT | PION_FLAG_DROP_OPS) : PION_TAG_STRUCT;
    PionDropFn df = use_ops ? (PionDropFn)(const void *)&g_rc_in_drop_ops : rc_in_drop_check_fn;

    int drops = 0, bad = 0, nested_seen = 0;
    /* Nested drop: depth 2 -> 1 -> 0 */
    RcInDropNode *inner = (RcInDropNode *)pion_alloc(sizeof(RcInDropNode), tag, df);
    RcInDropNode *outer = (RcInDropNode *)pion_alloc(sizeof(RcInDropNode), tag, df);
    inner->drops = &drops; inner->bad = &bad; inner->nested_seen = &nested_seen;
    outer->drops = &drops; outer->bad = &bad; outer->nested_seen = &nested_seen;
    outer->next = inner;
    outer->expect_nested = 1;
    pion_rc_dec(outer);
    assert(drops == 2 && bad == 0 && nested_seen == 1);
    assert(pion_rc_in_drop() == 0);

    /* Deep chain (> 64): covers direct recursion and pion_drop_worklist_drain */
    drops = 0; bad = 0; nested_seen = 0;
    RcInDropNode *head = NULL;
    for (int i = 0; i < 160; i++) {
        RcInDropNode *n = (RcInDropNode *)pion_alloc(sizeof(RcInDropNode), tag, df);
        n->next = head;
        n->drops = &drops;
        n->bad = &bad;
        n->nested_seen = &nested_seen;
        head = n;
    }
    pion_rc_dec(head);
    assert(drops == 160 && bad == 0);
    assert(pion_rc_in_drop() == 0);

    /* Element dropped via pion_arr_drop keeps drop.depth > 0 */
    drops = 0; bad = 0; nested_seen = 0;
    void *arr = pion_arr_new(1, 1);
    RcInDropNode *elem = (RcInDropNode *)pion_alloc(sizeof(RcInDropNode), tag, df);
    elem->drops = &drops; elem->bad = &bad; elem->nested_seen = &nested_seen;
    pion_arr_push(arr, (int64_t)(uintptr_t)elem);
    pion_rc_dec(elem);
    pion_rc_dec(arr);
    assert(drops == 1 && bad == 0);
    assert(pion_rc_in_drop() == 0);
}

static void test_st_rc_in_drop(void) {
    assert(pion_mt_flag == 0u);
    rc_in_drop_check_suite(0);
    rc_in_drop_check_suite(1);
    printf("[PASS] st_rc_in_drop\n");
}

typedef struct {
#ifdef _WIN32
    CRITICAL_SECTION mu;
    CONDITION_VARIABLE cv;
#else
    pthread_mutex_t mu;
    pthread_cond_t cv;
#endif
    int in_drop;
    int release;
    int observed_inside;
    int observer_saw;
    int cold_saw;
} RcInDropSync;

static void rc_in_drop_sync_lock(RcInDropSync *s) {
#ifdef _WIN32
    EnterCriticalSection(&s->mu);
#else
    pthread_mutex_lock(&s->mu);
#endif
}

static void rc_in_drop_sync_unlock(RcInDropSync *s) {
#ifdef _WIN32
    LeaveCriticalSection(&s->mu);
#else
    pthread_mutex_unlock(&s->mu);
#endif
}

static void rc_in_drop_sync_wait(RcInDropSync *s) {
#ifdef _WIN32
    SleepConditionVariableCS(&s->cv, &s->mu, INFINITE);
#else
    pthread_cond_wait(&s->cv, &s->mu);
#endif
}

static void rc_in_drop_sync_broadcast(RcInDropSync *s) {
#ifdef _WIN32
    WakeAllConditionVariable(&s->cv);
#else
    pthread_cond_broadcast(&s->cv);
#endif
}

typedef struct {
    RcInDropSync *sync;
} RcInDropPauseObj;

static void rc_in_drop_pause_fn(void *obj) {
    RcInDropPauseObj *p = (RcInDropPauseObj *)obj;
    RcInDropSync *s = p->sync;
    int d0 = pion_rc_in_drop();
    rc_in_drop_sync_lock(s);
    s->observed_inside = d0;
    s->in_drop = 1;
    rc_in_drop_sync_broadcast(s);
    while (!s->release) rc_in_drop_sync_wait(s);
    rc_in_drop_sync_unlock(s);
    assert(pion_rc_in_drop() == 1);
}

static void rc_in_drop_worker_body(RcInDropSync *s) {
    assert(pion_rc_in_drop() == 0);
    RcInDropPauseObj *o = (RcInDropPauseObj *)pion_alloc(sizeof(RcInDropPauseObj), PION_TAG_STRUCT, rc_in_drop_pause_fn);
    o->sync = s;
    pion_rc_dec(o);
    assert(pion_rc_in_drop() == 0);
}

static void rc_in_drop_cold_body(RcInDropSync *s) {
    /* Very first Pion call on a fresh OS thread: must return 0 without crashing. */
    s->cold_saw = pion_rc_in_drop();
}

#ifdef _WIN32
static DWORD WINAPI rc_in_drop_worker_thread(LPVOID arg) {
    rc_in_drop_worker_body((RcInDropSync *)arg);
    return 0;
}
static DWORD WINAPI rc_in_drop_cold_thread(LPVOID arg) {
    rc_in_drop_cold_body((RcInDropSync *)arg);
    return 0;
}
#else
static void *rc_in_drop_worker_thread(void *arg) {
    rc_in_drop_worker_body((RcInDropSync *)arg);
    return NULL;
}
static void *rc_in_drop_cold_thread(void *arg) {
    rc_in_drop_cold_body((RcInDropSync *)arg);
    return NULL;
}
#endif

static void test_mt_rc_in_drop(void) {
    assert(pion_mt_flag != 0u);
    assert(pion_rc_in_drop() == 0);

    /* Cold thread that has never touched Pion returns 0 on first call. */
    RcInDropSync sync;
    memset(&sync, 0, sizeof(sync));
    sync.cold_saw = -1;
    sync.observed_inside = -1;
    sync.observer_saw = -1;
#ifdef _WIN32
    InitializeCriticalSection(&sync.mu);
    InitializeConditionVariable(&sync.cv);
    HANDLE cold_th = CreateThread(NULL, 0, rc_in_drop_cold_thread, &sync, 0, NULL);
    assert(cold_th != NULL);
    assert(WaitForSingleObject(cold_th, INFINITE) == WAIT_OBJECT_0);
    CloseHandle(cold_th);
#else
    assert(pthread_mutex_init(&sync.mu, NULL) == 0);
    assert(pthread_cond_init(&sync.cv, NULL) == 0);
    pthread_t cold_th;
    assert(pthread_create(&cold_th, NULL, rc_in_drop_cold_thread, &sync) == 0);
    assert(pthread_join(cold_th, NULL) == 0);
#endif
    assert(sync.cold_saw == 0);

    /* Worker inside drop_fn sees 1 while observer thread concurrently sees 0. */
#ifdef _WIN32
    HANDLE wk_th = CreateThread(NULL, 0, rc_in_drop_worker_thread, &sync, 0, NULL);
    assert(wk_th != NULL);
#else
    pthread_t wk_th;
    assert(pthread_create(&wk_th, NULL, rc_in_drop_worker_thread, &sync) == 0);
#endif
    rc_in_drop_sync_lock(&sync);
    while (!sync.in_drop) rc_in_drop_sync_wait(&sync);
    sync.observer_saw = pion_rc_in_drop();
    sync.release = 1;
    rc_in_drop_sync_broadcast(&sync);
    rc_in_drop_sync_unlock(&sync);
#ifdef _WIN32
    assert(WaitForSingleObject(wk_th, INFINITE) == WAIT_OBJECT_0);
    CloseHandle(wk_th);
    DeleteCriticalSection(&sync.mu);
#else
    assert(pthread_join(wk_th, NULL) == 0);
    pthread_cond_destroy(&sync.cv);
    pthread_mutex_destroy(&sync.mu);
#endif
    assert(sync.observed_inside == 1);
    assert(sync.observer_saw == 0);

    /* MT nested drop, >64 worklist drain, array drop, and PION_FLAG_DROP_OPS. */
    rc_in_drop_check_suite(0);
    rc_in_drop_check_suite(1);

    /* Same checks while running under an active task tid (pion_rc_set_tid). */
    uint64_t tid = pion_rc_new_tid();
    pion_rc_set_tid(tid);
    rc_in_drop_check_suite(0);
    rc_in_drop_check_suite(1);
    pion_rc_set_tid(0);
    assert(pion_rc_in_drop() == 0);
    printf("[PASS] mt_rc_in_drop\n");
}

#ifdef PION_TEST_SCOPE_REAP_HOOK
extern size_t pion_test_slab_vm_page_count(void);
extern size_t pion_test_slab_lists(void);
extern int pion_test_slab_tls_is_null(void);
extern size_t pion_test_slab_advised_granules(void);
#endif

typedef struct {
    void *ch;
    int mode; /* 0 = seed multi-batch remote, 1 = consume+handoff all lists, 2 = shuffled exit, 3 = verify reuse */
} SlabExitCtx;

static SlabExitCtx g_slab_exit_ctx;

static void slab_exit_worker(void *env) {
    (void)env;
    SlabExitCtx *ctx = &g_slab_exit_ctx;
    static const uint32_t payloads[4] = {16u, 48u, 112u, 496u};
    if (ctx->mode == 0) {
        /* Allocate 400 objects per class (> 12 remote batches of 32; spans multiple
         * 64 KiB slab pages) and send via channel (channel send freezes the array). */
        void *arr = pion_arr_new(1600, 1);
        for (int c = 0; c < 4; c++) {
            for (int i = 0; i < 400; i++) {
                uint64_t *p = (uint64_t *)pion_alloc(payloads[c], PION_TAG_STRUCT, NULL);
                p[0] = (uint64_t)((c << 16) | i);
                pion_arr_push_owned(arr, (int64_t)(uintptr_t)p);
            }
        }
        pion_chan_send(ctx->ch, (int64_t)(uintptr_t)arr);
        pion_rc_dec(arr);
        /* Also leave local_free + bump populated on exit. */
        void *loc = pion_alloc(48u, PION_TAG_STRUCT, NULL);
        pion_rc_dec(loc);
    } else if (ctx->mode == 1) {
        /* Receive & drop frozen array -> sends >= 12 remote batches of 32 per class to the
         * inbox of their owner AND leaves partial remote_head (< 32) in TLS. Then pop 1 list per
         * class, free 1 local slot so local_free is populated, and exit with local_free +
         * remote_head + bump all non-empty. */
        int64_t v = 0;
        assert(pion_chan_recv(ctx->ch, &v) == 1);
        PionArray *arr = (PionArray *)(uintptr_t)v;
        assert(pion_arr_len(arr) == 1600);
        for (int i = 0; i < 1600; i++) {
            uint64_t *p = (uint64_t *)(uintptr_t)arr->data[i];
            int c = i / 400, idx = i % 400;
            assert(p[0] == (uint64_t)((c << 16) | idx));
        }
        pion_rc_dec(arr);
        /* Pop 1 slot per class + leave 1 local_free + 1 held. */
        void *held = pion_arr_new(4, 1);
        for (int c = 0; c < 4; c++) {
            uint64_t *a = (uint64_t *)pion_alloc(payloads[c], PION_TAG_STRUCT, NULL);
            uint64_t *b = (uint64_t *)pion_alloc(payloads[c], PION_TAG_STRUCT, NULL);
            a[0] = (uint64_t)(0xA000u + c);
            b[0] = (uint64_t)(0xB000u + c);
            pion_rc_dec(a);
            pion_arr_push_owned(held, (int64_t)(uintptr_t)b);
        }
        pion_chan_send(ctx->ch, (int64_t)(uintptr_t)held);
        pion_rc_dec(held);
    } else if (ctx->mode == 2) {
        /* Shuffled 32768-object alloc/free keeping 1/256 (channel-frozen) across partial pages. */
        enum { N = 32768 };
        void **ptrs = (void **)malloc((size_t)N * sizeof(void *));
        assert(ptrs != NULL);
        for (int i = 0; i < N; i++) {
            uint64_t *p = (uint64_t *)pion_alloc(48u, PION_TAG_STRUCT, NULL);
            p[0] = (uint64_t)i ^ 0x55aa55aaULL;
            ptrs[i] = p;
        }
        uint64_t x = 0x9e3779b97f4a7c15ULL;
        for (int i = N - 1; i > 0; i--) {
            x ^= x >> 12; x ^= x << 25; x ^= x >> 27;
            int j = (int)((x * 0x2545F4914F6CDD1DULL) % (uint64_t)(i + 1));
            void *tmp = ptrs[i]; ptrs[i] = ptrs[j]; ptrs[j] = tmp;
        }
        void *kept = pion_arr_new(256, 1);
        for (int i = 0; i < N; i++) {
            if ((i & 255) == 0) {
                pion_arr_push_owned(kept, (int64_t)(uintptr_t)ptrs[i]);
            } else {
                pion_rc_dec(ptrs[i]);
            }
        }
        free(ptrs);
        pion_chan_send(ctx->ch, (int64_t)(uintptr_t)kept);
        pion_rc_dec(kept);
    } else {
        /* Verify handed-off local_free / remote_head / partial page slots are intact & reusable. */
        void *objs[4 * 260];
        int n = 0;
        for (int c = 0; c < 4; c++) {
            for (int i = 0; i < 260; i++) {
                uint64_t *p = (uint64_t *)pion_alloc(payloads[c], PION_TAG_STRUCT, NULL);
                p[0] = (uint64_t)((c << 20) | i);
                objs[n++] = p;
            }
        }
        for (int i = 0; i < n; i++) {
            uint64_t *p = (uint64_t *)objs[i];
            int c = i / 260, idx = i % 260;
            assert(p[0] == (uint64_t)((c << 20) | idx));
            pion_rc_dec(p);
        }
    }
}

static void test_mt_slab_exit_handoff(void) {
    void *ch = pion_chan_new(4, 1);
    g_slab_exit_ctx.ch = ch;
    pion_rt_trim();
#ifdef PION_TEST_SCOPE_REAP_HOOK
    size_t pages_base = pion_test_slab_vm_page_count();
#endif

    /* Phase 1: local_free + remote_head + partial bump exit handoff & full trim reclaim. */
    g_slab_exit_ctx.mode = 0;
    void *sc = pion_scope_begin();
    pion_scope_spawn(sc, slab_exit_worker, NULL);
    pion_scope_end(sc);

    g_slab_exit_ctx.mode = 1;
    sc = pion_scope_begin();
    pion_scope_spawn(sc, slab_exit_worker, NULL);
    pion_scope_end(sc);

    int64_t v = 0;
    assert(pion_chan_recv(ch, &v) == 1);
    PionArray *held = (PionArray *)(uintptr_t)v;
    assert(pion_arr_len(held) == 4);
    for (int c = 0; c < 4; c++) {
        uint64_t *b = (uint64_t *)(uintptr_t)held->data[c];
        assert(b[0] == (uint64_t)(0xB000u + c));
    }
    pion_rc_dec(held);

    pion_rt_trim();
#ifdef PION_TEST_SCOPE_REAP_HOOK
    /* If local_free/remote_head/bump handoff were dropped, the multi-page
     * 400x4 object batch would leak and pages_after_p1 would exceed pages_base. */
    size_t pages_after_p1 = pion_test_slab_vm_page_count();
    assert(pages_after_p1 <= pages_base);
#endif

    /* Phase 1b: verify pion_rt_trim() stages remote lists & caller local_free after a slow pop.
     * Worker 0 seeds multiple remote batches via main dropping the received array; main
     * then allocates 1 object of payload 496u (cls 14, untouched by PionScope) to pop
     * 1 remote list into main's local_free[14] (leaving the rest in an inbox),
     * drops it, and calls trim. */
    g_slab_exit_ctx.mode = 0;
    sc = pion_scope_begin();
    pion_scope_spawn(sc, slab_exit_worker, NULL);
    pion_scope_end(sc);

    assert(pion_chan_recv(ch, &v) == 1);
    PionArray *arr_main = (PionArray *)(uintptr_t)v;
    assert(pion_arr_len(arr_main) == 1600);
    pion_rc_dec(arr_main);
    void *pull_p = pion_alloc(496u, PION_TAG_STRUCT, NULL);
    pion_rc_dec(pull_p);
    pion_rt_trim();
#ifdef PION_TEST_SCOPE_REAP_HOOK
    size_t pages_after_p1b = pion_test_slab_vm_page_count();
    assert(pages_after_p1b <= pages_base);
#endif

    /* Phase 2: worker reuse integrity across handed-off lists. */
    g_slab_exit_ctx.mode = 3;
    sc = pion_scope_begin();
    pion_scope_spawn(sc, slab_exit_worker, NULL);
    pion_scope_end(sc);
    pion_rt_trim();

    /* Phase 3: shuffled exit leaving 1/256 live -> dropping the 128 live objects +
     * pion_rt_trim() must reclaim every page back to pages_base. */
    g_slab_exit_ctx.mode = 2;
    sc = pion_scope_begin();
    pion_scope_spawn(sc, slab_exit_worker, NULL);
    pion_scope_end(sc);

    assert(pion_chan_recv(ch, &v) == 1);
    PionArray *kept = (PionArray *)(uintptr_t)v;
    assert(pion_arr_len(kept) == 128);
    for (int i = 0; i < 128; i++) {
        uint64_t *p = (uint64_t *)(uintptr_t)kept->data[i];
        assert((p[0] ^ 0x55aa55aaULL) < 32768u);
    }
    pion_rc_dec(kept);
    pion_rc_dec(ch);
    pion_rt_trim();
#ifdef PION_TEST_SCOPE_REAP_HOOK
    size_t pages_final = pion_test_slab_vm_page_count();
    assert(pages_final <= pages_base);
#endif
    HOOK_ONLY("mt_slab_exit_handoff: mapped page count");
    printf("[PASS] mt_slab_exit_handoff (remote list + partial page exit handoff + trim reclaim)\n");
}

static const uint32_t g_slab_short_payloads[6] = {16u, 48u, 112u, 240u, 496u, 960u};

typedef struct {
    void *ch;
    int round;
    int worker_id;
} SlabShortCtx;

static void slab_short_ctx_drop(void *p) {
    SlabShortCtx *ctx = (SlabShortCtx *)p;
    pion_rc_dec(ctx->ch);
}

static void slab_short_lived_worker(void *arg) {
    SlabShortCtx *ctx = (SlabShortCtx *)arg;
    void *arr = pion_arr_new(24, 1);
    for (int c = 0; c < 6; c++) {
        uint32_t sz = g_slab_short_payloads[c];
        void *loc[4];
        for (int i = 0; i < 4; i++) {
            uint64_t *p = (uint64_t *)pion_alloc(sz, PION_TAG_STRUCT, NULL);
            p[0] = (uint64_t)(((uint64_t)ctx->round << 16) | ((uint64_t)c << 8) | (uint64_t)i);
            loc[i] = p;
        }
        for (int i = 0; i < 4; i++) {
            pion_rc_dec(loc[i]);
        }
        for (int i = 0; i < 4; i++) {
            uint64_t *p = (uint64_t *)pion_alloc(sz, PION_TAG_STRUCT, NULL);
            p[0] = (uint64_t)(((uint64_t)ctx->round << 24) | ((uint64_t)ctx->worker_id << 16) |
                              ((uint64_t)c << 8) | (uint64_t)i);
            pion_arr_push_owned(arr, (int64_t)(uintptr_t)p);
        }
    }
    pion_chan_send(ctx->ch, (int64_t)(uintptr_t)arr);
    pion_rc_dec(arr);
}

static void slab_anti_hoard_worker(void *arg) {
    PionArray *gate = (PionArray *)arg;
    void *ready_ch = (void *)(uintptr_t)gate->data[0];
    void *go_ch = (void *)(uintptr_t)gate->data[1];
    void *objs[63];
    for (int i = 0; i < 63; i++) {
        uint64_t *p = (uint64_t *)pion_alloc(960u, PION_TAG_STRUCT, NULL);
        p[0] = (uint64_t)(0x7700u + i);
        objs[i] = p;
    }
    pion_chan_send(ready_ch, 1);
    int64_t go = 0;
    assert(pion_chan_recv(go_ch, &go) == 1);
    for (int i = 0; i < 63; i++) {
        pion_rc_dec(objs[i]);
    }
}

static void test_mt_slab_short_lived_bounded(int total_rounds) {
    void *ch = pion_chan_new(8, 1);
#ifdef PION_TEST_SCOPE_REAP_HOOK
    const int warmup_rounds = 30;
    size_t pages_warm = 0, lists_warm = 0;
    /* Pages are thread-owned: main and the 2 workers each keep one page per
     * size class they use (6), which the churn may only reach after warmup. */
    const size_t pages_floor = 3u * 6u;
#endif
    for (int r = 0; r < total_rounds; r++) {
        void *sc = pion_scope_begin();
        for (int w = 0; w < 2; w++) {
            SlabShortCtx *ctx = (SlabShortCtx *)pion_alloc((uint32_t)sizeof(SlabShortCtx),
                                                           PION_TAG_STRUCT, slab_short_ctx_drop);
            pion_rc_inc(ch);
            ctx->ch = ch;
            ctx->round = r;
            ctx->worker_id = w;
            pion_scope_spawn(sc, slab_short_lived_worker, ctx);
            pion_rc_dec(ctx);
        }
        /* Main concurrently receives frozen batches, drops them (feeding remote),
         * and allocates/frees in the same classes without calling pion_rt_trim(). */
        for (int w = 0; w < 2; w++) {
            int64_t v = 0;
            assert(pion_chan_recv(ch, &v) == 1);
            PionArray *arr = (PionArray *)(uintptr_t)v;
            assert(pion_arr_len(arr) == 24);
            uint64_t *first = (uint64_t *)(uintptr_t)arr->data[0];
            assert((int)(first[0] >> 24) == r);
            pion_rc_dec(arr);
        }
        for (int c = 0; c < 6; c++) {
            void *mp[4];
            for (int i = 0; i < 4; i++) {
                uint64_t *p = (uint64_t *)pion_alloc(g_slab_short_payloads[c], PION_TAG_STRUCT, NULL);
                p[0] = (uint64_t)((r << 8) | c);
                mp[i] = p;
            }
            for (int i = 0; i < 4; i++) pion_rc_dec(mp[i]);
        }
        pion_scope_end(sc);
#ifdef PION_TEST_SCOPE_REAP_HOOK
        if (r + 1 == warmup_rounds) {
            pages_warm = pion_test_slab_vm_page_count();
            lists_warm = pion_test_slab_lists();
        } else if (r + 1 > warmup_rounds && (r + 1) % 1000 == 0) {
            size_t pages_now = pion_test_slab_vm_page_count();
            assert(pages_now <= pages_warm + 4u || pages_now <= pages_floor + 4u);
        }
#endif
    }
#ifdef PION_TEST_SCOPE_REAP_HOOK
    size_t pages_end = pion_test_slab_vm_page_count();
    printf("[INFO] mt_slab_short_lived_bounded (%d rounds x 2 workers, no trim): pages@%d=%zu pages@%d=%zu\n",
           total_rounds, warmup_rounds, pages_warm, total_rounds, pages_end);
    fflush(stdout);
    assert(pages_end <= pages_warm + 4u || pages_end <= pages_floor + 4u);
    /* Both of a round exit: the next two take over the lists of both. */
    assert(pion_test_slab_lists() <= lists_warm + 2u);
#endif
    pion_rc_dec(ch);
    pion_rt_trim();

    /* Anti-hoarding check: 8 concurrent workers each fill 1 exact 64 KiB page of cls 15
     * (960B payload -> 1024B slot, 63 slots/page -> 0 partial pages) and exit, leaving 8
     * remote lists. Main (empty local_free[15]) does 1 slow alloc (pops 1 list, leaving 7).
     * Wave 2 spawns 7 concurrent workers allocating 63 slots each; they must reuse the 7
     * remaining remote lists with 0 new 64 KiB pages. */
    void *ready_ch = pion_chan_new(8, 0);
    void *go_ch = pion_chan_new(8, 0);
    void *gate = pion_arr_new(2, 1);
    pion_rc_inc(ready_ch);
    pion_rc_inc(go_ch);
    pion_arr_push_owned(gate, (int64_t)(uintptr_t)ready_ch);
    pion_arr_push_owned(gate, (int64_t)(uintptr_t)go_ch);

    void *sc1 = pion_scope_begin();
    for (int w = 0; w < 8; w++) pion_scope_spawn(sc1, slab_anti_hoard_worker, gate);
    for (int w = 0; w < 8; w++) { int64_t t = 0; assert(pion_chan_recv(ready_ch, &t) == 1); }
    for (int w = 0; w < 8; w++) pion_chan_send(go_ch, 1);
    pion_scope_end(sc1);
#ifdef PION_TEST_SCOPE_REAP_HOOK
    size_t pages_w1 = pion_test_slab_vm_page_count();
#endif
    /* Main thread has empty local_free[15]; 1 slow alloc must pop only 1 of the 8 lists. */
    uint64_t *main_hold = (uint64_t *)pion_alloc(960u, PION_TAG_STRUCT, NULL);
    main_hold[0] = 0xCAFEBABEULL;

    void *sc2 = pion_scope_begin();
    for (int w = 0; w < 7; w++) pion_scope_spawn(sc2, slab_anti_hoard_worker, gate);
    for (int w = 0; w < 7; w++) { int64_t t = 0; assert(pion_chan_recv(ready_ch, &t) == 1); }
    for (int w = 0; w < 7; w++) pion_chan_send(go_ch, 1);
    pion_scope_end(sc2);
#ifdef PION_TEST_SCOPE_REAP_HOOK
    size_t pages_w2 = pion_test_slab_vm_page_count();
    printf("[INFO] mt_slab_anti_hoard (8->1->7 full-page workers, cls 15): pages_w1=%zu pages_w2=%zu\n",
           pages_w1, pages_w2);
    fflush(stdout);
    assert(pages_w2 == pages_w1);
#endif
    assert(main_hold[0] == 0xCAFEBABEULL);
    pion_rc_dec(main_hold);
    pion_rc_dec(gate);
    pion_rc_dec(ready_ch);
    pion_rc_dec(go_ch);
    pion_rt_trim();
    HOOK_ONLY("mt_slab_short_lived_bounded: mapped page count, before and after the anti-hoard waves");
    printf("[PASS] mt_slab_short_lived_bounded (%d rounds x 2 workers + 8->1->7 anti-hoard)\n", total_rounds);
}

static void slab_partial_trim_worker(void *arg) {
    (void)arg;
    for (int c = 0; c < 6; c++) {
        uint64_t *a = (uint64_t *)pion_alloc(g_slab_short_payloads[c], PION_TAG_STRUCT, NULL);
        uint64_t *b = (uint64_t *)pion_alloc(g_slab_short_payloads[c], PION_TAG_STRUCT, NULL);
        a[0] = (uint64_t)(0x11110000u + c);
        b[0] = (uint64_t)(0x22220000u + c);
        pion_rc_dec(a);
        pion_rc_dec(b);
    }
}

#ifdef PION_TEST_SCOPE_REAP_HOOK
/* Keep the monitor alive across trims: exiting would hand its private lists
 * back to the workers and mask any slots captured by trim. */
static void slab_trim_monitor(void *arg) {
    PionArray *gate = arg;
    void *request = (void *)(uintptr_t)gate->data[0];
    void *done = (void *)(uintptr_t)gate->data[1];
    int64_t warm;
    int saw_warm = 0;
    while (pion_chan_recv(request, &warm)) {
        if (warm) {
            pion_rc_dec(pion_alloc(16, PION_TAG_STRUCT, NULL));
            saw_warm = 1;
        }
        /* Pin the `s == NULL` path of pion_rt_trim(): a cold monitor must not
         * gain slab TLS from the channel traffic alone. */
        if (!saw_warm) assert(pion_test_slab_tls_is_null());
        pion_rt_trim();
        pion_chan_send(done, 1);
    }
}

static void test_mt_slab_trim_monitor(int warm) {
    pion_rt_trim();
    void *request = pion_chan_new(1, 0);
    void *done = pion_chan_new(1, 0);
    void *gate = pion_arr_new(2, 1);
    pion_arr_push_owned(gate, (int64_t)(uintptr_t)request);
    pion_arr_push_owned(gate, (int64_t)(uintptr_t)done);
    void *monitor = pion_scope_begin();
    int64_t ack;
    pion_scope_spawn(monitor, slab_trim_monitor, gate);
    if (!warm) {
        /* Keep both scopes on an existing page while the worker exits with
         * empty partial pages. The fresh monitor only uses integer channels. */
        void *sc = pion_scope_begin();
        size_t base = pion_test_slab_vm_page_count();
        pion_scope_spawn(sc, slab_partial_trim_worker, NULL);
        pion_scope_end(sc);
        size_t before = pion_test_slab_vm_page_count();
        pion_chan_send(request, 0);
        assert(pion_chan_recv(done, &ack));
        size_t after = pion_test_slab_vm_page_count();
        printf("[INFO] slab monitor without TLS: base=%zu before=%zu after=%zu\n", base, before, after);
        if (base) assert(before > base); /* ASan disables the slab allocator. */
        assert(after == base);
    }

    /* Class 15 has 63 slots/page. Keep one live on each page and publish
     * all 32 * 62 frozen frees in complete remote batches of 32. */
    enum { pages = 32, slots = 62 * pages };
    uint64_t *anchors[pages];
    void *batch[slots];
    for (int i = 0; i < pages; ++i) {
        anchors[i] = pion_alloc(960, PION_TAG_STRUCT, NULL);
        *anchors[i] = (uint64_t)i;
        for (int j = 0; j < 62; ++j)
            batch[i * 62 + j] = pion_alloc(960, PION_TAG_STRUCT, NULL);
    }
    size_t filled = pion_test_slab_vm_page_count();
    for (int r = 0; r < 8; ++r) {
        for (int i = 0; i < slots; ++i) {
            pion_rc_freeze(batch[i]);
            pion_rc_dec(batch[i]);
        }
        pion_chan_send(request, warm && r == 0);
        assert(pion_chan_recv(done, &ack));
        for (int i = 0; i < slots; ++i)
            batch[i] = pion_alloc(960, PION_TAG_STRUCT, NULL);
        assert(pion_test_slab_vm_page_count() == filled);
    }
    for (int i = 0; i < slots; ++i) pion_rc_dec(batch[i]);
    for (int i = 0; i < pages; ++i) {
        assert(*anchors[i] == (uint64_t)i);
        pion_rc_dec(anchors[i]);
    }
    pion_chan_close(request);
    pion_scope_end(monitor);
    pion_rc_dec(gate);
    pion_rt_trim();
    printf("[PASS] slab monitor (warm=%d, 8 rounds, %zu pages, no growth)\n", warm, filled);
}
#endif

static void test_mt_slab_partial_page_trim(int expect_zero) {
    pion_rt_trim();
#ifdef PION_TEST_SCOPE_REAP_HOOK
    size_t pages_base = pion_test_slab_vm_page_count();
    if (expect_zero) assert(pages_base == 0);
#else
    (void)expect_zero;
#endif
    void *sc = pion_scope_begin();
    pion_scope_spawn(sc, slab_partial_trim_worker, NULL);
    pion_scope_end(sc);

    pion_rt_trim();
#ifdef PION_TEST_SCOPE_REAP_HOOK
    size_t pages_after = pion_test_slab_vm_page_count();
    if (expect_zero) {
        assert(pages_after == 0);
    } else {
        assert(pages_after <= pages_base);
    }
#endif
    /* Verify subsequent alloc/free on main and a fresh worker still work cleanly. */
    for (int c = 0; c < 6; c++) {
        uint64_t *p = (uint64_t *)pion_alloc(g_slab_short_payloads[c], PION_TAG_STRUCT, NULL);
        p[0] = (uint64_t)(0x33330000u + c);
        assert(p[0] == (uint64_t)(0x33330000u + c));
        pion_rc_dec(p);
    }
    sc = pion_scope_begin();
    pion_scope_spawn(sc, slab_partial_trim_worker, NULL);
    pion_scope_end(sc);
    pion_rt_trim();
#ifdef PION_TEST_SCOPE_REAP_HOOK
    size_t pages_final = pion_test_slab_vm_page_count();
    if (expect_zero) {
        assert(pages_final == 0);
    } else {
        assert(pages_final <= pages_base);
    }
#endif
    HOOK_ONLY("mt_slab_partial_page_trim: mapped page count");
    printf("[PASS] mt_slab_partial_page_trim (partial pages released on trim + post-trim alloc OK)\n");
}

static void test_mt_slab_partial_trim_race(void) {
    void *ch = pion_chan_new(16, 1);
    for (int r = 0; r < 48; r++) {
        void *sc = pion_scope_begin();
        for (int w = 0; w < 4; w++) {
            SlabShortCtx *ctx = (SlabShortCtx *)pion_alloc((uint32_t)sizeof(SlabShortCtx),
                                                           PION_TAG_STRUCT, slab_short_ctx_drop);
            pion_rc_inc(ch);
            ctx->ch = ch;
            ctx->round = r;
            ctx->worker_id = w;
            pion_scope_spawn(sc, slab_short_lived_worker, ctx);
            pion_rc_dec(ctx);
        }
        /* Concurrently trim while workers allocate, exit, and push to partial/remote. */
        pion_rt_trim();
        for (int w = 0; w < 4; w++) {
            int64_t v = 0;
            assert(pion_chan_recv(ch, &v) == 1);
            PionArray *arr = (PionArray *)(uintptr_t)v;
            assert(pion_arr_len(arr) == 24);
            pion_rc_dec(arr);
            if (w == 1) pion_rt_trim();
        }
        pion_scope_end(sc);
        pion_rt_trim();
    }
    pion_rc_dec(ch);
    pion_rt_trim();
    printf("[PASS] mt_slab_partial_trim_race (48 rounds x 4 concurrent workers + concurrent trim)\n");
}

static void large_vm_mt_worker(void *arg) {
    PionString *s = (PionString *)arg;
    assert(s->len == 600000);
    for (int64_t i = 0; i < s->len; i += 4093) {
        assert((unsigned char)s->data[i] == (unsigned char)((i * 31 + 7) & 0xFF));
    }
    assert((unsigned char)s->data[s->len - 1] == (unsigned char)(((s->len - 1) * 31 + 7) & 0xFF));
    pion_rc_dec(s);
}

#if defined(__SANITIZE_ADDRESS__) || defined(__SANITIZE_THREAD__)
#define PION_TEST_HAS_SAN 1
#elif defined(__has_feature)
#if __has_feature(address_sanitizer) || __has_feature(thread_sanitizer)
#define PION_TEST_HAS_SAN 1
#endif
#endif

#if defined(__APPLE__) && !defined(PION_RT_MALLOC) && !defined(PION_TEST_HAS_SAN)
static uint64_t pion_test_apple_phys_footprint(void) {
    task_vm_info_data_t info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    kern_return_t kr = task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count);
    assert(kr == KERN_SUCCESS);
    return (uint64_t)info.phys_footprint;
}

static int pion_test_apple_addr_mapped(uintptr_t addr) {
    vm_address_t region = (vm_address_t)addr;
    vm_size_t size = 0;
    vm_region_basic_info_data_64_t info;
    mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
    mach_port_t obj = MACH_PORT_NULL;
    kern_return_t kr = vm_region_64(
        mach_task_self(), &region, &size, VM_REGION_BASIC_INFO_64,
        (vm_region_info_t)&info, &count, &obj);
    if (obj != MACH_PORT_NULL) mach_port_deallocate(mach_task_self(), obj);
    return (kr == KERN_SUCCESS && (vm_address_t)addr >= region &&
            (vm_address_t)addr < region + size) ? 1 : 0;
}
#endif

static void test_large_vm_reclaim_and_mt(int argc, char **argv) {
    /* 1. Large Array[Int64] growth across slab -> med -> >256 KiB -> 4 MiB (vm_copy on Apple). */
    void *arr = pion_arr_new(0, 0);
    const int64_t n_elems = 300000;
    for (int64_t i = 0; i < n_elems; i++) {
        pion_arr_push(arr, (i * 11400714819323198485ULL) ^ 0x55aa55aaULL);
    }
    assert(pion_arr_len(arr) == n_elems);
    for (int64_t i = 0; i < n_elems; i++) {
        int64_t want = (int64_t)((i * 11400714819323198485ULL) ^ 0x55aa55aaULL);
        assert(pion_arr_get(arr, i) == want);
    }
    pion_rc_dec(arr);

    /* 2. Large StringBuilder -> >256 KiB String (PION_FLAG_LARGE_VM) + cross-thread drop + take_bytes. */
    const int64_t big_len = 600000;
    char *raw = (char *)malloc((size_t)big_len);
    assert(raw != NULL);
    for (int64_t i = 0; i < big_len; i++) {
        raw[i] = (char)((i * 31 + 7) & 0xFF);
    }
    void *sb = pion_strbuf_new(0);
    for (int64_t off = 0; off < big_len; off += 4096) {
        int64_t chunk = (big_len - off < 4096) ? (big_len - off) : 4096;
        void *cs = pion_str_from_cstr(raw + off, chunk);
        pion_strbuf_push_str(sb, cs);
        pion_rc_dec(cs);
    }
    PionString *big_s = (PionString *)pion_strbuf_to_str(sb);
    assert(big_s->len == big_len);
    assert(memcmp(big_s->data, raw, (size_t)big_len) == 0);

    /* Freeze and hand off large String to a worker thread to test cross-thread munmap. */
    pion_rc_freeze(big_s);
    void *sc = pion_scope_begin();
    pion_scope_spawn(sc, large_vm_mt_worker, big_s);
    pion_scope_end(sc);

    /* take_bytes transfers >256 KiB StringBuilder backing directly to PionBytes. */
    PionBytes *tb = (PionBytes *)pion_strbuf_take_bytes(sb);
    assert(tb->len == big_len);
    assert(memcmp(tb->data, raw, (size_t)big_len) == 0);
    pion_rc_dec(tb);
    pion_rc_dec(sb);

    /* 3. Large fs_read_strict (>1 MiB) and non-Windows large pipe capture (>512 KiB). */
    void *w = pion_world_init(argc, argv);
    char fpath[512];
    snprintf(fpath, sizeof(fpath), "%s/pion_large_vm_%d.bin", pion_test_tmpdir(), pion_test_getpid());
    void *sp = pion_str_from_cstr(fpath, -1);
    const int64_t file_sz = 1500000;
    char *fbuf = (char *)malloc((size_t)file_sz);
    assert(fbuf != NULL);
    for (int64_t i = 0; i < file_sz; i++) fbuf[i] = (char)('A' + (i % 26));
    void *fb_in = pion_bytes_from_ptr(fbuf, file_sz);
    assert(pion_world_fs_write_bytes(w, sp, fb_in) == 1);
    pion_rc_dec(fb_in);

    int32_t st = 0;
    PionBytes *fb_out = (PionBytes *)pion_world_fs_read_strict(w, sp, 1, &st);
    assert(st == 1 && fb_out && fb_out->len == file_sz);
    assert(memcmp(fb_out->data, fbuf, (size_t)file_sz) == 0);
    pion_rc_dec(fb_out);

    PionString *fs_out = (PionString *)pion_world_fs_read_strict(w, sp, 0, &st);
    assert(st == 1 && fs_out && fs_out->len == file_sz);
    assert(memcmp(fs_out->data, fbuf, (size_t)file_sz) == 0);
    pion_rc_dec(fs_out);

#ifndef _WIN32
    {
        void *argv_arr = pion_arr_new(3, 1);
        void *a0 = pion_str_from_cstr("/bin/sh", -1);
        void *a1 = pion_str_from_cstr("-c", -1);
        void *a2 = pion_str_from_cstr("dd if=/dev/zero bs=65536 count=9 2>/dev/null", -1);
        pion_arr_push(argv_arr, (int64_t)(uintptr_t)a0);
        pion_arr_push(argv_arr, (int64_t)(uintptr_t)a1);
        pion_arr_push(argv_arr, (int64_t)(uintptr_t)a2);
        int32_t ec = -1;
        PionBytes *pipe_out = (PionBytes *)pion_world_exec_capture_bytes(w, argv_arr, &ec);
        assert(ec == 0 && pipe_out && pipe_out->len == 9 * 65536);
        assert(pipe_out->data[0] == 0 && pipe_out->data[pipe_out->len - 1] == 0);
        pion_rc_dec(pipe_out);
        pion_rc_dec(a0);
        pion_rc_dec(a1);
        pion_rc_dec(a2);
        pion_rc_dec(argv_arr);
    }
#endif

#if defined(__APPLE__) && !defined(PION_RT_MALLOC) && !defined(PION_TEST_HAS_SAN)
    /* 4. macOS Deferred Reclaim regression gate: 20 rounds of varying 3..6 MiB
     *    Array + String + fs_read_bytes must not accumulate Malloc Large (empty)
     *    dirty pages (unpatched grows >160 MiB; patched stays ~0 MiB). */
    uint64_t base_fp = 0;
    for (int round = 0; round < 21; round++) {
        size_t sz = (size_t)(3 + (round % 4)) * (1024u * 1024u) + (size_t)(round * 32768);
        void *la = pion_arr_new(0, 0);
        int64_t elems = (int64_t)(sz / sizeof(int64_t));
        for (int64_t k = 0; k < elems; k++) {
            pion_arr_push(la, k);
        }
        assert(pion_arr_get(la, elems - 1) == elems - 1);
        pion_rc_dec(la);

        PionString *ls = (PionString *)pion_alloc_uninit(
            (uint32_t)(sizeof(PionString) + sz + 1u), PION_TAG_STRING, NULL);
        ls->len = (int64_t)sz;
        memset(ls->data, (int)(round & 0x7F), sz);
        ls->data[sz] = '\0';
        assert(ls->data[sz - 1] == (char)(round & 0x7F));
        pion_rc_dec(ls);

        int32_t fst = 0;
        PionBytes *fr = (PionBytes *)pion_world_fs_read_strict(w, sp, 1, &fst);
        assert(fst == 1 && fr && fr->len == file_sz);
        pion_rc_dec(fr);

        if (round == 0) {
            base_fp = pion_test_apple_phys_footprint();
        }
    }
    uint64_t end_fp = pion_test_apple_phys_footprint();
    uint64_t delta_fp = end_fp > base_fp ? (end_fp - base_fp) : 0;
    if (delta_fp > (24ULL << 20)) {
        fprintf(stderr, "FAIL: macOS large-VM footprint grew by %.1f MiB (base=%.1f end=%.1f)\n",
                (double)delta_fp / (1024.0 * 1024.0),
                (double)base_fp / (1024.0 * 1024.0),
                (double)end_fp / (1024.0 * 1024.0));
        assert(delta_fp <= (24ULL << 20));
    }
    /* 5. Verify 4-slot best-fit (<=1.5x) hit, >1.5x miss, in-place realloc within
     *    reused slot, 5th-slot LRU eviction, >32 MiB mapping bypass, and pion_rt_trim() drain. */
    {
        pion_rt_trim();
        /* 4 MiB freed -> 3 MiB alloc reuses same 4 MiB slot (<=1.5x best-fit). */
        PionBytes *b4 = (PionBytes *)pion_bytes_new(4 * 1024 * 1024);
        uint8_t *p4 = b4->data;
        p4[0] = 0x33;
        pion_rc_dec(b4);
        PionBytes *b3 = (PionBytes *)pion_bytes_new(3 * 1024 * 1024);
        assert(b3->data == p4);
        assert(b3->data[0] == 0);
        /* >1.5x miss: 6 MiB freed, 3 MiB alloc must NOT reuse the 6 MiB slot. */
        PionBytes *b6 = (PionBytes *)pion_bytes_new(6 * 1024 * 1024);
        uint8_t *p6 = b6->data;
        pion_rc_dec(b6);
        PionBytes *b3b = (PionBytes *)pion_bytes_new(3 * 1024 * 1024);
        assert(b3b->data != p6);
        pion_rc_dec(b3b);
        pion_rc_dec(b3);

        /* Reused larger cached slot followed by Array growth across >256 KiB tiers. */
        pion_rt_trim();
        PionBytes *seed4 = (PionBytes *)pion_bytes_new(4 * 1024 * 1024);
        uint8_t *pseed = seed4->data;
        pion_rc_dec(seed4);
        PionArray *ga = (PionArray *)pion_arr_new(384 * 1024, 0); /* 3 MiB reuses 4 MiB slot */
        assert((uint8_t *)ga->data == pseed);
        for (int64_t k = 0; k < 448 * 1024; k++) { /* triggers 3 MiB -> 6 MiB grow */
            pion_arr_push(ga, k * 3 + 1);
        }
        assert(pion_arr_get(ga, 0) == 1 && pion_arr_get(ga, 448 * 1024 - 1) == (448 * 1024 - 1) * 3 + 1);
        pion_rc_dec(ga);

        /* 5th-slot LRU eviction: push 5 distinct sizes, oldest (1 MiB) is evicted,
         * 4 newest (2..5 MiB) stay cached. */
        pion_rt_trim();
        void *ptrs[5];
        for (int i = 0; i < 5; i++) {
            PionBytes *bi = (PionBytes *)pion_bytes_new((int64_t)(i + 1) * (1024 * 1024));
            ptrs[i] = bi->data;
            pion_rc_dec(bi);
        }
        PionBytes *hit2 = (PionBytes *)pion_bytes_new(2 * 1024 * 1024);
        assert(hit2->data == ptrs[1]);
        pion_rc_dec(hit2);

        /* Exact 16 MiB payload (e.g. 2048x2048 RGBA8 canvas) must stay mapped in
         * the LVM cache after free (verified via vm_region_64 before realloc,
         * avoiding false passes from kernel VA reuse), then reuse and zero it. */
        pion_rt_trim();
        PionBytes *b16a = (PionBytes *)pion_bytes_new(16 * 1024 * 1024);
        uintptr_t p16_addr = (uintptr_t)b16a->data;
        b16a->data[0] = 0x77;
        b16a->data[(16 * 1024 * 1024) - 1] = 0x88;
        pion_rc_dec(b16a);
        assert(pion_test_apple_addr_mapped(p16_addr) == 1);
        PionBytes *b16b = (PionBytes *)pion_bytes_new(16 * 1024 * 1024);
        assert((uintptr_t)b16b->data == p16_addr);
        assert(b16b->data[0] == 0 && b16b->data[(16 * 1024 * 1024) - 1] == 0);
        pion_rc_dec(b16b);

        /* Exact 16 MiB String (payload + PionString header + NUL + 64B prefix)
         * must also stay mapped in g_lvm after free and reuse the same pages
         * without zero-filling under pion_alloc_uninit. */
        pion_rt_trim();
        size_t s16_len = (size_t)16u << 20;
        PionString *s16a = (PionString *)pion_alloc_uninit(
            (uint32_t)(sizeof(PionString) + s16_len + 1u), PION_TAG_STRING, NULL);
        s16a->len = (int64_t)s16_len;
        s16a->data[0] = 'A';
        s16a->data[s16_len - 1] = 'Z';
        s16a->data[s16_len] = '\0';
        uintptr_t ps16_addr = (uintptr_t)s16a;
        pion_rc_dec(s16a);
        assert(pion_test_apple_addr_mapped(ps16_addr) == 1);
        PionString *s16b = (PionString *)pion_alloc_uninit(
            (uint32_t)(sizeof(PionString) + s16_len + 1u), PION_TAG_STRING, NULL);
        assert((uintptr_t)s16b == ps16_addr);
        assert(s16b->data[0] == 'A' && s16b->data[s16_len - 1] == 'Z');
        s16b->len = (int64_t)s16_len;
        s16b->data[s16_len] = '\0';
        pion_rc_dec(s16b);

        /* A 32 MiB payload with the size prefix exceeds the mapping limit and
         * must be unmapped immediately on free and never evict a cached slot. */
        pion_rt_trim();
        PionBytes *b16_pin = (PionBytes *)pion_bytes_new(16 * 1024 * 1024);
        uintptr_t p16_pin_addr = (uintptr_t)b16_pin->data;
        pion_rc_dec(b16_pin);
        assert(pion_test_apple_addr_mapped(p16_pin_addr) == 1);
        PionBytes *b32_over = (PionBytes *)pion_bytes_new(32 * 1024 * 1024);
        uintptr_t p32_over_addr = (uintptr_t)b32_over->data;
        b32_over->data[0] = 0x42;
        pion_rc_dec(b32_over);
        assert(pion_test_apple_addr_mapped(p32_over_addr) == 0);
        for (int i = 0; i < 3; i++) {
            PionBytes *filler = (PionBytes *)pion_bytes_new((int64_t)(i + 1) * (1024 * 1024));
            pion_rc_dec(filler);
        }
        assert(pion_test_apple_addr_mapped(p16_pin_addr) == 1);
        PionBytes *b16_hit = (PionBytes *)pion_bytes_new(16 * 1024 * 1024);
        assert((uintptr_t)b16_hit->data == p16_pin_addr);
        pion_rc_dec(b16_hit);
        pion_rt_trim();
        assert(pion_test_apple_addr_mapped(p16_pin_addr) == 0);

        size_t big20 = (size_t)20u << 20;
        PionString *s20 = (PionString *)pion_alloc_uninit(
            (uint32_t)(sizeof(PionString) + big20 + 1u), PION_TAG_STRING, NULL);
        s20->len = (int64_t)big20;
        memset(s20->data, 0x5A, big20);
        s20->data[big20] = '\0';
        assert(s20->data[big20 - 1] == 0x5A);
        pion_rc_dec(s20);
        uint64_t pre_trim_fp = pion_test_apple_phys_footprint();
        pion_rt_trim();
        uint64_t post_trim_fp = pion_test_apple_phys_footprint();
        assert(post_trim_fp <= pre_trim_fp + (2ULL << 20));
        assert(post_trim_fp <= base_fp + (4ULL << 20));
    }
    printf("[PASS] large_vm_reclaim_and_mt (Apple footprint delta=%.2f MiB across 20x 3..6 MiB rounds + trim drain)\n",
           (double)delta_fp / (1024.0 * 1024.0));
#else
    printf("[PASS] large_vm_reclaim_and_mt (300k Array + 600 KiB String/MT/take_bytes + 1.5 MiB fs_read)\n");
#endif

    (void)pion_world_fs_remove(w, sp);
    pion_rc_dec(sp);
    pion_rc_dec(w);
    free(fbuf);
    free(raw);
}

static void assert_all_zero_bytes(const uint8_t *p, size_t n) {
    for (size_t i = 0; i < n; i++) {
        if (p[i] != 0) {
            fprintf(stderr, "FAIL: non-zero byte 0x%02x at offset %zu of %zu\n", p[i], i, n);
            abort();
        }
    }
}

#if defined(__linux__) && !defined(PION_TEST_HAS_SAN)
static uint64_t pion_test_linux_rss_bytes(void) {
    FILE *f = fopen("/proc/self/statm", "r");
    if (!f) return 0;
    unsigned long size_p = 0, rss_p = 0;
    int ok = fscanf(f, "%lu %lu", &size_p, &rss_p);
    fclose(f);
    if (ok != 2) return 0;
    long ps = sysconf(_SC_PAGESIZE);
    return (uint64_t)rss_p * (uint64_t)(ps > 0 ? ps : 4096);
}
#endif

static void test_bytes_new_zero_page_and_dirty_recycle(void) {
    /* 1. Small, medium, cached-large, and uncached-large Bytes::new must all be zeroed. */
    const size_t sizes[] = { 64u, 8192u, 262144u, 524288u, 1048576u };
    for (size_t i = 0; i < sizeof(sizes) / sizeof(sizes[0]); i++) {
        PionBytes *b = (PionBytes *)pion_bytes_new((int64_t)sizes[i]);
        assert(b->len == (int64_t)sizes[i]);
        assert_all_zero_bytes(b->data, sizes[i]);
        memset(b->data, 0xCC, sizes[i]);
        pion_rc_dec(b);
    }

    /* 2. Dirty-slot recycle safety (exact size + best-fit <=1.5x partial/full tail reuse):
     *    reused cached dirty blocks MUST be zeroed across the entire requested length. */
    pion_rt_trim();
    const size_t m1 = 1024u * 1024u;
    const size_t m15 = 1536u * 1024u;
    PionBytes *b1 = (PionBytes *)pion_bytes_new((int64_t)m1);
    uint8_t *addr1 = b1->data;
    memset(b1->data, 0xA5, m1);
    pion_rc_dec(b1);

    PionBytes *b2 = (PionBytes *)pion_bytes_new((int64_t)m1);
#if defined(__APPLE__) && !defined(PION_TEST_HAS_SAN)
    assert(b2->data == addr1);
#else
    (void)addr1;
#endif
    assert_all_zero_bytes(b2->data, m1);
    pion_rc_dec(b2);

    /* Best-fit 1.5 MiB dirty -> 1.0 MiB hit -> 1.5 MiB hit: tail bytes [1.0..1.5 MiB)
     * were never touched by the 1.0 MiB allocation and MUST still be zeroed on re-acquire. */
    pion_rt_trim();
    PionBytes *b3 = (PionBytes *)pion_bytes_new((int64_t)m15);
    uint8_t *addr3 = b3->data;
    memset(b3->data, 0x5A, m15);
    pion_rc_dec(b3);

    PionBytes *b4 = (PionBytes *)pion_bytes_new((int64_t)m1);
#if defined(__APPLE__) && !defined(PION_TEST_HAS_SAN)
    assert(b4->data == addr3);
#endif
    assert_all_zero_bytes(b4->data, m1);
    memset(b4->data, 0x3C, m1);
    pion_rc_dec(b4);

    PionBytes *b5 = (PionBytes *)pion_bytes_new((int64_t)m15);
#if defined(__APPLE__) && !defined(PION_TEST_HAS_SAN)
    assert(b5->data == addr3);
#else
    (void)addr3;
#endif
    assert_all_zero_bytes(b5->data, m15);
    pion_rc_dec(b5);

    /* 3. Large Map (> PION_MED_MAX_BYTES backing) zero-page growth correctness,
     *    explicitly pre-seeding a dirty cached 512 KiB / 1 MiB slot so pion_map_grow
     *    is also tested against recycled dirty cache hits. */
    pion_rt_trim();
    PionBytes *dirty_m = (PionBytes *)pion_bytes_new(524288);
    memset(dirty_m->data, 0xFF, 524288);
    pion_rc_dec(dirty_m);
    void *big_m = pion_map_new(0);
    for (int64_t i = 0; i < 10000; i++) {
        void *k = pion_int_to_str(i);
        pion_map_set(big_m, k, i * 3 + 7);
        pion_rc_dec(k);
    }
    assert(pion_map_len(big_m) == 10000);
    for (int64_t i = 0; i < 10000; i++) {
        void *k = pion_int_to_str(i);
        assert(pion_map_has(big_m, k) == 1);
        assert(pion_map_get(big_m, k) == i * 3 + 7);
        pion_rc_dec(k);
    }
    for (int64_t i = 10000; i < 10100; i++) {
        void *k = pion_int_to_str(i);
        assert(pion_map_has(big_m, k) == 0);
        pion_rc_dec(k);
    }
    pion_rc_dec(big_m);

    /* 4. Fresh 64 MiB Bytes::new must stay on lazy OS zero pages (no eager 64 MiB memset
     *    dirtying physical RAM before writes). Fails on baseline where memset faults +64 MiB. */
    pion_rt_trim();
    const size_t big64 = (size_t)64u << 20;
#if defined(__APPLE__) && !defined(PION_TEST_HAS_SAN)
    uint64_t fp0 = pion_test_apple_phys_footprint();
#elif defined(__linux__) && !defined(PION_TEST_HAS_SAN)
    uint64_t rss0 = pion_test_linux_rss_bytes();
#endif
    PionBytes *b64 = (PionBytes *)pion_bytes_new((int64_t)big64);
    assert(b64->len == (int64_t)big64);
    for (size_t off = 0; off < big64; off += (1u << 20)) {
        assert(b64->data[off] == 0);
    }
    assert(b64->data[big64 - 1u] == 0);
#if defined(__APPLE__) && !defined(PION_TEST_HAS_SAN)
    uint64_t fp1 = pion_test_apple_phys_footprint();
    uint64_t delta64 = fp1 > fp0 ? (fp1 - fp0) : 0;
    assert(delta64 < (8ULL << 20));
    b64->data[0] = 0x77;
    b64->data[big64 - 1u] = 0x88;
    assert(b64->data[0] == 0x77 && b64->data[big64 - 1u] == 0x88);
    pion_rc_dec(b64);
    printf("[PASS] bytes_new_zero_page_and_dirty_recycle (64 MiB lazy zero-page footprint delta=%.2f MiB)\n",
           (double)delta64 / (1024.0 * 1024.0));
#elif defined(__linux__) && !defined(PION_TEST_HAS_SAN)
    uint64_t rss1 = pion_test_linux_rss_bytes();
    uint64_t delta64 = rss1 > rss0 ? (rss1 - rss0) : 0;
    assert(delta64 < (8ULL << 20));
    b64->data[0] = 0x77;
    b64->data[big64 - 1u] = 0x88;
    assert(b64->data[0] == 0x77 && b64->data[big64 - 1u] == 0x88);
    pion_rc_dec(b64);
    printf("[PASS] bytes_new_zero_page_and_dirty_recycle (64 MiB lazy zero-page RSS delta=%.2f MiB)\n",
           (double)delta64 / (1024.0 * 1024.0));
#else
    b64->data[0] = 0x77;
    b64->data[big64 - 1u] = 0x88;
    assert(b64->data[0] == 0x77 && b64->data[big64 - 1u] == 0x88);
    pion_rc_dec(b64);
    printf("[PASS] bytes_new_zero_page_and_dirty_recycle\n");
#endif
}

static void test_arr_new_zero_flag(void) {
    const int32_t ZFLAG = 0x40000000;
    /* 1. cap <= 0 with zero flag must stay empty (len == 0): only the inline
     * 8 B first slots (2 x 4 B, 1 x 8 B), or none for a 16 B flat element. */
    PionArray *a0 = (PionArray *)pion_arr_new(0, 4 | ZFLAG);
    assert(a0->len == 0 && a0->cap == 2 && a0->data == (int64_t *)(a0 + 1) && a0->elem_stride == 4 && a0->elem_is_obj == 0);
    pion_rc_dec(a0);
    PionArray *aneg = (PionArray *)pion_arr_new(-7, 0 | ZFLAG);
    assert(aneg->len == 0 && aneg->cap == 1 && aneg->data == (int64_t *)(aneg + 1) && aneg->elem_stride == 0 && aneg->elem_is_obj == 0);
    pion_rc_dec(aneg);
    PionArray *a16 = (PionArray *)pion_arr_new(0, 16 | ZFLAG);
    assert(a16->len == 0 && a16->cap == 0 && a16->data == NULL);
    pion_rc_dec(a16);

    /* 2. Small (slab), medium (<= 256 KiB), and large (> 256 KiB) dirty-recycle zeroing
     *    for 1B (flags=2), 4B (flags=4), 8B (flags=0), and 16B flat POD (flags=16). */
    const int32_t flag_cases[4] = { 2, 4, 0, 16 };
    const size_t strides[4] = { 1, 4, 8, 16 };
    const int64_t caps[3] = { 17, 4096, 131072 }; /* small, med, large (>256 KiB for 4B/8B/16B) */
    for (int fi = 0; fi < 4; fi++) {
        for (int ci = 0; ci < 3; ci++) {
            int64_t cap = caps[ci];
            if (fi == 0 && ci == 2) cap = 524288; /* > 256 KiB for 1B stride too */
            size_t nbytes = (size_t)cap * strides[fi];
            PionArray *dirty = (PionArray *)pion_arr_new(cap, flag_cases[fi]);
            assert(dirty->len == 0 && dirty->cap == cap && dirty->data != NULL);
            memset(dirty->data, 0xA5, nbytes);
            dirty->len = cap;
            pion_rc_dec(dirty);

            PionArray *z = (PionArray *)pion_arr_new(cap, flag_cases[fi] | ZFLAG);
            assert(z->len == cap && z->cap == cap && z->data != NULL);
            assert(z->elem_is_obj == 0);
            int32_t exp_stride = (flag_cases[fi] == 2) ? 1 : (flag_cases[fi] > 2 ? flag_cases[fi] : 0);
            assert(z->elem_stride == exp_stride);
            assert_all_zero_bytes((const uint8_t *)z->data, nbytes);
            pion_rc_dec(z);
        }
    }

    /* 3. Fresh 64 MiB 4B array (16M Ints) must stay on lazy OS zero pages (< 8 MiB RSS delta). */
    pion_rt_trim();
    const int64_t big16m = 16 * 1024 * 1024;
    const size_t big64 = (size_t)big16m * 4u;
#if defined(__APPLE__) && !defined(PION_TEST_HAS_SAN)
    uint64_t fp0 = pion_test_apple_phys_footprint();
#elif defined(__linux__) && !defined(PION_TEST_HAS_SAN)
    uint64_t rss0 = pion_test_linux_rss_bytes();
#endif
    PionArray *a64 = (PionArray *)pion_arr_new(big16m, 4 | ZFLAG);
    assert(a64->len == big16m && a64->cap == big16m && a64->elem_stride == 4 && a64->elem_is_obj == 0);
    const uint8_t *bp = (const uint8_t *)a64->data;
    for (size_t off = 0; off < big64; off += (1u << 20)) {
        assert(bp[off] == 0);
    }
    assert(bp[big64 - 1u] == 0);
#if defined(__APPLE__) && !defined(PION_TEST_HAS_SAN)
    uint64_t fp1 = pion_test_apple_phys_footprint();
    uint64_t delta64 = fp1 > fp0 ? (fp1 - fp0) : 0;
    assert(delta64 < (8ULL << 20));
    pion_rc_dec(a64);
    printf("[PASS] arr_new_zero_flag (64 MiB lazy zero-page footprint delta=%.2f MiB)\n",
           (double)delta64 / (1024.0 * 1024.0));
#elif defined(__linux__) && !defined(PION_TEST_HAS_SAN)
    uint64_t rss1 = pion_test_linux_rss_bytes();
    uint64_t delta64 = rss1 > rss0 ? (rss1 - rss0) : 0;
    assert(delta64 < (8ULL << 20));
    pion_rc_dec(a64);
    printf("[PASS] arr_new_zero_flag (64 MiB lazy zero-page RSS delta=%.2f MiB)\n",
           (double)delta64 / (1024.0 * 1024.0));
#else
    pion_rc_dec(a64);
    printf("[PASS] arr_new_zero_flag\n");
#endif
}


/* --- MT-local TLS map_hint: concurrent updates, ABA key recycle, arr_drop, freeze/Mutex --- */
typedef struct {
    int worker_id;
    void *shared_mutex_map;
    void *frozen_map;
    void *immortal_key;
    int64_t expected_sum;
    int64_t actual_sum;
} MtMapHintEnv;

static void mt_map_hint_worker(void *env_ptr) {
    MtMapHintEnv *e = (MtMapHintEnv *)env_ptr;
    void *m = pion_map_new(0);
    /* 1. Hit/update + miss/insert + grow across 128 distinct keys */
    int64_t sum = 0;
    for (int round = 0; round < 4; round++) {
        for (int i = 0; i < 128; i++) {
            char buf[32];
            int n = snprintf(buf, sizeof(buf), "w%d_k%d", e->worker_id, i);
            void *k = pion_str_from_cstr(buf, n);
            int64_t cur = 0;
            if (pion_map_try_get(m, k, &cur)) {
                pion_map_set(m, k, cur + (int64_t)(i + 1));
            } else {
                pion_map_set(m, k, (int64_t)(i + 1));
            }
            pion_rc_dec(k);
        }
    }
    /* Verify every key accumulated 4 * (i + 1) */
    for (int i = 0; i < 128; i++) {
        char buf[32];
        int n = snprintf(buf, sizeof(buf), "w%d_k%d", e->worker_id, i);
        void *k = pion_str_from_cstr(buf, n);
        int64_t cur = 0;
        assert(pion_map_try_get(m, k, &cur) == 1);
        assert(cur == (int64_t)(4 * (i + 1)));
        sum += cur;
        pion_rc_dec(k);
    }

    /* 1b. Concurrent MT has+get and get+set (same key & dup key) */
    for (int i = 0; i < 64; i++) {
        char buf[32];
        int n = snprintf(buf, sizeof(buf), "w%d_k%d", e->worker_id, i);
        void *k = pion_str_from_cstr(buf, n);
        void *kd = pion_str_from_cstr(buf, n);
        assert(pion_map_has(m, k) == 1);
        assert(pion_map_get(m, k) == (int64_t)(4 * (i + 1)));
        assert(pion_map_has(m, kd) == 1);
        assert(pion_map_get(m, kd) == (int64_t)(4 * (i + 1)));
        int64_t cur = 0;
        assert(pion_map_try_get(m, k, &cur) == 1);
        pion_map_set(m, k, cur + 10);
        assert(pion_map_has(m, k) == 1);
        assert(pion_map_get(m, k) == cur + 10);
        pion_rc_dec(kd);
        pion_rc_dec(k);
    }

    /* 1c. MT remove / rehash (grow) / clear invalidation right after hint populate */
    {
        void *mc = pion_map_new(0);
        int64_t v = 0;
        void *kr = pion_str_from_cstr("mt_rm_hint_key", 14);
        pion_map_set(mc, kr, 11);
        assert(pion_map_try_get(mc, kr, &v) == 1 && v == 11);
        pion_map_remove(mc, kr);
        assert(pion_map_try_get(mc, kr, &v) == 0);
        assert(pion_map_has(mc, kr) == 0);
        pion_map_set(mc, kr, 22);
        assert(pion_map_get(mc, kr) == 22);

        void *km = pion_str_from_cstr("mt_grow_miss_key", 16);
        assert(pion_map_try_get(mc, km, &v) == 0);
        for (int i = 0; i < 40; i++) {
            char gb[24];
            int gn = snprintf(gb, sizeof(gb), "g_%02d", i);
            void *gk = pion_str_from_cstr(gb, gn);
            pion_map_set(mc, gk, (int64_t)(100 + i));
            pion_rc_dec(gk);
        }
        assert(pion_map_try_get(mc, km, &v) == 0);
        pion_map_set(mc, km, 321);
        assert(pion_map_get(mc, km) == 321);

        assert(pion_map_try_get(mc, kr, &v) == 1 && v == 22);
        pion_map_clear(mc);
        assert(pion_map_try_get(mc, kr, &v) == 0);
        pion_map_set(mc, kr, 654);
        assert(pion_map_get(mc, kr) == 654);

        /* MT key drop invalidation without remove (distinct dup key dropped after hit) */
        void *kd_hit = pion_str_from_cstr("mt_rm_hint_key", 14);
        assert(pion_map_try_get(mc, kd_hit, &v) == 1 && v == 654);
        pion_rc_dec(kd_hit);
        void *k_other = pion_str_from_cstr("mt_other_key_1", 14);
        assert(pion_map_try_get(mc, k_other, &v) == 0);
        pion_map_set(mc, k_other, 888);
        assert(pion_map_get(mc, kr) == 654);
        assert(pion_map_get(mc, k_other) == 888);
        pion_rc_dec(k_other);
        pion_rc_dec(km);
        pion_rc_dec(kr);
        pion_rc_dec(mc);
    }

    /* 2. Key-free ABA stress via pion_rc_dec (cached key freed, slab slot reused by new key) */
    for (int i = 0; i < 64; i++) {
        char b1[24], b2[24];
        int n1 = snprintf(b1, sizeof(b1), "aba_a_%03d", i);
        int n2 = snprintf(b2, sizeof(b2), "aba_b_%03d", i);
        void *k1 = pion_str_from_cstr(b1, n1);
        pion_map_set(m, k1, 100 + i);
        int64_t out = 0;
        assert(pion_map_try_get(m, k1, &out) == 1 && out == 100 + i);
        /* Drop our ref and remove key so k1 is freed into local slab freelist */
        pion_map_remove(m, k1);
        pion_rc_dec(k1);
        /* Immediately probe another temp key, drop it without remove, then alloc k2 */
        void *k1b = pion_str_from_cstr(b1, n1);
        assert(pion_map_try_get(m, k1b, &out) == 0);
        pion_rc_dec(k1b);
        void *k2 = pion_str_from_cstr(b2, n2);
        pion_map_set(m, k2, 200 + i);
        assert(pion_map_try_get(m, k2, &out) == 1 && out == 200 + i);
        assert(pion_map_try_get(m, k2, &out) == 1 && out == 200 + i); /* cached hit */
        pion_rc_dec(k2);
    }

    /* 3. Key-free via pion_arr_drop / pion_arr_drop_mt fast loop */
    void *arr = pion_arr_new(4, 1);
    void *ka = pion_str_from_cstr("arr_key_alpha", 13);
    pion_arr_push(arr, (int64_t)(uintptr_t)ka);
    pion_rc_dec(ka); /* arr holds sole ref to ka */
    int64_t out_a = 0;
    assert(pion_map_try_get(m, ka, &out_a) == 0); /* caches (m, ka) in TLS map_hint */
    pion_rc_dec(arr); /* frees ka via pion_arr_drop / pion_arr_drop_mt */
    void *kb = pion_str_from_cstr("arr_key_bravo", 13);
    pion_map_set(m, kb, 777);
    assert(pion_map_try_get(m, kb, &out_a) == 1 && out_a == 777);
    pion_rc_dec(kb);

    /* 4. Immortal key + Int-keyed map + clear */
    int64_t iv = 0;
    pion_map_set(m, e->immortal_key, 42);
    assert(pion_map_try_get(m, e->immortal_key, &iv) == 1 && iv == 42);
    pion_map_set(m, e->immortal_key, 99);
    assert(pion_map_try_get(m, e->immortal_key, &iv) == 1 && iv == 99);
    pion_map_clear(m);
    assert(pion_map_try_get(m, e->immortal_key, &iv) == 0);

    void *im = pion_map_new_int(0);
    for (int64_t k = 1; k <= 64; k++) {
        int64_t v = 0;
        assert(pion_map_try_get(im, (void *)(uintptr_t)k, &v) == 0);
        pion_map_set(im, (void *)(uintptr_t)k, k * 10);
        assert(pion_map_try_get(im, (void *)(uintptr_t)k, &v) == 1 && v == k * 10);
        pion_map_set(im, (void *)(uintptr_t)k, k * 20);
        assert(pion_map_try_get(im, (void *)(uintptr_t)k, &v) == 1 && v == k * 20);
    }
    pion_rc_dec(im);

    /* 5. Concurrent reads on frozen map + locked mutations on Mutex[Map] (must never race) */
    for (int i = 0; i < 64; i++) {
        int64_t fv = 0;
        assert(pion_map_try_get(e->frozen_map, e->immortal_key, &fv) == 1 && fv == 12345);
        void *mm = (void *)(uintptr_t)pion_mutex_lock(e->shared_mutex_map);
        int64_t mv = 0;
        if (pion_map_try_get(mm, e->immortal_key, &mv)) {
            pion_map_set(mm, e->immortal_key, mv + 1);
        } else {
            pion_map_set(mm, e->immortal_key, 1);
        }
        pion_mutex_unlock(e->shared_mutex_map);
    }

    /* 6. Local map frozen after caching hint */
    void *m2 = pion_map_new(0);
    pion_map_set(m2, e->immortal_key, 555);
    assert(pion_map_try_get(m2, e->immortal_key, &iv) == 1 && iv == 555);
    pion_rc_freeze(m2);
    assert(pion_map_try_get(m2, e->immortal_key, &iv) == 1 && iv == 555);
    pion_rc_dec(m2);

    pion_rc_dec(m);
    e->actual_sum = sum;
}

static void test_mt_local_map_hint(void) {
    void *imm_k = pion_str_from_cstr("shared_imm_key", 14);
    pion_rc_immortalize(imm_k);

    void *frozen_m = pion_map_new(0);
    pion_map_set(frozen_m, imm_k, 12345);
    pion_rc_freeze(frozen_m);

    void *inner_m = pion_map_new(0);
    void *mu = pion_mutex_new((int64_t)(uintptr_t)inner_m, 1);
    pion_rc_dec(inner_m);

    MtMapHintEnv *envs[4];
    void *sc = pion_scope_begin();
    for (int i = 0; i < 4; i++) {
        envs[i] = (MtMapHintEnv *)pion_alloc((uint32_t)sizeof(MtMapHintEnv), PION_TAG_STRUCT, NULL);
        envs[i]->worker_id = i;
        envs[i]->shared_mutex_map = mu;
        envs[i]->frozen_map = frozen_m;
        envs[i]->immortal_key = imm_k;
        envs[i]->expected_sum = 4 * (128 * 129 / 2);
        envs[i]->actual_sum = 0;
        pion_scope_spawn(sc, mt_map_hint_worker, envs[i]);
    }
    pion_scope_end(sc);

    for (int i = 0; i < 4; i++) {
        assert(envs[i]->actual_sum == envs[i]->expected_sum);
        pion_rc_dec(envs[i]);
    }
    void *mm = (void *)(uintptr_t)pion_mutex_lock(mu);
    int64_t total = 0;
    assert(pion_map_try_get(mm, imm_k, &total) == 1 && total == 4 * 64);
    pion_mutex_unlock(mu);

    pion_rc_dec(mu);
    pion_rc_dec(frozen_m);
    /* MT immortalization never queued this key, and both maps are gone. */
    pion_destroy_obj(imm_k);
    printf("[PASS] mt_local_map_hint (4 threads: updates/ABA/arr_drop/int-key/frozen/Mutex)\n");
}

/* An element with a finalizer that an array drop frees gives its slot back to
 * the dropping thread's own free list: the next allocation of that size there
 * gets the slot again. */
static void arr_slot_home_fin(void *p) { (void)p; }

static void check_arr_drop_slot_home(void) {
    void *e = pion_alloc(96, PION_TAG_STRUCT, arr_slot_home_fin);
    uintptr_t old = (uintptr_t)e;
    void *arr = pion_arr_new(1, 1);
    pion_arr_push_owned(arr, (int64_t)(uintptr_t)e);
    pion_rc_dec(arr);
    void *again = pion_alloc(96, PION_TAG_STRUCT, NULL);
#if !defined(__SANITIZE_ADDRESS__) && !defined(PION_TEST_NO_SLAB)
#if defined(__has_feature)
#if !__has_feature(address_sanitizer)
    assert((uintptr_t)again == old);
#endif
#else
    assert((uintptr_t)again == old);
#endif
#endif
    (void)old;
    pion_rc_dec(again);
}

#ifdef _WIN32
static DWORD WINAPI mt_arr_drop_map_hint_thread(LPVOID arg) {
    (void)arg;
    assert(pion_mt_flag != 0u && pion_cur_tid() > 1u);
    check_map_hint_sibling_finalizer(1, 1);
    check_arr_drop_slot_home();
    return 0;
}
#else
static void *mt_arr_drop_map_hint_thread(void *arg) {
    (void)arg;
    assert(pion_mt_flag != 0u && pion_cur_tid() > 1u);
    check_map_hint_sibling_finalizer(1, 1);
    check_arr_drop_slot_home();
    return NULL;
}
#endif

/* Runs after MT mode is active on a fresh worker thread so non-Apple targets
 * hit pion_arr_drop_mt (and Apple hits pion_arr_drop's MT branch) when a
 * sibling finalizer repopulates tls->map_hint before a leaf key is freed. */
static void test_mt_arr_drop_map_hint_sibling_finalizer(void) {
    assert(pion_mt_flag != 0u);
#ifdef _WIN32
    HANDLE th = CreateThread(NULL, 0, mt_arr_drop_map_hint_thread, NULL, 0, NULL);
    assert(th != NULL);
    assert(WaitForSingleObject(th, INFINITE) == WAIT_OBJECT_0);
    CloseHandle(th);
#else
    pthread_t th;
    assert(pthread_create(&th, NULL, mt_arr_drop_map_hint_thread, NULL) == 0);
    assert(pthread_join(th, NULL) == 0);
#endif
    printf("[PASS] mt_arr_drop_map_hint_sibling_finalizer\n");
}

typedef struct {
    uint64_t tid1;
    uint64_t tid2;
    void *m1;
    void *k1;
    void *m2;
    void *k2;
    void *to_b;
    void *to_a;
} MtTaskSwitchHintEnv;

static void mt_task_switch_hint_a(void *arg) {
    MtTaskSwitchHintEnv *e = (MtTaskSwitchHintEnv *)arg;
    int64_t v = 0, msg = 0;
    /* Populate worker A's own map_hint before entering task tid1. */
    void *ma = pion_map_new(0);
    void *ka = pion_str_from_cstr("tsw_own_key_0001", 16);
    pion_map_set(ma, ka, 111);
    assert(pion_map_try_get(ma, ka, &v) == 1 && v == 111);

    /* Case 1: own -> tid1 -> cache (m1, k1) -> exit to own -> B removes k1 & grows m1 -> re-enter tid1. */
    pion_rc_set_tid(e->tid1);
    e->m1 = pion_map_new(0);
    e->k1 = pion_str_from_cstr("tsw_t1_key_00001", 16);
    pion_map_set(e->m1, e->k1, 42);
    assert(pion_map_try_get(e->m1, e->k1, &v) == 1 && v == 42);
    pion_rc_set_tid(0);

    assert(pion_chan_send(e->to_b, 1));
    assert(pion_chan_recv(e->to_a, &msg) && msg == 2);

    pion_rc_set_tid(e->tid1);
    v = -1;
    assert(pion_map_try_get(e->m1, e->k1, &v) == 0);
    assert(pion_map_has(e->m1, e->k1) == 0);
    pion_map_set(e->m1, e->k1, 99);
    assert(pion_map_get(e->m1, e->k1) == 99);

    /* Case 2: direct task switch tid1 -> tid2 -> own after caching (m2, k2) under tid1. */
    e->m2 = pion_map_new(0);
    e->k2 = pion_str_from_cstr("tsw_t1_key_00002", 16);
    pion_map_set(e->m2, e->k2, 77);
    assert(pion_map_try_get(e->m2, e->k2, &v) == 1 && v == 77);
    pion_rc_set_tid(e->tid2);
    void *m_t2 = pion_map_new(0);
    void *k_t2 = pion_str_from_cstr("tsw_t2_key_00001", 16);
    pion_map_set(m_t2, k_t2, 55);
    assert(pion_map_try_get(m_t2, k_t2, &v) == 1 && v == 55);
    pion_rc_dec(k_t2);
    pion_rc_dec(m_t2);
    pion_rc_set_tid(0);

    assert(pion_chan_send(e->to_b, 3));
    assert(pion_chan_recv(e->to_a, &msg) && msg == 4);

    /* Re-enter tid1: verify B's remove+grow of m2 is seen and clean up tid1 objects. */
    pion_rc_set_tid(e->tid1);
    v = -1;
    assert(pion_map_try_get(e->m2, e->k2, &v) == 0);
    pion_rc_dec(e->k2);
    pion_rc_dec(e->m2);
    pion_rc_dec(e->k1);
    pion_rc_dec(e->m1);
    pion_rc_set_tid(0);

    assert(pion_map_try_get(ma, ka, &v) == 1 && v == 111);
    pion_rc_dec(ka);
    pion_rc_dec(ma);
}

static void mt_task_switch_hint_b(void *arg) {
    MtTaskSwitchHintEnv *e = (MtTaskSwitchHintEnv *)arg;
    int64_t msg = 0;
    assert(pion_chan_recv(e->to_b, &msg) && msg == 1);
    pion_rc_set_tid(e->tid1);
    pion_map_remove(e->m1, e->k1);
    for (int i = 0; i < 24; i++) {
        char buf[24];
        int n = snprintf(buf, sizeof(buf), "tsw_grow_a_%02d", i);
        void *gk = pion_str_from_cstr(buf, n);
        pion_map_set(e->m1, gk, (int64_t)(200 + i));
        pion_rc_dec(gk);
    }
    pion_rc_set_tid(0);
    assert(pion_chan_send(e->to_a, 2));

    assert(pion_chan_recv(e->to_b, &msg) && msg == 3);
    pion_rc_set_tid(e->tid1);
    pion_map_remove(e->m2, e->k2);
    for (int i = 0; i < 24; i++) {
        char buf[24];
        int n = snprintf(buf, sizeof(buf), "tsw_grow_b_%02d", i);
        void *gk = pion_str_from_cstr(buf, n);
        pion_map_set(e->m2, gk, (int64_t)(300 + i));
        pion_rc_dec(gk);
    }
    pion_rc_set_tid(0);
    assert(pion_chan_send(e->to_a, 4));
}

static void test_mt_map_hint_task_switch(void) {
    MtTaskSwitchHintEnv *env = (MtTaskSwitchHintEnv *)pion_alloc(
        (uint32_t)sizeof(MtTaskSwitchHintEnv), PION_TAG_STRUCT, NULL);
    memset(env, 0, sizeof(*env));
    env->tid1 = pion_rc_new_tid();
    env->tid2 = pion_rc_new_tid();
    env->to_b = pion_chan_new(1, 0);
    env->to_a = pion_chan_new(1, 0);
    void *sc = pion_scope_begin();
    pion_scope_spawn(sc, mt_task_switch_hint_a, env);
    pion_scope_spawn(sc, mt_task_switch_hint_b, env);
    pion_scope_end(sc);
    pion_rc_dec(env->to_a);
    pion_rc_dec(env->to_b);
    pion_rc_dec(env);
    printf("[PASS] mt_map_hint_task_switch (pion_rc_set_tid exit/re-enter/direct switch invalidation)\n");
}

#ifdef _WIN32
typedef HANDLE CtxOptTestThread;
#define CTX_OPT_THREAD_RET DWORD WINAPI
#define CTX_OPT_THREAD_ARG LPVOID
#define CTX_OPT_THREAD_ZERO 0
static CtxOptTestThread ctx_opt_spawn(DWORD (WINAPI *fn)(LPVOID), void *arg) {
    HANDLE th = CreateThread(NULL, 0, fn, arg, 0, NULL);
    assert(th != NULL);
    return th;
}
static void ctx_opt_join(CtxOptTestThread th) {
    assert(WaitForSingleObject(th, INFINITE) == WAIT_OBJECT_0);
    CloseHandle(th);
}
static void ctx_opt_yield(void) { SwitchToThread(); }
#else
typedef pthread_t CtxOptTestThread;
#define CTX_OPT_THREAD_RET void *
#define CTX_OPT_THREAD_ARG void *
#define CTX_OPT_THREAD_ZERO NULL
static CtxOptTestThread ctx_opt_spawn(void *(*fn)(void *), void *arg) {
    pthread_t th;
    assert(pthread_create(&th, NULL, fn, arg) == 0);
    return th;
}
static void ctx_opt_join(CtxOptTestThread th) {
    assert(pthread_join(th, NULL) == 0);
}
static void ctx_opt_yield(void) { sched_yield(); }
#endif

#if !defined(__SANITIZE_ADDRESS__) && !defined(PION_TEST_NO_SLAB)
#if defined(__has_feature)
#if !__has_feature(address_sanitizer)
#define CTX_OPT_ASSERT_SLAB_REUSE(a, b) assert((uintptr_t)(a) == (uintptr_t)(b))
#else
#define CTX_OPT_ASSERT_SLAB_REUSE(a, b) do { (void)(a); (void)(b); } while (0)
#endif
#else
#define CTX_OPT_ASSERT_SLAB_REUSE(a, b) assert((uintptr_t)(a) == (uintptr_t)(b))
#endif
#else
#define CTX_OPT_ASSERT_SLAB_REUSE(a, b) do { (void)(a); (void)(b); } while (0)
#endif

static _Atomic int64_t g_ctx_opt_drops = 0;

static void ctx_opt_count_drop(void *p) {
    (void)p;
    atomic_fetch_add_explicit(&g_ctx_opt_drops, 1, memory_order_relaxed);
}

typedef struct {
    int kind;
    void *frozen;
} CtxOptColdBoxEnv;

static CTX_OPT_THREAD_RET ctx_opt_cold_box_worker(CTX_OPT_THREAD_ARG arg) {
    CtxOptColdBoxEnv *e = (CtxOptColdBoxEnv *)arg;
    uint64_t fz_u = (uint64_t)(uintptr_t)e->frozen;
    uint64_t imm_u = (uint64_t)(uintptr_t)kImmortalHello;
    uint64_t *b = NULL;
    /* First Pion call on a cold thread (tls->slab == NULL) must be pion_box2_r. */
    switch (e->kind) {
    case 0:
        b = (uint64_t *)pion_box2_r(0x1111ULL, 0x2222ULL, PION_TAG_STRUCT);
        assert(b[0] == 0x1111ULL && b[1] == 0x2222ULL);
        assert(TEST_HDR(b)->type_tag == PION_TAG_STRUCT);
        assert(TEST_HDR(b)->owner_tid == (uint32_t)pion_cur_tid());
        pion_rc_dec(b);
        break;
    case 1:
        b = (uint64_t *)pion_box2_r(fz_u, 0ULL, PION_TAG_CLOSURE | (3u << 4) | (3u << 9));
        assert(b[0] == fz_u && b[1] == 0ULL);
        assert(atomic_load(&TEST_HDR(e->frozen)->shared_rc) >= 2u);
        pion_rc_dec(b);
        break;
    case 2:
        b = (uint64_t *)pion_box2_r(0ULL, imm_u, PION_TAG_CLOSURE | (3u << 4) | (3u << 9));
        assert(b[0] == 0ULL && b[1] == imm_u && pion_str_len(kImmortalHello) == 14);
        pion_rc_dec(b);
        break;
    case 3:
        b = (uint64_t *)pion_box2_r(fz_u, imm_u, PION_TAG_CLOSURE | (3u << 4) | (3u << 9));
        assert(b[0] == fz_u && b[1] == imm_u);
        assert(atomic_load(&TEST_HDR(e->frozen)->shared_rc) >= 2u);
        pion_rc_dec(b);
        break;
    case 4:
        /* rc != 0 with dm == 0: caller releases the retained frozen ref. */
        b = (uint64_t *)pion_box2_r(fz_u, imm_u, PION_TAG_CLOSURE | (3u << 9));
        assert(b[0] == fz_u && b[1] == imm_u);
        assert(atomic_load(&TEST_HDR(e->frozen)->shared_rc) >= 2u);
        pion_rc_dec(e->frozen);
        pion_rc_dec(b);
        break;
    default:
        assert(0);
    }
    assert(pion_cur_tid() > 1u);

    /* Warm pion_box2_r fast path (rc == 0 and rc != 0) + empty-freelist fallback. */
    void *owned = pion_str_from_cstr("ctx_opt_owned_leaf_00001", 24);
    uint64_t own_u = (uint64_t)(uintptr_t)owned;
    uint64_t *bw_rc = (uint64_t *)pion_box2_r(own_u, fz_u, PION_TAG_CLOSURE | (3u << 4) | (3u << 9));
    assert(bw_rc[0] == own_u && bw_rc[1] == fz_u);
    assert(TEST_HDR(owned)->local_rc == 2u);
    pion_rc_dec(bw_rc);
    assert(TEST_HDR(owned)->local_rc == 1u);
    uint64_t *bw_mv = (uint64_t *)pion_box2_r(own_u, 0x3333ULL, PION_TAG_CLOSURE | (1u << 4));
    assert(bw_mv[0] == own_u && bw_mv[1] == 0x3333ULL);
    pion_rc_dec(bw_mv);

    pion_rt_trim_thread();
    uint64_t *be_rc0 = (uint64_t *)pion_box2_r(0x4444ULL, 0x5555ULL, PION_TAG_STRUCT);
    assert(be_rc0[0] == 0x4444ULL && be_rc0[1] == 0x5555ULL);
    pion_rc_dec(be_rc0);
    uint64_t *be_rc1 = (uint64_t *)pion_box2_r(fz_u, imm_u, PION_TAG_CLOSURE | (3u << 4) | (3u << 9));
    assert(be_rc1[0] == fz_u && be_rc1[1] == imm_u);
    pion_rc_dec(be_rc1);
    pion_rt_trim_thread();
    return CTX_OPT_THREAD_ZERO;
}

static void ctx_opt_check_map_hint_aba(void) {
    void *m = pion_map_new(0);
    void *k_stored = pion_str_from_cstr("ctx_opt_aba_key_alpha_01", 24);
    assert(!(TEST_HDR(k_stored)->flags & PION_FLAG_IMMORTAL) && TEST_HDR(k_stored)->drop_fn == NULL);
    pion_map_set(m, k_stored, 111);

    /* (a) pion_rc_dec leaf recycle must invalidate tls->map_hint. */
    void *k1 = pion_str_from_cstr("ctx_opt_aba_key_alpha_01", 24);
    assert(k1 != k_stored && !(TEST_HDR(k1)->flags & PION_FLAG_IMMORTAL) && TEST_HDR(k1)->drop_fn == NULL);
    int64_t out = 0;
    assert(pion_map_try_get(m, k1, &out) == 1 && out == 111);
    uintptr_t a1 = (uintptr_t)k1;
    pion_rc_dec(k1);
    void *k2 = pion_str_from_cstr("ctx_opt_aba_key_bravo_02", 24);
    CTX_OPT_ASSERT_SLAB_REUSE(k2, a1);
    out = -1;
    assert(pion_map_try_get(m, k2, &out) == 0);
    pion_rc_dec(k2);

    /* (b) Direct pion_rc_dec_mask leaf recycle must invalidate tls->map_hint. */
    void *k3 = pion_str_from_cstr("ctx_opt_aba_key_alpha_01", 24);
    assert(k3 != k_stored && TEST_HDR(k3)->drop_fn == NULL);
    assert(pion_map_try_get(m, k3, &out) == 1 && out == 111);
    uintptr_t a3 = (uintptr_t)k3;
    void *slots[2] = { k3, NULL };
    pion_rc_dec_mask(slots, 0x1ULL);
    void *k4 = pion_str_from_cstr("ctx_opt_aba_key_charl_03", 24);
    CTX_OPT_ASSERT_SLAB_REUSE(k4, a3);
    out = -1;
    assert(pion_map_try_get(m, k4, &out) == 0);
    pion_rc_dec(k4);

    /* (c) Box drop mask (pion_destroy_tls -> pion_rc_mask_tls) leaf recycle. */
    void *k5 = pion_str_from_cstr("ctx_opt_aba_key_alpha_01", 24);
    assert(k5 != k_stored && TEST_HDR(k5)->drop_fn == NULL);
    void *bx = pion_box2_r((uint64_t)(uintptr_t)k5, 0ULL, PION_TAG_CLOSURE | (1u << 4));
    assert(pion_map_try_get(m, k5, &out) == 1 && out == 111);
    uintptr_t a5 = (uintptr_t)k5;
    pion_rc_dec(bx);
    void *k6 = pion_str_from_cstr("ctx_opt_aba_key_delta_04", 24);
    CTX_OPT_ASSERT_SLAB_REUSE(k6, a5);
    out = -1;
    assert(pion_map_try_get(m, k6, &out) == 0);
    pion_rc_dec(k6);

    pion_rc_dec(m);
    pion_rc_dec(k_stored);
}

static CTX_OPT_THREAD_RET ctx_opt_map_hint_aba_worker(CTX_OPT_THREAD_ARG arg) {
    (void)arg;
    ctx_opt_check_map_hint_aba();
    pion_rt_trim_thread();
    return CTX_OPT_THREAD_ZERO;
}

typedef struct {
    _Atomic int phase;
} CtxOptTrimEnv;

static CTX_OPT_THREAD_RET ctx_opt_trim_leaf_worker(CTX_OPT_THREAD_ARG arg) {
    CtxOptTrimEnv *e = (CtxOptTrimEnv *)arg;
    void *leaves[64];
    void *mslots[16];
    void *boxes[16];
    for (int i = 0; i < 64; i++) {
        leaves[i] = pion_alloc_uninit(16, PION_TAG_STRUCT, NULL);
        ((uint64_t *)leaves[i])[0] = (uint64_t)i;
    }
    for (int i = 0; i < 16; i++) {
        mslots[i] = pion_alloc_uninit(16, PION_TAG_STRUCT, NULL);
        ((uint64_t *)mslots[i])[0] = (uint64_t)(100 + i);
        void *c = pion_alloc_uninit(16, PION_TAG_STRUCT, NULL);
        ((uint64_t *)c)[0] = (uint64_t)(200 + i);
        boxes[i] = pion_box2_r((uint64_t)(uintptr_t)c, (uint64_t)i, PION_TAG_CLOSURE | (1u << 4));
    }

    /* Wait for main thread to call pion_rt_trim(), setting this thread's trim_pending. */
    atomic_store_explicit(&e->phase, 1, memory_order_release);
    while (atomic_load_explicit(&e->phase, memory_order_acquire) < 2) ctx_opt_yield();

    for (int i = 0; i < 64; i++) {
        assert(((uint64_t *)leaves[i])[0] == (uint64_t)i);
        pion_rc_dec(leaves[i]);
    }
    for (int i = 0; i < 16; i++) assert(((uint64_t *)mslots[i])[0] == (uint64_t)(100 + i));
    pion_rc_dec_mask(mslots, 0xFFFFULL);
    for (int i = 0; i < 16; i++) {
        uint64_t *bp = (uint64_t *)boxes[i];
        assert(bp[1] == (uint64_t)i && ((uint64_t *)(uintptr_t)bp[0])[0] == (uint64_t)(200 + i));
        pion_rc_dec(boxes[i]);
    }

    /* Concurrent leaf alloc/dec/dec_mask while main thread trims repeatedly. */
    for (int round = 0; round < 64; round++) {
        void *batch[8];
        for (int j = 0; j < 8; j++) {
            batch[j] = pion_alloc_uninit(24, PION_TAG_STRUCT, NULL);
            ((uint64_t *)batch[j])[0] = (uint64_t)(round * 8 + j);
        }
        for (int j = 0; j < 4; j++) {
            assert(((uint64_t *)batch[j])[0] == (uint64_t)(round * 8 + j));
            pion_rc_dec(batch[j]);
        }
        for (int j = 4; j < 8; j++) {
            assert(((uint64_t *)batch[j])[0] == (uint64_t)(round * 8 + j));
        }
        pion_rc_dec_mask(batch, 0xF0ULL);
        void *b = pion_box2_r((uint64_t)round, 0ULL, PION_TAG_STRUCT);
        assert(((uint64_t *)b)[0] == (uint64_t)round);
        pion_rc_dec(b);
        if ((round & 7) == 7) pion_rt_trim_thread();
    }
    pion_rt_trim_thread();
    atomic_store_explicit(&e->phase, 3, memory_order_release);
    return CTX_OPT_THREAD_ZERO;
}

typedef struct {
    uint64_t task_tid;
    void *frozen;
    void *b_rc0;
    void *b_rc_own;
    void *b_rc_frz;
    void *leaf_dec;
    void *leaf_mask;
    void *map;
    void *map_key;
} CtxOptMigrateEnv;

static CTX_OPT_THREAD_RET ctx_opt_migrate_producer(CTX_OPT_THREAD_ARG arg) {
    CtxOptMigrateEnv *e = (CtxOptMigrateEnv *)arg;
    e->task_tid = pion_rc_new_tid();
    pion_rc_set_tid(e->task_tid);
    uint32_t tid32 = (uint32_t)e->task_tid;

    e->map = pion_map_new(0);
    e->map_key = pion_str_from_cstr("ctx_opt_mig_key_alpha_01", 24);
    pion_map_set(e->map, e->map_key, 222);

    e->leaf_dec = pion_str_from_cstr("ctx_opt_mig_key_alpha_01", 24);
    e->leaf_mask = pion_str_from_cstr("ctx_opt_mig_key_alpha_01", 24);
    e->b_rc0 = pion_box2_r(0xAAA1ULL, 0xBBB2ULL, PION_TAG_STRUCT);
    e->b_rc_own = pion_box2_r((uint64_t)(uintptr_t)e->leaf_dec, (uint64_t)(uintptr_t)kImmortalHello,
                              PION_TAG_CLOSURE | (3u << 4) | (3u << 9));
    e->b_rc_frz = pion_box2_r((uint64_t)(uintptr_t)e->frozen, 0ULL,
                              PION_TAG_CLOSURE | (3u << 4) | (3u << 9));
    assert(TEST_HDR(e->b_rc0)->owner_tid == tid32);
    assert(TEST_HDR(e->b_rc_own)->owner_tid == tid32);
    assert(TEST_HDR(e->b_rc_frz)->owner_tid == tid32);
    assert(TEST_HDR(e->leaf_dec)->owner_tid == tid32);
    assert(TEST_HDR(e->leaf_mask)->owner_tid == tid32);
    assert(TEST_HDR(e->leaf_dec)->local_rc == 2u);

    pion_rc_set_tid(0);
    pion_rt_trim_thread();
    return CTX_OPT_THREAD_ZERO;
}

static CTX_OPT_THREAD_RET ctx_opt_migrate_consumer(CTX_OPT_THREAD_ARG arg) {
    CtxOptMigrateEnv *e = (CtxOptMigrateEnv *)arg;
    uint32_t tid32 = (uint32_t)e->task_tid;
    pion_rc_set_tid(e->task_tid);

    /* Cold thread with migrated task tid calls pion_box2_r (rc != 0 and rc == 0). */
    uint64_t *b_cold = (uint64_t *)pion_box2_r((uint64_t)(uintptr_t)e->leaf_mask,
                                               (uint64_t)(uintptr_t)e->frozen,
                                               PION_TAG_CLOSURE | (3u << 4) | (3u << 9));
    assert(TEST_HDR(b_cold)->owner_tid == tid32);
    assert(TEST_HDR(e->leaf_mask)->local_rc == 2u);
    uint64_t *b_warm = (uint64_t *)pion_box2_r(0xCCC3ULL, 0xDDD4ULL, PION_TAG_STRUCT);
    assert(TEST_HDR(b_warm)->owner_tid == tid32);
    assert(b_warm[0] == 0xCCC3ULL && b_warm[1] == 0xDDD4ULL);
    assert(((uint64_t *)e->b_rc0)[0] == 0xAAA1ULL && ((uint64_t *)e->b_rc0)[1] == 0xBBB2ULL);

    pion_rc_dec(b_cold);
    pion_rc_dec(b_warm);
    pion_rc_dec(e->b_rc0);
    pion_rc_dec(e->b_rc_own);
    pion_rc_dec(e->b_rc_frz);
    assert(TEST_HDR(e->leaf_dec)->local_rc == 1u);
    assert(TEST_HDR(e->leaf_mask)->local_rc == 1u);

    int64_t out = 0;
    assert(pion_map_try_get(e->map, e->leaf_dec, &out) == 1 && out == 222);
    uintptr_t a_dec = (uintptr_t)e->leaf_dec;
    pion_rc_dec(e->leaf_dec);
    void *r1 = pion_str_from_cstr("ctx_opt_mig_key_bravo_02", 24);
    CTX_OPT_ASSERT_SLAB_REUSE(r1, a_dec);
    out = -1;
    assert(pion_map_try_get(e->map, r1, &out) == 0);
    pion_rc_dec(r1);

    assert(pion_map_try_get(e->map, e->leaf_mask, &out) == 1 && out == 222);
    uintptr_t a_mask = (uintptr_t)e->leaf_mask;
    void *ms[2] = { e->leaf_mask, NULL };
    pion_rc_dec_mask(ms, 0x1ULL);
    void *r2 = pion_str_from_cstr("ctx_opt_mig_key_charl_03", 24);
    CTX_OPT_ASSERT_SLAB_REUSE(r2, a_mask);
    out = -1;
    assert(pion_map_try_get(e->map, r2, &out) == 0);
    pion_rc_dec(r2);

    pion_rc_dec(e->map);
    pion_rc_dec(e->map_key);
    pion_rc_set_tid(0);
    pion_rt_trim_thread();
    return CTX_OPT_THREAD_ZERO;
}

static void test_mt_ctx_opt_box_and_leaf_dec(void) {
    assert(pion_mt_flag != 0u);
    pion_rt_trim_thread();
    pion_rt_trim();
    int64_t st0[10] = {0}, st1[10] = {0};
    pion_rt_allocator_stats(st0, 10);

    atomic_store(&g_ctx_opt_drops, 0);
    void *fz = pion_alloc(16, PION_TAG_STRUCT, ctx_opt_count_drop);
    pion_rc_freeze(fz);
    uint32_t s0 = atomic_load(&TEST_HDR(fz)->shared_rc);

    /* 1. Cold threads whose first Pion call is pion_box2_r (rc == 0 and rc != 0). */
    CtxOptColdBoxEnv cold_envs[5];
    CtxOptTestThread cold_ths[5];
    for (int i = 0; i < 5; i++) {
        cold_envs[i].kind = i;
        cold_envs[i].frozen = fz;
        cold_ths[i] = ctx_opt_spawn(ctx_opt_cold_box_worker, &cold_envs[i]);
    }
    for (int i = 0; i < 5; i++) ctx_opt_join(cold_ths[i]);
    assert(atomic_load(&TEST_HDR(fz)->shared_rc) == s0 && atomic_load(&g_ctx_opt_drops) == 0);

    /* 2. MT pion_rc_dec & pion_rc_dec_mask leaf recycle invalidates tls->map_hint. */
    CtxOptTestThread aba_th = ctx_opt_spawn(ctx_opt_map_hint_aba_worker, NULL);
    ctx_opt_join(aba_th);

    /* 3. trim_pending set + concurrent trim while releasing MT leaf objects. */
    CtxOptTrimEnv trim_env;
    atomic_init(&trim_env.phase, 0);
    CtxOptTestThread trim_th = ctx_opt_spawn(ctx_opt_trim_leaf_worker, &trim_env);
    while (atomic_load_explicit(&trim_env.phase, memory_order_acquire) < 1) ctx_opt_yield();
    pion_rt_trim();
    atomic_store_explicit(&trim_env.phase, 2, memory_order_release);
    while (atomic_load_explicit(&trim_env.phase, memory_order_acquire) < 3) {
        pion_rt_trim();
        pion_rt_trim_thread();
        ctx_opt_yield();
    }
    ctx_opt_join(trim_th);

    /* 4. Migrated task (pion_rc_new_tid / pion_rc_set_tid) across threads. */
    CtxOptMigrateEnv mig_env;
    memset(&mig_env, 0, sizeof(mig_env));
    mig_env.frozen = fz;
    CtxOptTestThread prod_th = ctx_opt_spawn(ctx_opt_migrate_producer, &mig_env);
    ctx_opt_join(prod_th);
    CtxOptTestThread cons_th = ctx_opt_spawn(ctx_opt_migrate_consumer, &mig_env);
    ctx_opt_join(cons_th);
    assert(atomic_load(&TEST_HDR(fz)->shared_rc) == s0 && atomic_load(&g_ctx_opt_drops) == 0);

    /* 5. Clean up and verify live_objects delta is strictly zero. */
    pion_rc_dec(fz);
    assert(atomic_load(&g_ctx_opt_drops) == 1);
    pion_rt_trim_thread();
    pion_rt_trim();
    pion_rt_allocator_stats(st1, 10);
    assert(st1[9] == st0[9]);
    printf("[PASS] mt_ctx_opt_box_and_leaf_dec (cold box2_r/map_hint ABA/trim_pending/migrate tid/live_objects=%" PRId64 ")\n",
           st1[9]);
}

#ifndef _WIN32
typedef struct {
    const char *path;
    const char *pat;
    _Atomic int stop;
} ZcGrowWriterCtx;

static void *zc_grow_writer_thread(void *arg) {
    ZcGrowWriterCtx *ctx = (ZcGrowWriterCtx *)arg;
    const size_t lens[4] = { 64, 8192, 17, 4097 };
    unsigned idx = 0;
    while (!atomic_load_explicit(&ctx->stop, memory_order_acquire)) {
        int fd = open(ctx->path, O_WRONLY | O_CREAT, 0644);
        if (fd >= 0) {
            size_t want = lens[idx++ & 3u];
            if (ftruncate(fd, 0) == 0 && want > 0) {
                ssize_t wr = write(fd, ctx->pat, want);
                (void)wr;
            }
            close(fd);
        }
    }
    return NULL;
}
#endif

#ifndef _WIN32
typedef struct {
    void *ch;
    void *msg;
    _Atomic int ready;
    int32_t rc;
} ZcBlockedSendCtx;

static void *zc_blocked_send_thread(void *arg) {
    ZcBlockedSendCtx *ctx = (ZcBlockedSendCtx *)arg;
    atomic_store_explicit(&ctx->ready, 1, memory_order_release);
    ctx->rc = pion_chan_send(ctx->ch, (int64_t)(uintptr_t)ctx->msg);
    return NULL;
}
#endif

#ifdef PION_TEST_SCOPE_REAP_HOOK
extern void (*pion_test_read_hook)(int fd);
static char g_grow_path[512];
static int g_grow_start, g_grow_reads;

/* Bytes [from, to) of the pattern. */
static void grow_append(const char *mode, int from, int to) {
    FILE *f = fopen(g_grow_path, mode);
    assert(f != NULL);
    for (int i = from; i < to; i++) assert(fputc('!' + i % 90, f) != EOF);
    assert(fclose(f) == 0);
}

/* First read: the offset is moved, as if shared with a descriptor that has
 * already read g_grow_start bytes. Second read: the file has grown. */
static void grow_before_read(int fd) {
    if (g_grow_reads == 0) assert(lseek(fd, g_grow_start, SEEK_SET) == g_grow_start);
    if (g_grow_reads == 1) grow_append("ab", 200, 400);
    g_grow_reads++;
}
#endif

static void test_zero_copy_fs_read_and_chan_closed(int argc, char **argv) {
    void *w = pion_world_init(argc, argv);
    char dir[440], fpath[512];
    snprintf(dir, sizeof(dir), "%s/pion_zc_read_%d", pion_test_tmpdir(), pion_test_getpid());
    void *s_dir = pion_str_from_cstr(dir, -1);
    assert(pion_world_fs_mkdir_p(w, s_dir) == 1);

    /* Boundary + multi-MiB regular-file zero-copy fs_read / fs_read_bytes */
    const size_t sizes[] = { 1, 7, 4095, 4096, 4097, 2 * 1024 * 1024 + 137 };
    for (size_t si = 0; si < sizeof(sizes) / sizeof(sizes[0]); si++) {
        size_t sz = sizes[si];
        snprintf(fpath, sizeof(fpath), "%s/f_%zu.dat", dir, sz);
        char *raw = (char *)malloc(sz);
        assert(raw != NULL);
        for (size_t i = 0; i < sz; i++) {
            raw[i] = (char)('A' + ((i * 131 + si * 17) % 26));
        }
        FILE *fp = fopen(fpath, "wb");
        assert(fp != NULL);
        assert(fwrite(raw, 1, sz, fp) == sz);
        fclose(fp);

        void *s_path = pion_str_from_cstr(fpath, -1);
        int32_t st_s = 0;
        PionString *rs = (PionString *)pion_world_fs_read_strict(w, s_path, 0, &st_s);
        assert(st_s == 1 && rs != NULL);
        assert((size_t)rs->len == sz);
        assert(rs->data[sz] == '\0');
        assert(memcmp(rs->data, raw, sz) == 0);

        /* Verify pion_str_slice fast path on small & large strings */
        PionString *sl0 = (PionString *)pion_str_slice(rs, 0, (int64_t)sz);
        assert((size_t)sl0->len == sz && sl0->data[sz] == '\0' && memcmp(sl0->data, raw, sz) == 0);
        PionString *sl_e = (PionString *)pion_str_slice(rs, (int64_t)sz, (int64_t)sz);
        assert(sl_e->len == 0 && sl_e->data[0] == '\0');
        if (sz >= 7) {
            PionString *sl_m = (PionString *)pion_str_slice(rs, 2, 6);
            assert(sl_m->len == 4 && sl_m->data[4] == '\0' && memcmp(sl_m->data, raw + 2, 4) == 0);
            pion_rc_dec(sl_m);
        }
        pion_rc_dec(sl0);
        pion_rc_dec(sl_e);
        pion_rc_dec(rs);

        int32_t st_b = 0;
        PionBytes *rb = (PionBytes *)pion_world_fs_read_strict(w, s_path, 1, &st_b);
        assert(st_b == 1 && rb != NULL);
        assert((size_t)rb->len == sz);
        assert(memcmp(rb->data, raw, sz) == 0);
        pion_rc_dec(rb);

        assert(pion_world_fs_remove(w, s_path) == 1);
        pion_rc_dec(s_path);
        free(raw);
    }


    /* Concurrent grow/truncate stress exercising both EOF-probe growth fallback
     * (pion_read_fd_all) and early-EOF shrink copy under O2/ASan/TSan. */
    {
        char spath[512];
        snprintf(spath, sizeof(spath), "%s/grow_trunc.dat", dir);
        char pat[8192];
        for (size_t i = 0; i < sizeof(pat); i++) pat[i] = (char)('a' + (i % 26));
        FILE *init_fp = fopen(spath, "wb");
        assert(init_fp != NULL);
        assert(fwrite(pat, 1, 1024, init_fp) == 1024);
        fclose(init_fp);

        void *s_spath = pion_str_from_cstr(spath, -1);
#ifndef _WIN32
        ZcGrowWriterCtx gctx = { spath, pat, 0 };
        pthread_t wt;
        assert(pthread_create(&wt, NULL, zc_grow_writer_thread, &gctx) == 0);
        for (int iter = 0; iter < 400; iter++) {
            int32_t st = 0;
            if ((iter & 1) == 0) {
                PionString *ms = (PionString *)pion_world_fs_read_strict(w, s_spath, 0, &st);
                assert(st == 1 && ms != NULL && (size_t)ms->len <= sizeof(pat));
                assert(ms->data[ms->len] == '\0');
                if (ms->len > 0) assert(memcmp(ms->data, pat, (size_t)ms->len) == 0);
                pion_rc_dec(ms);
            } else {
                PionBytes *mb = (PionBytes *)pion_world_fs_read_strict(w, s_spath, 1, &st);
                assert(st == 1 && mb != NULL && (size_t)mb->len <= sizeof(pat));
                if (mb->len > 0) assert(memcmp(mb->data, pat, (size_t)mb->len) == 0);
                pion_rc_dec(mb);
            }
        }
        atomic_store_explicit(&gctx.stop, 1, memory_order_release);
        assert(pthread_join(wt, NULL) == 0);
#endif
        const size_t mut_sizes[] = { 0, 64, 4096, 8192, 17 };
        for (size_t mi = 0; mi < sizeof(mut_sizes) / sizeof(mut_sizes[0]); mi++) {
            FILE *mfp = fopen(spath, "wb");
            assert(mfp != NULL);
            if (mut_sizes[mi] > 0) assert(fwrite(pat, 1, mut_sizes[mi], mfp) == mut_sizes[mi]);
            fclose(mfp);
            int32_t st_ms = 0, st_mb = 0;
            PionString *ms = (PionString *)pion_world_fs_read_strict(w, s_spath, 0, &st_ms);
            assert(st_ms == 1 && ms != NULL && (size_t)ms->len == mut_sizes[mi]);
            assert(ms->data[mut_sizes[mi]] == '\0');
            if (mut_sizes[mi] > 0) assert(memcmp(ms->data, pat, mut_sizes[mi]) == 0);
            pion_rc_dec(ms);
            PionBytes *mb = (PionBytes *)pion_world_fs_read_strict(w, s_spath, 1, &st_mb);
            assert(st_mb == 1 && mb != NULL && (size_t)mb->len == mut_sizes[mi]);
            if (mut_sizes[mi] > 0) assert(memcmp(mb->data, pat, mut_sizes[mi]) == 0);
            pion_rc_dec(mb);
        }
        assert(pion_world_fs_remove(w, s_spath) == 1);
        pion_rc_dec(s_spath);
    }

#ifdef PION_TEST_SCOPE_REAP_HOOK
    /* A file that grows during the read is read again from where this read
     * began, not from the start of the file. */
    {
        snprintf(g_grow_path, sizeof(g_grow_path), "%s/grow_mid.dat", dir);
        void *gpath = pion_str_from_cstr(g_grow_path, -1);
        for (int start = 0; start <= 100; start += 100) {
            for (int as_bytes = 0; as_bytes < 2; as_bytes++) {
                grow_append("wb", 0, 200);
                g_grow_start = start;
                g_grow_reads = 0;
                pion_test_read_hook = grow_before_read;
                int32_t st = 0;
                void *o = pion_world_fs_read_strict(w, gpath, as_bytes, &st);
                pion_test_read_hook = NULL;
                assert(st == 1 && o != NULL);
                int64_t len = as_bytes ? ((PionBytes *)o)->len : ((PionString *)o)->len;
                const char *d = as_bytes ? (const char *)((PionBytes *)o)->data : ((PionString *)o)->data;
                assert(len == 400 - start);
                for (int i = 0; i < 400 - start; i++) assert(d[i] == (char)('!' + (start + i) % 90));
                pion_rc_dec(o);
            }
        }
        assert(pion_world_fs_remove(w, gpath) == 1);
        pion_rc_dec(gpath);
        printf("[PASS] fs_read_grown_file (offset 0 and 100, String/Bytes)\n");
    }
#else
    HOOK_ONLY("fs_read_grown_file");
#endif

#ifndef _WIN32
    /* Bounded-channel object send racing with close must roll back RC to exact 1
     * without any sleep-based synchronization (128 rounds exercise both paths). */
    for (int round = 0; round < 128; round++) {
        void *bch = pion_chan_new(1, 1);
        void *fill = pion_str_from_cstr("fill-slot", -1);
        assert(pion_chan_send(bch, (int64_t)(uintptr_t)fill) == 1);
        pion_rc_dec(fill);

        void *blocked_msg = pion_str_from_cstr("blocked-sender-rollback", -1);
        pion_rc_freeze(blocked_msg);
        ZcBlockedSendCtx bctx = { bch, blocked_msg, 0, -1 };
        pthread_t bth;
        assert(pthread_create(&bth, NULL, zc_blocked_send_thread, &bctx) == 0);
        while (!atomic_load_explicit(&bctx.ready, memory_order_acquire)) {}
        pion_chan_close(bch);
        assert(pthread_join(bth, NULL) == 0);
        assert(bctx.rc == 0);
        PionHeader *bmh = ((PionHeader *)blocked_msg) - 1;
        assert(bmh->owner_tid == 0u);
        assert(atomic_load_explicit(&bmh->shared_rc, memory_order_acquire) == 1);
        pion_rc_dec(blocked_msg);
        pion_rc_dec(bch);
    }
#endif

#ifdef _WIN32
    _rmdir(dir);
#else
    rmdir(dir);
#endif
    pion_rc_dec(s_dir);

    /* Closed-channel object send must cleanly roll back its pre-incremented RC
     * (shared_rc returns to exact 1 so caller's final dec frees with 0 leaks). */
    void *ch = pion_chan_new(4, 1);
    pion_chan_close(ch);
    for (int i = 0; i < 64; i++) {
        void *msg = pion_str_from_cstr("closed-chan-payload-0123456789", -1);
        assert(pion_chan_send(ch, (int64_t)(uintptr_t)msg) == 0);
        PionHeader *mh = ((PionHeader *)msg) - 1;
        assert(mh->owner_tid == 0u);
        assert(atomic_load_explicit(&mh->shared_rc, memory_order_acquire) == 1);
        pion_rc_dec(msg);
    }
    pion_rc_dec(ch);
    pion_rc_dec(w);
    printf("[PASS] zero_copy_fs_read_and_chan_closed (1B..2MiB String/Bytes, slice, closed-chan RC=1)\n");
}

/* Cross-thread RC on unfrozen objects (SPEC.md §4.2 `pion_rc_inc`, `pion_enter_mt` (5)).
 * An object with `owner_tid != 0` belongs to that thread: another thread's
 * `pion_rc_inc` / `pion_rc_dec` / `pion_rc_{inc,dec}_mask` aborts with
 * "rc on non-owning thread" instead of counting it in `shared_rc` (where a
 * 1 -> 0 drop freed the owner's live object and the owner's next release freed
 * it again). Each abort runs in a child (`--rc-owner-death <case>`) whose stderr
 * goes to the file named by PION_RC_OWNER_ERR. */
static void *g_ro_live;
static void *g_ro_frozen;
static void *g_ro_sb;
static int g_ro_sb_lazy;
static char *g_ro_sb_data;
static int g_ro_sb_stolen;

static void rc_owner_foreign_body(const char *mode) {
    if (strcmp(mode, "strbuf") == 0) {
        if (!g_ro_sb_lazy) (void)pion_cur_tid();
        void *b = pion_strbuf_take_bytes(g_ro_sb);
        g_ro_sb_stolen = ((PionBytes *)b)->data == (uint8_t *)g_ro_sb_data;
        pion_rc_dec(b);
        return;
    }
    int lazy = strncmp(mode, "lazy_", 5) == 0;
    const char *op = lazy ? mode + 5 : mode;
    void *imm = (void *)kImmortalHello;
    if (!lazy) {
        if (pion_cur_tid() <= 1u) {
            fprintf(stderr, "rc_owner: foreign thread got tid %llu\n", (unsigned long long)pion_cur_tid());
            fflush(stderr);
            _exit(91);
        }
    } else {
        /* Still lazy (tid 0): frozen and immortal objects take the shared paths. */
        void *ok_slots[2] = { g_ro_frozen, imm };
        pion_rc_inc(g_ro_frozen);
        pion_rc_dec(g_ro_frozen);
        pion_rc_inc(imm);
        pion_rc_dec(imm);
        pion_rc_inc_mask(ok_slots, 3u);
        pion_rc_dec_mask(ok_slots, 3u);
    }
    void *slots[2] = { g_ro_frozen, g_ro_live };
    if (strcmp(op, "param") == 0) {
        /* Borrowed C-export parameter check: 0, frozen and immortal handles pass
         * with no RC change (tid still 0 in the lazy case), the owner's
         * unfrozen object aborts before any count moves. */
        PionHeader *fh = ((PionHeader *)g_ro_frozen) - 1;
        PionHeader *lh = ((PionHeader *)g_ro_live) - 1;
        uint32_t f_rc = (uint32_t)atomic_load(&fh->shared_rc);
        uint32_t l_rc = lh->local_rc;
        pion_rc_param_owner(NULL);
        pion_rc_param_owner(g_ro_frozen);
        pion_rc_param_owner(imm);
        if ((uint32_t)atomic_load(&fh->shared_rc) != f_rc || lh->local_rc != l_rc) {
            fprintf(stderr, "rc_owner: param check changed RC\n");
            fflush(stderr);
            _exit(93);
        }
        pion_rc_param_owner(g_ro_live);
    } else if (strcmp(op, "mg_load") == 0) {
        /* Non-pointer sentinel in slot[0] proves pion_rc_mg_load aborts without
         * dereferencing slot[0] or reading an object header, while flag=0 slots
         * remain readable. */
        uint64_t ok_slot[2] = { 0xCAFEBABEULL, 0u };
        uint64_t ok_v = pion_rc_mg_load(ok_slot);
        assert(ok_v == 0xCAFEBABEULL);
        uint64_t bad_slot[2] = { 0x12345678ULL, 1u };
        (void)pion_rc_mg_load(bad_slot);
    } else if (strcmp(op, "inc") == 0) {
        pion_rc_inc(g_ro_live);
    } else if (strcmp(op, "dec") == 0) {
        pion_rc_dec(g_ro_live);
    } else if (strcmp(op, "incdec") == 0) {
        pion_rc_inc(g_ro_live);
        pion_rc_dec(g_ro_live);
    } else if (strcmp(op, "mask_inc") == 0) {
        pion_rc_inc_mask(slots, 3u);
    } else if (strcmp(op, "mask_dec") == 0) {
        pion_rc_dec_mask(slots, 3u);
    } else {
        fprintf(stderr, "rc_owner: unknown case %s\n", mode);
        fflush(stderr);
        _exit(92);
    }
}

#ifdef _WIN32
static DWORD WINAPI rc_owner_thread(LPVOID p) {
    rc_owner_foreign_body((const char *)p);
    return 0;
}
#else
static void *rc_owner_thread(void *p) {
    rc_owner_foreign_body((const char *)p);
    return NULL;
}
#endif

/* A raw OS thread, not a `scope` worker: it enters with lazy tid 0. */
static void rc_owner_run_foreign(const char *mode) {
#ifdef _WIN32
    HANDLE th = CreateThread(NULL, 0, rc_owner_thread, (LPVOID)mode, 0, NULL);
    assert(th != NULL);
    assert(WaitForSingleObject(th, INFINITE) == WAIT_OBJECT_0);
    CloseHandle(th);
#else
    pthread_t th;
    assert(pthread_create(&th, NULL, rc_owner_thread, (void *)mode) == 0);
    assert(pthread_join(th, NULL) == 0);
#endif
}

#ifdef PION_TEST_SCOPE_REAP_HOOK
void pion_test_set_next_tid(uint64_t tid);

static uint64_t rt_limit_tid;
#ifdef _WIN32
static DWORD WINAPI rt_limit_tid_thread(LPVOID arg) {
    (void)arg;
    rt_limit_tid = pion_cur_tid();
    return 0;
}
#else
static void *rt_limit_tid_thread(void *arg) {
    (void)arg;
    rt_limit_tid = pion_cur_tid();
    return NULL;
}
#endif

/* The tid of a new thread, joined here. */
static uint64_t rt_limit_thread_tid(void) {
#ifdef _WIN32
    HANDLE th = CreateThread(NULL, 0, rt_limit_tid_thread, NULL, 0, NULL);
    assert(th != NULL);
    assert(WaitForSingleObject(th, INFINITE) == WAIT_OBJECT_0);
    CloseHandle(th);
#else
    pthread_t th;
    assert(pthread_create(&th, NULL, rt_limit_tid_thread, NULL) == 0);
    assert(pthread_join(th, NULL) == 0);
#endif
    return rt_limit_tid;
}
#endif

#ifdef PION_CTX_OPT
#define PION_TEST_CTX_OPT PION_CTX_OPT
#elif ((defined(__APPLE__) && defined(__aarch64__)) || (defined(__linux__) && defined(__x86_64__))) && \
    !defined(PION_MODEL_CHECK) && !defined(PION_PROF)
#define PION_TEST_CTX_OPT 1
#else
#define PION_TEST_CTX_OPT 0
#endif

#if PION_TEST_CTX_OPT
static void rt_limit_no_drop(void *payload) {
    (void)payload;
    fprintf(stderr, "UNEXPECTED DROP\n");
    fflush(stderr);
    _exit(93);
}
#endif

/* Children that must abort at a runtime limit, each started in a fresh ST
 * process. Returns only when the mode is not one of these. */
static void rt_limit_death_child(const char *mode) {
    const uint32_t last = 0x7FFFFFFFu; /* the highest count that is still valid */
    if (strncmp(mode, "limit_", 6) != 0) return;
    const char *op = mode + 6;
#ifndef _WIN32
    alarm(60); /* a missing reentry check deadlocks: die without the message */
#endif
    void *slots[1] = { test_node_new(1, NULL) };
    PionHeader *h = ((PionHeader *)slots[0]) - 1;
    if (strcmp(op, "shared_st") == 0 || strcmp(op, "shared_mt") == 0) {
        pion_rc_freeze(slots[0]);
        if (strcmp(op, "shared_mt") == 0) pion_enter_mt();
        atomic_store(&h->shared_rc, last - 1u);
        pion_rc_inc(slots[0]);
        assert(atomic_load(&h->shared_rc) == last);
        pion_rc_inc(slots[0]);
    } else if (strcmp(op, "mask_st") == 0 || strcmp(op, "mask_mt") == 0) {
        pion_rc_freeze(slots[0]);
        if (strcmp(op, "mask_mt") == 0) pion_enter_mt();
        atomic_store(&h->shared_rc, last - 1u);
        pion_rc_inc_mask(slots, 1u);
        assert(atomic_load(&h->shared_rc) == last);
        pion_rc_inc_mask(slots, 1u);
    } else if (strcmp(op, "mask_local_st") == 0 || strcmp(op, "mask_local_mt") == 0) {
        if (strcmp(op, "mask_local_mt") == 0) pion_enter_mt();
        h->local_rc = last - 1u;
        pion_rc_inc_mask(slots, 1u);
        assert(h->local_rc == last);
        pion_rc_inc_mask(slots, 1u);
#if PION_TEST_CTX_OPT
    } else if (strcmp(op, "mask_wrap_st") == 0 || strcmp(op, "mask_wrap_mt") == 0) {
        void *wslots[1] = { pion_alloc(8u, PION_TAG_STRUCT, rt_limit_no_drop) };
        PionHeader *wh = ((PionHeader *)wslots[0]) - 1;
        if (strcmp(op, "mask_wrap_mt") == 0) pion_enter_mt();
        assert(wh->owner_tid == 1u);
        wh->local_rc = 0xFFFFFFFFu;
        pion_rc_inc_mask(wslots, 1u);
    } else if (strcmp(op, "mask_underflow_st") == 0 || strcmp(op, "mask_underflow_mt") == 0) {
        void *wslots[1] = { pion_alloc(8u, PION_TAG_STRUCT, rt_limit_no_drop) };
        PionHeader *wh = ((PionHeader *)wslots[0]) - 1;
        if (strcmp(op, "mask_underflow_mt") == 0) pion_enter_mt();
        assert(wh->owner_tid == 1u);
        wh->local_rc = 0u;
        pion_rc_dec_mask(wslots, 1u);
#endif
    } else if (strcmp(op, "local_st") == 0 || strcmp(op, "local_mt") == 0) {
        if (strcmp(op, "local_mt") == 0) pion_enter_mt();
        h->local_rc = last - 1u;
        pion_rc_inc(slots[0]);
        assert(h->local_rc == last);
        pion_rc_inc(slots[0]);
    } else if (strcmp(op, "freeze_st") == 0 || strcmp(op, "freeze_mt") == 0) {
        if (strcmp(op, "freeze_mt") == 0) pion_enter_mt();
        void *ok = test_node_new(2, NULL);
        PionHeader *okh = ((PionHeader *)ok) - 1;
        okh->local_rc = last;
        pion_rc_freeze(ok);
        assert(atomic_load(&okh->shared_rc) == last);
        h->local_rc = last + 1u;
        pion_rc_freeze(slots[0]);
    } else if (strcmp(op, "relock_st") == 0 || strcmp(op, "relock_mt") == 0) {
        if (strcmp(op, "relock_mt") == 0) pion_enter_mt();
        void *mu = pion_mutex_new(7, 0);
        for (int i = 0; i < 3; i++) { /* lock, set and unlock in turn is no reentry */
            (void)pion_mutex_lock(mu);
            pion_mutex_set(mu, 8);
            pion_mutex_unlock(mu);
        }
        (void)pion_mutex_lock(mu);
        (void)pion_mutex_lock(mu);
#ifdef PION_TEST_SCOPE_REAP_HOOK
    } else if (strcmp(op, "tid") == 0) {
        pion_enter_mt();
        pion_test_set_next_tid(last);
        assert(rt_limit_thread_tid() == last);
        (void)rt_limit_thread_tid();
#endif
    } else {
        fprintf(stderr, "unknown limit case %s\n", mode);
        _exit(92);
    }
    fprintf(stderr, "SURVIVED %s\n", mode);
    fflush(stderr);
    _exit(0);
}

#if SIZE_MAX > 0xFFFFFFFFu
static int heap_limit_child(const char *mode) {
    int unlimited = strcmp(mode, "heap_unlimited") == 0;
    int key_mt_first = strcmp(mode, "heap_key_mt_first") == 0;
    int key_default = key_mt_first || strcmp(mode, "heap_key_default") == 0;
    int key_over_cap = strcmp(mode, "heap_key_over_cap") == 0;
    const char *limit = unlimited ? "0" : (key_over_cap ? "16385" : "4");
#ifdef _WIN32
    if (key_default) limit = "";
#endif
#ifdef _WIN32
    assert(_putenv_s("PION_HEAP_MAX_MB", limit) == 0);
#else
    if (key_default) assert(unsetenv("PION_HEAP_MAX_MB") == 0);
    else assert(setenv("PION_HEAP_MAX_MB", limit, 1) == 0);
#endif
    if (key_default || key_over_cap || unlimited) {
        assert(atomic_load(&pion_rc_key) == UINT32_MAX);
        if (key_mt_first) {
            pion_enter_mt();
            assert(atomic_load(&pion_rc_key) == UINT32_MAX - 1u);
        }
        void *obj = test_node_new(1, NULL);
        uint32_t expected = UINT32_MAX;
#if !defined(PION_MODEL_CHECK) && !defined(PION_TEST_NO_SLAB)
        if (key_default) expected = 1u;
#endif
        assert(atomic_load(&pion_rc_key) == (key_mt_first ? expected & ~1u : expected));
        pion_enter_mt();
        assert(atomic_load(&pion_rc_key) == (expected & ~1u));
        pion_rc_dec(obj);
        if (key_default || key_over_cap) return 0;
    }
    if (strcmp(mode, "heap_channel") == 0) {
        void *ch = pion_chan_new(0, 0);
        for (int i = 0; i < 1000000; i++) assert(pion_chan_send(ch, i) == 1);
        pion_rc_dec(ch);
    } else if (strcmp(mode, "heap_channel_length") == 0) {
        pion_rc_dec(pion_chan_new((1LL << 61) + 1, 1));
    } else if (strcmp(mode, "heap_reclaim") == 0) {
        /* The 17th send moves the ring off the 16 inline cells. Leaving 128 bytes
         * charged per channel would exhaust the 4 MiB limit. */
        for (int round = 0; round < 40000; ++round) {
            void *ch = pion_chan_new(0, 0);
            for (int i = 0; i < 17; ++i) assert(pion_chan_send(ch, i) == 1);
            pion_rc_dec(ch);
        }
        for (int round = 0; round < 4; round++) {
            void *medium[12];
            for (size_t i = 0; i < sizeof(medium) / sizeof(medium[0]); i++) {
                medium[i] = pion_alloc_uninit(192u << 10, PION_TAG_STRUCT, NULL);
            }
            for (size_t i = 0; i < sizeof(medium) / sizeof(medium[0]); i++) pion_rc_dec(medium[i]);
            pion_rt_trim();
            for (size_t i = 0; i < sizeof(medium) / sizeof(medium[0]); i++) {
                medium[i] = pion_bytes_new(192u << 10);
            }
            for (size_t i = 0; i < sizeof(medium) / sizeof(medium[0]); i++) pion_rc_dec(medium[i]);
            pion_rt_trim();
            void *large = pion_alloc_uninit(3u << 20, PION_TAG_STRUCT, NULL);
            pion_rc_dec(large);
            pion_rt_trim();
        }
    } else {
        uint32_t bytes = 1u << 20;
        size_t count = 8;
        if (strcmp(mode, "heap_slab") == 0) {
            bytes = 1024;
            count = 8192;
        } else if (strcmp(mode, "heap_medium") == 0) {
            bytes = 192u << 10;
            count = 32;
        }
        void *objects[8192];
        for (size_t i = 0; i < count; i++) objects[i] = pion_alloc_uninit(bytes, PION_TAG_STRUCT, NULL);
        for (size_t i = 0; i < count; i++) pion_rc_dec(objects[i]);
        pion_rt_trim();
    }
    return 0;
}
#endif

/* A child check writes stderr to the file its parent reads. */
static int rt_child_stderr(void) {
    const char *err = getenv("PION_RC_OWNER_ERR");
    return !err || freopen(err, "w", stderr) != NULL;
}

static uint64_t task_tl_init(void) { return 1u; }
/* A task on the main thread, with a tid of its own: it reaches nothing of that thread. */
static void rc_task_body(const char *op) {
    static uint32_t cell;
    pion_rc_param_owner(g_ro_live);
    if (strcmp(op, "tl_seen") == 0) assert(pion_tl_get(&cell, task_tl_init, 0) == 1u);
    uint64_t tid = strcmp(op, "tid1") == 0 ? 1u : strcmp(op, "tid_high") == 0 ? UINT64_C(0x80000000) : pion_rc_new_tid();
    pion_rc_set_tid(tid);
    if (strcmp(op, "param") == 0) {
        pion_rc_param_owner(g_ro_frozen);
        pion_rc_param_owner(g_ro_live);
    } else if (strcmp(op, "inc") == 0) {
        pion_rc_inc(g_ro_live);
    } else if (strcmp(op, "other") == 0) { /* what another task made */
        void *theirs = test_node_new(3, NULL);
        pion_rc_set_tid(pion_rc_new_tid());
        pion_rc_dec(theirs);
    } else if (strcmp(op, "mg_load") == 0) {
        uint64_t slot[2] = { 0x12345678ULL, 0u }; /* initialized while multi-threaded: anybody's */
        assert(pion_rc_mg_load(slot) == slot[0]);
        slot[1] = 1u;
        (void)pion_rc_mg_load(slot);
    } else if (strcmp(op, "tl") == 0 || strcmp(op, "tl_seen") == 0) {
        (void)pion_tl_get(&cell, task_tl_init, 0);
    }
}

static int rc_owner_death_child(const char *mode) {
    if (!rt_child_stderr()) return 90;
#ifdef _WIN32
    SetErrorMode(SEM_FAILCRITICALERRORS | SEM_NOGPFAULTERRORBOX);
#endif
#if SIZE_MAX > 0xFFFFFFFFu
    if (strncmp(mode, "heap_", 5) == 0) return heap_limit_child(mode);
#endif
    rt_limit_death_child(mode);
    /* The monoid shape: initialized while single-threaded (owner tid 1), then
     * the program enters MT and a host thread touches it. */
    g_ro_live = test_node_new(1, NULL);
    g_ro_frozen = test_node_new(2, NULL);
    pion_rc_inc(g_ro_frozen); /* the mask cases release one reference */
    pion_rc_freeze(g_ro_frozen);
    atomic_store(&g_drop_count, 0);
    pion_enter_mt();
    assert(pion_cur_tid() == 1u && pion_hdr_owner(g_ro_live) == 1u);
    if (strncmp(mode, "task_", 5) == 0) rc_task_body(mode + 5);
    else rc_owner_run_foreign(mode);
    /* Reached only without the check: report what the foreign RC did. */
    PionHeader *h = ((PionHeader *)g_ro_live) - 1;
    long long drops = (long long)atomic_load(&g_drop_count);
    if (drops != 0) {
        fprintf(stderr, "SURVIVED %s: owner's live object destroyed by a foreign thread (drops=%lld)\n", mode, drops);
    } else {
        fprintf(stderr, "SURVIVED %s: owner=%u local_rc=%u shared_rc=%u\n", mode, h->owner_tid, h->local_rc,
                (unsigned)atomic_load(&h->shared_rc));
    }
    fflush(stderr);
    return 0;
}

/* Checks that need a process of their own: each starts this program again. They
 * are queued here and run by rt_run_children, several at a time, since a start
 * alone takes about 0.3 s under TSan on macOS. */
typedef struct {
    const char *flag;     /* --rc-owner-death <mode>, or a flag without a mode */
    const char *mode;
    const char *want_msg; /* the child dies with this on stderr; NULL: exits 0, silent */
    char err_path[512];
#ifdef _WIN32
    intptr_t status;
#else
    pid_t pid;
#endif
} RtChild;
static RtChild g_children[64];
static size_t g_children_len;

static void rt_queue_child(const char *flag, const char *mode, const char *want_msg) {
    assert(g_children_len < sizeof(g_children) / sizeof(g_children[0]));
    g_children[g_children_len++] = (RtChild){ .flag = flag, .mode = mode, .want_msg = want_msg };
}

static void rt_expect_child(const char *mode, const char *want_msg) {
    rt_queue_child("--rc-owner-death", mode, want_msg);
}

static void rt_start_child(const char *argv0, RtChild *c) {
    const char *name = c->mode ? c->mode : c->flag + 2;
#ifdef _WIN32
    const char *tmp = getenv("TEMP");
    snprintf(c->err_path, sizeof(c->err_path), "%s\\pion_rc_owner_%d_%s.err", tmp ? tmp : ".", pion_test_getpid(), name);
    assert(_putenv_s("PION_RC_OWNER_ERR", c->err_path) == 0);
    const char *args[] = { "test_rt", c->flag, c->mode, NULL };
    c->status = _spawnv(_P_WAIT, argv0, args);
    assert(c->status != -1);
#else
    const char *tmp = getenv("TMPDIR");
    snprintf(c->err_path, sizeof(c->err_path), "%s/pion_rc_owner_%d_%s.err", tmp && tmp[0] ? tmp : "/tmp", pion_test_getpid(), name);
    assert(setenv("PION_RC_OWNER_ERR", c->err_path, 1) == 0);
    fflush(stdout);
    fflush(stderr);
    c->pid = fork();
    assert(c->pid >= 0);
    if (c->pid == 0) {
        execl(argv0, argv0, c->flag, c->mode, (char *)NULL);
        _exit(127);
    }
#endif
}

/* 1 if the child ended as its check says, else 0 after printing its name and stderr. */
static int rt_finish_child(RtChild *c) {
#ifdef _WIN32
    int died = c->status != 0;
#else
    int st = 0;
    assert(waitpid(c->pid, &st, 0) == c->pid);
    int died = c->want_msg ? ((WIFSIGNALED(st) && WTERMSIG(st) == SIGABRT) ||
                              (WIFEXITED(st) && WEXITSTATUS(st) != 0)) :
                             (!WIFEXITED(st) || WEXITSTATUS(st) != 0);
#endif
    char buf[4096];
    size_t n = 0;
    FILE *f = fopen(c->err_path, "rb");
    if (f) {
        n = fread(buf, 1, sizeof(buf) - 1, f);
        fclose(f);
    }
    buf[n] = 0;
    (void)remove(c->err_path);
    if (c->want_msg ? (!died || !strstr(buf, c->want_msg)) : (died || buf[0])) {
        fprintf(stderr, "FAIL child %s: died=%d want='%s' stderr:\n%s\n", c->mode ? c->mode : c->flag, died,
                c->want_msg ? c->want_msg : "", buf);
        return 0;
    }
    return 1;
}

/* One child per CPU, at most 8, and 1 GiB of memory for each. */
static size_t rt_children_at_once(void) {
#ifdef _WIN32
    return 1;
#else
    long cpus = sysconf(_SC_NPROCESSORS_ONLN), pages = sysconf(_SC_PHYS_PAGES), page = sysconf(_SC_PAGESIZE);
    long gib = pages > 0 && page > 0 ? (long)(((unsigned long long)pages * (unsigned long long)page) >> 30) : 1;
    long at_once = cpus < gib ? cpus : gib;
    return at_once < 1 ? 1 : at_once > 8 ? 8 : (size_t)at_once;
#endif
}

/* Run every queued check; `want` is how many there must be. */
static void rt_run_children(const char *argv0, size_t want) {
    size_t at_once = rt_children_at_once(), started = 0, finished = 0, passed = 0;
    while (finished < g_children_len) {
        while (started < g_children_len && started - finished < at_once) rt_start_child(argv0, &g_children[started++]);
        passed += (size_t)rt_finish_child(&g_children[finished++]);
    }
    if (passed != want || g_children_len != want) {
        fprintf(stderr, "FAIL child checks: %zu passed, %zu ran, want %zu\n", passed, g_children_len, want);
        exit(1);
    }
    printf("[PASS] child checks: %zu of %zu (%zu at a time)\n", passed, want, at_once);
}

#if SIZE_MAX > 0xFFFFFFFFu
static void queue_heap_limit(void) {
    const char *cases[] = { "heap_slab", "heap_medium", "heap_large", "heap_channel" };
    for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); i++) {
        rt_expect_child(cases[i], "heap limit exceeded");
    }
    rt_expect_child("heap_channel_length", "container length exceeds maximum");
    rt_expect_child("heap_reclaim", NULL);
    rt_expect_child("heap_unlimited", NULL);
    rt_expect_child("heap_key_default", NULL);
    rt_expect_child("heap_key_mt_first", NULL);
    rt_expect_child("heap_key_over_cap", NULL);
}
#endif

static uint64_t g_mg_st_slot[2] = { 0x55AA1234ULL, 1u };
static uint64_t g_mg_st_seen = 0;
static void *g_param_st_obj;
#ifdef _WIN32
static DWORD WINAPI mg_st_handoff_thread(LPVOID p) {
    (void)p;
    g_mg_st_seen = pion_rc_mg_load(g_mg_st_slot);
    pion_rc_param_owner(g_param_st_obj); /* sequential ST handoff: allowed */
    return 0;
}
#else
static void *mg_st_handoff_thread(void *p) {
    (void)p;
    g_mg_st_seen = pion_rc_mg_load(g_mg_st_slot);
    pion_rc_param_owner(g_param_st_obj); /* sequential ST handoff: allowed */
    return NULL;
}
#endif

static int test_mg_load_st_handoff(void) {
    if (pion_mt_flag != 0u) { fprintf(stderr, "FAIL mg_load_st_handoff: expected ST\n"); exit(1); }
    uint64_t v0 = pion_rc_mg_load(g_mg_st_slot);
    if (v0 != 0x55AA1234ULL) { fprintf(stderr, "FAIL mg_load_st_handoff: bad v0\n"); exit(1); }
    g_param_st_obj = test_node_new(7, NULL);
    PionHeader *ph = ((PionHeader *)g_param_st_obj) - 1;
    pion_rc_param_owner(g_param_st_obj);
    g_mg_st_seen = 0;
#ifdef _WIN32
    HANDLE th = CreateThread(NULL, 0, mg_st_handoff_thread, NULL, 0, NULL);
    if (th == NULL) { fprintf(stderr, "FAIL mg_load_st_handoff: CreateThread\n"); exit(1); }
    DWORD wr = WaitForSingleObject(th, INFINITE);
    CloseHandle(th);
    if (wr != WAIT_OBJECT_0) { fprintf(stderr, "FAIL mg_load_st_handoff: WaitForSingleObject\n"); exit(1); }
#else
    pthread_t th;
    int rc_create = pthread_create(&th, NULL, mg_st_handoff_thread, NULL);
    if (rc_create != 0) { fprintf(stderr, "FAIL mg_load_st_handoff: pthread_create=%d\n", rc_create); exit(1); }
    int rc_join = pthread_join(th, NULL);
    if (rc_join != 0) { fprintf(stderr, "FAIL mg_load_st_handoff: pthread_join=%d\n", rc_join); exit(1); }
#endif
    if (g_mg_st_seen != 0x55AA1234ULL) { fprintf(stderr, "FAIL mg_load_st_handoff: bad handoff\n"); exit(1); }
    /* Once MT begins on tid 1, tid 1 may still read the ST-published slot. */
    pion_enter_mt();
    uint64_t tid = pion_cur_tid();
    uint64_t v1 = pion_rc_mg_load(g_mg_st_slot);
    if (tid != 1u || v1 != 0x55AA1234ULL) { fprintf(stderr, "FAIL mg_load_st_handoff: bad mt owner\n"); exit(1); }
    pion_rc_param_owner(g_param_st_obj); /* MT owner tid 1 */
    if (ph->owner_tid != 1u || ph->local_rc != 1u || atomic_load(&ph->shared_rc) != 0u) {
        fprintf(stderr, "FAIL param_owner: RC changed (owner=%u local=%u)\n", ph->owner_tid, ph->local_rc);
        exit(1);
    }
    pion_rc_dec(g_param_st_obj);
    return 0;
}

static void queue_rc_owner_cross_thread(void) {
    static const char *const cases[] = {
        "inc", "dec", "incdec", "mask_inc", "mask_dec",
        "lazy_inc", "lazy_dec", "lazy_mask_inc", "lazy_mask_dec",
        "param", "lazy_param",
    };
    for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); i++) {
        rt_expect_child(cases[i], "rc on non-owning thread");
    }
    rt_expect_child("mg_load", "wrong thread for global");
    rt_expect_child("lazy_mg_load", "wrong thread for global");
    /* pion_rc_set_tid: a task has nothing of the thread it runs on, or of another task. */
    static const char *const tasks[] = { "task_param", "task_inc", "task_other", "task_tid1", "task_tid_high" };
    for (size_t i = 0; i < sizeof(tasks) / sizeof(tasks[0]); i++) {
        rt_expect_child(tasks[i], "rc on non-owning thread");
    }
    rt_expect_child("task_mg_load", "wrong thread for global");
    rt_expect_child("task_tl", "#thread_local reentry");
    rt_expect_child("task_tl_seen", "#thread_local reentry"); /* the thread has a value there already */
    /* RC counts stop at 2^31 - 1, a thread cannot lock its own mutex again, and
     * tids are never reused. */
    static const char *const rc_limits[] = {
        "limit_shared_st", "limit_shared_mt", "limit_mask_st", "limit_mask_mt",
        "limit_mask_local_st", "limit_mask_local_mt", "limit_local_st", "limit_local_mt", "limit_freeze_st", "limit_freeze_mt",
    };
    for (size_t i = 0; i < sizeof(rc_limits) / sizeof(rc_limits[0]); i++) {
        rt_expect_child(rc_limits[i], "rc overflow");
    }
#if PION_TEST_CTX_OPT
    static const char *const mask_wrap_limits[] = {
        "limit_mask_wrap_st", "limit_mask_wrap_mt",
        "limit_mask_underflow_st", "limit_mask_underflow_mt",
    };
    for (size_t i = 0; i < sizeof(mask_wrap_limits) / sizeof(mask_wrap_limits[0]); i++) {
        rt_expect_child(mask_wrap_limits[i], "rc overflow");
    }
#endif
    rt_expect_child("limit_relock_st", "mutex reentry");
    rt_expect_child("limit_relock_mt", "mutex reentry");
#ifdef PION_TEST_SCOPE_REAP_HOOK
    rt_expect_child("limit_tid", "tid exhausted");
#else
    HOOK_ONLY("rc_owner_cross_thread: tid exhausted");
#endif
    /* Verify ST sequential handoff and MT tid-1 owner reads succeed in a fresh ST child. */
    rt_queue_child("--mg-load-st-handoff", NULL, NULL);
    rt_queue_child("--st-handoff-tid", NULL, NULL);
}

static void test_child_checks(const char *argv0) {
    size_t want = 35;
    queue_rc_owner_cross_thread();
#if PION_TEST_CTX_OPT
    want += 4; /* limit_mask_wrap_{st,mt}, limit_mask_underflow_{st,mt} */
#endif
#ifdef PION_TEST_SCOPE_REAP_HOOK
    want += 1; /* limit_tid */
#endif
#if SIZE_MAX > 0xFFFFFFFFu
    queue_heap_limit();
    want += 10;
#endif
    rt_run_children(argv0, want);
}

static void test_rc_owner_strbuf_take(void) {
    /* pion_strbuf_take_bytes steals the buffer only for its owner thread:
     * a foreign thread (tid assigned or lazy) and a frozen buffer copy. */
    for (int lazy = 0; lazy < 2; lazy++) {
        g_ro_sb = pion_strbuf_new(256);
        for (int i = 0; i < 48; i++) pion_strbuf_push_byte(g_ro_sb, 'a' + (i % 26));
        assert(pion_hdr_owner(g_ro_sb) == (uint32_t)pion_cur_tid());
        g_ro_sb_data = ((PionStrBuf *)g_ro_sb)->data;
        g_ro_sb_lazy = lazy;
        g_ro_sb_stolen = -1;
        rc_owner_run_foreign("strbuf");
        assert(g_ro_sb_stolen == 0);
        pion_rc_dec(g_ro_sb);
    }
    void *sb = pion_strbuf_new(256);
    for (int i = 0; i < 48; i++) pion_strbuf_push_byte(sb, 'z');
    char *frozen_data = ((PionStrBuf *)sb)->data;
    pion_rc_freeze(sb);
    void *b = pion_strbuf_take_bytes(sb);
    assert(pion_bytes_len(b) == 48 && ((PionBytes *)b)->data != (uint8_t *)frozen_data);
    pion_rc_dec(b);
    pion_rc_dec(sb);
    printf("[PASS] rc_owner strbuf take (foreign, lazy tid 0, frozen)\n");
}

/* Barrier for tests that hold slab/medium caches across another thread's
 * pion_rt_trim(): a blocking channel receive would flush them first
 * (pion_slab_idle), so the waiting side spins on an atomic instead. */
static void rt_test_yield(void) {
#ifdef _WIN32
    SwitchToThread();
#else
    sched_yield();
#endif
}

static void rt_test_wait_ge(_Atomic(int) *a, int target) {
    while (atomic_load_explicit(a, memory_order_acquire) < target) rt_test_yield();
}

typedef struct {
    void *trimmed_ch;
    void *exit_ch;
    int lazy_mode;
} TrimEpochWorkerCtx;

static TrimEpochWorkerCtx g_trim_epoch_ctx;
static _Atomic(int) g_trim_epoch_ready, g_trim_epoch_go;

static void trim_epoch_worker(void *arg) {
    (void)arg;
    TrimEpochWorkerCtx *ctx = &g_trim_epoch_ctx;
    /* Populate local_free + bump across multiple slab classes (multi-page batch). */
    void *smalls[512];
    const uint32_t payloads[4] = {40u, 100u, 224u, 480u};
    for (int i = 0; i < 512; i++) {
        uint64_t *p = (uint64_t *)pion_alloc(payloads[i & 3], PION_TAG_STRUCT, NULL);
        p[0] = (uint64_t)i;
        smalls[i] = p;
    }
    for (int i = 0; i < 512; i++) {
        pion_rc_dec(smalls[i]);
    }
    /* Populate med_free across 4K..32K classes. */
    void *meds[8];
    const int64_t med_sizes[4] = {4096, 8192, 16384, 32768};
    for (int i = 0; i < 8; i++) {
        meds[i] = pion_bytes_new(med_sizes[i & 3]);
    }
    void *held_med = NULL;
    if (ctx->lazy_mode == 1) {
        held_med = pion_bytes_new(4096);
    }
    for (int i = 0; i < 8; i++) {
        pion_rc_dec(meds[i]);
    }

    int64_t tok = 0;
    atomic_fetch_add_explicit(&g_trim_epoch_ready, 1, memory_order_acq_rel);
    rt_test_wait_ge(&g_trim_epoch_go, 1);

    if (ctx->lazy_mode == 1) {
        /* Do NOT call pion_rt_trim_thread(): dropping held_med hits pion_med_free(),
         * which detects the stale trim_epoch, flushes all previously cached med_free
         * + slab TLS, and then caches only this single 4 KiB block. */
        pion_rc_dec(held_med);
    } else if (ctx->lazy_mode == 2) {
        /* Do NOT call pion_rt_trim_thread(): allocating a new medium block hits
         * pion_med_alloc(), which detects the stale trim_epoch and flushes all
         * previously cached med_free + slab TLS (dropping med_cached_bytes to 0). */
        void *fresh = pion_bytes_new(4096);
        assert(pion_bytes_len(fresh) == 4096);
        assert(pion_chan_send(ctx->trimmed_ch, 1) == 1);
        assert(pion_chan_recv(ctx->exit_ch, &tok) == 1);
        pion_rc_dec(fresh);
        return;
    } else {
        pion_rt_trim_thread();
        /* Second call must hit the lock-free fast path and be idempotent. */
        pion_rt_trim_thread();
    }

    assert(pion_chan_send(ctx->trimmed_ch, 1) == 1);
    assert(pion_chan_recv(ctx->exit_ch, &tok) == 1);
}

static void test_mt_trim_epoch_and_allocator_stats(void) {
    /* 1. Boundary tests for pion_rt_allocator_stats */
    pion_rt_allocator_stats(NULL, 7);
    const int64_t sentinel = (int64_t)0x55AA33CC11EE7799LL;
    int64_t buf[8];
    for (int i = 0; i < 8; i++) buf[i] = sentinel;
    pion_rt_allocator_stats(buf, 0);
    pion_rt_allocator_stats(buf, -1);
    for (int i = 0; i < 8; i++) assert(buf[i] == sentinel);
    pion_rt_allocator_stats(buf, 3);
    for (int i = 0; i < 3; i++) assert(buf[i] != sentinel);
    for (int i = 3; i < 8; i++) assert(buf[i] == sentinel);

    /* 2. Multi-thread resident pool (4 workers) + pion_rt_trim_thread() */
    void *trimmed_ch = pion_chan_new(8, 0);
    void *exit_ch = pion_chan_new(8, 0);
    pion_rc_freeze(trimmed_ch);
    pion_rc_freeze(exit_ch);
    pion_rt_trim();
    int64_t st_base[7] = {0};
    pion_rt_allocator_stats(st_base, 7);

#if defined(__SANITIZE_ADDRESS__)
#define PION_TEST_TRIM_HAS_ASAN 1
#elif defined(__has_feature)
#define PION_TEST_TRIM_HAS_ASAN __has_feature(address_sanitizer)
#else
#define PION_TEST_TRIM_HAS_ASAN 0
#endif
#if PION_TEST_TRIM_HAS_ASAN
    for (int i = 0; i < 7; i++) assert(st_base[i] == 0);
    pion_rt_trim_thread();
    pion_rc_dec(trimmed_ch);
    pion_rc_dec(exit_ch);
    printf("[PASS] mt_trim_epoch_and_allocator_stats (ASan non-slab zero/no-op path)\n");
    return;
#endif
#undef PION_TEST_TRIM_HAS_ASAN
    int has_slab_vm = (st_base[1] == 65536);
    if (!has_slab_vm) {
        /* PION_USE_SLAB && !PION_SLAB_VM (e.g. custom allocator): chunk_bytes == 0,
         * but trim_epoch and med_cached_bytes remain active. */
        assert(st_base[0] == 0 && st_base[1] == 0 && st_base[2] == 0);
        assert(st_base[6] >= 1);
    }

    g_trim_epoch_ctx = (TrimEpochWorkerCtx){ trimmed_ch, exit_ch, 0 };
    atomic_store_explicit(&g_trim_epoch_ready, 0, memory_order_relaxed);
    atomic_store_explicit(&g_trim_epoch_go, 0, memory_order_relaxed);
    void *sc = pion_scope_begin();
    for (int w = 0; w < 4; w++) {
        pion_scope_spawn(sc, trim_epoch_worker, NULL);
    }
    int64_t v = 0;
    rt_test_wait_ge(&g_trim_epoch_ready, 4);

    int64_t st_before_trim[7] = {0};
    pion_rt_allocator_stats(st_before_trim, 7);
    pion_rt_trim();
    int64_t st_after_trim[7] = {0};
    pion_rt_allocator_stats(st_after_trim, 7);
    assert(st_after_trim[6] == st_before_trim[6] + 1);
    assert(st_after_trim[4] > 0); /* 4 sleeping workers still hold med_free */
    assert(st_after_trim[5] >= st_base[5] + 4);

    atomic_store_explicit(&g_trim_epoch_go, 1, memory_order_release);
    for (int w = 0; w < 4; w++) assert(pion_chan_recv(trimmed_ch, &v) == 1);

    int64_t st_after_thread_trim[7] = {0};
    pion_rt_allocator_stats(st_after_thread_trim, 7);
    assert(st_after_thread_trim[4] == 0); /* all worker med_free flushed */

    /* Now monitor trims shared pool: worker slab pages return to OS (VM mode) */
    pion_rt_trim();
    int64_t st_reclaimed[7] = {0};
    pion_rt_allocator_stats(st_reclaimed, 7);
    if (has_slab_vm) {
        assert(st_reclaimed[0] < st_after_trim[0]);
        assert(st_reclaimed[0] <= st_base[0] + 1);
    }

    for (int w = 0; w < 4; w++) assert(pion_chan_send(exit_ch, 1) == 1);
    pion_scope_end(sc);
    pion_rt_trim();

    int64_t st_joined[7] = {0};
    pion_rt_allocator_stats(st_joined, 7);
    assert(st_joined[5] == st_base[5]); /* tls_thread_count back to baseline */
    if (has_slab_vm) {
        assert(st_joined[0] <= st_base[0]); /* mapped pages back to baseline */
    }

    /* 3a. Slow-path lazy epoch flush via pion_med_free() without pion_rt_trim_thread() */
    g_trim_epoch_ctx = (TrimEpochWorkerCtx){ trimmed_ch, exit_ch, 1 };
    atomic_store_explicit(&g_trim_epoch_ready, 0, memory_order_relaxed);
    atomic_store_explicit(&g_trim_epoch_go, 0, memory_order_relaxed);
    sc = pion_scope_begin();
    pion_scope_spawn(sc, trim_epoch_worker, NULL);
    rt_test_wait_ge(&g_trim_epoch_ready, 1);

    pion_rt_trim();
    int64_t st_lazy_before[7] = {0};
    pion_rt_allocator_stats(st_lazy_before, 7);
    assert(st_lazy_before[4] > 0);

    atomic_store_explicit(&g_trim_epoch_go, 1, memory_order_release);
    assert(pion_chan_recv(trimmed_ch, &v) == 1);

    int64_t st_lazy_after[7] = {0};
    pion_rt_allocator_stats(st_lazy_after, 7);
    assert(st_lazy_after[4] <= 4096 && st_lazy_after[4] < st_lazy_before[4] / 8); /* pion_med_free lazily flushed old med_free */

    assert(pion_chan_send(exit_ch, 1) == 1);
    pion_scope_end(sc);
    pion_rt_trim();

    /* 3b. Slow-path lazy epoch flush via pion_med_alloc() without pion_rt_trim_thread() */
    g_trim_epoch_ctx = (TrimEpochWorkerCtx){ trimmed_ch, exit_ch, 2 };
    atomic_store_explicit(&g_trim_epoch_ready, 0, memory_order_relaxed);
    atomic_store_explicit(&g_trim_epoch_go, 0, memory_order_relaxed);
    sc = pion_scope_begin();
    pion_scope_spawn(sc, trim_epoch_worker, NULL);
    rt_test_wait_ge(&g_trim_epoch_ready, 1);

    pion_rt_trim();
    int64_t st_alloc_before[7] = {0};
    pion_rt_allocator_stats(st_alloc_before, 7);
    assert(st_alloc_before[4] > 0);

    atomic_store_explicit(&g_trim_epoch_go, 1, memory_order_release);
    assert(pion_chan_recv(trimmed_ch, &v) == 1);

    int64_t st_alloc_after[7] = {0};
    pion_rt_allocator_stats(st_alloc_after, 7);
    assert(st_alloc_after[4] == 0); /* pion_med_alloc lazily flushed old med_free */

    assert(pion_chan_send(exit_ch, 1) == 1);
    pion_scope_end(sc);
    pion_rt_trim();

    int64_t st_end[7] = {0};
    pion_rt_allocator_stats(st_end, 7);
    assert(st_end[5] == st_base[5]);

    pion_rc_dec(trimmed_ch);
    pion_rc_dec(exit_ch);
    printf("[PASS] mt_trim_epoch_and_allocator_stats (4-thread trim_thread + lazy med_free/med_alloc + stats bounds)\n");
}

static _Atomic(int) g_stats_race_stop;

static _Atomic(int) g_stats_race_reads;

/* Several readers: the runtime builds a snapshot in static buffers, which only
 * a second reader can overwrite. */
enum { STATS_RACE_READERS = 3 };
static _Atomic(int) g_stats_race_started;

static void stats_race_wait(_Atomic(int) *count, int n) {
    while (atomic_load_explicit(count, memory_order_acquire) < n) {
#ifdef _WIN32
        SwitchToThread();
#else
        sched_yield();
#endif
    }
}

/* Each snapshot comes from one critical section, concurrent trims included:
 * live counts (as of the trim named by trim_epoch, or the pre-trim bound)
 * and advised bytes never exceed the pages mapped at that moment. */
static void stats_race_reader(void *arg) {
    (void)arg;
    int64_t st[10], cls[18 * 5];
    atomic_fetch_add_explicit(&g_stats_race_started, 1, memory_order_relaxed);
    stats_race_wait(&g_stats_race_started, STATS_RACE_READERS);
    do {
        pion_rt_allocator_stats(st, 10);
        assert(st[4] >= 0 && st[5] >= 0 && st[6] >= 0);
        assert(st[7] >= 0 && st[8] >= 0 && st[9] >= 0 && st[8] >= st[9] * 32 && st[8] <= st[9] * 2048);
        assert(st[7] <= st[0] * st[1] && st[8] <= st[0] * st[1]);
        int32_t n = pion_rt_allocator_slab_classes(cls, 18);
        assert(n == 0 || n == 18);
        for (int32_t c = 0; c < n; c++) {
            int64_t *r = cls + c * 5;
            assert(r[1] >= 0 && r[2] >= 0 && r[3] >= 0 && r[4] == r[3] * r[0]);
            assert(r[2] <= r[1] * 65536 && r[4] <= r[1] * 65536);
        }
        atomic_fetch_add_explicit(&g_stats_race_reads, 1, memory_order_release);
    } while (!atomic_load_explicit(&g_stats_race_stop, memory_order_acquire));
}

static void stats_race_churn_worker(void *arg) {
    (void)arg;
    void *a = pion_alloc(64u, PION_TAG_STRUCT, NULL);
    void *b = pion_bytes_new(16384);
    pion_rc_dec(b);
    pion_rc_dec(a);
    pion_rt_trim_thread();
}

/* Thread-owned slab pages: a thread never hands out slots of a page another
 * live thread owns, even after it frees that thread's (frozen) objects;
 * pages of exited threads are reclaimed; trim_pending_threads (stats slot
 * 13) drops once a parked thread blocks again. */
enum { TOP_N = 3000 };
static void *g_top_p[TOP_N];
static uintptr_t g_top_pages[TOP_N];
static void *g_top_ch1, *g_top_ch2;
static int g_top_vm;
static _Atomic(int) g_top_trim_ready, g_top_trim_go;

static int top_page_of_p(uintptr_t page) {
    for (int i = 0; i < TOP_N; i++) {
        if (g_top_pages[i] == page) return 1;
    }
    return 0;
}

static void top_yield(void) {
#ifdef _WIN32
    SwitchToThread();
#else
    sched_yield();
#endif
}

static void top_owner_worker(void *env) {
    (void)env;
    for (int i = 0; i < TOP_N; i++) {
        uint64_t *p = (uint64_t *)pion_alloc(24u, PION_TAG_STRUCT, NULL); /* 48 B slots */
        p[0] = 0x70700000u + (uint64_t)i;
        pion_rc_freeze(p);
        g_top_p[i] = p;
        g_top_pages[i] = (uintptr_t)p & ~(uintptr_t)65535u;
    }
    assert(pion_chan_send(g_top_ch1, 1) == 1);
    int64_t v = 0;
    assert(pion_chan_recv(g_top_ch2, &v) == 1); /* alive while the other thread allocates */
    /* Park outside any blocking call (which would flush) across the other
     * thread's trim and its pending count. */
    atomic_store(&g_top_trim_ready, 1);
    while (!atomic_load(&g_top_trim_go)) top_yield();
    assert(pion_chan_recv(g_top_ch2, &v) == 1); /* blocks: flushes on the way */
}

static void top_other_worker(void *env) {
    (void)env;
    int vm = g_top_vm;
    int64_t v = 0;
    assert(pion_chan_recv(g_top_ch1, &v) == 1 && v == 1);
    for (int i = 0; i < TOP_N; i++) {
        assert(((uint64_t *)g_top_p[i])[0] == 0x70700000u + (uint64_t)i);
        pion_rc_dec(g_top_p[i]); /* frozen: remote frees back to the owner's pages */
    }
    static void *mine[TOP_N];
    int on_owner_pages = 0;
    for (int i = 0; i < TOP_N; i++) {
        uint64_t *p = (uint64_t *)pion_alloc(24u, PION_TAG_STRUCT, NULL);
        p[0] = 0x71710000u + (uint64_t)i;
        mine[i] = p;
        on_owner_pages += top_page_of_p((uintptr_t)p & ~(uintptr_t)65535u);
    }
    /* The owner is alive: none of its pages may serve this thread. */
    if (vm) assert(on_owner_pages == 0);
    for (int i = 0; i < TOP_N; i++) {
        assert(((uint64_t *)mine[i])[0] == 0x71710000u + (uint64_t)i);
        pion_rc_dec(mine[i]);
    }
    assert(pion_chan_send(g_top_ch2, 1) == 1);
    while (!atomic_load(&g_top_trim_ready)) top_yield();
    /* The owner is parked outside the allocator: the trim marks it pending. */
    int64_t st[14];
    pion_rt_trim();
    pion_rt_allocator_stats(st, 14);
    int64_t pending = st[13];
    if (vm) assert(pending >= 1 && pending <= st[5]);
    atomic_store(&g_top_trim_go, 1);
    /* Before it blocks in its channel wait the owner flushes (pion_slab_idle). */
    for (long spin = 0; vm && spin < 100000000L; spin++) {
        pion_rt_allocator_stats(st, 14);
        if (st[13] < pending) break;
        top_yield();
    }
    if (vm) assert(st[13] < pending);
    assert(pion_chan_send(g_top_ch2, 3) == 1);
}

static void test_mt_slab_thread_owned_pages(void) {
    int64_t st[14];
    pion_rt_trim();
    pion_rt_allocator_stats(st, 14);
    g_top_vm = st[1] == 65536;
    atomic_store(&g_top_trim_ready, 0);
    atomic_store(&g_top_trim_go, 0);
#ifdef PION_TEST_SCOPE_REAP_HOOK
    size_t pages_base = pion_test_slab_vm_page_count();
#endif
    g_top_ch1 = pion_chan_new(4, 0);
    g_top_ch2 = pion_chan_new(4, 0);
    void *sc = pion_scope_begin();
    pion_scope_spawn(sc, top_owner_worker, NULL);
    pion_scope_spawn(sc, top_other_worker, NULL);
    pion_scope_end(sc);
    pion_rc_dec(g_top_ch1);
    pion_rc_dec(g_top_ch2);
    /* Both threads exited: their pages became orphans (never pointing at a
     * dead thread) and a trim unmaps the emptied ones. */
    pion_rt_trim();
#ifdef PION_TEST_SCOPE_REAP_HOOK
    assert(pion_test_slab_vm_page_count() <= pages_base);
#endif
    /* Orphans are adopted: allocation keeps working on every class. */
    for (int c = 0; c < 6; c++) {
        uint64_t *p = (uint64_t *)pion_alloc(g_slab_short_payloads[c], PION_TAG_STRUCT, NULL);
        p[0] = 0x7272u + (uint64_t)c;
        assert(p[0] == 0x7272u + (uint64_t)c);
        pion_rc_dec(p);
    }
    HOOK_ONLY("mt_slab_thread_owned_pages: mapped page count");
    printf("[PASS] mt_slab_thread_owned_pages (no cross-thread page reuse, exit orphaning, trim_pending_threads)\n");
}

static void test_mt_allocator_stats_concurrent_race(void) {
    atomic_store_explicit(&g_stats_race_stop, 0, memory_order_relaxed);
    atomic_store_explicit(&g_stats_race_reads, 0, memory_order_relaxed);
    void *reader_sc = pion_scope_begin();
    atomic_store_explicit(&g_stats_race_started, 0, memory_order_relaxed);
    for (int i = 0; i < STATS_RACE_READERS; i++) pion_scope_spawn(reader_sc, stats_race_reader, NULL);
    /* Handshake: the churn and trims below overlap running readers. */
    stats_race_wait(&g_stats_race_reads, 1);
    for (int round = 0; round < 16; round++) {
        void *sc = pion_scope_begin();
        for (int w = 0; w < 4; w++) {
            pion_scope_spawn(sc, stats_race_churn_worker, NULL);
        }
        if ((round & 3) == 0) pion_rt_trim();
        pion_scope_end(sc);
    }
    /* At least one snapshot taken after the reader started overlapping the
     * churn, whatever the scheduler did meanwhile. */
    stats_race_wait(&g_stats_race_reads, 2);
    atomic_store_explicit(&g_stats_race_stop, 1, memory_order_release);
    pion_scope_end(reader_sc);
    pion_rt_trim();
    printf("[PASS] mt_allocator_stats_concurrent_race (stats vs thread churn + trim, %d snapshots)\n",
           atomic_load_explicit(&g_stats_race_reads, memory_order_relaxed));
}

/* med_live_bytes (out[10]), large_live_bytes (out[11]) and large_cached_bytes
 * (out[12]): exact live counters and the large-VM reuse cache, single-threaded
 * and under concurrent alloc/free/trim. */
/* Same conditions as PION_USE_SLAB / PION_LARGE_VM in pion_rt.c (test_rt is
 * never built with the PION_RT_MALLOC overrides). */
#if defined(__SANITIZE_ADDRESS__) || defined(PION_TEST_NO_SLAB)
#define PION_TEST_LS_SLAB 0
#elif defined(__has_feature)
#if __has_feature(address_sanitizer)
#define PION_TEST_LS_SLAB 0
#else
#define PION_TEST_LS_SLAB 1
#endif
#else
#define PION_TEST_LS_SLAB 1
#endif
#if PION_TEST_LS_SLAB && (defined(__linux__) || defined(__APPLE__))
#define PION_TEST_LS_LVM 1
#else
#define PION_TEST_LS_LVM 0
#endif

#if PION_TEST_LS_LVM
/* Bytes the large-VM path maps for a block of `n` bytes: 64-byte prefix,
 * rounded to 16 KiB or the OS page when larger (Linux). */
static int64_t lvm_mapped(int64_t n) {
    int64_t pg = 16384;
#ifdef __linux__
    long os_pg = sysconf(_SC_PAGESIZE);
    if (os_pg > 16384 && (os_pg & (os_pg - 1)) == 0) pg = os_pg;
#endif
    return (n + 64 + pg - 1) & ~(pg - 1);
}
#endif

static void live_stats(int64_t st[13]) {
    for (int i = 0; i < 13; i++) st[i] = -1;
    pion_rt_allocator_stats(st, 13);
}

static _Atomic(int) g_live_stats_seed;

/* pion_scope_spawn freezes its argument as an RC object: the seed comes from a counter. */
static void live_stats_mt_worker(void *arg) {
    (void)arg;
    int seed = atomic_fetch_add_explicit(&g_live_stats_seed, 1, memory_order_relaxed) & 3;
    for (int r = 0; r < 24; r++) {
        void *m = pion_bytes_new((int64_t)(4096 << ((r + seed) % 6)));
        void *l = pion_bytes_new((int64_t)(300000 + 65536 * ((r * 7 + seed) % 9)));
        pion_bytes_set(l, 0, (int64_t)r);
        int64_t st[13];
        live_stats(st);
        assert(st[10] >= 4096 && st[12] >= 0);
#if PION_TEST_LS_LVM
        assert(st[11] >= 300000 && st[12] <= 64 * 1024 * 1024);
#endif
        pion_rc_dec(l);
        pion_rc_dec(m);
        if ((r & 7) == seed) pion_rt_trim();
    }
    pion_rt_trim_thread();
}

static void test_allocator_live_and_large_stats(void) {
    int64_t st0[13], st1[13], st2[13], st3[13];
    int64_t sent[14];
    for (int i = 0; i < 14; i++) sent[i] = 0x1122334455667788LL;
    pion_rt_allocator_stats(sent, 12);
    assert(sent[12] == 0x1122334455667788LL && sent[13] == 0x1122334455667788LL);
    pion_rt_trim();
    live_stats(st0);
#if !PION_TEST_LS_SLAB
    /* Non-slab runtime (ASan): every slot reads 0. */
    for (int i = 0; i < 13; i++) assert(st0[i] == 0);
    (void)live_stats_mt_worker;
    (void)st1;
    (void)st2;
    (void)st3;
    printf("[PASS] allocator_live_and_large_stats (non-slab zero path)\n");
    return;
#else
    assert(st0[1] == 65536);
    assert(st0[4] == 0 && st0[12] == 0 && st0[10] >= 0 && st0[11] >= 0);

    /* 1. Medium blocks: live while held, then cached in this thread, then trimmed. */
    void *meds[8];
    for (int i = 0; i < 4; i++) {
        meds[i] = pion_bytes_new(8192);
        meds[4 + i] = pion_bytes_new(65536);
    }
    live_stats(st1);
    int64_t med_held = st1[10] - st0[10];
    assert(med_held >= 4 * (8192 + 65536) && med_held <= 4 * (16384 + 131072));
    assert(st1[4] == st0[4]);
    for (int i = 0; i < 8; i++) pion_rc_dec(meds[i]);
    live_stats(st2);
    assert(st2[10] == st0[10]);
    assert(st2[4] == st0[4] + med_held);
    pion_rt_trim();
    live_stats(st3);
    assert(st3[4] == 0 && st3[10] == st0[10]);

    /* 2. Large blocks: mapped while held, kept in the 4-slot cache when freed,
     *    reused by a same-size allocation, unmapped by trim. */
#if PION_TEST_LS_LVM
    PionBytes *l512 = (PionBytes *)pion_bytes_new(512 * 1024);
    PionBytes *l2m = (PionBytes *)pion_bytes_new(2 * 1024 * 1024);
    memset(l512->data, 0x5A, 512 * 1024);
    memset(l2m->data, 0xA5, 2 * 1024 * 1024);
    live_stats(st1);
    int64_t large_held = st1[11] - st0[11];
    assert(large_held == lvm_mapped(512 * 1024) + lvm_mapped(2 * 1024 * 1024));
    assert(st1[12] == 0);
    uint8_t *addr512 = l512->data;
    pion_rc_dec(l512);
    pion_rc_dec(l2m);
    live_stats(st2);
    assert(st2[11] == st0[11]);
    assert(st2[12] == large_held);
    PionBytes *again = (PionBytes *)pion_bytes_new(512 * 1024);
    assert(again->data == addr512);
    assert(again->data[0] == 0 && again->data[512 * 1024 - 1] == 0);
    live_stats(st3);
    assert(st3[12] == lvm_mapped(2 * 1024 * 1024));
    assert(st3[11] - st0[11] == st2[12] - st3[12]);
    /* The payload begins 64 bytes into its page, and a length that leaves less
     * than that in its last granule takes one more. */
    assert(((uintptr_t)again->data & 4095u) == 64u);
    pion_rc_dec(again);
    pion_rt_trim();
    live_stats(st1);
    PionBytes *tight = (PionBytes *)pion_bytes_new(512 * 1024 - 32);
    assert(((uintptr_t)tight->data & 4095u) == 64u);
    live_stats(st2);
    assert(st2[11] - st1[11] == lvm_mapped(512 * 1024 - 32));
    pion_rc_dec(tight);
#if defined(__linux__) && !defined(PION_TEST_HAS_SAN)
    /* 8 MiB touched, freed into the cache (still resident), then trimmed: RSS
     * goes back to the kernel. */
    PionBytes *big = (PionBytes *)pion_bytes_new(8 * 1024 * 1024);
    memset(big->data, 0x33, 8 * 1024 * 1024);
    pion_rc_dec(big);
    uint64_t rss_cached = pion_test_linux_rss_bytes();
    live_stats(st1);
    assert(st1[12] >= 8 * 1024 * 1024);
    pion_rt_trim();
    uint64_t rss_trimmed = pion_test_linux_rss_bytes();
    assert(rss_cached >= rss_trimmed + 6ULL * 1024 * 1024);
#endif
    pion_rt_trim();
    live_stats(st1);
    assert(st1[11] == st0[11] && st1[12] == 0);

    /* 3. A 32 MiB payload plus its prefix is too large to cache. */
    const int64_t mib = 1024 * 1024;
    PionBytes *huge = (PionBytes *)pion_bytes_new(32 * mib);
    huge->data[32 * mib - 1] = 1;
    live_stats(st1);
    assert(st1[11] - st0[11] == lvm_mapped(32 * mib));
    pion_rc_dec(huge);
    live_stats(st2);
    assert(st2[11] == st0[11] && st2[12] == 0);

    /* Two 4K frames fit together. Inserting the second must evict both
     * smaller blocks even though the fourth slot is still empty. */
    const int64_t frame = 3840 * 2160 * 4;
    void *older = pion_bytes_new(4 * mib);
    void *newer = pion_bytes_new(8 * mib);
    PionBytes *first = (PionBytes *)pion_bytes_new(frame);
    PionBytes *last = (PionBytes *)pion_bytes_new(frame);
    uintptr_t addr = (uintptr_t)last->data;
    last->data[0] = last->data[frame - 1] = 0xab;
    pion_rc_dec(older);
    pion_rc_dec(newer);
    pion_rc_dec(first);
    live_stats(st1);
    assert(st1[12] == lvm_mapped(4 * mib) + lvm_mapped(8 * mib) + lvm_mapped(frame));
    pion_rc_dec(last);
    live_stats(st2);
    assert(st2[11] == st0[11] && st2[12] == 2 * lvm_mapped(frame) && st2[12] <= 64 * mib);
    PionBytes *hit = (PionBytes *)pion_bytes_new(frame);
    assert((uintptr_t)hit->data == addr && hit->data[0] == 0 && hit->data[frame - 1] == 0);
    live_stats(st3);
    assert(st3[12] == lvm_mapped(frame) && st3[11] - st0[11] == st3[12]);
    pion_rc_dec(hit);
    pion_rt_trim();
    live_stats(st1);
    assert(st1[11] == st0[11] && st1[12] == 0);

    /* Unmatched alloc must evict oldest LRU slots before mmap so cached + live
     * does not stack past 64 MiB (e.g. 4 x 16.7 MB cached + 24.1 MB miss). */
    const int64_t qsz = 16700000;
    const int64_t spk = 24100000;
    PionBytes *q[4];
    uintptr_t qaddr[4];
    for (int i = 0; i < 4; i++) {
        q[i] = (PionBytes *)pion_bytes_new(qsz);
        qaddr[i] = (uintptr_t)q[i]->data;
    }
    for (int i = 0; i < 4; i++) pion_rc_dec(q[i]);
    live_stats(st1);
    assert(st1[11] == st0[11] && st1[12] == 4 * lvm_mapped(qsz) && st1[12] <= 64 * mib);
    PionBytes *spike = (PionBytes *)pion_bytes_new(spk);
    live_stats(st2);
    assert(st2[11] - st0[11] == lvm_mapped(spk));
    assert(st2[12] == 2 * lvm_mapped(qsz));
    assert((st2[11] - st0[11]) + st2[12] <= 64 * mib);
    pion_rc_dec(spike);
    live_stats(st3);
    assert(st3[11] == st0[11] && st3[12] == lvm_mapped(spk) + 2 * lvm_mapped(qsz));
    assert(st3[12] <= 64 * mib);
    /* MRU of the four (q[3]) stayed cached; freeing spike kept q[3] and q[2]. */
    PionBytes *qhit = (PionBytes *)pion_bytes_new(qsz);
    assert((uintptr_t)qhit->data == qaddr[3]);
    pion_rc_dec(qhit);

    /* Same-size 2 x 16 MiB reuse still hits the cache every round with no eviction. */
    pion_rt_trim();
    const uint32_t s16 = (uint32_t)(sizeof(PionString) + (size_t)(16 * mib) + 1u);
    void *r0 = pion_alloc_uninit(s16, PION_TAG_STRING, NULL);
    void *r1 = pion_alloc_uninit(s16, PION_TAG_STRING, NULL);
    uintptr_t ra0 = (uintptr_t)r0, ra1 = (uintptr_t)r1;
    pion_rc_dec(r0);
    pion_rc_dec(r1);
    live_stats(st1);
    assert(st1[12] == 2 * lvm_mapped((int64_t)s16));
    for (int round = 0; round < 5; round++) {
        void *a = pion_alloc_uninit(s16, PION_TAG_STRING, NULL);
        void *b = pion_alloc_uninit(s16, PION_TAG_STRING, NULL);
        assert(((uintptr_t)a == ra0 && (uintptr_t)b == ra1) ||
               ((uintptr_t)a == ra1 && (uintptr_t)b == ra0));
        live_stats(st2);
        assert(st2[12] == 0);
        pion_rc_dec(a);
        pion_rc_dec(b);
        live_stats(st2);
        assert(st2[12] == st1[12]);
    }
    /* An alloc >= 64 MiB evicts the entire cache before mapping. */
    PionBytes *full = (PionBytes *)pion_bytes_new(64 * mib);
    live_stats(st2);
    assert(st2[12] == 0 && st2[11] - st0[11] == lvm_mapped(64 * mib));
    pion_rc_dec(full);
    pion_rt_trim();
    live_stats(st1);
    assert(st1[11] == st0[11] && st1[12] == 0);
#else
    /* Slab without large-VM (Windows): medium counters run, large ones stay 0. */
    void *nolvm = pion_bytes_new(512 * 1024);
    live_stats(st1);
    assert(st1[11] == 0 && st1[12] == 0);
    pion_rc_dec(nolvm);
#endif

    /* Live blocks above the slab classes (out[14]), whatever their size or the
     * platform: one each, unchanged by growing in place, gone when freed. */
    int64_t big0[15], big1[15];
    pion_rt_allocator_stats(big0, 15);
    void *bigs[3] = { pion_bytes_new(8192), pion_bytes_new(131072), pion_bytes_new(512 * 1024) };
    pion_rt_allocator_stats(big1, 15);
    assert(big1[14] == big0[14] + 3);
    for (int i = 0; i < 3; i++) pion_rc_dec(bigs[i]);
    void *grown = pion_arr_new(0, 0);
    for (int64_t i = 0; i < 200000; i++) pion_arr_push(grown, i);
    pion_rt_allocator_stats(big1, 15);
    assert(big1[14] == big0[14] + 1);
    pion_rc_dec(grown);
    pion_rt_allocator_stats(big1, 15);
    assert(big1[14] == big0[14]);

    /* 4. Four threads allocate, free and trim concurrently: the live counters
     *    come back to the baseline once every block is freed. */
    void *sc = pion_scope_begin();
    for (int w = 0; w < 4; w++) {
        pion_scope_spawn(sc, live_stats_mt_worker, NULL);
    }
    pion_scope_end(sc);
    pion_rt_trim();
    live_stats(st1);
    assert(st1[10] == st0[10] && st1[11] == st0[11] && st1[12] == 0);
    pion_rt_allocator_stats(big1, 15);
    assert(big1[14] == big0[14]);
    printf("[PASS] allocator_live_and_large_stats (medium live/cached, large live/cached/reuse/trim%s, 4K reuse, 64 MiB cap, 4-thread churn)\n",
#if defined(__linux__) && !defined(PION_TEST_HAS_SAN)
           " + RSS"
#else
           ""
#endif
    );
#endif
}

static void test_st_frozen_array_med_trim_drop(void) {
    /* Regression: in ST mode, pion_rt_trim() followed by dropping a frozen Array
     * holding Bytes(16384) elements must never trigger a lazy slab flush inside
     * drop or corrupt hdr->flags. */
    void *arr = pion_arr_new(8, 1);
    for (int i = 0; i < 8; i++) {
        void *b = pion_bytes_new(16384);
        pion_bytes_set(b, 0, i + 1);
        pion_arr_push_owned(arr, (int64_t)(uintptr_t)b);
    }
    pion_rc_freeze(arr);
    pion_rt_trim();
    pion_rc_dec(arr);
    pion_rt_trim();
    printf("[PASS] st_frozen_array_med_trim_drop (ST trim + frozen Array[Bytes(16384)] drop)\n");
}

static void test_st_med32k_cache_cap(void) {
#if PION_TEST_LS_SLAB
    /* Allocating and freeing 20 exact 32 KiB medium blocks (mcls = 3,
     * PION_MED_BASE_BYTES << 3) must retain exactly 16 in TLS med_free
     * (overflowing the other 4), and pion_rt_trim() must drain them to 0. */
    const uint32_t total = 32768u;
    const uint32_t payload = total - (uint32_t)sizeof(PionHeader);
    void *ptrs[20];
    int64_t st[7] = {0};

    pion_rt_trim();
    for (int i = 0; i < 20; i++) {
        ptrs[i] = pion_alloc_uninit(payload, PION_TAG_STRUCT, NULL);
        ((uint8_t *)ptrs[i])[0] = (uint8_t)i;
        ((uint8_t *)ptrs[i])[payload - 1] = (uint8_t)(i ^ 0xFF);
    }
    for (int i = 0; i < 20; i++) {
        assert(((uint8_t *)ptrs[i])[0] == (uint8_t)i);
        assert(((uint8_t *)ptrs[i])[payload - 1] == (uint8_t)(i ^ 0xFF));
        pion_rc_dec(ptrs[i]);
    }
    pion_rt_allocator_stats(st, 7);
    assert(st[4] == (int64_t)(16u * total));
    pion_rt_trim();
    pion_rt_allocator_stats(st, 7);
    assert(st[4] == 0);
    printf("[PASS] st_med32k_cache_cap (16/20 x 32 KiB retained in TLS, drained by trim)\n");
#else
    printf("[SKIP] st_med32k_cache_cap (non-slab build)\n");
#endif
}

#if defined(__linux__) && !defined(__GLIBC__) && !defined(__ANDROID__) && !defined(__OHOS__)
extern void *mi_malloc(size_t) __attribute__((weak));
#endif

static void test_st_med_mmap_tiers(void) {
#if PION_TEST_LS_SLAB
    /* Cover all medium tiers >= 32 KiB (mcls 3..6: 32K/64K/128K/256K).
     * On non-glibc Linux static builds (PION_MUSL_MED_MMAP), each block must
     * be page-aligned from anonymous mmap rather than offset by an allocator
     * header; TLS med_free retains up to max_c blocks, overflows directly to
     * munmap/free, and pion_rt_trim() drains med_cached_bytes back to 0. */
    static const struct { uint32_t sz; uint32_t cap; } tiers[] = {
        {  32768u, 16u },
        {  65536u,  4u },
        { 131072u,  4u },
        { 262144u,  2u },
    };
    for (size_t t = 0; t < sizeof(tiers) / sizeof(tiers[0]); t++) {
        uint32_t sz = tiers[t].sz;
        uint32_t cap = tiers[t].cap;
        uint32_t cnt = cap + 4u;
        uint32_t payload = sz - (uint32_t)sizeof(PionHeader);
        void *bptrs[20];
        void *optrs[20];
        int64_t st0[15] = {0}, st[15] = {0};

        pion_rt_trim();
        pion_rt_allocator_stats(st0, 15);
        for (uint32_t i = 0; i < cnt; i++) {
            bptrs[i] = pion_bytes_new((int64_t)sz);
            uint8_t *bd = ((PionBytes *)bptrs[i])->data;
#if defined(__linux__) && !defined(__GLIBC__) && !defined(__ANDROID__) && !defined(__OHOS__) && (!defined(PION_MUSL_MED_MMAP) || PION_MUSL_MED_MMAP)
            if (st0[1] == 65536 && mi_malloc == NULL) assert(((uintptr_t)bd & 4095u) == 0u);
#endif
            bd[0] = (uint8_t)(0x10u + i);
            bd[sz / 2u] = (uint8_t)(0x40u + i);
            bd[sz - 1u] = (uint8_t)(0x90u + i);
        }
        pion_rt_allocator_stats(st, 15);
        assert(st[10] - st0[10] == (int64_t)cnt * (int64_t)sz);
        for (uint32_t i = 0; i < cnt; i++) {
            uint8_t *bd = ((PionBytes *)bptrs[i])->data;
            assert(bd[0] == (uint8_t)(0x10u + i));
            assert(bd[sz / 2u] == (uint8_t)(0x40u + i));
            assert(bd[sz - 1u] == (uint8_t)(0x90u + i));
            pion_rc_dec(bptrs[i]);
        }
        pion_rt_allocator_stats(st, 15);
        assert(st[10] == st0[10]);
        assert(st[4] == (int64_t)cap * (int64_t)sz);
        pion_rt_trim();
        pion_rt_allocator_stats(st, 15);
        assert(st[4] == 0);

        /* Also exercise PION_FLAG_MED_CACHE headers across the same tiers. */
        for (uint32_t i = 0; i < cnt; i++) {
            optrs[i] = pion_alloc_uninit(payload, PION_TAG_STRUCT, NULL);
#if defined(__linux__) && !defined(__GLIBC__) && !defined(__ANDROID__) && !defined(__OHOS__) && (!defined(PION_MUSL_MED_MMAP) || PION_MUSL_MED_MMAP)
            if (st0[1] == 65536 && mi_malloc == NULL) assert(((uintptr_t)(((PionHeader *)optrs[i]) - 1) & 4095u) == 0u);
#endif
            ((uint8_t *)optrs[i])[0] = (uint8_t)(0x20u + i);
            ((uint8_t *)optrs[i])[payload - 1u] = (uint8_t)(0x70u + i);
        }
        for (uint32_t i = 0; i < cnt; i++) {
            assert(((uint8_t *)optrs[i])[0] == (uint8_t)(0x20u + i));
            assert(((uint8_t *)optrs[i])[payload - 1u] == (uint8_t)(0x70u + i));
            pion_rc_dec(optrs[i]);
        }
        pion_rt_allocator_stats(st, 15);
        assert(st[4] == (int64_t)cap * (int64_t)sz);
        pion_rt_trim();
        pion_rt_allocator_stats(st, 15);
        assert(st[4] == 0);
    }
    printf("[PASS] st_med_mmap_tiers (32K/64K/128K/256K align/cap/overflow/trim)\n");
#else
    printf("[SKIP] st_med_mmap_tiers (non-slab build)\n");
#endif
}

static void test_st_med_chunk_tiers(void) {
#if PION_TEST_LS_SLAB
    /* Cover mcls 0..2 (4K/8K/16K: 63/31/15 slots per 256 KiB-aligned chunk).
     * Exercises alignment (on non-glibc Linux), multi-chunk overflow, full ->
     * partial relink, empty chunk reclaim, reuse without overlap, PION_FLAG_MED_CACHE,
     * and exact accounting conservation across pion_rt_trim(). */
    static const struct { uint32_t sz; uint32_t slots; } tiers[] = {
        {  4096u, 63u },
        {  8192u, 31u },
        { 16384u, 15u },
    };
    for (size_t t = 0; t < sizeof(tiers) / sizeof(tiers[0]); t++) {
        uint32_t sz = tiers[t].sz;
        uint32_t slots = tiers[t].slots;
        uint32_t cnt = slots * 2u + 5u;
        uint32_t payload = sz - (uint32_t)sizeof(PionHeader);
        void *bptrs[140];
        int64_t st0[15] = {0}, st[15] = {0};

        pion_rt_trim();
        pion_rt_allocator_stats(st0, 15);
        for (uint32_t i = 0; i < cnt; i++) {
            bptrs[i] = pion_bytes_new((int64_t)sz);
            uint8_t *bd = ((PionBytes *)bptrs[i])->data;
#if defined(__linux__) && !defined(__GLIBC__) && !defined(__ANDROID__) && !defined(__OHOS__) && (!defined(PION_MUSL_MED_MMAP) || PION_MUSL_MED_MMAP)
            if (st0[1] == 65536 && mi_malloc == NULL) assert(((uintptr_t)bd & (sz - 1u)) == 0u);
#endif
            bd[0] = (uint8_t)(0x10u + i);
            bd[sz / 2u] = (uint8_t)(0x50u + i);
            bd[sz - 1u] = (uint8_t)(0xA0u + i);
        }
        pion_rt_allocator_stats(st, 15);
        assert(st[10] - st0[10] == (int64_t)cnt * (int64_t)sz);

        /* Free first chunk's worth (forces full -> partial relink after TLS fills)
         * plus a slice of the second chunk, trim so TLS drains and chunk 0 hits
         * empty -> munmap while chunks 1..2 stay live, then reallocate to test reuse. */
        uint32_t free_n = slots + 17u;
        if (free_n > cnt) free_n = cnt;
        for (uint32_t i = 0; i < free_n; i++) {
            uint8_t *bd = ((PionBytes *)bptrs[i])->data;
            assert(bd[0] == (uint8_t)(0x10u + i));
            assert(bd[sz / 2u] == (uint8_t)(0x50u + i));
            assert(bd[sz - 1u] == (uint8_t)(0xA0u + i));
            pion_rc_dec(bptrs[i]);
            bptrs[i] = NULL;
        }
        pion_rt_trim();
        pion_rt_allocator_stats(st, 15);
        assert(st[4] == 0);
        assert(st[10] - st0[10] == (int64_t)(cnt - free_n) * (int64_t)sz);
        for (uint32_t i = 0; i < free_n; i++) {
            bptrs[i] = pion_bytes_new((int64_t)sz);
            uint8_t *bd = ((PionBytes *)bptrs[i])->data;
#if defined(__linux__) && !defined(__GLIBC__) && !defined(__ANDROID__) && !defined(__OHOS__) && (!defined(PION_MUSL_MED_MMAP) || PION_MUSL_MED_MMAP)
            if (st0[1] == 65536 && mi_malloc == NULL) assert(((uintptr_t)bd & (sz - 1u)) == 0u);
#endif
            bd[0] = (uint8_t)(0x30u + i);
            bd[sz - 1u] = (uint8_t)(0xC0u + i);
        }
        for (uint32_t i = 0; i < cnt; i++) {
            uint8_t *bd = ((PionBytes *)bptrs[i])->data;
            uint8_t want0 = (uint8_t)((i < free_n ? 0x30u : 0x10u) + i);
            uint8_t want1 = (uint8_t)((i < free_n ? 0xC0u : 0xA0u) + i);
            assert(bd[0] == want0);
            assert(bd[sz - 1u] == want1);
            pion_rc_dec(bptrs[i]);
        }
        pion_rt_allocator_stats(st, 15);
        assert(st[10] == st0[10]);
        assert(st[4] == (int64_t)(16u * sz));
        pion_rt_trim();
        pion_rt_allocator_stats(st, 15);
        assert(st[4] == 0);

        /* Also exercise PION_FLAG_MED_CACHE headers across mcls 0..2. */
        for (uint32_t i = 0; i < cnt; i++) {
            bptrs[i] = pion_alloc_uninit(payload, PION_TAG_STRUCT, NULL);
#if defined(__linux__) && !defined(__GLIBC__) && !defined(__ANDROID__) && !defined(__OHOS__) && (!defined(PION_MUSL_MED_MMAP) || PION_MUSL_MED_MMAP)
            if (st0[1] == 65536 && mi_malloc == NULL) assert(((uintptr_t)(((PionHeader *)bptrs[i]) - 1) & (sz - 1u)) == 0u);
#endif
            ((uint8_t *)bptrs[i])[0] = (uint8_t)(0x20u + i);
            ((uint8_t *)bptrs[i])[payload - 1u] = (uint8_t)(0x70u + i);
        }
        for (uint32_t i = 0; i < cnt; i++) {
            assert(((uint8_t *)bptrs[i])[0] == (uint8_t)(0x20u + i));
            assert(((uint8_t *)bptrs[i])[payload - 1u] == (uint8_t)(0x70u + i));
            pion_rc_dec(bptrs[i]);
        }
        pion_rt_allocator_stats(st, 15);
        assert(st[10] == st0[10]);
        assert(st[4] == (int64_t)(16u * sz));
        pion_rt_trim();
        pion_rt_allocator_stats(st, 15);
        assert(st[4] == 0);
    }
    printf("[PASS] st_med_chunk_tiers (4K/8K/16K align/relink/reuse/trim)\n");
#else
    printf("[SKIP] st_med_chunk_tiers (non-slab build)\n");
#endif
}

static void test_st_med_zero_reuse(void) {
#if PION_TEST_LS_SLAB
    /* Regression test for medium-tier zero-initialization across every reuse
     * path: TLS med_free hits, partial chunk-pool slot reuse (mcls 0..2:
     * 4/8/16 KiB), fresh anonymous mmap pages (mcls 3..6: 32/64/128/256 KiB),
     * and non-power-of-two lengths sharing a larger tier slot. */
    static const struct { uint32_t sz; uint32_t slots; } chunk_tiers[] = {
        {  4096u, 63u },
        {  8192u, 31u },
        { 16384u, 15u },
    };
    int64_t st0[15] = {0}, st[15] = {0};
    pion_rt_trim();
    pion_rt_allocator_stats(st0, 15);

    /* 1. mcls 0..2: exercise both TLS med_free dirty hits and partial chunk
     *    pool dirty reuse (keep slot 0 pinned so the chunk stays partial across
     *    pion_rt_trim() instead of unmapping, then re-acquire and check all bytes). */
    for (size_t t = 0; t < sizeof(chunk_tiers) / sizeof(chunk_tiers[0]); t++) {
        uint32_t sz = chunk_tiers[t].sz;
        uint32_t cnt = chunk_tiers[t].slots + 20u;
        void *ptrs[96];

        /* 1a. TLS med_free hit reuse */
        for (uint32_t i = 0; i < 8u; i++) {
            ptrs[i] = pion_bytes_new((int64_t)sz);
            assert_all_zero_bytes(((PionBytes *)ptrs[i])->data, sz);
            memset(((PionBytes *)ptrs[i])->data, 0xA5, sz);
        }
        for (uint32_t i = 0; i < 8u; i++) pion_rc_dec(ptrs[i]);
        for (uint32_t i = 0; i < 8u; i++) {
            ptrs[i] = pion_bytes_new((int64_t)sz);
            assert_all_zero_bytes(((PionBytes *)ptrs[i])->data, sz);
            memset(((PionBytes *)ptrs[i])->data, 0x5A, sz);
        }
        for (uint32_t i = 0; i < 8u; i++) pion_rc_dec(ptrs[i]);
        pion_rt_trim();

        /* 1b. Partial chunk pool dirty reuse across trim */
        for (uint32_t i = 0; i < cnt; i++) {
            ptrs[i] = pion_bytes_new((int64_t)sz);
            assert_all_zero_bytes(((PionBytes *)ptrs[i])->data, sz);
            memset(((PionBytes *)ptrs[i])->data, 0xA5, sz);
        }
        /* Keep indices 0 and chunk_tiers[t].slots live so both chunks remain partial. */
        uint32_t pin2 = chunk_tiers[t].slots;
        for (uint32_t i = 1u; i < cnt; i++) {
            if (i == pin2) continue;
            pion_rc_dec(ptrs[i]);
            ptrs[i] = NULL;
        }
        pion_rt_trim();
        for (uint32_t i = 1u; i < cnt; i++) {
            if (i == pin2) continue;
            ptrs[i] = pion_bytes_new((int64_t)sz);
            assert_all_zero_bytes(((PionBytes *)ptrs[i])->data, sz);
            memset(((PionBytes *)ptrs[i])->data, 0xA5, sz);
        }
        for (uint32_t i = 0; i < cnt; i++) pion_rc_dec(ptrs[i]);
        pion_rt_trim();
    }

    /* 2. mcls 3..6 (32K/64K/128K/256K): mix of TLS med_free dirty reuse and
     *    fresh OS allocation (fresh MAP_ANONYMOUS on musl, calloc on heap). */
    static const uint32_t mmap_sizes[] = { 32768u, 65536u, 131072u, 262144u };
    for (size_t t = 0; t < sizeof(mmap_sizes) / sizeof(mmap_sizes[0]); t++) {
        uint32_t sz = mmap_sizes[t];
        void *ptrs[20];
        for (uint32_t i = 0; i < 20u; i++) {
            ptrs[i] = pion_bytes_new((int64_t)sz);
            assert_all_zero_bytes(((PionBytes *)ptrs[i])->data, sz);
            memset(((PionBytes *)ptrs[i])->data, 0xA5, sz);
        }
        /* Free without trim: first cap blocks stay in TLS med_free, rest go to OS. */
        for (uint32_t i = 0; i < 20u; i++) pion_rc_dec(ptrs[i]);
        for (uint32_t i = 0; i < 20u; i++) {
            ptrs[i] = pion_bytes_new((int64_t)sz);
            assert_all_zero_bytes(((PionBytes *)ptrs[i])->data, sz);
            memset(((PionBytes *)ptrs[i])->data, 0xA5, sz);
        }
        for (uint32_t i = 0; i < 20u; i++) pion_rc_dec(ptrs[i]);
        pion_rt_trim();
        /* Re-allocate after trim: every block comes from fresh OS/allocator backing. */
        for (uint32_t i = 0; i < 8u; i++) {
            ptrs[i] = pion_bytes_new((int64_t)sz);
            assert_all_zero_bytes(((PionBytes *)ptrs[i])->data, sz);
        }
        for (uint32_t i = 0; i < 8u; i++) pion_rc_dec(ptrs[i]);
        pion_rt_trim();
    }

    /* 3. Non-power-of-two lengths reusing full-tier dirty slots (and tail safety). */
    static const struct { uint32_t full; uint32_t part; } sub_cases[] = {
        {   8192u,   5000u },
        {  65536u,  40000u },
        { 131072u,  70000u },
    };
    for (size_t t = 0; t < sizeof(sub_cases) / sizeof(sub_cases[0]); t++) {
        void *a = pion_bytes_new((int64_t)sub_cases[t].full);
        memset(((PionBytes *)a)->data, 0xA5, sub_cases[t].full);
        pion_rc_dec(a);

        void *b = pion_bytes_new((int64_t)sub_cases[t].part);
        assert_all_zero_bytes(((PionBytes *)b)->data, sub_cases[t].part);
        memset(((PionBytes *)b)->data, 0x3C, sub_cases[t].part);
        pion_rc_dec(b);

        void *c = pion_bytes_new((int64_t)sub_cases[t].full);
        assert_all_zero_bytes(((PionBytes *)c)->data, sub_cases[t].full);
        pion_rc_dec(c);
        pion_rt_trim();
    }

    pion_rt_allocator_stats(st, 15);
    assert(st[4] == 0);
    assert(st[10] == st0[10]);
    printf("[PASS] st_med_zero_reuse (4K..256K dirty med_free/partial/fresh/sub-tier zeroing)\n");
#else
    printf("[SKIP] st_med_zero_reuse (non-slab build)\n");
#endif
}

#if PION_TEST_LS_SLAB
typedef struct MedChunkXferEnv {
    void *ch;
    uint32_t sz;
    uint32_t count;
    uint32_t id;
    int role; /* 0 = producer, 1 = consumer */
} MedChunkXferEnv;

static void med_chunk_xfer_worker(void *arg) {
    MedChunkXferEnv *e = (MedChunkXferEnv *)arg;
    if (e->role == 0) {
        for (uint32_t i = 0; i < e->count; i++) {
            void *b = pion_bytes_new((int64_t)e->sz);
            uint8_t *d = ((PionBytes *)b)->data;
            uint8_t tag = (uint8_t)((i + e->id * 37u) & 0xFFu);
            d[0] = tag;
            d[e->sz / 2u] = (uint8_t)(tag ^ 0x5Au);
            d[e->sz - 1u] = (uint8_t)((tag * 7u + e->sz) & 0xFFu);
            pion_rc_freeze(b);
            int32_t ok = pion_chan_send(e->ch, (int64_t)(uintptr_t)b);
            assert(ok == 1);
            pion_rc_dec(b);
        }
    } else {
        for (uint32_t i = 0; i < e->count; i++) {
            int64_t v = 0;
            int32_t ok = pion_chan_recv(e->ch, &v);
            assert(ok == 1);
            void *b = (void *)(uintptr_t)v;
            uint8_t *d = ((PionBytes *)b)->data;
            uint8_t tag = d[0];
            assert(d[e->sz / 2u] == (uint8_t)(tag ^ 0x5Au));
            assert(d[e->sz - 1u] == (uint8_t)((tag * 7u + e->sz) & 0xFFu));
            pion_rc_dec(b);
        }
    }
    pion_rc_dec(e->ch);
}
#endif

static void test_mt_med_chunk_cross_free(void) {
#if PION_TEST_LS_SLAB
    /* Producers allocate >1 full 256 KiB chunk of 4K/8K/16K blocks, freeze them,
     * and hand them over a Channel so separate consumers free them cross-thread
     * back into the originating chunks (exercising full -> partial relink and
     * chunk munmap under concurrent access). */
    static const uint32_t sizes[3] = { 4096u, 8192u, 16384u };
    int64_t st0[15] = {0}, st[15] = {0};
    pion_rt_trim();
    pion_rt_allocator_stats(st0, 15);
    for (size_t s = 0; s < 3; s++) {
        void *ch = pion_chan_new(64, 1);
        void *scope = pion_scope_begin();
        uint32_t cnt = 200u;
        MedChunkXferEnv *envs[4];
        for (int i = 0; i < 4; i++) {
            envs[i] = (MedChunkXferEnv *)pion_alloc_uninit((uint32_t)sizeof(MedChunkXferEnv), PION_TAG_STRUCT, NULL);
            envs[i]->ch = ch;
            envs[i]->sz = sizes[s];
            envs[i]->count = cnt;
            envs[i]->id = (uint32_t)i;
            envs[i]->role = i & 1;
            pion_rc_inc(ch);
            pion_rc_freeze(envs[i]);
            pion_scope_spawn(scope, med_chunk_xfer_worker, envs[i]);
            pion_rc_dec(envs[i]);
        }
        pion_scope_end(scope);
        pion_rc_dec(ch);
    }
    pion_rt_trim();
    pion_rt_allocator_stats(st, 15);
    assert(st[4] == 0);
    assert(st[10] == st0[10]);
    printf("[PASS] mt_med_chunk_cross_free (4K/8K/16K cross-thread frozen free + trim)\n");
#else
    printf("[SKIP] mt_med_chunk_cross_free (non-slab build)\n");
#endif
}

/* ============================================================================
 * TP Cache: ST -> MT transition, 80-thread concurrent overflow (>64 slots),
 * multi-round thread churn (TCB reuse), and pion_cur_tid() during exit drops.
 * ============================================================================ */

typedef struct TpChurnObj {
    uint64_t expected_tid;
} TpChurnObj;

static uint32_t g_tp_churn_tl_cell = 0;
static _Atomic int64_t g_tp_churn_exit_drops = 0;
static _Atomic int64_t g_tp_churn_exit_tid_ok = 0;
static _Atomic uint64_t g_tp_churn_tids[80];
static _Atomic uint32_t g_tp_churn_idx = 0;
static void *g_tp_churn_ready_ch = NULL;
static void *g_tp_churn_go_ch = NULL;

static void tp_churn_obj_drop(void *payload) {
    TpChurnObj *o = (TpChurnObj *)payload;
    /* Calling pion_cur_tid() inside a #thread_local exit destructor exercises
     * the post-slot-clear fallback path in pion_thread_exit(). */
    uint64_t cur = pion_cur_tid();
    if (cur == o->expected_tid && cur > 1u) {
        atomic_fetch_add_explicit(&g_tp_churn_exit_tid_ok, 1, memory_order_relaxed);
    }
    atomic_fetch_add_explicit(&g_tp_churn_exit_drops, 1, memory_order_relaxed);
}

static uint64_t tp_churn_tl_init(void) {
    TpChurnObj *o = (TpChurnObj *)pion_alloc((uint32_t)sizeof(TpChurnObj), PION_TAG_STRUCT, tp_churn_obj_drop);
    o->expected_tid = pion_cur_tid();
    return (uint64_t)(uintptr_t)o;
}

static void tp_churn_worker(void *env) {
    (void)env;
    uint64_t tid0 = pion_cur_tid();
    assert(tid0 > 1u);
    for (int i = 0; i < 64; i++) {
        assert(pion_cur_tid() == tid0);
    }

    uint32_t slot = atomic_fetch_add_explicit(&g_tp_churn_idx, 1u, memory_order_relaxed);
    assert(slot < 80u);
    atomic_store_explicit(&g_tp_churn_tids[slot], tid0, memory_order_relaxed);

    /* Bind a #thread_local RC object whose drop calls pion_cur_tid(). */
    TpChurnObj *tl_obj = (TpChurnObj *)(uintptr_t)pion_tl_get(&g_tp_churn_tl_cell, tp_churn_tl_init, 1);
    assert(tl_obj != NULL && tl_obj->expected_tid == tid0);
    assert(pion_hdr_owner(tl_obj) == (uint32_t)tid0);

    /* Hold all 80 workers live simultaneously to exceed the 64-slot TP cache. */
    assert(pion_chan_send(g_tp_churn_ready_ch, (int64_t)tid0) == 1);
    int64_t go_val = 0;
    assert(pion_chan_recv(g_tp_churn_go_ch, &go_val) == 1 && go_val == 1);

    /* Re-verify tid stability, local RC alloc/freeze/drop, and TLS after barrier. */
    for (int i = 0; i < 64; i++) {
        assert(pion_cur_tid() == tid0);
    }
    void *n = test_node_new((int64_t)tid0, NULL);
    assert(pion_hdr_owner(n) == (uint32_t)tid0);
    pion_rc_freeze(n);
    assert(pion_hdr_owner(n) == 0u);
    pion_rc_dec(n);
    assert((TpChurnObj *)(uintptr_t)pion_tl_get(&g_tp_churn_tl_cell, tp_churn_tl_init, 1) == tl_obj);
}

static void test_mt_tp_cache_churn(void) {
    const int kRounds = 3;
    const int kThreads = 80; /* > 64 TP cache slots to exercise 4-probe overflow */
    pion_enter_mt();
    for (int i = 0; i < 1000; i++) {
        assert(pion_cur_tid() == 1u);
    }

    for (int r = 0; r < kRounds; r++) {
        atomic_store_explicit(&g_tp_churn_idx, 0u, memory_order_relaxed);
        int64_t drops0 = atomic_load_explicit(&g_tp_churn_exit_drops, memory_order_relaxed);
        int64_t tid_ok0 = atomic_load_explicit(&g_tp_churn_exit_tid_ok, memory_order_relaxed);
        int64_t node_drops0 = atomic_load_explicit(&g_drop_count, memory_order_relaxed);

        g_tp_churn_ready_ch = pion_chan_new(kThreads, 0);
        g_tp_churn_go_ch = pion_chan_new(kThreads, 0);
        void *env = pion_alloc(8u, PION_TAG_STRUCT, NULL);
        void *sc = pion_scope_begin();
        for (int i = 0; i < kThreads; i++) {
            pion_scope_spawn(sc, tp_churn_worker, env);
        }
        /* Wait until all 80 threads are live concurrently, then release them. */
        for (int i = 0; i < kThreads; i++) {
            int64_t v = 0;
            assert(pion_chan_recv(g_tp_churn_ready_ch, &v) == 1 && v > 1);
        }
        for (int i = 0; i < kThreads; i++) {
            assert(pion_chan_send(g_tp_churn_go_ch, 1) == 1);
        }
        pion_scope_end(sc);
        pion_rc_dec(env);
        pion_rc_dec(g_tp_churn_ready_ch);
        pion_rc_dec(g_tp_churn_go_ch);
        g_tp_churn_ready_ch = NULL;
        g_tp_churn_go_ch = NULL;

        /* Verify all 80 worker tids were unique and exit drops completed cleanly. */
        assert(atomic_load_explicit(&g_tp_churn_idx, memory_order_relaxed) == (uint32_t)kThreads);
        for (int i = 0; i < kThreads; i++) {
            uint64_t ti = atomic_load_explicit(&g_tp_churn_tids[i], memory_order_relaxed);
            assert(ti > 1u);
            for (int j = i + 1; j < kThreads; j++) {
                assert(ti != atomic_load_explicit(&g_tp_churn_tids[j], memory_order_relaxed));
            }
        }
        assert(atomic_load_explicit(&g_tp_churn_exit_drops, memory_order_relaxed) - drops0 == kThreads);
        assert(atomic_load_explicit(&g_tp_churn_exit_tid_ok, memory_order_relaxed) - tid_ok0 == kThreads);
        assert(atomic_load_explicit(&g_drop_count, memory_order_relaxed) - node_drops0 == kThreads);
        assert(pion_cur_tid() == 1u);
    }
    printf("[PASS] mt_tp_cache_churn (%d rounds x %d live threads, >64 overflow + exit-drop tid)\n",
           kRounds, kThreads);
}

#ifndef _WIN32
static uint32_t g_tp_large_tl_cell = 0;
static _Atomic int64_t g_tp_large_exit_ok = 0;

typedef struct TpLargeObj {
    uint64_t expected_tid;
    uint8_t pad[2048]; /* > 2048 B so worker thread never initializes tls->slab before exit */
} TpLargeObj;
_Static_assert(sizeof(PionHeader) + sizeof(TpLargeObj) > 2048, "must bypass slab");

static void tp_large_obj_drop(void *payload) {
    TpLargeObj *o = (TpLargeObj *)payload;
    uint64_t tid = pion_cur_tid();
    assert(tid == o->expected_tid && tid > 1u);
    /* Allocate a small slab object for the first time during #thread_local exit drop:
     * exercises lazy slab init while tls->ed is kept live until pion_slab_thread_cleanup. */
    void *small = pion_alloc(32u, PION_TAG_STRUCT, NULL);
    assert(small != NULL && pion_hdr_owner(small) == (uint32_t)tid);
    pion_rc_dec(small);
    assert(pion_cur_tid() == tid);
    atomic_fetch_add_explicit(&g_tp_large_exit_ok, 1, memory_order_relaxed);
}

static uint64_t tp_large_tl_init(void) {
    TpLargeObj *o = (TpLargeObj *)pion_alloc((uint32_t)sizeof(TpLargeObj), PION_TAG_STRUCT, tp_large_obj_drop);
    o->expected_tid = pion_cur_tid();
    return (uint64_t)(uintptr_t)o;
}

static void *tp_large_exit_thread(void *arg) {
    (void)arg;
    /* Touch only a >2048 B #thread_local object so tls->slab stays NULL until exit drop. */
    TpLargeObj *o = (TpLargeObj *)(uintptr_t)pion_tl_get(&g_tp_large_tl_cell, tp_large_tl_init, 1);
    assert(o != NULL && o->expected_tid > 1u && pion_cur_tid() == o->expected_tid);
    return NULL;
}

static void *tp_foreign_pthread_worker(void *arg) {
    uint64_t *out_tid = (uint64_t *)arg;
    /* Raw external pthread: first runtime entry is pion_cur_tid() directly. */
    uint64_t t0 = pion_cur_tid();
    assert(t0 > 1u);
    for (int i = 0; i < 256; i++) {
        assert(pion_cur_tid() == t0);
    }
    void *n = test_node_new((int64_t)t0, NULL);
    assert(pion_hdr_owner(n) == (uint32_t)t0);
    pion_rc_dec(n);
    assert(pion_cur_tid() == t0);
    *out_tid = t0;
    return NULL;
}
#endif

static void test_tp_cache_exit_alloc_and_foreign(void) {
#ifndef _WIN32
    int64_t ok0 = atomic_load_explicit(&g_tp_large_exit_ok, memory_order_relaxed);
    for (int i = 0; i < 8; i++) {
        pthread_t th;
        assert(pthread_create(&th, NULL, tp_large_exit_thread, NULL) == 0);
        assert(pthread_join(th, NULL) == 0);
    }
    assert(atomic_load_explicit(&g_tp_large_exit_ok, memory_order_relaxed) - ok0 == 8);

    uint64_t tids[16] = {0};
    for (int i = 0; i < 16; i++) {
        pthread_t th;
        assert(pthread_create(&th, NULL, tp_foreign_pthread_worker, &tids[i]) == 0);
        assert(pthread_join(th, NULL) == 0);
        assert(tids[i] > 1u);
        for (int j = 0; j < i; j++) assert(tids[i] != tids[j]);
    }
    assert(pion_cur_tid() == 1u);
#endif
    printf("[PASS] tp_cache_exit_alloc_and_foreign (large-only #thread_local exit slab alloc + raw pthread attach)\n");
}

#ifdef PION_TEST_SCOPE_REAP_HOOK
int pion_test_tp_cache_stale(void);
int pion_test_darwin_tsd_enabled(void);
uint32_t pion_test_darwin_tsd_off(void);
void pion_test_darwin_tsd_set_off(uint32_t off);
int pion_test_darwin_tsd_hits_cur(void);
#endif

#ifndef _WIN32
static uint32_t g_dtsd_tl_cell = 0;
static _Atomic int64_t g_dtsd_exit_drops = 0;
static _Atomic int64_t g_dtsd_exit_cleared = 0;
static _Atomic uint32_t g_dtsd_idx = 0;
static _Atomic uint64_t g_dtsd_tids[96];
static void *g_dtsd_ready_ch = NULL;
static void *g_dtsd_go_ch = NULL;

typedef struct {
    uint64_t expected_tid;
    void *node;
} DarwinTsdTlObj;

static void dtsd_tl_drop(void *payload) {
    DarwinTsdTlObj *o = (DarwinTsdTlObj *)payload;
    assert(pion_cur_tid() == o->expected_tid && o->expected_tid > 1u);
#ifdef PION_TEST_SCOPE_REAP_HOOK
    if (!pion_test_darwin_tsd_hits_cur()) {
        atomic_fetch_add_explicit(&g_dtsd_exit_cleared, 1, memory_order_relaxed);
    }
#endif
    pion_rc_dec(o->node);
    atomic_fetch_add_explicit(&g_dtsd_exit_drops, 1, memory_order_relaxed);
}

static uint64_t dtsd_tl_init(void) {
    DarwinTsdTlObj *o = (DarwinTsdTlObj *)pion_alloc(
        (uint32_t)sizeof(DarwinTsdTlObj), PION_TAG_STRUCT, dtsd_tl_drop);
    o->expected_tid = pion_cur_tid();
    o->node = test_node_new((int64_t)o->expected_tid, NULL);
    return (uint64_t)(uintptr_t)o;
}

static void dtsd_churn_worker(void *env) {
    (void)env;
    uint64_t tid = pion_cur_tid();
    assert(tid > 1u);
#ifdef PION_TEST_SCOPE_REAP_HOOK
    if (pion_test_darwin_tsd_enabled()) {
        assert(pion_test_darwin_tsd_off() > 0u);
        assert(pion_test_darwin_tsd_hits_cur() == 1);
    } else {
        assert(pion_test_darwin_tsd_off() == 0u);
        assert(pion_test_darwin_tsd_hits_cur() == 0);
    }
#endif
    uint32_t idx = atomic_fetch_add_explicit(&g_dtsd_idx, 1u, memory_order_relaxed);
    atomic_store_explicit(&g_dtsd_tids[idx], tid, memory_order_relaxed);
    DarwinTsdTlObj *o = (DarwinTsdTlObj *)(uintptr_t)pion_tl_get(&g_dtsd_tl_cell, dtsd_tl_init, 1);
    assert(o != NULL && o->expected_tid == tid);
    assert(pion_chan_send(g_dtsd_ready_ch, (int64_t)tid) == 1);
    int64_t go = 0;
    assert(pion_chan_recv(g_dtsd_go_ch, &go) == 1 && go == 1);
    void *n = test_node_new((int64_t)tid, NULL);
    pion_rc_inc(n);
    pion_rc_dec(n);
    pion_rc_dec(n);
    assert((DarwinTsdTlObj *)(uintptr_t)pion_tl_get(&g_dtsd_tl_cell, dtsd_tl_init, 1) == o);
}

typedef struct {
    void *immortal;
    void *frozen;
    uint64_t dyn_slot[2];
} DarwinTsdForeignCtx;

static void *dtsd_unattached_foreign(void *arg) {
    DarwinTsdForeignCtx *ctx = (DarwinTsdForeignCtx *)arg;
#ifdef PION_TEST_SCOPE_REAP_HOOK
    assert(pion_test_darwin_tsd_hits_cur() == 0);
#endif
    /* First runtime entries on an unattached raw pthread: must take slow path safely. */
    pion_rc_inc(ctx->immortal);
    pion_rc_dec(ctx->immortal);
    pion_rc_inc(ctx->frozen);
    pion_rc_dec(ctx->frozen);
    assert(pion_rc_mg_load(ctx->dyn_slot) == 0x55aau);
#ifdef PION_TEST_SCOPE_REAP_HOOK
    assert(pion_test_darwin_tsd_hits_cur() == 0);
#endif
    return NULL;
}

#ifdef PION_TEST_SCOPE_REAP_HOOK
static void *dtsd_fallback_thread(void *arg) {
    uint64_t *out_tid = (uint64_t *)arg;
    assert(pion_test_darwin_tsd_hits_cur() == 0);
    uint64_t tid = pion_cur_tid();
    assert(tid > 1u);
    DarwinTsdTlObj *o = (DarwinTsdTlObj *)(uintptr_t)pion_tl_get(&g_dtsd_tl_cell, dtsd_tl_init, 1);
    assert(o != NULL && o->expected_tid == tid);
    void *n = test_node_new((int64_t)tid, NULL);
    pion_rc_inc(n);
    pion_rc_dec(n);
    pion_rc_dec(n);
    *out_tid = tid;
    return NULL;
}
#endif
#endif

#ifndef _WIN32
static void *g_dtsd_imm_keep[4];
static size_t g_dtsd_imm_keep_n;
#endif

static void test_darwin_tsd_body(int check_main_attach) {
#ifndef _WIN32
    const int kThreads = 96;
#ifdef PION_TEST_SCOPE_REAP_HOOK
    if (check_main_attach) {
        if (pion_test_darwin_tsd_enabled()) {
            assert(pion_test_darwin_tsd_off() > 0u);
            assert(pion_test_darwin_tsd_hits_cur() == 1);
        } else {
            assert(pion_test_darwin_tsd_off() == 0u);
            assert(pion_test_darwin_tsd_hits_cur() == 0);
        }
    }
#else
    (void)check_main_attach;
#endif
    assert(pion_cur_tid() == 1u);

    /* 1. 96 concurrent threads create/destroy churn with #thread_local drops. */
    atomic_store_explicit(&g_dtsd_idx, 0u, memory_order_relaxed);
    int64_t drops0 = atomic_load_explicit(&g_dtsd_exit_drops, memory_order_relaxed);
    int64_t cleared0 = atomic_load_explicit(&g_dtsd_exit_cleared, memory_order_relaxed);
    int64_t node_drops0 = atomic_load_explicit(&g_drop_count, memory_order_relaxed);
    g_dtsd_ready_ch = pion_chan_new(kThreads, 0);
    g_dtsd_go_ch = pion_chan_new(kThreads, 0);
    void *env = pion_alloc(8u, PION_TAG_STRUCT, NULL);
    void *sc = pion_scope_begin();
    for (int i = 0; i < kThreads; i++) {
        pion_scope_spawn(sc, dtsd_churn_worker, env);
    }
    for (int i = 0; i < kThreads; i++) {
        int64_t v = 0;
        assert(pion_chan_recv(g_dtsd_ready_ch, &v) == 1 && v > 1);
    }
    for (int i = 0; i < kThreads; i++) {
        assert(pion_chan_send(g_dtsd_go_ch, 1) == 1);
    }
    pion_scope_end(sc);
    pion_rc_dec(env);
    pion_rc_dec(g_dtsd_ready_ch);
    pion_rc_dec(g_dtsd_go_ch);
    g_dtsd_ready_ch = NULL;
    g_dtsd_go_ch = NULL;
    assert(atomic_load_explicit(&g_dtsd_idx, memory_order_relaxed) == (uint32_t)kThreads);
    for (int i = 0; i < kThreads; i++) {
        uint64_t ti = atomic_load_explicit(&g_dtsd_tids[i], memory_order_relaxed);
        assert(ti > 1u);
        for (int j = i + 1; j < kThreads; j++) {
            assert(ti != atomic_load_explicit(&g_dtsd_tids[j], memory_order_relaxed));
        }
    }
    assert(atomic_load_explicit(&g_dtsd_exit_drops, memory_order_relaxed) - drops0 == kThreads);
    assert(atomic_load_explicit(&g_drop_count, memory_order_relaxed) - node_drops0 == 2 * kThreads);
#ifdef PION_TEST_SCOPE_REAP_HOOK
    assert(atomic_load_explicit(&g_dtsd_exit_cleared, memory_order_relaxed) - cleared0 == kThreads);
#else
    (void)cleared0;
#endif

    /* 2. Unattached foreign pthread calling rc_inc / rc_dec / mg_load first. */
    void *imm = test_node_new(7, NULL);
    pion_rc_immortalize(imm);
    assert(g_dtsd_imm_keep_n < sizeof(g_dtsd_imm_keep) / sizeof(g_dtsd_imm_keep[0]));
    g_dtsd_imm_keep[g_dtsd_imm_keep_n++] = imm;
    void *frz = test_node_new(8, NULL);
    pion_rc_freeze(frz);
    DarwinTsdForeignCtx fctx = { imm, frz, { 0x55aau, 0u } };
    pthread_t fth;
    assert(pthread_create(&fth, NULL, dtsd_unattached_foreign, &fctx) == 0);
    assert(pthread_join(fth, NULL) == 0);

    /* 3. Fail-closed fallback when tls_tsd_off == 0. */
    uint64_t owned_slot[2] = { 0x1234u, 1u };
    uint64_t dyn_slot[2] = { 0x5678u, 0u };
    assert(pion_rc_mg_load(owned_slot) == 0x1234u);
    assert(pion_rc_mg_load(dyn_slot) == 0x5678u);
#ifdef PION_TEST_SCOPE_REAP_HOOK
    uint32_t saved_off = pion_test_darwin_tsd_off();
    pion_test_darwin_tsd_set_off(0u);
    assert(pion_test_darwin_tsd_hits_cur() == 0);
    assert(pion_cur_tid() == 1u);
    void *own = test_node_new(9, NULL);
    pion_rc_inc(own);
    pion_rc_dec(own);
    pion_rc_inc(frz);
    pion_rc_dec(frz);
    pion_rc_inc(imm);
    pion_rc_dec(imm);
    assert(pion_rc_mg_load(owned_slot) == 0x1234u);
    assert(pion_rc_mg_load(dyn_slot) == 0x5678u);
    pion_rc_dec(own);
    int64_t fb_drops0 = atomic_load_explicit(&g_dtsd_exit_drops, memory_order_relaxed);
    uint64_t fb_tid = 0;
    pthread_t fbth;
    assert(pthread_create(&fbth, NULL, dtsd_fallback_thread, &fb_tid) == 0);
    assert(pthread_join(fbth, NULL) == 0);
    assert(fb_tid > 1u);
    assert(atomic_load_explicit(&g_dtsd_exit_drops, memory_order_relaxed) - fb_drops0 == 1);
    pion_test_darwin_tsd_set_off(saved_off);
    if (pion_test_darwin_tsd_enabled()) {
        assert(saved_off > 0u);
        assert(pion_test_darwin_tsd_hits_cur() == 1);
    }
#endif
    pion_rc_dec(frz);
    assert(pion_cur_tid() == 1u);
#else
    (void)check_main_attach;
#endif
    printf("[PASS] darwin_tsd_fast (96-thread churn + exit clear + unattached foreign + off=0 fail-closed)\n");
}

#if defined(PION_TEST_SCOPE_REAP_HOOK) && !defined(_WIN32)
static pthread_key_t g_dtsd_p01_key;
static _Atomic int g_dtsd_p01_ran = 0;
static _Atomic uint64_t g_dtsd_p01_tid = 0;
static uint32_t g_dtsd_p01_tl_cell = 0;
static uint32_t g_dtsd_p02_tl_cell = 0;

static uint64_t dtsd_p01_tl_init(void) { return 0x12345678ULL; }

static void dtsd_p01_dtor_mid(void *arg) {
    (void)arg;
#if defined(__APPLE__) && defined(__aarch64__)
    if (pion_test_darwin_tsd_enabled()) {
        uintptr_t tp;
        __asm__("mrs %0, tpidrro_el0" : "=r"(tp));
        tp &= ~(uintptr_t)7u;
        assert(*(uintptr_t *)(tp + pion_test_darwin_tsd_off()) == 0u);
        assert(pion_test_darwin_tsd_hits_cur() == 0);
    }
#endif
    void *spray = malloc(136);
    assert(spray != NULL);
    memset(spray, 0x5A, 136);
    uint64_t t = pion_cur_tid();
    assert(t > 1u && t != 0x5a5a5a5aULL);
    void *p = pion_alloc(8u, PION_TAG_STRUCT, NULL);
    pion_rc_dec(p);
    assert(pion_tl_get(&g_dtsd_p01_tl_cell, dtsd_p01_tl_init, 0) == 0x12345678ULL);
    free(spray);
    atomic_store_explicit(&g_dtsd_p01_tid, t, memory_order_relaxed);
    atomic_store_explicit(&g_dtsd_p01_ran, 1, memory_order_relaxed);
}

static void *dtsd_p01_worker(void *arg) {
    (void)arg;
    assert(pthread_setspecific(g_dtsd_p01_key, (void *)1) == 0);
    uint64_t t = pion_cur_tid();
    assert(t > 1u);
    void *p = pion_alloc(8u, PION_TAG_STRUCT, NULL);
    pion_rc_dec(p);
    return NULL;
}

static void dtsd_p02_tl_drop(void *payload) {
    (void)payload;
    for (int i = 0; i < 50; i++) {
        void *p = pion_alloc(8u, PION_TAG_STRUCT, NULL);
        pion_rc_dec(p);
    }
    for (int i = 0; i < 5; i++) {
        void *b = pion_box2(PION_TAG_STRUCT, (uint64_t)i, 2u);
        pion_rc_dec(b);
    }
}

static uint64_t dtsd_p02_tl_init(void) {
    return (uint64_t)(uintptr_t)pion_alloc(8u, PION_TAG_STRUCT, dtsd_p02_tl_drop);
}

static void *dtsd_p02_worker(void *arg) {
    (void)arg;
    (void)pion_tl_get(&g_dtsd_p02_tl_cell, dtsd_p02_tl_init, 1);
    return NULL;
}
#endif

static void test_darwin_tsd_st_to_mt(void) {
#ifndef _WIN32
    assert(pion_mt_flag == 0u);
    assert(pion_cur_tid() == 1u);
#ifdef PION_TEST_SCOPE_REAP_HOOK
    /* Register host key before pion_enter_mt() so its destructor runs between
     * dyld TLV teardown and g_tl.key (P0-1 regression). */
    assert(pthread_key_create(&g_dtsd_p01_key, dtsd_p01_dtor_mid) == 0);
#endif
    pion_enter_mt();
    assert(pion_mt_flag == 1u);
#ifdef PION_TEST_SCOPE_REAP_HOOK
    /* P0-2a: fail-closed tsd_off == 0 must reuse local_free and leak 0 pages. */
    pion_rt_trim();
    uint32_t saved_off = pion_test_darwin_tsd_off();
    pion_test_darwin_tsd_set_off(0u);
    for (int i = 0; i < 2000; i++) {
        void *p = pion_alloc(8u, PION_TAG_STRUCT, NULL);
        pion_rc_dec(p);
    }
    for (int i = 0; i < 20; i++) {
        void *b = pion_box2(PION_TAG_STRUCT, (uint64_t)i, 2u);
        pion_rc_dec(b);
    }
    pion_rt_trim();
    assert(pion_test_slab_vm_page_count() == 0u);
    pion_test_darwin_tsd_set_off(saved_off);

    /* P0-2b: default mode allocations inside #thread_local destructors must leak 0 pages. */
    pthread_t p02_th[20];
    for (int i = 0; i < 20; i++) {
        assert(pthread_create(&p02_th[i], NULL, dtsd_p02_worker, NULL) == 0);
    }
    for (int i = 0; i < 20; i++) {
        assert(pthread_join(p02_th[i], NULL) == 0);
    }
    pion_rt_trim();
    assert(pion_test_slab_vm_page_count() == 0u);

    /* P0-1: dyld _tlv_atexit must clear g_darwin_tsd.key before freeing tls_state. */
    atomic_store_explicit(&g_dtsd_p01_ran, 0, memory_order_relaxed);
    atomic_store_explicit(&g_dtsd_p01_tid, 0u, memory_order_relaxed);
    pthread_t p01_th;
    assert(pthread_create(&p01_th, NULL, dtsd_p01_worker, NULL) == 0);
    assert(pthread_join(p01_th, NULL) == 0);
    assert(atomic_load_explicit(&g_dtsd_p01_ran, memory_order_relaxed) == 1);
    uint64_t p01_tid = atomic_load_explicit(&g_dtsd_p01_tid, memory_order_relaxed);
    assert(p01_tid > 1u && p01_tid != 0x5a5a5a5aULL);
    assert(pthread_key_delete(g_dtsd_p01_key) == 0);
#endif
    test_darwin_tsd_body(1);
#else
    assert(pion_mt_flag == 0u);
    assert(pion_cur_tid() == 1u);
    pion_enter_mt();
    assert(pion_mt_flag == 1u);
    test_darwin_tsd_body(1);
#endif
}

static void test_tp_cache_st_to_mt(void) {
    /* Fresh process starts in ST mode. */
    assert(pion_mt_flag == 0u);
    for (int i = 0; i < 64; i++) {
        assert(pion_cur_tid() == 1u);
    }
    pion_enter_mt();
    assert(pion_mt_flag == 1u);
    /* First MT call attaches main thread into TP cache; subsequent calls hit fast path. */
    for (int i = 0; i < 1000; i++) {
        assert(pion_cur_tid() == 1u);
    }
    test_mt_tp_cache_churn();
    test_tp_cache_exit_alloc_and_foreign();
#ifdef PION_TEST_SCOPE_REAP_HOOK
    assert(pion_test_tp_cache_stale() == 0); /* an exited thread leaves no TLS pointer */
#endif
    HOOK_ONLY("tp_cache_st_to_mt: no stale slot after thread exit");
    printf("[PASS] tp_cache_st_to_mt (ST -> MT attach + churn + exit-alloc + foreign pthread)\n");
}

typedef struct {
    void *ready_ch;
    void *exit_ch;
    uintptr_t target_page;
    int64_t on_target;
    void *pinned_obj;
} SlabBoundedPopCtx;

static SlabBoundedPopCtx g_bpop_prod;
static SlabBoundedPopCtx g_bpop_a;
static SlabBoundedPopCtx g_bpop_b;

static void slab_bounded_pop_prod_worker(void *arg) {
    (void)arg;
    SlabBoundedPopCtx *ctx = &g_bpop_prod;
    /* 160B payload -> 192B slab class (~337 slots per 64 KiB page), untouched by
     * scope/channel internals so remote[10] holds only our 256-slot list. */
    const int N = 1000;
    void **objs = (void **)malloc((size_t)N * sizeof(void *));
    assert(objs != NULL);
    for (int i = 0; i < N; i++) {
        objs[i] = pion_alloc(160u, PION_TAG_STRUCT, NULL);
    }
    uintptr_t best_page = 0;
    int best_cnt = 0;
    for (int i = 0; i < N; i += 32) {
        uintptr_t pg = (uintptr_t)objs[i] & ~(uintptr_t)65535u;
        int cnt = 0;
        for (int j = 0; j < N; j++) {
            if (((uintptr_t)objs[j] & ~(uintptr_t)65535u) == pg) cnt++;
        }
        if (cnt > best_cnt) {
            best_cnt = cnt;
            best_page = pg;
        }
    }
    ctx->target_page = best_page;
    int freed = 0;
    if (best_cnt >= 257) {
        /* VM mode: free all objects on non-target pages so those pages (and
         * any remaining local_free tail slots) reach free_seen == capacity on
         * pion_rt_trim() and get munmap'd, leaving target_page as the sole list
         * in remote[10]. */
        for (int i = 0; i < N; i++) {
            if (((uintptr_t)objs[i] & ~(uintptr_t)65535u) != best_page) {
                pion_rc_dec(objs[i]);
                objs[i] = NULL;
            }
        }
        for (int i = 0; i < N && freed < 256; i++) {
            if (objs[i]) {
                pion_rc_dec(objs[i]);
                objs[i] = NULL;
                freed++;
            }
        }
    } else {
        for (int i = 0; i < N && freed < 256; i++) {
            pion_rc_dec(objs[i]);
            objs[i] = NULL;
            freed++;
        }
    }
    assert(freed == 256);
    assert(pion_chan_send(ctx->ready_ch, 1) == 1);
    int64_t tok = 0;
    assert(pion_chan_recv(ctx->exit_ch, &tok) == 1);
    pion_rt_trim_thread();
    assert(pion_chan_send(ctx->ready_ch, 2) == 1);
    assert(pion_chan_recv(ctx->exit_ch, &tok) == 1);
    for (int i = 0; i < N; i++) {
        if (objs[i]) pion_rc_dec(objs[i]);
    }
    free(objs);
}

static void slab_bounded_pop_worker_a(void *arg) {
    (void)arg;
    SlabBoundedPopCtx *ctx = &g_bpop_a;
    ctx->pinned_obj = pion_alloc(160u, PION_TAG_STRUCT, NULL);
    assert(pion_chan_send(ctx->ready_ch, 1) == 1);
    int64_t tok = 0;
    assert(pion_chan_recv(ctx->exit_ch, &tok) == 1);
    pion_rc_dec(ctx->pinned_obj);
    ctx->pinned_obj = NULL;
}

static void slab_bounded_pop_worker_b(void *arg) {
    (void)arg;
    SlabBoundedPopCtx *ctx = &g_bpop_b;
    void *objs[224];
    int64_t on_target = 0;
    for (int i = 0; i < 224; i++) {
        objs[i] = pion_alloc(160u, PION_TAG_STRUCT, NULL);
        if (((uintptr_t)objs[i] & ~(uintptr_t)65535u) == ctx->target_page) {
            on_target++;
        }
    }
    ctx->on_target = on_target;
    for (int i = 0; i < 224; i++) {
        pion_rc_dec(objs[i]);
    }
}

static void test_slab_remote_bounded_pop(int report_only) {
    void *init_sc = pion_scope_begin();
    pion_scope_end(init_sc);
    void *prod_ready = pion_chan_new(4, 0);
    void *prod_exit = pion_chan_new(4, 0);
    void *a_ready = pion_chan_new(4, 0);
    void *a_exit = pion_chan_new(4, 0);
    pion_rc_freeze(prod_ready);
    pion_rc_freeze(prod_exit);
    pion_rc_freeze(a_ready);
    pion_rc_freeze(a_exit);
    pion_rt_trim();

    int64_t st_base[7] = {0};
    pion_rt_allocator_stats(st_base, 7);
    int has_slab_vm = (st_base[1] == 65536);

    g_bpop_prod = (SlabBoundedPopCtx){ prod_ready, prod_exit, 0, 0, NULL };
    void *prod_sc = pion_scope_begin();
    pion_scope_spawn(prod_sc, slab_bounded_pop_prod_worker, NULL);

    int64_t tok = 0;
    assert(pion_chan_recv(prod_ready, &tok) == 1);
    pion_rt_trim();
    assert(pion_chan_send(prod_exit, 1) == 1);
    assert(pion_chan_recv(prod_ready, &tok) == 1);
    pion_rt_trim();

    int64_t st_pub[7] = {0};
    pion_rt_allocator_stats(st_pub, 7);
    if (has_slab_vm) {
        /* Thread-owned pages: the trim routed every free slot back to its
         * page, so no shared remote list is left. */
        assert(st_pub[3] == 0);
    }

    g_bpop_a = (SlabBoundedPopCtx){ a_ready, a_exit, g_bpop_prod.target_page, 0, NULL };
    void *sc_a = pion_scope_begin();
    pion_scope_spawn(sc_a, slab_bounded_pop_worker_a, NULL);
    assert(pion_chan_recv(a_ready, &tok) == 1);

    int64_t st_after_a[7] = {0};
    pion_rt_allocator_stats(st_after_a, 7);

    g_bpop_b = (SlabBoundedPopCtx){ NULL, NULL, g_bpop_prod.target_page, 0, NULL };
    void *sc_b = pion_scope_begin();
    pion_scope_spawn(sc_b, slab_bounded_pop_worker_b, NULL);
    pion_scope_end(sc_b);

    int64_t st_after_b[7] = {0};
    pion_rt_allocator_stats(st_after_b, 7);

    uintptr_t a_page = (uintptr_t)g_bpop_a.pinned_obj & ~(uintptr_t)65535u;
    int a_on_target = (a_page == g_bpop_prod.target_page) ? 1 : 0;

    assert(pion_chan_send(a_exit, 1) == 1);
    pion_scope_end(sc_a);
    assert(pion_chan_send(prod_exit, 2) == 1);
    pion_scope_end(prod_sc);
    pion_rt_trim();

    int64_t st_end[7] = {0};
    pion_rt_allocator_stats(st_end, 7);

    if (has_slab_vm && !report_only) {
        /* The producer is alive: its page (free slots included) is never
         * handed out to A or B; once everyone exits a trim unmaps it all. */
        assert(a_page != g_bpop_prod.target_page);
        assert(g_bpop_b.on_target == 0);
        assert(st_end[0] <= st_base[0] + 1);
    }
    printf("[PASS] slab_remote_bounded_pop (vm=%d a_on_target=%d on_target=%" PRId64 "/224 remote_after_a=%" PRId64 " mapped_a=%" PRId64 " mapped_b=%" PRId64 " mapped_end=%" PRId64 " base=%" PRId64 ")\n",
           has_slab_vm, a_on_target, g_bpop_b.on_target, st_after_a[3], st_after_a[0], st_after_b[0], st_end[0], st_base[0]);

    pion_rc_dec(prod_ready);
    pion_rc_dec(prod_exit);
    pion_rc_dec(a_ready);
    pion_rc_dec(a_exit);
}

#define SLAB_COMPACT_WORKERS 8
#define SLAB_COMPACT_ROUNDS 60
#define SLAB_COMPACT_BURST_64 512
#define SLAB_COMPACT_BURST_128 256
#define SLAB_COMPACT_STEADY_64 64
#define SLAB_COMPACT_STEADY_128 32
#define SLAB_COMPACT_PIN_64 1
#define SLAB_COMPACT_PIN_128 1
#define SLAB_COMPACT_MED_64 4
#define SLAB_COMPACT_MED_128 2
#define SLAB_COMPACT_MED_WIN 2
#define SLAB_COMPACT_PIN_PER_WORKER (SLAB_COMPACT_ROUNDS * (SLAB_COMPACT_PIN_64 + SLAB_COMPACT_PIN_128) + 400)

typedef struct {
    void *handoff_ch;
    void *round_go_ch;
    void *phase1_done_ch;
    void *phase2_go_ch;
    void *phase2_done_ch;
    void *exit_ch;
    int worker_id;
} SlabCompactWorkerCtx;

static void slab_compact_worker(void *arg) {
    SlabCompactWorkerCtx *ctx = (SlabCompactWorkerCtx *)arg;
    void **pinned = (void **)malloc((size_t)SLAB_COMPACT_PIN_PER_WORKER * sizeof(void *));
    assert(pinned != NULL);
    int pin_idx = 0;
    void *med_ring[SLAB_COMPACT_MED_WIN][SLAB_COMPACT_MED_64 + SLAB_COMPACT_MED_128];
    memset(med_ring, 0, sizeof(med_ring));

    /* Worker 0 seeds a dense (~60% full) resident page of 64B and 128B objects
     * (models long-lived session/config objects already resident in Station). */
    if (ctx->worker_id == 0) {
        for (int i = 0; i < 250; i++) {
            pinned[pin_idx++] = pion_alloc(32u, PION_TAG_STRUCT, NULL);
        }
        for (int i = 0; i < 125; i++) {
            pinned[pin_idx++] = pion_alloc(96u, PION_TAG_STRUCT, NULL);
        }
    }

    for (int r = 0; r < SLAB_COMPACT_ROUNDS; r++) {
        int64_t tok = 0;
        assert(pion_chan_recv(ctx->round_go_ch, &tok) == 1);

        /* Expire medium-lived objects from SLAB_COMPACT_MED_WIN rounds ago. */
        int slot = r % SLAB_COMPACT_MED_WIN;
        for (int m = 0; m < SLAB_COMPACT_MED_64 + SLAB_COMPACT_MED_128; m++) {
            if (med_ring[slot][m]) {
                pion_rc_dec(med_ring[slot][m]);
                med_ring[slot][m] = NULL;
            }
        }
        int med_idx = 0;

        /* Periodic burst (r % 10 == 0) creates sparse pages pinned only by
         * medium-lived objects; steady rounds allocate small cross-thread
         * batches and retain ~1% long-lived objects. */
        int is_burst = ((r % 10) == 0);
        int n64 = is_burst ? SLAB_COMPACT_BURST_64 : SLAB_COMPACT_STEADY_64;
        int n128 = is_burst ? SLAB_COMPACT_BURST_128 : SLAB_COMPACT_STEADY_128;
        int do_pin = !is_burst;
        int do_med = is_burst;
        int pin64_n = do_pin ? SLAB_COMPACT_PIN_64 : 0;
        int pin128_n = do_pin ? SLAB_COMPACT_PIN_128 : 0;
        int med64_n = do_med ? SLAB_COMPACT_MED_64 : 0;
        int med128_n = do_med ? SLAB_COMPACT_MED_128 : 0;
        int total_handoff = (n64 - pin64_n - med64_n) + (n128 - pin128_n - med128_n);

        void *burst[SLAB_COMPACT_BURST_64 + SLAB_COMPACT_BURST_128];
        int b_idx = 0;
        for (int i = 0; i < n64; i++) {
            void *p = pion_alloc(32u, PION_TAG_STRUCT, NULL);
            if (do_pin && i == n64 / 2) {
                pinned[pin_idx++] = p;
            } else if (do_med && med_idx < SLAB_COMPACT_MED_64 && (i % 101) == 7) {
                med_ring[slot][med_idx++] = p;
            } else {
                burst[b_idx++] = p;
            }
        }
        for (int i = 0; i < n128; i++) {
            void *p = pion_alloc(96u, PION_TAG_STRUCT, NULL);
            if (do_pin && i == n128 / 2) {
                pinned[pin_idx++] = p;
            } else if (do_med && med_idx < SLAB_COMPACT_MED_64 + SLAB_COMPACT_MED_128 && (i % 97) == 5) {
                med_ring[slot][med_idx++] = p;
            } else {
                burst[b_idx++] = p;
            }
        }
        assert(b_idx == total_handoff);
        int sent = 0, recvd = 0;
        for (int i = 0; i < b_idx; i++) {
            assert(pion_chan_send(ctx->handoff_ch, (int64_t)(uintptr_t)burst[i]) == 1);
            pion_rc_dec(burst[i]);
            sent++;
            if (sent > 4 && recvd < sent - 4) {
                int64_t rv = 0;
                assert(pion_chan_recv(ctx->handoff_ch, &rv) == 1);
                pion_rc_dec((void *)(uintptr_t)rv);
                recvd++;
            }
        }
        while (recvd < total_handoff) {
            int64_t rv = 0;
            assert(pion_chan_recv(ctx->handoff_ch, &rv) == 1);
            pion_rc_dec((void *)(uintptr_t)rv);
            recvd++;
        }

        assert(pion_chan_send(ctx->phase1_done_ch, 1) == 1);
        assert(pion_chan_recv(ctx->phase2_go_ch, &tok) == 1);
        pion_rt_trim_thread();
        assert(pion_chan_send(ctx->phase2_done_ch, 1) == 1);
    }

    int64_t tok = 0;
    assert(pion_chan_recv(ctx->exit_ch, &tok) == 1);
    for (int s = 0; s < SLAB_COMPACT_MED_WIN; s++) {
        for (int m = 0; m < SLAB_COMPACT_MED_64 + SLAB_COMPACT_MED_128; m++) {
            if (med_ring[s][m]) pion_rc_dec(med_ring[s][m]);
        }
    }
    for (int i = 0; i < pin_idx; i++) {
        pion_rc_dec(pinned[i]);
    }
    free(pinned);
}

static int64_t read_linux_rss_anon_kib(void) {
#ifdef __linux__
    FILE *f = fopen("/proc/self/status", "r");
    if (!f) return -1;
    char line[256];
    int64_t kib = -1;
    while (fgets(line, sizeof(line), f)) {
        if (strncmp(line, "RssAnon:", 8) == 0) {
            long long v = 0;
            if (sscanf(line + 8, "%lld", &v) == 1) kib = (int64_t)v;
            break;
        }
    }
    fclose(f);
    return kib;
#else
    return -1;
#endif
}

static void test_slab_most_full_first_compaction(int report_only) {
    void *init_sc = pion_scope_begin();
    pion_scope_end(init_sc);
    void *handoff_ch = pion_chan_new(256, 1);
    void *round_go_ch = pion_chan_new(SLAB_COMPACT_WORKERS * 2, 0);
    void *phase1_done_ch = pion_chan_new(SLAB_COMPACT_WORKERS * 2, 0);
    void *phase2_go_ch = pion_chan_new(SLAB_COMPACT_WORKERS * 2, 0);
    void *phase2_done_ch = pion_chan_new(SLAB_COMPACT_WORKERS * 2, 0);
    void *exit_ch = pion_chan_new(SLAB_COMPACT_WORKERS * 2, 0);
    pion_rc_freeze(handoff_ch);
    pion_rc_freeze(round_go_ch);
    pion_rc_freeze(phase1_done_ch);
    pion_rc_freeze(phase2_go_ch);
    pion_rc_freeze(phase2_done_ch);
    pion_rc_freeze(exit_ch);
    pion_rt_trim();

    int64_t st_base[7] = {0};
    pion_rt_allocator_stats(st_base, 7);
    int has_slab_vm = (st_base[1] == 65536);

    void *sc = pion_scope_begin();
    for (int w = 0; w < SLAB_COMPACT_WORKERS; w++) {
        SlabCompactWorkerCtx *c = (SlabCompactWorkerCtx *)pion_alloc(
            (uint32_t)sizeof(SlabCompactWorkerCtx), PION_TAG_STRUCT, NULL);
        *c = (SlabCompactWorkerCtx){
            handoff_ch, round_go_ch, phase1_done_ch, phase2_go_ch, phase2_done_ch, exit_ch, w
        };
        pion_scope_spawn(sc, slab_compact_worker, c);
        pion_rc_dec(c);
    }

    for (int r = 0; r < SLAB_COMPACT_ROUNDS; r++) {
        int64_t tok = 0;
        for (int w = 0; w < SLAB_COMPACT_WORKERS; w++) {
            assert(pion_chan_send(round_go_ch, r) == 1);
        }
        for (int w = 0; w < SLAB_COMPACT_WORKERS; w++) {
            assert(pion_chan_recv(phase1_done_ch, &tok) == 1);
        }
        pion_rt_trim();
        for (int w = 0; w < SLAB_COMPACT_WORKERS; w++) {
            assert(pion_chan_send(phase2_go_ch, r) == 1);
        }
        for (int w = 0; w < SLAB_COMPACT_WORKERS; w++) {
            assert(pion_chan_recv(phase2_done_ch, &tok) == 1);
        }
        pion_rt_trim();
    }

    int64_t st_pinned[7] = {0};
    pion_rt_allocator_stats(st_pinned, 7);
    int64_t rss_pinned_kib = read_linux_rss_anon_kib();

    for (int w = 0; w < SLAB_COMPACT_WORKERS; w++) {
        assert(pion_chan_send(exit_ch, 1) == 1);
    }
    pion_scope_end(sc);
    pion_rt_trim();

    int64_t st_after[7] = {0};
    pion_rt_allocator_stats(st_after, 7);
    int64_t rss_after_kib = read_linux_rss_anon_kib();

    int64_t steady_rounds = SLAB_COMPACT_ROUNDS - (SLAB_COMPACT_ROUNDS + 9) / 10;
    int64_t live_objs = 375 + (int64_t)SLAB_COMPACT_WORKERS * steady_rounds *
                        (SLAB_COMPACT_PIN_64 + SLAB_COMPACT_PIN_128);
    int64_t delta_pinned_pages = st_pinned[0] - st_base[0];
    int64_t delta_pinned_remote = st_pinned[3] - st_base[3];
    int64_t delta_after_pages = st_after[0] - st_base[0];
    int64_t reclaimed_pages = st_pinned[0] - st_after[0];
    double reclaim_pct = delta_pinned_pages > 0
        ? (100.0 * (double)(delta_pinned_pages - (delta_after_pages > 0 ? delta_after_pages : 0)) / (double)delta_pinned_pages)
        : 100.0;

    printf("[PASS] slab_most_full_first_compaction (vm=%d live=%" PRId64 " pinned: mapped=%" PRId64 "(+%" PRId64 ") partial=%" PRId64 " remote_lists=%" PRId64 "(+%" PRId64 ") rss_kib=%" PRId64 " | after_free: mapped=%" PRId64 "(+%" PRId64 ") reclaimed=%" PRId64 " reclaim=%.1f%% rss_kib=%" PRId64 ")\n",
           has_slab_vm, live_objs,
           st_pinned[0], delta_pinned_pages, st_pinned[2], st_pinned[3], delta_pinned_remote, rss_pinned_kib,
           st_after[0], delta_after_pages, reclaimed_pages, reclaim_pct, rss_after_kib);

    if (has_slab_vm && !report_only) {
        /* 1239 live objects (682 x 56B [24B hdr + 32B payload] + 557 x 120B [24B hdr + 96B payload])
         * across 8 workers and 60 cross-thread churn rounds must pack densely instead of
         * amplifying into dozens of ghost pages, and must reclaim cleanly once freed. Pages
         * are thread-owned, so each worker keeps its own page per class (a floor of
         * 2 * SLAB_COMPACT_WORKERS pages) and cross-thread frees never refill another
         * worker's holes. */
        assert(delta_pinned_pages <= 2 * SLAB_COMPACT_WORKERS + 4);
        assert(delta_pinned_remote <= 24);
        assert(st_after[0] <= st_base[0] + 1);
    }

    pion_rc_dec(handoff_ch);
    pion_rc_dec(round_go_ch);
    pion_rc_dec(phase1_done_ch);
    pion_rc_dec(phase2_go_ch);
    pion_rc_dec(phase2_done_ch);
    pion_rc_dec(exit_ch);
}

typedef struct {
    void *flushed_ch;
    void *exit_ch;
} DestroyEpochFlushCtx;

static DestroyEpochFlushCtx g_destroy_epoch_ctx;
static _Atomic(int) g_destroy_epoch_ready, g_destroy_epoch_go;

static void destroy_epoch_flush_worker(void *arg) {
    (void)arg;
    DestroyEpochFlushCtx *ctx = &g_destroy_epoch_ctx;
    /* Allocate > 2 MiB of small slab objects, keep 1 held, free the rest into local_free. */
    const int n_big = 4096;
    const int n_small = 4096;
    void **ptrs = (void **)malloc((size_t)(n_big + n_small) * sizeof(void *));
    assert(ptrs != NULL);
    for (int i = 0; i < n_big; i++) {
        uint64_t *p = (uint64_t *)pion_alloc(480u, PION_TAG_STRUCT, NULL);
        p[0] = (uint64_t)i;
        ptrs[i] = p;
    }
    for (int i = 0; i < n_small; i++) {
        uint64_t *p = (uint64_t *)pion_alloc(40u, PION_TAG_STRUCT, NULL);
        p[0] = (uint64_t)i;
        ptrs[n_big + i] = p;
    }
    void *held = pion_alloc(40u, PION_TAG_STRUCT, NULL);
    for (int i = 0; i < n_big + n_small; i++) {
        pion_rc_dec(ptrs[i]);
    }
    free(ptrs);

    int64_t tok = 0;
    atomic_store_explicit(&g_destroy_epoch_ready, 1, memory_order_release);
    rt_test_wait_ge(&g_destroy_epoch_go, 1);

    /* Never call pion_rt_trim_thread() and never exhaust local_free: dropping just
     * this single object hits pion_destroy_free_slow(), which observes the bumped
     * trim_epoch and flushes all local_free + bump + med_free back to global pools. */
    pion_rc_dec(held);

    assert(pion_chan_send(ctx->flushed_ch, 1) == 1);
    assert(pion_chan_recv(ctx->exit_ch, &tok) == 1);
}

static void test_mt_destroy_free_slow_epoch_flush(void) {
    void *flushed_ch = pion_chan_new(4, 0);
    void *exit_ch = pion_chan_new(4, 0);
    pion_rc_freeze(flushed_ch);
    pion_rc_freeze(exit_ch);

    pion_rt_trim();
    int64_t st_base[7] = {0};
    pion_rt_allocator_stats(st_base, 7);
    int has_slab_vm = (st_base[1] == 65536);

    g_destroy_epoch_ctx = (DestroyEpochFlushCtx){ flushed_ch, exit_ch };
    atomic_store_explicit(&g_destroy_epoch_ready, 0, memory_order_relaxed);
    atomic_store_explicit(&g_destroy_epoch_go, 0, memory_order_relaxed);
    void *sc = pion_scope_begin();
    pion_scope_spawn(sc, destroy_epoch_flush_worker, NULL);

    int64_t tok = 0;
    rt_test_wait_ge(&g_destroy_epoch_ready, 1);

    /* First trim bumps trim_epoch while worker still sits on > 2 MiB in local_free. */
    pion_rt_trim();
    int64_t st_before[7] = {0};
    pion_rt_allocator_stats(st_before, 7);
    if (has_slab_vm) {
        assert(st_before[0] >= st_base[0] + 30);
    }

    atomic_store_explicit(&g_destroy_epoch_go, 1, memory_order_release);
    assert(pion_chan_recv(flushed_ch, &tok) == 1);

    /* Second trim reclaims all pages flushed by worker's single pion_rc_dec(). */
    pion_rt_trim();
    int64_t st_after[7] = {0};
    pion_rt_allocator_stats(st_after, 7);
    if (has_slab_vm) {
        assert(st_after[0] < st_before[0] - 24);
        assert(st_after[0] <= st_base[0] + 1);
#ifdef PION_TEST_SCOPE_REAP_HOOK
        assert(pion_test_slab_vm_page_count() == (size_t)st_after[0]);
#endif
    }

    assert(pion_chan_send(exit_ch, 1) == 1);
    pion_scope_end(sc);
    pion_rt_trim();

    pion_rc_dec(flushed_ch);
    pion_rc_dec(exit_ch);
    HOOK_ONLY("mt_destroy_free_slow_epoch_flush: page count against allocator_stats");
    printf("[PASS] mt_destroy_free_slow_epoch_flush (vm=%d base=%" PRId64 " before=%" PRId64 " after=%" PRId64 ")\n",
           has_slab_vm, st_base[0], st_before[0], st_after[0]);
}

typedef struct {
    void *done_ch;
    void *exit_ch;
    _Atomic(int) wid;
} AutoTrimChurnCtx;

static AutoTrimChurnCtx g_auto_trim_ctx;

static void auto_trim_churn_worker(void *arg) {
    (void)arg;
    AutoTrimChurnCtx *ctx = &g_auto_trim_ctx;
    int wid = atomic_fetch_add(&ctx->wid, 1);
    static const uint32_t payloads[9] = { 40u, 72u, 100u, 160u, 224u, 296u, 360u, 480u, 960u };
    static const uint32_t slots[9]    = { 64u, 96u, 128u, 192u, 256u, 320u, 384u, 512u, 1024u };
    const int max_batch = 8192;
    void **ptrs = (void **)malloc((size_t)max_batch * sizeof(void *));
    assert(ptrs != NULL);
    /* 27 waves x 4 resident workers x 512 KiB = 54 MiB churn across 9 classes (<= 2 MiB live/wave).
     * Workers stay alive until all 4 finish so early exit cannot mask local_free buildup:
     * without auto-trim, 9 classes x 2 MiB = 18 MiB (288 pages > 256-page trigger) would stay resident. */
    for (int r = 0; r < 27; r++) {
        int c = (r + wid) % 9;
        int batch = (int)((512u * 1024u) / slots[c]);
        if (batch > max_batch) batch = max_batch;
        for (int i = 0; i < batch; i++) {
            uint64_t *p = (uint64_t *)pion_alloc(payloads[c], PION_TAG_STRUCT, NULL);
            p[0] = (uint64_t)(r * max_batch + i);
            ptrs[i] = p;
        }
        for (int i = 0; i < batch; i++) {
            pion_rc_dec(ptrs[i]);
        }
    }
    free(ptrs);
    int64_t tok = 0;
    assert(pion_chan_send(ctx->done_ch, 1) == 1);
    assert(pion_chan_recv(ctx->exit_ch, &tok) == 1);
}

static void test_mt_auto_trim_bounded_without_manual_trim(void) {
    void *done_ch = pion_chan_new(8, 0);
    void *exit_ch = pion_chan_new(8, 0);
    pion_rc_freeze(done_ch);
    pion_rc_freeze(exit_ch);

    pion_rt_trim();
    int64_t st_base[7] = {0};
    pion_rt_allocator_stats(st_base, 7);
    int has_slab_vm = (st_base[1] == 65536);

    /* Zero manual pion_rt_trim() calls during the entire 4-thread >40 MiB churn. */
    g_auto_trim_ctx.done_ch = done_ch;
    g_auto_trim_ctx.exit_ch = exit_ch;
    atomic_store(&g_auto_trim_ctx.wid, 0);
    void *sc = pion_scope_begin();
    for (int w = 0; w < 4; w++) {
        pion_scope_spawn(sc, auto_trim_churn_worker, NULL);
    }
    int64_t tok = 0;
    for (int w = 0; w < 4; w++) {
        assert(pion_chan_recv(done_ch, &tok) == 1);
    }

    int64_t st_after[7] = {0};
    pion_rt_allocator_stats(st_after, 7);
    if (has_slab_vm) {
        assert(st_after[6] > st_base[6]);
        /* Bounded below 2.0x * PION_SLAB_AUTO_TRIM_MIN (512 pages = 32 MiB) across 54 MiB churn. */
        assert(st_after[0] < 512);
#ifdef PION_TEST_SCOPE_REAP_HOOK
        assert(pion_test_slab_vm_page_count() == (size_t)st_after[0]);
#endif
    }

    for (int w = 0; w < 4; w++) {
        assert(pion_chan_send(exit_ch, 1) == 1);
    }
    pion_scope_end(sc);
    pion_rt_trim();
    pion_rc_dec(done_ch);
    pion_rc_dec(exit_ch);
    HOOK_ONLY("mt_auto_trim_bounded_without_manual_trim: page count against allocator_stats");
    printf("[PASS] mt_auto_trim_bounded_without_manual_trim (vm=%d epoch_delta=%" PRId64 " mapped=%" PRId64 ")\n",
           has_slab_vm, st_after[6] - st_base[6], st_after[0]);
}

static void test_auto_trim_live_heap_geometric_backoff(void) {
    pion_rt_trim();
    int64_t st_base[7] = {0};
    pion_rt_allocator_stats(st_base, 7);
    int has_slab_vm = (st_base[1] == 65536);

    /* Allocate 24 MiB of 100% live 1024-byte slab objects without freeing any. */
    const int n_live = 24 * 1024;
    void **live = (void **)malloc((size_t)n_live * sizeof(void *));
    assert(live != NULL);
    for (int i = 0; i < n_live; i++) {
        uint64_t *p = (uint64_t *)pion_alloc(960u, PION_TAG_STRUCT, NULL);
        p[0] = (uint64_t)i;
        live[i] = p;
    }

    int64_t st_live[7] = {0};
    pion_rt_allocator_stats(st_live, 7);
    int64_t trim_delta = st_live[6] - st_base[6];
    if (has_slab_vm) {
        assert(st_live[0] >= 380);
        assert(trim_delta >= 1 && trim_delta <= 5);
#ifdef PION_TEST_SCOPE_REAP_HOOK
        assert(pion_test_slab_vm_page_count() == (size_t)st_live[0]);
#endif
    }

    for (int i = 0; i < n_live; i++) {
        pion_rc_dec(live[i]);
    }
    free(live);
    pion_rt_trim();

    int64_t st_reclaimed[7] = {0};
    pion_rt_allocator_stats(st_reclaimed, 7);
    if (has_slab_vm) {
        assert(st_reclaimed[0] <= st_base[0] + 1);
    }
    HOOK_ONLY("auto_trim_live_heap_geometric_backoff: page count against allocator_stats");
    printf("[PASS] auto_trim_live_heap_geometric_backoff (vm=%d live_mapped=%" PRId64 " trim_delta=%" PRId64 " reclaimed=%" PRId64 ")\n",
           has_slab_vm, st_live[0], trim_delta, st_reclaimed[0]);
}

#define SPARSE_PIN_WAVES 24
#define SPARSE_PIN_WAVE  (2u * 1024u * 1024u)

typedef struct {
    _Atomic(int64_t) peak_mapped;
    _Atomic(int64_t) peak_advised;
    _Atomic(int) cls_idx;
    int has_slab_vm;
} SparsePinAutoTrimCtx;

static SparsePinAutoTrimCtx g_sparse_pin_ctx;

static void sparse_pin_sample_peaks(void) {
    int64_t st[15] = {0};
    pion_rt_allocator_stats(st, 15);
    int64_t pm = atomic_load_explicit(&g_sparse_pin_ctx.peak_mapped, memory_order_relaxed);
    while (st[0] > pm &&
           !atomic_compare_exchange_weak_explicit(&g_sparse_pin_ctx.peak_mapped, &pm, st[0],
                                                   memory_order_relaxed, memory_order_relaxed)) {
    }
    int64_t pa = atomic_load_explicit(&g_sparse_pin_ctx.peak_advised, memory_order_relaxed);
    while (st[7] > pa &&
           !atomic_compare_exchange_weak_explicit(&g_sparse_pin_ctx.peak_advised, &pa, st[7],
                                                   memory_order_relaxed, memory_order_relaxed)) {
    }
}

static void sparse_pin_churn_worker(void *arg) {
    (void)arg;
    SparsePinAutoTrimCtx *ctx = &g_sparse_pin_ctx;
    static const uint32_t payloads[11] = {
        40u, 56u, 72u, 88u, 100u, 136u, 160u, 224u, 296u, 360u, 480u
    };
    static const uint32_t slots[11] = {
        64u, 80u, 96u, 112u, 128u, 160u, 192u, 256u, 320u, 384u, 512u
    };
    int c = atomic_load_explicit(&ctx->cls_idx, memory_order_relaxed);
    int n = (int)(SPARSE_PIN_WAVE / slots[c]);
    void **ptrs = (void **)malloc((size_t)n * sizeof(void *));
    assert(ptrs != NULL);
    for (int i = 0; i < n; i++) {
        uint64_t *p = (uint64_t *)pion_alloc(payloads[c], PION_TAG_STRUCT, NULL);
        p[0] = (uint64_t)(c * 100000 + i);
        ptrs[i] = p;
        if (ctx->has_slab_vm && (i & 511) == 511) sparse_pin_sample_peaks();
    }
    if (ctx->has_slab_vm) sparse_pin_sample_peaks();
    for (int i = 0; i < n; i++) {
        assert(((uint64_t *)ptrs[i])[0] == (uint64_t)(c * 100000 + i));
        pion_rc_dec(ptrs[i]);
    }
    free(ptrs);
}

static void test_auto_trim_sparse_pinned_bounded(void) {
    pion_rt_trim();
    int64_t st_base[15] = {0};
    pion_rt_allocator_stats(st_base, 15);
    int has_slab_vm = (st_base[1] == 65536);

    /* Pin 300 distinct sparse 64 KiB pages (1 live 1024-byte slot per page),
     * then churn 48 MiB (24 x 2 MiB waves) across 11 small classes (64..512 B)
     * with zero manual pion_rt_trim(). Dead pages of exiting workers sit on
     * vm->pages until auto-trim unmaps them, exposing the 2x vs 1.25x ceiling. */
    const int pin_pages = has_slab_vm ? 300 : 8;
    const int slots_per_page = 63;
    const int total_alloc = pin_pages * slots_per_page;
    void **all = (void **)malloc((size_t)total_alloc * sizeof(void *));
    void **pins = (void **)malloc((size_t)pin_pages * sizeof(void *));
    uintptr_t *seen = (uintptr_t *)calloc((size_t)pin_pages, sizeof(uintptr_t));
    assert(all && pins && seen);
    int n_pins = 0;
    uintptr_t last_pg = 0;
    for (int i = 0; i < total_alloc; i++) {
        uint64_t *p = (uint64_t *)pion_alloc(960u, PION_TAG_STRUCT, NULL);
        p[0] = (uint64_t)(0x51a00000u + (uint32_t)i);
        if (!has_slab_vm) {
            if (i < pin_pages) {
                pins[n_pins++] = p;
                all[i] = NULL;
            } else {
                all[i] = p;
            }
            continue;
        }
        uintptr_t pg = (uintptr_t)p & ~(uintptr_t)65535u;
        int found = (pg == last_pg && n_pins > 0);
        if (!found) {
            for (int k = 0; k < n_pins; k++) {
                if (seen[k] == pg) { found = 1; break; }
            }
        }
        last_pg = pg;
        if (!found && n_pins < pin_pages) {
            seen[n_pins] = pg;
            pins[n_pins++] = p;
            all[i] = NULL;
        } else {
            all[i] = p;
        }
    }
    assert(n_pins == pin_pages);
    for (int i = 0; i < total_alloc; i++) {
        if (all[i]) pion_rc_dec(all[i]);
    }
    free(all);
    free(seen);

    SparsePinAutoTrimCtx *ctx = &g_sparse_pin_ctx;
    atomic_store(&ctx->peak_mapped, 0);
    atomic_store(&ctx->peak_advised, 0);
    ctx->has_slab_vm = has_slab_vm;
    if (has_slab_vm) sparse_pin_sample_peaks();

    for (int w = 0; w < SPARSE_PIN_WAVES; w++) {
        atomic_store_explicit(&ctx->cls_idx, w % 11, memory_order_relaxed);
        void *sc = pion_scope_begin();
        pion_scope_spawn(sc, sparse_pin_churn_worker, NULL);
        pion_scope_end(sc);
        if (has_slab_vm) sparse_pin_sample_peaks();
    }
    int64_t st_end[15] = {0};
    pion_rt_allocator_stats(st_end, 15);
    if (has_slab_vm) sparse_pin_sample_peaks();
    int64_t peak_mapped = atomic_load(&ctx->peak_mapped);
    int64_t peak_advised = atomic_load(&ctx->peak_advised);
    if (has_slab_vm) {
        assert(st_end[6] > st_base[6]);
        /* 1.25x geometric backoff bounds 300 sparse pinned pages + 48 MiB churn well below
         * base + 460 pages (old 2x backoff grew past base + 600 pages). */
        assert(peak_mapped < st_base[0] + 460);
        assert(st_end[0] < st_base[0] + 460);
#ifdef PION_TEST_SCOPE_REAP_HOOK
        assert(pion_test_slab_vm_page_count() == (size_t)st_end[0]);
#endif
    }

    for (int i = 0; i < n_pins; i++) {
        uint64_t v = ((uint64_t *)pins[i])[0];
        assert(v >= 0x51a00000u && v < 0x51a00000u + (uint32_t)total_alloc);
        pion_rc_dec(pins[i]);
    }
    free(pins);
    pion_rt_trim();

    int64_t st_reclaimed[15] = {0};
    pion_rt_allocator_stats(st_reclaimed, 15);
    if (has_slab_vm) {
        assert(st_reclaimed[0] <= st_base[0] + 1);
    }
    HOOK_ONLY("auto_trim_sparse_pinned_bounded: page count against allocator_stats");
    printf("[PASS] auto_trim_sparse_pinned_bounded (vm=%d base=%" PRId64 " peak=%" PRId64 " end=%" PRId64
           " peak_advised=%" PRId64 " epoch_delta=%" PRId64 " reclaimed=%" PRId64 ")\n",
           has_slab_vm, st_base[0], peak_mapped, st_end[0], peak_advised,
           st_end[6] - st_base[6], st_reclaimed[0]);
}

typedef struct {
    void *trim_req_ch;
} MainDoorbellCtx;

static MainDoorbellCtx g_main_doorbell_ctx;
/* Rounds the worker finished; the main thread spins on it instead of blocking
 * in a channel receive, which would flush its local_free before the free. */
static _Atomic(int) g_main_doorbell_done;

static void main_doorbell_trim_worker(void *arg) {
    (void)arg;
    MainDoorbellCtx *ctx = &g_main_doorbell_ctx;
    int64_t tok = 0;
    /* Round 1: set g_main_slab.trim_pending doorbell from a worker thread. */
    assert(pion_chan_recv(ctx->trim_req_ch, &tok) == 1);
    pion_rt_trim();
    atomic_store_explicit(&g_main_doorbell_done, 1, memory_order_release);
    /* Round 2: reclaim pages flushed by main thread's single pion_rc_dec(). */
    assert(pion_chan_recv(ctx->trim_req_ch, &tok) == 1);
    pion_rt_trim();
    atomic_store_explicit(&g_main_doorbell_done, 2, memory_order_release);
}

static void test_mt_main_thread_doorbell_flush(void) {
    void *trim_req_ch = pion_chan_new(2, 0);
    pion_rc_freeze(trim_req_ch);

    pion_rt_trim();
    int64_t st_base[7] = {0};
    pion_rt_allocator_stats(st_base, 7);
    int has_slab_vm = (st_base[1] == 65536);

    /* Main thread fills > 2 MiB in its local_free, keeping 1 object held. */
    const int n_big = 4096;
    void **ptrs = (void **)malloc((size_t)n_big * sizeof(void *));
    assert(ptrs != NULL);
    for (int i = 0; i < n_big; i++) {
        uint64_t *p = (uint64_t *)pion_alloc(480u, PION_TAG_STRUCT, NULL);
        p[0] = (uint64_t)i;
        ptrs[i] = p;
    }
    void *held = pion_alloc(40u, PION_TAG_STRUCT, NULL);
    for (int i = 0; i < n_big; i++) {
        pion_rc_dec(ptrs[i]);
    }
    free(ptrs);

    g_main_doorbell_ctx = (MainDoorbellCtx){ trim_req_ch };
    atomic_store_explicit(&g_main_doorbell_done, 0, memory_order_relaxed);
    void *sc = pion_scope_begin();
    pion_scope_spawn(sc, main_doorbell_trim_worker, NULL);

    assert(pion_chan_send(trim_req_ch, 1) == 1);
    rt_test_wait_ge(&g_main_doorbell_done, 1);

    int64_t st_before[7] = {0};
    pion_rt_allocator_stats(st_before, 7);
    if (has_slab_vm) {
        assert(st_before[0] >= st_base[0] + 30);
    }

    /* Main thread's single free observes g_main_slab.trim_pending and flushes local_free.
     * Worker runs the second pion_rt_trim() so main thread's own trim cannot mask it. */
    pion_rc_dec(held);
    assert(pion_chan_send(trim_req_ch, 1) == 1);
    rt_test_wait_ge(&g_main_doorbell_done, 2);
    pion_scope_end(sc);

    int64_t st_after[7] = {0};
    pion_rt_allocator_stats(st_after, 7);
    if (has_slab_vm) {
        assert(st_after[0] < st_before[0] - 24);
        assert(st_after[0] <= st_base[0] + 1);
    }

    /* Main thread must still allocate cleanly afterwards with cleared trim_pending. */
    void *probe = pion_alloc(40u, PION_TAG_STRUCT, NULL);
    assert(probe != NULL);
    pion_rc_dec(probe);
    pion_rt_trim();

    pion_rc_dec(trim_req_ch);
    printf("[PASS] mt_main_thread_doorbell_flush (vm=%d base=%" PRId64 " before=%" PRId64 " after=%" PRId64 ")\n",
           has_slab_vm, st_base[0], st_before[0], st_after[0]);
}

typedef struct {
    _Atomic(int) stop;
    _Atomic(int) ready;
} DoorbellStressCtx;

static DoorbellStressCtx g_doorbell_stress_ctx;

static void doorbell_stress_worker(void *arg) {
    (void)arg;
    DoorbellStressCtx *ctx = &g_doorbell_stress_ctx;
    void *ring[64];
    memset(ring, 0, sizeof(ring));
    atomic_fetch_add_explicit(&ctx->ready, 1, memory_order_release);
    for (int iter = 0; iter < 4000; iter++) {
        int idx = iter & 63;
        if (ring[idx]) {
            pion_rc_dec(ring[idx]);
        }
        uint32_t sz = (iter & 1) ? 40u : 224u;
        uint64_t *p = (uint64_t *)pion_alloc(sz, PION_TAG_STRUCT, NULL);
        p[0] = (uint64_t)iter;
        ring[idx] = p;
        if ((iter & 255) == 0) {
            pion_rt_trim_thread();
        }
    }
    for (int i = 0; i < 64; i++) {
        if (ring[i]) pion_rc_dec(ring[i]);
    }
}

static void doorbell_stress_trimmer(void *arg) {
    (void)arg;
    DoorbellStressCtx *ctx = &g_doorbell_stress_ctx;
    while (atomic_load_explicit(&ctx->ready, memory_order_acquire) < 3) {
        /* wait for workers to start */
    }
    while (!atomic_load_explicit(&ctx->stop, memory_order_acquire)) {
        pion_rt_trim();
    }
}


/* Deterministic (zero-sleep) regression: in MT mode pion_destroy_tls must not
 * return a parent slab slot to local_free before its drop finishes, otherwise
 * a concurrent pion_rt_trim() flushing local_free can overwrite or unmap the
 * live parent payload (e.g. an array's length field) while children drop. */
#ifndef _WIN32
typedef struct {
    volatile int64_t len;
    volatile uint64_t canary;
    void *children[4];
} P0TrimParent;

typedef struct {
    pthread_mutex_t mu;
    pthread_cond_t cv;
    int step;
    _Atomic int child_drops;
} P0TrimCtx;

static P0TrimCtx g_p0_trim_ctx;

static void p0_trim_wait(int req_step) {
    pthread_mutex_lock(&g_p0_trim_ctx.mu);
    g_p0_trim_ctx.step = req_step;
    pthread_cond_broadcast(&g_p0_trim_ctx.cv);
    while (g_p0_trim_ctx.step == req_step) {
        pthread_cond_wait(&g_p0_trim_ctx.cv, &g_p0_trim_ctx.mu);
    }
    pthread_mutex_unlock(&g_p0_trim_ctx.mu);
}

static void p0_trim_child_drop(void *obj) {
    (void)obj;
    int idx = atomic_fetch_add_explicit(&g_p0_trim_ctx.child_drops, 1, memory_order_relaxed);
    if (idx == 0) {
        p0_trim_wait(1);
    }
}

static void p0_trim_parent_drop(void *obj) {
    P0TrimParent *p = (P0TrimParent *)obj;
    uint32_t own = pion_hdr_owner(p);
    for (int64_t i = 0; i < p->len; i++) {
        assert(p->len == 4 && p->canary == 0x504152454e543031ULL);
        assert(pion_hdr_owner(p) == own);
        pion_rc_dec(p->children[i]);
        if (i == 0) {
            p0_trim_wait(3);
        }
    }
    assert(p->len == 4 && p->canary == 0x504152454e543031ULL);
    assert(pion_hdr_owner(p) == own);
}

static void *p0_trim_trimmer(void *arg) {
    (void)arg;
    for (int s = 1; s <= 3; s += 2) {
        pthread_mutex_lock(&g_p0_trim_ctx.mu);
        while (g_p0_trim_ctx.step != s && g_p0_trim_ctx.step != 99) {
            pthread_cond_wait(&g_p0_trim_ctx.cv, &g_p0_trim_ctx.mu);
        }
        int cur = g_p0_trim_ctx.step;
        pthread_mutex_unlock(&g_p0_trim_ctx.mu);
        if (cur == 99) break;
        pion_rt_trim();
        pthread_mutex_lock(&g_p0_trim_ctx.mu);
        g_p0_trim_ctx.step = s + 1;
        pthread_cond_broadcast(&g_p0_trim_ctx.cv);
        pthread_mutex_unlock(&g_p0_trim_ctx.mu);
    }
    return NULL;
}

static void *p0_trim_worker(void *arg) {
    (void)arg;
    P0TrimParent *p = (P0TrimParent *)pion_alloc(sizeof(P0TrimParent), 0, (PionDropFn)p0_trim_parent_drop);
    p->len = 4;
    p->canary = 0x504152454e543031ULL;
    for (int i = 0; i < 4; i++) {
        p->children[i] = pion_alloc(16, 0, (PionDropFn)p0_trim_child_drop);
    }
    pion_rc_dec(p);
    assert(atomic_load_explicit(&g_p0_trim_ctx.child_drops, memory_order_relaxed) == 4);
    return NULL;
}
#endif

static void test_mt_parent_drop_concurrent_trim(void) {
#ifndef _WIN32
    assert(pthread_mutex_init(&g_p0_trim_ctx.mu, NULL) == 0);
    assert(pthread_cond_init(&g_p0_trim_ctx.cv, NULL) == 0);
    g_p0_trim_ctx.step = 0;
    atomic_store_explicit(&g_p0_trim_ctx.child_drops, 0, memory_order_relaxed);
    pthread_t th_t, th_w;
    assert(pthread_create(&th_t, NULL, p0_trim_trimmer, NULL) == 0);
    assert(pthread_create(&th_w, NULL, p0_trim_worker, NULL) == 0);
    assert(pthread_join(th_w, NULL) == 0);
    pthread_mutex_lock(&g_p0_trim_ctx.mu);
    g_p0_trim_ctx.step = 99;
    pthread_cond_broadcast(&g_p0_trim_ctx.cv);
    pthread_mutex_unlock(&g_p0_trim_ctx.mu);
    assert(pthread_join(th_t, NULL) == 0);
    pthread_cond_destroy(&g_p0_trim_ctx.cv);
    pthread_mutex_destroy(&g_p0_trim_ctx.mu);
#endif
    printf("[PASS] mt_parent_drop_concurrent_trim\n");
}

static void test_mt_doorbell_concurrent_trim_stress(void) {
    atomic_store_explicit(&g_doorbell_stress_ctx.stop, 0, memory_order_relaxed);
    atomic_store_explicit(&g_doorbell_stress_ctx.ready, 0, memory_order_relaxed);

    void *trim_sc = pion_scope_begin();
    pion_scope_spawn(trim_sc, doorbell_stress_trimmer, NULL);

    void *work_sc = pion_scope_begin();
    for (int w = 0; w < 3; w++) {
        pion_scope_spawn(work_sc, doorbell_stress_worker, NULL);
    }
    pion_scope_end(work_sc);

    atomic_store_explicit(&g_doorbell_stress_ctx.stop, 1, memory_order_release);
    pion_scope_end(trim_sc);
    pion_rt_trim();
    printf("[PASS] mt_doorbell_concurrent_trim_stress (3 alloc/free workers + concurrent trimmer, 0 race)\n");
}

/* Pre-MT single-threaded test (g_pion_mt == 0, 0 pion_enter_mt, 0 pion_rt_trim):
 * runs at the start of main() (and standalone via --st-frozen-recycle) to verify
 * both non-frozen local_free reuse (incl. !PION_DESTROY_LEAF paths) and ST frozen
 * reuse without leaking or unbounded page growth. */
static void test_st_fresh_frozen_and_local_recycle(void) {
    assert(pion_mt_flag == 0u);
    int64_t st0[7] = {0};
    pion_rt_allocator_stats(st0, 7);
    int has_slab_vm = (st0[1] == 65536);

    /* Phase 1: > 8 MiB of non-frozen small objects allocated & freed in 64-object waves. */
    void *batch[64];
    for (int r = 0; r < 256; r++) {
        for (int i = 0; i < 64; i++) {
            uint64_t *p = (uint64_t *)pion_alloc(480u, PION_TAG_STRUCT, NULL);
            p[0] = (uint64_t)(r * 64 + i);
            batch[i] = p;
        }
        for (int i = 0; i < 64; i++) {
            pion_rc_dec(batch[i]);
        }
    }
    int64_t st_local[7] = {0};
    pion_rt_allocator_stats(st_local, 7);
    if (has_slab_vm) {
        assert(st_local[0] < 16);
    }

    /* Phase 2: > 8 MiB of ST frozen small objects allocated, frozen, & freed in 64-object waves. */
    for (int r = 0; r < 256; r++) {
        for (int i = 0; i < 64; i++) {
            uint64_t *p = (uint64_t *)pion_alloc(480u, PION_TAG_STRUCT, NULL);
            p[0] = (uint64_t)(r * 64 + i);
            pion_rc_freeze(p);
            batch[i] = p;
        }
        for (int i = 0; i < 64; i++) {
            pion_rc_dec(batch[i]);
        }
    }
    int64_t st_frozen[7] = {0};
    pion_rt_allocator_stats(st_frozen, 7);
    if (has_slab_vm) {
        assert(st_frozen[0] < 32);
    }
    assert(pion_mt_flag == 0u);
    printf("[PASS] st_fresh_frozen_and_local_recycle (vm=%d local_pages=%" PRId64 " frozen_pages=%" PRId64 ")\n",
           has_slab_vm, st_local[0], st_frozen[0]);
}

/* pion_rt_trim() OS-page reclaim: each 64 KiB slab page keeps one live object
 * in OS page 0 (which holds the page header), every other slot is freed.
 * Trim must hand the other OS pages back to the kernel without unmapping the
 * page or touching the live object, refill from those pages before mapping new
 * ones (slots straddling OS pages included), and unmap the whole page once its
 * last object goes. Run in a fresh process: `--slab-subpage`. */
enum { SUBPAGE_CLASSES = 6, SUBPAGE_PAGES = 48, SUBPAGE_MT_WORKERS = 4, SUBPAGE_MT_ROUNDS = 6 };
static const uint32_t g_subpage_slots[SUBPAGE_CLASSES] = { 32u, 48u, 64u, 96u, 320u, 1024u };

static uint32_t subpage_os_page(void) {
#ifdef _WIN32
    SYSTEM_INFO si;
    GetSystemInfo(&si);
    return (uint32_t)si.dwPageSize;
#else
    return (uint32_t)sysconf(_SC_PAGESIZE);
#endif
}

static void subpage_fill(void *p, uint32_t payload, uint64_t tag) {
    memset(p, (int)(tag * 13u + 5u), payload);
    memcpy(p, &tag, sizeof(tag));
    memcpy((char *)p + payload - sizeof(tag), &tag, sizeof(tag));
}

static void subpage_check(const void *p, uint32_t payload, uint64_t tag) {
    uint64_t a = 0, b = 0;
    memcpy(&a, p, sizeof(a));
    memcpy(&b, (const char *)p + payload - sizeof(b), sizeof(b));
    assert(a == tag && b == tag);
    for (uint32_t k = sizeof(tag); k + sizeof(tag) < payload; k++) {
        assert(((const unsigned char *)p)[k] == (unsigned char)(tag * 13u + 5u));
    }
}

/* Resident bytes of the given 64 KiB pages (-1 where the OS cannot say). */
static int64_t subpage_resident(uintptr_t *pages, size_t n) {
#if defined(__linux__)
    unsigned char vec[16];
    long os_pg = sysconf(_SC_PAGESIZE);
    int64_t total = 0;
    for (size_t i = 0; i < n; i++) {
        assert(65536 / os_pg <= 16);
        assert(mincore((void *)pages[i], 65536, vec) == 0);
        for (long k = 0; k < 65536 / os_pg; k++) total += (vec[k] & 1) ? os_pg : 0;
    }
    return total;
#elif defined(__APPLE__) && !defined(PION_RT_MALLOC) && !defined(PION_TEST_HAS_SAN)
    (void)pages;
    (void)n;
    return (int64_t)pion_test_apple_phys_footprint();
#else
    (void)pages;
    (void)n;
    return -1;
#endif
}

static atomic_uint g_subpage_worker_id;
static atomic_size_t g_subpage_mt_advised;

static void subpage_mt_worker(void *arg) {
    (void)arg;
    uint64_t w = atomic_fetch_add(&g_subpage_worker_id, 1u);
    enum { N = 12000, KEEP = 61 };
    void **objs = (void **)malloc(N * sizeof(void *));
    assert(objs);
    for (int r = 0; r < SUBPAGE_MT_ROUNDS; r++) {
        for (int i = 0; i < N; i++) {
            uint32_t payload = g_subpage_slots[1 + i % 4] - (uint32_t)sizeof(PionHeader);
            objs[i] = pion_alloc_uninit(payload, PION_TAG_STRUCT, NULL);
            subpage_fill(objs[i], payload, ((uint64_t)w << 40) | ((uint64_t)r << 20) | (uint64_t)i);
        }
        for (int i = 0; i < N; i++) {
            if (i % KEEP) {
                pion_rc_dec(objs[i]);
                objs[i] = NULL;
            }
        }
        pion_rt_trim();
#ifdef PION_TEST_SCOPE_REAP_HOOK
        size_t adv = pion_test_slab_advised_granules();
        size_t seen = atomic_load(&g_subpage_mt_advised);
        while (adv > seen && !atomic_compare_exchange_weak(&g_subpage_mt_advised, &seen, adv)) {
        }
#endif
        for (int i = 0; i < N; i += KEEP) {
            uint32_t payload = g_subpage_slots[1 + i % 4] - (uint32_t)sizeof(PionHeader);
            subpage_check(objs[i], payload, ((uint64_t)w << 40) | ((uint64_t)r << 20) | (uint64_t)i);
            pion_rc_dec(objs[i]);
        }
        if (r & 1) pion_rt_trim_thread();
    }
    free(objs);
}

/* pion_rt_trim() unmaps pages, releases granules and drains the large-block
 * cache after it has released the slab lock. A trimmer that also churns large
 * blocks runs against long-lived threads whose surviving objects sit next to
 * granules being released (then wake those granules again) and against
 * short-lived threads that exit while a trim may still be releasing granules
 * of their pages: every object keeps its bytes, nothing is handed out twice. */
enum { TRIM_UL_PINNERS = 2, TRIM_UL_ROUNDS = 24, TRIM_UL_N = 3000, TRIM_UL_KEEP = 7 };
typedef struct {
    _Atomic(int) stop;
    _Atomic(int) ready;
    _Atomic(int) trims;
    atomic_uint next_id;
} TrimUnlockedCtx;
static TrimUnlockedCtx g_trim_ul;

static uint32_t trim_ul_payload(int i) {
    return g_subpage_slots[i % SUBPAGE_CLASSES] - (uint32_t)sizeof(PionHeader);
}

static uint64_t trim_ul_tag(uint64_t id, int i, int keep, int refilled) {
    return (id << 32) | (uint64_t)i | (refilled && i % keep ? ((uint64_t)1 << 31) : 0u);
}

/* Checks objs[i] for i % keep == 0 (refilled == 0) or every object. */
static void trim_ul_check(void **objs, int n, int keep, uint64_t id, int refilled) {
    for (int i = 0; i < n; i += refilled ? 1 : keep) {
        subpage_check(objs[i], trim_ul_payload(i), trim_ul_tag(id, i, keep, refilled));
    }
}

/* Waits for `wait_trims` more trims (so one whole trim ran after the caller
 * flushed), checking while it waits and once more after. */
static void trim_ul_wait(void **objs, int n, int keep, uint64_t id, int refilled, int wait_trims) {
    int t0 = atomic_load_explicit(&g_trim_ul.trims, memory_order_acquire);
    while (atomic_load_explicit(&g_trim_ul.trims, memory_order_acquire) - t0 < wait_trims) {
        trim_ul_check(objs, n, keep, id, refilled);
    }
    trim_ul_check(objs, n, keep, id, refilled);
}

/* Allocates n objects, frees all but every keep-th, waits for `wait_trims`
 * more trims and checks the survivors, then refills (waking hidden slots)
 * and checks everything before freeing it. */
static void trim_ul_cycle(void **objs, int n, int keep, uint64_t id, int wait_trims) {
    for (int i = 0; i < n; i++) {
        objs[i] = pion_alloc_uninit(trim_ul_payload(i), PION_TAG_STRUCT, NULL);
        subpage_fill(objs[i], trim_ul_payload(i), trim_ul_tag(id, i, keep, 0));
    }
    for (int i = 0; i < n; i++) {
        if (i % keep) {
            pion_rc_dec(objs[i]);
            objs[i] = NULL;
        }
    }
    pion_rt_trim_thread();
    trim_ul_wait(objs, n, keep, id, 0, wait_trims);
    for (int i = 0; i < n; i++) {
        if (!objs[i]) {
            objs[i] = pion_alloc_uninit(trim_ul_payload(i), PION_TAG_STRUCT, NULL);
            subpage_fill(objs[i], trim_ul_payload(i), trim_ul_tag(id, i, keep, 1));
        }
    }
    trim_ul_wait(objs, n, keep, id, 1, wait_trims);
    for (int i = 0; i < n; i++) pion_rc_dec(objs[i]);
}

static void trim_ul_trimmer(void *arg) {
    (void)arg;
    while (atomic_load_explicit(&g_trim_ul.ready, memory_order_acquire) < TRIM_UL_PINNERS) {
    }
    for (uint32_t i = 0; !atomic_load_explicit(&g_trim_ul.stop, memory_order_acquire); i++) {
        /* Two large blocks freed into the cache that this trim drains. */
        uint32_t big = 300000u + (i & 7u) * 40000u;
        unsigned char *a = pion_alloc_uninit(big, PION_TAG_STRUCT, NULL);
        unsigned char *b = pion_alloc_uninit(big + 70000u, PION_TAG_STRUCT, NULL);
        a[0] = a[big - 1u] = 0x5a;
        b[0] = b[big + 69999u] = 0xa5;
        assert(a[0] == 0x5a && b[big + 69999u] == 0xa5);
        pion_rc_dec(a);
        pion_rc_dec(b);
        pion_rt_trim();
        atomic_fetch_add_explicit(&g_trim_ul.trims, 1, memory_order_release);
    }
}

#ifdef PION_TEST_SCOPE_REAP_HOOK
extern void (*pion_test_vm_release_hook)(void *addr, size_t len);
extern size_t pion_test_slab_advise_scans;
/* Slab pages the pinners watch, and how often a trim handed back a range
 * of each (from the release itself, after the slab lock). */
enum { TRIM_UL_WATCH = 32 };
static _Atomic(uintptr_t) g_trim_ul_watch[TRIM_UL_WATCH];
static atomic_int g_trim_ul_hits[TRIM_UL_WATCH];
static atomic_int g_trim_ul_nwatch;

static void trim_ul_release_hook(void *addr, size_t len) {
    (void)len;
    int n = atomic_load_explicit(&g_trim_ul_nwatch, memory_order_acquire);
    for (int i = 0; i < n && i < TRIM_UL_WATCH; i++) {
        if ((((uintptr_t)addr) & ~(uintptr_t)65535u) == atomic_load(&g_trim_ul_watch[i])) {
            atomic_fetch_add(&g_trim_ul_hits[i], 1);
        }
    }
}
#endif

/* Fills pages of the 1536 B class (no other thread of this test uses it), so
 * every page but the last has all its slots issued, then keeps only the
 * objects inside each page's first granule: once a whole trim ran after the
 * flush, the concurrent trimmer has handed back every other granule of
 * those pages outside the slab lock, while the kept objects stay intact. */
static void trim_ul_advise_pages(void) {
    enum { M = 6 * 41 + 1 };
    void *objs[M];
    const uint32_t payload = 1536u - (uint32_t)sizeof(PionHeader);
    uint32_t gran = subpage_os_page();
    if (gran < 4096u) gran = 4096u;
    int64_t st[8] = {0};
    pion_rt_allocator_stats(st, 8);
    /* Only VM slab pages (64 KiB) with granules smaller than a page. */
    if (st[1] != 65536 || gran >= 65536u) return;
    size_t kept = 0;
    for (int i = 0; i < M; i++) {
        objs[i] = pion_alloc_uninit(payload, PION_TAG_STRUCT, NULL);
        subpage_fill(objs[i], payload, 0xad0000u + (uint64_t)i);
    }
#ifdef PION_TEST_SCOPE_REAP_HOOK
    /* 8 watch entries of this thread (its 7 pages at most). */
    int w0 = atomic_fetch_add(&g_trim_ul_nwatch, 8), nw = 0;
    assert(w0 + 8 <= TRIM_UL_WATCH);
#endif
    for (int i = 0; i < M; i++) {
        uintptr_t slot = (uintptr_t)objs[i] - sizeof(PionHeader);
        if ((slot & 65535u) + 1536u > gran) {
            pion_rc_dec(objs[i]);
            objs[i] = NULL;
            continue;
        }
        kept++;
#ifdef PION_TEST_SCOPE_REAP_HOOK
        /* One entry per page (objects of a page are consecutive). */
        uintptr_t pg = slot & ~(uintptr_t)65535u;
        if (nw == 0 || atomic_load(&g_trim_ul_watch[w0 + nw - 1]) != pg) {
            assert(nw < 8);
            atomic_store(&g_trim_ul_hits[w0 + nw], 0);
            atomic_store(&g_trim_ul_watch[w0 + nw], pg);
            nw++;
        }
#endif
    }
    pion_rt_trim_thread();
    int t0 = atomic_load_explicit(&g_trim_ul.trims, memory_order_acquire);
    while (atomic_load_explicit(&g_trim_ul.trims, memory_order_acquire) - t0 < 2) {
    }
#ifdef PION_TEST_SCOPE_REAP_HOOK
    /* At least the 5 full pages this thread owns alone went through the
     * release of a trim (fails if that release is skipped). */
    int hit_pages = 0;
    for (int k = 0; k < nw; k++) hit_pages += atomic_load(&g_trim_ul_hits[w0 + k]) > 0;
    assert(hit_pages >= 5);
#endif
    pion_rt_allocator_stats(st, 8);
    assert(st[7] >= (int64_t)(5u * (65536u / gran - 1u) * gran));
    assert(kept > 0);
    for (int i = 0; i < M; i++) {
        if (objs[i]) {
            subpage_check(objs[i], payload, 0xad0000u + (uint64_t)i);
            pion_rc_dec(objs[i]);
        }
    }
}

static void trim_ul_pinner(void *arg) {
    (void)arg;
    void **objs = (void **)malloc(TRIM_UL_N * sizeof(void *));
    assert(objs);
    atomic_fetch_add_explicit(&g_trim_ul.ready, 1, memory_order_release);
    trim_ul_advise_pages();
    for (int r = 0; r < TRIM_UL_ROUNDS; r++) {
        uint64_t id = atomic_fetch_add(&g_trim_ul.next_id, 1u);
        trim_ul_cycle(objs, TRIM_UL_N, TRIM_UL_KEEP, id, 2);
    }
    free(objs);
}

/* Exits right after its objects die, often while a trim still releases
 * granules of its pages. */
static void trim_ul_short(void *arg) {
    (void)arg;
    void *objs[600];
    uint64_t id = atomic_fetch_add(&g_trim_ul.next_id, 1u);
    trim_ul_cycle(objs, 600, 5, id, 1);
}

#ifdef PION_TEST_SCOPE_REAP_HOOK
typedef struct {
    atomic_int step;
    uint32_t gran;
    uintptr_t page;
    int n_on_page;
    int n_other;
    void *on_page[544];
    void *other[64];
} RetBumpCtx;

static RetBumpCtx g_ret_bump;

static void ret_bump_thread_a(void *arg) {
    (void)arg;
    uint32_t gran = g_ret_bump.gran;
    const uint32_t payload = 8u; /* 24 B header + 8 B payload = 32 B slot (class 0) */
    uintptr_t target = 0;
    int np = 0, no = 0;
    for (;;) {
        void *o = pion_alloc_uninit(payload, PION_TAG_STRUCT, NULL);
        uintptr_t pg = (uintptr_t)o & ~(uintptr_t)65535u;
        uintptr_t lo = (uintptr_t)o - sizeof(PionHeader) - pg;
        pion_rc_freeze(o);
        if (!target && lo < gran) target = pg;
        if (pg == target) {
            assert(np < 544);
            g_ret_bump.on_page[np++] = o;
            if (lo < gran && lo + 32u > gran) break;
        } else {
            assert(no < 64);
            g_ret_bump.other[no++] = o;
        }
    }
    assert(np == (int)(gran / 32u - 1u));
    g_ret_bump.page = target;
    g_ret_bump.n_on_page = np;
    g_ret_bump.n_other = no;
    atomic_store_explicit(&g_ret_bump.step, 1, memory_order_release);

    /* Spin-yield (never pion_chan_recv, which calls pion_rt_trim_thread()). */
    rt_test_wait_ge(&g_ret_bump.step, 2);
    /* Retire bump page: shrinks capacity to issued and must set PION_SLAB_DIRTY. */
    pion_rt_trim_thread();
    /* Take one reclaim batch (32 slots 31..0 inside granule 0) so page stays alive
     * with its 31 remaining local_free slots un-staged during thread B's trim. */
    void *pin = pion_alloc_uninit(payload, PION_TAG_STRUCT, NULL);
    assert(((uintptr_t)pin & ~(uintptr_t)65535u) == target);
    uintptr_t pin_lo = (uintptr_t)pin - sizeof(PionHeader) - target;
    assert(pin_lo + 32u <= gran);
    atomic_store_explicit(&g_ret_bump.step, 3, memory_order_release);

    rt_test_wait_ge(&g_ret_bump.step, 4);
    pion_rc_dec(pin);
    pion_rt_trim_thread();
}

static void test_slab_retired_bump_shrink_dirty(uint32_t gran) {
    pion_rt_trim();
    size_t pages0 = pion_test_slab_vm_page_count();
    size_t adv0 = pion_test_slab_advised_granules();
    memset(&g_ret_bump, 0, sizeof(g_ret_bump));
    atomic_store(&g_ret_bump.step, 0);
    g_ret_bump.gran = gran;

    void *sc = pion_scope_begin();
    pion_scope_spawn(sc, ret_bump_thread_a, NULL);
    rt_test_wait_ge(&g_ret_bump.step, 1);
    for (int i = 0; i < g_ret_bump.n_other; i++) pion_rc_dec(g_ret_bump.other[i]);
    /* Free forward so batch 0 (slots 31..0 in granule 0) lands at page->head front. */
    for (int i = 0; i < g_ret_bump.n_on_page; i++) pion_rc_dec(g_ret_bump.on_page[i]);
    pion_rt_trim_thread();
    pion_rt_trim(); /* Clears DIRTY while unissued slot keeps granule 1 busy. */
    atomic_store_explicit(&g_ret_bump.step, 2, memory_order_release);

    rt_test_wait_ge(&g_ret_bump.step, 3);
    size_t adv_before = pion_test_slab_advised_granules();
    size_t scans_before = pion_test_slab_advise_scans;
    atomic_store(&g_trim_ul_nwatch, 1);
    atomic_store(&g_trim_ul_watch[0], g_ret_bump.page);
    atomic_store(&g_trim_ul_hits[0], 0);
    pion_test_vm_release_hook = trim_ul_release_hook;

    pion_rt_trim();
    size_t adv_after = pion_test_slab_advised_granules();
    size_t scans_after = pion_test_slab_advise_scans;
    int hits = atomic_load(&g_trim_ul_hits[0]);
    pion_test_vm_release_hook = NULL;
    assert(scans_after > scans_before);
    assert(adv_after == adv_before + 1u);
    assert(hits > 0);

    atomic_store_explicit(&g_ret_bump.step, 4, memory_order_release);
    pion_scope_end(sc);
    pion_rt_trim();
    assert(pion_test_slab_vm_page_count() <= pages0);
    assert(pion_test_slab_advised_granules() == adv0);
    printf("[PASS] slab_retired_bump_shrink_dirty (granule=%u adv %zu->%zu scans +%zu hits=%d)\n",
           gran, adv_before, adv_after, scans_after - scans_before, hits);
}
#endif

static void test_slab_dirty_skip_and_readvise(void) {
#ifdef PION_TEST_SCOPE_REAP_HOOK
    pion_rt_trim();
    int64_t st0[8] = {0};
    pion_rt_allocator_stats(st0, 8);
    uint32_t gran = subpage_os_page();
    if (st0[1] != 65536 || gran < 4096u || gran > 16384u || (gran & (gran - 1u)) != 0u) {
        printf("[SKIP] slab_dirty_skip_and_readvise\n");
        return;
    }
    enum { CAP = 63, N = 4 * CAP };
    const uint32_t payload = 1024u - (uint32_t)sizeof(PionHeader);
    size_t pages0 = pion_test_slab_vm_page_count();
    size_t adv0 = pion_test_slab_advised_granules();
    void *objs[N];
    for (int i = 0; i < N; i++) {
        objs[i] = pion_alloc_uninit(payload, PION_TAG_STRUCT, NULL);
        subpage_fill(objs[i], payload, 0x6100u + (uint64_t)i);
    }
    uintptr_t page = 0;
    for (int i = 0; i < N && !page; i++) {
        uintptr_t pg = (uintptr_t)objs[i] & ~(uintptr_t)65535u;
        int n = 0;
        for (int j = 0; j < N; j++) n += ((uintptr_t)objs[j] & ~(uintptr_t)65535u) == pg;
        if (n == CAP) page = pg;
    }
    assert(page);
    int g0 = -1, g2 = -1;
    for (int i = 0; i < N; i++) {
        uintptr_t lo = (uintptr_t)objs[i] - sizeof(PionHeader) - page;
        if (((uintptr_t)objs[i] & ~(uintptr_t)65535u) == page) {
            if (g0 < 0 && lo + 1024u <= gran) { g0 = i; continue; }
            if (g2 < 0 && lo >= 2u * gran && lo + 1024u <= 3u * gran) { g2 = i; continue; }
        }
        pion_rc_dec(objs[i]);
        objs[i] = NULL;
    }
    assert(g0 >= 0 && g2 >= 0);

    atomic_store(&g_trim_ul_nwatch, 1);
    atomic_store(&g_trim_ul_watch[0], page);
    atomic_store(&g_trim_ul_hits[0], 0);
    pion_test_vm_release_hook = trim_ul_release_hook;

    /* Trim 1: initial advise of the dirty page. */
    pion_rt_trim();
    size_t adv1 = pion_test_slab_advised_granules();
    size_t scans_after_trim1 = pion_test_slab_advise_scans;
    int hits1 = atomic_load(&g_trim_ul_hits[0]);
    assert(adv1 == adv0 + (65536u / gran - 2u));
    assert(hits1 > 0);

    /* Trim 2: clean steady state must skip pion_slab_advise_page completely. */
    atomic_store(&g_trim_ul_hits[0], 0);
    pion_rt_trim();
    assert(pion_test_slab_advise_scans == scans_after_trim1);
    assert(atomic_load(&g_trim_ul_hits[0]) == 0);
    assert(pion_test_slab_advised_granules() == adv1);

    /* Trim 3: freeing granule 2 pin re-dirties and advises granule 2. */
    pion_rc_dec(objs[g2]);
    objs[g2] = NULL;
    atomic_store(&g_trim_ul_hits[0], 0);
    pion_rt_trim();
    size_t adv3 = pion_test_slab_advised_granules();
    assert(atomic_load(&g_trim_ul_hits[0]) > 0);
    assert(adv3 == adv1 + 1u);

    /* Trim 4: unhide alone (with NO stage/free on page) must set PION_SLAB_DIRTY
     * so the subsequent trim re-advises untouched free granules of page.
     * Drain all 3 remaining slots of the 4-slot local_free batch after unhide
     * so pion_slab_put_back gathers zero slots from page. */
    void *held[24];
    int n_held = 0;
    while (pion_test_slab_advised_granules() > adv0 && n_held < 24) {
        held[n_held] = pion_alloc_uninit(payload, PION_TAG_STRUCT, NULL);
        assert(((uintptr_t)held[n_held] & ~(uintptr_t)65535u) == page);
        subpage_fill(held[n_held], payload, 0x6200u + (uint64_t)n_held);
        n_held++;
    }
    assert(pion_test_slab_advised_granules() == adv0);
    assert(n_held + 3 <= 24);
    for (int k = 0; k < 3; k++) {
        held[n_held] = pion_alloc_uninit(payload, PION_TAG_STRUCT, NULL);
        assert(((uintptr_t)held[n_held] & ~(uintptr_t)65535u) == page);
        subpage_fill(held[n_held], payload, 0x6200u + (uint64_t)n_held);
        n_held++;
    }
    uint32_t busy = 1u;
    {
        uintptr_t lo = (uintptr_t)objs[g0] - sizeof(PionHeader) - page;
        busy |= (1u << (lo / gran)) | (1u << ((lo + 1023u) / gran));
    }
    for (int i = 0; i < n_held; i++) {
        uintptr_t lo = (uintptr_t)held[i] - sizeof(PionHeader) - page;
        busy |= (1u << (lo / gran)) | (1u << ((lo + 1023u) / gran));
    }
    size_t expected_adv = 0;
    for (uint32_t g = 1u; g < 65536u / gran; g++) {
        if (!(busy & (1u << g))) expected_adv++;
    }
    atomic_store(&g_trim_ul_hits[0], 0);
    pion_rt_trim();
    size_t adv4 = pion_test_slab_advised_granules();
    assert(atomic_load(&g_trim_ul_hits[0]) > 0);
    assert(adv4 == adv0 + expected_adv);

    /* Trim 5: freeing last pins unmaps back to baseline. */
    subpage_check(objs[g0], payload, 0x6100u + (uint64_t)g0);
    for (int i = 0; i < n_held; i++) {
        subpage_check(held[i], payload, 0x6200u + (uint64_t)i);
        pion_rc_dec(held[i]);
    }
    pion_rc_dec(objs[g0]);
    objs[g0] = NULL;
    pion_test_vm_release_hook = NULL;
    pion_rt_trim();
    assert(pion_test_slab_vm_page_count() <= pages0);
    assert(pion_test_slab_advised_granules() == adv0);
    printf("[PASS] slab_dirty_skip_and_readvise (granule=%u adv %zu->%zu->%zu->%zu->%zu hits1=%d)\n",
           gran, adv0, adv1, adv3, adv4, adv0, hits1);
    test_slab_retired_bump_shrink_dirty(gran);
#else
    HOOK_ONLY("slab_dirty_skip_and_readvise");
#endif
}

/* A contiguous single-page free run longer than 256 slots (e.g., 509 slots on
 * Apple Silicon 16 KiB refill) must be spliced onto page->head in one piece so
 * pion_rt_trim() preserves LIFO order rather than reversing chunks. */
static void test_slab_stage_preserves_lifo(void) {
    pion_rt_trim();
    int64_t st[2] = {0};
    pion_rt_allocator_stats(st, 2);
    if (st[1] != 65536) {
        printf("[SKIP] slab_stage_preserves_lifo\n");
        return;
    }
    enum { N = 600, OTHER_MAX = 4096 };
    void **on_page = (void **)malloc(N * sizeof(void *));
    void **other = (void **)malloc(OTHER_MAX * sizeof(void *));
    assert(on_page && other);
    uintptr_t target = 0;
    int np = 0, no = 0;
    while (np < N) {
        void *o = pion_alloc_uninit(8u, PION_TAG_STRUCT, NULL);
        uintptr_t pg = (uintptr_t)o & ~(uintptr_t)65535u;
        uintptr_t lo = (uintptr_t)o - sizeof(PionHeader) - pg;
        if (!target && lo + 128u <= 4096u) {
            target = pg;
        }
        if (pg == target) {
            on_page[np++] = o;
        } else {
            assert(no < OTHER_MAX);
            other[no++] = o;
        }
    }
    void *want0 = on_page[0];
    void *want1 = on_page[2];
    /* Keep one live slot in every 4 KiB granule touched by on_page[] so
     * pion_slab_advise_page() hides nothing (its keep rebuild reverses
     * page->head) and only pion_slab_gather() orders the >256-slot run. */
    unsigned char keep[N];
    memset(keep, 0, sizeof(keep));
    uint32_t g1 = (uint32_t)(((uintptr_t)on_page[1] - sizeof(PionHeader) - target) >> 12);
    uint32_t anchored = 1u << g1;
    keep[1] = 1;
    int free_run = 0;
    /* Reverse free so local_free[0] starts slot 0 -> slot 2 -> ... (>500 slots on target). */
    for (int i = N - 1; i >= 2; i--) {
        uint32_t g = (uint32_t)(((uintptr_t)on_page[i] - sizeof(PionHeader) - target) >> 12);
        if (i != 2 && !(anchored & (1u << g))) {
            anchored |= 1u << g;
            keep[i] = 1;
        } else {
            pion_rc_dec(on_page[i]);
            free_run++;
        }
    }
    pion_rc_dec(on_page[0]);
    free_run++;
    assert(free_run > 500);
    pion_rt_trim();
    void *got0 = pion_alloc_uninit(8u, PION_TAG_STRUCT, NULL);
    void *got1 = pion_alloc_uninit(8u, PION_TAG_STRUCT, NULL);
    assert(got0 == want0);
    assert(got1 == want1);
    pion_rc_dec(got1);
    pion_rc_dec(got0);
    for (int i = 0; i < N; i++) {
        if (keep[i]) pion_rc_dec(on_page[i]);
    }
    for (int i = 0; i < no; i++) pion_rc_dec(other[i]);
    free(other);
    free(on_page);
    pion_rt_trim();
    printf("[PASS] slab_stage_preserves_lifo (run=%d)\n", free_run);
}

#ifdef PION_TEST_SCOPE_REAP_HOOK
extern _Atomic(size_t) pion_test_slab_locks, pion_test_slab_segs;

static int trim_thread_ptr_cmp(const void *a, const void *b) {
    uintptr_t x = *(const uintptr_t *)a, y = *(const uintptr_t *)b;
    return (x > y) - (x < y);
}

/* pion_rt_trim_thread() after n blocks of three size classes are freed: one segment per page however the frees interleave, the slab
 * lock taken once plus once per 128 segments, and every slot back exactly
 * once. Blocks are freed in the order they came, or shuffled (nearly one run
 * per slot). */
static void trim_thread_coalesce(int n, int shuffle) {
    static const uint32_t payload[3] = {8u, 40u, 232u};
    void **o = (void **)malloc((size_t)n * sizeof(void *));
    uintptr_t *pg = (uintptr_t *)malloc((size_t)n * sizeof(uintptr_t));
    assert(o && pg);
    int64_t st0[10] = {0}, st1[10] = {0};
    pion_rt_trim_thread();
    pion_rt_trim();
    pion_rt_allocator_stats(st0, 10);
    size_t npages = 0, mapped = 0;
    for (int round = 0; round < 2; round++) {
        for (int i = 0; i < n; i++) {
            o[i] = pion_alloc_uninit(payload[i % 3], PION_TAG_STRUCT, NULL);
            subpage_fill(o[i], payload[i % 3], 0x7100u + (uint64_t)i);
        }
        /* A slot lost in round 0 would take a new page in round 1, and one put
         * back twice would be handed out twice. */
        size_t now_mapped = pion_test_slab_vm_page_count();
        assert(round == 0 || now_mapped <= mapped);
        mapped = now_mapped;
        for (int i = 0; i < n; i++) subpage_check(o[i], payload[i % 3], 0x7100u + (uint64_t)i);
        for (int i = 0; i < n; i++) pg[i] = (uintptr_t)o[i] >> 16;
        qsort(pg, (size_t)n, sizeof(pg[0]), trim_thread_ptr_cmp);
        npages = 1;
        for (int i = 1; i < n; i++) npages += pg[i] != pg[i - 1];
        /* What the refills left in the free lists goes back first. */
        pion_rt_trim_thread();
        uint64_t rng = 0x9E3779B97F4A7C15ull;
        for (int i = n - 1; shuffle && i > 0; i--) {
            rng = rng * 6364136223846793005ull + 1442695040888963407ull;
            int j = (int)((rng >> 33) % (uint64_t)(i + 1));
            void *t = o[i];
            o[i] = o[j];
            o[j] = t;
        }
        for (int i = 0; i < n; i++) pion_rc_dec(o[i]);
        size_t segs = atomic_load(&pion_test_slab_segs), locks = atomic_load(&pion_test_slab_locks);
        pion_rt_trim_thread();
        segs = atomic_load(&pion_test_slab_segs) - segs;
        locks = atomic_load(&pion_test_slab_locks) - locks;
        assert(segs == npages);
        assert(locks == 1u + npages / 128u);
    }
    pion_rt_trim();
    pion_rt_allocator_stats(st1, 10);
    assert(st1[9] == st0[9]);
    assert(st1[0] <= st0[0]);
    free(pg);
    free(o);
    printf("[PASS] slab_trim_thread_coalesce (%d blocks %s: %zu pages)\n",
           n, shuffle ? "shuffled" : "in order", npages);
}

static void *g_trim_idle_obj;
static _Atomic(int) g_trim_idle_step;

static size_t trim_thread_locks(void) {
    size_t before = atomic_load(&pion_test_slab_locks);
    pion_rt_trim_thread();
    return atomic_load(&pion_test_slab_locks) - before;
}

/* Only one of this thread and the main one runs at a time, so the counts are
 * exact. */
static void trim_idle_worker(void *arg) {
    (void)arg;
    rt_test_wait_ge(&g_trim_idle_step, 0);
    /* 2 KiB slots: alone on a fresh page that keeps issuing. */
    void *o = pion_alloc_uninit(2048u - (uint32_t)sizeof(PionHeader), PION_TAG_STRUCT, NULL);
    pion_rc_freeze(o);
    pion_rt_trim_thread();
    for (int i = 0; i < 100; i++) assert(trim_thread_locks() == 0);
    g_trim_idle_obj = o;
    atomic_store_explicit(&g_trim_idle_step, 1, memory_order_release);

    /* The main thread trimmed: answered once, then idle again. */
    rt_test_wait_ge(&g_trim_idle_step, 2);
    int64_t st[14] = {0};
    pion_rt_allocator_stats(st, 14);
    int64_t pending = st[13];
    assert(trim_thread_locks() == 1);
    pion_rt_allocator_stats(st, 14);
    assert(st[13] == pending - 1);
    assert(trim_thread_locks() == 0);
    atomic_store_explicit(&g_trim_idle_step, 3, memory_order_release);

    /* The main thread put the last block of this thread's page back: nothing
     * is cached here, yet the page has to stop issuing. */
    rt_test_wait_ge(&g_trim_idle_step, 4);
    assert(trim_thread_locks() == 1);
    assert(trim_thread_locks() == 0);
    atomic_store_explicit(&g_trim_idle_step, 5, memory_order_release);
    rt_test_wait_ge(&g_trim_idle_step, 6);
}

/* pion_rt_trim_thread() with nothing to give back takes no lock, and still
 * does what a trim or another thread's frees left for it to do. */
static void test_mt_trim_thread_idle(void) {
    pion_rt_trim();
    atomic_store(&g_trim_idle_step, -1);
    void *sc = pion_scope_begin();
    pion_scope_spawn(sc, trim_idle_worker, NULL);
    atomic_store_explicit(&g_trim_idle_step, 0, memory_order_release);
    rt_test_wait_ge(&g_trim_idle_step, 1);
    pion_rt_trim();
    atomic_store_explicit(&g_trim_idle_step, 2, memory_order_release);
    rt_test_wait_ge(&g_trim_idle_step, 3);
    pion_rc_dec(g_trim_idle_obj);
    pion_rt_trim_thread();
    size_t pages = pion_test_slab_vm_page_count();
    atomic_store_explicit(&g_trim_idle_step, 4, memory_order_release);
    rt_test_wait_ge(&g_trim_idle_step, 5);
    pion_rt_trim();
    assert(pion_test_slab_vm_page_count() < pages);
    atomic_store_explicit(&g_trim_idle_step, 6, memory_order_release);
    pion_scope_end(sc);
    printf("[PASS] mt_trim_thread_idle\n");
}
#endif

#ifdef PION_TEST_SCOPE_REAP_HOOK
/* Slots that one thread frees for another: they go to the inbox of the thread
 * that owns their page. Only one thread runs at a time here, so the counts are
 * exact. Blocks of 256 B slots, a size nothing else here allocates. */
extern void (*pion_test_slab_send_hook)(void);

enum { INBOX_MAX = 600 };
static void *g_inbox_objs[INBOX_MAX];
static int g_inbox_n;
static void *g_inbox_scope;
static _Atomic(int) g_inbox_step;

static void inbox_step(int n) { atomic_store_explicit(&g_inbox_step, n, memory_order_release); }

static uintptr_t inbox_page(void *o) { return (uintptr_t)o >> 16; }

/* Frozen: any thread may free it, and it comes back as another thread's would. */
static void *inbox_new(void) {
    void *o = pion_alloc_uninit(232u, PION_TAG_STRUCT, NULL);
    pion_rc_freeze(o);
    return o;
}

/* A thread's first block takes the lock to get its lists. This one leaves a
 * free slot of another size there: a thread that took an old trim for one it
 * has to answer would take the lock again to put it back. */
static size_t inbox_first(void) {
    pion_rc_dec(pion_alloc_uninit(8u, PION_TAG_STRUCT, NULL));
    return atomic_load(&pion_test_slab_locks);
}

/* Blocks up to the first one on a second page. Those of one page take the
 * lock once. */
static void inbox_fill(void) {
    size_t locks = inbox_first() + 1u;
    g_inbox_n = 0;
    for (;;) {
        assert(g_inbox_n < INBOX_MAX);
        void *o = g_inbox_objs[g_inbox_n++] = inbox_new();
        if (inbox_page(o) != inbox_page(g_inbox_objs[0])) return;
        assert(atomic_load(&pion_test_slab_locks) == locks);
    }
}

/* Inboxes that are not empty. */
static int64_t inbox_waiting(void) {
    int64_t st[4] = {0};
    pion_rt_allocator_stats(st, 4);
    return st[3];
}

static void inbox_begin(void (*fn)(void *)) {
    inbox_step(0);
    g_inbox_scope = pion_scope_begin();
    pion_scope_spawn(g_inbox_scope, fn, NULL);
    rt_test_wait_ge(&g_inbox_step, 1);
}

static void inbox_filler(void *arg) {
    (void)arg;
    inbox_fill();
    inbox_step(1);
    rt_test_wait_ge(&g_inbox_step, 2);
}

/* The slots of a thread that is gone serve the next one short of a page,
 * whether they were sent before it exited or after: no page is mapped. */
static void test_mt_inbox_orphans(int late) {
    pion_rt_trim();
    size_t base = pion_test_slab_vm_page_count();
    inbox_begin(inbox_filler);
    if (late) {
        inbox_step(2);
        pion_scope_end(g_inbox_scope);
    }
    size_t locks = atomic_load(&pion_test_slab_locks);
    for (int i = 0; i < g_inbox_n; i++) pion_rc_dec(g_inbox_objs[i]);
    assert(atomic_load(&pion_test_slab_locks) == locks);
    assert(inbox_waiting() == 1);
    if (!late) {
        inbox_step(2);
        pion_scope_end(g_inbox_scope);
        assert(inbox_waiting() == 0);
    }
    size_t pages = pion_test_slab_vm_page_count(), segs = atomic_load(&pion_test_slab_segs);
    /* A page holds g_inbox_n - 1. The second one has issued one of them, and
     * the last g_inbox_n % 32 blocks are still in this thread's own list. */
    int n = g_inbox_n - 2 + (g_inbox_n & ~31);
    void **mine = (void **)malloc((size_t)n * sizeof(void *));
    assert(mine);
    for (int i = 0; i < n; i++) mine[i] = inbox_new();
    assert(pion_test_slab_vm_page_count() == pages);
    assert(inbox_waiting() == 0);
    segs = atomic_load(&pion_test_slab_segs) - segs;
    if (late) {
        /* A batch goes back on its page before a page is adopted, in one
         * piece: only the last one can have a slot of the second page. */
        assert(inbox_page(mine[0]) == inbox_page(g_inbox_objs[0]));
        assert(segs <= (size_t)g_inbox_n / 32u + 1u);
    } else {
        assert(segs == 0);
    }
    for (int i = 0; i < n; i++) pion_rc_dec(mine[i]);
    free(mine);
    pion_rt_trim();
    assert(inbox_waiting() == 0);
    assert(pion_test_slab_vm_page_count() <= base);
    printf("[PASS] mt_inbox_orphans (sent %s the exit)\n", late ? "after" : "before");
}

/* A trim puts the slots of one page back on it in one piece, however many
 * batches they came in. */
static void test_mt_inbox_runs(void) {
    pion_rt_trim();
    inbox_begin(inbox_filler);
    inbox_step(2);
    pion_scope_end(g_inbox_scope);
    pion_rt_trim(); /* nothing of the class is cached here or in an inbox */
    for (int i = 0; i < 64; i++) pion_rc_dec(g_inbox_objs[i]);
    size_t segs = atomic_load(&pion_test_slab_segs);
    pion_rt_trim();
    assert(atomic_load(&pion_test_slab_segs) - segs == 1);
    for (int i = 64; i < g_inbox_n; i++) pion_rc_dec(g_inbox_objs[i]);
    printf("[PASS] mt_inbox_runs\n");
}

static void inbox_parked(void *arg) {
    (void)arg;
    inbox_fill();
    inbox_step(1);
    rt_test_wait_ge(&g_inbox_step, 2);
    if (atomic_load(&g_inbox_step) == 2) {
        /* The first block on that page again took everything that was sent:
         * all but its batch stays in the inbox. */
        void *o[INBOX_MAX];
        int n = 0;
        do {
            assert(n < INBOX_MAX);
            o[n] = pion_alloc_uninit(232u, PION_TAG_STRUCT, NULL);
        } while (inbox_page(o[n++]) != inbox_page(g_inbox_objs[0]));
        while (n) pion_rc_dec(o[--n]);
        pion_rt_trim_thread();
        inbox_step(3);
    }
    rt_test_wait_ge(&g_inbox_step, 4);
}

/* A trim unmaps a page whose last slots wait in the inbox of a thread that
 * does nothing, whether it has looked there or not. */
static void test_mt_inbox_trim(int looked) {
    pion_rt_trim();
    inbox_begin(inbox_parked);
    int64_t st[14] = {0};
    pion_rt_allocator_stats(st, 14);
    assert(st[13] == 0); /* no trim waits for a thread that began after it */
    size_t pages = pion_test_slab_vm_page_count();
    for (int i = 0; i < g_inbox_n - 1; i++) pion_rc_dec(g_inbox_objs[i]);
    if (looked) {
        inbox_step(2);
        rt_test_wait_ge(&g_inbox_step, 3);
    }
    assert(inbox_waiting() == 1);
    assert(pion_test_slab_vm_page_count() == pages);
    pion_rt_trim();
    assert(inbox_waiting() == 0);
    /* A thread that looked put its own lists back as well: with the page of
     * the slots that wait goes the one of the small slot (inbox_first). */
    assert(pion_test_slab_vm_page_count() == pages - 1 - (size_t)looked);
    inbox_step(4);
    pion_scope_end(g_inbox_scope);
    pion_rc_dec(g_inbox_objs[g_inbox_n - 1]);
    printf("[PASS] mt_inbox_trim (%s)\n", looked ? "a list it took" : "a list it did not take");
}

/* One batch with the slots of two threads: each gets its own. */
static void test_mt_inbox_split(void) {
    pion_rt_trim();
    inbox_begin(inbox_filler);
    void *o[INBOX_MAX];
    for (int i = 0; i < 16; i++) o[i] = inbox_new();
    for (int i = 0; i < 16; i++) {
        pion_rc_dec(g_inbox_objs[i]);
        pion_rc_dec(o[i]); /* the last one is this thread's own */
    }
    assert(inbox_waiting() == 2);
    /* What the first refill left comes first, then the slots freed above. */
    int n = 16, back = 0;
    while (back < 16) {
        assert(n < INBOX_MAX);
        o[n] = inbox_new();
        assert(inbox_page(o[n]) != inbox_page(g_inbox_objs[0]));
        for (int k = 0; k < 16; k++) back += o[n] == o[k];
        n++;
    }
    assert(inbox_waiting() == 1);
    inbox_step(2);
    pion_scope_end(g_inbox_scope);
    for (int i = 16; i < n; i++) pion_rc_dec(o[i]);
    for (int i = 16; i < g_inbox_n; i++) pion_rc_dec(g_inbox_objs[i]);
    printf("[PASS] mt_inbox_split\n");
}

static void inbox_owner_exits(void) {
    pion_test_slab_send_hook = NULL;
    inbox_step(2);
    pion_scope_end(g_inbox_scope);
}

static void inbox_heir(void *arg) {
    (void)arg;
    size_t locks = inbox_first();
    void *o[32];
    for (int i = 0; i < 32; i++) o[i] = inbox_new();
    assert(atomic_load(&pion_test_slab_locks) == locks);
    for (int i = 0; i < 32; i++) {
        int found = 0;
        for (int k = 0; k < 32; k++) found += o[i] == g_inbox_objs[k];
        for (int k = 0; k < i; k++) assert(o[i] != o[k]);
        assert(found == 1);
    }
    for (int i = 0; i < 32; i++) pion_rc_dec(o[i]);
    inbox_step(1);
}

/* A thread exits between the moment another one reads that it owns a page and
 * the moment that one sends it the slots: the next thread, or a trim, finds
 * them. */
static void test_mt_inbox_owner_gone(int heir) {
    pion_rt_trim();
    size_t base = pion_test_slab_vm_page_count();
    inbox_begin(inbox_filler);
    pion_test_slab_send_hook = inbox_owner_exits;
    for (int i = 0; i < 32; i++) pion_rc_dec(g_inbox_objs[i]);
    assert(!pion_test_slab_send_hook);
    assert(inbox_waiting() == 1);
    if (heir) {
        inbox_begin(inbox_heir);
        pion_scope_end(g_inbox_scope);
    }
    for (int i = 32; i < g_inbox_n; i++) pion_rc_dec(g_inbox_objs[i]);
    pion_rt_trim();
    assert(inbox_waiting() == 0);
    assert(pion_test_slab_vm_page_count() <= base);
    printf("[PASS] mt_inbox_owner_gone (%s)\n", heir ? "the next thread" : "a trim");
}

enum { INBOX_ROUNDS = 40, INBOX_WARM = 8 };

/* Frees what the other thread gave, and gives it as many new blocks. */
static void inbox_round(int me) {
    static const uint32_t payload[3] = {8u, 40u, 232u};
    static void *given[2][INBOX_MAX];
    for (int i = 0; i < INBOX_MAX; i++) {
        if (given[!me][i]) pion_rc_dec(given[!me][i]);
        given[!me][i] = NULL;
    }
    for (int i = 0; g_inbox_n && i < INBOX_MAX; i++) {
        given[me][i] = pion_alloc_uninit(payload[i % 3], PION_TAG_STRUCT, NULL);
        pion_rc_freeze(given[me][i]);
    }
}

static void inbox_peer(void *arg) {
    (void)arg;
    inbox_step(1);
    for (int r = 1; r <= INBOX_ROUNDS; r++) {
        rt_test_wait_ge(&g_inbox_step, 2 * r);
        inbox_round(1);
        inbox_step(2 * r + 1);
    }
}

/* Two threads that go on freeing each other's blocks take no lock and map no
 * page. */
static void test_mt_inbox_steady(void) {
    pion_rt_trim();
    g_inbox_n = 1;
    inbox_begin(inbox_peer);
    size_t locks = 0, pages = 0;
    for (int r = 1; r <= INBOX_ROUNDS; r++) {
        if (r == INBOX_WARM) {
            pages = pion_test_slab_vm_page_count();
            locks = atomic_load(&pion_test_slab_locks);
        }
        if (r == INBOX_ROUNDS) {
            assert(atomic_load(&pion_test_slab_locks) == locks);
            assert(pion_test_slab_vm_page_count() == pages);
            g_inbox_n = 0; /* the last round only frees */
        }
        inbox_round(0);
        inbox_step(2 * r);
        rt_test_wait_ge(&g_inbox_step, 2 * r + 1);
    }
    pion_scope_end(g_inbox_scope);
    printf("[PASS] mt_inbox_steady\n");
}
#endif

static void test_slab_trim_thread(void) {
#ifdef PION_TEST_SCOPE_REAP_HOOK
    int64_t st[2] = {0};
    pion_rt_allocator_stats(st, 2);
    if (st[1] == 65536) {
        trim_thread_coalesce(300, 1);
        trim_thread_coalesce(400000, 0);
        trim_thread_coalesce(400000, 1);
        test_mt_trim_thread_idle();
        test_mt_inbox_steady();
        test_mt_inbox_split();
        test_mt_inbox_runs();
        for (int i = 0; i < 2; i++) {
            test_mt_inbox_orphans(i);
            test_mt_inbox_trim(i);
            test_mt_inbox_owner_gone(i);
        }
        return;
    }
    printf("[SKIP] slab_trim_thread (no VM slab pages)\n");
#else
    HOOK_ONLY("slab_trim_thread");
#endif
}

typedef struct {
    void *batch;
    uint64_t tag;
    uint32_t sz[4];
} AdvMsg;

typedef struct {
    void *ch;
    void *hold_ch;
    void *go_ch;
    atomic_int stop;
    atomic_int trims;
    atomic_int consumed;
    _Atomic(uint64_t) next_id;
} AdvTrimCtx;

static AdvTrimCtx g_adv_trim;
static const uint32_t g_adv_trim_sizes[8] = {16u, 48u, 112u, 240u, 496u, 960u, 1504u, 2000u};

static void adv_trim_lead_trimmer(void *arg) {
    (void)arg;
    /* Wait until all 4 workers hold live objects before running the required trim. */
    int64_t v = 0;
    for (int i = 0; i < 4; i++) assert(pion_chan_recv(g_adv_trim.hold_ch, &v) == 1);
    pion_rt_trim();
    atomic_fetch_add_explicit(&g_adv_trim.trims, 1, memory_order_relaxed);
    for (int i = 0; i < 4; i++) assert(pion_chan_send(g_adv_trim.go_ch, 1) == 1);
    while (!atomic_load_explicit(&g_adv_trim.stop, memory_order_acquire)) {
        pion_rt_trim();
        atomic_fetch_add_explicit(&g_adv_trim.trims, 1, memory_order_relaxed);
    }
}

static void adv_trim_trimmer(void *arg) {
    (void)arg;
    while (!atomic_load_explicit(&g_adv_trim.stop, memory_order_acquire)) {
        pion_rt_trim();
        atomic_fetch_add_explicit(&g_adv_trim.trims, 1, memory_order_relaxed);
    }
}

static void adv_trim_consumer(void *arg) {
    (void)arg;
    int64_t val = 0;
    while (pion_chan_recv(g_adv_trim.ch, &val) == 1 && val != 0) {
        AdvMsg *msg = (AdvMsg *)(uintptr_t)val;
        PionArray *rx = (PionArray *)msg->batch;
        assert(pion_arr_len(rx) == 4);
        for (int64_t i = 0; i < 4; i++) {
            uint64_t *p = (uint64_t *)(uintptr_t)rx->data[i];
            assert(p[0] == ((msg->tag << 16) | (uint64_t)i));
            assert(p[1] == ((uint64_t)msg->sz[i] ^ 0xA5A55A5AULL));
        }
        pion_rc_dec(msg->batch);
        free(msg);
        atomic_fetch_add_explicit(&g_adv_trim.consumed, 1, memory_order_relaxed);
    }
}

static void adv_trim_run_rounds(int rounds, int handshake) {
    for (int r = 0; r < rounds; r++) {
        uint64_t tag = atomic_fetch_add_explicit(&g_adv_trim.next_id, 1u, memory_order_relaxed);
        enum { K = 40 };
        void *objs[K];
        uint32_t szs[K];
        for (int i = 0; i < K; i++) {
            uint32_t sz = g_adv_trim_sizes[(r + i) & 7];
            uint64_t *p = (uint64_t *)pion_alloc_uninit(sz, PION_TAG_STRUCT, NULL);
            p[0] = (tag << 16) | (uint64_t)i;
            p[1] = (uint64_t)sz ^ 0xA5A55A5AULL;
            objs[i] = p;
            szs[i] = sz;
        }
        if (handshake && r == 0) {
            int64_t v = 0;
            assert(pion_chan_send(g_adv_trim.hold_ch, 1) == 1);
            assert(pion_chan_recv(g_adv_trim.go_ch, &v) == 1);
        }
        /* Free most locally, leave a few to trigger partial/advised pages, send 4 to consumers. */
        void *batch = pion_arr_new(4, 1);
        AdvMsg *msg = (AdvMsg *)malloc(sizeof(AdvMsg));
        assert(msg != NULL);
        msg->batch = batch;
        msg->tag = tag;
        for (int i = 0; i < K; i++) {
            uint64_t *p = (uint64_t *)objs[i];
            assert(p[0] == ((tag << 16) | (uint64_t)i));
            assert(p[1] == ((uint64_t)szs[i] ^ 0xA5A55A5AULL));
            if (i < 4) {
                msg->sz[i] = szs[i];
                pion_arr_push_owned(batch, (int64_t)(uintptr_t)p);
            } else if ((i & 3) != 0) {
                pion_rc_dec(p);
                objs[i] = NULL;
            }
        }
        pion_rc_freeze(batch);
        assert(pion_chan_send(g_adv_trim.ch, (int64_t)(uintptr_t)msg) == 1);
        /* Allocate again from potentially advised/reclaim pages, then free all held. */
        void *refill[8];
        for (int i = 0; i < 8; i++) {
            uint64_t *p = (uint64_t *)pion_alloc_uninit(g_adv_trim_sizes[i], PION_TAG_STRUCT, NULL);
            p[0] = 0xBEEF0000ULL | (uint64_t)i;
            refill[i] = p;
        }
        for (int i = 0; i < 8; i++) {
            assert(((uint64_t *)refill[i])[0] == (0xBEEF0000ULL | (uint64_t)i));
            pion_rc_dec(refill[i]);
        }
        for (int i = 4; i < K; i++) {
            if (objs[i]) {
                uint64_t *p = (uint64_t *)objs[i];
                assert(p[0] == ((tag << 16) | (uint64_t)i));
                pion_rc_dec(p);
            }
        }
    }
}

static void adv_trim_worker(void *arg) { (void)arg; adv_trim_run_rounds(40, 1); }
static void adv_trim_short(void *arg) { (void)arg; adv_trim_run_rounds(3, 0); }

static void test_mt_slab_trim_adversarial_stress(void) {
    pion_rt_trim();
#ifdef PION_TEST_SCOPE_REAP_HOOK
    size_t pages0 = pion_test_slab_vm_page_count();
#endif
    void *ch = pion_chan_new(128, 0);
    void *hold_ch = pion_chan_new(8, 0);
    void *go_ch = pion_chan_new(8, 0);
    g_adv_trim.ch = ch;
    g_adv_trim.hold_ch = hold_ch;
    g_adv_trim.go_ch = go_ch;
    atomic_store(&g_adv_trim.stop, 0);
    atomic_store(&g_adv_trim.trims, 0);
    atomic_store(&g_adv_trim.consumed, 0);
    atomic_store(&g_adv_trim.next_id, 1u);

    void *csc = pion_scope_begin();
    for (int c = 0; c < 2; c++) pion_scope_spawn(csc, adv_trim_consumer, NULL);

    void *tsc = pion_scope_begin();
    pion_scope_spawn(tsc, adv_trim_lead_trimmer, NULL);
    pion_scope_spawn(tsc, adv_trim_trimmer, NULL);

    void *wsc = pion_scope_begin();
    for (int w = 0; w < 4; w++) pion_scope_spawn(wsc, adv_trim_worker, NULL);

    for (int wave = 0; wave < 12; wave++) {
        void *ssc = pion_scope_begin();
        for (int w = 0; w < 4; w++) pion_scope_spawn(ssc, adv_trim_short, NULL);
        pion_scope_end(ssc);
    }

    pion_scope_end(wsc);
    for (int c = 0; c < 2; c++) assert(pion_chan_send(ch, 0) == 1);
    pion_scope_end(csc);
    atomic_store_explicit(&g_adv_trim.stop, 1, memory_order_release);
    pion_scope_end(tsc);

    assert(atomic_load(&g_adv_trim.trims) >= 1);
    assert(atomic_load(&g_adv_trim.consumed) == 4 * 40 + 12 * 4 * 3);
    pion_rc_dec(go_ch);
    pion_rc_dec(hold_ch);
    pion_rc_dec(ch);
    pion_rt_trim();
    int64_t st[13] = {0};
    pion_rt_allocator_stats(st, 13);
    assert(st[12] == 0);
#ifdef PION_TEST_SCOPE_REAP_HOOK
    size_t pages_end = pion_test_slab_vm_page_count();
    assert(pages_end <= pages0 + 1u);
#endif
    HOOK_ONLY("mt_slab_trim_adversarial_stress: mapped page count");
    printf("[PASS] mt_slab_trim_adversarial_stress (%d trims, %d batches vs 4 prod + 2 cons + 48 short-lived)\n",
           atomic_load(&g_adv_trim.trims), atomic_load(&g_adv_trim.consumed));
}

static void test_budget_counters_stub(void) {
    /* Non-profiling libpionrt.a ships pion_budget_stub.c: returns 0 and
     * zero-fills out[0..count-1] without touching hot paths. */
    assert(pion_rt_budget_counters(NULL, 8) == 0);
    const int64_t sentinel = (int64_t)0x55AA33CC11EE7799LL;
    int64_t buf[8];
    for (int i = 0; i < 8; i++) buf[i] = sentinel;
    assert(pion_rt_budget_counters(buf, 0) == 0);
    assert(pion_rt_budget_counters(buf, -1) == 0);
    for (int i = 0; i < 8; i++) assert(buf[i] == sentinel);
    assert(pion_rt_budget_counters(buf, 3) == 0);
    for (int i = 0; i < 3; i++) assert(buf[i] == 0);
    for (int i = 3; i < 8; i++) assert(buf[i] == sentinel);
    for (int i = 0; i < 8; i++) buf[i] = sentinel;
    assert(pion_rt_budget_counters(buf, 8) == 0);
    for (int i = 0; i < 8; i++) assert(buf[i] == 0);
}

static void test_mt_trim_unlocked_syscalls_stress(void) {
    atomic_store(&g_trim_ul.stop, 0);
    atomic_store(&g_trim_ul.ready, 0);
    atomic_store(&g_trim_ul.trims, 0);
#ifdef PION_TEST_SCOPE_REAP_HOOK
    atomic_store(&g_trim_ul_nwatch, 0);
    for (int k = 0; k < TRIM_UL_WATCH; k++) atomic_store(&g_trim_ul_watch[k], 0);
    pion_test_vm_release_hook = trim_ul_release_hook;
#endif
    void *trim_sc = pion_scope_begin();
    pion_scope_spawn(trim_sc, trim_ul_trimmer, NULL);
    void *pin_sc = pion_scope_begin();
    for (int w = 0; w < TRIM_UL_PINNERS; w++) pion_scope_spawn(pin_sc, trim_ul_pinner, NULL);
    for (int r = 0; r < 16; r++) {
        void *sc = pion_scope_begin();
        for (int w = 0; w < 3; w++) pion_scope_spawn(sc, trim_ul_short, NULL);
        pion_scope_end(sc);
    }
    pion_scope_end(pin_sc);
    atomic_store_explicit(&g_trim_ul.stop, 1, memory_order_release);
    pion_scope_end(trim_sc);
#ifdef PION_TEST_SCOPE_REAP_HOOK
    pion_test_vm_release_hook = NULL;
#endif
    pion_rt_trim();
    int64_t st[13] = {0};
    pion_rt_allocator_stats(st, 13);
    assert(st[12] == 0); /* the last trim drained the large-block cache */
    HOOK_ONLY("mt_trim_unlocked_syscalls_stress: every full page is handed back");
    printf("[PASS] mt_trim_unlocked_syscalls_stress (%d trims vs %d pinners + 48 exiting threads)\n",
           atomic_load(&g_trim_ul.trims), TRIM_UL_PINNERS);
}

/* A retired 1 KiB-class page whose live slots all sit inside granule 0: trim
 * hides every free slot (no visible free slot left on the page). After the
 * hidden slots are handed out again and a few freed, the next trim must count
 * only those few, never unmap the page under its live objects. */
static void test_slab_subpage_all_hidden(uint32_t gran) {
    enum { CAP = 63, N = 4 * CAP };
    const uint32_t payload = 1024u - (uint32_t)sizeof(PionHeader);
    const uintptr_t first = 32u + 15u * 64u; /* sizeof(PionSlabPage) + cls * 64 */
    void *objs[N];
    pion_rt_trim();
    int64_t st0[7] = {0};
    pion_rt_allocator_stats(st0, 7);
    for (int i = 0; i < N; i++) {
        objs[i] = pion_alloc_uninit(payload, PION_TAG_STRUCT, NULL);
        subpage_fill(objs[i], payload, 0x5100u + (uint64_t)i);
    }
    /* A page whose 63 slots are all ours is fully issued (retired). */
    uintptr_t page = 0;
    for (int i = 0; i < N && !page; i++) {
        uintptr_t pg = (uintptr_t)objs[i] & ~(uintptr_t)65535u;
        int n = 0;
        for (int j = 0; j < N; j++) n += ((uintptr_t)objs[j] & ~(uintptr_t)65535u) == pg;
        if (n == CAP) page = pg;
    }
    assert(page);
    int kept = 0;
    for (int i = 0; i < N; i++) {
        uintptr_t lo = (uintptr_t)objs[i] - sizeof(PionHeader) - page;
        if (((uintptr_t)objs[i] & ~(uintptr_t)65535u) == page && lo + 1024u <= gran) {
            kept++;
            continue;
        }
        pion_rc_dec(objs[i]);
        objs[i] = NULL;
    }
    assert(kept == (int)((gran - first) / 1024u));
    pion_rt_trim();
    int64_t st1[7] = {0};
    pion_rt_allocator_stats(st1, 7);
    assert(st1[0] >= 1);
#ifdef PION_TEST_SCOPE_REAP_HOOK
    assert(pion_test_slab_advised_granules() == 65536u / gran - 1u);
#endif
    /* Every hidden slot comes back from this page before a new one is mapped. */
    void *again[CAP];
    int hidden = CAP - kept;
    for (int i = 0; i < hidden; i++) {
        again[i] = pion_alloc_uninit(payload, PION_TAG_STRUCT, NULL);
        assert(((uintptr_t)again[i] & ~(uintptr_t)65535u) == page);
        subpage_fill(again[i], payload, 0x5200u + (uint64_t)i);
    }
    /* Free as many as stay pinned: a stale free_seen (hidden) plus these would
     * add up to the capacity. */
    for (int i = hidden - kept; i < hidden; i++) {
        pion_rc_dec(again[i]);
    }
    pion_rt_trim();
    int64_t st2[7] = {0};
    pion_rt_allocator_stats(st2, 7);
    assert(st2[0] == st1[0]);
    for (int i = 0; i < N; i++) {
        if (objs[i]) subpage_check(objs[i], payload, 0x5100u + (uint64_t)i);
    }
    for (int i = 0; i < hidden - kept; i++) {
        subpage_check(again[i], payload, 0x5200u + (uint64_t)i);
        pion_rc_dec(again[i]);
    }
    for (int i = 0; i < N; i++) {
        if (objs[i]) pion_rc_dec(objs[i]);
    }
    pion_rt_trim();
    int64_t st3[7] = {0};
    pion_rt_allocator_stats(st3, 7);
    assert(st3[0] <= st0[0]);
    HOOK_ONLY("slab_subpage_all_hidden: advised granule count");
    printf("[PASS] slab_subpage_all_hidden (granule=%u kept=%d refilled=%d mapped %" PRId64 "->%" PRId64 "->%" PRId64 ")\n",
           gran, kept, hidden, st1[0], st2[0], st3[0]);
}

/* Retire two pages in allocation order. The older, sparse page would
 * come first with a plain head insertion. Leave no visible slots on either
 * page so the next allocation has to wake an advised page. */
static void test_slab_advised_order(void) {
    enum { CAP = 63, N = 2 * CAP };
    void *objs[N];
    const uint32_t payload = 1024u - (uint32_t)sizeof(PionHeader);
    pion_rt_trim();
    for (int i = 0; i < N; ++i)
        objs[i] = pion_alloc_uninit(payload, PION_TAG_STRUCT, NULL);
    uintptr_t sparse = (uintptr_t)objs[0] & ~(uintptr_t)65535u;
    uintptr_t dense = (uintptr_t)objs[CAP] & ~(uintptr_t)65535u;
    assert(sparse != dense);
    for (int i = 0; i < N; ++i) {
        uintptr_t page = (uintptr_t)objs[i] & ~(uintptr_t)65535u;
        assert(page == (i < CAP ? sparse : dense));
        if ((uintptr_t)objs[i] + payload > page + (i < CAP ? 4096u : 61440u)) {
            pion_rc_dec(objs[i]);
            objs[i] = NULL;
        }
    }
    pion_rt_trim();
    int64_t st[8];
    pion_rt_allocator_stats(st, 8);
    assert(st[7] == (15 + 1) * 4096);
    void *first = pion_alloc_uninit(payload, PION_TAG_STRUCT, NULL);
    assert(((uintptr_t)first & ~(uintptr_t)65535u) == dense);
    pion_rt_allocator_stats(st, 8);
    assert(st[7] == 15 * 4096);
    pion_rc_dec(first);
    for (int i = 0; i < N; ++i)
        if (objs[i]) pion_rc_dec(objs[i]);
    pion_rt_trim();
    puts("[PASS] slab_advised_order (1 before 15 granules)");
}

/* A later trim adds a granule that became free to an advised page: pin one
 * 1 KiB slot inside granule 0 and one inside granule 2, trim, free the granule
 * 2 pin, trim again; then the last pins go and the page is unmapped. */
static void test_slab_subpage_incremental(uint32_t gran) {
    enum { CAP = 63, N = 4 * CAP };
    const uint32_t payload = 1024u - (uint32_t)sizeof(PionHeader);
    void *objs[N];
    pion_rt_trim();
    int64_t st0[7] = {0};
    pion_rt_allocator_stats(st0, 7);
    for (int i = 0; i < N; i++) {
        objs[i] = pion_alloc_uninit(payload, PION_TAG_STRUCT, NULL);
        subpage_fill(objs[i], payload, 0x5300u + (uint64_t)i);
    }
    uintptr_t page = 0;
    for (int i = 0; i < N && !page; i++) {
        uintptr_t pg = (uintptr_t)objs[i] & ~(uintptr_t)65535u;
        int n = 0;
        for (int j = 0; j < N; j++) n += ((uintptr_t)objs[j] & ~(uintptr_t)65535u) == pg;
        if (n == CAP) page = pg;
    }
    assert(page);
    int g2 = -1;
    for (int i = 0; i < N; i++) {
        uintptr_t lo = (uintptr_t)objs[i] - sizeof(PionHeader) - page;
        if (((uintptr_t)objs[i] & ~(uintptr_t)65535u) == page) {
            if (lo + 1024u <= gran) continue;
            if (g2 < 0 && lo >= 2u * gran && lo + 1024u <= 3u * gran) {
                g2 = i;
                continue;
            }
        }
        pion_rc_dec(objs[i]);
        objs[i] = NULL;
    }
    assert(g2 >= 0);
    pion_rt_trim();
    size_t adv1 = 0, adv2 = 0;
#ifdef PION_TEST_SCOPE_REAP_HOOK
    adv1 = pion_test_slab_advised_granules();
    assert(adv1 == 65536u / gran - 2u);
#endif
    pion_rc_dec(objs[g2]);
    objs[g2] = NULL;
    pion_rt_trim();
#ifdef PION_TEST_SCOPE_REAP_HOOK
    adv2 = pion_test_slab_advised_granules();
    assert(adv2 == adv1 + 1u);
#endif
    int64_t st1[7] = {0};
    pion_rt_allocator_stats(st1, 7);
    assert(st1[0] >= 1);
    for (int i = 0; i < N; i++) {
        if (!objs[i]) continue;
        subpage_check(objs[i], payload, 0x5300u + (uint64_t)i);
        pion_rc_dec(objs[i]);
    }
    pion_rt_trim();
    int64_t st2[7] = {0};
    pion_rt_allocator_stats(st2, 7);
    assert(st2[0] <= st0[0]);
    HOOK_ONLY("slab_subpage_incremental: advised granule count");
    printf("[PASS] slab_subpage_incremental (granule=%u advised %zu->%zu mapped %" PRId64 "->%" PRId64 ")\n",
           gran, adv1, adv2, st1[0], st2[0]);
}

static void slab_sample_dummy_drop(void *p) { (void)p; }

static void test_allocator_slab_sample(void) {
    const int64_t anchor = (int64_t)(uintptr_t)&pion_rt_allocator_slab_sample;
    const int64_t sentinel = (int64_t)0x55AA33CC11EE7799LL;
    int64_t buf[2 + 4 * 4];
    assert(pion_rt_allocator_slab_sample(0, 1, 4, NULL) == 0);

    int vm = pion_rt_allocator_slab_classes(NULL, 0) == 18;
    int bad_cls[] = { -1, 18, 99, INT32_MIN, 0, 0, 0 };
    int bad_str[] = {  1,  1,  1,  1,        0, -1, INT32_MIN };
    int bad_max[] = {  4,  4,  4,  4,        4,  4,  0 };
    for (size_t i = 0; i < sizeof(bad_cls) / sizeof(bad_cls[0]); ++i) {
        buf[0] = 0;
        buf[1] = 0;
        buf[2] = sentinel;
        assert(pion_rt_allocator_slab_sample(bad_cls[i], bad_str[i], bad_max[i], buf) == 0);
        assert(buf[0] == anchor && buf[1] >= 2 && buf[2] == sentinel);
    }
    buf[0] = 0;
    buf[1] = 0;
    buf[2] = sentinel;
    assert(pion_rt_allocator_slab_sample(0, 1, 0, buf) == 0);
    assert(buf[0] == anchor && buf[1] >= 2 && buf[2] == sentinel);
    if (!vm) {
        printf("[PASS] allocator_slab_sample (non-slab zero path)\n");
        return;
    }

    pion_rt_trim();
    const int cls = 4; /* 64 B slots */
    const uint32_t payload = 64u - (uint32_t)sizeof(PionHeader);
    enum { N = 1600 };
    void *objs[N];
    for (int i = 0; i < N; ++i) {
        uint64_t *p = (uint64_t *)pion_alloc_uninit(payload, PION_TAG_STRUCT, slab_sample_dummy_drop);
        p[0] = 0xCAFE0000ULL + (uint64_t)i;
        objs[i] = p;
    }
    int64_t cls_rows[18 * 5];
    assert(pion_rt_allocator_slab_classes(cls_rows, 18) == 18);
    int64_t mapped_before = cls_rows[cls * 5 + 1];
    assert(mapped_before >= 2);

    /* Large stride (INT32_MAX): safe with zero overflow; cross-page phase yields 1 slot. */
    int64_t *big_stride = (int64_t *)calloc(2 + 64 * 4, sizeof(int64_t));
    assert(big_stride != NULL);
    int32_t ns_stride = pion_rt_allocator_slab_sample(cls, INT32_MAX, 64, big_stride);
    assert(ns_stride == 1);
    assert(big_stride[0] == anchor && big_stride[1] >= 2);
    free(big_stride);

    /* Full sample verifies raw header fields (tag, flags, drop_fn, payload0). */
    const int cap = 4096;
    int64_t *sample = (int64_t *)calloc((size_t)(2 + cap * 4), sizeof(int64_t));
    assert(sample != NULL);
    int64_t adv_init = cls_rows[cls * 5 + 2];
    int32_t ns = pion_rt_allocator_slab_sample(cls, 1, cap, sample);
    assert(ns >= N);
    assert(sample[0] == anchor && sample[1] >= 2);
    int matched = 0;
    for (int32_t i = 0; i < ns; ++i) {
        int64_t *row = sample + 2 + (size_t)i * 4;
        uint32_t tid = (uint32_t)((uint64_t)row[0] & 0xFFFFFFFFu);
        uint32_t lrc = (uint32_t)(((uint64_t)row[0] >> 32) & 0xFFFFFFFFu);
        uint32_t src = (uint32_t)((uint64_t)row[1] & 0xFFFFFFFFu);
        uint16_t tag = (uint16_t)(((uint64_t)row[1] >> 32) & 0xFFFFu);
        uint16_t flg = (uint16_t)(((uint64_t)row[1] >> 48) & 0xFFFFu);
        uint64_t dfn = (uint64_t)row[2];
        uint64_t p0  = (uint64_t)row[3];
        if (tag == PION_TAG_STRUCT &&
            (flg & PION_FLAG_SLAB) &&
            ((flg >> PION_FLAG_SLAB_CLS_SHIFT) & PION_FLAG_SLAB_CLS_MASK) == (uint16_t)cls &&
            dfn == (uint64_t)(uintptr_t)&slab_sample_dummy_drop &&
            p0 >= 0xCAFE0000ULL && p0 < 0xCAFE0000ULL + (uint64_t)N) {
            assert(tid > 0 && tid < (uint32_t)sample[1]);
            assert(lrc == 1u && src == 0u);
            ++matched;
        }
    }
    assert(matched == N);

    /* Cross-page stride (> 64 B page capacity ~1020 slots): phase carries across pages. */
    const int32_t xstride = 1100;
    int64_t *xbuf = (int64_t *)calloc(2 + 16 * 4, sizeof(int64_t));
    assert(xbuf != NULL);
    int32_t ns_x = pion_rt_allocator_slab_sample(cls, xstride, 16, xbuf);
    if (adv_init == 0 && ns < cap) {
        int32_t exp_x = (ns + xstride - 1) / xstride;
        assert(exp_x >= 2 && ns_x == exp_x);
        for (int32_t k = 0; k < ns_x; ++k) {
            assert(memcmp(xbuf + 2 + (size_t)k * 4, sample + 2 + (size_t)k * (size_t)xstride * 4, 32) == 0);
        }
    } else {
        assert(ns_x >= 1 && memcmp(xbuf + 2, sample + 2, 32) == 0);
    }
    free(xbuf);

    /* Frozen object and ST deferred-immortal header (local_rc == 0x40000000u) are returned raw. */
    uint64_t *fz = (uint64_t *)pion_alloc_uninit(payload, PION_TAG_STRUCT, slab_sample_dummy_drop);
    fz[0] = 0xBEEF0001ULL;
    pion_rc_freeze(fz);
    uint64_t *imm = (uint64_t *)pion_alloc_uninit(payload, PION_TAG_STRUCT, slab_sample_dummy_drop);
    imm[0] = 0xBEEF0002ULL;
    PionHeader *imm_hdr = TEST_HDR(imm);
    uint32_t orig_lrc = imm_hdr->local_rc;
    uint16_t orig_flg = imm_hdr->flags;
    imm_hdr->local_rc = 0x40000000u;
    imm_hdr->flags = (uint16_t)(orig_flg | PION_FLAG_DEFERRED_IMM);
    int32_t ns_sp = pion_rt_allocator_slab_sample(cls, 1, cap, sample);
    int saw_fz = 0, saw_imm = 0;
    for (int32_t i = 0; i < ns_sp; ++i) {
        int64_t *row = sample + 2 + (size_t)i * 4;
        uint32_t tid = (uint32_t)((uint64_t)row[0] & 0xFFFFFFFFu);
        uint32_t lrc = (uint32_t)(((uint64_t)row[0] >> 32) & 0xFFFFFFFFu);
        uint32_t src = (uint32_t)((uint64_t)row[1] & 0xFFFFFFFFu);
        uint16_t flg = (uint16_t)(((uint64_t)row[1] >> 48) & 0xFFFFu);
        uint64_t p0  = (uint64_t)row[3];
        if (p0 == 0xBEEF0001ULL && (flg & PION_FLAG_FROZEN) && tid == 0u && lrc == 0u && src >= 1u) {
            saw_fz = 1;
        }
        if (p0 == 0xBEEF0002ULL && (flg & PION_FLAG_DEFERRED_IMM) && tid > 0u && lrc == 0x40000000u && src == 0u) {
            saw_imm = 1;
        }
    }
    assert(saw_fz == 1 && saw_imm == 1);
    imm_hdr->local_rc = orig_lrc;
    imm_hdr->flags = orig_flg;
    pion_rc_dec(imm);
    pion_rc_dec(fz);
    free(sample);

    /* Free everything except slot 0 of the allocation burst so granules are advised;
     * sampling skips individual advised slots without faulting them back in,
     * while still sampling objs[0] pinned on a resident granule. */
    for (int i = 1; i < N; ++i) pion_rc_dec(objs[i]);
    pion_rt_trim();
    assert(pion_rt_allocator_slab_classes(cls_rows, 18) == 18);
    int64_t adv_before = cls_rows[cls * 5 + 2];
    assert(adv_before > 0);
    int64_t *after = (int64_t *)calloc((size_t)(2 + cap * 4), sizeof(int64_t));
    assert(after != NULL);
    int32_t ns_after = pion_rt_allocator_slab_sample(cls, 1, cap, after);
    assert(pion_rt_allocator_slab_classes(cls_rows, 18) == 18);
    assert(cls_rows[cls * 5 + 2] == adv_before);
    assert(ns_after < ns);
    int saw_obj0 = 0;
    for (int32_t i = 0; i < ns_after; ++i) {
        int64_t *row = after + 2 + (size_t)i * 4;
        uint32_t tid = (uint32_t)((uint64_t)row[0] & 0xFFFFFFFFu);
        uint32_t lrc = (uint32_t)(((uint64_t)row[0] >> 32) & 0xFFFFFFFFu);
        uint32_t src = (uint32_t)((uint64_t)row[1] & 0xFFFFFFFFu);
        uint16_t tag = (uint16_t)(((uint64_t)row[1] >> 32) & 0xFFFFu);
        uint16_t flg = (uint16_t)(((uint64_t)row[1] >> 48) & 0xFFFFu);
        uint64_t dfn = (uint64_t)row[2];
        uint64_t p0  = (uint64_t)row[3];
        if (tag == PION_TAG_STRUCT &&
            (flg & PION_FLAG_SLAB) &&
            ((flg >> PION_FLAG_SLAB_CLS_SHIFT) & PION_FLAG_SLAB_CLS_MASK) == (uint16_t)cls &&
            dfn == (uint64_t)(uintptr_t)&slab_sample_dummy_drop &&
            p0 == 0xCAFE0000ULL &&
            tid > 0u && tid < (uint32_t)after[1] && lrc == 1u && src == 0u) {
            saw_obj0 = 1;
        }
    }
    assert(saw_obj0 == 1);
    free(after);
    pion_rc_dec(objs[0]);
    pion_rt_trim();
    printf("[PASS] allocator_slab_sample (matched=%d/%d, ns=%d->%d, adv=%" PRId64 ", xstride=%d, obj0=1, fz=1, imm=1)\n",
           matched, N, ns, ns_after, adv_before, ns_x);
}

/* Bytes above the inline limit have a small wrapper and a separate raw
 * buffer. Check the latter via class counts, and tagged objects via flags. */
static void test_slab_mtu(void) {
    if (!pion_rt_allocator_slab_classes(NULL, 0)) return;
    const uint32_t sizes[] = {1150, 1200, 1536, 1537, 1600, 2000, 2048, 2049, 4096};
    int64_t st[13], rows[18 * 5];
    pion_rt_trim();
    for (size_t i = 0; i < sizeof(sizes) / sizeof(sizes[0]); ++i) {
        uint32_t n = sizes[i];
        void *b = pion_bytes_new(n);
        pion_rt_trim();
        pion_rt_allocator_stats(st, 13);
        assert(pion_rt_allocator_slab_classes(rows, 18) == 18);
        assert(rows[16 * 5] == 1536 && rows[17 * 5] == 2048);
        assert(rows[16 * 5 + 3] == (n <= 1536));
        assert(rows[17 * 5 + 3] == (n > 1536 && n <= 2048));
        assert(st[10] == (n > 2048 ? 4096 : 0));
        pion_rc_dec(b);

        /* Object class includes the header, unlike raw buffer size. */
        uint32_t payload = n == 1200 ? n : n - (uint32_t)sizeof(PionHeader);
        void *p = pion_alloc(payload, PION_TAG_STRUCT, NULL);
        uint16_t flags = ((PionHeader *)p - 1)->flags;
        if (n <= 2048) {
            assert((flags & PION_FLAG_SLAB) && !(flags & 512u));
            assert(((flags >> PION_FLAG_SLAB_CLS_SHIFT) & PION_FLAG_SLAB_CLS_MASK) ==
                   (n <= 1536 ? 16u : 17u));
        } else {
            assert(!(flags & PION_FLAG_SLAB) && (flags & 512u));
            assert(((flags >> 4) & 7u) == 0);
        }
        pion_rc_dec(p);
    }
    pion_rt_trim();
    void *batch[200];
    for (int i = 0; i < 200; ++i) batch[i] = pion_bytes_new(1200);
    pion_rt_allocator_stats(st, 13);
    assert(st[10] == 0 && st[4] == 0);
    assert(pion_rt_allocator_slab_classes(rows, 18) == 18 && rows[16 * 5 + 1] == 5);
    for (int i = 0; i < 200; ++i) pion_rc_dec(batch[i]);
    pion_rt_trim();
    pion_rt_allocator_stats(st, 13);
    assert(st[10] == 0 && st[4] == 0);
    assert(pion_rt_allocator_slab_classes(rows, 18) == 18 && rows[16 * 5 + 1] == 0);
    printf("[PASS] slab_mtu (200 buffers, 5 pages -> 0)\n");
}

static void mtu_release_worker(void *arg) {
    PionBytes **batch = *(PionBytes ***)arg;
    for (int i = 0; i < 128; ++i) pion_rc_dec(batch[i]);
}

static void test_slab_mtu_remote(void) {
    if (!pion_rt_allocator_slab_classes(NULL, 0)) return;
    PionBytes *batch[128];
    uintptr_t old[128];
    int64_t st[13], rows[18 * 5];
    pion_rt_trim();
    void *scope = pion_scope_begin();
    for (int i = 0; i < 128; ++i) {
        batch[i] = pion_bytes_new(1200);
        old[i] = (uintptr_t)batch[i]->data;
        pion_rc_freeze(batch[i]);
    }
    PionBytes ***env = pion_alloc(sizeof(*env), PION_TAG_STRUCT, NULL);
    *env = batch;
    pion_scope_spawn(scope, mtu_release_worker, env);
    pion_rc_dec(env);
    pion_scope_end(scope);

    /* No trim in between: the producer must pop the remote buffers before
     * growing its bump pages. A partially issued batch can still be local. */
    int reused = 0;
    for (int i = 0; i < 128; ++i) {
        batch[i] = pion_bytes_new(1200);
        for (int j = 0; j < 128; ++j)
            if ((uintptr_t)batch[i]->data == old[j]) ++reused;
    }
    pion_rt_allocator_stats(st, 13);
    assert(st[10] == 0 && reused >= 118);
    assert(pion_rt_allocator_slab_classes(rows, 18) == 18 && rows[16 * 5 + 1] == 4);
    for (int i = 0; i < 128; ++i) pion_rc_dec(batch[i]);
    pion_rt_trim();
    printf("[PASS] slab_mtu_remote (%d/128 buffers reused, 4 pages)\n", reused);
}

/* Columns of pion_rt_allocator_slab_classes() sum to pion_rt_allocator_stats()
 * slots 0, 7, 9, 8 (single-threaded: nothing allocates between the calls).
 * Returns the 64 B class row in row[5]. */
static void slab_live_check(int64_t st[10], int64_t row[5]) {
    int64_t cls[18 * 5], sum[5] = {0};
    pion_rt_allocator_stats(st, 10);
    assert(pion_rt_allocator_slab_classes(cls, 18) == 18);
    for (int c = 0; c < 18; c++) {
        int64_t *r = cls + c * 5;
        assert(r[0] > (c ? r[-5] : 0)); /* ascending class sizes */
        assert(r[1] >= 0 && r[2] >= 0 && r[3] >= 0 && r[4] == r[3] * r[0]);
        assert(r[2] <= r[1] * 65536);
        for (int k = 1; k < 5; k++) sum[k] += r[k];
    }
    assert(sum[1] == st[0] && sum[2] == st[7] && sum[3] == st[9] && sum[4] == st[8]);
    assert(cls[4 * 5] == 64);
    memcpy(row, cls + 4 * 5, sizeof(int64_t) * 5);
}

/* Live/advised slab stats: ABI bounds, the pre-trim upper bound, exact live
 * counts after a trim, and sparse pinned pages (live bytes far below mapped,
 * advised bytes > 0) told apart from live growth. Run first in a fresh
 * process (--slab-subpage) so the pre-trim path is reached. */
static void test_slab_live_stats(void) {
    const int64_t sentinel = (int64_t)0x55AA33CC11EE7799LL;
    int64_t buf[20];
    for (int i = 0; i < 20; i++) buf[i] = sentinel;
    pion_rt_allocator_stats(buf, 7);
    for (int i = 7; i < 20; i++) assert(buf[i] == sentinel);
    pion_rt_allocator_stats(buf, 10);
    for (int i = 10; i < 20; i++) assert(buf[i] == sentinel);
    int vm = buf[1] == 65536;
    for (int n = 8; n <= 12; n++) {
        if (n == 10 || n == 11) continue;
        for (int i = 0; i < 20; i++) buf[i] = sentinel;
        pion_rt_allocator_stats(buf, n);
        for (int i = 0; i < n; i++) assert(buf[i] != sentinel);
        for (int i = n; i < 20; i++) assert(buf[i] == sentinel);
        if (n == 12) assert(buf[10] == 0 && buf[11] == 0); /* slots past 10 are zeroed */
    }
    for (int i = 0; i < 20; i++) buf[i] = sentinel;
    pion_rt_allocator_stats(buf, 10);
    assert(pion_rt_allocator_slab_classes(NULL, 0) == (vm ? 18 : 0));
    assert(pion_rt_allocator_slab_classes(buf + 10, 0) == (vm ? 18 : 0));
    assert(pion_rt_allocator_slab_classes(NULL, 3) == 0);
    assert(pion_rt_allocator_slab_classes(buf + 10, -1) == 0);
    assert(pion_rt_allocator_slab_classes(buf + 10, INT32_MIN) == 0);
    for (int i = 10; i < 20; i++) assert(buf[i] == sentinel);
    int64_t three[16];
    for (int i = 0; i < 16; i++) three[i] = sentinel;
    assert(pion_rt_allocator_slab_classes(three, 3) == (vm ? 3 : 0));
    for (int i = 0; i < 15; i++) assert(vm ? three[i] != sentinel : three[i] == sentinel);
    assert(three[15] == sentinel);
    int64_t wide[21 * 5];
    for (int i = 0; i < 21 * 5; i++) wide[i] = sentinel;
    assert(pion_rt_allocator_slab_classes(wide, 20) == (vm ? 18 : 0));
    for (int i = 0; i < 21 * 5; i++) assert((vm && i < 18 * 5) ? wide[i] != sentinel : wide[i] == sentinel);
    if (!vm) {
        for (int i = 7; i < 10; i++) assert(buf[i] == 0);
        printf("[SKIP] slab_live_stats (no VM slab pages)\n");
        return;
    }
    assert(three[0] == 32 && three[5] == 40 && three[10] == 48);

    enum { N = 1000 };
    const uint32_t payload = 64u - (uint32_t)sizeof(PionHeader);
    void *objs[N];
    int64_t st[10], row[5], st0[10], row0[5];
    /* 1. Before the first trim: every issued slot counts (an upper bound). */
    int pre = buf[6] == 0;
    slab_live_check(st0, row0);
    for (int i = 0; i < N; i++) objs[i] = pion_alloc_uninit(payload, PION_TAG_STRUCT, NULL);
    slab_live_check(st, row);
    if (pre) {
        assert(row[3] >= row0[3] + N && st[9] >= st0[9] + N && st[8] >= st0[8] + 64 * N);
        for (int i = 0; i < N; i++) pion_rc_dec(objs[i]);
        slab_live_check(st, row);
        assert(row[3] >= row0[3] + N); /* frees are not seen until a trim */
        for (int i = 0; i < N; i++) objs[i] = pion_alloc_uninit(payload, PION_TAG_STRUCT, NULL);
    }
    /* 2. After a trim: exact for the calling thread's objects. */
    for (int i = 0; i < N; i++) pion_rc_dec(objs[i]);
    pion_rt_trim();
    slab_live_check(st0, row0);
    assert(st0[6] >= 1);
    for (int i = 0; i < N; i++) objs[i] = pion_alloc_uninit(payload, PION_TAG_STRUCT, NULL);
    pion_rt_trim();
    slab_live_check(st, row);
    assert(row[3] == row0[3] + N && row[4] == row0[4] + 64 * N);
    assert(st[9] >= N && st[8] >= 64 * N);
    for (int i = 0; i < N / 2; i++) pion_rc_dec(objs[i]);
    pion_rt_trim();
    slab_live_check(st, row);
    assert(row[3] == row0[3] + N / 2);
    for (int i = N / 2; i < N; i++) pion_rc_dec(objs[i]);
    pion_rt_trim();
    slab_live_check(st, row);
    assert(row[3] == row0[3] && row[4] == row0[4]);

    /* 3. Sparse pins: one 64 B object per page of 32 pages stays. */
    uint32_t pg = subpage_os_page();
    int sub = pg >= 4096u && pg <= 32768u && (pg & (pg - 1u)) == 0u;
    enum { PAGES = 32, CAP64 = (65536 - 32 - 4 * 64) / 64, M = PAGES * CAP64 + CAP64 };
    void **many = (void **)malloc(M * sizeof(void *));
    assert(many);
    for (int i = 0; i < M; i++) many[i] = pion_alloc_uninit(payload, PION_TAG_STRUCT, NULL);
    int pins = 0;
    uintptr_t last = 0;
    for (int i = 0; i < M; i++) {
        uintptr_t p = (uintptr_t)many[i] & ~(uintptr_t)65535u;
        if (p != last) {
            last = p;
            pins++;
            continue;
        }
        pion_rc_dec(many[i]);
        many[i] = NULL;
    }
    pion_rt_trim();
    slab_live_check(st, row);
    assert(row[3] == row0[3] + pins && row[4] == row0[4] + 64 * pins);
    assert(row[1] >= PAGES);
    int64_t mapped_bytes = row[1] * 65536;
    int64_t advised_bytes = row[2];
    assert(row[4] * 64 < mapped_bytes); /* sparse pins, not live growth */
    if (sub) {
        uint32_t gran = pg;
        /* All but granule 0 of nearly every retired pinned page goes back. */
        assert(row[2] >= (int64_t)(PAGES - 2) * (65536 - gran));
        assert(st[7] >= row[2] && st[7] % gran == 0);
#ifdef PION_TEST_SCOPE_REAP_HOOK
        assert(st[7] == (int64_t)pion_test_slab_advised_granules() * gran);
#endif
        assert(row[4] * 8 < mapped_bytes - row[2]);
    }
    for (int i = 0; i < M; i++) {
        if (many[i]) pion_rc_dec(many[i]);
    }
    free(many);
    pion_rt_trim();
    slab_live_check(st, row);
    assert(row[3] == row0[3] && row[2] == 0 && row[1] <= row0[1]);
    HOOK_ONLY("slab_live_stats: advised bytes against the page scan");
    printf("[PASS] slab_live_stats (pre-trim=%d pins=%d mapped=%" PRId64 " B advised=%" PRId64 " B live=%" PRId64 " B)\n",
           pre, pins, mapped_bytes, advised_bytes, (int64_t)64 * pins);
}

static void test_slab_subpage_reclaim(void) {
    pion_rt_trim();
    int64_t st0[7] = {0};
    pion_rt_allocator_stats(st0, 7);
    if (st0[1] != 65536) {
        printf("[SKIP] slab_subpage_reclaim (no VM slab pages)\n");
        return;
    }
    {
        uint32_t pg = subpage_os_page();
        if (pg >= 4096u && pg <= 32768u && (pg & (pg - 1u)) == 0u) {
            test_slab_subpage_all_hidden(pg);
            if (pg <= 16384u) test_slab_subpage_incremental(pg);
            if (pg == 4096u) test_slab_advised_order();
        }
        pion_rt_allocator_stats(st0, 7);
    }
    uint32_t os_pg = subpage_os_page();
    int sub = os_pg >= 4096u && os_pg <= 32768u && (os_pg & (os_pg - 1u)) == 0u;
    uint32_t gran = os_pg; /* trim's reclaim unit */
    (void)sub;
    (void)gran;
    size_t counts[SUBPAGE_CLASSES], total = 0;
    for (int c = 0; c < SUBPAGE_CLASSES; c++) {
        counts[c] = (size_t)SUBPAGE_PAGES * 65536u / g_subpage_slots[c];
        total += counts[c];
    }
    void **objs = (void **)malloc(total * sizeof(void *));
    uintptr_t *pages = (uintptr_t *)malloc(SUBPAGE_CLASSES * (SUBPAGE_PAGES + 2) * sizeof(uintptr_t));
    size_t *pins = (size_t *)malloc(SUBPAGE_CLASSES * (SUBPAGE_PAGES + 2) * sizeof(size_t));
    assert(objs && pages && pins);
    size_t npages = 0;
    int64_t res_base = subpage_resident(NULL, 0);

    /* 1. Fill ~18 MiB of slab pages; pin the first object of every page. */
    for (size_t c = 0, at = 0; c < SUBPAGE_CLASSES; c++) {
        uint32_t payload = g_subpage_slots[c] - (uint32_t)sizeof(PionHeader);
        uintptr_t last = 0;
        for (size_t i = 0; i < counts[c]; i++, at++) {
            objs[at] = pion_alloc_uninit(payload, PION_TAG_STRUCT, NULL);
            subpage_fill(objs[at], payload, at);
            uintptr_t pg = (uintptr_t)objs[at] & ~(uintptr_t)65535u;
            if (pg != last) {
                last = pg;
                assert(npages < SUBPAGE_CLASSES * (SUBPAGE_PAGES + 2));
                /* Every page here is fresh: its first slot sits in OS page 0. */
                assert((uintptr_t)objs[at] - pg + payload <= 4096u);
                pages[npages] = pg;
                pins[npages++] = at;
            }
        }
    }
    for (size_t at = 0, p = 0; at < total; at++) {
        if (p < npages && pins[p] == at) {
            p++;
            continue;
        }
        pion_rc_dec(objs[at]);
        objs[at] = NULL;
    }
    int64_t res_before = subpage_resident(pages, npages);
    int64_t st1[7] = {0};
    pion_rt_allocator_stats(st1, 7);
    pion_rt_trim();
    int64_t st2[7] = {0};
    pion_rt_allocator_stats(st2, 7);
    int64_t res_after = subpage_resident(pages, npages);
    assert(st2[0] == st1[0]); /* pinned pages stay mapped */
    size_t advised = 0;
#ifdef PION_TEST_SCOPE_REAP_HOOK
    advised = pion_test_slab_advised_granules();
    /* All but granule 0 of every pinned page that is no class's bump page. */
    if (sub) assert(advised >= (npages - SUBPAGE_CLASSES) * (65536u / gran - 1u));
#endif
    for (size_t p = 0; p < npages; p++) {
        size_t at = pins[p];
        size_t c = 0, base = 0;
        while (at >= base + counts[c]) base += counts[c++];
        subpage_check(objs[at], g_subpage_slots[c] - (uint32_t)sizeof(PionHeader), at);
    }
    /* A second trim re-scans pages that already have advised granules: it
     * keeps them hidden, releases nothing twice and unmaps nothing. */
    pion_rt_trim();
    int64_t st2b[7] = {0};
    pion_rt_allocator_stats(st2b, 7);
    assert(st2b[0] == st2[0]);
#ifdef PION_TEST_SCOPE_REAP_HOOK
    assert(pion_test_slab_advised_granules() == advised);
#endif
    double drop = res_before > res_base && res_after >= 0
        ? 100.0 * (double)(res_before - res_after) / (double)(res_before - res_base) : -1.0;
#if defined(__linux__) && !defined(__ANDROID__)
    /* 15 of 16 granules on a 4 KiB host come back (93.75%), minus each
     * class's still-active bump page. */
    if (sub) assert(drop > 70.0);
#elif defined(__APPLE__) && !defined(PION_RT_MALLOC) && !defined(PION_TEST_HAS_SAN)
    /* Process footprint growth: 3 of 4 16 KiB pages per pinned page (75%)
     * leave it. */
    if (sub) assert(drop > 60.0);
#endif

    /* 2. Allocating again refills from the advised pages before mapping, even
     *    after a freeze re-armed the plain remote pop. */
    void *frozen = pion_alloc(8, PION_TAG_STRUCT, NULL);
    pion_rc_freeze(frozen);
    pion_rc_dec(frozen);
    for (size_t c = 0, at = 0; c < SUBPAGE_CLASSES; c++) {
        uint32_t payload = g_subpage_slots[c] - (uint32_t)sizeof(PionHeader);
        for (size_t i = 0; i < counts[c]; i++, at++) {
            if (objs[at]) continue;
            objs[at] = pion_alloc_uninit(payload, PION_TAG_STRUCT, NULL);
            subpage_fill(objs[at], payload, at + (1u << 30));
        }
    }
    int64_t st3[7] = {0};
    pion_rt_allocator_stats(st3, 7);
    /* At most one new page per class (the old bump pages may have filled). */
    assert(st3[0] <= st2[0] + SUBPAGE_CLASSES);
    for (size_t c = 0, at = 0, p = 0; c < SUBPAGE_CLASSES; c++) {
        uint32_t payload = g_subpage_slots[c] - (uint32_t)sizeof(PionHeader);
        for (size_t i = 0; i < counts[c]; i++, at++) {
            int pinned = p < npages && pins[p] == at;
            if (pinned) p++;
            subpage_check(objs[at], payload, pinned ? at : at + (1u << 30));
        }
    }

    /* 3. Free the refill, advise again, then free the pins: every page goes. */
    for (size_t at = 0, p = 0; at < total; at++) {
        if (p < npages && pins[p] == at) {
            p++;
            continue;
        }
        pion_rc_dec(objs[at]);
        objs[at] = NULL;
    }
    pion_rt_trim();
    int64_t st4[7] = {0};
    pion_rt_allocator_stats(st4, 7);
    for (size_t p = 0; p < npages; p++) {
        size_t at = pins[p];
        size_t c = 0, base = 0;
        while (at >= base + counts[c]) base += counts[c++];
        subpage_check(objs[at], g_subpage_slots[c] - (uint32_t)sizeof(PionHeader), at);
        pion_rc_dec(objs[at]);
    }
    pion_rt_trim();
    int64_t st5[7] = {0};
    pion_rt_allocator_stats(st5, 7);
    assert(st5[0] <= st0[0]);
    HOOK_ONLY("slab_subpage_reclaim: advised granule count");
    printf("[PASS] slab_subpage_reclaim (os_page=%u granule=%u pinned_pages=%zu advised_granules=%zu mapped=%" PRId64 "->%" PRId64
           " resident base=%" PRId64 " %" PRId64 "->%" PRId64 " B (-%.1f%%) refill_mapped=%" PRId64
           " re-advised_mapped=%" PRId64 " final_mapped=%" PRId64 ")\n",
           os_pg, gran, npages, advised, st1[0], st2[0], res_base, res_before, res_after, drop, st3[0], st4[0], st5[0]);
    free(objs);
    free(pages);
    free(pins);

    /* 4. Workers allocate, free, trim and check their live objects while
     *    others trim the same classes. */
    pion_rt_trim();
    int64_t st6[7] = {0};
    pion_rt_allocator_stats(st6, 7);
    void *sc = pion_scope_begin();
    for (int w = 0; w < SUBPAGE_MT_WORKERS; w++) {
        pion_scope_spawn(sc, subpage_mt_worker, NULL);
    }
    pion_scope_end(sc);
    pion_rt_trim();
    int64_t st7[7] = {0};
    pion_rt_allocator_stats(st7, 7);
    assert(st7[0] <= st6[0] + 1);
#ifdef PION_TEST_SCOPE_REAP_HOOK
    if (sub) assert(atomic_load(&g_subpage_mt_advised) > 0);
#endif
    HOOK_ONLY("slab_subpage_reclaim_mt: advised granule count");
    printf("[PASS] slab_subpage_reclaim_mt (%d workers x %d rounds, max advised_granules=%zu, mapped %" PRId64 "->%" PRId64 ")\n",
           SUBPAGE_MT_WORKERS, SUBPAGE_MT_ROUNDS, (size_t)atomic_load(&g_subpage_mt_advised), st6[0], st7[0]);
}

#if defined(__linux__)
/* VmFlags of the mapping holding `addr` carry `hg` (MADV_HUGEPAGE): 1 = yes,
 * 0 = no, -1 = /proc/self/smaps unreadable (some containers). Also report
 * `nh` (MADV_NOHUGEPAGE) from the same mapping when requested. */
static int thp_vma_advised(uintptr_t addr, uintptr_t *lo_out, int *nh) {
    FILE *f = fopen("/proc/self/smaps", "r");
    if (!f) return -1;
    char line[512];
    int in = 0, hg = -1;
    while (fgets(line, sizeof line, f)) {
        unsigned long lo, hi;
        if (sscanf(line, "%lx-%lx ", &lo, &hi) == 2) {
            in = addr >= lo && addr < hi;
            if (in) *lo_out = lo;
        } else if (in && strncmp(line, "VmFlags:", 8) == 0) {
            hg = strstr(line, " hg") != NULL;
            if (nh) *nh = strstr(line, " nh") != NULL;
            break;
        }
    }
    fclose(f);
    return hg;
}

/* The kernel accepts MADV_HUGEPAGE (EINVAL without CONFIG_TRANSPARENT_HUGEPAGE). */
static int thp_kernel_supported(void) {
    size_t n = (size_t)2u << 20;
    void *p = mmap(NULL, n, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (p == MAP_FAILED) return 0;
    int ok = madvise(p, n, MADV_HUGEPAGE) == 0;
    munmap(p, n);
    return ok;
}
#endif

/* test_rt links runtime/pion_cli.c, whose constructor opts the process into
 * transparent huge pages as it does `pionc` (PION_NO_THP=1 opts out): slab
 * reservations land on 2 MiB boundaries advised MADV_HUGEPAGE (no `hg` with
 * PION_NO_THP=1, which selects the default reservation marked `nh` where
 * supported), and either way the OS-page granule reclaim of pion_rt_trim()
 * hands pages back and unmaps every page at the end. The `hg` and alignment
 * checks need a THP kernel and a readable /proc/self/smaps; the reclaim runs
 * regardless. Run in a fresh process: `--slab-thp`. */
static void test_slab_thp(void) {
#if defined(__linux__)
    const char *off = getenv("PION_NO_THP");
    /* The constructor maps the region only where pion_rt_enable_thp() allows. */
    struct rlimit rl;
    char oc = 0;
    int fd = open("/proc/sys/vm/overcommit_memory", O_RDONLY);
    if (fd >= 0) {
        if (read(fd, &oc, 1) != 1) oc = 0;
        close(fd);
    }
    int want = !(off && strcmp(off, "1") == 0) && getrlimit(RLIMIT_AS, &rl) == 0 &&
               rl.rlim_cur == RLIM_INFINITY && (oc == '0' || oc == '1');
    int64_t st[7] = {0};
    pion_rt_allocator_stats(st, 7);
    if (st[1] != 65536) {
        printf("[SKIP] slab_thp (no VM slab pages)\n");
        return;
    }
    void *o = pion_alloc_uninit(40, PION_TAG_STRUCT, NULL);
    uintptr_t lo = 0;
    int nh = 0;
    int hg = thp_kernel_supported() ? thp_vma_advised((uintptr_t)o, &lo, &nh) : -1;
    if (hg >= 0) {
        assert(hg == want);
#ifdef MADV_NOHUGEPAGE
        assert(nh == !want);
#endif
        if (want) assert((lo & (((uintptr_t)2u << 20) - 1u)) == 0);
    }
    pion_rc_dec(o);
    test_slab_subpage_reclaim();
    printf("[PASS] slab_thp (%s; %s)\n", want ? "constructor on" : "THP off (PION_NO_THP=1, RLIMIT_AS or overcommit)",
           hg < 0 ? "VmFlags not observable here" : want ? "reservation 2 MiB-aligned, VmFlags hg" :
           nh ? "VmFlags nh" : "no hg");
#else
    printf("[SKIP] slab_thp (Linux only)\n");
#endif
}

#if defined(__linux__) && !defined(PION_TEST_HAS_SAN)
static long thp_statm_bytes(void) {
    long pages = -1;
    FILE *f = fopen("/proc/self/statm", "r");
    if (f && fscanf(f, "%ld", &pages) != 1) pages = -1;
    if (f) fclose(f);
    return pages < 0 ? -1 : pages * sysconf(_SC_PAGESIZE);
}
#endif

/* Under a finite address-space limit, pion_rt_enable_thp() maps no THP region
 * even when the limit leaves room for one (here: what is mapped + 32 MiB,
 * enough for the smallest 8 MiB region), and slab pages come from the default
 * reservation. Needs PION_NO_THP=1, so that the constructor has not mapped the
 * region already. Run in a fresh process: `--slab-thp-rlimit`. */
static void test_slab_thp_rlimit(void) {
#if defined(__linux__) && !defined(PION_TEST_HAS_SAN)
    const char *off = getenv("PION_NO_THP");
    int64_t st[7] = {0};
    pion_rt_allocator_stats(st, 7);
    long vm0 = thp_statm_bytes();
    if (!off || strcmp(off, "1") != 0 || st[1] != 65536 || vm0 < 0) {
        printf("[SKIP] slab_thp_rlimit (needs PION_NO_THP=1, VM slab pages and /proc/self/statm)\n");
        return;
    }
    struct rlimit rl;
    assert(getrlimit(RLIMIT_AS, &rl) == 0);
    rl.rlim_cur = (rlim_t)vm0 + ((rlim_t)32u << 20);
    assert(setrlimit(RLIMIT_AS, &rl) == 0);
    pion_rt_enable_thp();
    long vm1 = thp_statm_bytes();
    assert(vm1 >= 0 && vm1 - vm0 < (8L << 20)); /* no THP region was mapped */
    void *objs[64];
    for (int i = 0; i < 64; i++) {
        objs[i] = pion_alloc_uninit(40, PION_TAG_STRUCT, NULL);
        memset(objs[i], i, 40);
    }
    uintptr_t lo = 0;
    int hg = thp_kernel_supported() ? thp_vma_advised((uintptr_t)objs[0], &lo, NULL) : -1;
    if (hg >= 0) assert(hg == 0);
    for (int i = 0; i < 64; i++) pion_rc_dec(objs[i]);
    pion_rt_allocator_stats(st, 7);
    assert(st[0] >= 1);
    printf("[PASS] slab_thp_rlimit (RLIMIT_AS = mapped + 32 MiB: no THP region, VmSize +%ld KiB, default reservation, %" PRId64 " page(s)%s)\n",
           (vm1 - vm0) >> 10, st[0], hg < 0 ? "" : ", no hg");
#else
    printf("[SKIP] slab_thp_rlimit (Linux, no sanitizer)\n");
#endif
}

#ifndef _WIN32
/* pion_set_panic_hook: each case panics in a forked child whose stderr and hook
 * reports go to pipes; the child must still die of SIGABRT. */
static int g_panic_hook_fd = -1;
static int g_panic_hook_nested = 0;
static void panic_hook_record(const char *msg, const char *file, int32_t line) {
    char rec[256];
    int n = snprintf(rec, sizeof(rec), "[%s|%s|%d]", msg, file, (int)line);
    if (n <= 0 || (size_t)n >= sizeof(rec)) _exit(92);
    for (size_t off = 0; off < (size_t)n;) {
        ssize_t w = write(g_panic_hook_fd, rec + off, (size_t)n - off);
        if (w > 0) off += (size_t)w;
        else if (!(w < 0 && errno == EINTR)) _exit(91);
    }
    if (g_panic_hook_nested) pion_panic("nested", "nested.pion", 5);
}
static void panic_hook_read_all(int fd, char *buf, size_t cap) {
    size_t n = 0;
    for (;;) {
        ssize_t r = read(fd, buf + n, cap - 1 - n);
        if (r > 0) {
            n += (size_t)r;
            if (n == cap - 1) break;
        } else if (r < 0 && errno == EINTR) {
            continue;
        } else {
            break;
        }
    }
    buf[n] = 0;
    close(fd);
}
/* want_hook ending in "|pion_rt.c|#]" matches a positive decimal line number
 * there (the runtime's own __LINE__), the record ending the string. */
static int panic_hook_match(const char *got, const char *want) {
    size_t wl = strlen(want);
    if (wl < 2 || strcmp(want + wl - 2, "#]") != 0) return strcmp(got, want) == 0;
    if (strncmp(got, want, wl - 2) != 0) return 0;
    const char *d = got + wl - 2;
    if (*d < '1' || *d > '9') return 0;
    while (*d >= '0' && *d <= '9') d++;
    return strcmp(d, "]") == 0;
}
static void panic_hook_case(const char *name, int mode, const char *want_hook, const char *want_err) {
    int errp[2], hookp[2];
    assert(pipe(errp) == 0 && pipe(hookp) == 0);
    fflush(stdout);
    fflush(stderr);
    pid_t pid = fork();
    assert(pid >= 0);
    if (pid == 0) {
        close(errp[0]);
        close(hookp[0]);
        if (dup2(errp[1], 2) < 0) _exit(90);
        close(errp[1]);
        g_panic_hook_fd = hookp[1];
        g_panic_hook_nested = mode == 2;
        pion_set_panic_hook(panic_hook_record);
        if (mode == 3) pion_set_panic_hook(NULL);
        if (mode == 1) pion_panic_oob(7, 3);
        if (mode == 4) pion_panic_oob(INT64_MIN, INT64_MAX);
        if (mode == 5) pion_panic(NULL, NULL, 0);
        pion_panic("hook_msg", "hook_file.pion", 77);
    }
    close(errp[1]);
    close(hookp[1]);
    char ebuf[1024], hbuf[1024];
    panic_hook_read_all(errp[0], ebuf, sizeof(ebuf));
    panic_hook_read_all(hookp[0], hbuf, sizeof(hbuf));
    int st = 0;
    pid_t w;
    while ((w = waitpid(pid, &st, 0)) < 0 && errno == EINTR) {}
    assert(w == pid);
    if (!(WIFSIGNALED(st) && WTERMSIG(st) == SIGABRT) || !panic_hook_match(hbuf, want_hook) ||
        strcmp(ebuf, want_err) != 0) {
        fprintf(stderr, "FAIL panic hook %s: status=%d hook='%s' (want '%s') stderr='%s' (want '%s')\n",
                name, st, hbuf, want_hook, ebuf, want_err);
        exit(1);
    }
}
static void test_panic_hook(void) {
    panic_hook_case("panic", 0, "[hook_msg|hook_file.pion|77]",
                    "pion panic at hook_file.pion:77: hook_msg\n");
    panic_hook_case("panic_oob", 1, "[index 7 out of bounds (len 3)|pion_rt.c|#]",
                    "pion panic: index 7 out of bounds (len 3)\n");
    panic_hook_case("panic_oob_extremes", 4,
                    "[index -9223372036854775808 out of bounds (len 9223372036854775807)|pion_rt.c|#]",
                    "pion panic: index -9223372036854775808 out of bounds (len 9223372036854775807)\n");
    panic_hook_case("panic_null", 5, "[|<unknown>|0]", "pion panic at <unknown>:0: \n");
    panic_hook_case("nested", 2, "[hook_msg|hook_file.pion|77]",
                    "pion panic at hook_file.pion:77: hook_msg\npion panic at nested.pion:5: nested\n");
    panic_hook_case("cleared", 3, "", "pion panic at hook_file.pion:77: hook_msg\n");
    printf("[PASS] pion_set_panic_hook: (msg, file, line), oob text and extremes, NULL args, nested panic, NULL clears; SIGABRT\n");
}

static void expect_len_panic_fork(const char *name, void (*fn)(void)) {
    int errp[2];
    assert(pipe(errp) == 0);
    fflush(stdout);
    fflush(stderr);
    pid_t pid = fork();
    assert(pid >= 0);
    if (pid == 0) {
        close(errp[0]);
        if (dup2(errp[1], 2) < 0) _exit(90);
        close(errp[1]);
        fn();
        _exit(0);
    }
    close(errp[1]);
    char ebuf[512];
    panic_hook_read_all(errp[0], ebuf, sizeof(ebuf));
    int st = 0;
    pid_t w;
    while ((w = waitpid(pid, &st, 0)) < 0 && errno == EINTR) {}
    assert(w == pid);
    if (!(WIFSIGNALED(st) && WTERMSIG(st) == SIGABRT) || !strstr(ebuf, "exceeds maximum")) {
        fprintf(stderr, "FAIL %s: status=0x%x stderr='%s'\n", name, st, ebuf);
        exit(1);
    }
}

static void case_join_sep_overflow(void) {
    struct { int64_t len; char data[8]; } fake_sep = { (int64_t)0x30000000LL, "s" };
    int64_t elems[4] = { 0, 0, 0, 0 };
    PionArray fake_arr = { 4, 4, 0, 8, elems };
    (void)pion_arr_join(&fake_arr, &fake_sep);
}

static void case_join_elem_overflow(void) {
    struct { int64_t len; char data[8]; } fake_a = { (int64_t)0x40000000LL, "a" };
    struct { int64_t len; char data[8]; } fake_b = { (int64_t)0x40000000LL, "b" };
    int64_t elems[2] = { (int64_t)(uintptr_t)&fake_a, (int64_t)(uintptr_t)&fake_b };
    PionArray fake_arr = { 2, 2, 0, 8, elems };
    (void)pion_arr_join(&fake_arr, NULL);
}

static void case_join_sep_plus_elem_overflow(void) {
    struct { int64_t len; char data[8]; } fake_a = { (int64_t)0x40000000LL, "a" };
    struct { int64_t len; char data[8]; } fake_b = { (int64_t)0x3FFFFFEFLL, "b" };
    void *sep = pion_str_from_cstr("ab", 2);
    int64_t elems[2] = { (int64_t)(uintptr_t)&fake_a, (int64_t)(uintptr_t)&fake_b };
    PionArray fake_arr = { 2, 2, 0, 8, elems };
    (void)pion_arr_join(&fake_arr, sep);
}

static void case_replace_grow_overflow(void) {
    void *s = pion_str_from_cstr("aa", 2);
    void *from = pion_str_from_cstr("a", 1);
    struct { int64_t len; char data[8]; } fake_to = { (int64_t)0x40000000LL, "x" };
    (void)pion_str_replace(s, from, &fake_to);
}

static void case_replace_single_overflow(void) {
    void *s = pion_str_from_cstr("a", 1);
    void *from = pion_str_from_cstr("a", 1);
    struct { int64_t len; char data[8]; } fake_to = { (int64_t)0x7FFFFFF0LL, "x" };
    (void)pion_str_replace(s, from, &fake_to);
}

static void case_replace_src_len_overflow(void) {
    struct { int64_t len; char data[8]; } fake_s = { (int64_t)0x7FFFFFF0LL, "a" };
    void *from = pion_str_from_cstr("a", 1);
    void *to = pion_str_from_cstr("b", 1);
    (void)pion_str_replace(&fake_s, from, to);
}
#endif

static void assert_str_eq_cstr_dec(void *got, const char *want) {
    void *exp = pion_str_from_cstr(want, -1);
    assert(pion_str_eq(got, exp) == 1);
    pion_rc_dec(got);
    pion_rc_dec(exp);
}

static void test_join_replace_presum(void) {
    void *empty = pion_str_from_cstr("", 0);
    void *comma = pion_str_from_cstr(",", 1);
    void *sep = pion_str_from_cstr("--", 2);
    void *s_hi = pion_str_from_cstr("hi", 2);
    void *s_a = pion_str_from_cstr("a", 1);
    void *s_b = pion_str_from_cstr("b", 1);

    /* pion_arr_join: NULL, empty, single element (NULL, empty, non-empty zero-copy) */
    assert(pion_arr_join(NULL, sep) == empty);
    void *a = pion_arr_new(4, 1);
    assert(pion_arr_join(a, sep) == empty);

    pion_arr_push(a, 0);
    assert(pion_arr_join(a, sep) == empty);
    pion_arr_clear(a);

    pion_arr_push(a, (int64_t)(uintptr_t)empty);
    assert(pion_arr_join(a, sep) == empty);
    pion_arr_clear(a);

    pion_arr_push(a, (int64_t)(uintptr_t)s_hi);
    void *j_one = pion_arr_join(a, sep);
    assert(j_one == s_hi);
    pion_rc_dec(j_one);

    /* multi-element with NULL elements, empty/NULL sep, total==0, total==1 */
    pion_arr_push(a, 0);
    pion_arr_push(a, (int64_t)(uintptr_t)s_b);
    assert_str_eq_cstr_dec(pion_arr_join(a, sep), "hi----b");
    assert_str_eq_cstr_dec(pion_arr_join(a, empty), "hib");
    assert_str_eq_cstr_dec(pion_arr_join(a, NULL), "hib");

    pion_arr_clear(a);
    pion_arr_push(a, 0);
    pion_arr_push(a, (int64_t)(uintptr_t)empty);
    assert(pion_arr_join(a, empty) == empty);
    assert(pion_arr_join(a, NULL) == empty);
    assert_str_eq_cstr_dec(pion_arr_join(a, comma), ",");

    pion_arr_clear(a);
    pion_arr_push(a, 0);
    pion_arr_push(a, (int64_t)(uintptr_t)s_a);
    assert_str_eq_cstr_dec(pion_arr_join(a, empty), "a");

    pion_arr_clear(a);
    pion_arr_push(a, (int64_t)(uintptr_t)s_a);
    pion_arr_push(a, 0);
    assert_str_eq_cstr_dec(pion_arr_join(a, comma), "a,");

    pion_rc_dec(a);

    /* pion_str_replace: NULL, no-match, single/multi, shorter/equal/longer, empty/NULL to, full, overlap, self */
    assert(pion_str_replace(NULL, s_a, s_b) == empty);
    void *src = pion_str_from_cstr("ababa", 5);
    void *r_null_from = pion_str_replace(src, NULL, s_b);
    assert(r_null_from == src);
    pion_rc_dec(r_null_from);
    void *r_miss = pion_str_replace(src, comma, s_b);
    assert(r_miss == src);
    pion_rc_dec(r_miss);
    void *p_bab = pion_str_from_cstr("bab", 3);
    assert_str_eq_cstr_dec(pion_str_replace(src, p_bab, s_b), "aba");
    void *p_ab = pion_str_from_cstr("ab", 2);
    void *p_xy = pion_str_from_cstr("XY", 2);
    void *p_xyz = pion_str_from_cstr("XYZ", 3);
    void *p_x = pion_str_from_cstr("X", 1);
    assert_str_eq_cstr_dec(pion_str_replace(src, p_ab, p_x), "XXa");
    assert_str_eq_cstr_dec(pion_str_replace(src, p_ab, p_xy), "XYXYa");
    assert_str_eq_cstr_dec(pion_str_replace(src, p_ab, p_xyz), "XYZXYZa");
    assert_str_eq_cstr_dec(pion_str_replace(src, p_ab, empty), "a");
    assert_str_eq_cstr_dec(pion_str_replace(src, p_ab, NULL), "a");
    assert(pion_str_replace(s_a, s_a, empty) == empty);
    assert(pion_str_replace(s_a, s_a, NULL) == empty);
    assert_str_eq_cstr_dec(pion_str_replace(s_a, s_a, p_xyz), "XYZ");
    void *aaa = pion_str_from_cstr("aaa", 3);
    void *aa = pion_str_from_cstr("aa", 2);
    assert_str_eq_cstr_dec(pion_str_replace(aaa, aa, s_b), "ba");
    void *aaaa = pion_str_from_cstr("aaaa", 4);
    assert_str_eq_cstr_dec(pion_str_replace(aaaa, aa, s_b), "bb");
    assert_str_eq_cstr_dec(pion_str_replace(src, s_a, src), "ababababababababa");

    pion_rc_dec(p_bab);
    pion_rc_dec(aaaa);
    pion_rc_dec(aa);
    pion_rc_dec(aaa);
    pion_rc_dec(p_x);
    pion_rc_dec(p_xyz);
    pion_rc_dec(p_xy);
    pion_rc_dec(p_ab);
    pion_rc_dec(src);
    pion_rc_dec(s_b);
    pion_rc_dec(s_a);
    pion_rc_dec(s_hi);
    pion_rc_dec(sep);
    pion_rc_dec(comma);
    pion_rc_dec(empty);

#ifndef _WIN32
    expect_len_panic_fork("join_sep_overflow", case_join_sep_overflow);
    expect_len_panic_fork("join_elem_overflow", case_join_elem_overflow);
    expect_len_panic_fork("join_sep_plus_elem_overflow", case_join_sep_plus_elem_overflow);
    expect_len_panic_fork("replace_grow_overflow", case_replace_grow_overflow);
    expect_len_panic_fork("replace_single_overflow", case_replace_single_overflow);
    expect_len_panic_fork("replace_src_len_overflow", case_replace_src_len_overflow);
#endif
    printf("[PASS] join_replace_presum\n");
}

static void test_immortal_str_hdr(void *obj, int64_t expected_len, unsigned char expected_byte) {
    assert(obj != NULL);
    const PionHeader *h = ((const PionHeader *)obj) - 1;
    const uint16_t want_flags =
        (uint16_t)(PION_FLAG_FROZEN | PION_FLAG_IMMORTAL | PION_FLAG_DEEP_FROZEN);
    assert(h->owner_tid == 0u);
    assert(h->local_rc == 1u);
    assert(atomic_load_explicit(&h->shared_rc, memory_order_relaxed) == 1u);
    assert(h->type_tag == PION_TAG_STRING);
    assert(h->flags == want_flags);
    assert(h->drop_fn == NULL);
    const PionString *s = (const PionString *)obj;
    assert(s->len == expected_len);
    if (expected_len == 0) {
        assert(s->data[0] == '\0');
    } else {
        assert(expected_len == 1);
        assert((unsigned char)s->data[0] == expected_byte);
        assert(s->data[1] == '\0');
    }
}

static void test_immortal_empty_and_ascii_strs(void) {
    const uint16_t want_flags =
        (uint16_t)(PION_FLAG_FROZEN | PION_FLAG_IMMORTAL | PION_FLAG_DEEP_FROZEN);
    /* 1. Empty string singletons (len == 0, s == NULL, concat/slice/trim/strbuf) */
    void *e0 = pion_str_from_cstr("", 0);
    test_immortal_str_hdr(e0, 0, 0);
    assert(pion_str_from_cstr("", -1) == e0);
    assert(pion_str_from_cstr("abc", 0) == e0);
    assert(pion_str_from_cstr(NULL, 0) == e0);
    assert(pion_str_from_cstr(NULL, 5) == e0);
    assert(pion_str_from_cstr(NULL, -1) == e0);
    assert(pion_str_concat(e0, e0) == e0);
    assert(pion_str_concat(NULL, NULL) == e0);
    void *sample = pion_str_from_cstr("hello", 5);
    assert(pion_str_slice(sample, 2, 2) == e0);
    void *ws = pion_str_from_cstr(" \t\r\n ", 5);
    assert(pion_str_trim(ws) == e0);
    void *sb_empty = pion_strbuf_new(8);
    assert(pion_strbuf_to_str(sb_empty) == e0);

    /* RC/freeze/immortalize/param_owner must not crash or write to .rodata. */
    void *slots[2] = { e0, e0 };
    for (int i = 0; i < 64; i++) {
        pion_rc_inc(e0);
        pion_rc_dec(e0);
        pion_rc_inc_mask(slots, 3u);
        pion_rc_dec_mask(slots, 3u);
        pion_rc_freeze(e0);
        pion_rc_immortalize(e0);
        pion_rc_param_owner(e0);
    }
    test_immortal_str_hdr(e0, 0, 0);

    /* 2. All 0..127 single-byte ASCII strings */
    void *ascii[128];
    for (int c = 0; c < 128; c++) {
        char ch = (char)c;
        ascii[c] = pion_str_from_cstr(&ch, 1);
        test_immortal_str_hdr(ascii[c], 1, (unsigned char)c);
        assert(pion_str_from_cstr(&ch, 1) == ascii[c]);
        if (c > 0) {
            char zbuf[2] = { ch, '\0' };
            assert(pion_str_from_cstr(zbuf, -1) == ascii[c]);
            assert(ascii[c] != ascii[c - 1]);
        }
        assert(ascii[c] != e0);
        void *aslots[1] = { ascii[c] };
        pion_rc_inc(ascii[c]);
        pion_rc_dec(ascii[c]);
        pion_rc_inc_mask(aslots, 1u);
        pion_rc_dec_mask(aslots, 1u);
        pion_rc_freeze(ascii[c]);
        pion_rc_immortalize(ascii[c]);
        pion_rc_param_owner(ascii[c]);
        test_immortal_str_hdr(ascii[c], 1, (unsigned char)c);
    }
    /* Entry points routing through pion_str_from_cstr */
    for (int d = 0; d < 10; d++) {
        assert(pion_int_to_str(d) == ascii['0' + d]);
    }
    assert(pion_str_slice(sample, 1, 2) == ascii['e']);
    pion_strbuf_push_byte(sb_empty, 'Z');
    assert(pion_strbuf_to_str(sb_empty) == ascii['Z']);

    /* pion_str_split returns singletons for len 0 and ASCII len 1, heap otherwise */
    void *sp_in = pion_str_from_cstr(",a,,\x80,bc,", -1);
    void *sp_parts = pion_str_split(sp_in, ascii[',']);
    assert(pion_arr_len(sp_parts) == 6);
    assert((void *)(uintptr_t)pion_arr_get(sp_parts, 0) == e0);
    assert((void *)(uintptr_t)pion_arr_get(sp_parts, 1) == ascii['a']);
    assert((void *)(uintptr_t)pion_arr_get(sp_parts, 2) == e0);
    void *sp_hi = (void *)(uintptr_t)pion_arr_get(sp_parts, 3);
    void *sp_bc = (void *)(uintptr_t)pion_arr_get(sp_parts, 4);
    assert((((const PionHeader *)sp_hi) - 1)->flags != want_flags);
    assert(((((const PionHeader *)sp_hi) - 1)->flags & PION_FLAG_IMMORTAL) == 0u);
    assert(((const PionString *)sp_hi)->len == 1 && (unsigned char)((const PionString *)sp_hi)->data[0] == 0x80u);
    assert(((((const PionHeader *)sp_bc) - 1)->flags & PION_FLAG_IMMORTAL) == 0u);
    assert(((const PionString *)sp_bc)->len == 2 && memcmp(((const PionString *)sp_bc)->data, "bc", 2) == 0);
    assert((void *)(uintptr_t)pion_arr_get(sp_parts, 5) == e0);

    /* 3. Non-ASCII single bytes 0x80..0xFF and len >= 2 stay heap-allocated */
    for (int c = 128; c < 256; c++) {
        char ch = (char)c;
        void *s1 = pion_str_from_cstr(&ch, 1);
        void *s2 = pion_str_from_cstr(&ch, 1);
        assert(s1 != s2);
        const PionHeader *h1 = ((const PionHeader *)s1) - 1;
        assert((h1->flags & PION_FLAG_IMMORTAL) == 0u);
        assert(h1->owner_tid != 0u);
        assert(((const PionString *)s1)->len == 1);
        assert((unsigned char)((const PionString *)s1)->data[0] == (unsigned char)c);
        assert(((const PionString *)s1)->data[1] == '\0');
        pion_rc_dec(s1);
        pion_rc_dec(s2);
    }
    void *two1 = pion_str_from_cstr("ab", 2);
    void *two2 = pion_str_from_cstr("ab", 2);
    assert(two1 != two2);
    assert(((((const PionHeader *)two1) - 1)->flags & PION_FLAG_IMMORTAL) == 0u);
    assert((((const PionHeader *)two1) - 1)->owner_tid != 0u);
    pion_rc_dec(two1);
    pion_rc_dec(two2);

    pion_rc_dec(sp_parts);
    pion_rc_dec(sp_in);
    pion_rc_dec(sb_empty);
    pion_rc_dec(ws);
    pion_rc_dec(sample);
    printf("[PASS] immortal_empty_and_ascii_strs\n");
}

static _Atomic uint32_t g_ascii_mt_id;
static _Atomic uint32_t g_ascii_mt_ready;
static _Atomic uint32_t g_ascii_mt_go;
static _Atomic uint32_t g_ascii_mt_imm_seen;

static void ascii_mt_worker(void *arg) {
    (void)arg;
    uint32_t id = atomic_fetch_add_explicit(&g_ascii_mt_id, 1u, memory_order_relaxed);
    atomic_fetch_add_explicit(&g_ascii_mt_ready, 1u, memory_order_release);
    while (!atomic_load_explicit(&g_ascii_mt_go, memory_order_acquire)) {
#ifdef _WIN32
        SwitchToThread();
#else
        sched_yield();
#endif
    }
    uint32_t local_imm_seen = 0u;
    for (int round = 0; round < 64; round++) {
        void *e = pion_str_from_cstr("", 0);
        void *en = pion_str_from_cstr(NULL, 7);
        assert(e == en);
        test_immortal_str_hdr(e, 0, 0);
        for (int k = 0; k < 128; k++) {
            int c = (int)((id * 17u + (uint32_t)k) & 127u);
            char ch = (char)c;
            void *s = pion_str_from_cstr(&ch, 1);
            assert(s != NULL);
            const PionString *ps = (const PionString *)s;
            assert(ps->len == 1 && (unsigned char)ps->data[0] == (unsigned char)c && ps->data[1] == '\0');
            const PionHeader *h = ((const PionHeader *)s) - 1;
            if ((h->flags & PION_FLAG_IMMORTAL) != 0u) {
                test_immortal_str_hdr(s, 1, (unsigned char)c);
                pion_rc_immortalize(s);
                local_imm_seen++;
            }
            pion_rc_inc(s);
            pion_rc_dec(s);
            pion_rc_freeze(s);
            pion_rc_dec(s);
        }
        char hi = (char)(0x80u + (id & 0x7Fu));
        void *hs = pion_str_from_cstr(&hi, 1);
        const PionHeader *hh = ((const PionHeader *)hs) - 1;
        assert((hh->flags & PION_FLAG_IMMORTAL) == 0u);
        assert(((const PionString *)hs)->len == 1 && (unsigned char)((const PionString *)hs)->data[0] == (unsigned char)hi);
        pion_rc_dec(hs);
    }
    if (local_imm_seen > 0u) {
        atomic_fetch_add_explicit(&g_ascii_mt_imm_seen, local_imm_seen, memory_order_release);
    }
}

static int test_immortal_ascii_mt(void) {
    /* Must run in a fresh process before any 1-byte ASCII pion_str_from_cstr call. */
    const uint32_t nthreads = 8u;
    atomic_store_explicit(&g_ascii_mt_id, 0u, memory_order_relaxed);
    atomic_store_explicit(&g_ascii_mt_ready, 0u, memory_order_relaxed);
    atomic_store_explicit(&g_ascii_mt_go, 0u, memory_order_relaxed);
    atomic_store_explicit(&g_ascii_mt_imm_seen, 0u, memory_order_relaxed);
    void *sc = pion_scope_begin();
    for (uint32_t i = 0; i < nthreads; i++) {
        pion_scope_spawn(sc, ascii_mt_worker, NULL);
    }
    while (atomic_load_explicit(&g_ascii_mt_ready, memory_order_acquire) < nthreads) {
#ifdef _WIN32
        SwitchToThread();
#else
        sched_yield();
#endif
    }
    atomic_store_explicit(&g_ascii_mt_go, 1u, memory_order_release);
    pion_scope_end(sc);
    /* The CAS winner always returns an immortal singleton, so workers must have seen > 0 before join. */
    uint32_t imm_seen = atomic_load_explicit(&g_ascii_mt_imm_seen, memory_order_acquire);
    assert(imm_seen > 0u);
    for (int c = 0; c < 128; c++) {
        char ch = (char)c;
        void *s = pion_str_from_cstr(&ch, 1);
        test_immortal_str_hdr(s, 1, (unsigned char)c);
        assert(pion_str_from_cstr(&ch, 1) == s);
    }
    printf("[PASS] immortal_ascii_mt (8 threads concurrent first init, worker_imm_seen=%u)\n", imm_seen);
    return 0;
}

#ifdef PION_TEST_IMMORTAL_ASCII_HOOK
extern void (*pion_test_immortal_ascii_init_hook)(void);
static _Atomic uint32_t g_ascii_s1_entered;
static _Atomic uint32_t g_ascii_s1_release;
static _Atomic uintptr_t g_ascii_s1_a_ret;
static _Atomic uintptr_t g_ascii_s1_a_after;

static void ascii_state1_pause_hook(void) {
    atomic_store_explicit(&g_ascii_s1_entered, 1u, memory_order_release);
    while (!atomic_load_explicit(&g_ascii_s1_release, memory_order_acquire)) {
#ifdef _WIN32
        SwitchToThread();
#else
        sched_yield();
#endif
    }
}

static void ascii_state1_worker_a(void *arg) {
    (void)arg;
    void *s = pion_str_from_cstr("a", 1);
    atomic_store_explicit(&g_ascii_s1_a_ret, (uintptr_t)s, memory_order_release);
    void *s2 = pion_str_from_cstr("a", 1);
    atomic_store_explicit(&g_ascii_s1_a_after, (uintptr_t)s2, memory_order_release);
}

static int test_immortal_ascii_state1_fallback(void) {
    /* Must run in a fresh process before any 1-byte ASCII pion_str_from_cstr call. */
    atomic_store_explicit(&g_ascii_s1_entered, 0u, memory_order_relaxed);
    atomic_store_explicit(&g_ascii_s1_release, 0u, memory_order_relaxed);
    atomic_store_explicit(&g_ascii_s1_a_ret, 0u, memory_order_relaxed);
    atomic_store_explicit(&g_ascii_s1_a_after, 0u, memory_order_relaxed);
    pion_test_immortal_ascii_init_hook = ascii_state1_pause_hook;

    void *sc = pion_scope_begin();
    pion_scope_spawn(sc, ascii_state1_worker_a, NULL);
    while (!atomic_load_explicit(&g_ascii_s1_entered, memory_order_acquire)) {
#ifdef _WIN32
        SwitchToThread();
#else
        sched_yield();
#endif
    }
    /* State is deterministically 1 here: thread B must take the wait-free heap fallback. */
    void *fb = pion_str_from_cstr("a", 1);
    assert(fb != NULL);
    const PionHeader *fh = ((const PionHeader *)fb) - 1;
    assert((fh->flags & PION_FLAG_IMMORTAL) == 0u);
    assert(fh->owner_tid != 0u);
    assert(((const PionString *)fb)->len == 1);
    assert(((const PionString *)fb)->data[0] == 'a');
    assert(((const PionString *)fb)->data[1] == '\0');

    atomic_store_explicit(&g_ascii_s1_release, 1u, memory_order_release);
    pion_scope_end(sc);
    pion_test_immortal_ascii_init_hook = NULL;

    void *a_ret = (void *)atomic_load_explicit(&g_ascii_s1_a_ret, memory_order_acquire);
    void *a_after = (void *)atomic_load_explicit(&g_ascii_s1_a_after, memory_order_acquire);
    void *b_after = pion_str_from_cstr("a", 1);
    test_immortal_str_hdr(a_ret, 1, (unsigned char)'a');
    assert(a_after == a_ret);
    assert(b_after == a_ret);
    assert(fb != a_ret);
    assert(((const PionString *)fb)->len == 1 && ((const PionString *)fb)->data[0] == 'a');
    pion_rc_dec(fb);
    printf("[PASS] immortal_ascii_state1_fallback\n");
    return 0;
}
#endif

#ifndef _WIN32
#define PRINT_LINE_THREADS 4
#define PRINT_LINE_COUNT 200
static const char kPrintLine[] = "one whole line of a thread";

static void *print_line_thread(void *arg) {
    if (arg) {
        /* A writer that goes straight to the fd and takes no FILE lock. */
        char raw[sizeof(kPrintLine)];
        memcpy(raw, kPrintLine, sizeof(raw));
        raw[sizeof(raw) - 1] = '\n';
        for (int i = 0; i < PRINT_LINE_COUNT; i++) {
            if (write(2, raw, sizeof(raw)) != (ssize_t)sizeof(raw)) _exit(91);
        }
        return NULL;
    }
    void *s = pion_str_from_cstr(kPrintLine, -1);
    for (int i = 0; i < PRINT_LINE_COUNT; i++) pion_world_eprintln(NULL, s);
    pion_rc_dec(s);
    return NULL;
}

/* io_println / io_eprintln hand the text and its '\n' to one write(2). On a
 * datagram socket every write is a record of its own, so the record boundaries
 * show it with no race; the threads then share a pipe with a raw fd writer. */
static void test_print_line_single_write(void) {
    static char longer[900];
    memset(longer, 'x', sizeof(longer));
    const struct { const char *p; size_t n; } text[] = {
        { "hello", 5 }, { "", 0 }, { "a\0b", 3 }, { longer, sizeof(longer) },
    };
    const int count = (int)(sizeof(text) / sizeof(text[0]));
    for (int fd = 1; fd <= 2; fd++) {
        int sv[2];
        assert(socketpair(AF_UNIX, SOCK_DGRAM, 0, sv) == 0);
        fflush(stdout);
        fflush(stderr);
        pid_t pid = fork();
        assert(pid >= 0);
        if (pid == 0) {
            if (dup2(sv[1], fd) < 0) _exit(90);
            /* stdout unbuffered as stderr is, so each fwrite shows. */
            setvbuf(stdout, NULL, _IONBF, 0);
            for (int i = 0; i < count; i++) {
                void *s = pion_str_from_cstr(text[i].p, (int64_t)text[i].n);
                if (fd == 1) pion_world_println(NULL, s);
                else pion_world_eprintln(NULL, s);
                pion_rc_dec(s);
            }
            _exit(0);
        }
        int st = 0;
        assert(waitpid(pid, &st, 0) == pid);
        assert(WIFEXITED(st) && WEXITSTATUS(st) == 0);
        char got[sizeof(longer) + 8];
        for (int i = 0; i < count; i++) {
            ssize_t r = recv(sv[0], got, sizeof(got), MSG_DONTWAIT);
            if (r != (ssize_t)text[i].n + 1 || memcmp(got, text[i].p, text[i].n) != 0 || got[r - 1] != '\n') {
                fprintf(stderr, "FAIL print line: fd %d line %d came as a write of %zd bytes, want %zu\n",
                        fd, i, r, text[i].n + 1);
                exit(1);
            }
        }
        assert(recv(sv[0], got, sizeof(got), MSG_DONTWAIT) < 0);
        close(sv[0]);
        close(sv[1]);
    }

    int pfd[2];
    assert(pipe(pfd) == 0);
    fflush(stdout);
    fflush(stderr);
    pid_t pid = fork();
    assert(pid >= 0);
    if (pid == 0) {
        close(pfd[0]);
        if (dup2(pfd[1], 2) < 0) _exit(90);
        pthread_t th[PRINT_LINE_THREADS];
        for (int i = 0; i < PRINT_LINE_THREADS; i++) {
            if (pthread_create(&th[i], NULL, print_line_thread, i == 0 ? (void *)kPrintLine : NULL) != 0) _exit(92);
        }
        for (int i = 0; i < PRINT_LINE_THREADS; i++) pthread_join(th[i], NULL);
        _exit(0);
    }
    close(pfd[1]);
    FILE *in = fdopen(pfd[0], "r");
    assert(in);
    char line[256];
    int lines = 0;
    while (fgets(line, sizeof(line), in)) {
        line[strcspn(line, "\n")] = 0;
        if (strcmp(line, kPrintLine) != 0) {
            fprintf(stderr, "FAIL print line: line %d is torn: \"%s\"\n", lines, line);
            exit(1);
        }
        lines++;
    }
    fclose(in);
    int st = 0;
    assert(waitpid(pid, &st, 0) == pid);
    assert(WIFEXITED(st) && WEXITSTATUS(st) == 0);
    assert(lines == PRINT_LINE_THREADS * PRINT_LINE_COUNT);
    printf("[PASS] print_line_single_write (io_println / io_eprintln: text + newline in one write)\n");
}
#endif

#ifdef _WIN32
static void test_win_ephemeral_port_wrap_65534(int argc, char **argv) {
    void *w = pion_world_init(argc, argv);
    void *lo_host = pion_str_from_cstr("127.0.0.1", 9);
    /* Hold 127.0.0.1:65534 when free; if another process already holds it,
     * wraparound still hits the occupied port. Close only if we bound it. */
    int32_t guard = pion_tcp_listen(w, lo_host, 65534);
    /* Explicit non-zero port bind must never swallow or retry onto another port. */
    errno = 0;
    int32_t dup = pion_tcp_listen(w, lo_host, 65534);
    assert(dup == -1 && errno == EADDRINUSE);

    ULONGLONG t0 = GetTickCount64();
    int wakeup_hits = 0;
    for (int i = 0; i < 17000; i++) {
        int32_t lfd = pion_tcp_listen(w, lo_host, 0);
        if (lfd < 0) {
            fprintf(stderr, "FAIL: win ephemeral bind(0) failed at iter=%d werr=%d errno=%d\n",
                    i, WSAGetLastError(), errno);
            assert(lfd >= 0);
        }
        int32_t port = pion_tcp_local_port(w, lfd);
        assert(port > 0 && port <= 65535);
        pion_tcp_close(w, lfd);
        if (port == 65532 || port == 65533) {
            int64_t packed = pion_poll_wakeup_open(w);
            if (packed < 0) {
                fprintf(stderr, "FAIL: pion_poll_wakeup_open failed after port=%d werr=%d\n",
                        (int)port, WSAGetLastError());
                assert(packed >= 0);
            }
            int32_t rfd = (int32_t)((packed >> 32) & 0x7FFFFFFF);
            int32_t wfd = (int32_t)(packed & 0x7FFFFFFF);
            pion_poll_wakeup_close(w, rfd, wfd);
            wakeup_hits++;
        }
    }
    ULONGLONG elapsed_ms = GetTickCount64() - t0;
    if (guard >= 0) pion_tcp_close(w, guard);
    pion_rc_dec(lo_host);
    pion_rc_dec(w);
    printf("[PASS] win_ephemeral_port_wrap_65534 (17000 binds, guard=%d, wakeup_hits=%d, %llu ms)\n",
           guard >= 0 ? 1 : 0, wakeup_hits, (unsigned long long)elapsed_ms);
}
#endif

#ifdef __APPLE__
static int count_open_fds_darwin(void) {
    int n = 0;
    for (int fd = 0; fd < 1024; fd++) {
        errno = 0;
        if (fcntl(fd, F_GETFD) != -1 || errno != EBADF) n++;
    }
    return n;
}

static void *darwin_cancel_sleep_worker(void *arg) {
    (void)arg;
    assert(pthread_cancel(pthread_self()) == 0);
    pion_sleep_ms(NULL, 1);
    return NULL;
}

static void test_darwin_sleep_ms_no_fd_leak(void) {
    int fd0 = count_open_fds_darwin();
    pion_sleep_ms(NULL, 0);
    pion_sleep_ms(NULL, -5);
    pion_sleep_ms(NULL, INT32_MIN);
    assert(count_open_fds_darwin() == fd0);
    for (int i = 0; i < 50; i++) pion_sleep_ms(NULL, 1);
    assert(count_open_fds_darwin() == fd0);
    pthread_t th;
    assert(pthread_create(&th, NULL, darwin_cancel_sleep_worker, NULL) == 0);
    void *ret = NULL;
    assert(pthread_join(th, &ret) == 0);
    assert(ret == PTHREAD_CANCELED);
    assert(count_open_fds_darwin() == fd0);
    printf("[PASS] darwin_sleep_ms_no_fd_leak (0/-5/INT32_MIN, 50x1ms, pthread_cancel)\n");
}
#endif

int main(int argc, char **argv) {
    int run_bench = 0;
    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--image-id") == 0) {
            char *id = pion_cli_self_image_id();
            if (!id) return 1;
            puts(id);
            free(id);
            return 0;
        } else if (strcmp(argv[i], "--bench") == 0) {
            run_bench = 1;
        } else if (strcmp(argv[i], "--bench-only") == 0) {
            /* Only the benchmarks, for a gate that has already run the
             * functional suite above in a separate process. */
            run_slab_bench("st");
            run_multicore_bench();
            return 0;
        } else if (strcmp(argv[i], "--spawn-stack") == 0) {
            /* Run under a small RLIMIT_STACK (`ulimit -s 1024`): spawn
             * workers must still get their explicit 8 MiB stacks. */
            test_mt_spawn_stack_8mib();
            return 0;
        } else if (strcmp(argv[i], "--mix-over64") == 0) {
            /* 65 parts break the compiler's 0..64 contract: rejected before any
             * slot is read (dies with the length error, no out-of-bounds write). */
            int64_t parts[65] = {0};
            (void)pion_str_concat_mix(65, parts, 0);
            return 0;
        } else if (strcmp(argv[i], "--mix-neg") == 0) {
            (void)pion_str_concat_mix(-1, NULL, 0);
            return 0;
        } else if (strcmp(argv[i], "--tl-reentry") == 0) {
            (void)pion_tl_get(&g_tl_cell_rec, tl_init_rec, 0);
            return 0;
        } else if (strcmp(argv[i], "--tl-st-foreign") == 0) {
            return test_tl_st_foreign();
        } else if (strcmp(argv[i], "--tl-st-enter") == 0) {
            return test_tl_st_enter();
        } else if (strcmp(argv[i], "--mt-switch") == 0) {
            return test_mt_switch();
        } else if (strcmp(argv[i], "--tl-seq-handoff") == 0) {
            return test_tl_seq_handoff();
        } else if (strcmp(argv[i], "--st-handoff-tid") == 0) {
            return test_st_handoff_no_stale_tid1();
        } else if (strcmp(argv[i], "--tl-owner-exit") == 0) {
            return test_tl_owner_exit(0);
        } else if (strcmp(argv[i], "--tl-mt-first-exit") == 0) {
            return test_tl_owner_exit(1);
        } else if (strcmp(argv[i], "--rc-owner-death") == 0 && i + 1 < argc) {
            return rc_owner_death_child(argv[i + 1]);
        } else if (strcmp(argv[i], "--mg-load-st-handoff") == 0) {
            if (!rt_child_stderr()) return 90;
            return test_mg_load_st_handoff();
#ifdef PION_CHAN_TEST_GAPS
        } else if (strcmp(argv[i], "--chan-gaps") == 0) {
            pion_enter_mt();
            test_chan_fast_edges();
            pion_test_chan_gaps();
            return 0;
#endif
        } else if (strcmp(argv[i], "--scope-reap-fresh") == 0) {
            test_mt_slab_partial_page_trim(1);
#ifdef PION_TEST_SCOPE_REAP_HOOK
            test_mt_slab_trim_monitor(1);
            test_mt_slab_trim_monitor(0);
#endif
            return 0;
        } else if (strcmp(argv[i], "--scope-reap") == 0 ||
                   strcmp(argv[i], "--scope-reap-only") == 0) {
            int with_slab = (strcmp(argv[i], "--scope-reap") == 0);
            test_mt_slab_partial_page_trim(1);
#ifdef PION_TEST_SCOPE_REAP_HOOK
            test_mt_slab_trim_monitor(1);
            test_mt_slab_trim_monitor(0);
#endif
            test_mt_scope_auto_reap();
            test_mt_slab_exit_handoff();
            test_mt_slab_short_lived_bounded(300);
            test_mt_slab_partial_trim_race();
            test_mt_trim_epoch_and_allocator_stats();
            test_mt_slab_thread_owned_pages();
            test_mt_allocator_stats_concurrent_race();
            if (with_slab) {
                test_slab_dirty_skip_and_readvise();
                test_slab_stage_preserves_lifo();
                test_slab_trim_thread();
            }
            test_mt_slab_trim_adversarial_stress();
            return 0;
        } else if (strcmp(argv[i], "--slab-subpage") == 0) {
            test_slab_live_stats();
            test_allocator_slab_sample();
            test_slab_mtu();
            test_slab_subpage_reclaim();
            test_slab_dirty_skip_and_readvise();
            test_slab_stage_preserves_lifo();
            test_slab_trim_thread();
            test_slab_mtu_remote();
            return 0;
        } else if (strcmp(argv[i], "--trim-unlocked") == 0) {
            test_mt_trim_unlocked_syscalls_stress();
            test_mt_slab_trim_adversarial_stress();
            return 0;
        } else if (strcmp(argv[i], "--slab-thp") == 0) {
            test_slab_thp();
            return 0;
        } else if (strcmp(argv[i], "--slab-thp-rlimit") == 0) {
            test_slab_thp_rlimit();
            return 0;
        } else if (strcmp(argv[i], "--slab-short-lived") == 0) {
            test_mt_slab_short_lived_bounded(10000);
            return 0;
        } else if (strcmp(argv[i], "--tp-cache") == 0) {
            test_tp_cache_st_to_mt();
            return 0;
        } else if (strcmp(argv[i], "--darwin-tsd") == 0) {
            test_darwin_tsd_st_to_mt();
            return 0;
        } else if (strcmp(argv[i], "--slab-compact") == 0) {
            test_slab_remote_bounded_pop(0);
            test_slab_most_full_first_compaction(0);
            return 0;
        } else if (strcmp(argv[i], "--slab-compact-report") == 0) {
            test_slab_remote_bounded_pop(1);
            test_slab_most_full_first_compaction(1);
            return 0;
        } else if (strcmp(argv[i], "--immortal-ascii-mt") == 0) {
            return test_immortal_ascii_mt();
#ifdef PION_TEST_IMMORTAL_ASCII_HOOK
        } else if (strcmp(argv[i], "--immortal-ascii-state1-fallback") == 0) {
            return test_immortal_ascii_state1_fallback();
#endif
        } else if (strcmp(argv[i], "--utf8-proc-echo") == 0 && i + 2 < argc) {
            return run_utf8_proc_echo(argc, argv);
        } else if (strcmp(argv[i], "--st-frozen-recycle") == 0) {
            test_st_fresh_frozen_and_local_recycle();
            return 0;
        } else if (strcmp(argv[i], "--hooks-only") == 0) {
#ifdef PION_TEST_SCOPE_REAP_HOOK
            /* Run every hook-gated test reachable from main() (starting with
             * the ST recycle precondition while pion_mt_flag == 0). Sub-modes
             * --scope-reap, --chan-gaps, --slab-subpage, --immortal-ascii-mt,
             * and --immortal-ascii-state1-fallback run in their own processes. */
            test_st_fresh_frozen_and_local_recycle();
            test_mt_scope_auto_reap();
            test_mt_slab_exit_handoff();
            test_mt_slab_short_lived_bounded(300);
            test_mt_slab_partial_page_trim(0);
            rt_expect_child("limit_tid", "tid exhausted");
            rt_run_children(argv[0], 1);
            test_zero_copy_fs_read_and_chan_closed(argc, argv);
            test_mt_slab_thread_owned_pages();
            test_darwin_tsd_body(0);
            test_mt_destroy_free_slow_epoch_flush();
            test_mt_auto_trim_bounded_without_manual_trim();
            test_auto_trim_live_heap_geometric_backoff();
            test_auto_trim_sparse_pinned_bounded();
            test_mt_trim_unlocked_syscalls_stress();
            test_mt_slab_trim_adversarial_stress();
            return 0;
#else
            fprintf(stderr, "FAIL: --hooks-only requires -DPION_TEST_SCOPE_REAP_HOOK\n");
            return 1;
#endif
#ifdef _WIN32
        } else if (strcmp(argv[i], "--win-exec-hold") == 0 && i + 2 < argc) {
            win_touch_file(argv[i + 1]);
            for (int k = 0; k < 2000; k++) {
                if (GetFileAttributesA(argv[i + 2]) != INVALID_FILE_ATTRIBUTES) return 0;
                Sleep(2);
            }
            return 2;
#endif
        }
    }

    test_st_fresh_frozen_and_local_recycle();
    test_tl_st();
    test_biased_rc_and_immortal();
    test_rc_batch_mask_phase("st");
    test_alloc_uninit();
    test_box_ctors();
    test_box_spec_stubs("st");
    test_rc_slot_set();
    test_string_and_strbuf();
    test_immortal_empty_and_ascii_strs();
    test_short_str_and_hash_edges();
    test_stdlib_string_bytes_math();
    test_array_and_map();
    test_map_new_cap();
    test_arr_ergonomics_and_double_to_str();
    test_slab_48b_and_arr_growth();
    test_arr_inline_storage();
    test_map_try_get_and_100k();
    test_sha256();
    test_world(argc, argv);
#ifndef _WIN32
    test_stdin_after_exit(); /* before anything reads a line */
#endif
    test_p22a_systems_io(argc, argv);
    test_utf8_paths_and_embedded_nul(argc, argv);
    test_utf8_proc_exec(argc, argv);
    test_fs_tristate_strict(argc, argv);
    test_fs_lstat_kind();
    test_cli_uname_sm();
    test_fs_mkdir_excl_status();
    test_cli_parallel_helpers();
    test_ffi_ptr_and_cstr();
    test_str_to_double();
    test_p57b_hot_str_and_split();
    test_p61b_map_hint_hit_miss_aba();
    test_p71c_hashdos_bit63_noncollision();
    test_w1_string_span_map_entry();
    test_cli_bounded_line_io();
    test_st_slab_parent_first_reuse();
    test_st_rc_in_drop();
    test_st_frozen_array_med_trim_drop();
    test_st_med32k_cache_cap();
    test_st_med_mmap_tiers();
    test_st_med_chunk_tiers();
    test_st_med_zero_reuse();
    test_mutex_try_lock("st");
#ifdef __APPLE__
    test_darwin_sleep_ms_no_fd_leak();
#endif

    test_st_deferred_immortal_setup();
    test_st_frozen_slab_recycle();
    test_st_deferred_immortal_verify_mt();
    test_closure_freeze_and_immortalize();
    test_deep_freeze_and_immortalize();
    test_mt_shared_rc();
    test_mt_box_ctors();
    test_box_spec_stubs("mt");
    test_tl_mt();
    test_rc_batch_mask_phase("mt");
    test_mt_channel_10k();
    test_mt_channel_handoff_stress();
    test_mt_mutex_and_atomic();
    test_mt_mutex_deep_containers();
    test_mt_rc_slot_set();
    test_mt_immortalize_race();
    test_mt_immortalize_readers();
    test_mt_arr_inline_mutex();
    test_mt_mutex_set_owner_safety();
    test_mt_nested_scope();
    test_mt_spawn_stack_8mib();
    test_fs_lock_blocking();
    test_cli_proc_slots();
    test_mt_cli_next_seq();
    test_mt_slab_stress();
    test_med_cache_and_mt_frozen();
    test_mt_med_chunk_cross_free();
    test_mt_mixed_slab_recycle();
    test_mt_world_exec(argc, argv);
#ifndef _WIN32
    test_mt_exec_capture_no_fd_leak(argc, argv);
#else
    test_win_mt_fs_write_rename_with_exec(argc, argv);
    test_win_mt_file_share_delete(argc, argv);
#endif
    test_tcp_loopback_mt(argc, argv);
    test_event_loop_nb(argc, argv);
    test_mt_chan_try_and_timeout();
    test_chan_try_send();
    test_chan_try_drain();
    test_chan_fast_edges();
    test_mt_scope_auto_reap();
    test_mt_poll_wakeup_and_tcp_half_close(argc, argv);
    test_mt_deep_freeze_and_tls_hotpaths();
    test_mt_set_tid();
    test_mt_rc_in_drop();
    test_mt_mutex_try_lock();
    test_w4_slab_raw_realloc_tiers();
    test_w3_rt_refactors(argc, argv);
    test_mt_slab_exit_handoff();
    test_mt_slab_short_lived_bounded(300);
    test_mt_slab_partial_page_trim(0);
    test_mt_slab_partial_trim_race();
    test_large_vm_reclaim_and_mt(argc, argv);
    test_bytes_new_zero_page_and_dirty_recycle();
    test_arr_new_zero_flag();
    test_map_nostate_and_edges();
    test_mt_local_map_hint();
    test_mt_arr_drop_map_hint_sibling_finalizer();
    test_mt_map_hint_task_switch();
    test_mt_ctx_opt_box_and_leaf_dec();
    test_child_checks(argv[0]);
    test_rc_owner_strbuf_take();
    test_zero_copy_fs_read_and_chan_closed(argc, argv);
    test_mt_trim_epoch_and_allocator_stats();
    test_mt_slab_thread_owned_pages();
    test_mt_allocator_stats_concurrent_race();
    test_allocator_live_and_large_stats();
    test_allocator_slab_sample();
    test_mt_tp_cache_churn();
    test_tp_cache_exit_alloc_and_foreign();
    test_darwin_tsd_body(0);
    test_slab_remote_bounded_pop(0);
    test_slab_most_full_first_compaction(0);
    test_mt_destroy_free_slow_epoch_flush();
    test_mt_auto_trim_bounded_without_manual_trim();
    test_auto_trim_live_heap_geometric_backoff();
    test_auto_trim_sparse_pinned_bounded();
    test_mt_main_thread_doorbell_flush();
    test_mt_doorbell_concurrent_trim_stress();
    test_mt_parent_drop_concurrent_trim();
    test_mt_trim_unlocked_syscalls_stress();
    test_mt_slab_trim_adversarial_stress();
    test_budget_counters_stub();
    test_join_replace_presum();
#ifndef _WIN32
    test_print_line_single_write();
    test_panic_hook();
#else
    test_win_ephemeral_port_wrap_65534(argc, argv);
#endif

    if (run_bench) {
        run_slab_bench("mt");
        run_multicore_bench();
    }

    assert(pion_mt_flag && g_deferred_imm_arr);
    pion_destroy_obj(g_deferred_imm_arr);
    g_deferred_imm_arr = NULL;
    printf("ALL RUNTIME TESTS PASSED\n");
    return 0;
}
