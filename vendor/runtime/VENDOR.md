# Linux static link inputs and Windows headers

`x86_64-linux-musl.tar.xz` (SHA-256 `c18603917776159cd8c6235842b1c7f1d196f46a7eced41845dc78b5d5f0ae3b`) contains only external target inputs. Zig 0.17.1's musl port splits libc functions among `libc.a`, `libzigc.a` and `libcompiler_rt.a`. Keep all three with the matching static non-PIE startup object `crt1.o` and the four include trees. No compiler, Kova runtime, heap or standard library object comes from this archive.

`aarch64-linux-musl.tar.xz` (SHA-256 `b113c7de33cd1c28e92ffe2478779b8d7801d8da303c38f418db0837db2651d7`) adds the corresponding arm64 startup object, three archives and two architecture-specific include trees. It is not standalone: use it with the x86-64 archive for the common headers and notices. The local compiler tests build both kits together, with a single runtime identity. The standalone command below builds only the x86-64 development kit.

Keep the notices with the files they cover, including when distributing statically linked programs:

- `crt1.o` and `libc.a`: musl `COPYRIGHT` (MIT, with a header and startup exception) and `musl-NOTICES` (including the BSD terms for TRE, math and crypt).
- `libzigc.a` and `libcompiler_rt.a`: Zig's `lib/c.zig` and `lib/compiler_rt.zig` and their imports (`Zig-LICENSE`, MIT). The ports of musl routines also carry the musl notices. For builtins ported from LLVM compiler-rt, see `compiler-rt/` (Apache-2.0 with LLVM exception and legacy terms).
- Sysroot: original header notices and `linux-licenses/` for Linux userspace headers (including the Linux syscall exception).

## Build and check the runtime

From the repository root on Linux x86-64, use Python 3.12+, Clang and GNU ar. First [provision the compiler Git dependency](../../tools/gate/README.md#compiler-git-dependency). The bootstrap Kova executable must already be configured to build a compiler command: its runtime and std environment, and `CPATH` and `LIBRARY_PATH` for the C reader. Use absolute paths to dedicated kit directories (as set by `tools/bootstrap/seed.py`); their contents and search order are inputs to both build and verification. These host paths are not used to compile target C. No Zig toolchain is needed.

```sh
python3 tools/build_runtime.py --kova "$KOVA" "$OUT/bin"
identity=$(python3 tools/build_runtime.py --verify "$OUT/bin") || exit 1
export KOVA_SELFHOST_RUNTIME_BIN="$OUT/bin" KOVA_SELFHOST_RUNTIME_ID="$identity"
# Build executables explicitly: ordinary tests can run in memory with the host runtime.
"$KOVA" build --out-dir="$OUT/normal" tests/cases/programs/hello
"$OUT/normal/hello"
"$KOVA" build --internal-checked-heap --out-dir="$OUT/checked" tests/cases/programs/hello
"$OUT/checked/hello"
```

Use an absolute `OUT` outside the source tree and a new `bin` directory. This builds only the written development runtime with automatic I/O, for both heaps. It does not install the compiler or std images. The Kova command indexes the actual installed archives. The ID covers the recipe, target pin, writer and compiler package sources (including declared path dependencies and Git content pins), C reader kit, runtime, std (both checkout and bootstrap sources), mimalloc, Clang and ar executables and Clang resource headers. This is a declared-input ID, not a fingerprint of the host system or its shared libraries. Record the bootstrap compiler (including its runtime and std image) and installed binary provenance separately; they are not part of the ID.

Run `--verify` before reuse, with the same sources and tools. It recomputes the ID and compares all files under `kova-runtime/` against `runtime.json` beside it. A source edit, replaced archive or stale index must fail, even when file sizes match. This checks accidental mixtures, not authenticity of an untrusted install. The compiler alone can fall back to reading archives when an index is stale.

## Refresh the external archive separately

Use the official Linux x86-64 Zig 0.17.1 distribution (`zig` SHA-256 `58959f01285c05a74276f09327b551d42ed6006bf325a78dc661a024e314987b`), GNU tar and xz 5.8.1. Run in Bash from the repository root. The collector uses a private cold cache, one worker and the actual musl link command, then strips debug data without reordering members. The additional license texts are from Linux v6.12 and LLVM 21.1.8.

```sh
set -euo pipefail
z=$(dirname "$(realpath "$(command -v zig)")")
t=x86_64-linux-musl
d=$(mktemp -d)
trap 'rm -rf "$d"' EXIT
mkdir -p "$d/root/include"
zig run tools/collect_musl.zig -- "$z/zig" "$t" "$z/lib" "$d/cache" "$d/root/$t"
cp "$z/LICENSE" "$d/root/$t/Zig-LICENSE"
cp "$z/lib/libc/musl/COPYRIGHT" "$d/root/$t/"
# musl's COPYRIGHT refers to additional terms in individual source files.
python3 - "$z/lib/libc/musl/src" > "$d/root/$t/musl-NOTICES" <<'PYTHON'
from pathlib import Path
import re, sys
notices = set()
for path in Path(sys.argv[1]).rglob('*'):
    if path.is_file():
        for comment in re.findall(rb'/\*.*?\*/', path.read_bytes(), re.S):
            if re.search(rb'copyright|permission is|redistribution', comment, re.I):
                notices.add(comment)
sys.stdout.buffer.write(b'\n\n'.join(sorted(notices)) + b'\n')
PYTHON
mkdir "$d/root/$t/compiler-rt"
for p in LICENSE.TXT CREDITS.TXT; do
    gh api "repos/llvm/llvm-project/contents/compiler-rt/$p?ref=llvmorg-21.1.8" -H 'Accept: application/vnd.github.raw+json' > "$d/root/$t/compiler-rt/$p"
done
cp -r "$z/lib/libc/include/"{"$t",generic-musl,x86-linux-any,any-linux-any} "$d/root/include/"
mkdir "$d/root/$t/linux-licenses"
for p in preferred/{GPL-2.0,LGPL-2.1,MIT,BSD-3-Clause} exceptions/Linux-syscall-note; do
    gh api "repos/torvalds/linux/contents/LICENSES/$p?ref=v6.12" -H 'Accept: application/vnd.github.raw+json' > "$d/root/$t/linux-licenses/${p##*/}"
done
LC_ALL=C tar -C "$d/root" --format=gnu --sort=name --mode=u=rwX,go=rX --mtime=@0 --owner=0 --group=0 --numeric-owner -cf - include "$t" | xz -6 -T1 > "$d/$t.tar.xz"
sha256sum "$d/$t.tar.xz"
cmp "$d/$t.tar.xz" "vendor/runtime/$t.tar.xz"
```

For the arm64 archive use the same recipe in a fresh directory with `t=aarch64-linux-musl`. Replace the commands between `zig run` and `LC_ALL=C tar` with just:

```sh
cp -r "$z/lib/libc/include/"{"$t",aarch64-linux-any} "$d/root/include/"
```

For a dependency update, reproduce twice before replacing the archive and updating its pin here and in `tools/build_runtime.py`.

## Windows headers

`windows-headers.tar.xz` (SHA-256 `6bf0460f02d91b89799c4ba71ad9655e7b53128086d4e41bf9368f5c8fac1808`) holds the 143 headers of the C library (the UCRT) and the Windows API that the runtime, the private heap, `std`'s C, the runtime's tests and `tools/windows_check.c` include, for x86-64 and arm64. `tools/build_windows.py` compiles those for Windows on any host with Clang and LLD. The release archives include the x86-64 Windows runtime. They are inputs of that build only: no release or program holds one. A source that includes a header the archive lacks fails to compile: rebuild the archive.

They are [mingw-w64](https://www.mingw-w64.org)'s, at commit `31bd54ab7d5fe03c67ed2bb1a57e531b9c7f8cc4`, as Zig 0.17.1 ships them: each is byte for byte that commit's, but `_mingw.h`, which mingw-w64's `configure` makes (here for the UCRT). None is edited. Keep the notices, which are in the archive:

- Most headers name the public domain or the `DISCLAIMER` of the mingw-w64 runtime: the Zope Public License 2.1 (`COPYING`, `DISCLAIMER`, `DISCLAIMER.PD`). `minwindef.h`, `minwinbase.h` and `_mingw_off_t.h` say nothing, so `COPYING` covers them.
- `pthread_compat.h` and `pthread_time.h`, which `<time.h>` includes, are winpthreads': MIT, with the text in each; `pthread_compat.h` also carries a BSD-3-Clause notice from Lockless Inc.

Some headers beside these are under other terms and stay out. `stdarg.h` is GCC's, under the GPL with an exception; Clang's serves. `msxml.h` is generated from a Wine file under the LGPL, and `<windows.h>` includes it unless `WIN32_LEAN_AND_MEAN` is defined, which the build does. `devpkey.h`, which `<iphlpapi.h>` leads to, is Wine's, under the LGPL. The rebuild refuses a header that names either licence; check the notices of every header it adds.

With the Zig distribution, GNU tar and xz named above, and Clang 21 or 22 (18's own headers don't include `stddef.h` here, and the archive would lack it):

```sh
set -euo pipefail
z=$(dirname "$(realpath "$(command -v zig)")")
d=$(mktemp -d)
trap 'rm -rf "$d"' EXIT
python3 tools/build_windows.py --headers "$z/lib" "$d/windows/include"
cp "$z/lib/libc/mingw/COPYING" "$d/windows/"
for p in DISCLAIMER DISCLAIMER.PD; do
    gh api "repos/mingw-w64/mingw-w64/contents/$p?ref=31bd54ab7d5fe03c67ed2bb1a57e531b9c7f8cc4" -H 'Accept: application/vnd.github.raw+json' > "$d/windows/$p"
done
LC_ALL=C tar -C "$d" --format=gnu --sort=name --mode=u=rwX,go=rX --mtime=@0 --owner=0 --group=0 --numeric-owner -cf - windows | xz -6 -T1 > "$d/windows-headers.tar.xz"
sha256sum "$d/windows-headers.tar.xz"
cmp "$d/windows-headers.tar.xz" vendor/runtime/windows-headers.tar.xz
```

The pin is here and in `tools/build_windows.py`.
