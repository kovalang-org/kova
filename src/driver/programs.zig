//! Run one program or stage and publish the whole target's build outputs.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const C = @import("../checked.zig");
const package = @import("../package.zig");
const deps = @import("../deps.zig");
const core_route = @import("../core/route.zig");
const io_failure = @import("../io_failure.zig");
const target = @import("target.zig");
const grammar = @import("cli.zig");
const Found = @import("diagnose.zig").Found;
const compile = @import("fixes.zig").compile;
const NativeRuntime = @import("c_build.zig").NativeRuntime;
const StdTexts = @import("std_units.zig").StdTexts;
const Outputs = @import("build_outputs.zig").Outputs;
const native = @import("native_build.zig");

pub const Build = struct {
    io: Io,
    env: *std.process.Environ.Map,
    out: *Io.Writer,
    report: *Io.Writer,
    opts: grammar.Options,
    runtime: NativeRuntime,
    target: target.Target,
    std_texts: *const StdTexts,
    pack: ?*const @import("../std_pack.zig").Installed = null,
    llvm_ir: ?[]const u8,

    const Product = struct {
        name: []const u8,
        module: C.Module,
        library: bool,
        c: package.CBuild,
        packages: package.PackageRows,
        checks: bool,
    };

    fn check(p: Build, arena: Allocator, found: *Found, programs: package.Programs, allow_empty: bool, build: bool, reported_deps: *bool) !?struct { product: ?Product, empty: bool = false } {
        found.* = .{
            .pack = p.pack,
            .standalone = p.standalone(),
            .target = p.opts.buildTarget(),
            .programs = programs,
            .layout_scope = if (programs == .one)
                .{ .dir = try std.fmt.allocPrint(arena, "cmd/{s}", .{programs.one}) }
            else
                p.target.layout_scope,
            // Building the root product may also need the public modules for its C exports.
            .package_entry = if (programs != .none or p.target.layout_scope == null) .none else if (build) .public_modules else .root,
            .allow_empty = allow_empty,
            .program_tests = false,
            .link = if (p.runtime == .sanitized) .forced else if (build) .written else .automatic,
        };
        const result = try compile(arena, p.io, p.env, p.report, p.target.dir, if (p.opts.release) .report else .write, p.opts.release, found, true, p.opts.internals.items, p.std_texts, null);
        // Programs that need dependencies resolve the same package graph, so report it once.
        if (!reported_deps.* and found.dependencies.len != 0) {
            try deps.printOverrides(p.report, found.dependencies);
            reported_deps.* = true;
        }
        const checked = result orelse return null;
        const module = checked.module orelse return .{ .product = null, .empty = true };
        const name = if (programs == .one) programs.one else try p.rootName(arena, found);
        const library = programs == .none and module.main == null and native.hasProgramExports(module);
        return .{
            .product = if (module.main != null or (build and library)) .{ .name = name, .module = module, .library = library, .c = found.c, .packages = checked.packages, .checks = found.checks } else null,
        };
    }

    pub fn run(p: Build, arena: Allocator, build: bool) !u8 {
        const group = p.target.programs == .group;
        const package_wide = p.target.kind == .package and p.target.programs != .one;
        // A root run never needs to read `cmd/` unless it has no root program.
        const extra = if (package_wide and (build or group)) try p.commandNames(arena) else &.{};
        if (group) {
            if (extra.len == 0) {
                try p.report.writeAll("error: `cmd/` has no programs; put a program with `fn main` in `cmd/<name>/`\n");
                return 1;
            }
            if (!build) return p.chooseProgram(extra, "`cmd/` is a directory of programs");
        }
        const scope: package.Programs = if (p.target.programs == .one) p.target.programs else .none;
        var reported_deps = false;
        var found: Found = .{};
        defer found.dep_pins.deinit(p.io);
        const root = if (group) null else (try p.check(arena, &found, scope, extra.len != 0 or (package_wide and !build), build, &reported_deps)) orelse return 1;
        const primary = if (root) |r| r.product else null;
        if (primary == null and (!build or extra.len == 0)) {
            const input = p.opts.path orelse ".";
            if (p.standalone()) |stem| {
                const ShellArg = @import("test_replay.zig").Arg;
                try p.report.print("error: `{s}` has no `fn main`: add one to `{s}.kova`, or run its tests with `kova test {f}`\n", .{ input, stem, ShellArg{ .text = input } });
                return 1;
            }
            if (build) {
                try p.report.print("Kova library `{s}` is used through `[deps]`; nothing to build\n", .{try p.rootName(arena, &found)});
                return 0;
            }
            if (package_wide) {
                const choices = try p.commandNames(arena);
                if (choices.len != 0) return p.chooseProgram(choices, "the package's root module has no `fn main`");
            }
            if (root.?.empty) {
                try @import("package_io.zig").noFiles(p.report, p.target.dir, &.{ .arena = arena });
            } else if (found.name) |name| {
                try p.report.print("error: there is no `fn main` in `{s}`, the package's root module: a program starts at it, in a file directly in `src/` that isn't a test file; a package with no `main` is a library, whose tests `kova test` runs\n", .{name});
            } else try p.report.print("error: there is no `fn main` in `{s}`: a program starts at it, in a file that isn't a test file; a module with no `main` is a library, whose tests `kova test` runs\n", .{input});
            return 1;
        }
        var receipt: core_route.Receipt = .{};
        defer receipt.finish(arena, p.io, p.env) catch @panic("cannot write backend route report");
        if (!build) return p.image(arena, primary.?, null, &receipt);

        const own: []const []const u8 = if (primary) |product| if (product.library) &.{
            try std.fmt.allocPrint(arena, "lib{s}.a", .{product.name}),
            try std.fmt.allocPrint(arena, "lib{s}.{s}", .{ product.name, @import("../precompiled.zig").sharedSuffix(p.opts.buildTarget().os) }),
            try std.fmt.allocPrint(arena, "{s}.h", .{product.name}),
        } else &.{product.name} else &.{};
        if ((@as(usize, @intFromBool(primary != null)) + extra.len) > 1 and (p.llvm_ir != null or p.opts.spill_path != null)) {
            try p.report.writeAll("error: select a single program for this compiler report\n");
            return 2;
        }
        const files = try std.mem.concat(arena, []const u8, &.{ own, extra });
        var outputs = try Outputs.init(arena, p.io, p.target.dir, p.opts.out_dir, p.opts.buildTarget(), p.opts.release, p.opts.sanitize, files);
        defer outputs.deinit(p.io);
        if (primary) |product| {
            var view = outputs;
            view.files = outputs.files[0..own.len];
            const status = try p.image(arena, product, view, &receipt);
            if (status != 0) return status;
        }
        for (extra, own.len..) |name, i| {
            var scratch: std.heap.ArenaAllocator = .init(@import("../arena_backing.zig").allocator);
            defer scratch.deinit();
            const a = scratch.allocator();
            var command_found: Found = .{};
            defer command_found.dep_pins.deinit(p.io);
            const command = (try p.check(a, &command_found, .{ .one = name }, false, true, &reported_deps)) orelse return 1;
            var view = outputs;
            view.files = outputs.files[i..][0..1];
            // The emitted plan refers to the command's arena. Report it before freeing that arena.
            var cmd_receipt: core_route.Receipt = .{};
            defer cmd_receipt.finish(a, p.io, p.env) catch @panic("cannot write backend route report");
            const status = try p.image(a, command.product.?, view, &cmd_receipt);
            if (status != 0) return status;
        }
        const hashes = @import("../result_hashes.zig");
        if (hashes.active) |dump| if (dump.only) return 0;
        outputs.publish(p.io, p.report) catch |err| {
            receipt.built = false;
            return err;
        };
        try outputs.printPaths(p.out);
        return 0;
    }

    fn standalone(p: Build) ?[]const u8 {
        return if (p.target.kind == .standalone) p.target.kind.standalone else null;
    }

    fn rootName(p: Build, arena: Allocator, found: *const Found) ![]const u8 {
        return found.name orelse p.standalone() orelse std.fs.path.basename(try Io.Dir.cwd().realPathFileAlloc(p.io, p.target.dir, arena));
    }

    fn commandNames(p: Build, arena: Allocator) ![]const []const u8 {
        const dir = try @import("package_io.zig").openPackage(p.io, p.target.dir);
        defer dir.close(p.io);
        return io_failure.at(.{ .read_package = p.target.dir }, package.programNames(arena, p.io, dir));
    }

    fn chooseProgram(p: Build, names: []const []const u8, message: []const u8) !u8 {
        try p.report.print("error: {s}; use `kova run` with one of these paths in the package:\n", .{message});
        for (names) |name| try p.report.print("  cmd/{s}/\n", .{name});
        return 1;
    }

    fn image(p: Build, arena: Allocator, product: Product, outputs: ?Outputs, receipt: *core_route.Receipt) !u8 {
        const build = outputs != null;
        const system_link = !product.library and (p.runtime == .sanitized or native.usesProgramC(product.module, product.c) or (build and native.hasProgramExports(product.module)));
        if (p.opts.internal_symbols and (product.library or system_link)) {
            try p.report.writeAll("error: `--internal-symbols` requires a `build` executable written by the built-in linker; omit it for C libraries, programs linked through the system C driver and sanitizer builds\n");
            return 2;
        }
        if (p.opts.spill_path) |path| if (path.len == 0 or p.runtime != .plain or product.library or system_link or p.llvm_ir != null) {
            try p.report.writeAll("error: `--internal-spills=FILE` requires a path and a pure `build` program\n");
            return 2;
        };
        return core_route.image(arena, p.io, p.env, p.report, .{
            .action = if (build) .build else .run,
            .target = p.opts.buildTarget(),
            .input = p.target.dir,
            .llvm_ir = p.llvm_ir,
            .module = product.module,
            .packages = product.packages,
            .release = p.opts.release,
            // `kova test` keeps them: its request is another.
            .checks = !p.opts.release or product.checks,
            .runtime = p.runtime,
            .name = product.name,
            .library = if (product.library) product.c else null,
            .output = outputs,
            .symbols = build and (!p.opts.release or p.opts.internal_symbols),
            .spill_path = p.opts.spill_path,
            .args = p.opts.program_args,
            .report_fault = p.opts.report_run_fault,
            .c = product.c,
            .system_link = system_link,
        }, receipt);
    }
};
