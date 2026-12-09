//! A pseudo-terminal on Linux and macOS: the side the case runner holds (the master),
//! typing into it, reading what it shows and its mode.
const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const posix = std.posix;
const Io = std.Io;

/// What macOS's C library has for a pseudo-terminal and `std.c` doesn't declare. `ioctl`'s
/// request is an `unsigned long` there, as `TIOCSWINSZ`'s high bit needs.
const darwin = struct {
    extern "c" fn grantpt(fd: c_int) c_int;
    extern "c" fn unlockpt(fd: c_int) c_int;
    extern "c" fn ptsname_r(fd: c_int, buf: [*]u8, len: usize) c_int;
    extern "c" fn ioctl(fd: c_int, request: c_ulong, ...) c_int;
    const TIOCSWINSZ: c_ulong = 0x80087467;
};

pub const Pty = struct {
    master: Io.File,
    /// The program's side, open: the caller closes it once the program holds it, so a read
    /// sees the end when the program's last holder closes it.
    side: Io.File,

    pub const Mode = TerminalMode;

    /// A new terminal of `rows` by `columns`, its program's side open.
    pub fn open(io: Io, rows: u16, columns: u16) !Pty {
        const master = try Io.Dir.cwd().openFile(io, "/dev/ptmx", .{ .mode = .read_write });
        errdefer master.close(io);
        const m = master.handle;
        var name: [128]u8 = undefined;
        const path = switch (builtin.os.tag) {
            .linux => path: {
                var unlock: c_int = 0;
                var number: c_uint = 0;
                if (linux.errno(linux.ioctl(m, linux.T.IOCSPTLCK, @intFromPtr(&unlock))) != .SUCCESS) return error.NoPseudoTerminal;
                if (linux.errno(linux.ioctl(m, linux.T.IOCGPTN, @intFromPtr(&number))) != .SUCCESS) return error.NoPseudoTerminal;
                break :path try std.fmt.bufPrint(&name, "/dev/pts/{d}", .{number});
            },
            .macos => path: {
                if (darwin.grantpt(m) != 0 or darwin.unlockpt(m) != 0 or darwin.ptsname_r(m, &name, name.len) != 0) return error.NoPseudoTerminal;
                break :path std.mem.sliceTo(&name, 0);
            },
            else => return error.NoPseudoTerminal,
        };
        const side = try Io.Dir.cwd().openFile(io, path, .{ .mode = .read_write });
        // Set once the side is open: macOS refuses it before.
        const size: posix.winsize = .{ .row = rows, .col = columns, .xpixel = 0, .ypixel = 0 };
        switch (builtin.os.tag) {
            .linux => _ = linux.ioctl(m, linux.T.IOCSWINSZ, @intFromPtr(&size)),
            .macos => _ = darwin.ioctl(m, darwin.TIOCSWINSZ, &size),
            else => unreachable,
        }
        return .{ .master = master, .side = side };
    }

    pub fn close(p: Pty, io: Io) void {
        p.master.close(io);
    }

    /// The terminal's mode, the program's side's, once it is open.
    pub fn mode(p: Pty) !TerminalMode {
        return .{ .t = try posix.tcgetattr(p.master.handle) };
    }

    /// What the terminal shows within `ms` milliseconds, into `buf`: null when nothing came,
    /// 0 when every holder of the program's side has closed it.
    pub fn read(p: Pty, buf: []u8, ms: i32) !?usize {
        var fds = [_]posix.pollfd{.{ .fd = p.master.handle, .events = posix.POLL.IN, .revents = 0 }};
        if (try posix.poll(&fds, ms) == 0) return null;
        return posix.read(p.master.handle, buf) catch |err| switch (err) {
            error.InputOutput => 0,
            else => |e| e,
        };
    }

    /// Types `keys`, as far as the terminal takes them.
    pub fn write(p: Pty, keys: []const u8) void {
        var done: usize = 0;
        while (done < keys.len) {
            const k = posix.system.write(p.master.handle, keys[done..].ptr, keys.len - done);
            if (posix.errno(k) != .SUCCESS) break;
            done += @intCast(k);
        }
    }
};

pub const TerminalMode = struct {
    t: posix.termios,

    /// Whether input comes a line at a time.
    pub fn lines(m: TerminalMode) bool {
        return m.t.lflag.ICANON;
    }

    pub fn echo(m: TerminalMode) bool {
        return m.t.lflag.ECHO;
    }

    /// Whether `a` and `b` are the mode a person meets: echo, lines, signals, what the
    /// output's `\n` does, the keys that edit a line; not the line's speed, which C's
    /// `tcsetattr` may write out where the terminal had it implicit, the same.
    pub fn same(a: TerminalMode, b: TerminalMode) bool {
        return flags(a.t.iflag) == flags(b.t.iflag) and flags(a.t.oflag) == flags(b.t.oflag) and
            flags(a.t.lflag) == flags(b.t.lflag) and std.mem.eql(u8, &a.t.cc, &b.t.cc);
    }

    fn flags(f: anytype) @Int(.unsigned, @bitSizeOf(@TypeOf(f))) {
        return @bitCast(f);
    }
};
