//go:build darwin

package rke2

import (
	"errors"

	"github.com/k3s-io/k3s/pkg/daemons/executor"
	"github.com/urfave/cli/v2"
	rke2cli "github.com/rancher/rke2/pkg/cli"
)

func initExecutor(clx *cli.Context, cfg rke2cli.Config, isServer bool) (executor.Executor, error) {
	return nil, errors.New("rke2 server/agent is not supported on darwin; run rke2 inside a Linux VM (e.g. lima/colima) or cross-compile for linux")
}
