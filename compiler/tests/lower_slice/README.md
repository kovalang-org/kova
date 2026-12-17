# Lowering a recorded image

`lower_slice receipt STD_PREFIX STD_DIR DIR...` reads, from each capture directory, the checked image (`core-0.ksc`), the graph receipt rows (`graphs.tsv`) and the verified pre-optimisation frames (`graphs.rows`). It lowers each function body whose frame lane 0 records, in the recorded order, and compares the signature lanes, graph and verified index with those rows byte for byte. A function the compiler supplies a body for (scalar math, rotates, checked integer math, byte-order reads and writes, the runtime calls of `std::os` functions and channels, string growth, text searches, UTF-8 scans) is lowered from that recipe, with the entry lanes Plan gives it: the recipe's own, or one lane per scalar formal taken by value and an address for any other. A cleanup entry (the runner, its push, and each type's step) is lowered from the image's cleanup book with `core::CleanupLowering`. A display entry is lowered from the display recipe Plan discovered. `lower_slice walk STD_PREFIX STD_DIR DIR...` only lowers.

Lane 0's pre-opt rows and binary frames must join one-to-one before lowering or skipping. Each frame is counted once:

- **equal**: graph-only equality: the checked image comes from the reference compiler, but Plan computes the lowering inputs without recorded graph bindings or a recorded recipe book;
- **matched with recorded inputs** and **fallback-admitted matches**: retained in the totals for comparison with older receipts; both are zero because this driver never reads recorded Plan rows;
- **skipped**: the driver prints the body key (or generated name), frame ordinal and the specific unsupported form;
- **differing**, **unmatched**, or **failed**: the receipt fails.

Plan admits the image before the driver reads any graph rows. The driver fills missing dispatch signatures from `STD_PREFIX` using the files named under `STD_DIR`, and decodes C prototype tables from the checked image for the recorded target. Plan supplies entry ABI and ordinals, including the cleanup runner, push and steps. If Plan refuses an unsupported image, the driver prints the reason and skips each of its joined frames, with no recorded entry or cleanup fallback. The entry ABI and verifier-input tables are outside this comparison: the encoder omits both on the produced and the recorded side. Call entry bindings are compared; operation-local call prototypes are encoded from the lowerer's shapes. `KOVA_SLICE_FRAME=PATH` writes just the differing graph and index bytes, not a replayable frame.

The driver lowers against logical prototypes, rewrites the entry and its calls as needed, then verifies the rewritten graph against physical prototypes and builds a fresh index. Zig records pre-opt after that rewrite. Recorded transport rows do not decide which graphs are rewritten or compared.

An image with replayed body summaries (`warm-0.ksw`) is not admitted: materializing those summaries is not part of this driver. Generated display covers scalar and fixed text, plus acyclic records, enums, addresses, optionals, results, arrays, slices and lists. Child calls use the completed Plan's entry ordinals. Calls to written formatters use the checked formal, including the typed copy of a copy-view enum. Recursive walks, vector and mask runs, dynamic dispatch and other typed formatter copies are not lowered here.

`--require=NAME[,NAME...]` before a capture makes named witnesses mandatory. Each must compare equal exactly once in the Plan-admitted bucket. Use the function name for a written body or `SCOPE/NAME` for a generated display.

`controls.py LOWER_SLICE STD_PREFIX STD_DIR ARRAYS_DEV_ONE CLEANUP_DEV_ONE` checks that changing an omitted input preserves equality, a recorded transport row cannot hide a differing graph, and that a changed indirect call prototype or deleted witness fails.

## Lane notes

- [Drops](notes/drops.md)
- [Results](notes/results.md)
- [Pointers](notes/pointers.md)
- [Small](notes/small.md)
- [Display](notes/display.md)
- [Admission](notes/admission.md)

## Running the receipt

`input/scalars.kova` holds the scalar and call forms the lowering takes, `input/control.kova` its control flow (`else if` chains, conditional and unconditional loops with `break` and `continue`, ranges up and down, `match` on integers and enums by compares) and records (literals, field reads, copies and stores through fields, record formals), `input/homes.kova` nested calls with plain record parameters and results, `input/payloads.kova` tagged enum construction and projections through calls, `input/arrays.kova` inline and folded arrays, fills, checked indexing, and forward and reversed `for` loops, `input/strings.kova` literal and pooled text, byte reads and loops, length and bounded or whole descriptor views, `input/optionals.kova` tagged scalars, a null-pointer string niche, narrowing, lazy defaults and checked conversions, `input/display.kova` a generated display forwarding a wide record to its formatter, `input/recipes.kova` a call of each kind of supplied body and a float remainder, `input/cleanup.kova` values of each shape a cleanup step takes (records, enums with payloads and boxes, lists of plain items and of owners, a map, a handle map, an inline array, a written cleanup), `input/cleanup_extents.kova` an inline array of enums that changes a cleanup field's offset and a list's stride, `input/switches.kova` the `match`es the planning rule gives one switch (a mask of one or two arms, unsigned and signed, many keys, an enum's tags); the scoreboard packages and the 100k-line package give breadth. From the repository root, with `MAIN` a main commit with a stored install, `KOVA` that install's `bin/kova` and `PREFIX` its directory:

```sh
work=$(mktemp -d)
python3 -B tools/selfhost/seam_fixtures.py --main "$MAIN" compiler/tests/lower_slice/input/scalars.kova "$work/scalars"
python3 -B tools/selfhost/seam_fixtures.py --main "$MAIN" --release compiler/tests/lower_slice/input/scalars.kova "$work/release"
python3 -B tools/selfhost/seam_fixtures.py --main "$MAIN" compiler/tests/lower_slice/input/control.kova "$work/control"
python3 -B tools/selfhost/seam_fixtures.py --main "$MAIN" --release compiler/tests/lower_slice/input/control.kova "$work/control-release"
for name in homes payloads arrays display; do
  python3 -B tools/selfhost/seam_fixtures.py --main "$MAIN" "compiler/tests/lower_slice/input/$name.kova" "$work/$name"
  python3 -B tools/selfhost/seam_fixtures.py --main "$MAIN" --release "compiler/tests/lower_slice/input/$name.kova" "$work/$name-release"
done
python3 -B tools/selfhost/seam_fixtures.py --main "$MAIN" compiler/tests/lower_slice/input/strings.kova "$work/strings"
python3 -B tools/selfhost/seam_fixtures.py --main "$MAIN" --release compiler/tests/lower_slice/input/strings.kova "$work/strings-release"
python3 -B tools/selfhost/seam_fixtures.py --main "$MAIN" compiler/tests/lower_slice/input/optionals.kova "$work/optionals"
python3 -B tools/selfhost/seam_fixtures.py --main "$MAIN" --release compiler/tests/lower_slice/input/optionals.kova "$work/optionals-release"
python3 -B tools/selfhost/seam_fixtures.py --main "$MAIN" compiler/tests/lower_slice/input/switches.kova "$work/switches"
python3 -B tools/selfhost/seam_fixtures.py --main "$MAIN" --release compiler/tests/lower_slice/input/switches.kova "$work/switches-release"
python3 -B tools/selfhost/seam_fixtures.py --main "$MAIN" compiler/tests/lower_slice/input/recipes.kova "$work/recipes"
python3 -B tools/selfhost/seam_fixtures.py --main "$MAIN" --release compiler/tests/lower_slice/input/recipes.kova "$work/recipes-release"
python3 -B tools/selfhost/seam_fixtures.py --main "$MAIN" compiler/tests/lower_slice/input/cleanup.kova "$work/cleanup"
python3 -B tools/selfhost/seam_fixtures.py --main "$MAIN" --release compiler/tests/lower_slice/input/cleanup.kova "$work/cleanup-release"
python3 -B tools/selfhost/seam_fixtures.py --main "$MAIN" compiler/tests/lower_slice/input/cleanup_extents.kova "$work/cleanup-extents"
python3 -B tools/selfhost/seam_fixtures.py --main "$MAIN" --release compiler/tests/lower_slice/input/cleanup_extents.kova "$work/cleanup-extents-release"
python3 -B tools/selfhost/seam_fixtures.py --main "$MAIN" tools/selfhost/seam_smoke.kova "$work/smoke"
python3 -B tools/selfhost/seam_corpus.py --main "$MAIN" "$work/corpus" --only scale-100k $(python3 -B tools/selfhost/seam_corpus.py --list - | grep '^score-')
stash=$PWD/vendor/kstash/linux-x86_64  # the host's kstash archive
CC="cc -L$PREFIX/lib -L$stash" CPATH="$PREFIX/include:$stash" "$KOVA" build --release compiler/tests/lower_slice
compiler/tests/lower_slice/kova-out/release/lower_slice receipt "$PREFIX/bin/kova-runtime/std-prefix.image" lib/std "$work"/{scalars,release,control,control-release,homes,homes-release,payloads,payloads-release,arrays,arrays-release,strings,strings-release,optionals,optionals-release,display,display-release,switches,switches-release,recipes,recipes-release,cleanup,cleanup-release,cleanup-extents,cleanup-extents-release,smoke}/one "$work"/corpus/*/one
rm -r -- "$work"
```
