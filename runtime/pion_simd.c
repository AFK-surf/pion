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
#elif defined(_WIN32) && defined(__aarch64__) && !defined(__ARM_FEATURE_DOTPROD) && \
      (defined(__GNUC__) || defined(__clang__))
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>
#ifndef PF_ARM_V82_DP_INSTRUCTIONS_AVAILABLE
#define PF_ARM_V82_DP_INSTRUCTIONS_AVAILABLE 43
#endif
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

static inline uint8_t *pion_rgba8_bytes_slice(void *obj, int32_t off, int32_t n) {
    if (__builtin_expect(!obj, 0)) {
        pion_panic_oob((int64_t)off, 0);
    }
    const PionBytes *b = (const PionBytes *)obj;
    int64_t len = b->len;
    if (__builtin_expect(n < 0, 0)) {
        pion_panic_oob((int64_t)n, len);
    }
    if (__builtin_expect(off < 0 || (int64_t)off > len, 0)) {
        pion_panic_oob((int64_t)off, len);
    }
    int64_t rem = len - (int64_t)off;
    int64_t max_n = rem >> 2;
    if (__builtin_expect((int64_t)n > max_n, 0)) {
        pion_panic_oob((int64_t)off + (int64_t)n * 4, len);
    }
    if (__builtin_expect(b->cap < 0, 0)) {
        pion_panic("cannot mutate read-only mmap Bytes", "runtime/pion_simd.c", __LINE__);
    }
    if (n == 0) {
        return NULL;
    }
    return b->data + (int64_t)off;
}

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
    uint8x8_t vinv8 = vdup_n_u8((uint8_t)(255u - sa));
    uint16x8_t v255 = vdupq_n_u16(255u);
    int32_t i = 0;
    for (; i + 8 <= n; i += 8, pd += 32) {
        uint8x16_t vd0 = vld1q_u8(pd);
        uint8x16_t vd1 = vld1q_u8(pd + 16);
        uint8x8_t o0lo = vshrn_n_u16(vmlal_u8(v255, vget_low_u8(vd0), vinv8), 8);
        uint8x8_t o0hi = vshrn_n_u16(vmlal_u8(v255, vget_high_u8(vd0), vinv8), 8);
        uint8x8_t o1lo = vshrn_n_u16(vmlal_u8(v255, vget_low_u8(vd1), vinv8), 8);
        uint8x8_t o1hi = vshrn_n_u16(vmlal_u8(v255, vget_high_u8(vd1), vinv8), 8);
        vst1q_u8(pd, vaddq_u8(vs, vcombine_u8(o0lo, o0hi)));
        vst1q_u8(pd + 16, vaddq_u8(vs, vcombine_u8(o1lo, o1hi)));
    }
    for (; i + 4 <= n; i += 4, pd += 16) {
        uint8x16_t vd = vld1q_u8(pd);
        uint8x8_t olo = vshrn_n_u16(vmlal_u8(v255, vget_low_u8(vd), vinv8), 8);
        uint8x8_t ohi = vshrn_n_u16(vmlal_u8(v255, vget_high_u8(vd), vinv8), 8);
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
    for (; i + 8 <= n; i += 8, pd += 32, ps += 32) {
        uint8x16_t vs0 = vld1q_u8(ps);
        uint8x16_t vd0 = vld1q_u8(pd);
        uint8x16_t vs1 = vld1q_u8(ps + 16);
        uint8x16_t vd1 = vld1q_u8(pd + 16);
        uint8x16_t vinv0 = vsubq_u8(v255_8, vqtbl1q_u8(vs0, vidx));
        uint8x16_t vinv1 = vsubq_u8(v255_8, vqtbl1q_u8(vs1, vidx));
        uint8x8_t o0lo = vshrn_n_u16(vmlal_u8(v255_16, vget_low_u8(vd0), vget_low_u8(vinv0)), 8);
        uint8x8_t o0hi = vshrn_n_u16(vmlal_u8(v255_16, vget_high_u8(vd0), vget_high_u8(vinv0)), 8);
        uint8x8_t o1lo = vshrn_n_u16(vmlal_u8(v255_16, vget_low_u8(vd1), vget_low_u8(vinv1)), 8);
        uint8x8_t o1hi = vshrn_n_u16(vmlal_u8(v255_16, vget_high_u8(vd1), vget_high_u8(vinv1)), 8);
        vst1q_u8(pd, vaddq_u8(vs0, vcombine_u8(o0lo, o0hi)));
        vst1q_u8(pd + 16, vaddq_u8(vs1, vcombine_u8(o1lo, o1hi)));
    }
    for (; i + 4 <= n; i += 4, pd += 16, ps += 16) {
        uint8x16_t vs = vld1q_u8(ps);
        uint8x16_t vd = vld1q_u8(pd);
        uint8x16_t vinv8 = vsubq_u8(v255_8, vqtbl1q_u8(vs, vidx));
        uint8x8_t olo = vshrn_n_u16(vmlal_u8(v255_16, vget_low_u8(vd), vget_low_u8(vinv8)), 8);
        uint8x8_t ohi = vshrn_n_u16(vmlal_u8(v255_16, vget_high_u8(vd), vget_high_u8(vinv8)), 8);
        vst1q_u8(pd, vaddq_u8(vs, vcombine_u8(olo, ohi)));
    }
    if (i < n) {
        pion_over_rgba8_scalar(pd, ps, n - i);
    }
}

static inline void pion_over_solid_mask_rgba8_neon(
    uint8_t *pd, const uint8_t *pm, int32_t n, uint32_t rgba
) {
    static const uint8_t mask_idx0[16] = {
        0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3
    };
    static const uint8_t mask_idx1[16] = {
        4, 4, 4, 4, 5, 5, 5, 5, 6, 6, 6, 6, 7, 7, 7, 7
    };
    uint32_t sa_u = (rgba >> 24) & 255u;
    uint8x16_t vmidx0 = vld1q_u8(mask_idx0);
    uint8x16_t vmidx1 = vld1q_u8(mask_idx1);
    uint8x16_t vs8 = vreinterpretq_u8_u32(vdupq_n_u32(rgba));
    uint8x8_t vs8_lo = vget_low_u8(vs8);
    uint8x8_t vsa8 = vdup_n_u8((uint8_t)sa_u);
    uint8x8_t v255_8 = vdup_n_u8(255u);
    uint16x8_t v255 = vdupq_n_u16(255u);
    int32_t i = 0;
    for (; i + 8 <= n; i += 8, pd += 32, pm += 8) {
        uint64_t m8;
        memcpy(&m8, pm, 8u);
        if (m8 == 0ull) continue;
        if (sa_u == 255u && m8 == 0xFFFFFFFFFFFFFFFFull) {
            vst1q_u8(pd, vs8);
            vst1q_u8(pd + 16, vs8);
            continue;
        }
        uint8x16_t vm_raw = vreinterpretq_u8_u64(vdupq_n_u64(m8));
        uint8x16_t vm0 = vqtbl1q_u8(vm_raw, vmidx0);
        uint8x16_t vm1 = vqtbl1q_u8(vm_raw, vmidx1);
        uint8x16_t vd0 = vld1q_u8(pd);
        uint8x16_t vd1 = vld1q_u8(pd + 16);
        uint8x8_t m0lo = vget_low_u8(vm0), m0hi = vget_high_u8(vm0);
        uint8x8_t m1lo = vget_low_u8(vm1), m1hi = vget_high_u8(vm1);
        uint8x8_t k0lo = vsub_u8(v255_8, vshrn_n_u16(vmlal_u8(v255, vsa8, m0lo), 8));
        uint8x8_t k0hi = vsub_u8(v255_8, vshrn_n_u16(vmlal_u8(v255, vsa8, m0hi), 8));
        uint8x8_t k1lo = vsub_u8(v255_8, vshrn_n_u16(vmlal_u8(v255, vsa8, m1lo), 8));
        uint8x8_t k1hi = vsub_u8(v255_8, vshrn_n_u16(vmlal_u8(v255, vsa8, m1hi), 8));
        uint16x8_t v0lo = vaddq_u16(vmlal_u8(v255, vget_low_u8(vd0), k0lo), vmull_u8(vs8_lo, m0lo));
        uint16x8_t v0hi = vaddq_u16(vmlal_u8(v255, vget_high_u8(vd0), k0hi), vmull_u8(vs8_lo, m0hi));
        uint16x8_t v1lo = vaddq_u16(vmlal_u8(v255, vget_low_u8(vd1), k1lo), vmull_u8(vs8_lo, m1lo));
        uint16x8_t v1hi = vaddq_u16(vmlal_u8(v255, vget_high_u8(vd1), k1hi), vmull_u8(vs8_lo, m1hi));
        vst1q_u8(pd, vcombine_u8(vshrn_n_u16(v0lo, 8), vshrn_n_u16(v0hi, 8)));
        vst1q_u8(pd + 16, vcombine_u8(vshrn_n_u16(v1lo, 8), vshrn_n_u16(v1hi, 8)));
    }
    for (; i + 4 <= n; i += 4, pd += 16, pm += 4) {
        uint32_t m4;
        memcpy(&m4, pm, 4u);
        if (m4 == 0u) continue;
        if (sa_u == 255u && m4 == 0xFFFFFFFFu) {
            vst1q_u8(pd, vs8);
            continue;
        }
        uint8x16_t vm8 = vqtbl1q_u8(vreinterpretq_u8_u32(vdupq_n_u32(m4)), vmidx0);
        uint8x8_t mlo8 = vget_low_u8(vm8);
        uint8x8_t mhi8 = vget_high_u8(vm8);
        uint8x8_t klo8 = vsub_u8(v255_8, vshrn_n_u16(vmlal_u8(v255, vsa8, mlo8), 8));
        uint8x8_t khi8 = vsub_u8(v255_8, vshrn_n_u16(vmlal_u8(v255, vsa8, mhi8), 8));
        uint8x16_t vd = vld1q_u8(pd);
        uint16x8_t vlo = vaddq_u16(vmlal_u8(v255, vget_low_u8(vd), klo8), vmull_u8(vs8_lo, mlo8));
        uint16x8_t vhi = vaddq_u16(vmlal_u8(v255, vget_high_u8(vd), khi8), vmull_u8(vs8_lo, mhi8));
        vst1q_u8(pd, vcombine_u8(vshrn_n_u16(vlo, 8), vshrn_n_u16(vhi, 8)));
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
    static const uint8_t mask_idx0[16] = {
        0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3
    };
    static const uint8_t mask_idx1[16] = {
        4, 4, 4, 4, 5, 5, 5, 5, 6, 6, 6, 6, 7, 7, 7, 7
    };
    uint8x16_t vaidx = vld1q_u8(alpha_idx);
    uint8x16_t vmidx0 = vld1q_u8(mask_idx0);
    uint8x16_t vmidx1 = vld1q_u8(mask_idx1);
    uint8x8_t v255_8 = vdup_n_u8(255u);
    uint16x8_t v255 = vdupq_n_u16(255u);
    int32_t i = 0;
    for (; i + 8 <= n; i += 8, pd += 32, ps += 32, pm += 8) {
        uint64_t m8;
        memcpy(&m8, pm, 8u);
        if (m8 == 0ull) continue;
        uint8x16_t vm_raw = vreinterpretq_u8_u64(vdupq_n_u64(m8));
        uint8x16_t vm0 = vqtbl1q_u8(vm_raw, vmidx0);
        uint8x16_t vm1 = vqtbl1q_u8(vm_raw, vmidx1);
        uint8x16_t vs0 = vld1q_u8(ps);
        uint8x16_t vs1 = vld1q_u8(ps + 16);
        uint8x16_t vd0 = vld1q_u8(pd);
        uint8x16_t vd1 = vld1q_u8(pd + 16);
        uint8x16_t vsa0 = vqtbl1q_u8(vs0, vaidx);
        uint8x16_t vsa1 = vqtbl1q_u8(vs1, vaidx);
        uint8x8_t m0lo = vget_low_u8(vm0), m0hi = vget_high_u8(vm0);
        uint8x8_t m1lo = vget_low_u8(vm1), m1hi = vget_high_u8(vm1);
        uint8x8_t k0lo = vsub_u8(v255_8, vshrn_n_u16(vmlal_u8(v255, vget_low_u8(vsa0), m0lo), 8));
        uint8x8_t k0hi = vsub_u8(v255_8, vshrn_n_u16(vmlal_u8(v255, vget_high_u8(vsa0), m0hi), 8));
        uint8x8_t k1lo = vsub_u8(v255_8, vshrn_n_u16(vmlal_u8(v255, vget_low_u8(vsa1), m1lo), 8));
        uint8x8_t k1hi = vsub_u8(v255_8, vshrn_n_u16(vmlal_u8(v255, vget_high_u8(vsa1), m1hi), 8));
        uint16x8_t v0lo = vaddq_u16(vmlal_u8(v255, vget_low_u8(vd0), k0lo), vmull_u8(vget_low_u8(vs0), m0lo));
        uint16x8_t v0hi = vaddq_u16(vmlal_u8(v255, vget_high_u8(vd0), k0hi), vmull_u8(vget_high_u8(vs0), m0hi));
        uint16x8_t v1lo = vaddq_u16(vmlal_u8(v255, vget_low_u8(vd1), k1lo), vmull_u8(vget_low_u8(vs1), m1lo));
        uint16x8_t v1hi = vaddq_u16(vmlal_u8(v255, vget_high_u8(vd1), k1hi), vmull_u8(vget_high_u8(vs1), m1hi));
        vst1q_u8(pd, vcombine_u8(vshrn_n_u16(v0lo, 8), vshrn_n_u16(v0hi, 8)));
        vst1q_u8(pd + 16, vcombine_u8(vshrn_n_u16(v1lo, 8), vshrn_n_u16(v1hi, 8)));
    }
    for (; i + 4 <= n; i += 4, pd += 16, ps += 16, pm += 4) {
        uint32_t m4;
        memcpy(&m4, pm, 4u);
        if (m4 == 0u) continue;
        uint8x16_t vm8 = vqtbl1q_u8(vreinterpretq_u8_u32(vdupq_n_u32(m4)), vmidx0);
        uint8x16_t vs = vld1q_u8(ps);
        uint8x16_t vd = vld1q_u8(pd);
        uint8x16_t vsa8 = vqtbl1q_u8(vs, vaidx);
        uint8x8_t mlo8 = vget_low_u8(vm8);
        uint8x8_t mhi8 = vget_high_u8(vm8);
        uint8x8_t klo8 = vsub_u8(v255_8, vshrn_n_u16(vmlal_u8(v255, vget_low_u8(vsa8), mlo8), 8));
        uint8x8_t khi8 = vsub_u8(v255_8, vshrn_n_u16(vmlal_u8(v255, vget_high_u8(vsa8), mhi8), 8));
        uint16x8_t vlo = vaddq_u16(vmlal_u8(v255, vget_low_u8(vd), klo8), vmull_u8(vget_low_u8(vs), mlo8));
        uint16x8_t vhi = vaddq_u16(vmlal_u8(v255, vget_high_u8(vd), khi8), vmull_u8(vget_high_u8(vs), mhi8));
        vst1q_u8(pd, vcombine_u8(vshrn_n_u16(vlo, 8), vshrn_n_u16(vhi, 8)));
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
    uint32_t sa_u = (rgba >> 24) & 255u;
    __m128i zero = _mm_setzero_si128();
    __m128i vs8 = _mm_set1_epi32((int)rgba);
    __m128i vs16 = _mm_unpacklo_epi8(vs8, zero);
    __m128i vsa16 = _mm_set1_epi16((short)sa_u);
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
    uint32_t sa_u = (rgba >> 24) & 255u;
    __m256i zero = _mm256_setzero_si256();
    __m256i vs8 = _mm256_set1_epi32((int)rgba);
    __m256i vs16 = _mm256_unpacklo_epi8(vs8, zero);
    __m256i vsa16 = _mm256_set1_epi16((short)sa_u);
    __m256i v255 = _mm256_set1_epi16(255);
    int32_t i = 0;
    for (; i + 8 <= n; i += 8, pd += 32, pm += 8) {
        __m256i vm8 = _mm256_shuffle_epi8(_mm256_broadcastq_epi64(_mm_loadl_epi64((const __m128i *)pm)), shuf_m);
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
        __m256i vm8 = _mm256_shuffle_epi8(_mm256_broadcastq_epi64(_mm_loadl_epi64((const __m128i *)pm)), shuf_m);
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

void pion_simd_fill_rgba8_bytes(void *dst, int32_t d_off, int32_t n, uint32_t rgba) {
    uint8_t *pd = pion_rgba8_bytes_slice(dst, d_off, n);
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

#if defined(PION_SIMD_NEON) || defined(PION_SIMD_SSE2)
static PION_SIMD_NOINLINE void pion_matvec_i8_tail4_i32(
    int32_t t[4], const int8_t *w0, const int8_t *x, int32_t cols, int32_t k) {
    for (int j = 0; j < 4; j++) {
        t[j] = pion_dot_i8_scalar(w0 + (size_t)j * (size_t)cols + k, x + k, cols - k);
    }
}
#endif

#if defined(PION_SIMD_NEON)

#if defined(__ARM_FEATURE_DOTPROD) || \
    (defined(__aarch64__) && (defined(__linux__) || defined(_WIN32)) && \
     (defined(__GNUC__) || defined(__clang__)))
#if !defined(__ARM_FEATURE_DOTPROD)
static PION_SIMD_NOINLINE int pion_arm64_has_dotprod(void) {
    static int cached = 0;
    int v = __atomic_load_n(&cached, __ATOMIC_RELAXED);
    if (__builtin_expect(v == 0, 0)) {
#if defined(_WIN32)
        v = IsProcessorFeaturePresent(PF_ARM_V82_DP_INSTRUCTIONS_AVAILABLE) ? 1 : -1;
#else
        v = (getauxval(AT_HWCAP) & (1UL << 20)) ? 1 : -1;
#endif
        __atomic_store_n(&cached, v, __ATOMIC_RELAXED);
    }
    return v > 0;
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
        if (c16 < cols) {
            int32_t t[4];
            pion_matvec_i8_tail4_i32(t, w0, x, cols, c16);
            sum4 = vaddq_s32(sum4, vld1q_s32(t));
        }
        vst1q_f32(out + r, vmulq_f32(vcvtq_f32_s32(sum4), vmulq_f32(vld1q_f32(sc + r), vxs)));
    }
    for (; r < rows; r++, w0 += cols) {
        out[r] = (float)pion_dot_i8_sdot(w0, x, cols) * (sc[r] * x_scale);
    }
}
#undef PION_SDOT_ATTR
#endif

#if !defined(__ARM_FEATURE_DOTPROD)
static PION_SIMD_NOINLINE int32_t pion_dot_i8_neon(const int8_t *a, const int8_t *b, int32_t n) {
    int32x4_t acc0 = vdupq_n_s32(0), acc1 = vdupq_n_s32(0);
    int32_t n16 = n & ~15;
    for (int32_t k = 0; k < n16; k += 16) {
        int8x16_t va = vld1q_s8(a + k);
        int8x16_t vb = vld1q_s8(b + k);
        acc0 = vpadalq_s16(acc0, vmull_s8(vget_low_s8(va), vget_low_s8(vb)));
        acc1 = vpadalq_s16(acc1, vmull_s8(vget_high_s8(va), vget_high_s8(vb)));
    }
    int32_t sum = vaddvq_s32(vaddq_s32(acc0, acc1));
    if (n16 < n) sum += pion_dot_i8_scalar(a + n16, b + n16, n - n16);
    return sum;
}

static PION_SIMD_NOINLINE void pion_matvec_i8_neon(
    float *out, const int8_t *w, const int8_t *x, const float *sc,
    float x_scale, int32_t rows, int32_t cols) {
    float32x4_t vxs = vdupq_n_f32(x_scale);
    int32_t c16 = cols & ~15;
    int32_t r = 0;
    const int8_t *w0 = w;
    for (; r + 4 <= rows; r += 4, w0 += (size_t)cols * 4u) {
        const int8_t *w1 = w0 + cols;
        const int8_t *w2 = w1 + cols;
        const int8_t *w3 = w2 + cols;
        int32x4_t a0 = vdupq_n_s32(0), a1 = vdupq_n_s32(0);
        int32x4_t a2 = vdupq_n_s32(0), a3 = vdupq_n_s32(0);
        for (int32_t k = 0; k < c16; k += 16) {
            int8x16_t vx = vld1q_s8(x + k);
            int8x8_t vx_lo = vget_low_s8(vx);
            int8x8_t vx_hi = vget_high_s8(vx);
            int8x16_t r0 = vld1q_s8(w0 + k);
            int8x16_t r1 = vld1q_s8(w1 + k);
            int8x16_t r2 = vld1q_s8(w2 + k);
            int8x16_t r3 = vld1q_s8(w3 + k);
            a0 = vpadalq_s16(a0, vmull_s8(vget_low_s8(r0), vx_lo));
            a0 = vpadalq_s16(a0, vmull_s8(vget_high_s8(r0), vx_hi));
            a1 = vpadalq_s16(a1, vmull_s8(vget_low_s8(r1), vx_lo));
            a1 = vpadalq_s16(a1, vmull_s8(vget_high_s8(r1), vx_hi));
            a2 = vpadalq_s16(a2, vmull_s8(vget_low_s8(r2), vx_lo));
            a2 = vpadalq_s16(a2, vmull_s8(vget_high_s8(r2), vx_hi));
            a3 = vpadalq_s16(a3, vmull_s8(vget_low_s8(r3), vx_lo));
            a3 = vpadalq_s16(a3, vmull_s8(vget_high_s8(r3), vx_hi));
        }
        int32x4_t sum4 = vpaddq_s32(vpaddq_s32(a0, a1), vpaddq_s32(a2, a3));
        if (c16 < cols) {
            int32_t t[4];
            pion_matvec_i8_tail4_i32(t, w0, x, cols, c16);
            sum4 = vaddq_s32(sum4, vld1q_s32(t));
        }
        vst1q_f32(out + r, vmulq_f32(vcvtq_f32_s32(sum4), vmulq_f32(vld1q_f32(sc + r), vxs)));
    }
    for (; r < rows; r++, w0 += cols) {
        out[r] = (float)pion_dot_i8_neon(w0, x, cols) * (sc[r] * x_scale);
    }
}
#endif

static int32_t pion_dot_i8_raw(const int8_t *a, const int8_t *b, int32_t n) {
#if defined(__ARM_FEATURE_DOTPROD)
    return pion_dot_i8_sdot(a, b, n);
#else
#if defined(__aarch64__) && (defined(__linux__) || defined(_WIN32)) && \
    (defined(__GNUC__) || defined(__clang__))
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
#if defined(__aarch64__) && (defined(__linux__) || defined(_WIN32)) && \
    (defined(__GNUC__) || defined(__clang__))
    if (pion_arm64_has_dotprod()) {
        pion_matvec_i8_sdot(out, w, x, sc, x_scale, rows, cols);
        return;
    }
#endif
    pion_matvec_i8_neon(out, w, x, sc, x_scale, rows, cols);
#endif
}

#elif defined(PION_SIMD_SSE2)

#if defined(PION_SIMD_AVX2_RUNTIME)
__attribute__((target("avx2")))
static PION_SIMD_NOINLINE int32_t pion_dot_i8_avx2(
    const int8_t * __restrict__ a, const int8_t * __restrict__ b, int32_t n) {
    __m256i acc0 = _mm256_setzero_si256();
    __m256i acc1 = _mm256_setzero_si256();
    int32_t n32 = n & ~31;
    int32_t k = 0;
    for (; k < n32; k += 32) {
        __m256i va0 = _mm256_cvtepi8_epi16(_mm_loadu_si128((const __m128i *)(a + k)));
        __m256i vb0 = _mm256_cvtepi8_epi16(_mm_loadu_si128((const __m128i *)(b + k)));
        __m256i va1 = _mm256_cvtepi8_epi16(_mm_loadu_si128((const __m128i *)(a + k + 16)));
        __m256i vb1 = _mm256_cvtepi8_epi16(_mm_loadu_si128((const __m128i *)(b + k + 16)));
        acc0 = _mm256_add_epi32(acc0, _mm256_madd_epi16(va0, vb0));
        acc1 = _mm256_add_epi32(acc1, _mm256_madd_epi16(va1, vb1));
    }
    if (k + 16 <= n) {
        __m256i va = _mm256_cvtepi8_epi16(_mm_loadu_si128((const __m128i *)(a + k)));
        __m256i vb = _mm256_cvtepi8_epi16(_mm_loadu_si128((const __m128i *)(b + k)));
        acc0 = _mm256_add_epi32(acc0, _mm256_madd_epi16(va, vb));
        k += 16;
    }
    __m256i acc = _mm256_add_epi32(acc0, acc1);
    __m128i s = _mm_add_epi32(_mm256_castsi256_si128(acc), _mm256_extracti128_si256(acc, 1));
    s = _mm_add_epi32(s, _mm_shuffle_epi32(s, 0x4E));
    s = _mm_add_epi32(s, _mm_shuffle_epi32(s, 0xB1));
    int32_t sum = _mm_cvtsi128_si32(s);
    if (k < n) sum += pion_dot_i8_scalar(a + k, b + k, n - k);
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
        if (c16 < cols) {
            int32_t t[4];
            pion_matvec_i8_tail4_i32(t, w0, x, cols, c16);
            sum4 = _mm_add_epi32(sum4, _mm_loadu_si128((const __m128i *)t));
        }
        _mm_storeu_ps(out + r, _mm_mul_ps(_mm_cvtepi32_ps(sum4), _mm_mul_ps(_mm_loadu_ps(sc + r), vxs)));
    }
    for (; r < rows; r++, w0 += cols) {
        out[r] = (float)pion_dot_i8_avx2(w0, x, cols) * (sc[r] * x_scale);
    }
}
#endif

/* Baseline x86-64 SSE2 16-wide INT8 dot + 4-row tiled matvec (safe on Win64 MinGW without 32B YMM spills). */
static PION_SIMD_NOINLINE int32_t pion_dot_i8_sse2(
    const int8_t * __restrict__ a, const int8_t * __restrict__ b, int32_t n) {
    __m128i zero = _mm_setzero_si128();
    __m128i acc0 = _mm_setzero_si128();
    __m128i acc1 = _mm_setzero_si128();
    int32_t n16 = n & ~15;
    for (int32_t k = 0; k < n16; k += 16) {
        __m128i va = _mm_loadu_si128((const __m128i *)(a + k));
        __m128i vb = _mm_loadu_si128((const __m128i *)(b + k));
        __m128i a_lo = _mm_srai_epi16(_mm_unpacklo_epi8(zero, va), 8);
        __m128i b_lo = _mm_srai_epi16(_mm_unpacklo_epi8(zero, vb), 8);
        __m128i a_hi = _mm_srai_epi16(_mm_unpackhi_epi8(zero, va), 8);
        __m128i b_hi = _mm_srai_epi16(_mm_unpackhi_epi8(zero, vb), 8);
        acc0 = _mm_add_epi32(acc0, _mm_madd_epi16(a_lo, b_lo));
        acc1 = _mm_add_epi32(acc1, _mm_madd_epi16(a_hi, b_hi));
    }
    __m128i acc = _mm_add_epi32(acc0, acc1);
    __m128i s = _mm_add_epi32(acc, _mm_shuffle_epi32(acc, 0x4E));
    s = _mm_add_epi32(s, _mm_shuffle_epi32(s, 0xB1));
    int32_t sum = _mm_cvtsi128_si32(s);
    if (n16 < n) sum += pion_dot_i8_scalar(a + n16, b + n16, n - n16);
    return sum;
}

static PION_SIMD_NOINLINE void pion_matvec_i8_sse2(
    float *out, const int8_t *w, const int8_t *x, const float *sc,
    float x_scale, int32_t rows, int32_t cols) {
    __m128i zero = _mm_setzero_si128();
    __m128 vxs = _mm_set1_ps(x_scale);
    int32_t c16 = cols & ~15;
    int32_t r = 0;
    const int8_t *w0 = w;
    for (; r + 4 <= rows; r += 4, w0 += (size_t)cols * 4u) {
        const int8_t *w1 = w0 + cols;
        const int8_t *w2 = w1 + cols;
        const int8_t *w3 = w2 + cols;
        __m128i a0 = zero, a1 = zero, a2 = zero, a3 = zero;
        for (int32_t k = 0; k < c16; k += 16) {
            __m128i vx = _mm_loadu_si128((const __m128i *)(x + k));
            __m128i x_lo = _mm_srai_epi16(_mm_unpacklo_epi8(zero, vx), 8);
            __m128i x_hi = _mm_srai_epi16(_mm_unpackhi_epi8(zero, vx), 8);
            __m128i r0 = _mm_loadu_si128((const __m128i *)(w0 + k));
            __m128i r1 = _mm_loadu_si128((const __m128i *)(w1 + k));
            __m128i r2 = _mm_loadu_si128((const __m128i *)(w2 + k));
            __m128i r3 = _mm_loadu_si128((const __m128i *)(w3 + k));
            a0 = _mm_add_epi32(a0, _mm_madd_epi16(_mm_srai_epi16(_mm_unpacklo_epi8(zero, r0), 8), x_lo));
            a0 = _mm_add_epi32(a0, _mm_madd_epi16(_mm_srai_epi16(_mm_unpackhi_epi8(zero, r0), 8), x_hi));
            a1 = _mm_add_epi32(a1, _mm_madd_epi16(_mm_srai_epi16(_mm_unpacklo_epi8(zero, r1), 8), x_lo));
            a1 = _mm_add_epi32(a1, _mm_madd_epi16(_mm_srai_epi16(_mm_unpackhi_epi8(zero, r1), 8), x_hi));
            a2 = _mm_add_epi32(a2, _mm_madd_epi16(_mm_srai_epi16(_mm_unpacklo_epi8(zero, r2), 8), x_lo));
            a2 = _mm_add_epi32(a2, _mm_madd_epi16(_mm_srai_epi16(_mm_unpackhi_epi8(zero, r2), 8), x_hi));
            a3 = _mm_add_epi32(a3, _mm_madd_epi16(_mm_srai_epi16(_mm_unpacklo_epi8(zero, r3), 8), x_lo));
            a3 = _mm_add_epi32(a3, _mm_madd_epi16(_mm_srai_epi16(_mm_unpackhi_epi8(zero, r3), 8), x_hi));
        }
        /* Transpose-sum 4x4 int32 lanes into sum4 = [sum(a0), sum(a1), sum(a2), sum(a3)]. */
        __m128i t0 = _mm_unpacklo_epi32(a0, a1);
        __m128i t1 = _mm_unpackhi_epi32(a0, a1);
        __m128i t2 = _mm_unpacklo_epi32(a2, a3);
        __m128i t3 = _mm_unpackhi_epi32(a2, a3);
        __m128i s01 = _mm_add_epi32(t0, t1);
        __m128i s23 = _mm_add_epi32(t2, t3);
        __m128i sum4 = _mm_add_epi32(_mm_unpacklo_epi64(s01, s23), _mm_unpackhi_epi64(s01, s23));
        if (c16 < cols) {
            int32_t t[4];
            pion_matvec_i8_tail4_i32(t, w0, x, cols, c16);
            sum4 = _mm_add_epi32(sum4, _mm_loadu_si128((const __m128i *)t));
        }
        _mm_storeu_ps(out + r, _mm_mul_ps(_mm_cvtepi32_ps(sum4), _mm_mul_ps(_mm_loadu_ps(sc + r), vxs)));
    }
    for (; r < rows; r++, w0 += cols) {
        out[r] = (float)pion_dot_i8_sse2(w0, x, cols) * (sc[r] * x_scale);
    }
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
    pion_matvec_i8_sse2(out, w, x, sc, x_scale, rows, cols);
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
        for (int32_t r = 0; r < rows; r++) po[r] = 0.0f * (ps[r] * x_scale);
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

#if defined(PION_SIMD_NEON) || defined(PION_SIMD_SSE2)
/* Exact partial-overlap guard (p1 != p2 && |p1 - p2| < len * 4) matching
 * Wasm32 +simd128 (wsimd_emit_partial_overlap_i32) so overlapping write ops
 * fall back to identical element-by-element scalar order on every backend. */
static inline int pion_f32_has_overlap(
    const float *pd, const float *pa, const float *pb, int32_t op, int32_t len) {
    if (op == 0) return 0;
    uintptr_t ud = (uintptr_t)pd;
    uintptr_t nb = (uintptr_t)(uint32_t)len * sizeof(float);
    uintptr_t ua = (uintptr_t)pa;
    if (ud != ua && ((uintptr_t)(ud - ua) < nb || (uintptr_t)(ua - ud) < nb)) return 1;
    if (pb) {
        uintptr_t ub = (uintptr_t)pb;
        if (ud != ub && ((uintptr_t)(ud - ub) < nb || (uintptr_t)(ub - ud) < nb)) return 1;
    }
    return 0;
}
#endif

#if defined(PION_SIMD_AVX2_RUNTIME)
__attribute__((target("avx2")))
static PION_SIMD_NOINLINE float pion_simd_f32_avx2(
    float *pd, const float *pa, const float *pb, int32_t len, float s, int32_t op) {
    int32_t i = 0;
    int32_t n16 = len & ~15;
    int32_t n8 = len & ~7;
    int32_t n4 = len & ~3;
    __m256 vs = _mm256_set1_ps(s);
    __m256 acc0 = _mm256_setzero_ps();
    __m256 acc1 = _mm256_setzero_ps();
    __m128 lo_tail = _mm_setzero_ps();
    if (op == 0) {
        /* 2x8 AVX2 accumulators: ymm0=[a0,a1], ymm1=[a2,a3]; bit-for-bit identical
         * to canonical 4x4 (a0+a2)+(a1+a3) tree on NEON, SSE2, and Wasm32 +simd128. */
        for (; i < n16; i += 16) {
            acc0 = _mm256_add_ps(acc0, _mm256_mul_ps(_mm256_loadu_ps(pd + i),     _mm256_loadu_ps(pa + i)));
            acc1 = _mm256_add_ps(acc1, _mm256_mul_ps(_mm256_loadu_ps(pd + i + 8), _mm256_loadu_ps(pa + i + 8)));
        }
        if (i < n8) {
            acc0 = _mm256_add_ps(acc0, _mm256_mul_ps(_mm256_loadu_ps(pd + i), _mm256_loadu_ps(pa + i)));
            i += 8;
        }
        if (i < n4) {
            lo_tail = _mm_mul_ps(_mm_loadu_ps(pd + i), _mm_loadu_ps(pa + i));
            i += 4;
        }
    } else if (op == 1) {
        for (; i < n16; i += 16) {
            __m256 v0 = _mm256_add_ps(_mm256_loadu_ps(pd + i), _mm256_mul_ps(vs, _mm256_loadu_ps(pa + i)));
            __m256 v1 = _mm256_add_ps(_mm256_loadu_ps(pd + i + 8), _mm256_mul_ps(vs, _mm256_loadu_ps(pa + i + 8)));
            _mm256_storeu_ps(pd + i, v0);
            _mm256_storeu_ps(pd + i + 8, v1);
        }
        if (i < n8) {
            _mm256_storeu_ps(pd + i, _mm256_add_ps(_mm256_loadu_ps(pd + i), _mm256_mul_ps(vs, _mm256_loadu_ps(pa + i))));
            i += 8;
        }
    } else if (op == 2) {
        for (; i < n16; i += 16) {
            __m256 v0 = _mm256_mul_ps(_mm256_loadu_ps(pa + i), _mm256_loadu_ps(pb + i));
            __m256 v1 = _mm256_mul_ps(_mm256_loadu_ps(pa + i + 8), _mm256_loadu_ps(pb + i + 8));
            _mm256_storeu_ps(pd + i, v0);
            _mm256_storeu_ps(pd + i + 8, v1);
        }
        if (i < n8) {
            _mm256_storeu_ps(pd + i, _mm256_mul_ps(_mm256_loadu_ps(pa + i), _mm256_loadu_ps(pb + i)));
            i += 8;
        }
    } else if (op == 3) {
        for (; i < n16; i += 16) {
            __m256 v0 = _mm256_add_ps(_mm256_loadu_ps(pa + i), _mm256_loadu_ps(pb + i));
            __m256 v1 = _mm256_add_ps(_mm256_loadu_ps(pa + i + 8), _mm256_loadu_ps(pb + i + 8));
            _mm256_storeu_ps(pd + i, v0);
            _mm256_storeu_ps(pd + i + 8, v1);
        }
        if (i < n8) {
            _mm256_storeu_ps(pd + i, _mm256_add_ps(_mm256_loadu_ps(pa + i), _mm256_loadu_ps(pb + i)));
            i += 8;
        }
    } else if (op == 4) {
        for (; i < n16; i += 16) {
            __m256 v0 = _mm256_mul_ps(_mm256_loadu_ps(pa + i), vs);
            __m256 v1 = _mm256_mul_ps(_mm256_loadu_ps(pa + i + 8), vs);
            _mm256_storeu_ps(pd + i, v0);
            _mm256_storeu_ps(pd + i + 8, v1);
        }
        if (i < n8) {
            _mm256_storeu_ps(pd + i, _mm256_mul_ps(_mm256_loadu_ps(pa + i), vs));
            i += 8;
        }
    } else if (op == 5) {
        /* 1x8 AVX2 accumulator: ymm0=[a0,a1], bit-for-bit identical to canonical 2x4 tree. */
        for (; i < n8; i += 8) {
            __m256 v = _mm256_mul_ps(_mm256_loadu_ps(pd + i), _mm256_loadu_ps(pa + i));
            _mm256_storeu_ps(pd + i, v);
            acc0 = _mm256_add_ps(acc0, _mm256_mul_ps(v, _mm256_loadu_ps(pb + i)));
        }
        if (i < n4) {
            __m128 v = _mm_mul_ps(_mm_loadu_ps(pd + i), _mm_loadu_ps(pa + i));
            _mm_storeu_ps(pd + i, v);
            lo_tail = _mm_mul_ps(v, _mm_loadu_ps(pb + i));
            i += 4;
        }
    } else {
        for (; i < n8; i += 8) {
            __m256 v = _mm256_add_ps(_mm256_loadu_ps(pd + i), _mm256_mul_ps(vs, _mm256_loadu_ps(pa + i)));
            _mm256_storeu_ps(pd + i, v);
            acc0 = _mm256_add_ps(acc0, _mm256_mul_ps(v, _mm256_loadu_ps(pb + i)));
        }
        if (i < n4) {
            __m128 vs4 = _mm_set1_ps(s);
            __m128 v = _mm_add_ps(_mm_loadu_ps(pd + i), _mm_mul_ps(vs4, _mm_loadu_ps(pa + i)));
            _mm_storeu_ps(pd + i, v);
            lo_tail = _mm_mul_ps(v, _mm_loadu_ps(pb + i));
            i += 4;
        }
    }
    float sum = 0.0f;
    if (op == 0 || op >= 5) {
        __m128 a0 = _mm256_castps256_ps128(acc0);
        __m128 a1 = _mm256_extractf128_ps(acc0, 1);
        if (n8 < n4) a0 = _mm_add_ps(a0, lo_tail);
        __m128 s4;
        if (op == 0) {
            __m128 a2 = _mm256_castps256_ps128(acc1);
            __m128 a3 = _mm256_extractf128_ps(acc1, 1);
            s4 = _mm_add_ps(_mm_add_ps(a0, a2), _mm_add_ps(a1, a3));
        } else {
            s4 = _mm_add_ps(a0, a1);
        }
        __m128 sh1 = _mm_shuffle_ps(s4, s4, _MM_SHUFFLE(2, 3, 0, 1));
        __m128 p01_23 = _mm_add_ps(s4, sh1);
        sum = _mm_cvtss_f32(_mm_add_ss(p01_23, _mm_movehl_ps(p01_23, p01_23)));
    }
    if (i < len) sum = pion_simd_f32_tail(pd, pa, pb, i, len, s, op, sum);
    return sum;
}
#endif

static float pion_simd_f32_kernel(
    float *pd, const float *pa, const float *pb,
    int32_t len, float s, int32_t op) {
    int32_t i = 0;
    float sum = 0.0f;
#if defined(PION_SIMD_NEON) || defined(PION_SIMD_SSE2)
    if (pion_f32_has_overlap(pd, pa, pb, op, len)) {
        return pion_simd_f32_tail(pd, pa, pb, 0, len, s, op, 0.0f);
    }
#if defined(PION_SIMD_AVX2_RUNTIME)
    if (len >= 8 && pion_has_avx2()) {
        return pion_simd_f32_avx2(pd, pa, pb, len, s, op);
    }
#endif
    int32_t n4 = len & ~3;
    int32_t n8 = len & ~7;
    int32_t n16 = len & ~15;
#if defined(PION_SIMD_NEON)
    float32x4_t vs = vdupq_n_f32(s);
    float32x4_t acc = vdupq_n_f32(0.0f);
    float32x4_t acc1 = vdupq_n_f32(0.0f);
    if (op == 0) {
        float32x4_t acc2 = vdupq_n_f32(0.0f);
        float32x4_t acc3 = vdupq_n_f32(0.0f);
        for (; i < n16; i += 16) {
            acc  = vaddq_f32(acc,  vmulq_f32(vld1q_f32(pd + i),      vld1q_f32(pa + i)));
            acc1 = vaddq_f32(acc1, vmulq_f32(vld1q_f32(pd + i + 4),  vld1q_f32(pa + i + 4)));
            acc2 = vaddq_f32(acc2, vmulq_f32(vld1q_f32(pd + i + 8),  vld1q_f32(pa + i + 8)));
            acc3 = vaddq_f32(acc3, vmulq_f32(vld1q_f32(pd + i + 12), vld1q_f32(pa + i + 12)));
        }
        if (i < n8) {
            acc  = vaddq_f32(acc,  vmulq_f32(vld1q_f32(pd + i),     vld1q_f32(pa + i)));
            acc1 = vaddq_f32(acc1, vmulq_f32(vld1q_f32(pd + i + 4), vld1q_f32(pa + i + 4)));
            i += 8;
        }
        if (i < n4) {
            acc = vaddq_f32(acc, vmulq_f32(vld1q_f32(pd + i), vld1q_f32(pa + i)));
            i += 4;
        }
        acc = vaddq_f32(acc, acc2);
        acc1 = vaddq_f32(acc1, acc3);
    } else if (op == 1) {
        for (; i < n8; i += 8) {
            float32x4_t v0 = vaddq_f32(vld1q_f32(pd + i), vmulq_f32(vs, vld1q_f32(pa + i)));
            float32x4_t v1 = vaddq_f32(vld1q_f32(pd + i + 4), vmulq_f32(vs, vld1q_f32(pa + i + 4)));
            vst1q_f32(pd + i, v0);
            vst1q_f32(pd + i + 4, v1);
        }
        if (i < n4) { vst1q_f32(pd + i, vaddq_f32(vld1q_f32(pd + i), vmulq_f32(vs, vld1q_f32(pa + i)))); i += 4; }
    } else if (op == 2) {
        for (; i < n8; i += 8) {
            float32x4_t v0 = vmulq_f32(vld1q_f32(pa + i), vld1q_f32(pb + i));
            float32x4_t v1 = vmulq_f32(vld1q_f32(pa + i + 4), vld1q_f32(pb + i + 4));
            vst1q_f32(pd + i, v0);
            vst1q_f32(pd + i + 4, v1);
        }
        if (i < n4) { vst1q_f32(pd + i, vmulq_f32(vld1q_f32(pa + i), vld1q_f32(pb + i))); i += 4; }
    } else if (op == 3) {
        for (; i < n8; i += 8) {
            float32x4_t v0 = vaddq_f32(vld1q_f32(pa + i), vld1q_f32(pb + i));
            float32x4_t v1 = vaddq_f32(vld1q_f32(pa + i + 4), vld1q_f32(pb + i + 4));
            vst1q_f32(pd + i, v0);
            vst1q_f32(pd + i + 4, v1);
        }
        if (i < n4) { vst1q_f32(pd + i, vaddq_f32(vld1q_f32(pa + i), vld1q_f32(pb + i))); i += 4; }
    } else if (op == 4) {
        for (; i < n8; i += 8) {
            float32x4_t v0 = vmulq_f32(vld1q_f32(pa + i), vs);
            float32x4_t v1 = vmulq_f32(vld1q_f32(pa + i + 4), vs);
            vst1q_f32(pd + i, v0);
            vst1q_f32(pd + i + 4, v1);
        }
        if (i < n4) { vst1q_f32(pd + i, vmulq_f32(vld1q_f32(pa + i), vs)); i += 4; }
    } else if (op == 5) {
        for (; i < n8; i += 8) {
            float32x4_t v0 = vmulq_f32(vld1q_f32(pd + i), vld1q_f32(pa + i));
            vst1q_f32(pd + i, v0);
            acc = vaddq_f32(acc, vmulq_f32(v0, vld1q_f32(pb + i)));
            float32x4_t v1 = vmulq_f32(vld1q_f32(pd + i + 4), vld1q_f32(pa + i + 4));
            vst1q_f32(pd + i + 4, v1);
            acc1 = vaddq_f32(acc1, vmulq_f32(v1, vld1q_f32(pb + i + 4)));
        }
        if (i < n4) {
            float32x4_t v = vmulq_f32(vld1q_f32(pd + i), vld1q_f32(pa + i));
            vst1q_f32(pd + i, v);
            acc = vaddq_f32(acc, vmulq_f32(v, vld1q_f32(pb + i)));
            i += 4;
        }
    } else {
        for (; i < n8; i += 8) {
            float32x4_t v0 = vaddq_f32(vld1q_f32(pd + i), vmulq_f32(vs, vld1q_f32(pa + i)));
            vst1q_f32(pd + i, v0);
            acc = vaddq_f32(acc, vmulq_f32(v0, vld1q_f32(pb + i)));
            float32x4_t v1 = vaddq_f32(vld1q_f32(pd + i + 4), vmulq_f32(vs, vld1q_f32(pa + i + 4)));
            vst1q_f32(pd + i + 4, v1);
            acc1 = vaddq_f32(acc1, vmulq_f32(v1, vld1q_f32(pb + i + 4)));
        }
        if (i < n4) {
            float32x4_t v = vaddq_f32(vld1q_f32(pd + i), vmulq_f32(vs, vld1q_f32(pa + i)));
            vst1q_f32(pd + i, v);
            acc = vaddq_f32(acc, vmulq_f32(v, vld1q_f32(pb + i)));
            i += 4;
        }
    }
    if (op == 0 || op >= 5) {
        acc = vaddq_f32(acc, acc1);
        /* Match x86_64 AVX2/SSE2 and Wasm32 +simd128 exact (lane0+lane1)+(lane2+lane3) order. */
        float32x2_t hp = vpadd_f32(vget_low_f32(acc), vget_high_f32(acc));
        sum = vget_lane_f32(hp, 0) + vget_lane_f32(hp, 1);
    }
#else
    __m128 vs = _mm_set1_ps(s);
    __m128 acc = _mm_setzero_ps();
    __m128 acc1 = _mm_setzero_ps();
    if (op == 0) {
        __m128 acc2 = _mm_setzero_ps();
        __m128 acc3 = _mm_setzero_ps();
        for (; i < n16; i += 16) {
            acc  = _mm_add_ps(acc,  _mm_mul_ps(_mm_loadu_ps(pd + i),      _mm_loadu_ps(pa + i)));
            acc1 = _mm_add_ps(acc1, _mm_mul_ps(_mm_loadu_ps(pd + i + 4),  _mm_loadu_ps(pa + i + 4)));
            acc2 = _mm_add_ps(acc2, _mm_mul_ps(_mm_loadu_ps(pd + i + 8),  _mm_loadu_ps(pa + i + 8)));
            acc3 = _mm_add_ps(acc3, _mm_mul_ps(_mm_loadu_ps(pd + i + 12), _mm_loadu_ps(pa + i + 12)));
        }
        if (i < n8) {
            acc  = _mm_add_ps(acc,  _mm_mul_ps(_mm_loadu_ps(pd + i),     _mm_loadu_ps(pa + i)));
            acc1 = _mm_add_ps(acc1, _mm_mul_ps(_mm_loadu_ps(pd + i + 4), _mm_loadu_ps(pa + i + 4)));
            i += 8;
        }
        if (i < n4) { acc = _mm_add_ps(acc, _mm_mul_ps(_mm_loadu_ps(pd + i), _mm_loadu_ps(pa + i))); i += 4; }
        acc = _mm_add_ps(acc, acc2);
        acc1 = _mm_add_ps(acc1, acc3);
    } else if (op == 1) {
        for (; i < n8; i += 8) {
            __m128 v0 = _mm_add_ps(_mm_loadu_ps(pd + i), _mm_mul_ps(vs, _mm_loadu_ps(pa + i)));
            __m128 v1 = _mm_add_ps(_mm_loadu_ps(pd + i + 4), _mm_mul_ps(vs, _mm_loadu_ps(pa + i + 4)));
            _mm_storeu_ps(pd + i, v0);
            _mm_storeu_ps(pd + i + 4, v1);
        }
        if (i < n4) { _mm_storeu_ps(pd + i, _mm_add_ps(_mm_loadu_ps(pd + i), _mm_mul_ps(vs, _mm_loadu_ps(pa + i)))); i += 4; }
    } else if (op == 2) {
        for (; i < n8; i += 8) {
            __m128 v0 = _mm_mul_ps(_mm_loadu_ps(pa + i), _mm_loadu_ps(pb + i));
            __m128 v1 = _mm_mul_ps(_mm_loadu_ps(pa + i + 4), _mm_loadu_ps(pb + i + 4));
            _mm_storeu_ps(pd + i, v0);
            _mm_storeu_ps(pd + i + 4, v1);
        }
        if (i < n4) { _mm_storeu_ps(pd + i, _mm_mul_ps(_mm_loadu_ps(pa + i), _mm_loadu_ps(pb + i))); i += 4; }
    } else if (op == 3) {
        for (; i < n8; i += 8) {
            __m128 v0 = _mm_add_ps(_mm_loadu_ps(pa + i), _mm_loadu_ps(pb + i));
            __m128 v1 = _mm_add_ps(_mm_loadu_ps(pa + i + 4), _mm_loadu_ps(pb + i + 4));
            _mm_storeu_ps(pd + i, v0);
            _mm_storeu_ps(pd + i + 4, v1);
        }
        if (i < n4) { _mm_storeu_ps(pd + i, _mm_add_ps(_mm_loadu_ps(pa + i), _mm_loadu_ps(pb + i))); i += 4; }
    } else if (op == 4) {
        for (; i < n8; i += 8) {
            __m128 v0 = _mm_mul_ps(_mm_loadu_ps(pa + i), vs);
            __m128 v1 = _mm_mul_ps(_mm_loadu_ps(pa + i + 4), vs);
            _mm_storeu_ps(pd + i, v0);
            _mm_storeu_ps(pd + i + 4, v1);
        }
        if (i < n4) { _mm_storeu_ps(pd + i, _mm_mul_ps(_mm_loadu_ps(pa + i), vs)); i += 4; }
    } else if (op == 5) {
        for (; i < n8; i += 8) {
            __m128 v0 = _mm_mul_ps(_mm_loadu_ps(pd + i), _mm_loadu_ps(pa + i));
            _mm_storeu_ps(pd + i, v0);
            acc = _mm_add_ps(acc, _mm_mul_ps(v0, _mm_loadu_ps(pb + i)));
            __m128 v1 = _mm_mul_ps(_mm_loadu_ps(pd + i + 4), _mm_loadu_ps(pa + i + 4));
            _mm_storeu_ps(pd + i + 4, v1);
            acc1 = _mm_add_ps(acc1, _mm_mul_ps(v1, _mm_loadu_ps(pb + i + 4)));
        }
        if (i < n4) {
            __m128 v = _mm_mul_ps(_mm_loadu_ps(pd + i), _mm_loadu_ps(pa + i));
            _mm_storeu_ps(pd + i, v);
            acc = _mm_add_ps(acc, _mm_mul_ps(v, _mm_loadu_ps(pb + i)));
            i += 4;
        }
    } else {
        for (; i < n8; i += 8) {
            __m128 v0 = _mm_add_ps(_mm_loadu_ps(pd + i), _mm_mul_ps(vs, _mm_loadu_ps(pa + i)));
            _mm_storeu_ps(pd + i, v0);
            acc = _mm_add_ps(acc, _mm_mul_ps(v0, _mm_loadu_ps(pb + i)));
            __m128 v1 = _mm_add_ps(_mm_loadu_ps(pd + i + 4), _mm_mul_ps(vs, _mm_loadu_ps(pa + i + 4)));
            _mm_storeu_ps(pd + i + 4, v1);
            acc1 = _mm_add_ps(acc1, _mm_mul_ps(v1, _mm_loadu_ps(pb + i + 4)));
        }
        if (i < n4) {
            __m128 v = _mm_add_ps(_mm_loadu_ps(pd + i), _mm_mul_ps(vs, _mm_loadu_ps(pa + i)));
            _mm_storeu_ps(pd + i, v);
            acc = _mm_add_ps(acc, _mm_mul_ps(v, _mm_loadu_ps(pb + i)));
            i += 4;
        }
    }
    if (op == 0 || op >= 5) {
        acc = _mm_add_ps(acc, acc1);
        __m128 sh1 = _mm_shuffle_ps(acc, acc, _MM_SHUFFLE(2, 3, 0, 1));
        __m128 p01_23 = _mm_add_ps(acc, sh1);
        sum = _mm_cvtss_f32(_mm_add_ss(p01_23, _mm_movehl_ps(p01_23, p01_23)));
    }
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

/* ============================================================================
 * 4-row sparse-strip coverage & alpha flush primitives (strictly 0-FMA,
 * bit-exact across ARM64 NEON, x86_64 SSE2, Wasm32 +simd128, and scalar).
 * ============================================================================ */

static inline float *pion_strip_f32_slice(void *obj, int32_t off, int64_t need) {
    if (__builtin_expect(obj != NULL, 1)) {
        const PionArray *a = (const PionArray *)obj;
        if (__builtin_expect(
                a->elem_stride == 4 && off >= 0 &&
                (int64_t)off <= a->len && need <= a->len - (int64_t)off, 1)) {
            return (float *)a->data + (size_t)off;
        }
    }
    return (float *)pion_simd_slice(obj, 8, off, need);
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
    return (uint8_t *)pion_simd_slice(obj, 2, off, need);
}

#if !defined(PION_SIMD_NEON) && !defined(PION_SIMD_SSE2)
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
            float xr = rv * x_slope + line_px_base_yx;
            float xl = l * x_slope + line_px_base_yx;
            float a = h * (((xr + xl) * (-0.5f)) + px_rx);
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

#if defined(PION_SIMD_NEON)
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
    float32x4_t v_xslope = vdupq_n_f32(x_slope);
    float32x4_t v_base = vdupq_n_f32(line_px_base_yx);
    float32x4_t v_nhalf = vdupq_n_f32(-0.5f);
    float32x4_t v_sign = vdupq_n_f32(sign);
    float32x4_t acc = vdupq_n_f32(0.0f);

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
#elif defined(PION_SIMD_SSE2)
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
    __m128 acc = _mm_setzero_ps();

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

#if defined(PION_SIMD_NEON)
    return pion_strip_line4_neon_core(
        loc16, acc4, top_x, top_y, bot_y, y_slope, x_slope, line_px_base_yx, sign, dir);
#elif defined(PION_SIMD_SSE2)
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

#if defined(PION_SIMD_NEON)
    pion_strip_flush16_neon_core(loc16, out16, acc4, even_odd, aliasing, reset_loc);
#elif defined(PION_SIMD_SSE2)
    pion_strip_flush16_sse2_core(loc16, out16, acc4, even_odd, aliasing, reset_loc);
#else
    pion_strip_flush16_scalar_core(loc16, out16, acc4, even_odd, aliasing, reset_loc);
#endif
}
