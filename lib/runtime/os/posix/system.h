// The POSIX headers whose names more than one file uses: threads (`pthread`) and memory (`mmap`),
// and the simulated world's signals, which `core/` still names too (`os/sys.h`); clocks,
// descriptors (`read`, `write`, `poll`, `close`), the file calls of `os/posix/` and `posix_spawn`'s types. Files outside `os/`
// include no system header but the C standard's: what they need of the OS comes from here and
// from the interface each OS directory supplies (`os/sys.h`). A file of `os/posix/` includes
// the further headers of its own subject.
#ifndef KOVA_POSIX_SYSTEM_H
#define KOVA_POSIX_SYSTEM_H

#include <dirent.h>
#include <fcntl.h>
#include <poll.h>
#include <pthread.h>
#include <sched.h>
#include <signal.h>
#include <spawn.h>
#include <sys/mman.h>
#include <sys/random.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <sys/uio.h>
#include <unistd.h>

#endif
