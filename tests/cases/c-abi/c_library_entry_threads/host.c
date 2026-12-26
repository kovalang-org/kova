#include <assert.h>
#include <dirent.h>
#include <errno.h>
#include <pthread.h>
#include <stdio.h>
#ifndef _WIN32
#include <sys/wait.h>
#endif
#include <time.h>
#include <unistd.h>
#ifdef __APPLE__
#include <mach/mach.h>
#endif

#include "entry_threads.h"

#if __has_feature(thread_sanitizer)
// Make TSan start its own maintenance thread before the baseline is counted. On macOS it can't
// start with TSan, before the Objective-C runtime starts: it starts at the first thread
// created, which `main` makes first.
#ifdef __APPLE__
const char *__tsan_default_options(void) {
    return "atexit_sleep_ms=0";
}

static void *nothing(void *arg) {
    return arg;
}
#else
const char *__tsan_default_options(void) {
    return "force_background_thread=1:atexit_sleep_ms=0";
}
#endif
#endif

#ifdef _WIN32
#include "windows_host.h"
#endif

static unsigned thread_count(void) {
#ifdef _WIN32
    return windows_threads(L"entry_threads.dll");
#elif defined(__APPLE__)
    thread_act_array_t threads;
    mach_msg_type_number_t count;
    assert(task_threads(mach_task_self(), &threads, &count) == KERN_SUCCESS);
    for (mach_msg_type_number_t i = 0; i < count; i++) mach_port_deallocate(mach_task_self(), threads[i]);
    vm_deallocate(mach_task_self(), (vm_address_t)threads, count * sizeof *threads);
    return count;
#else
    DIR *dir = opendir("/proc/self/task");
    assert(dir != NULL);
    unsigned count = 0;
    errno = 0;
    for (struct dirent *entry; (entry = readdir(dir)) != NULL;) {
        if (entry->d_name[0] != '.') count++;
    }
    assert(errno == 0);
    assert(closedir(dir) == 0);
    return count;
#endif
}

// Linux can clear a joined thread's child TID before unlinking it from /proc/self/task, and a
// host thread just joined can still be ending: allow that, but not a thread the library kept.
static void expect_baseline(unsigned *before) {
    unsigned after = thread_count();
    for (unsigned i = 0; after > *before && i < 100; i++) {
        nanosleep(&(struct timespec){.tv_nsec = 1000000}, NULL);
        after = thread_count();
    }
#if __has_feature(thread_sanitizer) && defined(__APPLE__)
    // Under TSan on macOS the baseline can hold a thread that ends later: the fewest seen is it.
    if (after < *before) *before = after;
#endif
    if (after != *before) fprintf(stderr, "threads: %u before, %u after\n", *before, after);
    assert(after == *before);
}

enum { HOSTS = 8, CALLS = 20000, EVERY = 2500 };

static uint32_t squares(uint32_t n) {
    uint32_t total = 0;
    for (uint32_t i = 0; i < 4; i++) total += (n + i) * (n + i);
    return total;
}

// Calls that start no thread, with every so often one that starts four and joins them: each
// call on a host thread reuses what the one before it left there, the same either way.
static void *host(void *arg) {
    const uintptr_t me = (uintptr_t)arg;
    uint64_t sum = 0;
    for (uint64_t i = 0; i < CALLS; i++) {
        sum = entry_threads_add(sum, i);
        if (i % EVERY == 0) assert(entry_threads_squares((uint32_t)(me + i)) == squares((uint32_t)(me + i)));
    }
    assert(sum == (uint64_t)CALLS * (CALLS - 1) / 2);
    return NULL;
}

// One call that starts threads between two that start none, on a thread of its own.
static void *short_host(void *arg) {
    const uint32_t n = (uint32_t)(uintptr_t)arg;
    assert(entry_threads_add(n, 1) == n + 1);
    assert(entry_threads_squares(n) == squares(n));
    assert(entry_threads_add(n, 2) == n + 2);
    return NULL;
}

int main(void) {
#if __has_feature(thread_sanitizer) && defined(__APPLE__)
    pthread_t first;
    assert(pthread_create(&first, NULL, nothing, NULL) == 0);
    assert(pthread_join(first, NULL) == 0);
#endif
    unsigned before = thread_count();
    // One host thread: a call that starts threads has joined them as it returns.
    assert(entry_threads_squares(1) == 30);
    expect_baseline(&before);
    host(NULL);
    expect_baseline(&before);
    puts("one host thread: every call's threads joined as it returned");
    // Several host threads at once, each with calls of its own.
    pthread_t hosts[HOSTS];
    for (uintptr_t i = 0; i < HOSTS; i++) assert(pthread_create(&hosts[i], NULL, host, (void *)(i * 100)) == 0);
    for (unsigned i = 0; i < HOSTS; i++) assert(pthread_join(hosts[i], NULL) == 0);
    expect_baseline(&before);
    puts("8 host threads at once: every call's threads joined");
    // Host threads one after another: a new one can reuse an ended one's memory.
    for (uintptr_t i = 0; i < 50; i++) {
        pthread_t t;
        assert(pthread_create(&t, NULL, short_host, (void *)i) == 0);
        assert(pthread_join(t, NULL) == 0);
    }
    expect_baseline(&before);
    puts("50 host threads one after another: each call as on a new thread");
#ifndef _WIN32
    // fork() between calls: the child calls on the thread that forked and on a new one.
    assert(entry_threads_squares(3) == squares(3));
    fflush(stdout);
    const pid_t child = fork();
    assert(child >= 0);
    if (child == 0) {
        short_host((void *)5);
        pthread_t t;
        if (pthread_create(&t, NULL, short_host, (void *)6) != 0 || pthread_join(t, NULL) != 0) _exit(2);
        _exit(0);
    }
    int status;
    assert(waitpid(child, &status, 0) == child);
    assert(WIFEXITED(status) && WEXITSTATUS(status) == 0);
    assert(entry_threads_squares(4) == squares(4));
    puts("fork() between calls: the child's calls and the parent's after it");
#endif
    return 0;
}
