// The processes of the real OS (`core/process.h`) on Windows. A child is `CreateProcessW`'s, always told the whole path of
// its program: given a name alone, Windows looks in the working directory first. Beside its handle a child needs nobody to
// take its end, as nothing is left of a process once the last handle of it is closed: so there is no reaper.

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

KOVA_SYS uint8_t kova_real_process_pipe(int32_t *reader, int32_t *writer) {
    HANDLE in, out;
    const uint8_t failure = kova_pipe_new(&in, &out, false);
    if (failure != 0) return failure;
    *reader = kova_file_new(in);
    *writer = kova_file_new(out);
    *kova_place(*reader) = *kova_place(*writer) = KOVA_PLACE_PIPE;
    return 0;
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
    if (failure != 0) free(e->at);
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

// A file that holds the `n` bytes at `p`, read-only, at its start, with no name.
static uint8_t kova_process_bytes(HANDLE *out, const uint8_t *p, size_t n, const char *at) {
    HANDLE h;
    uint8_t failure = kova_temp_new(&h, (struct kova_opening){.access = FILE_WRITE_DATA | DELETE, .attributes = FILE_ATTRIBUTE_TEMPORARY, .options = FILE_NON_DIRECTORY_FILE}, at);
    if (failure != 0) return failure;
    for (DWORD wrote; n != 0 && failure == 0; p += wrote, n -= wrote)
        if (!WriteFile(h, p, n < KOVA_CALL_MAX ? (DWORD)n : (DWORD)KOVA_CALL_MAX, &wrote, NULL)) failure = kova_os_failure((kova_sys_error)GetLastError());
    if (failure == 0) failure = kova_open_again(out, h, FILE_GENERIC_READ);
    const NTSTATUS s = kova_remove_open(h);
    if (failure == 0 && !NT_SUCCESS(s)) {
        failure = kova_status_failure(s);
        CloseHandle(*out);
    }
    CloseHandle(h);
    return failure;
}

// The child's handle of the open file `fd`, which it inherits: NULL for a standard stream that this program has none for. A
// file of this program's is open for overlapped calls, which a child doesn't expect: it gets the file opened again, at the
// place where this program is in it.
static uint8_t kova_process_give(HANDLE *out, int32_t fd) {
    const HANDLE self = GetCurrentProcess(), h = kova_file_handle(fd);
    *out = NULL;
    if (h == NULL) return 0;
    HANDLE again = NULL;
    if (fd >= 3 && GetFileType(h) == FILE_TYPE_DISK) {
        IO_STATUS_BLOCK io;
        FILE_ACCESS_INFORMATION may;
        const NTSTATUS s = NtQueryInformationFile(h, &io, &may, sizeof may, FileAccessInformation);
        const uint8_t failure = NT_SUCCESS(s) ? kova_open_again(&again, h, may.AccessFlags) : kova_status_failure(s);
        if (failure != 0) return failure;
        (void)SetFilePointerEx(again, (LARGE_INTEGER){.QuadPart = (int64_t)*kova_place(fd)}, NULL, FILE_BEGIN);
    }
    const BOOL made = DuplicateHandle(self, again != NULL ? again : h, self, out, 0, TRUE, DUPLICATE_SAME_ACCESS);
    const DWORD e = GetLastError();
    if (again != NULL) CloseHandle(again);
    if (!made) *out = NULL;
    return made ? 0 : kova_os_failure((kova_sys_error)e);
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
    HANDLE pipes[2]; // `run`'s: the read ends of the pipes of its standard output and error, or NULL
};

// The exit code of a kill of this program's: the status a POSIX shell gives for one.
#define KOVA_KILLED_CODE 137

static bool kova_child_ended(const struct kova_child *c) {
    return WaitForSingleObject(c->process, 0) == WAIT_OBJECT_0;
}

// The failure of a start. A program that asks for an administrator's rights, or that the system's policy blocks, is one this
// program may not run.
static uint8_t kova_start_failure(DWORD e) {
    switch (e) {
    case ERROR_ELEVATION_REQUIRED:
    case ERROR_ACCESS_DISABLED_BY_POLICY:
    case 4551: // `ERROR_SYSTEM_INTEGRITY_POLICY_VIOLATION`, by Smart App Control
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
    if (!ok) return kova_start_failure(failed);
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

// The program's path and the line that starts it: 0, or the failure. `base`: the child's directory, or NULL.
static uint8_t kova_process_program(const struct kova_launch *job, const struct kova_env *e, const struct kova_path *base, wchar_t **path, wchar_t **line, bool *batch) {
    const char *const at = job->at;
    size_t added;
    uint8_t failure = KOVA_UNKNOWN_PROGRAM;
    struct kova_path *const p = kova_program_is_path(job->program) ? kova_program_at(job->program, base, &added, &failure, at)
                                                                   : kova_program_find(job->program, e, at);
    if (p == NULL) return failure;
    bool plain;
    *path = kova_win32_path(p, &plain, at);
    const int is = kova_batch(p, plain);
    free(p);
    *batch = is == KOVA_BATCH;
    if (is == KOVA_BATCH_REFUSED) return 4;
    *line = kova_line_new(job->program, *batch ? *path : NULL, job->args, job->arg_count, at);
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

KOVA_SYS void kova_real_process_start(struct kova_launch *job) {
    const char *const at = job->at;
    struct kova_env e;
    job->failure = kova_env_of(&e, job->steps, job->values, job->step_count, at);
    if (job->failure != 0) return;
    struct kova_path *base = NULL;
    wchar_t *dir = NULL, *path = NULL, *line = NULL;
    bool batch = false;
    struct kova_child c = {.own_group = job->own_group};
    HANDLE from[3] = {NULL, NULL, NULL}, ends[2] = {NULL, NULL}, input = NULL, none = NULL;
    uint8_t failure = job->cwd.ptr == NULL ? 0 : kova_process_directory(job->cwd, &base, &dir, at);
    if (failure == 0) failure = kova_process_program(job, &e, base, &path, &line, &batch);
    const int fds[3] = {job->stdin_kind == 0 ? -1 : job->stdin_fd, job->stdout_fd, job->stderr_fd};
    for (int i = 0; i < 3 && failure == 0; i++) {
        if (i == 0 && job->stdin_kind == 1) {
            failure = kova_process_bytes(&input, job->bytes, job->byte_count, at);
            if (failure == 0 && !SetHandleInformation(input, HANDLE_FLAG_INHERIT, HANDLE_FLAG_INHERIT)) failure = kova_os_failure((kova_sys_error)GetLastError());
            from[0] = input;
        } else if (fds[i] == -1) {
            if (none == NULL) failure = kova_process_null(&none);
            from[i] = none;
        } else if (fds[i] == -2) {
            from[i] = from[1];
        } else if (fds[i] == -3) {
            failure = kova_pipe_new(&c.pipes[i - 1], &ends[i - 1], true);
            if (failure != 0) c.pipes[i - 1] = ends[i - 1] = NULL;
            else if (!SetHandleInformation(ends[i - 1], HANDLE_FLAG_INHERIT, HANDLE_FLAG_INHERIT)) failure = kova_os_failure((kova_sys_error)GetLastError());
            from[i] = ends[i - 1];
        } else {
            failure = kova_process_give(&from[i], fds[i]);
        }
    }
    if (failure == 0 && (c.own_group || batch)) {
        c.job = CreateJobObjectW(NULL, NULL);
        // A process may leave it if it asks to, as one may leave a group by POSIX's `setsid`: Windows else refuses to start it.
        JOBOBJECT_EXTENDED_LIMIT_INFORMATION rules = {.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_BREAKAWAY_OK};
        if (c.job == NULL || !SetInformationJobObject(c.job, JobObjectExtendedLimitInformation, &rules, sizeof rules)) failure = kova_os_failure((kova_sys_error)GetLastError());
    }
    // What this program has read of the keys and given to nobody is the child's, which reads them next.
    if (failure == 0 && from[0] != NULL && kova_console_is(from[0])) kova_console_give_back(at);
    if (failure == 0) failure = kova_process_create(&c, path, line, &e, dir, from, at);
    for (int i = 0; i < 3; i++)
        if (from[i] != NULL && from[i] != none && !(i == 2 && fds[2] == -2)) CloseHandle(from[i]);
    if (none != NULL) CloseHandle(none);
    free(line);
    free(path);
    free(dir);
    free(base);
    free(e.at);
    job->failure = failure;
    if (failure != 0) {
        for (int i = 0; i < 2; i++)
            if (c.pipes[i] != NULL) CloseHandle(c.pipes[i]);
        if (c.job != NULL) CloseHandle(c.job);
        return;
    }
    struct kova_child *const made = kova_alloc(sizeof *made, at);
    *made = c;
    job->child = made;
}

// ── Waiting ─────────────────────────────────────────────────────────────────────────────────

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

// How the child, which has ended, did: an exit code, all 32 bits, or the number of a signal, else 0.
static uint8_t kova_child_exit(struct kova_child *c, uint32_t *code, uint8_t *signal_number) {
    DWORD ended;
    if (!GetExitCodeProcess(c->process, &ended)) return kova_os_failure((kova_sys_error)GetLastError());
    *signal_number = c->killed && ended == KOVA_KILLED_CODE ? 9 : kova_exit_signal(ended);
    if (*signal_number == 2 && c->sent != 0) *signal_number = c->sent;
    *code = *signal_number == 0 ? ended : 0;
    c->over = true;
    return 0;
}

// One of the pipes of `run`, and the read of it that Windows has under way.
struct kova_capture {
    HANDLE pipe; // NULL: at its end
    bool reads;
    OVERLAPPED call;
    struct kova_bytes got;
};

static void kova_capture_start(struct kova_capture *c, size_t most) {
    if (c->pipe == NULL || c->reads) return;
    kova_bytes_reserve(&c->got, KOVA_PIPE_ROOM);
    const size_t room = kova_bytes_tail_room(&c->got);
    const DWORD count = (DWORD)(room < most ? room : most);
    c->reads = ReadFile(c->pipe, (uint8_t *)c->got.f_items + c->got.f_count, count, NULL, &c->call) || GetLastError() == ERROR_IO_PENDING;
    if (!c->reads) c->pipe = NULL; // it has ended, or failed
}

// Takes what the read under way has brought; `wait` for its end.
static void kova_capture_take(struct kova_capture *c, bool wait) {
    if (!c->reads) return;
    DWORD n = 0;
    const bool done = GetOverlappedResult(c->pipe, &c->call, &n, wait);
    const DWORD e = done ? 0 : GetLastError();
    if (e == ERROR_IO_INCOMPLETE) return;
    c->reads = false;
    if (done) c->got.f_count += n;
    else if (e != ERROR_OPERATION_ABORTED) c->pipe = NULL;
}

// Reads both pipes while it waits for the child. After its end it takes what they hold then, not waiting for a process the
// child started that still has them. A stop returns only its reason; `run` drops the child.
KOVA_SYS uint8_t kova_real_process_output(void *child, const struct kova_stop *stop, uint32_t *code, uint8_t *signal_number, kova_string *out, kova_string *err, const char *at) {
    struct kova_child *const c = child;
    struct kova_capture all[2] = {{.pipe = c->pipes[0]}, {.pipe = c->pipes[1]}};
    for (int i = 0; i < 2; i++) all[i].call.hEvent = kova_claim_event(false);
    bool done = false;
    int stopped = 0;
    while (!done && stopped == 0) {
        struct kova_sys_ready on[3] = {{c->process}};
        size_t n = 1;
        for (int i = 0; i < 2; i++) {
            kova_capture_start(&all[i], KOVA_CALL_MAX);
            if (all[i].reads) on[n++].handle = all[i].call.hEvent;
        }
        stopped = kova_wait_on(on, n, stop, at);
        for (int i = 0; i < 2; i++) kova_capture_take(&all[i], false);
        done = kova_child_ended(c);
    }
    for (int i = 0; i < 2; i++) {
        if (all[i].reads) (void)CancelIoEx(all[i].pipe, &all[i].call);
        kova_capture_take(&all[i], true);
        DWORD left = 0;
        if (done && all[i].pipe != NULL && !PeekNamedPipe(all[i].pipe, NULL, 0, NULL, &left, NULL)) left = 0;
        for (size_t before; left != 0 && all[i].pipe != NULL; left -= (DWORD)(all[i].got.f_count - before)) {
            before = all[i].got.f_count;
            kova_capture_start(&all[i], left);
            kova_capture_take(&all[i], true);
        }
        CloseHandle(all[i].call.hEvent);
        if (c->pipes[i] != NULL) CloseHandle(c->pipes[i]);
        c->pipes[i] = NULL;
    }
    const uint8_t failure = done ? kova_child_exit(c, code, signal_number) : (uint8_t)stopped;
    if (failure != 0) {
        for (int i = 0; i < 2; i++) kova_bytes_free(all[i].got);
        return failure;
    }
    kova_drop_string(out);
    *out = kova_bytes_string(all[0].got);
    kova_drop_string(err);
    *err = kova_bytes_string(all[1].got);
    return 0;
}

KOVA_SYS uint8_t kova_real_child_wait(void *child, const struct kova_stop *stop, uint32_t *code, uint8_t *signal_number, const char *at) {
    struct kova_child *const c = child;
    if (c->process == NULL) return 4;
    if (kova_stop_reason(stop) == KOVA_CANCELLED) return KOVA_CANCELLED;
    while (!kova_child_ended(c)) {
        const struct kova_sys_ready end = {c->process};
        const int stopped = kova_wait_on(&end, 1, stop, at);
        if (stopped != 0 && !kova_child_ended(c)) return (uint8_t)stopped;
    }
    return kova_child_exit(c, code, signal_number);
}

// ── Signals to a child ──────────────────────────────────────────────────────────────────────

// Ends the child, or all in its job: with `own_group` also what is left of the group after its leader's end, until a wait has
// given that. Windows refuses for one that is ending already, which is nothing to say.
static void kova_child_kill(struct kova_child *c) {
    const bool ended = c->over || kova_child_ended(c);
    if (c->over || (ended && !c->own_group)) return;
    if (!ended) c->killed = true;
    if (c->job != NULL) (void)TerminateJobObject(c->job, KOVA_KILLED_CODE);
    else (void)TerminateProcess(c->process, KOVA_KILLED_CODE);
}

// Whether the child is in this program's console, which alone can take an event to it.
static bool kova_child_in_console(const struct kova_child *c, const char *at) {
    DWORD room = 64;
    for (;;) {
        DWORD *const pids = kova_alloc(room * sizeof *pids, at);
        const DWORD n = GetConsoleProcessList(pids, room);
        bool found = false;
        for (DWORD i = 0; i < n && n <= room; i++) found = found || pids[i] == c->pid;
        free(pids);
        if (n <= room) return found;
        room = n;
    }
}

// Windows has no signals. A process can be ended, and a console sends its programs events, a chosen one only to a
// group of processes: Ctrl-Break, as a new group's have Ctrl-C off. For a process that leads no group Windows
// says yes and sends the event to this program's own; so whoever isn't known to lead one in this console gets none. Everything
// else is another failure, 4: nothing here can ask a process to end that wasn't started to be asked.
KOVA_SYS uint8_t kova_real_child_signal(void *child, uint8_t number) {
    struct kova_child *const c = child;
    if (c->process == NULL || c->over) return 0;
    if (number == 9) {
        kova_child_kill(c);
        return 0;
    }
    if (kova_child_ended(c)) return 0;
    if ((number != 2 && number != 15) || !c->own_group || !kova_child_in_console(c, "process::Child.signal")) return kova_child_ended(c) ? 0 : 4;
    c->sent = number;
    return GenerateConsoleCtrlEvent(CTRL_BREAK_EVENT, c->pid) ? 0 : kova_os_failure((kova_sys_error)GetLastError());
}

KOVA_SYS uint32_t kova_real_child_pid(const void *child) {
    return ((const struct kova_child *)child)->pid;
}

static void kova_child_let_go(struct kova_child *c) {
    if (c->process != NULL) CloseHandle(c->process);
    if (c->job != NULL) CloseHandle(c->job); // which ends nothing
    c->process = c->job = NULL;
}

KOVA_SYS void kova_real_child_detach(void *child, const char *at) {
    (void)at;
    kova_child_let_go(child);
}

KOVA_SYS void kova_real_child_drop(void *child, const char *at) {
    (void)at;
    struct kova_child *const c = child;
    if (c->process != NULL) kova_child_kill(c);
    kova_child_let_go(c);
    for (int i = 0; i < 2; i++)
        if (c->pipes[i] != NULL) CloseHandle(c->pipes[i]);
    free(c);
}

// ── This program ────────────────────────────────────────────────────────────────────────────

KOVA_SYS uint32_t kova_real_process_pid(void) {
    return GetCurrentProcessId();
}

KOVA_SYS uint8_t kova_real_process_executable(kova_string *out, const char *at) {
    wchar_t *name;
    DWORD n;
    for (DWORD room = MAX_PATH;; room *= 2) {
        name = kova_alloc(room * sizeof *name, at);
        n = GetModuleFileNameW(NULL, name, room);
        if (n != 0 && n < room) break;
        const DWORD e = GetLastError();
        free(name);
        if (n == 0) return kova_os_failure((kova_sys_error)e);
    }
    kova_string text = KOVA_STRING("", 0);
    kova_path_text(&text, name, n, at);
    free(name);
    uint8_t failure = 0;
    struct kova_path *const p = kova_path_new(text, &failure, at);
    kova_drop_string(&text);
    if (p == NULL) return failure;
    HANDLE h;
    const NTSTATUS s = kova_path_open(&h, p, p->units, (struct kova_opening){0});
    failure = NT_SUCCESS(s) ? 0 : kova_path_failure(s, p);
    free(p);
    if (failure != 0) return failure;
    struct kova_path *const whole = kova_final_path(h, &failure, at);
    CloseHandle(h);
    if (whole != NULL) kova_path_text(out, whole->at, whole->units, at);
    free(whole);
    return failure;
}

// A path is given back as it was written, with the end that was added.
KOVA_SYS uint8_t kova_real_process_find(kova_string name, const kova_string *steps, const kova_string *values, size_t step_count, kova_string *out, const char *at) {
    struct kova_path *p;
    if (kova_program_is_path(name)) {
        size_t added;
        uint8_t ignored;
        p = kova_program_at(name, NULL, &added, &ignored, at);
        if (p == NULL) return KOVA_UNKNOWN_PROGRAM;
        struct kova_bytes text = {0};
        kova_put(&text, name.ptr, name.len);
        if (added < KOVA_PROGRAM_ENDS) kova_puts(&text, kova_program_ends[added]);
        kova_drop_string(out);
        *out = kova_bytes_string(text);
    } else {
        struct kova_env e;
        const uint8_t failure = kova_env_of(&e, steps, values, step_count, at);
        if (failure != 0) return failure;
        p = kova_program_find(name, &e, at);
        free(e.at);
        if (p == NULL) return KOVA_UNKNOWN_PROGRAM;
        kova_path_text(out, p->at, p->units, at);
    }
    free(p);
    return 0;
}
