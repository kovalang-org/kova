// The runtime's `core/` on a system that isn't POSIX, for `tools/runtime_layout.py`, which has Clang
// read it, making no code, for Windows on x86-64 and arm64 and for 32-bit and 64-bit WebAssembly.
// It includes `core/` files as `prelude.h` does, but no `os/` file besides the interface, so a
// name of one system's in them is an error there. Everything stood in for below is what still
// keeps `core/` from such a system: a change that takes a name out of `core/` takes it out of
// here, and one that readies another `core/` file includes it.

#define KOVA_RT static
#define KOVA_TRACE 1
#ifndef __has_feature
#define __has_feature(x) 0
#endif

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

// ── POSIX names `os/sys.h` still declares with ──────────────────────────────────────────────
#define pid_t int32_t
typedef struct kova_portable_file_actions posix_spawn_file_actions_t;
typedef struct kova_portable_thread *pthread_t;

// ── POSIX names `core/` still uses ──────────────────────────────────────────────────────────
// A thread's stack size.
typedef struct {
    size_t size;
} pthread_attr_t;
#define PTHREAD_CREATE_DETACHED 1
int pthread_attr_init(pthread_attr_t *attr);
int pthread_attr_setstacksize(pthread_attr_t *attr, size_t size);
int pthread_attr_setdetachstate(pthread_attr_t *attr, int state);
// The page's size.
#define _SC_PAGESIZE 1
long sysconf(int name);

#include "os/sys.h"
#include "core/diagnostic.h"

// ── The processor's part ────────────────────────────────────────────────────────────────────
#if defined(__x86_64__)
#include "arch/x86_64/find_byte.h"
#include "core/find.h"
#include "arch/x86_64/teddy.h"
#include "core/teddy.h"
#include "arch/x86_64/fault.h"
#include "arch/x86_64/cpu.h"
#elif defined(__aarch64__)
#include "arch/arm64/find_byte.h"
#include "core/find.h"
#include "arch/arm64/teddy.h"
#include "core/teddy.h"
#include "arch/arm64/fault.h"
#include "arch/arm64/cpu.h"
#elif defined(__wasm__)
// WebAssembly has no `arch/` files yet. It has no faults, so a trace never starts at one.
#define KOVA_FAULT_RETURN(ret, ip, f, fault, fp, floor, hi) ((void)(ip), (void)(f), (void)(floor))
uintptr_t kova_stack_pointer(void);
void kova_spin(void);
#define KOVA_TEDDY_WORDS 113
struct kova_teddy;
extern const uint8_t kova_find_rank[256];
size_t kova_find_byte(const uint8_t *items, size_t count, uint8_t b);
size_t kova_find_control(const uint8_t *items, size_t count, uint8_t a, uint8_t b);
size_t kova_find(const uint8_t *items, size_t count, const uint8_t *part, size_t n);
size_t kova_find_any(const uint8_t *items, size_t count, uint32_t wanted);
size_t kova_find_last_any(const uint8_t *items, size_t count, uint32_t wanted);
size_t kova_teddy_find(const struct kova_teddy *t, const uint8_t *items, size_t count, size_t from);
int kova_teddy_build(const uint8_t *lits, size_t bytes, uint8_t *table, size_t size);
#endif

#include "core/core.h"
#include "core/trace.h"
#include "core/futex.h"
