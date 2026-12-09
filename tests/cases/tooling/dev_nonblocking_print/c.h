#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#include <fcntl.h>
#include <unistd.h>

#ifdef F_SETPIPE_SZ
// The smallest pipe: one page, which is 4 KiB or 16 KiB as the kernel was built.
static inline long pipe_bytes(void) { return sysconf(_SC_PAGESIZE); }
// Linux sets a pipe's size: one page, so a single print needs several transfers.
static inline int pipe_set_size(int fd) { return fcntl(fd, F_SETPIPE_SZ, 4096) == pipe_bytes() ? 0 : -1; }
#else
// macOS sets no pipe's size: a pipe grows on a large write, to what a fresh one takes of one
// write, measured once.
static inline long pipe_bytes(void) {
    static long bytes;
    if (bytes == 0) {
        static char buf[1 << 20];
        int fds[2];
        if (pipe(fds) != 0 || fcntl(fds[1], F_SETFL, O_NONBLOCK) != 0) _exit(93);
        bytes = write(fds[1], buf, sizeof buf);
        close(fds[0]);
        close(fds[1]);
        if (bytes <= 0) _exit(94);
    }
    return bytes;
}
static inline int pipe_set_size(int fd) { return fd >= 0 ? 0 : -1; }
#endif

// Child of the fixture driver: make the inherited writer nonblocking before
// exec, and give the pipe its size where the OS sets one.
static inline void exec_with_nonblocking_output(const char *exe, int mode) {
    const int fd = mode == 1 ? STDERR_FILENO : STDOUT_FILENO;
    const int flags = fcntl(fd, F_GETFL);
    if (flags < 0 || fcntl(fd, F_SETFL, flags | O_NONBLOCK) < 0 || pipe_set_size(fd) != 0) _exit(91);
    char *const argv[] = {(char *)exe, mode == 0 ? "out" : mode == 1 ? "err" : "stop", 0};
    execv(exe, argv);
    _exit(92);
}
