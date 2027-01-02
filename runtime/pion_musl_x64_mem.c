/*
 * Runtime-dispatched x86_64 AVX2 / ERMS `memcpy`, `memmove`, and `memset`
 * for static `x86_64-linux-musl` builds (`pion_musl_x64_mem.o` member inside
 * `libpionrt.a` on `x86_64-linux-musl` only; +0 B on all other targets).
 *
 * Compiled as a separate translation unit with `-O2 -fno-builtin` so the
 * compiler never lowers loops back into self-recursive libc calls and the
 * optimization level of the rest of the runtime / C sources stays unchanged.
 *
 * Dispatch:
 *   - One-time CPUID (leaf 1 OSXSAVE + AVX, xgetbv XMM/YMM state, leaf 7
 *     subleaf 0 AVX2 + ERMS) in constructor(101) with lazy fallback.
 *   - `<= 32 B`: shared overlap-safe scalar / SSE2 path.
 *   - `33 B .. <256 KiB`: 128 B/iter YMM loop when AVX2 is available (with
 *     `_mm256_zeroupper()`), automatic SSE2 fallback otherwise.
 *   - `>= 256 KiB`: `rep movsb` / `rep stosb` when ERMS is available.
 *   - `memmove`: delegates to `memcpy` only when strictly non-overlapping;
 *     overlapping forward/backward copies always read source vectors before
 *     writing any overlapping destination bytes.
 */

/* Pull <features.h> on glibc so __GLIBC__ is defined before the target guard. */
#include <limits.h>

#if defined(__x86_64__) && defined(__linux__) && !defined(__GLIBC__) && \
    !defined(__ANDROID__) && !defined(__OHOS__)

#include <emmintrin.h>
#include <immintrin.h>
#include <stddef.h>
#include <stdint.h>

typedef uint32_t pion_u32_u __attribute__((aligned(1), may_alias));
typedef uint64_t pion_u64_u __attribute__((aligned(1), may_alias));

#if defined(__clang__)
#define PION_NO_UNROLL _Pragma("clang loop unroll(disable)")
#define PION_COLD_SIZE __attribute__((cold, noinline, minsize))
#elif defined(__GNUC__)
#define PION_NO_UNROLL _Pragma("GCC unroll 1")
#define PION_COLD_SIZE __attribute__((cold, noinline, optimize("Os")))
#else
#define PION_NO_UNROLL
#define PION_COLD_SIZE
#endif

#define PION_MEM_INIT 1
#define PION_MEM_AVX2 2
#define PION_MEM_ERMS 4
#define PION_MEM_ERMS_THRESHOLD ((size_t)262144u) /* 256 KiB */

/*
 * Runtime CPU capability bitmask:
 *   0 = uninitialized; bit 0 = initialized, bit 1 = AVX2, bit 2 = ERMS.
 * Exposed for `runtime/test_musl_x64_mem.c` to force SSE2 / ERMS paths.
 */
int pion_musl_x64_mem_caps = 0;

__attribute__((constructor(101))) PION_COLD_SIZE
static void pion_musl_x64_mem_init(void) {
    if (__atomic_load_n(&pion_musl_x64_mem_caps, __ATOMIC_RELAXED) != 0) return;
    uint32_t eax = 0, ebx = 0, ecx = 0, edx = 0;
    int caps = PION_MEM_INIT;
    __asm__ __volatile__("cpuid"
                         : "=a"(eax), "=b"(ebx), "=c"(ecx), "=d"(edx)
                         : "a"(0u), "c"(0u));
    if (eax >= 7u) {
        __asm__ __volatile__("cpuid"
                             : "=a"(eax), "=b"(ebx), "=c"(ecx), "=d"(edx)
                             : "a"(1u), "c"(0u));
        int ymm_os = 0;
        if ((ecx & ((1u << 27) | (1u << 28))) == ((1u << 27) | (1u << 28))) {
            uint32_t xcr0_lo = 0, xcr0_hi = 0;
            /* xgetbv (0F 01 D0) with ecx=0, encoded raw so baseline x86-64 needs no -mxsave. */
            __asm__ __volatile__(".byte 0x0f, 0x01, 0xd0"
                                 : "=a"(xcr0_lo), "=d"(xcr0_hi)
                                 : "c"(0u));
            (void)xcr0_hi;
            ymm_os = ((xcr0_lo & 0x6u) == 0x6u);
        }
        __asm__ __volatile__("cpuid"
                             : "=a"(eax), "=b"(ebx), "=c"(ecx), "=d"(edx)
                             : "a"(7u), "c"(0u));
        if (ymm_os && (ebx & (1u << 5)) != 0u) caps |= PION_MEM_AVX2;
        if ((ebx & (1u << 9)) != 0u) caps |= PION_MEM_ERMS;
    }
    __atomic_store_n(&pion_musl_x64_mem_caps, caps, __ATOMIC_RELAXED);
}

static inline int pion_musl_x64_mem_get_caps(void) {
    int c = __atomic_load_n(&pion_musl_x64_mem_caps, __ATOMIC_RELAXED);
    if (__builtin_expect(c == 0, 0)) {
        pion_musl_x64_mem_init();
        c = __atomic_load_n(&pion_musl_x64_mem_caps, __ATOMIC_RELAXED);
    }
    return c;
}

__attribute__((target("avx2"), noinline))
static void pion_musl_memset_avx2(uint8_t *d, uint8_t v8, size_t n) {
    __m256i v = _mm256_set1_epi8((char)v8);
    _mm256_storeu_si256((__m256i *)d, v);
    if (n > 64u) {
        uint8_t *p = (uint8_t *)(((uintptr_t)d + 32u) & ~(uintptr_t)31u);
        uint8_t *end = d + n;
        while (p + 128u <= end) {
            _mm256_store_si256((__m256i *)(p + 0u), v);
            _mm256_store_si256((__m256i *)(p + 32u), v);
            _mm256_store_si256((__m256i *)(p + 64u), v);
            _mm256_store_si256((__m256i *)(p + 96u), v);
            p += 128u;
        }
        PION_NO_UNROLL
        while (p + 32u <= end) {
            _mm256_store_si256((__m256i *)p, v);
            p += 32u;
        }
    }
    _mm256_storeu_si256((__m256i *)(d + n - 32u), v);
    _mm256_zeroupper();
}

PION_COLD_SIZE
static void pion_musl_memset_sse2(uint8_t *d, uint8_t v8, size_t n) {
    uint64_t v64 = (uint64_t)v8 * 0x0101010101010101ULL;
    __m128i v = _mm_set1_epi64x((long long)v64);
    uint8_t *end = d + n;
    PION_NO_UNROLL
    while (d + 16u <= end) {
        _mm_storeu_si128((__m128i *)d, v);
        d += 16u;
    }
    _mm_storeu_si128((__m128i *)(end - 16u), v);
}

void *memset(void *dst, int c, size_t n) {
    uint8_t *d = (uint8_t *)dst;
    uint8_t v8 = (uint8_t)c;
    if (n <= 32u) {
        if (n >= 8u) {
            uint64_t v64 = (uint64_t)v8 * 0x0101010101010101ULL;
            *(pion_u64_u *)d = v64;
            *(pion_u64_u *)(d + n - 8u) = v64;
            if (n > 16u) {
                *(pion_u64_u *)(d + 8u) = v64;
                *(pion_u64_u *)(d + n - 16u) = v64;
            }
        } else if (n >= 4u) {
            uint32_t v32 = (uint32_t)v8 * 0x01010101u;
            *(pion_u32_u *)d = v32;
            *(pion_u32_u *)(d + n - 4u) = v32;
        } else if (n > 0u) {
            d[0] = v8;
            d[n >> 1] = v8;
            d[n - 1u] = v8;
        }
        return dst;
    }
    int caps = pion_musl_x64_mem_get_caps();
    if ((caps & PION_MEM_ERMS) && n >= PION_MEM_ERMS_THRESHOLD) {
        uint8_t *p = d;
        size_t cnt = n;
        __asm__ __volatile__("rep stosb" : "+D"(p), "+c"(cnt) : "a"(v8) : "memory");
        return dst;
    }
    if (caps & PION_MEM_AVX2) {
        pion_musl_memset_avx2(d, v8, n);
    } else {
        pion_musl_memset_sse2(d, v8, n);
    }
    return dst;
}

/* Overlap-safe copy for 0..32 bytes: all loads complete before any store. */
__attribute__((noinline))
static void *pion_musl_copy_le32(uint8_t *d, const uint8_t *s, size_t n) {
    if (n >= 16u) {
        __m128i a = _mm_loadu_si128((const __m128i *)s);
        __m128i b = _mm_loadu_si128((const __m128i *)(s + n - 16u));
        _mm_storeu_si128((__m128i *)d, a);
        _mm_storeu_si128((__m128i *)(d + n - 16u), b);
    } else if (n >= 8u) {
        uint64_t a = *(const pion_u64_u *)s;
        uint64_t b = *(const pion_u64_u *)(s + n - 8u);
        *(pion_u64_u *)d = a;
        *(pion_u64_u *)(d + n - 8u) = b;
    } else if (n >= 4u) {
        uint32_t a = *(const pion_u32_u *)s;
        uint32_t b = *(const pion_u32_u *)(s + n - 4u);
        *(pion_u32_u *)d = a;
        *(pion_u32_u *)(d + n - 4u) = b;
    } else if (n > 0u) {
        uint8_t a = s[0], b = s[n >> 1], c = s[n - 1u];
        d[0] = a;
        d[n >> 1] = b;
        d[n - 1u] = c;
    }
    return d;
}

/* Cold SSE2 fallback for n > 32: handles both non-overlapping memcpy and overlapping memmove. */
PION_COLD_SIZE
static void pion_musl_copy_sse2(uint8_t *d, const uint8_t *s, size_t n, int backward) {
    if (!backward) {
        __m128i tail = _mm_loadu_si128((const __m128i *)(s + n - 16u));
        uint8_t *end_d = d + n - 16u;
        PION_NO_UNROLL
        while ((size_t)(end_d - d) >= 16u) {
            _mm_storeu_si128((__m128i *)d, _mm_loadu_si128((const __m128i *)s));
            d += 16u;
            s += 16u;
        }
        _mm_storeu_si128((__m128i *)d, _mm_loadu_si128((const __m128i *)s));
        _mm_storeu_si128((__m128i *)end_d, tail);
    } else {
        __m128i head = _mm_loadu_si128((const __m128i *)s);
        uint8_t *stop_d = d + 16u;
        uint8_t *dp = d + n;
        const uint8_t *sp = s + n;
        PION_NO_UNROLL
        while ((size_t)(dp - stop_d) >= 16u) {
            _mm_storeu_si128((__m128i *)(dp - 16u), _mm_loadu_si128((const __m128i *)(sp - 16u)));
            dp -= 16u;
            sp -= 16u;
        }
        _mm_storeu_si128((__m128i *)(dp - 16u), _mm_loadu_si128((const __m128i *)(sp - 16u)));
        _mm_storeu_si128((__m128i *)d, head);
    }
}

/* Forward copy (non-overlapping or d < s overlap, n > 32): always load before store. */
__attribute__((target("avx2"), noinline))
static void pion_musl_copy_fwd_avx2(uint8_t *d, const uint8_t *s, size_t n) {
    __m256i tail = _mm256_loadu_si256((const __m256i *)(s + n - 32u));
    uint8_t *end_d = d + n - 32u;
    while ((size_t)(end_d - d) >= 128u) {
        __m256i v0 = _mm256_loadu_si256((const __m256i *)(s + 0u));
        __m256i v1 = _mm256_loadu_si256((const __m256i *)(s + 32u));
        __m256i v2 = _mm256_loadu_si256((const __m256i *)(s + 64u));
        __m256i v3 = _mm256_loadu_si256((const __m256i *)(s + 96u));
        _mm256_storeu_si256((__m256i *)(d + 0u), v0);
        _mm256_storeu_si256((__m256i *)(d + 32u), v1);
        _mm256_storeu_si256((__m256i *)(d + 64u), v2);
        _mm256_storeu_si256((__m256i *)(d + 96u), v3);
        d += 128u;
        s += 128u;
    }
    PION_NO_UNROLL
    while ((size_t)(end_d - d) >= 32u) {
        _mm256_storeu_si256((__m256i *)d, _mm256_loadu_si256((const __m256i *)s));
        d += 32u;
        s += 32u;
    }
    _mm256_storeu_si256((__m256i *)d, _mm256_loadu_si256((const __m256i *)s));
    _mm256_storeu_si256((__m256i *)end_d, tail);
    _mm256_zeroupper();
}

void *memcpy(void *restrict dst, const void *restrict src, size_t n) {
    uint8_t *d = (uint8_t *)dst;
    const uint8_t *s = (const uint8_t *)src;
    if (n <= 32u) return pion_musl_copy_le32(d, s, n);
    int caps = pion_musl_x64_mem_get_caps();
    if ((caps & PION_MEM_ERMS) && n >= PION_MEM_ERMS_THRESHOLD) {
        uint8_t *dp = d;
        const uint8_t *sp = s;
        size_t cnt = n;
        __asm__ __volatile__("rep movsb" : "+D"(dp), "+S"(sp), "+c"(cnt) :: "memory");
        return dst;
    }
    if (caps & PION_MEM_AVX2) {
        pion_musl_copy_fwd_avx2(d, s, n);
    } else {
        pion_musl_copy_sse2(d, s, n, 0);
    }
    return dst;
}

/* Backward overlap (d > s, d - s < n, n > 32): always load before store. */
__attribute__((target("avx2"), noinline))
static void pion_musl_memmove_bwd_avx2(uint8_t *d0, const uint8_t *s0, size_t n) {
    __m256i head = _mm256_loadu_si256((const __m256i *)s0);
    uint8_t *stop_d = d0 + 32u;
    uint8_t *d = d0 + n;
    const uint8_t *s = s0 + n;
    while ((size_t)(d - stop_d) >= 128u) {
        __m256i v0 = _mm256_loadu_si256((const __m256i *)(s - 32u));
        __m256i v1 = _mm256_loadu_si256((const __m256i *)(s - 64u));
        __m256i v2 = _mm256_loadu_si256((const __m256i *)(s - 96u));
        __m256i v3 = _mm256_loadu_si256((const __m256i *)(s - 128u));
        _mm256_storeu_si256((__m256i *)(d - 32u), v0);
        _mm256_storeu_si256((__m256i *)(d - 64u), v1);
        _mm256_storeu_si256((__m256i *)(d - 96u), v2);
        _mm256_storeu_si256((__m256i *)(d - 128u), v3);
        d -= 128u;
        s -= 128u;
    }
    PION_NO_UNROLL
    while ((size_t)(d - stop_d) >= 32u) {
        _mm256_storeu_si256((__m256i *)(d - 32u), _mm256_loadu_si256((const __m256i *)(s - 32u)));
        d -= 32u;
        s -= 32u;
    }
    _mm256_storeu_si256((__m256i *)(d - 32u), _mm256_loadu_si256((const __m256i *)(s - 32u)));
    _mm256_storeu_si256((__m256i *)d0, head);
    _mm256_zeroupper();
}

void *memmove(void *dst, const void *src, size_t n) {
    uint8_t *d = (uint8_t *)dst;
    const uint8_t *s = (const uint8_t *)src;
    if (n <= 32u) return pion_musl_copy_le32(d, s, n);
    uintptr_t ud = (uintptr_t)dst;
    uintptr_t us = (uintptr_t)src;
    if (ud == us) return dst;
    uintptr_t diff = ud > us ? ud - us : us - ud;
    if (diff >= n) return memcpy(dst, src, n);

    int caps = pion_musl_x64_mem_get_caps();
    int bwd = (ud > us);
    if (caps & PION_MEM_AVX2) {
        if (!bwd) {
            pion_musl_copy_fwd_avx2(d, s, n);
        } else {
            pion_musl_memmove_bwd_avx2(d, s, n);
        }
    } else {
        pion_musl_copy_sse2(d, s, n, bwd);
    }
    return dst;
}

#else
typedef int pion_musl_x64_mem_unused;
#endif
