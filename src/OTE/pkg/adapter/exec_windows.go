//go:build windows

package adapter

import (
	"context"
	"os/exec"
	"time"
)

// runCommand keeps the default cancellation behavior on Windows, where
// POSIX process groups do not apply. WaitDelay bounds output draining.
func runCommand(_ context.Context, cmd *exec.Cmd) error {
	cmd.WaitDelay = 5 * time.Second
	return cmd.Run()
}
