/* The C side of src/main.pion. A C `bool` defines only the low 8 bits of its register, so
 * `c_dirty` and the calls below, seen by C as `unsigned`, put garbage above them on purpose. */
#include <stdbool.h>

#define DIRTY(b) (0x5a5a5a00u | (unsigned)(b))

unsigned pion_seen(unsigned flag);

bool c_bool(int i) { return i * 3 == 3; }
int c_int(int i) { return i == 1; }
unsigned c_dirty(int i) { return DIRTY(i == 1); }
int c_call_export(int i) { return (int)pion_seen(DIRTY(i == 1)); }
int c_call_ptr(void *fn, int i) { return (int)((unsigned (*)(unsigned))fn)(DIRTY(i == 1)); }
