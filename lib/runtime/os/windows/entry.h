// Where Windows starts a program: the loader has bound its DLLs, `ucrtbase.dll` among them, which is ready, and
// called the thread callbacks, the heap's first. There is no C start-up file, which a toolchain would bring.

// The command line as C splits it, in WTF-8, a NULL after the last: what `main` takes. C's own narrow
// `argv` is in the system's code page, with `?` for whatever that lacks. It lasts as long as the program.
static char **kova_windows_args(int count, wchar_t **wide) {
    size_t size = ((size_t)count + 1) * sizeof(char *);
    for (int i = 0; i < count; i++) size += kova_wide_bytes(wide[i], wcslen(wide[i]) + 1, NULL);
    char **argv = HeapAlloc(GetProcessHeap(), 0, size);
    if (argv == NULL) kova_panic("out of memory", "start-up");
    uint8_t *text = (uint8_t *)(argv + count + 1);
    for (int i = 0; i < count; i++) {
        argv[i] = (char *)text;
        text += kova_wide_bytes(wide[i], wcslen(wide[i]) + 1, text);
    }
    argv[count] = NULL;
    return argv;
}

int main(int argc, char **argv);

// With C, MinGW starts the program and runs its constructors. Take the same wide arguments
// there as at our own entry: the narrow ones have already lost what the code page lacks.
KOVA_EXPORT int wmain(int argc, wchar_t **wide) {
    return main(argc, kova_windows_args(argc, wide));
}

// The program ends by C's `exit`: it runs what C asked for at the end and writes out what C has buffered,
// then `ExitProcess` stops the threads that are left, idle ones, and tells each DLL.
KOVA_EXPORT __attribute__((noreturn)) void kova_entry(void) {
    _set_app_type(_crt_console_app); // what the C library has to say goes to standard error, not to a window
    (void)_configure_wide_argv(_crt_argv_unexpanded_arguments);
    exit(wmain(*__p___argc(), *__p___wargv()));
}
