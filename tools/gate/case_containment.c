// Workloads for check_containment.py. Measure actual thread CPU, not wall time.
#define _GNU_SOURCE
#include <assert.h>
#include <pthread.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

static int64_t ns(clockid_t clock) {
    struct timespec now;
    if (clock_gettime(clock, &now) != 0) abort();
    return now.tv_sec * INT64_C(1000000000) + now.tv_nsec;
}

static void *burn(void *arg) {
    int64_t end = ns(CLOCK_THREAD_CPUTIME_ID) + *(const int64_t *)arg;
    while (ns(CLOCK_THREAD_CPUTIME_ID) < end) {}
    return NULL;
}

static void *hold_thread(void *arg) {
    (void)arg;
    for (;;) pause();
}

static pid_t child(void) {
    pid_t pid = fork();
    assert(pid >= 0);
    return pid;
}

static void all_threads(int64_t each) {
    pthread_t threads[4];
    for (size_t i = 0; i < 4; ++i) assert(pthread_create(&threads[i], NULL, burn, &each) == 0);
    for (size_t i = 0; i < 4; ++i) assert(pthread_join(threads[i], NULL) == 0);
}

int main(int argc, char **argv) {
    assert(argc >= 2);
    const int64_t short_cpu = 150000000;
    if (!strcmp(argv[1], "worker")) {
        burn((void *)&short_cpu);
    } else if (!strcmp(argv[1], "auto-reap")) {
        // The child consumes CPU but nobody waits for its rusage. Wait until
        // it has actually gone, not merely until its last write to a pipe.
        assert(signal(SIGCHLD, SIG_IGN) != SIG_ERR);
        pid_t pid = child();
        if (pid == 0) {
            burn((void *)&short_cpu);
            _exit(0);
        }
        while (kill(pid, 0) == 0) usleep(1000);
    } else if (!strcmp(argv[1], "reaped-abort")) {
        pid_t pid = child();
        if (pid == 0) abort();
        int status;
        assert(waitpid(pid, &status, 0) == pid);
        assert(WIFSIGNALED(status) && WTERMSIG(status) == SIGABRT);
    } else if (!strcmp(argv[1], "re-exec")) {
        burn((void *)&short_cpu);
        execl(argv[0], argv[0], "worker", NULL);
        abort();
    } else if (!strcmp(argv[1], "threads")) {
        all_threads(short_cpu);
    } else if (!strcmp(argv[1], "fanout")) {
        // No process alone should reach the per-process CPU limit.
        for (int i = 0; i < 4; ++i) {
            if (child() == 0) {
                int64_t duration = INT64_C(30000000000);
                burn(&duration);
                _exit(0);
            }
        }
        for (int i = 0; i < 4; ++i) assert(wait(NULL) > 0);
    } else if (!strcmp(argv[1], "cpu-limit")) {
        all_threads(INT64_C(600000000000));
    } else if (!strcmp(argv[1], "detached") || !strcmp(argv[1], "hold") || !strcmp(argv[1], "crash")) {
        assert(argc == 3);
        int ready[2];
        assert(pipe(ready) == 0);
        if (child() == 0) {
            close(ready[0]);
            assert(setsid() > 0);
            if (child() != 0) _exit(0);
            burn((void *)&short_cpu);
            FILE *pid = fopen(argv[2], "w");
            assert(pid != NULL);
            assert(fprintf(pid, "%d\n", getpid()) > 0 && fclose(pid) == 0);
            assert(write(ready[1], "1", 1) == 1);
            if (!strcmp(argv[1], "hold")) {
                pthread_t thread;
                assert(pthread_create(&thread, NULL, hold_thread, NULL) == 0);
                assert(pthread_join(thread, NULL) == 0);
            }
            // A busy orphan must be killed even if it never blocks on I/O.
            if (!strcmp(argv[1], "detached")) burn(&(int64_t){600000000000});
            for (;;) pause();
        }
        close(ready[1]);
        char c;
        assert(read(ready[0], &c, 1) == 1);
        if (!strcmp(argv[1], "hold")) for (;;) pause();
        if (!strcmp(argv[1], "crash")) raise(SIGKILL);
    } else {
        abort();
    }
    return 0;
}
