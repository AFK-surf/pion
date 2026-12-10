// Benchmarks Game: Fannkuch-Redux (N = 10) in Go.
package main

import (
	"fmt"
	"os"
	"strconv"
)

func main() {
	n := 10
	if len(os.Args) > 1 {
		if v, err := strconv.Atoi(os.Args[1]); err == nil {
			n = v
		}
	}
	perm := make([]int32, n)
	perm1 := make([]int32, n+1)
	count := make([]int32, n+1)
	for i := 0; i < n; i++ {
		perm1[i] = int32(i)
	}

	maxFlips := 0
	checksum := 0
	permCount := 0
	r := n

	for {
		for r != 1 {
			count[r-1] = int32(r)
			r--
		}

		copy(perm, perm1[:n])

		flips := 0
		k := int(perm[0])
		for k != 0 {
			k2 := (k + 1) >> 1
			for i := 0; i < k2; i++ {
				perm[i], perm[k-i] = perm[k-i], perm[i]
			}
			flips++
			k = int(perm[0])
		}

		if flips > maxFlips {
			maxFlips = flips
		}
		if permCount&1 == 0 {
			checksum += flips
		} else {
			checksum -= flips
		}
		permCount++

		for {
			if r == n {
				fmt.Printf("%d %d\n", checksum, maxFlips)
				return
			}
			perm0 := perm1[0]
			for i := 0; i < r; i++ {
				perm1[i] = perm1[i+1]
			}
			perm1[r] = perm0
			count[r]--
			if count[r] > 0 {
				break
			}
			r++
		}
	}
}
