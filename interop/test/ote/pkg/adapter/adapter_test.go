package adapter

import (
	"context"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"testing/fstest"
	"time"

	ext "github.com/openshift-eng/openshift-tests-extension/pkg/extension/extensiontests"
)

func TestClassifyWaitErrExitCodes(t *testing.T) {
	tests := map[string]struct {
		exitCode int
		want     ext.Result
	}{
		"pass maps to ResultPassed": {
			exitCode: 0,
			want:     ext.ResultPassed,
		},
		"fail maps to ResultFailed": {
			exitCode: 1,
			want:     ext.ResultFailed,
		},
		"shell status 2 is a failure": {
			exitCode: 2,
			want:     ext.ResultFailed,
		},
		"skip maps to ResultSkipped": {
			exitCode: 200,
			want:     ext.ResultSkipped,
		},
	}

	for name, tc := range tests {
		t.Run(name, func(t *testing.T) {
			result := runScenario(context.Background(), ScenarioSpec{
				Name:       name,
				Entrypoint: "/bin/bash",
				Args:       []string{"-c", "exit " + strconv.Itoa(tc.exitCode)},
			}, "", 30*time.Second)
			if result.Result != tc.want {
				t.Fatalf("got result %q, want %q (error=%q output=%q)", result.Result, tc.want, result.Error, result.Output)
			}
		})
	}
}

func TestRunScenarioFailureKeepsOutputTail(t *testing.T) {
	result := runScenario(context.Background(), ScenarioSpec{
		Name:       "failure tail",
		Entrypoint: "/bin/bash",
		Args:       []string{"-c", "echo 'FAIL: hub phase is Missing' >&2; exit 1"},
	}, "", 30*time.Second)
	if result.Result != ext.ResultFailed {
		t.Fatalf("got result %q, want failed", result.Result)
	}
	if !strings.Contains(result.Error, "FAIL: hub phase is Missing") {
		t.Fatalf("error %q does not include the scenario output", result.Error)
	}
}

func TestWaitWithGracefulCancelReapsDescendant(t *testing.T) {
	pidFile := filepath.Join(t.TempDir(), "child.pid")
	cmd := startHandledProcess(t, fmt.Sprintf(
		`trap 'exit 0' TERM; bash -c 'trap "" TERM; sleep 30' & echo $! > %q; echo ready; wait`,
		pidFile,
	))
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if err := waitWithGracefulCancel(ctx, cmd, 200*time.Millisecond); err != nil {
		t.Fatalf("leader should exit 0 from its SIGTERM handler: %v", err)
	}
	raw, err := os.ReadFile(pidFile)
	if err != nil {
		t.Fatalf("child pid: %v", err)
	}
	pid, err := strconv.Atoi(strings.TrimSpace(string(raw)))
	if err != nil {
		t.Fatalf("pid %q: %v", raw, err)
	}
	if err := syscall.Kill(pid, 0); err == nil {
		t.Fatalf("descendant %d is still running", pid)
	}
}

func TestRunScenarioSetsInteropScriptsDir(t *testing.T) {
	scriptFS := fstest.MapFS{
		"probe.sh": &fstest.MapFile{
			Data: []byte("#!/bin/bash\necho \"DIR=${OTE__TS__DIR}\"\nexit 0\n"),
			Mode: 0o755,
		},
	}

	specs, err := BuildExtensionTestSpecsFromScenarios([]byte(`[
		{
			"name": "[sig--acm--hub] scripts dir is set",
			"entrypoint": "/bin/bash",
			"args": ["-c", "${OTE__TS__DIR}/probe.sh"]
		}
	]`), scriptFS)
	if err != nil {
		t.Fatalf("BuildExtensionTestSpecsFromScenarios: %v", err)
	}
	if len(specs) != 1 {
		t.Fatalf("got %d specs, want 1", len(specs))
	}

	result := specs[0].Run(context.Background())
	if result.Result != ext.ResultPassed {
		t.Fatalf("got result %q error=%q output=%q", result.Result, result.Error, result.Output)
	}
	if result.Output == "" {
		t.Fatal("expected probe.sh to print OTE__TS__DIR")
	}
}

func TestExtractScriptsWritesExecutableFiles(t *testing.T) {
	scriptFS := fstest.MapFS{
		"check.sh": &fstest.MapFile{Data: []byte("#!/bin/bash\nexit 0\n"), Mode: 0o644},
	}
	dir, err := extractScripts(scriptFS)
	if err != nil {
		t.Fatalf("extractScripts: %v", err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(dir) })

	info, err := os.Stat(filepath.Join(dir, "check.sh"))
	if err != nil {
		t.Fatalf("stat extracted script: %v", err)
	}
	if info.Mode()&0o111 == 0 {
		t.Fatalf("extracted script is not executable: %v", info.Mode())
	}
}

func TestRedactOutputMasksSecretsAndUppercaseHosts(t *testing.T) {
	in := "token=abc123 host=API.Example.COM url=https://cluster.example.com/path ip=10.1.2.3 kube=/tmp/kubeconfig-spoke"
	out := redactOutput(in)
	for _, leaked := range []string{"abc123", "API.Example.COM", "https://cluster.example.com/path", "10.1.2.3", "kubeconfig-spoke"} {
		if strings.Contains(out, leaked) {
			t.Fatalf("redacted output still contains %q: %s", leaked, out)
		}
	}
}

func TestBoundedBufferDropsOldestBytes(t *testing.T) {
	buf := newBoundedBuffer(4)
	if _, err := buf.Write([]byte("abcdef")); err != nil {
		t.Fatalf("write: %v", err)
	}
	if got := buf.String(); got != "cdef" && !strings.Contains(got, "cdef") {
		t.Fatalf("got %q", got)
	}
}

func TestBuildEnvOverrideWins(t *testing.T) {
	t.Setenv("FROM_SRC", "ambient")
	env := buildEnv(map[string]string{"DEST": "override"}, map[string]string{"COPIED": "FROM_SRC"}, "/scripts")
	got := map[string]string{}
	for _, kv := range env {
		k, v, ok := splitEnv(kv)
		if ok {
			got[k] = v
		}
	}
	if got["DEST"] != "override" || got["COPIED"] != "ambient" || got["OTE__TS__DIR"] != "/scripts" {
		t.Fatalf("env = %#v", got)
	}
}

func TestExtractScriptsLeavesNonScriptsNonExecutable(t *testing.T) {
	scriptFS := fstest.MapFS{
		"notes.txt": &fstest.MapFile{Data: []byte("note"), Mode: 0o755},
	}
	dir, err := extractScripts(scriptFS)
	if err != nil {
		t.Fatalf("extractScripts: %v", err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(dir) })
	info, err := os.Stat(filepath.Join(dir, "notes.txt"))
	if err != nil {
		t.Fatalf("stat: %v", err)
	}
	if info.Mode()&0o111 != 0 {
		t.Fatalf("non-script is executable: %v", info.Mode())
	}
}

func TestWaitWithGracefulCancelStopsOnTerm(t *testing.T) {
	cmd := startHandledProcess(t, "trap 'exit 0' TERM; echo ready; while true; do read -t 30 || true; done")
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	started := time.Now()
	err := waitWithGracefulCancel(ctx, cmd, 5*time.Second)
	if elapsed := time.Since(started); elapsed > 2*time.Second {
		t.Fatalf("SIGTERM did not stop the process after %s", elapsed)
	}
	if err != nil {
		t.Fatalf("process should exit 0 from its SIGTERM handler: %v", err)
	}
}

func TestWaitWithGracefulCancelKillsWhenTermIsIgnored(t *testing.T) {
	cmd := startHandledProcess(t, "trap '' TERM; echo ready; while true; do read -t 30 || true; done")
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	started := time.Now()
	err := waitWithGracefulCancel(ctx, cmd, 200*time.Millisecond)
	if elapsed := time.Since(started); elapsed > 2*time.Second {
		t.Fatalf("SIGKILL did not stop the process after %s", elapsed)
	}
	if err == nil {
		t.Fatal("a process that ignores SIGTERM should be killed")
	}
}

func startHandledProcess(t *testing.T, script string) *exec.Cmd {
	t.Helper()
	cmd := exec.Command("/bin/bash", "-c", script)
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		t.Fatalf("stdout: %v", err)
	}
	if err := cmd.Start(); err != nil {
		t.Fatalf("start: %v", err)
	}
	buf := make([]byte, 5)
	if _, err := stdout.Read(buf); err != nil || string(buf) != "ready" {
		t.Fatalf("process did not install its signal handler: %q %v", buf, err)
	}
	return cmd
}

func TestCclmLockRecordsOneResultForLaterCases(t *testing.T) {
	bash := bashWithInheritErrexit(t)
	for _, script := range []string{
		"acm/cclm/acm-virt-bundle/hub-spoke/ote.sh",
		"acm/cclm/acm-virt-bundle/two-spokes/ote.sh",
	} {
		t.Run(script, func(t *testing.T) {
			t.Run("flock", func(t *testing.T) {
				if _, err := exec.LookPath("flock"); err != nil {
					t.Skip("flock is not installed")
				}
				assertCclmLock(t, bash, script, os.Getenv("PATH"))
			})
			t.Run("mkdir", func(t *testing.T) {
				assertCclmLock(t, bash, script, pathWithout("flock"))
			})
		})
	}
}

func assertCclmLock(t *testing.T, bash, script, path string) {
	t.Helper()
	dir := t.TempDir()
	launcher := launcherPath(t, script)
	owner := launcherCmd(bash, launcher, dir, "ran", "owner", path)
	if err := owner.Start(); err != nil {
		t.Fatalf("start owner: %v", err)
	}
	waitForLock(t, dir)
	waiter := launcherCmd(bash, launcher, dir, "ran", "waiter", path)
	if err := waiter.Start(); err != nil {
		t.Fatalf("start waiter: %v", err)
	}
	waitExit(t, owner, 0)
	waitExit(t, waiter, 0)
	waitExit(t, launcherCmd(bash, launcher, dir, "skipped", "waiter", path), 200)
	waitExit(t, launcherCmd(bash, launcher, dir, "never", "waiter", path), 1)
}

func launcherPath(t *testing.T, rel string) string {
	t.Helper()
	_, file, _, ok := runtime.Caller(0)
	if !ok {
		t.Fatal("runtime.Caller failed")
	}
	return filepath.Join(filepath.Dir(file), "..", "..", "test-suites", rel)
}

func launcherCmd(bash, launcher, dir, caseName, role, path string) *exec.Cmd {
	cmd := exec.Command(bash, "-c", cclmLockProgram)
	cmd.Env = append(os.Environ(),
		"PATH="+path,
		"CCLM__LIB_ONLY=true",
		"OTE_LAUNCHER="+launcher,
		"CCLM__RESULTS_DIR="+dir,
		"CCLM__LOCK_CASE="+caseName,
		"CCLM__LOCK_ROLE="+role,
	)
	return cmd
}

func waitForLock(t *testing.T, dir string) {
	t.Helper()
	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		if _, err := os.Stat(filepath.Join(dir, "lock")); err == nil {
			return
		}
		if _, err := os.Stat(filepath.Join(dir, "lock.d")); err == nil {
			return
		}
		time.Sleep(20 * time.Millisecond)
	}
	t.Fatal("owner did not take the CCLM lock")
}

func waitExit(t *testing.T, cmd *exec.Cmd, want int) {
	t.Helper()
	if cmd.Process == nil {
		if err := cmd.Run(); err != nil {
			exit, ok := err.(*exec.ExitError)
			if !ok || exit.ExitCode() != want {
				t.Fatalf("exit %v, want %d", err, want)
			}
			return
		}
		if want != 0 {
			t.Fatalf("exit 0, want %d", want)
		}
		return
	}
	err := cmd.Wait()
	if want == 0 {
		if err != nil {
			t.Fatalf("exit %v, want 0", err)
		}
		return
	}
	exit, ok := err.(*exec.ExitError)
	if !ok || exit.ExitCode() != want {
		t.Fatalf("exit %v, want %d", err, want)
	}
}

func pathWithout(name string) string {
	var dirs []string
	for _, dir := range strings.Split(os.Getenv("PATH"), string(os.PathListSeparator)) {
		if dir == "" {
			continue
		}
		if _, err := os.Stat(filepath.Join(dir, name)); err != nil {
			dirs = append(dirs, dir)
		}
	}
	return strings.Join(dirs, string(os.PathListSeparator))
}

func bashWithInheritErrexit(t *testing.T) string {
	t.Helper()
	for _, candidate := range []string{"/opt/homebrew/bin/bash", "/usr/local/bin/bash", "/bin/bash"} {
		if _, err := os.Stat(candidate); err != nil {
			continue
		}
		if exec.Command(candidate, "-c", "shopt -s inherit_errexit").Run() == nil {
			return candidate
		}
	}
	t.Skip("sourcing the CCLM launcher needs bash with inherit_errexit")
	return ""
}

const cclmLockProgram = `
set -euo pipefail
# shellcheck disable=SC1090
source "${OTE_LAUNCHER}"
cclmResultsDir="${CCLM__RESULTS_DIR}"
export CCLM__CASE="${CCLM__LOCK_CASE}"
case "${CCLM__LOCK_ROLE}" in
owner)
  ClaimOrExitCase
  [[ "${cclmCaseOwner}" == true ]]
  sleep 0.5
  RecordCase ran 0
  RecordCase skipped 200
  touch "${cclmResultsDir}/done"
  ReleaseCaseLock
  ;;
waiter)
  ClaimOrExitCase
  ;;
*)
  printf 'unknown role\n' >&2
  exit 99
  ;;
esac
`

func TestExtractScriptsNilFS(t *testing.T) {
	dir, err := extractScripts(nil)
	if err != nil {
		t.Fatalf("extractScripts(nil): %v", err)
	}
	if dir != "" {
		t.Fatalf("got %q, want empty dir for nil FS", dir)
	}
}
