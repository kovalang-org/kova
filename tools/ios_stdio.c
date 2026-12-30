// simctl starts in the simulator's data directory and proxies the streams. Take the
// original descriptors instead: an early close by head must reach the writer itself.
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

static int channel;

static void finished(void) {
    if (write(channel, "done", 4) != 4) _exit(125);
}

__attribute__((constructor)) static void setup(int argc, char **argv) {
    struct sockaddr_un address = {.sun_family = AF_UNIX};
    const char *path = getenv("KOVA_SOCKET");
    if (!path || strlcpy(address.sun_path, path, sizeof address.sun_path) >= sizeof address.sun_path ||
        chdir(getenv("KOVA_CWD")) || (channel = socket(AF_UNIX, SOCK_STREAM, 0)) < 0 ||
        connect(channel, (struct sockaddr *)&address, sizeof address)) _exit(125);
    char byte;
    struct iovec data = {&byte, 1};
    int fds[3];
    char control[CMSG_SPACE(sizeof fds)];
    struct msghdr msg = {.msg_iov = &data, .msg_iovlen = 1, .msg_control = control,
                         .msg_controllen = sizeof control};
    if (recvmsg(channel, &msg, 0) != 1) _exit(125);
    struct cmsghdr *header = CMSG_FIRSTHDR(&msg);
    if (!header || header->cmsg_level != SOL_SOCKET || header->cmsg_type != SCM_RIGHTS ||
        header->cmsg_len != CMSG_LEN(sizeof fds)) _exit(125);
    memcpy(fds, CMSG_DATA(header), sizeof fds);
    for (int i = 0; i < 3; i++) {
        if (dup2(fds[i], i) != i) _exit(125);
        close(fds[i]);
    }
    argv[0] = strrchr(argv[0], '/') + 1;
    if (atexit(finished) || write(channel, "start", 5) != 5) _exit(125);
}
