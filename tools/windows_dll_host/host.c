// The same host from C and from a Kova program with its own runtime and fault handler.
#include "c.h"
#include <assert.h>
#include <stdint.h>
#include <windows.h>

static uint32_t *page;
static volatile unsigned caught;
static void (*store)(uint32_t *, uint32_t);
static HANDLE called, unloaded;

static LONG CALLBACK mend(EXCEPTION_POINTERS *fault) {
    const EXCEPTION_RECORD *e = fault->ExceptionRecord;
    if (e->ExceptionCode != EXCEPTION_ACCESS_VIOLATION || e->NumberParameters < 2 ||
        e->ExceptionInformation[1] != (uintptr_t)page) return EXCEPTION_CONTINUE_SEARCH;
    DWORD old;
    if (!VirtualProtect(page, 1, PAGE_READWRITE, &old)) return EXCEPTION_CONTINUE_SEARCH;
    caught++;
    return EXCEPTION_CONTINUE_EXECUTION;
}

static void write_page(int from_dll) {
    DWORD old;
    assert(VirtualProtect(page, 1, PAGE_READONLY, &old));
    unsigned before = caught;
    if (from_dll) store(page, 42);
    else *(volatile uint32_t *)page = 42;
    assert(caught == before + 1 && *page == 42);
}

static DWORD WINAPI caller(void *arg) {
    (void)arg;
    uint32_t n;
    store(&n, 24);
    assert(n == 24);
    SetEvent(called);
    assert(WaitForSingleObject(unloaded, INFINITE) == WAIT_OBJECT_0);
    return 0;
}

void run_host(void) {
    DWORD mode = GetErrorMode();
    page = VirtualAlloc(NULL, 1, MEM_COMMIT | MEM_RESERVE, PAGE_READWRITE);
    assert(page);
    void *handler = AddVectoredExceptionHandler(0, mend);
    assert(handler);
    write_page(0);
    HMODULE other = LoadLibraryW(L"unload.dll");
    assert(other);
    uint32_t (*tasks)(uint32_t) = (uint32_t (*)(uint32_t))GetProcAddress(other, "unload_tasks");
    assert(tasks);
    for (int i = 0; i < 2; i++) {
        HMODULE library = LoadLibraryW(L"cbs.dll");
        assert(library);
        store = (void (*)(uint32_t *, uint32_t))GetProcAddress(library, "cbs_store");
        assert(store);
        called = CreateEventW(NULL, FALSE, FALSE, NULL);
        unloaded = CreateEventW(NULL, FALSE, FALSE, NULL);
        HANDLE thread = CreateThread(NULL, 0, caller, NULL, 0, NULL);
        assert(thread && called && unloaded);
        write_page(0);
        write_page(1);
        assert(tasks(1) == 6 && GetErrorMode() == mode);
        assert(WaitForSingleObject(called, INFINITE) == WAIT_OBJECT_0);
        assert(FreeLibrary(library) && !GetModuleHandleW(L"cbs.dll"));
        write_page(0);
        SetEvent(unloaded);
        assert(WaitForSingleObject(thread, INFINITE) == WAIT_OBJECT_0);
        CloseHandle(thread);
        CloseHandle(unloaded);
        CloseHandle(called);
        assert(tasks(2) == 10);
    }
    assert(FreeLibrary(other) && !GetModuleHandleW(L"unload.dll"));
    write_page(0);
    assert(GetErrorMode() == mode && RemoveVectoredExceptionHandler(handler));
    VirtualFree(page, 0, MEM_RELEASE);
}

#ifdef C_HOST
int main(int argc, char **argv) {
    if (argc == 1) run_host();
    else {
        HMODULE library = LoadLibraryW(L"cbs.dll");
        assert(library);
        store = (void (*)(uint32_t *, uint32_t))GetProcAddress(library, "cbs_store");
        assert(store);
        if (argv[1][0] == 'p') store(NULL, 0); // a Kova panic
        if (argv[1][0] == 'd') store((uint32_t *)(uintptr_t)1, 0); // an unhandled fault in Kova
        *(volatile uint32_t *)(uintptr_t)1 = 0; // an unhandled fault in the host
    }
    return 0;
}
#endif
