# Build cost: Kova, Go and Rust

Two comparisons. The first, Case A, builds a ~10k-line program K times at once: its method, results and fairness notes come first. The second, the worktree-swarm lifecycle, runs K development tasks at once, each in its own git worktree of one repository: its fairness notes follow, then [its results](#worktree-swarm-lifecycle-results).

## Case A, ~10k lines

A generated app with 10 units and 404 live steps: payload operations, records, lists, maps, loops and a printed checksum. Same step graph and seed-specific constants in each language. Source lines (nonblank, noncomment; manifests excluded): **Kova 9,982 · Go 10,034 · Rust 9,950**.

### Method

- AMD Ryzen 5 8600G (6 physical cores, 12 logical CPUs), 30.4 GiB RAM, Linux `7.2.13-100.fc43.x86_64`. All 12 logical CPUs available to every timed build. No affinity pin or CPU quota below 12.
- Kova compiler source `a500e451c8882658aea7dc34ab5f9d140dfa0c05`, built with Zig **0.17.1** at `ReleaseSafe` (compiler binary SHA-256 `fa8f3ff01c5aa50d8d977e429b769afd328a43b944881ac7e308716a871da0a5`). Go **1.26.10-X:nodwarf5** `linux/amd64`. Rust **1.98.0** (`88d9e12ae`, LLVM 22.1.8), Cargo **1.98.0** (`797e8a9bc`).
- Cold = new application, ready toolchain, not cold OS page cache. Go: `go build std` plus an unrelated `fmt` program populate one shared `GOCACHE` before timing; never emptied. Kova: unrelated stdout program in both tiers prewarms one shared machine cache. Rust: shipped std and a fresh project-local `target` for every cold build. No third-party dependencies. Every generated function body contains a distinct constant across project seeds, including drivers and methods. Seeds are fresh even between rounds and tiers.
- Edit = increment one offset in the final unit's last step, same project and cache. Each binary (cold and edited, every copy) must print the independent generator checksum. The edit must change it. No source files may be reformatted during the build.
- Default `kova build .` / `kova build --release .`, `go build` in both tiers, and `cargo build --offline` / `cargo build --offline --release`. No job-count overrides, forced optimisation levels or caching wrappers. A barrier starts each batch; wall runs to the last build. CPU sums process-tree user + system (`wait4`). Group peak is the new cgroup's `memory.peak` (includes charged page cache and the small worker); max RSS is the highest single-process peak, not the sum. RSS can exceed group peak when resident file pages are charged outside the scope. Staging, scope startup, cache warmup, and checksum execution are off the clock.
- No stock gate class provides all-core exclusion. With the host idle and owner approval, the timed session runs directly, **not admitted by `heavy.sh`**. Each round runs both widths and tiers, rotating lane order between rounds. Before every round, `heavy.sh status` must show no holders and 1-minute load must be below 1.5. The runner records load before/after and watches the gate directory for even short-lived holding tickets; a holder invalidates the round. This is observation, not exclusion (`test` jobs and ungated activity do not issue tickets).

### Results

Five accepted rounds, zero discards; 1,020 checksum checks across 170 distinct project seeds. One-minute load before → after: 1.19 → 83.19, 1.20 → 82.98, 1.28 → 85.52, 1.21 → 109.34, 1.17 → 77.02. The bursts themselves drive up runnable load; the runner waits for it to decay between rounds. [Raw receipt](receipt.json) has all samples and load averages.

Median [min, max]; ratios are lane / Kova for the same width, tier and phase. CPU is aggregate seconds, so it can exceed wall time. Memory is MiB.

| Lane | K | Tier | Cold wall s | Cold CPU s | Cold group peak MiB | Cold max RSS MiB | Edit wall s | Edit CPU s | Edit group peak MiB | Edit max RSS MiB |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| Kova | 1 | dev | 0.162 [0.153, 0.166] | 0.151 [0.149, 0.155] | 77.969 [77.316, 78.320] | 82.348 [82.250, 82.387] | 0.162 [0.160, 0.168] | 0.152 [0.150, 0.157] | 77.984 [77.734, 78.402] | 82.199 [82.082, 82.523] |
| Go | 1 | dev | 0.198 [0.189, 0.202] · 1.220× | 1.227 [1.218, 1.264] · 8.108× | 258.895 [220.832, 282.129] · 3.320× | 71.637 [69.332, 72.641] | 0.125 [0.125, 0.130] · 0.777× | 0.274 [0.271, 0.281] · 1.808× | 55.543 [55.156, 56.801] · 0.712× | 69.570 [68.988, 70.305] |
| Rust | 1 | dev | 0.603 [0.597, 0.606] · 3.718× | 1.063 [1.039, 1.069] · 7.025× | 128.785 [127.898, 129.812] · 1.652× | 208.320 [203.699, 208.957] | 0.165 [0.164, 0.179] · 1.024× | 0.217 [0.216, 0.230] · 1.434× | 91.027 [90.445, 91.395] · 1.167× | 157.402 [157.035, 157.883] |
| Kova | 16 | dev | 0.366 [0.363, 0.384] | 3.688 [3.645, 3.814] | 812.219 [792.949, 815.098] | 82.496 [82.461, 82.562] | 0.364 [0.351, 0.373] | 3.717 [3.586, 3.800] | 818.336 [812.293, 826.156] | 82.504 [82.457, 82.539] |
| Go | 16 | dev | 1.937 [1.917, 1.956] · 5.296× | 22.433 [22.134, 22.550] · 6.083× | 2,586.730 [2,484.230, 3,557.734] · 3.185× | 71.094 [70.434, 72.047] | 0.523 [0.512, 0.528] · 1.437× | 5.780 [5.644, 5.852] · 1.555× | 594.824 [558.598, 612.402] · 0.727× | 72.551 [70.121, 74.074] |
| Rust | 16 | dev | 2.434 [2.384, 2.440] · 6.656× | 25.961 [25.707, 25.979] · 7.039× | 1,306.352 [1,227.754, 1,476.980] · 1.608× | 221.191 [214.145, 222.375] | 0.503 [0.498, 0.505] · 1.384× | 5.313 [5.229, 5.332] · 1.430× | 1,062.652 [1,030.168, 1,097.141] · 1.299× | 160.750 [159.820, 161.367] |
| Kova | 1 | release | 0.590 [0.584, 0.594] | 0.577 [0.571, 0.585] | 84.012 [83.691, 84.344] | 88.113 [87.910, 88.316] | 0.584 [0.577, 0.593] | 0.571 [0.570, 0.581] | 83.883 [83.590, 84.488] | 88.203 [88.039, 88.348] |
| Go | 1 | release | 0.199 [0.191, 0.201] · 0.337× | 1.255 [1.228, 1.285] · 2.172× | 256.742 [254.977, 285.453] · 3.056× | 71.637 [70.871, 72.461] | 0.128 [0.125, 0.133] · 0.220× | 0.281 [0.273, 0.285] · 0.493× | 55.703 [55.570, 56.539] · 0.664× | 70.461 [69.129, 72.223] |
| Rust | 1 | release | 2.336 [2.331, 2.353] · 3.958× | 15.803 [15.735, 15.944] · 27.365× | 459.125 [447.445, 460.590] · 5.465× | 509.270 [497.547, 510.348] | 2.305 [2.279, 2.306] · 3.946× | 15.749 [15.690, 15.771] · 27.581× | 446.270 [434.957, 459.949] · 5.320× | 497.039 [485.270, 510.480] |
| Kova | 16 | release | 1.317 [1.292, 1.499] | 14.144 [13.978, 14.386] | 901.445 [887.551, 914.656] | 88.402 [88.379, 88.410] | 1.331 [1.256, 1.490] | 14.144 [13.881, 14.332] | 898.871 [891.496, 932.098] | 88.383 [88.336, 88.426] |
| Go | 16 | release | 1.949 [1.947, 1.978] · 1.480× | 22.628 [22.422, 23.042] · 1.600× | 2,786.484 [2,721.539, 3,488.109] · 3.091× | 72.742 [70.969, 73.969] | 0.522 [0.516, 0.530] · 0.392× | 5.796 [5.756, 5.864] · 0.410× | 574.891 [551.973, 613.246] · 0.640× | 72.445 [71.211, 74.426] |
| Rust | 16 | release | 28.478 [28.395, 28.524] · 21.628× | 333.100 [332.382, 333.777] · 23.550× | 5,396.234 [5,115.918, 5,629.660] · 5.986× | 529.551 [517.699, 545.820] | 28.424 [28.348, 29.532] · 21.351× | 333.029 [328.687, 334.960] · 23.546× | 5,584.238 [4,328.867, 5,697.234] · 6.213× | 532.906 [424.023, 538.746] |

- Go is faster by wall time than Kova for a single release cold build (0.199 s vs 0.590 s), but spends more CPU (1.255 s vs 0.577 s). At K=16, Kova has the lower cold release wall and CPU.
- Even with warm std, Go's cold package builds are substantially more expensive than its edits. Go beats Kova on edit group peak at both widths, and on release edit wall and CPU at both widths. Rust dev's edit is close to Kova at K=1. Kova edit costs look like cold costs in this workload; Rust release also barely changes.

### Fairness notes

- **Build tiers are the shipping defaults, not equal optimisation budgets.** Go has one optimised build: this asks it to optimise against Kova dev and Rust dev, which can favour the latter two in build cost, not in output runtime performance. Rust release uses LLVM's normal release pipeline; Kova release uses its native optimiser/linker. These numbers do not hold runtime speed, checks, debug info or binary size constant, and do not establish which compiler would win at matched output quality. Kova's cheaper release pipeline can favour it in a comparison with Rust release. The installed Go uses `nodwarf5` (older DWARF format); the effect on Go's build costs is unmeasured.
- **Unit boundaries differ on purpose.** Go's 10 packages compile/cache independently; Rust's 10 modules form one crate; Kova's 10 modules use its own compiler and shared store. Not changing the edited unit's public surface still lets Go reuse cached packages at edit time, which favours Go against a Rust crate rebuild. Rust dev keeps Cargo's default incremental state. Any sharing of std/builtins/generic helpers is the toolchain's own; the app bodies and Go package inputs are distinct, not cloned cache hits.
- **Build inputs are equivalent, not identical.** Layout and spelling are language-specific: Go uses a tagged struct in place of a payload enum (and needs an invalid-tag default), Rust and Kova have a native payload enum; all implement the same three operations. Std containers and printing have their normal toolchain costs. End-user build cost includes the language's checks, container implementation, link and driver overhead; tiny line-count differences do not imply identical front-end work. There is no controlled direction for this shape outside this workload.
- **Concurrency is normal, not harmonised.** Each tool chooses its workers and lock protocol. Cargo can wait for its normal shared package cache lock even offline, which can favour Kova and Go over Rust at K=16. Artificially splitting `CARGO_HOME`, pinning CPUs, or limiting jobs would hide default behaviour. Idle-start guarding is not OS isolation; background interference/page-cache charging can affect any lane. Some host swap I/O was observable during the session (not attributed to builds). Lane rotation and ranges expose variation rather than attributing it all to a compiler.


## Worktree-swarm lifecycle: fairness notes

The lifecycle (`swarm.py`, described in the [README](README.md)) has [results](#worktree-swarm-lifecycle-results) from its headline run, after these notes and the real program's. `swarm_report.py` renders its tables, `--headline SIZE K` one cell's summary, and `--headline` the page of a [headline run](README.md#headline-run).

- **A std-only program is Cargo's lightest case.** There are no crates to compile, so a new worktree's `target/` holds only the program. A real Rust project compiles its dependencies again in every worktree with its own `target/`, in time and disk; the default Rust lane's first build and worktree disk here are a lower bound. Go's module and build caches are machine-wide, so a real Go project's dependencies would mostly be cache hits after the first worktree.
- **The Rust program is one crate.** Each module of the Go program is a package that compiles, caches and tests on its own; the Rust program's modules form one crate, so every edit recompiles that crate (incrementally): for `cargo build` in the build loop, as its test harness for `cargo test` in the test loop. A Rust project of 50k lines is often split into a workspace of crates, which would rebuild and relink less per edit; this layout can favour Kova against Rust, more at larger sizes.
- **Tuned lanes are reported beside the defaults, never instead.** `go-trimpath` lets worktrees share Go's package cache entries, which the default can't: without `-trimpath`, Go's action ID includes the package directory. `rust-shared` points every worktree at one Cargo build directory; concurrent worktrees then get each other's binaries (Cargo fingerprints by modification time, and each worktree's units hash the same), reproduced with a literal shared `CARGO_TARGET_DIR` too. It runs at K=1 only, where its builds are correct.
- **Each toolchain's defaults stay on.** `go build` stamps version-control information, which runs Git in every build. `go test` runs a subset of `go vet` and caches passing results per package, keyed by the package's directory unless `-trimpath`; `kova test` replays a passing test that takes no `Io` while the code it reaches compiles to the same bytes, across the machine, so a new worktree's first test run replays what the main checkout passed and an edit reruns only the tests that reach it (the generated tests take no `Io`); `cargo test` runs every test of the crate after any edit. These costs and savings are part of each lane's loop. A test-loop run counts the tests each test command ran, per lane, for the first test run and after each kind of edit: `swarm_report.py` prints them per size under "tests run per test command", and the headline page in the last rows of its step table. A receipt from before the count has no such rows. No lane wraps its compiler in a build cache: sccache, the usual one for Rust, can't cache a crate that links an executable, or an incremental build, so it would save nothing for the one-crate generated program or the real program.
- **Each loop runs one command per edit, the same kind in every lane.** The build loop builds after each edit (`kova build`, `go build`, `cargo build`). The test loop runs only each lane's test command (`kova test`, `go test ./...`, `cargo test`), with no build before it: the edit loop builds no executable in any lane, and each test command compiles what its tests reach (with more than one test per unit, one test reaches every module). The release build at each task's end is the task's only build of an executable in the test loop, and the same in both loops.
- **The tests check determinism only.** Every test calls a module's `evaluate` twice on its own input and compares; with `--tests-per-unit` above 1, one more test calls every module in turn. Running them takes microseconds, so what the test loop prices is building and starting the tests, not running them.
- **Every binary a task builds is checked inside the measurement.** After each build the task runs the binary and compares its checksum, which every edit changes, so a binary left from before the edit fails the step; this time and CPU count in every lane alike. In the build loop that is every edit's binary. The test loop builds none until the release build at the task's end, which is checked the same way against the last edit's checksum, so every lane's final program agrees (the release table's wall to the last task and the step table's release row include the check, its CPU and build-wall columns don't, in both loops); the tests themselves check determinism, not the checksum. The edits before the last are the build loop's to check: it makes the same edits for the same seeds and checks every edit's binary in every lane (its smoke run, in the README, does so in minutes). No build is added to the test loop for the check, on the clock or off it.
- **A failed worktree add is retried.** Concurrent `git worktree add` on one repository can fail when another add is in progress; the harness retries it after a short random pause, on the task's clock, the same in every lane, and the tables count the retried adds.
- **Disk is files' allocated bytes (`st_blocks`), a hard-linked file once per directory measured, directories not counted.** On btrfs that is each file's size rounded up to its 4 KiB blocks: compression and extents shared by a reflinked copy don't lower it, so it is the space an uncompressed filesystem without sharing would use (ext4; APFS and NTFS by default), the same rule for every lane; the receipt also has logical bytes and the filesystem type. Receipts taken on btrfs with `compsize` allowed also record what the disk holds after its compression (named from the mount options, such as `zstd:1`), an extent shared between files counted once, per worktree, for the machine-level state and for the K worktrees and that state read together, after the development loop and at the tasks' end (older receipts have it at the tasks' end only, and their total after the development loop is the sum of the single readings, or not given where the lane's worktrees share extents, as Blood's do, since the sum counts those once per worktree; Zig's at K=16 is a sum that couldn't be checked for this, because its release builds ran out of memory before the reading that would show it); their tables show it beside the allocated bytes as "on disk here". That figure is this host's: another filesystem, or another compression level, holds a different amount. Git's per-worktree metadata and object store aren't counted (the same for every lane), nor Cargo's home directory (a std-only build writes only its lock and usage database there). A worktree is measured with its sources after the development loop, before the release builds (the headline page's table and the project README's), and at its task's end, after the release build (the tables below): there Rust's two profiles both count, Kova keeps each tier's output apart, and Go's release build replaces its development binary. Machine-level disk is the growth of the lane's cross-project state over the K tasks: Kova's cache directory, `GOCACHE`, Zig's global cache, or the shared Cargo build directory. Go keeps its compiled packages there, so a Go worktree holds little more than its binary; Kova keeps there what later checks, builds and tests of a program reuse, its compiled code included, shared by a repository's worktrees; the default Rust lane keeps everything in the worktree and has no machine-level state (none). A swarm's total is K worktrees plus the machine-level growth. Every cell of a Go or Kova lane starts from its own copy of the warmed cache. Neither cache evicts within a cell unless Kova's grows past its limit (`KOVA_CACHE_MIB`, 4 GiB by default); Go trims entries by age only.
- **Group peak memory is shown with and without page cache.** Group peak is the scope's `memory.peak`: all the memory charged to the K tasks at once, which is their processes' memory, the kernel's memory on their behalf (kernel stacks, page tables, slab) and the page cache of the files they read and write, so a lane that writes more output (Rust's `target/` in every worktree) counts more, though the kernel could drop those pages under pressure. Group peak process memory is the highest sum, in one read of the scope's `memory.stat`, of `anon` (anonymous mappings: the processes' heaps and stacks), `shmem` (in-memory files and shared memory), `kernel_stack` and `pagetables`: the memory the processes hold themselves, which the kernel can't drop while they run. `shmem` is in it because Kova keeps code there: `kova test` and `kova run` send each program or test to a fresh helper process as a sealed in-memory file, which the helper maps without writing to it while it copies and relocates the code into anonymous memory, so during a run the program is in both counters. It leaves out the page cache of files on disk (the tools' own executables and libraries included) and the rest of the kernel's memory (slab, which holds the kernel's caches of files and directories, and sockets); Group peak includes them, so it bounds process memory from above. The receipt also records each of the four fields' own sampled peak. The harness's worker process is in both columns, the same in every lane. No process memory leaves the count for swap: the scope runs with `MemorySwapMax=0`, and the worker refuses a scope whose `memory.swap.max` isn't 0 (zswap needs swap space too). A thread of the worker reads `memory.stat` every 5 ms from before the tasks start until the last one ends; a spike between two reads is missed, so the column is a lower bound of the true peak, and a lane whose processes live a few milliseconds is more likely to have a spike missed than one whose processes live for seconds. The thread is not part of any timed command: each command's CPU is its own and its waited-for descendants' (`wait4`), so the thread's CPU counts in no lane, and it takes the same small share of one CPU per second in every lane. The headline and the tables show both columns. Temporary files (`TMPDIR`) go to the cell's scratch, on the worktrees' disk-backed filesystem, so they are charged the same way in every lane; and written files are flushed (`sync`) before the development loop and before the release builds, so writing back the main checkout's build or the loop's output doesn't fall in the next timed window.
- **The headline run records the host's state instead of waiting for an idle one.** The full run waits for a 1-minute load below 1.5 before each round and reruns a cell during which a `tools/heavy.sh` ticket was held; the headline starts only with every logical CPU of the host and no ticket holder, then runs each cell once and keeps it. Its page marks a cell during which a ticket holder appeared, or during whose development loop or release builds the host's other processes used more than 5% of its CPU time (every process's CPU time, summed over the top-level control groups, less the cell's own), and prints the highest load average seen. The load average itself marks nothing: the benchmark's own 16 tasks keep it high for minutes after their cell, so it would mark the next cell for the benchmark's own work. The kernel's own threads count in neither: much of their work during a cell is the cell's own (on btrfs with compression, writing back each GiB the tasks write costs them 2–5 CPU seconds, which at a few GiB a minute would mark a lane that writes much, Rust's, for its own output). A desktop session's own processes and services used 1–2% of a 12-CPU host in 10 s readings, so 5% marks other work, not an idle desktop. A mark says the cell shared the host, not how much its numbers moved; work that uses little CPU but much memory bandwidth or disk goes unmarked.
- **Headline times are the development loop.** The release build at each task's end is reported in its own table; tasks per hour is K × 3,600 over the wall to the last task's development loop, so a lane with a slow release build (Rust's) is not charged for it in the headline.

## Worktree-swarm lifecycle on a real program: fairness notes

The lifecycle also runs on ape, a real program (`--sizes ape`), in a section of its own after the generated program's; the headline stays the generated program's. ape is a command-line task board kept as Markdown files in a git repository ([the original](https://github.com/AaronCQL/ape), MIT). Its results come from the [earlier headline run](#worktree-swarm-lifecycle-an-earlier-headline-run), after that run's tables of the generated program.

- **One original, two ports by this benchmark's authors.** The [Go version](../../bench/ape/go/README.md) is the original's source at one commit, unchanged. The [Rust](../../bench/ape/rust/README.md) and [Kova](../../bench/ape/kova/README.md) versions are ports of it, written for this comparison by the authors of Kova and of this benchmark. All three use their standard library only. Equivalence is checked two ways: every Go unit test has a test of the same name in each port (snake_case in Rust) with the same cases and assertions, and the original's end-to-end suite, unmodified, runs once per run before any cell, off the clock, against each lane's unedited development and release builds; a lane whose binary fails it is reported red and not timed. Each port's README lists where its behaviour or tests differ.
- **Program size.** Lines that are neither blank nor comments, program and unit tests apart, the end-to-end suite in neither: Go 2,910 and 3,700 (101 tests), Rust 3,303 and 5,094 (102), Kova 3,674 and 4,094 (102). Rust's extra test is the helper process of a locking test; Kova's checks its embedded text against the original's files. Each formatter wraps at 100 columns where `gofmt` doesn't wrap, which spreads the ports over more lines. The report prints these counts.
- **Kova's port carries its embedded text as constants.** Kova has no file embedding yet, so the original's five Markdown files (`go:embed` in Go, `include_str!` in Rust) are multiline string constants in one Kova module, compiled in every Kova build; their 255 counted lines are left out of Kova's program count, as the files are out of the others'.
- **The edits are the same in every language.** Each task makes 20 edits in a seeded order: 12 to messages built by the board module's `Build` (only the commands use the board module), 4 to messages of the `task` module (the board and the commands use it), alternating between its validation of a task's labels and its parser of a task's file, and 4 that add or remove a separator parameter of `task`'s function that joins task IDs, updating every caller (three in the board module, five in the commands, one in a test). A body edit numbers one message with a two-digit value; a signature edit also numbers the arrow of a message the commands print. Every edit updates, in the same step, each unit test and test file that checks the text it changes, so the tests stay green. One description per edit applies to all three languages: each piece of text it replaces must occur its given number of times in its file and nowhere else, so a version that drifted fails the edit instead of getting a different one. Values are seeded per task as the generated program's are. The edit set was checked once per language off the clock: after each edit the build succeeds, the unit tests pass, the source is as the language's formatter writes it, and with only the program's side of the edit applied the tests fail.
- **What a task checks.** After each build the task runs `ape version` and requires the executable to have been rewritten; in the test loop, which builds only at the task's end, the unit tests check each edit's text. In the build loop nothing beyond the build checks an edit, so the real program's cells are meant for the test loop.
- **No body edit reaches an inlined function.** The edited messages sit in long functions. In Go, a body edit outside a function the compiler inlines into other packages leaves the package's export data unchanged, so the packages that import it are not recompiled, only relinked; an edit to a small function other packages call, as half the generated program's core edits are, would recompile them. This favours Go's edit builds; Rust compiles the program as one crate and Kova compiles all of it in every build either way.
- **The test command runs the unit tests only.** The Go lane's repository leaves out the original's `e2e/` directory, the end-to-end suite above, so each tool's default test command (`go test ./...`, `cargo test --offline`, `kova test .`) runs the unit tests and nothing else in every lane.
- **Most of the test time is git, the same work in every language.** Most of ape's unit tests create temporary git repositories and run git, as the program does for every write; others run `flock` or `touch`, or take a file lock. That work is the same in each language and large beside running the program's own code. How each tool runs tests differs: Go runs each package's test binary as its own process, packages in parallel; Cargo runs one binary's tests on parallel threads; Kova runs each test in a helper process. A separate step after each cell, off the clock, splits the test command where the tool allows it: in one worktree it makes three more edits, one of each kind, and runs the build, then a command that builds the tests without running any (`go test -run=^$ ./...`, which also starts each test binary with no test selected; `cargo test --offline --no-run`), then the test command, whose cost is then mostly running the tests. `kova test` has no build-only mode, so for Kova the step reports the whole command. The loop itself always runs each tool's test command unchanged.
- **Each tool replays passing tests in its own way, and the report counts what ran.** `go test` replays a package's passing result when its test binary and the files and environment variables its tests read are unchanged, so after an edit only the packages that depend on the edited one run again. `kova test` replays a passing test whose code is unchanged unless it takes the real `Io`; ape's tests that run git, files or processes take it and always run (30 of the 102 tests are replayed on an unchanged rerun). `cargo test` replays nothing. Kova's replays, and those of Go with `-trimpath`, are machine-wide, so a new worktree's first test command replays what the main checkout's passed; default Go keys them by directory too, so it doesn't. These are each tool's defaults; the report gives the number of tests that ran after the first build and after each kind of edit, per lane.
- **One environment for every lane.** The Kova tests can't set their own process environment, which git inherits, and refuse to run git without exactly `GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 XDG_CONFIG_HOME=/dev/null` and a fixed author and committer name and email; the Go and Rust tests set the same in their own process or on each git command. The harness exports these seven variables in every lane of every program, and turns off git's automatic maintenance (`maintenance.auto=false`, through `GIT_CONFIG_COUNT`): after a commit, git otherwise starts a detached maintenance process that no measured command waits for, so its CPU would count in no lane; the harness refuses a command that leaves such a process, and ape's tests commit in every language alike. With `XDG_CONFIG_HOME` pointing nowhere, git reads no user configuration and Go no per-user settings file (`go env -w`), so each toolchain's defaults apply, and Go writes none of the telemetry counters it keeps there by default (its `local` mode), which spares each Go command a little work it does on a default install. The generated program's lanes run with the same environment; its tests run no git, so there the variables reach only the git that `go build` runs to stamp version information, and Go's telemetry. The tests' temporary repositories go to the cell's scratch directory (`TMPDIR`), on the worktrees' disk, in every lane.
- **A failed test fails its cell; it is never retried.** Some of ape's tests race commits against git on purpose and give the race 15 s to settle, as the original does; under heavy load a test can run out of it. A test command that fails, like any command that fails or prints the wrong output, stops the cell's other tasks; the cell goes into the receipt as failed, with the failed step and its logs, and the run goes on with the other cells. The report lists every failed step and marks the rows of a cell that has one, whose phase is left out of the numbers: a failure is reported, not hidden by a retry that passes. This holds for the generated program too.
- **The same program in every cell.** Unlike the generated program, ape's source is the same in every cell and round; only the edits' seeded values differ. Every cell still starts from its own copy of the warmed caches, which never saw ape, and the end-to-end check builds with caches of its own.

## Worktree-swarm lifecycle: results

From the [headline run](README.md#headline-run), in four runs on the same host: Go and Rust, stored as [`swarm-headline.json.gz`](../results/swarm-headline.json.gz), and Zig and C++, stored as [`swarm-headline-zig-cpp.json.gz`](../results/swarm-headline-zig-cpp.json.gz), both on 2026-12-15; then Kova, measured again on 2026-12-24 with a later compiler, stored as [`swarm-headline-kova.json.gz`](../results/swarm-headline-kova.json.gz), and Blood, measured alone the same day, stored as [`swarm-headline-blood.json.gz`](../results/swarm-headline-blood.json.gz). The first receipt also has Kova's cells of 2026-12-15, which the later ones replace. Rendered together by `swarm_report.py ../results/swarm-headline.json.gz --with ../results/swarm-headline-zig-cpp.json.gz --later ../results/swarm-headline-kova.json.gz --later ../results/swarm-headline-blood.json.gz`. Its page for readers, [SWARM-HEADLINE.md](../results/SWARM-HEADLINE.md), gives the same numbers to three significant figures, with each step of a task and disk after the development loop at K=16, and the notes on the Zig, C++ and Blood lanes. The cells, three rounds of each: the test loop (each lane's test command alone after each edit) with 10 tests per unit, on the 50k program with Kova, Go, Rust, Zig, C++ and Blood at K=1 and 16, and with Kova alone at K=1 on `hello`, 1k and 10k, which gives the Kova floor per task at the end. K=4, the tuned lanes and ape are the full run's; an earlier headline run measured them, [below](#worktree-swarm-lifecycle-an-earlier-headline-run). Ratios are lane / Kova at the same width.

The lanes ran in 4 runs on the same host, not all on the same day or from the same checkout of this repository: run 1, Go and Rust (and Kova with the earlier compiler `4a37c1496` (ReleaseFast): run 3's cells replace those), started 2026-12-15 11:40 at checkout `4a37c1496865`, 37 minutes; run 2, Zig and C++, started 2026-12-15 12:19 at checkout `4a37c1496865`, 47 minutes; run 3, Kova, started 2026-12-24 15:32 at checkout `f82522efa366`, 1.3 minutes; run 4, Blood, started 2026-12-24 16:59 at checkout `1168fe08dbe3`, 6.8 minutes; headline runs (`--headline`). Test run after each edit; 3 rounds per cell. Kova compiler `1b049660b` (release), built from its bootstrap seed, at benchmark checkout `f82522efa366`. Toolchains: go version go1.26.10-X:nodwarf5 linux/amd64; rustc 1.98.0 (88d9e12ae 2026-08-18); cargo 1.98.0 (797e8a9bc 2026-08-05); Zig 0.17.1; c++ (GCC) 15.3.1 20260722 (Red Hat 15.3.1-1); cmake version 3.31.11; Ninja 1.13.1; Blood 0.0.19 with clang version 21.1.8 (Fedora 21.1.8-6.fc43); git version 2.56.0. Host: AMD Ryzen 5 8600G w/ Radeon 760M Graphics, every one of its 12 logical CPUs available to the tasks; 30.4 GiB of memory; Linux 7.2.13-100.fc43.x86_64; worktrees on btrfs (compress=zstd:1). Cells ran one at a time. No cell ran beside other work: no `tools/heavy.sh` ticket holder before, during or after any cell, and the host's other processes used at most 2.4% of its CPU time during any cell's development loop or release builds (a cell is marked above 5%). Group peak process memory is read every 5 ms, so it is a lower bound; what each memory column counts: the fairness notes.

### 1k: development loop

| Lane | K | Task wall s (median) | Task wall s (p95) | Wall to last s | Total CPU s | Group peak MiB | Group peak process memory MiB | Tasks/hour | First test run s (median) | Edit test run s (median) |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| Kova | 1 | 0.455 | 0.456 | 0.455 [0.449, 0.456] | 0.760 [0.757, 0.761] | 61.199 [59.223, 62.137] | 52.367 [51.875, 57.945] | 7,911 | 0.016 | 0.021 |

### 1k: release build at the end

| Lane | K | Wall to last s | Total CPU s | Group peak MiB | Group peak process memory MiB | Build wall s (median) |
| --- | --- | --- | --- | --- | --- | --- |
| Kova | 1 | 0.034 [0.034, 0.036] | 0.029 [0.029, 0.029] | 33.594 [33.348, 33.746] | 32.457 [32.438, 32.461] | 0.033 |

### 1k: disk at the end of the tasks (allocated MiB, and on disk here)

Allocated bytes are uncompressed: what a filesystem that doesn't compress (ext4; APFS and NTFS by default) holds for these files. On disk here (btrfs zstd:1): what this host's disk holds for the same files after its filesystem compressed them, an extent shared between files (a copy the filesystem cloned) counted once, read with `compsize`. Three things weigh on it beside the files' contents. Go's linker reserves its executable's space before writing it, and btrfs doesn't compress data written into reserved space; each cell keeps its temporary files on the same disk, so `go build` moves the executable into the worktree as the linker wrote it, uncompressed (with temporary files on another filesystem, such as a `/tmp` in memory, `go build` copies it and the copy compresses). Zig's linker rewrites its executables in place, a few blocks at a time; btrfs marks such a file not to compress and keeps an extent whole while any of its blocks is in use, so a Zig worktree holds more on disk here than its allocated bytes. And the generated program's modules are near-copies of one another, so Kova's executable of it, much of whose machine code repeats, compresses far more than a real program's would.

| Lane | K | Sources per worktree MiB | Tool output per worktree MiB | Worktree MiB | Worktree on disk here (btrfs zstd:1) MiB | Machine-level growth MiB | Machine-level growth on disk here (btrfs zstd:1) MiB | Main checkout output MiB |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| Kova | 1 | 0.078 | 0.250 | 0.328 | 0.118 | 0.012 | 0.014 | 0.301 |

### 1k: tests run per test command (median [min, max] of all)

Each tool's default replays passing tests its own way, so the lanes' test commands run different numbers of tests: `go test` replays a package whose test binary and inputs are unchanged, `kova test` a test that takes no real `Io` and whose code is unchanged, `cargo test` none. Kova's replays and those of Go with `-trimpath` are machine-wide, so a new worktree replays what the main checkout passed.

| Lane | K | First run in the worktree | After a leaf edit | After a core edit | After a signature edit |
| --- | --- | --- | --- | --- | --- |
| Kova | 1 | 0 [0, 0] of 41 | 11 [11, 11] of 41 | 26 [11, 41] of 41 | 21 [21, 21] of 41 |

### 10k: development loop

| Lane | K | Task wall s (median) | Task wall s (p95) | Wall to last s | Total CPU s | Group peak MiB | Group peak process memory MiB | Tasks/hour | First test run s (median) | Edit test run s (median) |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| Kova | 1 | 0.697 | 0.712 | 0.697 [0.689, 0.712] | 1.217 [1.217, 1.238] | 80.133 [80.000, 86.520] | 75.992 [75.504, 81.156] | 5,163 | 0.011 | 0.031 |

### 10k: release build at the end

| Lane | K | Wall to last s | Total CPU s | Group peak MiB | Group peak process memory MiB | Build wall s (median) |
| --- | --- | --- | --- | --- | --- | --- |
| Kova | 1 | 0.127 [0.127, 0.136] | 0.122 [0.122, 0.124] | 65.875 [65.598, 66.059] | 64.219 [64.207, 64.238] | 0.126 |

### 10k: disk at the end of the tasks (allocated MiB, and on disk here)

Allocated bytes are uncompressed: what a filesystem that doesn't compress (ext4; APFS and NTFS by default) holds for these files. On disk here (btrfs zstd:1): what this host's disk holds for the same files after its filesystem compressed them, an extent shared between files (a copy the filesystem cloned) counted once, read with `compsize`. Three things weigh on it beside the files' contents. Go's linker reserves its executable's space before writing it, and btrfs doesn't compress data written into reserved space; each cell keeps its temporary files on the same disk, so `go build` moves the executable into the worktree as the linker wrote it, uncompressed (with temporary files on another filesystem, such as a `/tmp` in memory, `go build` copies it and the copy compresses). Zig's linker rewrites its executables in place, a few blocks at a time; btrfs marks such a file not to compress and keeps an extent whole while any of its blocks is in use, so a Zig worktree holds more on disk here than its allocated bytes. And the generated program's modules are near-copies of one another, so Kova's executable of it, much of whose machine code repeats, compresses far more than a real program's would.

| Lane | K | Sources per worktree MiB | Tool output per worktree MiB | Worktree MiB | Worktree on disk here (btrfs zstd:1) MiB | Machine-level growth MiB | Machine-level growth on disk here (btrfs zstd:1) MiB | Main checkout output MiB |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| Kova | 1 | 0.441 | 0.562 | 1.004 | 0.190 | 0.074 | 0.043 | 0.883 |

### 10k: tests run per test command (median [min, max] of all)

Each tool's default replays passing tests its own way, so the lanes' test commands run different numbers of tests: `go test` replays a package whose test binary and inputs are unchanged, `kova test` a test that takes no real `Io` and whose code is unchanged, `cargo test` none. Kova's replays and those of Go with `-trimpath` are machine-wide, so a new worktree replays what the main checkout passed.

| Lane | K | First run in the worktree | After a leaf edit | After a core edit | After a signature edit |
| --- | --- | --- | --- | --- | --- |
| Kova | 1 | 0 [0, 0] of 101 | 11 [11, 11] of 101 | 56 [11, 101] of 101 | 31 [31, 31] of 101 |

### 50k: development loop

| Lane | K | Task wall s (median) | Task wall s (p95) | Wall to last s | Total CPU s | Group peak MiB | Group peak process memory MiB | Tasks/hour | First test run s (median) | Edit test run s (median) |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| Kova | 1 | 1.736 | 1.869 | 1.736 [1.701, 1.869] | 3.271 [3.255, 3.438] | 137.680 [136.676, 142.246] | 125.750 [122.922, 127.164] | 2,073 | 0.034 | 0.081 |
| C++ | 1 | 43.802 · 25.225× | 43.927 | 43.802 [43.587, 43.927] | 149.930 [148.936, 151.730] · 45.839× | 917.992 [915.516, 919.410] · 6.668× | 846.828 [842.676, 850.867] · 6.734× | 82 | 3.545 | 1.653 |
| Rust | 1 | 18.649 · 10.740× | 18.750 | 18.649 [18.575, 18.750] | 34.666 [34.597, 34.853] · 10.599× | 390.746 [388.613, 398.594] · 2.838× | 336.477 [333.562, 337.344] · 2.676× | 193 | 3.012 | 0.767 |
| Zig | 1 | 25.729 · 14.817× | 25.788 | 25.729 [25.729, 25.788] | 47.186 [46.828, 47.304] · 14.426× | 912.523 [911.812, 914.066] · 6.628× | 178.730 [178.305, 185.801] · 1.421× | 140 | 1.906 | 1.188 |
| Go | 1 | 25.976 · 14.960× | 26.368 | 25.976 [25.808, 26.368] | 263.969 [261.967, 268.773] · 80.704× | 816.957 [767.324, 819.918] · 5.934× | 358.469 [346.457, 359.605] · 2.851× | 139 | 2.163 | 0.673 |
| Blood | 1 | 12.103 · 6.970× | 12.471 | 12.103 [12.064, 12.471] | 24.303 [24.295, 24.830] · 7.430× | 387.750 [384.824, 389.570] · 2.816× | 333.750 [331.195, 335.125] · 2.654× | 297 | 1.093 | 0.537 |
| Kova | 16 | 7.606 | 7.905 | 7.787 [7.728, 7.934] | 85.543 [85.267, 86.455] | 1,112.195 [1,072.359, 1,165.742] | 974.262 [927.562, 1,044.922] | 7,397 | 0.095 | 0.348 |
| C++ | 16 | 251.269 · 33.038× | 253.029 | 251.556 [249.378, 253.293] | 2,857.830 [2,841.925, 2,865.634] · 33.408× | 12,372.883 [11,307.477, 12,568.172] · 11.125× | 12,208.973 [11,140.457, 12,453.672] · 12.532× | 229 | 38.333 | 10.055 |
| Rust | 16 | 67.981 · 8.938× | 68.733 | 68.637 [68.630, 68.849] | 778.120 [776.967, 780.190] · 9.096× | 5,457.176 [5,079.715, 5,508.098] · 4.907× | 4,766.695 [4,503.527, 4,772.340] · 4.893× | 839 | 12.280 | 2.783 |
| Zig | 16 | 100.200 · 13.175× | 101.825 | 100.546 [99.937, 101.882] | 1,125.248 [1,122.071, 1,137.287] · 13.154× | 13,649.160 [13,474.145, 13,796.727] · 12.272× | 2,426.816 [2,420.758, 2,513.219] · 2.491× | 573 | 7.930 | 4.618 |
| Go | 16 | 409.042 · 53.782× | 413.507 | 411.042 [410.284, 414.226] | 4,635.052 [4,623.378, 4,678.405] · 54.184× | 9,666.125 [9,554.457, 10,548.199] · 8.691× | 5,103.859 [4,843.430, 5,195.332] · 5.239× | 140 | 38.073 | 15.487 |
| Blood | 16 | 42.071 · 5.532× | 42.958 | 42.978 [42.510, 43.018] | 483.253 [480.224, 486.422] · 5.649× | 5,403.812 [5,087.406, 5,570.098] · 4.859× | 4,523.535 [4,382.605, 4,739.289] · 4.643× | 1,340 | 8.193 | 1.554 |

Kova at K=16: 2 of 48 worktree adds retried (2 retries), on the task's clock.

C++ at K=16: 2 of 48 worktree adds retried (2 retries), on the task's clock.

Zig at K=16: 1 of 48 worktree adds retried (1 retry), on the task's clock.

Go at K=16: 2 of 48 worktree adds retried (2 retries), on the task's clock.

Blood at K=16: 4 of 48 worktree adds retried (4 retries), on the task's clock.

### 50k: release build at the end

| Lane | K | Wall to last s | Total CPU s | Group peak MiB | Group peak process memory MiB | Build wall s (median) |
| --- | --- | --- | --- | --- | --- | --- |
| Kova | 1 | 0.526 [0.525, 0.526] | 0.519 [0.519, 0.519] | 180.203 [173.191, 181.844] | 170.738 [159.566, 170.816] | 0.524 |
| C++ | 1 | 5.905 [5.868, 6.124] | 62.844 [62.363, 63.606] · 121.086× | 1,101.734 [1,092.988, 1,117.426] · 6.114× | 1,095.707 [1,086.016, 1,109.406] · 6.417× | 5.902 |
| Rust | 1 | 11.756 [11.678, 11.821] | 82.423 [82.115, 82.547] · 158.811× | 974.969 [974.875, 978.973] · 5.410× | 972.508 [972.496, 974.539] · 5.696× | 11.753 |
| Zig | 1 | 120.547 [119.464, 122.322] | 119.949 [118.833, 121.629] · 231.115× | 2,759.320 [2,729.656, 2,769.688] · 15.312× | 2,747.203 [2,717.551, 2,756.922] · 16.090× | 120.542 |
| Go | 1 | 0.133 [0.133, 0.139] | 0.238 [0.233, 0.248] · 0.458× | 64.059 [63.336, 64.383] · 0.355× | 56.645 [56.488, 57.469] · 0.332× | 0.129 |
| Blood | 1 | 4.581 [4.578, 4.589] | 23.241 [23.119, 23.317] · 44.780× | 462.328 [456.078, 462.379] · 2.566× | 405.188 [398.773, 405.344] · 2.373× | 4.578 |
| Kova | 16 | 1.592 [1.515, 1.599] | 16.534 [16.382, 16.766] | 2,443.125 [2,387.395, 2,456.746] | 2,044.559 [2,021.957, 2,055.992] | 1.386 |
| C++ | 16 | 100.105 [98.866, 100.786] | 1,155.666 [1,155.363, 1,161.654] · 69.896× | 15,509.223 [15,228.582, 16,085.953] · 6.348× | 15,417.867 [15,155.262, 16,027.926] · 7.541× | 99.853 |
| Rust | 16 | 140.236 [140.149, 140.360] | 1,634.478 [1,633.699, 1,634.703] · 98.854× | 10,556.074 [10,491.082, 10,666.613] · 4.321× | 10,537.461 [10,468.652, 10,646.031] · 5.154× | 139.488 |
| Zig (killed, out of memory, in 3 of 3 rounds) | 16 | — | — | — | — | — |
| Go | 16 | 0.481 [0.478, 0.487] | 5.037 [4.975, 5.061] · 0.305× | 666.051 [658.020, 674.738] · 0.273× | 632.305 [622.918, 645.012] · 0.309× | 0.437 |
| Blood | 16 | 49.669 [49.468, 49.737] | 570.402 [568.902, 571.111] · 34.498× | 6,665.066 [6,392.031, 6,669.078] · 2.728× | 5,780.633 [5,505.684, 5,815.867] · 2.827× | 48.911 |

### 50k: disk at the end of the tasks (allocated MiB, and on disk here)

Allocated bytes are uncompressed: what a filesystem that doesn't compress (ext4; APFS and NTFS by default) holds for these files. On disk here (btrfs zstd:1): what this host's disk holds for the same files after its filesystem compressed them, an extent shared between files (a copy the filesystem cloned) counted once, read with `compsize`. Three things weigh on it beside the files' contents. Go's linker reserves its executable's space before writing it, and btrfs doesn't compress data written into reserved space; each cell keeps its temporary files on the same disk, so `go build` moves the executable into the worktree as the linker wrote it, uncompressed (with temporary files on another filesystem, such as a `/tmp` in memory, `go build` copies it and the copy compresses). Zig's linker rewrites its executables in place, a few blocks at a time; btrfs marks such a file not to compress and keeps an extent whole while any of its blocks is in use, so a Zig worktree holds more on disk here than its allocated bytes. And the generated program's modules are near-copies of one another, so Kova's executable of it, much of whose machine code repeats, compresses far more than a real program's would.

| Lane | K | Sources per worktree MiB | Tool output per worktree MiB | Worktree MiB | Worktree on disk here (btrfs zstd:1) MiB | Machine-level growth MiB | Machine-level growth on disk here (btrfs zstd:1) MiB | Main checkout output MiB |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| Kova | 1 | 2.160 | 1.906 | 4.066 | 0.536 | 0.055 | 0.055 | 3.457 |
| C++ | 1 | 2.219 | 66.430 | 68.648 · 16.882× | 12.928 · 24.106× | — | — | 65.391 |
| Rust | 1 | 1.773 | 136.293 | 138.066 · 33.953× | 62.074 · 115.747× | — | — | 145.797 |
| Zig | 1 | 2.164 | 766.941 | 769.105 · 189.136× | 932.317 · 1738.447× | 0.000 · 0.000× | 0.000 · 0.000× | 121.090 |
| Go | 1 | 1.969 | 5.008 | 6.977 · 1.716× | 5.222 · 9.738× | 403.652 · 7381.071× | 55.388 · 1012.814× | 5.008 |
| Blood | 1 | 2.156 | 218.961 | 221.117 · 54.377× | 113.435 · 211.518× | 14.805 · 270.714× | 2.132 · 38.993× | 203.059 |
| Kova | 16 | 2.160 | 1.906 | 4.066 | 0.532 | 0.781 | 0.781 | 3.457 |
| C++ | 16 | 2.219 | 66.434 | 68.652 · 16.883× | 12.963 · 24.349× | — | — | 65.395 |
| Rust | 16 | 1.773 | 136.289 | 138.062 · 33.952× | 62.328 · 117.073× | — | — | 145.797 |
| Zig | 16 | — | — | — | — | — | — | — |
| Go | 16 | 1.969 | 5.008 | 6.977 · 1.716× | 5.222 · 9.809× | 6,459.770 · 8268.505× | 887.441 · 1135.925× | 5.008 |
| Blood | 16 | 2.156 | 218.982 | 221.139 · 54.382× | 112.949 · 212.156× | 222.598 · 284.925× | 29.452 · 37.699× | 203.051 |

### 50k: tests run per test command (median [min, max] of all)

Each tool's default replays passing tests its own way, so the lanes' test commands run different numbers of tests: `go test` replays a package whose test binary and inputs are unchanged, `kova test` a test that takes no real `Io` and whose code is unchanged, `cargo test` none. Kova's replays and those of Go with `-trimpath` are machine-wide, so a new worktree replays what the main checkout passed. Zig can replay the whole test executable's run, not individual modules. CTest reruns every test. `blood test` replays a test whose reachable code is unchanged, from the worktree's own store, so a new worktree runs every test once.

| Lane | K | First run in the worktree | After a leaf edit | After a core edit | After a signature edit |
| --- | --- | --- | --- | --- | --- |
| Kova | 1 | 0 [0, 0] of 501 | 11 [11, 11] of 501 | 256 [11, 501] of 501 | 101 [101, 101] of 501 |
| C++ | 1 | 501 [501, 501] of 501 | 501 [501, 501] of 501 | 501 [501, 501] of 501 | 501 [501, 501] of 501 |
| Rust | 1 | 501 [501, 501] of 501 | 501 [501, 501] of 501 | 501 [501, 501] of 501 | 501 [501, 501] of 501 |
| Zig | 1 | 501 [501, 501] of 501 | 501 [501, 501] of 501 | 501 [501, 501] of 501 | 501 [501, 501] of 501 |
| Go | 1 | 501 [501, 501] of 501 | 11 [11, 11] of 501 | 256 [11, 501] of 501 | 101 [101, 101] of 501 |
| Blood | 1 | 501 [501, 501] of 501 | 11 [11, 11] of 501 | 256 [11, 501] of 501 | 101 [101, 101] of 501 |
| Kova | 16 | 0 [0, 0] of 501 | 11 [11, 11] of 501 | 256 [11, 501] of 501 | 101 [101, 101] of 501 |
| C++ | 16 | 501 [501, 501] of 501 | 501 [501, 501] of 501 | 501 [501, 501] of 501 | 501 [501, 501] of 501 |
| Rust | 16 | 501 [501, 501] of 501 | 501 [501, 501] of 501 | 501 [501, 501] of 501 | 501 [501, 501] of 501 |
| Zig | 16 | 501 [501, 501] of 501 | 501 [501, 501] of 501 | 501 [501, 501] of 501 | 501 [501, 501] of 501 |
| Go | 16 | 501 [501, 501] of 501 | 11 [11, 11] of 501 | 256 [11, 501] of 501 | 101 [101, 101] of 501 |
| Blood | 16 | 501 [501, 501] of 501 | 11 [11, 11] of 501 | 256 [11, 501] of 501 | 101 [101, 101] of 501 |

### Test runs by edit kind at K=1 (median wall s / CPU s)

| Lane | Size | First test run | Leaf body edit | Core body edit | Core signature edit |
| --- | --- | --- | --- | --- | --- |
| Kova | hello | 0.005 / 0.005 | 0.005 / 0.004 | 0.005 / 0.005 | 0.005 / 0.005 |
| Kova | 1k | 0.016 / 0.016 | 0.021 / 0.033 | 0.021 / 0.043 | 0.021 / 0.041 |
| Kova | 10k | 0.011 / 0.011 | 0.030 / 0.046 | 0.034 / 0.083 | 0.032 / 0.065 |
| Kova | 50k | 0.034 / 0.033 | 0.077 / 0.096 | 0.106 / 0.335 | 0.085 / 0.184 |
| C++ | 50k | 3.545 / 24.731 | 1.645 / 1.667 | 1.653 / 1.675 | 3.449 / 24.648 |
| Rust | 50k | 3.012 / 5.718 | 0.764 / 1.372 | 0.766 / 1.368 | 0.839 / 1.758 |
| Zig | 50k | 1.906 / 3.716 | 1.187 / 2.153 | 1.198 / 2.195 | 1.188 / 2.180 |
| Go | 50k | 2.163 / 22.920 | 0.594 / 5.430 | 2.083 / 22.189 | 2.176 / 22.894 |
| Blood | 50k | 1.093 / 4.660 | 0.526 / 0.855 | 0.587 / 1.104 | 0.585 / 1.297 |

### Kova floor per task

| Size | K | Hello task CPU s | Task CPU s | Floor share | Grows with the program s |
| --- | --- | --- | --- | --- | --- |
| 1k | 1 | 0.098 | 0.760 | 13% | 0.662 |
| 10k | 1 | 0.098 | 1.217 | 8% | 1.119 |
| 50k | 1 | 0.098 | 3.271 | 3% | 3.173 |


## Worktree-swarm lifecycle: an earlier headline run

From an earlier headline run of a wider preset, one round of each cell, with an older compiler: its stored receipt, [`swarm-headline-2f58852fa.json.gz`](../results/swarm-headline-2f58852fa.json.gz), and its page, [SWARM-HEADLINE-2f58852fa.md](../results/SWARM-HEADLINE-2f58852fa.md). It has the cells the run above doesn't: Kova, Go and Rust at K=4 and Go `-trimpath` at K=16 on the 50k program, and ape at K=16 in the default lanes. Its 50k cells at K=1 and 16 are the run above's, measured once with the older compiler; the run above replaces them. It read disk use as allocated bytes only.

Run started 2026-12-10, 47 minutes; a headline run (`--headline`). Test run after each edit; 1 round per cell, so values are single readings without a spread. Kova compiler `2f58852fa` (ReleaseFast), built with Zig 0.17.1, at benchmark checkout `2f58852fa23e`. Toolchains: go version go1.26.10-X:nodwarf5 linux/amd64; rustc 1.98.0 (88d9e12ae 2026-08-18); cargo 1.98.0 (797e8a9bc 2026-08-05); Zig 0.17.1; git version 2.56.0. Host: AMD Ryzen 5 8600G w/ Radeon 760M Graphics, every one of its 12 logical CPUs available to the tasks; 30.4 GiB of memory; Linux 7.2.13-100.fc43.x86_64; worktrees on btrfs. Cells ran one at a time. No cell ran beside other work: no `tools/heavy.sh` ticket holder before, during or after any cell, and the host's other processes used at most 0.4% of its CPU time during any cell's development loop or release builds (a cell is marked above 5%). Group peak process memory is read every 5 ms, so it is a lower bound; what each memory column counts: the fairness notes.

### 50k: development loop

| Lane | K | Task wall s (median) | Task wall s (p95) | Wall to last s | Total CPU s | Group peak MiB | Group peak process memory MiB | Tasks/hour | First test run s (median) | Edit test run s (median) |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| Kova | 1 | 9.172 | 9.172 | 9.172 | 11.747 | 256.234 | 245.516 | 392 | 0.397 | 0.432 |
| Rust | 1 | 18.046 · 1.967× | 18.046 | 18.046 | 33.850 · 2.882× | 396.770 · 1.548× | 333.301 · 1.358× | 199 | 2.961 | 0.741 |
| Go | 1 | 24.848 · 2.709× | 24.848 | 24.848 | 254.699 · 21.683× | 757.574 · 2.957× | 351.816 · 1.433× | 145 | 2.064 | 0.677 |
| Kova | 4 | 10.071 | 10.103 | 10.103 | 49.978 | 924.727 | 906.715 | 1,425 | 0.412 | 0.475 |
| Rust | 4 | 23.245 · 2.308× | 23.401 | 23.401 | 153.372 · 3.069× | 1,465.734 · 1.585× | 1,277.055 · 1.408× | 615 | 4.083 | 0.942 |
| Go | 4 | 92.613 · 9.196× | 93.504 | 93.504 | 1,077.653 · 21.562× | 2,596.355 · 2.808× | 990.078 · 1.092× | 154 | 8.482 | 3.490 |
| Kova | 16 | 24.260 | 24.819 | 24.819 | 290.254 | 2,711.504 | 2,662.371 | 2,321 | 0.842 | 1.148 |
| Rust | 16 | 66.389 · 2.737× | 67.356 | 67.356 | 775.139 · 2.671× | 5,420.816 · 1.999× | 4,853.430 · 1.823× | 855 | 12.073 | 2.723 |
| Go | 16 | 397.699 · 16.393× | 403.813 | 403.813 | 4,618.369 · 15.911× | 9,276.328 · 3.421× | 4,756.914 · 1.787× | 143 | 37.303 | 15.312 |
| Go `-trimpath` | 16 | 361.143 · 14.886× | 366.773 | 366.773 | 4,200.654 · 14.472× | 9,060.430 · 3.341× | 3,616.066 · 1.358× | 157 | 0.542 | 15.219 |

### 50k: release build at the end

| Lane | K | Wall to last s | Total CPU s | Group peak MiB | Group peak process memory MiB | Build wall s (median) |
| --- | --- | --- | --- | --- | --- | --- |
| Kova | 1 | 0.867 | 0.857 | 225.133 | 218.383 | 0.864 |
| Rust | 1 | 11.525 | 81.591 · 95.204× | 978.457 · 4.346× | 975.645 · 4.468× | 11.522 |
| Go | 1 | 0.133 | 0.236 · 0.275× | 64.031 · 0.284× | 56.117 · 0.257× | 0.129 |
| Kova | 4 | 0.981 | 3.773 | 784.227 | 776.824 | 0.973 |
| Rust | 4 | 35.408 | 389.032 · 103.118× | 3,479.328 · 4.437× | 3,473.109 · 4.471× | 35.376 |
| Go | 4 | 0.163 | 0.990 · 0.262× | 204.449 · 0.261× | 179.414 · 0.231× | 0.153 |
| Kova | 16 | 2.196 | 24.094 | 3,032.203 | 3,013.832 | 1.994 |
| Rust | 16 | 138.460 | 1,632.134 · 67.740× | 10,695.895 · 3.527× | 10,675.430 · 3.542× | 137.846 |
| Go | 16 | 0.468 | 5.067 · 0.210× | 618.449 · 0.204× | 595.602 · 0.198× | 0.434 |
| Go `-trimpath` | 16 | 0.480 | 5.023 · 0.208× | 637.207 · 0.210× | 608.328 · 0.202× | 0.431 |

### 50k: disk at the end of the tasks (allocated MiB)

| Lane | K | Sources per worktree MiB | Tool output per worktree MiB | Worktree MiB | Machine-level growth MiB | Main checkout output MiB |
| --- | --- | --- | --- | --- | --- | --- |
| Kova | 1 | 2.160 | 4.855 | 7.016 | 0.441 | 4.984 |
| Rust | 1 | 1.773 | 136.297 | 138.070 · 19.680× | — | 145.797 |
| Go | 1 | 1.969 | 5.008 | 6.977 · 0.994× | 403.594 · 914.336× | 5.008 |
| Kova | 4 | 2.160 | 4.855 | 7.016 | 0.605 | 4.984 |
| Rust | 4 | 1.773 | 136.285 | 138.059 · 19.679× | — | 145.797 |
| Go | 4 | 1.969 | 5.008 | 6.977 · 0.994× | 1,615.039 · 2667.419× | 5.008 |
| Kova | 16 | 2.160 | 4.855 | 7.016 | 1.250 | 4.984 |
| Rust | 16 | 1.773 | 136.287 | 138.061 · 19.679× | — | 145.797 |
| Go | 16 | 1.969 | 5.012 | 6.980 · 0.995× | 6,460.387 · 5168.309× | 5.012 |
| Go `-trimpath` | 16 | 1.969 | 5.008 | 6.977 · 0.994× | 5,728.008 · 4582.406× | 5.008 |

### Test runs by edit kind at K=1 (median wall s / CPU s)

| Lane | Size | First test run | Leaf body edit | Core body edit | Core signature edit |
| --- | --- | --- | --- | --- | --- |
| Kova | 50k | 0.397 / 0.395 | 0.432 / 0.452 | 0.455 / 0.863 | 0.440 / 0.606 |
| Rust | 50k | 2.961 / 5.618 | 0.739 / 1.337 | 0.735 / 1.334 | 0.815 / 1.717 |
| Go | 50k | 2.064 / 22.157 | 0.567 / 5.299 | 2.014 / 21.585 | 2.073 / 22.200 |

## The real program: ape

ape, a command-line task board kept as Markdown files in a git repository (github.com/AaronCQL/ape, MIT): the Go original and its Rust and Kova ports, standard library only. Lines of program and of unit tests (nonblank, noncomment): Go 2,910 and 3,700 (101 tests), Rust 3,303 and 5,094 (102 tests), Kova 3,566 and 4,088 (102 tests). Each task makes 20 edits, the same in every language: 12 to messages of the board module's `Build`, which only the commands use, 4 to messages of the `task` module, which the board and the commands use, and 4 that add or remove a parameter of `task`'s ID list function with every caller; each edit updates the unit test that checks it. The original's end-to-end suite against each lane's unedited builds: Kova: development pass, release pass; Go: development pass, release pass; Rust: development pass, release pass.

### ape: development loop

| Lane | K | Task wall s (median) | Task wall s (p95) | Wall to last s | Total CPU s | Group peak MiB | Group peak process memory MiB | Tasks/hour | First test run s (median) | Edit test run s (median) |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| Kova | 16 | 486.853 | 488.118 | 488.118 | 2,966.417 | 1,879.664 | 1,758.695 | 118 | 24.861 | 23.091 |
| Rust | 16 | 527.741 · 1.084× | 528.825 | 528.825 | 3,280.608 · 1.106× | 3,590.250 · 1.910× | 2,868.598 · 1.631× | 109 | 31.349 | 24.863 |
| Go | 16 | 412.199 · 0.847× | 412.354 | 412.354 | 3,161.107 · 1.066× | 4,240.289 · 2.256× | 2,534.055 · 1.441× | 140 | 30.670 | 19.066 |

Kova at K=16: 1 of 16 worktree adds retried (1 retry), on the task's clock.

### ape: release build at the end

| Lane | K | Wall to last s | Total CPU s | Group peak MiB | Group peak process memory MiB | Build wall s (median) |
| --- | --- | --- | --- | --- | --- | --- |
| Kova | 16 | 0.520 | 5.305 | 978.766 | 967.512 | 0.444 |
| Rust | 16 | 10.279 | 120.352 · 22.685× | 2,623.742 · 2.681× | 2,610.273 · 2.698× | 9.805 |
| Go | 16 | 0.408 | 4.327 · 0.816× | 627.441 · 0.641× | 604.359 · 0.625× | 0.371 |

### ape: disk at the end of the tasks (allocated MiB)

| Lane | K | Sources per worktree MiB | Tool output per worktree MiB | Worktree MiB | Machine-level growth MiB | Main checkout output MiB |
| --- | --- | --- | --- | --- | --- | --- |
| Kova | 16 | 0.441 | 1.004 | 1.445 | 0.754 | 1.531 |
| Rust | 16 | 0.465 | 92.453 | 92.918 · 64.289× | — | 107.512 |
| Go | 16 | 0.391 | 3.523 | 3.914 · 2.708× | 2,103.633 · 2790.311× | 3.523 |

### ape: tests run per test command (median [min, max] of all)

Each tool's default replays passing tests its own way, so the lanes' test commands run different numbers of tests: `go test` replays a package whose test binary and inputs are unchanged, `kova test` a test that takes no real `Io` and whose code is unchanged, `cargo test` none. Kova's replays and those of Go with `-trimpath` are machine-wide, so a new worktree replays what the main checkout passed.

| Lane | K | First run in the worktree | After a leaf edit | After a core edit | After a signature edit |
| --- | --- | --- | --- | --- | --- |
| Kova | 16 | 72 [72, 72] of 102 | 78 [78, 78] of 102 | 75 [75, 81] of 102 | 78 [72, 79] of 102 |
| Rust | 16 | 102 [102, 102] of 102 | 102 [102, 102] of 102 | 102 [102, 102] of 102 | 102 [102, 102] of 102 |
| Go | 16 | 101 [101, 101] of 101 | 60 [60, 60] of 101 | 73 [73, 73] of 101 | 73 [61, 73] of 101 |

### ape: the test command, its tests built apart (median wall s / CPU s)

Measured after the tasks, off the clock, in one worktree per cell: three more edits, each followed by the build, the command that builds the tests without running them (`go test -run=^$ ./...`, `cargo test --offline --no-run`; `kova test` has none) and then the test command, whose cost is then mostly running the tests. For Kova it is the whole command.

| Lane | K | Build | Build the tests only | Then the test command | Tests run |
| --- | --- | --- | --- | --- | --- |
| Kova | 16 | 0.118 / 0.110 | none: one command builds and runs | 2.026 / 6.053 | 78 of 102 |
| Rust | 16 | 0.271 / 0.408 | 0.400 / 0.621 | 2.065 / 6.075 | 102 of 102 |
| Go | 16 | 0.261 / 0.607 | 0.350 / 1.796 | 4.129 / 5.118 | 73 of 101 |


[Rerun instructions](README.md).
