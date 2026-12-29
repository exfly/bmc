package cmd_test

import (
	"path/filepath"
	"testing"

	"github.com/exfly/bmc/cmd"

	spec "github.com/opencontainers/runtime-spec/specs-go"
	"github.com/stretchr/testify/require"
)

func Test_stringToMount(t *testing.T) {
	t.Parallel()

	source := t.TempDir()
	got, err := cmd.StringToMount("type=bind,source=" + source + ",target=/app")
	require.NoError(t, err)
	require.Equal(
		t,
		spec.Mount{Type: "bind", Source: source, Destination: "/app", Options: []string{"rbind", "rw"}},
		got,
	)
	for _, value := range []string{"", "source", "src=,dst=", "type=tmpfs,src=" + source + ",dst=/app", "src=" + source + ",dst=/app,ignored=value", "src=" + source + ",dst=relative", "src=" + source + ",dst=/", "src=" + source + ",dst=/app,ro=maybe", "src=" + source + ",source=" + source + ",dst=/app", "src=" + filepath.Join(source, "missing") + ",dst=/app"} {
		t.Run(value, func(t *testing.T) {
			t.Parallel()
			_, errInner := cmd.StringToMount(value)
			require.Error(t, errInner)
		})
	}
}
