# Planning a recorded image

`plan_slice receipt DIR...` reads, from each capture directory, the checked image (`core-0.ksc`) and the core graph receipt (`graphs.tsv` with its `graphs.rows`). It plans the image with `core::Plan` and compares every plan row of lane 0 with the recorded one, in order: the lane header, roots, entries, call edges, discovery, display and cleanup recipes and private bindings, or the first gap of a refused plan. A row's text is compared as written up to its digest; the digest is compared through the value in its `graphs.rows` frame, which the port writes in the same neutral form.

Each recorded plan row is counted once: equal, different, unmatched (one side has a row the other doesn't), or skipped. A capture is skipped whole, with the reason `core::PlanForm` gives, when its image needs a form the port doesn't plan yet: every row of a plan depends on the order discovery requests entries in, so no row of such an image can be checked alone. The receipt fails unless no row differs or is unmatched. Set `KOVA_SLICE_VERBOSE=1` to name the function where planning stopped.

The port plans program images whose `main` takes the command line (`[]String`), the outside world (`std::Io`), both or neither, and returns nothing, a `u8` or an error union, with values that are scalars, strings, slices, and records and arrays held by value or viewed in place, and bodies of locals, assignments to locals, `if`, conditional loops, `return`, `panic`, scalar operators and conversions, filled arrays of scalars and their items, and direct calls. It plans the cleanup each body's facts ask for: a recipe per owning type (strings, records, enums, optionals, results, boxes, lists, maps, arrays and written cleanups) and its named steps, and the display entries startup shows a returned error with: its written `format`, or the error as a literal, part by part, each part's own entry (numbers, strings, bools, records, enums, optionals, results, lists and arrays, raw pointers, opaque types by name, interface values through their witness). A display that reaches itself, as a recursive type's does, or a vector's is not planned here. Every other form stops it with `PlanFault.Unported`, before any row is compared, as does a warm build (a capture with `warm-0.ksw`), whose plan reads the bodies' replayed summaries, which the port doesn't read. The lane header's text and its optimiser settings come from the recorded options as they are, so that row checks the reading of the options, not a planning decision.

A capture without `core-0.ksc` (a refused check) has no plan rows, and counts none. Startup's own gap, a `main` formal it has no value for, is planned but not receipted: the check refuses such a `main` first.

`receipt.toml` has `fast` run it on `input/calls.kova`, `input/startup_io.kova` and `tools/selfhost/seam_smoke.kova`, development and release, on `input/startup.kova`, development only (a release build refuses its unread `args`, and no form this port plans reads a slice), on `input/cleanup.kova` (strings cleaned up where bindings and temporaries end, and a returned error), `input/recipes.kova` (an error owning values of each shape cleanup plans) and `input/display.kova` (an error without a written `format`, displayed part by part), development only (their unread locals and the release build's transported homes are not planned here), and on `input/too_large.kova`, whose plan stops at a value past the target's displacements (`seam_fixtures.py --plan-refused`). From the repository root, with `MAIN` a main commit with a stored install, `KOVA` that install's `bin/kova` and `PREFIX` its directory:

```sh
work=$(mktemp -d)
python3 -B tools/selfhost/seam_fixtures.py --main "$MAIN" compiler/tests/plan_slice/input/calls.kova "$work/calls"
python3 -B tools/selfhost/seam_fixtures.py --main "$MAIN" compiler/tests/plan_slice/input/startup.kova "$work/startup"
python3 -B tools/selfhost/seam_fixtures.py --main "$MAIN" compiler/tests/plan_slice/input/cleanup.kova "$work/cleanup"
python3 -B tools/selfhost/seam_fixtures.py --main "$MAIN" compiler/tests/plan_slice/input/recipes.kova "$work/recipes"
python3 -B tools/selfhost/seam_fixtures.py --main "$MAIN" compiler/tests/plan_slice/input/display.kova "$work/display"
python3 -B tools/selfhost/seam_fixtures.py --main "$MAIN" --plan-refused compiler/tests/plan_slice/input/too_large.kova "$work/gap"
python3 -B tools/selfhost/seam_corpus.py --main "$MAIN" "$work/corpus"
stash=$PWD/vendor/kstash/linux-x86_64  # the host's kstash archive
CC="cc -L$PREFIX/lib -L$stash" CPATH="$PREFIX/include:$stash" "$KOVA" build --release compiler/tests/plan_slice
compiler/tests/plan_slice/kova-out/release/plan_slice receipt "$work"/{calls,startup,cleanup,recipes,display,gap}/one "$work"/corpus/*/one
rm -r -- "$work"
```
