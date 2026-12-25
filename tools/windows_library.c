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

// A thread of the host's that has called the library, and ends when it is there no more.
static unsigned __stdcall outlives(void *unused) {
    (void)unused;
    status |= suite();
    SetEvent(ran);
    WaitForSingleObject(gone, INFINITE);
    return 0;
}

void host_entry(void) {
    ran = CreateEventW(NULL, FALSE, FALSE, NULL);
    gone = CreateEventW(NULL, FALSE, FALSE, NULL);
    for (int round = 0; round < 3; round++) {
        WSADATA about;
        SOCKET mine = INVALID_SOCKET;
        if (round == 1 && (WSAStartup(MAKEWORD(2, 2), &about) != 0 || (mine = socket(AF_INET, SOCK_STREAM, 0)) == INVALID_SOCKET)) exit(7);
        const HMODULE library = LoadLibraryW(LIBRARY);
        if (library == NULL) exit(2);
        suite = (int (*)(void))GetProcAddress(library, "main");
        if (suite == NULL) exit(3);
        status |= suite();
        const HANDLE thread = (HANDLE)_beginthreadex(NULL, 0, outlives, NULL, 0, NULL);
        WaitForSingleObject(ran, INFINITE);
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
