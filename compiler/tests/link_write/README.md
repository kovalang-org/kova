# Written link files receipt

The receipt writes the files of recorded links with the port's linker (`link`) and compares each with the file the build wrote, byte for byte:

- each recorded written link (`link-I.ksl`, and `archive-I.ksl` from an install without runtime indexes, whose archives it first reduces to the runtime objects the program's names keep): the executable, a static ELF one for Linux and a Mach-O one for macOS, signature and UUID included, with the build's (`../plain/product-I`);
- for a link that took the installed runtime index: the runtime objects the index at `--bin` selects for the program's names, encoded as the recorded link holds them, with its second run. The recording names neither the runtime's mode nor its backend, so each installed index of the target is tried, and the line names the one that matched. Each index's compiler digest is its own;
- every runtime index the install at `--bin` carries (x86-64 and arm64 Linux, macOS), written again from the bundle beside it, with the installed file;
- each recorded system link's relocatable object (`system-I.ksx`), ELF for Linux and Mach-O for macOS, with the build's (`system-I.o`).

`receipt` prints one line per file, then the counts of expected, matched, skipped and unmatched objects, runtime indexes, indexed runtimes and executables, and fails if any is unmatched. From the repository root, with a host install and its C reader archive:

```sh
work=$(mktemp -d)
python3 -B tools/selfhost/seam_fixtures.py zig-out/bin/kova tools/selfhost/seam_smoke.kova "$work/plain"
python3 -B tools/selfhost/seam_fixtures.py --archive zig-out/bin/kova tools/selfhost/seam_smoke.kova "$work/archive"
python3 -B tools/selfhost/seam_fixtures.py zig-out/bin/kova tests/cases/c-abi/c_narrow_args_program "$work/c"
stash=$PWD/vendor/kstash/linux-x86_64  # the host's kstash archive
CC="cc -L$PWD/zig-out/lib -L$stash" CPATH="$PWD/zig-out/include:$stash" zig-out/bin/kova build --release compiler/tests/link_write
compiler/tests/link_write/kova-out/release/link_write receipt --bin zig-out/bin "$work"/*/one/*.ksl "$work"/*/one/system-*.ksx
rm -r -- "$work"
```

`seam_corpus.py` captures every row that reaches the written link or the system link; `--host macos` captures Mach-O links and objects (the `c-*` rows). The fast receipt records on this host only, so it compares ELF objects; a Mach-O object is compared from a macOS capture. The receipt reads a capture from any host on Linux, and a Linux install carries every target's runtime archives and indexes. The runtime objects are compared with the install at `--bin`, though, and an arm64 Linux install builds its own arm64 Linux runtime with outlined atomics where an x86-64 install inlines them: for an arm64 Linux capture, give `--bin` that install's `kova-runtime/aarch64-linux-musl` (a macOS capture matches an x86-64 Linux install's macOS runtime).
