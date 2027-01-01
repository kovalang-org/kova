// The rest of what the system supplies, a few lines a subject.

bool kovac_host_report_valid(int32_t fd) {
    return kovac_host_image_size(fd) == KOVA_HOST_REPORT_SIZE;
}

void kovac_host_report_loaded(uint64_t base) {
    if (kovac_host_report != NULL) *(volatile uint64_t *)(kovac_host_report + 8) = base;
}

static bool kovac_host_xcframework(int dir, const char *name) {
    if (!kovac_host_is_dir_at(dir, name)) return false;
    const int fd = kovac_host_open_dir(dir, name);
    if (fd < 0) return false;
    struct stat st;
    const bool bundle = fstatat(fd, "Info.plist", &st, AT_SYMLINK_NOFOLLOW) == 0 && S_ISREG(st.st_mode)
        && kovac_host_is_dir_at(fd, "ios-arm64") && kovac_host_is_dir_at(fd, "ios-arm64-simulator");
    close(fd);
    return bundle;
}

int32_t kovac_host_exchange_at(int32_t dir, const char *name, const char *target) {
    if (renameatx_np(dir, name, dir, target, RENAME_SWAP) == 0) return 0;
    return errno == ENOSYS || errno == EINVAL || errno == EOPNOTSUPP || errno == ENOTSUP ? -1 : errno;
}

int32_t kovac_host_transfer_at(int32_t from, const char *name, int32_t to, const char *target, bool link) {
    int rc = link ? linkat(from, name, to, target, 0) : renameat(from, name, to, target);
    // A completed XCFramework replaces a nonempty bundle in one operation. The previous
    // bundle is now private, cleaned up with the rest of the staging directory.
    if (!link && rc && errno == ENOTEMPTY) {
        if (!kovac_host_xcframework(from, name) || !kovac_host_xcframework(to, target)) return ENOTEMPTY;
        rc = renameatx_np(from, name, to, target, RENAME_SWAP);
    }
    return rc == 0 ? 0 : errno;
}

int64_t kovac_host_image_size(int32_t fd) {
    struct stat st;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_size < 0) return -1;
    return (int64_t)st.st_size;
}

int32_t kovac_host_machine(void) {
#if defined(__aarch64__)
    return 3;
#else
    return 2;
#endif
}

static bool local_volume(const struct statfs *fs) {
    return (fs->f_flags & MNT_LOCAL) && !strcmp(fs->f_fstypename, "apfs");
}

static bool kovac_host_boot_id(uint8_t *id, size_t len) {
    return sysctlbyname("kern.bootsessionuuid", id, &len, NULL, 0) == 0 && len == 37;
}

// The linker's names for the bounds of a section.
extern const struct stack_hooks stack_hooks __asm("section$start$__DATA_CONST$__kova_stack");
extern const char stack_hooks_end[] __asm("section$end$__DATA_CONST$__kova_stack");

static const struct stack_hooks *kovac_host_hooks(void) {
    return &stack_hooks;
}

static const char *kovac_host_hooks_end(void) {
    return stack_hooks_end;
}

static bool stack_bounds(void) {
    uintptr_t top = (uintptr_t)pthread_get_stackaddr_np(pthread_self());
    size_t size = pthread_get_stacksize_np(pthread_self());
    if (!size || size >= top) return false;
    native_stack = (struct stack_bounds){top - size, top};
    return true;
}

static bool crash_sent(int sig, const siginfo_t *info) {
    // `si_code` is never SI_USER here. A sent SIGTRAP or SIGABRT names its sender and a sent
    // SIGFPE has no code. The rest look like faults: a sent SIGILL where the thread was, a sent
    // SIGSEGV or SIGBUS at the last page the system gave the thread, or at none.
    return info->si_pid != 0 || (sig == SIGFPE && info->si_code == 0);
}
