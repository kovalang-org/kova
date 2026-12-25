// The runtime's `core/`, with `object.c` around it, on a system that isn't POSIX, for
// `tools/runtime_layout.py`, which has Clang read it, making no code, for Windows on x86-64 and
// arm64 and for 32-bit and 64-bit WebAssembly.
// It reads each of their files, but no `os/` file besides the interface, `os/sys.h`, and `os/absent/`: a name of one
// system's in `core/` is an error there. What such a system has to give goes behind the interface.
//
// It gives `core/` no name but the runtime's own, those a system's `system.h` or an `arch/` file has: the check
// refuses any other here, as it would hide that `core/` uses one of a system's.

#define KOVA_INTERFACE_ONLY 1

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

// ── What a system's own `system.h` says ─────────────────────────────────────────────────────
#ifdef _WIN32
#include "os/windows/system.h"
#else
#define KOVA_SYS_LINUX_SIGNALS 1
#define KOVA_SYS_WINDOWS_PATHS 0
#define KOVA_SYS_STACK_SECTION ".kova"
#define KOVA_SYS_CAN_DENY 0
#endif

#include "object.c"

// ── The subjects such a system may lack ─────────────────────────────────────────────────────
// Last to first, against the order the conformance suite's build has, so none counts on another.
#include "os/absent/tty.h"
#include "os/absent/streams.h"
#include "os/absent/signal.h"
#include "os/absent/process.h"
#include "os/absent/print.h"
#include "os/absent/net.h"
#include "os/absent/files.h"

// ── What a sanitizer's build adds ───────────────────────────────────────────────────────────
#ifndef __wasm__
#include "core/native_asan.h"
// `core/core.h` defines these under ThreadSanitizer alone, which no system read here has.
#define KOVA_CALL_DEPTH_MAX 1u
extern unsigned kova_call_depth;
#include "core/native_tsan.h"
#endif
