//! Read a package's `c.h` with Aro into the declaration table used by the checker and C side file.
//! The reader writes a table with no Aro types.
//!
//! The header is read as the C compiler reads it, by its search path: `CPATH` as `-I`,
//! `C_INCLUDE_PATH` as `-isystem`, then Aro's builtin headers, which `kova` carries
//! (`vendor/aro/builtin_headers.zig`), then the system's, which the caller gives
//! (`src/c_build/includes.kova`). For another target than the host, never `CPATH` or
//! `C_INCLUDE_PATH`, which name the host compiler's directories. Aro's view of the compiler is
//! its own (its `__GNUC__`, no `__clang__`), neither GCC's nor Clang's: where a header says
//! something else to each, the side file's assertions find it (see `c_side.zig`).
//!
//! A `#define` is evaluated only when the program names it, as cgo asks the C compiler: after
//! `c.h` is preprocessed, a line per such macro, `static const __typeof__(NAME) *__kova_t_<i>, __kova_m_<i> =
//! NAME;`, is preprocessed after it, and the parser folds the value. An error on a line of it
//! means the macro isn't an expression. A macro whose expansion there is one name is the
//! typedef, function or variable of that name, however many macros and `##` it takes to reach it.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const aro = @import("aro");
const builtin_headers = @import("aro_headers");
const Target = @import("target.zig").Target;
const host = @import("host/target.zig");
const QualType = aro.QualType;
const Node = aro.Tree.Node;
const profile = @import("c_header_profile.zig");
const Profile = @import("c_header_wire.zig").Profile;
const Table = @import("c_header_table.zig").Table;
const CType = @import("c_header_table.zig").CType;
const FnType = @import("c_header_table.zig").FnType;
const Function = @import("c_header_table.zig").Function;
const Typedef = @import("c_header_table.zig").Typedef;
const Record = @import("c_header_table.zig").Record;
const Constant = @import("c_header_table.zig").Constant;
const Value = @import("c_header_table.zig").Value;
const Macro = @import("c_header_table.zig").Macro;
const Global = @import("c_header_table.zig").Global;
const Enum = @import("c_header_table.zig").Enum;
const Where = @import("c_header_table.zig").Where;
const Error = @import("c_header_table.zig").Error;

const numberText = @import("c_header_table.zig").numberText;
const probe_path = "<kova-macros>";
const probe_prefix = "__kova_m_";
const type_prefix = "__kova_t_";

/// The C name of `label`, an asm label, which names a symbol of `target`'s objects: without
/// the target's symbol prefix. A label without it, which no C name gives on that target,
/// stays as written, and the link names the symbol it lacks.
fn cName(target: Target, label: []const u8) []const u8 {
    const prefix = target.symbolPrefix();
    return if (prefix.len != 0 and std.mem.startsWith(u8, label, prefix)) label[prefix.len..] else label;
}

pub const InputTrace = aro.Compilation.InputTrace;

pub const Environment = struct {
    includes: []const []const u8,
    cpath: ?[]const u8,
    c_include_path: ?[]const u8,
    source_date_epoch: ?[]const u8,
};

/// Both the table and Aro's scratch live until the caller has encoded the result.
pub fn read(arena: Allocator, io: Io, environment: ?Environment, target: Target, path: []const u8, text: ?[]const u8, names: []const []const u8, trace: ?InputTrace, used: ?*Profile) !Table {
    const native = environment != null and target.eql(host.target);
    // The first error in the header ends the reading: Aro's guesses after one give errors that the
    // fix of the first removes, and types that nothing here could use.
    var diagnostics: aro.Diagnostics = .{ .output = .{ .to_list = .{ .arena = .init(arena), .last = headerError } } };
    var comp = try aro.Compilation.init(.{ .gpa = arena, .arena = arena, .io = io, .diagnostics = &diagnostics, .environ_map = null });
    if (environment) |env| comp.environment.source_date_epoch = env.source_date_epoch;
    comp.input_trace = trace;
    var driver: aro.Driver = .{ .comp = &comp, .diagnostics = &diagnostics, .aro_name = "aro" };
    // Open the primary source ourselves: a path isn't a command-line option, and
    // the caller needs to distinguish an absent header from a reader failure.
    const source = if (text) |t| try comp.addSourceFromBuffer(path, t) else comp.addSourceFromPath(path) catch |err| switch (err) {
        error.FileNotFound => return error.NoHeader,
        else => |e| return e,
    };
    var macro_buf: std.ArrayList(u8) = .empty;
    var discard_buf: [64]u8 = undefined;
    var discarding: Io.Writer.Discarding = .init(&discard_buf);
    var args: std.ArrayList([]const u8) = .empty;
    try args.appendSlice(arena, &.{ "aro", "-std=gnu11", "-nostdinc" });
    // Native include paths do not imply a native CPU or OS version: Apple Clang
    // targets the first Apple Silicon Mac and the package deployment floor.
    if (!native or profile.cpu(target) != null) {
        try args.append(arena, try std.fmt.allocPrint(arena, "--target={s}", .{profile.triple(target, false)}));
        if (profile.cpu(target)) |cpu| try args.append(arena, try std.fmt.allocPrint(arena, "-mcpu={s}", .{cpu}));
        // Bionic declares `ioctl` twice, by Clang's `overloadable`, with an `int` and an `unsigned` request, unless asked
        // not to. The declaration left is right for both: each is the symbol `ioctl`, and passes the same 32 bits.
        if (target.os == .android) try args.append(arena, "-DBIONIC_IOCTL_NO_SIGNEDNESS_OVERLOAD");
    }
    if (target.os == .ios or target.os == .ios_simulator or target.os == .macos) try args.append(arena, "-fblocks");
    _ = try driver.parseArgs(&discarding.writer, &macro_buf, args.items);
    const command_line = try comp.addSourceFromOwnedBuffer("<command line>", try macro_buf.toOwnedSliceSentinel(arena, 0), .user);
    if (used) |p| p.* = try inspect(arena, io, environment, target, if (native) .{
        .cpu = comp.target.cpu,
        .os = comp.target.os,
        .abi = comp.target.abi,
        .ofmt = comp.target.ofmt,
        .dynamic_linker = comp.target.dynamic_linker,
    } else null);
    try searchPath(&comp, arena, environment, native, if (used) |p| p.includes else null);

    var r: Reader = .{ .arena = arena, .comp = &comp, .table = .{ .target = target } };
    // Null where an error ended the reading.
    const probed = r.declarations(&diagnostics, driver.system_defines, source, command_line, names) catch |err| switch (err) {
        error.FatalError => null,
        else => |e| return e,
    };
    return r.finish(&diagnostics, probed);
}

/// Whether an error in a probe is the header's: a declaration it doesn't finish runs on into the
/// probe. After one the header is parsed again without the probe, and if that fails, its error, at
/// the header's end, takes the place of the probe's.
fn unfinished(pp: *aro.Preprocessor, diagnostics: *aro.Diagnostics, probe_start: u32, eof: anytype) !bool {
    const messages = &diagnostics.output.to_list.messages;
    for (messages.items) |msg| {
        if (isError(msg)) break;
    } else return false;
    const probed = messages.*;
    messages.* = .empty;
    // The tree in hand reads the tokens it was parsed from.
    const tokens = pp.tokens;
    pp.tokens = try tokens.clone(pp.comp.gpa);
    defer pp.tokens = tokens;
    pp.tokens.shrinkRetainingCapacity(probe_start);
    try pp.addToken(eof);
    _ = aro.Parser.parse(pp) catch |err| switch (err) {
        error.FatalError => return true,
        else => |e| return e,
    };
    messages.* = probed;
    return false;
}

/// Preprocesses `source`, after the builtin macros and the command line's, as
/// `Preprocessor.preprocessSources` does, leaving out its end: the probe comes after it.
fn preprocess(pp: *aro.Preprocessor, source: aro.Source, builtin_macros: aro.Source, command_line: aro.Source) !void {
    try pp.addIncludeStart(source.id);
    pp.include_depth = 1;
    try pp.addIncludeStart(builtin_macros.id);
    _ = try pp.preprocess(builtin_macros);
    try pp.addIncludeStart(command_line.id);
    _ = try pp.preprocess(command_line);
    pp.include_depth = 0;
    try pp.addIncludeResume(source.id, 0, 1);
    _ = try pp.preprocess(source);
}

/// An inspection without a header predicts the profile for a cache lookup. On an actual
/// read, `resolved` is the native target the Aro driver selected.
pub fn inspect(a: Allocator, io: Io, env: ?Environment, target: Target, resolved: ?std.Target) !Profile {
    const native = env != null and target.eql(host.target);
    const dirs = if (env) |e| e.includes else &.{};
    const includes = try a.alloc(Profile.Include, dirs.len);
    for (dirs, includes) |dir, *include| {
        include.* = .{ .path = dir, .present = includePresent(io, dir) };
    }
    return .{
        .triple = profile.triple(target, native),
        .cpu = if (native and profile.cpu(target) == null) try .of(a, resolved orelse try host.nativeTarget(io)) else null,
        .includes = includes,
    };
}

fn includePresent(io: Io, path: []const u8) bool {
    Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

/// When recording the profile, use exactly the availability checks it recorded.
fn searchPath(comp: *aro.Compilation, gpa: Allocator, env: ?Environment, native: bool, inspected: ?[]const Profile.Include) !void {
    const Include = aro.Compilation.Include;
    var list: std.ArrayList(Include) = .empty;
    if (native) {
        if (env.?.cpath) |v| try pathList(gpa, &list, v, .normal);
        if (env.?.c_include_path) |v| try pathList(gpa, &list, v, .system);
    }
    try list.append(gpa, .{ .kind = .system, .path = builtin_headers.dir });
    if (env) |e| for (e.includes, 0..) |path, i| {
        const present = if (inspected) |dirs| dirs[i].present else includePresent(comp.io, path);
        if (!present) continue;
        const framework = comp.target.os.tag.isDarwin() and std.mem.endsWith(u8, path, "/System/Library/Frameworks");
        try list.append(gpa, .{ .kind = if (framework) .system_framework else .system, .path = path });
    };
    comp.search_path = list;
    for (builtin_headers.headers) |h| {
        const p = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ builtin_headers.dir, h.name });
        _ = try comp.addSourceFromOwnedBuffer(p, try gpa.dupeSentinel(u8, h.text, 0), .system);
    }
}

/// Adds each directory of `value`, a list as `PATH` is one, where an empty one is the current
/// directory, as GCC reads `CPATH`.
fn pathList(gpa: Allocator, list: *std.ArrayList(aro.Compilation.Include), value: []const u8, kind: aro.Compilation.Include.Kind) !void {
    var it = std.mem.splitScalar(u8, value, std.fs.path.delimiter);
    while (it.next()) |dir| try list.append(gpa, .{ .kind = kind, .path = if (dir.len == 0) "." else dir });
}

fn named(names: []const []const u8, name: []const u8) bool {
    for (names) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

/// The names of `tokens`, an object-like macro's, where they are names joined by `.`, as
/// after the `.` of a struct value: `st_mtim.tv_sec`; else empty.
fn fieldPath(arena: Allocator, pp: *aro.Preprocessor, tokens: anytype) ![]const []const u8 {
    if (tokens.len % 2 == 0) return &.{};
    for (tokens, 0..) |t, k| {
        const want: @TypeOf(t.id) = if (k % 2 == 0) .identifier else .period;
        if (t.id != want) return &.{};
    }
    const out = try arena.alloc([]const u8, tokens.len / 2 + 1);
    for (out, 0..) |*o, k| o.* = try arena.dupe(u8, pp.tokSlice(tokens[2 * k]));
    return out;
}

/// Why the tokens of an object-like macro can't be an expression, or null when they may be.
fn expressionless(tokens: anytype) !?[]const u8 {
    if (tokens.len == 0) return "empty";
    var depth: i32 = 0;
    for (tokens) |t| switch (t.id) {
        .l_paren, .l_bracket => depth += 1,
        .r_paren, .r_bracket => depth -= 1,
        .semicolon, .l_brace, .r_brace => return "not an expression",
        else => {},
    };
    if (depth != 0) return "not an expression";
    return null;
}

const Reader = struct {
    arena: Allocator,
    comp: *aro.Compilation,
    tree: *const aro.Tree = undefined,
    table: Table,
    /// Append record enums after macro shadowing: renamed swaps the last
    /// constant into each hole, so adding them earlier can reorder unrelated names.
    record_enums: std.ArrayList(Node.Index) = .empty,
    /// The typedef that names each anonymous struct or union, by the record's name.
    named_by: std.StringHashMapUnmanaged([]const u8) = .empty,
    /// While a record's field is read: the name and the C a struct or union with no name of
    /// its own there is given (see `Table.records`), `c_type` how C reaches the field from
    /// a null pointer to its holder, null where it can't.
    anon: ?struct { spelling: []const u8, c_type: ?[]const u8, at: Node.Index } = null,

    fn str(r: *Reader, comptime fmt: []const u8, args: anytype) ![]const u8 {
        return std.fmt.allocPrint(r.arena, fmt, args);
    }

    fn where(r: *Reader, i: Node.Index) Where {
        return whereOf(r.comp, i.loc(r.tree));
    }

    /// `qt` as C writes it, or with `name` declared as one: `int (*)(int)` for `(*)`.
    fn spelled(r: *Reader, qt: QualType, name: ?[]const u8) ![]const u8 {
        if (qt.isInvalid()) return "(invalid)";
        var a: Io.Writer.Allocating = .init(r.arena);
        if (name) |n| try qt.printNamed(n, r.comp, &a.writer) else try qt.print(r.comp, &a.writer);
        return a.written();
    }

    /// The type `func`, of function type `qt` (see `FnType`).
    fn fnType(r: *Reader, qt: QualType, func: aro.Type.Func) error{ OutOfMemory, WriteFailed }!*const FnType {
        const comp = r.comp;
        const params = try r.arena.alloc(CType, func.params.len);
        const c_params = try r.arena.alloc([]const u8, func.params.len);
        const names = try r.arena.alloc([]const u8, func.params.len);
        var head: Io.Writer.Allocating = .init(r.arena);
        try head.writer.writeAll("\x01(");
        var primitive_abi = r.primitiveAbi(func.return_type, false);
        for (params, c_params, names, func.params, 0..) |*p, *cp, *n, q, k| {
            p.* = try r.ctype(q.qt);
            primitive_abi = primitive_abi and r.primitiveAbi(q.qt, false);
            cp.* = try r.spelled(q.qt.unqualified(), null);
            n.* = if (q.name_tok == 0) "" else try r.arena.dupe(u8, q.name.lookup(comp));
            if (k > 0) try head.writer.writeAll(", ");
            try head.writer.writeAll(try r.spelled(q.qt.unqualified(), try std.fmt.allocPrint(r.arena, "a{d}", .{k})));
        }
        try head.writer.writeAll(if (func.kind == .variadic) (if (func.params.len == 0) "...)" else ", ...)") else if (func.params.len == 0) "void)" else ")");
        const t = try r.arena.create(FnType);
        t.* = .{
            .params = params,
            .result = try r.ctype(func.return_type),
            .c_params = c_params,
            .c_result = try r.spelled(func.return_type.unqualified(), null),
            .names = names,
            .variadic = func.kind == .variadic,
            .spelling = try r.spelled(qt.unqualified(), "(*)"),
            .declarator = try r.spelled(func.return_type.unqualified(), head.written()),
            .convention = func.cc != .default and func.cc != .cdecl,
            .primitive_abi = primitive_abi,
        };
        return t;
    }

    /// Whether `qt` needs no restatement or scalar conversion in the generated ABI.
    /// Follow typedefs, but not enums: Clang's indirect-call check distinguishes the
    /// enum from its compatible integer type.
    fn primitiveAbi(r: *const Reader, qt: QualType, pointee: bool) bool {
        if (qt.isInvalid() or (pointee and (qt.@"volatile" or qt.restrict))) return false;
        const comp = r.comp;
        return switch (qt.type(comp)) {
            .typedef => |t| r.primitiveAbi(t.base, pointee),
            .typeof => |t| r.primitiveAbi(t.base, pointee),
            .pointer => |p| r.primitiveAbi(p.child, true),
            .func => |f| func: {
                if (!r.primitiveAbi(f.return_type, false)) break :func false;
                for (f.params) |p| if (!r.primitiveAbi(p.qt, false)) break :func false;
                break :func true;
            },
            .void, .bool => true,
            .float => |f| f == .float or f == .double,
            .int => |i| int: {
                if (i == .char or i == .int128 or i == .uint128) break :int true;
                const bits = i.bits(comp);
                const sign = qt.signedness(comp);
                const signed: QualType = switch (bits) {
                    8 => .schar,
                    16 => comp.type_store.int16,
                    32 => .int,
                    64 => comp.type_store.int64,
                    else => break :int false,
                };
                const fixed = if (sign == .signed) signed else signed.makeIntUnsigned(comp) catch break :int false;
                const is_fixed = qt.eql(fixed, comp);
                if (bits != comp.target.ptrBitWidth()) break :int is_fixed;
                // At a pointer's width an integer is that of `u64` or of `usize`. At 64 bits it
                // must be both. At 32, `int` and `long` are two types, and none is both.
                const sized = if (sign == .signed) comp.type_store.ptrdiff else comp.type_store.size;
                const is_sized = qt.eql(sized, comp);
                break :int if (bits == 64) is_fixed and is_sized else is_fixed or is_sized;
            },
            else => false,
        };
    }

    /// The declarations at the top of the header and what it includes.
    fn decls(r: *Reader) !void {
        const tree = r.tree;
        const comp = r.comp;
        // For `Table.symbols`: each function and variable a declaration defines, then each
        // that one makes `static` or `inline`, which defines no symbol of its own.
        var defined: std.StringArrayHashMapUnmanaged(void) = .empty;
        var unlinked: std.StringHashMapUnmanaged(void) = .empty;
        // The typedef that names each anonymous record or enum, first.
        const named_by = &r.named_by;
        for (tree.root_decls.items) |i| switch (i.get(tree)) {
            .typedef => |td| {
                const name = switch (td.qt.base(comp).type) {
                    .@"struct", .@"union" => |rec| rec.name.lookup(comp),
                    else => continue,
                };
                if (name.len > 0 and name[0] == '(' and td.qt.type(comp) != .typedef) {
                    const gop = try named_by.getOrPut(r.arena, name);
                    if (!gop.found_existing) gop.value_ptr.* = tree.tokSlice(td.name_tok);
                }
            },
            else => {},
        };
        for (tree.root_decls.items) |i| switch (i.get(tree)) {
            .function => |f| {
                const name = tree.tokSlice(f.name_tok);
                if (f.body != null) try defined.put(r.arena, name, {});
                if (f.static or f.@"inline") try unlinked.put(r.arena, name, {});
                const func = f.qt.get(comp, .func) orelse continue;
                const gop = try r.table.functions.getOrPut(r.arena, name);
                // A later declaration may be the definition.
                if (gop.found_existing) {
                    if (f.body != null) gop.value_ptr.defined = true;
                    continue;
                }
                const params = try r.arena.alloc(CType, func.params.len);
                const c_params = try r.arena.alloc([]const u8, func.params.len);
                for (params, c_params, func.params) |*p, *cp, q| {
                    p.* = try r.ctype(q.qt);
                    cp.* = try r.spelled(q.qt.unqualified(), null);
                    // C fills it from a value of any of its members' types.
                    if (q.qt.hasAttribute(tree, .transparent_union)) p.* = .{ .unsupported = "a `transparent_union`" };
                }
                const label = tree.attr_map.getAttribute(i, .asm_label);
                gop.value_ptr.* = .{
                    .params = params,
                    .result = try r.ctype(func.return_type),
                    .c_params = c_params,
                    .c_result = try r.spelled(func.return_type.unqualified(), null),
                    .variadic = func.kind == .variadic,
                    .old_style = func.kind == .old_style,
                    .defined = f.body != null,
                    .symbol = if (label) |a| try r.arena.dupe(u8, cName(r.table.target, std.mem.trimEnd(u8, a.args.asm_label.name.toBytes(comp), "\x00"))) else gop.key_ptr.*,
                    .c_type = try r.spelled(f.qt, "(*)"),
                    .type = try r.fnType(f.qt, func),
                    .at = r.where(i),
                };
            },
            .typedef => |td| {
                if (td.implicit) continue;
                const name = tree.tokSlice(td.name_tok);
                const anon = named_by.get(switch (td.qt.base(comp).type) {
                    .@"struct", .@"union" => |rec| rec.name.lookup(comp),
                    else => "",
                });
                var t: CType = if (anon != null and std.mem.eql(u8, anon.?, name)) .{ .record = name } else try r.ctype(td.qt);
                // `td.qt` is what it stands for: a type that names `size_t` passes through it.
                if (t == .int and std.mem.eql(u8, name, "size_t")) t.int.size = true;
                try r.table.typedefs.put(r.arena, name, .{ .type = t, .c_type = try r.spelled(td.qt, null), .at = r.where(i) });
                if (anon != null and std.mem.eql(u8, anon.?, name)) try r.record(td.qt, name, name, i);
            },
            .struct_decl, .union_decl => |c| try r.recordDecl(i, c),
            .enum_decl => |c| try r.enumConstants(i, c, &.{}),
            .variable => |v| {
                if (std.mem.eql(u8, comp.getSource(i.loc(tree).id).path, probe_path)) continue;
                const name = tree.tokSlice(v.name_tok);
                switch (v.storage_class) {
                    .static => try unlinked.put(r.arena, name, {}),
                    .@"extern" => if (v.initializer != null) try defined.put(r.arena, name, {}),
                    // A tentative definition too, as `int n;`.
                    else => try defined.put(r.arena, name, {}),
                }
                const array = v.qt.is(comp, .array);
                const returned = if (array) try v.qt.decay(comp) else v.qt;
                const gop = try r.table.globals.getOrPut(r.arena, name);
                // A label stays with the declarations after it, as C keeps it.
                const label = tree.attr_map.getAttribute(i, .asm_label);
                const symbol = if (label) |a| try r.arena.dupe(u8, cName(r.table.target, std.mem.trimEnd(u8, a.args.asm_label.name.toBytes(comp), "\x00"))) else if (gop.found_existing) gop.value_ptr.symbol else gop.key_ptr.*;
                gop.value_ptr.* = .{
                    .c_type = try r.spelled(returned.unqualified(), null),
                    .fixed = if (array) "an array" else if (v.qt.@"const" or v.qt.base(comp).qt.@"const") "`const`" else null,
                    .at = r.where(i),
                    .symbol = symbol,
                };
            },
            else => {},
        };
        var statics = unlinked.keyIterator();
        while (statics.next()) |name| if (r.table.globals.getPtr(name.*)) |g| {
            g.symbol = null;
        };
        var symbols: std.ArrayList([]const u8) = .empty;
        for (defined.keys()) |name| if (!unlinked.contains(name)) try symbols.append(r.arena, name);
        r.table.symbols = symbols.items;
    }

    /// Each object-like macro among `names`, which C expands before it reads a declaration
    /// of the name: one whose expansion, its probe's, is a function's name, as `#define
    /// deflate z_deflate` or pcre2's `#define pcre2_config PCRE2_SUFFIX(pcre2_config_)`, is
    /// that function, its symbol included; any other hides a function of its name, which a
    /// call in C doesn't reach. One that expands to a variable's name, as macOS's `#define
    /// stderr __stderrp`, is that variable, as glibc's `stderr` is one of its own name.
    /// A typedef name likewise names the same type, as zlib's `z_off_t` for `off_t`.
    fn renamed(r: *Reader, names: []const []const u8, probed: []const []const u8, probe_start: u32) !void {
        const tree = r.tree;
        const ids = tree.tokens.items(.id);
        var expanded: std.StringHashMapUnmanaged([]const u8) = .empty;
        // Each probe's name, after its `__typeof__(…)`, then `=` and the expansion.
        for (probe_start..ids.len) |i| {
            if (ids[i] != .identifier) continue;
            const k = probeIndex(tree, @intCast(i), probe_prefix) orelse continue;
            if (expandedName(tree, @intCast(i))) |to| try expanded.put(r.arena, probed[k], to);
        }
        for (names) |n| {
            const name = r.table.macros.getKey(n) orelse continue;
            if (r.table.macros.get(name).?.function_like) continue;
            const target = expanded.get(name);
            if (if (target) |t| r.table.functions.get(t) else null) |f| {
                try r.table.functions.put(r.arena, name, f);
            } else _ = r.table.functions.swapRemove(name);
            if (if (target) |t| r.table.typedefs.get(t) else null) |td| {
                try r.table.typedefs.put(r.arena, name, td);
            } else _ = r.table.typedefs.swapRemove(name);
            if (if (target) |t| r.table.globals.get(t) else null) |g| {
                try r.table.globals.put(r.arena, name, g);
            } else _ = r.table.globals.swapRemove(name);
            // Only a folded probe can supply a constant under the macro's name.
            _ = r.table.constants.swapRemove(name);
        }
    }

    fn recordDecl(r: *Reader, i: Node.Index, c: Node.ContainerDecl) error{ OutOfMemory, WriteFailed }!void {
        // Aro nests these declarations under the enclosing record, even an
        // anonymous one. Its members don't introduce a scope for tags or enumerators.
        for (c.fields) |node| switch (node.get(r.tree)) {
            .struct_decl, .union_decl => |nested| try r.recordDecl(node, nested),
            .enum_decl => try r.record_enums.append(r.arena, node),
            else => {},
        };
        const rec = c.container_qt.getRecord(r.comp) orelse return;
        if (rec.isAnonymous(r.comp)) return;
        const spelling = try r.spelled(c.container_qt.unqualified(), null);
        try r.record(c.container_qt, spelling, spelling, i);
    }

    /// Records the struct or union `qt` as `spelling`, which C writes as `c_type` (see
    /// `Record.c_type`), and each it holds with no name of its own, the type of a field.
    fn record(r: *Reader, qt: QualType, spelling: []const u8, c_type: ?[]const u8, at: Node.Index) error{ OutOfMemory, WriteFailed }!void {
        const comp = r.comp;
        const rec = qt.getRecord(comp) orelse return;
        const layout = rec.layout orelse return;
        if (r.table.records.contains(spelling)) return;
        const fields = try r.arena.alloc(Record.Field, rec.fields.len);
        for (fields, rec.fields, 0..) |*f, g, k| {
            const name = if (g.name_tok == 0) "" else try r.arena.dupe(u8, g.name.lookup(comp));
            // A record with no name of its own, the field's type, is named after it.
            const saved = r.anon;
            defer r.anon = saved;
            r.anon = .{
                .spelling = if (name.len > 0) try r.str("{s}.{s}", .{ spelling, name }) else try r.str("{s}.{d}", .{ spelling, k }),
                .c_type = if (name.len == 0) null else if (c_type) |ct| try r.str("(({s} *)0)->{s}", .{ ct, name }) else null,
                .at = at,
            };
            f.* = .{
                .name = name,
                // On Linux a call passes a small record by which eight bytes hold what, and C may be either's.
                .type = if (layout.disputed != 0 and g.bit_width != .null) .{ .unsupported = "a type that GCC and Clang place differently" } else try r.ctype(g.qt),
                .offset_bits = g.layout.offset_bits,
                .bits = g.bit_width.unpack(),
                .size = g.qt.sizeofOrNull(comp) orelse 0,
                // A type C refused, as an array past its size limit, has an error already.
                .alignment = if (g.qt.isInvalid()) 1 else g.qt.base(comp).qt.unqualified().alignof(comp),
                .@"volatile" = g.qt.@"volatile",
                .c_type = try r.spelled(g.qt.unqualified(), null),
                .plain = try r.plain(g.qt),
            };
        }
        try r.table.records.put(r.arena, spelling, .{
            .@"union" = qt.is(comp, .@"union"),
            .size = layout.size_bits / 8,
            .alignment = qt.alignof(comp),
            .natural_alignment = layout.natural_alignment_bits / 8,
            .fields = fields,
            .at = r.where(at),
            .c_type = c_type,
        });
    }

    /// The type `qt`, or an array's item type, as C writes it with no name a header
    /// declares, where it has no row of the first table (see `Record.Field.plain`).
    fn plain(r: *Reader, qt: QualType) error{ OutOfMemory, WriteFailed }!?[]const u8 {
        const comp = r.comp;
        if (qt.isInvalid()) return null;
        const cur = qt.base(comp);
        return switch (cur.type) {
            .array => |a| r.plain(a.elem),
            .int => |i| switch (i) {
                .int128 => "__int128",
                .uint128 => "unsigned __int128",
                else => null,
            },
            .float => |f| switch (f) {
                .long_double => "long double",
                else => null,
            },
            .complex => |c| switch (c.base(comp).type) {
                .float => |f| switch (f) {
                    .float => "_Complex float",
                    .double => "_Complex double",
                    .long_double => "_Complex long double",
                    else => null,
                },
                else => null,
            },
            .atomic => |inner| numberText(try r.ctype(inner)),
            .vector => |v| if (numberText(try r.ctype(v.elem))) |item| try r.str("{s} __attribute__((vector_size({d})))", .{ item, cur.qt.sizeof(comp) }) else null,
            else => null,
        };
    }

    fn enumConstants(r: *Reader, i: Node.Index, c: Node.ContainerDecl, shadowed: []const []const u8) !void {
        const comp = r.comp;
        if (c.container_qt.get(comp, .@"enum")) |e| if (!e.isAnonymous(comp) and e.tag != null) {
            // By its name: Aro writes an enum of a fixed type as `enum small: unsigned char`.
            try r.table.enums.put(r.arena, try r.str("enum {s}", .{e.name.lookup(comp)}), .{ .type = try r.ctype(e.tag.?), .at = r.where(i) });
        };
        for (c.fields) |node| {
            const field = switch (node.get(r.tree)) {
                .enum_field => |f| f,
                else => continue,
            };
            const v = r.tree.value_map.get(node) orelse continue;
            const n = v.toInt(i128, comp) orelse @as(i128, @bitCast(v.toInt(u128, comp) orelse continue));
            const name = r.tree.tokSlice(field.name_tok);
            if (r.table.macros.get(name)) |m| if (!m.function_like and named(shadowed, name)) continue;
            try r.table.constants.put(r.arena, name, .{
                .value = .{ .int = n },
                .at = r.where(node),
                .kind = .enumerator,
                .type = try r.ctype(field.qt),
                .c_type = try r.spelled(field.qt, null),
            });
        }
    }

    /// The values of the macros probed, `probed` by index; why each that has none hasn't.
    fn macroValues(r: *Reader, probed: []const []const u8) !void {
        const comp = r.comp;
        const tree = r.tree;
        for (tree.root_decls.items) |i| switch (i.get(tree)) {
            .variable => |v| {
                if (!std.mem.eql(u8, comp.getSource(i.loc(tree).id).path, probe_path)) continue;
                // Keep the typeof operand even when the initializer isn't an expression
                // and Aro drops the second declarator. A pointer also works for void
                // and incomplete types. Only a single typedef name gets a type row.
                if (probeIndex(tree, v.name_tok, type_prefix)) |k| {
                    if (v.qt.isPointer(comp)) switch (v.qt.childType(comp).type(comp)) {
                        .typeof => |t| if (t.expr == null and !r.table.typedefs.contains(probed[k])) {
                            r.table.macros.getPtr(probed[k]).?.why = "a type";
                        },
                        else => {},
                    };
                    continue;
                }
                const k = probeIndex(tree, v.name_tok, probe_prefix) orelse continue;
                const name = probed[k];
                const m = r.table.macros.getPtr(name).?;
                if (m.why != null) continue;
                // An error in the probe, which `finish` gives as the reason.
                if (v.qt.isInvalid()) continue;
                const qt = switch (v.qt.type(comp)) {
                    .typeof => |t| t.base,
                    else => v.qt,
                };
                m.c_type = try r.spelled(qt.unqualified(), null);
                const init = v.initializer orelse continue;
                // A string: a `char` array a string literal sets.
                if (v.qt.is(comp, .array) or v.qt.isPointer(comp)) {
                    var n = init;
                    while (true) switch (n.get(tree)) {
                        .cast => |cst| n = cst.operand,
                        .paren_expr => |u| n = u.operand,
                        else => break,
                    };
                    if (n.get(tree) == .string_literal_expr and n.qt(tree).childType(comp).sizeof(comp) == 1) {
                        const bytes = tree.value_map.get(n).?.toBytes(comp);
                        try r.define(name, .{ .string = try r.arena.dupe(u8, bytes[0 .. bytes.len - 1]) }, qt);
                    } else m.why = if (qt.isPointer(comp) and qt.childType(comp).is(comp, .func)) "a function pointer" else "a pointer";
                    continue;
                }
                const val = valueOf(tree, init) orelse {
                    m.why = "not a constant";
                    continue;
                };
                if (qt.isInt(comp) and qt.isRealInt(comp)) {
                    try r.define(name, .{ .int = val.toInt(i128, comp) orelse @bitCast(val.toInt(u128, comp) orelse continue) }, qt);
                } else if (qt.isFloat(comp) and qt.isRealInt(comp) == false) {
                    try r.define(name, .{ .float = val.toFloat(f64, comp) }, qt);
                } else m.why = "not a number or a string";
            },
            else => {},
        };
    }

    fn define(r: *Reader, name: []const u8, value: Value, qt: QualType) !void {
        try r.table.constants.put(r.arena, name, .{ .value = value, .at = r.table.macros.get(name).?.at, .kind = .define, .type = try r.ctype(qt), .c_type = try r.spelled(qt.unqualified(), null) });
    }

    /// Classifies Aro's `qt` by the C interop types (design/c-abi.md, Calling C).
    fn ctype(r: *Reader, qt: QualType) error{ OutOfMemory, WriteFailed }!CType {
        const comp = r.comp;
        if (qt.isInvalid()) return .{ .unsupported = "a type the header got wrong" };
        // Through the typedefs, noting a `size_t` and a `va_list`.
        var size = false;
        var cur = qt;
        while (true) switch (cur.type(comp)) {
            .typedef => |t| {
                const name = t.name.lookup(comp);
                if (std.mem.eql(u8, name, "size_t")) size = true;
                if (std.mem.eql(u8, name, "va_list") or std.mem.eql(u8, name, "__gnuc_va_list") or std.mem.eql(u8, name, "__builtin_va_list")) return .{ .unsupported = "`va_list`" };
                cur = t.base;
            },
            .typeof => |t| cur = t.base,
            else => break,
        };
        return switch (cur.type(comp)) {
            .void => .void,
            .bool => .bool,
            .int => |i| switch (i) {
                .int24, .uint24 => .{ .unsupported = "a 24-bit integer" },
                else => .{ .int = .{
                    .bits = i.bits(comp),
                    .signed = cur.signedness(comp) == .signed,
                    .rank = switch (i) {
                        .char, .schar, .uchar => .byte,
                        .short, .ushort => .short,
                        .int, .uint => .int,
                        .long, .ulong => .long,
                        // Rank only distinguishes types of equal width. The 128-bit pair has no peer.
                        .long_long, .ulong_long, .int128, .uint128 => .long_long,
                        else => unreachable,
                    },
                    .char = i == .char,
                    .size = size,
                } },
            },
            .bit_int => .{ .unsupported = "`_BitInt`" },
            .float => |f| switch (f) {
                .float, .float32 => .{ .float = 32 },
                .double, .float64 => .{ .float = 64 },
                .long_double => .{ .unsupported = "`long double`" },
                else => .{ .unsupported = try r.str("`{s}`", .{try r.spelled(cur.unqualified(), null)}) },
            },
            .storage_float => .{ .unsupported = "`__mfp8`" },
            .complex => .{ .unsupported = "`_Complex`" },
            .atomic => .{ .unsupported = "`_Atomic`" },
            .vector => .{ .unsupported = "a vector type" },
            .nullptr_t => .{ .unsupported = "`nullptr_t`" },
            .block => .{ .unsupported = "a block" },
            .func => |f| if (f.kind == .old_style) .{ .unsupported = "a function type with no parameter list" } else .{ .function = try r.fnType(cur, f) },
            .pointer => |p| {
                // What it points to is no field's type.
                r.anon = null;
                // A decayed `va_list`, as a parameter holds one.
                if (p.child.getRecord(comp)) |rec| if (std.mem.eql(u8, rec.name.lookup(comp), "__va_list_tag")) return .{ .unsupported = "`va_list`" };
                const to = try r.arena.create(CType);
                to.* = try r.ctype(p.child);
                // `const` read through typedefs: `const_text *` of `typedef const char const_text`.
                var child = p.child;
                var read_only = child.@"const";
                while (true) switch (child.type(comp)) {
                    .typedef => |t| {
                        child = t.base;
                        read_only = read_only or child.@"const";
                    },
                    .typeof => |t| {
                        child = t.base;
                        read_only = read_only or child.@"const";
                    },
                    else => break,
                };
                return .{ .pointer = .{ .to = to, .@"const" = read_only, .to_c = try r.spelled(p.child.unqualified(), null) } };
            },
            .array => |a| switch (a.len) {
                .fixed, .static => |n| {
                    const item = try r.arena.create(CType);
                    // An item with no name of its own is reached as the first.
                    if (r.anon) |*x| if (x.c_type) |ct| {
                        x.c_type = try r.str("{s}[0]", .{ct});
                    };
                    item.* = try r.ctype(a.elem);
                    return .{ .array = .{ .len = n, .item = item } };
                },
                else => .{ .unsupported = "an array of no fixed length" },
            },
            // One with no name of its own, by the typedef that names it, as `div_t`.
            .@"struct", .@"union" => |rec| if (rec.isAnonymous(comp)) {
                if (r.named_by.get(rec.name.lookup(comp))) |n| return .{ .record = try r.arena.dupe(u8, n) };
                // The type of a field, named after it (see `Table.records`).
                const x = r.anon orelse return .{ .unsupported = "an anonymous struct or union" };
                r.anon = null;
                const c_type = if (x.c_type) |ct| try r.str("__typeof__({s})", .{ct}) else null;
                try r.record(cur, x.spelling, c_type, x.at);
                return .{ .record = x.spelling };
            } else .{ .record = try r.spelled(cur.unqualified(), null) },
            .@"enum" => |e| {
                const tag = e.tag orelse return .{ .unsupported = "an enum declared but not defined" };
                return r.ctype(tag);
            },
            .typeof, .typedef => unreachable,
        };
    }

    /// Reads what `source` declares. Gives the macros a probe asked the value of, by the probe's
    /// lines; null if the probe has the header's error.
    fn declarations(r: *Reader, diagnostics: *aro.Diagnostics, system_defines: @FieldType(aro.Driver, "system_defines"), source: aro.Source, command_line: aro.Source, names: []const []const u8) !?[]const []const u8 {
        const arena = r.arena;
        const comp = r.comp;
        const builtin_macros = try comp.generateBuiltinMacros(system_defines);
        var pp = try aro.Preprocessor.init(comp, .{ .base_file = source.id });
        try preprocess(&pp, source, builtin_macros, command_line);

        // Every macro the files define; the probe for those named.
        var probed: std.ArrayList([]const u8) = .empty;
        var probe: Io.Writer.Allocating = .init(arena);
        // A header that ends in the middle of a declaration fails at this one, which nothing can
        // come before, instead of taking the first probe's `static const` as its own.
        try probe.writer.writeAll("_Static_assert(1, \"\"); ");
        for (pp.defines.keys(), pp.defines.values()) |name, *macro| {
            if (macro.isBuiltin()) continue;
            const id = macro.loc.id;
            if (id == aro.Source.Id.generated or id == builtin_macros.id or id == command_line.id) continue;
            var m: Macro = .{ .function_like = macro.is_func, .params = &.{}, .at = whereOf(comp, macro.loc) };
            if (macro.is_func) {
                const params = try arena.alloc([]const u8, macro.params.len);
                for (params, macro.params) |*p, q| p.* = try arena.dupe(u8, q);
                m.params = params;
            } else m.path = try fieldPath(arena, &pp, macro.tokens);
            if (!macro.is_func and named(names, name)) {
                if (try expressionless(macro.tokens)) |why| {
                    m.why = why;
                } else {
                    try probe.writer.print("static const __typeof__({s}) *" ++ type_prefix ++ "{d}, " ++ probe_prefix ++ "{d} = {s};\n", .{ name, probed.items.len, probed.items.len, name });
                    try probed.append(arena, name);
                }
            }
            try r.table.macros.put(arena, name, m);
        }
        const probe_src = try comp.addSourceFromBuffer(probe_path, probe.written());
        try pp.addIncludeStart(probe_src.id);
        // The probe's tokens follow the header's.
        const probe_start: u32 = @intCast(pp.tokens.len);
        const eof = try pp.preprocess(probe_src);
        try pp.addToken(eof);
        pp.clearBuffers();

        const tree = try aro.Parser.parse(&pp);
        if (try unfinished(&pp, diagnostics, probe_start, eof)) return null;
        r.tree = &tree;
        try r.decls();
        try r.renamed(names, probed.items, probe_start);
        for (r.record_enums.items) |i| try r.enumConstants(i, i.get(&tree).enum_decl, names);
        try r.macroValues(probed.items);
        return probed.items;
    }

    /// The table, with `diagnostics`' errors that aren't on a line of the probe; an error on
    /// one is the reason its macro has no value. `probed` is null when the read stopped.
    fn finish(r: *Reader, diagnostics: *aro.Diagnostics, probed: ?[]const []const u8) !Table {
        var errors: std.ArrayList(Error) = .empty;
        for (diagnostics.output.to_list.messages.items) |msg| {
            if (!isError(msg)) continue;
            if (onProbe(msg)) {
                const loc = msg.location.?;
                if (probed) |p| if (loc.line_no >= 1 and loc.line_no <= p.len) {
                    const m = r.table.macros.getPtr(p[loc.line_no - 1]).?;
                    // Aro can recover a type and initializer even for a broken call. Its
                    // first error takes precedence over the fallback for an unfolded value.
                    if (m.why) |why| {
                        if (std.mem.eql(u8, why, "not a constant") or std.mem.eql(u8, why, "a pointer") or
                            std.mem.eql(u8, why, "a function pointer"))
                        {
                            m.why = try r.str("C error: {s}", .{msg.text});
                            m.c_type = null;
                        }
                    } else if (m.path.len <= 1 and std.mem.startsWith(u8, msg.text, "use of undeclared identifier")) {
                        // A single name might also be a field. Keep both readings.
                        m.why = try r.arena.dupe(u8, msg.text);
                    } else m.why = "not an expression";
                    _ = r.table.constants.swapRemove(p[loc.line_no - 1]);
                };
                continue;
            }
            const loc = msg.location orelse std.mem.zeroes(aro.Source.ExpandedLocation);
            try errors.append(r.arena, .{
                .file = try r.arena.dupe(u8, if (loc.path.len == 0) "c.h" else loc.path),
                .line = loc.line_no,
                .col = loc.col,
                .line_text = try r.arena.dupe(u8, loc.line),
                .message = try r.arena.dupe(u8, msg.text),
            });
        }
        r.table.errors = errors.items;
        var files: std.ArrayList([]const u8) = .empty;
        for (r.comp.sources.values()) |s| {
            if (s.kind == .user and s.path[0] == '<') continue;
            if (std.mem.startsWith(u8, s.path, builtin_headers.dir)) continue;
            try files.append(r.arena, s.path);
        }
        r.table.files = files.items;
        return r.table;
    }
};

fn headerError(msg: aro.Diagnostics.Message) bool {
    return isError(msg) and !onProbe(msg);
}

fn isError(msg: aro.Diagnostics.Message) bool {
    return msg.kind == .@"error" or msg.kind == .@"fatal error";
}

/// Whether `msg` is about the probe, not the header.
fn onProbe(msg: aro.Diagnostics.Message) bool {
    return if (msg.location) |loc| std.mem.eql(u8, loc.path, probe_path) else false;
}

/// Of the probe's name `name_tok`, the index of its macro; null for any other token.
fn probeIndex(tree: *const aro.Tree, name_tok: aro.Tree.TokenIndex, prefix: []const u8) ?usize {
    const rest = std.mem.cutPrefix(u8, tree.tokSlice(name_tok), prefix) orelse return null;
    return std.fmt.parseInt(usize, rest, 10) catch null;
}

/// The one name the macro expands to, in parentheses or not, after the `=` of its probe,
/// whose name is `name_tok`: `actual_8` for `#define alias JOIN(actual_, 8)`; else null.
fn expandedName(tree: *const aro.Tree, name_tok: aro.Tree.TokenIndex) ?[]const u8 {
    const ids = tree.tokens.items(.id);
    const start = name_tok + 2;
    if (start >= ids.len or ids[name_tok + 1] != .equal) return null;
    // An expansion holds no `;` (`expressionless`): the first ends the probe.
    const end = std.mem.indexOfScalarPos(@TypeOf(ids[0]), ids, start, .semicolon) orelse return null;
    var from = start;
    var to = end;
    while (to - from >= 3 and ids[from] == .l_paren and ids[to - 1] == .r_paren) {
        from += 1;
        to -= 1;
    }
    if (to - from != 1 or (ids[from] != .identifier and ids[from] != .extended_identifier)) return null;
    return tree.tokSlice(@intCast(from));
}

fn whereOf(comp: *const aro.Compilation, loc: aro.Source.Location) Where {
    const x = loc.expand(comp);
    return .{ .file = x.path, .line = x.line_no, .col = x.col, .text = x.line };
}

/// The folded value of an expression, under parentheses and implicit casts.
fn valueOf(tree: *const aro.Tree, start: Node.Index) ?aro.Value {
    var n = start;
    while (true) {
        if (tree.value_map.get(n)) |v| return v;
        switch (n.get(tree)) {
            .paren_expr => |u| n = u.operand,
            .cast => |c| if (c.implicit) {
                n = c.operand;
            } else return null,
            else => return null,
        }
    }
}
