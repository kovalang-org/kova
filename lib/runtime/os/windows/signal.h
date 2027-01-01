// The signals of the real OS that a stop lists (`core/signals.h`) on Windows, which has none: a console tells its programs of
// Ctrl-C, Ctrl-Break and its own end, and a program can ask it how large it is. Any other signal can be listed, and
// never comes.
//
// Windows calls `kova_console_event` on a thread it makes for each event, holding a lock of its own that
// `SetConsoleCtrlHandler` takes too. So that function takes no lock and waits for nobody: it leaves the event to a thread of
// the runtime's, `kova_signal_main`, which requests every stop that lists it. An event that no stop holds ends the program, as it
// would without the runtime.
//
// A library has none of this: its host may unload it, and Windows would still call it. There no stop is ever requested.
#ifdef KOVA_LIBRARY
__attribute__((unused)) static void kova_signals_start(void) {}

KOVA_SYS int kova_real_signals_hold(uint64_t held, const char *at) {
    (void)held, (void)at;
    return 0;
}

KOVA_SYS void kova_real_signals_let_go(uint64_t held) {
    (void)held;
}
#else
enum { KOVA_INTERRUPT = 2, KOVA_TERMINATE = 15, KOVA_HANGUP = 1, KOVA_WINDOW_CHANGE = 28 };

KOVA_STATE struct {
    // How many stops hold each signal, by number less 1: written under `kova_signals.lock`, and read by Windows' thread too.
    uint32_t count[KOVA_SIGNALS];
    uint64_t came; // bit `n - 1`: the signal numbered `n`, which the thread hasn't seen yet
    HANDLE arrived; // made with the first stop, as the thread is
} kova_signal_holds;

static bool kova_signal_held(int number) {
    return __atomic_load_n(&kova_signal_holds.count[number - 1], __ATOMIC_ACQUIRE) != 0;
}

static BOOL WINAPI kova_console_event(DWORD event) {
    // The others are a log-off and a shutdown, which Windows tells few programs of.
    const int number = event == CTRL_C_EVENT ? KOVA_INTERRUPT : event == CTRL_CLOSE_EVENT ? KOVA_HANGUP : KOVA_TERMINATE;
    const bool ends = event != CTRL_C_EVENT && event != CTRL_BREAK_EVENT;
    if (!kova_signal_held(number)) {
        // Windows' own part is asked next, and ends the process.
        kova_tty_put_back();
        return FALSE;
    }
    __atomic_fetch_or(&kova_signal_holds.came, UINT64_C(1) << (number - 1), __ATOMIC_RELEASE);
    SetEvent(kova_signal_holds.arrived);
    // Windows ends the process as soon as this returns, or some seconds later if it doesn't: the time the program has.
    if (ends) Sleep(INFINITE);
    return TRUE;
}

// From the start on, so that a program that ends by an event leaves the terminal as it found it, and before the program's C
// can ask for the same: whoever asked last is told first.
static void kova_signals_start(void) {
    (void)SetConsoleCtrlHandler(kova_console_event, TRUE);
}

// The size of the console's window, or 0 where there is none.
static uint32_t kova_window_size(void) {
    uint16_t columns, rows;
    int32_t console;
    if (kova_real_tty_open(&console, "a window's size") != 0) return 0;
    const bool known = kova_real_tty_size(console, &columns, &rows) == 0;
    kova_real_tty_close(console);
    return known ? (uint32_t)columns << 16 | rows : 0;
}

// How often it is asked for while a stop lists its change: Windows tells only whoever reads the console's keys.
#define KOVA_WINDOW_MS 100

static void *kova_signal_main(void *unused) {
    (void)unused;
    kova_sys_thread_name("kova-signals");
    uint32_t size = 0;
    for (;;) {
        // The size is first asked for when the change is first listed, so one right after may go unseen.
        const bool watches = kova_signal_held(KOVA_WINDOW_CHANGE);
        if (!watches) size = 0;
        else if (size == 0) size = kova_window_size();
        (void)WaitForSingleObject(kova_signal_holds.arrived, watches ? KOVA_WINDOW_MS : INFINITE);
        uint64_t came = __atomic_exchange_n(&kova_signal_holds.came, 0, __ATOMIC_ACQUIRE);
        if (watches) {
            const uint32_t now = kova_window_size();
            if (now != 0 && size != 0 && now != size) came |= UINT64_C(1) << (KOVA_WINDOW_CHANGE - 1);
            if (now != 0) size = now;
        }
        for (; came != 0; came &= came - 1) {
            const int b = __builtin_ctzll(came);
            kova_word_lock_take(&kova_signals.lock);
            const bool held = kova_signal_holds.count[b] > 0;
            if (held) kova_signals_request(b, 0, NULL, NULL);
            kova_word_lock_drop(&kova_signals.lock);
            if (held || b == KOVA_WINDOW_CHANGE - 1) continue;
            // The last stop let go since it came: it does what it does to a program without one.
            kova_tty_put_back();
            TerminateProcess(GetCurrentProcess(), STATUS_CONTROL_C_EXIT);
        }
    }
    return NULL;
}

static void kova_window_watch(void *event) {
    kova_wake_check();
    SetEvent(event);
}

// A program may be started with Ctrl-C off, as the first of a new group is and what `start /b` runs: whoever started it so
// keeps the console's keys to others, and it stays off here, though a stop lists it.
KOVA_SYS int kova_real_signals_hold(uint64_t held, const char *at) {
    if (kova_signal_holds.arrived == NULL) {
        kova_signal_holds.arrived = CreateEventW(NULL, FALSE, FALSE, NULL);
        if (kova_signal_holds.arrived == NULL) kova_panic("the system can't make the event signals arrive by", at);
        // Registration is locked; the thread reads atomic counts and waits on its event.
        if (kova_sys_thread_launch(NULL, 0, kova_signal_main, NULL) != 0) kova_panic("the system can't start the thread signals arrive on", at);
    }
    for (uint64_t left = held; left != 0; left &= left - 1) (void)__atomic_fetch_add(&kova_signal_holds.count[__builtin_ctzll(left)], 1, __ATOMIC_ACQ_REL);
    if (held >> (KOVA_WINDOW_CHANGE - 1) & 1) kova_after_drop(kova_window_watch, kova_signal_holds.arrived);
    return 0;
}

KOVA_SYS void kova_real_signals_let_go(uint64_t held) {
    for (; held != 0; held &= held - 1) (void)__atomic_fetch_sub(&kova_signal_holds.count[__builtin_ctzll(held)], 1, __ATOMIC_ACQ_REL);
}
#endif
