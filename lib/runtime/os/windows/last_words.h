// The end of the program and its last words (`os/sys.h`) on Windows. A fault's handler may make each call here.

// What a panic's exit code reads as: `STATUS_STACK_BUFFER_OVERRUN`, how a call of C's `abort()` ends too. That
// call would go through Windows' error reporting first, tens to hundreds of milliseconds, and
// `ExitProcess` runs every module's clean-up on a thread that may hold its lock.
KOVA_SYS void kova_sys_abort(void) {
    TerminateProcess(GetCurrentProcess(), (UINT)STATUS_STACK_BUFFER_OVERRUN);
    __builtin_trap();
}

// A synchronous write to a full pipe can't give itself a deadline. Once a panic starts
// printing, the process is going to abort anyway: end it at the message's deadline even
// if a write never returns. Under the loader lock (as in DllMain) or out of memory, no
// thread can start. Still print: that very failure can be what the panic has to report.
static DWORD WINAPI kova_stderr_watch(void *deadline) {
    const uint64_t until = (uintptr_t)deadline;
    const uint64_t now = kova_sys_monotonic() / 1000000;
    if (now < until) Sleep((DWORD)(until - now));
    kova_sys_abort();
}

// One write to what isn't a console: how many of the `n` bytes were taken into `*wrote`, and Windows' error, or 0.
//
// A handle this program was given may be open for overlapped I/O, as the one pipe that an SSH server gives for both
// standard streams, and Windows waits for such a write by the handle, which any other write to the pipe that ends lets
// go too: the call would return with its bytes still to be read, and a panic would end the process with them. So a
// write has an event of its own, or looks at its own state where Windows has no event to give. Neither changes
// anything where the handle isn't open that way. A file on a disk would be written from its start on like this, so it
// is written where it stands, and one that is open for overlapped I/O, which stands nowhere, at its end.
static kova_sys_error kova_write_once(HANDLE to, const uint8_t *p, DWORD n, DWORD *wrote) {
    OVERLAPPED call = {0};
    *wrote = 0;
    if (GetFileType(to) == FILE_TYPE_DISK) {
        if (WriteFile(to, p, n, wrote, NULL)) return 0;
        const DWORD e = GetLastError();
        if (e != ERROR_INVALID_PARAMETER) return (kova_sys_error)e;
        call.Offset = call.OffsetHigh = UINT32_MAX;
    }
    call.hEvent = CreateEventW(NULL, TRUE, FALSE, NULL);
    kova_sys_error e = WriteFile(to, p, n, NULL, &call) ? 0 : (kova_sys_error)GetLastError();
    if (e == ERROR_IO_PENDING) {
        e = 0;
        while (__atomic_load_n(&call.Internal, __ATOMIC_ACQUIRE) == (DWORD)STATUS_PENDING)
            if (call.hEvent != NULL) WaitForSingleObject(call.hEvent, INFINITE);
            else Sleep(1);
    }
    if (e == 0 && !GetOverlappedResult(to, &call, wrote, FALSE)) e = (kova_sys_error)GetLastError();
    if (call.hEvent != NULL) CloseHandle(call.hEvent);
    return e;
}

static bool kova_stderr_write(HANDLE to, bool console, const uint8_t *p, size_t n) {
    if (console) return kova_console_write(to, p, n);
    for (DWORD wrote; n != 0; p += wrote, n -= wrote)
        if (kova_write_once(to, p, (DWORD)n, &wrote) != 0 || wrote == 0) return false;
    return true;
}

// Windows writes one run of bytes a call: the parts of a line are put together, and more than fits goes in
// pieces, each of whole characters where the last part's are.
KOVA_SYS bool kova_sys_stderr(struct kova_sys_part *parts, size_t n, uint64_t *until) {
    const DWORD saved = GetLastError();
    if (kova_panics != 0 && *until == 0) {
        *until = kova_sys_monotonic() / 1000000 + 1000;
        // With a stack of the usual size, as every DLL's code for a thread's start runs on it first.
        const HANDLE watch = CreateThread(NULL, 0, kova_stderr_watch, (void *)(uintptr_t)*until, 0, NULL);
        if (watch != NULL) CloseHandle(watch);
    }
    const HANDLE to = GetStdHandle(STD_ERROR_HANDLE);
    DWORD mode;
    bool done = to != NULL && to != INVALID_HANDLE_VALUE;
    const bool console = done && GetConsoleMode(to, &mode);
    uint8_t line[1024];
    size_t used = 0;
    for (size_t i = 0; i < n && done; i++) {
        const uint8_t *p = parts[i].p;
        for (size_t left = parts[i].n; left != 0 && done;) {
            const size_t room = sizeof line - used, piece = left < room ? left : room;
            memcpy(line + used, p, piece);
            used += piece;
            p += piece;
            left -= piece;
            if (used < sizeof line) continue;
            const size_t cut = kova_utf8_cut(line, used);
            done = kova_stderr_write(to, console, line, used - cut);
            memmove(line, line + used - cut, cut);
            used = cut;
        }
    }
    done = done && kova_stderr_write(to, console, line, used);
    SetLastError(saved);
    return done;
}

KOVA_SYS void kova_sys_note(const char *path, struct kova_sys_part text) {
    wchar_t wide[MAX_PATH];
    if (!kova_wide(path, wide, MAX_PATH)) return;
    const HANDLE file = CreateFileW(wide, GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_DELETE, NULL, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL);
    if (file == INVALID_HANDLE_VALUE) return;
    (void)kova_stderr_write(file, false, text.p, text.n);
    CloseHandle(file);
}
