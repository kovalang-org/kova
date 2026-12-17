//! Snapshot the actual inputs to the package checker, including parsed/deferred declarations.
const std = @import("std");
const wire = @import("fixture_rows.zig");
const c_wire = @import("../c_header_wire.zig");
const C = @import("../checked.zig");
const checker = @import("../checker.zig");
const diag = @import("../diag.zig");
const package = @import("../package.zig");
const Target = @import("../target.zig").Target;
const library_units = @import("std_units.zig");
const Io = std.Io;
const A = std.mem.Allocator;
const std_pack = @import("../std_pack.zig");
const tables = @import("../checker/tables.zig");
const TypeInfo = @import("../checker/types.zig").TypeInfo;

/// The checker's inputs: request, C headers, sources and parser rows, incoming diagnostics.
pub const ksf = wire.Format("KSF\x03", struct { options: Options, headers: Header, units: Unit, diagnostics: diag.Diagnostic, packs: std_pack.Opened });
/// Declaration collection's outputs, in the same files' ordinal spaces.
pub const ksd = wire.Format("KSD\x03", struct { scopes: Scope, signatures: tables.Signature, types: TypeInfo });

const Scope = struct {
    name: []const u8,
    module: []const u8,
    imports: []const ?u32,
    binds: []const ?[]const u8,
    c_import: ?u32,
    is_test_file: bool,
};

pub const Declarations = struct {
    sink: wire.Sink,
    index: usize,

    pub fn observer(self: *Declarations) checker.DeclarationRows {
        return .{ .context = self, .ready = observe };
    }

    fn observe(context: *anyopaque, table: *tables.Table) !void {
        const self: *Declarations = @ptrCast(@alignCast(context));
        self.record(table) catch |err| wire.failed(self.sink, "declarations.failed", err);
    }

    fn record(self: *Declarations, table: *const tables.Table) !void {
        var arena: std.heap.ArenaAllocator = .init(@import("../arena_backing.zig").allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var e: wire.Encoder = .init(a, .{ .files = table.list.files }, ksd.layout);
        const scopes = try a.alloc(Scope, table.list.files.len);
        for (table.list.files, scopes) |f, *row| row.* = scope(f);
        try e.add(Scope, scopes);
        try e.add(tables.Signature, table.localSigs());
        try e.add(TypeInfo, table.types().local);
        try e.save(self.sink, try std.fmt.allocPrint(a, "front-{d}.ksd", .{self.index}));
    }
};

fn scope(f: tables.FileScope) Scope {
    return .{ .name = f.src.name, .module = f.src.module, .imports = f.imports, .binds = f.binds, .c_import = f.c_import, .is_test_file = f.is_test_file };
}

pub const Restore = struct {
    bytes: []const u8,

    pub fn read(a: A, io: Io, path: []const u8) !Restore {
        return .{ .bytes = try Io.Dir.cwd().readFileAlloc(io, path, a, .limited(512 * 1024 * 1024)) };
    }

    fn bind(context: *anyopaque, table: *tables.Table) !void {
        const self: *Restore = @ptrCast(@alignCast(context));
        try self.apply(table);
    }

    pub fn apply(self: Restore, table: *tables.Table) !void {
        var d = try wire.Decoder.open(table.list.arena, self.bytes, ksd.layout);
        d.rows.bindings.files = table.list.files;
        const scopes = try d.read(Scope);
        const sigs = try d.read(tables.Signature);
        const types = try d.read(TypeInfo);
        try d.end();
        if (scopes.len != table.list.files.len) return error.ScopeCountMismatch;
        if (sigs.len != table.localSigs().len) return error.SignatureCountMismatch;
        if (types.len != table.types().local.len) return error.TypeCountMismatch;
        for (scopes, table.list.files) |row, f| {
            if (!std.mem.eql(u8, row.name, f.src.name) or !std.mem.eql(u8, row.module, f.src.module) or row.c_import != f.c_import or row.is_test_file != f.is_test_file or row.imports.len != f.imports.len or row.binds.len != f.binds.len) return error.ScopeMismatch;
            for (row.imports, f.imports) |left, right| if (left != right) return error.ScopeMismatch;
            for (row.binds, f.binds) |left, right| {
                if ((left == null) != (right == null) or (left != null and !std.mem.eql(u8, left.?, right.?))) return error.ScopeMismatch;
            }
        }
        // Types and source bindings remain owned by declaration collection;
        // the replayed signatures address those same verified ordinal spaces.
        // Declaration defaults may share AST nodes with this pass's trees.
        for (sigs, table.localSigs()) |*row, sig| {
            if (!std.mem.eql(u8, row.src.name, sig.src.name) or row.name_start != sig.name_start or row.kind != sig.kind or !std.mem.eql(u8, row.name, sig.name)) return error.SignatureMismatch;
            row.src = sig.src;
        }
        for (types, table.types().local) |row, ty| {
            if (!std.mem.eql(u8, row.name, ty.name)) return error.TypeMismatch;
        }
        table.sigs = .of(sigs);
    }
};

const Options = struct {
    target: Target,
    purpose: checker.Purpose,
    main_roots: @FieldType(checker.CheckOptions, "main_roots"),
    require_std: bool,
    export_facts: bool,
    every: bool,
    emit: bool,
    library: []const u8,
    std_modules: []const []const u8,
    std_link: []const []const u8,
    std_bound: []const []const u8,
    package_rows: []const package.Package,
};

const Header = struct {
    prefix: []const u8,
    path: []const u8,
    shown: []const u8,
    dep: ?diag.PackageId,
    table: ?[]const u8,

    fn restore(h: Header, a: A, target: Target) !C.Header {
        return .{ .prefix = h.prefix, .path = h.path, .shown = h.shown, .dep = h.dep, .table = if (h.table) |data| try c_wire.readFreshTable(a, c_wire.rootOf(h.path), data, target) else null };
    }
};

const Unit = struct {
    src: diag.Source,
    file: @import("../ast.zig").File,
    header: ?u32,
    typed: bool,
};

pub fn record(sink: *wire.Sink, units: []const checker.Unit, std_modules: []const []const u8, options: checker.CheckOptions, library: []const u8, diags: []const diag.Diagnostic) !void {
    // The shipped prefix and packs are separate inputs shared by the
    // captures: the fixture names the pack forms, not their bytes.
    if (options.facts_census != null or options.std_roots != null) return error.UnsupportedFixture;
    var arena: std.heap.ArenaAllocator = .init(@import("../arena_backing.zig").allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var e: wire.Encoder = .init(a, .{ .files = &.{} }, ksf.layout);
    var packages: std.ArrayList(package.Package) = .empty;
    const local_root = localRoot(options.packages.dependencies.items);
    if (options.packages.root) |root| try packages.append(a, portablePackage(root, local_root));
    for (options.packages.dependencies.items) |dep| try packages.append(a, portablePackage(dep, local_root));
    var std_bound: std.ArrayList([]const u8) = .empty;
    if (options.std_prefix) |prefix| for (prefix.table.list.files) |f| {
        if (f.c != null and !hasModule(std_bound.items, f.src.module))
            try std_bound.append(a, f.src.module);
    };
    try e.add(Options, &.{.{
        .target = options.target,
        .purpose = options.purpose,
        .main_roots = options.main_roots,
        .require_std = options.require_std,
        .export_facts = options.export_facts,
        .every = options.every,
        .emit = options.emit,
        .library = library,
        .std_modules = std_modules,
        .std_link = options.std_link,
        .std_bound = std_bound.items,
        .package_rows = packages.items,
    }});
    var headers: std.ArrayList(Header) = .empty;
    var ids: std.AutoHashMapUnmanaged(*const C.Header, u32) = .empty;
    const rows = try a.alloc(Unit, units.len);
    for (units, rows) |u, *row| {
        const header = if (u.c) |h| hdr: {
            const slot = try ids.getOrPut(a, h);
            if (!slot.found_existing) {
                slot.value_ptr.* = @intCast(headers.items.len);
                try headers.append(a, .{
                    .prefix = h.prefix,
                    .path = h.shown,
                    .shown = h.shown,
                    .dep = h.dep,
                    .table = if (h.table) |*t| try c_wire.writeTable(a, c_wire.rootOf(h.path), t) else null,
                });
            }
            break :hdr slot.value_ptr.*;
        } else null;
        row.* = .{ .src = u.src.*, .file = u.file, .header = header, .typed = u.typed != null };
        if (u.src.cast_probe != null or std.fs.path.isAbsolute(u.src.name)) return error.UnsupportedFixture;
    }
    try e.add(Header, headers.items);
    try e.add(Unit, rows);
    try e.add(diag.Diagnostic, diags);
    // Last, so readers of the sections above need no change.
    try e.add(std_pack.Opened, &.{if (options.pack) |p| p.opened() else .none});
    const i = sink.front;
    sink.front += 1;
    sink.std_link = try sink.a.dupe([]const u8, std_bound.items);
    try e.save(sink.*, try std.fmt.allocPrint(a, "front-{d}.ksf", .{i}));
}

fn hasModule(mods: []const []const u8, name: []const u8) bool {
    for (mods) |m| if (std.mem.eql(u8, m, name)) return true;
    return false;
}

/// The deepest directory that holds every local dependency's directory. A fixture keeps
/// those directories below it: a not-a-dependency fix names one local package's path from
/// another's, and the rest of the path is where this capture's sources happened to be.
fn localRoot(deps: []const *const package.Package) []const u8 {
    var root: ?[]const u8 = null;
    for (deps) |p| if (p.local != null) {
        const r = root orelse {
            root = p.dir;
            continue;
        };
        var n = std.mem.findDiff(u8, r, p.dir) orelse r.len;
        const whole = (n == r.len or r[n] == '/') and (n == p.dir.len or p.dir[n] == '/');
        if (!whole) n = std.mem.lastIndexOfScalar(u8, r[0..n], '/') orelse 0;
        root = r[0..n];
    };
    return root orelse "";
}

fn portablePackage(p: *const package.Package, local_root: []const u8) package.Package {
    var row = p.*;
    row.dir = if (p.local != null) std.mem.trimStart(u8, p.dir[local_root.len..], "/") else "";
    row.c = .{};
    row.via = null;
    return row;
}

pub const Input = struct {
    units: []const checker.Unit,
    diags: diag.List,
    opts: checker.CheckOptions,
    library: []const u8,
    std_modules: []const []const u8,
};

pub fn load(a: A, io: Io, env: *const std.process.Environ.Map, path: []const u8) !Input {
    const bytes = try Io.Dir.cwd().readFileAlloc(io, path, a, .limited(512 * 1024 * 1024));
    var d = try wire.Decoder.open(a, bytes, ksf.layout);
    const opts = try d.one(Options);
    const heads = try d.read(Header);
    const rows = try d.read(Unit);
    const before = try d.read(diag.Diagnostic);
    const packs = try d.one(std_pack.Opened);
    try d.end();
    const headers = try a.alloc(C.Header, heads.len);
    for (heads, headers) |h, *dst| dst.* = try h.restore(a, opts.target);
    const typed = try a.create(checker.Typed);
    typed.* = .{ .arena = a };
    const units = try a.alloc(checker.Unit, rows.len);
    for (rows, units) |*row, *u| {
        if (row.header) |k| if (k >= headers.len) return error.BadFixture;
        u.* = .{ .src = &row.src, .file = row.file, .c = if (row.header) |k| &headers[k] else null, .typed = if (row.typed) typed else null };
    }
    var packages: package.PackageRows = .{};
    for (opts.package_rows) |*p| _ = try packages.intern(a, p);
    for (units) |u| if (u.src.package) |k| {
        if (if (k == .root) packages.root == null else @backingInt(k) > packages.dependencies.items.len) return error.BadFixture;
    };
    const prefix = if (opts.require_std) try library_units.fixturePrefix(a, io, env, opts.target, opts.std_bound) else null;
    return .{
        .units = units,
        .diags = .{ .arena = a, .items = .fromOwnedSlice(before) },
        .std_modules = opts.std_modules,
        .library = opts.library,
        .opts = .{
            .packages = packages,
            .std_prefix = prefix,
            .std_link = opts.std_link,
            .pack = try std_pack.Installed.reopen(a, io, packs),
            .target = opts.target,
            .purpose = opts.purpose,
            .main_roots = opts.main_roots,
            .require_std = opts.require_std,
            .export_facts = opts.export_facts,
            .every = opts.every,
            .emit = opts.emit,
        },
    };
}

pub fn replay(a: A, io: Io, env: *const std.process.Environ.Map, path: []const u8, declarations: []const u8, out: *Io.Writer) !void {
    var input = try load(a, io, env, path);
    var restore = try Restore.read(a, io, declarations);
    input.opts.declarations = .{ .context = &restore, .ready = Restore.bind };
    const module = try checker.check(a, input.units, input.std_modules, &input.diags, input.opts, input.library);
    try diagnostics(out, module != null, input.diags.items.items);
}

pub fn result(sink: wire.Sink, index: usize, emitted: bool, diags: []const diag.Diagnostic) !void {
    var arena: std.heap.ArenaAllocator = .init(@import("../arena_backing.zig").allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try std.fmt.allocPrint(a, "{s}/front-{d}.tsv", .{ sink.dir, index });
    var file = try Io.Dir.cwd().createFileAtomic(sink.io, path, .{});
    defer file.deinit(sink.io);
    var buf: [8192]u8 = undefined;
    var stream = file.file.writerStreaming(sink.io, &buf);
    try diagnostics(&stream.interface, emitted, diags);
    try stream.interface.flush();
    try file.link(sink.io);
}

fn diagnostics(out: *Io.Writer, emitted: bool, diags: []const diag.Diagnostic) !void {
    try out.print("checker-result\t1\t{}\n", .{emitted});
    for (diags, 0..) |d, i| {
        try out.print("diagnostic\t{d}\t{x}\t{d}\t{d}\t{x}\t{}\t{x}\t{x}\n", .{ i, d.file, d.line, d.col, d.name, d.warning, d.message, d.fix orelse "" });
        for (d.edit) |piece| try out.print("edit\t{d}\t{x}\t{d}\t{d}\t{x}\n", .{ i, piece.file orelse d.file, piece.start, piece.end, piece.text });
    }
}

test "local dependencies keep their paths from each other" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const P = struct {
        fn local(name: []const u8, dir: []const u8) package.Package {
            return .{ .name = name, .dep = true, .public = &.{}, .deps = &.{}, .dir = dir, .local = name };
        }
    };
    const Case = struct { from: []const u8, to: []const u8, fix: []const u8 };
    for ([_]Case{
        .{ .from = "/w/app/local/consumer", .to = "/w/app/local/provider", .fix = "../provider" },
        .{ .from = "/w/app/local/consumer", .to = "/w/app/local/consumer/inner", .fix = "inner" },
        .{ .from = "/w/app/local/consumer/inner", .to = "/w/app/local/consumer", .fix = ".." },
        .{ .from = "/w/app/local/con", .to = "/w/app/local/consumer", .fix = "../consumer" },
        .{ .from = "/w/a/b/c", .to = "/w/x", .fix = "../../../x" },
    }) |c| {
        var from = P.local("from", c.from);
        var to = P.local("to", c.to);
        const git: package.Package = .{ .name = "git", .dep = true, .public = &.{}, .deps = &.{}, .dir = "/cache/deps/git" };
        const deps = [_]*const package.Package{ &from, &git, &to };
        const root = localRoot(&deps);
        const fix = try from.dependencyFix(&to, arena);
        const portable = [_]package.Package{ portablePackage(&from, root), portablePackage(&to, root) };
        try std.testing.expectEqualStrings(fix, try portable[0].dependencyFix(&portable[1], arena));
        try std.testing.expect(std.mem.indexOf(u8, fix, c.fix) != null);
        try std.testing.expect(!std.fs.path.isAbsolute(portable[0].dir) and !std.fs.path.isAbsolute(portable[1].dir));
        try std.testing.expectEqualStrings("", portablePackage(&git, root).dir);
    }
}
