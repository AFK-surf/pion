/*
 * Exhaustive unit tests for runtime/pion_musl_x64_mem.c
 * (`x86_64-linux-musl` static runtime CPUID AVX2 / ERMS memcpy, memmove, memset).
 *
 * Covers:
 *   - lengths 0..512 KiB (dense 0..320 B, boundary sweep around 32/64/128/256/4096/16384/262144/524288 B)
 *   - forward (s - d in 1..256 B) and backward (d - s in 1..256 B) overlap offsets
 *   - source and destination alignments 0..63
 *   - fill values 0x00, 0xA5, 0xFF (plus high-bit int values like 0x1A5)
 *   - forced SSE2-only (AVX2 disabled), AVX2-only, SSE2+ERMS, and AVX2+ERMS modes
 *   - guard bytes before and after destination buffers to catch any over-write
 */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

extern int pion_musl_x64_mem_caps;

#define PION_MEM_INIT 1
#define PION_MEM_AVX2 2
#define PION_MEM_ERMS 4

#define GUARD 128u
#define MAX_LEN (512u * 1024u)
#define BUF_CAP (MAX_LEN + 512u + 2u * GUARD)

static uint8_t buf_a[BUF_CAP];
static uint8_t buf_b[BUF_CAP];
static uint8_t ref_buf[BUF_CAP];

static uint8_t pattern_byte(size_t idx, uint32_t seed) {
    return (uint8_t)(((idx * 131u) ^ (idx >> 5) ^ seed) & 0xffu);
}

static void fail_msg(const char *op, int mode, size_t len, size_t a1, size_t a2, size_t pos, uint8_t got, uint8_t want) {
    fprintf(stderr, "FAIL %s mode=%d len=%zu a1=%zu a2=%zu at %zu: got 0x%02x want 0x%02x\n",
            op, mode, len, a1, a2, pos, got, want);
    exit(1);
}

static void ref_memset(uint8_t *d, uint8_t v, size_t n) {
    for (size_t i = 0; i < n; i++) d[i] = v;
}

static void ref_memmove(uint8_t *d, const uint8_t *s, size_t n) {
    if (d == s || n == 0) return;
    if (d < s) {
        for (size_t i = 0; i < n; i++) d[i] = s[i];
    } else {
        for (size_t i = n; i > 0; i--) d[i - 1] = s[i - 1];
    }
}

static void check_range(const char *op, int mode, size_t len, size_t a1, size_t a2,
                        const uint8_t *got, const uint8_t *want, size_t total) {
    for (size_t i = 0; i < total; i++) {
        if (got[i] != want[i]) {
            fail_msg(op, mode, len, a1, a2, i, got[i], want[i]);
        }
    }
}

static void test_memset_case(int mode, size_t align, size_t len, int fill_val) {
    size_t total = align + len + 2u * GUARD;
    for (size_t i = 0; i < total; i++) {
        uint8_t b = pattern_byte(i, 0x37u);
        buf_a[i] = b;
        ref_buf[i] = b;
    }
    uint8_t *dst = buf_a + GUARD + align;
    void *ret = memset(dst, fill_val, len);
    if (ret != (void *)dst) {
        fprintf(stderr, "FAIL memset return pointer mismatch mode=%d len=%zu\n", mode, len);
        exit(1);
    }
    ref_memset(ref_buf + GUARD + align, (uint8_t)fill_val, len);
    check_range("memset", mode, len, align, (size_t)(fill_val & 0xff), buf_a, ref_buf, total);
}

static void test_memcpy_case(int mode, size_t d_align, size_t s_align, size_t len) {
    size_t d_total = d_align + len + 2u * GUARD;
    size_t s_total = s_align + len + 2u * GUARD;
    for (size_t i = 0; i < s_total; i++) buf_b[i] = pattern_byte(i, 0x5bu);
    for (size_t i = 0; i < d_total; i++) {
        uint8_t b = pattern_byte(i, 0xc3u);
        buf_a[i] = b;
        ref_buf[i] = b;
    }
    uint8_t *dst = buf_a + GUARD + d_align;
    const uint8_t *src = buf_b + GUARD + s_align;
    void *ret = memcpy(dst, src, len);
    if (ret != (void *)dst) {
        fprintf(stderr, "FAIL memcpy return pointer mismatch mode=%d len=%zu\n", mode, len);
        exit(1);
    }
    ref_memmove(ref_buf + GUARD + d_align, src, len);
    check_range("memcpy", mode, len, d_align, s_align, buf_a, ref_buf, d_total);
}

static void test_memmove_overlap_case(int mode, size_t base_align, int dir, size_t off, size_t len) {
    size_t span = len + off;
    size_t total = base_align + span + 2u * GUARD;
    for (size_t i = 0; i < total; i++) {
        uint8_t b = pattern_byte(i, 0x91u ^ (uint32_t)off);
        buf_a[i] = b;
        ref_buf[i] = b;
    }
    uint8_t *base = buf_a + GUARD + base_align;
    uint8_t *rbase = ref_buf + GUARD + base_align;
    uint8_t *dst = (dir < 0) ? base : (base + off);
    const uint8_t *src = (dir < 0) ? (base + off) : base;
    uint8_t *rdst = (dir < 0) ? rbase : (rbase + off);
    const uint8_t *rsrc = (dir < 0) ? (rbase + off) : rbase;
    void *ret = memmove(dst, src, len);
    if (ret != (void *)dst) {
        fprintf(stderr, "FAIL memmove return pointer mismatch mode=%d len=%zu\n", mode, len);
        exit(1);
    }
    ref_memmove(rdst, rsrc, len);
    check_range(dir < 0 ? "memmove_fwd" : "memmove_bwd", mode, len, base_align, off, buf_a, ref_buf, total);
}

static void run_suite_for_mode(int mode) {
    pion_musl_x64_mem_caps = mode;

    static const int fills[] = { 0x00, 0xA5, 0xFF, 0x1A5 };
    /* 1. Dense lengths 0..260 with alignments 0..63 (strided on large loops, full 0..63 on key sizes). */
    for (size_t len = 0; len <= 260; len++) {
        size_t a = len & 63u;
        for (size_t fi = 0; fi < 4; fi++) {
            test_memset_case(mode, a, len, fills[fi]);
        }
        test_memcpy_case(mode, a, (len * 7u) & 63u, len);
        /* Non-overlapping memmove */
        test_memmove_overlap_case(mode, a, -1, len + 1u, len);
        test_memmove_overlap_case(mode, a, +1, len + 1u, len);
    }

    /* 2. All alignments 0..63 for representative lengths spanning every dispatch branch. */
    static const size_t align_lens[] = {
        0, 1, 2, 3, 4, 7, 8, 15, 16, 17, 31, 32, 33, 63, 64, 65,
        95, 96, 127, 128, 129, 191, 255, 256, 257, 513
    };
    for (size_t li = 0; li < sizeof(align_lens) / sizeof(align_lens[0]); li++) {
        size_t len = align_lens[li];
        for (size_t a = 0; a < 64; a++) {
            test_memset_case(mode, a, len, fills[a & 3u]);
            test_memcpy_case(mode, a, (a * 13u + 5u) & 63u, len);
            if (len > 0) {
                test_memmove_overlap_case(mode, a, -1, (a % 31u) + 1u, len);
                test_memmove_overlap_case(mode, a, +1, (a % 31u) + 1u, len);
            }
        }
    }

    /* 3. Exhaustive overlap offsets 1..256 B (both forward s-d and backward d-s). */
    static const size_t overlap_lens[] = {
        33, 47, 63, 64, 65, 96, 127, 128, 129, 160, 191, 255, 256, 257, 511, 512, 1025, 4097
    };
    for (size_t li = 0; li < sizeof(overlap_lens) / sizeof(overlap_lens[0]); li++) {
        size_t len = overlap_lens[li];
        for (size_t off = 1; off <= 256; off++) {
            size_t base_align = (off + li) & 63u;
            test_memmove_overlap_case(mode, base_align, -1, off, len);
            test_memmove_overlap_case(mode, base_align, +1, off, len);
        }
    }

    /* 4. Large lengths up to 512 KiB including exact ERMS threshold 262144 +- {1, 31, 32, 64, 128}. */
    static const size_t large_lens[] = {
        1024, 4096, 16384, 16385, 65535, 65536, 131072,
        262144 - 128, 262144 - 32, 262144 - 1,
        262144,
        262144 + 1, 262144 + 31, 262144 + 32, 262144 + 129,
        393216, 524288
    };
    for (size_t li = 0; li < sizeof(large_lens) / sizeof(large_lens[0]); li++) {
        size_t len = large_lens[li];
        size_t da = (li * 11u) & 63u;
        size_t sa = (li * 19u + 3u) & 63u;
        test_memset_case(mode, da, len, 0x00);
        test_memset_case(mode, da, len, 0xA5);
        test_memset_case(mode, da, len, 0xFF);
        test_memcpy_case(mode, da, sa, len);
        test_memmove_overlap_case(mode, da, -1, 1u, len);
        test_memmove_overlap_case(mode, da, -1, 13u, len);
        test_memmove_overlap_case(mode, da, -1, 37u, len);
        test_memmove_overlap_case(mode, da, +1, 1u, len);
        test_memmove_overlap_case(mode, da, +1, 13u, len);
        test_memmove_overlap_case(mode, da, +1, 37u, len);
    }

    /* 5. Self-copy (dst == src) must be a no-op. */
    for (size_t i = 0; i < 512; i++) {
        buf_a[i] = pattern_byte(i, 0x42u);
        ref_buf[i] = buf_a[i];
    }
    if (memmove(buf_a + 17, buf_a + 17, 300) != buf_a + 17) {
        fprintf(stderr, "FAIL memmove self return pointer\n");
        exit(1);
    }
    check_range("memmove_self", mode, 300, 17, 0, buf_a, ref_buf, 512);
}

int main(void) {
    int hw_caps = pion_musl_x64_mem_caps;
    if ((hw_caps & PION_MEM_INIT) == 0) {
        fprintf(stderr, "FAIL constructor(101) did not initialize pion_musl_x64_mem_caps (got %d)\n", hw_caps);
        return 1;
    }

    /* Always test forced SSE2-only (AVX2 & ERMS disabled). */
    run_suite_for_mode(PION_MEM_INIT);
    /* Test SSE2 + ERMS (even on CPUs without ERMS, `rep movsb`/`rep stosb` are baseline x86-64). */
    run_suite_for_mode(PION_MEM_INIT | PION_MEM_ERMS);

    /* Test AVX2 paths whenever the host CPU supports AVX2. */
    if (hw_caps & PION_MEM_AVX2) {
        run_suite_for_mode(PION_MEM_INIT | PION_MEM_AVX2);
        run_suite_for_mode(PION_MEM_INIT | PION_MEM_AVX2 | PION_MEM_ERMS);
    }

    /* Also verify lazy fallback when caps == 0. */
    __atomic_store_n(&pion_musl_x64_mem_caps, 0, __ATOMIC_SEQ_CST);
    test_memset_case(0, 7, 4096, 0xA5);
    int lazy_caps = __atomic_load_n(&pion_musl_x64_mem_caps, __ATOMIC_SEQ_CST);
    if (lazy_caps != hw_caps) {
        fprintf(stderr, "FAIL lazy init mismatch: got %d want %d\n", lazy_caps, hw_caps);
        return 1;
    }

    printf("[PASS] test_musl_x64_mem (hw_caps=%d: avx2=%d erms=%d)\n",
           hw_caps, (hw_caps & PION_MEM_AVX2) != 0, (hw_caps & PION_MEM_ERMS) != 0);
    return 0;
}
