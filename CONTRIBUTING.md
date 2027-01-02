# Contributing

Issues and pull requests are welcome. For anything big, such as a change to the language or a new std API, open an issue first.

Every pull request runs the checks its change needs, on Linux. To run them yourself: `python3 tools/test.py fast --base origin/main` ([what it needs](tools/gate/README.md#development-compiler)).

## A good report

- The `kova` version: the release you downloaded, or the commit you built.
- The smallest source that shows the problem, whole: every file it needs, with its `kova.toml` if it has one.
- The command you ran.
- The full output, unedited, and the exit status.
- What you expected instead.

## Wanted most

- **A valid program the compiler accepts but can't build**: `kova check` passes, then `kova build` or `kova run` stops with a native decline (exit status 125) or crashes.
- **An error whose fix is wrong**: the `fix:` line, or the edit `kova check --apply` makes, doesn't compile or changes what the program means.
- An error that doesn't say how to fix it, or a rule that rejects code you think is right: say what you were trying to write.

## Security

Do not report a security problem as an issue: see [SECURITY.md](SECURITY.md).
