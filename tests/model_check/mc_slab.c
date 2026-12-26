#define MC_SLAB
#include "mc_common.h"

/* The main thread owns one page of 2 KiB slots; a worker frees its blocks and
 * trims while the owner calls pion_rt_trim_thread(). The owner looks at its
 * bump page without the slab lock: that must not race with the frees put
 * back on the page, nor touch a page the trim unmapped. */
#define CLS 17u

static void *blocks[64];
static unsigned count;

static void *worker(void *arg) {
    mc_worker((uintptr_t)arg);
    for (unsigned i = 0; i < count; ++i) pion_slab_free_remote(blocks[i], CLS);
    pion_rt_trim_thread();
    PION_MC_JITTER();
    pion_rt_trim();
    mc_thread_cleanup();
    return NULL;
}

int main(void) {
    mc_setup();
    pion_enter_mt();
    PionSlabTLS *s = pion_slab_cur();
    assert(s);
    do {
        void *slot = s->local_free[CLS];
        if (slot) s->local_free[CLS] = pion_slab_get_next(slot);
        else slot = pion_slab_alloc_slow(s, CLS);
        blocks[count++] = slot;
#ifdef __GENMC__
        /* Two slots are enough for a full page and keep executions short. */
        g_slab_vm.pages->capacity = 2u;
#endif
#ifdef MC_FULL_PAGE
    } while (count < g_slab_vm.pages->capacity);
#else
    } while (s->local_free[CLS]);
#endif
    pthread_t b = mc_start(worker, 1);
    pion_rt_trim_thread();
    mc_join(b);
    /* A page another thread emptied still stops issuing at the owner's next
     * idle boundary, so this trim (or the worker's) returns it. */
    pion_rt_trim_thread();
    for (uint32_t cls = 0; cls < PION_SLAB_CLASSES; ++cls) assert(!s->bump[cls]);
    assert(!s->trim_pending);
    pion_rt_trim();
    assert(g_slab_vm.mapped_pages == 0 && mc_unmapped == 1);
    mc_thread_cleanup();
    return 0;
}
