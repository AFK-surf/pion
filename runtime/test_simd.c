/*
 * Exhaustive differential test for `runtime/pion_simd.c` against the exact
 * Track W1-B integer specification (`compiler/src/core/simd_rgba8.pion`).
 */
#include "pion_rt.h"

#include <assert.h>
#include <setjmp.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

extern void pion_simd_fill_rgba8(void *dst, int32_t d_off, int32_t n, uint32_t rgba);
extern void pion_simd_over_solid_rgba8(void *dst, int32_t d_off, int32_t n, uint32_t rgba);
extern void pion_simd_over_rgba8(void *dst, int32_t d_off, void *src, int32_t s_off, int32_t n);
extern void pion_simd_over_solid_mask_rgba8(void *dst, int32_t d_off, void *mask, int32_t m_off, int32_t n, uint32_t rgba);
extern void pion_simd_over_mask_rgba8(void *dst, int32_t d_off, void *src, int32_t s_off, void *mask, int32_t m_off, int32_t n);

static jmp_buf g_oob_jmp;
static volatile int g_oob_armed = 0;
static volatile int64_t g_oob_idx = 0;
static volatile int64_t g_oob_len = 0;

void pion_panic_oob(int64_t idx, int64_t len) {
    if (g_oob_armed) {
        g_oob_idx = idx;
        g_oob_len = len;
        g_oob_armed = 0;
        longjmp(g_oob_jmp, 1);
    }
    fprintf(stderr, "UNEXPECTED pion_panic_oob(%lld, %lld)\n", (long long)idx, (long long)len);
    abort();
}

static uint32_t rng_next(uint32_t *s) {
    uint32_t x = *s;
    x ^= x << 13;
    x ^= x >> 17;
    x ^= x << 5;
    *s = x;
    return x;
}

static uint8_t ref_D(uint32_t v) {
    return (uint8_t)((((v & 0xFFFFu) + 255u) & 0xFFFFu) >> 8);
}

static void ref_fill(uint8_t *dst, int n, uint32_t rgba) {
    for (int i = 0; i < n; i++) {
        dst[i * 4 + 0] = (uint8_t)(rgba & 255u);
        dst[i * 4 + 1] = (uint8_t)((rgba >> 8) & 255u);
        dst[i * 4 + 2] = (uint8_t)((rgba >> 16) & 255u);
        dst[i * 4 + 3] = (uint8_t)((rgba >> 24) & 255u);
    }
}

static void ref_over_solid(uint8_t *dst, int n, uint32_t rgba) {
    uint32_t s[4] = { rgba & 255u, (rgba >> 8) & 255u, (rgba >> 16) & 255u, (rgba >> 24) & 255u };
    uint32_t inv_a = 255u - s[3];
    for (int i = 0; i < n; i++) {
        for (int c = 0; c < 4; c++) {
            dst[i * 4 + c] = (uint8_t)((s[c] + ref_D(dst[i * 4 + c] * inv_a)) & 255u);
        }
    }
}

static void ref_over(uint8_t *dst, const uint8_t *src, int n) {
    for (int i = 0; i < n; i++) {
        uint32_t inv_a = 255u - src[i * 4 + 3];
        for (int c = 0; c < 4; c++) {
            dst[i * 4 + c] = (uint8_t)((src[i * 4 + c] + ref_D(dst[i * 4 + c] * inv_a)) & 255u);
        }
    }
}

static void ref_over_solid_mask(uint8_t *dst, const uint8_t *mask, int n, uint32_t rgba) {
    uint32_t s[4] = { rgba & 255u, (rgba >> 8) & 255u, (rgba >> 16) & 255u, (rgba >> 24) & 255u };
    for (int i = 0; i < n; i++) {
        uint32_t mv = mask[i];
        uint32_t k = 255u - ref_D(s[3] * mv);
        for (int c = 0; c < 4; c++) {
            dst[i * 4 + c] = ref_D(dst[i * 4 + c] * k + s[c] * mv);
        }
    }
}

static void ref_over_mask(uint8_t *dst, const uint8_t *src, const uint8_t *mask, int n) {
    for (int i = 0; i < n; i++) {
        uint32_t mv = mask[i];
        uint32_t k = 255u - ref_D(src[i * 4 + 3] * mv);
        for (int c = 0; c < 4; c++) {
            dst[i * 4 + c] = ref_D(dst[i * 4 + c] * k + src[i * 4 + c] * mv);
        }
    }
}

static PionArray make_arr(uint8_t *buf, int64_t len, int32_t stride) {
    PionArray a;
    a.len = len;
    a.cap = len;
    a.elem_is_obj = 0;
    a.elem_stride = stride;
    a.data = (int64_t *)buf;
    return a;
}

#define EXPECT_OOB(stmt, exp_idx, exp_len) do { \
    g_oob_armed = 1; \
    if (setjmp(g_oob_jmp) == 0) { \
        stmt; \
        fprintf(stderr, "FAIL: expected OOB panic at line %d\n", __LINE__); \
        abort(); \
    } \
    assert(g_oob_idx == (exp_idx)); \
    assert(g_oob_len == (exp_len)); \
} while (0)

int main(void) {
    uint32_t seed = 0x12345678u;
    static const int lens[] = { 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 15, 16, 17, 31, 32, 33, 63, 64, 65, 100 };
    static const int offs[] = { 0, 1, 2, 3, 5, 13 };
    static const uint32_t rgbas[] = {
        0x00000000u, 0xFF000000u, 0xFFFFFFFFu, 0x00FFFFFFu,
        0x80FF8040u, 0x01FEFF01u, 0xFEFFFFFFu, 0x7F7F7F7Fu
    };
    uint8_t dst_got[600], dst_ref[600], src_buf[600], mask_buf[200];

    for (size_t li = 0; li < sizeof(lens) / sizeof(lens[0]); li++) {
        int n = lens[li];
        for (size_t oi = 0; oi < sizeof(offs) / sizeof(offs[0]); oi++) {
            int off = offs[oi];
            for (int i = 0; i < 600; i++) {
                dst_got[i] = (uint8_t)rng_next(&seed);
                src_buf[i] = (uint8_t)rng_next(&seed);
            }
            for (int i = 0; i < 200; i++) {
                mask_buf[i] = (uint8_t)rng_next(&seed);
            }
            /* Inject extreme wrapping boundary bytes in first 32 pixels. */
            static const uint8_t edges[6] = { 0, 1, 127, 128, 254, 255 };
            for (int i = 0; i < 128 && off + i < 600; i++) {
                dst_got[off + i] = edges[(i + (int)oi) % 6];
                src_buf[off + i] = edges[(i * 5 + (int)li) % 6];
            }
            for (int i = 0; i < 32 && off + i < 200; i++) {
                mask_buf[off + i] = edges[(i * 3 + (int)oi) % 6];
            }

            PionArray ad = make_arr(dst_got, 600, 1);
            PionArray as = make_arr(src_buf, 600, 1);
            PionArray am = make_arr(mask_buf, 200, 1);

            for (size_t ri = 0; ri < sizeof(rgbas) / sizeof(rgbas[0]); ri++) {
                uint32_t rgba = rgbas[ri];
                memcpy(dst_ref, dst_got, 600);
                pion_simd_fill_rgba8(&ad, off, n, rgba);
                ref_fill(dst_ref + off, n, rgba);
                assert(memcmp(dst_got, dst_ref, 600) == 0);

                for (int i = 0; i < 600; i++) dst_got[i] = (uint8_t)rng_next(&seed);
                for (int i = 0; i < 128 && off + i < 600; i++) dst_got[off + i] = edges[(i + (int)ri) % 6];
                memcpy(dst_ref, dst_got, 600);
                pion_simd_over_solid_rgba8(&ad, off, n, rgba);
                ref_over_solid(dst_ref + off, n, rgba);
                assert(memcmp(dst_got, dst_ref, 600) == 0);

                for (int i = 0; i < 600; i++) dst_got[i] = (uint8_t)rng_next(&seed);
                for (int i = 0; i < 128 && off + i < 600; i++) dst_got[off + i] = edges[(i + (int)ri) % 6];
                memcpy(dst_ref, dst_got, 600);
                pion_simd_over_solid_mask_rgba8(&ad, off, &am, off, n, rgba);
                ref_over_solid_mask(dst_ref + off, mask_buf + off, n, rgba);
                assert(memcmp(dst_got, dst_ref, 600) == 0);
            }

            memcpy(dst_ref, dst_got, 600);
            pion_simd_over_rgba8(&ad, off, &as, off + 3, n);
            ref_over(dst_ref + off, src_buf + off + 3, n);
            assert(memcmp(dst_got, dst_ref, 600) == 0);

            /* In-place self-blend (pd == ps allowed). */
            memcpy(dst_ref, dst_got, 600);
            pion_simd_over_rgba8(&ad, off, &ad, off, n);
            ref_over(dst_ref + off, dst_ref + off, n);
            assert(memcmp(dst_got, dst_ref, 600) == 0);

            memcpy(dst_ref, dst_got, 600);
            pion_simd_over_mask_rgba8(&ad, off, &as, off + 3, &am, off, n);
            ref_over_mask(dst_ref + off, src_buf + off + 3, mask_buf + off, n);
            assert(memcmp(dst_got, dst_ref, 600) == 0);

            /* In-place self-blend with mask (pd == ps allowed). */
            memcpy(dst_ref, dst_got, 600);
            pion_simd_over_mask_rgba8(&ad, off, &ad, off, &am, off, n);
            ref_over_mask(dst_ref + off, dst_ref + off, mask_buf + off, n);
            assert(memcmp(dst_got, dst_ref, 600) == 0);
        }
    }

    /* OOB & overlap panic parity tests. */
    PionArray ad = make_arr(dst_got, 64, 1);
    PionArray bad_stride = make_arr(dst_got, 64, 4);
    PionArray empty = make_arr(NULL, 0, 1);

    /* n == 0 on NULL data with len == 0 is valid no-op. */
    pion_simd_fill_rgba8(&empty, 0, 0, 0x11223344u);

    EXPECT_OOB(pion_simd_fill_rgba8(NULL, 5, 1, 0u), 5, 0);
    EXPECT_OOB(pion_simd_fill_rgba8(&bad_stride, 0, 1, 0u), -1, 64);
    EXPECT_OOB(pion_simd_fill_rgba8(&ad, 0, -2, 0u), -2, 64);
    EXPECT_OOB(pion_simd_fill_rgba8(&ad, -1, 1, 0u), -1, 64);
    EXPECT_OOB(pion_simd_fill_rgba8(&ad, 65, 0, 0u), 65, 64);
    EXPECT_OOB(pion_simd_fill_rgba8(&ad, 4, 16, 0u), 68, 64);
    /* Partial src/dst overlap must panic. */
    EXPECT_OOB(pion_simd_over_rgba8(&ad, 0, &ad, 4, 4), 0, 4);
    EXPECT_OOB(pion_simd_over_rgba8(&ad, 4, &ad, 0, 4), 4, 4);
    /* Any mask/dst overlap must panic. */
    EXPECT_OOB(pion_simd_over_solid_mask_rgba8(&ad, 0, &ad, 0, 4, 0xFFFFFFFFu), 0, 4);
    EXPECT_OOB(pion_simd_over_solid_mask_rgba8(&ad, 0, &ad, 15, 4, 0xFFFFFFFFu), 0, 4);
    EXPECT_OOB(pion_simd_over_mask_rgba8(&ad, 0, &ad, 0, &ad, 8, 4), 0, 4);

    printf("PASS test_simd (all 5 RGBA8 kernels + OOB/overlap parity)\n");
    return 0;
}
