//go:build !windows

package adapter

import (
	"os/exec"
	"syscall"
	"time"
)

// setupProcessGroup runs the scenario subprocess in its own process group
// and replaces the default context cancellation with a whole-group kill, so
// that descendants (e.g. the members of a `bash -c` pipeline) cannot survive
// cancellation or hold the output pipe open. WaitDelay bounds the wait for
// pipe-draining descendants after cancellation.
func setupProcessGroup(cmd *exec.Cmd) {
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	cmd.Cancel = func() error {
		if cmd.Process == nil {
			// Cancel can fire before the process is started; Wait
			// handles that case without a kill.
			return nil
		}
		// The direct child is a member of the group, so one negative-pid
		// signal covers it; an already-reaped child returns ESRCH, which
		// is not an error for our purposes.
		_ = syscall.Kill(-cmd.Process.Pid, syscall.SIGKILL)
		return nil
	}
	cmd.WaitDelay = 5 * time.Second
}

// killOrphanedGroup cleans up process-group members that outlive the direct
// child: a command like `bash -c "sleep 30 &"` exits successfully while a
// background descendant keeps holding the output pipe. Run reports that case
// with os.ErrWaitDelay once WaitDelay has closed the pipes. The pgid stays
// reserved while any group member lives, so signaling it cannot hit an
// unrelated process, and it is a no-op (ESRCH) on an empty group.
func killOrphanedGroup(cmd *exec.Cmd, runErr error) {
	if cmd.Process == nil || !waitDelayExpired(runErr) {
		return
	}
	_ = syscall.Kill(-cmd.Process.Pid, syscall.SIGKILL)
}
