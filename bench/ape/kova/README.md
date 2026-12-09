# ape, ported to Kova

A port of [ape](https://github.com/AaronCQL/ape) (MIT, by Aaron; [LICENSE](LICENSE)) at commit `90eee74c15047f09641e8742e454c2271b7e5908`: a command-line task board kept as Markdown files in a git repository, which runs git for every write. It is the Kova lane of a build-cost comparison on a real program: the same program in Kova, Rust and Go.

It uses Kova's standard library only: one package, no C, no build script, no dependencies.

## Layout

One module per Go package, holding the same functions under their snake_case names:

| Go package | Kova module |
| --- | --- |
| `main` | `src/main.kova` |
| `framework` | `src/framework/` (the text it embeds, as string constants) |
| `internal/board` | `src/board/`, one file per Go file (`board`, `build`, `render`, `resolve`) |
| `internal/commands` | `src/commands/`, one file per Go file |
| `internal/fsx` | `src/fsx/` |
| `internal/gitx` | `src/gitx/` |
| `internal/locate` | `src/locate/` |
| `internal/lock` | `src/lockfile/` (`lock` is a Kova keyword) |
| `internal/task` | `src/task/` |

Each Go `x_test.go` is an `x.test.kova` beside the code it tests. The golden files in `src/board/testdata/` are byte-identical copies of the original's.

## Build and test

From this directory, with a `kova` on the PATH:

```
kova check --release
kova build --release
env GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 XDG_CONFIG_HOME=/dev/null GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t kova test
```

`kova build --release` writes `kova-out/release/ape`, `kova build` the development build `kova-out/dev/ape`.

Most tests run real git in temporary directories (removed when a test passes): theirs, and the program's own. Those variables keep the user's and the system's git configuration, attributes, ignore files, hooks and identity out of every one of them, as the original's tests do by setting them in their own process. A Kova program can't change its own environment, which git inherits, and a package has no setting for its tests' environment, so the caller sets them; a test that runs git checks they are set to exactly these values and otherwise stops at once with the command above. The tests also need `git`, and `flock` and `touch` from util-linux and coreutils (below). They pass from any directory and from a copy of this one.

`kova test` runs 102 tests. A test that takes the real `std::Io` always runs; the others can reuse a pass, which is keyed by the code each test reaches: on an unchanged rerun 30 of the 102 show `cached` and the 72 that run git, files or processes run again.

The original's end-to-end suite is the reference for behaviour and passes unmodified against both builds. From [the original](../go/README.md) in `../go/`, or a checkout of it at the commit above:

```
APE_BIN=<absolute path to kova-out/release/ape> go test -count=1 ./e2e/
```

## Size

Lines that are neither blank nor comments, program and tests counted apart; Go's end-to-end suite is in neither. A comment line is one that starts with `//`.

| | program | tests |
| --- | --- | --- |
| Go original | 2,910 (25 files) | 3,700 (15 files) |
| Kova port | 3,669 (25 files) | 4,094 (16 files) |

Counted with `grep -hvE '^\s*(//|$)' FILES | wc -l`. Go: program = the `*.go` files outside `e2e/` that aren't `*_test.go`; tests = the `*_test.go` files outside `e2e/`. Kova: tests = `src/**/*.test.kova`; program = the other `src/**/*.kova` files, less the 255 such lines of the five embedded Markdown files in `src/framework/framework.kova`, which the original and the Rust port keep in `.md` files outside their count.

The formatter breaks lines at 100 columns where `gofmt` doesn't, which spreads long calls and the tests' case tables over more lines. Some of the program's lines do what Go's standard library does for the original and Kova's doesn't: Unicode white space (`task::trim_space`, `task::fields`), Go's quoting of invalid UTF-8 and the flag parsing (`FlagSet`).

## Where it differs

Behaviour, byte for byte, is the same for everything the program says and does: output, its own error messages, exit codes, ordering, the files it writes and their permissions, commits. The differences:

- Kova has no file embedding yet, so the five files of the original's `framework/` are multiline string constants in `src/framework/framework.kova`, copied byte for byte (no line of them holds `\`, `${` or `"""`, so none needed escaping). `TestFrameworkMatchesOriginal` checks each constant's size and CRC-32 against the original's file.
- Unforeseen errors from the file system print `<operation> <path>: <what>` as Go's do, with Kova's text for the what (`it is a directory` for Go's `is a directory`); where Kova fails a step earlier, the operation differs too (opening a directory fails at `open`, where Go fails at `read`). Errors from git print the same.
- Errors are a type per module (`task::ParseError`, `task::LoadError`, `gitx::Error`, `locate::Error`, `board::Error`, `commands::Error`) where Go has one `error` interface; a call that crosses from one to another converts by hand, as Kova's `try` never converts. `commands::Error` carries the exit code, as Go's `*commands.Error` does, and marks a failure ape didn't foresee (`unforeseen`), which Go tells by the error's type; there is no error wrapping, so `report` takes a `commands::Error` only.
- A function whose first parameter is a struct of its own module is declared on it, so the commands are methods: `env->new(args, io)` for Go's `commands.New(env, args)`, and `board.Build(s)` and `board.Render(b)` are `s.build()` and `b.render()`.
- `Env.out` is a `String` the commands append to and `main` writes out after the command returns, where Go writes to an `io.Writer` as it goes; stdout and stderr get the same bytes in the same order. As in the original, a failed write of the board fails it, and every other command's report, written after its work is committed, is ignored if it fails. `Env.input` says where `new` reads a body (none, standard input, or text a test gives). `set`'s test hook, a package variable in Go (`setRead`), is the `Env.set_read` field: Kova has no mutable globals.
- `locate::find(cwd, ape_dir_env, io)` takes `$APE_DIR`'s value, which `main` reads, rather than reading the environment itself, so the tests can give it.
- `lockfile::acquire` gives an `fs::Lock`, held by a `hold` block until its end, where Go returns a release function; a timeout is `std::IoError.TimedOut` (Go's `ErrTimeout`).
- std makes files and directories with the default permissions only (0o666 and 0o777 less the umask); where the original asks for 0o644 or 0o755, the port narrows what it just made with `fs::chmod`, so the result is the same, after a moment with the wider mode. `fsx::write_atomic` renames a temporary file over the path, as the original does, rather than use `fs::Draft`, which writes through a link and keeps a replaced file's mode; the temporary file's random part is 32 hex digits where Go's is base 36.
- `task::parse` keeps the path it is given; Go's makes a relative one absolute from the working directory. Every caller gives an absolute path.
- Kova's `String.trim` and `words` take ASCII white space only; `task::trim_space` and `task::fields` take Unicode's, as Go's `strings.TrimSpace` and `Fields` do, wherever the original reads text a person wrote. Git's own output is trimmed with `String.trim`, which differs only for a branch name ending in non-ASCII white space.
- Quoted values in messages (Go's `%q`) come from `task::quote`, which escapes `"`, `\`, ASCII control bytes and each byte of invalid UTF-8 as `strconv.Quote` does and writes every other character as it is, where Go also escapes the ones Unicode doesn't class as printable (a no-break space is `\u00a0` there).
- `new` reads a body from standard input when it isn't a terminal; Go also skips `/dev/null`, which reads as empty here, so it gives no body either way.
- The board's merge checks run in a `taskgroup` of at most 8 tasks; when several fail, the first error to happen is reported where Go reports the first in job order. The board's own `get` helper is `Task.get`.
- The flag handling Go takes from its `flag` package is a small `FlagSet` in `src/commands/args.kova`, giving the same flags, values and messages for what ape's commands declare.
- Task numbers are `i64`, Go's `int`; past the largest, `.next` wraps to the smallest as Go's does, and the next `new` then refuses it.

## Tests

Each Go unit test has a Kova test of the same name (`test "TestInitClaudeMD"`), with the same cases and assertions; a Go test's subtests are one Kova test's cases. One test is the port's own: `TestFrameworkMatchesOriginal` (above). Where the mechanism differs:

- Environment: a Kova test can't set variables in its own process, so git's isolation is the caller's (above), checked by each test that runs git. A commit date is set on the test's own git command; `TestFindEnv` passes `$APE_DIR`'s value to `find`. `TestIgnoresRepoEnv` sets `GIT_DIR` and its relatives in a simulated world and checks, with a fake `git` installed there, that none reaches the child and the rest do; the original runs real git with them set.
- `TestParsePath`: only its first half, a bad file name; the second, a relative path made absolute after `t.Chdir`, has no equivalent (Kova has no `chdir`, and `parse` reads no directory).
- `TestAcquire`: the second taker is another task of the same process (a task that holds a `fs::Lock` and opens it again panics rather than time out). The original sets the umask to 022 and wants mode 0o644; a test can't set its umask, so this one wants 0o644 less the umask it reads off a new file. `TestAcquireWaits` has its holder in another task too, and its waiter starts once `flock(1)` finds the lock held: the original takes the lock before it starts the waiter. `TestCrossProcess` runs `flock(1)` where the original runs its own test binary as the helper process; both take the same `flock(2)` lock. Its holder is a shell that takes the lock with `flock(1)` on a descriptor of its own and then becomes `cat`, so killing it leaves no process behind.
- `TestWriteAtomic`, `TestWriteAtomicFails`, `TestLoad` and `TestLoadUnreadable` run in a simulated world, whose umask is the usual 022; the original sets the umask itself.
- `TestCollect` sets a file's modification time with `touch(1)`: std has no call for it.
- `TestRenderGolden` has no `-update` flag; a changed golden file is written by hand from the failure's output.

Go tests and checks with no equivalent here:

- `TestMain` in `gitx` and `lock`: the environment (above); the helper process's dispatch (`flock(1)` instead).
- `TestReport`'s case of a failure wrapped in another error: no error here wraps a command's own error.
- `TestAcquire`'s second call of the release function: the lock goes with its drop.
- `TestRunError`'s check that a failed git command returns no stdout: `Repo.run` returns the error alone.
