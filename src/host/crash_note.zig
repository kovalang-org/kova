//! Where a process this one started crashed, on macOS: the signal and the hardware exception
//! that raised it, if any (a `brk`, a bad access, an illegal instruction), its address and the
//! return addresses of its frames, each named by its image and nearest symbol.
//! `noCrashReports` takes every crash message of the processes this one starts, so no
//! crash report is written; it hands each here (`take`) before letting the process go on to
//! exit, while its memory and threads can still be read. `abort()`, which ends every panic, is
//! noted by no one: its message is on standard error. A caller that sees a child die by a
//! signal writes what was noted on it since it started it (`mark`, `writeSince`). Code an
//! image loaded in memory holds is named by the image this process sent (`watch`).
const std = @import("std");
const builtin = @import("builtin");
const image = @import("../image/image.zig");
const Placement = @import("../native/load.zig").Placement;
const elf_names = @import("../image/elf_names.zig");

/// On macOS, has a crash of this process or of one it starts write no crash report
/// (`noCrashReports`): `kova test`'s tests, whose panics end by a signal. Nothing elsewhere.
pub fn quietCrashes() void {
    if (builtin.os.tag == .macos) noCrashReports() catch {};
}

/// Takes the crash messages of this process and of every process it starts on macOS, and
/// drops them, so none reaches ReportCrash, which writes an `.ips` report to
/// `~/Library/Logs/DiagnosticReports/` for each and takes its time doing so. The kernel
/// sends a dying process's `EXC_CRASH` and `EXC_CORPSE_NOTIFY` to its task's exception
/// port before the system's, and a task's exception ports pass to the processes it starts,
/// through `exec` too: a port this process holds, read by a thread of its own that only
/// drops what comes, answers for the whole tree; where a crash other than `abort()`
/// happened is noted first (`take`). A port of the dying process's own would
/// not do: it couldn't read it; nor would none (`MACH_PORT_NULL`), which falls through to
/// the system's. The thread lives as long as the process; a child that outlives it falls
/// back to ReportCrash. It must: a crashing process waits until its message is read, for
/// good while the port's receiver lives and doesn't read, so the thread starts before the
/// port is set and never blocks on anything else.
fn noCrashReports() !void {
    const relay = struct {
        extern "c" var mach_task_self_: u32;
        extern "c" fn mach_port_allocate(task: u32, right: u32, name: *u32) i32;
        extern "c" fn mach_port_insert_right(task: u32, name: u32, port: u32, kind: u32) i32;
        extern "c" fn task_set_exception_ports(task: u32, mask: u32, port: u32, behavior: u32, flavor: i32) i32;
        extern "c" fn mach_msg(msg: *anyopaque, option: i32, send_size: u32, receive_size: u32, receive: u32, timeout: u32, notify: u32) i32;
        extern "c" fn mach_msg_destroy(msg: *anyopaque) void;
        const right_receive = 1;
        const make_send = 20;
        const exc_mask_crash = 1 << 10;
        const exc_mask_corpse_notify = 1 << 13;
        const exception_default = 1;
        const mach_exception_codes = 0x80000000;
        const thread_state_none = if (builtin.cpu.arch == .aarch64) 5 else 13;
        const receive_msg = 2;

        fn drop(port: u32) void {
            var buf: [4096]u8 align(8) = undefined;
            while (true) {
                // A message too large for `buf` is dropped by the kernel itself. Where the
                // process crashed is noted while it still waits for this thread.
                if (mach_msg(&buf, receive_msg, 0, buf.len, port, 0, 0) == 0) {
                    take(&buf);
                    mach_msg_destroy(&buf);
                }
            }
        }
    };
    const task = relay.mach_task_self_;
    var port: u32 = 0;
    if (relay.mach_port_allocate(task, relay.right_receive, &port) != 0) return error.MachPort;
    if (relay.mach_port_insert_right(task, port, port, relay.make_send) != 0) return error.MachPort;
    const thread = try std.Thread.spawn(.{ .stack_size = 64 << 10 }, relay.drop, .{port});
    thread.detach();
    if (relay.task_set_exception_ports(task, relay.exc_mask_crash | relay.exc_mask_corpse_notify, port, relay.exception_default | relay.mach_exception_codes, relay.thread_state_none) != 0)
        return error.MachPort;
}

/// The notes kept: the last few, each cut at its size; more than a test run's tests that
/// crash at once on most machines, each read as its test ends (`run_tests.Runner`).
const kept = 16;
const note_size = 3 << 10;

var lock: std.atomic.Mutex = .unlocked;
var notes: [kept][note_size]u8 = undefined;
var lens: [kept]usize = @splat(0);
/// The process each note is on.
var pids: [kept]c_int = @splat(0);
/// How many notes were taken; note `i` is `notes[i % kept]` while `i + kept > count`.
var count: u64 = 0;

fn hold(m: *std.atomic.Mutex) void {
    while (!m.tryLock()) std.atomic.spinLoopHint();
}

/// An image a process this one started loads in memory (`platform/darwin.zig`): its
/// fragments, and the report the process writes the address it loaded them at to, at byte 8
/// (`helper.report_size`).
pub const Loaded = struct {
    pid: c_int,
    report: std.posix.fd_t,
    fragments: []const image.Fragment,
    /// The process forks the tests that run the image, each from a server of its own
    /// (`platform/test_fork.zig`): the image is that of a process whose parent's parent it is.
    forks: bool = false,
    next: ?*Loaded = null,
};

/// The images watched, held while a crash is noted so that none is unwatched meanwhile.
var loaded_lock: std.atomic.Mutex = .unlocked;
var loaded: ?*Loaded = null;

/// Names the code of `l`'s image in a note on its process until `unwatch`.
pub fn watch(l: *Loaded) void {
    hold(&loaded_lock);
    defer loaded_lock.unlock();
    l.next = loaded;
    loaded = l;
}

pub fn unwatch(l: *Loaded) void {
    hold(&loaded_lock);
    defer loaded_lock.unlock();
    var at = &loaded;
    while (at.*) |each| : (at = &each.next) if (each == l) {
        at.* = l.next;
        return;
    };
}

/// The number of the next note, to pass to `writeSince` once the child has ended.
pub fn mark() u64 {
    hold(&lock);
    defer lock.unlock();
    return count;
}

/// Writes the notes on process `pid` taken since `from` (`mark`), each line after `indent`:
/// not those on another process that crashed meanwhile, as a test running beside it.
pub fn writeSince(w: *std.Io.Writer, from: u64, pid: std.posix.pid_t, indent: []const u8) std.Io.Writer.Error!void {
    var text: [kept][note_size]u8 = undefined;
    var len: [kept]usize = undefined;
    var n: usize = 0;
    {
        hold(&lock);
        defer lock.unlock();
        var i = @max(from, count -| kept);
        while (i < count) : (i += 1) {
            const slot = i % kept;
            if (pids[slot] != pid) continue;
            @memcpy(text[n][0..lens[slot]], notes[slot][0..lens[slot]]);
            len[n] = lens[slot];
            n += 1;
        }
    }
    for (text[0..n], len[0..n]) |*t, l| {
        var lines = std.mem.tokenizeScalar(u8, t[0..l], '\n');
        while (lines.next()) |line| try w.print("{s}{s}\n", .{ indent, line });
    }
}

/// `mach_exception_raise`'s request (`EXCEPTION_DEFAULT | MACH_EXCEPTION_CODES`), packed at 4
/// as `<mach/mach_exc.defs>` gives it: the header, the body, the thread's and the task's port,
/// the NDR record, the exception and its two 64-bit codes.
const Raise = extern struct {
    bits: u32,
    size: u32,
    remote: u32,
    local: u32,
    voucher: u32,
    id: i32,
    descriptors: u32,
    thread: u32,
    thread_rest: [2]u32,
    task: u32,
    task_rest: [2]u32,
    ndr: [8]u8,
    exception: i32,
    code_count: u32,
    codes: [4]u32,

    const message_id = 2405;
    const exc_crash = 10;

    fn code(r: *const Raise, i: usize) u64 {
        return @as(u64, r.codes[2 * i + 1]) << 32 | r.codes[2 * i];
    }
};

const mach = struct {
    extern "c" fn thread_get_state(thread: u32, flavor: i32, state: *anyopaque, count: *u32) i32;
    extern "c" fn mach_vm_read_overwrite(task: u32, address: u64, size: u64, data: u64, out: *u64) i32;
    extern "c" fn pid_for_task(task: u32, pid: *c_int) i32;
    extern "c" fn proc_name(pid: c_int, buffer: *anyopaque, size: u32) c_int;
    extern "c" fn _dyld_get_shared_cache_range(size: *usize) ?*const anyopaque;
    extern "c" fn proc_pidinfo(pid: c_int, flavor: c_int, arg: u64, buffer: ?*anyopaque, size: c_int) c_int;
    /// `ARM_THREAD_STATE64`: x0–x28, fp, lr, sp, pc, cpsr and flags.
    const arm_thread_state64 = 6;
    const ArmState = extern struct { x: [29]u64, fp: u64, lr: u64, sp: u64, pc: u64, cpsr: u32, flags: u32 };
};

/// Notes the crash `message` (a message `noCrashReports` received) reports, unless it
/// is a SIGABRT (`abort()`, also after a fault a panic reports, as a stack overflow, whose
/// exception the message still carries); called before the message is destroyed, which lets the
/// process end.
fn take(message: *const anyopaque) void {
    if (builtin.os.tag != .macos) return;
    const r: *const Raise = @ptrCast(@alignCast(message));
    if (r.id != Raise.message_id or r.size < @sizeOf(Raise) or r.exception != Raise.exc_crash or r.code_count != 2) return;
    // `EXC_CRASH`'s first code: the signal (bits 24–31), the exception that raised it (20–23)
    // and that exception's code's low 20 bits; the second is that exception's own second code.
    const first = r.code(0);
    const exception: u4 = @truncate(first >> 20);
    if (first >> 24 & 0xff == @backingInt(std.posix.SIG.ABRT)) return;
    var buffer: [note_size]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    var pid: c_int = -1;
    _ = mach.pid_for_task(r.task, &pid);
    {
        hold(&loaded_lock);
        defer loaded_lock.unlock();
        describe(&w, r, pid, exception, first) catch {};
    }
    hold(&lock);
    defer lock.unlock();
    const slot: usize = @intCast(count % kept);
    @memcpy(notes[slot][0..w.end], w.buffered());
    lens[slot] = w.end;
    pids[slot] = pid;
    count += 1;
}

/// The parent of process `pid`, -1 when it has none or has ended: `pbi_ppid` of its
/// `struct proc_bsdinfo` (`PROC_PIDTBSDINFO`, `<sys/proc_info.h>`), at byte 16 of 136.
fn parentOf(pid: c_int) c_int {
    if (pid <= 0) return -1;
    var info: [136]u8 align(8) = undefined;
    if (mach.proc_pidinfo(pid, 3, 0, &info, info.len) != info.len) return -1;
    return @intCast(std.mem.readInt(u32, info[16..20], .native));
}

const exception_names = [_][]const u8{ "no exception (sent by kill or raise)", "EXC_BAD_ACCESS", "EXC_BAD_INSTRUCTION", "EXC_ARITHMETIC", "EXC_EMULATION", "EXC_SOFTWARE", "EXC_BREAKPOINT", "EXC_SYSCALL", "EXC_MACH_SYSCALL", "EXC_RPC_ALERT", "EXC_CRASH", "EXC_RESOURCE", "EXC_GUARD", "EXC_CORPSE_NOTIFY" };

fn describe(w: *std.Io.Writer, r: *const Raise, pid: c_int, exception: u4, first: u64) !void {
    var name: [64]u8 = @splat(0);
    _ = mach.proc_name(pid, &name, name.len);
    const signal: u8 = @truncate(first >> 24);
    const kind = if (exception < exception_names.len) exception_names[exception] else "exception";
    try w.print("{s} (pid {d}) crashed by signal {d}: {s}", .{ std.mem.sliceTo(&name, 0), pid, signal, kind });
    if (exception != 0) try w.print(" (code 0x{x}, 0x{x})", .{ first & 0xfffff, r.code(1) });
    try w.writeByte('\n');
    if (builtin.cpu.arch != .aarch64) return;
    var state: mach.ArmState = undefined;
    var words: u32 = @sizeOf(mach.ArmState) / 4;
    if (mach.thread_get_state(r.thread, mach.arm_thread_state64, &state, &words) != 0) return;
    var images: Images = .{ .pid = pid };
    // The newest first: a process that ended may still be watched as its pid is reused.
    var each = loaded;
    while (each) |l| : (each = l.next) if (l.pid == pid or (l.forks and parentOf(parentOf(pid)) == l.pid)) {
        var base: [8]u8 = undefined;
        if (std.c.pread(l.report, &base, 8, 8) == 8) images.loaded = .{ .base = std.mem.readInt(u64, &base, .native), .fragments = l.fragments };
        break;
    };
    defer images.deinit();
    try w.writeAll("  at ");
    try images.name(w, state.pc);
    try w.writeAll("\n  lr ");
    try images.name(w, state.lr);
    try w.writeByte('\n');
    // The frame records: each the caller's record and the return address.
    var fp = address(state.fp);
    var last = address(state.lr);
    for (0..32) |_| {
        if (fp == 0 or fp % 8 != 0) break;
        var record: [2]u64 = undefined;
        var got: u64 = 0;
        if (mach.mach_vm_read_overwrite(r.task, fp, 16, @intFromPtr(&record), &got) != 0 or got != 16) break;
        const ret = address(record[1]);
        if (ret == 0) break;
        if (ret != last) {
            try w.writeAll("  from ");
            try images.name(w, ret);
            try w.writeByte('\n');
        }
        last = ret;
        if (address(record[0]) <= fp) break;
        fp = address(record[0]);
    }
}

/// A code address without the pointer authentication bits above the 47 of an address.
fn address(word: u64) u64 {
    return word & ((1 << 47) - 1);
}

/// The images of the crashed process, named from its regions: one of the shared cache, which
/// every process maps at the same address, by `dladdr` here; one of a file by the file's
/// symbol table, mapped here once; one loaded in memory by its fragments.
const Images = struct {
    pid: c_int,
    /// The image loaded in memory, if this process sent it: where (0 before it was), and its fragments.
    loaded: ?struct { base: u64, fragments: []const image.Fragment } = null,
    path: [1024]u8 = undefined,
    file: ?[]align(std.heap.page_size_min) const u8 = null,

    fn deinit(m: *Images) void {
        if (m.file) |f| _ = std.c.munmap(f.ptr, f.len);
    }

    fn name(m: *Images, w: *std.Io.Writer, at: u64) !void {
        try w.print("0x{x}", .{at});
        // `struct proc_regionwithpathinfo` (`PROC_PIDREGIONPATHINFO`, `<sys/proc_info.h>`):
        // the region's file offset at byte 16, its address at 80, its size at 88; the path at
        // 248. It is the first region that ends past `at`, which an unmapped `at` (a wild pc or
        // return address) lies before.
        const flavor = 8;
        var info: [1272]u8 align(8) = undefined;
        if (mach.proc_pidinfo(m.pid, flavor, at, &info, info.len) != info.len) return;
        const region = std.mem.readInt(u64, info[80..88], .little);
        if (at < region or at - region >= std.mem.readInt(u64, info[88..96], .little)) return;
        const offset = std.mem.readInt(u64, info[16..24], .little);
        const path = std.mem.sliceTo(info[248..][0..1024], 0);
        if (path.len == 0) {
            // Anonymous memory: code loaded in memory, whose mapping starts with the code,
            // or the shared cache.
            if (m.loaded) |l| if (l.base != 0 and region <= l.base and l.base <= at) {
                try w.print(" test image+0x{x}", .{at - l.base});
                return inImage(w, l.fragments, at - l.base);
            };
            var size: usize = 0;
            const cache = @intFromPtr(mach._dyld_get_shared_cache_range(&size) orelse return);
            if (at < cache or at - cache >= size) return;
            var dl: std.c.dl_info = undefined;
            if (std.c.dladdr(@ptrFromInt(at), &dl) == 0) return;
            try w.print(" {s}", .{std.fs.path.basename(std.mem.span(dl.fname))});
            if (dl.sname) |s| try w.print("`{s}+0x{x}", .{ s, at - @intFromPtr(dl.saddr) });
            return;
        }
        const file_offset = at - region + offset;
        try w.print(" {s}+0x{x}", .{ std.fs.path.basename(path), file_offset });
        if (m.open(path)) |bytes| if (symbol(bytes, file_offset)) |s| try w.print(" {s}+0x{x}", .{ s.name, s.offset });
    }

    fn open(m: *Images, path: []const u8) ?[]const u8 {
        if (m.file) |f| if (std.mem.eql(u8, std.mem.sliceTo(&m.path, 0), path)) return f;
        if (path.len >= m.path.len) return null;
        m.deinit();
        m.file = null;
        @memcpy(m.path[0..path.len], path);
        m.path[path.len] = 0;
        const fd = std.c.open(@ptrCast(&m.path), .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
        if (fd < 0) return null;
        defer _ = std.c.close(fd);
        var st: std.c.Stat = undefined;
        if (std.c.fstat(fd, &st) != 0 or st.size <= 0) return null;
        const size: usize = @intCast(st.size);
        const p = std.c.mmap(null, size, .{ .READ = true }, .{ .TYPE = .PRIVATE }, fd, 0);
        if (p == std.c.MAP_FAILED) return null;
        m.file = @as([*]align(std.heap.page_size_min) const u8, @ptrCast(@alignCast(p)))[0..size];
        return m.file;
    }
};

/// Names the function of `fragments`, as `load` places them, that holds the code at `offset`:
/// the nearest symbol of its code section at or before it, as a written executable names it.
fn inImage(w: *std.Io.Writer, fragments: []const image.Fragment, offset: u64) !void {
    var each: Placement = .{ .fragments = fragments, .permissions = .code };
    const p = while (each.next() catch return) |p| {
        if (offset >= p.offset and offset - p.offset < p.size) break p;
    } else return;
    const f = fragments[p.fragment];
    const within = offset - p.offset;
    var best: ?struct { symbol: usize, offset: usize } = null;
    for (f.symbols, 0..) |sym, i| {
        if (sym.linkage == .local and sym.local_code == null) continue;
        const r = sym.range() orelse continue;
        if (r.section != p.section or r.offset > within or (best != null and r.offset <= best.?.offset)) continue;
        best = .{ .symbol = i, .offset = r.offset };
    }
    const found = best orelse return;
    try w.writeByte(' ');
    const sym = f.symbols[found.symbol];
    switch (sym.linkage) {
        .global, .exported => |d| try elf_names.write(w, d.name),
        .local => switch (f.symbols[0].linkage) {
            .global, .exported => |d| {
                try elf_names.write(w, d.name);
                try w.print("${s}.{d}", .{ sym.local_code.?.role, found.symbol });
            },
            else => try w.print("{s}.{d}.{d}", .{ sym.local_code.?.role, p.fragment, found.symbol }),
        },
        .imported => unreachable,
    }
    try w.print("+0x{x}", .{within - found.offset});
}

/// The nearest symbol at or before `file_offset` in a 64-bit Mach-O file `bytes`, and how far
/// past it the offset is.
fn symbol(bytes: []const u8, file_offset: u64) ?struct { name: []const u8, offset: u64 } {
    const r = Reader{ .bytes = bytes };
    if (r.int(u32, 0) != std.macho.MH_MAGIC_64) return null;
    const ncmds = r.int(u32, 16) orelse return null;
    var at: usize = 32;
    var vm: ?u64 = null;
    var symtab: ?usize = null;
    for (0..ncmds) |_| {
        const cmd = r.int(u32, at) orelse return null;
        const size = r.int(u32, at + 4) orelse return null;
        if (cmd == @backingInt(std.macho.LC.SEGMENT_64)) {
            const vmaddr = r.int(u64, at + 24) orelse return null;
            const fileoff = r.int(u64, at + 40) orelse return null;
            const filesize = r.int(u64, at + 48) orelse return null;
            if (file_offset >= fileoff and file_offset - fileoff < filesize) vm = vmaddr + (file_offset - fileoff);
        } else if (cmd == @backingInt(std.macho.LC.SYMTAB)) symtab = at;
        if (size == 0) return null;
        at += size;
    }
    const target = vm orelse return null;
    const table = symtab orelse return null;
    const symoff = r.int(u32, table + 8) orelse return null;
    const nsyms = r.int(u32, table + 12) orelse return null;
    const stroff = r.int(u32, table + 16) orelse return null;
    var best: ?struct { strx: u32, value: u64 } = null;
    for (0..nsyms) |i| {
        const entry = @as(usize, symoff) + i * 16;
        const kind = r.int(u8, entry + 4) orelse return null;
        if (kind & std.macho.N_STAB != 0 or kind & std.macho.N_TYPE != std.macho.N_SECT) continue;
        const value = r.int(u64, entry + 8) orelse return null;
        if (value > target or (best != null and value <= best.?.value)) continue;
        best = .{ .strx = r.int(u32, entry) orelse return null, .value = value };
    }
    const found = best orelse return null;
    const start = @as(usize, stroff) + found.strx;
    if (start >= bytes.len) return null;
    return .{ .name = std.mem.sliceTo(bytes[start..], 0), .offset = target - found.value };
}

const Reader = struct {
    bytes: []const u8,

    fn int(r: Reader, comptime T: type, at: usize) ?T {
        if (at > r.bytes.len or r.bytes.len - at < @sizeOf(T)) return null;
        return std.mem.readInt(T, r.bytes[at..][0..@sizeOf(T)], .little);
    }
};

test symbol {
    // A header, `__TEXT` from file offset 0 at 0x1_0000_0000, and two symbols: `_a` at 0x10, `_b` at 0x40.
    var bytes: [256]u8 = @splat(0);
    const put = struct {
        fn int(b: []u8, comptime T: type, at: usize, v: T) void {
            std.mem.writeInt(T, b[at..][0..@sizeOf(T)], v, .little);
        }
    }.int;
    put(&bytes, u32, 0, std.macho.MH_MAGIC_64);
    put(&bytes, u32, 16, 2);
    put(&bytes, u32, 32, @backingInt(std.macho.LC.SEGMENT_64));
    put(&bytes, u32, 36, 72);
    put(&bytes, u64, 32 + 24, 0x1_0000_0000);
    put(&bytes, u64, 32 + 48, 0x100);
    put(&bytes, u32, 104, @backingInt(std.macho.LC.SYMTAB));
    put(&bytes, u32, 108, 24);
    put(&bytes, u32, 112, 128);
    put(&bytes, u32, 116, 2);
    put(&bytes, u32, 120, 160);
    for ([_]u64{ 0x1_0000_0010, 0x1_0000_0040 }, [_]u32{ 1, 4 }, 0..) |value, strx, i| {
        put(&bytes, u32, 128 + 16 * i, strx);
        bytes[128 + 16 * i + 4] = std.macho.N_SECT;
        put(&bytes, u64, 128 + 16 * i + 8, value);
    }
    @memcpy(bytes[160..][0..7], "\x00_a\x00_b\x00");
    const in_a = symbol(&bytes, 0x24).?;
    try std.testing.expectEqualStrings("_a", in_a.name);
    try std.testing.expectEqual(0x14, in_a.offset);
    try std.testing.expectEqualStrings("_b", symbol(&bytes, 0x40).?.name);
    try std.testing.expectEqual(null, symbol(&bytes, 0x8));
    try std.testing.expectEqual(null, symbol(&bytes, 0x100));
    try std.testing.expectEqual(null, symbol(bytes[0..100], 0x24));
}

test inImage {
    // `a`'s 8 bytes of code at 0, then `b`'s 4 at 16, its last 2 a helper of its own; data between.
    const code: [8]u8 = @splat(0);
    const a: image.Fragment = .{
        .sections = &.{ .{ .permissions = .code, .alignment = .@"4", .bytes = &code }, .{ .permissions = .writable, .zero_fill = 64 } },
        .symbols = &.{.{ .linkage = .{ .global = .{ .name = .init("C", "a"), .range = .{ .section = 0, .size = 8 } } } }},
    };
    const b: image.Fragment = .{
        .sections = &.{.{ .permissions = .code, .alignment = .@"16", .bytes = code[0..4] }},
        .symbols = &.{
            .{ .linkage = .{ .global = .{ .name = .init("C", "b"), .range = .{ .section = 0, .size = 2 } } } },
            .{ .linkage = .{ .local = .{ .section = 0, .offset = 0, .size = 0 } } },
            .{ .local_code = .{ .role = "cleanup" }, .linkage = .{ .local = .{ .section = 0, .offset = 2, .size = 2 } } },
        },
    };
    var buffer: [64]u8 = undefined;
    for ([_]u64{ 4, 17, 19, 10, 20 }, [_][]const u8{ " a+0x4", " b+0x1", " b$cleanup.2+0x1", "", "" }) |offset, want| {
        var w: std.Io.Writer = .fixed(&buffer);
        try inImage(&w, &.{ a, b }, offset);
        try std.testing.expectEqualStrings(want, w.buffered());
    }
}
