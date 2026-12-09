# Benchmarks

[Latest results: runtime, build cost and memory](RESULTS.md)

`bench.py` measures user plus system CPU time and peak memory first. Runtime memory is process peak RSS. Build memory is the enclosing cgroup's peak, including charged page cache; the detailed report also gives the largest process RSS. Wall time and hardware counters provide context. Only runs that pass the output check count toward runtime results.

## Run

On x86-64 Linux, install Python 3.11+, Zig, Clang, GNU binutils, zstd, Bubblewrap, Go and Rust with Cargo. Use a systemd user session with cgroup v2. Timed runs need access to `perf` counters. Go and Cargo dependencies must be available to the tools. Install the GitHub CLI (`gh`) to download the [frozen C reference](#frozen-c-reference).

```sh
zig build -Doptimize=ReleaseSafe
scratch=$(mktemp -d)
python3 bench/bench.py "$scratch/results" --kova zig-out/bin/kova --smoke
```

- `--smoke` checks the selected outputs and build paths without timing. Add `--full` to check every input and available lane, still without timing.
- With neither flag, Kova, frozen Clang `-O2` and matched C run live. Hand-written C, Go, Rust and reference builds reuse samples from the latest receipt only when their input, toolchain and host keys match. The default includes Lox's short inputs and the 5,000-file LOC tree.
- `--full` measures all inputs and available lanes live in an exclusive session, five rounds by default. It can take over an hour. By default, test jobs can still run during timing.
- For short runs sensitive to shared cache or memory bandwidth, add `--hold-tests` to `--full` or `--quiet`. After preparation, `tools/heavy.sh measure-quiet --hold-tests` waits up to a minute to get the quiet slot and drain test jobs. New work can still start while it waits, so running jobs can finish work they depend on. If admission times out, it exits without timing. Once admitted, the session blocks new jobs using the wrapper and caps the timing process group at 10 minutes; select rows that fit. Only test jobs launched through a wrapper that supports `--hold-tests` are tracked. Don't leave detached work running: descendants of tests can retain the inherited lock and prevent admission, and descendants of timing can retain it and block new jobs. Other host activity can still affect results.
- `--only ROW…` selects exact rows or all rows of a workload. `--runtime-only` and `--build-only` select what to measure. `--pair BASE_KOVA` compares two compilers rather than using other languages. `--burst` also checks builds at K=4, 8 and 12.

The output directory holds `REPORT.md`, `receipt.json` and the logs. For publication, run `--full` without selecting rows or columns. Store its receipt as `results/latest.json.gz` with machine-local paths removed and run `python3 bench/bench.py --render-results` from the root. This rewrites `RESULTS.md` without building or timing anything. The [build baseline receipt](results/build-baseline.json.gz) records the original build-cost comparison; it uses an older receipt format and is not an input to `--previous`.

## Layout and workloads

`bench.py` and its Python modules live here. Each workload directory groups the Kova package under `kova/` and its measured ports under `c/`, `go/` or `rust/`. The [Lox workload](lox/README.md) includes its [upstream license](lox/LICENSE). `build_scale/` contains the generated build inputs. For historical runtime comparisons, the frozen archive supplies the inputs and expected outputs, so a downloaded or regenerated tree cannot silently change a result. `native_accept.py`, `native_fixtures/`, `heap_strings/` and the extra map cases support the compiler's static-build and runtime checks.

`raytrace-main` renders the final sphere scene from [Ray Tracing in One Weekend](https://raytracing.github.io/books/RayTracingInOneWeekend.html): 200×112 pixels, four samples per pixel, maximum depth 50, seed 42. The four scalar implementations (Kova, C, Go, Rust) must print the same dimensions and FNV-1a checksum of the RGB bytes. The renderer has no parallel workers and targets baseline x86-64 without fused multiply-add. All runtime lanes are live; there is no frozen Clang or matched C lane. The Kova release CPU target is ≤ 1.5× hand-written C compiled by Clang `-O2` with FP contraction disabled, with a maximum of 2×. This target is separate from the compiler-to-compiler comparison.

Three more numeric rows check whether improvements to the ray tracer carry over to other scalar programs. Like the ray tracer, they use live Kova, hand-written C (Clang `-O2`, FP contraction off), Go and Rust lanes on baseline x86-64, with no frozen Clang or matched C lanes. All four languages use idiomatic ports of the same plain Benchmarks Game algorithm and the same data layout:

- [`nbody-main`](nbody/README.md): five bodies for 5,000,000 steps; exact energy output to nine decimal places.
- [`spectralnorm-main`](spectralnorm/README.md): a 3,200×3,200 implicit matrix; exact norm and iteration checkpoint to nine decimal places.
- [`mandelbrot-main`](mandelbrot/README.md): 3,001×3,001 pixels at up to 50 iterations per pixel; SHA-256 of the binary PBM output.

To add a workload, put its package and any measured ports in one directory. For runtime, register the package, inputs and oracle in `scoreboard_inputs.py`. Add input preparation there for inputs not in the frozen archive, and select only lanes with an equivalent program. Keep the input deterministic and compare equivalent work across lanes; a new workload cannot acquire a historical Clang lane by rebuilding unrelated C. For build-only, register the package and a one-line edit in `build_cost.py`. Check the new row with `--smoke --only ROW` before timing it.

## Frozen C reference

```sh
gh release download frozen-c-reference -p final-c.tar.zst -D bench/frozen
```

`bench.py` checks the archive against the pinned SHA-256 before extracting selected files. The Clang runtime lane uses the recorded executable, not a recompile. The build lane replays the recorded Clang compile and link steps in a sandbox. It requires the exact captured toolchain and system files, not just a compatible Clang installation; a mismatch is reported rather than timed. The matched C lane builds the captured C against the current Kova heap and runtime for a comparison with the same allocator. Rows with application changes are labelled; every lane still has to pass the captured output check. A Kova workload source that differs from the capture is refused unless `SOURCE_CHANGES` in `scoreboard_inputs.py` lists its exact hash with the reason. Add a file only after its diff against the capture shows the same algorithm, inputs and output. The unit tests check the checkout against the archive when it is downloaded, so an edit fails there before a full run.

[Core SSA through LLVM](core-llvm.md) is a separate runtime comparison with the frozen C reference; it uses the internal IR oracle, not a supported build mode.

## Development route parity

The [development runtime results](dev-parity.md) pair the core route with the compiler's earlier back end, built into one compiler; they are a record, not a running check. [`baseline_pair.py`](#baseline-pair) compares with the frozen baseline.

## Optimised compilers of a commit

`tools/kova_at.py REF` prints the install prefix of a ReleaseFast kova built from REF's commit (`--optimize ReleaseSafe` for the other mode). Installs live in `/var/tmp`, as `kova-base/<sha>-<mode>/`, shared by every checkout on the host, so each commit is built once: about 10 minutes and 6.6 GB through `tools/heavy.sh build`, from a detached worktree that is removed afterwards. Concurrent callers for the same commit wait for one build. A prefix holds `bin/kova` and the `REVISION` stamp that `baseline_pair.py` reads, written last; a prefix without a matching stamp is rebuilt. Commit first: REF naming the checkout's `HEAD` with uncommitted changes is refused. `--prune DAYS` removes installs that no call has returned for that many days.

```sh
base=$(tools/kova_at.py main) new=$(tools/kova_at.py HEAD)
```

## Baseline pair

`baseline_pair.py` compares a candidate compiler with the pinned baseline `4f6f273d7` on every development and release stat: compile CPU and RSS (cold and after the one-line edit of `build_cost.py`) and runtime CPU and RSS. Each compiler builds its own revision's benchmark sources, taken with `git archive`; the tool accepts known spelling changes and explicitly listed source rewrites. Generated build-scale packages come from each revision's `gen.py`. For n-body and the ray tracer, the baseline compiler builds the original sources (`016c0fc13` and `fbcd8d9c4`), which predate declared operators and `math::Vector3<f64>`, respectively. Both lanes must pass the same output checks. Spectral norm and Mandelbrot also postdate the baseline and use the candidate revision's sources in both lanes.

```sh
python3 bench/baseline_pair.py "$scratch/smoke" --new "$new" --base "$base" --smoke
KOVA_BENCH_MODE=1 python3 bench/baseline_pair.py "$scratch/parity" --new "$new" --base "$base" --quiet --pairs 5
KOVA_BENCH_MODE=1 python3 bench/baseline_pair.py "$scratch/switches-on" --new "$new" --base "$base" --quiet --pairs 5 --switches-on
```

- `--new` and `--base` are install prefixes holding `bin/kova` and a `REVISION` file. The stamp has three LF-separated lines: the hex Git revision, `ReleaseFast`, and `zig VERSION`, with no trailing spaces. A missing install or invalid stamp stops the tool and names the command that makes it; the tool never builds a compiler.
- The milestone verdict uses candidate release builds with `KOVA_INTERNAL_OPT=baseline`, so [beyond-baseline optimisations](../src/design/optimiser.md#beyond-the-baseline) cannot hide a gap. The frozen base and candidate dev builds leave the variable unset. Follow the verdict with `--switches-on`: keep the same compiler installs, use a separate results directory, and compare release runtime rows only with the variable unset. Both `REPORT.md` and `receipt.json` record the mode.
- `--base-rev SHA` pairs against another revision instead of `4f6f273d7`, such as the revision before a series of changes; the `--base` install's stamp must name it. That base builds its own revision's sources of every package, and its release builds use the candidate's `KOVA_INTERNAL_OPT` setting, so both lanes run the same optimiser passes.
- `--smoke` builds every lane and checks every output once, without timing. Without it, each row and tier is one `tools/heavy.sh measure` call (CPU 5, 10 min cap), three alternating pairs by default (`--pairs`); `--quiet` uses one `measure-quiet` session instead. Both timing classes support [bench mode](#bench-mode).
- Rows: the scoreboard's default runtime rows (including the four standalone numeric rows, Lox's short inputs and the 5,000-file LOC tree), the generated `build_scale/10k` and `build_scale/100k` mains, and the build rows `10k`, `30k`, `100k` and each package of `build_cost.py`. `--only` takes runtime rows, packages and build rows; a package name selects its build row and all its runtime rows, including Lox's full inputs (about 25 minutes more), but not the 200,000-file LOC tree. That tree needs its exact name and `--quiet` or `--pairs 2`: three development pairs exceed a `measure` call.
- `REPORT.md` holds a summary per stat and a CPU/RSS verdict table: base and new medians, the median paired change and its range (ok up to +5%, over above, and close within two points of +5% on either side). The bar is no row over +5% and no median increase across rows. `receipt.json` keeps every sample, the load at each timing chunk, and both revisions and binaries, with local paths replaced. The [latest table](results/baseline-pair/REPORT.md) lives in `results/baseline-pair/`; earlier tables are kept in subdirectories named by the candidate revision, such as [`7617f50ab`](results/baseline-pair/7617f50ab/REPORT.md), the last revision whose development builds took the old route.
- After all CPU/RSS timing, `perf stat` observes `instructions:u`, `cycles:u`, `branch-misses` and `cache-misses` once per lane and row (cold and edit build phases each get a reading). Counters use a separate `measure` lease with its own 10-minute wall cap, even after `--quiet`. Use `--counter-runs N` to take more readings within that cap or `--counter-runs 0` to skip them. `perf` never wraps a verdict sample. The **Counters (separate runs)** table shows base → new medians and median paired changes; `[u]` marks user-space fallback. Unusable counts and readings left unfinished by a failed or expired counter lease are marked unavailable with the reason, without affecting the CPU/RSS verdict or exit status. The receipt's `counters` key keeps the separate runs with their actual event names or failure reasons. Untimed smoke skips counters.

## Other targets

`targets.py` smoke-tests the scoreboard's live lanes on arm64 Linux and macOS through [`tools/remote_run.py`](../tools/remote_run.py), and compares each Kova ratio with the same row's on x86-64. The latest results are in [`results/linux-arm64/`](results/linux-arm64/REPORT.md) and [`results/macos-arm64/`](results/macos-arm64/REPORT.md).

```sh
KOVA_REMOTE_HOST=mac python3 bench/targets.py remote --host macos bench/results/macos-arm64 --x86-dev "$pair/receipt.json"
```

- The host builds kova ReleaseFast from `HEAD` and the Kova dev and release lanes, the hand-written C ports with its own `clang -O2` (the x86-64 flags without `-march=x86-64`), and the Go and Rust ports with each toolchain's default target. A Go or Rust toolchain that isn't installed is reported as such.
- Runtime rows are those with a C, Go or Rust port in the default x86-64 set: the mains except `set`, Lox's short inputs and the 5,000-file LOC tree. `remote` extracts the frozen inputs they read and pushes them with `HEAD` as a commit that no branch holds. Each lane gets three readings in rotated order (`--reps`, 1–3), with CPU time and peak RSS from `wait4` through the small `rusage_launch.c` launcher, under whatever load the host has. The load average is recorded at each reading.
- Build rows are those of `build_cost.py`, plus a Clang lane that compiles and links the hand-written C port: one cold and one edit build per tier and lane.
- No bench mode, CPU pinning, perf counters or pinned hash seeds; the frozen Clang and matched C lanes need the x86-64 capture.
- `REPORT.md` places each Kova / C, Go and Rust runtime ratio beside the x86-64 ratio from `results/latest.json.gz`. A ratio is within the bar when it is at most 1.15 times the x86-64 ratio. `--x86-dev` takes a `baseline_pair.py` receipt of the same revision for Kova's x86-64 dev runtime, which the scoreboard does not time. The receipt keeps the x86-64 medians it used, so `targets.py report DIR` re-renders without them.

## Bench mode

On a supported Linux host, bench mode keeps ordinary work running while timing on CPU 5. It excludes CPUs 5 and 11 from the standard systemd slices without widening their prior masks. It gives the pair ten of sixteen L3 ways, caps the default group (including the rest of the desktop) at 25 GB/s using AMD hardware MBA, and sets both frequency limits on CPUs 5 and 11 to 4 GHz. Only the unprivileged timing worker enters a separate system scope, capped at 24 GiB; each compile sample gets a fresh memory-accounting cgroup within it. Kernel threads, interrupts and custom top-level slices aren't isolated by this tool. Prefer short `measure` runs on a shared desktop; `measure-quiet` without `--hold-tests` can keep the limits in place for two hours.

Bench mode needs the 0–11 CPU layout with siblings 5/11, a single 16-way AMD L3 with CAT and hardware MBA, and systemd with transient scopes accepting `PIDFDs` (tested with systemd 258) and the system Python `dbus` module. It refuses an existing allocation or monitoring group rather than changing someone else's resctrl configuration. Don't reconfigure these slices, resctrl or the timing CPUs' frequency limits while bench mode is on.

Memory can't be partitioned the same way, so bench mode prepares it and the timing tools check it. Kova's heap asks for transparent huge pages; when free memory is fragmented, each huge page fault stalls in direct compaction, and the timed program pays for it as system time. On one fragmented host, the same JSON benchmark binary went from 0.04 s to 0.77 s of system time, while programs using the C library's allocator barely changed. Before each lease, the helper compacts memory through `/proc/sys/vm/compact_memory`. If fewer than 512 free 2 MiB blocks (1 GiB) remain afterwards, it drops clean page cache and compacts again. Neither step changes a setting, so the lease has nothing extra to restore. `bench.py` and `baseline_pair.py` read `/proc/buddyinfo` and `/proc/vmstat` at the start and end of each timing chunk (a row series or build round in `bench.py`; a row and tier in `baseline_pair.py`). `REPORT.md` gets a **Host memory** section with the free 2 MiB blocks per zone at the start and end of the session and the compaction stalls and huge page fallbacks counted during timing. A chunk with more than one stall or fallback per second, and more than five in all, is flagged as fragmented; on a compacted host, huge page faults find free blocks without stalling. With `KOVA_BENCH_MODE=1` or `tight`, the first fragmented chunk stops timing with a nonzero exit; otherwise the tools flag the chunk and keep timing. The counters are host-wide, so stalls in other processes flag a chunk too. They come from the same fragmentation the timed program runs into.

An administrator can install or replace a reviewed copy from the repository root. Reinstall it the same way after the helper changes; the sudoers command below stays the same. The file and its parent directories must be owned by root and writable only by root.

```sh
sudo install -o root -g root -m 0755 tools/bench-mode.sh /usr/local/sbin/kova-bench-mode
```

For the benchmark user, the sudoers command is `(root) NOPASSWD: NOSETENV: /usr/local/sbin/kova-bench-mode ^(status|off|on ([2-9]|[1-9][0-9]{1,6})( tight)?)$`. Never grant sudo for a checkout path. This permission allows the named user to set and end host-wide limits; grant it only to a trusted benchmark user. No fstab change is needed. The helper records which mount it made and never unmounts a pre-existing or replacement mount. It makes its mount unbindable, so a service or sandbox started during a lease keeps no copy of it after the lease. Such a copy would keep resctrl's single superblock alive after the helper unmounts, and the next `on` would fail with `EBUSY`. A mount namespace created with private propagation during a lease, such as one from `unshare -m`, can still keep a copy. In that case, `on` names the process holding it.

Timing uses the helper automatically when authorized, otherwise it warns once and runs with CPU affinity alone. An error after the helper accepts the request stops timing instead of quietly mixing isolation modes. Use `KOVA_BENCH_MODE=1` to require isolation or `KOVA_BENCH_MODE=0` for an affinity-only comparison. `KOVA_BENCH_MODE=tight` requires isolation and gives the timing core twelve L3 ways, with a 12.5 GB/s cap on the default group. The helper stays alive as a lease; worker exit or supervisor death ends it and restores the host. A second `on` is refused without disturbing the active lease. If the privileged helper itself was killed, use `sudo -n /usr/local/sbin/kova-bench-mode status` and, if it reports `lease-v1 stale`, run `sudo -n /usr/local/sbin/kova-bench-mode off` to retry restoring the journal. `off` is safe to repeat; previous-boot settings are never replayed.
