//! Sieve of Eratosthenes for the primes below `limit`, a few rounds from scratch. Prints the
//! sum over the rounds of the number of primes plus their sum. The flags are a
//! `std.bit_set.Dynamic`, one bit each: a slice of `bool`, a byte each, took over twice the
//! CPU time.

const std = @import("std");
const Allocator = std.mem.Allocator;

const limit = 50_000_000;
const rounds = 4;

/// Marks which numbers below `n` are prime: bit `i` says whether `i` is. Each prime `p` crosses
/// out its multiples from `p * p` on, as the smaller ones were crossed out by a smaller prime.
/// The caller owns the returned set.
fn sieve(gpa: Allocator, n: usize) !std.bit_set.Dynamic {
    var is_prime: std.bit_set.Dynamic = try .initFull(gpa, n);
    is_prime.unset(0);
    is_prime.unset(1);
    var p: usize = 2;
    while (p * p < n) : (p += 1) {
        if (is_prime.isSet(p)) {
            var multiple = p * p;
            while (multiple < n) : (multiple += p) {
                is_prime.unset(multiple);
            }
        }
    }
    return is_prime;
}

/// The number of primes the sieve marked, plus their sum.
fn countPlusSum(is_prime: *const std.bit_set.Dynamic) u64 {
    var count: u64 = 0;
    var sum: u64 = 0;
    var it = is_prime.iterator(.{});
    while (it.next()) |i| {
        count += 1;
        sum += i;
    }
    return count + sum;
}

pub fn main(init: std.process.Init) !void {
    const gpa = std.heap.smp_allocator;
    var checksum: u64 = 0;
    for (0..rounds) |_| {
        var is_prime = try sieve(gpa, limit);
        defer is_prime.deinit(gpa);
        checksum += countPlusSum(&is_prime);
    }

    var stdout_buffer: [64]u8 = undefined;
    var stdout_writer: std.Io.File.Writer = .initStreaming(.stdout(), init.io, &stdout_buffer);
    const stdout = &stdout_writer.interface;
    try stdout.print("{d}\n", .{checksum});
    try stdout.flush();
}
