// encoding/json side of scripts/bench-derive-json.sh (same data and checksum as ../pion).
package main

import (
	"encoding/json"
	"fmt"
	"math"
	"os"
)

type Item struct {
	ID    int64    `json:"id"`
	Name  string   `json:"name"`
	Tags  []string `json:"tags"`
	Qty   int32    `json:"qty"`
	Note  *string  `json:"note"`
	Score float64  `json:"score"`
}

func items(n int64) []Item {
	out := make([]Item, 0, n)
	for i := int64(0); i < n; i++ {
		var note *string
		if i%2 == 0 {
			s := fmt.Sprintf("note \"%d\"", i)
			note = &s
		}
		out = append(out, Item{ID: i * 7919, Name: fmt.Sprintf("item-%d", i), Tags: []string{"red", fmt.Sprintf("t%d", i%13), "x"}, Qty: int32(i % 100), Note: note, Score: float64(i)*0.5 + 0.25})
	}
	return out
}

func fnv(s []byte) int64 {
	h := int64(-3750763034362895579)
	for _, b := range s {
		h = (h ^ int64(b)) * 1099511628211
	}
	return h
}

func main() {
	mode := "encode"
	if len(os.Args) > 1 {
		mode = os.Args[1]
	}
	data := items(20000)
	switch mode {
	case "encode":
		var total int64
		var last []byte
		for r := 0; r < 50; r++ {
			last, _ = json.Marshal(data)
			total += int64(len(last))
		}
		fmt.Printf("bytes=%d fnv=%d\n", total, fnv(last))
	case "decode":
		text, _ := json.Marshal(data)
		var sum int64
		for r := 0; r < 50; r++ {
			var back []Item
			if err := json.Unmarshal(text, &back); err != nil {
				panic(err)
			}
			for _, it := range back {
				n := int64(0)
				if it.Note != nil {
					n = int64(len(*it.Note))
				}
				sum += it.ID + int64(it.Qty) + int64(len(it.Name)) + int64(len(it.Tags)) + n + int64(it.Score*4.0)
			}
		}
		fmt.Printf("sum=%d\n", sum)
	default:
		xs := make([]float64, 200000)
		for i := range xs {
			xs[i] = float64(float64(i)*1.37) + 0.001 // explicit conversion: no FMA fusion (arm64)
		}
		var acc int64
		for r := 0; r < 10; r++ {
			text, _ := json.Marshal(xs)
			var back []float64
			if err := json.Unmarshal(text, &back); err != nil {
				panic(err)
			}
			acc += int64(len(text))
			for _, d := range back {
				acc ^= int64(math.Float64bits(d))
			}
		}
		fmt.Printf("acc=%d\n", acc)
	}
}
