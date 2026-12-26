// Calls the library's exports, which take no `io` here: each call gets the real one. One host
// thread, then several at once, each with keys of its own in one directory; a call that runs
// tasks has ended every thread of theirs as it returns.
#include <assert.h>
#include <dirent.h>
#include <errno.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#ifdef __APPLE__
#include <mach/mach.h>
#endif

#include "stash.h"

#if __has_feature(thread_sanitizer)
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
    return windows_threads(L"stash.dll");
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
    for (struct dirent *entry; (entry = readdir(dir)) != NULL;) {
        if (entry->d_name[0] != '.') count++;
    }
    assert(closedir(dir) == 0);
    return count;
#endif
}

// A thread just joined can still be ending: allow that, but not a thread the library kept.
static void expect_baseline(unsigned *before) {
    unsigned after = thread_count();
    for (unsigned i = 0; after > *before && i < 100; i++) {
        nanosleep(&(struct timespec){.tv_nsec = 1000000}, NULL);
        after = thread_count();
    }
#if __has_feature(thread_sanitizer) && defined(__APPLE__)
    if (after < *before) *before = after;
#endif
    if (after != *before) fprintf(stderr, "threads: %u before, %u after\n", *before, after);
    assert(after == *before);
}

enum { HOSTS = 8, CALLS = 100 };

static char dir[4096];

// Puts and gets keys of its own, `h<me>-0` to `h<me>-9`, each replaced as it goes.
static void *host(void *arg) {
    const unsigned me = (unsigned)(uintptr_t)arg;
    Stash *s = stash_open(dir, strlen(dir));
    char key[32], value[32];
    uint8_t out[32];
    for (unsigned i = 0; i < CALLS; i++) {
        const int k = snprintf(key, sizeof key, "h%u-%u", me, i % 10);
        const int v = snprintf(value, sizeof value, "value %u", i);
        assert(stash_put(s, key, (size_t)k, (const uint8_t *)value, (size_t)v) == 0);
        assert(stash_get(s, key, (size_t)k, out, sizeof out) == v);
        assert(memcmp(out, value, (size_t)v) == 0);
    }
    stash_close(s);
    return NULL;
}

// The names in `dir`, which it removes with them.
static unsigned remove_all(void) {
    DIR *d = opendir(dir);
    assert(d != NULL);
    unsigned count = 0;
    for (struct dirent *entry; (entry = readdir(d)) != NULL;) {
        if (entry->d_name[0] == '.') continue;
        char path[4200];
        snprintf(path, sizeof path, "%s/%s", dir, entry->d_name);
        assert(unlink(path) == 0);
        count++;
    }
    assert(closedir(d) == 0);
    assert(rmdir(dir) == 0);
    return count;
}

int main(void) {
#if __has_feature(thread_sanitizer) && defined(__APPLE__)
    pthread_t first;
    assert(pthread_create(&first, NULL, nothing, NULL) == 0);
    assert(pthread_join(first, NULL) == 0);
#endif
#ifdef _WIN32
    strcpy(dir, "stashXXXXXX");
#else
    const char *tmp = getenv("TMPDIR");
    snprintf(dir, sizeof dir, "%s/stashXXXXXX", tmp != NULL && tmp[0] != '\0' ? tmp : "/tmp");
#endif
    assert(mkdtemp(dir) != NULL);
    unsigned before = thread_count();
    Stash *s = stash_open(dir, strlen(dir));
    assert(stash_put(s, "a", 1, (const uint8_t *)"hello", 5) == 0);
    uint8_t out[8] = {0};
    assert(stash_get(s, "a", 1, out, sizeof out) == 5 && memcmp(out, "hello", 5) == 0);
    assert(stash_get(s, "b", 1, out, sizeof out) == -1);
    assert(stash_put(s, "no/such/dir", 11, (const uint8_t *)"x", 1) == -1);
    puts("one host thread: put, get, none, and a put that fails");
    assert(stash_fill(s, 12) == 26);
    expect_baseline(&before);
    assert(stash_get(s, "k11", 3, out, sizeof out) == 3 && memcmp(out, "k11", 3) == 0);
    puts("12 tasks on io and 12 on its cpu: all ended as the call returned");
    assert(stash_sizes(s, 12) == 26);
    expect_baseline(&before);
    puts("12 tasks on io, each calling C, which calls the library by name: all ended as the call returned");
    pthread_t hosts[HOSTS];
    for (uintptr_t i = 0; i < HOSTS; i++) assert(pthread_create(&hosts[i], NULL, host, (void *)i) == 0);
    for (unsigned i = 0; i < HOSTS; i++) assert(pthread_join(hosts[i], NULL) == 0);
    expect_baseline(&before);
    puts("8 host threads at once: each value read back as it was put");
    stash_close(s);
    printf("files: %u\n", remove_all());
    return 0;
}
