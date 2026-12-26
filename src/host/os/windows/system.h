// What the runtime's own files for Windows' text, paths, rules of access and handles want of its `core/`. `host.c` has them
// after this one: one place knows how a path of Kova's becomes one of Windows'. Everything in them is static, so nothing
// meets the runtime this executable is linked with.
#ifndef KOVA_HOST_WINDOWS_SYSTEM_H
#define KOVA_HOST_WINDOWS_SYSTEM_H

#include <psapi.h>

// Of `<signal.h>` and `<ntifs.h>`, which the pinned headers of Windows lack.
#define SIGABRT 22
__declspec(dllimport) void (*signal(int sig, void (*handler)(int)))(int);
#define FILE_REMOTE_DEVICE 0x10

#define KOVA_SYS __attribute__((unused)) static

// Of the runtime's `core/sim_process.h`.
#define KOVA_UNKNOWN_PROGRAM 17

// The C library's for a failure it has no other number for, which not every toolchain's header names.
#ifndef EOTHER
#define EOTHER 131
#endif

// A launch state is always there (`launch.h`).
#define KOVA_HOST_LAUNCH_AT_FIRST 0

typedef int32_t kova_sys_error;
struct kova_sys_c_error {
    int32_t c;
    uint32_t os;
};

typedef struct {
    const uint8_t *ptr;
    size_t len, cap;
} kova_string;
#define KOVA_STRING(text, size) ((kova_string){(const uint8_t *)(text), (size), 0})

// No caller goes on without the memory, as none in Kova does.
KOVA_SYS void *kova_alloc(size_t n, const char *at) {
    (void)at;
    void *const p = malloc(n == 0 ? 1 : n);
    if (p != NULL) return p;
    static const char line[] = "error: out of memory\n";
    DWORD wrote;
    (void)WriteFile(GetStdHandle(STD_ERROR_HANDLE), line, sizeof line - 1, &wrote, NULL);
    (void)TerminateProcess(GetCurrentProcess(), 1);
    __builtin_unreachable();
}

KOVA_SYS void kova_drop_string(kova_string *s) {
    if (s->cap != 0) free((void *)s->ptr);
    *s = (kova_string){0};
}

// A descriptor is a handle's low 32 bits, all that count of one. The system never gives 0 to 2, the standard streams.
KOVA_SYS HANDLE kova_handle(int32_t h) {
    return (HANDLE)(intptr_t)h;
}

#endif
