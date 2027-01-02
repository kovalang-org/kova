// macOS's own headers, and what `os/posix/sys.h` asks of them.

#include <libproc.h>
#include <mach-o/loader.h>
#include <mach/mach.h>
#include <mach/ndr.h>
#include <dlfcn.h>
#include <stdarg.h>
#include <sys/event.h>
#include <sys/mount.h>
#include <sys/proc_info.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <sys/xattr.h>

#define KOVA_HOST_QUARANTINE "com.apple.quarantine"

#define KOVA_HOST_FD_DIR "/dev/fd"
#define KOVA_HOST_LOOK O_EVTONLY
#define KOVA_HOST_SINCE_BOOT CLOCK_MONOTONIC
// `struct stat`'s times under POSIX's names.
#define st_mtim st_mtimespec
#define st_ctim st_ctimespec
