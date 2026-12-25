// The Windows lane's own programs (tools/windows_lane.py), one per function: each is an executable's entry point, called
// by Windows itself. No C library, headers or SDK: only what kernel32.dll exports.
#define IMPORT __declspec(dllimport)
IMPORT void *GetStdHandle(unsigned);
IMPORT int WriteFile(void *, const void *, unsigned, unsigned *, void *);
IMPORT __declspec(noreturn) void ExitProcess(unsigned);
IMPORT void Sleep(unsigned);
IMPORT const char *GetCommandLineA(void);
IMPORT unsigned GetModuleFileNameA(void *, char *, unsigned);
IMPORT int CreateProcessA(const char *, char *, void *, void *, int, unsigned, void *, const char *, void *, void *);

enum { OUT = -11, ERR = -12, FOREVER = -1 };

static void put(int stream, const void *bytes, unsigned size) {
    unsigned written;
    if (!WriteFile(GetStdHandle((unsigned)stream), bytes, size, &written, 0) || written != size) ExitProcess(99);
}

static void fill(int stream, char byte, int blocks) {
    static char block[4096];
    for (int i = 0; i < 4096; i++) block[i] = byte;
    while (blocks--) put(stream, block, 4096);
}

void ordinary(void) {
    put(OUT, "to stdout\n", 10);
    put(ERR, "to stderr\n", 10);
    ExitProcess(3);
}

// Every byte value, a line feed without a carriage return and Ctrl-Z among them, and an exit code of 32 set bits.
void exact_bytes(void) {
    static unsigned char all[256];
    for (int i = 0; i < 256; i++) all[i] = (unsigned char)i;
    put(OUT, all, 256);
    put(ERR, "\xff\r\n\n\0", 5);
    ExitProcess(0xffffffff);
}

// Fills both streams to the output limit, not past it, each while the other is open: a reader of one at a time would
// wait forever.
void both_full(void) {
    fill(ERR, 'e', 128);
    fill(OUT, 'o', 256);
    fill(ERR, 'e', 128);
    ExitProcess(0);
}

void hang(void) {
    put(OUT, "waiting\n", 8);
    Sleep((unsigned)FOREVER);
    ExitProcess(0);
}

void crash(void) {
    put(OUT, "before\n", 7);
    *(volatile int *)0 = 1;
    ExitProcess(0);
}

void flood(void) {
    for (;;) fill(OUT, 'x', 1);
}

// Ends at once; its child, this program again, keeps both pipes open and never ends.
void leaves_child(void) {
    if (GetCommandLineA()[0] == '-') Sleep((unsigned)FOREVER);
    static char path[1024], arguments[] = "-";
    static unsigned startup[26] = {sizeof startup}; // STARTUPINFOA, whose first field is its size
    static void *process[3];                        // PROCESS_INFORMATION
    if (!GetModuleFileNameA(0, path, sizeof path)) ExitProcess(98);
    if (!CreateProcessA(path, arguments, 0, 0, 1, 0, 0, 0, startup, process)) ExitProcess(97);
    put(OUT, "started\n", 8);
    ExitProcess(0);
}
