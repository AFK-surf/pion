/* launch N PROGRAM ARGS...: runs PROGRAM N times (stdio on /dev/null) and
 * prints `mean_us min_us max_rss_kib median_rss_kib median_us` (fork + exec + wait4,
 * nothing else in the loop). The median is the number to read: with
 * transparent huge pages on, a few runs of a program that maps a large
 * anonymous region get a 2 MiB page and the maximum jumps by 2 MiB. Every
 * run must exit with status 0: one that does not (or a program that cannot
 * be started, 127) fails the whole measurement — a failed run is never a
 * sample. */
#define _GNU_SOURCE
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/resource.h>
#include <sys/time.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

static double now_us(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec * 1e6 + t.tv_nsec / 1e3;
}

static int cmp_double(const void *a, const void *b) {
    double x = *(const double *)a, y = *(const double *)b;
    return (x > y) - (x < y);
}

static int cmp_long(const void *a, const void *b) {
    long x = *(const long *)a, y = *(const long *)b;
    return (x > y) - (x < y);
}

int main(int argc, char **argv) {
    if (argc < 3) {
        fprintf(stderr, "usage: launch N PROGRAM ARGS...\n");
        return 2;
    }
    int n = atoi(argv[1]);
    if (n < 1) {
        fprintf(stderr, "launch: N must be at least 1\n");
        return 2;
    }
    int null = open("/dev/null", O_RDWR);
    double total = 0, min = 1e18;
    long max_rss = 0;
    long *rsss = calloc(n, sizeof(long));
    double *dts = calloc(n, sizeof(double));
    for (int i = 0; i < n; i++) {
        double t0 = now_us();
        pid_t pid = fork();
        if (pid == 0) {
            dup2(null, 0);
            dup2(null, 1);
            dup2(null, 2);
            execv(argv[2], argv + 2);
            _exit(127);
        }
        int st;
        struct rusage ru;
        wait4(pid, &st, 0, &ru);
        double dt = now_us() - t0;
        total += dt;
        if (dt < min) min = dt;
        dts[i] = dt;
#ifdef __APPLE__
        long rss = ru.ru_maxrss / 1024;
#else
        long rss = ru.ru_maxrss;
#endif
        if (rss > max_rss) max_rss = rss;
        rsss[i] = rss;
        if (!WIFEXITED(st) || WEXITSTATUS(st) != 0) {
            if (WIFEXITED(st))
                fprintf(stderr, "launch: run %d exited with status %d\n", i, WEXITSTATUS(st));
            else
                fprintf(stderr, "launch: run %d did not exit normally\n", i);
            return 1;
        }
    }
    qsort(rsss, n, sizeof(long), cmp_long);
    qsort(dts, n, sizeof(double), cmp_double);
    printf("%.1f %.1f %ld %ld %.1f\n", total / n, min, max_rss, rsss[n / 2], dts[n / 2]);
    return 0;
}
