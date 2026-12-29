/*
 * On-demand Native SIMD Slim Teddy 1-byte / 2-byte prefilter runtime
 * (`pion_simd_teddy.o` member inside `libpionrt_simd.a`).
 *
 * Separate archive member so callers that do not reference
 * `simd_teddy_find1_bytes` or `simd_teddy_find2_bytes` link +0 B of this code.
 */
#include "pion_rt.h"

#include <stdint.h>

#if defined(__aarch64__) || defined(_M_ARM64)
#include <arm_neon.h>
#define PION_TD_NEON 1
#elif defined(__x86_64__) || defined(_M_X64)
#if (defined(__GNUC__) || defined(__clang__)) && !(defined(_WIN32) && !defined(__clang__))
#include <immintrin.h>
#include <tmmintrin.h>
#define PION_TD_DISPATCH 1
#endif
#endif

#if defined(__GNUC__) || defined(__clang__)
#define PION_TD_COLD __attribute__((cold, noinline))
#define PION_TD_NOINLINE __attribute__((noinline))
#else
#define PION_TD_COLD
#define PION_TD_NOINLINE
#endif

#if defined(_MSC_VER) && !defined(__clang__)
#include <intrin.h>
static inline uint32_t pion_td_ctz32(uint32_t x) {
    unsigned long r;
    _BitScanForward(&r, x);
    return (uint32_t)r;
}
static inline uint32_t pion_td_ctz64(uint64_t x) {
    unsigned long r;
    _BitScanForward64(&r, x);
    return (uint32_t)r;
}
#else
#define pion_td_ctz32(x) ((uint32_t)__builtin_ctz(x))
#define pion_td_ctz64(x) ((uint32_t)__builtin_ctzll(x))
#endif

/*
 * Dispatch level: -1 = detect on first call, 0 = scalar, 1 = NEON (ARM64) /
 * scalar (baseline x86_64 SSE2 lacks pshufb), 2 = SSSE3, 3 = AVX2.
 */
int32_t pion_simd_teddy_level = -1;

#if defined(PION_TD_DISPATCH)
PION_TD_COLD static int32_t pion_td_probe_level(void) {
    uint32_t eax = 0, ebx = 0, ecx = 0, edx = 0;
    __asm__ __volatile__("cpuid" : "=a"(eax), "=b"(ebx), "=c"(ecx), "=d"(edx) : "a"(0), "c"(0));
    uint32_t max_leaf = eax;
    if (max_leaf < 1u) return 1;
    __asm__ __volatile__("cpuid" : "=a"(eax), "=b"(ebx), "=c"(ecx), "=d"(edx) : "a"(1), "c"(0));
    int has_ssse3 = (ecx & (1u << 9)) != 0u;
    if (max_leaf >= 7u && (ecx & ((1u << 27) | (1u << 28))) == ((1u << 27) | (1u << 28))) {
        uint32_t xcr0_lo = 0, xcr0_hi = 0;
        __asm__ __volatile__(".byte 0x0f, 0x01, 0xd0" : "=a"(xcr0_lo), "=d"(xcr0_hi) : "c"(0));
        (void)xcr0_hi;
        if ((xcr0_lo & 0x6u) == 0x6u) {
            __asm__ __volatile__("cpuid" : "=a"(eax), "=b"(ebx), "=c"(ecx), "=d"(edx) : "a"(7), "c"(0));
            if ((ebx & (1u << 5)) != 0u) return 3;
        }
    }
    return has_ssse3 ? 2 : 1;
}

static inline int32_t pion_td_level(void) {
    int32_t v = __atomic_load_n(&pion_simd_teddy_level, __ATOMIC_RELAXED);
    if (__builtin_expect(v < 0, 0)) {
        v = pion_td_probe_level();
        __atomic_store_n(&pion_simd_teddy_level, v, __ATOMIC_RELAXED);
    }
    return v;
}
#elif defined(PION_TD_NEON)
static inline int32_t pion_td_level(void) {
    int32_t v = pion_simd_teddy_level;
    return v < 0 ? 1 : (v > 1 ? 1 : v);
}
#else
static inline int32_t pion_td_level(void) {
    return 0;
}
#endif

static int32_t pion_td_find1_scalar(const uint8_t *p, int64_t n, const uint8_t *lo, const uint8_t *hi) {
    for (int64_t i = 0; i < n; i++) {
        uint8_t b = p[i];
        if ((lo[b & 15u] & hi[b >> 4]) != 0u) return (int32_t)i;
    }
    return -1;
}

static int32_t pion_td_find2_scalar(
    const uint8_t *p, int64_t n,
    const uint8_t *lo0, const uint8_t *hi0, const uint8_t *lo1, const uint8_t *hi1
) {
    for (int64_t i = 0; i + 1 < n; i++) {
        uint8_t b0 = p[i];
        uint8_t b1 = p[i + 1];
        if ((lo0[b0 & 15u] & hi0[b0 >> 4] & lo1[b1 & 15u] & hi1[b1 >> 4]) != 0u) return (int32_t)i;
    }
    return -1;
}

#if defined(PION_TD_NEON)
static inline int32_t pion_td_neon_first_nonzero(uint8x16_t m) {
    if (vmaxvq_u8(m) == 0u) return -1;
    uint8x16_t nz = vtstq_u8(m, m);
    uint8x8_t nib = vshrn_n_u16(vreinterpretq_u16_u8(nz), 4);
    uint64_t bits = vget_lane_u64(vreinterpret_u64_u8(nib), 0);
    return (int32_t)(pion_td_ctz64(bits) >> 2);
}

static int32_t pion_td_find1_neon(const uint8_t *p, int64_t n, const uint8_t *masks) {
    uint8x16_t lo = vld1q_u8(masks);
    uint8x16_t hi = vld1q_u8(masks + 16);
    uint8x16_t m0f = vdupq_n_u8(0x0Fu);
    int64_t i = 0;
    for (; i + 16 <= n; i += 16) {
        uint8x16_t v = vld1q_u8(p + i);
        uint8x16_t ml = vqtbl1q_u8(lo, vandq_u8(v, m0f));
        uint8x16_t mh = vqtbl1q_u8(hi, vshrq_n_u8(v, 4));
        int32_t hit = pion_td_neon_first_nonzero(vandq_u8(ml, mh));
        if (hit >= 0) return (int32_t)i + hit;
    }
    int32_t tail = pion_td_find1_scalar(p + i, n - i, masks, masks + 16);
    return tail >= 0 ? (int32_t)i + tail : -1;
}

static int32_t pion_td_find2_neon(const uint8_t *p, int64_t n, const uint8_t *masks) {
    uint8x16_t lo0 = vld1q_u8(masks);
    uint8x16_t hi0 = vld1q_u8(masks + 16);
    uint8x16_t lo1 = vld1q_u8(masks + 32);
    uint8x16_t hi1 = vld1q_u8(masks + 48);
    uint8x16_t m0f = vdupq_n_u8(0x0Fu);
    int64_t i = 0;
    for (; i + 17 <= n; i += 16) {
        uint8x16_t v0 = vld1q_u8(p + i);
        uint8x16_t v1 = vld1q_u8(p + i + 1);
        uint8x16_t r0 = vandq_u8(vqtbl1q_u8(lo0, vandq_u8(v0, m0f)), vqtbl1q_u8(hi0, vshrq_n_u8(v0, 4)));
        uint8x16_t r1 = vandq_u8(vqtbl1q_u8(lo1, vandq_u8(v1, m0f)), vqtbl1q_u8(hi1, vshrq_n_u8(v1, 4)));
        int32_t hit = pion_td_neon_first_nonzero(vandq_u8(r0, r1));
        if (hit >= 0) return (int32_t)i + hit;
    }
    int32_t tail = pion_td_find2_scalar(p + i, n - i, masks, masks + 16, masks + 32, masks + 48);
    return tail >= 0 ? (int32_t)i + tail : -1;
}
#endif

#if defined(PION_TD_DISPATCH)
__attribute__((target("ssse3")))
static PION_TD_NOINLINE int32_t pion_teddy_find1_ssse3(const uint8_t *p, int64_t n, const uint8_t *masks) {
    __m128i lo = _mm_loadu_si128((const __m128i *)masks);
    __m128i hi = _mm_loadu_si128((const __m128i *)(masks + 16));
    __m128i m0f = _mm_set1_epi8(0x0F);
    __m128i zero = _mm_setzero_si128();
    int64_t i = 0;
    for (; i + 16 <= n; i += 16) {
        __m128i v = _mm_loadu_si128((const __m128i *)(p + i));
        __m128i ml = _mm_shuffle_epi8(lo, _mm_and_si128(v, m0f));
        __m128i mh = _mm_shuffle_epi8(hi, _mm_and_si128(_mm_srli_epi16(v, 4), m0f));
        uint32_t z = (uint32_t)_mm_movemask_epi8(_mm_cmpeq_epi8(_mm_and_si128(ml, mh), zero));
        uint32_t hit = (~z) & 0xFFFFu;
        if (hit) return (int32_t)i + (int32_t)pion_td_ctz32(hit);
    }
    int32_t tail = pion_td_find1_scalar(p + i, n - i, masks, masks + 16);
    return tail >= 0 ? (int32_t)i + tail : -1;
}

__attribute__((target("avx2")))
static PION_TD_NOINLINE int32_t pion_teddy_find1_avx2(const uint8_t *p, int64_t n, const uint8_t *masks) {
    __m256i lo = _mm256_broadcastsi128_si256(_mm_loadu_si128((const __m128i *)masks));
    __m256i hi = _mm256_broadcastsi128_si256(_mm_loadu_si128((const __m128i *)(masks + 16)));
    __m256i m0f = _mm256_set1_epi8(0x0F);
    __m256i zero = _mm256_setzero_si256();
    int64_t i = 0;
    for (; i + 32 <= n; i += 32) {
        __m256i v = _mm256_loadu_si256((const __m256i *)(p + i));
        __m256i ml = _mm256_shuffle_epi8(lo, _mm256_and_si256(v, m0f));
        __m256i mh = _mm256_shuffle_epi8(hi, _mm256_and_si256(_mm256_srli_epi16(v, 4), m0f));
        uint32_t z = (uint32_t)_mm256_movemask_epi8(_mm256_cmpeq_epi8(_mm256_and_si256(ml, mh), zero));
        uint32_t hit = ~z;
        if (hit) return (int32_t)i + (int32_t)pion_td_ctz32(hit);
    }
    int32_t tail = pion_td_find1_scalar(p + i, n - i, masks, masks + 16);
    return tail >= 0 ? (int32_t)i + tail : -1;
}

__attribute__((target("ssse3")))
static PION_TD_NOINLINE int32_t pion_teddy_find2_ssse3(const uint8_t *p, int64_t n, const uint8_t *masks) {
    __m128i lo0 = _mm_loadu_si128((const __m128i *)masks);
    __m128i hi0 = _mm_loadu_si128((const __m128i *)(masks + 16));
    __m128i lo1 = _mm_loadu_si128((const __m128i *)(masks + 32));
    __m128i hi1 = _mm_loadu_si128((const __m128i *)(masks + 48));
    __m128i m0f = _mm_set1_epi8(0x0F);
    __m128i zero = _mm_setzero_si128();
    int64_t i = 0;
    for (; i + 17 <= n; i += 16) {
        __m128i v0 = _mm_loadu_si128((const __m128i *)(p + i));
        __m128i v1 = _mm_loadu_si128((const __m128i *)(p + i + 1));
        __m128i r0 = _mm_and_si128(
            _mm_shuffle_epi8(lo0, _mm_and_si128(v0, m0f)),
            _mm_shuffle_epi8(hi0, _mm_and_si128(_mm_srli_epi16(v0, 4), m0f)));
        __m128i r1 = _mm_and_si128(
            _mm_shuffle_epi8(lo1, _mm_and_si128(v1, m0f)),
            _mm_shuffle_epi8(hi1, _mm_and_si128(_mm_srli_epi16(v1, 4), m0f)));
        uint32_t z = (uint32_t)_mm_movemask_epi8(_mm_cmpeq_epi8(_mm_and_si128(r0, r1), zero));
        uint32_t hit = (~z) & 0xFFFFu;
        if (hit) return (int32_t)i + (int32_t)pion_td_ctz32(hit);
    }
    int32_t tail = pion_td_find2_scalar(p + i, n - i, masks, masks + 16, masks + 32, masks + 48);
    return tail >= 0 ? (int32_t)i + tail : -1;
}

__attribute__((target("avx2")))
static PION_TD_NOINLINE int32_t pion_teddy_find2_avx2(const uint8_t *p, int64_t n, const uint8_t *masks) {
    __m256i lo0 = _mm256_broadcastsi128_si256(_mm_loadu_si128((const __m128i *)masks));
    __m256i hi0 = _mm256_broadcastsi128_si256(_mm_loadu_si128((const __m128i *)(masks + 16)));
    __m256i lo1 = _mm256_broadcastsi128_si256(_mm_loadu_si128((const __m128i *)(masks + 32)));
    __m256i hi1 = _mm256_broadcastsi128_si256(_mm_loadu_si128((const __m128i *)(masks + 48)));
    __m256i m0f = _mm256_set1_epi8(0x0F);
    __m256i zero = _mm256_setzero_si256();
    int64_t i = 0;
    for (; i + 33 <= n; i += 32) {
        __m256i v0 = _mm256_loadu_si256((const __m256i *)(p + i));
        __m256i v1 = _mm256_loadu_si256((const __m256i *)(p + i + 1));
        __m256i r0 = _mm256_and_si256(
            _mm256_shuffle_epi8(lo0, _mm256_and_si256(v0, m0f)),
            _mm256_shuffle_epi8(hi0, _mm256_and_si256(_mm256_srli_epi16(v0, 4), m0f)));
        __m256i r1 = _mm256_and_si256(
            _mm256_shuffle_epi8(lo1, _mm256_and_si256(v1, m0f)),
            _mm256_shuffle_epi8(hi1, _mm256_and_si256(_mm256_srli_epi16(v1, 4), m0f)));
        uint32_t z = (uint32_t)_mm256_movemask_epi8(_mm256_cmpeq_epi8(_mm256_and_si256(r0, r1), zero));
        uint32_t hit = ~z;
        if (hit) return (int32_t)i + (int32_t)pion_td_ctz32(hit);
    }
    int32_t tail = pion_td_find2_scalar(p + i, n - i, masks, masks + 16, masks + 32, masks + 48);
    return tail >= 0 ? (int32_t)i + tail : -1;
}
#endif

int32_t pion_simd_teddy_find1_bytes(void *hay, int32_t start, int32_t end, void *masks32) {
    if (__builtin_expect(!hay, 0)) pion_panic_oob((int64_t)start, 0);
    const PionBytes *hb = (const PionBytes *)hay;
    if (__builtin_expect(start < 0 || (int64_t)start > hb->len, 0)) pion_panic_oob((int64_t)start, hb->len);
    if (__builtin_expect(end < start || (int64_t)end > hb->len, 0)) pion_panic_oob((int64_t)end, hb->len);
    if (__builtin_expect(!masks32, 0)) pion_panic_oob(32, 0);
    const PionBytes *mb = (const PionBytes *)masks32;
    if (__builtin_expect(mb->len < 32 || !mb->data, 0)) pion_panic_oob(32, mb->len);
    if (start == end) return -1;

    const uint8_t *p = hb->data + start;
    int64_t n = (int64_t)(end - start);
    const uint8_t *m = mb->data;
    int32_t res = -1;
    int32_t lvl = pion_td_level();
#if defined(PION_TD_DISPATCH)
    if (lvl >= 3 && n >= 32) {
        res = pion_teddy_find1_avx2(p, n, m);
    } else if (lvl >= 2 && n >= 16) {
        res = pion_teddy_find1_ssse3(p, n, m);
    } else {
        res = pion_td_find1_scalar(p, n, m, m + 16);
    }
#elif defined(PION_TD_NEON)
    if (lvl >= 1 && n >= 16) {
        res = pion_td_find1_neon(p, n, m);
    } else {
        res = pion_td_find1_scalar(p, n, m, m + 16);
    }
#else
    (void)lvl;
    res = pion_td_find1_scalar(p, n, m, m + 16);
#endif
    return res >= 0 ? start + res : -1;
}

int32_t pion_simd_teddy_find2_bytes(void *hay, int32_t start, int32_t end, void *masks64) {
    if (__builtin_expect(!hay, 0)) pion_panic_oob((int64_t)start, 0);
    const PionBytes *hb = (const PionBytes *)hay;
    if (__builtin_expect(start < 0 || (int64_t)start > hb->len, 0)) pion_panic_oob((int64_t)start, hb->len);
    if (__builtin_expect(end < start || (int64_t)end > hb->len, 0)) pion_panic_oob((int64_t)end, hb->len);
    if (__builtin_expect(!masks64, 0)) pion_panic_oob(64, 0);
    const PionBytes *mb = (const PionBytes *)masks64;
    if (__builtin_expect(mb->len < 64 || !mb->data, 0)) pion_panic_oob(64, mb->len);
    int64_t n = (int64_t)(end - start);
    if (n < 2) return -1;

    const uint8_t *p = hb->data + start;
    const uint8_t *m = mb->data;
    int32_t res = -1;
    int32_t lvl = pion_td_level();
#if defined(PION_TD_DISPATCH)
    if (lvl >= 3 && n >= 33) {
        res = pion_teddy_find2_avx2(p, n, m);
    } else if (lvl >= 2 && n >= 17) {
        res = pion_teddy_find2_ssse3(p, n, m);
    } else {
        res = pion_td_find2_scalar(p, n, m, m + 16, m + 32, m + 48);
    }
#elif defined(PION_TD_NEON)
    if (lvl >= 1 && n >= 17) {
        res = pion_td_find2_neon(p, n, m);
    } else {
        res = pion_td_find2_scalar(p, n, m, m + 16, m + 32, m + 48);
    }
#else
    (void)lvl;
    res = pion_td_find2_scalar(p, n, m, m + 16, m + 32, m + 48);
#endif
    return res >= 0 ? start + res : -1;
}
