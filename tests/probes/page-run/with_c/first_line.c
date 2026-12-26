#include "c.h"
#include <stdio.h>

void print_first_line(const char *path) {
    char line[100] = "no such file\n";
    FILE *file = fopen(path, "r");
    if (file != NULL) {
        fgets(line, sizeof line, file);
        fclose(file);
    }
    printf("read: %s", line);
}
