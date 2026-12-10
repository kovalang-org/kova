// Children started by C, as a C library of the program starts them: `system`, `fork` and
// `exec`, and `posix_spawn`. Each gives how the child ended, as a shell's status: its exit
// code, or 128 and the number of the signal that ended it.
#include <fcntl.h>
#include <signal.h>
#include <spawn.h>
#include <stdlib.h>
#include <sys/wait.h>
#include <unistd.h>

extern char **environ;

static inline int children_status(int status) {
    if (WIFSIGNALED(status)) return 128 + WTERMSIG(status);
    return WIFEXITED(status) ? WEXITSTATUS(status) : -1;
}

// A shell that sends itself `SIGPIPE`, which ends it unless the signal is ignored.
static inline int children_system(void) {
    return children_status(system("kill -PIPE $$; exit 3"));
}

// `yes`, writing to a pipe of which this end reads one byte, then closes it: `yes` ends by
// `SIGPIPE`, or, with the signal ignored, by its own exit after a failed write.
static inline int children_yes(int spawned) {
    int fds[2];
    if (pipe(fds) != 0) return -1;
    pid_t pid;
    if (spawned) {
        posix_spawn_file_actions_t actions;
        posix_spawn_file_actions_init(&actions);
        posix_spawn_file_actions_adddup2(&actions, fds[1], 1);
        posix_spawn_file_actions_addclose(&actions, fds[0]);
        posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0);
        char *argv[] = {"yes", NULL};
        const int e = posix_spawnp(&pid, "yes", &actions, NULL, argv, environ);
        posix_spawn_file_actions_destroy(&actions);
        if (e != 0) return -1;
    } else {
        pid = fork();
        if (pid < 0) return -1;
        if (pid == 0) {
            dup2(fds[1], 1);
            close(fds[0]);
            close(2);
            execlp("yes", "yes", (char *)NULL);
            _exit(127);
        }
    }
    close(fds[1]);
    char byte;
    const ssize_t got = read(fds[0], &byte, 1);
    close(fds[0]);
    int status;
    if (waitpid(pid, &status, 0) != pid || got != 1) return -1;
    return children_status(status);
}
