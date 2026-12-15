// binary-trees, from the Computer Language Benchmarks Game, single-threaded: perfect
// binary trees built, walked and dropped by the million, while one long-lived tree stays
// allocated. One Box per subtree; dropping a tree frees every node in it.

const MIN_DEPTH: u32 = 4;
const MAX_DEPTH: u32 = 18;

/// A tree is a leaf, or a node of two subtrees, each in its own Box.
enum Tree {
    Leaf,
    Node(Box<Tree>, Box<Tree>),
}

impl Tree {
    /// A perfect tree `depth` levels deep below its root: 2^(depth+1) - 1 nodes.
    fn build(depth: u32) -> Tree {
        if depth == 0 {
            return Tree::Leaf;
        }
        Tree::Node(
            Box::new(Tree::build(depth - 1)),
            Box::new(Tree::build(depth - 1)),
        )
    }

    /// The number of nodes, counted by visiting each one.
    fn check(&self) -> u64 {
        match self {
            Tree::Leaf => 1,
            Tree::Node(left, right) => 1 + left.check() + right.check(),
        }
    }
}

/// A stretch tree one level deeper than the deepest, dropped at once; then a tree of
/// `max_depth` kept to the end, while for each depth from `min_depth` to `max_depth` in
/// steps of 2, 2^(max_depth - depth + min_depth) trees of that depth are built, checked
/// and dropped. Returns the sum of every check.
fn binary_trees(min_depth: u32, max_depth: u32) -> u64 {
    let mut total = Tree::build(max_depth + 1).check();
    let long_lived = Tree::build(max_depth);
    for depth in (min_depth..=max_depth).step_by(2) {
        let iterations = 1u64 << (max_depth - depth + min_depth);
        for _ in 0..iterations {
            total += Tree::build(depth).check();
        }
    }
    total + long_lived.check()
}

fn main() {
    println!("{}", binary_trees(MIN_DEPTH, MAX_DEPTH));
}
