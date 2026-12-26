/* Darwin EPERM during process group exit. Substitute the kernel calls so
 * no signal is sent and the snapshots are independent of scheduling. */
#include <signal.h>
#include <sys/sysctl.h>
#include <time.h>

static int deny_signal(pid_t, int);
static int snapshot(int *, unsigned, void *, size_t *, void *, size_t);
static int pause_exit(const struct timespec *, struct timespec *);
#define kill deny_signal
#define sysctl snapshot
#define nanosleep pause_exit
#include "../csrc/proc_posix.c"
#undef nanosleep
#undef sysctl
#undef kill

enum scenario { CONVERGE, MIXED, STUCK, QUERY_ERROR };
static enum scenario scenario;
static int signals, reads, pauses;

static int deny_signal(pid_t pid, int sig) {
    if (pid != -42 || sig != SIGKILL || ++signals != 1) abort();
    errno = EPERM;
    return -1;
}

static int pause_exit(const struct timespec *nap, struct timespec *left) {
    if (nap->tv_sec || nap->tv_nsec != 1000000 || left || ++pauses > 3) abort();
    return 0;
}

static int snapshot(int *mib, unsigned n, void *buf, size_t *len, void *in, size_t size) {
    if (n != 4 || mib[2] != KERN_PROC_PGRP || mib[3] != 42 || in || size) abort();
    struct kinfo_proc *p = buf;
    if (!buf) {
        *len = 2 * sizeof(*p);
        return 0;
    }
    if (++reads > 4 || *len < 2 * sizeof(*p)) abort();
    if (scenario == QUERY_ERROR && reads == 2) {
        errno = EIO;
        return -1;
    }
    *len = 2 * sizeof(*p);
    memset(p, 0, *len);
    p[0].kp_proc.p_stat = scenario == CONVERGE && reads > 1 ? SZOMB : SRUN;
    p[0].kp_proc.p_flag = P_WEXIT;
    p[1].kp_proc.p_stat = scenario == MIXED ? SRUN : SZOMB;
    return 0;
}

static void check(enum scenario which, int expected, int snapshots, const char *name) {
    scenario = which;
    signals = reads = pauses = 0;
    int rc = pion_proc_kill_target(42, 42, SIGKILL);
    if (rc != expected || (rc == -1 && errno != EPERM) || signals != 1 ||
        reads != snapshots || pauses != snapshots - 1) {
        fprintf(stderr, "%s: rc=%d errno=%d signals=%d reads=%d pauses=%d\n",
                name, rc, errno, signals, reads, pauses);
        exit(1);
    }
    printf("[PASS] std/proc Darwin EPERM: %s\n", name);
}

int main(void) {
    check(CONVERGE, 0, 2, "exiting member becomes a zombie");
    check(MIXED, -1, 1, "live member preserves EPERM");
    check(STUCK, -1, 4, "exit still pending at retry limit");
    check(QUERY_ERROR, -1, 2, "failed recheck preserves EPERM");
    return 0;
}
