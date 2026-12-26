package main

import (
	"flag"
	"fmt"
)

func main() {
	name := flag.String("name", "world", "who")
	flag.Parse()
	fmt.Println("hello " + *name)
}
