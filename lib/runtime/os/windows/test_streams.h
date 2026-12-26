// The streams and the terminal in Windows' part of the runtime's conformance suite (`KOVA_TEST_STREAMS` in
// `os/conformance_test.c`): pipes, standard streams of every kind, and programs in a console of their own.

static struct kova_stop within(unsigned ms) {
    return (struct kova_stop){.until = kova_sys_monotonic() + ms * MS, .due = KOVA_TIMED_OUT};
}

static int64_t read_some(int32_t fd, const struct kova_stop *stop, void *buf, size_t n) {
    return kova_native_os_read(NULL, (void *)stop, &fd, false, &(struct kova_native_mut_bytes){buf, n}, here);
}

static uint8_t write_all(int32_t fd, const struct kova_stop *stop, const void *p, size_t n) {
    return kova_native_os_file_write_ref((void *)stop, &fd, BYTES(p, n), here);
}

static int32_t as_fd(HANDLE h) {
    return (int32_t)(intptr_t)h;
}

struct later {
    unsigned ms;
    struct kova_stop *stop;
};

static void *cancel_later(void *p) {
    const struct later *const l = p;
    Sleep(l->ms);
    kova_stop_cancel(l->stop, KOVA_CANCELLED, NULL);
    return NULL;
}

// ── Pipes ───────────────────────────────────────────────────────────────────────────────────
enum { PIPED = 1 << 20 };

static uint8_t piped(size_t i) {
    return (uint8_t)(i * 7 + i / 251);
}

static void *pipe_writer(void *fd) {
    uint8_t *const all = malloc(PIPED);
    for (size_t i = 0; i < PIPED; i++) all[i] = piped(i);
    // In pieces of every size, so that readers meet the pipe empty, full and between.
    for (size_t at = 0, n; at < PIPED; at += n) {
        n = at % 977 + (at % 5 == 0 ? 30000 : 1);
        if (n > PIPED - at) n = PIPED - at;
        CHECK(write_all((int32_t)(uintptr_t)fd, NULL, all + at, n) == 0);
        if (at % 13 == 0) Sleep(0);
    }
    free(all);
    kova_os_close(NULL, (int32_t)(uintptr_t)fd, here);
    return NULL;
}

// Reads all that `pipe_writer` writes to `to`, each read with a time limit so short that many end by it: nothing is lost.
static void pipe_whole(int32_t from, int32_t to, bool limits) {
    pthread_t id;
    CHECK(pthread_create(&id, NULL, pipe_writer, (void *)(uintptr_t)to) == 0);
    static uint8_t buf[5000];
    size_t at = 0, wrong = 0;
    for (unsigned tries = 0;; tries++) {
        const struct kova_stop stop = {.until = kova_sys_monotonic() + tries % 700 * 1000, .due = KOVA_TIMED_OUT};
        const int64_t n = read_some(from, limits ? &stop : NULL, buf, at % 4999 + 1);
        if (n == 0) break;
        if (n == -KOVA_TIMED_OUT) continue;
        CHECK(n > 0);
        if (n < 0) break;
        for (int64_t i = 0; i < n; i++) wrong += buf[i] != piped(at++);
    }
    CHECK(at == PIPED && wrong == 0);
    CHECK(pthread_join(id, NULL) == 0);
}

static void test_pipes(void) {
    int32_t from = -1, to = -1;
    char got[8] = {0};
    CHECK(kova_real_process_pipe(&from, &to) == 0);
    CHECK(from >= 3 && to >= 3 && cloexec(from) && cloexec(to));
    CHECK(write_all(to, NULL, "abc", 3) == 0 && read_some(from, NULL, got, 2) == 2 && read_some(from, NULL, got + 2, 6) == 1);
    CHECK(memcmp(got, "abc", 3) == 0);
    // What a stop could end too, to a reader that isn't there yet.
    const struct kova_stop later = within(10000);
    CHECK(write_all(to, &later, "de", 2) == 0 && write_all(to, &later, "f", 1) == 0 && read_some(from, &later, got, 8) == 3);
    CHECK(memcmp(got, "def", 3) == 0);
    CHECK(read_some(to, NULL, got, 1) < 0 && write_all(from, NULL, "x", 1) != 0);
    CHECK(kova_native_os_read_exact_at(NULL, NULL, from, 0, &(struct kova_native_mut_bytes){(uint8_t *)got, 1}, here) == 4);
    uint8_t kind = 0;
    uint64_t size;
    uint32_t mode, nanos;
    int64_t seconds;
    CHECK(kova_os_file_stat(NULL, NULL, from, &kind, &size, &mode, &seconds, &nanos, here) == 0 && kind == 4);
    pipe_whole(from, to, false);
    CHECK(read_some(from, NULL, got, 1) == 0);
    kova_os_close(NULL, from, here);
    CHECK(kova_real_process_pipe(&from, &to) == 0);
    pipe_whole(from, to, true);
    kova_os_close(NULL, from, here);
    // The reader has gone: a failure, and the program goes on.
    CHECK(kova_real_process_pipe(&from, &to) == 0);
    kova_os_close(NULL, from, here);
    CHECK(write_all(to, NULL, "x", 1) == 4);
    kova_os_close(NULL, to, here);
}

// A stop ends a read of an empty pipe and a write to a full one: by its time, by a request, and by one made before.
static void stops(int32_t from, int32_t to, uint8_t (*write_to)(int32_t, const struct kova_stop *, const void *, size_t)) {
    static char big[1 << 20];
    char byte;
    for (int by = 0; by < 3; by++) {
        for (int writes = 0; writes < 2; writes++) {
            if (writes && to < 0) continue;
            struct kova_stop stop = {.until = by == 0 ? kova_sys_monotonic() + 50 * MS : UINT64_MAX, .due = KOVA_TIMED_OUT};
            struct later l = {50, &stop};
            pthread_t id;
            if (by == 1) CHECK(pthread_create(&id, NULL, cancel_later, &l) == 0);
            if (by == 2) kova_stop_cancel(&stop, KOVA_CANCELLED, NULL);
            const uint64_t start = kova_sys_monotonic();
            const int64_t n = writes ? -(int64_t)write_to(to, &stop, big, sizeof big) : read_some(from, &stop, &byte, 1);
            const uint64_t took = kova_sys_monotonic() - start;
            CHECK(n == -(by == 0 ? KOVA_TIMED_OUT : KOVA_CANCELLED));
            CHECK(by == 2 ? took < 40 * MS : took >= 40 * MS && took < 5000 * MS);
            if (by == 1) CHECK(pthread_join(id, NULL) == 0);
            // What the write had put there.
            while (writes) {
                const struct kova_stop soon = within(20);
                if (read_some(from, &soon, big, sizeof big) < 0) break;
            }
        }
    }
}

static void test_pipe_stops(void) {
    int32_t from, to;
    CHECK(kova_real_process_pipe(&from, &to) == 0);
    stops(from, to, write_all);
    kova_os_close(NULL, from, here);
    kova_os_close(NULL, to, here);
}

// ── Turns ───────────────────────────────────────────────────────────────────────────────────
static struct kova_claim turn;
static int turn_holders;
static bool turns_over;

// Holds the turn for no time, or until another asks for it, and is back at once to wait for it again.
static void *turn_holder(void *unused) {
    (void)unused;
    for (unsigned n = 0; !__atomic_load_n(&turns_over, __ATOMIC_RELAXED); n++) {
        const struct kova_stop stop = within(5000);
        CHECK(kova_claim_take(&turn, false, &stop, here) == 0);
        CHECK(__atomic_add_fetch(&turn_holders, 1, __ATOMIC_RELAXED) == 1);
        if (n % 8 == 0) (void)WaitForSingleObject(kova_claim_asked(&turn), 20);
        __atomic_sub_fetch(&turn_holders, 1, __ATOMIC_RELAXED);
        kova_claim_give(&turn);
    }
    return NULL;
}

static void test_turns_asked(void) {
    pthread_t id[2];
    for (int i = 0; i < 2; i++) CHECK(pthread_create(&id[i], NULL, turn_holder, NULL) == 0);
    for (int i = 0; i < 2000; i++) {
        while (__atomic_load_n(&turn_holders, __ATOMIC_RELAXED) == 0) (void)SwitchToThread();
        // Some give up while they wait.
        const struct kova_stop stop = within(i % 7 == 0 ? 0 : 4000);
        const uint8_t got = kova_claim_take(&turn, true, &stop, here);
        CHECK(got == 0 || (i % 7 == 0 && got == KOVA_TIMED_OUT));
        if (got != 0) continue;
        CHECK(__atomic_add_fetch(&turn_holders, 1, __ATOMIC_RELAXED) == 1);
        __atomic_sub_fetch(&turn_holders, 1, __ATOMIC_RELAXED);
        kova_claim_give(&turn);
    }
    __atomic_store_n(&turns_over, true, __ATOMIC_RELAXED);
    for (int i = 0; i < 2; i++) CHECK(pthread_join(id[i], NULL) == 0);
    CHECK(!turn.taken && turn.asking == 0 && turn.asked == NULL && turn.waiting == NULL);
}

// ── Standard streams ────────────────────────────────────────────────────────────────────────
static HANDLE std_in(HANDLE h) {
    CHECK(SetStdHandle(STD_INPUT_HANDLE, h));
    return h;
}

// Both ends of a pipe with a name, `from` open for overlapped calls or not.
static void named_pipe(HANDLE *from, HANDLE *to, bool overlapped) {
    static int made;
    char name[80];
    snprintf(name, sizeof name, "\\\\.\\pipe\\kova-conformance-%lu-%d", GetCurrentProcessId(), made++);
    *from = CreateNamedPipeA(name, PIPE_ACCESS_INBOUND | (overlapped ? FILE_FLAG_OVERLAPPED : 0), PIPE_TYPE_BYTE, 1, 0, 256, 0, NULL);
    *to = CreateFileA(name, GENERIC_WRITE, 0, NULL, OPEN_EXISTING, overlapped ? FILE_FLAG_OVERLAPPED : 0, NULL);
    CHECK(*from != INVALID_HANDLE_VALUE && *to != INVALID_HANDLE_VALUE);
}

struct std_reader {
    struct kova_stop *stop;
    int64_t n;
    char byte;
};

static void *std_reader_main(void *p) {
    struct std_reader *const r = p;
    r->n = read_some(0, r->stop, &r->byte, 1);
    return NULL;
}

// Two readers at once: each is stopped by its own stop, whichever of them Windows took first.
static void std_two_readers(HANDLE to) {
    for (int first = 0; first < 2; first++) {
        struct kova_stop stop[2] = {{.until = UINT64_MAX}, {.until = UINT64_MAX}};
        struct std_reader r[2] = {{.stop = &stop[0]}, {.stop = &stop[1]}};
        pthread_t id[2];
        for (int i = 0; i < 2; i++) {
            CHECK(pthread_create(&id[i], NULL, std_reader_main, &r[i]) == 0);
            Sleep(50);
        }
        kova_stop_cancel(&stop[first], KOVA_CANCELLED, NULL);
        CHECK(pthread_join(id[first], NULL) == 0 && r[first].n == -KOVA_CANCELLED);
        DWORD wrote;
        CHECK(WriteFile(to, "z", 1, &wrote, NULL));
        CHECK(pthread_join(id[1 - first], NULL) == 0 && r[1 - first].n == 1 && r[1 - first].byte == 'z');
    }
}

static void test_stdin_pipe(void) {
    HANDLE from, to;
    char got[8];
    for (int overlapped = 0; overlapped < 2; overlapped++) {
        named_pipe(&from, &to, overlapped);
        std_in(from);
        CHECK(!kova_os_is_tty(NULL, 0, here));
        stops(0, -1, NULL);
        std_two_readers(to);
        pipe_whole(0, as_fd(to), true);
        CHECK(read_some(0, NULL, got, 1) == 0);
        const struct kova_stop stop = within(5000);
        CHECK(read_some(0, &stop, got, 1) == 0);
        CloseHandle(from);
    }
    // One set not to wait has nothing now, which isn't the end.
    CHECK(CreatePipe(&from, &to, NULL, 0));
    std_in(from);
    DWORD mode = PIPE_NOWAIT, wrote;
    CHECK(SetNamedPipeHandleState(from, &mode, NULL, NULL));
    const struct kova_stop stop = within(50);
    CHECK(read_some(0, &stop, got, 1) == -KOVA_TIMED_OUT);
    CHECK(WriteFile(to, "ok", 2, &wrote, NULL) && read_some(0, NULL, got, 8) == 2);
    // All of it, by the call that reads a whole stream.
    CHECK(WriteFile(to, "the rest", 8, &wrote, NULL) && CloseHandle(to));
    kova_string all = {0};
    int32_t fd = 0;
    CHECK(kova_os_read_all(NULL, &fd, 0, 100, &all, here) == 0 && same(all, "the rest"));
    kova_drop_string(&all);
    CloseHandle(from);
}

static void test_stdin_file(void) {
    if (!dir_new()) return;
    char path[600], got[16];
    const kova_string file = in_dir(path, sizeof path, "in");
    int32_t fd = file_open(file, 5);
    CHECK(fd >= 3 && write_all(fd, NULL, "0123456789", 10) == 0);
    kova_os_close(NULL, fd, here);
    for (int overlapped = 0; overlapped < 2; overlapped++) {
        const HANDLE h = std_in(CreateFileA(path, GENERIC_READ, FILE_SHARE_READ, NULL, OPEN_EXISTING, overlapped ? FILE_FLAG_OVERLAPPED : 0, NULL));
        const struct kova_stop stop = within(5000);
        CHECK(!kova_os_is_tty(NULL, 0, here));
        CHECK(read_some(0, &stop, got, 3) == 3 && memcmp(got, "012", 3) == 0);
        CHECK(kova_native_os_read_exact_at(NULL, NULL, 0, 6, &(struct kova_native_mut_bytes){(uint8_t *)got, 4}, here) == 0 && memcmp(got, "6789", 4) == 0);
        CHECK(kova_native_os_read_exact_at(NULL, NULL, 0, 8, &(struct kova_native_mut_bytes){(uint8_t *)got, 4}, here) == KOVA_UNEXPECTED_EOF);
        CHECK(read_some(0, NULL, got, 2) == 2 && memcmp(got, "34", 2) == 0);
        LARGE_INTEGER place = {0};
        // Where a child that is given the handle goes on.
        if (!overlapped) CHECK(SetFilePointerEx(h, place, &place, FILE_CURRENT) && place.QuadPart == 5);
        uint8_t kind = 0;
        uint64_t size = 0;
        uint32_t mode, nanos;
        int64_t seconds;
        CHECK(kova_os_file_stat(NULL, NULL, 0, &kind, &size, &mode, &seconds, &nanos, here) == 0 && kind == 1 && size == 10);
        struct kova_file_mapping map = {0};
        CHECK(kova_os_file_map(NULL, NULL, 0, &map, here) == 0 && map.bytes.count == 10 && memcmp(map.bytes.items, "0123456789", 10) == 0);
        kova_os_file_unmap(&map, here);
        CHECK(read_some(0, NULL, got, 16) == 5 && read_some(0, NULL, got, 16) == 0 && read_some(0, &stop, got, 16) == 0);
        CloseHandle(h);
    }
    // Written by the program's prints, and as a file.
    const HANDLE out = CreateFileA(path, GENERIC_READ | GENERIC_WRITE, FILE_SHARE_READ, NULL, CREATE_ALWAYS, 0, NULL), saved = GetStdHandle(STD_OUTPUT_HANDLE);
    CHECK(SetStdHandle(STD_OUTPUT_HANDLE, out));
    const struct kova_stop stop = within(5000);
    fd = 1;
    CHECK(kova_os_print_write(NULL, false, (const uint8_t *)"one ", 4, here) == 0 && write_all(1, &stop, "two ", 4) == 0);
    CHECK(kova_native_os_write_at_ref(NULL, NULL, &fd, 0, BYTES("O", 1), here) == 0 && write_all(1, NULL, "three", 5) == 0);
    CHECK(kova_os_sync(1, here) == 0 && kova_os_set_size(NULL, NULL, &fd, 12, here) == 0);
    CHECK(kova_native_os_read_exact_at(NULL, NULL, 1, 0, &(struct kova_native_mut_bytes){(uint8_t *)got, 12}, here) == 0 && memcmp(got, "One two thre", 12) == 0);
    CHECK(SetStdHandle(STD_OUTPUT_HANDLE, saved));
    CloseHandle(out);
    CHECK(kova_native_os_remove_tree(REF(text(dir)), here) == 0);
}

// The null device, and nothing at all.
static void test_stdin_none(void) {
    char byte;
    const struct kova_stop stop = within(5000);
    const HANDLE none = std_in(CreateFileA("NUL", GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE, NULL, OPEN_EXISTING, 0, NULL));
    CHECK(!kova_os_is_tty(NULL, 0, here) && read_some(0, NULL, &byte, 1) == 0 && read_some(0, &stop, &byte, 1) == 0);
    CloseHandle(none);
    const HANDLE nothing[] = {NULL, INVALID_HANDLE_VALUE};
    for (int i = 0; i < 2; i++) {
        std_in(nothing[i]);
        CHECK(!kova_os_is_tty(NULL, 0, here) && read_some(0, NULL, &byte, 1) == -2 && read_some(0, &stop, &byte, 1) == -2);
        uint8_t kind;
        uint64_t size;
        uint32_t mode, nanos;
        int64_t seconds;
        kova_string all = {0};
        int32_t fd = 0;
        CHECK(kova_os_file_stat(NULL, NULL, 0, &kind, &size, &mode, &seconds, &nanos, here) == 2 && kova_os_read_all(NULL, &fd, 0, 9, &all, here) == 2);
    }
}

// A write to standard output, as a file, that a stop ends, on a pipe that is open either way.
static void test_stdout_stops(void) {
    for (int overlapped = 0; overlapped < 2; overlapped++) {
        HANDLE from, to;
        named_pipe(&from, &to, overlapped);
        const HANDLE saved = GetStdHandle(STD_OUTPUT_HANDLE);
        std_in(from);
        CHECK(SetStdHandle(STD_OUTPUT_HANDLE, to));
        stops(0, 1, write_all);
        CHECK(SetStdHandle(STD_OUTPUT_HANDLE, saved));
        CloseHandle(from);
        CloseHandle(to);
    }
}

// ── One overlapped pipe for both streams ────────────────────────────────────────────────────
// Threads that print to each without an end, and one that panics.
static void *both_main(void *which) {
    char line[24];
    const int k = (int)(uintptr_t)which;
    for (int i = 0;; i++) {
        snprintf(line, sizeof line, "%d %07d ~~~~~~~~~~~~\n", k, i);
        (void)kova_os_print_write(NULL, k % 2 != 0, (const uint8_t *)line, 23, here);
        if (k == 0 && i == 1000) kova_panic("in the midst of prints", here);
    }
}

static void both_child(const char *unused) {
    (void)unused;
    pthread_t id;
    for (uintptr_t i = 0; i < PRINTERS; i++) CHECK(pthread_create(&id, NULL, both_main, (void *)i) == 0);
    Sleep(INFINITE);
}

static void test_print_both(void) {
    HANDLE from, to;
    named_pipe(&from, &to, true);
    inherited(to);
    const HANDLE process = child_start("child", (uintptr_t)both_child - (uintptr_t)GetModuleHandleW(NULL), "", to, to);
    CloseHandle(to);
    static char got[1 << 22];
    size_t n = 0, lines = 0, lost = 0;
    for (int64_t k; (k = kova_read_at(from, 0, (uint8_t *)got + n, sizeof got - 1 - n, NULL, here)) > 0;) n += (size_t)k;
    CloseHandle(from);
    CHECK(child_end(process) == (DWORD)STATUS_STACK_BUFFER_OVERRUN);
    got[n] = 0;
    // Each thread's lines are all there, whole and in their order, but for the last, which the panic may have cut short.
    int next[PRINTERS] = {0};
    const char *panic = NULL;
    for (const char *p = got; p < got + n;) {
        const char *const end = strchr(p, '\n');
        if (end == NULL) break;
        if (memcmp(p, "panic: ", 7) == 0 || memcmp(p, "  in ", 5) == 0) {
            if (*p == 'p') panic = p;
        } else {
            const int k = *p - '0';
            lost += end - p != 22 || k < 0 || k >= PRINTERS || atoi(p + 2) != next[k];
            if (k >= 0 && k < PRINTERS) next[k]++;
            lines++;
        }
        p = end + 1;
    }
    CHECK(lines > 1000 && lost == 0 && next[0] == 1001);
    CHECK(panic != NULL && strncmp(panic, "panic: in the midst of prints at the conformance suite\n", 55) == 0);
}

// ── Consoles ────────────────────────────────────────────────────────────────────────────────
// A child in a console of its own, whose keys and screen are this program's by pipes. It tells what it does by `tell`,
// through a pipe apart, and its checks that fail show on its screen.
struct console {
    HPCON itself;
    HANDLE keys, screen, told, process;
    pthread_t readers[2];
    uint32_t seen, heard; // of each
    char shown[1 << 18], said[1 << 12];
};

static HANDLE tells;

static void tell(const char *what) {
    DWORD wrote;
    CHECK(WriteFile(tells, what, (DWORD)strlen(what), &wrote, NULL));
}

static void *console_screen(void *p) {
    struct console *const c = p;
    DWORD n;
    char rest[4096];
    // Read to its end, also past the room, as a console that nobody reads stands still.
    for (;;) {
        const uint32_t at = c->seen;
        const bool room = at < sizeof c->shown - 1;
        if (!ReadFile(c->screen, room ? c->shown + at : rest, room ? (DWORD)(sizeof c->shown - 1 - at) : sizeof rest, &n, NULL) || n == 0) return NULL;
        if (room) __atomic_store_n(&c->seen, at + n, __ATOMIC_RELEASE);
    }
}

static void *console_told(void *p) {
    struct console *const c = p;
    DWORD n;
    while (c->heard < sizeof c->said - 1 && ReadFile(c->told, c->said + c->heard, (DWORD)(sizeof c->said - 1 - c->heard), &n, NULL) && n != 0)
        __atomic_store_n(&c->heard, c->heard + n, __ATOMIC_RELEASE);
    return NULL;
}

static struct console *console_open(child_main *run) {
    struct console *const c = calloc(1, sizeof *c);
    HANDLE keys = NULL, screen = NULL, told = NULL;
    CHECK(CreatePipe(&keys, &c->keys, NULL, 0) && CreatePipe(&c->screen, &screen, NULL, 0) && CreatePipe(&c->told, &told, NULL, 0));
    inherited(told);
    CHECK(CreatePseudoConsole((COORD){80, 25}, keys, screen, 0, &c->itself) == S_OK);
    CloseHandle(keys);
    CloseHandle(screen);
    SIZE_T size = 0;
    (void)InitializeProcThreadAttributeList(NULL, 1, 0, &size);
    const LPPROC_THREAD_ATTRIBUTE_LIST with = malloc(size);
    CHECK(InitializeProcThreadAttributeList(with, 1, 0, &size));
    CHECK(UpdateProcThreadAttribute(with, 0, PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE, c->itself, sizeof c->itself, NULL, NULL));
    // No standard streams: those of this program's would be the child's else.
    STARTUPINFOEXW start = {.StartupInfo = {.cb = sizeof start, .dwFlags = STARTF_USESTDHANDLES}, .lpAttributeList = with};
    PROCESS_INFORMATION made = {0};
    char self[MAX_PATH], command[2 * MAX_PATH];
    wchar_t wide[2 * MAX_PATH];
    CHECK(GetModuleFileNameA(NULL, self, sizeof self) < sizeof self);
    snprintf(command, sizeof command, "\"%s\" child %llu %d", self, (unsigned long long)((uintptr_t)run - (uintptr_t)GetModuleHandleW(NULL)), (int)as_fd(told));
    CHECK(MultiByteToWideChar(CP_ACP, 0, command, -1, wide, 2 * MAX_PATH) != 0);
    CHECK(CreateProcessW(NULL, wide, NULL, NULL, TRUE, EXTENDED_STARTUPINFO_PRESENT, NULL, NULL, &start.StartupInfo, &made));
    CloseHandle(made.hThread);
    CloseHandle(told);
    free(with);
    c->process = made.hProcess;
    CHECK(pthread_create(&c->readers[0], NULL, console_screen, c) == 0 && pthread_create(&c->readers[1], NULL, console_told, c) == 0);
    return c;
}

static void type(struct console *c, const char *keys) {
    DWORD wrote;
    CHECK(WriteFile(c->keys, keys, (DWORD)strlen(keys), &wrote, NULL));
}

static bool arrives(const char *in, const uint32_t *n, const char *what) {
    for (int i = 0; i < 1600; i++, Sleep(5))
        if (__atomic_load_n(n, __ATOMIC_ACQUIRE) != 0 && strstr(in, what) != NULL) return true;
    fprintf(stderr, "  no \"%s\" in", what);
    for (const char *p = in; *p != 0 && p < in + 2000; p++) fprintf(stderr, *p < ' ' && *p >= 0 ? "<%02x>" : "%c", *p);
    fprintf(stderr, "\n");
    return false;
}
#define TOLD(c, what) CHECK(arrives((c)->said, &(c)->heard, what))
#define SHOWN(c, what) CHECK(arrives((c)->shown, &(c)->seen, what))

static void console_close(struct console *c, DWORD code) {
    // A missed input transition can leave the child waiting for keys the test will never send.
    if (WaitForSingleObject(c->process, 10000) == WAIT_TIMEOUT) CHECK(TerminateProcess(c->process, 1));
    const DWORD ended = child_end(c->process);
    CHECK(ended == code);
    ClosePseudoConsole(c->itself);
    for (int i = 0; i < 2; i++) CHECK(pthread_join(c->readers[i], NULL) == 0);
    if (ended != code) fprintf(stderr, "  exit code %#lx\n  told: %s\n  shown: %s\n", ended, c->said, c->shown);
    CloseHandle(c->keys);
    CloseHandle(c->screen);
    CloseHandle(c->told);
    free(c);
}

// The start and the end of what runs in one.
static void console_child(const char *told) {
    tells = (HANDLE)(intptr_t)strtoll(told, NULL, 10);
}

__attribute__((noreturn)) static void console_child_end(void) {
    fflush(stderr);
    ExitProcess(failures != 0);
}

struct modes {
    DWORD in, out;
};

static struct modes modes_now(void) {
    struct modes m = {0};
    const HANDLE in = CreateFileA("CONIN$", GENERIC_READ | GENERIC_WRITE, 3, NULL, OPEN_EXISTING, 0, NULL);
    const HANDLE out = CreateFileA("CONOUT$", GENERIC_READ | GENERIC_WRITE, 3, NULL, OPEN_EXISTING, 0, NULL);
    CHECK(GetConsoleMode(in, &m.in) && GetConsoleMode(out, &m.out));
    CloseHandle(in);
    CloseHandle(out);
    return m;
}

static bool modes_are(struct modes was) {
    const struct modes now = modes_now();
    return now.in == was.in && now.out == was.out;
}

// Another in the same console, with the same streams.
static HANDLE child_start_in(uintptr_t run, const char *told) {
    SetHandleInformation(tells, HANDLE_FLAG_INHERIT, HANDLE_FLAG_INHERIT);
    const HANDLE out = GetStdHandle(STD_OUTPUT_HANDLE), err = GetStdHandle(STD_ERROR_HANDLE);
    child_in = GetStdHandle(STD_INPUT_HANDLE);
    return child_start("child", run - (uintptr_t)GetModuleHandleW(NULL), told, out, err);
}

// The next read of standard input gives just `want`.
static bool reads(const char *want) {
    char got[256];
    const struct kova_stop stop = within(8000);
    const int64_t n = read_some(0, &stop, got, sizeof got);
    if (n == (int64_t)strlen(want) && memcmp(got, want, (size_t)n) == 0) return true;
    fprintf(stderr, "  read %d: %.*s, not %s\n", (int)n, n < 0 ? 0 : (int)n, got, want);
    return false;
}

static uint8_t tty_line(int32_t fd, bool secret, kova_string *line) {
    const struct kova_stop stop = within(8000);
    return kova_os_tty_read_line(NULL, (void *)&stop, &fd, secret, 1000, line, here);
}

static void terminal_child(const char *told) {
    console_child(told);
    for (int32_t i = 0; i < 3; i++) CHECK(kova_os_is_tty(NULL, i, here));
    CHECK(!kova_os_is_tty(NULL, as_fd(tells), here));
    // The first print turns sequences on for good.
    CHECK(kova_os_print_write(NULL, false, (const uint8_t *)"\x1b[1mbegin\x1b[m\n", 13, here) == 0);
    const struct modes was = modes_now();
    int32_t tty = -1;
    CHECK(kova_os_tty_open(NULL, &tty, here) == 0 && tty >= 3 && cloexec(tty));
    uint16_t columns = 0, rows = 0;
    CHECK(kova_os_tty_size(NULL, tty, &columns, &rows, here) == 0 && columns == 80 && rows == 25);
    CHECK(kova_os_tty_size(NULL, 1, &columns, &rows, here) == 0 && kova_os_tty_size(NULL, as_fd(tells), &columns, &rows, here) == 0);
    tell("sized;");
    for (int i = 0; i < 1000 && columns != 100; i++, Sleep(5)) CHECK(kova_os_tty_size(NULL, tty, &columns, &rows, here) == 0);
    CHECK(columns == 100 && rows == 30);
    kova_string line = {0};
    tell("line;");
    CHECK(tty_line(tty, false, &line) == 0 && same(line, "h\xc3\xa9llo \xf0\x9f\x98\x80"));
    CHECK(kova_native_os_tty_write_ref(NULL, tty, BYTES("Secret: ", 8), here) == 0);
    tell("secret;");
    CHECK(tty_line(tty, true, &line) == 0 && same(line, "p\xc3\xa4sswort"));
    CHECK(modes_are(was));
    tell("end;");
    CHECK(tty_line(tty, false, &line) == 200);
    tell("empty;");
    CHECK(tty_line(0, false, &line) == 0 && line.len == 0);
    CHECK(modes_are(was));
    // Every key as a terminal sends it, by reads of one byte.
    int32_t copy = 0;
    void *mode = NULL;
    CHECK(kova_os_tty_raw(NULL, &tty, &copy, &mode, here) == 0);
    tell("raw;");
    const char keys[] = "\x1b[A\x03\xc3\xa9\xf0\x9f\x98\x80\r\x1a\x1e\0";
    char got[sizeof keys] = {0};
    for (size_t i = 0; i < sizeof keys - 1; i++) {
        const struct kova_stop stop = within(8000);
        CHECK(kova_native_os_tty_read(NULL, (void *)&stop, &tty, &(struct kova_native_mut_bytes){(uint8_t *)got + i, 1}, here) == 1);
    }
    CHECK(memcmp(got, keys, sizeof keys) == 0);
    const struct kova_stop soon = within(50);
    CHECK(kova_native_os_tty_read(NULL, (void *)&soon, &tty, &(struct kova_native_mut_bytes){(uint8_t *)got, 1}, here) == -KOVA_TIMED_OUT);
    CHECK(kova_native_os_tty_write_ref(NULL, tty, BYTES("a\nb", 3), here) == 0);
    // Another inside it, ended after it.
    int32_t second_copy = 0;
    void *second = NULL;
    CHECK(kova_os_tty_raw(NULL, &tty, &second_copy, &second, here) == 0);
    kova_os_tty_put_back(NULL, copy, mode, here);
    CHECK(!modes_are(was));
    kova_os_tty_put_back(NULL, second_copy, second, here);
    CHECK(modes_are(was));
    kova_os_tty_close(NULL, tty, here);
    kova_drop_string(&line);
    console_child_end();
}

static void test_terminal(void) {
    struct console *const c = console_open(terminal_child);
    TOLD(c, "sized;");
    CHECK(ResizePseudoConsole(c->itself, (COORD){100, 30}) == S_OK);
    TOLD(c, "line;");
    type(c, "h\xc3\xa9llo \xf0\x9f\x98\x80\r");
    TOLD(c, "secret;");
    type(c, "p\xc3\xa4sx\x7fswort\r");
    TOLD(c, "end;");
    type(c, "\x1a\r");
    TOLD(c, "empty;");
    type(c, "\r");
    TOLD(c, "raw;");
    // A character of two units comes apart.
    type(c, "\x1b[A\x03\xc3\xa9\xf0\x9f");
    type(c, "\x98\x80\r\x1a\x1e");
    DWORD wrote;
    CHECK(WriteFile(c->keys, "", 1, &wrote, NULL)); // Ctrl-Space
    SHOWN(c, "h\xc3\xa9llo \xf0\x9f\x98\x80");
    SHOWN(c, "Secret:"); // painted again after the new size, a line goes without the blanks at its end
    WaitForSingleObject(c->process, 9000);
    CHECK(strstr(c->shown, "sswort") == NULL && strstr(c->shown, "**") == NULL);
    console_close(c, 0);
}

// ── A line that a stop leaves ───────────────────────────────────────────────────────────────
// A program that knows nothing of Kova's: it reads a line of the console it is in.
static void plain_child(const char *told) {
    console_child(told);
    char line[64];
    DWORD n = 0;
    tell("plain;");
    CHECK(ReadFile(GetStdHandle(STD_INPUT_HANDLE), line, sizeof line - 2, &n, NULL));
    line[n] = ';';
    line[n + 1] = 0;
    tell(line);
    console_child_end();
}

static void stopped_child(const char *told) {
    console_child(told);
    char got[64];
    // The start of a line is typed until the stop: none of it is given, and all of it is in the line that another read has.
    struct kova_stop stop = within(400);
    tell("one;");
    CHECK(read_some(0, &stop, got, sizeof got) == -KOVA_TIMED_OUT);
    tell("two;");
    CHECK(reads("ab\xc3\xa9 done\n"));
    // Stops that meet a line's end at every place: lines come whole and in order.
    tell("many;");
    size_t n = 0;
    static char all[4096];
    for (unsigned tries = 0; n < 50 * 5; tries++) {
        stop = (struct kova_stop){.until = kova_sys_monotonic() + tries % 7 * MS, .due = KOVA_TIMED_OUT};
        const int64_t k = read_some(0, &stop, all + n, sizeof all - n);
        CHECK(k > 0 || k == -KOVA_TIMED_OUT);
        if (k > 0) n += (size_t)k;
    }
    for (int i = 0; i < 50; i++) {
        char line[8];
        snprintf(line, sizeof line, "%04d\n", i);
        CHECK(memcmp(all + 5 * i, line, 5) == 0);
    }
    // Raw mode after it has the keys from then on, and lines after that are whole.
    stop = within(400);
    tell("three;");
    CHECK(read_some(0, &stop, got, sizeof got) == -KOVA_TIMED_OUT);
    int32_t tty = 0, copy;
    void *mode;
    CHECK(kova_os_tty_raw(NULL, &tty, &copy, &mode, here) == 0);
    tell("raw;");
    CHECK(reads("k"));
    kova_os_tty_put_back(NULL, copy, mode, here);
    tell("four;");
    CHECK(reads("four\n"));
    // So has a child that starts after it, and it has the lines that were ended before.
    stop = within(400);
    tell("five;");
    CHECK(read_some(0, &stop, got, sizeof got) == -KOVA_TIMED_OUT);
    kova_console_give_back(here);
    CHECK(child_end(child_start_in((uintptr_t)plain_child, told)) == 0);
    CHECK(read_some(0, &(struct kova_stop){.until = kova_sys_monotonic() + MS, .due = KOVA_TIMED_OUT}, got, sizeof got) == -KOVA_TIMED_OUT);
    tell("six;");
    Sleep(400);
    kova_console_give_back(here);
    CHECK(child_end(child_start_in((uintptr_t)plain_child, told)) == 0);
    // Stops put nothing in what another program is reading.
    const HANDLE other = child_start_in((uintptr_t)plain_child, told);
    Sleep(400);
    for (int i = 0; i < 20; i++) {
        stop = within(10);
        CHECK(read_some(0, &stop, got, sizeof got) == -KOVA_TIMED_OUT);
    }
    tell("seven;");
    CHECK(child_end(other) == 0 && reads("ours\n"));
    // A stop leaves nothing in the console.
    DWORD left = 0;
    CHECK(GetNumberOfConsoleInputEvents(GetStdHandle(STD_INPUT_HANDLE), &left));
    INPUT_RECORD keys[64];
    if (left != 0) CHECK(PeekConsoleInputW(GetStdHandle(STD_INPUT_HANDLE), keys, 64, &left));
    for (DWORD i = 0; i < left; i++) CHECK(keys[i].EventType != KEY_EVENT || !keys[i].Event.KeyEvent.bKeyDown);
    console_child_end();
}

static void test_console_stops(void) {
    struct console *const c = console_open(stopped_child);
    TOLD(c, "one;");
    type(c, "ab\xc3\xa9");
    TOLD(c, "two;");
    type(c, " done\r");
    TOLD(c, "many;");
    for (int i = 0; i < 50; i++) {
        char line[8];
        snprintf(line, sizeof line, "%04d\r", i);
        for (char *p = line; *p != 0; p++) {
            type(c, (char[]){*p, 0});
            if (i % 3 == 0) Sleep(1);
        }
    }
    TOLD(c, "three;");
    type(c, "xy");
    TOLD(c, "raw;");
    type(c, "k");
    TOLD(c, "four;");
    type(c, "four\r");
    TOLD(c, "five;");
    type(c, "p\xc3\xa4");
    TOLD(c, "five;plain;");
    type(c, "q\r");
    TOLD(c, "plain;q\r\n;");
    TOLD(c, "six;");
    type(c, "whole\r");
    TOLD(c, "plain;whole\r\n;");
    TOLD(c, "seven;");
    type(c, "theirs\rours\r");
    TOLD(c, "theirs\r\n;");
    console_close(c, 0);
}

// ── Lines ───────────────────────────────────────────────────────────────────────────────────
static uint32_t ctrl_count;

static BOOL WINAPI ctrl_heard(DWORD which) {
    tell(which == CTRL_C_EVENT ? "ctrl-c;" : "another;");
    if (which == CTRL_C_EVENT) __atomic_add_fetch(&ctrl_count, 1, __ATOMIC_RELEASE);
    return TRUE;
}

// Before the secret read changes the mode, Windows takes Ctrl-C itself and leaves the preceding keys queued.
// The read restores that mode before it sends Ctrl-C to the handler, then changes it again for the next line.
static void *secret_ready(void *in) {
    for (uint32_t heard = 1; heard <= 2; Sleep(1)) {
        if (__atomic_load_n(&ctrl_count, __ATOMIC_ACQUIRE) < heard) continue;
        DWORD mode;
        if (!GetConsoleMode(in, &mode)) return NULL;
        if (mode & (ENABLE_PROCESSED_INPUT | ENABLE_LINE_INPUT | ENABLE_ECHO_INPUT)) continue;
        tell(heard == 1 ? "quiet;" : "retry;");
        heard++;
    }
    return NULL;
}

static void *waiting_reader(void *p) {
    *(bool *)p = reads("for the reader\n");
    return NULL;
}

static void lines_child(const char *told) {
    console_child(told);
    // One longer than the room of any call, by reads that are smaller.
    tell("long;");
    size_t n = 0, wrong = 0;
    char some[1000];
    for (bool over = false; !over;) {
        const struct kova_stop stop = within(9000);
        const int64_t k = read_some(0, &stop, some, sizeof some);
        CHECK(k > 0);
        if (k <= 0) break;
        for (int64_t i = 0; i < k; i++) {
            over = some[i] == '\n';
            wrong += !over && some[i] != 'x';
        }
        n += (size_t)k;
    }
    CHECK(n == 20001 && wrong == 0);
    // Ctrl-Z is the end where a line starts, for one read, and a character where none does. A Ctrl-D ends one without its `\n`.
    tell("ends;");
    CHECK(reads("") && reads("a\x1a\n") && reads("cut") && reads(""));
    // Ctrl-C drops the line for a program that goes on.
    // A server that starts programs apart from its own console has them ignore it, and their children too.
    CHECK(SetConsoleCtrlHandler(NULL, FALSE) && SetConsoleCtrlHandler(ctrl_heard, TRUE));
    tell("drop;");
    CHECK(reads("kept\n"));
    // A line of the terminal is asked for while a read of standard input waits: the terminal's is first.
    bool read_after = false;
    pthread_t id;
    CHECK(pthread_create(&id, NULL, waiting_reader, &read_after) == 0);
    Sleep(200);
    kova_string line = {0};
    int32_t tty = -1;
    CHECK(kova_os_tty_open(NULL, &tty, here) == 0);
    tell("both;");
    CHECK(tty_line(tty, false, &line) == 0 && same(line, "for the terminal"));
    CHECK(pthread_join(id, NULL) == 0 && read_after);
    // Ctrl-C in a secret is the program's to hear, and the secret is asked for again.
    CHECK(pthread_create(&id, NULL, secret_ready, kova_handle(tty)) == 0);
    CHECK(tty_line(tty, true, &line) == 0 && same(line, "again"));
    CHECK(pthread_join(id, NULL) == 0);
    kova_drop_string(&line);
    console_child_end();
}

static void test_console_lines(void) {
    struct console *const c = console_open(lines_child);
    TOLD(c, "long;");
    static char line[20002];
    memset(line, 'x', 20000);
    line[20000] = '\r';
    type(c, line);
    TOLD(c, "ends;");
    type(c, "\x1a\r");
    type(c, "a\x1a\r");
    type(c, "cut\x04");
    type(c, "\x04");
    TOLD(c, "drop;");
    type(c, "dropped");
    SHOWN(c, "dropped"); // Ctrl-C drops what a read has taken, not what waits for one
    type(c, "\x03");
    TOLD(c, "ctrl-c;");
    type(c, "kept\r");
    TOLD(c, "both;");
    Sleep(500); // until it asks
    type(c, "for the terminal\r");
    type(c, "for the reader\r");
    TOLD(c, "quiet;");
    type(c, "wrong\x03");
    TOLD(c, "quiet;ctrl-c;retry;");
    type(c, "again\r");
    console_close(c, 0);
}

// ── What a console shows ────────────────────────────────────────────────────────────────────
static void raw_panic_child(const char *told) {
    console_child(told);
    int32_t tty = 0, copy;
    void *mode;
    CHECK(kova_os_tty_raw(NULL, &tty, &copy, &mode, here) == 0);
    kova_panic("while raw", here);
}

static void shows_child(const char *told) {
    console_child(told);
    const UINT page = GetConsoleOutputCP();
    // A character by a print of each byte, on two streams at once.
    const char *const face = "<\xf0\x9f\x98\x80>\n";
    for (size_t i = 0; i < 7; i++)
        for (int e = 0; e < 2; e++) CHECK(kova_os_print_write(NULL, e != 0, (const uint8_t *)face + i, 1, here) == 0);
    CHECK(kova_os_print_write(NULL, false, (const uint8_t *)"\x1b[31mred\x1b[m \xff| \xc3(\n", 18, here) == 0);
    Sleep(500); // a console shows what is there from time to time, and not what has gone by
    static char big[200000];
    for (size_t i = 0; i < sizeof big; i++) big[i] = "\xe2\x82\xac"[i % 3];
    CHECK(kova_os_print_write(NULL, false, (const uint8_t *)big, sizeof big - 2, here) == 0);
    CHECK(kova_os_print_write(NULL, false, (const uint8_t *)"\n", 1, here) == 0);
    CHECK(GetConsoleOutputCP() == page);
    // A panic puts the console back.
    const struct modes was = modes_now();
    CHECK(child_end(child_start_in((uintptr_t)raw_panic_child, told)) == (DWORD)STATUS_STACK_BUFFER_OVERRUN);
    CHECK(modes_are(was));
    console_child_end();
}

static void test_console_shows(void) {
    struct console *const c = console_open(shows_child);
    SHOWN(c, "\xf0\x9f\x98\x80");
    SHOWN(c, "\x1b[31m");
    SHOWN(c, "red ");
    SHOWN(c, "\xef\xbf\xbd| \xef\xbf\xbd(");
    SHOWN(c, "panic: while raw");
    console_close(c, 0);
}

// A program with no console has no terminal.
static void no_console_child(const char *unused) {
    (void)unused;
    CHECK(FreeConsole() || GetLastError() != 0);
    int32_t tty = -1;
    uint16_t columns, rows;
    CHECK(kova_os_tty_open(NULL, &tty, here) == 5);
    CHECK(kova_os_tty_size(NULL, 1, &columns, &rows, here) == 4);
    ExitProcess(failures != 0);
}

static void test_no_console(void) {
    char got[4096];
    CHECK(ends(no_console_child, "", got, sizeof got, 0));
}

#define STREAM_TESTS TEST(turns_asked), TEST(stdin_pipe), TEST(stdin_file), TEST(stdin_none), TEST(stdout_stops), TEST(print_both), TEST(console_stops), TEST(console_lines), TEST(console_shows), TEST(no_console),
