// How Windows is told to start a program, and what its end means. The compiler starts its tools by this too, so nothing here
// needs more of the runtime than a string, a failure's code and memory.

// ── Pipes ───────────────────────────────────────────────────────────────────────────────────

// As much as a pipe of Linux's takes before a write waits.
#define KOVA_PIPE_ROOM 65536

// Not in the headers. Windows' own `CreatePipe` makes this call, and has since Windows 7.
NTSTATUS NTAPI NtCreateNamedPipeFile(PHANDLE out, ULONG access, POBJECT_ATTRIBUTES what, PIO_STATUS_BLOCK io, ULONG share, ULONG how,
                                     ULONG options, ULONG by_messages, ULONG read_by_messages, ULONG no_wait, ULONG most, ULONG in_room,
                                     ULONG out_room, const LARGE_INTEGER *limit);

// A pipe without a name, so that nobody else can open it. No child inherits either end. `overlapped`: the reader's is this
// program's own for good, and open for overlapped calls (`streams.h`), which Windows' own `CreatePipe` makes none for.
static uint8_t kova_pipe_new(HANDLE *in, HANDLE *out, bool overlapped) {
    static const wchar_t pipes[] = L"\\Device\\NamedPipe\\";
    const ULONG share = FILE_SHARE_READ | FILE_SHARE_WRITE;
    const LARGE_INTEGER limit = {.QuadPart = -1200000000}; // of a wait for the pipe, which nobody makes
    HANDLE all;
    IO_STATUS_BLOCK io;
    NTSTATUS s = kova_nt_open(&all, NULL, (struct kova_opening){.at = pipes, .units = sizeof pipes / sizeof *pipes - 1});
    if (!NT_SUCCESS(s)) return kova_status_failure(s);
    UNICODE_STRING none = {0};
    OBJECT_ATTRIBUTES what;
    InitializeObjectAttributes(&what, &none, 0, all, NULL);
    s = NtCreateNamedPipeFile(in, GENERIC_READ | FILE_WRITE_ATTRIBUTES | SYNCHRONIZE, &what, &io, share, FILE_CREATE,
                              overlapped ? 0 : FILE_SYNCHRONOUS_IO_NONALERT, 0, 0, 0, 1, KOVA_PIPE_ROOM, KOVA_PIPE_ROOM, &limit);
    CloseHandle(all);
    if (!NT_SUCCESS(s)) return kova_status_failure(s);
    InitializeObjectAttributes(&what, &none, 0, *in, NULL);
    s = NtCreateFile(out, GENERIC_WRITE | FILE_READ_ATTRIBUTES | SYNCHRONIZE, &what, &io, NULL, 0, share, FILE_OPEN,
                     FILE_NON_DIRECTORY_FILE | FILE_SYNCHRONOUS_IO_NONALERT, NULL, 0);
    if (NT_SUCCESS(s)) return 0;
    CloseHandle(*in);
    return kova_status_failure(s);
}

// ── A child's environment ───────────────────────────────────────────────────────────────────

// As Windows takes it: `NAME=value` one after the other, each with a NUL behind it, `units` in all, and one more NUL. In
// the order of their names, whose case doesn't count, as Windows keeps them. Its own, `=C:`, a drive's directory, go to a
// child too.
struct kova_env {
    wchar_t *at;
    size_t units;
};

static size_t kova_env_name(const wchar_t *variable) {
    const wchar_t *const end = wcschr(variable + 1, '=');
    return end == NULL ? wcslen(variable) : (size_t)(end - variable);
}

// Below 0, 0 or above, as the variable comes before the name, has it, or comes after.
static int kova_env_order(const wchar_t *variable, const wchar_t *name, size_t n) {
    return CompareStringOrdinal(variable, (int)kova_env_name(variable), name, (int)n, TRUE) - CSTR_EQUAL;
}

// Takes out every variable of that name or, for `others`, every one but those.
static void kova_env_remove(struct kova_env *e, const wchar_t *name, size_t n, bool others) {
    size_t kept = 0;
    for (size_t i = 0, size; i < e->units; i += size) {
        size = wcslen(e->at + i) + 1;
        if ((kova_env_order(e->at + i, name, n) == 0) != others) continue;
        memmove(e->at + kept, e->at + i, size * sizeof *e->at);
        kept += size;
    }
    e->units = kept;
}

static const wchar_t *kova_env_find(const struct kova_env *e, const wchar_t *name, size_t n) {
    for (size_t i = 0; i < e->units; i += wcslen(e->at + i) + 1) {
        const wchar_t *const v = e->at + i;
        if (kova_env_order(v, name, n) == 0 && v[n] == '=') return v + n + 1;
    }
    return NULL;
}

static const wchar_t kova_system_root[] = L"SystemRoot";
#define KOVA_SYSTEM_ROOT (sizeof kova_system_root / sizeof *kova_system_root - 1)

// This program's environment, the changes, valid (`kova_process_valid`), applied in order: 0, or 4 where one isn't WTF-8.
// `clear` leaves `SystemRoot`, without which Windows' own DLLs don't work: a socket couldn't be made.
static uint8_t kova_env_of(struct kova_env *e, const kova_string *steps, const kova_string *values, size_t step_count, const char *at) {
    wchar_t *const now = GetEnvironmentStringsW();
    if (now == NULL) return kova_os_failure((kova_sys_error)GetLastError());
    size_t units = 0, room = 2, longest = 0;
    while (now[units] != 0) units += wcslen(now + units) + 1;
    room += units;
    for (size_t i = 0; i < step_count; i++) {
        const size_t n = steps[i].len + values[i].len + 2;
        room += n;
        if (n > longest) longest = n;
    }
    *e = (struct kova_env){kova_alloc(room * sizeof *e->at, at), units};
    if (units != 0) memcpy(e->at, now, units * sizeof *now);
    FreeEnvironmentStringsW(now);
    wchar_t *const text = kova_alloc((longest + 1) * sizeof *text, at);
    uint8_t failure = 0;
    for (size_t i = 0; i < step_count && failure == 0; i++) {
        if (steps[i].ptr[0] == '*') {
            kova_env_remove(e, kova_system_root, KOVA_SYSTEM_ROOT, true);
            continue;
        }
        const size_t n = kova_wide_units(steps[i].ptr + 1, steps[i].len - 1, text, longest + 1);
        if (n == SIZE_MAX || n > KOVA_PATH_MAX) {
            failure = 4;
            break;
        }
        kova_env_remove(e, text, n, false);
        if (steps[i].ptr[0] != '+') continue;
        text[n] = '=';
        const size_t v = kova_wide_units(values[i].ptr, values[i].len, text + n + 1, longest - n);
        if (v == SIZE_MAX) {
            failure = 4;
            break;
        }
        const size_t size = n + 1 + v + 1;
        size_t to = 0;
        while (to < e->units && kova_env_order(e->at + to, text, n) < 0) to += wcslen(e->at + to) + 1;
        memmove(e->at + to + size, e->at + to, (e->units - to) * sizeof *text);
        memcpy(e->at + to, text, size * sizeof *text);
        e->units += size;
    }
    free(text);
    e->at[e->units] = e->at[e->units + 1] = 0; // an empty one has two
    if (failure != 0) {
        free(e->at);
        e->at = NULL;
    }
    return failure;
}

// ── Finding a program ───────────────────────────────────────────────────────────────────────

// A program goes by its name without these, which are those that Windows starts by themselves or, the last two, by `cmd`. The
// variable `PATHEXT` isn't read: it adds what only a shell starts.
static const char *const kova_program_ends[] = {".com", ".exe", ".bat", ".cmd"};
#define KOVA_PROGRAM_ENDS (sizeof kova_program_ends / sizeof *kova_program_ends)
#define KOVA_BATCH_ENDS 2 // from here on

// Which of them the `n` units at `p` end in; `KOVA_PROGRAM_ENDS` for none.
static size_t kova_program_end(const wchar_t *p, size_t n) {
    size_t k = 0;
    for (; k < KOVA_PROGRAM_ENDS; k++) {
        bool same = n >= 4;
        for (size_t i = 0; same && i < 4; i++) {
            const wchar_t c = p[n - 4 + i];
            same = (c >= 'A' && c <= 'Z' ? c | 32 : c) == kova_program_ends[k][i];
        }
        if (same) break;
    }
    return k;
}

// 0 where a file this program may run is at `p`, or why not, as POSIX has it: a directory is `PermissionDenied`.
static uint8_t kova_runnable(const struct kova_path *p) {
    if (p->literal) return 4;
    HANDLE h;
    const NTSTATUS s = kova_path_open(&h, p, p->units, (struct kova_opening){.access = FILE_EXECUTE, .options = p->dir ? FILE_DIRECTORY_FILE : 0});
    // `STATUS_IO_REPARSE_TAG_NOT_HANDLED`: a program of Windows' store, as `winget`, whose file only `CreateProcessW` can read.
    if ((uint32_t)s == 0xc0000279) return 0;
    if (!NT_SUCCESS(s)) return kova_path_failure(s, p);
    struct kova_facts f;
    const uint8_t failure = kova_facts(h, &f);
    CloseHandle(h);
    return failure != 0 ? failure : f.kind == 1 ? 0 : 6;
}

// The program at the path `name`, from the directory `base` (NULL: the current one), its end added where it has none: the
// path, by `free`, and which end was added, `KOVA_PROGRAM_ENDS` for none; NULL: the failure. A name without an end is
// tried last as it is, as beside `npm.cmd` there is an `npm` for another system's shell.
static struct kova_path *kova_program_at(kova_string name, const struct kova_path *base, size_t *added, uint8_t *failure, const char *at) {
    *added = KOVA_PROGRAM_ENDS;
    struct kova_path *p = kova_path_job(0, name, base, base == NULL ? 0 : base->units, failure, at);
    if (p == NULL) return NULL;
    if (!p->dir && !p->literal && kova_program_end(p->at, p->units) == KOVA_PROGRAM_ENDS) {
        uint8_t *const longer = kova_alloc(name.len + 4, at);
        memcpy(longer, name.ptr, name.len);
        for (size_t k = 0; k < KOVA_PROGRAM_ENDS; k++) {
            uint8_t ignored;
            memcpy(longer + name.len, kova_program_ends[k], 4);
            struct kova_path *const q = kova_path_job(0, (kova_string){longer, name.len + 4, 0}, base, base == NULL ? 0 : base->units, &ignored, at);
            if (q != NULL && kova_runnable(q) == 0) {
                free(longer);
                free(p);
                *added = k;
                return q;
            }
            free(q);
        }
        free(longer);
    }
    *failure = kova_runnable(p);
    if (*failure == 0) return p;
    free(p);
    return NULL;
}

// The program `name`, a name alone, as the environment `e` finds it: in the first entry of its `PATH` that has it and hangs
// on nothing, neither on the working directory nor on the drive that is on. NULL: in none. An entry may be in quotes.
static struct kova_path *kova_program_find(kova_string name, const struct kova_env *e, const char *at) {
    const wchar_t *path = kova_env_find(e, L"PATH", 4);
    if (path == NULL || name.len == 0) return NULL;
    struct kova_path *found = NULL;
    wchar_t *const entry = kova_alloc((wcslen(path) + 1) * sizeof *entry, at);
    while (found == NULL && *path != 0) {
        size_t n = 0;
        for (bool quoted = false; *path != 0 && (quoted || *path != ';'); path++) {
            if (*path == '"') quoted = !quoted;
            else entry[n++] = *path == '/' ? '\\' : *path;
        }
        if (*path != 0) path++;
        entry[n] = 0;
        if (n < 3 || !((kova_wide_drive(entry) && entry[2] == '\\') || (entry[0] == '\\' && entry[1] == '\\' && entry[2] != '\\'))) continue;
        entry[n++] = '\\';
        const size_t before = kova_wide_bytes(entry, n, NULL);
        uint8_t *const text = kova_alloc(before + name.len, at);
        kova_wide_bytes(entry, n, text);
        memcpy(text + before, name.ptr, name.len);
        size_t added;
        uint8_t ignored;
        found = kova_program_at((kova_string){text, before + name.len, 0}, NULL, &added, &ignored, at);
        free(text);
    }
    free(entry);
    return found;
}

// Whether the program is a path, not a name to look up. `C:x` is neither, and found nowhere.
static bool kova_program_is_path(kova_string name) {
    for (size_t i = 0; i < name.len; i++)
        if (name.ptr[i] == '/' || name.ptr[i] == '\\') return true;
    return false;
}

// ── The command line ────────────────────────────────────────────────────────────────────────
// Windows gives a child one text, which it takes apart itself, almost always by the rules of Microsoft's C library.
struct kova_line {
    wchar_t *at; // with room for all that comes
    size_t units;
};

static void kova_line_put(struct kova_line *l, const wchar_t *p, size_t n) {
    memcpy(l->at + l->units, p, n * sizeof *p);
    l->units += n;
}

static void kova_line_unit(struct kova_line *l, wchar_t c) {
    l->at[l->units++] = c;
}

// The most units that an argument of `bytes` bytes takes, with the space before it.
static size_t kova_line_room(size_t bytes) {
    return 8 * bytes + 3;
}

static void kova_line_slashes(struct kova_line *l, size_t n) {
    while (n-- > 0) kova_line_unit(l, '\\');
}

// One argument as C reads it back: in quotes where it holds a space or is empty, and also where it holds what some C
// libraries read as the names of files or as a quote outside of quotes, as that of Git's own shell does. A `\` is itself but
// in front of a quote.
//
// `batch`: `cmd` reads the line first, by rules of its own, in which a quote always opens or closes and a `%` starts a
// variable's name inside quotes too. So a quote is doubled, whatever isn't known to be harmless goes in quotes, and before a `%`
// comes `%%cd:~,%`'s start: with it, that is a piece, no units long, of a variable that is always set, and what follows
// can't be another's name. As Rust's library does it, but for the characters beyond ASCII: `cmd` ends an argument at each that
// Unicode calls a space.
static void kova_line_argument(struct kova_line *l, const wchar_t *a, size_t n, bool batch) {
    bool quoted = n == 0 || (batch && a[n - 1] == '\\');
    for (size_t i = 0; i < n && !quoted; i++) {
        const wchar_t c = a[i];
        const bool plain = (c >= '0' && c <= '9') || ((c | 32) >= 'a' && (c | 32) <= 'z') || (c != 0 && c < 0x80 && strchr("#$+-./:@\\_", c) != NULL);
        quoted = batch ? !plain : wcschr(L" \t\n\v\"*?[{~'", c) != NULL;
    }
    size_t slashes = 0;
    if (quoted) kova_line_unit(l, '"');
    for (size_t i = 0; i < n; i++) {
        const wchar_t c = a[i];
        if (c == '"') {
            kova_line_slashes(l, slashes);
            kova_line_unit(l, batch ? '"' : '\\');
        }
        if (c == '%' && batch) kova_line_put(l, L"%%cd:~,", 7);
        slashes = c == '\\' ? slashes + 1 : 0;
        kova_line_unit(l, c);
    }
    if (quoted) {
        kova_line_slashes(l, slashes);
        kova_line_unit(l, '"');
    }
}

// The most `cmd` reads.
#define KOVA_BATCH_LINE 8191

// What starts the program: `script` is a batch file's path, or NULL, and `name` what the caller called it, the first argument.
// NULL where the name has a quote in it, or an argument isn't WTF-8 or can't be given to a batch file: `cmd` ends its line at
// a line's end, and is lost over a line longer than it reads.
static wchar_t *kova_line_new(kova_string name, const wchar_t *script, const kova_string *args, size_t arg_count, const char *at) {
    static const wchar_t shell[] = L"cmd.exe /e:ON /v:OFF /d /c \"";
    const size_t named = script == NULL ? 0 : wcslen(script);
    size_t room = sizeof shell / sizeof *shell + kova_line_room(name.len > named ? name.len : named) + 2, longest = name.len;
    for (size_t i = 0; i < arg_count; i++) {
        room += kova_line_room(args[i].len);
        if (args[i].len > longest) longest = args[i].len;
    }
    wchar_t *const one = kova_alloc((longest + 1) * sizeof *one, at);
    struct kova_line l = {kova_alloc(room * sizeof *l.at, at), 0};
    size_t n = kova_wide_units(name.ptr, name.len, one, longest + 1);
    bool ok = n != SIZE_MAX;
    // The first is read more simply, up to the next quote. No file's name holds one, but a path can that `..` takes it out of.
    // With `\` alone: `cmd` looks for its options from the line's start on, and would find `/Windows`.
    ok = ok && (script != NULL || wcschr(one, '"') == NULL);
    if (ok && script == NULL) {
        for (size_t i = 0; i < n; i++)
            if (one[i] == '/') one[i] = '\\';
        kova_line_unit(&l, '"');
        kova_line_put(&l, one, n);
        kova_line_unit(&l, '"');
    } else if (ok) {
        // `/c` takes the first and the last quote off, and the rest as it is.
        kova_line_put(&l, shell, sizeof shell / sizeof *shell - 1);
        kova_line_unit(&l, '"');
        for (size_t i = 0; i < named; i++) {
            if (script[i] == '%') kova_line_put(&l, L"%%cd:~,", 7);
            kova_line_unit(&l, script[i]);
        }
        kova_line_unit(&l, '"');
    }
    for (size_t i = 0; i < arg_count && ok; i++) {
        n = kova_wide_units(args[i].ptr, args[i].len, one, longest + 1);
        ok = n != SIZE_MAX && (script == NULL || wcspbrk(one, L"\r\n") == NULL);
        if (!ok) break;
        kova_line_unit(&l, ' ');
        kova_line_argument(&l, one, n, script != NULL);
    }
    if (script != NULL) kova_line_unit(&l, '"');
    l.at[l.units] = 0;
    free(one);
    if (ok && (script == NULL || l.units <= KOVA_BATCH_LINE)) return l.at;
    free(l.at);
    return NULL;
}

// ── What a child is given ───────────────────────────────────────────────────────────────────

// `p` as Win32 spells it, by `free`: `C:\a`, which every program understands, where Win32 reads that as the same path, and
// `\\?\C:\a` where it doesn't, as it is too long or a name ends in a dot or is a device's. `*plain`: which.
static wchar_t *kova_win32_path(const struct kova_path *p, bool *plain, const char *at) {
    wchar_t *const text = kova_alloc((p->units + 1) * sizeof *text, at);
    const bool share = _wcsnicmp(p->at + 4, L"UNC\\", 4) == 0;
    const size_t cut = share ? 6 : 4;
    memcpy(text, p->at + cut, (p->units + 1 - cut) * sizeof *text);
    if (share) text[0] = '\\';
    wchar_t same[MAX_PATH];
    const DWORD n = GetFullPathNameW(text, MAX_PATH, same, NULL);
    *plain = n != 0 && n < MAX_PATH && wcscmp(text, same) == 0;
    if (!*plain) {
        memcpy(text, p->at, (p->units + 1) * sizeof *text);
        text[1] = '\\';
    }
    return text;
}

static uint8_t kova_process_null(HANDLE *out) {
    SECURITY_ATTRIBUTES inherited = {sizeof inherited, NULL, TRUE};
    *out = CreateFileW(L"\\\\.\\NUL", GENERIC_READ | GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE, &inherited, OPEN_EXISTING, 0, NULL);
    if (*out != INVALID_HANDLE_VALUE) return 0;
    *out = NULL;
    return kova_os_failure((kova_sys_error)GetLastError());
}

// ── Starting ────────────────────────────────────────────────────────────────────────────────

// A child `std::process` started: a `process::Child`'s, and `run`'s while it runs.
struct kova_child {
    HANDLE process; // NULL: detached
    // What a kill ends beside it: all it started, for a child with `own_group`, and for a batch file's, which is `cmd` and
    // can't become the program it runs as a shell of POSIX's does by `exec`. Else NULL.
    HANDLE job;
    uint32_t pid;
    bool own_group;
    bool over; // a wait has given its end
    // What this program sent it last that may have ended it: Windows keeps only an exit code, which tells nobody who asked.
    uint8_t sent;
    bool killed;
    DWORD blocked; // Windows protection refused the program: keep its error for the compiler.
    HANDLE pipes[2]; // `run`'s: the read ends of the pipes of its standard output and error, or NULL
};

// The exit code of a kill of this program's: the status a POSIX shell gives for one.
#define KOVA_KILLED_CODE 137

static bool kova_child_ended(const struct kova_child *c) {
    return WaitForSingleObject(c->process, 0) == WAIT_OBJECT_0;
}

// `ERROR_SYSTEM_INTEGRITY_POLICY_VIOLATION`: Smart App Control, or an App Control policy of the machine's.
#define KOVA_BLOCKED 4551

// The failure of a start. A program that asks for an administrator's rights, or that the system's policy blocks, is one this
// program may not run.
static uint8_t kova_start_failure(struct kova_child *c, DWORD e) {
    switch (e) {
    case ERROR_VIRUS_INFECTED:
    case KOVA_BLOCKED:
        c->blocked = e;
        return 6;
    case ERROR_ELEVATION_REQUIRED:
    case ERROR_ACCESS_DISABLED_BY_POLICY:
        return 6;
    case ERROR_DIRECTORY: // the child's, which was there just now: longer than Windows lets one be
        return 4;
    default:
        return kova_os_failure((kova_sys_error)e);
    }
}

// Starts the program with the standard streams `from`, which it inherits, and no other handle, whatever another thread
// starts or opens meanwhile.
static uint8_t kova_process_create(struct kova_child *c, const wchar_t *path, wchar_t *line, const struct kova_env *e, const wchar_t *dir, const HANDLE from[3], const char *at) {
    HANDLE list[3];
    DWORD count = 0;
    for (int i = 0; i < 3; i++) {
        bool listed = from[i] == NULL;
        for (DWORD k = 0; k < count; k++) listed = listed || list[k] == from[i];
        if (!listed) list[count++] = from[i];
    }
    SIZE_T size = 0;
    (void)InitializeProcThreadAttributeList(NULL, 2, 0, &size);
    LPPROC_THREAD_ATTRIBUTE_LIST const more = kova_alloc(size, at);
    STARTUPINFOEXW start = {.StartupInfo = {.cb = sizeof start, .dwFlags = STARTF_USESTDHANDLES, .hStdInput = from[0], .hStdOutput = from[1], .hStdError = from[2]},
                            .lpAttributeList = more};
    PROCESS_INFORMATION made;
    DWORD flags = EXTENDED_STARTUPINFO_PRESENT | CREATE_UNICODE_ENVIRONMENT | (c->own_group ? CREATE_NEW_PROCESS_GROUP : 0), one;
    // Else Windows would open a window for a child of a program that has no console.
    if (GetConsoleProcessList(&one, 1) == 0) flags |= CREATE_NO_WINDOW;
    bool ok = InitializeProcThreadAttributeList(more, 2, 0, &size);
    if (ok) {
        ok = (count == 0 || UpdateProcThreadAttribute(more, 0, PROC_THREAD_ATTRIBUTE_HANDLE_LIST, list, count * sizeof *list, NULL, NULL)) &&
             (c->job == NULL || UpdateProcThreadAttribute(more, 0, PROC_THREAD_ATTRIBUTE_JOB_LIST, &c->job, sizeof c->job, NULL, NULL)) &&
             CreateProcessW(path, line, NULL, NULL, count != 0, flags, e->at, dir, &start.StartupInfo, &made);
        const DWORD kept = GetLastError();
        DeleteProcThreadAttributeList(more);
        SetLastError(kept);
    }
    const DWORD failed = ok ? 0 : GetLastError();
    free(more);
    if (!ok) return kova_start_failure(c, failed);
    CloseHandle(made.hThread);
    c->process = made.hProcess;
    c->pid = made.dwProcessId;
    return 0;
}

// Decided by the file that was found, not by what the caller called it. Win32 takes dots and spaces at a name's end off,
// and `cmd` with it: a file whose name is a batch file's but for those, it would take for another. A link counts by its own
// name, as for Windows, which refuses one named `x.exe` that leads to a batch file.
enum { KOVA_BATCH_NO, KOVA_BATCH, KOVA_BATCH_REFUSED };
static int kova_batch(const struct kova_path *p, bool plain) {
    size_t n = p->units;
    while (n > p->root && (p->at[n - 1] == '.' || p->at[n - 1] == ' ')) n--;
    const size_t end = kova_program_end(p->at, n);
    if (end < KOVA_BATCH_ENDS || end == KOVA_PROGRAM_ENDS) return KOVA_BATCH_NO;
    return n == p->units && plain ? KOVA_BATCH : KOVA_BATCH_REFUSED;
}

// The program's path and the line that starts it: 0, or the failure. `name`: what the program sees itself called, its
// first argument. `base`: the child's directory, or NULL.
static uint8_t kova_process_program(kova_string program, kova_string name, const kova_string *args, size_t arg_count, const struct kova_env *e, const struct kova_path *base, wchar_t **path, wchar_t **line, bool *batch, const char *at) {
    size_t added;
    uint8_t failure = KOVA_UNKNOWN_PROGRAM;
    struct kova_path *const p = kova_program_is_path(program) ? kova_program_at(program, base, &added, &failure, at)
                                                                   : kova_program_find(program, e, at);
    if (p == NULL) return failure;
    bool plain;
    *path = kova_win32_path(p, &plain, at);
    const int is = kova_batch(p, plain);
    free(p);
    *batch = is == KOVA_BATCH;
    if (is == KOVA_BATCH_REFUSED) return 4;
    *line = kova_line_new(name, *batch ? *path : NULL, args, arg_count, at);
    if (*line == NULL) return 4;
    if (*batch) {
        // Windows' own, whatever `%ComSpec%` or the `PATH` say.
        static const wchar_t shell[] = L"\\cmd.exe";
        wchar_t *const system = kova_alloc((MAX_PATH + sizeof shell / sizeof *shell) * sizeof *system, at);
        const UINT n = GetSystemDirectoryW(system, MAX_PATH);
        free(*path);
        *path = system;
        if (n == 0 || n >= MAX_PATH) return 4;
        memcpy(system + n, shell, sizeof shell);
    }
    return 0;
}

// The child's directory, which is there: Windows gives a missing one the same number as one that is too long. One that only
// `\\?\` spells can be no process's.
static uint8_t kova_process_directory(kova_string cwd, struct kova_path **base, wchar_t **dir, const char *at) {
    uint8_t failure = 0;
    *base = kova_path_new(cwd, &failure, at);
    if (*base == NULL) return failure;
    HANDLE h;
    const NTSTATUS s = kova_path_open(&h, *base, (*base)->units, (struct kova_opening){.options = FILE_DIRECTORY_FILE});
    if (!NT_SUCCESS(s)) return kova_path_failure(s, *base);
    CloseHandle(h);
    if ((*base)->literal) return 4;
    bool plain;
    *dir = kova_win32_path(*base, &plain, at);
    return plain ? 0 : 4;
}

// The signal, by `core/signals.h`'s numbers, that a process which ended by itself with this code stands for, or 0. These are the
// codes Windows ends a process with; every other one is the program's own.
static uint8_t kova_exit_signal(DWORD code) {
    switch (code) {
    case STATUS_CONTROL_C_EXIT:
        return 2;
    case 0xc0000409: // `STATUS_STACK_BUFFER_OVERRUN`: C's `abort()`, and a panic of Kova's
    case 0xc0000374: // `STATUS_HEAP_CORRUPTION`
        return 6;
    case STATUS_ACCESS_VIOLATION:
    case STATUS_STACK_OVERFLOW:
        return 11;
    case STATUS_IN_PAGE_ERROR:
    case STATUS_DATATYPE_MISALIGNMENT:
        return 7;
    case STATUS_FLOAT_DENORMAL_OPERAND:
    case STATUS_FLOAT_DIVIDE_BY_ZERO:
    case STATUS_FLOAT_INEXACT_RESULT:
    case STATUS_FLOAT_INVALID_OPERATION:
    case STATUS_FLOAT_OVERFLOW:
    case STATUS_FLOAT_STACK_CHECK:
    case STATUS_FLOAT_UNDERFLOW:
    case STATUS_INTEGER_DIVIDE_BY_ZERO:
    case STATUS_INTEGER_OVERFLOW:
        return 8;
    case STATUS_ILLEGAL_INSTRUCTION:
    case STATUS_PRIVILEGED_INSTRUCTION:
        return 4;
    case KOVA_EXIT_PIPE_BROKEN:
        return 13;
    default:
        return 0;
    }
}
