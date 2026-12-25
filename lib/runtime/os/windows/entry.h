// Where Windows starts a program: the loader has bound its DLLs, `ucrtbase.dll` among them, which is ready, and
// called the thread callbacks, the heap's first. There is no C start-up file, which a toolchain would bring.

// The command line as C splits it, in WTF-8, a NULL after the last: what `main` takes. C's own narrow
// `argv` is in the system's code page, with `?` for whatever that lacks. It lasts as long as the program.
static char **kova_windows_args(int *argc) {
    (void)_configure_wide_argv(_crt_argv_unexpanded_arguments);
    const int count = *__p___argc();
    wchar_t **const wide = *__p___wargv();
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
    *argc = count;
    return argv;
}

int main(int argc, char **argv);

// The program ends by C's `exit`: it runs what C asked for at the end and writes out what C has buffered,
// then `ExitProcess` stops the threads that are left, idle ones, and tells each DLL.
KOVA_EXPORT __attribute__((noreturn)) void kova_entry(void) {
    _set_app_type(_crt_console_app); // what the C library has to say goes to standard error, not to a window
    int argc;
    char **const argv = kova_windows_args(&argc);
    exit(main(argc, argv));
}
