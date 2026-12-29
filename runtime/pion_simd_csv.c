/*
 * On-demand Native SIMD 64-byte CSV structural bitmask generator
 * (`pion_simd_csv.o` member inside `libpionrt_simd.a`).
 *
 * Separate archive member so callers that do not reference
 * `simd_csv_masks_bytes` link +0 B of this code.
 */
#include "pion_rt.h"

#include <stdint.h>

#if defined(__aarch64__) || defined(_M_ARM64)
#include <arm_neon.h>
#define PION_CSV_NEON 1
#elif defined(__x86_64__) || defined(_M_X64)
#include <emmintrin.h>
#define PION_CSV_SSE2 1
#if (defined(__GNUC__) || defined(__clang__)) && !(defined(_WIN32) && !defined(__clang__))
#include <immintrin.h>
#define PION_CSV_DISPATCH 1
#endif
#endif

#if defined(__GNUC__) || defined(__clang__)
#define PION_CSV_COLD __attribute__((cold, noinline))
#define PION_CSV_NOINLINE __attribute__((noinline))
#else
#define PION_CSV_COLD
#define PION_CSV_NOINLINE
#endif

/*
 * Dispatch level: -1 = detect on first call, 0 = scalar, 1 = NEON / SSE2,
 * 2 = AVX2 (x86_64, 2x32B).
 */
int32_t pion_simd_csv_level = -1;

#if defined(PION_CSV_DISPATCH)
PION_CSV_COLD static int32_t pion_csv_probe_level(void) {
    uint32_t eax = 0, ebx = 0, ecx = 0, edx = 0;
    __asm__ __volatile__("cpuid" : "=a"(eax), "=b"(ebx), "=c"(ecx), "=d"(edx) : "a"(0), "c"(0));
    if (eax < 7u) return 1;
    __asm__ __volatile__("cpuid" : "=a"(eax), "=b"(ebx), "=c"(ecx), "=d"(edx) : "a"(1), "c"(0));
    if ((ecx & ((1u << 27) | (1u << 28))) != ((1u << 27) | (1u << 28))) return 1;
    uint32_t xcr0_lo = 0, xcr0_hi = 0;
    __asm__ __volatile__(".byte 0x0f, 0x01, 0xd0" : "=a"(xcr0_lo), "=d"(xcr0_hi) : "c"(0));
    (void)xcr0_hi;
    if ((xcr0_lo & 0x6u) != 0x6u) return 1;
    __asm__ __volatile__("cpuid" : "=a"(eax), "=b"(ebx), "=c"(ecx), "=d"(edx) : "a"(7), "c"(0));
    return (ebx & (1u << 5)) != 0u ? 2 : 1;
}

static inline int32_t pion_csv_level(void) {
    int32_t v = __atomic_load_n(&pion_simd_csv_level, __ATOMIC_RELAXED);
    if (__builtin_expect(v < 0, 0)) {
        v = pion_csv_probe_level();
        __atomic_store_n(&pion_simd_csv_level, v, __ATOMIC_RELAXED);
    }
    return v;
}
#elif defined(PION_CSV_NEON) || defined(PION_CSV_SSE2)
static inline int32_t pion_csv_level(void) {
    int32_t v = pion_simd_csv_level;
    return v < 0 ? 1 : (v > 1 ? 1 : v);
}
#else
static inline int32_t pion_csv_level(void) {
    return 0;
}
#endif

static void pion_csv_scalar(
    const uint8_t *p, int64_t blocks, uint8_t delim, uint8_t quote,
    uint64_t *od, uint64_t *oq, uint64_t *ol, uint64_t *oc
) {
    for (int64_t b = 0; b < blocks; b++) {
        const uint8_t *bp = p + b * 64;
        uint64_t md = 0, mq = 0, ml = 0, mc = 0;
        for (int k = 0; k < 64; k++) {
            uint8_t ch = bp[k];
            uint64_t bit = 1ull << k;
            if (ch == delim) md |= bit;
            if (ch == quote) mq |= bit;
            if (ch == 10u)   ml |= bit;
            if (ch == 13u)   mc |= bit;
        }
        od[b] = md;
        oq[b] = mq;
        ol[b] = ml;
        oc[b] = mc;
    }
}

#if defined(PION_CSV_NEON)
static inline uint64_t pion_csv_neon_movemask64(
    uint8x16_t c0, uint8x16_t c1, uint8x16_t c2, uint8x16_t c3, uint8x16_t bit_mask
) {
    uint8x16_t t0 = vpaddq_u8(vandq_u8(c0, bit_mask), vandq_u8(c1, bit_mask));
    uint8x16_t t1 = vpaddq_u8(vandq_u8(c2, bit_mask), vandq_u8(c3, bit_mask));
    uint8x16_t t2 = vpaddq_u8(t0, t1);
    uint8x16_t t3 = vpaddq_u8(t2, t2);
    return vgetq_lane_u64(vreinterpretq_u64_u8(t3), 0);
}

static void pion_csv_neon(
    const uint8_t *p, int64_t blocks, uint8_t delim, uint8_t quote,
    uint64_t *od, uint64_t *oq, uint64_t *ol, uint64_t *oc
) {
    static const uint8_t kbits[16] = {
        0x01, 0x02, 0x04, 0x08, 0x10, 0x20, 0x40, 0x80,
        0x01, 0x02, 0x04, 0x08, 0x10, 0x20, 0x40, 0x80,
    };
    uint8x16_t bit_mask = vld1q_u8(kbits);
    uint8x16_t vd = vdupq_n_u8(delim);
    uint8x16_t vq = vdupq_n_u8(quote);
    uint8x16_t vl = vdupq_n_u8(10u);
    uint8x16_t vc = vdupq_n_u8(13u);
    for (int64_t b = 0; b < blocks; b++) {
        const uint8_t *bp = p + b * 64;
        uint8x16_t x0 = vld1q_u8(bp);
        uint8x16_t x1 = vld1q_u8(bp + 16);
        uint8x16_t x2 = vld1q_u8(bp + 32);
        uint8x16_t x3 = vld1q_u8(bp + 48);
        od[b] = pion_csv_neon_movemask64(vceqq_u8(x0, vd), vceqq_u8(x1, vd),
                                         vceqq_u8(x2, vd), vceqq_u8(x3, vd), bit_mask);
        oq[b] = pion_csv_neon_movemask64(vceqq_u8(x0, vq), vceqq_u8(x1, vq),
                                         vceqq_u8(x2, vq), vceqq_u8(x3, vq), bit_mask);
        ol[b] = pion_csv_neon_movemask64(vceqq_u8(x0, vl), vceqq_u8(x1, vl),
                                         vceqq_u8(x2, vl), vceqq_u8(x3, vl), bit_mask);
        oc[b] = pion_csv_neon_movemask64(vceqq_u8(x0, vc), vceqq_u8(x1, vc),
                                         vceqq_u8(x2, vc), vceqq_u8(x3, vc), bit_mask);
    }
}
#endif

#if defined(PION_CSV_SSE2)
static inline uint64_t pion_csv_sse2_mask64(__m128i x0, __m128i x1, __m128i x2, __m128i x3, __m128i v) {
    uint64_t m0 = (uint64_t)(uint32_t)_mm_movemask_epi8(_mm_cmpeq_epi8(x0, v));
    uint64_t m1 = (uint64_t)(uint32_t)_mm_movemask_epi8(_mm_cmpeq_epi8(x1, v));
    uint64_t m2 = (uint64_t)(uint32_t)_mm_movemask_epi8(_mm_cmpeq_epi8(x2, v));
    uint64_t m3 = (uint64_t)(uint32_t)_mm_movemask_epi8(_mm_cmpeq_epi8(x3, v));
    return m0 | (m1 << 16) | (m2 << 32) | (m3 << 48);
}

static void pion_csv_sse2(
    const uint8_t *p, int64_t blocks, uint8_t delim, uint8_t quote,
    uint64_t *od, uint64_t *oq, uint64_t *ol, uint64_t *oc
) {
    __m128i vd = _mm_set1_epi8((char)delim);
    __m128i vq = _mm_set1_epi8((char)quote);
    __m128i vl = _mm_set1_epi8(10);
    __m128i vc = _mm_set1_epi8(13);
    for (int64_t b = 0; b < blocks; b++) {
        const uint8_t *bp = p + b * 64;
        __m128i x0 = _mm_loadu_si128((const __m128i *)bp);
        __m128i x1 = _mm_loadu_si128((const __m128i *)(bp + 16));
        __m128i x2 = _mm_loadu_si128((const __m128i *)(bp + 32));
        __m128i x3 = _mm_loadu_si128((const __m128i *)(bp + 48));
        od[b] = pion_csv_sse2_mask64(x0, x1, x2, x3, vd);
        oq[b] = pion_csv_sse2_mask64(x0, x1, x2, x3, vq);
        ol[b] = pion_csv_sse2_mask64(x0, x1, x2, x3, vl);
        oc[b] = pion_csv_sse2_mask64(x0, x1, x2, x3, vc);
    }
}
#endif

#if defined(PION_CSV_DISPATCH)
__attribute__((target("avx2")))
static PION_CSV_NOINLINE void pion_csv_masks_avx2(
    const uint8_t *p, int64_t blocks, uint8_t delim, uint8_t quote,
    uint64_t *od, uint64_t *oq, uint64_t *ol, uint64_t *oc
) {
    __m256i vd = _mm256_set1_epi8((char)delim);
    __m256i vq = _mm256_set1_epi8((char)quote);
    __m256i vl = _mm256_set1_epi8(10);
    __m256i vc = _mm256_set1_epi8(13);
    for (int64_t b = 0; b < blocks; b++) {
        const uint8_t *bp = p + b * 64;
        __m256i x0 = _mm256_loadu_si256((const __m256i *)bp);
        __m256i x1 = _mm256_loadu_si256((const __m256i *)(bp + 32));
        od[b] = (uint64_t)(uint32_t)_mm256_movemask_epi8(_mm256_cmpeq_epi8(x0, vd)) |
                ((uint64_t)(uint32_t)_mm256_movemask_epi8(_mm256_cmpeq_epi8(x1, vd)) << 32);
        oq[b] = (uint64_t)(uint32_t)_mm256_movemask_epi8(_mm256_cmpeq_epi8(x0, vq)) |
                ((uint64_t)(uint32_t)_mm256_movemask_epi8(_mm256_cmpeq_epi8(x1, vq)) << 32);
        ol[b] = (uint64_t)(uint32_t)_mm256_movemask_epi8(_mm256_cmpeq_epi8(x0, vl)) |
                ((uint64_t)(uint32_t)_mm256_movemask_epi8(_mm256_cmpeq_epi8(x1, vl)) << 32);
        oc[b] = (uint64_t)(uint32_t)_mm256_movemask_epi8(_mm256_cmpeq_epi8(x0, vc)) |
                ((uint64_t)(uint32_t)_mm256_movemask_epi8(_mm256_cmpeq_epi8(x1, vc)) << 32);
    }
}
#endif

int32_t pion_simd_csv_masks_bytes(
    void *data, int32_t start, int32_t end, int32_t delim, int32_t quote,
    void *out_delim, void *out_quote, void *out_lf, void *out_cr
) {
    if (__builtin_expect(!data, 0)) pion_panic_oob((int64_t)start, 0);
    const PionBytes *db = (const PionBytes *)data;
    if (__builtin_expect(start < 0 || (int64_t)start > db->len, 0)) pion_panic_oob((int64_t)start, db->len);
    if (__builtin_expect(end < start || (int64_t)end > db->len, 0)) pion_panic_oob((int64_t)end, db->len);
    if (__builtin_expect(!out_delim || !out_quote || !out_lf || !out_cr, 0)) pion_panic_oob(0, 0);

    PionArray *ad = (PionArray *)out_delim;
    PionArray *aq = (PionArray *)out_quote;
    PionArray *al = (PionArray *)out_lf;
    PionArray *ac = (PionArray *)out_cr;
    int64_t blocks = (int64_t)(end - start) / 64;
    if (ad->len < blocks) blocks = ad->len;
    if (aq->len < blocks) blocks = aq->len;
    if (al->len < blocks) blocks = al->len;
    if (ac->len < blocks) blocks = ac->len;
    if (blocks <= 0) return 0;
    if (__builtin_expect(!ad->data || !aq->data || !al->data || !ac->data, 0)) pion_panic_oob(0, 0);

    const uint8_t *p = db->data + start;
    uint8_t d = (uint8_t)(delim & 255);
    uint8_t q = (uint8_t)(quote & 255);
    uint64_t *od = (uint64_t *)ad->data;
    uint64_t *oq = (uint64_t *)aq->data;
    uint64_t *ol = (uint64_t *)al->data;
    uint64_t *oc = (uint64_t *)ac->data;
    int32_t lvl = pion_csv_level();
#if defined(PION_CSV_DISPATCH)
    if (lvl >= 2) {
        pion_csv_masks_avx2(p, blocks, d, q, od, oq, ol, oc);
        return (int32_t)blocks;
    }
    if (lvl >= 1) {
        pion_csv_sse2(p, blocks, d, q, od, oq, ol, oc);
        return (int32_t)blocks;
    }
#elif defined(PION_CSV_NEON)
    if (lvl >= 1) {
        pion_csv_neon(p, blocks, d, q, od, oq, ol, oc);
        return (int32_t)blocks;
    }
#elif defined(PION_CSV_SSE2)
    if (lvl >= 1) {
        pion_csv_sse2(p, blocks, d, q, od, oq, ol, oc);
        return (int32_t)blocks;
    }
#else
    (void)lvl;
#endif
    pion_csv_scalar(p, blocks, d, q, od, oq, ol, oc);
    return (int32_t)blocks;
}
