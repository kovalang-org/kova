// The runtime's `core/` on a system that isn't POSIX, for `tools/runtime_layout.py`, which has Clang
// read it, making no code, for Windows on x86-64 and arm64 and for 32-bit and 64-bit WebAssembly.
// It reads every `core/` file, but no `os/` file besides the interface, `os/sys.h`, and `os/absent/`: a name of one
// system's in `core/` is an error there. What such a system has to give goes behind the interface.
//
// The exceptions are the names below that `core/` still uses, grouped by what they are of. Each is a
// macro, as Clang says which macros of this file nothing uses: the check refuses one that no reading
// uses any more, so a change that takes a name out of `core/` takes it out of here too.

#define KOVA_INTERFACE_ONLY 1
#define KOVA_RT static
#define KOVA_RUNTIME_HEAPS 1

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

// ── Exceptions: threads ─────────────────────────────────────────────────────────────────────
// Starting and joining one, its stack's size and its number, how many the machine runs at once, and
// the checking heap's lock.
#define pid_t int32_t
#define pthread_t struct portable_thread *
#define pthread_attr_t struct portable_attr
#define pthread_mutex_t struct portable_mutex
#define pthread_cond_t struct portable_cond
#define PTHREAD_CREATE_DETACHED 1
#define PTHREAD_MUTEX_INITIALIZER {0}
#define PTHREAD_COND_INITIALIZER {0}
#define _SC_NPROCESSORS_ONLN 2
#define EBUSY 16
#define ENOTSUP 129
#define pthread_create portable_create
#define pthread_join portable_join
#define pthread_self portable_self
#define pthread_equal portable_equal
#define pthread_attr_init portable_attr_init
#define pthread_attr_destroy portable_attr_destroy
#define pthread_attr_setstacksize portable_attr_stack
#define pthread_attr_setdetachstate portable_attr_detach
#define pthread_mutex_lock portable_mutex_lock
#define pthread_mutex_unlock portable_mutex_unlock
#define pthread_cond_wait portable_cond_wait
#define pthread_cond_signal portable_cond_signal
struct portable_thread;
struct portable_attr { int is; };
struct portable_mutex { int is; };
struct portable_cond { int is; };
int portable_create(struct portable_thread **, const struct portable_attr *, void *(*)(void *), void *);
int portable_join(struct portable_thread *, void **);
struct portable_thread *portable_self(void);
int portable_equal(const struct portable_thread *, const struct portable_thread *);
int portable_attr_init(struct portable_attr *);
int portable_attr_destroy(struct portable_attr *);
int portable_attr_stack(struct portable_attr *, size_t);
int portable_attr_detach(struct portable_attr *, int);
int portable_mutex_lock(struct portable_mutex *);
int portable_mutex_unlock(struct portable_mutex *);
int portable_cond_wait(struct portable_cond *, struct portable_mutex *);
int portable_cond_signal(struct portable_cond *);

// ── Exceptions: memory and the page's size ──────────────────────────────────────────────────
// The checking heap's mappings and guard pages, and aligned blocks.
#define _SC_PAGESIZE 1
#define sysconf portable_sysconf
#define PROT_NONE 0
#define PROT_READ 1
#define PROT_WRITE 2
#define MAP_PRIVATE 1
#define MAP_ANONYMOUS 2
#define MAP_FAILED ((void *)-1)
#define MADV_DONTNEED 1
#define mmap portable_mmap
#define munmap portable_munmap
#define mprotect portable_mprotect
#define madvise portable_madvise
#define posix_memalign portable_memalign
long portable_sysconf(int);
void *portable_mmap(void *, size_t, int, int, int, int64_t);
int portable_munmap(void *, size_t);
int portable_mprotect(void *, size_t, int);
int portable_madvise(void *, size_t, int);
int portable_memalign(void **, size_t, size_t);

// ── What a system's own `system.h` says ─────────────────────────────────────────────────────
#define KOVA_SYS_LINUX_SIGNALS 1

// ── The processor's part ────────────────────────────────────────────────────────────────────
#ifdef __wasm__
// WebAssembly has no `arch/` files yet. It has no faults, so a trace never starts at one.
#define KOVA_FAULT_RETURN(ret, ip, f, fault, fp, floor, hi) ((void)(ip), (void)(f), (void)(floor))
#define KOVA_COMPARE_LANE_BITS 1
struct kova_teddy;
uintptr_t kova_stack_pointer(void);
void kova_spin(void);
void kova_clock_after_stores(void);
uint64_t kova_compare_16(const uint8_t *a, const uint8_t *b);
int kova_compare_64(const uint8_t *a, const uint8_t *b);
int kova_fill_fast(uint8_t *d, uint8_t byte, size_t n);
int kova_teddy_runs(void);
size_t kova_teddy_scan(const struct kova_teddy *t, const uint8_t *masks, size_t m, const uint8_t *items, size_t *at, size_t end, size_t count);
#endif

#include "prelude.h"
#include "core/aligned_heap.h"
#ifdef KOVA_TRACE
#include "core/trace.h"
#endif
#include "core/checked_heap_roots.h"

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
