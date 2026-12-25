// Printing, to standard output and standard error (`stdout::print`), apart from the other streams (`os/sys.h`).

// Windows' own `STATUS_PIPE_BROKEN`, an exit code no program has by chance.
#define KOVA_EXIT_PIPE_BROKEN 0xC000014Bu

// What is printed to a console by standard output, by standard error and by a `tty::Terminal`.
struct kova_print_stream {
    struct kova_word_lock lock;
    // The start of a character whose rest the next print brings: a program that prints through a buffer cuts one
    // wherever that is full, and a console would show each half as U+FFFD.
    uint8_t cut[4];
    size_t n;
};
static struct kova_print_stream kova_print_streams[3];

// Colours and the like, which a console window of the program's own has off. It stays on after the program. A library
// leaves the console as its host has it, and a console that knows no such thing shows the bytes of each sequence.
static void kova_console_sequences(HANDLE to) {
#ifndef KOVA_LIBRARY
    static bool set;
    DWORD mode;
    if (!__atomic_exchange_n(&set, true, __ATOMIC_RELAXED) && GetConsoleMode(to, &mode))
        (void)SetConsoleMode(to, mode | ENABLE_PROCESSED_OUTPUT | ENABLE_VIRTUAL_TERMINAL_PROCESSING);
#else
    (void)to;
#endif
}

#define KOVA_CONSOLE_PRINT ((size_t)1 << 16)

// Prints what `s` holds and then the bytes at `items`, but for a last character that is cut short: 0, or Windows'
// error. Each print goes to the console as one, up to `KOVA_CONSOLE_PRINT` bytes, so that another thread's comes before it
// or after; and with no lock held, since a console waits as long as someone selects text in it.
static kova_sys_error kova_print_console(HANDLE to, struct kova_print_stream *s, const uint8_t *items, size_t count, const char *at) {
    kova_console_sequences(to);
    while (count != 0) {
        size_t piece = count;
        if (count > KOVA_CONSOLE_PRINT) piece = KOVA_CONSOLE_PRINT - kova_utf8_cut(items, KOVA_CONSOLE_PRINT);
        const uint8_t *const end = items + piece;
        count -= piece;
        kova_word_lock_take(&s->lock);
        while (items != end && (*items & 0xc0) == 0x80 && kova_utf8_cut(s->cut, s->n) != 0) s->cut[s->n++] = *items++;
        uint8_t first[sizeof s->cut];
        size_t before = 0, whole = 0;
        if (items != end || kova_utf8_cut(s->cut, s->n) == 0) {
            before = s->n;
            memcpy(first, s->cut, before);
            s->n = kova_utf8_cut(items, (size_t)(end - items));
            memcpy(s->cut, end - s->n, s->n);
            whole = (size_t)(end - items) - s->n;
        }
        kova_word_lock_drop(&s->lock);
        // As many units as bytes, at the most.
        wchar_t few[KOVA_CONSOLE_PIECE], *const wide = before + whole <= KOVA_CONSOLE_PIECE ? few : kova_alloc((before + whole) * sizeof *wide, at);
        int units = before == 0 ? 0 : MultiByteToWideChar(CP_UTF8, 0, (const char *)first, (int)before, wide, sizeof first);
        if (whole != 0) units += MultiByteToWideChar(CP_UTF8, 0, (const char *)items, (int)whole, wide + units, (int)whole);
        const bool done = kova_console_units(to, wide, units);
        const kova_sys_error e = done ? 0 : (kova_sys_error)GetLastError();
        if (wide != few) free(wide);
        if (!done) return e;
        items = end;
    }
    return 0;
}

// The failure of a write to standard output or standard error. Standard output's reader has gone, as one that has seen
// enough does: the program ends, saying nothing. In a library that is for the host to decide.
static uint8_t kova_print_failure(bool stderr_stream, kova_sys_error e) {
#ifndef KOVA_LIBRARY
    if (!stderr_stream && (e == ERROR_NO_DATA || e == ERROR_BROKEN_PIPE)) {
        kova_tty_put_back();
        TerminateProcess(GetCurrentProcess(), KOVA_EXIT_PIPE_BROKEN);
    }
#else
    (void)stderr_stream;
#endif
    return kova_os_failure(e);
}

// A stop ends a print before it starts, and never one that waits for a full pipe's reader. What is left to say on standard
// error is written though the program is asked to stop, as on every system.
KOVA_RT uint8_t kova_os_print_write(void *stop, bool stderr_stream, const uint8_t *items, size_t count, const char *at) {
    if (count == 0) return 0;
    const int stopped = kova_stop_reason(stop);
    if (stopped != 0 && !stderr_stream) return (uint8_t)stopped;
    const HANDLE to = GetStdHandle(stderr_stream ? STD_ERROR_HANDLE : STD_OUTPUT_HANDLE);
    if (to == NULL || to == INVALID_HANDLE_VALUE) return kova_os_failure(ERROR_INVALID_HANDLE);
    DWORD mode;
    if (GetConsoleMode(to, &mode)) {
        const kova_sys_error e = kova_print_console(to, &kova_print_streams[stderr_stream], items, count, at);
        return e == 0 ? 0 : kova_print_failure(stderr_stream, e);
    }
    while (count != 0) {
        DWORD wrote;
        const kova_sys_error e = kova_write_once(to, items, (DWORD)(count < 1 << 30 ? count : 1 << 30), &wrote);
        if (e != 0) return kova_print_failure(stderr_stream, e);
        items += wrote;
        count -= wrote;
        // A full pipe that whoever made it set not to wait takes nothing, and no event says when it will.
        if (wrote == 0) {
            const uint8_t reason = kova_stop_sleep(stopped == 0 ? stop : NULL, 1000000, at);
            if (reason != 0) return reason;
        }
    }
    return 0;
}
