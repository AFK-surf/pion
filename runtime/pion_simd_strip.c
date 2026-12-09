/*
 * On-demand Native 4-row sparse-strip coverage & alpha flush runtime
 * (`pion_simd_strip.o` member inside `libpionrt_simd.a`).
 *
 * Compiled as a separate archive member so existing P75-B / W1-B SIMD callers
 * link +0 B of strip4 code and strip4-only callers link +0 B of RGBA8/i8 code.
 *
 * Strictly unfused 0-FMA (`-ffp-contract=off`), bit-exact on all non-NaN
 * outputs across ARM64 NEON, x86_64 SSE2, generic C11 scalar, Native QBE SSA,
 * and Wasm32 `+simd128` (`compiler/src/core/simd_strip.pion`).
 */
#include "pion_rt.h"

#include <stdint.h>
#include <string.h>

#if defined(__GNUC__) || defined(__clang__)
#define PION_STRIP_NOINLINE __attribute__((noinline))
#else
#define PION_STRIP_NOINLINE
#endif

#if defined(__aarch64__) || defined(_M_ARM64)
#include <arm_neon.h>
#define PION_STRIP_NEON 1
#elif defined(__x86_64__) || defined(_M_X64)
#include <emmintrin.h>
#define PION_STRIP_SSE2 1
#endif

static PION_STRIP_NOINLINE void *pion_strip_slice_slow(
    void *obj, int32_t elem_stride, int32_t off, int64_t need) {
    if (!obj) pion_panic_oob((int64_t)off + need, 0);
    const PionArray *a = (const PionArray *)obj;
    if (a->elem_stride != elem_stride) pion_panic_oob(-1, a->len);
    int64_t len = a->len;
    if (off < 0 || need < 0 || (int64_t)off > len || need > len - (int64_t)off) {
        pion_panic_oob((int64_t)off + need, len);
    }
    if (need == 0) return NULL;
    return (uint8_t *)a->data + (size_t)off * (size_t)elem_stride;
}

static inline float *pion_strip_f32_slice(void *obj, int32_t off, int64_t need) {
    if (__builtin_expect(obj != NULL, 1)) {
        const PionArray *a = (const PionArray *)obj;
        if (__builtin_expect(
                a->elem_stride == 4 && off >= 0 &&
                (int64_t)off <= a->len && need <= a->len - (int64_t)off, 1)) {
            return (float *)a->data + (size_t)off;
        }
    }
    return (float *)pion_strip_slice_slow(obj, 4, off, need);
}

static inline uint8_t *pion_strip_u8_slice(void *obj, int32_t off, int64_t need) {
    if (__builtin_expect(obj != NULL, 1)) {
        const PionArray *a = (const PionArray *)obj;
        if (__builtin_expect(
                a->elem_stride == 1 && off >= 0 &&
                (int64_t)off <= a->len && need <= a->len - (int64_t)off, 1)) {
            return (uint8_t *)a->data + (size_t)off;
        }
    }
    return (uint8_t *)pion_strip_slice_slow(obj, 1, off, need);
}

#if !defined(PION_STRIP_NEON) && !defined(PION_STRIP_SSE2)
static inline float pion_strip_f32_wmin(float a, float b) {
    if (a != a || b != b) return a + b;
    if (a == 0.0f && b == 0.0f) {
        uint32_t ba = 0, bb = 0, br;
        memcpy(&ba, &a, 4);
        memcpy(&bb, &b, 4);
        br = ba | bb;
        float r;
        memcpy(&r, &br, 4);
        return r;
    }
    return a < b ? a : b;
}

static inline float pion_strip_f32_wmax(float a, float b) {
    if (a != a || b != b) return a + b;
    if (a == 0.0f && b == 0.0f) {
        uint32_t ba = 0, bb = 0, br;
        memcpy(&ba, &a, 4);
        memcpy(&bb, &b, 4);
        br = ba & bb;
        float r;
        memcpy(&r, &br, 4);
        return r;
    }
    return a > b ? a : b;
}

/* Matches util.pion:112 / IEEE-754 maxNum for vertical-line 0.0f * Inf = NaN safety:
 * if b is NaN -> a; else if b < a -> a; else -> b. */
static inline float pion_strip_f32_vmax_precise(float a, float b) {
    if (b != b) return a;
    return (b < a) ? a : b;
}

static inline float pion_strip_f32_fabs(float x) {
    uint32_t bits = 0;
    memcpy(&bits, &x, 4);
    bits &= 0x7fffffffu;
    float r;
    memcpy(&r, &bits, 4);
    return r;
}

static inline float pion_strip_f32_floor(float x) {
    float ax = pion_strip_f32_fabs(x);
    if (!(ax < 8388608.0f)) return x; /* NaN, +-Inf, or already integer */
    int32_t t = (int32_t)x;
    float ft = (float)t;
    if (ft > x) ft -= 1.0f;
    if (ft == 0.0f) {
        uint32_t bx = 0;
        memcpy(&bx, &x, 4);
        if (bx & 0x80000000u) return -0.0f;
    }
    return ft;
}

static inline int32_t pion_strip_trunc_sat_u8_s(float m) {
    if (m != m) return 0;
    if (m >= 255.0f) return 255;
    if (m <= 0.0f) return 0;
    return (int32_t)m;
}

static inline int32_t pion_strip_line4_scalar_core(
    float *loc16, float *acc4,
    float top_x, float top_y, float bot_y,
    float y_slope, float x_slope, float line_px_base_yx,
    float sign, int32_t dir) {
    float ys[5];
    ys[0] = (0.0f - top_x) * y_slope + top_y;
    ys[1] = (1.0f - top_x) * y_slope + top_y;
    ys[2] = (2.0f - top_x) * y_slope + top_y;
    ys[3] = (3.0f - top_x) * y_slope + top_y;
    ys[4] = (4.0f - top_x) * y_slope + top_y;

    float ymin[4], ymax[4], acc[4] = {0.0f, 0.0f, 0.0f, 0.0f};
    for (int r = 0; r < 4; r++) {
        ymin[r] = pion_strip_f32_wmax(top_y, (float)r);
        ymax[r] = pion_strip_f32_wmin(bot_y, (float)(r + 1));
    }
    for (int col = 0; col < 4; col++) {
        float ly = ys[col];
        float ry = ys[col + 1];
        float px_rx = (float)(col + 1);
        float *dst = loc16 + col * 4;
        for (int r = 0; r < 4; r++) {
            float l = pion_strip_f32_wmin(pion_strip_f32_vmax_precise(ly, ymin[r]), ymax[r]);
            float rv = pion_strip_f32_wmin(pion_strip_f32_vmax_precise(ry, ymin[r]), ymax[r]);
            float h = pion_strip_f32_fabs(rv - l);
            float a = 0.0f;
            if (h != 0.0f) {
                float xr = rv * x_slope + line_px_base_yx;
                float xl = l * x_slope + line_px_base_yx;
                a = h * (((xr + xl) * (-0.5f)) + px_rx);
            }
            dst[r] = dst[r] + (a * sign + acc[r]);
            acc[r] = h * sign + acc[r];
        }
    }
    for (int r = 0; r < 4; r++) {
        acc4[r] = acc4[r] + acc[r];
    }
    return dir;
}

static inline void pion_strip_flush16_scalar_core(
    float *loc16, uint8_t *out16, const float *acc4,
    int32_t even_odd, int32_t aliasing, int32_t reset_loc) {
    float saved_acc[4] = {0.0f, 0.0f, 0.0f, 0.0f};
    if (reset_loc) {
        saved_acc[0] = acc4[0];
        saved_acc[1] = acc4[1];
        saved_acc[2] = acc4[2];
        saved_acc[3] = acc4[3];
    }
    for (int i = 0; i < 16; i++) {
        float a = loc16[i];
        float m;
        if (!even_odd) {
            m = pion_strip_f32_fabs(a) * 255.0f + 0.5f;
        } else {
            float im = pion_strip_f32_floor(a * 0.5f + 0.5f);
            m = 255.0f * pion_strip_f32_fabs((-2.0f) * im + a) + 0.5f;
        }
        int32_t v = pion_strip_trunc_sat_u8_s(m);
        if (aliasing < 0) {
            out16[i] = (uint8_t)v;
        } else {
            out16[i] = (v >= aliasing) ? (uint8_t)255u : (uint8_t)0u;
        }
    }
    if (reset_loc) {
        for (int col = 0; col < 4; col++) {
            float *dst = loc16 + col * 4;
            dst[0] = saved_acc[0];
            dst[1] = saved_acc[1];
            dst[2] = saved_acc[2];
            dst[3] = saved_acc[3];
        }
    }
}
#endif

#if defined(PION_STRIP_NEON)
static inline int32_t pion_strip_line4_neon_core(
    float *loc16, float *acc4,
    float top_x, float top_y, float bot_y,
    float y_slope, float x_slope, float line_px_base_yx,
    float sign, int32_t dir) {
    static const float r_top_c[4] = {0.0f, 1.0f, 2.0f, 3.0f};
    static const float r_bot_c[4] = {1.0f, 2.0f, 3.0f, 4.0f};
    float ys[5];
    ys[0] = (0.0f - top_x) * y_slope + top_y;
    ys[1] = (1.0f - top_x) * y_slope + top_y;
    ys[2] = (2.0f - top_x) * y_slope + top_y;
    ys[3] = (3.0f - top_x) * y_slope + top_y;
    ys[4] = (4.0f - top_x) * y_slope + top_y;

    float32x4_t ymin = vmaxq_f32(vdupq_n_f32(top_y), vld1q_f32(r_top_c));
    float32x4_t ymax = vminq_f32(vdupq_n_f32(bot_y), vld1q_f32(r_bot_c));
    uint32x4_t ymin_nan = vmvnq_u32(vceqq_f32(ymin, ymin));
    float32x4_t v_zero = vdupq_n_f32(0.0f);
    float32x4_t v_xslope = vdupq_n_f32(x_slope);
    float32x4_t v_base = vdupq_n_f32(line_px_base_yx);
    float32x4_t v_nhalf = vdupq_n_f32(-0.5f);
    float32x4_t v_sign = vdupq_n_f32(sign);
    float32x4_t acc = v_zero;

    for (int col = 0; col < 4; col++) {
        float32x4_t ly = vdupq_n_f32(ys[col]);
        float32x4_t ry = vdupq_n_f32(ys[col + 1]);
        float32x4_t px_rx = vdupq_n_f32((float)(col + 1));

        uint32x4_t take_ly = vorrq_u32(ymin_nan, vcltq_f32(ymin, ly));
        uint32x4_t take_ry = vorrq_u32(ymin_nan, vcltq_f32(ymin, ry));
        float32x4_t l = vminq_f32(vbslq_f32(take_ly, ly, ymin), ymax);
        float32x4_t r = vminq_f32(vbslq_f32(take_ry, ry, ymin), ymax);
        float32x4_t h = vabsq_f32(vsubq_f32(r, l));
        float32x4_t xr = vaddq_f32(vmulq_f32(r, v_xslope), v_base);
        float32x4_t xl = vaddq_f32(vmulq_f32(l, v_xslope), v_base);
        float32x4_t a = vmulq_f32(h, vaddq_f32(vmulq_f32(vaddq_f32(xr, xl), v_nhalf), px_rx));
        /* Zero-height lanes (r == l) must contribute +0.0f without 0.0f * Inf -> NaN. */
        a = vreinterpretq_f32_u32(vbicq_u32(vreinterpretq_u32_f32(a), vceqq_f32(h, v_zero)));
        float32x4_t loc_c = vld1q_f32(loc16 + col * 4);
        loc_c = vaddq_f32(loc_c, vaddq_f32(vmulq_f32(a, v_sign), acc));
        vst1q_f32(loc16 + col * 4, loc_c);
        acc = vaddq_f32(vmulq_f32(h, v_sign), acc);
    }
    vst1q_f32(acc4, vaddq_f32(vld1q_f32(acc4), acc));
    return dir;
}

static inline int32x4_t pion_strip_flush_col_neon(
    float32x4_t a, int32_t even_odd, int32_t aliasing) {
    float32x4_t v255 = vdupq_n_f32(255.0f);
    float32x4_t vhalf = vdupq_n_f32(0.5f);
    float32x4_t m;
    if (!even_odd) {
        m = vaddq_f32(vmulq_f32(vabsq_f32(a), v255), vhalf);
    } else {
        float32x4_t im = vrndmq_f32(vaddq_f32(vmulq_f32(a, vhalf), vhalf));
        float32x4_t adj = vaddq_f32(vmulq_f32(vdupq_n_f32(-2.0f), im), a);
        m = vaddq_f32(vmulq_f32(v255, vabsq_f32(adj)), vhalf);
    }
    /* vminq_f32 propagates NaN; vcvtq_s32_f32 saturates and maps NaN -> 0 on ARM64. */
    float32x4_t cl = vminq_f32(m, v255);
    int32x4_t v = vmaxq_s32(vcvtq_s32_f32(cl), vdupq_n_s32(0));
    if (aliasing >= 0) {
        uint32x4_t ge = vcgeq_s32(v, vdupq_n_s32(aliasing));
        v = vreinterpretq_s32_u32(vandq_u32(ge, vdupq_n_u32(255u)));
    }
    return v;
}

static inline void pion_strip_flush16_neon_core(
    float *loc16, uint8_t *out16, const float *acc4,
    int32_t even_odd, int32_t aliasing, int32_t reset_loc) {
    float32x4_t c0 = vld1q_f32(loc16 + 0);
    float32x4_t c1 = vld1q_f32(loc16 + 4);
    float32x4_t c2 = vld1q_f32(loc16 + 8);
    float32x4_t c3 = vld1q_f32(loc16 + 12);
    float32x4_t a4 = reset_loc ? vld1q_f32(acc4) : vdupq_n_f32(0.0f);

    uint32x4_t r0 = vreinterpretq_u32_s32(pion_strip_flush_col_neon(c0, even_odd, aliasing));
    uint32x4_t r1 = vreinterpretq_u32_s32(pion_strip_flush_col_neon(c1, even_odd, aliasing));
    uint32x4_t r2 = vreinterpretq_u32_s32(pion_strip_flush_col_neon(c2, even_odd, aliasing));
    uint32x4_t r3 = vreinterpretq_u32_s32(pion_strip_flush_col_neon(c3, even_odd, aliasing));

    uint16x8_t p01 = vcombine_u16(vmovn_u32(r0), vmovn_u32(r1));
    uint16x8_t p23 = vcombine_u16(vmovn_u32(r2), vmovn_u32(r3));
    uint8x16_t packed = vcombine_u8(vmovn_u16(p01), vmovn_u16(p23));
    vst1q_u8(out16, packed);

    if (reset_loc) {
        vst1q_f32(loc16 + 0, a4);
        vst1q_f32(loc16 + 4, a4);
        vst1q_f32(loc16 + 8, a4);
        vst1q_f32(loc16 + 12, a4);
    }
}
#elif defined(PION_STRIP_SSE2)
static inline __m128 pion_sse_f32x4_wmin(__m128 a, __m128 b) {
    __m128 m1 = _mm_min_ps(a, b);
    __m128 m2 = _mm_min_ps(b, a);
    __m128 unord = _mm_cmpunord_ps(a, b);
    __m128 ord = _mm_or_ps(m1, m2);
    __m128 nan_v = _mm_add_ps(a, b);
    return _mm_or_ps(_mm_andnot_ps(unord, ord), _mm_and_ps(unord, nan_v));
}

static inline __m128 pion_sse_f32x4_wmax(__m128 a, __m128 b) {
    __m128 m1 = _mm_max_ps(a, b);
    __m128 m2 = _mm_max_ps(b, a);
    __m128 unord = _mm_cmpunord_ps(a, b);
    __m128 ord = _mm_and_ps(m1, m2);
    __m128 nan_v = _mm_add_ps(a, b);
    return _mm_or_ps(_mm_andnot_ps(unord, ord), _mm_and_ps(unord, nan_v));
}

static inline __m128 pion_sse_f32x4_floor(__m128 x) {
    const __m128 sign_mask = _mm_set1_ps(-0.0f);
    const __m128 big = _mm_set1_ps(8388608.0f);
    const __m128 one = _mm_set1_ps(1.0f);
    __m128 abs_x = _mm_andnot_ps(sign_mask, x);
    __m128 small = _mm_cmplt_ps(abs_x, big);
    __m128 sx = _mm_and_ps(small, x);
    __m128 t = _mm_cvtepi32_ps(_mm_cvttps_epi32(sx));
    __m128 gt = _mm_cmpgt_ps(t, sx);
    __m128 fl = _mm_sub_ps(t, _mm_and_ps(gt, one));
    __m128 is_zero = _mm_cmpeq_ps(fl, _mm_setzero_ps());
    fl = _mm_or_ps(fl, _mm_and_ps(is_zero, _mm_and_ps(x, sign_mask)));
    return _mm_or_ps(_mm_and_ps(small, fl), _mm_andnot_ps(small, x));
}

static inline int32_t pion_strip_line4_sse2_core(
    float *loc16, float *acc4,
    float top_x, float top_y, float bot_y,
    float y_slope, float x_slope, float line_px_base_yx,
    float sign, int32_t dir) {
    const __m128 r_top = _mm_set_ps(3.0f, 2.0f, 1.0f, 0.0f);
    const __m128 r_bot = _mm_set_ps(4.0f, 3.0f, 2.0f, 1.0f);
    const __m128 sign_mask = _mm_set1_ps(-0.0f);
    const __m128 v_zero = _mm_setzero_ps();
    float ys[5];
    ys[0] = (0.0f - top_x) * y_slope + top_y;
    ys[1] = (1.0f - top_x) * y_slope + top_y;
    ys[2] = (2.0f - top_x) * y_slope + top_y;
    ys[3] = (3.0f - top_x) * y_slope + top_y;
    ys[4] = (4.0f - top_x) * y_slope + top_y;

    __m128 ymin = pion_sse_f32x4_wmax(_mm_set1_ps(top_y), r_top);
    __m128 ymax = pion_sse_f32x4_wmin(_mm_set1_ps(bot_y), r_bot);
    __m128 ymin_nan = _mm_cmpunord_ps(ymin, ymin);
    __m128 v_xslope = _mm_set1_ps(x_slope);
    __m128 v_base = _mm_set1_ps(line_px_base_yx);
    __m128 v_nhalf = _mm_set1_ps(-0.5f);
    __m128 v_sign = _mm_set1_ps(sign);
    __m128 acc = v_zero;

    for (int col = 0; col < 4; col++) {
        __m128 ly = _mm_set1_ps(ys[col]);
        __m128 ry = _mm_set1_ps(ys[col + 1]);
        __m128 px_rx = _mm_set1_ps((float)(col + 1));

        __m128 take_ly = _mm_or_ps(ymin_nan, _mm_cmplt_ps(ymin, ly));
        __m128 take_ry = _mm_or_ps(ymin_nan, _mm_cmplt_ps(ymin, ry));
        __m128 pl = _mm_or_ps(_mm_and_ps(take_ly, ly), _mm_andnot_ps(take_ly, ymin));
        __m128 pr = _mm_or_ps(_mm_and_ps(take_ry, ry), _mm_andnot_ps(take_ry, ymin));
        __m128 l = pion_sse_f32x4_wmin(pl, ymax);
        __m128 r = pion_sse_f32x4_wmin(pr, ymax);
        __m128 h = _mm_andnot_ps(sign_mask, _mm_sub_ps(r, l));
        __m128 xr = _mm_add_ps(_mm_mul_ps(r, v_xslope), v_base);
        __m128 xl = _mm_add_ps(_mm_mul_ps(l, v_xslope), v_base);
        __m128 a = _mm_mul_ps(h, _mm_add_ps(_mm_mul_ps(_mm_add_ps(xr, xl), v_nhalf), px_rx));
        /* Zero-height lanes (r == l) must contribute +0.0f without 0.0f * Inf -> NaN. */
        a = _mm_andnot_ps(_mm_cmpeq_ps(h, v_zero), a);
        __m128 loc_c = _mm_loadu_ps(loc16 + col * 4);
        loc_c = _mm_add_ps(loc_c, _mm_add_ps(_mm_mul_ps(a, v_sign), acc));
        _mm_storeu_ps(loc16 + col * 4, loc_c);
        acc = _mm_add_ps(_mm_mul_ps(h, v_sign), acc);
    }
    _mm_storeu_ps(acc4, _mm_add_ps(_mm_loadu_ps(acc4), acc));
    return dir;
}

static inline __m128i pion_strip_flush_col_sse2(
    __m128 a, int32_t even_odd, int32_t aliasing) {
    const __m128 sign_mask = _mm_set1_ps(-0.0f);
    const __m128 v255 = _mm_set1_ps(255.0f);
    const __m128 vhalf = _mm_set1_ps(0.5f);
    const __m128 vzero = _mm_setzero_ps();
    __m128 m;
    if (!even_odd) {
        m = _mm_add_ps(_mm_mul_ps(_mm_andnot_ps(sign_mask, a), v255), vhalf);
    } else {
        __m128 im = pion_sse_f32x4_floor(_mm_add_ps(_mm_mul_ps(a, vhalf), vhalf));
        __m128 adj = _mm_add_ps(_mm_mul_ps(_mm_set1_ps(-2.0f), im), a);
        m = _mm_add_ps(_mm_mul_ps(v255, _mm_andnot_ps(sign_mask, adj)), vhalf);
    }
    __m128 in_range = _mm_and_ps(_mm_cmpgt_ps(m, vzero), _mm_cmplt_ps(m, v255));
    __m128i vi = _mm_cvttps_epi32(_mm_and_ps(in_range, m));
    __m128i ge255 = _mm_castps_si128(_mm_cmpge_ps(m, v255));
    __m128i v = _mm_or_si128(vi, _mm_and_si128(ge255, _mm_set1_epi32(255)));
    if (aliasing >= 0) {
        __m128i lt = _mm_cmplt_epi32(v, _mm_set1_epi32(aliasing));
        v = _mm_andnot_si128(lt, _mm_set1_epi32(255));
    }
    return v;
}

static inline void pion_strip_flush16_sse2_core(
    float *loc16, uint8_t *out16, const float *acc4,
    int32_t even_odd, int32_t aliasing, int32_t reset_loc) {
    __m128 c0 = _mm_loadu_ps(loc16 + 0);
    __m128 c1 = _mm_loadu_ps(loc16 + 4);
    __m128 c2 = _mm_loadu_ps(loc16 + 8);
    __m128 c3 = _mm_loadu_ps(loc16 + 12);
    __m128 a4 = reset_loc ? _mm_loadu_ps(acc4) : _mm_setzero_ps();

    __m128i r0 = pion_strip_flush_col_sse2(c0, even_odd, aliasing);
    __m128i r1 = pion_strip_flush_col_sse2(c1, even_odd, aliasing);
    __m128i r2 = pion_strip_flush_col_sse2(c2, even_odd, aliasing);
    __m128i r3 = pion_strip_flush_col_sse2(c3, even_odd, aliasing);

    __m128i p01 = _mm_packs_epi32(r0, r1);
    __m128i p23 = _mm_packs_epi32(r2, r3);
    _mm_storeu_si128((__m128i *)out16, _mm_packus_epi16(p01, p23));

    if (reset_loc) {
        _mm_storeu_ps(loc16 + 0, a4);
        _mm_storeu_ps(loc16 + 4, a4);
        _mm_storeu_ps(loc16 + 8, a4);
        _mm_storeu_ps(loc16 + 12, a4);
    }
}
#endif

int32_t pion_simd_strip_line4(
    void *loc, void *acc, void *lines, int32_t line_off,
    float tile_left_x, float tile_top_y) {
    float *loc16 = pion_strip_f32_slice(loc, 0, 16);
    float *acc4 = pion_strip_f32_slice(acc, 0, 4);
    const float *pline = pion_strip_f32_slice(lines, line_off, 4);

    float p0_x = pline[0] - tile_left_x;
    float p0_y = pline[1] - tile_top_y;
    float p1_x = pline[2] - tile_left_x;
    float p1_y = pline[3] - tile_top_y;
    if (p0_y == p1_y) return 0;

    float dyy = p0_y - p1_y;
    uint32_t dyy_bits = 0;
    memcpy(&dyy_bits, &dyy, 4);
    int dyy_nan = (dyy != dyy);
    float sign = dyy_nan ? dyy : ((dyy_bits & 0x80000000u) ? -1.0f : 1.0f);
    int32_t dir = dyy_nan ? 0 : ((dyy_bits & 0x80000000u) ? -1 : 1);

    float top_x = p1_x, top_y = p1_y, bot_x = p0_x, bot_y = p0_y;
    if (p0_y < p1_y) {
        top_x = p0_x; top_y = p0_y;
        bot_x = p1_x; bot_y = p1_y;
    }
    float y_slope = (bot_y - top_y) / (bot_x - top_x);
    float x_slope = 1.0f / y_slope;
    float line_px_base_yx = top_y * (-x_slope) + top_x;

#if defined(PION_STRIP_NEON)
    return pion_strip_line4_neon_core(
        loc16, acc4, top_x, top_y, bot_y, y_slope, x_slope, line_px_base_yx, sign, dir);
#elif defined(PION_STRIP_SSE2)
    return pion_strip_line4_sse2_core(
        loc16, acc4, top_x, top_y, bot_y, y_slope, x_slope, line_px_base_yx, sign, dir);
#else
    return pion_strip_line4_scalar_core(
        loc16, acc4, top_x, top_y, bot_y, y_slope, x_slope, line_px_base_yx, sign, dir);
#endif
}

void pion_simd_strip_flush16(
    void *loc, void *out, int32_t out_off, void *acc,
    int32_t even_odd, int32_t aliasing, int32_t reset_loc) {
    float *loc16 = pion_strip_f32_slice(loc, 0, 16);
    uint8_t *out16 = pion_strip_u8_slice(out, out_off, 16);
    const float *acc4 = reset_loc ? pion_strip_f32_slice(acc, 0, 4) : NULL;

#if defined(PION_STRIP_NEON)
    pion_strip_flush16_neon_core(loc16, out16, acc4, even_odd, aliasing, reset_loc);
#elif defined(PION_STRIP_SSE2)
    pion_strip_flush16_sse2_core(loc16, out16, acc4, even_odd, aliasing, reset_loc);
#else
    pion_strip_flush16_scalar_core(loc16, out16, acc4, even_odd, aliasing, reset_loc);
#endif
}
