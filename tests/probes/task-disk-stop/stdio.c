// Exercise every combination of inherited and closed standard streams.
#define _GNU_SOURCE
#include "runtime/object.c"
#include <assert.h>
#include <sys/resource.h>
#include <sys/wait.h>

#ifdef __linux__
// Simulate a chroot without /dev/null.
int __real_open(const char *, int, ...);
int __wrap_open(const char *path, int flags, ...) {
    if (strcmp(path, "/dev/null") == 0 && getenv("NO_DEV_NULL")) {
        errno = ENOENT;
        return -1;
    }
    assert(!(flags & O_CREAT));
    return __real_open(path, flags);
}
#endif

int main(int argc, char **argv) {
    assert(argc >= 2);
    const int gaps = atoi(argv[1]);
    if (argc == 3) {
        for (int fd = 0; fd < 3; fd++)
            if ((fcntl(fd, F_GETFD) < 0) != !!(gaps & (1 << fd))) return fd + 1;
        return 0;
    }
    for (int fd = 0; fd < 3; fd++) if (gaps & (1 << fd)) close(fd);
    if (strcmp(argv[1], "limit") == 0) {
        close(2);
        assert(setrlimit(RLIMIT_NOFILE, &(struct rlimit){2, 2}) == 0);
        kova_start();
        return 0;
    }
#ifdef KOVA_LIBRARY
    kova_library_enter();
#else
    kova_start();
#endif
    for (int fd = 0; fd < 3; fd++) {
        if (!(gaps & (1 << fd))) {
            assert(fcntl(fd, F_GETFD) == 0);
            continue;
        }
#ifdef KOVA_LIBRARY
        assert(fcntl(fd, F_GETFD) == -1 && errno == EBADF);
#else
        assert(fcntl(fd, F_GETFD) == FD_CLOEXEC);
#endif
        assert(!kova_real_is_tty(fd));
        uint8_t byte;
        if (fd == 0) {
            assert(read(fd, &byte, 1) == -1 && errno == EBADF);
            assert(kova_real_file_read(NULL, fd, false, &byte, 1, "read") == -kova_os_failure(EBADF));
        } else {
            assert(write(fd, "x", 1) == -1 && errno == EBADF);
            assert(kova_os_print_write(NULL, fd == 2, (const uint8_t *)"x", 1, "print") == kova_os_failure(EBADF));
        }
    }
    char *args[] = {argv[0], argv[1], "child", NULL};
    char *env[] = {NULL};
    pid_t pid;
    assert(kova_process_spawn(&pid, argv[0], args, (struct kova_env){.vars = env}, NULL, false, (int[]){0, 1, 2}) == 0);
    int status;
    assert(waitpid(pid, &status, 0) == pid && status == 0);
    if (gaps == 2) {
        assert(kova_process_spawn(&pid, argv[0], args, (struct kova_env){.vars = env}, NULL, false,
                                  (int[]){0, 1, -2}) == kova_os_failure(EBADF));
        int ends[2];
        assert(kova_process_pipe(ends) == 0);
        assert(dup2(ends[1], 1) == 1);
        assert(kova_os_print_write(NULL, false, (const uint8_t *)"y", 1, "print") == 0);
        char byte;
        assert(read(ends[0], &byte, 1) == 1 && byte == 'y');
        close(ends[0]);
        close(ends[1]);
    }
    for (int i = 0; i < 3; i++) close(i);
#ifdef __linux__
    kova_now_support = KOVA_NOW_UNTRIED;
    assert(!kova_now_supported() && kova_now_support == KOVA_NOW_UNTRIED);
    const int root = kova_now_openat2(AT_FDCWD, "/", O_PATH | O_CLOEXEC, 0);
    if (root >= 0) {
        assert(root >= 3 && fcntl(root, F_GETFD) == FD_CLOEXEC);
        assert(close(root) == 0);
    }
#endif
#ifdef KOVA_LIBRARY
    kova_library_leave();
#endif
    for (int i = 0; i < 3; i++) assert(fcntl(i, F_GETFD) == -1 && errno == EBADF);
}
