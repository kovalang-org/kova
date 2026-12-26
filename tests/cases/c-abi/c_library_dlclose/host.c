// Opens the shared library beside this program, calls it from several threads, closes the
// handle before those threads end, and opens it again. A descriptor left open, or an
// allocation LeakSanitizer sees at exit, fails the test. The `.a` on the link line goes unused.
#include <assert.h>
#ifdef _WIN32
#include <windows.h>
#else
#include <dlfcn.h>
#endif
#include <fcntl.h>
#include <pthread.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>
#ifdef EXPECT_RESIDENT
#include <sys/prctl.h>
#endif

#ifdef _WIN32
#define SHARED "unload.dll"
#elif defined(__APPLE__)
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
static bool handle_closed;

static void calls(void) {
    uint64_t sum = 0;
    for (uint64_t i = 0; i < CALLS; i++) sum = add(sum, i);
    assert(sum == (uint64_t)CALLS * (CALLS - 1) / 2);
    assert(tasks(1) == 6);
}

// Calls the library, then waits for the host to close its handle before exiting.
static void *worker(void *arg) {
    calls();
    pthread_mutex_lock(&lock);
    called++;
    pthread_cond_broadcast(&changed);
    while (!handle_closed) pthread_cond_wait(&changed, &lock);
    pthread_mutex_unlock(&lock);
    return arg;
}

// The lowest free descriptor: the same before and after unless one was left open.
static int free_fd(void) {
#ifdef _WIN32
    const int fd = open("NUL", O_RDONLY);
#else
    const int fd = open("/dev/null", O_RDONLY);
#endif
    assert(fd >= 0);
    assert(close(fd) == 0);
    return fd;
}

static void round_trip(const char *path) {
#ifdef _WIN32
    HMODULE lib = LoadLibraryA(path);
    assert(lib != NULL);
    add = (uint64_t (*)(uint64_t, uint64_t))GetProcAddress(lib, "unload_add");
    tasks = (uint32_t (*)(uint32_t))GetProcAddress(lib, "unload_tasks");
#else
    void *lib = dlopen(path, RTLD_NOW | RTLD_LOCAL);
    if (lib == NULL) fprintf(stderr, "%s\n", dlerror());
    assert(lib != NULL);
    add = (uint64_t (*)(uint64_t, uint64_t))dlsym(lib, "unload_add");
    tasks = (uint32_t (*)(uint32_t))dlsym(lib, "unload_tasks");
#endif
    assert(add != NULL && tasks != NULL);
    called = 0;
    handle_closed = false;
    pthread_t workers[WORKERS];
    for (unsigned i = 0; i < WORKERS; i++) assert(pthread_create(&workers[i], NULL, worker, NULL) == 0);
    calls();
    pthread_mutex_lock(&lock);
    while (called < WORKERS) pthread_cond_wait(&changed, &lock);
    pthread_mutex_unlock(&lock);
#ifdef _WIN32
    assert(FreeLibrary(lib));
    assert(GetModuleHandleA(path) == NULL);
#else
    assert(dlclose(lib) == 0);
#ifndef __APPLE__
    void *resident = dlopen(path, RTLD_NOW | RTLD_NOLOAD);
#ifdef EXPECT_RESIDENT
    // The private heap's pthread destructor must remain callable after dlclose.
    assert(resident != NULL);
    assert(dlclose(resident) == 0);
#else
    assert(resident == NULL);
#endif
#endif
#endif
    pthread_mutex_lock(&lock);
    handle_closed = true;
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
#ifdef EXPECT_RESIDENT
    // MIMALLOC_ALLOW_THP=0 must not change the C host's policy.
    const int thp = prctl(PR_GET_THP_DISABLE, 0L, 0L, 0L, 0L);
#endif
    round_trip(path);
#ifdef EXPECT_RESIDENT
    if (thp >= 0) assert(prctl(PR_GET_THP_DISABLE, 0L, 0L, 0L, 0L) == thp);
#endif
    puts("closed the handle before the worker threads ended");
    round_trip(path);
    puts("reopened, called and closed again");
    assert(free_fd() == fd);
    puts("no descriptor left open");
    return 0;
}
