// Include the shared Darwin headers before the checking heap renames `malloc`.
// `os_sync_wait_on_address` requires macOS 14.4 or iOS 17.4.
#ifndef KOVA_DARWIN_SYSTEM_H
#define KOVA_DARWIN_SYSTEM_H

#include <CommonCrypto/CommonRandom.h>
#include <crt_externs.h>
#include <errno.h>
#include <limits.h>
#include <mach/mach.h>
#include <signal.h>
#include <stdlib.h>
#include <sys/attr.h>
#include <sys/event.h>
#include <sys/param.h>
#include <sys/socket.h>
#ifdef __ENVIRONMENT_IPHONE_OS_VERSION_MIN_REQUIRED__
#include <Security/Security.h>
#endif

// Waits on an address. Headers that lack them, as Zig's bundled macOS headers, still link them.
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

// A dynamic library can't name `environ`, which only an executable's start-up defines.
#define environ (*_NSGetEnviron())

#define KOVA_SYS_THREAD_STATE struct kova_darwin_thread
struct kova_darwin_thread {
    void *(*run)(void *);
    void *arg;
    mach_port_t port;
};

#define KOVA_SYS_MONOTONIC CLOCK_MONOTONIC_RAW

// No flag marks a mapping as a stack.
#define KOVA_SYS_MAP_STACK 0
#define KOVA_SYS_CAN_DENY 1
// Apple silicon and the supported iOS devices (A10 and later) all have CRC32, PMULL, AES and SHA2.
#define KOVA_SYS_ARM_EXTENSIONS_ALWAYS 1
#define KOVA_SYS_STAT_ATIME st_atimespec
#define KOVA_SYS_STAT_MTIME st_mtimespec
#define KOVA_SYS_STAT_CTIME st_ctimespec
#define KOVA_SYS_STAT(path, st) kova_sys_stat(path, st)
#define KOVA_SYS_REALPATH(path) kova_sys_realpath(path)
#define KOVA_SYS_CHMOD(path, mode) kova_sys_chmod(path, mode)
#define KOVA_SYS_SET_MTIME(path, times) kova_sys_set_mtime(path, times)
#define KOVA_SYS_OPEN(path, flags, mode) kova_sys_open(path, flags, mode)
#define KOVA_SYS_MKDIR(path, mode) kova_sys_mkdir(path, mode)
#define KOVA_SYS_SYMLINK(target, path) kova_sys_symlink(target, path)
#define KOVA_SYS_UNLINK(path) kova_sys_unlink(path)
#define KOVA_SYS_RENAME(from, to) kova_sys_rename(from, to)
#define KOVA_SYS_RENAME_NOREPLACE(from_dir, from, to_dir, to) \
    renameatx_np(from_dir, from, to_dir, to, RENAME_EXCL)
// macOS's `SIGSTKSZ`: a handler's frames there are larger than Linux's.
#define KOVA_SYS_ALT_STACK ((size_t)1 << 17)
#define KOVA_SYS_BSD_SIGNALS 1
#define KOVA_SYS_STACK_SECTION "__DATA_CONST,__kova_stack"
// Apple's linker's bounds of the section `__TEXT,__kova_pc`, which it gives the symbols
// `section$start$…` and `section$end$…`: names no C identifier spells, so by asm label.
#define KOVA_SYS_PC_START kova_sys_pc_start
#define KOVA_SYS_PC_STOP kova_sys_pc_stop
#define KOVA_SYS_PC_LABEL(bound) __asm("section$" #bound "$__TEXT$__kova_pc")

#endif
