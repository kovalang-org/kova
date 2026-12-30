// macOS support for `os/posix/process.h`. Kova doesn't launch processes on iOS.
#include <libproc.h>

// A `kqueue` with `EVFILT_PROC` and `NOTE_EXIT` for `pid`. The kernel refuses one for a child
// that has already ended (`ESRCH`, its end not yet taken): a triggered `EVFILT_USER` event
// stands in, readable at once. Nothing takes either event, so it stays readable.
KOVA_SYS int kova_sys_process_event(pid_t pid) {
    struct kevent ev;
    EV_SET(&ev, (uintptr_t)pid, EVFILT_PROC, EV_ADD, NOTE_EXIT, 0, NULL);
    const int kq = kova_darwin_kqueue(&ev);
    if (kq >= 0 || errno != ESRCH) return kq;
    EV_SET(&ev, 0, EVFILT_USER, EV_ADD, NOTE_TRIGGER, 0, NULL);
    return kova_darwin_kqueue(&ev);
}

// To the pid, which stays the child's until the runtime takes its end: no event sends one.
KOVA_SYS int kova_sys_process_signal(int event, pid_t pid, int number) {
    (void)event;
    return kill(pid, number);
}

// The kernel's path of the file this process runs, as `/proc/self/exe` on Linux. Not
// `_NSGetExecutablePath`: that names the link the program was run by, which can name another
// file by now, as after an upgrade.
KOVA_SYS char *kova_sys_executable(void) {
    char resolved[PROC_PIDPATHINFO_MAXSIZE];
    if (proc_pidpath(getpid(), resolved, sizeof resolved) <= 0) return NULL;
    const size_t n = strlen(resolved) + 1;
    char *copy = malloc(n);
    if (copy != NULL) memcpy(copy, resolved, n);
    return copy;
}

// The `_np` name, which every macOS from 10.15 has. macOS 26 adds `posix_spawn_file_actions_addchdir`
// and deprecates this one from 26, which warns only at a deployment target of 26 or later. The new
// name can't be linked even weakly: a link against an older macOS's SDK, the archive's on a user's
// Mac, finds no such symbol and fails.
KOVA_SYS int kova_sys_spawn_chdir(posix_spawn_file_actions_t *actions, const char *path) {
    return posix_spawn_file_actions_addchdir_np(actions, path);
}
