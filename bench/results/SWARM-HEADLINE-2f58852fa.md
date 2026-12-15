# Many agents on one repository: Kova, Rust and Go

**Date:** 2026-12-10 · **Benchmark checkout:** `2f58852fa23e` · **Compiler:** `2f58852fa` (ReleaseFast) · **Host:** AMD Ryzen 5 8600G w/ Radeon 760M Graphics, 12 logical CPUs · **Run time:** 47 minutes.

K agents work on one git repository at once, each on its own task in its own worktree. A task adds a git worktree of the repository, whose main checkout is already built; runs the program's tests; makes 20 edits, each followed by the tests alone, with no build; and ends with one release build, its only build of an executable. The program is generated, the same in each language: 51,449 lines of Kova (52,046 of Rust, 52,658 of Go) and 501 tests, standard library only. Each task's 20 edits are 12 to bodies of leaf modules, 4 to bodies of the core module every module imports and 4 that change a core function's signature with its callers, shuffled per task; every lane gets the same tasks. Go and Rust run their default commands (`go test ./...`, `cargo test`, then `go build`, `cargo build --release`); a row marked tuned changes one setting a Go or Rust user might.

This run, 1 round: the 50k program: Kova, Rust and Go with 1, 4 and 16 tasks at once and Go `-trimpath` with 16 tasks at once; ape: Kova, Rust and Go with 16 tasks at once.

## 16 tasks at once

Every lane, 16 tasks at once on the generated program; ratios against Kova.

| Lane | Wall to last task s | Tasks/hour | Total CPU s | Group peak MiB | Group peak process memory MiB | Disk per worktree MiB | Machine-level disk MiB |
| --- | --- | --- | --- | --- | --- | --- | --- |
| Kova | 24.8 | 2,320 | 290 | 2,710 | 2,660 | 7.02 | 1.25 |
| Rust | 67.4 · 2.7× | 855 · 0.37× | 775 · 2.7× | 5,420 · 2.0× | 4,850 · 1.8× | 138 · 20× | none |
| Go | 404 · 16× | 143 · 0.061× | 4,620 · 16× | 9,280 · 3.4× | 4,760 · 1.8× | 6.98 · 0.99× | 6,460 · 5,200× |
| Go `-trimpath` (tuned) | 367 · 15× | 157 · 0.068× | 4,200 · 14× | 9,060 · 3.3× | 3,620 · 1.4× | 6.98 · 0.99× | 5,730 · 4,600× |

Not run in this cell: Rust shared build dir: worktrees sharing one Cargo build directory get each other's binaries, so it runs at K=1 only.

- **Wall to last task**: seconds from the moment the K tasks start together until the last of them has run the tests after its 20th edit. **Tasks/hour**: K × 3,600 / that wall.
- **Total CPU**: user and system seconds of every command of the K tasks together, with their child processes: each `git worktree add` and test command.
- **Group peak**: the most memory charged to the K tasks at once: their processes' memory, the kernel's on their behalf and the page cache of the files they read and write, which the kernel could drop under pressure. **Group peak process memory**: the part the processes hold themselves (heaps and stacks, in-memory files and shared memory, the kernel's stacks and page tables for them; Kova sends each program or test it runs to a helper in an in-memory file), without the page cache of files on disk; read every 5 ms, so it is a lower bound: a spike between two reads is missed.
- **Disk per worktree**: allocated bytes of one worktree when its task ends, after the release build: its sources and what the test commands and the release build wrote (Rust's test builds and its release profile; Kova's and Go's release executable: `kova test` and `go test` write nothing there). **Machine-level disk**: what the K tasks added to the cache each tool keeps outside the worktrees (Kova's cache directory, Go's `GOCACHE`, where Go keeps its compiled packages; default Cargo keeps none).
- Wall, tasks per hour, CPU and memory cover the development loop; the release build at each task's end is timed apart, in the step table below.
- Ratios are lane / Kova: above 1× costs more than Kova, except tasks per hour, where below 1× finishes fewer.

## What a Go or Rust user would point out

- **One crate, no dependencies.** The Rust program is one crate: every edit recompiles it (incrementally) as its test harness for `cargo test`. A 50k-line Rust project is often a workspace of crates, which rebuilds and relinks less per edit, so this layout can favour Kova. The Go program has one package per module, each compiled, cached and tested on its own. No version has dependencies, only its standard library: a real Rust project compiles its crates again in every worktree that has its own `target/`, so the Rust lane's first test run and disk here are a lower bound, which favours Rust.
- **Each tool as installed.** After each edit every lane runs its test command alone, with no build before it, as an agent checking its work does: `go test ./...`, `cargo test --offline` (Cargo's dev profile: unoptimised, with debug info, incremental) and `kova test .`, each compiling what its tests reach. No lane builds an executable before the release build at the task's end: `go build` (Go has one optimised build mode), `cargo build --offline --release` and `kova build --release`. Nothing else is changed outside the rows marked tuned: no other linker, no build-cache wrapper. sccache can't cache a crate that links an executable, or an incremental build, so it would save nothing here. `go test` runs part of `go vet` before the tests, and the release `go build` stamps version-control information, running git; these count.
- **Each tool replays passing tests its own way, by default.** `go test` replays a package whose test binary and inputs are unchanged, keyed by its directory, so a new worktree runs every test again. `kova test` replays a test that takes no `Io` while the code it reaches compiles to the same bytes, across the machine: a new worktree's first test run replays what the main checkout passed, and an edit reruns only the tests that reach the code it changed. These tests take no `Io`, so that holds for all of them. `cargo test` replays nothing. Go with `-trimpath` (tuned) shares its replays across worktrees.
- **The tests check determinism only.** Each calls one module's function twice on its own input and compares; running one takes microseconds, so the test loop prices building and starting the tests (or replaying them), not running them.
- **Tuned settings.** Go `-trimpath` drops the package directory from Go's cache keys, so worktrees share compiled packages. Rust with a shared build directory points every worktree at one Cargo build directory; with more than one task at once, worktrees then get each other's binaries, so it runs at K=1 only. Rows marked tuned use one of them.
- **Release builds are each tool's default, not matched optimisation.** Rust's runs LLVM's optimiser, Kova's its own back end, and Go's one mode is its development build. How fast the programs they produce run is not compared here.
- **The authors of Kova wrote this benchmark**: the generator of the three programs, the harness and this page, all in the repository with the commands to rerun it.

## 1, 4 and 16 tasks at once

The default lanes at each width; ratios against Kova at the same width.

| Tasks at once | Lane | Wall to last task s | Total CPU s | Group peak process memory MiB |
| --- | --- | --- | --- | --- |
| 1 | Kova | 9.17 | 11.7 | 246 |
| 1 | Rust | 18.0 · 2.0× | 33.8 · 2.9× | 333 · 1.4× |
| 1 | Go | 24.8 · 2.7× | 255 · 22× | 352 · 1.4× |
| 4 | Kova | 10.1 | 50.0 | 907 |
| 4 | Rust | 23.4 · 2.3× | 153 · 3.1× | 1,280 · 1.4× |
| 4 | Go | 93.5 · 9.3× | 1,080 · 22× | 990 · 1.1× |
| 16 | Kova | 24.8 | 290 | 2,660 |
| 16 | Rust | 67.4 · 2.7× | 775 · 2.7× | 4,850 · 1.8× |
| 16 | Go | 404 · 16× | 4,620 · 16× | 4,760 · 1.8× |

## What one task costs, step by step, at K=16

Median wall seconds / CPU seconds of each step, over the 16 tasks, with 16 tasks running at once. After each edit a task runs the test command only. The release build includes running the new binary once to check the last edit's output; it is timed apart, after the 16 development loops. A task of 5, 10 or 20 edits sums each task's own recorded steps, from adding its worktree through its first test run to its 5th, 10th or 20th edit, then takes the median over the tasks; the kinds of edit are shuffled per task, so its first edits mix them differently. It leaves out the release build: add that row for one. The release build is each task's first build of an executable.

| Step | Kova | Rust | Go | Go `-trimpath` (tuned) |
| --- | --- | --- | --- | --- |
| Add the worktree (`git worktree add`) | 0.0571 / 0.0209 | 0.0293 / 0.0127 | 0.0537 / 0.0199 | 0.0618 / 0.0204 |
| First test run in the new worktree | 0.842 / 0.642 | 12.1 / 8.58 | 37.3 / 26.5 | 0.542 / 0.273 |
| Leaf-body edit: tests | 1.13 / 0.746 | 2.71 / 1.89 | 11.8 / 6.57 | 11.8 / 6.52 |
| Core-body edit: tests | 1.25 / 1.15 | 2.63 / 1.87 | 26.6 / 24.2 | 26.0 / 24.4 |
| Core-signature edit: tests | 1.15 / 0.919 | 2.97 / 2.46 | 26.7 / 25.6 | 28.0 / 25.6 |
| Release build at the end | 2.00 / 1.51 | 138 / 102 | 0.439 / 0.320 | 0.435 / 0.317 |
| Task of 5 edits | 6.71 / 4.67 | 25.6 / 18.4 | 127 / 93.2 | 93.6 / 66.7 |
| Task of 10 edits | 12.7 / 9.34 | 39.5 / 28.4 | 209 / 155 | 172 / 129 |
| Task of 20 edits | 24.2 / 18.2 | 66.3 / 48.4 | 397 / 292 | 360 / 266 |

## Disk at K=16

Allocated MiB, first after the 16 development loops, before the release builds, then when the tasks end. Per worktree: its sources and what the test commands wrote, then what the test commands and the release build wrote (Rust's test builds and its release profile; Kova's and Go's release executable: `kova test` and `go test` write nothing there). Outside the worktrees: what the 16 tasks added to the cache each tool keeps across projects (Go keeps its compiled packages there; default Cargo keeps none). The total is 16 worktrees and that.

### After the development loops

| Lane | Per worktree MiB | Added outside the worktrees by 16 tasks MiB | Total for 16 tasks MiB |
| --- | --- | --- | --- |
| Kova | 2.16 | 0.863 | 35.4 |
| Rust | 133 · 61× | none | 2,130 · 60× |
| Go | 1.97 · 0.91× | 6,460 · 7,500× | 6,490 · 180× |
| Go `-trimpath` (tuned) | 1.97 · 0.91× | 5,730 · 6,600× | 5,760 · 160× |

### When the tasks end

| Lane | Per worktree MiB | Added outside the worktrees by 16 tasks MiB | Total for 16 tasks MiB |
| --- | --- | --- | --- |
| Kova | 7.02 | 1.25 | 114 |
| Rust | 138 · 20× | none | 2,220 · 20× |
| Go | 6.98 · 0.99× | 6,460 · 5,200× | 6,570 · 58× |
| Go `-trimpath` (tuned) | 6.98 · 0.99× | 5,730 · 4,600× | 5,840 · 51× |

## A real program: ape, at K=16

ape, a command-line task board kept as Markdown files in a git repository (github.com/AaronCQL/ape, MIT): the Go original and its Rust and Kova ports, standard library only. Lines of program and of unit tests (nonblank, noncomment): Go 2,910 and 3,700 (101 tests), Rust 3,303 and 5,094 (102 tests), Kova 3,566 and 4,088 (102 tests). Each task makes 20 edits, the same in every language: 12 to messages of the board module's `Build`, which only the commands use, 4 to messages of the `task` module, which the board and the commands use, and 4 that add or remove a parameter of `task`'s ID list function with every caller; each edit updates the unit test that checks it. The original's end-to-end suite against each lane's unedited builds: Kova: development pass, release pass; Go: development pass, release pass; Rust: development pass, release pass. Most of its unit tests create git repositories and run git, as the program does for every write: most of the test time is git, the same work in every language.

| Lane | Wall to last task s | Tasks/hour | Total CPU s | Group peak MiB | Group peak process memory MiB | Disk per worktree MiB | Machine-level disk MiB |
| --- | --- | --- | --- | --- | --- | --- | --- |
| Kova | 488 | 118 | 2,970 | 1,880 | 1,760 | 1.45 | 0.754 |
| Rust | 529 · 1.1× | 109 · 0.92× | 3,280 · 1.1× | 3,590 · 1.9× | 2,870 · 1.6× | 92.9 · 64× | none |
| Go | 412 · 0.84× | 140 · 1.2× | 3,160 · 1.1× | 4,240 · 2.3× | 2,530 · 1.4× | 3.91 · 2.7× | 2,100 · 2,800× |

Kova: 1 of 16 worktree adds retried (1 retry), on the task's clock.

Tests each test command ran, median [min, max] over the 16 tasks. Each tool's default replays passing tests its own way, so the lanes' test commands run different numbers of tests: `go test` replays a package whose test binary and inputs are unchanged, `kova test` a test that takes no real `Io` and whose code is unchanged, `cargo test` none. Kova's replays and those of Go with `-trimpath` are machine-wide, so a new worktree replays what the main checkout passed.

| Lane | K | First run in the worktree | After a leaf edit | After a core edit | After a signature edit |
| --- | --- | --- | --- | --- | --- |
| Kova | 16 | 72 [72, 72] of 102 | 78 [78, 78] of 102 | 75 [75, 81] of 102 | 78 [72, 79] of 102 |
| Rust | 16 | 102 [102, 102] of 102 | 102 [102, 102] of 102 | 102 [102, 102] of 102 | 102 [102, 102] of 102 |
| Go | 16 | 101 [101, 101] of 101 | 60 [60, 60] of 101 | 73 [73, 73] of 101 | 73 [61, 73] of 101 |

## How it was measured

- 1 round: each cell ran once, so the page has no spread to show, and a gap of a few percent between two lanes, or between this run and another, may not survive a rerun. Values are rounded to three significant figures and ratios to two. Cells ran one at a time; at 16 tasks the lanes ran in this order: Kova, Go, Rust, Go `-trimpath`.
- Host: AMD Ryzen 5 8600G w/ Radeon 760M Graphics, 12 logical CPUs available to the tasks; 30.4 GiB of memory; Linux 7.2.13-100.fc43.x86_64; worktrees on btrfs. Each cell's tasks run in a fresh systemd scope that may not swap.
- Toolchains: go version go1.26.10-X:nodwarf5 linux/amd64; rustc 1.98.0 (88d9e12ae 2026-08-18); cargo 1.98.0 (797e8a9bc 2026-08-05); Zig 0.17.1; git version 2.56.0. Kova: compiler `2f58852fa` (ReleaseFast), built with Zig 0.17.1, at benchmark checkout `2f58852fa23e`.
- Admission: the run starts only with all 12 logical CPUs of the host, the worktrees on a disk-backed filesystem and no job of the repository's `tools/heavy.sh` queue holding a ticket; then it runs each cell once and keeps it, without waiting for an idle host. It records the 1-minute load average and the ticket holders before and after each cell, and how much CPU time the host's other processes used while the cell ran. The load peaked at 159.9, after Go 50k at K=16; the benchmark's own tasks count in it, so it reads high for minutes after a wide cell, and it marks nothing.
- † marks a cell that ran beside other work: a job held a `heavy.sh` ticket before, during or after it, or processes outside the cell used more than 5% of the host's CPU time (0.6 of a CPU on average, on 12) during its development loop or its release builds. That share is every process's CPU time less the cell's, both from the counters of the control groups systemd keeps; the kernel's own threads are left out, since much of their work then (writing back and compressing the files the tasks write) is the cell's. On a 12-CPU desktop host, the desktop session's own processes and services used 1–2% in 10 s readings. A mark says that the cell shared the host, not how much its numbers moved; a cell without one can still have shared memory bandwidth, caches or the disk with work that used little CPU. No cell is marked.
- Fairness notes and the method in full: [build comparison](../build_compare/REPORT.md#worktree-swarm-lifecycle-fairness-notes); how to rerun: [README](../build_compare/README.md#headline-run).
