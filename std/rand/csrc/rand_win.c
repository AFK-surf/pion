/* std/rand Windows glue (MSVC, MinGW-w64 and arm64 Windows; kernel32 + CRT
 * only). The system CSPRNG is ProcessPrng from bcryptprimitives.dll (Windows
 * 10+, what Go and Rust use), falling back to RtlGenRandom
 * (SystemFunction036) from advapi32.dll on older systems. Both DLLs are
 * loaded at run time with LoadLibraryExW(LOAD_LIBRARY_SEARCH_SYSTEM32) and
 * GetProcAddress, so a program that imports `rand` has the same DLL import
 * table as one that does not. */
#ifdef _WIN32

#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>

#include <stdint.h>
#include <stdio.h>

#ifndef LOAD_LIBRARY_SEARCH_SYSTEM32
#define LOAD_LIBRARY_SEARCH_SYSTEM32 0x00000800
#endif

typedef BOOL(WINAPI *process_prng_fn)(PBYTE, SIZE_T);
typedef BOOLEAN(WINAPI *rtl_gen_random_fn)(PVOID, ULONG);

static INIT_ONCE g_rng_once = INIT_ONCE_STATIC_INIT;
static process_prng_fn g_process_prng = NULL;
static rtl_gen_random_fn g_rtl_gen_random = NULL;

static FARPROC system_proc(const wchar_t *dll, const char *name) {
    HMODULE m = LoadLibraryExW(dll, NULL, LOAD_LIBRARY_SEARCH_SYSTEM32);
    return m ? GetProcAddress(m, name) : NULL;
}

static BOOL CALLBACK rng_init(PINIT_ONCE once, PVOID param, PVOID *ctx) {
    (void)once;
    (void)param;
    (void)ctx;
    FARPROC p = system_proc(L"bcryptprimitives.dll", "ProcessPrng");
    if (p) {
        g_process_prng = (process_prng_fn)(void (*)(void))p;
        return TRUE;
    }
    p = system_proc(L"advapi32.dll", "SystemFunction036");
    if (p) g_rtl_gen_random = (rtl_gen_random_fn)(void (*)(void))p;
    return TRUE;
}

int32_t pion_rand_fill(uint8_t *p, int64_t len, char *err_buf, int32_t err_cap) {
    if (len <= 0) return 0;
    (void)InitOnceExecuteOnce(&g_rng_once, rng_init, NULL, NULL);
    if (g_process_prng) {
        /* ProcessPrng always succeeds (documented to return TRUE). */
        (void)g_process_prng(p, (SIZE_T)len);
        return 0;
    }
    if (!g_rtl_gen_random) {
        if (err_buf && err_cap > 0) {
            snprintf(err_buf, (size_t)err_cap,
                     "no system CSPRNG: neither bcryptprimitives!ProcessPrng nor advapi32!SystemFunction036 could be loaded");
        }
        return -1;
    }
    int64_t off = 0;
    while (off < len) {
        ULONG want = (ULONG)(len - off > (1 << 30) ? (1 << 30) : len - off);
        if (!g_rtl_gen_random(p + off, want)) {
            if (err_buf && err_cap > 0) snprintf(err_buf, (size_t)err_cap, "RtlGenRandom (SystemFunction036) failed");
            return -1;
        }
        off += want;
    }
    return 0;
}

#endif
