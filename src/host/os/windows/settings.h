// ---- process settings ----
// Windows has neither POSIX's signals nor its limits.

void kovac_host_restore_open_files(void) {}

void kovac_host_set_launch_signal(int32_t which, bool ignored) {
    (void)which;
    (void)ignored;
}

uint64_t kovac_host_soft_limit(int32_t which, int32_t *err) {
    *err = which < 0 || which > 6 ? EINVAL : 0;
    return UINT64_MAX;
}

int32_t kovac_host_file_size_get(uint64_t *soft, uint64_t *hard) {
    *soft = *hard = UINT64_MAX;
    return 0;
}

int32_t kovac_host_file_size_set(uint64_t soft, uint64_t hard) {
    (void)soft;
    (void)hard;
    return ENOSYS;
}

bool kovac_host_ignore_xfsz(bool ignored) {
    (void)ignored;
    return false;
}

// A child ends with this process by the job both are in.
int32_t kovac_host_hold(int32_t parent, int32_t guard, bool keep_open) {
    (void)parent;
    (void)guard;
    (void)keep_open;
    return 0;
}

// ---- clocks ----

uint64_t kovac_host_cpu_ns(void) {
    FILETIME made, ended, kernel, user;
    if (!GetProcessTimes(GetCurrentProcess(), &made, &ended, &kernel, &user)) return 0;
    return (((uint64_t)kernel.dwHighDateTime << 32 | kernel.dwLowDateTime) + ((uint64_t)user.dwHighDateTime << 32 | user.dwLowDateTime)) * 100;
}

uint64_t kovac_host_now_ns(void) {
    LARGE_INTEGER frequency, ticks;
    (void)QueryPerformanceFrequency(&frequency);
    (void)QueryPerformanceCounter(&ticks);
    const uint64_t f = (uint64_t)frequency.QuadPart, t = (uint64_t)ticks.QuadPart;
    return t / f * 1000000000 + t % f * 1000000000 / f;
}
