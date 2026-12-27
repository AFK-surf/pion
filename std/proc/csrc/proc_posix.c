/* std/proc C glue. `pion_proc_communicate` (shared contract, see its comment
 * in proc_posix.c): pion_proc_communicate(h, in, in_len, timeout_ms,
 * max_bytes, slots, err_buf, err_cap) returns 1 done, 0 timeout (output so
 * far returned), -2 an output stream over `max_bytes` (output so far returned,
 * `err_buf` = std/ioerr FileTooLarge record), -1 error (an ioerr record, no
 * output; -1 and -2 are told apart by the return code, not the record); it closes
 * the child's stdin and neither signals nor reaps the child, except with
 * kill_group_on_reap: then, once the child exits during the call, what is
 * left of its group is killed and the child reaped (reap_now), and the call goes
 * on reading the outputs to EOF or the deadline. */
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
#include <stdarg.h>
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

#include "pion_ioerr.h"

#ifdef __APPLE__
#include <TargetConditionals.h>
#include <crt_externs.h>
#include <sys/event.h>
#include <sys/proc.h>
#include <sys/sysctl.h>
#if TARGET_OS_OSX
#include <libproc.h>
#endif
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
    int closed, stdin_closed;
    unsigned readers, writers;
    int wake[2], wake_in[2];
    int term_reported; /* child_wait_event returned the termination signal */
    int kill_group_on_reap; /* SpawnOptions.kill_group_on_reap (pgid > 0 only) */
} PionProc;

typedef struct {
    uint32_t gen;
    PionProc *proc;
} PionProcSlot;

static pthread_mutex_t g_table_mu = PTHREAD_MUTEX_INITIALIZER;
static PionProcSlot g_slots[PION_PROC_MAX_SLOTS];
static pthread_once_t g_sigpipe_once = PTHREAD_ONCE_INIT;
/* Isolates non-atomic fd creation (pipe / posix_openpt fallback + set_cloexec)
 * from concurrent fork() so no child inherits an fd before FD_CLOEXEC is set.
 * Leaf lock: readers hold rdlock only around fd creation + set_cloexec, and
 * fork() callers hold wrlock strictly around fork() (parent unlocks right
 * after fork(); children never touch the lock). */
static pthread_rwlock_t g_fd_fork_rwlock = PTHREAD_RWLOCK_INITIALIZER;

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

/* Every fallible call fills `err_buf`, an std/ioerr error record
 * (`pion_ioerr.h`): the `ErrorKind`, the raw `errno` (0 when the error did
 * not come from the OS) and a UTF-8 message. */
static void set_err(char *buf, int32_t cap, int32_t kind, const char *msg) {
    pion_ioerr_set(buf, cap, kind, 0, msg);
}

/* A message from `fmt`, of kind `kind` with raw code `code`. */
static void set_errf(char *buf, int32_t cap, int32_t kind, int64_t code, const char *fmt, ...) {
    char *m = pion_ioerr_tag(buf, cap, kind, code);
    if (!m) return;
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(m, (size_t)(cap - PION_IOERR_HDR), fmt, ap);
    va_end(ap);
}

/* `<ctx>: <strerror(err)>`, the kind mapped from `err`. */
static void set_errno_err(char *buf, int32_t cap, const char *ctx, int err) {
    set_errf(buf, cap, pion_ioerr_kind_from_errno(err), err, "%s: %s", ctx, strerror(err));
}

/* Appends to the message of the record `set_errf` / `set_errno_err` left. */
static void append_err(char *buf, int32_t cap, const char *fmt, ...) {
    if (!buf || cap <= PION_IOERR_HDR) return;
    char *m = buf + PION_IOERR_HDR;
    size_t room = (size_t)(cap - PION_IOERR_HDR);
    size_t n = strnlen(m, room);
    if (n + 1 >= room) return;
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(m + n, room - n, fmt, ap);
    va_end(ap);
}

#define OOM PION_IOERR_OUT_OF_MEMORY
#define BADARG PION_IOERR_INVALID_INPUT

/* ---- fork / exec plumbing shared by every launch ------------------------
 * Signals: the parent blocks every signal around fork(), so none can run a
 * handler of the parent's (e.g. std/os writing its self-pipe) in the child
 * between fork() and execve(). The child resets every caught signal to the
 * default (execve would, but only at exec), resets SIGPIPE (the runtime
 * ignores it), keeps ignored signals ignored (POSIX shell semantics) and
 * then restores the parent's mask (`empty_mask`: clears it) before exec.
 *
 * Failures in the child go back over a close-on-exec pipe as one record
 * {stage, errno}, so the parent can say which step failed. */
#define STAGE_REDIRECT 1
#define STAGE_CHDIR 2
#define STAGE_EXEC 3
#define STAGE_SETSID 4
#define STAGE_FORK 5
#define STAGE_PTY 6
#define STAGE_SETPGID 7

static void block_signals(sigset_t *old) {
    sigset_t all;
    sigfillset(&all);
    (void)pthread_sigmask(SIG_SETMASK, &all, old);
}

static void unblock_signals(const sigset_t *old) {
    (void)pthread_sigmask(SIG_SETMASK, old, NULL);
}

/* Child side, async-signal-safe. */
static void child_reset_signals(const sigset_t *old, int empty_mask) {
    for (int s = 1; s < NSIG; s++) {
        if (s == SIGKILL || s == SIGSTOP) continue;
        struct sigaction sa;
        if (sigaction(s, NULL, &sa) != 0) continue;
        if (s == SIGPIPE || (sa.sa_handler != SIG_IGN && sa.sa_handler != SIG_DFL)) {
            struct sigaction dfl;
            memset(&dfl, 0, sizeof(dfl));
            dfl.sa_handler = SIG_DFL;
            sigemptyset(&dfl.sa_mask);
            (void)sigaction(s, &dfl, NULL);
        }
    }
    if (empty_mask) {
        sigset_t none;
        sigemptyset(&none);
        (void)sigprocmask(SIG_SETMASK, &none, NULL);
    } else {
        (void)sigprocmask(SIG_SETMASK, old, NULL);
    }
}

/* Child side: one record on the control pipe (async-signal-safe). The
 * record is smaller than PIPE_BUF, so it is written whole or not at all, and
 * the only failure left after EINTR is a reader that is gone (EPIPE): then
 * nobody is waiting for the record and the exit status (127) is all that is
 * left to report, so the result is deliberately not acted on. */
static void ctl_write(int fd, const void *rec, size_t len) {
    while (write(fd, rec, len) < 0 && errno == EINTR) {}
}

/* Child side: report `stage` + errno and exit. */
static void child_fail(int fd, int32_t stage) {
    int32_t rec[2];
    rec[0] = stage;
    rec[1] = (int32_t)errno;
    ctl_write(fd, rec, sizeof(rec));
    _exit(127);
}

/* Parent side: 1 when the child sent a failure record (it then exited). */
static int read_child_failure(int fd, int32_t rec[2]) {
    ssize_t got = 0;
    while (got < (ssize_t)(2 * sizeof(int32_t))) {
        ssize_t r = read(fd, (char *)rec + got, 2 * sizeof(int32_t) - (size_t)got);
        if (r < 0) {
            if (errno == EINTR) continue;
            break;
        }
        if (r == 0) break;
        got += r;
    }
    return got == (ssize_t)(2 * sizeof(int32_t));
}

/* The error for a failed launch step, with the kind refined where errno
 * alone is ambiguous: execve's EACCES on a directory is IsADirectory, its
 * ENOENT on a file that exists is a missing interpreter or loader
 * (InvalidData: a shell gives 126 for it, not 127). `exec_path` is relative
 * to `cwd` in the child when both are relative / set. */
static void report_launch_error(char *err_buf, int32_t err_cap, const char *what, int32_t stage, int err,
                                const char *exec_path, const char *cwd) {
    const char *msg = strerror(err);
    switch (stage) {
    case STAGE_REDIRECT:
        set_errf(err_buf, err_cap, pion_ioerr_kind_from_errno(err), err, "%s: redirecting standard streams: %s", what, msg);
        return;
    case STAGE_CHDIR:
        set_errf(err_buf, err_cap, pion_ioerr_kind_from_errno(err), err, "%s: chdir %s: %s", what, cwd ? cwd : "", msg);
        return;
    case STAGE_SETSID:
        set_errf(err_buf, err_cap, pion_ioerr_kind_from_errno(err), err, "%s: setsid: %s", what, msg);
        return;
    case STAGE_FORK:
        set_errf(err_buf, err_cap, pion_ioerr_kind_from_errno(err), err, "%s: fork: %s", what, msg);
        return;
    case STAGE_SETPGID:
        set_errf(err_buf, err_cap, pion_ioerr_kind_from_errno(err), err, "%s: setpgid: %s", what, msg);
        return;
    case STAGE_PTY:
        set_errf(err_buf, err_cap, pion_ioerr_kind_from_errno(err), err, "%s: opening the pty: %s", what, msg);
        return;
    default:
        break;
    }
    const char *path = exec_path ? exec_path : "";
    char *joined = NULL;
    if (path[0] != '/' && cwd && cwd[0] != '\0') {
        size_t cl = strlen(cwd), pl = strlen(path);
        joined = (char *)malloc(cl + 1u + pl + 1u);
        if (joined) {
            memcpy(joined, cwd, cl);
            joined[cl] = '/';
            memcpy(joined + cl + 1u, path, pl + 1u);
        }
    }
    struct stat st;
    int exists = stat(joined ? joined : path, &st) == 0;
    free(joined);
    if (err == EACCES && exists && S_ISDIR(st.st_mode)) {
        set_errf(err_buf, err_cap, PION_IOERR_IS_A_DIRECTORY, err, "%s: exec %s: is a directory", what, path);
    } else if (err == ENOENT && exists) {
        set_errf(err_buf, err_cap, PION_IOERR_INVALID_DATA, err,
                 "%s: exec %s: bad interpreter or program loader (%s)", what, path, msg);
    } else {
        set_errf(err_buf, err_cap, pion_ioerr_kind_from_errno(err), err, "%s: exec %s: %s", what, path, msg);
    }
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
#ifdef __linux__
    if (pipe2(fds, O_CLOEXEC) != 0) return -1;
    if ((fds[0] = fd_above_std(fds[0])) < 0 || (fds[1] = fd_above_std(fds[1])) < 0) {
        int e = errno;
        if (fds[0] >= 0) close(fds[0]);
        if (fds[1] >= 0) close(fds[1]);
        fds[0] = fds[1] = -1;
        errno = e;
        return -1;
    }
    return 0;
#else
    pthread_rwlock_rdlock(&g_fd_fork_rwlock);
    if (pipe(fds) != 0) {
        int e = errno;
        pthread_rwlock_unlock(&g_fd_fork_rwlock);
        errno = e;
        return -1;
    }
    if (set_cloexec(fds[0]) != 0 || set_cloexec(fds[1]) != 0 ||
        (fds[0] = fd_above_std(fds[0])) < 0 || (fds[1] = fd_above_std(fds[1])) < 0) {
        int e = errno;
        if (fds[0] >= 0) close(fds[0]);
        if (fds[1] >= 0) close(fds[1]);
        pthread_rwlock_unlock(&g_fd_fork_rwlock);
        fds[0] = fds[1] = -1;
        errno = e;
        return -1;
    }
    pthread_rwlock_unlock(&g_fd_fork_rwlock);
    return 0;
#endif
}

static int open_pty_master_cloexec(void) {
    int master = -1;
#if defined(O_CLOEXEC) && (defined(__linux__) || defined(__APPLE__))
    master = posix_openpt(O_RDWR | O_NOCTTY | O_CLOEXEC);
    if (master >= 0) {
        return fd_above_std(master);
    }
    if (errno != EINVAL) {
        return -1;
    }
#endif
    pthread_rwlock_rdlock(&g_fd_fork_rwlock);
    master = posix_openpt(O_RDWR | O_NOCTTY);
    if (master < 0) {
        int e = errno;
        pthread_rwlock_unlock(&g_fd_fork_rwlock);
        errno = e;
        return -1;
    }
    if (set_cloexec(master) != 0) {
        int e = errno;
        close(master);
        pthread_rwlock_unlock(&g_fd_fork_rwlock);
        errno = e;
        return -1;
    }
    master = fd_above_std(master);
    int e = errno;
    pthread_rwlock_unlock(&g_fd_fork_rwlock);
    if (master < 0) errno = e;
    return master;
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

static int64_t slot_register(PionProc *p) {
    pthread_mutex_lock(&g_table_mu);
    for (uint32_t i = 0; i < PION_PROC_MAX_SLOTS; i++) {
        if (g_slots[i].proc == NULL) {
            g_slots[i].gen++;
            if (g_slots[i].gen == 0) g_slots[i].gen = 1;
            g_slots[i].proc = p;
            uint64_t handle = ((uint64_t)g_slots[i].gen << 16) | (uint64_t)(i + 1u);
            pthread_mutex_unlock(&g_table_mu);
            return (int64_t)handle;
        }
    }
    pthread_mutex_unlock(&g_table_mu);
    return 0;
}

static PionProc *slot_acquire(int64_t h) {
    uint64_t raw = (uint64_t)h;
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
        if (p->wake[0]) { close(p->wake[0]); close(p->wake[1]); }
        if (p->wake_in[0]) { close(p->wake_in[0]); close(p->wake_in[1]); }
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
        set_err(err_buf, err_cap, OOM, "out of memory building envp");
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
                        set_err(err_buf, err_cap, OOM, "out of memory growing envp");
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
                    set_err(err_buf, err_cap, OOM, "out of memory copying env entry");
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
                set_err(err_buf, err_cap, OOM, "out of memory growing envp");
                return NULL;
            }
            out = tmp;
            cap = ncap;
        }
        char *kv = (char *)malloc(kl + 1u + vl + 1u);
        if (!kv) {
            out[n] = NULL;
            free_str_vec(out);
            set_err(err_buf, err_cap, OOM, "out of memory formatting env entry");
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

/* 1: an executable regular file (or a symlink to one); 0: missing, a
 * directory or unreadable; -1: a file that exists but is not executable. */
static int exec_file_state(const char *path) {
    struct stat st;
    if (stat(path, &st) != 0) return 0;
    if (S_ISDIR(st.st_mode)) return 0;
    return access(path, X_OK) == 0 ? 1 : -1;
}

/* The program to execve for `prog`: as is when it holds `/`, else the first
 * executable `<dir>/<prog>` in PATH (`/usr/bin:/bin` when PATH is unset and
 * the environment is inherited; an empty entry is the cwd). Directories in
 * PATH are skipped (bash, Go). When PATH holds only a non-executable file of
 * that name the result is PermissionDenied, as a shell's 126 (execvp's
 * EACCES); nothing at all is NotFound (127). */
static char *resolve_exec_path(const char *prog, char *const *envp, int32_t clear_env,
                               char *err_buf, int32_t err_cap) {
    if (!prog || prog[0] == '\0') {
        set_err(err_buf, err_cap, BADARG, "empty executable name");
        return NULL;
    }
    if (strchr(prog, '/') != NULL) {
        size_t len = strlen(prog);
        char *copy = (char *)malloc(len + 1u);
        if (!copy) {
            set_err(err_buf, err_cap, OOM, "out of memory");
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
        set_errf(err_buf, err_cap, PION_IOERR_NOT_FOUND, 0, "executable not found (empty PATH): %s", prog);
        return NULL;
    }
    size_t prog_len = strlen(prog);
    char *denied = NULL;
    const char *cur = path_env;
    while (1) {
        const char *colon = strchr(cur, ':');
        size_t dlen = colon ? (size_t)(colon - cur) : strlen(cur);
        const char *dir = dlen > 0 ? cur : ".";
        size_t eff_dlen = dlen > 0 ? dlen : 1u;
        char *cand = (char *)malloc(eff_dlen + 1u + prog_len + 1u);
        if (!cand) {
            free(denied);
            set_err(err_buf, err_cap, OOM, "out of memory");
            return NULL;
        }
        memcpy(cand, dir, eff_dlen);
        cand[eff_dlen] = '/';
        memcpy(cand + eff_dlen + 1u, prog, prog_len + 1u);
        int state = exec_file_state(cand);
        if (state > 0) {
            free(denied);
            return cand;
        }
        if (state < 0 && !denied) {
            denied = cand;
        } else {
            free(cand);
        }
        if (!colon) break;
        cur = colon + 1;
    }
    if (denied) {
        set_errf(err_buf, err_cap, PION_IOERR_PERMISSION_DENIED, EACCES,
                 "executable not found in PATH: %s (%s is not executable)", prog, denied);
        free(denied);
        return NULL;
    }
    set_errf(err_buf, err_cap, PION_IOERR_NOT_FOUND, 0, "executable not found in PATH: %s", prog);
    return NULL;
}

static char **dup_argv(const char *const *argv, int32_t argc, char *err_buf, int32_t err_cap) {
    char **out = (char **)calloc((size_t)argc + 1u, sizeof(char *));
    if (!out) {
        set_err(err_buf, err_cap, OOM, "out of memory building argv");
        return NULL;
    }
    for (int32_t i = 0; i < argc; i++) {
        const char *s = argv[i] ? argv[i] : "";
        size_t len = strlen(s);
        char *dup = (char *)malloc(len + 1u);
        if (!dup) {
            free_str_vec(out);
            set_err(err_buf, err_cap, OOM, "out of memory copying argv");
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

/* Waiting for an exit, never for a stop. Darwin's waitid() also reports a
 * stopped child (si_code CLD_STOPPED) when only WEXITED is asked for, and with
 * WNOWAIT keeps reporting it until the child runs again or dies; Linux
 * reports exits only. Nothing here consumes a stop report: it stays for
 * whoever waits for it (waitpid WUNTRACED, a shell's job control). */
static int is_exit_code(int code) {
    return code == CLD_EXITED || code == CLD_KILLED || code == CLD_DUMPED;
}

/* One look, waitid(P_PID, pid, WEXITED | WNOHANG | WNOWAIT): 0 with si_pid
 * == pid when it has exited (not reaped), 0 with si_pid 0 when it has not
 * (a stop report reads as that), -1 with errno as waitid's. */
static int exited_peek(pid_t pid, siginfo_t *si) {
    memset(si, 0, sizeof(*si));
    int w = waitid(P_PID, (id_t)pid, si, WEXITED | WNOHANG | WNOWAIT);
    if (w == 0 && si->si_pid != 0 && !is_exit_code(si->si_code)) memset(si, 0, sizeof(*si));
    return w;
}

static int exit_notifier(pid_t pid);
static int wait_notifier(int fd, int32_t timeout_ms, int64_t deadline);

/* Blocks until `pid`, a child of ours, has exited, without reaping it: 0
 * (si filled), -1 with errno as waitid's (EINTR: the caller asks again). On
 * Linux the first blocking waitid(WEXITED | WNOWAIT) is that wait. On Darwin
 * it returns at once while a stop report is pending (and leaves it there);
 * the wait then goes to the kernel's exit notification (kqueue NOTE_EXIT,
 * which a stop or a continue does not fire) and waitid is asked again.
 * Why it ends: NOTE_EXIT fires only once the child is dying, and a dying
 * child's stop report is gone, so after it the next looks see the exit as
 * soon as the child is a zombie. After NOTE_EXIT, with the child gone
 * already (-2), or where no notifier works, the looks are spaced by naps
 * growing from 1 ms to 20 ms (without a notifier, as long as the child stays
 * stopped: a blocking wait). */
static int exit_waitid_block(pid_t pid, siginfo_t *si) {
    int fired = 0, notify = 1;
    long nap_ms = 1;
    for (;;) {
        memset(si, 0, sizeof(*si));
        int w = waitid(P_PID, (id_t)pid, si, WEXITED | WNOWAIT);
        if (w != 0 || is_exit_code(si->si_code)) return w;
#ifdef PION_PROC_TEST_STOP_SEEN
        PION_PROC_TEST_STOP_SEEN(pid);
#endif
        if (!fired && notify) {
            int nfd = exit_notifier(pid);
            if (nfd >= 0) {
                int r = wait_notifier(nfd, -1, 0);
                close(nfd);
                if (r == 1) {
                    fired = 1;
                    continue;
                }
                notify = 0; /* the notifier failed: look every 20 ms instead */
            } else if (nfd == -2) {
                fired = 1; /* gone already: it has exited */
            } else {
                notify = 0; /* no notifier here */
            }
        }
        struct timespec ts = {0, nap_ms * 1000000L};
        while (nanosleep(&ts, &ts) != 0 && errno == EINTR) {}
        nap_ms = nap_ms < 10 ? nap_ms * 2 : 20; /* 1, 2, 4, 8, 16, 20, 20, ... */
    }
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

#ifdef __APPLE__
/* On macOS/XNU, kill(-pgid, sig) returns EPERM (not ESRCH) when the process
 * group contains only zombie processes. Inspect the process group via sysctl
 * so that an empty or all-zombie group is treated as already gone while a real
 * permission error against any live member still fails with EPERM. */
static int pgrp_has_only_zombies(pid_t pgid) {
    int mib[4] = {CTL_KERN, KERN_PROC, KERN_PROC_PGRP, (int)pgid};
    enum { max_attempts = 4 };
    for (int attempt = 0; attempt < max_attempts; attempt++) {
        size_t len = 0;
        if (sysctl(mib, 4, NULL, &len, NULL, 0) != 0) {
            return (errno == ESRCH || errno == ENOENT) ? 1 : 0;
        }
        if (len == 0) {
            return 1;
        }
        size_t extra = 4u * sizeof(struct kinfo_proc);
        size_t cap = (SIZE_MAX - len >= extra) ? (len + extra) : len;
        struct kinfo_proc *procs = (struct kinfo_proc *)malloc(cap);
        if (!procs) {
            return 0;
        }
        size_t got = cap;
        if (sysctl(mib, 4, procs, &got, NULL, 0) != 0) {
            int serr = errno;
            free(procs);
            if (serr == ENOMEM) {
                continue;
            }
            return (serr == ESRCH || serr == ENOENT) ? 1 : 0;
        }
        size_t count = got / sizeof(struct kinfo_proc);
        int exiting = 0;
        for (size_t i = 0; i < count; i++) {
            if (procs[i].kp_proc.p_stat == SZOMB) continue;
            if (!(procs[i].kp_proc.p_flag & P_WEXIT)) {
                free(procs);
                return 0;
            }
            exiting = 1;
        }
        free(procs);
        if (!exiting) return 1;
        /* XNU can already deny the signal while a member is exiting but
         * still listed as runnable. Recheck the group, never resend the
         * signal. Share the ENOMEM retry budget (at most three 1 ms naps).
         * P_WEXIT alone is never proof that the group is gone. */
        if (attempt + 1 < max_attempts) {
            const struct timespec nap = {0, 1000000};
            (void)nanosleep(&nap, NULL);
        }
    }
    return 0;
}
#endif

/* Signal a child's process group (when pgid > 0) or the child's PID (when
 * pgid <= 0 and pid > 0). Never sends a signal to a non-positive PID or
 * process group id. Returns 0 on success or when no live target remains,
 * -1 with errno preserved on error. */
static int pion_proc_kill_target(pid_t pgid, pid_t pid, int sig) {
    if (pgid <= 0 && pid <= 0) {
        return 0;
    }
    pid_t target = pgid > 0 ? -pgid : pid;
    if (kill(target, sig) == 0) {
        return 0;
    }
    int err = errno;
    if (err == ESRCH) {
        return 0;
    }
#ifdef __APPLE__
    if (pgid > 0 && err == EPERM && pgrp_has_only_zombies(pgid)) {
        return 0;
    }
#endif
    errno = err;
    return -1;
}

/* The one place a Child is reaped: every wait, try-wait and close of a
 * Child comes here (std/proc/e2e/run_e2e.sh checks that `waitpid(` appears
 * elsewhere only in the launch paths that reap a child that never got a
 * handle: spawn_core, pion_proc_pty_spawn, pion_proc_spawn_detached).
 * `block` waits for the child to exit. With kill_group_on_reap the child is
 * first seen as exited without being reaped (waitid WNOWAIT: the zombie
 * keeps its PID, so its process group id cannot have been taken by an
 * unrelated process), what is left of its group is killed, and only then is
 * the status collected; the child's own status is what is reported. A child
 * reaped by someone else (ECHILD) gets nothing sent: no zombie holds the id.
 * 1 reaped (status out), 0 still running, -1 error. */
static int32_t reap_now(PionProc *p, pid_t pid, int block, int32_t *out_kind, int32_t *out_code,
                        char *err_buf, int32_t err_cap) {
    pthread_mutex_lock(&p->mu);
    /* Never hold mu across a blocking wait: a signaler or stdin close may
     * be what lets the child exit. Only the non-consuming wait runs unlocked.
     * Serialize status consumption, group cleanup and signals under mu. */
    if (block && !p->reaped) {
        pthread_mutex_unlock(&p->mu);
        siginfo_t si;
        int w;
        do {
            w = exit_waitid_block(pid, &si);
        } while (w != 0 && errno == EINTR);
        pthread_mutex_lock(&p->mu);
    }
    int status = 0;
    pid_t r = 0;
    if (!p->reaped) {
        if (p->kill_group_on_reap && p->pgid > 0) {
            siginfo_t si;
            int w;
            do {
                w = exited_peek(pid, &si);
            } while (w != 0 && errno == EINTR);
            if (w == 0 && si.si_pid != pid) {
                pthread_mutex_unlock(&p->mu);
                return 0;
            }
            if (w == 0) (void)pion_proc_kill_target(p->pgid, 0, SIGKILL);
        }
        do {
            r = waitpid(pid, &status, WNOHANG);
        } while (r < 0 && errno == EINTR);
        if (r == pid) record_wait_status(p, status);
    }
    int werr = errno;
    int done = p->reaped;
    if (done) {
        if (out_kind) *out_kind = p->exit_kind;
        if (out_code) *out_code = p->exit_code;
    }
    pthread_mutex_unlock(&p->mu);
    if (done) return 1;
    if (r < 0) {
        set_errno_err(err_buf, err_cap, "waitpid failed", werr);
        return -1;
    }
    return 0;
}

/* ---- Standard streams (`Stdio`) -----------------------------------------
 * kind: 0 = inherit, 1 = null device, 2 = file (stdin reads it; stdout /
 * stderr create or truncate it), 3 = append (stdout / stderr; stdin reads),
 * 4 = pipe (the parent keeps the other end). Targets are opened in the
 * parent with O_CLOEXEC so a bad path is a clean error before fork, and are
 * moved to descriptors >= 3 (fd_above_std); the child dup2()s them onto
 * 0/1/2. -1 = nothing to do. */
#define PION_STDIO_INHERIT 0
#define PION_STDIO_NULL 1
#define PION_STDIO_FILE 2
#define PION_STDIO_APPEND 3
#define PION_STDIO_PIPE 4

typedef struct {
    int fd[3];     /* the child's end */
    int parent[3]; /* our end of a pipe */
} PionStdio;

static void stdio_close_child(PionStdio *s) {
    for (int i = 0; i < 3; i++) {
        if (s->fd[i] >= 0) close(s->fd[i]);
        s->fd[i] = -1;
    }
}

static void stdio_close(PionStdio *s) {
    stdio_close_child(s);
    for (int i = 0; i < 3; i++) {
        if (s->parent[i] >= 0) close(s->parent[i]);
        s->parent[i] = -1;
    }
}

static int stdio_has_pipe(const int32_t kinds[3]) {
    return kinds[0] == PION_STDIO_PIPE || kinds[1] == PION_STDIO_PIPE || kinds[2] == PION_STDIO_PIPE;
}

/* `detached`: a detached child never shares our streams (inherit -> null). */
static int stdio_open(PionStdio *s, const int32_t kinds[3], const char *const paths[3],
                      int detached, char *err_buf, int32_t err_cap) {
    static const char *const names[3] = {"stdin", "stdout", "stderr"};
    for (int i = 0; i < 3; i++) s->fd[i] = s->parent[i] = -1;
    for (int i = 0; i < 3; i++) {
        int32_t kind = kinds[i];
        if (kind == PION_STDIO_INHERIT && detached) kind = PION_STDIO_NULL;
        if (kind == PION_STDIO_INHERIT) continue;
        if (kind == PION_STDIO_PIPE) {
            int p[2] = {-1, -1};
            if (make_pipe_cloexec(p) != 0) {
                int e = errno;
                set_errf(err_buf, err_cap, pion_ioerr_kind_from_errno(e), e, "%s pipe failed: %s", names[i], strerror(e));
                stdio_close(s);
                return 0;
            }
            s->fd[i] = i == 0 ? p[0] : p[1];
            s->parent[i] = i == 0 ? p[1] : p[0];
            continue;
        }
        const char *path = "/dev/null";
        int flags = (i == 0) ? O_RDONLY : O_WRONLY;
        if (kind == PION_STDIO_FILE || kind == PION_STDIO_APPEND) {
            path = paths[i];
            if (!path || path[0] == '\0') {
                set_errf(err_buf, err_cap, BADARG, 0, "%s redirect: empty path", names[i]);
                stdio_close(s);
                return 0;
            }
            if (i > 0) flags |= O_CREAT | (kind == PION_STDIO_APPEND ? O_APPEND : O_TRUNC);
        } else if (kind != PION_STDIO_NULL) {
            set_errf(err_buf, err_cap, BADARG, 0, "%s redirect: invalid kind %d", names[i], (int)kind);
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
            set_errf(err_buf, err_cap, pion_ioerr_kind_from_errno(e), e, "%s redirect: open %s failed: %s",
                     names[i], path, strerror(e));
            stdio_close(s);
            return 0;
        }
        s->fd[i] = fd;
    }
    return 1;
}

/* Child side (async-signal-safe): dup2 the targets onto 0/1/2. */
static int stdio_apply_child(const PionStdio *s) {
    /* Every target is >= 3 (fd_above_std): no dup2 overwrites another. */
    for (int i = 0; i < 3; i++) {
        if (s->fd[i] >= 0 && dup2(s->fd[i], i) < 0) return -1;
    }
    return 0;
}

#define LAUNCH_NEW_GROUP 1    /* `new_process_group` */
#define LAUNCH_ALWAYS_GROUP 2 /* `child_spawn`: piped children always lead a group */
#define LAUNCH_KILL_GROUP_ON_REAP 4 /* `kill_group_on_reap` (with a group only) */

/* Every `Child` launch (`child_spawn`, `child_spawn_inherit`, `start`):
 * fork + execve with the standard streams `kinds` / `paths`. A child in a
 * new process group (`setpgid(0, 0)` in the child only, before exec; the
 * parent returns after exec, so the group holds by then, and a failure is
 * an Err) is signalled as a group by signal_tree(); otherwise only its PID
 * is. `what` prefixes every error message. */
static int64_t spawn_core(
    const char *what,
    const char *const *argv, int32_t argc,
    const char *cwd,
    const char *const *env_set_keys, const char *const *env_set_vals, int32_t env_set_count,
    const char *const *env_unset_keys, int32_t env_unset_count,
    int32_t clear_env,
    int32_t flags,
    const int32_t kinds[3], const char *const paths[3],
    char *err_buf, int32_t err_cap) {

    if (!argv || argc <= 0) {
        set_err(err_buf, err_cap, BADARG, "argv must not be empty");
        return 0;
    }
    if (stdio_has_pipe(kinds)) pthread_once(&g_sigpipe_once, pion_proc_ignore_sigpipe);
    int new_group = (flags & (LAUNCH_NEW_GROUP | LAUNCH_ALWAYS_GROUP)) != 0;
    PionStdio sio;
    if (!stdio_open(&sio, kinds, paths, 0, err_buf, err_cap)) return 0;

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
        return 0;
    }

    const char *child_cwd = (cwd && cwd[0] != '\0') ? cwd : NULL;

    sigset_t old_mask;
    block_signals(&old_mask);
    pthread_rwlock_wrlock(&g_fd_fork_rwlock);
    pid_t pid = fork();
    if (pid == 0) {
        /* Child: strictly async-signal-safe calls only. Never touch g_fd_fork_rwlock. */
        /* Only the child sets its group: a parent-side setpgid(pid, pid)
         * racing this one can fail on macOS and leave the exec'd child in
         * the caller's group. The parent waits for exec (or the failure
         * record) on the control pipe, so the group holds on return. */
        if (new_group && child_new_group() != 0) child_fail(ctl_p[1], STAGE_SETPGID);
        child_reset_signals(&old_mask, 0);
        close(ctl_p[0]);
        for (int i = 0; i < 3; i++) {
            if (sio.parent[i] >= 0) close(sio.parent[i]);
        }
        if (stdio_apply_child(&sio) != 0) child_fail(ctl_p[1], STAGE_REDIRECT);
        if (child_cwd && chdir(child_cwd) != 0) child_fail(ctl_p[1], STAGE_CHDIR);
        execve(exec_path, c_argv, c_envp);
        child_fail(ctl_p[1], STAGE_EXEC);
    }
    int fork_err = errno;
    pthread_rwlock_unlock(&g_fd_fork_rwlock);
    unblock_signals(&old_mask);
    if (pid < 0) {
        set_errno_err(err_buf, err_cap, "fork failed", fork_err);
        close(ctl_p[0]);
        close(ctl_p[1]);
        free(exec_path);
        free_str_vec(c_envp);
        free_str_vec(c_argv);
        stdio_close(&sio);
        return 0;
    }

    /* Parent */
    close(ctl_p[1]);
    stdio_close_child(&sio);
    free_str_vec(c_envp);
    free_str_vec(c_argv);

    int32_t fail[2] = {0, 0};
    int failed = read_child_failure(ctl_p[0], fail);
    close(ctl_p[0]);
    if (failed) {
        int st = 0;
        while (waitpid(pid, &st, 0) < 0 && errno == EINTR) {}
        g_test_last_failed_pid = pid;
        stdio_close(&sio);
        report_launch_error(err_buf, err_cap, what, fail[0], fail[1], exec_path, child_cwd);
        free(exec_path);
        return 0;
    }
    free(exec_path);

    PionProc *p = (PionProc *)calloc(1, sizeof(PionProc));
    int64_t handle = 0;
    if (p) {
        pthread_mutex_init(&p->mu, NULL);
        p->refcnt = 1;
        p->pid = pid;
        p->pgid = new_group ? pid : 0;
        p->kill_group_on_reap = new_group && (flags & LAUNCH_KILL_GROUP_ON_REAP) != 0;
        p->is_pty = 0;
        p->stdin_fd = sio.parent[0];
        p->stdout_fd = sio.parent[1];
        p->stderr_fd = sio.parent[2];
        p->pty_fd = -1;
        handle = slot_register(p);
    }
    if (!handle) {
        (void)kill(new_group ? -pid : pid, SIGKILL);
        int st = 0;
        while (waitpid(pid, &st, 0) < 0 && errno == EINTR) {}
        stdio_close(&sio);
        if (p) {
            pthread_mutex_destroy(&p->mu);
            free(p);
            set_err(err_buf, err_cap, PION_IOERR_OTHER, "too many active child processes");
        } else {
            set_err(err_buf, err_cap, OOM, "out of memory");
        }
        return 0;
    }
    return handle;
}

/* `child_spawn`: stdin, stdout and stderr are pipes and the child always
 * leads its own process group. */
int64_t pion_proc_spawn(
    const char *const *argv, int32_t argc,
    const char *cwd,
    const char *const *env_set_keys, const char *const *env_set_vals, int32_t env_set_count,
    const char *const *env_unset_keys, int32_t env_unset_count,
    int32_t clear_env,
    int32_t flags,
    char *err_buf, int32_t err_cap) {
    const int32_t kinds[3] = {PION_STDIO_PIPE, PION_STDIO_PIPE, PION_STDIO_PIPE};
    const char *const paths[3] = {"", "", ""};
    return spawn_core("spawn failed", argv, argc, cwd, env_set_keys, env_set_vals, env_set_count,
                      env_unset_keys, env_unset_count, clear_env,
                      LAUNCH_ALWAYS_GROUP | (flags & LAUNCH_KILL_GROUP_ON_REAP), kinds, paths,
                      err_buf, err_cap);
}

/* Inherit mode (`child_spawn_inherit`): the child shares the caller's
 * stdin/stdout/stderr (no pipes; each may be redirected to a file or the
 * null device) and stays in the caller's process group, so a terminal's
 * Ctrl+C reaches both and a foreground child may read the terminal;
 * signal_tree() then signals the child's PID only (pgid = 0). flags & 1
 * (`new_process_group`): the child leads a new process group and
 * signal_tree() signals that group. */
int64_t pion_proc_spawn_inherit(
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
    const int32_t kinds[3] = {in_kind, out_kind, err_kind};
    const char *const paths[3] = {in_path, out_path, err_path};
    return spawn_core("spawn failed", argv, argc, cwd, env_set_keys, env_set_vals, env_set_count,
                      env_unset_keys, env_unset_count, clear_env,
                      flags & (LAUNCH_NEW_GROUP | LAUNCH_KILL_GROUP_ON_REAP), kinds, paths,
                      err_buf, err_cap);
}

/* `spawn`: each standard stream as `kinds` says (pipes included);
 * flags & 1 = `new_process_group`. */
int64_t pion_proc_spawn2(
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
    const int32_t kinds[3] = {in_kind, out_kind, err_kind};
    const char *const paths[3] = {in_path, out_path, err_path};
    return spawn_core("spawn failed", argv, argc, cwd, env_set_keys, env_set_vals, env_set_count,
                      env_unset_keys, env_unset_count, clear_env,
                      flags & (LAUNCH_NEW_GROUP | LAUNCH_KILL_GROUP_ON_REAP), kinds, paths,
                      err_buf, err_cap);
}

int64_t pion_proc_pty_spawn(
    const char *const *argv, int32_t argc,
    int32_t cols, int32_t rows,
    const char *cwd,
    const char *const *env_set_keys, const char *const *env_set_vals, int32_t env_set_count,
    const char *const *env_unset_keys, int32_t env_unset_count,
    int32_t clear_env, int32_t kill_group_on_reap,
    char *err_buf, int32_t err_cap) {

    pthread_once(&g_sigpipe_once, pion_proc_ignore_sigpipe);
    if (!argv || argc <= 0) {
        set_err(err_buf, err_cap, BADARG, "argv must not be empty");
        return 0;
    }
    if (cols <= 0 || rows <= 0 || cols > 65535 || rows > 65535) {
        set_err(err_buf, err_cap, BADARG, "pty cols and rows must be > 0");
        return 0;
    }

    char **c_argv = dup_argv(argv, argc, err_buf, err_cap);
    if (!c_argv) return 0;

    char **c_envp = build_envp(env_set_keys, env_set_vals, env_set_count,
                               env_unset_keys, env_unset_count, clear_env,
                               err_buf, err_cap);
    if (!c_envp) {
        free_str_vec(c_argv);
        return 0;
    }

    char *exec_path = resolve_exec_path(c_argv[0], c_envp, clear_env, err_buf, err_cap);
    if (!exec_path) {
        free_str_vec(c_envp);
        free_str_vec(c_argv);
        return 0;
    }

    int master = open_pty_master_cloexec();
    if (master < 0) {
        set_errno_err(err_buf, err_cap, "posix_openpt failed", errno);
        free(exec_path);
        free_str_vec(c_envp);
        free_str_vec(c_argv);
        return 0;
    }
    /* Our end is non-blocking, so pty_write_timeout / pty_read_timeout can
     * bound a call; the blocking calls wait in poll() on EAGAIN (never a busy
     * loop). The flag is on the master's open file description only: the
     * child's terminal (the slave) is not affected. */
    int mfl = fcntl(master, F_GETFL);
    if (mfl < 0 || fcntl(master, F_SETFL, mfl | O_NONBLOCK) != 0 ||
        grantpt(master) != 0 || unlockpt(master) != 0) {
        set_errno_err(err_buf, err_cap, "pty setup failed", errno);
        close(master);
        free(exec_path);
        free_str_vec(c_envp);
        free_str_vec(c_argv);
        return 0;
    }

    char slave_path[256];
#ifdef __linux__
    if (ptsname_r(master, slave_path, sizeof(slave_path)) != 0) {
        set_errno_err(err_buf, err_cap, "ptsname_r failed", errno);
        close(master);
        free(exec_path);
        free_str_vec(c_envp);
        free_str_vec(c_argv);
        return 0;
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
        return 0;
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
        return 0;
    }

    const char *child_cwd = (cwd && cwd[0] != '\0') ? cwd : NULL;

    sigset_t old_mask;
    block_signals(&old_mask);
    pthread_rwlock_wrlock(&g_fd_fork_rwlock);
    pid_t pid = fork();
    if (pid == 0) {
        /* Child: strictly async-signal-safe calls only. Never touch g_fd_fork_rwlock.
         * A new terminal
         * session starts with the keyboard signals live: SIGINT / SIGQUIT
         * that the caller inherited as ignored (e.g. run as `cmd &` from a
         * non-interactive shell) go back to the default, as tmux / expect
         * do, so Ctrl+C on the PTY reaches the program. */
        (void)signal(SIGINT, SIG_DFL);
        (void)signal(SIGQUIT, SIG_DFL);
        child_reset_signals(&old_mask, 0);
        close(ctl_p[0]);
        close(master);

        if (setsid() < 0) child_fail(ctl_p[1], STAGE_SETSID);
        int slave = open(slave_path, O_RDWR);
        if (slave < 0) child_fail(ctl_p[1], STAGE_PTY);
        /* The PTY becomes our controlling terminal (Linux / macOS take it
         * on open already: then TIOCSCTTY may fail, harmlessly). Without
         * it Ctrl+C on the PTY would reach nobody: a spawn error. The check
         * uses tcgetpgrp (async-signal-safe, unlike tcgetsid): only on our
         * controlling terminal is the foreground group our new group. */
        if (ioctl(slave, TIOCSCTTY, 0) != 0 && tcgetpgrp(slave) != getpid()) child_fail(ctl_p[1], STAGE_PTY);
        (void)ioctl(slave, TIOCSWINSZ, &ws);
        if (dup2(slave, STDIN_FILENO) < 0 ||
            dup2(slave, STDOUT_FILENO) < 0 ||
            dup2(slave, STDERR_FILENO) < 0) {
            child_fail(ctl_p[1], STAGE_REDIRECT);
        }
        if (slave > 2) close(slave);
        if (child_cwd && chdir(child_cwd) != 0) child_fail(ctl_p[1], STAGE_CHDIR);
        execve(exec_path, c_argv, c_envp);
        child_fail(ctl_p[1], STAGE_EXEC);
    }
    int fork_err = errno;
    pthread_rwlock_unlock(&g_fd_fork_rwlock);
    unblock_signals(&old_mask);
    if (pid < 0) {
        set_errno_err(err_buf, err_cap, "fork failed", fork_err);
        close(ctl_p[0]); close(ctl_p[1]);
        close(master);
        free(exec_path);
        free_str_vec(c_envp);
        free_str_vec(c_argv);
        return 0;
    }

    /* Parent */
    close(ctl_p[1]);
    free_str_vec(c_envp);
    free_str_vec(c_argv);

    int32_t fail[2] = {0, 0};
    int failed = read_child_failure(ctl_p[0], fail);
    close(ctl_p[0]);
    if (failed) {
        int st = 0;
        while (waitpid(pid, &st, 0) < 0 && errno == EINTR) {}
        close(master);
        report_launch_error(err_buf, err_cap, "pty_spawn failed", fail[0], fail[1], exec_path, child_cwd);
        free(exec_path);
        return 0;
    }
    free(exec_path);

    PionProc *p = (PionProc *)calloc(1, sizeof(PionProc));
    if (!p) {
        (void)kill(-pid, SIGKILL);
        int st = 0;
        while (waitpid(pid, &st, 0) < 0 && errno == EINTR) {}
        close(master);
        set_err(err_buf, err_cap, OOM, "out of memory");
        return 0;
    }
    pthread_mutex_init(&p->mu, NULL);
    p->refcnt = 1;
    p->pid = pid;
    p->pgid = pid;
    p->is_pty = 1;
    /* The child leads its own session and process group (setsid above). */
    p->kill_group_on_reap = kill_group_on_reap != 0;
    p->stdin_fd = -1;
    p->stdout_fd = -1;
    p->stderr_fd = -1;
    p->pty_fd = master;

    int64_t handle = slot_register(p);
    if (!handle) {
        (void)kill(-pid, SIGKILL);
        int st = 0;
        while (waitpid(pid, &st, 0) < 0 && errno == EINTR) {}
        close(master);
        pthread_mutex_destroy(&p->mu);
        free(p);
        set_err(err_buf, err_cap, PION_IOERR_OTHER, "too many active child processes");
        return 0;
    }
    return handle;
}

int32_t pion_proc_pid(int64_t h) {
    PionProc *p = slot_acquire(h);
    if (!p) return -1;
    int32_t pid = (int32_t)p->pid;
    proc_release(p);
    return pid;
}

/* Under mu: reserve the fd before dropping the lock. Wake pipes are lazy,
 * above stderr (zero means absent), and never drained. One byte wakes all
 * pollers, including those between acquiring the fd and entering poll.
 * make_pipe_cloexec uses atomic pipe2 or the fork lock around pipe + fcntl. */
static int prepare_io(int fd, int wake[2]) {
    if (fd < 0) return 0;
    if (!wake[0]) {
        int pair[2];
#ifdef __linux__
        /* The non-Linux helper takes this lock itself. */
        pthread_rwlock_rdlock(&g_fd_fork_rwlock);
#endif
        int rc = make_pipe_cloexec(pair);
#ifdef __linux__
        pthread_rwlock_unlock(&g_fd_fork_rwlock);
#endif
        if (rc < 0) return -1;
        wake[0] = pair[0];
        wake[1] = pair[1];
    }
    int flags = fcntl(fd, F_GETFL);
    if (flags < 0) return -1;
    return (flags & O_NONBLOCK) ? 0 : fcntl(fd, F_SETFL, flags | O_NONBLOCK);
}

static void finish_close(PionProc *p) {
    if (p->stdin_closed && !p->writers && p->stdin_fd >= 0) {
        close(p->stdin_fd);
        p->stdin_fd = -1;
    }
    if (p->closed && !p->readers) {
        if (p->stdout_fd >= 0) close(p->stdout_fd);
        if (p->stderr_fd >= 0) close(p->stderr_fd);
        p->stdout_fd = p->stderr_fd = -1;
        if (!p->writers && p->pty_fd >= 0) {
            close(p->pty_fd);
            p->pty_fd = -1;
        }
    }
}

static void request_close(PionProc *p, int all) {
    if (!p->stdin_closed) {
        p->stdin_closed = 1;
        if (p->wake_in[0]) {
            while (write(p->wake_in[1], "x", 1) < 0 && errno == EINTR) {}
        }
    }
    if (all && !p->closed) {
        p->closed = 1;
        if (p->wake[0]) {
            while (write(p->wake[1], "x", 1) < 0 && errno == EINTR) {}
        }
    }
    finish_close(p);
}

static void io_release(PionProc *p, int writing) {
    pthread_mutex_lock(&p->mu);
    if (writing) p->writers--;
    else p->readers--;
    finish_close(p);
    pthread_mutex_unlock(&p->mu);
    proc_release(p);
}

int32_t pion_proc_read(int64_t h, int32_t stream, uint8_t *buf, int32_t max_bytes,
                       int32_t timeout_ms, char *err_buf, int32_t err_cap) {
    if (!buf || max_bytes <= 0) {
        set_err(err_buf, err_cap, BADARG, "max_bytes must be > 0");
        return -2;
    }
    PionProc *p = slot_acquire(h);
    if (!p) {
        set_err(err_buf, err_cap, BADARG, "process handle is closed");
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
    if (p->closed) fd = -1;
    if (prepare_io(fd, p->wake) < 0) {
        int e = errno;
        pthread_mutex_unlock(&p->mu);
        set_errno_err(err_buf, err_cap, "preparing read failed", e);
        proc_release(p);
        return -2;
    }
    if (fd >= 0) p->readers++;
    pthread_mutex_unlock(&p->mu);
    if (fd < 0) {
        proc_release(p);
        return 0;
    }

    int64_t deadline = timeout_ms > 0 ? (monotonic_ms() + (int64_t)timeout_ms) : 0;

    int32_t result = -2;
    for (;;) {
        int rem = timeout_ms;
        if (timeout_ms > 0) {
            int64_t left = deadline - monotonic_ms();
            if (left <= 0) { result = -1; break; }
            rem = (int)left;
        }
        struct pollfd pf[] = {{fd, POLLIN, 0}, {p->wake[0], POLLIN, 0}};
        int pr = poll(pf, 2, rem);
        if (pr < 0) {
            if (errno == EINTR) continue;
            set_errno_err(err_buf, err_cap, "poll failed", errno);
            break;
        }
        if (!pr) { result = -1; break; }
        if (pf[1].revents || !(pf[0].revents & POLLIN)) { result = 0; break; }
        ssize_t n = read(fd, buf, (size_t)max_bytes);
        if (n >= 0) { result = (int32_t)n; break; }
        if (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) continue;
        if (is_pty && errno == EIO) { result = 0; break; }
        set_errno_err(err_buf, err_cap, "read failed", errno);
        break;
    }
    io_release(p, 0);
    return result;
}

/* Writes to the child's stdin (a pipe) or to the PTY.
 * stdin pipe: poll for space, retry on EINTR or EAGAIN; `timeout_ms`
 * must be < 0 (a deadline is only for a PTY).
 * PTY (the master is non-blocking): poll() comes before every write(), so a
 * hang-up is seen before anything is written. POLLHUP (with or without
 * POLLOUT: Linux reports both once nothing holds the slave, and a write()
 * then "succeeds" into a terminal nobody reads, or says EAGAIN) is `EIO`;
 * POLLERR / POLLNVAL go to write(), which reports the kernel's error.
 * `timeout_ms < 0` waits in poll() as long as it takes and writes all of
 * `buf`. `timeout_ms >= 0` waits at most that long on the monotonic clock
 * (0, or a deadline already passed: one look) and returns what fits then
 * (1..len) without waiting again; no room is a `TimedOut` record.
 * Bytes written before an error or the deadline are returned as the count
 * (the error comes back on the next call). -1 with a record in `err_buf`. */
int32_t pion_proc_write_timeout(int64_t h, const uint8_t *buf, int32_t len, int32_t timeout_ms,
                                char *err_buf, int32_t err_cap) {
    pthread_once(&g_sigpipe_once, pion_proc_ignore_sigpipe);
    if (len < 0) {
        set_err(err_buf, err_cap, BADARG, "negative write length");
        return -1;
    }
    if (len == 0) return 0;
    if (!buf) {
        set_err(err_buf, err_cap, BADARG, "null write buffer");
        return -1;
    }

    PionProc *p = slot_acquire(h);
    if (!p) {
        set_err(err_buf, err_cap, BADARG, "process handle is closed");
        return -1;
    }

    pthread_mutex_lock(&p->mu);
    int is_pty = p->is_pty;
    int fd = is_pty ? p->pty_fd : p->stdin_fd;
    if (p->stdin_closed) fd = -1;
    if (fd < 0 || (!is_pty && timeout_ms >= 0)) {
        pthread_mutex_unlock(&p->mu);
        set_err(err_buf, err_cap, BADARG, fd < 0 ? (is_pty ? "pty is closed" : "stdin is closed") :
                "a write timeout is only for a PTY");
        proc_release(p);
        return -1;
    }
    if (prepare_io(fd, p->wake_in) < 0) {
        int e = errno;
        pthread_mutex_unlock(&p->mu);
        set_errno_err(err_buf, err_cap, "preparing write failed", e);
        proc_release(p);
        return -1;
    }
    p->writers++;
    pthread_mutex_unlock(&p->mu);

    int64_t deadline = timeout_ms > 0 ? monotonic_ms() + (int64_t)timeout_ms : 0;
    int32_t done = 0;
    int err = 0;              /* errno to report (0: none) */
    const char *what = NULL;  /* its context */
    int last_look = 0;        /* the deadline has passed: the next poll() is the last */
    for (;;) {
        int rem = -1;
        if (timeout_ms >= 0) {
            if (done > 0 || timeout_ms == 0 || last_look) {
                rem = 0;
            } else {
                int64_t left = deadline - monotonic_ms();
                rem = left <= 0 ? 0 : (left > (int64_t)INT_MAX ? INT_MAX : (int)left);
            }
        }
        struct pollfd pf[] = {{fd, POLLOUT, 0}, {p->wake_in[0], POLLIN, 0}};
        int pr = poll(pf, 2, rem);
        if (pr > 0 && pf[1].revents) {
            err = EPIPE;
            what = "input is closed";
            break;
        }
        if (pr < 0) {
            if (errno == EINTR) continue;
            err = errno;
            what = "poll failed";
            break;
        }
        /* A closed pipe reader can give POLLHUP on Darwin. Let write
         * report EPIPE there. Only a PTY can accept a write after hangup. */
        if (is_pty && (pf[0].revents & POLLHUP)) {
            err = EIO;
            what = "write failed: the terminal was hung up";
            break;
        }
        if (pr == 0) break; /* no room by the deadline */
        ssize_t n = write(fd, buf + done, (size_t)(len - done));
        if (n > 0) {
            done += (int32_t)n;
            if (done == len) break;
            continue; /* a bounded call takes what fits now (rem 0), then returns */
        }
        if (n < 0 && errno == EINTR) continue;
        if (n < 0 && errno != EAGAIN && errno != EWOULDBLOCK) {
            err = errno;
            what = "write failed";
            break;
        }
        if (!(pf[0].revents & POLLOUT)) {
            /* POLLERR / POLLNVAL and still EAGAIN: never a wait or a loop. */
            err = EIO;
            what = "write failed";
            break;
        }
        /* EAGAIN although poll() said POLLOUT (a race with another writer, or
         * room smaller than asked for). Without time left: one more look
         * (rem 0), which tells a hang-up from a full terminal, then stop. */
        if (timeout_ms >= 0) {
            if (last_look || done > 0) break;
            if (timeout_ms == 0 || deadline - monotonic_ms() <= 0) last_look = 1;
        }
    }
    io_release(p, 1);
    if (done > 0) return done;
    if (err != 0) {
        set_errno_err(err_buf, err_cap, what, err);
        return -1;
    }
    set_errf(err_buf, err_cap, PION_IOERR_TIMED_OUT, 0, "pty write timed out after %d ms", (int)timeout_ms);
    return -1;
}

int32_t pion_proc_write(int64_t h, const uint8_t *buf, int32_t len,
                        char *err_buf, int32_t err_cap) {
    return pion_proc_write_timeout(h, buf, len, -1, err_buf, err_cap);
}

void pion_proc_close_stdin(int64_t h) {
    PionProc *p = slot_acquire(h);
    if (!p) return;
    pthread_mutex_lock(&p->mu);
    if (!p->is_pty) request_close(p, 0);
    pthread_mutex_unlock(&p->mu);
    proc_release(p);
}

int32_t pion_proc_pty_resize(int64_t h, int32_t cols, int32_t rows,
                             char *err_buf, int32_t err_cap) {
    if (cols <= 0 || rows <= 0 || cols > 65535 || rows > 65535) {
        set_err(err_buf, err_cap, BADARG, "pty cols and rows must be > 0");
        return -1;
    }
    PionProc *p = slot_acquire(h);
    if (!p) {
        set_err(err_buf, err_cap, BADARG, "pty handle is closed");
        return -1;
    }
    pthread_mutex_lock(&p->mu);
    int fd = p->is_pty && !p->closed ? p->pty_fd : -1;
    if (fd >= 0) p->readers++;
    pthread_mutex_unlock(&p->mu);
    if (fd < 0) {
        set_err(err_buf, err_cap, BADARG, "pty is closed");
        proc_release(p);
        return -1;
    }
    struct winsize ws;
    memset(&ws, 0, sizeof(ws));
    ws.ws_col = (unsigned short)cols;
    ws.ws_row = (unsigned short)rows;
    if (ioctl(fd, TIOCSWINSZ, &ws) != 0) {
        set_errno_err(err_buf, err_cap, "TIOCSWINSZ failed", errno);
        io_release(p, 0);
        return -1;
    }
    io_release(p, 0);
    return 0;
}

int32_t pion_proc_wait(int64_t h, int32_t block, int32_t *out_kind, int32_t *out_code,
                       char *err_buf, int32_t err_cap) {
    PionProc *p = slot_acquire(h);
    if (!p) {
        set_err(err_buf, err_cap, BADARG, "process handle is closed");
        return -1;
    }
    pthread_mutex_lock(&p->mu);
    pid_t pid = p->pid;
    pthread_mutex_unlock(&p->mu);
    int32_t rc = reap_now(p, pid, block, out_kind, out_code, err_buf, err_cap);
    proc_release(p);
    return rc;
}

int32_t pion_proc_signal_tree(int64_t h, int32_t force, char *err_buf, int32_t err_cap) {
    PionProc *p = slot_acquire(h);
    if (!p) {
        return 0; /* already closed */
    }
    pthread_mutex_lock(&p->mu);
    int sig = force ? SIGKILL : SIGTERM;
    pid_t pgid = p->pgid;
    int failed = !p->reaped && (pgid > 0 || p->pid > 0) &&
                 pion_proc_kill_target(pgid, p->pid, sig) != 0;
    int e = errno;
    pthread_mutex_unlock(&p->mu);
    if (failed) {
        set_errno_err(err_buf, err_cap, pgid > 0 ? "kill process group failed" : "kill child failed", e);
        proc_release(p);
        return -1;
    }
    proc_release(p);
    return 0;
}

/* `child_signal_tree`: `sig` to the child's process group when it leads one
 * (child_spawn, PTY, new_process_group), else to its PID. 0 also when the
 * child was already reaped or nothing is left to signal (ESRCH). */
int32_t pion_proc_signal_tree_sig(int64_t h, int32_t sig, char *err_buf, int32_t err_cap) {
    if (sig < 0 || sig >= NSIG) {
        set_errf(err_buf, err_cap, BADARG, 0, "invalid signal %d", (int)sig);
        return -1;
    }
    PionProc *p = slot_acquire(h);
    if (!p) {
        set_err(err_buf, err_cap, BADARG, "process handle is closed");
        return -1;
    }
    pthread_mutex_lock(&p->mu);
    pid_t pgid = p->pgid;
    int failed = !p->reaped && (pgid > 0 || p->pid > 0) &&
                 pion_proc_kill_target(pgid, p->pid, sig) != 0;
    int e = errno;
    pthread_mutex_unlock(&p->mu);
    if (failed) {
        set_errno_err(err_buf, err_cap, pgid > 0 ? "kill process group failed" : "kill child failed", e);
        proc_release(p);
        return -1;
    }
    proc_release(p);
    return 0;
}

void pion_proc_close(int64_t h) {
    uint64_t raw = (uint64_t)h;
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
    request_close(p, 1);
    int reaped = p->reaped;
    pid_t pid = p->pid;
    pthread_mutex_unlock(&p->mu);

    if (!reaped && pid > 0) {
        char ignored[64];
        (void)reap_now(p, pid, 0, NULL, NULL, ignored, (int32_t)sizeof(ignored));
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
        set_err(err_buf, err_cap, BADARG, "argv must not be empty");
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
    int32_t stage = STAGE_EXEC;
    const char *what = NULL;

    (void)fflush(NULL);
    if (cwd && cwd[0] != '\0') {
        /* Without a way back, do not move: a failure must leave the cwd. */
        saved_cwd = open(".", O_RDONLY | O_CLOEXEC);
        if (saved_cwd < 0) {
            e = errno;
            what = "exec: cannot save the current directory";
            stage = 0;
            goto undo;
        }
        if (chdir(cwd) != 0) {
            e = errno;
            stage = STAGE_CHDIR;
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
                stage = 0;
                goto undo;
            }
            std_was_closed[i] = 1;
        }
        if (dup2(sio.fd[i], i) < 0) {
            e = errno;
            stage = STAGE_REDIRECT;
            goto undo;
        }
    }
    if (flags & 1) {
        pid_t before = getpgrp();
        if (before != getpid()) {
            if (setpgid(0, 0) != 0) {
                e = errno;
                stage = STAGE_SETPGID;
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
    /* Every change is undone before the Err returns; a working directory
     * that cannot be restored is said in that Err (the launch error keeps
     * its kind). */
    int cwd_err = 0;
    if (saved_cwd >= 0) {
        if (fchdir(saved_cwd) != 0) cwd_err = errno;
        close(saved_cwd);
    }
    stdio_close(&sio);
    if (stage == 0) {
        set_errno_err(err_buf, err_cap, what, e);
    } else {
        /* chdir already went back: classify the program against `cwd`. */
        report_launch_error(err_buf, err_cap, "exec failed", stage, e, exec_path, cwd);
    }
    if (cwd_err != 0) {
        append_err(err_buf, err_cap, "; the previous working directory could not be restored: %s", strerror(cwd_err));
    }
    free(exec_path);
    free_str_vec(c_envp);
    free_str_vec(c_argv);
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
        set_err(err_buf, err_cap, BADARG, "argv must not be empty");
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

    /* Records on the control pipe: {0, pid, 0} from the intermediate child,
     * {1, stage, errno} from a failing step. */
    sigset_t old_mask;
    block_signals(&old_mask);
    pthread_rwlock_wrlock(&g_fd_fork_rwlock);
    pid_t mid = fork();
    if (mid == 0) {
        /* Intermediate child: async-signal-safe calls only. Never touch g_fd_fork_rwlock. */
        close(ctl_p[0]);
        int32_t rec[3] = {1, STAGE_SETSID, 0};
        if (setsid() < 0) {
            rec[2] = errno;
            ctl_write(ctl_p[1], rec, sizeof(rec));
            _exit(127);
        }
        pid_t pid = fork();
        if (pid == 0) {
            (void)signal(SIGHUP, SIG_DFL);
            child_reset_signals(&old_mask, 1);
            rec[1] = STAGE_REDIRECT;
            if (stdio_apply_child(&sio) == 0) {
                rec[1] = STAGE_CHDIR;
                if (!child_cwd || chdir(child_cwd) == 0) {
                    rec[1] = STAGE_EXEC;
                    execve(exec_path, c_argv, c_envp);
                }
            }
            rec[2] = errno;
            ctl_write(ctl_p[1], rec, sizeof(rec));
            _exit(127);
        }
        if (pid < 0) {
            rec[1] = STAGE_FORK;
            rec[2] = errno;
        } else {
            rec[0] = 0;
            rec[1] = (int32_t)pid;
        }
        ctl_write(ctl_p[1], rec, sizeof(rec));
        _exit(pid < 0 ? 127 : 0);
    }
    int fork_err = errno;
    pthread_rwlock_unlock(&g_fd_fork_rwlock);
    unblock_signals(&old_mask);
    close(ctl_p[1]);
    stdio_close(&sio);
    free_str_vec(c_envp);
    free_str_vec(c_argv);
    if (mid < 0) {
        close(ctl_p[0]);
        free(exec_path);
        set_errno_err(err_buf, err_cap, "fork failed", fork_err);
        return -1;
    }
    int st = 0;
    while (waitpid(mid, &st, 0) < 0 && errno == EINTR) {}

    /* EOF once the intermediate child exited and the grandchild exec'd (or
     * exited): the write ends are close-on-exec. */
    int32_t pid = -1;
    int32_t fail_stage = 0;
    int child_err = 0;
    for (;;) {
        int32_t rec[3];
        ssize_t got = 0;
        while (got < (ssize_t)sizeof(rec)) {
            ssize_t r = read(ctl_p[0], (char *)rec + got, sizeof(rec) - (size_t)got);
            if (r < 0 && errno == EINTR) continue;
            if (r <= 0) break;
            got += r;
        }
        if (got != (ssize_t)sizeof(rec)) break;
        if (rec[0] == 0) {
            pid = rec[1];
        } else if (fail_stage == 0) {
            fail_stage = rec[1];
            child_err = rec[2] ? rec[2] : EIO;
        }
    }
    close(ctl_p[0]);
    if (fail_stage != 0 || pid <= 0) {
        if (fail_stage == 0) {
            set_errno_err(err_buf, err_cap, "spawn_detached failed", EIO);
        } else {
            report_launch_error(err_buf, err_cap, "spawn_detached failed", fail_stage, child_err, exec_path, child_cwd);
        }
        free(exec_path);
        return -1;
    }
    free(exec_path);
    return pid;
}

/* ---- PID operations ---------------------------------------------------- */

int32_t pion_proc_pid_signal(int32_t pid, int32_t sig, char *err_buf, int32_t err_cap) {
    if (pid <= 0) {
        set_err(err_buf, err_cap, BADARG, "pid must be > 0");
        return -1;
    }
    if (sig < 0 || sig > 64) {
        set_errf(err_buf, err_cap, BADARG, 0, "invalid signal %d", (int)sig);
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

int32_t pion_proc_pgid_signal(int32_t pgid, int32_t sig, char *err_buf, int32_t err_cap) {
    if (pgid <= 0) {
        set_err(err_buf, err_cap, BADARG, "pgid must be > 0");
        return -1;
    }
    if (pgid == 1) {
        set_err(err_buf, err_cap, BADARG, "pgid 1 is rejected (kill(-1) would broadcast)");
        return -1;
    }
    if (sig < 0 || sig > 64) {
        set_errf(err_buf, err_cap, BADARG, 0, "invalid signal %d", (int)sig);
        return -1;
    }
    if (kill((pid_t)(-pgid), sig) != 0) {
        int err = errno;
#ifdef __APPLE__
        if (err == EPERM && pgrp_has_only_zombies((pid_t)pgid)) {
            err = ESRCH;
        }
#endif
        char ctx[64];
        snprintf(ctx, sizeof(ctx), "kill(%d, %d) failed", -(int)pgid, (int)sig);
        set_errno_err(err_buf, err_cap, ctx, err);
        return -1;
    }
    return 0;
}

static int pid_exists(pid_t pid) {
    return kill(pid, 0) == 0 || errno == EPERM;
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
    if (exited_peek((pid_t)pid, &si) == 0 && si.si_pid == (pid_t)pid) {
        return 0;
    }
    /* Check existence last: a zombie can pass kill(pid, 0) and then be
     * reaped before we read its state, making it look alive. */
    if (is_zombie((pid_t)pid)) return 0;
    return pid_exists((pid_t)pid);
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
        set_err(err_buf, err_cap, BADARG, "pid must be > 0");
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
        set_err(err_buf, err_cap, OOM, "out of memory");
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
        set_err(err_buf, err_cap, OOM, "out of memory");
    }
    free(cwd);
    free(path);
    return out;
}

char *pion_proc_look_path(const char *name, int32_t name_len, char *err_buf, int32_t err_cap) {
    if (!name || name_len <= 0 || strlen(name) != (size_t)name_len) {
        set_err(err_buf, err_cap, BADARG, "look_path: name must be non-empty and NUL-free");
        return NULL;
    }
    if (strchr(name, '/') != NULL) {
        struct stat st;
        if (stat(name, &st) != 0) {
            int e = errno;
            set_errf(err_buf, err_cap, pion_ioerr_kind_from_errno(e), e, "look_path: %s: %s", name, strerror(e));
            return NULL;
        }
        if (S_ISDIR(st.st_mode)) {
            set_errf(err_buf, err_cap, PION_IOERR_IS_A_DIRECTORY, 0, "look_path: %s: is a directory", name);
            return NULL;
        }
        if (access(name, X_OK) != 0) {
            set_errf(err_buf, err_cap, PION_IOERR_PERMISSION_DENIED, EACCES, "look_path: %s: not executable", name);
            return NULL;
        }
        size_t n = strlen(name);
        char *copy = (char *)malloc(n + 1u);
        if (!copy) {
            set_err(err_buf, err_cap, OOM, "out of memory");
            return NULL;
        }
        memcpy(copy, name, n + 1u);
        return absolutize(copy, err_buf, err_cap);
    }
    char *found = resolve_exec_path(name, get_host_environ(), 0, err_buf, err_cap);
    return found ? absolutize(found, err_buf, err_cap) : NULL;
}

/* ---- Waiting for our own child with a timeout ---------------------------
 * 1 = exited (status in out_kind / out_code), 0 = still running at the
 * deadline (timeout_ms < 0: none; 0: only checks), -1 = error. Blocks on
 * the kernel's exit notification for the PID (pidfd / kqueue NOTE_EXIT, as
 * pid_wait_exit) and then reaps with waitpid; polls waitpid with a 1 ms ..
 * 20 ms backoff only where no notification exists. Our unreaped child's PID
 * cannot be reused, so the notification is for this very process. */
/* Bind the notifier to this child before another thread can reap it. */
static int child_notifier(PionProc *p) {
    pthread_mutex_lock(&p->mu);
    int fd = p->reaped ? -2 : exit_notifier(p->pid);
    pthread_mutex_unlock(&p->mu);
    return fd;
}

int32_t pion_proc_wait_timeout(int64_t h, int32_t timeout_ms, int32_t *out_kind, int32_t *out_code,
                               char *err_buf, int32_t err_cap) {
    PionProc *p = slot_acquire(h);
    if (!p) {
        set_err(err_buf, err_cap, BADARG, "process handle is closed");
        return -1;
    }
    pthread_mutex_lock(&p->mu);
    pid_t pid = p->pid;
    pthread_mutex_unlock(&p->mu);
    int rc = reap_now(p, pid, 0, out_kind, out_code, err_buf, err_cap);
    if (rc != 0 || timeout_ms == 0) {
        proc_release(p);
        return rc;
    }
    if (timeout_ms < 0) {
        rc = reap_now(p, pid, 1, out_kind, out_code, err_buf, err_cap);
        proc_release(p);
        return rc;
    }
    int64_t deadline = monotonic_ms() + (int64_t)timeout_ms;
    int nfd = child_notifier(p);
    if (nfd >= 0) {
        int r = wait_notifier(nfd, timeout_ms, deadline);
        int e = errno;
        close(nfd);
        if (r < 0) {
            set_errno_err(err_buf, err_cap, "waiting for process exit failed", e);
            proc_release(p);
            return -1;
        }
        /* Fired: the child has exited, so a blocking waitpid returns at
         * once (NOTE_EXIT can fire a moment before it is a zombie). */
        rc = reap_now(p, pid, r == 1, out_kind, out_code, err_buf, err_cap);
        proc_release(p);
        return rc;
    }
    if (nfd == -2) {
        rc = reap_now(p, pid, 1, out_kind, out_code, err_buf, err_cap);
        proc_release(p);
        return rc;
    }
    long step_ms = 1;
    for (;;) {
        int64_t left = deadline - monotonic_ms();
        if (left <= 0) break;
        long nap = left < step_ms ? (long)left : step_ms;
        struct timespec ts = {nap / 1000, (nap % 1000) * 1000000L};
        while (nanosleep(&ts, &ts) != 0 && errno == EINTR) {}
        rc = reap_now(p, pid, 0, out_kind, out_code, err_buf, err_cap);
        if (rc != 0) break;
        if (step_ms < 20) step_ms *= 2;
    }
    proc_release(p);
    return rc;
}

/* ---- child_terminate's waits -------------------------------------------------
 * child_terminate kills what is left of the child's process group while the
 * child is still an unreaped zombie: a zombie keeps its PID, so the group id
 * cannot be reused by an unrelated process between the wait and the kill.
 * These two never reap. */

/* 1 when the child was reaped already (its status out), 0 when not. */
int32_t pion_proc_reaped(int64_t h, int32_t *out_kind, int32_t *out_code) {
    PionProc *p = slot_acquire(h);
    if (!p) return -1;
    pthread_mutex_lock(&p->mu);
    int done = p->reaped;
    if (done) {
        if (out_kind) *out_kind = p->exit_kind;
        if (out_code) *out_code = p->exit_code;
    }
    pthread_mutex_unlock(&p->mu);
    proc_release(p);
    return done ? 1 : 0;
}

/* `pid`, a child of ours: 1 when it has exited and waits to be reaped
 * (waitid WNOWAIT: the status stays for waitpid), 0 while it runs, 2 when it
 * is no longer ours to wait for (ECHILD: reaped by someone else — SIGCHLD
 * ignored, SA_NOCLDWAIT, another waitpid(-1) in the process). In that last
 * case no zombie holds the PID, so nothing may be sent to its group. */
static int exited_noreap(pid_t pid) {
    siginfo_t si;
    memset(&si, 0, sizeof(si));
    int r;
    do {
        r = exited_peek(pid, &si);
    } while (r != 0 && errno == EINTR);
    if (r != 0) return errno == ECHILD ? 2 : 0;
    return si.si_pid == pid ? 1 : 0;
}

/* Waits until the child has exited, without reaping it: 1 exited (a zombie
 * holds its PID, or this handle reaped it already), 0 still running at the
 * deadline (timeout_ms 0: look once; < 0: no deadline), 2 gone without this
 * handle reaping it (see exited_noreap), -1 on error. The kernel's exit
 * notification (pidfd / kqueue NOTE_EXIT) when there is one, else waitid
 * polling with a 1 ms .. 20 ms backoff; NOTE_EXIT can fire a moment before the
 * child is a zombie, so a fired notification is followed by the same polling
 * until waitid sees it. A concurrent reap publishes the cached status under mu. */
static int32_t noreap_state(PionProc *p, pid_t pid) {
    pthread_mutex_lock(&p->mu);
    int state = p->reaped ? 1 : exited_noreap(pid);
    pthread_mutex_unlock(&p->mu);
    return state;
}

int32_t pion_proc_wait_exit_noreap(int64_t h, int32_t timeout_ms, char *err_buf, int32_t err_cap) {
    PionProc *p = slot_acquire(h);
    if (!p) {
        set_err(err_buf, err_cap, BADARG, "process handle is closed");
        return -1;
    }
    pthread_mutex_lock(&p->mu);
    pid_t pid = p->pid;
    pthread_mutex_unlock(&p->mu);
    int32_t st = noreap_state(p, pid);
    if (st != 0 || timeout_ms == 0) {
        proc_release(p);
        return st;
    }
    int64_t deadline = timeout_ms > 0 ? monotonic_ms() + (int64_t)timeout_ms : 0;
    int fired = 0;
    int nfd = child_notifier(p);
    if (nfd >= 0) {
        int r = wait_notifier(nfd, timeout_ms, deadline);
        int e = errno;
        close(nfd);
        if (r < 0) {
            set_errno_err(err_buf, err_cap, "waiting for process exit failed", e);
            proc_release(p);
            return -1;
        }
        if (r == 0) {
            st = noreap_state(p, pid);
            proc_release(p);
            return st;
        }
        fired = 1;
    } else if (nfd == -2) {
        fired = 1;
    }
    /* After a notification the zombie appears within moments: allow a second
     * past the deadline for that. */
    int64_t limit = fired ? monotonic_ms() + 1000 : deadline;
    long step_ms = 1;
    for (;;) {
        st = noreap_state(p, pid);
        if (st != 0) {
            proc_release(p);
            return st;
        }
        long nap = step_ms;
        if (limit > 0 || fired) {
            int64_t left = limit - monotonic_ms();
            if (left <= 0) break;
            if (left < nap) nap = (long)left;
        }
        struct timespec ts = {nap / 1000, (nap % 1000) * 1000000L};
        while (nanosleep(&ts, &ts) != 0 && errno == EINTR) {}
        if (step_ms < 20) step_ms *= 2;
    }
    proc_release(p);
    return 0;
}

/* ---- child_wait_event ------------------------------------------------------
 * One wait for whichever comes first: the child exits (1, status out), the
 * termination self-pipe of std/os becomes readable (2), its signal_notify
 * pipe becomes readable (3), or the deadline (0; timeout_ms < 0: none). The
 * pipes (`term_fd` / `notify_fd`, -1 = none) come from std/os's
 * pion_os_signal_handles (std/os/csrc/os_posix.c) and are never read here:
 * the Pion side takes the signal through std/os. Linux poll(pidfd, pipes);
 * Apple one kqueue with EVFILT_PROC NOTE_EXIT + EVFILT_READ; without a
 * notification it polls waitpid with a 1 ms .. 20 ms backoff, still waking
 * on the pipes at once. A child exit is reported before a signal. */
static int fd_readable(int fd) {
    if (fd < 0) return 0;
    struct pollfd pfd;
    pfd.fd = fd;
    pfd.events = POLLIN;
    pfd.revents = 0;
    return poll(&pfd, 1, 0) > 0 && (pfd.revents & POLLIN);
}

/* child_wait_event's per-child mark: the termination signal std/os recorded
 * is reported at most once per child. `set`: mark it. Returns the mark
 * before the call (-1 for a closed handle). */
int32_t pion_proc_term_mark(int64_t h, int32_t set) {
    PionProc *p = slot_acquire(h);
    if (!p) return -1;
    pthread_mutex_lock(&p->mu);
    int32_t was = p->term_reported;
    if (set) p->term_reported = 1;
    pthread_mutex_unlock(&p->mu);
    proc_release(p);
    return was;
}

int32_t pion_proc_wait_event(int64_t h, int32_t timeout_ms, int64_t term_fd64, int64_t notify_fd64,
                             int32_t *out_kind, int32_t *out_code, char *err_buf, int32_t err_cap) {
    int term_fd = (int)term_fd64, notify_fd = (int)notify_fd64;
    PionProc *p = slot_acquire(h);
    if (!p) {
        set_err(err_buf, err_cap, BADARG, "process handle is closed");
        return -1;
    }
    pthread_mutex_lock(&p->mu);
    pid_t pid = p->pid;
    pthread_mutex_unlock(&p->mu);
    int rc = reap_now(p, pid, 0, out_kind, out_code, err_buf, err_cap);
    if (rc != 0) {
        proc_release(p);
        return rc;
    }
    if (fd_readable(term_fd)) rc = 2;
    else if (fd_readable(notify_fd)) rc = 3;
    if (rc != 0 || timeout_ms == 0) {
        proc_release(p);
        return rc;
    }
    int64_t deadline = timeout_ms > 0 ? monotonic_ms() + (int64_t)timeout_ms : 0;
    int nfd = child_notifier(p);
    if (nfd == -2) {
        rc = reap_now(p, pid, 1, out_kind, out_code, err_buf, err_cap);
        proc_release(p);
        return rc;
    }
#if defined(__APPLE__)
    if (nfd >= 0) {
        struct kevent ch[2];
        int nch = 0;
        if (term_fd >= 0) EV_SET(&ch[nch++], (uintptr_t)term_fd, EVFILT_READ, EV_ADD, 0, 0, NULL);
        if (notify_fd >= 0) EV_SET(&ch[nch++], (uintptr_t)notify_fd, EVFILT_READ, EV_ADD, 0, 0, NULL);
        if (nch > 0 && kevent(nfd, ch, nch, NULL, 0, NULL) != 0) {
            int e = errno;
            close(nfd);
            set_errno_err(err_buf, err_cap, "kevent failed", e);
            proc_release(p);
            return -1;
        }
    }
#endif
    long step_ms = 1;
    for (;;) {
        int wait_ms = -1;
        if (timeout_ms > 0) {
            int64_t left = deadline - monotonic_ms();
            if (left <= 0) {
                rc = 0;
                break;
            }
            wait_ms = left > INT_MAX ? INT_MAX : (int)left;
        }
        if (nfd < 0 && (wait_ms < 0 || wait_ms > step_ms)) wait_ms = (int)step_ms; /* no notification: backoff */
        int exited = 0, term = 0, notify = 0, n;
#if defined(__APPLE__)
        if (nfd >= 0) {
            struct kevent out[3];
            struct timespec ts = {wait_ms / 1000, (long)(wait_ms % 1000) * 1000000L};
            n = kevent(nfd, NULL, 0, out, 3, wait_ms < 0 ? NULL : &ts);
            for (int i = 0; i < n; i++) {
                if (out[i].filter == EVFILT_PROC) exited = 1;
                else if ((int)out[i].ident == term_fd) term = 1;
                else if ((int)out[i].ident == notify_fd) notify = 1;
            }
        } else
#endif
        {
            struct pollfd pf[3];
            int map[3];
            nfds_t m = 0;
            if (nfd >= 0) { pf[m].fd = nfd; pf[m].events = POLLIN; pf[m].revents = 0; map[m++] = 0; }
            if (term_fd >= 0) { pf[m].fd = term_fd; pf[m].events = POLLIN; pf[m].revents = 0; map[m++] = 1; }
            if (notify_fd >= 0) { pf[m].fd = notify_fd; pf[m].events = POLLIN; pf[m].revents = 0; map[m++] = 2; }
            n = poll(pf, m, wait_ms);
            for (nfds_t i = 0; n > 0 && i < m; i++) {
                if (!pf[i].revents) continue;
                if (map[i] == 0) exited = 1;
                else if (map[i] == 1) term = 1;
                else notify = 1;
            }
        }
        if (n < 0) {
            if (errno == EINTR) continue;
            set_errno_err(err_buf, err_cap, "waiting for the child or a signal failed", errno);
            rc = -1;
            break;
        }
        /* The child first: an exit that raced a signal is never hidden. */
        rc = reap_now(p, pid, exited, out_kind, out_code, err_buf, err_cap);
        if (rc != 0) break;
        if (term) { rc = 2; break; }
        if (notify) { rc = 3; break; }
        if (nfd < 0 && step_ms < 20) step_ms *= 2;
    }
    if (nfd >= 0) close(nfd);
    proc_release(p);
    return rc;
}

/* ---- pid_exe --------------------------------------------------------------
 * The absolute path of the executable process `pid` runs. Linux / Android
 * readlink("/proc/<pid>/exe") (a file deleted since is reported with the
 * kernel's " (deleted)" suffix); macOS proc_pidpath. NotFound for a missing
 * process and for one without an executable (a kernel thread, a zombie),
 * PermissionDenied when it is not ours to inspect; iOS: Unsupported. */
char *pion_proc_pid_exe(int32_t pid, char *err_buf, int32_t err_cap) {
    if (pid <= 0) {
        set_err(err_buf, err_cap, BADARG, "pid must be > 0");
        return NULL;
    }
#if defined(__linux__)
    char link[64];
    snprintf(link, sizeof(link), "/proc/%d/exe", (int)pid);
    size_t cap = 256;
    for (;;) {
        char *buf = (char *)malloc(cap);
        if (!buf) {
            set_err(err_buf, err_cap, OOM, "out of memory");
            return NULL;
        }
        ssize_t n = readlink(link, buf, cap);
        if (n < 0) {
            int e = errno;
            free(buf);
            if (e == ENOENT) {
                if (!pid_exists((pid_t)pid)) {
                    set_errf(err_buf, err_cap, PION_IOERR_NOT_FOUND, ESRCH, "pid_exe(%d): no such process", (int)pid);
                } else {
                    set_errf(err_buf, err_cap, PION_IOERR_NOT_FOUND, e,
                             "pid_exe(%d): the process has no executable (a kernel thread or a zombie)", (int)pid);
                }
            } else {
                set_errf(err_buf, err_cap, pion_ioerr_kind_from_errno(e), e, "pid_exe(%d): readlink %s: %s",
                         (int)pid, link, strerror(e));
            }
            return NULL;
        }
        if ((size_t)n < cap) {
            buf[n] = '\0';
            return buf;
        }
        free(buf);
        if (cap >= (1u << 20)) {
            set_errf(err_buf, err_cap, PION_IOERR_INVALID_FILENAME, ENAMETOOLONG, "pid_exe(%d): path too long", (int)pid);
            return NULL;
        }
        cap *= 2;
    }
#elif defined(__APPLE__) && TARGET_OS_OSX
    char buf[PROC_PIDPATHINFO_MAXSIZE];
    int n = proc_pidpath((int)pid, buf, sizeof(buf));
    if (n <= 0) {
        int e = errno;
        if (!pid_exists((pid_t)pid)) {
            set_errf(err_buf, err_cap, PION_IOERR_NOT_FOUND, ESRCH, "pid_exe(%d): no such process", (int)pid);
        } else if (is_zombie((pid_t)pid) || e == ESRCH || e == 0) {
            set_errf(err_buf, err_cap, PION_IOERR_NOT_FOUND, e,
                     "pid_exe(%d): the process has no executable (a zombie)", (int)pid);
        } else {
            set_errf(err_buf, err_cap, pion_ioerr_kind_from_errno(e), e, "pid_exe(%d): proc_pidpath: %s",
                     (int)pid, strerror(e));
        }
        return NULL;
    }
    char *out = (char *)malloc((size_t)n + 1u);
    if (!out) {
        set_err(err_buf, err_cap, OOM, "out of memory");
        return NULL;
    }
    memcpy(out, buf, (size_t)n);
    out[n] = '\0';
    return out;
#else
    set_err(err_buf, err_cap, PION_IOERR_UNSUPPORTED, "pid_exe is not supported on this platform");
    return NULL;
#endif
}

/* ---- pid_start_time --------------------------------------------------------
 * An opaque value fixed when process `pid` started: the same for the whole
 * life of one process, different for a later process given the same PID.
 * Linux / Android: field 22 of /proc/<pid>/stat (clock ticks after boot,
 * counted after the last `)`, since the name may hold spaces and parens);
 * Apple: sysctl(KERN_PROC_PID) p_starttime in microseconds. NotFound for a
 * missing process and a zombie. 0 on success with *out set, -1 on error. */
int32_t pion_proc_pid_start_time(int32_t pid, int64_t *out, char *err_buf, int32_t err_cap) {
    if (pid <= 0) {
        set_err(err_buf, err_cap, BADARG, "pid must be > 0");
        return -1;
    }
#if defined(__linux__)
    char path[64];
    snprintf(path, sizeof(path), "/proc/%d/stat", (int)pid);
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) {
        int e = errno;
        if (e == ENOENT) {
            set_errf(err_buf, err_cap, PION_IOERR_NOT_FOUND, ESRCH, "pid_start_time(%d): no such process", (int)pid);
        } else {
            set_errf(err_buf, err_cap, pion_ioerr_kind_from_errno(e), e, "pid_start_time(%d): open %s: %s",
                     (int)pid, path, strerror(e));
        }
        return -1;
    }
    char buf[1024];
    ssize_t n;
    do {
        n = read(fd, buf, sizeof(buf) - 1);
    } while (n < 0 && errno == EINTR);
    int e = errno;
    close(fd);
    if (n <= 0) {
        /* ESRCH: the process went away between open and read. */
        set_errf(err_buf, err_cap, PION_IOERR_NOT_FOUND, n < 0 ? e : ESRCH, "pid_start_time(%d): no such process", (int)pid);
        return -1;
    }
    buf[n] = '\0';
    char *rp = strrchr(buf, ')');
    if (!rp || rp[1] != ' ') {
        set_errf(err_buf, err_cap, PION_IOERR_INVALID_DATA, 0, "pid_start_time(%d): unexpected %s", (int)pid, path);
        return -1;
    }
    char *cur = rp + 2; /* field 3: state */
    if (*cur == 'Z' || *cur == 'X') {
        set_errf(err_buf, err_cap, PION_IOERR_NOT_FOUND, ESRCH, "pid_start_time(%d): the process has exited (a zombie)", (int)pid);
        return -1;
    }
    for (int field = 3; field < 22; field++) {
        cur = strchr(cur, ' ');
        if (!cur) break;
        cur++;
    }
    /* Parse base-10 directly so glibc 2.38+ with _GNU_SOURCE does not redirect
     * strtoull to __isoc23_strtoull@GLIBC_2.38 in prebuilt Linux std objects. */
    char *end = cur;
    unsigned long long v = 0;
    if (cur) {
        while (*end >= '0' && *end <= '9') {
            unsigned d = (unsigned)(*end - '0');
            v = (v > (ULLONG_MAX - d) / 10ULL) ? ULLONG_MAX : v * 10ULL + d;
            end++;
        }
    }
    if (!cur || end == cur) {
        set_errf(err_buf, err_cap, PION_IOERR_INVALID_DATA, 0, "pid_start_time(%d): unexpected %s", (int)pid, path);
        return -1;
    }
    *out = (int64_t)v;
    return 0;
#elif defined(__APPLE__)
    int mib[4] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, (int)pid};
    struct kinfo_proc kp;
    size_t len = sizeof(kp);
    memset(&kp, 0, sizeof(kp));
    if (sysctl(mib, 4, &kp, &len, NULL, 0) != 0) {
        int e = errno;
        set_errf(err_buf, err_cap, pion_ioerr_kind_from_errno(e), e, "pid_start_time(%d): sysctl: %s", (int)pid, strerror(e));
        return -1;
    }
    if (len == 0 || kp.kp_proc.p_pid != (pid_t)pid) {
        set_errf(err_buf, err_cap, PION_IOERR_NOT_FOUND, ESRCH, "pid_start_time(%d): no such process", (int)pid);
        return -1;
    }
    if (kp.kp_proc.p_stat == SZOMB) {
        set_errf(err_buf, err_cap, PION_IOERR_NOT_FOUND, ESRCH, "pid_start_time(%d): the process has exited (a zombie)", (int)pid);
        return -1;
    }
    *out = (int64_t)kp.kp_proc.p_starttime.tv_sec * 1000000LL + (int64_t)kp.kp_proc.p_starttime.tv_usec;
    return 0;
#else
    (void)out;
    set_err(err_buf, err_cap, PION_IOERR_UNSUPPORTED, "pid_start_time is not supported on this platform");
    return -1;
#endif
}

/* Test hooks (not part of the Pion API). `_set_sigint_ignored`: set SIGINT
 * to SIG_IGN (1) or SIG_DFL (0), returning 1 when it was ignored before.
 * `_job_query`: Windows only (-1 here). */
int32_t pion_proc_test_set_sigint_ignored(int32_t ignore) {
    struct sigaction sa, old;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = ignore ? SIG_IGN : SIG_DFL;
    sigemptyset(&sa.sa_mask);
    if (sigaction(SIGINT, &sa, &old) != 0) return -1;
    return old.sa_handler == SIG_IGN ? 1 : 0;
}

/* Test hook (not part of the Pion API): Windows ConsoleFlags probe (-1 here). */
int32_t pion_proc_test_ignores_ctrl_c(void) {
    return -1;
}

/* Test hook (not part of the Pion API): Windows console probe (-1 here). */
int32_t pion_proc_test_has_console(void) {
    return -1;
}

/* Test hook (not part of the Pion API): Windows FreeConsole (-1 here). */
int32_t pion_proc_test_free_console(void) {
    return -1;
}

/* Test hooks (not part of the Pion API): Windows private-console Ctrl+C race (-1 here). */
int32_t pion_proc_test_alloc_private_console(void) {
    return -1;
}

int32_t pion_proc_test_send_ctrl_c_self(void) {
    return -1;
}

int32_t pion_proc_test_ctrlc_pause_arm(void) {
    return -1;
}

int32_t pion_proc_test_ctrlc_pause_wait(int32_t timeout_ms) {
    (void)timeout_ms;
    return -1;
}

int32_t pion_proc_test_ctrlc_guard_wait(int32_t timeout_ms) {
    (void)timeout_ms;
    return -1;
}

int32_t pion_proc_test_ctrlc_pause_wait_ok(void) {
    return -1;
}

int32_t pion_proc_test_ctrlc_pause_release(void) {
    return -1;
}

int32_t pion_proc_test_ctrlc_pause_cleanup(void) {
    return -1;
}

/* Test hook: wait for a read to hold its stream before closing. */
int32_t pion_proc_test_reading(int64_t h) {
    PionProc *p = slot_acquire(h);
    if (!p) return 0;
    pthread_mutex_lock(&p->mu);
    int reading = p->readers != 0;
    pthread_mutex_unlock(&p->mu);
    proc_release(p);
    return reading;
}

int32_t pion_proc_test_job_query(int64_t h, int32_t what) {
    (void)h;
    (void)what;
    return -1;
}

/* Test hook (not part of the Pion API): close(fd), like a daemon that shed
 * its standard streams. */
int32_t pion_proc_test_close_fd(int32_t fd) {
    return close(fd) == 0 ? 0 : -1;
}

/* Test hooks (not part of the Pion API), for the e2e app: the disposition
 * of `sig` in this process (0 default, 1 ignored, 2 caught, -1 error),
 * ignoring `sig`, and this thread's blocked mask as bits 1..63. */
int32_t pion_proc_test_sig_disposition(int32_t sig) {
    struct sigaction sa;
    if (sigaction(sig, NULL, &sa) != 0) return -1;
    if (sa.sa_handler == SIG_DFL) return 0;
    if (sa.sa_handler == SIG_IGN) return 1;
    return 2;
}

int32_t pion_proc_test_sig_ignore(int32_t sig) {
    return signal(sig, SIG_IGN) == SIG_ERR ? -1 : 0;
}

int32_t pion_proc_test_sig_default(int32_t sig) {
    return signal(sig, SIG_DFL) == SIG_ERR ? -1 : 0;
}

int64_t pion_proc_test_sig_mask(void) {
    sigset_t cur;
    if (pthread_sigmask(SIG_BLOCK, NULL, &cur) != 0) return -1;
    int64_t bits = 0;
    for (int s = 1; s < 64 && s < NSIG; s++) {
        if (sigismember(&cur, s) == 1) bits |= (int64_t)1 << s;
    }
    return bits;
}

int32_t pion_proc_test_sig_block(int32_t sig) {
    sigset_t one;
    sigemptyset(&one);
    sigaddset(&one, sig);
    return pthread_sigmask(SIG_BLOCK, &one, NULL) == 0 ? 0 : -1;
}

/* Test hook (not part of the Pion API): 1 when a child of ours has exited
 * and was never reaped (a zombie we leaked), 0 otherwise. One
 * waitid(P_ALL) look; on Darwin it may name a stopped child instead (see
 * exited_peek), which says nothing about the others: then each child
 * (proc_listchildpids) is looked at on its own. Nothing is consumed. */
int32_t pion_proc_test_unreaped(void) {
    siginfo_t si;
    memset(&si, 0, sizeof(si));
    if (waitid(P_ALL, 0, &si, WEXITED | WNOHANG | WNOWAIT) != 0) return 0; /* ECHILD: no children */
    if (si.si_pid == 0) return 0;
    if (is_exit_code(si.si_code)) return 1;
#if defined(__APPLE__) && TARGET_OS_OSX
    int cap = 256;
    for (;;) {
        pid_t *kids = (pid_t *)malloc((size_t)cap * sizeof(pid_t));
        if (!kids) return 0;
        int n = proc_listchildpids(getpid(), kids, cap * (int)sizeof(pid_t));
        if (n >= cap) { /* maybe more: ask again with room to spare */
            free(kids);
            cap *= 4;
            continue;
        }
        int found = 0;
        for (int i = 0; i < n && !found; i++) {
            siginfo_t one;
            if (exited_peek(kids[i], &one) == 0 && one.si_pid == kids[i]) found = 1;
        }
        free(kids);
        return found;
    }
#else
    return 0;
#endif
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
    p->writers--;
    request_close(p, 0);
    pthread_mutex_unlock(&p->mu);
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
 * stdout / stderr stay open. The child is neither signaled nor waited for,
 * except with kill_group_on_reap: then its exit is one more event the wait
 * watches, and once it has exited it is reaped there (reap_now: what is left
 * of its process group is killed, and with it the write ends a grandchild
 * held), after which the outputs are still read to EOF, so nothing written
 * before is lost. Without the option a grandchild that keeps a pipe open
 * holds the call until it exits or the deadline. A missing output handle
 * (not a pipe) counts as EOF. Return codes:
 *    1  done: both outputs at EOF, input written or refused;
 *    0  PION_PROC_COMM_TIMEOUT: the deadline passed; output so far returned
 *       (including one last non-blocking read per open output stream);
 *   -2  PION_PROC_COMM_TOO_LARGE: an output stream exceeded `max_bytes`
 *       (then one last non-blocking read of the other open output stream,
 *       as at the deadline, so its tail is in the result)
 *       (POSIX reads at most one byte past it, Windows at most one buffer);
 *       `err_buf` holds a `std/ioerr` record (kind FileTooLarge, code 0,
 *       message naming the stream and the limit); output so far returned;
 *   -1  error: `err_buf` holds a `std/ioerr` record like every other call
 *       of this file (kind from the OS error, or InvalidInput); nothing is
 *       allocated in `slots` except the stdin count.
 * -2 and -1 both leave an ioerr record: tell them apart by the return code
 * (which says whether `slots` holds output), never by the record. */
#define PION_PROC_COMM_TIMEOUT 0
#define PION_PROC_COMM_TOO_LARGE (-2)

static void comm_too_large(char *err_buf, int32_t err_cap, int stream, int64_t max_bytes) {
    set_errf(err_buf, err_cap, PION_IOERR_FILE_TOO_LARGE, 0, "child %s exceeded the %lld-byte limit",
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
        set_err(err_buf, err_cap, OOM, "out of memory");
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

int32_t pion_proc_communicate(int64_t h, const uint8_t *in, int64_t in_len, int32_t timeout_ms,
                              int64_t max_bytes, void *slots, char *err_buf, int32_t err_cap) {
    pthread_once(&g_sigpipe_once, pion_proc_ignore_sigpipe);
    if (!slots || in_len < 0 || (in_len > 0 && !in)) {
        set_err(err_buf, err_cap, BADARG, "invalid communicate arguments");
        return -1;
    }
    memset(slots, 0, 40);
    PionProc *p = slot_acquire(h);
    if (!p) {
        set_err(err_buf, err_cap, BADARG, "process handle is closed");
        return -1;
    }
    pthread_mutex_lock(&p->mu);
    int is_pty = p->is_pty;
    int in_fd = p->stdin_closed ? -1 : p->stdin_fd;
    int fds[2] = { p->stdout_fd, p->stderr_fd };
    pid_t pid = p->pid;
    int watch_exit = p->kill_group_on_reap && p->pgid > 0 && !p->reaped;
    if (is_pty || p->closed || prepare_io(in_fd, p->wake_in) < 0 ||
        prepare_io(fds[0], p->wake) < 0 || prepare_io(fds[1], p->wake) < 0) {
        if (is_pty || p->closed) set_err(err_buf, err_cap, BADARG,
            is_pty ? "communicate does not apply to a PTY child" : "process handle is closed");
        else set_errno_err(err_buf, err_cap, "preparing pipes failed", errno);
        pthread_mutex_unlock(&p->mu);
        proc_release(p);
        return -1;
    }
    p->readers++;
    if (in_fd >= 0) p->writers++;
    int wake = (fds[0] >= 0 || fds[1] >= 0) ? p->wake[0] : -1;
    pthread_mutex_unlock(&p->mu);
    /* kill_group_on_reap: the exit notification (pidfd / kqueue) joins the
     * poll set; where there is none, the wait is cut into 20 ms slices and
     * waitid(WNOWAIT) looks between them. */
    int exit_fd = -1;
    if (watch_exit) {
        exit_fd = child_notifier(p);
        if (exit_fd == -2) {
            char ignored[64];
            (void)reap_now(p, pid, 1, NULL, NULL, ignored, (int32_t)sizeof(ignored));
            watch_exit = 0;
        }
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
        struct pollfd pf[6];
        int map[6];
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
        if (watch_exit && exit_fd >= 0) {
            pf[n].fd = exit_fd;
            pf[n].events = POLLIN;
            pf[n].revents = 0;
            map[n++] = 3;
        }
        int cancel = n;
        pf[n++] = (struct pollfd){wake, POLLIN, 0};
        pf[n++] = (struct pollfd){in_fd >= 0 ? p->wake_in[0] : -1, POLLIN, 0};
        int wait = -1;
        if (timeout_ms >= 0) {
            int64_t left = deadline - monotonic_ms();
            if (left <= 0) {
                rc = PION_PROC_COMM_TIMEOUT;
                break;
            }
            wait = left > (int64_t)INT_MAX ? INT_MAX : (int)left;
        }
        if (watch_exit && exit_fd < 0 && (wait < 0 || wait > 20)) wait = 20;
        int pr = poll(pf, (nfds_t)n, wait);
        if (pr < 0) {
            if (errno == EINTR) continue;
            set_errno_err(err_buf, err_cap, "poll failed", errno);
            rc = -1;
            break;
        }
        if (watch_exit && exit_fd < 0 && noreap_state(p, pid) != 0) {
            char ignored[64];
            (void)reap_now(p, pid, 1, NULL, NULL, ignored, (int32_t)sizeof(ignored));
            watch_exit = 0;
        }
        if (pr == 0) {
            if (timeout_ms >= 0 && deadline - monotonic_ms() <= 0) {
                rc = PION_PROC_COMM_TIMEOUT;
                break;
            }
            continue;
        }
        if (pf[cancel].revents || pf[cancel + 1].revents) {
            set_err(err_buf, err_cap, BADARG, "process stream closed");
            rc = -1;
            break;
        }
        for (int i = 0; i < cancel && rc == 1; i++) {
            short ev = pf[i].revents;
            if (!ev) continue;
            int s = map[i];
            if (s == 3) {
                /* The child exited (the notifier can fire a moment before it
                 * is a zombie: reap_now's blocking waitid covers that). */
                char ignored[64];
                (void)reap_now(p, pid, 1, NULL, NULL, ignored, (int32_t)sizeof(ignored));
                watch_exit = 0;
                close(exit_fd);
                exit_fd = -1;
                continue;
            }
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
    if (rc == PION_PROC_COMM_TIMEOUT || rc == PION_PROC_COMM_TOO_LARGE) {
        /* What is already in the pipes: one non-blocking read per open stream
         * (after an overflow, of the other stream only: its last lines, e.g.
         * the stderr a caller shows next to the error; bounded by
         * `max_bytes` + 1 like every read). */
        for (int s = 0; s < 2 && rc != -1; s++) {
            if (done[s] || (rc == PION_PROC_COMM_TOO_LARGE && s == too_large)) continue;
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
    if (exit_fd >= 0) close(exit_fd);
    io_release(p, 0);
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
