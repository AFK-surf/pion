/* std/fs test-only helpers (POSIX), linked only by `pionc test std/fs`
 * (`[link.test.<os>]`): `test` blocks have no `World`, so the fixtures the
 * built-ins would create (modes, sparse files) come from here. */
#include <stdint.h>
#include <stdio.h>
#include <sys/stat.h>
#include <unistd.h>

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
