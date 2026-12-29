package debug

import "log/slog"

func NewForTest(flag, env string, logger *slog.Logger) Debug {
	return newDebug(flag, env, func(message string) {
		logger.Info(message)
	})
}
