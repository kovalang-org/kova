#include "c.h"

#include <dlfcn.h>
#include <errno.h>
#include <pthread.h>
#include <signal.h>
#include <stdlib.h>
#include <sys/mman.h>
#include <sys/wait.h>
#include <unistd.h>
#ifdef __APPLE__
#include <libkern/OSCacheControl.h>
#endif

const char *pilot_target(void) {
#if defined(__APPLE__) && defined(__aarch64__)
    return "macos-arm64";
#elif defined(__linux__) && defined(__aarch64__)
    return "linux-arm64";
#elif defined(__linux__) && defined(__x86_64__)
    return "linux-x86_64";
#else
#error Unsupported ship fixture target
#endif
}

pilot_code *pilot_code_open(const uint8_t *bytes, size_t len) {
    const size_t page = (size_t)getpagesize();
    if (len == 0 || len > page) return NULL;
#ifdef __APPLE__
    void *p = mmap(NULL, page, PROT_READ | PROT_WRITE | PROT_EXEC, MAP_PRIVATE | MAP_ANON | MAP_JIT, -1, 0);
#else
    void *p = mmap(NULL, page, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
#endif
    if (p == MAP_FAILED) return NULL;
#ifdef __APPLE__
    // Enable writes and restore execute mode on this same thread, without
    // calling Kova or making any early returns in between.
    pthread_jit_write_protect_np(0);
#endif
    __builtin_memcpy(p, bytes, len);
#ifdef __APPLE__
    sys_icache_invalidate(p, len);
    pthread_jit_write_protect_np(1);
#else
    __builtin___clear_cache(p, (char *)p + len);
    if (mprotect(p, page, PROT_READ | PROT_EXEC)) {
        if (munmap(p, page)) abort();
        return NULL;
    }
#endif
    return p;
}

int pilot_code_close(pilot_code *code) {
    return munmap(code, (size_t)getpagesize());
}

pilot_library *pilot_library_open(void) {
    return dlopen(NULL, RTLD_NOW);
}

int pilot_library_close(pilot_library *library) {
    return dlclose(library);
}

int pilot_call(pilot_code *code, pilot_library *library, const char *symbol,
               int (*callback)(int), int value, int *out) {
    int (*unary)(int) = (int (*)(int))dlsym(library, symbol);
    if (!unary) return 1;
    const int leaf = ((int (*)(void))(void *)code)();
    *out = callback(unary(value) + leaf);
    return 0;
}

// Child-only state. The handler touches no Kova state, allocator, or lock.
static volatile sig_atomic_t seen;

static void on_signal(int sig) {
    seen = sig;
}

static void signal_child(int fatal) {
    struct sigaction action = { .sa_handler = on_signal };
    sigset_t set;
    if (sigemptyset(&set) || sigaddset(&set, SIGUSR1) ||
        sigemptyset(&action.sa_mask) || sigaction(SIGUSR1, &action, NULL) ||
        sigprocmask(SIG_UNBLOCK, &set, NULL) || raise(SIGUSR1) || seen != SIGUSR1)
        _exit(125);
    if (!fatal) _exit(0);
    action.sa_handler = SIG_DFL;
    if (!sigaction(SIGUSR1, &action, NULL)) raise(SIGUSR1);
    _exit(125);
}

int pilot_fork_signal(int fatal) {
    // The child inherits this thread's mask, not the other threads. Do not
    // allow inherited runtime handlers to run there before _exit.
    sigset_t all, before;
    if (sigfillset(&all) || pthread_sigmask(SIG_BLOCK, &all, &before)) return -1;
    const pid_t pid = fork();
    if (pid == 0) signal_child(fatal);
    const int restored = pthread_sigmask(SIG_SETMASK, &before, NULL);
    if (pid < 0) return -1;
    int status;
    pid_t got;
    do {
        got = waitpid(pid, &status, 0);
    } while (got < 0 && errno == EINTR);
    if (got != pid || restored) return -1;
    if (WIFEXITED(status) && WEXITSTATUS(status) == 0) return 0;
    if (WIFSIGNALED(status) && WTERMSIG(status) == SIGUSR1) return 1;
    return -1;
}

void pilot_fault(const uint8_t *stale) {
    (void)*(const volatile uint8_t *)stale;
}
