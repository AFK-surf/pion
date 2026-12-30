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
extern void pion_simd_fill_rgba8_bytes(void *dst, int32_t d_off, int32_t n, uint32_t rgba);
extern void pion_simd_over_solid_rgba8(void *dst, int32_t d_off, int32_t n, uint32_t rgba);
extern void pion_simd_over_rgba8(void *dst, int32_t d_off, void *src, int32_t s_off, int32_t n);
extern void pion_simd_over_solid_mask_rgba8(void *dst, int32_t d_off, void *mask, int32_t m_off, int32_t n, uint32_t rgba);
extern void pion_simd_over_mask_rgba8(void *dst, int32_t d_off, void *src, int32_t s_off, void *mask, int32_t m_off, int32_t n);
extern int32_t pion_simd_strip_line4(void *loc, void *acc, void *lines, int32_t line_off, float tile_left_x, float tile_top_y);
extern void pion_simd_strip_flush16(void *loc, void *out, int32_t out_off, void *acc, int32_t even_odd, int32_t aliasing, int32_t reset_loc);
extern void pion_simd_lerp_f32(void *dst, void *a, void *b, void *w, int32_t n);
extern void pion_simd_add_scaled_sum_f32(void *dst, void *base, void *l, void *r, float k, int32_t n);
extern void pion_simd_floor_sum_update_f32(void *dst, void *base, void *l, void *r, float bias, float k, int32_t subtract, int32_t n);
extern int32_t pion_simd_find_byte_bytes(void *b, int32_t start, int32_t end, int32_t byte);
extern int32_t pion_simd_find_byte_str(void *s, int32_t start, int32_t end, int32_t byte);
extern int32_t pion_simd_find_any2_bytes(void *b, int32_t start, int32_t end, int32_t b0, int32_t b1);
extern int32_t pion_simd_find_any2_str(void *s, int32_t start, int32_t end, int32_t b0, int32_t b1);
extern int32_t pion_simd_find_any3_bytes(void *b, int32_t start, int32_t end, int32_t b0, int32_t b1, int32_t b2);
extern int32_t pion_simd_find_any3_str(void *s, int32_t start, int32_t end, int32_t b0, int32_t b1, int32_t b2);
extern int32_t pion_simd_find_any4_bytes(void *b, int32_t start, int32_t end, int32_t b0, int32_t b1, int32_t b2, int32_t b3);
extern int32_t pion_simd_find_any4_str(void *s, int32_t start, int32_t end, int32_t b0, int32_t b1, int32_t b2, int32_t b3);
extern int32_t pion_simd_find_ascii_special2_bytes(void *b, int32_t start, int32_t end, int32_t b0, int32_t b1);
extern int32_t pion_simd_find_ascii_special2_str(void *s, int32_t start, int32_t end, int32_t b0, int32_t b1);
extern int32_t pion_simd_find_ctrl_or2_bytes(void *b, int32_t start, int32_t end, int32_t b0, int32_t b1);
extern int32_t pion_simd_find_ctrl_or2_str(void *s, int32_t start, int32_t end, int32_t b0, int32_t b1);
extern int32_t pion_simd_find_bytes(void *hay, int32_t start, int32_t end, void *needle);
extern int32_t pion_simd_find_str(void *hay, int32_t start, int32_t end, void *needle);
extern void pion_simd_blake3_hash4_chunks(void *key, void *data, int32_t off, uint64_t ctr, uint32_t flags, void *out_cvs);
extern void pion_simd_blake3_hash4_chunks_batch(void *key, void *data, int32_t off, int32_t n_groups, uint64_t ctr, uint32_t flags, void *out_cvs);
extern int32_t pion_simd_teddy_find1_bytes(void *hay, int32_t start, int32_t end, void *masks32);
extern int32_t pion_simd_teddy_find2_bytes(void *hay, int32_t start, int32_t end, void *masks64);
extern int32_t pion_simd_csv_masks_bytes(void *data, int32_t start, int32_t end, int32_t delim, int32_t quote,
                                         void *out_delim, void *out_quote, void *out_lf, void *out_cr);
/* Vector level of `pion_simd_bytes.o`: -1 detect, 0 scalar, 1 SSE2/NEON, 2 AVX2. */
extern int32_t pion_simd_bytes_level;
extern int32_t pion_simd_blake3_level;
extern int32_t pion_simd_teddy_level;
extern int32_t pion_simd_csv_level;

static int g_oob_armed = 0;
static int g_panic_armed = 0;
static int64_t g_exp_idx = 0;
static int64_t g_exp_len = 0;
static const uint8_t *g_oob_dst_got = NULL;
static const uint8_t *g_oob_dst_ref = NULL;

void pion_panic(const char *msg, const char *file, int32_t line) {
    (void)file;
    (void)line;
    if (g_panic_armed) {
        if (!msg || strstr(msg, "read-only mmap Bytes") == NULL) {
            fprintf(stderr, "FAIL: unexpected pion_panic(%s)\n", msg ? msg : "(null)");
            _Exit(94);
        }
        if (g_oob_dst_got && g_oob_dst_ref && memcmp(g_oob_dst_got, g_oob_dst_ref, 64) != 0) {
            fprintf(stderr, "FAIL: dst mutated before pion_panic\n");
            _Exit(97);
        }
        _Exit(42);
    }
    fprintf(stderr, "UNEXPECTED pion_panic(%s)\n", msg ? msg : "(null)");
    abort();
}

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

static PionArray make_arr(void *buf, int64_t len, int32_t stride) {
    PionArray a;
    a.len = len;
    a.cap = len;
    a.elem_is_obj = 0;
    a.elem_stride = stride;
    a.data = (int64_t *)buf;
    return a;
}

/* A 10-byte `PionString` ("0123456789") for the byte-search OOB cases. */
static void *sb_str10(void) {
    static int64_t storage[4];
    PionString *ps = (PionString *)storage;
    ps->len = 10;
    memcpy(ps->data, "0123456789", 11);
    return ps;
}

static void run_oob_case(int id) {
    uint8_t dst_got[64], dst_ref[64];
    memset(dst_got, 0x5A, sizeof(dst_got));
    memset(dst_ref, 0x5A, sizeof(dst_ref));
    PionArray ad = make_arr(dst_got, 64, 1);
    PionArray bad_stride = make_arr(dst_got, 64, 4);
    PionBytes bd = { 64, 64, dst_got };
    PionArray words = make_arr(dst_got, 3, 8);
    PionBytes bd_ro = { 64, -1, dst_got };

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
        case 12: g_exp_idx = -1; g_exp_len = 64; (void)pion_simd_i8_dot(&bad_stride, 0, 0, &ad, 0, 1); break;
        case 13: g_exp_idx = 5; g_exp_len = 0; (void)pion_simd_f32(0, NULL, 2, &bad_stride, 0, NULL, 0, 0.0f, 3); break;
        case 14: g_exp_idx = -1; g_exp_len = 64; pion_simd_i8_mv(&bad_stride, 0, &ad, 0, 0, &ad, 0, &bad_stride, 0, 1.0f, 1, -1); break;
        case 15: g_exp_idx = 5; g_exp_len = 0; pion_simd_fill_rgba8_bytes(NULL, 5, 1, 0u); break;
        case 16: g_exp_idx = -2; g_exp_len = 64; pion_simd_fill_rgba8_bytes(&bd, 0, -2, 0u); break;
        case 17: g_exp_idx = -1; g_exp_len = 64; pion_simd_fill_rgba8_bytes(&bd, -1, 1, 0u); break;
        case 18: g_exp_idx = 65; g_exp_len = 64; pion_simd_fill_rgba8_bytes(&bd, 65, 0, 0u); break;
        case 19: g_exp_idx = 68; g_exp_len = 64; pion_simd_fill_rgba8_bytes(&bd, 4, 16, 0u); break;
        case 20: g_oob_armed = 0; g_panic_armed = 1; pion_simd_fill_rgba8_bytes(&bd_ro, 0, 0, 0u); break;
        case 21: {
            float acc_b[4] = {0}, lines_b[8] = {0};
            PionArray a_acc = make_arr(acc_b, 4, 4), a_lines = make_arr(lines_b, 8, 4);
            g_exp_idx = 16; g_exp_len = 0;
            (void)pion_simd_strip_line4(NULL, &a_acc, &a_lines, 0, 0.0f, 0.0f);
            break;
        }
        case 22: {
            float loc_b[16] = {0}, acc_b[4] = {0}, lines_b[8] = {0};
            PionArray a_loc = make_arr(loc_b, 15, 4), a_acc = make_arr(acc_b, 4, 4), a_lines = make_arr(lines_b, 8, 4);
            g_exp_idx = 16; g_exp_len = 15;
            (void)pion_simd_strip_line4(&a_loc, &a_acc, &a_lines, 0, 0.0f, 0.0f);
            break;
        }
        case 23: {
            float loc_b[16] = {0}, acc_b[4] = {0}, lines_b[8] = {0};
            PionArray a_loc = make_arr(loc_b, 16, 4), a_acc = make_arr(acc_b, 3, 4), a_lines = make_arr(lines_b, 8, 4);
            g_exp_idx = 4; g_exp_len = 3;
            (void)pion_simd_strip_line4(&a_loc, &a_acc, &a_lines, 0, 0.0f, 0.0f);
            break;
        }
        case 24: {
            float loc_b[16] = {0}, acc_b[4] = {0}, lines_b[8] = {0};
            PionArray a_loc = make_arr(loc_b, 16, 4), a_acc = make_arr(acc_b, 4, 4), a_lines = make_arr(lines_b, 8, 4);
            g_exp_idx = 3; g_exp_len = 8;
            (void)pion_simd_strip_line4(&a_loc, &a_acc, &a_lines, -1, 0.0f, 0.0f);
            break;
        }
        case 25: {
            float loc_b[16] = {0}, acc_b[4] = {0}, lines_b[8] = {0};
            PionArray a_loc = make_arr(loc_b, 16, 4), a_acc = make_arr(acc_b, 4, 4), a_lines = make_arr(lines_b, 8, 4);
            g_exp_idx = 9; g_exp_len = 8;
            (void)pion_simd_strip_line4(&a_loc, &a_acc, &a_lines, 5, 0.0f, 0.0f);
            break;
        }
        case 26: {
            float acc_b[4] = {0}, lines_b[8] = {0};
            PionArray a_acc = make_arr(acc_b, 4, 4), a_lines = make_arr(lines_b, 8, 4);
            g_exp_idx = -1; g_exp_len = 64;
            (void)pion_simd_strip_line4(&ad, &a_acc, &a_lines, 0, 0.0f, 0.0f);
            break;
        }
        case 27: {
            float loc_b[16] = {0}, acc_b[4] = {0};
            PionArray a_loc = make_arr(loc_b, 15, 4), a_acc = make_arr(acc_b, 4, 4);
            g_exp_idx = 16; g_exp_len = 15;
            pion_simd_strip_flush16(&a_loc, &ad, 0, &a_acc, 0, -1, 0);
            break;
        }
        case 28: {
            float loc_b[16] = {0}, acc_b[4] = {0};
            PionArray a_loc = make_arr(loc_b, 16, 4), a_acc = make_arr(acc_b, 4, 4);
            g_exp_idx = 65; g_exp_len = 64;
            pion_simd_strip_flush16(&a_loc, &ad, 49, &a_acc, 0, -1, 0);
            break;
        }
        case 29: {
            float loc_b[16] = {0}, acc_b[4] = {0};
            PionArray a_loc = make_arr(loc_b, 16, 4), a_acc = make_arr(acc_b, 3, 4);
            g_exp_idx = 4; g_exp_len = 3;
            pion_simd_strip_flush16(&a_loc, &ad, 0, &a_acc, 0, -1, 1);
            break;
        }
        case 30: {
            float loc_b[16] = {0}, acc_b[4] = {0};
            PionArray a_loc = make_arr(loc_b, 16, 4), a_acc = make_arr(acc_b, 4, 4);
            g_exp_idx = -1; g_exp_len = 64;
            pion_simd_strip_flush16(&a_loc, &bad_stride, 0, &a_acc, 0, -1, 0);
            break;
        }
        case 31: g_exp_idx = -1; g_exp_len = 0; pion_simd_lerp_f32(dst_got, dst_got, dst_got, dst_got, -1); break;
        case 32: g_exp_idx = -7; g_exp_len = 0; pion_simd_add_scaled_sum_f32(dst_got, dst_got, dst_got, dst_got, 1.0f, -7); break;
        case 33: g_exp_idx = -2147483647 - 1; g_exp_len = 0; pion_simd_floor_sum_update_f32(dst_got, dst_got, dst_got, dst_got, 0.0f, 1.0f, 1, -2147483647 - 1); break;
        case 34: g_exp_idx = 3; g_exp_len = 0; (void)pion_simd_find_byte_bytes(NULL, 3, 5, 0); break;
        case 35: g_exp_idx = -1; g_exp_len = 64; (void)pion_simd_find_byte_bytes(&bd, -1, 5, 0); break;
        case 36: g_exp_idx = 65; g_exp_len = 64; (void)pion_simd_find_byte_bytes(&bd, 65, 65, 0); break;
        case 37: g_exp_idx = 4; g_exp_len = 64; (void)pion_simd_find_byte_bytes(&bd, 5, 4, 0); break;
        case 38: g_exp_idx = 65; g_exp_len = 64; (void)pion_simd_find_any2_bytes(&bd, 0, 65, 1, 2); break;
        case 39: g_exp_idx = 7; g_exp_len = 0; (void)pion_simd_find_byte_str(NULL, 7, 9, 0); break;
        case 40: g_exp_idx = 11; g_exp_len = 10; (void)pion_simd_find_any2_str(sb_str10(), 0, 11, 1, 2); break;
        case 41: g_exp_idx = 70; g_exp_len = 64; (void)pion_simd_find_bytes(&bd, 0, 70, &bd); break;
        case 42: g_exp_idx = 11; g_exp_len = 10; (void)pion_simd_find_str(sb_str10(), 11, 11, sb_str10()); break;
        case 43: g_exp_idx = 0; g_exp_len = 0; (void)pion_simd_find_bytes(&bd, 0, 10, NULL); break;
        case 44: g_exp_idx = -5; g_exp_len = 64; (void)pion_simd_find_any2_bytes(&bd, -5, 0, 1, 2); break;
        case 45: g_exp_idx = -2; g_exp_len = 10; (void)pion_simd_find_str(sb_str10(), -2, 3, sb_str10()); break;
        case 46: g_exp_idx = 2; g_exp_len = 0; (void)pion_simd_find_any3_bytes(NULL, 2, 4, 1, 2, 3); break;
        case 47: g_exp_idx = 65; g_exp_len = 64; (void)pion_simd_find_any3_bytes(&bd, 0, 65, 1, 2, 3); break;
        case 48: g_exp_idx = 4; g_exp_len = 0; (void)pion_simd_find_any3_str(NULL, 4, 6, 1, 2, 3); break;
        case 49: g_exp_idx = 11; g_exp_len = 10; (void)pion_simd_find_any3_str(sb_str10(), 0, 11, 1, 2, 3); break;
        case 50: g_exp_idx = -1; g_exp_len = 64; (void)pion_simd_find_any4_bytes(&bd, -1, 5, 1, 2, 3, 4); break;
        case 51: g_exp_idx = 3; g_exp_len = 64; (void)pion_simd_find_any4_bytes(&bd, 5, 3, 1, 2, 3, 4); break;
        case 52: g_exp_idx = 6; g_exp_len = 0; (void)pion_simd_find_any4_str(NULL, 6, 8, 1, 2, 3, 4); break;
        case 53: g_exp_idx = 11; g_exp_len = 10; (void)pion_simd_find_any4_str(sb_str10(), 11, 11, 1, 2, 3, 4); break;
        case 54: g_exp_idx = 1; g_exp_len = 0; (void)pion_simd_find_ascii_special2_bytes(NULL, 1, 2, '"', '\\'); break;
        case 55: g_exp_idx = 65; g_exp_len = 64; (void)pion_simd_find_ascii_special2_bytes(&bd, 0, 65, '"', '\\'); break;
        case 56: g_exp_idx = 8; g_exp_len = 0; (void)pion_simd_find_ascii_special2_str(NULL, 8, 9, '"', '\\'); break;
        case 57: g_exp_idx = 2; g_exp_len = 10; (void)pion_simd_find_ascii_special2_str(sb_str10(), 5, 2, '"', '\\'); break;
        case 58: g_exp_idx = 3; g_exp_len = 0; (void)pion_simd_crc32_ieee_bytes(0, NULL, 3, 4); break;
        case 59: g_exp_idx = -1; g_exp_len = 64; (void)pion_simd_crc32_ieee_bytes(0, &bd, -1, 5); break;
        case 60: g_exp_idx = 65; g_exp_len = 64; (void)pion_simd_crc32_ieee_bytes(0, &bd, 65, 65); break;
        case 61: g_exp_idx = 3; g_exp_len = 64; (void)pion_simd_crc32_ieee_bytes(0, &bd, 4, 3); break;
        case 62: g_exp_idx = 65; g_exp_len = 64; (void)pion_simd_crc32_ieee_bytes(0, &bd, 0, 65); break;
        case 63: g_exp_idx = 3; g_exp_len = 0; (void)pion_simd_crc32c_bytes(0, NULL, 3, 4); break;
        case 64: g_exp_idx = -1; g_exp_len = 64; (void)pion_simd_crc32c_bytes(0, &bd, -1, 5); break;
        case 65: g_exp_idx = 65; g_exp_len = 64; (void)pion_simd_crc32c_bytes(0, &bd, 65, 65); break;
        case 66: g_exp_idx = 3; g_exp_len = 64; (void)pion_simd_crc32c_bytes(0, &bd, 4, 3); break;
        case 67: g_exp_idx = 65; g_exp_len = 64; (void)pion_simd_crc32c_bytes(0, &bd, 0, 65); break;
        case 68: g_exp_idx = 3; g_exp_len = 0; (void)pion_simd_mismatch_bytes(NULL, 3, 4, &bd, 0, 1); break;
        case 69: g_exp_idx = 65; g_exp_len = 64; (void)pion_simd_mismatch_bytes(&bd, 0, 65, &bd, -1, 1); break;
        case 70: g_exp_idx = -1; g_exp_len = 64; (void)pion_simd_mismatch_bytes(&bd, 0, 0, &bd, -1, 1); break;
        case 71: g_exp_idx = 2; g_exp_len = 0; (void)pion_simd_cmp_bytes(&bd, 0, 1, NULL, 2, 4); break;
        case 72: g_exp_idx = 65; g_exp_len = 64; (void)pion_simd_cmp_bytes(&bd, 65, 65, &bd, 0, 1); break;
        case 73: g_exp_idx = 3; g_exp_len = 64; (void)pion_simd_cmp_bytes(&bd, 4, 3, &bd, 0, 1); break;
        case 74: g_exp_idx = -3; g_exp_len = 64; (void)pion_simd_cmp_bytes(&bd, -3, -2, &bd, 0, 1); break;
        case 75: g_exp_idx = 65; g_exp_len = 64; (void)pion_simd_cmp_bytes(&bd, 0, 64, &bd, 64, 65); break;
        case 76: g_exp_idx = 7; g_exp_len = 0; (void)pion_simd_count_chars_bytes(NULL, 7, 8); break;
        case 77: g_exp_idx = -1; g_exp_len = 64; (void)pion_simd_count_chars_bytes(&bd, -1, 3); break;
        case 78: g_exp_idx = 65; g_exp_len = 64; (void)pion_simd_count_chars_bytes(&bd, 65, 65); break;
        case 79: g_exp_idx = 2; g_exp_len = 64; (void)pion_simd_count_chars_bytes(&bd, 3, 2); break;
        case 80: g_exp_idx = 65; g_exp_len = 64; (void)pion_simd_count_chars_bytes(&bd, 64, 65); break;
        case 81: g_exp_idx = 9; g_exp_len = 0; (void)pion_simd_find_range_bytes(NULL, 9, 9, NULL, 1, 1); break;
        case 82: g_exp_idx = 65; g_exp_len = 64; (void)pion_simd_find_range_bytes(&bd, 0, 65, &bd, -1, 1); break;
        case 83: g_exp_idx = -1; g_exp_len = 64; (void)pion_simd_find_range_bytes(&bd, 5, 5, &bd, -1, 1); break;
        case 84: g_exp_idx = 2; g_exp_len = 64; (void)pion_simd_find_range_bytes(&bd, 0, 1, &bd, 3, 2); break;
        case 85: g_exp_idx = 65; g_exp_len = 64; (void)pion_simd_find_range_bytes(&bd, 0, 64, &bd, 65, 65); break;
        case 86: g_exp_idx = 4; g_exp_len = 0; (void)pion_simd_find_range_bytes(&bd, 0, 64, NULL, 4, 5); break;
        case 87: g_exp_idx = 7; g_exp_len = 0; (void)pion_simd_count_ones_u64(NULL, 7, 8); break;
        case 88: g_exp_idx = -1; g_exp_len = 3; (void)pion_simd_count_ones_u64(&words, -1, 9); break;
        case 89: g_exp_idx = 4; g_exp_len = 3; (void)pion_simd_count_ones_u64(&words, 4, 4); break;
        case 90: g_exp_idx = 1; g_exp_len = 3; (void)pion_simd_count_ones_u64(&words, 2, 1); break;
        case 91: g_exp_idx = 4; g_exp_len = 3; (void)pion_simd_count_ones_u64(&words, 3, 4); break;
        case 92: g_exp_idx = 1; g_exp_len = 0; (void)pion_simd_find_ctrl_or2_bytes(NULL, 1, 2, '"', '\\'); break;
        case 93: g_exp_idx = 65; g_exp_len = 64; (void)pion_simd_find_ctrl_or2_bytes(&bd, 0, 65, '"', '\\'); break;
        case 94: g_exp_idx = 8; g_exp_len = 0; (void)pion_simd_find_ctrl_or2_str(NULL, 8, 9, '"', '\\'); break;
        case 95: g_exp_idx = 2; g_exp_len = 10; (void)pion_simd_find_ctrl_or2_str(sb_str10(), 5, 2, '"', '\\'); break;
        case 96: g_exp_idx = -1; g_exp_len = 64; (void)pion_simd_find_ctrl_or2_bytes(&bd, -1, 5, '"', '\\'); break;
        case 97: g_exp_idx = 11; g_exp_len = 10; (void)pion_simd_find_ctrl_or2_str(sb_str10(), 11, 11, '"', '\\'); break;
        case 98: {
            uint32_t key[8] = {0}, out[32] = {0};
            uint8_t buf[4096] = {0};
            PionArray ak = make_arr(key, 7, 4), ao = make_arr(out, 32, 4);
            PionBytes db = { 4096, 4096, buf };
            g_exp_idx = 8; g_exp_len = 7;
            pion_simd_blake3_hash4_chunks(&ak, &db, 0, 0, 0, &ao);
            break;
        }
        case 99: {
            uint32_t key[8] = {0}, out[32] = {0};
            uint8_t buf[4096] = {0};
            PionArray ak = make_arr(key, 8, 4), ao = make_arr(out, 31, 4);
            PionBytes db = { 4096, 4096, buf };
            g_exp_idx = 32; g_exp_len = 31;
            pion_simd_blake3_hash4_chunks(&ak, &db, 0, 0, 0, &ao);
            break;
        }
        case 100: {
            uint32_t key[8] = {0}, out[32] = {0};
            uint8_t buf[4096] = {0};
            PionArray ak = make_arr(key, 8, 4), ao = make_arr(out, 32, 4);
            PionBytes db = { 4096, 4096, buf };
            g_exp_idx = -1; g_exp_len = 4096;
            pion_simd_blake3_hash4_chunks(&ak, &db, -1, 0, 0, &ao);
            break;
        }
        case 101: {
            uint32_t key[8] = {0}, out[32] = {0};
            uint8_t buf[4096] = {0};
            PionArray ak = make_arr(key, 8, 4), ao = make_arr(out, 32, 4);
            PionBytes db = { 4096, 4096, buf };
            g_exp_idx = 1; g_exp_len = 4096;
            pion_simd_blake3_hash4_chunks(&ak, &db, 1, 0, 0, &ao);
            break;
        }
        case 102: {
            uint32_t key[8] = {0}, out[32] = {0};
            uint8_t buf[4095] = {0};
            PionArray ak = make_arr(key, 8, 4), ao = make_arr(out, 32, 4);
            PionBytes db = { 4095, 4095, buf };
            g_exp_idx = 0; g_exp_len = 4095;
            pion_simd_blake3_hash4_chunks(&ak, &db, 0, 0, 0, &ao);
            break;
        }
        case 103: {
            uint32_t key[8] = {0}, out[32] = {0};
            uint8_t buf[4096] = {0};
            PionArray ak = make_arr(key, 8, 4), ao = make_arr(out, 32, 4);
            PionBytes db = { 4096, 4096, buf };
            g_exp_idx = 2147483647; g_exp_len = 4096;
            pion_simd_blake3_hash4_chunks(&ak, &db, 2147483647, 0, 0, &ao);
            break;
        }
        case 104: {
            uint8_t m32[32] = {0};
            PionBytes mb = { 32, 32, m32 };
            g_exp_idx = 2; g_exp_len = 0;
            (void)pion_simd_teddy_find1_bytes(NULL, 2, 4, &mb);
            break;
        }
        case 105: {
            uint8_t m31[31] = {0};
            PionBytes mb = { 31, 31, m31 };
            g_exp_idx = 32; g_exp_len = 31;
            (void)pion_simd_teddy_find1_bytes(&bd, 0, 0, &mb);
            break;
        }
        case 106: {
            uint8_t m32[32] = {0};
            PionBytes mb = { 32, 32, m32 };
            g_exp_idx = -1; g_exp_len = 64;
            (void)pion_simd_teddy_find1_bytes(&bd, -1, 5, &mb);
            break;
        }
        case 107: {
            uint8_t m32[32] = {0};
            PionBytes mb = { 32, 32, m32 };
            g_exp_idx = 3; g_exp_len = 64;
            (void)pion_simd_teddy_find1_bytes(&bd, 4, 3, &mb);
            break;
        }
        case 108: {
            uint8_t m32[32] = {0};
            PionBytes mb = { 32, 32, m32 };
            g_exp_idx = 65; g_exp_len = 64;
            (void)pion_simd_teddy_find1_bytes(&bd, 0, 65, &mb);
            break;
        }
        case 109: {
            uint8_t m63[63] = {0};
            PionBytes mb = { 63, 63, m63 };
            g_exp_idx = 64; g_exp_len = 63;
            (void)pion_simd_teddy_find2_bytes(&bd, 0, 0, &mb);
            break;
        }
        case 110: {
            uint8_t m64[64] = {0};
            PionBytes mb = { 64, 64, m64 };
            g_exp_idx = -2; g_exp_len = 64;
            (void)pion_simd_teddy_find2_bytes(&bd, -2, 4, &mb);
            break;
        }
        case 111: {
            uint8_t m64[64] = {0};
            PionBytes mb = { 64, 64, m64 };
            g_exp_idx = 2; g_exp_len = 64;
            (void)pion_simd_teddy_find2_bytes(&bd, 5, 2, &mb);
            break;
        }
        case 112: {
            uint8_t m64[64] = {0};
            PionBytes mb = { 64, 64, m64 };
            g_exp_idx = 65; g_exp_len = 64;
            (void)pion_simd_teddy_find2_bytes(&bd, 0, 65, &mb);
            break;
        }
        case 113: {
            uint64_t o[4] = {0};
            PionArray ao = make_arr(o, 4, 8);
            g_exp_idx = 3; g_exp_len = 0;
            (void)pion_simd_csv_masks_bytes(NULL, 3, 64, ',', '"', &ao, &ao, &ao, &ao);
            break;
        }
        case 114: {
            uint64_t o[4] = {0};
            PionArray ao = make_arr(o, 4, 8);
            g_exp_idx = -1; g_exp_len = 64;
            (void)pion_simd_csv_masks_bytes(&bd, -1, 64, ',', '"', &ao, &ao, &ao, &ao);
            break;
        }
        case 115: {
            uint64_t o[4] = {0};
            PionArray ao = make_arr(o, 4, 8);
            g_exp_idx = 4; g_exp_len = 64;
            (void)pion_simd_csv_masks_bytes(&bd, 5, 4, ',', '"', &ao, &ao, &ao, &ao);
            break;
        }
        case 116: {
            uint64_t o[4] = {0};
            PionArray ao = make_arr(o, 4, 8);
            g_exp_idx = 65; g_exp_len = 64;
            (void)pion_simd_csv_masks_bytes(&bd, 0, 65, ',', '"', &ao, &ao, &ao, &ao);
            break;
        }
        case 117: {
            uint32_t key[8] = {0};
            PionArray ak = make_arr(key, 8, 4), ao = make_arr(NULL, 0, 4);
            PionBytes db = { 0, 0, NULL };
            g_exp_idx = -1; g_exp_len = 0;
            pion_simd_blake3_hash4_chunks_batch(&ak, &db, 0, -1, 0, 0, &ao);
            break;
        }
        case 118: {
            uint32_t key[8] = {0};
            PionArray ak = make_arr(key, 7, 4), ao = make_arr(NULL, 0, 4);
            PionBytes db = { 0, 0, NULL };
            g_exp_idx = 8; g_exp_len = 7;
            pion_simd_blake3_hash4_chunks_batch(&ak, &db, 0, 0, 0, 0, &ao);
            break;
        }
        case 119: {
            uint32_t key[8] = {0}, out[64] = {0};
            uint8_t buf[8192] = {0};
            PionArray ak = make_arr(key, 8, 4), ao = make_arr(out, 63, 4);
            PionBytes db = { 8192, 8192, buf };
            g_exp_idx = 64; g_exp_len = 63;
            pion_simd_blake3_hash4_chunks_batch(&ak, &db, 0, 2, 0, 0, &ao);
            break;
        }
        case 120: {
            uint32_t key[8] = {0}, out[64] = {0};
            uint8_t buf[8192] = {0};
            PionArray ak = make_arr(key, 8, 4), ao = make_arr(out, 64, 4);
            PionBytes db = { 8192, 8192, buf };
            g_exp_idx = -1; g_exp_len = 8192;
            pion_simd_blake3_hash4_chunks_batch(&ak, &db, -1, 2, 0, 0, &ao);
            break;
        }
        case 121: {
            uint32_t key[8] = {0}, out[64] = {0};
            uint8_t buf[8191] = {0};
            PionArray ak = make_arr(key, 8, 4), ao = make_arr(out, 64, 4);
            PionBytes db = { 8191, 8191, buf };
            g_exp_idx = 0; g_exp_len = 8191;
            pion_simd_blake3_hash4_chunks_batch(&ak, &db, 0, 2, 0, 0, &ao);
            break;
        }
        case 122: {
            uint32_t key[8] = {0};
            PionArray ak = make_arr(key, 8, 4), ao = make_arr(NULL, 0, 4);
            PionBytes db = { 0, 0, NULL };
            g_exp_idx = 68719476704LL; g_exp_len = 0;
            pion_simd_blake3_hash4_chunks_batch(&ak, &db, 0, 2147483647, 0, 0, &ao);
            break;
        }
        case 123: {
            uint32_t key[8] = {0}, out[64] = {0};
            uint8_t buf[8192] = {0};
            PionArray ak = make_arr(key, 8, 4), ao = make_arr(out, 64, 4);
            PionBytes db = { 8192, 8192, buf };
            g_exp_idx = 2147483647; g_exp_len = 8192;
            pion_simd_blake3_hash4_chunks_batch(&ak, &db, 2147483647, 2, 0, 0, &ao);
            break;
        }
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

static uint32_t f32_bits(float v) {
    uint32_t u = 0;
    memcpy(&u, &v, sizeof(u));
    return u;
}

static float unfused_fma_f32(float a, float b, float c) {
    volatile float prod = b * c;
    return a + prod;
}

static void test_simd_p75b_no_fma_golden(void) {
    const int32_t n = 1027;
    float orig_d[1027], buf_d[1027], buf_a[1027], buf_b[1027];
    PionArray ad = make_arr((uint8_t *)buf_d, n, 4);
    PionArray aa = make_arr((uint8_t *)buf_a, n, 4);
    PionArray ab = make_arr((uint8_t *)buf_b, n, 4);
    uint32_t rng = 0x12345678u;
    for (int32_t i = 0; i < n; i++) {
        rng = rng * 1664525u + 1013904223u;
        orig_d[i] = ((float)(int32_t)(rng >> 8) / 8388608.0f) - 1.0f;
        rng = rng * 1664525u + 1013904223u;
        buf_a[i] = ((float)(int32_t)(rng >> 8) / 8388608.0f) - 1.0f;
        rng = rng * 1664525u + 1013904223u;
        buf_b[i] = ((float)(int32_t)(rng >> 8) / 8388608.0f) - 1.0f;
    }
    const float alpha = 1.3728193f;
    memcpy(buf_d, orig_d, sizeof(orig_d));
    (void)pion_simd_f32(1, &ad, 0, &aa, 0, NULL, 0, alpha, n);
    for (int32_t i = 0; i < n; i++) {
        float want = unfused_fma_f32(orig_d[i], alpha, buf_a[i]);
        assert(f32_bits(buf_d[i]) == f32_bits(want));
    }
    int32_t lens[80];
    int32_t nlens = 0;
    for (int32_t k = 0; k <= 70; k++) lens[nlens++] = k;
    lens[nlens++] = 1025; lens[nlens++] = 1026; lens[nlens++] = 1027;
    for (int32_t li = 0; li < nlens; li++) {
        int32_t cur = lens[li];
        memcpy(buf_d, orig_d, (size_t)cur * sizeof(float));
        float got_dot = pion_simd_f32(0, &ad, 0, &aa, 0, NULL, 0, 0.0f, cur);
        float got_mdot = pion_simd_f32(5, &ad, 0, &aa, 0, &ab, 0, 0.0f, cur);
        if (cur == n) {
            for (int32_t i = 0; i < cur; i++) {
                volatile float wv = orig_d[i] * buf_a[i];
                assert(f32_bits(buf_d[i]) == f32_bits(wv));
            }
        }
        memcpy(buf_d, orig_d, (size_t)cur * sizeof(float));
        float got_adot = pion_simd_f32(6, &ad, 0, &aa, 0, &ab, 0, alpha, cur);
        if (cur == n) {
            for (int32_t i = 0; i < cur; i++) {
                float wv = unfused_fma_f32(orig_d[i], alpha, buf_a[i]);
                assert(f32_bits(buf_d[i]) == f32_bits(wv));
            }
        }
#if defined(__aarch64__) || defined(_M_ARM64) || defined(__x86_64__) || defined(_M_X64)
        float d0[4] = {0, 0, 0, 0}, d1[4] = {0, 0, 0, 0};
        float d2[4] = {0, 0, 0, 0}, d3[4] = {0, 0, 0, 0};
        float m0[4] = {0, 0, 0, 0}, m1[4] = {0, 0, 0, 0};
        float a0[4] = {0, 0, 0, 0}, a1[4] = {0, 0, 0, 0};
        int32_t cur4 = cur & ~3, cur8 = cur & ~7, cur16 = cur & ~15;
        for (int32_t i = 0; i < cur16; i += 16) {
            for (int32_t j = 0; j < 4; j++) {
                d0[j] = unfused_fma_f32(d0[j], orig_d[i + j], buf_a[i + j]);
                d1[j] = unfused_fma_f32(d1[j], orig_d[i + 4 + j], buf_a[i + 4 + j]);
                d2[j] = unfused_fma_f32(d2[j], orig_d[i + 8 + j], buf_a[i + 8 + j]);
                d3[j] = unfused_fma_f32(d3[j], orig_d[i + 12 + j], buf_a[i + 12 + j]);
            }
        }
        if (cur16 < cur8) {
            for (int32_t j = 0; j < 4; j++) {
                d0[j] = unfused_fma_f32(d0[j], orig_d[cur16 + j], buf_a[cur16 + j]);
                d1[j] = unfused_fma_f32(d1[j], orig_d[cur16 + 4 + j], buf_a[cur16 + 4 + j]);
            }
        }
        if (cur8 < cur4) {
            for (int32_t j = 0; j < 4; j++) {
                d0[j] = unfused_fma_f32(d0[j], orig_d[cur8 + j], buf_a[cur8 + j]);
            }
        }
        for (int32_t i = 0; i < cur8; i += 8) {
            for (int32_t j = 0; j < 4; j++) {
                volatile float mv0 = orig_d[i + j] * buf_a[i + j];
                volatile float mv1 = orig_d[i + 4 + j] * buf_a[i + 4 + j];
                m0[j] = unfused_fma_f32(m0[j], mv0, buf_b[i + j]);
                m1[j] = unfused_fma_f32(m1[j], mv1, buf_b[i + 4 + j]);
                float av0 = unfused_fma_f32(orig_d[i + j], alpha, buf_a[i + j]);
                float av1 = unfused_fma_f32(orig_d[i + 4 + j], alpha, buf_a[i + 4 + j]);
                a0[j] = unfused_fma_f32(a0[j], av0, buf_b[i + j]);
                a1[j] = unfused_fma_f32(a1[j], av1, buf_b[i + 4 + j]);
            }
        }
        if (cur8 < cur4) {
            for (int32_t j = 0; j < 4; j++) {
                volatile float mv = orig_d[cur8 + j] * buf_a[cur8 + j];
                m0[j] = unfused_fma_f32(m0[j], mv, buf_b[cur8 + j]);
                float av = unfused_fma_f32(orig_d[cur8 + j], alpha, buf_a[cur8 + j]);
                a0[j] = unfused_fma_f32(a0[j], av, buf_b[cur8 + j]);
            }
        }
        for (int32_t j = 0; j < 4; j++) {
            volatile float d02 = d0[j] + d2[j];
            volatile float d13 = d1[j] + d3[j];
            d0[j] = d02 + d13;
            m0[j] = m0[j] + m1[j];
            a0[j] = a0[j] + a1[j];
        }
        volatile float dl = d0[0] + d0[1], dr = d0[2] + d0[3];
        float want_dot = dl + dr;
        volatile float ml = m0[0] + m0[1], mr = m0[2] + m0[3];
        float want_mdot = ml + mr;
        volatile float al = a0[0] + a0[1], ar = a0[2] + a0[3];
        float want_adot = al + ar;
        for (int32_t i = cur4; i < cur; i++) {
            want_dot = unfused_fma_f32(want_dot, orig_d[i], buf_a[i]);
            volatile float mv = orig_d[i] * buf_a[i];
            want_mdot = unfused_fma_f32(want_mdot, mv, buf_b[i]);
            float av = unfused_fma_f32(orig_d[i], alpha, buf_a[i]);
            want_adot = unfused_fma_f32(want_adot, av, buf_b[i]);
        }
        assert(f32_bits(got_dot) == f32_bits(want_dot));
        assert(f32_bits(got_mdot) == f32_bits(want_mdot));
        assert(f32_bits(got_adot) == f32_bits(want_adot));
#else
        (void)got_dot; (void)got_mdot; (void)got_adot;
#endif
    }
    /* pion_simd_i8_dot & pion_simd_i8_mv (Array and Bytes, cols=19 tail4, cols=0 zeroing). */
    const int32_t rows = 4, cols = 19;
    float po[4], psc[4];
    int8_t pw[4 * 19], px[19];
    PionArray ao = make_arr((uint8_t *)po, rows, 4);
    PionArray aw = make_arr((uint8_t *)pw, rows * cols, 1);
    PionArray ax = make_arr((uint8_t *)px, cols, 1);
    PionArray asc = make_arr((uint8_t *)psc, rows, 4);
    PionBytes bw;
    bw.len = rows * cols;
    bw.cap = rows * cols;
    bw.data = (uint8_t *)pw;
    for (int32_t c = 0; c < cols; c++) px[c] = (int8_t)((c * 17 - 93) & 0x7F);
    for (int32_t r = 0; r < rows; r++) {
        psc[r] = 0.013729f * (float)(r + 1);
        for (int32_t c = 0; c < cols; c++) {
            pw[r * cols + c] = (int8_t)(((r * 31 + c * 19) % 121) - 60);
        }
    }
    int32_t want_dot_i8 = 0;
    for (int32_t c = 0; c < cols; c++) want_dot_i8 += (int32_t)pw[c] * (int32_t)px[c];
    assert(pion_simd_i8_dot(&aw, 0, 0, &ax, 0, cols) == want_dot_i8);
    assert(pion_simd_i8_dot(&bw, 1, 0, &ax, 0, cols) == want_dot_i8);
    assert(pion_simd_i8_dot(&aw, 0, 0, &ax, 0, 0) == 0);

    /* Mod-2^32 wrapping parity across SIMD and scalar tail paths (no signed int32 overflow UB). */
    {
        const int32_t ov_n = 131073;
        int8_t *oa = (int8_t *)malloc((size_t)ov_n);
        int8_t *ob = (int8_t *)malloc((size_t)ov_n);
        assert(oa && ob);
        memset(oa, -128, (size_t)ov_n);
        memset(ob, -128, (size_t)ov_n);
        PionArray aoa = make_arr((uint8_t *)oa, ov_n, 1);
        PionArray aob = make_arr((uint8_t *)ob, ov_n, 1);
        /* 131073 * 16384 = 2^31 + 16384 -> wraps to -2147467264. */
        int32_t want_all = (int32_t)((uint32_t)ov_n * 16384u);
        assert(pion_simd_i8_dot(&aoa, 0, 0, &aob, 0, ov_n) == want_all);
        /* Vector part = 131071 * 16384 = 2147467264, tail (1 elem) = 16384 -> wraps to INT32_MIN. */
        oa[0] = 0;
        int32_t want_tail = (int32_t)((uint32_t)(ov_n - 1) * 16384u);
        assert(pion_simd_i8_dot(&aoa, 0, 0, &aob, 0, ov_n) == want_tail);
        free(oa);
        free(ob);
    }

    const float xs = 0.031793f;
    pion_simd_i8_mv(&ao, 0, &aw, 0, 0, &ax, 0, &asc, 0, xs, rows, cols);
    for (int32_t r = 0; r < rows; r++) {
        int32_t total = 0;
        for (int32_t c = 0; c < cols; c++) total += (int32_t)pw[r * cols + c] * (int32_t)px[c];
        volatile float s = psc[r] * xs;
        float want_whole = (float)total * s;
        assert(f32_bits(po[r]) == f32_bits(want_whole));
    }
    /* Exhaustive bit-exact single-rounding matvec parity over rows=1..9, cols=0..40. */
    float po9[9], psc9[9];
    int8_t pw9[9 * 40], px40[40];
    for (int32_t c = 0; c < 40; c++) px40[c] = (int8_t)(((c * 37 + 11) % 251) - 125);
    for (int32_t r = 0; r < 9; r++) {
        psc9[r] = 0.007193f * (float)(r + 1);
        for (int32_t c = 0; c < 40; c++) pw9[r * 40 + c] = (int8_t)(((r * 53 + c * 29 + 7) % 241) - 120);
    }
    for (int32_t rr = 1; rr <= 9; rr++) {
        for (int32_t cc = 0; cc <= 40; cc++) {
            PionArray ao9 = make_arr((uint8_t *)po9, rr, 4);
            PionArray aw9 = make_arr((uint8_t *)pw9, rr * cc, 1);
            PionArray ax9 = make_arr((uint8_t *)px40, cc, 1);
            PionArray asc9 = make_arr((uint8_t *)psc9, rr, 4);
            pion_simd_i8_mv(&ao9, 0, &aw9, 0, 0, &ax9, 0, &asc9, 0, xs, rr, cc);
            for (int32_t r = 0; r < rr; r++) {
                int32_t total = 0;
                for (int32_t c = 0; c < cc; c++) total += (int32_t)pw9[r * cc + c] * (int32_t)px40[c];
                volatile float s = psc9[r] * xs;
                float want = (float)total * s;
                assert(f32_bits(po9[r]) == f32_bits(want));
            }
        }
    }
    pion_simd_i8_mv(&ao, 0, &bw, 1, 0, &ax, 0, &asc, 0, xs, rows, 0);
    for (int32_t r = 0; r < rows; r++) assert(f32_bits(po[r]) == 0u);
}

static float ref_strip_wmin(float a, float b) {
    if (a != a || b != b) return a + b;
    if (a == 0.0f && b == 0.0f) {
        uint32_t br = f32_bits(a) | f32_bits(b);
        float r;
        memcpy(&r, &br, 4);
        return r;
    }
    return a < b ? a : b;
}

static float ref_strip_wmax(float a, float b) {
    if (a != a || b != b) return a + b;
    if (a == 0.0f && b == 0.0f) {
        uint32_t br = f32_bits(a) & f32_bits(b);
        float r;
        memcpy(&r, &br, 4);
        return r;
    }
    return a > b ? a : b;
}

static float ref_strip_vmax_precise(float a, float b) {
    if (b != b) return a;
    return (b < a) ? a : b;
}

static float ref_strip_fabs(float x) {
    uint32_t bits = f32_bits(x) & 0x7fffffffu;
    float r;
    memcpy(&r, &bits, 4);
    return r;
}

static float ref_strip_floor(float x) {
    float ax = ref_strip_fabs(x);
    if (!(ax < 8388608.0f)) return x;
    int32_t t = (int32_t)x;
    float ft = (float)t;
    if (ft > x) ft -= 1.0f;
    if (ft == 0.0f && (f32_bits(x) & 0x80000000u)) return -0.0f;
    return ft;
}

static int32_t ref_strip_line4(
    float *loc16, float *acc4, const float *line, float tile_left_x, float tile_top_y) {
    float p0_x = line[0] - tile_left_x;
    float p0_y = line[1] - tile_top_y;
    float p1_x = line[2] - tile_left_x;
    float p1_y = line[3] - tile_top_y;
    if (p0_y == p1_y) return 0;
    float dyy = p0_y - p1_y;
    uint32_t db = f32_bits(dyy);
    int dyy_nan = (dyy != dyy);
    float sign = dyy_nan ? dyy : ((db & 0x80000000u) ? -1.0f : 1.0f);
    int32_t dir = dyy_nan ? 0 : ((db & 0x80000000u) ? -1 : 1);
    float top_x = p1_x, top_y = p1_y, bot_x = p0_x, bot_y = p0_y;
    if (p0_y < p1_y) {
        top_x = p0_x; top_y = p0_y;
        bot_x = p1_x; bot_y = p1_y;
    }
    float y_slope = (bot_y - top_y) / (bot_x - top_x);
    float x_slope = 1.0f / y_slope;
    float base_yx = top_y * (-x_slope) + top_x;
    float ys[5];
    for (int c = 0; c < 5; c++) ys[c] = ((float)c - top_x) * y_slope + top_y;
    float ymin[4], ymax[4], acc[4] = {0.0f, 0.0f, 0.0f, 0.0f};
    for (int r = 0; r < 4; r++) {
        ymin[r] = ref_strip_wmax(top_y, (float)r);
        ymax[r] = ref_strip_wmin(bot_y, (float)(r + 1));
    }
    for (int col = 0; col < 4; col++) {
        float ly = ys[col], ry = ys[col + 1], px_rx = (float)(col + 1);
        for (int r = 0; r < 4; r++) {
            float l = ref_strip_wmin(ref_strip_vmax_precise(ly, ymin[r]), ymax[r]);
            float rv = ref_strip_wmin(ref_strip_vmax_precise(ry, ymin[r]), ymax[r]);
            float h = ref_strip_fabs(rv - l);
            float xr = rv * x_slope + base_yx;
            float xl = l * x_slope + base_yx;
            float a = h * (((xr + xl) * (-0.5f)) + px_rx);
            loc16[col * 4 + r] = loc16[col * 4 + r] + (a * sign + acc[r]);
            acc[r] = h * sign + acc[r];
        }
    }
    for (int r = 0; r < 4; r++) acc4[r] = acc4[r] + acc[r];
    return dir;
}

static void ref_strip_flush16(
    float *loc16, uint8_t *out16, const float *acc4,
    int32_t even_odd, int32_t aliasing, int32_t reset_loc) {
    float saved[4] = {0};
    if (reset_loc) memcpy(saved, acc4, sizeof(saved));
    for (int i = 0; i < 16; i++) {
        float a = loc16[i], m;
        if (!even_odd) {
            m = ref_strip_fabs(a) * 255.0f + 0.5f;
        } else {
            float im = ref_strip_floor(a * 0.5f + 0.5f);
            m = 255.0f * ref_strip_fabs((-2.0f) * im + a) + 0.5f;
        }
        int32_t v = (m != m) ? 0 : (m >= 255.0f ? 255 : (m <= 0.0f ? 0 : (int32_t)m));
        out16[i] = (aliasing < 0) ? (uint8_t)v : ((v >= aliasing) ? 255u : 0u);
    }
    if (reset_loc) {
        for (int c = 0; c < 4; c++) memcpy(loc16 + c * 4, saved, sizeof(saved));
    }
}

static void assert_f32_eq_exact(float got, float ref, const char *ctx, int idx) {
    if (got != got && ref != ref) return;
    if (f32_bits(got) != f32_bits(ref)) {
        fprintf(stderr, "FAIL %s[%d]: got=%g (0x%08x) ref=%g (0x%08x)\n",
                ctx, idx, (double)got, f32_bits(got), (double)ref, f32_bits(ref));
        abort();
    }
}

static float f32_from_bits(uint32_t u) {
    float v = 0.0f;
    memcpy(&v, &u, sizeof(v));
    return v;
}

static void test_simd_strip4_parity(void) {
    float pos_inf = f32_from_bits(0x7F800000u);
    float neg_inf = f32_from_bits(0xFF800000u);
    float qnan = f32_from_bits(0x7FC00000u);
    float neg_qnan = f32_from_bits(0xFFC00000u);
    float edge_lines[][6] = {
        /* Horizontal (p0_y == p1_y), including -0.0 == +0.0 and +Inf == +Inf */
        { 0.0f, 1.5f, 4.0f, 1.5f, 0.0f, 0.0f },
        { 0.0f, -0.0f, 3.0f, 0.0f, 0.0f, 0.0f },
        { 1.0f, pos_inf, 2.0f, pos_inf, 0.0f, 0.0f },
        /* Exact integer-column vertical lines (trigger 0.0f * +Inf = NaN in ys[col]) */
        { 0.0f, 0.25f, 0.0f, 3.75f, 0.0f, 0.0f },
        { 1.0f, 3.75f, 1.0f, 0.25f, 0.0f, 0.0f },
        { 2.0f, -1.0f, 2.0f, 5.0f, 0.0f, 0.0f },
        { 3.0f, 4.0f, 3.0f, 0.0f, 0.0f, 0.0f },
        { 4.0f, 0.5f, 4.0f, 3.5f, 0.0f, 0.0f },
        /* Fractional vertical lines & off-tile lines */
        { 1.375f, 0.1f, 1.375f, 3.9f, 0.0f, 0.0f },
        { -2.5f, 0.0f, -2.5f, 4.0f, 0.0f, 0.0f },
        { 6.25f, 4.0f, 6.25f, 0.0f, 0.0f, 0.0f },
        /* Diagonals crossing tile boundaries, negative origins, steep/shallow */
        { 10.25f, 20.125f, 13.75f, 23.875f, 10.0f, 20.0f },
        { 13.75f, 23.875f, 10.25f, 20.125f, 10.0f, 20.0f },
        { -5.3f, -1.7f, 2.9f, 5.4f, -4.0f, 0.0f },
        { 0.001f, 0.0f, 3.999f, 0.002f, 0.0f, 0.0f },
        { 2.0f, -100.0f, 2.0001f, 100.0f, 0.0f, 0.0f },
        /* Extreme finite off-tile lines (must keep existing loc without 0.0f * Inf -> NaN) */
        { f32_from_bits(0x7f400000u), -f32_from_bits(0x71c00000u), f32_from_bits(0x7f000000u), -f32_from_bits(0x71800000u), 0.0f, 0.0f },
        { f32_from_bits(0x7f7fffffu), 0.0f, 2.0f, 3.0f, 0.0f, 0.0f },
        /* Non-finite endpoints */
        { 1.0f, qnan, 2.0f, 3.0f, 0.0f, 0.0f },
        { 1.0f, 0.0f, qnan, 3.0f, 0.0f, 0.0f },
        { 1.0f, neg_inf, 2.0f, pos_inf, 0.0f, 0.0f },
    };

    /* Isolated single-line bit-exact parity for every edge case. */
    for (size_t i = 0; i < sizeof(edge_lines) / sizeof(edge_lines[0]); i++) {
        float loc_g[16], loc_r[16], acc_g[4], acc_r[4], lines_b[12];
        for (int k = 0; k < 16; k++) loc_g[k] = loc_r[k] = (float)(k - 7) * 0.125f;
        for (int k = 0; k < 4; k++) acc_g[k] = acc_r[k] = (float)(k - 1) * 0.25f;
        memset(lines_b, 0, sizeof(lines_b));
        int off = (int)(i % 3) * 4;
        memcpy(lines_b + off, edge_lines[i], 4 * sizeof(float));
        PionArray a_loc = make_arr(loc_g, 16, 4);
        PionArray a_acc = make_arr(acc_g, 4, 4);
        PionArray a_lines = make_arr(lines_b, 12, 4);
        int32_t dg = pion_simd_strip_line4(&a_loc, &a_acc, &a_lines, off, edge_lines[i][4], edge_lines[i][5]);
        int32_t dr = ref_strip_line4(loc_r, acc_r, lines_b + off, edge_lines[i][4], edge_lines[i][5]);
        assert(dg == dr);
        for (int k = 0; k < 16; k++) assert_f32_eq_exact(loc_g[k], loc_r[k], "edge_loc", k);
        for (int k = 0; k < 4; k++) assert_f32_eq_exact(acc_g[k], acc_r[k], "edge_acc", k);
    }

    /* Shallow line with x_slope = +Inf matching vello_common 0.3.0 / strip_accum_line_nonfinite:
     * base_yx = 0 * (-Inf) = NaN, so all 16/16 loc lanes become NaN and flush to alpha=0. */
    {
        float loc_f[16], acc_f[4] = {0}, l_sh[4] = { 0.0f, 0.0f, 4.0f, f32_from_bits(0x00800000u) };
        uint8_t out_f[16] = {0};
        for (int k = 0; k < 16; k++) loc_f[k] = 0.5f;
        PionArray al = make_arr(loc_f, 16, 4), aa = make_arr(acc_f, 4, 4);
        PionArray alin = make_arr(l_sh, 4, 4), ao = make_arr(out_f, 16, 1);
        assert(pion_simd_strip_line4(&al, &aa, &alin, 0, 0.0f, 0.0f) == -1);
        pion_simd_strip_flush16(&al, &ao, 0, &aa, 0, -1, 0);
        for (int k = 0; k < 16; k++) {
            assert(loc_f[k] != loc_f[k]);
            assert(out_f[k] == 0u);
        }
    }

    /* NaN x with finite y difference still returns dir from (p0_y - p1_y);
     * NaN coverage saturates to pre-threshold v=0, so aliasing==0 yields 255. */
    {
        float loc_f[16] = {0}, acc_f[4] = {0}, l_nan[4] = { f32_from_bits(0x7fc01234u), 0.0f, 2.0f, 3.0f };
        uint8_t out_f[16] = {0};
        PionArray al = make_arr(loc_f, 16, 4), aa = make_arr(acc_f, 4, 4);
        PionArray alin = make_arr(l_nan, 4, 4), ao = make_arr(out_f, 16, 1);
        assert(pion_simd_strip_line4(&al, &aa, &alin, 0, 0.0f, 0.0f) == -1);
        loc_f[0] = f32_from_bits(0x7fc01234u);
        pion_simd_strip_flush16(&al, &ao, 0, &aa, 0, 0, 0);
        assert(out_f[0] == 255u);
    }

    /* Sequential accumulation of 500 pseudo-random lines + aliasing cases. */
    uint32_t seed = 0x51A7F010u;
    float loc_g[16] = {0}, loc_r[16] = {0}, acc_g[4] = {0}, acc_r[4] = {0};
    PionArray a_loc = make_arr(loc_g, 16, 4);
    PionArray a_acc = make_arr(acc_g, 4, 4);
    for (int step = 0; step < 500; step++) {
        float l4[4];
        for (int k = 0; k < 4; k++) {
            int32_t rv = (int32_t)(rng_next(&seed) % 1000u) - 300;
            l4[k] = (float)rv * 0.01f;
        }
        float tx = (float)((int32_t)(rng_next(&seed) % 10u) - 5);
        float ty = (float)((int32_t)(rng_next(&seed) % 10u) - 5);
        PionArray a_lines = make_arr(l4, 4, 4);
        int32_t dg = pion_simd_strip_line4(&a_loc, &a_acc, &a_lines, 0, tx, ty);
        int32_t dr = ref_strip_line4(loc_r, acc_r, l4, tx, ty);
        assert(dg == dr);
        for (int k = 0; k < 16; k++) assert_f32_eq_exact(loc_g[k], loc_r[k], "rand_loc", k);
        for (int k = 0; k < 4; k++) assert_f32_eq_exact(acc_g[k], acc_r[k], "rand_acc", k);
    }

    /* Aliasing: loc == acc AND lines == loc. */
    {
        float ag[16], ar[16];
        for (int k = 0; k < 16; k++) ag[k] = ar[k] = (float)(k % 5) * 0.75f;
        PionArray a_alias = make_arr(ag, 16, 4);
        int32_t dg = pion_simd_strip_line4(&a_alias, &a_alias, &a_alias, 4, 0.0f, 0.0f);
        int32_t dr = ref_strip_line4(ar, ar, ar + 4, 0.0f, 0.0f);
        assert(dg == dr);
        for (int k = 0; k < 16; k++) assert_f32_eq_exact(ag[k], ar[k], "alias_line4", k);
    }

    /* Flush16 exhaustive matrix: extreme float values, even_odd, aliasing, reset_loc, out_off, aliasing loc==acc. */
    float flush_vecs[2][16] = {
        {
            0.0f, -0.0f, 0.5f, -0.5f,
            1.0f, -1.0f, 1.5f, -1.5f,
            2.0f, -2.0f, 2.5f, -2.5f,
            1e-7f, -1e-7f, 0.9999999f, -0.9999999f
        },
        {
            1e7f, -1e7f, 8388607.5f, -8388607.5f,
            8388608.0f, -8388608.0f, 1e20f, -1e20f,
            pos_inf, neg_inf, qnan, neg_qnan,
            0.0019607844f, 0.9980392f, 3.0019608f, -3.5019608f
        }
    };
    const int32_t aliasings[] = { -1, 0, 1, 127, 128, 255, 256 };
    const int32_t offs[] = { 0, 1, 3, 16 };
    float reset_acc[4] = { 0.25f, -0.5f, 1.0f, -0.0f };
    PionArray a_racc = make_arr(reset_acc, 4, 4);
    PionArray a_empty_f = make_arr(NULL, 0, 4);

    for (int vi = 0; vi < 2; vi++) {
        for (int eo = 0; eo <= 1; eo++) {
            for (size_t ai = 0; ai < sizeof(aliasings) / sizeof(aliasings[0]); ai++) {
                for (int rl = 0; rl <= 1; rl++) {
                    for (size_t oi = 0; oi < sizeof(offs) / sizeof(offs[0]); oi++) {
                        float lg[16], lr[16];
                        uint8_t og[48], or_b[48];
                        memcpy(lg, flush_vecs[vi], sizeof(lg));
                        memcpy(lr, flush_vecs[vi], sizeof(lr));
                        memset(og, 0xA5, sizeof(og));
                        memset(or_b, 0xA5, sizeof(or_b));
                        PionArray al = make_arr(lg, 16, 4);
                        PionArray ao = make_arr(og, 48, 1);
                        PionArray *acc_arg = rl ? &a_racc : &a_empty_f;
                        pion_simd_strip_flush16(&al, &ao, offs[oi], acc_arg, eo, aliasings[ai], rl);
                        ref_strip_flush16(lr, or_b + offs[oi], reset_acc, eo, aliasings[ai], rl);
                        assert(memcmp(og, or_b, sizeof(og)) == 0);
                        for (int k = 0; k < 16; k++) assert_f32_eq_exact(lg[k], lr[k], "flush_loc", k);
                    }
                }
            }
        }
    }

    /* Flush16 with loc == acc and reset_loc == 1. */
    {
        float lg[16], lr[16];
        uint8_t og[16], or_b[16];
        for (int k = 0; k < 16; k++) lg[k] = lr[k] = (float)(k - 5) * 0.2f;
        PionArray al = make_arr(lg, 16, 4);
        PionArray ao = make_arr(og, 16, 1);
        pion_simd_strip_flush16(&al, &ao, 0, &al, 1, -1, 1);
        ref_strip_flush16(lr, or_b, lr, 1, -1, 1);
        assert(memcmp(og, or_b, 16) == 0);
        for (int k = 0; k < 16; k++) assert_f32_eq_exact(lg[k], lr[k], "flush_alias", k);
    }
}

/* ── f32 batch lerp / scaled-sum / floor-sum update (SPEC.md §4.2) ──────────
 * Literal per-element IEEE-754 binary32 definitions (every step rounded on its
 * own; this file is compiled with -ffp-contract=off) with an independent
 * bit-level floor (musl floorf), checked bit-for-bit against the runtime. */
static float ref_f32v_canon(float x) {
    return (x != x) ? f32_from_bits(0x7fc00000u) : x;
}

static float ref_f32v_floor(float x) {
    uint32_t u = f32_bits(x);
    int e = (int)((u >> 23) & 0xffu) - 0x7f;
    if (e >= 23) return x;
    if (e >= 0) {
        uint32_t m = 0x007fffffu >> e;
        if ((u & m) == 0) return x;
        if (u >> 31) u += m;
        u &= ~m;
        return f32_from_bits(u);
    }
    if ((u >> 31) == 0) return f32_from_bits(0u);
    if (u << 1) return -1.0f;
    return x;
}

static float ref_f32v_lerp(float a, float b, float w) {
    volatile float nw = f32_from_bits(f32_bits(w) ^ 0x80000000u);
    volatile float u = a * nw;
    volatile float v = a + u;
    volatile float z = b * w;
    volatile float r = v + z;
    return ref_f32v_canon(r);
}

static float ref_f32v_scaled(float base, float l, float r, float k) {
    volatile float s = l + r;
    volatile float t = s * k;
    volatile float res = base + t;
    return ref_f32v_canon(res);
}

static float ref_f32v_floor_upd(float base, float l, float r, float bias, float k, int subtract) {
    volatile float s = l + r;
    volatile float u = (bias == 0.0f) ? s : s + bias;
    volatile float m = u * k;
    volatile float t = ref_f32v_floor(m);
    volatile float res = subtract ? base - t : base + t;
    return ref_f32v_canon(res);
}

static const uint32_t g_f32v_edges[] = {
    0x00000000u, 0x80000000u, 0x3f800000u, 0xbf800000u, 0x3f000000u, 0xbf000000u,
    0x3fc00000u, 0xbfc00000u, 0x00000001u, 0x80000001u, 0x007fffffu, 0x807fffffu,
    0x00800000u, 0x80800000u, 0x7f7fffffu, 0xff7fffffu, 0x7f800000u, 0xff800000u,
    0x7fc00000u, 0xffc00000u, 0x7f800001u, 0xff800001u, 0x7fbfffffu, 0x7fc0dead,
    0x4afffffeu, 0xcafffffeu, 0x4affffffu, 0xcaffffffu, 0x4b000000u, 0xcb000000u,
    0x3effffffu, 0xbeffffffu, 0x3f7fffffu, 0xbf7fffffu, 0x3f800001u, 0x3f7ffffeu,
    0x34000000u, 0x00400000u, 0x80400000u, 0x0dc00000u, 0x5f000000u, 0x40490fdbu,
};

static float f32v_rand_val(uint32_t *seed) {
    uint32_t r = rng_next(seed);
    uint32_t sel = r & 7u;
    if (sel == 0) return f32_from_bits(g_f32v_edges[(r >> 8) % (sizeof(g_f32v_edges) / sizeof(g_f32v_edges[0]))]);
    if (sel == 1) return f32_from_bits(rng_next(seed));
    /* Mostly moderate magnitudes so the arithmetic cancels and rounds. */
    uint32_t mant = rng_next(seed) & 0x007fffffu;
    uint32_t ex = 100u + ((r >> 8) % 60u);
    return f32_from_bits(((r >> 31) << 31) | (ex << 23) | mant);
}

static void f32v_check(const float *got, const float *ref, int n, const char *ctx, int round) {
    for (int i = 0; i < n; i++) {
        if (f32_bits(got[i]) != f32_bits(ref[i])) {
            fprintf(stderr, "FAIL %s round %d lane %d/%d: got 0x%08x ref 0x%08x\n",
                    ctx, round, i, n, f32_bits(got[i]), f32_bits(ref[i]));
            abort();
        }
    }
}

#define F32V_CAP 600
static void test_simd_f32v_parity(void) {
    static const int lens[] = { 0, 1, 2, 3, 4, 5, 7, 8, 9, 15, 16, 17, 31, 32, 33, 257 };
    static float A[F32V_CAP], B[F32V_CAP], W[F32V_CAP], D[F32V_CAP], R[F32V_CAP];
    static float buf[F32V_CAP + 16], rbuf[F32V_CAP + 16];
    uint32_t seed = 0x9e3779b9u;

    /* Anti-FMA discriminators (all 17 lanes cover AVX2 / SSE2|NEON / scalar tail). */
    for (int i = 0; i < 17; i++) {
        A[i] = -1.0f;                      /* base */
        B[i] = f32_from_bits(0x3f800001u); /* l = 1 + 2^-23 */
        W[i] = 0.0f;                       /* r = +0 */
        D[i] = f32_from_bits(0xdeadbeefu);
    }
    pion_simd_add_scaled_sum_f32(D, A, B, W, f32_from_bits(0x3f7ffffeu) /* 1 - 2^-23 */, 17);
    for (int i = 0; i < 17; i++) {
        if (f32_bits(D[i]) != 0x00000000u) {
            fprintf(stderr, "FAIL add_scaled_sum anti-FMA lane %d: 0x%08x (FMA gives -2^-46 = 0xa8800000)\n", i, f32_bits(D[i]));
            abort();
        }
    }
    for (int i = 0; i < 17; i++) {
        A[i] = f32_from_bits(0x3f800001u); /* a = 1 + 2^-23 */
        B[i] = 0.0f;                       /* b = +0 */
        W[i] = f32_from_bits(0x3f7ffffeu); /* w = 1 - 2^-23 */
    }
    pion_simd_lerp_f32(D, A, B, W, 17);
    for (int i = 0; i < 17; i++) {
        if (f32_bits(D[i]) != 0x34000000u) {
            fprintf(stderr, "FAIL lerp anti-FMA lane %d: 0x%08x (want 2^-23 = 0x34000000; FMA gives 0x34000001)\n", i, f32_bits(D[i]));
            abort();
        }
    }

    /* n == 0 never touches memory (NULL is fine). */
    pion_simd_lerp_f32(NULL, NULL, NULL, NULL, 0);
    pion_simd_add_scaled_sum_f32(NULL, NULL, NULL, NULL, 1.0f, 0);
    pion_simd_floor_sum_update_f32(NULL, NULL, NULL, NULL, 1.0f, 1.0f, 1, 0);

    static const uint32_t scalars[] = {
        0x00000000u, 0x80000000u, 0x3f800000u, 0xbf800000u, 0x3f000000u, 0x41200000u,
        0x3dcccccdu, 0xc2c80000u, 0x00000001u, 0x7f800000u, 0xff800000u, 0x7fc00000u,
        0x7f800001u, 0x7f7fffffu, 0x3f7ffffeu, 0xbe99999au,
    };
    const int ns = (int)(sizeof(scalars) / sizeof(scalars[0]));
    long long lanes = 0;
    int overlap_pairs[9] = { 0 };
    for (int round = 0; round < 400; round++) {
        int n = lens[round % (int)(sizeof(lens) / sizeof(lens[0]))];
        if (round >= 300) n = F32V_CAP;
        for (int i = 0; i < F32V_CAP; i++) {
            A[i] = f32v_rand_val(&seed);
            B[i] = f32v_rand_val(&seed);
            W[i] = f32v_rand_val(&seed);
            D[i] = f32_from_bits(rng_next(&seed));
        }
        float k = f32_from_bits(scalars[(round / 3) % ns]);
        float bias = f32_from_bits(scalars[(round / 7) % ns]);
        if (round % 5 == 4) k = f32v_rand_val(&seed);
        if (round % 11 == 10) bias = f32v_rand_val(&seed);
        int sub = round & 1;

        /* lerp(dst, a, b, w) */
        memcpy(R, D, sizeof(R));
        for (int i = 0; i < n; i++) R[i] = ref_f32v_lerp(A[i], B[i], W[i]);
        pion_simd_lerp_f32(D, A, B, W, n);
        f32v_check(D, R, F32V_CAP, "lerp", round);

        /* add_scaled_sum(dst, base, l, r, k) */
        for (int i = 0; i < n; i++) R[i] = ref_f32v_scaled(A[i], B[i], W[i], k);
        pion_simd_add_scaled_sum_f32(D, A, B, W, k, n);
        f32v_check(D, R, F32V_CAP, "add_scaled_sum", round);

        /* floor_sum_update(dst, base, l, r, bias, k, subtract) both signs */
        for (int i = 0; i < n; i++) R[i] = ref_f32v_floor_upd(A[i], B[i], W[i], bias, k, sub);
        pion_simd_floor_sum_update_f32(D, A, B, W, bias, k, sub, n);
        f32v_check(D, R, F32V_CAP, "floor_sum_update", round);
        for (int i = 0; i < n; i++) R[i] = ref_f32v_floor_upd(A[i], B[i], W[i], bias, k, !sub);
        pion_simd_floor_sum_update_f32(D, A, B, W, bias, k, !sub, n);
        f32v_check(D, R, F32V_CAP, "floor_sum_update(!sub)", round);

        /* In place dst == base and mirrored l == r (old lane values). */
        memcpy(D, A, sizeof(D));
        for (int i = 0; i < n; i++) R[i] = ref_f32v_scaled(A[i], B[i], B[i], k);
        memcpy(R + n, D + n, sizeof(float) * (size_t)(F32V_CAP - n));
        pion_simd_add_scaled_sum_f32(D, D, B, B, k, n);
        f32v_check(D, R, F32V_CAP, "add_scaled_sum(dst==base, l==r)", round);
        memcpy(D, A, sizeof(D));
        for (int i = 0; i < n; i++) R[i] = ref_f32v_floor_upd(A[i], B[i], B[i], bias, k, sub);
        memcpy(R + n, D + n, sizeof(float) * (size_t)(F32V_CAP - n));
        pion_simd_floor_sum_update_f32(D, D, B, B, bias, k, sub, n);
        f32v_check(D, R, F32V_CAP, "floor_sum_update(dst==base, l==r)", round);
        memcpy(D, W, sizeof(D));
        for (int i = 0; i < n; i++) R[i] = ref_f32v_lerp(A[i], B[i], W[i]);
        memcpy(R + n, D + n, sizeof(float) * (size_t)(F32V_CAP - n));
        pion_simd_lerp_f32(D, A, B, D, n);
        f32v_check(D, R, F32V_CAP, "lerp(dst==w)", round);
        memcpy(D, A, sizeof(D));
        for (int i = 0; i < n; i++) R[i] = ref_f32v_lerp(A[i], A[i], A[i]);
        memcpy(R + n, D + n, sizeof(float) * (size_t)(F32V_CAP - n));
        pion_simd_lerp_f32(D, D, D, D, n);
        f32v_check(D, R, F32V_CAP, "lerp(dst==a==b==w)", round);

        /* Partial dst/input overlap: forward element-by-element semantics.
         * Rounds rotate all 9 (op, overlapped input slot) pairs. */
        if (n <= F32V_CAP - 8) {
            static const int shifts[] = { -5, -3, -1, 1, 2, 3, 4, 5 };
            int sh = shifts[round % 8];
            int op = round % 3;
            int slot = (round / 3) % 3;
            for (int i = 0; i < F32V_CAP + 16; i++) buf[i] = f32v_rand_val(&seed);
            memcpy(rbuf, buf, sizeof(buf));
            float *dstp = buf + 8 + sh, *rdst = rbuf + 8 + sh;
            float *rsrc = rbuf + 8;
            const float *in[3] = { A, B, W };
            in[slot] = buf + 8;
            for (int i = 0; i < n; i++) {
                float x0 = slot == 0 ? rsrc[i] : A[i];
                float x1 = slot == 1 ? rsrc[i] : B[i];
                float x2 = slot == 2 ? rsrc[i] : W[i];
                if (op == 0) rdst[i] = ref_f32v_lerp(x0, x1, x2);
                else if (op == 1) rdst[i] = ref_f32v_scaled(x0, x1, x2, k);
                else rdst[i] = ref_f32v_floor_upd(x0, x1, x2, bias, k, sub);
            }
            if (op == 0) pion_simd_lerp_f32(dstp, (void *)in[0], (void *)in[1], (void *)in[2], n);
            else if (op == 1) pion_simd_add_scaled_sum_f32(dstp, (void *)in[0], (void *)in[1], (void *)in[2], k, n);
            else pion_simd_floor_sum_update_f32(dstp, (void *)in[0], (void *)in[1], (void *)in[2], bias, k, sub, n);
            f32v_check(buf, rbuf, F32V_CAP + 16, "partial overlap", round);
            overlap_pairs[op * 3 + slot]++;
        }
        lanes += 9LL * n;
    }
    for (int j = 0; j < 9; j++) {
        if (overlap_pairs[j] == 0) {
            fprintf(stderr, "FAIL: partial overlap (op %d, slot %d) never exercised\n", j / 3, j % 3);
            abort();
        }
    }
    printf("f32v: %lld lanes bit-exact (lerp / add_scaled_sum / floor_sum_update, anti-FMA, aliasing)\n", lanes);
}

/* ---- byte / substring search (pion_simd_bytes.c) ------------------------ */

static void sb_fail(const char *what, int level, int64_t got, int64_t want, int64_t n, int64_t m) {
    fprintf(stderr, "FAIL: simd_bytes %s level=%d got=%lld want=%lld n=%lld m=%lld\n", what, level,
            (long long)got, (long long)want, (long long)n, (long long)m);
    abort();
}

static int32_t ref_find1(const uint8_t *h, int32_t s, int32_t e, uint8_t c) {
    for (int32_t i = s; i < e; i++) if (h[i] == c) return i;
    return -1;
}

static int32_t ref_find2(const uint8_t *h, int32_t s, int32_t e, uint8_t a, uint8_t b) {
    for (int32_t i = s; i < e; i++) if (h[i] == a || h[i] == b) return i;
    return -1;
}

static int32_t ref_find3(const uint8_t *h, int32_t s, int32_t e, uint8_t a, uint8_t b, uint8_t c) {
    for (int32_t i = s; i < e; i++) if (h[i] == a || h[i] == b || h[i] == c) return i;
    return -1;
}

static int32_t ref_find4(const uint8_t *h, int32_t s, int32_t e, uint8_t a, uint8_t b, uint8_t c, uint8_t d) {
    for (int32_t i = s; i < e; i++) if (h[i] == a || h[i] == b || h[i] == c || h[i] == d) return i;
    return -1;
}

static int32_t ref_find_as2(const uint8_t *h, int32_t s, int32_t e, uint8_t a, uint8_t b) {
    for (int32_t i = s; i < e; i++) {
        uint8_t v = h[i];
        if (v < 0x20 || v >= 0x80 || v == a || v == b) return i;
    }
    return -1;
}

static int32_t ref_find_co2(const uint8_t *h, int32_t s, int32_t e, uint8_t a, uint8_t b) {
    for (int32_t i = s; i < e; i++) if (h[i] < 0x20 || h[i] == a || h[i] == b) return i;
    return -1;
}

static int32_t ref_findsub(const uint8_t *h, int32_t s, int32_t e, const uint8_t *nd, int32_t m) {
    if (m == 0) return s;
    for (int32_t i = s; i + m <= e; i++) if (memcmp(h + i, nd, (size_t)m) == 0) return i;
    return -1;
}

/* `PionString` with `len` bytes copied from `src` (NUL-terminated) in `store`. */
static void *sb_mkstr(int64_t *store, const uint8_t *src, int64_t len) {
    PionString *ps = (PionString *)store;
    ps->len = len;
    if (len > 0) memcpy(ps->data, src, (size_t)len);
    ps->data[len] = 0;
    return ps;
}

static void sb_check_sub(int level, PionBytes *hb, void *hs, int32_t s, int32_t e, const uint8_t *nd, int32_t m,
                         int64_t *nstore) {
    PionBytes nb = { m, m, (uint8_t *)nd };
    int32_t want = ref_findsub(hb->data, s, e, nd, m);
    int32_t got = pion_simd_find_bytes(hb, s, e, &nb);
    if (got != want) sb_fail("find_bytes", level, got, want, e - s, m);
    got = pion_simd_find_str(hs, s, e, sb_mkstr(nstore, nd, m));
    if (got != want) sb_fail("find_str", level, got, want, e - s, m);
    /* The needle as a range of a larger buffer, with other bytes on both sides. */
    int32_t at = 1 + (m + e) % 9;
    uint8_t *nr = (uint8_t *)nstore;
    memset(nr, 0xEE, (size_t)at);
    memcpy(nr + at, nd, (size_t)m);
    nr[at + m] = 0xEE;
    PionBytes rb = { at + m + 1, at + m + 1, nr };
    got = pion_simd_find_range_bytes(hb, s, e, &rb, at, at + m);
    if (got != want) sb_fail("find_range_bytes", level, got, want, e - s, m);
}

static void test_simd_bytes_parity(void) {
    pion_simd_bytes_level = -1;
    PionBytes probe_b = { 1, 1, (uint8_t *)"x" };
    (void)pion_simd_find_byte_bytes(&probe_b, 0, 1, 'x');
    /* Without a runtime probe (NEON) the level stays -1 and 1 is the vector path. */
    int32_t top = pion_simd_bytes_level < 0 ? 1 : pion_simd_bytes_level;
    enum { CAP = 4096 + 64 };
    static uint8_t hay[CAP];
    static int64_t hstore[CAP / 8 + 4];
    static int64_t nstore[CAP / 8 + 8];
    static uint8_t needle[CAP];
    static const int32_t lens[] = { 0, 1, 2, 3, 15, 16, 17, 31, 32, 33, 47, 63, 64, 65, 100, 257, 1000 };
    static const int32_t mlens[] = { 0, 1, 2, 3, 4, 7, 15, 16, 17, 31, 32, 33, 64 };
    long checks = 0;
    for (int32_t level = 0; level <= top; level++) {
        pion_simd_bytes_level = level;
        uint32_t seed = 0x9E3779B9u ^ (uint32_t)level;
        for (size_t li = 0; li < sizeof(lens) / sizeof(lens[0]); li++) {
            int32_t n = lens[li];
            for (int alpha = 0; alpha < 3; alpha++) {
                /* alphabets: {a,b}, 4 letters, all 256 byte values (incl. 0x00 and 0xFF) */
                uint32_t asz = alpha == 0 ? 2u : (alpha == 1 ? 4u : 256u);
                for (int32_t align = 0; align < 3; align++) {
                    int32_t base = align * 7;
                    for (int32_t i = 0; i < base + n + 32; i++) {
                        uint32_t r = rng_next(&seed) % asz;
                        hay[i] = alpha == 2 ? (uint8_t)r : (uint8_t)('a' + r);
                    }
                    PionBytes hb = { base + n, base + n, hay };
                    void *hs = sb_mkstr(hstore, hay, base + n);
                    int32_t s = base, e = base + n;
                    /* single bytes and pairs, including both extreme byte values */
                    static const int32_t probes[] = { 'a', 'b', 'c', 'd', 0, 255, 0x161, -1 };
                    for (size_t pi = 0; pi < sizeof(probes) / sizeof(probes[0]); pi++) {
                        int32_t c = probes[pi];
                        int32_t want = ref_find1(hay, s, e, (uint8_t)c);
                        int32_t got = pion_simd_find_byte_bytes(&hb, s, e, c);
                        if (got != want) sb_fail("find_byte_bytes", level, got, want, n, 1);
                        got = pion_simd_find_byte_str(hs, s, e, c);
                        if (got != want) sb_fail("find_byte_str", level, got, want, n, 1);
                        int32_t c2 = probes[(pi + 3) % (sizeof(probes) / sizeof(probes[0]))];
                        int32_t c3 = probes[(pi + 5) % (sizeof(probes) / sizeof(probes[0]))];
                        int32_t c4 = probes[(pi + 7) % (sizeof(probes) / sizeof(probes[0]))];
                        want = ref_find2(hay, s, e, (uint8_t)c, (uint8_t)c2);
                        got = pion_simd_find_any2_bytes(&hb, s, e, c, c2);
                        if (got != want) sb_fail("find_any2_bytes", level, got, want, n, 2);
                        got = pion_simd_find_any2_str(hs, s, e, c, c2);
                        if (got != want) sb_fail("find_any2_str", level, got, want, n, 2);
                        want = ref_find3(hay, s, e, (uint8_t)c, (uint8_t)c2, (uint8_t)c3);
                        got = pion_simd_find_any3_bytes(&hb, s, e, c, c2, c3);
                        if (got != want) sb_fail("find_any3_bytes", level, got, want, n, 3);
                        got = pion_simd_find_any3_str(hs, s, e, c, c2, c3);
                        if (got != want) sb_fail("find_any3_str", level, got, want, n, 3);
                        want = ref_find4(hay, s, e, (uint8_t)c, (uint8_t)c2, (uint8_t)c3, (uint8_t)c4);
                        got = pion_simd_find_any4_bytes(&hb, s, e, c, c2, c3, c4);
                        if (got != want) sb_fail("find_any4_bytes", level, got, want, n, 4);
                        got = pion_simd_find_any4_str(hs, s, e, c, c2, c3, c4);
                        if (got != want) sb_fail("find_any4_str", level, got, want, n, 4);
                        want = ref_find_as2(hay, s, e, (uint8_t)c, (uint8_t)c2);
                        got = pion_simd_find_ascii_special2_bytes(&hb, s, e, c, c2);
                        if (got != want) sb_fail("find_ascii_special2_bytes", level, got, want, n, 2);
                        got = pion_simd_find_ascii_special2_str(hs, s, e, c, c2);
                        if (got != want) sb_fail("find_ascii_special2_str", level, got, want, n, 2);
                        want = ref_find_co2(hay, s, e, (uint8_t)c, (uint8_t)c2);
                        got = pion_simd_find_ctrl_or2_bytes(&hb, s, e, c, c2);
                        if (got != want) sb_fail("find_ctrl_or2_bytes", level, got, want, n, 2);
                        got = pion_simd_find_ctrl_or2_str(hs, s, e, c, c2);
                        if (got != want) sb_fail("find_ctrl_or2_str", level, got, want, n, 2);
                        checks += 12;
                    }
                    for (size_t mi = 0; mi < sizeof(mlens) / sizeof(mlens[0]); mi++) {
                        int32_t m = mlens[mi];
                        /* needle cut from the haystack (a hit), then a random one (usually a miss) */
                        if (n > 0 && m <= n) {
                            int32_t at = s + (int32_t)(rng_next(&seed) % (uint32_t)(n - m + 1));
                            memcpy(needle, hay + at, (size_t)m);
                            sb_check_sub(level, &hb, hs, s, e, needle, m, nstore);
                            /* sub-range starting past the first hit */
                            if (at + 1 <= e) sb_check_sub(level, &hb, hs, at + 1, e, needle, m, nstore);
                            checks += 4;
                        }
                        for (int32_t k = 0; k < m; k++) {
                            uint32_t r = rng_next(&seed) % asz;
                            needle[k] = alpha == 2 ? (uint8_t)r : (uint8_t)('a' + r);
                        }
                        sb_check_sub(level, &hb, hs, s, e, needle, m, nstore);
                        checks += 2;
                    }
                }
            }
        }
        /* Exhaustive length 0..96 and full 0x00..0xFF single-byte placement for any3/any4/ascii_special2. */
        {
            for (int32_t n = 0; n <= 96; n++) {
                int32_t base = n % 11;
                memset(hay, 'A', (size_t)(base + n + 32));
                PionBytes hb = { base + n, base + n, hay };
                void *hs = sb_mkstr(hstore, hay, base + n);
                int32_t s = base, e = base + n;
                if (pion_simd_find_any3_bytes(&hb, s, e, '"', '\\', '\n') != -1)
                    sb_fail("any3_miss", level, 0, -1, n, 3);
                if (pion_simd_find_any4_bytes(&hb, s, e, '"', '\\', '\n', '\r') != -1)
                    sb_fail("any4_miss", level, 0, -1, n, 4);
                if (pion_simd_find_ascii_special2_bytes(&hb, s, e, '"', '\\') != -1)
                    sb_fail("as2_miss", level, 0, -1, n, 2);
                if (pion_simd_find_ascii_special2_str(hs, s, e, '"', '\\') != -1)
                    sb_fail("as2_str_miss", level, 0, -1, n, 2);
                if (n > 0) {
                    int32_t pos = s + (n - 1);
                    static const uint8_t edges[] = { 0x00, 0x01, 0x1F, 0x20, '"', '\\', 0x7E, 0x7F, 0x80, 0xC2, 0xFE, 0xFF };
                    for (size_t ei = 0; ei < sizeof(edges); ei++) {
                        uint8_t ev = edges[ei];
                        hay[pos] = ev;
                        hs = sb_mkstr(hstore, hay, base + n);
                        int32_t want_as2 = ref_find_as2(hay, s, e, '"', '\\');
                        int32_t got_b = pion_simd_find_ascii_special2_bytes(&hb, s, e, 0x100 | '"', 0x200 | '\\');
                        int32_t got_s = pion_simd_find_ascii_special2_str(hs, s, e, '"', '\\');
                        if (got_b != want_as2) sb_fail("as2_edge_bytes", level, got_b, want_as2, n, ev);
                        if (got_s != want_as2) sb_fail("as2_edge_str", level, got_s, want_as2, n, ev);
                        /* Also test passing 0x7F explicitly as b0. */
                        int32_t want_7f = ref_find_as2(hay, s, e, 0x7F, '"');
                        got_b = pion_simd_find_ascii_special2_bytes(&hb, s, e, 0x7F, '"');
                        if (got_b != want_7f) sb_fail("as2_del_bytes", level, got_b, want_7f, n, ev);
                        int32_t want_3 = ref_find3(hay, s, e, 0x1F, '"', 0xFF);
                        got_b = pion_simd_find_any3_bytes(&hb, s, e, 0x1F, '"', -1);
                        if (got_b != want_3) sb_fail("any3_edge_bytes", level, got_b, want_3, n, ev);
                        int32_t want_4 = ref_find4(hay, s, e, 0x00, 0x7F, 0x80, '\\');
                        got_b = pion_simd_find_any4_bytes(&hb, s, e, 0x100, 0x7F, 0x80, '\\');
                        if (got_b != want_4) sb_fail("any4_edge_bytes", level, got_b, want_4, n, ev);
                        checks += 5;
                    }
                    hay[pos] = 'A';
                }
            }
            /* Every byte value 0x00..0xFF tested at a vector-interior lane (offset 17 in a 64-byte buffer). */
            memset(hay, 'A', 64);
            PionBytes hb = { 64, 64, hay };
            for (int v = 0; v < 256; v++) {
                hay[17] = (uint8_t)v;
                void *hs = sb_mkstr(hstore, hay, 64);
                int32_t want = (v < 0x20 || v >= 0x80 || v == '"' || v == '\\') ? 17 : -1;
                int32_t got_b = pion_simd_find_ascii_special2_bytes(&hb, 0, 64, '"', '\\');
                int32_t got_s = pion_simd_find_ascii_special2_str(hs, 0, 64, '"', '\\');
                if (got_b != want) sb_fail("as2_all256_bytes", level, got_b, want, 64, v);
                if (got_s != want) sb_fail("as2_all256_str", level, got_s, want, 64, v);
                checks += 2;
            }
        }
        /* ctrl_or2 over 0x80 .. 0xFE filler, which must never match: every length 0..96 and every hit
         * position, with matching bytes just outside `[start, end)`. */
        for (int32_t n = 0; n <= 96; n++) {
            int32_t s = 1 + n % 11, e = s + n;
            for (int32_t i = 0; i <= e; i++) hay[i] = (uint8_t)(0x80 + (i * 37) % 127);
            hay[s - 1] = 0;
            hay[e] = 0;
            PionBytes hb = { e + 1, e + 1, hay };
            void *hs = sb_mkstr(hstore, hay, e + 1);
            uint8_t *hd = (uint8_t *)((PionString *)hs)->data;
            int32_t got = pion_simd_find_ctrl_or2_bytes(&hb, s, e, '"', '\\');
            if (got != -1) sb_fail("co2_miss", level, got, -1, n, 0);
            got = pion_simd_find_ctrl_or2_str(hs, s, e, '"', '\\');
            if (got != -1) sb_fail("co2_str_miss", level, got, -1, n, 0);
            for (int32_t pos = s; pos < e; pos++) {
                static const uint8_t hits[] = { 0x00, 0x1F, '"', '\\', 0xFF };
                uint8_t old = hay[pos];
                for (size_t k = 0; k < sizeof(hits); k++) {
                    hay[pos] = hd[pos] = hits[k];
                    int32_t b1 = hits[k] == 0xFF ? -1 : 0x200 | '\\';
                    got = pion_simd_find_ctrl_or2_bytes(&hb, s, e, 0x100 | '"', b1);
                    if (got != pos) sb_fail("co2_hit", level, got, pos, n, hits[k]);
                    got = pion_simd_find_ctrl_or2_str(hs, s, e, b1, '"');
                    if (got != pos) sb_fail("co2_str_hit", level, got, pos, n, hits[k]);
                    checks += 2;
                }
                hay[pos] = hd[pos] = old;
            }
        }
        /* Every byte value against every pair of argument values that sits on an edge, in a vector lane and in the tail. */
        {
            static const int32_t args[] = { 0x00, 0x1F, 0x20, '"', '\\', 0x7F, 0x80, 0xBF, 0xE4, 0xFF, 0x1E4 };
            static const int32_t at[] = { 17, 45, 69 };
            const size_t na = sizeof(args) / sizeof(args[0]);
            memset(hay, 'A', 70);
            PionBytes hb = { 70, 70, hay };
            for (int v = 0; v < 256; v++) {
                for (size_t k = 0; k < sizeof(at) / sizeof(at[0]); k++) {
                    hay[at[k]] = (uint8_t)v;
                    void *hs = sb_mkstr(hstore, hay, 70);
                    for (size_t ab = 0; ab < na * na; ab++) {
                        int32_t a = args[ab / na], b = args[ab % na];
                        int32_t want = v == 'A' ? -1 : (v < 0x20 || v == (a & 0xFF) || v == (b & 0xFF)) ? at[k] : -1;
                        int32_t got = pion_simd_find_ctrl_or2_bytes(&hb, 0, 70, a, b);
                        if (got != want) sb_fail("co2_all256_bytes", level, got, want, a * 1000 + b, v);
                        got = pion_simd_find_ctrl_or2_str(hs, 0, 70, a, b);
                        if (got != want) sb_fail("co2_all256_str", level, got, want, a * 1000 + b, v);
                        checks += 2;
                    }
                    hay[at[k]] = 'A';
                }
            }
        }
        /* Periodic / adversarial inputs: the prefilter hands over to Two-Way. */
        {
            static uint8_t big[1 << 20];
            const int32_t nb = 1 << 20;
            static const int32_t ms[] = { 2, 3, 17, 64, 1000, 4096 };
            for (size_t mi = 0; mi < sizeof(ms) / sizeof(ms[0]); mi++) {
                int32_t m = ms[mi];
                PionBytes hb = { nb, nb, big };
                PionBytes ndb = { m, m, needle };
                /* hay "aaa...a", needle "aaa...ab": every start is a candidate, no match */
                memset(big, 'a', (size_t)nb);
                memset(needle, 'a', (size_t)m);
                needle[m - 1] = 'b';
                int32_t got = pion_simd_find_bytes(&hb, 0, nb, &ndb);
                if (got != -1) sb_fail("adversarial a^n / a^(m-1)b", level, got, -1, nb, m);
                /* needle "a...a" + "b" at the very end of hay */
                big[nb - 1] = 'b';
                got = pion_simd_find_bytes(&hb, 0, nb, &ndb);
                if (got != nb - m) sb_fail("adversarial tail hit", level, got, nb - m, nb, m);
                /* needle "ab...a" (first/last equal, middle differs) on "aaa...a" */
                memset(big, 'a', (size_t)nb);
                memset(needle, 'a', (size_t)m);
                if (m > 2) needle[1] = 'b';
                got = pion_simd_find_bytes(&hb, 0, nb, &ndb);
                if (m > 2 && got != -1) sb_fail("adversarial a b^1 a", level, got, -1, nb, m);
                /* periodic needle (abab..) in a long periodic text with one late hit */
                for (int32_t i = 0; i < nb; i++) big[i] = (uint8_t)("abaab"[i % 5]);
                for (int32_t k = 0; k < m; k++) needle[k] = (uint8_t)("abaab"[k % 5]);
                needle[m - 1] ^= 1;
                /* the flipped last byte ('`' or 'c') occurs nowhere in the text */
                int32_t want = -1;
                got = pion_simd_find_bytes(&hb, 0, nb, &ndb);
                if (got != want) sb_fail("periodic", level, got, want, nb, m);
                /* ...so after planting one copy, that copy is the only match */
                memcpy(big + nb - m - 3, needle, (size_t)m);
                want = nb - m - 3;
                got = pion_simd_find_bytes(&hb, 0, nb, &ndb);
                if (got != want) sb_fail("periodic late hit", level, got, want, nb, m);
                checks += 5;
            }
        }
        /* Two-Way on its own over many short periodic needles (budget 0 path is
         * exercised above; here every needle is checked against the reference). */
        {
            static uint8_t h2[2048];
            for (int round = 0; round < 3000; round++) {
                int32_t n = 64 + (int32_t)(rng_next(&seed) % 1500u);
                int32_t m = 2 + (int32_t)(rng_next(&seed) % 40u);
                uint32_t asz = 1u + rng_next(&seed) % 3u;
                for (int32_t i = 0; i < n; i++) h2[i] = (uint8_t)('a' + rng_next(&seed) % asz);
                for (int32_t k = 0; k < m; k++) needle[k] = (uint8_t)('a' + rng_next(&seed) % asz);
                PionBytes hb = { n, n, h2 };
                void *hs = sb_mkstr(hstore, h2, n);
                sb_check_sub(level, &hb, hs, 0, n, needle, m, nstore);
                checks += 2;
            }
        }
    }
    pion_simd_bytes_level = -1;
    printf("simd_bytes parity: levels 0..%d, %ld checks\n", (int)top, checks);
}

static void cmp_check(int level, const uint8_t *p, int32_t as, int32_t an, const uint8_t *q, int32_t bs, int32_t bn) {
    PionBytes a = { as + an, as + an, (uint8_t *)(uintptr_t)p }, b = { bs + bn, bs + bn, (uint8_t *)(uintptr_t)q };
    int32_t n = an < bn ? an : bn, i = 0;
    while (i < n && p[as + i] == q[bs + i]) i++;
    int32_t want = i < n ? (p[as + i] < q[bs + i] ? -1 : 1) : (an > bn) - (an < bn);
    int32_t mm = pion_simd_mismatch_bytes(&a, as, as + an, &b, bs, bs + bn);
    if (mm != i) sb_fail("mismatch_bytes", level, mm, i, an, bn);
    int32_t c = pion_simd_cmp_bytes(&a, as, as + an, &b, bs, bs + bn);
    if (c != want) sb_fail("cmp_bytes", level, c, want, an, bn);
    c = pion_simd_cmp_bytes(&b, bs, bs + bn, &a, as, as + an);
    if (c != -want) sb_fail("cmp_bytes swapped", level, c, -want, an, bn);
}

static void test_simd_cmp_parity(void) {
    static const uint8_t vals[] = { 0x00, 0x01, 0x7F, 0x80, 0xFE, 0xFF };
    enum { NV = 6, MAXN = 100 };
    _Alignas(64) uint8_t a[MAXN + 32], b[MAXN + 32];
    pion_simd_bytes_level = -1;
    static const uint8_t zeros[32];
    PionBytes z = { 32, 32, (uint8_t *)(uintptr_t)zeros };
    (void)pion_simd_mismatch_bytes(&z, 0, 32, &z, 0, 32);
    int32_t top = pion_simd_bytes_level < 0 ? 1 : pion_simd_bytes_level;
    uint32_t seed = 0xC2B2AE35u;
    long checks = 0;
    for (int32_t level = 0; level <= top; level++) {
        pion_simd_bytes_level = level;
        uint32_t turn = 0;
        /* Every pair of alignments mod 32, every length; one differing position each. */
        for (int32_t oa = 0; oa < 32; oa++) {
            for (int32_t ob = 0; ob < 32; ob++) {
                for (int32_t n = 0; n <= MAXN; n++) {
                    if (n) a[oa + n - 1] = b[ob + n - 1] = (uint8_t)rng_next(&seed);
                    cmp_check(level, a, oa, n, b, ob, n);
                    if (n) {
                        int32_t at = (int32_t)(turn++ % (uint32_t)n);
                        uint8_t keep = b[ob + at];
                        b[ob + at] = (uint8_t)(keep ^ 0x80u);
                        cmp_check(level, a, oa, n, b, ob, n);
                        b[ob + at] = keep;
                    }
                    checks += 2;
                }
            }
        }
        /*
         * Every length and differing position with every pair of edge values,
         * a decoy of the opposite sign after it, and both ranges ending
         * exactly at the end of their heap block (ASan sees any overread).
         */
        for (int32_t n = 0; n <= MAXN; n++) {
            int32_t oa = n % 9, ob = (n * 5 + 3) % 11;
            uint8_t *p = (uint8_t *)malloc((size_t)(oa + n) + (oa + n == 0));
            uint8_t *q = (uint8_t *)malloc((size_t)(ob + n) + (ob + n == 0));
            assert(p && q);
            for (int32_t i = 0; i < oa; i++) p[i] = 0xAA;
            for (int32_t i = 0; i < ob; i++) q[i] = 0x55;
            for (int32_t i = 0; i < n; i++) p[oa + i] = q[ob + i] = (uint8_t)rng_next(&seed);
            cmp_check(level, p, oa, n, q, ob, n);
            for (int32_t at = 0; at < n; at++) {
                uint8_t keep = p[oa + at], keep_l = p[oa + n - 1];
                for (int x = 0; x < NV; x++) {
                    for (int y = 0; y < NV; y++) {
                        p[oa + n - 1] = (uint8_t)(x < y ? 0xFF : 0x00);
                        q[ob + n - 1] = (uint8_t)(x < y ? 0x00 : 0xFF);
                        p[oa + at] = vals[x];
                        q[ob + at] = vals[y];
                        cmp_check(level, p, oa, n, q, ob, n);
                        checks++;
                    }
                }
                p[oa + at] = q[ob + at] = keep;
                p[oa + n - 1] = q[ob + n - 1] = keep_l;
            }
            /* Different lengths: a proper prefix is smaller; each block ends at its own range. */
            for (int32_t m = 0; m < n; m++) {
                uint8_t *r = (uint8_t *)malloc((size_t)(ob + m) + (ob + m == 0));
                assert(r);
                memcpy(r, q, (size_t)(ob + m));
                cmp_check(level, p, oa, n, r, ob, m);
                free(r);
                checks++;
            }
            free(p);
            free(q);
        }
    }
    pion_simd_bytes_level = -1;
    printf("simd_{mismatch,cmp}_bytes parity: levels 0..%d, %ld checks\n", (int)top, checks);
}
static void count_check(int level, const uint8_t *p, int32_t start, int32_t n) {
    PionBytes b = { start + n, start + n, (uint8_t *)(uintptr_t)p };
    int32_t want = 0;
    for (int32_t i = 0; i < n; i++) want += (p[start + i] & 0xC0) != 0x80;
    int32_t got = pion_simd_count_chars_bytes(&b, start, start + n);
    if (got != want) sb_fail("count_chars_bytes", level, got, want, start, n);
}

static void test_simd_count_chars_parity(void) {
    static const uint8_t edges[] = { 0x00, 0x7F, 0x80, 0xBF, 0xC0, 0xFF };
    static uint8_t big[40000];
    static const uint8_t zeros[32];
    PionBytes z = { 32, 32, (uint8_t *)(uintptr_t)zeros };
    pion_simd_bytes_level = -1;
    (void)pion_simd_count_chars_bytes(&z, 0, 32);
    int32_t top = pion_simd_bytes_level < 0 ? 1 : pion_simd_bytes_level;
    uint32_t seed = 0x27D4EB2Fu;
    long checks = 0;
    for (int32_t level = 0; level <= top; level++) {
        pion_simd_bytes_level = level;
        /* Each range ends exactly at the end of its heap block (ASan sees any overread). */
        for (int32_t n = 0; n <= 300; n++) {
            for (int32_t start = 0; start < 32; start++) {
                uint8_t *p = (uint8_t *)malloc((size_t)(start + n) + (start + n == 0));
                assert(p);
                for (int32_t i = 0; i < start + n; i++) p[i] = (uint8_t)rng_next(&seed);
                count_check(level, p, start, n);
                for (int32_t i = 0; i < start; i++) p[i] = 0x80;
                for (int32_t i = start; i < start + n; i++) p[i] = edges[rng_next(&seed) % 6u];
                count_check(level, p, start, n);
                free(p);
                checks += 2;
            }
            /* One byte that differs from all the others, at every position. */
            for (int32_t at = 0; at < n; at++) {
                memset(big, 0x80, (size_t)n);
                big[at] = 0xC0;
                count_check(level, big, 0, n);
                memset(big, 0x7F, (size_t)n);
                big[at] = 0xBF;
                count_check(level, big, 0, n);
                checks += 2;
            }
        }
        /* Long runs of one value: the 8-bit lanes must not wrap (255 blocks each). */
        for (int e = 0; e < 6; e++) {
            memset(big, edges[e], sizeof big);
            for (int32_t n = 255 * 16 - 1; n <= (int32_t)sizeof big; n += n < 255 * 16 + 33 ? 1 : 997) {
                count_check(level, big, (int32_t)sizeof big - n, n);
                checks++;
            }
        }
    }
    pion_simd_bytes_level = -1;
    printf("simd_count_chars_bytes parity: levels 0..%d, %ld checks\n", (int)top, checks);
}

static void ones_check(int level, const uint64_t *p, int32_t start, int32_t n) {
    PionArray a = make_arr((void *)(uintptr_t)p, start + n, 8);
    int64_t want = 0;
    for (int32_t i = 0; i < n; i++) {
        for (uint64_t x = p[start + i]; x; x &= x - 1) want++;
    }
    int64_t got = pion_simd_count_ones_u64(&a, start, start + n);
    if (got != want) sb_fail("count_ones_u64", level, got, want, start, n);
}

static void test_simd_count_ones_parity(void) {
    static uint64_t big[1100];
    static const uint64_t fills[] = { 0, ~0ull, 0x5555555555555555ull, 0x8000000000000001ull };
    PionArray z = make_arr(big, 2, 8);
    pion_simd_bytes_level = -1;
    (void)pion_simd_count_ones_u64(&z, 0, 2);
    int32_t top = pion_simd_bytes_level < 0 ? 1 : pion_simd_bytes_level;
    uint32_t seed = 0x51ED270Bu;
    long checks = 0;
    for (int32_t level = 0; level <= top; level++) {
        pion_simd_bytes_level = level;
        /* Each range ends exactly at the end of its heap block (ASan sees any overread). */
        for (int32_t n = 0; n <= 200; n++) {
            for (int32_t start = 0; start < 4; start++) {
                uint64_t *p = (uint64_t *)malloc(8u * (size_t)(start + n) + (start + n == 0));
                assert(p);
                for (int32_t i = 0; i < start + n; i++) {
                    uint64_t hi = rng_next(&seed);
                    p[i] = (hi << 32) ^ rng_next(&seed);
                }
                ones_check(level, p, start, n);
                for (int32_t i = 0; i < start; i++) p[i] = ~0ull;
                for (int32_t i = start; i < start + n; i++) p[i] = fills[rng_next(&seed) % 4u];
                ones_check(level, p, start, n);
                free(p);
                checks += 2;
            }
        }
        /* One set bit, every position of every word of a short range. */
        for (int32_t bit = 0; bit < 7 * 64; bit++) {
            memset(big, 0, 7 * sizeof big[0]);
            big[bit / 64] = 1ull << (bit % 64);
            ones_check(level, big, 0, 7);
            checks++;
        }
        /* Full words: the 8-bit lanes must not wrap (31 blocks each). */
        memset(big, 0xFF, sizeof big);
        for (int32_t n = 60; n <= 1100; n++) {
            ones_check(level, big, 1100 - n, n);
            checks++;
        }
    }
    pion_simd_bytes_level = -1;
    printf("simd_count_ones_u64 parity: levels 0..%d, %ld checks\n", (int)top, checks);
}

extern int32_t pion_simd_crc32_level;
extern int32_t pion_simd_crc32c_level;

static uint32_t crc_reference_poly(uint32_t crc, const uint8_t *p, int n, uint32_t poly) {
    uint32_t r = ~crc;
    while (n--) {
        r ^= *p++;
        for (int k = 0; k < 8; k++)
            r = (r >> 1) ^ ((r & 1) ? poly : 0);
    }
    return ~r;
}

static uint32_t crc_reference(uint32_t crc, const uint8_t *p, int n) {
    return crc_reference_poly(crc, p, n, 0xedb88320u);
}

static uint32_t crc32c_reference(uint32_t crc, const uint8_t *p, int n) {
    return crc_reference_poly(crc, p, n, 0x82f63b78u);
}

static void test_crc32(void) {
    static uint8_t data[1048576 + 67];
    static const int sizes[] = {1, 3, 15, 16, 63, 64, 65, 127, 128, 256, 4096, 1048576};
    PionBytes b = { sizeof(data), sizeof(data), data };
    PionBytes digits = { 9, 9, (uint8_t *)"123456789" };
    uint32_t seed = 123;
    for (size_t i = 0; i < sizeof(data); i++) data[i] = (uint8_t)rng_next(&seed);
    assert(pion_simd_crc32_ieee_bytes(0, &digits, 0, 9) == 0xcbf43926u);
    int top = pion_simd_crc32_level;
    assert(top == 0 || top == 1);
    for (int level = 0; level <= top; level++) {
        pion_simd_crc32_level = level;
        assert(pion_simd_crc32_ieee_bytes(0, &digits, 0, 0) == 0);
        assert(pion_simd_crc32_ieee_bytes(0, &digits, 0, 9) == 0xcbf43926u);
        for (int off = 0; off <= 67; off++) {
            uint32_t want = seed;
            for (int n = 0; n <= 320; n++) {
                assert(pion_simd_crc32_ieee_bytes(seed, &b, off, off + n) == want);
                want = crc_reference(want, data + off + n, 1);
            }
        }
        for (size_t i = 0; i < sizeof(sizes) / sizeof(sizes[0]); i++) {
            int n = sizes[i];
            uint32_t want = crc_reference(seed, data + 67, n);
            assert(pion_simd_crc32_ieee_bytes(seed, &b, 67, 67 + n) == want);
            for (size_t j = 0; j <= i; j++) {
                int cut = 67 + sizes[j];
                uint32_t r = pion_simd_crc32_ieee_bytes(seed, &b, 67, cut);
                assert(pion_simd_crc32_ieee_bytes(r, &b, cut, 67 + n) == want);
            }
        }
    }
    pion_simd_crc32_level = -1;
    printf("CRC-32 IEEE parity: levels 0..%d\n", top);
}

static void test_crc32c(void) {
    static uint8_t data[1048576 + 67];
    static const int sizes[] = {1, 3, 15, 16, 63, 64, 65, 127, 128, 256, 4096, 1048576};
    PionBytes b = { sizeof(data), sizeof(data), data };
    PionBytes digits = { 9, 9, (uint8_t *)"123456789" };
    uint32_t seed = 123;
    for (size_t i = 0; i < sizeof(data); i++) data[i] = (uint8_t)rng_next(&seed);
    assert(pion_simd_crc32c_bytes(0, &digits, 0, 9) == 0xe3069283u);
    int top = pion_simd_crc32c_level;
    assert(top == 0 || top == 1);
    for (int level = 0; level <= top; level++) {
        pion_simd_crc32c_level = level;
        assert(pion_simd_crc32c_bytes(0, &digits, 0, 0) == 0);
        assert(pion_simd_crc32c_bytes(0, &digits, 0, 9) == 0xe3069283u);
        for (int off = 0; off <= 67; off++) {
            uint32_t want = seed;
            for (int n = 0; n <= 320; n++) {
                assert(pion_simd_crc32c_bytes(seed, &b, off, off + n) == want);
                want = crc32c_reference(want, data + off + n, 1);
            }
        }
        for (size_t i = 0; i < sizeof(sizes) / sizeof(sizes[0]); i++) {
            int n = sizes[i];
            uint32_t want = crc32c_reference(seed, data + 67, n);
            assert(pion_simd_crc32c_bytes(seed, &b, 67, 67 + n) == want);
            for (size_t j = 0; j <= i; j++) {
                int cut = 67 + sizes[j];
                uint32_t r = pion_simd_crc32c_bytes(seed, &b, 67, cut);
                assert(pion_simd_crc32c_bytes(r, &b, cut, 67 + n) == want);
            }
        }
    }
    pion_simd_crc32c_level = -1;
    printf("CRC-32C Castagnoli parity: levels 0..%d\n", top);
}

static void ref_blake3_compress(
    const uint32_t cv[8], const uint8_t block[64], uint64_t ctr, uint32_t block_len,
    uint32_t flags, uint32_t out_words[16]
) {
    static const uint32_t IV[8] = {
        0x6A09E667u, 0xBB67AE85u, 0x3C6EF372u, 0xA54FF53Au,
        0x510E527Fu, 0x9B05688Cu, 0x1F83D9ABu, 0x5BE0CD19u,
    };
    static const uint8_t PERM[16] = { 2, 6, 3, 10, 7, 0, 4, 13, 1, 11, 12, 5, 9, 14, 15, 8 };
    uint32_t m[16];
    for (int i = 0; i < 16; i++) {
        m[i] = (uint32_t)block[i * 4 + 0] |
               ((uint32_t)block[i * 4 + 1] << 8) |
               ((uint32_t)block[i * 4 + 2] << 16) |
               ((uint32_t)block[i * 4 + 3] << 24);
    }
    uint32_t s[16] = {
        cv[0], cv[1], cv[2], cv[3], cv[4], cv[5], cv[6], cv[7],
        IV[0], IV[1], IV[2], IV[3],
        (uint32_t)ctr, (uint32_t)(ctr >> 32), block_len, flags,
    };
    for (int r = 0; r < 7; r++) {
        static const uint8_t IDX[8][4] = {
            { 0, 4,  8, 12 }, { 1, 5,  9, 13 }, { 2, 6, 10, 14 }, { 3, 7, 11, 15 },
            { 0, 5, 10, 15 }, { 1, 6, 11, 12 }, { 2, 7,  8, 13 }, { 3, 4,  9, 14 },
        };
        for (int g = 0; g < 8; g++) {
            uint32_t a = s[IDX[g][0]], b = s[IDX[g][1]], c = s[IDX[g][2]], d = s[IDX[g][3]];
            a = a + b + m[g * 2];
            d = ((d ^ a) >> 16) | ((d ^ a) << 16);
            c = c + d;
            b = ((b ^ c) >> 12) | ((b ^ c) << 20);
            a = a + b + m[g * 2 + 1];
            d = ((d ^ a) >> 8) | ((d ^ a) << 24);
            c = c + d;
            b = ((b ^ c) >> 7) | ((b ^ c) << 25);
            s[IDX[g][0]] = a; s[IDX[g][1]] = b; s[IDX[g][2]] = c; s[IDX[g][3]] = d;
        }
        if (r < 6) {
            uint32_t pm[16];
            for (int i = 0; i < 16; i++) pm[i] = m[PERM[i]];
            memcpy(m, pm, sizeof(m));
        }
    }
    for (int i = 0; i < 8; i++) {
        out_words[i] = s[i] ^ s[i + 8];
        out_words[i + 8] = s[i + 8] ^ cv[i];
    }
}

static void test_simd_blake3_parity(void) {
    static const uint32_t IV[8] = {
        0x6A09E667u, 0xBB67AE85u, 0x3C6EF372u, 0xA54FF53Au,
        0x510E527Fu, 0x9B05688Cu, 0x1F83D9ABu, 0x5BE0CD19u,
    };
    static const uint8_t want_1024[32] = {
        0x42,0x21,0x47,0x39,0xf0,0x95,0xa4,0x06,0xf3,0xfc,0x83,0xde,0xb8,0x89,0x74,0x4a,
        0xc0,0x0d,0xf8,0x31,0xc1,0x0d,0xaa,0x55,0x18,0x9b,0x5d,0x12,0x1c,0x85,0x5a,0xf7,
    };
    uint8_t seq[4096 + 17];
    for (int i = 0; i < (int)sizeof(seq); i++) seq[i] = (uint8_t)(i % 251);
    /* Official BLAKE3 len=1024 single-chunk root vector cross-check of our scalar ref. */
    uint32_t rcv[8];
    memcpy(rcv, IV, sizeof(IV));
    for (int blk = 0; blk < 16; blk++) {
        uint32_t fl = (blk == 0 ? 1u : 0u) | (blk == 15 ? (2u | 8u) : 0u);
        uint32_t ow[16];
        ref_blake3_compress(rcv, seq + blk * 64, 0, 64, fl, ow);
        memcpy(rcv, ow, sizeof(rcv));
    }
    uint8_t got_1024[32];
    for (int i = 0; i < 8; i++) {
        got_1024[i * 4 + 0] = (uint8_t)(rcv[i]);
        got_1024[i * 4 + 1] = (uint8_t)(rcv[i] >> 8);
        got_1024[i * 4 + 2] = (uint8_t)(rcv[i] >> 16);
        got_1024[i * 4 + 3] = (uint8_t)(rcv[i] >> 24);
    }
    assert(memcmp(got_1024, want_1024, 32) == 0);

    pion_simd_blake3_level = -1;
    uint32_t key[8], got[32], want[32];
    memcpy(key, IV, sizeof(IV));
    PionArray ak = make_arr(key, 8, 4), ao = make_arr(got, 32, 4);
    PionBytes db = { sizeof(seq), sizeof(seq), seq };
    pion_simd_blake3_hash4_chunks(&ak, &db, 0, 0, 0, &ao);
    int32_t top = pion_simd_blake3_level < 0 ? 1 : pion_simd_blake3_level;
    static const uint64_t ctrs[] = { 0ull, 1ull, 0xFFFFFFFEull, 0xFFFFFFFFull, 0xFFFFFFFFFFFFFFFFull };
    static const uint32_t flgs[] = { 0u, 16u, 32u };
    for (int32_t lvl = 0; lvl <= top; lvl++) {
        pion_simd_blake3_level = lvl;
        for (int off = 0; off <= 17; off += (off == 0 ? 1 : (off == 1 ? 2 : 14))) {
            for (size_t ci = 0; ci < sizeof(ctrs) / sizeof(ctrs[0]); ci++) {
                uint32_t fl = flgs[ci % 3];
                if (ci == 4) {
                    for (int i = 0; i < 8; i++) key[i] = IV[i] ^ (uint32_t)(0x9E3779B9u * (uint32_t)(i + 1));
                } else {
                    memcpy(key, IV, sizeof(IV));
                }
                for (int c = 0; c < 4; c++) {
                    uint32_t cv[8];
                    memcpy(cv, key, sizeof(cv));
                    for (int blk = 0; blk < 16; blk++) {
                        uint32_t bf = fl | (blk == 0 ? 1u : 0u) | (blk == 15 ? 2u : 0u);
                        uint32_t ow[16];
                        ref_blake3_compress(cv, seq + off + c * 1024 + blk * 64, ctrs[ci] + (uint64_t)c, 64, bf, ow);
                        memcpy(cv, ow, sizeof(cv));
                    }
                    memcpy(want + c * 8, cv, sizeof(cv));
                }
                memset(got, 0xAA, sizeof(got));
                pion_simd_blake3_hash4_chunks(&ak, &db, off, ctrs[ci], fl, &ao);
                assert(memcmp(got, want, sizeof(want)) == 0);
            }
        }
    }
    pion_simd_blake3_level = -1;
    /* Batch parity (n_groups = 0..4, unaligned off, ctr wrap, key == out_cvs aliasing). */
    static uint8_t bseq[4 * 4096 + 64];
    for (int i = 0; i < (int)sizeof(bseq); i++) bseq[i] = (uint8_t)((i * 37 + 13) % 251);
    PionBytes bdb = { sizeof(bseq), sizeof(bseq), bseq };
    PionBytes empty_db = { 0, 0, NULL };
    PionArray empty_ao = make_arr(NULL, 0, 4);
    for (int32_t lvl = 0; lvl <= top; lvl++) {
        pion_simd_blake3_level = lvl;
        memcpy(key, IV, sizeof(IV));
        pion_simd_blake3_hash4_chunks_batch(&ak, &empty_db, 0, 0, 0, 0, &empty_ao);
        for (int ng = 1; ng <= 4; ng++) {
            uint32_t bgot[128 + 4], bwant[128];
            int off = ng * 3 + 1;
            uint64_t ctr = (ng == 2) ? 0xFFFFFFFFFFFFFFFCull : (uint64_t)ng * 7ull;
            uint32_t fl = (ng & 1) ? 16u : 32u;
            for (int g = 0; g < ng; g++) {
                PionArray aw = make_arr(bwant + g * 32, 32, 4);
                pion_simd_blake3_hash4_chunks(&ak, &bdb, off + g * 4096, ctr + (uint64_t)(g * 4), fl, &aw);
            }
            memset(bgot, 0xCC, sizeof(bgot));
            PionArray ab = make_arr(bgot, ng * 32 + 4, 4);
            pion_simd_blake3_hash4_chunks_batch(&ak, &bdb, off, ng, ctr, fl, &ab);
            assert(memcmp(bgot, bwant, (size_t)ng * 32u * sizeof(uint32_t)) == 0);
            for (int i = 0; i < 4; i++) assert(bgot[ng * 32 + i] == 0xCCCCCCCCu);
            /* Aliasing key == out_cvs. */
            memcpy(bgot, key, sizeof(key));
            pion_simd_blake3_hash4_chunks_batch(&ab, &bdb, off, ng, ctr, fl, &ab);
            assert(memcmp(bgot, bwant, (size_t)ng * 32u * sizeof(uint32_t)) == 0);
        }
    }
    pion_simd_blake3_level = -1;
    printf("simd_blake3_hash4_chunks(+batch) parity: levels 0..%d OK\n", (int)top);
}

static void test_simd_teddy_parity(void) {
    uint8_t m32[32], m64[64];
    memset(m32, 0, sizeof(m32));
    memset(m64, 0, sizeof(m64));
    /* Bucket 0 matches "ab", "cd"; bucket 1 matches "ef"; bucket 2 matches 0xFF 0x00. */
    uint8_t pairs[4][2] = { { 'a', 'b' }, { 'c', 'd' }, { 'e', 'f' }, { 0xFF, 0x00 } };
    uint8_t bkts[4] = { 1, 1, 2, 4 };
    for (int p = 0; p < 4; p++) {
        uint8_t b0 = pairs[p][0], b1 = pairs[p][1], bk = bkts[p];
        m32[b0 & 15] |= bk; m32[16 + (b0 >> 4)] |= bk;
        m64[b0 & 15] |= bk; m64[16 + (b0 >> 4)] |= bk;
        m64[32 + (b1 & 15)] |= bk; m64[48 + (b1 >> 4)] |= bk;
    }
    PionBytes bm32 = { 32, 32, m32 };
    PionBytes bm64 = { 64, 64, m64 };
    uint8_t hay[200];
    PionBytes bh = { sizeof(hay), sizeof(hay), hay };
    static const int lens[] = { 0, 1, 2, 14, 15, 16, 17, 18, 30, 31, 32, 33, 34, 48, 63, 64, 65, 128 };

    pion_simd_teddy_level = -1;
    (void)pion_simd_teddy_find1_bytes(&bh, 0, 1, &bm32);
    int32_t top = pion_simd_teddy_level < 0 ? 1 : pion_simd_teddy_level;
    for (int32_t lvl = 0; lvl <= top; lvl++) {
        pion_simd_teddy_level = lvl;
        for (size_t li = 0; li < sizeof(lens) / sizeof(lens[0]); li++) {
            int n = lens[li];
            for (int off = 0; off <= 3; off++) {
                memset(hay, 'z', sizeof(hay));
                /* Miss case */
                assert(pion_simd_teddy_find1_bytes(&bh, off, off + n, &bm32) == -1);
                assert(pion_simd_teddy_find2_bytes(&bh, off, off + n, &bm64) == -1);
                /* Hit at every position in range, including across 16B/32B boundaries. */
                for (int pos = 0; pos < n; pos++) {
                    memset(hay, 'z', sizeof(hay));
                    hay[off + pos] = (pos & 1) ? 0xFF : 'a';
                    int got1 = pion_simd_teddy_find1_bytes(&bh, off, off + n, &bm32);
                    assert(got1 == off + pos);
                    if (pos + 1 < n) {
                        memset(hay, 'z', sizeof(hay));
                        hay[off + pos] = pairs[pos & 3][0];
                        hay[off + pos + 1] = pairs[pos & 3][1];
                        int got2 = pion_simd_teddy_find2_bytes(&bh, off, off + n, &bm64);
                        assert(got2 == off + pos);
                    } else if (n >= 1) {
                        /* First byte at very end must NOT match find2. */
                        memset(hay, 'z', sizeof(hay));
                        hay[off + pos] = 'a';
                        if (off + n < (int)sizeof(hay)) hay[off + n] = 'b';
                        assert(pion_simd_teddy_find2_bytes(&bh, off, off + n, &bm64) == -1);
                    }
                }
            }
        }
    }
    /* Exact end-of-allocation heap buffer test for ASan overread detection. */
    pion_simd_teddy_level = top;
    for (int n = 0; n <= 70; n++) {
        uint8_t *hp = (uint8_t *)malloc((size_t)n + (n == 0));
        assert(hp);
        memset(hp, 'z', (size_t)n);
        PionBytes h = { n, n, hp };
        assert(pion_simd_teddy_find1_bytes(&h, 0, n, &bm32) == -1);
        assert(pion_simd_teddy_find2_bytes(&h, 0, n, &bm64) == -1);
        if (n >= 2) {
            hp[n - 2] = 0xFF;
            hp[n - 1] = 0x00;
            assert(pion_simd_teddy_find2_bytes(&h, 0, n, &bm64) == n - 2);
        }
        free(hp);
    }
    pion_simd_teddy_level = -1;
    printf("simd_teddy_find{1,2}_bytes parity: levels 0..%d OK\n", (int)top);
}

static void test_simd_csv_parity(void) {
    uint8_t buf[300];
    uint32_t seed = 0xC5012345u;
    for (size_t i = 0; i < sizeof(buf); i++) {
        uint32_t r = rng_next(&seed) & 15u;
        buf[i] = r == 0 ? ',' : (r == 1 ? '"' : (r == 2 ? '\n' : (r == 3 ? '\r' : (r == 4 ? 0xFF : (uint8_t)('a' + r)))));
    }
    PionBytes db = { sizeof(buf), sizeof(buf), buf };
    uint64_t gd[8], gq[8], gl[8], gc[8];
    uint64_t wd[8], wq[8], wl[8], wc[8];
    PionArray ad = make_arr(gd, 8, 8), aq = make_arr(gq, 8, 8), al = make_arr(gl, 8, 8), ac = make_arr(gc, 8, 8);
    PionArray empty_u64 = make_arr(NULL, 0, 8);

    pion_simd_csv_level = -1;
    assert(pion_simd_csv_masks_bytes(&db, 0, 63, ',', '"', &ad, &aq, &al, &ac) == 0);
    assert(pion_simd_csv_masks_bytes(&db, 0, 128, ',', '"', &empty_u64, &aq, &al, &ac) == 0);
    assert(pion_simd_csv_masks_bytes(&db, 0, 64, ',', '"', &ad, &aq, &al, &ac) == 1);
    int32_t top = pion_simd_csv_level < 0 ? 1 : pion_simd_csv_level;
    for (int32_t lvl = 0; lvl <= top; lvl++) {
        pion_simd_csv_level = lvl;
        for (int off = 0; off <= 17; off++) {
            for (int n = 0; n <= 260; n += (n < 70 ? 1 : 31)) {
                if (off + n > (int)sizeof(buf)) continue;
                int want_blk = n / 64;
                memset(wd, 0, sizeof(wd)); memset(wq, 0, sizeof(wq));
                memset(wl, 0, sizeof(wl)); memset(wc, 0, sizeof(wc));
                for (int b = 0; b < want_blk; b++) {
                    for (int k = 0; k < 64; k++) {
                        uint8_t ch = buf[off + b * 64 + k];
                        uint64_t bit = 1ull << k;
                        if (ch == (uint8_t)',' ) wd[b] |= bit;
                        if (ch == (uint8_t)'"' ) wq[b] |= bit;
                        if (ch == 10u) wl[b] |= bit;
                        if (ch == 13u) wc[b] |= bit;
                    }
                }
                memset(gd, 0xCC, sizeof(gd)); memset(gq, 0xCC, sizeof(gq));
                memset(gl, 0xCC, sizeof(gl)); memset(gc, 0xCC, sizeof(gc));
                /* Pass delim/quote with upper bits set to verify `& 255` masking. */
                int got_blk = pion_simd_csv_masks_bytes(&db, off, off + n, ',' | 0x300, '"' | 0x500, &ad, &aq, &al, &ac);
                assert(got_blk == want_blk);
                if (want_blk > 0) {
                    assert(memcmp(gd, wd, (size_t)want_blk * 8u) == 0);
                    assert(memcmp(gq, wq, (size_t)want_blk * 8u) == 0);
                    assert(memcmp(gl, wl, (size_t)want_blk * 8u) == 0);
                    assert(memcmp(gc, wc, (size_t)want_blk * 8u) == 0);
                }
            }
        }
        /* Short output array caps blocks written. */
        PionArray aq2 = make_arr(gq, 2, 8);
        assert(pion_simd_csv_masks_bytes(&db, 0, 256, ',', '"', &ad, &aq2, &al, &ac) == 2);
    }
    pion_simd_csv_level = -1;
    printf("simd_csv_masks_bytes parity: levels 0..%d OK\n", (int)top);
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
            PionBytes bd = { 600, 600, dst_got };

            for (size_t ri = 0; ri < sizeof(rgbas) / sizeof(rgbas[0]); ri++) {
                uint32_t rgba = rgbas[ri];
                memcpy(dst_ref, dst_got, 600);
                pion_simd_fill_rgba8(&ad, off, n, rgba);
                ref_fill(dst_ref + off, n, rgba);
                assert(memcmp(dst_got, dst_ref, 600) == 0);

                for (int i = 0; i < 600; i++) dst_got[i] = (uint8_t)rng_next(&seed);
                memcpy(dst_ref, dst_got, 600);
                pion_simd_fill_rgba8_bytes(&bd, off, n, rgba);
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
    PionBytes empty_b = { 0, 0, NULL };

    /* n == 0 on NULL data with len == 0 is valid no-op. */
    pion_simd_fill_rgba8(&empty, 0, 0, 0x11223344u);
    pion_simd_fill_rgba8_bytes(&empty_b, 0, 0, 0x11223344u);

    for (int id = 1; id <= 123; id++) {
        check_oob_case(argv[0], id);
    }

    test_simd_p75b_no_fma_golden();
    test_simd_strip4_parity();
    test_simd_f32v_parity();
    test_simd_bytes_parity();
    test_crc32();
    test_simd_cmp_parity();
    test_simd_count_chars_parity();
    test_simd_count_ones_parity();
    test_crc32c();
    test_simd_blake3_parity();
    test_simd_teddy_parity();
    test_simd_csv_parity();
    printf("PASS test_simd (all 5 RGBA8 + P75-B i8/f32 + strip4 + f32v no-FMA kernels + byte/substring/block SIMD + OOB/overlap parity)\n");
    return 0;
}
