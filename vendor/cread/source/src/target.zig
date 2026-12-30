//! The target a header is read for, `Target { arch, os }`, what its name in a triple is and
//! what the reader must know of it. The machine the reader runs on is `host/target.zig`'s.
//! C's data model on each target is Aro's, by the triple; `src/target/target.kova` has the
//! compiler's row for it, and a test of the compiler compares the two.
const std = @import("std");

/// In the order of the wire (`src/c_table/wire.kova`), as `Os` is.
pub const Arch = enum {
    x86_64,
    arm64,
    wasm,

    /// The name Zig, GCC and Clang give it in a triple: `aarch64`.
    pub fn triple(a: Arch) []const u8 {
        return switch (a) {
            .x86_64 => "x86_64",
            .arm64 => "aarch64",
            .wasm => "wasm32",
        };
    }
};
pub const Os = enum(u8) { linux, macos, windows, browser, android = 4, ios = 5, ios_simulator = 6 };

/// The oldest macOS Kova supports, `major.minor`, which `c.h`'s triple names
/// (`MACOS_MIN` in `src/target/target.kova`).
pub const macos_min = "15.0";

/// An architecture and an OS, named `os-arch` (`linux-x86_64`).
pub const Target = struct {
    arch: Arch,
    os: Os,

    const all = [_]Target{
        .{ .arch = .x86_64, .os = .linux },
        .{ .arch = .arm64, .os = .linux },
        .{ .arch = .x86_64, .os = .macos },
        .{ .arch = .arm64, .os = .macos },
        .{ .arch = .x86_64, .os = .windows },
        .{ .arch = .arm64, .os = .windows },
        .{ .arch = .wasm, .os = .browser },
        .{ .arch = .arm64, .os = .android },
        .{ .arch = .x86_64, .os = .android },
        .{ .arch = .arm64, .os = .ios },
        .{ .arch = .arm64, .os = .ios_simulator },
    };

    /// The target named `text`, exactly; null for any other text.
    pub fn parse(text: []const u8) ?Target {
        const dash = std.mem.indexOfScalar(u8, text, '-') orelse return null;
        for (all) |t| {
            if (std.mem.eql(u8, text[0..dash], @tagName(t.os)) and std.mem.eql(u8, text[dash + 1 ..], @tagName(t.arch))) return t;
        }
        return null;
    }

    pub fn eql(a: Target, b: Target) bool {
        return a.arch == b.arch and a.os == b.os;
    }

    /// What C's names start with as symbols in an object: `_main` on macOS.
    pub fn symbolPrefix(t: Target) []const u8 {
        return if (t.os == .macos or t.os == .ios or t.os == .ios_simulator) "_" else "";
    }
};
