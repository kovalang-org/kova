//! Ordered C module slots shared by the installed std assets and runtime.
const std = @import("std");

/// The modules of `std` with C, each by its directory under `std/` (`crypto`): those that
/// hold a `c.h`, sorted, as `build.zig` lists them for the case runner too.
pub const modules = @import("std_files").c_modules;

/// The index in `modules` of the module of `std`'s file `file` (`std/crypto/p384.kova`), null
/// where its module has no C.
pub fn moduleOf(file: []const u8) ?usize {
    const d = std.fs.path.dirname(file) orelse return null;
    if (!std.mem.startsWith(u8, d, "std/")) return null;
    for (modules, 0..) |m, k| if (std.mem.eql(u8, m, d["std/".len..])) return k;
    return null;
}
