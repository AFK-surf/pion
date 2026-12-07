/*
 * Exhaustive differential test for `runtime/pion_simd.c` against the exact
 * Track W1-B integer specification (`compiler/src/core/simd_rgba8.pion`).
 */
#if !defined(_WIN32)
#define _POSIX_C_SOURCE 200809L
#endif
#include "pion_rt.h"

#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#if defined(_WIN32)
#include <process.h>
#else
#include <sys/wait.h>
#include <unistd.h>
#endif

extern void pion_simd_fill_rgba8(void *dst, int32_t d_off, int32_t n, uint32_t rgba);
extern void pion_simd_over_solid_rgba8(void *dst, int32_t d_off, int32_t n, uint32_t rgba);
extern void pion_simd_over_rgba8(void *dst, int32_t d_off, void *src, int32_t s_off, int32_t n);
extern void pion_simd_over_solid_mask_rgba8(void *dst, int32_t d_off, void *mask, int32_t m_off, int32_t n, uint32_t rgba);
extern void pion_simd_over_mask_rgba8(void *dst, int32_t d_off, void *src, int32_t s_off, void *mask, int32_t m_off, int32_t n);

static int g_oob_armed = 0;
static int64_t g_exp_idx = 0;
static int64_t g_exp_len = 0;
static const uint8_t *g_oob_dst_got = NULL;
static const uint8_t *g_oob_dst_ref = NULL;

void pion_panic_oob(int64_t idx, int64_t len) {
    if (g_oob_armed) {
        if (idx != g_exp_idx || len != g_exp_len) {
            fprintf(stderr, "FAIL: pion_panic_oob(%lld, %lld), expected (%lld, %lld)\n",
                    (long long)idx, (long long)len,
                    (long long)g_exp_idx, (long long)g_exp_len);
            _Exit(98);
        }
        if (g_oob_dst_got && g_oob_dst_ref && memcmp(g_oob_dst_got, g_oob_dst_ref, 64) != 0) {
            fprintf(stderr, "FAIL: dst mutated before pion_panic_oob\n");
            _Exit(97);
        }
        _Exit(42);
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

static void run_oob_case(int id) {
    uint8_t dst_got[64], dst_ref[64];
    memset(dst_got, 0x5A, sizeof(dst_got));
    memset(dst_ref, 0x5A, sizeof(dst_ref));
    PionArray ad = make_arr(dst_got, 64, 1);
    PionArray bad_stride = make_arr(dst_got, 64, 4);

    g_oob_dst_got = dst_got;
    g_oob_dst_ref = dst_ref;
    g_oob_armed = 1;
    switch (id) {
        case 1: g_exp_idx = 5; g_exp_len = 0; pion_simd_fill_rgba8(NULL, 5, 1, 0u); break;
        case 2: g_exp_idx = -1; g_exp_len = 64; pion_simd_fill_rgba8(&bad_stride, 0, 1, 0u); break;
        case 3: g_exp_idx = -2; g_exp_len = 64; pion_simd_fill_rgba8(&ad, 0, -2, 0u); break;
        case 4: g_exp_idx = -1; g_exp_len = 64; pion_simd_fill_rgba8(&ad, -1, 1, 0u); break;
        case 5: g_exp_idx = 65; g_exp_len = 64; pion_simd_fill_rgba8(&ad, 65, 0, 0u); break;
        case 6: g_exp_idx = 68; g_exp_len = 64; pion_simd_fill_rgba8(&ad, 4, 16, 0u); break;
        case 7: g_exp_idx = 0; g_exp_len = 4; pion_simd_over_rgba8(&ad, 0, &ad, 4, 4); break;
        case 8: g_exp_idx = 4; g_exp_len = 4; pion_simd_over_rgba8(&ad, 4, &ad, 0, 4); break;
        case 9: g_exp_idx = 0; g_exp_len = 4; pion_simd_over_solid_mask_rgba8(&ad, 0, &ad, 0, 4, 0xFFFFFFFFu); break;
        case 10: g_exp_idx = 0; g_exp_len = 4; pion_simd_over_solid_mask_rgba8(&ad, 0, &ad, 15, 4, 0xFFFFFFFFu); break;
        case 11: g_exp_idx = 0; g_exp_len = 4; pion_simd_over_mask_rgba8(&ad, 0, &ad, 0, &ad, 8, 4); break;
        default: fprintf(stderr, "FAIL: unknown oob case %d\n", id); _Exit(96);
    }
    fprintf(stderr, "FAIL: expected OOB panic for case %d\n", id);
    _Exit(95);
}

static void check_oob_case(const char *self_exe, int id) {
#if defined(_WIN32)
    char id_buf[16];
    snprintf(id_buf, sizeof(id_buf), "%d", id);
    intptr_t rc = _spawnl(_P_WAIT, self_exe, self_exe, "--oob", id_buf, (const char *)NULL);
    if (rc != 42) {
        fprintf(stderr, "FAIL: oob case %d exited %lld (want 42)\n", id, (long long)rc);
        abort();
    }
#else
    (void)self_exe;
    pid_t pid = fork();
    assert(pid >= 0);
    if (pid == 0) {
        run_oob_case(id);
    }
    int status = 0;
    assert(waitpid(pid, &status, 0) == pid);
    if (!WIFEXITED(status) || WEXITSTATUS(status) != 42) {
        fprintf(stderr, "FAIL: oob case %d status=0x%x (want exit 42)\n", id, status);
        abort();
    }
#endif
}

int main(int argc, char **argv) {
    if (argc == 3 && strcmp(argv[1], "--oob") == 0) {
        run_oob_case(atoi(argv[2]));
    }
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

    /* OOB & overlap panic parity tests (isolated child exits, zero longjmp). */
    PionArray empty = make_arr(NULL, 0, 1);

    /* n == 0 on NULL data with len == 0 is valid no-op. */
    pion_simd_fill_rgba8(&empty, 0, 0, 0x11223344u);

    for (int id = 1; id <= 11; id++) {
        check_oob_case(argv[0], id);
    }

    printf("PASS test_simd (all 5 RGBA8 kernels + OOB/overlap parity)\n");
    return 0;
}
