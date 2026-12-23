#include "c.h"
#include <signal.h>
#include <stdio.h>
#include <sys/mman.h>
#include <sys/wait.h>
#include <unistd.h>

enum { PANICKED = 100 };

// Keep the panic's diagnostics, but report SIGABRT to the parent as an exit.
static void on_abort(int sig) {
    (void)sig;
    _exit(PANICKED);
}

// A parent can inspect the child's stores even when the child panics.
int observe_stores(void (*run)(uint32_t *, uint32_t *, size_t, uint32_t), size_t n, size_t fail_at) {
    size_t bytes = 2 * n * sizeof(uint32_t);
    uint32_t *before = mmap(NULL, bytes, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_ANON, -1, 0);
    if (before == MAP_FAILED) return 1;
    uint32_t *after = before + n;
    uint32_t seed = UINT32_MAX - (uint32_t)fail_at + 1;
    pid_t child = fork();
    if (child == 0) {
        if (signal(SIGABRT, on_abort) == SIG_ERR) _exit(1);
        run(before, after, n, seed);
        _exit(0);
    }
    int status;
    int failed = child < 0 || waitpid(child, &status, 0) != child;
    if (!failed) {
        // Some runtimes raise the terminating signal with the default disposition.
        int aborted = WIFSIGNALED(status) && WTERMSIG(status) == SIGABRT;
        int handled = WIFEXITED(status) && WEXITSTATUS(status) == PANICKED;
        failed = !aborted && !handled;
    }
    fputs("stores per iteration:", stdout);
    for (size_t i = 0; i < n; i++) {
        printf(" %u", (unsigned)(before[i] != 0) + (after[i] != 0));
        if (before[i] != (uint32_t)(i < fail_at) ||
            after[i] != (i + 1 < fail_at ? seed + (uint32_t)i + 1 : 0))
            failed = 1;
    }
    putchar('\n');
    fflush(stdout);
    munmap(before, bytes);
    return failed;
}
