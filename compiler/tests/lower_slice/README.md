# Lowering a recorded image

`lower_slice receipt DIR...` reads, from each capture directory, the checked image (`core-0.ksc`), Plan's entry and graph rows (`graphs.tsv`) and the verified pre-optimisation frames (`graphs.rows`). It lowers each function body whose frame lane 0 records, in the recorded order, and compares the verified graph with that frame byte for byte. `lower_slice walk DIR...` only lowers.

Each recorded frame is counted once: equal, different, failed (lowering faulted on recorded input), unmatched (no frame to compare), or skipped with its reason:

- generated entries, which have no checked body;
- variants of a body (only the base variant is lowered here);
- bodies of the installed std prefix, which the image has no row for;
- runtime-bound std functions, which Plan gives an intrinsic, os or checked-math recipe body instead of their declaration;
- results that are not one scalar lane, which the caller passes a home for;
- entries whose recorded input lanes differ from the derived ones: lane transport passes a small home in lanes;
- bodies with a form lowering does not take yet, named by its `core::Form`.

The receipt fails unless no frame differs, failed or is unmatched; `receipt.toml` has `fast` run it on `input/scalars.kova`, `input/control.kova`, `input/switches.kova` and `tools/selfhost/seam_smoke.kova`, development and release. Set `KOVA_SLICE_VERBOSE=1` to name each body skipped for a form, and `KOVA_SLICE_FRAME=PATH` to write a differing frame for inspection.

Some compared bytes are not the port's own results. The driver does not run `core::Plan` yet, which can't plan the scoreboard and 100k images until it takes the std prefix's startup inputs; it gives each body the ordinary private entry's lanes (one per scalar formal, an address for any other, then the caller's site), the cleanup bindings of the package's held records with no fields from the recorded `binding` rows, the planning options of the recorded core options, and each direct call its callee's entry ordinal from the recorded `entry` rows, its result lane from the callee's signature, and the square root intrinsic mark from the callee's row. A wrong derivation still shows as a difference, since the signature, call ordinals and operations are in the compared frame. The ABI prototypes come from the recording.

`input/scalars.kova` holds the scalar and call forms the lowering takes, `input/control.kova` its control flow (`else if` chains, conditional and unconditional loops with `break` and `continue`, ranges up and down, `match` on integers and enums by compares) and records (literals, field reads, copies and stores through fields, record formals), `input/switches.kova` the `match`es the planning rule gives one switch (a mask of one or two arms, unsigned and signed, many keys, an enum's tags); the scoreboard packages and the 100k-line package give breadth. From the repository root, with `MAIN` a main commit with a stored install, `KOVA` that install's `bin/kova` and `PREFIX` its directory:

```sh
work=$(mktemp -d)
python3 -B tools/selfhost/seam_fixtures.py --main "$MAIN" compiler/tests/lower_slice/input/scalars.kova "$work/scalars"
python3 -B tools/selfhost/seam_fixtures.py --main "$MAIN" --release compiler/tests/lower_slice/input/scalars.kova "$work/release"
python3 -B tools/selfhost/seam_fixtures.py --main "$MAIN" compiler/tests/lower_slice/input/control.kova "$work/control"
python3 -B tools/selfhost/seam_fixtures.py --main "$MAIN" --release compiler/tests/lower_slice/input/control.kova "$work/control-release"
python3 -B tools/selfhost/seam_fixtures.py --main "$MAIN" compiler/tests/lower_slice/input/switches.kova "$work/switches"
python3 -B tools/selfhost/seam_fixtures.py --main "$MAIN" --release compiler/tests/lower_slice/input/switches.kova "$work/switches-release"
python3 -B tools/selfhost/seam_fixtures.py --main "$MAIN" tools/selfhost/seam_smoke.kova "$work/smoke"
python3 -B tools/selfhost/seam_corpus.py --main "$MAIN" "$work/corpus" --only scale-100k $(python3 -B tools/selfhost/seam_corpus.py --list - | grep '^score-')
stash=$PWD/vendor/kstash/linux-x86_64  # the host's kstash archive
CC="cc -L$PREFIX/lib -L$stash" CPATH="$PREFIX/include:$stash" "$KOVA" build --release compiler/tests/lower_slice
compiler/tests/lower_slice/kova-out/release/lower_slice receipt "$work"/{scalars,release,control,control-release,switches,switches-release,smoke}/one "$work"/corpus/*/one
rm -r -- "$work"
```
