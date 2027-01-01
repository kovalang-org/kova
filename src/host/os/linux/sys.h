// The rest of what the system supplies, a few lines a subject.

void kovac_host_core_limit_filter(void) {
#if defined(__x86_64__)
    const uint32_t arch = 0xc000003e;
#else
    const uint32_t arch = 0xc00000b7;
#endif
    // Fails `setrlimit` and `prlimit64` setting RLIMIT_CORE with EPERM, allows every other
    // call. Offsets into `struct seccomp_data`: `nr` 0, `arch` 4, `args[i]` 16 + 8i, low half first.
    struct sock_filter insns[] = {
        BPF_STMT(BPF_LD | BPF_W | BPF_ABS, 4),
        BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, arch, 0, 11),
        BPF_STMT(BPF_LD | BPF_W | BPF_ABS, 0),
#ifdef SYS_setrlimit
        BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, SYS_setrlimit, 7, 0),
#else
        BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, 0xffffffff, 7, 0),
#endif
        BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, SYS_prlimit64, 0, 8),
        BPF_STMT(BPF_LD | BPF_W | BPF_ABS, 32),
        BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, 0, 0, 2),
        BPF_STMT(BPF_LD | BPF_W | BPF_ABS, 36),
        BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, 0, 4, 0),
        BPF_STMT(BPF_LD | BPF_W | BPF_ABS, 24),
        BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, RLIMIT_CORE, 3, 2),
        BPF_STMT(BPF_LD | BPF_W | BPF_ABS, 16),
        BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, RLIMIT_CORE, 1, 0),
        BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ALLOW),
        BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | EPERM),
    };
    struct sock_fprog prog = {sizeof insns / sizeof insns[0], insns};
    // Without the filter qemu-user still runs, and dumps as before.
    if (prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) == 0) prctl(PR_SET_SECCOMP, SECCOMP_MODE_FILTER, &prog, 0, 0);
}

#define KOVA_HOST_IMAGE_SEALS (F_SEAL_WRITE | F_SEAL_SHRINK | F_SEAL_GROW | F_SEAL_SEAL)
#define KOVA_HOST_REPORT_SEALS (F_SEAL_SHRINK | F_SEAL_GROW | F_SEAL_SEAL)

bool kovac_host_report_valid(int32_t fd) {
    return fcntl(fd, F_GET_SEALS) == KOVA_HOST_REPORT_SEALS && lseek(fd, 0, SEEK_END) == 1;
}

void kovac_host_report_loaded(uint64_t base) {
    (void)base;
}

void kovac_host_borrow(int32_t fd, size_t start, size_t end, kovac_store_reader read, void *state) {
    struct stat st;
    if (start >= end || fstat(fd, &st) || !S_ISREG(st.st_mode) || end > (size_t)st.st_size) return;
    void *base = mmap(NULL, end, PROT_READ, MAP_PRIVATE, fd, 0);
    if (base == MAP_FAILED) return;
    read(state, (const uint8_t *)base + start, end - start);
    munmap(base, end);
}

int32_t kovac_host_exchange_at(int32_t dir, const char *name, const char *target) {
    if (syscall(SYS_renameat2, dir, name, dir, target, RENAME_EXCHANGE) == 0) return 0;
    return errno == ENOSYS || errno == EINVAL || errno == EOPNOTSUPP || errno == ENOTSUP ? -1 : errno;
}

int32_t kovac_host_transfer_at(int32_t from, const char *name, int32_t to, const char *target, bool link) {
    int rc = link ? linkat(from, name, to, target, 0) : renameat(from, name, to, target);
    return rc == 0 ? 0 : errno;
}

int64_t kovac_host_image_size(int32_t fd) {
    const int seals = fcntl(fd, F_GET_SEALS);
    if (seals < 0 || (seals & KOVA_HOST_IMAGE_SEALS) != KOVA_HOST_IMAGE_SEALS) return -1;
    const off_t size = lseek(fd, 0, SEEK_END);
    return size < 0 ? -1 : (int64_t)size;
}

// By default glibc raises its mmap threshold each time a mapped block is freed, up to 32 MiB,
// and its trim threshold with it: a build's peak memory would then depend on the order it
// allocated in. Pinned, a block of 512 KiB or more is mapped on its own, and a heap gives back
// its top once 1 MiB of it is free.
void kovac_host_pin_malloc(void) {
#ifdef __GLIBC__
    mallopt(M_MMAP_THRESHOLD, 512 * 1024);
    mallopt(M_TRIM_THRESHOLD, 1024 * 1024);
#endif
}

bool kovac_host_clone_range(int32_t dest, int32_t source, uint64_t start, uint64_t size) {
    struct file_clone_range range = {.src_fd = source, .src_offset = start, .src_length = size};
    return size && ioctl(dest, FICLONERANGE, &range) == 0;
}

int32_t kovac_host_output_mode(int32_t file, int32_t dir) {
    struct stat st;
    if (fstat(file, &st) || faccessat(dir, ".", W_OK | X_OK, 0)) return -errno;
    return st.st_mode & 07777;
}

int32_t kovac_host_memory_file(const char *name) {
    const int fd = memfd_create(name, MFD_CLOEXEC);
    return fd < 0 ? -errno : fd;
}

bool kovac_host_usage(bool children, int64_t *times, size_t times_len) {
    struct rusage usage;
    if (times_len != 4 || getrusage(children ? RUSAGE_CHILDREN : RUSAGE_SELF, &usage) != 0) return false;
    times[0] = usage.ru_utime.tv_sec;
    times[1] = usage.ru_utime.tv_usec;
    times[2] = usage.ru_stime.tv_sec;
    times[3] = usage.ru_stime.tv_usec;
    return true;
}

int32_t kovac_host_machine(void) {
#if defined(__aarch64__)
    return 1;
#else
    return 0;
#endif
}

static bool local_volume(const struct statfs *fs) {
    return fs->f_type == BTRFS_SUPER_MAGIC || fs->f_type == EXT4_SUPER_MAGIC ||
           fs->f_type == XFS_SUPER_MAGIC || fs->f_type == TMPFS_MAGIC;
}

static bool kovac_host_boot_id(uint8_t *id, size_t len) {
    const int fd = open("/proc/sys/kernel/random/boot_id", O_RDONLY | O_CLOEXEC);
    if (fd < 0) return false;
    const ssize_t n = read(fd, id, len);
    close(fd);
    return n == 37;
}

// The linker's names for the bounds of a section.
// A library binds only the table's start, so the end is weak there.
extern const struct stack_hooks stack_hooks __asm("__start_kova_stack");
extern const char stack_hooks_end[] __asm("__stop_kova_stack") __attribute__((weak));

static const struct stack_hooks *kovac_host_hooks(void) {
    return &stack_hooks;
}

static const char *kovac_host_hooks_end(void) {
    return stack_hooks_end;
}

static bool stack_bounds(void) {
    pthread_attr_t attr;
    if (pthread_getattr_np(pthread_self(), &attr) != 0) return false;
    void *addr;
    size_t size;
    int err = pthread_attr_getstack(&attr, &addr, &size);
    pthread_attr_destroy(&attr);
    if (err || !addr || !size || size > UINTPTR_MAX - (uintptr_t)addr) return false;
    native_stack = (struct stack_bounds){(uintptr_t)addr, (uintptr_t)addr + size};
    return true;
}

static bool crash_sent(int sig, const siginfo_t *info) {
    (void)sig;
    return info->si_code == SI_USER || info->si_code == SI_QUEUE || info->si_code == SI_TKILL;
}
