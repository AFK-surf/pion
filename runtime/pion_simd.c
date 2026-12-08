/*
 * On-demand Native SIMD RGBA8 rasterization runtime (`libpionrt_simd.a`).
 *
 * Implements the 5 Track W1-B kernels with NEON (ARM64), SSE2 + runtime AVX2
 * dispatch (x86_64), and an exact scalar fallback elsewhere.
 *
 * Strictly unsigned 8/16-bit integer arithmetic (zero floats, zero FMA
 * contraction) — guaranteed byte-for-byte identical to the Wasm32 `+simd128`
 * and scalar QBE SSA implementations in `compiler/src/core/simd_rgba8.pion`:
 *   - D(v) = (((v & 0xFFFF) + 255) & 0xFFFF) >> 8
 *   - Unmasked: out = (s + D(d * (255 - a))) & 0xFF
 *   - Masked:   k = 255 - D(a * m), out = D(d * k + s * m)
 *
 * Compiled into a standalone optional archive (`libpionrt_simd.a`) so
 * `libpionrt.a` stays +0 B and non-SIMD binaries link +0 B.
 */
#include "pion_rt.h"

#include <stdint.h>
#include <string.h>

#if defined(__aarch64__) || defined(_M_ARM64)
#include <arm_neon.h>
#define PION_SIMD_NEON 1
#if defined(__linux__) && !defined(__ARM_FEATURE_DOTPROD)
#include <sys/auxv.h>
#endif
#elif defined(__x86_64__) || defined(_M_X64)
#include <emmintrin.h>
#define PION_SIMD_SSE2 1
/* MinGW-w64 GCC cannot dynamically realign Win64 SEH frames to 32 bytes for
 * spilled __m256i registers (GCC PR54412), so enable runtime AVX2 dispatch
 * only on non-Windows targets or Clang; Windows GCC uses the exact SSE2 path. */
#if (defined(__GNUC__) || defined(__clang__)) && !(defined(_WIN32) && !defined(__clang__))
#include <immintrin.h>
#include <stdatomic.h>
#define PION_SIMD_AVX2_RUNTIME 1
#endif
#endif

static inline uint8_t *pion_rgba8_slice(void *obj, int32_t off, int32_t n, int32_t eb) {
    if (__builtin_expect(!obj, 0)) {
        pion_panic_oob((int64_t)off, 0);
    }
    const PionArray *a = (const PionArray *)obj;
    int64_t len = a->len;
    if (__builtin_expect(a->elem_stride != 1, 0)) {
        pion_panic_oob(-1, len);
    }
    if (__builtin_expect(n < 0, 0)) {
        pion_panic_oob((int64_t)n, len);
    }
    if (__builtin_expect(off < 0 || (int64_t)off > len, 0)) {
        pion_panic_oob((int64_t)off, len);
    }
    int64_t rem = len - (int64_t)off;
    int64_t max_n = (eb == 4) ? (rem >> 2) : rem;
    if (__builtin_expect((int64_t)n > max_n, 0)) {
        pion_panic_oob((int64_t)off + (int64_t)n * (int64_t)eb, len);
    }
    if (n == 0) {
        return NULL;
    }
    return (uint8_t *)a->data + (int64_t)off;
}

static inline void pion_rgba8_check_sd_overlap(
    const uint8_t *pd, const uint8_t *ps, int32_t d_off, int32_t n
) {
    uintptr_t ud = (uintptr_t)pd;
    uintptr_t us = (uintptr_t)ps;
    uintptr_t bytes = (uintptr_t)(uint32_t)n << 2;
    if (ud != us && ((uintptr_t)(us - ud) < bytes || (uintptr_t)(ud - us) < bytes)) {
        pion_panic_oob((int64_t)d_off, (int64_t)n);
    }
}

static inline void pion_rgba8_check_md_overlap(
    const uint8_t *pd, const uint8_t *pm, int32_t d_off, int32_t n
) {
    uintptr_t ud = (uintptr_t)pd;
    uintptr_t um = (uintptr_t)pm;
    uintptr_t dend = ud + ((uintptr_t)(uint32_t)n << 2);
    uintptr_t mend = um + (uintptr_t)(uint32_t)n;
    if (um < dend && ud < mend) {
        pion_panic_oob((int64_t)d_off, (int64_t)n);
    }
}

static inline uint8_t pion_div255_u16(uint16_t v) {
    return (uint8_t)((uint16_t)(v + 255u) >> 8);
}

static inline void pion_fill_rgba8_scalar(uint8_t *pd, int32_t n, uint32_t rgba) {
    for (int32_t i = 0; i < n; i++) {
        memcpy(pd + (size_t)i * 4u, &rgba, 4u);
    }
}

static inline void pion_over_solid_rgba8_scalar(uint8_t *pd, int32_t n, uint32_t rgba) {
    uint32_t sr = rgba & 255u;
    uint32_t sg = (rgba >> 8) & 255u;
    uint32_t sb = (rgba >> 16) & 255u;
    uint32_t sa = (rgba >> 24) & 255u;
    uint16_t inv_a = (uint16_t)(255u - sa);
    for (int32_t i = 0; i < n; i++, pd += 4) {
        pd[0] = (uint8_t)(sr + pion_div255_u16((uint16_t)((uint16_t)pd[0] * inv_a)));
        pd[1] = (uint8_t)(sg + pion_div255_u16((uint16_t)((uint16_t)pd[1] * inv_a)));
        pd[2] = (uint8_t)(sb + pion_div255_u16((uint16_t)((uint16_t)pd[2] * inv_a)));
        pd[3] = (uint8_t)(sa + pion_div255_u16((uint16_t)((uint16_t)pd[3] * inv_a)));
    }
}

static inline void pion_over_rgba8_scalar(uint8_t *pd, const uint8_t *ps, int32_t n) {
    for (int32_t i = 0; i < n; i++, pd += 4, ps += 4) {
        uint32_t sr = ps[0], sg = ps[1], sb = ps[2], sa = ps[3];
        uint16_t inv_a = (uint16_t)(255u - sa);
        pd[0] = (uint8_t)(sr + pion_div255_u16((uint16_t)((uint16_t)pd[0] * inv_a)));
        pd[1] = (uint8_t)(sg + pion_div255_u16((uint16_t)((uint16_t)pd[1] * inv_a)));
        pd[2] = (uint8_t)(sb + pion_div255_u16((uint16_t)((uint16_t)pd[2] * inv_a)));
        pd[3] = (uint8_t)(sa + pion_div255_u16((uint16_t)((uint16_t)pd[3] * inv_a)));
    }
}

static inline void pion_over_solid_mask_rgba8_scalar(
    uint8_t *pd, const uint8_t *pm, int32_t n, uint32_t rgba
) {
    uint16_t sr = (uint16_t)(rgba & 255u);
    uint16_t sg = (uint16_t)((rgba >> 8) & 255u);
    uint16_t sb = (uint16_t)((rgba >> 16) & 255u);
    uint16_t sa = (uint16_t)((rgba >> 24) & 255u);
    for (int32_t i = 0; i < n; i++, pd += 4, pm++) {
        uint16_t mv = (uint16_t)*pm;
        uint16_t am = (uint16_t)pion_div255_u16((uint16_t)(sa * mv));
        uint16_t k = (uint16_t)(255u - am);
        pd[0] = pion_div255_u16((uint16_t)((uint16_t)((uint16_t)pd[0] * k) + (uint16_t)(sr * mv)));
        pd[1] = pion_div255_u16((uint16_t)((uint16_t)((uint16_t)pd[1] * k) + (uint16_t)(sg * mv)));
        pd[2] = pion_div255_u16((uint16_t)((uint16_t)((uint16_t)pd[2] * k) + (uint16_t)(sb * mv)));
        pd[3] = pion_div255_u16((uint16_t)((uint16_t)((uint16_t)pd[3] * k) + (uint16_t)(sa * mv)));
    }
}

static inline void pion_over_mask_rgba8_scalar(
    uint8_t *pd, const uint8_t *ps, const uint8_t *pm, int32_t n
) {
    for (int32_t i = 0; i < n; i++, pd += 4, ps += 4, pm++) {
        uint16_t mv = (uint16_t)*pm;
        uint16_t sr = (uint16_t)ps[0], sg = (uint16_t)ps[1], sb = (uint16_t)ps[2], sa = (uint16_t)ps[3];
        uint16_t am = (uint16_t)pion_div255_u16((uint16_t)(sa * mv));
        uint16_t k = (uint16_t)(255u - am);
        pd[0] = pion_div255_u16((uint16_t)((uint16_t)((uint16_t)pd[0] * k) + (uint16_t)(sr * mv)));
        pd[1] = pion_div255_u16((uint16_t)((uint16_t)((uint16_t)pd[1] * k) + (uint16_t)(sg * mv)));
        pd[2] = pion_div255_u16((uint16_t)((uint16_t)((uint16_t)pd[2] * k) + (uint16_t)(sb * mv)));
        pd[3] = pion_div255_u16((uint16_t)((uint16_t)((uint16_t)pd[3] * k) + (uint16_t)(sa * mv)));
    }
}

#if defined(PION_SIMD_NEON)

static inline void pion_fill_rgba8_neon(uint8_t *pd, int32_t n, uint32_t rgba) {
    uint8x16_t v = vreinterpretq_u8_u32(vdupq_n_u32(rgba));
    int32_t i = 0;
    for (; i + 16 <= n; i += 16, pd += 64) {
        vst1q_u8(pd, v);
        vst1q_u8(pd + 16, v);
        vst1q_u8(pd + 32, v);
        vst1q_u8(pd + 48, v);
    }
    for (; i + 4 <= n; i += 4, pd += 16) {
        vst1q_u8(pd, v);
    }
    if (i < n) {
        pion_fill_rgba8_scalar(pd, n - i, rgba);
    }
}

static inline void pion_over_solid_rgba8_neon(uint8_t *pd, int32_t n, uint32_t rgba) {
    if (rgba == 0u) return;
    uint32_t sa = (rgba >> 24) & 255u;
    if (sa == 255u) {
        pion_fill_rgba8_neon(pd, n, rgba);
        return;
    }
    uint8x16_t vs = vreinterpretq_u8_u32(vdupq_n_u32(rgba));
    uint16x8_t vinv = vdupq_n_u16((uint16_t)(255u - sa));
    uint16x8_t v255 = vdupq_n_u16(255u);
    int32_t i = 0;
    for (; i + 4 <= n; i += 4, pd += 16) {
        uint8x16_t vd = vld1q_u8(pd);
        uint16x8_t dlo = vmovl_u8(vget_low_u8(vd));
        uint16x8_t dhi = vmovl_u8(vget_high_u8(vd));
        uint8x8_t olo = vshrn_n_u16(vaddq_u16(vmulq_u16(dlo, vinv), v255), 8);
        uint8x8_t ohi = vshrn_n_u16(vaddq_u16(vmulq_u16(dhi, vinv), v255), 8);
        vst1q_u8(pd, vaddq_u8(vs, vcombine_u8(olo, ohi)));
    }
    if (i < n) {
        pion_over_solid_rgba8_scalar(pd, n - i, rgba);
    }
}

static inline void pion_over_rgba8_neon(uint8_t *pd, const uint8_t *ps, int32_t n) {
    static const uint8_t alpha_idx[16] = {
        3, 3, 3, 3, 7, 7, 7, 7, 11, 11, 11, 11, 15, 15, 15, 15
    };
    uint8x16_t vidx = vld1q_u8(alpha_idx);
    uint8x16_t v255_8 = vdupq_n_u8(255u);
    uint16x8_t v255_16 = vdupq_n_u16(255u);
    int32_t i = 0;
    for (; i + 4 <= n; i += 4, pd += 16, ps += 16) {
        uint8x16_t vs = vld1q_u8(ps);
        uint8x16_t vd = vld1q_u8(pd);
        uint8x16_t vinv8 = vsubq_u8(v255_8, vqtbl1q_u8(vs, vidx));
        uint16x8_t dlo = vmovl_u8(vget_low_u8(vd));
        uint16x8_t dhi = vmovl_u8(vget_high_u8(vd));
        uint16x8_t ilo = vmovl_u8(vget_low_u8(vinv8));
        uint16x8_t ihi = vmovl_u8(vget_high_u8(vinv8));
        uint8x8_t olo = vshrn_n_u16(vaddq_u16(vmulq_u16(dlo, ilo), v255_16), 8);
        uint8x8_t ohi = vshrn_n_u16(vaddq_u16(vmulq_u16(dhi, ihi), v255_16), 8);
        vst1q_u8(pd, vaddq_u8(vs, vcombine_u8(olo, ohi)));
    }
    if (i < n) {
        pion_over_rgba8_scalar(pd, ps, n - i);
    }
}

static inline void pion_over_solid_mask_rgba8_neon(
    uint8_t *pd, const uint8_t *pm, int32_t n, uint32_t rgba
) {
    static const uint8_t mask_idx[16] = {
        0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3
    };
    uint8x16_t vmidx = vld1q_u8(mask_idx);
    uint8x16_t vs8 = vreinterpretq_u8_u32(vdupq_n_u32(rgba));
    uint16x8_t vs16 = vmovl_u8(vget_low_u8(vs8));
    uint16x8_t vsa16 = vdupq_n_u16((uint16_t)((rgba >> 24) & 255u));
    uint16x8_t v255 = vdupq_n_u16(255u);
    int32_t i = 0;
    for (; i + 4 <= n; i += 4, pd += 16, pm += 4) {
        uint32_t m4;
        memcpy(&m4, pm, 4u);
        uint8x16_t vm8 = vqtbl1q_u8(vreinterpretq_u8_u32(vdupq_n_u32(m4)), vmidx);
        uint8x16_t vd = vld1q_u8(pd);
        uint16x8_t mlo = vmovl_u8(vget_low_u8(vm8));
        uint16x8_t mhi = vmovl_u8(vget_high_u8(vm8));
        uint16x8_t klo = vsubq_u16(v255, vshrq_n_u16(vaddq_u16(vmulq_u16(vsa16, mlo), v255), 8));
        uint16x8_t khi = vsubq_u16(v255, vshrq_n_u16(vaddq_u16(vmulq_u16(vsa16, mhi), v255), 8));
        uint16x8_t dlo = vmovl_u8(vget_low_u8(vd));
        uint16x8_t dhi = vmovl_u8(vget_high_u8(vd));
        uint16x8_t vlo = vaddq_u16(vmulq_u16(dlo, klo), vmulq_u16(vs16, mlo));
        uint16x8_t vhi = vaddq_u16(vmulq_u16(dhi, khi), vmulq_u16(vs16, mhi));
        uint8x8_t olo = vshrn_n_u16(vaddq_u16(vlo, v255), 8);
        uint8x8_t ohi = vshrn_n_u16(vaddq_u16(vhi, v255), 8);
        vst1q_u8(pd, vcombine_u8(olo, ohi));
    }
    if (i < n) {
        pion_over_solid_mask_rgba8_scalar(pd, pm, n - i, rgba);
    }
}

static inline void pion_over_mask_rgba8_neon(
    uint8_t *pd, const uint8_t *ps, const uint8_t *pm, int32_t n
) {
    static const uint8_t alpha_idx[16] = {
        3, 3, 3, 3, 7, 7, 7, 7, 11, 11, 11, 11, 15, 15, 15, 15
    };
    static const uint8_t mask_idx[16] = {
        0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3
    };
    uint8x16_t vaidx = vld1q_u8(alpha_idx);
    uint8x16_t vmidx = vld1q_u8(mask_idx);
    uint16x8_t v255 = vdupq_n_u16(255u);
    int32_t i = 0;
    for (; i + 4 <= n; i += 4, pd += 16, ps += 16, pm += 4) {
        uint32_t m4;
        memcpy(&m4, pm, 4u);
        uint8x16_t vm8 = vqtbl1q_u8(vreinterpretq_u8_u32(vdupq_n_u32(m4)), vmidx);
        uint8x16_t vs = vld1q_u8(ps);
        uint8x16_t vd = vld1q_u8(pd);
        uint8x16_t vsa8 = vqtbl1q_u8(vs, vaidx);
        uint16x8_t mlo = vmovl_u8(vget_low_u8(vm8));
        uint16x8_t mhi = vmovl_u8(vget_high_u8(vm8));
        uint16x8_t salo = vmovl_u8(vget_low_u8(vsa8));
        uint16x8_t sahi = vmovl_u8(vget_high_u8(vsa8));
        uint16x8_t klo = vsubq_u16(v255, vshrq_n_u16(vaddq_u16(vmulq_u16(salo, mlo), v255), 8));
        uint16x8_t khi = vsubq_u16(v255, vshrq_n_u16(vaddq_u16(vmulq_u16(sahi, mhi), v255), 8));
        uint16x8_t dlo = vmovl_u8(vget_low_u8(vd));
        uint16x8_t dhi = vmovl_u8(vget_high_u8(vd));
        uint16x8_t slo = vmovl_u8(vget_low_u8(vs));
        uint16x8_t shi = vmovl_u8(vget_high_u8(vs));
        uint16x8_t vlo = vaddq_u16(vmulq_u16(dlo, klo), vmulq_u16(slo, mlo));
        uint16x8_t vhi = vaddq_u16(vmulq_u16(dhi, khi), vmulq_u16(shi, mhi));
        uint8x8_t olo = vshrn_n_u16(vaddq_u16(vlo, v255), 8);
        uint8x8_t ohi = vshrn_n_u16(vaddq_u16(vhi, v255), 8);
        vst1q_u8(pd, vcombine_u8(olo, ohi));
    }
    if (i < n) {
        pion_over_mask_rgba8_scalar(pd, ps, pm, n - i);
    }
}

#elif defined(PION_SIMD_SSE2)

#if defined(PION_SIMD_AVX2_RUNTIME)
static _Atomic int g_pion_has_avx2 = -1;

static int pion_probe_avx2(void) {
    uint32_t eax = 0, ebx = 0, ecx = 0, edx = 0;
    __asm__ __volatile__("cpuid" : "=a"(eax), "=b"(ebx), "=c"(ecx), "=d"(edx) : "a"(0), "c"(0));
    if (eax < 7u) return 0;
    __asm__ __volatile__("cpuid" : "=a"(eax), "=b"(ebx), "=c"(ecx), "=d"(edx) : "a"(1), "c"(0));
    /* Require OSXSAVE (bit 27) and AVX (bit 28). */
    if ((ecx & ((1u << 27) | (1u << 28))) != ((1u << 27) | (1u << 28))) return 0;
    uint32_t xcr0_lo = 0, xcr0_hi = 0;
    /* xgetbv (0F 01 D0) with ecx=0 — encoded raw so baseline -O2 needs no -mxsave. */
    __asm__ __volatile__(".byte 0x0f, 0x01, 0xd0" : "=a"(xcr0_lo), "=d"(xcr0_hi) : "c"(0));
    /* Require XMM (bit 1) and YMM (bit 2) OS state saving. */
    if ((xcr0_lo & 0x6u) != 0x6u) return 0;
    __asm__ __volatile__("cpuid" : "=a"(eax), "=b"(ebx), "=c"(ecx), "=d"(edx) : "a"(7), "c"(0));
    return (ebx & (1u << 5)) != 0u;
}

static inline int pion_has_avx2(void) {
    int v = atomic_load_explicit(&g_pion_has_avx2, memory_order_relaxed);
    if (__builtin_expect(v < 0, 0)) {
        v = pion_probe_avx2();
        atomic_store_explicit(&g_pion_has_avx2, v, memory_order_relaxed);
    }
    return v;
}
#endif

static inline void pion_fill_rgba8_sse2(uint8_t *pd, int32_t n, uint32_t rgba) {
    __m128i v = _mm_set1_epi32((int)rgba);
    int32_t i = 0;
    for (; i + 16 <= n; i += 16, pd += 64) {
        _mm_storeu_si128((__m128i *)pd, v);
        _mm_storeu_si128((__m128i *)(pd + 16), v);
        _mm_storeu_si128((__m128i *)(pd + 32), v);
        _mm_storeu_si128((__m128i *)(pd + 48), v);
    }
    for (; i + 4 <= n; i += 4, pd += 16) {
        _mm_storeu_si128((__m128i *)pd, v);
    }
    if (i < n) {
        pion_fill_rgba8_scalar(pd, n - i, rgba);
    }
}

static inline void pion_over_solid_rgba8_sse2(uint8_t *pd, int32_t n, uint32_t rgba) {
    if (rgba == 0u) return;
    uint32_t sa = (rgba >> 24) & 255u;
    if (sa == 255u) {
        pion_fill_rgba8_sse2(pd, n, rgba);
        return;
    }
    __m128i vs = _mm_set1_epi32((int)rgba);
    __m128i vinv = _mm_set1_epi16((short)(255u - sa));
    __m128i v255 = _mm_set1_epi16(255);
    __m128i zero = _mm_setzero_si128();
    int32_t i = 0;
    for (; i + 4 <= n; i += 4, pd += 16) {
        __m128i vd = _mm_loadu_si128((const __m128i *)pd);
        __m128i dlo = _mm_unpacklo_epi8(vd, zero);
        __m128i dhi = _mm_unpackhi_epi8(vd, zero);
        __m128i olo = _mm_srli_epi16(_mm_add_epi16(_mm_mullo_epi16(dlo, vinv), v255), 8);
        __m128i ohi = _mm_srli_epi16(_mm_add_epi16(_mm_mullo_epi16(dhi, vinv), v255), 8);
        _mm_storeu_si128((__m128i *)pd, _mm_add_epi8(vs, _mm_packus_epi16(olo, ohi)));
    }
    if (i < n) {
        pion_over_solid_rgba8_scalar(pd, n - i, rgba);
    }
}

static inline void pion_over_rgba8_sse2(uint8_t *pd, const uint8_t *ps, int32_t n) {
    __m128i v255 = _mm_set1_epi16(255);
    __m128i zero = _mm_setzero_si128();
    int32_t i = 0;
    for (; i + 4 <= n; i += 4, pd += 16, ps += 16) {
        __m128i vs = _mm_loadu_si128((const __m128i *)ps);
        __m128i vd = _mm_loadu_si128((const __m128i *)pd);
        __m128i slo = _mm_unpacklo_epi8(vs, zero);
        __m128i shi = _mm_unpackhi_epi8(vs, zero);
        __m128i salo = _mm_shufflehi_epi16(_mm_shufflelo_epi16(slo, 0xFF), 0xFF);
        __m128i sahi = _mm_shufflehi_epi16(_mm_shufflelo_epi16(shi, 0xFF), 0xFF);
        __m128i ilo = _mm_sub_epi16(v255, salo);
        __m128i ihi = _mm_sub_epi16(v255, sahi);
        __m128i dlo = _mm_unpacklo_epi8(vd, zero);
        __m128i dhi = _mm_unpackhi_epi8(vd, zero);
        __m128i olo = _mm_srli_epi16(_mm_add_epi16(_mm_mullo_epi16(dlo, ilo), v255), 8);
        __m128i ohi = _mm_srli_epi16(_mm_add_epi16(_mm_mullo_epi16(dhi, ihi), v255), 8);
        _mm_storeu_si128((__m128i *)pd, _mm_add_epi8(vs, _mm_packus_epi16(olo, ohi)));
    }
    if (i < n) {
        pion_over_rgba8_scalar(pd, ps, n - i);
    }
}

static inline void pion_sse2_unpack_mask4(uint32_t m4, __m128i zero, __m128i *mlo, __m128i *mhi) {
    /* m4 bytes [m0, m1, m2, m3] -> mlo=[m0x4, m1x4] u16, mhi=[m2x4, m3x4] u16. */
    __m128i mv = _mm_cvtsi32_si128((int)m4);
    __m128i m16 = _mm_unpacklo_epi8(mv, zero);       /* [m0, m1, m2, m3, 0, 0, 0, 0] u16 */
    __m128i dup = _mm_unpacklo_epi16(m16, m16);      /* [m0, m0, m1, m1, m2, m2, m3, m3] u16 */
    *mlo = _mm_unpacklo_epi32(dup, dup);             /* [m0, m0, m0, m0, m1, m1, m1, m1] u16 */
    *mhi = _mm_unpackhi_epi32(dup, dup);             /* [m2, m2, m2, m2, m3, m3, m3, m3] u16 */
}

static inline void pion_over_solid_mask_rgba8_sse2(
    uint8_t *pd, const uint8_t *pm, int32_t n, uint32_t rgba
) {
    __m128i zero = _mm_setzero_si128();
    __m128i vs8 = _mm_set1_epi32((int)rgba);
    __m128i vs16 = _mm_unpacklo_epi8(vs8, zero);
    __m128i vsa16 = _mm_set1_epi16((short)((rgba >> 24) & 255u));
    __m128i v255 = _mm_set1_epi16(255);
    int32_t i = 0;
    for (; i + 4 <= n; i += 4, pd += 16, pm += 4) {
        uint32_t m4;
        memcpy(&m4, pm, 4u);
        __m128i mlo, mhi;
        pion_sse2_unpack_mask4(m4, zero, &mlo, &mhi);
        __m128i klo = _mm_sub_epi16(v255, _mm_srli_epi16(_mm_add_epi16(_mm_mullo_epi16(vsa16, mlo), v255), 8));
        __m128i khi = _mm_sub_epi16(v255, _mm_srli_epi16(_mm_add_epi16(_mm_mullo_epi16(vsa16, mhi), v255), 8));
        __m128i vd = _mm_loadu_si128((const __m128i *)pd);
        __m128i dlo = _mm_unpacklo_epi8(vd, zero);
        __m128i dhi = _mm_unpackhi_epi8(vd, zero);
        __m128i vlo = _mm_add_epi16(_mm_mullo_epi16(dlo, klo), _mm_mullo_epi16(vs16, mlo));
        __m128i vhi = _mm_add_epi16(_mm_mullo_epi16(dhi, khi), _mm_mullo_epi16(vs16, mhi));
        __m128i olo = _mm_srli_epi16(_mm_add_epi16(vlo, v255), 8);
        __m128i ohi = _mm_srli_epi16(_mm_add_epi16(vhi, v255), 8);
        _mm_storeu_si128((__m128i *)pd, _mm_packus_epi16(olo, ohi));
    }
    if (i < n) {
        pion_over_solid_mask_rgba8_scalar(pd, pm, n - i, rgba);
    }
}

static inline void pion_over_mask_rgba8_sse2(
    uint8_t *pd, const uint8_t *ps, const uint8_t *pm, int32_t n
) {
    __m128i zero = _mm_setzero_si128();
    __m128i v255 = _mm_set1_epi16(255);
    int32_t i = 0;
    for (; i + 4 <= n; i += 4, pd += 16, ps += 16, pm += 4) {
        uint32_t m4;
        memcpy(&m4, pm, 4u);
        __m128i mlo, mhi;
        pion_sse2_unpack_mask4(m4, zero, &mlo, &mhi);
        __m128i vs = _mm_loadu_si128((const __m128i *)ps);
        __m128i vd = _mm_loadu_si128((const __m128i *)pd);
        __m128i slo = _mm_unpacklo_epi8(vs, zero);
        __m128i shi = _mm_unpackhi_epi8(vs, zero);
        __m128i salo = _mm_shufflehi_epi16(_mm_shufflelo_epi16(slo, 0xFF), 0xFF);
        __m128i sahi = _mm_shufflehi_epi16(_mm_shufflelo_epi16(shi, 0xFF), 0xFF);
        __m128i klo = _mm_sub_epi16(v255, _mm_srli_epi16(_mm_add_epi16(_mm_mullo_epi16(salo, mlo), v255), 8));
        __m128i khi = _mm_sub_epi16(v255, _mm_srli_epi16(_mm_add_epi16(_mm_mullo_epi16(sahi, mhi), v255), 8));
        __m128i dlo = _mm_unpacklo_epi8(vd, zero);
        __m128i dhi = _mm_unpackhi_epi8(vd, zero);
        __m128i vlo = _mm_add_epi16(_mm_mullo_epi16(dlo, klo), _mm_mullo_epi16(slo, mlo));
        __m128i vhi = _mm_add_epi16(_mm_mullo_epi16(dhi, khi), _mm_mullo_epi16(shi, mhi));
        __m128i olo = _mm_srli_epi16(_mm_add_epi16(vlo, v255), 8);
        __m128i ohi = _mm_srli_epi16(_mm_add_epi16(vhi, v255), 8);
        _mm_storeu_si128((__m128i *)pd, _mm_packus_epi16(olo, ohi));
    }
    if (i < n) {
        pion_over_mask_rgba8_scalar(pd, ps, pm, n - i);
    }
}

#if defined(PION_SIMD_AVX2_RUNTIME)

__attribute__((target("avx2")))
static void pion_fill_rgba8_avx2(uint8_t *pd, int32_t n, uint32_t rgba) {
    __m256i v = _mm256_set1_epi32((int)rgba);
    int32_t i = 0;
    for (; i + 32 <= n; i += 32, pd += 128) {
        _mm256_storeu_si256((__m256i *)pd, v);
        _mm256_storeu_si256((__m256i *)(pd + 32), v);
        _mm256_storeu_si256((__m256i *)(pd + 64), v);
        _mm256_storeu_si256((__m256i *)(pd + 96), v);
    }
    for (; i + 8 <= n; i += 8, pd += 32) {
        _mm256_storeu_si256((__m256i *)pd, v);
    }
    if (i < n) {
        pion_fill_rgba8_sse2(pd, n - i, rgba);
    }
}

__attribute__((target("avx2")))
static void pion_over_solid_rgba8_avx2(uint8_t *pd, int32_t n, uint32_t rgba) {
    if (rgba == 0u) return;
    uint32_t sa = (rgba >> 24) & 255u;
    if (sa == 255u) {
        pion_fill_rgba8_avx2(pd, n, rgba);
        return;
    }
    __m256i vs = _mm256_set1_epi32((int)rgba);
    __m256i vinv = _mm256_set1_epi16((short)(255u - sa));
    __m256i v255 = _mm256_set1_epi16(255);
    __m256i zero = _mm256_setzero_si256();
    int32_t i = 0;
    for (; i + 8 <= n; i += 8, pd += 32) {
        __m256i vd = _mm256_loadu_si256((const __m256i *)pd);
        __m256i dlo = _mm256_unpacklo_epi8(vd, zero);
        __m256i dhi = _mm256_unpackhi_epi8(vd, zero);
        __m256i olo = _mm256_srli_epi16(_mm256_add_epi16(_mm256_mullo_epi16(dlo, vinv), v255), 8);
        __m256i ohi = _mm256_srli_epi16(_mm256_add_epi16(_mm256_mullo_epi16(dhi, vinv), v255), 8);
        _mm256_storeu_si256((__m256i *)pd, _mm256_add_epi8(vs, _mm256_packus_epi16(olo, ohi)));
    }
    if (i < n) {
        pion_over_solid_rgba8_sse2(pd, n - i, rgba);
    }
}

__attribute__((target("avx2")))
static void pion_over_rgba8_avx2(uint8_t *pd, const uint8_t *ps, int32_t n) {
    __m256i shuf_a = _mm256_setr_epi8(
        3, 3, 3, 3, 7, 7, 7, 7, 11, 11, 11, 11, 15, 15, 15, 15,
        3, 3, 3, 3, 7, 7, 7, 7, 11, 11, 11, 11, 15, 15, 15, 15
    );
    __m256i v255_8 = _mm256_set1_epi8((char)255);
    __m256i v255 = _mm256_set1_epi16(255);
    __m256i zero = _mm256_setzero_si256();
    int32_t i = 0;
    for (; i + 8 <= n; i += 8, pd += 32, ps += 32) {
        __m256i vs = _mm256_loadu_si256((const __m256i *)ps);
        __m256i vd = _mm256_loadu_si256((const __m256i *)pd);
        __m256i vinv8 = _mm256_sub_epi8(v255_8, _mm256_shuffle_epi8(vs, shuf_a));
        __m256i dlo = _mm256_unpacklo_epi8(vd, zero);
        __m256i dhi = _mm256_unpackhi_epi8(vd, zero);
        __m256i ilo = _mm256_unpacklo_epi8(vinv8, zero);
        __m256i ihi = _mm256_unpackhi_epi8(vinv8, zero);
        __m256i olo = _mm256_srli_epi16(_mm256_add_epi16(_mm256_mullo_epi16(dlo, ilo), v255), 8);
        __m256i ohi = _mm256_srli_epi16(_mm256_add_epi16(_mm256_mullo_epi16(dhi, ihi), v255), 8);
        _mm256_storeu_si256((__m256i *)pd, _mm256_add_epi8(vs, _mm256_packus_epi16(olo, ohi)));
    }
    if (i < n) {
        pion_over_rgba8_sse2(pd, ps, n - i);
    }
}

__attribute__((target("avx2")))
static void pion_over_solid_mask_rgba8_avx2(
    uint8_t *pd, const uint8_t *pm, int32_t n, uint32_t rgba
) {
    __m256i shuf_m = _mm256_setr_epi8(
        0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3,
        4, 4, 4, 4, 5, 5, 5, 5, 6, 6, 6, 6, 7, 7, 7, 7
    );
    __m256i zero = _mm256_setzero_si256();
    __m256i vs8 = _mm256_set1_epi32((int)rgba);
    __m256i vs16 = _mm256_unpacklo_epi8(vs8, zero);
    __m256i vsa16 = _mm256_set1_epi16((short)((rgba >> 24) & 255u));
    __m256i v255 = _mm256_set1_epi16(255);
    int32_t i = 0;
    for (; i + 8 <= n; i += 8, pd += 32, pm += 8) {
        uint64_t m8;
        memcpy(&m8, pm, 8u);
        __m256i vm_raw = _mm256_set1_epi64x((long long)m8);
        __m256i vm8 = _mm256_shuffle_epi8(vm_raw, shuf_m);
        __m256i mlo = _mm256_unpacklo_epi8(vm8, zero);
        __m256i mhi = _mm256_unpackhi_epi8(vm8, zero);
        __m256i klo = _mm256_sub_epi16(v255, _mm256_srli_epi16(_mm256_add_epi16(_mm256_mullo_epi16(vsa16, mlo), v255), 8));
        __m256i khi = _mm256_sub_epi16(v255, _mm256_srli_epi16(_mm256_add_epi16(_mm256_mullo_epi16(vsa16, mhi), v255), 8));
        __m256i vd = _mm256_loadu_si256((const __m256i *)pd);
        __m256i dlo = _mm256_unpacklo_epi8(vd, zero);
        __m256i dhi = _mm256_unpackhi_epi8(vd, zero);
        __m256i vlo = _mm256_add_epi16(_mm256_mullo_epi16(dlo, klo), _mm256_mullo_epi16(vs16, mlo));
        __m256i vhi = _mm256_add_epi16(_mm256_mullo_epi16(dhi, khi), _mm256_mullo_epi16(vs16, mhi));
        __m256i olo = _mm256_srli_epi16(_mm256_add_epi16(vlo, v255), 8);
        __m256i ohi = _mm256_srli_epi16(_mm256_add_epi16(vhi, v255), 8);
        _mm256_storeu_si256((__m256i *)pd, _mm256_packus_epi16(olo, ohi));
    }
    if (i < n) {
        pion_over_solid_mask_rgba8_sse2(pd, pm, n - i, rgba);
    }
}

__attribute__((target("avx2")))
static void pion_over_mask_rgba8_avx2(
    uint8_t *pd, const uint8_t *ps, const uint8_t *pm, int32_t n
) {
    __m256i shuf_a = _mm256_setr_epi8(
        3, 3, 3, 3, 7, 7, 7, 7, 11, 11, 11, 11, 15, 15, 15, 15,
        3, 3, 3, 3, 7, 7, 7, 7, 11, 11, 11, 11, 15, 15, 15, 15
    );
    __m256i shuf_m = _mm256_setr_epi8(
        0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3,
        4, 4, 4, 4, 5, 5, 5, 5, 6, 6, 6, 6, 7, 7, 7, 7
    );
    __m256i zero = _mm256_setzero_si256();
    __m256i v255 = _mm256_set1_epi16(255);
    int32_t i = 0;
    for (; i + 8 <= n; i += 8, pd += 32, ps += 32, pm += 8) {
        uint64_t m8;
        memcpy(&m8, pm, 8u);
        __m256i vm8 = _mm256_shuffle_epi8(_mm256_set1_epi64x((long long)m8), shuf_m);
        __m256i vs = _mm256_loadu_si256((const __m256i *)ps);
        __m256i vd = _mm256_loadu_si256((const __m256i *)pd);
        __m256i vsa8 = _mm256_shuffle_epi8(vs, shuf_a);
        __m256i mlo = _mm256_unpacklo_epi8(vm8, zero);
        __m256i mhi = _mm256_unpackhi_epi8(vm8, zero);
        __m256i salo = _mm256_unpacklo_epi8(vsa8, zero);
        __m256i sahi = _mm256_unpackhi_epi8(vsa8, zero);
        __m256i klo = _mm256_sub_epi16(v255, _mm256_srli_epi16(_mm256_add_epi16(_mm256_mullo_epi16(salo, mlo), v255), 8));
        __m256i khi = _mm256_sub_epi16(v255, _mm256_srli_epi16(_mm256_add_epi16(_mm256_mullo_epi16(sahi, mhi), v255), 8));
        __m256i dlo = _mm256_unpacklo_epi8(vd, zero);
        __m256i dhi = _mm256_unpackhi_epi8(vd, zero);
        __m256i slo = _mm256_unpacklo_epi8(vs, zero);
        __m256i shi = _mm256_unpackhi_epi8(vs, zero);
        __m256i vlo = _mm256_add_epi16(_mm256_mullo_epi16(dlo, klo), _mm256_mullo_epi16(slo, mlo));
        __m256i vhi = _mm256_add_epi16(_mm256_mullo_epi16(dhi, khi), _mm256_mullo_epi16(shi, mhi));
        __m256i olo = _mm256_srli_epi16(_mm256_add_epi16(vlo, v255), 8);
        __m256i ohi = _mm256_srli_epi16(_mm256_add_epi16(vhi, v255), 8);
        _mm256_storeu_si256((__m256i *)pd, _mm256_packus_epi16(olo, ohi));
    }
    if (i < n) {
        pion_over_mask_rgba8_sse2(pd, ps, pm, n - i);
    }
}

#endif /* PION_SIMD_AVX2_RUNTIME */
#endif /* PION_SIMD_NEON / PION_SIMD_SSE2 */

void pion_simd_fill_rgba8(void *dst, int32_t d_off, int32_t n, uint32_t rgba) {
    uint8_t *pd = pion_rgba8_slice(dst, d_off, n, 4);
    if (n == 0) return;
#if defined(PION_SIMD_NEON)
    pion_fill_rgba8_neon(pd, n, rgba);
#elif defined(PION_SIMD_SSE2)
#if defined(PION_SIMD_AVX2_RUNTIME)
    if (n >= 8 && pion_has_avx2()) {
        pion_fill_rgba8_avx2(pd, n, rgba);
        return;
    }
#endif
    pion_fill_rgba8_sse2(pd, n, rgba);
#else
    pion_fill_rgba8_scalar(pd, n, rgba);
#endif
}

void pion_simd_over_solid_rgba8(void *dst, int32_t d_off, int32_t n, uint32_t rgba) {
    uint8_t *pd = pion_rgba8_slice(dst, d_off, n, 4);
    if (n == 0) return;
#if defined(PION_SIMD_NEON)
    pion_over_solid_rgba8_neon(pd, n, rgba);
#elif defined(PION_SIMD_SSE2)
#if defined(PION_SIMD_AVX2_RUNTIME)
    if (n >= 8 && pion_has_avx2()) {
        pion_over_solid_rgba8_avx2(pd, n, rgba);
        return;
    }
#endif
    pion_over_solid_rgba8_sse2(pd, n, rgba);
#else
    pion_over_solid_rgba8_scalar(pd, n, rgba);
#endif
}

void pion_simd_over_rgba8(void *dst, int32_t d_off, void *src, int32_t s_off, int32_t n) {
    uint8_t *pd = pion_rgba8_slice(dst, d_off, n, 4);
    const uint8_t *ps = pion_rgba8_slice(src, s_off, n, 4);
    if (n == 0) return;
    pion_rgba8_check_sd_overlap(pd, ps, d_off, n);
#if defined(PION_SIMD_NEON)
    pion_over_rgba8_neon(pd, ps, n);
#elif defined(PION_SIMD_SSE2)
#if defined(PION_SIMD_AVX2_RUNTIME)
    if (n >= 8 && pion_has_avx2()) {
        pion_over_rgba8_avx2(pd, ps, n);
        return;
    }
#endif
    pion_over_rgba8_sse2(pd, ps, n);
#else
    pion_over_rgba8_scalar(pd, ps, n);
#endif
}

void pion_simd_over_solid_mask_rgba8(
    void *dst, int32_t d_off, void *mask, int32_t m_off, int32_t n, uint32_t rgba
) {
    uint8_t *pd = pion_rgba8_slice(dst, d_off, n, 4);
    const uint8_t *pm = pion_rgba8_slice(mask, m_off, n, 1);
    if (n == 0) return;
    pion_rgba8_check_md_overlap(pd, pm, d_off, n);
#if defined(PION_SIMD_NEON)
    pion_over_solid_mask_rgba8_neon(pd, pm, n, rgba);
#elif defined(PION_SIMD_SSE2)
#if defined(PION_SIMD_AVX2_RUNTIME)
    if (n >= 8 && pion_has_avx2()) {
        pion_over_solid_mask_rgba8_avx2(pd, pm, n, rgba);
        return;
    }
#endif
    pion_over_solid_mask_rgba8_sse2(pd, pm, n, rgba);
#else
    pion_over_solid_mask_rgba8_scalar(pd, pm, n, rgba);
#endif
}

void pion_simd_over_mask_rgba8(
    void *dst, int32_t d_off, void *src, int32_t s_off, void *mask, int32_t m_off, int32_t n
) {
    uint8_t *pd = pion_rgba8_slice(dst, d_off, n, 4);
    const uint8_t *ps = pion_rgba8_slice(src, s_off, n, 4);
    const uint8_t *pm = pion_rgba8_slice(mask, m_off, n, 1);
    if (n == 0) return;
    pion_rgba8_check_sd_overlap(pd, ps, d_off, n);
    pion_rgba8_check_md_overlap(pd, pm, d_off, n);
#if defined(PION_SIMD_NEON)
    pion_over_mask_rgba8_neon(pd, ps, pm, n);
#elif defined(PION_SIMD_SSE2)
#if defined(PION_SIMD_AVX2_RUNTIME)
    if (n >= 8 && pion_has_avx2()) {
        pion_over_mask_rgba8_avx2(pd, ps, pm, n);
        return;
    }
#endif
    pion_over_mask_rgba8_sse2(pd, ps, pm, n);
#else
    pion_over_mask_rgba8_scalar(pd, ps, pm, n);
#endif
}

/* ============================================================================
 * Portable SIMD Vector & 4-Row Tiled INT8 Matvec Primitives (P75-B)
 * ============================================================================ */

#if defined(__GNUC__) || defined(__clang__)
#define PION_SIMD_NOINLINE __attribute__((noinline))
#else
#define PION_SIMD_NOINLINE
#endif

static PION_SIMD_NOINLINE void *pion_simd_slice(
    void *obj, int32_t kind, int32_t off, int64_t need) {
    int32_t elem_stride = kind >> 1;
    int64_t len;
    uint8_t *data;
    if (!obj) pion_panic_oob((int64_t)off + need, 0);
    if (kind & 1) {
        const PionBytes *b = (const PionBytes *)obj;
        len = b->len;
        data = b->data;
    } else {
        const PionArray *a = (const PionArray *)obj;
        if (a->elem_stride != elem_stride) pion_panic_oob(-1, a->len);
        len = a->len;
        data = (uint8_t *)a->data;
    }
    if (off < 0 || need < 0 || (int64_t)off > len || need > len - (int64_t)off) {
        pion_panic_oob((int64_t)off + need, len);
    }
    if (need == 0) return NULL;
    return data + (size_t)off * (size_t)elem_stride;
}

static PION_SIMD_NOINLINE int32_t pion_dot_i8_scalar(const int8_t *a, const int8_t *b, int32_t n) {
    int32_t sum = 0;
    for (int32_t k = 0; k < n; k++) sum += (int32_t)a[k] * (int32_t)b[k];
    return sum;
}

#if (defined(__aarch64__) && (defined(__ARM_FEATURE_DOTPROD) || \
    (defined(__linux__) && (defined(__GNUC__) || defined(__clang__))))) || \
    defined(PION_SIMD_AVX2_RUNTIME)
static PION_SIMD_NOINLINE void pion_matvec_i8_tail4(
    float *out, const int8_t *w0, const int8_t *x, const float *sc,
    float x_scale, int32_t cols, int32_t k) {
    for (int j = 0; j < 4; j++) {
        int32_t sv = pion_dot_i8_scalar(w0 + (size_t)j * (size_t)cols + k, x + k, cols - k);
        out[j] += (float)sv * (sc[j] * x_scale);
    }
}
#endif

#if defined(__aarch64__)

#if defined(__ARM_FEATURE_DOTPROD) || (defined(__linux__) && (defined(__GNUC__) || defined(__clang__)))
#if !defined(__ARM_FEATURE_DOTPROD)
static PION_SIMD_NOINLINE int pion_arm64_has_dotprod(void) {
    static int8_t cached = 0;
    if (!cached) cached = (getauxval(AT_HWCAP) & (1UL << 20)) ? 1 : -1;
    return cached > 0;
}
#define PION_SDOT_ATTR __attribute__((target("+dotprod")))
#else
#define PION_SDOT_ATTR
#endif

PION_SDOT_ATTR
static PION_SIMD_NOINLINE int32_t pion_dot_i8_sdot(
    const int8_t * __restrict__ a, const int8_t * __restrict__ b, int32_t n) {
    int32x4_t acc0 = vdupq_n_s32(0), acc1 = vdupq_n_s32(0);
    int32_t n32 = n & ~31;
    int32_t k = 0;
    for (; k < n32; k += 32) {
        acc0 = vdotq_s32(acc0, vld1q_s8(a + k), vld1q_s8(b + k));
        acc1 = vdotq_s32(acc1, vld1q_s8(a + k + 16), vld1q_s8(b + k + 16));
    }
    if (k + 16 <= n) {
        acc0 = vdotq_s32(acc0, vld1q_s8(a + k), vld1q_s8(b + k));
        k += 16;
    }
    int32_t sum = vaddvq_s32(vaddq_s32(acc0, acc1));
    if (k < n) sum += pion_dot_i8_scalar(a + k, b + k, n - k);
    return sum;
}

PION_SDOT_ATTR
static PION_SIMD_NOINLINE void pion_matvec_i8_sdot(
    float * __restrict__ out, const int8_t * __restrict__ w,
    const int8_t * __restrict__ x, const float * __restrict__ sc,
    float x_scale, int32_t rows, int32_t cols) {
    float32x4_t vxs = vdupq_n_f32(x_scale);
    int32_t c32 = cols & ~31;
    int32_t c16 = cols & ~15;
    int32_t r = 0;
    const int8_t *w0 = w;
    for (; r + 4 <= rows; r += 4, w0 += (size_t)cols * 4u) {
        const int8_t *w1 = w0 + cols;
        const int8_t *w2 = w1 + cols;
        const int8_t *w3 = w2 + cols;
        int32x4_t a0a = vdupq_n_s32(0), a0b = vdupq_n_s32(0);
        int32x4_t a1a = vdupq_n_s32(0), a1b = vdupq_n_s32(0);
        int32x4_t a2a = vdupq_n_s32(0), a2b = vdupq_n_s32(0);
        int32x4_t a3a = vdupq_n_s32(0), a3b = vdupq_n_s32(0);
        int32_t k = 0;
        for (; k < c32; k += 32) {
            int8x16_t vx0 = vld1q_s8(x + k);
            int8x16_t vx1 = vld1q_s8(x + k + 16);
            a0a = vdotq_s32(a0a, vld1q_s8(w0 + k), vx0);
            a1a = vdotq_s32(a1a, vld1q_s8(w1 + k), vx0);
            a2a = vdotq_s32(a2a, vld1q_s8(w2 + k), vx0);
            a3a = vdotq_s32(a3a, vld1q_s8(w3 + k), vx0);
            a0b = vdotq_s32(a0b, vld1q_s8(w0 + k + 16), vx1);
            a1b = vdotq_s32(a1b, vld1q_s8(w1 + k + 16), vx1);
            a2b = vdotq_s32(a2b, vld1q_s8(w2 + k + 16), vx1);
            a3b = vdotq_s32(a3b, vld1q_s8(w3 + k + 16), vx1);
        }
        if (k + 16 <= cols) {
            int8x16_t vx = vld1q_s8(x + k);
            a0a = vdotq_s32(a0a, vld1q_s8(w0 + k), vx);
            a1a = vdotq_s32(a1a, vld1q_s8(w1 + k), vx);
            a2a = vdotq_s32(a2a, vld1q_s8(w2 + k), vx);
            a3a = vdotq_s32(a3a, vld1q_s8(w3 + k), vx);
        }
        int32x4_t a0 = vaddq_s32(a0a, a0b);
        int32x4_t a1 = vaddq_s32(a1a, a1b);
        int32x4_t a2 = vaddq_s32(a2a, a2b);
        int32x4_t a3 = vaddq_s32(a3a, a3b);
        int32x4_t sum4 = vpaddq_s32(vpaddq_s32(a0, a1), vpaddq_s32(a2, a3));
        vst1q_f32(out + r, vmulq_f32(vcvtq_f32_s32(sum4), vmulq_f32(vld1q_f32(sc + r), vxs)));
        if (c16 < cols) pion_matvec_i8_tail4(out + r, w0, x, sc + r, x_scale, cols, c16);
    }
    for (; r < rows; r++, w0 += cols) {
        out[r] = (float)pion_dot_i8_sdot(w0, x, cols) * (sc[r] * x_scale);
    }
}
#undef PION_SDOT_ATTR
#endif

#if !defined(__ARM_FEATURE_DOTPROD)
static PION_SIMD_NOINLINE int32_t pion_dot_i8_neon(const int8_t *a, const int8_t *b, int32_t n) {
    int32x4_t acc = vdupq_n_s32(0);
    int32_t n16 = n & ~15;
    for (int32_t k = 0; k < n16; k += 16) {
        int8x16_t va = vld1q_s8(a + k);
        int8x16_t vb = vld1q_s8(b + k);
        acc = vpadalq_s16(acc, vmull_s8(vget_low_s8(va), vget_low_s8(vb)));
        acc = vpadalq_s16(acc, vmull_s8(vget_high_s8(va), vget_high_s8(vb)));
    }
    int32_t sum = vaddvq_s32(acc);
    if (n16 < n) sum += pion_dot_i8_scalar(a + n16, b + n16, n - n16);
    return sum;
}
#endif

static int32_t pion_dot_i8_raw(const int8_t *a, const int8_t *b, int32_t n) {
#if defined(__ARM_FEATURE_DOTPROD)
    return pion_dot_i8_sdot(a, b, n);
#else
#if defined(__linux__) && (defined(__GNUC__) || defined(__clang__))
    if (pion_arm64_has_dotprod()) return pion_dot_i8_sdot(a, b, n);
#endif
    return pion_dot_i8_neon(a, b, n);
#endif
}

static void pion_matvec_i8_raw(
    float *out, const int8_t *w, const int8_t *x, const float *sc,
    float x_scale, int32_t rows, int32_t cols) {
#if defined(__ARM_FEATURE_DOTPROD)
    pion_matvec_i8_sdot(out, w, x, sc, x_scale, rows, cols);
#else
#if defined(__linux__) && (defined(__GNUC__) || defined(__clang__))
    if (pion_arm64_has_dotprod()) {
        pion_matvec_i8_sdot(out, w, x, sc, x_scale, rows, cols);
        return;
    }
#endif
    for (int32_t r = 0; r < rows; r++) {
        out[r] = (float)pion_dot_i8_neon(w + (size_t)r * (size_t)cols, x, cols) * (sc[r] * x_scale);
    }
#endif
}

#elif defined(PION_SIMD_SSE2)

#if defined(PION_SIMD_AVX2_RUNTIME)
__attribute__((target("avx2")))
static PION_SIMD_NOINLINE int32_t pion_dot_i8_avx2(
    const int8_t * __restrict__ a, const int8_t * __restrict__ b, int32_t n) {
    __m256i acc = _mm256_setzero_si256();
    int32_t n16 = n & ~15;
    for (int32_t k = 0; k < n16; k += 16) {
        __m256i va = _mm256_cvtepi8_epi16(_mm_loadu_si128((const __m128i *)(a + k)));
        __m256i vb = _mm256_cvtepi8_epi16(_mm_loadu_si128((const __m128i *)(b + k)));
        acc = _mm256_add_epi32(acc, _mm256_madd_epi16(va, vb));
    }
    __m128i s = _mm_add_epi32(_mm256_castsi256_si128(acc), _mm256_extracti128_si256(acc, 1));
    s = _mm_add_epi32(s, _mm_shuffle_epi32(s, 0x4E));
    s = _mm_add_epi32(s, _mm_shuffle_epi32(s, 0xB1));
    int32_t sum = _mm_cvtsi128_si32(s);
    if (n16 < n) sum += pion_dot_i8_scalar(a + n16, b + n16, n - n16);
    return sum;
}

__attribute__((target("avx2")))
static PION_SIMD_NOINLINE void pion_matvec_i8_avx2(
    float * __restrict__ out, const int8_t * __restrict__ w,
    const int8_t * __restrict__ x, const float * __restrict__ sc,
    float x_scale, int32_t rows, int32_t cols) {
    __m128 vxs = _mm_set1_ps(x_scale);
    int32_t c32 = cols & ~31;
    int32_t c16 = cols & ~15;
    int32_t r = 0;
    const int8_t *w0 = w;
    for (; r + 4 <= rows; r += 4, w0 += (size_t)cols * 4u) {
        const int8_t *w1 = w0 + cols;
        const int8_t *w2 = w1 + cols;
        const int8_t *w3 = w2 + cols;
        __m256i a0 = _mm256_setzero_si256(), a1 = _mm256_setzero_si256();
        __m256i a2 = _mm256_setzero_si256(), a3 = _mm256_setzero_si256();
        int32_t k = 0;
        for (; k < c32; k += 32) {
            __m256i vx0 = _mm256_cvtepi8_epi16(_mm_loadu_si128((const __m128i *)(x + k)));
            __m256i vx1 = _mm256_cvtepi8_epi16(_mm_loadu_si128((const __m128i *)(x + k + 16)));
            a0 = _mm256_add_epi32(a0, _mm256_madd_epi16(_mm256_cvtepi8_epi16(_mm_loadu_si128((const __m128i *)(w0 + k))), vx0));
            a1 = _mm256_add_epi32(a1, _mm256_madd_epi16(_mm256_cvtepi8_epi16(_mm_loadu_si128((const __m128i *)(w1 + k))), vx0));
            a2 = _mm256_add_epi32(a2, _mm256_madd_epi16(_mm256_cvtepi8_epi16(_mm_loadu_si128((const __m128i *)(w2 + k))), vx0));
            a3 = _mm256_add_epi32(a3, _mm256_madd_epi16(_mm256_cvtepi8_epi16(_mm_loadu_si128((const __m128i *)(w3 + k))), vx0));
            a0 = _mm256_add_epi32(a0, _mm256_madd_epi16(_mm256_cvtepi8_epi16(_mm_loadu_si128((const __m128i *)(w0 + k + 16))), vx1));
            a1 = _mm256_add_epi32(a1, _mm256_madd_epi16(_mm256_cvtepi8_epi16(_mm_loadu_si128((const __m128i *)(w1 + k + 16))), vx1));
            a2 = _mm256_add_epi32(a2, _mm256_madd_epi16(_mm256_cvtepi8_epi16(_mm_loadu_si128((const __m128i *)(w2 + k + 16))), vx1));
            a3 = _mm256_add_epi32(a3, _mm256_madd_epi16(_mm256_cvtepi8_epi16(_mm_loadu_si128((const __m128i *)(w3 + k + 16))), vx1));
        }
        if (k + 16 <= cols) {
            __m256i vx = _mm256_cvtepi8_epi16(_mm_loadu_si128((const __m128i *)(x + k)));
            a0 = _mm256_add_epi32(a0, _mm256_madd_epi16(_mm256_cvtepi8_epi16(_mm_loadu_si128((const __m128i *)(w0 + k))), vx));
            a1 = _mm256_add_epi32(a1, _mm256_madd_epi16(_mm256_cvtepi8_epi16(_mm_loadu_si128((const __m128i *)(w1 + k))), vx));
            a2 = _mm256_add_epi32(a2, _mm256_madd_epi16(_mm256_cvtepi8_epi16(_mm_loadu_si128((const __m128i *)(w2 + k))), vx));
            a3 = _mm256_add_epi32(a3, _mm256_madd_epi16(_mm256_cvtepi8_epi16(_mm_loadu_si128((const __m128i *)(w3 + k))), vx));
        }
        __m256i t2 = _mm256_hadd_epi32(_mm256_hadd_epi32(a0, a1), _mm256_hadd_epi32(a2, a3));
        __m128i sum4 = _mm_add_epi32(_mm256_castsi256_si128(t2), _mm256_extracti128_si256(t2, 1));
        _mm_storeu_ps(out + r, _mm_mul_ps(_mm_cvtepi32_ps(sum4), _mm_mul_ps(_mm_loadu_ps(sc + r), vxs)));
        if (c16 < cols) pion_matvec_i8_tail4(out + r, w0, x, sc + r, x_scale, cols, c16);
    }
    for (; r < rows; r++, w0 += cols) {
        out[r] = (float)pion_dot_i8_avx2(w0, x, cols) * (sc[r] * x_scale);
    }
}
#endif

/* Baseline x86-64 SSE2 16-wide INT8 dot (safe on Win64 MinGW without 32B YMM spills). */
static PION_SIMD_NOINLINE int32_t pion_dot_i8_sse2(
    const int8_t * __restrict__ a, const int8_t * __restrict__ b, int32_t n) {
    __m128i zero = _mm_setzero_si128();
    __m128i acc = _mm_setzero_si128();
    int32_t n16 = n & ~15;
    for (int32_t k = 0; k < n16; k += 16) {
        __m128i va = _mm_loadu_si128((const __m128i *)(a + k));
        __m128i vb = _mm_loadu_si128((const __m128i *)(b + k));
        __m128i a_lo = _mm_srai_epi16(_mm_unpacklo_epi8(zero, va), 8);
        __m128i b_lo = _mm_srai_epi16(_mm_unpacklo_epi8(zero, vb), 8);
        __m128i a_hi = _mm_srai_epi16(_mm_unpackhi_epi8(zero, va), 8);
        __m128i b_hi = _mm_srai_epi16(_mm_unpackhi_epi8(zero, vb), 8);
        acc = _mm_add_epi32(acc, _mm_madd_epi16(a_lo, b_lo));
        acc = _mm_add_epi32(acc, _mm_madd_epi16(a_hi, b_hi));
    }
    __m128i s = _mm_add_epi32(acc, _mm_shuffle_epi32(acc, 0x4E));
    s = _mm_add_epi32(s, _mm_shuffle_epi32(s, 0xB1));
    int32_t sum = _mm_cvtsi128_si32(s);
    if (n16 < n) sum += pion_dot_i8_scalar(a + n16, b + n16, n - n16);
    return sum;
}

static int32_t pion_dot_i8_raw(const int8_t *a, const int8_t *b, int32_t n) {
#if defined(PION_SIMD_AVX2_RUNTIME)
    if (pion_has_avx2()) return pion_dot_i8_avx2(a, b, n);
#endif
    return pion_dot_i8_sse2(a, b, n);
}

static void pion_matvec_i8_raw(
    float *out, const int8_t *w, const int8_t *x, const float *sc,
    float x_scale, int32_t rows, int32_t cols) {
#if defined(PION_SIMD_AVX2_RUNTIME)
    if (pion_has_avx2()) {
        pion_matvec_i8_avx2(out, w, x, sc, x_scale, rows, cols);
        return;
    }
#endif
    for (int32_t r = 0; r < rows; r++) {
        out[r] = (float)pion_dot_i8_sse2(w + (size_t)r * (size_t)cols, x, cols) * (sc[r] * x_scale);
    }
}

#else

static int32_t pion_dot_i8_raw(const int8_t *a, const int8_t *b, int32_t n) {
    return pion_dot_i8_scalar(a, b, n);
}

static void pion_matvec_i8_raw(
    float *out, const int8_t *w, const int8_t *x, const float *sc,
    float x_scale, int32_t rows, int32_t cols) {
    for (int32_t r = 0; r < rows; r++) {
        out[r] = (float)pion_dot_i8_scalar(w + (size_t)r * (size_t)cols, x, cols) * (sc[r] * x_scale);
    }
}

#endif

int32_t pion_simd_i8_dot(
    void *a, int32_t a_is_bytes, int32_t a_off, void *b, int32_t b_off, int32_t len) {
    const int8_t *pa = (const int8_t *)pion_simd_slice(a, 2 | (a_is_bytes != 0), a_off, (int64_t)len);
    const int8_t *pb = (const int8_t *)pion_simd_slice(b, 2, b_off, (int64_t)len);
    return len > 0 ? pion_dot_i8_raw(pa, pb, len) : 0;
}

void pion_simd_i8_mv(
    void *out, int32_t out_off, void *w, int32_t w_is_bytes, int32_t w_off,
    void *x, int32_t x_off, void *sc, int32_t s_off,
    float x_scale, int32_t rows, int32_t cols) {
    float *po = (float *)pion_simd_slice(out, 8, out_off, (int64_t)rows);
    const int8_t *px = (const int8_t *)pion_simd_slice(x, 2, x_off, (int64_t)cols);
    const int8_t *pw = (const int8_t *)pion_simd_slice(w, 2 | (w_is_bytes != 0), w_off, (int64_t)rows * (int64_t)cols);
    const float *ps = (const float *)pion_simd_slice(sc, 8, s_off, (int64_t)rows);
    if (rows == 0) return;
    if (cols == 0) {
        memset(po, 0, (size_t)rows * sizeof(float));
        return;
    }
    pion_matvec_i8_raw(po, pw, px, ps, x_scale, rows, cols);
}

static PION_SIMD_NOINLINE float pion_simd_f32_tail(
    float *pd, const float *pa, const float *pb, int32_t i, int32_t len, float s, int32_t op, float sum) {
    for (; i < len; i++) {
        if (op == 0) sum += pd[i] * pa[i];
        else if (op == 1) pd[i] += s * pa[i];
        else if (op == 2) pd[i] = pa[i] * pb[i];
        else if (op == 3) pd[i] = pa[i] + pb[i];
        else if (op == 4) pd[i] = pa[i] * s;
        else {
            float v = (op == 5) ? (pd[i] * pa[i]) : (pd[i] + s * pa[i]);
            pd[i] = v;
            sum += v * pb[i];
        }
    }
    return sum;
}

static float pion_simd_f32_kernel(
    float * __restrict__ pd, const float * __restrict__ pa, const float * __restrict__ pb,
    int32_t len, float s, int32_t op) {
    int32_t i = 0;
    float sum = 0.0f;
#if defined(__aarch64__) || ((defined(__x86_64__) || defined(_M_X64)) && !defined(_MSC_VER))
    int32_t n4 = len & ~3;
    int32_t n8 = len & ~7;
#if defined(__aarch64__)
    float32x4_t vs = vdupq_n_f32(s);
    float32x4_t acc = vdupq_n_f32(0.0f);
#if defined(__clang__)
#define PION_NO_UNROLL _Pragma("clang loop unroll(disable)")
#elif defined(__GNUC__) && __GNUC__ >= 8
#define PION_NO_UNROLL _Pragma("GCC unroll 1")
#else
#define PION_NO_UNROLL
#endif
    if (op == 0) {
        float32x4_t acc1 = vdupq_n_f32(0.0f);
        PION_NO_UNROLL for (; i < n8; i += 8) {
            acc = vaddq_f32(acc, vmulq_f32(vld1q_f32(pd + i), vld1q_f32(pa + i)));
            acc1 = vaddq_f32(acc1, vmulq_f32(vld1q_f32(pd + i + 4), vld1q_f32(pa + i + 4)));
        }
        if (i < n4) { acc = vaddq_f32(acc, vmulq_f32(vld1q_f32(pd + i), vld1q_f32(pa + i))); i += 4; }
        acc = vaddq_f32(acc, acc1);
    }
    else if (op == 1) { PION_NO_UNROLL for (; i < n4; i += 4) vst1q_f32(pd + i, vaddq_f32(vld1q_f32(pd + i), vmulq_f32(vs, vld1q_f32(pa + i)))); }
    else if (op == 2) { PION_NO_UNROLL for (; i < n4; i += 4) vst1q_f32(pd + i, vmulq_f32(vld1q_f32(pa + i), vld1q_f32(pb + i))); }
    else if (op == 3) { PION_NO_UNROLL for (; i < n4; i += 4) vst1q_f32(pd + i, vaddq_f32(vld1q_f32(pa + i), vld1q_f32(pb + i))); }
    else if (op == 4) { PION_NO_UNROLL for (; i < n4; i += 4) vst1q_f32(pd + i, vmulq_f32(vld1q_f32(pa + i), vs)); }
    else if (op == 5) {
        PION_NO_UNROLL for (; i < n4; i += 4) {
            float32x4_t v = vmulq_f32(vld1q_f32(pd + i), vld1q_f32(pa + i));
            vst1q_f32(pd + i, v);
            acc = vaddq_f32(acc, vmulq_f32(v, vld1q_f32(pb + i)));
        }
    }
    else {
        PION_NO_UNROLL for (; i < n4; i += 4) {
            float32x4_t v = vaddq_f32(vld1q_f32(pd + i), vmulq_f32(vs, vld1q_f32(pa + i)));
            vst1q_f32(pd + i, v);
            acc = vaddq_f32(acc, vmulq_f32(v, vld1q_f32(pb + i)));
        }
    }
#undef PION_NO_UNROLL
    /* Match x86_64 SSE2 and Wasm32 +simd128 exact (lane0+lane1)+(lane2+lane3) order. */
    float32x2_t hp = vpadd_f32(vget_low_f32(acc), vget_high_f32(acc));
    sum = vget_lane_f32(hp, 0) + vget_lane_f32(hp, 1);
#else
    __m128 vs = _mm_set1_ps(s);
    __m128 acc = _mm_setzero_ps();
    if (op == 0) {
        __m128 acc1 = _mm_setzero_ps();
        for (; i < n8; i += 8) {
            acc = _mm_add_ps(acc, _mm_mul_ps(_mm_loadu_ps(pd + i), _mm_loadu_ps(pa + i)));
            acc1 = _mm_add_ps(acc1, _mm_mul_ps(_mm_loadu_ps(pd + i + 4), _mm_loadu_ps(pa + i + 4)));
        }
        if (i < n4) { acc = _mm_add_ps(acc, _mm_mul_ps(_mm_loadu_ps(pd + i), _mm_loadu_ps(pa + i))); i += 4; }
        acc = _mm_add_ps(acc, acc1);
    }
    else if (op == 1) { for (; i < n4; i += 4) _mm_storeu_ps(pd + i, _mm_add_ps(_mm_loadu_ps(pd + i), _mm_mul_ps(vs, _mm_loadu_ps(pa + i)))); }
    else if (op == 2) { for (; i < n4; i += 4) _mm_storeu_ps(pd + i, _mm_mul_ps(_mm_loadu_ps(pa + i), _mm_loadu_ps(pb + i))); }
    else if (op == 3) { for (; i < n4; i += 4) _mm_storeu_ps(pd + i, _mm_add_ps(_mm_loadu_ps(pa + i), _mm_loadu_ps(pb + i))); }
    else if (op == 4) { for (; i < n4; i += 4) _mm_storeu_ps(pd + i, _mm_mul_ps(_mm_loadu_ps(pa + i), vs)); }
    else if (op == 5) { for (; i < n4; i += 4) { __m128 v = _mm_mul_ps(_mm_loadu_ps(pd + i), _mm_loadu_ps(pa + i)); _mm_storeu_ps(pd + i, v); acc = _mm_add_ps(acc, _mm_mul_ps(v, _mm_loadu_ps(pb + i))); } }
    else { for (; i < n4; i += 4) { __m128 v = _mm_add_ps(_mm_loadu_ps(pd + i), _mm_mul_ps(vs, _mm_loadu_ps(pa + i))); _mm_storeu_ps(pd + i, v); acc = _mm_add_ps(acc, _mm_mul_ps(v, _mm_loadu_ps(pb + i))); } }
    __m128 sh1 = _mm_shuffle_ps(acc, acc, _MM_SHUFFLE(2, 3, 0, 1));
    __m128 p01_23 = _mm_add_ps(acc, sh1);
    sum = _mm_cvtss_f32(_mm_add_ss(p01_23, _mm_movehl_ps(p01_23, p01_23)));
#endif
#endif
    if (i < len) sum = pion_simd_f32_tail(pd, pa, pb, i, len, s, op, sum);
    return sum;
}

float pion_simd_f32(
    int32_t op, void *dst, int32_t d_off, void *a, int32_t a_off,
    void *b, int32_t b_off, float alpha, int32_t len) {
    float *pd = (float *)pion_simd_slice(dst, 8, d_off, (int64_t)len);
    const float *pa = (const float *)pion_simd_slice(a, 8, a_off, (int64_t)len);
    const float *pb = (op == 2 || op == 3 || op >= 5)
        ? (const float *)pion_simd_slice(b, 8, b_off, (int64_t)len)
        : NULL;
    return pion_simd_f32_kernel(pd, pa, pb, len, alpha, op);
}
