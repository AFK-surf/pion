#include <stdio.h>
#include <stdlib.h>
#include <string.h>

int main(int argc, char **argv) {
    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "-dumpmachine") == 0) {
            const char *path = getenv("P120_DM_LOG");
            const char *triple = getenv("P120_DM_TRIPLE");
            if (!path || !triple) return 1;
            FILE *log = fopen(path, "ab");
            if (!log || fputs("probe\n", log) == EOF || fclose(log)) return 1;
            puts(triple);
            return 0;
        }
        if (strcmp(argv[i], "--version") == 0) {
            puts("fake-cc 1.0");
            return 0;
        }
    }
    fputs("unexpected args\n", stderr);
    return 1;
}
