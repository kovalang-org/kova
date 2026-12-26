// A pipe, a child's exit as a descriptor, and the orphans this process adopts.

int32_t kovac_host_pipe(int32_t *fds, size_t fds_len) {
    if (fds_len < 2) return EINVAL;
    int p[2];
    if (pipe2(p, O_CLOEXEC) != 0) return errno;
    fds[0] = p[0];
    fds[1] = p[1];
    return 0;
}

int32_t kovac_host_exit_watch(int32_t pid) {
#ifdef SYS_pidfd_open
    const long fd = syscall(SYS_pidfd_open, pid, 0);
    if (fd >= 0) return (int32_t)fd;
    return errno == ESRCH ? -1 : -2;
#else
    (void)pid;
    return -2;
#endif
}

bool kovac_host_subreaper(void) {
    // A container may see a different PID namespace's procfs, or no children file at all.
    char path[64];
    snprintf(path, sizeof path, "/proc/self/task/%d/children", (int)getpid());
    if (access(path, R_OK) != 0) return false;
    return prctl(PR_SET_CHILD_SUBREAPER, 1, 0, 0, 0) == 0;
}

int64_t kovac_host_adopted(int32_t leader, int32_t *out, size_t out_len) {
    char path[64];
    snprintf(path, sizeof path, "/proc/self/task/%d/children", (int)getpid());
    FILE *f = fopen(path, "re");
    if (f == NULL) return -1;
    int64_t count = 0;
    long pid;
    while (fscanf(f, "%ld", &pid) == 1) {
        if (pid == leader || pid <= 0 || pid > INT32_MAX) continue;
        // Never trust a numeric PID alone. Only our unreaped children keep their number for us.
        siginfo_t info;
        if (waitid(P_PID, (id_t)pid, &info, WEXITED | WNOWAIT | WNOHANG) != 0) continue;
        if ((size_t)count < out_len) out[count] = (int32_t)pid;
        count++;
    }
    fclose(f);
    return count;
}
