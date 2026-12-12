//! Path habits: other languages' path functions, a join and an extension compared with its
//! dot. A path is a `String`, and `std::path` reads it; one is built by interpolation.
//! The block at the end holds the disk's answers, `fs::cwd` and `fs::realpath`, by other
//! languages' names, and `chdir`, which has none; then the functions on names, `fs::stat`,
//! `readdir`, `mkdir`, `remove`, `remove_tree`, `rename`, `symlink`, `readlink`,
//! `same_file`, `chmod`, `mkdtemp` and `set_mtime`, by theirs, and a decimal mode past `0o777`.

const std = @import("std");
const ast = @import("../../ast.zig");
const C = @import("../../checked.zig");
const Type = C.Type;
const Checker = @import("../../checker.zig").Checker;
const habits = @import("../habits.zig");
const Shape = habits.Shape;
const joinPart = @import("../operators.zig").joinPart;
const isOneOf = @import("../helpers.zig").isOneOf;
const stripParens = @import("../helpers.zig").stripParens;
const Sink = @import("../moves.zig").Sink;
const intBase = @import("../../lexer.zig").intBase;

pub const call_rows = [_]habits.Row{
    // `path::join(a, b)`, Node's `path.join(a, b)`, Go's `path.Ext(p)`, and a function of
    // ours Node's `path.relative(from, to)` gives the other way round.
    .{ .module = "std::path", .handler = pathCall },
    // Rust's `Path::new(p)` and `PathBuf::from(p)`: a path is a `String`.
    .{ .qualifiers = &.{ "Path", "PathBuf" }, .names = &.{ "new", "from" }, .handler = pathType },
    // Go's `filepath.Join(a, b)`, Python's `os.path.join(a, b)`, Rust's `Path::join(a, b)`.
    .{ .qualifiers = &.{ "filepath", "os.path", "Path", "PathBuf" }, .handler = pathCall },
};

pub const value_rows = [_]habits.ValueRow{.{ .handler = pathOf }};

pub const args_rows = [_]habits.ArgsRow{
    // `fs::chmod(p, 644, io)` and `fs::mkdir_mode(p, 755, io)`, a disk's (below).
    .{ .functions = &.{ "fs::chmod", "fs::mkdir_mode", "fs::FileWriter.open_mode", "fs::RandomAccessFile.open_mode", "fs::Draft.open_mode", "fs::Lock.open_mode" }, .handler = decimalMode },
};

/// What `std::path` calls a job, and how its fix is written.
const Ours = enum {
    join,
    basename,
    dirname,
    extension,
    stem,
    with_extension,
    set_extension,
    clean,
    relative,
    is_absolute,

    /// What the function does, for a message.
    fn what(o: Ours) []const u8 {
        return switch (o) {
            .join => "a path is built by interpolation, which reads as the path it makes; one that may be absolute is resolved against the other with `path::resolve`",
            .basename => "a path's last name is `path::basename`, a trailing `/` ignored",
            .dirname => "the directory a path's last name is in is `path::dirname`, `.` where it has none",
            .extension => "a path's extension is `path::extension`, a `?String` without the dot",
            .stem => "a path's last name without its extension is `path::basename` of `path::trim_extension`",
            .with_extension, .set_extension => "a path with another extension is written by interpolation after `path::trim_extension`",
            .clean => "a path's clean form is `path::clean`",
            .relative => "a path as seen from a directory is `path::relative`, the path first, null where the text can't tell",
            .is_absolute => "whether a path starts at the root is `path::is_absolute`",
        };
    }
};

/// Another language's name, and ours. Go's `Rel(base, target)` takes the directory first,
/// which `pathCall` swaps.
const names = [_]struct { []const u8, Ours }{
    .{ "join", .join },                     .{ "Join", .join },
    .{ "Base", .basename },                 .{ "file_name", .basename },
    .{ "name", .basename },                 .{ "basename", .basename },
    .{ "Dir", .dirname },                   .{ "parent", .dirname },
    .{ "dirname", .dirname },               .{ "Ext", .extension },
    .{ "extname", .extension },             .{ "splitext", .extension },
    .{ "ext", .extension },                 .{ "extension", .extension },
    .{ "file_stem", .stem },                .{ "stem", .stem },
    .{ "with_extension", .with_extension }, .{ "set_extension", .set_extension },
    .{ "Clean", .clean },                   .{ "normalize", .clean },
    .{ "normpath", .clean },                .{ "clean", .clean },
    .{ "Rel", .relative },                  .{ "relpath", .relative },
    .{ "relative_to", .relative },          .{ "strip_prefix", .relative },
    .{ "relative", .relative },             .{ "IsAbs", .is_absolute },
    .{ "isabs", .is_absolute },             .{ "isAbsolute", .is_absolute },
    .{ "is_absolute", .is_absolute },
};

fn ours(name: []const u8) ?Ours {
    for (names) |n| if (std.mem.eql(u8, n[0], name)) return n[1];
    return null;
}

/// `path::join(a, b)`, `filepath.Base(p)`, `os.path.isabs(p)` and their kin: a call of
/// another language's path module. A function `std::path` has is the module's, but for
/// Node's `path.relative(from, to)` and `path.resolve(from, to)`, which take the directory
/// first.
fn pathCall(c: *Checker, s: Shape) habits.Error!bool {
    const has = if (s.module) |m| c.moduleFn(m, s.name) != null else false;
    if (has and s.form == .dot and s.args.len == 2 and isOneOf(s.name, &.{ "relative", "resolve" })) {
        const a = try c.argsAlone(s.args);
        try c.reportEdit(s.at, "module-dot", try c.print("`{s}` is a module, `std::path`, and no value: a module's function is called with `::`; and `path::{s}` takes the path first, then the directory, where Node's `path.{s}(from, to)` takes the directory first", .{ s.qualifier, s.name, s.name }), .{ .start = s.e.start, .end = s.e.end, .text = try c.print("path::{s}({s}, {s})", .{ s.name, a.texts[1], a.texts[0] }), .import = "std::path" });
        return true;
    }
    if (has) return false;
    const o = ours(s.name) orelse return false;
    // Go's `filepath.Rel(base, target)`: the directory first.
    return fix(c, s.e, try s.missing(c), s.missingAt(), o, s.args, std.mem.eql(u8, s.name, "Rel"));
}

/// The fix that walks up a path where `e`, a view moved into a local (`sink.local`), is
/// `path::dirname(x)`: a view can't be a `var`, so a walk up is the iterator
/// `path::ancestors`. A `var` declared with it walks up from `x`'s directory; in a loop,
/// `d = path::dirname(d)` of a `var` walks up from where `d` started, its value as declared,
/// or the original of a copy. Null for any other view.
pub fn walkUp(c: *Checker, e: *const ast.Expr, sink: Sink) habits.Error!?[]const u8 {
    const x = stripParens(e);
    if (x.kind != .path_call) return null;
    const call = x.kind.path_call;
    if (call.value or call.args.len != 1 or !std.mem.eql(u8, call.name.text, "dirname")) return null;
    const m = c.file.lookup(call.module.text) orelse return null;
    if (!std.mem.eql(u8, c.file.modules.path(m), "std::path")) return null;
    const name = sink.local orelse return null;
    const arg = stripParens(call.args[0]);
    if (sink.to == .@"var") return try c.print("to walk up from `{s}`, loop instead: `for {s} in path::ancestors({s}) {{`, each `{s}` a view into `{s}`", .{ c.source(arg), name, c.source(x), name, c.source(arg) });
    if (c.loop.depth == 0 or arg.kind != .name or !std.mem.eql(u8, arg.kind.name, name)) return null;
    const i = c.findLocal(arg.kind.name) orelse return null;
    if (!c.locals.items[i].mutable or c.locals.items[i].param) return null;
    var start = name;
    if (c.locals.items[i].bound) |b| if (b.decl.value) |v| {
        const value = stripParens(v);
        const copied = value.kind == .method_call and value.kind.method_call.args.len == 0 and std.mem.eql(u8, value.kind.method_call.name.text, "clone");
        start = c.source(if (copied) value.kind.method_call.object else value);
    };
    return try c.print("walk up with a loop, which gives `{s}`, then each `path::dirname` of the last, up to `/` or `.`: `for {s} in path::ancestors({s}) {{`, each `{s}` a view into it", .{ start, name, start, name });
}

/// Rust's `Path::new(p)`, `s`: there is no path type, so the fix is `p`.
fn pathType(c: *Checker, s: Shape) habits.Error!bool {
    if (s.args.len != 1) return false;
    const a = try c.argsAlone(s.args);
    try c.reportEdit(s.at, "unknown-function", try c.print("there is no `{s}`: a path is a `String`, and `std::path`'s functions read it; there is no path type", .{try s.what(c)}), s.edit(a.texts[0]));
    return true;
}

/// The names `pathOf` catches on a `String`: Rust's `Path`'s, and ours.
const value_names = [_][]const u8{ "join", "file_name", "parent", "extension", "file_stem", "with_extension", "set_extension", "is_absolute", "relative_to", "basename", "dirname", "clean" };

/// Rust's `p.file_name()`, `p.join(b)`, `p.with_extension("html")` and their kin, and ours,
/// `p.basename()`, on a `String`, `e`: a path is a `String`, and `std::path`'s functions take
/// it. Rust's `strip_prefix` on a `String` is a string's (see `strings.zig`); a `join` given
/// what isn't a string is Python's `sep.join(xs)`.
fn pathOf(c: *Checker, e: *const ast.Expr, t: Type) habits.Error!bool {
    if (t != .string) return false;
    const call = e.kind.method_call;
    const name = call.name.text;
    if (std.mem.eql(u8, name, "ancestors")) return rustAncestors(c, e);
    if (!isOneOf(name, &value_names)) return false;
    const o = ours(name).?;
    if (o == .join and (call.args.len != 1 or !isString(c, call.args[0]))) return false;
    const args = try std.mem.concat(c.arena, *ast.Expr, &.{ &.{call.object}, call.args });
    return fix(c, e, try c.print("a `String` has no `{s}()`", .{name}), call.name.start, o, args, false);
}

/// Rust's `p.ancestors()` on a `String`, `e`: `path::ancestors(p)`, an iterator, whose fix
/// is an edit after `in`, and the loop anywhere else.
fn rustAncestors(c: *Checker, e: *const ast.Expr) habits.Error!bool {
    const call = e.kind.method_call;
    for (call.args) |a| try c.argAlone(a);
    const p = try c.text(call.object);
    const message = "a `String` has no `ancestors()`: a path is a `String`, and the directories from it up are given by the iterator `path::ancestors(p)`, written after `in`";
    const header = if (c.loop.form) |f| f.call == e else false;
    if (header and call.args.len == 0) {
        try c.reportEdit(call.name.start, "unknown-function", message, .{ .start = e.start, .end = e.end, .text = try c.print("path::ancestors({s})", .{p}), .import = "std::path" });
    } else {
        try c.report(call.name.start, "unknown-function", message, try c.print("loop over them where they are used: `for d in path::ancestors({s}) {{`", .{p}));
    }
    return true;
}

/// Whether `arg` is a string as written: a literal, or a local or parameter of type `String`.
fn isString(c: *Checker, arg: *const ast.Expr) bool {
    const a = stripParens(arg);
    return switch (a.kind) {
        .string, .interp => true,
        .name => |n| if (c.findLocal(n)) |i| c.locals.items[i].type == .string else false,
        else => false,
    };
}

/// Reports the call `e` of another language's path function, whose error starts with
/// `missing` at `at`, with the fix that writes `o`; `args` with the path first, or, with
/// `swap`, its two the other way round.
fn fix(c: *Checker, e: *const ast.Expr, missing: []const u8, at: u32, o: Ours, args: []const *ast.Expr, swap: bool) habits.Error!bool {
    const a = try c.argsAlone(args);
    const message = try c.print("{s}: {s}", .{ missing, o.what() });
    const p = if (a.texts.len > 0) a.texts[0] else "p";
    var edit: Checker.Edit = .{ .start = e.start, .end = e.end, .text = "", .import = "std::path" };
    switch (o) {
        .join => {
            if (args.len < 2) {
                try c.report(at, "unknown-function", message, "write `\"${a}/${b}\"`, or `path::resolve(b, a)` where `b` may be absolute");
                return true;
            }
            var parts: std.ArrayList(u8) = .empty;
            for (args, 0..) |x, k| {
                if (k > 0) try parts.append(c.arena, '/');
                try parts.appendSlice(c.arena, try joinPart(c, x));
            }
            edit.text = try c.print("\"{s}\"", .{parts.items});
            edit.import = null;
            // A literal second part is seen to be relative, or not.
            if (args.len == 2 and stripParens(args[1]).kind != .string) edit.note = try c.print(", or `path::resolve({s}, {s})` where `{s}` may be absolute", .{ a.texts[1], a.texts[0], a.texts[1] });
        },
        .stem => edit.text = try c.print("path::basename(path::trim_extension({s}))", .{p}),
        .with_extension, .set_extension => {
            const ext = if (args.len == 2) switch (stripParens(args[1]).kind) {
                .string => |bytes| if (std.mem.startsWith(u8, bytes, ".")) bytes else try c.print(".{s}", .{bytes}),
                else => try c.print(".${{{s}}}", .{a.texts[1]}),
            } else ".…";
            const made = try c.print("\"${{path::trim_extension({s})}}{s}\"", .{ p, ext });
            // Rust's `p.set_extension("html")` changes `p`.
            edit.text = if (o == .set_extension) try c.print("{s} = {s}", .{ p, made }) else made;
        },
        .relative => {
            if (args.len != 2) {
                try c.report(at, "unknown-function", message, "write `path::relative(p, dir)`, which gives `p` as seen from `dir`");
                return true;
            }
            edit.text = try c.print("path::relative({s}, {s})", .{ a.texts[@intFromBool(swap)], a.texts[@intFromBool(!swap)] });
        },
        else => {
            if (args.len != 1) {
                try c.report(at, "unknown-function", message, try c.print("write `path::{s}(p)`", .{@tagName(o)}));
                return true;
            }
            edit.text = try c.print("path::{s}({s})", .{ @tagName(o), p });
        },
    }
    try c.reportEdit(at, "unknown-function", message, edit);
    return true;
}

/// Reports `path::extension(p) == ".md"`, `e`, or `!=`, `l` and `r` checked as `lhs` and
/// `rhs`: an extension has no dot, so `==` never holds. A literal with a dot between two
/// names, `".tar.gz"`, is a test of how `p` ends. Returns whether it did.
pub fn dottedExtension(c: *Checker, e: *const ast.Expr, op: ast.BinOp, l: *const ast.Expr, r: *const ast.Expr, lhs: *C.Expr, rhs: *C.Expr) habits.Error!bool {
    for ([_]*C.Expr{ lhs, rhs }, [_]*const ast.Expr{ l, r }, [_]*const ast.Expr{ r, l }) |v, call, other| {
        if (v.kind != .call or v.kind.call.through != null) continue;
        const sig = c.table.sigAt(v.kind.call.func).*;
        if (!sig.src.in_std or !std.mem.eql(u8, sig.name, "path::extension")) continue;
        const lit = stripParens(other);
        if (lit.kind != .string) continue;
        const bytes = lit.kind.string;
        const dotted = bytes.len >= 2 and bytes[0] == '.';
        const holds = if (op == .ne) "always holds" else "never holds";
        const written = c.source(lit);
        const name = if (dotted) bytes[1..] else bytes;
        const x = stripParens(call);
        if (name.len > 2 and std.mem.indexOfScalar(u8, name[1 .. name.len - 1], '.') != null and x.kind == .path_call and x.kind.path_call.args.len == 1) {
            const suffix = if (dotted) written else try c.print("\".{s}", .{written[1..]});
            try c.reportEdit(lit.start, "dotted-extension", try c.print("`{s}` {s}: `path::extension` gives what follows the last dot, as `gz` of `a.tar.gz`; how a path ends is `ends_with`", .{ c.source(e), holds }), .of(e, try c.print("{s}{s}.ends_with({s})", .{ if (op == .ne) "!" else "", try c.receiverText(x.kind.path_call.args[0]), suffix })));
            return true;
        }
        if (!dotted) continue;
        try c.reportEdit(lit.start, "dotted-extension", try c.print("`{s}` {s}: `path::extension` gives the extension without its dot, as `md` of `notes.md`", .{ c.source(e), holds }), .of(lit, try c.print("\"{s}", .{written[2..]})));
        return true;
    }
    return false;
}

// The disk's answers about a path: the working
// directory, a path made absolute and a path through its links, each another language's
// name; and `chdir`, which isn't.

/// The rows of `call` for the disk's answers, which `habits.zig` puts after `call_rows`.
pub const disk_call_rows = [_]habits.Row{
    // Rust's walkdir constructor: `WalkDir::new(root)`.
    .{ .qualifiers = &.{"WalkDir"}, .names = &.{"new"}, .handler = walkCall },
    // Recognize `walk` through an imported alias too.
    .{ .module = "std::fs", .names = &.{ "Walk", "walk" }, .handler = walkCall },
    // Go's `os.Getwd()`, Python's `os.getcwd()`, Rust's `env::current_dir()`, Node's
    // `process.cwd()`, C's `getcwd(buf, size)`.
    .{ .qualifiers = &.{ "", "*" }, .names = &.{ "Getwd", "getcwd", "current_dir", "working_directory", "cwd" }, .handler = cwdCall },
    // Go's `os.Chdir(dir)`, Python's `os.chdir(dir)`, Rust's `env::set_current_dir(dir)`.
    .{ .qualifiers = &.{ "", "*" }, .names = &.{ "Chdir", "chdir", "set_current_dir" }, .handler = chdirCall },
    // Go's `filepath.EvalSymlinks(p)`, Rust's `fs::canonicalize(p)`, Python's
    // `os.path.realpath(p)`, C's `realpath(p, buf)`.
    .{ .qualifiers = &.{ "", "*", "os.path" }, .names = &.{ "EvalSymlinks", "real_path", "realPath", "canonicalize", "realpath" }, .handler = realpathCall },
    // Go's `filepath.Abs(p)`, Python's `os.path.abspath(p)`, Rust's `path::absolute(p)`:
    // not `Abs` of any qualifier, as Go's `math.Abs(x)`.
    .{ .qualifiers = &.{ "filepath", "path", "os.path", "fs", "Path", "PathBuf" }, .names = &.{ "Abs", "abspath", "absolute" }, .handler = absCall },
    // Names only a disk has, on any module: Go's `os.MkdirAll(p, 0o755)`, Rust's
    // `fs::create_dir_all(p)`, Python's `shutil.rmtree(p)` and `os.listdir(p)`, C's
    // `unlink(p)`, Node's `fs.existsSync(p)`.
    .{ .qualifiers = &.{ "", "*", "os.path" }, .names = &NameJob.distinct, .handler = namesCall },
    // Names other modules have too, on a module of files or paths, or bare, as C's
    // `remove(p)` and `rename(a, b)`: Go's `os.Stat(p)`, Python's `os.path.exists(p)` and
    // `glob.glob(pattern)`, Rust's `fs::metadata(p)`.
    .{ .qualifiers = &NameJob.qualifiers, .names = &NameJob.shared, .handler = namesCall },
};

/// The rows of `value` for the disk's answers.
pub const disk_value_rows = [_]habits.ValueRow{.{ .handler = diskOf }};

/// The text of the capability `io` among `a`'s arguments, if one is.
fn ioOf(c: *Checker, texts: []const []const u8, types: []const Type) ?[]const u8 {
    for (texts, types) |x, t| if (c.table.list.capability(t) == .io) return x;
    return null;
}

/// The first of `a`'s arguments that isn't a capability: the path.
fn pathOfArgs(c: *Checker, texts: []const []const u8, types: []const Type) ?[]const u8 {
    for (texts, types) |x, t| if (c.table.list.capability(t) == null) return x;
    return null;
}

/// `s` as a program sees it: `os` of Go's `os.Getwd()` and Python's `os.getcwd()` names
/// `std::os`, which only `std` imports, so the call names no module.
fn seen(c: *Checker, shape: Shape) Shape {
    var s = shape;
    if (s.module) |m| if (std.mem.eql(u8, c.file.modules.path(m), "std::os")) {
        s.module = null;
    };
    return s;
}

/// `os.Getwd()` and its kin: `fs::cwd(io)`.
fn cwdCall(c: *Checker, shape: Shape) habits.Error!bool {
    const s = seen(c, shape);
    const a = try c.argsAlone(s.args);
    const x = ioOf(c, a.texts, a.types);
    const fs = try c.file.fixModule(c.arena, c.file.modules.find("std::fs").?);
    try c.reportFix(s.missingAt(), "unknown-function", try c.print("{s}: the working directory is `fs::cwd(io)`, as the user reached it, through a link too", .{try s.missing(c)}), try c.callFix(.{ .start = s.e.start, .end = s.e.end, .text = try c.print("{s}::cwd({s})", .{ fs.name, x orelse "io" }), .import = fs.path, .io = x == null }, c.stdRet("std::fs", "cwd")));
    return true;
}

/// `os.Chdir(dir)` and its kin: there is none.
fn chdirCall(c: *Checker, shape: Shape) habits.Error!bool {
    const s = seen(c, shape);
    const a = try c.argsAlone(s.args);
    const dir = pathOfArgs(c, a.texts, a.types) orelse "dir";
    try c.report(s.missingAt(), "unknown-function", try c.print("{s}: the working directory is the world's, set by whoever started the program, and nothing changes it: a change would change, at a distance, what every relative path in every task means", .{try s.missing(c)}), try c.print("resolve each path against that directory instead, `path::resolve(name, {s})`, and open what it gives", .{dir}));
    return true;
}

/// `filepath.EvalSymlinks(p)` and its kin: `fs::realpath(p, io)`.
fn realpathCall(c: *Checker, shape: Shape) habits.Error!bool {
    const s = seen(c, shape);
    const a = try c.argsAlone(s.args);
    return realpathFix(c, s.e, try s.missing(c), s.missingAt(), pathOfArgs(c, a.texts, a.types), ioOf(c, a.texts, a.types));
}

/// Reports `e`, a call of another language's `realpath`, whose error starts with `missing`
/// at `at`, given the path `p` and the capability `x`, where they are known.
fn realpathFix(c: *Checker, e: *const ast.Expr, missing: []const u8, at: u32, p: ?[]const u8, x: ?[]const u8) habits.Error!bool {
    const message = try c.print("{s}: a path absolute, clean and with every link resolved is `fs::realpath(p, io)`, a `?String`, null where a part of it is missing", .{missing});
    const path = p orelse {
        try c.report(at, "unknown-function", message, "write `fs::realpath(p, io)`");
        return true;
    };
    try c.reportFix(at, "unknown-function", message, try c.callFix(.{ .start = e.start, .end = e.end, .text = try c.print("fs::realpath({s}, {s})", .{ path, x orelse "io" }), .import = "std::fs", .io = x == null }, c.stdRet("std::fs", "realpath")));
    return true;
}

/// `filepath.Abs(p)` and its kin: `path::resolve(p, try fs::cwd(io))`.
fn absCall(c: *Checker, shape: Shape) habits.Error!bool {
    const s = seen(c, shape);
    const a = try c.argsAlone(s.args);
    return absFix(c, s.e, s.missingAt(), try s.missing(c), pathOfArgs(c, a.texts, a.types), ioOf(c, a.texts, a.types));
}

/// Reports a call of another language's `Abs`, whose error starts with `missing` at `at`.
fn absFix(c: *Checker, e: *const ast.Expr, at: u32, missing: []const u8, p: ?[]const u8, x: ?[]const u8) habits.Error!bool {
    const fs = try c.file.fixModule(c.arena, c.file.modules.find("std::fs").?);
    const path = try c.file.fixModule(c.arena, c.file.modules.find("std::path").?);
    const cwd = try c.print("{s}::cwd({s})", .{ fs.name, x orelse "io" });
    const message = try c.print("{s}: a path is made absolute by resolving it against the working directory, `path::resolve(p, cwd)`, where `cwd` is `fs::cwd(io)`", .{missing});
    if (c.mayTryIo()) {
        const target = replaceTriedCall(c, e);
        try c.reportFix(at, "unknown-function", message, try c.fixIf(p != null, .{
            .start = target.start,
            .end = target.end,
            .text = try c.print("{s}::resolve({s}, try {s})", .{ path.name, p orelse "p", cwd }),
            .import = path.path,
            .import_also = fs.path,
            .io = x == null,
            .fails = true,
        }));
    } else {
        try c.report(at, "unknown-function", message, try c.print("bind and test the error of `{s}`, then write `{s}::resolve({s}, cwd)` with the working directory it gives{s}{s}", .{ cwd, path.name, p orelse "p", try path.hint(c.arena), try fs.hint(c.arena) }));
    }
    return true;
}

/// Rust's `p.canonicalize()`, Python's `p.absolute()` and Rust's and Python's functions on
/// names, as `p.exists()` and `p.mkdir()`, on a `String`, `e`: a path is a `String`, and the
/// disk's answers are `std::fs`'s, which take `io`.
fn diskOf(c: *Checker, e: *const ast.Expr, t: Type) habits.Error!bool {
    if (t != .string) return false;
    const call = e.kind.method_call;
    const name = call.name.text;
    const job = NameJob.on_string(name);
    if (job == null and !isOneOf(name, &.{ "canonicalize", "absolute", "realpath" })) return false;
    const a = try c.argsAlone(call.args);
    const x = ioOf(c, a.texts, a.types);
    const missing = try c.print("a `String` has no `{s}()`", .{name});
    const p = c.source(call.object);
    if (job) |j| {
        var paths: [2][]const u8 = .{ p, "" };
        var types: [2]Type = .{ .string, .err };
        const given = pathsOfArgs(c, a.texts, a.types, paths[1..], types[1..]);
        // Python's `p.symlink_to(target)`: the target first.
        if (std.mem.eql(u8, name, "symlink_to") and given == 1) {
            std.mem.swap([]const u8, &paths[0], &paths[1]);
            std.mem.swap(Type, &types[0], &types[1]);
        }
        return nameFix(c, e, missing, call.name.start, j, paths[0 .. 1 + given], types[0 .. 1 + given], x, std.mem.eql(u8, name, "read_dir"));
    }
    if (std.mem.eql(u8, name, "absolute")) return absFix(c, e, call.name.start, missing, p, x);
    return realpathFix(c, e, missing, call.name.start, p, x);
}

/// A job on names, by what `std::fs` does it with.
const NameJob = enum {
    exists,
    is_file,
    is_dir,
    not_exist,
    stat,
    readdir,
    mkdir,
    remove,
    remove_tree,
    rename,
    walk,
    glob,
    symlink,
    readlink,
    lstat,
    same_file,
    chmod,
    mkdtemp,
    set_mtime,

    /// Another language's names, and ours, for a job: those no module but a disk's has, then
    /// those another module may have, caught only on a module of files or paths.
    const Named = struct { []const u8, NameJob };
    const distinct_jobs = [_]Named{
        .{ "existsSync", .exists },          .{ "try_exists", .exists },
        .{ "is_file", .is_file },            .{ "isfile", .is_file },
        .{ "isFile", .is_file },             .{ "is_dir", .is_dir },
        .{ "isdir", .is_dir },               .{ "isDir", .is_dir },
        .{ "isDirectory", .is_dir },         .{ "IsNotExist", .not_exist },
        .{ "IsExist", .not_exist },          .{ "statSync", .stat },
        .{ "ReadDir", .readdir },            .{ "read_dir", .readdir },
        .{ "listdir", .readdir },            .{ "scandir", .readdir },
        .{ "readdirSync", .readdir },        .{ "opendir", .readdir },
        .{ "readdir", .readdir },            .{ "MkdirAll", .mkdir },
        .{ "Mkdir", .mkdir },                .{ "create_dir_all", .mkdir },
        .{ "create_dir", .mkdir },           .{ "makedirs", .mkdir },
        .{ "makePath", .mkdir },             .{ "mkdirSync", .mkdir },
        .{ "mkdir", .mkdir },                .{ "RemoveAll", .remove_tree },
        .{ "remove_dir_all", .remove_tree }, .{ "rmtree", .remove_tree },
        .{ "deleteTree", .remove_tree },     .{ "unlink", .remove },
        .{ "unlinkSync", .remove },          .{ "remove_file", .remove },
        .{ "rmdir", .remove },               .{ "rmdirSync", .remove },
        .{ "remove_dir", .remove },          .{ "deleteFile", .remove },
        .{ "deleteDir", .remove },           .{ "renameSync", .rename },
        .{ "WalkDir", .walk },               .{ "Symlink", .symlink },
        .{ "symlink", .symlink },            .{ "symlinkSync", .symlink },
        .{ "Readlink", .readlink },          .{ "readlink", .readlink },
        .{ "readlinkSync", .readlink },      .{ "read_link", .readlink },
        .{ "Lstat", .lstat },                .{ "lstat", .lstat },
        .{ "lstatSync", .lstat },            .{ "symlink_metadata", .lstat },
        .{ "SameFile", .same_file },         .{ "samefile", .same_file },
        .{ "same_file", .same_file },        .{ "Chmod", .chmod },
        .{ "chmod", .chmod },                .{ "chmodSync", .chmod },
        .{ "set_permissions", .chmod },      .{ "MkdirTemp", .mkdtemp },
        .{ "TempDir", .mkdtemp },            .{ "tempdir", .mkdtemp },
        .{ "tmpdir", .mkdtemp },             .{ "tmpDir", .mkdtemp },
        .{ "temp_dir", .mkdtemp },           .{ "mkdtemp", .mkdtemp },
        .{ "mkdtempSync", .mkdtemp },        .{ "TemporaryDirectory", .mkdtemp },
        .{ "gettempdir", .mkdtemp },         .{ "Chtimes", .set_mtime },
        .{ "utime", .set_mtime },            .{ "utimes", .set_mtime },
        .{ "utimesSync", .set_mtime },       .{ "utimensat", .set_mtime },
        .{ "futimens", .set_mtime },         .{ "futimes", .set_mtime },
        .{ "set_file_mtime", .set_mtime },   .{ "set_file_times", .set_mtime },
        .{ "set_modified", .set_mtime },     .{ "setTimestamps", .set_mtime },
        .{ "updateTimes", .set_mtime },
    };
    const shared_jobs = [_]Named{
        .{ "exists", .exists }, .{ "Exists", .exists },
        .{ "Stat", .stat },     .{ "stat", .stat },
        .{ "metadata", .stat }, .{ "Remove", .remove },
        .{ "remove", .remove }, .{ "rm", .remove },
        .{ "Rename", .rename }, .{ "rename", .rename },
        .{ "Glob", .glob },     .{ "glob", .glob },
        .{ "Walk", .walk },     .{ "walk", .walk },
    };

    /// The modules of files and paths whose `shared_jobs` names are caught: Go's `os`,
    /// `filepath`, Python's `os.path`, `shutil`, `glob`, `pathlib`, Rust's `fs`, `Path`, Java's
    /// `Files`, Zig's `std.fs`.
    const qualifiers = [_][]const u8{ "", "os", "fs", "os.path", "path", "filepath", "shutil", "glob", "pathlib", "Path", "PathBuf", "Files", "File", "std.fs", "Dir" };

    const distinct = firsts(&distinct_jobs);
    const shared = firsts(&shared_jobs);

    fn firsts(comptime jobs: []const Named) [jobs.len][]const u8 {
        var out: [jobs.len][]const u8 = undefined;
        for (jobs, &out) |j, *o| o.* = j[0];
        return out;
    }

    fn of(name: []const u8) ?NameJob {
        for (distinct_jobs ++ shared_jobs) |j| if (std.mem.eql(u8, j[0], name)) return j[1];
        return null;
    }

    /// Rust's and Python's names on a path value, as `p.exists()`, `p.mkdir()`; Python's
    /// `p.symlink_to(target)` makes `p` the link.
    fn on_string(name: []const u8) ?NameJob {
        if (!isOneOf(name, &.{ "exists", "try_exists", "is_file", "is_dir", "metadata", "stat", "read_dir", "iterdir", "mkdir", "create_dir_all", "unlink", "rmdir", "remove_file", "rename", "read_link", "readlink", "symlink_metadata", "lstat", "chmod", "samefile", "symlink_to" })) return null;
        if (std.mem.eql(u8, name, "iterdir")) return .readdir;
        if (std.mem.eql(u8, name, "symlink_to")) return .symlink;
        return of(name);
    }

    /// What the job is in `std::fs`, for a message.
    fn what(j: NameJob) []const u8 {
        return switch (j) {
            .exists => "whether something is at a path is `fs::stat(p, io)`, null where nothing is there; a permission refused stays an error, where `exists` reads it as nothing there",
            .is_file, .is_dir => "what is at a path is `fs::stat(p, io)`, through links, with its `kind`; null where nothing is there",
            .not_exist => "a question about a path gives null where nothing is there, and an action promises the state it leaves, so no error says nothing is there: `fs::stat(p, io)` asks",
            .stat => "what is at a path is `fs::stat(p, io)`, through links: its kind, size and mode; null where nothing is there",
            .readdir => "what a directory holds is `fs::readdir(dir, io)`, sorted, each entry with its kind; null where nothing is there",
            .mkdir => "a directory is made with `fs::mkdir(p, io)`, with each missing one above it; one already there is success",
            .remove => "a file, a link or an empty directory is removed with `fs::remove(p, io)`; nothing there is success",
            .remove_tree => "a directory and everything under it is removed with `fs::remove_tree(p, io)`, never through a link; nothing there is success",
            .rename => "a name is changed with `fs::rename(from, to, io)`, POSIX's `rename`",
            .walk => "a directory walk is stepped with `next` because it can fail partway",
            .glob => "there is no glob; list one directory with `fs::readdir`, or walk a tree with `fs::Walk`",
            .symlink => "a link is made with `fs::symlink(target, p, io)`, the target first, stored as given; the same link already there is success",
            .readlink => "where a link leads is `fs::readlink(p, io)`, one step, null where `p` is no link or nothing is there",
            .lstat => "what is at a path itself, a link not followed, is `fs::lstat(p, io)`: a link's kind is `fs::Kind.Symlink`; null where nothing is there",
            .same_file => "whether two paths name one file is `fs::same_file(a, b, io)`, through links: the same device and inode, false where either names nothing",
            .chmod => "the permission bits are set with `fs::chmod(p, mode, io)`, through links, the mode written in octal, as `0o644`",
            .mkdtemp => "a new temporary directory is made with `fs::mkdtemp(io)`, `0o700`, under `$TMPDIR` or `/tmp`, which gives its path; the program removes it, `fs::remove_tree(dir, io)`",
            .set_mtime => "a modification time is set with `fs::set_mtime(p, mtime, io)`, through links, a `std::Timestamp`, which `fs::stat` gives back as `mtime`; the access time stays as it was",
        };
    }
};

/// The texts of `a`'s arguments that aren't a capability, the paths (or a mode), into `out`,
/// and their types into `out_types`, as many as they hold: how many.
fn pathsOfArgs(c: *Checker, texts: []const []const u8, types: []const Type, out: [][]const u8, out_types: []Type) usize {
    var n: usize = 0;
    for (texts, types) |x, t| {
        if (n == out.len) break;
        if (c.table.list.capability(t) != null) continue;
        out[n] = x;
        out_types[n] = t;
        n += 1;
    }
    return n;
}

/// `os.MkdirAll(p, 0o755)`, `shutil.rmtree(p)`, `os.path.exists(p)` and their kin: a
/// function of `std::fs` on names.
fn namesCall(c: *Checker, shape: Shape) habits.Error!bool {
    const s = seen(c, shape);
    const job = NameJob.of(s.name).?;
    if (job == .walk) return walkCall(c, s);
    const a = try c.argsAlone(s.args);
    var paths: [2][]const u8 = undefined;
    var types: [2]Type = undefined;
    const given = pathsOfArgs(c, a.texts, a.types, &paths, &types);
    const io = ioOf(c, a.texts, a.types);
    const missing = try s.missing(c);
    return nameFix(c, s.e, missing, s.missingAt(), job, paths[0..given], types[0..given], io, std.mem.eql(u8, s.name, "read_dir"));
}

/// `WalkDir::new(root)`, `os.walk(root)` and their kin: open, then step a fallible walk.
fn walkCall(c: *Checker, s: Shape) habits.Error!bool {
    const a = try c.argsAlone(s.args);
    var roots: [1][]const u8 = undefined;
    var types: [1]Type = undefined;
    const given = pathsOfArgs(c, a.texts, a.types, &roots, &types);
    const root = if (given != 0 and types[0] == .string) roots[0] else "root";
    const message = try c.print("{s}: {s}", .{ try s.missing(c), NameJob.walk.what() });
    try c.report(s.missingAt(), "unknown-function", message, try walkAdvice(c, s.e, root, ioOf(c, a.texts, a.types)));
    return true;
}

fn walkAdvice(c: *Checker, e: *const ast.Expr, root: []const u8, x: ?[]const u8) habits.Error![]const u8 {
    const m = c.file.modules.find("std::fs").?;
    const fs = try c.file.fixModule(c.arena, m);
    const io = x orelse "io";
    const item = if (c.loop.form) |f| (if (f.call == e) f.item else "e") else "e";
    const walk = try c.freshNamed(if (std.mem.startsWith(u8, item, "walk")) "entries" else "walk");
    const pass = c.mayTryIo();
    const header = try c.headerEdit(if (x == null) .io else null, pass);
    if (header.instead) |instead| return instead;
    const add_import = try fs.hint(c.arena);
    if (!pass) return c.print("open `{s}::Walk.open({s}, {s})` and step the walk with `next`, testing each result's `.error` before using its value{s}{s}", .{
        fs.name, root, io, add_import, header.text,
    });
    return c.print("write `var {s} = try {s}::Walk.open({s}, {s})`, then `for let {s} = try {s}->next({s}) {{ … }}`{s}{s}", .{
        walk, fs.name, root, io, item, walk, io, add_import, header.text,
    });
}

pub const method_rows = [_]habits.MethodRow{ .{ .handler = walkMethod }, .{ .handler = fileTimesMethod } };

/// Rust's `file.set_modified(t)` and `set_times(times)`, Zig's `file.setTimestamps(io, …)` and
/// `updateTimes`: a time is set on the name, not on an open file.
fn fileTimesMethod(c: *Checker, m: habits.Method) habits.Error!bool {
    const info = c.table.typeAt(m.s).*;
    if (m.on_type or !info.src.in_std or !isOneOf(info.name, &.{ "fs::FileReader", "fs::FileWriter", "fs::RandomAccessFile" })) return false;
    if (!isOneOf(m.name.text, &.{ "set_modified", "set_times", "setTimestamps", "updateTimes" })) return false;
    for (m.args) |a| try c.argAlone(a);
    const message = try c.print("`{s}` has no function `{s}`: {s}", .{ info.name, m.name.text, NameJob.set_mtime.what() });
    const fs = try c.file.fixModule(c.arena, c.file.modules.find("std::fs").?);
    try c.report(m.name.start, "unknown-function", message, try c.print("set it by the file's path, `{s}::set_mtime(p, mtime, io)`, `mtime` a `std::Timestamp`", .{fs.name}));
    return true;
}

fn walkMethod(c: *Checker, m: habits.Method) habits.Error!bool {
    const name = m.name.text;
    const info = c.table.typeAt(m.s).*;
    if (m.on_type or !info.src.in_std or !std.mem.eql(u8, info.name, "fs::Walk")) return false;
    if (!isOneOf(name, &.{ "skip", "SkipDir" })) return false;
    for (m.args) |a| try c.argAlone(a);
    const message = try c.print("`fs::Walk` has no function `{s}`: skipping a directory leaves out its children, not its next sibling", .{name});
    const text = try c.print("{s}->skip_children()", .{c.source(m.object)});
    const object = stripParens(m.object);
    if (object.kind == .name) if (c.findLocal(object.kind.name)) |i| {
        if (!c.locals.items[i].mutable) {
            try c.report(m.name.start, "unknown-function", message, try c.print("keep the walk in a `var`, or borrow it `mut`, then write `{s}` just after the directory to skip", .{text}));
            return true;
        }
    };
    if (m.args.len == 0) try c.reportEdit(m.name.start, "unknown-function", message, m.edit(text)) else try c.report(m.name.start, "unknown-function", message, try c.print("write `{s}` just after the directory to skip", .{text}));
    return true;
}

/// Go returns `SkipDir` from a callback; a position is changed in the loop instead.
pub fn skipDirName(c: *Checker, at: u32, written: []const u8) habits.Error!void {
    try c.report(at, "unknown-name", try c.print("there is no `{s}`: a directory walk has no callback to return a skip value from", .{written}), "inside `for let e = try walk->next(io)`, write `walk->skip_children()` just after the directory to skip");
}

/// These replacements put `try` on the new fallible call. Replace the old `try`,
/// if any, along with its call, including parentheses around the operand.
fn replaceTriedCall(c: *Checker, e: *const ast.Expr) *const ast.Expr {
    const t = c.statement.try_at orelse return e;
    return if (t.e.kind == .@"try" and stripParens(t.e.kind.@"try") == e) t.e else e;
}

/// Reports `e`, a call of another language's function on names, whose error starts with
/// `missing` at `at`, given `paths`, its path or its two (a path and a mode for `chmod`),
/// of `types`, and the capability `x`, where they are known.
fn nameFix(c: *Checker, e: *const ast.Expr, missing: []const u8, at: u32, job: NameJob, paths: []const []const u8, types: []const Type, x: ?[]const u8, rust_read_dir: bool) habits.Error!bool {
    const message = try c.print("{s}: {s}", .{ missing, job.what() });
    const io = x orelse "io";
    const p = if (paths.len > 0) paths[0] else "p";
    const fs = try c.file.fixModule(c.arena, c.file.modules.find("std::fs").?);
    if (rust_read_dir) if (c.loop.form) |f| {
        if (f.call == e) {
            try c.report(at, "unknown-function", message, try c.print("for a tree, {s}; for one directory, bind `{s}::readdir({s}, {s})`, handle its error and check for null before looping over its entries", .{
                try walkAdvice(c, e, p, x), fs.name, p, io,
            }));
            return true;
        }
    };
    if (job == .exists and c.mayTryIo()) {
        const target = replaceTriedCall(c, e);
        try c.reportFix(at, "unknown-function", message, try c.fixIf(paths.len > 0, .{
            .start = target.start,
            .end = target.end,
            .text = try c.print("try {s}::stat({s}, {s}) != null", .{ fs.name, p, io }),
            .import = fs.path,
            .io = x == null,
            .fails = true,
        }));
        return true;
    }
    const found = try c.freshNamed("found");
    const words: ?[]const u8 = switch (job) {
        .exists => try c.print("bind the result, `let {0s} = {1s}::stat({2s}, {3s})`, test `{0s}.error` first, then test `{0s} != null`", .{ found, fs.name, p, io }),
        .is_file, .is_dir => try c.print("bind what is there on the line before, `let {0s} = try {1s}::stat({2s}, {3s})`, then test `{0s} != null && {0s}.kind == {1s}::Kind.{4s}`", .{ found, fs.name, p, io, if (job == .is_dir) "Dir" else "File" }),
        .not_exist => try c.print("ask what is there, `let {s} = try {s}::stat(p, {s})`, null where nothing is", .{ found, fs.name, io }),
        .glob => try c.print("list one directory, `let entries = try {0s}::readdir(dir, {1s})`, and test each name; for a tree, open `var walk = try {0s}::Walk.open(root, {1s})`, then use `for let e = try walk->next({1s}) {{ … }}` and test each path", .{ fs.name, io }),
        .rename => if (paths.len < 2) try c.print("write `{s}::rename(from, to, io)`", .{fs.name}) else null,
        .symlink => if (paths.len < 2) try c.print("write `{s}::symlink(target, p, io)`, which makes `p` a link to `target`", .{fs.name}) else null,
        // Go's `os.SameFile(a, b)` takes what `os.Stat` gave, not paths.
        .same_file => if (paths.len < 2 or types[0] != .string or types[1] != .string) try c.print("write `{s}::same_file(a, b, {s})`, given the two paths", .{ fs.name, io }) else null,
        // Rust's `fs::set_permissions(p, perms)` takes a `Permissions`, not the bits, which an
        // integer or a literal is.
        .chmod => if (paths.len < 2 or !(types[1].isInt() or std.ascii.isDigit(paths[1][0]))) try c.print("write `{s}::chmod({s}, 0o644, {s})`, the mode in octal", .{ fs.name, p, io }) else null,
        .mkdtemp => null,
        // Go's `os.Chtimes(p, atime, mtime)` and Python's `os.utime(p, times)` take both times,
        // Rust's `set_modified` a file, and C's `futimens` a descriptor.
        .set_mtime => try c.print("write `{s}::set_mtime({s}, mtime, {s})`, `mtime` a `std::Timestamp`, as `time::now({s})`", .{ fs.name, if (paths.len > 0 and types[0] == .string) p else "p", io, io }),
        else => if (paths.len < 1) try c.print("write `{s}::{s}(p, io)`", .{ fs.name, @tagName(job) }) else null,
    };
    if (words) |w| {
        const end = if (x == null) try c.ioFix() else "";
        try c.report(at, "unknown-function", message, try c.print("{s}{s}{s}", .{ w, try fs.hint(c.arena), end }));
        return true;
    }
    const call = switch (job) {
        .rename, .symlink, .same_file, .chmod => try c.print("{s}::{s}({s}, {s}, {s})", .{ fs.name, @tagName(job), paths[0], paths[1], io }),
        .mkdtemp => try c.print("{s}::mkdtemp({s})", .{ fs.name, io }),
        // Go's `os.MkdirAll(p, 0o755)`: each directory it makes gets the mode.
        .mkdir => if (try octalMode(c, if (paths.len > 1) paths[1] else "", 0o777)) |m| try c.print("{s}::mkdir_mode({s}, {s}, {s})", .{ fs.name, p, m, io }) else try c.print("{s}::mkdir({s}, {s})", .{ fs.name, p, io }),
        .readdir => try c.print("{s}::readdir({s}, {s})", .{ fs.name, p, io }),
        else => try c.print("{s}::{s}({s}, {s})", .{ fs.name, @tagName(job), p, io }),
    };
    const note = if (rust_read_dir)
        try c.print(" for one directory; for a whole tree, open `var walk = try {s}::Walk.open({s}, {s})` and use `for let e = try walk->next({s}) {{ … }}`", .{ fs.name, p, io, io })
    else
        "";
    try c.reportFix(at, "unknown-function", message, try c.callFix(.{ .start = e.start, .end = e.end, .text = call, .import = fs.path, .io = x == null, .note = note }, c.stdRet("std::fs", @tagName(job))));
    return true;
}

/// The mode another language's call gives what it makes, `text`, written in Kova's octal:
/// from `0o644`, or C's and Go's `0644`; null where it is no octal literal, or is `default`,
/// the mode the plain call gives, which a fix leaves out.
pub fn octalMode(c: *Checker, text: []const u8, default: u32) !?[]const u8 {
    const digits = if (std.mem.startsWith(u8, text, "0o")) text[2..] else if (text.len > 1 and text[0] == '0') text[1..] else return null;
    var value: u32 = 0;
    var any = false;
    for (digits) |ch| {
        if (ch == '_') continue;
        if (ch < '0' or ch > '7' or value > 0o7777) return null;
        value = value * 8 + (ch - '0');
        any = true;
    }
    if (!any or value == default) return null;
    return try c.print("0o{o:0>3}", .{value});
}

/// `fs::chmod(p, 644, io)`, `a`, or a `_mode` call that makes something, as
/// `fs::mkdir_mode(p, 755, io)`: a mode written in decimal, the argument before `io`, past
/// `0o777`, where the call panics on every run. Digits 0 to 7 were octal meant, as `chmod 644`
/// is typed in a shell, and the fix writes them so where that is a mode, `0o644`. A decimal
/// mode at or below `0o777` is the mode it is, `420` for `0o644`, as Node's
/// `fs.chmod(p, 420)` writes it, and compiles.
fn decimalMode(c: *Checker, a: habits.Args) habits.Error!bool {
    if (a.args.len < 3) return false;
    const m = stripParens(a.args[a.args.len - 2]);
    if (m.kind != .int or m.kind.int.negative or m.kind.int.magnitude <= 0o777) return false;
    const text = c.source(m);
    if (intBase(text) != 10) return false;
    _ = try c.argsAlone(a.args);
    var digits: std.ArrayList(u8) = .empty;
    for (text) |ch| if (ch != '_') try digits.append(c.arena, ch);
    const message = try c.print("the mode `{s}` is decimal, `0o{o}` in octal, and `{s}` panics on a mode past `0o777`: a mode is written in octal, a digit each for the owner's, the group's and the others' bits", .{ text, m.kind.int.magnitude, a.sig.name });
    const meant = std.fmt.parseInt(u32, digits.items, 8) catch std.math.maxInt(u32);
    if (meant > 0o777)
        try c.report(m.start, "decimal-mode", message, "write the mode in octal, at most `0o777`, as `0o644`")
    else
        try c.reportEdit(m.start, "decimal-mode", message, .of(m, try c.print("0o{s}", .{digits.items})));
    return true;
}
