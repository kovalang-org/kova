// The other process of the tests: a child that takes the lock of a file with `flock`, as
// another program that takes it does, and holds it until it is told to let go; it then
// ends 50 ms later without unlocking, so the kernel lets go as the process ends. Only calls
// a child of a process with threads may make, between `fork` and `_exit`.
#include <fcntl.h>
#include <sys/file.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

static int holder_pid = -1;
static int holder_go = -1;

// Starts the child on the file at `path`, and returns once it holds the lock: 0, or -1.
static inline int hold_in_child(const char *path) {
    int ready[2], go[2];
    if (pipe(ready) != 0) return -1;
    if (pipe(go) != 0) return -1;
    const pid_t pid = fork();
    if (pid < 0) return -1;
    if (pid == 0) {
        char byte = 0;
        const int fd = open(path, O_RDWR | O_CREAT, 0666);
        if (fd < 0 || flock(fd, LOCK_EX) != 0) _exit(1);
        if (write(ready[1], &byte, 1) != 1) _exit(1);
        if (read(go[0], &byte, 1) != 1) _exit(1);
        const struct timespec later = {0, 50000000};
        nanosleep(&later, NULL);
        _exit(0);
    }
    close(ready[1]);
    close(go[0]);
    char byte;
    const ssize_t got = read(ready[0], &byte, 1);
    close(ready[0]);
    holder_pid = pid;
    holder_go = go[1];
    return got == 1 ? 0 : -1;
}

// Tells the child to let go, which it does 50 ms later.
static inline void release_child(void) {
    char byte = 0;
    if (write(holder_go, &byte, 1) != 1) return;
    close(holder_go);
}

// Waits for the child to end: its exit status, 0 where it held the lock and let go.
static inline int child_status(void) {
    int status = 0;
    if (waitpid(holder_pid, &status, 0) != holder_pid) return -1;
    return WIFEXITED(status) ? WEXITSTATUS(status) : -1;
}
