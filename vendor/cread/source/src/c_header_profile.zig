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
                    .android => "linux-android29",
                    .ios => "apple-ios.17.4-none",
                    .ios_simulator => "apple-ios.17.4-simulator",
                },
            },
        },
    };
}

/// The processor of `target` where it isn't its architecture's baseline, as `-mcpu` takes it: every
/// 64-bit x86 Android device has SSE4.2, and Clang compiles for it.
pub fn cpu(target: Target) ?[]const u8 {
    if (target.os == .android and target.arch == .x86_64) return "baseline+sse4_2+popcnt+cx16";
    // Apple Clang defaults to the original arm64 iPhone on device and the first Apple Silicon
    // Mac on macOS and in the simulator. Its M1 enables Armv8.5-A over Zig's M1 feature set.
    if (target.os == .ios) return "apple_a7+fmv";
    if (target.os == .ios_simulator or (target.os == .macos and target.arch == .arm64)) return "apple_m1+v8_5a+fmv";
    return null;
}
