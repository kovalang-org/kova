// A regular file's open can stall too, even when no one holds its lock.
#define _GNU_SOURCE
#include "runtime/object.c"
#include <assert.h>
#include <stdarg.h>

static const char site[] = "regular open";
static int gate[2];
static struct kova_stop *stall;
static bool stall_at_table;
static enum { TABLE_FREE, TABLE_HELD, TABLE_LET_GO } table;
static _Thread_local int late = -1;

int __real_openat(int, const char *, int, ...);
int __wrap_openat(int dir, const char *name, int flags, ...) {
    mode_t mode = 0;
    if (flags & O_CREAT) {
        va_list args;
        va_start(args, flags);
        mode = va_arg(args, mode_t);
        va_end(args);
    }
    if (stall == NULL) return __real_openat(dir, name, flags, mode);
    assert(flags & O_CLOEXEC);
    if (!stall_at_table) {
        kova_stop_cancel(stall, KOVA_CANCELLED, NULL);
        char byte;
        assert(read(gate[1], &byte, 1) == 1); // Only the returned caller can release us.
    }
    assert(strcmp(name, "regular") == 0);
    late = __real_openat(dir, name, flags, mode);
    assert(late >= 3);
    return late;
}

static unsigned acquisitions;
int __real_flock(int, int);
int __wrap_flock(int fd, int op) {
    assert(fd != late); // A claimed open doesn't claim a later flock.
    const int result = __real_flock(fd, op);
    if (result == 0 && (op & LOCK_EX)) acquisitions++;
    return result;
}

int __real_close(int);
int __wrap_close(int fd) {
    int result = __real_close(fd);
    if (fd == late) {
        assert(result == 0);
        late = -1;
        assert(write(gate[1], "x", 1) == 1);
    }
    return result;
}

static void attempt(bool lock, struct kova_stop *stop, bool block) {
#ifdef KOVA_LIBRARY
    kova_library_enter();
#endif
    char name[] = "regular";
    const kova_string path = KOVA_STRING(name, sizeof name - 1);
    stall = block ? stop : NULL;
    int32_t fd;
    if (lock) {
        int result = kova_native_os_file_lock(NULL, stop, &path, 0600, &fd, site);
        assert(result == (block ? KOVA_CANCELLED : 0));
        if (!block) kova_os_file_unlock(NULL, fd, site);
    } else {
        uint8_t read_kind;
        fd = kova_native_os_open(stop, &path, 0, 0, &read_kind, site);
        assert(block ? fd == -KOVA_CANCELLED && read_kind == KOVA_READ_UNCLASSIFIED
                     : fd >= 3 && read_kind == KOVA_READ_SMALL_REGULAR);
        if (!block) kova_os_close(NULL, fd, site);
    }
    if (block) {
        name[0] = 'X';
        if (stall_at_table) __atomic_store_n(&table, TABLE_LET_GO, __ATOMIC_RELEASE);
        else assert(write(gate[0], "x", 1) == 1);
        char byte;
        assert(read(gate[0], &byte, 1) == 1); // Late close, not just a return on stop.
        stall = NULL;
    }
#ifdef KOVA_LIBRARY
    kova_library_leave();
#endif
}

// A thread that holds a runtime lock sends no wake until it unlocks. So neither the caller,
// which wakes the helper, nor the thread that wakes the caller can hold the table's lock.
static void *hold_table(void *unused) {
    (void)unused;
    kova_word_lock_take(&kova_fslocks.lock);
    __atomic_store_n(&table, TABLE_HELD, __ATOMIC_RELEASE);
    while (__atomic_load_n(&table, __ATOMIC_ACQUIRE) != TABLE_LET_GO) usleep(1000);
    kova_word_lock_drop(&kova_fslocks.lock);
    return NULL;
}

// Stop after open and fstat, while the helper is waiting for the inode
// table (lock state 2). The caller returns before any reservation is possible.
static void *cancel_at_table(void *arg) {
    while (__atomic_load_n(&kova_fslocks.lock.state, __ATOMIC_RELAXED) != 2) usleep(1000);
    kova_stop_cancel(arg, KOVA_CANCELLED, NULL);
    return NULL;
}

static void stop_before_reservation(void) {
    struct kova_stop stop = {.until = UINT64_MAX};
    pthread_t holder, thread;
    stall_at_table = true;
    assert(pthread_create(&holder, NULL, hold_table, NULL) == 0);
    while (__atomic_load_n(&table, __ATOMIC_ACQUIRE) != TABLE_HELD) usleep(1000);
    assert(pthread_create(&thread, NULL, cancel_at_table, &stop) == 0);
    attempt(true, &stop, true);
    assert(pthread_join(thread, NULL) == 0);
    assert(pthread_join(holder, NULL) == 0);
    stall_at_table = false;
}

// Hold the same inode until the opener has parked locally. It must then
// submit the already-open descriptor again and wait for the new result.
static void *release(void *arg) {
    for (;;) {
        kova_word_lock_take(&kova_fslocks.lock);
        const bool waiting = kova_fslocks.real_waiters != NULL;
        kova_word_lock_drop(&kova_fslocks.lock);
        if (waiting) break;
        usleep(1000);
    }
    kova_os_file_unlock(NULL, *(int32_t *)arg, site);
    return NULL;
}

static void local_wait(void) {
#ifdef KOVA_LIBRARY
    kova_library_enter();
#endif
    const kova_string path = KOVA_STRING("regular", 7);
    struct kova_stop limit = {.until = kova_sys_monotonic() + 5000000000ull, .due = KOVA_TIMED_OUT};
    int32_t first, second;
    assert(kova_native_os_file_lock(NULL, NULL, &path, 0600, &first, site) == 0);
    const unsigned before = acquisitions;
    pthread_t thread;
    assert(pthread_create(&thread, NULL, release, &first) == 0);
    assert(kova_native_os_file_lock(NULL, &limit, &path, 0600, &second, site) == 0);
    assert(acquisitions == before + 1);
    assert(pthread_join(thread, NULL) == 0);
    kova_os_file_unlock(NULL, second, site);
#ifdef KOVA_LIBRARY
    kova_library_leave();
#endif
}

int main(void) {
    alarm(10);
    kova_start();
    assert(socketpair(AF_UNIX, SOCK_STREAM, 0, gate) == 0);
    int fd = open("regular", O_CREAT | O_WRONLY, 0600);
    assert(fd >= 3 && write(fd, "x", 1) == 1 && close(fd) == 0);
#ifdef KOVA_INTERNAL_IO_EPOLL
    struct kova_group g;
    kova_group_open(&g, NULL, NULL, NULL, true);
    kova_io_open(&g, true, site);
    assert(kova_io_native_active());
#endif
    // Exercise the ordinary open even on kernels with a cached open.
    kova_now_support = KOVA_NOW_REFUSED;
    for (int lock = 0; lock < 2; lock++) {
        struct kova_stop stop = {.until = UINT64_MAX};
        attempt(lock, &stop, true);
        // Report warm costs, never depend on a machine's speed for the comparison.
        struct kova_stop limit = {.until = kova_sys_monotonic() + 10000000000ull, .due = KOVA_TIMED_OUT};
        for (int timed = 0; timed < 2; timed++) {
            struct kova_stop *s = timed ? &limit : NULL;
            attempt(lock, s, false);
            const uint64_t start = kova_sys_monotonic();
            for (int i = 0; i < 200; i++) attempt(lock, s, false);
            printf("%s %s: %.2f us\n", lock ? "free lock" : "open", timed ? "timed" : "plain",
                   (double)(kova_sys_monotonic() - start) / 200000);
        }
    }
    stop_before_reservation();
    local_wait();
#ifdef KOVA_INTERNAL_IO_EPOLL
    kova_group_end(&g);
#endif
    close(gate[0]);
    close(gate[1]);
    return kova_native_status(0);
}
