# Build speed against run speed

How fast do real programs compile, and how fast do they run? `run.py` measures the wall time of a clean release build and of the program it makes, for three programs written in Kova and their peers in C, Rust, Go, Zig and Blood:

| Program | Workload | Implementations |
| --- | --- | --- |
| Markdown to HTML | cmark's Pro Git benchmark | md4c, cmark, pulldown-cmark (default and SIMD), comrak, markdown-rs, goldmark, md4x, bmd, kmark |
| JSON filtering | 38 filters from jaq, zq and Blood | jq, jaq, gojq, bjq, kjq |
| Terminal core | 12 vtebench workloads | foot, libvterm, alacritty_terminal, cvt, libghostty-vt, Blood vt, kvt, kvt+wasm |

Each result has two axes, **run speed** across and **build speed** up. C is 1.00 on both: a point at (0.5, 4) takes twice as long to run and builds in a quarter of the wall time. There is no combined ranking.

## Results

Kova 0.3.3 and Blood 0.0.26 on 29 December 2026, all others on 27 December: AMD Ryzen 5 8600G, Fedora 43, median of three repeats. Times are seconds. Speed compares **wall time** against C (1×); higher is faster. ≤ marks a CPU limit reached on at least one test. Build CPU/wall shows how much work overlapped: 2 means about two CPUs busy on average.

| Program | Language | Implementation | Build wall | Build CPU | CPU/wall | Build speed | Run wall | Run CPU | Run speed | Correct |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| Markdown to HTML | Kova | kmark | 0.06832 | 0.09402 | 1.38 | 29.4× | 0.3165 | 0.3116 | 2.12× | 1 / 1 |
| Markdown to HTML | Blood | bmd | 3.28 | 6.221 | 1.90 | 0.612× | 0.4308 | 0.4263 | 1.56× | 1 / 1 |
| Markdown to HTML | C | md4c | 2.006 | 1.978 | 0.99 | 1× | 0.6723 | 0.6663 | 1× | 1 / 1 |
| Markdown to HTML | Rust | pulldown-cmark+simd | 4.817 | 5.498 | 1.14 | 0.416× | 0.7308 | 0.7243 | 0.92× | 1 / 1 |
| Markdown to HTML | Zig | md4x | 7.744 | 8.645 | 1.12 | 0.259× | 0.847 | 0.8404 | 0.794× | 1 / 1 |
| Markdown to HTML | Go | goldmark | 0.5673 | 1.207 | 2.13 | 3.54× | 1.53 | 1.517 | 0.44× | 1 / 1 |
| JSON filtering | Kova | kjq | 0.1784 | 0.3658 | 2.05 | 68.1× | 0.02732 | 0.02659 | 13.5× | 38 / 38 |
| JSON filtering | Rust | jaq | 23.72 | 52.87 | 2.23 | 0.512× | 0.174 | 0.1726 | 2.12× | 38 / 38 |
| JSON filtering | Blood | bjq | 14.91 | 30.73 | 2.06 | 0.815× | 0.06285 | 0.06174 | 5.87× | 37 / 38 |
| JSON filtering | C | jq | 12.15 | 12.29 | 1.01 | 1× | 0.3691 | 0.367 | 1× | 37 / 38 |
| JSON filtering | Go | gojq | 1.058 | 3.24 | 3.06 | 11.5× | 0.3719 | 0.3688 | ≤ 0.993× | 37 / 38 |
| Terminal emulation | Kova | kvt | 0.07878 | 0.1151 | 1.46 | 28.1× | 0.0192 | 0.01898 | 12.6× | 12 / 12 |
| Terminal emulation | Blood | blood-vt | 4.541 | 8.795 | 1.94 | 0.488× | 0.1192 | 0.1187 | 2.03× | 12 / 12 |
| Terminal emulation | Zig | libghostty-vt | 34.87 | 52.8 | 1.51 | 0.0636× | 0.1334 | 0.1328 | 1.81× | 12 / 12 |
| Terminal emulation | C | foot | 2.217 | 2.689 | 1.21 | 1× | 0.2421 | 0.2412 | 1× | 12 / 12 |
| Terminal emulation | Rust | alacritty_terminal | 7.116 | 22.96 | 3.23 | 0.311× | 0.2841 | 0.2831 | 0.852× | 12 / 12 |
| Terminal emulation | Go | cvt | 1.362 | 3.374 | 2.48 | 1.63× | 1.012 | 1.009 | 0.239× | 11 / 12 |

Builds had four CPUs available (0–3), runs one (0). The [results](../results/build-vs-run/) include the commands, toolchains, checks and samples.

## Run

From the root of a clone, on x86-64 Linux:

```sh
kova="$(tools/kova_at.py --release-exact HEAD)/bin/kova"
python3 bench/build_vs_run/run.py bench/out/build-vs-run --kova "$kova"
```

This downloads the [toolchains](tools.json) and [sources](sources.json), builds every program, checks the answers, then takes three readings. It needs Python 3.11 or later and the system packages of the [Containerfile](Containerfile), a recent CPU (Blood targets Haswell or newer), 15 GB of disk space and, the first time, a network. Leave the machine idle: `run.py` times directly on every kind of machine and takes no slot in [heavy.sh](../../tools/heavy.sh), whose timing core is one CPU where a build here has four.

The [Containerfile](Containerfile) has those packages. It is separate from the [headline's](../Containerfile), which holds the toolchains of that published receipt. With Podman (with Docker, replace `--userns=keep-id` with `--user "$(id -u):$(id -g)"`):

```sh
podman build -t kova-build-vs-run -f bench/build_vs_run/Containerfile bench/build_vs_run
podman run --rm --userns=keep-id --pids-limit=-1 --security-opt label=disable -v "$PWD:/kova" -w /kova kova-build-vs-run \
  sh -c 'python3 bench/build_vs_run/run.py bench/out/build-vs-run --kova "$(tools/kova_at.py --release-exact HEAD)/bin/kova"'
```

| Option | Effect |
| --- | --- |
| `--check` | Build and compare answers, untimed. Fails on a wrong answer that `KNOWN` in [checks.py](checks.py) doesn't list; the list excuses nothing in a timed run |
| `--rough` | One repeat instead of three, labelled so |
| `--only jq goldmark` | Suites (`commonmark`, `jq`, `terminal`) or implementations. When timing, one implementation brings its peers: their times set the baseline and the cost of wrong answers. A check adds the reference, or for the terminal every screen |
| `--peers DIR` | Time only Kova in the selected suites after checking against the reference or all terminal voters. Peers named by `--only` are timed too, for instance `--only bmd bjq blood-vt` after a new Blood release; the others keep their samples if their compiler, source, command and answers are unchanged. Read a complete run (`.json` or `.json.gz`) from `DIR`; keep unselected suites unchanged. For example: `--peers bench/results/build-vs-run --only kmark kvt` |
| `--apps DIR` | Take kmark, kjq and kvt from the Git checkouts in `DIR`, at the commits in [sources.json](sources.json), instead of fetching them |

The output directory must not exist. A timed run writes `release.json` (the chart's figures, labelled with the date and toolchains), `machine.json` (the environment, versions and build commands) and `kmark.json`, `kjq.json` and `kvt.json` (the checks, every sample, and the load and free memory around each repeat). Those three are written after every repeat, `release.json` only when all are done, so a run that fails keeps what it had measured. A run to publish is taken without the container on one idle machine, and its whole directory is committed under `bench/results/`. Results come from one run unless `--peers` combines dated readings on the same machine with matching CPU model, kernel, affinity, repeats, tools, drivers, peer sources, build commands and test cases. For older receipts without driver hashes the original Git commit must be available. A repeat on another computer tests whether the effect carries over; it doesn't replace one point of a run.

For terminal emulation `--peers` rechecks Kova at all nine points of each recording. When the receipt includes the other terminals’ screen hashes, it can count their votes again without building them. Changing a peer source, driver, command, pinned tool, system compiler, kernel, recording or screen check invalidates the saved votes. Older receipts need one run with the voters to record them. Kova never votes.

## From checkout to executable

[The source list](sources.json) gives the URL and commit of each implementation. Three use release archives with generated or bundled sources: jq 1.8.2, libvterm 0.3.3 and libghostty-vt 1.1.0. Those rows include the archive SHA-256 as well as the commit. For the two packaged build dependencies, Meson and utf8proc, the second field is the SHA-256. Other projects come from Git. The pinned Kova sources predate 0.3.0. In the temporary copies only, we update C export and callback syntax (`export c` and `c fn`), then run the measured compiler’s `kova check` to wrap comments and discard its cache and `kova-out` before building. No algorithm changes.

[builds.py](builds.py) lists the actual commands. We use the projects' release settings, not a common optimisation level. Examples:

* CMake Release for md4c and cmark. jq uses the bundled Oniguruma and a static libjq; its default would compile every file a second time for a shared library that the command doesn't need. Only C's configure steps are outside the timer: CMake, `./configure`, and foot's generated headers. Every other build does its own setup inside it, including Zig's `build.zig` and Cargo's build scripts.
* Cargo release profiles and lockfiles. We try pulldown-cmark both ways with its optional SIMD feature. comrak doesn't need its default syntax highlighter here.
* Go uses `go build`, including gojq's linker flags. md4x defaults to ReleaseFast on Zig 0.16; libghostty-vt uses ReleaseFast on Zig 0.17 with images, search, tmux support and SIMD left in.
* Every lane builds one command and what that command needs. md4c and cmark link theirs to their own library, so that is built too. kmark, kjq and kvt compile their modules straight into the command; the C library in the same repository isn't part of it and isn't built. Blood builds the application's packages in a workspace with its shipped standard library.
* [Drivers](drivers/) connect libraries to stdin or a file. There is no window or renderer in the terminal test. foot's driver builds the core with its documented non-PGO release flags and LTO. We install its system libraries before the build. libvterm's Makefile sets no optimisation level, so we add `-O2`; it asks its caller to store scrollback, so its driver does. kvt's own command already does what the drivers do.

Cold means a fresh copy of the project with no compiled project files. The standard library is ready. Rust and Kova ship theirs built. Go builds `std`; the [small warm-up programs](warm/) have Blood and Zig prepare theirs, including Zig's C translator or C++ runtime. Each build gets a copy of just that starting cache. Downloads are outside the timer, but compiling third-party packages is inside. For Zig the untimed build discovers even the lazy dependencies; only `zig-pkg` carries over. Each build has its own empty temporary directory, so nothing passes from one repeat to the next. Disk pages need not be cold.

The container pins the base image and C compilers; the other system packages are Fedora 43's current ones, and `machine.json` records the versions of the linker, make and CMake. [tools.json](tools.json) pins the other release archives by SHA-256. Without the container, the harness installs the same language toolchains. Kova is the one `--kova` names; `machine.json` records its version and SHA-256. Downloads are kept between runs; to start from scratch, `chmod -R u+w bench/out/build_vs_run && rm -r bench/out/build_vs_run` (Go makes its modules read-only).

## What has to match

[checks.py](checks.py) runs before any timed build or run. A separate clean build supplies the executable for the checks and the runs. A build failure stops the run. Checks and timers use the same input files, and both run the programs on one CPU: an answer can depend on how many threads a program can start. The workload sources below are fetched, not redistributed as test archives.

### Markdown

[cmark](https://github.com/commonmark/cmark) (BSD-2-Clause) supplies `make bench`'s recipe, its HTML normaliser and the [CommonMark 0.31.2](https://spec.commonmark.org/0.31.2/) examples (John MacFarlane, CC BY-SA 4.0). The input is every localisation of [Pro Git, first edition](https://github.com/progit/progit) (Scott Chacon and contributors, CC BY-NC-SA 3.0), in the Makefile's order. We verify its digest.

All 652 examples and the benchmark HTML must match after normalisation. A literal double quote and `&quot;` in text are equivalent. md4x has a fixed dialect: it links bare addresses (examples 608, 611 and 612) and interprets dollar signs as equations. We allow only those example failures. On Pro Git we undo only links and equations that line up with the corresponding plain text from cmark. md4x still does that extra work.

A run converts the same document in 25 separate processes. We sum the times of the processes separately for each clock. After 20 CPU seconds we finish the current conversion and scale the mean to 25. Concatenating 25 copies would instead test one unusually large document.

### JSON filtering

* [jaq](https://github.com/01mf02/jaq), MIT: all 30 cases in `bench.sh`. `empty` starts 512 processes; `bf-fib` runs its Brainfuck interpreter; `defs` defines 100,000 functions. The 27 other queries and their sizes come straight from `examples/benches` and `examples/benches.json`, including the final `| length` from the script.
* [zq](https://github.com/Enriquefft/zq), MIT: five distinct cases from `benchmarks/`: tiny (100 processes), ID extraction, a complex projection and two selections. Its generators use its CI sizes: one million records and 100,000 wide records.
* [Blood](https://github.com/anomalyco/blood), MIT: the three queries in `apps/bdev/bench/cli/cases.blood` extract levels, select errors and filter an array. A Python translation of `cli_gen_events` makes both inputs. The digests must match Blood's own generator.

We check stdout against [jq](https://github.com/jqlang/jq) (MIT) and require success. For `defs`, jq's parser fails; the final `empty` means success with no output, so jq gets a wrong answer. gojq has no key order and may match jq's `-S` output instead. An independent check reports passes on jq's 879 `tests/*.test` cases (not timed). It compares JSON values, ignoring key order and comparing numbers as doubles. jq must pass all, other builds at least 600.

### Terminal core

[Alacritty's vtebench](https://github.com/alacritty/vtebench) (MIT OR Apache-2.0) supplies all 12 generators. [vtebench.json](vtebench.json) names them and fixes setup lengths, unit digests and repeat counts. Scripts see an 80 × 24 terminal; line feeds become CRLF. Each input has one setup followed by repeated bodies, not repeated setups. The core reads 64 KiB at a time, with 10,000 lines of scrollback.

One input differs from upstream: `unicode` omits [316 code points](unicode-dropped.txt) whose width or joining differs across terminals. A one-cell disagreement can move every later line. Removing the same characters for everyone keeps the rest of the screen comparable.

We compare visible text at eight cuts in the first unit and at the end of the full input. A cut advances to the next escape, line boundary or end. Ignore the cursor and styles. The most common screen among the non-Kova implementations wins; ties count, but at least two must agree. One mismatch makes that input wrong. During timing `-q` skips the final text dump. kvt lets output wait and never reads what has scrolled out of the scrollback by the time the screen is read; with `-q` it still reads the rest before it exits.

`kvt+wasm` is the same kvt compiled to WebAssembly: its npm package, which has the API of `@xterm/headless`, in the Node.js of [tools.json](tools.json). The [driver](drivers/kvt+wasm/) selects kvt's own character widths, as the package defaults to those of xterm.js. The build is the package's own: Kova, `wasm-opt` and a JavaScript bundle. npm installs its tools outside the timer. A run includes the start of Node.js. Like kvt it is measured with `--kova` and never votes; the chart shows only the faster of the two.

## From samples to a point

[measure.py](measure.py) records elapsed wall time and Linux `wait4` CPU time (user plus system, including child processes waited for). A fresh process ([build_job.py](../build_job.py), as in the other build benchmarks) launches each measured build so the input generator’s memory peak cannot leak into the measurement. Build memory is the largest process's peak resident set, in decimal MB, not the sum of concurrent peaks. Builds have the first four CPUs the harness may use (`taskset` chooses others); what they print goes to a file. make and CMake run one job at a time. Runs use one CPU, output discarded. Programs take turns on each input. Normal runs take three repeats and use the median for each measurement. `--rough` takes one and labels it.

The CPU limit for each test is 120 seconds. The jq and terminal checks allow twice as much to distinguish a slow answer from a wrong one. A stopped test counts as 120 seconds, and `run_limited` in `release.json` marks that program. A wrong answer, error or crash costs the larger of its own time and the slowest right answer on that input. Without a correct answer there is no figure.

Each test has equal weight. `run_s` is the wall time, `run_cpu_s` the CPU time. Each is the geometric mean of the test times after penalties (for Markdown, just the 25-conversion time). Within a language the implementation with the smallest product of build and run wall time supplies **both** coordinates. All alternatives stay in the raw file. Divide the selected C implementation's build time by each build time, and its run time by each run time. This gives `build_x` and `run_x`; rounding to four digits comes last.
