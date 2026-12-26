// Operations shared by the Windows C hosts of library cases.
#include <assert.h>
#include <process.h>
#include <windows.h>
#include <tlhelp32.h>

static inline unsigned windows_threads(void) {
    HANDLE snapshot = CreateToolhelp32Snapshot(TH32CS_SNAPTHREAD, 0);
    assert(snapshot != INVALID_HANDLE_VALUE);
    THREADENTRY32 entry = {.dwSize = sizeof entry};
    assert(Thread32First(snapshot, &entry));
    unsigned count = 0;
    do {
        if (entry.th32OwnerProcessID == GetCurrentProcessId()) count++;
    } while (Thread32Next(snapshot, &entry));
    CloseHandle(snapshot);
    return count;
}

// A second invocation, with one argument, runs the call expected to panic.
static inline int child_panicked(void) {
    wchar_t path[32768];
    DWORD n = GetModuleFileNameW(NULL, path, 32768);
    assert(n && n < 32768);
    return (DWORD)_wspawnl(_P_WAIT, path, L"host", L"panic", NULL) == 0xc0000409;
}
