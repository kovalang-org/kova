// The macOS headers and names that `os/darwin/sys.h` uses, with the POSIX ones
// (`os/posix/system.h`) before the checking heap renames `malloc`. Deployment target 14.4, the
// first with `os_sync_wait_on_address`.
#ifndef KOVA_DARWIN_SYSTEM_H
#define KOVA_DARWIN_SYSTEM_H

#include <crt_externs.h>
#include <errno.h>
#include <libproc.h>
#include <limits.h>
#include <mach-o/dyld.h>
#include <mach/mach.h>
#include <signal.h>
#include <stdlib.h>
#include <sys/event.h>
#include <sys/param.h>
#include <sys/socket.h>
#include <sys/sysctl.h>

// Waits on an address (macOS 14.4). A C library's headers that lack them still link them.
#if __has_include(<os/os_sync_wait_on_address.h>)
#include <os/os_sync_wait_on_address.h>
#else
#define OS_SYNC_WAIT_ON_ADDRESS_NONE 0u
#define OS_SYNC_WAKE_BY_ADDRESS_NONE 0u
#define OS_CLOCK_MACH_ABSOLUTE_TIME 32u
int os_sync_wait_on_address(void *addr, uint64_t value, size_t size, uint32_t flags);
int os_sync_wait_on_address_with_timeout(void *addr, uint64_t value, size_t size, uint32_t flags, uint32_t clockid, uint64_t timeout_ns);
int os_sync_wake_by_address_any(void *addr, size_t size, uint32_t flags);
int os_sync_wake_by_address_all(void *addr, size_t size, uint32_t flags);
#endif

// The directory a child starts in (macOS 26), linked weakly where the deployment target is
// earlier, as the headers that declare it do.
#ifndef __MAC_26_0
int posix_spawn_file_actions_addchdir(posix_spawn_file_actions_t *actions, const char *path) __attribute__((weak_import));
#endif

// A dynamic library can't name `environ`, which only an executable's start-up defines.
#define environ (*_NSGetEnviron())

// No flag marks a mapping as a stack.
#define KOVA_SYS_MAP_STACK 0
#define KOVA_SYS_STAT_MTIME st_mtimespec
#define KOVA_SYS_CREATE_FAILURE(path, flags, e) kova_sys_create_failure(path, flags, e)
#define KOVA_SYS_MKDIR(path, mode) kova_sys_mkdir(path, mode)
#define KOVA_SYS_SYMLINK(target, path) kova_sys_symlink(target, path)
#define KOVA_SYS_UNLINK(path) kova_sys_unlink(path)
#define KOVA_SYS_RENAME(from, to) kova_sys_rename(from, to)
// macOS's `SIGSTKSZ`: a handler's frames there are larger than Linux's.
#define KOVA_SYS_ALT_STACK ((size_t)1 << 17)
#define KOVA_SYS_SIGNALS_IGNORED SIGCHLD, SIGCONT, SIGURG, SIGWINCH, SIGIO, SIGINFO
#define KOVA_SYS_START() kova_sys_start()
// Apple's linker's bounds of the section `__TEXT,__kova_pc`, which it gives the symbols
// `section$start$…` and `section$end$…`: names no C identifier spells, so by asm label.
#define KOVA_SYS_PC_START kova_sys_pc_start
#define KOVA_SYS_PC_STOP kova_sys_pc_stop
#define KOVA_SYS_PC_LABEL(bound) __asm("section$" #bound "$__TEXT$__kova_pc")

#endif
