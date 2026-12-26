/* Places a boxed `Err(7)` of `Result[(Int64, Int64), Int64]` (24 B immortal header + tag + payload)
 * at the very end of a page whose successor is PROT_NONE: reading `+16` past the payload faults. */
#define _DEFAULT_SOURCE
#include <stdint.h>
#include <stdlib.h>
#include <unistd.h>
#include <sys/mman.h>
#ifndef MAP_ANON
#define MAP_ANON MAP_ANONYMOUS
#endif

typedef struct {
    uint32_t owner_tid;
    uint32_t local_rc;
    uint32_t shared_rc;
    uint16_t type_tag;
    uint16_t flags;
    void *drop_fn;
} GuardPionHeader;

static void *g_base = NULL;
static size_t g_size = 0;
static void *g_saved = NULL;
static void *g_none_saved = NULL;

void wide_install_guarded_err(void *arr_data) {
    long pg_l = sysconf(_SC_PAGESIZE);
    size_t pg = (pg_l > 0) ? (size_t)pg_l : 4096u;
    void *base = mmap(NULL, 2u * pg, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (base == MAP_FAILED) abort();
    if (mprotect((char *)base + pg, pg, PROT_NONE) != 0) abort();
    g_base = base;
    g_size = 2u * pg;
    GuardPionHeader *hdr = (GuardPionHeader *)((char *)base + pg - 40u);
    hdr->owner_tid = 0u;
    hdr->local_rc = 0u;
    hdr->shared_rc = 1u;
    hdr->type_tag = 5u;   /* enum / Result */
    hdr->flags = 11u;     /* FROZEN | IMMORTAL | DEEP_FROZEN */
    hdr->drop_fn = NULL;
    int64_t *obj = (int64_t *)((char *)base + pg - 16u);
    obj[0] = 1;           /* Err */
    obj[1] = 7;           /* payload; obj + 16 is the guard page */
    void **slots = (void **)arr_data;
    g_saved = slots[0];
    slots[0] = (void *)obj;
}

void wide_free_guarded_err(void *arr_data) {
    if (arr_data && g_saved) {
        ((void **)arr_data)[0] = g_saved;
        g_saved = NULL;
    }
    /* The pages stay mapped: values copied from the guarded object may still be
     * released (immortal: no-ops) after main's last use of the array. */
    (void)g_base;
    (void)g_size;
}

/* Places a boxed `None` (24 B immortal header + 8 B tag=0) at the end of a page
 * whose successor is PROT_NONE: reading `o + 8` faults. */
void wide_install_guarded_none(void *arr_data) {
    long pg_l = sysconf(_SC_PAGESIZE);
    size_t pg = (pg_l > 0) ? (size_t)pg_l : 4096u;
    void *base = mmap(NULL, 2u * pg, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (base == MAP_FAILED) abort();
    if (mprotect((char *)base + pg, pg, PROT_NONE) != 0) abort();
    GuardPionHeader *hdr = (GuardPionHeader *)((char *)base + pg - 32u);
    hdr->owner_tid = 0u;
    hdr->local_rc = 0u;
    hdr->shared_rc = 1u;
    hdr->type_tag = 5u;
    hdr->flags = 11u;
    hdr->drop_fn = NULL;
    int64_t *obj = (int64_t *)((char *)base + pg - 8u);
    obj[0] = 0; /* None; obj + 8 is the guard page */
    void **slots = (void **)arr_data;
    g_none_saved = slots[0];
    slots[0] = (void *)obj;
}

void wide_free_guarded_none(void *arr_data) {
    if (arr_data && g_none_saved) {
        ((void **)arr_data)[0] = g_none_saved;
        g_none_saved = NULL;
    }
}
