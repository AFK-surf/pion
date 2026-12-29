/* Streaming IEEE CRC-32. Only this archive member carries the dispatch,
 * folding constants and slicing tables. Internally the state is complemented. */
#include "pion_rt.h"
#include <string.h>

#if defined(_MSC_VER)
#include <intrin.h>
#endif

#if (defined(__x86_64__) || defined(_M_X64)) && (defined(__GNUC__) || defined(_MSC_VER))
#include <immintrin.h>
#if !defined(_MSC_VER)
#include <cpuid.h>
#endif
#if defined(_MSC_VER) && !defined(__clang__)
#define CRC_TARGET
#define CRC_NOINLINE __declspec(noinline)
#else
#define CRC_TARGET __attribute__((target("pclmul,sse4.1")))
#define CRC_NOINLINE __attribute__((noinline))
#endif

static int crc_detect(void) {
#if defined(_MSC_VER)
    int regs[4];
    __cpuid(regs, 1);
    unsigned c = (unsigned)regs[2];
#else
    unsigned a, b, c, d;
    if (!__get_cpuid(1, &a, &b, &c, &d)) return 0;
#endif
    const unsigned required = (1u << 1) | (1u << 19);
    return (c & required) == required;
}

/* Fold one 128-bit lane across the distance encoded by k, modulo
 * the reflected polynomial. Each half contributes a carryless product. */
static inline CRC_TARGET __m128i crc_fold(__m128i x, __m128i k, __m128i next) {
    return _mm_xor_si128(next, _mm_xor_si128(_mm_clmulepi64_si128(x, k, 0),
                                            _mm_clmulepi64_si128(x, k, 0x11)));
}

static CRC_TARGET CRC_NOINLINE uint32_t crc_blocks(uint32_t r, const uint8_t *p, size_t n) {
    const __m128i k512 = _mm_set_epi64x(0x1c6e41596LL, 0x154442bd4LL);
    const __m128i k128 = _mm_set_epi64x(0xccaa009eLL, 0x1751997d0LL);
    __m128i a = _mm_xor_si128(_mm_loadu_si128((const __m128i *)p), _mm_cvtsi32_si128((int)r));
    __m128i b = _mm_loadu_si128((const __m128i *)(p + 16));
    __m128i c = _mm_loadu_si128((const __m128i *)(p + 32));
    __m128i d = _mm_loadu_si128((const __m128i *)(p + 48));
    for (p += 64, n -= 64; n >= 64; p += 64, n -= 64) {
        a = crc_fold(a, k512, _mm_loadu_si128((const __m128i *)p));
        b = crc_fold(b, k512, _mm_loadu_si128((const __m128i *)(p + 16)));
        c = crc_fold(c, k512, _mm_loadu_si128((const __m128i *)(p + 32)));
        d = crc_fold(d, k512, _mm_loadu_si128((const __m128i *)(p + 48)));
    }
    a = crc_fold(crc_fold(crc_fold(a, k128, b), k128, c), k128, d);
    for (; n >= 16; p += 16, n -= 16)
        a = crc_fold(a, k128, _mm_loadu_si128((const __m128i *)p));

    /* 128 -> 96 -> 64 bits, then Barrett reduction with the reciprocal
     * and full polynomial. The remainder occupies bits 32..63. */
    const __m128i mask = _mm_set_epi32(0, 0, 0, -1);
    const __m128i k96 = _mm_set_epi64x(0, 0x163cd6124LL);
    const __m128i poly = _mm_set_epi64x(0x1db710641LL, 0x1f7011641LL);
    a = _mm_xor_si128(_mm_srli_si128(a, 8), _mm_clmulepi64_si128(a, k128, 0x10));
    a = _mm_xor_si128(_mm_srli_si128(a, 4), _mm_clmulepi64_si128(_mm_and_si128(a, mask), k96, 0));
    b = _mm_clmulepi64_si128(_mm_and_si128(a, mask), poly, 0);
    a = _mm_xor_si128(a, _mm_clmulepi64_si128(_mm_and_si128(b, mask), poly, 0x10));
    return (uint32_t)_mm_extract_epi32(a, 1);
}
#define CRC_X86 1
#elif (defined(__aarch64__) || defined(_M_ARM64)) && !defined(__AARCH64EB__) && \
      (defined(__APPLE__) || defined(__linux__) || defined(_WIN32))
#if defined(_WIN32)
#include <windows.h>
#elif defined(__linux__)
#include <sys/auxv.h>
#endif
#if !defined(_MSC_VER) || defined(__clang__)
#include <arm_acle.h>
#endif
static int crc_detect(void) {
#if defined(__APPLE__)
    return 1;
#elif defined(_WIN32)
#ifndef PF_ARM_V8_CRC32_INSTRUCTIONS_AVAILABLE
#define PF_ARM_V8_CRC32_INSTRUCTIONS_AVAILABLE 31
#endif
    return IsProcessorFeaturePresent(PF_ARM_V8_CRC32_INSTRUCTIONS_AVAILABLE) != 0;
#else
    return (getauxval(AT_HWCAP) & (1ul << 7)) != 0;
#endif
}

/* The crc32c* instructions use the Castagnoli polynomial, not IEEE. */
#if !defined(__ARM_FEATURE_CRC32) && (defined(__GNUC__) || defined(__clang__))
__attribute__((target("+crc")))
#endif
static uint32_t crc_arm(uint32_t r, const uint8_t *p, size_t n) {
    while (n >= 8) {
        uint64_t x;
        memcpy(&x, p, 8);
        r = __crc32d(r, x);
        p += 8;
        n -= 8;
    }
    while (n--) r = __crc32b(r, *p++);
    return r;
}
#define CRC_ARM 1
#else
static int crc_detect(void) { return 0; }
#endif

int32_t pion_simd_crc32_level = -1;
static int32_t table_state;
static uint32_t table[8][256];

static inline int32_t crc_load(int32_t *p) {
#if defined(_MSC_VER)
    return _InterlockedCompareExchange((volatile long *)p, 0, 0);
#else
    return __atomic_load_n(p, __ATOMIC_ACQUIRE);
#endif
}

static inline void crc_store(int32_t *p, int32_t v) {
#if defined(_MSC_VER)
    _InterlockedExchange((volatile long *)p, v);
#else
    __atomic_store_n(p, v, __ATOMIC_RELEASE);
#endif
}

static void crc_init(void) {
#if defined(_MSC_VER)
    int first = _InterlockedCompareExchange((volatile long *)&table_state, 1, 0) == 0;
#else
    int32_t old = 0;
    int first = __atomic_compare_exchange_n(&table_state, &old, 1, 0, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE);
#endif
    if (!first) {
        while (crc_load(&table_state) != 2) {}
        return;
    }
    for (unsigned i = 0; i < 256; i++) {
        uint32_t x = i;
        for (unsigned j = 0; j < 8; j++) {
            for (unsigned k = 0; k < 8; k++)
                x = (x >> 1) ^ (0xedb88320u & (0u - (x & 1)));
            table[j][i] = x;
        }
    }
    crc_store(&table_state, 2);
}

static uint32_t crc_scalar(uint32_t r, const uint8_t *p, size_t n) {
    if (crc_load(&table_state) != 2) crc_init();
    for (; n >= 8; p += 8, n -= 8) {
        uint32_t x = r ^ p[0] ^ ((uint32_t)p[1] << 8) ^ ((uint32_t)p[2] << 16) ^ ((uint32_t)p[3] << 24);
        r = table[7][x & 255] ^ table[6][(x >> 8) & 255] ^
            table[5][(x >> 16) & 255] ^ table[4][x >> 24] ^
            table[3][p[4]] ^ table[2][p[5]] ^ table[1][p[6]] ^ table[0][p[7]];
    }
    while (n--) r = table[0][(r ^ *p++) & 255] ^ (r >> 8);
    return r;
}

uint32_t pion_simd_crc32_ieee_bytes(uint32_t crc, void *b, int32_t start, int32_t end) {
    if (!b) pion_panic_oob(start, 0);
    const PionBytes *buf = b;
    if (start < 0 || start > buf->len) pion_panic_oob(start, buf->len);
    if (end < start || end > buf->len) pion_panic_oob(end, buf->len);
    if (start == end) return crc;
    const uint8_t *p = buf->data + start;
    size_t n = (size_t)(end - start);
    int32_t level = crc_load(&pion_simd_crc32_level);
    if (level < 0) {
        level = crc_detect();
        crc_store(&pion_simd_crc32_level, level);
    }
#if defined(CRC_X86)
    if (level && n >= 64) {
        crc = ~crc_blocks(~crc, p, n);
        p += n & ~(size_t)15;
        n &= 15;
        if (!n) return crc;
    }
#elif defined(CRC_ARM)
    if (level) return ~crc_arm(~crc, p, n);
#endif
    return ~crc_scalar(~crc, p, n);
}
