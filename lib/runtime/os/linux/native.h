// Linux with glibc or musl. Bionic and the Android sandbox have other ways.
// glibc and musl declare these only under `_GNU_SOURCE`.
int pthread_tryjoin_np(pthread_t id, void **result);
int pthread_getattr_np(pthread_t id, pthread_attr_t *attr);
// glibc's since 2.29, musl's since 1.1.24.
int posix_spawn_file_actions_addchdir_np(posix_spawn_file_actions_t *actions, const char *path);

KOVA_SYS int kova_sys_process_event(pid_t pid) {
    return (int)syscall(SYS_pidfd_open, pid, 0);
}

// Always through the `pidfd`.
KOVA_SYS int kova_sys_process_signal(int event, pid_t pid, int number) {
    (void)pid;
    return (int)syscall(SYS_pidfd_send_signal, event, number, NULL, 0);
}

KOVA_SYS bool kova_sys_thread_try_join(const struct kova_sys_thread *id) {
    return pthread_tryjoin_np((pthread_t)id->os, NULL) == 0;
}

KOVA_SYS int kova_sys_spawn_chdir(posix_spawn_file_actions_t *actions, const char *path) {
    return posix_spawn_file_actions_addchdir_np(actions, path);
}

KOVA_SYS const char *kova_sys_fd_dir(void) {
    return "/proc/self/fd";
}
