# Building the Kova compiler

Only the compiler's executable is built. What is in and out of each side: `bench/build_compare/README.md`, "The compiler itself". Peak memory is the build's control group: every process and the page cache charged to it.

| Reading | Measure | v0.1.0 in Zig (single reading) | v0.3.0 in Kova (median [lowest highest] of 5) |
| --- | --- | --- | --- |
| Cold development build | Wall, s | 24.167 | 3.762 [3.759, 3.779] |
| Cold development build | CPU, s | 42.737 | 5.761 [5.713, 5.770] |
| Cold development build | Peak memory, MiB | 1,794.609 | 1,371.051 [1,357.527, 1,394.031] |
| Cold development build | Largest process, MiB | 1,282.684 | 1,088.781 [1,084.465, 1,100.879] |
| Cold release build | Wall, s | 482.423 | 5.236 [5.217, 5.239] |
| Cold release build | CPU, s | 486.147 | 12.144 [12.128, 12.188] |
| Cold release build | Peak memory, MiB | 9,320.465 | 1,968.422 [1,941.199, 1,977.395] |
| Cold release build | Largest process, MiB | 9,240.941 | 1,634.270 [1,628.734, 1,639.910] |
| Development rebuild after one edit | Wall, s | 23.927 | 0.905 [0.899, 0.910] |
| Development rebuild after one edit | CPU, s | 39.876 | 0.937 [0.933, 0.940] |
| Development rebuild after one edit | Peak memory, MiB | 1,684.586 | 574.316 [561.719, 578.871] |
| Development rebuild after one edit | Largest process, MiB | 1,281.098 | 473.789 [469.445, 476.660] |
| Ten edits in a row, a rebuild after each | Wall, s | 238.772 | 8.773 [8.726, 8.827] |
| Ten edits in a row, a rebuild after each | CPU, s | 398.093 | 9.099 [9.073, 9.114] |
| Ten edits in a row, a rebuild after each | Peak memory, MiB | 1,690.695 | 585.922 [576.789, 587.645] |
| Ten edits in a row, a rebuild after each | Largest process, MiB | 1,295.219 | 479.754 [475.840, 483.125] |
| Disk after the cold development build | executable, MiB | 352.633 | 52.711 [52.711, 52.711] |
| Disk after the cold development build | caches and build directories, MiB | 461.809 | 63.953 [63.953, 63.953] |
| Disk after the ten edits | executable, MiB | 352.629 | 52.711 [52.711, 52.711] |
| Disk after the ten edits | caches and build directories, MiB | 4,561.652 | 63.992 [63.992, 63.992] |
| Disk after the cold release build | executable, MiB | 138.758 | 40.500 [40.500, 40.500] |
| Disk after the cold release build | caches and build directories, MiB | 467.035 | 0.547 [0.547, 0.547] |

## v0.1.0, in Zig

Commit `4a37c1496`; single reading; started 2026-12-27T11:38:53+08:00, 13 minutes. zig: 0.17.1. AMD Ryzen 5 8600G w/ Radeon 760M Graphics, 12 logical CPUs, 30.4 GiB; Fedora Linux 43 (KDE Plasma Desktop Edition), Linux 7.2.13-100.fc43.x86_64; btrfs (compression zstd:1). Other processes used at most 2.9% of the machine's CPU time during a build. Most of a build swapped out, which peak memory leaves out: 0 MiB. Cold: `zig build compiler`, `zig build compiler -Doptimize=ReleaseFast`. Edited: `src/core/translate.zig`. Preparing the tool, by small programs built in both modes before the clock starts, took 107.8 s and left 96.3 MiB in the tool's cache. A cold build added to that cache, beside its own build directory, at most 1 files, 3.6 KiB.

| Source | Files | Lines | Lines of code | Test lines | Test lines of code |
| --- | --- | --- | --- | --- | --- |
| compiler (src/**/*.zig) | 329 | 192,119 | 153,302 | 16,354 | 15,596 |
| build script (build.zig) | 1 | 1,181 | 967 | 0 | 0 |
| vendored, compiled by this build (vendor/aro/**/*.zig) | 80 | 101,740 | 93,898 | 1,125 | 1,034 |

## v0.3.0, in Kova

Commit `2b89aba2d`; median [lowest, highest] of 5; started 2026-12-27T17:34:19+08:00, 3 minutes. kova: 2b89aba2d, release, cc: cc (GCC) 15.3.1 20260722 (Red Hat 15.3.1-1), ld.lld: LLD 21.1.8 (compatible with GNU linkers). AMD Ryzen 5 8600G w/ Radeon 760M Graphics, 12 logical CPUs, 30.4 GiB; Fedora Linux 43 (KDE Plasma Desktop Edition), Linux 7.2.13-100.fc43.x86_64; btrfs (compression zstd:1). Other processes used at most 1.1% of the machine's CPU time during a build. Most of a build swapped out, which peak memory leaves out: 0 MiB. Cold: `kova build cmd/kova`, `kova build --release cmd/kova`. Edited: `src/core/translate.kova`. Preparing the tool, by small programs built in both modes before the clock starts, took 0.0 s and left 0.0 MiB in the tool's cache. A cold build added to that cache, beside its own build directory, at most 17 files, 65,446.2 KiB.

| Source | Files | Lines | Lines of code | Test lines | Test lines of code |
| --- | --- | --- | --- | --- | --- |
| compiler (src/, cmd/kova: *.kova) | 1,343 | 497,654 | 451,216 | 83,367 | 77,963 |
| compiler (src/: *.c, *.h) | 84 | 6,852 | 5,415 | 209 | 184 |
