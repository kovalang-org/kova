// The terminal (`core/terminal.h`) on Windows: the console this program runs in, whatever its standard streams are. A
// `tty::Terminal` is a handle of the console's keys; its screen is opened for each call, as another can be put up meanwhile.
//
// The console's modes are changed only as long as a call or a `tty::Raw` needs it, and by the one whose turn it is to
// read the keys: so no line is being read under a mode it didn't begin with. The newest request that lives sets them;
// the end of an older one leaves them as they are.
struct kova_tty_modes {
    DWORD in, out;
};

struct kova_tty_change {
    struct kova_tty_change *older, *newer;
    struct kova_tty_modes before;
};

static struct {
    struct kova_tty_change *top;
    HANDLE in, out; // while there is a change
    // What the first change found, for a panic, which waits for nobody: `changed` is set after it and unset before.
    struct kova_tty_modes first;
    bool changed;
} kova_tty;

// A program that a signal ends has to call it too: the thread that Windows makes for Ctrl-C, Ctrl-Break or a console that
// closes may.
KOVA_SYS void kova_tty_put_back(void) {
    if (!__atomic_load_n(&kova_tty.changed, __ATOMIC_ACQUIRE)) return;
    const DWORD saved = GetLastError();
    (void)SetConsoleMode(kova_tty.in, kova_tty.first.in);
    (void)SetConsoleMode(kova_tty.out, kova_tty.first.out);
    SetLastError(saved);
}

enum kova_tty_mode { KOVA_TTY_RAW, KOVA_TTY_LINE, KOVA_TTY_SECRET };

static struct kova_tty_modes kova_tty_wanted(struct kova_tty_modes found, enum kova_tty_mode mode) {
    const DWORD line = ENABLE_LINE_INPUT | ENABLE_ECHO_INPUT | ENABLE_PROCESSED_INPUT;
    struct kova_tty_modes m = {found.in & ~(DWORD)ENABLE_VIRTUAL_TERMINAL_INPUT, found.out};
    switch (mode) {
    case KOVA_TTY_RAW:
        // Every key as the bytes a terminal sends for it, Ctrl-C among them; `\n` goes down and stays in its column.
        m.in = (m.in & ~(line | ENABLE_WINDOW_INPUT | ENABLE_MOUSE_INPUT)) | ENABLE_VIRTUAL_TERMINAL_INPUT;
        m.out |= ENABLE_PROCESSED_OUTPUT | ENABLE_VIRTUAL_TERMINAL_PROCESSING | DISABLE_NEWLINE_AUTO_RETURN;
        break;
    case KOVA_TTY_LINE:
        m.in |= line;
        m.out = (m.out | ENABLE_PROCESSED_OUTPUT) & ~(DWORD)DISABLE_NEWLINE_AUTO_RETURN;
        break;
    case KOVA_TTY_SECRET:
        m.in &= ~line;
        break;
    }
    return m;
}

// A console set to work as those before Windows 10 did knows no sequences, for keys or for the screen: raw mode is then the
// rest, where the arrows and the like give nothing.
static bool kova_tty_apply(struct kova_tty_modes m, const char *at) {
    // A line that a stop left would take the keys.
    if (!(m.in & ENABLE_LINE_INPUT)) kova_console_line_drop(at);
    if (!SetConsoleMode(kova_tty.in, m.in) &&
        !((m.in & ENABLE_VIRTUAL_TERMINAL_INPUT) && SetConsoleMode(kova_tty.in, m.in & ~(DWORD)ENABLE_VIRTUAL_TERMINAL_INPUT))) return false;
    const DWORD sequences = ENABLE_VIRTUAL_TERMINAL_PROCESSING | DISABLE_NEWLINE_AUTO_RETURN;
    return SetConsoleMode(kova_tty.out, m.out) || ((m.out & sequences) && SetConsoleMode(kova_tty.out, m.out & ~sequences));
}

static void kova_tty_leave(void) {
    __atomic_store_n(&kova_tty.changed, false, __ATOMIC_RELEASE);
    CloseHandle(kova_tty.in);
    CloseHandle(kova_tty.out);
}

// Sets the mode, on the turn: 0, or Windows' error, with everything as it was.
static kova_sys_error kova_tty_begin(struct kova_tty_change *change, enum kova_tty_mode mode, const char *at) {
    if (kova_tty.top == NULL) {
        kova_tty.in = kova_console_open(L"CONIN$");
        kova_tty.out = kova_console_open(L"CONOUT$");
        kova_console_sequences(kova_tty.out); // or a first print meanwhile would, until the mode found is put back
    }
    *change = (struct kova_tty_change){.older = kova_tty.top};
    bool done = GetConsoleMode(kova_tty.in, &change->before.in) && GetConsoleMode(kova_tty.out, &change->before.out);
    kova_sys_error e = done ? 0 : (kova_sys_error)GetLastError();
    if (done) {
        if (kova_tty.top == NULL) {
            kova_tty.first = change->before;
            __atomic_store_n(&kova_tty.changed, true, __ATOMIC_RELEASE);
        }
        done = kova_tty_apply(kova_tty_wanted(change->before, mode), at);
        if (!done) {
            e = (kova_sys_error)GetLastError();
            (void)kova_tty_apply(change->before, at);
        }
    }
    if (done) {
        if (change->older != NULL) change->older->newer = change;
        kova_tty.top = change;
    } else if (kova_tty.top == NULL) {
        kova_tty_leave();
    }
    return e;
}

static void kova_tty_end(struct kova_tty_change *change, const char *at) {
    if (change->newer != NULL) {
        change->newer->before = change->before;
        change->newer->older = change->older;
    } else {
        (void)kova_tty_apply(change->before, at);
        kova_tty.top = change->older;
    }
    if (change->older != NULL) change->older->newer = change->newer;
    if (kova_tty.top == NULL) kova_tty_leave();
}

KOVA_SYS uint8_t kova_real_tty_open(int32_t *out, const char *at) {
    (void)at;
    const HANDLE in = kova_console_open(L"CONIN$");
    if (in == INVALID_HANDLE_VALUE) {
        const DWORD e = GetLastError();
        return e == ERROR_INVALID_HANDLE ? 5 : kova_os_failure((kova_sys_error)e); // the program has no console
    }
    *out = (int32_t)(intptr_t)in;
    return 0;
}

// The window's, not that of all the lines it can scroll through.
KOVA_SYS uint8_t kova_real_tty_size(int32_t fd, uint16_t *columns, uint16_t *rows) {
    if (!kova_tty_is(fd)) return 4;
    const HANDLE out = kova_console_open(L"CONOUT$");
    CONSOLE_SCREEN_BUFFER_INFO now;
    const bool known = out != INVALID_HANDLE_VALUE && GetConsoleScreenBufferInfo(out, &now);
    const uint8_t failure = known ? 0 : kova_os_failure((kova_sys_error)GetLastError());
    if (out != INVALID_HANDLE_VALUE) CloseHandle(out);
    if (!known) return failure;
    *columns = (uint16_t)(now.srWindow.Right - now.srWindow.Left + 1);
    *rows = (uint16_t)(now.srWindow.Bottom - now.srWindow.Top + 1);
    return 0;
}

// Takes the next line of the bytes for `*line`; false, with nothing taken, where it isn't all there yet.
static bool kova_tty_take_line(size_t longest, kova_string *line, uint8_t *result) {
    const size_t count = kova_keyboard.count;
    const uint8_t *const from = count == 0 ? NULL : kova_keyboard.bytes + kova_keyboard.at;
    const uint8_t *const end = count == 0 ? NULL : memchr(from, '\n', count);
    if (end == NULL && !kova_keyboard.cut && !kova_keyboard.ended) return false;
    const size_t n = end == NULL ? count : (size_t)(end - from);
    struct kova_bytes got = {0};
    *result = count == 0 ? 200 : n > longest ? 201 : 0;
    kova_put(&got, count == 0 ? (const uint8_t *)"" : from, *result == 0 ? n : 0);
    if (count == 0) {
        kova_keyboard.ended = false;
    } else {
        // All of what is left goes by the one way that frees it.
        const size_t used = n + (end != NULL);
        kova_keyboard.at += used - 1;
        kova_keyboard.count -= used - 1;
        uint8_t last;
        (void)kova_console_take(&last, 1);
    }
    if (*result != 0) {
        kova_bytes_free(got);
        return true;
    }
    kova_drop_string(line);
    *line = kova_bytes_string(got);
    return true;
}

KOVA_SYS uint8_t kova_real_tty_read_line(const struct kova_stop *stop, int32_t fd, bool secret, size_t longest, kova_string *line, const char *at) {
    if (!kova_tty_is(fd)) return 4;
    for (;;) {
        uint8_t result = kova_claim_take(&kova_keyboard.turn, true, stop, at);
        if (result != 0) return result;
        struct kova_tty_change change;
        const kova_sys_error e = kova_tty_begin(&change, secret ? KOVA_TTY_SECRET : KOVA_TTY_LINE, at);
        if (e != 0) {
            kova_claim_give(&kova_keyboard.turn);
            return kova_os_failure(e);
        }
        uint8_t failure = 0;
        while (failure == 0 && !kova_tty_take_line(longest, line, &result))
            failure = secret ? kova_console_secret(kova_tty.in, stop, at) : kova_console_line(stop, at);
        kova_tty_end(&change, at);
        kova_claim_give(&kova_keyboard.turn);
        if (failure == KOVA_CONSOLE_INTERRUPTED) {
            // To every program in the console, as Ctrl-C goes where it isn't read. Each gets it on a thread of its own,
            // some time later: it ends this one, or requests a stop. Where it does neither, another line is read.
            (void)GenerateConsoleCtrlEvent(CTRL_C_EVENT, 0);
            failure = kova_stop_sleep(stop, 1000 * UINT64_C(1000000), at);
            if (failure == 0) continue;
        }
        if (failure == KOVA_CONSOLE_ASKED) continue;
        return failure != 0 ? failure : result;
    }
}

// It needs no copy of the terminal: -1.
KOVA_SYS uint8_t kova_real_tty_raw(int32_t fd, int32_t *copy, void **mode, const char *at) {
    if (!kova_tty_is(fd)) return 4;
    struct kova_tty_change *const change = kova_alloc(sizeof *change, at);
    (void)kova_claim_take(&kova_keyboard.turn, true, NULL, at);
    const kova_sys_error e = kova_tty_begin(change, KOVA_TTY_RAW, at);
    kova_claim_give(&kova_keyboard.turn);
    if (e != 0) {
        free(change);
        return kova_os_failure(e);
    }
    *copy = -1;
    *mode = change;
    return 0;
}

KOVA_SYS void kova_real_tty_put_back(int32_t fd, void *mode) {
    (void)fd;
    static const char at[] = "the end of a tty::Raw";
    (void)kova_claim_take(&kova_keyboard.turn, true, NULL, at);
    kova_tty_end(mode, at);
    kova_claim_give(&kova_keyboard.turn);
    free(mode);
}

KOVA_SYS void kova_real_tty_close(int32_t fd) {
    CloseHandle(kova_handle(fd));
}
