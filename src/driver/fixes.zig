//! Apply diagnostic edits and recheck them in isolation.

const std = @import("std");
const arena_backing = @import("../arena_backing.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Target = @import("target.zig").Target;
const diag = @import("../diag.zig");
const hashes = @import("../result_hashes.zig");
const apply = @import("../apply.zig");
const io_failure = @import("../io_failure.zig");
const cases_time = @import("../cases_time.zig");
const Diagnosed = @import("diagnose.zig").Diagnosed;
const Formatting = @import("diagnose.zig").Formatting;
const Found = @import("diagnose.zig").Found;
const diagnose = @import("diagnose.zig").diagnose;
const unusedAcrossTests = @import("diagnose.zig").unusedAcrossTests;
const diagnoseStd = @import("diagnose.zig").diagnoseStd;
const diagnoseWith = @import("diagnose.zig").diagnoseWith;
const isDep = @import("package_io.zig").isDep;
const openPackage = @import("package_io.zig").openPackage;
const Replaced = @import("package_io.zig").Replaced;
const NewSource = @import("package_io.zig").NewSource;
const writeSources = @import("package_io.zig").writeSources;
const StdInputs = @import("std_units.zig").StdInputs;
const StdTexts = @import("std_units.zig").StdTexts;
const carried_texts = @import("std_units.zig").carried_texts;

pub const FixReports = struct { errors: *Io.Writer, time_path: ?[]const u8 };

/// Reads, formats, parses and checks the package in `dir` (see `package.zig`): every
/// module's `*.kova` files, or those directly in `dir` when it has no `kova.toml`. Prints a
/// line for each file it rewrites, then the errors and warnings, and returns null if there
/// are any errors. With `release`, every warning is an error. Sets `found` (see `Found`).
/// With `fixes`, then tries each fix that is an edit (`checkFixes`). `c`: whether the
/// module's C is wanted (see `diagnose`).
pub fn compile(arena: Allocator, io: Io, env: *const std.process.Environ.Map, out: *Io.Writer, path: []const u8, formatting: Formatting, release: bool, found: *Found, c: bool, internals: []const []const u8, std_texts: *const StdTexts, fixes: ?FixReports) !?Diagnosed {
    const dump = hashes.active;
    if (dump) |s| {
        s.startPackage();
        @import("fragment_hashes.zig").active.?.image_key = null;
    }
    const d = (try diagnose(arena, io, env, out, path, formatting, release, found, &.{}, c, internals, std_texts)) orelse return null;
    if (d.diags.len == 0) {
        try hashes.noteChecked(d.diags, d.files, unusedAcrossTests);
        return d;
    }
    // Check tentative repairs before rendering them. `--fixes` uses the same trials
    // and prints the replay lines after the diagnostics.
    var replay: Io.Writer.Allocating = .init(arena);
    const start = if (fixes) |r| (if (r.time_path != null) cases_time.Sample.start(io, .process_tree) else null) else null;
    const checked = trial: {
        // Trial checks have short-lived tables and are not the module we lower.
        hashes.active = null;
        defer hashes.active = dump;
        break :trial checkFixes(arena, io, env, if (fixes != null) &replay.writer else null, path, release, d, internals, std_texts, found.*);
    };
    if (start) |sample| cases_time.emit(io, fixes.?.time_path.?, sample.elapsed(io));
    // Record the edits that survived their trials, not the rejected proposals.
    try hashes.noteChecked(d.diags, d.files, unusedAcrossTests);
    if (release) for (d.diags) |*x| {
        x.warning = false;
    };
    try diag.render(out, d.diags);
    checked catch |err| {
        if (err == error.WriteFailed or fixes == null) return err;
        // An unfinished recheck is a compiler failure, not a diagnostic snapshot.
        try io_failure.write(fixes.?.errors, err, null);
        return null;
    };
    try out.writeAll(replay.written());
    for (d.diags) |x| if (!x.warning) return null;
    return d;
}

/// `--fixes`, for the case runner (see `cases.zig`): after `compile` prints what the check
/// `before` found, for each error or warning whose fix is an edit (`diag.Diagnostic.edit`)
/// of files of the package's own, in the order they are printed, checks the package
/// again, as `before` was but writing nothing, with that edit applied, and prints what the
/// edit leaves: `fix of main.kova:7:5 [print]: clean`, or the count of errors it leaves, then
/// each, as a check prints them, but placed in the files as edited. An error left is one
/// `before` didn't report at the same place, by its name and its place before the edit, so
/// the one the edit was to fix is among them when it is still there, or one whose cause
/// (`diag.Diagnostic.cause`) is code the edit wrote or rewrote, as the use of a value the
/// edit still moves, wherever `before` had it; a new warning counts too, as a release build
/// rejects it. Diagnostics that share an edit use one recheck,
/// but each gets a report that checks the edit removed it. A blank line comes before the
/// first fix's report, and after each that leaves errors. Without `out`, only tentative
/// edits are checked. A tentative edit that adds an error, other than the file's
/// formatting, is left as advice.
fn checkFixes(arena: Allocator, io: Io, env: *const std.process.Environ.Map, out: ?*Io.Writer, path: []const u8, release: bool, before: Diagnosed, internals: []const []const u8, std_texts: *const StdTexts, original: Found) !void {
    if (out == null) {
        for (before.diags) |d| {
            if (d.verify_edit != .none and d.edit.len != 0) break;
        } else return;
    }
    var shared: std.heap.ArenaAllocator = .init(arena_backing.allocator);
    defer shared.deinit();
    var inputs: StdInputs = .{ .arena = shared.allocator() };
    var first = true;
    var apart = false;
    const Recheck = struct {
        last: usize,
        state: std.heap.ArenaAllocator = .init(arena_backing.allocator),
        result: ?Diagnosed = null,
    };
    const EditKey = struct { file: [*]const u8, pieces: [*]const diag.Piece, len: usize };
    var rechecks: std.AutoArrayHashMapUnmanaged(EditKey, Recheck) = .empty;
    defer {
        for (rechecks.values()) |*r| r.state.deinit();
        rechecks.deinit(arena_backing.allocator);
    }
    for (before.diags, 0..) |d, k| if (d.edit.len != 0 and (out != null or d.verify_edit != .none)) {
        const r = try rechecks.getOrPut(arena_backing.allocator, .{ .file = d.file.ptr, .pieces = d.edit.ptr, .len = d.edit.len });
        if (r.found_existing) r.value_ptr.last = k else r.value_ptr.* = .{ .last = k };
    };
    for (before.diags, 0..) |d, k| {
        if (d.edit.len == 0 or (out == null and d.verify_edit == .none)) continue;
        const src = fileIn(before.files, d.file) orelse continue;
        if (isDep(src)) continue;
        if (!ownFiles(before.files, d)) continue;
        // The checker gives all diagnostics of one fix the same piece slice. Keep the
        // recheck's memory only until the last report for that slice.
        const r = rechecks.getPtr(.{ .file = d.file.ptr, .pieces = d.edit.ptr, .len = d.edit.len }).?;
        defer if (r.last == k) {
            r.state.deinit();
            r.state = .init(arena_backing.allocator);
            r.result = null;
        };
        if (r.result == null) {
            io_failure.reset();
            const a = r.state.allocator();
            // The edit's text of each file it changes, the diagnostic's first.
            var overlays: std.ArrayList(Replaced) = .empty;
            const own = try diag.piecesIn(a, d.edit, d.file, d.file);
            try overlays.append(a, .{ .file = d.file, .text = try diag.applyEdit(a, src.text, own), .edit = own });
            for (d.edit) |p| {
                const name = p.file orelse continue;
                for (overlays.items) |o| {
                    if (std.mem.eql(u8, o.file, name)) break;
                } else {
                    const other = fileIn(before.files, name).?;
                    const pieces = try diag.piecesIn(a, d.edit, d.file, name);
                    try overlays.append(a, .{ .file = other.name, .text = try diag.applyEdit(a, other.text, pieces), .edit = pieces });
                }
            }
            var found: Found = .{
                .standalone = original.standalone,
                .programs = original.programs,
                .selection = original.selection,
                .layout_scope = original.layout_scope,
                .package_entry = original.package_entry,
                .allow_empty = original.allow_empty,
                .program_tests = original.program_tests,
                .testing = original.testing,
                .target = original.target,
            };
            defer found.dep_pins.deinit(io);
            var discard: Io.Writer.Discarding = .init(&.{});
            const cast_probe = if (d.verify_edit == .numeric_cast) probe: {
                // A cast replaces the whole expression, after an optional import insertion.
                const at = d.edit[d.edit.len - 1].start;
                const inserted = if (d.edit.len == 2) d.edit[0].text.len else 0;
                const probe = try a.create(diag.CastProbe);
                probe.* = .{ .at = at + @as(u32, @intCast(inserted)) };
                break :probe probe;
            } else null;
            overlays.items[0].cast_probe = cast_probe;
            r.result = try diagnoseWith(a, io, env, &discard.writer, path, .report, release, &found, overlays.items, false, internals, std_texts, .{ .std_inputs = &inputs });
            io_failure.reset();
        }
        const after = r.result orelse {
            if (d.verify_edit == .none) return error.FixUncheckable;
            before.diags[k].edit = &.{};
            continue;
        };
        var state: std.heap.ArenaAllocator = .init(arena_backing.allocator);
        defer state.deinit();
        const a = state.allocator();
        const edited = fileIn(after.files, d.file) orelse {
            if (d.verify_edit == .none) return error.FixUncheckable;
            before.diags[k].edit = &.{};
            continue;
        };
        // Each error of the first check matches one after the edit at most, and the one
        // the edit fixes none.
        const matched = try a.alloc(bool, before.diags.len);
        @memset(matched, false);
        matched[k] = true;
        var left: std.ArrayList(diag.Diagnostic) = .empty;
        // What a tentative edit is judged by: the first error it leaves, not formatting or a
        // warning. Those are judged only once the code is free of errors (a file that
        // doesn't parse isn't formatted; a body or module with an error gets no warnings),
        // which before the edit it never was, so the edit can't be told from lines it didn't
        // touch. Each still has its own check and fix, and `--fixes` shows it as left.
        var failed: ?diag.Diagnostic = null;
        for (after.diags) |x| {
            var line = x.line;
            var col = x.col;
            // Made by code the edit wrote or rewrote: the edit's, wherever `before` had one.
            var made = false;
            const pieces = try diag.piecesIn(a, d.edit, d.file, x.file);
            if (pieces.len > 0) {
                const was_in = fileIn(before.files, x.file).?;
                const now_in = fileIn(after.files, x.file).?;
                const was = was_in.lineCol(try diag.editedFrom(a, now_in.line_starts[x.line - 1] + x.col - 1, pieces));
                line = was.line;
                col = was.col;
                if (x.cause) |cause| {
                    const from = try diag.editedFrom(a, cause, pieces);
                    for (pieces) |p| {
                        if (p.start <= from and from <= p.end) made = true;
                    }
                }
            }
            const same = !made and for (before.diags, matched) |y, *m| {
                if (!m.* and y.line == line and y.col == col and std.mem.eql(u8, y.file, x.file) and std.mem.eql(u8, y.name, x.name)) {
                    m.* = true;
                    break true;
                }
            } else false;
            if (same) continue;
            if (failed == null and !x.warning and !std.mem.eql(u8, x.name, "format")) failed = x;
            var shown = x;
            if (release) shown.warning = false;
            try left.append(a, shown);
        }
        if (d.verify_edit != .none and failed != null) {
            const original_diag = &before.diags[k];
            original_diag.edit = &.{};
            const why = failed.?;
            const cast_choice = d.verify_edit == .numeric_cast and std.mem.eql(u8, why.name, "cast-choice");
            const module_dot = std.mem.eql(u8, d.name, "module-dot");
            const bad_import = module_dot and std.mem.eql(u8, why.name, "unknown-module");
            const unknown_type = module_dot and std.mem.eql(u8, why.name, "unknown-type");
            const lead = if (cast_choice or bad_import or unknown_type) "" else "the proposed edit still fails: ";
            original_diag.message = try std.fmt.allocPrint(arena, "{s}; {s}{s}", .{ d.message, lead, why.message });
            original_diag.fix = if (bad_import)
                "check the module path, then use its imported name before `::`"
            else if (why.fix) |f|
                try arena.dupe(u8, f)
            else if (unknown_type)
                "choose a type the module defines and write it after the imported module's name and `::`"
            else
                null;
            // The lines a fix ends with `:` to introduce go with it.
            original_diag.detail = if (why.fix != null and !bad_import) if (why.detail) |x| try arena.dupe(u8, x) else null else null;
            continue;
        }
        if (edited.cast_probe) |probe| if (!probe.checked) {
            before.diags[k].edit = &.{};
            continue;
        };
        const report = out orelse continue;
        // A blank line before the first, and after one that leaves errors.
        if (first or apart) try report.writeAll("\n");
        first = false;
        apart = left.items.len > 0;
        try report.print("fix of {s}:{d}:{d} [{s}]: ", .{ d.file, d.line, d.col, d.name });
        if (left.items.len == 0) {
            try report.writeAll("clean\n");
            continue;
        }
        try report.print("{d} error{s}, placed in the edited file\n", .{ left.items.len, if (left.items.len == 1) "" else "s" });
        for (left.items, 0..) |x, i| {
            if (i > 0) try report.writeAll("\n");
            try diag.renderOne(report, x);
        }
    }
}

fn fileIn(files: []const *const diag.Source, name: []const u8) ?*const diag.Source {
    for (files) |f| if (std.mem.eql(u8, f.name, name)) return f;
    return null;
}

/// Whether each file a piece of `d`'s edit names is a file of the package's own: an edit
/// that changes one of a dependency, or one not checked, isn't tried.
fn ownFiles(files: []const *const diag.Source, d: diag.Diagnostic) bool {
    for (d.edit) |p| {
        const f = fileIn(files, p.file orelse continue) orelse return false;
        if (isDep(f)) return false;
    }
    return true;
}

/// `kova check --apply=<codes>` (`apply.zig`) on the package in `path`, or on `std`'s own
/// source where `of_std`: each check is a release build's, which finds every error, and
/// writes the files it finds unformatted, but with `release`, which writes only the edits,
/// as for a file left unformatted on purpose. `internals`: as `diagnose`'s. 0 where the
/// last check found no error, of `codes` or any other, as `kova check` judges one with or
/// without `release`, and no edit left a file with a parse error.
pub fn applyFixes(io: Io, env: *const std.process.Environ.Map, out: *Io.Writer, target: Target, build_target: @import("../target.zig").Target, codes: []const []const u8, release: bool, of_std: bool, std_texts: *const StdTexts, internals: []const []const u8) !u8 {
    var dir = try openPackage(io, target.dir);
    defer dir.close(io);
    const Package = struct {
        io: Io,
        env: *const std.process.Environ.Map,
        out: *Io.Writer,
        target: Target,
        build_target: @import("../target.zig").Target,
        dir: Io.Dir,
        formatting: Formatting,
        of_std: bool,
        std_texts: *const StdTexts,
        internals: []const []const u8,

        /// A check of the files as they are, a release build's where `as_release`, which finds
        /// every error; what it says besides its diagnostics goes to `said`.
        fn diagnosed(p: *@This(), a: Allocator, said: *Io.Writer, found: *Found, formatting: Formatting, as_release: bool) !?Diagnosed {
            if (p.of_std) return diagnoseStd(a, p.io, p.env, p.build_target, said, p.target.dir, formatting, as_release, &.{});
            return diagnose(a, p.io, p.env, said, p.target.dir, formatting, as_release, found, &.{}, false, p.internals, p.std_texts);
        }

        fn newFound(p: *@This()) Found {
            return .{
                .standalone = if (p.target.kind == .standalone) p.target.kind.standalone else null,
                .programs = p.target.programs,
                .layout_scope = p.target.layout_scope,
                .target = p.build_target,
            };
        }

        pub fn check(p: *@This(), a: Allocator) !?apply.Checked {
            // What a check says besides its diagnostics, as the files it formats, is shown
            // only where it checked nothing.
            var said: Io.Writer.Allocating = .init(a);
            var found = p.newFound();
            defer found.dep_pins.deinit(p.io);
            const d = (try p.diagnosed(a, &said.writer, &found, p.formatting, true)) orelse {
                try p.out.writeAll(said.written());
                return null;
            };
            if (!p.of_std) try checkFixes(a, p.io, p.env, null, p.target.dir, true, d, p.internals, p.std_texts, found);
            // An error is what fails `kova check` in this mode: with `--release`, every
            // diagnostic. A development check finds fewer than this one (it writes the types
            // of `let`s, allows `debug_print`, and makes an error in code no test or `main`
            // reaches a warning), so here an error is one a development check of the same
            // files, writing nothing, reports too.
            if (p.formatting == .report) {
                for (d.diags) |*x| x.warning = false;
            } else if (for (d.diags) |x| {
                if (!x.warning) break true;
            } else false) {
                var discard: Io.Writer.Discarding = .init(&.{});
                var dev_found = p.newFound();
                defer dev_found.dep_pins.deinit(p.io);
                const dev = (try p.diagnosed(a, &discard.writer, &dev_found, .off, false)) orelse return null;
                for (d.diags) |*x| x.warning = x.warning or for (dev.diags) |y| {
                    if (!y.warning and y.line == x.line and y.col == x.col and std.mem.eql(u8, y.file, x.file) and std.mem.eql(u8, y.name, x.name)) break false;
                } else true;
            }
            var own: std.ArrayList(*const diag.Source) = .empty;
            var unparsed: std.ArrayList([]const u8) = .empty;
            for (d.files) |f| if (!isDep(f)) {
                try own.append(a, f);
                for (d.unparsed) |u| if (std.mem.eql(u8, u, f.name)) try unparsed.append(a, u);
            };
            return .{ .diags = d.diags, .files = own.items, .unparsed = unparsed.items };
        }

        pub fn write(p: *@This(), a: Allocator, files: []const apply.Written) !void {
            const sources = try a.alloc(NewSource, files.len);
            for (files, sources) |f, *s| s.* = .{ .sub_path = if (p.of_std) f.file["std/".len..] else f.file, .name = f.file, .text = f.text };
            try writeSources(a, p.io, p.dir, p.target.dir, sources);
        }
    };
    var package_check: Package = .{ .io = io, .env = env, .out = out, .target = target, .build_target = build_target, .dir = dir, .formatting = if (release) .report else .write, .of_std = of_std, .std_texts = std_texts, .internals = internals };
    const outcome = (try apply.run(arena_backing.allocator, out, codes, &package_check)) orelse return 1;
    return if (outcome.failed()) 1 else 0;
}

test {
    if (@import("test_options").slow) _ = slow_tests;
}

/// End-to-end tests of a second or more each: `zig build test-slow` runs them, `zig build test`
/// leaves them out (`build.zig`).
const slow_tests = struct {
    test "fix rechecks cannot see declarations added by another edit" {
        const io = std.testing.io;
        var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer state.deinit();
        const a = state.allocator();
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const path = try tmp.dir.realPathFileAlloc(io, ".", a);
        const file = "fixes.kova";
        const text = "pub fn first() String {\n    return only_from_a()\n}\n\npub fn second() String {\n    return other()\n}\n";
        try tmp.dir.writeFile(io, .{ .sub_path = file, .data = text });
        const env: std.process.Environ.Map = .init(a);
        var out: Io.Writer.Allocating = .init(a);
        var found: Found = .{ .standalone = "fixes" };
        const before = (try diagnose(a, io, &env, &out.writer, path, .report, true, &found, &.{}, false, &.{}, &carried_texts)).?;
        const original = found;
        try std.testing.expectEqual(2, before.diags.len);
        const other: u32 = @intCast(std.mem.indexOf(u8, text, "other").?);
        const add: diag.Piece = .{ .start = text.len, .end = text.len, .text = "\nfn only_from_a() String {\n    return \"review\"\n}\n" };
        const use: diag.Piece = .{ .start = other, .end = other + @as(u32, "other".len), .text = "only_from_a" };
        before.diags[0].edit = &.{add};
        before.diags[1].edit = &.{use};

        const combined = try diag.applyEdit(a, text, &.{ add, use });
        found = original;
        const together = (try diagnose(a, io, &env, &out.writer, path, .report, true, &found, &.{.{ .file = file, .text = combined }}, false, &.{}, &carried_texts)).?;
        try std.testing.expectEqual(0, together.diags.len);
        for (0..2) |_| {
            var reports: Io.Writer.Allocating = .init(a);
            try checkFixes(a, io, &env, &reports.writer, path, true, before, &.{}, &carried_texts, original);
            try std.testing.expect(std.mem.indexOf(u8, reports.written(), "fix of fixes.kova:2:12 [unknown-function]: clean\n") != null);
            try std.testing.expect(std.mem.indexOf(u8, reports.written(), "fix of fixes.kova:6:12 [unknown-function]: 1 error, placed in the edited file\n") != null);
            std.mem.swap(diag.Diagnostic, &before.diags[0], &before.diags[1]);
        }
        try std.testing.expectEqualStrings(text, try tmp.dir.readFileAlloc(io, file, a, .unlimited));
    }

    test "an error the first check had counts as left where the edit keeps its cause" {
        const io = std.testing.io;
        var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer state.deinit();
        const a = state.allocator();
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const path = try tmp.dir.realPathFileAlloc(io, ".", a);
        const file = "fixes.kova";
        const text = "fn keep(s: own String) String {\n    return s\n}\n\npub fn twice() usize {\n    let s: String = \"s\".clone()\n    let n: usize = keep(s).len()\n    return n + s.len()\n}\n";
        try tmp.dir.writeFile(io, .{ .sub_path = file, .data = text });
        const env: std.process.Environ.Map = .init(a);
        var out: Io.Writer.Allocating = .init(a);
        var found: Found = .{ .standalone = "fixes" };
        const before = (try diagnose(a, io, &env, &out.writer, path, .report, true, &found, &.{}, false, &.{}, &carried_texts)).?;
        try std.testing.expectEqual(2, before.diags.len);
        try std.testing.expectEqualStrings("own-missing", before.diags[0].name);
        try std.testing.expectEqualStrings("moved", before.diags[1].name);
        // The copy its fix writes clears both; `own s`, which still moves `s`, leaves the
        // `moved` error at the place the first check had it.
        for ([_][]const u8{ "s.clone()", "own s" }, [_][]const u8{ "clean\n", "1 error, placed in the edited file\n" }) |with, want| {
            const at: u32 = @intCast(std.mem.indexOf(u8, text, "keep(s)").? + "keep(".len);
            before.diags[0].edit = &.{.{ .start = at, .end = at + 1, .text = with }};
            var reports: Io.Writer.Allocating = .init(a);
            try checkFixes(a, io, &env, &reports.writer, path, true, before, &.{}, &carried_texts, found);
            const line = try std.fmt.allocPrint(a, "fix of fixes.kova:7:25 [own-missing]: {s}", .{want});
            try std.testing.expect(std.mem.indexOf(u8, reports.written(), line) != null);
        }
    }
};
