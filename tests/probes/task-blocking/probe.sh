#!/usr/bin/env bash
# requires: kova-threads
# needs: clang
# The blocked wrapper returns only after a sibling fails and another sees the
# cancellation. With one epoll worker this requires the caller to park.
set -euo pipefail
kova=$(realpath "$1")
scratch=$(mktemp -d "${TMPDIR:-/var/tmp}/kova-blocking-task.XXXXXXXX")
trap 'rm -rf "$scratch"' EXIT
cat >"$scratch/c.h" <<'C'
#include <errno.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <time.h>
static _Thread_local int invoking;
static _Atomic int entered, ready, released;
static inline void mark_invoker(void) { invoking = 1; errno = ERANGE; }
static inline int auto_hop(void) { return getenv("KOVA_PROBE_HOP") != NULL; }
static inline int can_cancel(void) { return atomic_load(&entered) && atomic_load(&ready); }
static inline void mark_ready(void) { atomic_store(&ready, 1); }
static inline void release_call(void) { atomic_store(&released, 1); }
static inline int call_c(int (*callback)(void)) { return callback(); }
static inline int run_c(int mode, int (*callback)(void)) {
    // Mode 1 runs in a task, mode 0 on a group owner, and -1 outside a group.
    int hop = mode >= 0 && auto_hop();
    if (invoking != !hop || errno != ERANGE) return 0;
    if (mode == 1) {
        atomic_store(&entered, 1);
        const struct timespec tick = {0, 1000000};
        for (int i = 0; !atomic_load(&released) && i != 5000; ++i) nanosleep(&tick, NULL);
        if (!atomic_load(&released)) return 0;
    }
    errno = EDOM;
    return callback() == !hop && errno == EDOM;
}
static inline int resumed(void) { return invoking && errno == EDOM; }
static inline int on_invoker(void) { return invoking; }
struct fp80 { long double value; };
static inline struct fp80 fp80_result(int mode) {
    int hop = mode >= 0 && auto_hop();
    return (struct fp80){invoking == !hop ? 0x1.0000000000000002p0L : 0};
}
static inline int fp80_ok(struct fp80 v) { return v.value == 0x1.0000000000000002p0L; }
C
mkdir -p "$scratch/src"
printf 'name = "task_blocking"\nversion = "0.1.0"\n' >"$scratch/kova.toml"
cat >"$scratch/src/fp80.kova" <<'KOVA'
import c

// C returns this in ST(0); the blocking Kova entry returns it indirectly.
#c(blocks)
fn blocking_fp80(mode: i32) c::struct_fp80 {
    return c::fp80_result(mode)
}

#c(never_blocks)
fn fp80_ok(mode: i32) bool {
    return c::fp80_ok(blocking_fp80(mode)) != 0
}
KOVA
cat >"$scratch/src/main.kova" <<'KOVA'
import c
import std
import std::time

enum Failure implements std::Error, std::Equality {
    Bad,
    Expected,
    Cancel,
}

#c(never_blocks)
fn can_cancel() bool {
    return c::can_cancel() != 0
}

#c(never_blocks)
fn mark_ready() {
    c::mark_ready()
}

#c(never_blocks)
fn release_call() {
    c::release_call()
}

fn cancel_when_entered(io: std::Io) !Failure {
    for !can_cancel() {
        if time::sleep(1ms, io).error != null {
            return Failure.Bad
        }
    }
    return Failure.Cancel
}

fn release_after_cancel(io: std::Io) {
    mark_ready()
    if time::sleep(10s, io).error != std::IoError.Cancelled {
        panic("the group did not cancel its tasks")
    }
    release_call()
}

#c(blocks)
fn answer(mode: i32, a: i32, b: i32, c0: i32, d: i32, e: i32, f: i32, x: f64, text: own String) String!Failure {
    if c::run_c(mode, direct_entry) == 0 || a + b + c0 + d + e + f != 21 || x != 0.5 {
        return Failure.Bad
    }
    if mode == 1 {
        return Failure.Expected
    }
    return text
}

#c(blocks)
export fn direct_entry() i32 {
    return c::on_invoker()
}

#c(never_blocks)
fn run(mode: i32) String!Failure {
    let text = "worker".clone()
    c::mark_invoker()
    if c::call_c(direct_entry) != 1 {
        return Failure.Bad
    }
    let result = answer(mode, 1, 2, 3, 4, 5, 6, 0.5, own text)
    if c::resumed() == 0 || !fp80_ok(mode) {
        return Failure.Bad
    }
    if result.error != null {
        return result.error
    }
    return result
}

fn stopped_task(io: std::Io) {
    let result = run(1)
    if result.error != Failure.Expected || !io.cancelled() || time::sleep(1s, io).error != std::IoError.Cancelled {
        panic("the blocking call must complete before the task sees cancellation at its next wait")
    }
}

fn batch(io: std::Io) !Failure {
    taskgroup (io) {
        if (try run(0)) != "worker" {
            return Failure.Bad
        }
        spawn stopped_task(io)
        spawn release_after_cancel(io)
        try spawn cancel_when_entered(io)
    }
}

fn main(io: std::Io) u8 {
    let outside = run(-1)
    if outside.error != null || outside != "worker" || batch(io).error != Failure.Cancel {
        return 1
    }
    return 0
}
KOVA
# Pin the ordinary, checking-heap and ASan runs to one dispatcher.
# TSan selects Clang itself and uses the runtime's default worker count. The count reaches
# the runtime only if the build compiles it from source, not the install's object.
export CC='clang -DKOVA_INTERNAL_IO_WORKERS=1 -Qunused-arguments'
export KOVA_INTERNAL_RUNTIME_SOURCE=1
env -u KOVA_PROBE_HOP "${kova%/*}/kova-threads" run "$scratch"
if [[ $(uname -s) == Darwin ]]; then
    # macOS's runtime has the thread backend alone, whose blocking calls run where
    # they are made, and no sanitizer is built for it.
    env -u KOVA_PROBE_HOP "$kova" run "$scratch"
    env -u KOVA_PROBE_HOP "$kova" run --release --internal-checked-heap "$scratch"
    exit 0
fi
KOVA_PROBE_HOP=1 "$kova" run "$scratch"
KOVA_PROBE_HOP=1 "$kova" run --release --internal-checked-heap "$scratch"
KOVA_PROBE_HOP=1 "$kova" run --release --sanitize "$scratch"
KOVA_PROBE_HOP=1 "$kova" run --release --sanitize=thread "$scratch"
