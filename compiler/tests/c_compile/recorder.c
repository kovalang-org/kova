/* Observe the driver's argv and environment before handing off to GCC. */
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

extern char **environ;

static char record_path[4096];

static void fail(const char *what) {
    perror(what);
    exit(127);
}

static FILE *record(const char *name, const char *suffix) {
    int n = snprintf(record_path, sizeof record_path, "%s/%s%s", getenv("RECORD_C_TOOL"), name, suffix);
    if (n < 0 || (size_t)n >= sizeof record_path) {
        errno = ENAMETOOLONG;
        fail("recorder path");
    }
    FILE *file = fopen(record_path, "wb");
    if (!file) fail(record_path);
    return file;
}

static void word(FILE *file, const char *text) {
    size_t size = strlen(text) + 1;
    if (fwrite(text, 1, size, file) != size) fail(record_path);
}

static void close_record(FILE *file) {
    if (fclose(file)) fail(record_path);
}

static int at(int argc, char **argv, const char *flag) {
    for (int i = 1; i + 1 < argc; ++i) {
        if (!strcmp(argv[i], flag)) return i + 1;
    }
    return 0;
}

static int by_text(const void *a, const void *b) {
    return strcmp(*(char *const *)a, *(char *const *)b);
}

static void snapshot_env(const char *name) {
    size_t n = 0;
    while (environ[n]) ++n;
    char **entries = malloc(n * sizeof *entries);
    if (!entries) fail("recorder environment");
    memcpy(entries, environ, n * sizeof *entries);
    qsort(entries, n, sizeof *entries, by_text);
    FILE *file = record(name, ".env");
    for (size_t i = 0; i < n; ++i) word(file, entries[i]);
    close_record(file);
    free(entries);
}

static void copy_object(const char *name, const char *path) {
    FILE *input = fopen(path, "rb");
    if (!input) fail(path);
    FILE *out = record(name, ".o");
    char bytes[8192];
    for (size_t n; (n = fread(bytes, 1, sizeof bytes, input)) != 0;) {
        if (fwrite(bytes, 1, n, out) != n) fail(record_path);
    }
    if (ferror(input) || fclose(input)) fail(path);
    close_record(out);
}

int main(int argc, char **argv) {
    int source = at(argc, argv, "-c");
    int object = at(argc, argv, "-o");
    int deps = at(argc, argv, "-MF");
    const char *name = NULL;
    if (source && object && deps) {
        name = strrchr(argv[source], '/');
        name = name ? name + 1 : argv[source];
        snapshot_env(name);
        FILE *file = record(name, ".argv");
        for (int i = 0; i < argc; ++i) {
            word(file, i == object ? "<object>" : i == deps ? "<depfile>" : argv[i]);
        }
        close_record(file);
        file = record(name, ".path");
        if (fputs(argv[object], file) == EOF) fail(record_path);
        close_record(file);
    } else if (!source && object) {
        FILE *file = record("link", ".argv");
        for (int i = 0; i < argc; ++i) word(file, argv[i]);
        close_record(file);
    }

    pid_t child = fork();
    if (child < 0) fail("fork");
    if (!child) {
        argv[0] = "/usr/bin/gcc";
        execv(argv[0], argv);
        fail(argv[0]);
    }
    int status;
    while (waitpid(child, &status, 0) < 0) {
        if (errno != EINTR) fail("waitpid");
    }
    if (!WIFEXITED(status)) return 127;
    if (name && WEXITSTATUS(status) == 0) copy_object(name, argv[object]);
    return WEXITSTATUS(status);
}
