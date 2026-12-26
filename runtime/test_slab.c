/* Native slab stress probe. Link with libpionrt.a for timing or compile
 * pion_rt.c and pion_prof.c with -DPION_PROF for reserved-byte measurements.
 * Modes: memory, scattered, threads, hot, batch, mount, sparse, pinned.
 * Run each in a fresh process.
 * Define PION_TEST_BASELINE to link against a runtime predating pion_rt_trim. */
#define _DEFAULT_SOURCE
#define _DARWIN_C_SOURCE
#define _POSIX_C_SOURCE 200809L
#include "pion_rt.h"

#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#if defined(__APPLE__)
#include <mach/mach.h>
#endif
#if defined(__APPLE__) || defined(__linux__)
#include <sys/mman.h>
#include <unistd.h>
#endif

static const unsigned slot_sizes[] = {
    32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 256, 320, 384, 512, 1024, 1536, 2048
};
enum { classes = sizeof(slot_sizes) / sizeof(slot_sizes[0]) };

static unsigned payload_size(unsigned i) {
    return slot_sizes[i % classes] - sizeof(PionHeader);
}

static double cpu_seconds(void) {
    return (double)clock() / CLOCKS_PER_SEC;
}

static double wall_seconds(void) {
    struct timespec ts;
#ifdef _WIN32
    timespec_get(&ts, TIME_UTC);
#else
    clock_gettime(CLOCK_MONOTONIC, &ts);
#endif
    return ts.tv_sec + ts.tv_nsec * 1e-9;
}

static double trim(void) {
    double start = wall_seconds();
#ifndef PION_TEST_BASELINE
    pion_rt_trim();
#endif
    return (wall_seconds() - start) * 1e3;
}

static size_t resident_bytes(void) {
#ifdef __APPLE__
    mach_task_basic_info_data_t info;
    mach_msg_type_number_t count = MACH_TASK_BASIC_INFO_COUNT;
    if (task_info(mach_task_self(), MACH_TASK_BASIC_INFO, (task_info_t)&info, &count) != KERN_SUCCESS)
        abort();
    return info.resident_size;
#elif defined(__linux__)
    FILE *f = fopen("/proc/self/statm", "r");
    assert(f);
    size_t total, resident;
    int read = fscanf(f, "%zu %zu", &total, &resident);
    fclose(f);
    if (read != 2) abort();
    return resident * (size_t)sysconf(_SC_PAGESIZE);
#else
    return 0;
#endif
}

/* What the kernel charges the process: Apple counts pages handed back with
 * MADV_FREE_REUSABLE out of phys_footprint at once, while they stay resident
 * until memory pressure. Elsewhere the resident size. */
static size_t charged_bytes(void) {
#ifdef __APPLE__
    task_vm_info_data_t info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) != KERN_SUCCESS)
        abort();
    return info.phys_footprint;
#else
    return resident_bytes();
#endif
}

static void mount_batch(void) {
    enum { count = 42000 };
    void **nodes = malloc(count * sizeof(*nodes));
    assert(nodes);
    size_t before = resident_bytes();
    double start = wall_seconds();
    for (unsigned i = 0; i < count; ++i) {
        unsigned bytes = payload_size(i);
        void *p = pion_alloc_uninit(bytes, PION_TAG_STRUCT, NULL);
        memset(p, (int)i, bytes);
        nodes[i] = p;
    }
    double alloc_ms = (wall_seconds() - start) * 1e3;
    size_t after = resident_bytes();
    unsigned checksum = 0;
    for (unsigned i = count; i--;) {
        checksum += *(unsigned char *)nodes[i];
        pion_rc_dec(nodes[i]);
    }
    free(nodes);
    printf("alloc_ms=%.3f rss_start_bytes=%zu rss_after_bytes=%zu checksum=%u\n",
           alloc_ms, before, after, checksum);
}

#if defined(__APPLE__) || defined(__linux__)
static void sparse(void) {
    enum { slab_bytes = 65536 };
    void *objects[classes];
    size_t page_size = (size_t)sysconf(_SC_PAGESIZE);
    size_t before = resident_bytes();
    size_t slab_rss = 0;
    for (unsigned i = 0; i < classes; ++i) {
        unsigned bytes = payload_size(i);
        void *p = pion_alloc_uninit(bytes, PION_TAG_STRUCT, NULL);
        memset(p, (int)i, bytes);
        objects[i] = p;
    }
    size_t after = resident_bytes();
    for (unsigned i = 0; i < classes; ++i) {
        char *base = (void *)((uintptr_t)objects[i] & ~(uintptr_t)(slab_bytes - 1));
        char residency[slab_bytes / 4096];
#ifdef __APPLE__
        if (mincore(base, slab_bytes, residency) != 0) abort();
#else
        if (mincore(base, slab_bytes, (unsigned char *)residency) != 0) abort();
#endif
        for (size_t j = 0; j < slab_bytes / page_size; ++j)
            if (residency[j] & 1) slab_rss += page_size;
        pion_rc_dec(objects[i]);
    }
    trim();
    printf("rss_start_bytes=%zu rss_after_bytes=%zu slab_rss_bytes=%zu\n", before, after, slab_rss);
}
#endif

/* One live object in OS page 0 of every 64 KiB page, all other slots freed:
 * trim hands the other OS pages of each page back to the kernel. */
static void pinned(void) {
    enum { pages = 32 };
    size_t count = 0;
    for (unsigned c = 0; c < classes; ++c) count += pages * 65536u / slot_sizes[c];
    void **objects = malloc(count * sizeof(*objects));
    assert(objects);
    size_t before = charged_bytes(), at = 0, kept = 0;
    for (unsigned c = 0; c < classes; ++c) {
        uintptr_t last = 0;
        for (unsigned i = 0; i < pages * 65536u / slot_sizes[c]; ++i, ++at) {
            unsigned bytes = slot_sizes[c] - sizeof(PionHeader);
            void *p = pion_alloc_uninit(bytes, PION_TAG_STRUCT, NULL);
            memset(p, (int)(at & 0xff), bytes);
            objects[at] = p;
            uintptr_t page = (uintptr_t)p & ~(uintptr_t)65535u;
            if (page == last) continue;
            last = page;
            objects[at] = (void *)((uintptr_t)p | 1u);
            kept++;
        }
    }
    for (size_t i = 0; i < count; ++i)
        if (!((uintptr_t)objects[i] & 1u)) pion_rc_dec(objects[i]);
    size_t peak = charged_bytes();
    double trim_ms = trim();
    size_t after = charged_bytes();
    for (size_t i = 0; i < count; ++i) {
        if (!((uintptr_t)objects[i] & 1u)) continue;
        unsigned char *p = (void *)((uintptr_t)objects[i] & ~(uintptr_t)1u);
        assert(*p == (unsigned char)(i & 0xff));
        pion_rc_dec(p);
    }
    trim();
    printf("pinned_pages=%zu charged_start_bytes=%zu charged_freed_bytes=%zu charged_trimmed_bytes=%zu "
           "charged_final_bytes=%zu slab_drop=%.1f%% trim_ms=%.3f\n",
           kept, before, peak, after, charged_bytes(),
           peak > before ? 100.0 * ((double)peak - (double)after) / (double)(peak - before) : 0.0, trim_ms);
    free(objects);
}

static void memory(int scattered) {
    enum { cycles = 20, count = 471040 };
    void **objects = malloc(count * sizeof(*objects));
    assert(objects);
    size_t before = resident_bytes();
    size_t max_peak = 0, max_released = 0;
    double total_trim_ms = 0, max_trim_ms = 0;
    for (unsigned cycle = 0; cycle < cycles; ++cycle) {
        for (unsigned i = 0; i < count; ++i) {
            unsigned bytes = payload_size(i);
            void *p = pion_alloc_uninit(bytes, PION_TAG_STRUCT, NULL);
            memset(p, (int)(i + cycle), bytes);
            objects[i] = p;
        }
        size_t peak = resident_bytes();
        if (peak > max_peak) max_peak = peak;
        for (unsigned i = 0; i < count; ++i) {
            int keep = scattered ? ((i / classes) % 20 == 0) : i >= count * 19 / 20;
            if (!keep) {
                pion_rc_dec(objects[i]);
                objects[i] = NULL;
            }
        }
        double trim_ms = trim();
        total_trim_ms += trim_ms;
        if (trim_ms > max_trim_ms) max_trim_ms = trim_ms;
        size_t released = resident_bytes();
        if (released > max_released) max_released = released;
#ifdef PION_PROF
        /* Read the profiler's last 95%-freed state before full cleanup. */
        if (cycle + 1 == cycles) pion_prof_flush();
#endif
        for (unsigned i = 0; i < count; ++i) {
            unsigned char *p = objects[i];
            if (!p) continue;
            assert(*p == (unsigned char)(i + cycle));
            pion_rc_dec(p);
        }
        trim();
        if (cycle == 0 || cycle + 1 == cycles)
            printf("round=%u peak_bytes=%zu after_95_bytes=%zu after_all_bytes=%zu trim_ms=%.3f\n",
                   cycle + 1, peak, released, resident_bytes(), trim_ms);
    }
    free(objects);
    printf("rss_start_bytes=%zu max_peak_bytes=%zu max_after_95_bytes=%zu trim_mean_ms=%.3f trim_max_ms=%.3f\n",
           before, max_peak, max_released, total_trim_ms / cycles, max_trim_ms);
}

static void bench(unsigned batch, unsigned samples) {
    enum { max_batch = 2048, pairs = 1 << 21 };
    void *objects[max_batch];
    for (unsigned sample = 0; sample <= samples; ++sample) {
        double start = cpu_seconds();
        unsigned checksum = 0;
        for (unsigned i = 0; i < pairs; i += batch) {
            for (unsigned j = 0; j < batch; ++j) {
                unsigned char *p = pion_alloc_uninit(payload_size(i + j), PION_TAG_STRUCT, NULL);
                *p = (unsigned char)(i + j);
                objects[j] = p;
            }
            for (unsigned j = batch; j--;) {
                checksum += *(unsigned char *)objects[j];
                pion_rc_dec(objects[j]);
            }
        }
        if (sample)
            printf("ns_per_pair=%.3f checksum=%u\n",
                   (cpu_seconds() - start) * 1e9 / pairs, checksum);
    }
}

enum { thread_pairs = 4, rounds = 128, objects_per_round = 512 };
static void *inbox, *outbox;

static void *receive(void *channel) {
    int64_t value;
    if (!pion_chan_recv(channel, &value)) abort();
    return (void *)(uintptr_t)value;
}

static void producer(void *arg) {
    (void)arg;
    for (unsigned r = 0; r < rounds; ++r) {
        pion_rc_dec(receive(inbox));
        void *a = pion_arr_new(objects_per_round, 1);
        for (unsigned i = 0; i < objects_per_round; ++i) {
            unsigned *v = pion_alloc_uninit(payload_size(i), PION_TAG_STRUCT, NULL);
            *v = i + r;
            pion_arr_push_owned(a, (int64_t)(uintptr_t)v);
        }
        pion_chan_send(outbox, (int64_t)(uintptr_t)a);
        pion_rc_dec(a);
        if (r % 8 == 0) trim();
    }
}

static void consumer(void *arg) {
    (void)arg;
    for (unsigned r = 0; r < rounds; ++r) {
        /* Transfer a frozen token in the opposite direction as well. */
        void *token = pion_alloc(8, PION_TAG_STRUCT, NULL);
        pion_chan_send(inbox, (int64_t)(uintptr_t)token);
        pion_rc_dec(token);
        PionArray *received = receive(outbox);
        assert(pion_arr_len(received) == objects_per_round);
        unsigned first = *(unsigned *)(uintptr_t)received->data[0];
        for (unsigned i = 0; i < objects_per_round; ++i)
            assert(*(unsigned *)(uintptr_t)received->data[i] == first + i);
        pion_rc_dec(received);
        if (r % 8 == 0) trim();
    }
}

static void early_exit(void *arg) {
    (void)arg;
    void *a = pion_arr_new(8192, 1);
    for (unsigned i = 0; i < 8192; ++i) {
        unsigned *p = pion_alloc_uninit(payload_size(i), PION_TAG_STRUCT, NULL);
        *p = i;
        pion_arr_push_owned(a, (int64_t)(uintptr_t)p);
    }
    pion_chan_send(outbox, (int64_t)(uintptr_t)a);
    pion_rc_dec(a);
}

static void threads(void) {
    inbox = pion_chan_new(0, 1);
    outbox = pion_chan_new(0, 1);
    void *scope = pion_scope_begin();
    for (unsigned i = 0; i < thread_pairs; ++i) {
        pion_scope_spawn(scope, producer, NULL);
        pion_scope_spawn(scope, consumer, NULL);
    }
    pion_scope_end(scope);

    for (unsigned r = 0; r < 20; ++r) {
        scope = pion_scope_begin();
        pion_scope_spawn(scope, early_exit, NULL);
        pion_scope_end(scope);
        PionArray *a = receive(outbox);
        assert(pion_arr_len(a) == 8192);
        for (unsigned i = 0; i < 8192; ++i)
            assert(*(unsigned *)(uintptr_t)a->data[i] == i);
        pion_rc_dec(a);
        trim();
    }
    pion_rc_dec(outbox);
    pion_rc_dec(inbox);
    puts("cross-thread frees and owner exit passed");
}

int main(int argc, char **argv) {
    if (argc != 2) return 2;
#ifdef PION_PROF
    pion_prof_init();
#endif
    if (strcmp(argv[1], "memory") == 0) memory(0);
    else if (strcmp(argv[1], "scattered") == 0) memory(1);
    else if (strcmp(argv[1], "threads") == 0) threads();
    else if (strcmp(argv[1], "hot") == 0) bench(1, 9);
    else if (strcmp(argv[1], "batch") == 0) bench(2048, 9);
    else if (strcmp(argv[1], "mount") == 0) mount_batch();
    else if (strcmp(argv[1], "pinned") == 0) pinned();
#if defined(__APPLE__) || defined(__linux__)
    else if (strcmp(argv[1], "sparse") == 0) sparse();
#endif
    else return 2;
    return 0;
}
