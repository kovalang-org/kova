//! Compile and cache objects for manifest-listed C sources and `c.h` side files.
//! The cache is `$XDG_CACHE_HOME/kova/obj/` or `~/.cache/kova/obj/`. A source is compiled in its
//! package's directory, so it finds a header beside it, as C does, or by its path from
//! there (`-I.`, the directory of `c.h`, so `c.h` and a source can share a header), with no
//! warnings (`-w`: the package's C, not ours). A dependency's is compiled in the build's
//! directory through a link named after it, `rough@1.0.0`, to its directory, so the C
//! compiler's errors name its files as the rest of kova's do.
//!
//! The command and the source's bytes find a record, wherever the checkout is (`firstKey`). The
//! observed include closure, including earlier candidates the compiler did not find, must still
//! hold to use its object; a local file's new stamp over the same bytes is written back to it.
//! Generated sources use their text; their transient primary path
//! is not a file dependency.
//!
//! Where the cache can't be had or written, the object is compiled into the build's own
//! temporary directory, every build. Either way the build learns every file the compile
//! read, which `driver/link_report.zig` checks against what a dependency's files hold (`c-left-out`).
//!
//! A build's sources, a package's or `std`'s, compile up to `jobs_max` at once (`objects`).

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const temp = @import("host/temp.zig");
const store = @import("store.zig");
const c_tools = @import("c_tools.zig");
const c_cache = @import("c_cache.zig");
const quota = @import("cache_quota.zig");
const wire = @import("c_header_wire.zig");
const closure = @import("c_include_closure.zig");
const include_trace = @import("host/c_include_trace.zig");
const host = @import("host/target.zig");
const Trace = include_trace.Trace;
const Path = @import("c_header_wire.zig").Path;
const arena_backing = @import("arena_backing.zig");
const thread_owner = @import("thread_owner.zig");

/// A C source of a package.
pub const Source = struct {
    /// The package's directory, absolute.
    dir: []const u8,
    /// The source's path from it, as `[c]` lists it.
    path: []const u8,
    /// A dependency's name in errors, as `rough@1.0.0`; null for the package being built.
    /// A dependency's source is compiled through a link of that name to `dir`, in the
    /// build's directory, so the C compiler's errors name its files after it, as
    /// `rough@1.0.0/vendor/rough.c`, and not as if they were the user's.
    shown: ?[]const u8 = null,
    /// The text of a source kova writes at `path` each build, as a `c.h`'s side file
    /// (`c_side.zig`): the first key holds it in place of the path, and what the compile
    /// read leaves it out. It is compiled with no `-I.`.
    text: ?[]const u8 = null,
    /// Flags of this source's alone, after the build's: the include path of a module of
    /// `std`'s C (`std_c.zig`), each built with the others in one call of `objects`.
    flags: []const []const u8 = &.{},
};

/// What compiling a source gave: its object, whether the cache held it, and every file the
/// compile read, absolute, the source among them, as the C compiler's `-MD` list names
/// them (raw assembly has no depfile); or the C compiler's errors.
pub const Object = union(enum) {
    built: struct { path: []const u8, cached: bool, read: []const []const u8, entry: ?[]const u8 },
    failed: []const u8,
};

/// Limit C compiler processes per object build. The largest translation unit limits
/// the benefit of extra jobs, and concurrent cases each start their own compiles.
pub const jobs_max = 4;

/// One per build directory, shared by all object batches (even with different caches).
pub const BuildDir = struct {
    path: []const u8,
    next_object: std.atomic.Value(usize) = .init(0),

    pub fn objectPath(b: *BuildDir, a: Allocator) ![]const u8 {
        return std.fmt.allocPrint(a, "{s}/.loose-{d}.o", .{ b.path, b.next_object.fetchAdd(1, .monotonic) });
    }
};

/// The objects of one batch: compiled in the build directory and kept in the cache where
/// possible. The cache is swept after a miss or a batch with misses.
pub const Objects = struct {
    env: *const std.process.Environ.Map,
    /// The cache's directory; null where it can't be had.
    cache: ?[]const u8,
    /// Also holds the links a dependency's sources are compiled through.
    build: *BuildDir,
    cap: u64 = 0,
    missed: std.atomic.Value(bool) = .init(false),
    /// Where objects are keyed by their preprocessed text (`objects_text`).
    identities: objects_text.Identities = .{},

    pub fn init(arena: Allocator, io: Io, env: *const std.process.Environ.Map, build: *BuildDir) Objects {
        return .{ .env = env, .cache = store.cacheDir(arena, io, env, "obj") catch null, .build = build, .cap = quota.bytes(env, .objects) };
    }

    /// The object of `s`, compiled with `argv`, the C compiler's words and flags (no
    /// input, no output). `error.FileNotFound`: no C compiler.
    pub fn object(o: *Objects, arena: Allocator, io: Io, argv: []const []const u8, s: Source) !Object {
        defer o.sweepMisses(io);
        return o.objectOne(arena, io, argv, s);
    }

    fn objectOne(o: *Objects, arena: Allocator, io: Io, argv: []const []const u8, s: Source) !Object {
        const words = try sourceWords(arena, argv, s);
        return o.cachedObject(arena, io, words, s);
    }

    /// The object of each of `sources`, in their order, as `object` gives it: compiled up to
    /// `jobs_max` at once, and no more than the CPUs, the largest source first, so the
    /// longest compile doesn't start last. Each is compiled, whichever fails, so a build's
    /// errors don't depend on which compile ends first. The first error in their order.
    pub fn objects(o: *Objects, arena: Allocator, io: Io, argv: []const []const u8, sources: []const Source) ![]Object {
        defer o.sweepMisses(io);
        const sizes = try arena.alloc(u64, sources.len);
        const order = try arena.alloc(usize, sources.len);
        for (sources, sizes, order, 0..) |s, *size, *k, i| {
            k.* = i;
            size.* = if (s.text) |t| t.len else if (Io.Dir.cwd().statFile(io, try std.fs.path.join(arena, &.{ s.dir, s.path }), .{})) |st| st.size else |_| 0;
        }
        std.sort.block(usize, order, sizes, struct {
            fn larger(by: []const u64, x: usize, y: usize) bool {
                return by[x] > by[y];
            }
        }.larger);
        const made = try arena.alloc(Error!Object, sources.len);
        var next: std.atomic.Value(usize) = .init(0);
        // The workers allocate at once, from `arena`, while this thread waits for them.
        var shared: thread_owner.Shared = .init(arena, io);
        var group: Io.Group = .init;
        for (0..@min(sources.len, jobs_max, std.Thread.getCpuCount() catch 1)) |_| group.async(io, work, .{ o, shared.allocator(), io, argv, sources, order, &next, made });
        try group.await(io);
        const out = try arena.alloc(Object, sources.len);
        for (made, out) |m, *x| x.* = try m;
        return out;
    }

    fn sweepMisses(o: *Objects, io: Io) void {
        if (o.missed.swap(false, .monotonic)) c_cache.sweep(io, o.cache.?, o.cap);
    }

    pub const Error = @typeInfo(@typeInfo(@TypeOf(object)).@"fn".return_type.?).error_union.error_set;

    /// The C compiler's words for `s`: `argv`, its own flags, then no warnings for a package's
    /// C, then the input.
    fn sourceWords(arena: Allocator, argv: []const []const u8, s: Source) ![]const []const u8 {
        const input: []const []const u8 = if (s.shown) |n|
            &.{ try std.fmt.allocPrint(arena, "-I{s}", .{n}), "-c", try std.fmt.allocPrint(arena, "{s}/{s}", .{ n, s.path }) }
        else if (s.text != null)
            &.{ "-c", s.path }
        else
            &.{ "-I.", "-c", s.path };
        return std.mem.concat(arena, []const u8, &.{ argv, s.flags, &.{"-w"}, input });
    }

    fn lookup(o: *Objects, arena: Allocator, io: Io, dir: Io.Dir, root: []const u8, s: Source, record: []const u8) !?Object {
        const gate = dir.openFile(io, ".", .{ .lock = .shared }) catch return null;
        defer gate.close(io);
        const m = closure.Artifact.load(arena, io, dir, record, root) orelse return null;
        const moved = !std.mem.eql(u8, root, m.root);
        const check = try closure.validateObject(io, arena, root, m.observations, moved);
        if (check == .stale) return null;
        const name = try std.mem.concat(arena, u8, &.{ m.name, ".o" });
        const path = try o.build.objectPath(arena);
        if (!c_cache.pin(io, dir, name, path)) return null;
        // New stamps of the same bytes: the next build checks stamps alone again.
        if (check == .refreshed) m.write(arena, io, dir, record, root) catch {};
        dir.setTimestamps(io, record, .{ .access_timestamp = .now }) catch {};
        const read = try arena.alloc([]const u8, m.read.len);
        for (m.read, read) |p, *r| r.* = try sourcePath(arena, root, s, try p.expand(arena, root));
        return .{ .built = .{ .path = path, .cached = true, .read = read, .entry = name } };
    }

    /// Compiles the next source in `order` into `made` until none is left (`objects`).
    fn work(o: *Objects, arena: Allocator, io: Io, argv: []const []const u8, sources: []const Source, order: []const usize, next: *std.atomic.Value(usize), made: []Error!Object) void {
        while (true) {
            const k = next.fetchAdd(1, .monotonic);
            if (k >= order.len) return;
            made[order[k]] = o.objectOne(arena, io, argv, sources[order[k]]);
        }
    }

    fn cachedObject(o: *Objects, a: Allocator, io: Io, words: []const []const u8, s: Source) !Object {
        const cwd = try Io.Dir.cwd().realPathFileAlloc(io, if (s.shown == null) s.dir else o.build.path, a);
        if (s.shown) |n| Io.Dir.cwd().symLink(io, s.dir, try std.fs.path.join(a, &.{ cwd, n }), .{ .is_directory = true }) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return error.LinkFailed,
        };
        if (objects_text.enabled) if (try objects_text.object(o, a, io, words, s, cwd)) |made| return made;
        const portable = include_trace.supported and virtualCwdDriver(words[0]);
        const map_from = if (portable) include_trace.virtual_cwd else cwd;
        const mapped = include_trace.supported and std.mem.indexOfScalar(u8, map_from, '=') == null;
        const cache_path = if (o.cache != null and portable and probeable(o.env, words, s.path) and
            trustedDriver(io, o.env, words[0])) o.cache else null;
        const primary = if (cache_path != null and s.text == null)
            Primary.open(a, io, cwd, s) catch null
        else
            null;
        // Typed: off a host with tracing, `cache_path` is null at compile time.
        const record: ?[]const u8 = if (cache_path == null) null else if (s.text) |text| key: {
            var digest: [32]u8 = undefined;
            std.crypto.hash.Blake3.hash(text, &digest, .{});
            break :key try firstKey(a, o.env, io, words, digest, true);
        } else if (primary) |p| try firstKey(a, o.env, io, words, p.digest, false) else null;
        const candidate: ?Io.Dir = if (record != null) Io.Dir.cwd().openDir(io, cache_path.?, .{ .iterate = true }) catch null else null;
        defer if (candidate) |d| d.close(io);
        if (candidate) |d| if (try o.lookup(a, io, d, cwd, s, record.?)) |hit| return hit;
        if (cache_path != null) o.missed.store(true, .monotonic);
        const path = try o.build.objectPath(a);
        const depfile = try std.mem.concat(a, u8, &.{ path, ".d" });
        // The tracer's thread allocates from it while the compile runs, so not from `a`.
        var scratch: std.heap.ArenaAllocator = .init(arena_backing.allocator);
        defer scratch.deinit();
        var trace: Trace = .{ .a = scratch.allocator(), .io = io };
        const assembly = std.mem.eql(u8, std.fs.path.extension(s.path), ".s");
        const r, const cacheable = try o.compile(a, io, words, cwd, if (mapped) map_from else null, path, depfile, if (candidate != null) &trace else null);
        if (!r.term.success()) return .{ .failed = try std.mem.concat(a, u8, &.{ r.stdout, r.stderr }) };
        const read = readList(a, io, cwd, depfile, path) catch |err| if (err == error.FileNotFound and assembly)
            try a.dupe([]const u8, &.{try primaryPath(a, cwd, s)})
        else
            return err;
        // The C compiler's `$TMPDIR` holds only its own files, as GCC's assembly: looking it
        // up reads no input, and a build that finds the entry may run where it is gone, as
        // the next case does.
        const owned: []const []const u8 = &.{ path, depfile, o.env.get("TMPDIR") orelse "" };
        const installed = if (cacheable) keep(a, io, candidate.?, s, cwd, primary, &trace, record.?, read, path, owned) catch null else null;
        for (read) |*p| p.* = try sourcePath(a, cwd, s, p.*);
        return .{ .built = .{ .path = path, .cached = false, .read = read, .entry = installed } };
    }

    fn keep(a: Allocator, io: Io, dir: Io.Dir, s: Source, cwd: []const u8, primary: ?Primary, trace: *Trace, record: []const u8, read: []const []const u8, out: []const u8, owned: []const []const u8) ![]const u8 {
        const generated = if (s.text != null) try std.fs.path.join(a, &.{ cwd, s.path }) else null;
        const observations = try trace.finish(cwd, generated, owned);
        // GCC can load a .gch (or a member of a .gch directory) in the real compile
        // but not in -E. Don't publish if the probe may have skipped compiled input.
        for (observations) |obs| {
            if (obs.source == null) continue;
            var components = std.mem.tokenizeScalar(u8, obs.path.name, '/');
            while (components.next()) |part| {
                if (std.mem.endsWith(u8, part, ".gch") or std.mem.endsWith(u8, part, ".pch")) return error.Unobserved;
            }
        }
        // A depfile is not the whole trace (notably it omits missing lookups),
        // but every listed input must have been observed at its current stamp.
        for (read) |p| {
            if (generated) |g| if (std.mem.eql(u8, p, g)) continue;
            const file = try Io.Dir.cwd().openFile(io, p, .{});
            defer file.close(io);
            const stamp = wire.Stamp.of(try file.stat(io)) orelse return error.Unobserved;
            for (observations) |obs| {
                if (obs.source) |src| if (std.meta.eql(stamp, src.stamp)) break;
            } else return error.Unobserved;
        }
        for (observations) |*obs| {
            if (!obs.path.local) continue;
            if (obs.source) |*present| if (present.stamp.kind == .file) {
                present.digest = try closure.fileDigest(io, try obs.path.expand(a, cwd), present.stamp);
            };
        }
        // Don't publish under the hash of a primary source replaced before the driver read it.
        if (primary) |p| {
            const now = wire.Stamp.of(try Io.Dir.cwd().statFile(io, p.path, .{})) orelse return error.FileChanged;
            if (!std.meta.eql(now, p.stamp)) return error.FileChanged;
        }
        if (!try closure.validate(io, a, cwd, observations, false)) return error.FileChanged;
        const paths = try a.alloc(Path, read.len);
        var n: usize = 0;
        for (read) |p| {
            if (generated) |g| if (std.mem.eql(u8, p, g)) continue;
            paths[n] = Path.from(cwd, p);
            n += 1;
        }
        const gate = try dir.openFile(io, ".", .{ .lock = .shared });
        defer gate.close(io);
        const name = try closure.token(a, io);
        const file = try std.mem.concat(a, u8, &.{ name, ".o" });
        try Io.Dir.cwd().copyFile(out, dir, file, io, .{ .replace = false });
        errdefer dir.deleteFile(io, file) catch {};
        const m: closure.Artifact = .{ .name = name, .observations = observations, .read = paths[0..n], .root = cwd };
        try m.write(a, io, dir, record, cwd);
        return file;
    }

    /// Runs the C compiler `words` on `s` to `out`, writing the files it read to
    /// `deps_file`: in the source's cwd, or through its link in the build directory.
    fn compile(o: *const Objects, arena: Allocator, io: Io, words: []const []const u8, cwd: []const u8, map_from: ?[]const u8, out: []const u8, deps_file: []const u8, trace: ?*Trace) !struct { std.process.RunResult, bool } {
        const map: []const []const u8 = if (map_from) |from| &.{try std.fmt.allocPrint(arena, "-ffile-prefix-map={s}=.", .{from})} else &.{};
        const argv = try std.mem.concat(arena, []const u8, &.{ words, map, &.{ "-o", out, "-MD", "-MF", deps_file } });
        const dir = try Io.Dir.cwd().openDir(io, cwd, .{});
        defer dir.close(io);
        var env = try o.env.clone(arena);
        defer env.deinit();
        // GCC, Clang and GNU as use PWD if it names the current directory.
        // Map only that stable spelling, never the user's explicit paths:
        // an absolute #line alias must mean the same thing in either checkout.
        if (map_from) |from| try env.put("PWD", from);
        const options: temp.RunOptions = .{ .argv = argv, .cwd = .{ .dir = dir }, .environ_map = &env };
        const t = trace orelse return .{ try include_trace.runPlain(arena, io, options), false };
        const result = try t.run(options);
        const cacheable = result.term.success() and t.valid and (cleanPreprocess(t.a, io, options, words, map) catch false);
        return .{ result, cacheable };
    }
};

/// The files the `-MD` list names, made absolute under the compiler's working directory.
pub fn readList(a: Allocator, io: Io, cwd: []const u8, name: []const u8, target: []const u8) ![][]const u8 {
    const names = try madeDeps(a, try Io.Dir.cwd().readFileAlloc(io, name, a, .unlimited), target);
    const out = try a.alloc([]const u8, names.len);
    // Do not resolve '..' lexically: a preceding component can be a symlink.
    for (names, out) |p, *x| x.* = if (Path.isWithin(include_trace.virtual_cwd, p))
        try std.mem.concat(a, u8, &.{ cwd, p[include_trace.virtual_cwd.len..] })
    else if (std.fs.path.isAbsolute(p)) p else try std.fs.path.join(a, &.{ cwd, p });
    return out;
}

/// Report a dependency's inputs by its package directory, not by its build-local link.
pub fn sourcePath(a: Allocator, cwd: []const u8, s: Source, path: []const u8) ![]const u8 {
    const mapped = if (s.shown) |shown| p: {
        const link = try std.fs.path.join(a, &.{ cwd, shown });
        if (!Path.isWithin(link, path) or path.len == link.len) break :p path;
        break :p try std.fs.path.join(a, &.{ s.dir, path[link.len + 1 ..] });
    } else path;
    return std.fs.path.resolveAlloc(a, &.{mapped});
}

const Primary = struct {
    path: []const u8,
    stamp: wire.Stamp,
    digest: [32]u8,

    fn open(a: Allocator, io: Io, cwd: []const u8, s: Source) !Primary {
        const path = try primaryPath(a, cwd, s);
        const stamp = wire.Stamp.of(try Io.Dir.cwd().statFile(io, path, .{})) orelse return error.NotAFile;
        return .{ .path = path, .stamp = stamp, .digest = try closure.fileDigest(io, path, stamp) };
    }
};

fn primaryPath(a: Allocator, cwd: []const u8, s: Source) ![]const u8 {
    return if (s.shown) |n| std.fs.path.join(a, &.{ cwd, n, s.path }) else std.fs.path.join(a, &.{ cwd, s.path });
}

fn virtualCwdDriver(program: []const u8) bool {
    const name = std.fs.path.basename(program);
    return std.mem.eql(u8, name, "cc") or std.mem.eql(u8, name, "gcc") or c_tools.isClangDriver(program);
}

/// Trust the installed system drivers, not a script or an ELF wrapper named `cc`.
/// Compare canonical paths so the usual cc and versioned clang symlinks still work.
pub fn trustedDriver(io: Io, env: *const std.process.Environ.Map, program: []const u8) bool {
    const dir = Io.Dir.cwd();
    var lookup_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const exe = c_tools.findProgram(io, env, program, &lookup_buf) orelse return false;
    if (!std.fs.path.isAbsolute(exe)) return false;
    var real_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const real = real_buf[0 .. dir.realPathFile(io, exe, &real_buf) catch return false];
    const clang = c_tools.isClangDriver(program);
    const name = std.fs.path.basename(real);
    if (clang) {
        if (!c_tools.isClangDriver(name)) return false;
    } else {
        // Debian installs the driver as `x86_64-linux-gnu-gcc-12`, `aarch64-linux-gnu-gcc-12`.
        const gcc = std.mem.cutPrefix(u8, name, comptime host.target.arch.triple() ++ "-linux-gnu-") orelse name;
        if (!std.mem.eql(u8, gcc, "gcc")) {
            const version = std.mem.cutPrefix(u8, gcc, "gcc-") orelse return false;
            if (version.len == 0) return false;
            for (version) |c| if (!std.ascii.isDigit(c)) return false;
        }
    }
    var system_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const system = if (clang) "/usr/bin/clang" else "/usr/bin/gcc";
    const len = dir.realPathFile(io, system, &system_buf) catch return false;
    if (!std.mem.eql(u8, real, system_buf[0..len])) return false;
    const file = dir.openFile(io, real, .{}) catch return false;
    defer file.close(io);
    var magic: [4]u8 = undefined;
    return (file.readPositionalAll(io, &magic, 0) catch return false) == magic.len and std.mem.eql(u8, &magic, "\x7fELF");
}

const clocks = [_][]const u8{ "__DATE__", "__TIME__", "__TIMESTAMP__" };

// Only replay known single-input driver commands. Options that hide arguments, change
// the preprocessing phase or add outputs must run only the real compile.
pub fn probeable(env: *const std.process.Environ.Map, words: []const []const u8, path: []const u8) bool {
    if (!oneOf(std.fs.path.extension(path), &.{ ".c", ".s", ".S" })) return false;
    if (std.mem.startsWith(u8, words[words.len - 1], "-")) return false;
    for ([_][]const u8{
        "CCC_OVERRIDE_OPTIONS", "DEPENDENCIES_OUTPUT", "SUNPRO_DEPENDENCIES",
        "GCC_EXEC_PREFIX",      "COMPILER_PATH",       "LD_PRELOAD",
        "LD_LIBRARY_PATH",      "LD_AUDIT",
    }) |key| {
        if (env.get(key)) |value| if (value.len != 0) return false;
    }
    for (words[1..]) |word| {
        if (std.mem.startsWith(u8, word, "@")) return false;
        // Command-line definitions are read before -imacros and can escape poisoning.
        if (std.mem.indexOfAny(u8, word, "\\\r\n") != null) return false;
        for (clocks) |name| if (std.mem.indexOf(u8, word, name) != null) return false;
    }
    const flags = words[1 .. words.len - 2]; // sourceWords appends -c and the input.
    const cflags = @import("cflags.zig");
    var i: usize = 0;
    while (i < flags.len) : (i += 1) {
        const flag = flags[i];
        // The target's flags (`cflags.macos`, `cflags.cross`) change the object, and the
        // key holds every word, so each is safe to allow: `-arch`, `-mmacosx-version-min=`
        // and `--target=` read no file (a Clang configuration file `--target` selects is
        // looked up like a header, so traced or in `-###`'s output, `objects_text`);
        // `--sysroot=`, `-nostdlibinc` and `-isystem` only move the header search, whose
        // every lookup, found or not, the tracer sees and the preprocessed text holds.
        if (oneOf(flag, &.{ "-D", "-U", "-I", "-isystem", "-iquote", "-include", "-arch" })) {
            i += 1;
            if (i == flags.len) return false;
            continue;
        }
        // Preprocessor and assembler options can hide inputs or request side outputs.
        if (std.mem.startsWith(u8, flag, "-Wp,") or std.mem.startsWith(u8, flag, "-Wa,")) return false;
        for ([_][]const u8{ "-D", "-U", "-I", "-W", "-std=", "--include=", "-mmacosx-version-min=", "--target=", "--sysroot=" }) |prefix| {
            if (std.mem.startsWith(u8, flag, prefix)) break;
        } else if (!oneOf(flag, &(cflags.release ++ cflags.unoptimized ++ cflags.std_c ++ cflags.sanitize_address ++ cflags.sanitize_thread ++ cflags.objects ++ [_][]const u8{
            cflags.executable, "-g", "-g0", "-g1", "-g2", "-g3", "-Os", "-O1", "-O3", "-Og", "-Qunused-arguments", "-w", "-fsanitize=address,undefined", "-nostdlibinc",
        }))) return false;
    }
    return true;
}

test probeable {
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    const path = "source.c";
    const allowed: []const []const u8 = &.{ "gcc", "-include", "clock.h", "-w", "-I.", "-c", path };
    try std.testing.expect(probeable(&env, allowed, path));
    try std.testing.expect(probeable(&env, &.{ "gcc", "--include=clock.h", "-w", "-I.", "-c", path }, path));
    // Every compile of a native build, as `cflags.Build` makes its flags for the build, for
    // each target, mode, sanitizer and kind of output, each with a source's words after
    // them (`sourceWords`, `std_c.zig`): one it refuses compiles every source again each build.
    const cflags = @import("cflags.zig");
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const cross = try cflags.cross(a, "aarch64", "/kova/lib/arm64-linux", &.{ "/kova/lib/include/arm64-linux-musl", "/kova/lib/include/generic-musl" });
    for ([_][]const []const u8{ &.{}, &cflags.macos, cross }) |target| for ([_]bool{ false, true }) |release| {
        for ([_]cflags.Sanitizer{ .none, .address, .thread }) |sanitizer| for (0..16) |bits| {
            const b: cflags.Build = .{
                .cc = &.{"cc"},
                .target = target,
                .release = release,
                .sanitizer = sanitizer,
                .library = bits & 1 != 0,
                .checked_heap = bits & 2 != 0,
                .traced = bits & 4 != 0,
                .io_auto = bits & 8 != 0,
            };
            const std_source: []const []const u8 = &.{ "-Icrypto/hacl", "-Icrypto", try cflags.stdNames(a, "crypto") };
            for ([_][]const []const u8{ try b.sources(a), try b.sides(a), try b.runtime(a), try std.mem.concat(a, []const u8, &.{ try b.stdC(a), std_source }) }) |flags| {
                for ([_][]const []const u8{ &.{ "-I.", "-c", path }, &.{ "-Idep@1.0.0", "-c", "dep@1.0.0/" ++ path }, &.{ "-c", path } }) |input| {
                    const words = try std.mem.concat(a, []const u8, &.{ flags, &.{"-w"}, input });
                    if (!probeable(&env, words, path)) {
                        std.debug.print("refused: {s}\n", .{try std.mem.join(a, " ", words)});
                        return error.TestUnexpectedResult;
                    }
                }
            }
        };
    };
    for ([_][]const u8{ "-specs=opts", "@opts", "-Wa,-al=listing" }) |arg| {
        try std.testing.expect(!probeable(&env, &.{ "gcc", arg, "-w", "-I.", "-c", path }, path));
    }
    for ([_][]const u8{ "GCC_EXEC_PREFIX", "COMPILER_PATH", "LD_PRELOAD", "LD_LIBRARY_PATH", "LD_AUDIT" }) |key| {
        try env.put(key, "set");
        try std.testing.expect(!probeable(&env, allowed, path));
        _ = env.swapRemove(key);
    }
}

fn oneOf(word: []const u8, choices: []const []const u8) bool {
    for (choices) |choice| if (std.mem.eql(u8, word, choice)) return true;
    return false;
}

fn cleanPreprocess(a: Allocator, io: Io, options: temp.RunOptions, words: []const []const u8, map: []const []const u8) !bool {
    if (!include_trace.supported) return false;
    // Poisoning makes even a token-pasted use in a system header a hard error,
    // regardless of warning flags or pragmas. None of this pass's output is shown.
    const input = try @import("host/files.zig").memoryFile(io, "kova-clock-check") orelse return false;
    defer input.close(io);
    try input.writePositionalAll(io, "#pragma GCC poison " ++ clocks[0] ++ " " ++ clocks[1] ++ " " ++ clocks[2] ++ "\n", 0);
    var probe = options;
    probe.stdin = input;
    // Link and codegen flags may be unused in -E. The user's general -Werror
    // should not veto sharing; poisoning is a hard preprocessing error.
    const input_path = words[words.len - 1];
    probe.argv = try std.mem.concat(a, []const u8, &.{
        words[0..1],                                                   &.{ "-imacros", "/dev/stdin" }, words[1 .. words.len - 2], map,
        &.{ "-E", "-w", "-Wno-error", "-o", "/dev/null", input_path },
    });
    return (try include_trace.runPlain(a, io, probe)).term.success();
}

fn firstKey(a: Allocator, env: *const std.process.Environ.Map, io: Io, words: []const []const u8, digest: [32]u8, generated: bool) ![]const u8 {
    var h: std.crypto.hash.Blake3 = .init(.{});
    // A key is made only for a trusted driver, `words[0]`, run alone (`trustedDriver`).
    c_tools.command(io, env, &h, words, 1);
    h.update("\x00object-v9\x00");
    h.update(&.{@intFromBool(generated)});
    h.update(&digest);
    return recordName(a, h);
}

fn recordName(a: Allocator, h: std.crypto.hash.Blake3) ![]const u8 {
    var key: [16]u8 = undefined;
    h.final(&key);
    return std.fmt.allocPrint(a, "{x}.deps", .{&key});
}

/// The files a `-MD` list `text` names for the target `target`: a make rule, its names
/// split by spaces and backslash-newlines, a space in a name written `\ `, a `$` `$$`, a
/// `#` `\#`.
fn madeDeps(arena: Allocator, text: []const u8, target: []const u8) ![]const []const u8 {
    var i: usize = if (std.mem.startsWith(u8, text, target)) target.len else 0;
    while (i < text.len and text[i] != ':') i += 1;
    i += 1;
    var out: std.ArrayList([]const u8) = .empty;
    var name: std.ArrayList(u8) = .empty;
    while (i <= text.len) : (i += 1) {
        const ch = if (i < text.len) text[i] else ' ';
        if (ch == '\\' and i + 1 < text.len and (text[i + 1] == ' ' or text[i + 1] == '#')) {
            try name.append(arena, text[i + 1]);
            i += 1;
        } else if (ch == '\\' and i + 1 < text.len and text[i + 1] == '\n') {
            i += 1;
            if (name.items.len > 0) try out.append(arena, try name.toOwnedSlice(arena));
        } else if (ch == '$' and i + 1 < text.len and text[i + 1] == '$') {
            try name.append(arena, '$');
            i += 1;
        } else if (ch == ' ' or ch == '\t' or ch == '\n' or ch == '\r') {
            if (name.items.len > 0) try out.append(arena, try name.toOwnedSlice(arena));
        } else try name.append(arena, ch);
    }
    return out.items;
}

test madeDeps {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const got = try madeDeps(arena_state.allocator(), "/c/tmp-1.o: vendor/crc.c vendor/my\\ crc.h \\\n /usr/include/a$$b.h\n", "/c/tmp-1.o");
    const want = [_][]const u8{ "vendor/crc.c", "vendor/my crc.h", "/usr/include/a$b.h" };
    try std.testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| try std.testing.expectEqualStrings(w, g);
}

test "a failed object compile reports the same diagnostics with or without observation" {
    if (!include_trace.supported) return error.SkipZigTest;
    const io = std.testing.io;
    var lifetime: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer lifetime.deinit();
    const a = lifetime.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    var env: std.process.Environ.Map = .init(a);
    if (!trustedDriver(io, &env, "cc")) return error.SkipZigTest;
    try env.put("XDG_CACHE_HOME", try std.fs.path.join(a, &.{ root, "cache" }));
    try tmp.dir.writeFile(io, .{ .sub_path = "system.h", .data = "#pragma GCC system_header\n#define CHECK 1\n#define CHECK 2\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "source.c", .data = "#include \"system.h\"\n#error user compilation failed\n" });
    var build: BuildDir = .{ .path = root };
    var objs: Objects = .init(a, io, &env, &build);
    const args: []const []const u8 = &.{ "cc", "-Werror" };
    const s: Source = .{ .dir = root, .path = "source.c" };
    try std.testing.expect(objs.cache != null);
    const observed = try objs.object(a, io, args, s);
    try std.testing.expect(observed == .failed);
    objs.cache = null;
    const plain = try objs.object(a, io, args, s);
    try std.testing.expect(plain == .failed);
    try std.testing.expectEqualStrings(plain.failed, observed.failed);
    try std.testing.expect(std.mem.indexOf(u8, observed.failed, "user compilation failed") != null);
}

// Two checkouts of a package, each built from its own directory, as `kova build .` there: the
// second finds the first's object, though the source's path names a file from there. A
// source given a new stamp with its bytes kept, as `touch` leaves it, is found too, and the
// record takes the new stamp. One object in all.
test "checkouts built from their own directories share an object by its source's bytes" {
    if (!include_trace.supported) return error.SkipZigTest;
    const io = std.testing.io;
    var lifetime: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer lifetime.deinit();
    const a = lifetime.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    var env: std.process.Environ.Map = .init(a);
    if (!trustedDriver(io, &env, "cc")) return error.SkipZigTest;
    try env.put("XDG_CACHE_HOME", try std.fs.path.join(a, &.{ root, "cache" }));
    const home = try Io.Dir.cwd().openDir(io, ".", .{});
    defer home.close(io);
    defer std.process.setCurrentDir(io, home) catch {};
    const argv: []const []const u8 = &.{ "cc", "-O0" };
    var entry: []const u8 = undefined;
    for ([_][]const u8{ "one", "two", "one" }, 0..) |checkout, i| {
        const pkg = try std.fs.path.join(a, &.{ root, checkout });
        // Each build its own directory, as each `kova build` has.
        var build: BuildDir = .{ .path = try std.fmt.allocPrint(a, "{s}/build/{d}", .{ root, i }) };
        try Io.Dir.cwd().createDirPath(io, build.path);
        if (i < 2) {
            try Io.Dir.cwd().createDirPath(io, try std.fs.path.join(a, &.{ pkg, "vendor" }));
            try Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ pkg, "vendor/big.c" }), .data = "int big(void) { return 1; }\n" });
        } else {
            const day_ago = Io.Timestamp.now(io, .real).subDuration(.fromSeconds(24 * 60 * 60));
            try Io.Dir.cwd().setTimestamps(io, try std.fs.path.join(a, &.{ pkg, "vendor/big.c" }), .{ .modify_timestamp = .{ .new = day_ago } });
        }
        try std.process.setCurrentPath(io, pkg);
        var objs: Objects = .init(a, io, &env, &build);
        const made = try expectBuilt(objs.object(a, io, argv, .{ .dir = pkg, .path = "vendor/big.c" }));
        try std.testing.expectEqual(i != 0, made.cached);
        if (i == 0) entry = made.entry.? else try std.testing.expectEqualStrings(entry, made.entry.?);
    }
    var objects_dir = try tmp.dir.openDir(io, "cache/kova/obj", .{ .iterate = true });
    defer objects_dir.close(io);
    var files = objects_dir.iterate();
    var record: ?[]const u8 = null;
    var count: usize = 0;
    while (try files.next(io)) |file| {
        if (std.mem.endsWith(u8, file.name, ".o")) count += 1;
        if (std.mem.endsWith(u8, file.name, ".deps")) record = try a.dupe(u8, file.name);
    }
    try std.testing.expectEqual(1, count);
    const pkg = try std.fs.path.join(a, &.{ root, "one" });
    const m = closure.Artifact.load(a, io, objects_dir, record.?, pkg).?;
    try std.testing.expectEqual(closure.Check.held, try closure.validateObject(io, a, pkg, m.observations, false));
}

const BuiltObject = @FieldType(Object, "built");

fn expectBuilt(result: Objects.Error!Object) !BuiltObject {
    return switch (try result) {
        .built => |built| built,
        .failed => |diagnostic| {
            std.debug.print("{s}\n", .{diagnostic});
            return error.TestUnexpectedResult;
        },
    };
}

// Several sources at once: each result in the sources' order, whatever order they compile
// in; one that fails doesn't stop the others; outside the cache, each its own object.
test "Objects.objects" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var env: std.process.Environ.Map = .init(arena);
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    if (c_tools.findProgram(io, &env, "cc", &buf) == null) return error.SkipZigTest;
    try tmp.dir.createDirPath(io, "build");
    const names = [_][]const u8{ "a.c", "big.c", "bad.c", "c.c", "d.c", "e.c" };
    var sources: [names.len]Source = undefined;
    for (names, &sources, 0..) |n, *s, i| {
        const text = if (std.mem.eql(u8, n, "bad.c")) "int bad(void) { return }\n" else if (std.mem.eql(u8, n, "big.c")) "/* larger: compiled first */ int big(void) { return 1; }\n" else try std.fmt.allocPrint(arena, "int f{d}(void) {{ return {d}; }}\n", .{ i, i });
        try tmp.dir.writeFile(io, .{ .sub_path = n, .data = text });
        s.* = .{ .dir = root, .path = n };
    }
    var build: BuildDir = .{ .path = try std.fmt.allocPrint(arena, "{s}/build", .{root}) };
    for ([_]bool{ true, false }) |cached| {
        if (cached) try env.put("XDG_CACHE_HOME", try std.fmt.allocPrint(arena, "{s}/cache", .{root})) else _ = env.swapRemove("XDG_CACHE_HOME");
        var objs: Objects = .init(arena, io, &env, &build);
        const made = try objs.objects(arena, io, &.{ "cc", "-O0" }, &sources);
        for (names, made, 0..) |n, m, i| {
            if (std.mem.eql(u8, n, "bad.c")) {
                try std.testing.expect(m == .failed);
                try std.testing.expect(std.mem.indexOf(u8, m.failed, "bad.c") != null);
                continue;
            }
            const built = try expectBuilt(m);
            // Among what the compiler read: Apple's Clang reads the SDK's settings first.
            const source = try std.fs.path.join(arena, &.{ root, n });
            for (built.read) |r| (if (std.mem.eql(u8, r, source)) break) else return error.TestExpectedEqual;
            for (made[0..i]) |e| if (e == .built) try std.testing.expect(!std.mem.eql(u8, e.built.path, built.path));
        }
    }
}

test {
    _ = objects_text;
    if (@import("test_options").slow) _ = slow_tests;
}

/// End-to-end tests of a second or more each: `zig build test-slow` runs them, `zig build test`
/// leaves them out (`build.zig`).
const slow_tests = struct {
    // The cache with the C compiler: an object built once and found after; built again when a
    // header it includes changes; the files each compile read; the cache swept after a
    // miss; a dependency's errors named after it; none cached where the environment
    // names no cache. Requires a cacheable `cc` on the default `PATH`.
    test Objects {
        if (!include_trace.supported) return error.SkipZigTest;
        const io = std.testing.io;
        var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
        var env: std.process.Environ.Map = .init(arena);
        try env.put("XDG_CACHE_HOME", try std.fmt.allocPrint(arena, "{s}/cache", .{root}));
        if (!trustedDriver(io, &env, "cc")) return error.SkipZigTest;
        try tmp.dir.createDirPath(io, "pkg/vendor");
        try tmp.dir.createDirPath(io, "build");
        try tmp.dir.writeFile(io, .{ .sub_path = "pkg/vendor/crc.c", .data = "#include \"crc.h\"\n#include \"vendor/crc.h\"\n#include \"../top.h\"\nint crc(void) { return CRC; }\n" });
        try tmp.dir.writeFile(io, .{ .sub_path = "pkg/vendor/crc.h", .data = "#define CRC 1\n" });
        try tmp.dir.writeFile(io, .{ .sub_path = "pkg/top.h", .data = "" });
        const pkg = try std.fmt.allocPrint(arena, "{s}/pkg", .{root});
        const s: Source = .{ .dir = pkg, .path = "vendor/crc.c" };
        const build = try std.fmt.allocPrint(arena, "{s}/build", .{root});
        const argv: []const []const u8 = &.{ "cc", "-O0" };
        var build_dir: BuildDir = .{ .path = build };
        var objs: Objects = .init(arena, io, &env, &build_dir);
        // An entry unread for a week: a miss sweeps it.
        const old: Io.Timestamp = Io.Timestamp.now(io, .real).subDuration(.fromSeconds(8 * 24 * 60 * 60));
        try tmp.dir.writeFile(io, .{ .sub_path = "cache/kova/obj/old1.o", .data = "" });
        try tmp.dir.setTimestamps(io, "cache/kova/obj/old1.o", .{ .access_timestamp = .{ .new = old }, .modify_timestamp = .{ .new = old } });

        // The compiler's `$TMPDIR`, gone after the first build as a case's is, isn't an input.
        try tmp.dir.createDir(io, "scratch", .default_dir);
        try env.put("TMPDIR", try std.fmt.allocPrint(arena, "{s}/scratch", .{root}));
        const first = try expectBuilt(objs.object(arena, io, argv, s));
        try std.testing.expect(!first.cached);
        try tmp.dir.deleteDir(io, "scratch");
        try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "cache/kova/obj/old1.o", .{}));
        // Each file it read, absolute, `..` resolved.
        for ([_][]const u8{ "vendor/crc.c", "vendor/crc.h", "top.h" }) |p| {
            const want = try std.fs.path.join(arena, &.{ pkg, p });
            for (first.read) |r| {
                if (std.mem.eql(u8, r, want)) break;
            } else return error.TestUnexpectedResult;
        }
        // Found, not built again, with the files the compile read.
        const second = try expectBuilt(objs.object(arena, io, argv, s));
        try std.testing.expect(second.cached);
        try std.testing.expectEqualStrings(first.entry.?, second.entry.?);
        try std.testing.expectEqual(first.read.len, second.read.len);
        // A newly created earlier candidate shadows the header found via -I.
        try tmp.dir.createDirPath(io, "pkg/vendor/vendor");
        try tmp.dir.writeFile(io, .{ .sub_path = "pkg/vendor/vendor/crc.h", .data = "#error shadowed\n" });
        const shadowed = try objs.object(arena, io, argv, s);
        try std.testing.expect(shadowed == .failed);
        try std.testing.expect(std.mem.indexOf(u8, shadowed.failed, "shadowed") != null);
        try tmp.dir.deleteTree(io, "pkg/vendor/vendor");
        // Other flags: another object; a hit does not sweep.
        try tmp.dir.writeFile(io, .{ .sub_path = "cache/kova/obj/old2.o", .data = "" });
        try tmp.dir.setTimestamps(io, "cache/kova/obj/old2.o", .{ .access_timestamp = .{ .new = old }, .modify_timestamp = .{ .new = old } });
        try std.testing.expect((try expectBuilt(objs.object(arena, io, argv, s))).cached);
        try tmp.dir.access(io, "cache/kova/obj/old2.o", .{});
        const other = try expectBuilt(objs.object(arena, io, &.{ "cc", "-O1" }, s));
        try std.testing.expect(!other.cached);
        try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "cache/kova/obj/old2.o", .{}));
        // Fill past a small cap with a recent object: the next miss, not just expiry,
        // removes it. The object returned for the build remains readable at cap zero.
        try tmp.dir.writeFile(io, .{ .sub_path = "cache/kova/obj/over.o", .data = "not stale" });
        objs.cap = 0;
        const over = try expectBuilt(objs.object(arena, io, &.{ "cc", "-O2" }, s));
        try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "cache/kova/obj/over.o", .{}));
        try Io.Dir.cwd().access(io, over.path, .{});
        objs.cap = quota.bytes(&env, .objects);
        // A header it includes changed: built again.
        try tmp.dir.writeFile(io, .{ .sub_path = "pkg/vendor/crc.h", .data = "#define CRC 22\n" });
        const third = try expectBuilt(objs.object(arena, io, argv, s));
        try std.testing.expect(!third.cached);
        try std.testing.expect(!std.mem.eql(u8, first.entry.?, third.entry.?));
        try std.testing.expect((try expectBuilt(objs.object(arena, io, argv, s))).cached);
        // A source that doesn't compile: the compiler's errors; a dependency's name its files
        // after it, and what it read by its directory.
        try tmp.dir.writeFile(io, .{ .sub_path = "pkg/vendor/crc.h", .data = "#error broken\n" });
        const failed = try objs.object(arena, io, argv, s);
        try std.testing.expect(failed == .failed);
        try std.testing.expect(std.mem.indexOf(u8, failed.failed, "vendor/crc.h") != null);
        const dep: Source = .{ .dir = pkg, .path = "vendor/crc.c", .shown = "crc@1.0.0" };
        const failed_dep = try objs.object(arena, io, argv, dep);
        try std.testing.expect(failed_dep == .failed);
        try std.testing.expect(std.mem.indexOf(u8, failed_dep.failed, "crc@1.0.0/vendor/crc.h") != null);
        try tmp.dir.writeFile(io, .{ .sub_path = "pkg/vendor/crc.h", .data = "#define CRC 1\n" });
        const built_dep = try expectBuilt(objs.object(arena, io, argv, dep));
        for (built_dep.read) |r| try std.testing.expect(std.mem.indexOf(u8, r, "crc@1.0.0") == null);
        try tmp.dir.deleteTree(io, "build");
        try tmp.dir.createDirPath(io, "another-build");
        var another_build: BuildDir = .{ .path = try std.fs.path.join(arena, &.{ root, "another-build" }) };
        objs.build = &another_build;
        const reused_dep = try expectBuilt(objs.object(arena, io, argv, dep));
        try std.testing.expect(reused_dep.cached);
        try std.testing.expectEqualStrings(built_dep.entry.?, reused_dep.entry.?);
        // A source kova writes, found again by its text from another build's directory, which
        // its list doesn't name; other text, another object.
        const side = "#include \"../pkg/vendor/crc.h\"\nint side(void) { return CRC; }\n";
        for ([_][]const u8{ "build1", "build2" }, [_]bool{ false, true }) |d, cached| {
            try tmp.dir.createDirPath(io, d);
            try tmp.dir.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(arena, "{s}/c.h.check.c", .{d}), .data = side });
            const dir = try std.fmt.allocPrint(arena, "{s}/{s}", .{ root, d });
            const got = try expectBuilt(objs.object(arena, io, argv, .{ .dir = dir, .path = "c.h.check.c", .text = side }));
            try std.testing.expectEqual(cached, got.cached);
            if (cached) for (got.read) |r| try std.testing.expect(std.mem.indexOf(u8, r, "c.h.check.c") == null);
            try tmp.dir.deleteTree(io, d);
        }
        try tmp.dir.createDirPath(io, "build3");
        try tmp.dir.writeFile(io, .{ .sub_path = "build3/c.h.check.c", .data = "int other(void) { return 0; }\n" });
        const other_side = try expectBuilt(objs.object(arena, io, argv, .{ .dir = try std.fmt.allocPrint(arena, "{s}/build3", .{root}), .path = "c.h.check.c", .text = "int other(void) { return 0; }\n" }));
        try std.testing.expect(!other_side.cached);
        // No cache: into the build's directory, with what it read.
        try tmp.dir.createDirPath(io, "build");
        _ = env.swapRemove("XDG_CACHE_HOME");
        var loose_objs: Objects = .init(arena, io, &env, &build_dir);
        try std.testing.expectEqual(null, loose_objs.cache);
        const loose = try expectBuilt(loose_objs.object(arena, io, argv, s));
        try std.testing.expectEqualStrings(build, std.fs.path.dirname(loose.path).?);
        try std.testing.expect(!loose.cached);
        try std.testing.expectEqual(first.read.len, loose.read.len);
    }

    test "a cc wrapper that adds __TIME__ only for -c never shares its object" {
        if (!include_trace.supported) return error.SkipZigTest;
        const io = std.testing.io;
        var lifetime: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer lifetime.deinit();
        const a = lifetime.allocator();
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(io, ".", a);
        var env: std.process.Environ.Map = .init(a);
        var buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const cc = c_tools.findProgram(io, &env, "cc", &buf) orelse return error.SkipZigTest;
        try env.put("REAL_CC", cc);
        try env.put("XDG_CACHE_HOME", try std.fs.path.join(a, &.{ root, "cache" }));
        try tmp.dir.writeFile(io, .{ .sub_path = "wrapper.c", .data =
            \\#include <stdlib.h>
            \\#include <string.h>
            \\#include <unistd.h>
            \\int main(int argc, char **argv) {
            \\    char *args[argc + 3];
            \\    int n = 0;
            \\    args[n++] = getenv("REAL_CC");
            \\    for (int i = 1; i < argc; ++i) {
            \\        if (strcmp(argv[i], "-c") == 0) {
            \\            args[n++] = "-include";
            \\            args[n++] = "clock.h";
            \\            break;
            \\        }
            \\    }
            \\    for (int i = 1; i < argc; ++i) args[n++] = argv[i];
            \\    args[n] = NULL;
            \\    execv(args[0], args);
            \\    return 1;
            \\}
        });
        const wrapper = try std.fs.path.join(a, &.{ root, "cc" });
        const made = try temp.run(a, io, .{ .argv = &.{ cc, "wrapper.c", "-o", wrapper }, .cwd = .{ .dir = tmp.dir } });
        try std.testing.expect(made.term.success());
        try tmp.dir.writeFile(io, .{ .sub_path = "clock.h", .data = "#define CLOCK __TIME__\n" });
        try tmp.dir.writeFile(io, .{ .sub_path = "clock.c", .data =
            \\#ifndef CLOCK
            \\#define CLOCK "fallback"
            \\#endif
            \\const char stamp[] = "kova-now=" CLOCK;
        });
        var build: BuildDir = .{ .path = root };
        var objs: Objects = .init(a, io, &env, &build);
        try std.testing.expect(objs.cache != null);
        const source: Source = .{ .dir = root, .path = "clock.c" };
        const first = try expectBuilt(objs.object(a, io, &.{wrapper}, source));
        try io.sleep(.fromSeconds(1), .awake);
        const alias = try std.fs.path.join(a, &.{ root, "gcc" });
        try tmp.dir.symLink(io, "cc", "gcc", .{});
        const second = try expectBuilt(objs.object(a, io, &.{wrapper}, source));
        const linked = try expectBuilt(objs.object(a, io, &.{alias}, source));
        try std.testing.expectEqual(null, linked.entry);
        var stamps: [2][]const u8 = undefined;
        for ([_][]const u8{ first.path, second.path }, &stamps) |path, *stamp| {
            const contents = try Io.Dir.cwd().readFileAlloc(io, path, a, .unlimited);
            const prefix = "kova-now=";
            const start = (std.mem.indexOf(u8, contents, prefix) orelse return error.TestUnexpectedResult) + prefix.len;
            stamp.* = std.mem.sliceTo(contents[start..], 0);
            try std.testing.expect(stamp.len == 8 and stamp.*[2] == ':' and stamp.*[5] == ':');
        }
        try std.testing.expect(!std.mem.eql(u8, stamps[0], stamps[1]));
        try std.testing.expectEqual(null, first.entry);
        try std.testing.expectEqual(null, second.entry);
        try std.testing.expect(!second.cached);
    }

    test "identical checkouts share C, assembly and generated side objects" {
        if (!include_trace.supported) return error.SkipZigTest;
        const io = std.testing.io;
        var lifetime: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer lifetime.deinit();
        const a = lifetime.allocator();
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(io, ".", a);
        var env: std.process.Environ.Map = .init(a);
        try env.put("XDG_CACHE_HOME", try std.fs.path.join(a, &.{ root, "cache" }));
        const side = "#include \"side.include/vendor/value.h\"\nint side(void) { return VALUE; }\n";
        for ([_][]const u8{ "cc", "clang" }) |cc| {
            if (!trustedDriver(io, &env, cc)) continue;
            var first: [6]BuiltObject = undefined;
            for ([_][]const u8{ "one", "two" }, 0..) |checkout, i| {
                const top = try std.fs.path.join(a, &.{ root, cc, checkout });
                const pkg = try std.fs.path.join(a, &.{ top, "pkg" });
                var build: BuildDir = .{ .path = try std.fs.path.join(a, &.{ top, "build" }) };
                const cwd = Io.Dir.cwd();
                try cwd.createDirPath(io, try std.fs.path.join(a, &.{ pkg, "vendor" }));
                try cwd.createDirPath(io, build.path);
                const alias = try std.fs.path.join(a, &.{ root, cc, "pwd-alias" });
                if (i == 0) try cwd.symLink(io, pkg, alias, .{ .is_directory = true });
                try env.put("PWD", alias);
                var dir = try cwd.openDir(io, pkg, .{});
                defer dir.close(io);
                try dir.writeFile(io, .{ .sub_path = "vendor/value.h", .data = "#define VALUE 42\n" });
                const old_root = try std.fs.path.join(a, &.{ root, cc, "one", "pkg" });
                try dir.writeFile(io, .{ .sub_path = "value.c", .data = try std.fmt.allocPrint(a, "#include <value.h>\nint value(int x) {{ return VALUE / x; }}\nconst char *file(void) {{ return __FILE__; }}\n#line 27 \"logical.c\"\nconst char *logical(void) {{ return __FILE__; }}\n#line 24 \"{s}/absolute.c\"\nconst char *absolute(void) {{ return __FILE__; }}\n", .{old_root}) });
                for ([_][]const u8{ "asm.S", "asm.s" }) |name|
                    try dir.writeFile(io, .{ .sub_path = name, .data = ".text\n.globl assembly\nassembly: ret\n" });
                try cwd.symLink(io, pkg, try std.fs.path.join(a, &.{ build.path, "side.include" }), .{ .is_directory = true });
                try cwd.writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ build.path, "side.c" }), .data = side });
                var cache = Objects.init(a, io, &env, &build);
                const argv: []const []const u8 = &.{ cc, "-g", "-Ivendor" };
                const sources: []const Source = &.{
                    .{ .dir = pkg, .path = "value.c" },
                    .{ .dir = pkg, .path = "asm.S" },
                    .{ .dir = pkg, .path = "asm.s" },
                    .{ .dir = pkg, .path = "value.c", .shown = "dep@1.0.0", .flags = &.{"-Idep@1.0.0/vendor"} },
                    .{ .dir = build.path, .path = "side.c", .text = side },
                    .{ .dir = pkg, .path = "value.c", .flags = &.{"-fsanitize=address,undefined"} },
                };
                for (sources, &first) |source, *original| {
                    const object = try expectBuilt(cache.object(a, io, argv, source));
                    if (i == 0) {
                        try std.testing.expect(!object.cached);
                        original.* = object;
                    } else {
                        if (!object.cached) std.debug.print("{s}: did not reuse {s}\n", .{ cc, source.path });
                        try std.testing.expect(object.cached);
                        try std.testing.expectEqualStrings(original.entry.?, object.entry.?);
                        for (object.read) |path| try std.testing.expect(std.mem.indexOf(u8, path, "/one/") == null);
                        // A cold compilation in the other checkout yields identical bytes.
                        var loose: Objects = .{ .env = &env, .cache = null, .build = &build };
                        const cold = try expectBuilt(loose.object(a, io, argv, source));
                        const before = try cwd.readFileAlloc(io, object.path, a, .unlimited);
                        const after = try cwd.readFileAlloc(io, cold.path, a, .unlimited);
                        try std.testing.expectEqualSlices(u8, before, after);
                    }
                }
                // Volatile file mtimes aren't bytes.
                try dir.writeFile(io, .{ .sub_path = "stamp.c", .data = "const char *stamp(void) { return __TIMESTAMP__; }\n" });
                const stamp: Source = .{ .dir = pkg, .path = "stamp.c" };
                try std.testing.expectEqual(null, (try expectBuilt(cache.object(a, io, argv, stamp))).entry);
                try std.testing.expect(!(try expectBuilt(cache.object(a, io, argv, stamp))).cached);
                if (i == 0) {
                    // Token pasting in a system header, even with warnings suppressed,
                    // is only visible to the private preprocessor.
                    try dir.writeFile(io, .{ .sub_path = "clock.h", .data =
                        \\#pragma GCC system_header
                        \\#pragma GCC diagnostic ignored "-Wdate-time"
                        \\#define PASTE(a,b) a ## b
                        \\const char *clock_value(void) { return PASTE(__TI,ME__); }
                    });
                    try dir.writeFile(io, .{ .sub_path = "clock.c", .data = "#include \"clock.h\"\n" });
                    const clock: Source = .{ .dir = pkg, .path = "clock.c" };
                    for ([_][]const u8{ "-Werror", "-w" }) |flag| {
                        const clock_args: []const []const u8 = &.{ cc, flag };
                        for (0..2) |_| {
                            const result = try expectBuilt(cache.object(a, io, clock_args, clock));
                            try std.testing.expect(!result.cached);
                            try std.testing.expectEqual(null, result.entry);
                        }
                    }
                    try cwd.deleteTree(io, top);
                } else {
                    try dir.writeFile(io, .{ .sub_path = "vendor/value.h", .data = "#define VALUE 0\n" });
                    try std.testing.expect(!(try expectBuilt(cache.object(a, io, argv, sources[0]))).cached);
                }
            }
        }
    }
};

// The object cache where nothing traces what a compile reads: macOS, where no tracer follows
// the system C compiler (src/design/build.md, Machine caches). The key is the preprocessed
// text, with the command and the compiler's identity. A miss compiles the source as usual,
// then preprocesses it again, and keeps the object only if the text is the one keyed, the
// files read keep their stamps and the compile read those files: the compile's preprocessor
// then read what the key holds. A hit costs one preprocessor run.
//
// What a compile reads outside its preprocessor leaves a source uncached: a precompiled
// header an `-include` finds (`precompiled`), whose declarations the text lacks; and an
// assembly statement whose strings could be `.incbin` or `.include` (`asmReadsNone`).
const objects_text = struct {
    /// Where objects are keyed by their preprocessed text: macOS. Linux traces the compile
    /// instead (`host/c_include_trace.zig`), whose hit runs no process at all.
    pub const enabled = host.target.os == .macos;

    /// The compiler's identity for each compile command a batch runs, by its flags (`identity`).
    pub const Identities = struct {
        mutex: Io.Mutex = .init,
        by_command: std.StringHashMapUnmanaged(?[32]u8) = .empty,
    };

    /// The object of `s`, compiled by `words` (`objects.sourceWords`) in `cwd`, from the cache or
    /// into it, or the compiler's errors; null where this cache doesn't apply or the preprocessor
    /// fails, so the caller compiles the source as usual and reports its errors.
    pub fn object(o: *Objects, a: Allocator, io: Io, words: []const []const u8, s: Source, cwd: []const u8) !?Object {
        const cache = o.cache orelse return null;
        if (!eligible(io, o.env, words, s.path)) return null;
        // `sourceWords` ends with `-c` and the input.
        const flags = words[0 .. words.len - 2];
        const input = words[words.len - 1];
        const dir = try Io.Dir.cwd().openDir(io, cwd, .{});
        defer dir.close(io);
        if (precompiled(io, dir, flags)) return null;
        const out = try o.build.objectPath(a);
        const text_path = try std.mem.concat(a, u8, &.{ out, ".i" });
        defer Io.Dir.cwd().deleteFile(io, text_path) catch {};
        const depfile = try std.mem.concat(a, u8, &.{ out, ".d" });
        const text = (try preprocess(a, io, dir, flags, input, &.{ "-MD", "-MF", depfile }, text_path)) orelse return null;
        if (!asmReadsNone(text)) return null;
        const id = (try identity(o, a, io, flags)) orelse return null;
        var h: std.crypto.hash.Blake3 = .init(.{});
        h.update("\x00object-text-v2\x00");
        // `eligible`: `words[0]` is Apple's driver, run alone.
        c_tools.command(io, o.env, &h, words, 1);
        h.update(&id);
        h.update(text);
        var key: [16]u8 = undefined;
        h.final(&key);
        const name = try std.fmt.allocPrint(a, "{x}.o", .{&key});
        const all = try readList(a, io, cwd, depfile, text_path);
        const read = try sourceInputs(a, cwd, s, all);
        const cache_dir = Io.Dir.cwd().openDir(io, cache, .{}) catch return null;
        defer cache_dir.close(io);
        {
            const gate = cache_dir.openFile(io, ".", .{ .lock = .shared }) catch return null;
            defer gate.close(io);
            if (c_cache.pin(io, cache_dir, name, out)) return .{ .built = .{ .path = out, .cached = true, .read = read, .entry = name } };
        }
        o.missed.store(true, .monotonic);
        const before = stamps(io, all);
        const compiled = try std.mem.concat(a, u8, &.{ out, ".cd" });
        defer Io.Dir.cwd().deleteFile(io, compiled) catch {};
        const made = try temp.run(a, io, .{ .argv = try std.mem.concat(a, []const u8, &.{ words, &.{ "-o", out, "-MD", "-MF", compiled } }), .cwd = .{ .dir = dir } });
        if (!made.term.success()) return .{ .failed = try std.mem.concat(a, u8, &.{ made.stdout, made.stderr }) };
        // A file changed while the source compiled gives other text now, or, changed and
        // changed back, another ctime; one made where the compile found it and removed again
        // is among the files the compile read: the object isn't kept.
        const again = try preprocess(a, io, dir, flags, input, &.{}, text_path);
        const same = if (again) |t| std.mem.eql(u8, t, text) and !precompiled(io, dir, flags) and
            std.mem.eql(u8, &stamps(io, all), &before) and sameFiles(all, try readList(a, io, cwd, compiled, out)) else false;
        const kept = if (same) keep(a, io, cache_dir, out, name) catch null else null;
        return .{ .built = .{ .path = out, .cached = false, .read = read, .entry = kept } };
    }

    fn sameFiles(x: []const []const u8, y: []const []const u8) bool {
        if (x.len != y.len) return false;
        for (x, y) |p, q| if (!std.mem.eql(u8, p, q)) return false;
        return true;
    }

    /// The preprocessed text of `input`, written to `path` too; null where the preprocessor fails.
    fn preprocess(a: Allocator, io: Io, dir: Io.Dir, flags: []const []const u8, input: []const u8, extra: []const []const u8, path: []const u8) !?[]const u8 {
        const r = try temp.run(a, io, .{ .argv = try std.mem.concat(a, []const u8, &.{ flags, &.{"-E"}, extra, &.{ "-o", path, input } }), .cwd = .{ .dir = dir } });
        if (!r.term.success()) return null;
        return try Io.Dir.cwd().readFileAlloc(io, path, a, .unlimited);
    }

    /// Whether an `-include` among `flags` would load a precompiled header: Clang's driver
    /// takes `<header>.pch` or `<header>.gch` beside the path given, from the working directory,
    /// and the preprocessed text then has the header's macros but not its declarations.
    fn precompiled(io: Io, dir: Io.Dir, flags: []const []const u8) bool {
        for (flags, 0..) |flag, i| {
            const header = if (std.mem.eql(u8, flag, "-include") and i + 1 < flags.len)
                flags[i + 1]
            else
                std.mem.cutPrefix(u8, flag, "--include=") orelse continue;
            for ([_][]const u8{ ".pch", ".gch" }) |extension| {
                var buf: [Io.Dir.max_path_bytes]u8 = undefined;
                const path = std.fmt.bufPrint(&buf, "{s}{s}", .{ header, extension }) catch return true;
                dir.access(io, path, .{}) catch continue;
                return true;
            }
        }
        return false;
    }

    /// The stamps of the files the preprocessor read (`c_tools.identity`): a write to one, even
    /// one that restores its bytes, changes its ctime.
    fn stamps(io: Io, paths: []const []const u8) [32]u8 {
        var h: std.crypto.hash.Blake3 = .init(.{});
        for (paths) |p| h.update(if (c_tools.identity(io, &h, p)) "\x01" else "\x00");
        var out: [32]u8 = undefined;
        h.final(&out);
        return out;
    }

    /// Copies `out` into the cache as `name`, whole or not at all.
    fn keep(a: Allocator, io: Io, dir: Io.Dir, out: []const u8, name: []const u8) ![]const u8 {
        const gate = try dir.openFile(io, ".", .{ .lock = .shared });
        defer gate.close(io);
        const tmp = try std.mem.concat(a, u8, &.{ "tmp-", try closure.token(a, io), ".o" });
        try Io.Dir.cwd().copyFile(out, dir, tmp, io, .{ .replace = false });
        errdefer dir.deleteFile(io, tmp) catch {};
        try dir.rename(tmp, dir, name, io);
        return name;
    }

    /// The files the preprocessor read, by `sourcePath`; a source kova writes is no file
    /// of the package, so it isn't one of them.
    fn sourceInputs(a: Allocator, cwd: []const u8, s: Source, all: []const []const u8) ![]const []const u8 {
        const generated = if (s.text != null) try std.fs.path.join(a, &.{ cwd, s.path }) else null;
        var read: std.ArrayList([]const u8) = .empty;
        for (all) |p| {
            if (generated) |g| if (std.mem.eql(u8, p, g)) continue;
            try read.append(a, try sourcePath(a, cwd, s, p));
        }
        return read.items;
    }

    /// The compiler's identity under `flags` (the words before the input): the driver's plan for
    /// a C compile with them (`-###`: the compiler's version, the program that compiles, its every
    /// flag, the SDK and its version), and that program's inode, size and times, which change
    /// with an update in place. Null where the plan names no compiler to stat. Run once per
    /// command a batch compiles with.
    fn identity(o: *Objects, a: Allocator, io: Io, flags: []const []const u8) !?[32]u8 {
        const command = try std.mem.join(a, "\x00", flags);
        o.identities.mutex.lockUncancelable(io);
        defer o.identities.mutex.unlock(io);
        if (o.identities.by_command.get(command)) |id| return id;
        const id = try plan(a, io, flags);
        try o.identities.by_command.put(a, command, id);
        return id;
    }

    fn plan(a: Allocator, io: Io, flags: []const []const u8) !?[32]u8 {
        // From `/`, of standard input, so the plan is the same for every source and package.
        const r = temp.run(a, io, .{ .argv = try std.mem.concat(a, []const u8, &.{ flags, &.{ "-x", "c", "-c", "-", "-o", "kova.o", "-###" } }), .cwd = .{ .path = "/" } }) catch |err| switch (err) {
            error.OutOfMemory, error.Interrupted => |e| return e,
            else => return null,
        };
        if (!r.term.success()) return null;
        var lines = std.mem.splitScalar(u8, r.stderr, '\n');
        const program = while (lines.next()) |line| {
            if (std.mem.indexOf(u8, line, "\"-cc1\"") == null) continue;
            const start = (std.mem.indexOfScalar(u8, line, '"') orelse return null) + 1;
            const end = std.mem.indexOfScalarPos(u8, line, start, '"') orelse return null;
            break line[start..end];
        } else return null;
        var h: std.crypto.hash.Blake3 = .init(.{});
        h.update(r.stderr);
        if (!c_tools.identity(io, &h, program)) return null;
        var id: [32]u8 = undefined;
        h.final(&id);
        return id;
    }

    /// A C source, compiled by Apple's own driver, with flags the cache accepts, without debug
    /// information (which would hold the working directory, which the key leaves out), and no
    /// library forced into the compiler.
    fn eligible(io: Io, env: *const std.process.Environ.Map, words: []const []const u8, path: []const u8) bool {
        if (!std.mem.eql(u8, std.fs.path.extension(path), ".c")) return false;
        if (!probeable(env, words, path)) return false;
        for (words[1..]) |w| {
            if (std.mem.startsWith(u8, w, "-g")) return false;
            // The plan (`plan`) is made from `/`, where a relative SDK is another.
            if (std.mem.cutPrefix(u8, w, "--sysroot=")) |root| if (!std.fs.path.isAbsolute(root)) return false;
        }
        for ([_][]const u8{ "DYLD_INSERT_LIBRARIES", "DYLD_LIBRARY_PATH", "DYLD_FRAMEWORK_PATH" }) |key| {
            if (env.get(key)) |value| if (value.len != 0) return false;
        }
        var lookup: [Io.Dir.max_path_bytes]u8 = undefined;
        const exe = c_tools.findProgram(io, env, words[0], &lookup) orelse return false;
        var real_buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const real = real_buf[0 .. Io.Dir.cwd().realPathFile(io, exe, &real_buf) catch return false];
        // On the sealed system volume: Apple's drivers, which run the selected Xcode's Clang.
        for ([_][]const u8{ "/usr/bin/cc", "/usr/bin/clang", "/usr/bin/gcc" }) |system| if (std.mem.eql(u8, real, system)) return true;
        return false;
    }

    /// Whether `text`, a preprocessor's output, has no assembly that could read a file: each
    /// assembly statement and label (`asm`, `__asm`, `__asm__`, `_asm`) has no string literal but
    /// a symbol's characters, which can't name a file to the assembler, however its strings join
    /// (`".inc" "bin \"f\""` is `.incbin`) or its macros splice them. Apple's headers give labels
    /// such as `__asm("_" "fopen" "$DARWIN_EXTSN")`. The scan reads the text token by token as
    /// Clang does, or refuses it where they could differ (`tokenEnd`); the text is Clang's own
    /// spelling of the tokens, with trigraphs and line splices gone and no comments.
    pub fn asmReadsNone(text: []const u8) bool {
        var i: usize = 0;
        while (i < text.len) {
            const start = i;
            i = tokenEnd(text, i) orelse return false;
            if (oneOf(text[start..i], &.{ "asm", "__asm", "__asm__", "_asm" })) i = asmEnd(text, i) orelse return false;
        }
        return true;
    }

    /// Past an `asm` keyword at `start`: its qualifiers, then its parenthesized operands, where
    /// every string literal holds a symbol's characters alone. Null where that isn't so.
    fn asmEnd(text: []const u8, start: usize) ?usize {
        var i = start;
        while (i < text.len and text[i] != '(') {
            const word = i;
            i = tokenEnd(text, i) orelse return null;
            if (std.ascii.isWhitespace(text[word])) continue;
            if (!oneOf(text[word..i], &.{ "volatile", "__volatile", "__volatile__", "goto", "inline", "__inline", "__inline__" })) return null;
        }
        var depth: usize = 0;
        while (i < text.len) {
            const token = i;
            i = tokenEnd(text, i) orelse return null;
            switch (text[token]) {
                '(' => depth += 1,
                ')' => {
                    depth -= 1;
                    if (depth == 0) return i;
                },
                '"' => for (text[token + 1 .. i - 1]) |c| if (!identifier(c) and c != '.') return null,
                else => {},
            }
        }
        return null;
    }

    /// Past the token at `start`: an identifier, a preprocessing number, a string or character
    /// literal, or else one byte (whitespace, punctuation, a byte past ASCII, which Clang reads
    /// within a longer identifier or alone, never joining two of the scan's). Null where Clang
    /// could read the text otherwise: a raw string literal, a literal that doesn't end on its line, or a number that a
    /// `'` continues, a C23 digit separator (`1'0`) in one language mode and a character
    /// literal's start in another, which could hide what follows in a literal.
    fn tokenEnd(text: []const u8, start: usize) ?usize {
        const c = text[start];
        var i = start + 1;
        if (identifierStart(c)) {
            while (i < text.len and identifier(text[i])) i += 1;
            // A raw string literal (GNU C's too) ends only at `)delimiter"`, not at a quote.
            if (i < text.len and text[i] == '"' and oneOf(text[start..i], &.{ "R", "LR", "uR", "UR", "u8R" })) return null;
        } else if (std.ascii.isDigit(c)) {
            while (i < text.len) : (i += 1) {
                const d = text[i];
                if (d == '\'') return null;
                if ((d == '+' or d == '-') and std.mem.indexOfScalar(u8, "eEpP", text[i - 1]) != null) continue;
                if (!identifier(d) and d != '.') break;
            }
        } else if (c == '"' or c == '\'') {
            while (true) : (i += 1) {
                if (i >= text.len) return null;
                switch (text[i]) {
                    '\\' => i += 1,
                    '\n', '\r' => return null,
                    else => if (text[i] == c) return i + 1,
                }
            }
        }
        return i;
    }

    fn identifierStart(c: u8) bool {
        return std.ascii.isAlphabetic(c) or c == '_' or c == '$';
    }

    fn identifier(c: u8) bool {
        return std.ascii.isAlphanumeric(c) or c == '_' or c == '$';
    }

    // Analysed off macOS too, where `enabled` leaves it unreached.
    test {
        _ = &object;
    }

    test asmReadsNone {
        // What Apple's headers give: line markers, pragmas, asm labels; and text that is a
        // directive's only once compiled, which is no longer done.
        try std.testing.expect(asmReadsNone(
            \\# 1 "a.c"
            \\# 1 "/SDK/usr/include/stdio.h" 1 3 4
            \\#pragma clang assume_nonnull begin
            \\  #pragma clang diagnostic push
            \\FILE *fopen(const char * restrict, const char * restrict) __asm("_" "fopen" "$DARWIN_EXTSN");
            \\int x = sizeof("a \"#include\" (");
            \\char c = '(', d = '"', e = u8'a', *f = "???";
            \\double g = 1e+5 + 0x1p-3 + .5f, h = g > 0 ? g : -g;
            \\int i = 7 % 3;
            \\void f(void) { __asm__ volatile ("nop"); }
            \\#pragma clang assume_nonnull end
            \\ %: include "secret.h"
            \\_Pragma("GCC dependency \"f\"") int y;
            \\char *s = "??/";
            \\int caf\xc3\xa9 = 1;
            \\
        ));
        for ([_][]const u8{
            // The assembler reads a file, however the strings join.
            "asm(\".inc\" \"bin \\\"data.bin\\\"\");\n",
            "void f(void) { __asm__ __volatile__(\".include \\\"x.s\\\"\"); }\n",
            "asm(\".incbin\\x22f\\x22\");\n",
            "_asm(\".incbin \\\"f\\\"\");\n",
            "asm unexpected(\"nop\");\n",
            "asm\xc3\xa9(\"nop\");\n",
            "asm(\"nop\"\n",
            "int x = \"unterminated;\n",
            "int x = \"ended by \r\";\n",
            // A raw string ends at `)"`, where the scan would see another string start.
            "const char *s = R\"(\" )\"; __asm__(\".incbin \\\"f\\\"\"); const char *t = \"\";\n",
            // A C23 digit separator, which would hide the asm in a character literal.
            "int a = 1'0; asm(\".incbin \\\"f\\\"\"); int b = 2'0;\n",
            "int a = 0x1e+e'0; asm(\".incbin \\\"f\\\"\"); int b = 2'0;\n",
            "asm(\"nop\" :: \"i\"(1'0)); asm(\".incbin \\\"f\\\"\"); int z = 1'0;\n",
        }) |text| {
            if (asmReadsNone(text)) {
                std.debug.print("accepted: {s}\n", .{text});
                return error.TestUnexpectedResult;
            }
        }
    }

    // Found again by its text; compiled again once a header changes it, a newly made earlier
    // candidate among them; never kept where its assembly could read a file or an `-include`
    // finds a precompiled header; and a directive a macro spells is no directive, cached or not.
    test "an object keyed by its preprocessed text" {
        if (!enabled) return error.SkipZigTest;
        const io = std.testing.io;
        var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(io, ".", a);
        var env: std.process.Environ.Map = .init(a);
        try env.put("XDG_CACHE_HOME", try std.fs.path.join(a, &.{ root, "cache" }));
        if (!eligible(io, &env, &.{ "cc", "-c", "a.c" }, "a.c")) return error.SkipZigTest;
        try tmp.dir.createDirPath(io, "pkg/inc");
        try tmp.dir.createDirPath(io, "build");
        try tmp.dir.writeFile(io, .{ .sub_path = "pkg/a.h", .data = "#define A 1\n" });
        try tmp.dir.writeFile(io, .{ .sub_path = "pkg/a.c", .data = "#include <a.h>\n#include <stdio.h>\nint a(void) { return A; }\n" });
        try tmp.dir.writeFile(io, .{ .sub_path = "pkg/data.bin", .data = "abcd" });
        try tmp.dir.writeFile(io, .{ .sub_path = "pkg/b.c", .data = "asm(\".inc\" \"bin \\\"data.bin\\\"\");\n" });
        try tmp.dir.writeFile(io, .{ .sub_path = "pkg/c.c", .data = "int a = 1'0; asm(\".incbin \\\"data.bin\\\"\"); int b = 2'0;\n" });
        try tmp.dir.writeFile(io, .{ .sub_path = "pkg/secret.h", .data = "int secret = 1;\n" });
        try tmp.dir.writeFile(io, .{ .sub_path = "pkg/d.c", .data = "#define H %: include \"secret.h\"\nH\nint d;\n" });
        try tmp.dir.writeFile(io, .{ .sub_path = "pkg/e.c", .data = "#define H ??=include \"secret.h\"\nH\nint e;\n" });
        try tmp.dir.writeFile(io, .{ .sub_path = "pkg/p.h", .data = "static int p = 1;\n" });
        try tmp.dir.writeFile(io, .{ .sub_path = "pkg/p.c", .data = "int q(void) { return p; }\n" });
        const pkg = try std.fs.path.join(a, &.{ root, "pkg" });
        // Its declaration `p` is in no preprocessed text.
        const pch = try temp.run(a, io, .{ .argv = &.{ "cc", "-x", "c-header", "p.h", "-o", "p.h.pch" }, .cwd = .{ .path = pkg } });
        try std.testing.expect(pch.term.success());
        var build: BuildDir = .{ .path = try std.fs.path.join(a, &.{ root, "build" }) };
        var objs: Objects = .init(a, io, &env, &build);
        // `inc` is searched before `-I.`, which `sourceWords` adds last.
        const argv: []const []const u8 = &.{ "cc", "-O0", "-Iinc" };
        const s: Source = .{ .dir = pkg, .path = "a.c" };
        const first = (try objs.object(a, io, argv, s)).built;
        try std.testing.expect(!first.cached and first.entry != null);
        const second = (try objs.object(a, io, argv, s)).built;
        try std.testing.expect(second.cached);
        try std.testing.expectEqualStrings(first.entry.?, second.entry.?);
        const header = try std.fs.path.join(a, &.{ pkg, "a.h" });
        for (second.read) |r| (if (std.mem.eql(u8, r, header)) break) else return error.TestExpectedEqual;
        try tmp.dir.writeFile(io, .{ .sub_path = "pkg/inc/a.h", .data = "#define A 2\n" });
        const shadowed = (try objs.object(a, io, argv, s)).built;
        try std.testing.expect(!shadowed.cached);
        try std.testing.expect(!std.mem.eql(u8, first.entry.?, shadowed.entry.?));
        const Case = struct { path: []const u8, argv: []const []const u8, fails: bool };
        for ([_]Case{
            .{ .path = "b.c", .argv = argv, .fails = false },
            .{ .path = "c.c", .argv = &.{ "cc", "-std=gnu23" }, .fails = false },
            .{ .path = "p.c", .argv = &.{ "cc", "-include", "p.h" }, .fails = false },
            .{ .path = "d.c", .argv = argv, .fails = true },
            .{ .path = "e.c", .argv = &.{ "cc", "-std=c11" }, .fails = true },
        }) |case| for (0..2) |_| {
            switch (try objs.object(a, io, case.argv, .{ .dir = pkg, .path = case.path })) {
                .built => |b| try std.testing.expect(!case.fails and !b.cached and b.entry == null),
                .failed => |errors| if (!case.fails) {
                    std.debug.print("{s}: {s}\n", .{ case.path, errors });
                    return error.TestUnexpectedResult;
                },
            }
        };
    }
};
