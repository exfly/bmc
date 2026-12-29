package errors

import (
	stdliberrors "errors"
	"fmt"
	"strings"

	"github.com/samber/oops"
)

func New(text string) error {
	return stdliberrors.New(text) //nolint:err113 // New 是标准库 errors.New 的项目内转发。
}

func Is(err error, target error) bool {
	return stdliberrors.Is(err, target)
}

func As(err error, target any) bool {
	return stdliberrors.As(err, target)
}

func Unwrap(err error) error {
	return stdliberrors.Unwrap(err)
}

func Join(errs ...error) error {
	return stdliberrors.Join(errs...)
}

func Errorf(format string, args ...any) error {
	return fmt.Errorf(format, args...)
}

// Stacktrace 只返回调用位置，不输出错误上下文中的私密数据。
func Stacktrace(err error) string {
	var detailed oops.OopsError
	if !As(err, &detailed) {
		return ""
	}
	var frames []string
	for line := range strings.SplitSeq(detailed.Stacktrace(), "\n") {
		if strings.HasPrefix(line, "  --- at ") {
			frames = append(frames, line)
		}
	}
	return strings.Join(frames, "\n")
}

func Wrap(err error) error {
	return oops.CallerSkip(1).Wrap(err)
}

func Wrapf(err error, format string, args ...any) error {
	return oops.CallerSkip(1).Wrapf(err, format, args...)
}
