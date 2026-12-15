//! mandelbrot, from the Computer Language Benchmarks Game: the Mandelbrot set on a 3,001×3,001
//! grid, up to 50 iterations per pixel, written to stdout as a binary PBM image one packed row
//! at a time.

const std = @import("std");

const size = 3001;
const max_iterations = 50;

fn inSet(real: f64, imag: f64) bool {
    var zr: f64 = 0.0;
    var zi: f64 = 0.0;
    var zr_squared: f64 = 0.0;
    var zi_squared: f64 = 0.0;
    for (0..max_iterations) |_| {
        zi = 2.0 * zr * zi + imag;
        zr = zr_squared - zi_squared + real;
        zr_squared = zr * zr;
        zi_squared = zi * zi;
        if (zr_squared + zi_squared > 4.0) return false;
    }
    return true;
}

pub fn main(init: std.process.Init) !void {
    var stdout_buffer: [4096]u8 = undefined;
    var stdout_writer: std.Io.File.Writer = .initStreaming(.stdout(), init.io, &stdout_buffer);
    const stdout = &stdout_writer.interface;

    try stdout.print("P4\n{d} {d}\n", .{ size, size });
    for (0..size) |y| {
        var row: [(size + 7) / 8]u8 = @splat(0);
        const imag = 2.0 * @as(f64, @floatFromInt(y)) / size - 1.0;
        for (0..size) |x| {
            const real = 2.0 * @as(f64, @floatFromInt(x)) / size - 1.5;
            if (inSet(real, imag)) {
                row[x / 8] |= @as(u8, 0x80) >> @intCast(x % 8);
            }
        }
        try stdout.writeAll(&row);
    }
    try stdout.flush();
}
