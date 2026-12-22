# mimalloc 2.2.7

`src/`, `include/` and `LICENSE` from [v2.2.7](https://github.com/microsoft/mimalloc/tree/v2.2.7), plus the Kova patches below. Source archive `https://codeload.github.com/microsoft/mimalloc/tar.gz/refs/tags/v2.2.7` SHA-256: `8e0ed89907a681276bff2e49e9a048b47ba51254ab60daf6b3c220acac456a95`.

The install builds `src/static.c` with the complete malloc override and upstream purge and transparent huge page defaults (as narrowed by the second patch) for the private static musl bundle. For macOS and host glibc system links it builds `src/static.c` as the runtime's private heap beside the C allocator (`lib/runtime/os/posix/heap.h`). It compiles hidden with `kova_names.h` first. `tools/heap_names.py` generates that header from the Linux and macOS objects, renaming each name into `kova__*` so a program's own C may link mimalloc too.

Each patch is applied to the tree; lines it adds are marked `Kova`.

## Patch: kept segments, touched spans first

`patches/kept-touched-first.patch`. An emptied segment stays with its thread (at most 1 + peak/8, ≤ 16) instead of going back to the arena, and a page is taken from a span touched since its last purge before an untouched one (a per-segment touched mask). Kept segments are released on a forced collect and at thread exit. Why: with stock 2.2.7 a program that frees a large structure and builds another (the scoreboard's `trees`) peaks at 64 MiB, because the new tree's pages come from untouched memory while the freed segments wait for their purge; patched it peaks at 34 MiB (32 MiB without huge pages), and a churn of 48–1024 KiB blocks drops from 0.16 s to 0.02 s, at no CPU cost elsewhere.

## Patch: huge pages only where they are 2 MiB

`patches/huge-pages-2mib-only.patch`. mimalloc asks for transparent huge pages on its segments (`madvise(MADV_HUGEPAGE)`). On aarch64 builds the request is skipped when the page size is above 4 KiB: there a PMD huge page is 32 MiB (16 KiB pages) or 512 MiB (64 KiB pages), so resident memory grows in those steps and a touched corner of a segment faults in 32 MiB. The page size is the one mimalloc reads once at start, so no allocation makes an extra system call. The page-size check compiles only for aarch64. In the private glibc heap, turning `allow_thp` off skips the heap's requests without changing the process's policy. In the static musl bundle, turning it off retains upstream behavior (disable transparent huge pages for the process and its children). Why: on 16 KiB-page arm64 Linux with THP `madvise`, a block grown by doubling to 4 MiB peaked at 32 MiB resident and one grown to 256 MiB at 324 MiB; with the patch 8 MiB and 260 MiB, as on 4 KiB pages (268 MiB with huge pages, which keep their request). On the same host the scoreboard's `trees`, `json` and Lox `trees` rows peak at 32, 189 and 83 MiB instead of 64, 218 and 128 MiB, with CPU time within ±3%.

On Linux with both `enabled` and `defrag` set to `madvise`, the request trades fewer page faults for a risk of synchronous memory compaction on a fault. For example, in a one-CPU x86-64 VM the release `json` benchmark spent 14 ms in the kernel when the guest's main allocation zone had free 2 MiB blocks at launch and 228 ms when it had none (64 compaction stalls). Skipping only `MADV_HUGEPAGE` took 109 and 117 ms respectively, with no stalls (one run each). A sparse heap can also pay for a whole 2 MiB page per thread that touches only a small part of one. When comparing heaps, check free blocks of order 9 and above in `/proc/buddyinfo` on 4 KiB kernels and changes in `compact_stall`, `thp_fault_alloc` and `thp_fault_fallback` in `/proc/vmstat` ([Linux THP counters](https://docs.kernel.org/admin-guide/mm/transhuge.html#monitoring-usage)). These counters cover the whole machine.

## Patch: initialize at first allocation

`patches/lazy-init.patch`. Only the static musl bundle enables `MI_KOVA_LAZY_INIT`. Its loader constructor records the initial thread, reserves the pthread cleanup key before C can fill the key table, and applies any process-wide THP opt-out before the program can fork. Entropy, OS probes, and the heap itself wait until an allocation.

`pthread_once` publishes setup on the existing empty-heap slow path. Upstream's early process-init flag cannot do that: it lets other callers through before setup finishes. A C constructor or a worker can allocate first. A worker that sets up the process then takes an ordinary heap so it can abandon its blocks on exit. Initialization cannot be interrupted by deferred cancellation, and diagnostics write to the stderr descriptor without taking a stdio lock. The allocation fast path is unchanged.

A single-threaded child can initialize its own heap after `fork` or inherit a ready one. In a signal handler or in the child of a multithreaded process before `exec`, POSIX still requires async-signal-safe calls; allocation is not one. The private heap beside glibc or libSystem keeps its eager setup.

## On a bump

Unpack the new release over `src/`, `include/` and `LICENSE` and commit it, `git apply` each patch from the repo root (fix the hunks whose context moved; on v2.5.4 one `heap.c` hunk of the first needs its single added call placed by hand), regenerate each patch file (`git diff` of the files it touches; the second touches only `src/prim/unix/prim.c`), run `tools/heap_names.py` (`test.py fast` checks the header), then run the `c-system-heap` and `static-heap-kept` native probes and the scoreboard rows. `static-heap-kept` builds this tree with `MI_DEBUG=3` and tests churn, cross-thread frees, thread exit and lazy startup. If upstream takes a change (offer it to `dev2`), drop its patch.
