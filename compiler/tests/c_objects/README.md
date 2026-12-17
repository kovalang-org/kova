# C object cache and include lookups against the existing compiler

The receipt builds a package with real GCC and Clang, reads each build's `.deps` record and writes it back byte for byte. It runs the same C input under the Kova observer and compares the source, a present header, an absent `__has_include` candidate, and any directory listings. Both closures must hold before, and be stale after, the optional header appears. A depfile alone would miss that lookup. No compiler wrapper is involved.

A compiler not installed at its system path, or a host other than Linux, cannot provide this reference. If the reference compiler publishes no record, the port must likewise have no replayable closure; e.g. a host may not allow tracing. These rows are reported as skipped, not matched.

Separate from the comparisons, the driver checks cross-process lock exclusion and pin survival. A native probe checks launch parity (argv, environment, inherited descriptor, output, status and exec errno), surviving descendants, interruption, and write admission. The last check needs working syscall observation.

`python3 tools/test.py fast` runs the receipt. From the repository root, with `PREFIX` the install that builds `compiler/` and `CC` and `CPATH` set as in [the C header receipt](../c_headers/README.md):

```sh
work=$(mktemp -d)
python3 -B compiler/tests/c_objects/generate.py "$work/in" "$PREFIX/bin/kova"
"$PREFIX/bin/kova" build --out-dir="$work/out" compiler/tests/c_objects
"$work/out/c_objects" "$work/in"
rm -r -- "$work"
```
