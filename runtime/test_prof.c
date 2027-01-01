/* test_prof.c — Comprehensive C unit & stress tests for Pion native profiler runtime. */
#ifndef _WIN32
#ifdef __APPLE__
#ifndef _DARWIN_C_SOURCE
#define _DARWIN_C_SOURCE
#endif
#endif
#define _DEFAULT_SOURCE /* MAP_ANONYMOUS under -std=c11 */
#define _POSIX_C_SOURCE 200809L
#endif

#include "pion_rt.h"
#include "pion_prof.h"

#include <assert.h>
#include <errno.h>
#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef _WIN32
int main(void) {
    pion_prof_anchor();
    pion_prof_init();
    assert(pion_prof_snapshot(NULL) == -1);
    pion_prof_pause();
    pion_prof_resume();
    pion_prof_reset();
    pion_prof_flush();
    printf("test_prof (win32 stub): PASS\n");
    return 0;
}
#else

#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <sys/mman.h>
#include <sys/time.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
#if defined(__APPLE__)
#include <dlfcn.h>
#include <mach/mach.h>
#else
#include <sys/syscall.h>
#endif

/* ============================================================================
 * Helpers for parsing PIONPROF 1 files
 * ============================================================================ */

static int k_cpu_frames_ok(const char *fr) {
    return fr != NULL && fr[0] == '0' && fr[1] == 'x';
}

typedef struct {
    int saw_header;
    int saw_meta1;
    int saw_meta2;
    int saw_anchor;
    int saw_bin;
    uintptr_t anchor_addr;
    uint64_t reserved_bytes;
    uint64_t peak_reserved_bytes;
    uint64_t backing_alloc_bytes;
    uint64_t backing_alloc_count;
    uint64_t backing_free_bytes;
    uint64_t backing_inuse_bytes;
    uint64_t hw_counters_ok;
    uint64_t hw_instructions;
    uint64_t hw_cycles;
    uint64_t modes;
    uint64_t hz;
    uint64_t cpu_samples;
    uint64_t cpu_pc_lines;
    int cpu_stack_known; /* cpu_stack_mode is not pc_only */
    uint64_t dropped_cpu;
    uint64_t cpu_us;
    uint64_t wall_us;
    uint64_t stack_cpu_lines;
    uint64_t stack_cpu_samples;
    uint64_t stack_cpu_max_depth;
    uint64_t stack_cpu_leaf_only_samples; /* in stacks of one frame */
    uint64_t stack_cpu_full_depth_samples; /* in stacks of the most frames kept */
    uint64_t truncated_cpu;
    uint64_t incomplete_cpu;
    uint64_t incomplete_alloc;
    uint64_t incomplete_rc;
    uint64_t stack_cpu_leaf_unknown; /* frames[0] not among the CPU_PC pcs */
    uintptr_t cpu_pcs[4096];
    uint64_t cpu_pc_counts[4096];
    uint64_t stack_alloc_lines;
    uint64_t stack_rc_lines;
    uint64_t stack_alloc_rt_lines;
    uint64_t stack_rc_rt_lines;
    uint64_t stack_backing_lines;
    uint64_t stack_inuse_lines;
    uint64_t stack_inuse_count;
    uint64_t stack_inuse_bytes;
    int tag_seen[32];
    uint64_t tag_alloc_cnt[32];
    uint64_t tag_alloc_bytes[32];
    uint64_t tag_free_cnt[32];
    uint64_t tag_free_bytes[32];
    uint64_t tag_inuse_cnt[32];
    uint64_t tag_inuse_bytes[32];
    uint64_t tag_rc_inc[32];
    uint64_t tag_rc_dec[32];
    uint64_t tag_rc_atomic_inc[32];
    uint64_t tag_rc_atomic_dec[32];
    uint64_t tag_rc_destroy[32];
    uint64_t tag_rc_immortal[32];
    uint64_t type_live, type_bytes;
    int type_lines;
    int type_mismatch;
    int saw_custom_drop_type;
    int site_lines;
    uint64_t site_ids[32];
    int site_ops[32]; /* 1=alloc, 2=rc_inc, 3=rc_dec */
    uint64_t site_counts[32];
    uint64_t site_bytes[32];
    uint64_t dropped_sites;
    uint64_t dropped_alloc;
    uint64_t retained_meta;       /* META retained=<0|1> */
    uint64_t retained_truncated;
    uint64_t stack_inuse_unsampled; /* STACK inuse lines whose stack is 0x0 */
    uint64_t stack_alloc_rt_struct_lines;
} ParsedProf;

static int parse_u64_kv(const char *line, const char *key, uint64_t *out) {
    const char *p = strstr(line, key);
    if (!p) return 0;
    p += strlen(key);
    char *end = NULL;
    unsigned long long v = strtoull(p, &end, 10);
    if (end == p) return 0;
    *out = (uint64_t)v;
    return 1;
}

static void parse_prof_file(const char *path, ParsedProf *out) {
    memset(out, 0, sizeof(*out));
    FILE *f = fopen(path, "rb");
    if (!f) {
        fprintf(stderr, "FAIL: cannot open profile file: %s\n", path);
        exit(1);
    }
    char line[8192];
    int lineno = 0;
    while (fgets(line, sizeof(line), f)) {
        lineno++;
        size_t len = strlen(line);
        while (len > 0 && (line[len - 1] == '\n' || line[len - 1] == '\r')) {
            line[--len] = '\0';
        }
        if (lineno == 1) {
            if (strcmp(line, "PIONPROF 1") == 0) out->saw_header = 1;
            continue;
        }
        if (strncmp(line, "META target=", 12) == 0) {
            out->saw_meta1 = 1;
            assert(parse_u64_kv(line, " modes=", &out->modes));
            assert(parse_u64_kv(line, " hz=", &out->hz));
            assert(parse_u64_kv(line, " incomplete_cpu=", &out->incomplete_cpu));
            assert(parse_u64_kv(line, " incomplete_alloc=", &out->incomplete_alloc));
            assert(parse_u64_kv(line, " incomplete_rc=", &out->incomplete_rc));
            /* full: not one stack of a sample ended early. */
            out->cpu_stack_known = strstr(line, " cpu_stack_mode=pc_only ") == NULL;
            if (out->cpu_stack_known) {
                assert(strstr(line, out->incomplete_cpu ? " cpu_stack_mode=partial " : " cpu_stack_mode=full ") != NULL);
            }
            const char *dc = strstr(line, "dropped_cpu=");
            if (dc) out->dropped_cpu = strtoull(dc + 12, NULL, 10);
            assert(parse_u64_kv(line, "truncated_cpu=", &out->truncated_cpu));
            assert(strstr(line, "truncated_alloc=") != NULL);
            assert(strstr(line, "truncated_rc=") != NULL);
            assert(parse_u64_kv(line, "wall_us=", &out->wall_us));
            assert(strstr(line, "cpu_us=") != NULL);
            assert(parse_u64_kv(line, " cpu_us=", &out->cpu_us));
            assert(strstr(line, "peak_rss_kb=") != NULL);
            assert(strstr(line, "dropped_cpu=") != NULL);
            assert(parse_u64_kv(line, "dropped_alloc=", &out->dropped_alloc));
            assert(parse_u64_kv(line, " retained=", &out->retained_meta));
            assert(out->retained_meta <= 1);
            assert(strstr(line, "dropped_rc=") != NULL);
            assert(parse_u64_kv(line, "dropped_sites=", &out->dropped_sites));
            assert(parse_u64_kv(line, "retained_truncated=", &out->retained_truncated));
        } else if (strncmp(line, "META reserved_bytes=", 20) == 0) {
            out->saw_meta2 = 1;
            assert(parse_u64_kv(line, "reserved_bytes=", &out->reserved_bytes));
            assert(parse_u64_kv(line, "peak_reserved_bytes=", &out->peak_reserved_bytes));
            assert(parse_u64_kv(line, "backing_alloc_bytes=", &out->backing_alloc_bytes));
            assert(parse_u64_kv(line, "backing_alloc_count=", &out->backing_alloc_count));
            assert(parse_u64_kv(line, "backing_free_bytes=", &out->backing_free_bytes));
            assert(parse_u64_kv(line, "backing_inuse_bytes=", &out->backing_inuse_bytes));
            assert(parse_u64_kv(line, " hw_counters_ok=", &out->hw_counters_ok));
            assert(parse_u64_kv(line, " hw_instructions=", &out->hw_instructions));
            assert(parse_u64_kv(line, " hw_cycles=", &out->hw_cycles));
            assert(out->hw_counters_ok <= 1);
            /* Unavailable counters never report a fake measurement. */
            if (!out->hw_counters_ok) assert(out->hw_instructions == 0 && out->hw_cycles == 0);
        } else if (strncmp(line, "ANCHOR ", 7) == 0) {
            unsigned long long addr = 0;
            char sym[128] = {0};
            if (sscanf(line + 7, "0x%llx %127s", &addr, sym) == 2 &&
                strcmp(sym, "pion_prof_anchor") == 0 && addr != 0) {
                out->saw_anchor = 1;
                out->anchor_addr = (uintptr_t)addr;
            }
        } else if (strncmp(line, "BIN ", 4) == 0) {
            if (line[4] != '\0') out->saw_bin = 1;
        } else if (strncmp(line, "TAG ", 4) == 0) {
            unsigned tid = 0;
            unsigned long long ac, ab, fc, fb, ic, ib, ri, rd, rai, rad, rdes, rimm;
            int n = sscanf(line + 4,
                           "%u %llu %llu %llu %llu %llu %llu %llu %llu %llu %llu %llu %llu",
                           &tid, &ac, &ab, &fc, &fb, &ic, &ib, &ri, &rd, &rai, &rad, &rdes, &rimm);
            assert(n == 13);
            if (tid < 32) {
                out->tag_seen[tid] = 1;
                out->tag_alloc_cnt[tid] = (uint64_t)ac;
                out->tag_alloc_bytes[tid] = (uint64_t)ab;
                out->tag_free_cnt[tid] = (uint64_t)fc;
                out->tag_free_bytes[tid] = (uint64_t)fb;
                out->tag_inuse_cnt[tid] = (uint64_t)ic;
                out->tag_inuse_bytes[tid] = (uint64_t)ib;
                out->tag_rc_inc[tid] = (uint64_t)ri;
                out->tag_rc_dec[tid] = (uint64_t)rd;
                out->tag_rc_atomic_inc[tid] = (uint64_t)rai;
                out->tag_rc_atomic_dec[tid] = (uint64_t)rad;
                out->tag_rc_destroy[tid] = (uint64_t)rdes;
                out->tag_rc_immortal[tid] = (uint64_t)rimm;
            }
        } else if (strncmp(line, "TYPE ", 5) == 0) {
            unsigned tid = 0;
            unsigned long long drop_pc = 0, ac = 0, ab = 0, fc = 0, fb = 0, ic = 0, ib = 0;
            int n = sscanf(line + 5, "%u 0x%llx %llu %llu %llu %llu %llu %llu",
                           &tid, &drop_pc, &ac, &ab, &fc, &fb, &ic, &ib);
            assert(n == 8);
            out->type_lines++;
            out->type_live += ic;
            out->type_bytes += ib;
            if (ac != fc || ab != fb || ic != 0 || ib != 0) {
                out->type_mismatch = 1;
            }
            if (tid == PION_TAG_STRUCT && drop_pc != 0) {
                out->saw_custom_drop_type = 1;
            }
        } else if (strncmp(line, "CPU_PC ", 7) == 0) {
            unsigned long long pc = 0, cnt = 0;
            assert(sscanf(line + 7, "0x%llx %llu", &pc, &cnt) == 2);
            assert(pc != 0 && cnt > 0);
            if (out->cpu_pc_lines < 4096) {
                out->cpu_pcs[out->cpu_pc_lines] = (uintptr_t)pc;
                out->cpu_pc_counts[out->cpu_pc_lines] = (uint64_t)cnt;
            }
            out->cpu_pc_lines++;
            out->cpu_samples += (uint64_t)cnt;
        } else if (strncmp(line, "SITE ", 5) == 0) {
            unsigned long long sid = 0;
            char op[16] = {0};
            unsigned long long cnt = 0, bytes = 0;
            assert(sscanf(line + 5, "%llu %15s %llu %llu", &sid, op, &cnt, &bytes) == 4);
            assert(sid > 0 && cnt > 0);
            if (out->site_lines < 32) {
                int idx = out->site_lines;
                out->site_ids[idx] = (uint64_t)sid;
                out->site_ops[idx] = (strcmp(op, "alloc") == 0) ? 1
                                   : (strcmp(op, "rc_inc") == 0) ? 2 : 3;
                out->site_counts[idx] = (uint64_t)cnt;
                out->site_bytes[idx] = (uint64_t)bytes;
            }
            out->site_lines++;
        } else if (strncmp(line, "STACK ", 6) == 0) {
            char kind[32] = {0};
            unsigned tid = 0;
            unsigned long long cnt = 0, bytes = 0;
            assert(sscanf(line + 6, "%31s %u %llu %llu", kind, &tid, &cnt, &bytes) == 4);
            if (strcmp(kind, "cpu") == 0) {
                /* frames: comma-separated hex list after the 4 numeric fields */
                const char *fr = line + 6;
                for (int k = 0; k < 4 && fr; k++) {
                    fr = strchr(fr, ' ');
                    if (fr) fr++;
                }
                if (k_cpu_frames_ok(fr)) {
                    uint64_t depth = 1;
                    for (const char *c = fr; *c; c++) depth += (*c == ',');
                    if (depth > out->stack_cpu_max_depth) out->stack_cpu_max_depth = depth;
                    if (depth == 1) out->stack_cpu_leaf_only_samples += (uint64_t)cnt;
                    if (depth == 128) out->stack_cpu_full_depth_samples += (uint64_t)cnt;
                    uintptr_t leaf = (uintptr_t)strtoull(fr, NULL, 16);
                    int known = 0;
                    uint64_t npcs = out->cpu_pc_lines < 4096 ? out->cpu_pc_lines : 4096;
                    for (uint64_t q = 0; q < npcs; q++) {
                        if (out->cpu_pcs[q] == leaf) { known = 1; break; }
                    }
                    if (!known) out->stack_cpu_leaf_unknown++;
                }
                out->stack_cpu_lines++;
                out->stack_cpu_samples += (uint64_t)cnt;
            } else if (strcmp(kind, "alloc") == 0) out->stack_alloc_lines++;
            else if (strcmp(kind, "rc") == 0) out->stack_rc_lines++;
            else if (strcmp(kind, "alloc_rt") == 0) {
                out->stack_alloc_rt_lines++;
                if (tid == PION_TAG_STRUCT) out->stack_alloc_rt_struct_lines++;
            }
            else if (strcmp(kind, "rc_rt") == 0) out->stack_rc_rt_lines++;
            else if (strcmp(kind, "backing") == 0) out->stack_backing_lines++;
            else if (strcmp(kind, "inuse") == 0) {
                const char *fr = line + 6;
                for (int k = 0; k < 4 && fr; k++) {
                    fr = strchr(fr, ' ');
                    if (fr) fr++;
                }
                assert(fr != NULL);
                if (strcmp(fr, "0x0") == 0) out->stack_inuse_unsampled++;
                out->stack_inuse_lines++;
                out->stack_inuse_count += (uint64_t)cnt;
                out->stack_inuse_bytes += (uint64_t)bytes;
            }
        }
    }
    fclose(f);
}

/* ============================================================================
 * Sub-test 1: Full Conservation (all bypasses, deep tree, realloc, Map, MT)
 * ============================================================================ */

typedef struct TreeNode {
    struct TreeNode *next;
    int64_t id;
} TreeNode;

static void tree_node_drop(void *payload) {
    TreeNode *n = (TreeNode *)payload;
    if (n->next) {
        pion_rc_dec(n->next);
        n->next = NULL;
    }
}

typedef struct MtEnv {
    void *shared_str;
    void *shared_arr;
} MtEnv;

static void mt_env_drop(void *payload) {
    MtEnv *e = (MtEnv *)payload;
    if (e->shared_str) pion_rc_dec(e->shared_str);
    if (e->shared_arr) pion_rc_dec(e->shared_arr);
}

static void mt_worker(void *env_ptr) {
    MtEnv *e = (MtEnv *)env_ptr;
    pion_rc_inc(e->shared_str);
    pion_rc_dec(e->shared_str);
    for (int i = 0; i < 64; i++) {
        void *s = pion_int_to_str(i * 1000 + 7);
        void *a = pion_arr_new(4, 1);
        pion_arr_push_owned(a, (int64_t)(uintptr_t)s);
        pion_rc_dec(a);
    }
    void *big = pion_alloc(300000u, PION_TAG_STRUCT, NULL);
    pion_rc_dec(big);
}

PION_STATIC_STRING_DEF(k_immortal, "immortal_literal");

static int run_sub_conservation(void) {
    /* 1. Short-string split + pion_arr_drop */
    void *csv = pion_str_from_cstr("a,bb,ccc,dddd,eeeee,ffffff,ggggggg,hhhhhhhh,1,2,3,4,5,6,7", 56);
    void *sep = pion_str_from_cstr(",", 1);
    void *parts = pion_str_split(csv, sep);
    pion_rc_dec(parts);
    pion_rc_dec(sep);
    pion_rc_dec(csv);

    /* 2. pion_read_file_obj (small + large > 256 KB) */
    char tmpf[256];
    snprintf(tmpf, sizeof(tmpf), "/tmp/pion_prof_test_file_%ld.txt", (long)getpid());
    FILE *fp = fopen(tmpf, "wb");
    assert(fp != NULL);
    char block[1024];
    memset(block, 'x', sizeof(block));
    for (int i = 0; i < 300; i++) {
        assert(fwrite(block, 1, sizeof(block), fp) == sizeof(block));
    }
    fclose(fp);
    void *path_str = pion_str_from_cstr(tmpf, (int64_t)strlen(tmpf));
    int32_t ok = 0;
    void *fcontent = pion_world_fs_read(NULL, path_str, &ok);
    assert(ok == 1 && pion_str_len(fcontent) == 300 * 1024);
    pion_rc_dec(fcontent);
    pion_rc_dec(path_str);
    unlink(tmpf);

    /* 3. Deep recursive tree (depth = 120 > 64 worklist threshold) */
    TreeNode *head = NULL;
    for (int i = 0; i < 120; i++) {
        TreeNode *node = (TreeNode *)pion_alloc((uint32_t)sizeof(TreeNode), PION_TAG_STRUCT, tree_node_drop);
        node->next = head;
        node->id = i;
        head = node;
    }
    pion_rc_dec(head);

    /* 4. Container realloc growth past PION_MED_MAX_BYTES (262144 B) */
    PionStrBuf *small = pion_strbuf_new(-1);
    pion_strbuf_push_byte(small, 'x');
    assert(small->data == (char *)(small + 1));
    pion_rc_dec(small);

    PionStrBuf *sb = pion_strbuf_new(32);
    assert(sb->data == (char *)(sb + 1));
    void *chunk = pion_str_from_cstr(block, 1024);
    for (int i = 0; i < 600; i++) {
        pion_strbuf_push_str(sb, chunk);
    }
    assert(sb->data != (char *)(sb + 1) && sb->len == 600 * 1024);
    pion_rc_dec(chunk);
    pion_rc_dec(sb);

    void *big_arr = pion_arr_new(8, 0);
    for (int64_t i = 0; i < 70000; i++) {
        pion_arr_push(big_arr, i);
    }
    pion_rc_dec(big_arr);

    /* 5. Map rehash + copy + remove + drop */
    void *m = pion_map_new(1);
    for (int i = 0; i < 400; i++) {
        void *k = pion_int_to_str(i);
        void *v = pion_int_to_str(i * 3);
        pion_map_set(m, k, (int64_t)(uintptr_t)v);
        pion_rc_dec(k);
        pion_rc_dec(v);
    }
    void *m2 = pion_map_copy(m);
    for (int i = 0; i < 200; i++) {
        void *k = pion_int_to_str(i);
        pion_map_remove(m, k);
        pion_rc_dec(k);
    }
    pion_rc_dec(m2);
    pion_rc_dec(m);

    /* 6. Immortal RC ops */
    pion_rc_inc(k_immortal);
    pion_rc_dec(k_immortal);
    pion_rc_freeze(k_immortal);

    /* 7. Large managed object + med-cache managed object */
    void *med = pion_alloc(4096u, PION_TAG_STRUCT, NULL);
    void *large = pion_alloc(300000u, PION_TAG_STRUCT, NULL);
    pion_rc_dec(med);
    pion_rc_dec(large);

    /* 8. Multithreaded scope/spawn cross-thread alloc/free & address reuse */
    void *scope = pion_scope_begin();
    MtEnv *env = (MtEnv *)pion_alloc((uint32_t)sizeof(MtEnv), PION_TAG_STRUCT, mt_env_drop);
    env->shared_str = pion_str_from_cstr("shared_mt_string", 16);
    env->shared_arr = pion_arr_new(4, 0);
    pion_arr_push(env->shared_arr, 42);
    pion_rc_freeze(env->shared_str);
    pion_rc_freeze(env->shared_arr);
    for (int t = 0; t < 4; t++) {
        pion_scope_spawn(scope, mt_worker, env);
    }
    pion_scope_end(scope);
    pion_rc_dec(env);

    /* 9. Bytes: inline (<= 464 B, one allocation) and separate-buffer (> 464 B)
     * new / from_ptr / concat / slice / take_imm (copy and steal) / to_imm. */
    static const int64_t bytes_lens[] = {0, 1, 16, 232, 233, 464, 465, 512, 1024, 2048, 8192, 300000};
    for (size_t i = 0; i < sizeof(bytes_lens) / sizeof(bytes_lens[0]); i++) {
        int64_t n = bytes_lens[i];
        void *bn = pion_bytes_new(n);
        void *cat = pion_bytes_concat(bn, bn);
        void *sl = pion_bytes_slice(cat, 1, n);
        void *fp2 = pion_bytes_from_ptr(((PionBytes *)cat)->data, n);
        void *ti = pion_bytes_take_imm(fp2);
        void *im = pion_bytes_to_imm(sl);
        pion_rc_dec(im);
        pion_rc_dec(ti);
        pion_rc_dec(fp2);
        pion_rc_dec(sl);
        pion_rc_dec(cat);
        pion_rc_dec(bn);
    }

    /* 10. Arrays allocated without a drop_fn (empty, inline scalars) that gain
     * pion_arr_drop when they grow a separate buffer, inline object arrays,
     * and a take_imm steal: every Array keeps one by_type slot, so alloc and
     * free stay paired per type (type_mismatch == 0). */
    {
        void *e0 = pion_arr_new(0, 0);
        pion_rc_dec(e0);
        void *eg = pion_arr_new(0, 1);
        void *is = pion_arr_new(4, 0);
        void *io = pion_arr_new(4, 1);
        for (int64_t i = 0; i < 40; i++) {
            void *s = pion_int_to_str(i);
            pion_arr_push(eg, (int64_t)(uintptr_t)s);
            if (i < 4) pion_arr_push(io, (int64_t)(uintptr_t)s);
            pion_rc_dec(s);
            pion_arr_push(is, i);
        }
        void *stolen = pion_arr_take_imm(is); /* grown: separate buffer stolen */
        void *small = pion_arr_new(4, 4);
        pion_arr_push(small, 1);
        void *copied = pion_arr_take_imm(small); /* inline: copied */
        pion_rc_dec(copied);
        pion_rc_dec(small);
        pion_rc_dec(stolen);
        pion_rc_dec(is);
        pion_rc_dec(io);
        pion_rc_dec(eg);
    }

    return 0;
}

/* ============================================================================
 * Sub-test 2: Retained live objects
 * ============================================================================ */

static int run_sub_retained(void) {
    void *kept[3];
    for (int i = 0; i < 10; i++) {
        void *s = pion_str_from_cstr("retained_payload_test", 21);
        if (i < 3) {
            kept[i] = s;
        } else {
            pion_rc_dec(s);
        }
    }
    /* Intentionally flush while 3 strings are still live, then clean up */
    pion_prof_flush();
    for (int i = 0; i < 3; i++) {
        pion_rc_dec(kept[i]);
    }
    return 0;
}

/* ============================================================================
 * Sub-test 3: CPU SIGPROF stress inside libc qsort / memcpy
 * ============================================================================ */

static int cmp_i32(const void *a, const void *b) {
    int va = *(const int *)a;
    int vb = *(const int *)b;
    return (va > vb) - (va < vb);
}

/* A framed hot loop for the frame-pointer stack check: it calls through a
 * volatile function pointer, so it is never a frameless leaf, and it runs for
 * 60 ms of process CPU time, so SIGPROF samples land in it whatever the load. */
static volatile uint64_t g_spin_sink = 0;
static void spin_tick(uint64_t x) { g_spin_sink = x; }
static void (*volatile g_spin_tick)(uint64_t) = spin_tick;

#if defined(__GNUC__) || defined(__clang__)
__attribute__((noinline))
#endif
static uint64_t spin_framed_cpu(uint64_t cpu_us) {
    struct timespec ts;
    clock_gettime(CLOCK_PROCESS_CPUTIME_ID, &ts);
    uint64_t t0 = (uint64_t)ts.tv_sec * 1000000ULL + (uint64_t)ts.tv_nsec / 1000ULL;
    uint64_t acc = 1;
    for (;;) {
        for (int i = 0; i < 4096; i++) acc = acc * 6364136223846793005ULL + 1442695040888963407ULL;
        g_spin_tick(acc);
        clock_gettime(CLOCK_PROCESS_CPUTIME_ID, &ts);
        uint64_t t = (uint64_t)ts.tv_sec * 1000000ULL + (uint64_t)ts.tv_nsec / 1000ULL;
        if (t - t0 >= cpu_us) break;
    }
    return acc;
}

/* Non-tail recursion (the volatile call after the recursive one keeps every
 * frame): samples taken in spin_framed_cpu sit under `depth` deep_spin frames. */
#if defined(__GNUC__) || defined(__clang__)
__attribute__((noinline))
#endif
static uint64_t deep_spin(int depth, uint64_t cpu_us) {
    if (depth == 0) return spin_framed_cpu(cpu_us);
    uint64_t r = deep_spin(depth - 1, cpu_us);
    g_spin_tick(r);
    return r + (uint64_t)depth;
}

static int run_sub_cpu(void) {
    (void)spin_framed_cpu(60000ULL);
    /* Deeper than the 128-frame limit: kept stacks are exactly 128 deep. */
    (void)deep_spin(150, 60000ULL);
    const size_t N = 16384;
    int *buf1 = (int *)malloc(N * sizeof(int));
    int *buf2 = (int *)malloc(N * sizeof(int));
    assert(buf1 && buf2);
    uint64_t t0 = (uint64_t)pion_clock_monotonic_us();
    uint32_t seed = 0x12345678u;
    int rounds = 0;
    while ((uint64_t)pion_clock_monotonic_us() - t0 < 120000ULL || rounds < 20) {
        for (size_t i = 0; i < N; i++) {
            seed = seed * 1664525u + 1013904223u;
            buf1[i] = (int)seed;
        }
        memcpy(buf2, buf1, N * sizeof(int));
        qsort(buf2, N, sizeof(int), cmp_i32);
        rounds++;
    }
    free(buf1);
    free(buf2);
    return 0;
}

/* Whether the CPU sampler has had enough chances. Fixed work does not tell: a
 * fast CPU does it between a few ticks of the kernel, which ITIMER_PROF waits for
 * (4 ms at CONFIG_HZ=250, 10 ms at 100). On Linux the test counts the signals
 * itself, on their way to the profiler's handler: each one that comes while
 * g_count_ticks is set must become a sample. After 5 s of CPU time it gives up,
 * and the count of samples fails the test. macOS has no signal: 120 ms of CPU
 * time are about 120 periods. */
enum { WANTED_SAMPLES = 24 };
static volatile sig_atomic_t g_count_ticks = 0;
#if defined(__APPLE__)
static void count_ticks(void) {}
static int sampled_enough(void) { return clock() >= CLOCKS_PER_SEC / 1000 * 120; }
#else
static volatile sig_atomic_t g_ticks = 0;
static struct sigaction g_prof_action;

static void count_tick(int sig, siginfo_t *info, void *uctx) {
    if (g_count_ticks) g_ticks++;
    g_prof_action.sa_sigaction(sig, info, uctx);
}

static void count_ticks(void) {
    assert(sigaction(SIGPROF, NULL, &g_prof_action) == 0);
    assert(g_prof_action.sa_flags & SA_SIGINFO);
    struct sigaction sa = g_prof_action;
    sa.sa_sigaction = count_tick;
    assert(sigaction(SIGPROF, &sa, NULL) == 0);
}

static int sampled_enough(void) { return g_ticks >= WANTED_SAMPLES || clock() >= CLOCKS_PER_SEC * 5; }
#endif

/* Time spent computing without a system call, broken now and then by the first
 * touch of a fresh page. Samples must land where the time goes, and not where
 * the thread enters the kernel. */
enum { FAULT_PAGES = 64, FAULT_STEP = 65536, FAULT_SPIN = 60000 };

/* A loop in its own block of code, so that a PC tells who was sampled. Compilers
 * unroll it to up to 200 bytes. */
enum { SPIN_CODE_BYTES = 256 };
#define SPIN_LOOP_FN __attribute__((noinline, aligned(256)))

SPIN_LOOP_FN static void spin_no_syscall(void) {
    for (int i = 0; i < FAULT_SPIN; i++) g_spin_sink = g_spin_sink * 31u + (uint64_t)i;
}

static uint64_t samples_in_loop(const ParsedProf *p, void (*loop)(void)) {
    uintptr_t lo = p->anchor_addr + ((uintptr_t)loop - (uintptr_t)pion_prof_anchor);
    uint64_t n = 0;
    for (uint64_t q = 0; q < p->cpu_pc_lines; q++) {
        if (p->cpu_pcs[q] - lo < SPIN_CODE_BYTES) n += p->cpu_pc_counts[q];
    }
    return n;
}

static int run_sub_fault_share(void) {
    size_t bytes = (size_t)FAULT_PAGES * FAULT_STEP;
    count_ticks();
    g_count_ticks = 1;
    while (!sampled_enough()) {
        volatile char *pages = mmap(NULL, bytes, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
        assert(pages != MAP_FAILED);
        for (size_t off = 0; off < bytes; off += FAULT_STEP) {
            spin_no_syscall();
            pages[off] = 1;
        }
        assert(munmap((void *)pages, bytes) == 0);
    }
    return 0;
}

/* A fork may copy the profiler in the middle of a sample: the child must still
 * be able to pause and flush. */
static int run_sub_fork_pause(void) {
    for (int i = 0; i < 200; i++) {
        (void)spin_framed_cpu(100ULL);
        pid_t pid = fork();
        assert(pid >= 0);
        if (pid == 0) {
            alarm(10);
            pion_prof_pause();
            _exit(0);
        }
        int st = 0;
        while (waitpid(pid, &st, 0) < 0) assert(errno == EINTR);
        assert(WIFEXITED(st) && WEXITSTATUS(st) == 0);
    }
    return 0;
}

#if defined(__APPLE__)
/* CPU time spent before the profiler starts is not in the report. This file is
 * linked ahead of the profiler, so its constructor runs first. */
static const char PRE_SPIN_ENV[] = "PION_TEST_PRE_SPIN";

__attribute__((constructor)) static void spin_before_profiler(void) {
    if (getenv(PRE_SPIN_ENV)) (void)spin_framed_cpu(60000ULL);
}

static int run_sub_deep(void) {
    (void)deep_spin(170, 40000ULL);
    return 0;
}

/* Two threads take turns through pipes: each is mostly waiting, but its samples
 * belong to the loop where it spends its time. */
enum { TURNS = 300 };
static int g_turn_ping[2], g_turn_pong[2];

SPIN_LOOP_FN static void spin_turn_worker(void) {
    for (int i = 0; i < FAULT_SPIN * 2; i++) g_spin_sink = g_spin_sink * 33u + (uint64_t)i;
}

static void *turn_worker(void *arg) {
    char c;
    (void)arg;
    while (read(g_turn_ping[0], &c, 1) == 1) {
        spin_turn_worker();
        assert(write(g_turn_pong[1], &c, 1) == 1);
    }
    return NULL;
}

static int run_sub_turns(void) {
    pthread_t t;
    char c = 0;
    assert(pipe(g_turn_ping) == 0 && pipe(g_turn_pong) == 0);
    assert(pthread_create(&t, NULL, turn_worker, NULL) == 0);
    for (int i = 0; i < TURNS; i++) {
        for (int k = 0; k < 8; k++) spin_no_syscall();
        assert(write(g_turn_ping[1], &c, 1) == 1);
        assert(read(g_turn_pong[0], &c, 1) == 1);
    }
    close(g_turn_ping[1]);
    assert(pthread_join(t, NULL) == 0);
    return 0;
}

/* A worker woken by a clock of the sampling frequency, always in the same part of
 * the period, then one burst of other work. */
enum { BEATS = 100, BEAT_US = 5000 };

static void *beat_worker(void *arg) {
    (void)arg;
    uint64_t start = pion_clock_monotonic_us();
    for (int i = 0; i < BEATS; i++) {
        /* The next beat still to come, however late the last one was. */
        usleep((useconds_t)(BEAT_US - (pion_clock_monotonic_us() - start) % BEAT_US));
        for (int k = 0; k < 4; k++) spin_turn_worker();
    }
    for (int k = 0; k < 20; k++) spin_no_syscall();
    return NULL;
}

static int run_sub_beat(void) {
    pthread_t t;
    assert(pthread_create(&t, NULL, beat_worker, NULL) == 0);
    assert(pthread_join(t, NULL) == 0);
    return 0;
}

/* A thread must be stopped right after it was seen running, before the sampler
 * asks the next one: with many threads it would else be doing something else, or
 * be asleep, when its stack is read. How much time passes there depends on the
 * machine, so the test does not measure it. It stands between the sampler and
 * thread_info: the worker is in spin_seen whenever the sampler asks about it, and
 * goes on to spin_later before the sampler learns anything about another thread.
 *
 * The sampler asks about a stopped thread again: if its CPU time has not grown, it
 * had no core. The worker, told so in every other look, was computing and counts all
 * the same. The sleepers, all said to be running, are in a system call and do not.
 *
 * Nor does a thread get more samples than its CPU time allows, plus QUOTA_SPARE,
 * however often a look finds it running. The first looks are told of next to no
 * CPU time. */
enum { ASKED_THREADS = 8, ASKED_LOOKS = 100, POOR_LOOKS = 50, QUOTA_SPARE = 4 };
enum { AT_SEEN = 1, AT_LATER, AT_END };
static kern_return_t (*g_thread_info)(thread_inspect_t, thread_flavor_t, thread_info_t, mach_msg_type_number_t *);
static _Atomic mach_port_t g_asked_worker = MACH_PORT_NULL;
static _Atomic int g_worker_goal = AT_SEEN, g_worker_at = 0;
static _Atomic int g_asked_looks = 0; /* those that stopped the worker */

__attribute__((constructor)) static void find_thread_info(void) {
    *(void **)&g_thread_info = dlsym(RTLD_NEXT, "thread_info");
    assert(g_thread_info);
}

static void send_worker_to(int goal) {
    atomic_store(&g_worker_goal, goal);
    while (atomic_load(&g_worker_at) != goal) usleep(10);
}

/* The samples of a thread are counted against its CPU time. Here the test tells the
 * sampler that time, in units of the period, and counts how often it stops the thread:
 *   first 2 more in every look, so it is stopped in each;
 *   then 5, less than before: another thread of the same port name, which is owed
 *   nothing yet and so gets the spare samples, no less and no more;
 *   after a short pause very many, which it used in the pause: the spare ones again. */
enum { TOLD_HZ = 200, TOLD_LOOKS = 20 };
enum { TOLD_GROWS = 0, TOLD_LESS, TOLD_PAUSED, TOLD_PHASES };
static _Atomic int g_told_looks = -1; /* -1: not told */
static _Atomic int g_told_stops[TOLD_PHASES];

static void tell_cpu_time(thread_extended_info_t info, int stopped) {
    static int look = 0; /* sampler thread only */
    if (!stopped) look = atomic_fetch_add(&g_told_looks, 1);
    int phase = look / TOLD_LOOKS;
    if (phase > TOLD_PAUSED) phase = TOLD_PAUSED;
    if (stopped) atomic_fetch_add(&g_told_stops[phase], 1);
    int periods = phase == TOLD_GROWS ? 2 * look : phase == TOLD_LESS ? 5 : 1000;
    info->pth_run_state = TH_STATE_RUNNING;
    info->pth_system_time = 0;
    info->pth_user_time = (uint64_t)periods * (1000000000u / TOLD_HZ);
}

/* The profiler is linked statically, so its calls come here. */
kern_return_t thread_info(thread_inspect_t port, thread_flavor_t flavor, thread_info_t out,
                          mach_msg_type_number_t *count) {
    static thread_extended_info_data_t seen; /* sampler thread only */
    static int look = 0, poor_looks = 0;
    static uint64_t told_ns = 0;
    mach_port_t worker = atomic_load(&g_asked_worker);
    if (worker == MACH_PORT_NULL) return g_thread_info(port, flavor, out, count);
    assert(flavor == THREAD_EXTENDED_INFO);
    thread_basic_info_data_t basic;
    mach_msg_type_number_t n = THREAD_BASIC_INFO_COUNT;
    int stopped = port == worker &&
                  g_thread_info(port, THREAD_BASIC_INFO, (thread_info_t)&basic, &n) == KERN_SUCCESS &&
                  basic.suspend_count > 0;
    int told = atomic_load(&g_told_looks) >= 0;
    if (!stopped && !told) send_worker_to(port == worker ? AT_SEEN : AT_LATER);
    kern_return_t rc = g_thread_info(port, flavor, out, count);
    if (rc != KERN_SUCCESS) return rc;
    thread_extended_info_t info = (thread_extended_info_t)out;
    if (told && port == worker) {
        tell_cpu_time(info, stopped);
        return rc;
    }
    if (port != worker) {
        info->pth_run_state = told ? TH_STATE_WAITING : TH_STATE_RUNNING;
        return rc;
    }
    if (poor_looks < POOR_LOOKS) {
        info->pth_user_time = ++told_ns;
        info->pth_system_time = 0;
        poor_looks += !stopped;
    } else if (!stopped) {
        seen = *info;
    } else {
        if (look++ % 2 != 0) *info = seen;
        atomic_fetch_add(&g_asked_looks, 1);
    }
    return rc;
}

SPIN_LOOP_FN static void spin_seen(void) {
    atomic_store(&g_worker_at, AT_SEEN);
    while (atomic_load_explicit(&g_worker_goal, memory_order_relaxed) == AT_SEEN) g_spin_sink += 1u;
}

SPIN_LOOP_FN static void spin_later(void) {
    atomic_store(&g_worker_at, AT_LATER);
    while (atomic_load_explicit(&g_worker_goal, memory_order_relaxed) == AT_LATER) g_spin_sink += 3u;
}

static void *asked_worker(void *arg) {
    (void)arg;
    while (atomic_load(&g_worker_goal) != AT_END) {
        spin_seen();
        spin_later();
    }
    return NULL;
}

static void *sleeper(void *arg) {
    char c;
    ssize_t n = read(((int *)arg)[0], &c, 1);
    assert(n == 0);
    return NULL;
}

static int run_sub_asked(void) {
    pthread_t t, sleepers[ASKED_THREADS];
    int never[2];
    alarm(60);
    assert(pipe(never) == 0);
    /* Some before and some after the worker, whatever the order they are asked in. */
    for (int i = 0; i < ASKED_THREADS; i++) {
        if (i == ASKED_THREADS / 2) assert(pthread_create(&t, NULL, asked_worker, NULL) == 0);
        assert(pthread_create(&sleepers[i], NULL, sleeper, never) == 0);
    }
    pion_prof_pause();
    pion_prof_reset();
    atomic_store(&g_asked_worker, pthread_mach_thread_np(t));
    pion_prof_resume();
    while (atomic_load(&g_asked_looks) < ASKED_LOOKS) usleep(1000);
    pion_prof_pause(); /* waits for the look being taken, which needs the worker */
    atomic_store(&g_asked_worker, MACH_PORT_NULL);
    atomic_store(&g_worker_goal, AT_END);
    close(never[1]);
    assert(pthread_join(t, NULL) == 0);
    for (int i = 0; i < ASKED_THREADS; i++) assert(pthread_join(sleepers[i], NULL) == 0);
    return 0;
}

/* Pauses once the sampler has taken `looks` looks. */
static void pause_after_looks(int looks) {
    while (atomic_load(&g_told_looks) < looks) usleep(500);
    pion_prof_pause();
}

static int run_sub_told(void) {
    pthread_t t;
    alarm(60);
    assert(pthread_create(&t, NULL, asked_worker, NULL) == 0);
    pion_prof_pause();
    atomic_store(&g_told_looks, 0);
    atomic_store(&g_asked_worker, pthread_mach_thread_np(t));
    pion_prof_resume();
    pause_after_looks(TOLD_LOOKS * TOLD_PAUSED);
    int less = atomic_load(&g_told_stops[TOLD_LESS]), late = atomic_load(&g_told_stops[TOLD_PAUSED]);
    atomic_store(&g_told_looks, TOLD_LOOKS * TOLD_PAUSED);
    pion_prof_resume();
    pause_after_looks(TOLD_LOOKS * TOLD_PHASES);
    atomic_store(&g_asked_worker, MACH_PORT_NULL);
    atomic_store(&g_worker_goal, AT_END);
    assert(pthread_join(t, NULL) == 0);
    int grows = atomic_load(&g_told_stops[TOLD_GROWS]), paused = atomic_load(&g_told_stops[TOLD_PAUSED]) - late;
    if (grows != TOLD_LOOKS || less != QUOTA_SPARE || paused != QUOTA_SPARE) {
        fprintf(stderr, "samples of a thread with CPU time to spare: %d, of a new one: %d, after a pause: %d, not %d, %d, %d\n",
                grows, less, paused, TOLD_LOOKS, QUOTA_SPARE, QUOTA_SPARE);
        return 1;
    }
    return 0;
}

/* Threads that live for less than two periods. */
static void *brief_worker(void *arg) {
    (void)arg;
    for (int k = 0; k < 20; k++) spin_turn_worker();
    for (int k = 0; k < 40; k++) spin_no_syscall();
    return NULL;
}

static int run_sub_brief(void) {
    for (int i = 0; i < 80; i++) {
        pthread_t t;
        assert(pthread_create(&t, NULL, brief_worker, NULL) == 0);
        assert(pthread_join(t, NULL) == 0);
    }
    return 0;
}

/* Windows shorter than a period add up, and nothing between them is sampled. */
static int run_sub_short_windows(void) {
    for (int i = 0; i < 400; i++) {
        (void)spin_framed_cpu(300ULL);
        pion_prof_pause();
        spin_turn_worker();
        pion_prof_resume();
    }
    return 0;
}

uint64_t pion_prof_next_period_for_test(uint64_t period, uint64_t start,
                                        uint64_t now, uint64_t period_ns);

static void test_sampler_period(void) {
    const uint64_t T = 1000000000ULL / 997ULL;
    const uint64_t start = 1000000000000000ULL;
    /* Early, on-time, and boundary-crossing late wakeups advance by exactly 1. */
    assert(pion_prof_next_period_for_test(0u, start, start - 10u, T) == 1u);
    assert(pion_prof_next_period_for_test(5u, start, start + 5u * T - 50000u, T) == 6u);
    assert(pion_prof_next_period_for_test(5u, start, start + 5u * T + T / 2u, T) == 6u);
    assert(pion_prof_next_period_for_test(5u, start, start + 6u * T, T) == 6u);
    assert(pion_prof_next_period_for_test(5u, start, start + 7u * T - 1u, T) == 6u);
    /* Multi-period stalls jump to `in` without a catch-up burst. */
    assert(pion_prof_next_period_for_test(5u, start, start + 7u * T, T) == 7u);
    assert(pion_prof_next_period_for_test(5u, start, start + 55u * T + 12345u, T) == 55u);
    /* Sustained wakeup delays of 500 us and 800 us keep ~1.0x rate without bursts. */
    const uint64_t delays[2] = {500000ULL, 800000ULL};
    for (int d = 0; d < 2; d++) {
        uint64_t lat = delays[d];
        uint64_t now = start;
        uint64_t period = 0;
        uint64_t seed = 0x123456789abcdef0ULL + (uint64_t)d;
        uint64_t recent[16] = {0};
        uint64_t head = 0, tail = 0;
        uint64_t max_in_10ms = 0;
        const uint64_t N = 10000u;
        for (uint64_t i = 0; i < N; i++) {
            seed = seed * 6364136223846793005ULL + 1442695040888963407ULL;
            uint64_t at = start + period * T + (seed >> 16) % T;
            if (at > now) now = at + lat;
            recent[tail++ & 15u] = now;
            while (head < tail && now - recent[head & 15u] >= 10000000ULL) head++;
            if (tail - head > max_in_10ms) max_in_10ms = tail - head;
            period = pion_prof_next_period_for_test(period, start, now, T);
        }
        uint64_t expected = (now - start) / T;
        assert(N * 99u <= expected * 100u && N * 100u <= expected * 101u);
        assert(max_in_10ms <= 12u);
    }
}
#endif

enum { FOREIGN_LANES = 4, FOREIGN_ROUNDS = 64 };

static void *register_short_lived_thread(void *arg) {
    (void)arg;
    pion_prof_thread_init();
    return NULL;
}

#if defined(__APPLE__)
/* The sampler thread meets every thread by itself. A worker reads its clock in
 * a loop, so it is there for several periods. */
static void *sample_short_lived_thread(void *arg) {
    (void)arg;
    struct timespec ts;
    do {
        clock_gettime(CLOCK_THREAD_CPUTIME_ID, &ts);
    } while (ts.tv_sec == 0 && ts.tv_nsec < 2000000L);
    return NULL;
}
#else
/* Each short-lived worker queues a SIGPROF to itself before unblocking it,
 * so the test exercises the handler on these threads regardless of where
 * the process-wide 4 kHz timer's expirations are delivered. */
static void *sample_short_lived_thread(void *arg) {
    const sigset_t *sigprof = arg;
    assert(pthread_kill(pthread_self(), SIGPROF) == 0);
    assert(pthread_sigmask(SIG_UNBLOCK, sigprof, NULL) == 0);
    return NULL;
}
#endif

static int run_sub_foreign_cpu(void) {
    sigset_t sigprof;
    assert(sigemptyset(&sigprof) == 0);
    assert(sigaddset(&sigprof, SIGPROF) == 0);
    assert(pthread_sigmask(SIG_BLOCK, &sigprof, NULL) == 0);
    /* Discard any 4 kHz tick delivered to the registered main thread during startup
     * before SIGPROF was blocked, so only foreign single-frame samples are asserted. */
    pion_prof_reset();
    for (int round = 0; round < FOREIGN_ROUNDS; round++) {
        pthread_t threads[FOREIGN_LANES];
        /* Return registered stack slots to the pool before the next batch.
         * pthread may immediately reuse those stacks for foreign threads. */
        for (int i = 0; i < FOREIGN_LANES; i++)
            assert(pthread_create(&threads[i], NULL, register_short_lived_thread, NULL) == 0);
        for (int i = 0; i < FOREIGN_LANES; i++) assert(pthread_join(threads[i], NULL) == 0);
        for (int i = 0; i < FOREIGN_LANES; i++)
            assert(pthread_create(&threads[i], NULL, sample_short_lived_thread, &sigprof) == 0);
        for (int i = 0; i < FOREIGN_LANES; i++) assert(pthread_join(threads[i], NULL) == 0);
    }
    pion_prof_flush();
    return 0;
}

/* ============================================================================
 * Stacks that a program switches to (fibers, coroutines)
 * ============================================================================ */

enum { SWITCH_STACK = 65536 };

/* sample_here takes a sample of itself: on Linux exactly one, by a signal that comes as
 * its own system call returns; on macOS it computes for some 10 ms, which are many.
 * sample_without_fp does it, on Linux alone, where the frame pointer means something
 * else, as in a C library that was built without. */
#if defined(__APPLE__)
SPIN_LOOP_FN static void sample_here(void) {
    for (int i = 0; i < FAULT_SPIN * 100; i++) g_spin_sink = g_spin_sink * 31u + (uint64_t)i;
}
SPIN_LOOP_FN static void sample_without_fp(void) { g_spin_sink += 12; }
enum { SAMPLES_WITHOUT_FP = 0 };
#else
static inline __attribute__((always_inline)) void signal_with_fp(uintptr_t fp) {
    long pid = getpid(), tid = syscall(SYS_gettid);
#if defined(__x86_64__)
    long r = SYS_tgkill;
    register uintptr_t r9 __asm__("r9") = fp;
    __asm__ volatile("movq %%rbp, %%r8\n\tmovq %%r9, %%rbp\n\tsyscall\n\tmovq %%r8, %%rbp"
                     : "+a"(r)
                     : "r"(r9), "D"(pid), "S"(tid), "d"((long)SIGPROF)
                     : "rcx", "r8", "r11", "cc", "memory");
#else
    register long r __asm__("x0") = pid;
    register long x1 __asm__("x1") = tid;
    register long x2 __asm__("x2") = SIGPROF;
    register long x8 __asm__("x8") = SYS_tgkill;
    register uintptr_t x10 __asm__("x10") = fp;
    __asm__ volatile("mov x9, x29\n\tmov x29, x10\n\tsvc #0\n\tmov x29, x9"
                     : "+r"(r)
                     : "r"(x1), "r"(x2), "r"(x8), "r"(x10)
                     : "x9", "cc", "memory");
#endif
    assert(r == 0);
}
SPIN_LOOP_FN static void sample_here(void) { signal_with_fp((uintptr_t)__builtin_frame_address(0)); }
SPIN_LOOP_FN static void sample_without_fp(void) { signal_with_fp(0); }
enum { SAMPLES_WITHOUT_FP = 2 };
#endif

/* Only the samples of sample_here: no timer, and nothing from before. */
static void sample_only_here(void) {
#if !defined(__APPLE__)
    struct itimerval zero;
    memset(&zero, 0, sizeof(zero));
    assert(setitimer(ITIMER_PROF, &zero, NULL) == 0);
#endif
    pion_prof_reset();
}

/* Calls fn(arg) on the stack that ends at `top`, with `fp` as the frame pointer. */
__attribute__((noinline))
static void call_on(char *top, uintptr_t fp, void (*fn)(void *), void *arg) {
#if defined(__x86_64__)
    __asm__ volatile(
        "movq %%rsp, %%rbx\n\tmovq %%rbp, %%r12\n\t"
        "movq %%rax, %%rsp\n\tmovq %%rcx, %%rbp\n\t"
        "callq *%%rdx\n\t"
        "movq %%r12, %%rbp\n\tmovq %%rbx, %%rsp"
        : "+a"(top), "+c"(fp), "+d"(fn), "+D"(arg)
        :: "rbx", "r12", "rsi", "r8", "r9", "r10", "r11", "cc", "memory", "xmm0", "xmm1", "xmm2",
           "xmm3", "xmm4", "xmm5", "xmm6", "xmm7", "xmm8", "xmm9", "xmm10", "xmm11", "xmm12",
           "xmm13", "xmm14", "xmm15");
#else
    register void *x0 __asm__("x0") = arg;
    register char *x1 __asm__("x1") = top;
    register uintptr_t x2 __asm__("x2") = fp;
    register void (*x3)(void *) __asm__("x3") = fn;
    __asm__ volatile(
        "mov x19, sp\n\tmov x20, x29\n\t"
        "mov sp, x1\n\tmov x29, x2\n\t"
        "blr x3\n\t"
        "mov x29, x20\n\tmov sp, x19"
        : "+r"(x0), "+r"(x1), "+r"(x2), "+r"(x3)
        :: "x4", "x5", "x6", "x7", "x8", "x9", "x10", "x11", "x12", "x13", "x14", "x15", "x16", "x17",
#if !defined(__APPLE__)
           "x18",
#endif
           "x19", "x20", "x30", "cc", "memory", "v0", "v1", "v2", "v3", "v4", "v5", "v6", "v7",
           "v8", "v9", "v10", "v11", "v12", "v13", "v14", "v15", "v16", "v17", "v18", "v19", "v20",
           "v21", "v22", "v23", "v24", "v25", "v26", "v27", "v28", "v29", "v30", "v31");
#endif
}

/* A call on another stack, and what the profiler hears of it. */
enum { UNTOLD, TOLD, TOLD_AND_SAMPLED_IN_BETWEEN };
typedef struct {
    char *lo;
    void (*body)(void);
    int tell;
    uintptr_t fp; /* what the first function on the stack finds as its frame pointer */
    const void *old_lo;
    const void *old_hi;
} Visit;

SPIN_LOOP_FN static void visit_begins(void *arg) {
    Visit *v = arg;
    if (v->tell == TOLD_AND_SAMPLED_IN_BETWEEN) sample_here();
    if (v->tell) pion_prof_stack_switched();
    v->body();
    if (v->tell) pion_prof_stack_switch(v->old_lo, v->old_hi, NULL, NULL);
    if (v->tell == TOLD_AND_SAMPLED_IN_BETWEEN) sample_here();
    g_spin_sink += 11;
}

SPIN_LOOP_FN static void visit(Visit *v) {
    if (v->tell) pion_prof_stack_switch(v->lo, v->lo + SWITCH_STACK, &v->old_lo, &v->old_hi);
    if (v->tell == TOLD_AND_SAMPLED_IN_BETWEEN) sample_here();
    call_on(v->lo + SWITCH_STACK, v->fp, visit_begins, v);
    if (v->tell == TOLD_AND_SAMPLED_IN_BETWEEN) sample_here();
    if (v->tell) pion_prof_stack_switched();
}

static char *switch_stacks(int n) {
    char *at = mmap(NULL, (size_t)n * SWITCH_STACK, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    assert(at != MAP_FAILED);
    return at;
}

static char *g_stack_a, *g_stack_b, *g_stack_c;

/* Each adds something of its own, or the compiler makes one function of two, and it
 * does so last, or sample_here would take the place of its caller. */
SPIN_LOOP_FN static void on_stack_c(void) {
    sample_here();
    g_spin_sink += 1;
}

SPIN_LOOP_FN static void on_stack_b(void) {
    sample_here();
    visit(&(Visit){.lo = g_stack_c, .body = on_stack_c, .tell = TOLD});
    sample_here();
    g_spin_sink += 2;
}

SPIN_LOOP_FN static void on_stack_a(void) {
    sample_here();
    visit(&(Visit){.lo = g_stack_b, .body = on_stack_b, .tell = TOLD});
    sample_here();
    g_spin_sink += 3;
}

SPIN_LOOP_FN static void nothing(void) { g_spin_sink += 4; }

SPIN_LOOP_FN static void on_untold_stack(void) {
    sample_here();
    g_spin_sink += 5;
}

SPIN_LOOP_FN static void on_endless_stack(void) {
    sample_here();
    g_spin_sink += 6;
}

SPIN_LOOP_FN static void on_stack_without_fp(void) {
    sample_without_fp();
    g_spin_sink += 13;
}

SPIN_LOOP_FN static void on_own_stack(void) {
    sample_here();
    visit(&(Visit){.lo = g_stack_a, .body = on_stack_a, .tell = TOLD});
    sample_here();
    g_spin_sink += 7;
}

/* Whoever switches may know the bounds of the thread's own stack and give those, the lower
 * one maybe from before RLIMIT_STACK was changed. */
SPIN_LOOP_FN static void on_own_by_bounds(void) {
    const void *lo = NULL, *hi = NULL, *left_lo = &lo, *left_hi = &lo;
    assert(pion_prof_stack_at_for_test(__builtin_frame_address(0), &lo, &hi));
    pion_prof_stack_switch((const char *)lo + 4096, hi, NULL, NULL);
    pion_prof_stack_switched();
    sample_here();
    pion_prof_stack_switch(lo, hi, &left_lo, &left_hi);
    pion_prof_stack_switched();
    assert(left_lo == NULL && left_hi == NULL);
    /* One made of its lower part is another one. */
    pion_prof_stack_switch(lo, (const char *)lo + SWITCH_STACK, NULL, NULL);
    pion_prof_stack_switch(NULL, NULL, &left_lo, &left_hi);
    pion_prof_stack_switched();
    assert(left_lo == lo && left_hi == (const char *)lo + SWITCH_STACK);
    g_spin_sink += 14;
}

static void *own_stack_of_thread(void *arg) {
    pion_prof_thread_init(); /* as the threads of a Pion program do */
    on_own_stack();
    return arg;
}

/* The last one is made of memory on the stack of the thread. */
static int run_sub_stacks(void) {
    _Alignas(16) char inner[SWITCH_STACK];
    g_stack_a = switch_stacks(3);
    g_stack_b = g_stack_a + SWITCH_STACK;
    g_stack_c = g_stack_b + SWITCH_STACK;
    sample_only_here();
    on_own_stack();
    on_own_by_bounds();
    pthread_t t;
    assert(pthread_create(&t, NULL, own_stack_of_thread, NULL) == 0);
    assert(pthread_join(t, NULL) == 0);
    visit(&(Visit){.lo = g_stack_a, .body = nothing, .tell = TOLD_AND_SAMPLED_IN_BETWEEN});
    visit(&(Visit){.lo = inner, .body = nothing, .tell = TOLD_AND_SAMPLED_IN_BETWEEN});
    pion_prof_pause();
    return 0;
}

/* One that nobody told of, though it was told of the time before, one like that made of
 * memory on the thread's own, one whose first function finds something else than 0 as
 * its frame pointer, and two samples where there is no frame pointer. */
static int run_sub_lost_stacks(void) {
    _Alignas(16) char inner[SWITCH_STACK];
    g_stack_a = switch_stacks(1);
    visit(&(Visit){.lo = g_stack_a, .body = on_untold_stack, .tell = UNTOLD}); /* before the reset */
    sample_only_here();
    visit(&(Visit){.lo = g_stack_a, .body = nothing, .tell = TOLD});
    visit(&(Visit){.lo = g_stack_a, .body = on_untold_stack, .tell = UNTOLD});
    visit(&(Visit){.lo = inner, .body = on_untold_stack, .tell = UNTOLD});
    visit(&(Visit){.lo = g_stack_a, .body = on_endless_stack, .tell = TOLD, .fp = 24});
    visit(&(Visit){.lo = g_stack_a, .body = on_stack_without_fp, .tell = TOLD});
    sample_without_fp();
    pion_prof_pause();
    return 0;
}

/* The bounds of a stack must never be read as a mix of two. The main thread goes back
 * and forth between the first and the third of three stacks side by side, for the
 * profiler alone, while another one looks up an address on the middle one, its own: bounds
 * from the first to the third would hold that too, and the main thread's are looked at
 * first. */
enum { MIX_LOOKS = 20000000, MIX_SWITCHES = 1000 };
static _Atomic int g_mix_switches, g_mix_over;

static void *look_up_middle_stack(void *arg) {
    char *middle = (char *)arg + SWITCH_STACK;
    pion_prof_stack_switch(middle, middle + SWITCH_STACK, NULL, NULL);
    pion_prof_stack_switched();
    for (int i = 0; i < MIX_LOOKS || g_mix_switches < MIX_SWITCHES; i++) {
        const void *lo, *hi;
        assert(pion_prof_stack_at_for_test(middle + SWITCH_STACK / 2, &lo, &hi));
        assert(lo == middle && hi == middle + SWITCH_STACK);
    }
    g_mix_over = 1;
    return NULL;
}

static int run_sub_mixed_stacks(void) {
    char *first = switch_stacks(3), *third = first + 2 * SWITCH_STACK;
    pthread_t t;
    assert(pthread_create(&t, NULL, look_up_middle_stack, first) == 0);
    /* Two ranges take turns, so each stack comes twice in a row: else a range would
     * get the same one each time. Every other four switches nobody says that they are
     * over, and the next one has to do without. */
    for (unsigned i = 0; !g_mix_over; i++) {
        char *lo = (i + 1u) & 2u ? third : first;
        pion_prof_stack_switch(lo, lo + SWITCH_STACK, NULL, NULL);
        if (i & 4u) pion_prof_stack_switched();
        if (g_mix_switches < MIX_SWITCHES) g_mix_switches++;
    }
    assert(pthread_join(t, NULL) == 0);
    return 0;
}

/* An allocation finds its callers on such a stack as well. */
static void *g_alloc_kept;

SPIN_LOOP_FN static void alloc_on_told_stack(void) {
    g_alloc_kept = pion_str_from_cstr("on a stack of the program here", 30);
    g_spin_sink += 9;
}

SPIN_LOOP_FN static void alloc_on_untold_stack(void) {
    g_alloc_kept = pion_str_from_cstr("on a stack that nobody told of", 30);
    g_spin_sink += 10;
}

static int run_sub_alloc_stacks(void) {
    g_stack_a = switch_stacks(1);
    void *first = pion_str_from_cstr("so that the next two find room", 30);
    pion_prof_reset();
    visit(&(Visit){.lo = g_stack_a, .body = alloc_on_told_stack, .tell = TOLD});
    pion_rc_dec(g_alloc_kept);
    visit(&(Visit){.lo = g_stack_a, .body = alloc_on_untold_stack, .tell = UNTOLD});
    pion_rc_dec(g_alloc_kept);
    pion_rc_dec(first);
    return 0;
}

/* Counts the events in the stacks of `kind` that go through these functions (NULL: any
 * code). WHOLE: they are all its frames. INNER: they are its innermost ones, and more
 * lie behind them. OUTER: they are its outermost ones. */
enum { WHOLE, INNER, OUTER };
#define COUNT_STACKS(path, p, kind, how, ...) \
    count_stacks(path, p, kind, how, (void (*const[])(void)){__VA_ARGS__}, \
                 (int)(sizeof((void (*const[])(void)){__VA_ARGS__}) / sizeof(void (*)(void))))

static uint64_t count_stacks(const char *path, const ParsedProf *p, const char *kind, int how,
                             void (*const *fns)(void), int n) {
    FILE *f = fopen(path, "rb");
    assert(f != NULL);
    char line[8192];
    uint64_t total = 0;
    while (fgets(line, sizeof(line), f)) {
        char of[32];
        unsigned long long count;
        int at = 0;
        if (sscanf(line, "STACK %31s %*u %llu %*u %n", of, &count, &at) != 2 || at == 0 || strcmp(of, kind) != 0) continue;
        uintptr_t frames[128];
        int depth = 0;
        for (char *c = line + at; depth < 128 && *c == '0'; c += (*c == ',')) frames[depth++] = (uintptr_t)strtoull(c, &c, 16);
        if (how == WHOLE ? depth != n : how == INNER ? depth <= n : depth < n) continue;
        const uintptr_t *from = how == OUTER ? frames + (depth - n) : frames;
        int same = 1;
        for (int i = 0; i < n && same; i++) {
            uintptr_t lo = p->anchor_addr + ((uintptr_t)fns[i] - (uintptr_t)pion_prof_anchor);
            same = fns[i] == NULL || from[i] - lo < SPIN_CODE_BYTES;
        }
        if (same) total += (uint64_t)count;
    }
    fclose(f);
    return total;
}

static int run_sub_modes_off(void) {
    struct itimerval it;
    assert(getitimer(ITIMER_PROF, &it) == 0);
    assert(it.it_value.tv_sec == 0 && it.it_value.tv_usec == 0);
    assert(it.it_interval.tv_sec == 0 && it.it_interval.tv_usec == 0);
    struct sigaction action;
    assert(sigaction(SIGPROF, NULL, &action) == 0);
    assert(action.sa_handler == SIG_DFL);

    void *s = pion_str_from_cstr("disabled", 8);
    pion_rc_dec(s);
    return 0;
}

/* ============================================================================
 * Hardware instruction / cycle counters follow the pause / resume / reset window
 * ============================================================================ */

#define HW_SMALL_ITERS 1000000ULL
#define HW_BIG_ITERS 20000000ULL

static void spin_lcg(uint64_t n) {
    /* volatile read-modify-write: at least one instruction per iteration */
    for (uint64_t k = 0; k < n; k++) {
        g_spin_sink = g_spin_sink * 6364136223846793005ULL + 1442695040888963407ULL;
    }
}

static int run_sub_hw_window(void) {
    spin_lcg(HW_BIG_ITERS); /* before reset: excluded */
    pion_prof_reset();
    pion_prof_pause();
    spin_lcg(HW_BIG_ITERS); /* paused: excluded */
    pion_prof_resume();
    spin_lcg(HW_SMALL_ITERS); /* the only counted work */
    pion_prof_pause();
    spin_lcg(HW_BIG_ITERS); /* paused again: excluded */
    pion_prof_flush();
    return 0;
}

static int run_sub_hw_two_windows(void) {
    pion_prof_reset();
    spin_lcg(HW_SMALL_ITERS);
    pion_prof_pause();
    spin_lcg(HW_BIG_ITERS); /* paused: excluded */
    pion_prof_resume();
    spin_lcg(HW_BIG_ITERS); /* still active at flush: counted */
    pion_prof_flush();
    return 0;
}

static int run_sub_retained_window(void) {
    void *before_reset = pion_str_from_cstr("before reset", 12);
    pion_prof_reset();
    void *retire_while_paused = pion_str_from_cstr("active", 6);
    void *live = pion_str_from_cstr("retained in the profile", 23);

    pion_prof_pause();
    pion_rc_dec(retire_while_paused);
    void *allocated_while_paused = pion_str_from_cstr("allocation excluded from the window", 35);
    pion_prof_resume();
    pion_rc_dec(allocated_while_paused);
    pion_rc_dec(before_reset);

    pion_prof_pause();
    pion_prof_flush();
    pion_rc_dec(live);
    return 0;
}

static void *alloc_for_remote_free(void *arg) {
    (void)arg;
    unsigned *p = pion_alloc_uninit(8, PION_TAG_STRUCT, NULL);
    *p = 42;
    pion_rc_freeze(p);
    return p;
}

static int run_sub_slab_trim(void) {
    unsigned *first = pion_alloc_uninit(8, PION_TAG_STRUCT, NULL);
    unsigned *live = pion_alloc_uninit(8, PION_TAG_STRUCT, NULL);
    *live = 42;
    uintptr_t first_addr = (uintptr_t)first;
    pion_rc_dec(first);
    pion_rt_trim();
    assert(*live == 42);
    void *recycled = pion_alloc_uninit(8, PION_TAG_STRUCT, NULL);
    assert((uintptr_t)recycled == first_addr);
    void *bumped = pion_alloc_uninit(8, PION_TAG_STRUCT, NULL);
    assert((uintptr_t)bumped == (uintptr_t)live + sizeof(PionHeader) + 8);
    pion_rc_dec(bumped);
    pion_rc_dec(recycled);
    pion_rc_dec(live);
    pion_rt_trim();
    pion_rt_trim();

    /* The worker's live slot keeps its partial page mapped after TLS cleanup.
     * The caller can reclaim the page once it receives the last remote free. */
    pion_enter_mt();
    pthread_t thread;
    void *remote;
    assert(pthread_create(&thread, NULL, alloc_for_remote_free, NULL) == 0);
    assert(pthread_join(thread, &remote) == 0);
    pion_rt_trim();
    assert(*(unsigned *)remote == 42);
    pion_rc_dec(remote);
    pion_rt_trim();
    return 0;
}

/* Large-VM blocks (> 256 KiB on Linux / macOS) count as reserved from mmap to
 * munmap: a freed block kept in the 4-slot reuse cache still counts, a reuse
 * does not count again, eviction and pion_rt_trim() take it off. */
/* The last one ends 32 bytes before a granule: its 64 bytes of prefix take one more. */
static const uint32_t g_lvm_payloads[5] = {300000u, 400000u, 500000u, 600000u,
                                           43u * 16384u - (uint32_t)sizeof(PionHeader) - 32u};

static uint64_t lvm_reserved_for(uint32_t payload) {
    uint64_t pg = 16384u;
#ifdef __linux__
    long os_pg = sysconf(_SC_PAGESIZE);
    if (os_pg > 16384 && (os_pg & (os_pg - 1)) == 0) pg = (uint64_t)os_pg;
#endif
    return ((uint64_t)sizeof(PionHeader) + payload + 64u + pg - 1u) & ~(pg - 1u);
}

/* Freed into the cache, then reused by a same-size allocation. */
static int run_sub_lvm_cached(void) {
    void *a = pion_alloc(g_lvm_payloads[0], PION_TAG_STRUCT, NULL);
    uintptr_t addr = (uintptr_t)a;
    pion_rc_dec(a);
    void *b = pion_alloc(g_lvm_payloads[0], PION_TAG_STRUCT, NULL);
    assert((uintptr_t)b == addr);
    pion_rc_dec(b);
    return 0;
}

/* Five live blocks freed in order: the first freed is evicted by the fifth. */
static int run_sub_lvm_evict(void) {
    void *blocks[5];
    for (int i = 0; i < 5; i++) blocks[i] = pion_alloc(g_lvm_payloads[i], PION_TAG_STRUCT, NULL);
    for (int i = 0; i < 5; i++) pion_rc_dec(blocks[i]);
    return 0;
}

/* Two cached blocks drained by pion_rt_trim(). */
static int run_sub_lvm_trim(void) {
    void *a = pion_alloc(g_lvm_payloads[0], PION_TAG_STRUCT, NULL);
    void *b = pion_alloc(g_lvm_payloads[1], PION_TAG_STRUCT, NULL);
    pion_rc_dec(a);
    pion_rc_dec(b);
    pion_rt_trim();
    return 0;
}

#if defined(__linux__) || defined(__APPLE__)
static void snap_in_dir(const char *dir, const char *name) {
    char pbuf[256];
    int n = snprintf(pbuf, sizeof(pbuf), "%s/%s", dir, name);
    assert(n > 0 && (size_t)n < sizeof(pbuf));
    assert(pion_prof_snapshot(pbuf) == 0);
}

/* Sparse pinned 32-page (2 MiB) slab cycle on top of a 3 MiB live LVM anchor
 * (so any double-sub underflow cannot clamp to 0):
 *   s0: anchor only
 *   s1: 32 full 1024-byte slab pages (63 slots/page = 2016 live objs)
 *   s2: 1 pinned slot/page + pion_rt_trim() -> madvise sub exact advised_bytes
 *   s3: refill exact 1984 slots -> unhide add back exact advised_bytes
 *   s4: free 1984 slots + pion_rt_trim() -> madvise again
 *   s5: free 32 pins without unhide + pion_rt_trim() -> munmap subtracts bytes - run_advised
 *   out: free anchor + pion_rt_trim() -> reserved_bytes == 0. */
static const uint32_t g_adv_anchor_payload = 3u * 1024u * 1024u;

static int run_sub_slab_advised_reserved(void) {
    const char *dir = getenv("PION_TEST_SNAP_DIR");
    assert(dir && dir[0]);
    const int n_pages = 32;
    const int cap = 63;
    const int total = n_pages * cap;
    const int refill_n = n_pages * (cap - 1);
    long os_pg = sysconf(_SC_PAGESIZE);
    uint64_t gran = os_pg > 4096 ? (uint64_t)os_pg : 4096u;
    uint64_t exp_adv = gran < 65536u ? (uint64_t)n_pages * (65536u - gran) : 0u;

    pion_rt_trim();
    void *anchor = pion_alloc(g_adv_anchor_payload, PION_TAG_STRUCT, NULL);
    int64_t st0[15] = {0};
    pion_rt_allocator_stats(st0, 15);
    assert(st0[1] == 65536 && st0[0] == 0 && st0[7] == 0);
    snap_in_dir(dir, "adv_s0");

    void **objs = (void **)malloc((size_t)total * sizeof(void *));
    void **pins = (void **)malloc((size_t)n_pages * sizeof(void *));
    uintptr_t *pages = (uintptr_t *)calloc((size_t)n_pages, sizeof(uintptr_t));
    uint32_t *pin_off = (uint32_t *)malloc((size_t)n_pages * sizeof(uint32_t));
    assert(objs && pins && pages && pin_off);
    int n_seen = 0;
    for (int i = 0; i < total; i++) {
        uint64_t *p = (uint64_t *)pion_alloc(960u, PION_TAG_STRUCT, NULL);
        p[0] = (uint64_t)(0x41d00000u + (uint32_t)i);
        objs[i] = p;
        uintptr_t pg = (uintptr_t)p & ~(uintptr_t)65535u;
        uint32_t off = (uint32_t)((uintptr_t)p - pg);
        int idx = -1;
        for (int k = 0; k < n_seen; k++) {
            if (pages[k] == pg) { idx = k; break; }
        }
        if (idx < 0) {
            assert(n_seen < n_pages);
            idx = n_seen++;
            pages[idx] = pg;
            pins[idx] = p;
            pin_off[idx] = off;
        } else if (off < pin_off[idx]) {
            pins[idx] = p;
            pin_off[idx] = off;
        }
    }
    assert(n_seen == n_pages);
    int64_t st1[15] = {0};
    pion_rt_allocator_stats(st1, 15);
    assert(st1[0] == n_pages && st1[7] == 0);
    snap_in_dir(dir, "adv_s1");

    int freed = 0;
    for (int i = 0; i < total; i++) {
        int is_pin = 0;
        for (int k = 0; k < n_pages; k++) {
            if (objs[i] == pins[k]) { is_pin = 1; break; }
        }
        if (!is_pin) {
            pion_rc_dec(objs[i]);
            objs[i] = NULL;
            freed++;
        }
    }
    assert(freed == refill_n);
    pion_rt_trim();
    int64_t st2[15] = {0};
    pion_rt_allocator_stats(st2, 15);
    assert(st2[0] == n_pages && (uint64_t)st2[7] == exp_adv);
    snap_in_dir(dir, "adv_s2");
    for (int k = 0; k < n_pages; k++) {
        uint64_t v = ((uint64_t *)pins[k])[0];
        assert(v >= 0x41d00000u && v < 0x41d00000u + (uint32_t)total);
    }

    void **refill = (void **)malloc((size_t)refill_n * sizeof(void *));
    assert(refill);
    for (int i = 0; i < refill_n; i++) {
        uint64_t *p = (uint64_t *)pion_alloc(960u, PION_TAG_STRUCT, NULL);
        p[0] = (uint64_t)(0x42e00000u + (uint32_t)i);
        refill[i] = p;
    }
    int64_t st3[15] = {0};
    pion_rt_allocator_stats(st3, 15);
    assert(st3[0] == n_pages && st3[7] == 0);
    snap_in_dir(dir, "adv_s3");
    for (int k = 0; k < n_pages; k++) {
        uint64_t v = ((uint64_t *)pins[k])[0];
        assert(v >= 0x41d00000u && v < 0x41d00000u + (uint32_t)total);
    }

    for (int i = 0; i < refill_n; i++) {
        assert(((uint64_t *)refill[i])[0] == (uint64_t)(0x42e00000u + (uint32_t)i));
        pion_rc_dec(refill[i]);
    }
    free(refill);
    pion_rt_trim();
    int64_t st4[15] = {0};
    pion_rt_allocator_stats(st4, 15);
    assert(st4[0] == n_pages && (uint64_t)st4[7] == exp_adv);
    snap_in_dir(dir, "adv_s4");

    /* Free all pinned slots without unhiding so Phase A/D must preserve advised_mask. */
    for (int k = 0; k < n_pages; k++) pion_rc_dec(pins[k]);
    free(objs);
    free(pins);
    free(pages);
    free(pin_off);
    pion_rt_trim();
    int64_t st5[15] = {0};
    pion_rt_allocator_stats(st5, 15);
    assert(st5[0] == 0 && st5[7] == 0);
    snap_in_dir(dir, "adv_s5");

    pion_rc_dec(anchor);
    pion_rt_trim();
    return 0;
}
#endif

/* CPU-only (PION_PROF_MODES=1) against CPU + alloc (3) and CPU + RC (5) on
 * the same work: pion_rt.c does not call the alloc / RC hooks of a mode that
 * is off (pion_prof_hook_entries counts every call it makes), large blocks
 * still carry their reserved bytes, and the active modes follow the report
 * (cleared by a flush, restored by the reset that opens the next one). */
static uint32_t active_modes(void) {
    return __atomic_load_n(&pion_prof_active_modes, __ATOMIC_ACQUIRE);
}

#if defined(__SANITIZE_ADDRESS__)
#define TEST_NO_SLAB 1 /* the runtime turns its slab off under ASan: every block is large */
#elif defined(__has_feature)
#if __has_feature(address_sanitizer)
#define TEST_NO_SLAB 1
#endif
#endif

#define CPU_GATE_ROUNDS 1000
#define CPU_GATE_ARRAYS 100

static int run_sub_cpu_gate(void) {
    uint32_t m = active_modes();
    assert(m == PION_PROF_CPU || m == (PION_PROF_CPU | PION_PROF_ALLOC) ||
           m == (PION_PROF_CPU | PION_PROF_RC));
    pion_prof_flush();
    assert(active_modes() == 0u);
    pion_prof_reset();
    assert(active_modes() == m);
    pion_prof_resume();
    pion_prof_pause();
    assert(active_modes() == m);
    pion_prof_resume();
    assert(active_modes() == m);
    uint64_t h0[4], h1[4], d[4];
    pion_prof_hook_entries(h0);
    for (int i = 0; i < CPU_GATE_ROUNDS; i++) {
        void *o = pion_prof_alloc_site(24u, PION_TAG_STRUCT, NULL, 7001ULL);
        void *u = pion_prof_alloc_uninit_site(24u, PION_TAG_STRUCT, NULL, 7004ULL);
        pion_prof_rc_inc_site(o, 7002ULL);
        pion_rc_inc(o);
        pion_prof_rc_dec_site(o, 7003ULL);
        pion_rc_dec(o);
        pion_rc_dec(o);
        pion_rc_dec(u);
    }
    for (int i = 0; i < CPU_GATE_ARRAYS; i++) {
        void *arr = pion_arr_new(0, 0); /* grows its buffer through the slab backing path */
        for (int64_t j = 0; j < 64; j++) pion_arr_push(arr, j);
        pion_rc_dec(arr);
    }
    pion_prof_hook_entries(h1);
    for (int i = 0; i < 4; i++) d[i] = h1[i] - h0[i];
    if (m == PION_PROF_CPU) {
        assert(d[0] == 0 && d[1] == 0 && d[2] == 0 && d[3] == 0);
    } else if (m & PION_PROF_ALLOC) {
#ifndef TEST_NO_SLAB
        assert(d[0] >= 2u * CPU_GATE_ROUNDS + CPU_GATE_ARRAYS && d[1] == d[0]);
#endif
        assert(d[2] > 0 && d[3] == 0);
    } else {
        assert(d[0] == 0 && d[1] == 0 && d[2] == 0);
        assert(d[3] >= 8u * CPU_GATE_ROUNDS + 2u * CPU_GATE_ARRAYS);
    }
    void *keep = pion_alloc(g_lvm_payloads[0], PION_TAG_STRUCT, NULL);
    void *gone = pion_alloc_uninit(g_lvm_payloads[1], PION_TAG_STRUCT, NULL);
    pion_rc_dec(gone);
    (void)keep;
    return 0;
}

/* A flush racing the retirement of a slab object A and then a large object B
 * (retained alloc mode): the main thread retires them as soon as the flushing
 * thread has turned the hooks off, which it does with the retained table
 * locked for its snapshot, so the report holds both (never {A} alone). */
static _Atomic int g_race_flushed = 0;

static void *flush_thread(void *arg) {
    (void)arg;
    pion_prof_flush();
    atomic_store_explicit(&g_race_flushed, 1, memory_order_release);
    return NULL;
}

static int run_sub_flush_race(void) {
    void *a = pion_alloc(24u, PION_TAG_STRUCT, NULL);
    void *b = pion_alloc(g_lvm_payloads[0], PION_TAG_BYTES, NULL);
    pthread_t t;
    assert(pthread_create(&t, NULL, flush_thread, NULL) == 0);
    while (active_modes() != 0u && !atomic_load_explicit(&g_race_flushed, memory_order_acquire)) {
    }
    pion_rc_dec(a);
    pion_rc_dec(b);
    assert(pthread_join(t, NULL) == 0);
    return 0;
}

/* A reset + resume while an earlier flush is still writing its report (modes
 * 3): the flush must not turn the new window's hooks off afterwards. The flush
 * stops right after releasing its control lock (pion_prof_flush_for_test)
 * while the main thread resets and resumes. */
#define FLUSH_RESET_OBJS 10

static _Atomic int g_sync_hit = 0;
static _Atomic int g_sync_go = 0;

static void flush_sync_cb(void) {
    atomic_store_explicit(&g_sync_hit, 1, memory_order_release);
    while (!atomic_load_explicit(&g_sync_go, memory_order_acquire)) {
    }
}

static void *flush_sync_thread(void *arg) {
    (void)arg;
    pion_prof_flush_for_test(flush_sync_cb);
    return NULL;
}

static int run_sub_flush_reset(void) {
    pthread_t t;
    assert(pthread_create(&t, NULL, flush_sync_thread, NULL) == 0);
    while (!atomic_load_explicit(&g_sync_hit, memory_order_acquire)) {
    }
    assert(active_modes() == 0u);
    pion_prof_reset();
    pion_prof_resume();
    atomic_store_explicit(&g_sync_go, 1, memory_order_release);
    assert(pthread_join(t, NULL) == 0);
    assert(active_modes() == (PION_PROF_CPU | PION_PROF_ALLOC));
    uint64_t h0[4], h1[4];
    pion_prof_hook_entries(h0);
    for (int i = 0; i < FLUSH_RESET_OBJS; i++) {
        void *o = pion_alloc(24u, PION_TAG_STRUCT, NULL);
        pion_rc_dec(o);
    }
    pion_prof_hook_entries(h1);
#ifndef TEST_NO_SLAB
    assert(h1[0] - h0[0] == FLUSH_RESET_OBJS && h1[1] - h0[1] == FLUSH_RESET_OBJS);
#endif
    return 0; /* the exit flush reports the new window */
}

/* ============================================================================
 * Sub-test 4: Window control (pause / resume / reset)
 * ============================================================================ */

static int run_sub_window(void) {
    for (int i = 0; i < 5; i++) {
        void *s = pion_str_from_cstr("before_reset", 12);
        pion_rc_dec(s);
    }
    pion_prof_reset();

    pion_prof_pause();
    for (int i = 0; i < 20; i++) {
        void *s = pion_str_from_cstr("paused_1", 8);
        pion_rc_dec(s);
    }

    pion_prof_resume();
    for (int i = 0; i < 3; i++) {
        void *s = pion_str_from_cstr("active_window", 13);
        pion_rc_dec(s);
    }

    pion_prof_pause();
    for (int i = 0; i < 15; i++) {
        void *s = pion_str_from_cstr("paused_2", 8);
        pion_rc_dec(s);
    }

    /* Windows far shorter than a kernel tick: the sampling timer keeps running
     * across pause/resume, so they still collect samples (re-arming it on every
     * resume left them with almost none). */
    count_ticks();
    while (!sampled_enough()) {
        pion_prof_resume();
        g_count_ticks = 1;
        /* volatile read-modify-write: no compiler can fold the recurrence */
        for (int k = 0; k < 120000; k++) {
            g_spin_sink = g_spin_sink * 6364136223846793005ULL + 1442695040888963407ULL;
        }
        g_count_ticks = 0;
        pion_prof_pause();
    }

    pion_prof_flush();
    return 0;
}

/* ============================================================================
 * Sub-test 5: Environment unsetenv isolation
 * ============================================================================ */

static int run_sub_env(void) {
    assert(getenv("PION_PROF_OUT") == NULL);
    assert(getenv("PION_PROF_SNAPSHOT_SEC") == NULL);
    assert(getenv("PION_PROF_MODES") == NULL);
    assert(getenv("PION_PROF_HZ") == NULL);
    assert(getenv("PION_PROF_SAMPLE_RATE") == NULL);
    assert(getenv("PION_PROF_RETAINED") == NULL);
    assert(getenv("PION_PROF_INHERIT") == NULL);
    assert(getenv("PION_PROF_MAX_STACKS") == NULL);
    return 0;
}

/* ============================================================================
 * Sub-test 6: pion_panic flushes before abort()
 * ============================================================================ */

static int run_sub_panic(void) {
    void *s1 = pion_str_from_cstr("before_panic_1", 14);
    void *s2 = pion_str_from_cstr("before_panic_2", 14);
    (void)s1;
    (void)s2;
    pion_panic("expected_test_panic", "test_prof.c", 1);
}

/* ============================================================================
 * Subprocess runner
 * ============================================================================ */

/* PION_PROF_MAX_STACKS for the next run_child (NULL: unset). */
static const char *g_child_max_stacks = NULL;

static int run_child(const char *self, const char *sub,
                     const char *out_path, const char *modes,
                     const char *hz, const char *sr, const char *ret,
                     int expect_signal) {
    pid_t pid = fork();
    assert(pid >= 0);
    if (pid == 0) {
        setenv("PION_PROF_OUT", out_path, 1);
        if (strcmp(sub, "--sub-periodic") == 0) setenv("PION_PROF_SNAPSHOT_SEC", "1", 1);
        else unsetenv("PION_PROF_SNAPSHOT_SEC");
        if (modes) setenv("PION_PROF_MODES", modes, 1);
        if (hz) setenv("PION_PROF_HZ", hz, 1);
        if (sr) setenv("PION_PROF_SAMPLE_RATE", sr, 1);
        if (ret) setenv("PION_PROF_RETAINED", ret, 1);
        if (g_child_max_stacks) setenv("PION_PROF_MAX_STACKS", g_child_max_stacks, 1);
        else unsetenv("PION_PROF_MAX_STACKS");
        if (strcmp(sub, "--sub-pid") == 0) setenv("PION_PROF_INHERIT", "1", 1);
        else unsetenv("PION_PROF_INHERIT");
        if (expect_signal) {
            /* Silence expected panic message on stderr */
            FILE *dn = freopen("/dev/null", "wb", stderr);
            (void)dn;
        }
        char *argv_child[3];
        argv_child[0] = (char *)self;
        argv_child[1] = (char *)sub;
        argv_child[2] = NULL;
        execv(self, argv_child);
        _exit(127);
    }
    int status = 0;
    assert(waitpid(pid, &status, 0) == pid);
    if (expect_signal) {
        assert(WIFSIGNALED(status) && WTERMSIG(status) == expect_signal);
        return 0;
    }
    if (!WIFEXITED(status) || WEXITSTATUS(status) != 0) {
        fprintf(stderr, "FAIL: child %s exited abnormally (status=0x%x)\n", sub, status);
        exit(1);
    }
    return 0;
}

static int run_sub_sites(void) {
    /* Before reset: should be cleared by pion_prof_reset() */
    void *pre = pion_prof_alloc_site(24u, PION_TAG_STRUCT, NULL, 9001ULL);
    pion_prof_rc_inc_site(pre, 9002ULL);
    pion_prof_rc_dec_site(pre, 9003ULL);
    pion_prof_rc_dec_site(pre, 9003ULL);
    pion_prof_reset();

    /* NULL early-return must not leak tls_prof_site_id to subsequent unattributed ops */
    pion_prof_rc_inc_site(NULL, 9999ULL);
    pion_prof_rc_dec_site(NULL, 9998ULL);
    void *unattr = pion_alloc(16u, PION_TAG_STRUCT, NULL);
    pion_rc_inc(unattr);
    pion_rc_dec(unattr);
    pion_rc_dec(unattr);

    /* Site-attributed alloc + recursive drop (child drop must NOT inherit parent site_id)
     * plus a 63-bit site_id (> UINT32_MAX) verifying full 64-bit round-trip. */
    const uint64_t wide_id = 0x123456789abcdefULL;
    TreeNode *child = (TreeNode *)pion_prof_alloc_uninit_site(
        (uint32_t)sizeof(TreeNode), PION_TAG_STRUCT, tree_node_drop, wide_id);
    child->next = NULL;
    child->id = 1;
    TreeNode *parent = (TreeNode *)pion_prof_alloc_site(
        (uint32_t)sizeof(TreeNode), PION_TAG_STRUCT, tree_node_drop, 1002ULL);
    parent->next = child;
    parent->id = 2;
    pion_prof_rc_inc_site(parent, 2001ULL);
    pion_prof_rc_inc_site(parent, 2001ULL);
    pion_prof_rc_dec_site(parent, 3001ULL);
    pion_prof_rc_dec_site(parent, 3001ULL);
    /* Final dec triggers tree_node_drop(parent) -> pion_rc_dec(child): site 3001 must count 3, not 4! */
    pion_prof_rc_dec_site(parent, 3001ULL);
    return 0;
}

static int run_sub_sites_overflow(void) {
    void *obj = pion_alloc(16u, PION_TAG_STRUCT, NULL);
    /* 20,000 distinct site IDs > 16,384 table slots: bounded 64-step probe must
     * finish quickly and record dropped_sites > 0 instead of hanging or silently losing data. */
    for (uint64_t i = 1; i <= 20000ULL; i++) {
        pion_prof_rc_inc_site(obj, 0x100000000ULL + i);
        pion_rc_dec(obj);
    }
    pion_rc_dec(obj);
    return 0;
}

/* Each snapshot child runs in a private directory with an absolute
 * PION_PROF_OUT, so the timer can start before main changes directory. */
static uint64_t check_live(const char *path, uint64_t allocated, uint64_t live) {
    ParsedProf p;
    parse_prof_file(path, &p);
    assert(p.saw_header && p.saw_meta1 && p.saw_meta2 && p.saw_anchor && p.saw_bin);
    assert(p.tag_alloc_cnt[PION_TAG_STRUCT] == allocated);
    assert(p.tag_free_cnt[PION_TAG_STRUCT] == allocated - live);
    assert(p.tag_inuse_cnt[PION_TAG_STRUCT] == live);
    assert(p.type_lines == 1 && p.type_live == live && p.stack_inuse_count == live);
    uint64_t bytes = p.tag_inuse_bytes[PION_TAG_STRUCT];
    assert((bytes > 0) == (live > 0));
    assert(p.type_bytes == bytes && p.stack_inuse_bytes == bytes);
    return bytes;
}

static int run_sub_snapshot(void) {
    char invalid[4300];
    memset(invalid, 'x', sizeof(invalid) - 1);
    invalid[sizeof(invalid) - 1] = '\0';
    assert(pion_prof_snapshot(invalid) == -1);
    void *a = pion_alloc(24u, PION_TAG_STRUCT, NULL);
    assert(pion_prof_snapshot("first") == 0);
    assert(pion_prof_snapshot(NULL) == 0);
    pion_rc_dec(a);
    void *b = pion_alloc(4096u, PION_TAG_STRUCT, NULL);
    assert(pion_prof_snapshot(NULL) == 0);
    pion_prof_pause();
    assert(pion_prof_snapshot("second") == 0);
    assert(active_modes() == PION_PROF_ALLOC);
    pion_prof_resume();
    uint64_t first = check_live("first", 1, 1);
    uint64_t second = check_live("second", 2, 1);
    assert(first < second);
    assert(check_live("out.snap.prev", 1, 1) == first);
    assert(check_live("out.snap", 2, 1) == second);
    assert(pion_prof_snapshot("") == 0);
    assert(check_live("out.snap.prev", 2, 1) == second);
    assert(pion_prof_snapshot("first") == 0 && access("first.prev", F_OK) != 0);
    pion_rc_dec(b);
    pion_rc_dec(pion_alloc(64u, PION_TAG_STRUCT, NULL));
    pion_prof_flush();
    assert(pion_prof_snapshot(NULL) == -1);
    check_live("out", 3, 0);
    return 0;
}

static int run_sub_periodic(void) {
    assert(getenv("PION_PROF_SNAPSHOT_SEC") == NULL);
    pion_prof_reset();
    void *a = pion_alloc(32u, PION_TAG_STRUCT, NULL);
    /* Wait for publication, not an assumed scheduler delay. The child's
     * alarm also bounds the join in the exit handler. */
    while (access("out.snap", F_OK) != 0) (void)poll(NULL, 0, 10);
    check_live("out.snap", 1, 1);
    pion_rc_dec(a);
    return 0;
}

enum { SNAP_THREADS = 4, SNAP_ITERS = 1024 };
static _Atomic int snap_ready;

static void *snapshot_worker(void *arg) {
    (void)arg;
    atomic_fetch_add(&snap_ready, 1);
    while (atomic_load(&snap_ready) < SNAP_THREADS) {}
    for (int i = 0; i < SNAP_ITERS; i++) {
        void *obj = pion_alloc(32u, PION_TAG_STRUCT, NULL);
        if (i % 128 == 0) assert(pion_prof_snapshot(NULL) == 0);
        pion_rc_dec(obj);
    }
    return NULL;
}

static int run_sub_snapshot_mt(void) {
    pion_enter_mt();
    pthread_t threads[SNAP_THREADS];
    for (size_t i = 0; i < sizeof(threads) / sizeof(threads[0]); i++)
        assert(pthread_create(&threads[i], NULL, snapshot_worker, NULL) == 0);
    for (size_t i = 0; i < sizeof(threads) / sizeof(threads[0]); i++)
        assert(pthread_join(threads[i], NULL) == 0);
    const char *files[] = {"out.snap", "out.snap.prev"};
    for (size_t i = 0; i < sizeof(files) / sizeof(files[0]); i++) {
        ParsedProf p;
        parse_prof_file(files[i], &p);
        assert(p.stack_inuse_count >= 1 && p.stack_inuse_count <= sizeof(threads) / sizeof(threads[0]));
        check_live(files[i], p.tag_alloc_cnt[PION_TAG_STRUCT], p.stack_inuse_count);
    }
    return 0;
}

/* ============================================================================
 * PION_PROF_RETAINED=sampled (run with PION_PROF_SAMPLE_RATE=8)
 * ============================================================================ */

enum { SAMPLED_RATE = 8, SAMPLED_OBJS = 800, SAMPLED_KEPT = 160 };

/* Counters exact, live table holds only sampled objects with a real stack. */
static void check_sampled(const char *path, uint64_t allocated, uint64_t live) {
    ParsedProf p;
    parse_prof_file(path, &p);
    assert(p.saw_header && p.saw_meta1 && p.saw_meta2);
    assert(p.retained_meta == 1 && p.retained_truncated == 0);
    assert(p.tag_alloc_cnt[PION_TAG_STRUCT] == allocated);
    assert(p.tag_free_cnt[PION_TAG_STRUCT] == allocated - live);
    assert(p.tag_alloc_bytes[PION_TAG_STRUCT] - p.tag_free_bytes[PION_TAG_STRUCT] ==
           p.tag_inuse_bytes[PION_TAG_STRUCT]);
    assert(p.tag_inuse_cnt[PION_TAG_STRUCT] == live);
    assert(p.type_lines == 1 && p.type_live == live);
    assert(p.stack_inuse_unsampled == 0);
    /* The kept objects are one run of consecutive allocations, a multiple
     * of the rate long: exactly 1 in SAMPLED_RATE of them was sampled. */
    assert(p.stack_inuse_count == live / SAMPLED_RATE);
    assert(p.stack_inuse_bytes * SAMPLED_RATE == p.tag_inuse_bytes[PION_TAG_STRUCT]);
}

static int run_sub_sampled(void) {
    /* Sampled objects allocated before a reset leave the live table with it. */
    void *pre[4];
    for (int i = 0; i < 4; i++) pre[i] = pion_alloc(24u, PION_TAG_STRUCT, NULL);
    pion_prof_reset();
    void *kept[SAMPLED_KEPT];
    for (int i = 0; i < SAMPLED_OBJS; i++) {
        void *obj = pion_alloc(24u, PION_TAG_STRUCT, NULL);
        if (i < SAMPLED_KEPT) kept[i] = obj;
        else pion_rc_dec(obj);
    }
    assert(pion_prof_snapshot("live") == 0);
    check_sampled("live", SAMPLED_OBJS, SAMPLED_KEPT);
    /* A pause stops counting, so allocate nothing while paused here. */
    pion_prof_pause();
    assert(pion_prof_snapshot("paused") == 0);
    pion_prof_resume();
    check_sampled("paused", SAMPLED_OBJS, SAMPLED_KEPT);
    for (int i = 0; i < SAMPLED_KEPT; i++) pion_rc_dec(kept[i]);
    assert(pion_prof_snapshot(NULL) == 0);
    check_sampled("out.snap", SAMPLED_OBJS, 0);
    pion_prof_flush();
    for (int i = 0; i < 4; i++) pion_rc_dec(pre[i]);
    return 0;
}

/* Concurrent alloc / free / snapshot in sampled mode: every snapshot sees
 * at most the live objects, only with sampled stacks. */
static void check_sampled_mt(const char *path) {
    ParsedProf p;
    parse_prof_file(path, &p);
    assert(p.retained_meta == 1 && p.retained_truncated == 0);
    assert(p.stack_inuse_unsampled == 0);
    assert(p.tag_inuse_cnt[PION_TAG_STRUCT] <= SNAP_THREADS);
    assert(p.stack_inuse_count <= p.tag_inuse_cnt[PION_TAG_STRUCT]);
    assert(p.tag_alloc_cnt[PION_TAG_STRUCT] - p.tag_free_cnt[PION_TAG_STRUCT] ==
           p.tag_inuse_cnt[PION_TAG_STRUCT]);
}

static int run_sub_sampled_mt(void) {
    pion_enter_mt();
    pthread_t threads[SNAP_THREADS];
    for (size_t i = 0; i < sizeof(threads) / sizeof(threads[0]); i++)
        assert(pthread_create(&threads[i], NULL, snapshot_worker, NULL) == 0);
    for (size_t i = 0; i < sizeof(threads) / sizeof(threads[0]); i++)
        assert(pthread_join(threads[i], NULL) == 0);
    check_sampled_mt("out.snap");
    check_sampled_mt("out.snap.prev");
    return 0;
}

static void test_sampled(const char *self, const char *sub, uint64_t allocated) {
    char dir[] = "/tmp/pion_sampled_XXXXXX";
    assert(mkdtemp(dir));
    char path[128];
    snprintf(path, sizeof(path), "%s/out", dir);
    setenv("PION_TEST_SNAP_DIR", dir, 1);
    run_child(self, sub, path, "2", "997", "8", "sampled", 0);
    unsetenv("PION_TEST_SNAP_DIR");
    ParsedProf p;
    parse_prof_file(path, &p);
    assert(p.retained_meta == 1 && p.retained_truncated == 0);
    assert(p.tag_alloc_cnt[PION_TAG_STRUCT] == allocated);
    assert(p.tag_free_cnt[PION_TAG_STRUCT] == allocated && p.tag_inuse_cnt[PION_TAG_STRUCT] == 0);
    assert(p.tag_alloc_bytes[PION_TAG_STRUCT] == p.tag_free_bytes[PION_TAG_STRUCT]);
    assert(p.stack_inuse_lines == 0);
    const char *files[] = {"out", "out.snap", "out.snap.prev", "live", "paused"};
    for (size_t i = 0; i < sizeof(files) / sizeof(files[0]); i++) {
        snprintf(path, sizeof(path), "%s/%s", dir, files[i]);
        unlink(path);
    }
    assert(rmdir(dir) == 0);
}

/* ============================================================================
 * Recursion folding and PION_PROF_MAX_STACKS
 * ============================================================================ */

uint16_t pion_prof_fold_cycles_for_test(uintptr_t *frames, uint16_t depth);

static void expect_fold(const uintptr_t *in, uint16_t n, const uintptr_t *want, uint16_t wn) {
    uintptr_t buf[128];
    assert(n <= 128);
    memcpy(buf, in, (size_t)n * sizeof(uintptr_t));
    uint16_t got = pion_prof_fold_cycles_for_test(buf, n);
    if (got != wn || memcmp(buf, want, (size_t)wn * sizeof(uintptr_t)) != 0) {
        fprintf(stderr, "FAIL: fold of %u frames gave %u frames, want %u\n", n, got, wn);
        exit(1);
    }
}

static void test_fold_cycles(void) {
    enum { A = 0xa0, B = 0xb0, C = 0xc0, D = 0xd0, E = 0xe0, X = 0x10, Y = 0x20, Z = 0x30 };
    const uintptr_t none[1] = {0};
    expect_fold(none, 0, none, 0);
    const uintptr_t one[] = {A};
    expect_fold(one, 1, one, 1);
    const uintptr_t p1[] = {A, A, A}, p1w[] = {A};
    expect_fold(p1, 3, p1w, 1);
    const uintptr_t p2[] = {A, B, A, B, A, B}, p2w[] = {A, B};
    expect_fold(p2, 6, p2w, 2);
    const uintptr_t p3[] = {A, B, C, A, B, C}, p3w[] = {A, B, C};
    expect_fold(p3, 6, p3w, 3);
    const uintptr_t p4[] = {A, B, C, D, A, B, C, D}, p4w[] = {A, B, C, D};
    expect_fold(p4, 8, p4w, 4);
    /* Period 5 is not folded, nor a repeat that is not back to back. */
    const uintptr_t p5[] = {X, A, B, C, D, E, A, B, C, D, E};
    expect_fold(p5, 11, p5, 11);
    const uintptr_t gap[] = {A, B, C, A, B};
    expect_fold(gap, 5, gap, 5);
    const uintptr_t alt[] = {A, B, A, C, A, B, A};
    expect_fold(alt, 7, alt, 7);
    /* Repeats inside other frames; the first copy keeps its place. */
    const uintptr_t mid[] = {X, A, B, A, B, Y, Y, Z}, midw[] = {X, A, B, Y, Z};
    expect_fold(mid, 8, midw, 5);
    const uintptr_t tail[] = {X, A, B, C, A, B, C, A, B}, tailw[] = {X, A, B, C, A, B};
    expect_fold(tail, 9, tailw, 6);
    /* Folding to a fixed point: [A,B,B,A,B,B] -> [A,B,A,B] -> [A,B]. */
    const uintptr_t nest[] = {A, B, B, A, B, B}, nestw[] = {A, B};
    expect_fold(nest, 6, nestw, 2);
    uintptr_t deep[128];
    for (int i = 0; i < 128; i++) deep[i] = (i & 1) ? B : A;
    const uintptr_t deepw[] = {A, B};
    expect_fold(deep, 128, deepw, 2);
    deep[0] = X;
    deep[127] = Y;
    const uintptr_t deepw2[] = {X, B, A, Y};
    expect_fold(deep, 128, deepw2, 4);
}

/* Mutual recursion that allocates at every depth: one stack per depth
 * without folding, a handful with it. */
enum { REC_MAX_DEPTH = 200 };
static volatile uint64_t g_rec_sink = 0;
static void rec_b(int d);

#if defined(__GNUC__) || defined(__clang__)
__attribute__((noinline))
#endif
static void rec_a(int d) {
    if (d == 0) {
        pion_rc_dec(pion_alloc(24u, PION_TAG_STRUCT, NULL));
    } else {
        rec_b(d);
    }
    g_rec_sink += 1;
}

#if defined(__GNUC__) || defined(__clang__)
__attribute__((noinline))
#endif
static void rec_b(int d) {
    rec_a(d - 1);
    g_rec_sink += 2;
}

static int run_sub_recursion(void) {
    for (int d = 0; d < REC_MAX_DEPTH; d++) rec_a(d);
    return 0;
}

/* CHAIN_FNS distinct functions, each with one call site to the next:
 * CHAIN_FNS * (CHAIN_FNS - 1) * (CHAIN_FNS - 2) distinct three-deep paths,
 * none with a repeated frame, so folding keeps them apart. */
enum { CHAIN_FNS = 16, CHAIN_DEPTH = 3, CHAIN_PATHS = 16 * 15 * 14 };
typedef void (*chain_fn)(const uint8_t *path, int depth);
static const chain_fn g_chain[CHAIN_FNS];
static volatile uint64_t g_chain_sink = 0;

#if defined(__GNUC__) || defined(__clang__)
#define CHAIN_NOINLINE __attribute__((noinline))
#else
#define CHAIN_NOINLINE
#endif
#define CHAIN_FN(i)                                                     \
    static CHAIN_NOINLINE void chain_##i(const uint8_t *path, int depth) { \
        if (depth == 0) {                                               \
            pion_rc_dec(pion_alloc(24u, PION_TAG_STRUCT, NULL));         \
        } else {                                                        \
            g_chain[path[0]](path + 1, depth - 1);                      \
        }                                                               \
        g_chain_sink += (uint64_t)(i) + 1u;                             \
    }
CHAIN_FN(0) CHAIN_FN(1) CHAIN_FN(2) CHAIN_FN(3) CHAIN_FN(4) CHAIN_FN(5)
CHAIN_FN(6) CHAIN_FN(7) CHAIN_FN(8) CHAIN_FN(9) CHAIN_FN(10) CHAIN_FN(11)
CHAIN_FN(12) CHAIN_FN(13) CHAIN_FN(14) CHAIN_FN(15)
static const chain_fn g_chain[CHAIN_FNS] = {
    chain_0, chain_1, chain_2, chain_3, chain_4, chain_5, chain_6, chain_7,
    chain_8, chain_9, chain_10, chain_11, chain_12, chain_13, chain_14, chain_15,
};

static int run_sub_chain(void) {
    uint64_t paths = 0;
    for (uint8_t a = 0; a < CHAIN_FNS; a++) {
        for (uint8_t b = 0; b < CHAIN_FNS; b++) {
            for (uint8_t c = 0; c < CHAIN_FNS; c++) {
                if (a == b || b == c || a == c) continue;
                const uint8_t path[CHAIN_DEPTH - 1] = {b, c};
                g_chain[a](path, CHAIN_DEPTH - 1);
                paths++;
            }
        }
    }
    assert(paths == CHAIN_PATHS);
    return 0;
}

static ParsedProf run_chain(const char *self, const char *max_stacks) {
    char path[256];
    ParsedProf p;
    snprintf(path, sizeof(path), "/tmp/pion_prof_chain_%ld.raw", (long)getpid());
    unlink(path);
    g_child_max_stacks = max_stacks;
    /* 2^64 + 100 Hz: out of range, and not 100. */
    run_child(self, "--sub-chain", path, "2", "18446744073709551716", "1", "0", 0);
    g_child_max_stacks = NULL;
    parse_prof_file(path, &p);
    unlink(path);
    assert(p.hz == 997);
    assert(p.tag_alloc_cnt[PION_TAG_STRUCT] == CHAIN_PATHS);
    assert(p.tag_free_cnt[PION_TAG_STRUCT] == CHAIN_PATHS);
    return p;
}

static void test_snapshot(const char *self, const char *sub, uint64_t allocated) {
    char dir[] = "/tmp/pion_snap_XXXXXX";
    assert(mkdtemp(dir));
    char path[128];
    snprintf(path, sizeof(path), "%s/out", dir);
    setenv("PION_TEST_SNAP_DIR", dir, 1);
    run_child(self, sub, path, "2", "997", "1", "1", 0);
    unsetenv("PION_TEST_SNAP_DIR");
    check_live(path, allocated, 0);
    const char *files[] = {"out", "out.snap", "out.snap.prev", "first", "second"};
    for (size_t i = 0; i < sizeof(files) / sizeof(files[0]); i++) {
        snprintf(path, sizeof(path), "%s/%s", dir, files[i]);
        unlink(path);
    }
    assert(rmdir(dir) == 0);
}

static int run_sub_pid(void) {
    assert(strcmp(getenv("PION_PROF_INHERIT"), "1") == 0);
    assert(strcmp(getenv("PION_PROF_OUT"), "out-%p-%p-%%p-%x-%") == 0);
    pid_t child = fork();
    assert(child >= 0);
    assert(pion_prof_snapshot(NULL) == 0);
    pion_prof_flush();
    if (!child) _exit(0);
    int status;
    assert(waitpid(child, &status, 0) == child);
    assert(WIFEXITED(status) && WEXITSTATUS(status) == 0);
    pid_t ids[] = {getpid(), child};
    const char *suffixes[] = {"", ".snap"};
    for (size_t i = 0; i < sizeof(ids) / sizeof(ids[0]); i++) {
        for (size_t j = 0; j < sizeof(suffixes) / sizeof(suffixes[0]); j++) {
            char path[128];
            snprintf(path, sizeof(path), "out-%ld-%ld-%%p-%%x-%%%s",
                     (long)ids[i], (long)ids[i], suffixes[j]);
            ParsedProf p;
            parse_prof_file(path, &p);
            assert(p.saw_header && p.saw_meta1);
            assert(unlink(path) == 0);
        }
    }
    return 0;
}

static void test_out_paths(const char *self) {
    char dir[] = "/tmp/pion_pid_XXXXXX";
    assert(mkdtemp(dir));
    setenv("PION_TEST_SNAP_DIR", dir, 1);
    run_child(self, "--sub-pid", "out-%p-%p-%%p-%x-%", "2", NULL, NULL, NULL, 0);
    /* A truncated prefix could name a real file in the test directory. */
    char path[4100];
    for (size_t i = 0; i < 4092; i += 2) {
        path[i] = '.';
        path[i + 1] = '/';
    }
    memcpy(path + 4092, "raw-%p", sizeof("raw-%p"));
    run_child(self, "--sub-long-path", path, "2", NULL, NULL, NULL, 0);
    unsetenv("PION_TEST_SNAP_DIR");
    assert(rmdir(dir) == 0);
}

static int run_sub_budget_only(void) {
    assert(getenv("PION_PROF_OUT") == NULL);
    int64_t b0[8];
    int64_t b1[8];
    const int64_t sentinel = (int64_t)0x55AA33CC11EE7799LL;
    for (int i = 0; i < 8; i++) b0[i] = sentinel;
    assert(pion_rt_budget_counters(NULL, 8) == 1);
    assert(pion_rt_budget_counters(b0, 0) == 1);
    assert(pion_rt_budget_counters(b0, 3) == 1);
    for (int i = 0; i < 3; i++) assert(b0[i] != sentinel);
    for (int i = 3; i < 8; i++) assert(b0[i] == sentinel);
    assert(pion_rt_budget_counters(b0, 8) == 1);
    assert(b0[7] == (PION_PROF_ALLOC | PION_PROF_RC));

    void *obj = pion_alloc(24u, PION_TAG_STRUCT, NULL);
    assert(obj != NULL);
    pion_rc_inc(obj);
    pion_rc_dec(obj);
    pion_rc_dec(obj);

    assert(pion_rt_budget_counters(b1, 8) == 1);
    assert(b1[7] == (PION_PROF_ALLOC | PION_PROF_RC));
    assert(b1[0] - b0[0] == 1);
    assert(b1[1] - b0[1] >= 24);
    assert(b1[4] - b0[4] == 1);
    assert(b1[5] - b0[5] == 2);
    assert(b1[6] - b0[6] == 1);
    /* Flushing without PION_PROF_OUT must be a safe no-op. */
    pion_prof_flush();
    return 0;
}

static int run_sub_budget_off(void) {
    assert(getenv("PION_PROF_OUT") == NULL);
    assert(getenv("PION_PROF_MODES") == NULL);
    int64_t b[8];
    for (int i = 0; i < 8; i++) b[i] = -1;
    assert(pion_rt_budget_counters(b, 8) == 0);
    for (int i = 0; i < 8; i++) assert(b[i] == 0);
    return 0;
}

static void run_child_no_out(const char *self, const char *sub, const char *modes) {
    pid_t pid = fork();
    assert(pid >= 0);
    if (pid == 0) {
        unsetenv("PION_PROF_OUT");
        if (modes) setenv("PION_PROF_MODES", modes, 1);
        else unsetenv("PION_PROF_MODES");
        unsetenv("PION_PROF_SNAPSHOT_SEC");
        unsetenv("PION_PROF_INHERIT");
        char *argv_child[3];
        argv_child[0] = (char *)self;
        argv_child[1] = (char *)sub;
        argv_child[2] = NULL;
        execv(self, argv_child);
        _exit(127);
    }
    int status = 0;
    assert(waitpid(pid, &status, 0) == pid);
    if (!WIFEXITED(status) || WEXITSTATUS(status) != 0) {
        fprintf(stderr, "FAIL: child %s exited abnormally (status=0x%x)\n", sub, status);
        exit(1);
    }
}

int main(int argc, char **argv) {
    pion_prof_init(); /* as the main of a Pion program does */
    if (argc == 2) {
        if (getenv("PION_TEST_SNAP_DIR")) {
            alarm(15);
            assert(chdir(getenv("PION_TEST_SNAP_DIR")) == 0);
            if (strcmp(argv[1], "--sub-pid") == 0) return run_sub_pid();
            if (strcmp(argv[1], "--sub-long-path") == 0) {
                assert(active_modes() == 0);
                assert(pion_prof_snapshot(NULL) == -1);
                return 0;
            }
            if (strcmp(argv[1], "--sub-snapshot") == 0) return run_sub_snapshot();
            if (strcmp(argv[1], "--sub-periodic") == 0) return run_sub_periodic();
            if (strcmp(argv[1], "--sub-snapshot-mt") == 0) return run_sub_snapshot_mt();
            if (strcmp(argv[1], "--sub-sampled") == 0) return run_sub_sampled();
            if (strcmp(argv[1], "--sub-sampled-mt") == 0) return run_sub_sampled_mt();
        }
        if (strcmp(argv[1], "--sub-conservation") == 0) return run_sub_conservation();
        if (strcmp(argv[1], "--sub-retained") == 0) return run_sub_retained();
        if (strcmp(argv[1], "--sub-cpu") == 0) return run_sub_cpu();
        if (strcmp(argv[1], "--sub-foreign-cpu") == 0) return run_sub_foreign_cpu();
        if (strcmp(argv[1], "--sub-fault-share") == 0) return run_sub_fault_share();
        if (strcmp(argv[1], "--sub-fork-pause") == 0) return run_sub_fork_pause();
#if defined(__APPLE__)
        if (strcmp(argv[1], "--sub-deep") == 0) return run_sub_deep();
        if (strcmp(argv[1], "--sub-turns") == 0) return run_sub_turns();
        if (strcmp(argv[1], "--sub-beat") == 0) return run_sub_beat();
        if (strcmp(argv[1], "--sub-brief") == 0) return run_sub_brief();
        if (strcmp(argv[1], "--sub-asked") == 0) return run_sub_asked();
        if (strcmp(argv[1], "--sub-told") == 0) return run_sub_told();
        if (strcmp(argv[1], "--sub-short-windows") == 0) return run_sub_short_windows();
#endif
        if (strcmp(argv[1], "--sub-stacks") == 0) return run_sub_stacks();
        if (strcmp(argv[1], "--sub-lost-stacks") == 0) return run_sub_lost_stacks();
        if (strcmp(argv[1], "--sub-mixed-stacks") == 0) return run_sub_mixed_stacks();
        if (strcmp(argv[1], "--sub-alloc-stacks") == 0) return run_sub_alloc_stacks();
        if (strcmp(argv[1], "--sub-modes-off") == 0) return run_sub_modes_off();
        if (strcmp(argv[1], "--sub-retained-window") == 0) return run_sub_retained_window();
        if (strcmp(argv[1], "--sub-slab-trim") == 0) return run_sub_slab_trim();
        if (strcmp(argv[1], "--sub-window") == 0) return run_sub_window();
        if (strcmp(argv[1], "--sub-lvm-cached") == 0) return run_sub_lvm_cached();
        if (strcmp(argv[1], "--sub-lvm-evict") == 0) return run_sub_lvm_evict();
        if (strcmp(argv[1], "--sub-lvm-trim") == 0) return run_sub_lvm_trim();
#if defined(__linux__) || defined(__APPLE__)
        if (strcmp(argv[1], "--sub-slab-advised") == 0) return run_sub_slab_advised_reserved();
#endif
        if (strcmp(argv[1], "--sub-env") == 0) return run_sub_env();
        if (strcmp(argv[1], "--sub-panic") == 0) return run_sub_panic();
        if (strcmp(argv[1], "--sub-sites") == 0) return run_sub_sites();
        if (strcmp(argv[1], "--sub-sites-overflow") == 0) return run_sub_sites_overflow();
        if (strcmp(argv[1], "--sub-hw-window") == 0) return run_sub_hw_window();
        if (strcmp(argv[1], "--sub-hw-two-windows") == 0) return run_sub_hw_two_windows();
        if (strcmp(argv[1], "--sub-cpu-gate") == 0) return run_sub_cpu_gate();
        if (strcmp(argv[1], "--sub-flush-race") == 0) return run_sub_flush_race();
        if (strcmp(argv[1], "--sub-flush-reset") == 0) return run_sub_flush_reset();
        if (strcmp(argv[1], "--sub-recursion") == 0) return run_sub_recursion();
        if (strcmp(argv[1], "--sub-chain") == 0) return run_sub_chain();
        if (strcmp(argv[1], "--sub-budget-only") == 0) return run_sub_budget_only();
        if (strcmp(argv[1], "--sub-budget-off") == 0) return run_sub_budget_off();
        return 2;
    }

    char path[256];
    ParsedProf p;

    test_out_paths(argv[0]);

    /* 1. Exact conservation test */
    snprintf(path, sizeof(path), "/tmp/pion_prof_t1_%ld.raw", (long)getpid());
    unlink(path);
    run_child(argv[0], "--sub-conservation", path, "7", "997", "1", "1", 0);
    parse_prof_file(path, &p);
    assert(p.saw_header && p.saw_meta1 && p.saw_meta2 && p.saw_anchor && p.saw_bin);
    assert(p.backing_alloc_count > 0);
    assert(p.backing_alloc_bytes == p.backing_free_bytes);
    assert(p.backing_inuse_bytes == 0);
    assert(p.peak_reserved_bytes > 0);
    assert(p.tag_seen[PION_TAG_STRING]);
    assert(p.tag_seen[PION_TAG_ARRAY]);
    assert(p.tag_seen[PION_TAG_STRUCT]);
    assert(p.tag_seen[PION_TAG_MAP]);
    assert(p.tag_seen[PION_TAG_STRBUF]);
    assert(p.tag_seen[PION_TAG_SCOPE]);
    assert(p.tag_seen[PION_TAG_BYTES]);
    assert(p.tag_rc_immortal[PION_TAG_STRING] >= 3);
    assert(p.tag_rc_atomic_inc[PION_TAG_STRING] > 0);
    assert(p.tag_rc_atomic_dec[PION_TAG_STRING] > 0);
    for (int t = 0; t < 32; t++) {
        if (!p.tag_seen[t]) continue;
        assert(p.tag_alloc_cnt[t] == p.tag_free_cnt[t]);
        assert(p.tag_alloc_bytes[t] == p.tag_free_bytes[t]);
        assert(p.tag_inuse_cnt[t] == 0);
        assert(p.tag_inuse_bytes[t] == 0);
    }
    assert(p.type_lines > 0 && p.type_mismatch == 0);
    assert(p.saw_custom_drop_type == 1);
    /* No compiler site ids here: every alloc / RC stack is runtime-internal. */
    assert(p.stack_alloc_lines == 0 && p.stack_rc_lines == 0);
    assert(p.stack_alloc_rt_lines > 0 && p.stack_rc_rt_lines > 0 && p.stack_backing_lines > 0);
    assert(p.stack_inuse_lines == 0);
    unlink(path);
    printf("[1/10] exact conservation (split, arr_drop, read_file, tree d>64, realloc, map, MT, bytes): PASS\n");

    /* 2. Retained live-object test */
    snprintf(path, sizeof(path), "/tmp/pion_prof_t2_%ld.raw", (long)getpid());
    unlink(path);
    run_child(argv[0], "--sub-retained", path, "2", "997", "1", "1", 0);
    parse_prof_file(path, &p);
    assert(p.saw_header && p.saw_anchor);
    assert(p.tag_alloc_cnt[PION_TAG_STRING] == 10);
    assert(p.tag_free_cnt[PION_TAG_STRING] == 7);
    assert(p.tag_inuse_cnt[PION_TAG_STRING] == 3);
    assert(p.tag_inuse_bytes[PION_TAG_STRING] > 0);
    assert(p.stack_inuse_count == 3);
    assert(p.stack_inuse_bytes == p.tag_inuse_bytes[PION_TAG_STRING]);
    unlink(path);
    printf("[2/10] retained live-object tracking (inuse_count=3 exact): PASS\n");

    /* 3. CPU SIGPROF stress inside qsort/memcpy */
    snprintf(path, sizeof(path), "/tmp/pion_prof_t3_%ld.raw", (long)getpid());
    unlink(path);
    run_child(argv[0], "--sub-cpu", path, "1", "1000", "1", "0", 0);
    parse_prof_file(path, &p);
    assert(p.saw_header && p.saw_anchor);
    assert(p.cpu_pc_lines >= 1 && p.cpu_samples >= 1);
    /* Frame-pointer call stacks: every sample is in exactly one CPU stack whose
     * leaf is its PC (CPU_PC lines precede STACK lines), and the sampled loop
     * (run_sub_cpu, called from main) yields stacks deeper than the leaf. Not all
     * are complete: the C library may use the frame pointer for something else. */
    assert(p.cpu_stack_known);
    if (p.dropped_cpu == 0) assert(p.stack_cpu_samples == p.cpu_samples);
    assert(p.stack_cpu_lines >= 1);
    if (p.cpu_pc_lines <= 4096) assert(p.stack_cpu_leaf_unknown == 0);
    /* deep_spin(150): stacks keep their innermost 128 frames; deeper samples
     * are counted, not dropped. */
    assert(p.stack_cpu_max_depth == 128);
    assert(p.truncated_cpu >= 1);
    unlink(path);
    printf("[3/10] CPU SIGPROF stress in qsort/memcpy (samples=%" PRIu64 ", pcs=%" PRIu64
           ", stacks=%" PRIu64 ", max_depth=%" PRIu64 "): PASS\n",
           p.cpu_samples, p.cpu_pc_lines, p.stack_cpu_lines, p.stack_cpu_max_depth);

    /* 4. Window control (pause/resume/reset) */
    snprintf(path, sizeof(path), "/tmp/pion_prof_t4_%ld.raw", (long)getpid());
    unlink(path);
    run_child(argv[0], "--sub-window", path, "7", "997", "1", "0", 0);
    parse_prof_file(path, &p);
    assert(p.saw_header);
    assert(p.tag_alloc_cnt[PION_TAG_STRING] == 3);
    assert(p.tag_free_cnt[PION_TAG_STRING] == 3);
    assert(p.tag_inuse_cnt[PION_TAG_STRING] == 0);
    assert(p.cpu_samples >= WANTED_SAMPLES);
    unlink(path);
    printf("[4/10] pause/resume/reset window isolation (exact count=3, short-window samples=%" PRIu64 "): PASS\n",
           p.cpu_samples);

    /* 5. Environment unsetenv isolation */
    snprintf(path, sizeof(path), "/tmp/pion_prof_t5_%ld.raw", (long)getpid());
    unlink(path);
    g_child_max_stacks = "4096";
    run_child(argv[0], "--sub-env", path, "3", "997", "1", "0", 0);
    g_child_max_stacks = NULL;
    parse_prof_file(path, &p);
    assert(p.saw_header && p.saw_anchor);
    unlink(path);
    printf("[5/10] child env unsetenv isolation: PASS\n");

    /* 6. pion_panic flush before abort() */
    snprintf(path, sizeof(path), "/tmp/pion_prof_t6_%ld.raw", (long)getpid());
    unlink(path);
    run_child(argv[0], "--sub-panic", path, "2", "997", "1", "0", SIGABRT);
    parse_prof_file(path, &p);
    assert(p.saw_header && p.saw_anchor);
    assert(p.tag_alloc_cnt[PION_TAG_STRING] == 2);
    assert(p.tag_inuse_cnt[PION_TAG_STRING] == 2);
    unlink(path);
    printf("[6/10] pion_panic pre-abort flush: PASS\n");

    snprintf(path, sizeof(path), "/tmp/pion_prof_t7_%ld.raw", (long)getpid());
    unlink(path);
    run_child(argv[0], "--sub-foreign-cpu", path, "1", "4000", "1", "0", 0);
    parse_prof_file(path, &p);
    assert(p.cpu_stack_known && p.dropped_cpu == 0);
    printf("[7/10] 4 kHz CPU samples of short-lived foreign threads (%" PRIu64
           " single-frame samples, %" PRIu64 " us of CPU time)", p.stack_cpu_leaf_only_samples, p.cpu_us);
    fflush(stdout);
    assert(p.stack_cpu_samples == p.cpu_samples);
#if defined(__APPLE__)
    /* The registered main thread is sampled too, and looks come late when other
     * programs keep the cores busy: far below the 2048 of an idle machine. */
    assert(p.stack_cpu_leaf_only_samples >= FOREIGN_LANES * FOREIGN_ROUNDS / 8);
    assert(p.incomplete_cpu >= p.stack_cpu_leaf_only_samples);
#else
    assert(p.cpu_samples >= FOREIGN_LANES * FOREIGN_ROUNDS && p.stack_cpu_max_depth == 1);
    assert(p.incomplete_cpu == p.cpu_samples);
#endif
    unlink(path);
    printf(": PASS\n");

    /* Stacks that the program switches to: every place on them, and in the middle of a
     * switch, shows all its callers up to the first function there. On Linux the
     * samples are counted: one for each time sample_here runs. On macOS up to 2 % of them
     * may lack their callers, those as a thread begins or ends and those before the first
     * function of a stack has made its frame; each place has some 4 %. */
#if defined(__APPLE__)
#define SAMPLED(n, times) ((n) >= 1)
#else
#define SAMPLED(n, times) ((n) == (times))
#endif
    snprintf(path, sizeof(path), "/tmp/pion_prof_t7s_%ld.raw", (long)getpid());
    unlink(path);
    run_child(argv[0], "--sub-stacks", path, "1", "10000", "1", "0", 0);
    parse_prof_file(path, &p);
    void (*first)(void) = (void (*)(void))visit_begins;
    uint64_t on_a = COUNT_STACKS(path, &p, "cpu", WHOLE, sample_here, on_stack_a, first, NULL),
             on_b = COUNT_STACKS(path, &p, "cpu", WHOLE, sample_here, on_stack_b, first, NULL),
             on_c = COUNT_STACKS(path, &p, "cpu", WHOLE, sample_here, on_stack_c, first, NULL),
             on_own = COUNT_STACKS(path, &p, "cpu", INNER, sample_here, on_own_stack),
             by_bounds = COUNT_STACKS(path, &p, "cpu", INNER, sample_here, on_own_by_bounds),
             here = COUNT_STACKS(path, &p, "cpu", INNER, sample_here, (void (*)(void))visit),
             there = COUNT_STACKS(path, &p, "cpu", WHOLE, sample_here, first, NULL);
    printf("[7g] samples on three stacks that call each other: %" PRIu64 ", %" PRIu64 ", %" PRIu64 ", on the thread's own: %" PRIu64
           " + %" PRIu64 ", in the middle of a switch: %" PRIu64 " + %" PRIu64 ", %" PRIu64 " of %" PRIu64 " incomplete",
           on_a, on_b, on_c, on_own, by_bounds, here, there, p.incomplete_cpu, p.cpu_samples);
    fflush(stdout);
    assert(SAMPLED(on_a, 4) && SAMPLED(on_b, 4) && SAMPLED(on_c, 2) && SAMPLED(on_own, 4));
    assert(SAMPLED(by_bounds, 1) && SAMPLED(here, 4) && SAMPLED(there, 4) && SAMPLED(p.cpu_samples, 23));
    assert(p.cpu_stack_known && p.incomplete_cpu * 50u <= p.cpu_samples);
    unlink(path);
    run_child(argv[0], "--sub-lost-stacks", path, "1", "10000", "1", "0", 0);
    parse_prof_file(path, &p);
    uint64_t untold = COUNT_STACKS(path, &p, "cpu", WHOLE, sample_here),
             untold_inner = COUNT_STACKS(path, &p, "cpu", WHOLE, sample_here, on_untold_stack, first, NULL),
             endless = COUNT_STACKS(path, &p, "cpu", WHOLE, sample_here, on_endless_stack, first, NULL),
             no_fp = COUNT_STACKS(path, &p, "cpu", WHOLE, sample_without_fp);
    printf("; told of by nobody: %" PRIu64 " + %" PRIu64 ", without an end: %" PRIu64 ", without a frame pointer: %" PRIu64
           ", %" PRIu64 " of %" PRIu64 " incomplete", untold, untold_inner, endless, no_fp, p.incomplete_cpu, p.cpu_samples);
    fflush(stdout);
    assert(SAMPLED(untold, 1) && SAMPLED(untold_inner, 1) && SAMPLED(endless, 1) && SAMPLED(p.cpu_samples, 5));
    assert(no_fp == SAMPLES_WITHOUT_FP);
    assert((p.incomplete_cpu - (untold + untold_inner + endless + no_fp)) * 50u <= p.cpu_samples);
    unlink(path);
    run_child(argv[0], "--sub-mixed-stacks", path, "1", "10", "1", "0", 0);
    unlink(path);
    printf("; bounds looked up beside a thread that switches: never a mix");
    run_child(argv[0], "--sub-alloc-stacks", path, "2", "10", "1", "0", 0);
    parse_prof_file(path, &p);
    uint64_t told_allocs = COUNT_STACKS(path, &p, "alloc_rt", OUTER, alloc_on_told_stack, first, NULL);
    printf("; allocations: %" PRIu64 " with its callers, %" PRIu64 " of %" PRIu64 " incomplete",
           told_allocs, p.incomplete_alloc, p.tag_alloc_cnt[PION_TAG_STRING]);
    fflush(stdout);
    assert(told_allocs == 1 && p.incomplete_alloc == 1 && p.tag_alloc_cnt[PION_TAG_STRING] == 2);
    unlink(path);
    printf(": PASS\n");

    snprintf(path, sizeof(path), "/tmp/pion_prof_t7b_%ld.raw", (long)getpid());
    unlink(path);
    run_child(argv[0], "--sub-fault-share", path, "1", "997", "1", "0", 0);
    parse_prof_file(path, &p);
    assert(p.saw_anchor && p.cpu_samples >= WANTED_SAMPLES && p.cpu_pc_lines <= 4096);
    uint64_t spin_samples = samples_in_loop(&p, spin_no_syscall);
    printf("[7b] %" PRIu64 " of %" PRIu64 " samples in the loop that uses the time, between page faults: %s\n",
           spin_samples, p.cpu_samples, spin_samples * 2u > p.cpu_samples ? "PASS" : "FAIL");
    assert(spin_samples * 2u > p.cpu_samples);
    unlink(path);

    snprintf(path, sizeof(path), "/tmp/pion_prof_t7c_%ld.raw", (long)getpid());
    unlink(path);
    run_child(argv[0], "--sub-fork-pause", path, "1", "10000", "1", "0", 0);
    unlink(path);
    printf("[7c] fork children pause while the parent is being sampled: PASS\n");

#if defined(__APPLE__)
    /* One thread has at most one sample in each period of the window. */
    snprintf(path, sizeof(path), "/tmp/pion_prof_t7d_%ld.raw", (long)getpid());
    unlink(path);
    setenv(PRE_SPIN_ENV, "1", 1);
    run_child(argv[0], "--sub-deep", path, "1", "10000", "1", "0", 0);
    unsetenv(PRE_SPIN_ENV);
    parse_prof_file(path, &p);
    printf("[7d] %" PRIu64 " samples in %" PRIu64 " us, %" PRIu64 " of %" PRIu64 " full-depth ones truncated",
           p.cpu_samples, p.wall_us, p.truncated_cpu, p.stack_cpu_full_depth_samples);
    fflush(stdout);
    assert(p.cpu_samples >= 1 && p.cpu_samples <= p.wall_us / 100u + 2u);
    assert(p.truncated_cpu * 10u >= p.stack_cpu_full_depth_samples * 9u);
    unlink(path);
    printf(": PASS\n");

    snprintf(path, sizeof(path), "/tmp/pion_prof_t7e_%ld.raw", (long)getpid());
    unlink(path);
    run_child(argv[0], "--sub-turns", path, "1", "997", "1", "0", 0);
    parse_prof_file(path, &p);
    uint64_t main_n = samples_in_loop(&p, spin_no_syscall), turn_n = samples_in_loop(&p, spin_turn_worker);
    printf("[7e] threads taking turns: %" PRIu64 " + %" PRIu64 " of %" PRIu64 " samples in their loops (time 4 : 1)",
           main_n, turn_n, p.cpu_samples);
    fflush(stdout);
    assert(turn_n * 10u > main_n && (main_n + turn_n) * 5u > p.cpu_samples * 4u);
    unlink(path);
    run_child(argv[0], "--sub-beat", path, "1", "200", "1", "0", 0);
    parse_prof_file(path, &p);
    main_n = samples_in_loop(&p, spin_no_syscall), turn_n = samples_in_loop(&p, spin_turn_worker);
    printf(", bursts on a timer of the sampling frequency: %" PRIu64 " + %" PRIu64 " (40 : 1)", turn_n, main_n);
    fflush(stdout);
    assert(turn_n > main_n * 3u);
    unlink(path);
    run_child(argv[0], "--sub-brief", path, "1", "100", "1", "0", 0);
    parse_prof_file(path, &p);
    main_n = samples_in_loop(&p, spin_no_syscall), turn_n = samples_in_loop(&p, spin_turn_worker);
    printf(", in threads of two periods: %" PRIu64 " + %" PRIu64 " (1 : 1)", turn_n, main_n);
    fflush(stdout);
    assert(turn_n * 4u > main_n && main_n * 4u > turn_n);
    unlink(path);
    run_child(argv[0], "--sub-asked", path, "1", "997", "1", "0", 0);
    parse_prof_file(path, &p);
    main_n = samples_in_loop(&p, spin_seen), turn_n = samples_in_loop(&p, spin_later);
    printf(", where a thread was seen running: %" PRIu64 ", where it went after: %" PRIu64 ", elsewhere: %" PRIu64,
           main_n, turn_n, p.cpu_samples - main_n - turn_n);
    fflush(stdout);
    assert(main_n * 10u >= ASKED_LOOKS * 9u && main_n < ASKED_LOOKS + POOR_LOOKS / 2 && turn_n == 0);
    assert(p.cpu_samples - main_n < ASKED_THREADS * QUOTA_SPARE / 2);
    unlink(path);
    run_child(argv[0], "--sub-told", path, "1", "200", "1", "0", 0);
    unlink(path);
    printf(", a new thread of an old port name and a short pause start a count again");
    printf(": PASS\n");

    snprintf(path, sizeof(path), "/tmp/pion_prof_t7f_%ld.raw", (long)getpid());
    unlink(path);
    run_child(argv[0], "--sub-short-windows", path, "1", "997", "1", "0", 0);
    parse_prof_file(path, &p);
    turn_n = samples_in_loop(&p, spin_turn_worker);
    printf("[7f] %" PRIu64 " samples in %" PRIu64 " us of short windows, %" PRIu64 " of what runs between them",
           p.cpu_samples, p.cpu_us, turn_n);
    fflush(stdout);
    assert(turn_n == 0 && p.cpu_samples * 1003u * 2u >= p.cpu_us && p.cpu_samples * 1003u <= p.wall_us * 2u);
    unlink(path);
    printf(": PASS\n");
    test_sampler_period();
    printf("[7f-unit] Darwin sampler period advance (no boundary skip, stall jump without burst): PASS\n");
#endif

    snprintf(path, sizeof(path), "/tmp/pion_prof_t8_%ld.raw", (long)getpid());
    unlink(path);
    run_child(argv[0], "--sub-modes-off", path, "0", "4000", "1", "1", 0);
    parse_prof_file(path, &p);
    assert(p.saw_header && p.saw_meta1 && p.modes == 0);
    assert(p.cpu_samples == 0 && p.stack_cpu_lines == 0);
    assert(p.stack_alloc_lines == 0 && p.stack_rc_lines == 0 && p.stack_inuse_lines == 0);
    assert(p.stack_alloc_rt_lines == 0 && p.stack_rc_rt_lines == 0);
    assert(p.reserved_bytes == 0 && p.peak_reserved_bytes == 0);
    unlink(path);
    printf("[8/10] modes=0 (no SIGPROF handler, timer or samples): PASS\n");

    snprintf(path, sizeof(path), "/tmp/pion_prof_t9_%ld.raw", (long)getpid());
    unlink(path);
    run_child(argv[0], "--sub-retained-window", path, "2", "997", "1", "1", 0);
    parse_prof_file(path, &p);
    assert(p.tag_alloc_cnt[PION_TAG_STRING] == 2 && p.tag_free_cnt[PION_TAG_STRING] == 1);
    assert(p.stack_inuse_count == 1 && p.tag_inuse_cnt[PION_TAG_STRING] == 1);
    assert(p.stack_inuse_bytes > 0 && p.stack_inuse_bytes == p.tag_inuse_bytes[PION_TAG_STRING]);
    unlink(path);
    printf("[9/10] retained and managed live bytes agree across pause/resume and reset: PASS\n");

    snprintf(path, sizeof(path), "/tmp/pion_prof_slab_trim_%ld.raw", (long)getpid());
    unlink(path);
    run_child(argv[0], "--sub-slab-trim", path, "2", "997", "1", "1", 0);
    parse_prof_file(path, &p);
    assert(p.tag_alloc_cnt[PION_TAG_STRUCT] == 5 && p.tag_free_cnt[PION_TAG_STRUCT] == 5);
    assert(p.tag_inuse_cnt[PION_TAG_STRUCT] == 0 && p.stack_inuse_bytes == 0);
    /* POSIX reserves 32 aligned pages at once. Trim released exactly the
     * two pages that issued slots. The untouched VM reservation still counts. */
    assert(p.peak_reserved_bytes == 32u * 65536u);
    assert(p.reserved_bytes == 30u * 65536u);
    unlink(path);
    printf("[10/11] partial slab trim, live cursor reuse and remote free after owner exit\n");

    snprintf(path, sizeof(path), "/tmp/pion_prof_t11_%ld.raw", (long)getpid());
    unlink(path);
    run_child(argv[0], "--sub-sites", path, "7", "997", "1", "0", 0);
    parse_prof_file(path, &p);
    assert(p.saw_header && p.site_lines == 4 && p.dropped_sites == 0);
    const uint64_t wide_id = 0x123456789abcdefULL;
    int seen_wide = 0, seen_1002 = 0, seen_2001 = 0, seen_3001 = 0;
    for (int i = 0; i < p.site_lines; i++) {
        if (p.site_ids[i] == wide_id && p.site_ops[i] == 1) {
            assert(p.site_counts[i] == 1 && p.site_bytes[i] > 0);
            seen_wide = 1;
        } else if (p.site_ids[i] == 1002ULL && p.site_ops[i] == 1) {
            assert(p.site_counts[i] == 1 && p.site_bytes[i] > 0);
            seen_1002 = 1;
        } else if (p.site_ids[i] == 2001ULL && p.site_ops[i] == 2) {
            assert(p.site_counts[i] == 2);
            seen_2001 = 1;
        } else if (p.site_ids[i] == 3001ULL && p.site_ops[i] == 3) {
            assert(p.site_counts[i] == 3);
            seen_3001 = 1;
        } else {
            fprintf(stderr, "FAIL: unexpected SITE entry id=%" PRIu64 " op=%d cnt=%" PRIu64 "\n",
                    p.site_ids[i], p.site_ops[i], p.site_counts[i]);
            exit(1);
        }
    }
    assert(seen_wide && seen_1002 && seen_2001 && seen_3001);
    /* Site-attributed events flush as `STACK alloc` / `STACK rc`; the
     * unattributed pion_alloc / pion_rc_* and the drop cascade's child dec
     * (prof_sid == 0) as `STACK alloc_rt` / `STACK rc_rt`. */
    assert(p.stack_alloc_lines >= 1 && p.stack_alloc_rt_lines >= 1);
    assert(p.stack_rc_lines >= 1 && p.stack_rc_rt_lines >= 1);
    unlink(path);
    printf("[11/12] per-site 63-bit alloc/rc attribution, NULL safety, reset and drop isolation: PASS\n");

    snprintf(path, sizeof(path), "/tmp/pion_prof_t12_%ld.raw", (long)getpid());
    unlink(path);
    run_child(argv[0], "--sub-sites-overflow", path, "7", "997", "1", "0", 0);
    parse_prof_file(path, &p);
    assert(p.saw_header && p.site_lines > 0 && p.dropped_sites > 0);
    unlink(path);
    printf("[12/12] bounded site probe & dropped_sites accounting (sites=%d, dropped=%" PRIu64 "): PASS\n",
           p.site_lines, p.dropped_sites);

    /* 13. Hardware counters (counters-only modes=0: no SIGPROF, no hooks).
     * Without perf_event_open / proc_pid_rusage access (containers, VMs
     * without a PMU, perf_event_paranoid) they report ok=0 with zeros. */
    ParsedProf hw_one;
    ParsedProf hw_two;
    snprintf(path, sizeof(path), "/tmp/pion_prof_t13_%ld.raw", (long)getpid());
    unlink(path);
    run_child(argv[0], "--sub-hw-window", path, "0", "997", "1", "0", 0);
    parse_prof_file(path, &hw_one);
    assert(hw_one.saw_meta2 && hw_one.modes == 0 && hw_one.cpu_samples == 0);
    unlink(path);
    snprintf(path, sizeof(path), "/tmp/pion_prof_t13b_%ld.raw", (long)getpid());
    unlink(path);
    run_child(argv[0], "--sub-hw-two-windows", path, "0", "997", "1", "0", 0);
    parse_prof_file(path, &hw_two);
    unlink(path);
    assert(hw_one.hw_counters_ok == hw_two.hw_counters_ok);
    if (hw_one.hw_counters_ok) {
        /* One window of HW_SMALL_ITERS: at least that many instructions, and
         * fewer than any of the three excluded HW_BIG_ITERS spins. */
        assert(hw_one.hw_instructions >= HW_SMALL_ITERS);
        assert(hw_one.hw_instructions < HW_BIG_ITERS);
        assert(hw_one.hw_cycles > 0);
        /* Two windows accumulate: small + big, the paused big spin excluded. */
        assert(hw_two.hw_instructions >= HW_SMALL_ITERS + HW_BIG_ITERS);
        assert(hw_two.hw_instructions > hw_one.hw_instructions);
        assert(hw_two.hw_cycles > hw_one.hw_cycles);
    }
    printf("[13/13] hw counters follow reset/pause/resume windows (ok=%" PRIu64
           ", window inst=%" PRIu64 " cyc=%" PRIu64 ", two windows inst=%" PRIu64 "): PASS\n",
           hw_one.hw_counters_ok, hw_one.hw_instructions, hw_one.hw_cycles,
           hw_two.hw_instructions);

#if defined(__linux__) || defined(__APPLE__)
    {
        uint64_t r[5];
        for (int i = 0; i < 5; i++) r[i] = lvm_reserved_for(g_lvm_payloads[i]);
        snprintf(path, sizeof(path), "/tmp/pion_prof_lvm_%ld.raw", (long)getpid());
        unlink(path);
        run_child(argv[0], "--sub-lvm-cached", path, "2", "997", "1", "1", 0);
        parse_prof_file(path, &p);
        assert(p.tag_alloc_cnt[PION_TAG_STRUCT] == 2 && p.tag_free_cnt[PION_TAG_STRUCT] == 2);
        assert(p.reserved_bytes == r[0] && p.peak_reserved_bytes == r[0]);
        unlink(path);
        run_child(argv[0], "--sub-lvm-evict", path, "2", "997", "1", "1", 0);
        parse_prof_file(path, &p);
        assert(p.peak_reserved_bytes == r[0] + r[1] + r[2] + r[3] + r[4]);
        assert(p.reserved_bytes == r[1] + r[2] + r[3] + r[4]);
        unlink(path);
        run_child(argv[0], "--sub-lvm-trim", path, "2", "997", "1", "1", 0);
        parse_prof_file(path, &p);
        assert(p.peak_reserved_bytes == r[0] + r[1] && p.reserved_bytes == 0);
        unlink(path);
        printf("[14/14] large-VM reserved bytes: cached blocks stay reserved, reuse not recounted, evict + trim release: PASS\n");
    }
#endif
    {
        ParsedProf cpu;
        ParsedProf cpu_alloc;
        ParsedProf cpu_rc;
        snprintf(path, sizeof(path), "/tmp/pion_prof_t15_%ld.raw", (long)getpid());
        unlink(path);
        run_child(argv[0], "--sub-cpu-gate", path, "1", "997", "1", "0", 0);
        parse_prof_file(path, &cpu);
        unlink(path);
        run_child(argv[0], "--sub-cpu-gate", path, "3", "997", "1", "0", 0);
        parse_prof_file(path, &cpu_alloc);
        unlink(path);
        run_child(argv[0], "--sub-cpu-gate", path, "5", "997", "1", "0", 0);
        parse_prof_file(path, &cpu_rc);
        unlink(path);
        assert(cpu.saw_meta2 && cpu.modes == PION_PROF_CPU);
        assert(cpu_alloc.saw_meta2 && cpu_alloc.modes == (PION_PROF_CPU | PION_PROF_ALLOC));
        /* CPU-only: no alloc, retire, backing or RC event and no site reaches the report. */
        for (int t = 0; t < 32; t++) {
            assert(cpu.tag_alloc_cnt[t] == 0 && cpu.tag_free_cnt[t] == 0);
            assert(cpu.tag_rc_inc[t] == 0 && cpu.tag_rc_dec[t] == 0 && cpu.tag_rc_destroy[t] == 0);
            assert(cpu.tag_rc_atomic_inc[t] == 0 && cpu.tag_rc_atomic_dec[t] == 0);
            assert(cpu.tag_rc_immortal[t] == 0);
        }
        assert(cpu.site_lines == 0 && cpu.backing_alloc_count == 0);
        assert(cpu.stack_alloc_lines == 0 && cpu.stack_alloc_rt_lines == 0);
        assert(cpu.stack_rc_lines == 0 && cpu.stack_rc_rt_lines == 0 && cpu.stack_backing_lines == 0);
        /* Control: alloc mode on the same work counts every object and the
         * alloc site, while RC (off in both) stays silent. */
        assert(cpu_alloc.tag_alloc_cnt[PION_TAG_STRUCT] == 2 * CPU_GATE_ROUNDS + 2);
        assert(cpu_alloc.tag_free_cnt[PION_TAG_STRUCT] == 2 * CPU_GATE_ROUNDS + 1);
        assert(cpu_alloc.tag_alloc_cnt[PION_TAG_ARRAY] == CPU_GATE_ARRAYS);
        assert(cpu_alloc.tag_free_cnt[PION_TAG_ARRAY] == CPU_GATE_ARRAYS);
        assert(cpu_alloc.site_lines == 2 && cpu_alloc.backing_alloc_count > 0);
        for (int i = 0; i < 2; i++) {
            assert(cpu_alloc.site_ids[i] == 7001ULL || cpu_alloc.site_ids[i] == 7004ULL);
            assert(cpu_alloc.site_ops[i] == 1 && cpu_alloc.site_counts[i] == CPU_GATE_ROUNDS);
        }
        for (int t = 0; t < 32; t++) {
            assert(cpu_alloc.tag_rc_inc[t] == 0 && cpu_alloc.tag_rc_dec[t] == 0);
            assert(cpu_alloc.tag_rc_destroy[t] == 0);
        }
        /* RC mode on the same work: every RC event, no alloc event or site of it. */
        assert(cpu_rc.saw_meta2 && cpu_rc.modes == (PION_PROF_CPU | PION_PROF_RC));
        assert(cpu_rc.tag_rc_inc[PION_TAG_STRUCT] == 2 * CPU_GATE_ROUNDS);
        assert(cpu_rc.tag_rc_destroy[PION_TAG_STRUCT] == 2 * CPU_GATE_ROUNDS + 1);
        assert(cpu_rc.backing_alloc_count == 0);
        for (int t = 0; t < 32; t++) assert(cpu_rc.tag_alloc_cnt[t] == 0 && cpu_rc.tag_free_cnt[t] == 0);
        for (int i = 0; i < cpu_rc.site_lines && i < 32; i++) assert(cpu_rc.site_ops[i] != 1);
        /* Reserved bytes (large blocks included) do not depend on the modes. */
        assert(cpu.peak_reserved_bytes > 0);
        assert(cpu.reserved_bytes == cpu_alloc.reserved_bytes && cpu.reserved_bytes == cpu_rc.reserved_bytes);
        assert(cpu.peak_reserved_bytes == cpu_alloc.peak_reserved_bytes &&
               cpu.peak_reserved_bytes == cpu_rc.peak_reserved_bytes);
        printf("[15/17] modes 1/3/5: pion_rt.c calls only the hooks of active modes, large reserved bytes "
               "unchanged (reserved=%" PRIu64 " peak=%" PRIu64 "), active modes follow flush/reset: PASS\n",
               cpu.reserved_bytes, cpu.peak_reserved_bytes);
    }
    {
        snprintf(path, sizeof(path), "/tmp/pion_prof_t16_%ld.raw", (long)getpid());
        unlink(path);
        run_child(argv[0], "--sub-flush-race", path, "2", "997", "1", "1", 0);
        parse_prof_file(path, &p);
        unlink(path);
        uint64_t live_a = p.tag_inuse_cnt[PION_TAG_STRUCT];
        uint64_t live_b = p.tag_inuse_cnt[PION_TAG_BYTES];
        assert(p.tag_alloc_cnt[PION_TAG_STRUCT] == 1 && p.tag_alloc_cnt[PION_TAG_BYTES] == 1);
        assert(live_a == 1 && live_b == 1);
        printf("[16/17] flush racing slab-then-large retirement reports the live set at its "
               "snapshot (A=%" PRIu64 " B=%" PRIu64 "): PASS\n", live_a, live_b);
    }
    {
        snprintf(path, sizeof(path), "/tmp/pion_prof_t17_%ld.raw", (long)getpid());
        unlink(path);
        run_child(argv[0], "--sub-flush-reset", path, "3", "997", "1", "0", 0);
        parse_prof_file(path, &p);
        unlink(path);
        assert(p.saw_meta2 && p.modes == (PION_PROF_CPU | PION_PROF_ALLOC));
        assert(p.tag_alloc_cnt[PION_TAG_STRUCT] == FLUSH_RESET_OBJS);
        assert(p.tag_free_cnt[PION_TAG_STRUCT] == FLUSH_RESET_OBJS);
        printf("[17/17] reset + resume during a flush keeps the new window's hooks "
               "(struct alloc=free=%d): PASS\n", FLUSH_RESET_OBJS);
    }
    test_snapshot(argv[0], "--sub-snapshot", 3);
    printf("[18/25] live snapshots, rotation and final flush: PASS\n");
    test_snapshot(argv[0], "--sub-periodic", 1);
    printf("[19/25] periodic snapshot across reset and exit: PASS\n");
    test_snapshot(argv[0], "--sub-snapshot-mt", SNAP_THREADS * SNAP_ITERS);
    printf("[20/25] concurrent snapshots and retained hooks: PASS\n");

    test_sampled(argv[0], "--sub-sampled", SAMPLED_OBJS);
    printf("[21/25] PION_PROF_RETAINED=sampled: exact counters, sampled live stacks only "
           "(%d of %d live), snapshots, pause and reset: PASS\n",
           SAMPLED_KEPT / SAMPLED_RATE, SAMPLED_KEPT);
    test_sampled(argv[0], "--sub-sampled-mt", SNAP_THREADS * SNAP_ITERS);
    printf("[22/25] sampled live table under concurrent alloc/free/snapshot: PASS\n");

    test_fold_cycles();
    printf("[23/25] stack folding: periods 1-4 to one copy, period 5 and gaps kept, fixed point: PASS\n");

    snprintf(path, sizeof(path), "/tmp/pion_prof_rec_%ld.raw", (long)getpid());
    unlink(path);
    run_child(argv[0], "--sub-recursion", path, "2", "997", "1", "0", 0);
    parse_prof_file(path, &p);
    unlink(path);
    assert(p.tag_alloc_cnt[PION_TAG_STRUCT] == REC_MAX_DEPTH);
    assert(p.tag_free_cnt[PION_TAG_STRUCT] == REC_MAX_DEPTH);
    assert(p.dropped_alloc == 0);
    assert(p.stack_alloc_rt_struct_lines >= 1 && p.stack_alloc_rt_struct_lines <= 8);
    printf("[24/25] mutual recursion at depths 0..%d folds to %" PRIu64 " alloc stacks: PASS\n",
           REC_MAX_DEPTH - 1, p.stack_alloc_rt_struct_lines);

    ParsedProf chain_def = run_chain(argv[0], NULL);
    assert(chain_def.dropped_alloc == 0 && chain_def.stack_alloc_rt_struct_lines == CHAIN_PATHS);
    ParsedProf chain_bad = run_chain(argv[0], "12x");
    assert(chain_bad.dropped_alloc == 0 && chain_bad.stack_alloc_rt_struct_lines == CHAIN_PATHS);
    ParsedProf chain_big = run_chain(argv[0], "2000000");
    assert(chain_big.dropped_alloc == 0 && chain_big.stack_alloc_rt_struct_lines == CHAIN_PATHS);
    ParsedProf chain_lim = run_chain(argv[0], "1024");
    uint64_t lim_lines = chain_lim.stack_alloc_lines + chain_lim.stack_alloc_rt_lines +
                         chain_lim.stack_rc_lines + chain_lim.stack_rc_rt_lines +
                         chain_lim.stack_backing_lines;
    assert(lim_lines == 1024 && chain_lim.dropped_alloc > 0);
    assert(chain_lim.stack_alloc_rt_struct_lines < CHAIN_PATHS);
    ParsedProf chain_low = run_chain(argv[0], "5");
    uint64_t low_lines = chain_low.stack_alloc_lines + chain_low.stack_alloc_rt_lines +
                         chain_low.stack_rc_lines + chain_low.stack_rc_rt_lines +
                         chain_low.stack_backing_lines;
    assert(low_lines == 1024 && chain_low.dropped_alloc == chain_lim.dropped_alloc);
    printf("[25/25] PION_PROF_MAX_STACKS: default/invalid/huge keep all %d stacks, "
           "1024 and 5 (clamped) stop at 1024 (dropped_alloc=%" PRIu64 "): PASS\n",
           CHAIN_PATHS, chain_lim.dropped_alloc);
    run_child_no_out(argv[0], "--sub-budget-only", "6");
    run_child_no_out(argv[0], "--sub-budget-off", NULL);
    printf("[26/27] in-process pion_rt_budget_counters without PION_PROF_OUT (active=6 and inactive): PASS\n");
#if defined(__linux__) || defined(__APPLE__)
    {
        char dir[] = "/tmp/pion_adv_XXXXXX";
        assert(mkdtemp(dir));
        char outp[256];
        snprintf(outp, sizeof(outp), "%s/out", dir);
        setenv("PION_TEST_SNAP_DIR", dir, 1);
        run_child(argv[0], "--sub-slab-advised", outp, "2", "997", "1", "1", 0);
        unsetenv("PION_TEST_SNAP_DIR");

        uint64_t anchor_res = lvm_reserved_for(g_adv_anchor_payload);
        uint64_t slab_res = 32u * 65536u;
        long os_pg = sysconf(_SC_PAGESIZE);
        uint64_t gran = os_pg > 4096 ? (uint64_t)os_pg : 4096u;
        uint64_t exp_adv = gran < 65536u ? 32u * (65536u - gran) : 0u;
        const char *snaps[6] = {"adv_s0", "adv_s1", "adv_s2", "adv_s3", "adv_s4", "adv_s5"};
        ParsedProf sp[6];
        for (int i = 0; i < 6; i++) {
            char spath[256];
            snprintf(spath, sizeof(spath), "%s/%s", dir, snaps[i]);
            parse_prof_file(spath, &sp[i]);
            unlink(spath);
        }
        parse_prof_file(outp, &p);
        unlink(outp);
        assert(rmdir(dir) == 0);

        uint64_t peak = anchor_res + slab_res;
        assert(sp[0].reserved_bytes == anchor_res && sp[0].peak_reserved_bytes == anchor_res);
        assert(sp[1].reserved_bytes == peak && sp[1].peak_reserved_bytes == peak);
        assert(sp[2].reserved_bytes == peak - exp_adv && sp[2].peak_reserved_bytes == peak);
        if (gran < 65536u) assert(sp[2].reserved_bytes < peak);
        assert(sp[3].reserved_bytes == peak && sp[3].peak_reserved_bytes == peak);
        assert(sp[4].reserved_bytes == peak - exp_adv && sp[4].peak_reserved_bytes == peak);
        assert(sp[5].reserved_bytes == anchor_res && sp[5].peak_reserved_bytes == peak);
        assert(p.reserved_bytes == 0 && p.peak_reserved_bytes == peak);
        printf("[27/27] slab advised reserved_bytes: madvise -%" PRIu64 " -> unhide +%" PRIu64
               " -> unmap back to anchor %" PRIu64 " -> 0 (peak=%" PRIu64 "): PASS\n",
               exp_adv, exp_adv, anchor_res, peak);
    }
#endif
    printf("ALL 27/27 test_prof CHECKS PASSED\n");
    return 0;
}

#endif /* _WIN32 */
