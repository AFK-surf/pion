/* no-crash-report <command> [args]: run a command whose tests crash on purpose
 * without macOS writing a report for each crash (scripts/test-runtime.sh).
 *
 * The runtime tests abort about 100 children per run, and the system's crash
 * reporter spends 36-49 CPU s on them, on 3 cores that the bootstrap needs.
 * The kernel asks a task's exception port about a crash before it asks the
 * reporter. This program holds such a port, answers at once, and the crash goes
 * on as usual: same signal, same wait status. Only <command> and its children
 * inherit the port; no system service is touched.
 *
 * Without a port the command runs all the same, after one line on stderr. */
#include <errno.h>
#include <mach/mach.h>
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

#define CRASH_MASK (EXC_MASK_CRASH | EXC_MASK_CORPSE_NOTIFY)

static mach_port_t g_port;
static volatile sig_atomic_t g_child;

static void *answer_crashes(void *arg) {
    for (;;) {
        union { mach_msg_header_t head; char space[8192]; } msg;
        memset(&msg.head, 0, sizeof(msg.head));
        if (mach_msg(&msg.head, MACH_RCV_MSG, 0, sizeof(msg), g_port, 0, MACH_PORT_NULL) != MACH_MSG_SUCCESS) continue;
        struct { mach_msg_header_t head; NDR_record_t ndr; kern_return_t code; } reply;
        memset(&reply, 0, sizeof(reply));
        reply.head.msgh_bits = MACH_MSGH_BITS(MACH_MSGH_BITS_REMOTE(msg.head.msgh_bits), 0);
        reply.head.msgh_remote_port = msg.head.msgh_remote_port;
        reply.head.msgh_size = sizeof(reply);
        reply.head.msgh_id = msg.head.msgh_id + 100;
        reply.ndr = NDR_record;
        reply.code = KERN_SUCCESS;
        mach_msg(&reply.head, MACH_SEND_MSG, sizeof(reply), 0, MACH_PORT_NULL, 0, MACH_PORT_NULL);
        msg.head.msgh_remote_port = MACH_PORT_NULL; /* the reply used it up */
        mach_msg_destroy(&msg.head);
    }
    return arg;
}

static void pass_on(int sig) {
    if (g_child > 0) kill((pid_t)g_child, sig);
}

static const char *open_port(void) {
    mach_port_t self = mach_task_self();
    pthread_t thread;
#ifdef PION_TEST_NO_PORT
    return "test build";
#endif
    if (mach_port_allocate(self, MACH_PORT_RIGHT_RECEIVE, &g_port)) return "mach_port_allocate";
    if (mach_port_insert_right(self, g_port, g_port, MACH_MSG_TYPE_MAKE_SEND)) return "mach_port_insert_right";
    if (pthread_create(&thread, NULL, answer_crashes, NULL)) return "pthread_create";
    if (task_set_exception_ports(self, CRASH_MASK, g_port, (exception_behavior_t)(EXCEPTION_DEFAULT | MACH_EXCEPTION_CODES), THREAD_STATE_NONE)) {
        return "task_set_exception_ports";
    }
    return NULL;
}

int main(int argc, char **argv) {
    if (argc < 2) {
        fprintf(stderr, "usage: no-crash-report <command> [args]\n");
        return 2;
    }
    const char *failed = open_port();
    if (failed) {
        fprintf(stderr, "[INFO] no-crash-report: %s failed; running without it\n", failed);
        execvp(argv[1], argv + 1);
        perror(argv[1]);
        return 127;
    }
    signal(SIGINT, pass_on);
    signal(SIGTERM, pass_on);
    signal(SIGHUP, pass_on);
    sigset_t hold, before;
    sigemptyset(&hold);
    sigaddset(&hold, SIGINT);
    sigaddset(&hold, SIGTERM);
    sigaddset(&hold, SIGHUP);
    sigprocmask(SIG_BLOCK, &hold, &before); /* until g_child is known */
    pid_t pid = fork();
    if (pid < 0) {
        perror("no-crash-report: fork");
        return 126;
    }
    if (pid == 0) {
        signal(SIGINT, SIG_DFL);
        signal(SIGTERM, SIG_DFL);
        signal(SIGHUP, SIG_DFL);
        sigprocmask(SIG_SETMASK, &before, NULL);
        execvp(argv[1], argv + 1);
        perror(argv[1]);
        _exit(127);
    }
    g_child = pid;
    sigprocmask(SIG_SETMASK, &before, NULL);
    int status = 0;
    while (waitpid(pid, &status, 0) != pid) {
        if (errno != EINTR) return 126;
    }
    if (WIFEXITED(status)) return WEXITSTATUS(status);
    /* End as the command did. A port in a dying task cannot answer: drop it first. */
    task_set_exception_ports(mach_task_self(), CRASH_MASK, MACH_PORT_NULL, EXCEPTION_DEFAULT, THREAD_STATE_NONE);
    signal(WTERMSIG(status), SIG_DFL);
    raise(WTERMSIG(status));
    return 128 + WTERMSIG(status);
}
