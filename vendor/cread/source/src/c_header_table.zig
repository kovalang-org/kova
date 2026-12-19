//! The declarations and diagnostics of a C header, independent of the reader and checker.
const std = @import("std");
const Target = @import("target.zig").Target;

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

pub const Error = struct {
    file: []const u8,
    line: u32,
    col: u32,
    line_text: []const u8,
    message: []const u8,
};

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
