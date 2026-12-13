// macOS's thin primitives (`os/sys.h`). Included after the checking heap (`core/checked_heap.h`),
// so what allocates here allocates through it when it is on.
#ifndef KOVA_DARWIN_SYS_H
#define KOVA_DARWIN_SYS_H

KOVA_SYS void kova_sys_address_wait(uint32_t *word, uint32_t expected) {
    os_sync_wait_on_address(word, expected, sizeof *word, OS_SYNC_WAIT_ON_ADDRESS_NONE);
}

// The wait takes a time from now: what is left until `until`, read on `kova_mono`'s clock. Its
// clock (`mach_absolute_time`) stops while the system sleeps and `kova_mono`'s doesn't, so a
// sleep during the wait makes it end that much past `until`.
KOVA_SYS void kova_sys_address_wait_until(uint32_t *word, uint32_t expected, uint64_t until) {
    if (until == UINT64_MAX) {
        kova_sys_address_wait(word, expected);
        return;
    }
    struct timespec now;
    clock_gettime(KOVA_SYS_MONOTONIC, &now);
    const uint64_t at = (uint64_t)now.tv_sec * 1000000000u + (uint64_t)now.tv_nsec;
    if (at >= until) return;
    os_sync_wait_on_address_with_timeout(word, expected, sizeof *word, OS_SYNC_WAIT_ON_ADDRESS_NONE,
                                         OS_CLOCK_MACH_ABSOLUTE_TIME, until - at);
}

// A wake by address reads no memory there. Past one waiter, all: a wait may end with nothing
// changed.
KOVA_SYS void kova_sys_address_wake(uint32_t *word, int n) {
    if (n == 1) os_sync_wake_by_address_any(word, sizeof *word, OS_SYNC_WAKE_BY_ADDRESS_NONE);
    else if (n > 1) os_sync_wake_by_address_all(word, sizeof *word, OS_SYNC_WAKE_BY_ADDRESS_NONE);
}

// A `kqueue`, close-on-exec and nonblocking, holding `event`; -1 with `errno` set. Nothing
// reads one but `kevent` with no time to wait: nonblocking is for the contract's sake.
static int kova_darwin_kqueue(const struct kevent *event) {
    const int kq = kqueue();
    if (kq < 0) return -1;
    (void)fcntl(kq, F_SETFL, O_NONBLOCK);
    if (fcntl(kq, F_SETFD, FD_CLOEXEC) == 0 && kevent(kq, event, 1, NULL, 0, NULL) == 0) return kq;
    const int e = errno;
    close(kq);
    errno = e;
    return -1;
}

// A `kqueue` with one `EVFILT_USER` event, which `poll` finds readable while it is triggered;
// `EV_CLEAR` resets it as `kevent` takes it.
KOVA_SYS int kova_sys_wakeup_new(void) {
    struct kevent ev;
    EV_SET(&ev, 0, EVFILT_USER, EV_ADD | EV_CLEAR, 0, 0, NULL);
    return kova_darwin_kqueue(&ev);
}

// A trigger already pending stays one.
KOVA_SYS void kova_sys_wakeup_post(int fd) {
    struct kevent ev;
    EV_SET(&ev, 0, EVFILT_USER, 0, NOTE_TRIGGER, 0, NULL);
    while (kevent(fd, &ev, 1, NULL, 0, NULL) < 0 && errno == EINTR) {
    }
}

KOVA_SYS void kova_sys_wakeup_drain(int fd) {
    struct kevent ev;
    const struct timespec none = {0, 0};
    while (kevent(fd, NULL, 0, &ev, 1, &none) > 0) {
    }
}

// A `kqueue` with `EVFILT_PROC` and `NOTE_EXIT` for `pid`. The kernel refuses one for a child
// that has already ended (`ESRCH`, its end not yet taken): a triggered `EVFILT_USER` event
// stands in, readable at once. Nothing takes either event, so it stays readable.
KOVA_SYS int kova_sys_process_event(pid_t pid) {
    struct kevent ev;
    EV_SET(&ev, (uintptr_t)pid, EVFILT_PROC, EV_ADD, NOTE_EXIT, 0, NULL);
    const int kq = kova_darwin_kqueue(&ev);
    if (kq >= 0 || errno != ESRCH) return kq;
    EV_SET(&ev, 0, EVFILT_USER, EV_ADD, NOTE_TRIGGER, 0, NULL);
    return kova_darwin_kqueue(&ev);
}

// To the pid, which stays the child's until the runtime takes its end: no event sends one.
KOVA_SYS int kova_sys_process_signal(int event, pid_t pid, int number) {
    (void)event;
    return kill(pid, number);
}

// The kernel's 64-bit number of the thread, which counts up from boot: its low 31 bits.
KOVA_SYS pid_t kova_sys_thread_id(void) {
    uint64_t id = 0;
    pthread_threadid_np(NULL, &id);
    return (pid_t)(id & 0x7fffffff);
}

// macOS has no `pthread_tryjoin_np`. A thread marks itself ended for `pthread_join` after its
// key destructors, then asks the kernel to end it, which frees its stack and takes it out of
// the process's threads: once the kernel no longer knows the thread's 64-bit id (`ESRCH`; ids
// are never reused) it has ended, and the join only frees its `pthread_t`. Any other answer is
// `EBUSY`, and the scope's end joins the thread.
KOVA_SYS int kova_sys_thread_try_join(pthread_t id) {
    uint64_t tid;
    if (pthread_threadid_np(id, &tid) != 0) return EBUSY;
    struct proc_threadinfo info;
    const int saved = errno;
    errno = 0;
    const int n = proc_pidinfo(getpid(), PROC_PIDTHREADID64INFO, tid, &info, sizeof info);
    const bool ended = n <= 0 && errno == ESRCH;
    errno = saved;
    return ended ? pthread_join(id, NULL) : EBUSY;
}

// macOS gives a thread no affinity: the caller counts the CPUs online.
KOVA_SYS size_t kova_sys_affinity_count(pid_t tid) {
    (void)tid;
    return 0;
}

KOVA_SYS void kova_sys_thread_name(const char *name) {
    pthread_setname_np(name);
}

#ifdef KOVA_SYS_OWN_HEAP
KOVA_SYS size_t kova_sys_usable_size(void *p) {
    return kova__mi_usable_size(p);
}
#else
// Under a sanitizer, whose heap is the process's (`prelude.h`): `<malloc/malloc.h>`'s, declared
// here, as its zone's fields would meet the checking heap's names for the C heap's.
size_t malloc_size(const void *p);
KOVA_SYS size_t kova_sys_usable_size(void *p) {
    return malloc_size(p);
}
#endif

KOVA_SYS void kova_sys_drop_pages(void *p, size_t n) {
    (void)mmap(p, n, PROT_READ | PROT_WRITE, MAP_FIXED | MAP_PRIVATE | MAP_ANON, -1, 0);
}

KOVA_SYS void *kova_sys_map_zeroed(size_t n) {
    void *p = mmap(NULL, n, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    return p == MAP_FAILED ? NULL : p;
}

// What Apple's `abort()` does after `_cleanup()`, its flush of every stdio stream (Libc's
// `__abort`). XNU delivers a signal a thread sends itself before `pthread_kill` returns. A GCD
// worker thread, which C may call Kova on, can't send one (`ENOTSUP`; `__abort` lifts that through
// a private call): the process is sent it, which another thread takes, and this one waits. The
// exit is a last fallback that only gives a parent the status a shell shows for `SIGABRT`.
KOVA_SYS void kova_sys_abort(void) {
    struct sigaction dfl = {.sa_handler = SIG_DFL};
    (void)sigaction(SIGABRT, &dfl, NULL);
    sigset_t others;
    sigfillset(&others);
    sigdelset(&others, SIGABRT);
    (void)pthread_sigmask(SIG_SETMASK, &others, NULL);
    (void)pthread_kill(pthread_self(), SIGABRT);
    (void)kill(getpid(), SIGABRT);
    (void)sleep(1);
    _exit(128 + SIGABRT);
}

// No core file. macOS has no piped core handler, nor a flag of a process that keeps a debugger
// out short of `PT_DENY_ATTACH`, which also refuses the user's own: the core limit alone.
KOVA_SYS void kova_sys_test_undumpable(void) {
    const struct rlimit none = {0, 0};
    (void)setrlimit(RLIMIT_CORE, &none);
}

// What start-up does on macOS first (`KOVA_SYS_START`): the open-file limit, 256 by default, as
// high as the system lets a process raise it, `OPEN_MAX`, as Go's runtime does.
static void kova_sys_start(void) {
    struct rlimit files;
    if (getrlimit(RLIMIT_NOFILE, &files) != 0) return;
    const rlim_t most = files.rlim_max < OPEN_MAX ? files.rlim_max : OPEN_MAX;
    if (files.rlim_cur >= most) return;
    files.rlim_cur = most;
    (void)setrlimit(RLIMIT_NOFILE, &files);
}

// `/dev/tty` opens first, which fails where the process has no controlling terminal; then the
// terminal's device, from the process's `e_tdev`, by its name under `/dev/` (`devname_r`:
// `devname`'s buffer is shared by every thread). Where the name doesn't open, as after `su` to
// another user (the device is the login's, mode 0620, while `/dev/tty` opens for anyone), a
// standard stream open read-write on the device is copied. Else the open fails, with the
// name's error: a `/dev/tty` descriptor, which `poll` refuses, would let a read of the
// terminal with a time limit or a stop wait without either.
KOVA_SYS int kova_sys_tty_open(void) {
    int tty;
    do tty = open("/dev/tty", O_RDWR | O_NOCTTY | O_CLOEXEC);
    while (tty < 0 && errno == EINTR);
    if (tty < 0) return -1;
    close(tty);
    struct kinfo_proc p;
    size_t size = sizeof p;
    int name[4] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()};
    char path[64] = "/dev/";
    const int prefix = sizeof "/dev/" - 1;
    if (sysctl(name, 4, &p, &size, NULL, 0) != 0 || size == 0 || p.kp_eproc.e_tdev == NODEV ||
        devname_r(p.kp_eproc.e_tdev, S_IFCHR, path + prefix, sizeof path - prefix) == NULL) {
        errno = ENXIO;
        return -1;
    }
    int fd;
    do fd = open(path, O_RDWR | O_NOCTTY | O_CLOEXEC);
    while (fd < 0 && errno == EINTR);
    if (fd >= 0) return fd;
    const int failure = errno;
    for (int stream = 0; stream < 3; stream++) {
        struct stat st;
        if (fstat(stream, &st) != 0 || !S_ISCHR(st.st_mode) || st.st_rdev != p.kp_eproc.e_tdev) continue;
        const int flags = fcntl(stream, F_GETFL);
        if (flags < 0 || (flags & O_ACCMODE) != O_RDWR) continue;
        fd = fcntl(stream, F_DUPFD_CLOEXEC, 3);
        if (fd >= 0) return fd;
    }
    errno = failure;
    return -1;
}

// `_NSGetExecutablePath` gives the path the program was run by, which may name links: `realpath`
// resolves them.
KOVA_SYS char *kova_sys_executable(void) {
    uint32_t cap = 256;
    char *path = malloc(cap);
    if (path == NULL) return NULL;
    if (_NSGetExecutablePath(path, &cap) != 0) {
        // `cap` is now the size it needs.
        free(path);
        path = malloc(cap);
        if (path == NULL) return NULL;
        if (_NSGetExecutablePath(path, &cap) != 0) {
            free(path);
            errno = ENAMETOOLONG;
            return NULL;
        }
    }
    // Into a buffer of its own, not one `realpath` allocates with the C library's `malloc`,
    // which the checking heap doesn't know.
    char resolved[PATH_MAX];
    const bool found = realpath(path, resolved) != NULL;
    const int e = errno;
    free(path);
    if (!found) {
        errno = e;
        return NULL;
    }
    const size_t n = strlen(resolved) + 1;
    char *copy = malloc(n);
    if (copy != NULL) memcpy(copy, resolved, n);
    return copy;
}

// The `_np` name, which every macOS from 10.15 has. macOS 26 adds `posix_spawn_file_actions_addchdir`
// and deprecates this one from 26, which warns only at a deployment target of 26 or later. The new
// name can't be linked even weakly: a link against an older macOS's SDK, the archive's on a user's
// Mac, finds no such symbol and fails.
KOVA_SYS int kova_sys_spawn_chdir(posix_spawn_file_actions_t *actions, const char *path) {
    return posix_spawn_file_actions_addchdir_np(actions, path);
}

// `/dev/fd/N` opens a copy of the descriptor, as `dup` does: no new offset, no new access mode.
KOVA_SYS const char *kova_sys_fd_dir(void) {
    return NULL;
}

// Close-on-exec set after `pipe`: a child started meanwhile still holds neither end, as
// `posix_spawn` closes every descriptor it isn't given (`POSIX_SPAWN_CLOEXEC_DEFAULT`).
KOVA_SYS int kova_sys_pipe(int ends[2]) {
    if (pipe(ends) != 0) return -1;
    fcntl(ends[0], F_SETFD, FD_CLOEXEC);
    fcntl(ends[1], F_SETFD, FD_CLOEXEC);
    return 0;
}

// macOS has no file that a seal makes read-only: the caller's own way, a temporary file
// removed once open, is the one.
KOVA_SYS int kova_sys_anon_file(void) {
    errno = ENOTSUP;
    return -1;
}

KOVA_SYS void kova_sys_anon_file_seal(int fd) {
    (void)fd;
}

// The listener's `SO_NOSIGPIPE` carries over; set again here, so no write raises `SIGPIPE` in a
// host that doesn't ignore it.
KOVA_SYS int kova_sys_accept(int fd) {
    const int c = accept(fd, NULL, NULL);
    if (c < 0) return -1;
    const int one = 1;
    fcntl(c, F_SETFD, FD_CLOEXEC);
    fcntl(c, F_SETFL, O_NONBLOCK);
    setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
    return c;
}

// The thread state's accessors, which strip a pointer's signature where the processor signs
// them (arm64e).
KOVA_SYS void kova_sys_fault_registers(const void *context, uintptr_t *ip, uintptr_t *sp, uintptr_t *fp) {
    const ucontext_t *uc = context;
#if defined(__aarch64__)
    *ip = (uintptr_t)__darwin_arm_thread_state64_get_pc(uc->uc_mcontext->__ss);
    *sp = (uintptr_t)__darwin_arm_thread_state64_get_sp(uc->uc_mcontext->__ss);
    *fp = (uintptr_t)__darwin_arm_thread_state64_get_fp(uc->uc_mcontext->__ss);
#elif defined(__x86_64__)
    *ip = (uintptr_t)uc->uc_mcontext->__ss.__rip;
    *sp = (uintptr_t)uc->uc_mcontext->__ss.__rsp;
    *fp = (uintptr_t)uc->uc_mcontext->__ss.__rbp;
#else
#error "kova_sys_fault_registers: no register layout for this processor"
#endif
}

#if defined(__aarch64__)
KOVA_SYS uintptr_t kova_sys_fault_link(const void *context) {
    const ucontext_t *uc = context;
    return (uintptr_t)__darwin_arm_thread_state64_get_lr(uc->uc_mcontext->__ss);
}
#endif

// Every thread's, the main one's too: the high end of its stack.
KOVA_SYS uintptr_t kova_sys_stack_top(void) {
    return (uintptr_t)pthread_get_stackaddr_np(pthread_self());
}

// A copy by the kernel, which fails where `p` can't be read.
KOVA_SYS bool kova_sys_readable(uintptr_t p) {
    char byte;
    vm_size_t n = 0;
    return vm_read_overwrite(mach_task_self(), (vm_address_t)p, 1, (vm_address_t)&byte, &n) == KERN_SUCCESS && n == 1;
}

// The call's -1 with `errno` set to `e`.
static int kova_darwin_refuse(int e) {
    errno = e;
    return -1;
}

static bool kova_darwin_slash(const char *path) {
    const size_t n = strlen(path);
    return n > 0 && path[n - 1] == '/';
}

// macOS 15 can lose the trailing slash when following a link. Check the result of the
// lookup itself so even a caller distinguishing ENOTDIR from an existing file sees it.
KOVA_SYS int kova_sys_stat(const char *path, struct stat *st) {
    if (stat(path, st) != 0) return -1;
    return !S_ISDIR(st->st_mode) && kova_darwin_slash(path) ? kova_darwin_refuse(ENOTDIR) : 0;
}

// Appending `.` instead would require search permission on the directory whose
// permissions we may be about to restore.
static bool kova_darwin_check_slash(const char *path) {
    struct stat st;
    return !kova_darwin_slash(path) || kova_sys_stat(path, &st) == 0;
}

// libc's realpath can cancel a file with a following `..`, even inside a link's target.
// Ask the kernel for the full path in one lookup. Where the file system can't give it,
// check the original walk before letting libc simplify it.
KOVA_SYS char *kova_sys_realpath(const char *path) {
    if (!kova_darwin_check_slash(path)) return NULL;
    struct attrlist attrs = {.bitmapcount = ATTR_BIT_MAP_COUNT, .commonattr = ATTR_CMN_FULLPATH};
    struct {
        uint32_t size;
        attrreference_t ref;
        char name[PATH_MAX];
    } result;
    if (getattrlist(path, &attrs, &result, sizeof result, FSOPT_REPORT_FULLSIZE) == 0) {
        const size_t n = result.ref.attr_length; // includes the NUL
        if (result.size <= sizeof result && result.ref.attr_dataoffset == sizeof result.ref &&
            n > 1 && n <= sizeof result.name && result.name[0] == '/' && result.name[n - 1] == 0) {
            char *copy = malloc(n);
            if (copy != NULL) memcpy(copy, result.name, n);
            return copy;
        }
    } else if (errno != ENOTSUP && errno != EINVAL) return NULL;
    struct stat st;
    return kova_sys_stat(path, &st) == 0 ? realpath(path, NULL) : NULL;
}

KOVA_SYS int kova_sys_chmod(const char *path, mode_t mode) {
    return kova_darwin_check_slash(path) ? chmod(path, mode) : -1;
}

KOVA_SYS int kova_sys_set_mtime(const char *path, const struct timespec *times) {
    return kova_darwin_check_slash(path) ? utimensat(AT_FDCWD, path, times, 0) : -1;
}

// `KOVA_SYS_OPEN`: an `O_CREAT` open never reaches the system with a slash after the path's last
// name, a link's target's included: Linux's `EISDIR` once the directory above that name can be
// searched, else that directory's failure. macOS gives `ENOTDIR` or `ENOENT` there, and before
// macOS 26 follows a link to nothing and makes the file. So the links at the end are followed
// here, each open with `O_NOFOLLOW` (`ELOOP` at a link), each target read just after, as far as
// `MAXSYMLINKS`: a link changed meanwhile is followed as it is then, and a slash it has is
// always seen before any open. `O_EXCL` follows no link at the end. Without `O_CREAT`,
// require the directory at open time, even through a link.
KOVA_SYS int kova_sys_open(const char *path, int flags, mode_t mode) {
    if ((flags & O_CREAT) == 0) return open(path, flags | (kova_darwin_slash(path) ? O_DIRECTORY : 0), mode);
    char p[PATH_MAX];
    size_t n = strlen(path);
    if (n >= sizeof p) return open(path, flags, mode);
    memcpy(p, path, n + 1);
    for (int links = 0;; links++) {
        size_t end = n;
        while (end > 0 && p[end - 1] == '/') end--;
        size_t start = end;
        while (start > 0 && p[start - 1] != '/') start--;
        if (end < n && start < end) {
            struct stat st;
            memcpy(p + start, ".", 2);
            return stat(p, &st) == 0 ? kova_darwin_refuse(EISDIR) : -1;
        }
        if ((flags & O_EXCL) != 0) return open(p, flags, mode);
        const int fd = open(p, flags | O_NOFOLLOW, mode);
        if (fd >= 0 || errno != ELOOP) return fd;
        // `ELOOP`: a link at the end, or too many on the way to it, which `readlink` meets too.
        if (links == MAXSYMLINKS) return -1;
        char target[PATH_MAX];
        const ssize_t len = readlink(p, target, sizeof target);
        if (len < 0) return kova_darwin_refuse(errno == EINVAL ? ELOOP : errno);  // EINVAL: no link
        if (len == 0) return kova_darwin_refuse(ENOENT);
        if ((size_t)len >= sizeof target) return kova_darwin_refuse(ENAMETOOLONG);
        if (target[0] == '/') start = 0;
        if (start + (size_t)len >= sizeof p) return kova_darwin_refuse(ENAMETOOLONG);
        memcpy(p + start, target, (size_t)len);
        n = start + (size_t)len;
        p[n] = 0;
    }
}

// `path` without the slashes after its last name, copied into `out` of `PATH_MAX` bytes:
// `out`, or NULL where no slash follows the name, the path is the root or is too long for
// `out` (a call on it then fails as such). Without the slash, macOS's calls never follow a
// link at the last name, as Linux's don't with it. For `KOVA_SYS_MKDIR` and its siblings
// (`os/sys.h`).
static const char *kova_darwin_unslashed(const char *path, char *out) {
    size_t n = strlen(path);
    if (n == 0 || path[n - 1] != '/') return NULL;
    while (n > 0 && path[n - 1] == '/') n--;
    if (n == 0 || n >= PATH_MAX) return NULL;
    memcpy(out, path, n);
    out[n] = 0;
    return out;
}

// The `st_mode` of what has the last name `bare`, a link itself, or 0 where nothing has it
// or `lstat` fails.
static int kova_darwin_mode(const char *bare) {
    struct stat st;
    return lstat(bare, &st) == 0 ? (int)st.st_mode : 0;
}

KOVA_SYS int kova_sys_mkdir(const char *path, mode_t mode) {
    char bare[PATH_MAX];
    const char *b = kova_darwin_unslashed(path, bare);
    return mkdir(b != NULL ? b : path, mode);
}

KOVA_SYS int kova_sys_symlink(const char *target, const char *path) {
    if (target[0] == 0) return kova_darwin_refuse(ENOENT);
    char bare[PATH_MAX];
    const char *b = kova_darwin_unslashed(path, bare);
    return b != NULL && kova_darwin_mode(b) != 0 ? kova_darwin_refuse(EEXIST) : symlink(target, path);
}

KOVA_SYS int kova_sys_unlink(const char *path) {
    size_t n = strlen(path);
    while (n > 1 && path[n - 1] == '/') n--;
    if (n >= 2 && path[n - 1] == '.' && path[n - 2] == '.' && (n == 2 || path[n - 3] == '/'))
        return kova_darwin_refuse(ENOTEMPTY);
    // Followed by a slash: a directory, removed by `rmdir`, which refuses a link without it.
    char bare[PATH_MAX];
    const char *b = kova_darwin_unslashed(path, bare);
    return b != NULL ? rmdir(b) : unlink(path);
}

KOVA_SYS int kova_sys_rename(const char *from, const char *to) {
    char bare_from[PATH_MAX];
    char bare_to[PATH_MAX];
    const char *a = kova_darwin_unslashed(from, bare_from);
    const char *b = kova_darwin_unslashed(to, bare_to);
    if (a == NULL && b == NULL) return rename(from, to);
    // Followed by a slash, either name: only a directory moves, onto nothing or a directory,
    // which macOS's `rename` checks of `to` itself once neither has the slash.
    const char *source = a != NULL ? a : from;
    const int m = kova_darwin_mode(source);
    if (m != 0 && !S_ISDIR(m)) return kova_darwin_refuse(ENOTDIR);
    return rename(source, b != NULL ? b : to);
}

// macOS's `fsync` leaves the bytes in the drive's cache; `F_FULLFSYNC` writes them out.
KOVA_SYS bool kova_sys_drive_flush(int fd) {
    int r;
    do r = fcntl(fd, F_FULLFSYNC);
    while (r < 0 && errno == EINTR);
    return r == 0;
}

#endif
