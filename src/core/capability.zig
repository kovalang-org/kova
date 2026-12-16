//! Concrete task capabilities recognized at the scheduler boundary.
const declAt = @import("../checked.zig").declAt;
const std = @import("std");
const V = @import("values.zig");
const F = @import("../checked.zig").facts;

pub fn implementor(types: V.Types, ty: F.ValueTypeId) bool {
    const d = declAt(types, ty.source.namedIndex() orelse return false).*;
    return std.mem.eql(u8, d.name, "std::Io") or std.mem.eql(u8, d.name, "std::Cpu");
}
