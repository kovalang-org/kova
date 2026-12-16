# C header reads against the existing compiler

`c_headers` reads C headers with the Kova port (`kova_selfhost::read_headers`, `c_build::Reader`) and compares what it decides with the existing compiler. Each line counts expected, matched, skipped and unmatched rows and names the first unmatched one.

- `c_headers wire DIR KSF` selects the package `DIR` as a command does, reads its headers cold, then again from the port's cache, and compares each header row of `KSF` (a `front-0.ksf` of a build of `DIR`) with the port's: package name, shown name, dependency row and file name, then the table's bytes (`KCR`), which must be equal on the cold read (a miss) and the warm one (a hit). A row of a module of std is skipped: its table is std's own.
- `c_headers fail DIR OUTPUT` reads the headers of `DIR` and compares the C input's errors (`c-header`, `c-left-out`), rendered, with those blocks of `OUTPUT`, the existing compiler's output on `DIR`: each block of either side must be one of the other's.
- `c_headers cache KOVA SCRATCH` writes small packages under `SCRATCH` and edits them step by step; after each step `KOVA check` (with `KOVA_TRACE_C_HEADER=1` and a cache of its own) and the port (with a cache of its own) read the same packages with the same `CPATH` and `SOURCE_DATE_EPOCH`. Each read's `c.h table hit` or `miss (Aro)` line must be the same, in order, and so must the C errors. The scenarios: a warm read, a checkout moved, an optional header added then changed and other names asked for; search paths ahead of the system's, `__DATE__` without and with `SOURCE_DATE_EPOCH`, a header shadowing another and `CPATH` changed; `__has_include_next` from a checkout; the names' order and the same bytes under a new stamp; each cached table cut short, then of another version, in both caches; a system header that isn't there.
- `c_headers receipt KOVA SCRATCH` followed by any number of `wire` and `fail` comparisons runs `cache`, then each, and fails if any row is unmatched. `receipt.toml` runs it in `python3 tools/test.py fast`.

From the repository root, with `PREFIX` the install that builds `compiler/` and records the builds:

```sh
work=$(mktemp -d)
stash=$PWD/vendor/kstash/linux-x86_64  # the host's kstash archive
python3 -B compiler/tests/c_headers/generate.py "$work"
python3 -B tools/selfhost/seam_fixtures.py "$PREFIX/bin/kova" tests/cases/c-abi/c_narrow_args_program "$work/narrow"
python3 -B tools/selfhost/seam_fixtures.py "$PREFIX/bin/kova" "$work/dep_header" "$work/dep"
CC="cc -L$PREFIX/lib -L$stash" CPATH="$PREFIX/include:$stash" "$PREFIX/bin/kova" build --out-dir="$work/out" compiler/tests/c_headers
"$work/out/c_headers" receipt "$PREFIX/bin/kova" "$work" \
  wire tests/cases/c-abi/c_narrow_args_program "$work/narrow/one/front-0.ksf" \
  wire "$work/dep_header" "$work/dep/one/front-0.ksf" \
  fail tests/cases/c-abi/err_c_header tests/cases/c-abi/err_c_header/expected.txt
rm -r -- "$work"
```
