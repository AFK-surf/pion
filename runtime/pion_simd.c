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
