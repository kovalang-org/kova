/* Run a command; write its wall time (ns), user and system CPU (us) and peak RSS (KiB) to OUT.
 *
 * A child's peak RSS starts at its parent's resident set when it forks, so measuring from Python would put
 * the interpreter's size under every small program's; this launcher is a few hundred KiB. Exits with the
 * command's status, or 128 + its signal. */
#include <errno.h>
#include <stdio.h>
#include <sys/resource.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

static long long micros(struct timeval t) { return t.tv_sec * 1000000LL + t.tv_usec; }

int main(int argc, char **argv) {
    if (argc < 3) {
        fputs("usage: rusage_launch OUT COMMAND [ARG...]\n", stderr);
        return 2;
    }
    struct timespec start, end;
    clock_gettime(CLOCK_MONOTONIC, &start);
    pid_t child = fork();
    if (child < 0) {
        perror("rusage_launch: fork");
        return 125;
    }
    if (child == 0) {
        execvp(argv[2], argv + 2);
        perror(argv[2]);
        _exit(127);
    }
    int status;
    struct rusage usage;
    while (wait4(child, &status, 0, &usage) < 0) {
        if (errno != EINTR) {
            perror("rusage_launch: wait4");
            return 125;
        }
    }
    clock_gettime(CLOCK_MONOTONIC, &end);
#ifdef __APPLE__
    long long rss = usage.ru_maxrss / 1024; /* bytes on macOS */
#else
    long long rss = usage.ru_maxrss;
#endif
    long long wall = (end.tv_sec - start.tv_sec) * 1000000000LL + (end.tv_nsec - start.tv_nsec);
    FILE *out = fopen(argv[1], "w");
    if (!out || fprintf(out, "%lld %lld %lld %lld\n", wall, micros(usage.ru_utime), micros(usage.ru_stime), rss) < 0
        || fclose(out)) {
        perror("rusage_launch: write");
        return 125;
    }
    return WIFEXITED(status) ? WEXITSTATUS(status) : 128 + WTERMSIG(status);
}
