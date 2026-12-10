package main

import (
	"fmt"
	"net/http"
)

func main() {
	r, err := http.Get("https://example.com/")
	if err != nil {
		panic(err)
	}
	fmt.Println("hello", r.StatusCode)
}
