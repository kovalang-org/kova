// ---- process settings ----

uint64_t kovac_host_soft_limit(int32_t which, int32_t *err) {
    static const int resources[] = {RLIMIT_STACK, RLIMIT_AS, RLIMIT_DATA, RLIMIT_CPU, RLIMIT_FSIZE, RLIMIT_NOFILE, RLIMIT_NPROC};
    struct rlimit limit;
    *err = 0;
    if (which < 0 || which > 6) {
        *err = EINVAL;
        return 0;
    }
    if (getrlimit(resources[which], &limit) != 0) {
        *err = errno;
        return 0;
    }
    return (uint64_t)limit.rlim_cur;
}

int32_t kovac_host_file_size_get(uint64_t *soft, uint64_t *hard) {
    struct rlimit limit;
    if (getrlimit(RLIMIT_FSIZE, &limit) != 0) return errno;
    *soft = (uint64_t)limit.rlim_cur;
    *hard = (uint64_t)limit.rlim_max;
    return 0;
}

int32_t kovac_host_file_size_set(uint64_t soft, uint64_t hard) {
    const struct rlimit limit = {(rlim_t)soft, (rlim_t)hard};
    return setrlimit(RLIMIT_FSIZE, &limit) == 0 ? 0 : errno;
}

bool kovac_host_ignore_xfsz(bool ignored) {
    struct sigaction action, before;
    memset(&action, 0, sizeof action);
    action.sa_handler = ignored ? SIG_IGN : SIG_DFL;
    sigemptyset(&action.sa_mask);
    if (sigaction(SIGXFSZ, &action, &before) != 0) return false;
    return before.sa_handler == SIG_IGN;
}

// ---- clocks ----

uint64_t kovac_host_cpu_ns(void) {
    struct timespec t;
    if (clock_gettime(CLOCK_PROCESS_CPUTIME_ID, &t) != 0) return 0;
    return (uint64_t)t.tv_sec * 1000000000 + (uint64_t)t.tv_nsec;
}

uint64_t kovac_host_now_ns(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (uint64_t)t.tv_sec * 1000000000 + (uint64_t)t.tv_nsec;
}
