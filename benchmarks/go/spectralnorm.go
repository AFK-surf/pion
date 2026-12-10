// Benchmarks Game: Spectral Norm (N = 2000) in Go.
// float64() around each product keeps Go from fusing it into an FMA on arm64
// (see nbody.go), so the checksum matches the other languages bit for bit.
package main

import (
	"fmt"
	"math"
	"os"
	"strconv"
)

func evalA(i, j int) float64 {
	ij := i + j
	return 1.0 / float64(ij*(ij+1)/2+i+1)
}

func evalATimesU(n int, u, au []float64) {
	for i := 0; i < n; i++ {
		sum := 0.0
		for j := 0; j < n; j++ {
			sum += float64(evalA(i, j) * u[j])
		}
		au[i] = sum
	}
}

func evalAtTimesU(n int, u, au []float64) {
	for i := 0; i < n; i++ {
		sum := 0.0
		for j := 0; j < n; j++ {
			sum += float64(evalA(j, i) * u[j])
		}
		au[i] = sum
	}
}

func evalAtATimesU(n int, u, atau, tmp []float64) {
	evalATimesU(n, u, tmp)
	evalAtTimesU(n, tmp, atau)
}

func main() {
	n := 2000
	if len(os.Args) > 1 {
		if v, err := strconv.Atoi(os.Args[1]); err == nil {
			n = v
		}
	}
	u := make([]float64, n)
	v := make([]float64, n)
	tmp := make([]float64, n)
	for i := range u {
		u[i] = 1.0
	}
	for i := 0; i < 10; i++ {
		evalAtATimesU(n, u, v, tmp)
		evalAtATimesU(n, v, u, tmp)
	}
	vBv, vv := 0.0, 0.0
	for i := 0; i < n; i++ {
		vBv += float64(u[i] * v[i])
		vv += float64(v[i] * v[i])
	}
	fmt.Printf("%.9f\n", math.Sqrt(vBv/vv))
}
