# Type store, name tables and C uses

`symbols IMAGE STD_DIR DIR...` checks `checker::{TypeStore, Names}` and the type lookup through declaration intake's `Modules` and `FileScope` against recorded package checks. `IMAGE` is the install's `kova-runtime/std-prefix.image`, opened through `std_assets::PrefixImage` under the stamp it carries, and `STD_DIR` the `lib/std` it was written from (its files number the image's and place its header fingerprints); each `DIR` is one capture's `one` directory (`front-0.ksf`, `front-0.ksd`, and `core-0.ksc` for an accepted check). Per directory it prints one line per receipt: expected, matched (and how many of those were carried, below), unmatched, skipped by reason, and the first difference. It exits nonzero if any row is unmatched.

- **Prefix rows round trip.** Each type row of the installed prefix decodes and encodes back to the same bytes. Every capture shares the prefix, so this line is printed once, for `IMAGE`, not per directory.
- **Type rows, no job.** The package's type rows (`front-0.ksd`, `TypeInfo`) are replayed in recorded order with no job open. Instances, array, pointer and function declarations, and the bare function type are made by the store's own interning (`instance`, `array_decl`, `pointer_decl`, `function_decl`, `function`), including the rows their fields make. Each row is then encoded in the fixture's row format and compared byte for byte. The replay stops at the first row whose index differs from the recording.
- **Aborted job publishes nothing.** After the declared rows (up to the first made one), a job makes every remaining row plus one array type that no input has, and is then aborted. The control passes if the published rows are byte-identical, no key of the aborted rows is found, and the store's length is unchanged.
- **Type rows and keys, published job.** The same replay in a job that publishes. The rows are compared again, and each made row's interning key has to find that row, so the first intern wins.
- **Written type names through file scopes.** Declared types claim their names in table order, so the first declaration wins. Each signature parameter and result whose written type is a plain path is then resolved through its file's imports (`FileScope.lookup`, `Names.type_index`) and compared with the recorded type.
- **C uses.** Each header's `c::` names come from `core-0.ksc` (`CHeader.names`, in first-use order). A job that uses every name, declaring, and adds a list entry is aborted, and no header may change. A job then uses the names in recorded order, and a job inside it uses them again in reverse, declaring. Both are published. The names must stay in recorded order, each upgraded in place.

Not all compared bytes are this port's results. Some come from the recording because declaration collection and other analyses are not ported yet:

- *Carried rows* (declared types, type parameters, C records, export function types) are appended as recorded. Only the store's edits to them are compared: `settled` from `fill_pending`, and the written-place mark.
- Each made row's *context* comes from the recorded row: its spot or blame, and `made_by`. A written row is made with no spot. Its `seen` is set to the recorded written place, as the written-type resolver does, also when an earlier fill made the row.
- *When `fill_pending` runs* is decided by declaration collection (after fields, aliases and constants, before signatures). It is set at the first row that is neither a type parameter nor an instance written outside a written function header (`ready_point`).
- `held` and `thread` are other analyses' caches. The replay writes the recorded ones into the store as edits.
- The C names, and the order they are first used in, are recorded inputs. This receipt checks the journal's order and upgrade rules, not which names checking uses.

Skips in the names receipt: built-in types, compound written types (arguments, `?`, `[]`, `!`), type aliases (the written-type resolver follows them), names the signature itself scopes (type parameters, `Self`), erred types, compiler-written parameters, and signatures from sources outside the package.

`tools/test.py fast` runs this receipt (`receipt.toml`) over the three packages below and [`fixtures/fn_own.kova`](fixtures/fn_own.kova), whose generic fields take `own` of an instance: the store gives an instance waiting for its fields its own before it decides whether `own` means anything, and gives a type that holds itself its fields again once it knows.

Captures come from the shared store of a main commit's install (`tools/selfhost/fixtures.md`). Build the driver with that install. From the repository root, with `main` that commit and `install` its stored install directory:

```sh
work=$(mktemp -d)
for input in tests/cases/generics/generics tests/cases/modules/package bench/json/kova; do
    python3 -B tools/selfhost/seam_fixtures.py --main $main $input "$work/$(echo $input | tr / _)"
done
stash=$PWD/vendor/kstash/linux-x86_64
CC="cc -L$install/lib -L$stash" CPATH="$install/include:$stash" \
    "$install/bin/kova" build --release compiler/tests/symbols
compiler/tests/symbols/kova-out/release/symbols "$install/bin/kova-runtime/std-prefix.image" lib/std "$work"/*/one
rm -r -- "$work"
```
