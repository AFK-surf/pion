// relman-min (SPEC.md) with the standard library only: flag and net/http.
package main

import (
	"flag"
	"fmt"
	"io"
	"os"
)

const usage = "usage: relman-min [--json] api <URL> [--token <TOKEN>] | download <URL> -o <FILE> | config <KEY> [<VALUE>] | run -- <COMMAND>..."

func bad() {
	fmt.Fprintln(os.Stderr, usage)
	os.Exit(2)
}

// parse accepts flags before and after the positional arguments.
func parse(fs *flag.FlagSet, args []string) []string {
	fs.SetOutput(io.Discard)
	var pos []string
	for {
		if err := fs.Parse(args); err != nil {
			bad()
		}
		args = fs.Args()
		if len(args) == 0 {
			return pos
		}
		if args[0] == "--" {
			return append(pos, args...)
		}
		pos = append(pos, args[0])
		args = args[1:]
	}
}

func main() {
	root := flag.NewFlagSet("relman-min", flag.ContinueOnError)
	asJSON := root.Bool("json", false, "")
	version := root.Bool("version", false, "")
	root.BoolVar(version, "V", false, "")
	help := root.Bool("help", false, "")
	root.BoolVar(help, "h", false, "")
	root.SetOutput(io.Discard)
	if err := root.Parse(os.Args[1:]); err != nil {
		bad()
	}
	if *version {
		fmt.Println("relman-min 0.1.0")
		return
	}
	if *help {
		fmt.Println(usage)
		return
	}
	args := root.Args()
	if len(args) == 0 {
		bad()
	}
	sub := flag.NewFlagSet(args[0], flag.ContinueOnError)
	sub.BoolVar(asJSON, "json", *asJSON, "")
	switch args[0] {
	case "api":
		token := sub.String("token", "", "")
		pos := parse(sub, args[1:])
		if len(pos) != 1 {
			bad()
		}
		t := *token
		set := false
		sub.Visit(func(f *flag.Flag) { set = set || f.Name == "token" })
		if !set {
			t = os.Getenv("RELMAN_TOKEN")
		}
		os.Exit(int(api(*asJSON, pos[0], t)))
	case "download":
		out := sub.String("o", "", "")
		pos := parse(sub, args[1:])
		if len(pos) != 1 || *out == "" {
			bad()
		}
		os.Exit(int(download(*asJSON, pos[0], *out)))
	case "config":
		pos := parse(sub, args[1:])
		if len(pos) < 1 || len(pos) > 2 {
			bad()
		}
		var v *string
		if len(pos) == 2 {
			v = &pos[1]
		}
		os.Exit(int(config(*asJSON, pos[0], v)))
	case "run":
		rest := args[1:]
		for len(rest) > 0 && rest[0] == "--json" {
			*asJSON = true
			rest = rest[1:]
		}
		if len(rest) < 2 || rest[0] != "--" {
			bad()
		}
		os.Exit(int(run(*asJSON, rest[1:])))
	default:
		bad()
	}
}
