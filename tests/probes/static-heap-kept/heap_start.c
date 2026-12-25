#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

enum { WORKERS = 16 };
static pthread_barrier_t together;
static void *held[WORKERS];

extern char **environ;
extern size_t _mi_current_thread_count(void);

static void *allocate(void *slot) {
    int ready = pthread_barrier_wait(&together);
    if (ready != 0 && ready != PTHREAD_BARRIER_SERIAL_THREAD) abort();
    void **out = slot;
    if (out == &held[0]) {
        *out = malloc(32);
    } else {
        size_t page = (size_t)sysconf(_SC_PAGESIZE);
        if (posix_memalign(out, page, 128 * 1024) || (uintptr_t)*out % page != 0) abort();
    }
    if (*out == NULL) abort();
    *(int *)*out = 42;
    return NULL;
}

__attribute__((constructor)) static void start_workers(void) {
    if (getenv("KOVA_HEAP_CONSTRUCTOR") == NULL) return;
    pthread_t threads[WORKERS];
    size_t before = _mi_current_thread_count();
    if (pthread_barrier_init(&together, NULL, WORKERS)) abort();
    for (int i = 0; i < WORKERS; ++i)
        if (pthread_create(&threads[i], NULL, allocate, &held[i])) abort();
    for (int i = 0; i < WORKERS; ++i)
        if (pthread_join(threads[i], NULL)) abort();
    if (_mi_current_thread_count() != before) abort();
    pthread_barrier_destroy(&together);
}

static void use_heap(void) {
    void *p = calloc(1, 64);
    if (p == NULL || *(int *)p != 0) abort();
    free(p);
}

static void fork_and_allocate(void) {
    int status;
    pid_t child = fork();
    if (child == 0) {
        use_heap();
        _Exit(0);
    }
    if (child < 0 || waitpid(child, &status, 0) != child || status != 0) abort();
}

static void *wait_for_parent(void *pipe_read) {
    char unused;
    if (read(*(int *)pipe_read, &unused, 1) != 0) abort();
    return NULL;
}

static void fork_while_threaded(void) {
    int fd[2], status;
    pthread_t worker;
    if (pipe(fd) || pthread_create(&worker, NULL, wait_for_parent, &fd[0])) abort();
    pid_t child = fork();
    if (child == 0) _Exit(0); // no allocator calls in a multithreaded child
    if (child < 0 || waitpid(child, &status, 0) != child || status != 0) abort();
    close(fd[1]);
    if (pthread_join(worker, NULL)) abort();
    close(fd[0]);
}

static void *foreign(void *allocate) {
    if (allocate != NULL) use_heap();
    return NULL;
}

static void run_foreign(void *allocate) {
    size_t before = _mi_current_thread_count();
    pthread_t worker;
    if (pthread_create(&worker, NULL, foreign, allocate) || pthread_join(worker, NULL)) abort();
    if (_mi_current_thread_count() != before) abort();
}

int main(int argc, char **argv) {
    free(NULL);
    // The first workers exit before main uses or frees any of their blocks.
    if (held[0] != NULL) {
        use_heap();
        for (int i = 0; i < WORKERS; ++i) {
            if (*(int *)held[i] != 42) abort();
            free(held[i]);
        }
    }
    if (argc == 1) {
        run_foreign(NULL); // exiting without allocating must not initialize the heap
    } else if (!strcmp(argv[1], "fork")) {
        fork_while_threaded();
        fork_and_allocate(); // the single-threaded child's allocation initializes only the child
        use_heap();
        fork_while_threaded();
        fork_and_allocate(); // the child inherits an already initialized heap
    } else if (!strcmp(argv[1], "realloc")) {
        void *p = realloc(NULL, 64);
        if (p == NULL) abort();
        *(volatile char *)p = 42;
        free(p);
    } else if (!strcmp(argv[1], "aligned")) {
        size_t page = (size_t)sysconf(_SC_PAGESIZE);
        void *p;
        if (posix_memalign(&p, page, 128 * 1024) || (uintptr_t)p % page != 0) abort();
        free(p);
    } else if (!strcmp(argv[1], "keys")) {
        pthread_key_t key;
        while (pthread_key_create(&key, NULL) == 0) {}
        run_foreign(argv);
    } else if (!strcmp(argv[1], "environ")) {
        // An option set after the constructors, before the first allocation, in any case.
        static char *environment[] = {"Mimalloc_verbose=1", NULL};
        environ = environment;
        use_heap();
    } else if (!strcmp(argv[1], "stderr")) {
        flockfile(stderr);
        run_foreign(argv);
        funlockfile(stderr);
    } else {
        abort();
    }
    return 0;
}
