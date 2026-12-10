/* std/proc C glue. `pion_proc_communicate` (shared contract, see its comment
 * in proc_posix.c): pion_proc_communicate(h, in, in_len, timeout_ms,
 * max_bytes, slots, err_buf, err_cap) returns 1 done, 0 timeout (output so
 * far returned), -2 an output stream over `max_bytes` (output so far returned,
 * `err_buf` = std/ioerr FileTooLarge record), -1 error (plain message, no
 * output); it never signals or reaps the child and closes its stdin. */
#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#ifdef __APPLE__
#ifndef _DARWIN_C_SOURCE
#define _DARWIN_C_SOURCE
#endif
#endif

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>

#ifdef __APPLE__
#include <crt_externs.h>
#include <sys/event.h>
#include <sys/sysctl.h>
#endif
#ifdef __linux__
#include <sys/syscall.h>
#ifndef SYS_pidfd_open
#define SYS_pidfd_open 434 /* same number on every Linux architecture */
#endif
#endif

#define PION_PROC_MAX_SLOTS 1024

typedef struct {
    pthread_mutex_t mu;
    int refcnt;
    pid_t pid;
    pid_t pgid;
    int is_pty;
    int stdin_fd;
    int stdout_fd;
    int stderr_fd;
    int pty_fd;
    int reaped;
    int exit_kind; /* 0 = exited, 1 = signaled */
    int exit_code;
    int closed;
} PionProc;

typedef struct {
    uint32_t gen;
    PionProc *proc;
} PionProcSlot;

static pthread_mutex_t g_table_mu = PTHREAD_MUTEX_INITIALIZER;
static PionProcSlot g_slots[PION_PROC_MAX_SLOTS];
static pthread_once_t g_sigpipe_once = PTHREAD_ONCE_INIT;

/* Test hooks: make the next children's setpgid(0, 0) fail with EPERM, and
 * remember the PID of the last child whose spawn failed after fork. */
static volatile int g_test_fail_setpgid = 0;
static volatile pid_t g_test_last_failed_pid = 0;

/* setpgid(0, 0) in a forked child (async-signal-safe), or the injected EPERM. */
static int child_new_group(void) {
    if (g_test_fail_setpgid) {
        errno = EPERM;
        return -1;
    }
    return setpgid(0, 0);
}

#ifndef __linux__
static pthread_mutex_t g_ptsname_mu = PTHREAD_MUTEX_INITIALIZER;
#endif

static void pion_proc_ignore_sigpipe(void) {
    (void)signal(SIGPIPE, SIG_IGN);
}

static void set_err(char *buf, int32_t cap, const char *msg) {
    if (!buf || cap <= 0) return;
    snprintf(buf, (size_t)cap, "%s", msg ? msg : "unknown error");
}

static void set_errno_err(char *buf, int32_t cap, const char *ctx, int err) {
    if (!buf || cap <= 0) return;
    snprintf(buf, (size_t)cap, "%s: %s", ctx, strerror(err));
}

static int set_cloexec(int fd) {
    int flags = fcntl(fd, F_GETFD);
    if (flags < 0) return -1;
    return fcntl(fd, F_SETFD, flags | FD_CLOEXEC);
}

/* Moves `fd` to the lowest free descriptor >= 3 (close-on-exec) when it is
 * 0, 1 or 2, i.e. when the caller had closed a standard stream: a child
 * later dup2()s its own targets onto 0/1/2 in order, and a target already
 * sitting there would be overwritten before it is used. -1 on failure (fd
 * is closed). */
static int fd_above_std(int fd) {
    if (fd > 2) return fd;
    int hi = fcntl(fd, F_DUPFD_CLOEXEC, 3);
    int e = errno;
    close(fd);
    errno = e;
    return hi;
}

static int make_pipe_cloexec(int fds[2]) {
    if (pipe(fds) != 0) return -1;
    if (set_cloexec(fds[0]) != 0 || set_cloexec(fds[1]) != 0 ||
        (fds[0] = fd_above_std(fds[0])) < 0 || (fds[1] = fd_above_std(fds[1])) < 0) {
        int e = errno;
        if (fds[0] >= 0) close(fds[0]);
        if (fds[1] >= 0) close(fds[1]);
        fds[0] = fds[1] = -1;
        errno = e;
        return -1;
    }
    return 0;
}

static char **get_host_environ(void) {
#ifdef __APPLE__
    char ***ep = _NSGetEnviron();
    return ep ? *ep : NULL;
#else
    extern char **environ;
    return environ;
#endif
}

static void *slot_register(PionProc *p) {
    pthread_mutex_lock(&g_table_mu);
    for (uint32_t i = 0; i < PION_PROC_MAX_SLOTS; i++) {
        if (g_slots[i].proc == NULL) {
            g_slots[i].gen++;
            if (g_slots[i].gen == 0) g_slots[i].gen = 1;
            g_slots[i].proc = p;
            uint64_t handle = ((uint64_t)g_slots[i].gen << 16) | (uint64_t)(i + 1u);
            pthread_mutex_unlock(&g_table_mu);
            return (void *)(uintptr_t)handle;
        }
    }
    pthread_mutex_unlock(&g_table_mu);
    return NULL;
}

static PionProc *slot_acquire(void *h) {
    uintptr_t raw = (uintptr_t)h;
    if (raw == 0) return NULL;
    uint32_t idx1 = (uint32_t)(raw & 0xFFFFu);
    uint32_t gen = (uint32_t)((uint64_t)raw >> 16);
    if (idx1 == 0 || idx1 > PION_PROC_MAX_SLOTS) return NULL;
    uint32_t idx = idx1 - 1u;

    pthread_mutex_lock(&g_table_mu);
    PionProc *p = NULL;
    if (g_slots[idx].proc != NULL && g_slots[idx].gen == gen) {
        p = g_slots[idx].proc;
        pthread_mutex_lock(&p->mu);
        p->refcnt++;
        pthread_mutex_unlock(&p->mu);
    }
    pthread_mutex_unlock(&g_table_mu);
    return p;
}

static void proc_release(PionProc *p) {
    if (!p) return;
    pthread_mutex_lock(&p->mu);
    p->refcnt--;
    int last = (p->refcnt == 0);
    pthread_mutex_unlock(&p->mu);
    if (last) {
        pthread_mutex_destroy(&p->mu);
        free(p);
    }
}

static void free_str_vec(char **vec) {
    if (!vec) return;
    for (size_t i = 0; vec[i] != NULL; i++) {
        free(vec[i]);
    }
    free(vec);
}

static int key_matches_list(const char *entry, size_t klen,
                            const char *const *keys, int32_t count) {
    for (int32_t i = 0; i < count; i++) {
        if (keys[i] && strlen(keys[i]) == klen && memcmp(entry, keys[i], klen) == 0) {
            return 1;
        }
    }
    return 0;
}

static char **build_envp(
    const char *const *env_set_keys, const char *const *env_set_vals, int32_t env_set_count,
    const char *const *env_unset_keys, int32_t env_unset_count,
    int32_t clear_env,
    char *err_buf, int32_t err_cap) {

    size_t cap = (size_t)(env_set_count > 0 ? env_set_count : 0) + 64u;
    char **out = (char **)calloc(cap + 1u, sizeof(char *));
    if (!out) {
        set_err(err_buf, err_cap, "out of memory building envp");
        return NULL;
    }
    size_t n = 0;

    if (!clear_env) {
        char **env = get_host_environ();
        if (env) {
            for (size_t i = 0; env[i] != NULL; i++) {
                const char *eq = strchr(env[i], '=');
                size_t klen = eq ? (size_t)(eq - env[i]) : strlen(env[i]);
                if (key_matches_list(env[i], klen, env_unset_keys, env_unset_count)) continue;
                if (key_matches_list(env[i], klen, env_set_keys, env_set_count)) continue;
                if (n >= cap) {
                    size_t ncap = cap * 2u;
                    char **tmp = (char **)realloc(out, (ncap + 1u) * sizeof(char *));
                    if (!tmp) {
                        out[n] = NULL;
                        free_str_vec(out);
                        set_err(err_buf, err_cap, "out of memory growing envp");
                        return NULL;
                    }
                    out = tmp;
                    cap = ncap;
                }
                size_t elen = strlen(env[i]);
                char *dup = (char *)malloc(elen + 1u);
                if (!dup) {
                    out[n] = NULL;
                    free_str_vec(out);
                    set_err(err_buf, err_cap, "out of memory copying env entry");
                    return NULL;
                }
                memcpy(dup, env[i], elen + 1u);
                out[n++] = dup;
            }
        }
    }

    for (int32_t i = 0; i < env_set_count; i++) {
        const char *k = env_set_keys[i] ? env_set_keys[i] : "";
        const char *v = env_set_vals[i] ? env_set_vals[i] : "";
        size_t kl = strlen(k);
        size_t vl = strlen(v);
        if (n >= cap) {
            size_t ncap = cap * 2u;
            char **tmp = (char **)realloc(out, (ncap + 1u) * sizeof(char *));
            if (!tmp) {
                out[n] = NULL;
                free_str_vec(out);
                set_err(err_buf, err_cap, "out of memory growing envp");
                return NULL;
            }
            out = tmp;
            cap = ncap;
        }
        char *kv = (char *)malloc(kl + 1u + vl + 1u);
        if (!kv) {
            out[n] = NULL;
            free_str_vec(out);
            set_err(err_buf, err_cap, "out of memory formatting env entry");
            return NULL;
        }
        memcpy(kv, k, kl);
        kv[kl] = '=';
        memcpy(kv + kl + 1u, v, vl + 1u);
        out[n++] = kv;
    }

    out[n] = NULL;
    return out;
}

static const char *find_env_val(char *const *envp, const char *key) {
    size_t kl = strlen(key);
    for (size_t i = 0; envp && envp[i] != NULL; i++) {
        if (strncmp(envp[i], key, kl) == 0 && envp[i][kl] == '=') {
            return envp[i] + kl + 1u;
        }
    }
    return NULL;
}

static int is_exec_file(const char *path) {
    struct stat st;
    if (stat(path, &st) != 0) return 0;
    if (S_ISDIR(st.st_mode)) return 0;
    return access(path, X_OK) == 0;
}

static char *resolve_exec_path(const char *prog, char *const *envp, int32_t clear_env,
                               char *err_buf, int32_t err_cap) {
    if (!prog || prog[0] == '\0') {
        set_err(err_buf, err_cap, "empty executable name");
        return NULL;
    }
    if (strchr(prog, '/') != NULL) {
        size_t len = strlen(prog);
        char *copy = (char *)malloc(len + 1u);
        if (!copy) {
            set_err(err_buf, err_cap, "out of memory");
            return NULL;
        }
        memcpy(copy, prog, len + 1u);
        return copy;
    }
    const char *path_env = find_env_val(envp, "PATH");
    if (!path_env && !clear_env) {
        path_env = "/usr/bin:/bin";
    }
    if (!path_env || path_env[0] == '\0') {
        snprintf(err_buf, (size_t)err_cap, "executable not found (empty PATH): %s", prog);
        return NULL;
    }
    size_t prog_len = strlen(prog);
    const char *cur = path_env;
    while (1) {
        const char *colon = strchr(cur, ':');
        size_t dlen = colon ? (size_t)(colon - cur) : strlen(cur);
        const char *dir = dlen > 0 ? cur : ".";
        size_t eff_dlen = dlen > 0 ? dlen : 1u;
        char *cand = (char *)malloc(eff_dlen + 1u + prog_len + 1u);
        if (!cand) {
            set_err(err_buf, err_cap, "out of memory");
            return NULL;
        }
        memcpy(cand, dir, eff_dlen);
        cand[eff_dlen] = '/';
        memcpy(cand + eff_dlen + 1u, prog, prog_len + 1u);
        if (is_exec_file(cand)) {
            return cand;
        }
        free(cand);
        if (!colon) break;
        cur = colon + 1;
    }
    snprintf(err_buf, (size_t)err_cap, "executable not found in PATH: %s", prog);
    return NULL;
}

static char **dup_argv(const char *const *argv, int32_t argc, char *err_buf, int32_t err_cap) {
    char **out = (char **)calloc((size_t)argc + 1u, sizeof(char *));
    if (!out) {
        set_err(err_buf, err_cap, "out of memory building argv");
        return NULL;
    }
    for (int32_t i = 0; i < argc; i++) {
        const char *s = argv[i] ? argv[i] : "";
        size_t len = strlen(s);
        char *dup = (char *)malloc(len + 1u);
        if (!dup) {
            free_str_vec(out);
            set_err(err_buf, err_cap, "out of memory copying argv");
            return NULL;
        }
        memcpy(dup, s, len + 1u);
        out[i] = dup;
    }
    out[argc] = NULL;
    return out;
}

static int64_t monotonic_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t)ts.tv_sec * 1000LL + (int64_t)(ts.tv_nsec / 1000000L);
}

static void record_wait_status(PionProc *p, int status) {
    p->reaped = 1;
    if (WIFEXITED(status)) {
        p->exit_kind = 0;
        p->exit_code = WEXITSTATUS(status);
    } else if (WIFSIGNALED(status)) {
        p->exit_kind = 1;
        p->exit_code = WTERMSIG(status);
    } else {
        p->exit_kind = 0;
        p->exit_code = 1;
    }
}

void *pion_proc_spawn(
    const char *const *argv, int32_t argc,
    const char *cwd,
    const char *const *env_set_keys, const char *const *env_set_vals, int32_t env_set_count,
    const char *const *env_unset_keys, int32_t env_unset_count,
    int32_t clear_env,
    int32_t flags,
    char *err_buf, int32_t err_cap) {

    (void)flags; /* piped children always lead their own process group */
    pthread_once(&g_sigpipe_once, pion_proc_ignore_sigpipe);
    if (!argv || argc <= 0) {
        set_err(err_buf, err_cap, "argv must not be empty");
        return NULL;
    }

    char **c_argv = dup_argv(argv, argc, err_buf, err_cap);
    if (!c_argv) return NULL;

    char **c_envp = build_envp(env_set_keys, env_set_vals, env_set_count,
                               env_unset_keys, env_unset_count, clear_env,
                               err_buf, err_cap);
    if (!c_envp) {
        free_str_vec(c_argv);
        return NULL;
    }

    char *exec_path = resolve_exec_path(c_argv[0], c_envp, clear_env, err_buf, err_cap);
    if (!exec_path) {
        free_str_vec(c_envp);
        free_str_vec(c_argv);
        return NULL;
    }

    int in_p[2] = {-1, -1}, out_p[2] = {-1, -1}, err_p[2] = {-1, -1}, ctl_p[2] = {-1, -1};
    if (make_pipe_cloexec(in_p) != 0 || make_pipe_cloexec(out_p) != 0 ||
        make_pipe_cloexec(err_p) != 0 || make_pipe_cloexec(ctl_p) != 0) {
        set_errno_err(err_buf, err_cap, "pipe failed", errno);
        if (in_p[0] >= 0) { close(in_p[0]); close(in_p[1]); }
        if (out_p[0] >= 0) { close(out_p[0]); close(out_p[1]); }
        if (err_p[0] >= 0) { close(err_p[0]); close(err_p[1]); }
        if (ctl_p[0] >= 0) { close(ctl_p[0]); close(ctl_p[1]); }
        free(exec_path);
        free_str_vec(c_envp);
        free_str_vec(c_argv);
        return NULL;
    }

    const char *child_cwd = (cwd && cwd[0] != '\0') ? cwd : NULL;

    pid_t pid = fork();
    if (pid < 0) {
        set_errno_err(err_buf, err_cap, "fork failed", errno);
        close(in_p[0]); close(in_p[1]);
        close(out_p[0]); close(out_p[1]);
        close(err_p[0]); close(err_p[1]);
        close(ctl_p[0]); close(ctl_p[1]);
        free(exec_path);
        free_str_vec(c_envp);
        free_str_vec(c_argv);
        return NULL;
    }

    if (pid == 0) {
        /* Child: strictly async-signal-safe calls only. Only the child moves
         * itself into its new group, and a failure is a spawn error: the
         * parent blocks on ctl_p until execve (close-on-exec EOF) or an
         * errno, so the group exists whenever spawn succeeds. Never also
         * setpgid(pid, pid) from the parent: the two calls race (macOS
         * answers one of them EPERM and can leave the exec'd child in the
         * caller's group), and then kill(0, sig) in the child or
         * signal_tree(-pgid) miss their target. */
        (void)signal(SIGPIPE, SIG_DFL);
        close(in_p[1]);
        close(out_p[0]);
        close(err_p[0]);
        close(ctl_p[0]);
        if (child_new_group() != 0) {
            int e = errno;
            (void)write(ctl_p[1], &e, sizeof(e));
            _exit(127);
        }

        if (dup2(in_p[0], STDIN_FILENO) < 0 ||
            dup2(out_p[1], STDOUT_FILENO) < 0 ||
            dup2(err_p[1], STDERR_FILENO) < 0) {
            int e = errno;
            (void)write(ctl_p[1], &e, sizeof(e));
            _exit(127);
        }
        if (in_p[0] > 2) close(in_p[0]);
        if (out_p[1] > 2) close(out_p[1]);
        if (err_p[1] > 2) close(err_p[1]);

        if (child_cwd && chdir(child_cwd) != 0) {
            int e = errno;
            (void)write(ctl_p[1], &e, sizeof(e));
            _exit(127);
        }

        execve(exec_path, c_argv, c_envp);
        int e = errno;
        (void)write(ctl_p[1], &e, sizeof(e));
        _exit(127);
    }

    /* Parent */
    close(in_p[0]);
    close(out_p[1]);
    close(err_p[1]);
    close(ctl_p[1]);

    free(exec_path);
    free_str_vec(c_envp);
    free_str_vec(c_argv);

    int child_err = 0;
    ssize_t got = 0;
    while (got < (ssize_t)sizeof(child_err)) {
        ssize_t r = read(ctl_p[0], ((char *)&child_err) + got, sizeof(child_err) - (size_t)got);
        if (r < 0) {
            if (errno == EINTR) continue;
            break;
        }
        if (r == 0) break;
        got += r;
    }
    close(ctl_p[0]);

    if (got == (ssize_t)sizeof(child_err)) {
        int st = 0;
        while (waitpid(pid, &st, 0) < 0 && errno == EINTR) {}
        g_test_last_failed_pid = pid;
        close(in_p[1]);
        close(out_p[0]);
        close(err_p[0]);
        set_errno_err(err_buf, err_cap, "spawn failed", child_err);
        return NULL;
    }

    PionProc *p = (PionProc *)calloc(1, sizeof(PionProc));
    if (!p) {
        (void)kill(-pid, SIGKILL);
        int st = 0;
        while (waitpid(pid, &st, 0) < 0 && errno == EINTR) {}
        close(in_p[1]);
        close(out_p[0]);
        close(err_p[0]);
        set_err(err_buf, err_cap, "out of memory");
        return NULL;
    }
    pthread_mutex_init(&p->mu, NULL);
    p->refcnt = 1;
    p->pid = pid;
    p->pgid = pid;
    p->is_pty = 0;
    p->stdin_fd = in_p[1];
    p->stdout_fd = out_p[0];
    p->stderr_fd = err_p[0];
    p->pty_fd = -1;

    void *handle = slot_register(p);
    if (!handle) {
        (void)kill(-pid, SIGKILL);
        int st = 0;
        while (waitpid(pid, &st, 0) < 0 && errno == EINTR) {}
        close(in_p[1]);
        close(out_p[0]);
        close(err_p[0]);
        pthread_mutex_destroy(&p->mu);
        free(p);
        set_err(err_buf, err_cap, "too many active child processes");
        return NULL;
    }
    return handle;
}

/* ---- Standard stream redirection (`Stdio`) ------------------------------
 * kind: 0 = inherit, 1 = null device, 2 = file (stdin reads it; stdout /
 * stderr create or truncate it), 3 = append (stdout / stderr; stdin reads).
 * Targets are opened in the parent with O_CLOEXEC so a bad path is a clean
 * error before fork; the child dup2()s them onto 0/1/2. -1 = inherit. */
#define PION_STDIO_INHERIT 0
#define PION_STDIO_NULL 1
#define PION_STDIO_FILE 2
#define PION_STDIO_APPEND 3

typedef struct {
    int fd[3];
} PionStdio;

static void stdio_close(PionStdio *s) {
    for (int i = 0; i < 3; i++) {
        if (s->fd[i] >= 0) close(s->fd[i]);
        s->fd[i] = -1;
    }
}

/* `detached`: a detached child never shares our streams (inherit -> null). */
static int stdio_open(PionStdio *s, const int32_t kinds[3], const char *const paths[3],
                      int detached, char *err_buf, int32_t err_cap) {
    static const char *const names[3] = {"stdin", "stdout", "stderr"};
    for (int i = 0; i < 3; i++) s->fd[i] = -1;
    for (int i = 0; i < 3; i++) {
        int32_t kind = kinds[i];
        if (kind == PION_STDIO_INHERIT && detached) kind = PION_STDIO_NULL;
        if (kind == PION_STDIO_INHERIT) continue;
        const char *path = "/dev/null";
        int flags = (i == 0) ? O_RDONLY : O_WRONLY;
        if (kind == PION_STDIO_FILE || kind == PION_STDIO_APPEND) {
            path = paths[i];
            if (!path || path[0] == '\0') {
                snprintf(err_buf, (size_t)err_cap, "%s redirect: empty path", names[i]);
                stdio_close(s);
                return 0;
            }
            if (i > 0) flags |= O_CREAT | (kind == PION_STDIO_APPEND ? O_APPEND : O_TRUNC);
        } else if (kind != PION_STDIO_NULL) {
            snprintf(err_buf, (size_t)err_cap, "%s redirect: invalid kind %d", names[i], (int)kind);
            stdio_close(s);
            return 0;
        }
        int fd;
        do {
            fd = open(path, flags | O_CLOEXEC | O_NOCTTY, 0666);
        } while (fd < 0 && errno == EINTR);
        if (fd >= 0) fd = fd_above_std(fd);
        if (fd < 0) {
            int e = errno;
            snprintf(err_buf, (size_t)err_cap, "%s redirect: open %s failed: %s", names[i], path, strerror(e));
            stdio_close(s);
            return 0;
        }
        s->fd[i] = fd;
    }
    return 1;
}

/* Child side (async-signal-safe): dup2 the redirect targets onto 0/1/2. */
static int stdio_apply_child(const PionStdio *s) {
    /* Every target is >= 3 (fd_above_std): no dup2 overwrites another. */
    for (int i = 0; i < 3; i++) {
        if (s->fd[i] >= 0 && dup2(s->fd[i], i) < 0) return -1;
    }
    return 0;
}

static int read_child_errno(int fd, int *child_err) {
    ssize_t got = 0;
    while (got < (ssize_t)sizeof(*child_err)) {
        ssize_t r = read(fd, ((char *)child_err) + got, sizeof(*child_err) - (size_t)got);
        if (r < 0) {
            if (errno == EINTR) continue;
            break;
        }
        if (r == 0) break;
        got += r;
    }
    return got == (ssize_t)sizeof(*child_err);
}

/* Inherit mode: the child shares the caller's stdin/stdout/stderr (no pipes;
 * each may be redirected to a file or the null device) and stays in the
 * caller's process group, so a terminal's Ctrl+C reaches both and a
 * foreground child may read the terminal; signal_tree() then signals the
 * child's PID only (pgid = 0). flags & 1 (`new_process_group`): the child
 * leads a new process group and signal_tree() signals that group. */
void *pion_proc_spawn_inherit(
    const char *const *argv, int32_t argc,
    const char *cwd,
    const char *const *env_set_keys, const char *const *env_set_vals, int32_t env_set_count,
    const char *const *env_unset_keys, int32_t env_unset_count,
    int32_t clear_env,
    int32_t flags,
    int32_t in_kind, const char *in_path,
    int32_t out_kind, const char *out_path,
    int32_t err_kind, const char *err_path,
    char *err_buf, int32_t err_cap) {

    if (!argv || argc <= 0) {
        set_err(err_buf, err_cap, "argv must not be empty");
        return NULL;
    }
    const int32_t kinds[3] = {in_kind, out_kind, err_kind};
    const char *const paths[3] = {in_path, out_path, err_path};
    PionStdio sio;
    if (!stdio_open(&sio, kinds, paths, 0, err_buf, err_cap)) return NULL;
    int new_group = (flags & 1) != 0;

    char **c_argv = dup_argv(argv, argc, err_buf, err_cap);
    if (!c_argv) {
        stdio_close(&sio);
        return NULL;
    }

    char **c_envp = build_envp(env_set_keys, env_set_vals, env_set_count,
                               env_unset_keys, env_unset_count, clear_env,
                               err_buf, err_cap);
    if (!c_envp) {
        free_str_vec(c_argv);
        stdio_close(&sio);
        return NULL;
    }

    char *exec_path = resolve_exec_path(c_argv[0], c_envp, clear_env, err_buf, err_cap);
    if (!exec_path) {
        free_str_vec(c_envp);
        free_str_vec(c_argv);
        stdio_close(&sio);
        return NULL;
    }

    int ctl_p[2] = {-1, -1};
    if (make_pipe_cloexec(ctl_p) != 0) {
        set_errno_err(err_buf, err_cap, "pipe failed", errno);
        free(exec_path);
        free_str_vec(c_envp);
        free_str_vec(c_argv);
        stdio_close(&sio);
        return NULL;
    }

    const char *child_cwd = (cwd && cwd[0] != '\0') ? cwd : NULL;

    pid_t pid = fork();
    if (pid < 0) {
        set_errno_err(err_buf, err_cap, "fork failed", errno);
        close(ctl_p[0]); close(ctl_p[1]);
        free(exec_path);
        free_str_vec(c_envp);
        free_str_vec(c_argv);
        stdio_close(&sio);
        return NULL;
    }

    if (pid == 0) {
        /* Child: strictly async-signal-safe calls only. execve() resets
         * caught signals (e.g. std/os termination handlers) to SIG_DFL. */
        (void)signal(SIGPIPE, SIG_DFL);
        close(ctl_p[0]);
        /* new_group: only the child calls setpgid (see pion_proc_spawn). */
        if ((new_group && child_new_group() != 0) ||
            stdio_apply_child(&sio) != 0 ||
            (child_cwd && chdir(child_cwd) != 0)) {
            int e = errno;
            (void)write(ctl_p[1], &e, sizeof(e));
            _exit(127);
        }
        execve(exec_path, c_argv, c_envp);
        int e = errno;
        (void)write(ctl_p[1], &e, sizeof(e));
        _exit(127);
    }

    /* Parent */
    close(ctl_p[1]);
    stdio_close(&sio);
    free(exec_path);
    free_str_vec(c_envp);
    free_str_vec(c_argv);

    int child_err = 0;
    int failed = read_child_errno(ctl_p[0], &child_err);
    close(ctl_p[0]);

    if (failed) {
        int st = 0;
        while (waitpid(pid, &st, 0) < 0 && errno == EINTR) {}
        g_test_last_failed_pid = pid;
        set_errno_err(err_buf, err_cap, "spawn failed", child_err);
        return NULL;
    }

    PionProc *p = (PionProc *)calloc(1, sizeof(PionProc));
    if (!p) {
        (void)kill(new_group ? -pid : pid, SIGKILL); /* the child's whole new group */
        int st = 0;
        while (waitpid(pid, &st, 0) < 0 && errno == EINTR) {}
        set_err(err_buf, err_cap, "out of memory");
        return NULL;
    }
    pthread_mutex_init(&p->mu, NULL);
    p->refcnt = 1;
    p->pid = pid;
    p->pgid = new_group ? pid : 0;
    p->is_pty = 0;
    p->stdin_fd = -1;
    p->stdout_fd = -1;
    p->stderr_fd = -1;
    p->pty_fd = -1;

    void *handle = slot_register(p);
    if (!handle) {
        (void)kill(new_group ? -pid : pid, SIGKILL); /* the child's whole new group */
        int st = 0;
        while (waitpid(pid, &st, 0) < 0 && errno == EINTR) {}
        pthread_mutex_destroy(&p->mu);
        free(p);
        set_err(err_buf, err_cap, "too many active child processes");
        return NULL;
    }
    return handle;
}

void *pion_proc_pty_spawn(
    const char *const *argv, int32_t argc,
    int32_t cols, int32_t rows,
    const char *cwd,
    const char *const *env_set_keys, const char *const *env_set_vals, int32_t env_set_count,
    const char *const *env_unset_keys, int32_t env_unset_count,
    int32_t clear_env,
    char *err_buf, int32_t err_cap) {

    pthread_once(&g_sigpipe_once, pion_proc_ignore_sigpipe);
    if (!argv || argc <= 0) {
        set_err(err_buf, err_cap, "argv must not be empty");
        return NULL;
    }
    if (cols <= 0 || rows <= 0 || cols > 65535 || rows > 65535) {
        set_err(err_buf, err_cap, "pty cols and rows must be > 0");
        return NULL;
    }

    char **c_argv = dup_argv(argv, argc, err_buf, err_cap);
    if (!c_argv) return NULL;

    char **c_envp = build_envp(env_set_keys, env_set_vals, env_set_count,
                               env_unset_keys, env_unset_count, clear_env,
                               err_buf, err_cap);
    if (!c_envp) {
        free_str_vec(c_argv);
        return NULL;
    }

    char *exec_path = resolve_exec_path(c_argv[0], c_envp, clear_env, err_buf, err_cap);
    if (!exec_path) {
        free_str_vec(c_envp);
        free_str_vec(c_argv);
        return NULL;
    }

    int master = posix_openpt(O_RDWR | O_NOCTTY);
    if (master < 0) {
        set_errno_err(err_buf, err_cap, "posix_openpt failed", errno);
        free(exec_path);
        free_str_vec(c_envp);
        free_str_vec(c_argv);
        return NULL;
    }
    if (set_cloexec(master) != 0 || grantpt(master) != 0 || unlockpt(master) != 0) {
        set_errno_err(err_buf, err_cap, "pty setup failed", errno);
        close(master);
        free(exec_path);
        free_str_vec(c_envp);
        free_str_vec(c_argv);
        return NULL;
    }

    char slave_path[256];
#ifdef __linux__
    if (ptsname_r(master, slave_path, sizeof(slave_path)) != 0) {
        set_errno_err(err_buf, err_cap, "ptsname_r failed", errno);
        close(master);
        free(exec_path);
        free_str_vec(c_envp);
        free_str_vec(c_argv);
        return NULL;
    }
#else
    pthread_mutex_lock(&g_ptsname_mu);
    const char *pts = ptsname(master);
    if (!pts) {
        int e = errno;
        pthread_mutex_unlock(&g_ptsname_mu);
        set_errno_err(err_buf, err_cap, "ptsname failed", e);
        close(master);
        free(exec_path);
        free_str_vec(c_envp);
        free_str_vec(c_argv);
        return NULL;
    }
    snprintf(slave_path, sizeof(slave_path), "%s", pts);
    pthread_mutex_unlock(&g_ptsname_mu);
#endif

    struct winsize ws;
    memset(&ws, 0, sizeof(ws));
    ws.ws_col = (unsigned short)cols;
    ws.ws_row = (unsigned short)rows;
    (void)ioctl(master, TIOCSWINSZ, &ws);

    int ctl_p[2] = {-1, -1};
    if (make_pipe_cloexec(ctl_p) != 0) {
        set_errno_err(err_buf, err_cap, "pipe failed", errno);
        close(master);
        free(exec_path);
        free_str_vec(c_envp);
        free_str_vec(c_argv);
        return NULL;
    }

    const char *child_cwd = (cwd && cwd[0] != '\0') ? cwd : NULL;

    pid_t pid = fork();
    if (pid < 0) {
        set_errno_err(err_buf, err_cap, "fork failed", errno);
        close(ctl_p[0]); close(ctl_p[1]);
        close(master);
        free(exec_path);
        free_str_vec(c_envp);
        free_str_vec(c_argv);
        return NULL;
    }

    if (pid == 0) {
        /* Child: strictly async-signal-safe calls only. A new terminal
         * session starts with the keyboard signals live: SIGINT / SIGQUIT
         * that the caller inherited as ignored (e.g. run as `cmd &` from a
         * non-interactive shell) go back to the default, as tmux / expect
         * do, so Ctrl+C on the PTY reaches the program. */
        (void)signal(SIGPIPE, SIG_DFL);
        (void)signal(SIGINT, SIG_DFL);
        (void)signal(SIGQUIT, SIG_DFL);
        close(ctl_p[0]);
        close(master);

        if (setsid() < 0) {
            int e = errno;
            (void)write(ctl_p[1], &e, sizeof(e));
            _exit(127);
        }
        int slave = open(slave_path, O_RDWR);
        if (slave < 0) {
            int e = errno;
            (void)write(ctl_p[1], &e, sizeof(e));
            _exit(127);
        }
        /* The PTY becomes our controlling terminal (Linux / macOS take it
         * on open already: then TIOCSCTTY may fail, harmlessly). Without
         * it Ctrl+C on the PTY would reach nobody: a spawn error. The check
         * uses tcgetpgrp (async-signal-safe, unlike tcgetsid): only on our
         * controlling terminal is the foreground group our new group. */
        if (ioctl(slave, TIOCSCTTY, 0) != 0) {
            int e = errno;
            if (tcgetpgrp(slave) != getpid()) {
                (void)write(ctl_p[1], &e, sizeof(e));
                _exit(127);
            }
        }
        (void)ioctl(slave, TIOCSWINSZ, &ws);
        if (dup2(slave, STDIN_FILENO) < 0 ||
            dup2(slave, STDOUT_FILENO) < 0 ||
            dup2(slave, STDERR_FILENO) < 0) {
            int e = errno;
            (void)write(ctl_p[1], &e, sizeof(e));
            _exit(127);
        }
        if (slave > 2) close(slave);

        if (child_cwd && chdir(child_cwd) != 0) {
            int e = errno;
            (void)write(ctl_p[1], &e, sizeof(e));
            _exit(127);
        }

        execve(exec_path, c_argv, c_envp);
        int e = errno;
        (void)write(ctl_p[1], &e, sizeof(e));
        _exit(127);
    }

    /* Parent */
    close(ctl_p[1]);
    free(exec_path);
    free_str_vec(c_envp);
    free_str_vec(c_argv);

    int child_err = 0;
    ssize_t got = 0;
    while (got < (ssize_t)sizeof(child_err)) {
        ssize_t r = read(ctl_p[0], ((char *)&child_err) + got, sizeof(child_err) - (size_t)got);
        if (r < 0) {
            if (errno == EINTR) continue;
            break;
        }
        if (r == 0) break;
        got += r;
    }
    close(ctl_p[0]);

    if (got == (ssize_t)sizeof(child_err)) {
        int st = 0;
        while (waitpid(pid, &st, 0) < 0 && errno == EINTR) {}
        close(master);
        set_errno_err(err_buf, err_cap, "pty_spawn failed", child_err);
        return NULL;
    }

    PionProc *p = (PionProc *)calloc(1, sizeof(PionProc));
    if (!p) {
        (void)kill(-pid, SIGKILL);
        int st = 0;
        while (waitpid(pid, &st, 0) < 0 && errno == EINTR) {}
        close(master);
        set_err(err_buf, err_cap, "out of memory");
        return NULL;
    }
    pthread_mutex_init(&p->mu, NULL);
    p->refcnt = 1;
    p->pid = pid;
    p->pgid = pid;
    p->is_pty = 1;
    p->stdin_fd = -1;
    p->stdout_fd = -1;
    p->stderr_fd = -1;
    p->pty_fd = master;

    void *handle = slot_register(p);
    if (!handle) {
        (void)kill(-pid, SIGKILL);
        int st = 0;
        while (waitpid(pid, &st, 0) < 0 && errno == EINTR) {}
        close(master);
        pthread_mutex_destroy(&p->mu);
        free(p);
        set_err(err_buf, err_cap, "too many active child processes");
        return NULL;
    }
    return handle;
}

int32_t pion_proc_pid(void *h) {
    PionProc *p = slot_acquire(h);
    if (!p) return -1;
    int32_t pid = (int32_t)p->pid;
    proc_release(p);
    return pid;
}

int32_t pion_proc_read(void *h, int32_t stream, uint8_t *buf, int32_t max_bytes,
                       int32_t timeout_ms, char *err_buf, int32_t err_cap) {
    if (!buf || max_bytes <= 0) {
        set_err(err_buf, err_cap, "max_bytes must be > 0");
        return -2;
    }
    PionProc *p = slot_acquire(h);
    if (!p) {
        set_err(err_buf, err_cap, "process handle is closed");
        return -2;
    }

    pthread_mutex_lock(&p->mu);
    int fd = -1;
    int is_pty = p->is_pty;
    if (is_pty) {
        fd = p->pty_fd;
    } else if (stream == 0) {
        fd = p->stdout_fd;
    } else if (stream == 1) {
        fd = p->stderr_fd;
    }
    pthread_mutex_unlock(&p->mu);

    if (fd < 0) {
        proc_release(p);
        return 0; /* EOF on closed stream */
    }

    int64_t deadline = timeout_ms > 0 ? (monotonic_ms() + (int64_t)timeout_ms) : 0;

    while (1) {
        if (timeout_ms >= 0) {
            int rem = 0;
            if (timeout_ms > 0) {
                int64_t left = deadline - monotonic_ms();
                if (left <= 0) {
                    proc_release(p);
                    return -1; /* Timeout */
                }
                rem = left > (int64_t)INT_MAX ? INT_MAX : (int)left;
            }
            struct pollfd pfd;
            pfd.fd = fd;
            pfd.events = POLLIN;
            pfd.revents = 0;
            int pr = poll(&pfd, 1, rem);
            if (pr < 0) {
                if (errno == EINTR) continue;
                set_errno_err(err_buf, err_cap, "poll failed", errno);
                proc_release(p);
                return -2;
            }
            if (pr == 0) {
                proc_release(p);
                return -1; /* Timeout */
            }
            if (!(pfd.revents & POLLIN) && (pfd.revents & (POLLHUP | POLLERR | POLLNVAL))) {
                proc_release(p);
                return 0; /* EOF */
            }
        }

        ssize_t n = read(fd, buf, (size_t)max_bytes);
        if (n < 0) {
            if (errno == EINTR) continue;
            if (is_pty && errno == EIO) {
                proc_release(p);
                return 0; /* Linux PTY slave closed -> clean EOF */
            }
            if (errno == EAGAIN || errno == EWOULDBLOCK) {
                if (timeout_ms == 0) {
                    proc_release(p);
                    return -1;
                }
                continue;
            }
            set_errno_err(err_buf, err_cap, "read failed", errno);
            proc_release(p);
            return -2;
        }
        proc_release(p);
        return (int32_t)n;
    }
}

int32_t pion_proc_write(void *h, const uint8_t *buf, int32_t len,
                        char *err_buf, int32_t err_cap) {
    pthread_once(&g_sigpipe_once, pion_proc_ignore_sigpipe);
    if (len < 0) {
        set_err(err_buf, err_cap, "negative write length");
        return -1;
    }
    if (len == 0) return 0;
    if (!buf) {
        set_err(err_buf, err_cap, "null write buffer");
        return -1;
    }

    PionProc *p = slot_acquire(h);
    if (!p) {
        set_err(err_buf, err_cap, "process handle is closed");
        return -1;
    }

    pthread_mutex_lock(&p->mu);
    int fd = p->is_pty ? p->pty_fd : p->stdin_fd;
    pthread_mutex_unlock(&p->mu);

    if (fd < 0) {
        set_err(err_buf, err_cap, "stdin is closed");
        proc_release(p);
        return -1;
    }

    while (1) {
        ssize_t n = write(fd, buf, (size_t)len);
        if (n < 0) {
            if (errno == EINTR) continue;
            set_errno_err(err_buf, err_cap, "write failed", errno);
            proc_release(p);
            return -1;
        }
        proc_release(p);
        return (int32_t)n;
    }
}

void pion_proc_close_stdin(void *h) {
    PionProc *p = slot_acquire(h);
    if (!p) return;
    pthread_mutex_lock(&p->mu);
    int fd = p->stdin_fd;
    p->stdin_fd = -1;
    pthread_mutex_unlock(&p->mu);
    if (fd >= 0) close(fd);
    proc_release(p);
}

int32_t pion_proc_pty_resize(void *h, int32_t cols, int32_t rows,
                             char *err_buf, int32_t err_cap) {
    if (cols <= 0 || rows <= 0 || cols > 65535 || rows > 65535) {
        set_err(err_buf, err_cap, "pty cols and rows must be > 0");
        return -1;
    }
    PionProc *p = slot_acquire(h);
    if (!p) {
        set_err(err_buf, err_cap, "pty handle is closed");
        return -1;
    }
    pthread_mutex_lock(&p->mu);
    int fd = p->is_pty ? p->pty_fd : -1;
    pthread_mutex_unlock(&p->mu);
    if (fd < 0) {
        set_err(err_buf, err_cap, "pty is closed");
        proc_release(p);
        return -1;
    }
    struct winsize ws;
    memset(&ws, 0, sizeof(ws));
    ws.ws_col = (unsigned short)cols;
    ws.ws_row = (unsigned short)rows;
    if (ioctl(fd, TIOCSWINSZ, &ws) != 0) {
        set_errno_err(err_buf, err_cap, "TIOCSWINSZ failed", errno);
        proc_release(p);
        return -1;
    }
    proc_release(p);
    return 0;
}

int32_t pion_proc_wait(void *h, int32_t block, int32_t *out_kind, int32_t *out_code,
                       char *err_buf, int32_t err_cap) {
    PionProc *p = slot_acquire(h);
    if (!p) {
        set_err(err_buf, err_cap, "process handle is closed");
        return -1;
    }

    pthread_mutex_lock(&p->mu);
    if (p->reaped) {
        if (out_kind) *out_kind = p->exit_kind;
        if (out_code) *out_code = p->exit_code;
        pthread_mutex_unlock(&p->mu);
        proc_release(p);
        return 1;
    }
    pid_t pid = p->pid;
    pthread_mutex_unlock(&p->mu);

    int status = 0;
    pid_t r;
    do {
        r = waitpid(pid, &status, block ? 0 : WNOHANG);
    } while (r < 0 && errno == EINTR);

    if (r == 0) {
        proc_release(p);
        return 0; /* still running */
    }
    if (r < 0) {
        /* Could have been reaped concurrently by another thread */
        pthread_mutex_lock(&p->mu);
        if (p->reaped) {
            if (out_kind) *out_kind = p->exit_kind;
            if (out_code) *out_code = p->exit_code;
            pthread_mutex_unlock(&p->mu);
            proc_release(p);
            return 1;
        }
        pthread_mutex_unlock(&p->mu);
        set_errno_err(err_buf, err_cap, "waitpid failed", errno);
        proc_release(p);
        return -1;
    }

    pthread_mutex_lock(&p->mu);
    if (!p->reaped) {
        record_wait_status(p, status);
    }
    if (out_kind) *out_kind = p->exit_kind;
    if (out_code) *out_code = p->exit_code;
    pthread_mutex_unlock(&p->mu);
    proc_release(p);
    return 1;
}

int32_t pion_proc_signal_tree(void *h, int32_t force, char *err_buf, int32_t err_cap) {
    PionProc *p = slot_acquire(h);
    if (!p) {
        return 0; /* already closed */
    }
    pthread_mutex_lock(&p->mu);
    int reaped = p->reaped;
    pid_t pgid = p->pgid;
    pid_t pid = p->pid;
    pthread_mutex_unlock(&p->mu);

    /* pgid == 0: inherit-mode child sharing the caller's group -> PID only. */
    pid_t target = pgid > 0 ? -pgid : pid;
    if (reaped || target == 0) {
        proc_release(p);
        return 0;
    }
    int sig = force ? SIGKILL : SIGTERM;
    if (kill(target, sig) != 0) {
        if (errno != ESRCH) {
            set_errno_err(err_buf, err_cap, pgid > 0 ? "kill process group failed" : "kill child failed", errno);
            proc_release(p);
            return -1;
        }
    }
    proc_release(p);
    return 0;
}

void pion_proc_close(void *h) {
    uintptr_t raw = (uintptr_t)h;
    if (raw == 0) return;
    uint32_t idx1 = (uint32_t)(raw & 0xFFFFu);
    uint32_t gen = (uint32_t)((uint64_t)raw >> 16);
    if (idx1 == 0 || idx1 > PION_PROC_MAX_SLOTS) return;
    uint32_t idx = idx1 - 1u;

    pthread_mutex_lock(&g_table_mu);
    PionProc *p = NULL;
    if (g_slots[idx].proc != NULL && g_slots[idx].gen == gen) {
        p = g_slots[idx].proc;
        g_slots[idx].proc = NULL;
        g_slots[idx].gen++;
        if (g_slots[idx].gen == 0) g_slots[idx].gen = 1;
    }
    pthread_mutex_unlock(&g_table_mu);
    if (!p) return; /* idempotent */

    pthread_mutex_lock(&p->mu);
    int in_fd = p->stdin_fd; p->stdin_fd = -1;
    int out_fd = p->stdout_fd; p->stdout_fd = -1;
    int err_fd = p->stderr_fd; p->stderr_fd = -1;
    int pty_fd = p->pty_fd; p->pty_fd = -1;
    int reaped = p->reaped;
    pid_t pid = p->pid;
    p->closed = 1;
    pthread_mutex_unlock(&p->mu);

    if (in_fd >= 0) close(in_fd);
    if (out_fd >= 0) close(out_fd);
    if (err_fd >= 0) close(err_fd);
    if (pty_fd >= 0) close(pty_fd);

    if (!reaped && pid > 0) {
        int st = 0;
        pid_t r = waitpid(pid, &st, WNOHANG);
        if (r == pid) {
            pthread_mutex_lock(&p->mu);
            if (!p->reaped) record_wait_status(p, st);
            pthread_mutex_unlock(&p->mu);
        }
    }

    proc_release(p);
}

/* ---- exec_replace: replace this process image -------------------------
 * Flushes stdio, applies cwd / redirections / new process group, resets
 * SIGPIPE to the default and execve()s. Returns only on failure, after
 * undoing every change it made (cwd, standard fds, SIGPIPE disposition). */
int32_t pion_proc_exec_replace(
    const char *const *argv, int32_t argc,
    const char *cwd,
    const char *const *env_set_keys, const char *const *env_set_vals, int32_t env_set_count,
    const char *const *env_unset_keys, int32_t env_unset_count,
    int32_t clear_env,
    int32_t flags,
    int32_t in_kind, const char *in_path,
    int32_t out_kind, const char *out_path,
    int32_t err_kind, const char *err_path,
    char *err_buf, int32_t err_cap) {

    if (!argv || argc <= 0) {
        set_err(err_buf, err_cap, "argv must not be empty");
        return -1;
    }
    const int32_t kinds[3] = {in_kind, out_kind, err_kind};
    const char *const paths[3] = {in_path, out_path, err_path};
    PionStdio sio;
    if (!stdio_open(&sio, kinds, paths, 0, err_buf, err_cap)) return -1;

    char **c_argv = dup_argv(argv, argc, err_buf, err_cap);
    char **c_envp = c_argv ? build_envp(env_set_keys, env_set_vals, env_set_count,
                                        env_unset_keys, env_unset_count, clear_env,
                                        err_buf, err_cap)
                           : NULL;
    char *exec_path = c_envp ? resolve_exec_path(c_argv[0], c_envp, clear_env, err_buf, err_cap) : NULL;
    if (!exec_path) {
        free_str_vec(c_envp);
        free_str_vec(c_argv);
        stdio_close(&sio);
        return -1;
    }

    int saved_cwd = -1;
    int saved_std[3] = {-1, -1, -1};
    int std_was_closed[3] = {0, 0, 0};
    struct sigaction old_pipe;
    int have_old_pipe = 0;
    pid_t old_pgid = -1;
    int e = 0;
    const char *what = "execve failed";

    (void)fflush(NULL);
    if (cwd && cwd[0] != '\0') {
        /* Without a way back, do not move: a failure must leave the cwd. */
        saved_cwd = open(".", O_RDONLY | O_CLOEXEC);
        if (saved_cwd < 0) {
            e = errno;
            what = "exec: cannot save the current directory";
            goto undo;
        }
        if (chdir(cwd) != 0) {
            e = errno;
            what = "exec: chdir failed";
            goto undo;
        }
    }
    for (int i = 0; i < 3; i++) {
        if (sio.fd[i] < 0) continue; /* sio.fd[i] >= 3 (fd_above_std) */
        saved_std[i] = fcntl(i, F_DUPFD_CLOEXEC, 3);
        if (saved_std[i] < 0) {
            if (errno != EBADF) {
                e = errno;
                what = "exec: saving a standard stream failed";
                goto undo;
            }
            std_was_closed[i] = 1;
        }
        if (dup2(sio.fd[i], i) < 0) {
            e = errno;
            what = "exec: redirect failed";
            goto undo;
        }
    }
    if (flags & 1) {
        pid_t before = getpgrp();
        if (before != getpid()) {
            if (setpgid(0, 0) != 0) {
                e = errno;
                what = "exec: setpgid failed";
                goto undo;
            }
            old_pgid = before;
        }
    }
    {
        struct sigaction dfl;
        memset(&dfl, 0, sizeof(dfl));
        dfl.sa_handler = SIG_DFL;
        sigemptyset(&dfl.sa_mask);
        have_old_pipe = sigaction(SIGPIPE, &dfl, &old_pipe) == 0;
    }
    execve(exec_path, c_argv, c_envp);
    e = errno;

undo:
    if (have_old_pipe) (void)sigaction(SIGPIPE, &old_pipe, NULL);
    if (old_pgid > 0) (void)setpgid(0, old_pgid);
    for (int i = 0; i < 3; i++) {
        if (saved_std[i] >= 0) {
            (void)dup2(saved_std[i], i);
            close(saved_std[i]);
        } else if (std_was_closed[i]) {
            close(i);
        }
    }
    if (saved_cwd >= 0) {
        (void)fchdir(saved_cwd);
        close(saved_cwd);
    }
    stdio_close(&sio);
    free(exec_path);
    free_str_vec(c_envp);
    free_str_vec(c_argv);
    set_errno_err(err_buf, err_cap, what, e);
    return -1;
}

/* ---- Detached spawn ----------------------------------------------------
 * Double fork: the intermediate child calls setsid() (new session, no
 * controlling terminal) and forks the real child, reports its PID and
 * exits at once, so the detached process is re-parented to init / launchd
 * immediately and never becomes our zombie. Standard streams default to
 * /dev/null. Records on the close-on-exec control pipe: {0, pid} from the
 * intermediate child, {1, errno} from a failing grandchild. */
int32_t pion_proc_spawn_detached(
    const char *const *argv, int32_t argc,
    const char *cwd,
    const char *const *env_set_keys, const char *const *env_set_vals, int32_t env_set_count,
    const char *const *env_unset_keys, int32_t env_unset_count,
    int32_t clear_env,
    int32_t flags,
    int32_t in_kind, const char *in_path,
    int32_t out_kind, const char *out_path,
    int32_t err_kind, const char *err_path,
    char *err_buf, int32_t err_cap) {

    (void)flags; /* always a new session (and so a new process group) */
    if (!argv || argc <= 0) {
        set_err(err_buf, err_cap, "argv must not be empty");
        return -1;
    }
    const int32_t kinds[3] = {in_kind, out_kind, err_kind};
    const char *const paths[3] = {in_path, out_path, err_path};
    PionStdio sio;
    if (!stdio_open(&sio, kinds, paths, 1, err_buf, err_cap)) return -1;

    char **c_argv = dup_argv(argv, argc, err_buf, err_cap);
    char **c_envp = c_argv ? build_envp(env_set_keys, env_set_vals, env_set_count,
                                        env_unset_keys, env_unset_count, clear_env,
                                        err_buf, err_cap)
                           : NULL;
    char *exec_path = c_envp ? resolve_exec_path(c_argv[0], c_envp, clear_env, err_buf, err_cap) : NULL;
    int ctl_p[2] = {-1, -1};
    if (exec_path && make_pipe_cloexec(ctl_p) != 0) {
        set_errno_err(err_buf, err_cap, "pipe failed", errno);
        free(exec_path);
        exec_path = NULL;
    }
    if (!exec_path) {
        free_str_vec(c_envp);
        free_str_vec(c_argv);
        stdio_close(&sio);
        return -1;
    }
    const char *child_cwd = (cwd && cwd[0] != '\0') ? cwd : NULL;

    pid_t mid = fork();
    if (mid == 0) {
        /* Intermediate child: async-signal-safe calls only. */
        close(ctl_p[0]);
        int32_t rec[2] = {1, 0};
        if (setsid() < 0) {
            rec[1] = errno;
            (void)write(ctl_p[1], rec, sizeof(rec));
            _exit(127);
        }
        pid_t pid = fork();
        if (pid == 0) {
            sigset_t none;
            sigemptyset(&none);
            (void)sigprocmask(SIG_SETMASK, &none, NULL);
            (void)signal(SIGPIPE, SIG_DFL);
            (void)signal(SIGHUP, SIG_DFL);
            if (stdio_apply_child(&sio) != 0 ||
                (child_cwd && chdir(child_cwd) != 0)) {
                rec[1] = errno;
                (void)write(ctl_p[1], rec, sizeof(rec));
                _exit(127);
            }
            execve(exec_path, c_argv, c_envp);
            rec[1] = errno;
            (void)write(ctl_p[1], rec, sizeof(rec));
            _exit(127);
        }
        if (pid < 0) {
            rec[1] = errno;
        } else {
            rec[0] = 0;
            rec[1] = (int32_t)pid;
        }
        (void)write(ctl_p[1], rec, sizeof(rec));
        _exit(pid < 0 ? 127 : 0);
    }
    int fork_err = errno;
    close(ctl_p[1]);
    stdio_close(&sio);
    free(exec_path);
    free_str_vec(c_envp);
    free_str_vec(c_argv);
    if (mid < 0) {
        close(ctl_p[0]);
        set_errno_err(err_buf, err_cap, "fork failed", fork_err);
        return -1;
    }
    int st = 0;
    while (waitpid(mid, &st, 0) < 0 && errno == EINTR) {}

    /* EOF once the intermediate child exited and the grandchild exec'd (or
     * exited): the write ends are close-on-exec. */
    int32_t pid = -1;
    int child_err = 0;
    for (;;) {
        int32_t rec[2];
        ssize_t got = 0;
        while (got < (ssize_t)sizeof(rec)) {
            ssize_t r = read(ctl_p[0], (char *)rec + got, sizeof(rec) - (size_t)got);
            if (r < 0 && errno == EINTR) continue;
            if (r <= 0) break;
            got += r;
        }
        if (got != (ssize_t)sizeof(rec)) break;
        if (rec[0] == 0) pid = rec[1];
        else if (child_err == 0) child_err = rec[1] ? rec[1] : EIO;
    }
    close(ctl_p[0]);
    if (child_err != 0 || pid <= 0) {
        set_errno_err(err_buf, err_cap, "spawn_detached failed", child_err ? child_err : EIO);
        return -1;
    }
    return pid;
}

/* ---- PID operations ---------------------------------------------------- */

int32_t pion_proc_pid_signal(int32_t pid, int32_t sig, char *err_buf, int32_t err_cap) {
    if (pid <= 0) {
        set_err(err_buf, err_cap, "pid must be > 0");
        return -1;
    }
    if (sig < 0 || sig > 64) {
        snprintf(err_buf, (size_t)err_cap, "invalid signal %d", (int)sig);
        return -1;
    }
    if (kill((pid_t)pid, sig) != 0) {
        char ctx[64];
        snprintf(ctx, sizeof(ctx), "kill(%d, %d) failed", (int)pid, (int)sig);
        set_errno_err(err_buf, err_cap, ctx, errno);
        return -1;
    }
    return 0;
}

/* 1 when `pid` is a zombie (exited, not reaped by its parent yet). */
static int is_zombie(pid_t pid) {
#if defined(__linux__)
    char path[64];
    snprintf(path, sizeof(path), "/proc/%d/stat", (int)pid);
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return 0;
    char buf[512];
    ssize_t n = read(fd, buf, sizeof(buf) - 1);
    close(fd);
    if (n <= 0) return 0;
    buf[n] = '\0';
    /* "pid (comm) S ...": comm may hold ')' and spaces, so use the last ')'. */
    char *rp = strrchr(buf, ')');
    return rp && rp[1] == ' ' && (rp[2] == 'Z' || rp[2] == 'X');
#elif defined(__APPLE__)
    int mib[4] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, (int)pid};
    struct kinfo_proc kp;
    size_t len = sizeof(kp);
    memset(&kp, 0, sizeof(kp));
    if (sysctl(mib, 4, &kp, &len, NULL, 0) != 0 || len == 0) return 0;
    return kp.kp_proc.p_stat == SZOMB;
#else
    (void)pid;
    return 0;
#endif
}

/* 1 when `pid` exists and has not exited. EPERM (exists, owned by someone
 * else) counts as alive. A zombie (exited, not reaped yet) is dead; for a
 * child of ours waitid(WNOWAIT) sees that without consuming its status. */
int32_t pion_proc_pid_alive(int32_t pid) {
    if (pid <= 0) return 0;
    siginfo_t si;
    memset(&si, 0, sizeof(si));
    if (waitid(P_PID, (id_t)pid, &si, WEXITED | WNOHANG | WNOWAIT) == 0 && si.si_pid == (pid_t)pid) {
        return 0;
    }
    if (kill((pid_t)pid, 0) != 0 && errno != EPERM) return 0;
    return is_zombie((pid_t)pid) ? 0 : 1;
}

/* Kernel exit notification for `pid` (not necessarily our child): Linux
 * a pidfd (readable once the process exited), Apple a kqueue holding an
 * EVFILT_PROC / NOTE_EXIT registration. Returns the fd, -2 when the
 * process is already gone, -1 when the kernel offers neither (old kernel,
 * seccomp): the caller then polls. */
static int exit_notifier(pid_t pid) {
#if defined(__linux__)
    long fd = syscall(SYS_pidfd_open, (long)pid, 0L); /* O_CLOEXEC by default */
    if (fd >= 0) return (int)fd;
    return errno == ESRCH ? -2 : -1;
#elif defined(__APPLE__)
    int kq = kqueue();
    if (kq < 0) return -1;
    (void)set_cloexec(kq);
    struct kevent ev;
    EV_SET(&ev, (uintptr_t)pid, EVFILT_PROC, EV_ADD | EV_ONESHOT, NOTE_EXIT, 0, NULL);
    if (kevent(kq, &ev, 1, NULL, 0, NULL) != 0) {
        int e = errno;
        close(kq);
        return e == ESRCH ? -2 : -1;
    }
    return kq;
#else
    (void)pid;
    return -1;
#endif
}

/* 1 when the notifier fired, 0 at the deadline, -1 on error. */
static int wait_notifier(int fd, int32_t timeout_ms, int64_t deadline) {
    for (;;) {
        int wait_ms = -1;
        if (timeout_ms > 0) {
            int64_t left = deadline - monotonic_ms();
            if (left <= 0) return 0;
            wait_ms = left > INT_MAX ? INT_MAX : (int)left;
        }
#if defined(__APPLE__)
        struct kevent out;
        struct timespec ts = {wait_ms / 1000, (long)(wait_ms % 1000) * 1000000L};
        int n = kevent(fd, NULL, 0, &out, 1, wait_ms < 0 ? NULL : &ts);
#else
        struct pollfd pfd;
        pfd.fd = fd;
        pfd.events = POLLIN;
        pfd.revents = 0;
        int n = poll(&pfd, 1, wait_ms);
#endif
        if (n > 0) return 1;
        if (n == 0) return 0;
        if (errno != EINTR) return -1;
    }
}

/* 1 = gone, 0 = still alive at the deadline (timeout_ms < 0: no deadline).
 * Blocks on the kernel's exit notification (Linux pidfd_open + poll, Apple
 * kqueue EVFILT_PROC NOTE_EXIT); where neither exists it polls pid_alive
 * with a backoff from 1 ms to 20 ms. */
int32_t pion_proc_pid_wait_exit(int32_t pid, int32_t timeout_ms, char *err_buf, int32_t err_cap) {
    if (pid <= 0) {
        set_err(err_buf, err_cap, "pid must be > 0");
        return -1;
    }
    if (!pion_proc_pid_alive(pid)) return 1;
    if (timeout_ms == 0) return 0;
    int64_t deadline = timeout_ms > 0 ? monotonic_ms() + timeout_ms : 0;
    int nfd = exit_notifier((pid_t)pid);
    if (nfd >= 0) {
        int r = wait_notifier(nfd, timeout_ms, deadline);
        int e = errno;
        close(nfd);
        if (r < 0) {
            set_errno_err(err_buf, err_cap, "waiting for process exit failed", e);
            return -1;
        }
        if (r == 0) return 0;
    }
    /* After the notification (NOTE_EXIT can fire a moment before the
     * process is visible as a zombie) or without one: poll until pid_alive
     * agrees, so `1` always implies pid_alive() == 0. */
    if (!pion_proc_pid_alive(pid)) return 1;
    long step_ms = nfd >= 0 || nfd == -2 ? 0 : 1;
    for (;;) {
        long nap = step_ms;
        if (timeout_ms > 0) {
            int64_t left = deadline - monotonic_ms();
            if (left <= 0) return 0;
            if (left < nap) nap = (long)left;
        }
        struct timespec ts = {nap / 1000, nap > 0 ? (nap % 1000) * 1000000L : 100000L};
        while (nanosleep(&ts, &ts) != 0 && errno == EINTR) {}
        if (!pion_proc_pid_alive(pid)) return 1;
        step_ms = step_ms == 0 ? 1 : (step_ms < 20 ? step_ms * 2 : step_ms);
    }
}

int32_t pion_proc_parent_pid(void) {
    return (int32_t)getppid();
}

/* ---- look_path ----------------------------------------------------------
 * The absolute path `spawn` would execute for `name` under the current
 * environment (`PATH`, `/usr/bin:/bin` when unset). A name holding `/` is
 * checked as is. Relative results are made absolute against the cwd. */
static char *absolutize(char *path, char *err_buf, int32_t err_cap) {
    if (path[0] == '/') return path;
    size_t cap = 256;
    char *cwd = NULL;
    for (;;) {
        cwd = (char *)malloc(cap);
        if (!cwd) break;
        if (getcwd(cwd, cap)) break;
        int e = errno;
        free(cwd);
        cwd = NULL;
        if (e != ERANGE || cap >= (1u << 20)) {
            set_errno_err(err_buf, err_cap, "getcwd failed", e);
            free(path);
            return NULL;
        }
        cap *= 2;
    }
    if (!cwd) {
        set_err(err_buf, err_cap, "out of memory");
        free(path);
        return NULL;
    }
    const char *rel = path;
    while (rel[0] == '.' && rel[1] == '/') rel += 2;
    size_t cl = strlen(cwd), rl = strlen(rel);
    char *out = (char *)malloc(cl + 1u + rl + 1u);
    if (out) {
        memcpy(out, cwd, cl);
        size_t n = cl;
        if (n == 0 || out[n - 1] != '/') out[n++] = '/';
        memcpy(out + n, rel, rl + 1u);
    } else {
        set_err(err_buf, err_cap, "out of memory");
    }
    free(cwd);
    free(path);
    return out;
}

char *pion_proc_look_path(const char *name, int32_t name_len, char *err_buf, int32_t err_cap) {
    if (!name || name_len <= 0 || strlen(name) != (size_t)name_len) {
        set_err(err_buf, err_cap, "look_path: name must be non-empty and NUL-free");
        return NULL;
    }
    if (strchr(name, '/') != NULL) {
        struct stat st;
        if (stat(name, &st) != 0) {
            snprintf(err_buf, (size_t)err_cap, "look_path: %s: %s", name, strerror(errno));
            return NULL;
        }
        if (S_ISDIR(st.st_mode)) {
            snprintf(err_buf, (size_t)err_cap, "look_path: %s: is a directory", name);
            return NULL;
        }
        if (access(name, X_OK) != 0) {
            snprintf(err_buf, (size_t)err_cap, "look_path: %s: not executable", name);
            return NULL;
        }
        size_t n = strlen(name);
        char *copy = (char *)malloc(n + 1u);
        if (!copy) {
            set_err(err_buf, err_cap, "out of memory");
            return NULL;
        }
        memcpy(copy, name, n + 1u);
        return absolutize(copy, err_buf, err_cap);
    }
    char *found = resolve_exec_path(name, get_host_environ(), 0, err_buf, err_cap);
    return found ? absolutize(found, err_buf, err_cap) : NULL;
}

/* Test hooks (not part of the Pion API). `_set_sigint_ignored`: set SIGINT
 * to SIG_IGN (1) or SIG_DFL (0), returning 1 when it was ignored before.
 * `_job_limit_flags`: Windows only (-1 here). */
int32_t pion_proc_test_set_sigint_ignored(int32_t ignore) {
    struct sigaction sa, old;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = ignore ? SIG_IGN : SIG_DFL;
    sigemptyset(&sa.sa_mask);
    if (sigaction(SIGINT, &sa, &old) != 0) return -1;
    return old.sa_handler == SIG_IGN ? 1 : 0;
}

int32_t pion_proc_test_job_limit_flags(void *h) {
    (void)h;
    return -1;
}

/* Test hook (not part of the Pion API): close(fd), like a daemon that shed
 * its standard streams. */
int32_t pion_proc_test_close_fd(int32_t fd) {
    return close(fd) == 0 ? 0 : -1;
}

/* Test hooks (not part of the Pion API): `on != 0` makes the setpgid(0, 0)
 * of every following child fail with EPERM (`0` restores it);
 * `_last_failed_pid`: the PID of the last child whose spawn failed after
 * fork (already reaped). */
int32_t pion_proc_test_fail_setpgid(int32_t on) {
    g_test_fail_setpgid = on != 0;
    return 0;
}

int32_t pion_proc_test_last_failed_pid(void) {
    return (int32_t)g_test_last_failed_pid;
}

/* Test hook (not part of the Pion API): this process's process group. */
int32_t pion_proc_test_getpgid(void) {
    return (int32_t)getpgid(0);
}

/* One growing output buffer of `pion_proc_communicate`. */
typedef struct {
    uint8_t *data;
    size_t len;
    size_t cap;
} PionCommBuf;

static int comm_buf_reserve(PionCommBuf *b, size_t extra) {
    if (extra > SIZE_MAX - b->len) return 0;
    if (b->len + extra <= b->cap) return 1;
    size_t ncap = b->cap ? b->cap : 65536;
    while (ncap < b->len + extra) {
        if (ncap > SIZE_MAX / 2) return 0;
        ncap *= 2;
    }
    uint8_t *nd = (uint8_t *)realloc(b->data, ncap);
    if (!nd) return 0;
    b->data = nd;
    b->cap = ncap;
    return 1;
}

/* Bytes to ask for next: 64 KiB, or the room left under `max_bytes` plus
 * one byte (to see the limit crossed), computed without overflow for any
 * `max_bytes` up to INT64_MAX (the caller stops once len > max_bytes). */
static size_t comm_want(const PionCommBuf *b, int64_t max_bytes) {
    if (max_bytes < 0) return 65536;
    int64_t room = max_bytes - (int64_t)b->len;
    if (room < 0) return 1;
    return room >= 65536 ? 65536 : (size_t)room + 1;
}

static void comm_close_stdin(PionProc *p) {
    pthread_mutex_lock(&p->mu);
    int fd = p->stdin_fd;
    p->stdin_fd = -1;
    pthread_mutex_unlock(&p->mu);
    if (fd >= 0) close(fd);
}

/* `pion_proc_communicate` contract (POSIX and Windows alike):
 *   pion_proc_communicate(h, in, in_len, timeout_ms, max_bytes, slots, err_buf, err_cap)
 * Writes `in` to the child's stdin while reading its stdout and stderr in one
 * multiplexed wait (POSIX: poll(); Windows: overlapped I/O on all three
 * pipes) until both outputs reach EOF and all of `in` is written or the child
 * stopped reading stdin (a broken pipe is not an error), or `timeout_ms`
 * passes (< 0: no limit). Each round starts at most one read or write per
 * stream and checks the deadline, so no wait outlives it and no stream
 * starves another. `max_bytes` (< 0: no limit) caps each output stream.
 * Results go to `slots` (40 bytes): stdout pointer and length at +0 / +8,
 * stderr at +16 / +24 (malloc'd, free with `pion_proc_free_buf`; NULL when
 * empty), stdin bytes accepted at +32. stdin is closed on every return;
 * stdout / stderr stay open; the child is never signaled or waited for. A
 * missing output handle (not a pipe) counts as EOF. Return codes:
 *    1  done: both outputs at EOF, input written or refused;
 *    0  PION_PROC_COMM_TIMEOUT: the deadline passed; output so far returned
 *       (including one last non-blocking read per open output stream);
 *   -2  PION_PROC_COMM_TOO_LARGE: an output stream exceeded `max_bytes`
 *       (POSIX reads at most one byte past it, Windows at most one buffer);
 *       `err_buf` holds a `std/ioerr` record (kind FileTooLarge, code 0,
 *       message naming the stream and the limit); output so far returned;
 *   -1  error: `err_buf` holds the message (a plain C string); nothing is
 *       allocated in `slots` except the stdin count. */
#define PION_PROC_COMM_TIMEOUT 0
#define PION_PROC_COMM_TOO_LARGE (-2)
/* = PION_IOERR_FILE_TOO_LARGE in std/ioerr/csrc/pion_ioerr.h (ErrorKind order). */
#define PION_PROC_IOERR_FILE_TOO_LARGE 22

static void comm_too_large(char *err_buf, int32_t err_cap, int stream, int64_t max_bytes) {
    if (!err_buf || err_cap < 17) return;
    int64_t kind = PION_PROC_IOERR_FILE_TOO_LARGE, code = 0;
    memcpy(err_buf, &kind, 8);
    memcpy(err_buf + 8, &code, 8);
    snprintf(err_buf + 16, (size_t)(err_cap - 16), "child %s exceeded the %lld-byte limit",
             stream == 0 ? "stdout" : "stderr", (long long)max_bytes);
}

/* The one place an output read is done and accounted (main loop and the
 * final drain alike): reads at most `comm_want` bytes from `fd` into `b`,
 * marks EOF, and applies `max_bytes` to `*rc` (1 or timeout -> too large).
 * Returns 0, or -1 for a read error / out of memory (message in err_buf). */
static int comm_read_once(int fd, PionCommBuf *b, int *done, int64_t max_bytes, int stream,
                          int *rc, int *too_large, char *err_buf, int32_t err_cap) {
    size_t want = comm_want(b, max_bytes);
    if (!comm_buf_reserve(b, want)) {
        set_err(err_buf, err_cap, "out of memory");
        return -1;
    }
    ssize_t r = read(fd, b->data + b->len, want);
    if (r < 0) {
        if (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) return 0;
        set_errno_err(err_buf, err_cap, "read failed", errno);
        return -1;
    }
    if (r == 0) {
        *done = 1;
        return 0;
    }
    b->len += (size_t)r;
    if (max_bytes >= 0 && (int64_t)b->len > max_bytes && (*rc == 1 || *rc == PION_PROC_COMM_TIMEOUT)) {
        *too_large = stream;
        *rc = PION_PROC_COMM_TOO_LARGE;
    }
    return 0;
}

int32_t pion_proc_communicate(void *h, const uint8_t *in, int64_t in_len, int32_t timeout_ms,
                              int64_t max_bytes, void *slots, char *err_buf, int32_t err_cap) {
    pthread_once(&g_sigpipe_once, pion_proc_ignore_sigpipe);
    if (!slots || in_len < 0 || (in_len > 0 && !in)) {
        set_err(err_buf, err_cap, "invalid communicate arguments");
        return -1;
    }
    memset(slots, 0, 40);
    PionProc *p = slot_acquire(h);
    if (!p) {
        set_err(err_buf, err_cap, "process handle is closed");
        return -1;
    }
    pthread_mutex_lock(&p->mu);
    int is_pty = p->is_pty;
    int in_fd = p->stdin_fd;
    int fds[2] = { p->stdout_fd, p->stderr_fd };
    pthread_mutex_unlock(&p->mu);
    if (is_pty) {
        set_err(err_buf, err_cap, "communicate does not apply to a PTY child");
        proc_release(p);
        return -1;
    }
    PionCommBuf bufs[2];
    memset(bufs, 0, sizeof(bufs));
    int done[2] = { fds[0] < 0, fds[1] < 0 };
    int64_t off = 0;
    if (in_fd >= 0 && in_len == 0) {
        comm_close_stdin(p);
        in_fd = -1;
    }
    int64_t deadline = timeout_ms >= 0 ? monotonic_ms() + (int64_t)timeout_ms : 0;
    int rc = 1;
    int too_large = -1;
    while (rc == 1 && (!done[0] || !done[1] || in_fd >= 0)) {
        struct pollfd pf[3];
        int map[3];
        int n = 0;
        for (int s = 0; s < 2; s++) {
            if (!done[s]) {
                pf[n].fd = fds[s];
                pf[n].events = POLLIN;
                pf[n].revents = 0;
                map[n++] = s;
            }
        }
        if (in_fd >= 0) {
            pf[n].fd = in_fd;
            pf[n].events = POLLOUT;
            pf[n].revents = 0;
            map[n++] = 2;
        }
        int wait = -1;
        if (timeout_ms >= 0) {
            int64_t left = deadline - monotonic_ms();
            if (left <= 0) {
                rc = PION_PROC_COMM_TIMEOUT;
                break;
            }
            wait = left > (int64_t)INT_MAX ? INT_MAX : (int)left;
        }
        int pr = poll(pf, (nfds_t)n, wait);
        if (pr < 0) {
            if (errno == EINTR) continue;
            set_errno_err(err_buf, err_cap, "poll failed", errno);
            rc = -1;
            break;
        }
        if (pr == 0) {
            rc = PION_PROC_COMM_TIMEOUT;
            break;
        }
        for (int i = 0; i < n && rc == 1; i++) {
            short ev = pf[i].revents;
            if (!ev) continue;
            int s = map[i];
            if (s == 2) {
                if (ev & (POLLERR | POLLHUP | POLLNVAL)) {
                    comm_close_stdin(p); /* the child stopped reading stdin */
                    in_fd = -1;
                    continue;
                }
                int64_t left = in_len - off;
                size_t chunk = left > (int64_t)PIPE_BUF ? (size_t)PIPE_BUF : (size_t)left;
                ssize_t w = write(in_fd, in + off, chunk);
                if (w < 0) {
                    if (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) continue;
                    comm_close_stdin(p); /* EPIPE: the child closed stdin */
                    in_fd = -1;
                    continue;
                }
                off += (int64_t)w;
                if (off >= in_len) {
                    comm_close_stdin(p);
                    in_fd = -1;
                }
                continue;
            }
            if (comm_read_once(fds[s], &bufs[s], &done[s], max_bytes, s, &rc, &too_large, err_buf, err_cap) < 0) {
                rc = -1;
            }
        }
    }
    if (rc == PION_PROC_COMM_TIMEOUT) {
        /* What is already in the pipes: one non-blocking read per open stream. */
        for (int s = 0; s < 2 && rc != -1; s++) {
            if (done[s]) continue;
            struct pollfd q;
            q.fd = fds[s];
            q.events = POLLIN;
            q.revents = 0;
            if (poll(&q, 1, 0) <= 0 || !(q.revents & (POLLIN | POLLHUP))) continue;
            if (comm_read_once(fds[s], &bufs[s], &done[s], max_bytes, s, &rc, &too_large, err_buf, err_cap) < 0) {
                rc = -1;
            }
        }
    }
    if (in_fd >= 0) comm_close_stdin(p);
    proc_release(p);
    memcpy((uint8_t *)slots + 32, &off, 8);
    if (rc == -1) {
        free(bufs[0].data);
        free(bufs[1].data);
        return -1;
    }
    if (rc == PION_PROC_COMM_TOO_LARGE) comm_too_large(err_buf, err_cap, too_large, max_bytes);
    for (int s = 0; s < 2; s++) {
        if (bufs[s].len == 0) { /* empty output: NULL, as the contract says */
            free(bufs[s].data);
            bufs[s].data = NULL;
        }
    }
    uint8_t *ptrs[2] = { bufs[0].data, bufs[1].data };
    int64_t lens[2] = { (int64_t)bufs[0].len, (int64_t)bufs[1].len };
    memcpy((uint8_t *)slots, &ptrs[0], sizeof(void *));
    memcpy((uint8_t *)slots + 8, &lens[0], 8);
    memcpy((uint8_t *)slots + 16, &ptrs[1], sizeof(void *));
    memcpy((uint8_t *)slots + 24, &lens[1], 8);
    return rc;
}

void pion_proc_free_buf(void *buf) {
    free(buf);
}

int32_t pion_proc_is_windows(void) {
    return 0;
}
