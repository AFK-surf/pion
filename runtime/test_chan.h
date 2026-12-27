/* Only the hooked POSIX runtime test build observes these points. */
#ifndef PION_TEST_CHAN_H
#define PION_TEST_CHAN_H
#include <stdint.h>

enum {
    CHAN_QUEUED, CHAN_BEFORE_PARK, CHAN_TIMED_OUT, CHAN_RETURNING, CHAN_BEFORE_WAKE,
    CHAN_CROWDED
};
void pion_test_chan_gap(int at);
#ifndef PION_MODEL_CHECK
int64_t pion_test_chan_now(void);
#define PION_CHAN_NOW() pion_test_chan_now()
#endif
int pion_test_chan_waiting(void);
void pion_test_chan_gaps(void);

#endif
