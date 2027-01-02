# mimalloc 2.2.7

`src/`, `include/` and `LICENSE` from [v2.2.7](https://github.com/microsoft/mimalloc/tree/v2.2.7), plus the Kova patches below. Source archive `https://codeload.github.com/microsoft/mimalloc/tar.gz/refs/tags/v2.2.7` SHA-256: `8e0ed89907a681276bff2e49e9a048b47ba51254ab60daf6b3c220acac456a95`.

The install builds `src/static.c` with the complete malloc override and upstream purge and transparent huge page defaults (as changed by the patches below) for the private static musl bundle. For macOS and host glibc system links it builds `src/static.c` as the runtime's private heap beside the C allocator (`lib/runtime/os/posix/heap.h`). It compiles hidden with `kova_names.h` first. `tools/build_windows.py` builds the same private heap for Windows. `tools/heap_names.py` generates that header from the Linux, Windows and macOS objects, renaming each name into `kova__*` so a program's own C may link mimalloc too.

Each patch is applied to the tree; lines it adds are marked `Kova`.

## Patch: kept segments, touched spans first

`patches/kept-touched-first.patch`. An emptied segment stays with its thread (at most 1 + peak/8, ≤ 16) instead of going back to the arena, and a page is taken from a span touched since its last purge before an untouched one (a per-segment touched mask). Kept segments are released on a forced collect and at thread exit. Why: with stock 2.2.7 a program that frees a large structure and builds another (the scoreboard's `trees`) peaks at 64 MiB, because the new tree's pages come from untouched memory while the freed segments wait for their purge; patched it peaks at 34 MiB (32 MiB without huge pages), and a churn of 48–1024 KiB blocks drops from 0.16 s to 0.02 s, at no CPU cost elsewhere.

## Patch: huge pages only where they are 2 MiB

`patches/huge-pages-2mib-only.patch`. mimalloc asks for transparent huge pages on its segments (`madvise(MADV_HUGEPAGE)`). On aarch64 builds the request is skipped when the page size is above 4 KiB: there a PMD huge page is 32 MiB (16 KiB pages) or 512 MiB (64 KiB pages), so resident memory grows in those steps and a touched corner of a segment faults in 32 MiB. The page size is the one mimalloc reads once at start, so no allocation makes an extra system call. The page-size check compiles only for aarch64. In the private glibc heap, turning `allow_thp` off skips the heap's requests without changing the process's policy. In the static musl bundle, turning it off retains upstream behavior (disable transparent huge pages for the process and its children). Why: on 16 KiB-page arm64 Linux with THP `madvise`, a block grown by doubling to 4 MiB peaked at 32 MiB resident and one grown to 256 MiB at 324 MiB; with the patch 8 MiB and 260 MiB, as on 4 KiB pages (268 MiB with huge pages, which keep their request). On the same host the scoreboard's `trees`, `json` and Lox `trees` rows peak at 32, 189 and 83 MiB instead of 64, 218 and 128 MiB, with CPU time within ±3%.

On Linux with both `enabled` and `defrag` set to `madvise`, an unconditional request trades fewer page faults for a risk of synchronous memory compaction on a fault. For example, in a one-CPU x86-64 VM the release `json` benchmark spent 14 ms in the kernel when the guest's main allocation zone had free 2 MiB blocks at launch and 228 ms when it had none (64 compaction stalls). Skipping only `MADV_HUGEPAGE` took 109 and 117 ms respectively, with no stalls (one run each). A sparse heap can also pay for a whole 2 MiB page per thread that touches only a small part of one. When comparing heaps, check free blocks of order 9 and above in `/proc/buddyinfo` on 4 KiB kernels and changes in `compact_stall`, `thp_fault_alloc` and `thp_fault_fallback` in `/proc/vmstat` ([Linux THP counters](https://docs.kernel.org/admin-guide/mm/transhuge.html#monitoring-usage)). These counters cover the whole machine.

## Patch: initialize at first allocation

`patches/lazy-init.patch`. Only the static musl bundle enables `MI_KOVA_LAZY_INIT`. Its loader constructor records the initial thread, reserves the pthread cleanup key before C can fill the key table, and applies any process-wide THP opt-out before the program can fork. Entropy, OS probes, and the heap itself wait until an allocation.

`pthread_once` publishes setup on the existing empty-heap slow path. Upstream's early process-init flag cannot do that: it lets other callers through before setup finishes. A C constructor or a worker can allocate first. A worker that sets up the process then takes an ordinary heap so it can abandon its blocks on exit. Initialization cannot be interrupted by deferred cancellation, and diagnostics write to the stderr descriptor without taking a stdio lock. The allocation fast path is unchanged.

A single-threaded child can initialize its own heap after `fork` or inherit a ready one. In a signal handler or in the child of a multithreaded process before `exec`, POSIX still requires async-signal-safe calls; allocation is not one. The private heap beside glibc or libSystem keeps its eager setup.

## Patch: huge pages as they are free

`patches/huge-pages-as-free.patch`. Applies after the ones above. On Linux `allow_thp` defaults to 2: instead of asking for a whole arena at once, the heap counts the free 2 MiB blocks in `/proc/buddyinfo` before it first touches each 8 MiB step of a segment, or a segment of its own for a large block, and asks for that part only, leaving 64 blocks free. It never asks for a segment's first 2 MiB. A whole 2 MiB block returned to the system gets a new decision on reuse, with `MADV_NOHUGEPAGE` where none are free or the heap is sparse. 1 is upstream's behaviour, 0 never asks. Why and what it costs: [design/compiler/build.md](../../design/compiler/build.md). `mi_segment_thp_span` runs once per page of the heap, not per allocation. The thread that grows the heap opens, reads and closes the file by system call, close-on-exec and with `errno` kept: the C library's `open` is a cancellation point. x86's `DMA` zone, 16 MiB for old devices, isn't counted; on aarch64 that zone is ordinary memory below 4 GiB, and is. Test: the `compiler-huge-pages` probe.

## Patch: a cheap start and exit

`patches/cheap-start.patch`. Applies after the ones above. A program's first allocation sets the heap up, so nearly every program pays for it, and most are gone in under a millisecond.

- Options: upstream searches the whole environment once or twice for each of its options, 100 k instructions with 45 variables. One look for a variable that starts with `mim` comes first, and without one every option keeps its default. In the static musl bundle that look is at the first allocation, so a program may change its environment until then; the constructor settles only `allow_thp`. The options themselves still work: the compiler sets some for its own heap, and `MIMALLOC_ALLOW_THP` is documented.
- NUMA nodes: not counted until an arena is reserved on one, which only `MIMALLOC_RESERVE_HUGE_OS_PAGES` does. Any other arena serves every node alike.
- The statistics' clock starts only if a report was asked for. Reading it costs three page faults in a static program. Without one, `mi_process_info`'s elapsed time means nothing.
- Exit: not a patch but upstream's `MI_SKIP_COLLECT_ON_EXIT`, no purge. The static musl bundle and macOS's archives for programs set it, as the system takes a process's memory back whole. A library's heap doesn't: its host can unload it. Nor does glibc's private heap, one object for programs and libraries.

Kept: `sysinfo` and deleting the pthread key at exit, which cost under 1 µs together. `/proc/sys/vm/overcommit_memory` is read at the first allocation. Where it is 2, the kernel counts writable memory as used when it is mapped, and the first 1 GiB arena must be reserved without access and opened piece by piece.

## Patch: Windows

`patches/windows.patch`. Applies after `cheap-start.patch`; it touches only `src/prim/windows/prim.c`. It gives Windows the two functions the patches above add for each system: the look for a variable that starts with `mim`, and the request for huge pages, which does nothing there. mimalloc finds out that a thread ended from two functions in the table the loader calls (`.CRT$XLB` and `.CRT$XLY`), and tells the linker to keep them by name; the patch tells it the names `kova_names.h` gives them, or a program's own mimalloc would clash with them. `tools/build_windows.py --check` looks for both entries in the object and, in order, in a linked image.

## Patch: a small first segment on Windows

`patches/windows-first-segment.patch`. Applies after `windows.patch`. Windows counts committed memory against the machine's limit (its memory and page files) whether or not it was touched. mimalloc commits a thread's first segment as it fills if other threads have a heap, but a lone main thread's as a whole, so a program that held 1 MiB had 33 MiB committed. On Windows the main thread's first segment now grows like any other thread's, and that program has 2.1–2.3 MiB. Later segments still request a full commit. Linux with `vm.overcommit_memory=2` keeps upstream's behaviour.

On the first fill of fresh memory, Windows rounds the end of a commit up to a 256 KiB boundary. The segment header is committed separately before registration. Reuse and pending purges keep 64 KiB granularity, so reusing one page cannot cancel a neighbour's purge. A failed commit returns no page rather than trying to get another segment for the same span.

In a comparison of commit sizes on Windows x86-64 and arm64, filling 16 MiB with 64-byte blocks took 3.9–4.9% more wall time than before with 64 KiB steps (up to 5.2% more cycles), and 0.4–2.6% more wall time with 256 KiB. Steps of 1 MiB saved at most another 0.6 percentage points of wall time, and 16 threads then had about 15% more committed than before. `MI_COMMIT_SIZE`, by which purged and touched memory is tracked, stays at 64 KiB. Test: `tools/windows_check.c` reads what the first 1 MiB block adds to the process's commit charge.

## Patch: delayed arena purge

`patches/arena-purge.patch`. A normal collection must skip a future deadline, not one that has passed. Keep the global timer running if an arena purged pages or still has a future deadline. Otherwise a later collection can miss that work. This does not add a background timer: idle programs can still retain memory until the heap runs again.

Backported from upstream `dev2`: [deadline comparison](https://github.com/microsoft/mimalloc/commit/acd6f6ced8e1), [pending arenas](https://github.com/microsoft/mimalloc/commit/4e50cec3eeee) and the [typed zero for Android](https://github.com/microsoft/mimalloc/commit/482a055bd356) in the same code.

## Patch: check purge deadlines during reuse

`patches/kept-purge.patch`. Repeated large allocations can reuse a kept segment without returning a segment to the arena. That bypasses the usual arena purge check, and 10,000 slow-path allocations (the default interval between heap collections) can be tens of GiB of work. Check the arena deadline at the existing maintenance interval of 100 slow-path allocations. When due, run a normal heap collection so retired pages can also release their segments. This can walk live pages sooner but never forces a purge. `static-heap-kept` checks resident memory after freeing 192 MiB and reusing a small part.

## Patch: a fresh delay after reuse

`patches/arena-reuse.patch`. An arena groups frees under one deadline, by default 100 ms after its first free. Reusing all pending blocks cancels the work but leaves that deadline behind. Give the next group a fresh delay in that case only: otherwise even bursts 25 ms apart lose their pages every 100 ms. The timer is still per arena, not per block. Reusing only some blocks does not postpone older work. Arm the timers after making the blocks available and clear the shared timer before scanning, so a concurrent free can schedule another scan.

## Where large blocks stop being reused

On 64-bit builds, a block over 16 MiB gets its own segment. It can still be reused through the arena. Just above 60 MiB, `page.c` rounds an ordinary allocation up to 64 MiB, and `segment.c` adds metadata, so it needs three 32 MiB arena blocks.

For more than two blocks, `bitmap.c` starts by checking the high end of a bitmap word. In a 1 GiB arena the high 32 bits are marked unavailable. A fresh arena of that size therefore fails the search too, and the heap maps the block separately and unmaps it on free. After eight arenas, `arena.c` doubles the reservation and a full word becomes available.

Starting at 2 GiB avoids those misses but changes what a sleeping program keeps. After one 64 MiB allocation, fill and free, a Linux program held 64 MiB more anonymous memory even after the 100 ms arena delay. The heap checks the deadline only when it runs again. Check both a short loop and a single allocation followed by sleep when changing the search or reservation size.

## Patch: is this allocation already zero?

`patches/fresh-zero.patch`. `kova__mi_fresh_zero` is for a successful ordinary `malloc` of at least 64 KiB, on the allocating thread, before the first use. It is **not** a property of a live block. A page may still have untouched free blocks after its live ones have been written. Never ask about an old allocation, a pointer inside one, an aligned allocation or the result of growing an existing block.

- `alloc.c` pops `page->free`. If `free_is_zero` is true the only nonzero bytes it can return are the free-list link. Clear that word as `_mi_page_malloc_zero` does. In debug, guarded, padded or tracked builds we decline instead: allocation itself can write the block, move its start or mark the bytes undefined.
- `page.c` sets the bit at page initialization. Local and cross-thread returns go to separate lists. Only the allocating thread folds them into `free`, clearing the bit when it does. Moving a page to the full queue after the pop may collect frees, losing the proof but never gaining it. The new live block keeps the page from being reinitialized. A huge allocation has its own page and the same pop.
- `segment.c` takes the initial proof from `memid.initially_zero` and revokes it for future pages when it clears any page, even on a kept segment. `arena.c` claims the dirty bits for the whole range: a single previously used block rules out that proof. Fresh anonymous mappings start zero. Neither the touched mask nor a purge proves zero. In `prim/unix/prim.c` recommit reports **false**, including after Linux `MADV_DONTNEED` and macOS `MADV_FREE_REUSABLE` or its `MADV_DONTNEED` fallback. A reset with `MADV_FREE` can leave old bytes readable too.

On a negative answer the caller writes just the live bytes. `mi_zalloc` would also write the size class's unused tail. Recheck these transitions and run the `static-heap-kept` probe on an allocator update.

## Patch: a huge page only for a heap that fills it

`patches/filled-first.patch`. Applies after the ones above. A few size classes can reach past a segment's first 2 MiB with only 300 KiB in use: each class above 8 KiB through 64 KiB reserves 512 KiB. Skipping the first 8 MiB by address instead makes a program that fills 8 MiB take 4.2 ms instead of 1.9.

If the next request would start at 2, 4 or 6 MiB, `mi_segment_thp_span` requires at least 1, 2 or 3 MiB respectively. It walks the segment's spans, counting initialized blocks (`capacity`, including free blocks) on allocated pages. The incoming span has no initialized blocks yet; it counts whole only above 512 KiB. The walk stops at the threshold or the end of the segment.

Below the threshold only the 2 MiB blocks covered by this span are passed over, without reading `/proc/buddyinfo`. Like a request, that decision lasts until purge. Otherwise churn could repeat the walk on every allocation, then ask after the block already has small pages. Purge leaves the mapping's advice intact, so sparse reuse cancels an earlier request. Tests: `compiler-huge-pages` and `static-heap-kept`.

## On a bump

Unpack the new release over `src/`, `include/` and `LICENSE` and commit it, `git apply` each patch from the repo root, `kept-touched-first.patch`, `huge-pages-2mib-only.patch`, `lazy-init.patch`, `huge-pages-as-free.patch`, `cheap-start.patch`, `windows.patch`, `windows-first-segment.patch`, `arena-purge.patch`, `kept-purge.patch`, `arena-reuse.patch`, `fresh-zero.patch` and `filled-first.patch` (fix the hunks whose context moved; on v2.5.4 one `heap.c` hunk of `kept-touched-first.patch` needs its single added call placed by hand), regenerate each patch file (`git diff` of the files it touches), run `tools/heap_names.py` (`test.py fast` checks the header), then run the `c-system-heap` and `static-heap-kept` native probes and the scoreboard rows. `static-heap-kept` builds this tree with `MI_DEBUG=3` and tests delayed purge, churn, cross-thread frees, thread exit and lazy startup. If upstream takes a change (offer it to `dev2`), drop its patch.
