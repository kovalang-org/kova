//! The machine `kova` runs on: its `Target`, its C library, and the facts host code
//! branches on. The one file that reads Zig's `builtin` target; compiler code asks here
//! for the host and takes the target it builds for as a `Target` value.
const std = @import("std");
const builtin = @import("builtin");
const T = @import("../target.zig");

/// The host as a target: what a build is for unless asked otherwise. `kova` itself is built
/// only for a machine that is one.
pub const target: T.Target = .{
    .arch = switch (builtin.cpu.arch) {
        .x86_64 => .x86_64,
        .aarch64 => .arm64,
        else => @compileError("kova runs on x86-64 and arm64 machines"),
    },
    .os = switch (builtin.os.tag) {
        .linux => .linux,
        .macos => .macos,
        .windows => .windows,
        else => @compileError("kova runs on Linux, macOS and Windows"),
    },
};

/// The C library `kova` itself links, which programs loaded in its process and those the
/// system's C compiler links share; null when it links none or one other than these.
pub const libc: ?T.Libc = if (!builtin.link_libc) null else switch (builtin.abi) {
    .gnu => .gnu,
    .musl => .musl,
    else => null,
};

pub const linux = builtin.os.tag == .linux;

/// The suffix of an executable's file name: `.exe` on Windows.
pub const exe_suffix = builtin.target.exeFileExt();

/// Whether the install carries the inputs of an executable Kova's linker writes for `t`
/// (`build.zig`, `precompiled.writes`).
pub fn writes(t: T.Target) bool {
    return @import("../precompiled.zig").writes(builtin.target, t.os);
}

/// Whether `kova` here makes code for `t` (`--target`): for the host, and for another target
/// whose programs Kova's linker writes here (`writes`): from Linux and from a Mac, every
/// target `codegen` names.
pub fn builds(t: T.Target) bool {
    return t.codegen() and (t.eql(target) or writes(t));
}

/// The machine of an image beside the host's own C library, loaded in `kova`'s process or
/// linked by the system's C compiler, for `t`: null unless `t` is the host and the host's
/// C library is GNU's.
pub fn gnuMachine(t: T.Target) ?@import("../native/machine.zig").Machine {
    if (libc != .gnu or !target.eql(t)) return null;
    return .gnu(t);
}

/// Where the host's C compiler finds system headers for `t`, the host, after its own. On
/// Linux, as GCC and Clang search: `/usr/local/include`, the multiarch directory of `t`'s
/// architecture, `/usr/include`. On macOS, which has no `/usr/include`, as Apple's Clang
/// searches: the SDK's `usr/include`, of the SDK `SDKROOT` names when it is an absolute
/// path, as Clang takes it, else of the one `xcrun --show-sdk-path` gives (`macosSdk`);
/// none without either. Directories that don't exist are skipped.
pub fn cIncludes(arena: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, t: T.Target) ![]const []const u8 {
    if (builtin.os.tag == .macos) {
        const named = env.get("SDKROOT") orelse "";
        const sdk = if (std.fs.path.isAbsolute(named)) named else try macosSdk(io, env) orelse return &.{};
        return arena.dupe([]const u8, &.{try std.fs.path.join(arena, &.{ sdk, "usr/include" })});
    }
    return switch (t.arch) {
        inline else => |arch| &.{ "/usr/local/include", "/usr/include/" ++ comptime arch.triple() ++ "-linux-gnu", "/usr/include" },
    };
}

/// The SDK `xcrun --show-sdk-path` gives, found once per process. With neither
/// `DEVELOPER_DIR` nor `SDKROOT` set and Apple's `/usr/bin/xcrun` the one on the `PATH`,
/// that is the default SDK of the developer directory `xcode-select` chose, which its link
/// `/var/db/xcode_select_link` names: Xcode's
/// `Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk` or the Command Line Tools'
/// `SDKs/MacOSX.sdk`, taken where it exists without starting `xcrun`, which costs about
/// 5 ms. (An Xcode whose license isn't accepted yet may differ: where `xcrun` refuses, its
/// SDK's headers still read here, and a build's C driver names the fix.) Otherwise `xcrun` is asked: null
/// where it fails, as without Apple's Command Line Tools, or takes over 20 s, or gives no
/// absolute path. The header not found then names the fix (`c_build.readHeaders`).
fn macosSdk(io: std.Io, env: *const std.process.Environ.Map) !?[]const u8 {
    const Sdk = struct {
        var lock: std.Io.Mutex = .init;
        var asked = false;
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        var path: ?[]const u8 = null;
    };
    try Sdk.lock.lock(io);
    defer Sdk.lock.unlock(io);
    if (Sdk.asked) return Sdk.path;
    Sdk.asked = true;
    Sdk.path = try selectedSdk(io, env, &Sdk.buf) orelse try xcrunSdk(io, env, &Sdk.buf);
    return Sdk.path;
}

/// The default SDK of the developer directory `xcode-select` chose, in `buf`: null where
/// `xcrun` might give another, as with `DEVELOPER_DIR` or `SDKROOT` set or another `xcrun`
/// first on the `PATH` (Nix's finds its own SDK), or none is found.
fn selectedSdk(io: std.Io, env: *const std.process.Environ.Map, buf: []u8) !?[]const u8 {
    if (env.get("DEVELOPER_DIR") != null or env.get("SDKROOT") != null) return null;
    var program: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const xcrun = @import("../c_tools.zig").findProgram(io, env, "xcrun", &program) orelse return null;
    if (!std.mem.eql(u8, xcrun, "/usr/bin/xcrun")) return null;
    var link: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = std.Io.Dir.readLinkAbsolute(io, "/var/db/xcode_select_link", &link) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return null,
    };
    return developerSdk(io, link[0..len], buf);
}

/// The default SDK `xcrun` takes in the developer directory `developer`, in `buf`, where
/// it exists.
fn developerSdk(io: std.Io, developer: []const u8, buf: []u8) !?[]const u8 {
    if (!std.fs.path.isAbsolute(developer)) return null;
    for ([_][]const u8{ "Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk", "SDKs/MacOSX.sdk" }) |sdk| {
        const path = std.fmt.bufPrint(buf, "{s}/{s}", .{ developer, sdk }) catch return null;
        std.Io.Dir.accessAbsolute(io, path, .{}) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => continue,
        };
        return path;
    }
    return null;
}

/// The SDK `xcrun --show-sdk-path` gives, in `buf`.
fn xcrunSdk(io: std.Io, env: *const std.process.Environ.Map, buf: []u8) !?[]const u8 {
    var scratch: std.heap.ArenaAllocator = .init(@import("../arena_backing.zig").allocator);
    defer scratch.deinit();
    const run = std.process.run(scratch.allocator(), io, .{
        .argv = &.{ "xcrun", "--show-sdk-path" },
        .environ_map = env,
        .stdout_limit = .limited(buf.len + 1),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(20), .clock = .awake } },
    }) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return null,
    };
    if (run.term != .exited or run.term.exited != 0) return null;
    const got = std.mem.trim(u8, run.stdout, " \t\r\n");
    if (!std.fs.path.isAbsolute(got) or got.len > buf.len) return null;
    @memcpy(buf[0..got.len], got);
    return buf[0..got.len];
}

/// The host's own CPU, which Aro reads `c.h` for when the target is the host, as its C
/// compiler does: its triple and its features, as Zig writes them.
pub fn nativeCpu(io: std.Io, arena: std.mem.Allocator) !struct { triple: []const u8, features: []const u8 } {
    const native = try std.zig.system.resolveTargetQuery(io, .{ .dynamic_linker = .init(null) });
    const query = std.Target.Query.fromTarget(&native);
    return .{ .triple = try query.zigTriple(arena), .features = try query.serializeCpuAlloc(arena) };
}

/// Tests of the macOS SDK, which only a Mac has: built there alone (`main.zig`).
pub const sdk_tests = struct {
    test "the SDK found without xcrun is xcrun's" {
        const io = std.testing.io;
        var env: std.process.Environ.Map = .init(std.testing.allocator);
        defer env.deinit();
        try env.put("PATH", "/usr/bin");
        var selected: [std.Io.Dir.max_path_bytes]u8 = undefined;
        var asked: [std.Io.Dir.max_path_bytes]u8 = undefined;
        // A Mac without Xcode or the Command Line Tools has neither.
        const sdk = try selectedSdk(io, &env, &selected) orelse return error.SkipZigTest;
        try std.testing.expectEqualStrings((try xcrunSdk(io, &env, &asked)).?, sdk);

        // Every developer directory installed, Xcode's, a beta's or the Command Line
        // Tools', as `xcode-select` would choose it: `xcrun` takes it from `DEVELOPER_DIR`.
        var developers: std.ArrayList([]const u8) = .empty;
        defer {
            for (developers.items) |d| std.testing.allocator.free(d);
            developers.deinit(std.testing.allocator);
        }
        try developers.append(std.testing.allocator, try std.testing.allocator.dupe(u8, "/Library/Developer/CommandLineTools"));
        if (std.Io.Dir.openDirAbsolute(io, "/Applications", .{ .iterate = true })) |apps| {
            defer apps.close(io);
            var it = apps.iterate();
            while (try it.next(io)) |e| if (std.mem.startsWith(u8, e.name, "Xcode") and std.mem.endsWith(u8, e.name, ".app")) {
                try developers.append(std.testing.allocator, try std.fmt.allocPrint(std.testing.allocator, "/Applications/{s}/Contents/Developer", .{e.name}));
            };
        } else |_| {}
        for (developers.items) |developer| {
            const own = try developerSdk(io, developer, &selected) orelse continue;
            try env.put("DEVELOPER_DIR", developer);
            try std.testing.expectEqualStrings((try xcrunSdk(io, &env, &asked)).?, own);
        }
        // `DEVELOPER_DIR` set: `xcrun` is asked.
        try std.testing.expect(try selectedSdk(io, &env, &selected) == null);

        // Another `xcrun` first on the `PATH` is asked too.
        _ = env.swapRemove("DEVELOPER_DIR");
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.writeFile(io, .{ .sub_path = "xcrun", .data = "", .flags = .{ .permissions = .executable_file } });
        const root = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
        defer std.testing.allocator.free(root);
        const path = try std.fmt.allocPrint(std.testing.allocator, "{s}:/usr/bin", .{root});
        defer std.testing.allocator.free(path);
        try env.put("PATH", path);
        try std.testing.expect(try selectedSdk(io, &env, &selected) == null);
    }
};
