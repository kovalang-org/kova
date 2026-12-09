# ape, ported to Rust

A port of [ape](https://github.com/AaronCQL/ape) (MIT, by Aaron; [LICENSE](LICENSE)) at commit `90eee74c15047f09641e8742e454c2271b7e5908`: a command-line task board kept as Markdown files in a git repository, which runs git for every write. It is the Rust lane of a build-cost comparison on a real program: the same program in Kova, Rust and Go.

It is written as plain Rust with the standard library only: one binary crate, edition 2024, an empty `[dependencies]`, no build script, no `unsafe`, no macros of its own, default Cargo profiles, default `rustfmt` settings. `Cargo.lock` is committed.

## Layout

One module per Go package, holding the same functions under their snake_case names:

| Go package | Rust module |
| --- | --- |
| `main` | `src/main.rs` |
| `framework` | `src/framework.rs` (the text it embeds, under `framework/`, read with `include_str!`) |
| `internal/board` | `src/board.rs` and `src/board/{build,render,resolve}.rs` (`board.go` and the files beside it) |
| `internal/commands` | `src/commands.rs` and one file per Go file under `src/commands/` |
| `internal/fsx` | `src/fsx.rs` |
| `internal/gitx` | `src/gitx.rs` |
| `internal/locate` | `src/locate.rs` |
| `internal/lock` | `src/lock.rs` |
| `internal/task` | `src/task.rs` |

Each Go `x_test.go` is a `#[cfg(test)]` module `x_test.rs` beside the code it tests; `src/testutil.rs` holds the helpers several of them share. The golden files in `src/board/testdata/` and the embedded text in `framework/` are byte-identical copies of the original's.

## Build and test

```
cargo build --offline
cargo test --offline
cargo clippy --offline --all-targets
```

From this directory, or from anywhere with `--manifest-path bench/ape/rust/Cargo.toml`: there is no Cargo configuration file, and the tests need no environment variables. `cargo test` builds and links one test binary (the unit tests are `#[cfg(test)]` modules in the one crate; there are no `tests/` integration tests and no doc tests) and runs its tests on parallel threads; `--test-threads=1` gives the same result. The tests run `git`, which must be on `PATH`; every git they start, theirs and the program's, gets a fixed environment (`testutil::GIT_ENV`: no user or system configuration, a fixed identity), so the user's git configuration doesn't reach them.

The original's end-to-end suite is the reference for behaviour and passes unmodified against this binary. From [the original](../go/README.md) in `../go/`, or a checkout of it at the commit above:

```
APE_BIN=<absolute path to target/debug/ape> go test -count=1 ./e2e/
```

## Size

Lines that are neither blank nor comments, program and tests counted apart; Go's end-to-end suite is in neither. Neither code base has block comments, so a comment line is one that starts with `//` (which covers `///` and `//!`).

| | program | tests |
| --- | --- | --- |
| Go original | 2,910 (25 files) | 3,700 (15 files) |
| Rust port | 3,303 (25 files) | 5,094 (16 files) |

Counted with `grep -hvE '^\s*(//|$)' FILES | wc -l`. Go: program = the `*.go` files outside `e2e/` that aren't `*_test.go`; tests = the `*_test.go` files outside `e2e/`. Rust: tests = `src/**/*_test.rs` and `src/testutil.rs`; program = the rest of `src/`, which includes what is compiled for tests only there: the test modules' declarations (`#[cfg(test)] mod …;`), the two functions only the tests call and `gitx`'s line for the tests' environment.

`rustfmt` wraps at 100 columns where `gofmt` doesn't wrap, which spreads the tests' case tables over more lines.

## Where it differs

Behaviour, byte for byte, is the same for everything the program says itself: output, its own error messages, exit codes, ordering, files it writes, commits. The differences:

- Unforeseen errors from the file system print Rust's text for them (`No such file or directory (os error 2)`) where Go prints its own (`open <path>: no such file or directory`). Errors from git print the same.
- Arguments, file names and git's output are read as UTF-8, invalid bytes replaced by U+FFFD; Go keeps the raw bytes (a quoted value shows `\xff` there). Task files are still read and rewritten byte for byte: the body and untouched header lines are kept as bytes.
- Quoted values in messages (Go's `%q`) come from a `quote` function in `task` that follows `strconv.Quote`. For non-ASCII characters, what counts as printable is what `str::escape_debug` leaves alone instead of Go's `strconv.IsPrint`. Across all of Unicode they differ in two ways: characters assigned after Go's Unicode tables (15.0) print as themselves in Rust and are escaped by Go, and a few default-ignorable characters (variation selectors, Hangul fillers) are escaped by Rust and not by Go.
- Task numbers are `u64` but, as in the original, stop at 2^63 − 1 (Go's `int`).
- The Rust runtime ignores SIGPIPE, and restoring it needs `unsafe` or an unstable compiler flag. So writing to a closed pipe is an error rather than death by the signal: the board prints `ape: Broken pipe (os error 32)` and exits 1, and the other commands finish and exit 0, where Go dies of SIGPIPE. Other failed writes behave as in the original: the board reports them, and every other output ignores them.
- The lock is a guard value released when dropped (`File::try_lock`; dropping it unlocks, then closes the file, as the release function does), not a release function; `lock::acquire` returns `Ok(None)` on timeout where Go returns `ErrTimeout`, and `locate`'s `ErrNotFound` is a `NotFound` error type.
- Errors are one boxed `std::error::Error` type (`crate::Error`), Go's `error`; the command's own failures are `commands::Error`, found by downcasting as Go finds them with `errors.As`.
- `set`'s test hook, a package variable in Go (`setRead`), is a callback argument of `set_task`, which `set` calls with a no-op. `locate::find` reads `$APE_DIR` and hands it to `find_from`, which the tests call with the value (or none) instead of setting the variable.
- `main` takes the working directory as Go's `os.Getwd` does: `$PWD` when it names the current directory, so a path through a symlink keeps its name.
- std has no lexical path cleaning (`filepath.Clean`, and the cleaning `filepath.Join` does): `fsx::clean` does it, used where a path the user gave is joined.
- The merge checks run on `std::thread::scope` with at most 8 workers taking jobs from a shared counter, where Go starts a goroutine per job behind an 8-slot semaphore.
- Temporary file and index directory names take their random part from std's `RandomState` (std has no random numbers), written in hex where Go writes base 36. `write_atomic` syncs before closing but, as `File`'s drop does, ignores an error from the close itself.
- `locate::ape_dir` and `Repo::ahead_of`, which only the tests call, are compiled for tests only: a binary crate warns about dead code. `locate::ape_dir` reads no `$APE_DIR`.
- In test builds only, `gitx` gives every git it runs the tests' fixed environment (above).

## Tests

Each Go unit test has a Rust test of the same name in snake_case (`TestInitClaudeMD` is `init_claude_md`), with the same cases and assertions; a Go test's subtests are one Rust test's cases. Where the mechanism differs:

- Environment: Go's tests set variables in their own process, which Rust 2024 makes `unsafe` (tests run on parallel threads). The git configuration and identity go on each git command instead (above); `ignores_repo_env` runs its checks in a child process of the test binary with `GIT_DIR` and its relatives set; a commit date is set on the test's own git command; the tests pass `$APE_DIR`'s value, or none, to `find_from`.
- The lock's cross-process test runs its helper as a child process of the test binary too: the `helper` test does nothing unless `APE_LOCK_HELPER` is set.
- File modes: Go's tests set the umask to 022; the Rust tests read the process's umask (off a directory they make with mode 0777) and expect the mode less it.
- `parse_path` checks a relative path against the current directory instead of changing it (`t.Chdir`): the tests share one process.
- The golden files are rewritten with `APE_UPDATE_GOLDEN=1` instead of Go's `-update` flag.
- `parse_id` has two cases more than Go's `TestParseID`: the largest number and the one past it, where Go's `int` sets the limit and Rust's `u64` doesn't.

Go tests and checks with no equivalent here:

- `TestMain` in `gitx` and `lock`: what they do is above (the environment; the helper's dispatch).
- `TestReport`'s case of a wrapped error (`fmt.Errorf("…: %w", …)`): no error here wraps a command's own error.
- `TestAcquire`'s second call of the release function: dropping the guard twice doesn't compile.
- `TestRunError`'s check that a failed git command returns no stdout: `Repo::run` returns the error alone.
