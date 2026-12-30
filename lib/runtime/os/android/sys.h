// Bionic keeps a joinable thread's record until pthread_join. pthread_gettid_np
// reads the same word Bionic joins on. The kernel clears it at exit, after both
// thread-local and pthread key destructors. Only the join synchronizes our reads.
KOVA_SYS bool kova_sys_thread_try_join(const struct kova_sys_thread *id) {
    const pthread_t thread = (pthread_t)id->os;
    return pthread_gettid_np(thread) == 0 && pthread_join(thread, NULL) == 0;
}

KOVA_SYS int kova_sys_process_event(pid_t pid) {
    (void)pid;
    errno = ENOSYS;
    return -1;
}

KOVA_SYS int kova_sys_process_signal(int event, pid_t pid, int number) {
    (void)event;
    return kill(pid, number);
}

// SELinux can allow reopening descriptors but forbid giving a file a link.
// Create a hidden file beside the target with O_EXCL and mode 0600. A crash
// can leave that hidden file behind, but never a half-written replacement.
KOVA_SYS const char *kova_sys_fd_dir(void) {
    return NULL;
}
