// Reading from a console, by its lines or, in raw mode, by its keys, as bytes of UTF-8 with `\n` at a line's end.
//
// A line. Windows edits and echoes it, in a call that returns at its end, which can't be waited for in another way. So
// another thread makes the call, and a stop leaves it there, with what was typed so far, to the next read: nothing is lost,
// however often a program stops one. The call has to end where something else is to read the keys, as raw mode, a child
// or a library's host: Windows has no way to get at what was typed of the line, which is lost, and only that. The call
// could be made to return by a character typed for it, but another program that reads the console may be the one to get that.
//
// A key. The console's handle is ready while anything is there, and what there is comes without a wait.

#define KOVA_CONSOLE_LINE 16384 // the units one call gives at most; a longer line comes by several
#define KOVA_CTRL_D 4
#define KOVA_CTRL_Z 0x1a
// Beside a failure and a stop's reason: someone asks for the turn; Ctrl-C ended a secret.
enum { KOVA_CONSOLE_ASKED = 254, KOVA_CONSOLE_INTERRUPTED = 255 };

BOOL WINAPI ReadConsoleInputExW(HANDLE console, PINPUT_RECORD records, DWORD room, LPDWORD count, USHORT flags);
#define KOVA_CONSOLE_NO_WAIT 2 // `CONSOLE_READ_NOWAIT`

struct kova_console_line {
    HANDLE in, over; // over: an event
    DWORD count, e;
    BOOL ok;
    wchar_t units[KOVA_CONSOLE_LINE];
};

// A process has one console. In blocks of Windows' own heap, as the checking heap would count one of the runtime's.
static struct {
    struct kova_claim turn; // over the rest
    // Bytes that no read has asked for yet, `count` from `at` on.
    uint8_t *bytes;
    size_t at, count, room;
    bool cut; // Ctrl-D ended them, with no `\n`
    bool ended; // after them, the end: a read that gives nothing
    struct kova_console_line *line; // the call that reads one, or NULL
    // What was typed of a secret that hasn't ended, which no other read gets: `KOVA_CONSOLE_LINE` units of room, or NULL.
    wchar_t *secret;
    DWORD secret_count;
    wchar_t half; // the first of a surrogate pair, whose other half the next key brings
} kova_keyboard;

static bool kova_console_is(HANDLE h) {
    DWORD mode;
    return GetFileType(h) == FILE_TYPE_CHAR && GetConsoleMode(h, &mode);
}

static void *kova_console_room(void *old, size_t size) {
    void *const p = old == NULL ? HeapAlloc(GetProcessHeap(), 0, size) : HeapReAlloc(GetProcessHeap(), 0, old, size);
    if (p == NULL) kova_panic("out of memory", "a read from the console");
    return p;
}

// Adds the units to the bytes, U+FFFD for half a surrogate pair without its other.
static void kova_console_put(const wchar_t *p, size_t n) {
    const size_t most = 3 * (n + 1);
    if (kova_keyboard.count == 0) kova_keyboard.at = 0;
    if (kova_keyboard.at + kova_keyboard.count + most > kova_keyboard.room) {
        kova_keyboard.room = 2 * kova_keyboard.room + most;
        kova_keyboard.bytes = kova_console_room(kova_keyboard.bytes, kova_keyboard.room);
    }
    for (size_t i = 0; i < n; i++) {
        wchar_t pair[2] = {kova_keyboard.half, p[i]};
        const bool high = p[i] >= 0xd800 && p[i] < 0xdc00, low = p[i] >= 0xdc00 && p[i] < 0xe000, half = kova_keyboard.half != 0;
        if (half && !low) pair[0] = 0xfffd;
        if (!half && low) pair[1] = 0xfffd;
        kova_keyboard.half = high ? p[i] : 0;
        const size_t from = half ? 0 : 1, to = high ? 1 : 2;
        if (from < to)
            kova_keyboard.count += kova_wide_bytes(pair + from, to - from, kova_keyboard.bytes + kova_keyboard.at + kova_keyboard.count);
    }
}

static void kova_console_secret_drop(void) {
    if (kova_keyboard.secret != NULL) HeapFree(GetProcessHeap(), 0, kova_keyboard.secret);
    kova_keyboard.secret = NULL;
    kova_keyboard.secret_count = 0;
}

// At most `count` of the bytes, or 0 at the end.
static size_t kova_console_take(uint8_t *items, size_t count) {
    const size_t n = count < kova_keyboard.count ? count : kova_keyboard.count;
    if (kova_keyboard.count == 0) kova_keyboard.ended = false;
    if (n != 0) memcpy(items, kova_keyboard.bytes + kova_keyboard.at, n);
    kova_keyboard.at += n;
    kova_keyboard.count -= n;
    if (kova_keyboard.count == 0) {
        kova_keyboard.cut = false;
        if (kova_keyboard.bytes != NULL) HeapFree(GetProcessHeap(), 0, kova_keyboard.bytes);
        kova_keyboard.bytes = NULL;
        kova_keyboard.room = kova_keyboard.at = 0;
    }
    return n;
}

static HANDLE kova_console_open(const wchar_t *name) {
    return CreateFileW(name, GENERIC_READ | GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE, NULL, OPEN_EXISTING, 0, NULL);
}

static INPUT_RECORD kova_console_key(WORD key, wchar_t unit) {
    return (INPUT_RECORD){.EventType = KEY_EVENT,
                          .Event.KeyEvent = {.bKeyDown = TRUE, .wRepeatCount = 1, .wVirtualKeyCode = key, .uChar.UnicodeChar = unit}};
}

static void kova_console_line_main(void *p) {
    struct kova_console_line *const l = p;
    CONSOLE_READCONSOLE_CONTROL ends = {.nLength = sizeof ends, .dwCtrlWakeupMask = 1u << KOVA_CTRL_D};
    l->count = 0; // which a call that is cancelled leaves as it is
    SetLastError(0);
    l->ok = ReadConsoleW(l->in, l->units, KOVA_CONSOLE_LINE, &l->count, &ends);
    l->e = GetLastError();
    SetEvent(l->over); // the last of `*l`
}

// Adds what the call that is over gave to the bytes: 0, or the failure. The rest of a line longer than its room, which
// Windows keeps with the handle, is another call's.
static uint8_t kova_console_line_end(const char *at) {
    struct kova_console_line *const l = kova_keyboard.line;
    const size_t n = l->ok ? l->count : 0;
    const wchar_t last = n == 0 ? 0 : l->units[n - 1];
    if (last == KOVA_CTRL_D) {
        kova_keyboard.cut = n > 1;
        kova_keyboard.ended = n == 1;
        kova_console_put(l->units, n - 1);
    } else if (last == '\n' || last == '\r') {
        // As Windows' own reads of files have it, a line that Ctrl-Z starts is the end.
        if (l->units[0] == KOVA_CTRL_Z) {
            kova_keyboard.ended = true;
        } else {
            const size_t text = n - (last == '\n' && n > 1 && l->units[n - 2] == '\r' ? 2 : 1);
            l->units[text] = '\n';
            kova_console_put(l->units, text + 1);
        }
    } else if (n != 0) {
        kova_console_put(l->units, n);
        ResetEvent(l->over);
        kova_thread_go(kova_console_line_main, l, at);
        return 0;
    } else if (l->ok && l->e != ERROR_OPERATION_ABORTED) {
        kova_keyboard.ended = true;
    }
    const uint8_t failure = l->ok ? 0 : kova_os_failure((kova_sys_error)l->e);
    CloseHandle(l->in);
    CloseHandle(l->over);
    HeapFree(GetProcessHeap(), 0, l);
    kova_keyboard.line = NULL;
    return failure;
}

// Ends the call that reads a line, if there is one. Windows gives the next line to a call that was only cancelled, until the
// call's handle is closed; so each line has a handle of its own. The close ends every other read of the console too, as
// Ctrl-C does, so this is only for where it has to be. The caller has another handle open: as a program closes its last,
// the console forgets what else was typed.
static void kova_console_line_drop(const char *at) {
    while (kova_keyboard.line != NULL) {
        const struct kova_console_line *const l = kova_keyboard.line;
        // Again until it is over, as there is nothing to cancel before the other thread has begun.
        while (WaitForSingleObject(l->over, 0) != WAIT_OBJECT_0) {
            (void)CancelIoEx(l->in, NULL);
            (void)WaitForSingleObject(l->over, 1);
        }
        (void)kova_console_line_end(at);
    }
}

// Waits for the next line of the console, whose mode is the one for lines, and adds it to the bytes: 0, also once Ctrl-D cuts
// it or it is the end; the reason of `stop`; `KOVA_CONSOLE_ASKED`; or the failure. The turn is the caller's.
static uint8_t kova_console_line(const struct kova_stop *stop, const char *at) {
    kova_console_secret_drop();
    const size_t before = kova_keyboard.count;
    const struct kova_sys_ready asked = {kova_claim_asked(&kova_keyboard.turn)};
    // Ctrl-C drops the line, as on every system, and where the program lives on, another is read.
    while (kova_keyboard.line != NULL || (kova_keyboard.count == before && !kova_keyboard.ended)) {
        struct kova_console_line *l = kova_keyboard.line;
        if (l == NULL) {
            const HANDLE in = kova_console_open(L"CONIN$");
            if (in == INVALID_HANDLE_VALUE) return kova_os_failure((kova_sys_error)GetLastError());
            kova_keyboard.line = l = kova_console_room(NULL, sizeof *l);
            l->in = in;
            l->over = kova_claim_event(false);
            kova_thread_go(kova_console_line_main, l, at);
        }
        const struct kova_sys_ready on[] = {{l->over}, asked};
        uint8_t why = 0;
        while (why == 0 && WaitForSingleObject(l->over, 0) != WAIT_OBJECT_0) {
            why = (uint8_t)kova_wait_on(on, 2, stop, at);
            if (why == 0 && WaitForSingleObject(asked.handle, 0) == WAIT_OBJECT_0) why = KOVA_CONSOLE_ASKED;
        }
        if (WaitForSingleObject(l->over, 0) != WAIT_OBJECT_0) {
#ifdef KOVA_LIBRARY
            // Its host reads the console too, and no thread outlives a call of a library.
            kova_console_line_drop(at);
            if (kova_keyboard.count != before || kova_keyboard.ended) return 0;
#endif
            return why;
        }
        const uint8_t failure = kova_console_line_end(at);
        if (failure != 0) return failure;
    }
    return 0;
}

// The unit that the record types, if it does: a key's as it goes down, or the character that digits typed with Alt make, as
// Alt goes up, which is also how a terminal sends one that the keyboard has no key for. A 0, as Ctrl-Space types, is told
// from the keys that type nothing by the scan code that it lacks.
static bool kova_console_typed(const INPUT_RECORD *r, wchar_t *unit) {
    if (r->EventType != KEY_EVENT) return false;
    const KEY_EVENT_RECORD *const k = &r->Event.KeyEvent;
    *unit = k->uChar.UnicodeChar;
    const bool ctrl = k->dwControlKeyState & (LEFT_CTRL_PRESSED | RIGHT_CTRL_PRESSED);
    return k->bKeyDown ? *unit != 0 || (k->wVirtualScanCode == 0 && (ctrl || k->wVirtualKeyCode == 0)) : *unit != 0 && k->wVirtualKeyCode == VK_MENU;
}

// The records that are there, at most `room`, once there are some: how many into `*n`, and 0, the reason of `stop`,
// `KOVA_CONSOLE_ASKED`, or the failure.
static uint8_t kova_console_records(HANDLE in, INPUT_RECORD *records, DWORD room, DWORD *n, const struct kova_stop *stop, const char *at) {
    const struct kova_sys_ready on[] = {{in}, {kova_claim_asked(&kova_keyboard.turn)}};
    for (int why = kova_stop_reason(stop);; why = kova_wait_on(on, 2, stop, at)) {
        if (why != 0) return (uint8_t)why;
        if (WaitForSingleObject(on[1].handle, 0) == WAIT_OBJECT_0) return KOVA_CONSOLE_ASKED;
        if (!ReadConsoleInputExW(in, records, room, n, KOVA_CONSOLE_NO_WAIT)) return kova_os_failure((kova_sys_error)GetLastError());
        if (*n != 0) return 0;
    }
}

// Adds the next keys to the bytes, about as many as `count` asks for: what is left in the console is there for others.
static uint8_t kova_console_keys(HANDLE in, size_t count, const struct kova_stop *stop, const char *at) {
    INPUT_RECORD records[64];
    kova_console_secret_drop();
    kova_console_line_drop(at); // where C in the program has changed the mode meanwhile
    while (kova_keyboard.count == 0) {
        DWORD n;
        const uint8_t failure = kova_console_records(in, records, count < 64 ? (DWORD)count : 64, &n, stop, at);
        if (failure != 0) return failure;
        for (DWORD i = 0; i < n; i++) {
            wchar_t unit;
            if (!kova_console_typed(&records[i], &unit)) continue;
            WORD times = records[i].Event.KeyEvent.wRepeatCount;
            do kova_console_put(&unit, 1);
            while (times-- > 1);
        }
    }
    return 0;
}

// The next line, of which nothing shows, into the bytes, as `kova_console_line`; also `KOVA_CONSOLE_INTERRUPTED`. The
// console's mode is that of single keys, and what edits a line is few: Backspace, and Escape or Ctrl-U for all of it.
static uint8_t kova_console_secret(HANDLE in, const struct kova_stop *stop, const char *at) {
    if (kova_keyboard.secret == NULL) kova_keyboard.secret = kova_console_room(NULL, KOVA_CONSOLE_LINE * sizeof(wchar_t));
    for (;;) {
        INPUT_RECORD record;
        DWORD n;
        wchar_t unit;
        // One at a time: after the line's end they are another's.
        const uint8_t failure = kova_console_records(in, &record, 1, &n, stop, at);
        if (failure != 0) {
            if (kova_keyboard.secret_count == 0) kova_console_secret_drop();
            return failure;
        }
        if (!kova_console_typed(&record, &unit)) continue;
        wchar_t *const line = kova_keyboard.secret;
        DWORD *const count = &kova_keyboard.secret_count;
        switch (unit) {
        case 3:
            kova_console_secret_drop();
            return KOVA_CONSOLE_INTERRUPTED;
        case '\b':
        case 0x7f:
            if (*count != 0) (*count)--;
            if (*count != 0 && line[*count] >= 0xdc00 && line[*count] < 0xe000) (*count)--;
            continue;
        case 0x15:
        case 0x1b:
            *count = 0;
            continue;
        case KOVA_CTRL_D:
            kova_keyboard.cut = *count != 0;
            kova_keyboard.ended = *count == 0;
            break;
        case '\r':
        case '\n':
            if (*count != 0 && line[0] == KOVA_CTRL_Z) {
                kova_keyboard.ended = true;
                *count = 0;
            } else {
                line[(*count)++] = '\n';
            }
            break;
        default:
            line[(*count)++] = unit;
            if (*count == KOVA_CONSOLE_LINE) {
                kova_console_put(line, *count);
                *count = 0;
            }
            continue;
        }
        kova_console_put(line, *count);
        kova_console_secret_drop();
        return 0;
    }
}

// The next bytes of the console: how many, 0 at the end, or the failure, negative.
static int64_t kova_console_read(HANDLE in, uint8_t *items, size_t count, const struct kova_stop *stop, const char *at) {
    for (;;) {
        uint8_t failure = kova_claim_take(&kova_keyboard.turn, false, stop, at);
        if (failure != 0) return -(int64_t)failure;
        int64_t n = 0;
        if (kova_keyboard.count == 0 && !kova_keyboard.ended) {
            DWORD mode;
            if (!GetConsoleMode(in, &mode)) failure = kova_os_failure((kova_sys_error)GetLastError());
            else failure = mode & ENABLE_LINE_INPUT ? kova_console_line(stop, at) : kova_console_keys(in, count, stop, at);
        }
        if (failure == 0) n = (int64_t)kova_console_take(items, count);
        kova_claim_give(&kova_keyboard.turn);
        if (failure != KOVA_CONSOLE_ASKED) return failure != 0 ? -(int64_t)failure : n;
    }
}

// Before a child that may read the console starts, no read of a line that a stop has left is there to take what is typed
// for it, and what this program has got of the console but given to no read goes back to the front of its keys. A read under way
// goes on, beside the child's, as on every system.
KOVA_SYS void kova_console_give_back(const char *at) {
    if (!kova_claim_try(&kova_keyboard.turn)) return;
    const HANDLE in = kova_console_open(L"CONIN$");
    kova_console_secret_drop();
    kova_console_line_drop(at);
    if (in != INVALID_HANDLE_VALUE && kova_keyboard.count != 0) {
        const size_t bytes = kova_keyboard.count;
        wchar_t *const wide = kova_console_room(NULL, bytes * sizeof *wide);
        const int units = MultiByteToWideChar(CP_UTF8, 0, (const char *)kova_keyboard.bytes + kova_keyboard.at, (int)bytes, wide, (int)bytes);
        DWORD later = 0, wrote;
        (void)GetNumberOfConsoleInputEvents(in, &later);
        INPUT_RECORD *const records = kova_console_room(NULL, ((size_t)units + later) * sizeof *records);
        for (int i = 0; i < units; i++) records[i] = wide[i] == '\n' ? kova_console_key(VK_RETURN, '\r') : kova_console_key(0, wide[i]);
        if (later != 0 && !ReadConsoleInputExW(in, records + units, later, &later, KOVA_CONSOLE_NO_WAIT)) later = 0;
        if (WriteConsoleInputW(in, records, (DWORD)units + later, &wrote)) {
            kova_keyboard.count = 0;
            (void)kova_console_take(NULL, 0);
        }
        HeapFree(GetProcessHeap(), 0, records);
        HeapFree(GetProcessHeap(), 0, wide);
    }
    if (in != INVALID_HANDLE_VALUE) CloseHandle(in);
    kova_claim_give(&kova_keyboard.turn);
}
