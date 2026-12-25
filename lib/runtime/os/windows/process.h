// Processes on Windows (`os/sys.h`, "Subjects an OS may lack"): only the pipes a program makes, so far.
#define KOVA_HAS_PIPES

// As much as a pipe of Linux's takes before a write waits.
#define KOVA_PIPE_ROOM 65536

// Not in the headers. Windows' own `CreatePipe` makes this call, and has since Windows 7.
NTSTATUS NTAPI NtCreateNamedPipeFile(PHANDLE out, ULONG access, POBJECT_ATTRIBUTES what, PIO_STATUS_BLOCK io, ULONG share, ULONG how,
                                     ULONG options, ULONG by_messages, ULONG read_by_messages, ULONG no_wait, ULONG most, ULONG in_room,
                                     ULONG out_room, const LARGE_INTEGER *limit);

// A pipe without a name, so that nobody else can open it, and with both ends open for overlapped calls, which Windows'
// own `CreatePipe` makes none of. No child inherits either.
KOVA_SYS uint8_t kova_real_process_pipe(int32_t *reader, int32_t *writer) {
    static const wchar_t pipes[] = L"\\Device\\NamedPipe\\";
    const ULONG share = FILE_SHARE_READ | FILE_SHARE_WRITE;
    const LARGE_INTEGER limit = {.QuadPart = -1200000000}; // of a wait for the pipe, which nobody makes
    HANDLE all, in, out;
    IO_STATUS_BLOCK io;
    NTSTATUS s = kova_nt_open(&all, NULL, (struct kova_opening){.at = pipes, .units = sizeof pipes / sizeof *pipes - 1});
    if (!NT_SUCCESS(s)) return kova_status_failure(s);
    UNICODE_STRING none = {0};
    OBJECT_ATTRIBUTES what;
    InitializeObjectAttributes(&what, &none, 0, all, NULL);
    s = NtCreateNamedPipeFile(&in, GENERIC_READ | FILE_WRITE_ATTRIBUTES | SYNCHRONIZE, &what, &io, share, FILE_CREATE, 0, 0, 0, 0, 1,
                              KOVA_PIPE_ROOM, KOVA_PIPE_ROOM, &limit);
    CloseHandle(all);
    if (!NT_SUCCESS(s)) return kova_status_failure(s);
    InitializeObjectAttributes(&what, &none, 0, in, NULL);
    s = NtCreateFile(&out, GENERIC_WRITE | FILE_READ_ATTRIBUTES | SYNCHRONIZE, &what, &io, NULL, 0, share, FILE_OPEN, FILE_NON_DIRECTORY_FILE, NULL, 0);
    if (!NT_SUCCESS(s)) {
        CloseHandle(in);
        return kova_status_failure(s);
    }
    *reader = kova_file_new(in);
    *writer = kova_file_new(out);
    return 0;
}
