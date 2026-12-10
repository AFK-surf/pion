package main

import (
	"fmt"

	"github.com/spf13/cobra"
)

func main() {
	var name string
	root := &cobra.Command{Use: "hello", Version: "0.1.0", Run: func(*cobra.Command, []string) { fmt.Println("hello " + name) }}
	root.Flags().StringVar(&name, "name", "world", "who")
	root.Execute()
}
