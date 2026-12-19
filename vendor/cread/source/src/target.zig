//! The target a build is for, `Target { arch, os }`, what follows from it, the layout every
//! target shares, and the target words of file and module names (design/modules.md, Platform
//! differences). The machine `kova` runs on is `host/target.zig`'s: nothing here asks it.
//!
//! Target-specific files aren't supported: target suffixes are rejected so adding support
//! cannot change which existing files build.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Arch = enum {
    x86_64,
    arm64,

    /// The name Zig, GCC and Clang give it in a triple: `aarch64`.
    pub fn triple(a: Arch) []const u8 {
        return switch (a) {
            .x86_64 => "x86_64",
            .arm64 => "aarch64",
        };
    }

    /// The name prose gives it: `x86-64`.
    pub fn text(a: Arch) []const u8 {
        return switch (a) {
            .x86_64 => "x86-64",
            .arm64 => "arm64",
        };
    }
};
pub const Os = enum { linux, macos, windows };

/// The oldest macOS Kova supports, `major.minor`: what the runtime, `std`'s C and a release
/// `kova` are built for (`build.zig`), what Kova's Mach-O files and the system link name, and
/// `c.h`'s triple (the runtime's `os_sync_wait_on_address` alone needs 14.4). The tools that
/// build for macOS read it from this line.
pub const macos_min = "15.0";
pub const macos_min_version = std.SemanticVersion.parse(macos_min ++ ".0") catch unreachable;

/// What a build is for: an architecture and an OS, named `os-arch` (`linux-x86_64`). The C
/// library and how an image is linked or loaded are separate choices (`Libc`), not targets.
pub const Target = struct {
    arch: Arch,
    os: Os,

    pub const x86_64_linux: Target = .{ .arch = .x86_64, .os = .linux };
    pub const arm64_linux: Target = .{ .arch = .arm64, .os = .linux };
    pub const arm64_macos: Target = .{ .arch = .arm64, .os = .macos };

    /// Every target, in the order `kova` lists them.
    pub const all = all: {
        var list: [std.enums.values(Os).len * std.enums.values(Arch).len]Target = undefined;
        var i = 0;
        for (std.enums.values(Os)) |os| for (std.enums.values(Arch)) |arch| {
            list[i] = .{ .arch = arch, .os = os };
            i += 1;
        };
        break :all list;
    };

    /// `os-arch`, as a package's `targets` line and `--target` write it.
    pub fn name(t: Target) []const u8 {
        return switch (t.os) {
            inline else => |os| switch (t.arch) {
                inline else => |arch| @tagName(os) ++ "-" ++ @tagName(arch),
            },
        };
    }

    /// The target named `text`, exactly as `name` writes it; null for any other text.
    pub fn parse(text: []const u8) ?Target {
        for (all) |t| if (std.mem.eql(u8, t.name(), text)) return t;
        return null;
    }

    pub fn eql(a: Target, b: Target) bool {
        return a.arch == b.arch and a.os == b.os;
    }

    /// Whether `kova` makes machine code for it; `check` takes every target. Code for
    /// `linux-arm64` is a written static program, with musl and the runtime; for
    /// `macos-arm64`, a program Apple's linker links on a Mac.
    pub fn codegen(t: Target) bool {
        return t.eql(.x86_64_linux) or t.eql(.arm64_linux) or t.eql(.arm64_macos);
    }

    /// The widths, signs and types C's basic types have, beyond the pointer every target
    /// shares, as its C compiler has them.
    pub const DataModel = struct {
        long_bits: u8,
        char_signed: bool,
        long_double: LongDouble,
        /// The type of `int64_t`, which an `i64` or a `u64` is, and of `size_t` and
        /// `ptrdiff_t`, which a `usize` or an `isize` is: `long` or `long long`.
        int64: Wide,
        size: Wide,

        pub const LongDouble = enum {
            x87_80,
            binary128,
            double,

            /// The bytes one takes: x87's 80 bits and IEEE quad precision take sixteen.
            pub fn bytes(ld: LongDouble) u8 {
                return if (ld == .double) 8 else 16;
            }
        };
        pub const Wide = enum { long, long_long };
    };

    pub fn cDataModel(t: Target) DataModel {
        return switch (t.arch) {
            .x86_64 => switch (t.os) {
                .linux => .{ .long_bits = 64, .char_signed = true, .long_double = .x87_80, .int64 = .long, .size = .long },
                .macos => .{ .long_bits = 64, .char_signed = true, .long_double = .x87_80, .int64 = .long_long, .size = .long },
                // MinGW's `long double`, as Zig's Windows headers are; MSVC's is `double`.
                .windows => .{ .long_bits = 32, .char_signed = true, .long_double = .x87_80, .int64 = .long_long, .size = .long_long },
            },
            .arm64 => switch (t.os) {
                .linux => .{ .long_bits = 64, .char_signed = false, .long_double = .binary128, .int64 = .long, .size = .long },
                .macos => .{ .long_bits = 64, .char_signed = true, .long_double = .double, .int64 = .long_long, .size = .long },
                .windows => .{ .long_bits = 32, .char_signed = true, .long_double = .double, .int64 = .long_long, .size = .long_long },
            },
        };
    }

    pub const ObjectFormat = enum { elf, macho, coff };

    pub fn objectFormat(t: Target) ObjectFormat {
        return switch (t.os) {
            .linux => .elf,
            .macos => .macho,
            .windows => .coff,
        };
    }

    /// What C's names start with as symbols in an object: `_main` on macOS.
    pub fn symbolPrefix(t: Target) []const u8 {
        return if (t.os == .macos) "_" else "";
    }

    /// The largest page an image's segments must be aligned for: arm64 Linux kernels run with
    /// 4, 16 or 64 KiB pages, Apple silicon's are 16 KiB.
    pub fn maxSegmentAlignment(t: Target) u32 {
        return switch (t.os) {
            .linux => if (t.arch == .arm64) 64 << 10 else 4 << 10,
            .macos => if (t.arch == .arm64) 16 << 10 else 4 << 10,
            .windows => 4 << 10,
        };
    }

    pub fn format(t: Target, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.writeAll(t.name());
    }
};

/// The C library an image links: GNU's beside a dynamic loader (the in-memory and system-linked
/// routes), musl in a written static executable, or the OS's own where it has one alone
/// (macOS's `libSystem`, which its linker links).
pub const Libc = enum { gnu, musl, system };

/// The width of a pointer, of `usize` and of `isize` on every target, and their byte order.
/// The checker uses these sizes and `c_target.zig` checks them against the C toolchain.
pub const pointer_bits = 64;
/// Fundamental malloc alignment on the supported x86-64 Linux target.
pub const heap_alignment = 16;
pub const little_endian = true;

/// A value of any struct, enum, array or C struct takes fewer bytes than this, 2^50 (1 PiB),
/// a provisional limit like Go's on a 64-bit target: past any
/// machine's memory, far below what C compilers refuse (clang 2^60, gcc 2^63), so sizes
/// under it add and align in a `u64` without overflow (`checked.zig`'s `Layout`;
/// `type-too-big`). A `?T` or `T!E` of one just under it is checked only where a type
/// holds it: a local of one compiles, under 2^52 bytes, far below C's.
pub const max_size: u64 = 1 << 50;

/// The targets a target word of a file's name covers: a bit per `Os` and per `Arch`.
const Word = struct {
    os: u3,
    arch: u2,
    /// The word as this compiler writes it: `linux`, `x86_64`, `linux-arm64`.
    text: []const u8,

    const every_os: u3 = 0b111;
    const every_arch: u2 = 0b11;

    fn of(os: Os) u3 {
        return @as(u3, 1) << @backingInt(os);
    }

    fn ofArch(arch: Arch) u2 {
        return @as(u2, 1) << @backingInt(arch);
    }

    fn overlaps(a: Word, b: Word) bool {
        return a.os & b.os != 0 and a.arch & b.arch != 0;
    }
};

/// The words: the OSes, `unix` the one family, and the architectures. No word is both an OS
/// and an architecture. A word missing here is an error in a file's name, so adding one
/// later changes no file that compiles (provisional: the smallest list).
const words = [_]Word{
    .{ .text = "linux", .os = Word.of(.linux), .arch = Word.every_arch },
    .{ .text = "macos", .os = Word.of(.macos), .arch = Word.every_arch },
    .{ .text = "windows", .os = Word.of(.windows), .arch = Word.every_arch },
    .{ .text = "unix", .os = Word.of(.linux) | Word.of(.macos), .arch = Word.every_arch },
    .{ .text = "x86_64", .os = Word.every_os, .arch = Word.ofArch(.x86_64) },
    .{ .text = "arm64", .os = Word.every_os, .arch = Word.ofArch(.arm64) },
};

/// Other toolchains' spellings of a word, each with this compiler's.
const spellings = [_][2][]const u8{
    .{ "amd64", "x86_64" },  .{ "x64", "x86_64" }, .{ "aarch64", "arm64" },
    .{ "darwin", "macos" },  .{ "osx", "macos" },  .{ "win32", "windows" },
    .{ "win64", "windows" }, .{ "posix", "unix" },
};

/// The target `w` names: a word, another toolchain's spelling of one, or an OS and an
/// architecture joined by `-`, in either order.
fn word(arena: Allocator, w: []const u8) !?Word {
    if (single(w)) |t| return t;
    const dash = std.mem.indexOfScalar(u8, w, '-') orelse return null;
    const a = single(w[0..dash]) orelse return null;
    const b = single(w[dash + 1 ..]) orelse return null;
    return try pair(arena, a, b);
}

/// A word in any case: `Linux` is `linux` written another way.
fn single(w: []const u8) ?Word {
    var text = w;
    for (spellings) |s| if (std.ascii.eqlIgnoreCase(w, s[0])) {
        text = s[1];
    };
    for (words) |t| if (std.ascii.eqlIgnoreCase(text, t.text)) return t;
    return null;
}

/// One OS and one architecture, in either order, as `os-arch`; null for any other two.
fn pair(arena: Allocator, a: Word, b: Word) !?Word {
    const os, const arch = if (a.arch == Word.every_arch) .{ a, b } else .{ b, a };
    if (@popCount(os.os) != 1 or os.arch != Word.every_arch or arch.os != Word.every_os) return null;
    return .{ .os = os.os, .arch = arch.arch, .text = try std.fmt.allocPrint(arena, "{s}-{s}", .{ os.text, arch.text }) };
}

/// What is wrong with a file's name, if anything, and the fix.
pub const Problem = struct { message: []const u8, fix: []const u8 };

/// The problem of the dotted parts of `name`, a file's name ending in `.kova`: between the
/// name and `.kova` stand at most a target and then `test`. A target is kept for files for
/// one target, which aren't built; any other part is part of the name, written with `_`.
pub fn fileName(arena: Allocator, name: []const u8) !?Problem {
    const stem = name[0 .. name.len - ".kova".len];
    var parts = std.mem.splitScalar(u8, stem, '.');
    // Fix suggestions fold dotted parts into the name in `all`, or omit the target in
    // `rest`. The first `.test` is preserved separately.
    var all: std.ArrayList(u8) = .empty;
    var rest: std.ArrayList(u8) = .empty;
    try all.appendSlice(arena, parts.first());
    try rest.appendSlice(arena, all.items);
    var tested = false;
    var twice = false;
    var target: ?Word = null;
    var second: ?Word = null;
    var other: ?[]const u8 = null;
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, "test")) {
            if (!tested) {
                tested = true;
                continue;
            }
            twice = true;
        }
        try all.print(arena, "_{s}", .{part});
        std.mem.replaceScalar(u8, all.items, '-', '_');
        if (try word(arena, part)) |t| {
            if (target) |have| {
                if (try pair(arena, have, t)) |both| {
                    target = both;
                    continue;
                }
                if (second == null) second = t;
            } else {
                target = t;
                continue;
            }
        }
        if (other == null) other = part;
        try rest.print(arena, "_{s}", .{part});
    }
    const test_part = if (tested) ".test" else "";
    const today = try rename(arena, all.items, test_part);
    if (twice) return .{
        .message = try std.fmt.allocPrint(arena, "`{s}` has the part `.test` twice, and a test file's name has it once, last", .{name}),
        .fix = today,
    };
    if (target) |t| {
        const kept = "and files for one target aren't built yet";
        const fix = try std.fmt.allocPrint(arena, "until they are, {s}, a file for every target", .{today});
        if (second) |u| return .{
            .message = try std.fmt.allocPrint(arena, "`{s}` names two targets, `{s}` and `{s}`, and a file is for at most one (an OS, an architecture, `os-arch`, or `unix`), {s}", .{ name, t.text, u.text, kept }),
            .fix = fix,
        };
        std.mem.replaceScalar(u8, rest.items, '-', '_');
        const spelled = try std.fmt.allocPrint(arena, "{s}.{s}{s}.kova", .{ try toSnakeCase(arena, rest.items), t.text, test_part });
        const message = if (std.mem.eql(u8, spelled, name))
            try std.fmt.allocPrint(arena, "`{s}` names a target, `{s}`, {s}: the word is kept for them", .{ name, t.text, kept })
        else
            try std.fmt.allocPrint(arena, "`{s}` names a target, written `{s}`, {s}", .{ name, spelled, kept });
        return .{ .message = message, .fix = fix };
    }
    const part = other orelse return null;
    return .{
        .message = try std.fmt.allocPrint(arena, "a dotted part of a file's name is a target or `test`, and `.{s}` in `{s}` is neither", .{ part, name }),
        .fix = today,
    };
}

/// Whether `name`, a module's, a package's or a file's before its dotted parts, is
/// lowercase `snake_case`: a lowercase letter, then lowercase letters, digits and `_`.
pub fn snakeCase(name: []const u8) bool {
    return name.len > 0 and std.ascii.isLower(name[0]) and for (name) |ch| {
        if (!std.ascii.isLower(ch) and !std.ascii.isDigit(ch) and ch != '_') break false;
    } else true;
}

/// The fix that renames a file to `name` (`-` as `_`) in `snake_case`, then `parts`, as
/// `.test`; in words where that isn't a name (`2d`).
pub fn rename(arena: Allocator, name: []const u8, parts: []const u8) ![]const u8 {
    const snake = try toSnakeCase(arena, try std.mem.replaceOwned(u8, arena, name, "-", "_"));
    if (!snakeCase(snake)) return try std.fmt.allocPrint(arena, "rename it with a name of lowercase letters, digits and `_` that starts with a letter, as `word_count{s}.kova`", .{parts});
    return try std.fmt.allocPrint(arena, "rename it `{s}{s}.kova`", .{ snake, parts });
}

/// Whether `name`, a file's, is a test file's: one of its dotted parts after the first is
/// `test`, as in `parser.test.kova`. A name with `test` before another part, as
/// `x.test.linux.kova`, has the `file-name` error, and is read as the test file it is told to
/// become.
pub fn isTest(name: []const u8) bool {
    const file = name[if (std.mem.lastIndexOfScalar(u8, name, '/')) |k| k + 1 else 0..];
    return std.mem.indexOf(u8, file, ".test.") != null;
}

/// Why `name`, a module directory's, can't have its dotted part, or null when it has none:
/// a directory takes none, a target word included, which only a file's name gives.
pub fn directoryName(arena: Allocator, name: []const u8) !?[]const u8 {
    const dot = std.mem.indexOfScalar(u8, name, '.') orelse return null;
    var parts = std.mem.splitScalar(u8, name[dot + 1 ..], '.');
    while (parts.next()) |part| if (try word(arena, part) != null) {
        return try std.fmt.allocPrint(arena, "its name takes no dotted part: `.{s}` names a target, which only a file's name can, and files for one target aren't built yet", .{part});
    };
    return try std.fmt.allocPrint(arena, "its name takes no dotted part, and `{s}` is one", .{name[dot..]});
}

/// The fix of a name declared in the files `a` and `b` (paths), when each name ends in `_`
/// and a target word, as `backend_linux.kova` and `backend_macos.kova`, for targets that
/// don't overlap: the word is part of the name, so each file is for every target.
pub fn duplicateFix(arena: Allocator, a: []const u8, b: []const u8) !?[]const u8 {
    const x = try suffixed(arena, a) orelse return null;
    const y = try suffixed(arena, b) orelse return null;
    if (x.target.overlaps(y.target)) return null;
    return try std.fmt.allocPrint(arena, "`{s}` and `{s}` are part of the files' names, so each is for every target; files for one target will be `{s}` and `{s}`, which aren't built yet: until then, keep one declaration", .{ x.written, y.written, x.dotted, y.dotted });
}

const Suffixed = struct { target: Word, written: []const u8, dotted: []const u8 };

/// Of a path whose file's name ends in `_` and a target word (before `.test.kova` or
/// `.kova`): the target, the `_word` written, and the name as a file for that target.
fn suffixed(arena: Allocator, path: []const u8) !?Suffixed {
    const file = path[if (std.mem.lastIndexOfScalar(u8, path, '/')) |k| k + 1 else 0..];
    if (!std.mem.endsWith(u8, file, ".kova")) return null;
    var stem = file[0 .. file.len - ".kova".len];
    const tested = std.mem.endsWith(u8, stem, ".test");
    if (tested) stem = stem[0 .. stem.len - ".test".len];
    if (std.mem.indexOfScalar(u8, stem, '.') != null) return null;
    // The first `_` the rest of the name after which is a word: `x86_64` holds one.
    const k, const t = for (1..stem.len) |k| {
        if (stem[k] != '_') continue;
        if (try word(arena, stem[k + 1 ..])) |t| break .{ k, t };
    } else return null;
    return .{
        .target = t,
        .written = stem[k..],
        .dotted = try std.fmt.allocPrint(arena, "{s}.{s}{s}.kova", .{ stem[0..k], t.text, if (tested) ".test" else "" }),
    };
}

test "a target's name and derived properties" {
    for (Target.all) |t| {
        try std.testing.expect(Target.parse(t.name()).?.eql(t));
        // A target's name is a target word of a file's name too.
        const w = (try word(std.testing.allocator, t.name())).?;
        defer std.testing.allocator.free(w.text);
        try std.testing.expectEqualStrings(t.name(), w.text);
    }
    try std.testing.expectEqual(null, Target.parse("x86_64-linux"));
    const host_like: Target = .x86_64_linux;
    try std.testing.expectEqualStrings("linux-x86_64", host_like.name());
    try std.testing.expectEqual(64, host_like.cDataModel().long_bits);
    try std.testing.expectEqual(4096, host_like.maxSegmentAlignment());
    try std.testing.expectEqual(32, Target.parse("windows-x86_64").?.cDataModel().long_bits);
    try std.testing.expect(!Target.parse("linux-arm64").?.cDataModel().char_signed);
    try std.testing.expectEqualStrings("_", Target.parse("macos-arm64").?.symbolPrefix());
}

test "a file's dotted parts" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    try std.testing.expect(try fileName(arena, "parser.kova") == null);
    try std.testing.expect(try fileName(arena, "parser.test.kova") == null);
    try std.testing.expect(try fileName(arena, "test.kova") == null);
    try std.testing.expect(isTest("src/parser.test.kova") and isTest("x.test.linux.kova"));
    try std.testing.expect(!isTest("src/test.kova") and !isTest("src/a.test/b.kova"));
    const cases = [_][3][]const u8{
        .{ "parser.gen.kova", "a dotted part of a file's name is a target or `test`, and `.gen` in `parser.gen.kova` is neither", "rename it `parser_gen.kova`" },
        .{ "HttpParser.gen.kova", "a dotted part of a file's name is a target or `test`, and `.gen` in `HttpParser.gen.kova` is neither", "rename it `http_parser_gen.kova`" },
        .{ "x.foo.test.kova", "a dotted part of a file's name is a target or `test`, and `.foo` in `x.foo.test.kova` is neither", "rename it `x_foo.test.kova`" },
        .{ "backend.linux.kova", "`backend.linux.kova` names a target, `linux`, and files for one target aren't built yet: the word is kept for them", "until they are, rename it `backend_linux.kova`, a file for every target" },
        .{ "simd.aarch64.kova", "`simd.aarch64.kova` names a target, written `simd.arm64.kova`, and files for one target aren't built yet", "until they are, rename it `simd_aarch64.kova`, a file for every target" },
        .{ "x.test.linux.kova", "`x.test.linux.kova` names a target, written `x.linux.test.kova`, and files for one target aren't built yet", "until they are, rename it `x_linux.test.kova`, a file for every target" },
        .{ "sys.arm64.linux.kova", "`sys.arm64.linux.kova` names a target, written `sys.linux-arm64.kova`, and files for one target aren't built yet", "until they are, rename it `sys_arm64_linux.kova`, a file for every target" },
        .{ "sys.linux-arm64.kova", "`sys.linux-arm64.kova` names a target, `linux-arm64`, and files for one target aren't built yet: the word is kept for them", "until they are, rename it `sys_linux_arm64.kova`, a file for every target" },
        .{ "x.Linux.kova", "`x.Linux.kova` names a target, written `x.linux.kova`, and files for one target aren't built yet", "until they are, rename it `x_linux.kova`, a file for every target" },
        .{ "x.linux.macos.kova", "`x.linux.macos.kova` names two targets, `linux` and `macos`, and a file is for at most one (an OS, an architecture, `os-arch`, or `unix`), and files for one target aren't built yet", "until they are, rename it `x_linux_macos.kova`, a file for every target" },
        .{ "a.test.test.kova", "`a.test.test.kova` has the part `.test` twice, and a test file's name has it once, last", "rename it `a_test.test.kova`" },
        .{ "2d.gen.kova", "a dotted part of a file's name is a target or `test`, and `.gen` in `2d.gen.kova` is neither", "rename it with a name of lowercase letters, digits and `_` that starts with a letter, as `word_count.kova`" },
        .{ "My-Simd.aarch64.kova", "`My-Simd.aarch64.kova` names a target, written `my_simd.arm64.kova`, and files for one target aren't built yet", "until they are, rename it `my_simd_aarch64.kova`, a file for every target" },
    };
    for (cases) |c| {
        const p = (try fileName(arena, c[0])).?;
        try std.testing.expectEqualStrings(c[1], p.message);
        try std.testing.expectEqualStrings(c[2], p.fix);
    }
}

test "two files whose names end in a target word" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    try std.testing.expectEqualStrings(
        "`_linux` and `_darwin` are part of the files' names, so each is for every target; files for one target will be `backend.linux.kova` and `backend.macos.kova`, which aren't built yet: until then, keep one declaration",
        (try duplicateFix(arena, "src/backend_linux.kova", "backend_darwin.kova")).?,
    );
    try std.testing.expect(try duplicateFix(arena, "src/backend_linux.kova", "src/backend_unix.kova") == null);
    try std.testing.expect(try duplicateFix(arena, "src/backend_linux.kova", "src/backend_arm64.kova") == null);
    try std.testing.expect(try duplicateFix(arena, "src/backend_linux.kova", "src/backend.kova") == null);
    try std.testing.expect(try duplicateFix(arena, "src/backend_linux.kova", "src/backend_x86_64.test.kova") == null);
    try std.testing.expectEqualStrings(
        "`_x86_64` and `_arm64` are part of the files' names, so each is for every target; files for one target will be `simd.x86_64.kova` and `simd.arm64.test.kova`, which aren't built yet: until then, keep one declaration",
        (try duplicateFix(arena, "simd_x86_64.kova", "simd_arm64.test.kova")).?,
    );
}

/// The lowercase `snake_case` form of a name: `fooBar` and `FooBar` are `foo_bar`. A run of
/// capitals is one word, its last capital starting the next word when lowercase follows
/// (`HTTPServer` is `http_server`), except a plural's lone `s` (`parseURLs` is `parse_urls`);
/// an `As` before a word is the word (`IPAsText` is `ip_as_text`), plurals in `A` being rare.
pub fn toSnakeCase(arena: std.mem.Allocator, name: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (name, 0..) |c, i| {
        if (std.ascii.isUpper(c)) {
            const prev: u8 = if (i > 0) name[i - 1] else '_';
            const next: u8 = if (i + 1 < name.len) name[i + 1] else '_';
            const after: u8 = if (i + 2 < name.len) name[i + 2] else '_';
            const plural = next == 's' and !std.ascii.isLower(after) and !(c == 'A' and std.ascii.isUpper(after));
            const word_start = std.ascii.isLower(prev) or std.ascii.isDigit(prev) or
                (std.ascii.isUpper(prev) and std.ascii.isLower(next) and !plural);
            if (word_start) try out.append(arena, '_');
            try out.append(arena, std.ascii.toLower(c));
        } else {
            try out.append(arena, c);
        }
    }
    return out.items;
}
