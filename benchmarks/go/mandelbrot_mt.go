// Benchmarks Game: Mandelbrot (4000 x 4000, 50 iterations) on 1 or N goroutines in Go.
// float64() around each product keeps Go from fusing it into an FMA on arm64
// (see nbody.go), so the checksum matches the other languages bit for bit.
package main

import (
	"fmt"
	"os"
	"strconv"
	"sync"
)

func computeStripe(n, yStart, yEnd int) (int, int) {
	invN := 2.0 / float64(n)
	inSet := 0
	xhash := 0
	for y := yStart; y < yEnd; y++ {
		ci := float64(float64(y)*invN) - 1.0
		rowH := 0
		byteAcc := 0
		bitNum := 0
		for x := 0; x < n; x++ {
			cr := float64(float64(x)*invN) - 1.5
			zr, zi := 0.0, 0.0
			escaped := false
			for iter := 0; iter < 50; iter++ {
				tr := float64(zr*zr) - float64(zi*zi) + cr
				ti := float64(2.0*zr*zi) + ci
				zr = tr
				zi = ti
				if float64(zr*zr)+float64(zi*zi) > 4.0 {
					escaped = true
					break
				}
			}
			byteAcc <<= 1
			if !escaped {
				byteAcc |= 1
				inSet++
			}
			bitNum++
			if bitNum == 8 {
				rowH = (rowH*31 + byteAcc) & 0x3fffffff
				byteAcc = 0
				bitNum = 0
			}
		}
		if bitNum > 0 {
			byteAcc <<= 8 - bitNum
			rowH = (rowH*31 + byteAcc) & 0x3fffffff
		}
		rowMix := (rowH ^ ((y * 2654435) & 0x3fffffff)) & 0x3fffffff
		xhash ^= rowMix
	}
	return inSet, xhash
}

func main() {
	threads := 1
	n := 4000
	if len(os.Args) > 1 {
		if v, err := strconv.Atoi(os.Args[1]); err == nil {
			threads = v
		}
	}
	if len(os.Args) > 2 {
		if v, err := strconv.Atoi(os.Args[2]); err == nil {
			n = v
		}
	}
	if threads < 1 {
		threads = 1
	}
	if threads > 64 {
		threads = 64
	}

	if threads == 1 {
		inSet, xhash := computeStripe(n, 0, n)
		fmt.Printf("%d %d\n", inSet, xhash)
		return
	}

	inSets := make([]int, threads)
	xhashes := make([]int, threads)
	var wg sync.WaitGroup
	for t := 0; t < threads; t++ {
		wg.Add(1)
		go func(t int) {
			defer wg.Done()
			inSets[t], xhashes[t] = computeStripe(n, (n*t)/threads, (n*(t+1))/threads)
		}(t)
	}
	wg.Wait()

	totalInSet, totalXhash := 0, 0
	for t := 0; t < threads; t++ {
		totalInSet += inSets[t]
		totalXhash ^= xhashes[t]
	}
	fmt.Printf("%d %d\n", totalInSet, totalXhash)
}
