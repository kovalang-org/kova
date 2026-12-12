// Loads the shared library beside this program, calls it from several threads, unloads it while
// those threads still live, and loads it again: no call leaves anything of the library's behind,
// a thread's end runs none of its code, and a descriptor or an allocation left over would show
// (the latter in LeakSanitizer's report at exit). The `.a` on the link line goes unused.
#include <assert.h>
#include <dlfcn.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

#ifdef __APPLE__
#define SHARED "libunload.dylib"
#else
#define SHARED "libunload.so"
#endif

enum { WORKERS = 4, CALLS = 1000 };

static uint64_t (*add)(uint64_t, uint64_t);
static uint32_t (*tasks)(uint32_t);

static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t changed = PTHREAD_COND_INITIALIZER;
static unsigned called;
static bool unloaded;

static void calls(void) {
    uint64_t sum = 0;
    for (uint64_t i = 0; i < CALLS; i++) sum = add(sum, i);
    assert(sum == (uint64_t)CALLS * (CALLS - 1) / 2);
    assert(tasks(1) == 6);
}

// Calls the library, then lives on until it is unloaded, so its end comes after.
static void *worker(void *arg) {
    calls();
    pthread_mutex_lock(&lock);
    called++;
    pthread_cond_broadcast(&changed);
    while (!unloaded) pthread_cond_wait(&changed, &lock);
    pthread_mutex_unlock(&lock);
    return arg;
}

// The lowest free descriptor: the same before and after unless one was left open.
static int free_fd(void) {
    const int fd = open("/dev/null", O_RDONLY);
    assert(fd >= 0);
    assert(close(fd) == 0);
    return fd;
}

static void round_trip(const char *path) {
    void *lib = dlopen(path, RTLD_NOW | RTLD_LOCAL);
    if (lib == NULL) fprintf(stderr, "%s\n", dlerror());
    assert(lib != NULL);
    add = (uint64_t (*)(uint64_t, uint64_t))dlsym(lib, "unload_add");
    tasks = (uint32_t (*)(uint32_t))dlsym(lib, "unload_tasks");
    assert(add != NULL && tasks != NULL);
    called = 0;
    unloaded = false;
    pthread_t workers[WORKERS];
    for (unsigned i = 0; i < WORKERS; i++) assert(pthread_create(&workers[i], NULL, worker, NULL) == 0);
    calls();
    pthread_mutex_lock(&lock);
    while (called < WORKERS) pthread_cond_wait(&changed, &lock);
    pthread_mutex_unlock(&lock);
    assert(dlclose(lib) == 0);
#ifndef __APPLE__
    // Unloaded, so the threads' ends below run without it. macOS never unloads a library that
    // has thread-local variables, as this one has.
    assert(dlopen(path, RTLD_NOW | RTLD_NOLOAD) == NULL);
#endif
    pthread_mutex_lock(&lock);
    unloaded = true;
    pthread_cond_broadcast(&changed);
    pthread_mutex_unlock(&lock);
    for (unsigned i = 0; i < WORKERS; i++) assert(pthread_join(workers[i], NULL) == 0);
}

int main(int argc, char **argv) {
    assert(argc >= 1);
    // The library is written beside this program.
    char path[4096];
    const char *slash = strrchr(argv[0], '/');
    const size_t dir = slash == NULL ? 0 : (size_t)(slash - argv[0]) + 1;
    assert(dir + sizeof SHARED <= sizeof path);
    memcpy(path, argv[0], dir);
    memcpy(path + dir, SHARED, sizeof SHARED);
    const int fd = free_fd();
    round_trip(path);
    puts("unloaded after calls from 5 threads, which ended after it");
    round_trip(path);
    puts("loaded again, called and unloaded again");
    assert(free_fd() == fd);
    puts("no descriptor left open");
    return 0;
}
