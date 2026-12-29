/*
 * On-demand Native `f32` batch lerp / scaled-sum / floor-sum update runtime
 * (`pion_simd_f32.o` member inside `libpionrt_simd.a`).
 *
 * Compiled as a separate archive member so programs that do not call
 * `simd_lerp_f32` / `simd_add_scaled_sum_f32` / `simd_floor_sum_update_f32`
 * (including existing RGBA8 / P75-B / strip4 callers) link +0 B of this code.
 *
 * Exact IEEE-754 binary32 contract (SPEC.md §4.2), every operation rounded
 * to nearest-even on its own (strictly 0-FMA, `-ffp-contract=off`), signed
 * zeros and subnormals preserved, any NaN result written as `0x7fc00000`:
 *   lerp:            dst = (a + a * (-w)) + b * w
 *   add_scaled_sum:  dst = base + (l + r) * k
 *   floor_sum:       u = bias == 0 ? (l + r) : (l + r) + bias
 *                    t = floor(u * k)
 *                    dst = subtract ? base - t : base + t
 * Two exact identities keep every backend branch-free inside the loop:
 *   - `x + (-0.0f) == x` for every non-NaN `x` (including `-0.0f`), so the
 *     `bias == 0` case adds `-0.0f` instead of skipping the add;
 *   - IEEE-754 defines `x - y` as `x + (-y)`, so `subtract` flips the sign
 *     bit of `t` and adds.
 * Results equal the forward element-by-element loop `i = 0 .. n-1` under any
 * aliasing: exact `dst == input` and read-only input overlap run the vector
 * path; any partial `dst`/input overlap falls back to the forward scalar loop
 * on every backend (same guard as Wasm32 `wsimd_emit_partial_overlap_i32`).
 * Bit-identical to the Native QBE SSA fallback and Wasm32 `+simd128`
 * (`compiler/src/core/simd_f32.pion`).
 */
#include "pion_rt.h"

#include <stdint.h>
#include <string.h>

#if defined(__clang__)
#pragma STDC FP_CONTRACT OFF
#endif

#if defined(__aarch64__) || defined(_M_ARM64)
#include <arm_neon.h>
#define PION_F32V_NEON 1
#elif defined(__x86_64__) || defined(_M_X64)
#include <emmintrin.h>
#define PION_F32V_SSE2 1
#if (defined(__GNUC__) || defined(__clang__)) && !(defined(_WIN32) && !defined(__clang__))
#include <immintrin.h>
#include <stdatomic.h>
#define PION_F32V_AVX2_RUNTIME 1
#endif
#endif

#define PION_F32V_CANON_NAN 0x7fc00000u

static inline uint32_t pion_f32v_bits(float x) {
    uint32_t u = 0;
    memcpy(&u, &x, 4);
    return u;
}

static inline float pion_f32v_from_bits(uint32_t u) {
    float x;
    memcpy(&x, &u, 4);
    return x;
}

static inline float pion_f32v_canon(float x) {
    return (x != x) ? pion_f32v_from_bits(PION_F32V_CANON_NAN) : x;
}

/* floor toward -Inf keeping -0.0f; NaN / +-Inf / |x| >= 2^23 pass through. */
static inline float pion_f32v_floor(float x) {
    uint32_t bx = pion_f32v_bits(x);
    float ax = pion_f32v_from_bits(bx & 0x7fffffffu);
    if (!(ax < 8388608.0f)) return x;
    float ft = (float)(int32_t)x;
    if (ft > x) ft -= 1.0f;
    if (ft == 0.0f) return pion_f32v_from_bits(bx & 0x80000000u);
    return ft;
}

static inline float pion_f32v_lerp1(float a, float b, float w) {
    float u = a * pion_f32v_from_bits(pion_f32v_bits(w) ^ 0x80000000u);
    float v = a + u;
    float z = b * w;
    return pion_f32v_canon(v + z);
}

static inline float pion_f32v_scaled1(float base, float l, float r, float k) {
    float s = l + r;
    float t = s * k;
    return pion_f32v_canon(base + t);
}

static inline float pion_f32v_floor1(
    float base, float l, float r, float eff_bias, float k, uint32_t sub_mask) {
    float s = l + r;
    float u = s + eff_bias;
    float t = pion_f32v_floor(u * k);
    t = pion_f32v_from_bits(pion_f32v_bits(t) ^ sub_mask);
    return pion_f32v_canon(base + t);
}

#if defined(PION_F32V_NEON) || defined(PION_F32V_SSE2)
/* Partial overlap of `[d, d + nb)` and `[s, s + nb)` (`d != s`). */
static inline int pion_f32v_ovl(const void *d, const void *s, uintptr_t nb) {
    uintptr_t ud = (uintptr_t)d, us = (uintptr_t)s;
    return ud != us && ((uintptr_t)(ud - us) < nb || (uintptr_t)(us - ud) < nb);
}
#endif

static inline uintptr_t pion_f32v_check_n(int32_t n) {
    if (n < 0) pion_panic_oob((int64_t)n, 0);
    return (uintptr_t)(uint32_t)n * sizeof(float);
}

#if defined(PION_F32V_AVX2_RUNTIME)
static _Atomic int g_pion_f32v_has_avx2 = -1;

static int pion_f32v_probe_avx2(void) {
    uint32_t eax = 0, ebx = 0, ecx = 0, edx = 0;
    __asm__ __volatile__("cpuid" : "=a"(eax), "=b"(ebx), "=c"(ecx), "=d"(edx) : "a"(0), "c"(0));
    if (eax < 7u) return 0;
    __asm__ __volatile__("cpuid" : "=a"(eax), "=b"(ebx), "=c"(ecx), "=d"(edx) : "a"(1), "c"(0));
    /* Require OSXSAVE (bit 27) and AVX (bit 28). */
    if ((ecx & ((1u << 27) | (1u << 28))) != ((1u << 27) | (1u << 28))) return 0;
    uint32_t xcr0_lo = 0, xcr0_hi = 0;
    /* xgetbv (0F 01 D0) with ecx=0, encoded raw so baseline -O2 needs no -mxsave. */
    __asm__ __volatile__(".byte 0x0f, 0x01, 0xd0" : "=a"(xcr0_lo), "=d"(xcr0_hi) : "c"(0));
    (void)xcr0_hi;
    if ((xcr0_lo & 0x6u) != 0x6u) return 0;
    __asm__ __volatile__("cpuid" : "=a"(eax), "=b"(ebx), "=c"(ecx), "=d"(edx) : "a"(7), "c"(0));
    return (ebx & (1u << 5)) != 0u;
}

static inline int pion_f32v_has_avx2(void) {
    int v = atomic_load_explicit(&g_pion_f32v_has_avx2, memory_order_relaxed);
    if (__builtin_expect(v < 0, 0)) {
        v = pion_f32v_probe_avx2();
        atomic_store_explicit(&g_pion_f32v_has_avx2, v, memory_order_relaxed);
    }
    return v;
}

/* AVX2 8-lane blocks only (target "avx2" never enables FMA). Returns lanes done. */
__attribute__((target("avx2"), noinline))
static int32_t pion_f32v_lerp_avx2(
    float *pd, const float *pa, const float *pb, const float *pw, int32_t n) {
    const __m256 sign = _mm256_set1_ps(-0.0f);
    const __m256 canon = _mm256_castsi256_ps(_mm256_set1_epi32((int)PION_F32V_CANON_NAN));
    int32_t i = 0;
    for (; n - i >= 8; i += 8) {
        __m256 a = _mm256_loadu_ps(pa + i);
        __m256 w = _mm256_loadu_ps(pw + i);
        __m256 v = _mm256_add_ps(a, _mm256_mul_ps(a, _mm256_xor_ps(w, sign)));
        __m256 r = _mm256_add_ps(v, _mm256_mul_ps(_mm256_loadu_ps(pb + i), w));
        _mm256_storeu_ps(pd + i, _mm256_blendv_ps(canon, r, _mm256_cmp_ps(r, r, _CMP_ORD_Q)));
    }
    return i;
}

__attribute__((target("avx2"), noinline))
static int32_t pion_f32v_scaled_avx2(
    float *pd, const float *pbase, const float *pl, const float *pr, float k, int32_t n) {
    const __m256 vk = _mm256_set1_ps(k);
    const __m256 canon = _mm256_castsi256_ps(_mm256_set1_epi32((int)PION_F32V_CANON_NAN));
    int32_t i = 0;
    for (; n - i >= 8; i += 8) {
        __m256 t = _mm256_mul_ps(_mm256_add_ps(_mm256_loadu_ps(pl + i), _mm256_loadu_ps(pr + i)), vk);
        __m256 r = _mm256_add_ps(_mm256_loadu_ps(pbase + i), t);
        _mm256_storeu_ps(pd + i, _mm256_blendv_ps(canon, r, _mm256_cmp_ps(r, r, _CMP_ORD_Q)));
    }
    return i;
}

__attribute__((target("avx2"), noinline))
static int32_t pion_f32v_floor_avx2(
    float *pd, const float *pbase, const float *pl, const float *pr,
    float eff_bias, float k, uint32_t sub_mask, int32_t n) {
    const __m256 vk = _mm256_set1_ps(k);
    const __m256 vb = _mm256_set1_ps(eff_bias);
    const __m256 vs = _mm256_castsi256_ps(_mm256_set1_epi32((int)sub_mask));
    const __m256 canon = _mm256_castsi256_ps(_mm256_set1_epi32((int)PION_F32V_CANON_NAN));
    int32_t i = 0;
    for (; n - i >= 8; i += 8) {
        __m256 u = _mm256_add_ps(_mm256_add_ps(_mm256_loadu_ps(pl + i), _mm256_loadu_ps(pr + i)), vb);
        __m256 t = _mm256_round_ps(_mm256_mul_ps(u, vk), _MM_FROUND_TO_NEG_INF | _MM_FROUND_NO_EXC);
        __m256 r = _mm256_add_ps(_mm256_loadu_ps(pbase + i), _mm256_xor_ps(t, vs));
        _mm256_storeu_ps(pd + i, _mm256_blendv_ps(canon, r, _mm256_cmp_ps(r, r, _CMP_ORD_Q)));
    }
    return i;
}
#endif

#if defined(PION_F32V_NEON)
static inline float32x4_t pion_f32v_canon_neon(float32x4_t r) {
    return vbslq_f32(vceqq_f32(r, r), r, vreinterpretq_f32_u32(vdupq_n_u32(PION_F32V_CANON_NAN)));
}
#elif defined(PION_F32V_SSE2)
static inline __m128 pion_f32v_canon_sse2(__m128 r) {
    __m128 ord = _mm_cmpord_ps(r, r);
    __m128 canon = _mm_castsi128_ps(_mm_set1_epi32((int)PION_F32V_CANON_NAN));
    return _mm_or_ps(_mm_and_ps(ord, r), _mm_andnot_ps(ord, canon));
}

/* Bit-exact SSE2 floor (no SSE4.1 roundps): see pion_f32v_floor. */
static inline __m128 pion_f32v_floor_sse2(__m128 x) {
    const __m128 sign_mask = _mm_set1_ps(-0.0f);
    const __m128 big = _mm_set1_ps(8388608.0f);
    const __m128 one = _mm_set1_ps(1.0f);
    __m128 small = _mm_cmplt_ps(_mm_andnot_ps(sign_mask, x), big);
    __m128 sx = _mm_and_ps(small, x);
    __m128 t = _mm_cvtepi32_ps(_mm_cvttps_epi32(sx));
    __m128 fl = _mm_sub_ps(t, _mm_and_ps(_mm_cmpgt_ps(t, sx), one));
    __m128 is_zero = _mm_cmpeq_ps(fl, _mm_setzero_ps());
    fl = _mm_or_ps(fl, _mm_and_ps(is_zero, _mm_and_ps(x, sign_mask)));
    return _mm_or_ps(_mm_and_ps(small, fl), _mm_andnot_ps(small, x));
}
#endif

void pion_simd_lerp_f32(void *dst, void *a, void *b, void *w, int32_t n) {
    uintptr_t nb = pion_f32v_check_n(n);
    float *pd = (float *)dst;
    const float *pa = (const float *)a;
    const float *pb = (const float *)b;
    const float *pw = (const float *)w;
    int32_t i = 0;
    (void)nb;
    if (n == 0) return;
#if defined(PION_F32V_NEON) || defined(PION_F32V_SSE2)
    if (!pion_f32v_ovl(pd, pa, nb) && !pion_f32v_ovl(pd, pb, nb) && !pion_f32v_ovl(pd, pw, nb)) {
#if defined(PION_F32V_AVX2_RUNTIME)
        if (n >= 8 && pion_f32v_has_avx2()) i = pion_f32v_lerp_avx2(pd, pa, pb, pw, n);
#endif
        for (; n - i >= 4; i += 4) {
#if defined(PION_F32V_NEON)
            float32x4_t va = vld1q_f32(pa + i);
            float32x4_t vw = vld1q_f32(pw + i);
            float32x4_t v = vaddq_f32(va, vmulq_f32(va, vnegq_f32(vw)));
            float32x4_t r = vaddq_f32(v, vmulq_f32(vld1q_f32(pb + i), vw));
            vst1q_f32(pd + i, pion_f32v_canon_neon(r));
#else
            __m128 va = _mm_loadu_ps(pa + i);
            __m128 vw = _mm_loadu_ps(pw + i);
            __m128 v = _mm_add_ps(va, _mm_mul_ps(va, _mm_xor_ps(vw, _mm_set1_ps(-0.0f))));
            __m128 r = _mm_add_ps(v, _mm_mul_ps(_mm_loadu_ps(pb + i), vw));
            _mm_storeu_ps(pd + i, pion_f32v_canon_sse2(r));
#endif
        }
    }
#endif
    for (; i < n; i++) pd[i] = pion_f32v_lerp1(pa[i], pb[i], pw[i]);
}

void pion_simd_add_scaled_sum_f32(void *dst, void *base, void *l, void *r, float k, int32_t n) {
    uintptr_t nb = pion_f32v_check_n(n);
    float *pd = (float *)dst;
    const float *pbase = (const float *)base;
    const float *pl = (const float *)l;
    const float *pr = (const float *)r;
    int32_t i = 0;
    (void)nb;
    if (n == 0) return;
#if defined(PION_F32V_NEON) || defined(PION_F32V_SSE2)
    if (!pion_f32v_ovl(pd, pbase, nb) && !pion_f32v_ovl(pd, pl, nb) && !pion_f32v_ovl(pd, pr, nb)) {
#if defined(PION_F32V_AVX2_RUNTIME)
        if (n >= 8 && pion_f32v_has_avx2()) i = pion_f32v_scaled_avx2(pd, pbase, pl, pr, k, n);
#endif
#if defined(PION_F32V_NEON)
        float32x4_t vk = vdupq_n_f32(k);
#else
        __m128 vk = _mm_set1_ps(k);
#endif
        for (; n - i >= 4; i += 4) {
#if defined(PION_F32V_NEON)
            float32x4_t t = vmulq_f32(vaddq_f32(vld1q_f32(pl + i), vld1q_f32(pr + i)), vk);
            vst1q_f32(pd + i, pion_f32v_canon_neon(vaddq_f32(vld1q_f32(pbase + i), t)));
#else
            __m128 t = _mm_mul_ps(_mm_add_ps(_mm_loadu_ps(pl + i), _mm_loadu_ps(pr + i)), vk);
            _mm_storeu_ps(pd + i, pion_f32v_canon_sse2(_mm_add_ps(_mm_loadu_ps(pbase + i), t)));
#endif
        }
    }
#endif
    for (; i < n; i++) pd[i] = pion_f32v_scaled1(pbase[i], pl[i], pr[i], k);
}

void pion_simd_floor_sum_update_f32(
    void *dst, void *base, void *l, void *r, float bias, float k,
    int32_t subtract, int32_t n) {
    uintptr_t nb = pion_f32v_check_n(n);
    float *pd = (float *)dst;
    const float *pbase = (const float *)base;
    const float *pl = (const float *)l;
    const float *pr = (const float *)r;
    float eff_bias = (bias == 0.0f) ? -0.0f : bias;
    uint32_t sub_mask = subtract ? 0x80000000u : 0u;
    int32_t i = 0;
    (void)nb;
    if (n == 0) return;
#if defined(PION_F32V_NEON) || defined(PION_F32V_SSE2)
    if (!pion_f32v_ovl(pd, pbase, nb) && !pion_f32v_ovl(pd, pl, nb) && !pion_f32v_ovl(pd, pr, nb)) {
#if defined(PION_F32V_AVX2_RUNTIME)
        if (n >= 8 && pion_f32v_has_avx2()) {
            i = pion_f32v_floor_avx2(pd, pbase, pl, pr, eff_bias, k, sub_mask, n);
        }
#endif
#if defined(PION_F32V_NEON)
        float32x4_t vk = vdupq_n_f32(k);
        float32x4_t vb = vdupq_n_f32(eff_bias);
        uint32x4_t vs = vdupq_n_u32(sub_mask);
#else
        __m128 vk = _mm_set1_ps(k);
        __m128 vb = _mm_set1_ps(eff_bias);
        __m128 vs = _mm_castsi128_ps(_mm_set1_epi32((int)sub_mask));
#endif
        for (; n - i >= 4; i += 4) {
#if defined(PION_F32V_NEON)
            float32x4_t u = vaddq_f32(vaddq_f32(vld1q_f32(pl + i), vld1q_f32(pr + i)), vb);
            float32x4_t t = vrndmq_f32(vmulq_f32(u, vk));
            t = vreinterpretq_f32_u32(veorq_u32(vreinterpretq_u32_f32(t), vs));
            vst1q_f32(pd + i, pion_f32v_canon_neon(vaddq_f32(vld1q_f32(pbase + i), t)));
#else
            __m128 u = _mm_add_ps(_mm_add_ps(_mm_loadu_ps(pl + i), _mm_loadu_ps(pr + i)), vb);
            __m128 t = _mm_xor_ps(pion_f32v_floor_sse2(_mm_mul_ps(u, vk)), vs);
            _mm_storeu_ps(pd + i, pion_f32v_canon_sse2(_mm_add_ps(_mm_loadu_ps(pbase + i), t)));
#endif
        }
    }
#endif
    for (; i < n; i++) pd[i] = pion_f32v_floor1(pbase[i], pl[i], pr[i], eff_bias, k, sub_mask);
}
