#include "pion_rt.h"
#include <assert.h>

extern int32_t invoke(void *f, int32_t x);
static void *saved;

void take(int32_t id, void *f) {
    const PionHeader *header = (const PionHeader *)f - 1;
    assert(header->type_tag == PION_TAG_CLOSURE);
    assert(!!(header->flags & PION_FLAG_IMMORTAL) == id);
    pion_rc_inc(f);
    saved = f;
}

int32_t later(int32_t x) {
    int32_t result = invoke(saved, x);
    pion_rc_dec(saved);
    saved = NULL;
    return result;
}
