# Type store, name tables and C uses

`symbols IMAGE STD_DIR DIR...` checks `checker::{TypeStore, Names}` and the type lookup through declaration intake's `Modules` and `FileScope` against recorded package checks. `IMAGE` is the install's `kova-runtime/std-prefix.image`, opened through `std_assets::PrefixImage` under the stamp it carries, and `STD_DIR` the `lib/std` it was written from (its files number the image's and place its header fingerprints); each `DIR` is one capture's `one` directory (`front-0.ksf`, `front-0.ksd`, and `core-0.ksc` for an accepted check). Per directory it prints one line per receipt: expected, matched (and how many of those were carried, below), unmatched, skipped by reason, and the first difference. It exits nonzero if any row is unmatched.

- **Prefix rows round trip.** Each type row of the installed prefix decodes and encodes back to the same bytes. Every capture shares the prefix, so this line is printed once, for `IMAGE`, not per directory.
- **Type rows, no job.** Declaration collection runs over the recorded sources with no job open, as the existing compiler runs it (`checker::Declared.collect_types`): each declared type's row, its type parameters' rows, the constants' written types, the aliases' targets and the fields, then `fill_pending`. The rows later steps made (signatures, bodies) are then replayed in recorded order: instances, array, pointer and function declarations, and the bare function type by the store's own interning (`instance`, `array_decl`, `pointer_decl`, `function_decl`, `function`), each instance given its fields when made. Each row is then encoded in the fixture's row format and compared byte for byte. The replay stops at the first row whose index differs from the recording.
- **Aborted job publishes nothing.** After declaration collection, a job makes every remaining row plus one array type that no input has, and is then aborted. The control passes if the published rows are unchanged, no key of the aborted rows is found, and the store's length is unchanged.
- **Type rows and keys, published job.** The same replay in a job that publishes. The rows are compared again, and each made row's interning key has to find that row, so the first intern wins.
- **Written type names through file scopes.** Declaration collection claims each declared type's name for its first declaration. Each signature parameter and result whose written type is a plain path is then resolved through its file's imports (`Declared.lookup`), a type alias to the target collection resolved, and compared with the recorded type.
- **C uses.** Each header's `c::` names come from `core-0.ksc` (`CHeader.names`, in first-use order). A job that uses every name, declaring, and adds a list entry is aborted, and no header may change. A job then uses the names in recorded order, and a job inside it uses them again in reverse, declaring. Both are published. The names must stay in recorded order, each upgraded in place.

Not all compared bytes are this port's results. Some come from the recording because the steps that write them are not ported yet:

- *Carried rows* (counted by reason: a function's type parameters, C records, export function types, a declared type collection does not make) are appended as recorded.
- *Recorded columns* (`seam::recorded_columns`): the port's rows take from the recorded row at the same index what other steps write: what a type implements, its conditions and its type parameters' constraints, an interface's, alias's, C struct's and marks' objects, the cleanup and analysis flags, each field's C columns and its default value's object, and the caches other analyses keep (`held`, `thread`). The rest is compared: name, place, visibility, identity, fields' names, places, types and flags, variants, and readiness (`pending`, `settled`).
- Each row made after collection takes its *context* from the recorded row: its spot or blame, and `made_by`. Where the source first writes a type (`seen`, written) is the recording's: the written-type resolver marks it, which the port doesn't yet.
- The C names, and the order they are first used in, are recorded inputs. This receipt checks the journal's order and upgrade rules, not which names checking uses.

Skips in the names receipt: built-in types, compound written types (arguments, `?`, `[]`, `!`), names the signature itself scopes (type parameters, `Self`), erred types, compiler-written parameters, and signatures from sources outside the package.

`receipt.toml` runs it in `python3 tools/test.py fast` on the four inputs below. [`fixtures/fn_own.kova`](fixtures/fn_own.kova) covers function-typed fields that take `own` of an instance. The store gives a pending instance its fields before deciding whether `own` means anything, and retries a fill when a type holds itself. By hand, captures come from the shared store of a main commit's install (`tools/selfhost/fixtures.md`). Build the driver with that install. From the repository root, with `main` that commit and `install` its stored install directory:

```sh
work=$(mktemp -d)
for input in compiler/tests/symbols/fixtures/fn_own.kova \
    tests/cases/generics/generics tests/cases/modules/package bench/json/kova; do
    python3 -B tools/selfhost/seam_fixtures.py --main $main $input "$work/$(echo $input | tr / _)"
done
stash=$PWD/vendor/kstash/linux-x86_64
CC="cc -L$install/lib -L$stash" CPATH="$install/include:$stash" \
    "$install/bin/kova" build --release compiler/tests/symbols
compiler/tests/symbols/kova-out/release/symbols "$install/bin/kova-runtime/std-prefix.image" lib/std "$work"/*/one
rm -r -- "$work"
```
