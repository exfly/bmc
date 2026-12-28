package debug

import (
	"bytes"
	"log"
	"testing"

	"github.com/stretchr/testify/require"
)

func TestInit(t *testing.T) {
	for _, env := range []string{"", "other", "exec_cmd", "other,exec_cmd,third", "exec_cmd_extra", "*"} {
		t.Run(env, func(t *testing.T) {
			t.Setenv("DEBUG", env)
			var output bytes.Buffer
			oldOutput, oldFlags := log.Writer(), log.Flags()
			log.SetOutput(&output)
			log.SetFlags(0)
			t.Cleanup(func() { log.SetOutput(oldOutput); log.SetFlags(oldFlags) })
			debug := Init("exec_cmd")
			t.Setenv("DEBUG", "changed")
			debug("value=%d", 7)
			if env == "exec_cmd" || env == "other,exec_cmd,third" {
				require.Equal(t, "value=7\n", output.String())
			} else {
				require.Empty(t, output.String())
			}
		})
	}
}
