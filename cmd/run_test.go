/*
Copyright © 2022 NAME HERE <EMAIL ADDRESS>
*/
package cmd

import (
	"testing"

	spec "github.com/opencontainers/runtime-spec/specs-go"
	"github.com/stretchr/testify/require"
)

func Test_stringToMount(t *testing.T) {
	type args struct {
		s string
	}
	tests := []struct {
		name    string
		args    args
		wantRet spec.Mount
		wantErr bool
	}{
		{
			args: args{s: `type=bind,source=/host/target,target=/app`},
			wantRet: spec.Mount{
				Type:        "none",
				Source:      `/host/target`,
				Destination: "/app",
				Options:     []string{"rbind", "rw"},
			},
			wantErr: false,
		},
		{
			name:    "equals in value",
			args:    args{s: `type=tmpfs,src=/host/a=b,dst=/app,ignored=value`},
			wantRet: spec.Mount{Type: "tmpfs", Source: "/host/a=b", Destination: "/app", Options: []string{"rbind", "rw"}},
		},
		{
			name:    "missing equals",
			args:    args{s: `source`},
			wantErr: true,
		},
		{
			name:    "empty input",
			args:    args{s: ``},
			wantErr: true,
		},
		{
			name:    "trailing comma",
			args:    args{s: `src=/host,`},
			wantErr: true,
		},
		{
			name:    "empty values",
			args:    args{s: `src=,destination=`},
			wantRet: spec.Mount{Type: "none", Options: []string{"rbind", "rw"}},
		},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			gotRet, err := stringToMount(tt.args.s)
			if (err != nil) != tt.wantErr {
				t.Errorf("stringToMount() error = %+v, wantErr %+v", err, tt.wantErr)
				return
			}
			if tt.wantErr {
				require.ErrorContains(t, err, "expected key=value")
				return
			}
			require.Equal(t, tt.wantRet, gotRet)
		})
	}
}
