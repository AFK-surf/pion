// String-keyed map (100,000 keys) + strings.Builder checksum in Go.
package main

import (
	"fmt"
	"os"
	"strconv"
	"strings"
)

func main() {
	n := 100000
	if len(os.Args) > 1 {
		if v, err := strconv.Atoi(os.Args[1]); err == nil {
			n = v
		}
	}

	m := make(map[string]int)
	for i := 0; i < n; i++ {
		tag := (i * 2654435) & 0xffff
		key := "k_" + strconv.Itoa(i) + "_" + strconv.Itoa(tag)
		m[key] = (i*7 + 13) & 0x3fffffff
	}

	hits := 0
	valSum := 0
	for round := 0; round < 2; round++ {
		for i := 0; i < n; i++ {
			tag := (i * 2654435) & 0xffff
			key := "k_" + strconv.Itoa(i) + "_" + strconv.Itoa(tag)
			if v, ok := m[key]; ok {
				hits++
				valSum = (valSum + v) & 0x3fffffff
			}
			miss := "miss_" + strconv.Itoa(i)
			if v, ok := m[miss]; ok {
				hits++
				valSum = (valSum + v) & 0x3fffffff
			}
		}
	}

	var sb strings.Builder
	for i := 0; i < n; i += 10 {
		tag := (i * 2654435) & 0xffff
		key := "k_" + strconv.Itoa(i) + "_" + strconv.Itoa(tag)
		if v, ok := m[key]; ok {
			sb.WriteString(key)
			sb.WriteByte('=')
			sb.WriteString(strconv.Itoa(v))
			sb.WriteByte(';')
		}
	}

	out := sb.String()
	sbHash := 0
	for i := 0; i < len(out); i++ {
		sbHash = (sbHash*31 + int(out[i])) & 0x3fffffff
	}

	fmt.Printf("%d %d %d %d\n", hits, valSum, len(out), sbHash)
}
