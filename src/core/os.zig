//! Checked std::os declarations bind to C shims with scalar and address operands.
//! The shims only translate ABI arguments: status interpretation and owner
//! cleanup stay in the checked std bodies and the shared runtime.
const std = @import("std");
const G = @import("graph.zig");
const V = @import("values.zig");
const Name = @import("../image/image.zig").Name;
const runtime = @import("../image/symbols.zig").runtime;

const u8_lane = V.scalar(.u8).?;
const u16_lane = V.scalar(.u16).?;
const u32_lane = V.scalar(.u32).?;
const i64_lane = V.scalar(.i64).?;

pub const Binding = struct {
    symbol: Name,
    foreign: G.Shape,
    written_test: bool = false,
    /// The std declaration's lanes where its body passes them on differently.
    declared: ?[]const G.Ty = null,

    /// The lanes of the std declaration it serves.
    pub fn private(b: Binding) G.Shape {
        return .{ .params = b.declared orelse b.foreign.params[0 .. b.foreign.params.len - 1], .result = b.foreign.result };
    }
};

fn entry(comptime spelling: [:0]const u8, comptime params: []const G.Ty, comptime result: ?G.Ty) Binding {
    return .{ .symbol = runtime(spelling), .foreign = .{ .params = params ++ &[_]G.Ty{.ptr}, .result = result, .foreign = true } };
}

fn declaredAs(b: Binding, params: []const G.Ty) Binding {
    var result = b;
    result.declared = params;
    return result;
}

fn writtenTest(b: Binding) Binding {
    var result = b;
    result.written_test = true;
    return result;
}

pub fn lookup(spelling: []const u8) ?G.Runtime {
    const tag = std.meta.stringToEnum(G.Runtime, spelling) orelse return null;
    return if (binding(tag) != null) tag else null;
}

// Each row describes a normalized C prototype, excluding its trailing site.
// Pointers include checked mutable places, read-only descriptors, and hidden
// result destinations (env). The C call never sees a by-value Kova aggregate.
pub fn binding(tag: G.Runtime) ?Binding {
    return switch (tag) {
        .byte_rank => entry("kova_os_byte_rank", &.{u8_lane}, u8_lane),
        .child_detach => entry("kova_os_child_detach", &.{ .ptr, .ptr }, null),
        .child_drop => entry("kova_os_child_drop", &.{ .ptr, .ptr }, null),
        .child_pid => entry("kova_os_child_pid", &.{ .ptr, .ptr }, u32_lane),
        .child_signal => entry("kova_os_child_signal", &.{ .ptr, .ptr, G.status }, G.status),
        .child_wait => entry("kova_os_child_wait", &.{ .ptr, .ptr, .ptr, .ptr, .ptr }, G.status),
        .chmod => entry("kova_native_os_chmod", &.{ .ptr, u32_lane }, G.status),
        .clock => entry("kova_os_clock", &.{.ptr}, G.word),
        .close => entry("kova_os_close", &.{ .ptr, V.signed32 }, null),
        .column_prefix => entry("kova_os_column_prefix", &.{ .ptr, G.word, .ptr }, G.word),
        .cwd => entry("kova_os_cwd", &.{.ptr}, G.status),
        .deadline => entry("kova_os_deadline", &.{ .ptr, .ptr, G.word }, .ptr),
        .draft_drop => entry("kova_native_os_draft_drop", &.{ .ptr, V.signed32, V.signed32, .ptr }, null),
        .draft_finish => entry("kova_native_os_draft_finish", &.{ V.signed32, V.signed32, .ptr, .bool_, u32_lane, .ptr }, G.status),
        .draft_open => entry("kova_native_os_draft_open", &.{ .ptr, .bool_, u32_lane, .ptr, .ptr, .ptr }, V.signed32),
        .env => entry("kova_native_os_env_into", &.{ .ptr, .ptr }, null),
        .env_at => entry("kova_os_env_at", &.{ .ptr, G.word, .ptr, .ptr }, G.status),
        .open_entry => entry("kova_native_os_open_entry", &.{ .ptr, .ptr, V.signed32, .ptr, G.status }, V.signed32),
        .readdir_entry => entry("kova_native_os_readdir_entry", &.{ V.signed32, .ptr }, G.status),
        .edit_entry => entry("kova_native_os_edit_entry", &.{ V.signed32, .ptr, G.status }, G.status),
        .link_entry => entry("kova_native_os_link_entry", &.{ V.signed32, .ptr, V.signed32, .ptr }, G.status),
        .move_entry => entry("kova_native_os_move_entry", &.{ V.signed32, .ptr, V.signed32, .ptr, .bool_ }, G.status),
        .lock_entry => entry("kova_native_os_lock_entry", &.{ .ptr, .ptr, V.signed32, .ptr, .bool_, .bool_, .ptr }, G.status),
        .file_lock => entry("kova_native_os_file_lock", &.{ .ptr, .ptr, .ptr, u32_lane, .ptr }, G.status),
        .file_snapshot => entry("kova_os_file_snapshot", &.{ .ptr, V.signed32, .ptr, .ptr, .ptr, .ptr, .ptr, .ptr, .ptr, .ptr, .ptr }, G.status),
        .file_touch_atime => entry("kova_os_file_touch_atime", &.{ .ptr, V.signed32 }, G.status),
        .file_stat => entry("kova_os_file_stat", &.{ .ptr, .ptr, V.signed32, .ptr, .ptr, .ptr, .ptr, .ptr }, G.status),
        .file_unlock => entry("kova_os_file_unlock", &.{ .ptr, V.signed32 }, null),
        .file_write => entry("kova_native_os_file_write_ref", &.{ .ptr, .ptr, .ptr }, G.status),
        .fill_entropy => entry("kova_native_os_fill_entropy", &.{ .ptr, .ptr }, null),
        .grapheme_end => entry("kova_os_grapheme_end", &.{ .ptr, G.word }, G.word),
        .has_env => entry("kova_native_os_has_env", &.{.ptr}, .bool_),
        .is_tty => entry("kova_os_is_tty", &.{ .ptr, V.signed32 }, .bool_),
        .limited => entry("kova_os_limited", &.{.ptr}, .bool_),
        .map_zeroed => entry("kova_os_map_zeroed", &.{G.word}, .ptr),
        .mkdir => entry("kova_native_os_mkdir", &.{ .ptr, u32_lane }, G.status),
        .mkdtemp => entry("kova_os_mkdtemp", &.{.ptr}, G.status),
        .net_accept => entry("kova_os_net_accept", &.{ .ptr, .ptr, .ptr, .ptr }, G.status),
        .net_connect => entry("kova_native_os_net_connect", &.{ .ptr, .ptr, .ptr, .ptr }, G.status),
        .net_drop => entry("kova_os_net_drop", &.{ .ptr, G.status }, null),
        .net_http_idle => entry("kova_os_net_http_idle", &.{ .ptr, .bool_ }, null),
        .net_listen => entry("kova_native_os_net_listen", &.{ .ptr, .ptr, .ptr, .ptr }, G.status),
        .net_port => entry("kova_os_net_port", &.{.ptr}, u16_lane),
        .net_read => entry("kova_native_os_net_read", &.{ .ptr, .ptr, .ptr, .ptr }, i64_lane),
        .net_redirect_address => entry("kova_native_os_net_redirect_address", &.{.ptr}, .bool_),
        .net_stale => entry("kova_os_net_stale", &.{ .ptr, .ptr }, .bool_),
        .net_unwatch => entry("kova_os_net_unwatch", &.{.ptr}, null),
        .net_watch => entry("kova_os_net_watch", &.{ .ptr, .ptr, .ptr }, null),
        .net_write => entry("kova_native_os_net_write_ref", &.{ .ptr, .ptr, .ptr, .ptr }, G.status),
        .net_write_counted => entry("kova_native_os_net_write_counted_ref", &.{ .ptr, .ptr, .ptr, .ptr, .ptr }, G.status),
        .net_write_unanswered => entry("kova_native_os_net_write_unanswered_ref", &.{ .ptr, .ptr, .ptr, .ptr, .ptr }, G.status),
        .open => entry("kova_native_os_open", &.{ .ptr, .ptr, G.status, u32_lane, .ptr }, V.signed32),
        .process_executable => writtenTest(entry("kova_os_process_executable", &.{ .ptr, .ptr }, G.status)),
        .process_find => entry("kova_native_os_process_find_ref", &.{ .ptr, .ptr, .ptr, .ptr, .ptr }, G.status),
        .process_output => entry("kova_os_process_output", &.{ .ptr, .ptr, .ptr, .ptr, .ptr, .ptr, .ptr }, G.status),
        .process_pid => entry("kova_os_process_pid", &.{.ptr}, u32_lane),
        .process_pipe => entry("kova_os_process_pipe", &.{ .ptr, .ptr, .ptr }, G.status),
        .process_start => entry("kova_native_os_process_start_ref", &.{ .ptr, .ptr, .ptr, .ptr, .ptr, .bool_, .ptr, .bool_, G.status, V.signed32, .ptr, V.signed32, V.signed32, .ptr }, .ptr),
        .read => entry("kova_native_os_read", &.{ .ptr, .ptr, .ptr, .bool_, .ptr }, i64_lane),
        .read_all => entry("kova_os_read_all", &.{ .ptr, .ptr, G.status, G.word, .ptr }, G.status),
        .read_exact_at => entry("kova_native_os_read_exact_at", &.{ .ptr, .ptr, V.signed32, G.word, .ptr }, G.status),
        .readdir => entry("kova_native_os_readdir", &.{ .ptr, .ptr }, G.status),
        .readlink => entry("kova_native_os_readlink", &.{ .ptr, .ptr }, G.status),
        .realpath => entry("kova_native_os_realpath", &.{ .ptr, .ptr }, G.status),
        .remove => entry("kova_native_os_remove", &.{.ptr}, G.status),
        .remove_tree => entry("kova_native_os_remove_tree", &.{.ptr}, G.status),
        .rename => entry("kova_native_os_rename", &.{ .ptr, .ptr }, G.status),
        .same_file => entry("kova_native_os_same_file", &.{ .ptr, .ptr, .ptr }, G.status),
        .same_world => entry("kova_os_same_world", &.{ .ptr, .ptr }, null),
        .set_mtime => entry("kova_native_os_set_mtime", &.{ .ptr, i64_lane, u32_lane }, G.status),
        .set_size => entry("kova_os_set_size", &.{ .ptr, .ptr, .ptr, G.word }, G.status),
        .signal_last => entry("kova_os_signal_last", &.{}, G.status),
        .signal_number => entry("kova_os_signal_number", &.{G.status}, G.status),
        .sim_chmod => entry("kova_native_os_sim_chmod", &.{ .ptr, .ptr, u32_lane }, G.status),
        .sim_cwd => entry("kova_core_sim_cwd", &.{ .ptr, .ptr }, null),
        .sim_draft_finish => entry("kova_native_os_sim_draft_finish", &.{ .ptr, V.signed32, V.signed32, .ptr, .bool_ }, G.status),
        .sim_draft_open => entry("kova_native_os_sim_draft_open", &.{ .ptr, .ptr, .bool_, u32_lane, .ptr, .ptr }, V.signed32),
        .sim_drop => entry("kova_os_sim_drop", &.{.ptr}, null),
        .sim_env => entry("kova_native_os_sim_env_into", &.{ .ptr, .ptr, .ptr }, null),
        .sim_has_env => entry("kova_native_os_sim_has_env", &.{ .ptr, .ptr }, .bool_),
        .sim_mkdir => entry("kova_native_os_sim_mkdir", &.{ .ptr, .ptr, u32_lane }, G.status),
        .sim_mkdtemp => entry("kova_os_sim_mkdtemp", &.{ .ptr, .ptr }, G.status),
        .sim_new => entry("kova_os_sim_new", &.{G.word}, .ptr),
        .sim_open => entry("kova_native_os_sim_open", &.{ .ptr, .ptr, G.status, u32_lane }, V.signed32),
        .sim_printed => entry("kova_core_sim_printed", &.{ .ptr, .ptr, V.signed32 }, null),
        .sim_process_arg => entry("kova_os_sim_process_arg", &.{ .ptr, G.word, .ptr }, .bool_),
        .sim_read_all => entry("kova_os_sim_read_all", &.{ .ptr, .ptr, V.signed32, G.word, .ptr }, G.status),
        .sim_readdir => entry("kova_native_os_sim_readdir", &.{ .ptr, .ptr, .ptr }, G.status),
        .sim_readlink => entry("kova_native_os_sim_readlink", &.{ .ptr, .ptr, .ptr }, G.status),
        .sim_realpath => entry("kova_native_os_sim_realpath", &.{ .ptr, .ptr, .ptr }, G.status),
        .sim_remove => entry("kova_native_os_sim_remove", &.{ .ptr, .ptr }, G.status),
        .sim_remove_tree => entry("kova_native_os_sim_remove_tree", &.{ .ptr, .ptr }, G.status),
        .sim_rename => entry("kova_native_os_sim_rename", &.{ .ptr, .ptr, .ptr }, G.status),
        .sim_same_file => entry("kova_native_os_sim_same_file", &.{ .ptr, .ptr, .ptr, .ptr }, G.status),
        .sim_set_env => entry("kova_native_os_sim_set_env", &.{ .ptr, .ptr, .ptr }, null),
        .sim_set_mtime => entry("kova_native_os_sim_set_mtime", &.{ .ptr, .ptr, i64_lane, u32_lane }, G.status),
        .sim_set_now => entry("kova_os_sim_set_now", &.{ .ptr, i64_lane, u32_lane }, null),
        .sim_set_parallelism => entry("kova_os_sim_set_parallelism", &.{ .ptr, G.word }, null),
        .sim_set_program => entry("kova_native_os_sim_set_program", &.{ .ptr, .ptr, .ptr, .ptr }, G.status),
        .sim_set_stdin => entry("kova_core_sim_set_stdin", &.{ .ptr, .ptr }, null),
        .sim_set_terminal => entry("kova_os_sim_set_terminal", &.{ .ptr, u16_lane, u16_lane }, null),
        .sim_signal => entry("kova_os_sim_signal", &.{ .ptr, G.status }, .bool_),
        .sim_stat => entry("kova_native_os_sim_stat", &.{ .ptr, .ptr, .bool_, .ptr, .ptr, .ptr, .ptr, .ptr }, G.status),
        .sim_symlink => entry("kova_native_os_sim_symlink", &.{ .ptr, .ptr, .ptr }, G.status),
        .sim_sync_dir => entry("kova_native_os_sim_sync_dir", &.{ .ptr, .ptr }, G.status),
        .sleep => entry("kova_os_sleep", &.{ .ptr, .ptr, G.word }, G.status),
        .stat => entry("kova_native_os_stat", &.{ .ptr, .bool_, .ptr, .ptr, .ptr, .ptr, .ptr }, G.status),
        .symlink => entry("kova_native_os_symlink", &.{ .ptr, .ptr }, G.status),
        // Its body passes the text, which it gets by address, as its bytes and count.
        .string_append => declaredAs(entry("kova_os_string_append", &.{ .ptr, .ptr, G.word }, null), &.{ .ptr, .ptr }),
        .string_keep_first => entry("kova_os_string_keep_first", &.{ .ptr, G.word }, null),
        .string_push => entry("kova_os_string_push", &.{ .ptr, G.status }, null),
        .string_reserve => entry("kova_os_string_reserve", &.{ .ptr, G.word }, null),
        .sync => entry("kova_os_sync", &.{V.signed32}, G.status),
        .sync_dir => entry("kova_native_os_sync_dir", &.{.ptr}, G.status),
        .teddy_build => entry("kova_os_teddy_build", &.{ .ptr, .ptr }, .bool_),
        .tty_close => entry("kova_os_tty_close", &.{ .ptr, V.signed32 }, null),
        .tty_open => entry("kova_os_tty_open", &.{ .ptr, .ptr }, G.status),
        .tty_put_back => entry("kova_os_tty_put_back", &.{ .ptr, V.signed32, .ptr }, null),
        .tty_raw => entry("kova_os_tty_raw", &.{ .ptr, .ptr, .ptr, .ptr }, G.status),
        .tty_read => entry("kova_native_os_tty_read", &.{ .ptr, .ptr, .ptr, .ptr }, i64_lane),
        .tty_read_line => entry("kova_os_tty_read_line", &.{ .ptr, .ptr, .ptr, .bool_, G.word, .ptr }, G.status),
        .tty_size => entry("kova_os_tty_size", &.{ .ptr, V.signed32, .ptr, .ptr }, G.status),
        .tty_write => entry("kova_native_os_tty_write_ref", &.{ .ptr, V.signed32, .ptr }, G.status),
        .unmap => entry("kova_os_unmap", &.{ .ptr, G.word }, null),
        .walk_drop => entry("kova_os_walk_drop", &.{.ptr}, null),
        .walk_next => entry("kova_os_walk_next", &.{ .ptr, .ptr, .ptr, .ptr, .ptr, .ptr }, G.status),
        .walk_open => entry("kova_native_os_walk_open", &.{ .ptr, .ptr, .ptr, .ptr }, G.status),
        .walk_skip => entry("kova_os_walk_skip", &.{.ptr}, null),
        .wall => entry("kova_os_wall", &.{ .ptr, .ptr }, u32_lane),
        .write_at => entry("kova_native_os_write_at_ref", &.{ .ptr, .ptr, .ptr, G.word, .ptr }, G.status),
        else => null,
    };
}

test "the runtime's words for a failure code are std::IoError's" {
    const c = @embedFile("runtime/core/text.h");
    const kova = @embedFile("std/io.kova");
    var buf: [100]u8 = undefined;
    const table = c[std.mem.indexOf(u8, c, "kova_failure_text(uint8_t code)").?..];
    var rows = std.mem.tokenizeScalar(u8, table[0..std.mem.indexOf(u8, table, "};").?], '\n');
    var count: usize = 0;
    while (rows.next()) |row| {
        const line = std.mem.trim(u8, row, " ");
        if (!std.mem.startsWith(u8, line, "[")) continue;
        const close = std.mem.indexOfScalar(u8, line, ']').?;
        const words = line[std.mem.indexOfScalar(u8, line, '"').? + 1 .. std.mem.lastIndexOfScalar(u8, line, '"').?];
        // `IoError.of`'s variant for the code, then the words its `format` gives it.
        const of = std.mem.indexOf(u8, kova, try std.fmt.bufPrint(&buf, "\n        {s} => return IoError.", .{line[1..close]})) orelse return error.TestUnexpectedResult;
        const name_start = std.mem.indexOfPos(u8, kova, of, "IoError.").?;
        const name = kova[name_start..std.mem.indexOfScalarPos(u8, kova, name_start, '\n').?];
        const format = std.mem.indexOf(u8, kova, try std.fmt.bufPrint(&buf, "{s} =>", .{name})).?;
        const text = std.mem.indexOfPos(u8, kova, format, "text = ").?;
        try std.testing.expect(std.mem.startsWith(u8, kova[text + "text = ".len ..], try std.fmt.bufPrint(&buf, "\"{s}\"", .{words})));
        count += 1;
    }
    // A row for every code `IoError.of` names, `_`'s `Other` aside.
    const of_body = kova[std.mem.indexOf(u8, kova, "fn IoError.of(").?..];
    try std.testing.expectEqual(std.mem.count(u8, of_body[0..std.mem.indexOf(u8, of_body, "\n}").?], " => return IoError.") - 1, count);
    try std.testing.expect(std.mem.indexOf(u8, kova, "IoError.Other => text = \"the system call failed\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, table, "\"the system call failed\"") != null);
}
