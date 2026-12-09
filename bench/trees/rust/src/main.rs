// binary-trees, from the Computer Language Benchmarks Game, single-threaded: perfect
// binary trees built, walked and dropped by the million, while one long-lived tree stays
// allocated. One Box per node; dropping a tree frees every node in it.

const MIN_DEPTH: u32 = 4;
const MAX_DEPTH: u32 = 18;

/// A node holds two subtrees, or none.
struct Node {
    left: Option<Box<Node>>,
    right: Option<Box<Node>>,
}

impl Node {
    /// A perfect tree `depth` levels deep below its root: 2^(depth+1) - 1 nodes.
    fn build(depth: u32) -> Box<Node> {
        if depth == 0 {
            return Box::new(Node { left: None, right: None });
        }
        Box::new(Node {
            left: Some(Node::build(depth - 1)),
            right: Some(Node::build(depth - 1)),
        })
    }

    /// The number of nodes, counted by visiting each one.
    fn check(&self) -> u64 {
        match (&self.left, &self.right) {
            (Some(left), Some(right)) => 1 + left.check() + right.check(),
            _ => 1,
        }
    }
}

/// A stretch tree one level deeper than the deepest, dropped at once; then a tree of
/// `max_depth` kept to the end, while for each depth from `min_depth` to `max_depth` in
/// steps of 2, 2^(max_depth - depth + min_depth) trees of that depth are built, checked
/// and dropped. Returns the sum of every check.
fn binary_trees(min_depth: u32, max_depth: u32) -> u64 {
    let mut total = Node::build(max_depth + 1).check();
    let long_lived = Node::build(max_depth);
    for depth in (min_depth..=max_depth).step_by(2) {
        let iterations = 1u64 << (max_depth - depth + min_depth);
        for _ in 0..iterations {
            total += Node::build(depth).check();
        }
    }
    total + long_lived.check()
}

fn main() {
    println!("{}", binary_trees(MIN_DEPTH, MAX_DEPTH));
}
