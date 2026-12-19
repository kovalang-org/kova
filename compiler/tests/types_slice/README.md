# Written-type slice

The slice reads a recorded package check's declarations and runs the written-type port over them: each struct's and enum's field types, each instance's fields with its type arguments in place, each function's parameter and return types with the rules of its signature, and each type's layout. It checks one package module; the existing compiler's other checking steps come from the recording.

Inputs are the existing compiler's recorded seams and its installed std prefix, not another port's code:

- `front-0.ksf` gives the source snapshot, which the port's parser reads.
- `front-0.ksd` gives the files' scopes, the type table and the signature scopes. Collection (`checker::Declared.collect_types`) makes the declared types, their type parameters and fields, and the instances named by constants, alias targets and fields. The receipt identifies which rows must come from collection independently of how many rows the port made: from declaration names, written sites, synthetic declarations settled by `fill_pending`, and the type references those rows hold. For files containing only aliases, structs and enums without field defaults, every recorded type row belongs to collection, including instances made before rejecting a type argument. A missing, surplus or different collection row fails before replay. Only then are the other rows replayed in recorded order, with their own `type inputs` tally. The port resolves names through collection's names and asks the store for the instances the written type names. One the recording lacks is reported as `not recorded`.
- The installed `kova-runtime/std-prefix.image` gives `std`'s rows: their names, fields and layouts.
- `core-0.ksc`, for an accepted check, gives the rows to compare layouts with, and each row's flagless-optional field (`null_field`).

`receipt` compares, byte for byte, the port's encoding of each field it computes with that field's span in the recorded row, and prints both encodings of a field that differs:

- signature rows (`checker.tables.Signature`): `params` (names, types, `mut`, `own`, name offsets), `ret` and `ret_at`;
- collection type rows (`checker.types.TypeInfo`): identity, readiness, fields and variants, and the other columns collection computes;
- checked type rows (`checked.TypeDecl`): `layout` for all rows, and `fields`, `variants`, `pointee` and `array` for collection rows; the sparse changed prefix rows: `layout`;
- diagnostics and their edits, with `front-0.tsv`, in its row format without the index.

Each row kind's line counts the recorded rows, those matched, those skipped (with the reason) and those unmatched. A recorded diagnostic is compared when it stands in a struct or enum declaration, outside a field's default value, in a function's header, or in a type alias's target, and its name is one of the rules of written types, type arguments, layouts, a type alias's cycle and signatures (`RULES` in the driver). The others are skipped with their place or rule: a function body or test, a constant, the rest of a type alias, an interface, an import line, a field's default value (from its expression's start; a constant expression, which the expression checker checks), or another step's rule, such as `main`'s. A port diagnostic is skipped only inside a constant’s span, as the recording's are there: declaration collection reads a constant's written type, but the constant checker's rules share its place, so the receipt lists those of the port without comparing them. Any other the port makes where the recording's is skipped counts as unmatched. The compared diagnostics are paired in order with the port's, and `first diagnostic` says whether the first pair is equal.

The `type inputs` line also counts collection rows with recorded columns overlaid (`seam::recorded_columns`). These are inputs, not compared output: implementation, constraint and condition metadata beyond `is_error`; interface, alias, C and mark payloads; flags owned by other steps; held and thread caches; field C metadata and default-value object IDs; and the first written `seen` mark. Type and default **presence** for each field still come from the port. A row from a later step is an input to layout checking, not evidence that the port computed its fields. Prefix layouts are installed inputs, so a changed prefix row's layout agrees with the image. The value a function is declared on has its type from the type before the dot, read without the constraints it adds, which are in the recorded scope.

`generate.py` writes two accepted programs and one refused program per written-type error. `fixtures/` covers alias expansion (type arguments on a self-reference, allocation order, and a result's local error type) and placement checks after expansion (slice fields and capabilities). The fast receipt also checks the `unreached_function_type` library, whose function-valued fields have result return types. `cases.txt` lists further repository cases. Capture each by a host install of a main commit, then build the driver with that install and its C reader archive. From the repository root, with `$commit` a main commit whose install `seam_fixtures.py --main` finds, and `$install` that install's directory (`bin`, `lib`, `include`):

```sh
work=$(mktemp -d)
capture() { python3 -B tools/selfhost/seam_fixtures.py --main "$commit" "$@"; }
python3 compiler/tests/types_slice/generate.py "$work/in"
for name in types types2; do capture "$work/in/$name/$name.kova" "$work/$name"; done
for dir in "$work"/in/bad/*/; do capture --invalid "$dir/bad.kova" "$work/bad_$(basename "$dir")"; done
for name in alias_instance_order alias_local_error; do
    capture "compiler/tests/types_slice/fixtures/$name.kova" "$work/$name"
done
for name in self_alias_args alias_places; do
    capture --invalid "compiler/tests/types_slice/fixtures/$name.kova" "$work/$name"
done
capture --library tests/cases/generics/unreached_function_type "$work/unreached_function_type"
while read -r source; do
    case=$(dirname "$source")
    flags=; case $(basename "$case") in err_*) flags=--invalid;; esac
    capture $flags "$source" "$work/$(echo "$case" | tr / _)"
done < compiler/tests/types_slice/cases.txt
stash=$PWD/vendor/kstash/linux-x86_64  # the host's kstash archive
CC="cc -L$install/lib -L$stash" CPATH="$install/include:$stash" "$install/bin/kova" build compiler/tests/types_slice
compiler/tests/types_slice/kova-out/dev/types_slice receipt "$install/bin/kova-runtime/std-prefix.image" lib/std "$work"/*/one
rm -r -- "$work"
```

Not read yet, so a recorded diagnostic of these counts as unmatched (and declaration collection's rules on names, implementations and constraints are skipped as another step's): names of another module of the package (imports, `module::Type`, visibility, and the `there is no module` wording), the type habits' fixes for another language's names after a module the program doesn't have (`sync::WaitGroup`; those written bare or after `std::` are read), `c::` names and `export fn` types, an array length named by a constant, `Self`, interface values in parameters and results, the constraint checks of a type argument (`unmet-constraint`), the parameter order and second-capability rules, `->` declarations, `in` and returned views beyond `slice-return`, and the `type-too-big` report. A field's default value is not checked.
