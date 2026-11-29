//go:build windows

package adapter

import (
	"os/exec"
	"time"
)

// setupProcessGroup is the Windows fallback: POSIX process groups do not
// apply, so context cancellation keeps the default behavior (killing the
// direct child). WaitDelay still bounds the wait for descendants that hold
// the output pipe.
func setupProcessGroup(cmd *exec.Cmd) {
	cmd.WaitDelay = 5 * time.Second
}
