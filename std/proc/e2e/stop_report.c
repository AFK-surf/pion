/* std/proc e2e: a stopped child is not an exited one, and std/proc's exit
 * checks leave its stop report to whoever waits for it.
 *
 * Darwin's waitid() reports a stopped child when only WEXITED is asked for
 * (Linux does not). csrc/proc_posix.c's exit checks (exited_peek,
 * exit_waitid_block, pion_proc_test_unreaped) must neither take that report
 * for an exit nor consume it: after them, waitpid(WUNTRACED) still gets it.
 * Built by run_e2e.sh with csrc/proc_posix.c included, so its static
 * functions are reachable; PION_PROC_TEST_STOP_SEEN counts the blocking
 * wait's stop branch and continues the child there. Which kernel reports the
 * stop is looked up at run time, not assumed from the OS.
 *
 * Safety: this runs on machines shared by many processes of one user, where
 * kill(-1, ...) or kill(0, ...) would hit all of them. Signals go only
 * through signal_kid(), which refuses a PID <= 0 and any PID that is not a
 * child this test created and has not reaped yet. Every call that may reap
 * (waitpid here, reap_now in the library: try_reap) takes the PID off the
 * list as soon as it did. The library's exit checks only look (WNOWAIT).
 * On Linux the test can reap after a probe in step 3. signal_kid()
 * still asks the kernel first: a PID that is no longer a child of ours
 * (ECHILD) is taken off the list and gets no signal, and neither does one
 * the kernel did not confirm (any other error). A failed fork() or a
 * failed step that later steps build on ends the test at once (die: the
 * children not reaped yet are killed by their own PIDs and reaped). alarm(30) bounds every wait: a broken run is
 * killed by SIGALRM and fails; its children are left stopped in groups of
 * their own, which the system ends once those groups are orphaned. */
#ifdef __linux__
/* Match proc_posix.c's feature macros and get the real declarations first. */
#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#include <signal.h>
#include <sys/wait.h>
static int observer_waitid(idtype_t type, id_t id, siginfo_t *si, int options);
static int observer_kill(pid_t pid, int sig);
#define waitid observer_waitid
#define kill observer_kill
#endif
static void stop_seen(int pid);
#define PION_PROC_TEST_STOP_SEEN(pid) stop_seen((int)(pid))
#include "../csrc/proc_posix.c"
#ifdef __linux__
#undef waitid
#undef kill
#endif

/* The children this test created (each a positive PID), for signal_kid() and die(). */
static pid_t g_kids[4];
static int g_nkids = 0;

static int is_our_kid(pid_t pid) {
    for (int i = 0; i < g_nkids; i++) {
        if (g_kids[i] == pid) return 1;
    }
    return 0;
}

/* A child that was reaped leaves the list: its PID may be reused at once. */
static void forget(pid_t pid) {
    for (int i = 0; i < g_nkids; i++) {
        if (g_kids[i] == pid) {
            g_kids[i] = g_kids[--g_nkids];
            return;
        }
    }
}

/* 1 while `pid` is still an unreaped child of ours (running, stopped or a
 * zombie), 0 when it is not (ECHILD), -1 when the kernel gave no answer.
 * No report is consumed. */
static int still_our_child(pid_t pid) {
    siginfo_t si;
    int w;
    do {
        memset(&si, 0, sizeof(si));
        w = waitid(P_PID, (id_t)pid, &si, WEXITED | WSTOPPED | WCONTINUED | WNOHANG | WNOWAIT);
    } while (w != 0 && errno == EINTR);
    if (w == 0) return 1;
    return errno == ECHILD ? 0 : -1;
}

/* kill() for one child of this test only: never a group, never pid <= 0,
 * never a PID that was reaped (whoever reaped it). */
static int signal_kid(pid_t pid, int sig) {
    if (pid <= 0 || !is_our_kid(pid)) {
        printf("FAIL refused to signal pid %d (not a child of this test)\n", (int)pid);
        return -1;
    }
    int ours = still_our_child(pid);
    if (ours == 0) {
        forget(pid);
        printf("FAIL refused to signal pid %d (reaped already)\n", (int)pid);
        return -1;
    }
    if (ours < 0) {
        printf("FAIL refused to signal pid %d (the kernel did not confirm it is our child: errno %d)\n", (int)pid, errno);
        return -1;
    }
    return kill(pid, sig);
}

/* Reaps one child of this test (blocking); -1 for anything else. */
static pid_t reap(pid_t pid, int *st) {
    if (pid <= 0 || !is_our_kid(pid)) return -1;
    pid_t r;
    do {
        r = waitpid(pid, st, 0);
    } while (r < 0 && errno == EINTR);
    if (r == pid) forget(pid);
    return r;
}

/* Ends the test: the children not reaped yet (so their PIDs are still
 * theirs) are killed by their own PIDs and reaped. */
static void die(const char *why) {
    printf("FAIL %s\nstd/proc stop report: stopped\n", why);
    while (g_nkids > 0) {
        pid_t k = g_kids[g_nkids - 1];
        int st = 0;
        (void)signal_kid(k, SIGKILL);
        if (reap(k, &st) != k) forget(k);
    }
    exit(1);
}

static int g_stop_seen = 0;

/* The blocking wait met a pending stop report: continue the child (once),
 * so the wait must go on to its exit. */
static void stop_seen(int pid) {
    if (g_stop_seen++ == 0 && signal_kid((pid_t)pid, SIGCONT) != 0) die("SIGCONT from the stop hook");
}

static int failures = 0;

/* A failed check that nothing later depends on. */
static void check(int ok, const char *what) {
    printf("%s %s\n", ok ? "ok  " : "FAIL", what);
    if (!ok) failures++;
}

/* A failed step that later steps build on: the test ends here. */
static void require(int ok, const char *what) {
    if (!ok) die(what);
    printf("ok   %s\n", what);
}

#ifdef __linux__
/* For one pid_alive call, give it a non-parent's view of our zombie.
 * If it probes existence first, reap before it can read /proc. */
static pid_t g_zombie, g_probe_reaped;
static int g_observed;

static int observer_waitid(idtype_t type, id_t id, siginfo_t *si, int options) {
    if (g_zombie > 0 && type == P_PID && id == (id_t)g_zombie &&
        options == (WEXITED | WNOHANG | WNOWAIT) && is_our_kid(g_zombie)) {
        g_observed = 1;
        errno = ECHILD;
        return -1;
    }
    return waitid(type, id, si, options);
}

static int observer_kill(pid_t pid, int sig) {
    if (g_zombie <= 0 || pid != g_zombie) return kill(pid, sig);
    if (sig != 0 || signal_kid(pid, 0) != 0) die("3: zombie existence probe");
    int st;
    g_probe_reaped = reap(pid, &st);
    return 0; /* the probe succeeded while the zombie still existed */
}
#endif

/* A child in a process group of its own that stops itself `stops` times,
 * then exits with `code`; the test ends if fork() fails. */
static pid_t spawn_stopper(int stops, int code) {
    if (g_nkids == (int)(sizeof(g_kids) / sizeof(g_kids[0]))) die("too many children");
    pid_t c = fork();
    if (c < 0) die("fork");
    if (c == 0) {
        (void)setpgid(0, 0);
        for (int i = 0; i < stops; i++) raise(SIGSTOP);
        _exit(code);
    }
    g_kids[g_nkids++] = c;
    (void)setpgid(c, c); /* either side may win; both set the same group */
    return c;
}

/* Waits for `pid`'s stop report without consuming it. */
static int wait_stopped(pid_t pid) {
    siginfo_t si;
    int w;
    do {
        memset(&si, 0, sizeof(si));
        w = waitid(P_PID, (id_t)pid, &si, WSTOPPED | WNOWAIT);
    } while (w != 0 && errno == EINTR);
    return w == 0 && si.si_pid == pid && si.si_code == CLD_STOPPED;
}

/* A look that leaves the report: `pid` is stopped and has not exited. */
static int still_stopped(pid_t pid) {
    siginfo_t si;
    memset(&si, 0, sizeof(si));
    return waitid(P_PID, (id_t)pid, &si, WSTOPPED | WNOHANG | WNOWAIT) == 0 && si.si_pid == pid &&
           si.si_code == CLD_STOPPED && !is_zombie(pid);
}

/* The stop report is still there for waitpid(WUNTRACED), which takes it
 * (and reaps the child if it has exited instead: it leaves the list then). */
static int take_stop_report(pid_t pid) {
    if (pid <= 0 || !is_our_kid(pid)) return 0;
    int st = 0;
    pid_t r;
    do {
        r = waitpid(pid, &st, WUNTRACED | WNOHANG);
    } while (r < 0 && errno == EINTR);
    if (r == pid && !WIFSTOPPED(st)) forget(pid);
    return r == pid && WIFSTOPPED(st);
}

/* reap_now, which reaps the child when it returns 1: the PID leaves the
 * list then, before the caller looks at the result. */
static int32_t try_reap(PionProc *p, pid_t pid, int block, int32_t *kind, int32_t *code) {
    char err[256];
    int32_t rc = reap_now(p, pid, block, kind, code, err, (int32_t)sizeof(err));
    if (rc == 1) forget(pid);
    return rc;
}

static void proc_init(PionProc *p, pid_t pid) {
    memset(p, 0, sizeof(*p));
    pthread_mutex_init(&p->mu, NULL);
    p->pid = pid;
    p->pgid = pid;
    p->kill_group_on_reap = 1;
}

int main(void) {
    signal(SIGALRM, SIG_DFL); /* a job runner may hand it down ignored */
    alarm(30);
    setvbuf(stdout, NULL, _IONBF, 0);
    int32_t kind = -1, code = -1;
    int st = 0;

    /* 1. Looks at a stopped kill_group_on_reap child: running, alive, its
     * group not killed, its stop report left in place. */
    pid_t c = spawn_stopper(2, 5);
    require(wait_stopped(c), "1: the child stopped");
    require(getpgid(c) == c, "1: the child leads a process group of its own");
    PionProc p;
    proc_init(&p, c);
    require(try_reap(&p, c, 0, &kind, &code) == 0, "1: try-wait (reap_now, WNOHANG) says running");
    check(pion_proc_pid_alive(c) == 1, "1: pid_alive is true");
    check(exited_noreap(c) == 0, "1: exited_noreap says running");
    check(pion_proc_test_unreaped() == 0, "1: no unreaped exited child (P_ALL)");
    require(still_stopped(c), "1: the child is still stopped (its group was not killed)");
    require(take_stop_report(c), "1: waitpid(WUNTRACED) still gets the stop report");

    /* 2. A blocking wait that starts on a pending stop report waits past it
     * to the exit. Whether the wait meets the report is the kernel's doing,
     * so the test asks the kernel first instead of assuming it per OS: where
     * waitid(WEXITED) reports the stop (Darwin today), the wait meets it and
     * stop_seen continues the child; where it does not (Linux), nothing
     * inside the wait would, so the test continues the child itself. */
    require(signal_kid(c, SIGCONT) == 0 && wait_stopped(c), "2: continued, the child stopped again");
    g_stop_seen = 0;
    siginfo_t ki;
    memset(&ki, 0, sizeof(ki));
    int kw;
    do {
        kw = waitid(P_PID, (id_t)c, &ki, WEXITED | WNOHANG | WNOWAIT);
    } while (kw != 0 && errno == EINTR);
    require(kw == 0 && (ki.si_pid == 0 || (ki.si_pid == c && ki.si_code == CLD_STOPPED)),
            "2: waitid(WEXITED) sees no exit yet (nothing, or the stop)");
    int kernel_reports_stop = ki.si_pid == c;
    printf("info 2: waitid(WEXITED) %s the stop\n", kernel_reports_stop ? "reports" : "does not report");
    if (!kernel_reports_stop) require(signal_kid(c, SIGCONT) == 0, "2: continued (the wait will not meet the stop)");
    require(try_reap(&p, c, 1, &kind, &code) == 1, "2: the blocking wait reaped the child");
    check(kind == 0 && code == 5, "2: it reports the child's own exit 5");
    if (kernel_reports_stop) {
        check(g_stop_seen >= 1, "2: the blocking wait met the stop report");
    } else {
        check(g_stop_seen == 0, "2: the blocking wait never met a stop report");
    }

    /* 3. P_ALL with one stopped and one exited child: the exited one is
     * found whichever waitid names first; the stop report stays. */
    pid_t s = spawn_stopper(1, 0);
    pid_t z = spawn_stopper(0, 0);
    require(wait_stopped(s), "3: one child stopped");
    siginfo_t zi;
    int zw;
    do {
        memset(&zi, 0, sizeof(zi));
        zw = waitid(P_PID, (id_t)z, &zi, WEXITED | WNOWAIT);
    } while (zw != 0 && errno == EINTR);
    require(zw == 0 && zi.si_pid == z, "3: the other exited");
    check(pion_proc_test_unreaped() == 1, "3: an unreaped exited child is found (P_ALL)");
    pid_t reaped = 0;
#ifdef __linux__
    g_zombie = z;
    int alive = pion_proc_pid_alive(z);
    g_zombie = 0;
    check(g_observed, "3: pid_alive saw ECHILD for the zombie");
    check(!alive, "3: a zombie reaped after an existence probe is not alive");
    reaped = g_probe_reaped;
#endif
    if (!reaped) reaped = reap(z, &st);
    require(reaped == z, "3: the exited child reaped");
    check(pion_proc_test_unreaped() == 0, "3: with only a stopped child left, none is unreaped");
    check(take_stop_report(s), "3: the stopped child's report is still there");
    require(signal_kid(s, SIGKILL) == 0 && reap(s, &st) == s, "3: the stopped child killed and reaped");

    if (failures) {
        printf("std/proc stop report: %d FAILED\n", failures);
        return 1;
    }
    printf("std/proc stop report ok\n");
    return 0;
}
