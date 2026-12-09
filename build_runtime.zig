//! Static runtime build with a cache shared across checkouts.
pub const build = @import("build.zig").buildStaticRuntime;
