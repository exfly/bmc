package debug

import (
	"bytes"
	"log/slog"
	"os"
	"os/exec"
	"testing"

	"github.com/stretchr/testify/require"
)

func TestInit(t *testing.T) {
	for _, tc := range []struct {
		env     string
		enabled bool
	}{
		{"", false}, {"other", false}, {"exec_cmd", true},
		{"other,exec_cmd,third", true}, {"exec_cmd_extra", false}, {"*", false},
		{" exec_cmd", false}, {"exec_cmd ", false}, {",exec_cmd,", true},
	} {
		t.Run(tc.env, func(t *testing.T) {
			t.Setenv("DEBUG", tc.env)
			var output bytes.Buffer
			old := slog.Default()
			slog.SetDefault(slog.New(slog.NewTextHandler(&output, nil)))
			t.Cleanup(func() { slog.SetDefault(old) })
			debug := Init("exec_cmd")
			t.Setenv("DEBUG", "exec_cmd")
			if tc.enabled {
				t.Setenv("DEBUG", "changed")
			}
			debug("value=%d", 7)
			if tc.enabled {
				require.Contains(t, output.String(), `level=INFO msg="value=7"`)
			} else {
				require.Empty(t, output.String())
			}
		})
	}
}

func TestInitStderr(t *testing.T) {
	if os.Getenv("BMC_TEST_DEBUG_STDERR") == "1" {
		Init("exec_cmd")("value=%d", 7)
		return
	}
	t.Setenv("DEBUG", "exec_cmd")
	t.Setenv("BMC_TEST_DEBUG_STDERR", "1")
	process := exec.Command(os.Args[0], "-test.run=^TestInitStderr$")
	var stderr bytes.Buffer
	process.Stderr = &stderr
	stdout, err := process.Output()
	require.NoError(t, err)
	require.NotContains(t, string(stdout), "value=7")
	require.Contains(t, stderr.String(), "INFO value=7")
}
