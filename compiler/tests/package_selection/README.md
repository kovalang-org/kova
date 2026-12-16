# Package selection against the existing compiler

`package_selection` selects a package's files and dependencies with the Kova port (`package::selected_files`, then `read_sources` at the root) and compares the result with a recording of the existing compiler on the same input, from the same working directory and environment:

- `package_selection select DIR KSF` compares the package rows of the request (each package's name, version, whether it is a dependency, public modules, `[deps]` names, its `[deps]` line and local path, in row order) and each unit's source snapshot (name, package path, text and line starts, module, root, package row, test internals) with `KSF`, a `front-0.ksf`, byte for byte in the recorder's encoding, then the incoming diagnostics field by field. Directories, C builds and `via` are cleared by the recorder and not compared. A unit whose recorded text is the reference's rewrite (its formatter's, typed locals' or a fix's) is skipped when every other field matches. An incoming diagnostic row past the selection's is skipped only where it comes from a later step: on a source the selection read (its parser's), on a `.h` file (the C header's), or a `program-main` on a program directory whose files it read (found once they are parsed); any other is unmatched. A diagnostic's source line isn't compared.
- `package_selection fail DIR OUTPUT` runs a selection that must fail and compares its diagnostics, sorted and rendered, with those in `OUTPUT`, the reference's output: each diagnostic's first line, fix and detail lines, and the count. The source line and caret under each are the renderer's and aren't compared. Where the selection succeeds with no diagnostics and the reference failed later, each of the reference's rows must come from a later step, by the same rule, and is skipped; any other is unmatched.

Each prints its rows as expected, matched, skipped and unmatched. `package_selection receipt` followed by any number of those comparisons (`select DIR KSF` or `fail DIR OUTPUT`) makes each and fails if any row is unmatched: `receipt.toml` runs it in `python3 tools/test.py fast` over a few local packages (no Git, no cache). `receipt.py` runs both over many inputs: a case's `repos/` become Git repositories reached as `https://git.example/<name>`, as the case runner makes them, so Git dependencies are fetched for real, by each side into its own cache; each input with dependencies in the cache is run cold, warm (every entry pinned and verified, none fetched) and with every cache entry changed (fetched again). From the repository root, with `KOVA` a reference install's `kova` (main's stored install, for example), and `PREFIX` the install that builds `compiler/`:

```sh
work=$(mktemp -d)
stash=$PWD/vendor/kstash/linux-x86_64  # the host's kstash archive
CC="cc -L$PREFIX/lib -L$stash" CPATH="$PREFIX/include:$stash" "$PREFIX/bin/kova" build --out-dir="$work/out" compiler/tests/package_selection
python3 -B compiler/tests/package_selection/receipt.py "$KOVA" "$work/out/package_selection" "$work/runs" $(ls tests/cases/*/*/kova.toml | xargs -n1 dirname)
rm -r -- "$work"
```

A capture of main's shared seam store (`tools/selfhost/seam_fixtures.py --main COMMIT INPUT WORK`, a `build`) is compared the same way: copy the input to a new directory under its own name, and run `package_selection select NAME WORK/one/front-0.ksf` there. The store's harness builds one program per input and doesn't make `repos/` into repositories, so captures there are of local packages.
