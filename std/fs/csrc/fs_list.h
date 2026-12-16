/* Shared by both native directory enumerators. Only sorted listings need
 * an index and a second pass. All other formats append directly in order. */
#ifndef PION_FS_LIST_H
#define PION_FS_LIST_H

#include <stdint.h>
#include <stdlib.h>
#include <string.h>

enum { LIST_ENTRIES, LIST_SORTED, LIST_NAMES, LIST_META };

typedef struct {
    char *data;
    size_t used, cap, count;
} DirList;

/* NUL-terminated names, preceded by the ASCII kind for DirEntry, nothing
 * for names only, or three bytes (kind, mode low, mode high) for metadata. */
static int list_append(DirList *list, int format, const char *name, int kind, unsigned mode) {
    size_t n = strlen(name) + 1;
    size_t header = format == LIST_NAMES ? 0 : format == LIST_META ? 3 : 1;
    if (list->used > SIZE_MAX - header - n) return 0;
    size_t need = list->used + header + n;
    if (need > list->cap) {
        size_t cap = list->cap ? list->cap * 2 : 1024;
        if (cap < need) cap = need;
        char *data = realloc(list->data, cap);
        if (!data) return 0;
        list->data = data;
        list->cap = cap;
    }
    char *p = list->data + list->used;
    if (format == LIST_META) {
        *p++ = (char)kind;
        *p++ = (char)(mode & 255);
        *p++ = (char)(mode >> 8);
    } else if (format != LIST_NAMES) {
        *p++ = (char)('0' + kind);
    }
    memcpy(p, name, n);
    list->used = need;
    list->count++;
    return 1;
}

static int dirent_cmp(const void *a, const void *b) {
    return strcmp(*(char *const *)a + 1, *(char *const *)b + 1);
}

/* Transfer ownership on success. The caller frees list->data on failure. */
static char *list_finish(DirList *list, int format, int64_t *len) {
    *len = (int64_t)list->used;
    if (!list->count) return malloc(1);
    if (format != LIST_SORTED || list->count == 1) return list->data;
    if (list->count > SIZE_MAX / sizeof(char *)) return NULL;
    char **index = malloc(list->count * sizeof(*index));
    if (!index) return NULL;
    char *out = malloc(list->used);
    if (out) {
        char *p = list->data;
        for (size_t i = 0; i < list->count; i++) {
            index[i] = p;
            p += strlen(p) + 1;
        }
        qsort(index, list->count, sizeof(*index), dirent_cmp);
        p = out;
        for (size_t i = 0; i < list->count; i++) {
            size_t n = strlen(index[i]) + 1;
            memcpy(p, index[i], n);
            p += n;
        }
        free(list->data);
    }
    free(index);
    return out;
}

#endif
