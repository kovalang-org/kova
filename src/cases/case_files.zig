//! Read case metadata, parse fixture words and prepare local dependencies.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const temp = @import("../host/temp.zig");
const host = @import("../host/target.zig");
const c_tools = @import("../c_tools.zig");
const Target = @import("../target.zig").Target;
const GateClass = @import("report.zig").GateClass;

/// How many times each of `cases` builds a program: once, and once for each line of its
/// `tests.txt` and `runs.txt`, which takes most of a case's time.
pub fn buildCounts(arena: Allocator, io: Io, dir: Io.Dir, cases: []const []const u8) ![]const usize {
    const counts = try arena.alloc(usize, cases.len);
    for (cases, counts) |name, *n| {
        n.* = 1;
        var case_dir = try dir.openDir(io, name, .{});
        defer case_dir.close(io);
        for ([_][]const u8{ "tests.txt", "runs.txt" }) |file| {
            if (!try caseFile(io, case_dir, file)) continue;
            const text = case_dir.readFileAlloc(io, file, arena, .unlimited) catch continue;
            var lines = std.mem.splitScalar(u8, text, '\n');
            while (lines.next()) |line| n.* += @intFromBool(line.len > 0 and line[0] != '#');
        }
    }
    return counts;
}

/// `$CC`, which may hold arguments, which `kova` passes on; `cc` when it is unset or blank,
/// as for `kova`.
fn cCompiler(environ_map: *const std.process.Environ.Map) []const u8 {
    const user_cc = environ_map.get("CC") orelse "";
    return if (std.mem.trim(u8, user_cc, " ").len > 0) user_cc else "cc";
}

pub fn caseFile(io: Io, dir: Io.Dir, path: []const u8) !bool {
    const stat = dir.statFile(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => |e| return e,
    };
    return stat.kind == .file;
}

/// A case targets its package or exactly one standalone pair. Prefer the source
/// when both files exist; the test file alone also names a valid target.
pub fn caseTarget(arena: Allocator, io: Io, dir: Io.Dir) ![]const u8 {
    if (try caseFile(io, dir, "kova.toml")) return ".";
    var source: ?[]const u8 = null;
    var test_file: ?[]const u8 = null;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".kova")) continue;
        const slot = if (std.mem.endsWith(u8, entry.name, ".test.kova")) &test_file else &source;
        if (slot.* != null) return error.MultipleCaseTargets;
        slot.* = try arena.dupe(u8, entry.name);
    }
    if (source) |s| {
        if (test_file) |t| if (!std.mem.eql(u8, s[0 .. s.len - ".kova".len], t[0 .. t.len - ".test.kova".len]))
            return error.MultipleCaseTargets;
        return s;
    }
    return test_file orelse error.MissingCaseTarget;
}

pub fn gateClasses(arena: Allocator, io: Io, dir: Io.Dir, cases: []const []const u8) ![]const GateClass {
    const classes = try arena.alloc(GateClass, cases.len);
    for (cases, classes) |name, *class| {
        const case_dir = try dir.openDir(io, name, .{});
        defer case_dir.close(io);
        class.* = try gateClass(arena, io, case_dir);
    }
    return classes;
}

fn gateClass(arena: Allocator, io: Io, dir: Io.Dir) !GateClass {
    if (try caseFile(io, dir, "host.c")) return .@"host-only";
    for ([_][]const u8{ "tests.txt", "runs.txt" }) |file| {
        if (!try caseFile(io, dir, file)) continue;
        const is_run = std.mem.eql(u8, file, "runs.txt");
        const text = dir.readFileAlloc(io, file, arena, .unlimited) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => |e| return e,
        };
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            if (line.len == 0 or line[0] == '#') continue;
            const words = runWords(arena, line) catch |err| switch (err) {
                error.UnclosedQuote => continue, // Reported when executing the fixture.
                else => |e| return e,
            };
            const flags = if (!is_run) words.len else runFlags(words) catch continue; // Reported when executing the fixture.
            for (words[0..flags]) |word| {
                if (std.mem.eql(u8, word.text, "--sanitize") or std.mem.eql(u8, word.text, "--sanitize=thread"))
                    return .@"sanitizer-only";
            }
        }
    }
    return .eligible;
}

/// Whether a line of the case's `tests.txt` or `runs.txt` names kova's cache, `HOME` or
/// `XDG_CACHE_HOME` set to a path, or sizes it, `KOVA_CACHE_MIB`: such a case tests the
/// cache, so it starts from an empty one of its own, not from the C objects the other cases
/// share (`pool.zig`, `sharedCCache`). A line that only empties `HOME` or `XDG_CACHE_HOME`
/// names no cache, so its case shares theirs: else the sanitized test of `crypto_no_cache`
/// compiles all of `std::crypto`'s C alone.
pub fn testsCache(arena: Allocator, io: Io, case_dir: Io.Dir) !bool {
    for ([_][]const u8{ "tests.txt", "runs.txt" }) |file| {
        const text = case_dir.readFileAlloc(io, file, arena, .unlimited) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => |e| return e,
        };
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            if (line.len == 0 or line[0] == '#') continue;
            const words = runWords(arena, line) catch continue; // Reported when executing the fixture.
            for (words) |w| {
                const eq = w.eq orelse continue;
                const name = w.text[0..eq];
                if (std.mem.eql(u8, name, "KOVA_CACHE_MIB")) return true;
                if ((std.mem.eql(u8, name, "HOME") or std.mem.eql(u8, name, "XDG_CACHE_HOME")) and w.text.len > eq + 1) return true;
            }
        }
    }
    return false;
}

/// `--internals=` and the module of `std` the case's `internals.txt` names, its one line,
/// as `std::tls`; empty where it has none.
pub fn internalsFlag(arena: Allocator, io: Io, case_dir: Io.Dir) ![]const []const u8 {
    const text = case_dir.readFileAlloc(io, "internals.txt", arena, .unlimited) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => |e| return e,
    };
    const flag = try std.mem.concat(arena, u8, &.{ "--internals=", std.mem.trim(u8, text, " \n") });
    return try arena.dupe([]const u8, &.{flag});
}

/// What the machine lacks of what the case `name`'s `needs.txt` names, said as the skip's
/// line says it: the first system header, one a line, as `zlib.h`, that the C compiler
/// (`$CC`, as `cCompiler`) doesn't find, a probe including it preprocessed in `tmp`; or the
/// first feature of a line `cpu: …` that the flags of `/proc/cpuinfo` don't list, which
/// none do off Linux, and which a build for another target than the host's can't ask of
/// this machine; or the first program of a line `tools: …` that isn't on the `PATH`; or
/// `target`, where a line `targets: …` names the targets the case runs on and not it;
/// null when it has each, or there is no such file.
pub fn absentNeed(arena: Allocator, io: Io, dir: Io.Dir, name: []const u8, tmp: []const u8, env: *const std.process.Environ.Map, skip_cc: bool, target: Target) !?[]const u8 {
    var case_dir = try dir.openDir(io, name, .{});
    defer case_dir.close(io);
    const text = case_dir.readFileAlloc(io, "needs.txt", arena, .unlimited) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => |e| return e,
    };
    var lines = std.mem.tokenizeAny(u8, text, "\r\n");
    while (lines.next()) |raw| {
        const header = std.mem.trim(u8, raw, " \t");
        if (header.len == 0 or header[0] == '#') continue;
        if (std.mem.cutPrefix(u8, header, "targets:")) |names| {
            if (try absentTarget(names, target)) return try std.fmt.allocPrint(arena, "the build is for `{s}`, not `{s}`", .{ target.name(), std.mem.trim(u8, names, " \t") });
            continue;
        }
        if (std.mem.startsWith(u8, header, "cpu:")) {
            if (!target.eql(host.target)) return try std.fmt.allocPrint(arena, "a build for `{s}` runs on another processor than this machine's, whose features `cpu:` names", .{target.name()});
            if (absentCpu(arena, io, header["cpu:".len..])) |feature| return try std.fmt.allocPrint(arena, "the CPU lacks `{s}`", .{feature});
            continue;
        }
        if (skip_cc) continue; // Written builds do not check system header prerequisites.
        if (std.mem.cutPrefix(u8, header, "tools:")) |names| {
            var tools = std.mem.tokenizeAny(u8, names, " \t");
            while (tools.next()) |tool| {
                _ = temp.run(arena, io, .{ .argv = &.{ tool, "--version" } }) catch |err| switch (err) {
                    else => return try std.fmt.allocPrint(arena, "there is no `{s}` on the PATH", .{tool}),
                };
            }
            continue;
        }
        const probe = try std.fmt.allocPrint(arena, "{s}/needs.c", .{tmp});
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = probe, .data = try std.fmt.allocPrint(arena, "#include <{s}>\n", .{header}) });
        var argv: std.ArrayList([]const u8) = .empty;
        var words = std.mem.tokenizeScalar(u8, cCompiler(env), ' ');
        while (words.next()) |w| try argv.append(arena, w);
        try argv.appendSlice(arena, &.{ "-E", "-o", "/dev/null", probe });
        const why = try std.fmt.allocPrint(arena, "the C compiler finds no `{s}`", .{header});
        const r = temp.run(arena, io, .{ .argv = argv.items }) catch |err| switch (err) {
            else => return why,
        };
        if (!r.term.success()) return why;
    }
    return null;
}

/// Whether `names`, target names as `--target` takes them, leaves out `target`;
/// an error where one names no target, so a misspelt line fails its case, not skips it.
fn absentTarget(names: []const u8, target: Target) !bool {
    var words = std.mem.tokenizeAny(u8, names, " \t");
    var absent = true;
    while (words.next()) |word| {
        const named = Target.parse(word) orelse return error.UnknownTargetInNeeds;
        if (named.eql(target)) absent = false;
    }
    return absent;
}

test absentTarget {
    try std.testing.expect(!try absentTarget(" linux-x86_64 linux-arm64", .arm64_linux));
    try std.testing.expect(try absentTarget("linux-x86_64", .arm64_linux));
    try std.testing.expectError(error.UnknownTargetInNeeds, absentTarget("linux-x86_64 linux-aarch64", .x86_64_linux));
}

/// The first of `features`, words as the flags of `/proc/cpuinfo` name them, that its first
/// `flags` line doesn't list; the first of them where there is no such file or line.
fn absentCpu(arena: Allocator, io: Io, features: []const u8) ?[]const u8 {
    return absentFlag(cpuinfo(arena, io) catch "", features);
}

/// `/proc/cpuinfo`'s text, read as a stream: its size is 0 to `stat`, which a positional
/// read, as `readFileAlloc`'s, takes for its end.
fn cpuinfo(arena: Allocator, io: Io) ![]const u8 {
    var f = try Io.Dir.cwd().openFile(io, "/proc/cpuinfo", .{});
    defer f.close(io);
    var r = f.readerStreaming(io, &.{});
    return r.interface.allocRemaining(arena, .limited(1 << 24));
}

fn absentFlag(info: []const u8, features: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, info, '\n');
    const flags = while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "flags")) break line[(std.mem.indexOfScalar(u8, line, ':') orelse line.len - 1) + 1 ..];
    } else "";
    var wanted = std.mem.tokenizeAny(u8, features, " \t");
    while (wanted.next()) |w| {
        var have = std.mem.tokenizeAny(u8, flags, " \t");
        const found = while (have.next()) |h| {
            if (std.mem.eql(u8, h, w)) break true;
        } else false;
        if (!found) return w;
    }
    return null;
}

test absentFlag {
    const info = "processor\t: 0\nflags\t\t: fpu sse sse2 pclmulqdq movbe aes avx\nbugs\t\t: spectre_v1\n";
    try std.testing.expectEqual(null, absentFlag(info, " aes pclmulqdq avx sse movbe"));
    try std.testing.expectEqualStrings("avx2", absentFlag(info, "aes avx2").?);
    try std.testing.expectEqualStrings("aes", absentFlag("processor\t: 0\n", "aes").?);
}

/// The mode a run's terminal is in, as a step of its keys waits for (`ttySteps`).
pub const TtyMode = enum { line, secret, raw };

/// A step of what a person types at a run's terminal, a line of its keys file: once the
/// terminal shows `text` and is in `mode`, `keys` are typed.
pub const TtyStep = struct { line: []const u8, mode: TtyMode, text: []const u8, keys: []const u8 };

/// The steps of a keys file, one a line, `MODE TEXT KEYS` split as a line of `runs.txt`
/// (`runWords`); an empty line or one starting with `#` is none. `error.BadTtyStep` for
/// another line.
pub fn ttySteps(arena: Allocator, text: []const u8) ![]const TtyStep {
    var steps: std.ArrayList(TtyStep) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len == 0 or line[0] == '#') continue;
        const words = runWords(arena, line) catch return error.BadTtyStep;
        if (words.len != 3) return error.BadTtyStep;
        const mode = std.meta.stringToEnum(TtyMode, words[0].text) orelse return error.BadTtyStep;
        try steps.append(arena, .{ .line = line, .mode = mode, .text = words[1].text, .keys = try unescape(arena, words[2].text) });
    }
    return steps.items;
}

/// The bytes `keys` writes with `\r`, `\n`, `\t`, `\\` and `\xHH`, as Ctrl-C's `\x03`.
fn unescape(arena: Allocator, keys: []const u8) ![]const u8 {
    var bytes: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < keys.len) : (i += 1) {
        if (keys[i] != '\\') {
            try bytes.append(arena, keys[i]);
            continue;
        }
        i += 1;
        if (i == keys.len) return error.BadTtyStep;
        switch (keys[i]) {
            'r' => try bytes.append(arena, '\r'),
            'n' => try bytes.append(arena, '\n'),
            't' => try bytes.append(arena, '\t'),
            '\\' => try bytes.append(arena, '\\'),
            'x' => {
                if (i + 2 >= keys.len) return error.BadTtyStep;
                try bytes.append(arena, std.fmt.parseInt(u8, keys[i + 1 .. i + 3], 16) catch return error.BadTtyStep);
                i += 2;
            },
            else => return error.BadTtyStep,
        }
    }
    return bytes.items;
}

test unescape {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings("a\r\x03\\", try unescape(arena, "a\\r\\x03\\\\"));
    try std.testing.expectError(error.BadTtyStep, unescape(arena, "a\\x0"));
    try std.testing.expectError(error.BadTtyStep, unescape(arena, "a\\q"));
}

const RunWord = struct {
    text: []const u8,
    /// Where the word's `=` is when it starts with a name and `=` outside quotes, as
    /// `NAME=value` and `NAME='a b'`: a variable for the environment.
    eq: ?usize,

    /// Whether a word of a `tests.txt` line is a variable for its run's environment, not a
    /// flag (`--name=value` is a flag).
    pub fn variable(w: RunWord) bool {
        return w.eq != null and !std.mem.startsWith(u8, w.text, "--");
    }
};

/// The words of a line of `runs.txt`, as sh splits them with only `'…'` for quotes: a
/// space outside quotes ends a word, and between two `'` every character is the word's.
/// `error.UnclosedQuote` when a `'` isn't closed.
pub fn runWords(arena: Allocator, line: []const u8) ![]RunWord {
    var words: std.ArrayList(RunWord) = .empty;
    var i: usize = 0;
    while (true) {
        while (i < line.len and line[i] == ' ') i += 1;
        if (i == line.len) return words.items;
        var text: std.ArrayList(u8) = .empty;
        var eq: ?usize = null;
        var quoted = false;
        while (i < line.len and line[i] != ' ') : (i += 1) {
            if (line[i] == '\'') {
                const end = std.mem.indexOfScalarPos(u8, line, i + 1, '\'') orelse return error.UnclosedQuote;
                try text.appendSlice(arena, line[i + 1 .. end]);
                quoted = true;
                i = end;
            } else {
                if (line[i] == '=' and eq == null and !quoted and text.items.len > 0) eq = text.items.len;
                try text.append(arena, line[i]);
            }
        }
        try words.append(arena, .{ .text = text.items, .eq = eq });
    }
}

test runWords {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const words = try runWords(arena, "  A=x B='1 2' 'C=y' main '' 'a b'c  d=e ");
    const texts = [_][]const u8{ "A=x", "B=1 2", "C=y", "main", "", "a bc", "d=e" };
    const eqs = [_]?usize{ 1, 1, null, null, null, null, 1 };
    try std.testing.expectEqual(texts.len, words.len);
    for (words, texts, eqs) |w, t, e| {
        try std.testing.expectEqualStrings(t, w.text);
        try std.testing.expectEqual(e, w.eq);
    }
    try std.testing.expectError(error.UnclosedQuote, runWords(arena, "main 'a"));
}

/// How many of a `runs.txt` line's `words` are flags of `kova run`: the words before the
/// first that doesn't start with `--`. `error.FlagAfterVariable` when a flag follows the
/// variables after them, where it would be taken for the program's name.
pub fn runFlags(words: []const RunWord) error{FlagAfterVariable}!usize {
    var n: usize = 0;
    while (n < words.len and std.mem.startsWith(u8, words[n].text, "--")) n += 1;
    for (words[n..]) |w| {
        if (std.mem.startsWith(u8, w.text, "--")) return error.FlagAfterVariable;
        if (w.eq == null) break;
    }
    return n;
}

test runFlags {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqual(2, try runFlags(try runWords(arena, "--sanitize --seed=7 A=x main --b")));
    try std.testing.expectEqual(0, try runFlags(try runWords(arena, "A=x B=y main --b")));
    try std.testing.expectError(error.FlagAfterVariable, runFlags(try runWords(arena, "A=x --internal-checked-heap main")));
    try std.testing.expectError(error.FlagAfterVariable, runFlags(try runWords(arena, "--release A=x --sanitize=thread main")));
}

/// A case's environment, or why the runner couldn't make it.
pub const CaseEnv = union(enum) { env: std.process.Environ.Map, failed: []const u8 };

/// The environment of case `name`'s runs: `env`, with `LIBRARY_PATH` first naming the
/// directory of the static libraries it builds under `tmp` from its `libs/`, and git told to
/// read `https://git.example/<package>` as the case's repository of that package, which it
/// builds under `tmp` from its `repos/` (see `tests/cases/README.md`).
pub fn caseEnv(arena: Allocator, io: Io, env: *const std.process.Environ.Map, case_dir: Io.Dir, tmp: []const u8, name: []const u8) !CaseEnv {
    const git_failed: CaseEnv = .{ .failed = "git couldn't build its repositories from `repos/`; is `git` installed?" };
    const into = try std.fmt.allocPrint(arena, "{s}/repos/{s}", .{ tmp, name });
    var case_env = try env.clone(arena);
    if (try caseLibs(arena, io, env, case_dir, tmp, name)) |built| switch (built) {
        .dir => |dir| try case_env.put("LIBRARY_PATH", if (env.get("LIBRARY_PATH")) |p| try std.fmt.allocPrint(arena, "{s}:{s}", .{ dir, p }) else dir),
        .failed => |why| return .{ .failed = why },
    };
    // Run every test, but keep the compiler's body cache policy.
    try case_env.put("KOVA_TEST_FRESH", "1");
    // Wall-time progress notices would make stderr depend on machine load. A case
    // testing the notices sets its own interval in tests.txt.
    try case_env.put("KOVA_INTERNAL_TEST_NOTICE_SECONDS", "0");
    const rewrite = try std.fmt.allocPrint(arena, "url.file://{s}/.insteadOf", .{into});
    try case_env.put("GIT_CONFIG_COUNT", "2");
    try case_env.put("GIT_CONFIG_KEY_0", rewrite);
    try case_env.put("GIT_CONFIG_VALUE_0", "https://git.example/");
    try case_env.put("GIT_CONFIG_KEY_1", rewrite);
    try case_env.put("GIT_CONFIG_VALUE_1", "file://git.example/");
    const protocols = case_dir.readFileAlloc(io, "git-protocols.txt", arena, .unlimited) catch |err| switch (err) {
        error.FileNotFound => null,
        else => |e| return e,
    };
    if (protocols) |text| try case_env.put("GIT_ALLOW_PROTOCOL", std.mem.trim(u8, text, " \t\r\n"));
    var repos = case_dir.openDir(io, "repos", .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return .{ .env = case_env },
        else => |e| return e,
    };
    defer repos.close(io);
    const from = try repos.realPathFileAlloc(io, ".", arena);
    var packages: std.ArrayList([]const u8) = .empty;
    var it = repos.iterate();
    while (try it.next(io)) |entry| if (entry.kind == .directory) try packages.append(arena, try arena.dupe(u8, entry.name));
    for (packages.items) |p| {
        var versions: std.ArrayList([]const u8) = .empty;
        var package_dir = try repos.openDir(io, p, .{ .iterate = true });
        defer package_dir.close(io);
        var vs = package_dir.iterate();
        while (try vs.next(io)) |entry| if (entry.kind == .directory) try versions.append(arena, try arena.dupe(u8, entry.name));
        std.mem.sort([]const u8, versions.items, {}, olderVersion);
        const repo = try std.fmt.allocPrint(arena, "{s}/{s}", .{ into, p });
        const git_dir = try std.fmt.allocPrint(arena, "--git-dir={s}/.git", .{repo});
        if (!try git(arena, io, env, &.{ "init", "--quiet", repo })) return git_failed;
        for (versions.items) |v| {
            const tag = try std.fmt.allocPrint(arena, "v{s}", .{v});
            const work = try std.fmt.allocPrint(arena, "--work-tree={s}/{s}/{s}", .{ from, p, v });
            if (!try git(arena, io, env, &.{ git_dir, work, "add", "--all" })) return git_failed;
            if (!try git(arena, io, env, &.{ git_dir, "-c", "user.name=case-runner", "-c", "user.email=case-runner@git.example", "commit", "--quiet", "--allow-empty", "-m", tag })) return git_failed;
            if (!try git(arena, io, env, &.{ git_dir, "tag", tag })) return git_failed;
        }
    }
    return .{ .env = case_env };
}

/// The directory where the runner builds case `name`'s static libraries from its `libs/`:
/// each directory `libs/<lib>/` becomes `lib<lib>.a`, its C files compiled by `$CC`. Null for a
/// case without `libs/`.
fn caseLibs(arena: Allocator, io: Io, env: *const std.process.Environ.Map, case_dir: Io.Dir, tmp: []const u8, name: []const u8) !?union(enum) { dir: []const u8, failed: []const u8 } {
    var libs = case_dir.openDir(io, "libs", .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => |e| return e,
    };
    defer libs.close(io);
    const into = try std.fmt.allocPrint(arena, "{s}/libs/{s}", .{ tmp, name });
    try Io.Dir.cwd().createDirPath(io, into);
    const from = try libs.realPathFileAlloc(io, ".", arena);
    const archiver = c_tools.archiveCommand(io, env) orelse return .{ .failed = "GNU `ar` or LLVM `llvm-ar` is needed to archive `libs/`" };
    var cc: std.ArrayList([]const u8) = .empty;
    var words = std.mem.tokenizeScalar(u8, cCompiler(env), ' ');
    while (words.next()) |w| try cc.append(arena, w);
    var it = libs.iterate();
    while (try it.next(io)) |lib| {
        if (lib.kind != .directory) continue;
        var dir = try libs.openDir(io, lib.name, .{ .iterate = true });
        defer dir.close(io);
        const objects = try std.fmt.allocPrint(arena, "{s}/{s}", .{ into, lib.name });
        try Io.Dir.cwd().createDirPath(io, objects);
        var ar: std.ArrayList([]const u8) = .empty;
        try ar.appendSlice(arena, archiver);
        try ar.append(arena, try std.fmt.allocPrint(arena, "{s}/lib{s}.a", .{ into, lib.name }));
        const first_object = ar.items.len;
        var files = dir.iterate();
        while (try files.next(io)) |file| {
            if (file.kind != .file or !std.mem.endsWith(u8, file.name, ".c")) continue;
            const object = try std.fmt.allocPrint(arena, "{s}/{s}.o", .{ objects, file.name[0 .. file.name.len - 2] });
            const source = try std.fmt.allocPrint(arena, "{s}/{s}/{s}", .{ from, lib.name, file.name });
            const argv = try std.mem.concat(arena, []const u8, &.{ cc.items, &.{ "-c", "-o", object, source } });
            if (!try succeeds(arena, io, env, argv)) return .{ .failed = try std.fmt.allocPrint(arena, "`{s}` couldn't compile `libs/{s}/{s}`", .{ cCompiler(env), lib.name, file.name }) };
            try c_tools.prepareArchiveMember(io, object);
            try ar.append(arena, object);
        }
        std.mem.sort([]const u8, ar.items[first_object..], {}, pathLessThan);
        if (!try succeeds(arena, io, env, ar.items)) return .{ .failed = try std.fmt.allocPrint(arena, "`{s}` couldn't archive `libs/{s}/`; check the archiver installation", .{ archiver[0], lib.name }) };
    }
    return .{ .dir = into };
}

fn pathLessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

fn succeeds(arena: Allocator, io: Io, env: *const std.process.Environ.Map, argv: []const []const u8) !bool {
    const result = temp.run(arena, io, .{ .argv = argv, .environ_map = env }) catch |err| switch (err) {
        error.OutOfMemory, error.Interrupted => |e| return e,
        else => return false,
    };
    return result.term.success();
}

/// Runs git with `args`, and returns whether it succeeded.
fn git(arena: Allocator, io: Io, env: *const std.process.Environ.Map, args: []const []const u8) !bool {
    const argv = try std.mem.concat(arena, []const u8, &.{ &.{"git"}, args });
    const result = temp.run(arena, io, .{ .argv = argv, .environ_map = env }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => |e| return e,
    };
    return result.term.success();
}

/// Whether version `a`, three numbers joined by dots, is lower than `b`.
fn olderVersion(_: void, a: []const u8, b: []const u8) bool {
    var xs = std.mem.splitScalar(u8, a, '.');
    var ys = std.mem.splitScalar(u8, b, '.');
    while (xs.next()) |x| {
        const y = ys.next() orelse return false;
        const nx = std.fmt.parseInt(u64, x, 10) catch 0;
        const ny = std.fmt.parseInt(u64, y, 10) catch 0;
        if (nx != ny) return nx < ny;
    }
    return ys.next() != null;
}
