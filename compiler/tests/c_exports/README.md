# Public C headers against the existing compiler

The receipt builds five libraries with the existing compiler, keeping each build's checked image (`core-0.ksc`) and published header. The Kova writer reads that image and compares its header byte for byte. The libraries cover integer macros (including signed minima and unsigned hex), documented declarations, opaque handles and optional results, nested records, callback declarators, mutable and immutable slices, void returns, omission of `Io`, and the static link line. An unmatched row names its first differing byte and leaves the port's output beside the original as `NAME.h.port`.

`python3 tools/test.py fast` runs the receipt. From the repository root, with `PREFIX` the install that builds `compiler/` and `CC` and `CPATH` set as in [the C header receipt](../c_headers/README.md):

```sh
work=$(mktemp -d)
python3 -B compiler/tests/c_exports/generate.py "$work/in" "$PWD" "$PREFIX/bin/kova"
"$PREFIX/bin/kova" build --out-dir="$work/out" compiler/tests/c_exports
"$work/out/c_exports" "$work/in"/{export_const,export_handles,export_slices,c_library_io,c_ring}
rm -r -- "$work"
```
