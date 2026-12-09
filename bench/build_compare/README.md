# Build comparison: Kova, Go and Rust

Two experiments on the same generated programs, written idiomatically in each language with the standard library only. See [the results and fairness notes](REPORT.md).

- **Independent projects** (`gen.py`, `run.py`): a ~10k-line program, 1 or 16 new projects built at once, cold and after a one-line edit, dev and release.
- **Worktree-swarm lifecycle** (`graph.py`, `swarm.py`): K agent tasks started together on one repository whose main checkout is already built. Each task adds a git worktree, builds, then makes 20 edits, rebuilding after each (and, in the test loop, running the test command), and ends with one release build. Programs of about 1k, 10k and 50k lines are layered: a core module every other module imports, then layers that each import two modules of the layer below. The same lifecycle runs on a real program, ape (`ape.py`), in [its three versions](../../bench/ape/go/README.md).

Requirements: the project's Zig toolchain, Go 1.26, Rust/Cargo 1.98 (Cargo's `build-dir` setting), Git, `flock` and `touch` (util-linux and coreutils, for the real program's Kova tests), Python 3.11+, Linux cgroup v2 with `memory.peak` and swap accounting (`memory.swap.max`), and a working systemd user manager. Use a 12-logical-CPU host able to run all three toolchains without swap activity, and put the scratch directory on a disk-backed filesystem: `swarm.py` reads disk use from it, and refuses a timed run on tmpfs, whose files stay in memory: a large cell's worktrees would fill its memory limit. From the repository root:

```sh
H="$PWD/tools/heavy.sh"
"$H" build -- zig build -Doptimize=ReleaseSafe
s=$(mktemp -d -p "$SCRATCH")  # SCRATCH: a directory on a disk-backed filesystem
kova=zig-out/bin/kova

# Untimed validation: every lane, checksums only.
"$H" test -- python3 -B bench/build_compare/run.py "$s/smoke" --kova "$kova" --smoke
"$H" test -- python3 -B bench/build_compare/swarm.py "$s/swarm-smoke" --kova "$kova" --smoke --sizes hello 1k --widths 1 2
"$H" test -- python3 -B bench/build_compare/swarm.py "$s/swarm-smoke-test" --kova "$kova" --smoke --loop test --tests-per-unit 3 --sizes hello 1k --widths 1 2
"$H" test -- python3 -B bench/build_compare/swarm.py "$s/swarm-smoke-ape" --kova "$kova" --smoke --loop test --sizes ape --widths 1 2
# The real program's edits, once per language: build and unit tests after each, the tests failing without their side.
"$H" test -- python3 -B bench/build_compare/ape.py --verify "$s/ape-edits" --kova "$kova" --observe

# Only with an idle host. Do not use a pinned gate class.
python3 -B bench/build_compare/run.py "$s/timed" --kova "$kova" --gate "$H"
python3 -B bench/build_compare/summarize.py "$s/timed/receipt.json"
python3 -B bench/build_compare/swarm.py "$s/swarm" --kova "$kova" --gate "$H"
python3 -B bench/build_compare/swarm.py "$s/swarm-test" --kova "$kova" --gate "$H" --loop test --sizes 10k --widths 1 8
python3 -B bench/build_compare/swarm_report.py "$s/swarm/receipt.json"
# The headline: one cell of the test loop with a suite of realistic size, every lane.
python3 -B bench/build_compare/swarm.py "$s/headline" --kova "$kova" --gate "$H" --loop test --tests-per-unit 10 --sizes 50k --widths 16
python3 -B bench/build_compare/swarm_report.py "$s/headline/receipt.json" --headline 50k 16
# The real program, every lane, in the test loop.
python3 -B bench/build_compare/swarm.py "$s/real" --kova "$kova" --gate "$H" --loop test --sizes ape --widths 1 8 16
python3 -B bench/build_compare/swarm_report.py "$s/real/receipt.json"
# Copy out any receipts to retain, then remove the scratch directory.
rm -r -- "$s"
```

The timed commands observe the shared gate but do not acquire a ticket. `run.py` waits for a 1-minute load below 1.5 and no ticket holders before each round, and repeats a round if a holder appears; `swarm.py` waits for the same before each round and repeats one lane × size × K cell, with a new program, if a holder appears during it. The `test` class doesn't issue tickets; ensure other work, gated or otherwise, stays off the machine. The timers check for 12 available logical CPUs and refuse a CPU quota below 12. The smokes collect no performance verdict. Outputs are under the specified new scratch directory; the JSON receipt is updated after each round or cell. Failed builds retain their logs there. In `swarm.py`, a command that fails or prints the wrong output (a failed test included), or a task's command that leaves a process running, fails its cell, which is never retried for it: the other tasks of the cell stop, the cell goes into the receipt with each failed step (phase, task, edit) and its logs are kept under `failed/` in the output directory, the run goes on with the other cells, `swarm_report.py` lists the failed steps first and marks the cell's rows, and the run exits non-zero at the end. A task killed for running out of memory is a result instead, marked in the rows. The real program's lanes that fail the end-to-end suite (below) also make the run exit non-zero.

Each lane gets the same constants, steps and oracle for each seed. Every generated function body contains seed-specific input. The runners require a refreshed executable, unchanged source text outside the edits, and the expected checksum for every binary. They retain normal machine-level caches and project-level state (between builds of one project or worktree): `run.py` shares one machine-level cache across all projects of a run, `swarm.py` one across the main checkout and every worktree of a cell; see the report for what is prewarmed.

`run.py`'s edit increments one offset inside the final unit's last step (`unit09`, step 39), leaving the signature and other source lines intact.

`swarm.py`'s 20 edits per task are 12 leaf-module bodies, 4 core-module bodies (alternating between a step the core module alone calls and the small `link` function every module calls) and 4 core signature changes (`tune` gains or loses a parameter, with its callers in the first layer updated), shuffled per task seed; each task of a cell gets its own seed and every lane of a cell the same ones. `--tests-per-unit N` (default 1) gives every module N tests that each check `evaluate` on its own input; above 1, the program also gets one test that calls every module in turn, so the 50k program with N=10 has 501 tests. `--lanes`, `--sizes`, `--widths`, `--loop` and `--rounds` select a part of the matrix; `hello` is a Kova-only one-file program whose task cost is the fixed floor. The tuned lanes are `go-trimpath` (`GOFLAGS=-trimpath` for every command) and `rust-shared` (one `CARGO_BUILD_BUILD_DIR` for the main checkout and every worktree); `rust-shared` runs only at K=1 unless `--shared-k`, because worktrees sharing Cargo's build directory get each other's binaries.

`swarm.py` gives every cell of a Go or Kova lane its own copy of the warmed Go build cache or Kova cache directory, points `TMPDIR` into the cell's scratch, flushes written files to disk (`sync`) before the development loop and the release builds, and records disk use as logical bytes and bytes allocated on disk (`st_blocks`), files only: each worktree after its dev loop and at the task's end, split into the tracked sources and what the tool wrote (`kova-out/`, `target/`, Go's binary); the built main checkout; and the lane's machine-level state (Kova's cache directory, `GOCACHE`, the shared Cargo build directory of `rust-shared`) at the cell's start, after the main checkout's build, after the dev loop and at the end. The tables and the headline show allocated bytes; machine-level disk is the growth over the K tasks. Each scope also records its `memory.peak` and, read from its `memory.stat` every few milliseconds, the peak of its process memory (what each counts: the report's fairness notes). `swarm_report.py RECEIPT` prints per-size tables (development loop, release build, disk), edit kinds at K=1 and the Kova floor; `--headline SIZE K` prints one cell's row per lane with ratios against Kova.

`--sizes ape` runs the real program: [ape](../../bench/ape/go/README.md), a command-line task board, as each lane's repository: the Go original (its end-to-end suite left out), the Rust port or the Kova port. Before any cell, off the clock, the original's end-to-end suite runs against each lane's unedited development and release builds; a lane that fails it is reported red and gets no cells. Each task's 20 edits are the same in all three languages, in the generated program's mix (12 leaf-module bodies, 4 core-module bodies, 4 core signature changes, shuffled per task seed); each edit changes a message, or a parameter of a function with every caller, and the unit test that checks it, from one description per edit applied to every language (`ape.py`). After each build a task runs `ape version`; the test loop's test command records how many tests ran. After each cell, off the clock, three more edits in one worktree split the test command into building the tests and running them where the tool can (Go, Rust). Every lane of every program runs with the git environment the Kova tests require, and with git's automatic maintenance off (`ape.GIT_ENV`). `swarm_report.py` prints the real program in a section of its own; the headline stays the generated program's.
