package main

import (
	"encoding/json"
	"fmt"
	"io"
	"log"
	"os"
	"regexp"

	"github.com/exfly/bmc/pkg/errors"
)

func main() {
	if err := run(os.Args[1:], os.Stdin, os.Stdout); err != nil {
		log.Fatalf("%s\n%s", err.Error(), errors.Stacktrace(err))
	}
}

func run(args []string, input io.Reader, output io.Writer) error {
	const argumentCount = 2
	if len(args) != argumentCount {
		return errors.Wrap(errors.New("需要 release 版本和资产名称"))
	}
	data, err := io.ReadAll(input)
	if err != nil {
		return errors.Wrap(err)
	}
	var release struct {
		TagName string `json:"tag_name"`
		Assets  []struct {
			Name   string          `json:"name"`
			Digest json.RawMessage `json:"digest"`
		} `json:"assets"`
	}
	if err = json.Unmarshal(data, &release); err != nil {
		return errors.Wrap(err)
	}
	if release.TagName != args[0] {
		return errors.Wrap(errors.New("release 版本不匹配"))
	}
	var selected []json.RawMessage
	for _, asset := range release.Assets {
		if asset.Name == args[1] {
			selected = append(selected, asset.Digest)
		}
	}
	if len(selected) != 1 {
		return errors.Wrap(errors.New("release 必须包含唯一匹配资产"))
	}
	var digest string
	if err = json.Unmarshal(selected[0], &digest); err != nil {
		return errors.Wrap(err)
	}
	if !regexp.MustCompile(`^sha256:[0-9a-f]{64}$`).MatchString(digest) {
		return errors.Wrap(errors.New("release 摘要格式非法"))
	}
	_, err = fmt.Fprintln(output, digest)
	return errors.Wrap(err)
}
