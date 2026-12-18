# Recursive checker inputs

Run these as individual files outside a package. Keep the basenames: file names and source offsets are part of the checked rows. The empty-return control is `tests/cases/control-flow/dev_return_alone/main.kova`, copied as `ret.kova`.

```sh
inputs=$(mktemp -d)
cp tests/cases/control-flow/dev_return_alone/main.kova "$inputs/ret.kova"
cp compiler/tests/recursive_checker/input/*.kova "$inputs/"
```

Compare `check`, `build --out-dir=…` and `run` with the reference compiler, both with the ordinary checker and with `KOVA_SELFHOST_CHECKER=recursive`. Compare exit status and both streams, not just whether the command succeeds. For builds, compare the executable itself. Expected program exits in order:

| File | Exit | What to inspect |
| --- | ---: | --- |
| ret | 0 | Empty return |
| scalar | 3 | Typed local and arithmetic |
| branch | 0 | Optional narrowed in one arm |
| moved2 | 4 | Transfer into `consume`, then into a local dropped on return |
| bad | — | `check` exits 1; `own-plain` at 3:12, replace bytes `[44,49)` with `n` |
| trial | 0 | Optional formal in `pick`, then a clean caller |
| deep | 7 | Left-nested additions; count `engine_continue` entries against `ret` |
| unreach | 1 | Unreachable return warning |
| loop | 0 | Narrow the optional and assign null inside the loop |
| indirect | 6 | Two reads of one array constant passed through a function value |
| borrowed | 4 | A record returned `in` its receiver and read through a local |
| generic | 5 | A template, its caller and one concrete `bool` instance |

An ordinary run of `trial` does **not** force a retry. To exercise rollback, run the same statement walk under `Engine.snapshot` before the normal walk of each body, stopping before `engine_checked_locals` publishes the locals. Roll back even if the walk failed. Compare the clean walk's checked rows, facts and executable with the ordinary run. Also do this on `moved2` to exercise the argument mode and contract journals. A matching executable alone cannot detect a missing temporary home or cleanup action in the facts.

For `indirect`, compare object sharing **and** occurrence order. Each read of `XS` has its own array expression, but both point to the same item run and child expression. In `main`, the call at occurrence 6 has no value row. Its argument subtrees occupy `[7,9)` and `[9,11)`, so the shared child gets two occurrences (8 and 10) with distinct values. The indirect callee is occurrence 11 even though it executes first. Replacing the constant with a local read twice would not test shared checked nodes.

For `borrowed`, check the result mode of `view` as well as the binding for `v`. For `generic`, compare the template separately from the concrete instance: the template is reached but has no executable body key. Only the caller and concrete instance enter the plan. The returned integer alone cannot distinguish a missing or misidentified template.
