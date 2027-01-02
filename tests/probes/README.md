# Native probes

If a Kova test file and `expected.txt` can show the behavior, add a [case](../cases/). Use a probe for what the snapshot cannot show, such as binary bytes, symbols, C hosts, or launch state. Put source-level rejection diagnostics in cases, including those for borrow and move rules. The [case format](../cases/README.md) describes how to select the checking heap and sanitizers.

From the repository root:

```sh
kova=$(python3 tools/dev_compiler.py)
python3 tests/probes/run.py "$kova" --filter=iterator,held
python3 tests/probes/run.py "$kova" --jobs=2
python3 tests/probes/run.py "$kova" --tier=fast
python3 tests/probes/run.py "$kova" --list
```

For a focused check, run just the probe families that cover the changed code. `--list` includes opt-in probes and runs nothing. `--tier=fast` leaves out the heavy probes and the epoll matrix's extra rows, which only the full tier, the default, runs; `--list --tier=full` marks them `(tier: full)`. `--filter` takes comma-separated probe name prefixes; every prefix must match. `--jobs` defaults to 2; use 1 on an overloaded host and at most 3. On a machine configured for [the shared Linux queue](../../tools/heavy.sh), prefix each probe command with `tools/heavy.sh test --`. The probes then share its admission and CPU/memory limits; `test` has no token, and workers do not acquire tokens of their own. The runner prints results in name order, then the ten slowest by wall time. `kova-out/native-probes.tsv` records each verdict and wall and CPU seconds (user + system, including reaped children). Use `--timings=/path/to/probes.tsv` to keep a separate receipt. With an already installed compiler:

```sh
python3 tests/probes/run.py /absolute/path/to/kova \
    --filter=iterator,held --jobs=2 --timings=/path/to/probes.tsv
```

`main`'s `native-probes` lane runs them on x86-64 Linux. On arm64 Linux and on macOS, the target lanes (`tools/target_cases.py`, in the arm64 VM and on the Mac) run `run.py` natively over every probe but those whose header says they test what only x86-64 has, such as its instructions (`# x86-64-only`, below), and on macOS those whose header says they test what only Linux has (`# linux-only`, below: epoll, ELF, the static musl bundle, sanitizers); each skip says why, and each target's `known_probe_failures` names those that fail there today, each with why. A probe that reads the machine (its system call numbers, its C runtime bundle `kova-runtime/<arch>-linux-musl`, its disassembly) asks `uname -m` rather than assuming x86-64; one whose Linux check has no macOS counterpart (a build with no C compiler, `--sanitize`) keeps that row behind `uname -s` (`sys.platform`) and runs the rest there.

No probe needs a Zig executable. The [external Zig consumer](../../tools/gate/README.md) runs only on explicit dispatch.

Direct runs of threaded probes need a matching `kova-threads` beside `kova`. On x86-64 Linux `tools/test.py` builds the private `cmd/kova_threads` entry point with the selected Kova compiler and binds both binaries to the same runtime. The ordinary compiler selects I/O automatically; `kova-threads` runs only the threaded variants. A local run can supply `KOVA_PROBE_RELEASE` to select a separate compiler for the epoll checking-heap, ASan and TSan variants. On x86-64 Linux with a musl host or target, only `static-runtime` is available.

## Checking C hosts without running them

```sh
python3 tests/probes/compile_c.py --provision
python3 tools/test.py fast --only probe-c
```

Only the first command uses the network (`curl`). It caches four Debian 13 packages in `~/.cache/kova/probe-c`. Copying those same files there works offline. Without the cache, local `fast` reports `not run` with the provisioning command. An incomplete or corrupt cache fails: remove the damaged package and provision again. Hosted `python-tests` requires the check; its workflow restores a cache keyed by [the pins](compile_c.py) and provisions before testing.

Each check verifies all four package SHA-256s, uses `ar` to unpack only the two targets' include files into fresh temporary directories, and verifies each combined tree. Use a case-sensitive filesystem for `TMPDIR`: some Linux header names differ only in case. Clang (`--no-default-config`, `-nostdinc`) sees the repository headers, its own resource headers and one target's headers. The log identifies the compiler and resource headers by SHA-256. These are **probe preprocessing inputs only**. This checks GNU C syntax and types for both Linux targets; it neither links nor runs a probe, and does not change the glibc 2.34 floor for shipped artifacts.

To update, select a fixed [Debian snapshot](https://snapshot.debian.org/) of `main`'s `cross-toolchain-base` packages. Verify the distribution's `InRelease` with the Debian archive keyring, then its SHA-256 for `main/binary-amd64/Packages.xz` and that index's SHA-256s for `libc6-dev-{amd64,arm64}-cross` and `linux-libc-dev-{amd64,arm64}-cross` (architecture `all`). The snapshot provides the packages' copyright notices and corresponding source; no packages ship here. Check the target paths and licenses before updating the timestamp, versions and package hashes. For each triple unpack both packages independently and compute `tree_digest` over `usr/TRIPLE/include`: SHA-256 of the concatenated relative path, NUL and raw file SHA-256 for each regular file in sorted Python path order. Update both tree hashes and run the commands above.

## Families

| Change | Probe prefixes for `--filter=` |
|---|---|
| User iterators, their captures, continuations and exits | `iterator` |
| Held views and resources, lock identities and operands | `held,guarded-strlen` |
| Tasks, publication and child detach | `task,child-pid-detach` |
| Task scheduling, group cancellation, deadlines or simulated ordering ([opt-in stress matrix](tasks-matrix/README.md)) | `tasks` |
| Epoll I/O, workers and resolver | `epoll` |
| HTTP connection reuse under descriptor pressure, resets and incomplete replies | `http-idle` |
| Compressed HTTP answers read by zlib, and no encoder in a server without them | `http-compressed` |
| Stand-in ELF, runtime archive closure and execution | `static-runtime` |
| Written ELF function symbols | `static-symbols` |
| Constants' read-only storage, one copy per program | `static-constants` |
| Views, addressable places and function results | `nullable,nested-,view-,item-views` |
| Closures, interfaces and function values | `generic-code` |
| Reuse of cached C objects across builds and checkouts | `c-object-reuse` |
| The file of an earlier build's work: many processes that write, use, damage and replace one | `reuse-file` |
| Where kova keeps what later runs of a large program rest on, when it keeps nothing, and an unchanged build beside kept code | `kept-programs` |
| The object for Windows, linked by `lld-link` and read back; nothing runs | `windows-object` |
| Android trusted roots: directory precedence, partial reads and certificate framing, with local files on Linux | `android-roots` |
| Android: the macros the NDK's Clang predefines beside the C reader's, and objects read with the NDK's tools: position-independent, no fixed thread-local block, arm64 code of Armv8.0; nothing runs, and without an NDK it is skipped | `android-ndk` |
| `std`, and what a page can run of `bench/`, as modules: every graph, of 32-bit words, verified after every pass, and every module taken by node; nothing runs | `page-modules` |
| Release calls to loops in a page: kept inside another loop in roots and single-site callers, still inlined elsewhere | `page-loops` |
| The line each kind of panic prints in a page's program: long line and column numbers, places that `std`, tasks and the checking heap are given, and equal bytes from equal builds | `page-panics` |
| Words of 32 bits near 2^31 and 2^32, small integers through callbacks and memory above 2^31, in a page's program run by node | `page-words` |
| A library for JavaScript in node: each type that crosses, both ways, each misuse of `app.js`, and its types | `page-library` |
| Two byte scans: size of a library without waits | `page-library-size` |
| `browser::Events`: listeners, queue pressure, waking tasks and closing views | `page-events` |
| `browser::fetch`: requests, cookies, streaming, stops and failures against local servers | `page-fetch` |
| `std::browser`: each function, what is refused, what is left alone as it is so already, and elements that `js.js` takes and gives, including in promises and streams | `page-elements` |
| Calls of `js.js` in node: each type both ways, throws, wrong results and objects, calls from tasks that wait, and a library that waits for its promises and streams | `page-calls` |
| A library whose functions wait, in node: each type, several calls at once, aborts, errors and panics | `page-waits` |
| Interrupt `build`, `run` and `test` during C compilation, linking and execution | `cli-interrupt` |
| Interrupt `check` and `test` with source replacements staged | `cli-interrupt-rewrite` |
| A page's program that waits for promises and streams of `js.js`, in node; `tools/browser_lane.py` runs it in browsers | `page-promises` |
| A page's program with C: structs by value and variable arguments against what Emscripten compiles, C that waits while the page calls into it, and C that a page's program can't have | `page-c` |
| `kova test` in Chrome and Firefox: its output beside the same tests on this machine, pages that hang, leave or call JavaScript, who the server answers, and nothing left after a run, also one that is ended | `page-tests` |
| `kova run` for a page: the files it serves and to whom, an edit at the next load, what the page prints in Chrome and Firefox, a program with C that reads a file, and what a build writes | `page-run` |
| WebAssembly for each operation on numbers and vectors, run in node on every lane and compared with native results; and for random graphs, compared with a walk over each graph | `wasm-operators` |
| The executables kova's own linker writes for Windows, read beside `lld-link`'s of the same inputs; nothing runs | `windows-image` |
| C ABI and OS linking | `c-,overaligned,paired-c-abi,system-cc` |
| The bundled heap (`vendor/mimalloc`, [`bundled_heap`](../../src/sanitized_image.kova)), on every mimalloc bump | `static-heap,overaligned,allocator` |
| When a heap asks for huge pages | `compiler-huge-pages` |
| Key bytes std wipes before it frees them | `crypto` |
| Drops, allocation, clone, recursive values and helpers | `allocator,checked-heap,container-drop,drop-,owned-drop,recursive,value-walk` |
| Formatting, fixed arrays and vectors | `tags-format,lanes` |
| Frame layout: homes, spill slots and places shared across live ranges | `frame-sharing` |
| Register allocation: values kept in registers across calls | `registers-` |
| Copies of small records and sums: each lane read inside one store | `copy-widths` |
| What a crash of the compiler says, and that a program's or test's crash stays its own | `compiler-crash` |
| How deep code may nest: the parser's limit, and code at it in both tiers | `nesting` |
| The runtime's byte searches, comparison and moves, against byte loops | `runtime-searches` |
| `std`'s password hash: its vector, failed allocation and wipes | `password-kdf` |
| Hosted, written and sanitized execution, I/O and launch | `decline,helper-protocol,hosted,launch-,main-,nonblocking,paired-test-io,ptr-,static-io,test-fork,tty-,written` |

## Add a probe

Add a directory named `<family>-<subject>` with its fixtures and `probe.sh`. No registry. The runner invokes the script with Bash and three arguments: the absolute paths to installed `kova`, `zig` (empty if not supplied), and the probe's private scratch directory. The working directory and `TMPDIR` are that scratch directory. A run-private `XDG_CACHE_HOME` lets probes reuse cached compiler inputs; use a probe-private cache when testing cache behaviour. The runner sets `KOVA_TEST_FRESH=1` so probes execute their tests; a probe testing the pass cache explicitly unsets it. Copy inputs to scratch before editing them. Write outputs to scratch, never beside the fixture files. The runner sets `RLIMIT_CORE` to 1 byte, which Linux treats as no core at all, not even for a piped handler such as systemd-coredump, which a dying program would otherwise wait for; do not set it to 0 in a probe.

`# variants: name1 name2` gives each variant a `directory-name` result and passes its suffix as a fourth argument. Repeat the line for longer lists. `# opt-in: tasks` requires a matching filter starting with `tasks`, so the broader `task` filter still selects only the routine task probes. An opt-in probe is on no run list: neither the default run nor `tools/test.py fast` runs it when its files change; run it by hand with its filter.

Declare mandatory inputs in the header, including those used by helpers: `# requires: zig kova-threads` names both, `# requires (threaded): kova-threads` just the sibling compiler for one variant. Prefix an input with `linux:` if only the Linux branch uses it. A missing required input fails the run. `fast` expands the selected prefixes and variants before deciding whether to build the threaded compiler.

At the top of `probe.sh`, put `# needs: tool1 tool2` (blank for no extra tools). Use `tool1|tool2` for alternatives and `cc:clang` or `cc:cc` for the first word of `$CC`, with the named default if unset. A missing tool skips the probe by name locally but fails a hosted lane. For an optional SDK, declare a platform requirement in `run.py`'s `ONLY` instead: the lane uses the same check to predict exactly which probes must skip. `loopback` requires an IPv4 loopback bind; none of the epoll probes needs internet access. `# tier: full` keeps a heavy probe, every variant, out of the fast tier. `# fast: name1 name2` keeps a variant probe's other variants out of it: an epoll fixture names one plain row and one TSan row, and the dev, heap and ASan rows run in the full tier. `# serial` means no other probe from this invocation may run beside it. `# out-of-line: app::f app::T.g` names functions as their symbols spell them, and the runner passes the list to `kova` as `KOVA_INTERNAL_OUT_OF_LINE` (comma-separated): no call splices them, so a probe that reads one function's machine code keeps reading it whatever the size rules splice. Name the function the probe disassembles, and keep its body the size its subject needs; the probe still checks that the symbol is there, since a run outside `run.py` passes no list. `# linux-only: why` says the probe tests what only Linux has, and `# linux-only (name1 name2): why` that those variants do: on any other system `run.py` skips them, saying `Linux only: why`, and the target lanes count them as skipped by design, not for a missing tool. `# x86-64-only: why` (or `(name1 name2)`) does the same for what only x86-64 has (its instructions in the disassembly, its limits): on any other machine (`uname -m`) `run.py` skips them, saying `x86-64 only: why`. `# links-linux: why` asks for the Linux archives on a remote Mac. `# links-macos: why` asks for the macOS archives on remote Linux and says the probe builds a program for macOS (`--target=macos-arm64`): a hosted Linux job without the macOS archives skips it, and its report names it. `# emscripten: why` requires Emscripten (`emcc` on the `PATH`), and `# android-ndk: why` a complete stable Android NDK r28 or later. The hosted x86-64 Linux probes use the release NDK already installed in the runner's SDK. Without the required SDK the report names each probe left out. A probe with none of these lines runs everywhere; one that reads the machine and checks either target's code asks `uname -m` instead (above). A probe whose files (its directory, Markdown aside) build with the epoll backend (`KOVA_INTERNAL_IO_EPOLL`), include a Linux-only header (`sys/epoll.h`, `sys/eventfd.h`, `sys/signalfd.h`, `sys/inotify.h`, `sys/prctl.h`, `linux/…`) or use `memfd_create`, GNU ld's `--wrap`, `taskset` or `readelf` and has no `# linux-only` line, or whose files use what no other machine builds (an x86 intrinsics header such as `immintrin.h` or `cpuid.h`, `-march=x86-64`, `-msse`/`-mavx`, an x86-64 register in inline assembly) in a file that doesn't ask which machine it is on (`__x86_64__`, `uname -m`) and has no `# x86-64-only` line, or which name `--target=macos-arm64` and have no `# links-macos` line, fails [test_runner.py](test_runner.py), which `tools/test.py fast` runs after any change here. Nothing catches a probe that greps x86-64 disassembly without the line (a probe that checks both machines' instructions reads the same); the arm64 lanes fail it. A C source of the probe that includes the runtime (`static-runtime/layout.h` or a header under `runtime/`) binds names a runtime change can rename, so `tools/test.py fast` compiles it after every runtime change ([compile_c.py](compile_c.py), for x86-64 and arm64 Linux, nothing run): once with no defines, or once for each `# c-check: FILE.c... -DNAME[=VALUE]...` line that names it, giving the defines of each configuration the probe builds it in (the I/O backend, a library build). The lines are a copy: the probe's own build (its `probe.sh`, `check.sh` or Python) passes its defines itself and never reads them, so a change to the defines a probe builds a source with changes its `# c-check:` lines in the same commit: a configuration they leave out is compiled after a runtime change only by the probe's own run, in `main`. A C host that includes `static-runtime/layout.h` and links the shared runtime (`kova-runtime/libkova-runtime-*.so`) defines `STANDIN_SHARED_RUNTIME`: that runtime's heap is its own and exports no names, and the define sends the host's copy of the runtime's allocations to it. The watchdog stops a probe after 150 s without output or a change to the entries in its work directory (its `TMPDIR`), or after 750 s in all, with a 5 s kill grace. That lets a series of builds finish on a busy machine without giving a silent hang the whole time. Split a slow probe, do not raise the cap. On macOS the probes run under its bash, 3.2: expand an array that may be empty as `${a[@]+"${a[@]}"}` (3.2 calls `"${a[@]}"` of an empty one unbound), and use no `mapfile`, `{fd}` redirections or GNU-only options (`head -n -1`, `sed -i`). Bash 3.2 ends a script at such an error with its EXIT trap's status, often 0, so `run.py` fails a probe whose log shows bash's `unbound variable` or `bad substitution` error, whatever its status.

Assert on exit status and program output, not backend counters. To show that an optimisation happened when the output cannot distinguish it, also check the pass report. A deliberate native decline checks exit 125 and the blocker text. Keep checking-heap, sanitizer and ELF checks when moving tests.
