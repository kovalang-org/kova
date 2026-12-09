//! File-link metadata alongside a neutral fragment. The hosted loader does
//! not consume these inputs. Object readers translate into these records.
const std = @import("std");
const image = @import("image.zig");

pub const Object = struct {
    fragment: image.Fragment,
    // An empty slice means all defaults (the generated-code case).
    sections: []const Section = &.{},
    symbols: []const Symbol = &.{},
    groups: []const []const u8 = &.{},
    /// The format's name of a relocation the writer doesn't encode, `R_AARCH64_TLSDESC_CALL`:
    /// the object is refused if it is linked.
    refused: ?[:0]const u8 = null,

    pub fn section(o: Object, i: usize) Section {
        return if (o.sections.len == 0) .{} else o.sections[i];
    }
    pub fn symbol(o: Object, i: usize) Symbol {
        return if (o.symbols.len == 0) .{} else o.symbols[i];
    }
};

pub const Section = struct {
    group: ?usize = null,
    array: ?Array = null,
    string_unit: ?usize = null, // byte width of a character in separable terminated strings
    /// Mach-O's descriptors of thread-local variables, which `dyld` finds by their section:
    /// the writer keeps them together.
    thread_descriptors: bool = false,
    /// Kept by a link that leaves out what nothing reaches, as Mach-O's no-dead-strip marks
    /// ask.
    retain: bool = false,
};
pub const Array = struct {
    kind: Kind,
    priority: ?u16 = null,

    pub const Kind = enum { init, fini };
};
pub const Symbol = struct {
    weak: bool = false,
    /// Original spelling and type, including named C locals outside the binding namespace.
    debug: ?Debug = null,
    value: union(enum) {
        /// Use image.Symbol's ordinary linkage and range.
        regular,
        absolute: usize,
        /// File/debug metadata: never an address in a loadable section.
        omitted,
    } = .regular,

    pub const Debug = struct {
        name: [:0]const u8,
        kind: enum { unspecified, object, function, tls },
    };
};

pub fn cName(spelling: [:0]const u8) image.Name {
    return .{ .scope = "C", .spelling = spelling };
}

pub const ReadError = std.mem.Allocator.Error || error{ InvalidObject, UnsupportedObject };
pub const Archive = struct {
    bytes: []const u8,
    index: []const Entry, // grouped in physical member order
    read: *const fn (std.mem.Allocator, []const u8, usize) ReadError!Object,

    pub const Entry = struct { name: image.Name, member: usize };
};

pub const LinkIssue = union(enum) {
    undefined_symbol: image.Name,
    duplicate_symbol: image.Name,
    /// An input object needs a relocation the writer doesn't encode, by its ELF name.
    unsupported_relocation: [:0]const u8,
    /// The code, this many bytes, is past what a direct branch spans (arm64's 128 MiB): no
    /// veneers.
    branch_range: usize,
};
