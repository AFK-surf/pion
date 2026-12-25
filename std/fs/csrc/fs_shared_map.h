/* Access to a writable mapping of a file that other processes change at any
 * time (`shared_map.pion`). Included by exactly one platform backend, which
 * makes and removes the mapping. Every access is an atomic one of the width
 * asked for, so no compiler may split, repeat or merge it; the caller has
 * checked bounds and alignment. */
#ifndef PION_FS_SHARED_MAP_H
#define PION_FS_SHARED_MAP_H

#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#if defined(__GNUC__) || defined(__clang__)
#define FS_MAP_FENCE() __atomic_thread_fence(__ATOMIC_SEQ_CST)
#define FS_MAP_GET(T, p) __atomic_load_n((const T *)(p), __ATOMIC_RELAXED)
#define FS_MAP_PUT(T, p, v) __atomic_store_n((T *)(p), (v), __ATOMIC_RELAXED)
#define FS_MAP_GET_SC(T, out, p) ((out) = __atomic_load_n((const T *)(p), __ATOMIC_SEQ_CST))
#define FS_MAP_PUT_SC(T, p, v) __atomic_store_n((T *)(p), (v), __ATOMIC_SEQ_CST)
#define FS_MAP_ADD(p, d) __atomic_fetch_add((int32_t *)(p), (d), __ATOMIC_SEQ_CST)
#define FS_MAP_OR(p, bits) __atomic_fetch_or((int32_t *)(p), (bits), __ATOMIC_SEQ_CST)
#else /* MSVC: an aligned volatile access is one access; fences order it. */
#define FS_MAP_FENCE() MemoryBarrier()
#define FS_MAP_GET(T, p) (*(const volatile T *)(p))
#define FS_MAP_PUT(T, p, v) ((void)(*(volatile T *)(p) = (v)))
#define FS_MAP_GET_SC(T, out, p) (MemoryBarrier(), (out) = FS_MAP_GET(T, p), MemoryBarrier())
#define FS_MAP_PUT_SC(T, p, v) (MemoryBarrier(), FS_MAP_PUT(T, p, v), MemoryBarrier())
#define FS_MAP_ADD(p, d) ((int32_t)InterlockedExchangeAdd((volatile LONG *)(p), (d)))
#define FS_MAP_OR(p, bits) ((int32_t)InterlockedOr((volatile LONG *)(p), (bits)))
#endif

/* Named, so that a program without mappings does not carry them: a COFF linker
 * drops an unused variable's section, but string literals share one. */
static const char fs_map_length[] = "map_anonymous: invalid length";
static const char fs_map_closed[] = "map_shared: file is closed";
static const char fs_map_range[] = "map_shared: invalid range";
static const char fs_map_kind[] = "map_shared: not a regular file";
static const char fs_map_short[] = "map_shared: the file ends before the range";

/* A range `map_shared` accepts: whole words, not past the largest offset. */
static int fs_map_range_ok(int64_t offset, int32_t len) {
    return offset >= 0 && len > 0 && ((offset | len) & 3) == 0 && offset <= INT64_MAX - len;
}

/* The use count of a handle, in `room` of 248 zero bytes at a multiple of 8.
 * It has all of an aligned 128 bytes to itself, the longest cache line there
 * is (Apple silicon), or threads with a handle each would slow each other
 * down. */
int64_t pion_fs_std_map_count_in(const uint8_t *room) {
    return (int64_t)(((uintptr_t)room + 127) & ~(uintptr_t)127);
}

/* Adds to the count, or sets bits of it; the value before. */
int32_t pion_fs_std_map_count_add(int64_t at, int32_t d) {
    return FS_MAP_ADD((uintptr_t)at, d);
}

int32_t pion_fs_std_map_count_or(int64_t at, int32_t bits) {
    return FS_MAP_OR((uintptr_t)at, bits);
}

uint32_t pion_fs_std_map_load_u32(int64_t at) {
    uint32_t v;
    FS_MAP_GET_SC(uint32_t, v, (uintptr_t)at);
    return v;
}

void pion_fs_std_map_store_u32(int64_t at, uint32_t v) {
    FS_MAP_PUT_SC(uint32_t, (uintptr_t)at, v);
}

int32_t pion_fs_std_map_load_u16(int64_t at) {
    uint16_t v;
    FS_MAP_GET_SC(uint16_t, v, (uintptr_t)at);
    return v;
}

void pion_fs_std_map_store_u16(int64_t at, int32_t v) {
    FS_MAP_PUT_SC(uint16_t, (uintptr_t)at, (uint16_t)v);
}

/* Shared reference count for the set of `SharedMap` handles (counted as 1
 * while `handles > 0`) plus each live pinned `MapView` (1 each). Stored as an
 * opaque `int64_t` address so `MapView` carries only copyable fields besides
 * `mut len` and `pin_map` is inferred `@pion-fresh`. */
int64_t pion_fs_std_map_ctrl_new(void) {
    int32_t *p = (int32_t *)malloc(sizeof(int32_t));
    if (!p) return 0;
    *p = 1;
    return (int64_t)(uintptr_t)p;
}

void pion_fs_std_map_ctrl_free(int64_t ctrl) {
    free((void *)(uintptr_t)ctrl);
}

#define FS_MAP_HANDLE_CLOSED (1 << 30) /* must match HANDLE_CLOSED in fs.pion */

/* Checked single-call fast paths for `SharedMap` word accesses: enter,
 * perform the sequentially consistent access, and leave in one FFI call.
 * Returns -1 when the handle is closed, 0 (or the value) on success, and sets
 * the release flag (1 for stores, 0x10000 for u16, 1LL << 32 for u32) when
 * this call was the last user of a closed handle and Pion must call
 * `release_map`. */
int64_t pion_fs_std_map_load_u32_sc(int64_t users, int64_t at) {
    if (FS_MAP_ADD((uintptr_t)users, 1) >= FS_MAP_HANDLE_CLOSED) return -1;
    uint32_t v;
    FS_MAP_GET_SC(uint32_t, v, (uintptr_t)at);
    int32_t prev = FS_MAP_ADD((uintptr_t)users, -1);
    return prev == FS_MAP_HANDLE_CLOSED + 1 ? (((int64_t)1 << 32) | (int64_t)v) : (int64_t)v;
}

int32_t pion_fs_std_map_store_u32_sc(int64_t users, int64_t at, uint32_t v) {
    if (FS_MAP_ADD((uintptr_t)users, 1) >= FS_MAP_HANDLE_CLOSED) return -1;
    FS_MAP_PUT_SC(uint32_t, (uintptr_t)at, v);
    return FS_MAP_ADD((uintptr_t)users, -1) == FS_MAP_HANDLE_CLOSED + 1 ? 1 : 0;
}

int32_t pion_fs_std_map_load_u16_sc(int64_t users, int64_t at) {
    if (FS_MAP_ADD((uintptr_t)users, 1) >= FS_MAP_HANDLE_CLOSED) return -1;
    uint16_t v;
    FS_MAP_GET_SC(uint16_t, v, (uintptr_t)at);
    int32_t prev = FS_MAP_ADD((uintptr_t)users, -1);
    return prev == FS_MAP_HANDLE_CLOSED + 1 ? (0x10000 | (int32_t)v) : (int32_t)v;
}

int32_t pion_fs_std_map_store_u16_sc(int64_t users, int64_t at, int32_t v) {
    if (FS_MAP_ADD((uintptr_t)users, 1) >= FS_MAP_HANDLE_CLOSED) return -1;
    FS_MAP_PUT_SC(uint16_t, (uintptr_t)at, (uint16_t)v);
    return FS_MAP_ADD((uintptr_t)users, -1) == FS_MAP_HANDLE_CLOSED + 1 ? 1 : 0;
}

/* Relaxed word accesses for a pinned `!Send` `MapView`: ordered only by
 * `pion_fs_std_map_barrier` or external locks, as with `map_read`/`map_write`. */
uint32_t pion_fs_std_map_load_u32_relaxed(int64_t at) {
    return FS_MAP_GET(uint32_t, (uintptr_t)at);
}

void pion_fs_std_map_store_u32_relaxed(int64_t at, uint32_t v) {
    FS_MAP_PUT(uint32_t, (uintptr_t)at, v);
}

int32_t pion_fs_std_map_load_u16_relaxed(int64_t at) {
    return FS_MAP_GET(uint16_t, (uintptr_t)at);
}

void pion_fs_std_map_store_u16_relaxed(int64_t at, int32_t v) {
    FS_MAP_PUT(uint16_t, (uintptr_t)at, (uint16_t)v);
}

void pion_fs_std_map_barrier(void) {
    FS_MAP_FENCE();
}

/* Whole words where the mapping is aligned, single bytes before and after. */
void pion_fs_std_map_read(int64_t at, uint8_t *dst, int32_t len) {
    uintptr_t p = (uintptr_t)at, end = p + (uint32_t)len;
    while (p < end) {
        if ((p & 3) == 0 && end - p >= 4) {
            uint32_t v = FS_MAP_GET(uint32_t, p);
            memcpy(dst, &v, 4);
            p += 4;
            dst += 4;
        } else {
            *dst++ = FS_MAP_GET(uint8_t, p);
            p++;
        }
    }
}

void pion_fs_std_map_write(int64_t at, const uint8_t *src, int32_t len) {
    uintptr_t p = (uintptr_t)at, end = p + (uint32_t)len;
    while (p < end) {
        if ((p & 3) == 0 && end - p >= 4) {
            uint32_t v;
            memcpy(&v, src, 4);
            FS_MAP_PUT(uint32_t, p, v);
            p += 4;
            src += 4;
        } else {
            FS_MAP_PUT(uint8_t, p, *src);
            p++;
            src++;
        }
    }
}

#endif
