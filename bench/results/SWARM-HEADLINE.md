# Many agents on one repository: Kova, Go and Rust

**Date:** 2026-12-10 · **Benchmark checkout:** `a04a9be06bd3` · **Compiler:** `e9a8ee780` (ReleaseFast) · **Host:** AMD Ryzen 5 8600G w/ Radeon 760M Graphics, 12 logical CPUs · **Run time:** 38 minutes.

K agents work on one git repository at once, each on its own task in its own worktree. A task adds a git worktree of the repository, whose main checkout is already built; runs the program's tests; makes 20 edits, each followed by the tests alone, with no build; and ends with one release build, its only build of an executable. The program is generated, the same in each language: 51,449 lines of Kova (52,658 of Go, 52,046 of Rust) and 501 tests, standard library only. Each task's 20 edits are 12 to bodies of leaf modules, 4 to bodies of the core module every module imports and 4 that change a core function's signature with its callers, shuffled per task; every lane gets the same tasks. Go and Rust run their default commands (`go test ./...`, `cargo test`, then `go build`, `cargo build --release`).

This run, 3 rounds (the 3 values' median [lowest, highest] in the tables): the 50k program: Kova, Go and Rust with 1 and 16 tasks at once; the hello, 1k and 10k programs: Kova alone with 1 task at once. Kova's cells on smaller programs give its fixed cost per task: [the full tables](../build_compare/REPORT.md#worktree-swarm-lifecycle-results). An earlier run has more cells: [below](#cells-from-an-earlier-run).

## 16 tasks at once

Every lane, 16 tasks at once on the generated program; ratios against Kova.

| Lane | Wall to last task s | Tasks/hour | Total CPU s | Group peak MiB | Group peak process memory MiB | Disk per worktree MiB | Machine-level disk MiB |
| --- | --- | --- | --- | --- | --- | --- | --- |
| Kova | 22.8 [22.6, 22.9] | 2,520 [2,510, 2,550] | 265 [260, 265] | 2,720 [2,690, 2,750] | 2,670 [2,640, 2,710] | 7.02 | 1.25 [1.25, 1.25] |
| Go | 402 [401, 406] · 18× | 143 [142, 144] · 0.057× | 4,560 [4,560, 4,610] · 17× | 9,710 [9,690, 9,840] · 3.6× | 5,270 [4,820, 5,290] · 2.0× | 6.98 · 0.99× | 6,460 [6,460, 6,460] · 5,200× |
| Rust | 67.7 [67.5, 67.7] · 3.0× | 851 [850, 854] · 0.34× | 773 [773, 777] · 2.9× | 5,270 [4,980, 5,440] · 1.9× | 4,620 [4,210, 4,850] · 1.7× | 138 · 20× | none |

Kova: 3 of 48 worktree adds retried (3 retries), on the task's clock.

Go: 2 of 48 worktree adds retried (2 retries), on the task's clock.

Rust: 1 of 48 worktree adds retried (1 retry), on the task's clock.

- **Wall to last task**: seconds from the moment the K tasks start together until the last of them has run the tests after its 20th edit. **Tasks/hour**: K × 3,600 / that wall.
- **Total CPU**: user and system seconds of every command of the K tasks together, with their child processes: each `git worktree add` and test command.
- **Group peak**: the most memory charged to the K tasks at once: their processes' memory, the kernel's on their behalf and the page cache of the files they read and write, which the kernel could drop under pressure. **Group peak process memory**: the part the processes hold themselves (heaps and stacks, in-memory files and shared memory, the kernel's stacks and page tables for them; Kova sends each program or test it runs to a helper in an in-memory file), without the page cache of files on disk; read every 5 ms, so it is a lower bound: a spike between two reads is missed.
- **Disk per worktree**: allocated bytes of one worktree when its task ends, after the release build: its sources and what the test commands and the release build wrote (Rust's test builds and its release profile; Kova's and Go's release executable: `kova test` and `go test` write nothing there). **Machine-level disk**: what the K tasks added to the cache each tool keeps outside the worktrees (Kova's cache directory, Go's `GOCACHE`, where Go keeps its compiled packages; default Cargo keeps none).
- Wall, tasks per hour, CPU and memory cover the development loop; the release build at each task's end is timed apart, in the step table below.
- Ratios are lane / Kova: above 1× costs more than Kova, except tasks per hour, where below 1× finishes fewer.

## What a Go or Rust user would point out

- **One crate, no dependencies.** The Rust program is one crate: every edit recompiles it (incrementally) as its test harness for `cargo test`. A 50k-line Rust project is often a workspace of crates, which rebuilds and relinks less per edit, so this layout can favour Kova. The Go program has one package per module, each compiled, cached and tested on its own. No version has dependencies, only its standard library: a real Rust project compiles its crates again in every worktree that has its own `target/`, so the Rust lane's first test run and disk here are a lower bound, which favours Rust.
- **Each tool as installed.** After each edit every lane runs its test command alone, with no build before it, as an agent checking its work does: `go test ./...`, `cargo test --offline` (Cargo's dev profile: unoptimised, with debug info, incremental) and `kova test .`, each compiling what its tests reach. No lane builds an executable before the release build at the task's end: `go build` (Go has one optimised build mode), `cargo build --offline --release` and `kova build --release`. Nothing else is changed outside the rows marked tuned: no other linker, no build-cache wrapper. sccache can't cache a crate that links an executable, or an incremental build, so it would save nothing here. `go test` runs part of `go vet` before the tests, and the release `go build` stamps version-control information, running git; these count.
- **Each tool replays passing tests its own way, by default.** `go test` replays a package whose test binary and inputs are unchanged, keyed by its directory, so a new worktree runs every test again. `kova test` replays a test that takes no `Io` while the code it reaches compiles to the same bytes, across the machine: a new worktree's first test run replays what the main checkout passed, and an edit reruns only the tests that reach the code it changed. These tests take no `Io`, so that holds for all of them. `cargo test` replays nothing. Go with `-trimpath` (tuned) shares its replays across worktrees. The step table below counts the tests each test command ran.
- **The tests check determinism only.** Each calls one module's function twice on its own input and compares; running one takes microseconds, so the test loop prices building and starting the tests (or replaying them), not running them.
- **Tuned settings.** Go `-trimpath` drops the package directory from Go's cache keys, so worktrees share compiled packages. Rust with a shared build directory points every worktree at one Cargo build directory; with more than one task at once, worktrees then get each other's binaries, so it runs at K=1 only. Neither is in this run: see the [earlier run](#cells-from-an-earlier-run).
- **Release builds are each tool's default, not matched optimisation.** Rust's runs LLVM's optimiser, Kova's its own back end, and Go's one mode is its development build. How fast the programs they produce run is not compared here.
- **The authors of Kova wrote this benchmark**: the generator of the three programs, the harness and this page, all in the repository with the commands to rerun it.

## 1 and 16 tasks at once

The default lanes at each width; ratios against Kova at the same width.

| Tasks at once | Lane | Wall to last task s | Total CPU s | Group peak process memory MiB |
| --- | --- | --- | --- | --- |
| 1 | Kova | 9.29 [9.28, 9.32] | 10.4 [10.4, 10.5] | 235 [233, 235] |
| 1 | Go | 25.5 [25.2, 25.8] · 2.7× | 260 [256, 265] · 25× | 348 [342, 349] · 1.5× |
| 1 | Rust | 18.3 [18.3, 18.4] · 2.0× | 34.4 [34.1, 34.4] · 3.3× | 336 [335, 337] · 1.4× |
| 16 | Kova | 22.8 [22.6, 22.9] | 265 [260, 265] | 2,670 [2,640, 2,710] |
| 16 | Go | 402 [401, 406] · 18× | 4,560 [4,560, 4,610] · 17× | 5,270 [4,820, 5,290] · 2.0× |
| 16 | Rust | 67.7 [67.5, 67.7] · 3.0× | 773 [773, 777] · 2.9× | 4,620 [4,210, 4,850] · 1.7× |

## What one task costs, step by step, at K=16

Median wall seconds / CPU seconds of each step, over the 16 tasks of each of the 3 rounds, with 16 tasks running at once. After each edit a task runs the test command only. The release build includes running the new binary once to check the last edit's output; it is timed apart, after the 16 development loops. A task of 5, 10 or 20 edits sums each task's own recorded steps, from adding its worktree through its first test run to its 5th, 10th or 20th edit, then takes the median over the tasks; the kinds of edit are shuffled per task, so its first edits mix them differently. It leaves out the release build: add that row for one. The release build is each task's first build of an executable. The last rows count the tests each test command ran, median [min, max] over those tasks, of all the program's tests.

| Step | Kova | Go | Rust |
| --- | --- | --- | --- |
| Add the worktree (`git worktree add`) | 0.0534 / 0.0204 | 0.0607 / 0.0206 | 0.0305 / 0.0126 |
| First test run in the new worktree | 0.850 / 0.655 | 37.4 / 26.4 | 12.1 / 8.54 |
| Leaf-body edit: tests | 1.05 / 0.739 | 12.0 / 6.49 | 2.70 / 1.88 |
| Core-body edit: tests | 1.12 / 0.918 | 26.7 / 24.6 | 2.70 / 1.88 |
| Core-signature edit: tests | 1.02 / 0.812 | 27.3 / 25.6 | 2.94 / 2.45 |
| Release build at the end | 1.96 / 1.47 | 0.435 / 0.318 | 138 / 102 |
| Task of 5 edits | 6.33 / 4.68 | 118 / 83.1 | 25.5 / 18.5 |
| Task of 10 edits | 11.8 / 8.60 | 217 / 153 | 39.4 / 28.3 |
| Task of 20 edits | 22.3 / 16.5 | 398 / 285 | 66.7 / 48.4 |
| Tests run: first test run | 0 [0, 0] of 501 | 501 [501, 501] of 501 | 501 [501, 501] of 501 |
| Tests run: after a leaf-body edit | 11 [11, 11] of 501 | 11 [11, 11] of 501 | 501 [501, 501] of 501 |
| Tests run: after a core-body edit | 256 [11, 501] of 501 | 256 [11, 501] of 501 | 501 [501, 501] of 501 |
| Tests run: after a core-signature edit | 101 [101, 101] of 501 | 101 [101, 101] of 501 | 501 [501, 501] of 501 |

## Disk at K=16

Allocated MiB when the tasks end. Per worktree: its sources and what the test commands and the release build wrote (Rust's test builds and its release profile; Kova's and Go's release executable: `kova test` and `go test` write nothing there). Outside the worktrees: what the 16 tasks added to the cache each tool keeps across projects (Go keeps its compiled packages there; default Cargo keeps none). The total is 16 worktrees and that. Per worktree is the median over the worktrees of every round; the rest per round, as above. Allocated bytes are uncompressed: what a filesystem that doesn't compress (ext4; APFS and NTFS by default) holds for these files. On disk here (btrfs zstd:1): what this host's disk holds for the same files after its filesystem compressed them, an extent shared between files (a copy the filesystem cloned) counted once, read with `compsize`. Two things weigh on it beside the files' contents. Go's linker reserves its executable's space before writing it, and btrfs doesn't compress data written into reserved space; each cell keeps its temporary files on the same disk, so `go build` moves the executable into the worktree as the linker wrote it, uncompressed (with temporary files on another filesystem, such as a `/tmp` in memory, `go build` copies it and the copy compresses). And the generated program's modules are near-copies of one another, so Kova's executable of it, much of whose machine code repeats, compresses far more than a real program's would. The total on disk reads the 16 worktrees and the cache together, less the cache before the tasks.

| Lane | Per worktree MiB | On disk here (btrfs zstd:1) MiB | Added outside the worktrees by 16 tasks MiB | On disk here (btrfs zstd:1) MiB | Total for 16 tasks MiB | On disk here (btrfs zstd:1) MiB |
| --- | --- | --- | --- | --- | --- | --- |
| Kova | 7.02 | 0.603 | 1.25 [1.25, 1.25] | 1.00 [1.00, 1.00] | 114 [113, 114] | 10.6 [10.6, 10.7] |
| Go | 6.98 · 0.99× | 5.22 · 8.7× | 6,460 [6,460, 6,460] · 5,200× | 886 [884, 889] · 880× | 6,570 [6,570, 6,570] · 58× | 970 [967, 972] · 91× |
| Rust | 138 · 20× | 62.3 · 100× | none | none | 2,220 [2,210, 2,230] · 20× | 999 [992, 999] · 94× |

## Cells from an earlier run

An earlier headline run measured cells this one doesn't: the 50k program: Kova, Go and Rust with 4 tasks at once and Go `-trimpath` with 16 tasks at once; ape: Kova, Go and Rust with 16 tasks at once. It ran on 2026-12-10 with compiler `2f58852fa` (ReleaseFast), 1 round, on the same kind of task; its numbers are on [its page](SWARM-HEADLINE-2f58852fa.md), and its full tables in the [build comparison](../build_compare/REPORT.md#worktree-swarm-lifecycle-results).

## How it was measured

- 3 rounds: each cell ran 3 times. A value per cell (wall, tasks per hour, CPU, memory, disk outside the worktrees and in total) is the median of its rounds, with the lowest and highest in brackets; a value per task or worktree (each step, disk per worktree) is the median over the tasks of every round, and a ratio is of the medians. Values are rounded to three significant figures and ratios to two. Cells ran one at a time; at 16 tasks the lanes ran in this order in the first round, each later round starting one lane further on: Kova, Go, Rust.
- Host: AMD Ryzen 5 8600G w/ Radeon 760M Graphics, 12 logical CPUs available to the tasks; 30.4 GiB of memory; Linux 7.2.13-100.fc43.x86_64; worktrees on btrfs (compress=zstd:1). Each cell's tasks run in a fresh systemd scope that may not swap.
- Toolchains: go version go1.26.10-X:nodwarf5 linux/amd64; rustc 1.98.0 (88d9e12ae 2026-08-18); cargo 1.98.0 (797e8a9bc 2026-08-05); Zig 0.17.1; git version 2.56.0. Kova: compiler `e9a8ee780` (ReleaseFast), built with Zig 0.17.1, at benchmark checkout `a04a9be06bd3`.
- Admission: the run starts only with all 12 logical CPUs of the host, the worktrees on a disk-backed filesystem and no job of the repository's `tools/heavy.sh` queue holding a ticket; then it runs each cell once and keeps it, without waiting for an idle host. It records the 1-minute load average and the ticket holders before and after each cell, and how much CPU time the host's other processes used while the cell ran. The load peaked at 145.5, after Go 50k at K=16; the benchmark's own tasks count in it, so it reads high for minutes after a wide cell, and it marks nothing.
- † marks a cell that ran beside other work: a job held a `heavy.sh` ticket before, during or after it, or processes outside the cell used more than 5% of the host's CPU time (0.6 of a CPU on average, on 12) during its development loop or its release builds. That share is every process's CPU time less the cell's, both from the counters of the control groups systemd keeps; the kernel's own threads are left out, since much of their work then (writing back and compressing the files the tasks write) is the cell's. On a 12-CPU desktop host, the desktop session's own processes and services used 1–2% in 10 s readings. A mark says that the cell shared the host, not how much its numbers moved; a cell without one can still have shared memory bandwidth, caches or the disk with work that used little CPU. No cell is marked.
- Fairness notes and the method in full: [build comparison](../build_compare/REPORT.md#worktree-swarm-lifecycle-fairness-notes); how to rerun: [README](../build_compare/README.md#headline-run).
