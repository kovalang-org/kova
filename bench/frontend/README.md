# Kova front end

Lex, parse and run the checked formatter on Kova's standard library and case sources. The Kova package is a port of the original Zig front end, with the same grammar and format checks but using Kova's owned storage. The syntax rejection cases exercise the parser as well as the valid inputs: 355 of 5,116 files are expected to be rejected before formatting.

[`snapshot.tar.xz`](snapshot.tar.xz) (3.56 MiB) contains the tracked `.kova` files under `lib/std/` and `tests/cases/` and the [Zig sources loaded by the reference build](zig/sources.txt), all from commit `8847a3f42b9d14556a4a38f3806af294e24426d5`. Runs need neither that commit's Git history nor a download. The harness verifies the archive's SHA-256, extracts it into the run directory, and generates one sorted, NUL-terminated path manifest for both programs.

Each lane must match the recorded counts for files, input bytes, tokens, unchanged files, changed files, syntax rejections and output bytes, with zero formatter failures. A shared checksum covers the result in manifest order: the outcome for each file and, when changed, the new length and every output byte. Unchanged output is the verified input; rejected files produce no output. The checked formatter itself verifies the resulting syntax tree, comments and idempotence.

To regenerate the archive, run from the repository root in a checkout that has the pinned commit. Only regeneration needs the `xz` command; the harness extracts with Python.

```sh
scratch=$(mktemp -d)
git archive --format=tar 8847a3f42b9d14556a4a38f3806af294e24426d5 -- \
  ':(glob)lib/std/**/*.kova' ':(glob)tests/cases/**/*.kova' \
  $(cat bench/frontend/zig/sources.txt) > "$scratch/snapshot.tar" &&
  xz --threads=1 -8e -c "$scratch/snapshot.tar" > bench/frontend/snapshot.tar.xz
rm "$scratch/snapshot.tar"
rmdir "$scratch"
```

`frontend_row.py` pins the archive hash, and `scoreboard_inputs.py` records the output both programs must produce.

Run the row from the repository root:

```sh
scratch=$(mktemp -d)
kova="$(tools/kova_at.py --release-exact HEAD)/bin/kova"
python3 bench/bench.py "$scratch/check" --kova "$kova" --smoke --only frontend
python3 bench/bench.py "$scratch/full-check" --kova "$kova" --smoke --full --only frontend
python3 bench/core_llvm.py "$scratch/llvm" --kova "$kova" --reps 1 --only frontend
```

Use the same compiler and the shared timing host for the last command. It compares Kova release with Clang `-O2` on the same core graph and the original Zig source compiled with Zig `ReleaseFast` for the baseline CPU. The benchmark's Kova package does not import C: it uses Kova's bundled heap on Linux, not the system allocator. Both programs preload inputs before starting their phase clocks. Lex, parse and format report monotonic elapsed time; the scoreboard uses whole-process CPU from the harness, not their sum. That is one vote in compiler comparisons. The LLVM report compares native with LLVM per phase, in addition to whole-process CPU.

The port and its reference are [Apache-2.0 licensed](LICENSE).
