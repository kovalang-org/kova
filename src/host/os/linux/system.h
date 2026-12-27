// Linux' own headers, and what `os/posix/sys.h` asks of them.
#if !defined(__x86_64__) && !defined(__aarch64__)
// Its machine's number, system call filter and include tracer are each for one of the two.
#error "the compiler runs on x86-64 and arm64 Linux"
#endif

#define _GNU_SOURCE
#include <features.h>

#include <linux/audit.h>
#include <linux/filter.h>
#include <linux/fs.h>
#include <sys/ioctl.h>
#include <sched.h>
#include <linux/magic.h>
#include <sys/vfs.h>
#include <linux/seccomp.h>
#include <sys/prctl.h>
#include <sys/syscall.h>
#include <semaphore.h>
#include <sys/ptrace.h>
#include <sys/uio.h>
#ifdef __GLIBC__
#include <malloc.h>
#endif

#define KOVA_HOST_FD_DIR "/proc/self/fd"
#define KOVA_HOST_LOOK O_PATH
#define KOVA_HOST_SINCE_BOOT CLOCK_BOOTTIME
