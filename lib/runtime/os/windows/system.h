// What Windows says of itself before `os/sys.h`: its headers, and the names `core/` asks each system for.
#ifndef KOVA_WINDOWS_SYSTEM_H
#define KOVA_WINDOWS_SYSTEM_H

#include <corecrt_startup.h>
#include <errno.h>
#include <locale.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <winsock2.h>
#include <windows.h>
#include <winternl.h>

// How a program ends that printed to a pipe no one reads: Windows' own `STATUS_PIPE_BROKEN`, an exit code no program has by chance.
#define KOVA_EXIT_PIPE_BROKEN 0xC000014Bu

// Kova's code keeps System V's convention on x86-64, where C for Windows has one of its own. On
// arm64 the two are the same.
#if defined(__x86_64__)
#define KOVA_ABI __attribute__((sysv_abi))
#endif

#define KOVA_SYS_CAN_DENY 1
#define KOVA_SYS_LINUX_SIGNALS 1
#define KOVA_SYS_WINDOWS_PATHS 1
#define KOVA_SYS_STACK_SECTION "kova_stack"
// The names Kova's object writer gives the bounds of its table, which are ELF's.
#define KOVA_SYS_PC_START __start_kova_pc
#define KOVA_SYS_PC_STOP __stop_kova_pc
#define KOVA_SYS_PC_LABEL(bound)

// C for x86-64 Windows keeps no chain of frame pointers: `rbp` holds data, or points into the middle
// of a frame. On arm64 every function that has a frame keeps the chain.
#if defined(__x86_64__)
#define KOVA_SYS_UNWINDS 1
// The registers a call preserves, all that finding its caller takes, not the 1,232 bytes of a
// `CONTEXT`: a trace has two or three walks at once, on the 64 KiB a fault's handler has.
struct kova_sys_walk {
    uint64_t rip, rsp, rbx, rbp, rsi, rdi, r12, r13, r14, r15;
    uintptr_t hi; // the top of the stack
    bool leaf; // stopped by a fault, so perhaps in a function that has no frame
};
#endif

// `ucrtbase.dll` exports no `snprintf`: a toolchain's own C library makes it of what the DLL has, and
// the runtime has none behind it. 2: the result is C's, the length it would take; 32: a number halfway
// rounds to even, as on every other system.
__attribute__((format(__printf__, 3, 4), unused)) static int kova_snprintf(char *to, size_t size, const char *format, ...) {
    va_list args;
    va_start(args, format);
    const int n = __stdio_common_vsprintf(2 | 32, to, size, format, NULL, args);
    va_end(args);
    return n;
}
#undef snprintf
#define snprintf kova_snprintf

#endif
