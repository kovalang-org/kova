# Checked image round trip

`checked_image receipt CORE_KSC...` reads each recorded checked image (`core-N.ksc`) into the Kova checked store (`seam::read_checked_image`), writes it back (`CheckedImage.write`), and compares, byte for byte with the recording, every section row and every object, each with its check. It counts expected, matched, skipped and unmatched rows and objects per file and in total, names the first difference, and says whether the whole file came back equal. The skipped rows are the core options, the C table sections (blobs and their paths) and the std pack forms the build opened: they are not checked rows, and the store keeps them as recorded bytes. A file the reader refuses counts as unmatched. `checked_image read CORE_KSC...` only reads, to measure the store.

Captures come from main's stored install; the recorder's format does not depend on this port. From the repository root, with `MAIN` a main commit with a stored install, `KOVA` that install's `bin/kova`, and `PREFIX` its directory:

```sh
work=$(mktemp -d)
python3 -B tools/selfhost/seam_fixtures.py --main "$MAIN" tools/selfhost/seam_smoke.kova "$work/smoke"
python3 -B tools/selfhost/seam_fixtures.py --main "$MAIN" bench/frontend/kova "$work/frontend"
python3 -c "import pathlib, sys; sys.path.insert(0, 'bench/build_scale'); import gen; gen.write_package(pathlib.Path('$work/in/scale100k'), 100_000, 964)"
python3 -B tools/selfhost/seam_fixtures.py --main "$MAIN" "$work/in/scale100k" "$work/scale100k"
stash=$PWD/vendor/kstash/linux-x86_64  # the host's kstash archive
CC="cc -L$PREFIX/lib -L$stash" CPATH="$PREFIX/include:$stash" "$KOVA" build --release compiler/tests/checked_image
compiler/tests/checked_image/kova-out/release/checked_image receipt "$work"/*/one/core-0.ksc
rm -r -- "$work"
```

A single-file program is captured by its `.kova` file, a package by its directory.

Both commands exit non-zero when a file is refused, and `receipt` also when one comes back different. [tools/selfhost/receipts.py](../../../tools/selfhost/receipts.py) runs the receipt in `fast` on `tools/selfhost/seam_smoke.kova`, development and release, recorded by the compiler of the same Zig sources.
