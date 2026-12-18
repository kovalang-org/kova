// The Linux headers and names that `os/linux/sys.h` uses, with the POSIX ones
// (`os/posix/system.h`) before the checking heap renames `malloc`.
#ifndef KOVA_LINUX_SYSTEM_H
#define KOVA_LINUX_SYSTEM_H

#include <errno.h>
#include <linux/futex.h>
#include <malloc.h>
#include <stdlib.h>
#include <sys/eventfd.h>
#include <sys/prctl.h>
#include <sys/socket.h>
#include <sys/auxv.h>
#include <sys/syscall.h>
#include <ucontext.h>

// glibc and musl declare these only under `_GNU_SOURCE`.
int pthread_tryjoin_np(pthread_t id, void **result);
int pthread_getattr_np(pthread_t id, pthread_attr_t *attr);
// glibc's since 2.29, musl's since 1.1.24.
int posix_spawn_file_actions_addchdir_np(posix_spawn_file_actions_t *actions, const char *path);

// Linux's, which the C library names only under `_GNU_SOURCE`.
#ifndef MFD_CLOEXEC
#define MFD_CLOEXEC 1U
#define MFD_ALLOW_SEALING 2U
#endif
#ifndef F_ADD_SEALS
#define F_ADD_SEALS 1033
#define F_SEAL_SEAL 1
#define F_SEAL_SHRINK 2
#define F_SEAL_GROW 4
#define F_SEAL_WRITE 8
#endif
#ifndef SYS_pidfd_open
#define SYS_pidfd_open 434
#endif
#ifndef SYS_pidfd_send_signal
#define SYS_pidfd_send_signal 424
#endif

// If libc hides `O_TMPFILE`, the value from the kernel headers.
#ifndef O_TMPFILE
#define O_TMPFILE (020000000 | O_DIRECTORY)
#endif

#define KOVA_SYS_MONOTONIC CLOCK_MONOTONIC
#define KOVA_SYS_MAP_STACK MAP_STACK
#define KOVA_SYS_STAT_ATIME st_atim
#define KOVA_SYS_STAT_MTIME st_mtim
#define KOVA_SYS_STAT_CTIME st_ctim
#define KOVA_SYS_STAT(path, st) kova_disk_stat(path, st)
#define KOVA_SYS_REALPATH(path) kova_disk_realpath(path, NULL)
#define KOVA_SYS_CHMOD(path, mode) kova_disk_chmod(path, mode)
#define KOVA_SYS_SET_MTIME(path, times) kova_disk_utimensat(AT_FDCWD, path, times, 0)
// `openat`, not `open`, which in musl costs an `fcntl` after an `O_CLOEXEC` open (`io_syscalls.h`).
#define KOVA_SYS_OPEN(path, flags, mode) kova_disk_openat(AT_FDCWD, path, flags, mode)
#define KOVA_SYS_MKDIR(path, mode) kova_disk_mkdir(path, mode)
#define KOVA_SYS_SYMLINK(target, path) kova_disk_symlink(target, path)
#define KOVA_SYS_UNLINK(path) kova_disk_unlink(path)
#define KOVA_SYS_RENAME(from, to) kova_disk_rename(from, to)
#ifndef RENAME_NOREPLACE
#define RENAME_NOREPLACE 1
#endif
#define KOVA_SYS_RENAME_NOREPLACE(from_dir, from, to_dir, to) \
    ((int)syscall(SYS_renameat2, from_dir, from, to_dir, to, RENAME_NOREPLACE))
#define KOVA_SYS_ALT_STACK ((size_t)1 << 16)
#define KOVA_SYS_SIGNALS_IGNORED SIGCHLD, SIGCONT, SIGURG, SIGWINCH
#define KOVA_SYS_START() ((void)0)
#ifdef KOVA_LIBRARY
#define KOVA_SYS_STACK_LABEL __asm("__start_kova_stack")
#else
#define KOVA_SYS_STACK_SECTION "kova_stack"
#endif
// ELF's linker bounds of the section `kova_pc`.
#define KOVA_SYS_PC_START __start_kova_pc
#define KOVA_SYS_PC_STOP __stop_kova_pc
#define KOVA_SYS_PC_LABEL(bound)

#endif
