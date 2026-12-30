// Linux's thin primitives (`os/sys.h`, `os/posix/sys.h`). Included after the checking heap
// (`core/checked_heap.h`), so what allocates here allocates through it when it is on.
#ifndef KOVA_LINUX_SYS_H
#define KOVA_LINUX_SYS_H

KOVA_SYS void kova_sys_address_wait(uint32_t *word, uint32_t expected) {
    syscall(SYS_futex, word, FUTEX_WAIT_PRIVATE, expected, NULL, NULL, 0);
}

// An absolute deadline on the monotonic clock: time spent before the kernel entry counts.
KOVA_SYS void kova_sys_address_wait_until(uint32_t *word, uint32_t expected, uint64_t until) {
    const struct timespec due = { .tv_sec = until / 1000000000, .tv_nsec = until % 1000000000 };
    syscall(SYS_futex, word, FUTEX_WAIT_BITSET_PRIVATE, expected,
            until == UINT64_MAX ? NULL : &due, NULL, FUTEX_BITSET_MATCH_ANY);
}

// Linux keys a private futex by address in this process, and FUTEX_WAKE reads no memory.
KOVA_SYS void kova_sys_address_wake(uint32_t *word, int n) {
    syscall(SYS_futex, word, FUTEX_WAKE_PRIVATE, n, NULL, NULL, 0);
}

KOVA_SYS int kova_sys_wakeup_new(void) {
    return eventfd(0, EFD_CLOEXEC | EFD_NONBLOCK);
}

KOVA_SYS void kova_sys_wakeup_post(const struct kova_sys_wakeup *w) {
    const uint64_t one = 1;
    // A write that adds to the count leaves `errno` alone. EAGAIN, a full count, is 2^64 - 2 posts, the
    // next wait's already.
    while (write(w->os[0], &one, sizeof one) < 0 && errno != EAGAIN) {
        if (errno != EINTR) kova_wakeup_gone();
    }
}

// One read takes the whole count; EAGAIN means there is none.
KOVA_SYS void kova_sys_wakeup_take(const struct kova_sys_wakeup *w) {
    uint64_t posts;
    while (read(w->os[0], &posts, sizeof posts) < 0 && errno != EAGAIN) {
        if (errno != EINTR) kova_wakeup_gone();
    }
}

KOVA_SYS int kova_sys_process_event(pid_t pid) {
    return (int)syscall(SYS_pidfd_open, pid, 0);
}

// Always through the `pidfd`.
KOVA_SYS int kova_sys_process_signal(int event, pid_t pid, int number) {
    (void)pid;
    return (int)syscall(SYS_pidfd_send_signal, event, number, NULL, 0);
}

KOVA_SYS bool kova_sys_thread_try_join(const struct kova_sys_thread *id) {
    return pthread_tryjoin_np((pthread_t)id->os, NULL) == 0;
}

KOVA_SYS void kova_sys_thread_name(const char *name) {
    prctl(PR_SET_NAME, name, 0, 0, 0);
}

// The thread's allowed CPUs, of the 32,768 the mask has room for: four times what a kernel may be
// built for. In no memory of the heap's, whose checking lock asks this as it first waits.
KOVA_SYS size_t kova_sys_affinity_count(void) {
    unsigned long mask[4096 / sizeof(unsigned long)];
    const int saved = errno;
    const long used = syscall(SYS_sched_getaffinity, 0, sizeof mask, mask);
    errno = saved;
    size_t count = 0;
    for (size_t i = 0; used > 0 && i < (size_t)used / sizeof *mask; i++) count += (size_t)__builtin_popcountl(mask[i]);
    return count;
}

KOVA_SYS size_t kova_sys_usable_size(void *p) {
#ifdef KOVA_SYS_OWN_HEAP
    return kova__mi_usable_size(p);
#else
    return malloc_usable_size(p);
#endif
}

KOVA_SYS void kova_sys_drop_pages(void *p, size_t n) {
    (void)madvise(p, n, MADV_DONTNEED);
}

KOVA_SYS bool kova_sys_deny(void *p, size_t n) {
    if (mprotect(p, n, PROT_NONE) != 0) return false;
    (void)madvise(p, n, MADV_DONTNEED);
    return true;
}

// glibc's and musl's `abort()` raise `SIGABRT` without flushing a stream.
KOVA_SYS void kova_sys_abort(void) {
    abort();
}

// The limit on the main thread's stack; with none, or one past what a system could map, 1 GiB.
static size_t kova_linux_stack_limit(void) {
    struct rlimit limit;
    const bool bounded = getrlimit(RLIMIT_STACK, &limit) == 0 && limit.rlim_cur < (rlim_t)1 << 40;
    return bounded ? (size_t)limit.rlim_cur : (size_t)1 << 30;
}

// The most of the main thread's stack that is surely its own: the kernel keeps free what the limit
// was as the program started, and a limit raised later may reach into other mappings. A library
// can't know that limit, and counts on the usual one.
static size_t kova_linux_stack_most = (size_t)8 << 20;

// Both test entry paths set kova_testing before startup, after exec. Unlike RLIMIT_CORE=0, this
// skips even a piped core handler, and it blocks new unprivileged debugger attaches. If a
// sandbox denies prctl, the test runs anyway. Ordinary programs leave dumpability alone.
KOVA_SYS size_t kova_sys_start_os(bool testing) {
    if (testing) (void)prctl(PR_SET_DUMPABLE, 0L, 0L, 0L, 0L);
    return kova_linux_stack_most = kova_linux_stack_limit();
}

// Linux gives `/proc/self/exe`'s target absolute, with every link resolved. The kernel answers
// from memory, never waiting on a disk, so no native I/O helper need make the call.
KOVA_SYS char *kova_sys_executable(void) {
    for (size_t cap = 256;; cap *= 2) {
        char *path = malloc(cap);
        if (path == NULL) return NULL;
        const ssize_t n = readlink("/proc/self/exe", path, cap);
        // Room for the NUL after the bytes: else the path may have been cut short.
        if (n >= 0 && (size_t)n < cap) {
            path[n] = 0;
            return path;
        }
        const int e = errno;
        free(path);
        if (n < 0) {
            errno = e;
            return NULL;
        }
    }
}

KOVA_SYS int kova_sys_spawn_chdir(posix_spawn_file_actions_t *actions, const char *path) {
    return posix_spawn_file_actions_addchdir_np(actions, path);
}

KOVA_SYS const char *kova_sys_fd_dir(void) {
    return "/proc/self/fd";
}

KOVA_SYS int kova_sys_tty_open(void) {
    int fd;
    do fd = open("/dev/tty", O_RDWR | O_NOCTTY | O_CLOEXEC);
    while (fd < 0 && errno == EINTR);
    return fd;
}

KOVA_SYS int kova_sys_pipe(int ends[2]) {
    return syscall(SYS_pipe2, ends, O_CLOEXEC) != 0 ? -1 : 0;
}

// A `memfd`.
KOVA_SYS int kova_sys_anon_file(void) {
    return (int)syscall(SYS_memfd_create, "kova-stdin", MFD_CLOEXEC | MFD_ALLOW_SEALING);
}

KOVA_SYS void kova_sys_anon_file_seal(int fd) {
    fcntl(fd, F_ADD_SEALS, F_SEAL_SHRINK | F_SEAL_GROW | F_SEAL_WRITE | F_SEAL_SEAL);
}

KOVA_SYS int kova_sys_accept(int fd) {
    return (int)syscall(SYS_accept4, fd, NULL, NULL, SOCK_NONBLOCK | SOCK_CLOEXEC);
}

// The context's layout is each processor's: x86-64's `REG_RIP`, `REG_RSP` and `REG_RBP`, which
// the C library names only under `_GNU_SOURCE`; arm64's `pc`, `sp`, `x29` and `x30`.
KOVA_SYS void kova_sys_fault_registers(struct kova_sys_fault *fault) {
    const ucontext_t *uc = fault->os;
#if defined(__x86_64__)
    fault->ip = (uintptr_t)uc->uc_mcontext.gregs[16];
    fault->sp = (uintptr_t)uc->uc_mcontext.gregs[15];
    fault->fp = (uintptr_t)uc->uc_mcontext.gregs[10];
#elif defined(__aarch64__)
    fault->ip = (uintptr_t)uc->uc_mcontext.pc;
    fault->sp = (uintptr_t)uc->uc_mcontext.sp;
    fault->fp = (uintptr_t)uc->uc_mcontext.regs[29];
    fault->link = (uintptr_t)uc->uc_mcontext.regs[30];
#else
#error "kova_sys_fault_registers: no register layout for this processor"
#endif
}

// The main thread's: the kernel lets it grow to its limit, counted from the end of its mapping,
// whose last page ends with the path the program was run by. The C library can't say: musl gives
// only what is mapped so far, and glibc reads `/proc`. Another's: the block the C library gave
// it, without the guard.
KOVA_SYS struct kova_stack kova_sys_stack(void) {
    const struct kova_stack unknown = {0, 0};
    if (syscall(SYS_gettid) == getpid()) {
        const char *path = (const char *)getauxval(AT_EXECFN);
        if (path == NULL) return unknown;
        const uintptr_t page = (uintptr_t)sysconf(_SC_PAGESIZE);
        const uintptr_t hi = ((uintptr_t)path + strlen(path) + page) & ~(page - 1);
        const size_t limit = kova_linux_stack_limit();
        const size_t size = (limit < kova_linux_stack_most ? limit : kova_linux_stack_most) & ~(page - 1);
        return size < hi ? (struct kova_stack){hi - size, size} : unknown;
    }
    pthread_attr_t attr;
    if (pthread_getattr_np(pthread_self(), &attr) != 0) return unknown;
    void *lo;
    size_t size;
    const bool known = pthread_attr_getstack(&attr, &lo, &size) == 0;
    pthread_attr_destroy(&attr);
    return known ? (struct kova_stack){(uintptr_t)lo, size} : unknown;
}

// Ask the kernel to copy one byte from this process. Where a sandbox refuses process_vm_readv
// or the system lacks it, a write to an empty pipe also needs the kernel to read that byte.
// Use direct system calls in the fault handler: no cancellation points or user-space loads.
KOVA_SYS bool kova_sys_readable(uintptr_t p) {
    char byte;
    struct iovec to = {&byte, 1}, from = {(void *)p, 1};
    const int saved = errno;
    long n = syscall(SYS_process_vm_readv, getpid(), &to, 1UL, &from, 1UL, 0UL);
    if (n < 0 && errno != EFAULT) {
        int ends[2];
        // Keep the reader until after the write. Never wait, even if the pipe took the
        // number of a closed standard stream and another thread wrote to it first.
        if (syscall(SYS_pipe2, ends, O_CLOEXEC | O_NONBLOCK) == 0) {
            n = syscall(SYS_write, ends[1], from.iov_base, 1UL);
            syscall(SYS_close, ends[1]);
            syscall(SYS_close, ends[0]);
        }
    }
    errno = saved;
    return n == 1;
}

// Linux's `fsync` writes the drive's cache too.
KOVA_SYS bool kova_sys_drive_flush(int fd) {
    (void)fd;
    return false;
}

#endif
