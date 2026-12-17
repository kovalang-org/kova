# Lowering a recorded image

`lower_slice receipt STD_PREFIX STD_DIR DIR...` reads, from each capture directory, the checked image (`core-0.ksc`), the graph receipt rows (`graphs.tsv`) and the verified pre-optimisation frames (`graphs.rows`). It lowers each function body whose frame lane 0 records, in the recorded order, and compares the signature lanes, graph and verified index with those rows byte for byte. A function the compiler supplies a body for (scalar math, rotates, checked integer math, byte-order reads and writes, the runtime calls of `std::os` functions and channels, string growth, text searches, UTF-8 scans) is lowered from that recipe, with the entry lanes Plan gives it: the recipe's own, or one lane per scalar formal taken by value and an address for any other. A cleanup entry (the runner, its push, and each type's step) is lowered from the image's cleanup book with `core::CleanupLowering`. A display entry is lowered from the display recipe Plan discovered. `lower_slice walk STD_PREFIX STD_DIR DIR...` only lowers.

Lane 0's pre-opt rows and binary frames must join one-to-one before lowering or skipping. Each frame is counted once:

- **equal**: graph-only equality using Plan admission and no recorded binding or recipe book;
- **matched with recorded inputs** and **fallback-admitted matches**: retained in the totals for comparison with older receipts; both are zero because this driver never reads recorded Plan rows;
- **skipped**: the driver prints the body key (or generated name), frame ordinal and the specific unsupported form;
- **differing**, **unmatched**, or **failed**: the receipt fails.

Plan admits the image before the driver reads any graph rows. The driver fills missing dispatch signatures from `STD_PREFIX` using the files named under `STD_DIR`, and decodes C prototype tables from the checked image for the recorded target. Plan supplies entry ABI and ordinals, including the cleanup runner, push and steps. If Plan refuses an unsupported image, the driver prints the reason and skips each of its joined frames, with no recorded entry or cleanup fallback. The entry ABI and verifier-input tables are outside this comparison: the encoder omits both on the produced and the recorded side. Call entry bindings are compared; operation-local call prototypes are encoded from the lowerer's shapes. `KOVA_SLICE_FRAME=PATH` writes just the differing graph and index bytes, not a replayable frame.

The driver lowers against logical prototypes, rewrites the entry and its calls as needed, then verifies the rewritten graph against physical prototypes and builds a fresh index. Zig records pre-opt after that rewrite. Recorded transport rows do not decide which graphs are rewritten or compared.

An image with replayed body summaries (`warm-0.ksw`) is not admitted: materializing those summaries is not part of this driver. Generated display covers scalar and fixed text, plus acyclic records, enums, addresses, optionals, results, arrays, slices and lists. Child calls use the completed Plan's entry ordinals. Calls to written formatters use the checked formal, including the typed copy of a copy-view enum. Recursive walks, vector and mask runs, dynamic dispatch and other typed formatter copies are not lowered here.

`--require=NAME[,NAME...]` before a capture makes named witnesses mandatory. Each must compare equal exactly once in the Plan-admitted bucket. Use the function name for a written body or `SCOPE/NAME` for a generated display.

`controls.py LOWER_SLICE STD_PREFIX STD_DIR ARRAYS_DEV_ONE CLEANUP_DEV_ONE` checks that changing an omitted input preserves equality, a recorded transport row cannot hide a differing graph, and that a changed indirect call prototype or deleted witness fails.

`input/prefix_admission.kova` requires the `admitted_byte` graph in an image whose virtual `std::Reader` needs an installed dispatch signature. The narrow C argument program requires `back_result` in development and release, in images that need header imports, exports and callbacks. Run `controls.py LOWER_SLICE STD_PREFIX STD_DIR --delete-witness SOURCE NAME CAPTURE...` for each witness: it first requires equality with only the pre-opt graph rows and frames, then removes the witness row and frame together and requires a failure. For a generated display, pass `-` for `SOURCE` and `SCOPE/NAME` for `NAME`.

`input/optionals.kova` requires five Plan-admitted graph matches in each mode: tagged scalar defaults, narrowing, optional inequality, string presence, and checked conversion. `controls.py LOWER_SLICE STD_PREFIX STD_DIR --delete-witness input/optionals.kova conversion OPTIONALS_DEV_ONE OPTIONALS_RELEASE_ONE` deletes the named row and its frame together; both receipts must still refuse the missing witness.

`input/string_compare.kova` requires graph matches in development and release for dynamic string equality, inequality and order, empty and short literal comparison, and `match` dispatch. The match covers an empty pattern, multiple keys in one arm, the same byte length across arms, overlapping inline loads, a long tail compared by the runtime, and a wildcard. Development also requires comparing a borrowed `String` installed by a slice loop; that witness's release signature passes a home in lanes. `controls.py LOWER_SLICE STD_PREFIX STD_DIR --delete-witness input/string_compare.kova NAME CAPTURE...` removes the witness's TSV row and binary frame together; the receipt must still refuse.

`input/pointers.kova` requires pointer results and locals, scaled address arithmetic, raw word and C `bool` reads, a nested field read through `ptr::read`, and the real `List<u16>` bodies `allocation`, `tail_room` and `grown_room` in both modes. `allocation` uses `ptr::sub`, scaling a wrapping negative index. The cleanup captures also require `Table.entry` (an indexed raw read) and `Table.control` (an indexed raw read projected to one field without a snapshot). For each required name run `controls.py LOWER_SLICE STD_PREFIX STD_DIR --delete-witness SOURCE NAME DEV_ONE RELEASE_ONE`, with `SOURCE` set to `input/pointers.kova`, `lib/std/list.kova` or `lib/std/map.kova` as appropriate.

`input/slice_count.kova` requires the instantiated `Slice<u16>.len` body in development and release. `input/transport.kova` requires rewriting a two-lane result (`make`), a two-lane input (`total`), and calls to both without changing the caller's own ABI (`relay`). `input/transport_display.kova` requires rewriting a generated display's call to a written formatter. Run the paired deletion control on each witness:

```sh
controls.py LOWER_SLICE STD_PREFIX STD_DIR --delete-witness lib/std/slice.kova len COUNT_DEV_ONE COUNT_RELEASE_ONE
for name in make total relay; do
  controls.py LOWER_SLICE STD_PREFIX STD_DIR --delete-witness compiler/tests/lower_slice/input/transport.kova "$name" TRANSPORT_RELEASE_ONE
done
controls.py LOWER_SLICE STD_PREFIX STD_DIR --delete-witness - 'core display/text.value.20:NA0:11:WindowError0:' TRANSPORT_DISPLAY_RELEASE_ONE
```

`input/display_leaves.kova` requires a named enum, raw pointer, booleans, signed and unsigned integers, both float widths and strings, plus the surrounding record and optional recipes. It also checks the enum display that copies its tag into a written formatter's formal; release transports that formal in a lane.

`input/display_parts.kova` requires the generated graphs for a padded and an empty record, a payload enum, a nullable addressed record with an indirect field, optional tags and niches, empty and nonempty inline arrays, a slice and a list. `input/display_result.kova` requires both child recipes and the result's tag dispatch through development's `debug_print`. Paired deletion uses the `core display/…` witness names from `receipt.toml`.

`input/ordinary_drops.kova` requires five Plan-admitted graph matches in each mode: replacing a String binding, dropping a record in field order, freeing plain list backing, running cleanup for an owning list inside a record, and skipping the runner for an unallocated owning list in release. `controls.py LOWER_SLICE STD_PREFIX STD_DIR --delete-witness input/ordinary_drops.kova drop_list DROPS_DEV_ONE DROPS_RELEASE_ONE` removes both the row and its binary frame; both captures must refuse the missing witness.

`input/drop_exits.kova` requires `scope_exit` in both modes: a nested return drops the inner binding before the outer bindings in reverse declaration order. Fallthrough drops the inner binding at the block end.

`input/partial_drops.kova` requires six Plan-admitted graph matches in each mode: taking a box without following its dead pointer at cleanup, replacing a record after taking a nested part, refilling a box on just the dead path, dispatching to the active enum arm, taking from a pending temporary, and dropping an optionally evaluated temporary through its saved address after a short circuit. For each name in the receipt, `controls.py LOWER_SLICE STD_PREFIX STD_DIR --delete-witness compiler/tests/lower_slice/input/partial_drops.kova NAME PARTS_DEV_ONE PARTS_RELEASE_ONE` removes the TSV row and its binary frame together. Both captures must refuse the missing witness.

`input/slices.kova` requires graph matches for `List<u16>` slices with dynamic inclusive bounds, an omitted start and an omitted end, each followed by a checked item read. `python3 compiler/tests/lower_slice/slice_runtime.py CAPTURE/plain/product-0 ...` exercises the Zig-built fixtures: the three item values, a reversed range, an inclusive end at the length, and the out-of-range panic winning when both checks would fail.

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
