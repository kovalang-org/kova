// binary-trees, from the Computer Language Benchmarks Game, single-threaded: perfect binary
// trees built, walked and dropped by the million, while one long-lived tree stays allocated.
// One std::unique_ptr per node; dropping a tree frees every node in it.
#include <cstdint>
#include <iostream>
#include <memory>

namespace {

// A node holds two subtrees, or none.
struct Node {
    std::unique_ptr<Node> left;
    std::unique_ptr<Node> right;
};

// A perfect tree `depth` levels deep below its root: 2^(depth+1) - 1 nodes.
std::unique_ptr<Node> build(int depth) {
    auto node = std::make_unique<Node>();
    if (depth > 0) {
        node->left = build(depth - 1);
        node->right = build(depth - 1);
    }
    return node;
}

// The number of nodes, counted by visiting each one.
std::uint64_t check(const Node& node) {
    if (node.left && node.right) {
        return 1 + check(*node.left) + check(*node.right);
    }
    return 1;
}

// A stretch tree one level deeper than the deepest, dropped at once; then a tree of `max_depth`
// kept to the end, while for each depth from `min_depth` to `max_depth` in steps of 2,
// 2^(max_depth - depth + min_depth) trees of that depth are built, checked and dropped. Returns
// the sum of every check.
std::uint64_t binary_trees(int min_depth, int max_depth) {
    std::uint64_t total = check(*build(max_depth + 1));
    auto long_lived = build(max_depth);
    for (int depth = min_depth; depth <= max_depth; depth += 2) {
        std::uint64_t iterations = std::uint64_t{1} << (max_depth - depth + min_depth);
        for (std::uint64_t i = 0; i < iterations; ++i) {
            total += check(*build(depth));
        }
    }
    return total + check(*long_lived);
}

}  // namespace

int main() {
    constexpr int min_depth = 4;
    constexpr int max_depth = 18;
    std::cout << binary_trees(min_depth, max_depth) << '\n';
}
