// The hosted helper's system calls and its calls into what it loaded (`hosted.h`).
//
// One translation unit on every system, laid out as `../host/host.c`: `core/` is the same on every
// system, `os/sys.h` says what a system supplies, and this file alone picks a system's files.

// ── What declares the system ────────────────────────────────────────────────────────────────
#if defined(__linux__)
#include "os/linux/system.h"
#include "os/posix/system.h"
#elif defined(__APPLE__)
#include "os/darwin/system.h"
#include "os/posix/system.h"
#elif defined(_WIN32) && !defined(KOVA_INTERFACE_ONLY)
#include "os/windows/system.h"
#elif !defined(KOVA_INTERFACE_ONLY)
// Without a system, `core/` is read against the interface alone (tools/runtime_layout.py).
#error "the compiler has no src/hosted/os/ files for this system"
#endif
#include "hosted.h"
#include "../host/host.h"
#include "os/sys.h"

// ── The same on every system ────────────────────────────────────────────────────────────────
#include "core/code.h"
#include "core/enter.h"

// ── What implements the system ──────────────────────────────────────────────────────────────
#if defined(__linux__)
#include "os/posix/sys.h"
#include "os/linux/pages.h"
#include "os/posix/pages.h"
#include "os/posix/library.h"
#include "os/linux/code.h"
#include "os/posix/process.h"
#include "os/linux/sys.h"
#include "os/posix/fork.h"
#elif defined(__APPLE__)
#include "os/posix/sys.h"
#include "os/darwin/jit_retry.h"
#include "os/darwin/pages.h"
#include "os/posix/pages.h"
#include "os/posix/library.h"
#include "os/darwin/code.h"
#include "os/posix/process.h"
#include "os/darwin/sys.h"
#include "os/posix/fork.h"
#elif defined(_WIN32) && !defined(KOVA_INTERFACE_ONLY)
#include "os/windows/sys.h"
#endif
