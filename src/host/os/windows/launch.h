// This process: its executable, handles, environment and end. Its launch state is always there and empty: Windows has no
// signals to have been ignored, and a program it starts gets the handles it is given and no other.

// The file this process runs, opened: its image's, wherever that is now. The path it was started by may be a junction's,
// which an update turns to another version, and a running executable can be renamed.
static HANDLE kovac_host_image(void) {
    static const wchar_t device[] = L"\\Device\\";
    wchar_t *name;
    DWORD n;
    for (DWORD room = MAX_PATH;; room *= 2) {
        name = kova_alloc(room * sizeof *name, "kova");
        n = K32GetMappedFileNameW(GetCurrentProcess(), (void *)GetModuleHandleW(NULL), name, room);
        if (n < room - 1 || room > KOVA_PATH_MAX) break;
        free(name);
    }
    HANDLE h = NULL;
    if (n == 0 || wcsncmp(name, device, sizeof device / sizeof *device - 1) != 0 ||
        !NT_SUCCESS(kova_nt_open(&h, NULL, (struct kova_opening){.at = name, .units = n})))
        h = NULL;
    free(name);
    return h;
}

size_t kovac_host_self(uint8_t *out, size_t out_len) {
    const HANDLE h = kovac_host_image();
    if (h == NULL) return 0;
    uint8_t failure = 0;
    struct kova_path *const p = kova_final_path(h, &failure, "kova");
    CloseHandle(h);
    if (p == NULL) return 0;
    kova_string text = {0};
    kova_path_text(&text, p->at, p->units, "kova");
    free(p);
    const size_t n = text.len;
    if (n <= out_len) memcpy(out, text.ptr, n);
    kova_drop_string(&text);
    return n;
}

bool kovac_host_is_self(int32_t fd) {
    struct kova_identity image, opened;
    const HANDLE h = kovac_host_image();
    if (h == NULL) return false;
    const bool same = kova_identity(h, &image) == 0 && kova_identity(kova_handle(fd), &opened) == 0 && kova_identity_same(&image, &opened);
    CloseHandle(h);
    return same;
}

bool kovac_host_closes_on_exec(int32_t fd) {
    DWORD flags;
    return GetHandleInformation(kova_handle(fd), &flags) && (flags & HANDLE_FLAG_INHERIT) == 0;
}

// Nothing lists a process's own.
int64_t kovac_host_open_fds(int32_t *out, size_t out_len) {
    (void)out;
    (void)out_len;
    return -1;
}

// No process becomes another program here.
int32_t kovac_host_exec(const uint8_t *words, size_t words_len, size_t count) {
    (void)words;
    (void)words_len;
    (void)count;
    return ENOSYS;
}

int32_t kovac_host_lsp_write(const uint8_t *text, size_t len) {
    DWORD wrote;
    const DWORD chunk = len < 1u << 20 ? (DWORD)len : 1u << 20;
    return WriteFile(GetStdHandle(STD_OUTPUT_HANDLE), text, chunk, &wrote, NULL) && wrote ? (int32_t)wrote : -1;
}

void kovac_host_write_stderr(const uint8_t *text, size_t text_len) {
    const HANDLE to = GetStdHandle(STD_ERROR_HANDLE);
    DWORD mode;
    if (GetConsoleMode(to, &mode)) {
        (void)kova_console_write(to, text, text_len);
        return;
    }
    while (text_len > 0) {
        DWORD wrote;
        if (!WriteFile(to, text, text_len < 1u << 20 ? (DWORD)text_len : 1u << 20, &wrote, NULL) || wrote == 0) return;
        text += wrote;
        text_len -= wrote;
    }
}

_Noreturn void kovac_host_exit(int32_t status) {
    (void)TerminateProcess(GetCurrentProcess(), (UINT)status);
    __builtin_unreachable();
}

static _Atomic uint64_t kovac_host_program; // its exit code, with bit 32 set once there is one

static void kovac_host_program_ended(int32_t status) {
    atomic_store(&kovac_host_program, UINT64_C(1) << 32 | (uint32_t)status);
}

void kovac_host_end_as_program(void) {
    const uint64_t kept = atomic_load(&kovac_host_program);
    if (kept != 0) kovac_host_exit((int32_t)(uint32_t)kept);
}

int32_t kovac_host_pid(void) {
    return (int32_t)GetCurrentProcessId();
}

// The environment as bytes, each entry with a NUL behind it, and one more after the last. Read once: nothing here changes
// it while anyone asks.
static const uint8_t *kovac_host_environment(void) {
    static uint8_t *_Atomic kept;
    uint8_t *text = atomic_load(&kept);
    if (text != NULL) return text;
    wchar_t *const all = GetEnvironmentStringsW();
    const wchar_t *from = all == NULL ? L"" : all;
    // Its own come first, as `=C:`, a drive's directory: names that nothing reads.
    while (*from == '=') from += wcslen(from) + 1;
    size_t n = 0;
    while (from[n] != 0) n += wcslen(from + n) + 1;
    const size_t size = kova_wide_bytes(from, n, NULL);
    uint8_t *const made = kova_alloc(size + 1, "kova");
    kova_wide_bytes(from, n, made);
    made[size] = 0;
    if (all != NULL) FreeEnvironmentStringsW(all);
    if (atomic_compare_exchange_strong(&kept, &text, made)) return made;
    free(made);
    return text;
}

size_t kovac_host_environ_count(void) {
    size_t n = 0;
    for (const char *e = (const char *)kovac_host_environment(); *e != 0; e += strlen(e) + 1) n++;
    return n;
}

size_t kovac_host_environ_entry(size_t i, uint8_t *out, size_t out_len) {
    const char *e = (const char *)kovac_host_environment();
    for (; i > 0; i--) e += strlen(e) + 1;
    const size_t n = strlen(e);
    if (n <= out_len) memcpy(out, e, n);
    return n;
}
