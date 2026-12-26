// Calls the library of this case through cbs.h: a sort whose comparator, a `c fn`,
// C reaches only through the pointer the library gave `qsort`; a
// context passed as it is; and a NULL where a raw pointer that isn't optional is taken, in a
// child process.
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#ifdef _WIN32
#include "windows_host.h"
#else
#include <sys/wait.h>
#endif
#include <unistd.h>

#include "cbs.h"

int main(int argc, char **argv) {
    (void)argv;
    if (argc > 1) {
        cbs_store(NULL, 5);
        return 1;
    }
    uint32_t xs[] = {4, 2, 3, 1};
    cbs_sort(xs, 4);
    printf("sorted: %u %u %u %u\n", xs[0], xs[1], xs[2], xs[3]);
    int ctx = 0;
    printf("context: %d %d\n", cbs_has_context(&ctx), cbs_has_context(NULL));
    uint32_t out = 0;
    cbs_store(&out, 5);
    printf("stored: %u\n", out);
    fflush(stdout);
#ifdef _WIN32
    printf("the child: %s\n", child_panicked() ? "aborted" : "didn't abort");
#else
    const pid_t child = fork();
    if (child == 0) {
        cbs_store(NULL, 5);
        _exit(0);
    }
    int status;
    waitpid(child, &status, 0);
    printf("the child: %s\n", WIFSIGNALED(status) && WTERMSIG(status) == SIGABRT ? "aborted" : "didn't abort");
#endif
    return 0;
}
