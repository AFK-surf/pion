/* With PROF_EARLY set, the main thread switches to multi-threaded mode before
 * the profiler has started: this constructor runs ahead of the runtime's. */
#include <stdint.h>
#include <stdlib.h>

extern int64_t prof_early(void);

__attribute__((constructor(101))) static void run_early(void) {
    if (getenv("PROF_EARLY")) (void)prof_early();
}
