//! Typed core graph. Values are lanes; private objects and source cells live in slots.
const std = @import("std");
const C = @import("../checked.zig");
const ValueTypeId = @import("../checked.zig").value_types.ValueTypeId;
const abi = @import("abi.zig");

/// Native access instrumentation: AddressSanitizer also moves exposed slots
/// into a poisoned frame and tracks their lifetimes; ThreadSanitizer records
/// accesses and frames on the native stack.
pub const Sanitizer = @import("../cflags.zig").Sanitizer;
pub const Value = enum(u32) { _ };
pub const Block = enum(u32) { entry, _ };
pub const Slot = enum(u32) { _ };
/// `untraced`: the call's own return address names this line in the PC table
/// (a drop's: where it runs, the scope end or reassignment), but later calls
/// without a line of their own don't take it.
/// `relayed`: as `untraced`, but the callee receives the caller's inherited
/// site, not this one (a `yield`'s call of its loop's pass): the line is the
/// PC table's alone, and the code is that of a call without a site.
pub const Site = struct {
    file: []const u8,
    line: u32,
    col: u32,
    inherited: bool = false,
    untraced: bool = false,
    relayed: bool = false,

    /// An ordinary call at this site records where the caller is suspended.
    pub fn recordsFrame(site: Site) bool {
        return site.passed() and !site.untraced and site.line != 0;
    }

    /// Whether a call at this site gives the callee this site as its inherited one.
    pub fn passed(site: Site) bool {
        return !site.inherited and !site.relayed;
    }
};
pub const Entry = enum(u32) { _ };
pub const Import = enum(u32) { _ };
pub const Witness = enum(u32) { _ };
pub const Callback = enum(u32) { _ };
pub const Outline = enum(u32) { _ };
pub const Closure = enum(u32) { _ };
/// Read-only bytes with the program's extent. Each text slot holds the
/// address of its bytes, which are NUL-terminated like a literal's.
pub const Static = struct {
    bytes: []const u8,
    alignment: u32,
    texts: []const Text = &.{},

    pub const Text = struct { offset: u32, bytes: []const u8 };
};
pub const Runtime = enum { slice_sum_u8, slice_sum_u16, slice_sum_u32, slice_sum_u64, slice_sum_usize, slice_sum_i8, slice_sum_i16, slice_sum_i32, slice_sum_i64, slice_sum_isize, slice_sum_f32, slice_sum_f64, vector_length, vector_sum_wide, libm_floor, libm_floorf, libm_ceil, libm_ceilf, libm_round, libm_roundf, libm_rint, libm_rintf, libm_trunc, libm_truncf, libm_fma, libm_fmaf, utf8_decode, utf8_count, utf8_first_invalid, bytes_equal, read_c_string, read_c_bytes, free, resize, resize_aligned, walk_stack_resize, memmove, memset, copy_run, string_append, string_push, string_reserve, string_keep_first, clone_string, compare_string, string_from_list, find_byte, find, find_last, text_put, text_lit_string, text_stderr, error_trace_step, error_trace_take, error_trace_stderr, error_trace_capture, debug_text, append_hex_byte, record_test_error, text_u64, text_i64, text_radix, text_pointer, text_bool, text_f64, text_float, text_fixed, text_exp, text_exp_int, text_columns, text_places, text_lit_int, text_swap_hex, text_pad, text_pad_columns, text_pad_zeros, text_plus, text_pretty, parse_f64, rem_f32, rem_f64, hash_seed, hash_bytes, next_id, stopped, stop_new, stop_on, stop_after, stop_requested, stop_request, stop_drop, os_real, print_write, sim_write, clock, wall, open, sim_open, read, read_all, sim_read_all, close, same_world, walk_open, walk_next, walk_skip, walk_drop, readlink, sim_readlink, has_env, sim_has_env, env, sim_env, env_at, file_write, mkdir, sim_mkdir, mkdtemp, sim_mkdtemp, remove, sim_remove, remove_tree, sim_remove_tree, symlink, sim_symlink, stat, sim_stat, rename, sim_rename, chmod, sim_chmod, set_mtime, sim_set_mtime, deadline, sim_new, sim_drop, sim_printed, sim_set_program, sim_set_env, sim_readdir, sim_realpath, sim_cwd, sim_set_stdin, sim_process_arg, sim_signal, sim_set_now, sim_draft_open, sim_draft_finish, sim_same_file, sim_set_parallelism, sim_set_terminal, trace_enter_run, trace_leave, chan_new, chan_send, chan_sent, chan_receive, chan_received, chan_clone, chan_drop, chan_queued, chan_slot, chan_free, stop_hold, sim_turn, task_thread, task_pool, sim_start, until, cpu_parallelism, mutex_new, mutex_free, rwmutex_new, rwmutex_free, lock_acquire, lock_release, cpu_group_open, group_cancel, group_wait, group_failed, group_publish, group_take_error, group_close, task_prepare, task_prepare_traced, task_enqueue, cwd, readdir, realpath, is_tty, same_file, sync, sync_dir, sim_sync_dir, read_exact_at, write_at, set_size, file_lock, file_unlock, file_stat, draft_open, draft_finish, draft_drop, tty_open, tty_close, tty_raw, tty_read, tty_read_line, tty_write, tty_size, tty_put_back, fill_entropy, map_zeroed, unmap, teddy_build, byte_rank, regex_skip, regex_skip_back, grapheme_end, column_prefix, sleep, process_start, process_pipe, process_output, process_executable, process_find, process_pid, child_drop, child_wait, child_signal, child_pid, child_detach, net_connect, net_write, net_listen, net_port, net_accept, net_drop, net_read, net_watch, net_unwatch, net_http_idle, net_write_counted, net_write_unanswered, net_stale, net_redirect_address, limited, blocking_call, c_enter, c_leave, cpu_pause, cpu_resume, signal_number, signal_last, start, start_checked, start_hash, native_argv, native_status, native_tests, open_entry, lock_entry, file_snapshot, file_touch_atime, link_entry, move_entry, readdir_entry, edit_entry };

pub const Ty = union(enum) {
    bool_,
    int: Int,
    ptr,
    f32,
    f64,

    pub const Int = struct {
        bits: u8,
        signed: bool,

        pub fn mask(i: Int) u64 {
            return @as(u64, std.math.maxInt(u64)) >> @as(u6, @intCast(64 - i.bits));
        }

        /// Monotone unsigned key for the lane's signed or unsigned order.
        pub fn orderKey(i: Int, bits: u64) u64 {
            return if (i.signed) bits ^ (@as(u64, 1) << @intCast(i.bits - 1)) else bits;
        }

        pub fn extend(i: Int, bits: u64) u64 {
            if (!i.signed) return bits;
            const sign = @as(u64, 1) << @intCast(i.bits - 1);
            return (bits ^ sign) -% sign;
        }

        pub fn min(i: Int) i128 {
            return if (i.signed) -(@as(i128, 1) << @intCast(i.bits - 1)) else 0;
        }

        pub fn max(i: Int) i128 {
            return (@as(i128, 1) << @intCast(i.bits - @intFromBool(i.signed))) - 1;
        }

        pub fn needsConversionCheck(to: Int, from: Ty) bool {
            return switch (from) {
                .f32, .f64 => true,
                .int => |i| i.min() < to.min() or i.max() > to.max(),
                .bool_, .ptr => false,
            };
        }

        // The truncated integer must fit, not necessarily the fractional input.
        // At i64.MIN there is no representable fraction immediately below min.
        pub fn floatBounds(i: Int) struct { lower: f64, upper: f64, inclusive: bool } {
            const inclusive = i.signed and i.bits == 64;
            return .{
                .lower = @floatFromInt(if (inclusive) i.min() else i.min() - 1),
                .upper = @floatFromInt(i.max() + 1),
                .inclusive = inclusive,
            };
        }
    };

    /// Whether converting `from` to `to` can fail: an integer outside the
    /// target's range, or a finite f64 that would round to an f32 infinity.
    pub fn needsConversionCheck(to: Ty, from: Ty) bool {
        return switch (to) {
            .int => |i| i.needsConversionCheck(from),
            .f32 => from == .f64,
            .bool_, .ptr, .f64 => false,
        };
    }

    pub fn isFloat(t: Ty) bool {
        return t == .f32 or t == .f64;
    }

    pub fn floatBits(t: Ty) Ty {
        std.debug.assert(t.isFloat());
        return .{ .int = .{ .bits = t.bytes() * 8, .signed = false } };
    }

    pub fn bytes(t: Ty) u8 {
        return switch (t) {
            .bool_ => 1,
            .ptr, .f64 => 8,
            .f32 => 4,
            .int => |i| i.bits / 8,
        };
    }

    /// `bits` as a register holds a value of type `t`: its low bytes, sign- or zero-extended.
    pub fn extend(t: Ty, bits: u64) u64 {
        const width = t.bytes() * 8;
        if (width == 0 or width >= 64) return bits;
        const shift: u6 = @intCast(64 - width);
        return if (t == .int and t.int.signed) @bitCast(@as(i64, @bitCast(bits << shift)) >> shift) else (bits << shift) >> shift;
    }
};
pub const status: Ty = .{ .int = .{ .bits = 8, .signed = false } };
pub const word: Ty = .{ .int = .{ .bits = 64, .signed = false } };
pub const max_compact_copy_words = 8;
/// The C records of a prototype passed or returned by value, as C lays them
/// out (`abi.Value`): one per declared parameter, null for a scalar, and the
/// result's. A record's lane is a `.ptr`, the address of a home of its bytes
/// rounded up to whole words, which a call reads and an entry is given; the
/// target's convention (`abi.place`) says where its bytes travel.
pub const Records = struct {
    params: []const ?abi.Value = &.{},
    result: ?abi.Value = null,
};
/// A small object that travels as lanes instead of in a home
/// (src/design/core-lowering.md, small values in registers): its scalar
/// leaves, each read and written at its own offset and type, as the
/// object's own accesses are, so promotion keeps each in a cell of its own.
pub const Leaves = struct {
    size: u32,
    alignment: u32,
    parts: [max]Leaf = undefined,
    len: u8 = 0,

    pub const max = 3;
    pub const Leaf = struct { offset: u32, ty: Ty };

    pub fn lanes(p: *const Leaves) []const Leaf {
        return p.parts[0..p.len];
    }
};

/// Which homes of a private prototype travel as lanes: a hidden result
/// destination and, by logical parameter, the per-call argument homes whose
/// address the parameter is. One per prototype, never per caller.
pub const Transport = struct {
    result: ?Leaves = null,
    params: []const ?Leaves,

    /// The shape a transported body has and its calls take: each home's
    /// address replaced by its lanes, the destination by result lanes.
    pub fn physical(t: *const Transport, a: std.mem.Allocator, logical: Shape) !Shape {
        var params: std.ArrayList(Ty) = .empty;
        for (logical.params, t.params, 0..) |ty, home, i| {
            if (i == 0 and t.result != null) continue;
            if (home) |p| {
                for (p.lanes()) |leaf| try params.append(a, leaf.ty);
            } else try params.append(a, ty);
        }
        var out: Shape = .{ .params = params.items, .result = logical.result };
        if (t.result) |r| {
            const lanes = try a.alloc(Ty, r.len);
            for (lanes, r.lanes()) |*l, leaf| l.* = leaf.ty;
            out.result = lanes[0];
            out.results = lanes[1..];
        }
        return out;
    }

    /// The physical index of logical parameter `i`'s first lane.
    pub fn physicalIndex(t: *const Transport, i: usize) usize {
        var at: usize = 0;
        for (t.params[0..i], 0..) |home, j| {
            if (j == 0 and t.result != null) continue;
            at += if (home) |p| p.len else 1;
        }
        return at;
    }
};

pub const Shape = struct {
    params: []const Ty,
    /// A record result is `.ptr`: the address of its home, which a call is
    /// given as its destination before `params` and gives back, and which a
    /// C entry returns. A transported result's first lane; `results` the rest.
    result: ?Ty,
    results: []const Ty = &.{},
    /// A private entry's homes that travel as lanes in a release image:
    /// set on the shape translation uses, null on the one the rewrite gives.
    transport: ?*const Transport = null,
    foreign: bool = false,
    /// A C prototype ending in `...`: `params` is its fixed prefix. Each call
    /// passes promoted extras after it (`foreign.promoted`).
    variadic: bool = false,
    /// Null where every lane is a scalar.
    records: ?*const Records = null,

    /// The record by value at declared parameter `i`.
    pub fn recordAt(s: Shape, i: usize) ?abi.Value {
        const r = s.records orelse return null;
        return if (i < r.params.len) r.params[i] else null;
    }

    pub fn recordResult(s: Shape) ?abi.Value {
        const r = s.records orelse return null;
        return r.result;
    }

    /// A call's operands before `params`: a record result's destination.
    pub fn hidden(s: Shape) usize {
        return @intFromBool(s.recordResult() != null);
    }

    pub fn inputs(s: Shape) usize {
        return s.params.len + @as(usize, @intFromBool(!s.foreign));
    }
};
pub const Range = struct { start: u32, len: u32 };
pub const Pair = [2]Value;
/// `rotl` and `rotr` rotate an integer's bits by the second operand's, taken as unsigned,
/// modulo the width; they never fail.
pub const Arithmetic = enum { add, sub, mul, bit_and, bit_or, bit_xor, div, rem, shl, shr, rotl, rotr };
pub const Comparison = enum { eq, ne, lt, le, gt, ge };
pub const Check = union(enum) {
    fits: struct { op: Arithmetic, operands: Pair },
    nonzero: Value,
    conversion: struct { value: Value, to: Ty },
    unsigned_limit: struct { value: Value, bound: u64 },
    index: Pair, // index and element count
    slice: Slice,
    byte_order: ByteOrder,

    pub fn fault(c: Check) @FieldType(Panic, "reason") {
        return switch (c) {
            .fits => .{ .message = "integer overflow" },
            .nonzero => .{ .message = "division by zero" },
            .conversion => .{ .message = "conversion out of range" },
            .unsigned_limit => .{ .message = "shift amount out of range" },
            .index => |p| .{ .index = p },
            .slice => |s| .{ .slice = s },
            .byte_order => |b| .{ .byte_order = b },
        };
    }
};

/// A byte-order read's run of bytes, a word `count`, which must be exactly
/// `width`. The panic reports both.
pub const ByteOrder = struct { count: Value, width: u8 };

/// A slice's written bounds against its run's `count`, words all. It fails when
/// a written end is past the count (at or past it when `inclusive`), or a
/// written start is past `stop`, the end the slice names: the written end, one
/// past it when `inclusive` (computed before the check; it wraps only where
/// the end already fails), or the count when no end is written. At least one
/// bound is written. The panic reports the bounds as written and the count.
pub const Slice = struct {
    count: Value,
    start: ?Value,
    end: ?Value,
    stop: Value,
    inclusive: bool,

    /// The runtime's flags: bit 0 a written start, bit 1 a written end, bit 2 `inclusive`.
    pub fn flags(s: Slice) u8 {
        return @as(u8, @intFromBool(s.start != null)) | @as(u8, @intFromBool(s.end != null)) << 1 | @as(u8, @intFromBool(s.inclusive)) << 2;
    }
};

/// The midpoint between the largest f32 and 2^128, as f64 bits. A finite f64
/// of at least this magnitude rounds to an f32 infinity, so it fails an
/// f64-to-f32 conversion check; an infinity or a NaN converts unchanged.
pub const f32_rounds_to_infinity: u64 = 0x47ef_ffff_f000_0000;
pub const f64_infinity: u64 = 0x7ff0_0000_0000_0000;

pub const Panic = struct {
    site: Site,
    reason: union(enum) {
        message: []const u8,
        /// A call-free splice needs a logical frame only on this cold edge.
        inline_message: *const InlineMessage,
        dynamic: Value,
        index: Pair,
        slice: Slice,
        byte_order: ByteOrder,
    },

    pub const InlineMessage = struct { message: []const u8, name: []const u8, caller: Site };
};
pub const Op = union(enum) {
    iconst: u64,
    fconst: u64, // IEEE bits at the result precision
    slot_addr: Slot,
    ptr_add: Pair,
    load: struct { pointer: Value },
    store: struct { pointer: Value, value: Value },
    // Fixed byte extents; no alignment or disjointness is implied by either pointer.
    mem_copy: struct {
        dest: Value,
        src: Value,
        bytes: u32,
        /// A checked, exact-layout plain-data snapshot. The optimiser may
        /// forward its source if it proves the read equivalent at the use.
        snapshot: bool = false,
    }, // overlap-safe
    mem_fill: struct { dest: Value, byte: Value, bytes: u32 },
    sym_addr: Callback,
    /// A C function's own address, through the import's binding.
    import_addr: Import,
    witness_addr: Witness,
    outline_addr: Outline,
    closure_addr: Closure,
    entry_addr: Entry,
    call_indirect: struct { code: Value, shape: Shape, args: []const Value, site: ?Site },
    pnull,
    select: struct { cond: Value, yes: Value, no: Value },
    data_addr: []const u8,
    static_addr: Static,
    lifetime: struct { slot: Slot, live: bool },
    runtime_call: struct { callee: Runtime, args: []const Value },
    /// `site` is the C call's line, recorded in a traced frame before entering C.
    /// `shape` repeats the import's prototype for selection: variadic and record results.
    foreign_call: struct { callee: Import, shape: Shape, args: []const Value, site: ?Site },
    call: struct { callee: Entry, args: []const Value, site: ?Site },
    /// Result lane `index` (1 or more) of a `call` whose shape has `results`;
    /// the call itself is lane 0. Pure: it reads only what the call returned.
    call_lane: struct { call: Value, index: u8 },
    convert: Value, // total integer conversion (including explicit truncation)
    numeric_convert: struct { value: Value, checked_at: ?Block = null },
    bitcast: Value,
    float_sqrt: Value, // correctly rounded at the operand and result precision
    /// The bytes of a 16-, 32- or 64-bit integer in reverse order.
    byte_swap: Value,
    arithmetic: struct { op: Arithmetic, operands: Pair, checked_at: ?Block = null, overflow_at: ?Block = null },
    compare: struct { op: Comparison, operands: Pair },
};
/// A constant native code address. C imports and boundary adapters use a
/// different ABI and aren't candidates for private calls.
pub const Code = union(enum) {
    entry: Entry,
    closure: Closure,
    outline: Outline,

    pub fn of(op: Op) ?Code {
        return switch (op) {
            .entry_addr => |id| .{ .entry = id },
            .closure_addr => |id| .{ .closure = id },
            .outline_addr => |id| .{ .outline = id },
            else => null,
        };
    }

    pub fn address(c: Code) Op {
        return switch (c) {
            .entry => |id| .{ .entry_addr = id },
            .closure => |id| .{ .closure_addr = id },
            .outline => |id| .{ .outline_addr = id },
        };
    }
};

/// What a pass may do with an operation (`effects`).
pub const Effect = enum {
    /// Delete if unused, merge with an identical dominating one, fold. A
    /// checked operation is pure: its check is a separate terminator.
    pure,
    /// Delete if unused only from a slot; reuse an earlier read of the same
    /// address and type when nothing between may write it.
    read,
    /// Delete only inside a closed slot.
    write,
    /// Nothing; a slot with markers is not closed.
    marker,
    /// Nothing but inline or specialise: reads and writes all escaped
    /// memory, may panic, exit, block or publish.
    call,
};

pub fn effects(op: Op) Effect {
    return switch (op) {
        .iconst, .fconst, .slot_addr, .ptr_add, .sym_addr, .import_addr, .witness_addr, .outline_addr, .closure_addr, .entry_addr, .pnull, .select, .data_addr, .static_addr, .convert, .numeric_convert, .bitcast, .float_sqrt, .byte_swap, .arithmetic, .compare, .call_lane => .pure,
        .load => .read,
        .store, .mem_copy, .mem_fill => .write,
        .lifetime => .marker,
        // The hash seed is fixed for the run: a library's first read sets it,
        // which no program can observe.
        .runtime_call => |c| if (c.callee == .hash_seed) .pure else .call,
        .call_indirect, .foreign_call, .call => .call,
    };
}

/// The operation with each value it names passed through `m.value(Value)
/// Value` and each block through `m.block(Block) Block`, in operand order.
/// With an allocator the argument lists are copied; without one `m` only
/// visits, and the result keeps the input's lists. Slots are not mapped.
pub fn mapOp(op: Op, m: anytype, a: ?std.mem.Allocator) std.mem.Allocator.Error!Op {
    var out: Op = undefined;
    try mapOpInto(&out, &op, m, a);
    return out;
}

fn mapOpInto(out: *Op, op: *const Op, m: anytype, a: ?std.mem.Allocator) std.mem.Allocator.Error!void {
    out.* = switch (op.*) {
        inline .iconst, .fconst, .slot_addr, .sym_addr, .import_addr, .witness_addr, .outline_addr, .closure_addr, .entry_addr, .pnull, .data_addr, .static_addr, .lifetime => |x, tag| @unionInit(Op, @tagName(tag), x),
        .ptr_add => |p| .{ .ptr_add = mapPair(p, m) },
        .load => |l| .{ .load = .{ .pointer = m.value(l.pointer) } },
        .store => |s| .{ .store = .{ .pointer = m.value(s.pointer), .value = m.value(s.value) } },
        .mem_copy => |c| .{ .mem_copy = .{ .dest = m.value(c.dest), .src = m.value(c.src), .bytes = c.bytes, .snapshot = c.snapshot } },
        .mem_fill => |f| .{ .mem_fill = .{ .dest = m.value(f.dest), .byte = m.value(f.byte), .bytes = f.bytes } },
        .call_indirect => |c| .{ .call_indirect = .{ .code = m.value(c.code), .shape = c.shape, .args = try mapValues(c.args, m, a), .site = c.site } },
        .select => |s| .{ .select = .{ .cond = m.value(s.cond), .yes = m.value(s.yes), .no = m.value(s.no) } },
        .runtime_call => |c| .{ .runtime_call = .{ .callee = c.callee, .args = try mapValues(c.args, m, a) } },
        .foreign_call => |c| .{ .foreign_call = .{ .callee = c.callee, .shape = c.shape, .args = try mapValues(c.args, m, a), .site = c.site } },
        .call => |c| .{ .call = .{ .callee = c.callee, .args = try mapValues(c.args, m, a), .site = c.site } },
        .call_lane => |c| .{ .call_lane = .{ .call = m.value(c.call), .index = c.index } },
        .convert => |v| .{ .convert = m.value(v) },
        .numeric_convert => |c| .{ .numeric_convert = .{ .value = m.value(c.value), .checked_at = if (c.checked_at) |b| m.block(b) else null } },
        .bitcast => |v| .{ .bitcast = m.value(v) },
        .float_sqrt => |v| .{ .float_sqrt = m.value(v) },
        .byte_swap => |v| .{ .byte_swap = m.value(v) },
        .arithmetic => |x| .{ .arithmetic = .{
            .op = x.op,
            .operands = mapPair(x.operands, m),
            .checked_at = if (x.checked_at) |b| m.block(b) else null,
            .overflow_at = if (x.overflow_at) |b| m.block(b) else null,
        } },
        .compare => |c| .{ .compare = .{ .op = c.op, .operands = mapPair(c.operands, m) } },
    };
}

/// `mapOp` for a terminator: its operands, edge arguments, successors, check
/// predicate and panic operands.
pub fn mapTerm(term: Term, m: anytype, a: ?std.mem.Allocator) std.mem.Allocator.Error!Term {
    return switch (term) {
        .jump => |e| .{ .jump = .{ .to = m.block(e.to), .args = try mapValues(e.args, m, a) } },
        .branch => |b| .{ .branch = .{ .cond = m.value(b.cond), .yes = m.block(b.yes), .no = m.block(b.no) } },
        .switch_ => |sw| blk: {
            const value = m.value(sw.value);
            const keys = if (a) |alloc| try alloc.dupe(u64, sw.keys) else sw.keys;
            const targets = if (a) |alloc| try alloc.alloc(Block, sw.targets.len) else null;
            for (sw.targets, 0..) |to, k| {
                const mapped = m.block(to);
                if (targets) |out| out[k] = mapped;
            }
            break :blk .{ .switch_ = .{ .value = value, .keys = keys, .targets = targets orelse sw.targets } };
        },
        .check => |c| .{ .check = .{ .pred = mapCheck(c.pred, m), .success = m.block(c.success), .failure = m.block(c.failure), .fatal = c.fatal } },
        .ret => |r| .{ .ret = if (r) |v| m.value(v) else null },
        .ret_lanes => |values| .{ .ret_lanes = try mapValues(values, m, a) },
        .panic => |p| .{ .panic = .{ .site = p.site, .reason = switch (p.reason) {
            .message, .inline_message => p.reason,
            .dynamic => |v| .{ .dynamic = m.value(v) },
            .index => |pair| .{ .index = mapPair(pair, m) },
            .slice => |s| .{ .slice = mapSlice(s, m) },
            .byte_order => |b| .{ .byte_order = .{ .count = m.value(b.count), .width = b.width } },
        } } },
    };
}

pub fn mapCheck(c: Check, m: anytype) Check {
    return switch (c) {
        .fits => |f| .{ .fits = .{ .op = f.op, .operands = mapPair(f.operands, m) } },
        .nonzero => |v| .{ .nonzero = m.value(v) },
        .conversion => |x| .{ .conversion = .{ .value = m.value(x.value), .to = x.to } },
        .unsigned_limit => |x| .{ .unsigned_limit = .{ .value = m.value(x.value), .bound = x.bound } },
        .index => |p| .{ .index = mapPair(p, m) },
        .slice => |s| .{ .slice = mapSlice(s, m) },
        .byte_order => |b| .{ .byte_order = .{ .count = m.value(b.count), .width = b.width } },
    };
}

pub fn mapItem(item: ItemBounds, m: anytype) ItemBounds {
    return .{ .pointer = m.value(item.pointer), .guard = m.block(item.guard), .stride = item.stride, .backing = switch (item.backing) {
        .array => item.backing,
        .descriptor => |d| .{ .descriptor = .{ .base = m.value(d.base), .count = d.count, .items = d.items } },
        .lanes => |l| .{ .lanes = .{ .items = m.value(l.items), .count = m.value(l.count) } },
    } };
}

fn mapPair(p: Pair, m: anytype) Pair {
    return .{ m.value(p[0]), m.value(p[1]) };
}

fn mapSlice(s: Slice, m: anytype) Slice {
    return .{ .count = m.value(s.count), .start = if (s.start) |v| m.value(v) else null, .end = if (s.end) |v| m.value(v) else null, .stop = m.value(s.stop), .inclusive = s.inclusive };
}

fn mapValues(values: []const Value, m: anytype, a: ?std.mem.Allocator) std.mem.Allocator.Error![]const Value {
    const out = if (a) |alloc| try alloc.alloc(Value, values.len) else {
        for (values) |v| _ = m.value(v);
        return values;
    };
    for (out, values) |*o, v| o.* = m.value(v);
    return out;
}

/// One receipt on the computed item address, shared by scalar accesses,
/// aggregate copies and projections that hand that address to another body.
pub const ItemBounds = struct {
    pointer: Value,
    guard: Block,
    stride: u32,
    backing: union(enum) {
        array: u32,
        descriptor: struct { base: Value, count: u32, items: u32 },
        lanes: Lanes,
    },

    pub const Lanes = struct { items: Value, count: Value };
};
pub const Inst = struct { result: ?Value, op: Op };
/// Only a jump carries arguments: one per parameter of `to`, bound together
/// after all are read at the end of the predecessor.
pub const Edge = struct { to: Block, args: []const Value = &.{} };
/// Fast allocation passes every argument of an edge through a register. A
/// budget, not a refusal: a producer with more values keeps the rest in cells.
pub const max_params = 8;
pub const Switch = struct {
    value: Value,
    /// Lane-width bits, unique and sorted in the lane's integer order.
    keys: []const u64,
    /// One destination per key, then the default. A CFG walk reads this slice
    /// without touching the keys or allocating a list of successors.
    targets: []const Block,

    pub fn default(sw: Switch) Block {
        return sw.targets[sw.keys.len];
    }

    /// How a test of one integer against literal keys is dispatched: the one rule that
    /// lowering, simplify's formation and selection share (src/design/optimiser.md,
    /// "Tests of one key"). `chain` tests the keys one by one in their order.
    pub const Plan = enum { chain, bits, table, search };

    /// Fewest keys one membership mask (one target besides the default) and two
    /// masks dispatch; fewest keys reaching more targets that leave a chain.
    pub const bit_keys = [2]usize{ 3, 5 };
    pub const many_keys = 12;

    /// `targets[i]` is key `i`'s; a key whose target is `default` is no case.
    pub fn plan(int: Ty.Int, keys: []const u64, targets: []const Block, default_to: Block) Plan {
        var count: usize = 0;
        var low: u64 = std.math.maxInt(u64);
        var high: u64 = 0;
        var arms: [2]Block = undefined;
        var used: usize = 0;
        var more = false;
        for (keys, targets[0..keys.len]) |key, to| {
            if (to == default_to) continue;
            count += 1;
            const at = int.orderKey(key);
            low = @min(low, at);
            high = @max(high, at);
            if (std.mem.indexOfScalar(Block, arms[0..used], to) != null) continue;
            if (used == arms.len) more = true else {
                arms[used] = to;
                used += 1;
            }
        }
        if (count == 0) return .chain;
        const width = high - low;
        if (!more and width < 64 and count >= bit_keys[used - 1]) return .bits;
        if (count < many_keys) return .chain;
        return if (width < 4096 and width < count * 5) .table else .search;
    }

    pub fn sort(keys: []u64, targets: []Block, int: Ty.Int) void {
        std.mem.sortContext(0, keys.len, struct {
            keys: []u64,
            targets: []Block,
            int: Ty.Int,

            pub fn lessThan(s: @This(), a: usize, b: usize) bool {
                return s.int.orderKey(s.keys[a]) < s.int.orderKey(s.keys[b]);
            }

            pub fn swap(s: @This(), a: usize, b: usize) void {
                std.mem.swap(u64, &s.keys[a], &s.keys[b]);
                std.mem.swap(Block, &s.targets[a], &s.targets[b]);
            }
        }{ .keys = keys, .targets = targets, .int = int });
    }
};
pub const Term = union(enum) {
    jump: Edge,
    branch: struct { cond: Value, yes: Block, no: Block },
    switch_: Switch,
    check: struct { pred: Check, success: Block, failure: Block, fatal: bool = true },
    ret: ?Value,
    /// A return of a shape with `results`: its `result` lane, then each of them.
    ret_lanes: []const Value,
    panic: Panic,

    /// Calls `visit.edge(to)` for each successor, in `successors` order. A hot
    /// walk takes this form: inlined, a jump's or two-way terminator's edges
    /// stay straight-line code and only a switch loops, where a slice of
    /// successors costs every block a store, a reload and a loop.
    pub inline fn eachSuccessor(t: *const Term, visit: anytype) VisitResult(@TypeOf(visit)) {
        switch (t.*) {
            .jump => |e| try visit.edge(e.to),
            .branch => |br| {
                try visit.edge(br.yes);
                try visit.edge(br.no);
            },
            .check => |c| {
                try visit.edge(c.success);
                try visit.edge(c.failure);
            },
            .switch_ => |sw| for (sw.targets) |to| try visit.edge(to),
            .panic, .ret, .ret_lanes => {},
        }
    }

    fn VisitResult(comptime V: type) type {
        const S = switch (@typeInfo(V)) {
            .pointer => |p| p.child,
            else => V,
        };
        return @typeInfo(@TypeOf(S.edge)).@"fn".return_type.?;
    }

    /// The successor at `k` in `successors` order, null past the last.
    pub inline fn successorAt(t: *const Term, k: u32) ?Block {
        return switch (t.*) {
            .jump => |e| if (k == 0) e.to else null,
            .branch => |br| if (k == 0) br.yes else if (k == 1) br.no else null,
            .check => |c| if (k == 0) c.success else if (k == 1) c.failure else null,
            .switch_ => |sw| if (k < sw.targets.len) sw.targets[k] else null,
            .panic, .ret, .ret_lanes => null,
        };
    }

    pub inline fn successors(t: *const Term, short: *[2]Block) []const Block {
        switch (t.*) {
            .jump => |e| {
                short[0] = e.to;
                return short[0..1];
            },
            .branch => |br| short.* = .{ br.yes, br.no },
            .check => |c| short.* = .{ c.success, c.failure },
            .switch_ => |sw| return sw.targets,
            .panic, .ret, .ret_lanes => return short[0..0],
        }
        return short;
    }
};
pub const Storage = struct {
    size: u32,
    alignment: u32,
    exposed: bool = false,
    source: bool = false,
    /// Release translation reserved it with a bounded extent: its bytes are
    /// needed only between its `lifetime` markers (design/facts.md, Extents
    /// of compiler homes), which frame layout checks its uses against.
    bounded: bool = false,
    /// Private nullable cell for guarded cleanup of an expression owner.
    temporary_flag: bool = false,
    stored: ValueTypeId = .{ .source = .void },
};

/// Which subobject a constant address projection selects. Offsets alone cannot
/// distinguish result arms, variant fields or overlapping C fields.
pub const Projection = union(enum) {
    field: struct { index: u32, arm: ?u32 },
    result_arm: enum { ok, err },
};
pub const Basic = struct {
    start: u32 = 0,
    count: u32 = 0,
    term: ?Term = null,
    /// Parameters: the values `params.start ..` in order, defined on entry.
    params: Range = .{ .start = 0, .len = 0 },
};

/// A body's row in the development PC table (`emit.zig`, `runtime/core/trace.h`),
/// independent of how it receives diagnostic sites.
pub const Trace = union(enum) {
    none,
    /// A frame of the trace; an unnamed one counts toward a hidden run of std frames.
    linked: ?[:0]const u8,
    /// An entry the runtime or launcher calls (a test's, `main`'s, a task's): a
    /// frame-pointer walk ends at the frame it called, printing none of its own.
    stop,
};

pub const AccessLine = struct { inst: u32, site: Site };

pub const InputHome = struct {
    address: Value,
    bytes: u32,
    /// A by-value slice transport copy, not the caller's slice variable.
    /// Its words stay stable if the callee only reads its address.
    slice: bool = false,
    /// The bytes of a read-only view or place formal: the caller's storage,
    /// or its transport copy, which the language keeps unchanged for the
    /// whole call. Its words stay stable if the callee writes nothing
    /// through its address and hands it on only to private calls.
    view: bool = false,
    /// The body copies it into a binding cell on entry and reads the cell
    /// (a formal of a type that owns when held by value, as `String`).
    copied: bool = false,
};

pub const Graph = struct {
    a: std.mem.Allocator,
    shape: Shape,
    reused_rows: bool = false,
    types: std.ArrayList(Ty) = .empty,
    insts: std.ArrayList(Inst) = .empty,
    blocks: std.ArrayList(Basic) = .empty,
    slots: std.ArrayList(Storage) = .empty,
    item_bounds: std.ArrayList(ItemBounds) = .empty,
    /// Exact extents of by-value inputs that are already in caller-owned
    /// homes. Translation records them from the private signature, not the
    /// actual operand or the callee's access pattern. Not an alias promise.
    input_homes: std.ArrayList(InputHome) = .empty,
    /// The type declarations that realize each slot's `stored` layout; carried
    /// through rewriting with the slots. `projections` is lowering's only:
    /// a rewritten graph keeps none, and its verifier checks direct slots alone.
    layout_types: ?C.Decls = null,
    projections: std.AutoHashMapUnmanaged(Value, Projection) = .empty,
    current: ?Block = null,
    sanitize: Sanitizer = .none,
    trace: Trace = .none,
    /// False in a release build with checks off: `check` emits no language
    /// check, so overflow wraps and a division, shift or conversion may
    /// lack its witness (a failed check is undefined there). A splice keeps
    /// it false if either side is.
    checks: bool = true,
    /// Ordinary development bodies keep small fixed word copies whole in
    /// the graph; selection can still forward their individual word accesses.
    compact_copies: bool = false,
    /// Keep forwardable plain-data snapshots whole during release lowering.
    snapshot_copies: bool = false,
    /// The latest call's own source line, in emission order. A drop has
    /// none: its cleanup call passes this one, or the inherited site before any.
    latest_site: ?Site = null,
    /// Where a drop happens, its own line, which its cleanup call passes and
    /// its frame names: the end of a statement or a block, or a reassignment.
    drop_site: ?Site = null,
    /// While set, each slot reserved is bounded and begins its extent here.
    bounding: bool = false,
    /// Under the checking heap, a development body's raw-pointer reads and
    /// writes, in emission order: the instruction each begins at and its line,
    /// which the PC table names where one faults on a freed block. Only a graph
    /// no pass edits has any: a pass would move or renumber the instructions.
    access_lines: std.ArrayList(AccessLine) = .empty,

    /// Only owning row arrays are kept here. Their payloads still die with the body arena.
    pub const Rows = struct {
        // The row cache is reused across bodies, then returns its pages
        // before the surviving fragments are linked.
        const a = std.heap.page_allocator;

        types: std.ArrayList(Ty) = .empty,
        insts: std.ArrayList(Inst) = .empty,
        blocks: std.ArrayList(Basic) = .empty,
        slots: std.ArrayList(Storage) = .empty,

        pub fn recycle(r: *Rows, g: *const Graph) void {
            if (!g.reused_rows) return;
            inline for (@typeInfo(Rows).@"struct".field_names) |field| {
                const list = &@field(r, field);
                list.* = @field(g, field);
                @import("../scratch_arena.zig").trimPageRows(list);
            }
        }

        pub fn deinit(r: *Rows) void {
            inline for (@typeInfo(Rows).@"struct".field_names) |field| @field(r, field).deinit(a);
        }
    };

    pub fn init(a: std.mem.Allocator, shape: Shape) !Graph {
        return initWithRows(a, shape, null);
    }

    pub fn initWithRows(a: std.mem.Allocator, shape: Shape, rows: ?*Rows) !Graph {
        var g: Graph = .{ .a = a, .shape = shape, .reused_rows = rows != null };
        if (rows) |r| {
            inline for (@typeInfo(Rows).@"struct".field_names) |field| @field(g, field) = @field(r, field);
            r.* = .{};
        }
        errdefer if (rows) |r| r.recycle(&g);
        try g.types.appendSlice(g.rowAlloc(), shape.params);
        if (!shape.foreign) try g.types.append(g.rowAlloc(), .ptr); // inherited call site
        const entry = try g.block();
        std.debug.assert(entry == .entry);
        g.begin(entry);
        return g;
    }

    fn rowAlloc(g: *const Graph) std.mem.Allocator {
        return if (g.reused_rows) Rows.a else g.a;
    }

    pub fn compactWordCopy(g: *const Graph, bytes: u32) bool {
        const width = word.bytes();
        return g.compact_copies and g.sanitize == .none and
            bytes >= 2 * width and bytes <= max_compact_copy_words * width and bytes % width == 0;
    }

    pub fn block(g: *Graph) !Block {
        const id: Block = @fromBackingInt(@intCast(g.blocks.items.len));
        try g.blocks.append(g.rowAlloc(), .{});
        return id;
    }

    /// A block whose parameters have the types `params`; each jump to it
    /// passes one argument per parameter.
    pub fn blockWith(g: *Graph, params: []const Ty) !Block {
        std.debug.assert(params.len <= max_params);
        const id = try g.block();
        g.blocks.items[@backingInt(id)].params = .{ .start = @intCast(g.types.items.len), .len = @intCast(params.len) };
        try g.types.appendSlice(g.rowAlloc(), params);
        return id;
    }

    pub fn param(g: *const Graph, id: Block, i: usize) Value {
        const params = g.basic(id).params;
        std.debug.assert(i < params.len);
        return @fromBackingInt(params.start + @as(u32, @intCast(i)));
    }

    /// End the current block with a jump passing `args` to `to`'s parameters.
    pub fn jumpWith(g: *Graph, to: Block, args: []const Value) !void {
        g.end(.{ .jump = .{ .to = to, .args = try g.a.dupe(Value, args) } });
    }

    pub fn begin(g: *Graph, id: Block) void {
        std.debug.assert(g.current == null and g.basic(id).term == null);
        g.current = id;
        g.blocks.items[@backingInt(id)].start = @intCast(g.insts.items.len);
    }

    pub fn end(g: *Graph, term: Term) void {
        const b = &g.blocks.items[@backingInt(g.current.?)];
        b.count = @intCast(g.insts.items.len - b.start);
        b.term = term;
        g.current = null;
    }

    /// A language check (overflow, bounds, division, shift, conversion), or
    /// none where the build has checks off: the block a protected operation
    /// names as its witness, or null.
    pub fn check(g: *Graph, pred: Check, site: Site) !?Block {
        return if (g.checks) try g.guard(pred, site) else null;
    }

    /// A check that stays in every build.
    pub fn guard(g: *Graph, pred: Check, site: Site) !Block {
        const at = g.current.?;
        const success = try g.block();
        const failure = try g.block();
        g.end(.{ .check = .{ .pred = pred, .success = success, .failure = failure } });
        g.begin(failure);
        g.end(.{ .panic = .{ .site = site, .reason = pred.fault() } });
        g.begin(success);
        return at;
    }

    pub fn basic(g: *const Graph, id: Block) Basic {
        return g.blocks.items[@backingInt(id)];
    }

    pub fn ty(g: *const Graph, v: Value) Ty {
        return g.types.items[@backingInt(v)];
    }

    pub fn slot(g: *Graph, size: u32, alignment: u32) !Slot {
        return g.addSlot(.{ .size = size, .alignment = alignment });
    }

    pub fn addSlot(g: *Graph, storage: Storage) !Slot {
        const id: Slot = @fromBackingInt(@intCast(g.slots.items.len));
        try g.slots.append(g.rowAlloc(), storage);
        // A few words do not justify carrying markers through the optimiser
        // and allocation.
        if (g.bounding and storage.size >= 32) try g.bound(id);
        return id;
    }

    noinline fn bound(g: *Graph, id: Slot) !void {
        g.slots.items[@backingInt(id)].bounded = true;
        try g.effect(.{ .lifetime = .{ .slot = id, .live = true } });
    }

    pub fn slotOf(g: *const Graph, address: Value) ?Slot {
        if (g.sanitize == .none) return null;
        var current = address;
        var iter = std.mem.reverseIterator(g.insts.items);
        while (iter.next()) |inst| {
            if (inst.result != current) continue;
            switch (inst.op) {
                .slot_addr => |id| return id,
                .ptr_add => |pair| current = pair[0],
                else => return null,
            }
        }
        return null;
    }

    pub fn expose(g: *Graph, address: Value) void {
        if (g.slotOf(address)) |id| g.slots.items[@backingInt(id)].exposed = true;
    }

    pub fn sourceCell(g: *Graph, address: Value) void {
        if (g.slotOf(address)) |id| g.slots.items[@backingInt(id)].source = true;
    }

    pub fn localLifeSlot(g: *const Graph, address: Value) ?Slot {
        if (g.sanitize != .address) return null;
        const id = g.slotOf(address) orelse return null;
        return if (g.slots.items[@backingInt(id)].source) id else null;
    }

    pub fn localLife(g: *Graph, address: Value, live: bool) !void {
        if (g.localLifeSlot(address)) |id| try g.effect(.{ .lifetime = .{ .slot = id, .live = live } });
    }

    /// Write a remapped instruction directly into the current block's next row.
    /// The source must not alias `g.insts`, and the mapper must not append to
    /// `g.insts`. The returned row is valid until that list grows; its call
    /// site, if any, has already been recorded.
    pub fn appendMapped(g: *Graph, result_type: ?Ty, source: *const Op, m: anytype) !*Inst {
        std.debug.assert(g.current != null);
        const result: ?Value = if (result_type) |t| id: {
            const id: Value = @fromBackingInt(@intCast(g.types.items.len));
            try g.types.append(g.rowAlloc(), t);
            break :id id;
        } else null;
        const row = try g.insts.addOne(g.rowAlloc());
        row.result = result;
        try mapOpInto(&row.op, source, m, g.a);
        g.noteSite(&row.op);
        return row;
    }

    pub inline fn emit(g: *Graph, result: Ty, op: Op) !Value {
        std.debug.assert(g.current != null);
        const id: Value = @fromBackingInt(@intCast(g.types.items.len));
        if (g.types.items.len == g.types.capacity) {
            @branchHint(.unlikely);
            try g.types.append(g.rowAlloc(), result);
        } else g.types.appendAssumeCapacity(result);
        try g.append(id, op);
        return id;
    }

    pub inline fn effect(g: *Graph, op: Op) !void {
        std.debug.assert(g.current != null);
        try g.append(null, op);
    }

    inline fn append(g: *Graph, result: ?Value, op: Op) !void {
        // Write a known opcode directly into its row. Growing the array
        // must not force callers to assemble a wide instruction first.
        const inst = if (g.insts.items.len == g.insts.capacity) blk: {
            @branchHint(.unlikely);
            break :blk try g.growInsts();
        } else g.insts.addOneAssumeCapacity();
        inst.result = result;
        inst.op = op;
        g.noteSite(&op);
    }

    noinline fn growInsts(g: *Graph) std.mem.Allocator.Error!*Inst {
        return g.insts.addOne(g.rowAlloc());
    }

    inline fn noteSite(g: *Graph, op: *const Op) void {
        const site = switch (op.*) {
            inline .call, .call_indirect, .foreign_call => |*c| c.site orelse return,
            else => return,
        };
        if (site.recordsFrame()) g.latest_site = site;
    }
};
