//! The object cache where nothing traces what a compile reads: macOS, where no tracer follows
//! the system C compiler (src/design/build.md, Machine caches). The key is the preprocessed
//! text, with the command and the compiler's identity. A miss compiles the source as usual,
//! then preprocesses it again, and keeps the object only if the text is the one keyed, the
//! files read keep their stamps and the compile read those files: the compile's preprocessor
//! then read what the key holds. A hit costs one preprocessor run.
//!
//! What a compile reads outside its preprocessor leaves a source uncached: a precompiled
//! header an `-include` finds (`precompiled`), whose declarations the text lacks; and an
//! assembly statement whose strings could be `.incbin` or `.include` (`asmReadsNone`).

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const objects = @import("objects.zig");
const c_tools = @import("c_tools.zig");
const c_cache = @import("c_cache.zig");
const closure = @import("c_include_closure.zig");
const temp = @import("host/temp.zig");
const host = @import("host/target.zig");

/// Where objects are keyed by their preprocessed text: macOS. Linux traces the compile
/// instead (`host/c_include_trace.zig`), whose hit runs no process at all.
pub const enabled = host.target.os == .macos;

/// The compiler's identity for each compile command a batch runs, by its flags (`identity`).
pub const Identities = struct {
    mutex: Io.Mutex = .init,
    by_command: std.StringHashMapUnmanaged(?[32]u8) = .empty,
};

/// The object of `s`, compiled by `words` (`objects.sourceWords`) in `cwd`, from the cache or
/// into it, or the compiler's errors; null where this cache doesn't apply or the preprocessor
/// fails, so the caller compiles the source as usual and reports its errors.
pub fn object(o: *objects.Objects, a: Allocator, io: Io, words: []const []const u8, s: objects.Source, cwd: []const u8) !?objects.Object {
    const cache = o.cache orelse return null;
    if (!eligible(io, o.env, words, s.path)) return null;
    // `sourceWords` ends with `-c` and the input.
    const flags = words[0 .. words.len - 2];
    const input = words[words.len - 1];
    const dir = try Io.Dir.cwd().openDir(io, cwd, .{});
    defer dir.close(io);
    if (precompiled(io, dir, flags)) return null;
    const out = try o.build.objectPath(a);
    const text_path = try std.mem.concat(a, u8, &.{ out, ".i" });
    defer Io.Dir.cwd().deleteFile(io, text_path) catch {};
    const depfile = try std.mem.concat(a, u8, &.{ out, ".d" });
    const text = (try preprocess(a, io, dir, flags, input, &.{ "-MD", "-MF", depfile }, text_path)) orelse return null;
    if (!asmReadsNone(text)) return null;
    const id = (try identity(o, a, io, flags)) orelse return null;
    var h: std.crypto.hash.Blake3 = .init(.{});
    h.update("\x00object-text-v2\x00");
    // `eligible`: `words[0]` is Apple's driver, run alone.
    c_tools.command(io, o.env, &h, words, 1);
    h.update(&id);
    h.update(text);
    var key: [16]u8 = undefined;
    h.final(&key);
    const name = try std.fmt.allocPrint(a, "{x}.o", .{&key});
    const all = try objects.readList(a, io, cwd, depfile, text_path);
    const read = try readList(a, cwd, s, all);
    const cache_dir = Io.Dir.cwd().openDir(io, cache, .{}) catch return null;
    defer cache_dir.close(io);
    {
        const gate = cache_dir.openFile(io, ".", .{ .lock = .shared }) catch return null;
        defer gate.close(io);
        if (c_cache.pin(io, cache_dir, name, out)) return .{ .built = .{ .path = out, .cached = true, .read = read, .entry = name } };
    }
    o.missed.store(true, .monotonic);
    const before = stamps(io, all);
    const compiled = try std.mem.concat(a, u8, &.{ out, ".cd" });
    defer Io.Dir.cwd().deleteFile(io, compiled) catch {};
    const made = try temp.run(a, io, .{ .argv = try std.mem.concat(a, []const u8, &.{ words, &.{ "-o", out, "-MD", "-MF", compiled } }), .cwd = .{ .dir = dir } });
    if (!made.term.success()) return .{ .failed = try std.mem.concat(a, u8, &.{ made.stdout, made.stderr }) };
    // A file changed while the source compiled gives other text now, or, changed and
    // changed back, another ctime; one made where the compile found it and removed again
    // is among the files the compile read: the object isn't kept.
    const again = try preprocess(a, io, dir, flags, input, &.{}, text_path);
    const same = if (again) |t| std.mem.eql(u8, t, text) and !precompiled(io, dir, flags) and
        std.mem.eql(u8, &stamps(io, all), &before) and sameFiles(all, try objects.readList(a, io, cwd, compiled, out)) else false;
    const kept = if (same) keep(a, io, cache_dir, out, name) catch null else null;
    return .{ .built = .{ .path = out, .cached = false, .read = read, .entry = kept } };
}

fn sameFiles(x: []const []const u8, y: []const []const u8) bool {
    if (x.len != y.len) return false;
    for (x, y) |p, q| if (!std.mem.eql(u8, p, q)) return false;
    return true;
}

/// The preprocessed text of `input`, written to `path` too; null where the preprocessor fails.
fn preprocess(a: Allocator, io: Io, dir: Io.Dir, flags: []const []const u8, input: []const u8, extra: []const []const u8, path: []const u8) !?[]const u8 {
    const r = try temp.run(a, io, .{ .argv = try std.mem.concat(a, []const u8, &.{ flags, &.{"-E"}, extra, &.{ "-o", path, input } }), .cwd = .{ .dir = dir } });
    if (!r.term.success()) return null;
    return try Io.Dir.cwd().readFileAlloc(io, path, a, .unlimited);
}

/// Whether an `-include` among `flags` would load a precompiled header: Clang's driver
/// takes `<header>.pch` or `<header>.gch` beside the path given, from the working directory,
/// and the preprocessed text then has the header's macros but not its declarations.
fn precompiled(io: Io, dir: Io.Dir, flags: []const []const u8) bool {
    for (flags, 0..) |flag, i| {
        const header = if (std.mem.eql(u8, flag, "-include") and i + 1 < flags.len)
            flags[i + 1]
        else
            std.mem.cutPrefix(u8, flag, "--include=") orelse continue;
        for ([_][]const u8{ ".pch", ".gch" }) |extension| {
            var buf: [Io.Dir.max_path_bytes]u8 = undefined;
            const path = std.fmt.bufPrint(&buf, "{s}{s}", .{ header, extension }) catch return true;
            dir.access(io, path, .{}) catch continue;
            return true;
        }
    }
    return false;
}

/// The stamps of the files the preprocessor read (`c_tools.identity`): a write to one, even
/// one that restores its bytes, changes its ctime.
fn stamps(io: Io, paths: []const []const u8) [32]u8 {
    var h: std.crypto.hash.Blake3 = .init(.{});
    for (paths) |p| h.update(if (c_tools.identity(io, &h, p)) "\x01" else "\x00");
    var out: [32]u8 = undefined;
    h.final(&out);
    return out;
}

/// Copies `out` into the cache as `name`, whole or not at all.
fn keep(a: Allocator, io: Io, dir: Io.Dir, out: []const u8, name: []const u8) ![]const u8 {
    const gate = try dir.openFile(io, ".", .{ .lock = .shared });
    defer gate.close(io);
    const tmp = try std.mem.concat(a, u8, &.{ "tmp-", try closure.token(a, io), ".o" });
    try Io.Dir.cwd().copyFile(out, dir, tmp, io, .{ .replace = false });
    errdefer dir.deleteFile(io, tmp) catch {};
    try dir.rename(tmp, dir, name, io);
    return name;
}

/// The files the preprocessor read, by `objects.sourcePath`; a source kova writes is no file
/// of the package, so it isn't one of them.
fn readList(a: Allocator, cwd: []const u8, s: objects.Source, all: []const []const u8) ![]const []const u8 {
    const generated = if (s.text != null) try std.fs.path.join(a, &.{ cwd, s.path }) else null;
    var read: std.ArrayList([]const u8) = .empty;
    for (all) |p| {
        if (generated) |g| if (std.mem.eql(u8, p, g)) continue;
        try read.append(a, try objects.sourcePath(a, cwd, s, p));
    }
    return read.items;
}

/// The compiler's identity under `flags` (the words before the input): the driver's plan for
/// a C compile with them (`-###`: the compiler's version, the program that compiles, its every
/// flag, the SDK and its version), and that program's inode, size and times, which change
/// with an update in place. Null where the plan names no compiler to stat. Run once per
/// command a batch compiles with.
fn identity(o: *objects.Objects, a: Allocator, io: Io, flags: []const []const u8) !?[32]u8 {
    const command = try std.mem.join(a, "\x00", flags);
    o.identities.mutex.lockUncancelable(io);
    defer o.identities.mutex.unlock(io);
    if (o.identities.by_command.get(command)) |id| return id;
    const id = try plan(a, io, flags);
    try o.identities.by_command.put(a, command, id);
    return id;
}

fn plan(a: Allocator, io: Io, flags: []const []const u8) !?[32]u8 {
    // From `/`, of standard input, so the plan is the same for every source and package.
    const r = temp.run(a, io, .{ .argv = try std.mem.concat(a, []const u8, &.{ flags, &.{ "-x", "c", "-c", "-", "-o", "kova.o", "-###" } }), .cwd = .{ .path = "/" } }) catch |err| switch (err) {
        error.OutOfMemory, error.Interrupted => |e| return e,
        else => return null,
    };
    if (!r.term.success()) return null;
    var lines = std.mem.splitScalar(u8, r.stderr, '\n');
    const program = while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, "\"-cc1\"") == null) continue;
        const start = (std.mem.indexOfScalar(u8, line, '"') orelse return null) + 1;
        const end = std.mem.indexOfScalarPos(u8, line, start, '"') orelse return null;
        break line[start..end];
    } else return null;
    var h: std.crypto.hash.Blake3 = .init(.{});
    h.update(r.stderr);
    if (!c_tools.identity(io, &h, program)) return null;
    var id: [32]u8 = undefined;
    h.final(&id);
    return id;
}

/// A C source, compiled by Apple's own driver, with flags the cache accepts, without debug
/// information (which would hold the working directory, which the key leaves out), and no
/// library forced into the compiler.
fn eligible(io: Io, env: *const std.process.Environ.Map, words: []const []const u8, path: []const u8) bool {
    if (!std.mem.eql(u8, std.fs.path.extension(path), ".c")) return false;
    if (!objects.probeable(env, words, path)) return false;
    for (words[1..]) |w| {
        if (std.mem.startsWith(u8, w, "-g")) return false;
        // The plan (`plan`) is made from `/`, where a relative SDK is another.
        if (std.mem.cutPrefix(u8, w, "--sysroot=")) |root| if (!std.fs.path.isAbsolute(root)) return false;
    }
    for ([_][]const u8{ "DYLD_INSERT_LIBRARIES", "DYLD_LIBRARY_PATH", "DYLD_FRAMEWORK_PATH" }) |key| {
        if (env.get(key)) |value| if (value.len != 0) return false;
    }
    var lookup: [Io.Dir.max_path_bytes]u8 = undefined;
    const exe = c_tools.findProgram(io, env, words[0], &lookup) orelse return false;
    var real_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const real = real_buf[0 .. Io.Dir.cwd().realPathFile(io, exe, &real_buf) catch return false];
    // On the sealed system volume: Apple's drivers, which run the selected Xcode's Clang.
    for ([_][]const u8{ "/usr/bin/cc", "/usr/bin/clang", "/usr/bin/gcc" }) |system| if (std.mem.eql(u8, real, system)) return true;
    return false;
}

/// Whether `text`, a preprocessor's output, has no assembly that could read a file: each
/// assembly statement and label (`asm`, `__asm`, `__asm__`, `_asm`) has no string literal but
/// a symbol's characters, which can't name a file to the assembler, however its strings join
/// (`".inc" "bin \"f\""` is `.incbin`) or its macros splice them. Apple's headers give labels
/// such as `__asm("_" "fopen" "$DARWIN_EXTSN")`. The scan reads the text token by token as
/// Clang does, or refuses it where they could differ (`tokenEnd`); the text is Clang's own
/// spelling of the tokens, with trigraphs and line splices gone and no comments.
pub fn asmReadsNone(text: []const u8) bool {
    var i: usize = 0;
    while (i < text.len) {
        const start = i;
        i = tokenEnd(text, i) orelse return false;
        if (oneOf(text[start..i], &.{ "asm", "__asm", "__asm__", "_asm" })) i = asmEnd(text, i) orelse return false;
    }
    return true;
}

/// Past an `asm` keyword at `start`: its qualifiers, then its parenthesized operands, where
/// every string literal holds a symbol's characters alone. Null where that isn't so.
fn asmEnd(text: []const u8, start: usize) ?usize {
    var i = start;
    while (i < text.len and text[i] != '(') {
        const word = i;
        i = tokenEnd(text, i) orelse return null;
        if (std.ascii.isWhitespace(text[word])) continue;
        if (!oneOf(text[word..i], &.{ "volatile", "__volatile", "__volatile__", "goto", "inline", "__inline", "__inline__" })) return null;
    }
    var depth: usize = 0;
    while (i < text.len) {
        const token = i;
        i = tokenEnd(text, i) orelse return null;
        switch (text[token]) {
            '(' => depth += 1,
            ')' => {
                depth -= 1;
                if (depth == 0) return i;
            },
            '"' => for (text[token + 1 .. i - 1]) |c| if (!identifier(c) and c != '.') return null,
            else => {},
        }
    }
    return null;
}

/// Past the token at `start`: an identifier, a preprocessing number, a string or character
/// literal, or else one byte (whitespace, punctuation, a byte past ASCII, which Clang reads
/// within a longer identifier or alone, never joining two of the scan's). Null where Clang
/// could read the text otherwise: a raw string literal, a literal that doesn't end on its line, or a number that a
/// `'` continues, a C23 digit separator (`1'0`) in one language mode and a character
/// literal's start in another, which could hide what follows in a literal.
fn tokenEnd(text: []const u8, start: usize) ?usize {
    const c = text[start];
    var i = start + 1;
    if (identifierStart(c)) {
        while (i < text.len and identifier(text[i])) i += 1;
        // A raw string literal (GNU C's too) ends only at `)delimiter"`, not at a quote.
        if (i < text.len and text[i] == '"' and oneOf(text[start..i], &.{ "R", "LR", "uR", "UR", "u8R" })) return null;
    } else if (std.ascii.isDigit(c)) {
        while (i < text.len) : (i += 1) {
            const d = text[i];
            if (d == '\'') return null;
            if ((d == '+' or d == '-') and std.mem.indexOfScalar(u8, "eEpP", text[i - 1]) != null) continue;
            if (!identifier(d) and d != '.') break;
        }
    } else if (c == '"' or c == '\'') {
        while (true) : (i += 1) {
            if (i >= text.len) return null;
            switch (text[i]) {
                '\\' => i += 1,
                '\n', '\r' => return null,
                else => if (text[i] == c) return i + 1,
            }
        }
    }
    return i;
}

fn identifierStart(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_' or c == '$';
}

fn identifier(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '$';
}

fn oneOf(word: []const u8, choices: []const []const u8) bool {
    for (choices) |choice| if (std.mem.eql(u8, word, choice)) return true;
    return false;
}

// Analysed off macOS too, where `enabled` leaves it unreached.
test {
    _ = &object;
}

test asmReadsNone {
    // What Apple's headers give: line markers, pragmas, asm labels; and text that is a
    // directive's only once compiled, which is no longer done.
    try std.testing.expect(asmReadsNone(
        \\# 1 "a.c"
        \\# 1 "/SDK/usr/include/stdio.h" 1 3 4
        \\#pragma clang assume_nonnull begin
        \\  #pragma clang diagnostic push
        \\FILE *fopen(const char * restrict, const char * restrict) __asm("_" "fopen" "$DARWIN_EXTSN");
        \\int x = sizeof("a \"#include\" (");
        \\char c = '(', d = '"', e = u8'a', *f = "???";
        \\double g = 1e+5 + 0x1p-3 + .5f, h = g > 0 ? g : -g;
        \\int i = 7 % 3;
        \\void f(void) { __asm__ volatile ("nop"); }
        \\#pragma clang assume_nonnull end
        \\ %: include "secret.h"
        \\_Pragma("GCC dependency \"f\"") int y;
        \\char *s = "??/";
        \\int caf\xc3\xa9 = 1;
        \\
    ));
    for ([_][]const u8{
        // The assembler reads a file, however the strings join.
        "asm(\".inc\" \"bin \\\"data.bin\\\"\");\n",
        "void f(void) { __asm__ __volatile__(\".include \\\"x.s\\\"\"); }\n",
        "asm(\".incbin\\x22f\\x22\");\n",
        "_asm(\".incbin \\\"f\\\"\");\n",
        "asm unexpected(\"nop\");\n",
        "asm\xc3\xa9(\"nop\");\n",
        "asm(\"nop\"\n",
        "int x = \"unterminated;\n",
        "int x = \"ended by \r\";\n",
        // A raw string ends at `)"`, where the scan would see another string start.
        "const char *s = R\"(\" )\"; __asm__(\".incbin \\\"f\\\"\"); const char *t = \"\";\n",
        // A C23 digit separator, which would hide the asm in a character literal.
        "int a = 1'0; asm(\".incbin \\\"f\\\"\"); int b = 2'0;\n",
        "int a = 0x1e+e'0; asm(\".incbin \\\"f\\\"\"); int b = 2'0;\n",
        "asm(\"nop\" :: \"i\"(1'0)); asm(\".incbin \\\"f\\\"\"); int z = 1'0;\n",
    }) |text| {
        if (asmReadsNone(text)) {
            std.debug.print("accepted: {s}\n", .{text});
            return error.TestUnexpectedResult;
        }
    }
}

// Found again by its text; compiled again once a header changes it, a newly made earlier
// candidate among them; never kept where its assembly could read a file or an `-include`
// finds a precompiled header; and a directive a macro spells is no directive, cached or not.
test "an object keyed by its preprocessed text" {
    if (!enabled) return error.SkipZigTest;
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    var env: std.process.Environ.Map = .init(a);
    try env.put("XDG_CACHE_HOME", try std.fs.path.join(a, &.{ root, "cache" }));
    if (!eligible(io, &env, &.{ "cc", "-c", "a.c" }, "a.c")) return error.SkipZigTest;
    try tmp.dir.createDirPath(io, "pkg/inc");
    try tmp.dir.createDirPath(io, "build");
    try tmp.dir.writeFile(io, .{ .sub_path = "pkg/a.h", .data = "#define A 1\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "pkg/a.c", .data = "#include <a.h>\n#include <stdio.h>\nint a(void) { return A; }\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "pkg/data.bin", .data = "abcd" });
    try tmp.dir.writeFile(io, .{ .sub_path = "pkg/b.c", .data = "asm(\".inc\" \"bin \\\"data.bin\\\"\");\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "pkg/c.c", .data = "int a = 1'0; asm(\".incbin \\\"data.bin\\\"\"); int b = 2'0;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "pkg/secret.h", .data = "int secret = 1;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "pkg/d.c", .data = "#define H %: include \"secret.h\"\nH\nint d;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "pkg/e.c", .data = "#define H ??=include \"secret.h\"\nH\nint e;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "pkg/p.h", .data = "static int p = 1;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "pkg/p.c", .data = "int q(void) { return p; }\n" });
    const pkg = try std.fs.path.join(a, &.{ root, "pkg" });
    // Its declaration `p` is in no preprocessed text.
    const pch = try temp.run(a, io, .{ .argv = &.{ "cc", "-x", "c-header", "p.h", "-o", "p.h.pch" }, .cwd = .{ .path = pkg } });
    try std.testing.expect(pch.term.success());
    var build: objects.BuildDir = .{ .path = try std.fs.path.join(a, &.{ root, "build" }) };
    var objs: objects.Objects = .init(a, io, &env, &build);
    // `inc` is searched before `-I.`, which `sourceWords` adds last.
    const argv: []const []const u8 = &.{ "cc", "-O0", "-Iinc" };
    const s: objects.Source = .{ .dir = pkg, .path = "a.c" };
    const first = (try objs.object(a, io, argv, s)).built;
    try std.testing.expect(!first.cached and first.entry != null);
    const second = (try objs.object(a, io, argv, s)).built;
    try std.testing.expect(second.cached);
    try std.testing.expectEqualStrings(first.entry.?, second.entry.?);
    const header = try std.fs.path.join(a, &.{ pkg, "a.h" });
    for (second.read) |r| (if (std.mem.eql(u8, r, header)) break) else return error.TestExpectedEqual;
    try tmp.dir.writeFile(io, .{ .sub_path = "pkg/inc/a.h", .data = "#define A 2\n" });
    const shadowed = (try objs.object(a, io, argv, s)).built;
    try std.testing.expect(!shadowed.cached);
    try std.testing.expect(!std.mem.eql(u8, first.entry.?, shadowed.entry.?));
    const Case = struct { path: []const u8, argv: []const []const u8, fails: bool };
    for ([_]Case{
        .{ .path = "b.c", .argv = argv, .fails = false },
        .{ .path = "c.c", .argv = &.{ "cc", "-std=gnu23" }, .fails = false },
        .{ .path = "p.c", .argv = &.{ "cc", "-include", "p.h" }, .fails = false },
        .{ .path = "d.c", .argv = argv, .fails = true },
        .{ .path = "e.c", .argv = &.{ "cc", "-std=c11" }, .fails = true },
    }) |case| for (0..2) |_| {
        switch (try objs.object(a, io, case.argv, .{ .dir = pkg, .path = case.path })) {
            .built => |b| try std.testing.expect(!case.fails and !b.cached and b.entry == null),
            .failed => |errors| if (!case.fails) {
                std.debug.print("{s}: {s}\n", .{ case.path, errors });
                return error.TestUnexpectedResult;
            },
        }
    };
}
