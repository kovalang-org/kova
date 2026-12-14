//! The public command-line grammar. The driver receives a target and options, never raw words.

const std = @import("std");
const Writer = std.Io.Writer;
const Allocator = std.mem.Allocator;
const Sanitizer = @import("c_build.zig").Sanitizer;
const StdUnits = @import("std_units.zig").StdUnits;
const eq = std.mem.eql;
const ShellArg = @import("test_replay.zig").Arg;
const Target = @import("../target.zig").Target;
const host = @import("../host/target.zig");
const body_cache = @import("cache_options").body_store;

/// The targets `--target` takes, as a fix lists them: every one for `check`, those `kova`
/// here makes code for for `build`, and this machine's own for `run` and `test`, which run
/// what they build here.
const target_names = struct {
    const every = names(false);
    const built = names(true);
    const own = "`" ++ host.target.name() ++ "`, this machine's own";

    fn names(comptime only_built: bool) []const u8 {
        var text: []const u8 = "one of ";
        for (Target.all) |t| if (!only_built or host.builds(t)) {
            text = text ++ (if (text.len == "one of ".len) "" else ", ") ++ "`" ++ t.name() ++ "`";
        };
        return text;
    }

    fn of(cmd: Command) []const u8 {
        return switch (cmd) {
            .check => every,
            .build => built,
            else => own,
        };
    }
};

/// What `kova build` here can build for `t`, one of those it makes code for.
fn targetNeeds(comptime t: Target) []const u8 {
    if (t.eql(host.target)) return "this machine's own: everything";
    return switch (t.os) {
        .linux => "programs; with C, needs `clang` and `ld.lld` on the PATH",
        else => "programs of pure Kova; with C, build on a Mac",
    };
}

/// `kova build --help`, and `kova help build`: its flags, and what each target it builds
/// for needs from this machine.
pub const build_usage = usage: {
    var rows: []const u8 = "";
    for (Target.all) |t| if (host.builds(t)) {
        rows = rows ++ std.fmt.comptimePrint("    {s: <21}{s}\n", .{ t.name(), targetNeeds(t) });
    };
    break :usage
    \\usage: kova build [flags] [path]
    \\
    \\Check, then write what the package, one of its `cmd/` programs, or a standalone
    \\file produces: programs, and a C library (`lib<name>.a`, `lib<name>.
    ++ @import("../precompiled.zig").sharedSuffix(host.target.os) ++
        \\`,
        \\`<name>.h`) for a package whose root module exports C functions. Outputs go
        \\into kova-out/<mode>/ beside `kova.toml` or the file; stdout lists their paths.
        \\
        \\  --release              optimize, reject warnings and skip automatic edits
        \\
    ++ (if (body_cache) "  --no-cache             bypass the development body cache\n" else "") ++
        \\  --sanitize[=thread]    use Clang sanitizers
        \\  --out-dir=DIR          write outputs directly into DIR, with no mode folder
        \\  --target=OS-ARCH       build for another platform, into kova-out/OS-ARCH/<mode>/.
        \\                         What each needs on this machine:
        \\
    ++ rows ++
        \\                         A C library or `--sanitize` builds on a machine of its
        \\                         target; `kova check --target=OS-ARCH` checks for any.
        \\  --help, -h             show this usage
        \\
        \\See `kova doc platforms` for building for another platform.
        \\
    ;
};

pub const usage =
    \\usage: kova <command> [flags]
    \\
    \\  init  [--name=NAME] [dir]       make a package in place
    \\  add   <git-url|dep>[@version] | <path>  add or inspect a dependency
    \\  check [flags] [path]            check without generating code
    \\  test  [flags] [path]            compile and run tests
    \\  run   [flags] [path] [-- args…] build and run a program
    \\  build [flags] [path]            write build outputs under kova-out/
    \\  doc   [flags] [name]            read guides and API docs (see `kova doc --help`)
    \\  version                        print the version and commit of the compiler (also `--version`)
    \\
    \\A path defaults to the working directory. For check, test, run and build, Kova
    \\finds the nearest `kova.toml` from that path up. A `.kova` file outside `src/`
    \\and `cmd/` is standalone. Select one extra program with `cmd/<name>/`.
    \\
    \\Start with `kova doc`. To find an API by name, use `kova doc --list | grep NAME`.
    \\
    \\  --release                      optimize, reject warnings and skip automatic edits
    \\  --apply=code,...               apply edits for named diagnostics; exit 1 if any error is left (`check`)
    \\  --name=NAME                    select tests with this exact name (`test`)
    \\  --list                         list selected tests without building (`test`)
    \\
++ (if (body_cache) "  --no-cache                     bypass the body cache and, for `test`, the pass cache\n" else "  --no-cache                     run selected tests without the pass cache (`test`)\n") ++
    \\  --seed=N                       set the seed for simulated tests (`test`)
    \\  --sanitize[=thread]            use Clang sanitizers (`test`, `run`, `build`)
    \\  --out-dir=DIR                  write outputs directly into DIR (`build`)
    \\  --target=OS-ARCH               check or build for another platform; `kova help build`
    \\  --help, -h, help               show usage
    \\
    \\Report a bug in kova at
++ " " ++ @import("../bug_report.zig").url ++ "\n";

pub const Command = enum { check, @"test", run, build, doc, version, init, add };
pub const DocMode = enum { overview, lookup, src, list, json, search, lint };
pub const Options = struct {
    path: ?[:0]const u8 = null,
    dependency: ?[]const u8 = null,
    out_dir: ?[]const u8 = null,
    package_name: ?[]const u8 = null,
    program_args: []const [:0]const u8 = &.{},
    release: bool = false,
    sanitize: Sanitizer = .none,
    checked_heap: bool = false,
    seed: ?u64 = null,
    fresh: bool = false,
    fragments: bool = false,
    report_run_fault: bool = false,
    test_name: ?[]const u8 = null,
    list_tests: bool = false,
    test_timeout: ?u32 = null,
    fixes: bool = false,
    fix_times: ?[]const u8 = null,
    codes: ?[]const []const u8 = null,
    std_dir: ?[]const u8 = null,
    spill_path: ?[]const u8 = null,
    internal_symbols: bool = false,
    internals: std.ArrayList([]const u8) = .empty,
    doc_mode: DocMode = .overview,
    doc_target: ?[]const u8 = null,
    /// What `--target` names; the host when null.
    target: ?Target = null,

    /// What the command checks or builds for.
    pub fn buildTarget(o: Options) Target {
        return o.target orelse @import("../host/target.zig").target;
    }
};

const Flag = enum {
    release,
    sanitize,
    apply,
    seed,
    fresh,
    name,
    out_dir,
    list,
    json,
    src,
    search,
    lint,
    fixes,
    std_dir,
    internals,
    checked_heap,
    fragments,
    report_run_fault,
    symbols,
    spills,
    timeout,
    fix_times,
    target,
};

const build_commands: []const Command = &.{ .check, .@"test", .run, .build };
const codegen_commands: []const Command = &.{ .@"test", .run, .build };
const FlagSpec = struct { name: []const u8, flag: Flag, on: []const Command, value: enum { no, yes, optional } = .no };
const flags = [_]FlagSpec{
    .{ .name = "--release", .flag = .release, .on = build_commands },
    .{ .name = "--sanitize", .flag = .sanitize, .on = codegen_commands, .value = .optional },
    .{ .name = "--apply", .flag = .apply, .on = &.{.check}, .value = .yes },
    .{ .name = "--no-cache", .flag = .fresh, .on = if (body_cache) build_commands else &.{.@"test"} },
    .{ .name = "--seed", .flag = .seed, .on = &.{.@"test"}, .value = .yes },
    .{ .name = "--name", .flag = .name, .on = &.{ .@"test", .init }, .value = .yes },
    .{ .name = "--out-dir", .flag = .out_dir, .on = &.{.build}, .value = .yes },
    .{ .name = "--target", .flag = .target, .on = build_commands, .value = .yes },
    .{ .name = "--list", .flag = .list, .on = &.{ .doc, .@"test" } },
    .{ .name = "--json", .flag = .json, .on = &.{.doc} },
    .{ .name = "--src", .flag = .src, .on = &.{.doc} },
    .{ .name = "--search", .flag = .search, .on = &.{.doc} },
    .{ .name = "--lint", .flag = .lint, .on = &.{.doc} },
    .{ .name = "--fixes", .flag = .fixes, .on = &.{ .check, .@"test" } },
    .{ .name = "--std", .flag = .std_dir, .on = &.{.check}, .value = .yes },
    .{ .name = "--internals", .flag = .internals, .on = build_commands, .value = .yes },
    .{ .name = @import("../native/report.zig").checked_heap, .flag = .checked_heap, .on = codegen_commands },
    .{ .name = "--internal-test-fragments", .flag = .fragments, .on = &.{.@"test"} },
    .{ .name = @import("../native/report.zig").report_run_fault, .flag = .report_run_fault, .on = &.{.run} },
    .{ .name = "--internal-symbols", .flag = .symbols, .on = &.{.build} },
    .{ .name = withoutEquals(@import("../native/x86_64/spill_report.zig").prefix), .flag = .spills, .on = &.{.build}, .value = .yes },
    .{ .name = "--internal-test", .flag = .name, .on = &.{.@"test"}, .value = .yes },
    .{ .name = "--internal-test-timeout", .flag = .timeout, .on = &.{.@"test"}, .value = .yes },
    .{ .name = withoutEquals(@import("../cases_time.zig").fix_flag), .flag = .fix_times, .on = &.{.@"test"}, .value = .yes },
};

fn withoutEquals(s: []const u8) []const u8 {
    std.debug.assert(s[s.len - 1] == '=');
    return s[0 .. s.len - 1];
}

fn bad(err_out: *Writer, comptime fmt: []const u8, args: anytype) (Writer.Error || error{BadUsage}) {
    err_out.print("error: " ++ fmt ++ "\n", args) catch |err| return err;
    return error.BadUsage;
}

fn missing(err_out: *Writer, comptime fmt: []const u8, args: anytype) (Writer.Error || error{MissingArgument}) {
    return switch (bad(err_out, fmt, args)) {
        error.BadUsage => error.MissingArgument,
        else => |err| err,
    };
}

pub fn isHelpFlag(arg: []const u8) bool {
    return eq(u8, arg, "--help") or eq(u8, arg, "-h");
}

pub fn command(word: []const u8, err_out: *Writer) !Command {
    if (eq(u8, word, "--version")) return .version;
    if (std.meta.stringToEnum(Command, word)) |cmd| return cmd;
    for ([_][]const u8{ "new", "fmt", "install", "get", "update", "remove" }, [_][]const u8{ "write `kova init`", "write `kova check`", "write `kova build --release --out-dir=DIR`", "write `kova add`", "write `kova add`", "delete its line in `[deps]` in `kova.toml`" }) |habit, fix| {
        if (eq(u8, word, habit)) return bad(err_out, "`kova {s}` is not a command: {s}", .{ word, fix });
    }
    if (std.mem.endsWith(u8, word, ".kova"))
        return bad(err_out, "write `kova run {s}{f}` to run a file", .{ if (word[0] == '-') "./" else "", ShellArg{ .text = word } });
    return bad(err_out, "unknown command `{s}`; see `kova --help`", .{word});
}

/// Options on either side of a positional use the same rules; only `run` may seal the
/// compiler's arguments with `--`. Test replay uses the parsed options, not argv offsets.
pub fn parse(arena: Allocator, cmd: Command, words: []const [:0]const u8, err_out: *Writer) !Options {
    var opts: Options = .{};
    var seen: std.EnumSet(Flag) = .empty;
    var doc_words: std.ArrayList([]const u8) = .empty;
    for (words, 0..) |word, i| {
        if (eq(u8, word, "--")) {
            if (cmd != .run) return bad(err_out, "`--` introduces program arguments for `kova run` only", .{});
            opts.program_args = words[i + 1 ..];
            break;
        }
        if (!std.mem.startsWith(u8, word, "-")) {
            if (cmd == .doc) {
                try doc_words.append(arena, word);
                continue;
            }
            if (cmd == .version) return bad(err_out, "`kova version` takes no arguments", .{});
            if (cmd == .add) {
                if (opts.dependency != null) return bad(err_out, "`kova add` takes one dependency; unexpected argument `{s}`", .{word});
                opts.dependency = word;
                continue;
            }
            if (opts.path != null) {
                if (cmd == .run) return bad(err_out, "unexpected argument `{s}` after the target; put program arguments after `--`", .{word});
                return bad(err_out, "unexpected argument `{s}`; `kova {t}` takes only one path", .{ word, cmd });
            }
            if (std.mem.endsWith(u8, word, "/...")) return bad(err_out, "write `{s}` without `/...`; a package includes its whole tree", .{if (word.len == 4) "/" else word[0 .. word.len - 4]});
            opts.path = word;
            continue;
        }
        const equal = std.mem.indexOfScalar(u8, word, '=');
        const name = word[0 .. equal orelse word.len];
        const val = if (equal) |at| word[at + 1 ..] else null;
        const next = if (i + 1 < words.len and !std.mem.startsWith(u8, words[i + 1], "-")) words[i + 1] else "";
        const run_after_path = cmd == .run and opts.path != null;
        const program_hint = if (run_after_path) "; put program arguments after `--`" else "";
        if (eq(u8, name, "-run") or eq(u8, name, "-k") or eq(u8, name, "--filter"))
            return bad(err_out, "`{s}` is not a flag; write `--name=NAME` to select a test{s}", .{ name, program_hint });
        if (eq(u8, name, "-o")) return bad(err_out, "`-o` is not a flag; write `--out-dir=DIR` to choose the output directory{s}", .{program_hint});
        if (cmd == .doc and eq(u8, name, "-C")) return bad(err_out, "`kova doc` has no `-C`; change directory before running `kova doc`", .{});
        const spec = for (flags) |f| {
            if (!allowed(cmd, f.on)) continue;
            if (eq(u8, name, f.name) or (f.flag == .search and eq(u8, name, "-s"))) break f;
        } else {
            const guess = nearestFlag(cmd, name);
            const fix = if (guess) |f| switch (f.value) {
                .no => ShellArg{ .text = f.name },
                .yes => try flagWithValue(arena, f.name, val orelse next),
                .optional => if (val) |v| try flagWithValue(arena, f.name, v) else ShellArg{ .text = f.name },
            } else ShellArg{ .text = "--help" };
            if (run_after_path) return bad(err_out, "unknown flag `{s}`; did you mean `{f}`? Put program arguments after `--`", .{ word, fix });
            return bad(err_out, "unknown flag `{s}` for `kova {t}`; did you mean `{f}`?", .{ word, cmd, fix });
        };
        if (spec.value == .no and val != null) return bad(err_out, "`{s}` takes no value; write `{s}`", .{ name, name });
        // The flag decides whether an empty value is meaningful (for example, an empty test label).
        if (spec.value == .yes and val == null) {
            const fix = try flagWithValue(arena, name, next);
            const message = "`{s}` needs a value after `=`; write `{f}`";
            if (next.len == 0) return missing(err_out, message, .{ name, fix });
            return bad(err_out, message, .{ name, fix });
        }
        if (spec.flag == .sanitize and val == null and eq(u8, next, "thread"))
            return bad(err_out, "write `--sanitize=thread` for ThreadSanitizer, or `--sanitize ./thread` if `thread` is a path{s}", .{program_hint});
        if (spec.flag != .internals and seen.contains(spec.flag)) {
            if (spec.flag == .sanitize and (opts.sanitize == .address) != (val == null))
                return bad(err_out, "`--sanitize` and `--sanitize=thread` don't go together: AddressSanitizer and ThreadSanitizer can't build one program; give one, then run again with the other", .{});
            return bad(err_out, "give `{s}` only once", .{name});
        }
        seen.insert(spec.flag);
        switch (spec.flag) {
            .release => opts.release = true,
            .sanitize => opts.sanitize = if (val == null) .address else if (eq(u8, val.?, "thread")) .thread else return bad(err_out, "`{s}` names no sanitizer: write `--sanitize` for AddressSanitizer, LeakSanitizer and UndefinedBehaviorSanitizer, or `--sanitize=thread` for ThreadSanitizer", .{word}),
            .apply => {
                var named: std.ArrayList([]const u8) = .empty;
                var it = std.mem.splitScalar(u8, val.?, ',');
                while (it.next()) |code| if (code.len > 0) try named.append(arena, code);
                if (named.items.len == 0) return bad(err_out, "name at least one diagnostic code in `--apply=code,...`", .{});
                opts.codes = named.items;
            },
            .fresh => opts.fresh = true,
            .seed => opts.seed = std.fmt.parseInt(u64, val.?, 10) catch return bad(err_out, "`{s}` is no seed: write `--seed=N`, N a whole number from 0 to {d}, as a failed test prints it", .{ word, std.math.maxInt(u64) }),
            .name => switch (cmd) {
                .@"test" => opts.test_name = val.?,
                .init => opts.package_name = val.?,
                else => unreachable,
            },
            .out_dir => opts.out_dir = if (val.?.len != 0) val.? else return bad(err_out, "`--out-dir` needs a directory; write `--out-dir=DIR`", .{}),
            .list, .json, .src, .search, .lint => {
                if (cmd == .@"test") {
                    opts.list_tests = true;
                    continue;
                }
                if (opts.doc_mode != .overview) return bad(err_out, "`--search`, `--list`, `--json`, `--src`, and `--lint` are mutually exclusive", .{});
                opts.doc_mode = switch (spec.flag) {
                    .list => .list,
                    .json => .json,
                    .src => .src,
                    .search => .search,
                    .lint => .lint,
                    else => unreachable,
                };
            },
            .fixes => opts.fixes = true,
            .std_dir => opts.std_dir = val.?,
            .internals => {
                if (!(std.mem.eql(u8, val.?, "std") or std.mem.startsWith(u8, val.?, "std::")) or StdUnits.stdModule(val.?) == null)
                    return bad(err_out, "`{s}` names no module of `std`: write `--internals=std::tls`, a module whose code the tests see as its own files do and whose panics name its own lines", .{word});
                try opts.internals.append(arena, val.?);
            },
            .checked_heap => opts.checked_heap = true,
            .fragments => opts.fragments = true,
            .report_run_fault => opts.report_run_fault = true,
            .symbols => opts.internal_symbols = true,
            .spills => opts.spill_path = val.?,
            .timeout => {
                const seconds = std.fmt.parseInt(u32, val.?, 10) catch 0;
                if (seconds == 0) return bad(err_out, "test timeout must be a positive number of seconds", .{});
                opts.test_timeout = seconds;
            },
            .fix_times => opts.fix_times = val.?,
            .target => {
                const t = Target.parse(val.?) orelse return if (cmd == .check)
                    bad(err_out, "`{s}` names no target: write `--target=OS-ARCH`, {s}", .{ word, target_names.every })
                else
                    bad(err_out, "`{s}` names no target `kova {t}` makes code for here: write `--target=OS-ARCH`, {s}", .{ word, cmd, target_names.of(cmd) });
                if (cmd != .check and !host.builds(t))
                    return bad(err_out, "`kova {t}` makes no code for `{s}` {s}: write `--target=OS-ARCH`, {s}; `kova check {s}` checks for it", .{ cmd, val.?, if (t.codegen()) "on this machine" else "yet", target_names.of(cmd), word });
                opts.target = t;
            },
        }
    }
    if (cmd == .add and opts.dependency == null) return missing(err_out, "write `kova add <git-url>[@version]` or `kova add <dep>[@version]` or `kova add ../dir`", .{});
    if (cmd == .doc) try finishDoc(arena, &opts, doc_words.items, err_out);
    if (cmd == .check and opts.codes == null and opts.internals.items.len > 0)
        return bad(err_out, "`kova check` uses `--internals` only with `--apply=code,...`", .{});
    if (opts.codes != null and opts.fixes) return bad(err_out, "`--apply` and `--fixes` don't go together", .{});
    if (opts.checked_heap and opts.sanitize != .none) return bad(err_out, "`--internal-checked-heap` cannot be used with `--sanitize` or `--sanitize=thread`", .{});
    if (opts.fragments and opts.test_name == null) return bad(err_out, "`--internal-test-fragments` requires `--name=NAME`", .{});
    return opts;
}

fn finishDoc(arena: Allocator, opts: *Options, words: []const []const u8, err_out: *Writer) !void {
    switch (opts.doc_mode) {
        .search => {
            const query = std.mem.trim(u8, try std.mem.join(arena, " ", words), &std.ascii.whitespace);
            if (query.len == 0) return missing(err_out, "`kova doc --search` requires search words", .{});
            opts.doc_target = query;
        },
        .list, .json, .lint => {
            if (words.len == 0) return;
            if (opts.doc_mode != .lint and words.len == 1 and eq(u8, words[0], "std")) {
                opts.doc_target = "std";
                return;
            }
            return bad(err_out, "`kova doc --{t}` takes no folder; change directory before running `kova doc`", .{opts.doc_mode});
        },
        .overview, .lookup, .src => {
            if (words.len == 0) {
                if (opts.doc_mode == .src) return missing(err_out, "`kova doc --src` requires a symbol name", .{});
                return;
            }
            if (words.len > 1) return bad(err_out, "unexpected extra argument `{s}`", .{words[1]});
            if (opts.doc_mode == .overview) opts.doc_mode = .lookup;
            opts.doc_target = words[0];
        },
    }
}

fn allowed(cmd: Command, commands: []const Command) bool {
    return std.mem.indexOfScalar(Command, commands, cmd) != null;
}

fn flagWithValue(arena: Allocator, name: []const u8, value: []const u8) !ShellArg {
    return .{ .text = try std.mem.concat(arena, u8, &.{ name, "=", if (value.len != 0) value else "VALUE" }) };
}

fn nearestFlag(cmd: Command, name: []const u8) ?FlagSpec {
    var nearest: ?FlagSpec = null;
    var best = distance(name, "--help");
    for (flags) |spec| {
        if (!allowed(cmd, spec.on) or std.mem.startsWith(u8, spec.name, "--internal")) continue;
        const d = distance(name, spec.name);
        if (d <= best) {
            best = d;
            nearest = spec;
        }
    }
    return nearest;
}

/// Levenshtein distance. Only the candidate must fit in the row, not the input word.
fn distance(word: []const u8, candidate: []const u8) usize {
    var row: [64]usize = undefined;
    for (row[0 .. candidate.len + 1], 0..) |*n, i| n.* = i;
    for (word, 1..) |ch, i| {
        var diagonal = row[0];
        row[0] = i;
        for (candidate, 1..) |want, j| {
            const above = row[j];
            row[j] = @min(row[j - 1] + 1, above + 1, diagonal + @intFromBool(ch != want));
            diagonal = above;
        }
    }
    return row[candidate.len];
}
