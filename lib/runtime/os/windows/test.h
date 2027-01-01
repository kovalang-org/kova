// Windows' part of the runtime's conformance suite (`KOVA_TEST_SYSTEM` in `os/conformance_test.c`): what that asks of
// a system, and tests of what only Windows does, those of files in `test_files.h`. A handle is an `int` here, as a descriptor is there.
#include <psapi.h>

static HANDLE as_handle(int h) {
    return (HANDLE)(intptr_t)h;
}

static void pause_ms(unsigned ms) {
    Sleep(ms);
}

// ── Processes ───────────────────────────────────────────────────────────────────────────────
// This program again, told what to run: `child` and the place in the program of a function, with its argument, or
// `test` and a test's number.
static HANDLE child_in; // its standard input; NULL: none
static HANDLE child_start(const char *role, uintptr_t which, const char *arg, HANDLE out, HANDLE err) {
    char command[2 * MAX_PATH + 1024];
    wchar_t wide[2 * MAX_PATH + 1024];
    char self[MAX_PATH];
    CHECK(GetModuleFileNameA(NULL, self, sizeof self) < sizeof self);
    snprintf(command, sizeof command, "\"%s\" %s %llu \"%s\"", self, role, (unsigned long long)which, arg);
    CHECK(MultiByteToWideChar(CP_UTF8, 0, command, -1, wide, sizeof wide / sizeof *wide) != 0);
    STARTUPINFOW start = {.cb = sizeof start, .dwFlags = STARTF_USESTDHANDLES, .hStdInput = child_in, .hStdOutput = out, .hStdError = err};
    PROCESS_INFORMATION made;
    fflush(stdout);
    fflush(stderr);
    const bool ok = CreateProcessW(NULL, wide, NULL, NULL, TRUE, 0, NULL, NULL, &start, &made);
    CHECK(ok);
    if (!ok) return NULL;
    CloseHandle(made.hThread);
    return made.hProcess;
}

static DWORD child_end(HANDLE process) {
    DWORD code = 1;
    CHECK(WaitForSingleObject(process, INFINITE) == WAIT_OBJECT_0 && GetExitCodeProcess(process, &code));
    CloseHandle(process);
    return code;
}

static void inherited(HANDLE h) {
    CHECK(SetHandleInformation(h, HANDLE_FLAG_INHERIT, HANDLE_FLAG_INHERIT));
}

static DWORD in_child_code(child_main *run, const char *arg, char *got, size_t size) {
    HANDLE from, to;
    CHECK(CreatePipe(&from, &to, NULL, 0));
    inherited(to);
    const uintptr_t which = (uintptr_t)run - (uintptr_t)GetModuleHandleW(NULL);
    const HANDLE process = child_start("child", which, arg, GetStdHandle(STD_OUTPUT_HANDLE), to);
    CloseHandle(to);
    DWORD read;
    size_t n = 0;
    while (n < size - 1 && ReadFile(from, got + n, (DWORD)(size - 1 - n), &read, NULL)) n += read;
    got[n] = 0;
    CloseHandle(from);
    return process == NULL ? 1 : child_end(process);
}

static int in_child(child_main *run, const char *arg, char *got, size_t size) {
    const DWORD code = in_child_code(run, arg, got, size);
    if (code >= CHILD_ABORTED && code != (DWORD)STATUS_STACK_BUFFER_OVERRUN) fprintf(stderr, "  exit code %#lx\n", code);
    return code == (DWORD)STATUS_STACK_BUFFER_OVERRUN ? CHILD_ABORTED : code < CHILD_ABORTED ? (int)code : CHILD_OTHER;
}

// Whether that is `code`, and says what it is where not.
static bool ends(child_main *run, const char *arg, char *got, size_t size, DWORD code) {
    const DWORD ended = in_child_code(run, arg, got, size);
    if (ended != code) fprintf(stderr, "  exit code %#lx, and wrote: %s\n", ended, got);
    return ended == code;
}

static bool in_process(size_t i, void (*run)(size_t i)) {
    (void)run; // `system_main` runs it there
    const DWORD code = child_end(child_start("test", i, "", GetStdHandle(STD_OUTPUT_HANDLE), GetStdHandle(STD_ERROR_HANDLE)));
    if (code != 0) fprintf(stderr, "exit code %#lx\n", code);
    return code == 0;
}

static DWORD WINAPI child_over(void *ms) {
    Sleep((DWORD)(uintptr_t)ms);
    TerminateProcess(GetCurrentProcess(), 98);
    return 0;
}

static void parked(size_t n);
#ifdef KOVA_TEST_PROCESSES
static int process_child(int argc, char **argv);
#endif
static void run_test(size_t i);

static bool system_main(int argc, char **argv, int *status) {
    if (argc == 3 && strcmp(argv[1], "parked") == 0) {
        parked(strtoull(argv[2], NULL, 10));
        *status = failures != 0;
        return true;
    }
#ifdef KOVA_TEST_PROCESSES
    if (argc >= 3 && strcmp(argv[1], "process") == 0) {
        *status = process_child(argc, argv);
        return true;
    }
#endif
    if (argc != 4) return false;
    const uintptr_t which = (uintptr_t)strtoull(argv[2], NULL, 10);
    const bool child = strcmp(argv[1], "child") == 0;
    CloseHandle(CreateThread(NULL, 0, child_over, (void *)(uintptr_t)(child ? 10000 : 100000), 0, NULL));
    if (child) {
        (void)kova_sys_start(true);
        ((child_main *)((uintptr_t)GetModuleHandleW(NULL) + which))(argv[3]);
        *status = 99;
    } else {
        run_test(which);
        *status = failures != 0;
    }
    return true;
}

// ── What the suite asks ─────────────────────────────────────────────────────────────────────
#define WAKEUP_GONE "panic: a handle that the runtime waits on is gone"

static int descriptors(void) {
    DWORD n = 0;
    CHECK(GetProcessHandleCount(GetCurrentProcess(), &n));
    return (int)n;
}

static bool descriptor_open(int h) {
    DWORD flags;
    return GetHandleInformation(as_handle(h), &flags);
}

static void descriptor_close(int h) {
    CloseHandle(as_handle(h));
}

static bool wakeup_empty(int h) {
    return WaitForSingleObject(as_handle(h), 0) == WAIT_TIMEOUT;
}

static bool wakeup_kept(int h) {
    DWORD flags;
    return GetHandleInformation(as_handle(h), &flags) && !(flags & HANDLE_FLAG_INHERIT);
}

static bool cloexec(int h) {
    return wakeup_kept(h);
}

// A mode shows only whether a file may be written, and no umask is there.
static uint32_t file_mode(void) {
    return 0666;
}

// Not even an administrator writes a read-only file.
static bool superuser(void) {
    return false;
}

#define LINKS_TOO_MANY 4
static int link_to(const char *target, const char *path) {
    return kova_native_os_symlink(REF(text(target)), REF(text(path)), here);
}

// Only a user with the right to may make a link, or anyone where the machine is set up for developers.
static bool links_made(kova_string path) {
    const uint8_t failure = kova_native_os_symlink(REF(text("file")), &path, here);
    CHECK(failure == 0 || failure == 6);
    CHECK(kova_native_os_remove(&path, here) == 0);
    return failure == 0;
}

struct source {
    HANDLE event;
};

static struct kova_sys_ready source_open(struct source *s) {
    s->event = CreateEventW(NULL, TRUE, FALSE, NULL);
    CHECK(s->event != NULL);
    return (struct kova_sys_ready){s->event};
}

static void source_set(struct source *s, bool ready) {
    CHECK(ready ? SetEvent(s->event) : ResetEvent(s->event));
}

static bool source_ready(struct source *s) {
    return WaitForSingleObject(s->event, 0) == WAIT_OBJECT_0;
}

static void source_close(struct source *s) {
    CloseHandle(s->event);
}

static size_t system_cpus(void) {
    return GetActiveProcessorCount(ALL_PROCESSOR_GROUPS);
}

// The room is the lowest part of the thread's stack, which none of it can be read of yet: so an address at the top.
static void *fault_room(void) {
    ULONG room = 0;
    CHECK(SetThreadStackGuarantee(&room) && room >= kova_handler_room());
    const struct kova_stack s = kova_sys_stack();
    return (void *)(s.lo + s.size - 8);
}

// The runtime's own: the C library keeps the handle it began with, so a check that fails still reports.
static int stderr_to(int h) {
    const int saved = (int)(intptr_t)GetStdHandle(STD_ERROR_HANDLE);
    SetStdHandle(STD_ERROR_HANDLE, h == -1 ? NULL : as_handle(h));
    return saved;
}

static void stderr_back(int saved) {
    SetStdHandle(STD_ERROR_HANDLE, as_handle(saved));
}

static void pipe_new(int ends[2]) {
    HANDLE from, to;
    CHECK(CreatePipe(&from, &to, NULL, 0));
    ends[0] = (int)(intptr_t)from;
    ends[1] = (int)(intptr_t)to;
}

static size_t pipe_read(int from, void *buf, size_t size) {
    DWORD n;
    return ReadFile(as_handle(from), buf, (DWORD)size, &n, NULL) ? n : 0;
}

static void pipe_close(int h) {
    CloseHandle(as_handle(h));
}

static bool file_holds(const char *path, char *buf, size_t size) {
    const HANDLE file = CreateFileA(path, GENERIC_READ, FILE_SHARE_READ, NULL, OPEN_EXISTING, 0, NULL);
    if (file == INVALID_HANDLE_VALUE) return false;
    buf[pipe_read((int)(intptr_t)file, buf, size - 1)] = 0;
    CloseHandle(file);
    return true;
}

static void folder_new(char *path, size_t size) {
    char under[MAX_PATH];
    CHECK(GetTempPathA(sizeof under, under) != 0);
    snprintf(path, size, "%skova-conformance-%lu", under, GetCurrentProcessId());
    CHECK(CreateDirectoryA(path, NULL));
}

static void folder_drop(const char *path) {
    CHECK(RemoveDirectoryA(path));
}

static const struct {
    kova_sys_error error;
    uint8_t code;
} system_failures[] = {
    {ERROR_DISK_FULL, 1}, {ERROR_HANDLE_DISK_FULL, 1}, {ERROR_INVALID_HANDLE, 2}, {ERROR_IO_DEVICE, 3}, {ERROR_CRC, 3},
    {ERROR_INVALID_PARAMETER, 4}, {ERROR_FILE_NOT_FOUND, 5}, {ERROR_PATH_NOT_FOUND, 5}, {ERROR_ACCESS_DENIED, 6},
    {ERROR_SHARING_VIOLATION, 6}, {ERROR_FILE_EXISTS, 7}, {ERROR_ALREADY_EXISTS, 7}, {ERROR_DIRECTORY_NOT_SUPPORTED, 8},
    {ERROR_DIRECTORY, 9}, {ERROR_DIR_NOT_EMPTY, 16},
};

// ── Faults ──────────────────────────────────────────────────────────────────────────────────
// Each in a child: one that the runtime passes on, which goes to who handles it, and those that are its own.
static volatile uintptr_t fault_wanted, fault_seen;
static size_t descend(uintptr_t lo);

static void fault_elsewhere(const struct kova_sys_fault *fault) {
    const struct kova_stack s = kova_sys_stack();
    if (fault->address != fault_wanted || fault->ip == 0 || fault->os == NULL || fault->sp - s.lo >= s.size) ExitProcess(2);
    fault_seen = fault->address;
    SetLastError(1); // which the program is not to see
}

// An address that can't be written.
static volatile char *fault_page(void) {
    volatile char *p = kova_sys_map(kova_sys_page(), 1);
    if (p == NULL || !kova_sys_deny((void *)p, kova_sys_page())) ExitProcess(7);
    fault_wanted = (uintptr_t)p + 123;
    return p;
}

static LONG CALLBACK fault_mended(EXCEPTION_POINTERS *caught) {
    if (caught->ExceptionRecord->ExceptionInformation[1] != fault_wanted) return EXCEPTION_CONTINUE_SEARCH;
    if (fault_seen != fault_wanted || GetLastError() != ERROR_NOT_READY) ExitProcess(3);
    if (VirtualAlloc((void *)fault_wanted, 1, MEM_COMMIT, PAGE_READWRITE) == NULL) ExitProcess(5);
    SetLastError(ERROR_NOT_READY);
    return EXCEPTION_CONTINUE_EXECUTION;
}

// A vectored handler of a library's, which mends the fault.
static void fault_mended_main(const char *unused) {
    (void)unused;
    kova_sys_faults_start(fault_elsewhere);
    AddVectoredExceptionHandler(0, fault_mended);
    volatile char *p = fault_page();
    SetLastError(ERROR_NOT_READY);
    p[123] = 1;
    ExitProcess(GetLastError() == ERROR_NOT_READY && p[123] == 1 ? 0 : 8);
}

// Clang takes only what a call raises for a `__try`'s.
__attribute__((noinline)) static void fault_write(volatile char *p) {
    p[123] = 1;
}

// A `__try` of a library's, on the runtime's real handler.
static void fault_tried_main(const char *unused) {
    (void)unused;
    volatile char *p = fault_page();
    __try {
        fault_write(p);
    } __except (GetExceptionCode() == (DWORD)EXCEPTION_ACCESS_VIOLATION) {
        // One of the library's own making, which has no address.
        __try {
            RaiseException((DWORD)EXCEPTION_ACCESS_VIOLATION, 0, 0, NULL);
        } __except (GetExceptionCode() == (DWORD)EXCEPTION_ACCESS_VIOLATION) {
            ExitProcess(0);
        }
    }
    ExitProcess(8);
}

// Nobody's: it ends the process as it does without the runtime.
static void fault_alone_main(const char *unused) {
    (void)unused;
    fault_page()[123] = 1;
}

// A fault on a thread without its thread-locals, as one has while Windows starts it, gets past the runtime's handler.
static void **locals, *locals_kept;

static LONG CALLBACK fault_early(EXCEPTION_POINTERS *caught) {
    const bool own = *locals == NULL && caught->ExceptionRecord->ExceptionInformation[1] == fault_wanted;
    *locals = locals_kept;
    ExitProcess(own ? 0 : 2);
}

static void fault_early_main(const char *unused) {
    (void)unused;
    AddVectoredExceptionHandler(0, fault_early);
    volatile char *p = fault_page();
    locals = (void **)NtCurrentTeb() + 11;
    locals_kept = *locals;
    *locals = NULL;
    p[123] = 1;
}

// The handler of an overflow has room: half of what is set aside, used here.
static void fault_overflow(const struct kova_sys_fault *fault) {
    volatile char used[KOVA_WINDOWS_HANDLER_ROOM / 2];
    for (size_t i = 0; i < sizeof used; i += 1024) used[i] = 1;
    ULONG_PTR lo, hi;
    GetCurrentThreadStackLimits(&lo, &hi);
    ExitProcess(fault->address - lo < hi - lo && used[0] == 1 ? 0 : 2);
}

static void *overflow_main(void *unused) {
    (void)unused;
    kova_stack_start();
    ExitProcess((UINT)descend(0) | 4);
}

// `m`, on the main thread; `r`, on one of the runtime's; `c`, on one of C's. Then `h` for the handler above.
static void overflow_child(const char *where) {
    if (where[1] == 'h') kova_sys_faults_start(fault_overflow);
    if (where[0] == 'm') overflow_main(NULL);
    struct kova_sys_thread id;
    pthread_t c;
    if (where[0] == 'r' && kova_sys_thread_start(&id, KOVA_STACK_SIZE, overflow_main, NULL) == 0) kova_sys_thread_join(&id);
    else if (pthread_create(&c, NULL, overflow_main, NULL) == 0) pthread_join(c, NULL);
}

// The lowest address that `kova_sys_stack` gives can be written, and the page below it is the overflow's.
static void fault_low(const struct kova_sys_fault *fault) {
    ExitProcess(kova_sys_stack().lo - fault->address <= kova_sys_page() ? 0 : 2);
}

static void *low_end_main(void *unused) {
    (void)unused;
    kova_stack_start();
    const uintptr_t lo = kova_sys_stack().lo;
    for (uintptr_t at = (uintptr_t)__builtin_frame_address(0) & ~(kova_sys_page() - 1); at >= lo; at -= kova_sys_page())
        *(volatile char *)at = 1;
    kova_sys_faults_start(fault_low);
    *(volatile char *)(lo - 1) = 1;
    ExitProcess(3);
}

static void low_end_child(const char *where) {
    if (where[0] == 'm') low_end_main(NULL);
    struct kova_sys_thread id;
    if (kova_sys_thread_start(&id, KOVA_STACK_SIZE, low_end_main, NULL) == 0) kova_sys_thread_join(&id);
}

static void test_faults(void) {
    char got[4096];
    CHECK(ends(fault_mended_main, "", got, sizeof got, 0));
    CHECK(ends(fault_tried_main, "", got, sizeof got, 0));
    CHECK(ends(fault_alone_main, "", got, sizeof got, (DWORD)STATUS_ACCESS_VIOLATION) && got[0] == 0);
    CHECK(ends(fault_early_main, "", got, sizeof got, 0));
    CHECK(ends(low_end_child, "m", got, sizeof got, 0));
    CHECK(ends(low_end_child, "r", got, sizeof got, 0));
    static const char *const wheres[] = {"mh", "rh", "ch"}, *const panics[] = {"m", "r", "c"};
    for (size_t i = 0; i < 3; i++) {
        CHECK(ends(overflow_child, wheres[i], got, sizeof got, 0));
        CHECK(in_child(overflow_child, panics[i], got, sizeof got) == CHILD_ABORTED);
        const bool said = strncmp(got, "panic: stack overflow", 21) == 0;
        CHECK(said);
        if (!said) fprintf(stderr, "  %s: %s\n", panics[i], got);
    }
}

#ifdef KOVA_SYS_UNWINDS
// ── The walk of a fault's stack ─────────────────────────────────────────────────────────────
static uint8_t *fault_from;
static bool fault_whole;

#if defined(__aarch64__)
// A leaf with no unwind row, interrupted by a read of the protected page.
__attribute__((noinline)) static void fault_read(void) {
    (void)*(volatile uint8_t *)fault_from;
}
#else
void kova__crypto_EverCrypt_AEAD_encrypt_expand_aes128_gcm_no_check(
    uint8_t *key, uint8_t *iv, uint32_t iv_n, uint8_t *more, uint32_t more_n, uint8_t *plain, uint32_t n, uint8_t *cipher, uint8_t *tag);

static void fault_read(void) {
    static uint8_t key[16], iv[12], to[4096], tag[16];
    kova__crypto_EverCrypt_AEAD_encrypt_expand_aes128_gcm_no_check(key, iv, sizeof iv, NULL, 0, fault_from, 4096, to, tag);
}
#endif

static size_t walk_length(const struct kova_sys_fault *fault) {
    struct kova_sys_walk w;
    uintptr_t frame;
    size_t n = 0;
    kova_sys_walk_start(&w, fault);
    while (n < 10000 && kova_sys_walk_next(&w, &frame) != 0) n++;
    return n;
}

// As Windows' own walk goes: the same addresses, from this function's caller on.
static void check_walk(void) {
    void *theirs[64];
#if defined(__aarch64__)
    // RtlCaptureStackBackTrace follows the frame chain here, missing C callers.
    CONTEXT c;
    RtlCaptureContext(&c);
    size_t n = 0;
    while (n < 64) {
        ULONG_PTR image, frame;
        void *data;
        RUNTIME_FUNCTION *row = RtlLookupFunctionEntry(c.Pc, &image, NULL);
        if (row == NULL) break;
        RtlVirtualUnwind(UNW_FLAG_NHANDLER, image, c.Pc, row, &c, &data, &frame, NULL);
        if (!c.Pc) break;
        theirs[n++] = (void *)c.Pc;
    }
#else
    const size_t n = RtlCaptureStackBackTrace(1, 64, theirs, NULL);
#endif
    struct kova_sys_walk w;
    uintptr_t frame;
    size_t same = 0;
    kova_sys_walk_start(&w, NULL);
    while (same < n && kova_sys_walk_next(&w, &frame) == (uintptr_t)theirs[same]) same++;
    CHECK(n >= 3 && same == n && kova_sys_walk_next(&w, &frame) == 0);
}

// From a large frame that its frame register alone tells the size of.
__attribute__((noinline)) static void check_walk_framed(size_t n) {
    volatile char fixed[20000], *made = __builtin_alloca(n);
    fixed[n] = made[n - 1] = 1;
    check_walk();
    CHECK(fixed[n] == 1 && made[n - 1] == 1);
}

static int CALLBACK check_walk_compared(const void *a, const void *b) {
    static bool checked;
    if (!checked) check_walk();
    checked = true;
    return memcmp(a, b, 1);
}

// Compare with RtlVirtualUnwind over a stack of random numbers, at each
// instruction in this program on arm64, at each prologue step and in the
// body in both this program and system DLLs on x64.
static void check_rows(HMODULE module) {
    static uint64_t stack[1 << 17];
    uint64_t random = 0x8afc34e562d19b07;
    for (size_t i = 0; i < sizeof stack / sizeof *stack; i++) {
        random ^= random << 13;
        random ^= random >> 7;
        random ^= random << 17;
        stack[i] = random;
    }
    const uint64_t image = (uintptr_t)module, sp = (uintptr_t)&stack[512], hi = (uintptr_t)stack + sizeof stack;
    const IMAGE_NT_HEADERS *head = (const void *)(image + (uint64_t)((const IMAGE_DOS_HEADER *)module)->e_lfanew);
    const IMAGE_DATA_DIRECTORY table = head->OptionalHeader.DataDirectory[IMAGE_DIRECTORY_ENTRY_EXCEPTION];
    RUNTIME_FUNCTION *const rows = (void *)(image + table.VirtualAddress);
    size_t same = 0, unlike = 0;
    for (size_t k = 0; k < table.Size / sizeof *rows; k++) {
#if defined(__aarch64__)
        const uint32_t d = rows[k].UnwindData;
        const unsigned length = d & 3 ? d >> 2 & 2047 : *(const uint32_t *)(image + d) & 0x3ffff;
        // Include every epilogue, from the first restore to the return.
        for (unsigned i = 0; i < length; i++) {
            const uintptr_t at = image + rows[k].BeginAddress + 4 * i;
            CONTEXT c = {.ContextFlags = CONTEXT_FULL, .Pc = at, .Sp = sp, .Fp = sp + 1024, .Lr = sp + 2048};
            struct kova_sys_walk w = {.pc = at, .sp = sp, .fp = c.Fp, .lr = c.Lr, .hi = hi, .leaf = true};
            const bool ok = kova_walk_unwind(&w, image, &rows[k]);
            void *data;
            ULONG_PTR frame;
            RtlVirtualUnwind(UNW_FLAG_NHANDLER, image, at, &rows[k], &c, &data, &frame, NULL);
            const bool as_theirs = ok && w.pc == c.Pc && w.sp == c.Sp && w.fp == c.Fp;
#else
        if (rows[k].UnwindData & 1) continue;
        const struct kova_unwind_info *u = (const void *)(image + rows[k].UnwindData);
        for (size_t i = 0; i <= u->codes; i += i < u->codes ? kova_unwind_size(u, i) : 1) {
            if (i < u->codes && (u->code[i].op_info & 15) == KOVA_UNWIND_EPILOGUE) continue;
            const uint64_t at = image + rows[k].BeginAddress + (i < u->codes ? u->code[i].at : u->prologue);
            if (*(const uint8_t *)at == 0xc3) continue; // a `ret` alone, whose frame is gone
            CONTEXT c = {.ContextFlags = CONTEXT_FULL, .Rip = at, .Rsp = sp, .Rbx = sp + 1024, .Rbp = sp + 1040, .Rsi = sp + 1056, .Rdi = sp + 1072,
                         .R12 = sp + 1088, .R13 = sp + 1104, .R14 = sp + 1120, .R15 = sp + 1136};
            struct kova_sys_walk w = {.pc = at, .sp = sp, .rbx = c.Rbx, .fp = c.Rbp, .rsi = c.Rsi, .rdi = c.Rdi,
                                      .r12 = c.R12, .r13 = c.R13, .r14 = c.R14, .r15 = c.R15, .hi = hi};
            const bool ok = kova_walk_unwind(&w, image, &rows[k]);
            void *data;
            DWORD64 frame;
            RtlVirtualUnwind(UNW_FLAG_NHANDLER, image, at, &rows[k], &c, &data, &frame, NULL);
            // One that leaves the stack, by an interrupted thread's stack pointer read from it, ends the walk.
            const bool as_theirs = c.Rsp <= sp || c.Rsp > hi ? !ok
                                                             : ok && w.pc == c.Rip && w.sp == c.Rsp && w.rbx == c.Rbx && w.fp == c.Rbp && w.rsi == c.Rsi &&
                                                                   w.rdi == c.Rdi && w.r12 == c.R12 && w.r13 == c.R13 && w.r14 == c.R14 && w.r15 == c.R15;
#endif
            if (as_theirs) same++;
            else if (unlike++ < 5) fprintf(stderr, "  %#lx, %llu bytes in\n", rows[k].BeginAddress, at - image - rows[k].BeginAddress);
        }
    }
    CHECK(same > 100 && unlike == 0);
}

static void test_unwind_rows(void) {
#if defined(__aarch64__)
    const uint8_t *end;
    const uint32_t truncated[] = {0x08000002, 0xe0e3e3e3}; // alloc_l without its size
    const uint32_t bad_index[] = {0x09200002, 0xe3e3e3e4}; // single epilogue, index 4 in four bytes
    CHECK(kova_arm_codes(bad_index, 1, &end) == NULL);
    CHECK(kova_arm_codes(NULL, 0, &end) == NULL);
    RUNTIME_FUNCTION malformed = {.BeginAddress = 0, .UnwindData = 0};
    struct kova_sys_walk w = {.pc = (uintptr_t)truncated, .lr = 8, .leaf = true};
    CHECK(!kova_walk_unwind(&w, w.pc, &malformed));
    // sub sp; stp x19, lr; body; ldp x19, lr; add sp; ret. Between
    // allocation and the store (or after the load), lr is still live.
    const RUNTIME_FUNCTION pair = {.UnwindData = 0x00a10019};
    uint64_t saved[2] = {0, 16};
    const uintptr_t sp = (uintptr_t)saved;
    for (unsigned i = 1; i <= 4; i++) {
        w = (struct kova_sys_walk){.pc = 4 * i, .sp = sp, .hi = sp + 16, .lr = 8, .leaf = true};
        CHECK(kova_walk_unwind(&w, 0, &pair) && w.sp == sp + 16 && w.pc == (i == 1 || i == 4 ? 8 : 16));
    }
    static const wchar_t *const names[] = {NULL};
#else
    static const wchar_t *const names[] = {NULL, L"ntdll.dll", L"kernelbase.dll", L"ucrtbase.dll"};
#endif
    for (size_t i = 0; i < sizeof names / sizeof *names; i++) check_rows(GetModuleHandleW(names[i]));
}

// Through the assembly, which moves the stack and has no unwind table, the walk ends early; it neither faults nor
// goes on for good. The same with registers that a wild write has spoiled, from a function that has a table.
static void fault_walked(const struct kova_sys_fault *fault) {
    if (fault->address - fault_wanted >= kova_sys_page()) return;
    const size_t n = walk_length(fault);
    CONTEXT at = *(const CONTEXT *)fault->os;
    struct kova_sys_fault spoiled = *fault;
    spoiled.os = &at;
#if defined(__aarch64__)
    const DWORD64 real[] = {at.Sp, at.Fp, at.Lr, at.Pc};
    DWORD64 *const set[] = {&at.Sp, &at.Fp, &at.Lr, &at.Pc};
#else
    const DWORD64 real[] = {at.Rsp, at.Rbp, at.Rbx, at.Rsi, at.Rdi, at.R12, at.R14, at.Rip};
    DWORD64 *const set[] = {&at.Rsp, &at.Rbp, &at.Rbx, &at.Rsi, &at.Rdi, &at.R12, &at.R14, &at.Rip};
#endif
    uint64_t random = 0x8afc34e562d19b07;
    for (int round = 0; round < 20000; round++) {
        for (size_t i = 0; i < sizeof set / sizeof *set; i++) {
            random ^= random << 13;
            random ^= random >> 7;
            random ^= random << 17;
            const uint64_t with[] = {real[i], real[i], real[i] + random % 65536 - 32768, random, real[0] + random % 65536 * 8, 0};
            *set[i] = with[(random >> 40) % (sizeof with / sizeof *with)];
        }
        if (walk_length(&spoiled) >= 10000) ExitProcess(3);
    }
    // The suite's own functions, up to where Windows starts a thread; none where the assembly has moved the stack.
    ExitProcess(n >= 10000 || (n < 3 && fault_whole) ? 100 + (UINT)n : 0);
}

static void walk_main(const char *where) {
    if (where[0] == 'r') {
        // The real handler, of a block freed on the checking heap.
        CHECK(kova_heap_check_start());
        fault_from = kova_alloc(4096, here);
        free(fault_from);
        fault_read();
        return;
    }
    kova_sys_faults_start(fault_walked);
    volatile char *p = fault_page();
    fault_wanted = (uintptr_t)p;
    fault_from = (uint8_t *)p;
    fault_whole = where[0] != 'a';
    if (!fault_whole) fault_read();
    else p[0] = 1;
}

static void test_fault_walks(void) {
    char got[4096], sorted[64] = "called by a function of the C library's";
    check_walk();
    check_walk_framed(strlen(sorted) * 200);
    qsort(sorted, sizeof sorted, 1, check_walk_compared);
    CHECK(ends(walk_main, "c", got, sizeof got, 0));
    CHECK(ends(walk_main, "a", got, sizeof got, 0));
    CHECK(in_child(walk_main, "r", got, sizeof got) == CHILD_ABORTED);
    CHECK(strncmp(got, "panic: read or write of freed memory", 36) == 0);
}
#define WALK_TESTS TEST(fault_walks), TEST(unwind_rows),
#else
#define WALK_TESTS
#endif

// ── Writes nobody takes ─────────────────────────────────────────────────────────────────────
static void lost_main(const char *unused) {
    (void)unused;
    kova_panic("nobody hears it", "there");
}

// A panic whose standard error is a full pipe that nobody reads gets one second, not two.
static void test_panic_unread(void) {
    HANDLE from, to;
    CHECK(CreatePipe(&from, &to, NULL, 4096));
    DWORD mode = PIPE_NOWAIT, wrote = 1;
    CHECK(SetNamedPipeHandleState(to, &mode, NULL, NULL));
    while (WriteFile(to, "~", 1, &wrote, NULL) && wrote != 0) {
    }
    mode = PIPE_WAIT;
    CHECK(SetNamedPipeHandleState(to, &mode, NULL, NULL));
    inherited(to);
    const uint64_t start = kova_sys_monotonic();
    const uintptr_t which = (uintptr_t)lost_main - (uintptr_t)GetModuleHandleW(NULL);
    CHECK(child_end(child_start("child", which, "", GetStdHandle(STD_OUTPUT_HANDLE), to)) == (DWORD)STATUS_STACK_BUFFER_OVERRUN);
    const uint64_t took = kova_sys_monotonic() - start;
    CHECK(took >= 900 * MS && took < 1900 * MS);
    CloseHandle(from);
    CloseHandle(to);
}

static void print_main(const char *unused) {
    (void)unused;
    for (int i = 0; i < 100; i++) (void)kova_os_print_write(NULL, false, (const uint8_t *)"a line\n", 7, here);
}

// A program that prints to a pipe whose reader has gone ends, with nothing said.
static void test_print_unread(void) {
    HANDLE from, to, err_from, err_to;
    CHECK(CreatePipe(&from, &to, NULL, 0));
    CHECK(CreatePipe(&err_from, &err_to, NULL, 0));
    inherited(to);
    inherited(err_to);
    CloseHandle(from);
    const uintptr_t which = (uintptr_t)print_main - (uintptr_t)GetModuleHandleW(NULL);
    CHECK(child_end(child_start("child", which, "", to, err_to)) == KOVA_EXIT_PIPE_BROKEN);
    CloseHandle(to);
    CloseHandle(err_to);
    char byte;
    CHECK(pipe_read((int)(intptr_t)err_from, &byte, 1) == 0);
    CloseHandle(err_from);
}

// ── Threads the system refuses ──────────────────────────────────────────────────────────────
static void refused_job(void *unused) {
    (void)unused;
    Sleep(INFINITE);
}

__attribute__((noinline)) static void stack_touched(size_t n) {
    volatile char *const below = __builtin_alloca(n);
    for (size_t i = n; i != 0; i -= 4096) below[i - 4096] = 0;
}

// Leaves the process no memory but what a panic takes, of the stack and of the heap.
static void memory_gone(void) {
    stack_touched(256 << 10);
    free(kova_alloc(sizeof(struct kova_thread), here));
    PROCESS_MEMORY_COUNTERS now;
    JOBOBJECT_EXTENDED_LIMIT_INFORMATION limits = {.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_PROCESS_MEMORY};
    const HANDLE job = CreateJobObjectW(NULL, NULL);
    if (!GetProcessMemoryInfo(GetCurrentProcess(), &now, sizeof now)) ExitProcess(2);
    limits.ProcessMemoryLimit = now.PagefileUsage + ((size_t)1 << 20);
    if (!SetInformationJobObject(job, JobObjectExtendedLimitInformation, &limits, sizeof limits) ||
        !AssignProcessToJobObject(job, GetCurrentProcess())) ExitProcess(2);
    while (VirtualAlloc(NULL, 4096, MEM_RESERVE | MEM_COMMIT, PAGE_READWRITE) != NULL) {}
}

// Windows limits the memory of a process where another system limits its threads. None is left
// before the first thread, which is refused so: one that starts and then finds none for its stack ends the process.
static void refused_main(const char *unused) {
    (void)unused;
    memory_gone();
    for (int i = 0; i < 100; i++) kova_thread_go(refused_job, NULL, here);
}

// A stack with room that the system has no memory for: no overflow, though Windows says so.
static void ungrown_main(const char *unused) {
    (void)unused;
    memory_gone();
    stack_touched(1 << 20);
}

static void test_stack_ungrown(void) {
    char got[4096];
    const char *want = "panic: out of memory at a stack that has to grow\n";
    CHECK(in_child(ungrown_main, "", got, sizeof got) == CHILD_ABORTED);
    CHECK(strncmp(got, want, strlen(want)) == 0);
    if (failures != 0) fprintf(stderr, "  %s\n", got);
}

static void test_threads_refused(void) {
    char got[4096];
    const char *want = "panic: the system can't start another thread at the conformance suite\n";
    CHECK(in_child(refused_main, "", got, sizeof got) == CHILD_ABORTED);
    CHECK(strncmp(got, want, strlen(want)) == 0);
    if (failures != 0) fprintf(stderr, "  %s\n", got);
}

// Threads that print at once to a pipe opened for overlapped writes, as some hosts give one: each line comes whole.
enum { PRINTERS = 8, PRINTED = 2000 };

static void *printer_main(void *digit) {
    char line[33];
    memset(line, '0' + (int)(uintptr_t)digit, sizeof line);
    line[32] = '\n';
    for (int i = 0; i < PRINTED; i++) (void)kova_os_print_write(NULL, false, (const uint8_t *)line, sizeof line, here);
    return NULL;
}

static void *printers_main(void *to) {
    pthread_t id[PRINTERS];
    for (uintptr_t i = 0; i < PRINTERS; i++) CHECK(pthread_create(&id[i], NULL, printer_main, (void *)i) == 0);
    for (int i = 0; i < PRINTERS; i++) CHECK(pthread_join(id[i], NULL) == 0);
    CloseHandle(to);
    return NULL;
}

static void test_print_overlapped(void) {
    char name[64];
    snprintf(name, sizeof name, "\\\\.\\pipe\\kova-conformance-%lu", GetCurrentProcessId());
    const HANDLE from = CreateNamedPipeA(name, PIPE_ACCESS_INBOUND, PIPE_TYPE_BYTE, 1, 0, 256, 0, NULL);
    const HANDLE to = CreateFileA(name, GENERIC_WRITE, 0, NULL, OPEN_EXISTING, FILE_FLAG_OVERLAPPED, NULL);
    CHECK(from != INVALID_HANDLE_VALUE && to != INVALID_HANDLE_VALUE);
    const HANDLE saved = GetStdHandle(STD_OUTPUT_HANDLE);
    CHECK(SetStdHandle(STD_OUTPUT_HANDLE, to));
    pthread_t id;
    CHECK(pthread_create(&id, NULL, printers_main, to) == 0);
    static char got[PRINTERS * PRINTED * 33 + 1];
    size_t n = 0, whole = 0;
    for (size_t k; (k = pipe_read((int)(intptr_t)from, got + n, sizeof got - n)) != 0;) n += k;
    CHECK(pthread_join(id, NULL) == 0);
    CHECK(SetStdHandle(STD_OUTPUT_HANDLE, saved));
    CloseHandle(from);
    CHECK(n == sizeof got - 1);
    for (size_t at = 0; at < n; at += 33) whole += got[at + 32] == '\n' && memcmp(got + at, got + at + 1, 31) == 0;
    CHECK(whole == PRINTERS * PRINTED);
}

#define SYSTEM_TESTS WALK_TESTS TEST(threads_refused), TEST(stack_ungrown), TEST(panic_unread), TEST(print_unread), TEST(print_overlapped), FILE_TESTS STREAM_TESTS PROCESS_TESTS NET_TESTS

// ── What a parked task costs ────────────────────────────────────────────────────────────────
// `parked N` prints the memory that N tasks asleep commit, each: in this process, and in the system, which counts what
// the kernel keeps too and is what the limit is on. No check: other programs change the system's.
struct parked_task {
    struct kova_task t;
    struct kova_baton *over;
};

static uint32_t parked_now;

static void parked_run(struct kova_task *t) {
    __atomic_fetch_add(&parked_now, 1, __ATOMIC_RELAXED);
    // By its own stop, as a task in `io` sleeps: with a wakeup.
    const struct kova_stop stop = {.until = kova_sys_monotonic() + 15000 * MS, .due = KOVA_TIMED_OUT};
    (void)kova_os_sleep(NULL, (void *)&stop, UINT64_MAX, here);
    (void)t;
}

static void commits(uint64_t *own, uint64_t *all) {
    PROCESS_MEMORY_COUNTERS_EX mine;
    PERFORMANCE_INFORMATION system;
    CHECK(K32GetProcessMemoryInfo(GetCurrentProcess(), (PROCESS_MEMORY_COUNTERS *)&mine, sizeof mine));
    CHECK(K32GetPerformanceInfo(&system, sizeof system));
    *own = mine.PrivateUsage;
    *all = system.CommitTotal * system.PageSize;
}

static void parked(size_t n) {
    uint64_t own[2], all[2];
    static void *caps[2]; // the real world's, and no stop
    commits(&own[0], &all[0]);
    struct kova_group *g = kova_core_group_open(caps, SIZE_MAX, true, here);
    for (size_t i = 0; i < n; i++) {
        struct parked_task *t = kova_alloc(sizeof *t, here);
        kova_spawn(g, &t->t, parked_run, NULL, NULL, false, here);
    }
    while (__atomic_load_n(&parked_now, __ATOMIC_RELAXED) < n) Sleep(10);
    Sleep(1000);
    commits(&own[1], &all[1]);
    printf("%zu tasks parked: %llu bytes each in the process, %llu in the system\n", n,
           (unsigned long long)(own[1] - own[0]) / n, (unsigned long long)(all[1] - all[0]) / n);
    fflush(stdout);
    TerminateProcess(GetCurrentProcess(), failures != 0);
}
