// The end of the program and its last words (`os/sys.h`) on Windows. A fault's handler may make each call here.

// What a panic's exit code reads as: `STATUS_STACK_BUFFER_OVERRUN`, how a call of C's `abort()` ends too. That
// call would go through Windows' error reporting first, tens to hundreds of milliseconds, and
// `ExitProcess` runs every module's clean-up on a thread that may hold its lock.
KOVA_SYS void kova_sys_abort(void) {
    TerminateProcess(GetCurrentProcess(), (UINT)STATUS_STACK_BUFFER_OVERRUN);
    __builtin_trap();
}

// Odd while a panic's write is under way, and another number for each write: also where a fault cut one short,
// and its handler writes the rest. The one thread that prints a panic sets it.
static uint32_t kova_stderr_writes;

// A write to a pipe that is full waits for its reader, and no thread can give up its own. So a panic's
// first write starts this thread: it ends the process, as the panic would, once a write has stood still for
// a second. A panic that holds the loader's lock, as in a `DllMain`, goes without, as no thread starts
// meanwhile, and so does one for which the system can't make a thread.
static DWORD WINAPI kova_stderr_watch(void *unused) {
    (void)unused;
    for (uint32_t before = 0;;) {
        Sleep(1000);
        const uint32_t now = __atomic_load_n(&kova_stderr_writes, __ATOMIC_RELAXED);
        if (now == before && now % 2 != 0) kova_sys_abort();
        before = now;
    }
}

static bool kova_stderr_write(HANDLE to, bool console, const uint8_t *p, size_t n) {
    if (console) return kova_console_write(to, p, n);
    for (DWORD wrote; n != 0; p += wrote, n -= wrote)
        if (!WriteFile(to, p, (DWORD)n, &wrote, NULL) || wrote == 0) return false;
    return true;
}

// Windows writes one run of bytes a call: the parts of a line are put together, and more than fits goes in
// pieces, each of whole characters where the last part's are.
KOVA_SYS bool kova_sys_stderr(struct kova_sys_part *parts, size_t n, uint64_t *until) {
    const DWORD saved = GetLastError();
    const bool panic = kova_panics != 0;
    if (panic && *until == 0) {
        *until = 1;
        // With a stack of the usual size, as every DLL's code for a thread's start runs on it first.
        const HANDLE watch = CreateThread(NULL, 0, kova_stderr_watch, NULL, 0, NULL);
        if (watch != NULL) CloseHandle(watch);
    }
    if (panic) __atomic_store_n(&kova_stderr_writes, (kova_stderr_writes + 1) | 1, __ATOMIC_RELAXED);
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
    if (panic) __atomic_store_n(&kova_stderr_writes, kova_stderr_writes + 1, __ATOMIC_RELAXED);
    SetLastError(saved);
    return done;
}

KOVA_SYS void kova_sys_note(const char *path, const char *text) {
    wchar_t wide[MAX_PATH];
    if (!kova_wide(path, wide, MAX_PATH)) return;
    const HANDLE file = CreateFileW(wide, GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_DELETE, NULL, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL);
    if (file == INVALID_HANDLE_VALUE) return;
    (void)kova_stderr_write(file, false, (const uint8_t *)text, strlen(text));
    CloseHandle(file);
}
