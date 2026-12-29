// Package cmd 提供容器命令。
/*
Copyright © 2022 NAME HERE <EMAIL ADDRESS>
*/
package cmd

import (
	"fmt"
	"io"
	"log/slog"
	"os"
	"strings"

	"github.com/spf13/cobra"

	"github.com/exfly/bmc/pkg/errors"

	"github.com/exfly/bmc"
)

func newRootCommand(logger *slog.Logger) *cobra.Command {
	command := &cobra.Command{
		Use:   "bmc",
		Short: "A brief description of your application",
		Long: `A longer description that spans multiple lines and likely contains
examples and usage of using your application. For example:

Cobra is a CLI library for Go that empowers applications.
This application is a tool to generate the needed files
to quickly create a Cobra application.`,
		PersistentPreRunE: func(cmd *cobra.Command, _ []string) error {
			logger.InfoContext(cmd.Context(), bmc.Version)
			return nil
		},
		Version: bmc.Version,
	}
	command.AddCommand(newRunCommand(runDependencies{}))
	for _, name := range []string{"ps", stopCommand, "rm"} {
		command.AddCommand(newLifecycleCommand(name, runDependencies{}))
	}
	return command
}

// Execute 构造并执行独立命令，保留容器入口和退出码。
func Execute() {
	if strings.HasPrefix(os.Args[0], "/.bmc-exec-") {
		os.Exit(execContainer(os.Args[1:]))
	}
	execute(newRootCommand(slog.Default()))
}

func execute(command *cobra.Command) {
	command.SilenceErrors = true
	if err := command.Execute(); err != nil {
		fmt.Fprint(command.ErrOrStderr(), "Error: ")
		printError(command.ErrOrStderr(), errors.Wrap(err))
		os.Exit(exitCode(err))
	}
}

func printError(output io.Writer, err error) {
	fmt.Fprintln(output, err)
	if stack := errors.Stacktrace(err); stack != "" {
		fmt.Fprintln(output, stack)
	}
}
