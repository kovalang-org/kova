// The clocks and waits of `os/sys.h` on Windows.

// Windows' own clock for this: it never goes back, and counts while the system sleeps.
KOVA_SYS uint64_t kova_sys_monotonic(void) {
    static uint64_t frequency; // ticks a second, the same as long as the system runs
    uint64_t f = __atomic_load_n(&frequency, __ATOMIC_RELAXED);
    LARGE_INTEGER ticks;
    if (f == 0) {
        (void)QueryPerformanceFrequency(&ticks); // it and the next never fail since Windows XP
        f = (uint64_t)ticks.QuadPart;
        __atomic_store_n(&frequency, f, __ATOMIC_RELAXED);
    }
    (void)QueryPerformanceCounter(&ticks);
    const uint64_t t = (uint64_t)ticks.QuadPart;
    if (f == 10000000) return t * 100; // almost every machine's
    return t / f * 1000000000 + t % f * 1000000000 / f;
}

// `FILETIME`: 100 ns each since 1601-01-01T00:00:00Z, 11,644,473,600 s before 1970.
KOVA_SYS uint32_t kova_sys_wall(int64_t *seconds) {
    FILETIME now;
    GetSystemTimePreciseAsFileTime(&now);
    const uint64_t t = (uint64_t)now.dwHighDateTime << 32 | now.dwLowDateTime;
    *seconds = (int64_t)(t / 10000000) - INT64_C(11644473600);
    return (uint32_t)(t % 10000000) * 100;
}

// The milliseconds of a wait until the monotonic clock reads `until`, rounded up. One of more than
// 49 days ends early, and the caller, which looks at the clock, waits again.
static DWORD kova_wait_ms(uint64_t until) {
    if (until == UINT64_MAX) return INFINITE;
    const uint64_t now = kova_sys_monotonic();
    const uint64_t ns = until > now ? until - now : 0;
    const uint64_t ms = ns / 1000000 + (ns % 1000000 != 0);
    return ms < INFINITE ? (DWORD)ms : INFINITE - 1;
}

KOVA_SYS void kova_sys_address_wait_until(uint32_t *word, uint32_t expected, uint64_t until) {
    const DWORD saved = GetLastError();
    (void)WaitOnAddress(word, &expected, sizeof expected, kova_wait_ms(until));
    SetLastError(saved);
}

KOVA_SYS void kova_sys_address_wait(uint32_t *word, uint32_t expected) {
    kova_sys_address_wait_until(word, expected, UINT64_MAX);
}

// Neither reads the memory at the address. For more than one, all: any of the rest finds its word
// unchanged and waits again.
KOVA_SYS void kova_sys_address_release(uint32_t *word, int n) {
    if (n == 1) WakeByAddressSingle(word);
    else WakeByAddressAll(word);
}

// An event, or the handle of a process: what `WaitForMultipleObjects` takes.
struct kova_sys_ready {
    HANDLE handle;
};

// Windows' handles have 32 bits that count, and are widened with their sign.
static HANDLE kova_handle(int32_t h) {
    return (HANDLE)(intptr_t)h;
}

// A timer that ends within a millisecond of its time, where a wait's own limit ends at the system's
// next tick, up to 16 ms late; NULL where the system has none to give.
static HANDLE kova_timer_new(void) {
    return CreateWaitableTimerExW(NULL, NULL, CREATE_WAITABLE_TIMER_HIGH_RESOLUTION, TIMER_MODIFY_STATE | SYNCHRONIZE);
}

// The panic of a post or a wait that Windows refuses: C in the program has closed the wakeup's handle,
// so no post could end a wait on it any more.
__attribute__((noreturn, cold, noinline)) static void kova_wakeup_gone(void);

// A handle to wait for is taken, as an auto-reset event is, only if it is the one that ended the wait:
// the first in the list of those that are ready. So a post is the first, and one that comes after a wait has
// ended for another reason is the next wait's.
//
// The timer's time is a span, not a date, which someone could set back. Windows stops such a timer while the system
// sleeps, though the clock goes on: the wait then ends as late as that sleep was long.
KOVA_SYS void kova_sys_wait(const struct kova_sys_wakeup *w, const struct kova_sys_ready *on, size_t n, uint64_t until) {
    const DWORD saved = GetLastError();
    HANDLE all[KOVA_SYS_READY_MAX + 2];
    DWORD count = 0, ms = INFINITE;
    if (w != NULL) all[count++] = kova_handle(w->os[0]);
    HANDLE timer = NULL;
    if (until != UINT64_MAX) {
        const uint64_t now = kova_sys_monotonic();
        if (until > now) timer = w == NULL ? kova_timer_new() : kova_handle(w->os[1]);
        const LARGE_INTEGER due = {.QuadPart = -(int64_t)((until - now) / 100 + 1)};
        if (timer != NULL && SetWaitableTimer(timer, &due, 0, NULL, NULL, FALSE)) all[count++] = timer;
        else ms = kova_wait_ms(until);
    }
    for (size_t i = 0; i < n; i++) all[count++] = on[i].handle;
    if (count == 0) Sleep(ms);
    else if (WaitForMultipleObjects(count, all, FALSE, ms) == WAIT_FAILED) kova_wakeup_gone();
    if (w == NULL && timer != NULL) CloseHandle(timer);
    SetLastError(saved);
}

// The event of this thread's overlapped calls, one at a time: each is over before the wait for it returns. Made at the
// first, and given back with the thread's wakeup. NULL where Windows has none to give. Windows takes back an earlier
// call's signal as it starts one.
static _Thread_local HANDLE kova_wait_done;

static HANDLE kova_wait_event(void) {
    if (kova_wait_done == NULL) kova_wait_done = CreateEventW(NULL, TRUE, FALSE, NULL);
    return kova_wait_done;
}

KOVA_SYS kova_sys_error kova_sys_wakeup_open(struct kova_sys_wakeup *w) {
    if (w->os[0] != 0) return 0;
    const DWORD saved = GetLastError();
    const HANDLE event = CreateEventW(NULL, FALSE, FALSE, NULL);
    const kova_sys_error e = event == NULL ? (kova_sys_error)GetLastError() : 0;
    if (event != NULL) {
        w->os[0] = (int32_t)(intptr_t)event;
        w->os[1] = (int32_t)(intptr_t)kova_timer_new(); // 0: this thread's waits end at the system's tick
    }
    SetLastError(saved);
    return e;
}

KOVA_SYS void kova_sys_wakeup_post(const struct kova_sys_wakeup *w) {
    kova_wake_check();
    if (!SetEvent(kova_handle(w->os[0]))) kova_wakeup_gone();
}

KOVA_SYS void kova_sys_wakeup_close(struct kova_sys_wakeup *w) {
    kova_posts_end(w);
    if (kova_wait_done != NULL) CloseHandle(kova_wait_done);
    kova_wait_done = NULL;
    if (w->os[0] == 0) return;
    const DWORD saved = GetLastError();
    CloseHandle(kova_handle(w->os[0]));
    if (w->os[1] != 0) CloseHandle(kova_handle(w->os[1]));
    *w = (struct kova_sys_wakeup){0};
    SetLastError(saved);
}
