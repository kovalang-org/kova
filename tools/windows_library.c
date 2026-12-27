// The host of the runtime's library suite (lib/runtime/os/library_test.c), which is a DLL here: loads it, runs it and
// unloads it, more than once, as a program does with a plug-in. In the second round the host uses Winsock itself, in the
// others it has never started it, or has ended it.
#include <winsock2.h>
#include <windows.h>
#include <process.h>
#include <stdio.h>
#include <stdlib.h>

static int (*suite)(void);
static HANDLE ran, gone;
static int status;
static HMODULE library;
static int call;

static void say(const char *what, unsigned long long n) {
    char line[80];
    DWORD k = 0, wrote;
    while (*what != 0) line[k++] = *what++;
    for (int shift = 60; shift >= 0; shift -= 4) line[k++] = "0123456789abcdef"[n >> shift & 15];
    line[k++] = '\n';
    WriteFile(GetStdHandle(STD_ERROR_HANDLE), line, k, &wrote, NULL);
}

// Says where a crash was: in which module, if in any, against the last place of the library.
static LONG WINAPI crashed(EXCEPTION_POINTERS *p) {
    const EXCEPTION_RECORD *const r = p->ExceptionRecord;
    HMODULE in = NULL;
    GetModuleHandleExA(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS | GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT, r->ExceptionAddress, &in);
    say("crash:        ", r->ExceptionCode);
    say("call:         ", call);
    say("at:           ", (ULONG_PTR)r->ExceptionAddress);
    say("of module:    ", (ULONG_PTR)in);
    say("library:      ", (ULONG_PTR)library);
    say("this program: ", (ULONG_PTR)GetModuleHandleW(NULL));
    for (DWORD i = 0; i < r->NumberParameters && i < 2; i++) say(i == 0 ? "access:       " : "to:           ", r->ExceptionInformation[i]);
    return EXCEPTION_CONTINUE_SEARCH;
}

// A thread of the host's that has called the library, and ends when it is there no more.
static unsigned __stdcall outlives(void *unused) {
    (void)unused;
    call++;
    status |= suite();
    SetEvent(ran);
    WaitForSingleObject(gone, INFINITE);
    return 0;
}

void host_entry(void) {
    SetUnhandledExceptionFilter(crashed);
    // The library prints through the same C runtime: what it said before a crash isn't lost.
    setvbuf(stdout, NULL, _IONBF, 0);
    ran = CreateEventW(NULL, FALSE, FALSE, NULL);
    gone = CreateEventW(NULL, FALSE, FALSE, NULL);
    if (ran == NULL || gone == NULL) exit(1);
    for (int round = 0; round < 3; round++) {
        WSADATA about;
        SOCKET mine = INVALID_SOCKET;
        if (round == 1 && (WSAStartup(MAKEWORD(2, 2), &about) != 0 || (mine = socket(AF_INET, SOCK_STREAM, 0)) == INVALID_SOCKET)) exit(7);
        library = LoadLibraryW(LIBRARY);
        if (library == NULL) exit(2);
        suite = (int (*)(void))GetProcAddress(library, "main");
        if (suite == NULL) exit(3);
        call++;
        status |= suite();
        const HANDLE thread = (HANDLE)_beginthreadex(NULL, 0, outlives, NULL, 0, NULL);
        if (thread == NULL || WaitForSingleObject(ran, INFINITE) != WAIT_OBJECT_0) exit(6);
        if (!FreeLibrary(library)) exit(4);
        if (GetModuleHandleW(LIBRARY) != NULL) exit(5);
        // Its socket works on, and the one count it has is the last.
        if (round == 1) {
            struct sockaddr_in a = {.sin_family = AF_INET, .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
            if (bind(mine, (struct sockaddr *)&a, sizeof a) != 0 || listen(mine, 1) != 0 || closesocket(mine) != 0 || WSACleanup() != 0) exit(8);
        }
        if (WSACleanup() == 0 || WSAGetLastError() != WSANOTINITIALISED) exit(9);
        SetEvent(gone);
        if (WaitForSingleObject(thread, 10000) != WAIT_OBJECT_0) exit(6);
        CloseHandle(thread);
    }
    exit(status);
}
