//! spectral-norm, from the Computer Language Benchmarks Game: the spectral norm of an infinite
//! matrix, truncated to 3,200×3,200, by ten rounds of the power method. Prints the norm and the
//! first component of the final vector.

const std = @import("std");

const size = 3200;

fn matrixEntry(row: usize, col: usize) f64 {
    const diagonal = row + col;
    return 1.0 / @as(f64, @floatFromInt(diagonal * (diagonal + 1) / 2 + row + 1));
}

fn multiply(in: []const f64, out: []f64) void {
    for (out, 0..) |*slot, row| {
        var sum: f64 = 0.0;
        for (in, 0..) |value, col| {
            sum += matrixEntry(row, col) * value;
        }
        slot.* = sum;
    }
}

fn multiplyTranspose(in: []const f64, out: []f64) void {
    for (out, 0..) |*slot, row| {
        var sum: f64 = 0.0;
        for (in, 0..) |value, col| {
            sum += matrixEntry(col, row) * value;
        }
        slot.* = sum;
    }
}

fn multiplyAtA(in: []const f64, out: []f64, intermediate: []f64) void {
    multiply(in, intermediate);
    multiplyTranspose(intermediate, out);
}

pub fn main(init: std.process.Init) !void {
    var u: [size]f64 = @splat(1.0);
    var v: [size]f64 = @splat(0.0);
    var intermediate: [size]f64 = @splat(0.0);
    for (0..10) |_| {
        multiplyAtA(&u, &v, &intermediate);
        multiplyAtA(&v, &u, &intermediate);
    }
    var uv: f64 = 0.0;
    var vv: f64 = 0.0;
    for (u, v) |a, b| {
        uv += a * b;
        vv += b * b;
    }

    var stdout_buffer: [64]u8 = undefined;
    var stdout_writer: std.Io.File.Writer = .initStreaming(.stdout(), init.io, &stdout_buffer);
    const stdout = &stdout_writer.interface;
    try stdout.print("{d:.9}\n{d:.9}\n", .{ @sqrt(uv / vv), u[0] });
    try stdout.flush();
}
