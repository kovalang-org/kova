// binary-trees, from the Computer Language Benchmarks Game, single-threaded: perfect
// binary trees built, walked and dropped by the million, while one long-lived tree stays
// allocated. Nodes are pointers; the garbage collector frees them.
package main

import "fmt"

const (
	minDepth = 4
	maxDepth = 18
)

// Node holds two subtrees, or none (both nil).
type Node struct {
	left, right *Node
}

// build returns a perfect tree depth levels deep below its root: 2^(depth+1) - 1 nodes.
func build(depth int) *Node {
	if depth == 0 {
		return &Node{}
	}
	return &Node{left: build(depth - 1), right: build(depth - 1)}
}

// check returns the number of nodes, counted by visiting each one.
func (n *Node) check() uint64 {
	if n.left == nil {
		return 1
	}
	return 1 + n.left.check() + n.right.check()
}

// binaryTrees builds a stretch tree one level deeper than the deepest and drops it; then
// a tree of maxDepth kept to the end, while for each depth from minDepth to maxDepth in
// steps of 2, 2^(maxDepth - depth + minDepth) trees of that depth are built, checked and
// dropped. It returns the sum of every check.
func binaryTrees(minDepth, maxDepth int) uint64 {
	total := build(maxDepth + 1).check()
	longLived := build(maxDepth)
	for depth := minDepth; depth <= maxDepth; depth += 2 {
		iterations := 1 << (maxDepth - depth + minDepth)
		for i := 0; i < iterations; i++ {
			total += build(depth).check()
		}
	}
	return total + longLived.check()
}

func main() {
	fmt.Println(binaryTrees(minDepth, maxDepth))
}
