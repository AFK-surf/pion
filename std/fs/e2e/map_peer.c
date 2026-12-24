/* The C side of the shared mapping test: the roles of `map-peer` in
 * app/map.pion (which describes the layout), with the calls and the barrier
 * SQLite uses for its wal-index. usage: map_peer ping|pong|hdr-write|hdr-read PATH */
#ifdef _WIN32
#include <windows.h>
#else
#include <fcntl.h>
#include <sys/mman.h>
#include <unistd.h>
#endif
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#define CHECK(x) do { if (!(x)) { fprintf(stderr, "map_peer: line %d: %s\n", __LINE__, #x); exit(1); } } while (0)
#define REGION 32768
#define ROUNDS 300
#define barrier() __sync_synchronize()

static unsigned char *base;

static void map_region(const char *path) {
#ifdef _WIN32
    HANDLE f = CreateFileA(path, GENERIC_READ | GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE, NULL,
                           OPEN_EXISTING, 0, NULL);
    CHECK(f != INVALID_HANDLE_VALUE);
    HANDLE s = CreateFileMappingW(f, NULL, PAGE_READWRITE, 0, 2 * REGION, NULL);
    CHECK(s);
    base = (unsigned char *)MapViewOfFile(s, FILE_MAP_READ | FILE_MAP_WRITE, 0, 0, 2 * REGION);
    CHECK(base);
#else
    int fd = open(path, O_RDWR);
    CHECK(fd >= 0);
    void *p = mmap(NULL, 2 * REGION, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    CHECK(p != MAP_FAILED);
    base = (unsigned char *)p;
#endif
    base += REGION;
}

static uint32_t load(int at) { return __atomic_load_n((uint32_t *)(void *)(base + at), __ATOMIC_RELAXED); }
static void store(int at, uint32_t v) { __atomic_store_n((uint32_t *)(void *)(base + at), v, __ATOMIC_RELAXED); }

static void get(int at, uint32_t *out, int words) {
    for (int i = 0; i < words; i++) out[i] = load(at + 4 * i);
}
static void put(int at, uint32_t n, int words) {
    for (int i = 0; i < words; i++) store(at + 4 * i, n * 16 + (uint32_t)i);
}
static int filled(const uint32_t *b, uint32_t n, int words) {
    for (int i = 0; i < words; i++)
        if (b[i] != n * 16 + (uint32_t)i) return 0;
    return 1;
}

/* Called while waiting: gives way now and then, and up after a minute. */
static void waiting(void) {
    static time_t start;
    static unsigned n;
    if (++n % 5000) return;
    if (!start) start = time(NULL);
    CHECK(time(NULL) - start < 60);
#ifdef _WIN32
    Sleep(1);
#else
    usleep(1000);
#endif
}

static void say(int who, uint32_t n) {
    put(144 + 16 * who, n, 4);
    __atomic_store_n((uint16_t *)(void *)(base + 140 + 2 * who), (uint16_t)(65535 - n), __ATOMIC_RELAXED);
    barrier();
    store(132 + 4 * who, n);
}

static void ping_pong(int me) {
    for (uint32_t n = 1; n <= ROUNDS; n++) {
        uint32_t b[4];
        if (me == 0) say(me, n);
        while (load(132 + 4 * !me) != n) waiting();
        barrier();
        get(144 + 16 * !me, b, 4);
        CHECK(filled(b, n, 4));
        CHECK(__atomic_load_n((uint16_t *)(void *)(base + 140 + 2 * !me), __ATOMIC_RELAXED) == 65535 - n);
        if (me == 1) say(me, n);
    }
}

static void hdr_write(void) {
    time_t start = time(NULL);
    for (uint32_t n = 1; load(128) == 0; n++) {
        put(96, n, 4);
        put(48, n, 12);
        barrier();
        put(0, n, 12);
        for (uint32_t i = 0; i < n % 64; i++) (void)load(128);
        if (n % 4096 == 0) CHECK(time(NULL) - start < 60);
    }
}

static void hdr_read(void) {
    int accepted = 0, refused = 0, distinct = 0, torn = 0;
    uint32_t last = 0, h1[12], h2[12], p[4];
    time_t start = time(NULL);
    while (accepted < 200000 || distinct < 50) {
        if ((accepted + refused) % 4096 == 4095) CHECK(time(NULL) - start < 30);
        get(0, h1, 12);
        barrier();
        get(48, h2, 12);
        if (memcmp(h1, h2, sizeof h1) != 0) {
            refused++;
            continue;
        }
        accepted++;
        uint32_t n = h1[0] / 16;
        if (n == 0) continue;
        barrier();
        get(96, p, 4);
        int old = 0;
        for (int i = 0; i < 4; i++) old |= p[i] < n * 16 + (uint32_t)i;
        if (n < last || !filled(h1, n, 12) || old) torn++;
        if (n != last) distinct++;
        last = n;
    }
    store(128, 1);
    printf("%d headers accepted (%d different), %d refused, %d torn\n", accepted, distinct, refused, torn);
    CHECK(torn == 0);
}

int main(int argc, char **argv) {
    CHECK(argc == 3);
    map_region(argv[2]);
    if (!strcmp(argv[1], "ping")) ping_pong(0);
    else if (!strcmp(argv[1], "pong")) ping_pong(1);
    else if (!strcmp(argv[1], "hdr-write")) hdr_write();
    else if (!strcmp(argv[1], "hdr-read")) hdr_read();
    else CHECK(!"role");
    return 0;
}
