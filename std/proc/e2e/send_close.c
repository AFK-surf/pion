/* Standalone Linux regression. From the repository root, build with
 * clang -O1 -g -pthread -Istd/ioerr/csrc -fsanitize=thread \
 *   std/proc/e2e/send_close.c -lutil -o <temporary-output>
 * and repeat with -fsanitize=address,undefined. Include the implementation
 * to synchronize on actual acquisitions, without sleeps or production hooks. */
#include "../csrc/proc_posix.c"
#include <dirent.h>
#include <pty.h>
#include <stdatomic.h>

#define CHECK(x) do { if (!(x)) { fprintf(stderr, "line %d: %s\n", __LINE__, #x); abort(); } } while (0)

static int64_t handle;
static atomic_int stop;

static int fd_count(void) {
    DIR *d = opendir("/proc/self/fd");
    CHECK(d);
    int n = 0;
    while (readdir(d)) n++;
    closedir(d);
    return n;
}

static void *churn(void *arg) {
    (void)arg;
    do {
        int a[2];
        CHECK(pipe2(a, O_NONBLOCK | O_CLOEXEC) == 0);
        char marker = 0;
        CHECK(write(a[1], "Q", 1) == 1);
        CHECK(read(a[0], &marker, 1) == 1 && marker == 'Q');
        CHECK(read(a[0], &marker, 1) < 0 && errno == EAGAIN);
        CHECK(close(a[0]) == 0 && close(a[1]) == 0);
    } while (!atomic_load(&stop));
    return NULL;
}

enum { READ_FOREVER, READ_TIMED, WRITE, WAIT, RESIZE, CHURN };

static void *worker(void *arg) {
    char err[256] = {0};
    uint8_t c;
    switch ((intptr_t)arg) {
    case READ_FOREVER:
    case READ_TIMED:
        CHECK(pion_proc_read(handle, 0, &c, 1, arg ? 60000 : -1, err, sizeof err) == 0);
        break;
    case WRITE: {
        static uint8_t pad[1 << 20];
        int n = pion_proc_write(handle, pad, sizeof pad, err, sizeof err);
        CHECK(n < 0 || (n > 0 && n < (int)sizeof pad));
        break;
    }
    case WAIT: {
        int k, code;
        CHECK(pion_proc_wait(handle, 1, &k, &code, err, sizeof err) == 1);
        CHECK(k == 0 && code == 23);
        break;
    }
    case RESIZE:
        while (pion_proc_pty_resize(handle, 90, 30, err, sizeof err) == 0) sched_yield();
        break;
    }
    return NULL;
}

#ifndef SEND_CLOSE_ROUNDS
#define SEND_CLOSE_ROUNDS 100
#endif

int main(void) {
    alarm(90);
    int base = fd_count();
    for (int i = 0; i < SEND_CLOSE_ROUNDS; i++) {
        /* Keep both peers alive in the parent. Only cancellation can wake
         * the blocked streams. The real child exits after close returns. */
        int a[2], b[2], gate[2];
        CHECK(pipe(gate) == 0);
        pid_t pid = fork();
        CHECK(pid >= 0);
        if (!pid) {
            close(gate[1]);
            char c;
            while (read(gate[0], &c, 1) < 0 && errno == EINTR) {}
            _exit(23);
        }
        close(gate[0]);
        PionProc *p = calloc(1, sizeof *p);
        CHECK(p);
        pthread_mutex_init(&p->mu, NULL);
        p->pid = pid;
        p->refcnt = 1;
        p->is_pty = i % 2;
        p->stdin_fd = p->stdout_fd = p->stderr_fd = p->pty_fd = -1;
        if (p->is_pty) {
            CHECK(openpty(&p->pty_fd, &a[0], NULL, NULL, NULL) == 0);
            struct termios t;
            CHECK(tcgetattr(a[0], &t) == 0);
            cfmakeraw(&t);
            CHECK(tcsetattr(a[0], TCSANOW, &t) == 0);
        } else {
            CHECK(pipe(a) == 0 && pipe(b) == 0);
            p->stdin_fd = a[1];
            p->stdout_fd = b[0];
        }
        handle = slot_register(p);
        CHECK(handle);
        pthread_t threads[CHURN + 1];
        atomic_store(&stop, 0);
        CHECK(!pthread_create(&threads[CHURN], NULL, churn, NULL));
        for (intptr_t j = 0; j <= WAIT; j++) {
            CHECK(!pthread_create(&threads[j], NULL, worker, (void *)j));
        }
        for (;;) {
            pthread_mutex_lock(&p->mu);
            int ready = p->readers == 2 && p->writers == 1 && p->refcnt == 5;
            pthread_mutex_unlock(&p->mu);
            if (ready) break;
            sched_yield();
        }
        CHECK(!pthread_create(&threads[RESIZE], NULL, worker, (void *)RESIZE));
        pion_proc_close_stdin(handle);
        if (!(i % 2)) pthread_join(threads[WRITE], NULL);
        pion_proc_close(handle);
        close(gate[1]);
        for (int j = 0; j <= RESIZE; j++) {
            if (j != WRITE || i % 2) pthread_join(threads[j], NULL);
        }
        atomic_store(&stop, 1);
        pthread_join(threads[CHURN], NULL);
        close(a[0]);
        if (!(i % 2)) close(b[1]);
        CHECK(fd_count() == base);
    }
    printf("%d rounds passed, fd delta 0\n", SEND_CLOSE_ROUNDS);
}
