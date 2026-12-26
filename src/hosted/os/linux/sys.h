// The rest of what the system supplies, a few lines a subject.

bool kovac_hosted_no_alt_stack(void) {
    stack_t none;
    memset(&none, 0, sizeof none);
    none.ss_flags = SS_DISABLE;
    return sigaltstack(&none, NULL) == 0;
}

size_t kovac_hosted_exe(uint8_t *out, size_t out_len) {
    const ssize_t n = readlink("/proc/self/exe", (char *)out, out_len);
    if (n < 0) return 0;
    return (size_t)n;
}

bool kovac_hosted_single_thread(void) {
    char buf[1024];
    const int fd = open("/proc/self/stat", O_RDONLY | O_CLOEXEC);
    if (fd < 0) return false;
    const ssize_t n = read(fd, buf, sizeof buf - 1);
    close(fd);
    if (n <= 0) return false;
    buf[n] = '\0';
    // num_threads is the 18th field after comm's closing paren.
    char *at = strrchr(buf, ')');
    if (at == NULL) return false;
    for (int i = 0; i < 18; i++, at++) {
        at = strchr(at, ' ');
        if (at == NULL) return false;
    }
    return at[0] == '1' && at[1] == ' ';
}

bool kovac_hosted_server_socket(int32_t sock) {
    (void)sock;
    return true;
}

static int kovac_hosted_nameless_file(bool report) {
    const int fd = memfd_create(report ? "kova-helper-status" : "kova-image", MFD_CLOEXEC | MFD_ALLOW_SEALING);
    return fd < 0 ? -errno : fd;
}

bool kovac_hosted_seal(int32_t fd, bool report) {
    const int seals = F_SEAL_SHRINK | F_SEAL_GROW | F_SEAL_SEAL | (report ? 0 : F_SEAL_WRITE);
    return fcntl(fd, F_ADD_SEALS, seals) == 0;
}

static bool kovac_hosted_open_pair(int sockets[2]) {
    return socketpair(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0, sockets) == 0;
}
