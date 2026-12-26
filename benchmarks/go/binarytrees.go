// Benchmarks Game: Binary Trees (depth = 16) in Go.
// Every level allocates a node, the bottom one with nil children, like the C,
// Rust and Zig versions; the garbage collector frees the trees.
package main

import (
	"fmt"
	"os"
	"strconv"
)

type Node struct {
	left, right *Node
}

func makeTree(depth int) *Node {
	n := &Node{}
	if depth > 0 {
		n.left = makeTree(depth - 1)
		n.right = makeTree(depth - 1)
	}
	return n
}

func checkTree(n *Node) int {
	if n.left == nil {
		return 1
	}
	return 1 + checkTree(n.left) + checkTree(n.right)
}

func main() {
	maxDepth := 16
	if len(os.Args) > 1 {
		if v, err := strconv.Atoi(os.Args[1]); err == nil {
			maxDepth = v
		}
	}
	minDepth := 4
	if minDepth+2 > maxDepth {
		maxDepth = minDepth + 2
	}

	stretch := makeTree(maxDepth + 1)
	stretchCheck := checkTree(stretch)
	stretch = nil

	longLived := makeTree(maxDepth)

	var totalCheck int64
	for depth := minDepth; depth <= maxDepth; depth += 2 {
		iterations := 1 << (maxDepth - depth + minDepth)
		check := 0
		for i := 0; i < iterations; i++ {
			check += checkTree(makeTree(depth))
		}
		totalCheck += int64(check)
	}

	longCheck := checkTree(longLived)
	fmt.Printf("stretch=%d long=%d total=%d\n", stretchCheck, longCheck, totalCheck)
}
