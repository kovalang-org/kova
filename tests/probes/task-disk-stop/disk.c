// Run with a real group so a build with epoll actually parks on the dispatcher.
#define _GNU_SOURCE
#include "runtime/object.c"
#include <assert.h>

static const char site[] = "disk wait";
#define MS 1000000ull

static struct kova_stop deadline(unsigned ms) {
    return (struct kova_stop){.until = kova_sys_monotonic() + ms * MS, .due = KOVA_TIMED_OUT};
}

// A helper may stall here past its caller's return. The open descriptor
// must not be visible to the next operation on a closed standard stream.
int __real_fstat(int, struct stat *);
int __wrap_fstat(int fd, struct stat *st) {
    assert(fd >= 3 && fcntl(fd, F_GETFD) == FD_CLOEXEC);
    return __real_fstat(fd, st);
}

// An immediate retry of our own lock must not even reach flock: on a
// filesystem with process-wide locks it could succeed and undo the hold.
static bool held;
#ifdef KOVA_LIBRARY
static struct kova_stop *interrupt;
#else
static int inherited = -1;
#endif
int __real_flock(int, int);
int __wrap_flock(int fd, int op) {
    assert(!held || op == LOCK_UN);
    assert(fcntl(fd, F_GETFD) == FD_CLOEXEC);
#ifdef KOVA_LIBRARY
    if (interrupt != NULL) {
        assert(op == (LOCK_EX | LOCK_NB));
        kova_stop_cancel(interrupt, KOVA_CANCELLED, NULL);
        interrupt = NULL;
        errno = EINTR;
        return -1;
    }
#else
    assert(op != (LOCK_EX | LOCK_NB));
    // Retain a copy as a fork would. A late acquisition must explicitly
    // unlock: closing only the helper's descriptor would block our retry.
    if (op == LOCK_EX && inherited < 0) {
        inherited = fcntl(fd, F_DUPFD, 3);
        assert(inherited >= 0);
    }
#endif
    return __real_flock(fd, op);
}

static void locks(bool timeout) {
    const kova_string path = KOVA_STRING("lock", 4);
    int32_t fd;
#ifdef KOVA_LIBRARY
    if (timeout) {
        // An interrupted try must not retry past a stop, even if the file is free.
        const kova_string free_path = KOVA_STRING("free", 4);
        struct kova_stop stop = deadline(1000);
        interrupt = &stop;
        assert(kova_native_os_file_lock(NULL, &stop, &free_path, 0600, &fd, site) == KOVA_CANCELLED);
    }
#endif
    if (timeout) {
        struct kova_stop short_wait = deadline(50);
        assert(kova_native_os_file_lock(NULL, &short_wait, &path, 0600, &fd, site) == KOVA_TIMED_OUT);
#ifdef KOVA_LIBRARY
        kova_library_leave();
        kova_library_enter();
#endif
        printf("timeout %llu\n", (unsigned long long)kova_sys_monotonic());
        fflush(stdout);
    }
    struct kova_stop wait = deadline(1000);
    assert(kova_native_os_file_lock(NULL, &wait, &path, 0600, &fd, site) == 0);
    printf("locked %llu\n", (unsigned long long)kova_sys_monotonic());
    held = true;
    struct kova_stop once = deadline(0);
    int32_t second;
    assert(kova_native_os_file_lock(NULL, &once, &path, 0600, &second, site) == KOVA_TIMED_OUT);
    held = false;
    usleep(10000);
    kova_os_file_unlock(NULL, fd, site);
#ifndef KOVA_LIBRARY
    assert(close(inherited) == 0);
#endif
}

static void fifo(void) {
    const kova_string path = KOVA_STRING("fifo", 4);
    assert(mkfifo("fifo", 0600) == 0);
    uint8_t read_kind;
    struct kova_stop stop = deadline(50);
    assert(kova_native_os_open(&stop, &path, 0, 0, &read_kind, site) == -KOVA_TIMED_OUT);
    assert(read_kind == KOVA_READ_UNCLASSIFIED && kova_sys_monotonic() < stop.until + 950 * MS);
    // Supply the missing peer. POLLERR means the late reader closed.
    const int peer = open("fifo", O_WRONLY);
    assert(peer >= 0);
    struct pollfd p = {.fd = peer};
    assert(poll(&p, 1, 2000) == 1 && (p.revents & POLLERR));
    close(peer);
    assert(unlink("fifo") == 0);
}

// Stop mid-listing, with a name already copied. The caller must be able
// to drop the walk and its entire group before we let readdir finish.
static bool stall, fail_read;
static int resume_read[2];
struct dirent *__real_readdir(DIR *);
struct dirent *__wrap_readdir(DIR *dir) {
    static bool seen;
    assert(dirfd(dir) >= 3 && fcntl(dirfd(dir), F_GETFD) == FD_CLOEXEC);
    if (stall && seen) {
        char byte;
        assert(read(resume_read[0], &byte, 1) == 1);
        stall = false;
        if (fail_read) {
            errno = EIO;
            return NULL;
        }
        errno = 0;
    }
    struct dirent *entry = __real_readdir(dir);
    if (stall && entry != NULL && entry->d_name[0] != '.') seen = true;
    return entry;
}

static void snapshot(bool child) {
    assert(kova_process_pipe(resume_read) == 0);
    const kova_string root = KOVA_STRING("tree", 4);
    void *state = NULL;
    kova_string path = {0};
    uint8_t kind;
    size_t depth;
    if (child) {
        assert(kova_native_os_walk_open(NULL, NULL, &root, &state, site) == 0);
        assert(kova_os_walk_next(&state, NULL, NULL, &path, &kind, &depth, site) == 0 && kind == 2);
        kova_drop_string(&path);
        path = (kova_string){0};
    }
    stall = true;
    fail_read = child;
    struct kova_stop stop = deadline(100);
    const uint8_t result = child ? kova_os_walk_next(&state, NULL, &stop, &path, &kind, &depth, site)
                                 : kova_native_os_walk_open(NULL, &stop, &root, &state, site);
    assert(result == KOVA_TIMED_OUT && state == NULL && path.len == 0);
    assert(kova_sys_monotonic() < stop.until + 900 * MS);
}

static size_t live(const char *name) {
    pthread_mutex_lock(&kova_heap_lock);
    const size_t n = kova_heap_site_of(name)->live;
    pthread_mutex_unlock(&kova_heap_lock);
    return n;
}

static void finish_snapshot(void) {
    assert(live(kova_heap_snapshot_site) >= 2);
#ifndef KOVA_LIBRARY
    assert(kova_heap_check_end()); // An exit while the abandoned read is stalled.
#endif
    assert(write(resume_read[1], "x", 1) == 1);
#ifndef KOVA_LIBRARY
    while (live(site) || live(kova_heap_snapshot_site)) usleep(1000);
#else
    kova_library_leave();
#endif
    close(resume_read[0]);
    close(resume_read[1]);
}

static int descriptors(void) {
    DIR *fds = opendir("/proc/self/fd");
    assert(fds != NULL);
    int count = 0;
    while (__real_readdir(fds)) count++;
    closedir(fds);
    return count;
}

int main(int argc, char **argv) {
    assert(argc == 2);
    kova_start_checked();
    close(0); // Leave a standard descriptor available to openat.
    const int before = descriptors();
    const bool walk = strcmp(argv[1], "root") == 0 || strcmp(argv[1], "child") == 0;
#ifdef KOVA_LIBRARY
    kova_library_enter();
#elif defined(KOVA_INTERNAL_IO_EPOLL)
    struct kova_group g;
    kova_group_open(&g, NULL, NULL, NULL, true);
    kova_io_open(&g, true, site);
    assert(kova_io_native_active());
    // Model a pool with one slot left. Once the child stalls there is no
    // helper available to close the parent on cancellation.
    if (walk) kova_native.threads = kova_native.running = kova_native_threads - 1;
#endif
    if (walk) snapshot(strcmp(argv[1], "child") == 0);
    else if (strcmp(argv[1], "fifo") == 0) fifo();
    else locks(strcmp(argv[1], "timeout") == 0);
#ifdef KOVA_INTERNAL_IO_EPOLL
    kova_group_end(&g);
#endif
    kova_waiter_close();
    if (walk) finish_snapshot();
#ifdef KOVA_LIBRARY
    else kova_library_leave();
#endif
    assert(descriptors() == before);
    return kova_native_status(0);
}
