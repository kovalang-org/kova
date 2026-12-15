//! binary-trees, from the Computer Language Benchmarks Game, single-threaded: perfect binary
//! trees built, walked and dropped by the million, while one long-lived tree stays allocated.
//! One allocation per node; destroying a tree frees every node in it.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// A node holds two subtrees, or none. Two optional pointers make a 16-byte node; an optional
/// pair of pointers, which says "both or none" in the type, makes a 24-byte one, which the
/// allocator rounds up to 32, and took a fifth more CPU time.
const Node = struct {
    left: ?*Node = null,
    right: ?*Node = null,

    /// A perfect tree `depth` levels deep below its root: 2^(depth+1) - 1 nodes.
    fn build(gpa: Allocator, depth: u32) Allocator.Error!*Node {
        const node = try gpa.create(Node);
        errdefer gpa.destroy(node);
        if (depth == 0) {
            node.* = .{};
        } else {
            const left = try build(gpa, depth - 1);
            errdefer left.destroy(gpa);
            node.* = .{ .left = left, .right = try build(gpa, depth - 1) };
        }
        return node;
    }

    /// Frees the node and every node below it.
    fn destroy(self: *Node, gpa: Allocator) void {
        if (self.left) |left| left.destroy(gpa);
        if (self.right) |right| right.destroy(gpa);
        gpa.destroy(self);
    }

    /// The number of nodes, counted by visiting each one.
    fn check(self: *const Node) u64 {
        const left = self.left orelse return 1;
        return 1 + left.check() + self.right.?.check();
    }
};

/// Builds a tree, checks it and frees it.
fn checkNew(gpa: Allocator, depth: u32) !u64 {
    const tree = try Node.build(gpa, depth);
    defer tree.destroy(gpa);
    return tree.check();
}

/// A stretch tree one level deeper than the deepest, dropped at once; then a tree of
/// `max_depth` kept to the end, while for each depth from `min_depth` to `max_depth` in steps
/// of 2, 2^(max_depth - depth + min_depth) trees of that depth are built, checked and dropped.
/// Returns the sum of every check.
fn binaryTrees(gpa: Allocator, min_depth: u32, max_depth: u32) !u64 {
    var total = try checkNew(gpa, max_depth + 1);
    const long_lived = try Node.build(gpa, max_depth);
    defer long_lived.destroy(gpa);
    var depth = min_depth;
    while (depth <= max_depth) : (depth += 2) {
        const iterations = @as(u64, 1) << @intCast(max_depth - depth + min_depth);
        for (0..iterations) |_| {
            total += try checkNew(gpa, depth);
        }
    }
    return total + long_lived.check();
}

pub fn main(init: std.process.Init) !void {
    const total = try binaryTrees(std.heap.smp_allocator, 4, 18);

    var stdout_buffer: [64]u8 = undefined;
    var stdout_writer: std.Io.File.Writer = .initStreaming(.stdout(), init.io, &stdout_buffer);
    const stdout = &stdout_writer.interface;
    try stdout.print("{d}\n", .{total});
    try stdout.flush();
}
