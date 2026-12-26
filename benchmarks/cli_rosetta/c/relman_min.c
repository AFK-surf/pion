/* relman-min (SPEC.md) in C: getopt_long, libcurl (the system's, linked
 * dynamically) and a hand-written JSON for the flat config object. */
#define _POSIX_C_SOURCE 200809L
#define _DARWIN_C_SOURCE
#include <curl/curl.h>
#include <errno.h>
#include <fcntl.h>
#include <getopt.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

static const char *USAGE = "usage: relman-min [--json] api <URL> [--token <TOKEN>] | download <URL> -o <FILE> | config <KEY> [<VALUE>] | run -- <COMMAND>...\n";
static int json_out;
static volatile sig_atomic_t got_signal;
static volatile pid_t child_pgid;

static int fail(const char *msg) {
    if (json_out) {
        fputs("{\"error\":\"", stderr);
        for (const char *p = msg; *p; p++) {
            if (*p == '"' || *p == '\\') fputc('\\', stderr);
            fputc(*p, stderr);
        }
        fputs("\"}\n", stderr);
    } else {
        fprintf(stderr, "relman-min: %s\n", msg);
    }
    return 1;
}

static int usage(void) {
    fputs(USAGE, stderr);
    return 2;
}

struct buf { char *data; size_t len; };

static size_t collect(char *p, size_t size, size_t n, void *u) {
    struct buf *b = u;
    size_t k = size * n;
    char *d = realloc(b->data, b->len + k + 1);
    if (!d) return 0;
    memcpy(d + b->len, p, k);
    b->data = d;
    b->len += k;
    d[b->len] = 0;
    return k;
}

static void put_quoted(FILE *f, const char *s, size_t n) {
    fputc('"', f);
    for (size_t i = 0; i < n; i++) {
        unsigned char c = (unsigned char)s[i];
        if (c == '"') fputs("\\\"", f);
        else if (c == '\\') fputs("\\\\", f);
        else if (c == '\n') fputs("\\n", f);
        else if (c == '\r') fputs("\\r", f);
        else if (c == '\t') fputs("\\t", f);
        else if (c < 0x20) fprintf(f, "\\u%04x", c);
        else fputc(c, f);
    }
    fputc('"', f);
}

static int api(const char *url, const char *token) {
    CURL *h = curl_easy_init();
    struct buf body = {0};
    struct curl_slist *hdr = NULL;
    char auth[1024];
    if (token) {
        snprintf(auth, sizeof auth, "Authorization: Bearer %s", token);
        hdr = curl_slist_append(hdr, auth);
    }
    curl_easy_setopt(h, CURLOPT_URL, url);
    curl_easy_setopt(h, CURLOPT_HTTPHEADER, hdr);
    curl_easy_setopt(h, CURLOPT_WRITEFUNCTION, collect);
    curl_easy_setopt(h, CURLOPT_WRITEDATA, &body);
    CURLcode rc = curl_easy_perform(h);
    if (rc != CURLE_OK) return fail(curl_easy_strerror(rc));
    long status = 0;
    curl_easy_getinfo(h, CURLINFO_RESPONSE_CODE, &status);
    if (json_out) {
        printf("{\"status\":%ld,\"body\":", status);
        put_quoted(stdout, body.data ? body.data : "", body.len);
        fputs("}\n", stdout);
    } else if (body.len) {
        fwrite(body.data, 1, body.len, stdout);
    }
    curl_slist_free_all(hdr);
    curl_easy_cleanup(h);
    return status >= 200 && status < 300 ? 0 : 1;
}

static int download(const char *url, const char *output) {
    /* A new file beside the target, created exclusively (mkstemp). */
    char tmp[4200];
    snprintf(tmp, sizeof tmp, "%s.XXXXXX", output);
    int fd = mkstemp(tmp);
    if (fd < 0) return fail(strerror(errno));
    (void)fchmod(fd, 0644);
    FILE *f = fdopen(fd, "wb");
    if (!f) { close(fd); unlink(tmp); return fail(strerror(errno)); }
    CURL *h = curl_easy_init();
    curl_easy_setopt(h, CURLOPT_URL, url);
    curl_easy_setopt(h, CURLOPT_WRITEDATA, f);
    curl_easy_setopt(h, CURLOPT_FAILONERROR, 1L);
    CURLcode rc = curl_easy_perform(h);
    curl_easy_cleanup(h);
    /* Written and closed, not synced to disk (as std/fetch and curl). */
    int write_failed = rc == CURLE_OK && fflush(f) != 0;
    int close_failed = fclose(f) != 0;
    if (rc != CURLE_OK || write_failed || close_failed) {
        unlink(tmp);
        return fail(rc != CURLE_OK ? curl_easy_strerror(rc) : strerror(errno));
    }
    if (rename(tmp, output) != 0) { int e = errno; unlink(tmp); return fail(strerror(e)); }
    return 0;
}

/* The flat config object: keys[i] = vals[i], in file order. Any JSON
 * object whose values are strings is read whole (whitespace anywhere JSON
 * allows it, \u escapes to UTF-8, except \u0000, which a C string cannot
 * hold); anything else is refused, so nothing this program cannot write back
 * is ever lost by a write. */
static char **keys, **vals;
static int nkv, capkv;

static void skip_ws(const char **pp) {
    while (**pp == ' ' || **pp == '\t' || **pp == '\n' || **pp == '\r') (*pp)++;
}

static int hex4(const char *p, unsigned *out) {
    unsigned v = 0;
    for (int i = 0; i < 4; i++) {
        char c = p[i];
        v <<= 4;
        if (c >= '0' && c <= '9') v |= (unsigned)(c - '0');
        else if (c >= 'a' && c <= 'f') v |= (unsigned)(c - 'a' + 10);
        else if (c >= 'A' && c <= 'F') v |= (unsigned)(c - 'A' + 10);
        else return 0;
    }
    *out = v;
    return 1;
}

static char *put_utf8(char *o, unsigned cp) {
    if (cp < 0x80) *o++ = (char)cp;
    else if (cp < 0x800) { *o++ = (char)(0xC0 | (cp >> 6)); *o++ = (char)(0x80 | (cp & 0x3F)); }
    else if (cp < 0x10000) { *o++ = (char)(0xE0 | (cp >> 12)); *o++ = (char)(0x80 | ((cp >> 6) & 0x3F)); *o++ = (char)(0x80 | (cp & 0x3F)); }
    else { *o++ = (char)(0xF0 | (cp >> 18)); *o++ = (char)(0x80 | ((cp >> 12) & 0x3F)); *o++ = (char)(0x80 | ((cp >> 6) & 0x3F)); *o++ = (char)(0x80 | (cp & 0x3F)); }
    return o;
}

/* A JSON string at *pp (after its opening quote is checked): NULL when it
 * is not one. */
static char *parse_string(const char **pp) {
    const char *p = *pp;
    if (*p != '"') return NULL;
    p++;
    char *out = malloc(strlen(p) * 2 + 1), *o = out;
    if (!out) return NULL;
    while (*p != '"') {
        unsigned char c = (unsigned char)*p;
        if (c == 0 || c < 0x20) { free(out); return NULL; }
        if (c != '\\') { *o++ = (char)c; p++; continue; }
        p++;
        switch (*p) {
        case '"': *o++ = '"'; break;
        case '\\': *o++ = '\\'; break;
        case '/': *o++ = '/'; break;
        case 'b': *o++ = '\b'; break;
        case 'f': *o++ = '\f'; break;
        case 'n': *o++ = '\n'; break;
        case 'r': *o++ = '\r'; break;
        case 't': *o++ = '\t'; break;
        case 'u': {
            unsigned cp;
            if (!hex4(p + 1, &cp)) { free(out); return NULL; }
            p += 4;
            if (cp >= 0xD800 && cp <= 0xDBFF) {
                unsigned lo;
                if (p[1] != '\\' || p[2] != 'u' || !hex4(p + 3, &lo) || lo < 0xDC00 || lo > 0xDFFF) { free(out); return NULL; }
                cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00);
                p += 6;
            } else if (cp == 0 || (cp >= 0xDC00 && cp <= 0xDFFF)) {
                /* \u0000: strings here end at their NUL, so it would be cut
                 * off on the way back; refused instead. */
                free(out);
                return NULL;
            }
            o = put_utf8(o, cp);
            break;
        }
        default: free(out); return NULL;
        }
        p++;
    }
    *o = 0;
    *pp = p + 1;
    return out;
}

static int push_kv(char *k, char *v) {
    if (nkv == capkv) {
        int cap = capkv ? capkv * 2 : 16;
        char **nk = realloc(keys, sizeof(char *) * (size_t)cap), **nv;
        if (!nk) return 0;
        keys = nk;
        nv = realloc(vals, sizeof(char *) * (size_t)cap);
        if (!nv) return 0;
        vals = nv;
        capkv = cap;
    }
    keys[nkv] = k;
    vals[nkv++] = v;
    return 1;
}

/* 0 loaded (a missing file is an empty object), -1 not a JSON object of
 * strings, -2 the file cannot be read. */
static int load(const char *path) {
    FILE *f = fopen(path, "rb");
    if (!f) return errno == ENOENT ? 0 : -2; /* only a missing file is an empty config */
    size_t cap = 4096, n = 0;
    char *text = malloc(cap);
    if (!text) { fclose(f); return -2; }
    for (;;) {
        if (n + 1 >= cap) {
            char *t = realloc(text, cap *= 2);
            if (!t) { free(text); fclose(f); return -2; }
            text = t;
        }
        size_t r = fread(text + n, 1, cap - n - 1, f);
        n += r;
        if (r == 0) break;
    }
    int read_error = ferror(f);
    fclose(f);
    if (read_error) { free(text); return -2; }
    text[n] = 0;
    if (strlen(text) != n) { free(text); return -1; } /* a NUL byte */
    const char *p = text;
    skip_ws(&p);
    if (*p++ != '{') { free(text); return -1; }
    skip_ws(&p);
    if (*p == '}') {
        p++;
    } else {
        for (;;) {
            char *k = parse_string(&p);
            if (!k) { free(text); return -1; }
            skip_ws(&p);
            if (*p++ != ':') { free(text); return -1; }
            skip_ws(&p);
            char *v = parse_string(&p);
            if (!v || !push_kv(k, v)) { free(text); return -1; }
            skip_ws(&p);
            if (*p == ',') { p++; skip_ws(&p); continue; }
            if (*p == '}') { p++; break; }
            free(text);
            return -1;
        }
    }
    skip_ws(&p);
    int trailing = *p != 0;
    free(text);
    return trailing ? -1 : 0;
}

/* Whether `s` is well-formed UTF-8. */
static int valid_utf8(const char *s) {
    const unsigned char *p = (const unsigned char *)s;
    while (*p) {
        unsigned c = *p, len, lo = 0x80, hi = 0xBF;
        if (c < 0x80) { p++; continue; }
        else if (c >= 0xC2 && c <= 0xDF) len = 2;
        else if (c >= 0xE0 && c <= 0xEF) { len = 3; if (c == 0xE0) lo = 0xA0; if (c == 0xED) hi = 0x9F; }
        else if (c >= 0xF0 && c <= 0xF4) { len = 4; if (c == 0xF0) lo = 0x90; if (c == 0xF4) hi = 0x8F; }
        else return 0;
        for (unsigned k = 1; k < len; k++) {
            unsigned b = p[k];
            if (b < (k == 1 ? lo : 0x80) || b > (k == 1 ? hi : 0xBF)) return 0;
        }
        p += len;
    }
    return 1;
}

static int config(const char *key, const char *value) {
    char path[4096];
    const char *env = getenv("RELMAN_MIN_CONFIG");
    if (env) snprintf(path, sizeof path, "%s", env);
    else if (getenv("XDG_CONFIG_HOME")) snprintf(path, sizeof path, "%s/relman-min/config.json", getenv("XDG_CONFIG_HOME"));
    else snprintf(path, sizeof path, "%s/.config/relman-min/config.json", getenv("HOME") ? getenv("HOME") : ".");
    int loaded = load(path);
    if (loaded == -2) return fail("config: cannot read the config file");
    if (loaded != 0) return fail("config: not a JSON object");
    if (!value) {
        for (int i = 0; i < nkv; i++)
            if (strcmp(keys[i], key) == 0) {
                put_quoted(stdout, vals[i], strlen(vals[i]));
                fputc('\n', stdout);
                return 0;
            }
        return fail("not set");
    }
    /* A command line can carry any bytes; the file holds only UTF-8. */
    if (!valid_utf8(key) || !valid_utf8(value)) return fail("config: the key and the value must be valid UTF-8");
    int j = 0;
    for (int i = 0; i < nkv; i++)
        if (strcmp(keys[i], key) != 0) { keys[j] = keys[i]; vals[j++] = vals[i]; }
    nkv = j;
    if (!push_kv((char *)key, (char *)value)) return fail("out of memory");
    char dir[4096], tmp[4200];
    snprintf(dir, sizeof dir, "%s", path);
    char *slash = strrchr(dir, '/');
    if (slash) *slash = 0; else strcpy(dir, ".");
    for (char *p = dir + 1; *p; p++)
        if (*p == '/') { *p = 0; mkdir(dir, 0755); *p = '/'; }
    mkdir(dir, 0755);
    /* A new file beside the config, created exclusively (mkstemp), then
     * renamed over it. */
    snprintf(tmp, sizeof tmp, "%s.XXXXXX", path);
    int fd = mkstemp(tmp);
    if (fd < 0) return fail(strerror(errno));
    (void)fchmod(fd, 0644);
    FILE *f = fdopen(fd, "wb");
    if (!f) { close(fd); unlink(tmp); return fail(strerror(errno)); }
    fputc('{', f);
    for (int i = 0; i < nkv; i++) {
        if (i) fputc(',', f);
        put_quoted(f, keys[i], strlen(keys[i]));
        fputc(':', f);
        put_quoted(f, vals[i], strlen(vals[i]));
    }
    fputc('}', f);
    int werr = ferror(f);
    if (fclose(f) != 0 || werr) { int e = errno; unlink(tmp); return fail(strerror(e ? e : EIO)); }
    if (rename(tmp, path) != 0) { int e = errno; unlink(tmp); return fail(strerror(e)); }
    return 0;
}

static void on_signal(int sig) {
    if (!got_signal) got_signal = sig;
    if (child_pgid > 0) kill(-child_pgid, SIGTERM);
}

static int run(char **argv) {
    struct sigaction sa = {0};
    sa.sa_handler = on_signal;
    sigaction(SIGINT, &sa, NULL);
    sigaction(SIGTERM, &sa, NULL);
    int errpipe[2];
    if (pipe(errpipe) != 0) return fail(strerror(errno));
    pid_t pid = fork();
    if (pid == 0) {
        setpgid(0, 0);
        close(errpipe[0]);
        fcntl(errpipe[1], F_SETFD, FD_CLOEXEC);
        signal(SIGINT, SIG_DFL);
        signal(SIGTERM, SIG_DFL);
        execvp(argv[0], argv);
        int e = errno;
        (void)!write(errpipe[1], &e, sizeof e);
        _exit(127);
    }
    close(errpipe[1]);
    if (pid < 0) return fail(strerror(errno));
    setpgid(pid, pid);
    child_pgid = pid;
    if (got_signal) kill(-pid, SIGTERM);
    int e = 0;
    if (read(errpipe[0], &e, sizeof e) == sizeof e) {
        waitpid(pid, NULL, 0);
        return fail(strerror(e));
    }
    int st;
    while (waitpid(pid, &st, 0) < 0 && errno == EINTR) {}
    if (got_signal) return 128 + got_signal;
    if (WIFSIGNALED(st)) return 128 + WTERMSIG(st);
    return WEXITSTATUS(st);
}

int main(int argc, char **argv) {
    static const struct option opts[] = {
        {"json", no_argument, NULL, 'j'}, {"token", required_argument, NULL, 't'},
        {"version", no_argument, NULL, 'V'}, {"help", no_argument, NULL, 'h'}, {0, 0, 0, 0}};
    const char *token = NULL, *output = NULL;
    int c;
    opterr = 0;
    char *words[8];
    int nw = 0, cmd_at = -1;
    /* "-": words come back as option 1 in order, so flags may follow the
     * subcommand; getopt stops at "--" and leaves the command after it. */
    while ((c = getopt_long(argc, argv, "-Vho:", opts, NULL)) != -1) {
        switch (c) {
        case 1:
            if (nw == 8) return usage();
            words[nw++] = optarg;
            break;
        case 'j': json_out = 1; break;
        case 't': token = optarg; break;
        case 'o': output = optarg; break;
        case 'V': puts("relman-min 0.1.0"); return 0;
        case 'h': fputs(USAGE, stdout); return 0;
        default: return usage();
        }
    }
    if (optind > 1 && optind <= argc && strcmp(argv[optind - 1], "--") == 0) cmd_at = optind;
    if (nw == 0) return usage();
    curl_global_init(CURL_GLOBAL_DEFAULT);
    if (strcmp(words[0], "api") == 0 && nw == 2) return api(words[1], token ? token : getenv("RELMAN_TOKEN"));
    if (strcmp(words[0], "download") == 0 && nw == 2 && output) return download(words[1], output);
    if (strcmp(words[0], "config") == 0 && (nw == 2 || nw == 3)) return config(words[1], nw == 3 ? words[2] : NULL);
    if (strcmp(words[0], "run") == 0 && nw == 1 && cmd_at > 0 && cmd_at < argc) return run(argv + cmd_at);
    return usage();
}
