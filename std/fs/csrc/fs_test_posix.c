/* std/fs test-only helpers (POSIX), linked only by `pionc test std/fs`
 * (`[link.test.<os>]`): `test` blocks have no `World`, so the fixtures the
 * built-ins would create (modes, sparse files) come from here. */
#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#include <fcntl.h>
#include <stdint.h>
#include <time.h>
#include <stdio.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>
#include <errno.h>
#if defined(__APPLE__) || defined(__linux__)
#include <sys/xattr.h>
#endif

int32_t pion_fs_test_xattr(int64_t handle) {
#if defined(__APPLE__) || defined(__linux__)
#ifdef __APPLE__
    int rc = fsetxattr((int)handle, "user.pion", "1", 1, 0, 0);
#else
    int rc = fsetxattr((int)handle, "user.pion", "1", 1, 0);
#endif
    if (rc == 0) return 1;
    return errno == ENOTSUP || errno == EOPNOTSUPP ? 0 : -1;
#else
    (void)handle;
    return 0;
#endif
}

/* Access at +123456700 ns, modification at -100 ns from the Unix epoch. */
int32_t pion_fs_test_subms(const char *path) {
    const struct timespec ts[2] = {{0, 123456700}, {-1, 999999900}};
    return utimensat(AT_FDCWD, path, ts, 0);
}

int32_t pion_fs_test_chmod(const char *path, int32_t mode) {
    return chmod(path, (mode_t)mode) == 0 ? 0 : -1;
}

/* Read-only: clears every write bit; writable: adds the owner write bit. */
int32_t pion_fs_test_set_readonly(const char *path, int32_t ro) {
    struct stat st;
    if (lstat(path, &st) != 0) return -1;
    mode_t m = st.st_mode & 07777;
    m = ro ? (m & (mode_t)~0222) : (m | 0200);
    return chmod(path, m) == 0 ? 0 : -1;
}

/* Sparse files are the default on APFS / ext4 / tmpfs. */
int32_t pion_fs_test_make_sparse(int64_t h) {
    (void)h;
    return 0;
}

/* Prints once, to stderr (kept in CI logs), whether this host could create
 * symlinks, i.e. whether the link-dependent test branches ran. */
int32_t pion_fs_test_note_links(int32_t ok, const char *err) {
    static int printed = 0;
    if (!printed) {
        printed = 1;
        if (ok) fprintf(stderr, "std/fs test: symlinks available, link tests RAN\n");
        else fprintf(stderr, "std/fs test: symlinks unavailable (%s), link tests SKIPPED\n", err ? err : "?");
        fflush(stderr);
    }
    return 0;
}

/* One greppable stderr line (kept in CI logs) for a test branch that could
 * not run on this host. */
int32_t pion_fs_test_note(const char *line) {
    fprintf(stderr, "%s\n", line);
    fflush(stderr);
    return 0;
}

/* ---- copy_all: changing the tree between classification and open -------- */

#include <fcntl.h>
#include <string.h>

extern void (*pion_fs_std_copy_hook)(int dirfd, const char *name);

static char hook_outside_dir[4096];
static char hook_outside_file[4096];
static int hook_fired_dir, hook_fired_file, hook_fired_gone;

/* Swaps `swap-dir` for a symlink to the outside directory, `swap-file` for a
 * symlink to the outside file and deletes `gone`, each once, right after
 * copy_all classified the entry and before it opens it. A swap counts as
 * fired only when every step of it succeeded (a flag of 2: tried, failed),
 * so the test sees a swap that did not happen. */
static void copy_hook(int dirfd, const char *name) {
    if (!hook_fired_dir && strcmp(name, "swap-dir") == 0) {
        hook_fired_dir = renameat(dirfd, "swap-dir", dirfd, "swap-dir.moved") == 0 &&
                                 symlinkat(hook_outside_dir, dirfd, "swap-dir") == 0
                             ? 1
                             : 2;
    } else if (!hook_fired_file && strcmp(name, "swap-file") == 0) {
        hook_fired_file = unlinkat(dirfd, "swap-file", 0) == 0 &&
                                  symlinkat(hook_outside_file, dirfd, "swap-file") == 0
                              ? 1
                              : 2;
    } else if (!hook_fired_gone && strcmp(name, "gone") == 0) {
        hook_fired_gone = unlinkat(dirfd, "gone", 0) == 0 ? 1 : 2;
    }
}

/* on != 0 installs the hook (outside dir / file targets), 0 removes it.
 * Returns how many of the three swaps fired since the last install. */
int32_t pion_fs_test_copy_hook(int32_t on, const char *outside_dir, const char *outside_file) {
    int fired = (hook_fired_dir == 1) + (hook_fired_file == 1) + (hook_fired_gone == 1);
    if (on) {
        snprintf(hook_outside_dir, sizeof hook_outside_dir, "%s", outside_dir);
        snprintf(hook_outside_file, sizeof hook_outside_file, "%s", outside_file);
        hook_fired_dir = hook_fired_file = hook_fired_gone = 0;
        pion_fs_std_copy_hook = copy_hook;
    } else {
        pion_fs_std_copy_hook = NULL;
    }
    return fired;
}

/* A FIFO at `path` (copy_all refuses special files). */
int32_t pion_fs_test_mkfifo(const char *path) {
    return mkfifo(path, 0600) == 0 ? 0 : -1;
}

/* A second name for the file at `path` (a hard link). */
int32_t pion_fs_test_hard_link(const char *path, const char *link_path) {
    return link(path, link_path) == 0 ? 0 : -1;
}

/* Windows-only fixture. */
int32_t pion_fs_test_make_junction(const char *target, const char *link) {
    (void)target;
    (void)link;
    return -1;
}

/* The process umask (read without changing it for long: set and restore). */
int32_t pion_fs_test_umask(void) {
    mode_t m = umask(022);
    umask(m);
    return (int32_t)m;
}

/* Windows-only STATUS_DELETE_PENDING vs STATUS_ACCESS_DENIED contrast test. */
int32_t pion_fs_test_delete_pending_vs_denied(const char *dir) {
    (void)dir;
    return 0;
}

/* Windows-only DACL loosening and second-user read checks. */
int32_t pion_fs_test_grant_users_read(const char *path) {
    (void)path;
    return -1;
}

int32_t pion_fs_test_set_null_dacl(const char *path) {
    (void)path;
    return -1;
}

int32_t pion_fs_test_unprotect_dacl(const char *path) {
    (void)path;
    return -1;
}

int32_t pion_fs_test_other_user_read_check(const char *parent_dir, const char *public_file,
                                           const char *priv_file, const char *priv_dir_file,
                                           const char *loosened_file) {
    (void)parent_dir;
    (void)public_file;
    (void)priv_file;
    (void)priv_dir_file;
    (void)loosened_file;
    return 1;
}

int32_t pion_fs_test_owner_is_token_user(const char *path) {
    (void)path;
    return 0;
}

int32_t pion_fs_test_set_owner_token_owner(const char *path) {
    (void)path;
    return 1;
}

/* Whether the page holding `at` is mapped. */
int32_t pion_fs_test_is_mapped(int64_t at) {
    int64_t page = sysconf(_SC_PAGESIZE);
    return msync((void *)(uintptr_t)(at & ~(page - 1)), (size_t)page, MS_ASYNC) == 0;
}
