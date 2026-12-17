# Side files against the existing compiler

`c_side` writes the side file of each `c.h` a build uses with the Kova port (`c_build::Side`, through the namespace of `c_build::Reserved`) and compares it, byte for byte, with the one the existing compiler gives its C compiler in the same build. Each line counts expected, matched, skipped and unmatched rows (one row per header) and names the first unmatched one; the port's text of an unmatched one is left beside the kept one, as `NAME.port`. A header the build compiled no side file of is skipped where it is a module of std (the build leaves out the header of a module of std whose C the program doesn't call) or where the command ran no C compiler at all (tests run without a system link); any other is unmatched. A command that fails, as on a C error of a side file, is compared as far as it wrote its checked image; one that stopped before it, its C compiler never run, is one skipped row. Only the headers compared reserve names, as only those reach the build's namespace.

- `c_side compare KOVA SCRATCH DIR...` builds each package `DIR` with `KOVA build` (`KOVA test` where it has nothing to build), a cache of its own, `SCRATCH/cc_keep` as its C compiler (written by `generate.py`; it runs `$CC`, else `cc`) and the checked image recorded (`core-0.ksc`). From that image and its C tables the port reserves the namespace, with the symbols of the package's C objects and the preprocessed prologue of each side file with a wrapper, both as `cc_keep` kept them from the build, then writes each header's side file.
- `c_side receipt KOVA SCRATCH DIR...` does the same and fails if any row is unmatched. `receipt.toml` runs it in `python3 tools/test.py fast` on the programs `generate.py` copies: between them they hold constants of each kind, enums, typedefs, function types, record layout, wrappers of direct calls and of pointer calls' adapters, a dependency's header, a header whose side file the C compiler refuses, and `kova_` names the namespace takes from the table, from what only the C compiler sees, and from a C object.

From the repository root, with `PREFIX` the install that builds `compiler/`:

```sh
work=$(mktemp -d)
stash=$PWD/vendor/kstash/linux-x86_64  # the host's kstash archive
python3 -B compiler/tests/c_side/generate.py "$work" "$PWD"
CC="cc -L$PREFIX/lib -L$stash" CPATH="$PREFIX/include:$stash" "$PREFIX/bin/kova" build --out-dir="$work/out" compiler/tests/c_side
"$work/out/c_side" receipt "$PREFIX/bin/kova" "$work" "$work"/programs/*
rm -r -- "$work"
```
