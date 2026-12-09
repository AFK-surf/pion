/* std/fs test-only helpers (POSIX), linked only by `pionc test std/fs`
 * (`[link.test.<os>]`): `test` blocks have no `World`, so the fixtures the
 * built-ins would create (modes, sparse files) come from here. */
#include <stdint.h>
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
