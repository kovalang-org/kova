// Printing, to standard output and standard error (`stdout::print`), apart from the other streams (`os/sys.h`).

// Windows' own `STATUS_PIPE_BROKEN`, an exit code no program has by chance.
#define KOVA_EXIT_PIPE_BROKEN 0xC000014Bu

// Standard output and standard error, as printing has them.
//
// One write to a stream at a time. A pipe may be open for overlapped I/O, as one of an SSH server's: a
// `WriteFile` that isn't waits there for the end of any write to the pipe, and would return with its own still
// under way. And a console takes a long text in pieces, which another thread's would come between.
struct kova_print_stream {
    struct kova_word_lock lock;
    // The start of a character whose rest the next print brings: a program that prints through a buffer cuts one
    // wherever that is full, and a console would show each half as U+FFFD.
    uint8_t cut[4];
    size_t n;
};
static struct kova_print_stream kova_print_streams[2];

// Prints what `s` holds and then the bytes at `items`, but for a last character that is cut short.
static bool kova_print_console(HANDLE to, struct kova_print_stream *s, const uint8_t *items, size_t count) {
#ifndef KOVA_LIBRARY
    // Colours and the like, which a console window of the program's own has off. It stays on after the program.
    static bool set;
    DWORD mode;
    if (!__atomic_exchange_n(&set, true, __ATOMIC_RELAXED) && GetConsoleMode(to, &mode))
        (void)SetConsoleMode(to, mode | ENABLE_PROCESSED_OUTPUT | ENABLE_VIRTUAL_TERMINAL_PROCESSING);
#endif
    while (count != 0 && (*items & 0xc0) == 0x80 && kova_utf8_cut(s->cut, s->n) != 0) {
        s->cut[s->n++] = *items++;
        count--;
    }
    if (count == 0 && kova_utf8_cut(s->cut, s->n) != 0) return true;
    const size_t keep = kova_utf8_cut(items, count);
    const bool done = kova_console_write(to, s->cut, s->n) && kova_console_write(to, items, count - keep);
    memcpy(s->cut, items + count - keep, keep);
    s->n = keep;
    return done;
}

// A stop ends a print before it starts, and never one that waits for a full pipe's reader, as no thread
// can give up its own write. What is left to say on standard error is written though the program is asked
// to stop, as on every system.
KOVA_RT uint8_t kova_os_print_write(void *stop, bool stderr_stream, const uint8_t *items, size_t count, const char *at) {
    if (count == 0) return 0;
    const int stopped = kova_stop_reason(stop);
    if (stopped != 0 && !stderr_stream) return (uint8_t)stopped;
    const HANDLE to = GetStdHandle(stderr_stream ? STD_ERROR_HANDLE : STD_OUTPUT_HANDLE);
    if (to == NULL || to == INVALID_HANDLE_VALUE) return kova_os_failure(ERROR_INVALID_HANDLE);
    struct kova_print_stream *const s = &kova_print_streams[stderr_stream];
    DWORD mode;
    const bool console = GetConsoleMode(to, &mode);
    while (count != 0) {
        DWORD wrote = (DWORD)(count < 1 << 30 ? count : 1 << 30);
        kova_word_lock_take(&s->lock);
        const bool done = console ? kova_print_console(to, s, items, wrote) : WriteFile(to, items, wrote, &wrote, NULL);
        const DWORD e = done ? 0 : GetLastError();
        kova_word_lock_drop(&s->lock);
        if (!done) {
#ifndef KOVA_LIBRARY
            // The reader has gone, as one that has seen enough does: the program ends, saying nothing. In a
            // library that is for the host to decide.
            if (!stderr_stream && (e == ERROR_NO_DATA || e == ERROR_BROKEN_PIPE)) {
                kova_tty_put_back();
                TerminateProcess(GetCurrentProcess(), KOVA_EXIT_PIPE_BROKEN);
            }
#endif
            return kova_os_failure((kova_sys_error)e);
        }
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
