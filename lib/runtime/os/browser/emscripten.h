// How C waits in a page: raylib's ordinary loop, which ends each frame in `emscripten_sleep` or `nanosleep`,
// runs as on a desktop. The first is Emscripten's JavaScript, which needs the whole program built for it, and
// the second turns in a circle there until the time has come, with the page frozen: these definitions come before
// both.
//
// The whole program has one stack here, `main`'s. While it waits, the page may call into C, as for sound or a
// key: such a call works below `main`'s frames, gives its part back before `main` goes on, and may not wait
// itself, as nothing under it can be suspended.
extern void kova_js_park(double ms);

static bool kova_browser_parked;

static void kova_browser_park(double ms) {
    if (kova_browser_parked)
        kova_panic("C that the page called while the program waited has to wait itself, which it can't", kova_caller);
    const int error = errno;
    kova_browser_parked = true;
    kova_js_park(ms);
    kova_browser_parked = false;
    errno = error;
}

// A sleep of a frame or less is one until the next frame: by a timer it would miss every other one.
KOVA_EXPORT void emscripten_sleep(unsigned ms) {
    kova_browser_park(ms <= 16 ? 0 : ms);
}

KOVA_EXPORT int nanosleep(const struct timespec *time, struct timespec *left) {
    if (time->tv_sec < 0 || time->tv_nsec < 0 || time->tv_nsec >= 1000000000) {
        errno = EINVAL;
        return -1;
    }
    const double ms = (double)time->tv_sec * 1e3 + (double)time->tv_nsec / 1e6;
    if (ms > 0) kova_browser_park(ms);
    if (left != NULL) *left = (struct timespec){0};
    return 0;
}
