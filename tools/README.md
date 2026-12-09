# Repository tools

Run commands from the repository root.

| Job | Entry point and inputs |
|---|---|
| Compiler checks | `python3 tools/test.py fast` for working-tree changes, `main` or `full` for committed checks, which also run on a [GitHub-hosted runner](gate/README.md#on-a-github-hosted-runner). See the [test tiers and options](gate/README.md#toolstestpy). |
| Core image checks | [core_check.py](core_check.py) compares executable artifacts in named sections. `test.py fast --only core` runs the sections routed by the diff and the smoke set; `main` and `full` run all sections. |
| Remote arm64 and macOS hosts | [remote_run.py](remote_run.py) runs a command on a commit natively on a Mac, in the environment of the user's login shell, or in the arm64 Linux VM on it ([remote_run_vm.yaml](remote_run_vm.yaml)), one heavy run at a time on the whole Mac, the test tiers' lanes first ([why](gate/README.md#the-mac)); `setup` installs both. `--exec FILE` runs a program built here instead, as `KOVA_INTERNAL_RUNNER` for `kova run --target=linux-arm64`. |
| Other targets' cases | [target_cases.py](target_cases.py) judges a target lane's report against the cases [tests/targets/](../tests/targets/) names as passing there; `test.py fast` runs the `linux-arm64` lane under qemu-user over the cases a change touches (and a sample after a change to the lane itself), and `main` and `full` run it natively in the arm64 Linux VM through it, and the `macos-arm64` lane on the Mac, with the Mac's unit tests ([format](../tests/cases/README.md#other-targets)). |
| Optimised compiler of a commit | [kova_at.py](kova_at.py) `REF` prints the prefix of a ReleaseFast (or `--optimize ReleaseSafe`) install of REF's commit, kept in `/var/tmp` and built once per host; see [bench/README.md](../bench/README.md#optimised-compilers-of-a-commit). |
| Host resource limits | [heavy.sh](heavy.sh) admits builds, tests and benchmarks under shared CPU, memory and wall-time limits. The test and benchmark entry points use it directly. |
| No core dumps from checks | A tool that runs programs which may crash on purpose calls [no_core_dumps.py](no_core_dumps.py) first; `test.py`, `heavy.sh` (every gated command), `remote_run.py`'s far side and the bench entry points do for everything they start, and the case runner sets the same limit itself. Never set the core limit to 0 in a check: that still runs a piped core handler. |
| Native regression probes | `zig build native-probes`; see the [runner and fixture format](../tests/probes/README.md). |
| Seeded comparison of both compiler tiers | `zig build difftest` runs [difftest.py](difftest.py) against [recorded results](difftest-expected.jsonl). |
| Ownership and borrow checks | See [soundness/](soundness/README.md) for generated matrices, hand probes, fuzzing and seed replay. |
| Crypto, certificates and TLS conformance | `zig build tls-suites` runs the default suites in `tls_suites/`; use `-Dsuite=NAME` for one. The live internet smoke runs only via `zig build tls-suites -Dsuite=live`. See `zig build --help` for requirements. |
| Static runtime build | [collect_musl.zig](collect_musl.zig) collects pinned link inputs and uses [static_archive.zig](static_archive.zig) to strip their debug sections; that tool also names each archive member by its basename, not its path in the Zig cache. [seal_static_runtime.zig](seal_static_runtime.zig) applies fs-verity where available. The build calls them. |
| Documentation examples and links | `zig build check-docs` runs [check_docs.py](check_docs.py); `zig build test` runs [doc_links.py](doc_links.py). [unwrap_md.py](unwrap_md.py) normalizes prose, and [private_refs.py](private_refs.py) checks tracked files for references unavailable to public readers. |
| Compiler source map | `python3 tools/src_map.py` regenerates [src/MAP.md](../src/MAP.md). `zig build test` checks it. |
| C calling conventions | [c_abi_tables.py](c_abi_tables.py) writes `src/core/abi/tables/`, where Clang passes each argument and result of its cases under x86-64 SysV, AAPCS64, Apple arm64 and Win64; the unit tests check the compiler's placement functions against them. After changing its cases, rerun it and check in the tables; `--check` compares only. |
| arm64 instruction words | [arm64_encodings.py](arm64_encodings.py) writes the words of the arm64 encoder's test table in `src/native/arm64/encode.zig` as the pinned Zig's assembler gives them; after adding a row, rerun it; `--check` compares only. |
| Standard-library SIMD declarations | After changing the supported [vector types](../design/expressions.md#simd-vectors) or their shared methods, run `python3 tools/vectors_kova.py` and check in the regenerated [vectors.kova](../lib/std/vectors/vectors.kova). Edit the generator, not the output. |

Add a core check to a section whose routing paths include its fixtures and probe inputs. Keep the smoke set bounded to common core paths; checks that need a whole-route sweep belong in the committed tiers.
