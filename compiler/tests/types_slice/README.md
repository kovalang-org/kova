# Written-type slice

The slice reads a recorded package check's declarations and runs the written-type port over them: each struct's and enum's field types, each instance's fields with its type arguments in place, each function's parameter and return types with the rules of its signature, and each type's layout. It checks one package module; the existing compiler's other checking steps come from the recording.

Inputs are the existing compiler's recorded seams and its installed std prefix, not another port's code:

- `front-0.ksf` gives the source snapshot, which the port's parser reads.
- `front-0.ksd` gives the type table's rows, a type alias's resolved target and each signature's type parameters in scope. The driver makes the rows in `checker::TypeStore` in recorded order, by the store's own interning where declaration collection interned them, and then gives each its recorded columns. The port resolves names against those rows and asks the store for the instances it names. One the recording lacks, which the store makes past the recorded rows, is reported as `not recorded`.
- The installed `kova-runtime/std-prefix.image` gives `std`'s rows: their names, fields and layouts.
- `core-0.ksc`, for an accepted check, gives the rows to compare layouts with, and each row's flagless-optional field (`null_field`).

`receipt` compares, byte for byte, the port's encoding of each field it computes with that field's span in the recorded row, and prints both encodings of a field that differs:

- signature rows (`checker.tables.Signature`): `params` (names, types, `mut`, `own`, name offsets), `ret` and `ret_at`;
- type rows (`checker.types.TypeInfo`): `fields` and `variants`;
- checked type rows (`checked.TypeDecl`): `fields`, `variants`, `pointee`, `array` and `layout`; the sparse changed prefix rows: `layout`;
- diagnostics and their edits, with `front-0.tsv`, in its row format without the index.

Each row kind's line counts the recorded rows, those matched, those skipped (with the reason) and those unmatched. A recorded diagnostic is compared when it stands in a struct or enum declaration, outside a field's default value, or in a function's header, and its name is one of the rules of written types, type arguments, layouts and signatures (`RULES` in the driver). The others are skipped with their place or rule: a function body or test, a constant, a type alias's target, an interface, an import line, a field's default value (from its expression's start; a constant expression, which the expression checker checks), or another step's rule, such as `main`'s. A port diagnostic is never skipped, so one the port makes where the recording's is skipped counts as unmatched. The compared diagnostics are paired in order with the port's, and `first diagnostic` says whether the first pair is equal.

Some compared bytes are not the port's own results. A field's default value is a checked expression, so the writer copies its recorded object ordinal for each field the port finds a default on. Rows a body check made after declaration collection (a `[3]u32` a local writes) have recorded checked fields; their layout is still computed by the port. Prefix layouts are installed inputs, so a changed prefix row's layout agrees with the image. The table stands for declaration collection: a type alias names its recorded target, an array length's declaration has its one field, `items`, and a type's plainness for `own` is the store's, over the recorded rows' fields and held cache. The value a function is declared on has its type from the type before the dot, read without the constraints it adds, which are in the recorded scope.

`generate.py` writes two accepted programs and one refused program per written-type error; `cases.txt` lists the repository's cases the receipt also reads. Capture each by a host install of a main commit, then build the driver with that install and its C reader archive. From the repository root, with `$commit` a main commit whose install `seam_fixtures.py --main` finds, and `$install` that install's directory (`bin`, `lib`, `include`):

```sh
work=$(mktemp -d)
capture() { python3 -B tools/selfhost/seam_fixtures.py --main "$commit" "$@"; }
python3 compiler/tests/types_slice/generate.py "$work/in"
for name in types types2; do capture "$work/in/$name/$name.kova" "$work/$name"; done
for dir in "$work"/in/bad/*/; do capture --invalid "$dir/bad.kova" "$work/bad_$(basename "$dir")"; done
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

Not read yet, so a recorded diagnostic of these counts as unmatched: names of another module of the package (imports, `module::Type`, visibility, and the `there is no module` wording), the type habits' fixes for another language's names after a module the program doesn't have (`sync::WaitGroup`; those written bare or after `std::` are read), `c::` names and `export fn` types, an array length named by a constant, `Self`, interface values in parameters and results, the constraint checks of a type argument (`unmet-constraint`), the parameter order and second-capability rules, `->` declarations, `in` and returned views beyond `slice-return`, and the `type-too-big` report. A field's default value is not checked.
