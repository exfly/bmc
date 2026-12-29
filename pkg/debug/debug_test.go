package debug_test

import (
	"bytes"
	"log/slog"
	"os"
	"os/exec"
	"strings"
	"testing"

	"github.com/stretchr/testify/require"

	"github.com/exfly/bmc/pkg/debug"
)

func TestInit(t *testing.T) {
	t.Parallel()
	for _, tc := range []struct {
		env     string
		enabled bool
	}{
		{"", false}, {"other", false}, {"exec_cmd", true},
		{"other,exec_cmd,third", true}, {"exec_cmd_extra", false}, {"*", false},
		{" exec_cmd", false}, {"exec_cmd ", false}, {",exec_cmd,", true},
	} {
		t.Run(tc.env, func(t *testing.T) {
			t.Parallel()
			var output bytes.Buffer
			logger := slog.New(slog.NewTextHandler(&output, nil))
			logMessage := debug.NewForTest("exec_cmd", tc.env, logger)
			logMessage("value=%d", 7)
			if tc.enabled {
				require.Contains(t, output.String(), `level=INFO msg="value=7"`)
			} else {
				require.Empty(t, output.String())
			}
		})
	}
}

func TestInitInProcess(t *testing.T) {
	t.Parallel()
	env := os.Getenv("DEBUG")
	for _, tc := range []struct {
		name    string
		flag    string
		enabled bool
	}{
		{"enabled", strings.Split(env, ",")[0], true},
		{"disabled", env + "\x00", false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			var formatted []string
			value := debugValue(func() string {
				formatted = append(formatted, "value=7")
				return "value=7"
			})
			logMessage := debug.Init(tc.flag)
			logMessage("%s", value)
			if tc.enabled {
				require.Equal(t, []string{"value=7"}, formatted)
			} else {
				require.Empty(t, formatted)
			}
		})
	}
}

type debugValue func() string

func (value debugValue) String() string {
	return value()
}

func TestInitUsesCurrentDefaultLogger(t *testing.T) {
	t.Parallel()
	if os.Getenv("BMC_TEST_DEBUG_DEFAULT") == "1" {
		var before, after bytes.Buffer
		slog.SetDefault(slog.New(slog.NewTextHandler(&before, nil)))
		logMessage := debug.Init("exec_cmd")
		slog.SetDefault(slog.New(slog.NewTextHandler(&after, nil)))
		logMessage("value=%d", 7)
		require.Empty(t, before.String())
		require.Contains(t, after.String(), `level=INFO msg="value=7"`)
		return
	}
	process := exec.CommandContext(t.Context(), os.Args[0], "-test.run=^TestInitUsesCurrentDefaultLogger$")
	process.Env = append(os.Environ(), "DEBUG=exec_cmd", "BMC_TEST_DEBUG_DEFAULT=1")
	output, err := process.CombinedOutput()
	require.NoError(t, err, string(output))
}

func TestInitStderr(t *testing.T) {
	if os.Getenv("BMC_TEST_DEBUG_STDERR") == "1" {
		logMessage := debug.Init("exec_cmd")
		t.Setenv("DEBUG", "changed")
		logMessage("value=%d", 7)
		return
	}
	t.Parallel()
	process := exec.CommandContext(t.Context(), os.Args[0], "-test.run=^TestInitStderr$")
	process.Env = append(os.Environ(), "DEBUG=exec_cmd", "BMC_TEST_DEBUG_STDERR=1")
	var stderr bytes.Buffer
	process.Stderr = &stderr
	stdout, err := process.Output()
	require.NoError(t, err)
	require.NotContains(t, string(stdout), "value=7")
	require.Contains(t, stderr.String(), "INFO value=7")
}
