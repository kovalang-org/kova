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
const Location = struct { src: *const @import("diag.zig").Source, at: u32 };
const Site = struct { name: []const u8, test_name: bool = false };
const Sites = std.AutoArrayHashMapUnmanaged(Location, Site);
pub const site_limit = 8;
pub const note_prefix = "note[threaded-io]: ";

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
        for (module.functions) |f| {
            if (!f.reached or f.generic) continue;
            if (f.c_call_mark == .thread_bound) {
                const site = f.c_mark_site.?;
                try sites.put(arena, .{ .src = site.src, .at = site.at }, .{ .name = site.name });
            }
            // A program can only make a separate simulated world through this
            // intrinsic. The runner's built-in simulated inputs start outside real I/O.
            if (f.runtime == .os and std.mem.eql(u8, f.name, "sim_new")) simulated = true;
        }
        if (sites.count() != 0) return .{ .threaded = sites };
        return if (simulated) .simulated else .eligible;
    }

    pub fn runtimeBackend(e: Eligibility) @import("precompiled.zig").IoBackend {
        return if (e == .eligible) .auto else .threads;
    }

    /// Explain a threaded backend selection without adding a warning: threads are
    /// valid even in release builds.
    pub fn note(e: Eligibility, w: *std.Io.Writer) !void {
        if (e != .threaded) return;
        const sites = e.threaded;
        const shown = @min(sites.count(), site_limit);
        try w.writeAll(note_prefix ++ "This program uses one thread per I/O task because it can call these `#c(thread_bound)` functions. No change needed.\n");
        for (sites.keys()[0..shown], sites.values()[0..shown]) |loc, site| {
            const lc = loc.src.lineCol(loc.at);
            try w.print("  {s}:{d}:{d}: ", .{ loc.src.name, lc.line, lc.col });
            if (site.test_name) try w.print("test \"{s}\"", .{site.name}) else try w.print("`{s}`", .{site.name});
            if (loc.src.package) |pkg| try w.print(" in {s} `{s}`", .{ if (pkg.dep) "dependency" else "package", pkg.name });
            try w.writeByte('\n');
        }
        if (sites.count() > shown) try w.print("  and {d} more\n", .{sites.count() - shown});
    }
};
