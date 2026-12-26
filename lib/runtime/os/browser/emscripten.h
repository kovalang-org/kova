// How C waits in a page: raylib's ordinary loop, which ends each frame in `emscripten_sleep` or `nanosleep`,
// runs as on a desktop, and the program's other tasks run meanwhile. The first is Emscripten's JavaScript, which needs
// the whole program built for it, and the second turns in a circle there until the time has come, with the page frozen:
// these definitions come before both.
//
// The page can call C both while main waits and after it returns. Neither callback has a stack that can wait.
#define KOVA_SYS_MAIN_RETURN() do { kova_page_now = NULL; kova_page.running = false; } while (0)

// Such a wait is a task's as any other (`os/browser/tasks.h`).
// `ns`: 0 for until the page is drawn next.
static void kova_browser_park(uint64_t ns) {
    if (kova_page_now == NULL)
        kova_panic("a C callback from the page can't wait; return and let the page call again", kova_caller);
    const int error = errno;
    if (ns == 0) kova_page_wait_frame(kova_caller);
    else kova_io_park_until(NULL, kova_sys_monotonic() + ns, kova_caller);
    errno = error;
}

// A sleep of a frame or less is one until the next frame: by a timer it would miss every other one.
KOVA_EXPORT void emscripten_sleep(unsigned ms) {
    kova_browser_park(ms <= 16 ? 0 : (uint64_t)ms * 1000000);
}

KOVA_EXPORT int nanosleep(const struct timespec *time, struct timespec *left) {
    if (time->tv_sec < 0 || time->tv_nsec < 0 || time->tv_nsec >= 1000000000) {
        errno = EINVAL;
        return -1;
    }
    // Longer than a program runs, and no sum with the clock's time overflows.
    const uint64_t seconds = time->tv_sec > 1000000000 ? 1000000000 : (uint64_t)time->tv_sec;
    const uint64_t ns = seconds * 1000000000 + (uint64_t)time->tv_nsec;
    if (ns != 0) kova_browser_park(ns);
    if (left != NULL) *left = (struct timespec){0};
    return 0;
}
