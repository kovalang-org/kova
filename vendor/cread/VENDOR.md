# Kova C reader

The Kova compiler links a PIC static reader with the host C driver. Choose by **compiler host**, not by the target of a program it builds. `kova_cread.h` defines ABI 1 (`kova_cread`, `kova_cread_free`); tables start with `KCR` version 1 and receipts with `KCP` version 1. The [builtin headers](../aro/include) are embedded, not installed on the include path. System and target headers come from the caller.

`python3 tools/cread.py linux-x86_64` prints the directory only after checking the header and archive SHA-256 pins in [cread.py](../../tools/cread.py). Pass it to the C driver with `-L`, as in [the compiler build](../../tools/gate/README.md#direct-compiler-build). The header's source is `src/c_table/kova_cread.h`, in the compiler's package, since a package can include only headers it holds; the one beside each archive is pinned with it. No Zig tools are needed to use the reader. Every build of the compiler uses the archive of its host, never a bootstrap kit's reader or one from an install.

- `macos-arm64`: macOS release input, baseline arm64, deployment target 15.0. Verify with `python3 tools/cread.py macos-arm64`. The archive check inspects the architecture and deployment target of both the reader and compiler support; the final executable's load commands alone cannot prove those.
- `linux-arm64`: Linux release input, ARMv8-A baseline, GNU libc 2.34. Verify with `python3 tools/cread.py linux-arm64`. Like the x86-64 baseline, this is a reader floor, not qualification of the whole compiler.
- `linux-x86_64`: the ordinary compiler build, baseline CPU, GNU libc 2.34. This is a floor for the reader alone, not a claim about the rest of the executable.
- `windows-x86_64` and `windows-arm64`: baseline CPU, for the GNU ABI (llvm-mingw's libraries), linked by `tools/windows_compiler.py`. Verify with `python3 tools/cread.py windows-x86_64` or `python3 tools/cread.py windows-arm64`.

## Source and update

[Source](source) contains the shim and its transitive imports from the same revision ([Apache-2.0 WITH LLVM-exception](../../LICENSE)). It uses [Aro](../aro/README.md) from Zig 0.17.1 with the listed patches (`vendor/aro` Git tree `c5c20178b1fe118558aa60ddb66cdf003faacf71`); retain the [Zig licence](../aro/LICENSE) for Aro, the standard library and compiler support. When redistributing the archives or linked binaries, also retain the notices for compiler support ported from LLVM and musl (`compiler-rt/`, `COPYRIGHT` and `musl-NOTICES` under `x86_64-linux-musl/` in the [runtime bundle](../runtime/VENDOR.md)).

The producer uses the Linux x86-64 Zig 0.17.1 distribution including its matching `lib` (executable SHA-256 `58959f01285c05a74276f09327b551d42ed6006bf325a78dc661a024e314987b`). `source/build.sh` generates the binding from the public header with `zig translate-c` (baseline SHA-256: macOS arm64 `b78b797899e572d5e22cd1f7c0033ed6885788ddcdaaad01f61fa934bfd9b76d`, Linux arm64 `53d7e9264cd5e0f3bc7c51aa2069bfe13c633d9773a3b1bb64e23b0e2433ed98`, x86-64 `091f1c8e40eef1dc7a8633a0b22b7208ed8794c2a553fa808abce0ca7d9e80e1`, Windows x86-64 `00c6f67cba094080c3a7ae5bcf990c3ef37069183c1fadff588425ef00daa9d7`, Windows arm64 `ac876b39e1af704a69da6ebdf3af12826c366c41f277747f461d179667d0152a`), builds the stripped archive with compiler support and, for Linux, runs `pack.sh` with GNU binutils 2.47.20260726 for x86-64 or Fedora 43 `binutils-aarch64-linux-gnu` 2.45-1 for arm64. The packer numbers local anonymous symbols and read-only data sections in compiler support by table order instead of the worker-dependent Zig suffixes. It uses deterministic `ar` metadata and basename-only member names.

After `translate-c`, `build.sh` uses `git apply` on isolated copies of Aro and Zig's `lib`. Our [target patches](source/targets.patch) keep only the builtin lists (common, x86/x86-64, AArch64/Neon and WebAssembly) and CPU model and feature lists reachable from [the reader's targets](source/src/target.zig). Keep those lists in sync when adding a target. This avoids relocating pointers for architectures the reader cannot be asked about.

The same patch gives Android x86-64 its 128-bit `long double`, sets the Android API macros, and adds the iOS platform macros and Apple arm64 processor macros. The reader models Apple Clang's default CPUs: A7 on iOS devices, M1 on arm64 macOS and the iOS simulator. This is a fixed target profile, not a query of the host CPU, installed toolchain or `CC` flags. On arm64 macOS, `c-table-parity` compares the reader's processor macros and deployment target with the selected Apple Clang. The [Aro patches](../aro/README.md#patches) implement `#import` by file identity. The [reader](source/src/c_header_reader.zig) enables Blocks and framework search for iOS and macOS. It requests Bionic's single declaration of `ioctl` on Android.

The shim sets Zig's `signal_stack_size` to null. The host owns its signal stacks. The reader has no Zig main and spawns no threads: on every host its synchronous I/O uses `Io.Threaded.global_single_threaded`, whose async and concurrent limits are both zero. Zig would otherwise reserve 256 KiB of thread-local storage per thread for a signal stack it never installs.

The producer also needs `llvm-objcopy` and `llvm-nm` on `PATH` (LLVM 23.1.8). Only the compiler-support member is rewritten: it must not supply the host's byte routines to the program linking the reader. Its definitions become local on ELF and Mach-O; on COFF, which lacks that operation, its weak aliases and fallbacks take private names. The build checks the finished archive for the original definitions. Math and compiler helpers keep their names.

From the repository root, on x86-64 Linux:

```sh
python3 tools/check_cread_archive.py "$(mktemp -d)"  # consumer checks only
work=$(mktemp -d)
python3 tools/check_cread_archive.py "$work" --rebuild linux-x86_64
```

For macOS arm64, on the same x86-64 Linux producer:

```sh
work=$(mktemp -d)
python3 tools/check_cread_archive.py "$work" --rebuild macos-arm64
```

Zig produces the Darwin archive directly with basename-only members and zero timestamps. One worker (`-j1`) fixes the numbering of local symbols. The rebuild cross-links the probe for macOS 15.0. On an arm64 Mac run `python3 tools/check_cread_archive.py "$(mktemp -d)"` to link and execute the probe with the system C driver. Running on a newer Mac does not establish compatibility with macOS 15.

For Windows x86-64 or arm64, on the same producer:

```sh
work=$(mktemp -d)
python3 tools/check_cread_archive.py "$work" --rebuild windows-x86_64  # or windows-arm64
```

Zig builds it with one worker too, and `build.sh` renames the members, whose names hold the cache's path. No probe is linked: `kova.exe` on Windows is what tries it.

For Linux arm64, on the same x86-64 producer, install the prefixed AArch64 GNU binutils (`aarch64-linux-gnu-ar`, `-nm`, `-objdump`, `-objcopy`) alongside the native ones:

```sh
work=$(mktemp -d)
python3 tools/check_cread_archive.py "$work" --rebuild linux-arm64
```

The Linux arm64 rebuild cross-links the consumer against GNU libc 2.34. Separately run `python3 tools/check_cread_archive.py "$(mktemp -d)"` on arm64 Linux with the system C driver to link and run it natively. Check the archive and linked probe on glibc 2.34 before updating the pin. The reader object uses the baseline CPU; compiler support includes out-of-line atomic helpers whose baseline branches bypass LSE instructions.

Each `--rebuild` command runs the producer twice under different source paths with separate empty local and global caches. It compares the bindings, headers and archives byte for byte, links the probe (but for Windows), then compares it to the pin. The only source inputs are `source/`, `vendor/aro/` and `src/c_table/kova_cread.h`. To update, review the source and licence changes, check the wire versions against `src/c_table/wire.kova`, and inspect any difference from the old pin. Never promote builds that disagree with each other. Copy `libkova_cread.a` and `kova_cread.h` together from `$work/cread/first/`, update the hashes, then repeat the checks and run the C ABI cases and table parity. Keep a new ABI separate from any historical pair.
