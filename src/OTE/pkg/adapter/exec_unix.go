//go:build !windows

package adapter

import (
	"context"
	"errors"
	"os/exec"
	"syscall"
	"time"
)

func runCommand(ctx context.Context, cmd *exec.Cmd) error {
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	cmd.WaitDelay = 5 * time.Second
	// os/exec stops calling Cancel once it reaps the group leader, even
	// while Wait is still draining output held open by descendants.
	cmd.Cancel = nil
	if err := cmd.Start(); err != nil {
		return err
	}

	killGroup := func() {
		_ = syscall.Kill(-cmd.Process.Pid, syscall.SIGKILL)
	}
	cancelled := make(chan struct{})
	stop := context.AfterFunc(ctx, func() {
		killGroup()
		close(cancelled)
	})
	err := cmd.Wait()
	if !stop() {
		<-cancelled
		if err == nil {
			return ctx.Err()
		}
	} else if errors.Is(err, exec.ErrWaitDelay) {
		// WaitDelay can expire before the scenario deadline when a
		// descendant is still holding the output pipe open.
		killGroup()
	}
	return err
}
