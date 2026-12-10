#include <getopt.h>
#include <stdio.h>
int main(int argc, char **argv) {
    static const struct option o[] = {{"name", required_argument, 0, 'n'}, {0, 0, 0, 0}};
    const char *name = "world";
    int c;
    while ((c = getopt_long(argc, argv, "", o, 0)) != -1) {
        if (c == 'n') name = optarg; else return 2;
    }
    printf("hello %s\n", name);
    return 0;
}
