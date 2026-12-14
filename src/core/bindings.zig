//! Image-wide names and prototypes shared by the core code consumers.
const image = @import("../native/image.zig");
const G = @import("graph.zig");

pub const Visibility = enum { private, link_visible, exported, test_entry };

pub const Set = struct {
    private: []const image.Name,
    /// The appended part of `private`, for binding admission.
    copies: []const image.Name = &.{},
    imports: []const image.Name,
    callbacks: []const image.Name,
    witnesses: []const image.Name = &.{},
    outlines: []const image.Name,
    closures: []const image.Name,
    /// Each private entry's shape as its body and calls are emitted: with its
    /// transported homes as lanes (`transport.zig`).
    shapes: []const G.Shape,
    /// The shapes translation writes calls and entries with; `shapes` where
    /// nothing is transported.
    logical: []const G.Shape = &.{},
    import_shapes: []const G.Shape,
    pic: bool,
    hosted: bool,
};
