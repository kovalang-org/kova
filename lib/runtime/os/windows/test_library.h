// What only Windows does in a library (`KOVA_TEST_LIBRARY` in `os/library_test.c`).

// A read of the host's standard input that a stop ends leaves no thread waiting for it, which would take what the host
// reads next: another thread makes it, and Windows gives it up.
static void test_stopped_pipe(void) {
    const HANDLE saved = GetStdHandle(STD_INPUT_HANDLE);
    HANDLE from, to;
    CHECK(CreatePipe(&from, &to, NULL, 0) && SetStdHandle(STD_INPUT_HANDLE, from));
    for (int n = 0; n < CALLS; n++) {
        uint8_t byte = 0;
        int32_t fd = 0;
        DWORD count;
        const struct kova_stop stop = {.until = kova_sys_monotonic() + (uint64_t)(n % 3) * 1000000, .due = KOVA_TIMED_OUT};
        kova_library_enter();
        CHECK(kova_native_os_read(NULL, (void *)&stop, &fd, false, &(struct kova_native_mut_bytes){&byte, 1}, here) == -KOVA_TIMED_OUT);
        kova_library_leave();
        CHECK(kova_export_scope.running == 0 && kova_export_scope.finished == NULL);
        CHECK(WriteFile(to, "x", 1, &count, NULL) && ReadFile(from, &byte, 1, &count, NULL) && count == 1 && byte == 'x');
    }
    CHECK(SetStdHandle(STD_INPUT_HANDLE, saved) && CloseHandle(from) && CloseHandle(to));
    // Signals are the host's: a stop may list them, and none comes, nor is Windows told of a function in this DLL.
    kova_library_enter();
    void *const stop = kova_os_stop_on(NULL, UINT64_C(1) << 1 | UINT64_C(1) << 14 | UINT64_C(1) << 27, here);
    CHECK(!kova_os_stop_requested(stop, here));
    kova_os_stop_request(stop, here);
    CHECK(kova_os_stop_requested(stop, here));
    kova_os_stop_drop(stop, here);
    kova_library_leave();
}

// Nor does one of a line of the host's console, which gets the next line whole.
static void test_stopped_line(void) {
    HANDLE console = kova_console_open(L"CONIN$");
    if (console == INVALID_HANDLE_VALUE && AllocConsole()) console = kova_console_open(L"CONIN$");
    const HANDLE saved = GetStdHandle(STD_INPUT_HANDLE);
    DWORD mode, count;
    CHECK(console != INVALID_HANDLE_VALUE && GetConsoleMode(console, &mode) && SetStdHandle(STD_INPUT_HANDLE, console));
    CHECK(SetConsoleMode(console, ENABLE_LINE_INPUT | ENABLE_PROCESSED_INPUT));
    for (int n = 0; n < 20; n++) {
        const INPUT_RECORD keys[] = {kova_console_key(0, L'a'), kova_console_key(0, L'b'), kova_console_key(VK_RETURN, L'\r')};
        const struct kova_stop stop = {.until = kova_sys_monotonic() + (uint64_t)(n % 4) * 10000000 + 1000000, .due = KOVA_TIMED_OUT};
        uint8_t bytes[8];
        wchar_t line[8] = {0};
        int32_t fd = 0;
        CHECK(WriteConsoleInputW(console, keys, 1, &count));
        kova_library_enter();
        CHECK(kova_native_os_read(NULL, (void *)&stop, &fd, false, &(struct kova_native_mut_bytes){bytes, 8}, here) == -KOVA_TIMED_OUT);
        kova_library_leave();
        CHECK(kova_export_scope.running == 0 && kova_keyboard.line == NULL && kova_keyboard.bytes == NULL);
        // The host's line may start with what the call had not read yet.
        CHECK(WriteConsoleInputW(console, keys + 1, 2, &count) && ReadConsoleW(console, line, 8, &count, NULL));
        CHECK(memcmp(line + (line[0] == 'a'), L"b\r\n", 3 * sizeof *line) == 0);
    }
    CHECK(SetConsoleMode(console, mode) && SetStdHandle(STD_INPUT_HANDLE, saved) && CloseHandle(console));
}

static void test_system(void) {
    test_stopped_pipe();
    test_stopped_line();
}
