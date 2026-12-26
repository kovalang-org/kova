// Processes and signals in Windows' part of the runtime's conformance suite (`KOVA_TEST_PROCESSES` in
// `os/conformance_test.c`). A child is this program again, told by its first two arguments what to do: `process` and a role.

static char self_path[4 * MAX_PATH];

static kova_string self(void) {
    wchar_t wide[MAX_PATH];
    if (self_path[0] == 0) {
        const DWORD n = GetModuleFileNameW(NULL, wide, MAX_PATH);
        CHECK(n != 0 && n < MAX_PATH);
        self_path[kova_wide_bytes(wide, n, (uint8_t *)self_path)] = 0;
    }
    return text(self_path);
}

static bool requested(void *stop) {
    for (int i = 0; i < 1000 && !kova_os_stop_requested(stop, here); i++) Sleep(5);
    return kova_os_stop_requested(stop, here);
}

static void *stop_on(uint64_t number) {
    return kova_os_stop_on(NULL, UINT64_C(1) << (number - 1), here);
}

// ── What a child does ───────────────────────────────────────────────────────────────────────
static void plain_write(HANDLE to, const void *p, size_t n) {
    // As C does it: a call that knows nothing of overlapped I/O.
    for (DWORD wrote; n != 0; p = (const char *)p + wrote, n -= wrote)
        if (!WriteFile(to, p, (DWORD)n, &wrote, NULL) || wrote == 0) TerminateProcess(GetCurrentProcess(), 70);
}

static void *many_lines(void *which) {
    char line[100];
    memset(line, 'a' + (int)(uintptr_t)which, sizeof line);
    line[99] = '\n';
    for (int i = 0; i < 3000; i++) plain_write(GetStdHandle(which == (void *)1 ? STD_ERROR_HANDLE : STD_OUTPUT_HANDLE), line, sizeof line);
    return NULL;
}

static int plain_int(const char *s) {
    return (int)strtoll(s, NULL, 10);
}

static HANDLE grandchild(const char *ms, DWORD flags) {
    char command[5 * MAX_PATH];
    wchar_t wide[5 * MAX_PATH];
    snprintf(command, sizeof command, "\"%s\" process sleep %s", self().ptr, ms);
    CHECK(kova_wide(command, wide, sizeof wide / sizeof *wide));
    STARTUPINFOW start = {.cb = sizeof start};
    PROCESS_INFORMATION made = {0};
    CHECK(CreateProcessW(NULL, wide, NULL, NULL, TRUE, flags, NULL, NULL, &start, &made));
    CloseHandle(made.hThread);
    char pid[16];
    snprintf(pid, sizeof pid, "%lu\n", made.dwProcessId);
    plain_write(GetStdHandle(STD_OUTPUT_HANDLE), pid, strlen(pid));
    return made.hProcess;
}

static int process_child(int argc, char **argv) {
    const HANDLE in = GetStdHandle(STD_INPUT_HANDLE), out = GetStdHandle(STD_OUTPUT_HANDLE), err = GetStdHandle(STD_ERROR_HANDLE);
    const char *const role = argv[2], *const first = argc > 3 ? argv[3] : "";
    char said[600];
    DWORD n = 0;
    if (strcmp(role, "args") == 0) {
        for (int i = 3; i < argc; i++) plain_write(out, argv[i], strlen(argv[i]) + 1);
    } else if (strcmp(role, "exit") == 0) {
        ExitProcess((UINT)strtoull(first, NULL, 10));
    } else if (strcmp(role, "sleep") == 0) {
        Sleep((DWORD)plain_int(first));
    } else if (strcmp(role, "cat") == 0) {
        static char all[1 << 16];
        while (ReadFile(in, all, sizeof all, &n, NULL) && n != 0) plain_write(out, all, n);
        if (n != 0) return 71;
        return GetLastError() != 0 && GetLastError() != ERROR_BROKEN_PIPE && GetFileType(in) != FILE_TYPE_DISK && GetFileType(in) != FILE_TYPE_CHAR ? 72 : 0;
    } else if (strcmp(role, "streams") == 0) {
        LARGE_INTEGER at = {.QuadPart = -1};
        const DWORD type = in == NULL ? 0 : GetFileType(in);
        if (type == FILE_TYPE_DISK) SetFilePointerEx(in, (LARGE_INTEGER){0}, &at, FILE_CURRENT);
        const bool written = WriteFile(in, "x", 1, &n, NULL);
        snprintf(said, sizeof said, "%lu %lld %d %d %d", type, at.QuadPart, written, out != NULL, err != NULL);
        plain_write(out, said, strlen(said));
    } else if (strcmp(role, "both") == 0) {
        // More than the pipes hold, first to the one that a reader of one after the other looks at last.
        static char all[300000];
        memset(all, 'e', sizeof all);
        plain_write(err, all, sizeof all);
        memset(all, 'o', sizeof all);
        plain_write(out, all, sizeof all);
        plain_write(err, "E", 1);
        plain_write(out, "O", 1);
    } else if (strcmp(role, "threads") == 0) {
        pthread_t id[4];
        for (uintptr_t i = 0; i < 4; i++) CHECK(pthread_create(&id[i], NULL, many_lines, (void *)i) == 0);
        for (int i = 0; i < 4; i++) CHECK(pthread_join(id[i], NULL) == 0);
    } else if (strcmp(role, "has") == 0) {
        DWORD flags;
        snprintf(said, sizeof said, "%d", GetHandleInformation((HANDLE)(intptr_t)plain_int(first), &flags) != 0);
        plain_write(out, said, strlen(said));
    } else if (strcmp(role, "env") == 0) {
        size_t units = 0;
        wchar_t *const all = GetEnvironmentStringsW();
        while (all[units] != 0) units += wcslen(all + units) + 1;
        static uint8_t bytes[1 << 17];
        plain_write(out, bytes, kova_wide_bytes(all, units, bytes));
    } else if (strcmp(role, "cwd") == 0) {
        wchar_t dir[MAX_PATH];
        plain_write(out, said, kova_wide_bytes(dir, GetCurrentDirectoryW(MAX_PATH, dir), (uint8_t *)said));
    } else if (strcmp(role, "parent") == 0) {
        const HANDLE g = grandchild("20000", strcmp(first, "leaves") == 0 ? CREATE_BREAKAWAY_FROM_JOB : 0);
        if (first[0] != 0) WaitForSingleObject(g, INFINITE);
    } else if (strcmp(role, "write") == 0) {
        *(volatile int *)16 = 1;
    } else if (strcmp(role, "divide") == 0) {
#if defined(__aarch64__)
        RaiseException((DWORD)STATUS_INTEGER_DIVIDE_BY_ZERO, 0, 0, NULL); // sdiv doesn't trap
#else
        volatile int one = 1, zero = 0;
        return one / zero;
#endif
    } else if (strcmp(role, "illegal") == 0) {
        RaiseException((DWORD)STATUS_ILLEGAL_INSTRUCTION, 0, 0, NULL);
    } else if (strcmp(role, "abort") == 0) {
        abort();
    } else if (strcmp(role, "panic") == 0) {
        kova_panic("of a child", here);
    } else if (strcmp(role, "listen") == 0) {
        void *const stop = stop_on(15);
        plain_write(out, "ready;", 6);
        return requested(stop) ? 42 : 74;
    } else if (strcmp(role, "raw") == 0) {
        int32_t tty = 0, copy;
        void *mode;
        CHECK(kova_os_tty_raw(NULL, &tty, &copy, &mode, here) == 0);
        plain_write(out, "ready;", 6);
        Sleep(20000);
    } else if (strcmp(role, "consoles") == 0) {
        return GetConsoleMode(in, &n) != 0 && GetConsoleMode(out, &n) != 0 && GetConsoleMode(err, &n) != 0 ? 42 : 75;
    } else if (strcmp(role, "print") == 0) {
        for (;;) (void)kova_os_print_write(NULL, false, (const uint8_t *)"again\n", 6, here);
    }
    return failures == 0 ? 0 : 73;
}

// ── Starting one ────────────────────────────────────────────────────────────────────────────
struct launch {
    kova_string program; // or this one, in `role`
    const char *role;
    const kova_string *args;
    size_t arg_count;
    const char *cwd;
    const kova_string *steps, *values;
    size_t step_count;
    bool own_group;
    uint8_t in_kind;
    int32_t in;
    const char *bytes;
    int32_t out, err; // 0: kept
};

static void *start(struct launch l, uint8_t *failure) {
    kova_string *const all = calloc(l.arg_count + 2, sizeof *all);
    size_t n = 0;
    if (l.program.ptr == NULL) {
        l.program = self();
        all[n++] = text("process");
        all[n++] = text(l.role);
    }
    for (size_t i = 0; i < l.arg_count; i++) all[n++] = l.args[i];
    const kova_string dir = l.cwd == NULL ? (kova_string){0} : text(l.cwd);
    *failure = 0;
    void *const child = kova_native_os_process_start_ref(NULL, &l.program, STRINGS(all, n), STRINGS(l.steps, l.step_count), STRINGS(l.values, l.step_count),
                                                         l.cwd != NULL, &dir, l.own_group, l.in_kind, l.in, BYTES(l.bytes, l.bytes == NULL ? 0 : strlen(l.bytes)),
                                                         l.out == 0 ? -3 : l.out, l.err == 0 ? -3 : l.err, failure, here);
    CHECK((child == NULL) == (*failure != 0));
    free(all);
    return child;
}

struct ended {
    uint8_t failure, signal_number;
    uint32_t code;
    kova_string out, err;
};

// What a child of `l` does, to its end.
static struct ended run(struct launch l) {
    struct ended e = {.code = 77777};
    void *const child = start(l, &e.failure);
    if (child == NULL) return e;
    const struct kova_stop stop = within(60000);
    e.failure = kova_os_process_output(NULL, (void *)&stop, child, &e.code, &e.signal_number, &e.out, &e.err, here);
    kova_os_child_drop(NULL, child, here);
    return e;
}

static void ended_free(struct ended *e) {
    kova_drop_string(&e->out);
    kova_drop_string(&e->err);
}

// Whether it ends well and prints `want`.
static bool prints(struct launch l, const char *want) {
    struct ended e = run(l);
    const bool good = e.failure == 0 && e.signal_number == 0 && e.code == 0 && same(e.out, want);
    if (!good) fprintf(stderr, "  %s: failure %d, code %#x, signal %d, wrote \"%.*s\" and \"%.*s\", not \"%s\"\n", l.role == NULL ? "program" : l.role, e.failure,
                       e.code, e.signal_number, (int)e.out.len, e.out.ptr, (int)e.err.len, e.err.ptr, want);
    ended_free(&e);
    return good;
}

static uint8_t fails(struct launch l) {
    struct ended e = run(l);
    ended_free(&e);
    if (e.failure == 0) fprintf(stderr, "  started \"%.*s\": code %#x\n", (int)l.program.len, l.program.ptr, e.code);
    return e.failure;
}

static uint8_t wait_ms(void **child, unsigned ms, uint32_t *code, uint8_t *signal_number) {
    const struct kova_stop stop = within(ms);
    return kova_os_child_wait(NULL, (void *)&stop, child, code, signal_number, here);
}

// Whether the process is there within a second or, for not, gone.
static bool pid_runs(DWORD pid, bool wanted) {
    const HANDLE h = OpenProcess(SYNCHRONIZE, FALSE, pid);
    const bool gone = h == NULL || WaitForSingleObject(h, wanted ? 100 : 5000) == WAIT_OBJECT_0;
    if (h != NULL) CloseHandle(h);
    return !gone;
}

static void pid_end(DWORD pid) {
    const HANDLE h = OpenProcess(PROCESS_TERMINATE, FALSE, pid);
    if (h != NULL) {
        TerminateProcess(h, 0);
        CloseHandle(h);
    }
}

static kova_string joined(const char *a, const char *b) {
    static _Thread_local char all[4][4 * MAX_PATH];
    static _Thread_local unsigned next;
    char *const to = all[next++ % 4];
    snprintf(to, sizeof all[0], "%s%s", a, b);
    return text(to);
}

// A new file of a test's, whose name is taken as it is written.
static void file_of(kova_string path, const char *holds) {
    uint8_t kind;
    const int32_t fd = kova_native_os_open(NULL, &path, 1, 0666, &kind, here);
    CHECK(fd >= 3 && write_all(fd, NULL, holds, strlen(holds)) == 0);
    kova_os_close(NULL, fd, here);
}

static char *temp_dir(void) {
    kova_string dir = {0};
    CHECK(kova_os_mkdtemp(&dir, here) == 0);
    char *const s = calloc(1, dir.len + 1);
    memcpy(s, dir.ptr, dir.len);
    kova_drop_string(&dir);
    return s;
}

static void temp_dir_end(char *dir) {
    CHECK(kova_native_os_remove_tree(REF(text(dir)), here) == 0);
    free(dir);
}

// ── Arguments ───────────────────────────────────────────────────────────────────────────────
// As many threads as there is a use for take the `n` jobs, each once.
struct crowd {
    void (*each)(size_t i);
    size_t n, next;
};

static void *crowd_main(void *p) {
    struct crowd *const c = p;
    for (size_t i; (i = __atomic_fetch_add(&c->next, 1, __ATOMIC_RELAXED)) < c->n;) c->each(i);
    return NULL;
}

static void crowd(size_t n, void (*each)(size_t i)) {
    struct crowd c = {each, n, 0};
    pthread_t id[8];
    for (int i = 0; i < 8; i++) CHECK(pthread_create(&id[i], NULL, crowd_main, &c) == 0);
    for (int i = 0; i < 8; i++) CHECK(pthread_join(id[i], NULL) == 0);
}

// Up to eight characters of `set`, the same for the same `seed`.
static size_t random_text(uint64_t seed, const char *const *set, size_t count, char *to) {
    size_t n = 0;
    uint64_t x = seed * 0x9e3779b97f4a7c15u + 1;
    for (size_t left = (x >> 60) % 9; left != 0; left--) {
        x ^= x << 13, x ^= x >> 7, x ^= x << 17;
        const char *const s = set[(x >> 20) % count];
        memcpy(to + n, s, strlen(s));
        n += strlen(s);
    }
    to[n] = 0;
    return n;
}

static const char *const hostile[] = {
    "\"&echo INJECTED&\"", "%PATH%", "a&echo INJECTED", "^&echo INJECTED", "%CD%", "100%", "!PATH!", "\"\\\"&echo INJECTED", "x\"|echo INJECTED|\"", "a b", "",
    "\\", "a\\\"b", "%cd:~,%", "%%cd:~,%%", "%~0", "%*", "%1", "\"", "\"\"", "\"\"\"", "\\\\\"", "a\\", "a b\\", "a\tb", "(x)", ">out.txt", "<in", "|more", "^", "a^", "^^\"",
    "/?", "-x=y,z;w", "*", "?*.c", "'a b'", "`a`", "~", "\xc3\xa9\xe2\x82\xac", "\xf0\x9f\x98\x80", "\xed\xa0\x80", "\xc2\x85", "\xc2\xa0", "\xe2\x80\xa8", "%=C:%", "%ERRORLEVEL%", "%PATH:~0,1%", "%^PATH%", "\"%PATH%\"",
};
enum { HOSTILE = sizeof hostile / sizeof *hostile, RANDOM = 200 };

static const char *const awkward[] = {"\\", "\\", "\\", "\"", "\"", "\"", " ", "\t", "a", "b", "%", "^", "&", "|", "<", ">", "(", ")", "!", "'", "$", "*", "?", "\n", "\r", "\v", "\x01", "\x7f", "\xc3\xa9", "\xe2\x82\xac", "\xf0\x9f\x98\x80", "\xed\xb0\x80"};

static void arguments_once(size_t run_number) {
    enum { MANY = 100 };
    static _Thread_local char all[MANY][64], want[MANY * 64];
    kova_string args[MANY];
    size_t size = 0;
    for (size_t i = 0; i < MANY; i++) {
        size_t n;
        if (run_number == 0 && i < HOSTILE) n = (size_t)snprintf(all[i], sizeof all[i], "%s", hostile[i]);
        else n = random_text(run_number * MANY + i, awkward, sizeof awkward / sizeof *awkward, all[i]);
        args[i] = (kova_string){(const uint8_t *)all[i], n, 0};
        memcpy(want + size, all[i], n + 1);
        size += n + 1;
    }
    struct ended e = run((struct launch){.role = "args", .args = args, .arg_count = MANY});
    CHECK(e.failure == 0 && e.code == 0 && e.out.len == size && memcmp(e.out.ptr, want, size) == 0);
    ended_free(&e);
}

static void test_process_arguments(void) {
    crowd(25, arguments_once);
    // A name with a space, and one that isn't WTF-8.
    static char big[30001];
    memset(big, 'x', 30000);
    const kova_string one[] = {text(big)}, bad[] = {text("\xff")};
    struct ended e = run((struct launch){.role = "args", .args = one, .arg_count = 1});
    CHECK(e.failure == 0 && e.out.len == 30001);
    ended_free(&e);
    CHECK(fails((struct launch){.role = "args", .args = bad, .arg_count = 1}) == 4);
    // The name takes no part in the arguments: not by a quote, nor by a `/` that `cmd` reads as an option's.
    char odd[3 * MAX_PATH];
    const char *const last = strrchr((const char *)self().ptr, '\\');
    snprintf(odd, sizeof odd, "%.*s\\x\" process exit 9 \"/..%s", (int)(last - (const char *)self().ptr), (const char *)self().ptr, last);
    CHECK(fails((struct launch){.program = text(odd)}) == 4);
    kova_string shell = {0};
    CHECK(kova_native_os_process_find_ref(NULL, REF(text("cmd")), STRINGS(NULL, 0), STRINGS(NULL, 0), &shell, here) == 0);
    CHECK(prints((struct launch){.program = shell, .args = (const kova_string[]){text("/c"), text("echo a")}, .arg_count = 2}, "a\r\n"));
    kova_drop_string(&shell);
    const kova_string more[] = {text(big), text(big)};
    CHECK(fails((struct launch){.role = "args", .args = more, .arg_count = 2}) == 4); // over what Windows takes
}

// ── Batch files ─────────────────────────────────────────────────────────────────────────────
static char batch_script[2 * MAX_PATH];

// Those of `awkward` that a batch file can be given.
static const char *const awkward_batch[] = {"\\", "\\", "\"", "\"", " ", "\t", "a", "b", "%", "%", "^", "&", "|", "<", ">", "(", ")", "!", "'", "$", "*", "?", "=", ",", ";", "~", ":", "0", "\xc2\xa0", "\xe3\x80\x80", "\xc3\xa9", "\xe2\x82\xac", "\xf0\x9f\x98\x80"};

static void batch_once(size_t i) {
    char arg[64], want[70];
    size_t n;
    if (i < HOSTILE) n = (size_t)snprintf(arg, sizeof arg, "%s", hostile[i]);
    else if (i < HOSTILE + 0x7f) {
        n = (size_t)snprintf(arg, sizeof arg, "a%cb", (int)(i - HOSTILE + 1));
        if (arg[1] == '\r' || arg[1] == '\n') {
            CHECK(fails((struct launch){.program = text(batch_script), .args = REF(text(arg)), .arg_count = 1}) == 4);
            return;
        }
    } else n = random_text(i, awkward_batch, sizeof awkward_batch / sizeof *awkward_batch, arg);
    // Between two others, which it leaves alone.
    const kova_string args[] = {text("first"), {(const uint8_t *)arg, n, 0}, text("last one")};
    const size_t size = (size_t)snprintf(want, sizeof want, "first%c%s%clast one", 0, arg, 0) + 1;
    struct ended e = run((struct launch){.program = text(batch_script), .args = args, .arg_count = 3});
    const bool good = e.failure == 0 && e.code == 0 && e.out.len == size && memcmp(e.out.ptr, want, size) == 0;
    CHECK(good);
    if (!good) {
        fprintf(stderr, "  failure %d, code %u, sent <%s>, got <", e.failure, e.code, arg);
        for (size_t k = 0; k < e.out.len && k < 200; k++) fprintf(stderr, e.out.ptr[k] < ' ' ? "\\x%02x" : "%c", e.out.ptr[k]);
        fprintf(stderr, "> <%.*s>\n", (int)e.err.len, e.err.ptr);
    }
    ended_free(&e);
}

static void test_process_batch(void) {
    char *const dir = temp_dir();
    char shim[5 * MAX_PATH];
    snprintf(shim, sizeof shim, "@echo off\r\n\"%s\" process args %%1 %%2 %%3\r\n", self().ptr);
    snprintf(batch_script, sizeof batch_script, "%s/shim.cmd", dir);
    file_of(text(batch_script), shim);
    crowd(HOSTILE + 0x7f + RANDOM, batch_once);
    const kova_string args[] = {text("%PATH%"), text("a b")};
    // The file's own name is read by `cmd` too.
    static const char *const names[] = {"/a b.cmd", "/%PATH%.cmd", "/a&b (c)^!'.bat", "/\xc3\xa9\xe2\x82\xac.CMD", "/A.Bat"};
    for (size_t i = 0; i < sizeof names / sizeof *names; i++) {
        const kova_string path = joined(dir, names[i]);
        file_of(path, shim);
        struct ended e = run((struct launch){.program = path, .args = args, .arg_count = 2});
        CHECK(e.failure == 0 && e.code == 0 && e.out.len == 11 && memcmp(e.out.ptr, "%PATH%\0a b", 11) == 0);
        if (e.out.len != 11) fprintf(stderr, "  %s: failure %d, code %u, <%.*s>\n", names[i], e.failure, e.code, (int)e.err.len, e.err.ptr);
        ended_free(&e);
    }
    // Win32 would run `shim.cmd` for each: here a name is the name of one file, and there is none of these.
    static const char *const none[] = {"/shim.cmd.", "/shim.cmd ", "/shim.cmd. .", "/SHIM.CMD ..", "/shim.cmd.."};
    for (size_t i = 0; i < sizeof none / sizeof *none; i++) CHECK(fails((struct launch){.program = joined(dir, none[i]), .args = args, .arg_count = 2}) == 5);
    CHECK(fails((struct launch){.program = joined(dir, "/shim.cmd::$DATA"), .args = args, .arg_count = 2}) == 4);
    // Where there is one, `cmd` would run the other, or this one with no care for its arguments.
    for (size_t i = 0; i < 3; i++) {
        file_of(joined(dir, none[i]), shim);
        CHECK(fails((struct launch){.program = joined(dir, none[i]), .args = args, .arg_count = 2}) == 4);
    }
    // Another case is the same file, and `\` a separator.
    struct ended other = run((struct launch){.program = joined(dir, "\\SHIM.CMD"), .args = args, .arg_count = 2});
    CHECK(other.failure == 0 && other.code == 0 && other.out.len == 11 && memcmp(other.out.ptr, "%PATH%\0a b", 11) == 0);
    ended_free(&other);
    static char big[8200];
    memset(big, 'x', 8199);
    CHECK(fails((struct launch){.program = text(batch_script), .args = REF(text(big)), .arg_count = 1}) == 4);
    // Beside `tool.cmd`, `tool` is for another system: both a path and a name find the first.
    file_of(joined(dir, "/tool"), "#!/bin/sh\necho wrong\n");
    file_of(joined(dir, "/tool.cmd"), "@echo right %1\r\n@exit /b 300\r\n");
    char put[2 * MAX_PATH];
    snprintf(put, sizeof put, "%s", dir);
    const kova_string steps[] = {text("+Path")}, values[] = {text(put)};
    for (int by_name = 0; by_name < 2; by_name++) {
        struct ended e = run((struct launch){.program = by_name ? text("tool") : joined(dir, "/tool"), .args = REF(text("x")), .arg_count = 1, .steps = steps, .values = values, .step_count = 1});
        CHECK(e.failure == 0 && e.code == 300 && same(e.out, "right x\r\n"));
        ended_free(&e);
    }
    temp_dir_end(dir);
}

// ── Finding a program ───────────────────────────────────────────────────────────────────────
static bool finds(const char *name, const char *path, const char *want) {
    const kova_string steps[] = {text("+pAtH")}, values[] = {text(path)};
    kova_string got = {0};
    const uint8_t failure = kova_native_os_process_find_ref(NULL, REF(text(name)), STRINGS(steps, 1), STRINGS(values, 1), &got, here);
    const bool good = want == NULL ? failure == KOVA_UNKNOWN_PROGRAM : failure == 0 && same(got, want);
    if (!good) fprintf(stderr, "  \"%s\" in \"%s\": failure %d, \"%.*s\"\n", name, path, failure, (int)got.len, got.ptr);
    kova_drop_string(&got);
    return good;
}

static void test_process_find(void) {
    char *const dir = temp_dir();
    static const char *const made[] = {"/one.exe", "/two.cmd", "/two.bat", "/both.com", "/both.exe", "/plain", "/v3.11.exe", "/dot.", "/data.txt"};
    for (size_t i = 0; i < sizeof made / sizeof *made; i++) file_of(joined(dir, made[i]), "x");
    CHECK(kova_native_os_mkdir(REF(joined(dir, "/folder.exe")), 0777, here) == 0);
    CHECK(kova_native_os_mkdir(REF(joined(dir, "/s;t")), 0777, here) == 0);
    file_of(joined(dir, "/s;t/deep.exe"), "x");
    char path[4 * MAX_PATH];
    CHECK(finds("one", dir, (const char *)joined(dir, "/one.exe").ptr));
    CHECK(finds("one.exe", dir, (const char *)joined(dir, "/one.exe").ptr));
    CHECK(finds("ONE.EXE", dir, (const char *)joined(dir, "/ONE.EXE").ptr));
    CHECK(finds("two", dir, (const char *)joined(dir, "/two.bat").ptr));
    CHECK(finds("both", dir, (const char *)joined(dir, "/both.com").ptr));
    CHECK(finds("v3.11", dir, (const char *)joined(dir, "/v3.11.exe").ptr));
    CHECK(finds("plain", dir, (const char *)joined(dir, "/plain").ptr));
    static const char *const none[] = {"folder", "folder.exe", "", ".", "..", "one.", "one.exe.", "one.exe ", "C:one", "one:x", "dot", "\"one\"", "no-such-program"};
    for (size_t i = 0; i < sizeof none / sizeof *none; i++) CHECK(finds(none[i], dir, NULL));
    snprintf(path, sizeof path, ".;;\"%s/s;t\";C:relative;%s", dir, dir);
    CHECK(finds("deep", path, (const char *)joined(dir, "/s;t/deep.exe").ptr));
    CHECK(finds("one", path, (const char *)joined(dir, "/one.exe").ptr));
    // A path is given back as written, its end added; one that has nothing is null.
    kova_string got = {0};
    CHECK(kova_native_os_process_find_ref(NULL, REF(joined(dir, "\\one")), STRINGS(NULL, 0), STRINGS(NULL, 0), &got, here) == 0 && same(got, (const char *)joined(dir, "\\one.exe").ptr));
    CHECK(kova_native_os_process_find_ref(NULL, REF(joined(dir, "/none")), STRINGS(NULL, 0), STRINGS(NULL, 0), &got, here) == KOVA_UNKNOWN_PROGRAM);
    kova_drop_string(&got);
    // Neither the working directory nor the drive that is on is an entry, by any spelling: a program planted there isn't run.
    wchar_t before[MAX_PATH], now[MAX_PATH];
    CHECK(GetCurrentDirectoryW(MAX_PATH, before) != 0 && kova_wide(dir, now, MAX_PATH) && SetCurrentDirectoryW(now));
    file_of(text("findstr.exe"), "x");
    const char *const on_drive = strchr(dir, '/');
    static const char *const here_too[] = {"", ".", ";", "./", "\"\"", "..", "\\", "/"};
    for (size_t i = 0; i < sizeof here_too / sizeof *here_too; i++) CHECK(finds("one", here_too[i], NULL));
    CHECK(finds("one", on_drive, NULL));
    kova_string found = {0};
    CHECK(kova_native_os_process_find_ref(NULL, REF(text("findstr")), STRINGS(NULL, 0), STRINGS(NULL, 0), &found, here) == 0);
    CHECK(found.len > 22 && _strnicmp((const char *)found.ptr + 2, "/windows/system32/", 18) == 0);
    kova_drop_string(&found);
    // A path from the child's directory, not this program's.
    CHECK(kova_native_os_mkdir(REF(text("sub")), 0777, here) == 0);
    wchar_t mine[MAX_PATH], copy[2 * MAX_PATH];
    CHECK(kova_wide((const char *)self().ptr, mine, MAX_PATH) && kova_wide((const char *)joined(dir, "/sub/me.exe").ptr, copy, 2 * MAX_PATH) && CopyFileW(mine, copy, TRUE));
    const kova_string exits[] = {text("process"), text("cwd")};
    struct ended e = run((struct launch){.program = text("./me"), .cwd = "sub", .args = exits, .arg_count = 2});
    CHECK(e.failure == 0 && e.out.len > 4 && memcmp(e.out.ptr + e.out.len - 4, "\\sub", 4) == 0);
    ended_free(&e);
    CHECK(fails((struct launch){.program = text("./me"), .args = exits, .arg_count = 2}) == 5);
    // Failures: nothing there, a directory, a file that is no program, and one with a `/` behind it.
    CHECK(fails((struct launch){.program = text("no-such-program")}) == KOVA_UNKNOWN_PROGRAM);
    CHECK(fails((struct launch){.program = joined(dir, "/none.exe")}) == 5);
    CHECK(fails((struct launch){.program = joined(dir, "/sub")}) == 6);
    CHECK(fails((struct launch){.program = joined(dir, "/plain")}) == 4);
    CHECK(fails((struct launch){.program = joined(dir, "/one.exe/")}) == 9);
    CHECK(fails((struct launch){.program = joined(dir, "/one.exe/x")}) == 9);
    // The child's directory: missing, a file, one that a process can't have.
    CHECK(fails((struct launch){.role = "cwd", .cwd = "none"}) == 5);
    CHECK(fails((struct launch){.role = "cwd", .cwd = "plain"}) == 9);
    CHECK(kova_native_os_mkdir(REF(text("end.")), 0777, here) == 0);
    CHECK(fails((struct launch){.role = "cwd", .cwd = "end."}) == 4);
    // A program Win32 can't name.
    file_of(text("end./x"), "x");
    CHECK(kova_wide((const char *)joined("//?/", (const char *)joined(dir, "/end./me.exe").ptr).ptr, copy, 2 * MAX_PATH));
    for (wchar_t *p = copy; *p != 0; p++)
        if (*p == '/') *p = '\\';
    CHECK(CopyFileW(mine, copy, TRUE));
    const kova_string quiet[] = {text("process"), text("exit"), text("5")};
    e = run((struct launch){.program = text("end./me.exe"), .args = quiet, .arg_count = 3});
    CHECK(e.failure == 0 && e.code == 5);
    ended_free(&e);
    CHECK(SetCurrentDirectoryW(before));
    temp_dir_end(dir);
}

// This program's own file, by its longest name.
static void test_this_executable(void) {
    kova_string path = {0};
    CHECK(kova_os_process_executable(NULL, &path, here) == 0);
    bool same_file = false;
    CHECK(kova_native_os_same_file(&path, REF(self()), &same_file, here) == 0 && same_file);
    CHECK(path.len > 3 && path.ptr[1] == ':' && path.ptr[2] == '/' && memchr(path.ptr, '\\', path.len) == NULL);
    kova_drop_string(&path);
    CHECK(kova_os_process_pid(NULL, here) == GetCurrentProcessId());
}

// ── Streams ─────────────────────────────────────────────────────────────────────────────────
static void test_process_streams(void) {
    char want[64];
    // Nothing: the null device, which takes what is written.
    snprintf(want, sizeof want, "%d -1 1 1 1", FILE_TYPE_CHAR);
    CHECK(prints((struct launch){.role = "streams"}, want));
    CHECK(prints((struct launch){.role = "cat"}, ""));
    // Bytes: a file nobody can write, at its start.
    snprintf(want, sizeof want, "%d 0 0 1 1", FILE_TYPE_DISK);
    CHECK(prints((struct launch){.role = "streams", .in_kind = 1, .bytes = "hello"}, want));
    CHECK(prints((struct launch){.role = "cat", .in_kind = 1, .bytes = "hello"}, "hello"));
    CHECK(prints((struct launch){.role = "cat", .in_kind = 1, .bytes = ""}, ""));
    char *const dir = temp_dir();
    // A file: from where this program is in it.
    file_of(joined(dir, "/in"), "hello there");
    uint8_t kind;
    char got[64] = {0};
    int32_t in = kova_native_os_open(NULL, REF(joined(dir, "/in")), 0, 0666, &kind, here);
    CHECK(in >= 3 && read_some(in, NULL, got, 6) == 6);
    CHECK(prints((struct launch){.role = "cat", .in_kind = 2, .in = in}, "there"));
    kova_os_close(NULL, in, here);
    // Files to write: one from where it is, one at its end, and both streams to one.
    file_of(joined(dir, "/out"), "");
    int32_t out = kova_native_os_open(NULL, REF(joined(dir, "/out")), 1, 0666, &kind, here);
    CHECK(out >= 3 && write_all(out, NULL, "ab", 2) == 0);
    CHECK(prints((struct launch){.role = "cat", .in_kind = 1, .bytes = "cd", .out = out}, ""));
    kova_os_close(NULL, out, here);
    out = kova_native_os_open(NULL, REF(joined(dir, "/out")), 2, 0666, &kind, here);
    CHECK(out >= 3 && prints((struct launch){.role = "cat", .in_kind = 1, .bytes = "ef", .out = out, .err = -2}, ""));
    CHECK(prints((struct launch){.role = "cat", .in_kind = 1, .bytes = "gh", .out = out, .err = -1}, ""));
    kova_os_close(NULL, out, here);
    kova_string whole = {0};
    in = kova_native_os_open(NULL, REF(joined(dir, "/out")), 0, 0666, &kind, here);
    CHECK(kova_os_read_all(NULL, &in, kind, 100, &whole, here) == 0 && same(whole, "abcdefgh"));
    kova_os_close(NULL, in, here);
    kova_drop_string(&whole);
    temp_dir_end(dir);
    // This program's own streams, there or not.
    const HANDLE saved = GetStdHandle(STD_INPUT_HANDLE);
    CHECK(SetStdHandle(STD_INPUT_HANDLE, NULL));
    CHECK(prints((struct launch){.role = "streams", .in_kind = 2, .in = 0}, "0 -1 0 1 1"));
    HANDLE from, to;
    CHECK(CreatePipe(&from, &to, NULL, 0) && SetStdHandle(STD_INPUT_HANDLE, from));
    plain_write(to, "by hand", 7);
    CloseHandle(to);
    CHECK(prints((struct launch){.role = "cat", .in_kind = 2, .in = 0}, "by hand"));
    CloseHandle(from);
    CHECK(SetStdHandle(STD_INPUT_HANDLE, saved));
    // Both kept: more of each than a pipe holds; and in the order they are written.
    struct ended e = run((struct launch){.role = "both"});
    CHECK(e.failure == 0 && e.code == 0 && e.out.len == 300001 && e.err.len == 300001 && e.out.ptr[300000] == 'O' && e.err.ptr[300000] == 'E');
    ended_free(&e);
    e = run((struct launch){.role = "both", .err = -2});
    CHECK(e.failure == 0 && e.out.len == 600002 && e.err.len == 0 && e.out.ptr[0] == 'e' && memcmp(e.out.ptr + 600000, "EO", 2) == 0);
    ended_free(&e);
}

// Threads of a child that write at once by plain calls: each line comes whole, through a pipe of `run` and one the program made.
static bool lines_whole(const uint8_t *p, size_t n) {
    size_t wrong = n % 100;
    for (size_t at = 0; at + 100 <= n; at += 100) wrong += p[at + 99] != '\n' || memcmp(p + at, p + at + 1, 98) != 0;
    if (wrong != 0) fprintf(stderr, "  %zu wrong in %zu bytes\n", wrong, n);
    return wrong == 0;
}

static void test_process_threads(void) {
    struct ended e = run((struct launch){.role = "threads", .err = -2});
    CHECK(e.failure == 0 && e.code == 0 && e.out.len == 1200000 && lines_whole(e.out.ptr, e.out.len));
    ended_free(&e);
    int32_t from, to;
    uint8_t failure, signal_number = 0;
    uint32_t code = 7;
    CHECK(kova_real_process_pipe(&from, &to) == 0);
    void *child = start((struct launch){.role = "threads", .out = to, .err = -2}, &failure);
    kova_os_close(NULL, to, here);
    kova_string whole = {0};
    const struct kova_stop stop = within(30000);
    CHECK(kova_os_read_all((void *)&stop, &from, 0, 1 << 24, &whole, here) == 0);
    CHECK(whole.len == 1200000 && lines_whole(whole.ptr, whole.len));
    kova_drop_string(&whole);
    kova_os_close(NULL, from, here);
    CHECK(wait_ms(&child, 10000, &code, &signal_number) == 0 && code == 0);
    kova_os_child_drop(NULL, child, here);
    // `a | b`: b ends as a does.
    CHECK(kova_real_process_pipe(&from, &to) == 0);
    void *a = start((struct launch){.role = "both", .out = to, .err = -1}, &failure);
    kova_os_close(NULL, to, here);
    e = run((struct launch){.role = "cat", .in_kind = 2, .in = from});
    kova_os_close(NULL, from, here);
    CHECK(e.failure == 0 && e.code == 0 && e.out.len == 300001);
    ended_free(&e);
    CHECK(wait_ms(&a, 10000, &code, &signal_number) == 0 && code == 0);
    kova_os_child_drop(NULL, a, here);
}

// Children started at once by many threads: a pipe ends with the child that has it, though its neighbours live on.
static void apart_once(size_t i) {
    int32_t from, to;
    uint8_t failure;
    CHECK(kova_real_process_pipe(&from, &to) == 0);
    void *const quick = start((struct launch){.role = "exit", .args = REF(text("0")), .arg_count = 1, .out = to, .err = -1}, &failure);
    void *const slow = start((struct launch){.role = "sleep", .args = REF(text("20000")), .arg_count = 1}, &failure);
    kova_os_close(NULL, to, here);
    char byte;
    const struct kova_stop stop = within(10000);
    CHECK(read_some(from, &stop, &byte, 1) == 0);
    kova_os_close(NULL, from, here);
    kova_os_child_drop(NULL, quick, here);
    kova_os_child_drop(NULL, slow, here);
    (void)i;
}

static void test_process_handles(void) {
    crowd(48, apart_once);
    // One that this program's C marked for children: not on the list, so not in the child.
    SECURITY_ATTRIBUTES all = {sizeof all, NULL, TRUE};
    const HANDLE marked = CreateEventW(&all, TRUE, FALSE, NULL);
    // A number the child has no other handle at.
    HANDLE high = NULL;
    HANDLE spent[400];
    for (int i = 0; i < 400; i++) CHECK(DuplicateHandle(GetCurrentProcess(), marked, GetCurrentProcess(), &spent[i], 0, TRUE, DUPLICATE_SAME_ACCESS));
    high = spent[399];
    char number[24];
    snprintf(number, sizeof number, "%d", (int)as_fd(high));
    CHECK(prints((struct launch){.role = "has", .args = REF(text(number)), .arg_count = 1}, "0"));
    for (int i = 0; i < 400; i++) CloseHandle(spent[i]);
    CloseHandle(marked);
    // Starts that work and that fail leave nothing open.
    CHECK(fails((struct launch){.program = text("C:/no/such.exe"), .in_kind = 1, .bytes = "x"}) == 5);
    CHECK(prints((struct launch){.role = "cat", .in_kind = 1, .bytes = "x", .own_group = true}, "x"));
    const int before = descriptors();
    for (int i = 0; i < 5; i++) {
        CHECK(fails((struct launch){.program = text("C:/no/such.exe"), .in_kind = 1, .bytes = "x"}) == 5);
        CHECK(prints((struct launch){.role = "cat", .in_kind = 1, .bytes = "x", .own_group = true}, "x"));
    }
    CHECK(descriptors() == before);
}

// ── Ends ────────────────────────────────────────────────────────────────────────────────────
static bool ends_so(const char *role, const char *arg, uint32_t code, uint8_t signal_number) {
    struct ended e = run((struct launch){.role = role, .args = REF(text(arg)), .arg_count = 1});
    const bool good = e.failure == 0 && e.code == code && e.signal_number == signal_number;
    if (!good) fprintf(stderr, "  %s %s: failure %d, code %#x, signal %d\n", role, arg, e.failure, e.code, e.signal_number);
    ended_free(&e);
    return good;
}

static void *wait_main(void *p) {
    struct std_reader *const r = p;
    void *const child = start((struct launch){.role = "sleep", .args = REF(text("300")), .arg_count = 1, .out = -1, .err = -1}, &(uint8_t){0});
    void *c = child;
    uint32_t code = 7;
    uint8_t signal_number = 7;
    const uint64_t begin = kova_sys_monotonic();
    CHECK(kova_os_child_wait(NULL, r->stop, &c, &code, &signal_number, here) == 0 && code == 0 && signal_number == 0);
    CHECK(kova_sys_monotonic() - begin < 20000 * MS);
    kova_os_child_drop(NULL, child, here);
    return NULL;
}

static void test_processes(void) {
    struct kova_child c = {0};
    CHECK(kova_start_failure(&c, ERROR_ACCESS_DENIED) == 6 && c.blocked == 0);
    CHECK(kova_start_failure(&c, 225) == 6 && c.blocked == 225);
    CHECK(kova_start_failure(&c, 4551) == 6 && c.blocked == 4551);
    CHECK(ends_so("exit", "0", 0, 0) && ends_so("exit", "3", 3, 0) && ends_so("exit", "137", 137, 0) && ends_so("exit", "259", 259, 0));
    CHECK(ends_so("exit", "4294967295", 4294967295, 0) && ends_so("exit", "3221225477", 0, 11)); // a crash's code handed on
    CHECK(ends_so("write", "", 0, 11) && ends_so("divide", "", 0, 8) && ends_so("illegal", "", 0, 4));
    CHECK(ends_so("abort", "", 0, 6) && ends_so("panic", "", 0, 6));
    // One whose reader has gone.
    int32_t from, to;
    uint8_t failure, signal_number = 0;
    uint32_t code = 7;
    CHECK(kova_real_process_pipe(&from, &to) == 0);
    void *child = start((struct launch){.role = "print", .out = to, .err = -1}, &failure);
    kova_os_close(NULL, to, here);
    kova_os_close(NULL, from, here);
    CHECK(wait_ms(&child, 10000, &code, &signal_number) == 0 && code == 0 && signal_number == 13);
    kova_os_child_drop(NULL, child, here);
    // A wait ends by its time or a request and leaves the child, which a kill then ends; its end is told again.
    child = start((struct launch){.role = "sleep", .args = REF(text("20000")), .arg_count = 1, .out = -1, .err = -1}, &failure);
    CHECK(kova_os_child_pid(NULL, child, here) != 0);
    CHECK(wait_ms(&child, 0, &code, &signal_number) == KOVA_TIMED_OUT && wait_ms(&child, 50, &code, &signal_number) == KOVA_TIMED_OUT);
    struct kova_stop stop = {.until = UINT64_MAX, .due = KOVA_TIMED_OUT};
    struct later l = {50, &stop};
    pthread_t id;
    CHECK(pthread_create(&id, NULL, cancel_later, &l) == 0);
    CHECK(kova_os_child_wait(NULL, &stop, &child, &code, &signal_number, here) == KOVA_CANCELLED);
    CHECK(pthread_join(id, NULL) == 0);
    // Windows can't ask it to end.
    CHECK(kova_os_child_signal(NULL, child, 15, here) == 4 && kova_os_child_signal(NULL, child, 2, here) == 4 && kova_os_child_signal(NULL, child, 10, here) == 4);
    CHECK(kova_os_child_signal(NULL, child, 9, here) == 0);
    for (int i = 0; i < 2; i++) CHECK(wait_ms(&child, 10000, &code, &signal_number) == 0 && code == 0 && signal_number == 9);
    CHECK(kova_os_child_wait(NULL, &stop, &child, &code, &signal_number, here) == KOVA_CANCELLED);
    CHECK(kova_os_child_signal(NULL, child, 9, here) == 0 && kova_os_child_signal(NULL, child, 15, here) == 0);
    kova_os_child_drop(NULL, child, here);
    // A stop of `run` ends its wait at once.
    child = start((struct launch){.role = "sleep", .args = REF(text("20000")), .arg_count = 1}, &failure);
    kova_string out = {0}, err = {0};
    const struct kova_stop soon = within(50);
    CHECK(kova_os_process_output(NULL, (void *)&soon, child, &code, &signal_number, &out, &err, here) == KOVA_TIMED_OUT);
    const DWORD pid = kova_os_child_pid(NULL, child, here);
    kova_os_child_drop(NULL, child, here);
    CHECK(!pid_runs(pid, false));
    // A detached one lives on.
    child = start((struct launch){.role = "sleep", .args = REF(text("20000")), .arg_count = 1, .own_group = true, .out = -1, .err = -1}, &failure);
    const DWORD free_pid = kova_os_child_pid(NULL, child, here);
    kova_os_child_detach(NULL, child, here);
    CHECK(kova_os_child_wait(NULL, NULL, &child, &code, &signal_number, here) == 4 && kova_os_child_signal(NULL, child, 9, here) == 0);
    kova_os_child_drop(NULL, child, here);
    CHECK(pid_runs(free_pid, true));
    pid_end(free_pid);
    // Many at once, each waited for by a thread of its own.
    static pthread_t all[70];
    struct kova_stop none = {.until = UINT64_MAX, .due = KOVA_TIMED_OUT};
    struct std_reader r = {.stop = &none};
    for (int i = 0; i < 70; i++) CHECK(pthread_create(&all[i], NULL, wait_main, &r) == 0);
    for (int i = 0; i < 70; i++) CHECK(pthread_join(all[i], NULL) == 0);
}

// ── Groups ──────────────────────────────────────────────────────────────────────────────────
// The first line of a child's output, a number.
static DWORD told_pid(int32_t from) {
    char line[32] = {0};
    const struct kova_stop stop = within(20000);
    for (size_t n = 0; n < sizeof line - 1 && read_some(from, &stop, line + n, 1) == 1 && line[n] != '\n'; n++) {
    }
    const DWORD pid = (DWORD)strtoull(line, NULL, 10);
    CHECK(pid != 0);
    return pid;
}

// A child and one that it started: how the second is after the first has been killed or dropped.
static void group_ends(struct launch l, bool by_drop, bool reaches) {
    int32_t from, to;
    uint8_t failure, signal_number = 0;
    uint32_t code = 7;
    CHECK(kova_real_process_pipe(&from, &to) == 0);
    l.out = to;
    l.err = -1;
    void *child = start(l, &failure);
    kova_os_close(NULL, to, here);
    CHECK(child != NULL);
    const DWORD second = told_pid(from);
    kova_os_close(NULL, from, here);
    CHECK(pid_runs(second, true));
    if (!by_drop) {
        CHECK(kova_os_child_signal(NULL, child, 9, here) == 0);
        CHECK(wait_ms(&child, 10000, &code, &signal_number) == 0 && signal_number == 9);
    }
    kova_os_child_drop(NULL, child, here);
    CHECK(pid_runs(second, !reaches) == !reaches);
    pid_end(second);
}

static void test_process_groups(void) {
    const kova_string stays[] = {text("stays")};
    for (int by_drop = 0; by_drop < 2; by_drop++) {
        group_ends((struct launch){.role = "parent", .args = stays, .arg_count = 1}, by_drop, false);
        group_ends((struct launch){.role = "parent", .args = stays, .arg_count = 1, .own_group = true}, by_drop, true);
    }
    // A process that leaves the job on purpose is out of reach, as one that leaves a group is on other systems.
    group_ends((struct launch){.role = "parent", .args = REF(text("leaves")), .arg_count = 1, .own_group = true}, false, false);
    // A batch file's kill reaches what it runs.
    char *const dir = temp_dir();
    char shim[5 * MAX_PATH];
    snprintf(shim, sizeof shim, "@\"%s\" process parent stays\r\n", self().ptr);
    file_of(joined(dir, "/stay.cmd"), shim);
    group_ends((struct launch){.program = joined(dir, "/stay.cmd")}, false, true);
    group_ends((struct launch){.program = joined(dir, "/stay.cmd")}, true, true);
    // `run` returns at the child's end, though another still has its pipes, which lives on, but in a dropped group.
    const uint64_t begin = kova_sys_monotonic();
    struct ended e = run((struct launch){.role = "parent"});
    CHECK(e.failure == 0 && e.code == 0 && kova_sys_monotonic() - begin < 15000 * MS);
    const DWORD left = e.out.len == 0 ? 0 : (DWORD)plain_int((const char *)e.out.ptr);
    CHECK(left != 0 && pid_runs(left, true));
    pid_end(left);
    ended_free(&e);
    temp_dir_end(dir);
}

// ── The environment and the directory ───────────────────────────────────────────────────────
static bool env_holds(kova_string all, const char *want) {
    for (size_t at = 0; at < all.len; at += strlen((const char *)all.ptr + at) + 1)
        if (strcmp((const char *)all.ptr + at, want) == 0) return true;
    return false;
}

static size_t env_count(kova_string all, const char *name) {
    size_t n = 0;
    for (size_t at = 0; at < all.len; at += strlen((const char *)all.ptr + at) + 1)
        n += _strnicmp((const char *)all.ptr + at, name, strlen(name)) == 0 && all.ptr[at + strlen(name)] == '=';
    return n;
}

static void test_process_environment(void) {
    CHECK(SetEnvironmentVariableW(L"KOVA_Mixed", L"before") && SetEnvironmentVariableW(L"KOVA_GONE", L"x"));
    const kova_string steps[] = {text("+kova_mIXED"), text("-Kova_Gone"), text("+KOVA_\xc3\x89T\xc3\xa9"), text("+KOVA_EMPTY"), text("+KOVA_BAD=")};
    const kova_string values[] = {text("after = \xf0\x9f\x98\x80"), text(""), text("1"), text(""), text("")};
    struct ended e = run((struct launch){.role = "env", .steps = steps, .values = values, .step_count = 4});
    CHECK(e.failure == 0 && e.code == 0);
    CHECK(env_holds(e.out, "kova_mIXED=after = \xf0\x9f\x98\x80") && env_count(e.out, "KOVA_MIXED") == 1 && env_count(e.out, "KOVA_GONE") == 0);
    CHECK(env_holds(e.out, "KOVA_\xc3\x89T\xc3\xa9=1") && env_holds(e.out, "KOVA_EMPTY=") && env_count(e.out, "PATH") == 1);
    ended_free(&e);
    CHECK(fails((struct launch){.role = "env", .steps = steps, .values = values, .step_count = 5}) == 4);
    // Names that differ by the case of a letter beyond ASCII are one.
    const kova_string twice[] = {text("+KOVA_\xc3\x89"), text("+kova_\xc3\xa9")}, two[] = {text("1"), text("2")};
    e = run((struct launch){.role = "env", .steps = twice, .values = two, .step_count = 2});
    CHECK(env_holds(e.out, "kova_\xc3\xa9=2") && !env_holds(e.out, "KOVA_\xc3\x89=1"));
    ended_free(&e);
    // `clear` leaves `SystemRoot` alone, which a `remove` after it takes too.
    const kova_string clear[] = {text("*"), text("+b"), text("+A"), text("-SYSTEMROOT")}, set[] = {text(""), text("2"), text("1"), text("")};
    e = run((struct launch){.role = "env", .steps = clear, .values = set, .step_count = 3});
    CHECK(e.failure == 0 && env_count(e.out, "SystemRoot") == 1 && e.out.len > 8 && memcmp(e.out.ptr, "A=1\0b=2\0", 8) == 0);
    size_t prefix = 8;
#if defined(__aarch64__)
    // Windows on Arm may insert the child's architecture even in a cleared environment.
    if (env_holds(e.out, "PROCESSOR_ARCHITECTURE=ARM64")) prefix += sizeof "PROCESSOR_ARCHITECTURE=ARM64";
#endif
    CHECK(e.out.len > prefix && e.out.len == prefix + strlen((const char *)e.out.ptr + prefix) + 1);
    ended_free(&e);
    struct ended bare = run((struct launch){.role = "exit", .args = REF(text("4")), .arg_count = 1, .steps = (const kova_string[]){text("*"), text("-SystemRoot")}, .values = set, .step_count = 2});
    CHECK(bare.failure == 0 && bare.code == 4);
    ended_free(&bare);
}

// ── Signals ─────────────────────────────────────────────────────────────────────────────────
// The numbers are Linux's, and a stop may list any, though most never come.
static void test_signals(void) {
    static const uint8_t linux_numbers[] = {2, 15, 1, 3, 9, 6, 14, 13, 10, 12, 19, 20, 18, 28, 11, 7, 8, 4};
    for (uint8_t i = 0; i < sizeof linux_numbers; i++) CHECK(kova_os_signal_number(i, here) == linux_numbers[i]);
    void *const stop = stop_on(10);
    CHECK(!kova_os_stop_requested(stop, here) && kova_signal_holds.count[9] == 1);
    void *const second = kova_os_stop_on(NULL, UINT64_C(1) << 9 | 1, here);
    CHECK(kova_signal_holds.count[9] == 2 && kova_signal_holds.count[0] == 1);
    kova_os_stop_drop(stop, here);
    CHECK(kova_signal_holds.count[9] == 1);
    kova_os_stop_request(second, here);
    CHECK(kova_signal_holds.count[9] == 0 && kova_signal_holds.count[0] == 0 && kova_signals.first == NULL);
    kova_os_stop_drop(second, here);
}

// In a console: each event requests the stop that lists it, and with none ends the program.
static void events_child(const char *told) {
    console_child(told);
    CHECK(SetConsoleCtrlHandler(NULL, FALSE)); // whoever started the suite may have Ctrl-C off
    void *stop = stop_on(2), *const other = stop_on(15);
    tell("ctrl-c;");
    CHECK(requested(stop) && !kova_os_stop_requested(other, here));
    kova_os_stop_drop(stop, here);
    CHECK(GenerateConsoleCtrlEvent(CTRL_BREAK_EVENT, 0) && requested(other));
    kova_os_stop_drop(other, here);
    // The size of the window.
    stop = stop_on(28);
    Sleep(400);
    CHECK(!kova_os_stop_requested(stop, here));
    tell("resize;");
    CHECK(requested(stop));
    kova_os_stop_drop(stop, here);
    // The mode of the terminal, put back though Ctrl-Break ends the program.
    int32_t tty = 0, copy;
    void *mode;
    CHECK(kova_os_tty_raw(NULL, &tty, &copy, &mode, here) == 0);
    fflush(stderr);
    if (failures != 0) ExitProcess(1);
    (void)GenerateConsoleCtrlEvent(CTRL_BREAK_EVENT, 0);
    Sleep(5000);
}

// A child that leads a group and has said that it is ready.
static void *start_ready(const char *role) {
    int32_t from, to;
    uint8_t failure;
    CHECK(kova_real_process_pipe(&from, &to) == 0);
    void *const child = start((struct launch){.role = role, .own_group = true, .in_kind = 2, .in = 0, .out = to, .err = 2}, &failure);
    kova_os_close(NULL, to, here);
    const struct kova_stop stop = within(10000);
    char got[6];
    size_t n = 0;
    for (int64_t k; n < sizeof got && (k = (int64_t)read_some(from, &stop, got + n, sizeof got - n)) > 0;) n += (size_t)k;
    CHECK(n == 6 && memcmp(got, "ready;", 6) == 0);
    kova_os_close(NULL, from, here);
    return child;
}

// `child.signal` in a console: a child of a group of its own gets Ctrl-Break, whichever it is sent, and nobody else does.
static void group_child(const char *told) {
    console_child(told);
    void *const mine = stop_on(15), *const mine_too = stop_on(2);
    uint8_t failure, signal_number = 0;
    uint32_t code = 7;
    for (uint8_t number = 2; number <= 15; number += 13) {
        void *child = start((struct launch){.role = "sleep", .args = REF(text("20000")), .arg_count = 1, .own_group = true}, &failure);
        // One that is still starting has no console yet, and says so.
        uint8_t sent = 4;
        for (int i = 0; i < 1000 && sent == 4; i++, Sleep(5)) sent = kova_os_child_signal(NULL, child, number, here);
        CHECK(sent == 0);
        CHECK(wait_ms(&child, 10000, &code, &signal_number) == 0 && code == 0 && signal_number == number);
        kova_os_child_drop(NULL, child, here);
    }
    // One that lists it ends as it likes.
    void *child = start_ready("listen");
    CHECK(kova_os_child_signal(NULL, child, 15, here) == 0);
    CHECK(wait_ms(&child, 10000, &code, &signal_number) == 0 && code == 42 && signal_number == 0);
    kova_os_child_drop(NULL, child, here);
    // One that an event ends puts the console's modes back, which outlive it.
    DWORD in[3], out[3];
    const HANDLE keys = GetStdHandle(STD_INPUT_HANDLE), screen = GetStdHandle(STD_OUTPUT_HANDLE);
    CHECK(GetConsoleMode(keys, &in[0]) && GetConsoleMode(screen, &out[0]));
    child = start_ready("raw");
    CHECK(GetConsoleMode(keys, &in[1]) && in[1] != in[0]);
    CHECK(kova_os_child_signal(NULL, child, 15, here) == 0);
    CHECK(wait_ms(&child, 10000, &code, &signal_number) == 0 && code == 0 && signal_number == 15);
    CHECK(GetConsoleMode(keys, &in[2]) && GetConsoleMode(screen, &out[2]) && in[2] == in[0] && out[2] == out[0]);
    kova_os_child_drop(NULL, child, here);
    // This program's console as its streams.
    child = start((struct launch){.role = "consoles", .in_kind = 2, .in = 0, .out = 1, .err = 2}, &failure);
    CHECK(wait_ms(&child, 10000, &code, &signal_number) == 0 && code == 42 && signal_number == 0);
    kova_os_child_drop(NULL, child, here);
    // One without a group can't be asked.
    child = start((struct launch){.role = "sleep", .args = REF(text("20000")), .arg_count = 1}, &failure);
    Sleep(300);
    CHECK(kova_os_child_signal(NULL, child, 15, here) == 4 && kova_os_child_signal(NULL, child, 2, here) == 4);
    kova_os_child_drop(NULL, child, here);
    // An event for a group whose last has just ended: Windows takes it, and it reaches nobody here.
    child = start((struct launch){.role = "exit", .args = REF(text("0")), .arg_count = 1, .own_group = true}, &failure);
    CHECK(wait_ms(&child, 10000, &code, &signal_number) == 0);
    for (int i = 0; i < 20; i++) (void)GenerateConsoleCtrlEvent(CTRL_BREAK_EVENT, kova_os_child_pid(NULL, child, here));
    kova_os_child_drop(NULL, child, here);
    Sleep(300);
    CHECK(!kova_os_stop_requested(mine, here) && !kova_os_stop_requested(mine_too, here));
    kova_os_stop_drop(mine, here);
    kova_os_stop_drop(mine_too, here);
    console_child_end();
}

// The console closes: the stop is requested, and the program has some seconds.
static void hangup_child(const char *told) {
    console_child(told);
    void *const stop = stop_on(1);
    tell("open;");
    CHECK(requested(stop));
    kova_os_stop_drop(stop, here);
    Sleep(700);
    tell("cleaned;");
    ExitProcess(43);
}

static void hangup_plain_child(const char *told) {
    console_child(told);
    tell("open;");
    Sleep(20000);
}

// In a program started with Ctrl-C off, as the first of a group is: it stays off, though a stop lists it.
static void ctrl_c_off_child(const char *told) {
    console_child(told);
    CHECK(SetConsoleCtrlHandler(NULL, TRUE));
    void *const stop = stop_on(2), *const other = stop_on(15);
    tell("off;");
    Sleep(500);
    CHECK(GenerateConsoleCtrlEvent(CTRL_BREAK_EVENT, 0) && requested(other) && !kova_os_stop_requested(stop, here));
    kova_os_stop_drop(stop, here);
    kova_os_stop_drop(other, here);
    console_child_end();
}

static void console_gone(child_main *run, const char *after, DWORD code) {
    struct console *const c = console_open(run);
    TOLD(c, "open;");
    ClosePseudoConsole(c->itself);
    if (after != NULL) TOLD(c, after);
    const DWORD ended = child_end(c->process);
    CHECK(ended == code);
    if (ended != code) fprintf(stderr, "  exit code %#lx\n", ended);
    for (int i = 0; i < 2; i++) CHECK(pthread_join(c->readers[i], NULL) == 0);
    CloseHandle(c->keys);
    CloseHandle(c->screen);
    CloseHandle(c->told);
    free(c);
}

static void test_console_events(void) {
    struct console *c = console_open(events_child);
    TOLD(c, "ctrl-c;");
    type(c, "\x03");
    TOLD(c, "resize;");
    CHECK(ResizePseudoConsole(c->itself, (COORD){90, 20}) == S_OK);
    console_close(c, STATUS_CONTROL_C_EXIT);
    c = console_open(ctrl_c_off_child);
    TOLD(c, "off;");
    type(c, "\x03");
    console_close(c, 0);
    c = console_open(group_child);
    console_close(c, 0);
    console_gone(hangup_child, "cleaned;", 43);
    console_gone(hangup_plain_child, NULL, STATUS_CONTROL_C_EXIT);
}

#define PROCESS_TESTS TEST(process_arguments), TEST(process_batch), TEST(process_find), TEST(process_streams), TEST(process_threads), TEST(process_handles), TEST(process_groups), TEST(process_environment), TEST(console_events),
