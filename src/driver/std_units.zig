//! Embed std sources and load the modules reached by a build.

const std = @import("std");
const C = @import("../checked.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const diag = @import("../diag.zig");
const parser = @import("../parser.zig");
const checker = @import("../checker.zig");
const std_reach = @import("../std_reach.zig");
const std_index = @import("../std_index.zig");
const format = @import("../format.zig");
const ast = @import("../ast.zig");
const c_header = @import("../c_header_table.zig");
const std_c = @import("../std_c.zig");
const std_c_tables = @import("../std_c_tables.zig");
const c_wire = @import("../c_header_wire.zig");
const Target = @import("../target.zig").Target;
const io_failure = @import("../io_failure.zig");
const run = @import("../main.zig").run;
const lexer = @import("../lexer.zig");
const cNames = lexer.cNames;
const importsC = @import("c_build.zig").importsC;
const Found = @import("diagnose.zig").Found;
const diagnose = @import("diagnose.zig").diagnose;

/// `std`'s own source, which `kova` carries and checks after a build's own files, the modules
/// it reaches (see `StdUnits`; src/design/build.md, Implementation): every `.kova` file under
/// `lib/std`, which `build.zig` lists, with its module, a directory: `std/testing/testing.kova`
/// is in `std::testing`.
pub const std_files = files: {
    @setEvalBranchQuota(100_000);
    const names = @import("std_files").names;
    var files: [names.len]struct { name: []const u8, text: []const u8, module: []const u8 } = undefined;
    for (names, &files) |n, *f| {
        const name = "std/" ++ n;
        var module: []const u8 = "";
        var parts = std.mem.splitScalar(u8, name[0..std.mem.lastIndexOfScalar(u8, name, '/').?], '/');
        while (parts.next()) |p| module = module ++ (if (module.len == 0) "" else "::") ++ p;
        f.* = .{ .name = name, .text = @embedFile(name), .module = module };
    }
    break :files files;
};

/// The text of each of `std_files`, in its order: what `kova` carries, or what `--std=<dir>`
/// reads (`readStd`).
pub const StdTexts = [std_files.len][]const u8;

pub const carried_texts: StdTexts = texts: {
    var texts: StdTexts = undefined;
    for (std_files, &texts) |f, *t| t.* = f.text;
    break :texts texts;
};

/// The modules of `std`'s source, each once, in `std_files`' order: the names a file may
/// import, whether a build reaches the module or not.
pub const std_modules = modules: {
    @setEvalBranchQuota(100_000);
    var paths: []const []const u8 = &.{};
    for (std_files) |f| {
        const known = for (paths) |p| {
            if (std.mem.eql(u8, p, f.module)) break true;
        } else false;
        if (!known) paths = paths ++ .{f.module};
    }
    const fixed = paths[0..paths.len].*;
    break :modules &fixed;
};

/// Index the std files in source order, using the same reach parts as a build.
pub fn makeIndex(arena: Allocator, texts: *const StdTexts) ![std_files.len]?std_index.Entry {
    const previous = parser.collect_identifiers;
    parser.collect_identifiers = true;
    defer parser.collect_identifiers = previous;
    var files: [std_files.len]?ast.File = undefined;
    for (std_files, texts, &files) |f, text, *file| file.* = try std_index.parseStdFile(arena, f.name, text);
    // Only a use of a function that can wait can wake a part.
    var waiting: std.StringHashMapUnmanaged(void) = .empty;
    for (files, std_files) |file, f| {
        // Without all parts, no file can be indexed.
        const tree = file orelse return @splat(null);
        const own: u32 = @intCast(StdUnits.stdModule(f.module).?);
        for ((try std_reach.partsOf(arena, tree, std_modules, own)).parts) |p| {
            if (p.entry == null) try waiting.put(arena, p.name, {});
        }
    }
    var out: [std_files.len]?std_index.Entry = undefined;
    for (files, &out) |file, *entry| entry.* = try std_index.indexFile(arena, file.?, &waiting);
    return out;
}

fn stdSource(arena: Allocator, k: usize, text: []const u8, internals: []const []const u8) !diag.Source {
    const f = std_files[k];
    var src = try diag.Source.init(arena, f.name, text);
    src.in_std = true;
    src.root = false;
    src.module = f.module;
    src.own_lines = ownLines(internals, f.module);
    return src;
}

fn ownLines(internals: []const []const u8, module: []const u8) bool {
    for (internals) |m| if (std.mem.eql(u8, m, module)) return true;
    return false;
}

const image_file = @import("../std_prefix_image.zig");

/// What a command may map std's declarations from, set once by the command
/// line: the image installed beside the compiler, and the machine cache
/// (off with `--no-cache` or `KOVA_CACHE=0`). Unit tests use neither unless
/// they set them.
pub var images: struct { installed: bool = false, cache: bool = false } = .{};
var installed: ?image_file.Installed = null;
var installed_read = false;

/// A set of independent checks with the same std text and visibility shares
/// the library produced in memory, which is immutable; reach, C headers,
/// diagnostics, types and instances belong to one check.
pub const StdInputs = struct {
    arena: Allocator,
    prefix: ?checker.StdPrefix = null,
};

/// `std` for one check. A package's check sees it only as the closed library (`closed`,
/// `checkingInput`), whose link edges give the modules the build reaches. The producer, a
/// check of `std` itself, `kova doc` and the code pack's writer parse its files instead,
/// each the first time it is needed: the modules a build reaches (`reached`) or all of them
/// (`every`). A file that imports `c` gets its module's `c.h`, a `Header` of this check's
/// over the C `StdC` read once.
pub const StdUnits = struct {
    inputs: ?*StdInputs = null,
    /// Where `closed` found the library's rows: the result dump names it.
    origin: enum { image, cached, memory } = .memory,
    parsed: [std_files.len]?checker.Unit = @splat(null),
    /// What reads a `c.h` of `std`; null where none is read, as in a unit test of the reach,
    /// whose `import c` then binds nothing.
    c: ?*StdC = null,
    /// Each module's `c.h` in this check, by its index in `std_modules`.
    headers: [std_modules.len]?*C.Header = @splat(null),
    /// The modules `reached` found, by index in `std_modules`.
    reach: [std_modules.len]bool = @splat(false),
    /// Each file of a module reached, as the reach reads it (`std_reach.zig`).
    parts: [std_files.len]?std_reach.Parts = @splat(null),
    // During the first walk, decode link edges fallibly before binding C.
    reading: ?*@import("../checker/std_prefix_rows.zig").Reader = null,
    link: ?@import("../checked.zig").Frozen(std_reach.Parts) = null,
    /// The modules whose files name their own lines in panics (`diag.Source.own_lines`).
    internals: []const []const u8 = &.{},
    /// Whether a file of the text `kova` carries leaves its function bodies unread until a
    /// check needs one (`std_index.zig`); `every` reads them all.
    lazy: bool = true,
    /// The index of a text other than the one carried, made for it.
    index: ?*const [std_files.len]?std_index.Entry = null,

    pub fn unit(s: *StdUnits, arena: Allocator, diags: *diag.List, k: usize) !checker.Unit {
        if (s.parsed[k]) |u| return u;
        const f = std_files[k];
        const text = if (s.c) |c| c.texts[k] else f.text;
        const src = try arena.create(diag.Source);
        src.* = try stdSource(arena, k, text, s.internals);
        // The index built in is of the text carried, which an edit or `--std=<dir>` replaces.
        const entry = if (!s.lazy) null else if (s.index) |index| index[k] else if (text.ptr == f.text.ptr) try std_index.carried(arena, k) else null;
        var u: checker.Unit = .{ .src = src, .file = if (entry) |e| try parser.parseStdSkipping(arena, src, e, diags) else try parser.parseStd(arena, src, diags) };
        const m = stdModule(f.module).?;
        if (s.c != null and importsC(u.file)) u.c = try s.header(arena, m);
        s.parsed[k] = u;
        return u;
    }

    /// This check's `c.h` of the module `std_modules[m]`, made the first time a file of it
    /// needs it.
    fn header(s: *StdUnits, arena: Allocator, m: usize) !*C.Header {
        if (s.headers[m]) |h| return h;
        const h = try arena.create(C.Header);
        h.* = (try s.c.?.read(arena, m)).fresh();
        s.headers[m] = h;
        return h;
    }

    /// Every file of `std`, in `std_files`' order.
    pub fn every(s: *StdUnits, arena: Allocator, diags: *diag.List) ![]checker.Unit {
        s.lazy = false;
        const units = try arena.alloc(checker.Unit, std_files.len);
        for (units, 0..) |*u, k| u.* = try s.unit(arena, diags, k);
        return units;
    }

    fn loadImage(s: *StdUnits, a: Allocator, diags: *diag.List, own: []const checker.Unit, image: *const image_file.Installed) !checker.StdPrefix {
        const tables = @import("../checker/tables.zig");
        const rows = @import("../checker/std_prefix_rows.zig");
        const c = s.c.?;
        const reader = try a.create(rows.Reader);
        reader.* = try rows.Reader.open(a, image.sections, std_files.len);
        // Only selected modules can contribute a C call. Keep all file
        // ordinals, but do not load an unrelated module's C table.
        // Link edges contain no references to checker or C rows.
        s.reading = reader;
        try s.demand(a, diags, own);
        s.reading = null;
        const files = try a.alloc(tables.FileScope, std_files.len);
        const modules = try a.create(tables.Modules);
        modules.* = try .of(a, std_modules, &.{}, .{});
        var hashes: @import("../std_artifact.zig").HeaderHashes = @splat(null);
        for (files, std_files, 0..) |*file, f, i| {
            const scope = try reader.scope(i);
            const text = c.texts[i];
            if (scope.imports.len != modules.paths.len or scope.binds.len != modules.paths.len or
                scope.line_starts.len == 0 or scope.line_starts[0] != 0 or scope.line_starts[scope.line_starts.len - 1] > text.len) return error.BadImage;
            const src = try a.create(diag.Source);
            src.* = .{ .name = f.name, .text = text, .module = f.module, .root = false, .in_std = true, .line_starts = scope.line_starts, .own_lines = ownLines(s.internals, f.module) };
            file.* = .{ .src = src, .is_test_file = false, .bad_imports = &.{}, .modules = modules, .imports = scope.imports, .binds = scope.binds, .c_import = scope.c_import, .last_import = scope.last_import };
            if (scope.c_import != null and s.reach[stdModule(f.module).?]) {
                const index = std_c.moduleOf(f.name) orelse return error.BadImage;
                const h = try s.header(a, stdModule(f.module).?);
                if (h.table == null or h.table.?.errors.len != 0) return error.BadImage;
                if (hashes[index] == null) hashes[index] = try @import("../checker/fingerprints.zig").headerFingerprint(&h.table.?);
                file.c = h;
            }
        }
        if (!image.matchesHeaders(&hashes)) return error.BadImage;
        const p = try reader.bind(files, c.target);
        if (!image.matchesHeaders(&p.table.leaves.?.headers)) return error.BadImage;
        // Retain the bound, immutable tables, not a pointer into this job.
        const inputs = try a.create(Producer);
        inputs.* = .{ .c = c.*, .internals = s.internals };
        reader.recovery = .{ .context = inputs, .rebuild = rebuild };
        return p;
    }

    const Producer = struct { c: StdC, internals: []const []const u8 };

    fn rebuild(context: *anyopaque, a: Allocator) !image_file.Sections {
        const inputs: *Producer = @ptrCast(@alignCast(context));
        var diags: diag.List = .{ .arena = a };
        const p = try produce(a, &inputs.c, inputs.internals, &diags) orelse return error.InvalidEmbeddedStd;
        return @import("../checker/std_prefix_rows.zig").encode(a, p);
    }

    /// Make a prefix only from the library's text. The producer's pending
    /// bodies are read independently, including each body's C literals. Null
    /// where the library (`--std`) has an error, reported to `diags`.
    fn prepare(s: *StdUnits, arena: Allocator, diags: *diag.List) !?checker.StdPrefix {
        const c = s.c.?;
        if (s.inputs) |inputs| if (inputs.prefix) |p| {
            if (p.table.list.target.eql(c.target)) return p;
        };
        const a = if (s.inputs) |inputs| inputs.arena else arena;
        var reader: StdC = .{ .io = c.io, .env = c.env, .target = c.target, .texts = c.texts };
        var found: diag.List = .{ .arena = a };
        const prefix = try produce(a, &reader, s.internals, &found) orelse {
            // Only what stops a check: a check of the library itself reports the rest.
            for (found.items.items) |d| if (!d.warning) try diags.items.append(diags.arena, d);
            return null;
        };
        if (s.inputs) |inputs| inputs.prefix = prefix;
        return prefix;
    }

    fn produce(a: Allocator, c: *StdC, internals: []const []const u8, diags: *diag.List) !?checker.StdPrefix {
        var producer: StdUnits = .{ .c = c, .internals = internals };
        // The producer reads only the bodies the library's declarations need,
        // of a `--std` as of the text carried.
        if (!std.meta.eql(c.texts.*, carried_texts)) {
            const index = try a.create([std_files.len]?std_index.Entry);
            index.* = try makeIndex(a, c.texts);
            producer.index = index;
        }
        const units = try a.alloc(checker.Unit, std_files.len);
        for (units, 0..) |*u, k| u.* = try producer.unit(a, diags, k);
        if (checker.hasError(diags.items.items)) return null;
        // A body that reports to its whole file, as a habit's repair does, leaves
        // the library without an index, and its bodies' C uses can't be told apart.
        if (producer.index) |index| if (for (index) |e| {
            if (e != null) break false;
        } else true) for (units) |u| if (!std_index.plain(u.file)) {
            try diags.add(u.src, 0, "std-not-closed", "a package can't be checked against this `std`: this file has code a check of `std` itself reports", "check `std` itself, `kova check --std=<dir> <dir>`, and fix what it reports");
            return null;
        };
        const prefix = try checker.prepareStd(a, units, std_modules, c.target, diags);
        if (prefix == null and !checker.hasError(diags.items.items)) return error.InvalidEmbeddedStd;
        return prefix;
    }

    /// The package's check sees `std` only as the closed library. The reach
    /// walk selects link inputs and the bodies for a complete retry, never
    /// declarations or imports; a retry keeps the same immutable rows. Without
    /// a library (a `--std` with an error, now in `diags`), `options.std_prefix`
    /// stays null and nothing is to be checked.
    pub fn checkingInput(s: *StdUnits, arena: Allocator, diags: *diag.List, files: []const checker.Unit, options: *checker.CheckOptions) !void {
        if (options.std_prefix == null) options.std_prefix = try s.closed(arena, diags, files) orelse return;
        s.link = options.std_prefix.?.link;
        var link: std.ArrayList([]const u8) = .empty;
        if (options.emit or options.purpose == .complete) {
            if (!s.reach[stdModule("std").?]) try s.demand(arena, diags, files);
            for (std_modules, s.reach) |path, live| if (live) try link.append(arena, path);
        }
        options.std_link = link.items;
    }

    /// The closed library: from the shipped image when it applies, else from
    /// the machine cache's, produced into it first on a miss, else produced
    /// in memory. Every path validates the image it maps the same way.
    fn closed(s: *StdUnits, arena: Allocator, diags: *diag.List, files: []const checker.Unit) !?checker.StdPrefix {
        const c = s.c.?;
        const v: image_file.Variant = .{ .target = c.target, .texts = if (std.meta.eql(c.texts.*, carried_texts)) null else c.texts[0..], .internals = s.internals };
        // The installed image is the host's, of the carried library, without internals.
        if (images.installed and v.texts == null and v.internals.len == 0 and c.target.eql(@import("../host/target.zig").target) and
            !c.env.contains("KOVA_INTERNAL_NO_STD_PREFIX_IMAGE"))
        {
            if (!installed_read) installed = image_file.Installed.open(arena, c.io);
            installed_read = true;
            if (installed) |*image| if (try s.tryImage(arena, diags, files, image)) |p| {
                s.origin = .image;
                return p;
            };
        }
        // A library the installed image doesn't cover (another target,
        // `--std`, `--internals`, a damaged install) is produced once into the
        // machine cache and mapped from there.
        if (!images.cache) return s.prepare(arena, diags);
        const file = try image_file.Cached.of(arena, c.io, c.env, v) orelse return s.prepare(arena, diags);
        if (try s.mapped(arena, diags, files, file.path, v)) |p| {
            file.touch(c.io);
            return p;
        }
        const made = try s.prepare(arena, diags) orelse return null;
        // The writer of the shipped image; a reader maps the file only once it is whole.
        const bytes = try image_file.encode(arena, v, &made.table.leaves.?.headers, try @import("../checker/std_prefix_rows.zig").encode(arena, made));
        @import("../std_artifact.zig").install(c.io, file.path, bytes) catch return made;
        file.sweep(c.io);
        return try s.mapped(arena, diags, files, file.path, v) orelse made;
    }

    fn mapped(s: *StdUnits, arena: Allocator, diags: *diag.List, files: []const checker.Unit, path: []const u8, v: image_file.Variant) !?checker.StdPrefix {
        const image = try arena.create(image_file.Installed);
        // Mapped for the rest of the process: rows are read on demand.
        image.* = image_file.Installed.openPath(s.c.?.io, path, v) orelse return null;
        const p = try s.tryImage(arena, diags, files, image) orelse return null;
        s.origin = .cached;
        return p;
    }

    fn tryImage(s: *StdUnits, arena: Allocator, diags: *diag.List, files: []const checker.Unit, image: *const image_file.Installed) !?checker.StdPrefix {
        // A miss must leave no partial reach or decoded rows behind.
        var candidate = s.*;
        const p = candidate.loadImage(arena, diags, files, image) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null;
        s.* = candidate;
        return p;
    }

    fn demand(s: *StdUnits, arena: Allocator, diags: *diag.List, files: []const checker.Unit) !void {
        var queue: std.ArrayList([]const u8) = .empty;
        try queue.append(arena, "std");
        for (files) |u| for (u.file.imports) |imp| try queue.append(arena, imp.path);
        for (files) |u| for (u.file.qualified) |q| if (std.mem.startsWith(u8, q.module, "std::")) try queue.append(arena, q.module);
        // The functions of the vectors and masks, which a file uses with no import.
        for (files) |u| if (u.file.names_lanes) try queue.append(arena, @import("../checker/types.zig").vectors_path);
        try s.walk(arena, diags, &queue, files);
    }

    /// The files of `std`'s root and of each module of it `files` name, by an import or in
    /// full (`std::serde::Serialize`), and those the parts of them the build uses name, at any
    /// depth, in `std_files`' order, without the parts it can't use (`std_reach.zig`): what
    /// the build reaches.
    pub fn reached(s: *StdUnits, arena: Allocator, diags: *diag.List, files: []const checker.Unit) ![]checker.Unit {
        try s.demand(arena, diags, files);
        var units: std.ArrayList(checker.Unit) = .empty;
        for (std_files, 0..) |f, k| if (s.reach[stdModule(f.module).?]) {
            var u = try s.unit(arena, diags, k);
            u.file = try std_reach.filtered(arena, u.file, s.parts[k].?, &s.reach, std_modules);
            try units.append(arena, u);
        };
        return units.items;
    }

    /// Marks in `reach` each module of `std` `queue` names and those the parts of their files
    /// that `own`, the build's files, uses name, at any depth (`std_reach.zig`).
    fn walk(s: *StdUnits, arena: Allocator, diags: *diag.List, queue: *std.ArrayList([]const u8), own: []const checker.Unit) !void {
        var modules_of: [std_files.len]u32 = undefined;
        for (std_files, &modules_of) |f, *m| m.* = @intCast(stdModule(f.module).?);
        const build: std_reach.Build = .{ .reach = &s.reach, .units = &s.parsed, .parts = &s.parts, .modules_of = &modules_of, .own = own };
        var woke = true;
        while (woke) {
            while (queue.pop()) |path| {
                const m = stdModule(path) orelse continue;
                if (s.reach[m]) continue;
                s.reach[m] = true;
                for (std_files, 0..) |f, k| if (std.mem.eql(u8, f.module, path)) {
                    const parts = if (s.reading) |reader| try reader.parts(k) else if (s.link) |link| std_reach.Parts{
                        .always = link.get(k).always,
                        .parts = try arena.dupe(std_reach.Part, link.get(k).parts),
                        .order = &.{},
                        .first = &.{},
                    } else try std_reach.partsOf(arena, (try s.unit(arena, diags, k)).file, std_modules, @intCast(m));
                    s.parts[k] = parts;
                    for (parts.always) |n| try queue.append(arena, std_modules[n]);
                };
            }
            // A part waits until what it needs is reached, or its name written, which
            // reaching more, or a part that wakes, may do.
            woke = false;
            for (&s.parts, std_files) |*file, f| if (file.*) |parts| for (parts.parts) |*p| if (!p.live and build.live(p.*, f.module)) {
                p.live = true;
                woke = true;
                for (p.names) |n| try queue.append(arena, std_modules[n]);
            };
        }
    }

    /// The index in `std_modules` of the module whose path is `path`, null where `std`'s source
    /// has no such module.
    pub fn stdModule(path: []const u8) ?usize {
        for (std_modules, 0..) |p, m| if (std.mem.eql(u8, p, path)) return m;
        return null;
    }
};

/// The installed image: the host's closed library, by the writer the
/// machine cache uses.
pub fn writePrefixImage(a: Allocator, io: Io, env: *const std.process.Environ.Map, args: []const [:0]const u8) !u8 {
    if (args.len != 1) return 2;
    var c: StdC = .{ .io = io, .env = env, .target = @import("../host/target.zig").target };
    var all: StdUnits = .{ .c = &c };
    var diags: diag.List = .{ .arena = a };
    const prefix = try all.prepare(a, &diags) orelse return error.InvalidEmbeddedStd;
    const artifact = @import("../std_artifact.zig");
    const bytes = try image_file.encode(a, .{ .target = c.target }, &prefix.table.leaves.?.headers, try @import("../checker/std_prefix_rows.zig").encode(a, prefix));
    try artifact.install(io, args[0], bytes);
    return 0;
}

/// Whether `diags` holds an error in `std`'s own source, which a change to it in progress has.
pub fn stdError(diags: []const diag.Diagnostic) bool {
    for (diags) |d| if (!d.warning and inStd(d)) return true;
    return false;
}

/// Whether a function or test of the build's own files, not `std`'s, has a `#c(…)` mark.
pub fn ownMarks(units: []const checker.Unit) bool {
    for (units) |u| if (!u.src.in_std) for (u.file.decls) |decl| switch (decl) {
        .func => |f| if (ast.CCallMark.of(f.marks) != null) return true,
        .@"test" => |t| if (ast.CCallMark.of(t.marks) != null) return true,
        else => {},
    };
    return false;
}

/// Whether `d` is a `#c` mark's on a function or test that reaches no C (`c_reach.zig`),
/// whose fix removes it: not a missing mark's.
pub fn markReach(d: diag.Diagnostic) bool {
    return std.mem.eql(u8, d.name, "c-call-mark") and d.edit.len != 0;
}

/// Whether `d` is in a file of `std`'s own source.
pub fn inStd(d: diag.Diagnostic) bool {
    for (std_files) |f| if (std.mem.eql(u8, f.name, d.file)) return true;
    return false;
}

/// `std`'s `c.h`s, each read once in a build however many checks it makes: a check gets a
/// `Header` of its own over it (`StdUnits.header`). Each is read from the text `kova` holds,
/// so a check needs no cache: only a build whose C calls `std`'s does (`stdCMissing`), which
/// writes the tree the header is named in (`std_c.dir`) before it compiles the side file.
pub const StdC = struct {
    io: Io,
    env: *const std.process.Environ.Map,
    /// What the check is for.
    target: Target,
    /// `std`'s source, which `StdUnits` parses too.
    texts: *const StdTexts = &carried_texts,
    /// Each module's `c.h` as read, by its index in `std_modules`; never given to a check.
    read_once: [std_modules.len]?C.Header = @splat(null),

    /// The `c.h` of the module `std_modules[m]`, read the first time a check needs it, with
    /// the names after `c::` in all its files.
    fn read(s: *StdC, arena: Allocator, m: usize) !*const C.Header {
        if (s.read_once[m]) |*h| return h;
        const rel = try std.mem.replaceOwned(u8, arena, std_modules[m]["std::".len..], "::", "/");
        const shown = try std.fmt.allocPrint(arena, "std/{s}/c.h", .{rel});
        // Where the tree puts it; with no cache, where no build compiles it.
        const path = if (try std_c.treePath(arena, s.env, std_c.moduleOf(shown).?)) |root| try std.fs.path.join(arena, &.{ root, rel, "c.h" }) else shown;
        s.read_once[m] = .{
            .prefix = "std",
            .path = path,
            .shown = shown,
            .table = try s.table(arena, m, shown, path),
        };
        return &s.read_once[m].?;
    }

    /// The table of `std`'s `c.h` shown as `shown`, at `path`: read for the target alone,
    /// never with this machine's headers, `CPATH` or SDK (`std_c_tables.zig` says why that is
    /// sound), so it is the same on every machine. Embedded for the text `kova` carries and the
    /// targets it makes code for; else (`--std`, whose `c::` names may differ, or a check for
    /// another target) read here the same way.
    fn table(s: *const StdC, arena: Allocator, m: usize, shown: []const u8, path: []const u8) !c_header.Table {
        const text = std_c.text(shown["std/".len..]);
        // Callers can copy the array. Compare the slices (pointer and length), not
        // the array's address or the contents a `--std` directory happens to hold.
        if (std.meta.eql(s.texts.*, carried_texts)) if (try std_c_tables.lookup(arena, s.target, shown, text)) |bytes| {
            return c_wire.readTable(arena, std.fs.path.dirname(path).?, bytes, s.target);
        };
        var names: std.ArrayList([]const u8) = .empty;
        for (std_files, s.texts) |f, t| if (std.mem.eql(u8, f.module, std_modules[m])) try cNames(arena, t, &names);
        return std_c_tables.read(arena, s.io, s.target, path, text, names.items);
    }
};

test "std's C tables are embedded for each code target, as read for the target alone, and rebase to the module's tree" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    // This machine's headers and an invalid source epoch change nothing.
    var env: std.process.Environ.Map = .init(arena);
    try env.put("CPATH", "/not-installed");
    try env.put("C_INCLUDE_PATH", "/other");
    try env.put("SOURCE_DATE_EPOCH", "bad");
    var texts = carried_texts;
    var reader: StdC = .{ .io = std.testing.io, .env = &env, .target = .x86_64_linux, .texts = &texts };
    for (std_c.modules) |dir| {
        const shown = try std.fmt.allocPrint(arena, "std/{s}/c.h", .{dir});
        const root = try std.fmt.allocPrint(arena, "/cache/std/{s}", .{dir});
        const path = try std.fmt.allocPrint(arena, "{s}/c.h", .{root});
        const text = std_c.text(shown["std/".len..]);
        const m = StdUnits.stdModule(try std.mem.replaceOwned(u8, arena, shown[0 .. shown.len - "/c.h".len], "/", "::")).?;
        var names: std.ArrayList([]const u8) = .empty;
        for (std_files) |f| if (std.mem.eql(u8, f.module, std_modules[m])) try cNames(arena, f.text, &names);
        for (Target.all) |t| {
            reader.target = t;
            const embedded = try std_c_tables.lookup(arena, t, shown, text);
            try std.testing.expectEqual(t.codegen(), embedded != null);
            const fresh = try std_c_tables.read(arena, std.testing.io, t, path, text, names.items);
            try std.testing.expectEqual(0, fresh.errors.len);
            const loaded = try reader.table(arena, m, shown, path);
            const b = try c_wire.writeTable(arena, root, &fresh);
            try std.testing.expectEqualSlices(u8, b, try c_wire.writeTable(arena, root, &loaded));
            if (embedded) |e| try std.testing.expectEqualSlices(u8, b, e);
            const at = loaded.functions.values()[0].at;
            try std.testing.expectEqualStrings(path, at.file);
            try std.testing.expectEqualStrings(shown, try c_header.shownFile(arena, path, shown, at.file));
            try std.testing.expectEqual(fresh.functions.values()[0].at.line, at.line);
        }
    }
    // Text other than the carried: read, the same way.
    reader.target = .x86_64_linux;
    try std.testing.expect(try std_c_tables.lookup(arena, reader.target, "std/math/c.h", "") == null);
    texts[0] = try arena.dupe(u8, texts[0]);
    const math = StdUnits.stdModule("std::math").?;
    const again = try reader.table(arena, math, "std/math/c.h", "/cache/std/math/c.h");
    try std.testing.expectEqual(0, again.errors.len);
    try std.testing.expectEqualSlices(u8, (try std_c_tables.lookup(arena, reader.target, "std/math/c.h", std_c.text("math/c.h"))).?, try c_wire.writeTable(arena, "/cache/std/math", &again));
}

/// A test's `StdUnits` that reads `std`'s `c.h`, written to the cache `env` names.
fn testStdUnits(arena: Allocator, tmp: std.testing.TmpDir) !StdUnits {
    const env = try arena.create(std.process.Environ.Map);
    env.* = .init(arena);
    try env.put("XDG_CACHE_HOME", try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena));
    const c = try arena.create(StdC);
    c.* = .{ .io = std.testing.io, .env = env, .target = @import("../host/target.zig").target };
    return .{ .c = c };
}

test "two packages in either order share read-only library templates and synthetic slots" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const pages = std.heap.page_allocator;
    const bytes = try pages.alloc(u8, 192 * 1024 * 1024);
    defer pages.free(bytes);
    var storage = std.heap.FixedBufferAllocator.init(bytes);
    var producer = try testStdUnits(storage.allocator(), tmp);
    var none: diag.List = .{ .arena = storage.allocator() };
    const prefix = (try producer.prepare(storage.allocator(), &none)).?;
    // host: trap even a temporary write through a nested slice of the prefix.
    const protect = std.c.mprotect;
    try std.testing.expectEqual(0, protect(@ptrCast(@alignCast(bytes.ptr)), bytes.len, .{ .READ = true }));
    defer std.debug.assert(protect(@ptrCast(@alignCast(bytes.ptr)), bytes.len, .{ .READ = true, .WRITE = true }) == 0);
    try @import("../checker/world_tests.zig").edits(a, prefix);
    var baseline: ?[]const @import("../checked.zig").Function = null;
    var keys: []const @import("../checker/fingerprints.zig").Body = &.{};
    // main is the first package function in both. Reader and get also name
    // library declarations; the second file needs its own twin and slots.
    const programs = [_][]const u8{
        "fn main() {}\n",
        \\import std
        \\import std::json
        \\import std::serde
        \\fn main() {
        \\    var users = List<User>.new()
        \\    users->push(User{ .. })
        \\    users->sort_by(fn(a: User, b: User) bool { return a.id < b.id })
        \\    if json::serialize(users).error != null { panic("bad result") }
        \\    let f = max
        \\    f()
        \\    var x = Reader{ .. }
        \\    x->get().* += 1
        \\    let y: Reader = x + x
        \\    if total(x, y) != 9 { panic("bad total: ${std::IoError.Other}") }
        \\}
        \\struct User implements std::Cleanup, serde::Serialize { id: u32 = 7 #key("id") }
        \\fn (_: mut User)->cleanup() {}
        \\pub fn max() {}
        \\pub interface Sink extends std::Writer {}
        \\interface Counted { fn (r: Self).size() u32 }
        \\interface Sized extends Counted {}
        \\const START: u32 = 2
        \\type Amount = u32
        \\struct Reader implements Sized { n: Amount = START }
        \\#also_mut
        \\fn (r: Reader).get() u32 in r { return r.n }
        \\fn (r: Reader).size() u32 { return r.get() }
        \\fn (a: Reader) + (b: Reader) Reader { return Reader{ n: a.n + b.n } }
        \\fn total<T: Sized>(a: T, b: T) u32 { return a.size() + b.size() }
        \\
    };
    // Only a test reaches C, through a library function taken as a value.
    const test_src = try diag.Source.init(a, "probe.test.kova",
        \\import std::math
        \\struct Phase { angle: f64 = math::PI }
        \\test "sine" {
        \\    let sine: fn(f64) f64 = math::sin
        \\    let phase = Phase{ .. }
        \\    if sine(phase.angle) > 1.0 { panic("bad sine") }
        \\}
        \\
    );
    var counts: [2]?usize = @splat(null);
    for ([_]?usize{ 0, 1, null, 1, 0 }) |attempt| {
        const which = attempt orelse {
            // A diagnostic retry between builds has its own layout and blame.
            var errors: diag.List = .{ .arena = a };
            const big = try diag.Source.init(a, "big.kova", "pub struct Big { items: [1125899906842624]u8 }\n");
            const file = try parser.parse(a, &big, &errors);
            _ = try checker.check(a, &.{.{ .src = &big, .file = file }}, std_modules, &errors, .{ .purpose = .errors, .require_std = true, .std_prefix = prefix }, "probe");
            try std.testing.expectEqual(1, errors.items.items.len);
            try std.testing.expectEqualStrings("type-too-big", errors.items.items[0].name);
            try std.testing.expectEqualStrings(big.name, errors.items.items[0].file);

            // Even without a caller, the mark has the same verdict before
            // and after a diagnostic retry. The library callee is not unknown.
            const marks = try diag.Source.init(a, "marks.kova",
                \\import std::ascii
                \\#c(never_blocks)
                \\pub fn digit(b: u8) bool { return ascii::is_digit(b) }
                \\
            );
            for ([_]checker.Purpose{ .fast, .errors, .complete }) |purpose| {
                errors.items.clearRetainingCapacity();
                var retry = try testStdUnits(a, tmp);
                var opts: checker.CheckOptions = .{ .purpose = purpose, .require_std = true, .std_prefix = prefix };
                const input: []const checker.Unit = &.{.{ .src = &marks, .file = try parser.parse(a, &marks, &errors) }};
                try retry.checkingInput(a, &errors, input, &opts);
                _ = try checker.check(a, input, std_modules, &errors, opts, "probe");
                try std.testing.expectEqual(1, errors.items.items.len);
                try std.testing.expectEqualStrings("c-call-mark", errors.items.items[0].name);
            }
            continue;
        };
        var diags: diag.List = .{ .arena = a };
        const src = try diag.Source.init(a, "main.kova", programs[which]);
        var typed: checker.Typed = .{ .arena = a };
        const unit: checker.Unit = .{ .src = &src, .file = try parser.parse(a, &src, &diags), .typed = &typed };
        var all = try testStdUnits(a, tmp);
        var opts: checker.CheckOptions = .{ .purpose = .fast, .require_std = true, .emit = true, .export_facts = true, .std_prefix = prefix };
        const own = [_]checker.Unit{ unit, .{ .src = &test_src, .file = try parser.parse(a, &test_src, &diags) } };
        const input = own[0 .. 1 + which];
        try all.checkingInput(a, &diags, input, &opts);
        const hashes = @import("../result_hashes.zig");
        var dump: hashes.State = .{ .a = a, .dumping = true };
        hashes.active = &dump;
        defer hashes.active = null;
        const module = try checker.check(a, input, std_modules, &diags, opts, "probe");
        for (diags.items.items) |d| std.debug.print("{s}:{d}: {s}\n", .{ d.file, d.line, d.message });
        try std.testing.expectEqual(0, diags.items.items.len);
        const main_id = module.?.main.?;
        try std.testing.expectEqual(which, module.?.tests.len);
        try std.testing.expectEqual(which, module.?.c_headers.len);
        if (which == 0) {
            try std.testing.expectEqual(0, module.?.libraryFunctions().len);
        } else {
            // Formatting needs this body only during specialization, after call reach.
            const io_error = prefix.table.list.std_decls.get("std::IoError").?;
            const formatter = module.?.functionAt(module.?.typeAt(io_error).format.?);
            try std.testing.expect(formatter.reached and formatter.body.stmts.len != 0);
            const names = module.?.c_headers[0].names;
            try std.testing.expectEqual(1, names.len);
            try std.testing.expectEqualStrings("kova_math_sin", names[0]);
        }
        const n = module.?.functionCount();
        try std.testing.expectEqual(counts[which] orelse n, n);
        counts[which] = n;
        try std.testing.expectEqualStrings("-\tmain.kova\tmain", dump.keys.?.body(main_id).label orelse "");
        const lib = try a.alloc(@import("../checked.zig").Function, main_id);
        for (lib, 0..) |*f, i| f.* = module.?.functionAt(i).*;
        try std.testing.expect(lib.len > 0);
        for (lib) |f| if (std.mem.eql(u8, f.name, "run_program")) try std.testing.expect(!f.reached);
        const bodies = try a.alloc(@import("../checker/fingerprints.zig").Body, main_id);
        for (bodies, 0..) |*b, i| b.* = dump.keys.?.body(i).*;
        if (baseline) |before| {
            try std.testing.expectEqual(which, typed.entries.items.len);
            if (which != 0) try std.testing.expectEqualStrings("fn()", typed.entries.items[0].type);
            try std.testing.expectEqual(before.len, lib.len);
            for (keys, bodies) |x, y| try std.testing.expectEqual(x.key, y.key);
            for (before, lib) |x, y| {
                // Dispatch and constraint slots need not have a link identity.
                try std.testing.expectEqualStrings(x.identity orelse "", y.identity orelse "");
                try std.testing.expectEqualStrings(x.owner orelse "", y.owner orelse "");
                try std.testing.expectEqualStrings(x.name, y.name);
                try std.testing.expectEqual(x.ret, y.ret);
                try std.testing.expectEqual(x.dispatch, y.dispatch);
            }
        } else {
            baseline = lib;
            keys = bodies;
        }
    }
}

test "a build reaches std's root and the modules its files import, at any depth" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var diags: diag.List = .{ .arena = arena };
    const src = try arena.create(diag.Source);
    src.* = try .init(arena, "main.kova", "import std::httptest\n");
    const own = [_]checker.Unit{.{ .src = src, .file = try parser.parseStd(arena, src, &diags) }};
    var all: StdUnits = .{};
    const reached = try all.reached(arena, &diags, &own);
    // `std::httptest` reaches `std::http`, then `std::tls`, `std::crypto`, `std::x509`
    // and their dependencies. HTTP's JSON entry points wait for a call or a function value.
    const want = [_][]const u8{ "std", "std::ascii", "std::base64", "std::crypto", "std::der", "std::fs", "std::hex", "std::http", "std::httptest", "std::math", "std::mem", "std::net", "std::os", "std::password_kdf", "std::ptr", "std::radix", "std::random", "std::time", "std::tls", "std::utf8", "std::x509" };
    var count: usize = 0;
    for (all.parsed, std_files) |p, f| {
        const in = for (want) |w| {
            if (std.mem.eql(u8, w, f.module)) break true;
        } else false;
        errdefer std.debug.print("std reach: {s}\n", .{f.module});
        try std.testing.expectEqual(in, p != null);
        if (in) count += 1;
    }
    try std.testing.expectEqual(count, reached.len);
}

/// The modules of `std` a build of `text`, one file, reaches (`StdUnits.reached`).
fn reachedBy(arena: Allocator, text: []const u8) ![]const []const u8 {
    var diags: diag.List = .{ .arena = arena };
    const src = try arena.create(diag.Source);
    src.* = try .init(arena, "main.kova", text);
    const own = [_]checker.Unit{.{ .src = src, .file = try parser.parseStd(arena, src, &diags) }};
    var all: StdUnits = .{};
    _ = try all.reached(arena, &diags, &own);
    var out: std.ArrayList([]const u8) = .empty;
    for (std_modules, all.reach) |m, r| if (r) try out.append(arena, m);
    return out.items;
}

// Compare package and std indexes against walking both trees. Even a body
// kept for C literal checks must contribute its uses to the package index.
test "what a build reaches of std is the same with its bodies unread" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var texts: std.ArrayList([]const u8) = .empty;
    for (std_modules) |m| try texts.append(arena, try std.fmt.allocPrint(arena, "import {s}\n", .{m}));
    try texts.appendSlice(arena, &.{
        "pub fn reader() { String.read_key }\n",
        "import c\n\npub fn reader() { c::use(String.read_key) }\n",
        "pub fn check() bool { return String.read_key(\"a\").error == null }\n",
        "import std\n\npub struct P implements std::serde::Serialize {}\n",
        "import std::testing\n\ntest \"t\" {\n    testing::expect_wire(\"a\", \"\\\"a\\\"\")\n}\n",
        "pub fn sum(v: f32x8) f32 { return v.sum() }\n",
    });
    var lazy_files: usize = 0;
    for (texts.items) |text| {
        errdefer std.debug.print("std reach of: {s}\n", .{text});
        var diags: diag.List = .{ .arena = arena };
        const src = try arena.create(diag.Source);
        src.* = try .init(arena, "main.kova", text);
        const own = [_]checker.Unit{.{ .src = src, .file = try parser.parseStd(arena, src, &diags) }};
        var lazy: StdUnits = .{};
        var whole: StdUnits = .{ .lazy = false };
        var indexed = own;
        indexed[0].file.name_uses = (try std_index.indexFile(arena, own[0].file, null)).uses;
        const a = try lazy.reached(arena, &diags, &indexed);
        const b = try whole.reached(arena, &diags, &own);
        try std.testing.expectEqual(0, diags.items.items.len);
        try std.testing.expectEqualSlices(bool, &whole.reach, &lazy.reach);
        for (lazy.parts, whole.parts, lazy.parsed) |x, y, u| {
            try std.testing.expectEqual(y == null, x == null);
            const p = x orelse continue;
            if (u.?.file.name_uses != null) lazy_files += 1;
            try std.testing.expectEqualSlices(u32, y.?.always, p.always);
            for (p.parts, y.?.parts) |l, w| try std.testing.expectEqual(w.live, l.live);
        }
        // The trees the check is given: the same declarations, live or left out.
        try std.testing.expectEqual(b.len, a.len);
        for (a, b) |x, y| try std.testing.expectEqual(y.file.decls.len, x.file.decls.len);
    }
    try std.testing.expect(lazy_files > 0);
}

test "with no cache, a module with C reached through another of std's is named at the import" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var diags: diag.List = .{ .arena = arena };
    var units: [2]checker.Unit = undefined;
    for (&units, [_][]const u8{ "a.kova", "b.kova" }, [_][]const u8{ "import std::ascii\n", "// b\nimport std::stdout\n" }) |*u, name, text| {
        const src = try arena.create(diag.Source);
        src.* = try .init(arena, name, text);
        u.* = .{ .src = src, .file = try parser.parse(arena, src, &diags) };
    }
    try stdCMissing(arena, &diags, &units, StdUnits.stdModule("std::os").?);
    const got = diags.items.items;
    try std.testing.expectEqual(1, got.len);
    try std.testing.expectEqualStrings("b.kova", got[0].file);
    try std.testing.expectEqual(.{ 2, 8 }, .{ got[0].line, got[0].col });
    try std.testing.expectEqualStrings("`std::stdout` imports `std::os`, which has C of its own, which a build writes into a cache in `$XDG_CACHE_HOME`, or else in `$HOME/.cache`, and neither is set", got[0].message);
    // An import of the module itself is named before an earlier one that reaches it.
    const c_src = try arena.create(diag.Source);
    c_src.* = try .init(arena, "c.kova", "import std::stdout\nimport std::os\n");
    units[1] = .{ .src = c_src, .file = try parser.parse(arena, c_src, &diags) };
    diags.items.clearRetainingCapacity();
    try stdCMissing(arena, &diags, &units, StdUnits.stdModule("std::os").?);
    try std.testing.expectEqual(.{ 2, 8 }, .{ diags.items.items[0].line, diags.items.items[0].col });
    try std.testing.expectStringStartsWith(diags.items.items[0].message, "`std::os` has C of its own");
}

/// The errors `std`'s own source gives with a module of it added, `std::probe`, whose
/// file holds `text`.
fn checkStdProbe(arena: Allocator, text: []const u8) ![]const diag.Diagnostic {
    var diags: diag.List = .{ .arena = arena };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var all = try testStdUnits(arena, tmp);
    var units: [std_files.len + 1]checker.Unit = undefined;
    @memcpy(units[0..std_files.len], try all.every(arena, &diags));
    const src = try arena.create(diag.Source);
    src.* = try .init(arena, "std/probe/probe.kova", text);
    src.in_std = true;
    src.root = false;
    src.module = "std::probe";
    units[std_files.len] = .{ .src = src, .file = try parser.parseStd(arena, src, &diags) };
    _ = try checker.check(arena, &units, std_modules, &diags, .{ .purpose = .complete, .every = true }, "");
    return diags.items.items;
}

// A built-in type's line (`std/builtin.kova`) is checked as a struct's is: each interface's
// functions attached beside it, of its shape, `?T`'s with the line's condition on their
// header; `std::Equality`, `std::Order` and `std::Hash` exactly where the compiler gives them.
test "the lines of the built-in types state what std attaches and what the compiler gives" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "main.kova", .data = "fn main() {}\n" });
    const path = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var texts = carried_texts;
    const k = for (std_files, 0..) |f, k| {
        if (std.mem.eql(u8, f.name, "std/builtin.kova")) break k;
    } else unreachable;
    const edits = [_][2][]const u8{
        .{ "pub builtin bool implements std::Equality, std::Hash,", "pub builtin bool implements std::Equality," },
        .{ "pub builtin f64 implements std::Equality, std::Order,", "pub builtin f64 implements std::Equality, std::Order, std::Hash," },
        .{ "    serde::Serialize if T: serde::Serialize,\n", "    serde::Serialize,\n" },
        .{ "pub fn u16.deserialize(", "pub fn u16.read(" },
        .{ "pub fn String.read_key(text: String)", "pub fn String.read_key(text: own String)" },
        // A type's line left out: it would implement nothing, its `serde` functions dropped.
        .{ "pub builtin i8 implements std::Equality, std::Order, std::Hash, serde::Serialize, serde::Deserialize\n", "" },
    };
    for (edits) |e| texts[k] = try std.mem.replaceOwned(u8, arena, texts[k], e[0], e[1]);
    var env: std.process.Environ.Map = .init(arena);
    var out: Io.Writer.Allocating = .init(arena);
    var found: Found = .{ .standalone = "main" };
    defer found.dep_pins.deinit(io);
    const d = (try diagnose(arena, io, &env, &out.writer, path, .off, false, &found, &.{}, false, &.{}, &texts)).?;
    var names: std.ArrayList([]const u8) = .empty;
    for (d.diags) |x| if (std.mem.eql(u8, x.file, "std/builtin.kova")) try names.append(arena, x.name);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "builtin-line", "builtin-line", "missing-function", "builtin-line", "unstated-condition", "mismatched-function" }), names.items);
    const left_out = for (d.diags) |x| {
        if (std.mem.eql(u8, x.file, "std/builtin.kova")) break x;
    } else unreachable;
    try std.testing.expect(std.mem.startsWith(u8, left_out.message, "`i8` has no line"));
}

/// Adds to `diags` the error of a build whose C calls that of `std_modules[m]` (`std_c.zig`)
/// with no cache to write it to: at an import of the module, else at the first that reaches it.
pub fn stdCMissing(arena: Allocator, diags: *diag.List, units: []const checker.Unit, m: usize) !void {
    const module = std_modules[m];
    var ignored: diag.List = .{ .arena = arena };
    var src = units[0].src;
    var at: u32 = 0;
    var via: []const u8 = module;
    find: for ([_]bool{ true, false }) |direct| for (units) |u| for (u.file.imports) |imp| {
        if (direct and !std.mem.eql(u8, imp.path, module)) continue;
        var one: StdUnits = .{};
        var queue: std.ArrayList([]const u8) = .empty;
        try queue.append(arena, imp.path);
        try one.walk(arena, &ignored, &queue, &.{});
        if (!one.reach[m]) continue;
        src = u.src;
        at = imp.start;
        via = imp.path;
        break :find;
    };
    const what = if (std.mem.eql(u8, via, module)) try diags.print("`{s}`", .{module}) else try diags.print("`{s}` imports `{s}`, which", .{ via, module });
    try diags.add(src, at, "std-c-cache", try diags.print("{s} has C of its own, which a build writes into a cache in `$XDG_CACHE_HOME`, or else in `$HOME/.cache`, and neither is set", .{what}), "set `HOME`, or `XDG_CACHE_HOME`");
}

/// `--std=<dir>` replaces the contents of `std_files`; it does not add files to the
/// set compiled into `kova`.
pub fn readStd(arena: Allocator, io: Io, path: []const u8) !*const StdTexts {
    var dir = try io_failure.at(.{ .read_std = .{ .dir = path, .file = "" } }, Io.Dir.cwd().openDir(io, path, .{}));
    defer dir.close(io);
    const texts = try arena.create(StdTexts);
    for (std_files, texts) |f, *t| t.* = try io_failure.at(.{ .read_std = .{ .dir = path, .file = f.name["std/".len..] } }, dir.readFileAlloc(io, f.name["std/".len..], arena, .unlimited));
    return texts;
}

test {
    if (@import("test_options").slow) _ = slow_tests;
}

/// End-to-end tests of a second or more each: `zig build test-slow` runs them, `zig build test`
/// leaves them out (`build.zig`).
const slow_tests = struct {
    test "std's own source is formatted, shows its locals' types, and checks with no error or warning" {
        var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var diags: diag.List = .{ .arena = arena };
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var all = try testStdUnits(arena, tmp);
        const units = try all.every(arena, &diags);
        var fmt_arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer fmt_arena.deinit();
        for (units) |unit| {
            defer _ = fmt_arena.reset(.retain_capacity);
            const outcome = try format.formatChecked(arena, unit.src, unit.file, null, fmt_arena.allocator());
            if (outcome == .changed) std.debug.print("{s} is not formatted; formatted, it reads:\n{s}\n", .{ unit.src.name, outcome.changed.src.text });
            if (outcome == .bug) std.debug.print("{s}: the formatter changes what it means (a formatter bug)\n", .{unit.src.name});
            try std.testing.expect(outcome == .unchanged);
        }
        var typed: checker.Typed = .{ .arena = arena };
        for (units) |*u| u.typed = &typed;
        _ = try checker.check(arena, units, std_modules, &diags, .{ .purpose = .complete }, "");
        try typed.diagnostics(&diags);
        for (diags.items.items) |d| std.debug.print("{s}:{d}: {s}\n", .{ d.file, d.line, d.message });
        try std.testing.expectEqual(0, diags.items.items.len);
    }

    // `List`'s and the built-in types' serde lines, and their functions, which take a
    // `serde::Serializer` or a `serde::Deserializer`, wait for a build that names `std::serde`
    // (`std_reach.zig`): one that names none reaches none of it, nor `std::json`, which
    // `testing::expect_wire`'s header names, until the build writes `expect_wire`. Named by an
    // import, in full or through a module of `std`, it reaches it whole.
    test "a build that names no serde reaches none of it; one that names it, by any path, all of it" {
        var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "std", "std::ascii", "std::math", "std::mem", "std::os", "std::ptr", "std::time" }), try reachedBy(arena, "import std\n"));
        const cases = [_]struct { []const u8, bool }{
            .{ "import std::testing\n", false },
            .{ "pub fn name() u32 {\n    let read_key: u32 = 7\n    return read_key\n}\n", false },
            .{ "pub fn reader() { String.read_key }\n", true },
            .{ "pub fn check() bool { return String.read_key(\"a\").error == null }\n", true },
            .{ "pub fn message() String { return \"std::serde::Fault is a type\" }\n", false },
            .{ "pub fn message() String { return \"${List<std :: serde :: Fault>.new()}\" }\n", true },
            .{ "import std::serde\n", true },
            .{ "import std\n\npub struct P implements std::serde::Serialize {}\n", true },
            .{ "import std::json\n", true },
            .{ "import std::testing\n\ntest \"t\" {\n    testing::expect_wire(\"a\", \"\\\"a\\\"\")\n}\n", true },
        };
        for (cases) |case| {
            const reached = try reachedBy(arena, case[0]);
            const in = for (reached) |r| {
                if (std.mem.eql(u8, r, "std::serde")) break true;
            } else false;
            try std.testing.expectEqual(case[1], in);
        }
    }

    // What a module of `std` reaches without a part it can't use (`std_reach.zig`) checks with
    // no error, every body of it checked: no part the build uses names one left out, or the
    // build's check would show an error of `std`'s own source.
    test "each module of std, imported alone, checks with every body and the parts it reaches" {
        var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var seen: std.ArrayList([std_modules.len]bool) = .empty;
        for (std_modules) |m| {
            var diags: diag.List = .{ .arena = arena };
            const src = try arena.create(diag.Source);
            src.* = try .init(arena, "main.kova", try std.fmt.allocPrint(arena, "import {s}\n", .{m}));
            const own = [_]checker.Unit{.{ .src = src, .file = try parser.parseStd(arena, src, &diags) }};
            var all = try testStdUnits(arena, tmp);
            const units = try all.reached(arena, &diags, &own);
            // A set of modules another import reached is checked once.
            const again = for (seen.items) |r| {
                if (std.mem.eql(bool, &r, &all.reach)) break true;
            } else false;
            if (again) continue;
            try seen.append(arena, all.reach);
            _ = try checker.check(arena, units, std_modules, &diags, .{ .purpose = .complete }, "");
            var errors: usize = 0;
            for (diags.items.items) |d| if (!d.warning and inStd(d)) {
                std.debug.print("import {s}: {s}:{d}: {s}\n", .{ m, d.file, d.line, d.message });
                errors += 1;
            };
            try std.testing.expectEqual(0, errors);
        }
    }

    // Only the external-compiler route needs to materialize std C. A pure native check
    // or a build that is already rejected needs no cache.
    test "with no HOME and no XDG_CACHE_HOME, only a system-cc build using std C needs a cache" {
        const io = std.testing.io;
        var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.createDirPath(io, "hash");
        try tmp.dir.writeFile(io, .{ .sub_path = "hash/hash.test.kova", .data = "import std::crypto\nimport std::testing\n\ntest \"t\" {\n    testing::expect(crypto::sha256(\"\")[0] == 0xe3)\n}\n" });
        try tmp.dir.createDirPath(io, "wrong");
        try tmp.dir.writeFile(io, .{ .sub_path = "wrong/wrong.test.kova", .data = "test \"t\" {\n    let x: i32 = \"no\"\n}\n" });
        const dir = try tmp.dir.realPathFileAlloc(io, ".", arena);
        var env: std.process.Environ.Map = .init(arena);
        try env.put("TMPDIR", dir);
        for ([_]struct { [:0]const u8, []const u8, u8, []const u8, bool }{
            .{ "check", "hash/hash.test.kova", 0, "", false },
            .{ "test", "hash/hash.test.kova", 1, "hash.test.kova:1:8: error[std-c-cache]: `std::crypto` has C of its own, which a build writes into a cache in `$XDG_CACHE_HOME`, or else in `$HOME/.cache`, and neither is set\n", true },
            .{ "test", "wrong/wrong.test.kova", 1, "wrong.test.kova:2:18: error[type-mismatch]: `x` is declared `i32`, but its value is a `String`\n", true },
        }) |case| {
            var out: Io.Writer.Allocating = .init(arena);
            const path = try std.fs.path.joinZ(arena, &.{ dir, case[1] });
            const argv: []const [:0]const u8 = if (case[4]) &.{ "kova", case[0], "--release", "--sanitize", path } else &.{ "kova", case[0], "--release", path };
            const code = try run(arena, io, &env, &out.writer, &out.writer, argv);
            try std.testing.expectEqual(case[2], code);
            try std.testing.expect(std.mem.indexOf(u8, out.written(), case[3]) != null);
        }
        // Nothing written in `$TMPDIR` either: no directory there in the cache's place.
        var top = try tmp.dir.openDir(io, ".", .{ .iterate = true });
        defer top.close(io);
        var it = top.iterate();
        var count: usize = 0;
        while (try it.next(io)) |_| count += 1;
        try std.testing.expectEqual(2, count);
    }

    // The check of all of `std` checks every body of it, as a build's check of the modules it
    // reaches does, so the test "std's own source …" fails on an error a build would find there:
    // the parser's, as `whole-slice`, and the checker's in a body, as `loop-order`.
    test "the check of all of std reports an error in a body of its own" {
        var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const found = try checkStdProbe(arena,
            \\fn sum(xs: []u32) u32 {
            \\    var total: u32 = 0
            \\    for x, i in xs {
            \\        total = total + x * u32(i)
            \\    }
            \\    return total
            \\}
            \\
            \\pub fn all(xs: []u32) u32 {
            \\    return sum(xs[..])
            \\}
            \\
        );
        var names: std.ArrayList([]const u8) = .empty;
        for (found) |d| try names.append(arena, d.name);
        try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "whole-slice", "loop-order" }), names.items);
    }

    // A package's check never checks a body of `std`: the closed library's producer checks
    // them all, once. An edited `std` with an error in a body has no closed form, so its first
    // error, at its own file, is the whole result: the package isn't checked (no word on the
    // mark on bigger), and whether anything calls the body doesn't make it a warning. A check
    // of `std` itself reports the rest ("the check of all of std reports …").
    test "an error in a body of an edited std is the check's whole result, at the library's file" {
        var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const io = std.testing.io;
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.writeFile(io, .{ .sub_path = "marks.test.kova", .data = "import std::hex\nimport std::testing\n\ntest \"encode\" {\n    testing::expect(hex::encode(\"ab\").len() == 4)\n    testing::expect(bigger(1, 2) == 2 && valid())\n}\n" });
        try tmp.dir.writeFile(io, .{ .sub_path = "marks.kova", .data = "import std::hex\nimport std::math\n\n#c(blocks)\npub fn bigger(a: u32, b: u32) u32 {\n    return math::max(a, b)\n}\n\n#c(never_blocks)\npub fn valid() bool {\n    return hex::decode(\"ab\").error == null\n}\n" });
        try tmp.dir.writeFile(io, .{ .sub_path = "uncalled.kova", .data = "import std::hex\n\n#c(never_blocks)\npub fn valid() bool {\n    return hex::decode(\"ab\").error == null\n}\n\nfn main() {}\n" });
        const path = try tmp.dir.realPathFileAlloc(io, ".", arena);
        // `let decode` in `hex::encode` shadows the module's function `decode`, and a
        // later body, `hex::decode`'s, names nothing declared.
        const header = "pub fn encode(bytes: []u8) String {\n";
        var texts = carried_texts;
        const k = for (std_files, 0..) |f, k| {
            if (std.mem.eql(u8, f.name, "std/hex/hex.kova")) break k;
        } else unreachable;
        const at = std.mem.indexOf(u8, texts[k], header).? + header.len;
        texts[k] = try std.mem.concat(arena, u8, &.{ texts[k][0..at], "    let decode: u32 = 1\n", texts[k][at..] });
        texts[k] = try std.mem.replaceOwned(u8, arena, texts[k], "text.len() % 2 != 0", "text.len() % 2 != missing_digit");
        const want = try std.fmt.allocPrint(arena, "std/hex/hex.kova:{d}:9 shadowing", .{std.mem.count(u8, texts[k][0..at], "\n") + 1});
        // `check`, `test`, which wants the C, and a program that calls neither body.
        for ([_]struct { []const u8, bool }{ .{ "marks", false }, .{ "marks", true }, .{ "uncalled", true } }) |case| {
            var env: std.process.Environ.Map = .init(arena);
            var out: Io.Writer.Allocating = .init(arena);
            var found: Found = .{ .standalone = case[0] };
            defer found.dep_pins.deinit(io);
            const d = (try diagnose(arena, io, &env, &out.writer, path, .off, false, &found, &.{}, case[1], &.{}, &texts)).?;
            try std.testing.expect(d.module == null);
            var shown: std.ArrayList([]const u8) = .empty;
            for (d.diags) |x| try shown.append(arena, try std.fmt.allocPrint(arena, "{s}:{d}:{d} {s}{s}", .{ x.file, x.line, x.col, x.name, if (x.warning) " (warning)" else "" }));
            try std.testing.expectEqualDeep(@as([]const []const u8, &.{want}), shown.items);
        }
    }

    test "kova check and kova test judge the same marks beside an error nothing reaches" {
        var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const io = std.testing.io;
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.writeFile(io, .{ .sub_path = "marks.test.kova", .data = "import std::testing\n\ntest \"digits\" {\n    testing::expect(digit(u8(48)) && pure() == 1)\n}\n" });
        try tmp.dir.writeFile(io, .{ .sub_path = "marks.kova", .data = "import std::ascii\n\n#c(never_blocks)\npub fn digit(b: u8) bool {\n    return ascii::is_digit(b)\n}\n\n#c(blocks)\npub fn pure() i32 {\n    return 1\n}\n\nfn unfinished() i32 {\n    return totl\n}\n" });
        const path = try tmp.dir.realPathFileAlloc(io, ".", arena);
        for ([_]bool{ false, true }) |c| {
            var env: std.process.Environ.Map = .init(arena);
            var out: Io.Writer.Allocating = .init(arena);
            var found: Found = .{ .standalone = "marks" };
            defer found.dep_pins.deinit(io);
            const d = (try diagnose(arena, io, &env, &out.writer, path, .off, false, &found, &.{}, c, &.{}, &carried_texts)).?;
            try std.testing.expect(d.module == null);
            var names: std.ArrayList([]const u8) = .empty;
            for (d.diags) |x| try names.append(arena, try std.fmt.allocPrint(arena, "{s}:{d} {s}", .{ x.file, x.line, x.name }));
            try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "marks.kova:3 c-call-mark", "marks.kova:8 c-call-mark", "marks.kova:14 unknown-name" }), names.items);
        }
    }

    // Nothing the compiler writes has an error, so no case shows `written-bug`: a fault
    // put into what it writes shows both forms, an error in the body and text that isn't one
    // function, each once a function, at its type, naming it in full where two modules' types
    // share a name (design/encoding.md, Marks, and the functions the compiler writes).
    test "an error in a function the compiler writes is its bug, shown at the type" {
        var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const io = std.testing.io;
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const item = "import std::serde\n\npub struct Item implements serde::Serialize {\n    pub id: u64 #key(\"id\"),\n}\n";
        try tmp.dir.writeFile(io, .{ .sub_path = "kova.toml", .data = "name = \"wired\"\nversion = \"0.1.0\"\n" });
        try tmp.dir.createDirPath(io, "src/shop");
        try tmp.dir.createDirPath(io, "src/depot");
        try tmp.dir.writeFile(io, .{ .sub_path = "src/shop/item.kova", .data = item });
        try tmp.dir.writeFile(io, .{ .sub_path = "src/depot/item.kova", .data = item });
        try tmp.dir.writeFile(io, .{ .sub_path = "src/wired.test.kova", .data = "import std::json\nimport wired::depot\nimport wired::shop\n\ntest \"both\" {\n    let a = json::serialize(shop::Item{ id: 1 })\n    let b = json::serialize(depot::Item{ id: 2 })\n    if a.error != null || b.error != null {\n        panic(\"unwritten\")\n    }\n}\n" });
        const path = try tmp.dir.realPathFileAlloc(io, ".", arena);
        const wire = @import("../checker/wire.zig");
        defer wire.test_fault = .none;
        for ([_]@TypeOf(wire.test_fault){ .body, .declarations }) |fault| {
            wire.test_fault = fault;
            var env: std.process.Environ.Map = .init(arena);
            var out: Io.Writer.Allocating = .init(arena);
            var found: Found = .{};
            defer found.dep_pins.deinit(io);
            const d = (try diagnose(arena, io, &env, &out.writer, path, .off, false, &found, &.{}, false, &.{}, &carried_texts)).?;
            var shown: std.ArrayList([]const u8) = .empty;
            for (d.diags) |x| try shown.append(arena, try std.fmt.allocPrint(arena, "{s}:{d} {s}: {s}\nfix: {s}\n{s}", .{ x.file, x.line, x.name, x.message, x.fix orelse "", x.detail orelse "" }));
            const what = switch (fault) {
                .body => "5:27: `kova_fault` is declared `u32`, but its value is a `bool`\n        let kova_fault: u32 = true\n",
                else => "1:1: what was written is 2 declarations, not one function\n    fn (v: Item).serialize(s: mut serde::Serializer) !serde::SerializeError {\n",
            };
            var want: std.ArrayList([]const u8) = .empty;
            for ([_][]const u8{ "depot", "shop" }) |m| try want.append(arena, try std.fmt.allocPrint(arena, "src/{s}/item.kova:3 written-bug: the compiler writes `Item.serialize` from `Item`'s marks, and the error is in what it wrote, not in this file\nfix: " ++ @import("../bug_report.zig").report ++ " with this message and what `kova doc --src pkg:wired::{s}::Item.serialize` shows the compiler wrote; until it is fixed, declare `Item.serialize` by hand, and the compiler writes none\n  <written by kova: {s}::Item.serialize>:{s}", .{ m, m, m, what }));
            try std.testing.expectEqual(want.items.len, shown.items.len);
            for (want.items, shown.items) |w, s| try std.testing.expectEqualStrings(w, s);
        }
    }

    test "std's own source says by name where it does more than a package's" {
        // Use a synthetic `std` module to test diagnostics that don't apply to package
        // source. Each edit should remove just its own diagnostic.
        var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const text =
            \\import std::ptr
            \\
            \\pub struct Cell<T> {
            \\    at: Ptr<T>,
            \\}
            \\
            \\pub fn (c: Cell<T>).take() T {
            \\    return ptr::read(c.at)
            \\}
            \\
            \\pub fn (c: Cell<T>).fill(x: own T) {
            \\    ptr::write(c.at, own x)
            \\}
            \\
            \\pub fn moved(p: Ptr<u32>) u32 {
            \\    return ptr::move_out(p)
            \\}
            \\
            \\pub fn put(p: Ptr<u32>) {
            \\    ptr::move_in(p, 1)
            \\}
            \\
            \\pub fn sum(a: u32) u32 {
            \\    unsafe {
            \\        return a
            \\    }
            \\}
            \\
            \\unsafe fn twice(a: u32) u32 {
            \\    return a * 2
            \\}
            \\
        ;
        const found = try checkStdProbe(arena, text);
        const want = [_][]const u8{ "unsafe", "unsafe", "pointer-owner", "pointer-owner", "pointer-plain", "pointer-plain" };
        var names: std.ArrayList([]const u8) = .empty;
        for (found) |d| try names.append(arena, d.name);
        try std.testing.expectEqualDeep(@as([]const []const u8, &want), names.items);
        for (found, 0..) |d, k| {
            try std.testing.expect(d.edit.len > 0);
            const after = try checkStdProbe(arena, try diag.applyEdit(arena, text, d.edit));
            var left: std.ArrayList([]const u8) = .empty;
            for (after) |x| try left.append(arena, x.name);
            const rest = try std.mem.concat(arena, []const u8, &.{ want[0..k], want[k + 1 ..] });
            try std.testing.expectEqualDeep(@as([]const []const u8, rest), left.items);
        }
    }
};

test "the index kova carries is the one the lexer and parser make of its std" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const made = try makeIndex(arena, &carried_texts);
    // Decode the whole index, including the spans skipped by an ordinary build.
    const previous = parser.collect_identifiers;
    parser.collect_identifiers = true;
    defer parser.collect_identifiers = previous;
    var skipped: usize = 0;
    for (made, 0..) |entry, k| {
        errdefer std.debug.print("std index: {s}\n", .{std_files[k].name});
        try std.testing.expectEqualDeep(entry, try std_index.carried(arena, k));
        // `std` has no error, and nothing a body reports to its file.
        const e = entry orelse return error.TestUnexpectedResult;
        skipped += e.skips.len;
    }
    try std.testing.expect(skipped > 1000);
}

test "a file of std read without its bodies, each read later, is the file read whole" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (std_files, 0..) |f, k| {
        errdefer std.debug.print("std index: {s}\n", .{f.name});
        const entry = (try std_index.carried(arena, k)).?;
        var diags: diag.List = .{ .arena = arena };
        const src = try arena.create(diag.Source);
        src.* = try .init(arena, f.name, f.text);
        src.in_std = true;
        const whole = try parser.parseStd(arena, src, &diags);
        var lazy = try parser.parseStdSkipping(arena, src, entry, &diags);
        try std.testing.expectEqual(0, diags.items.items.len);
        var read: usize = 0;
        for (lazy.decls) |*d| if (d.* == .func) if (d.func.pending) |p| {
            const b = try parser.pendingBody(arena, src, p, d.func.start, d.func.end, &diags);
            try std.testing.expectEqual(p.open, b.start);
            d.func.body = b.stmts;
            d.func.body_incomplete = b.incomplete;
            d.func.pending = null;
            read += 1;
        };
        try std.testing.expectEqual(entry.skips.len, read);
        try std.testing.expectEqual(0, diags.items.items.len);
        // The tokens of each body, as the whole file's lexing gives them.
        const tokens = (try lexer.tokenize(arena, f.text)).tokens;
        for (entry.skips) |s| {
            const first = for (tokens, 0..) |t, i| {
                if (t.start == s[0]) break i;
            } else return error.TestUnexpectedResult;
            const span = (try lexer.tokenizeSpan(arena, f.text, s)).tokens;
            try std.testing.expectEqualSlices(lexer.Token, tokens[first..][0 .. span.len - 1], span[0 .. span.len - 1]);
        }
        try std.testing.expectEqualDeep(whole.imports, lazy.imports);
        try std.testing.expectEqualDeep(whole.decls, lazy.decls);
        lazy.name_uses = null;
        try std.testing.expectEqualDeep(whole, lazy);
    }
}
