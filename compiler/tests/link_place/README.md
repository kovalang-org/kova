# Archive binding and placement receipt

The receipt replays each recorded written link (`link-I.ksl`, and `archive-I.ksl` from an install without runtime indexes) through the port's linker (`link`): it reduces the runtime's archives to the members the program's names pull, binds, keeps what the entry reaches, places every section and fills the segments. It compares, row for row:

- the neutral placement rows (`placement-I.tsv` beside the fixture, `tools/selfhost/fixtures.md` "Archive pulls and placement"): each binding's input counts and archive pulls, the reduction's included, then the final binding's layout, segments, class ranges, boundaries, thread-local template, imports, arrays, every section's place or `dead`, and every live fixup's bound value. A final link replayed from `link-I.ksl` beside an archive walk is compared with the walk's rows from its own binding on, numbered as its own;
- each written segment's bytes, past the file headers, with the recorded executable (`../plain/product-I`);
- an archive walk's reduced runtime objects, byte for byte, with the ones the recorded final link took (`link-I.ksl`'s second run).

An archive fixture also runs two broken copies through both linkers, the port's and the recording compiler's `--internal-replay-link`, and compares how each ends: without its archives (an undefined name: both decline the link) and with every index entry naming a member past its archive's end (both refuse the object). A Mach-O link is skipped, counted by its rows: its placement is checked by its written executable's bytes, [the written files receipt](../link_write/README.md).

`receipt` prints one line per fixture and per control, then the counts of expected, matched, skipped and unmatched rows and controls, and fails if any is unmatched. From the repository root, with a host install and its C reader archive:

```sh
work=$(mktemp -d)
python3 -B tools/selfhost/seam_fixtures.py zig-out/bin/kova tools/selfhost/seam_smoke.kova "$work/plain"
python3 -B tools/selfhost/seam_fixtures.py --archive zig-out/bin/kova tools/selfhost/seam_smoke.kova "$work/archive"
stash=$PWD/vendor/kstash/linux-x86_64  # the host's kstash archive
CC="cc -L$PWD/zig-out/lib -L$stash" CPATH="$PWD/zig-out/include:$stash" zig-out/bin/kova build --release compiler/tests/link_place
mkdir "$work/controls"
compiler/tests/link_place/kova-out/release/link_place receipt zig-out/bin/kova "$work/controls" "$work"/*/one/*.ksl
rm -r -- "$work"
```

`seam_corpus.py` captures every row that reaches the written link (all but the C and `wide-header` rows); the receipt takes all their fixtures at once.
