//! Terminal habits (design/effects.md, Terminals): other languages' ways to ask whether a
//! stream is a terminal, answered with `f.is_tty(io)` on its `fs::FileReader` or
//! `fs::FileWriter`: C's `isatty(fd)`, Python's `os.isatty(fd)` and `sys.stdout.isatty()`, Go's
//! `term.IsTerminal(fd)`, Rust's `is_terminal()`, Node's `isTTY`. And their ways to talk to the
//! person, through a `tty::Terminal`: a password, Python's `getpass` and Go's `ReadPassword`
//! (`terminal->read_secret`); the size, Python's `get_terminal_size`, Go's `GetSize` and Node's
//! `columns` (`terminal.size(io)`); raw mode, Go's `MakeRaw`, Node's `setRawMode` and Python's
//! `tty.setraw` (the `hold` block of a `tty::Raw`).

const std = @import("std");
const ast = @import("../../ast.zig");
const Checker = @import("../../checker.zig").Checker;
const habits = @import("../habits.zig");
const Shape = habits.Shape;
const isOneOf = @import("../helpers.zig").isOneOf;
const stripParens = @import("../helpers.zig").stripParens;
const StandardStream = @import("io.zig").StandardStream;

/// Another language's names for `is_tty`.
const names = &.{ "isatty", "Isatty", "IsTerminal", "is_terminal", "isTerminal", "isTTY", "isTty", "IsTTY", "is_tty" };

/// Another language's names for `read_secret`, for `size` and for raw mode.
const secret_names = &.{ "getpass", "ReadPassword", "read_password", "prompt_password", "readPassword" };
const size_names = [_][]const u8{ "get_terminal_size", "GetSize", "get_size", "getSize", "terminal_size", "getWindowSize" };
const raw_names = &.{ "MakeRaw", "make_raw", "setraw", "setcbreak", "setRawMode", "set_raw_mode", "enable_raw_mode" };

pub const call_rows = [_]habits.Row{
    // C's `isatty(fd)`, Python's `os.isatty(fd)`, Go's `term.IsTerminal(fd)`.
    .{ .qualifiers = &.{ "", "os", "term", "terminal", "unix", "unistd", "posix", "libc", "tty" }, .names = names, .handler = fdCall },
    // Python's `sys.stdout.isatty()`, Node's `process.stdout.isTTY()`.
    .{ .qualifiers = &.{ "sys.stdin", "sys.stdout", "sys.stderr", "process.stdin", "process.stdout", "process.stderr" }, .names = names, .handler = streamCall },
    // Python's `getpass.getpass(prompt)`, C's `getpass(prompt)`, Go's `term.ReadPassword(fd)`,
    // Rust's `rpassword::prompt_password(prompt)`.
    .{ .qualifiers = &.{ "", "getpass", "term", "terminal", "rpassword", "tty", "unistd", "libc" }, .names = secret_names, .handler = secretCall },
    // Python's `os.get_terminal_size()` and `shutil.get_terminal_size()`; Go's
    // `term.GetSize(fd)` and crossterm's `terminal::size()`, by a terminal module's name only,
    // as a bare `get_size()` is likelier a function not yet declared.
    .{ .qualifiers = &.{ "", "os", "shutil" }, .names = &.{ "get_terminal_size", "terminal_size" }, .handler = sizeCall },
    .{ .qualifiers = &.{ "term", "terminal", "tty" }, .names = &(size_names ++ [_][]const u8{"size"}), .handler = sizeCall },
    // Go's `term.MakeRaw(fd)`, Python's `tty.setraw(fd)`, crossterm's `enable_raw_mode()`,
    // Node's `process.stdin.setRawMode(true)`.
    .{ .qualifiers = &.{ "", "term", "terminal", "tty", "crossterm", "process.stdin", "sys.stdin" }, .names = raw_names, .handler = rawCall },
};

pub const method_rows = [_]habits.MethodRow{
    .{ .handler = fileMethod },
    .{ .handler = terminalMethod },
};

/// Why a password, the terminal's size and raw mode are each what they are, after an error's
/// start.
const secret_what = "a password is read from the terminal, not echoed, by `terminal->read_secret(longest, io)` on a `tty::Terminal`, which puts back the mode it found";
const size_what = "a terminal's size is `terminal.size(io)` on a `tty::Terminal`, a `tty::Size` of `columns` and `rows`";
const raw_what = "raw mode is held by a block, `hold try tty::Raw.open(mut terminal, io) { … }`, which puts the mode back at its `}` and on every other way out";

/// Opening the terminal, the start of each fix that has none.
const open_line = "`var terminal = try tty::Terminal.open(io)`";

/// `getpass(prompt)`, `term.ReadPassword(fd)`, `s`: `read_secret` on the terminal, after
/// the prompt where it has one.
fn secretCall(c: *Checker, s: Shape) habits.Error!bool {
    const a = try c.argsAlone(s.args);
    var prompt: ?[]const u8 = null;
    for (a.texts, a.types) |x, t| if (prompt == null and t == .string) {
        prompt = x;
    };
    const write = if (prompt) |p| try c.print(", `try terminal->write({s}, io)`", .{p}) else "";
    try c.report(s.missingAt(), "unknown-function", try c.print("{s}: {s}", .{ try s.missing(c), secret_what }), try c.print("open the terminal and read it: {s}{s}, `let secret = try terminal->read_secret(1024, io)`, a `?String`, null at Ctrl-D, then `try terminal->write(\"\\n\", io)`, as the Enter typed isn't shown", .{ open_line, write }));
    return true;
}

/// `os.get_terminal_size()`, `term.GetSize(fd)`, `s`: `size` of the terminal.
fn sizeCall(c: *Checker, s: Shape) habits.Error!bool {
    _ = try c.argsAlone(s.args);
    try c.report(s.missingAt(), "unknown-function", try c.print("{s}: {s}", .{ try s.missing(c), size_what }), try c.print("open the terminal and ask it: {s}, then `let size = try terminal.size(io)`", .{open_line}));
    return true;
}

/// `term.MakeRaw(fd)`, `tty.setraw(fd)`, `process.stdin.setRawMode(true)`, `s`: the `hold`
/// block of a `tty::Raw`.
fn rawCall(c: *Checker, s: Shape) habits.Error!bool {
    _ = try c.argsAlone(s.args);
    try c.report(s.missingAt(), "unknown-function", try c.print("{s}: {s}", .{ try s.missing(c), raw_what }), try c.print("open the terminal, {s}, then hold raw mode around the code that reads keys with `terminal->read(mut buf, io)`: `hold try tty::Raw.open(mut terminal, io) {{ … }}`", .{open_line}));
    return true;
}

/// Whether `s` is `tty::Terminal`.
fn isTerminal(c: *Checker, s: u32) bool {
    const info = c.table.typeAt(s).*;
    return info.src.in_std and std.mem.eql(u8, info.name, "tty::Terminal");
}

/// What `tty::Terminal`'s function `name` returns, for a fix that calls it.
fn terminalRet(c: *Checker, name: []const u8) @import("../../checked.zig").Type {
    const s = c.table.stdType("tty::Terminal") orelse return .void;
    const i = c.table.findAttached(s, name) orelse return .void;
    return c.table.sigAt(i).ret orelse .void;
}

/// The fix `text` in place of `m`, a call on a terminal of its function `name`, which fails:
/// with `try` where it is the value of a `let`, as on a line of its own.
fn terminalFix(c: *Checker, m: habits.Method, text: []const u8, name: []const u8) !Checker.Fix {
    const edit: Checker.Edit = .{ .start = m.e.start, .end = m.e.end, .text = text, .io = true };
    const ret = terminalRet(c, name);
    var tried = edit;
    tried.text = try c.print("try {s}", .{text});
    return try c.leadFix(m.e, tried, ret) orelse try c.callFix(edit, ret);
}

/// `t.ReadPassword()`, `t.GetSize()`, `t.MakeRaw()` on a terminal, and `f.setRawMode(true)`,
/// `f.GetSize()` on a file, `m`: `read_secret`, `size`, the `hold` block.
fn terminalMethod(c: *Checker, m: habits.Method) habits.Error!bool {
    if (m.on_type) return false;
    const terminal = isTerminal(c, m.s);
    if (!terminal and !isFile(c, m.s)) return false;
    const name = m.name.text;
    const secret = isOneOf(name, secret_names);
    const size = isOneOf(name, &size_names);
    if (!secret and !size and !isOneOf(name, raw_names)) return false;
    _ = try c.argsAlone(m.args);
    const x = c.source(stripParens(m.object));
    const start = try c.print("`{s}` has no function `{s}`", .{ try c.named(c.table.typeAt(m.s).*), name });
    const why = if (secret) secret_what else if (size) size_what else raw_what;
    if (terminal and (secret or size)) {
        const fix = if (secret) try terminalFix(c, m, try c.print("{s}->read_secret(1024, io)", .{x}), "read_secret") else try terminalFix(c, m, try c.print("{s}.size(io)", .{x}), "size");
        try c.reportFix(m.name.start, "unknown-function", try c.print("{s}: {s}", .{ start, why }), fix);
        return true;
    }
    const fix = if (terminal)
        try c.print("hold raw mode around the code that reads keys with `{s}->read(mut buf, io)`: `hold try tty::Raw.open(mut {s}, io) {{ … }}`", .{ x, x })
    else
        try c.print("a file is no terminal: open the terminal, {s}, then {s}", .{ open_line, if (secret) "`let secret = try terminal->read_secret(1024, io)`" else if (size) "`let size = try terminal.size(io)`" else "`hold try tty::Raw.open(mut terminal, io) { … }`" });
    try c.report(m.name.start, "unknown-function", try c.print("{s}: {s}", .{ start, why }), fix);
    return true;
}

/// Why a stream's terminal is asked of its file, after an error's start.
const what = "whether a stream is a terminal is asked of its file, `f.is_tty(io)`, on an `fs::FileReader` or an `fs::FileWriter`";

/// The standard stream a file descriptor written as `x` names: `0`, `1` and `2`, and a text
/// that names one, as `fileno(stdout)`, `os.Stdout.Fd()` or `STDERR_FILENO`, which isn't a
/// local's name; null for another.
fn streamOf(c: *Checker, x: *const ast.Expr) ?StandardStream {
    const v = stripParens(x);
    if (v.kind == .int) {
        const n = v.kind.int;
        const words = [_][]const u8{ "stdin", "stdout", "stderr" };
        if (n.negative or n.magnitude >= words.len) return null;
        return StandardStream.of(words[@intCast(n.magnitude)]);
    }
    if (v.kind == .name and c.findLocal(v.kind.name) != null) return null;
    const text = c.source(v);
    for ([_][]const u8{ "stdin", "stdout", "stderr" }) |w| if (std.ascii.findIgnoreCase(text, w) != null) return StandardStream.of(w);
    return null;
}

/// `isatty(fd)`, `term.IsTerminal(fd)`, `s`: `is_tty` of the stream's file, where `fd` is a
/// standard stream's; else in words.
fn fdCall(c: *Checker, s: Shape) habits.Error!bool {
    if (s.args.len == 1) if (streamOf(c, s.args[0])) |stream| {
        try c.reportEdit(s.missingAt(), "unknown-function", try c.print("{s}: {s}", .{ try s.missing(c), what }), .{ .start = s.e.start, .end = s.e.end, .text = try c.print("{s}(io).is_tty(io)", .{stream.made}), .import = "std::fs", .io = true });
        return true;
    };
    _ = try c.argsAlone(s.args);
    try c.report(s.missingAt(), "unknown-function", try c.print("{s}: {s}, and a program holds no file descriptor", .{ try s.missing(c), what }), "call it on the file, as `fs::FileWriter.stdout(io).is_tty(io)` for standard output");
    return true;
}

/// `sys.stdout.isatty()`, `s`: `is_tty` of the stream's file.
fn streamCall(c: *Checker, s: Shape) habits.Error!bool {
    const dot = std.mem.indexOfScalar(u8, s.qualifier, '.') orelse return false;
    const stream = StandardStream.of(s.qualifier[dot + 1 ..]) orelse return false;
    for (s.args) |x| try c.argAlone(x);
    try c.reportEdit(s.at, "unknown-function", try c.print("{s}: {s}", .{ try s.missing(c), what }), .{ .start = s.e.start, .end = s.e.end, .text = try c.print("{s}(io).is_tty(io)", .{stream.made}), .import = "std::fs", .io = true });
    return true;
}

/// Whether `s` is `fs::FileReader` or `fs::FileWriter`.
fn isFile(c: *Checker, s: u32) bool {
    const info = c.table.typeAt(s).*;
    return info.src.in_std and (std.mem.eql(u8, info.name, "fs::FileReader") or std.mem.eql(u8, info.name, "fs::FileWriter"));
}

/// `f.isatty()`, `f.is_terminal()`, `f.IsTerminal()` on a file, `m`: `f.is_tty(io)`.
fn fileMethod(c: *Checker, m: habits.Method) habits.Error!bool {
    if (m.on_type or !isFile(c, m.s) or !isOneOf(m.name.text, names) or std.mem.eql(u8, m.name.text, "is_tty")) return false;
    _ = try c.argsAlone(m.args);
    try c.reportEdit(m.name.start, "unknown-function", try c.print("`{s}` has no function `{s}`: {s}", .{ try c.named(c.table.typeAt(m.s).*), m.name.text, what }), .{ .start = m.e.start, .end = m.e.end, .text = try c.print("{s}.is_tty(io)", .{c.source(stripParens(m.object))}), .io = true });
    return true;
}

/// Node's `f.isTTY`, a field read on a file, `object`, of type `s`, and its `columns` and
/// `rows`, there or on a terminal. Returns whether it reported it.
pub fn ttyFieldHabit(c: *Checker, s: u32, object: *const ast.Expr, name: ast.Name) !bool {
    if (isOneOf(name.text, &.{ "columns", "rows" }) and (isFile(c, s) or isTerminal(c, s))) {
        const x = c.source(stripParens(object));
        const ask = if (isTerminal(c, s)) try c.print("ask it: `let size = try {s}.size(io)`", .{x}) else try c.print("open the terminal, {s}, then `let size = try terminal.size(io)`", .{open_line});
        try c.report(name.start, "unknown-field", try c.print("`{s}` has no field `{s}`: {s}", .{ try c.named(c.table.typeAt(s).*), name.text, size_what }), try c.print("{s}, then read `size.{s}`", .{ ask, name.text }));
        return true;
    }
    if (!isFile(c, s) or !isOneOf(name.text, names)) return false;
    const x = c.source(stripParens(object));
    try c.reportEdit(name.start, "unknown-field", try c.print("`{s}` has no field `{s}`: {s}", .{ try c.named(c.table.typeAt(s).*), name.text, what }), .{ .start = object.start, .end = name.start + @as(u32, @intCast(name.text.len)), .text = try c.print("{s}.is_tty(io)", .{x}), .io = true });
    return true;
}

/// Node's `process.stdout.columns`, `rows` and `isTTY`, `e`, a field of a standard stream
/// another language names, where `process` or `sys` is no value: `size` of the terminal,
/// and `is_tty` of the stream's file. Returns whether it reported it.
pub fn streamFieldHabit(c: *Checker, e: *const ast.Expr) !bool {
    const f = e.kind.field;
    if (f.arrow != null or f.colons) return false;
    const stream = stripParens(f.object);
    if (stream.kind != .field) return false;
    const root = habits.foreignRoot(c, stream.kind.field.object) orelse return false;
    if (!isOneOf(root, &.{ "process", "sys" })) return false;
    const made = StandardStream.of(stream.kind.field.name.text) orelse return false;
    if (isOneOf(f.name.text, names)) {
        try c.reportEdit(e.start, "unknown-name", try c.print("there is no `{s}`: {s}", .{ c.source(e), what }), .{ .start = e.start, .end = e.end, .text = try c.print("{s}(io).is_tty(io)", .{made.made}), .import = "std::fs", .io = true });
        return true;
    }
    if (!isOneOf(f.name.text, &.{ "columns", "rows" })) return false;
    try c.report(e.start, "unknown-name", try c.print("there is no `{s}`: {s}", .{ c.source(e), size_what }), try c.print("open the terminal, {s}, then `let size = try terminal.size(io)`, then read `size.{s}`", .{ open_line, f.name.text }));
    return true;
}
