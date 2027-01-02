# Effects and cleanup

Part of the [design brief](README.md). Related: [Concurrency](concurrency.md) (`taskgroup` blocks, `std::Cpu`, the simulated `Io`), [Tooling and tests](tooling.md) (test fixtures, `debug_print`), [Security](security.md) (TLS, `std::crypto`, `std::x509`).

## Effects

Capabilities:

- **`std::Io` and `std::Cpu` values are ordinary parameters.** There is no implicit passing, so what a function may do shows in its signature and at every call.
- **There is one root capability, `std::Io`, and it narrows to compute, `std::Cpu`.** `std::Io` reaches the world: files, the network, clocks, processes, the environment, randomness, tasks. `let cpu = io.cpu()` gives a `std::Cpu`, which runs tasks on the CPU pool and waits on channels with no I/O authority, and keeps `io`'s world (real or simulated) and its stops. So a call that computes in parallel shows `cpu` and no `io`: `blur(img, kernel, cpu)`. `std::Capability` is the sealed interface over both, which only `std` names in a signature (a channel's `send` and `receive`). `io` is never converted to `cpu` implicitly.
- **`io.cpu()` is only ever a `let`'s value, and the last step of a narrowing chain**: `let cpu = io.within(5s).cpu()`. That keeps `io` off pure compute lines and gives one way to derive `cpu`, which `taskgroup (cpu)` and `spawn` need as a local name anyway.
- **A function takes at most one capability, and it is the last parameter.** It takes either `io: std::Io` or `cpu: std::Cpu`, never both and never two of one. A caller that wants a say over some of a callee's waits passes a `std::Stop` or a `std::Duration`, and the callee narrows its capability where the wait is (`io.until(stop)`, `io.within(limit)`, `cpu.until(stop)`). So `io` in a signature is always the handle to its world, never one of two to tell apart. Last is the one position that works for every parameter list with no special case: a callback is handed its item first, and the rule that a function is declared on its first parameter's value ([Names, calls and modules](modules.md#names-calls-and-modules)) is left alone. A function that uses `io` only for `.cpu()` or for channel waits gets a warning to take `cpu: std::Cpu` instead.
- **A real `io` comes only from outside the program's code.** Start-up gives one to `main`, the test runner to a test that declares `io: std::Io` ([Tests](tooling.md#tests)), and the C entry point to an `export c fn` that declares one ([C ABI](c-abi.md#being-called-from-c)). The program never builds a runtime. Each step of narrowing can only narrow: `io.within(d)` stops at a time, `io.until(stop)` stops once a `std::Stop` happens, `io.cpu()` drops I/O authority, and `cpu.until(stop)` narrows a `std::Cpu`. There is no `cpu.within(d)` or way to read a time from `cpu`; compute code can still observe cancellation on its capability. A capability passed on a `spawn` line reaches its task narrowed by its block ([Concurrency](concurrency.md)).
- **A `testing::World` owns a simulated world, and `sim.io()` borrows its root `std::Io`.** The test runner makes one for a test that declares `sim: testing::World`, and code can make one with `testing::World.new(seed)`. The world is not a capability: it can be a field, and it reaches only simulated I/O.
- **Only `std` declares capability types, and no I/O is a function on `io`.** All I/O is a function of a module, or of a resource or its type, that takes the capability: `stdout::print(text, io)`, `env::get(name, io)`, `time::now(io)`, `fs::FileReader.open(path, io)`, `f->write(bytes, io)`. The qualifier names the domain and `io` the world, in one shape for every `Io`, whether real, simulated or narrowed. A capability's own functions do no I/O. They narrow it (`within`, `until`, `cpu`) or say why it stopped (`cancelled()`, `timed_out()`), and `cpu.parallelism()` reports how many tasks run at once.
- **A resource works through any `Io` of the world that opened it.** That includes an `io` narrowed by a time, by a stop or by a task's block, which is how a limit bounds one read: `conn->read(mut buf, io.within(d))`. A file opened through a narrowed `io` belongs to the world underneath, so `io` still reaches it after the limit has passed. Used through an `io` of another world (the real OS and a simulated one are two worlds), a file or socket panics and names both worlds. This applies to every use, reads as well as writes.
- **A capability type can't be a field or a type argument.** `std::Io` and `std::Cpu` are only ever the whole type of a parameter or a local: never an item, an optional, a result or a return value. `let io_short: std::Io = io.within(5s)` is a read-only alias.
- **Capability names are required and reserved.** A capability must be named as below, or that name plus a suffix such as `io_backup`, and nothing else may be called `io` or `cpu` or start with `io_` or `cpu_`, so `cpu_count` doesn't compile. The guarantee below is checked by type, but a reader sees only names.

| Type | Required name |
|---|---|
| `std::Io` | `io` |
| `std::Cpu` | `cpu` |
| `std::Capability` (`std` only, sealed) | `capability` |

- **An anonymous function can't read a capability.** It reads the names of the body it is written in ([Function values and callbacks](generics.md#function-values-and-callbacks)), so reading `io` would let `xs->sort_by(fn(a: u32, b: u32) bool { … stdout::print(…, io) … })` do I/O through `less(a, b)`, a call with no `io`. The function that calls it hands it the capability as a parameter, as `fn(Line, std::Io)`, or the loop is written in place. No anonymous function runs on another task: a task is a `spawn` line, whose arguments show its `io`.
- **No `io` among a call's arguments means no real I/O**, however deep its callees go. A simulation can be made or reached through a `testing::World`, but it can't reach the real OS. The exceptions: cleanup releases resources it owns, a development build allows `debug_print`, and a `c::` call does whatever that C function does.
- **A capability is a handle, and what it reaches is the world outside its value.** The handle's own value never changes, so `let` and a read-only borrow keep their meaning for it with no exception, and it is always taken read-only (`io: mut std::Io` doesn't compile). One `io` is therefore shared by every call and every task. What I/O changes is the world: the disk, the streams, the clock, and in a simulated world its files and captured output, which `std` keeps behind the handle the way the OS keeps a file behind a descriptor. `io` among a call's arguments is the mark that the world may change, as `->` marks a changed value. Nothing comes out of the world as a view: `sim.stdout()` returns a copy. State that is a value's own, such as a seeded generator's, changes through `var` and `->`.
- **A task can't outlive the capability it runs on, and the compiler checks this.** A `taskgroup` block's header names its capability, and a capability passed on a `spawn` line stays borrowed until the block's `}`, so it is declared outside the block ([Concurrency](concurrency.md)). Nothing is counted at run time. A time limit for each task is written inside the function the task runs; `spawn fetch(url, client, io.within(d))` doesn't compile (`spawn-capability`).
- **Another language's spelling of a job is an error whose fix is the Kova way.** This holds throughout `std`: `println`, `fs::read`, `path.join`, `time.Now()`, `exec.Command`, `os.Exit`, `bufio.NewWriter` and others each compile to an error that gives the call to write.

```rust
fn main(io: std::Io) !std::IoError {
    try run(io)  // compute code derives `let cpu = io.cpu()` where it needs one
}
```

Time and randomness:

- **Time comes through `io`, and randomness is not a capability of its own.** `time::now(io)` gives a `std::Timestamp`, `time::monotonic(io)` a `std::Instant` ([Clocks](#clocks)), and `time::sleep(d, io)` waits. A clock or random capability beside `io` would be one more parameter to pass, for a world `io` already reaches. A simulated `Io` gives fake time and seeded randomness, so tests are reproducible.
- **One module, `std::random`, has two paths: draw through `io` where prediction would break security or fairness, and otherwise use a generator the caller owns, started from a visible seed.** There is no ambient predictable source. The type's name, `PredictableGenerator`, is both what a simulation wants and a warning to anyone writing a token. The secure calls hold no state: the platform owns the generator, its reseeding and its behaviour across forks.

  ```
  random::fill(mut buf, io)                      random::PredictableGenerator.new(seed: u64)
  random::below(n, io) T                         rng->below(n) T
  random::seed(io) u64                           rng->next_u64() u64
  random::token(io) String                       rng->next_f32() f32, rng->next_f64() f64
                                                 rng->shuffle(mut xs), rng->choose(xs) ?T in xs
  ```

  - `fill` fills the whole slice or panics. There is no weaker fallback.
  - `below(n)` draws uniformly from `[0, n)`, with no modulo bias, and returns `n`'s type. If `n <= 0` it panics.
  - `token` is 128 random bits as 32 lowercase hex characters: opaque text, not a key or a UUID. A fixed length or format is `fill` plus an encoder.
  - `seed` is a draw for replaying a predictable stream, not a secret.
  - A predictable stream replays only for the same seed, the same calls, the same toolchain and the same target: the algorithm may change.
  - A simulated world substitutes seeded bytes for every draw, TLS keys and `crypto::Secret.random` included. Simulated credentials have the same types as real ones: they must never reach production.
- **Tasks never share a generator.** Each task gets its own seed, drawn by its parent and passed on the `spawn` line, as in `pages->push(try spawn fetch(url, rng->next_u64(), io))`. So one seed gives the same numbers on every run, whatever order the tasks run in. A generator in a `std::Mutex` would give each task numbers that depend on which task ran first.

`main`:

- **A program starts at `main` in its root module, and `main` declares only what it uses.** It may take `args: []String` and `io: std::Io`, in that order: `fn main()`, `fn main(io: std::Io)`, `fn main(args: []String, io: std::Io)`. `args` is the command line, program name first. `main` takes no `cpu`, since `io` is the one root and compute code derives `cpu` from it. A parameter `main` never reads is `unused-parameter`, so each program has exactly one clean form. A fixed `main(args, io)` would warn in every program that doesn't use both.
- **`main` returns nothing, a `u8`, `!E` or `u8!E`.** Returning ends the program with status 0, or with the `u8` returned. A returned error is printed to standard error as `${err}` writes it, followed by a newline, and the status is 1. Nothing else is added, so the error type's own `format` decides what the user reads. There is no `exit` function, which would skip every drop.
- **Start-up's `io` is the program's one runtime, and that is a language rule, not a setting.** A real `io` runs I/O tasks on epoll workers or native threads, and its `cpu` runs compute tasks bounded by `cpu.parallelism()`. So a function that takes `io` or `cpu` behaves the same under every real run, whatever its caller did. The program picks no pool size and builds no event loop ([Concurrency](concurrency.md)).
- **An environment variable is read with `env::get(name, io) ?String`, and the whole environment with `env::all(io)`**, a `Map<String, String>`. A program never changes its own environment (there is no `setenv`). A child's environment is a list of changes to this one ([Processes](#processes)).

Printing:

- **Printing is named after its stream.** `stdout::print(text, io) !std::IoError` writes to standard output, and `stderr::print(text, io)` writes to standard error and returns nothing. Each is the one function of its module. `stderr::print` can't fail: it is best effort, since a program has nowhere to report that standard error is gone. C, Go, Zig, Rust, Python and Node all call the streams `stdout` and `stderr`, and so does `fs::FileWriter.stdout(io)`, so one set of words covers both.
- **There is no `println`, `fprint` or `printf`.** A newline is `\n` in the text ("No shorthand", as in Zig). Interpolation formats, the call names the destination, and a file is written with `f->write(text, io)`.
- **Neither print is buffered.** Each print is one attempt to write the whole text, resumed after a short write and waiting for room through its `io`. A stop ends that wait, but bytes already written stay written.
- **A standard stream is a file too.** `fs::FileReader.stdin(io)`, `fs::FileWriter.stdout(io)` and `fs::FileWriter.stderr(io)` give one, made by a function on its type as every value is ([Control flow](control-flow.md)). A buffered reader or writer takes one as it takes any file. Dropping one leaves the stream open. What `stdout::print` writes comes before anything a buffered writer on standard output still holds.
- **On Linux and macOS, a program tries to reserve the numbers of standard streams closed at launch.** Otherwise a print could reach a file another task is opening. Reading missing input or writing missing output still fails with `EBADF`. A child that inherits the stream gets it closed. Start-up uses `/dev/null` or, without it, one end of a pipe. If neither works, the program runs without that protection. A library leaves its host's streams alone. To keep a number reserved, C code should redirect the stream rather than close it.
- **A failed write is a `std::IoError`: an enum of the kinds of failure, with `==`, holding no path and no OS error number.** It is the error type of every I/O call (files, the network, processes, TLS), so a function that opens a file, reads it and prints uses `try` on each line and wraps nothing. The caller adds the path, as any context is written out ([Errors](errors.md)). So `main` with standard output on `/dev/full` returns the error, which start-up prints with status 1. A failed print is not a panic.
- **Standard output closed by its reader ends the program by `SIGPIPE`**, as Go's does, so `prog | head` sees status 141 and nothing on standard error. `stderr::print` ignores `EPIPE`. A child the program starts, by `std::process` or by C, gets `SIGPIPE` as the program got it at launch, the default unless it was ignored then, so `yes | head` run from a program ends as from a shell. A library leaves signal policy to its host. Windows has no signals: the program ends there too, saying nothing, with the exit code `0xC000014B`, Windows' own for a broken pipe.
- **Output that has no `io`, such as a panic message or a `debug_print` line, is best effort.** A full pipe gets one second overall, including the first attempt, then the rest is dropped without changing the exit status. On Windows a write can wait indefinitely: only a panic starts a thread to enforce the limit, and even that thread may not run, for example in `DllMain` or when memory runs out.

Files:

- **A stop can end a wait to open a file for reading, writing or random access**, even a FIFO whose other end nobody has opened. On the real OS a helper owns the path and the result while the caller waits on its stop, as for a host name lookup, unless Linux [opens a cached file on the calling thread](concurrency.md). In that case a stop is checked again when the system call returns; otherwise a stop returns `Cancelled` or `TimedOut` at once, without undoing a system call already started. Even after that return, `fs::FileWriter.open` may still create the file or, with `IfExists.Truncate`, empty it, and `fs::RandomAccessFile.open` with `IfMissing.Create` may still create it. The same applies to `open_mode`. Each abandoned open occupies one helper thread until the call returns, possibly forever; the helper closes any descriptor it gets. A library [joins its threads before returning to C](c-abi.md), so an abandoned call can still delay that return.
- **A file is opened for one direction, and the direction is its type.** `fs::FileReader.open(path, io)` opens a file to read and `fs::FileWriter.open(path, if_exists, io)` one to write. So a signature that takes a file says what the function does with it (`out: mut fs::FileWriter`), and a write to a file opened to read doesn't compile.
- **What a `FileWriter` does with a file already there is an `fs::IfExists`, an enum of intents rather than flags.** Each variant is a combination that means something, and the call reads as what happens to an existing file. There is no `Create`, which says neither emptied nor refused. A new file gets the OS's default permissions, or the ones `open_mode` is given (below).

  | `fs::IfExists` | A missing file | An existing file |
  |---|---|---|
  | `Truncate` | created | emptied when it is opened |
  | `Append` | created | kept; every write goes to its end |
  | `Fail` | created | the open fails with `AlreadyExists` |

- **`fs::` functions take a path and act on names; a file's functions act on contents; `open` is the only step from a name to contents.** So there is no `fs::read(path, io)` or `fs::write(path, bytes, io)`: each would be `open` plus one call, a shorthand that prevents no mistake.
- **`from->read_all(limit, io)` returns the rest of the file as a `String`**, which may hold any bytes ([Strings and slicing](strings.md)). Past `limit` bytes it fails with `TooLarge` and returns nothing, never a prefix. A file, standard input or a pipe is no more bounded than a network peer, and one signature serves every whole read, `http::Body`'s too.
- **`to->write(bytes, io)` takes a `[]u8` and writes all of it, or returns an error.** There is no count of bytes written, so there is none to forget.
- **`from->read(mut buf, io)` returns the piece of `buf` it filled: `?[]u8!std::IoError in buf`**, at least one byte from `buf`'s start, or null at the end. A count could be logged and then all of `buf` written, stale tail and all; the piece is exactly the bytes to use. The result can't be dropped (`#must_use`), since a dropped one means the end was missed. The view rules then stop a second read into `buf` while the piece is still in use.

  ```rust
  var buf = [4096]u8.filled(0)
  for let piece = try from->read(mut buf, io) {
      try to->write(piece, io)
  }
  ```

- **`to.sync(io)` returns once the data is on the disk.** Nothing else reports that it got there ([Cleanup](#cleanup)).
- **Every file function fails with `std::IoError`. There is no `fs::Error`.** `std::IoError` gains the kinds a path fails by (`NotFound`, `PermissionDenied`, `AlreadyExists`, `IsDir`, `NotDir`, `NotEmpty`), plus `UnexpectedEof` for an operation promised bytes the stream didn't have. A path fails where it is opened: opening a directory to read fails at the open with `IsDir`, not at the first read.
- **A file read and written at offsets is an `fs::RandomAccessFile`.** It has no position: `f.read_exact_at(offset, mut buf, io)` fills `buf` or fails with `UnexpectedEof`, `f->write_at(offset, bytes, io)` writes everything or fails, and `f->set_size(n, io)` cuts or extends. It opens with `fs::IfMissing.Create` or `.Fail` and is never emptied at the open. There is no `seek`, because a position is state tasks can't share; reads borrow the file read-only, so tasks share it for reads with no mutex. It is one open, not a reader and a writer on the same path, because two opens can straddle a rename and reach two files. It is not a mode of `FileWriter`, because a sequential writer that keeps the old file leaves its old tail behind. `fs::FileReader` also has `read_exact_at`, and both file types have `stat(io)` of the open file.
- **Replacing a file whole is an `fs::Draft`.** `fs::Draft.open(path, io)` is a `std::Writer` whose bytes become the file at `path` only at `try (own draft).finish(io)`. A reader sees the old file or the new one, never part of one, and the same holds after a crash. On Windows a file that another program holds open without sharing its deletion, or runs, can't be replaced: `finish` fails with `PermissionDenied` and the old file stays; and after a power cut Windows promises less (below). `(own draft).discard()` leaves the file as it was. The compiler checks that a draft ends one way or the other ([Cleanup](#cleanup)). A draft is a type of its own rather than an `IfExists.Replace`, because a mode is a value at run time, and the compiler couldn't require `finish` for one mode alone. `finish` syncs, keeps the replaced file's mode and writes through links. `IfExists.Truncate` stays for files written as they go: a log, a device, a pipe.
- **`fs::sync_dir(path, io)` returns once the names made, renamed or removed in the directory at `path` are on the disk.** A store that writes new files, renames them and removes old ones needs it; `Draft.finish` already does it for one file replaced whole. It takes a path, not an open directory: Kova has no directory type, as no file type opens a directory, `fs::chmod` and `fs::set_mtime` take a path too, and a question about the world is a module's function. Go opens the directory and calls `f.Sync()` on it, Rust `File::open(dir)?.sync_all()`, and Zig has no call: a program syncs an open `Dir`'s handle as a `File`'s; each opens a file only to sync it, a value that exists for one call. On the real OS it opens the directory to read, syncs it as `sync` syncs a file (on macOS with `F_FULLFSYNC`, falling back to `fsync`), and closes it, so a file is `NotDir`, nothing there `NotFound`, and a directory that can't be read `PermissionDenied`. On Windows it needs the right to add to the directory, not to read it. On a simulated world, where a change is on the disk once made, it checks the path as the real one does and does nothing else.
- **What a crash keeps on the real OS**: a file's bytes once its `sync` returns, and a change to a directory's names, a name made, renamed or removed, once `sync_dir` of that directory returns, both directories for a move between them. Until then a crash may undo the change, a rename too, and a name kept keeps nothing of the file's bytes that `sync` didn't. A `rename` that replaces a file is atomic across a crash on ext4, XFS, btrfs and APFS: the name is left on the old file or the new one, never on neither, and on the new one whole only if it was synced before the rename. `Draft.finish` does all three for one file: it syncs the bytes, renames them over the name and syncs the directory. So a store's recipe is write, `sync`, `rename`, `sync_dir`. Windows documents only the first of these, that a file's bytes are kept once its `sync` returns, by `FlushFileBuffers`. `sync_dir` makes the same call on the directory, on which NTFS writes out its journal, but no text of Microsoft's promises that a name is then kept through a power cut, or that a rename is whole after one. The recipe is the same there, and is the most a program can ask for.
- **What a call makes gets the OS's default permissions, `0o666` for a file and `0o777` for a directory less the umask, or the mode its `_mode` form is given**: `fs::FileWriter.open_mode(path, if_exists, 0o644, io)`, `fs::RandomAccessFile.open_mode(path, if_missing, mode, io)`, `fs::Draft.open_mode(path, mode, io)`, `fs::Lock.open_mode(path, mode, io)` and `fs::mkdir_mode(path, 0o755, io)`. Leaving the permissions to the umask, the user's choice, and putting a ceiling on them are two jobs: most programs do the first, and one that shares a machine and must not make a group-writable file whatever the user's umask says so on the line that makes it, where a `chmod` after the open would cost a stat and a call at every such place and leave the file a moment at the wider mode. Kova has no default or optional arguments, so a mode taken as an option with a default, as Rust's `OpenOptions::mode`, Python's `mode=` and Zig's `.permissions` take it, has no equivalent; of the two shapes left, a mode on every call that makes something says nothing for the many programs that leave the permissions to the umask, so the mode is a form of its own. Go splits the same way where it can, `os.Create` beside `os.OpenFile`, and `std` gives a rarer variant a function of its own elsewhere too (`remove_tree`, `Draft.open_private`, `lstat`). The mode is the nine permission bits, written in octal as `fs::chmod`'s, and is applied as `open(2)` and `mkdir(2)` apply theirs: less the umask, so `0o644` gives `0o644` under a umask of `0o002` and `0o600` under `0o077`, and only to what the call makes. A file already there keeps its mode, a draft that replaces a file takes that file's at `finish`, and `mkdir_mode` gives the mode to every directory it makes, the missing ones above too, as Go's `MkdirAll` does, and leaves those already there alone. A mode past `0o777` panics, as `chmod`'s does. Windows has no umask and no permission bits but lists of who may do what, which a file takes from its folder. There a mode is still a ceiling, of which three things count: what others, the group's bits and everyone's both, may do; and whether anyone may write. Without the bit to read for others, only this user may open the file, with administrators and the system able to take it; without the one to write, it takes its folder's list less others' right to write or remove it; with both, as with the default, it takes its folder's, as any program's file does. With no bit to write at all the file is read-only. `fs::chmod` applies the same rules, and those of a directory to all that is in it too, since Windows lets whoever may open a file do so by its path, whatever the folder's list says. For the same reason a file that is moved, whose list goes with it, is as open or closed as where it was made. `stat` gives back only the last: `0o666` or `0o444`, and `0o777` for a directory.
- **A secret's file is `fs::Draft.open_private(path, io)`.** The file is `0o600` from its first byte and stays so whatever the file it replaces had and whatever the umask, and a link at `path` is replaced rather than written through. A `chmod` after the open would leave a moment in which another user opens the file and keeps the descriptor. `Draft.open_mode(path, 0o600, io)` doesn't do this job: a file it replaces keeps its wider mode, and it writes through a link. On Windows only this user may open it, from its first byte, though `stat` says `0o666`; on a disk that keeps no such rules, FAT or exFAT, the call fails with `Other`, as does `fs::mkdtemp` and any open of a new file with a mode that keeps others from reading.

Paths:

- **A path is a `String`, and `std::path`'s functions read it; there is no path type.** A path type would be converted at every boundary: `args`, `env::get`, a tool's output, every literal given to `open`. It is the second string type [Strings and slicing](strings.md) rejects for OS strings. Its one gain, a clean form for `==` and map keys, is what `path::clean` gives.
- **A function is in `path::` only when its answer depends on what a path means**: names between `/`, `.` and `..`, the root. Every `path::` function is lexical. It takes no `io` and never reads the disk, and `..` takes off the name before it. What `..` means on the disk, through a link, is `fs::realpath`'s job. On Windows `std` takes `..` off as text before the system sees a path, so there `fs::` and `path::` agree, and a link's own parent is reached through its `fs::realpath`.
- **A program writes `/` on every target, and what `std` builds has `/`. On Windows `path::` reads `\` as a separator too.** Text from a user or another program has it, and a check that didn't see it would be wrong where it matters: `within("a/..\\..\\x", "a")` would be true, and the system would then leave `a`.
  - The roots on Windows are a drive's, `C:/`, a share's, `//server/share/`, a device's, `//?/C:/`, and `/`, on the working directory's drive. `/x` is absolute, as in Node and unlike in Go, Rust and Python: it names one file for as long as the program runs, since there is no `chdir`. `C:x`, relative to a directory kept for each drive, isn't absolute, and no file opens by it.
  - A relative path never changes the root it is put under, by `..` or by a name that looks like a root: `resolve("../../x", "//server/share")` is `//server/share/x`, and `clean("a/../C:/x")` is `./C:/x`. Go does the same since its `Clean` made a drive of a name (CVE-2022-41722). A root that isn't whole, `//server` alone, is read as `/server`, or a name put after it would choose the share.
  - `within` compares whole names after cleaning both paths by Kova's rules. On Windows it also rejects ambiguous roots like `///x/y` and device paths with `..` like `//?/C:/../x`. That doesn't guarantee another program or a C library will read a path the same way. Windows calls can drop trailing dots and spaces or open the null device for `sub/NUL` even though `within("sub/NUL", "sub")` is true (see [reserved names in `std::path`](../lib/std/path/path.kova)).
  - Interpolation has one trap: `"${dir}/a/b"` with `dir` as `/` is `//a/b`, a share. `path::resolve("a/b", dir)` has no such case.
  - Names compare by bytes, though Windows ignores case for most. Which letters it takes for one is the file system's own table, and a directory can be set to tell them apart, so a comparison without case could call inside what is outside. `within` is therefore never true for such a pair, and a false isn't proof of outside: that takes `fs::realpath`, which gives the case on the disk. The unsafe direction is then a check that keeps a path out of a directory, which must ask `fs::realpath` on both. Only a drive's letter is made upper case.
- **No `path::` function returns an empty path**: the directory of `notes.md` is `.`, so `"${dir}/x"` never becomes `/x`.
- **A path is built by interpolation, as in `"${root}/tasks/${id}.md"`. There is no `path::join`.** The interpolation reads as the path it makes. Each language's `join` also does a second job: Go's cleans, so `Join("a", "../b")` is `b`, and Python's and Rust's drop the base when the second part is absolute. Resolving a part that may be absolute is `path::resolve(p, dir)`'s job.
- **The path comes first, then the directory it is measured against**: `path::within(p, dir)`, `path::relative(p, dir)`, `path::resolve(p, dir)`. `within` compares whole names of the clean forms, so `within("src2", "src")` is false. Because `within` is lexical, keeping a path from outside inside a directory means comparing the `fs::realpath` of both.
- **An extension is what follows the last `.` of the base name, without the dot, and is never empty.** A leading dot marks a hidden file, so `.bashrc` has no extension, and `path::extension(p) == ".md"` never matches and doesn't compile. A stem is `path::basename(path::trim_extension(p))`, so there is no `stem` and no `with_extension`.
- **`for d in path::ancestors(p)` walks from `p` up to `/` or `.`**, or on Windows to a root such as `C:/`, for finding a marker file above a directory.
- **`path::matches(pattern, name) bool!path::PatternError` matches a glob against the whole name as written.** It neither cleans the path nor reads the disk. Pass `path::basename(p)` to match only the last component, as in a tool's `--exclude PATTERN`.
  - Like Go's `path.Match`, `*` matches zero or more non-`/` characters and `?` exactly one non-`/` UTF-8 code point. `**` is no different from `*`, and a leading dot is ordinary. A nonempty `[…]` matches one code point, including `/` if the class admits it. Ranges are inclusive in code point order (`[z-a]` matches nothing); only an initial `^` negates (`!` is literal). `\` quotes the next character, including `-` or `]` inside a class. Other literals match bytes exactly. This is so on Windows too, where Go's `filepath.Match` drops quoting: a pattern in a configuration file means one thing everywhere. The name is matched as written, so a Windows path is given as `path::clean(p)`, with `/`.
  - A malformed pattern is `PatternError.BadPattern` even if an earlier term does not match, like Go's `ErrBadPattern`. A class must close, escape literal `-` and `]`, and have valid UTF-8 endpoints. In a name, a broken byte reads as one U+FFFD for `?` and classes, as in Go.
  - As in Go, a star commits to the first match of a nonfinal chunk up to the next star; the last chunk must reach the end of the name. Thus `*[^a]*` does not match `b/`: the class matches `b`, then the last star cannot take `/`. This bounds work by the product of the pattern length and one plus the name length, without enumerating how multiple stars could divide up a name. Unlike Go's byte-by-byte retries, a star retries only after a whole decoded character, so `*??` does not match a single `€`.
- **`fs::cwd(io)` is the working directory as the user reached it**: `$PWD` where it names the same directory as `.`, else the OS's `getcwd`. Windows keeps no `$PWD`, and its own answer is the path the user went by. Go's `Getwd` does the same. A user in a directory reached through a link types names through the link, and a tool that walks up from there must see the link too. An absolute path is `path::resolve(p, try fs::cwd(io))`.
- **There is no `chdir`.** The working directory belongs to the world, set by whoever started the program, and changing it would change, at a distance, what every relative path in every task means. A child process gets its directory where it is started ([Processes](#processes)).
- **A simulated world's working directory is `/work`, not `/`**, so a test catches a program that mixes up `a.txt` and `/a.txt`.

Names on the disk. Five rules give every answer:

- **The names are POSIX's**: `stat`, `lstat`, `readdir`, `mkdir`, `mkdtemp`, `rename`, `symlink`, `readlink`, `realpath`, `chmod`. Each keeps POSIX's meaning, made total where the rules below say so. Windows adds refusals that POSIX hasn't, each `PermissionDenied`: a file that another program holds open without sharing its deletion, or runs, can't be replaced, renamed or removed, and a directory can't be renamed while anything in it is open. On FAT and exFAT that holds of a file anyone has open.
- **A function on names promises the state it leaves, and finding that state already there counts as success.** After `fs::mkdir(p, io)`, `p` is a directory. After `fs::remove(p, io)`, nothing is at `p`. After `fs::symlink(target, p, io)`, `p` links to `target`. On Windows only a user with the right to may make a link, an administrator or anyone where Developer Mode is on; for others `fs::symlink` is `PermissionDenied`. No program has to test for `NotFound` or `AlreadyExists` around them.
- **A question about a path returns null where nothing is there; an action that needs something there fails with `NotFound`.** `stat`, `lstat`, `readdir`, `readlink` and `realpath` return null, and `same_file` returns false. So "is something there" is `try fs::stat(p, io) != null`, "is a name there, a link to nothing too" is `try fs::lstat(p, io) != null`, and a refused permission stays an error, where Python's `exists` reads it as absent. There is no `exists`.
- **Every call follows links, except the ones about a link**: `remove`, `rename`, `symlink`, `readlink` and `lstat` act on the link itself, and `readdir` reports each entry's own kind, links included.
- **A resource is made by `open` on its type (`fs::Lock.open`, `fs::Draft.open`); a question about the world is a module's function.**

What follows from them:

- **`fs::mkdir(p, io)` makes `p` and every missing directory above it, and there is no strict form.** Every language has this form (`mkdir -p`, Python's `makedirs`, Rust's `create_dir_all`), and most programs want it. C's failures protect nothing. An existing directory loses nothing. Clobbering is done by a file written into it, which `IfExists.Fail` refuses. Claiming a name only one process gets is `fs::Lock`'s or `fs::mkdtemp`'s job, or a file opened with `IfExists.Fail`, as `O_EXCL` does.
- **`fs::remove(p, io)` removes a file, a link or an empty directory; `fs::remove_tree(p, io)` removes everything under `p`, never through a link.** Removing a tree can't be undone, so it gets a verb of its own at the call. A path whose clean form is `/`, `.`, `..` or on Windows the root of a drive or a share makes `remove_tree` panic: that is a bug, such as an empty variable before a `/`, never input to honour.
- **`fs::rename` is POSIX's; `fs::symlink(target, p, io)` puts the target first, as `ln -s` does; `fs::chmod(p, mode, io)` sets the nine permission bits, written in octal (`0o644`).** On Windows `chmod` keeps less of them (above). A decimal mode past `0o777`, as `644`, panics on every run, so it is an error, whose fix is `0o644` where the digits read as octal are a mode. One at or below `0o777` is the mode it is: `420` is `0o644`, as Node's `fs.chmod(p, 420)` writes it and a `stat` record saved as JSON holds it, and compiles ([Tooling](tooling.md#tooling)).
- **`fs::lstat(p, io)` is `fs::stat` of the name itself: a link at the last name is given, as `Kind.Symlink`, not followed.** A link before the last name is followed, and so is one a `/` follows, as with POSIX's `lstat`. A link's own mode, size and modification time can be had no other way, and a program that copies, archives, syncs or lists a tree needs them. Without it, two everyday questions are also easy to get wrong with no sign: whether a name is there, where `fs::stat(p, io) != null` says no for a link to nothing and the program goes on to write through it; and whether a directory is a directory and not a link to one, which takes `readlink` and `stat` read together. C, Go, Rust, Python and Zig all give it. It reports what is there when it asks, not what a later act meets: an act that must not go through a link refuses one itself, as `IfExists.Fail` refuses any name already there, a link to nothing too, and `remove_tree` never follows one. The cost is a second function on names beside `stat`. Whether it is a function of its own or an argument of `stat` is an [open question](#open-questions).
- **`fs::mkdtemp(io)` makes a new `0o700` directory with a random name and returns its path. The program removes it.** Nothing removes it on a drop, because removing a tree is I/O and cleanup isn't.
- **`fs::set_mtime(p, mtime, io)` sets the modification time of what `p` names, through links, and leaves its access time as it was.** `mtime` is a `std::Timestamp`, the type `fs::Stat.mtime` gives back: a file's time is a moment on the calendar, the same on every machine, where an `std::Instant` means nothing outside its process. Programs set it to back-date a file in a test, to keep a copied or unpacked file's time (`cp -p`, `tar`, `rsync -t`) or to mark an output fresh. The access time few programs read, many file systems are mounted not to keep exactly (`noatime`, `relatime`), and `fs::Stat` doesn't give it, so a time set there couldn't be read back through `std`. It takes a path, as `chmod` does, because a directory's time is set too and no file type opens a directory. The name is Kova's word for the time, `mtime`, after `set_size` and `sim.set_now`: POSIX's `utime`, `utimes` and `utimensat` set both times, and the [naming rules](modules.md#names-calls-and-modules) keep a canonical name's meaning. Only a file's owner or the superuser sets it, whatever its permission bits, as POSIX has it for a time given. On Windows whoever may write the file's attributes does. The time stays until the next change sets the clock's, a write, a truncation or a name in a directory, on a simulated disk too. Its shape is an [open question](#open-questions).
- **Provisional: `reader.snapshot(io)` reads the opened native file's identity (device and inode), size, `atime`, `mtime` and `ctime` from one `fstat`.** Identity is separate from changing attributes: the same inode can have many names or change size and times. `atime` is the access time stored by the filesystem at its own precision. Linux `noatime` and `relatime` mounts and macOS filesystems need not advance it on each read. To record an access explicitly, `reader.touch_atime(io)` asks the OS to set it to now, preserving `mtime`; the OS may update `ctime` and may refuse the update. Both calls act on the held inode if its path is removed or replaced. They return `Other` on a simulated disk; existing `stat` and `set_mtime` are unchanged. See [the open metadata case](../tests/cases/effects/fs_open_metadata).
- **`fs::Lock.open(path, io)` waits for an exclusive lock on `path`, `flock`'s, held by a block: `hold try fs::Lock.open(path, io) { … }`** ([Memory](memory.md)). The lock lets go at the `}` and on every other way out, and the kernel releases it if the process dies. The wait is the `io`'s: `io.within(30s)` is a timeout, `io.within(0s)` a try, and a stop ends the wait. The lock is exclusive only, since a lock across processes is nearly always about one writer at a time, and it binds only programs that take it. The file stays after the lock lets go: if it were removed, a waiter could hold a lock on a name the next process no longer sees. Tasks in one process wait for each other by device and inode before calling `flock`. A helper blocked in `flock` wakes on release without polling; if the caller stopped, the helper unlocks and closes at once on acquisition. A library must join its helpers, so a stoppable lock wait there retries after sleeps of 1 ms instead. Windows has `LockFileEx` in its place, whose wait a stop can end, so there neither a helper nor a retry is needed. The lock is on one byte far past any content, since Windows would refuse others to read or write what it locks.
- **A test checks that a lock is free with `testing::expect(fs::Lock.open(p, io.within(0s)).error == null)`, and the lock is let go at once.** In a test file, a value held only for its drop that a call makes inside the argument of `testing::expect` and whose `error` the argument compares with `null`, either way (`r.error == null`, `r.error != null`), is dropped there, the one place such a value is dropped where it is made ([Memory](memory.md)); `r.error == E` of an error `E` compiles in any file, as where it passes there is no value. A test that a program let go of its lock needs only to know the lock is free now, with nothing to run under it, and an assertion's place makes the dropped lock harmless: no line after it counts on the lock being held. Anywhere else the form is `dropped-result`, and an empty `hold` stays `hold-empty`, whose fix in a test names this form.
- **A task that opens a lock it already holds fails with `TimedOut` at the `io`'s time limit, and panics where there is none.** With an `io.within(d)` anywhere on the `io`'s chain the open waits as for another task's lock and gives up at the limit, at once under `io.within(0s)`: a wait with a deadline ends, so it is no deadlock, and a try of a lock the program may already hold becomes an error it handles, as Go's common pattern, a try repeated until the context ends (`gofrs/flock`'s `TryLockContext`), gives up at the deadline on a second open of the file in one process. With no time limit nothing in the task can end the wait for itself, so it panics, as a `std::Mutex` locked twice does: a panic means a bug, and this one names the lock and the open at once, where a hang would name neither. A stop, `stop.after(d)`'s included, is no time limit, requested or not, so whether an open panics shows on its line and never depends on when another task requests a stop ([open question](#question-351-should-a-reopen-under-a-stop-alone-wait-for-the-stop-built-as-a-provisional)).
- **Provisional: `fs::Dir.open(path, io)` keeps a native directory open.** The root open follows links. `dir.open_dir(name, io)` and `dir.open_reader(name, io)` take one name relative to that inode and refuse symbolic links; the reader opens only regular files. `dir.open_lock(name, mode, io)` opens and locks the existing file or directory itself (`"."` locks the directory); `dir.create_lock(name, io)` opens or creates a regular file without truncating it and locks it exclusively. `fs::LockMode.Shared` readers may overlap; `Exclusive` conflicts with both modes, even through another name for the inode. The lock owns that open and has the same try, stop and drop rules as `Lock.open`, with the self-wait rule applying only to conflicting modes. Child names cannot contain slashes or be `".."`. These compiler-facing operations fail with `Other` on a simulated disk. On Windows a junction counts as a link, a directory's lock is kept in an empty stream of it, which FAT and exFAT lack (`Other`), and a name can hold no `\` or `:` either.
- **Provisional: open `Dir` handles list and edit their own entries, even after their path is replaced.** `dir.readdir(io)` gives a fresh byte-sorted list without `.` or `..`, with links reported as links; it does not freeze concurrent directory changes. `dir.create_file(name, io)` opens a new writer (`0o666` less the umask), and `dir.create_dir(name, io)` makes one directory (`0o777` less the umask). Both give `AlreadyExists` on any occupied name. `dir.remove_file(name, io)` unlinks a non-directory entry, not a link's target; `dir.remove_dir(name, io)` removes an empty directory and gives `NotEmpty` otherwise. Both give `NotFound` on a missing name. Names are single entries, never empty or `..`, and contain neither `/` nor NUL. Once started, a mutation reports the kernel's result even if the caller stops. See [the directory entries case](../tests/cases/effects/fs_dir_entries).
- **Provisional: `dir.create_locked_file(name, io)` opens or creates a `LockedFile` without truncating or following a link.** It takes the same exclusive inode lock as `dir.create_lock`, with the same deadline and contention rules, and releases it at scope exit. `file.stat(io)`, `file.read_exact_at(offset, mut buf, io)` and `file->write_at(offset, bytes, io)` use that locked descriptor, never a reopened name. An exact read reports `UnexpectedEof` on a short read; a write can leave a prefix on error and does not truncate. Use `create_lock` for `hold` when there are no contents to access. See [the locked file case](../tests/cases/effects/fs_locked_file).
- **Provisional: `dir.hard_link(name, dest, new_name, io)` adds an inode alias under an unoccupied name.** Each name is a single entry relative to its open native directory. It does not follow a source symlink: the new name denotes that link itself, including a dangling one. The original name remains, and moving or removing either name does not remove the other. A missing source is `NotFound`, an occupied destination is `AlreadyExists`, and a cross-filesystem refusal is `CrossDevice`. The call is not a copy or a replacement.
- **Provisional: `dir.publish(name, dest, new_name, io)` atomically moves a staged entry to an unoccupied name.** Both names are single entries relative to open native directories. Stage in a separate directory on the destination filesystem: `SameDirectory` refuses two handles to the same directory inode because macOS allows a case-only rename there even with `RENAME_EXCL`. The move uses Linux's `renameat2(RENAME_NOREPLACE)` or macOS's `renameatx_np(RENAME_EXCL)`, and on Windows its own rename, which replaces only where asked to. An unsupported filesystem returns `AtomicMoveUnavailable` rather than falling back to a separate check and move. `AlreadyExists` leaves the staged source and the destination (including a symlink) unchanged. The caller still owns the staging and any rollback. Like other name mutations the call reports the kernel's result once started.
- **Provisional: `dir.publish_replace(name, dest, new_name, io)` uses `renameat`, or on Windows its rename with POSIX's meaning, to atomically publish over a compatible destination or into a vacant name.** Same-directory staging is allowed. It does not follow either entry if it is a symlink. Missing sources give `NotFound`, nonempty destination directories give `NotEmpty` when replacing a directory, and crossing filesystems gives `CrossDevice`. Same-inode aliases and case-only renames follow the filesystem's rules; a successful rename of aliases need not remove the source. Atomic visibility is not crash durability: unlike `Draft.finish`, neither publish operation syncs or copies mode bits. See [the directory entries case](../tests/cases/effects/fs_dir_entries).
- **A directory walk is an `fs::Walk`, stepped in a `for let`**: `fs::Walk.open(root, io)`, then `walk->next(io)` returns a `?fs::WalkEntry!std::IoError` with `path`, `kind` and `depth`, and `walk->skip_children()` skips the contents of a directory. A walk is not an iterator, because an iterator can't fail and a walk can fail partway. The order is pre-order, each directory sorted, and `root` itself is not yielded. A link at `root` is followed, but links below it are reported and never followed, and each directory is opened from its parent's descriptor, so a directory swapped for a link mid-walk isn't followed either. `open` gives no walk if the root can't be opened or listed. A child directory's entry is yielded before the walk tries to open and list it. If that fails, `next` reports the error once, discards any partial listing, and resumes in walk order on the following call, omitting the failed directory's descendants. The `IoError` itself has no path; `walk.failed_path()` views the failed directory's path until the next step. Cancellation and timeout end the whole walk and have no failed path. The wait for a directory listing, even the root's, can end as a file open can: the helper keeps its own name, directory descriptor and partial listing until the disk call returns. Use `try` to stop at the first error, or report the error and keep walking. Walks are in `std` because every file tool walks, and the link and swap rules are what a hand-written walk gets wrong.
- **The simulated disk is a tree with inodes, modes and links, with one user whose permission bits are enforced.** It starts with `/work` and `/tmp`. Its umask is `0o022`, the usual one, so a new file is `0o644` and a directory `0o755`, and `open_mode` with `0o664` makes `0o644`. A file removed while open is still read through the open file, as on Linux. Its answers are Linux's, which `std` gives on every OS: macOS's calls that read a path otherwise, as one whose last name a slash follows, are mapped to them. What an OS or its file system itself decides is a platform difference that `std`'s docs name and its tests check per OS: a walk through 40 links at most on Linux and the simulated disk, 32 on macOS; a path, and a link's target, of 4,095 bytes at most on Linux, 1,023 on macOS, and any length on the simulated disk; a link's own mode, which `fs::lstat` gives, `0o777` on Linux and the simulated disk and what the umask left on macOS; a time `fs::set_mtime` sets, kept to the file system's precision, whole seconds on some, and on Linux one past its range as the end of it, and every time to the nanosecond on the simulated disk; `/tmp` a link to `/private/tmp` on macOS; names that differ only by case or Unicode composition one name on macOS's default file system, and those that differ only by case on Windows; of a mode, only whether a file may be written on Windows (above), and times there to 100 ns, from 1601 on; a draft's hidden name (below); locking between processes on NFS and CIFS subject to the server's locking rules. On the simulated disk locks contend among the world's tasks, and a wait no task can end panics as a deadlock.

```rust
// the next task number, under the board's lock
fn next_number(board: String, io: std::Io) u32!std::IoError {
    hold try fs::Lock.open("${board}/.lock", io.within(30s)) {
        let entries = try fs::readdir("${board}/tasks", io) ?? List<fs::DirEntry>.new()
        var highest: u32 = 0
        for e in entries {
            if e.kind == fs::Kind.File && !e.name.starts_with(".") {
                highest = max_number(highest, e.name)
            }
        }
        var draft = try fs::Draft.open("${board}/.next", io)
        try draft->write("${highest + 1}\n", io)
        try (own draft).finish(io)
        return highest + 1
    }
}
```

### A mapped file

`try ptr::Mmap.open(file, io)` borrows an `fs::FileReader` and maps that regular file read-only, from byte zero without moving its position. The reader may then drop. Acquisition checks the world and stop and fails with `std::IoError` if it cannot map the file; there is no fallback copy. An empty file gives an empty view without an OS mapping. The mapping reserves address space, not a file-sized buffer. Check `file.stat(io)` first for a size policy; a decoder still checks its own limits.

`ptr::` marks a promise Kova cannot check: from entry until failure or drop, **nobody changes the contents or length**, including through another descriptor, hard link, process or writable mapping. On Linux and macOS removing the name or renaming a different file over it is fine. A private, read-only mapping does not freeze the file. Even a same-size rewrite can change a field after validation; truncation can cause `SIGBUS` on an in-bounds load, but on Windows is refused, with `PermissionDenied`, while the file is mapped. Breaking the promise is a programming error, not a specified panic or `IoError`.

`io` authorizes acquisition. `m.bytes()` [borrows the mapping](memory.md#raw-pointers) without another file operation. Even for an unchanged file, a later load can wait for a page or fail fatally on a storage error. No stop or deadline interrupts it. Use `read_exact_at` for a range with errors at the call, or `read_all` for bytes independent of later changes. Neither makes a read atomic against concurrent writes. A simulated world can copy the bytes and diagnose writes to the mapped file by identity, not name.

### Clocks

- **There are two clocks with two types, and no hidden state.** `std::Instant` is a reading of the monotonic clock, which counts steadily from an arbitrary start and means nothing outside its process. `std::Timestamp` is a moment in UTC, the same on every machine. Mixing the two doesn't compile. The calendar clock jumps (clock sync, a suspend, a user, a leap second), so a span measured on it can be wrong or negative, while a monotonic reading saved or compared with another process's is meaningless. Python, JS, Java, C#, Rust, Zig and C split the two as well.
- **`time::now(io)` is the time on the calendar, and `time::monotonic(io)` is for measuring.** A bare `now` means the calendar's time in Go, Python, JS, Java and C#, and that is how a reader takes it. Every wait and limit (`time::sleep`, `io.within`, `stop.after`) runs on the monotonic clock, so a jump never stretches or cuts a timeout. `time::now(io) - start` compiles: it is the span on the calendar clock, which jumps by whatever the clock was set by inside it, and its doc says so.
- **A span of time is a `std::Duration`, never a bare number.** Plain data, a signed 64-bit count of nanoseconds (about ±292 years), written as a literal with its unit: `250ms`, `5s`, `2min`, `1h`, `10us`, `100ns` ([Expressions](expressions.md)). No `std` function takes a number for a time, so seconds can't be passed where milliseconds were meant. A computed span is a count times a unit, `i64(retry) * 100ms`, and a count is read back by dividing, `elapsed / 1ms`: one way in and one way out, no function per unit. Signed, because spans subtract: `budget - elapsed` on an unsigned count would panic only when the clocks land one way. A span of zero or less given to `time::sleep`, `io.within` or `stop.after` happens at once. A span formats as the literal that makes it, in the largest unit that holds it whole (`1500ms`, `90s`), so a failed test's value pastes back as the expected one.
- **`std` declares the operators that running programs use on spans and points.** The [declaration rules](expressions.md#declared-arithmetic-operators) let spans read as arithmetic without losing their unit, and let a difference of points be a span. With `D` for `Duration`, `D + D`, `D - D`, `-D`, `D * i64` (also `i64 * D`) and `D / i64` give a `D`; `D / D` gives an `i64`. Each point type `P` declares `P - P` giving `D`, and `P + D` and `P - D` giving `P`. All three types support `==`, `<` and `hash`; assignment forms follow their arithmetic result types, and arithmetic past the range panics. `d + 5`, `d * d`, mixed point types and sums of points don't compile.
- **Fractional scaling of a span is `d.scaled(k)` for `k: f64`, not `d * k`.** `Duration` has one scalar type for `*`, so `d * 2` has a single type for its literal; `d.scaled(1.5)` names the distinct operation. It converts the nanosecond count to `f64` (which can round large counts), multiplies it by `k`, then truncates toward zero; a non-finite or out-of-range product panics.
- **A constant folds built-in operators and the six arithmetic operations on `Duration`, the only declared type with literals.** The compiler folds those operations without running the declarations, as in `2 * REQUEST_LIMIT + 2s` or `usize(LIMIT / 1s)`. `Instant` and `Timestamp` have no constants. Using any other declared operator in a constant is an error, because [a constant never calls a function](modules.md#names-calls-and-modules): instead of `const GRAVITY: Vec3 = -9.81 * UP`, write `const GRAVITY: Vec3 = Vec3{ x: 0.0, y: -9.81, z: 0.0 }`.
- **A `std::Timestamp` is POSIX time from `0000-01-01T00:00:00Z` to `9999-12-31T23:59:59.999999999Z`.** It is UTC with no leap seconds, stored as `i64` seconds plus nanoseconds (16 bytes, as `timespec`). The range is RFC 3339's four-digit years, so every timestamp has a text form and calendar fields. It covers RFC 5280's "no expiry" `99991231235959Z` and Go's zero time, where an `i64` of nanoseconds would end in 2262. A file time outside the range reads as the nearest end.
- **A function of `time` reads the world, and a type's function converts a value.** `time::now`, `time::monotonic` and `time::sleep` take `io`. `std::Timestamp.parse(text)`, `std::Timestamp.from_unix_seconds(n)`, `t.unix_seconds()` and `time::DateTime.from(t, offset)` don't. Unix seconds get a function each way rather than `UNIX_EPOCH + i64(n) * 1s`, because a `Duration` ends 292 years out, which is short of the range.
- **A timestamp has one text form, RFC 3339 in UTC** (`2026-11-20T03:38:16Z`), with the shortest fraction that reads back exactly. So a failed test's value pastes straight into `std::Timestamp.parse("…")`. Any other layout is an interpolation of calendar fields, `"${dt.year:04}-${dt.month:02}-${dt.day:02}"`. There is no layout language (strftime's `%Y`, Go's `2006-01-02`), which would be a second way to build text that `${}` already builds. A protocol's own date format belongs to its module.
- **The calendar is a value at an explicit offset.** A timestamp has no year: `time::DateTime.from(t, offset)` gives the fields at that offset from UTC, `0s` for UTC itself, so the zone is written on the line. Python's naive `datetime` and JS's `getHours()` read the machine's zone without showing it. `time::DateTime`'s fields are `pub`, so a literal names each one and a month and a day can't trade places. The month is a number and the weekday an enum, counted from Monday as ISO 8601 does. `dt.timestamp()` returns null for a date that doesn't exist (30 February) rather than rolling it onto another one.
- **A time zone gives the offset at a timestamp** (planned). `time::local_zone(io)` is the machine's zone, a named zone is loaded as Go's `time.LoadLocation` loads one, and `zone.offset(t)` gives the offset for `time::DateTime.from(t, offset)`. A zone adds no second calendar conversion.
- **There is no day unit for spans: `24h`, not `1d`.** A calendar day is 23 or 25 hours across a daylight-saving change.
- **The simulated `Io`'s fake clock drives every limit**, so a test of a timeout is deterministic. The clock moves only when every task waits and one waits on a time; computing, printing and files take no time, as in Go's `testing/synctest`, so times in a test are exact.
- **On a simulated world, `time::monotonic` starts at 0 and `time::now` at a fixed `2026-01-01T00:00:00Z`, and a wait moves both together.** `sim.set_now(t)` sets the calendar clock alone, as a clock sync does, so a test can reach an expired certificate, an old file or a clock set back.

```rust
fn age(then: std::Timestamp, now: std::Timestamp) String {
    let d = now - then
    if d < 1h {
        return "${d / 1min}m"
    }
    if d < 48h {
        return "${d / 1h}h"
    }
    return "${d / 24h}d"
}

fn since_flag(now: std::Timestamp) String {
    return "--since=@${(now - 24h).unix_seconds()}"
}
```

### Streams

- **A stream is anything that reads or writes bytes through `io`, and two interfaces in `std`'s root describe one**, as Go's `io.Reader` and `io.Writer` do. `std::Reader`'s `read(mut buf, io)` returns the piece it filled; `std::Writer`'s `write(bytes, io)` writes all of `bytes` or fails. Files, sockets, TLS connections, terminals, the buffered types and a program's own types implement them, so a function over any stream takes `input: mut std::Reader` or `out: mut std::Writer`, and a test plugs in its own.
- **Bytes in memory need an explicit stream.** `stream::MemoryReader.from_string(own text)` and `.from_list(own bytes)` take their input without copying it. Each read fills as much of the nonempty buffer as it can, then returns null on every read at the end. A `String` isn't a writer: `csv::Writer<String>.new("file.csv", ',')` would look like writing a file but append to its name instead.
- **`stream::MemoryWriter.new(limit)` bounds the bytes held at once**, since even quoting a row can make the output larger than the input. A write that won't fit returns `TooLarge` and appends nothing. `out->take_bytes()` gives the `List<u8>` without copying and leaves the writer empty with the same limit. Both streams check for `Cancelled` or `TimedOut` before moving any bytes, even at the end or on an empty write. None of these errors sticks.
- **`stream::read_exact(mut from, mut buf, io)` fills all of `buf` through any `std::Reader` and returns it as a view, `?[]u8!std::IoError in buf`.** An empty buffer succeeds without reading. Otherwise, end before the first byte returns null, so a frame loop can end normally; end after a partial fill is `UnexpectedEof`. Other read errors pass through, and any bytes already read stay in `buf` and are consumed. Go's `io.ReadFull` makes the same distinction with `io.EOF` and `io.ErrUnexpectedEOF`; Rust's `Read::read_exact` gives `UnexpectedEof` in both cases. A positional `read_exact_at` still requires every byte at the requested offset, even if none was read.
- **A buffered type owns the stream it wraps: `std::BufferedReader<R>.new(stream)`, `std::BufferedWriter<W>.new(stream)`.** Neither takes a size argument. Because it owns the stream, a struct can hold one with no borrow, and nothing writes past the buffer meanwhile. Buffering is a separate type, not a buffer inside every stream (as in C or Zig 0.15), and there is one buffered type for every stream rather than one per stream module.
- **On the first line refill a reader without storage asks for the line limit plus a newline, clamped to 128 bytes through 4 KiB; if a smaller buffer fills, the next refill asks for the rest of that 4 KiB block.** This keeps idle connections small without reading a file a few lines at a time. From there full reads double read-ahead up to 64 KiB, stopping at the line limit plus a newline. A single long line or the bytes saved from an interrupted `read_all` can need more. The reader keeps its space: the stream needs a destination while it waits, and freeing it between lines would make every short exchange allocate again. The HTTP server starts with 4 KiB and reuses the room it has while waiting for the next request, so successive uploads don't grow the buffer just because their bodies filled it.
- **A writer starts at 4 KiB.** A write at least as large as the current buffer goes straight through after pending bytes. A smaller write that won't fit flushes the pending bytes, then doubles the buffer up to 64 KiB. A loop of small writes makes fewer system calls this way. Neither a direct write nor an explicit `flush` grows the buffer. A writer around an HTTP response stream ends with that reply, so the connection keeps no write buffer between requests. `discard` can lose up to 64 KiB; after a failure some of those bytes may already have reached the stream.
- **`input->read_line(longest, io)` returns the next line without its `\n` (or `\r\n`), or null at the end.** A line longer than `longest` is `LineTooLong`. A limit is required, since a peer that never sends a newline would otherwise fill memory. It is given at the call that fails with it, not at `new`, where a number beside the stream reads as a buffer size.
- **A line is a view into the reader's buffer, not a copy**, so reading lines allocates nothing per line, as with C's `getline` and Go's `Scanner`. A line kept past the next read is copied with `.clone()`. Using one after that read doesn't compile. Measured, the copy was 56% of the cost of reading a 40-byte line.
- **A buffered reader is a `std::Reader` too.** `read` returns its buffered bytes first, then reads the stream, so a protocol of lines followed by bytes (an HTTP head and body) reads both through one reader. Its `read_all(limit, io)` counts the buffered bytes as part of the limit.
- **A buffered reader's failure sticks, but a stopped `io` doesn't.** Once a read fails, or a line is too long, every later read returns the same error, as with Go's `Scanner`. `Cancelled` and `TimedOut` describe the `io`, not the stream, so unread bytes stay in the reader for the next call.
- **`out->flush(io)` writes out what the buffer holds and keeps the writer.** Call it before waiting for a peer to answer a prompt or reply. A buffered writer ends with `(own out).finish(io)`, which writes what it holds, or with `(own out).discard()`, which drops it. Each gives the stream back, and the compiler checks that the writer ends ([Cleanup](#cleanup)). To sync a file under a writer, call `let file = try (own out).finish(io)` and then `try file.sync(io)`. The stream can't be reached while the writer holds bytes, so a sync can't come before the flush.

```rust
let to = try fs::FileWriter.open(path, fs::IfExists.Truncate, io)
var out = std::BufferedWriter<fs::FileWriter>.new(own to)
let count = try number_lines(mut input, mut out, io)
let file = try (own out).finish(io)  // what it held is written; `out` is gone
try file.sync(io)
```

The simulated world:

- **A test sets up a simulated world through the normal API, as a program would change it.** A test makes a file by opening an `fs::FileWriter` and writing it, so there is one API to learn. What a program can't do for itself is a testing function on the world: `sim.set_env(name, value)`, `sim.set_stdin(text)`, `sim.signal(kind)`, `sim.set_program(path, program)`, `sim.set_terminal(size)`, and `sim.stdout()` and `sim.stderr()` to read output.
- **Nothing makes an I/O call fail on a simulated world.** A network failure comes from the test's own peer, a task that closes, stalls on the fake clock or answers 500, as Go's `httptest.Server` is a real server. A function over a stream is tested failing with a `std::Writer` the test writes, as Go's `iotest.ErrReader`. This keeps one API for the world and leaves nothing more to design.
- **On a simulated world the turn moves only where a task reaches the world:** a call that takes `io` (or a `cpu` made from it), a method of the world (`sim.…`), a `std::Stop`'s `request()` and `requested()`, the drop of what an `io` opened, a `lock`, and a block's `}`. At each the seed picks the task that runs next, which may be the same one, and a task that waits or ends gives the turn up. A call that does no I/O there, as `sim.io()` or a buffered writer's `write` that fits its buffer, may not switch. Code between two such points runs with no other task of the world in between, so a race, a signal or a kill lands only at one: a child killed while it writes records with `write_at` leaves a whole prefix of them. Why: one rule over every call, where a list per function would go stale; and a program without data races sees another task only through the world, a lock or a channel, each a switch point, so the seeds vary the orders it can show.
- **A simulated disk stores a file sparse, as Linux file systems do:** a byte written far past the end, or a size set far past it, costs only the 4 KiB pages written to, the gap reads as zeros, and `stat` gives the size. A size past `i64.MAX` fails with `NoSpace`, as the OS's `EFBIG`. A test of a store that preallocates or writes at far offsets then costs what it would on a disk.

```rust
test "counts words" (sim: testing::World) {
    let io: std::Io = sim.io()
    var words = try fs::FileWriter.open("words.txt", fs::IfExists.Truncate, io)
    try words->write("b a b\n", io)  // read-only io; the simulated disk grows
    try run(["wordfreq", "words.txt", "5"], io)
    testing::expect(sim.stdout() == "…")  // an owned copy
}
```

The network:

- **A listener and a connection are opened by a function on their type, as a file is**: `net::Listener.open(address, io)`, `net::Connection.open(address, io)`, `listener->accept(io)`, `listener.port()`. A connection is a `std::Reader` and a `std::Writer`, and dropping it closes it.
- **An address is one text, `"host:port"`**, as Go's `net.Dial` and Rust's `TcpStream::connect` take it. Port 0 lets the OS pick. A malformed address is input, so it fails with `IoError.Other` rather than panicking.
- **Every network call fails with `std::IoError`, as files do.** The type gains `Refused`, `Reset`, `AddressInUse` and `UnknownHost`. An OS timeout is not `TimedOut`, which means only that the `io` hit its time limit.
- **A host name is looked up by `open`, and the lookup obeys the `io`'s limits.** The lookup runs on a helper thread while the caller waits on its stop, so a stop or a time limit ends the wait at once and the abandoned lookup frees itself, as in Tokio, Node and .NET. Windows has a lookup that can be cancelled, so there no helper is needed and nothing is abandoned: a stop waits the few milliseconds until Windows has ended it. Rust's `std`, Python and Java block on the lookup, outside any timeout.
- **What Windows does otherwise stays its own where `std` can't hide it.** When a peer resets a connection, bytes it sent before that nobody has read are gone, and the read is `Reset` at once; Linux gives them first. A listener's port is never shared: no other program can take it, as `SO_REUSEADDR` would let it there, and a server still starts again at its port at once. A refusal by this machine takes about 10 ms, and by another machine two seconds, as Windows asks again before it believes one.
- **Every connection has Nagle's algorithm off (`TCP_NODELAY`)**, as Go and curl set it, with no call to turn it on. A program that writes small pieces buffers them.
- **`(own conn).split()` gives a read half and a write half**, each for a task of its own. Dropping the write half ends the stream for the peer, and the socket closes once both halves are dropped.
- **On a simulated world, a listener opened at a name makes the name exist there** for the listener's life. A test's peer at `example.com` is `net::Listener.open("example.com:80", io)`, with no separate API for hosts. The same line would fail on the real network.

### Logging

```kova
let logger = log::Logger.new(log::Level.Info, log::Form.Json)
let job = logger.with([log::field("job", id)])
job.warn("retry", [log::field("attempt", attempt)], io)
```

- **A logger is settings and shared fields, not a global or a stream.** `main` picks `Form.Text` for people or `Form.Json` for collectors, and a minimum of `Level.Debug`, `Info`, `Warn` or `Error`, in that order. `Level.parse` reads the four lower-case names. Each level has one call (`debug`, `info`, `warn`, `error`), not a general write beside them. None fails the caller or ends the program. Standard error leaves routing and rotation to the caller of the program, and `io` makes the effect visible.
- **A fixed message and a slice of fields**, `[]` for none. `field` calls `serde::Serialize` immediately; no borrow survives it. Logging a struct includes any member later added to it. Numbers and booleans can wait until a line is kept to become text. Arguments run even below the minimum: guard costly ones with `logger.enabled(level)`. `with` prepares fields once for the new logger without changing the old. A repeated key keeps its first place and last value. A line's own fields can replace a shared one, never the envelope: JSON puts them under `fields` beside `time`, `level` and `message`.
- **One line per call**, `time::now(io)` in UTC with three digits after the second. Both forms escape control bytes and replace broken UTF-8; a non-finite float or failed serialization gives `null`. In text a key or string value is bare unless empty or containing whitespace, `"`, `=` or a control byte. A backslash alone needs no quotes. Lists and structs stay JSON. A value past 4096 encoded bytes becomes `"[cut]"`. That bounds one field, not the message or the number of fields. A test reads `sim.stderr()` on the simulated clock.
- **All loggers share the stream's turn, not the work of encoding.** As for `stderr::print`, a stopped `io` still tries ready bytes. Waiting for the turn and for room in a pipe has one deadline, at most a second and shortened by the caller's stop ([Concurrency](concurrency.md#kept-open)). A failure counts a lost line. Until one gets through, try without waiting for room. That next line reports the count as `lost` outside the fields, after a fresh newline if the previous write was cut. A loss at exit has no later report. This keeps a stalled collector from holding every request, at the cost of losing lines even when the reader is a paused pager. No queue, background task or shutdown drain. Writes to a disk or console can still block; unrelated writers don't share the turn.

### Command-line flags

- **`std::flags` reads command-line conventions, not a program's schema.** The caller decides which flags exist, parses values into its own types, enforces rules across flags and writes its own help. A hand-written loop over `args` gets the conventions wrong (`--blur=2`, grouped short flags, `--`), and a schema would put each flag's name and its handling in two places.
- **A parser is made by one of two constructors, and neither is a bare `new`**: `flags::Parser.with_program(args)` skips `args[0]` for `main`'s `args`, and `flags::Parser.without_program(args)` starts at `args[0]`. A bare constructor would let `argv[0]` be read silently as the first positional argument, or the first flag be dropped in a test. The parser copies `args`, so it holds no borrow and passes into subcommand helpers as `mut parser`.
- **`for let arg = try parser->next()` gives `Argument.Flag{ name }` or `Argument.Positional{ value }`, and a flag's name keeps its dashes** (`"-b"`, `"--blur"`). So short and long aliases share one arm, `"-b", "--blur" =>`, and read as typed on the command line. Every result is an owned `String`.
- **The conventions are the ones Go's `flag`, Python's `argparse` and Rust's `clap` share:**
  - `--blur 2`, `--blur=2`, `-b2`, `-b 2` and `-b=2` all give `"2"`. `=` separates a value on a short flag too, so `-o=file` writes `file`, not `=file`.
  - Short flags group (`-ib2`).
  - A bare `-` is a positional argument. `--` ends the flags, and everything after it is positional.
  - A negative number as a positional argument goes after `--`.
- **`parser->value()` returns an attached value or takes the next argument verbatim, `-5` included**, and fails with `MissingValue` when there is none. `parser->attached_value()` never takes the next argument, which is how a flag's value is optional (`--color` versus `--color=never`). An attached value left unread is `UnexpectedValue`. `parser->remaining()` returns the rest verbatim, for a wrapper that passes it to a child command.
- **`flags::FlagError` holds both the parser's errors and the ones the caller returns** (`UnknownFlag`, `InvalidValue`, `UnexpectedArgument`, `Invalid`). `try` never converts error types ([Errors](errors.md)), so a `parse_args(args) Options!flags::FlagError` uses `try` on every parser call directly. Its text quotes each piece of the command line, so terminal escapes and invalid UTF-8 print safely.
- **Misusing the parser panics; user input never does.** Calling `value()` with no flag pending is a bug in the program, not in the command line.

### Processes

Designed from what programs do with other programs (a task tracker's 45 calls to git, and the reach of the standard libraries of C, Go, Rust, Zig, Python and Node): everything those libraries let a program do, one way each, or a reason why not.

```rust
var git = process::Command.new("git", ["rev-parse", "-q", "--verify", "refs/heads/${name}"])
git.cwd = repo.clone()
git.env->remove("GIT_DIR")
let out = try git.run(process::Stdin.Empty, io.within(10s))
if out.exit == process::Exit.Exited{ code: 1 } {
    return false  // an answer, not a failure
}

// a | b
let mid = try process::Pipe.open(io)
var log = try process::Child.open(lister, process::Stdin.Empty,
    process::Stdout.File{ file: own mid.writer }, process::Stderr.Discard, io)
let found = try grep.run(process::Stdin.File{ file: own mid.reader }, io)
let logged = try log->wait(io)
```

What to run:

- **A command is plain data with public fields, made by `process::Command.new(program, args)`.** The fields are `program`, `args`, `env`, `cwd` and `own_group`. Both ways of running a command borrow it, so a retry runs the same value, and `${command}` names it in an error after the run, written as a line a POSIX shell would run.
- **The program and its arguments are kept apart, and no shell is involved.** A shell is run by naming it, `Command.new("sh", ["-c", script])`, which a reviewer sees. A `program` containing `/` is a path. Any other name is looked up in the child's `PATH`, after the child's environment changes are applied, and only in absolute entries. A name found nowhere fails with `std::IoError.UnknownProgram`. `process::find_program(name, io)` returns what `run` would start.
  - On Windows a `\` makes a path too, and a name or a path without an end finds `.com`, `.exe`, `.bat` and `.cmd`, in that order, before the name as it is: beside `npm.cmd` lies an `npm` for other systems' shells. `PATHEXT` isn't read, as it adds what only a shell starts.
  - Windows gives a child one text for its arguments. `std` quotes them by the rules of Microsoft's C library, which nearly every program reads them by. A batch file is run by `cmd`, which reads the text first, by rules of its own: `std` escapes for both, as Rust does since CVE-2024-24576, and what `cmd` can't be given, a line's end or a line over 8191 characters, fails with `Other`. What is a batch file is decided by the file found, so a name that Windows would shorten to one, `x.cmd.`, isn't run as another program. The child's own name, its first argument, has `\` for each `/`, as `cmd` would read `/Windows` as an option.
- **The child's environment is a list of changes to this program's: `put`, `remove` and `clear`.** `remove` unsets a variable, which is different from setting it empty. This program's own environment and working directory never change: both belong to the world, and a change would reach every task at a distance. On Windows the names of variables ignore case, and `clear` leaves `SystemRoot`, without which Windows' own DLLs fail.

Where its streams go:

- **A child's three streams each have a type of their own, so none can stand in another's place.** `process::Stdin` is `Empty` (the null device), `Bytes{ bytes }` or `File{ file }`. `process::Stdout` is `Discard` or `File{ file }`. `process::Stderr` is `Discard`, `File{ file }` or `Stdout` (`2>&1`). This program's own stream is a file already (`fs::FileReader.stdin(io)`), so there is no `Inherit`.
- **Bytes go to a child through a file, never through a pipe this program feeds.** Nothing is written while the child runs, so no task feeds it and no pipe fills, and the child always sees a regular file whatever the size. Off Linux the file may reach the disk's cache, so a secret goes through a `Pipe`.
- **A file given to a child is moved in and closed here as the child starts.** In `a | b`, the pipe's write end then lives only in `a`, so `b` sees the end when `a` ends, as under a shell. This removes a trap Python documents.
- **A pipe is two files, `process::Pipe.open(io)`**, whose ends move apart as a channel's sender and receiver do. There is no `close`: an end closes with its scope.

Running:

- **`command.run(stdin, io)` starts the child, keeps its stdout and stderr, and waits for it to end.** It drains both on one `poll`, so neither fills while the other is read. It returns when the child ends, without waiting for a grandchild that still holds a pipe. Go added `WaitDelay` for that hang.
- **How a child ended is data: `out.exit` is `Exit.Exited{ code }` or `Exit.Killed{ signal }`.** Whether an exit code is a failure is the program's call, as with an HTTP status. An `IoError` means only that the child couldn't start or the wait failed. Windows keeps an exit code of 32 bits and no signal: a kill this program made reads as `Killed`, a crash or a panic as `Killed` by the signal another system would have sent (`0xC0000005` as `SIGSEGV`), and every other code whole, `137` too.
- **A stopped `io` kills the child of `run`, and `run` returns at once.** A child of `run` lives only inside the call.
- **`process::Child.open(command, stdin, stdout, stderr, io)` runs a child beside this program.** `child->wait(io)` returns its `Exit`, and a wait that is stopped leaves the child running. `child.signal(s, io)` is the one way to send a signal: `std::Signal.Kill` is a signal, so there is no `kill` function. A signal goes through the child's `pidfd`, so a reused pid is never reached, and a child that has already ended takes it as nothing.
  - Windows can end a process, `Kill`, but not ask one to end, except through a console it shares: `Interrupt` and `Terminate` reach a child with `own_group` as Ctrl-Break. Without it, without a console, and for every other signal, `child.signal` fails with `Other` rather than kill a child that was to be asked.
  - A program there is asked through its console: a `std::Stop.on` of `Interrupt` gets Ctrl-C, of `Terminate` Ctrl-Break, a log-off and a shutdown, of `Hangup` the closing of the console, after which Windows leaves the program some seconds, and of `WindowChange` a new size of the window. A program started with Ctrl-C off, as a child with `own_group` is, isn't told of it. Any other signal can be listed and never comes. In a library none does.
- **No child outlives its handle unless a line says so.** A `Child` dropped while it runs gets `SIGKILL`, and a reaper collects it (Windows needs none). Cleanup never waits. A graceful stop is written out, a signal and then a wait within a time, and the drop is its backstop. `(own child).detach()` is the one way to let a child live on. In the same way, no task outlives its `taskgroup`.
- **A child stays in this program's process group unless `own_group` is set**, as in all six languages, so a terminal's Ctrl-C reaches it as under a shell. `own_group = true` makes it lead a group, so a signal or a kill reaches everything it started. On Windows a kill also reaches all that a batch file started, without `own_group` too, as `cmd` can't become the program it runs. `std` forwards no signals and never hands the terminal over: a library inside a C program must not take its host's signals.
- **This program's own id and file are `process::pid(io)` and `process::executable(io)`.** There is no function for the parent's pid, since a pid this program didn't start may be reused.
- **A simulated world has programs only where a test puts them, with `sim.set_program(path, program)`.** `program` is a declared function shaped like `main`, and it runs as a task of the world with its own streams, environment and directory. A signal reaches it as the default action of the system the test runs on would, by that system's numbers (macOS ignores its `SIGIO` and `SIGINFO`; Linux's `SIGIO` ends a process), unless a `std::Stop.on` holds that signal. The simulated `PATH` is `/usr/bin:/bin`.

### Terminals

- **`f.is_tty(io)`, on `fs::FileReader` and `fs::FileWriter`, says whether a stream is a terminal**: colours on standard output, or a body read from standard input only when one was piped in. `tty` is the canonical short form (C's `isatty`, Node's `isTTY`, Zig's `isTty`).
- **The program talks to the person through `tty::Terminal.open(io)`, the controlling terminal (`/dev/tty`, or on Windows the console the program runs in), whatever the standard streams are**, as ssh, sudo and git ask for a password when stdin is a pipe. With no terminal it fails with `NotFound`. A `Terminal` is a `std::Reader` and a `std::Writer`.
- **`t->read_line(longest, io)` and `t->read_secret(longest, io)` each set the line mode they need and put back the mode they found.** So they work inside raw mode, and one terminal value serves for a user name and then a password; a buffered reader would take the terminal for good. During `read_secret`, Ctrl-C restores the mode before the signal is raised, so a program that dies doesn't leave the terminal without echo. On Windows the end of the keys is Ctrl-D, or Ctrl-Z and Enter at a line's start, and Ctrl-C there goes to every program in the console, as it does anywhere on Windows.
- **Raw mode is held by a block: `hold try tty::Raw.open(mut terminal, io) { … }`.** The mode is put back at the `}` and on every other way out. A panic, or a `SIGHUP`, `SIGINT`, `SIGQUIT` or `SIGTERM` left at its default action, also restores it. On Windows a panic does, and a Ctrl-C, a Ctrl-Break or the console's end that ends the program. Raw output is raw too: end lines with `\r\n`. Keys and output are a terminal's sequences on Windows too; the console of a Windows that has them turned off gives none for the arrows and shows the bytes of those it is sent.
- **On Windows a stopped read of the console leaves its line to the next read.** The console edits the line and gives none of it before Enter, so the read stays pending, and a program that polls with short time limits loses nothing. Until the program reads again, that line is still its own, even where another program in the console reads. Raw mode, `read_secret`, a child that gets the console and the program's end all end the pending read, and what was typed of the line is lost. In a library every stop does, as the console is its host's. The read could be made to return its text by typing a key for it, but that key may reach another program.
- **A simulated world becomes a person at a terminal once a test calls `sim.set_terminal(size)`.** `sim.set_stdin` then gives what the person types and `sim.stdout()` what the screen shows. Without it no stream is a terminal, so both sides of every `is_tty` branch can be tested.

```rust
var terminal = try tty::Terminal.open(io)
try terminal->write("user: ", io)
let user = try terminal->read_line(256, io)
try terminal->write("password: ", io)
let secret = try terminal->read_secret(1024, io)
```

## Cleanup

- **Releasing a resource is not an effect.** A file or socket closes when its owner goes out of scope, the same way memory is freed, and that needs no `io`.
- **A resource remembers the `Io` that opened it**, so a simulated world sees every close, and each kind of `Io` closes in its own way.
- **Cleanup can't fail, and there is no `close` function.** The errors that matter come from explicit calls made before the scope ends, such as `try to.sync(io)` or `try (own out).finish(io)`.
- **A buffered writer must leave its scope through `finish`, `discard`, a move, or an error path; any other way doesn't compile** (`unfinished-writer`). A forgotten flush is the most likely mistake with a buffered writer, and it is a line that isn't there, which no diff shows. At run time a drop can't tell it from an error path that is right to abandon its output, but the compiler sees which exit it is compiling. A path that leaves by an error (`try`, a `return` of an error, or a panic) is exempt: the function is failing, and the drop discards. A `flush` before the exit doesn't count, because only `finish` says the writer's work is over. A local that may hold a writer (`?std::BufferedWriter<W>` or `std::BufferedWriter<W>!E`) is checked on the paths where it holds one.
- **`discard` gives the stream back, as `finish` does.** If it dropped the stream too, a stream that must be ended could be lost through any writer around it: a handler could open an `http::Stream`, discard a buffered writer over it and return another response. So `(own out).discard()` on a line of its own is enough over a file, and over an `fs::Draft`, an `http::Stream` or another writer the compiler asks for that one's end as well: `(own out).discard().discard()`. Refusing `discard` over such streams alone would be a special case that leaves no way to give up. The cost is the second call.
- **The rule comes from a mark only `std` writes, `#used_up(…)`.** The mark names the functions that end a value. These types carry it: `std::BufferedWriter`, the compressing `Writer`s ([Encoding](encoding.md)), `http::Stream` and `http::ClientStream` ([HTTP](http.md)), and `fs::Draft`. A writer in a field or a container isn't checked: its drop discards what it holds, and it doesn't panic, because a panic always means a bug. A program's own types can't carry the mark. A type that a call must end, such as a transaction, is rare in a program's own code, and neither Go nor Rust checks one.
- **Once a write or a flush through a buffered writer fails, every later one returns the same error**, as Go's `bufio.Writer` does. A stream can't carry on with a gap in it, and `write` reports no count that could say which bytes got through.
- **Reading or writing a file changes it, because either moves its position.** A file in use is a `var`, and the call shows `->`. `to.sync(io)` moves no position, so it takes the dot.
- **Two mistakes panic**: dropping an `Io`'s world (a `testing::World`) while something it opened is still alive, and using a file through an `io` of another world ([Effects](#effects)).
- **`std::Cleanup` is the one cleanup hook: `fn (x: mut Self)->cleanup()`.** It takes no other parameter, so it can never be handed a capability. A wrapper around a C handle uses it too. Only the compiler calls `cleanup`, once per value, before the value's fields are dropped. `x->cleanup()` doesn't compile, since `x` would be dropped again at the end of its scope.
- **A `cleanup` doesn't replace the value it is given: `x.* = …`, `mem::replace(mut x, …)` and `mem::swap` with `x` don't compile there** (`cleanup-assign`). Each drops the value that was in `x`, which calls `cleanup` on it again, and so on until the stack overflows; Rust's `*self = …` in `drop` does the same and compiles. A value taken out is dropped too, since nothing a `cleanup` can reach outlives the call. Setting `x`'s fields does the work, or a `match` that returns where there is nothing to free: the fields left in `x` are dropped after its `cleanup`. A function that `cleanup` calls and that assigns the whole value isn't caught, as a body is checked from signatures alone.
- **There is no `defer`.** Work that needs I/O at an exit, such as rolling back a transaction, is written out on the failure path, where its own error can be handled.

```rust
fn copy_config(src: String, dst: String, io: std::Io) !std::IoError {
    var from = try fs::FileReader.open(src, io)
    let text = try from->read_all(1024 * 1024, io)  // read before dst is opened: Truncate empties it at once
    var to = try fs::FileWriter.open(dst, fs::IfExists.Truncate, io)
    try to->write(text, io)  // if this fails, both files close on the way out
    try to.sync(io)  // the only way to learn the data reached the disk
}  // both files close here

fn (db: mut Db)->transfer(amount: u64, io: std::Io) !DbError {
    try db->begin(io)
    let moved = db->move_funds(amount, io)
    if moved.error != null {
        try db->rollback(io)
        return moved.error
    }
    try db->commit(io)
}
```

## Costs accepted

- **A long-lived object takes `io` on each call**, as in `db.query(sql, io)`.
- **Adding an effect to a deep function changes every signature and call above it.**
- **In a long call the capability is at the end, not beside the function's name**, which is the reverse of Go's convention of `ctx` first.
- **No other name can be `io` or `cpu`, or start with `io_` or `cpu_`.** `cpu_count` costs a retry and becomes `core_count`.
- **I/O code needs a `let cpu = io.cpu()` line before a `taskgroup (cpu)` or a compute call**, and `std::Capability` appears in `std`'s API as a sealed type user code can't write.
- **A function that only reads the time is handed all of `io`.** No capability says "time, and no other I/O".
- **A task that draws random numbers takes a seed parameter.**
- **A test of a network failure writes a fake peer, and no test can make the disk fail.**
- **An anonymous function does I/O only with a capability its caller hands it**; otherwise the loop is written in place.
- **The I/O guarantee has two exceptions.** A call with no `io` can still close a file or socket it owns, which a network peer can observe, and in a development build it can write `debug_print` lines to standard error.
- **You can't declare your own capability type.** The list is fixed in `std`.
- **A read-only `io` changes the world, and reading it twice can give two answers.** `let io` promises the handle, not the disk.
- **Using a file through another world's `io`, or dropping a world while a file it opened is still open, is caught when the code runs, not when it compiles.** A path no test reaches keeps the mistake until it panics.
- **There are two routes to standard output**: `stdout::print(text, io)` for one text in one write, and `fs::FileWriter.stdout(io)` for the stream as a value, to buffer or to pass on.
- **Each `stdout::print` is a system call**, so many small writes go through a `std::BufferedWriter`. A `stdout::print` shows before bytes a buffered writer on the same stream still holds, so a program that mixes the two flushes before it prints.
- **`stderr::print` reports nothing when standard error is gone.**
- **A `match` on a failed write names kinds a write can't give**, such as `NotFound` or `CertificateUntrusted`, because one `std::IoError` holds every I/O call's kinds. A new kind, such as `UnknownProgram`, is one more arm in every exhaustive `match`.
- **A `cleanup` that first empties the value and then assigns it whole is refused too**, though its second run would find nothing to do and end.
- **Errors from closing are discarded.** Code that cares calls `sync` or `finish` first.
- **Work that needs I/O at an exit, such as a rollback, is written by hand** on each failure path, with no `defer`.
- **A buffered writer in a field or a container isn't checked.** A forgotten `finish` there loses its output with no panic, and only a test that reads the output catches it.
- **A function with no error result that gives up on a buffered writer says so** with `(own out).discard()` before its `return`.
- **The stream's type is written at each `new`**, `std::BufferedWriter<fs::FileWriter>.new(file)`, even though the argument already has it.
- **A file that is only read is still a `var`**, because reading moves its position.
- **Reading a whole file takes two lines and a `var`**, and a program that names the path in its errors writes a small `read_file` itself.
- **No file both reads and writes as a stream.** A device opened once for both directions waits for a type of its own.
- **`fs::IfExists.Truncate` empties the file when it is opened**, before any write succeeds, so a write that then fails leaves it short or empty.
- **A mode given at creation sets only what the call makes, and only the bits the umask leaves**, as in Go and C: with `IfExists.Truncate` or `Append`, a lock or a draft that replaces a file, an existing file keeps a wider mode than the one on the line. A program that sets an existing file's bits calls `fs::chmod`.
- **Five more functions, and a `_mode` form given `0o666` for a file, or `0o777` for a directory, is a second spelling of the plain call.** It compiles: both give the same result for every input.
- **`fs::mkdir` makes the parents of a mistyped path** (`/hmoe/me/x`), where C's would fail.
- **An `fs::Draft` costs two syncs, breaks hard links to the file it replaces, and makes the writer its owner.** Measured, that is about twice a synced write in place: 2 ms on an SSD's ext4 or btrfs, 25 µs on tmpfs. On a file system without `O_TMPFILE`, macOS's and NFS, a draft is a hidden file, `.<random>.draft`, that a listing shows while it is written, that keeps its directory from being empty, and that a crash leaves in the directory. On Windows it is such a file too, but only on FAT and exFAT does a crash leave it.
- **An `fs::mkdtemp` directory outlives a run that fails before its `remove_tree`.**
- **`fs::set_mtime` sets no access time, and setting a file's time to now, `fs::set_mtime(p, time::now(io), io)`, needs the file's owner**, where POSIX's own "now" needs only write permission.
- **An `fs::Lock` binds only the programs that take it.** A lock handed to another task still counts as its opener's. Except on Windows, a stopped wait can occupy a helper until the holder lets go, and in a library a stoppable wait instead pays for a retry every millisecond while the lock is busy; the sleep is bounded by the deadline, but a stalled file system call can still delay the return to C.
- **`Duration`'s six arithmetic operations have two implementations.** The compiler keeps a table only for folding constants; a test checks it against the `std` declarations that programs run.
- **A constant of another declared type can't be constructed with an operator formula.** In place of `const MAX_RANGE: Meters = 2 * BASE`, write out the `Meters` literal.
- **A `time::DateTime` literal can name a date that doesn't exist**, which shows only when `dt.timestamp()` returns null.

## Alternatives considered

| Idea | Why not |
|---|---|
| Implicit or ambient capabilities: `uses Io`, a task-local `io` the scheduler sets, a limit as a block `within 2min { … }` | Which calls wait, and under which limit, would no longer show at the call or in a signature. Go passes `context.Context` explicitly for its deadlines, and Zig 0.16 passes `std.Io` to every call that can block. |
| A `Ctx` struct bundling capabilities | It hides what each function uses. |
| The capability first, as Go's `ctx` | A callback is handed its item first, so it would need a special case, and so would the rule that a function is declared on its first parameter's value. |
| Functions on `io`, such as `io.now()` and `io.sleep(d)` | Module functions give one shape for all I/O, with the qualifier naming the domain. |
| A clock or random capability beside `io` | It is one more parameter to pass, for a world `io` already reaches. |
| `mut io`, Rust's `&mut`, wherever I/O happens | Tasks couldn't share one `io`, and `mut` would sit on the most common argument. What I/O changes is the world, not the handle. |
| A runtime the program picks: in the manifest, or built in `main` with a pool size | What a function does would depend on a file or a caller outside it, so one source would behave several ways. |
| A fixed `main(args, io)`, like C's `main(argc, argv)` | It warns `unused-parameter` in every program that doesn't use both. |
| `exit(code)` | Leaving from the middle of a program skips every drop. `main` returns a `u8`. |
| `println` | It saves only typing `\n` ("No shorthand"). Zig has none. |
| `fprint`, `printf` | Interpolation formats, and the call names the destination. |
| An I/O error holding the path or the OS error number, as Go's `*fs.PathError` | The caller adds the path, as any context is written out. The number differs by OS and a simulated world has none, while an enum of kinds compares with `==` in a test. |
| An error type per module, `fs::Error`, `net::Error` | A function that opens, reads and prints would hold two error types and wrap at each line where they meet. |
| `EPIPE` on standard output as an error, as Rust gives it | Every program under `\| head` would print an error and exit 1, or test for it at each print. Go ends quietly by the signal. |
| `fs::read(path)` and `fs::write(path, bytes)`, as in Rust, Go, Zig and Python | Each is `open` plus one call: a shorthand that prevents no mistake and is a second way beside the file's own functions. Adding them later breaks nothing. |
| One `fs::File` for both directions, as in Rust, Go and Zig | `f: mut fs::File` doesn't say whether the function reads or writes, and a write to a file opened to read is found only when it runs. |
| Open options as flags: `OpenOptions{ write: true, truncate: true }`, `O_CREAT \| O_TRUNC` | Most combinations mean nothing, and a forgotten `truncate` leaves old bytes after the new ones. |
| A `Create` intent | It doesn't say whether an existing file is emptied or refused. Rust needs `create` and `create_new`. |
| No mode at creation, a secret's draft being the one file that needs one | A program that shares a machine and fixes its files' permissions pays a stat and a `chmod` at each place it makes a file or directory, five in a port of a Go command-line tool, and each is there a moment at the wider mode. |
| A mode argument on every call that makes a file or directory, as Go's `OpenFile` and C's `open(2)` | It is a number on every open and `mkdir` that most programs don't mean, a `0o666` or a copied `0o644`, and with `Truncate` it says nothing about a file already there. |
| A program-wide umask, as C's `umask(2)` | It would change, at a distance, what every creating call in every task makes, as `chdir` would for paths. |
| Any decimal mode refused, as `420`, with its digits as octal, `0o420`, for its fix | `420` is `0o644`, the mode `chmod` sets as written, and the fix sets another: Node's `fs.chmod(p, 420)` ported as it is, or a mode a `stat` record saved as JSON holds, is right in decimal. Only a mode past `0o777`, which panics, is refused. |
| `read` returning 0 at the end | That is a magic value, and an empty buffer gives 0 too. Absence is null. |
| `seek`, or C's `"r+"` | A position is state tasks can't share, and C itself requires a seek between a read and a write. An offset on each call, on `fs::RandomAccessFile`, does the job. |
| A path type, as Rust's `PathBuf` or Python's `pathlib` | It needs a conversion at every boundary and is a second string type. Its one gain, a clean form, is what `path::clean` gives. |
| `path::join` | Interpolation reads as the path it makes, and each language's `join` does a second job: Go's cleans, and Python's and Rust's drop the base for an absolute part. |
| `x.starts_with("${dir}/")` refused, with `path::within(x, dir)` as its fix | A path is a `String`, so a rule can't tell a path from a git ref, a key or a URL, and `within` answers another question: it cleans both sides, so `./dir/a` is under `dir`, and it holds for `x == dir`. The fix would change what right code does ([Tooling](tooling.md#tooling)); a port of a Go command-line tool in `bench/`, which compares names byte for byte, wrote `x.len() > y.len() && x[y.len()] == '/' && x.starts_with(y)` to get past it. |
| An extension with its dot, as Go's `Ext` and Node's `extname` | Go's `Ext(".bashrc")` is `.bashrc`. The separator belongs to neither part. |
| `chdir` | It changes, at a distance, what every relative path in every task means. |
| `fs::exists(p) bool` | It reads a refused permission as absent. `fs::stat` returns null instead. |
| No `lstat`: `readlink` says whether a name is a link, and a directory listing gives each entry's own kind | A link's own mode, size and modification time can't be had from either, and copying, archiving, syncing or listing a tree needs them. The pair is also easy to get wrong with no sign: `fs::stat(p, io) != null`, the form a writer reaches for, says nothing is at a link to nothing, and telling a directory from a link to one takes two calls read together. C, Go, Rust, Python and Zig all give it. |
| C's `mkdir`, failing on an existing directory or a missing parent | Its failures protect nothing. Claiming a name is the job of `IfExists.Fail`, `fs::Lock` or `fs::mkdtemp`. |
| A reopen of a held `fs::Lock` that panics through any `io`, as a `std::Mutex` locked twice | A wait with a time limit ends, so it is no deadlock. The panic made a try of a lock the task might hold a crash where an error would do, and a test of a try's timeout needed a second task. |
| An empty `hold`, `hold try fs::Lock.open(p, io.within(0s)) {}`, as a check that a lock is free | Outside a test, an empty `hold` is nearly always lines left after it that the writer thought ran under the lock, and its error goes. |
| Refusing every dropped lock, a test's check included, so its `hold` holds a line written for it, as `testing::expect(try fs::stat(p, io) != null)` | A test writes a line it doesn't need, and the check reads as something other than what it checks. |
| One remove that also removes trees, as Go's `RemoveAll` | A tree removed by mistake can't be restored, so the verb says which. |
| A temporary directory removed on drop, as Rust's `tempfile::TempDir` | Removing a tree is I/O, at a drop that has no `io`. |
| A walk as an iterator, `for e in fs::walk(dir)` | An iterator can't fail, and a walk can fail partway. |
| Silently skipping unreadable directories, as Python's `os.walk` does by default | The caller can't tell whether the scan is complete. |
| Ending the walk at the first directory error | A caller that wants to report the error and continue must rewrite the walk, including its link and swap rules. |
| Flushing a buffered writer when it is dropped, as C and Rust do | That is I/O that can block with no `io` and no deadline. After a timeout it would wait on the same stalled peer. |
| A buffer inside every stream, as C's `FILE` or Zig 0.15 | Every file and socket would carry a buffer and a `flush`. |
| A new `String` per line, as Rust's `lines()` | The copy was 56% of the cost of reading a short line. |
| `defer` | Ownership already does its main job, a `defer` can be forgotten, and a deferred call can't pass its error up. It can be added later. |
| Must-close types: a drop is an error, and the program calls `f.close(io)` | It needs `defer`, and spreads to every struct, collection and generic that holds a resource. |
| A scoped block, as Python's `with` | A resource couldn't outlive its block, so there could be no connection pools. |
| `x.* = …` in `x`'s own `cleanup` dropping the old value without its `cleanup` | The same line would drop differently there than everywhere else, and nothing on it shows that a `cleanup` is skipped. |
| Cleanup given an `io`, passed by the compiler from scope | It is a hidden parameter, and ambiguous with two `Io` values in scope. |
| `time::now(io) - start` refused where `start` is a `let` of `time::now`, with `time::monotonic` at both ends as its fix | The two differ wherever the clock is set inside the span: set back 2 s, the calendar span is 2 s shorter, the monotonic one isn't. A check that the clock was set, `(time::now(io) - wall) - (time::monotonic(io) - mono)`, means the calendar span, and the fix would make it 0s; so does a simulated test after `sim.set_now(t)`. The fix would change what right code does ([Tooling](tooling.md#tooling)). |
| Go's single `Time` with a hidden monotonic reading | The clock `now - start` uses would depend on where `start` came from (a file's time or a parsed one has none), and two values of one moment could differ. |
| `Instant::now()`, a clock read as a function of the type | A question about the world is a module's function. |
| Unix time as `UNIX_EPOCH + n * 1s`, as in Rust | A span ends 292 years out, so this panics for dates the range is meant to cover. |
| A timestamp as `i64` nanoseconds, 1678 to 2262 | Certificates' `99991231235959Z` and Go's zero time wouldn't fit. |
| A layout language: strftime's `%Y-%m-%d`, Go's `2006-01-02` | It is a second way to build text that `${}` builds from the fields. |
| Calendar fields read in the machine's zone, `t.year()` | The zone would be unseen, and a test's answer would depend on the machine. |
| A `DateTime` that normalises 32 October to 1 November, as Go's `time.Date` does | A wrong field would become a wrong date with no sign. |
| A leap second, `:60`, accepted by `parse` | POSIX time has none. Go and Python refuse it too. |
| A span literal in days, `1d` | A calendar day is 23 or 25 hours across a daylight-saving change. |
| A bare number of milliseconds for a span | Nothing at the call shows the unit. |
| A span as a distinct integer type with unit constants, Go's `time.Duration` and `5 * time.Second` | It keeps the number's rules: `time.Sleep(5)` is 5 ns and `d * d` compiles. The literal is the same idiom, shorter, with nothing to import. |
| Constructors and methods, Rust’s `Duration::from_millis(n)`, `d.as_millis()` and `a.checked_add(b)` | A method tells the reader nothing `+` doesn't, and a writer computed a backoff in bare milliseconds to avoid them. |
| An unsigned span, as Rust's | `budget - elapsed` panics only when the clocks land one way; Rust made `Instant - Instant` saturate for the same reason. |
| `1.5s`, or `m` for minutes | Two forms for one value (`1500ms` is the one); `m` is minutes, metres or months, so `min`, as C++'s `chrono`. |
| Compiler-defined time arithmetic at run time alongside `std` declarations | Two definitions of the same run-time operation would need to agree. The compiler's table is only needed to fold `Duration` constants. |
| Running declared operators in constants, as with Rust's `const fn` model | Even for operators alone this needs an interpreter for function bodies. A constant calls no function; write the literal and test it against the formula where needed. |
| Go's and Python's split: `math/rand` predictable, `crypto/rand` or `secrets` safe | The obvious name stays on the side that leaks. Python added `secrets` because `random` kept being used for passwords. |
| One generator for both jobs, ChaCha8 as in Go 1.22 | A replayable seed is a knowable one, so one type blurs the line `io` draws. It was also 5.9 times slower than xoshiro256** per draw. |
| A secure generator kept in the program, seeded once from the OS | It is state a leak exposes, with no reseeding, and a fork or a restored snapshot draws twice. It wins only on speed, which the secret job doesn't need. |
| A command as one string run by a shell, `system(…)` | Text from outside becomes a command (injection by construction). A shell is run by naming it, `Command.new("sh", ["-c", script])`. |
| A non-zero exit as an error, as Python's `check=True` | An exit status is data: `git merge-base --is-ancestor` answers with exit 1. |
| `exec`, replacing this program | It skips every drop, as `exit` would. |
| Feeding a child's stdin through a pipe and a hidden thread, as Python's `communicate` | A file holding the bytes needs no feeding, so one stdin works for both ways of running. |
| Streams as fields of the command, as Rust's `.stdout(Stdio::piped())` | A command holding a file can't be borrowed for a retry or named after its run. |
| `Inherit` for a stream | It is a second way to name this program's stream, which is already a file. |
| A `kill` function | `std::Signal.Kill` is a signal, so there is one way to send one. |
| `Exit` as an optional code and an optional signal | Two nulls, or both set, could be written. An enum can't hold either. |
| Each child in a process group of its own, with signals forwarded to it | This brings `SIGTTOU` stops, Ctrl-Z hangs, children fighting over one terminal, and a library inside C taking its host's signals. |
| A grace period at a drop, `Terminate` then `Kill` | Cleanup takes no `io` and never waits. A graceful stop is written out, and the drop is its backstop. |
| A declarative flag schema with types, defaults and generated help | A convention parser handles the shared mistakes without each flag's name and handling living in two places. |
| POSIX's reading of `-b=2` as the value `"=2"` | Go's `flag`, Python's `argparse` and Rust's `clap` treat `=` as a separator. There is one convention and no setting for dialects. |

### Not yet

- **`fs::copy`, or a reader-to-writer copy like Go's `io.Copy`.** A path copy hides what it does to an existing file, a hard link and the mode, and the loop of reads and writes is three lines.
- **Setting a link's own time**, when a backup tool or archiver needs it.
- **A disk glob**, like Go's `filepath.Glob`, if a program needs to find paths by pattern. `path::matches` only compares text.
- **One open for both directions as a stream**, for a serial port. A terminal and random access already have types of their own.
- **Failure injection on a simulated world**, `testing::fail_next(…)`, if tests show a need that a fake peer and a test's own `std::Writer` can't meet. A storage engine that tests power loss doesn't meet that trigger: it puts the disk behind an interface of its own and drops what wasn't synced there, as SQLite's test VFS does.
- **Converting calendar fields back to a timestamp in a zone.** A daylight-saving gap or overlap has no single default answer.
- **A constant `std::Timestamp`**, which needs a literal for one, **calendar arithmetic such as adding a month, and a date with no time.** Rust's `std` has none of these.
- **A buffered reader that lends its stream for writes or gives it back**, when a line protocol over TLS needs it.
- **`parser->next_flag(mut positionals)` beside `next()`**, if real programs ask for it.
- **Reserving only the bare capability names**, so that `io_timeout` could be a number, if cases keep hitting the rule. Loosening later breaks nothing.
- **A simulated terminal with a standard stream redirected.** `set_terminal` and no terminal already test both sides of every `is_tty` branch.
- **Left outside `std` for a reason, not for want of a program:**
  - A child's user and group, resource limits, namespaces and chroot, which are each OS's privilege and sandbox work (Go's `SysProcAttr`), and belong to a `c::` call or a package.
  - A pseudo-terminal for a child, which would be `tty::Pseudo`.
  - Descriptors past 2 given to a child, which would be a `Command` field like Go's `ExtraFiles`.
  - On Windows, if that target comes, arguments would still be a list that `std` quotes.

## Open questions

### Should `Stop.requested()` report expiry? (built as A, provisional)

A stop is not a capability. How should `shutdown.after(10s)` let code tell that the grace period is over?

- **A: Poll requests, not expiry** (recommended) — `cutoff.requested()` reports a request on `cutoff`, or one forwarded through zero or negative delays. A positive delay only affects a joined capability, as in `io.until(cutoff).cancelled()`. Expiry never sets the request flag, even after a wait ends.
- **B: Require `Io` to make a delay** — `shutdown.after(10s, io)` grants a deadline; a later `cutoff.requested()` could still reveal clock progress without `Io` if the stop carries that grant.
- **C: Require `Io` to poll a delay** — `cutoff.requested(io)` can report expiry on the selected clock. To leave ordinary polling alone, delayed stops would need a distinct type; otherwise every poll would need `Io`.

Go's `context.WithTimeout` sets a timer; `Done()` and `Err()` observe deadline cancellation without an I/O capability, though the accessors normally read cancellation state rather than sampling the clock. JavaScript's `AbortSignal.timeout` and .NET's `CancellationTokenSource.CancelAfter` also publish timer-driven cancellation as token state. C++'s `stop_token` only observes requests; scheduling a request is a separate operation.

Why A: No signatures or types change, request polling stays clock-free, and expiry is still visible on the wait it bounds. Confidence: high for bare polling; reconsider if code often needs to poll expiry separately from a capability. Easiest to reverse: A.

### Should a successful `read_exact` return the buffer view?

`read_exact` uses the same optional view as `read`, so a clean end remains null and a reader can use the returned bytes directly. The positional `read_exact_at` has no success payload because the caller already has the buffer. Keep the view unless callers consistently ignore it; a `bool!std::IoError` would avoid borrowing the buffer but express a clean end as `false` rather than null. The choice changes only the helper and its callers, not the `Reader` interface or the end-of-stream rule.

### Question 348: Is a direct child at walk depth 1 or 0?

`fs::Walk.open("src", io)` yields `src/main.kova` at depth `1`, counting edges from `src` (depth `0`, which is not itself yielded). Should it keep that distance, or number the first yielded level `0` for zero-based indentation? Recommendation: keep `1`, which counts the components added to the root whichever entries are yielded.

### Question 351: Should a reopen under a stop alone wait for the stop? (built as A, provisional)

A task that holds an `fs::Lock` and opens it again through an `io` with a stop but no time limit can only be ended by the stop. A server's `io` is often `io.until(shutdown)`, so this is the shape such a bug takes there.

```kova
hold try fs::Lock.open(p, io) {
    hold try fs::Lock.open(p, io.until(shutdown)) { … }  // A: panics here. B: waits for `shutdown`, then `Cancelled`.
}
```

- **A: Panic, as with no stop** (recommended) — the stop is not counted, and only a time limit makes the reopen an error.
  + The bug fails at once, on every run, and names the lock.  − A program that means to wait for the stop can't, and has to give a limit instead.
- **B: Wait for the stop, then fail with `Cancelled`** — every stop ends the wait, as it does for another task's lock.
  + One rule for every way a wait ends.  − The bug hangs until shutdown and then reads as an ordinary shutdown, with no cause named.

Go's `gofrs/flock` `TryLockContext` polls until the context is done, so a cancel-only context waits for the cancel (B); a blocking `sync.Mutex` relock hangs, and Go's runtime reports it only when every goroutine is asleep. Rust's `File::lock` says a second lock in one process may deadlock, and its `try_lock` only tries. `flock` (BSD's, on Linux and macOS) on a second descriptor blocks for ever unless a signal interrupts it with `EINTR`, a stop (B); POSIX's own `fcntl` locks never conflict within one process.

Why A: Failures are deterministic: a reopen with no time limit is a bug, and a panic names it on the first run, where B hides it until a shutdown that may never come. Evidence: `tests/cases/effects/fs_lock_reopen_limit`.

Confidence: medium; real programs that wait for a lock until shutdown on purpose would change it. Easiest to reverse: A, since turning a panic into an error breaks no program that runs.

### Question 352: a link's own `Stat`, a function of its own or an argument of `fs::stat` (built as A, provisional)

`fs::stat` follows links. A link's own `Stat`, its kind, mode, size and modification time, needs a call that doesn't: to copy, archive or list a tree, to tell a link to nothing from nothing, or a link to a directory from a directory. C, Go (`os.Lstat`), Python and Node give a second function, `lstat`, and Rust one named `symlink_metadata`; Zig gives an option, `.follow_symlinks = false`, as Python's `os.stat` also does.

```kova
let itself = try fs::lstat(p, io)                   // A
let itself = try fs::stat(p, fs::Links.Keep, io)    // B
let itself = try fs::symlink_stat(p, io)            // C
```

- **A: `fs::lstat(p, io)`** (recommended) — POSIX's name and meaning, beside `stat`.
  + Canonical, in four of the six languages; every `stat` call stays as it is.  − One letter carries the difference.
- **B: an argument of `stat`** — `fs::Links.Follow` or `fs::Links.Keep`.
  + One function.  − A word on every `stat` call for the rarer job, since Kova has no default arguments, and at most calls it says nothing new.
- **C: a spelled-out name** — `fs::symlink_stat`, after Rust's.
  + Says what it does without POSIX.  − `lstat` is canonical, so the [naming rules](modules.md#names-calls-and-modules) choose it.

Why A: the naming rules make `lstat` canonical, and `std` gives a rarer job a function of its own (`remove_tree`, `Draft.open_private`), not an argument on the common call.

Confidence: high; writers reaching first for an argument, `stat(p, follow: false)`, would change it. Easiest to reverse: A, whose removal or renaming touches only its callers, where B changes every `stat` call.

### Question 353: setting a file's modification time alone, by its path (built as A, provisional)

`fs::Stat.mtime` reads a file's time; a test back-dates a file, a copy keeps one. Go's `os.Chtimes(p, atime, mtime)` and Python's `os.utime(p, (atime, mtime))` take a path and both times (Go's zero time leaves one as it was); Rust's `File::set_modified(t)` and `set_times(FileTimes)` take an open file; Zig's `Dir.setTimestamps` and `File.setTimestamps` and C's `utimensat` take each time or leave it (`UTIME_OMIT`).

```kova
try fs::set_mtime(p, mtime, io)               // A
try fs::set_times(p, atime, mtime, io)        // B
try file.set_mtime(mtime, io)                 // C
```

- **A: the modification time alone, by path** (recommended) — the access time stays as it was.
  + What programs set, a time `fs::stat` reads back, and a directory's too.  − A program can't keep an archive's access times.
- **B: both times, by path, as Go and Python** — one call for an archiver.
  + Every time a file has.  − Each call passes an access time few want and `fs::Stat` can't show, mostly the same value twice.
- **C: on an open file, as Rust** — no rename between finding the file and setting its time.
  + Follows the file, not the name.  − No file type opens a directory, and a file opened only for its time needs a permission setting it doesn't.

Why A: most programs that set a time set the modification time of a path, and `fs::stat` reads no access time. An open reader's `snapshot(io)` does. Evidence: `tests/cases/effects/fs_set_mtime`.

Confidence: medium; Kova archivers or sync tools that keep access times would add `fs::set_atime` or change it to B.

Easiest to reverse: A, since a setter added later breaks no program, where B's second time can't be taken out of every call.
