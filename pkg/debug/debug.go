package debug

import (
	"fmt"
	"log/slog"
	"os"
	"slices"
	"strings"
)

type Debug func(format string, v ...any)

func Init(flag string) Debug {
	return newDebug(flag, os.Getenv("DEBUG"), func(message string) {
		logger := slog.Default()
		logger.Info(message)
	})
}

func newDebug(flag, env string, logMessage func(string)) Debug {
	enabled := slices.Contains(strings.Split(env, ","), flag)
	return func(format string, v ...any) {
		if enabled {
			logMessage(fmt.Sprintf(format, v...))
		}
	}
}
