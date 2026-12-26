/* Only the hooked POSIX runtime test build observes these points. */
#ifndef PION_TEST_CHAN_H
#define PION_TEST_CHAN_H

enum {
    CHAN_QUEUED, CHAN_BEFORE_PARK, CHAN_TIMED_OUT, CHAN_RETURNING, CHAN_BEFORE_WAKE
};
void pion_test_chan_gap(int at);
int pion_test_chan_waiting(void);
void pion_test_chan_gaps(void);

#endif
