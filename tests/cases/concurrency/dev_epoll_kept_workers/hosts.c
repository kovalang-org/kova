#include <pthread.h>
#include <stdint.h>
#include <sys/wait.h>
#include <unistd.h>

#include "c.h"

// The program's own export, which C calls by name: it takes no `io` here.
int32_t kept_blocks(uint32_t rounds);

int fork_child(void) {
    return fork();
}

void child_exit(int code) {
    _exit(code);
}

int wait_child(int pid) {
    int status;
    if (waitpid(pid, &status, 0) != pid) return -1;
    return WIFEXITED(status) ? WEXITSTATUS(status) : 128 + WTERMSIG(status);
}

static void *host(void *arg) {
    return kept_blocks((uint32_t)(uintptr_t)arg) == 0 ? NULL : arg;
}

// One at a time, each thread often has the `pthread_t` of the one before, which ended.
int run_hosts(int one_at_a_time, unsigned rounds) {
    pthread_t threads[4];
    void *r;
    int failed = 0;
    for (int i = 0; i < 4; i++) {
        if (pthread_create(&threads[i], NULL, host, (void *)(uintptr_t)rounds) != 0) return 1;
        if (one_at_a_time) failed |= pthread_join(threads[i], &r) != 0 || r != NULL;
    }
    if (!one_at_a_time) {
        for (int i = 0; i < 4; i++) failed |= pthread_join(threads[i], &r) != 0 || r != NULL;
    }
    return failed;
}
