<!-- ape -->
Private docs + task board: if `ape/` exists, run `ape`, then read `ape/_FRAMEWORK.md` and `ape/PROJECT.md`; they
add to this file, which holds the rules shared with everyone working on the code.
<!-- /ape -->

Run `zig build` from the repository root; the executable is `zig-out/bin/kova`. Run `python3 tools/test.py fast` for development checks. See [src/AGENTS.md](src/AGENTS.md) for notes on the pinned Zig version.

`fast` is a budget: a compiler change in about 60 s wall and 150 CPU-s, tools or docs in about 30 s. It checks what the change can break; bug hunts (the differential, fuzzers, native probes, whole-corpus sweeps) run only in the scheduled `main` and `full`. A commit that adds to `fast` states the measured cost and why the scheduled runs would catch it too late ([tools/gate/README.md](tools/gate/README.md#working-tree-checks)).

`src/` contains the compiler; `lib/std/` and `lib/runtime/` ship with programs. See [tests/cases/README.md](tests/cases/README.md) for the case layout and [tests/probes/README.md](tests/probes/README.md) for native probes. For benchmarks, see [bench/README.md](bench/README.md); `tools/kova_at.py REF` prints the prefix of a shared optimised kova of a commit (built once per host), so never build a base compiler yourself.
