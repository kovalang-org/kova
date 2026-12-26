#include <assert.h>
#include <dirent.h>
#include <errno.h>
#include <pthread.h>
#include <stdio.h>
#include <time.h>
#ifdef __APPLE__
#include <mach/mach.h>
#endif

#include "scoped_threads.h"

#if __has_feature(thread_sanitizer)
// Make TSan start its own maintenance thread before we measure the baseline. On macOS it can't
// start with TSan, before the Objective-C runtime starts, which then aborts (`objc:
// task_restartable_ranges_register failed`: it must start in a process of one thread): it
// starts at the first thread created, which `main` makes first.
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
    return windows_threads(L"scoped_threads.dll");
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
    for (struct dirent *entry; (entry = readdir(dir)) != NULL; ) {
        if (entry->d_name[0] != '.') count++;
    }
    assert(errno == 0);
    assert(closedir(dir) == 0);
    return count;
#endif
}

static void expect_baseline(unsigned *before) {
    // Linux can clear a joined thread's child TID before unlinking it from
    // /proc/self/task. Allow that bookkeeping to finish, but not an idle pool.
    unsigned after = thread_count();
    for (unsigned i = 0; after > *before && i < 100; i++) {
        nanosleep(&(struct timespec){.tv_nsec = 1000000}, NULL);
        after = thread_count();
    }
#if __has_feature(thread_sanitizer) && defined(__APPLE__)
    // The baseline under TSan on macOS can hold a thread that ends later: the first one, whose
    // kernel thread can outlive its join, or one of the system's. The fewest seen is the baseline.
    if (after < *before) *before = after;
#endif
    if (after != *before) fprintf(stderr, "host threads: %u before, %u after\n", *before, after);
    assert(after == *before);
}

int main(void) {
#if __has_feature(thread_sanitizer) && defined(__APPLE__)
    pthread_t first;
    assert(pthread_create(&first, NULL, nothing, NULL) == 0);
    assert(pthread_join(first, NULL) == 0);
#endif
    unsigned before = thread_count();
#if !__has_feature(thread_sanitizer) && !defined(_WIN32)
    assert(before == 1);
#endif
    assert(run_tasks() == 204);
    expect_baseline(&before);
    assert(run_cpu_tasks() == 81);
    expect_baseline(&before);
    assert(run_nested_tasks() == 204);
    expect_baseline(&before);
#ifndef _WIN32
    // A pthread key destructor in a DLL runs under the loader lock on Windows.
    // It cannot wait for or start a thread there.
    run_tls_tasks();
#endif
    expect_baseline(&before);
    puts("host threads returned to baseline after each call");
    return 0;
}
