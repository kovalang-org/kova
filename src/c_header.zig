//! Read a package's `c.h` with Aro into the declaration table used by the checker and C side file.
//! No Aro type leaves this file, so another reader could fill the same table.
//!
//! The header is read as the C compiler reads it, by its search path: `CPATH` as `-I`,
//! `C_INCLUDE_PATH` as `-isystem`, then Aro's builtin headers, which `kova` carries
//! (`vendor/aro/builtin_headers.zig`), then the system's (`host.cIncludes`): on Linux
//! `/usr/local/include`, the host's multiarch directory when it has one, and `/usr/include`;
//! on macOS the SDK's `usr/include`. For another target than the host, never `CPATH` or
//! `C_INCLUDE_PATH`, which name the host compiler's directories, nor the host's own: for
//! Linux, the musl and Linux headers installed beside the static bundle its executables link
//! (`precompiled.linuxIncludes`), read as musl's triple; for another OS, Aro's builtin headers
//! alone, as the machine has no system headers of it. Aro's view of the compiler is
//! its own (its `__GNUC__`, no `__clang__`), neither GCC's nor Clang's: where a header says
//! something else to each, the side file's assertions find it (see `c_side.zig`).
//!
//! A `#define` is evaluated only when the program names it, as cgo asks the C compiler: after
//! `c.h` is preprocessed, a line per such macro, `static const __typeof__(NAME) __kova_m_<i> =
//! NAME;`, is preprocessed after it, and the parser folds the value. An error on a line of it
//! means the macro isn't an expression. A macro whose expansion there is one name is the
//! function or variable of that name, however many macros and `##` it takes to reach it.

const std = @import("std");
const arena_backing = @import("arena_backing.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const aro = @import("aro");
const builtin_headers = @import("aro_headers");
const Target = @import("target.zig").Target;
const host = @import("host/target.zig");
const QualType = aro.QualType;
const Node = aro.Tree.Node;

/// What one `c.h` declares, on one target.
pub const Table = struct {
    /// The target it was read for, whose C data model the checker's messages use.
    target: Target,
    /// Each function, by name.
    functions: std.StringArrayHashMapUnmanaged(Function) = .empty,
    /// Each typedef, by name.
    typedefs: std.StringArrayHashMapUnmanaged(Typedef) = .empty,
    /// Each struct and union with a layout, by its C spelling: `struct stat`, or the
    /// typedef that names an anonymous one. One with no name a typedef gives, the type of a
    /// field, by its holder's spelling, `.` and the field's name, `struct in6_addr.__in6_u`,
    /// or of a member with no name, its index, `struct tagged.1`.
    records: std.StringArrayHashMapUnmanaged(Record) = .empty,
    /// Each enum with a tag, by its C spelling, `enum color`: the integer it is.
    enums: std.StringArrayHashMapUnmanaged(Enum) = .empty,
    /// Each enum constant, and each `#define` the program names whose value is a number or
    /// a string.
    constants: std.StringArrayHashMapUnmanaged(Constant) = .empty,
    /// Each macro the header and what it includes define, by name: the constants among them
    /// are in `constants` too.
    macros: std.StringArrayHashMapUnmanaged(Macro) = .empty,
    /// C globals are recorded so their use can be diagnosed; Kova cannot import them.
    globals: std.StringArrayHashMapUnmanaged(Global) = .empty,
    /// Each function and variable the header defines with a symbol of its own: one no
    /// declaration makes `static` or `inline` (whose symbol C's rules for `inline` decide).
    /// A C source that includes `c.h` defines it too, and the side file makes its own copy
    /// weak, so the program holds the one (`c_side.zig`).
    symbols: []const []const u8 = &.{},
    /// Every file read, `c.h` first; Aro's builtin headers, which are in `kova`, aren't.
    files: []const []const u8 = &.{},
    /// The errors of reading it, as the C front end gives them.
    errors: []const Error = &.{},

    /// Whether `name` is any of what the table holds.
    pub fn has(t: *const Table, name: []const u8) bool {
        return t.functions.contains(name) or t.typedefs.contains(name) or t.constants.contains(name) or t.macros.contains(name) or t.globals.contains(name);
    }

    /// The system header, of an `#include <…>`, whose absence stopped the read, as
    /// `stdlib.h`; null where none did.
    pub fn missingSystemHeader(t: *const Table) ?[]const u8 {
        const suffix = "' not found";
        for (t.errors) |e| {
            if (e.message.len <= suffix.len + 1 or e.message[0] != '\'' or !std.mem.endsWith(u8, e.message, suffix)) continue;
            if (e.col == 0 or e.col > e.line_text.len or e.line_text[e.col - 1] != '<') continue;
            return e.message[1 .. e.message.len - suffix.len];
        }
        return null;
    }
};

/// A package's `c.h` in a build: one for each package a file of which imports `c`.
pub const Header = struct {
    /// What the C names of its functions start with, after `kova_c_`: the package's name,
    /// empty with no manifest.
    prefix: []const u8,
    /// Its path, absolute, which the side file includes.
    path: []const u8,
    /// As messages name it: `c.h`, or a dependency's `json@1.2.0/c.h`.
    shown: []const u8,
    /// The dependency it is of; null for the package being built's.
    dep: ?Dep = null,
    /// Null when the package has none.
    table: ?Table,
    /// Each `c::` name the side file asserts, in the order first used. False for a
    /// name reached only by a named adapter in the side file: no program extern.
    used: std.StringArrayHashMapUnmanaged(bool) = .empty,
    /// Each field the program reaches through a `#define` of `c.h`, `st.st_mtime`: the side
    /// file asserts it through the macro's own name. The checker adds to it.
    macro_fields: std.ArrayListUnmanaged(MacroField) = .empty,
    /// Each `export fn`, by its index in the checker's signatures, passed where C takes a
    /// pointer to a function of `type`, once for each: the image defines its entry of
    /// that type (see `checker/c_callbacks.zig`). The checker adds to it.
    callbacks: std.ArrayListUnmanaged(@import("checked.zig").Callback) = .empty,
    pointer_calls: std.ArrayListUnmanaged(@import("checked.zig").PointerCall) = .empty,

    /// The header as read, for another check: none of what a check adds (`used`,
    /// `macro_fields`, `callbacks`, `pointer_calls`; a callback's index is of its own check's signatures), over
    /// the same `table`, which a check only reads.
    pub fn fresh(h: *const Header) Header {
        return .{ .prefix = h.prefix, .path = h.path, .shown = h.shown, .dep = h.dep, .table = h.table };
    }
};

/// A field reached through macro `name`, of record `holder` as C writes it, `struct stat`:
/// where C puts it, and its size.
pub const MacroField = struct { holder: []const u8, name: []const u8, offset: u64, size: u64, at: Where };

/// C types as classified for interoperability (design/c-abi.md, Calling C).
pub const CType = union(enum) {
    void,
    bool,
    int: Int,
    /// `float` (32) or `double` (64).
    float: u16,
    pointer: Pointer,
    /// A struct or a union, as C spells it: `struct stat`, or a typedef's name.
    record: []const u8,
    /// A function, behind a pointer: its type.
    function: *const FnType,
    /// An array of a fixed length, as a struct's field holds one: `char name[16]`.
    array: Array,
    /// A type the first version has no row for, as C writes it: "`long double`".
    unsupported: []const u8,

    /// An integer, an enum's included. `rank` distinguishes C types of the same width;
    /// `char` marks plain `char` and `size` a typedef named `size_t` on the way to it.
    pub const Int = struct {
        bits: u16,
        signed: bool,
        rank: Rank,
        char: bool = false,
        size: bool = false,

        pub const Rank = enum { byte, short, int, long, long_long };

        /// The C integer type itself, without a typedef. Equal widths don't imply equal ranks.
        pub fn spelling(i: Int) []const u8 {
            if (i.char) return "char";
            return switch (i.rank) {
                .byte => if (i.signed) "signed char" else "unsigned char",
                .short => if (i.signed) "short" else "unsigned short",
                .int => if (i.signed) "int" else "unsigned int",
                .long => if (i.signed) "long" else "unsigned long",
                .long_long => if (i.signed) "long long" else "unsigned long long",
            };
        }

        /// The rank of the C type of our integer of `bits` on a target of C data model
        /// `model`: the stdint type's, or with `size`, `size_t`'s and `ptrdiff_t`'s.
        pub fn abiRank(bits: u16, size: bool, model: Target.DataModel) ?Rank {
            return switch (bits) {
                8 => .byte,
                16 => .short,
                32 => .int,
                64 => switch (if (size) model.size else model.int64) {
                    .long => .long,
                    .long_long => .long_long,
                },
                else => null,
            };
        }
    };
    /// `to_c` is what it points to, as C writes it: `char`.
    pub const Pointer = struct { to: *const CType, @"const": bool, to_c: []const u8 };
    pub const Array = struct { len: u64, item: *const CType };
};

/// A function's type, as a pointer to it holds it (design/c-abi.md, C structs, unions and
/// function pointers): one spelling is one type.
pub const FnType = struct {
    params: []const CType,
    result: CType,
    /// Each parameter's type and the result's, as C writes them.
    c_params: []const []const u8,
    c_result: []const u8,
    /// Each parameter's name, where the type names it; empty where it doesn't.
    names: []const []const u8,
    variadic: bool,
    /// A pointer to it, as C writes the type: `int (*)(const void *, const void *)`.
    spelling: []const u8,
    /// A function of this type declared with the name `\x01` and its parameters named
    /// `a0`, `a1`, …: `int \x01(const void *a0, const void *a1)`, as the side file defines
    /// the entry C calls an `export fn` through (`c_side.zig`).
    declarator: []const u8,
    /// Not `__cdecl`'s, as C's `__attribute__((stdcall))` says: no `export fn` is one.
    convention: bool = false,
    /// Uses only the Kova C ABI's primitive types, pointers to them and typed callbacks.
    /// The C type table alone can't tell: it reduces enums to their compatible integers.
    primitive_abi: bool = false,
};

pub const Function = struct {
    params: []const CType,
    result: CType,
    /// Each parameter's type and the result's, as C writes them: `size_t`, `int`.
    c_params: []const []const u8,
    c_result: []const u8,
    variadic: bool,
    /// Declared with no prototype, as `int f()`, whose parameters C doesn't say.
    old_style: bool,
    /// Defined in the header, as a `static inline` function is: the side file provides
    /// an out-of-line wrapper for a direct call (`c_side.zig`).
    defined: bool,
    /// The symbol the linker knows it by, as C names it: an asm label's, else the name. An
    /// object writer adds the target's symbol prefix (`_` on macOS), so a label, which names
    /// the object's symbol, has that prefix taken off: Darwin's `realpath` is `_realpath$DARWIN_EXTSN`
    /// in the object and `realpath$DARWIN_EXTSN` here.
    symbol: []const u8,
    /// A pointer to it, as C writes the type: `int (*)(int)`.
    c_type: []const u8,
    /// Its type, as a pointer to it holds it: what `c::name` is as a value.
    type: *const FnType,
    at: Where,
};

pub const Typedef = struct {
    type: CType,
    /// What it stands for, as C writes it: `unsigned long`.
    c_type: []const u8,
    at: Where,
};

pub const Record = struct {
    @"union": bool,
    size: u64,
    alignment: u64,
    /// Its alignment before its own alignment attribute: its fields' greatest as C places
    /// them, a field's `_Alignas` and its type's attribute included, 1 when packed (AAPCS64's
    /// natural alignment, Clang's unadjusted one).
    natural_alignment: u64,
    fields: []const Field,
    /// Where it is declared, or the typedef that names one with no name of its own.
    at: Where,
    /// The type as C can write it without `c.h`'s help where it has no spelling of its
    /// own: `__typeof__(((struct in6_addr *)0)->__in6_u)`; its spelling where it has one;
    /// null for a member with no name, which C reaches only through its holder.
    c_type: ?[]const u8,

    pub const Field = struct {
        /// Empty for an anonymous member.
        name: []const u8,
        type: CType,
        /// In bits from the record's start.
        offset_bits: u64,
        /// A bit-field's width.
        bits: ?u32,
        /// Its type's size and alignment, in bytes, the alignment with no attribute's or
        /// `_Alignas`' on the field: what it lays out to where C puts nothing between the
        /// fields but the padding each type asks.
        size: u64,
        alignment: u64,
        /// Declared `volatile`.
        @"volatile": bool,
        /// Its type, as C writes it: `unsigned int`.
        c_type: []const u8,
        /// Of a field whose type, or an array's item type, has no row of the first table
        /// (`long double`, `__int128`, `_Complex`, a vector, `_Atomic`): that type as C
        /// writes it with no name of a header, `long double`, so a restatement holds it;
        /// null where C has no such spelling.
        plain: ?[]const u8 = null,
    };
};

pub const Constant = struct {
    value: Value,
    /// Where the enum constant or the `#define` is.
    at: Where,
    kind: enum { enumerator, define },
    type: CType,
    /// Its type, as C writes it: `int`, `unsigned long`, `char [6]`.
    c_type: []const u8,
};

pub const Value = union(enum) {
    int: i128,
    float: f64,
    /// A `char` string's bytes, without the NUL C adds.
    string: []const u8,
};

pub const Macro = struct {
    function_like: bool,
    /// A function-like macro's parameters.
    params: []const []const u8,
    /// Of an object-like macro the program names that isn't a constant: why, as "a
    /// pointer"; null for one that is, and for one not evaluated.
    why: ?[]const u8 = null,
    /// Of an object-like macro the program names that is an expression: its type, as C
    /// writes it.
    c_type: ?[]const u8 = null,
    /// Of an object-like macro whose text is names joined by `.`, `#define st_mtime
    /// st_mtim.tv_sec`: the names, which a field's name after `.` expands to.
    path: []const []const u8 = &.{},
    /// Where it is defined.
    at: Where,
};

/// A C variable: its type as a function returns it, as C writes it (unqualified, an
/// array's its first item's pointer), and why C can't assign it, if it can't: "an array",
/// "`const`".
pub const Global = struct {
    c_type: []const u8,
    fixed: ?[]const u8,
    at: Where,
    /// What the link knows it by: its asm label's name, else its own; null where a
    /// declaration makes it `static`, as each C file then has its own, with no symbol.
    symbol: ?[]const u8,
};

pub const Enum = struct { type: CType, at: Where };

/// A place in a file the header reads: the file's path, as Aro opened it, the line and
/// column, and the line's text.
pub const Where = struct { file: []const u8, line: u32, col: u32, text: []const u8 };

/// A dependency.
pub const Dep = *const @import("package.zig").Package;

/// The directory of a package's `c.h`, at `path`, and what messages write in its place:
/// nothing, or a dependency's `json@1.2.0/` (`shown` is how they name `c.h`).
pub fn shownDir(path: []const u8, shown: []const u8) struct { dir: []const u8, as: []const u8 } {
    return .{ .dir = std.fs.path.dirname(path).?, .as = shown[0 .. shown.len - "c.h".len] };
}

/// `file`, a path the C front end or the C compiler names, as messages name it: a file of
/// the package whose `c.h` is at `path` by its path from the package's directory, after a
/// dependency's `json@1.2.0/`; any other as it is.
pub fn shownFile(arena: std.mem.Allocator, path: []const u8, shown: []const u8, file: []const u8) ![]const u8 {
    const d = shownDir(path, shown);
    if (file.len <= d.dir.len or !std.mem.startsWith(u8, file, d.dir) or file[d.dir.len] != '/') return file;
    return std.mem.concat(arena, u8, &.{ d.as, file[d.dir.len + 1 ..] });
}

test shownFile {
    const a = std.testing.allocator;
    const own = try shownFile(a, "/p/c.h", "c.h", "/p/vendor/crc.h");
    defer a.free(own);
    try std.testing.expectEqualStrings("vendor/crc.h", own);
    const dep = try shownFile(a, "/cache/json/c.h", "json@1.2.0/c.h", "/cache/json/c.h");
    defer a.free(dep);
    try std.testing.expectEqualStrings("json@1.2.0/c.h", dep);
    try std.testing.expectEqualStrings("/usr/include/stdlib.h", try shownFile(a, "/p/c.h", "c.h", "/usr/include/stdlib.h"));
    try std.testing.expectEqualStrings("/pq/x.h", try shownFile(a, "/p/c.h", "c.h", "/pq/x.h"));
}

pub const Error = struct {
    file: []const u8,
    line: u32,
    col: u32,
    line_text: []const u8,
    message: []const u8,
};

const probe_path = "<kova-macros>";
const probe_prefix = "__kova_m_";

/// Reads the header at `path`, as C compiles it under `-std=gnu11` on this machine, into a
/// table in `arena`, evaluating the macros among `names` (see the file's header). `text`:
/// what the header holds, read in place of the file, which needn't exist (`std`'s, which
/// `kova` holds). Aro's own memory is freed before it returns.
pub fn read(arena: Allocator, io: Io, env: *const std.process.Environ.Map, target: Target, path: []const u8, text: ?[]const u8, names: []const []const u8) !Table {
    return readTraced(arena, io, env, target, path, text, names, null);
}

pub const readCached = @import("c_header_cache.zig").read;
pub const InputTrace = aro.Compilation.InputTrace;

/// How the header is read for `target`: on the host, as its C compiler reads it, with the
/// host's include directories; for another Linux, with the C library headers of the bundle
/// its executables link, by musl's triple; for another OS, by its triple, with Aro's builtin
/// headers alone, as the machine has no system headers of it (a `c.h` that includes one is
/// then skipped by `kova check`, `driver/c_build.zig`'s `headerless`).
pub const Read = struct {
    /// Zig's and Aro's triple: `x86_64-linux-gnu`, `aarch64-linux-musl`,
    /// `aarch64-macos.15.0-none`. Aro takes the C data model and the predefined macros from it.
    triple: []const u8,
    /// Whether the target is the host: then Aro reads for the host's own CPU, as the host's
    /// C compiler does, and `CPATH` and `C_INCLUDE_PATH`, that compiler's, are searched.
    native: bool,
    /// The system header directories after Aro's builtin headers, in order.
    includes: []const []const u8,

    pub fn of(arena: Allocator, io: Io, env: *const std.process.Environ.Map, target: Target) !Read {
        if (target.eql(host.target)) return .{ .triple = triple(target, true), .native = true, .includes = try host.cIncludes(arena, io, env, target) };
        return .{ .triple = triple(target, false), .native = false, .includes = if (target.os == .linux) try linuxIncludes(arena, io, target.arch) else &.{} };
    }
};

/// The C headers installed beside the running `kova` for Linux on `arch`, musl's and Linux's
/// own, absolute: none where its path can't be known.
pub fn linuxIncludes(arena: Allocator, io: Io, arch: @import("target.zig").Arch) ![]const []const u8 {
    const exe = std.process.executablePathAlloc(io, arena) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => |e| return e,
        else => return &.{},
    };
    const bin = std.fs.path.dirname(exe) orelse return &.{};
    const installed = @import("precompiled.zig").linuxIncludes(arch);
    const dirs = try arena.alloc([]const u8, installed.len);
    for (dirs, installed) |*dir, rel| dir.* = try std.fs.path.join(arena, &.{ bin, rel });
    return dirs;
}

/// The C name of `label`, an asm label, which names a symbol of `target`'s objects: without
/// the target's symbol prefix. A label without it, which no C name gives on that target,
/// stays as written, and the link names the symbol it lacks.
fn cName(target: Target, label: []const u8) []const u8 {
    const prefix = target.symbolPrefix();
    return if (prefix.len != 0 and std.mem.startsWith(u8, label, prefix)) label[prefix.len..] else label;
}

/// Zig's (and Aro's) triple of `target`: on Linux GNU's C library for the host, musl's, which
/// its static executables link, for another; MinGW's on Windows, and macOS from the oldest Kova
/// supports (`target.macos_min`), whose availability macros `c.h` then sees.
fn triple(target: Target, native: bool) []const u8 {
    return switch (target.os) {
        inline else => |os| switch (target.arch) {
            inline else => |arch| switch (native) {
                inline else => |own| comptime arch.triple() ++ "-" ++ switch (os) {
                    .linux => if (own) "linux-gnu" else "linux-musl",
                    .macos => "macos." ++ @import("target.zig").macos_min ++ "-none",
                    .windows => "windows-gnu",
                },
            },
        },
    };
}

/// With no environment, read for the explicit target alone, without discovering the
/// build machine's CPU, SDK or installed headers (`std`'s own, `std_c_tables.zig`).
pub fn readTraced(arena: Allocator, io: Io, environment: ?*const std.process.Environ.Map, target: Target, path: []const u8, text: ?[]const u8, names: []const []const u8, trace: ?InputTrace) !Table {
    var state: std.heap.ArenaAllocator = .init(arena_backing.allocator);
    defer state.deinit();
    const gpa = state.allocator();
    const env = environment orelse &std.process.Environ.Map.init(gpa);
    const how: Read = if (environment != null) try .of(gpa, io, env, target) else .{ .triple = triple(target, false), .native = false, .includes = &.{} };

    var diagnostics: aro.Diagnostics = .{ .output = .{ .to_list = .{ .arena = .init(gpa) } } };
    var comp = try aro.Compilation.init(.{ .gpa = gpa, .arena = gpa, .io = io, .diagnostics = &diagnostics, .environ_map = env });
    comp.input_trace = trace;
    var driver: aro.Driver = .{ .comp = &comp, .diagnostics = &diagnostics, .aro_name = "aro" };
    // The driver finds a source added under its path before it opens the file.
    if (text) |t| _ = try comp.addSourceFromBuffer(path, t);
    var macro_buf: std.ArrayList(u8) = .empty;
    var discard_buf: [64]u8 = undefined;
    var discarding: Io.Writer.Discarding = .init(&discard_buf);
    var args: [5][]const u8 = .{ "aro", "-std=gnu11", "-nostdinc", path, undefined };
    if (!how.native) args[4] = try std.fmt.allocPrint(gpa, "--target={s}", .{how.triple});
    _ = try driver.parseArgs(&discarding.writer, &macro_buf, args[0..if (how.native) 4 else 5]);
    if (driver.inputs.items.len != 1) return error.NoHeader;
    const source = driver.inputs.items[0];
    const command_line = try comp.addSourceFromOwnedBuffer("<command line>", try macro_buf.toOwnedSliceSentinel(gpa, 0), .user);
    try searchPath(&comp, gpa, env, how);
    const builtin_macros = try comp.generateBuiltinMacros(driver.system_defines);

    var r: Reader = .{ .arena = arena, .comp = &comp, .table = .{ .target = target } };
    var pp = try aro.Preprocessor.init(&comp, .{ .base_file = source.id });
    preprocess(&pp, source, builtin_macros, command_line) catch |err| switch (err) {
        error.FatalError => return r.finish(&diagnostics, null),
        else => |e| return e,
    };

    // Every macro the files define; the probe for those named.
    var probed: std.ArrayList([]const u8) = .empty;
    var probe: Io.Writer.Allocating = .init(gpa);
    for (pp.defines.keys(), pp.defines.values()) |name, *macro| {
        if (macro.isBuiltin()) continue;
        const id = macro.loc.id;
        if (id == aro.Source.Id.generated or id == builtin_macros.id or id == command_line.id) continue;
        const key = try arena.dupe(u8, name);
        var m: Macro = .{ .function_like = macro.is_func, .params = &.{}, .at = try whereOf(arena, &comp, macro.loc) };
        if (macro.is_func) {
            const params = try arena.alloc([]const u8, macro.params.len);
            for (params, macro.params) |*p, q| p.* = try arena.dupe(u8, q);
            m.params = params;
        } else m.path = try fieldPath(arena, &pp, macro.tokens);
        if (!macro.is_func and named(names, name)) {
            if (try expressionless(macro.tokens)) |why| {
                m.why = why;
            } else {
                try probe.writer.print("static const __typeof__({s}) " ++ probe_prefix ++ "{d} = {s};\n", .{ name, probed.items.len, name });
                try probed.append(gpa, key);
            }
        }
        try r.table.macros.put(arena, key, m);
    }
    const probe_src = try comp.addSourceFromBuffer(probe_path, probe.written());
    try pp.addIncludeStart(probe_src.id);
    // The probe's tokens follow the header's.
    const probe_start: u32 = @intCast(pp.tokens.len);
    const eof = pp.preprocess(probe_src) catch |err| switch (err) {
        error.FatalError => return r.finish(&diagnostics, null),
        else => |e| return e,
    };
    try pp.addToken(eof);
    pp.clearBuffers();

    var tree = aro.Parser.parse(&pp) catch |err| switch (err) {
        error.FatalError => return r.finish(&diagnostics, null),
        else => |e| return e,
    };
    r.tree = &tree;
    try r.decls();
    try r.renamed(names, probed.items, probe_start);
    try r.macroValues(probed.items);
    return r.finish(&diagnostics, probed.items);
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

/// The search path the C compiler has (see the file's header), `how`'s.
fn searchPath(comp: *aro.Compilation, gpa: Allocator, env: *const std.process.Environ.Map, how: Read) !void {
    const Include = aro.Compilation.Include;
    var list: std.ArrayList(Include) = .empty;
    if (how.native) {
        if (env.get("CPATH")) |v| try pathList(gpa, &list, v, .normal);
        if (env.get("C_INCLUDE_PATH")) |v| try pathList(gpa, &list, v, .system);
    }
    try list.append(gpa, .{ .kind = .system, .path = builtin_headers.dir });
    for (how.includes) |dir| {
        Io.Dir.cwd().access(comp.io, dir, .{}) catch continue;
        try list.append(gpa, .{ .kind = .system, .path = dir });
    }
    comp.search_path = list;
    for (builtin_headers.headers) |h| {
        const p = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ builtin_headers.dir, h.name });
        _ = try comp.addSourceFromOwnedBuffer(p, try gpa.dupeSentinel(u8, h.text, 0), .system);
    }
}

/// Adds each directory of `value`, a `:`-separated list, where an empty one is the current
/// directory, as GCC reads `CPATH`.
fn pathList(gpa: Allocator, list: *std.ArrayList(aro.Compilation.Include), value: []const u8, kind: aro.Compilation.Include.Kind) !void {
    var it = std.mem.splitScalar(u8, value, ':');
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
    /// The typedef that names each anonymous struct or union, by the record's name.
    named_by: std.StringHashMapUnmanaged([]const u8) = .empty,
    /// While a record's field is read: the name and the C a struct or union with no name of
    /// its own there is given (see `Table.records`), `c_type` how C reaches the field from
    /// a null pointer to its holder, null where it can't.
    anon: ?struct { spelling: []const u8, c_type: ?[]const u8, at: Node.Index } = null,

    fn str(r: *Reader, comptime fmt: []const u8, args: anytype) ![]const u8 {
        return std.fmt.allocPrint(r.arena, fmt, args);
    }

    fn where(r: *Reader, i: Node.Index) !Where {
        return whereOf(r.arena, r.comp, i.loc(r.tree));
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
                if (i == .char) break :int true;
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
                if (!qt.eql(fixed, comp)) break :int false;
                // Pointer-sized integers must match both the ABI's fixed-width rank
                // and the size/ptrdiff typedefs.
                if (bits == @import("target.zig").pointer_bits) {
                    const sized = if (sign == .signed) comp.type_store.ptrdiff else comp.type_store.size;
                    if (!qt.eql(sized, comp)) break :int false;
                }
                break :int true;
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
                gop.key_ptr.* = try r.arena.dupe(u8, name);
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
                    .at = try r.where(i),
                };
            },
            .typedef => |td| {
                if (td.implicit) continue;
                const name = try r.arena.dupe(u8, tree.tokSlice(td.name_tok));
                const anon = named_by.get(switch (td.qt.base(comp).type) {
                    .@"struct", .@"union" => |rec| rec.name.lookup(comp),
                    else => "",
                });
                var t: CType = if (anon != null and std.mem.eql(u8, anon.?, name)) .{ .record = name } else try r.ctype(td.qt);
                // `td.qt` is what it stands for: a type that names `size_t` passes through it.
                if (t == .int and std.mem.eql(u8, name, "size_t")) t.int.size = true;
                try r.table.typedefs.put(r.arena, name, .{ .type = t, .c_type = try r.spelled(td.qt, null), .at = try r.where(i) });
                if (anon != null and std.mem.eql(u8, anon.?, name)) try r.record(td.qt, name, name, i);
            },
            .struct_decl, .union_decl => |c| {
                const rec = c.container_qt.getRecord(comp) orelse continue;
                if (rec.isAnonymous(comp)) continue;
                const spelling = try r.spelled(c.container_qt.unqualified(), null);
                try r.record(c.container_qt, spelling, spelling, i);
            },
            .enum_decl => |c| try r.enumConstants(i, c),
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
                if (!gop.found_existing) gop.key_ptr.* = try r.arena.dupe(u8, name);
                // A label stays with the declarations after it, as C keeps it.
                const label = tree.attr_map.getAttribute(i, .asm_label);
                const symbol = if (label) |a| try r.arena.dupe(u8, cName(r.table.target, std.mem.trimEnd(u8, a.args.asm_label.name.toBytes(comp), "\x00"))) else if (gop.found_existing) gop.value_ptr.symbol else gop.key_ptr.*;
                gop.value_ptr.* = .{
                    .c_type = try r.spelled(returned.unqualified(), null),
                    .fixed = if (array) "an array" else if (v.qt.@"const" or v.qt.base(comp).qt.@"const") "`const`" else null,
                    .at = try r.where(i),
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
        for (defined.keys()) |name| if (!unlinked.contains(name)) try symbols.append(r.arena, try r.arena.dupe(u8, name));
        r.table.symbols = symbols.items;
    }

    /// Each object-like macro among `names`, which C expands before it reads a declaration
    /// of the name: one whose expansion, its probe's, is a function's name, as `#define
    /// deflate z_deflate` or pcre2's `#define pcre2_config PCRE2_SUFFIX(pcre2_config_)`, is
    /// that function, its symbol included; any other hides a function of its name, which a
    /// call in C doesn't reach. One that expands to a variable's name, as macOS's `#define
    /// stderr __stderrp`, is that variable, as glibc's `stderr` is one of its own name.
    fn renamed(r: *Reader, names: []const []const u8, probed: []const []const u8, probe_start: u32) !void {
        const tree = r.tree;
        const ids = tree.tokens.items(.id);
        var expanded: std.StringHashMapUnmanaged([]const u8) = .empty;
        // Each probe's name, after its `__typeof__(…)`, then `=` and the expansion.
        for (probe_start..ids.len) |i| {
            if (ids[i] != .identifier) continue;
            const k = probeIndex(tree, @intCast(i)) orelse continue;
            if (expandedName(tree, @intCast(i))) |to| try expanded.put(r.arena, probed[k], to);
        }
        for (names) |n| {
            const name = r.table.macros.getKey(n) orelse continue;
            if (r.table.macros.get(name).?.function_like) continue;
            const target = expanded.get(name);
            if (if (target) |t| r.table.functions.get(t) else null) |f| {
                try r.table.functions.put(r.arena, name, f);
            } else _ = r.table.functions.swapRemove(name);
            if (if (target) |t| r.table.globals.get(t) else null) |g| try r.table.globals.put(r.arena, name, g);
        }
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
                .type = try r.ctype(g.qt),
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
        try r.table.records.put(r.arena, try r.arena.dupe(u8, spelling), .{
            .@"union" = qt.is(comp, .@"union"),
            .size = layout.size_bits / 8,
            .alignment = qt.alignof(comp),
            .natural_alignment = layout.natural_alignment_bits / 8,
            .fields = fields,
            .at = try r.where(at),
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

    fn enumConstants(r: *Reader, i: Node.Index, c: Node.ContainerDecl) !void {
        const comp = r.comp;
        if (c.container_qt.get(comp, .@"enum")) |e| if (!e.isAnonymous(comp) and e.tag != null) {
            // By its name: Aro writes an enum of a fixed type as `enum small: unsigned char`.
            try r.table.enums.put(r.arena, try r.str("enum {s}", .{e.name.lookup(comp)}), .{ .type = try r.ctype(e.tag.?), .at = try r.where(i) });
        };
        for (c.fields) |node| {
            const field = switch (node.get(r.tree)) {
                .enum_field => |f| f,
                else => continue,
            };
            const v = r.tree.value_map.get(node) orelse continue;
            const n = v.toInt(i128, comp) orelse continue;
            try r.table.constants.put(r.arena, try r.arena.dupe(u8, r.tree.tokSlice(field.name_tok)), .{
                .value = .{ .int = n },
                .at = try r.where(node),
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
                const k = probeIndex(tree, v.name_tok) orelse continue;
                const name = probed[k];
                const m = r.table.macros.getPtr(name).?;
                if (m.why != null) continue;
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
                    try r.define(name, .{ .int = val.toInt(i128, comp) orelse continue }, qt);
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
                .int128, .uint128 => .{ .unsupported = "`__int128`" },
                .int24, .uint24 => .{ .unsupported = "a 24-bit integer" },
                else => .{ .int = .{
                    .bits = i.bits(comp),
                    .signed = cur.signedness(comp) == .signed,
                    .rank = switch (i) {
                        .char, .schar, .uchar => .byte,
                        .short, .ushort => .short,
                        .int, .uint => .int,
                        .long, .ulong => .long,
                        .long_long, .ulong_long => .long_long,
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

    /// The table, with `diagnostics`' errors that aren't on a line of the probe; an error on
    /// one is the reason its macro has no value. `probed` is null when the read stopped.
    fn finish(r: *Reader, diagnostics: *aro.Diagnostics, probed: ?[]const []const u8) !Table {
        var errors: std.ArrayList(Error) = .empty;
        for (diagnostics.output.to_list.messages.items) |msg| {
            if (msg.kind != .@"error" and msg.kind != .@"fatal error") continue;
            if (msg.location) |loc| if (std.mem.eql(u8, loc.path, probe_path)) {
                if (probed) |p| if (loc.line_no >= 1 and loc.line_no <= p.len) {
                    const m = r.table.macros.getPtr(p[loc.line_no - 1]).?;
                    if (m.why == null) m.why = "not an expression";
                    _ = r.table.constants.swapRemove(p[loc.line_no - 1]);
                };
                continue;
            };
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
            try files.append(r.arena, try r.arena.dupe(u8, s.path));
        }
        r.table.files = files.items;
        return r.table;
    }
};

/// Of the probe's name `name_tok`, the index of its macro; null for any other token.
fn probeIndex(tree: *const aro.Tree, name_tok: aro.Tree.TokenIndex) ?usize {
    const rest = std.mem.cutPrefix(u8, tree.tokSlice(name_tok), probe_prefix) orelse return null;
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

fn whereOf(arena: Allocator, comp: *const aro.Compilation, loc: aro.Source.Location) !Where {
    const x = loc.expand(comp);
    return .{ .file = try arena.dupe(u8, x.path), .line = x.line_no, .col = x.col, .text = try arena.dupe(u8, x.line) };
}

/// A fixed-width C spelling such as `int32_t`; null for a type with no numeric spelling here.
pub fn numberText(ct: CType) ?[]const u8 {
    return switch (ct) {
        .bool => "_Bool",
        .int => |i| switch (i.bits) {
            8 => if (i.signed) "int8_t" else "uint8_t",
            16 => if (i.signed) "int16_t" else "uint16_t",
            32 => if (i.signed) "int32_t" else "uint32_t",
            64 => if (i.signed) "int64_t" else "uint64_t",
            else => null,
        },
        .float => |bits| if (bits == 32) "float" else if (bits == 64) "double" else null,
        else => null,
    };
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

test "each target's C data model is the one Aro reads for its triple" {
    const gpa = std.testing.allocator;
    var state: std.heap.ArenaAllocator = .init(gpa);
    defer state.deinit();
    const arena = state.allocator();
    const io = std.testing.io;
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    const text =
        \\typedef char plain;
        \\typedef long wide;
        \\typedef __INT64_TYPE__ sixty_four;
        \\typedef __SIZE_TYPE__ size;
        \\
    ;
    for (Target.all) |target| {
        const t = try read(arena, io, &env, target, "/nonexistent/kova-model/c.h", text, &.{});
        try std.testing.expectEqual(0, t.errors.len);
        const model = target.cDataModel();
        const rank = struct {
            fn of(wide: Target.DataModel.Wide) CType.Int.Rank {
                return if (wide == .long) .long else .long_long;
            }
        }.of;
        try std.testing.expectEqual(model.char_signed, t.typedefs.get("plain").?.type.int.signed);
        try std.testing.expectEqual(model.long_bits, t.typedefs.get("wide").?.type.int.bits);
        try std.testing.expectEqual(rank(model.int64), t.typedefs.get("sixty_four").?.type.int.rank);
        try std.testing.expectEqual(rank(model.size), t.typedefs.get("size").?.type.int.rank);
        try std.testing.expectEqual(CType.Int.abiRank(64, false, model), t.typedefs.get("sixty_four").?.type.int.rank);
    }
}

test "Darwin's max_align_t and asm labels are Apple Clang's" {
    const gpa = std.testing.allocator;
    var state: std.heap.ArenaAllocator = .init(gpa);
    defer state.deinit();
    const arena = state.allocator();
    const io = std.testing.io;
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    const text =
        \\#include <stddef.h>
        \\#define MA_SIZE sizeof(max_align_t)
        \\#define MA_ALIGN _Alignof(max_align_t)
        \\int my_open(const char *) __asm__("_my_open$DARWIN_EXTSN");
        \\int my_plain(void);
        \\#define PASTE(a, b) a ## b
        \\#define my_opened (PASTE(my_, open))
        \\
    ;
    for ([_]struct { Target, i64, []const u8 }{
        .{ .x86_64_linux, 32, "_my_open$DARWIN_EXTSN" },
        .{ Target.parse("macos-arm64").?, 8, "my_open$DARWIN_EXTSN" },
    }) |c| {
        const t = try read(arena, io, &env, c[0], "/nonexistent/kova-darwin/c.h", text, &.{ "MA_SIZE", "MA_ALIGN", "my_opened" });
        try std.testing.expectEqual(0, t.errors.len);
        try std.testing.expectEqual(Value{ .int = c[1] }, t.constants.get("MA_SIZE").?.value);
        try std.testing.expectEqual(Value{ .int = if (c[1] == 8) 8 else 16 }, t.constants.get("MA_ALIGN").?.value);
        try std.testing.expectEqualStrings(c[2], t.functions.get("my_open").?.symbol);
        // A macro that expands to the function's name links its label too.
        try std.testing.expectEqualStrings(c[2], t.functions.get("my_opened").?.symbol);
        try std.testing.expectEqualStrings("my_plain", t.functions.get("my_plain").?.symbol);
    }
}

test "the table of a header written by hand" {
    const gpa = std.testing.allocator;
    var state: std.heap.ArenaAllocator = .init(gpa);
    defer state.deinit();
    const arena = state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "c.h", .data = @embedFile("c_header_test.h") });
    const path = try tmp.dir.realPathFileAlloc(io, "c.h", arena);
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    const names = [_][]const u8{ "MY_INT", "MY_NEG", "MY_HEX", "MY_ULL", "MY_SHIFT", "MY_CHAR", "MY_STR", "MY_CAT", "MY_FLOAT", "MY_DOUBLE", "MY_PTR", "MY_EMPTY", "MY_TYPE", "MY_ENUMREF", "MY_SIZEOF", "MY_CALL" };
    const raw = try read(arena, io, &env, host.target, path, null, &names);
    try std.testing.expectEqual(0, raw.errors.len);
    const dir = std.fs.path.dirname(path).?;
    const wire = @import("c_header_wire.zig");
    const bytes = try wire.writeTable(arena, dir, &raw);
    const t = try wire.readTable(arena, dir, bytes, host.target);
    try std.testing.expectEqualSlices(u8, bytes, try wire.writeTable(arena, dir, &t));
    try std.testing.expectError(error.BadEntry, wire.readTable(arena, dir, bytes[0 .. bytes.len - 1], host.target));
    const expect = std.testing.expect;
    const eq = std.testing.expectEqual;
    const eqs = std.testing.expectEqualStrings;
    for (t.errors) |e| std.debug.print("{s}:{d}:{d}: {s}\n", .{ e.file, e.line, e.col, e.message });
    try eq(0, t.errors.len);
    try eqs(path, t.files[0]);

    // Typedefs, through their chains.
    const id = t.typedefs.get("my_id").?;
    try eq(CType{ .int = .{ .bits = 32, .signed = false, .rank = .int } }, id.type);
    try eqs("my_u32", id.c_type);
    try expect(t.typedefs.get("size_t").?.type.int.size);
    // A function's type, one spelling for a typedef's, a parameter's and a function's own.
    const cmp = t.typedefs.get("my_cmp").?.type.pointer.to.function;
    try eqs("int (*)(const void *, const void *)", cmp.spelling);
    try eqs("int \x01(const void *a0, const void *a1)", cmp.declarator);
    try eqs(cmp.spelling, t.functions.get("my_sort").?.params[3].pointer.to.function.spelling);
    try eqs("my_cmp (*)(const my_cmp, int (*)(int), const char *const)", t.functions.get("my_pick").?.type.spelling);
    try eqs("int (*)(int)", t.functions.get("my_pick").?.params[1].pointer.to.function.spelling);
    try eq(CType{ .int = .{ .bits = 64, .signed = true, .rank = .long } }, t.typedefs.get("word").?.type);
    try eq(CType{ .int = .{ .bits = 8, .signed = false, .rank = .byte } }, t.typedefs.get("byte").?.type);

    // `const` on what a pointer points to, read through typedefs.
    try expect(t.functions.get("text_len").?.params[0].pointer.@"const");
    try expect(!t.functions.get("handle_peek").?.params[0].pointer.@"const");
    try expect(t.functions.get("handle_peek").?.params[0].pointer.to.* == .record);

    // Layouts.
    const node = t.records.get("struct node").?;
    try eq(64, node.size);
    try eq(16, node.alignment);
    for (node.fields) |f| {
        if (std.mem.eql(u8, f.name, "name")) try eq(32 * 8, f.offset_bits);
        if (std.mem.eql(u8, f.name, "blob")) try eq(48 * 8, f.offset_bits);
    }
    const flags = t.records.get("struct flags").?;
    try eq(16, flags.size);
    try eq(@as(?u32, 40), flags.fields[3].bits);
    try eq(64, flags.fields[3].offset_bits);
    try eq(16, t.records.get("struct vec").?.alignment);
    try eq(32, t.records.get("struct vec").?.size);
    // The natural alignment leaves out the record's own attribute alone: a member's
    // `_Alignas`, its record's attribute and its typedef's count; packed, it is 1.
    try eq(16, node.natural_alignment);
    for ([_]struct { []const u8, u64 }{ .{ "struct own16", 8 }, .{ "struct held16", 16 }, .{ "struct typed16", 16 }, .{ "struct packed16", 1 } }) |row| {
        const r = t.records.get(row[0]).?;
        try eq(16, r.size);
        try eq(16, r.alignment);
        try eq(row[1], r.natural_alignment);
    }
    try expect(t.records.get("union value").?.@"union");
    // A field's size and its type's alignment, `_Alignas` aside: `blob` is laid out past it.
    for (node.fields) |f| if (std.mem.eql(u8, f.name, "blob")) {
        try eq(3, f.size);
        try eq(1, f.alignment);
    };
    // Arrays, of arrays too; a typedef that names a struct with no name of its own.
    const grid = t.records.get("struct grid").?;
    try eq(4, grid.fields[0].type.array.len);
    try expect(grid.fields[0].type.array.item.int.char);
    try eq(2, grid.fields[1].type.array.len);
    try eq(3, grid.fields[1].type.array.item.array.len);
    try eq(12, grid.fields[1].size);
    try eq(2, grid.fields[1].alignment);
    try eqs("my_div_t", t.functions.get("my_div").?.result.record);
    try eq(8, t.records.get("my_div_t").?.size);
    // A record with no name of its own, by its holder's field: a member with no name, by
    // its index, which C reaches only through its holder; a field's type, as C writes it.
    try eqs("struct node.3", node.fields[3].type.record);
    try eq(null, t.records.get("struct node.3").?.c_type);
    try expect(t.records.get("struct node.3").?.@"union");
    try eqs("struct node.pos", node.fields[4].type.record);
    try eqs("__typeof__(((struct node *)0)->pos)", t.records.get("struct node.pos").?.c_type.?);
    try eqs("struct node", node.c_type.?);
    // Field macros: names joined by `.`, or one name.
    try eq(2, t.macros.get("node_x").?.path.len);
    try eqs("x", t.macros.get("node_x").?.path[1]);
    try eqs("name", t.macros.get("node_text").?.path[0]);
    try eq(0, t.macros.get("MY_INT").?.path.len);
    try eq(0, t.macros.get("MY_SHIFT").?.path.len);
    // Types with no row, as C writes them with no header's names; `long double`'s size is
    // the host's: 16 bytes on Linux, 8 on arm64 macOS, where it is `double`.
    const held = t.records.get("struct held").?;
    try eqs("long double", held.fields[0].plain.?);
    try eq(@as(u64, host.target.cDataModel().long_double.bytes()), held.fields[0].size);
    try eqs("__int128", held.fields[1].plain.?);
    try eqs("_Complex double", held.fields[2].plain.?);
    try eqs("float __attribute__((vector_size(16)))", held.fields[3].plain.?);
    try eqs("int32_t", held.fields[4].plain.?);

    // Constants.
    try eq(Value{ .int = 5 }, t.constants.get("GREEN").?.value);
    try eq(CType{ .int = .{ .bits = 32, .signed = true, .rank = .int } }, t.enums.get("enum color").?.type);
    try eq(Value{ .int = -3 }, t.constants.get("NEG").?.value);
    try eqs("int", t.constants.get("NEG").?.c_type);
    try eq(Value{ .int = 255 }, t.constants.get("SMALL_B").?.value);
    try eq(Value{ .int = 42 }, t.constants.get("MY_INT").?.value);
    try eq(Value{ .int = -7 }, t.constants.get("MY_NEG").?.value);
    try eq(Value{ .int = 0xFFFFFFFF }, t.constants.get("MY_HEX").?.value);
    try eqs("unsigned int", t.constants.get("MY_HEX").?.c_type);
    try eq(Value{ .int = std.math.maxInt(u64) }, t.constants.get("MY_ULL").?.value);
    try eq(Value{ .int = 4138 }, t.constants.get("MY_SHIFT").?.value);
    try eq(Value{ .int = 'x' }, t.constants.get("MY_CHAR").?.value);
    try eqs("hello\tworld\n", t.constants.get("MY_STR").?.value.string);
    try eqs("ab", t.constants.get("MY_CAT").?.value.string);
    try eq(Value{ .float = 1.5 }, t.constants.get("MY_FLOAT").?.value);
    try eq(Value{ .float = 6.02214076e23 }, t.constants.get("MY_DOUBLE").?.value);
    try eq(Value{ .int = 6 }, t.constants.get("MY_ENUMREF").?.value);
    try eq(Value{ .int = 64 }, t.constants.get("MY_SIZEOF").?.value);
    // Named, and no constant: each with why.
    try eqs("a pointer", t.macros.get("MY_PTR").?.why.?);
    try eqs("empty", t.macros.get("MY_EMPTY").?.why.?);
    try eqs("not an expression", t.macros.get("MY_TYPE").?.why.?);
    try eqs("not a constant", t.macros.get("MY_CALL").?.why.?);
    try eqs("int", t.macros.get("MY_CALL").?.c_type.?);
    try expect(!t.constants.contains("MY_PTR"));
    // Not named: not evaluated.
    try expect(!t.constants.contains("MY_UNNAMED"));
    try expect(t.macros.get("MY_FN").?.function_like);
    try eqs("x", t.macros.get("MY_FN").?.params[0]);

    // Functions.
    const add = t.functions.get("my_add").?;
    try eq(2, add.params.len);
    try eq(CType{ .int = .{ .bits = 32, .signed = true, .rank = .int } }, add.result);
    try eqs("int (*)(int, int)", add.c_type);
    try eqs("my_add", add.symbol);
    try expect(t.functions.get("my_printf").?.variadic);
    try expect(t.functions.get("my_twice").?.defined);
    try eqs("int \x01(int a0)", t.functions.get("my_twice").?.type.declarator);
    try eqs("my_cmp \x01(my_cmp a0, int (*a1)(int), const char *a2)", t.functions.get("my_pick").?.type.declarator);
    try eqs("int (*\x01(void))(int)", t.functions.get("my_picked").?.type.declarator);
    try expect(t.functions.get("my_late").?.defined);
    try eqs("struct grid \x01(struct grid a0, const struct node *a1, my_div_t a2)", t.functions.get("my_grid").?.type.declarator);
    try expect(!t.functions.get("my_add").?.defined);
    try eqs("`va_list`", t.functions.get("my_vprintf").?.params[1].unsupported);
    try eqs("my_stat_v2", t.functions.get("my_stat64").?.symbol);
    try eqs("`long double`", t.functions.get("my_ld").?.result.unsupported);
    try expect(t.functions.get("my_char").?.result.int.char);
    try eqs("int", t.globals.get("my_global").?.c_type);
    try eq(null, t.globals.get("my_global").?.fixed);
    try eqs("int", t.globals.get("my_read_only").?.c_type);
    try eqs("`const`", t.globals.get("my_read_only").?.fixed.?);
    try eqs("char **", t.globals.get("my_names").?.c_type);
    try eqs("an array", t.globals.get("my_names").?.fixed.?);
    try eqs("int (*)(int)", t.globals.get("my_hook").?.c_type);
    try eqs("my_global", t.globals.get("my_global").?.symbol.?);
    try eqs("my_errno_v2", t.globals.get("my_errno").?.symbol.?);
    try eq(null, t.globals.get("my_hidden").?.symbol);
    try eq(3, t.symbols.len);
    for (t.symbols, [_][]const u8{ "my_late", "my_counter", "my_shared" }) |s, want| try eqs(want, s);
}

test "an error in the header is the C front end's, at its line" {
    const gpa = std.testing.allocator;
    var state: std.heap.ArenaAllocator = .init(gpa);
    defer state.deinit();
    const arena = state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "c.h", .data = "int ok(void);\nint broken(void)\n#include <nonexistent_kova_test.h>\n" });
    const path = try tmp.dir.realPathFileAlloc(io, "c.h", arena);
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    const t = try read(arena, io, &env, host.target, path, null, &.{});
    try std.testing.expect(t.errors.len > 0);
    try std.testing.expectEqual(3, t.errors[0].line);
    try std.testing.expectEqualStrings("'nonexistent_kova_test.h' not found", t.errors[0].message);
}
