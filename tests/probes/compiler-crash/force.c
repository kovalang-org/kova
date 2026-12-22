// Loaded into the compiler: as it installs the last handler of its crashes, its main thread
// crashes as KOVA_CRASH says. The helpers it starts don't load this.
#define _GNU_SOURCE
#include <errno.h>
#include <pthread.h>
#include <signal.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

static const char *kind;
static void crash(void);

// SIGABRT is the last signal the compiler takes; its runtime takes none of it.
static void installed(int sig, const struct sigaction *now) {
    static bool done;
    if (done || sig != SIGABRT || now == NULL || kind == NULL) return;
    done = true;
    crash();
}

// Under a small stack limit the compiler runs its command in a task, on a thread: one the system
// refuses is a panic of its runtime.
#ifdef __APPLE__
static int new_thread(pthread_t *thread, const pthread_attr_t *attr, void *(*run)(void *), void *arg) {
    if (kind != NULL && !strcmp(kind, "panic")) return EAGAIN;
    return pthread_create(thread, attr, run, arg);
}
static int new_action(int sig, const struct sigaction *now, struct sigaction *before) {
    const int result = sigaction(sig, now, before);
    installed(sig, now);
    return result;
}
__attribute__((used, section("__DATA,__interpose"))) static const void *const interpose[] = {
    (const void *)new_thread, (const void *)pthread_create, (const void *)new_action, (const void *)sigaction};
#else
#include <dlfcn.h>
static int (*new_thread)(pthread_t *, const pthread_attr_t *, void *(*)(void *), void *);
int pthread_create(pthread_t *thread, const pthread_attr_t *attr, void *(*run)(void *), void *arg) {
    if (new_thread == NULL) *(void **)&new_thread = dlsym(RTLD_NEXT, "pthread_create");
    if (kind != NULL && !strcmp(kind, "panic")) return EAGAIN;
    return new_thread(thread, attr, run, arg);
}
int sigaction(int sig, const struct sigaction *now, struct sigaction *before) {
    static int (*next)(int, const struct sigaction *, struct sigaction *);
    if (next == NULL) *(void **)&next = dlsym(RTLD_NEXT, "sigaction");
    const int result = next(sig, now, before);
    installed(sig, now);
    return result;
}
#endif

__attribute__((noinline)) static int deep(int n) {
    volatile char frame[512];
    frame[0] = (char)n;
    return deep(n + 1) + frame[0];
}

static void bad_access(void) {
    *(volatile int *)16 = 1;
}

static _Atomic int racing;

static void *racer(void *arg) {
    racing++;
    while (racing < 8) {
    }
    bad_access();
    (void)arg;
    return NULL;
}

static void crash(void) {
    if (!strcmp(kind, "access")) bad_access();
    if (!strcmp(kind, "bus")) {
        // A page of a mapping past its file's end.
        char name[] = "bus-XXXXXX";
        const int fd = mkstemp(name);
        unlink(name);
        const long page = sysconf(_SC_PAGESIZE);
        if (ftruncate(fd, page) != 0) _exit(90);
        volatile char *p = mmap(NULL, (size_t)page, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
        if (ftruncate(fd, 0) != 0) _exit(91);
        p[0] = 1;
    }
    // SIGILL on x86-64, SIGTRAP on arm64.
    if (!strcmp(kind, "trap")) __builtin_trap();
    if (!strcmp(kind, "divide")) raise(SIGFPE);
    if (!strcmp(kind, "abort")) abort();
    if (!strcmp(kind, "overflow")) deep(0);
    if (!strcmp(kind, "race")) {
        pthread_t thread;
        for (int i = 0; i < 8; i++) pthread_create(&thread, NULL, racer, NULL);
        for (;;) pause();
    }
    if (!strcmp(kind, "wait")) {
        if (write(STDOUT_FILENO, "ready", 5) != 5) _exit(92);
        for (;;) pause();
    }
    if (!strcmp(kind, "busy")) {
        // Always at a page's first use: macOS gives a signal sent then that page's address.
        const size_t page = (size_t)sysconf(_SC_PAGESIZE), len = 512 * page;
        for (int round = 0;; round++) {
            volatile char *p = mmap(NULL, len, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
            if (p == MAP_FAILED) _exit(93);
            for (size_t at = 0; at < len; at += page) p[at] = 1;
            munmap((void *)p, len);
            if (round == 0 && write(STDOUT_FILENO, "ready", 5) != 5) _exit(92);
        }
    }
}

__attribute__((constructor)) static void start(void) {
    kind = getenv("KOVA_CRASH");
    unsetenv("LD_PRELOAD");
    unsetenv("DYLD_INSERT_LIBRARIES");
    // An update of the compiler just as it starts: the link it was run by names another program.
    const char *link = getenv("KOVA_RELINK");
    if (link != NULL && (unlink(link) != 0 || symlink("/bin/sh", link) != 0)) _exit(94);
}
