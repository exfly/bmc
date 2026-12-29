package cmd_test

import (
	"context"
	"os"
	"path/filepath"
	"testing"
	"testing/synctest"
	"time"

	"github.com/exfly/bmc/cmd"

	"github.com/stretchr/testify/require"
)

func TestLifecyclePollingCancellation(t *testing.T) {
	t.Parallel()

	for _, operation := range []string{"wait stopped", "wait started"} {
		t.Run(operation, func(t *testing.T) {
			t.Parallel()

			synctest.Test(t, func(t *testing.T) {
				_, bundle, _ := stoppedFixture(t)
				body := `printf 'state\n' >> '` + filepath.Join(bundle, "calls") + `'
`
				if operation == "wait started" {
					require.NoError(t, os.RemoveAll(filepath.Join(bundle, "state")))
					lease, err := cmd.LockFile(filepath.Join(bundle, ".lease"), false)
					require.NoError(t, err)
					t.Cleanup(func() { require.NoError(t, lease.Close()) })
					body += "echo 'container does not exist' >&2\nexit 1\n"
				} else {
					body += `printf '{"id":"` + filepath.Base(bundle) + `","status":"running"}'`
				}
				bin := fixedRuntime(t, body)
				ctx, cancel := context.WithCancel(t.Context())
				defer cancel()
				done := make(chan error, 1)
				var stopped bool
				start := time.Now()
				go func() {
					if operation == "wait started" {
						done <- cmd.StopContainer(ctx, bin, bundle, 0)
					} else {
						var err error
						stopped, err = cmd.WaitStopped(ctx, bin, bundle, time.Hour)
						done <- err
					}
				}()
				synctest.Wait()
				require.NoError(t, ctx.Err(), "取消前必须稳定阻塞在轮询中")
				select {
				case err := <-done:
					t.Fatalf("取消前轮询已返回: %v", err)
				default:
				}
				cancel()
				synctest.Wait()
				err := <-done
				require.False(t, stopped)
				require.ErrorIs(t, err, context.Canceled)
				require.EqualError(t, err, context.Canceled.Error())
				require.Zero(t, time.Since(start), "取消不应依赖轮询定时器")
				calls, err := os.ReadFile(filepath.Join(bundle, "calls"))
				require.NoError(t, err)
				require.Equal(t, "state\n", string(calls), "取消必须发生在首次状态查询完成后")
			})
		})
	}
}

func TestLifecycleStateQueryCancellation(t *testing.T) {
	t.Parallel()

	_, bundle, bin := stoppedFixture(t)
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	stopped, err := cmd.WaitStopped(ctx, bin, bundle, time.Hour)
	require.False(t, stopped)
	require.ErrorIs(t, err, context.Canceled)
	require.ErrorContains(t, err, "runc state")
}
