//! Read package sources and replace source files and build products whole.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const diag = @import("../diag.zig");
const parser = @import("../parser.zig");
const Spans = @import("spans.zig").Cache;
const lexer = @import("../lexer.zig");
const checker = @import("../checker.zig");
const package = @import("../package.zig");
const temp = @import("../host/temp.zig");
const host = @import("../host/target.zig");
const host_process = @import("../host/process.zig");
const targets = @import("../target.zig");
const test_selection = @import("test_selection.zig");
const io_failure = @import("../io_failure.zig");
const Temp = temp.Temp;
const run = @import("../main.zig").run;
const runReported = @import("../main.zig").runReported;
const std_files = @import("std_units.zig").std_files;

/// A file of the package checked with `text` in place of what it holds (see `checkFixes`,
/// `writeTypes`).
/// A file checked with `text` in place of its own. `edit`: what made `text` from it, a fix
/// checked again (`checkFixes`), whose `let`s and `var`s are checked for their types.
pub const Replaced = struct {
    file: []const u8,
    text: []const u8,
    edit: []const diag.Piece = &.{},
    cast_probe: ?*diag.CastProbe = null,
};

fn replacement(replaced: []const Replaced, name: []const u8) ?Replaced {
    for (replaced) |r| if (std.mem.eql(u8, r.file, name)) return r;
    return null;
}

/// The edit that made the text `replaced` gives the file `name`, if any.
pub fn replacedEdit(replaced: []const Replaced, name: []const u8) ?[]const diag.Piece {
    if (replacement(replaced, name)) |r| if (r.edit.len > 0) return r.edit;
    return null;
}

/// The text `replaced` gives the file `name`, if any.
pub fn replacedText(replaced: []const Replaced, name: []const u8) ?[]const u8 {
    if (replacement(replaced, name)) |r| return r.text;
    return null;
}

pub fn openPackage(io: Io, path: []const u8) !Io.Dir {
    return io_failure.at(.{ .read_package = path }, Io.Dir.cwd().openDir(io, path, .{ .iterate = true }));
}

pub fn noFiles(out: *Io.Writer, path: []const u8, diags: *const diag.List) !void {
    if (diags.items.items.len > 0) {
        try diag.render(out, diags.items.items);
    } else {
        try out.print("error: there are no `.kova` files in `{s}`\n", .{path});
    }
}

pub const ReadUnits = struct {
    units: []checker.Unit,
    lexed: []lexer.Lexed,
    declared: parser.Habits,
    needs_deps: bool = false,
};

/// Every file is lexed first: a type declared with the name of a habit, as `Option`, is
/// read as that type in each file, so its declaration's error is the only one.
pub fn readUnits(arena: Allocator, io: Io, dir: Io.Dir, files: []const package.File, packages: *package.PackageRows, replaced: []const Replaced, rewrite: ?*const RewriteProbe, internals: []const []const u8, of_std: bool) !ReadUnits {
    return readIndexedUnits(arena, io, dir, files, packages, replaced, rewrite, internals, of_std, null);
}

pub fn readIndexedUnits(arena: Allocator, io: Io, dir: Io.Dir, files: []const package.File, packages: *package.PackageRows, replaced: []const Replaced, rewrite: ?*const RewriteProbe, internals: []const []const u8, of_std: bool, spans: ?*Spans) !ReadUnits {
    const units = try arena.alloc(checker.Unit, files.len);
    const lexed = try arena.alloc(lexer.Lexed, files.len);
    var declared: parser.Habits = .empty;
    for (files, units, lexed) |f, *unit, *l| {
        unit.* = try readUnit(arena, io, dir, f, packages, replaced, rewrite, internals, of_std);
        l.* = if (spans) |s| try s.lex(arena, io, dir, f.read, unit.src) else try lexer.tokenize(arena, unit.src.text);
        if (!of_std) declared.setUnion(parser.declaredHabits(unit.src.text, l.tokens));
    }
    return .{ .units = units, .lexed = lexed, .declared = declared };
}

fn readUnit(arena: Allocator, io: Io, dir: Io.Dir, f: package.File, packages: *package.PackageRows, replaced: []const Replaced, rewrite: ?*const RewriteProbe, internals: []const []const u8, of_std: bool) !checker.Unit {
    const src = try arena.create(diag.Source);
    const overlay = replacement(replaced, f.path);
    const text = (if (overlay) |r| r.text else null) orelse (if (rewrite) |r| r.writes.get(f.path) else null) orelse
        try io_failure.at(.{ .read_source = f.path }, dir.readFileAlloc(io, f.read, arena, .unlimited));
    src.* = try .init(arena, f.path, text);
    src.module = f.module;
    src.root = f.root;
    src.package = if (f.package) |p| try packages.intern(arena, p) else null;
    if (f.label_len != 0) src.package_path = f.path[f.label_len..];
    src.in_std = of_std;
    src.cast_probe = if (overlay) |r| r.cast_probe else null;
    if (!isDep(src) and targets.isTest(f.path)) src.internals = internals;
    return .{ .src = src, .file = undefined };
}

pub const PackageEntry = enum { none, root, public_modules };

pub const SelectedRoots = struct {
    tests: ?test_selection.Selection = null,
    sources: ?package.LayoutScope = null,
    package_entry: PackageEntry = .none,
    with_tests: bool,
    spans: ?*Spans = null,
};

/// Read only selected modules and their transitive imports, keeping the original file order.
/// Test helpers are in scope in the modules with selected tests, not in imported modules.
pub fn readSelectedUnits(arena: Allocator, io: Io, dir: Io.Dir, files: []const package.File, packages: *package.PackageRows, roots: SelectedRoots, layout: *package.Layout, replaced: []const Replaced, rewrite: ?*const RewriteProbe, internals: []const []const u8) !ReadUnits {
    const selection = roots.tests;
    const Module = struct { first: usize, end: usize, with_tests: bool, has_tests: bool, own: bool, seen: bool = false };
    var modules: std.StringHashMapUnmanaged(Module) = .empty;
    var pending: std.ArrayList([]const u8) = .empty;
    var first: usize = 0;
    while (first < files.len) {
        const name = files[first].module;
        var end = first;
        const f = files[first];
        const command = std.mem.startsWith(u8, name, "cmd/");
        const in_subtree = if (roots.sources) |scope|
            f.package != null and !f.package.?.dep and scope.includes(std.fs.path.dirname(f.path).?)
        else
            false;
        const direct = selection == null and (command or in_subtree);
        const entry = switch (roots.package_entry) {
            .none => false,
            .root => f.root,
            .public_modules => if (f.package) |p| !p.dep and p.exports(name) else false,
        };
        var with_tests = direct and roots.with_tests;
        var has_tests = false;
        while (end < files.len and std.mem.eql(u8, files[end].module, name)) : (end += 1) {
            has_tests = has_tests or targets.isTest(files[end].path);
            if (selection) |s| with_tests = with_tests or s.roots.contains(files[end].path);
        }
        try modules.put(arena, name, .{ .first = first, .end = end, .with_tests = with_tests, .has_tests = has_tests, .own = if (f.package) |p| !p.dep else true });
        if (direct or entry or with_tests) try pending.append(arena, name);
        first = end;
    }
    const units = try arena.alloc(checker.Unit, files.len);
    const lexed = try arena.alloc(lexer.Lexed, files.len);
    var needs_deps = false;
    const seen = try arena.alloc(bool, files.len);
    @memset(seen, false);
    var declared: parser.Habits = .empty;
    var scratch: std.heap.ArenaAllocator = .init(@import("../arena_backing.zig").allocator);
    defer scratch.deinit();
    while (pending.pop()) |name| {
        const module = modules.getPtr(name) orelse continue;
        if (module.seen) continue;
        module.seen = true;
        layout.reach(name);
        for (module.first..module.end) |i| {
            const f = files[i];
            if (!module.with_tests and targets.isTest(f.path)) continue;
            const u = try readUnit(arena, io, dir, f, packages, replaced, rewrite, internals, false);
            @constCast(u.src).partial_module = selection != null or (module.has_tests and !module.with_tests);
            // A projected test file has a different set of names and import uses.
            const whole = selection == null or !targets.isTest(f.path) or (selection.?.name == null and selection.?.scope.includes(f.path));
            const l = if (whole and roots.spans != null) try roots.spans.?.lex(arena, io, dir, f.read, u.src) else try lexer.tokenize(arena, u.src.text);
            const habits = parser.declaredHabits(u.src.text, l.tokens);
            const a = scratch.allocator();
            const imports = imports: {
                if (selection) |s| if (try s.project(a, u.src, l.tokens)) |projected| {
                    var quiet: diag.List = .{ .arena = a };
                    const parsed = try test_selection.parseProjected(a, u.src, projected, &quiet, habits);
                    if (parsed.decls.len == 0 and quiet.items.items.len == 0 and !s.roots.contains(f.path)) {
                        _ = scratch.reset(.retain_capacity);
                        continue;
                    }
                    break :imports parsed.imports;
                };
                break :imports try parser.explicitImports(a, u.src, l.tokens);
            };
            seen[i] = true;
            units[i] = u;
            lexed[i] = l;
            declared.setUnion(habits);
            for (imports) |imp| {
                // Store the map's key, not the temporary spelling from the parser.
                if (modules.getEntry(imp.path)) |entry| {
                    if (!entry.value_ptr.seen) try pending.append(arena, entry.key_ptr.*);
                } else {
                    layout.reach(imp.path);
                    if (f.package) |pkg| {
                        const dep_name = imp.path[0 .. std.mem.indexOf(u8, imp.path, "::") orelse imp.path.len];
                        needs_deps = needs_deps or pkg.needs(dep_name);
                    }
                }
            }
            _ = scratch.reset(.retain_capacity);
        }
    }
    // A module of the package left unread, or read without its tests, may call a `pub` function.
    var partial = selection != null;
    var all = modules.valueIterator();
    while (all.next()) |m| partial = partial or (m.own and (!m.seen or (m.has_tests and !m.with_tests)));
    var kept: usize = 0;
    for (seen, 0..) |used, i| {
        if (!used) continue;
        units[kept] = units[i];
        lexed[kept] = lexed[i];
        @constCast(units[kept].src).partial_package = partial;
        kept += 1;
    }
    return .{ .units = units[0..kept], .lexed = lexed[0..kept], .declared = declared, .needs_deps = needs_deps };
}

/// Replaces the file `sub_path` in `dir` with `content`, whole or not at all, as every file
/// kova writes for the user is (`replaceWhole`, `stage`): a rewrite of a source (the
/// formatter, typed locals, `--apply`: `writeSources`) and what `kova build` makes
/// (`writeOutput`; a file it made on another file system is streamed in, never held whole:
/// `copyInto`; an executable it writes as it makes it: `streamOutput`).
fn writeWhole(io: Io, dir: Io.Dir, sub_path: []const u8, content: Content, new: ?Io.File.Permissions) !void {
    _ = try replaceWhole(io, dir, sub_path, new, content);
}

/// Replaces the file `sub_path` in `dir` with what `filler.fill(io, file)` writes to `file`,
/// a temporary file beside it, which is synced, then renamed over it: a crash or a full disk
/// leaves the old file or the new one, never part of one, and a failure, or a `fill` that
/// gives false, deletes the temporary file and leaves the old one (a killed `kova` leaves it:
/// 16 hex digits, no `.kova`, so no package reads it). The rename itself isn't made durable
/// (its directory isn't synced, as a C compiler's and `zig build`'s aren't): after a crash the
/// old file may be back, whole. The new file keeps the old one's permission bits (not its
/// owner, nor its other hard links). A symbolic link stays a link: the file it resolves to is
/// the one replaced. A file that isn't there is made with `new`, less the umask, as a C
/// compiler makes its output; with `new` null it must be there.
fn replaceWhole(io: Io, dir: Io.Dir, sub_path: []const u8, new: ?Io.File.Permissions, filler: anytype) !bool {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    var atomic = (try stage(io, dir, sub_path, &buf, new, filler)) orelse return false;
    defer atomic.deinit(io);
    try atomic.replace(io);
    return true;
}

/// The temporary file `replaceWhole` writes for `sub_path`, filled, synced and closed, not
/// yet renamed over the file (`replace`, then `deinit`, which alone deletes it): null where
/// `fill` gives false. `buf` holds its path until then.
fn stage(io: Io, dir: Io.Dir, sub_path: []const u8, buf: *[std.fs.max_path_bytes]u8, new: ?Io.File.Permissions, filler: anytype) !?Io.File.Atomic {
    const target, const old = try replacedFile(io, dir, sub_path, buf, new != null);
    var atomic = try dir.createFileAtomic(io, target, .{ .permissions = old orelse new.?, .replace = true });
    errdefer atomic.deinit(io);
    // The mode `createFile` gave went through the umask; `fchmod` doesn't.
    if (old) |mode| try atomic.file.setPermissions(io, mode);
    if (!try filler.fill(io, atomic.file)) {
        atomic.deinit(io);
        return null;
    }
    try atomic.file.sync(io);
    // `replace` renames it closed or open: closed, files staged together hold no descriptor each.
    atomic.file.close(io);
    atomic.file_open = false;
    return atomic;
}

/// What `writeWhole` writes: a text, or the file at this path, copied.
const Content = union(enum) {
    text: []const u8,
    copy: []const u8,

    fn fill(content: Content, io: Io, file: Io.File) !bool {
        switch (content) {
            .text => |text| try file.writeStreamingAll(io, text),
            .copy => |from| try copyInto(io, file, from),
        }
        return true;
    }
};

/// Copies the file `from` into `file`, streamed (by `copy_file_range` where the kernel can),
/// each error as the call that failed gave it, not the stream's `ReadFailed` or `WriteFailed`,
/// so `io_failure` words it; a read's is noted as `from`'s.
fn copyInto(io: Io, file: Io.File, from: []const u8) !void {
    const source = try io_failure.at(.{ .temp = from }, Io.Dir.cwd().openFile(io, from, .{}));
    defer source.close(io);
    var reader = source.reader(io, &.{});
    var buffer: [64 * 1024]u8 = undefined;
    var writer = file.writer(io, &buffer);
    _ = writer.interface.sendFileAll(&reader, .unlimited) catch |err| return switch (err) {
        error.ReadFailed => io_failure.fail(.{ .temp = from }, readError(&reader)),
        error.WriteFailed => writeError(&writer),
    };
    writer.interface.flush() catch return writeError(&writer);
}

/// The error a `File.Reader`'s `ReadFailed` stands for.
fn readError(r: *const Io.File.Reader) anyerror {
    if (r.err) |e| return e;
    if (r.seek_err) |e| return e;
    if (r.size_err) |e| return e;
    return error.ReadFailed;
}

/// The error a `File.Writer`'s `WriteFailed` stands for.
fn writeError(w: *const Io.File.Writer) anyerror {
    if (w.err) |e| return e;
    if (w.write_file_err) |e| return e;
    if (w.seek_err) |e| return e;
    return error.WriteFailed;
}

/// The file `writeWhole` replaces for `sub_path` in `dir`, in `buf`, and its permission bits:
/// the file a symbolic link resolves to; with `new`, `sub_path` and null where none is there.
fn replacedFile(io: Io, dir: Io.Dir, sub_path: []const u8, buf: *[std.fs.max_path_bytes]u8, new: bool) !struct { []const u8, ?Io.File.Permissions } {
    const n = dir.realPathFile(io, sub_path, buf) catch |err| switch (err) {
        error.FileNotFound => return if (new) .{ sub_path, null } else err,
        else => return err,
    };
    return .{ buf[0..n], .fromMode((try dir.statFile(io, buf[0..n], .{})).permissions.toMode() & 0o7777) };
}

/// Moves the file `from`, which kova made in a build's temporary directory, to `sub_path`
/// in `dir`, as `replaceWhole` writes a file: synced, renamed over the file there, the old
/// one's permission bits kept, a symbolic link followed; a file that wasn't there keeps the
/// mode the tool that made `from` gave it. A rename moves no bytes: false, with nothing
/// moved, where `from` is on another file system, and `writeWhole` copies it.
fn moveWhole(io: Io, dir: Io.Dir, sub_path: []const u8, from: []const u8) !bool {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const target, const old = try replacedFile(io, dir, sub_path, &buf, true);
    const cwd = Io.Dir.cwd();
    {
        const file = try cwd.openFile(io, from, .{});
        defer file.close(io);
        if (old) |mode| try file.setPermissions(io, mode);
        try file.sync(io);
    }
    cwd.rename(from, dir, target, io) catch |err| switch (err) {
        error.CrossDevice => return false,
        else => return err,
    };
    return true;
}

/// The directory `writeWhole` writes `sub_path` of `dir` in, as a failure names it: `shown`,
/// or, where `sub_path` is a symbolic link, the directory of the file it resolves to.
fn writtenIn(arena: Allocator, io: Io, dir: Io.Dir, sub_path: []const u8, shown: []const u8) []const u8 {
    const link = dir.statFile(io, sub_path, .{ .follow_symlinks = false }) catch return shown;
    if (link.kind != .sym_link) return shown;
    return std.fs.path.dirname(dir.realPathFileAlloc(io, sub_path, arena) catch return shown) orelse shown;
}

/// `writeWhole` of the source file `sub_path` in `dir`, which exists: `dir` is the package's
/// directory `path`, and `name` the file as the diagnostics name it.
pub fn writeSource(arena: Allocator, io: Io, dir: Io.Dir, path: []const u8, sub_path: []const u8, name: []const u8, text: []const u8) !void {
    return writeSources(arena, io, dir, path, &.{.{ .sub_path = sub_path, .name = name, .text = text }});
}

/// A source file `writeSources` writes, as `writeSource` takes it.
pub const NewSource = struct { sub_path: []const u8, name: []const u8, text: []const u8 };

/// `writeSource` of each of `files`, all or none, as an edit that changes several needs:
/// each new text is written and synced beside its file (`stage`) before any is renamed over
/// its own, so a failure to write one, a full disk's or a directory's that can't be written,
/// leaves every file as it was. Only a failed rename, past that, leaves those before it
/// written.
pub fn writeSources(arena: Allocator, io: Io, dir: Io.Dir, path: []const u8, files: []const NewSource) !void {
    const staged = try arena.alloc(Io.File.Atomic, files.len);
    var made: usize = 0;
    defer for (staged[0..made]) |*s| s.deinit(io);
    for (files, staged) |f, *s| {
        const buf = try arena.create([std.fs.max_path_bytes]u8);
        s.* = (stage(io, dir, f.sub_path, buf, null, Content{ .text = f.text }) catch |err| return sourceFailed(arena, io, dir, path, f, err)).?;
        made += 1;
    }
    for (files, staged) |f, *s| s.replace(io) catch |err| return sourceFailed(arena, io, dir, path, f, err);
}

fn sourceFailed(arena: Allocator, io: Io, dir: Io.Dir, path: []const u8, f: NewSource, err: anyerror) anyerror {
    const in = if (std.fs.path.dirname(f.sub_path)) |d| (if (std.mem.eql(u8, path, ".")) d else std.fs.path.join(arena, &.{ path, d }) catch |e| return e) else path;
    return io_failure.fail(.{ .write_source = .{ .file = f.name, .dir = writtenIn(arena, io, dir, f.sub_path, in) } }, err);
}

/// An output at `name`: the file `made` (`moveWhole`, else
/// copied by `writeWhole`, made with `mode`, less the umask, where it isn't there), or `text`.
pub fn writeOutput(arena: Allocator, io: Io, name: []const u8, content: union(enum) { made: []const u8, text: []const u8 }, mode: Io.File.Permissions) !void {
    const cwd = Io.Dir.cwd();
    const written: Content = switch (content) {
        .made => |from| made: {
            if (moveWhole(io, cwd, name, from) catch |err| return outputFailed(arena, io, name, err)) return;
            break :made .{ .copy = from };
        },
        .text => |t| .{ .text = t },
    };
    writeWhole(io, cwd, name, written, mode) catch |err| return outputFailed(arena, io, name, err);
}

/// An output at `name`, as `writeOutput` writes a text, but
/// written by `maker.write(writer)` as it is made, never held whole: false, with the old file
/// left, where `write` gives false. An error of `write`'s own, other than the writer's, is
/// returned as it is, not as a failure to write `name`.
pub fn streamOutput(arena: Allocator, io: Io, name: []const u8, mode: Io.File.Permissions, maker: anytype) !bool {
    var own: ?anyerror = null;
    return streamWhole(io, Io.Dir.cwd(), name, mode, maker, &own) catch |err| {
        if (own) |e| return e;
        return outputFailed(arena, io, name, err);
    };
}

/// `replaceWhole` of `sub_path` in `dir` with what `maker.write(writer)` writes; an error of
/// `write`'s own, not the writer's, is also put in `own`.
fn streamWhole(io: Io, dir: Io.Dir, sub_path: []const u8, mode: Io.File.Permissions, maker: anytype, own: *?anyerror) !bool {
    const Stream = struct {
        maker: @TypeOf(maker),
        own: *?anyerror,

        fn fill(s: @This(), io_: Io, file: Io.File) !bool {
            var buffer: [64 * 1024]u8 = undefined;
            var writer = file.writerStreaming(io_, &buffer);
            const made = s.maker.write(&writer.interface) catch |err| {
                if (err == error.WriteFailed) return writeError(&writer);
                s.own.* = err;
                return err;
            };
            if (!made) return false;
            writer.interface.flush() catch return writeError(&writer);
            return true;
        }
    };
    return replaceWhole(io, dir, sub_path, mode, Stream{ .maker = maker, .own = own });
}

/// `err`, noted as a failure to write `kova build`'s output `name`.
fn outputFailed(arena: Allocator, io: Io, name: []const u8, err: anyerror) anyerror {
    const dir = std.fs.path.dirname(name) orelse ".";
    return io_failure.fail(.{ .write_output = .{ .file = name, .dir = writtenIn(arena, io, Io.Dir.cwd(), name, dir) } }, err);
}

test "writeWhole replaces a file whole, keeps its mode, and writes through a symbolic link" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.kova", .data = "old text, longer than the new\n" });
    try tmp.dir.setFilePermissions(io, "a.kova", .fromMode(0o751), .{});
    try tmp.dir.symLink(io, "a.kova", "link.kova", .{});
    try writeWhole(io, tmp.dir, "link.kova", .{ .text = "new\n" }, null);
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("new\n", try tmp.dir.readFile(io, "a.kova", &buf));
    try std.testing.expectEqualStrings("a.kova", buf[0..try tmp.dir.readLink(io, "link.kova", &buf)]);
    try std.testing.expectEqual(@as(u32, 0o751), (try tmp.dir.statFile(io, "a.kova", .{})).permissions.toMode() & 0o7777);
    var it = tmp.dir.iterate();
    var names: usize = 0;
    while (try it.next(io)) |_| names += 1;
    try std.testing.expectEqual(@as(usize, 2), names);
}

test "streamWhole writes what it is given as it is made; a maker that gives up or fails leaves the old file" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "out", .data = "old\n" });
    const Maker = struct {
        outcome: enum { made, given_up, failed },

        pub fn write(m: @This(), w: *Io.Writer) !bool {
            // More than the stream's buffer, so some of it reaches the file before the end.
            try w.splatByteAll('x', 100 * 1024);
            return switch (m.outcome) {
                .made => true,
                .given_up => false,
                .failed => error.InvalidImage,
            };
        }
    };
    var own: ?anyerror = null;
    try std.testing.expect(!try streamWhole(io, tmp.dir, "out", .default_file, Maker{ .outcome = .given_up }, &own));
    try std.testing.expectError(error.InvalidImage, streamWhole(io, tmp.dir, "out", .default_file, Maker{ .outcome = .failed }, &own));
    try std.testing.expectEqual(error.InvalidImage, own.?);
    var buf: [8]u8 = undefined;
    try std.testing.expectEqualStrings("old\n", try tmp.dir.readFile(io, "out", &buf));
    own = null;
    try std.testing.expect(try streamWhole(io, tmp.dir, "out", .default_file, Maker{ .outcome = .made }, &own));
    try std.testing.expectEqual(null, own);
    try std.testing.expectEqual(@as(u64, 100 * 1024), (try tmp.dir.statFile(io, "out", .{})).size);
    var it = tmp.dir.iterate();
    var names: usize = 0;
    while (try it.next(io)) |_| names += 1;
    try std.testing.expectEqual(@as(usize, 1), names);
}

test "moveWhole renames a file over another, keeping its mode, through a symbolic link" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "made");
    try tmp.dir.createDirPath(io, "out");
    try tmp.dir.writeFile(io, .{ .sub_path = "made/p", .data = "new\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "out/p", .data = "old\n" });
    try tmp.dir.setFilePermissions(io, "out/p", .fromMode(0o710), .{});
    try tmp.dir.symLink(io, "out/p", "link", .{});
    const from = try tmp.dir.realPathFileAlloc(io, "made/p", arena);
    // One file system: the test's directory.
    try std.testing.expect(try moveWhole(io, tmp.dir, "link", from));
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("new\n", try tmp.dir.readFile(io, "out/p", &buf));
    try std.testing.expectEqual(@as(u32, 0o710), (try tmp.dir.statFile(io, "out/p", .{})).permissions.toMode() & 0o7777);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "made/p", .{}));
    // A failure names the directory of the file the link resolves to.
    try std.testing.expectEqualStrings(try tmp.dir.realPathFileAlloc(io, "out", arena), writtenIn(arena, io, tmp.dir, "link", "."));
    try std.testing.expectEqualStrings(".", writtenIn(arena, io, tmp.dir, "out/p", "."));
}

test "a writeWhole that fails mid-write leaves the original file and no temporary one" {
    if (!host.linux) return error.SkipZigTest;
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const old = "pub fn f() {}\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "a.kova", .data = old });
    // A file size limit makes the write fail part way, as a full disk would: EFBIG, with
    // SIGXFSZ ignored so the process isn't ended by it. A text, and a file copied, which
    // fails with the write's own error, not the stream's `WriteFailed`: by
    // `copy_file_range`, and by reads and writes, as where the kernel refuses it (`copyInto`).
    defer std.testing.io_instance.use_copy_file_range = .default;
    // Allocated first: nothing between setting the limit and restoring it can fail.
    const big = try arena.alloc(u8, 64 * 1024);
    @memset(big, 'x');
    try tmp.dir.writeFile(io, .{ .sub_path = "big", .data = big });
    const from = try tmp.dir.realPathFileAlloc(io, "big", arena);
    const limit: host_process.FileSizeLimit = try .set(4096);
    const failed = writeWhole(io, tmp.dir, "a.kova", .{ .text = big }, null);
    const copy_failed = writeWhole(io, tmp.dir, "a.kova", .{ .copy = from }, null);
    std.testing.io_instance.use_copy_file_range = .disabled;
    const read_copy_failed = writeWhole(io, tmp.dir, "a.kova", .{ .copy = from }, null);
    try limit.restore();
    try std.testing.expectError(error.FileTooBig, failed);
    try std.testing.expectError(error.FileTooBig, copy_failed);
    try std.testing.expectError(error.FileTooBig, read_copy_failed);
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings(old, try tmp.dir.readFile(io, "a.kova", &buf));
    var it = tmp.dir.iterate();
    var names: usize = 0;
    while (try it.next(io)) |_| names += 1;
    try std.testing.expectEqual(@as(usize, 2), names);
}

test "writeWhole copies a file larger than its buffer whole; one it can't open is named" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const big = try arena.alloc(u8, 200 * 1024 + 7);
    for (big, 0..) |*b, k| b.* = @truncate(k *% 31);
    try tmp.dir.writeFile(io, .{ .sub_path = "made", .data = big });
    const made = try tmp.dir.realPathFileAlloc(io, "made", arena);
    // By `copy_file_range`, and by reads and writes, as where the kernel refuses it: another
    // file system (EXDEV, `kova build`'s case), EINVAL, ENOSYS.
    defer std.testing.io_instance.use_copy_file_range = .default;
    for (std.meta.tags(Io.Threaded.UseCopyFileRange)) |use| {
        std.testing.io_instance.use_copy_file_range = use;
        try writeWhole(io, tmp.dir, "out", .{ .copy = made }, .default_file);
        try std.testing.expectEqualSlices(u8, big, try tmp.dir.readFileAlloc(io, "out", arena, .unlimited));
    }
    try tmp.dir.deleteFile(io, "made");
    io_failure.reset();
    const err = if (writeWhole(io, tmp.dir, "out", .{ .copy = made }, .default_file)) error.Unexpected else |e| e;
    var out: Io.Writer.Allocating = .init(arena);
    try io_failure.write(&out.writer, err, null);
    try std.testing.expect(std.mem.startsWith(u8, out.written(), try std.fmt.allocPrint(arena, "error: can't write `{s}`", .{made})));
    try std.testing.expectEqualSlices(u8, big, try tmp.dir.readFileAlloc(io, "out", arena, .unlimited));
}

/// What `kova` writes for `args` with `env`, stdout and stderr in one (`runReported`), which
/// must fail; the paths in it with `root`, the test's directory, as `<tmp>`.
fn failedCli(arena: Allocator, env: *std.process.Environ.Map, root: []const u8, args: []const [:0]const u8) ![]const u8 {
    var out: Io.Writer.Allocating = .init(arena);
    try std.testing.expectEqual(@as(u8, 1), runReported(arena, std.testing.io, env, &out.writer, &out.writer, args));
    return std.mem.replaceOwned(u8, arena, out.written(), root, "<tmp>");
}

/// Whether the process passes permission checks, as root does: a test of a directory it can't
/// write is then skipped.
fn ignoresPermissions(io: Io, dir: Io.Dir) bool {
    dir.writeFile(io, .{ .sub_path = "probe", .data = "" }) catch return false;
    dir.deleteFile(io, "probe") catch {};
    return true;
}

test "a file kova can't write or read is named, with the fix: AccessDenied" {
    if (!host.linux) return error.SkipZigTest;
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try tmp.dir.createDirPath(io, "pkg/src");
    try tmp.dir.createDirPath(io, "ro");
    try tmp.dir.writeFile(io, .{ .sub_path = "pkg/kova.toml", .data = "name = \"pkg\"\nversion = \"0.1.0\"\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "pkg/src/main.kova", .data = "import std::math\n\npub fn f() f64 {\n    return math::sin(1.0)\n}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "pkg/src/main.test.kova", .data = "import std::testing\n\ntest  \"f\" {\n    testing::expect(f() < 2.0)\n}\n" });
    var env: std.process.Environ.Map = .init(arena);
    const pkg = try arena.dupeSentinel(u8, try std.fs.path.join(arena, &.{ root, "pkg" }), 0);
    // A source the formatter rewrites, in a directory that can't be written.
    try tmp.dir.setFilePermissions(io, "pkg/src", .fromMode(0o555), .{});
    defer tmp.dir.setFilePermissions(io, "pkg/src", .fromMode(0o755), .{}) catch {};
    try tmp.dir.setFilePermissions(io, "ro", .fromMode(0o555), .{});
    defer tmp.dir.setFilePermissions(io, "ro", .fromMode(0o755), .{}) catch {};
    var ro = try tmp.dir.openDir(io, "ro", .{});
    defer ro.close(io);
    if (ignoresPermissions(io, ro)) return error.SkipZigTest;
    try std.testing.expectEqualStrings("package pkg at <tmp>/pkg\nerror: can't write `src/main.test.kova`, which is left as it was: the directory `<tmp>/pkg/src` isn't writable: make it writable, or run `kova check --release`, which skips automatic source rewrites\n", try failedCli(arena, &env, root, &.{ "kova", "check", pkg }));
    try std.testing.expectEqualStrings("package pkg at <tmp>/pkg\nerror: can't write `src/main.test.kova`, which is left as it was: the directory `<tmp>/pkg/src` isn't writable: make it writable\n", try failedCli(arena, &env, root, &.{ "kova", "check", "--apply=print", pkg }));
    try tmp.dir.setFilePermissions(io, "pkg/src", .fromMode(0o755), .{});
    // The cache of `std`'s C, used by the instrumented runtime, which only x86-64 Linux has
    // (`main.zig`).
    try env.put("XDG_CACHE_HOME", try std.fs.path.join(arena, &.{ root, "ro" }));
    if (comptime host.target.eql(.x86_64_linux)) try std.testing.expectEqualStrings("package pkg at <tmp>/pkg\nformatted  src/main.test.kova\nerror: can't use `<tmp>/ro/kova/std-c`, kova's cache of `std`'s C: permission denied: make it writable, or set `XDG_CACHE_HOME` to a directory that is, which moves all of kova's caches\n", try failedCli(arena, &env, root, &.{ "kova", "test", "--sanitize", pkg }));
    // The temporary directory, of a package whose test every host's `kova test` builds.
    try tmp.dir.createDirPath(io, "plain/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "plain/kova.toml", .data = "name = \"plain\"\nversion = \"0.1.0\"\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "plain/src/main.kova", .data = "pub fn one() i64 {\n    return 1\n}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "plain/src/main.test.kova", .data = "import std::testing\n\ntest \"one\" {\n    testing::expect(one() == 1)\n}\n" });
    try env.put("TMPDIR", try std.fs.path.join(arena, &.{ root, "ro" }));
    const plain = try arena.dupeSentinel(u8, try std.fs.path.join(arena, &.{ root, "plain" }), 0);
    try std.testing.expectEqualStrings("package plain at <tmp>/plain\nerror: can't write `<tmp>/ro`, for a build's temporary files (`$TMPDIR`): permission denied: set `TMPDIR` to a directory you can write\n", try failedCli(arena, &env, root, &.{ "kova", "test", plain }));
}

test "a file kova can't write or read is named, with the fix: FileTooBig, NoSpaceLeft" {
    if (!host.linux) return error.SkipZigTest;
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    // A file the formatter rewrites, past the limit on a file's size below (`writeWhole`'s
    // test): a full disk can't be had without one, so its words are `io_failure.zig`'s test's.
    var text: std.ArrayList(u8) = .empty;
    for (0..300) |k| try text.print(arena, "fn  f{d}() {{}}\n", .{k});
    try text.appendSlice(arena, "fn main() {\n");
    for (0..300) |k| try text.print(arena, "    f{d}()\n", .{k});
    try text.appendSlice(arena, "}\n");
    try tmp.dir.writeFile(io, .{ .sub_path = "main.kova", .data = text.items });
    var env: std.process.Environ.Map = .init(arena);
    const limit: host_process.FileSizeLimit = try .set(4096);
    const got = failedCli(arena, &env, root, &.{ "kova", "check", try std.fs.path.joinZ(arena, &.{ root, "main.kova" }) });
    try limit.restore();
    try std.testing.expectEqualStrings("error: can't write `main.kova`, which is left as it was: it would pass the limit on a file's size, `ulimit -f`: raise the limit, as `ulimit -f unlimited`, then run again\n", try got);
    var buf: [8192]u8 = undefined;
    try std.testing.expectEqualStrings(text.items, try tmp.dir.readFile(io, "main.kova", &buf));
}

test "an edit that changes two files writes both or neither" {
    if (!host.linux) return error.SkipZigTest;
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    // `attach`'s edit changes `add`'s header in main.kova and its calls in main.test.kova,
    // which stays past the limit on a file's size below (`writeWhole`'s test): main.kova,
    // written first, would be left with a header its calls no longer match.
    const main = "struct Acc {\n    total: i64,\n}\n\nfn add(a: mut Acc, n: i64) i64 {\n    a.total += n\n    return a.total\n}\n";
    var calls: std.ArrayList(u8) = .empty;
    try calls.appendSlice(arena, "import std::testing\n\ntest \"adds\" {\n    var a = Acc{ total: 0 }\n");
    for (1..121) |k| try calls.print(arena, "    testing::expect(add(mut a, 1) == {d})\n", .{k});
    try calls.appendSlice(arena, "}\n");
    try tmp.dir.createDirPath(io, "pkg/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "pkg/kova.toml", .data = "name = \"pkg\"\nversion = \"0.1.0\"\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "pkg/src/main.kova", .data = main });
    try tmp.dir.writeFile(io, .{ .sub_path = "pkg/src/main.test.kova", .data = calls.items });
    var env: std.process.Environ.Map = .init(arena);
    const pkg = try arena.dupeSentinel(u8, try std.fs.path.join(arena, &.{ root, "pkg" }), 0);
    const limit: host_process.FileSizeLimit = try .set(4096);
    const got = failedCli(arena, &env, root, &.{ "kova", "check", "--release", "--apply=attach", pkg });
    try limit.restore();
    try std.testing.expectEqualStrings("package pkg at <tmp>/pkg\nerror: can't write `src/main.test.kova`, which is left as it was: it would pass the limit on a file's size, `ulimit -f`: raise the limit, as `ulimit -f unlimited`, then run again\n", try got);
    try std.testing.expectEqualStrings(main, try tmp.dir.readFileAlloc(io, "pkg/src/main.kova", arena, .unlimited));
    try std.testing.expectEqualStrings(calls.items, try tmp.dir.readFileAlloc(io, "pkg/src/main.test.kova", arena, .unlimited));
}

test "a file kova can't write or read is named, with the fix: FileNotFound, IsDir" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try tmp.dir.writeFile(io, .{ .sub_path = "main.kova", .data = "fn main() {}\n" });
    var env: std.process.Environ.Map = .init(arena);
    const here = try arena.dupeSentinel(u8, root, 0);
    const none = try arena.dupeSentinel(u8, try std.fs.path.join(arena, &.{ root, "none" }), 0);
    try std.testing.expectEqualStrings("error: can't read `<tmp>/none`: there is no such file or directory: name an existing path in a package, or a standalone `.kova` file\n", try failedCli(arena, &env, root, &.{ "kova", "check", none }));
    try std.testing.expectEqualStrings("error: can't read `<tmp>/none`: there is no such file or directory: pass the standard library source directory as `--std=<dir>`\n", try failedCli(arena, &env, root, &.{ "kova", "check", try std.fmt.allocPrintSentinel(arena, "--std={s}", .{none}, 0), here }));
    // `--std=` naming a directory whose first file of `std` is a directory, then is missing.
    const first = std_files[0].name["std/".len..];
    try tmp.dir.createDirPath(io, try std.fs.path.join(arena, &.{ "std", first }));
    const std_flag = try std.fmt.allocPrintSentinel(arena, "--std={s}/std", .{root}, 0);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(arena, "error: can't read `<tmp>/std/{s}`: it is a directory: `{s}` is a file of the `std` this `kova` was built with: name `std`'s source, or rebuild `kova`\n", .{ first, first }), try failedCli(arena, &env, root, &.{ "kova", "check", std_flag, here }));
    try tmp.dir.deleteDir(io, try std.fs.path.join(arena, &.{ "std", first }));
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(arena, "error: can't read `<tmp>/std/{s}`: there is no such file or directory: `{s}` is a file of the `std` this `kova` was built with: name `std`'s source, or rebuild `kova`\n", .{ first, first }), try failedCli(arena, &env, root, &.{ "kova", "check", std_flag, here }));
}

test "a package is checked against a `--std` library, which reports its own errors" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    for (std_files) |f| {
        const text = if (std.mem.eql(u8, f.name, "std/ascii/ascii.kova"))
            try std.mem.replaceOwned(u8, arena, f.text, "pub fn is_digit(b: u8) bool {\n", "pub fn is_digit(b: u8) bool {\n    debug_print(\"digit\")\n")
        else
            f.text;
        try tmp.dir.createDirPath(io, std.fs.path.dirname(f.name).?);
        try tmp.dir.writeFile(io, .{ .sub_path = f.name, .data = text });
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "main.kova", .data = "import std::ascii\n\nfn main() {\n    if ascii::is_digit(0x31) {\n        return\n    }\n}\n" });
    var env: std.process.Environ.Map = .init(arena);
    try env.put("KOVA_CACHE", "0");
    const std_flag = try std.fmt.allocPrintSentinel(arena, "--std={s}/std", .{root}, 0);
    const main = try std.fmt.allocPrintSentinel(arena, "{s}/main.kova", .{root}, 0);
    // A `debug_print` in the library is its author's while editing it.
    var out: Io.Writer.Allocating = .init(arena);
    try std.testing.expectEqual(@as(u8, 0), runReported(arena, io, &env, &out.writer, &out.writer, &.{ "kova", "check", std_flag, main }));
    try std.testing.expectEqualStrings("", out.written());
    // An error in its declarations is the check's: nothing else is checked.
    const ascii = try tmp.dir.readFileAlloc(io, "std/ascii/ascii.kova", arena, .unlimited);
    try tmp.dir.writeFile(io, .{ .sub_path = "std/ascii/ascii.kova", .data = try std.mem.concat(arena, u8, &.{ ascii, "\npub fn broken() Missing {}\n" }) });
    const failed = try failedCli(arena, &env, root, &.{ "kova", "check", std_flag, main });
    try std.testing.expect(std.mem.startsWith(u8, failed, "std/ascii/ascii.kova:") and std.mem.indexOf(u8, failed, "error[unknown-type]: there is no type `Missing`") != null and std.mem.endsWith(u8, failed, "1 error\n"));
}

/// The probe runs the development write path with an in-memory file overlay.
/// A second pass starts with the first pass's final bytes, and may not write at all.
pub const RewriteProbe = struct {
    writes: std.StringHashMapUnmanaged([]const u8) = .empty,
    second: bool = false,
};

pub fn writeRewrite(arena: Allocator, io: Io, dir: Io.Dir, path: []const u8, sub_path: []const u8, name: []const u8, text: []const u8, rewrite: ?*RewriteProbe) !void {
    const r = rewrite orelse return writeSource(arena, io, dir, path, sub_path, name, text);
    if (r.second) return error.SecondRewrite;
    try r.writes.put(arena, name, text);
}

/// Whether `src` is a file of a dependency.
pub fn isDep(src: *const diag.Source) bool {
    return src.inDependency();
}

/// A build's temporary directory (`Temp`), in `$TMPDIR`.
pub fn tempDir(arena: Allocator, io: Io, env: *const std.process.Environ.Map) !Temp {
    return io_failure.at(.{ .temp = temp.root(env) }, Temp.init(arena, io, env, "kova"));
}

/// Package-named outputs must not share the namespace of compiler-owned inputs.
pub fn productDir(arena: Allocator, io: Io, build: []const u8) ![]const u8 {
    const path = try std.fs.path.join(arena, &.{ build, "products" });
    try io_failure.at(.{ .temp = path }, Io.Dir.cwd().createDir(io, path, .default_dir));
    return path;
}

/// Writes `data` to `path`, a file of a build's temporary directory.
pub fn writeTemp(io: Io, path: []const u8, data: []const u8) !void {
    return io_failure.at(.{ .temp = path }, Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data }));
}

test {
    if (@import("test_options").slow) _ = slow_tests;
}

/// End-to-end tests of a second or more each: `zig build test-slow` runs them, `zig build test`
/// leaves them out (`build.zig`).
const slow_tests = struct {
    test "check --apply rewrites a file through writeSource: its mode kept, no temporary file left" {
        const io = std.testing.io;
        var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        try tmp.dir.writeFile(io, .{ .sub_path = "main.test.kova", .data = "fn note() {\n    println(\"note\")\n}\n\ntest \"t\" (io: std::Io) {\n    note()\n}\n" });
        try tmp.dir.setFilePermissions(io, "main.test.kova", .fromMode(0o640), .{});
        var env: std.process.Environ.Map = .init(arena);
        var out: Io.Writer.Allocating = .init(arena);
        const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
        const path = try std.fs.path.joinZ(arena, &.{ root, "main.test.kova" });
        try std.testing.expectEqual(0, try run(arena, io, &env, &out.writer, &out.writer, &.{ "kova", "check", "--apply=print", path }));
        try std.testing.expectEqualStrings("applied 1 main.test.kova\npasses 2, applied 1, left 0\n", out.written());
        var buf: [256]u8 = undefined;
        try std.testing.expect(std.mem.indexOf(u8, try tmp.dir.readFile(io, "main.test.kova", &buf), "try stdout::print(\"note\\n\", io)") != null);
        try std.testing.expectEqual(@as(u32, 0o640), (try tmp.dir.statFile(io, "main.test.kova", .{})).permissions.toMode() & 0o7777);
        var it = tmp.dir.iterate();
        var names: usize = 0;
        while (try it.next(io)) |_| names += 1;
        try std.testing.expectEqual(@as(usize, 1), names);
    }
};
