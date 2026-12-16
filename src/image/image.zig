//! Linker input: a set of relocatable fragments and an entry symbol.
//! Each fragment owns aligned sections with final permissions
//! RX, R or RW, initialized bytes and a zero-fill tail (including all-BSS).
//! Symbols define a section-relative range or declare an import. Fixups name
//! a source section/offset, a symbol table index in the same fragment, a
//! signed explicit addend, and a kind. Indexes only address records: local
//! definitions are private to a fragment; global definitions and imports
//! bind by qualified name across fragments. An export is a named definition
//! also visible outside the image. Resolution prefers an image definition to
//! an external provider; duplicate definitions are an error. No process
//! addresses, object-format records or library paths are part of this model.
//!
//! A kind belongs to the selected target; both its arithmetic/field encoding
//! and any writer's format mapping live outside this file. Symbols distinguish
//! ordinary addresses from thread-local storage. Hosted dynamic TLS uses
//! fixups in a descriptor (module and module-relative offset), then a call on
//! the accessing thread. In particular it never relocates a thread's address
//! into shared code or data. Static TLS has its own fixup kinds; a TLS
//! section describes a file's per-thread template.
//!
//! The memory consumer lays out and resolves the same fragments, applies
//! fixups into RW pages and publishes them with final permissions. A file
//! writer chooses its own layout and maps symbols, permissions and fixups to
//! its format, resolving internal references and retaining imports/exports
//! where needed. Archive extraction, weak binding and COMDAT selection are
//! linker responsibilities, not part of the image model. The target's fixup
//! kinds describe relocations; the writer builds tables or relaxes instructions.
//! A file writer must materialize any zero-fill bytes that a static fixup
//! initializes; those bytes cannot remain in an unbacked file section.
//! The ELF writer shares the image with the in-memory loader, not its layout
//! or DSO resolver. Executable-memory policy and instruction-cache publication
//! belong to the platform code, not the image.
const std = @import("std");

/// The return convention of a Kova main that cannot return an error.
pub const ExitStatus = enum { zero, returned_u8 };

pub const Error = std.mem.Allocator.Error || error{Unsupported};

pub const Permissions = enum { code, read_only, writable };
pub const Section = struct {
    permissions: Permissions,
    alignment: std.mem.Alignment = .@"1",
    bytes: []const u8 = &.{},
    zero_fill: usize = 0,
    storage: Storage = .ordinary,
    /// A body's row of the development PC table (`runtime/core/trace.h`): each file
    /// writer and the loader lay the rows out together, in their code's order.
    pc_table: bool = false,
};

/// Scope qualifies a spelling, e.g. a Kova package, runtime, or platform
/// support. It identifies a provider, not a filename or a lookup address.
pub const Name = struct {
    scope: []const u8,
    spelling: [:0]const u8,
    /// `hashOf(spelling)`, worked out once where the name is made, or read with it, and
    /// carried: a link looks a name up once for each symbol that names it, and a map keyed
    /// by names never hashes one again. The scope is left out, so a name moved to another
    /// scope keeps it. Only `init` and the fragment wire's reader make a name, and a safe
    /// build's reader checks the hash it reads, so no lookup checks it again: a spelling
    /// as long as a deeply nested type's would make each lookup cost its length.
    hash: u64,

    pub fn init(scope: []const u8, spelling: [:0]const u8) Name {
        return .{ .scope = scope, .spelling = spelling, .hash = hashOf(spelling) };
    }

    pub fn hashOf(spelling: []const u8) u64 {
        return std.hash.Wyhash.hash(0, spelling);
    }

    /// The same spelling in `scope`.
    pub fn inScope(n: Name, scope: []const u8) Name {
        return .{ .scope = scope, .spelling = n.spelling, .hash = n.hash };
    }
};
pub const NameContext = struct {
    pub fn hash(_: NameContext, n: Name) u64 {
        return n.hash;
    }
    pub fn eql(_: NameContext, x: Name, y: Name) bool {
        if (x.hash != y.hash) {
            if (std.debug.runtime_safety) std.debug.assert(!std.mem.eql(u8, x.spelling, y.spelling));
            return false;
        }
        return std.mem.eql(u8, x.spelling, y.spelling) and std.mem.eql(u8, x.scope, y.scope);
    }
};

pub fn NameMap(comptime Value: type) type {
    return std.HashMapUnmanaged(Name, Value, NameContext, std.hash_map.default_max_load_percentage);
}

pub const Storage = enum { ordinary, thread_local };
pub const Range = struct {
    section: usize,
    offset: usize = 0,
    size: usize,
};
pub const Symbol = struct {
    /// Debug role for fragment-local executable code; never a binding key.
    local_code: ?struct { role: []const u8, size: ?usize = null } = null,
    storage: Storage = .ordinary,
    linkage: union(enum) {
        local: Range,
        global: Definition,
        exported: Definition,
        imported: Name,
    },

    pub const Definition = struct { name: Name, range: Range };

    pub fn range(s: Symbol) ?Range {
        return switch (s.linkage) {
            .local => |r| r,
            .global, .exported => |d| d.range,
            .imported => null,
        };
    }
};

/// An opaque tag in the selected target's relocation vocabulary.
pub const Kind = enum(u16) { _ };
pub const Fixup = struct {
    section: usize,
    offset: usize,
    symbol: usize,
    kind: Kind,
    addend: i64 = 0,
};
pub const Fragment = struct {
    from_pack: bool = false,
    sections: []const Section,
    symbols: []const Symbol,
    fixups: []const Fixup = &.{},
    /// Pre-optimization digests of inlined bodies, in graft order; fragment comparison uses them.
    inlined_digests: []const [32]u8 = &.{},
};
pub const Ref = struct { fragment: usize, symbol: usize };
pub const Image = struct {
    fragments: []const Fragment,
    entry: Ref,
};

/// A measuring control (`KOVA_INTERNAL_LAYOUT_SEED`): `fragments` with zero bytes before the
/// code of each code section, fewer than 64 (one cache line), drawn from a nonzero `seed` and
/// the section's place among the code sections, in steps of the section's alignment, which
/// x86-64 emission counts on (a loop kept inside one fetch line), or of `step` where nothing
/// reads a body's alignment (arm64: one instruction). A padded section's symbols and fixups
/// move with its code, so every writer, Kova's linker or an object for the system's, places
/// the body that much later: the first pad moves all the code, each later one a body against
/// the others, and the pads add up, so a body far into the code lands anywhere in a page. The
/// zeros are never run. Placement alone moves a program's cycles by a few percent, so a
/// change is timed over several seeds; the code grows by about 30 bytes a body.
pub fn padCode(a: std.mem.Allocator, fragments: []const Fragment, seed: u64, step: ?usize) Error![]const Fragment {
    const out = try a.dupe(Fragment, fragments);
    var index: u64 = 0;
    for (out) |*f| {
        var pads: []usize = &.{};
        for (f.sections, 0..) |s, i| {
            if (s.permissions != .code or s.bytes.len == 0) continue;
            index += 1;
            const unit = step orelse s.alignment.toByteUnits();
            if (unit >= 64) continue;
            const draw = std.hash.Wyhash.hash(seed, std.mem.asBytes(&index)) % 64;
            if (draw < unit) continue;
            if (pads.len == 0) {
                pads = try a.alloc(usize, f.sections.len);
                @memset(pads, 0);
            }
            pads[i] = @intCast(draw - draw % unit);
        }
        if (pads.len == 0) continue;
        const sections = try a.dupe(Section, f.sections);
        for (sections, pads) |*s, pad| if (pad != 0) {
            const bytes = try a.alloc(u8, pad + s.bytes.len);
            @memset(bytes[0..pad], 0);
            @memcpy(bytes[pad..], s.bytes);
            s.bytes = bytes;
        };
        const symbols = try a.dupe(Symbol, f.symbols);
        for (symbols) |*sym| switch (sym.linkage) {
            .local => |*r| r.offset += pads[r.section],
            .global, .exported => |*d| d.range.offset += pads[d.range.section],
            .imported => {},
        };
        const fixups = try a.dupe(Fixup, f.fixups);
        for (fixups) |*fix| fix.offset += pads[fix.section];
        f.sections, f.symbols, f.fixups = .{ sections, symbols, fixups };
    }
    return out;
}

test "padCode moves each body by under 64 bytes in its steps, with its symbols and fixups" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const code = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8 };
    var fragments: [16]Fragment = undefined;
    for (&fragments) |*f| f.* = .{
        .sections = &.{ .{ .permissions = .code, .alignment = .@"16", .bytes = &code }, .{ .permissions = .read_only, .bytes = &code } },
        .symbols = &.{
            .{ .linkage = .{ .local = .{ .section = 0, .offset = 4, .size = 4 } } },
            .{ .linkage = .{ .global = .{ .name = .init("t", "data"), .range = .{ .section = 1, .size = 8 } } } },
        },
        .fixups = &.{ .{ .section = 0, .offset = 2, .symbol = 1, .kind = @fromBackingInt(@intCast(1)) }, .{ .section = 1, .offset = 0, .symbol = 0, .kind = @fromBackingInt(@intCast(1)) } },
    };
    for ([_]?usize{ null, 4 }) |step| {
        var seen: std.bit_set.IntegerBitSet(16) = .empty;
        for (1..4) |seed| for (try padCode(a, &fragments, seed, step)) |f| {
            const pad = f.sections[0].bytes.len - code.len;
            try std.testing.expect(pad < 64 and pad % (step orelse 16) == 0);
            seen.set(pad / 4);
            try std.testing.expectEqualSlices(u8, &code, f.sections[0].bytes[pad..]);
            try std.testing.expectEqualSlices(u8, &code, f.sections[1].bytes);
            try std.testing.expectEqual(4 + pad, f.symbols[0].range().?.offset);
            try std.testing.expectEqual(0, f.symbols[1].range().?.offset);
            try std.testing.expectEqual(2 + pad, f.fixups[0].offset);
            try std.testing.expectEqual(0, f.fixups[1].offset);
        };
        try std.testing.expect(seen.count() >= @as(usize, if (step == null) 4 else 12));
    }
}

/// A binding exists only while consuming the image. TLS bindings contain no
/// thread address, even if a platform sampled one to compute the offset.
pub const Binding = union(Storage) {
    ordinary: usize,
    thread_local: ThreadBinding,
};
pub const ThreadBinding = struct { module: usize, offset: usize };

/// Apply a selected target's kind. Place is the address of the field itself;
/// the slice starts there and never extends beyond its source section.
pub const Relocate = *const fn ([]u8, usize, Binding, i64, Kind) Error!void;

/// A selected target's in-memory relocation: how it applies a kind, and, where its
/// fixups can't be trusted to reach a provider's code, the trampoline the loader places
/// in the image's code once per external definition they name.
pub const Relocator = struct {
    apply: Relocate,
    trampoline: ?Trampoline = null,
};
pub const Trampoline = struct {
    /// Bytes of one trampoline, which is also its alignment.
    size: usize,
    /// Whether a fixup of this kind binds an external definition through its trampoline
    /// rather than to the definition itself.
    through: *const fn (Kind) bool,
    /// Writes `size` bytes of code that jump to `target` from wherever they are placed.
    write: *const fn ([]u8, usize) void,
};
pub const Resolver = struct {
    context: ?*anyopaque = null,
    lookup: *const fn (?*anyopaque, Name, Storage) Error!Binding = unresolved,

    fn unresolved(_: ?*anyopaque, _: Name, _: Storage) Error!Binding {
        return error.Unsupported;
    }
};
