// The launch state's start, and this executable.

#if !defined(__GLIBC__)
// The command word, argv[1], from `/proc/self/cmdline`: musl, which a static Linux executable
// links, calls a constructor without the program's arguments. Empty where it can't be read.
static const char *kovac_host_command(char *line, size_t room) {
    const int fd = open("/proc/self/cmdline", O_RDONLY | O_CLOEXEC);
    if (fd < 0) return "";
    size_t used = 0;
    while (used < room - 1) {
        const ssize_t n = read(fd, line + used, room - 1 - used);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) break;
        used += (size_t)n;
    }
    close(fd);
    line[used] = 0;
    const size_t first = strnlen(line, used);
    return first + 1 < used ? line + first + 1 : "";
}
#endif

__attribute__((constructor)) static void kovac_host_capture(int argc, char **argv, char **envp) {
    (void)envp;
#ifdef __GLIBC__
    // glibc gives a constructor the program's arguments.
    const char *command = argc > 1 && argv != NULL && argv[1] != NULL ? argv[1] : "";
    // Only the loaded program should start a runtime in the native helper.
    // In particular it must not see the compiler's signal handlers or have
    // its inherited descriptors opened by the compiler's runtime first.
    extern uint8_t kovac_early_helper(int32_t, char **) __attribute__((weak));
    if (kovac_early_helper && strcmp(command, NATIVE_HELPER) == 0)
        _exit(kovac_early_helper(argc, argv));
#else
    (void)argc;
    (void)argv;
    char line[PATH_MAX + 64];
    const char *command = kovac_host_command(line, sizeof line);
#endif
    kovac_host_take_launch(command);
}

static bool kovac_host_keep_self(void) {
    return true;
}

size_t kovac_host_self(uint8_t *out, size_t out_len) {
    // The file this process runs, even if its path names another since.
    const char *exe = "/proc/self/exe";
    const size_t n = strlen(exe);
    if (n <= out_len) memcpy(out, exe, n);
    return n;
}

bool kovac_host_is_self(int32_t fd) {
    return kovac_host_same_file(fd, "/proc/self/exe");
}

int32_t kovac_host_close_range(int32_t first, int32_t last) {
#ifdef SYS_close_range
    const unsigned int end = last == -1 ? ~0u : (unsigned int)last;
    if (syscall(SYS_close_range, (unsigned int)first, end, 0u) == 0) return 0;
    return errno == ENOSYS || errno == EPERM || errno == EACCES ? 1 : 2;
#else
    (void)first;
    (void)last;
    return 1;
#endif
}

int32_t kovac_host_hold(int32_t parent, int32_t guard, bool keep_open) {
    (void)guard;
    (void)keep_open;
    if (prctl(PR_SET_PDEATHSIG, SIGKILL, 0, 0, 0) != 0) return 1;
    return getppid() == parent ? 0 : 2;
}
