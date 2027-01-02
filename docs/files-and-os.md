---
id: files-and-os
title: Files, Paths, Flags, Env, and Processes
section: recipes
summary: std::fs, std::gzip, std::zlib, std::raw_deflate, std::zstd, std::path, std::flags, std::env, std::process and std::tty, each with a recipe
aliases: [file, files, fs, read, write, filesystem, stream, lines, readline, stdin, buffered, gzip, gunzip, gz, compressed, compression, compress, decompress, inflate, deflate, zlib, zstd, unzstd, zst, zstandard, draft, atomic, fsync, durable, crash, lock, flock, walk, dir, mkdir, symlink, tempdir, path, join, flags, cli, args, argv, getopt, env, environment, getenv, process, subprocess, exec, command, pipe, shell, tty, terminal, password, raw mode, permissions, umask]
section_aliases:
  reading-files: ["files-and-os#files", "close"]
---

# Files, Paths, Flags, Env, and Processes

- [Reading Files](#reading-files): Open a `FileReader`; bound a whole-file read with a byte limit.
- [Reading Lines](#reading-lines): Use a `BufferedReader` for line-by-line input; clone a line to keep it.
- [Compressed Files](#compressed-files): Read and write gzip, zlib, raw deflate or zstd data, whole or as a stream; reading always has a limit on what it decodes to.
- [Writing Files](#writing-files): Open a `FileWriter` or use a `Draft` to replace a file; `fs::sync_dir` makes new names survive a crash.
- [Directories](#directories): Stat, list or walk directories; use `try` to stop a walk on error.
- [Paths](#paths): `std::path` manipulates `/`-separated names without touching disk.
- [Flags](#flags): Parse command arguments with `flags::Parser`.
- [Environment](#environment): Read the environment through `io`; edit a child's through its command.
- [Processes](#processes): Run a subprocess without a shell by default.
- [Terminals](#terminals): Open a terminal with `std::tty`.

Every call here that touches the OS takes `io` last (`kova doc io#capabilities`); its errors are `std::IoError` (`kova doc io#ioerror`). `std::path` and `std::flags` are pure. A path is a plain `String`.

## Reading Files

- `fs::` functions act on names, a file's methods on contents. No `fs::read` or `fs::read_to_string`: `var f = try fs::FileReader.open(path, io)`, which fails with `NotFound`, `IsDir`, ...
- `f->read_all(limit, io) String!std::IoError`: reads the remaining bytes into memory. For a whole file, give the largest file size you accept, in bytes. More than `limit` gives `TooLarge`, not a prefix. A regular file's size can guide the initial allocation; the buffer grows if needed. Use a `read` loop to avoid holding the whole file.
- `f->read(mut buf, io) ?[]u8!std::IoError in buf`: the filled part of `buf` (at least one byte), null at the end; loop with `for let piece = try f->read(mut buf, io) { ... }`. Dropping its result is `dropped-result`.
- `f.read_exact_at(offset, mut buf, io)` (else `UnexpectedEof`), `f.stat(io)`. No `close`: dropping closes. Code over any byte source takes `input: mut std::Reader`.

For scattered reads of a stable regular file, `import std::ptr` and write `let image = try ptr::Mmap.open(f, io)`. This maps the whole open file read-only from byte zero, without changing its position. The reader may drop. `image.bytes()` borrows exactly the file's bytes as `[]u8`, empty for an empty file. The mapping cannot be cloned and drops after its views. There is no fallback copy. Check `f.stat(io)` first if you need a size limit.

**You promise that nobody changes the contents or length from entry until failure or the mapping drops.** Replacing the name with another file or unlinking it is fine; writing through a different name is not. A rewrite can invalidate data you checked, and truncation can crash the program. Even without writes, a load may stall or fail fatally on a storage error. Use explicit reads for cancellation and `IoError`, and `read_all` for bytes independent of later changes. A read racing a write is not an atomic snapshot.

## Reading Lines

- `std::BufferedReader<fs::FileReader>.new(own file)`; `input->read_line(longest, io) ?String!std::IoError in input`: the next line without `\n` (or `\r\n`), the last one even with no `\n`, then null. A line longer than `longest` bytes gives `LineTooLong`. The limit counts `\r` but not `\n`. A zero limit panics.
- The first line refill asks for `longest` bytes plus a newline, with a minimum of 128 bytes and a maximum of 4 KiB. If a smaller buffer fills, the next refill uses the rest of the first 4 KiB block for lines arriving together. Full reads can grow read-ahead to 64 KiB. The reader keeps the space it allocates. A long line or an interrupted `read_all` can grow it further.
- The line is a view into the buffer, valid until the next read: keep it with `.clone()`; reading again while it is in use is `borrowed`. `??` on it gives a view of the buffer or of the default.
- A read error, `LineTooLong` or `TooLarge` repeats on every later read. `Cancelled` and `TimedOut` don't stick.
- `input->read` and `input->read_all` also work. For a small file, `read_all` then `text.lines()` is simpler.

```kova
import std
import std::fs

pub fn matching_lines(path: String, prefix: String, io: std::Io) List<String>!std::IoError {
    var input = std::BufferedReader<fs::FileReader>.new(try fs::FileReader.open(path, io))
    var kept = List<String>.new()
    for let line = try input->read_line(64 * 1024, io) {
        if line.starts_with(prefix) {
            kept->push(line.clone())
        }
    }
    return kept
}
```

## Compressed Files

- Four formats, each a module with the same names, `decompress` and `Reader`, `compress` and `Writer`; the first three are around one kind of compressed data:
  - `std::gzip`: `.gz` files, HTTP's `content-encoding: gzip`.
  - `std::zlib`: HTTP's `content-encoding: deflate`, PNG's `IDAT` chunks (joined), PDF streams, git's loose objects.
  - `std::raw_deflate`: the entries of a zip file. HTTP doesn't use it, whatever its name for zlib's format suggests. It has no checksum, so check the data against the one its container keeps, as `checksum::crc32(data)` for zip. `std` has no unzip: finding the entries in the file is up to you.
  - `std::zstd`: `.zst` files, HTTP's `content-encoding: zstd`. About as small as gzip, in about half of its time at `Balanced` and two thirds at `Fast`: the one to choose where every reader knows it.
- `gzip::decompress(bytes, limit) List<u8>!std::DecompressError` decodes data you hold. `gzip::Reader<R>.new(own stream, limit)` is a `std::Reader` of what any stream decodes to, for a file too large to hold, for lines, or for data as it arrives.
- **`limit` is the most bytes it may decode to, all told.** A few KB can decode to gigabytes, so name what you accept from a user. `u64.MAX` says that you trust the file. A `Reader` needs no count of its own in the loop: past the limit, `read` fails with `TooLarge`.
- `decompress` gives nothing if the data is bad: `Corrupt` (damaged, or of another format), `Truncated` (cut short, or empty), `TooLarge`, or `Unsupported` (zlib or zstd data that needs a dictionary, which hardly any does). These aren't `std::IoError`, so `try` can't pass a user's bad upload on as a failure of your program: test the error and answer it.
- A `Reader` fails with `std::IoError`: `Corrupt`, `UnexpectedEof` for data cut short, `TooLarge`, `Unsupported`, or its stream's own error. It gives bytes before it has seen the checksum behind them (zstd's is optional): only the null at the end says that all were right, so keep a result (`finish` a draft, commit) after the loop, not in it.
- `decompress` is computation and never waits, so `io.within` doesn't bound it: only its limit does. Run a large one on a CPU thread (`kova doc concurrency#task-groups`). A `Reader` looks at its `io` on every read.
- For lines, put a `Reader` in a `std::BufferedReader`, as below.
- Joined gzip files read as one, as `gunzip` reads them, and joined zstd files as well. Anything else after the data is `Corrupt`, in every format. A `Reader` reads its stream to the end, so on a connection that stays open give it only the bytes that belong to it.
- A `zstd::Reader` holds the window that the file names, once it has decoded that much: at most 8 MiB from `zstd` up to level 19, and up to 128 MiB with `--ultra` or `--long`. It fails with `Unsupported` for a wider one, which `decompress` takes.
- `gzip::compress(bytes, level) List<u8>` encodes data you hold. `gzip::Writer<W>.new(own stream, level)` is a `std::Writer` that compresses to any stream, for data made piece by piece.
- `level` is `std::CompressionLevel.Balanced` where nothing speaks for another, or `.Fast`: about half the time (two thirds for zstd), for about a tenth more bytes. `.Small` takes four to six times as long as `.Balanced`, for about a tenth fewer bytes in zstd, but only 3% fewer in the other three: for what is compressed once and then kept or sent many times, and then in zstd if every reader knows it. A `zstd::Writer` holds about 15 MiB at `.Small`, against 4.5.
- End a `Writer` with `try (own out).finish(io)`, which writes the rest, or with `(own out).discard()`, which drops it, else `unfinished-writer`. Each gives the stream back: end that too where it must be, as `(own out).discard().discard()` does for an `fs::Draft`. It holds up to about 130 KB of what was written; `out->flush(io)` writes what it holds so that a reader gets it now, at some cost in size, so not after each small piece. Put no `std::BufferedWriter` under it: it writes large pieces, and `flush` doesn't flush the stream below. A failure sticks.
- `compress` never waits either, so give a large one a CPU thread. It can't fail.
- `std` has no brotli.

Read a whole file, both sizes bounded:

```kova
import std
import std::fs
import std::gzip

pub fn load(path: String, io: std::Io) List<u8>!std::IoError {
    var file = try fs::FileReader.open(path, io)
    let packed_bytes: String = try file->read_all(16 * 1024 * 1024, io)
    let data: List<u8>!std::DecompressError = gzip::decompress(packed_bytes, 64 * 1024 * 1024)
    if data.error == std::DecompressError.TooLarge {
        return std::IoError.TooLarge
    }
    if data.error != null {
        return std::IoError.Corrupt
    }
    return data
}
```

Read the lines of a log you trust, of any length:

```kova
import std
import std::fs
import std::gzip

pub fn count_errors(path: String, io: std::Io) u64!std::IoError {
    let file: fs::FileReader = try fs::FileReader.open(path, io)
    let log = gzip::Reader<fs::FileReader>.new(own file, u64.MAX)
    var lines = std::BufferedReader<gzip::Reader<fs::FileReader>>.new(own log)
    var errors: u64 = 0
    for let line = try lines->read_line(64 * 1024, io) {
        if line.contains(" error ") {
            errors += 1
        }
    }
    return errors
}
```

Save what an uploaded `.gz` file holds to disk. The file appears only if all of it was right:

```kova
import std
import std::fs
import std::gzip
import std::http

pub fn save(body: own http::Body, path: String, io: std::Io) !std::IoError {
    var sent: http::Body = own body
    sent->keep_compressed()  // else a read of a body with a `content-encoding` fails
    var from = gzip::Reader<http::Body>.new(own sent, 100 * 1024 * 1024)
    var draft = try fs::Draft.open_private(path, io)
    var buf = [8192]u8.filled(0)
    for let part = try from->read(mut buf, io) {
        try draft->write(part, io)
    }
    try (own draft).finish(io)
}
```

Write a compressed file as its lines are made. It appears only once it is whole:

```kova
import std
import std::fs
import std::gzip

pub fn save_rows(rows: []String, path: String, io: std::Io) !std::IoError {
    let draft: fs::Draft = try fs::Draft.open(path, io)
    var out = gzip::Writer<fs::Draft>.new(own draft, std::CompressionLevel.Balanced)
    for row in rows {
        try out->write(row, io)
        try out->write("\n", io)
    }
    let whole: fs::Draft = try (own out).finish(io)
    try (own whole).finish(io)
}
```

A compressed request or answer of HTTP needs none of this: `try req->decompress_body(limit)` in a handler and `request->accept_compressed(limit)` on a client's request have the body read decoded (`kova doc http-tls`).

## Writing Files

- `fs::FileWriter.open(path, if_exists, io)` creates a missing file. `fs::IfExists.Truncate` empties an existing one, `.Append` writes at its end, `.Fail` fails with `AlreadyExists`. `w->write(bytes, io)` writes all or fails; `w.sync(io)` waits for the disk. No `flush`, no `close`.
- `std::BufferedWriter<W>.new(own w)` buffers any `std::Writer`; `out->flush(io)`. It must end in `try (own out).finish(io)` or `(own out).discard()`, else `unfinished-writer`. Each returns `W`, which must be ended too if it is an `fs::Draft`, an `http::Stream` or another such writer: `(own out).discard().discard()`. A failed write or flush can leave part of the output on the stream. Every later `write`, `flush` or `finish` returns that error without retrying.
- The buffer starts at 4 KiB. A write as large as the current buffer or larger goes straight through after any pending bytes. Smaller writes copy into the buffer. If one won't fit, the writer first sends the pending bytes and doubles the buffer up to 64 KiB. Neither a direct write nor `flush` grows it. `discard` drops up to 64 KiB of pending output.
- `fs::Draft.open(path, io)` replaces a file whole, crash-safe: write, then `try (own draft).finish(io)` or `(own draft).discard()` (same `unfinished-writer` rule). Keeps the old file's mode; writes through a symlink. `fs::Draft.open_private` makes it `0o600` and replaces a symlink instead: use it for secrets.
- `fs::RandomAccessFile.open(path, fs::IfMissing.Create, io)` (or `.Fail`): `read_exact_at`, `->write_at(offset, bytes, io)`, `->set_size(n, io)`, `sync`, `stat`. No position, no `seek`.
- What a call makes gets the OS's default permissions, `0o666` for a file and `0o777` for a directory less the umask. Each call that makes something has a `_mode` form that takes them, in octal, as `fs::chmod` does: `fs::FileWriter.open_mode(path, if_exists, 0o644, io)`, `fs::RandomAccessFile.open_mode(path, if_missing, mode, io)`, `fs::Draft.open_mode(path, mode, io)`, `fs::Lock.open_mode(path, mode, io)`, `fs::mkdir_mode(path, 0o755, io)`. The mode is applied less the umask (`0o644` under `0o077` is `0o600`), and only to what the call makes: an existing file keeps its mode, a draft that replaces a file takes that file's, and `mkdir_mode` gives it to every directory it makes, parents too. A mode past `0o777` panics. A simulated world's umask is `0o022`. For a secret, `Draft.open_private`, not `open_mode`.
- `hold try fs::Lock.open(path, io) { ... }`: an exclusive `flock` on `path` (created if missing) until the `}` (`kova doc ownership#cleanup`). `io.within(30s)` bounds the wait, `io.within(0s)` is a try-lock: it fails with `TimedOut` while another holds the lock, and there is no `try_lock` or `is_locked`. To act on that, test the open's error in an `if` that leaves and hold the lock on the next line, as `try_save` below does. A test checks that the lock is free with `testing::expect(fs::Lock.open(path, io.within(0s)).error == null)`, which lets go of it at once. Advisory: it binds only programs that take it.

```kova
import std
import std::fs

pub fn save(path: String, text: String, io: std::Io) !std::IoError {
    hold try fs::Lock.open("${path}.lock", io.within(30s)) {
        var draft = try fs::Draft.open(path, io)
        try draft->write(text, io)
        try (own draft).finish(io)
    }
}

// Saves unless another process holds the lock: false where one does.
pub fn try_save(path: String, text: String, io: std::Io) bool!std::IoError {
    let held: fs::Lock!std::IoError = fs::Lock.open("${path}.lock", io.within(0s))
    if held.error == std::IoError.TimedOut {
        return false
    }
    if held.error != null {
        return held.error
    }
    hold own held {
        var draft = try fs::Draft.open(path, io)
        try draft->write(text, io)
        try (own draft).finish(io)
    }
    return true
}
```

- What a crash keeps: a file's bytes once `w.sync(io)` returns; a change to a directory's names, a name made, renamed or removed, once `fs::sync_dir(dir, io)` returns, both directories for a move between them; until then a crash may undo it. `fs::rename` replaces `to` at once, so after a crash `to` names the old file or the new one, never nothing, and the new one whole if it was synced before the rename. `Draft.finish` does all of it for one file; a store that changes several names syncs each file, then the directory once. On a simulated world `sync_dir` only checks the path: a file is `NotDir`, nothing there `NotFound`.

```kova
import std
import std::fs

// Puts `bytes` in `dir` as the segment `name` and removes the segments `old`. Once it returns, a
// crash keeps the new segment and none of the old; before, the new one is whole or missing.
pub fn compact(dir: String, name: String, bytes: []u8, old: []String, io: std::Io) !std::IoError {
    var to = try fs::FileWriter.open("${dir}/${name}.tmp", fs::IfExists.Truncate, io)
    try to->write(bytes, io)
    try to.sync(io)
    try fs::rename("${dir}/${name}.tmp", "${dir}/${name}", io)
    for o in old {
        try fs::remove("${dir}/${o}", io)
    }
    try fs::sync_dir(dir, io)
}
```

## Directories

For operations relative to an open directory rather than its current path, use `try fs::Dir.open(path, io)`. It follows links at open. `dir.open_dir(name, io)` and `dir.open_reader(name, io)` take one child name and do not follow a link there. `dir.create_file(name, io)` fails with `AlreadyExists` even for a dangling link. `dir.create_locked_file(name, io)` keeps an exclusive lock during positional I/O.

`try stage.publish(name, dest, new_name, io)` moves an entry atomically without replacing an existing name. Stage in a different directory on the same filesystem. `publish_replace` allows replacement and works within one directory too.

For metadata on the open file even after a rename, use `try reader.snapshot(io)` (identity, size and times). `try reader.touch_atime(io)` sets its access time to now without changing its modification time. Both calls and `fs::Dir.open` give `Other` in a simulated world.

- Queries give null when nothing is there. `fs::stat(p, io) ?fs::Stat!std::IoError`: `kind`, `size`, `mode` (9 permission bits), `mtime`; follows links. `fs::lstat(p, io)` gives a link at the last name itself, `fs::Kind.Symlink`, a link to nothing too. No `exists`: `try fs::stat(p, io) != null`, or `try fs::lstat(p, io) != null` for a name that may be a link.
- `fs::readdir(dir, io)` gives `?List<fs::DirEntry>`: `name`, `kind`; sorted, no `.` or `..`.
- `fs::readlink(p, io)` and `fs::realpath(p, io)` give `?String`; `fs::same_file(a, b, io)`; `fs::cwd(io)` (no `chdir`).
- `fs::mkdir(p, io)` makes parents; an existing directory is fine. `fs::remove(p, io)`: a file, a link or an empty directory; nothing there is fine. `fs::remove_tree(p, io)` never follows links.
- `fs::rename(from, to, io)` (POSIX), `fs::symlink(target, p, io)`, `fs::chmod(p, 0o640, io)` (a decimal mode past `0o777`, as `644`, panics; `420` is `0o644`), `fs::set_mtime(p, mtime, io)` (a `std::Timestamp`, as `Stat.mtime` gives it back; the access time stays), `fs::mkdtemp(io)` (a new `0o700` directory you remove yourself).
- `fs::Walk.open(root, io)`, `walk->next(io)`: `?fs::WalkEntry!std::IoError`, sorted pre-order, null at the end. Each entry has `path`, `kind` and `depth`; the root itself isn't yielded. `walk->skip_children()` right after a directory skips its contents. A symlink at the root is followed; links below it aren't, even if one replaces a directory during the walk.
- `Walk.open` fails if it can't open or list the root. For a child directory, `next` gives the entry first. If opening or listing it then fails, `next` reports the error once and skips its descendants. Use `try` to stop at the first error, as below, or test the result's `.error` and report it with `walk.failed_path()` before stepping again. That path is a view; clone it if you need to keep it. `Cancelled` and `TimedOut` have no failed path and end the walk; later calls return null.

```kova
import std
import std::fs
import std::path

pub fn source_files(root: String, io: std::Io) List<String>!std::IoError {
    var found = List<String>.new()
    var walk = try fs::Walk.open(root, io)
    for let e = try walk->next(io) {
        if e.kind == fs::Kind.Dir && path::basename(e.path) == ".git" {
            walk->skip_children()
        } else if e.kind == fs::Kind.File && path::extension(e.path) == "kova" {
            found->push(e.path.clone())
        }
    }
    return found
}
```

## Paths

`std::path` is lexical (no `io`, no disk), `/`-separated, and never returns an empty path. On Windows it reads `\` as a separator too; see below.

| Call | Result | Example |
|---|---|---|
| `path::dirname(p)` | `String in p` | `"a/b.md"` to `"a"`; `"b.md"` to `"."` |
| `path::basename(p)` | `String in p` | `"a/b/"` to `"b"` |
| `path::extension(p)` | `?String in p` | `"a.tar.gz"` to `"gz"`; `".bashrc"` to null |
| `path::trim_extension(p)` | `String in p` | `"a/b.tar.gz"` to `"a/b.tar"` |
| `path::clean(p)` | `String` | `"a//./b/../c/"` to `"a/c"` |
| `path::is_absolute(p)` | `bool` | |
| `path::within(p, dir)` | `bool` | whole names of the clean forms: `within("src2", "src")` is false; `within("src", "src")` and `within("./src/a", "src/")` are true |
| `path::relative(p, dir)` | `?String` | `relative("a/b", "a/c")` is `"../b"` |
| `path::resolve(p, dir)` | `String` | `p` if absolute, else under `dir`; cleaned |
| `path::matches(pattern, name)` | `bool!path::PatternError` | glob against the whole name without cleaning it |
| `for d in path::ancestors(p)` | `String in p` | `"a/b"`, `"a"`, `"."` |

- To apply a glob to a path's last component, use `try path::matches("*.kova", path::basename(p))`. `*` and `?` never match `/`; `?` matches one UTF-8 code point. For ranges, negation, escapes, and malformed patterns, see `kova doc path::matches`.
- No `path::join`: `"${dir}/${name}"`, or `path::resolve(b, a)` when `b` may be absolute. Extensions have no dot: `== ".md"` is `dotted-extension`.
- Absolute path: `path::resolve(p, try fs::cwd(io))`. `within` is lexical; to confine untrusted paths, compare `fs::realpath` results. A prefix by bytes, as of a git ref, a key or a URL, is `x.starts_with("${dir}/")`.
- On Windows, write `/` as everywhere; `\` is read too, and what `clean`, `relative` and `resolve` build has `/`. `C:/`, `//server/share/`, `//?/C:/` and `/` are roots, so `C:/a` and `/a` are absolute; `C:a` isn't, and opens nothing. Names compare by bytes: `within("C:/A/b", "C:/a")` is false though Windows ignores case, so `true` always means inside but `false` isn't proof of outside. A check that keeps a path *out* of a directory must compare `fs::realpath` results. Where the directory may be `/`, use `path::resolve("a/b", dir)`: `"${dir}/a/b"` is then `//a/b`, the share `b` of a server `a`. In a `path::matches` pattern `\` quotes on Windows too: match against `path::clean(p)`.

## Flags

- `flags::Parser.with_program(args)` skips `args[0]`; `.without_program(args)` doesn't.
- `parser->next() ?flags::Argument!flags::FlagError` gives `Argument.Flag{ name }` or `Argument.Positional{ value }`. In the `Flag` arm, `arg.name` includes the leading dashes: match `"-o"` or `"--out"`, not `"o"` or `"out"`. `-vo` comes one flag at a time. After `--` all are positional and `parser.flags_ended()` is true.
- `parser->value()`: the attached value (`--out=x`, `-ox`, `-o=x`) or else the next argument, even `-5`; `MissingValue` if none. `parser->attached_value() ?String` never takes the next argument. An unread attached value is `UnexpectedValue`. `parser->remaining()`: the rest, verbatim.
- Your errors: `UnknownFlag{ flag }`, `InvalidValue{ flag, value, message }`, `UnexpectedArgument{ value }`, `Invalid{ message }`. A positional `-10` must come after `--`.

```kova
import std::flags

pub struct Options {
    out: String,
    files: List<String>,
}

pub fn parse_args(args: []String) Options!flags::FlagError {
    var parser = flags::Parser.with_program(args)
    var opts = Options{ out: "-", files: List<String>.new() }
    for let arg = try parser->next() {
        match arg {
            flags::Argument.Positional => opts.files->push(own arg.value)
            flags::Argument.Flag => {
                match arg.name {
                    "-o", "--out" => opts.out = try parser->value()
                    _ => return flags::FlagError.UnknownFlag{ flag: own arg.name }
                }
            }
        }
    }
    return opts
}
```

## Environment

- `env::get(name, io) ?String`, `env::all(io) Map<String, String>`. Read-only: no `setenv`; set a child's on its command (`cmd.env`). Tests: `sim.set_env(name, value)`.

## Processes

Set your program's own exit status by returning it from `main` (`kova doc io#main`).

Use `try process::find_program(name, io)` to look up a program on your `PATH` without starting it. It returns null if none is found.

- `var cmd = process::Command.new(program, args)`; fields `env` (`cmd.env->put(k, v)`, `->remove`, `->clear`), `cwd: ?String`, `own_group: bool`. No shell: `Command.new("sh", ["-c", script])`. `"${cmd}"` is shell-quoted.
- A `program` with `/` is a path, else looked up on the child's `PATH` (`UnknownProgram`).
- On Windows `\` makes a path too, a name without an end finds `.com`, `.exe`, `.bat`, `.cmd`, and arguments are quoted for the program, a batch file included: one it can't be given, such as a line's end, is `IoError.Other`. `cmd.env->clear()` leaves `SystemRoot`.
- If [Windows blocks the program](platforms.md#blocked-on-windows) at startup (error 225 or 4551), `cmd.run` and `process::Child.open` return `IoError.PermissionDenied`.
- `cmd.run(stdin, io) process::Output!std::IoError`: runs to the end, keeps all of `stdout` and `stderr`. `exit` is `Exit.Exited{ code }` or `Exit.Killed{ signal }`; a non-zero exit is data, not an error. If `io` stops, the child is killed and `run` fails: bound it with `io.within(d)`.
- If `s` is the signal in `Exit.Killed`, `${s}` writes its C name (e.g. `SIGTERM`), or `signal 34` for `Other{ number: 34 }`. For a shell-style exit status, use `128 + u32(s.number())`: `Exit.Killed{ signal: std::Signal.Terminate }` gives 143.
- Streams: `process::Stdin.Empty`, `.Bytes{ bytes }`, `.File{ file }`; `process::Stdout.Discard`, `.File{ file }`; `process::Stderr.Discard`, `.File{ file }`, `.Stdout` (`2>&1`). A file given is moved in.
- `process::Child.open(cmd, stdin, stdout, stderr, io)` runs alongside: `child->wait(io) process::Exit!std::IoError`, `child.signal(sig, io)`, `child.pid()`, `(own child).detach()`. Dropping a running `Child` kills it.
- Windows has no signals: `Kill` always works, and `Interrupt` and `Terminate` reach a child with `own_group` that shares this program's console, as Ctrl-Break. Anything else is `IoError.Other`, so portable code that asks a child to end sets `own_group` and has a `Kill` to fall back on. A crash there reads as `Exit.Killed` with the matching signal.
- `process::Pipe.open(io)` gives `reader` and `writer` files. Tests fake programs: `sim.set_program(path, fn)`.

```kova
import std
import std::process

pub enum GitError implements std::Error {
    Start {
        cause: std::IoError,
    },
    Failed {
        exit: process::Exit,
        stderr: String,
    },
}

// git exits 1 when the branch is missing: an answer, not a failure.
pub fn branch_exists(name: String, io: std::Io) bool!GitError {
    let git = process::Command.new("git", ["rev-parse", "-q", "--verify", "refs/heads/${name}"])
    let out: process::Output!std::IoError = git.run(process::Stdin.Empty, io.within(10s))
    if out.error != null {
        return GitError.Start{ cause: out.error }
    }
    if out.exit == process::Exit.Exited{ code: 0 } {
        return true
    }
    if out.exit == process::Exit.Exited{ code: 1 } {
        return false
    }
    return GitError.Failed{ exit: out.exit, stderr: out.stderr.trim().clone() }
}
```

### Read stdout and stderr Together

When you manage the child's pipes yourself, drain both before waiting. A child can fill either pipe and block before it closes the other. Use one reader per stream in a `taskgroup (io)` rather than polling file descriptors; see `kova doc concurrency#concurrent-streams`.

This example collects up to 64 KiB from each pipe. For live output, replace `read_all` with a `read` loop in each task and handle each piece as it arrives. The readers and `wait` share one deadline. With `own_group` set, dropping the child on error kills its process group.

```kova
import std
import std::fs
import std::process
import std::testing

fn collect(input: own fs::FileReader, io: std::Io) String!std::IoError {
    var stream: fs::FileReader = own input
    return try stream->read_all(65536, io)
}

fn main(io: std::Io) !std::IoError {
    let io_child: std::Io = io.within(5s)
    var cmd = process::Command.new("/bin/sh", ["-c", "printf out; printf err >&2"])
    cmd.own_group = true
    let out_pipe = try process::Pipe.open(io_child)
    let err_pipe = try process::Pipe.open(io_child)
    var child = try process::Child.open(
        cmd,
        process::Stdin.Empty,
        process::Stdout.File{ file: own out_pipe.writer },
        process::Stderr.File{ file: own err_pipe.writer },
        io_child,
    )
    let out: String
    let err: String
    taskgroup (io_child) {
        out = try spawn collect(own out_pipe.reader, io_child)
        err = try spawn collect(own err_pipe.reader, io_child)
    }
    let exit: process::Exit = try child->wait(io_child)
    testing::expect(exit == process::Exit.Exited{ code: 0 })
    testing::expect(out == "out")
    testing::expect(err == "err")
}
```

## Terminals

- `f.is_tty(io)` on a `fs::FileReader` or `fs::FileWriter`. `tty::Terminal.open(io)` opens `/dev/tty`, or on Windows the console (`NotFound` without one); a `std::Reader` and `std::Writer`. `t.size(io)` gives `tty::Size{ columns, rows }`. `t->read_line(longest, io)` and `t->read_secret(longest, io)` (unechoed) return `?String`, null at Ctrl-D.
- `hold try tty::Raw.open(mut t, io) { ... }`: keys as pressed; restored at the `}`, on panic (by the runtime), and on `SIGHUP`, `SIGINT`, `SIGQUIT` or `SIGTERM`. End raw output lines with `\r\n`.
- Tests: `sim.set_terminal(size)`, then `sim.set_stdin` types and `sim.stdout()` shows the screen.
