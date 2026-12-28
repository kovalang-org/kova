# Many agents on one repository: Kova, C++, Rust, Zig, Go and Blood

**Date:** 2026-12-28 (Kova), 2026-12-15 (C++, Rust, Zig and Go), 2026-12-24 (Blood) · **Benchmark checkout:** `bf75ad9b12d7` (Kova), `4a37c1496865` (C++, Rust, Zig and Go), `1168fe08dbe3` (Blood) · **Compiler:** `bf75ad9b1` (release) · **Host:** AMD Ryzen 5 8600G w/ Radeon 760M Graphics, 12 logical CPUs · **Run time:** 37, 47, 1.1 and 6.8 minutes, in 4 runs.

K agents work on one git repository at once, each on its own task in its own worktree. A task adds a git worktree of the repository, whose main checkout is already built; runs the program's tests; makes 20 edits, each followed by the test command alone, without a separate program build; and ends with one release build, its only build of the program executable. The program is generated, the same in each language: 51,449 lines of Kova (50,942 of C++, 52,046 of Rust, 57,543 of Zig, 52,658 of Go, 51,267 of Blood) and 501 tests, standard library only. Each task's 20 edits are 12 to bodies of leaf modules, 4 to bodies of the core module every module imports and 4 that change a core function's signature with its callers, shuffled per task; every lane gets the same tasks. Go and Rust run their default commands (`go test ./...`, `cargo test`, then `go build`, `cargo build --release`).

These 4 runs, 3 rounds (the 3 values' median [lowest, highest] in the tables): the 50k program: Kova, C++, Rust, Zig, Go and Blood with 1 and 16 tasks at once; the hello, 1k and 10k programs: Kova alone with 1 task at once. The lanes ran in 4 runs on the same host, not all on the same day or from the same checkout of this repository: run 1, Go and Rust (and Kova with the earlier compiler `4a37c1496` (ReleaseFast): run 3's cells replace those), started 2026-12-15 11:40 at checkout `4a37c1496865`, 37 minutes; run 2, Zig and C++, started 2026-12-15 12:19 at checkout `4a37c1496865`, 47 minutes; run 3, Kova, started 2026-12-28 21:53 at checkout `bf75ad9b12d7`, 1.1 minutes; run 4, Blood, started 2026-12-24 16:59 at checkout `1168fe08dbe3`, 6.8 minutes. Kova's cells on smaller programs give its fixed cost per task: [the full tables](../build_compare/REPORT.md#worktree-swarm-lifecycle-results). An earlier run has more cells: [below](#cells-from-an-earlier-run).

## 16 tasks at once

Every lane, 16 tasks at once on the generated program; ratios against Kova.

| Lane | Wall to last task s | Tasks/hour | Total CPU s | Group peak MiB | Group peak process memory MiB | Disk per worktree MiB | Machine-level disk MiB |
| --- | --- | --- | --- | --- | --- | --- | --- |
| Kova | 4.69 [4.49, 4.71] | 12,300 [12,200, 12,800] | 44.5 [44.3, 45.1] | 933 [910, 940] | 846 [834, 865] | 4.02 | 6.17 [6.15, 6.20] |
| C++ | 252 [249, 253] · 54× | 229 [227, 231] · 0.019× | 2,860 [2,840, 2,870] · 64× | 12,400 [11,300, 12,600] · 13× | 12,200 [11,100, 12,500] · 14× | 68.7 · 17× | none |
| Rust | 68.6 [68.6, 68.8] · 15× | 839 [837, 839] · 0.068× | 778 [777, 780] · 17× | 5,460 [5,080, 5,510] · 5.8× | 4,770 [4,500, 4,770] · 5.6× | 138 · 34× | none |
| Zig (release builds: killed, out of memory, in 3 of 3 rounds) | 101 [99.9, 102] · 21× | 573 [565, 576] · 0.047× | 1,130 [1,120, 1,140] · 25× | 13,600 [13,500, 13,800] · 15× | 2,430 [2,420, 2,510] · 2.9× | — | — |
| Go | 411 [410, 414] · 88× | 140 [139, 140] · 0.011× | 4,640 [4,620, 4,680] · 100× | 9,670 [9,550, 10,500] · 10× | 5,100 [4,840, 5,200] · 6.0× | 6.98 · 1.7× | 6,460 [6,460, 6,460] · 1,000× |
| Blood | 43.0 [42.5, 43.0] · 9.2× | 1,340 [1,340, 1,350] · 0.11× | 483 [480, 486] · 11× | 5,400 [5,090, 5,570] · 5.8× | 4,520 [4,380, 4,740] · 5.3× | 221 · 55× | 223 [222, 225] · 36× |

Kova: 1 of 48 worktree adds retried (1 retry), on the task's clock.

C++: 2 of 48 worktree adds retried (2 retries), on the task's clock.

Zig: 1 of 48 worktree adds retried (1 retry), on the task's clock.

Go: 2 of 48 worktree adds retried (2 retries), on the task's clock.

Blood: 4 of 48 worktree adds retried (4 retries), on the task's clock.

- **Wall to last task**: seconds from the moment the K tasks start together until the last of them has run the tests after its 20th edit. **Tasks/hour**: K × 3,600 / that wall.
- **Total CPU**: user and system seconds of every command of the K tasks together, with their child processes: each `git worktree add` and test command.
- **Group peak**: the most memory charged to the K tasks at once: their processes' memory, the kernel's on their behalf and the page cache of the files they read and write, which the kernel could drop under pressure. **Group peak process memory**: the part the processes hold themselves (heaps and stacks, in-memory files and shared memory, the kernel's stacks and page tables for them; Kova sends each program or test it runs to a helper in an in-memory file), without the page cache of files on disk; read every 5 ms, so it is a lower bound: a spike between two reads is missed.
- **Disk per worktree**: allocated bytes of one worktree when its task ends, after the release build: its sources and what the test commands and the release build wrote. **Machine-level disk**: what the K tasks added to the cache each tool keeps outside the worktrees (Kova's cache directory, Go's `GOCACHE`, where Go keeps its compiled packages; default Cargo keeps none; Zig's `ZIG_GLOBAL_CACHE_DIR`; C++ keeps none; Blood's user cache, `~/.cache/blood` by default).
- Wall, tasks per hour, CPU and memory cover the development loop; the release build at each task's end is timed apart, in the step table below.
- Ratios are lane / Kova: above 1× costs more than Kova, except tasks per hour, where below 1× finishes fewer.

## What users of the other toolchains would point out

- **One crate, no dependencies.** The Rust program is one crate: every edit recompiles it (incrementally) as its test harness for `cargo test`. A 50k-line Rust project is often a workspace of crates, which rebuilds and relinks less per edit, so this layout can favour Kova. The Go program has one package per module, each compiled, cached and tested on its own. No version has dependencies, only its standard library: a real Rust project compiles its crates again in every worktree that has its own `target/`, so the Rust lane's first test run and disk here are a lower bound, which favours Rust.
- **Each tool as installed.** After each edit every lane runs its test command alone, with no build before it, as an agent checking its work does: `go test ./...`, `cargo test --offline` (Cargo's dev profile: unoptimised, with debug info, incremental) and `kova test .`, each compiling what its tests reach. No lane builds the program executable before the release build at the task's end: `go build` (Go has one optimised build mode), `cargo build --offline --release` and `kova build --release`. Nothing else is changed outside the rows marked tuned: no other linker, no build-cache wrapper. sccache can't cache a crate that links an executable, or an incremental build, so it would save nothing in the Rust lane. `go test` runs part of `go vet` before the tests, and the release `go build` stamps version-control information, running git; these count.
- **Each tool replays passing tests its own way, by default.** `go test` replays a package whose test binary and inputs are unchanged, keyed by its directory, so a new worktree runs every test again. `kova test` replays a test that takes no `Io` while the code it reaches compiles to the same bytes, across the machine: a new worktree's first test run replays what the main checkout passed, and an edit reruns only the tests that reach the code it changed. These tests take no `Io`, so that holds for all of them. `cargo test` replays nothing. Go with `-trimpath` (tuned) shares its replays across worktrees. The step table below counts the tests each test command ran.
- **The tests check determinism only.** A module's tests call its function twice and compare; with more than one test per module, one more test calls all modules in sequence twice. The time includes building and running the tests or replaying their results.
- **Tuned settings.** Go `-trimpath` drops the package directory from Go's cache keys, so worktrees share compiled packages. Rust with a shared build directory points every worktree at one Cargo build directory; with more than one task at once, worktrees then get each other's binaries, so it runs at K=1 only. Neither is in this run: see the [earlier run](#cells-from-an-earlier-run).
- **Release builds are each tool's default, not matched optimisation.** Rust's runs LLVM's optimiser, Kova's its own back end, and Go's one mode is its development build. How fast the programs they produce run is not compared here.
- **Zig uses one compilation unit.** Each new worktree builds its own `build.zig` configurer even after building the main checkout. The warmed global cache is shared (including the build driver and compiler runtime). On x86-64 Linux, Debug uses Zig's own backend. After each edit, `zig build test` rebuilds the test executable, compiling the test runner and the standard-library code it uses even for small programs. An unchanged executable's run can be cached as a whole, not per module. Zig keeps the resulting Debug executables in its local cache, not just the latest one. `-fincremental` is not used; the final build uses `ReleaseFast`.
- **C++ uses the system `c++` as installed.** CMake and Ninja build Debug for development and Release for the final build. Module bodies live in `.cpp` files: a body edit recompiles one file, while a signature edit also recompiles the files that include its header. The first command in each worktree configures it on the clock, then builds only the test target in the test loop. Later commands reuse the build tree. CTest reruns every test, with one process per test, and there is no ccache.
- **Blood runs as installed, with its store in the worktree.** The program is one package, a file and a namespace per module, with each module's tests in a `_tests.blood` file beside it, as Blood's guide lays a project out. Blood checks and compiles by definition, so an edit costs the definitions it affects, not the module. `blood test` (its default unoptimised build) reruns only the tests that reach an edited function and replays the rest. It checks only what the tests reach, which here is all but the few lines of `main`. Results are kept in `.blood` in each worktree, so a new worktree checks the whole program and runs every test once; compiled objects are also shared through the user cache. `.blood` also holds copies of the installed standard library's data, 42 MiB each: one for the tests, one for the build. They count as each worktree's disk; where the filesystem can clone files (btrfs) they share their extents, which a total read together counts once. The release build is `blood build --release`: the system's Clang at `-O3`, for x86-64-v3, with overflow checks on. Settings left at their defaults: the background daemon is off (it serves `blood check` and `blood build`, not `blood test`), and so are LTO and profile-guided optimisation.
- **The authors of Kova wrote this benchmark**: the generator of the programs, the harness and this page, all in the repository with the commands to rerun it.

## 1 and 16 tasks at once

The default lanes at each width; ratios against Kova at the same width.

| Tasks at once | Lane | Wall to last task s | Total CPU s | Group peak process memory MiB |
| --- | --- | --- | --- | --- |
| 1 | Kova | 1.15 [1.14, 1.16] | 1.65 [1.64, 1.66] | 90.0 [89.2, 90.4] |
| 1 | C++ | 43.8 [43.6, 43.9] · 38× | 150 [149, 152] · 91× | 847 [843, 851] · 9.4× |
| 1 | Rust | 18.6 [18.6, 18.8] · 16× | 34.7 [34.6, 34.9] · 21× | 336 [334, 337] · 3.7× |
| 1 | Zig | 25.7 [25.7, 25.8] · 22× | 47.2 [46.8, 47.3] · 29× | 179 [178, 186] · 2.0× |
| 1 | Go | 26.0 [25.8, 26.4] · 23× | 264 [262, 269] · 160× | 358 [346, 360] · 4.0× |
| 1 | Blood | 12.1 [12.1, 12.5] · 11× | 24.3 [24.3, 24.8] · 15× | 334 [331, 335] · 3.7× |
| 16 | Kova | 4.69 [4.49, 4.71] | 44.5 [44.3, 45.1] | 846 [834, 865] |
| 16 | C++ | 252 [249, 253] · 54× | 2,860 [2,840, 2,870] · 64× | 12,200 [11,100, 12,500] · 14× |
| 16 | Rust | 68.6 [68.6, 68.8] · 15× | 778 [777, 780] · 17× | 4,770 [4,500, 4,770] · 5.6× |
| 16 | Zig (release builds: killed, out of memory, in 3 of 3 rounds) | 101 [99.9, 102] · 21× | 1,130 [1,120, 1,140] · 25× | 2,430 [2,420, 2,510] · 2.9× |
| 16 | Go | 411 [410, 414] · 88× | 4,640 [4,620, 4,680] · 100× | 5,100 [4,840, 5,200] · 6.0× |
| 16 | Blood | 43.0 [42.5, 43.0] · 9.2× | 483 [480, 486] · 11× | 4,520 [4,380, 4,740] · 5.3× |

## What one task costs, step by step, at K=16

Median wall seconds / CPU seconds of each step, over the 16 tasks of each of the 3 rounds, with 16 tasks running at once. After each edit a task runs the test command only. The release build includes running the new binary once to check the last edit's output; it is timed apart, after the 16 development loops. A task of 5, 10 or 20 edits sums each task's own recorded steps, from adding its worktree through its first test run to its 5th, 10th or 20th edit, then takes the median over the tasks; the kinds of edit are shuffled per task, so its first edits mix them differently. It leaves out the release build: add that row for one. The release build is each task's first build of the program executable. The last rows count the tests each test command ran, median [min, max] over those tasks, of all the program's tests.

| Step | Kova | C++ | Rust | Zig | Go | Blood |
| --- | --- | --- | --- | --- | --- | --- |
| Add the worktree (`git worktree add`) | 0.0550 / 0.0200 | 0.0389 / 0.0166 | 0.0307 / 0.0124 | 0.0319 / 0.0130 | 0.0595 / 0.0208 | 0.0408 / 0.0160 |
| First test run in the new worktree | 0.0677 / 0.0549 | 38.3 / 27.3 | 12.3 / 8.61 | 7.93 / 5.41 | 38.1 / 26.7 | 8.19 / 5.45 |
| Leaf-body edit: tests | 0.191 / 0.117 | 9.07 / 2.52 | 2.75 / 1.89 | 4.62 / 3.25 | 12.1 / 6.55 | 1.52 / 1.06 |
| Core-body edit: tests | 0.195 / 0.154 | 8.96 / 2.54 | 2.74 / 1.89 | 4.60 / 3.25 | 27.9 / 24.8 | 1.76 / 1.33 |
| Core-signature edit: tests | 0.261 / 0.159 | 16.5 / 27.7 | 2.97 / 2.46 | 4.59 / 3.27 | 28.4 / 25.9 | 1.70 / 1.62 |
| Release build at the end | 1.01 / 0.766 | 99.9 / 72.3 | 140 / 102 | — | 0.440 / 0.319 | 48.9 / 35.6 |
| Task of 5 edits | 1.06 / 0.738 | 87.4 / 64.8 | 26.1 / 18.5 | 30.7 / 21.6 | 121 / 84.6 | 16.7 / 11.9 |
| Task of 10 edits | 2.06 / 1.45 | 140 / 102 | 39.8 / 28.5 | 53.7 / 37.8 | 222 / 155 | 25.4 / 17.9 |
| Task of 20 edits | 4.44 / 2.79 | 251 / 179 | 67.8 / 48.6 | 100 / 70.4 | 408 / 289 | 42.0 / 30.2 |
| Tests run: first test run | 0 [0, 0] of 501 | 501 [501, 501] of 501 | 501 [501, 501] of 501 | 501 [501, 501] of 501 | 501 [501, 501] of 501 | 501 [501, 501] of 501 |
| Tests run: after a leaf-body edit | 11 [11, 11] of 501 | 501 [501, 501] of 501 | 501 [501, 501] of 501 | 501 [501, 501] of 501 | 11 [11, 11] of 501 | 11 [11, 11] of 501 |
| Tests run: after a core-body edit | 256 [11, 501] of 501 | 501 [501, 501] of 501 | 501 [501, 501] of 501 | 501 [501, 501] of 501 | 256 [11, 501] of 501 | 256 [11, 501] of 501 |
| Tests run: after a core-signature edit | 101 [101, 101] of 501 | 501 [501, 501] of 501 | 501 [501, 501] of 501 | 501 [501, 501] of 501 | 101 [101, 101] of 501 | 101 [101, 101] of 501 |

## Disk at K=16

Allocated MiB, first after the 16 development loops, before the release builds, then when the tasks end. Per worktree: its sources and what the test commands wrote, then what the test commands and the release build wrote. Outside the worktrees: what the 16 tasks added to the cache each tool keeps across projects (Go keeps its compiled packages there; default Cargo keeps none; Zig keeps its global cache there; C++ keeps none; Blood keeps compiled objects there). The total is 16 worktrees and that. Per worktree is the median over the worktrees of every round; the rest per round, as above. Allocated bytes are uncompressed: what a filesystem that doesn't compress (ext4; APFS and NTFS by default) holds for these files. On disk here (btrfs zstd:1): what this host's disk holds for the same files after its filesystem compressed them, an extent shared between files (a copy the filesystem cloned) counted once, read with `compsize`. Three things weigh on it beside the files' contents. Go's linker reserves its executable's space before writing it, and btrfs doesn't compress data written into reserved space; each cell keeps its temporary files on the same disk, so `go build` moves the executable into the worktree as the linker wrote it, uncompressed (with temporary files on another filesystem, such as a `/tmp` in memory, `go build` copies it and the copy compresses). Zig's linker rewrites its executables in place, a few blocks at a time; btrfs marks such a file not to compress and keeps an extent whole while any of its blocks is in use, so a Zig worktree holds more on disk here than its allocated bytes. And the generated program's modules are near-copies of one another, so Kova's executable of it, much of whose machine code repeats, compresses far more than a real program's would. After the development loops each worktree and the cache was read alone, and the total on disk is their sum (except Kova, read together); when the tasks end the total on disk reads the 16 worktrees and the cache together, less the cache before the tasks. A sum counts an extent that worktrees share once for each of them, so it is given only where the single readings at the tasks' end add up to exactly the one taken together, or where there is none to check against. Blood has no total after the development loops (not read): its worktrees share extents. Zig's sum is unverified: its release builds didn't finish, so its worktrees were never read together, and it is too high if they share extents.

### After the development loops

| Lane | Per worktree MiB | On disk here (btrfs zstd:1) MiB | Added outside the worktrees by 16 tasks MiB | On disk here (btrfs zstd:1) MiB | Total for 16 tasks MiB | On disk here (btrfs zstd:1) MiB |
| --- | --- | --- | --- | --- | --- | --- |
| Kova | 2.16 | 0.204 | 6.11 [6.09, 6.14] | 2.14 [2.14, 2.15] | 40.7 [40.7, 40.7] | 5.41 [5.41, 5.42] |
| C++ | 60.1 · 28× | 11.7 · 58× | none | none | 962 [962, 962] · 24× | 188 [188, 188] · 35× |
| Rust | 133 · 61× | 61.1 · 300× | none | none | 2,140 [2,120, 2,140] · 53× | 980 [977, 981] · 180× |
| Zig | 636 · 290× | 915 · 4,500× | 0 [0, 0] · 0× | 0 [0, 0] · 0× | 10,200 [10,200, 10,200] · 250× | 14,600 [14,600, 14,600] · 2,700× |
| Go | 1.97 · 0.91× | 0.207 · 1.0× | 6,460 [6,460, 6,460] · 1,100× | 887 [886, 890] · 410× | 6,490 [6,490, 6,490] · 160× | 891 [889, 893] · 160× |
| Blood | 115 · 53× | 78.3 · 380× | 89.8 [89.0, 92.0] · 15× | 12.7 [12.6, 12.9] · 5.9× | 1,930 [1,920, 1,930] · 47× | not read |

### When the tasks end

| Lane | Per worktree MiB | On disk here (btrfs zstd:1) MiB | Added outside the worktrees by 16 tasks MiB | On disk here (btrfs zstd:1) MiB | Total for 16 tasks MiB | On disk here (btrfs zstd:1) MiB |
| --- | --- | --- | --- | --- | --- | --- |
| Kova | 4.02 | 0.454 | 6.17 [6.15, 6.20] | 2.15 [2.15, 2.15] | 70.5 [70.5, 70.6] | 9.42 [9.42, 9.42] |
| C++ | 68.7 · 17× | 13.0 · 29× | none | none | 1,100 [1,100, 1,100] · 16× | 207 [207, 207] · 22× |
| Rust | 138 · 34× | 62.3 · 140× | none | none | 2,220 [2,210, 2,230] · 32× | 1,000 [993, 1,000] · 110× |
| Go | 6.98 · 1.7× | 5.22 · 11× | 6,460 [6,460, 6,460] · 1,000× | 887 [886, 890] · 410× | 6,570 [6,570, 6,570] · 93× | 971 [969, 973] · 100× |
| Blood | 221 · 55× | 113 · 250× | 223 [222, 225] · 36× | 29.5 [29.3, 29.8] · 14× | 3,760 [3,760, 3,770] · 53× | 1,170 [1,170, 1,170] · 120× |

## Cells from an earlier run

An earlier headline run measured cells this one doesn't: the 50k program: Kova, Rust and Go with 4 tasks at once and Go `-trimpath` with 16 tasks at once; ape: Kova, Rust and Go with 16 tasks at once. It ran on 2026-12-10 with compiler `2f58852fa` (ReleaseFast), 1 round, on the same kind of task; its numbers are on [its page](SWARM-HEADLINE-2f58852fa.md), and its full tables in the [build comparison](../build_compare/REPORT.md#worktree-swarm-lifecycle-results).

## How it was measured

- 3 rounds: each cell ran 3 times. A value per cell (wall, tasks per hour, CPU, memory, disk outside the worktrees and in total) is the median of its rounds, with the lowest and highest in brackets; a value per task or worktree (each step, disk per worktree) is the median over the tasks of every round, and a ratio is of the medians. Values are rounded to three significant figures and ratios to two. Cells ran one at a time; at 16 tasks the lanes ran in this order in the first round, each later round starting one lane further on: Go, Rust; in run 2, Zig, C++; in run 3, Kova; in run 4, Blood.
- Host: AMD Ryzen 5 8600G w/ Radeon 760M Graphics, 12 logical CPUs available to the tasks; 30.4 GiB of memory; Linux 7.2.13-100.fc43.x86_64; worktrees on btrfs (compress=zstd:1). Each cell's tasks run in a fresh systemd scope that may not swap.
- Toolchains: go version go1.26.10-X:nodwarf5 linux/amd64; rustc 1.98.0 (88d9e12ae 2026-08-18); cargo 1.98.0 (797e8a9bc 2026-08-05); Zig 0.17.1; c++ (GCC) 15.3.1 20260722 (Red Hat 15.3.1-1); cmake version 3.31.11; Ninja 1.13.1; Blood 0.0.19 with clang version 21.1.8 (Fedora 21.1.8-6.fc43); git version 2.56.0. Kova: compiler `bf75ad9b1` (release), built from its bootstrap seed, at benchmark checkout `bf75ad9b12d7`.
- Admission: the run starts only with all 12 logical CPUs of the host, the worktrees on a disk-backed filesystem and no job of the repository's `tools/heavy.sh` queue holding a ticket; then it runs each cell once and keeps it, without waiting for an idle host. It records the 1-minute load average and the ticket holders before and after each cell, and how much CPU time the host's other processes used while the cell ran. The load peaked at 171.1, before Zig 50k at K=16; the benchmark's own tasks count in it, so it reads high for minutes after a wide cell, and it marks nothing.
- † marks a cell that ran beside other work: a job held a `heavy.sh` ticket before, during or after it, or processes outside the cell used more than 5% of the host's CPU time (0.6 of a CPU on average, on 12) during its development loop or its release builds. That share is every process's CPU time less the cell's, both from the counters of the control groups systemd keeps; the kernel's own threads are left out, since much of their work then (writing back and compressing the files the tasks write) is the cell's. On a 12-CPU desktop host, the desktop session's own processes and services used 1–2% in 10 s readings. A mark says that the cell shared the host, not how much its numbers moved; a cell without one can still have shared memory bandwidth, caches or the disk with work that used little CPU. No cell is marked.
- Fairness notes and the method in full: [build comparison](../build_compare/REPORT.md#worktree-swarm-lifecycle-fairness-notes); how to rerun: [README](../build_compare/README.md#headline-run).
