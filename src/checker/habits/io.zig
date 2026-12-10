//! I/O habits: other languages' files, streams, printing, exit, randomness and capabilities;
//! unfinished writers.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ast = @import("../../ast.zig");
const diag = @import("../../diag.zig");
const C = @import("../../checked.zig");
const Type = C.Type;
const Checker = @import("../../checker.zig").Checker;
const report = @import("../../checker.zig").report;
const LocalDecl = @import("../../checker.zig").Checker.LocalDecl;
const habits = @import("../habits.zig");
const Shape = habits.Shape;
const Flow = @import("../flow.zig").Flow;
const Tests = @import("../flow.zig").Tests;
const isCancelCall = @import("time.zig").isCancelCall;
const isCancelledHabit = @import("time.zig").isCancelledHabit;
const isDeadlineHabit = @import("time.zig").isDeadlineHabit;
const isTimedOutHabit = @import("time.zig").isTimedOutHabit;
const isUntilHabit = @import("time.zig").isUntilHabit;
const leave_fix = @import("time.zig").leave_fix;
const Clock = @import("time.zig").Clock;
const isFailureHabit = @import("net.zig").isFailureHabit;
const isPeerHabit = @import("net.zig").isPeerHabit;
const octalMode = @import("paths.zig").octalMode;
const hasName = @import("../helpers.zig").hasName;
const isNameByte = @import("../helpers.zig").isNameByte;
const isOneOf = @import("../helpers.zig").isOneOf;
const narrowed = @import("../helpers.zig").narrowed;
const stripParens = @import("../helpers.zig").stripParens;
const literalValue = @import("../loops.zig").literalValue;
const Ender = @import("../moves.zig").Ender;
const Move = @import("../moves.zig").Move;
const FileScope = @import("../tables.zig").FileScope;
const UsedUp = @import("../tables.zig").UsedUp;
const lastName = @import("../tables.zig").lastName;
const spelledIn = @import("../written_types.zig").spelledIn;
const Capability = @import("../types.zig").Capability;
const Types = @import("../types.zig").Types;
const Signature = @import("../tables.zig").Signature;
const callsOf = @import("../generics.zig").callsOf;
const generics = @import("../generics.zig");
const generator = @import("../types.zig").generator;
const testHeader = @import("../declarations.zig").testHeader;
const TypeRow = @import("types.zig").TypeRow;
const TypeFix = @import("types.zig").TypeFix;
const ImportRow = @import("types.zig").ImportRow;

pub const type_rows = [_]TypeRow{
    .{ .names = &.{ "System", "BlockingIo" }, .std_root = TypeFix.advice(main_given_fix) },
    .{ .names = &.{ "Random", "Rng" }, .std_root = TypeFix.advice(random_capability_fix), .bare = TypeFix.advice(random_capability_fix) },
    .{ .names = &.{"OsRng"}, .std_root = TypeFix.advice(secret_type_fix), .bare = TypeFix.advice(secret_type_fix) },
};

pub const import_rows = [_]ImportRow{
    .{ .names = &.{"pseudorandom"}, .match = .bare_or_std, .fix = .{ .advice = "replace this with `import std::random` and use `random::PredictableGenerator.new(seed)`" } },
    .{ .names = &.{ "rand", "rng", "rand_core" }, .match = .bare_or_std, .fix = .{ .advice = "write `import std::random`: use `random::PredictableGenerator.new(seed)` for predictable draws, or `random::below(n, io)` and `random::fill(mut buf, io)` when prediction is unsafe" } },
    .{ .names = &.{"bufio"}, .match = .last, .fix = .{ .advice = "remove this line: the buffered types are `std`'s, `std::BufferedReader<R>` and `std::BufferedWriter<W>`, generic over the stream each owns, which `import std` reaches" } },
};

/// What a `Checker.LocalDecl` holds about a local that holds a buffered writer: `l.unfinished`.
pub const LocalState = struct {
    /// A `let`, a `var` or an `own` parameter of a program that holds a
    /// `std::BufferedWriter`, which `finish`, `discard` or a move ends before it leaves
    /// its scope (see `unfinished`).
    writer: bool = false,
    /// For such a local that only may hold the writer, a `?std::BufferedWriter<W>` or a
    /// `std::BufferedWriter<W>!E`: the number of narrowings that reach the writer, 2
    /// for a `?std::BufferedWriter<W>!E`. Its flow is `gone` too on a path where it
    /// holds its null or its error, which has nothing to end (see `holdsNone`).
    wraps: u32 = 0,
};

pub const call_rows = [_]habits.Row{
    // C's `exit(1)`, Go's `os.Exit(1)`, Java's `System.exit(1)`, Node's `process.exit(1)`
    // and Rust's `std::process::exit(1)`.
    .{ .qualifiers = &.{ "", "*" }, .names = &.{"exit"}, .loose = true, .handler = exitCall },
    // Go and Python's permission argument, or Rust's mode on an options builder.
    .{ .qualifiers = &.{ "", "os" }, .names = &.{ "open", "openfile" }, .loose = true, .handler = privateOpenCall },
    .{ .module = "std::fs", .names = &.{ "open", "openfile" }, .loose = true, .handler = privateOpenCall },
    .{ .qualifiers = &.{"OpenOptions"}, .names = &.{"mode"}, .handler = privateOpenCall },
    // C and Python's update mode, and Rust's options builder.
    .{ .qualifiers = &.{ "", "os", "File" }, .names = &.{ "open", "openfile", "fopen" }, .loose = true, .handler = randomOpenCall },
    .{ .module = "std::fs", .names = &.{ "open", "openfile", "fopen" }, .loose = true, .handler = randomOpenCall },
    .{ .qualifiers = &.{"OpenOptions"}, .names = &.{ "new", "open" }, .handler = openOptionsCall },
    .{ .qualifiers = &.{ "", "os", "unistd" }, .names = &.{ "pread", "truncate", "ftruncate" }, .loose = true, .handler = positionalCall },
    .{ .module = "std::fs", .names = &.{ "pread", "truncate", "ftruncate" }, .loose = true, .handler = positionalCall },
    // Go's `os.ReadFile(path)` and `os.Create(path)`, Rust's `File::open(path)` and
    // `fs::read_to_string(path)`, and C's `fclose(f)`.
    .{ .qualifiers = &.{ "", "os", "ioutil", "File" }, .names = &FileHabit.names, .loose = true, .handler = fileCall },
    .{ .module = "std::fs", .names = &FileHabit.names, .loose = true, .handler = fileCall },
    // Standard streams are opened by functions on their file types.
    .{ .module = "std::fs", .names = &.{ "stdin", "stdout", "stderr" }, .handler = standardStreamCall },
    // Python's `atomic_write(path)`, Rust's `persist`, and their kin: an `fs::Draft`.
    .{ .qualifiers = &.{""}, .names = &draft_call_names, .loose = true, .handler = draftCall },
    .{ .module = "std::fs", .names = &draft_call_names, .loose = true, .handler = draftCall },
    .{ .module = "std::fs", .handler = fsCall },
    // Rust's `env::home_dir()`, Go's `os.UserHomeDir()`.
    .{ .module = "std::env", .names = &.{ "home", "homedir", "userhomedir" }, .loose = true, .handler = homeCall },
    // Go's `bufio.NewWriter(w)` and Rust's `bufio::new_writer(w)`.
    .{ .qualifiers = &.{"bufio"}, .handler = bufioCall },
    // Another language's draw: Zig's `std.crypto.random.int(u64)`, whose argument, a type,
    // is left unchecked; Rust's `OsRng.next_u64()` and `getrandom::u64()`, Python's
    // `secrets.token_hex(16)`, JavaScript's `crypto.randomUUID()` and Go's `rand.Text()`;
    // JavaScript's `Math.random()`; Go's `rand.Intn(n)`, Rust's `rand::thread_rng()` and
    // Zig's `DefaultPrng.init(seed)`; C's `rand()`, Python's `random()`, Linux's
    // `getrandom(…)` and BSD's `arc4random()`.
    .{ .qualifiers = &.{ "std.crypto.random", "crypto.random" }, .handler = secretUncheckedCall },
    .{ .qualifiers = &.{ "OsRng", "secrets", "getrandom" }, .handler = secretCall },
    .{ .qualifiers = &.{"crypto"}, .names = &.{ "random", "rand", "randombytes", "randbytes", "randomuuid", "uuid", "getrandomvalues", "randomint", "randomfill", "randomfillsync", "fillrandom", "securerandom", "token", "tokenhex", "tokenbytes", "tokenurlsafe" }, .loose = true, .handler = secretCall },
    .{ .qualifiers = &.{"rand"}, .names = &.{ "Text", "Read" }, .handler = secretCall },
    .{ .qualifiers = &.{ "Math", "math" }, .names = &.{"random"}, .handler = randomFloatCall },
    .{ .qualifiers = &.{ "rand", "DefaultPrng" }, .handler = randomCall },
    .{ .qualifiers = &.{""}, .names = &.{ "rand", "random", "thread_rng", "srand", "Float64", "Float32" }, .handler = randomCall },
    .{ .qualifiers = &.{""}, .names = &.{ "getrandom", "arc4random", "arc4random_uniform", "arc4random_buf" }, .handler = secretCall },
    .{ .qualifiers = &.{"Generator"}, .names = &.{"new"}, .handler = oldRandomConstructor },
    .{ .module = "std::random", .names = &.{"entropy"}, .handler = entropyCall },
    .{ .module = "std::random", .names = &.{ "random", "randrange", "randint", "shuffle", "choice", "sample" }, .handler = randomCall },
    // Python's `print(…)`, Swift's `println(…)`, Rust's `println!(…)`, Go's `fmt.Println(…)`
    // and JavaScript's `console.log(…)`.
    .{ .qualifiers = &.{ "", "fmt" }, .names = &.{ "println", "print", "eprintln", "eprint", "println!", "print!", "eprintln!", "eprint!", "printf", "puts" }, .loose = true, .handler = printCall },
    .{ .qualifiers = &.{"console"}, .names = &.{ "log", "error" }, .handler = printCall },
    // Another language's write to a standard stream it names, in an argument, as Go's
    // `fmt.Fprintln(os.Stderr, …)` and C's `fprintf(stderr, …)` and `fputs(text, stderr)`, or
    // in what it is called on, as Node's `process.stdout.write(…)`, Python's
    // `sys.stderr.write(…)`, Java's `System.err.println(…)` and Zig's `std.debug.print(…)`.
    .{ .qualifiers = &.{ "", "fmt" }, .names = &.{ "fprint", "fprintln", "fprintf", "fputs" }, .loose = true, .handler = streamWriteCall },
    .{ .qualifiers = &StreamWrite.receiver_names, .names = &.{ "write", "print", "println", "printf" }, .handler = streamWriteCall },
    // Rust's `io::stdout()` and `std::io::stdout()`: the stream as a value.
    .{ .qualifiers = &.{"io"}, .names = &.{ "stdin", "stdout", "stderr" }, .handler = standardStreamCall },
    // The `std::console` spellings and `testing` calls that read captured output.
    .{ .qualifiers = &.{"console"}, .names = &.{ "print", "eprint" }, .handler = consoleCall },
    .{ .module = "std::testing", .names = &.{ "printed", "eprinted", "stdout", "stderr" }, .handler = printedCall },
    .{ .module = "std::testing", .names = &.{ "set_env", "set_now", "set_parallelism", "set_program", "set_stdin", "set_terminal", "signal" }, .handler = fixtureCall },
    // What a stream's module lacks, as `stdout::write(bytes, io)`, `stdout::println(…)` or
    // Zig's `stdout.print(…)` with the module as a value; and C's and Rust's `stdin`.
    .{ .module = "std::stdout", .handler = stdoutCall },
    .{ .module = "std::stderr", .handler = stderrCall },
    .{ .qualifiers = &.{"stdin"}, .handler = stdinCall },
};

pub const method_rows = [_]habits.MethodRow{
    .{ .handler = standardStreamOn, .unless_field = false },
    .{ .handler = generatorHabit, .unless_field = false },
    .{ .handler = positionalMethodHabit },
    .{ .handler = fileMethodHabit },
    .{ .handler = streamMethodHabit },
};

pub const value_rows = [_]habits.ValueRow{.{ .handler = capability }};

pub const args_rows = [_]habits.ArgsRow{
    .{ .functions = &.{ "fs::FileReader.open", "fs::FileWriter.open", "fs::RandomAccessFile.open" }, .handler = randomOpenArgs },
    .{ .functions = &.{ "std::BufferedReader<R>.new", "std::BufferedReader<R>.read_line" }, .handler = longestHabit },
    .{ .functions = &.{ "stdout::print", "stderr::print" }, .handler = tuplePrint },
    .{ .functions = &.{ "random::below", "random::PredictableGenerator.below" }, .handler = positiveRandomBound },
};

fn exitCall(c: *Checker, s: Shape) habits.Error!bool {
    for (s.args) |a| try c.argAlone(a);
    try exitHabit(c, s.at, try s.what(c), s.args);
    return true;
}

fn fileCall(c: *Checker, s: Shape) habits.Error!bool {
    const a = try c.argsAlone(s.args);
    return fileHabit(c, s.at, try s.what(c), s.name, a.texts, a.types);
}

pub const open_options_why = "there is no options builder: the file's type says what it does, and `IfExists` or `IfMissing` says what happens at the open";
pub fn openOptionsFix(file: *const FileScope, arena: Allocator) ![]const u8 {
    const m = file.modules.find("std::fs").?;
    const fs = try file.fixModule(arena, m);
    return std.fmt.allocPrint(arena, "write `{0s}::FileReader.open(path, io)` to read, `{0s}::FileWriter.open(path, if_exists, io)` to write, or `{0s}::RandomAccessFile.open(path, {0s}::IfMissing.Fail, io)` to read and write at offsets (`Create` to make a missing file); a mode for a file they make is `open_mode`'s, as `{0s}::FileWriter.open_mode(path, if_exists, 0o644, io)`{1s}", .{ fs.name, try fs.hint(arena) });
}

fn openOptionsCall(c: *Checker, s: Shape) habits.Error!bool {
    _ = try c.argsAlone(s.args);
    try c.report(s.missingAt(), "file-habit", open_options_why, try c.print("{s}{s}", .{ try openOptionsFix(c.file, c.arena), try c.ioFix() }));
    return true;
}

fn privateOpenCall(c: *Checker, s: Shape) habits.Error!bool {
    const builder = std.mem.eql(u8, s.name, "mode");
    const mode: usize = if (builder) 0 else 2;
    if (s.args.len != mode + 1) return false;
    const arg = stripParens(s.args[mode]);
    // The parser reports Go's leading zero and leaves a bad literal. Still give the
    // right open-file advice for the octal spelling, rather than the generic open fix.
    const go_octal = !builder and habits.eqlLoose(s.name, "openfile") and arg.kind == .bad and std.mem.eql(u8, c.source(arg), "0600");
    if (!go_octal and literalValue(arg) != 0o600) return false;
    const a = try c.argsAlone(s.args);
    const m = c.file.modules.find("std::fs").?;
    const fs = try c.file.fixModule(c.arena, m);
    try c.report(s.args[mode].start, "file-habit", "a mode on open would not make an existing file private", try c.print("open `{s}::Draft.open_private({s}, io)`, write the bytes and finish the draft to replace the path with a `0o600` file{s}{s}", .{ fs.name, if (builder) "path" else a.texts[0], try fs.hint(c.arena), try c.ioFix() }));
    return true;
}

fn isUpdateMode(args: []const *ast.Expr) bool {
    if (args.len < 2) return false;
    const mode = stripParens(args[1]).kind;
    return mode == .string and isOneOf(mode.string, &.{ "r+", "rb+", "r+b" });
}

fn randomOpenCall(c: *Checker, s: Shape) habits.Error!bool {
    if (!isUpdateMode(s.args)) return false;
    const a = try c.argsAlone(s.args);
    try updateMode(c, s.at, a.texts, a.types);
    return true;
}

fn randomOpenArgs(c: *Checker, call: habits.Args) habits.Error!bool {
    if (!isUpdateMode(call.args)) return false;
    const a = try c.argsAlone(call.args);
    try updateMode(c, call.args[1].start, a.texts, a.types);
    return true;
}

fn updateMode(c: *Checker, at: u32, texts: []const []const u8, types: []const Type) !void {
    const given_io = texts.len >= 3 and c.table.list.capability(types[2]) == .io;
    const m = c.file.modules.find("std::fs").?;
    const fs = try c.file.fixModule(c.arena, m);
    try c.report(at, "file-habit", "a mode like `r+` shares a file position; a file read and written at offsets is an `fs::RandomAccessFile`", try c.print("write `{0s}::RandomAccessFile.open({1s}, {0s}::IfMissing.Fail, {2s})`, which keeps the file or fails if it is missing; use `Create` to make a missing file{3s}{4s}", .{ fs.name, texts[0], if (given_io) texts[2] else "io", try fs.hint(c.arena), if (given_io) "" else try c.ioFix() }));
}

fn positionalCall(c: *Checker, s: Shape) habits.Error!bool {
    const a = try c.argsAlone(s.args);
    const head = if (a.texts.len > 0) a.texts[0] else "file";
    const read = habits.eqlLoose(s.name, "pread");
    const message = if (read) "a positional read fills the buffer or gives `UnexpectedEof`" else "resizing a file acts on an open `fs::RandomAccessFile`, not its path";
    const fix = if (read)
        try c.print("write `{s}.read_exact_at(offset, mut buf, io)` on an `fs::FileReader` or `fs::RandomAccessFile`", .{head})
    else
        "open it with `fs::RandomAccessFile.open(path, fs::IfMissing.Fail, io)`, then write `file->set_size(size, io)`";
    try c.report(s.missingAt(), "file-habit", try c.print("{s}: {s}", .{ try s.missing(c), message }), fix);
    return true;
}

fn standardStreamCall(c: *Checker, s: Shape) habits.Error!bool {
    const a = try c.argsAlone(s.args);
    try c.reportFix(s.missingAt(), "unknown-function", try c.print("{s}: a standard stream is made by a function on its type, as every value is, so the call names the type and the direction", .{try s.missing(c)}), try streamFix(c, s.e, StandardStream.of(s.name).?, a.texts));
    return true;
}

/// A function `std::fs` lacks, as `fs::copy(a, b, io)`, which no row before names: what
/// it holds.
fn fsCall(c: *Checker, s: Shape) habits.Error!bool {
    _ = try c.argsAlone(s.args);
    try c.report(s.missingAt(), "unknown-function", try s.missing(c), "a file is opened with `fs::FileReader.open(path, io)` to read or `fs::FileWriter.open(path, if_exists, io)` to write, or `fs::Draft.open(path, io)` to replace it whole, or `fs::RandomAccessFile.open(path, if_missing, io)` for offsets, and its own functions read or write it; the functions on names are `fs::stat`, `lstat`, `readdir`, `readlink`, `realpath`, `same_file`, `cwd`, `mkdir`, `mkdtemp`, `remove`, `remove_tree`, `rename`, `symlink`, `chmod` and `set_mtime`, each taking `io`");
    return true;
}

/// Another language's names for writing a file replaced whole, as Python's
/// `atomic_write(path)`, compared loosely.
const draft_call_names = [_][]const u8{ "atomicwrite", "writeatomic", "atomicwritefile", "writefileatomic", "persist" };

/// What a file replaced whole is, for a message of another language's way to write one
/// (design/effects.md, Effects).
pub const draft_what = "a file replaced whole, which a reader sees old or new and never a part of, after a crash too, is written through an `fs::Draft`";

/// Whether `last`, a name `std::fs` doesn't have, is another language's type for a file
/// replaced whole, as Zig's `AtomicFile`, compared ignoring case and `_`.
pub fn isDraftHabit(last: []const u8) bool {
    return habits.isOneOfLoose(last, &.{ "atomicfile", "atomicwriter", "atomicwrite" });
}

/// Python's `atomic_write(path, text)`, `fs::atomic_write(path, bytes, io)` and their kin: an
/// `fs::Draft` opened, written and finished, on three lines.
fn draftCall(c: *Checker, s: Shape) habits.Error!bool {
    const a = try c.argsAlone(s.args);
    var given: [2][]const u8 = .{ "path", "bytes" };
    var n: usize = 0;
    var x: ?[]const u8 = null;
    for (a.texts, a.types) |text, t| {
        if (c.table.list.capability(t) != null) {
            x = text;
        } else if (n < 2) {
            given[n] = text;
            n += 1;
        }
    }
    const end = if (x == null) try c.ioFix() else "";
    const draft = try c.freshNamed("draft");
    try c.report(s.missingAt(), "unknown-function", try c.print("{s}: {s}", .{ try s.missing(c), draft_what }), try c.print("open one, `var {s} = try fs::Draft.open({s}, {s})`, write it, `try {s}->write({s}, {s})`, and put it in place, `try (own {s}).finish({s})`{s}{s}", .{ draft, given[0], x orelse "io", draft, given[1], x orelse "io", draft, x orelse "io", try c.file.importIt(c.arena, c.file.modules.find("std::fs").?), end }));
    return true;
}

fn homeCall(c: *Checker, s: Shape) habits.Error!bool {
    const a = try c.argsAlone(s.args);
    const given = a.texts.len == 1;
    try c.reportEdit(s.missingAt(), "unknown-function", try c.print("{s}: the home directory is the environment variable `HOME`", .{try s.missing(c)}), .{ .start = s.e.start, .end = s.e.end, .text = try c.print("env::get(\"HOME\", {s})", .{if (given) a.texts[0] else "io"}), .note = ", a `?String`, null where `HOME` isn't set", .import = "std::env", .io = !given });
    return true;
}

fn bufioCall(c: *Checker, s: Shape) habits.Error!bool {
    for (s.args) |a| try c.argAlone(a);
    return streamHabit(c.diags, c.src, s.at, try s.what(c), s.qualifier, s.name, false);
}

fn secretUncheckedCall(c: *Checker, s: Shape) habits.Error!bool {
    try secretHabit(c, s);
    return true;
}

fn secretCall(c: *Checker, s: Shape) habits.Error!bool {
    for (s.args) |a| try c.argAlone(a);
    try secretHabit(c, s);
    return true;
}

fn randomCall(c: *Checker, s: Shape) habits.Error!bool {
    for (s.args) |a| try c.argAlone(a);
    const fix: []const u8 = if (isOneOf(s.name, &.{ "thread_rng", "rng", "srand", "init", "New", "NewPCG" }))
        "construct `random::PredictableGenerator.new(seed)` once; use `random::seed(io)` for a fresh seed"
    else if (isOneOf(s.name, &.{ "Intn", "IntN", "N", "randrange", "randint" }))
        "for a predictable integer in [0, n), use `rng->below(n)`; if prediction is unsafe, use `random::below(n, io)` with live `io`. For other intervals, draw a positive span that fits the type and add the lower bound; include the last value in the span for an inclusive range"
    else if (isOneOf(s.name, &.{ "Float64", "Float32" }) or (hasName(s.qualifier, "random") and hasName(s.name, "random")))
        float_random_fix
    else if (isOneOf(s.name, &.{ "shuffle", "Shuffle", "choice", "Choice", "sample" }))
        collections_random_fix
    else
        "for a predictable draw, make `random::PredictableGenerator.new(seed)` and use `rng->next_u64()` or `rng->below(n)`; if prediction is unsafe, use `random::below(n, io)` or `random::fill(mut buf, io)` with live `io`";
    try randomMissing(c, s, fix);
    return true;
}

const float_random_fix = "for a predictable draw in [0, 1), use `rng->next_f64()` or `rng->next_f32()` on a `random::PredictableGenerator`";
const collections_random_fix = "on a `random::PredictableGenerator`, use `rng->shuffle(mut xs)` to reorder in place or `rng->choose(xs)` for an optional view. For sampling without replacement, shuffle and take a prefix";
fn entropyFix(arena: Allocator, file: *const FileScope, m: u32) ![]const u8 {
    const bind = try file.fixModule(arena, m);
    const import = if (try bind.importLine(arena)) |line| try std.fmt.allocPrint(arena, ". Add `{s}`", .{line}) else "";
    return std.fmt.allocPrint(arena, "use `{0s}::seed(io)` for a generator seed, `{0s}::below(n, io)` for a bounded draw, or `{0s}::fill(mut buf, io)` for bytes{1s}", .{ bind.name, import });
}

fn randomFloatCall(c: *Checker, s: Shape) habits.Error!bool {
    for (s.args) |a| try c.argAlone(a);
    try randomMissing(c, s, float_random_fix);
    return true;
}

fn randomMissing(c: *Checker, s: Shape, fix: []const u8) !void {
    const add_import = !c.file.imported(c.file.modules.find("std::random").?);
    try c.report(s.missingAt(), "unknown-function", try s.missing(c), if (add_import) try c.print("{s}. Add `import std::random`", .{fix}) else fix);
}

fn entropyCall(c: *Checker, s: Shape) habits.Error!bool {
    for (s.args) |a| try c.argAlone(a);
    const m = s.module orelse c.file.modules.find("std::random").?;
    try c.report(s.missingAt(), "unknown-function", try s.missing(c), try entropyFix(c.arena, c.file, m));
    return true;
}

fn oldRandomConstructor(c: *Checker, s: Shape) habits.Error!bool {
    if (s.form != .dot or s.module != null) return false;
    for (s.args) |a| try c.argAlone(a);
    try c.report(s.at, "unknown-type", try c.print("there is no type `{s}` here", .{s.qualifier}), generator_fix);
    return true;
}

fn positiveRandomBound(c: *Checker, a: habits.Args) habits.Error!bool {
    if (a.args.len != (if (a.receiver == null) @as(usize, 2) else 1)) return false;
    // A bare nonpositive literal is wrong even if nothing gives it a type. Typed
    // arguments get the ordinary type checks first, then the checked-value check.
    const arg = stripParens(a.args[0]);
    if (arg.kind != .int or literalValue(arg).? > 0) return false;
    for (a.args) |x| try c.argAlone(x);
    try badRandomBound(c, a.args[0].start);
    return true;
}

pub fn checkedRandomBound(c: *Checker, sig: Signature, args: []const *ast.Expr, values: []const *C.Expr) !bool {
    if (!sig.src.in_std or !isOneOf(sig.name, &.{ "random::below", "random::PredictableGenerator.below" })) return false;
    const n = values[0];
    if (!n.type.isInt() or n.kind != .int or n.kind.int > 0) return false;
    try badRandomBound(c, args[0].start);
    return true;
}

fn badRandomBound(c: *Checker, at: u32) !void {
    try c.report(at, "random-bound", "`below` needs a positive bound: [0, n) is empty here", "pass a bound greater than zero; if the bound comes from a collection, check that it isn't empty first");
}

/// A habit that prints: to standard error when its name starts with `e`, and with a
/// newline when it has `ln` or is `puts`, `console.log` or `console.error`.
fn printCall(c: *Checker, s: Shape) habits.Error!bool {
    const newline = std.mem.indexOf(u8, s.name, "ln") != null or isOneOf(s.name, &.{ "puts", "log", "error" });
    try printHabit(c, s.e, try s.what(c), s.args, newline, std.ascii.toLower(s.name[0]) == 'e');
    return true;
}

/// A write to a standard stream another language names, in what it is called on or in an
/// argument, which the fix drops: the print habit's, to that stream.
fn streamWriteCall(c: *Checker, s: Shape) habits.Error!bool {
    var args = s.args;
    const to_err = StreamWrite.receiver(s.qualifier) orelse found: {
        if (args.len == 0) return false;
        if (StreamWrite.argument(c.source(stripParens(args[0])))) |err| {
            args = args[1..];
            break :found err;
        }
        if (StreamWrite.argument(c.source(stripParens(args[args.len - 1])))) |err| {
            args = args[0 .. args.len - 1];
            break :found err;
        }
        return false;
    };
    try printHabit(c, s.e, try s.what(c), args, std.mem.indexOf(u8, s.name, "ln") != null, to_err);
    return true;
}

/// Another language's names of a standard stream, written to.
const StreamWrite = struct {
    /// What a write to a standard stream is called on, and whether it is standard error:
    /// `sys.stderr` of `sys.stderr.write(text)`, and Zig's `std.debug`, whose `print` writes
    /// there.
    const receivers = [_]struct { []const u8, bool }{
        .{ "process.stdout", false }, .{ "process.stderr", true }, .{ "sys.stdout", false }, .{ "sys.stderr", true },
        .{ "System.out", false },     .{ "System.err", true },     .{ "std.debug", true },
    };

    /// The names of `receivers`, for a row.
    const receiver_names = blk: {
        var out: [receivers.len][]const u8 = undefined;
        for (receivers, &out) |r, *o| o.* = r[0];
        break :blk out;
    };

    /// Whether `qualifier`, one of `receivers`, is standard error; null for none.
    fn receiver(qualifier: []const u8) ?bool {
        for (receivers) |r| if (std.mem.eql(u8, r[0], qualifier)) return r[1];
        return null;
    }

    /// Whether `x`, an argument that names a standard stream by its last name, as
    /// `os.Stderr`, `stderr` or `io::stderr()`, names standard error; null for another.
    fn argument(x: []const u8) ?bool {
        var last = std.mem.trimEnd(u8, x, "()");
        if (std.mem.lastIndexOfAny(u8, last, ".:")) |k| last = last[k + 1 ..];
        if (std.ascii.eqlIgnoreCase(last, "stderr")) return true;
        if (std.ascii.eqlIgnoreCase(last, "stdout")) return false;
        return null;
    }
};

/// Fixes `console::print` and `console::eprint` to name the stream: `stdout::print`
/// or `stderr::print`. Neither returns an error, so the fix also removes any `try`.
fn consoleCall(c: *Checker, s: Shape) habits.Error!bool {
    for (s.args) |a| try c.argAlone(a);
    const err = std.mem.eql(u8, s.name, "eprint");
    const new = if (err) "stderr::print" else "stdout::print";
    var start = s.e.start;
    const before = std.mem.trimEnd(u8, c.src.text[0..start], " ");
    if (err and std.mem.endsWith(u8, before, "try") and (before.len == 3 or !isNameByte(before[before.len - 4]))) start = @intCast(before.len - 3);
    const message = try c.print("there is no `{s}`: printing is named after its stream, `stdout::print(text, io)` for standard output and `stderr::print(text, io)`, which can't fail, for standard error", .{try s.what(c)});
    const rest = c.src.text[s.name_at + s.name.len .. s.e.end];
    const module = if (err) "std::stderr" else "std::stdout";
    try c.reportFix(s.at, "print", message, try c.callFix(.{ .start = start, .end = s.e.end, .text = try c.print("{s}{s}", .{ new, rest }), .import = module }, c.stdRet(module, "print")));
    return true;
}

/// Capture belongs to the fixture, not the I/O handle.
fn printedCall(c: *Checker, s: Shape) habits.Error!bool {
    const a = try c.argsAlone(s.args);
    const new = if (std.mem.eql(u8, s.name, "eprinted") or std.mem.eql(u8, s.name, "stderr")) "stderr" else "stdout";
    const why = try c.print("{s}: read simulated output from the world with `sim.stdout()` or `sim.stderr()`", .{try s.missing(c)});
    if (a.types.len == 1 and c.table.list.isTestingWorld(a.types[0])) {
        try c.reportEdit(s.missingAt(), "unknown-function", why, .of(s.e, try c.print("{s}.{s}()", .{ a.texts[0], new })));
    } else try c.report(s.missingAt(), "unknown-function", why, try c.print("take `sim: testing::World` for a simulated test, and read `sim.{s}()`; the real OS has no captured output", .{new}));
    return true;
}

/// Fixes free fixture calls by making the last argument, the world, the receiver.
fn fixtureCall(c: *Checker, s: Shape) habits.Error!bool {
    const a = try c.argsAlone(s.args);
    const n = if (isOneOf(s.name, &.{ "set_env", "set_program" })) @as(usize, 2) else 1;
    const why = try c.print("{s}: `{s}` is a method on the simulated world", .{ try s.missing(c), s.name });
    if (s.args.len == n + 1 and stripParens(s.args[n]).kind == .name and c.table.list.isTestingWorld(a.types[n])) {
        const args = try std.mem.join(c.arena, ", ", a.texts[0..n]);
        try c.reportEdit(s.missingAt(), "unknown-function", why, .of(s.e, try c.print("{s}.{s}({s})", .{ a.texts[n], s.name, args })));
    } else {
        try c.report(s.missingAt(), "unknown-function", why, try c.print("call `sim.{s}(…)` on a `testing::World`, not on its `std::Io`", .{s.name}));
    }
    return true;
}

fn stdoutCall(c: *Checker, s: Shape) habits.Error!bool {
    return streamModuleCall(c, s, false);
}

fn stderrCall(c: *Checker, s: Shape) habits.Error!bool {
    return streamModuleCall(c, s, true);
}

/// A call of `std::stdout` or, with `err`, `std::stderr`, by a name it lacks, as
/// `stdout::write(bytes, io)`, or with the module as a value, as `stdout->write(…)`: each
/// module holds `print` alone, and the stream as a value is a file (design/effects.md, Streams). Another print, as `stdout::println(…)`, gets `print`'s fix, and so does Zig's
/// `stdout.print("{d}\n", .{n})`, its values in a `.{…}`. Another `stdout.print(…)`, a
/// function the module has, is left to the error of a module's function called with `.`.
fn streamModuleCall(c: *Checker, s: Shape, err: bool) habits.Error!bool {
    if (std.mem.eql(u8, s.name, "print") and !hasTuple(s.args)) return false;
    if (std.mem.indexOf(u8, s.name, "print") != null or habits.eqlLoose(s.name, "puts")) {
        const newline = std.mem.indexOf(u8, s.name, "ln") != null or habits.eqlLoose(s.name, "puts");
        try printHabit(c, s.e, try s.what(c), s.args, newline, err);
        return true;
    }
    const a = try c.argsAlone(s.args);
    const module = if (err) "stderr" else "stdout";
    const value = if (s.form == .path)
        try c.print("`std::{s}` has no function `{s}`: it holds `print(text, io)` alone", .{ module, s.name })
    else
        try c.print("`{s}` is a module, `std::{s}`, and no value: it holds `print(text, io)` alone", .{ module, module });
    const made = try c.print("fs::FileWriter.{s}(io)", .{module});
    const import_fs = try c.file.importIt(c.arena, c.file.modules.find("std::fs").?);
    if (std.ascii.eqlIgnoreCase(s.name, "flush")) {
        try c.report(s.missingAt(), "unknown-function", try c.print("{s}, and each print is one write, with nothing held back", .{value}), try c.print("remove the call; to write in fewer, larger writes, give the stream to a buffered writer, `var out = std::BufferedWriter<fs::FileWriter>.new({s})`, which has `out->flush(io)`{s}", .{ made, import_fs }));
        return true;
    }
    const text = if (a.texts.len > 0 and a.types[0] == .string) a.texts[0] else "text";
    try c.report(s.missingAt(), "unknown-function", try c.print("{s}, and the stream as a value, to buffer, flush or pass on, is a file, `{s}`", .{ value, made }), try c.print("write `{s}{s}::print({s}, io)`; or make the stream a value, `var out = {s}`, and write to it, `try out->write(bytes, io)`{s}", .{ if (err) "" else "try ", module, text, made, import_fs }));
    return true;
}

/// A call of `stdin`, which names no module, as C's `stdin` or Rust's
/// `stdin().read_line(…)` written `stdin::read_line(…)`: standard input is a file,
/// `fs::FileReader.stdin(io)`, read as any file is (design/effects.md, Streams).
fn stdinCall(c: *Checker, s: Shape) habits.Error!bool {
    for (s.args) |a| try c.argAlone(a);
    const lower = try std.ascii.allocLowerString(c.arena, s.name);
    const import_fs = try c.file.importIt(c.arena, c.file.modules.find("std::fs").?);
    const lines = "a line at a time through a buffered reader: `var input = std::BufferedReader<fs::FileReader>.new(fs::FileReader.stdin(io))`, then `try input->read_line(4096, io)` for each, 4096 the longest line it may send";
    const whole = "whole: `var from = fs::FileReader.stdin(io)`, then `let text = try from->read_all(1024 * 1024, io)`";
    const fix = if (std.mem.indexOf(u8, lower, "line") != null or std.mem.indexOf(u8, lower, "scan") != null)
        try c.print("read it {s}{s}", .{ lines, import_fs })
    else if (std.mem.indexOf(u8, lower, "all") != null or std.mem.indexOf(u8, lower, "end") != null or std.mem.indexOf(u8, lower, "string") != null)
        try c.print("read it {s}{s}", .{ whole, import_fs })
    else
        try c.print("read it {s}; or {s}{s}", .{ lines, whole, import_fs });
    try c.report(s.at, "unknown-module", try c.print("there is no `{s}`: standard input is a file, `fs::FileReader.stdin(io)`, read as any file is", .{try s.what(c)}), fix);
    return true;
}

/// Reports `name`, at `e`, a standard stream's name read as a value where nothing of that
/// name is visible: `stdout` and `stderr` are modules, whose one function is `print`, and
/// `stdin` is nothing; the stream as a value is a file (design/effects.md, Streams).
/// Returns whether it did.
pub fn streamName(c: *Checker, e: *const ast.Expr, name: []const u8) habits.Error!bool {
    const stream = StandardStream.of(name) orelse return false;
    const m = c.file.lookup(name);
    if (m) |k| if (!std.mem.eql(u8, c.file.modules.path(k), try c.print("std::{s}", .{name}))) return false;
    const message = if (m != null)
        try c.print("`{s}` is a module, whose one function is `{s}::print(text, io)`, and no value: the stream as a value, to buffer, flush or pass on, is a file, `{s}(io)`", .{ name, name, stream.made })
    else
        try c.print("there is no `{s}`: standard input as a value is a file, `{s}(io)`", .{ name, stream.made });
    try c.reportEdit(e.start, if (m != null) "not-a-value" else "unknown-name", message, .{ .start = e.start, .end = e.end, .text = try c.print("{s}(io)", .{stream.made}), .import = "std::fs", .io = true });
    return true;
}

/// Reports `e`, `q.name`, another language's standard stream as a value, as Go's `os.Stdout`
/// or Python's `sys.stderr`, where `q` names no value, type or module this file imports
/// (`moduleDotName` decides): the stream as a value is a file (design/effects.md, Streams). Returns whether it did.
pub fn streamField(c: *Checker, e: *const ast.Expr) habits.Error!bool {
    const f = e.kind.field;
    if (f.arrow != null or f.colons) return false;
    const stream = StandardStream.of(try std.ascii.allocLowerString(c.arena, f.name.text)) orelse return false;
    try c.reportEdit(e.start, "unknown-name", try c.print("there is no `{s}`: a standard stream as a value, to buffer, flush or pass on, is a file, `{s}(io)`", .{ c.source(e), stream.made }), .{ .start = e.start, .end = e.end, .text = try c.print("{s}(io)", .{stream.made}), .import = "std::fs", .io = true });
    return true;
}

/// `stdout::print("{d}\n", .{n}, io)`: Zig's values in a `.{…}`, which go in the text.
fn tuplePrint(c: *Checker, a: habits.Args) habits.Error!bool {
    if (!hasTuple(a.args)) return false;
    try printHabit(c, a.e, null, a.args, false, std.mem.indexOf(u8, a.sig.name, "stderr") != null);
    return true;
}

fn hasTuple(args: []const *ast.Expr) bool {
    for (args) |x| if (x.kind == .tuple) return true;
    return false;
}

/// `fs::FileReader.stdout(io)`: a standard stream made on the file type of the other direction.
fn standardStreamOn(c: *Checker, m: habits.Method) habits.Error!bool {
    if (!m.on_type) return false;
    const stream = StandardStream.of(m.name.text) orelse return false;
    const info = c.table.types()[m.s];
    if (!info.src.in_std or !(std.mem.eql(u8, info.name, "fs::FileReader") or std.mem.eql(u8, info.name, "fs::FileWriter"))) return false;
    const a = try c.argsAlone(m.args);
    try c.reportFix(m.name.start, "unknown-function", try c.print("`{s}` has no function `{s}`: {s}", .{ try c.named(info), m.name.text, stream.why }), try streamFix(c, m.e, stream, a.texts));
    return true;
}

/// A capability's functions are `std`'s own: a program does I/O through a module's. It
/// calls two, `cancelled()` and `timed_out()`, and narrows an `io` with `within` and `until`
/// (design/concurrency.md, Limits and stops, provisional).
fn capability(c: *Checker, e: *const ast.Expr, t: Type) habits.Error!bool {
    const call = e.kind.method_call;
    const name = call.name.text;
    if (c.src.in_std) return false;
    const cap = c.table.list.capability(t) orelse return false;
    if (cap.publicMethod(name) or (cap == .cpu and std.mem.eql(u8, name, "within"))) return false;
    if (std.mem.eql(u8, name, "hash") and c.compilerHashes(t)) return false;
    for (call.args) |a| try c.argAlone(a);
    try capabilityCall(c, e, cap);
    return true;
}

/// A function of `std::Io`, which only `std` calls, and the function a program calls in its
/// place (design/effects.md, Effects).
pub const RawIo = struct {
    name: []const u8,
    /// The module of the function to call, which the fix imports.
    module: []const u8,
    /// The call to write, where `{x}` is the capability as the call names it, and `{first}`
    /// and `{second}` its first and second arguments.
    call: []const u8,
    /// The function as a value, and its type, for a fix that names it.
    value: []const u8,
    type: []const u8,

    pub const all = [_]RawIo{
        .{ .name = "write_out", .module = "std::stdout", .call = "`stdout::print({first}, {x})`", .value = "stdout::print", .type = "fn(String, std::Io) !std::IoError" },
        .{ .name = "write_err", .module = "std::stderr", .call = "`stderr::print({first}, {x})`", .value = "stderr::print", .type = "fn(String, std::Io)" },
        .{ .name = "env", .module = "std::env", .call = "`env::get({first}, {x})`", .value = "env::get", .type = "fn(String, std::Io) ?String" },
        .{ .name = "file_open", .module = "std::fs", .call = "`fs::FileReader.open(path, {x})` to read, or `fs::FileWriter.open(path, fs::IfExists.Truncate, {x})` to write", .value = "fs::FileReader.open", .type = "fn(String, std::Io) fs::FileReader!std::IoError" },
        .{ .name = "file_read_all", .module = "std::fs", .call = "`from->read_all(1024 * 1024, {x})`, on an `fs::FileReader`", .value = "fs::FileReader.read_all", .type = "fn(mut fs::FileReader, usize, std::Io) String!std::IoError" },
        .{ .name = "file_write", .module = "std::fs", .call = "`to->write(bytes, {x})`, on an `fs::FileWriter`", .value = "fs::FileWriter.write", .type = "fn(mut fs::FileWriter, []u8, std::Io) !std::IoError" },
        .{ .name = "file_sync", .module = "std::fs", .call = "`to.sync({x})`, on an `fs::FileWriter`", .value = "fs::FileWriter.sync", .type = "fn(fs::FileWriter, std::Io) !std::IoError" },
        .{ .name = "cwd", .module = "std::fs", .call = "`fs::cwd({x})`", .value = "fs::cwd", .type = "fn(std::Io) String!std::IoError" },
        .{ .name = "realpath", .module = "std::fs", .call = "`fs::realpath({first}, {x})`", .value = "fs::realpath", .type = "fn(String, std::Io) ?String!std::IoError" },
        .{ .name = "stat", .module = "std::fs", .call = "`fs::stat({first}, {x})`", .value = "fs::stat", .type = "fn(String, std::Io) ?fs::Stat!std::IoError" },
        .{ .name = "readdir", .module = "std::fs", .call = "`fs::readdir({first}, {x})`", .value = "fs::readdir", .type = "fn(String, std::Io) ?List<fs::DirEntry>!std::IoError" },
        .{ .name = "mkdir", .module = "std::fs", .call = "`fs::mkdir({first}, {x})`", .value = "fs::mkdir", .type = "fn(String, std::Io) !std::IoError" },
        .{ .name = "remove", .module = "std::fs", .call = "`fs::remove({first}, {x})`", .value = "fs::remove", .type = "fn(String, std::Io) !std::IoError" },
        .{ .name = "remove_tree", .module = "std::fs", .call = "`fs::remove_tree({first}, {x})`", .value = "fs::remove_tree", .type = "fn(String, std::Io) !std::IoError" },
        .{ .name = "rename", .module = "std::fs", .call = "`fs::rename({first}, {second}, {x})`", .value = "fs::rename", .type = "fn(String, String, std::Io) !std::IoError" },
        .{ .name = "symlink", .module = "std::fs", .call = "`fs::symlink({first}, {second}, {x})`", .value = "fs::symlink", .type = "fn(String, String, std::Io) !std::IoError" },
        .{ .name = "readlink", .module = "std::fs", .call = "`fs::readlink({first}, {x})`", .value = "fs::readlink", .type = "fn(String, std::Io) ?String!std::IoError" },
        .{ .name = "same_file", .module = "std::fs", .call = "`fs::same_file({first}, {second}, {x})`", .value = "fs::same_file", .type = "fn(String, String, std::Io) bool!std::IoError" },
        .{ .name = "chmod", .module = "std::fs", .call = "`fs::chmod({first}, {second}, {x})`", .value = "fs::chmod", .type = "fn(String, u32, std::Io) !std::IoError" },
        .{ .name = "set_mtime", .module = "std::fs", .call = "`fs::set_mtime({first}, mtime, {x})`", .value = "fs::set_mtime", .type = "fn(String, std::Timestamp, std::Io) !std::IoError" },
        .{ .name = "mkdtemp", .module = "std::fs", .call = "`fs::mkdtemp({x})`", .value = "fs::mkdtemp", .type = "fn(std::Io) String!std::IoError" },
        .{ .name = "draft_open", .module = "std::fs", .call = "`fs::Draft.open({first}, {x})`", .value = "fs::Draft.open", .type = "fn(String, std::Io) fs::Draft!std::IoError" },
        .{ .name = "draft_finish", .module = "std::fs", .call = "`draft.finish({x})`, on an `fs::Draft`", .value = "fs::Draft.finish", .type = "fn(own fs::Draft, std::Io) !std::IoError" },
    };

    pub fn named(name: []const u8) ?RawIo {
        for (all) |r| if (std.mem.eql(u8, r.name, name)) return r;
        return null;
    }

    /// The call to write in place of one on `x` whose first arguments are `first` and
    /// `second`.
    pub fn fix(r: RawIo, arena: Allocator, x: []const u8, first: []const u8, second: []const u8) ![]const u8 {
        const with_x = try std.mem.replaceOwned(u8, arena, r.call, "{x}", x);
        return std.mem.replaceOwned(u8, arena, try std.mem.replaceOwned(u8, arena, with_x, "{first}", first), "{second}", second);
    }

    /// How many arguments the call takes, `{first}` and `{second}`.
    pub fn arity(r: RawIo) usize {
        return @as(usize, @intFromBool(std.mem.indexOf(u8, r.call, "{first}") != null)) + @intFromBool(std.mem.indexOf(u8, r.call, "{second}") != null);
    }
};

/// What another language's function on a file does, by its name, as `read_to_string`,
/// `ReadFile` or `fclose`, which `std::fs` spells otherwise (design/effects.md, Effects).
pub const FileHabit = enum {
    read,
    write,
    open,
    create,
    close,

    const words = [_]struct { []const u8, FileHabit }{
        .{ "read", .read },      .{ "readtostring", .read }, .{ "readfile", .read },   .{ "readall", .read },
        .{ "readtoend", .read }, .{ "write", .write },       .{ "writefile", .write }, .{ "writeall", .write },
        .{ "open", .open },      .{ "openfile", .open },     .{ "create", .create },   .{ "createfile", .create },
        .{ "close", .close },    .{ "fclose", .close },      .{ "closefile", .close },
    };

    /// The names, compared ignoring case and `_`, for a row.
    pub const names = blk: {
        var out: [words.len][]const u8 = undefined;
        for (words, &out) |w, *o| o.* = w[0];
        break :blk out;
    };

    pub fn of(name: []const u8) ?FileHabit {
        for (words) |w| if (habits.eqlLoose(name, w[0])) return w[1];
        return null;
    }
};

/// Fixes module functions such as `fs::stdout(io)` to open the stream on its file type.
pub const StandardStream = struct {
    made: []const u8,
    why: []const u8,

    pub fn of(name: []const u8) ?StandardStream {
        if (std.mem.eql(u8, name, "stdin")) return .{ .made = "fs::FileReader.stdin", .why = "standard input is read, so it is an `fs::FileReader`" };
        if (std.mem.eql(u8, name, "stdout")) return .{ .made = "fs::FileWriter.stdout", .why = "standard output is written, so it is an `fs::FileWriter`" };
        if (std.mem.eql(u8, name, "stderr")) return .{ .made = "fs::FileWriter.stderr", .why = "standard error is written, so it is an `fs::FileWriter`" };
        return null;
    }
};

/// Another language's buffered stream, as Go's `bufio.NewWriter(w)` and `bufio::Reader<R>`,
/// or a buffered type of a stream's module, as `fs::BufferedWriter`: `std`'s are generic over
/// any stream. Reports `written` at `at` when `module`,
/// before its last `::` or `.`, and `last`, after it, name one, and returns whether it did.
/// `as_type`: written where a type is, so the fix names the type alone.
pub fn streamHabit(diags: *diag.List, src: *const diag.Source, at: u32, written: []const u8, module: []const u8, last: []const u8, as_type: bool) !bool {
    const fs_type = (std.mem.eql(u8, module, "fs") or std.mem.eql(u8, module, "std::fs")) and std.mem.startsWith(u8, last, "Buf");
    if (!std.mem.eql(u8, lastName(module), "bufio") and !fs_type) return false;
    const reads = std.ascii.findIgnoreCase(last, "read") != null or std.ascii.findIgnoreCase(last, "scan") != null;
    const writes = std.ascii.findIgnoreCase(last, "writ") != null;
    const reader = "`std::BufferedReader<R>`, which owns the stream it reads, of any type `R` that implements `std::Reader`, and gives a line at a time";
    const writer = "`std::BufferedWriter<W>`, which owns the stream it writes to, of any type `W` that implements `std::Writer`";
    const read_fix = if (as_type) "`std::BufferedReader<fs::FileReader>`, with the stream's type in place of `fs::FileReader`" else "`std::BufferedReader<fs::FileReader>.new(stream)`, with the stream's type in place of `fs::FileReader`, then `input->read_line(4096, io)`, with the longest line the stream may send in place of 4096";
    const write_fix = if (as_type) "`std::BufferedWriter<fs::FileWriter>`, with the stream's type in place of `fs::FileWriter`" else "`std::BufferedWriter<fs::FileWriter>.new(stream)`, with the stream's type in place of `fs::FileWriter`, and `try (own out).finish(io)` once the writes are done";
    if (reads and !writes) {
        try report(diags, src, at, "stream-habit", try diags.print("there is no `{s}`: a buffered reader is " ++ reader, .{written}), try diags.print("write {s}", .{read_fix}));
    } else if (writes and !reads) {
        try report(diags, src, at, "stream-habit", try diags.print("there is no `{s}`: a buffered writer is " ++ writer, .{written}), try diags.print("write {s}", .{write_fix}));
    } else try report(diags, src, at, "stream-habit", try diags.print("there is no `{s}`: the buffered types are `std::BufferedReader<R>` and `std::BufferedWriter<W>`, generic over the stream each owns", .{written}), try diags.print("write {s} to read lines, or {s} to write", .{ read_fix, write_fix }));
    return true;
}

/// Randomness is a caller-owned stream or a job performed through `io`, not a capability.
pub const random_capability_fix = "for predictable draws, take `rng: mut random::PredictableGenerator` or its seed, `seed: u64`; if prediction is unsafe, take `io: std::Io` and use `random::below(n, io)` or `random::fill(mut buf, io)` (`import std::random`)";

/// The fix for a secure generator taken as a type, as Rust's `OsRng`.
pub const secret_type_fix = "take `io: std::Io`: use `random::fill(mut buf, io)` for secure bytes or `random::below(n, io)` for a bounded draw (`import std::random`)";

/// Whether `last`, a name module `path` doesn't have, is the `io` of a test by another
/// name, as `testing::MockIo` or `testing::FakeIo`.
pub fn isTestIoHabit(path: []const u8, last: []const u8) bool {
    return std.mem.eql(u8, path, "std::testing") and std.mem.endsWith(u8, last, "Io");
}

/// The fix for a name `isTestIoHabit` matches.
pub const test_io_fix = "take `sim: testing::World` for a simulated test; pass `sim.io()` to functions that take `std::Io`";

/// What `std::random` holds, for a fix of a name it doesn't have.
pub const random_modules = "use `random::fill`, `random::below`, `random::token` or `random::seed` through `io`, or `random::PredictableGenerator.new(seed)` for a local stream";
pub const generator_fix = "write `random::PredictableGenerator` (`import std::random`) and construct it with `random::PredictableGenerator.new(seed)`";

pub fn isRandomModule(path: []const u8) bool {
    return hasName(path, "std::random");
}

/// Reports a missing name of `std::random`, including the old names.
pub fn randomName(diags: *diag.List, src: *const diag.Source, file: *const FileScope, offset: u32, code: []const u8, m: u32, last: []const u8) !void {
    const fix = if (hasName(last, "Generator")) generator_fix else if (hasName(last, "entropy")) try entropyFix(diags.arena, file, m) else random_modules;
    return report(diags, src, offset, code, try diags.print("`{s}` has no `{s}`", .{ file.modules.path(m), last }), fix);
}

/// Fixes `std::System` and `std::BlockingIo` spellings: start-up gives `main` the
/// capability it declares (design/effects.md, Effects).
pub const main_given_fix = "start-up gives `main` the command line and a blocking `io`, each only if it declares it: write `fn main(args: []String, io: std::Io)` and pass them down; a test that reaches the OS takes `(io: std::Io)`";

/// Reports `what(args)`, at `at`, a call that would end the program where it stands, as C's
/// `exit` and Go's `os.Exit` do. The fix returns the status given, a literal a `u8` holds,
/// else 1, and says an error ends with 1, the one status a program needn't return itself.
fn exitHabit(c: *Checker, at: u32, what: []const u8, args: []const *ast.Expr) !void {
    const given = args.len == 1 and stripParens(args[0]).kind == .int and std.math.cast(u8, literalValue(args[0]).?) != null;
    const status = if (given) c.source(stripParens(args[0])) else "1";
    try c.report(at, "exit", try c.print("there is no `{s}`: a program ends when `main` returns, so each value is dropped on the way out", .{what}), try c.print("return the exit status from `main`, as `fn main() u8` and `return {s}`; from deeper down, return an error: `main` returning it too ends the program with status 1, and `main` testing it can return another; to stop on a bug, write `panic(\"…\")`", .{status}));
}

/// Whether `t` is the type of `std` named `name`, as `std::Duration`.
pub fn isStdType(c: *Checker, t: Type, name: []const u8) bool {
    const s = t.namedIndex() orelse return false;
    const info = c.table.types()[s];
    return info.src.in_std and std.mem.eql(u8, info.name, name);
}

/// Whether `t` is `std`'s seeded generator.
pub fn isGenerator(c: *Checker, t: Type) bool {
    const s = t.namedIndex() orelse return false;
    const info = c.table.types()[s];
    return info.src.in_std and std.mem.eql(u8, info.name, generator);
}

/// Name the secure job without swapping to a predictable source or guessing a size.
fn secretHabit(c: *Checker, s: Shape) !void {
    const fix = if (isOneOf(s.name, &.{ "randomUUID", "uuid" }))
        "use a UUID library for a UUID; `random::token(io)` is opaque text, not a UUID"
    else if (isOneOf(s.name, &.{ "randbelow", "randomInt", "arc4random_uniform", "Int", "choice" }))
        "use `random::below(n, io)` with live `io` and the exclusive bound; for a choice, check for an empty collection and draw an index"
    else if (isOneOf(s.name, &.{ "Text", "token", "token_hex", "token_bytes", "token_urlsafe" }))
        "use `random::token(io)` when its 32 lowercase hex digits fit the job; for a prescribed size or format, use `random::fill(mut buf, io)` and the required encoder, or `crypto::Secret.random(n, io)` for wiped storage"
    else if (hasName(s.qualifier, "rand") and hasName(s.name, "Read"))
        "if the bytes must be secure, use `random::fill(mut buf, io)` with live `io`; check which Go rand package and error handling the call uses before changing it"
    else
        "use `random::fill(mut buf, io)` with live `io` for secure bytes; for a full raw word, fill eight bytes and decode with `u64.from_little_endian(buf)`";
    try randomMissing(c, s, fix);
}

/// Another language's call on a resolved PredictableGenerator, not an arbitrary receiver.
fn generatorHabit(c: *Checker, m: habits.Method) habits.Error!bool {
    if (m.on_type or !isGenerator(c, Type.ofNamed(m.s))) return false;
    const name = m.name.text;
    const kind: enum { split, float, bounded, collection } = if (isOneOf(name, &.{ "fork", "split" }))
        .split
    else if (isOneOf(name, &.{ "int_n", "IntN", "Intn", "int_in", "range", "gen_range", "random_range", "randint", "randrange" }))
        .bounded
    else if (isOneOf(name, &.{ "next_float", "gen_f64", "gen_f32", "float", "random", "f64", "f32", "uniform", "float64", "Float64", "float32", "Float32" }))
        .float
    else if (isOneOf(name, &.{ "choice", "sample", "Shuffle", "Choice" }))
        .collection
    else
        return false;
    const x = c.source(m.object);
    for (m.args) |arg| if (arg.kind == .bad) {
        // The parser already reported the range. Upgrade its advice only on a resolved rng.
        if (kind == .bounded) for (c.file.range_draws) |*r| if (r.at == arg.start) {
            const bounds = [_]*ast.Expr{ r.lo, r.hi };
            const a = try c.argsAlone(&bounds);
            r.fix = try rangeAdvice(c, x, &bounds, a.types, r.inclusive);
        };
        return true;
    };
    const a = try c.argsAlone(m.args);
    const message = try c.print("`{s}` has no function `{s}`", .{ generator, name });
    switch (kind) {
        .split => {
            const replacement = try c.print("random::PredictableGenerator.new({s}->next_u64())", .{x});
            if (m.args.len == 0) {
                try c.reportEdit(m.name.start, "unknown-function", message, .{ .start = m.e.start, .end = m.e.end, .text = replacement, .import = "std::random", .note = "; give each task its own seed on the spawn line" });
            } else try c.report(m.name.start, "unknown-function", message, try c.print("seed a child with a word from the parent, as `{s}`; give each task its seed on the spawn line", .{replacement}));
        },
        .float => {
            const draw: []const u8 = if (isOneOf(name, &.{ "f32", "gen_f32", "float32", "Float32" })) "next_f32" else "next_f64";
            if (m.args.len == 0) {
                try c.reportEdit(m.name.start, "unknown-function", message, m.edit(try c.print("{s}->{s}()", .{ x, draw })));
            } else try c.report(m.name.start, "unknown-function", message, try c.print("`{s}->{s}()` draws in [0, 1); account for rounding when scaling it, as the result can hit the upper endpoint", .{ x, draw }));
        },
        .bounded => try c.report(m.name.start, "unknown-function", message, try rangeAdvice(c, x, m.args, a.types, hasName(name, "randint"))),
        .collection => try c.report(m.name.start, "unknown-function", message, collections_random_fix),
    }
    return true;
}

/// Explain the span, without duplicating expressions or assuming the width fits the type.
fn rangeAdvice(c: *Checker, x: []const u8, args: []const *ast.Expr, types: []const Type, inclusive: bool) ![]const u8 {
    if (args.len == 1 and !inclusive and (types[0].isInt() or stripParens(args[0]).kind == .int)) {
        const arg = c.source(args[0]);
        if (stripParens(args[0]).kind != .int) return c.print("for a positive bound, write `{s}->below({s})`", .{ x, arg });
        return c.print("for a positive bound, write `{s}->below({s})`, giving the literal the integer type of the draw, as in `u64({s})`", .{ x, arg, arg });
    }
    const span = if (inclusive) "hi - lo + 1" else "hi - lo";
    return c.print("for [0, n), write `{s}->below(n)`; for this range, compute the positive span `{s}` in an integer type that can hold it, then add the draw to `lo`. Use a full `next_u64` word for the entire `u64` range", .{ x, span });
}

/// Reports `what(args)`, at `at`, a habit that prints, as `println(…)`: the text goes to
/// standard output, or with `to_err`, standard error, through `stdout::print(text, io)`
/// or `stderr::print(text, io)`, and a newline the habit adds is `\n` in the text. A
/// capability given last, as in `console.error(text, io)`, is the call's `io`, not text.
/// When the body has no `io`, the fix declares one (design/effects.md, Streams). Zig's
/// `.{a, b}` after the format holds the values; with `what` null the call is `stdout::print`
/// or `stderr::print` itself, given one.
fn printHabit(c: *Checker, e: *const ast.Expr, what: ?[]const u8, written_args: []const *ast.Expr, newline: bool, to_err: bool) !void {
    var flat: std.ArrayList(*ast.Expr) = .empty;
    for (written_args) |a| if (a.kind == .tuple) try flat.appendSlice(c.arena, a.kind.tuple) else try flat.append(c.arena, a);
    const all_args = flat.items;
    var first_type: Type = .err;
    var last_type: Type = .err;
    for (all_args, 0..) |a, k| {
        const t = try c.argAloneType(a);
        if (k == 0) first_type = t;
        last_type = t;
    }
    const given_io = all_args.len > 0 and c.table.list.capability(last_type) == .io;
    const args = if (given_io) all_args[0 .. all_args.len - 1] else all_args;
    if (given_io and args.len == 0) first_type = .err;
    const nl = if (newline) "\\n" else "";
    var written: std.ArrayList(u8) = .empty;
    if (args.len == 1 and c.source(stripParens(args[0]))[0] == '"') {
        const lit = c.source(stripParens(args[0]));
        try written.print(c.arena, "{s}{s}\"", .{ lit[0 .. lit.len - 1], nl });
    } else if (args.len == 1 and !newline and first_type == .string) {
        try written.appendSlice(c.arena, c.source(args[0]));
    } else {
        try written.append(c.arena, '"');
        if (args.len == 0) try written.appendSlice(c.arena, if (newline) "" else "…");
        // A format string, as Rust's `"{}"` or C's and Go's `"%d"`, takes the values
        // after it in its placeholders; the rest follow, a space before each.
        var rest = args;
        if (args.len > 1 and c.source(stripParens(args[0]))[0] == '"') {
            const lit = c.source(stripParens(args[0]));
            rest = args[1..];
            const body = lit[1 .. lit.len - 1];
            var k: usize = 0;
            while (k < body.len) {
                const ch = body[k];
                if ((ch == '{' or ch == '}') and k + 1 < body.len and body[k + 1] == ch) {
                    try written.append(c.arena, ch);
                    k += 2;
                } else if (ch == '%' and k + 1 < body.len and body[k + 1] == '%') {
                    try written.append(c.arena, '%');
                    k += 2;
                } else if (ch == '\\' and k + 1 < body.len) {
                    try written.appendSlice(c.arena, body[k .. k + 2]);
                    k += 2;
                } else if (rest.len > 0 and ch == '{' and std.mem.indexOfScalarPos(u8, body, k, '}') != null) {
                    try written.print(c.arena, "${{{s}}}", .{c.source(stripParens(rest[0]))});
                    rest = rest[1..];
                    k = std.mem.indexOfScalarPos(u8, body, k, '}').? + 1;
                } else if (rest.len > 0 and ch == '%' and k + 1 < body.len) {
                    // Flags, a width and a precision, then the verb, a letter.
                    var end = k + 1;
                    while (end < body.len and std.mem.indexOfScalar(u8, "-+ #0123456789.*lhqjzt", body[end]) != null) end += 1;
                    if (end < body.len and std.ascii.isAlphabetic(body[end])) {
                        try written.print(c.arena, "${{{s}}}", .{c.source(stripParens(rest[0]))});
                        rest = rest[1..];
                        k = end + 1;
                    } else {
                        try written.append(c.arena, ch);
                        k += 1;
                    }
                } else {
                    try written.append(c.arena, ch);
                    k += 1;
                }
            }
        }
        for (rest, 0..) |a, k| {
            const x = c.source(stripParens(a));
            const sep = if (k > 0 or rest.len < args.len) " " else "";
            if (x[0] == '"') try written.print(c.arena, "{s}{s}", .{ sep, x[1 .. x.len - 1] }) else try written.print(c.arena, "{s}${{{s}}}", .{ sep, x });
        }
        try written.print(c.arena, "{s}\"", .{nl});
    }
    const call = if (to_err) "stderr::print" else "stdout::print";
    const code, const message = if (what) |w|
        .{ "print", try c.print("there is no `{s}`: the standard streams are written with `stdout::print(text, io)` and `stderr::print(text, io)`, which take the program's `io`, and a newline is `\\n` in the text", .{w}) }
    else
        .{ "tuple", try c.print("there is no `.{{…}}`: `{s}` takes the text alone, each value written in it, as `${{n}}`", .{call}) };
    const io = if (given_io) c.source(all_args[all_args.len - 1]) else "io";
    const module = if (to_err) "std::stderr" else "std::stdout";
    try c.reportFix(e.start, code, message, try c.callFix(.{ .start = e.start, .end = e.end, .text = try c.print("{s}({s}, {s})", .{ call, written.items, io }), .import = module, .io = !given_io }, c.stdRet(module, "print")));
}

/// Reports `what(args)`, at `at`, whose last word is `name`, when it is another
/// language's way to read, write, open, create or close a file, as `fs::read(path)`,
/// `os.ReadFile(path)` or `File::open(path)`: the fix opens an `fs::FileReader` or an
/// `fs::FileWriter` and calls its function (design/effects.md, Effects). `texts` and `types`
/// are the arguments', which are checked. Returns whether it did.
fn fileHabit(c: *Checker, at: u32, what: []const u8, name: []const u8, texts: []const []const u8, types: []const Type) !bool {
    const kind = FileHabit.of(name) orelse return false;
    const path = if (texts.len > 0) texts[0] else "path";
    const import_fs = try c.file.importIt(c.arena, c.file.modules.find("std::fs").?);
    const io_fix = try ioFix(c);
    // Go's `os.WriteFile(p, data, 0o644)` and `os.OpenFile(p, flags, 0o644)`, C's
    // `open(p, flags, 0644)`: the mode a file they make gets, which `open_mode` takes.
    const mode = if (texts.len > 2) try octalMode(c, texts[2], 0o666) else null;
    switch (kind) {
        .read => {
            const message = try c.print("there is no `{s}`: a whole file is read in two lines, its open and `read_all`, with no shorthand for the pair", .{what});
            if (passesIoError(c))
                try c.report(at, "file-habit", message, try c.print("write `var from = try fs::FileReader.open({s}, io)`, then `let text = try from->read_all(1024 * 1024, io)`{s}{s}", .{ path, import_fs, io_fix }))
            else
                try fileHelper(c, at, message, "`read_all`", .string, "    fn read_file(path: String, io: std::Io) String!std::IoError {\n        var from = try fs::FileReader.open(path, io)\n        return try from->read_all(1024 * 1024, io)\n    }\n", import_fs, try c.print("read_file({s}, io)", .{path}), "text");
        },
        .write => {
            const bytes = if (texts.len > 1) texts[1] else "text";
            const message = try c.print("there is no `{s}`: a whole file is written in two lines, its open and `write`, with no shorthand for the pair", .{what});
            if (passesIoError(c))
                try c.report(at, "file-habit", message, try c.print("write `var to = try {s}`, then `try to->write({s}, io)`{s}{s}", .{ try writerOpen(c, path, mode), bytes, import_fs, io_fix }))
            else
                try fileHelper(c, at, message, "`write`", .void, try c.print("    fn write_file(path: String, bytes: []u8, io: std::Io) !std::IoError {{\n        var to = try {s}\n        try to->write(bytes, io)\n    }}\n", .{try writerOpen(c, "path", mode)}), import_fs, try c.print("write_file({s}, {s}, io)", .{ path, bytes }), "written");
        },
        .open => if (mode) |m|
            try c.report(at, "file-habit", try c.print("there is no `{s}`: the file's type says how it is read or written", .{what}), try c.print("write `fs::FileReader.open({s}, io)` to read, or `{s}` to write, making a missing file with the mode `{s}` less the umask, with `fs::IfExists.Append` to keep a file that is there or `fs::IfExists.Fail` to refuse it; for both reading and writing at offsets, use `fs::RandomAccessFile.open_mode({s}, fs::IfMissing.Create, {s}, io)`{s}{s}", .{ path, try writerOpen(c, path, mode), m, path, m, import_fs, io_fix }))
        else
            try c.report(at, "file-habit", try c.print("there is no `{s}`: the file's type says how it is read or written", .{what}), try c.print("write `fs::FileReader.open({s}, io)` to read, or `fs::FileWriter.open({s}, fs::IfExists.Truncate, io)` to write, with `fs::IfExists.Append` to keep a file that is there or `fs::IfExists.Fail` to refuse it; for both reading and writing at offsets, use `fs::RandomAccessFile.open({s}, fs::IfMissing.Fail, io)`{s}{s}", .{ path, path, path, import_fs, io_fix })),
        .create => try c.report(at, "file-habit", try c.print("there is no `{s}`: a file to write is an `fs::FileWriter`, opened with the `fs::IfExists` that says what happens to a file already there", .{what}), try c.print("write `fs::FileWriter.open({s}, fs::IfExists.Truncate, io)`, which empties it, or `fs::IfExists.Fail`, which refuses it{s}{s}", .{ path, import_fs, io_fix })),
        .close => try closeHabit(c, at, what, if (texts.len > 0) texts[0] else null, if (types.len > 0) types[0] else .err),
    }
    return true;
}

/// The open of a file `path` to write, emptied where it is there, and made where missing
/// with `mode`, where another language's call gave one, else with the default.
fn writerOpen(c: *Checker, path: []const u8, mode: ?[]const u8) ![]const u8 {
    if (mode) |m| return c.print("fs::FileWriter.open_mode({s}, fs::IfExists.Truncate, {s}, io)", .{ path, m });
    return c.print("fs::FileWriter.open({s}, fs::IfExists.Truncate, io)", .{path});
}

/// The fix for `e`, a call that makes standard stream `stream` by a name it lacks, given
/// `texts`: the call on its type, passing the capability given, else `io`, declared when
/// missing.
fn streamFix(c: *Checker, e: *const ast.Expr, stream: StandardStream, texts: []const []const u8) !Checker.Fix {
    const given = texts.len == 1;
    return c.fixOf(.{ .start = e.start, .end = e.end, .text = try c.print("{s}({s})", .{ stream.made, if (given) texts[0] else "io" }), .import = "std::fs", .io = !given });
}

/// Whether `try` passes up a `std::IoError` here: in a test, which passes up any error,
/// or in a function that returns one.
pub fn passesIoError(c: *Checker) bool {
    const sig = c.sig orelse return true;
    const r = sig.ret orelse return false;
    if (!r.isUnion()) return false;
    const k = r.unionError().namedIndex() orelse return false;
    return k == c.table.stdType("std::IoError");
}

/// Reports a whole-file habit, at `at`, in a function that doesn't return
/// `std::IoError`, where `try` on the open and on `pair` would wrap (design/errors.md, Errors and absence):
/// the fix puts the two lines in a function of their own, `helper` (design/effects.md, Costs accepted), of value type `value`, `import_fs` saying how to import `std::fs` when
/// it is missing, and tests the error of its one call, `call`, bound to `y`.
fn fileHelper(c: *Checker, at: u32, message: []const u8, pair: []const u8, value: Type, helper: []const u8, import_fs: []const u8, call: []const u8, y: []const u8) !void {
    const r = c.sig.?.ret orelse .void;
    const t = Type.errorUnion(value, Type.ofNamed(c.table.stdType("std::IoError").?));
    const wrap = if (r.isUnion()) try c.wrapFix(t, r, y) else null;
    const then = if (wrap) |w| w.lead else "test the error here, as in:";
    const exit = if (wrap) |w| w.leave else try c.guardLeave(y, .error_value);
    const fix = try c.print("put the open and {s} in a function of their own that returns `std::IoError`, where `try` passes it up, as below{s}{s}; then {s}", .{ pair, import_fs, try ioFix(c), then });
    const lines = try c.print("{s}    let {s} = {s}\n    if {s}.error != null {{\n        {s}\n    }}\n", .{ helper, y, call, y, exit });
    try c.diags.addDetail(c.src, at, "file-habit", message, fix, lines);
}

/// Reports `what`, at `at`, a call that closes `x`, of type `t`: a file closes when its
/// owner goes out of scope, and `sync` is how to learn the data reached the disk
/// (design/effects.md, Cleanup).
fn closeHabit(c: *Checker, at: u32, what: []const u8, x: ?[]const u8, t: Type) !void {
    const name = x orelse "the file";
    const named = if (x != null) try c.print("`{s}`", .{name}) else name;
    const writer = if (t.namedIndex()) |k| isOneOf(c.table.types()[k].name, &.{ "fs::FileWriter", "fs::RandomAccessFile" }) and c.table.types()[k].src.in_std else false;
    const sync = if (writer) try c.print("; to learn that the data reached the disk, call `try {s}.sync(io)` first", .{name}) else "";
    try c.report(at, "close", try c.print("there is no `{s}`: a file closes when its owner goes out of scope, as memory is freed, and closing can't fail", .{what}), try c.print("remove the call, and let {s} go out of scope{s}", .{ named, sync }));
}

/// Habits of stream positions, exact reads, and resizing or inspecting an open file.
fn positionalMethodHabit(c: *Checker, m: habits.Method) habits.Error!bool {
    if (m.on_type) return false;
    const info = c.table.types()[m.s];
    if (!info.src.in_std) return false;
    const random = std.mem.eql(u8, info.name, "fs::RandomAccessFile");
    const reader = std.mem.eql(u8, info.name, "fs::FileReader");
    const writer = std.mem.eql(u8, info.name, "fs::FileWriter");
    if (!random and !reader and !writer) return false;
    const name = m.name.text;
    const x = c.source(m.object);
    const read_at = habits.eqlLoose(name, "readat") or habits.eqlLoose(name, "pread");
    const resize = habits.eqlLoose(name, "setlen") or habits.eqlLoose(name, "truncate") or habits.eqlLoose(name, "setsize");
    const stat = habits.eqlLoose(name, "metadata") or habits.eqlLoose(name, "fstat");
    const fix, const why = if (habits.eqlLoose(name, "seek") or habits.eqlLoose(name, "lseek"))
        .{ if (reader or random)
            try c.print("give the offset to each read: `{s}.read_exact_at(offset, mut buf, io)`", .{x})
        else
            "open an `fs::RandomAccessFile` instead, and give each write its offset: `file->write_at(offset, bytes, io)`", "random access takes an offset at each call, not a shared file position" }
    else if (read_at)
        .{ if (reader or random)
            try c.print("write `{s}.read_exact_at(offset, mut buf, io)`; it fills the buffer or fails with `UnexpectedEof` at an early end", .{x})
        else
            "open an `fs::FileReader` or an `fs::RandomAccessFile`, and call `file.read_exact_at(offset, mut buf, io)`", "a positional read fills the buffer or returns an error" }
    else if (resize)
        .{ if (random)
            try c.print("write `{s}->set_size(size, io)`", .{x})
        else
            "open an `fs::RandomAccessFile` and write `file->set_size(size, io)`", "resizing acts on an open `fs::RandomAccessFile`, cutting its tail or extending it with zeros" }
    else if (habits.eqlLoose(name, "writeat") or habits.eqlLoose(name, "pwrite"))
        .{ if (random)
            try c.print("write `{s}->write_at(offset, bytes, io)`", .{x})
        else
            "open an `fs::RandomAccessFile` and write `file->write_at(offset, bytes, io)`", "writing at offsets is a job for an `fs::RandomAccessFile`" }
    else if (stat)
        .{ try c.print("write `{s}.stat(io)`", .{x}), "the metadata comes from the open file, even if its name now leads elsewhere" }
    else if (random and FileHabit.of(name) == .close) {
        try closeHabit(c, m.name.start, try c.print("{s}.{s}", .{ try c.named(info), name }), x, Type.ofNamed(m.s));
        return true;
    } else return false;
    const message = try c.print("`{s}` has no function `{s}`: {s}", .{ try c.named(info), name, why });
    const args = m.args;
    const edit = if (read_at and !writer and args.len == 3 and args[0].kind == .borrow_mut)
        try c.print("{s}.read_exact_at({s}, {s}, {s})", .{ x, c.source(args[1]), c.source(args[0]), c.source(args[2]) })
    else if (resize and random and args.len == 2)
        try c.print("{s}->set_size({s}, {s})", .{ x, c.source(args[0]), c.source(args[1]) })
    else if (stat and args.len == 1)
        try c.print("{s}.stat({s})", .{ x, c.source(args[0]) })
    else
        null;
    if (edit) |text|
        try c.reportEdit(m.name.start, "unknown-function", message, m.edit(text))
    else
        try c.report(m.name.start, "unknown-function", message, fix);
    return true;
}

/// Reports `object.name(…)` on file type `s`, an `fs::FileReader` or an `fs::FileWriter`, which has
/// no function `name`, when it closes the file, or does what the other type does. Returns
/// whether it did.
fn fileMethodHabit(c: *Checker, m: habits.Method) habits.Error!bool {
    if (m.on_type) return false;
    const at = m.name.start;
    const s = m.s;
    const object = m.object;
    const name = m.name.text;
    const info = c.table.types()[s];
    if (!info.src.in_std) return false;
    const reader = std.mem.eql(u8, info.name, "fs::FileReader");
    if (!reader and !std.mem.eql(u8, info.name, "fs::FileWriter")) return false;
    const kind = FileHabit.of(name) orelse return false;
    const x = c.source(object);
    switch (kind) {
        .close => try closeHabit(c, at, try c.print("{s}.{s}", .{ try c.named(info), name }), x, Type.ofNamed(s)),
        .read => if (reader)
            try c.reportEdit(at, "unknown-function", try c.print("`fs::FileReader` has no function `{s}`: it reads the rest of the file with `read_all`", .{name}), .{ .start = m.e.start, .end = m.e.end, .text = try c.print("{s}->read_all(1024 * 1024, io)", .{x}), .io = true })
        else
            try c.report(at, "unknown-function", try c.print("`fs::FileWriter` has no function `{s}`: an `fs::FileWriter` is a file opened to write, and one to read is an `fs::FileReader`", .{name}), "open the file to read: `var from = try fs::FileReader.open(path, io)`, then `let text = try from->read_all(1024 * 1024, io)`"),
        .write => if (reader)
            try c.report(at, "unknown-function", try c.print("`fs::FileReader` has no function `{s}`: an `fs::FileReader` is a file opened to read, and one to write is an `fs::FileWriter`", .{name}), "open the file to write: `var to = try fs::FileWriter.open(path, fs::IfExists.Truncate, io)`, then `try to->write(bytes, io)`")
        else
            return false,
        .open, .create => return false,
    }
    return true;
}

/// For a local of type `t` whose end the compiler checks, a value of a type `std` marks
/// `#used_up`, as a `std::BufferedWriter` of any stream or an `http::Stream`, in a
/// program, 0; for one that may hold such a value, a `?T` or a `T!E` of one, the number
/// of narrowings that reach it; null for any other. `std`'s own bodies
/// are what end one.
pub fn writerIn(c: *Checker, t: Type) ?u32 {
    if (c.src.in_std) return null;
    var wraps: u32 = 0;
    var inner = t;
    while (narrowed(inner)) |x| : (wraps += 1) inner = x;
    _ = usedUpOf(c, t) orelse return null;
    return wraps;
}

/// The mark `#used_up` of `t`'s type, or of the type a `?T` or a `T!E` of it holds;
/// null for a type without it.
pub fn usedUpOf(c: *Checker, t: Type) ?*const UsedUp {
    var inner = t;
    while (narrowed(inner)) |x| inner = x;
    const s = inner.namedIndex() orelse return null;
    const info = c.table.types()[s];
    return c.table.types()[info.generic orelse s].used_up;
}

/// Marks each local that may hold a buffered writer and that `t` shows holds its null
/// or its error, where `t` holds (`holds`) or fails, as holding nothing to end: in
/// `flows`, or with none, here. A guard's test also shows what is moved where it holds
/// (`flow.guardShows`).
pub fn holdsNone(c: *Checker, t: Tests, holds: bool, flows: ?[]Flow) void {
    if (c.flow.dead) return;
    @import("../flow.zig").guardShows(c, t, holds, flows);
    for (if (holds) t.none_true else t.none_false) |x| {
        const i = x.path.local orelse continue;
        if (x.path.fields.len > 0 or c.locals.items[i].unfinished.wraps == 0) continue;
        if (flows) |fs| fs[i].gone = true else c.locals.items[i].flow.gone = true;
    }
}

/// How a path leaves a buffered writer unfinished: at the `}` of its block, at a
/// `return`, `break` or `continue` out of it, at an assignment that gives it a new value,
/// or at one that does in the next pass of a loop.
const WriterExit = enum { end, @"return", @"break", @"continue", assign, next_pass };

/// Reports each buffered writer among the locals from `from` on that a path leaving at
/// `at`, by `exit`, leaves unfinished: a `let`, a `var` or an `own` parameter that
/// holds a `std::BufferedWriter` which `finish`, `discard` or a move hasn't used up on
/// every path here (design/effects.md, Cleanup). A path that leaves by
/// an error, a `try` or a `return` of one, or by a panic, isn't checked: its drop
/// discards. A local in a block that has ended had its check there.
pub fn unfinished(c: *Checker, from: usize, at: u32, exit: WriterExit) !void {
    if (c.flow.dead) return;
    for (from..c.locals.items.len) |i| try unfinishedAt(c, @intCast(i), at, exit);
}

pub fn unfinishedAt(c: *Checker, i: u32, at: u32, exit: WriterExit) !void {
    const l = c.locals.items[i];
    // A view of a writer, as one a call marked `in` gives, owns nothing to end.
    if (c.flow.dead or !l.unfinished.writer or l.hidden or l.flow.gone or l.views.within.len > 0 or l.param or l.anon.capture) return;
    if (l.binding != null or l.loop.item != null or l.tasks.locked != null) return;
    try reportUnfinished(c, i, at, exit, l.flow, c.narrowings(.{ .local = i, .text = l.name }));
}

/// Reports local `i`, a value of a type marked `#used_up` whose state is `f`, left
/// unfinished at `at` by `exit`, with the ways to end it its mark gives. One that may
/// hold such a value, narrowed `live` times where it is left, is ended there as the
/// value when that reaches it, and else inside the test that does.
pub fn reportUnfinished(c: *Checker, i: u32, at: u32, exit: WriterExit, f: Flow, live: u32) !void {
    const l = c.locals.items[i];
    const u = usedUpOf(c, l.type).?;
    const x = l.name;
    // The test that narrows it the rest of the way, as `out.error == null`.
    var guard: std.ArrayList(u8) = .empty;
    var t = l.type;
    for (0..l.unfinished.wraps) |k| {
        if (k >= live) try guard.print(c.arena, "{s}{s}{s}", .{ if (guard.items.len > 0) " && " else "", x, if (t.isUnion()) ".error == null" else " != null" });
        t = narrowed(t).?;
    }
    const what = if (guard.items.len > 0) try c.print("which may hold {s}", .{u.what}) else u.what;
    const without = try u.named(c.arena, "or");
    const how = switch (exit) {
        .end => try c.print("`{s}`, {s}, leaves its scope at this `}}` without {s}", .{ x, what, without }),
        .@"return", .@"break", .@"continue" => try c.print("`{s}`, {s}, leaves its scope at this `{s}` without {s}", .{ x, what, @tagName(exit), without }),
        .assign => try c.print("`{s}`, {s}, is given a new value here without {s}", .{ x, what, without }),
        .next_pass => try c.print("`{s}`, {s}, is given a new value here in each pass of the loop, without {s} before the next", .{ x, what, without }),
    };
    // Ended on some paths here, by a move, and not on all.
    const some = if (f.moved) |m|
        try c.print("; it is ended on line {d}, but not on every path that reaches this line", .{c.lineOf(m.at)})
    else
        "";
    // A call of the function the mark says doesn't end it, before the exit, as written:
    // the last one, of this name and not of one that ends with it, as `stdout` does
    // with `out`.
    const flushed = if (u.partial) |partial| blk: {
        const call = try c.print("{s}->{s}(", .{ x, partial });
        const from = @min(l.start, at);
        const src = c.src.text;
        var search: usize = at;
        break :blk while (std.mem.lastIndexOf(u8, src[from..search], call)) |k| {
            if (from + k == 0 or !isNameByte(src[from + k - 1])) break try c.print("; {s}", .{try UsedUp.fill(c.arena, u.partial_note orelse "", x, c.lineOf(@intCast(from + k)))});
            search = from + k;
        } else "";
    } else "";
    // Its ends give the value to return, so a fix stands in place of the exit.
    const returned = std.mem.startsWith(u8, u.fix, "`return ");
    // A `return` whose value reads it, and ends it on no path: the value is worked out
    // on a line before, and it is ended between the two.
    const value: ?[]const u8 = if (exit == .@"return" and f.moved == null and !returned) if (c.statement.returned) |v| if (hasName(c.source(v), x)) c.source(v) else null else null else null;
    // One that may hold the value is ended inside the test that shows it does, where
    // it is ended as a plain one is.
    const inside = if (guard.items.len > 0) try c.print(" inside `if {s} {{ … }}`", .{guard.items}) else "";
    const where = if (value) |v| blk: {
        const y = try c.freshName();
        break :blk try c.print("work the value out first, `let {s} = {s}`, then end it{s}, and `return {s}`", .{ y, if (std.mem.indexOfScalar(u8, v, '\n') == null) v else "…", inside, y });
    } else try c.print("{s}{s}{s}", .{ switch (exit) {
        .end => "end it before this `}`",
        .@"return", .@"break", .@"continue" => if (returned) try c.print("end it in place of this `{s}`", .{@tagName(exit)}) else try c.print("end it before this `{s}`", .{@tagName(exit)}),
        .assign => "end it before this line",
        .next_pass => "end it before the pass ends",
    }, if (inside.len > 0) "," else "", inside });
    // `try` passes up only an error of the function's own type.
    const tries = if (c.sig) |sig| if (sig.ret) |r| r.isUnion() and isStdType(c, r.unionError(), "std::IoError") else false else true;
    const body = if (c.anon) "this anonymous function" else if (c.sig) |sig| try c.print("`{s}`", .{try c.named(sig)}) else "this test";
    const marked = if (tries and u.fix_stream != null) markedStream(c, l.type) else null;
    const fix = if (marked) |stream| blk: {
        const y = try valueName(c, stream);
        const own = try UsedUp.fill(c.arena, usedUpOf(c, stream).?.fix, y, 0);
        const with_y = try std.mem.replaceOwned(u8, c.arena, u.fix_stream.?, "{y}", y);
        break :blk try c.print("{s}: {s}", .{ where, try std.mem.replaceOwned(u8, c.arena, try UsedUp.fill(c.arena, with_y, x, 0), "{stream}", own) });
    } else if (tries or u.fix_without_try == null)
        try c.print("{s}: {s}", .{ where, try UsedUp.fill(c.arena, u.fix, x, 0) })
    else
        try c.print("{s}: {s}, as {s} returns no `std::IoError` for a `try` to pass up", .{ where, try UsedUp.fill(c.arena, u.fix_without_try.?, x, 0), body });
    try c.report(at, "unfinished-writer", try c.print("{s}: {s}, which only a path that leaves by an error may do{s}{s}", .{ how, u.lost, some, flushed }), fix);
}

/// Of `t`, a type marked `#used_up` or one that may hold it, its first type argument, the
/// stream it holds, where that is marked too, as `fs::Draft` is under a
/// `std::BufferedWriter<fs::Draft>`; null for any other.
fn markedStream(c: *Checker, t: Type) ?Type {
    var inner = t;
    while (narrowed(inner)) |x| inner = x;
    const s = inner.namedIndex() orelse return null;
    const args = c.table.types()[s].args;
    if (args.len == 0 or usedUpOf(c, args[0]) == null) return null;
    return args[0];
}

/// A local's name, not yet taken, for a value of `t`, a named type or one that may hold it,
/// as `draft` for an `fs::Draft`, `client_stream` for an `http::ClientStream`: its type's
/// last name, in snake case.
fn valueName(c: *Checker, t: Type) ![]const u8 {
    var inner = t;
    while (narrowed(inner)) |x| inner = x;
    return c.freshNamed(try ast.toSnakeCase(c.arena, lastName(c.table.types()[inner.namedIndex().?].name)));
}

/// Reports `e`, `try` of a call on a line of its own, whose value, of type `t`, is of a type
/// `std` marks `#used_up`, as the `fs::Draft` a `std::BufferedWriter<fs::Draft>`'s `finish`
/// gives back, or may hold one, where `try` can't pass its error up: the line drops it,
/// which ends it by none of its ends (`unfinished-writer`), and `fix` keeps and ends it.
/// Returns whether it did.
pub fn droppedUsedUp(c: *Checker, e: *const ast.Expr, t: Type, fix: []const u8) !bool {
    if (c.src.in_std or c.flow.dead) return false;
    const u = usedUpOf(c, t) orelse return false;
    const call = c.source(stripParens(e).kind.@"try");
    try c.report(e.start, "unfinished-writer", try c.print("`{s}` gives {s}, which this line drops without {s}: {s}, which only a path that leaves by an error may do", .{ call, u.what, try u.named(c.arena, "or"), u.lost }), fix);
    return true;
}

/// Reports `e`, a call that gives `t`, a type `std` marks `#used_up` or one that may hold
/// it, as `fs::Draft.open(p, io)`, read for its field `field` and no more, as in
/// `if fs::Draft.open(p, io).error != null { … }`: the value is dropped, ended by none of
/// its ends (`unfinished-writer`). The fix binds it, reads the field of the local, and ends
/// it where it holds the value. Returns whether it did.
pub fn readUsedUp(c: *Checker, e: *const ast.Expr, t: Type, field: []const u8) !bool {
    if (c.src.in_std or c.flow.dead) return false;
    const u = usedUpOf(c, t) orelse return false;
    const x = c.source(e);
    const y = try valueName(c, t);
    // One that may hold an error is ended where a test shows it doesn't.
    const where = if (t.isUnion()) try c.print(" where it holds no error, after `if {s}.error != null {{ {s} }}` or inside `if {s}.error == null {{ … }}`", .{ y, try c.guardLeave(y, .error_value), y }) else "";
    try c.report(e.start, "unfinished-writer", try c.print("`{s}` gives {s}, and this reads its `{s}` and drops it without {s}: {s}, which only a path that leaves by an error may do", .{ x, u.what, field, try u.named(c.arena, "or"), u.lost }), try c.print("bind it, `let {s} = {s}`, and read `{s}.{s}` in place of `{s}.{s}`; then end it{s}: {s}", .{ y, x, y, field, x, field, where, try endWords(c, t, y) }));
    return true;
}

/// The fix for `value`, the source of a value of `t`, dropped where it must be ended, as
/// `try fs::Draft.open(p, io)` on a line of its own or after `let _ =`: bound to a new
/// local, then ended by the mark's `fix`; `header`, what the binding needs of the header,
/// as the result `try` passes an error up to, goes after it. Null where `t` isn't marked
/// `#used_up`.
pub fn bindAndEnd(c: *Checker, value: []const u8, t: Type, header: []const u8) !?[]const u8 {
    const u = usedUpOf(c, t) orelse return null;
    const y = try valueName(c, t);
    return try c.print("bind it, `let {s} = {s}`{s}, then end it: {s}", .{ y, value, header, try UsedUp.fill(c.arena, u.fix, y, 0) });
}

/// The fix for `value`, the source of a call that gives `t`, a `T!E` of a `T` marked
/// `#used_up`, dropped where `try` can't pass `E` up: bound with no `try`, its error tested
/// by a block that leaves, wrapped where the function fails with another error
/// (`wrapFix`), then ended past the test (`endWords`). Null where `T` isn't marked.
pub fn bindTestAndEnd(c: *Checker, value: []const u8, t: Type) !?[]const u8 {
    if (usedUpOf(c, t) == null) return null;
    const y = try valueName(c, t);
    const r = if (c.sig) |sig| sig.ret orelse .void else .void;
    const tested = if (r.isUnion()) blk: {
        const w = try c.wrapFix(t, r, y);
        break :blk try c.print("{s} `if {s}.error != null {{ {s} }}`", .{ w.lead, y, w.leave });
    } else try c.print("test its error, `if {s}.error != null {{ {s} }}`", .{ y, try c.guardLeave(y, .error_value) });
    return try c.print("bind it, `let {s} = {s}`, then {s}, then end it: {s}", .{ y, value, tested, try endWords(c, t, y) });
}

/// How `x`, a local of `t`, a type marked `#used_up` or one that may hold it, is ended in
/// the body being checked: its mark's `fix`, or, where `try` can't pass a `std::IoError`
/// up, its `fix_without_try`.
fn endWords(c: *Checker, t: Type, x: []const u8) ![]const u8 {
    const u = usedUpOf(c, t).?;
    return UsedUp.fill(c.arena, if (passesIoError(c)) u.fix else u.fix_without_try orelse u.fix, x, 0);
}

/// Reports a use, at `at`, of `l`, a value of a type marked `#used_up`, `u`, that `m`,
/// a function of the mark, `by`, ended.
pub fn reportEnded(c: *Checker, at: u32, l: LocalDecl, m: Move, u: *const UsedUp, by: Ender, earlier_pass: bool) !void {
    const line = c.src.lineCol(m.at).line;
    const where = if (c.src.lineCol(at).line == line) "on this line" else try c.print("on line {d}", .{line});
    const pass = if (earlier_pass) " in an earlier pass of the loop" else "";
    const x = l.name;
    const once = if (u.again != null and std.mem.eql(u8, by.name, u.ends[0]))
        try c.print("end it once, after its last use; {s}", .{try UsedUp.fill(c.arena, u.again.?, x, line)})
    else if (by.bare)
        try c.print("end it once, after its last use: `{s}.{s}()` there", .{ x, by.name })
    else
        "end it once, after its last use";
    const fix = if (l.mutable and !l.own_param and u.renew != null) try c.print("{s}; or give `{s}` a new value after line {d}, as {s}", .{ once, x, line, u.renew.? }) else once;
    try c.report(at, "moved", try c.print("`{s}` was ended by `{s}` {s}{s}, so it can't be used here: {s} use {s} up", .{ x, by.name, where, pass, try u.named(c.arena, "and"), u.what }), fix);
}

/// Counts `object`, when it names a local that holds a buffered writer, as ended: a call
/// meant to end it had its error, and the writer's exit gets no second one.
pub fn writerEnded(c: *Checker, object: *const ast.Expr) void {
    const x = stripParens(object);
    if (x.kind != .name or c.flow.dead) return;
    const i = c.findLocal(x.kind.name) orelse return;
    if (c.locals.items[i].unfinished.writer) c.locals.items[i].flow.gone = true;
}

/// Reports the longest line of a `std::BufferedReader` given to `new`, as Go's
/// `bufio.NewReaderSize(r, n)`, where a number reads as the size of the buffer, or left
/// out of `read_line`, the call it limits. Returns
/// whether it did.
fn longestHabit(c: *Checker, call: habits.Args) habits.Error!bool {
    const e = call.e;
    const sig = call.sig;
    const args = call.args;
    if (std.mem.eql(u8, sig.short, "new") and args.len == 2) {
        const made = c.source(e)[0 .. std.mem.indexOfScalar(u8, c.source(e), '(') orelse 0];
        try c.reportEdit(args[1].start, "argument-count", "`std::BufferedReader.new` takes the stream alone: the longest line is given to the call it limits, `read_line`, as a number beside the stream reads as the size of the buffer, which starts at 4096 bytes and grows as a line needs", .{ .start = e.start, .end = e.end, .text = try c.print("{s}({s})", .{ made, c.source(args[0]) }), .note = try c.print(", and give the longest line where a line is read: `input->read_line({s}, io)`", .{c.source(args[1])}) });
        return true;
    }
    if (std.mem.eql(u8, sig.short, "read_line") and args.len < 2 and e.kind == .method_call) {
        // `read_line(4096)` has its longest line, and no `io`: the error of any call
        // without its capability.
        if (args.len == 1) {
            const given = c.findLocal(c.source(args[0])) orelse return false;
            if (c.table.list.capability(c.locals.items[given].type) == null) return false;
        }
        const io = if (args.len == 1) c.source(args[0]) else "io";
        try c.reportEdit(e.start, "argument-count", "`read_line` takes the longest line it gives, `longest: usize`, before `io`, and is given none: a line past it fails with `std::IoError.LineTooLong`, so a peer that never sends a newline can't fill memory", .{ .start = e.start, .end = e.end, .text = try c.print("{s}->read_line(4096, {s})", .{ c.source(e.kind.method_call.object), io }), .note = ", with the longest line the stream may send for 4096", .io = args.len != 1 });
        return true;
    }
    return false;
}

/// Reports `object.name(…)` on type `s`, which has no function `name`, when it closes a
/// `std::BufferedWriter`, which `finish` ends, or reaches for its stream, which `finish`
/// gives back, or flushes an `fs::FileWriter`, which holds nothing back. Returns whether it
/// did.
fn streamMethodHabit(c: *Checker, m: habits.Method) habits.Error!bool {
    if (m.on_type) return false;
    const at = m.name.start;
    const s = m.s;
    const object = m.object;
    const name = m.name.text;
    const info = c.table.types()[s];
    if (!info.src.in_std) return false;
    const x = c.source(object);
    const of = c.table.types()[info.generic orelse s].name;
    if (std.mem.eql(u8, of, "std::BufferedWriter") and isOneOf(name, &.{ "stream", "inner", "into_inner", "get_ref", "get_mut" })) {
        try c.report(at, "unknown-function", try c.print("`{s}` has no function `{s}`: the stream can't be reached while the writer may hold bytes for it, so that a `sync` of it can't come before they are written", .{ try c.named(info), name }), try c.print("end the writer first, which writes what it holds and gives the stream back: `let stream = try {s}.finish(io)`, then `try stream.sync(io)`", .{x}));
    } else if (std.mem.eql(u8, of, "std::BufferedWriter") and FileHabit.of(name) == .close) {
        writerEnded(c, object);
        try c.report(at, "close", try c.print("there is no `std::BufferedWriter.{s}`: a buffered writer ends with `finish`, which writes what it holds and gives the stream back, and the stream closes when it goes out of scope", .{name}), try c.print("write `try (own {s}).finish(io)` where the writes are done; or `(own {s}).discard()`, to drop what it holds on purpose", .{ x, x }));
    } else if (std.mem.eql(u8, of, "fs::Draft") and FileHabit.of(name) == .close) {
        writerEnded(c, object);
        try c.report(at, "close", try c.print("there is no `fs::Draft.{s}`: a draft ends with `finish`, which puts what was written in place of the file, or `discard`, which drops it and leaves the file as it was", .{name}), try c.print("write `try (own {s}).finish(io)` where the writes are done; or `(own {s}).discard()`, to leave the file as it was", .{ x, x }));
    } else if (std.mem.eql(u8, of, "fs::Draft") and isOneOf(name, &.{ "commit", "persist", "save", "sync", "flush", "rename", "replace" })) {
        writerEnded(c, object);
        const why = if (isOneOf(name, &.{ "sync", "flush" })) "`finish` syncs what was written as it puts it in place of the file, and nothing reaches the file before it" else "`finish` puts what was written in place of the file, at once";
        const message = try c.print("`fs::Draft` has no function `{s}`: {s}", .{ name, why });
        const a = try c.argsAlone(m.args);
        const io_arg = a.types.len == 1 and c.table.list.capability(a.types[0]) == .io;
        // `finish` takes the draft with `own`, so it is called with `.`, as `->` may have been.
        if (io_arg)
            try c.reportEdit(at, "unknown-function", message, .{ .start = object.start, .end = @intCast(at + name.len), .text = try c.print("(own {s}).finish", .{x}) })
        else
            try c.report(at, "unknown-function", message, try c.print("write `try (own {s}).finish(io)`", .{x}));
    } else if (std.mem.eql(u8, of, "std::BufferedReader") and FileHabit.of(name) == .close) {
        try c.report(at, "close", try c.print("there is no `std::BufferedReader.{s}`: a buffered reader closes its stream when it goes out of scope, as memory is freed", .{name}), try c.print("remove the call, and let `{s}` go out of scope", .{x}));
    } else if (std.mem.eql(u8, of, "fs::FileWriter") and std.ascii.eqlIgnoreCase(name, "flush")) {
        try c.report(at, "unknown-function", try c.print("`fs::FileWriter` has no function `{s}`: it holds nothing back, as each `write` is one write to the OS", .{name}), try c.print("remove the call; to write in fewer, larger writes, give the file to a buffered writer, `var out = std::BufferedWriter<fs::FileWriter>.new({s})`, which has `out->flush(io)`; to learn that the data reached the disk, call `try {s}.sync(io)`", .{ x, x }));
    } else return false;
    return true;
}

/// The end of a fix that passes `io`: nothing when the body has one, or how to declare it.
pub fn ioFix(c: *Checker) ![]const u8 {
    return (try headerEdit(c, .io, false)).text;
}

/// What a fix needs of the header of the body's function or test, in words, the end of the
/// fix, and as pieces of its edit (`Checker.header`): with `need`, the capability the code
/// passes, where the body has none; with `fails`, a result that `try` passes a `std::IoError`
/// up to, where it has none; and at each call of the function, the capability passed and the
/// error passed up (`passAtCalls`), `edit` false where a call is one the edit can't change.
/// A `cpu` comes from the `io` the body takes, or that `main` or a test is given for it, by
/// `let cpu = io.cpu()` first (design/effects.md, Effects). A header fixed from outside
/// (`fixedBy`) is never edited, and `edit` is false: a capability it lacks is said in words,
/// and where the header can't take one, as `std`'s interface or C fixes it, the words are
/// the whole fix, `instead`, as code that passes it can't be written there.
pub fn headerEdit(c: *Checker, need: ?Capability, fails: bool) !struct { text: []const u8, pieces: []const diag.Piece, edit: bool = true, instead: ?[]const u8 = null } {
    var add_io = need == .io and !holdsLocal(c, "io", .io);
    var add_cpu = false;
    var derive: ?[]const u8 = null;
    if (need == .cpu and !holdsLocal(c, "cpu", .cpu)) {
        // An anonymous function reads none, which its own error says.
        const h = c.header orelse return .{ .text = "", .pieces = &.{}, .edit = false };
        if (capabilityParam(c, .cpu)) |p| return .{ .text = try c.print("; the `std::Cpu` here is `{s}`: pass it", .{p}), .pieces = &.{}, .edit = false };
        if (capabilityParam(c, .io)) |x| {
            derive = try c.print("let cpu = {s}.cpu()", .{x});
        } else if (c.sig == null or c.sig.?.is_main) {
            // A test that takes a simulated world binds its `io` first.
            if (h.test_decl) |t| if (t.params.len > 0) return .{ .text = try c.print("; bind `let io: std::Io = {s}.io()` and `let cpu = io.cpu()` first in the test", .{t.params[0].name.text}), .pieces = &.{}, .edit = false };
            add_io = true;
            derive = "let cpu = io.cpu()";
        } else add_cpu = true;
    }
    const added: ?Capability = if (add_io) .io else if (add_cpu) .cpu else null;
    if (fixedBy(c)) |by| fixed: {
        // `mayTry` never writes a `try` that needs a result declared here.
        const cap = added orelse if (derive != null) break :fixed else return .{ .text = "", .pieces = &.{} };
        const name = try c.named(c.sig.?);
        if (!std.mem.eql(u8, by, "C") and !theirs(c, by)) return .{ .text = try c.print("; `{s}` has no `{s}`, and `{s}` gives it its signature: take `{s}` as the last parameter of `{s}` in `{s}` and in each function that implements it, and pass it at each call", .{ name, cap.word(), by, cap.param(), c.sig.?.short, by }), .pieces = &.{}, .edit = false };
        const instead = if (std.mem.eql(u8, by, "C"))
            try c.print("`{s}` has no `{s}`, and can't take one: C calls an `export fn` and passes none, so leave the {s} to its caller: return what to write, or keep it where the caller reads it", .{ name, cap.word(), if (cap == .io) "I/O" else "tasks" })
        else
            try c.print("`{s}` has no `{s}`, and can't take one: `{s}` gives it its signature, so do the {s} in a function that takes `{s}`", .{ name, cap.word(), by, if (cap == .io) "I/O" else "tasks", cap.word() });
        return .{ .text = try c.print("; {s}", .{instead}), .pieces = &.{}, .edit = false, .instead = instead };
    }
    if (add_io and derive == null) if (c.sig) |s| for (s.params) |param| {
        if (c.table.list.capability(param.type) != .cpu) continue;
        return .{ .text = try c.print("; replace `{s}: std::Cpu` with `io: std::Io` and derive `let {s} = io.cpu()` in the body; pass `io` at each call", .{ param.name, param.name }), .pieces = &.{}, .edit = false };
    };
    const ret = if (fails and !passesIoError(c)) try failingRet(c) else null;
    var pieces: std.ArrayList(diag.Piece) = .empty;
    var held = false;
    var in_turn: []const u8 = "";
    if (c.header) |h| {
        if (derive) |d| {
            const at = h.first orelse return .{ .text = "", .pieces = &.{}, .edit = false };
            try pieces.append(c.arena, .{ .start = at, .end = at, .text = try c.print("{s}\n    ", .{d}) });
        }
        if (added) |cap| try pieces.append(c.arena, .{ .start = h.io.start, .end = h.io.end, .text = try std.mem.replaceOwned(u8, c.arena, h.io.text, "io: std::Io", cap.param()) });
        // Each call passes the capability the function takes, and its error up with `try`,
        // and each caller that lacks either gets it in turn; start-up calls `main`, the
        // test runner a test.
        if (added != null or ret != null) if (c.sig) |sig| if (!sig.is_main) {
            const calls = try passAtCalls(c, sig, h.decl.?, if (added) |cap| cap.word() else null, ret != null);
            try pieces.appendSlice(c.arena, calls.pieces);
            held = calls.held();
            in_turn = try calls.inTurn(c);
        };
        if (ret) |r| try pieces.append(c.arena, .{ .start = h.ret[0], .end = h.ret[1], .text = if (h.ret[0] == h.ret[1]) try c.print(" {s}", .{r}) else r });
    }
    const first = if (derive) |d| try c.print(", deriving `{s}` first", .{d}) else "";
    const sig = c.sig orelse return .{ .text = if (add_io) try c.print(", and take `(io: std::Io)` after the test's name{s}", .{first}) else if (derive) |d| try c.print(", and derive `{s}` first in the test", .{d}) else "", .pieces = pieces.items };
    const main = sig.is_main;
    const where = try c.print("as the last parameter of `{s}`", .{try c.named(sig)});
    const text = if (main and add_io)
        try c.print(", and declare `io` on `main`: `{s}`{s}", .{ try mainWith(c, ret), first })
    else if (added != null and ret != null)
        try c.print(", take `{s}` {s}, which each call passes, and declare `{s}` to return `{s}`", .{ added.?.param(), where, try c.named(sig), ret.? })
    else if (added) |cap|
        try c.print(", and take `{s}` {s}, which each call passes", .{ cap.param(), where })
    else if (derive != null and ret != null)
        try c.print(", derive `{s}` first in `{s}`, and declare `{s}` to return `{s}`", .{ derive.?, try c.named(sig), try c.named(sig), ret.? })
    else if (derive) |d|
        try c.print(", and derive `{s}` first in `{s}`", .{ d, try c.named(sig) })
    else if (ret) |r|
        try c.print(", and declare `{s}` to return `{s}`", .{ try c.named(sig), r })
    else
        "";
    return .{ .text = try c.print("{s}{s}", .{ text, in_turn }), .pieces = pieces.items, .edit = !held };
}

/// Whether the body holds the capability `cap` as a local or parameter named `name`.
fn holdsLocal(c: *Checker, name: []const u8, cap: Capability) bool {
    const i = c.findLocal(name) orelse return false;
    return c.table.list.capability(c.locals.items[i].type) == cap;
}

/// The name of the parameter of the body's function or test that holds `cap`, if any.
fn capabilityParam(c: *Checker, cap: Capability) ?[]const u8 {
    if (c.sig) |s| {
        for (s.params) |p| if (c.table.list.capability(p.type) == cap) return p.name;
    } else if (c.header) |h| if (h.test_decl) |t| for (t.params) |p| {
        if (Capability.named(p.type_name.text) == cap) return p.name.text;
    };
    return null;
}

/// What fixes the header of the body's function from outside, so that no fix edits it: the
/// interface that gives it its signature, or "C", which calls an `export fn`. Null for any
/// other function and a test. `main`'s header is start-up's, which takes `io` and a result
/// that fails within its shape (`mainWith`).
pub fn fixedBy(c: *Checker) ?[]const u8 {
    const sig = c.sig orelse return null;
    if (sig.exported) return "C";
    return sig.fixed_by;
}

/// Whether the interface named `by` is another package's, `std`'s or a dependency's, which
/// no fix of this package's code edits. `by` is spelled as the body's function's own module
/// writes it (see `Signature.fixed_by`).
fn theirs(c: *Checker, by: []const u8) bool {
    for (c.table.types()) |info| if (info.iface != null and std.mem.eql(u8, spelledIn(c.sig.?.src, info.src, info.name), by)) {
        return info.src.in_std or if (info.src.package) |p| p.dep else false;
    };
    // One the table doesn't hold, as `std::Cleanup`, the compiler gives.
    return true;
}

/// The result the body's function declares for `try` to pass a `std::IoError` up, which
/// it doesn't: `T!std::IoError` for a `T` or a `?T`, `!std::IoError` for none; null for
/// one that fails with an error, or may, which `try` can't change.
fn failingRet(c: *Checker) !?[]const u8 {
    const r = c.sig.?.ret orelse return "!std::IoError";
    if (r.base().isUnion()) return null;
    return try c.print("{s}!std::IoError", .{try c.tn(r)});
}

/// Where a fix declares a capability on `f`: after its last parameter or in its empty
/// `()`. Also finds the result span, empty after the `)` for none.
pub fn headerOfFn(text: []const u8, f: ast.Fn) Checker.Header {
    const first: usize = if (f.on_value) 1 else 0;
    const own = f.params[first..];
    var k: u32 = @intCast(f.name.start + f.name.text.len);
    while (text[k] != '(') k += 1;
    var io: diag.Piece = .{ .start = k + 1, .end = k + 1, .text = "io: std::Io" };
    if (own.len > 0) {
        // The type as the parse read it, which a habit it rewrote, `int*` read `?Ptr<i32>`, makes
        // longer than what is written: the `)` is the first one after its start that its
        // own parentheses, as a function type's, don't close.
        const t = own[own.len - 1].type_name;
        k = t.start;
        var depth: u32 = 0;
        while (text[k] != ')' or depth > 0) : (k += 1) switch (text[k]) {
            '(' => depth += 1,
            ')' => depth -= 1,
            else => {},
        };
        const after: u32 = @min(k, t.start + t.text.len);
        io = .{ .start = after, .end = after, .text = ", io: std::Io" };
    }
    while (text[k] != ')') k += 1;
    const ret: [2]u32 = if (f.ret) |r| .{ r.start, @intCast(r.start + r.text.len) } else .{ k + 1, k + 1 };
    return .{ .io = io, .ret = ret, .decl = .of(f), .first = if (f.body.len > 0) @import("../match.zig").stmtStart(f.body[0]) else null };
}

/// Where a fix declares `io` on `t`: after its name, a space between, as the formatter writes
/// it. A test passes any error up.
pub fn headerOfTest(t: ast.Test) Checker.Header {
    const at: u32 = @intCast(t.name_start + t.name.len + 2);
    return .{ .io = .{ .start = at, .end = at, .text = " (io: std::Io)" }, .ret = .{ at, at }, .test_decl = t, .first = if (t.body.len > 0) @import("../match.zig").stmtStart(t.body[0]) else null };
}

/// What a body found it lacks (see `missingCapability`).
pub const CheckerState = struct {
    /// The capabilities the body reads and its function or test doesn't take, each
    /// reported at its first read.
    lacks: std.EnumSet(Capability) = .empty,

    /// Whether a walk of a loop changes each field (see `Checker.walk_state`).
    pub const walk_state = .{
        .lacks = .saved, // a walk rolled back drops its report
    };
};

/// Reports `cap`, `io` or `cpu`, read at `at` in a body whose function or test doesn't take
/// it, once a body: a capability comes only as a parameter (design/effects.md, Effects). The fix
/// declares it on the function, in the order of capabilities, and passes it at each call
/// of the module, and of the modules that import a `pub` one, in whichever file each is, an
/// edit where nothing names the function as a value and each file that may call it was
/// read (`CallsFound.partial`); a caller that lacks it in turn
/// gets this error once its call passes it, so the chain of fixes ends at `main`. A
/// function that takes it under another name writes that name. A test gets the headers
/// the test runner fills (`testLacks`).
pub fn missingCapability(c: *Checker, at: u32, cap: Capability) !void {
    if (c.capabilities.lacks.contains(cap)) return;
    c.capabilities.lacks.insert(cap);
    const name = @tagName(cap);
    const message = try c.print("there is no `{s}` here", .{name});
    // An anonymous function reads none (design/effects.md, Effects).
    const h = c.header orelse return c.report(at, "unknown-name", try c.print("{s}: an anonymous function reads no capability", .{message}), try c.print("have the function it is passed to take `{s}: {s}` and hand it to it as a parameter, as in `fn(…, {s})`; or write the loop in place, in a function that takes `{s}`", .{ name, cap.typeName(), cap.typeName(), name }));
    const sig = c.sig orelse return testLacks(c, at, cap, h.test_decl.?, message);
    const fn_name = try c.named(sig);
    // A parameter holds it under another name: `io_out`, or one `capability-name` renames.
    for (sig.params) |p| if (c.table.list.capability(p.type) == cap) {
        const why = try c.print("{s}: `{s}` takes its `{s}` as `{s}`", .{ message, fn_name, cap.typeName(), p.name });
        if (ast.capabilityWord(p.name)) |w| if (std.mem.eql(u8, w, name)) {
            const piece: diag.Piece = .{ .start = at, .end = @intCast(at + name.len), .text = p.name };
            return c.diags.addEdit(c.src, at, "unknown-name", why, try c.print("write `{s}`", .{p.name}), try c.arena.dupe(diag.Piece, &.{piece}));
        };
        return c.report(at, "unknown-name", why, try c.print("rename the parameter `{s}` `{s}`, and each use of it", .{ p.name, name }));
    };
    const main = sig.is_main;
    if (cap == .cpu) {
        for (sig.params) |p| if (c.table.list.capability(p.type) == .io) {
            return c.report(at, "unknown-name", try c.print("{s}: this function takes `io`, not a second capability", .{message}), try c.print("derive `let cpu = {s}.cpu()` before this use", .{p.name}));
        };
        if (main) return c.report(at, "unknown-name", try c.print("{s}: start-up gives `main` an `io`, not a `cpu`", .{message}), "add `io: std::Io` as the last parameter of `main`, and derive `let cpu = io.cpu()` in the body");
    } else for (sig.params) |p| {
        if (c.table.list.capability(p.type) != .cpu) continue;
        return c.report(at, "unknown-name", try c.print("{s}: a function that takes `cpu` has no I/O authority", .{message}), try c.print("replace `{s}: std::Cpu` with `io: std::Io`, derive `let {s} = io.cpu()` where needed, and pass `io` at each call", .{ p.name, p.name }));
    }
    const why = if (main)
        try c.print("{s}: start-up gives `main` {f} only when it declares one", .{ message, diag.an(name) })
    else
        try c.print("{s}: `{s}` takes no `{s}`, which a function gets only as a parameter, from its caller", .{ message, fn_name, name });
    if (fixedBy(c)) |by| {
        const fix = if (!std.mem.eql(u8, by, "C") and !theirs(c, by))
            try c.print("`{s}` gives `{s}` its signature: take `{s}: {s}` as the last parameter of `{s}` in `{s}` and in each function that implements it, and pass it at each call", .{ by, fn_name, name, cap.typeName(), sig.short, by })
        else if (std.mem.eql(u8, by, "C"))
            try c.print("`{s}` can't take {f}: C calls an `export fn` and passes none, so leave the work that needs it to its caller", .{ fn_name, diag.an(name) })
        else
            try c.print("`{s}` can't take {f}: `{s}` gives it its signature, so do the work that needs it in a function that takes `{s}`", .{ fn_name, diag.an(name), by, name });
        return c.report(at, "unknown-name", why, fix);
    }
    // The capability is last.
    const param: ast.Param = .{ .name = .{ .text = name, .start = 0 }, .mode = null, .type_name = .{ .text = cap.typeName(), .start = 0 } };
    var decl = h.decl.?;
    decl.params = try std.mem.concat(c.arena, ast.Param, &.{ decl.params, &.{param} });
    var pieces: std.ArrayList(diag.Piece) = .empty;
    try pieces.append(c.arena, if (cap == .io) h.io else .{ .start = h.io.start, .end = h.io.end, .text = try std.mem.replaceOwned(u8, c.arena, h.io.text, "io: std::Io", "cpu: std::Cpu") });
    var import: []const u8 = "";
    if (!c.file.imported(0)) {
        try pieces.append(c.arena, try c.file.importPiece(c.arena, "import std"));
        import = ", with `import std` at the top of the file";
    }
    const calls = try passAtCalls(c, sig, decl, name, false);
    try pieces.appendSlice(c.arena, calls.pieces);
    const header = try c.print("{s}{f}", .{ if (sig.public) "pub " else "", decl });
    const fix = if (calls.lines.len == 0 and !calls.unsure)
        try c.print("declare it on `{s}`: `{s}`{s}{s}", .{ fn_name, header, import, try calls.inTurn(c) })
    else
        try c.print("declare it on `{s}`, `{s}`{s}, and pass it at each call{s}{s}", .{ fn_name, header, import, try calls.inTurn(c), if (calls.unsure) "" else ":" });
    const detail = if (calls.unsure) null else if (calls.lines.len > 0) calls.lines else null;
    try c.diags.addDetail(c.src, at, "unknown-name", why, fix, detail);
    // One edit fixes it where it edits each use of the function.
    if (!calls.held()) c.diags.items.items[c.diags.items.items.len - 1].edit = pieces.items;
}

/// A test gets real `io` or a simulated world from its header. A simulated handle is
/// a projection of that world, not an extra parameter (design/tooling.md, Tests).
fn testLacks(c: *Checker, at: u32, cap: Capability, t: ast.Test, message: []const u8) !void {
    const has_io = c.findLocal("io") != null;
    const has_sim = if (c.findLocal("sim")) |i| c.table.list.isTestingWorld(c.locals.items[i].type) else false;
    const why = try c.print("{s}: the test runner gives the test its world or real `io` when declared in its header", .{message});
    var pieces: std.ArrayList(diag.Piece) = .empty;
    const head = headerOfTest(t).io;
    if (cap == .io) {
        const std_module = try c.file.fixModule(c.arena, 0);
        const derive = try c.print("let io: {s}::Io = sim.io()", .{std_module.name});
        const body = t.body;
        const fix = if (has_sim)
            try c.print("bind `{s}` at the start of the test", .{derive})
        else
            try c.print("{s}; for a simulated test, bind `{s}` at the start of the body", .{ try testHeader(c.diags, t, false), derive });
        if (body.len == 0 or (has_sim and t.params.len == 0) or
            (!has_sim and (t.params.len != 0 or c.findLocal("sim") != null))) return c.report(at, "unknown-name", why, fix);
        var imports: std.ArrayList([]const u8) = .empty;
        if (try std_module.importLine(c.arena)) |line| try imports.append(c.arena, line);
        if (!has_sim) {
            const m = c.file.modules.find("std::testing") orelse return c.report(at, "unknown-name", why, fix);
            const testing = try c.file.fixModule(c.arena, m);
            try pieces.append(c.arena, .{ .start = head.start, .end = head.end, .text = try c.print(" (sim: {s}::World)", .{testing.name}) });
            if (try testing.importLine(c.arena)) |line| try imports.append(c.arena, line);
        }
        if (imports.items.len > 0) try pieces.append(c.arena, try c.file.importPiece(c.arena, try std.mem.join(c.arena, "\n", imports.items)));
        const first = @import("../match.zig").stmtStart(body[0]);
        try pieces.append(c.arena, .{ .start = first, .end = first, .text = try c.print("{s}\n    ", .{derive}) });
        return c.diags.addEdit(c.src, at, "unknown-name", why, fix, pieces.items);
    }
    const fix = if (has_io) "derive `let cpu = io.cpu()` in the test and pass `cpu`" else if (has_sim)
        "bind `let io: std::Io = sim.io()` and `let cpu = io.cpu()` in the test, then pass `cpu`"
    else
        try testHeader(c.diags, t, true);
    if (t.params.len > 0 and !has_io) return c.report(at, "unknown-name", why, fix);
    if (!has_io) try pieces.append(c.arena, head);
    var uses: Renames = .{ .arena = c.arena, .from = "cpu", .to = "io" };
    try ast.walk(t.body, &uses);
    try pieces.appendSlice(c.arena, uses.pieces.items);
    try c.diags.addEdit(c.src, at, "unknown-name", why, fix, pieces.items);
}

/// The pieces that write `to` for each use of the name `from`.
const Renames = struct {
    arena: Allocator,
    from: []const u8,
    to: []const u8,
    pieces: std.ArrayList(diag.Piece) = .empty,

    pub fn expr(r: *Renames, e: *const ast.Expr) error{OutOfMemory}!void {
        if (e.kind == .name and std.mem.eql(u8, e.kind.name, r.from)) try r.pieces.append(r.arena, .{ .start = e.start, .end = e.end, .text = r.to });
        try e.children(r);
    }
};

/// What a fix that gives the body's function the capability `name`, or with `fails` a result
/// that passes a `std::IoError` up, edits beyond its header (`passAtCalls`). `pieces` edit
/// each call and each caller changed in turn, in whichever file of the package each is, and
/// `lines` show each call as the edit writes it, as `    main.kova:12: greet(io)`.
const Passed = struct {
    pieces: []const diag.Piece,
    lines: []const u8,
    /// Each caller changed in turn, in words: `` `fn run(io: std::Io) !std::IoError` ``.
    callers: []const []const u8,
    /// A function of the chain named as a value, whose type the edit would change.
    value: ?[]const u8,
    /// A call of a function declared on a value can't be told from another's of its name.
    unsure: bool,
    /// A file that may hold a call wasn't read (`CallsFound.partial`).
    partial: bool,
    /// Why a caller can't be given what its call needs, in words, each the end of a fix:
    /// an anonymous function, which reads no capability, or a function whose header is
    /// fixed from outside (`fixedBy`), or whose result fails with another error.
    stuck: []const []const u8,

    /// Whether an edit of the calls may leave a use of the function unchanged, or a caller
    /// without what its call passes.
    pub fn held(p: Passed) bool {
        return p.unsure or p.value != null or p.partial or p.stuck.len > 0;
    }

    /// The callers changed in turn, as the end of a fix: "; so does each caller that lacks
    /// it, in turn: `fn run(io: std::Io)`", then what keeps the fix in words.
    pub fn inTurn(p: Passed, c: *Checker) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        if (p.callers.len > 0) try out.appendSlice(c.arena, "; so does each caller that lacks it, in turn: ");
        for (p.callers, 0..) |x, k| try out.print(c.arena, "{s}{s}", .{ if (k == 0) "" else if (k + 1 == p.callers.len) " and " else ", ", x });
        if (p.value) |v| try out.print(c.arena, "; `{s}` is passed as a value, whose function type changes as its header does", .{v});
        for (p.stuck) |x| try out.print(c.arena, "; {s}", .{x});
        return out.items;
    }
};

/// The calls of `sig`, declared as `decl`, given `name`, a capability, where it is given,
/// after the last argument, and with `fails`, where the function is given a result that
/// fails, after `try` too. A caller that lacks either gets it in turn, up the chain of calls,
/// so that the edit leaves no use of a capability its body lacks (design/effects.md,
/// Effects): a function the capability as its last parameter, which its own calls pass, or
/// a result that passes a `std::IoError` up, which its calls `try`; `main` the `io` start-up
/// gives it; a test the `(io: std::Io)` the test runner fills, or with a simulated world,
/// `let io: std::Io = sim.io()` first (design/tooling.md, Tests). `cpu` is derived from an
/// `io` there is, or that `main` or a test takes, by `let cpu = io.cpu()` first.
fn passAtCalls(c: *Checker, sig: *const Signature, decl: ast.FnHeader, name: ?[]const u8, fails: bool) !Passed {
    var up: Chain = .{ .c = c, .cap = if (name) |n| std.meta.stringToEnum(Capability, n).? else .io };
    try up.callees.append(c.arena, .{ .sig = sig, .decl = decl, .cap = name != null, .fails = fails });
    try up.turns.put(c.arena, @intFromPtr(sig), .{ .src = sig.src, .sig = sig, .callee = 0, .arg = name, .passes = true });
    try up.queue.append(c.arena, 0);
    var k: usize = 0;
    while (k < up.queue.items.len) : (k += 1) try up.visit(up.queue.items[k]);
    return up.passed();
}

/// The walk of `passAtCalls` up the chain of calls.
const Chain = struct {
    c: *Checker,
    /// The capability passed, where one is.
    cap: Capability,
    /// The functions whose calls change: the body's, then each caller given the capability
    /// or a result that fails, in turn.
    callees: std.ArrayList(Callee) = .empty,
    /// The callees whose calls are walked, again where one is given more.
    queue: std.ArrayList(usize) = .empty,
    /// Each function or test whose body holds a call that changes, by the address of its
    /// signature or test.
    turns: std.AutoArrayHashMapUnmanaged(usize, Turn) = .empty,
    /// The lines a caller starts with, before any piece at its first statement.
    first: std.ArrayList(diag.Piece) = .empty,
    /// The pieces of the callers' headers.
    headers: std.ArrayList(diag.Piece) = .empty,
    /// The files other than the body's given `import std`.
    std_given: std.AutoHashMapUnmanaged(usize, void) = .empty,
    value: ?[]const u8 = null,
    unsure: bool = false,
    partial: bool = false,
    stuck: std.ArrayList([]const u8) = .empty,

    const Callee = struct { sig: *const Signature, decl: ast.FnHeader, cap: bool = false, fails: bool = false, calls: ?generics.CallsFound = null };

    /// A function or test whose body holds a call that changes, and what the fix gives it.
    const Turn = struct {
        src: *const diag.Source,
        /// Its signature and header as declared, for a function.
        sig: ?*const Signature = null,
        decl: ?ast.FnHeader = null,
        /// Its place among `callees`, once its calls change.
        callee: ?usize = null,
        /// The name its calls pass the capability by, once it holds it, from the offset
        /// `from` on, where a `let` of the body binds it.
        arg: ?[]const u8 = null,
        from: u32 = 0,
        /// It passes a `std::IoError` up with `try`.
        passes: bool = false,
        /// What the fix writes: the capability, `io` for `main`, as its last parameter or the
        /// test's; its result; the line it starts with.
        param: bool = false,
        ret: ?[]const u8 = null,
        derive: ?[]const u8 = null,
    };

    /// Walks the calls of callee `i`, giving each caller what its call passes.
    fn visit(up: *Chain, i: usize) !void {
        const c = up.c;
        if (up.callees.items[i].calls == null) {
            const sig = up.callees.items[i].sig;
            const decl = up.callees.items[i].decl;
            // A function declared on a value is called on one, whose type a call doesn't
            // show: its calls are told apart by name only where no other such function has
            // it. One that `attach` reads as declared on a value, as `fn Counter.report(c:
            // Counter)`, is called as it is declared: its fix comes first, and writes each
            // call on the value.
            if (sig.on_value and decl.value == null) up.unsure = true;
            if (sig.on_value) for (c.table.sigs) |*other| {
                if (other != sig and other.on_value and std.mem.eql(u8, other.short, sig.short)) up.unsure = true;
            };
            const calls = try callsOf(c.arena, c.table.units, .{ .name = sig.short, .owner = decl.owner, .on_value = sig.on_value, .public = sig.public, .arity = sig.params.len - @intFromBool(sig.on_value), .src = sig.src });
            if (calls.values.items.len > 0 and up.value == null) up.value = sig.short;
            if (calls.partial) up.partial = true;
            up.callees.items[i].calls = calls;
        }
        const callee = up.callees.items[i];
        for (callee.calls.?.list.items) |call| {
            if (call.anon) {
                try up.block(if (callee.cap)
                    try c.print("an anonymous function calls `{s}`, and reads no capability: hand it `{s}` as a parameter, or write the loop in place", .{ callee.sig.short, up.cap.param() })
                else
                    try c.print("an anonymous function calls `{s}`, whose error it passes up or tests", .{callee.sig.short}));
                continue;
            }
            if (callee.cap and try up.holds(call) == null) {
                try up.cant(call, .cap);
                continue;
            }
            if (callee.fails and !try up.passesUp(call)) try up.cant(call, .fails);
        }
    }

    /// Says why the caller of `call` can't be given `what` its call needs.
    fn cant(up: *Chain, call: generics.Call, what: enum { cap, fails }) !void {
        const c = up.c;
        const needs = if (what == .cap) try c.print("take `{s}`", .{up.cap.param()}) else "pass a `std::IoError` up";
        switch (call.in) {
            .@"test" => |x| {
                const p = if (x.params.len > 0) x.params[0] else return up.block(try c.print("the test \"{s}\" can't {s}", .{ x.name, needs }));
                try up.block(try c.print("the test \"{s}\" takes a simulated world: bind `let io: std::Io = {s}.io()`{s} first in it", .{ x.name, p.name.text, if (up.cap == .cpu) " and `let cpu = io.cpu()`" else "" }));
            },
            .func => |f| {
                const s = up.sigOf(call.src, f) orelse return;
                const why = if (s.exported)
                    ": C calls an `export fn` and passes none"
                else if (s.fixed_by) |by|
                    try c.print(": `{s}` gives it its signature", .{by})
                else if (what == .fails and f.ret != null)
                    try c.print(": it returns `{s}`", .{f.ret.?.text})
                else if (what == .cap and up.cap == .io and capabilityOf(c, s, .cpu))
                    ": a function that takes `cpu` has no I/O authority"
                else
                    "";
                try up.block(try c.print("`{s}` can't {s}{s}", .{ try c.named(s), needs, why }));
            },
        }
    }

    /// Keeps the fix in words, for the reason `why`, said once.
    fn block(up: *Chain, why: []const u8) !void {
        for (up.stuck.items) |x| if (std.mem.eql(u8, x, why)) return;
        try up.stuck.append(up.c.arena, why);
    }

    /// Where `body` binds `name` by a `let` of its own, not in a block.
    fn letOf(body: []const ast.Stmt, name: []const u8) ?u32 {
        for (body) |stmt| if (stmt == .local and std.mem.eql(u8, stmt.local.name.text, name)) return @import("../match.zig").stmtStart(stmt);
        return null;
    }

    fn capabilityOf(c: *Checker, s: *const Signature, cap: Capability) bool {
        for (s.params) |p| if (c.table.list.capability(p.type) == cap) return true;
        return false;
    }

    /// The signature of `f`, of the file `src`.
    fn sigOf(up: *const Chain, src: *const diag.Source, f: *const ast.Fn) ?*const Signature {
        for (up.c.table.sigs) |*s| if (s.src == src and s.name_start == f.name.start) return s;
        return null;
    }

    /// The caller of `call`, the place it is first met.
    fn turnOf(up: *Chain, call: generics.Call) !?*Turn {
        const sig = switch (call.in) {
            .func => |f| up.sigOf(call.src, f) orelse return null,
            .@"test" => null,
        };
        const key = if (sig) |s| @intFromPtr(s) else @intFromPtr(call.in.@"test");
        const got = try up.turns.getOrPut(up.c.arena, key);
        if (!got.found_existing) got.value_ptr.* = .{ .src = call.src, .sig = sig, .decl = if (sig != null) .of(call.in.func.*) else null };
        return got.value_ptr;
    }

    /// The name the caller of `call` passes the capability by, given it where it lacks it;
    /// null where it can't be.
    fn holds(up: *Chain, call: generics.Call) !?[]const u8 {
        const t = try up.turnOf(call) orelse return null;
        if (t.arg) |a| return if (call.e.start >= t.from) a else null;
        const cap = up.cap;
        const text = call.src.text;
        switch (call.in) {
            .func => |f| {
                const s = t.sig.?;
                var io: ?[]const u8 = null;
                for (s.params) |p| switch (up.c.table.list.capability(p.type) orelse continue) {
                    .io => if (cap == .io) {
                        t.arg = p.name;
                        return p.name;
                    } else {
                        io = p.name;
                    },
                    // A function takes one capability, and `cpu` has no I/O authority.
                    .cpu => if (cap == .cpu) {
                        t.arg = p.name;
                        return p.name;
                    } else return null,
                    .capability => return null,
                };
                if (io) |x| return up.derive(t, call, f.body, try up.c.print("let cpu = {s}.cpu()", .{x}));
                if (s.exported or s.fixed_by != null or !try up.importsStd(call.src)) return null;
                const h = headerOfFn(text, f.*);
                t.param = true;
                if (s.is_main) {
                    try up.headers.append(up.c.arena, up.piece(h.io, call.src));
                    if (cap == .cpu) return up.derive(t, call, f.body, "let cpu = io.cpu()");
                    t.arg = "io";
                    return "io";
                }
                try up.headers.append(up.c.arena, up.piece(.{ .start = h.io.start, .end = h.io.end, .text = try std.mem.replaceOwned(u8, up.c.arena, h.io.text, "io: std::Io", cap.param()) }, call.src));
                t.arg = cap.word();
                try up.grow(t, f, .cap);
                return t.arg;
            },
            .@"test" => |x| {
                if (x.params.len == 0) {
                    if (!try up.importsStd(call.src)) return null;
                    t.param = true;
                    try up.headers.append(up.c.arena, up.piece(headerOfTest(x.*).io, call.src));
                    if (cap == .cpu) return up.derive(t, call, x.body, "let cpu = io.cpu()");
                    t.arg = "io";
                    return "io";
                }
                const p = x.params[0];
                if (Capability.named(p.type_name.text) == .io) {
                    if (cap == .io) {
                        t.arg = p.name.text;
                        return p.name.text;
                    }
                    return up.derive(t, call, x.body, try up.c.print("let cpu = {s}.cpu()", .{p.name.text}));
                }
                // A simulated world, whose `io` the body binds, or the fix does first; a
                // `cpu` the body derives itself.
                if (cap == .cpu) return if (letOf(x.body, "cpu") != null) up.derive(t, call, x.body, "") else null;
                if (!try up.importsStd(call.src)) return null;
                return up.derive(t, call, x.body, try up.c.print("let io: std::Io = {s}.io()", .{p.name.text}));
            },
        }
    }

    /// Writes `line` first in the body `body` of `t`, which binds the capability passed,
    /// for `call`; where the body binds it already, by a `let` of that name, the calls after
    /// it pass that.
    fn derive(up: *Chain, t: *Turn, call: generics.Call, body: []const ast.Stmt, line: []const u8) !?[]const u8 {
        if (letOf(body, up.cap.word())) |bound| {
            t.arg = up.cap.word();
            t.from = bound;
            return if (call.e.start >= bound) t.arg else null;
        }
        const at = @import("../match.zig").stmtStart(body[0]);
        try up.first.append(up.c.arena, up.piece(.{ .start = at, .end = at, .text = try up.c.print("{s}\n    ", .{line}) }, t.src));
        t.derive = line;
        t.arg = up.cap.word();
        return t.arg;
    }

    /// Whether the caller of `call` passes a `std::IoError` up with `try`, given a result
    /// that does where it doesn't; false where it can't be.
    fn passesUp(up: *Chain, call: generics.Call) !bool {
        const t = try up.turnOf(call) orelse return false;
        if (t.passes) return true;
        const f = switch (call.in) {
            .func => |f| f,
            // A test passes any error up.
            .@"test" => {
                t.passes = true;
                return true;
            },
        };
        const s = t.sig.?;
        if (s.ret) |r| if (r.base().isUnion()) {
            t.passes = r.isUnion() and r.unionError().namedIndex() == up.c.table.stdType("std::IoError");
            return t.passes;
        };
        // A result written with a `!` whose error didn't resolve takes no second one.
        const written_error = if (f.ret) |r| std.mem.indexOfScalar(u8, r.text, '!') != null else false;
        if (s.exported or s.fixed_by != null or f.view != null or f.place != null or written_error or !try up.importsStd(call.src)) return false;
        const ret = if (f.ret) |r| try up.c.print("{s}!std::IoError", .{r.text}) else "!std::IoError";
        const h = headerOfFn(call.src.text, f.*);
        try up.headers.append(up.c.arena, up.piece(.{ .start = h.ret[0], .end = h.ret[1], .text = if (h.ret[0] == h.ret[1]) try up.c.print(" {s}", .{ret}) else ret }, call.src));
        t.ret = ret;
        t.passes = true;
        if (!s.is_main) try up.grow(t, f, .fails);
        return true;
    }

    /// Has the calls of `t`'s function, `f`, pass what it is given now.
    fn grow(up: *Chain, t: *Turn, f: *const ast.Fn, what: enum { cap, fails }) !void {
        const i = t.callee orelse new: {
            try up.callees.append(up.c.arena, .{ .sig = t.sig.?, .decl = .of(f.*) });
            t.callee = up.callees.items.len - 1;
            break :new t.callee.?;
        };
        switch (what) {
            .cap => up.callees.items[i].cap = true,
            .fails => up.callees.items[i].fails = true,
        }
        try up.queue.append(up.c.arena, i);
    }

    /// `p` of the file `src`, as a piece of the fix of a diagnostic of the body's file.
    fn piece(up: *const Chain, p: diag.Piece, src: *const diag.Source) diag.Piece {
        var q = p;
        q.file = if (src == up.c.src) null else src.name;
        return q;
    }

    /// Whether the file `src` may name `std::Io` and `std::IoError` as written, given
    /// `import std` where it lacks it: the body's file gets it from the fix (`fixOf`),
    /// another here, once. False where it imports `std` under another name.
    fn importsStd(up: *Chain, src: *const diag.Source) !bool {
        if (src == up.c.src) return true;
        const u = for (up.c.table.units) |*u| {
            if (u.src == src) break u;
        } else return false;
        for (u.file.imports) |i| if (std.mem.eql(u8, i.path, "std")) return std.mem.eql(u8, i.binds(), "std");
        if ((try up.std_given.getOrPut(up.c.arena, @intFromPtr(src))).found_existing) return true;
        const last = if (u.file.imports.len > 0) u.file.imports[u.file.imports.len - 1].start else null;
        try up.headers.append(up.c.arena, up.piece(try src.importPiece(up.c.arena, last, "import std"), src));
        return true;
    }

    fn passed(up: *Chain) !Passed {
        const c = up.c;
        var pieces: std.ArrayList(diag.Piece) = .empty;
        try pieces.appendSlice(c.arena, up.first.items);
        try pieces.appendSlice(c.arena, up.headers.items);
        var lines: std.ArrayList(u8) = .empty;
        for (up.callees.items) |callee| for (callee.calls.?.list.items) |call| {
            if (call.anon) continue;
            const text = call.src.text;
            const e = call.e;
            const file = if (call.src == c.src) null else call.src.name;
            const name: ?[]const u8 = if (callee.cap) (if (try up.turnOf(call)) |t| t.arg orelse continue else continue) else null;
            const piece_: diag.Piece = if (name == null)
                .{ .start = e.start, .end = e.start, .text = "" }
            else if (call.args.len == 0)
                .{ .start = e.end - 1, .end = e.end - 1, .text = name.?, .file = file }
            else
                .{ .start = call.args[call.args.len - 1].end, .end = call.args[call.args.len - 1].end, .text = try c.print(", {s}", .{name.?}), .file = file };
            const try_word = if (callee.fails) "try " else "";
            if (name != null) try pieces.append(c.arena, piece_);
            if (callee.fails) try pieces.append(c.arena, .{ .start = call.try_at, .end = call.try_at, .text = try_word, .file = file });
            try lines.print(c.arena, "    {s}:{d}: {s}{s}{s}{s}\n", .{ call.src.name, call.src.lineCol(e.start).line, try_word, text[call.try_at..piece_.start], piece_.text, text[piece_.end..e.end] });
        };
        // The callers changed, in the order they were met.
        var callers: std.ArrayList([]const u8) = .empty;
        for (up.turns.keys()[1..], up.turns.values()[1..]) |key, t| {
            if (!t.param and t.ret == null and t.derive == null) continue;
            const starts = if (t.derive) |d| try c.print(", which starts with `{s}`", .{d}) else "";
            const said = if (t.sig) |s| said: {
                if (!t.param and t.ret == null) break :said try c.print("`{s}`", .{try c.named(s)});
                var h = t.decl.?;
                if (t.param) {
                    const cap: Capability = if (s.is_main) .io else up.cap;
                    const param: ast.Param = .{ .name = .{ .text = cap.word(), .start = 0 }, .mode = null, .type_name = .{ .text = cap.typeName(), .start = 0 } };
                    h.params = try std.mem.concat(c.arena, ast.Param, &.{ h.params, &.{param} });
                }
                if (t.ret) |r| h.ret = r;
                break :said try c.print("`{s}{f}`", .{ if (s.public) "pub " else "", h });
            } else said: {
                const x: *const ast.Test = @ptrFromInt(key);
                break :said if (t.param) try c.print("`test \"{s}\" (io: std::Io)`", .{x.name}) else try c.print("the test \"{s}\"", .{x.name});
            };
            try callers.append(c.arena, try c.print("{s}{s}", .{ said, starts }));
        }
        return .{ .pieces = pieces.items, .lines = lines.items, .callers = callers.items, .value = up.value, .unsure = up.unsure, .partial = up.partial, .stuck = up.stuck.items };
    }
};

/// `main`'s header with `io: std::Io` as its last parameter,
/// and the result `ret` if given, for a fix that declares it.
fn mainWith(c: *Checker, ret: ?[]const u8) ![]const u8 {
    const sig = c.sig.?;
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(c.arena, "fn main(");
    for (sig.params) |p| try out.print(c.arena, "{s}: {s}, ", .{ p.name, try c.tn(p.type) });
    try out.appendSlice(c.arena, "io: std::Io");
    try out.appendSlice(c.arena, ")");
    if (ret) |r| try out.print(c.arena, " {s}", .{r}) else if (sig.ret) |r| try out.print(c.arena, " {s}", .{try c.tn(r)});
    return out.items;
}

/// The header of the body's function as declared, without its parameter `skip`, as the fix
/// for one it never reads gives it: `fn main()`, `pub fn Db.open(path: String) Db!DbError`.
pub fn sigWithout(c: *Checker, skip: usize) ![]const u8 {
    var h = c.header.?.decl.?;
    // The value a function is declared on is no parameter of the list.
    const k = if (h.value != null) skip - 1 else skip;
    h.params = try std.mem.concat(c.arena, ast.Param, &.{ h.params[0..k], h.params[k + 1 ..] });
    return c.print("{s}{f}", .{ if (c.sig.?.public) "pub " else "", h });
}

/// Reports `object.name(args)`, `e`, on a capability of kind `cap`, outside `std`: its
/// functions are `std`'s own, and a program does I/O through the functions of a
/// module, which take the capability (design/effects.md, Effects).
fn capabilityCall(c: *Checker, e: *const ast.Expr, cap: Capability) !void {
    const call = e.kind.method_call;
    const name = call.name.text;
    const x = c.source(call.object);
    const first = if (call.args.len > 0) c.source(call.args[0]) else "text";
    if (std.ascii.eqlIgnoreCase(name, "exit")) return exitHabit(c, e.start, try c.print("{s}.{s}", .{ x, name }), call.args);
    // Cancellation's spellings: whether it stopped, and a cancel by hand.
    if (isCancelledHabit(name)) return c.reportEdit(call.name.start, "unknown-function", try c.print("`{s}` has no function `{s}`: whether a cancel stopped a capability is asked of it, `cancelled()`, as whether a time limit did is, `timed_out()`", .{ cap.typeName(), name }), .of(e, try c.print("{s}.cancelled()", .{x})));
    // A deadline's spellings: whether it stopped one, and one set by hand.
    if (isTimedOutHabit(name)) return c.reportEdit(call.name.start, "unknown-function", try c.print("`{s}` has no function `{s}`: whether a time limit stopped a capability is asked of it, `timed_out()`, as whether a cancel did is, `cancelled()`", .{ cap.typeName(), name }), .of(e, try c.print("{s}.timed_out()", .{x})));
    if (isDeadlineHabit(name)) return c.reportFix(call.name.start, "unknown-function", try c.print("`{s}` has no function `{s}`: a time limit is the `io` narrowed, `{s}.within(d)`, written in the call it bounds", .{ cap.typeName(), name, x }), try c.deadlineFix(e, call.args, x, null));
    // A stop's spellings: an `io` that ends when a `std::Stop` happens.
    if (cap == .io and isUntilHabit(name)) return c.report(call.name.start, "unknown-function", try c.print("`{s}` has no function `{s}`: an `io` that stops once a `std::Stop` has happened is `{s}.until(stop)`, written in the call it ends", .{ cap.typeName(), name, x }), try c.print("write `{s}.until({s})` in place of `{s}` in the call it ends", .{ x, if (call.args.len > 0) c.source(call.args[0]) else "stop", x }));
    if (isCancelCall(name)) return c.report(call.name.start, "unknown-function", try c.print("`{s}` has no function `{s}`: a capability stops when the block that gave it to its task cancels, at its time limit, or at a `std::Stop` it waits until, and nothing else stops it", .{ cap.typeName(), name }), leave_fix);
    // Time as a function of the capability, as `io.sleep(d)` and `io.now()`.
    if (cap == .io and (std.ascii.eqlIgnoreCase(name, "sleep") or std.ascii.eqlIgnoreCase(name, "now"))) {
        const now = std.ascii.eqlIgnoreCase(name, "now");
        const clock = Clock.wanted(c) orelse .monotonic;
        const read = if (clock == .calendar) "now" else "monotonic";
        const code = if (now) try c.print("time::{s}({s})", .{ read, x }) else try c.print("time::sleep({s}, {s})", .{ if (call.args.len > 0) first else "100ms", x });
        return c.reportFix(call.name.start, "unknown-function", try c.print("`{s}` has no function `{s}`: the clock is reached through the functions of `std::time`, which take `{s}`, as all I/O is", .{ cap.typeName(), name, x }), try c.callFix(.{ .start = e.start, .end = e.end, .text = code, .import = "std::time" }, c.stdRet("std::time", if (now) read else "sleep")));
    }
    if (cap == .io and (isFailureHabit(name) or isPeerHabit(name))) return c.peerHabit(call.name.start, try c.print("`{s}` has no function `{s}`", .{ cap.typeName(), name }));
    if (cap == .io) if (RawIo.named(name)) |r| {
        const m = c.file.modules.find(r.module).?;
        const message = try c.print("`{s}` is a function of `std::Io` that only `std` calls: a program does I/O through the functions of a module, which take `{s}`", .{ name, x });
        const second = if (call.args.len > 1) c.source(call.args[1]) else "to";
        const written = try r.fix(c.arena, x, first, second);
        // A call alone, given the arguments the fix needs, is the edit.
        const given = call.args.len == r.arity();
        if (given and std.mem.count(u8, written, "`") == 2 and written[written.len - 1] == '`') {
            const function = r.value[std.mem.lastIndexOf(u8, r.value, "::").? + 2 ..];
            return c.reportFix(call.name.start, "not-built", message, try c.callFix(.{ .start = e.start, .end = e.end, .text = written[1 .. written.len - 1], .import = r.module }, c.stdRet(r.module, function)));
        }
        return c.report(call.name.start, "not-built", message, try c.print("write {s}{s}", .{ written, try c.file.importIt(c.arena, m) }));
    };
    const printing = std.mem.indexOf(u8, name, "print") != null or std.mem.indexOf(u8, name, "write") != null or std.mem.eql(u8, name, "log");
    const fix: Checker.Fix = if (cap == .io and printing and call.args.len == 1)
        try c.callFix(.{ .start = e.start, .end = e.end, .text = try c.print("stdout::print({s}, {s})", .{ first, x }), .import = "std::stdout" }, c.stdRet("std::stdout", "print"))
    else if (cap == .io and printing)
        .{ .text = try c.print("write `stdout::print({s}, {s})`{s}", .{ if (call.args.len > 0) first else "\"…\\n\"", x, try c.file.importIt(c.arena, c.file.modules.find("std::stdout").?) }) }
    else if (cap == .io)
        .{ .text = try c.print("call a function of a module that takes `{s}`, as `stdout::print(text, {s})` or `env::get(name, {s})`", .{ x, x, x }) }
    else
        .{ .text = try c.print("pass `{s}` on where `{s}` is taken", .{ x, cap.typeName() }) };
    const why = if (cap == .io) ": a program does I/O through the functions of a module that takes `io`" else "";
    try c.reportFix(call.name.start, "unknown-function", try c.print("`{s}` has no public function `{s}`{s}", .{ cap.typeName(), name, why }), fix);
}
