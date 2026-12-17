#define _POSIX_C_SOURCE 200809L
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

extern char **environ;

// Not a compiler wrapper: a small process with deliberate observable effects.
int main(int argc, char **argv) {
    if (argc == 4 && strcmp(argv[1], "launch") == 0) {
        char byte;
        if (pread(atoi(argv[2]), &byte, 1, 0) != 1) return 1;
        printf("%s\n%s\n%c\n", argv[0], argv[3], byte);
        for (char **e = environ; *e; ++e) puts(*e);
        fputs("stderr\n", stderr);
        return 37;
    }
    if (argc == 4 && strcmp(argv[1], "write") == 0) {
        int fd = open(argv[2], O_RDONLY);
        if (fd < 0) return 2;
        close(fd);
        fd = open(argv[3], O_WRONLY | O_CREAT | O_EXCL, 0600);
        if (fd < 0) return errno == EEXIST ? 0 : 3;
        close(fd);
        return 0;
    }
    if (argc == 3 && strcmp(argv[1], "interrupt") == 0) {
        signal(SIGTERM, SIG_IGN);
        close(STDOUT_FILENO);
        close(STDERR_FILENO);
        if (kill(getppid(), SIGTERM) != 0) return 10;
        struct timespec left = {.tv_sec = 4};
        while (nanosleep(&left, &left) != 0 && errno == EINTR) {}
        int fd = open(argv[2], O_WRONLY | O_CREAT | O_EXCL, 0600);
        if (fd >= 0) close(fd);
        return 11;
    }
    if (argc == 4 && strcmp(argv[1], "detach") == 0) {
        int ready[2];
        if (pipe(ready) != 0) return 4;
        pid_t child = fork();
        if (child < 0) return 5;
        if (child == 0) {
            close(ready[0]);
            close(STDOUT_FILENO);
            close(STDERR_FILENO);
            if (write(ready[1], "!", 1) != 1) _exit(6);
            close(ready[1]);
            for (int i = 0; i < 400; ++i) {
                if (access(argv[2], F_OK) == 0) _exit(0);
                nanosleep(&(struct timespec){.tv_nsec = 10000000}, NULL);
            }
            int fd = open(argv[3], O_WRONLY | O_CREAT | O_EXCL, 0600);
            if (fd >= 0) close(fd);
            _exit(7);
        }
        close(ready[1]);
        char byte;
        return read(ready[0], &byte, 1) == 1 ? 42 : 8;
    }
    return 9;
}
