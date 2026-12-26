// The rest of what the system supplies, a few lines a subject.

bool kovac_hosted_no_alt_stack(void) {
    stack_t none;
    memset(&none, 0, sizeof none);
    none.ss_flags = SS_DISABLE;
    // Darwin checks the size even when disabling the stack.
    none.ss_size = 32768;
    // The helper is dispatched from `main` there, so the compiler's runtime started first. A
    // fault the loaded runtime passes on ends the process, as in a written program.
    signal(SIGSEGV, SIG_DFL);
    signal(SIGBUS, SIG_DFL);
    return sigaltstack(&none, NULL) == 0;
}

size_t kovac_hosted_exe(uint8_t *out, size_t out_len) {
    return kovac_host_self(out, out_len);
}

bool kovac_hosted_single_thread(void) {
    struct proc_taskinfo info;
    return proc_pidinfo(getpid(), PROC_PIDTASKINFO, 0, &info, sizeof info) == sizeof info && info.pti_threadnum == 1;
}

bool kovac_hosted_server_socket(int32_t sock) {
    const int on = 1;
    return setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof on) == 0;
}

// macOS has no sealed memory file: a file only its holders can reach, as its name is gone.
static int kovac_hosted_nameless_file(bool report) {
    (void)report;
    const char *dir = getenv("TMPDIR");
    if (dir == NULL || *dir == 0) dir = "/tmp";
    char path[PATH_MAX];
    const int n = snprintf(path, sizeof path, "%s/kova-image-XXXXXXXX", dir);
    if (n < 0 || (size_t)n >= sizeof path) return -ENAMETOOLONG;
    const int fd = mkostemp(path, O_CLOEXEC);
    if (fd < 0) return -errno;
    unlink(path);
    return fd;
}

bool kovac_hosted_seal(int32_t fd, bool report) {
    return !report || ftruncate(fd, KOVA_HOST_REPORT_SIZE) == 0;
}

static bool kovac_hosted_open_pair(int sockets[2]) {
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, sockets) != 0) return false;
    if (fcntl(sockets[0], F_SETFD, FD_CLOEXEC) != 0 || fcntl(sockets[1], F_SETFD, FD_CLOEXEC) != 0 ||
        !kovac_hosted_server_socket(sockets[0])) {
        close(sockets[0]);
        close(sockets[1]);
        return false;
    }
    return true;
}
