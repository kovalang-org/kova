//! Target selection for C header reads.
const Target = @import("target.zig").Target;
const macos_min = @import("target.zig").macos_min;

/// Zig's (and Aro's) triple of `target`: on Linux GNU's C library for the host, musl's, which
/// its static executables link, for another; MinGW's on Windows, macOS from the oldest Kova
/// supports (`target.macos_min`), whose availability macros `c.h` then sees, and Emscripten's in
/// a browser.
pub fn triple(target: Target, native: bool) []const u8 {
    return switch (target.os) {
        inline else => |os| switch (target.arch) {
            inline else => |arch| switch (native) {
                inline else => |own| comptime arch.triple() ++ "-" ++ switch (os) {
                    .linux => if (own) "linux-gnu" else "linux-musl",
                    .macos => "macos." ++ macos_min ++ "-none",
                    .windows => "windows-gnu",
                    .browser => "emscripten",
                },
            },
        },
    };
}
