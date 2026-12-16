# Installed std assets

`std_assets receipt BIN STD_DIR C_TABLES [pack:]CAPTURE...` reads a Zig install's std assets with the Kova readers (`kova_selfhost::std_assets`, `host` paths) and compares what they decide with that install and with seam captures made by it. `BIN` is the install's `bin`, `STD_DIR` the `lib/std` it was built from (its `c.h` files give the C header slots), `C_TABLES` the `std-c-tables.bin` its build generated (`-` for none), and each `CAPTURE` a capture's `one` directory, prefixed `pack:` when captured with `--pack`. Each line counts expected, matched, skipped and unmatched rows and names the first unmatched one.

- **install paths:** every runtime, archive, index and std C object the `host` paths name for an x86-64 Linux host exists.
- **prefix image:** `std-prefix.image` opens, its sections cover the file, it matches the header fingerprints it carries; a missing file, another stamp, a truncated or extended file, another section count, a section reaching into the directory, a gap at the end, and a changed header of each C module each fall back.
- **pack records:** every record of `std-written.pack` and `std-hosted.pack` is found again from its name by the writer's hash and probing, and its fragment reads (image wire, in place) and defines that name.
- **function lookups:** a `kova` function is linked only when both forms hold it.
- **pack fallback:** a build opens the written pack alone; another stamp on either pack, no packs, a truncated pack and a table past the file each leave nothing to link.
- **pack forms opened** (`KSF` and `KSC`, last section): the forms the Kova route opens for the capture, byte for byte. Skipped for a capture made before the files carried them.
- **functions linked** (`KSC` function rows): a row's recorded pack flags equal the written pack's record of its identity, and a row with none has no record, or is skipped when the packs hold one the build didn't link (a plain capture's build had them off; with `pack:`, an operator or generic).
- **packed run:** the image's requests (`packed` events in `graphs.tsv`, in order) through `PackLink`, compared fragment by fragment with the end of `fragments-0.kfr`.
- **std C tables:** each C table a capture's `KSC` holds for a header of std equals the generated table of that header's text for the capture's target.

The Zig stamps hash the Zig compiler's identity, which the port does not compute (its own assets are stamped through `store::KeyBuilder`): the receipt accepts the stamps the files carry, and a changed stamp stands for another compiler's file.

From the repository root, with `MAIN` a main commit with a stored install, `PREFIX` that install's directory, `C_TABLES` the `std-c-tables.bin` a build of `MAIN` left in its `.zig-cache/o/` (the generator's output for the same `c.h` texts is the same file), and `KOVA` a compiler for `compiler/`:

```sh
work=$(mktemp -d)
python3 -B tools/selfhost/seam_fixtures.py --main "$MAIN" tests/cases/programs/hello "$work/hello"
python3 -B tools/selfhost/seam_fixtures.py --main "$MAIN" tests/cases/programs/wordfreq "$work/wordfreq"
python3 -B tools/selfhost/seam_fixtures.py --main "$MAIN" bench/math_fns/kova "$work/math_fns"
python3 -B tools/selfhost/seam_fixtures.py --main "$MAIN" --pack tests/cases/programs/hello "$work/pack-hello"
git archive "$MAIN" lib/std | tar -x -C "$work"
stash=$PWD/vendor/kstash/linux-x86_64  # the host's kstash archive
CC="cc -L$PREFIX/lib -L$stash" CPATH="$PREFIX/include:$stash" "$KOVA" build --release compiler/tests/std_assets
compiler/tests/std_assets/kova-out/release/std_assets receipt "$PREFIX/bin" "$work/lib/std" "$C_TABLES" \
  "$work"/hello/one "$work"/wordfreq/one "$work"/math_fns/one pack:"$work"/pack-hello/one
rm -r -- "$work"
```

A `--pack` capture needs an install whose fixtures record the forms opened; with an older one the harness refuses it. `python3 tools/test.py fast` runs the receipt (`tools/selfhost/receipts.py`) on the install it builds `compiler/` with, over `hello` with the packs off and on and `wordfreq` with them on, without the C tables.
