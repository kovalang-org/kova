// The system calls behind `host/*.kova`, and the parts that must run where Kova code can't:
// before the runtime starts (the launch state), in a signal handler (the signal scope), and
// the macOS parent guard. Each function is one step; the order and the policy are Kova's.
//
// One translation unit on every system, each path from this directory. `core/` is the same on every
// system, `os/` what differs: `os/sys.h` says what a system supplies, `os/posix/` is what Linux and
// macOS share, `os/absent/` the answers of a system that lacks a subject. This file alone picks a
// system's files, by the compiler's predefined macros, so a cross build has those of its target.
// A new system adds its two lists, around `core/`'s, and changes neither another's nor `core/`. Windows' has the runtime's
// files for its text, paths and handles in it, so what those know is written once.

// ── What declares the system ────────────────────────────────────────────────────────────────
#if defined(__linux__)
#include "os/linux/system.h"
#include "os/posix/system.h"
#elif defined(__APPLE__)
#include "os/darwin/system.h"
#include "os/posix/system.h"
#elif defined(_WIN32) && !defined(KOVA_INTERFACE_ONLY)
#include "../../lib/runtime/os/windows/system.h"
#include "os/windows/system.h"
#include "../../lib/runtime/os/windows/failure.h"
#include "../../lib/runtime/os/windows/text.h"
#include "../../lib/runtime/os/windows/console.h"
#include "../../lib/runtime/os/windows/paths.h"
#include "../../lib/runtime/os/windows/access.h"
#include "../../lib/runtime/os/windows/handles.h"
#include "../../lib/runtime/os/windows/start.h"
#elif !defined(KOVA_INTERFACE_ONLY)
// Without a system, `core/` is read against the interface alone (tools/runtime_layout.py).
#error "the compiler has no src/host/os/ files for this system"
#endif
#include "host.h"
#include "os/sys.h"

// ── The same on every system ────────────────────────────────────────────────────────────────
#include "core/launch.h"
#include "core/errno.h"
#include "core/stack.h"
#include "core/crash.h"

// ── What implements the system ──────────────────────────────────────────────────────────────
#if defined(__linux__)
#include "os/posix/sys.h"
#include "os/linux/heap.h"
#include "os/linux/load.h"
#include "os/linux/launch.h"
#include "os/posix/launch.h"
#include "os/absent/guard.h"
#include "os/posix/files.h"
#include "os/linux/spawn.h"
#include "os/posix/spawn.h"
#include "os/linux/children.h"
#include "os/posix/children.h"
#include "os/posix/signals.h"
#include "os/posix/report.h"
#include "os/posix/settings.h"
#include "os/posix/stack.h"
#include "os/posix/crash.h"
#include "os/linux/sys.h"
#include "os/linux/include_trace.h"
#include "os/absent/crash_note.h"
#elif defined(__APPLE__)
#include "os/posix/sys.h"
#include "os/darwin/launch.h"
#include "os/posix/launch.h"
#include "os/darwin/guard.h"
#include "os/posix/files.h"
#include "os/darwin/spawn.h"
#include "os/posix/spawn.h"
#include "os/darwin/children.h"
#include "os/posix/children.h"
#include "os/posix/signals.h"
#include "os/posix/report.h"
#include "os/posix/settings.h"
#include "os/posix/stack.h"
#include "os/posix/crash.h"
#include "os/darwin/sys.h"
#include "os/darwin/load.h"
#include "os/absent/orphans.h"
#include "os/absent/linux.h"
#include "os/absent/include_trace.h"
#include "os/darwin/crash_note.h"
#elif defined(_WIN32) && !defined(KOVA_INTERFACE_ONLY)
#include "os/windows/errors.h"
#include "os/windows/launch.h"
#include "os/absent/guard.h"
#include "os/windows/files.h"
#include "os/windows/signals.h"
#include "os/windows/pipes.h"
#include "os/windows/children.h"
#include "os/windows/report.h"
#include "os/windows/settings.h"
#include "os/windows/stack.h"
#include "os/windows/crash.h"
#include "os/windows/sys.h"
#include "os/windows/load.h"
#include "os/absent/linux.h"
#include "os/absent/include_trace.h"
#include "os/absent/crash_note.h"
#endif
