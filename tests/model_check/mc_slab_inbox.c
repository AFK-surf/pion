#define MC_SLAB
#include "mc_common.h"

/* Slots one thread frees for another go to the inbox of the thread that owns
 * their page, without the slab lock. None is lost or handed out twice, whoever
 * takes one sees what its sender wrote, and nobody writes to lists that are
 * gone. 2 KiB slots of one page. */
#define CLS 17u

static void *blocks[64];
static unsigned count;

/* The slot the owner of s would allocate next, or NULL where it would go on to
 * its bump page. */
static void *look(PionSlabTLS *s) {
    void *slot = s->local_free[CLS];
    if (!slot) return pion_slab_pop_remote_cold(s, CLS);
    s->local_free[CLS] = pion_slab_get_next(slot);
    return slot;
}

/* Two slots at least, and as many as one refill gives. */
static void fill(PionSlabTLS *s) {
    do {
        blocks[count++] = s && s->local_free[CLS] ? look(s) : pion_slab_alloc_slow(s, CLS);
        s = pion_slab_cur();
#ifdef __GENMC__
        /* A trim walks them all: keep one to issue, so that nobody has to map
         * another page. */
        g_slab_vm.pages->capacity = 3u;
#endif
    } while (count < 2u || s->local_free[CLS]);
}

/* Every free here is a batch of its own. */
static void give_back(unsigned i, unsigned step) {
    PionSlabTLS *s = pion_slab_cur();
    for (; i < count; i += step) {
        if (s) s->remote_count[CLS] = PION_SLAB_REMOTE_BATCH - 1u;
        pion_slab_free_remote(blocks[i], CLS);
    }
}

/* Wherever the slots went, a trim finds them. */
static void all_unmapped(void) {
    pion_rt_trim();
    assert(g_slab_vm.mapped_pages == 0 && mc_unmapped == 1);
}

#ifdef MC_OWNER_LOOKS
/* The owner looks into its inbox while another thread fills it, and empties it
 * again (MC_TRIM), or while two threads fill it (MC_SENDERS=2). */
#ifndef MC_SENDERS
#define MC_SENDERS 1u
#endif
static void *worker(void *arg) {
    mc_worker((uintptr_t)arg);
    give_back((unsigned)(uintptr_t)arg - 1u, MC_SENDERS);
#ifdef MC_TRIM
    pion_rt_trim();
#endif
    mc_thread_cleanup();
    return NULL;
}

static uint64_t found;

static void find(PionSlabTLS *s) {
    void *slot = look(s);
    if (!slot) return;
    unsigned i = 0;
    while (blocks[i] != slot) assert(++i < count);
    assert(!(found & (1ull << i)));
    found |= 1ull << i;
    *(void **)slot = NULL; /* as its next user does */
}

int main(void) {
    mc_setup();
    pion_enter_mt();
    PionSlabTLS *s = pion_slab_cur();
    fill(s);
    pthread_t b[MC_SENDERS];
    for (unsigned i = 0; i < MC_SENDERS; ++i) b[i] = mc_start(worker, i + 1u);
    find(s);
    find(s);
    for (unsigned i = 0; i < MC_SENDERS; ++i) mc_join(b[i]);
    for (unsigned i = 0; i < count; ++i) {
        if (found & (1ull << i)) pion_slab_raw_free(blocks[i], pion_slab_sizes[CLS], 0);
    }
    pion_rt_trim_thread(); /* the page stops issuing */
    all_unmapped();
    mc_thread_cleanup();
    return 0;
}

#else
/* The owner exits while another thread sends it its slots, and the next thread
 * adopts its page: they go to the inbox of either, or to the orphans'. */
static pthread_t first;
static _Atomic int ready;

static void *owner(void *arg) {
    mc_worker((uintptr_t)arg);
    fill(NULL);
    atomic_store_explicit(&ready, 1, memory_order_release);
    mc_thread_cleanup();
    return NULL;
}

static void *heir(void *arg) {
    mc_worker((uintptr_t)arg);
    mc_join(first);
#ifdef MC_NEW_LISTS
    g_orphans.dead->dead = NULL; /* as if a thread in between had them */
    g_orphans.dead = &g_orphans;
#endif
    void *slot = pion_slab_alloc_slow(NULL, CLS);
    *(void **)slot = NULL;
    pion_slab_raw_free(slot, pion_slab_sizes[CLS], 0);
    mc_thread_cleanup();
    return NULL;
}

int main(void) {
    mc_setup();
    pion_enter_mt();
    first = mc_start(owner, 1);
    mc_await(atomic_load_explicit(&ready, memory_order_acquire));
    pthread_t b = mc_start(heir, 2);
    give_back(0, 1);
    mc_join(b);
    all_unmapped();
    mc_thread_cleanup();
    return 0;
}
#endif
