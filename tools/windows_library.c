// The host of the runtime's library suite (lib/runtime/os/library_test.c), which is a DLL here: loads it, runs it and
// unloads it, more than once, as a program does with a plug-in.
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
        const HMODULE library = LoadLibraryW(LIBRARY);
        if (library == NULL) exit(2);
        suite = (int (*)(void))GetProcAddress(library, "main");
        if (suite == NULL) exit(3);
        status |= suite();
        const HANDLE thread = (HANDLE)_beginthreadex(NULL, 0, outlives, NULL, 0, NULL);
        WaitForSingleObject(ran, INFINITE);
        if (!FreeLibrary(library)) exit(4);
        if (GetModuleHandleW(LIBRARY) != NULL) exit(5);
        SetEvent(gone);
        if (WaitForSingleObject(thread, 10000) != WAIT_OBJECT_0) exit(6);
        CloseHandle(thread);
    }
    exit(status);
}
