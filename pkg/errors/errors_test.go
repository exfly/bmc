package errors_test

import (
	"os"
	"runtime"
	"testing"

	"github.com/samber/oops"
	"github.com/stretchr/testify/require"

	"github.com/exfly/bmc/pkg/errors"
)

func TestWrap(t *testing.T) {
	t.Parallel()

	cause := &os.PathError{Op: "open", Path: "missing", Err: os.ErrNotExist}
	for _, tc := range []struct {
		name    string
		wrap    func(error) error
		message string
	}{
		{"plain", errors.Wrap, cause.Error()},
		{"formatted", func(err error) error { return errors.Wrapf(err, "read %s", "config") }, "read config: " + cause.Error()},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()

			require.NoError(t, tc.wrap(nil))
			err := tc.wrap(cause)
			require.EqualError(t, err, tc.message)
			require.True(t, errors.Is(err, os.ErrNotExist))
			require.Same(t, cause, errors.Unwrap(err))
			var pathErr *os.PathError
			require.True(t, errors.As(err, &pathErr))
			require.Same(t, cause, pathErr)
			var detailed oops.OopsError
			require.ErrorAs(t, err, &detailed)
			frames := detailed.StackFrames()
			require.NotEmpty(t, frames)
			require.Contains(t, frames[0].File, "errors_test.go")
			require.NotContains(t, frames[0].Function, "pkg/errors.Wrap")
		})
	}
}

func TestWrapCallerLine(t *testing.T) {
	t.Parallel()

	_, file, line, _ := runtime.Caller(0)
	err := errors.Wrap(os.ErrPermission)
	var detailed oops.OopsError
	require.ErrorAs(t, err, &detailed)
	frames := detailed.StackFrames()
	require.NotEmpty(t, frames)
	require.Equal(t, file, frames[0].File)
	require.Equal(t, line+1, frames[0].Line)
}

func TestStandardErrors(t *testing.T) {
	t.Parallel()

	first := errors.New("first")
	second := errors.New("second")
	joined := errors.Join(nil, first, second)
	require.True(t, errors.Is(joined, first))
	require.True(t, errors.Is(joined, second))
	require.NoError(t, errors.Join(nil, nil))
	require.NoError(t, errors.Unwrap(first))
}
