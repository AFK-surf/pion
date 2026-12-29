/*
 * On-demand Native SIMD 4-chunk BLAKE3 compression runtime
 * (`pion_simd_blake3.o` member inside `libpionrt_simd.a`).
 *
 * Computes the chaining values of 4 contiguous 1024-byte BLAKE3 chunks from
 * `data[off .. off + 4096)` in parallel using 4-lane 32-bit vectors (lane `c`
 * holds chunk `c` with counter `ctr + c`, block_len 64, and `CHUNK_START` /
 * `CHUNK_END` ORed into `flags` on blocks 0 and 15).
 *
 * Separate archive member so callers that do not reference
 * `simd_blake3_hash4_chunks` link +0 B of this code.
 */
#include "pion_rt.h"

#include <stdint.h>
#include <string.h>

#if defined(__aarch64__) || defined(_M_ARM64)
#include <arm_neon.h>
#define PION_B3_NEON 1
#elif defined(__x86_64__) || defined(_M_X64)
#include <emmintrin.h>
#define PION_B3_SSE2 1
#if (defined(__GNUC__) || defined(__clang__)) && !(defined(_WIN32) && !defined(__clang__))
#include <immintrin.h>
#include <tmmintrin.h>
#define PION_B3_DISPATCH 1
#endif
#endif

#if defined(__GNUC__) || defined(__clang__)
#define PION_B3_COLD __attribute__((cold, noinline))
#define PION_B3_NOINLINE __attribute__((noinline))
#else
#define PION_B3_COLD
#define PION_B3_NOINLINE
#endif

static const uint32_t PION_B3_IV[8] = {
    0x6A09E667u, 0xBB67AE85u, 0x3C6EF372u, 0xA54FF53Au,
    0x510E527Fu, 0x9B05688Cu, 0x1F83D9ABu, 0x5BE0CD19u,
};

#define PION_B3_CHUNK_START 1u
#define PION_B3_CHUNK_END   2u

/*
 * Dispatch level: -1 = detect on first call, 0 = scalar, 1 = NEON / SSE2,
 * 2 = SSSE3 (x86_64), 3 = AVX2 (x86_64, 3-operand VEX 4-way).
 */
int32_t pion_simd_blake3_level = -1;

#if defined(PION_B3_DISPATCH)
PION_B3_COLD static int32_t pion_b3_probe_level(void) {
    uint32_t eax = 0, ebx = 0, ecx = 0, edx = 0;
    __asm__ __volatile__("cpuid" : "=a"(eax), "=b"(ebx), "=c"(ecx), "=d"(edx) : "a"(0), "c"(0));
    uint32_t max_leaf = eax;
    if (max_leaf < 1u) return 1;
    __asm__ __volatile__("cpuid" : "=a"(eax), "=b"(ebx), "=c"(ecx), "=d"(edx) : "a"(1), "c"(0));
    int has_ssse3 = (ecx & (1u << 9)) != 0u;
    if (max_leaf >= 7u && (ecx & ((1u << 27) | (1u << 28))) == ((1u << 27) | (1u << 28))) {
        uint32_t xcr0_lo = 0, xcr0_hi = 0;
        /* xgetbv (0F 01 D0) encoded raw so baseline -O2 needs no -mxsave. */
        __asm__ __volatile__(".byte 0x0f, 0x01, 0xd0" : "=a"(xcr0_lo), "=d"(xcr0_hi) : "c"(0));
        (void)xcr0_hi;
        if ((xcr0_lo & 0x6u) == 0x6u) {
            __asm__ __volatile__("cpuid" : "=a"(eax), "=b"(ebx), "=c"(ecx), "=d"(edx) : "a"(7), "c"(0));
            if ((ebx & (1u << 5)) != 0u) return 3;
        }
    }
    return has_ssse3 ? 2 : 1;
}

static inline int32_t pion_b3_level(void) {
    int32_t v = __atomic_load_n(&pion_simd_blake3_level, __ATOMIC_RELAXED);
    if (__builtin_expect(v < 0, 0)) {
        v = pion_b3_probe_level();
        __atomic_store_n(&pion_simd_blake3_level, v, __ATOMIC_RELAXED);
    }
    return v;
}
#elif defined(PION_B3_NEON) || defined(PION_B3_SSE2)
static inline int32_t pion_b3_level(void) {
    int32_t v = pion_simd_blake3_level;
    return v < 0 ? 1 : (v > 1 ? 1 : v);
}
#else
static inline int32_t pion_b3_level(void) {
    return 0;
}
#endif

static inline uint32_t pion_b3_load_le32(const uint8_t *p) {
    uint32_t v;
    memcpy(&v, p, 4);
#if defined(__BYTE_ORDER__) && defined(__ORDER_BIG_ENDIAN__) && __BYTE_ORDER__ == __ORDER_BIG_ENDIAN__
    return __builtin_bswap32(v);
#else
    return v;
#endif
}

static inline uint32_t pion_b3_rotr32(uint32_t x, unsigned n) {
    return (x >> n) | (x << (32u - n));
}

#define PION_B3_SCALAR_G(a, b, c, d, mx, my) \
    do {                                     \
        (a) = (a) + (b) + (mx);              \
        (d) = pion_b3_rotr32((d) ^ (a), 16); \
        (c) = (c) + (d);                     \
        (b) = pion_b3_rotr32((b) ^ (c), 12); \
        (a) = (a) + (b) + (my);              \
        (d) = pion_b3_rotr32((d) ^ (a), 8);  \
        (c) = (c) + (d);                     \
        (b) = pion_b3_rotr32((b) ^ (c), 7);  \
    } while (0)

#define PION_B3_ROUND(G, s, m, i0,i1,i2,i3,i4,i5,i6,i7,i8,i9,i10,i11,i12,i13,i14,i15) \
    do {                                                                              \
        G((s)[0], (s)[4], (s)[8],  (s)[12], (m)[i0],  (m)[i1]);                       \
        G((s)[1], (s)[5], (s)[9],  (s)[13], (m)[i2],  (m)[i3]);                       \
        G((s)[2], (s)[6], (s)[10], (s)[14], (m)[i4],  (m)[i5]);                       \
        G((s)[3], (s)[7], (s)[11], (s)[15], (m)[i6],  (m)[i7]);                       \
        G((s)[0], (s)[5], (s)[10], (s)[15], (m)[i8],  (m)[i9]);                       \
        G((s)[1], (s)[6], (s)[11], (s)[12], (m)[i10], (m)[i11]);                      \
        G((s)[2], (s)[7], (s)[8],  (s)[13], (m)[i12], (m)[i13]);                      \
        G((s)[3], (s)[4], (s)[9],  (s)[14], (m)[i14], (m)[i15]);                      \
    } while (0)

#define PION_B3_7_ROUNDS(G, s, m)                                                     \
    do {                                                                              \
        PION_B3_ROUND(G, s, m,  0,  1,  2,  3,  4,  5,  6,  7,  8,  9, 10, 11, 12, 13, 14, 15); \
        PION_B3_ROUND(G, s, m,  2,  6,  3, 10,  7,  0,  4, 13,  1, 11, 12,  5,  9, 14, 15,  8); \
        PION_B3_ROUND(G, s, m,  3,  4, 10, 12, 13,  2,  7, 14,  6,  5,  9,  0, 11, 15,  8,  1); \
        PION_B3_ROUND(G, s, m, 10,  7, 12,  9, 14,  3, 13, 15,  4,  0, 11,  2,  5,  8,  1,  6); \
        PION_B3_ROUND(G, s, m, 12, 13,  9, 11, 15, 10, 14,  8,  7,  2,  5,  3,  0,  1,  6,  4); \
        PION_B3_ROUND(G, s, m,  9, 14, 11,  5,  8, 12, 15,  1, 13,  3,  0, 10,  2,  6,  4,  7); \
        PION_B3_ROUND(G, s, m, 11, 15,  5,  0,  1,  9,  8,  6, 14, 10,  2, 12,  3,  4,  7, 13); \
    } while (0)

static void pion_b3_hash4_scalar(
    const uint32_t key[8], const uint8_t *p, int32_t n_groups, uint64_t ctr, uint32_t flags, uint32_t *out_cvs
) {
    for (int32_t g = 0; g < n_groups; g++) {
        const uint8_t *gp = p + (size_t)g * 4096u;
        uint32_t *go = out_cvs + (size_t)g * 32u;
        uint64_t gctr = ctr + (uint64_t)(uint32_t)g * 4u;
        for (uint32_t c = 0; c < 4; c++) {
            uint32_t cv[8];
            for (int i = 0; i < 8; i++) cv[i] = key[i];
            uint64_t t = gctr + (uint64_t)c;
            uint32_t t_lo = (uint32_t)t;
            uint32_t t_hi = (uint32_t)(t >> 32);
            const uint8_t *cp = gp + (size_t)c * 1024u;
            for (uint32_t blk = 0; blk < 16; blk++) {
                uint32_t m[16];
                const uint8_t *bp = cp + (size_t)blk * 64u;
                for (int i = 0; i < 16; i++) m[i] = pion_b3_load_le32(bp + (size_t)i * 4u);
                uint32_t bflags = flags;
                if (blk == 0) bflags |= PION_B3_CHUNK_START;
                if (blk == 15) bflags |= PION_B3_CHUNK_END;
                uint32_t s[16] = {
                    cv[0], cv[1], cv[2], cv[3], cv[4], cv[5], cv[6], cv[7],
                    PION_B3_IV[0], PION_B3_IV[1], PION_B3_IV[2], PION_B3_IV[3],
                    t_lo, t_hi, 64u, bflags,
                };
                PION_B3_7_ROUNDS(PION_B3_SCALAR_G, s, m);
                for (int i = 0; i < 8; i++) cv[i] = s[i] ^ s[i + 8];
            }
            for (int i = 0; i < 8; i++) go[c * 8u + (uint32_t)i] = cv[i];
        }
    }
}

#if defined(PION_B3_NEON)
static inline uint32x4_t pion_b3_neon_rotr16(uint32x4_t x) {
    return vreinterpretq_u32_u16(vrev32q_u16(vreinterpretq_u16_u32(x)));
}
static inline uint32x4_t pion_b3_neon_rotr12(uint32x4_t x) {
    return vsriq_n_u32(vshlq_n_u32(x, 20), x, 12);
}
static inline uint32x4_t pion_b3_neon_rotr8(uint32x4_t x) {
    return vsriq_n_u32(vshlq_n_u32(x, 24), x, 8);
}
static inline uint32x4_t pion_b3_neon_rotr7(uint32x4_t x) {
    return vsriq_n_u32(vshlq_n_u32(x, 25), x, 7);
}

#define PION_B3_NEON_G(a, b, c, d, mx, my)                  \
    do {                                                    \
        (a) = vaddq_u32(vaddq_u32((a), (b)), (mx));         \
        (d) = pion_b3_neon_rotr16(veorq_u32((d), (a)));     \
        (c) = vaddq_u32((c), (d));                          \
        (b) = pion_b3_neon_rotr12(veorq_u32((b), (c)));     \
        (a) = vaddq_u32(vaddq_u32((a), (b)), (my));         \
        (d) = pion_b3_neon_rotr8(veorq_u32((d), (a)));      \
        (c) = vaddq_u32((c), (d));                          \
        (b) = pion_b3_neon_rotr7(veorq_u32((b), (c)));      \
    } while (0)

static inline void pion_b3_neon_transpose4(
    uint32x4_t r0, uint32x4_t r1, uint32x4_t r2, uint32x4_t r3,
    uint32x4_t *o0, uint32x4_t *o1, uint32x4_t *o2, uint32x4_t *o3
) {
    uint32x4x2_t t01 = vtrnq_u32(r0, r1);
    uint32x4x2_t t23 = vtrnq_u32(r2, r3);
    *o0 = vreinterpretq_u32_u64(vtrn1q_u64(vreinterpretq_u64_u32(t01.val[0]), vreinterpretq_u64_u32(t23.val[0])));
    *o1 = vreinterpretq_u32_u64(vtrn1q_u64(vreinterpretq_u64_u32(t01.val[1]), vreinterpretq_u64_u32(t23.val[1])));
    *o2 = vreinterpretq_u32_u64(vtrn2q_u64(vreinterpretq_u64_u32(t01.val[0]), vreinterpretq_u64_u32(t23.val[0])));
    *o3 = vreinterpretq_u32_u64(vtrn2q_u64(vreinterpretq_u64_u32(t01.val[1]), vreinterpretq_u64_u32(t23.val[1])));
}

static void pion_b3_hash4_neon(
    const uint32_t key[8], const uint8_t *p, int32_t n_groups, uint64_t ctr, uint32_t flags, uint32_t *out_cvs
) {
    uint32x4_t blen = vdupq_n_u32(64u);
    uint32x4_t iv0 = vdupq_n_u32(PION_B3_IV[0]);
    uint32x4_t iv1 = vdupq_n_u32(PION_B3_IV[1]);
    uint32x4_t iv2 = vdupq_n_u32(PION_B3_IV[2]);
    uint32x4_t iv3 = vdupq_n_u32(PION_B3_IV[3]);

    for (int32_t gr = 0; gr < n_groups; gr++) {
        const uint8_t *gp = p + (size_t)gr * 4096u;
        uint32_t *go = out_cvs + (size_t)gr * 32u;
        uint64_t gctr = ctr + (uint64_t)(uint32_t)gr * 4u;
        uint32x4_t cv[8];
        for (int i = 0; i < 8; i++) cv[i] = vdupq_n_u32(key[i]);
        uint32_t tlo_a[4], thi_a[4];
        for (int c = 0; c < 4; c++) {
            uint64_t t = gctr + (uint64_t)c;
            tlo_a[c] = (uint32_t)t;
            thi_a[c] = (uint32_t)(t >> 32);
        }
        uint32x4_t t_lo = vld1q_u32(tlo_a);
        uint32x4_t t_hi = vld1q_u32(thi_a);

        for (uint32_t blk = 0; blk < 16; blk++) {
            const uint8_t *b0 = gp + (size_t)blk * 64u;
            const uint8_t *b1 = b0 + 1024u;
            const uint8_t *b2 = b0 + 2048u;
            const uint8_t *b3 = b0 + 3072u;
            uint32x4_t m[16];
            for (int g = 0; g < 16; g += 4) {
                uint32_t tmp[4];
                memcpy(tmp, b0 + (size_t)g * 4u, 16);
                uint32x4_t r0 = vld1q_u32(tmp);
                memcpy(tmp, b1 + (size_t)g * 4u, 16);
                uint32x4_t r1 = vld1q_u32(tmp);
                memcpy(tmp, b2 + (size_t)g * 4u, 16);
                uint32x4_t r2 = vld1q_u32(tmp);
                memcpy(tmp, b3 + (size_t)g * 4u, 16);
                uint32x4_t r3 = vld1q_u32(tmp);
                pion_b3_neon_transpose4(r0, r1, r2, r3, &m[g], &m[g + 1], &m[g + 2], &m[g + 3]);
            }
            uint32_t bf = flags;
            if (blk == 0) bf |= PION_B3_CHUNK_START;
            if (blk == 15) bf |= PION_B3_CHUNK_END;
            uint32x4_t s[16] = {
                cv[0], cv[1], cv[2], cv[3], cv[4], cv[5], cv[6], cv[7],
                iv0, iv1, iv2, iv3, t_lo, t_hi, blen, vdupq_n_u32(bf),
            };
            PION_B3_7_ROUNDS(PION_B3_NEON_G, s, m);
            for (int i = 0; i < 8; i++) cv[i] = veorq_u32(s[i], s[i + 8]);
        }
        uint32x4_t o0, o1, o2, o3;
        pion_b3_neon_transpose4(cv[0], cv[1], cv[2], cv[3], &o0, &o1, &o2, &o3);
        vst1q_u32(go + 0, o0);
        vst1q_u32(go + 8, o1);
        vst1q_u32(go + 16, o2);
        vst1q_u32(go + 24, o3);
        pion_b3_neon_transpose4(cv[4], cv[5], cv[6], cv[7], &o0, &o1, &o2, &o3);
        vst1q_u32(go + 4, o0);
        vst1q_u32(go + 12, o1);
        vst1q_u32(go + 20, o2);
        vst1q_u32(go + 28, o3);
    }
}
#endif

#if defined(PION_B3_SSE2)
static inline __m128i pion_b3_sse2_rotr(__m128i x, int n) {
    return _mm_or_si128(_mm_srli_epi32(x, n), _mm_slli_epi32(x, 32 - n));
}

#define PION_B3_SSE2_G(a, b, c, d, mx, my)                           \
    do {                                                             \
        (a) = _mm_add_epi32(_mm_add_epi32((a), (b)), (mx));          \
        (d) = pion_b3_sse2_rotr(_mm_xor_si128((d), (a)), 16);        \
        (c) = _mm_add_epi32((c), (d));                               \
        (b) = pion_b3_sse2_rotr(_mm_xor_si128((b), (c)), 12);        \
        (a) = _mm_add_epi32(_mm_add_epi32((a), (b)), (my));          \
        (d) = pion_b3_sse2_rotr(_mm_xor_si128((d), (a)), 8);         \
        (c) = _mm_add_epi32((c), (d));                               \
        (b) = pion_b3_sse2_rotr(_mm_xor_si128((b), (c)), 7);         \
    } while (0)

static inline void pion_b3_sse_transpose4(
    __m128i r0, __m128i r1, __m128i r2, __m128i r3,
    __m128i *o0, __m128i *o1, __m128i *o2, __m128i *o3
) {
    __m128i t0 = _mm_unpacklo_epi32(r0, r1);
    __m128i t1 = _mm_unpackhi_epi32(r0, r1);
    __m128i t2 = _mm_unpacklo_epi32(r2, r3);
    __m128i t3 = _mm_unpackhi_epi32(r2, r3);
    *o0 = _mm_unpacklo_epi64(t0, t2);
    *o1 = _mm_unpackhi_epi64(t0, t2);
    *o2 = _mm_unpacklo_epi64(t1, t3);
    *o3 = _mm_unpackhi_epi64(t1, t3);
}

static void pion_b3_hash4_sse2(
    const uint32_t key[8], const uint8_t *p, int32_t n_groups, uint64_t ctr, uint32_t flags, uint32_t *out_cvs
) {
    __m128i blen = _mm_set1_epi32(64);
    __m128i iv0 = _mm_set1_epi32((int)PION_B3_IV[0]);
    __m128i iv1 = _mm_set1_epi32((int)PION_B3_IV[1]);
    __m128i iv2 = _mm_set1_epi32((int)PION_B3_IV[2]);
    __m128i iv3 = _mm_set1_epi32((int)PION_B3_IV[3]);

    for (int32_t gr = 0; gr < n_groups; gr++) {
        const uint8_t *gp = p + (size_t)gr * 4096u;
        uint32_t *go = out_cvs + (size_t)gr * 32u;
        uint64_t gctr = ctr + (uint64_t)(uint32_t)gr * 4u;
        __m128i cv[8];
        for (int i = 0; i < 8; i++) cv[i] = _mm_set1_epi32((int)key[i]);
        uint64_t t0 = gctr, t1 = gctr + 1u, t2 = gctr + 2u, t3 = gctr + 3u;
        __m128i t_lo = _mm_set_epi32((int)(uint32_t)t3, (int)(uint32_t)t2, (int)(uint32_t)t1, (int)(uint32_t)t0);
        __m128i t_hi = _mm_set_epi32((int)(uint32_t)(t3 >> 32), (int)(uint32_t)(t2 >> 32),
                                     (int)(uint32_t)(t1 >> 32), (int)(uint32_t)(t0 >> 32));

        for (uint32_t blk = 0; blk < 16; blk++) {
            const uint8_t *b0 = gp + (size_t)blk * 64u;
            const uint8_t *b1 = b0 + 1024u;
            const uint8_t *b2 = b0 + 2048u;
            const uint8_t *b3 = b0 + 3072u;
            __m128i m[16];
            for (int g = 0; g < 16; g += 4) {
                __m128i r0 = _mm_loadu_si128((const __m128i *)(b0 + (size_t)g * 4u));
                __m128i r1 = _mm_loadu_si128((const __m128i *)(b1 + (size_t)g * 4u));
                __m128i r2 = _mm_loadu_si128((const __m128i *)(b2 + (size_t)g * 4u));
                __m128i r3 = _mm_loadu_si128((const __m128i *)(b3 + (size_t)g * 4u));
                pion_b3_sse_transpose4(r0, r1, r2, r3, &m[g], &m[g + 1], &m[g + 2], &m[g + 3]);
            }
            uint32_t bf = flags;
            if (blk == 0) bf |= PION_B3_CHUNK_START;
            if (blk == 15) bf |= PION_B3_CHUNK_END;
            __m128i s[16] = {
                cv[0], cv[1], cv[2], cv[3], cv[4], cv[5], cv[6], cv[7],
                iv0, iv1, iv2, iv3, t_lo, t_hi, blen, _mm_set1_epi32((int)bf),
            };
            PION_B3_7_ROUNDS(PION_B3_SSE2_G, s, m);
            for (int i = 0; i < 8; i++) cv[i] = _mm_xor_si128(s[i], s[i + 8]);
        }
        __m128i o0, o1, o2, o3;
        pion_b3_sse_transpose4(cv[0], cv[1], cv[2], cv[3], &o0, &o1, &o2, &o3);
        _mm_storeu_si128((__m128i *)(go + 0), o0);
        _mm_storeu_si128((__m128i *)(go + 8), o1);
        _mm_storeu_si128((__m128i *)(go + 16), o2);
        _mm_storeu_si128((__m128i *)(go + 24), o3);
        pion_b3_sse_transpose4(cv[4], cv[5], cv[6], cv[7], &o0, &o1, &o2, &o3);
        _mm_storeu_si128((__m128i *)(go + 4), o0);
        _mm_storeu_si128((__m128i *)(go + 12), o1);
        _mm_storeu_si128((__m128i *)(go + 20), o2);
        _mm_storeu_si128((__m128i *)(go + 28), o3);
    }
}
#endif

#if defined(PION_B3_DISPATCH)
#define PION_B3_SHUF_G(a, b, c, d, mx, my, rot16, rot8)              \
    do {                                                             \
        (a) = _mm_add_epi32(_mm_add_epi32((a), (b)), (mx));          \
        (d) = _mm_shuffle_epi8(_mm_xor_si128((d), (a)), (rot16));    \
        (c) = _mm_add_epi32((c), (d));                               \
        (b) = pion_b3_sse2_rotr(_mm_xor_si128((b), (c)), 12);        \
        (a) = _mm_add_epi32(_mm_add_epi32((a), (b)), (my));          \
        (d) = _mm_shuffle_epi8(_mm_xor_si128((d), (a)), (rot8));     \
        (c) = _mm_add_epi32((c), (d));                               \
        (b) = pion_b3_sse2_rotr(_mm_xor_si128((b), (c)), 7);         \
    } while (0)

#define PION_B3_SHUF_ROUND(s, m, r16, r8, i0,i1,i2,i3,i4,i5,i6,i7,i8,i9,i10,i11,i12,i13,i14,i15) \
    do {                                                                                          \
        PION_B3_SHUF_G((s)[0], (s)[4], (s)[8],  (s)[12], (m)[i0],  (m)[i1],  r16, r8);            \
        PION_B3_SHUF_G((s)[1], (s)[5], (s)[9],  (s)[13], (m)[i2],  (m)[i3],  r16, r8);            \
        PION_B3_SHUF_G((s)[2], (s)[6], (s)[10], (s)[14], (m)[i4],  (m)[i5],  r16, r8);            \
        PION_B3_SHUF_G((s)[3], (s)[7], (s)[11], (s)[15], (m)[i6],  (m)[i7],  r16, r8);            \
        PION_B3_SHUF_G((s)[0], (s)[5], (s)[10], (s)[15], (m)[i8],  (m)[i9],  r16, r8);            \
        PION_B3_SHUF_G((s)[1], (s)[6], (s)[11], (s)[12], (m)[i10], (m)[i11], r16, r8);            \
        PION_B3_SHUF_G((s)[2], (s)[7], (s)[8],  (s)[13], (m)[i12], (m)[i13], r16, r8);            \
        PION_B3_SHUF_G((s)[3], (s)[4], (s)[9],  (s)[14], (m)[i14], (m)[i15], r16, r8);            \
    } while (0)

#define PION_B3_SHUF_BODY()                                                                     \
    const __m128i r16 = _mm_set_epi8(13,12,15,14, 9,8,11,10, 5,4,7,6, 1,0,3,2);                 \
    const __m128i r8  = _mm_set_epi8(12,15,14,13, 8,11,10,9, 4,7,6,5, 0,3,2,1);                 \
    __m128i blen = _mm_set1_epi32(64);                                                          \
    __m128i iv0 = _mm_set1_epi32((int)PION_B3_IV[0]);                                           \
    __m128i iv1 = _mm_set1_epi32((int)PION_B3_IV[1]);                                           \
    __m128i iv2 = _mm_set1_epi32((int)PION_B3_IV[2]);                                           \
    __m128i iv3 = _mm_set1_epi32((int)PION_B3_IV[3]);                                           \
    for (int32_t gr = 0; gr < n_groups; gr++) {                                                 \
        const uint8_t *gp = p + (size_t)gr * 4096u;                                             \
        uint32_t *go = out_cvs + (size_t)gr * 32u;                                              \
        uint64_t gctr = ctr + (uint64_t)(uint32_t)gr * 4u;                                      \
        __m128i cv[8];                                                                          \
        for (int i = 0; i < 8; i++) cv[i] = _mm_set1_epi32((int)key[i]);                        \
        uint64_t t0 = gctr, t1 = gctr + 1u, t2 = gctr + 2u, t3 = gctr + 3u;                     \
        __m128i t_lo = _mm_set_epi32((int)(uint32_t)t3, (int)(uint32_t)t2,                      \
                                     (int)(uint32_t)t1, (int)(uint32_t)t0);                     \
        __m128i t_hi = _mm_set_epi32((int)(uint32_t)(t3 >> 32), (int)(uint32_t)(t2 >> 32),      \
                                     (int)(uint32_t)(t1 >> 32), (int)(uint32_t)(t0 >> 32));     \
        for (uint32_t blk = 0; blk < 16; blk++) {                                               \
            const uint8_t *b0 = gp + (size_t)blk * 64u;                                         \
            const uint8_t *b1 = b0 + 1024u;                                                     \
            const uint8_t *b2 = b0 + 2048u;                                                     \
            const uint8_t *b3 = b0 + 3072u;                                                     \
            __m128i m[16];                                                                      \
            for (int g = 0; g < 16; g += 4) {                                                   \
                __m128i rr0 = _mm_loadu_si128((const __m128i *)(b0 + (size_t)g * 4u));          \
                __m128i rr1 = _mm_loadu_si128((const __m128i *)(b1 + (size_t)g * 4u));          \
                __m128i rr2 = _mm_loadu_si128((const __m128i *)(b2 + (size_t)g * 4u));          \
                __m128i rr3 = _mm_loadu_si128((const __m128i *)(b3 + (size_t)g * 4u));          \
                pion_b3_sse_transpose4(rr0, rr1, rr2, rr3, &m[g], &m[g + 1], &m[g + 2], &m[g + 3]); \
            }                                                                                   \
            uint32_t bf = flags;                                                                \
            if (blk == 0) bf |= PION_B3_CHUNK_START;                                            \
            if (blk == 15) bf |= PION_B3_CHUNK_END;                                             \
            __m128i s[16] = {                                                                   \
                cv[0], cv[1], cv[2], cv[3], cv[4], cv[5], cv[6], cv[7],                         \
                iv0, iv1, iv2, iv3, t_lo, t_hi, blen, _mm_set1_epi32((int)bf),                  \
            };                                                                                  \
            PION_B3_SHUF_ROUND(s, m, r16, r8,  0,  1,  2,  3,  4,  5,  6,  7,  8,  9, 10, 11, 12, 13, 14, 15); \
            PION_B3_SHUF_ROUND(s, m, r16, r8,  2,  6,  3, 10,  7,  0,  4, 13,  1, 11, 12,  5,  9, 14, 15,  8); \
            PION_B3_SHUF_ROUND(s, m, r16, r8,  3,  4, 10, 12, 13,  2,  7, 14,  6,  5,  9,  0, 11, 15,  8,  1); \
            PION_B3_SHUF_ROUND(s, m, r16, r8, 10,  7, 12,  9, 14,  3, 13, 15,  4,  0, 11,  2,  5,  8,  1,  6); \
            PION_B3_SHUF_ROUND(s, m, r16, r8, 12, 13,  9, 11, 15, 10, 14,  8,  7,  2,  5,  3,  0,  1,  6,  4); \
            PION_B3_SHUF_ROUND(s, m, r16, r8,  9, 14, 11,  5,  8, 12, 15,  1, 13,  3,  0, 10,  2,  6,  4,  7); \
            PION_B3_SHUF_ROUND(s, m, r16, r8, 11, 15,  5,  0,  1,  9,  8,  6, 14, 10,  2, 12,  3,  4,  7, 13); \
            for (int i = 0; i < 8; i++) cv[i] = _mm_xor_si128(s[i], s[i + 8]);                  \
        }                                                                                       \
        __m128i o0, o1, o2, o3;                                                                 \
        pion_b3_sse_transpose4(cv[0], cv[1], cv[2], cv[3], &o0, &o1, &o2, &o3);                  \
        _mm_storeu_si128((__m128i *)(go + 0), o0);                                              \
        _mm_storeu_si128((__m128i *)(go + 8), o1);                                              \
        _mm_storeu_si128((__m128i *)(go + 16), o2);                                             \
        _mm_storeu_si128((__m128i *)(go + 24), o3);                                             \
        pion_b3_sse_transpose4(cv[4], cv[5], cv[6], cv[7], &o0, &o1, &o2, &o3);                  \
        _mm_storeu_si128((__m128i *)(go + 4), o0);                                              \
        _mm_storeu_si128((__m128i *)(go + 12), o1);                                             \
        _mm_storeu_si128((__m128i *)(go + 20), o2);                                             \
        _mm_storeu_si128((__m128i *)(go + 28), o3);                                             \
    }

__attribute__((target("ssse3")))
static PION_B3_NOINLINE void pion_b3_hash4_ssse3(
    const uint32_t key[8], const uint8_t *p, int32_t n_groups, uint64_t ctr, uint32_t flags, uint32_t *out_cvs
) {
    PION_B3_SHUF_BODY()
}

__attribute__((target("avx2")))
static PION_B3_NOINLINE void pion_b3_hash4_avx2(
    const uint32_t key[8], const uint8_t *p, int32_t n_groups, uint64_t ctr, uint32_t flags, uint32_t *out_cvs
) {
    PION_B3_SHUF_BODY()
}
#endif

static void pion_b3_dispatch(
    const uint32_t key_copy[8], const uint8_t *dp, int32_t n_groups, uint64_t ctr, uint32_t flags, uint32_t *op
) {
    int32_t lvl = pion_b3_level();
#if defined(PION_B3_DISPATCH)
    if (lvl >= 3) {
        pion_b3_hash4_avx2(key_copy, dp, n_groups, ctr, flags, op);
        return;
    }
    if (lvl >= 2) {
        pion_b3_hash4_ssse3(key_copy, dp, n_groups, ctr, flags, op);
        return;
    }
    if (lvl >= 1) {
        pion_b3_hash4_sse2(key_copy, dp, n_groups, ctr, flags, op);
        return;
    }
#elif defined(PION_B3_NEON)
    if (lvl >= 1) {
        pion_b3_hash4_neon(key_copy, dp, n_groups, ctr, flags, op);
        return;
    }
#elif defined(PION_B3_SSE2)
    if (lvl >= 1) {
        pion_b3_hash4_sse2(key_copy, dp, n_groups, ctr, flags, op);
        return;
    }
#else
    (void)lvl;
#endif
    pion_b3_hash4_scalar(key_copy, dp, n_groups, ctr, flags, op);
}

void pion_simd_blake3_hash4_chunks(
    void *key, void *data, int32_t off, uint64_t ctr, uint32_t flags, void *out_cvs
) {
    if (__builtin_expect(!key, 0)) pion_panic_oob(8, 0);
    const PionArray *ka = (const PionArray *)key;
    if (__builtin_expect(ka->len < 8 || !ka->data, 0)) pion_panic_oob(8, ka->len);
    if (__builtin_expect(!out_cvs, 0)) pion_panic_oob(32, 0);
    PionArray *oa = (PionArray *)out_cvs;
    if (__builtin_expect(oa->len < 32 || !oa->data, 0)) pion_panic_oob(32, oa->len);
    if (__builtin_expect(!data, 0)) pion_panic_oob((int64_t)off, 0);
    const PionBytes *db = (const PionBytes *)data;
    if (__builtin_expect(off < 0 || db->len < 4096 || (int64_t)off > db->len - 4096 || !db->data, 0)) {
        pion_panic_oob((int64_t)off, db->len);
    }

    const uint32_t *kp = (const uint32_t *)ka->data;
    uint32_t key_copy[8];
    for (int i = 0; i < 8; i++) key_copy[i] = kp[i];
    pion_b3_dispatch(key_copy, db->data + off, 1, ctr, flags, (uint32_t *)oa->data);
}

void pion_simd_blake3_hash4_chunks_batch(
    void *key, void *data, int32_t off, int32_t n_groups, uint64_t ctr, uint32_t flags, void *out_cvs
) {
    if (__builtin_expect(n_groups < 0, 0)) pion_panic_oob((int64_t)n_groups, 0);
    int64_t need_cvs = (int64_t)n_groups * 32;
    int64_t need_bytes = (int64_t)n_groups * 4096;
    if (__builtin_expect(!key, 0)) pion_panic_oob(8, 0);
    const PionArray *ka = (const PionArray *)key;
    if (__builtin_expect(ka->len < 8 || !ka->data, 0)) pion_panic_oob(8, ka->len);
    if (__builtin_expect(!out_cvs, 0)) pion_panic_oob(need_cvs, 0);
    PionArray *oa = (PionArray *)out_cvs;
    if (__builtin_expect(oa->len < need_cvs || (need_cvs > 0 && !oa->data), 0)) pion_panic_oob(need_cvs, oa->len);
    if (__builtin_expect(!data, 0)) pion_panic_oob((int64_t)off, 0);
    const PionBytes *db = (const PionBytes *)data;
    if (__builtin_expect(off < 0 || db->len < need_bytes || (int64_t)off > db->len - need_bytes || (need_bytes > 0 && !db->data), 0)) {
        pion_panic_oob((int64_t)off, db->len);
    }
    if (__builtin_expect(n_groups == 0, 0)) return;

    const uint32_t *kp = (const uint32_t *)ka->data;
    uint32_t key_copy[8];
    for (int i = 0; i < 8; i++) key_copy[i] = kp[i];
    pion_b3_dispatch(key_copy, db->data + off, n_groups, ctr, flags, (uint32_t *)oa->data);
}
