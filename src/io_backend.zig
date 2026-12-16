//! Choose the runtime's real-I/O backend for a checked executable.
const std = @import("std");
const C = @import("checked.zig");
const Entry = @import("entry.zig").Entry;

/// The backend of a program for `target`: the epoll runtime is Linux's, on either architecture.
pub fn select(arena: std.mem.Allocator, module: C.Module, entry: Entry, target: @import("target.zig").Target) !Eligibility {
    return Eligibility.of(arena, module, entry, chooses(target) and !@import("build_options").force_threaded_io);
}

/// Whether a program for `target` has a backend chosen for it, and so a note when it is
/// threads: on Linux; elsewhere it is threads alone.
pub fn chooses(target: @import("target.zig").Target) bool {
    return target.os == .linux;
}

// Generic instances (and writable twins) share their declaration location.
pub const Location = struct { src: *const @import("diag.zig").Source, at: u32 };
const Site = struct { name: []const u8, test_name: bool = false };
const Sites = std.AutoArrayHashMapUnmanaged(Location, Site);
pub const site_limit = 8;
pub const note_prefix = "note[threaded-io]: ";

/// Why a runtime compiled per build has no epoll backend though `select` chose it: the symbol
/// the runtime's `os/linux/io_backend.h` leaves in its object for a C compiler, or flags of
/// its, it refuses.
pub const Refusal = enum {
    /// Neither Clang nor GCC 13 or later.
    compiler,
    /// A sanitizer or stack instrumentation the fiber switch can't run under.
    flags,

    /// The refusal among `symbols`, the runtime object's.
    pub fn of(symbols: []const @import("object_symbols.zig").Symbol) ?Refusal {
        for (symbols) |s| inline for (comptime std.enums.values(Refusal)) |r| {
            if (std.mem.eql(u8, s.name, "kova_io_refused_" ++ @tagName(r))) return r;
        };
        return null;
    }

    /// Once a build, as the threaded note: `cc` is `$CC`'s words, or the compiler kova chose.
    pub fn note(r: Refusal, w: *std.Io.Writer, cc: []const u8) !void {
        try w.writeAll(note_prefix ++ "This program uses one thread per I/O task because ");
        switch (r) {
            .compiler => try w.print("the C compiler `{s}` can't build the epoll runtime, which needs Clang or GCC 13 or later. Set `CC=clang` to use it.\n", .{cc}),
            .flags => try w.print("the epoll runtime can't run under the sanitizer or stack instrumentation `{s}` turns on. Leave it out of `$CC` to use it.\n", .{cc}),
        }
    }
};

pub const Eligibility = union(enum) {
    not_considered,
    eligible,
    simulated,
    threaded: Sites,

    /// Use the checker's conservative reach, including std and the selected tests.
    pub fn of(arena: std.mem.Allocator, module: C.Module, entry: Entry, candidate: bool) !Eligibility {
        if (!candidate or entry == .library) return .not_considered;
        var sites: Sites = .empty;
        if (entry == .tests) for (module.tests) |t| {
            if (t.c_call_mark != .thread_bound) continue;
            const site = t.c_mark_site.?;
            try sites.put(arena, .{ .src = site.src, .at = site.at }, .{ .name = site.name, .test_name = true });
        };
        var simulated = false;
        for ([_][]const C.Function{ module.libraryFunctions(), module.localFunctions() }) |run| for (run) |f| {
            if (!f.reached or f.generic) continue;
            if (f.pack_flags) |flags| {
                if (flags.simulated) simulated = true;
                if (flags.threaded and f.c_call_mark != .thread_bound) return .not_considered;
            }
            if (f.c_call_mark == .thread_bound) {
                const site = f.c_mark_site.?;
                try sites.put(arena, .{ .src = site.src, .at = site.at }, .{ .name = site.name });
            }
            // A program can only make a separate simulated world through this
            // intrinsic. The runner's built-in simulated inputs start outside real I/O.
            if (f.runtime == .os and std.mem.eql(u8, f.name, "sim_new")) simulated = true;
        };
        if (sites.count() != 0) return .{ .threaded = sites };
        return if (simulated) .simulated else .eligible;
    }

    pub fn runtimeBackend(e: Eligibility) @import("precompiled.zig").IoBackend {
        return if (e == .eligible) .auto else .threads;
    }

    pub fn noteSites(e: Eligibility) []const Location {
        if (e != .threaded) return &.{};
        const sites = e.threaded;
        return sites.keys()[0..@min(sites.count(), site_limit)];
    }

    pub fn note(e: Eligibility, w: *std.Io.Writer, package_names: []const ?[]const u8) !void {
        const locations = e.noteSites();
        std.debug.assert(locations.len == package_names.len);
        if (locations.len == 0) return;
        const sites = e.threaded;
        const shown = locations.len;
        try w.writeAll(note_prefix ++ "This program uses one thread per I/O task because it can call these `#c(thread_bound)` functions. No change needed.\n");
        for (locations, sites.values()[0..shown], package_names) |loc, site, package_name| {
            const lc = loc.src.lineCol(loc.at);
            try w.print("  {s}:{d}:{d}: ", .{ loc.src.name, lc.line, lc.col });
            if (site.test_name) try w.print("test \"{s}\"", .{site.name}) else try w.print("`{s}`", .{site.name});
            if (package_name) |name| try w.print(" in {s} `{s}`", .{ if (loc.src.inDependency()) "dependency" else "package", name });
            try w.writeByte('\n');
        }
        if (sites.count() > shown) try w.print("  and {d} more\n", .{sites.count() - shown});
    }
};
