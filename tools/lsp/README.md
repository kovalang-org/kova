# Testing `kova lsp`

`python3 tools/test.py fast --only lsp` runs two sessions. To replay one with an installed compiler:

```sh
python3 tools/lsp/sessions.py "$KOVA" --seed 7 --sessions 1
```

Even seeds negotiate file watching. Odd seeds refresh through requests. Each pause compares the editor with `kova check` in a fresh directory: open buffers replace disk contents, including files deleted on disk. The comparison covers file, UTF-16 start, severity, code, message and fix. The CLI gives no end position. At the same pauses a fresh worker checks the names in a separate directory. Each row gives the expected hover and definition in the editor. Use fixtures that `check` leaves alone apart from line endings.

`python3 tools/lsp/typing_speed.py "$KOVA"` times warm edits through publication, without running the comparison. It reports a single edit, the last key of a burst, an error in another tab while typing continues, and how many partial words flash. Use a release compiler.

`python3 tools/lsp/server_test.py "$KOVA"` uses the same stdio client but substitutes a worker that can block, crash or send bad replies. Add `--typing` for 30 seconds of edits during slow checks. These tests need POSIX.

`python3 tools/lsp/names_test.py "$KOVA"` checks navigation into and within the read-only library and compares seeded hovers and definitions in the compiler with the worker's rows.

`python3 tools/lsp/names_speed.py "$KOVA"` times hover behind a save, in one tab and across two, and the same error before and after asking for names. Use a release compiler.
