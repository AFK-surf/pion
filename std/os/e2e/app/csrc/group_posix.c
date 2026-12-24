/* std/os e2e (POSIX): the cases that signal "their own process group" do it
 * only from a process group they created themselves and checked.
 *
 * kill(0, sig) reaches every process of the caller's group. If the caller is
 * still in its launcher's group (a spawner whose setpgid did not take effect,
 * a different launch method), that is the test driver, the shell running
 * run_e2e.sh and whatever else the runner put there: they die of the signal
 * and the failure looks like a random SIGTERM. So the sender first makes its
 * own group (setpgid(0, 0): a no-op when it already leads one) and then
 * checks it: it leads the group (pgrp == pid) and its parent is outside it.
 * `pion_os_e2e_signal_group` re-checks right before kill(0, sig) and refuses
 * to send (-2) when the group is not private. */
#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#include <errno.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <unistd.h>

/* 0 = this process leads its own group now, else the setpgid errno. */
int32_t pion_os_e2e_lead_group(void) {
    if (getpgrp() == getpid()) return 0;
    if (setpgid(0, 0) != 0) return errno != 0 ? errno : -1;
    return 0;
}

/* 1 = the caller's group is private: it leads it and its parent is outside. */
int32_t pion_os_e2e_group_private(void) {
    pid_t me = getpid();
    if (getpgrp() != me) return 0;
    pid_t pp = getppid();
    /* Parent gone (reparented): it cannot be in our group. */
    pid_t ppg = getpgid(pp);
    return (ppg < 0 || ppg != me) ? 1 : 0;
}

/* 0 pid, 1 own pgrp, 2 parent pid, 3 parent's pgrp (-1 when gone). */
int32_t pion_os_e2e_group_info(int32_t which) {
    switch (which) {
    case 0: return (int32_t)getpid();
    case 1: return (int32_t)getpgrp();
    case 2: return (int32_t)getppid();
    case 3: return (int32_t)getpgid(getppid());
    default: return -1;
    }
}

/* 0 = sent to the caller's own private group, -2 = refused (not private),
 * -1 = kill failed. */
int32_t pion_os_e2e_signal_group(int32_t sig) {
    if (!pion_os_e2e_group_private()) return -2;
    return kill(0, sig) == 0 ? 0 : -1;
}

/* Windows only; run_e2e.sh covers a closed stdin here. */
int32_t pion_os_e2e_run_bare(const char *how) {
    (void)how;
    return -1;
}

void pion_os_e2e_close_stdin(void) { fclose(stdin); }
