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
    /// scope keeps it.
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
        if (std.debug.runtime_safety) std.debug.assert(n.hash == Name.hashOf(n.spelling));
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
