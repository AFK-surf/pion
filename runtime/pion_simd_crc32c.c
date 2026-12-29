/* Streaming Castagnoli CRC-32C (0x82F63B78). Only this archive member carries
 * the dispatch and slicing tables. Internally the state is complemented. */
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
#define CRC32C_TARGET
#define CRC32C_NOINLINE __declspec(noinline)
#else
#define CRC32C_TARGET __attribute__((target("sse4.2,crc32")))
#define CRC32C_NOINLINE __attribute__((noinline))
#endif

static int crc32c_detect(void) {
#if defined(_MSC_VER)
    int regs[4];
    __cpuid(regs, 1);
    unsigned c = (unsigned)regs[2];
#else
    unsigned a, b, c, d;
    if (!__get_cpuid(1, &a, &b, &c, &d)) return 0;
#endif
    return (c & (1u << 20)) != 0;
}

static CRC32C_TARGET CRC32C_NOINLINE uint32_t crc32c_hw(uint32_t r, const uint8_t *p, size_t n) {
    while (n >= 8) {
        uint64_t x;
        memcpy(&x, p, 8);
        r = (uint32_t)_mm_crc32_u64((uint64_t)r, x);
        p += 8;
        n -= 8;
    }
    while (n--) r = _mm_crc32_u8(r, *p++);
    return r;
}
#define CRC32C_X86 1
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
static int crc32c_detect(void) {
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

#if !defined(__ARM_FEATURE_CRC32) && (defined(__GNUC__) || defined(__clang__))
__attribute__((target("+crc")))
#endif
static uint32_t crc32c_arm(uint32_t r, const uint8_t *p, size_t n) {
    while (n >= 8) {
        uint64_t x;
        memcpy(&x, p, 8);
        r = __crc32cd(r, x);
        p += 8;
        n -= 8;
    }
    while (n--) r = __crc32cb(r, *p++);
    return r;
}
#define CRC32C_ARM 1
#else
static int crc32c_detect(void) { return 0; }
#endif

int32_t pion_simd_crc32c_level = -1;
static int32_t table_state;
static uint32_t table[8][256];

static inline int32_t crc32c_load(int32_t *p) {
#if defined(_MSC_VER)
    return _InterlockedCompareExchange((volatile long *)p, 0, 0);
#else
    return __atomic_load_n(p, __ATOMIC_ACQUIRE);
#endif
}

static inline void crc32c_store(int32_t *p, int32_t v) {
#if defined(_MSC_VER)
    _InterlockedExchange((volatile long *)p, v);
#else
    __atomic_store_n(p, v, __ATOMIC_RELEASE);
#endif
}

static void crc32c_init(void) {
#if defined(_MSC_VER)
    int first = _InterlockedCompareExchange((volatile long *)&table_state, 1, 0) == 0;
#else
    int32_t old = 0;
    int first = __atomic_compare_exchange_n(&table_state, &old, 1, 0, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE);
#endif
    if (!first) {
        while (crc32c_load(&table_state) != 2) {}
        return;
    }
    for (unsigned i = 0; i < 256; i++) {
        uint32_t x = i;
        for (unsigned j = 0; j < 8; j++) {
            for (unsigned k = 0; k < 8; k++)
                x = (x >> 1) ^ (0x82f63b78u & (0u - (x & 1)));
            table[j][i] = x;
        }
    }
    crc32c_store(&table_state, 2);
}

static uint32_t crc32c_scalar(uint32_t r, const uint8_t *p, size_t n) {
    if (crc32c_load(&table_state) != 2) crc32c_init();
    for (; n >= 8; p += 8, n -= 8) {
        uint32_t x = r ^ p[0] ^ ((uint32_t)p[1] << 8) ^ ((uint32_t)p[2] << 16) ^ ((uint32_t)p[3] << 24);
        r = table[7][x & 255] ^ table[6][(x >> 8) & 255] ^
            table[5][(x >> 16) & 255] ^ table[4][x >> 24] ^
            table[3][p[4]] ^ table[2][p[5]] ^ table[1][p[6]] ^ table[0][p[7]];
    }
    while (n--) r = table[0][(r ^ *p++) & 255] ^ (r >> 8);
    return r;
}

uint32_t pion_simd_crc32c_bytes(uint32_t crc, void *b, int32_t start, int32_t end) {
    if (!b) pion_panic_oob(start, 0);
    const PionBytes *buf = b;
    if (start < 0 || start > buf->len) pion_panic_oob(start, buf->len);
    if (end < start || end > buf->len) pion_panic_oob(end, buf->len);
    if (start == end) return crc;
    const uint8_t *p = buf->data + start;
    size_t n = (size_t)(end - start);
    int32_t level = crc32c_load(&pion_simd_crc32c_level);
    if (level < 0) {
        level = crc32c_detect();
        crc32c_store(&pion_simd_crc32c_level, level);
    }
#if defined(CRC32C_X86)
    if (level) return ~crc32c_hw(~crc, p, n);
#elif defined(CRC32C_ARM)
    if (level) return ~crc32c_arm(~crc, p, n);
#endif
    return ~crc32c_scalar(~crc, p, n);
}
