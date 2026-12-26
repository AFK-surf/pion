/* Standalone C11 test for optional PION_RT_MALLOC / PION_RT_CALLOC /
 * PION_RT_REALLOC / PION_RT_FREE allocator hooks in runtime/pion_rt.c.
 *
 * Compiled twice by scripts/test-runtime.sh / scripts/test-linux.sh:
 *   1. With `-DPION_RT_ALLOC_HEADER="test_alloc_hooks.h" -DPION_RT_MALLOC=...`
 *      tagging every runtime-owned allocation with a 16-byte magic header so
 *      any mismatch between libc and custom allocator aborts immediately,
 *      while verifying FFI `pion_ptr_alloc`/`pion_ptr_free` stay on libc.
 *   2. Negative compile-time check: overriding only one macro must fail `#error`.
 */
#include "test_alloc_hooks.h"
#include "pion_rt.h"

#include <assert.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define HOOK_MAGIC 0x50494F4E484F4F4BULL /* "PIONHOOK" */

typedef struct {
    uint64_t magic;
    size_t size;
} HookHdr;

static _Atomic uint64_t g_hook_malloc_cnt = 0;
static _Atomic uint64_t g_hook_calloc_cnt = 0;
static _Atomic uint64_t g_hook_realloc_cnt = 0;
static _Atomic uint64_t g_hook_free_cnt = 0;

void *pion_test_hook_malloc(size_t sz) {
    atomic_fetch_add_explicit(&g_hook_malloc_cnt, 1, memory_order_relaxed);
    size_t ask = sz > 0 ? sz : 1u;
    HookHdr *h = (HookHdr *)malloc(sizeof(HookHdr) + ask);
    if (!h) return NULL;
    h->magic = HOOK_MAGIC;
    h->size = sz;
    return (void *)(h + 1);
}

void *pion_test_hook_calloc(size_t n, size_t sz) {
    atomic_fetch_add_explicit(&g_hook_calloc_cnt, 1, memory_order_relaxed);
    if (sz != 0 && n > (SIZE_MAX - sizeof(HookHdr)) / sz) return NULL;
    size_t total = n * sz;
    size_t ask = total > 0 ? total : 1u;
    HookHdr *h = (HookHdr *)calloc(1u, sizeof(HookHdr) + ask);
    if (!h) return NULL;
    h->magic = HOOK_MAGIC;
    h->size = total;
    return (void *)(h + 1);
}

void *pion_test_hook_realloc(void *ptr, size_t sz) {
    atomic_fetch_add_explicit(&g_hook_realloc_cnt, 1, memory_order_relaxed);
    if (!ptr) {
        size_t ask = sz > 0 ? sz : 1u;
        HookHdr *h = (HookHdr *)malloc(sizeof(HookHdr) + ask);
        if (!h) return NULL;
        h->magic = HOOK_MAGIC;
        h->size = sz;
        return (void *)(h + 1);
    }
    HookHdr *old_h = ((HookHdr *)ptr) - 1;
    if (old_h->magic != HOOK_MAGIC) {
        fprintf(stderr, "FAIL: hook_realloc received non-hook pointer %p!\n", ptr);
        abort();
    }
    size_t ask = sz > 0 ? sz : 1u;
    HookHdr *new_h = (HookHdr *)realloc(old_h, sizeof(HookHdr) + ask);
    if (!new_h) return NULL;
    new_h->magic = HOOK_MAGIC;
    new_h->size = sz;
    return (void *)(new_h + 1);
}

void pion_test_hook_free(void *ptr) {
    if (!ptr) return;
    atomic_fetch_add_explicit(&g_hook_free_cnt, 1, memory_order_relaxed);
    HookHdr *h = ((HookHdr *)ptr) - 1;
    if (h->magic != HOOK_MAGIC) {
        fprintf(stderr, "FAIL: hook_free received non-hook (libc?) pointer %p!\n", ptr);
        abort();
    }
    h->magic = 0;
    free(h);
}

/* Deep chain to exercise pion_drop_worklist realloc + free (>64 depth) */
typedef struct {
    void *next;
} HookNode;

static void hook_node_drop(void *payload) {
    HookNode *n = (HookNode *)payload;
    if (n->next) pion_rc_dec(n->next);
}

/* Worker for MT scope + TLS slab calloc + Channel growth + thread cleanup */
typedef struct {
    void *ch;
    int id;
} WorkerEnv;

static void worker_env_drop(void *payload) {
    WorkerEnv *e = (WorkerEnv *)payload;
    if (e->ch) pion_rc_dec(e->ch);
}

static void worker_fn(void *env) {
    WorkerEnv *e = (WorkerEnv *)env;
    /* Allocate small/medium/large objects on worker thread to trigger TLS PionSlabTLS calloc + cleanup */
    for (int i = 0; i < 64; i++) {
        void *s = pion_int_to_str((int64_t)(e->id * 1000 + i));
        pion_chan_send(e->ch, (int64_t)(uintptr_t)s);
        pion_rc_dec(s);
    }
    void *med = pion_alloc(4096, PION_TAG_STRUCT, NULL);
    pion_rc_dec(med);
    void *big = pion_alloc(300000, PION_TAG_STRUCT, NULL);
    pion_rc_dec(big);
}

int main(int argc, char **argv) {
    void *w = pion_world_init(argc, argv);

    /* 1. Slab, medium, and >256KB large RC allocations */
    void *small_obj = pion_alloc(32, PION_TAG_STRUCT, NULL);
    void *med_obj = pion_alloc(8192, PION_TAG_STRUCT, NULL);
    void *large_obj = pion_alloc(300000, PION_TAG_STRUCT, NULL);
    pion_rc_dec(small_obj);
    uint64_t free_before_trim = atomic_load(&g_hook_free_cnt);
    pion_rc_dec(med_obj);
    /* The medium block is released through the override either directly
     * (ASan) or when trim drains the cache. */
    pion_rt_trim();
    assert(atomic_load(&g_hook_free_cnt) > free_before_trim);
    pion_rc_dec(large_obj);

    /* 2. Array and StringBuilder growth past PION_MED_MAX_BYTES (256 KiB -> 512 KiB -> 1 MiB PION_RT_REALLOC) */
    uint64_t r_arr_before = atomic_load(&g_hook_realloc_cnt);
    void *arr = pion_arr_new(8, 0);
    for (int64_t i = 0; i < 65537; i++) {
        pion_arr_push(arr, i);
    }
    assert(pion_arr_len(arr) == 65537);
    assert(pion_arr_get(arr, 65536) == 65536);
    assert(atomic_load(&g_hook_realloc_cnt) > r_arr_before);
    pion_rc_dec(arr);

    uint64_t r_sb_before = atomic_load(&g_hook_realloc_cnt);
    void *sb = pion_strbuf_new(32);
    void *chunk = pion_str_from_cstr("0123456789abcdef", 16);
    for (int i = 0; i < 40000; i++) {
        pion_strbuf_push_str(sb, chunk);
    }
    void *big_str = pion_strbuf_to_str(sb);
    assert(pion_str_len(big_str) == 640000);
    assert(atomic_load(&g_hook_realloc_cnt) > r_sb_before);
    pion_rc_dec(big_str);
    pion_rc_dec(chunk);
    pion_rc_dec(sb);

    /* 3. Deep drop queue (>64 depth -> pion_drop_worklist PION_RT_REALLOC + PION_RT_FREE) */
    uint64_t r_drop_before = atomic_load(&g_hook_realloc_cnt);
    void *head = NULL;
    for (int i = 0; i < 256; i++) {
        HookNode *n = (HookNode *)pion_alloc(sizeof(HookNode), PION_TAG_STRUCT, hook_node_drop);
        n->next = head;
        head = n;
    }
    pion_rc_dec(head);
    assert(atomic_load(&g_hook_realloc_cnt) > r_drop_before);

    /* 4. Map allocation, rehash, and drop */
    void *m = pion_map_new(0);
    for (int i = 0; i < 128; i++) {
        void *k = pion_int_to_str(i);
        pion_map_set(m, k, (int64_t)i * 7);
        pion_rc_dec(k);
    }
    assert(pion_map_len(m) == 128);
    pion_rc_dec(m);

    /* 4b. Large Bytes::new (> PION_MED_MAX_BYTES) MUST route through PION_RT_CALLOC
     * rather than malloc + eager memset, returning zeroed memory and freeing via PION_RT_FREE. */
    uint64_t c_bytes_before = atomic_load(&g_hook_calloc_cnt);
    uint64_t f_bytes_before = atomic_load(&g_hook_free_cnt);
    void *big_b = pion_bytes_new(300000);
    assert(pion_bytes_len(big_b) == 300000);
    assert(atomic_load(&g_hook_calloc_cnt) > c_bytes_before);
    assert(pion_bytes_get(big_b, 0) == 0);
    assert(pion_bytes_get(big_b, 150000) == 0);
    assert(pion_bytes_get(big_b, 299999) == 0);
    pion_bytes_set(big_b, 0, 0x42);
    pion_bytes_set(big_b, 299999, 0x99);
    assert(pion_bytes_get(big_b, 0) == 0x42);
    assert(pion_bytes_get(big_b, 299999) == 0x99);
    pion_rc_dec(big_b);
    assert(atomic_load(&g_hook_free_cnt) > f_bytes_before);

    /* 5. Multithreaded scope + spawn + Channel (triggers TLS calloc + channel grow + cleanup) */
    void *ch = pion_chan_new(0, 1);
    void *sc = pion_scope_begin();
    for (int t = 0; t < 2; t++) {
        WorkerEnv *env = (WorkerEnv *)pion_alloc(sizeof(WorkerEnv), PION_TAG_STRUCT, worker_env_drop);
        pion_rc_inc(ch);
        env->ch = ch;
        env->id = t;
        pion_scope_spawn(sc, worker_fn, env);
        pion_rc_dec(env);
    }
    pion_scope_end(sc);
    pion_chan_close(ch);
    int recv_cnt = 0;
    for (;;) {
        int64_t v = 0;
        if (!pion_chan_recv(ch, &v)) break;
        pion_rc_dec((void *)(uintptr_t)v);
        recv_cnt++;
    }
    assert(recv_cnt == 128);
    pion_rc_dec(ch);

    /* 6. pion_world_fs_read (String path transfers pre-allocated PionHeader to RC heap!) */
    if (argc > 0 && argv[0] && argv[0][0] != '\0') {
        void *self_path = pion_str_from_cstr(argv[0], (int64_t)strlen(argv[0]));
        int32_t ok = 0;
        void *fs_str = pion_world_fs_read(w, self_path, &ok);
        assert(ok == 1 && pion_str_len(fs_str) > 0);
        pion_rc_dec(fs_str);
        int32_t ok_b = 0;
        void *fs_bytes = pion_world_fs_read_bytes(w, self_path, &ok_b);
        assert(ok_b == 1 && pion_bytes_len(fs_bytes) > 0);
        pion_rc_dec(fs_bytes);
        pion_rc_dec(self_path);
    }

    /* 7. FFI boundary isolation: pion_ptr_alloc / pion_ptr_free MUST stay on libc */
    uint64_t m0 = atomic_load(&g_hook_malloc_cnt);
    uint64_t c0 = atomic_load(&g_hook_calloc_cnt);
    uint64_t r0 = atomic_load(&g_hook_realloc_cnt);
    uint64_t f0 = atomic_load(&g_hook_free_cnt);

    void *ffi_p = pion_ptr_alloc(128);
    assert(ffi_p != NULL);
    for (int i = 0; i < 128; i++) assert(((unsigned char *)ffi_p)[i] == 0);
    pion_ptr_free(ffi_p);

    /* Host libc malloc -> pion_ptr_free (would abort if pion_ptr_free called hook_free!) */
    void *libc_p = malloc(64);
    assert(libc_p != NULL);
    memset(libc_p, 0xAB, 64);
    pion_ptr_free(libc_p);

    /* pion_ptr_alloc -> host libc free */
    void *ffi_p2 = pion_ptr_alloc(64);
    assert(ffi_p2 != NULL);
    free(ffi_p2);

    assert(atomic_load(&g_hook_malloc_cnt) == m0);
    assert(atomic_load(&g_hook_calloc_cnt) == c0);
    assert(atomic_load(&g_hook_realloc_cnt) == r0);
    assert(atomic_load(&g_hook_free_cnt) == f0);

    /* Verify all 4 custom allocator hooks were genuinely exercised by runtime internals.
     * Note: under ASan, PION_USE_SLAB is 0 so PionSlabTLS (the POSIX PION_RT_CALLOC site)
     * is compiled out; assert calloc on slab-enabled builds. */
    assert(m0 > 0);
#if defined(__SANITIZE_ADDRESS__)
#define PION_TEST_HAS_ASAN 1
#elif defined(__has_feature)
#if __has_feature(address_sanitizer)
#define PION_TEST_HAS_ASAN 1
#else
#define PION_TEST_HAS_ASAN 0
#endif
#else
#define PION_TEST_HAS_ASAN 0
#endif
#if !PION_TEST_HAS_ASAN
    assert(c0 > 0);
#endif
    assert(r0 > 0);
    assert(f0 > 0);

    pion_rc_dec(w);
    printf("[PASS] test_alloc_hooks: malloc=%llu calloc=%llu realloc=%llu free=%llu (FFI pion_ptr_* isolated on libc)\n",
           (unsigned long long)m0, (unsigned long long)c0,
           (unsigned long long)r0, (unsigned long long)f0);
    return 0;
}
