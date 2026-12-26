// relman-min (SPEC.md) with cobra and net/http.
package main

import (
	"fmt"
	"os"

	"github.com/spf13/cobra"
)

func main() {
	var asJSON bool
	code := exitCode(0)
	root := &cobra.Command{Use: "relman-min", Version: "0.1.0", SilenceUsage: true, SilenceErrors: false}
	root.SetVersionTemplate("relman-min {{.Version}}\n")
	root.PersistentFlags().BoolVar(&asJSON, "json", false, "print JSON instead of text")
	root.Flags().BoolP("version", "V", false, "print the version")
	root.RunE = func(c *cobra.Command, a []string) error { return fmt.Errorf("a command is required") }
	var token, output string
	apiCmd := &cobra.Command{Use: "api <URL>", Short: "GET a URL and print the body", Args: cobra.ExactArgs(1), Run: func(c *cobra.Command, a []string) {
		if !c.Flags().Changed("token") {
			token = os.Getenv("RELMAN_TOKEN")
		}
		code = api(asJSON, a[0], token)
	}}
	apiCmd.Flags().StringVar(&token, "token", "", "bearer token (env RELMAN_TOKEN)")
	dlCmd := &cobra.Command{Use: "download <URL>", Short: "Stream a URL into a file", Args: cobra.ExactArgs(1), Run: func(c *cobra.Command, a []string) {
		code = download(asJSON, a[0], output)
	}}
	dlCmd.Flags().StringVarP(&output, "output", "o", "", "file to write")
	dlCmd.MarkFlagRequired("output")
	cfgCmd := &cobra.Command{Use: "config <KEY> [VALUE]", Short: "Read or set a config key", Args: cobra.RangeArgs(1, 2), Run: func(c *cobra.Command, a []string) {
		var v *string
		if len(a) == 2 {
			v = &a[1]
		}
		code = config(asJSON, a[0], v)
	}}
	runCmd := &cobra.Command{Use: "run -- <COMMAND>...", Short: "Run a command and exit with its code", Args: func(c *cobra.Command, a []string) error {
		if c.ArgsLenAtDash() != 0 || len(a) == 0 {
			return cobra.MinimumNArgs(1)(c, nil)
		}
		return nil
	}, Run: func(c *cobra.Command, a []string) {
		code = run(asJSON, a)
	}}
	root.AddCommand(apiCmd, dlCmd, cfgCmd, runCmd)
	if err := root.Execute(); err != nil {
		os.Exit(2)
	}
	os.Exit(int(code))
}
