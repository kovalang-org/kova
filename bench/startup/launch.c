/* One wait4 reading per executable invocation. Stdout is a regular file: its end offset after each
 * child lets the caller check the output of each run, not just the concatenated bytes. */
#define _GNU_SOURCE
#include <errno.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/resource.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

extern char **environ;

static long long micros(struct timeval t) { return t.tv_sec * 1000000LL + t.tv_usec; }

int main(int argc, char **argv) {
    char *end;
    long runs = argc >= 4 ? strtol(argv[1], &end, 10) : 0;
    if (runs <= 0 || *end || runs > 100000) {
        fputs("usage: launch RUNS STATS COMMAND [ARG...] >OUTPUT\n", stderr);
        return 2;
    }
    FILE *stats = fopen(argv[2], "we");  /* not inherited by the child */
    if (!stats) {
        perror(argv[2]);
        return 125;
    }
    for (long i = 0; i < runs; ++i) {
        struct timespec start, finish;
        pid_t child;
        clock_gettime(CLOCK_MONOTONIC, &start);
        int error = posix_spawn(&child, argv[3], NULL, NULL, argv + 3, environ);
        if (error) {
            errno = error;
            perror(argv[3]);
            return 125;
        }
        struct rusage usage;
        int status;
        while (wait4(child, &status, 0, &usage) < 0) {
            if (errno == EINTR) continue;
            perror("wait4");
            return 125;
        }
        clock_gettime(CLOCK_MONOTONIC, &finish);
        if (!WIFEXITED(status) || WEXITSTATUS(status)) {
            fprintf(stderr, "%s: run %ld: exit %d\n", argv[3], i + 1,
                    WIFEXITED(status) ? WEXITSTATUS(status) : 128 + WTERMSIG(status));
            return 125;
        }
        long long wall = (finish.tv_sec - start.tv_sec) * 1000000000LL + finish.tv_nsec - start.tv_nsec;
        off_t offset = lseek(STDOUT_FILENO, 0, SEEK_CUR);
        if (offset < 0 || fprintf(stats, "%lld %lld %lld %ld %ld %ld %lld\n", wall, micros(usage.ru_utime),
                                  micros(usage.ru_stime), usage.ru_maxrss, usage.ru_minflt, usage.ru_majflt,
                                  (long long)offset) < 0) {
            perror("record startup reading");
            return 125;
        }
    }
    if (fclose(stats)) {
        perror(argv[2]);
        return 125;
    }
}
