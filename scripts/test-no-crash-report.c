/* Crash in every way, in every place, and print how each process ended.
 * scripts/test-no-crash-report.sh compares the lines with and without the port
 * of no-crash-report. `plain` clears the port first; `port` requires one. */
#include <mach/mach.h>
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

static const struct { const char *name; int sig; } kinds[] = {
    { "segv", SIGSEGV }, { "abort", SIGABRT }, { "ill", SIGILL }, { "fpe", SIGFPE }, { "trap", SIGTRAP },
};
static const char *const places[] = { "main", "child", "thread" };

static void crash(const char *kind) {
    if (strcmp(kind, "segv") == 0) *(volatile int *)8 = 1;
    if (strcmp(kind, "abort") == 0) abort();
#if defined(__aarch64__)
    if (strcmp(kind, "ill") == 0) __asm__ volatile(".long 0"); /* udf #0 */
    if (strcmp(kind, "trap") == 0) __asm__ volatile("brk #0");
    if (strcmp(kind, "fpe") == 0) raise(SIGFPE); /* a division by zero gives 0 on ARM64 */
#else
    if (strcmp(kind, "ill") == 0) __asm__ volatile("ud2");
    if (strcmp(kind, "trap") == 0) __asm__ volatile("int3");
    if (strcmp(kind, "fpe") == 0) {
        volatile int zero = 0;
        volatile int x = 1 / zero;
        (void)x;
    }
#endif
}

static void *crash_thread(void *kind) {
    crash(kind);
    return NULL;
}

static int wait_for(pid_t pid) {
    int status = 0;
    if (pid < 0 || waitpid(pid, &status, 0) != pid) {
        perror("wait");
        exit(3);
    }
    return status;
}

static int crash_at(char *kind, const char *place) {
    if (strcmp(place, "thread") == 0) {
        pthread_t thread;
        if (pthread_create(&thread, NULL, crash_thread, kind)) return 3;
        pthread_join(thread, NULL);
    } else if (strcmp(place, "child") == 0) {
        pid_t pid = fork();
        if (pid == 0) {
            crash(kind);
            _exit(4);
        }
        int status = wait_for(pid);
        return WIFSIGNALED(status) ? 100 + WTERMSIG(status) : 5;
    } else {
        crash(kind);
    }
    return 4; /* survived */
}

int main(int argc, char **argv) {
    if (argc == 3) return crash_at(argv[1], argv[2]);
    if (argc != 2) return 2;
    if (strcmp(argv[1], "plain") == 0) {
        if (task_set_exception_ports(mach_task_self(), EXC_MASK_CRASH | EXC_MASK_CORPSE_NOTIFY, MACH_PORT_NULL, EXCEPTION_DEFAULT, THREAD_STATE_NONE)) return 2;
    } else {
        exception_mask_t masks[EXC_TYPES_COUNT];
        mach_port_t ports[EXC_TYPES_COUNT];
        exception_behavior_t behaviors[EXC_TYPES_COUNT];
        thread_state_flavor_t flavors[EXC_TYPES_COUNT];
        mach_msg_type_number_t n = EXC_TYPES_COUNT;
        if (task_get_exception_ports(mach_task_self(), EXC_MASK_CRASH, masks, &n, ports, behaviors, flavors) || n == 0 || ports[0] == MACH_PORT_NULL) {
            fprintf(stderr, "FAIL: no crash port in this process\n");
            return 1;
        }
    }
    int bad = 0;
    for (size_t k = 0; k < sizeof(kinds) / sizeof(kinds[0]); k++) {
        for (size_t p = 0; p < sizeof(places) / sizeof(places[0]); p++) {
            pid_t pid = fork();
            if (pid == 0) {
                execl(argv[0], argv[0], kinds[k].name, places[p], (char *)NULL);
                _exit(127);
            }
            int status = wait_for(pid);
            int in_child = strcmp(places[p], "child") == 0;
            int ok = in_child ? WIFEXITED(status) && WEXITSTATUS(status) == 100 + kinds[k].sig
                              : WIFSIGNALED(status) && WTERMSIG(status) == kinds[k].sig;
            if (WIFSIGNALED(status)) printf("%s %s: signal %d\n", kinds[k].name, places[p], WTERMSIG(status));
            else printf("%s %s: exit %d\n", kinds[k].name, places[p], WEXITSTATUS(status));
            if (!ok) {
                bad = 1;
                fprintf(stderr, "FAIL: %s in %s did not end with signal %d\n", kinds[k].name, places[p], kinds[k].sig);
            }
        }
    }
    return bad;
}
