# Kova C reader

The Kova compiler links a PIC static reader with the host C driver. Choose by **compiler host**, not by the target of a program it builds. `kova_cread.h` defines ABI 1 (`kova_cread`, `kova_cread_free`); tables start with `KCR` version 1 and receipts with `KCP` version 1. The 13 [builtin headers](../aro/include) are embedded, not installed on the include path. System and target headers come from the caller.

`python3 tools/cread.py linux-x86_64` prints the directory only after checking the header and archive SHA-256 pins in [cread.py](../../tools/cread.py). Put it first on `CPATH` and pass it to the C driver with `-L`, as in [the compiler build](../../compiler/PORTING.md). No Zig tools are needed to use the reader. The arm64 Linux and macOS builds still use a locally built reader.

- `linux-x86_64`: the ordinary compiler build, baseline CPU, GNU libc 2.34. This is a floor for the reader alone, not a claim about the rest of the executable.
- `linux-x86_64-native`: **only** for reproducing the compiler built at `2dabda44b17ed670bff1783f3aec3f1e72bf2d24` on a Ryzen 5 8600G with Fedora 43, glibc 2.42. Use that name instead in the verification command. It contains AVX-512 instructions and imports `arc4random_buf` (glibc 2.36); never select it by architecture alone. These are the exact installed bytes. A fresh build of that native reader produced the same reader object but 17 different local `__anon_` symbol and section suffixes in `compiler_rt.o`. Keep this pin intact for byte comparisons; a new digest is not a reproduction, even if the final link happens to match.

## Source and update

[Source](source) contains the shim and its transitive imports from the same revision ([Apache-2.0 WITH LLVM-exception](../../LICENSE)). It uses [Aro](../aro/README.md) from Zig 0.17.1 with the listed patches (`vendor/aro` Git tree `de57663efb05f12956f6a2121b9fb878563d1a91`); retain the [Zig licence](../aro/LICENSE) for Aro, the standard library and compiler support. When redistributing the archives or linked binaries, also retain the notices for compiler support ported from LLVM and musl (`compiler-rt/`, `COPYRIGHT` and `musl-NOTICES` under `x86_64-linux-musl/` in the [runtime bundle](../runtime/VENDOR.md)).

The producer uses the Linux x86-64 Zig 0.17.1 distribution including its matching `lib` (executable SHA-256 `58959f01285c05a74276f09327b551d42ed6006bf325a78dc661a024e314987b`). `source/build.sh` generates the binding from the public header with `zig translate-c` (baseline SHA-256 `89d6ee9d7810ae3e4bf77eab15baff87eedb114820ac86673f6ee9cb3fbb5747`), builds the stripped archive with compiler support and runs `pack.sh` with GNU binutils 2.45.1. The packer numbers local anonymous symbols and read-only data sections in compiler support by table order instead of the worker-dependent Zig suffixes. It uses deterministic `ar` metadata and basename-only member names.

From the repository root, on x86-64 Linux:

```sh
python3 tools/check_cread_archive.py "$(mktemp -d)"  # consumer checks only
work=$(mktemp -d)
python3 tools/check_cread_archive.py "$work" --rebuild linux-x86_64
```

The second command runs the producer twice under different source paths with separate empty local and global caches. It compares the bindings, headers and archives byte for byte, probes the result, then compares it to the pin. The only source inputs are `source/` and `vendor/aro/`. To update, review the source and licence changes, check the wire versions against `compiler/src/c_table/wire.kova`, and inspect any difference from the old pin. Never promote builds that disagree with each other. Copy `libkova_cread.a` and `kova_cread.h` together from `$work/cread/first/`, update the hashes, then repeat the checks and run the C ABI cases and table parity. Keep a new ABI separate from any historical pair.
