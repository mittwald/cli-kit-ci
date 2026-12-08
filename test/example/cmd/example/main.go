// Command example is the smallest CLI the cli-kit-ci components are tested
// with: it has a version and shell completion, like the tools that use them.
package main

import (
	"fmt"
	"os"

	"github.com/mittwald/cli-kit/buildinfo"
	"github.com/mittwald/cli-kit/cobrax"
	"github.com/spf13/cobra"
)

func main() {
	if err := newRoot().Execute(); err != nil {
		os.Exit(1)
	}
}

func newRoot() *cobra.Command {
	root := &cobra.Command{
		Use:   "example",
		Short: "Example command-line tool for the cli-kit-ci self-test",
		RunE: func(cmd *cobra.Command, _ []string) error {
			_, err := fmt.Fprintln(cmd.OutOrStdout(), "hello from", buildinfo.Get().String())
			return err
		},
	}
	cobrax.AddColorFlag(root, "when to use color: auto, always or never")
	cobrax.SetVersion(root, buildinfo.Get())
	root.AddCommand(cobrax.NewVersionCommand(buildinfo.Get()))
	cobrax.NoFileCompletions(root)
	cobrax.HardenCompletion(root)
	return root
}
