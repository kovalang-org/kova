# Testing `kova lsp`

`python3 tools/test.py fast --only lsp` checks hover and definition from two packages as their shared dependency opens, changes and closes without saving. It then runs two seeded sessions. To replay one seed with an installed compiler:

```sh
python3 tools/lsp/sessions.py "$KOVA" --seed 7 --sessions 1
```

Even seeds negotiate file watching. Odd seeds refresh through requests. Each pause compares the editor with `kova check` in a fresh directory: open buffers replace disk contents, including files deleted on disk. The comparison covers file, UTF-16 start, severity, code, message and fix. The CLI gives no end position. At the same pauses a fresh worker checks the names in a separate directory. Each row gives the expected hover and definition in the editor. Use fixtures that `check` leaves alone apart from line endings.

`python3 tools/lsp/typing_speed.py "$KOVA"` times warm edits through publication, without running the comparison. It reports a single edit, the last key of a burst, an error in another tab while typing continues, and how many partial words flash. Use a release compiler.

`python3 tools/lsp/server_test.py "$KOVA"` uses the same stdio client but substitutes a worker that can block, crash or send bad replies. Add `--typing` for 30 seconds of edits during slow checks. These tests need POSIX.

`python3 tools/lsp/names_test.py "$KOVA"` checks navigation into and within the read-only library and compares seeded hovers and definitions in the compiler with the worker's rows.

`python3 tools/lsp/names_speed.py "$KOVA"` times hover behind a save, in one tab and across two, and the same error before and after asking for names. Use a release compiler.

`python3 tools/lsp/references_test.py "$KOVA"` checks handwritten answers, unsaved buffers in two packages, missing coverage, cancellation, highlights and fuzzy symbols. `python3 tools/lsp/references_probe.py "$KOVA"` compares a seeded declaration of each kind in the compiler and std with all rows from `check --no-cache`, then repeats on the compiler after edits and file changes. Run it from the repository root.

`python3 tools/lsp/references_speed.py "$KOVA"` times fresh and warm checks, a body edit, two references requests and a rename on the compiler and generated packages of 535k and 5M lines. Add `--perf` on Linux for instructions, elapsed seconds and peak KiB. `--search` measures two searches per query with a fresh cache, then the time to a diagnostic when an edit interrupts a search. Use a release compiler. The generated modules share one `Meter.len` and each has eight calls to it.

`python3 tools/lsp/rename_test.py "$KOVA"` checks `prepareRename`, `rename` and refusal reasons. Run `python3 tools/lsp/rename_probe.py "$KOVA" --worker` from the repository root to compare seeded edits in the compiler and example programs with whole checks, and to check refusals in std. `python3 tools/lsp/references_speed.py "$KOVA" --rename` times rare and common renames at 32k and 535k lines.

Rename edits one package, including tests. It follows interface requirements through all their implementations and changes an explicit import alias only in its file. It leaves documentation comments, serialization keys and layout alone; format on save. Expressions inside strings are code and change with their declarations. Rename refuses C and JavaScript exports, standard library sources, read-only files and changes it cannot verify against the editor's texts. It checks open packages that depend on the edited package but never edits those callers. Check other consumers of a public name separately.
