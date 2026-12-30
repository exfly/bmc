package errors_test

import (
	"fmt"
	"os"
	"runtime"
	"strings"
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

func TestErrorfAndStacktrace(t *testing.T) {
	t.Parallel()

	require.Empty(t, errors.Stacktrace(nil))
	require.Empty(t, errors.Stacktrace(errors.New("plain")))
	cause := &os.PathError{Op: "open", Path: "missing", Err: os.ErrNotExist}
	formatted := errors.Errorf("read %s: %w", "config", cause)
	require.EqualError(t, formatted, "read config: "+cause.Error())
	require.Same(t, cause, errors.Unwrap(formatted))
	_, file, line, _ := runtime.Caller(0)
	err := errors.Wrap(formatted)
	var detailed oops.OopsError
	require.ErrorAs(t, err, &detailed)
	require.Same(t, formatted, errors.Unwrap(err))
	require.Equal(t, file, detailed.StackFrames()[0].File)
	require.Equal(t, line+1, detailed.StackFrames()[0].Line)
	require.Contains(t, errors.Stacktrace(err), "errors_test.go:")
	require.Contains(t, errors.Stacktrace(errors.Wrap(err)), "TestErrorfAndStacktrace")
	require.ErrorIs(t, err, os.ErrNotExist)
}

func TestStacktraceOmitsContext(t *testing.T) {
	t.Parallel()

	err := oops.With("secret", "private-context-marker").Errorf("safe message")
	stack := errors.Stacktrace(err)
	require.Contains(t, stack, "errors_test.go:")
	require.NotContains(t, stack, "private-context-marker")
	require.NotContains(t, stack, "safe message")
}

func TestStacktraceOmitsFrameLikeMessages(t *testing.T) {
	t.Parallel()

	cause := errors.Wrap(errors.New("failure\n  --- at private-argument-marker"))
	err := errors.Wrapf(cause, "context\n  --- at private-context-marker")
	stack := errors.Stacktrace(err)
	require.NotContains(t, stack, "private-argument-marker")
	require.NotContains(t, stack, "private-context-marker")
	require.Contains(t, stack, "errors_test.go:")
	require.Contains(t, stack, "TestStacktraceOmitsFrameLikeMessages()")
	var inner, outer oops.OopsError
	require.ErrorAs(t, cause, &inner)
	require.ErrorAs(t, err, &outer)
	innerFrame, outerFrame := inner.StackFrames()[0], outer.StackFrames()[0]
	require.Less(t,
		strings.Index(stack, fmt.Sprintf("  --- at %s:%d", innerFrame.File, innerFrame.Line)),
		strings.Index(stack, fmt.Sprintf("  --- at %s:%d", outerFrame.File, outerFrame.Line)),
	)
	for _, detailed := range []oops.OopsError{inner, outer} {
		frame := detailed.StackFrames()[0]
		require.Contains(t, stack, fmt.Sprintf("  --- at %s:%d", frame.File, frame.Line))
	}
	seen := make(map[string]bool)
	for line := range strings.SplitSeq(stack, "\n") {
		require.False(t, seen[line], "duplicate frame: %s", line)
		seen[line] = true
	}
}

func joinedStackFirstBranch() error {
	return errors.Wrapf(errors.New("private-first-message"), "private-first-context")
}

func joinedStackSecondBranch() error {
	return oops.With("secret", "private-second-context").Wrap(errors.New("private-second-message"))
}

func TestStacktraceJoinedBranches(t *testing.T) {
	t.Parallel()

	for _, tc := range []struct {
		name string
		wrap func(error) error
	}{
		{"direct", func(err error) error { return err }},
		{"wrapped", errors.Wrap},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()

			first, second := joinedStackFirstBranch(), joinedStackSecondBranch()
			joined := errors.Join(first, errors.New("private-plain-message"), second, oops.OopsError{})
			stack := errors.Stacktrace(tc.wrap(joined))
			require.Contains(t, stack, "joinedStackFirstBranch()")
			require.Contains(t, stack, "joinedStackSecondBranch()")
			for _, branch := range []error{first, second} {
				var detailed oops.OopsError
				require.ErrorAs(t, branch, &detailed)
				frame := detailed.StackFrames()[0]
				require.Contains(t, stack, fmt.Sprintf("  --- at %s:%d %s()", frame.File, frame.Line, frame.Function))
			}
			require.NotContains(t, stack, "private-")
			seen := make(map[string]bool)
			for line := range strings.SplitSeq(stack, "\n") {
				require.NotEmpty(t, line)
				require.False(t, seen[line], "duplicate frame: %s", line)
				seen[line] = true
			}
		})
	}
}

func TestStacktraceEmptyFrames(t *testing.T) {
	t.Parallel()

	require.Empty(t, errors.Stacktrace(oops.OopsError{}))
	stack := errors.Stacktrace(errors.Wrap(oops.OopsError{}))
	require.True(t, strings.HasPrefix(stack, "  --- at "), stack)
	require.NotContains(t, stack, "\n\n")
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
