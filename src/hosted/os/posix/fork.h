// ---- a loaded helper's fork and socket operations ----

size_t kovac_hosted_forked_capacity(void) {
    // Length prefix, root, two optional paths with length and NUL, capability, seed, backend.
    return 4 + 4 + 2 * (4 + PATH_MAX + 1) + 1 + 8 + 1;
}

union StreamRights {
    struct cmsghdr align;
    uint8_t bytes[CMSG_SPACE(2 * sizeof(int))];
};

// Redirection in the child must not replace a descriptor it needs after exec.
static int above_stdio(int fd) {
    if (fd > STDERR_FILENO) return fd;
    const int copy = fcntl(fd, F_DUPFD_CLOEXEC, STDERR_FILENO + 1);
    const int err = errno;
    close(fd);
    return copy < 0 ? -err : copy;
}

int32_t kovac_hosted_private_file(bool report) {
    const int fd = kovac_hosted_nameless_file(report);
    return fd < 0 ? fd : above_stdio(fd);
}

bool kovac_hosted_socket_pair(int32_t *pair) {
    int sockets[2];
    if (!kovac_hosted_open_pair(sockets)) return false;
    for (int i = 0; i < 2; ++i) {
        sockets[i] = above_stdio(sockets[i]);
        if (sockets[i] < 0) {
            close(sockets[1 - i]);
            return false;
        }
    }
    memcpy(pair, sockets, sizeof sockets);
    return true;
}

int64_t kovac_hosted_send_rights(int32_t socket, const uint8_t *bytes, size_t len, const int32_t *streams, size_t count) {
    struct iovec iov = {.iov_base = (void *)bytes, .iov_len = len};
    struct msghdr msg = {.msg_iov = &iov, .msg_iovlen = 1};
    union StreamRights control = {0};
    if (count != 0) {
        if (count != 2) return -EINVAL;
        msg.msg_control = control.bytes;
        msg.msg_controllen = sizeof control.bytes;
        struct cmsghdr *head = CMSG_FIRSTHDR(&msg);
        head->cmsg_level = SOL_SOCKET;
        head->cmsg_type = SCM_RIGHTS;
        head->cmsg_len = CMSG_LEN(2 * sizeof(int));
        memcpy(CMSG_DATA(head), streams, 2 * sizeof(int));
    }
    const ssize_t n = sendmsg(socket, &msg, KOVA_HOSTED_SEND);
    return n < 0 ? -errno : n;
}

int32_t kovac_hosted_receive_test(int32_t sock, uint8_t *buf, size_t capacity, int32_t *streams) {
    union StreamRights control;
    struct iovec iov = {.iov_base = buf, .iov_len = capacity};
    struct msghdr msg = {.msg_iov = &iov, .msg_iovlen = 1, .msg_control = control.bytes, .msg_controllen = sizeof control.bytes};
    ssize_t n;
    do n = recvmsg(sock, &msg, KOVA_HOSTED_RECEIVE); while (n < 0 && errno == EINTR);
    if (n <= 0 || (msg.msg_flags & MSG_CTRUNC)) return -1;
    const struct cmsghdr *head = CMSG_FIRSTHDR(&msg);
    if (head == NULL || head->cmsg_level != SOL_SOCKET || head->cmsg_type != SCM_RIGHTS ||
        head->cmsg_len != CMSG_LEN(2 * sizeof(int))) return -1;
    memcpy(streams, CMSG_DATA(head), 2 * sizeof(int));
    size_t got = (size_t)n;
    size_t end = 4;
    for (;;) {
        while (got < end) {
            n = read(sock, buf + got, end - got);
            if (n < 0 && errno == EINTR) continue;
            if (n <= 0) return -1;
            got += (size_t)n;
        }
        const uint32_t len = buf[0] | (uint32_t)buf[1] << 8 | (uint32_t)buf[2] << 16 | (uint32_t)buf[3] << 24;
        if (len > capacity - 4 || got > 4 + (size_t)len) return -1;
        end = 4 + (size_t)len;
        if (got == end) {
            memmove(buf, buf + 4, len);
            return (int32_t)len;
        }
    }
}

bool kovac_hosted_answer(int32_t sock, const uint8_t *bytes, size_t len) {
    while (len != 0) {
        const ssize_t n = send(sock, bytes, len, KOVA_HOSTED_SEND);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return false;
        bytes += n;
        len -= (size_t)n;
    }
    return true;
}

// Shared only between this server and its current test. The child unmaps it before entry.
static volatile uint8_t *forked_setup;

bool kovac_hosted_make_test_report(void) {
    void *at = mmap(NULL, 1, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_ANONYMOUS, -1, 0);
    if (at == MAP_FAILED) return false;
    forked_setup = at;
    return true;
}

uint8_t kovac_hosted_read_test_report(void) {
    const uint8_t setup = *forked_setup;
    munmap((void *)forked_setup, 1);
    forked_setup = NULL;
    return setup;
}

void kovac_hosted_ready_test(uint8_t setup) {
    *forked_setup = setup;
    kovac_hosted_read_test_report();
}

// Both streams share the offset of one empty private file. Nobody reads it.
bool kovac_hosted_silent(void) {
    return fflush(NULL) == 0 && lseek(STDOUT_FILENO, 0, SEEK_CUR) == 0;
}

bool kovac_hosted_test_streams(const int32_t *streams) {
    return dup2(streams[0], STDOUT_FILENO) >= 0 && dup2(streams[1], STDERR_FILENO) >= 0;
}
