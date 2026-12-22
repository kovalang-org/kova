# Process startup

Two separate executables in Kova, C, Go and Rust. Neither is in the headline set.

- `startup/hello` takes no arguments and prints `hello, world` followed by a newline. It contains no CLI code.
- `startup/cli` reads a small ASCII text file and prints the counts requested by `-l` and `-w` (default: both). An unterminated last line counts; words are runs of non-whitespace. The scoreboard generates a 4,041-byte file with spaces, tabs, blank lines and no trailing newline, verifies its SHA-256 digest, then passes `-l -w PATH` and checks for `lines=193 words=770`.

The CLI uses Kova's `flags::Parser`, `FileReader.read_all`, `String.lines` and `String.words`; C's `getopt` and `getline` with an `isspace` loop; Go's `flag`, `os.ReadFile`, `bytes.Lines` and `bytes.FieldsSeq`; and a small `std::env::args_os` loop, `fs::read_to_string`, `lines` and `split_whitespace` in Rust. The comparison is for `-l -w PATH` on the same ASCII input, not for equivalence of the flag parsers or of the text libraries on other inputs.

## Run

From the repository root on x86-64 Linux:

```sh
scratch=$(mktemp -d)
python3 bench/bench.py "$scratch/check" --kova "$(command -v kova)" --smoke --only startup
KOVA_BENCH_MODE=0 tools/heavy.sh measure -- python3 bench/startup/measure.py "$scratch/check"
```

The smoke run builds the ordinary release binaries: static-musl Kova, dynamic C with the system libc (glibc on a glibc host, `clang -O2`, no unused libm dependency), Go and Cargo release, all for baseline x86-64. The batch runner checks their digests before timing. To include the like-for-like C reference in the same run, build it as shown below and add `--musl "$scratch/musl"` to the command above. On a machine without the shared-host queue, pin the batch with `taskset -c CPU` instead of `tools/heavy.sh measure`.

The batch starts 1,000 processes per kernel and lane (`--runs`), serially on one CPU, with default runtime settings. `--batches` takes one to three readings and rotates which lane goes first. The same small static-musl launcher times `posix_spawn` through `wait4` with a monotonic clock in every lane. Wall time includes process creation and reaping, but not Python, output verification or recording samples. CPU (user plus system), peak RSS, and minor and major faults come from the child, including its side of spawn but not the launcher process. The static launcher avoids a dynamic loader and shared libc adding an RSS floor. A dash in the peak RSS column means Linux reported zero at `wait4`'s accounting granularity, not that the process touched no memory.

All children write to a regular file; each run must exit zero with no stderr and print the exact expected line. The batch reports the median and nearest-rank p90 for each metric, executable size in bytes, and Kova divided by each lane for median wall and CPU time. These are repeated launches of already checked programs on cached input, not cold disk starts.

## Like-for-like static C reference

The native Kova executables here are statically linked with musl. C built with static musl is the closest startup reference: it shares the libc family and, like Kova, does not pay for a dynamic loader or shared library relocations. The system C build still answers what an ordinary dynamic C binary costs on this machine; its comparison with Kova includes libc and linking differences.

Build the same C sources with Clang against the [pinned musl kit](../../vendor/runtime/VENDOR.md). This diagnostic is not a scoreboard lane. They are stripped, so their on-disk size holds no debug information or symbols; the other sizes are as built.

```sh
mkdir "$scratch/musl"
for kernel in hello cli; do
    python3 bench/startup/static_musl.py "bench/startup/$kernel/c/main.c" "$scratch/musl/startup_$kernel"
done
```

For a startup breakdown, run `strace -f -c` on one invocation per lane and `strace -f -o trace` for its syscall list. Use the binaries and arguments in the smoke receipt. A separate trace with `-e inject=write,writev:delay_enter=1s` lets you read `/proc/PID/smaps` immediately before stdout, even for lanes that use `writev`. It gives a snapshot of each mapping, not a peak RSS or timing measurement.
