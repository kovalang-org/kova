// Operations shared by the Windows C hosts of library cases.
#include <assert.h>
#include <process.h>
#include <windows.h>
#include <tlhelp32.h>
#include <winternl.h>

// The loader can add or retire its own workers during a call. Count threads whose
// CreateThread entry belongs to the library (kova_thread_run), not the whole process.
static inline unsigned windows_threads(const wchar_t *dll) {
    HMODULE library = GetModuleHandleW(dll);
    assert(library != NULL);
    __typeof__(&NtQueryInformationThread) query =
        (void *)GetProcAddress(GetModuleHandleW(L"ntdll.dll"), "NtQueryInformationThread");
    assert(query != NULL);
    HANDLE snapshot = CreateToolhelp32Snapshot(TH32CS_SNAPTHREAD, 0);
    assert(snapshot != INVALID_HANDLE_VALUE);
    THREADENTRY32 entry = {.dwSize = sizeof entry};
    assert(Thread32First(snapshot, &entry));
    unsigned count = 0;
    do {
        if (entry.th32OwnerProcessID != GetCurrentProcessId()) continue;
        HANDLE thread = OpenThread(THREAD_QUERY_INFORMATION, FALSE, entry.th32ThreadID);
        if (thread == NULL) {
            assert(GetLastError() == ERROR_INVALID_PARAMETER); // ended since the snapshot
            continue;
        }
        void *start = NULL;
        assert(query(thread, ThreadQuerySetWin32StartAddress, &start, sizeof start, NULL) == 0 && start != NULL);
        CloseHandle(thread);
        MEMORY_BASIC_INFORMATION info;
        assert(VirtualQuery(start, &info, sizeof info) == sizeof info);
        if (info.AllocationBase == library) count++;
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
