#include <ctype.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

int main(int argc, char **argv) {
    bool lines = false, words = false;
    int flag;
    while ((flag = getopt(argc, argv, "lw")) != -1) {
        switch (flag) {
        case 'l': lines = true; break;
        case 'w': words = true; break;
        default: return 2;
        }
    }
    if (argc - optind != 1) {
        fputs("usage: startup_cli [-l] [-w] PATH\n", stderr);
        return 2;
    }
    if (!lines && !words) lines = words = true;

    FILE *file = fopen(argv[optind], "r");
    if (!file) {
        perror(argv[optind]);
        return 1;
    }
    size_t line_count = 0, word_count = 0;
    char *line = NULL;
    size_t cap = 0;
    ssize_t len;
    while ((len = getline(&line, &cap, file)) >= 0) {
        ++line_count;
        if (words) {
            bool in_word = false;
            for (ssize_t i = 0; i < len; ++i) {
                bool nonspace = !isspace((unsigned char)line[i]);
                if (nonspace && !in_word) ++word_count;
                in_word = nonspace;
            }
        }
    }
    bool failed = ferror(file);
    if (failed) perror(argv[optind]);
    free(line);
    fclose(file);
    if (failed) return 1;

    if (lines && words) printf("lines=%zu words=%zu\n", line_count, word_count);
    else if (lines) printf("lines=%zu\n", line_count);
    else printf("words=%zu\n", word_count);
}
