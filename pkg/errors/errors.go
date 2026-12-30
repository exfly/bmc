package errors

import (
	stdliberrors "errors"
	"fmt"
	"slices"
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
	var blocks []string
	seen := make(map[string]bool)
	var visit func(error)
	visit = func(err error) {
		if detailed, ok := err.(oops.OopsError); ok { //nolint:errorlint // 只读取当前节点，避免 As 跳过其他分支。
			var frames []string
			for _, frame := range detailed.StackFrames() {
				line := fmt.Sprintf("  --- at %s:%d %s()", frame.File, frame.Line, frame.Function)
				if !seen[line] {
					frames = append(frames, line)
					seen[line] = true
				}
			}
			if len(frames) > 0 {
				blocks = append(blocks, strings.Join(frames, "\n"))
			}
		}
		switch err := err.(type) { //nolint:errorlint // 逐层展开当前节点，保留所有子分支。
		case interface{ Unwrap() []error }:
			for _, child := range err.Unwrap() {
				visit(child)
			}
		case interface{ Unwrap() error }:
			visit(err.Unwrap())
		}
	}
	visit(err)
	slices.Reverse(blocks)
	return strings.Join(blocks, "\n")
}

func Wrap(err error) error {
	return oops.CallerSkip(1).Wrap(err)
}

func Wrapf(err error, format string, args ...any) error {
	return oops.CallerSkip(1).Wrapf(err, format, args...)
}
