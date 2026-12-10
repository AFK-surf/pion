/* std/fs: Windows path namespaces, decided on UTF-16 units so the same code
 * is unit-tested on every platform (`fs_path_ns_test.c`, `[link.test]`).
 * Header-only; `fs_win.c` includes it. */
#ifndef PION_FS_PATH_NS_H
#define PION_FS_PATH_NS_H

#include <stdint.h>

static inline int pion_fs_ns_sep(uint16_t c) {
    return c == '\\' || c == '/';
}

/* A Win32 device (`\\.\`, either separator) or verbatim (`\\?\`, backslashes
 * only) path: the OS takes it as is, so it must not be made absolute or given
 * another prefix (`\\.\pipe\x` must not become `\\?\UNC\.\pipe\x`). */
static inline int pion_fs_path_is_device_or_verbatim(const uint16_t *p) {
    if (p[0] == '\\' && p[1] == '\\' && p[2] == '?' && p[3] == '\\') return 1;
    return pion_fs_ns_sep(p[0]) && pion_fs_ns_sep(p[1]) && p[2] == '.' && pion_fs_ns_sep(p[3]);
}

/* `w` (lower-case ASCII) at `p`, in any case. */
static inline int pion_fs_ns_word(const uint16_t *p, const char *w) {
    for (int i = 0; w[i]; i++) {
        uint16_t c = p[i];
        if (c >= 'A' && c <= 'Z') c = (uint16_t)(c + 32);
        if (c != (uint16_t)(unsigned char)w[i]) return 0;
    }
    return 1;
}

static inline int pion_fs_ns_is_sep(uint16_t c, int any_sep) {
    return any_sep ? pion_fs_ns_sep(c) : c == '\\';
}

/* `pipe\<name>` at `p`: `pipe` in any case, a separator (`any_sep`: either,
 * else a backslash only, as verbatim paths require) and a non-empty name. */
static inline int pion_fs_ns_pipe_tail(const uint16_t *p, int any_sep) {
    return pion_fs_ns_word(p, "pipe") && pion_fs_ns_is_sep(p[4], any_sep) && p[5] != 0;
}

/* `<server>\pipe\<name>` at `p`, the server name non-empty. */
static inline int pion_fs_ns_remote_pipe(const uint16_t *p, int any_sep) {
    int n = 0;
    while (p[n] != 0 && !pion_fs_ns_is_sep(p[n], any_sep)) n++;
    return n > 0 && p[n] != 0 && pion_fs_ns_pipe_tail(p + n + 1, any_sep);
}

/* A named pipe, in the spellings listed here: `\\.\pipe\<name>` (either
 * separator), `\\?\pipe\<name>` (verbatim: backslashes only), a pipe on a
 * server, `\\<server>\pipe\<name>` (either separator;
 * `\\localhost\pipe\<name>` is this machine's), its verbatim form
 * `\\?\UNC\<server>\pipe\<name>` (the one the long-path conversion makes of
 * a long `\\<server>\pipe\...`) and its device form
 * `\\.\UNC\<server>\pipe\<name>` (either separator). `pipe` and `UNC` in
 * any case, the name non-empty. */
static inline int pion_fs_path_is_pipe(const uint16_t *p) {
    if (p[0] == '\\' && p[1] == '\\' && p[2] == '?' && p[3] == '\\') {
        const uint16_t *q = p + 4;
        if (pion_fs_ns_pipe_tail(q, 0)) return 1;
        return pion_fs_ns_word(q, "unc") && q[3] == '\\' && pion_fs_ns_remote_pipe(q + 4, 0);
    }
    if (!(pion_fs_ns_sep(p[0]) && pion_fs_ns_sep(p[1]))) return 0;
    if (p[2] == '.' && pion_fs_ns_sep(p[3])) {
        const uint16_t *q = p + 4;
        if (pion_fs_ns_pipe_tail(q, 1)) return 1;
        return pion_fs_ns_word(q, "unc") && pion_fs_ns_sep(q[3]) && pion_fs_ns_remote_pipe(q + 4, 1);
    }
    if (p[2] == '?' || p[2] == '.') return 0; /* `//?/...`, `\\.x\...`: not handled as pipes */
    return pion_fs_ns_remote_pipe(p + 2, 1);
}

#endif
