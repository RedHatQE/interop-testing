// Package adapter is a generic, exec-based OTE adapter: it turns a JSON list of
// ScenarioSpec entries into OTE ExtensionTestSpecs, running each scenario as a
// subprocess. There is no per-product or per-plugin branching — every scenario
// is just a command to exec, with tags/labels/lifecycle/env-gating from JSON.
//
// This is the scenario-JSON-driven model (cf. chaos-tests-extension's pkg/krkn).
package adapter

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io/fs"
	"os"
	"os/exec"
	"path"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/openshift-eng/openshift-tests-extension/pkg/dbtime"
	et "github.com/openshift-eng/openshift-tests-extension/pkg/extension/extensiontests"
	"github.com/openshift-eng/openshift-tests-extension/pkg/util/sets"
)

const (
	// maxOutputBytes caps the combined stdout+stderr buffer to prevent memory exhaustion
	// on long-running scripts with set -x. 10 MB should be enough for failure diagnostics.
	maxOutputBytes = 10 * 1024 * 1024

	// gracefulKillDelay is the time we wait for a process to exit after SIGTERM before
	// escalating to SIGKILL. This gives scripts a chance to clean up cluster state.
	gracefulKillDelay = 10 * time.Second

	// groupCleanupGrace is the window descendants get to finish their own
	// TERM cleanup after the group leader has exited, before the adapter
	// reaps the remaining group members.
	groupCleanupGrace = 5 * time.Second

	// skipExitCode is the exit code a scenario script uses to report "skip".
	// It must stay clear of the codes shells and CLI tools already use for
	// their own failures: bash exits 1 and 2 for errors (including syntax
	// errors), 126/127 for permission/lookup failures and 128+n for signals.
	// 200 is outside all of those ranges, so a skip can never be confused
	// with a broken script.
	skipExitCode = 200
)

// getTestSuitesDir returns the OTE__TS__DIR value, or a fallback if not set.
// Fallback: executable directory + "/test-suites". This makes the behavior
// predictable for deliverable artifacts (container images, releases) where the
// caller can invoke from anywhere. For `go run` / `go test`, set OTE__TS__DIR
// explicitly in the Makefile or test environment.
func getTestSuitesDir() string {
	if dir := os.Getenv("OTE__TS__DIR"); dir != "" {
		return dir
	}
	// Fallback: executable location + test-suites/
	exe, err := os.Executable()
	if err != nil {
		return "" // Will fail later with clear error if workDir needs it
	}
	return filepath.Join(filepath.Dir(exe), "test-suites")
}

// ScenarioSpec is one test, defined entirely in JSON.
type ScenarioSpec struct {
	Name string `json:"name"` // OTE test name, e.g. "[sig-acm-policy] ..."
	// OriginalName records the previous name when a test is renamed, so the
	// OTE `update` metadata command accepts the rename (it refuses silent
	// removals).
	OriginalName string   `json:"originalName,omitempty"`
	Product      string   `json:"product"`            // routes the spec to an extension (acm|quay|acs|odf|cnv)
	Category     string   `json:"category,omitempty"` // -> tags["category"] (functional area)
	Labels       []string `json:"labels,omitempty"`   // scenario/depth labels, e.g. OPP, ACM-VIRT, SMOKE

	// Tags are arbitrary extra key/value tags merged into the spec's tags
	// (e.g. {"tier":"0","owner":"interop-qe"}). "product" and "category" are
	// reserved and always win over anything set here.
	Tags map[string]string `json:"tags,omitempty"`

	Lifecycle string `json:"lifecycle,omitempty"` // "informing" | "blocking" (default blocking)
	Timeout   string `json:"timeout,omitempty"`   // Go duration, e.g. "30m"
	Include   string `json:"include,omitempty"`   // CEL env gate, e.g. platform=="aws"

	// Execution.
	Command     []string          `json:"command"`                  // argv; Command[0] is the binary
	Env         map[string]string `json:"env,omitempty"`            // extra env for the subprocess
	WorkDir     string            `json:"workDir,omitempty"`        // cwd for the subprocess
	SkipIfUnset []string          `json:"skipIfEnvUnset,omitempty"` // skip if any of these env vars is unset
}

// Manifest is the top-level JSON structure (interop_scenarios.json).
type Manifest struct {
	Scenarios []ScenarioSpec `json:"scenarios"`
}

// decodeManifest decodes a scenario manifest strictly: an unknown key is a
// build error instead of a silently ignored field (a typo like "labes" would
// otherwise drop a scenario's labels without a trace).
func decodeManifest(b []byte) (*Manifest, error) {
	var m Manifest
	dec := json.NewDecoder(bytes.NewReader(b))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&m); err != nil {
		return nil, err
	}
	return &m, nil
}

// BuildSpecsByProductFS walks a filesystem (e.g. the embedded per-product
// scenario tree), merges every *.json manifest it finds, and returns specs
// grouped by product. Each product owns a directory (acm/, acs/, cnv/,
// odf/, quay/) containing per-area files such as acm/policy.json.
func BuildSpecsByProductFS(fsys fs.FS) (map[string]et.ExtensionTestSpecs, error) {
	var merged []ScenarioSpec
	err := fs.WalkDir(fsys, ".", func(p string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if d.IsDir() || path.Ext(p) != ".json" {
			return nil
		}
		b, err := fs.ReadFile(fsys, p)
		if err != nil {
			return fmt.Errorf("reading %s: %w", p, err)
		}
		var m *Manifest
		m, err = decodeManifest(b)
		if err != nil {
			return fmt.Errorf("parsing %s: %w", p, err)
		}
		merged = append(merged, m.Scenarios...)
		return nil
	})
	if err != nil {
		return nil, err
	}
	return buildSpecs(merged)
}

// BuildSpecsByProduct parses a single manifest and returns specs grouped by product.
func BuildSpecsByProduct(data []byte) (map[string]et.ExtensionTestSpecs, error) {
	m, err := decodeManifest(data)
	if err != nil {
		return nil, fmt.Errorf("parsing scenarios manifest: %w", err)
	}
	return buildSpecs(m.Scenarios)
}

func buildSpecs(scenarios []ScenarioSpec) (map[string]et.ExtensionTestSpecs, error) {
	out := map[string]et.ExtensionTestSpecs{}
	seen := map[string]bool{}
	for i := range scenarios {
		sc := scenarios[i]
		if sc.Name == "" {
			return nil, fmt.Errorf("scenario %d: name is required", i)
		}
		if sc.Product == "" {
			return nil, fmt.Errorf("scenario %q: product is required", sc.Name)
		}
		if len(sc.Command) == 0 {
			return nil, fmt.Errorf("scenario %q: command is required", sc.Name)
		}
		if seen[sc.Name] {
			return nil, fmt.Errorf("duplicate scenario name %q", sc.Name)
		}
		seen[sc.Name] = true

		spec, err := toSpec(sc)
		if err != nil {
			return nil, fmt.Errorf("scenario %q: %w", sc.Name, err)
		}
		out[sc.Product] = append(out[sc.Product], spec)
	}
	return out, nil
}

func toSpec(sc ScenarioSpec) (*et.ExtensionTestSpec, error) {
	// Reject unrecognized lifecycle values instead of silently mapping them to
	// blocking: a typo like "Informing" would otherwise turn an informing test
	// into a blocking one.
	switch sc.Lifecycle {
	case "", "informing", "blocking":
	default:
		return nil, fmt.Errorf("invalid lifecycle %q (want \"informing\" or \"blocking\")", sc.Lifecycle)
	}

	tags := map[string]string{}
	for k, v := range sc.Tags { // arbitrary extra tags from JSON
		tags[k] = v
	}
	// Make these tags authoritative: always set, "" if not provided. This simplifies
	// qualifiers — no need to check existence before comparing values.
	tags["product"] = sc.Product
	tags["category"] = sc.Category

	var timeout time.Duration
	if sc.Timeout != "" {
		d, err := time.ParseDuration(sc.Timeout)
		if err != nil {
			return nil, fmt.Errorf("invalid timeout %q: %w", sc.Timeout, err)
		}
		// time.ParseDuration accepts zero and negative values; a non-positive
		// timeout would expire the run context at once and fail the scenario
		// before the command starts.  Reject it at build time like an
		// unparsable one.  Use an empty timeout for "no timeout".
		if d <= 0 {
			return nil, fmt.Errorf("invalid timeout %q: must be positive", sc.Timeout)
		}
		timeout = d
	}

	scCopy := sc // capture by value for the closure
	run := func(ctx context.Context) *et.ExtensionTestResult {
		return runScenario(ctx, scCopy)
	}

	spec := &et.ExtensionTestSpec{
		Name:         sc.Name,
		OriginalName: sc.OriginalName,
		Labels:       sets.New(sc.Labels...),
		Tags:         tags,
		Lifecycle:    lifecycle(sc.Lifecycle),
		Timeout:      timeout,
		Run:          run,
		RunParallel:  run,
	}
	if sc.Include != "" {
		spec.Include(sc.Include) // environment gating (CEL)
	}
	return spec, nil
}

func lifecycle(s string) et.Lifecycle {
	if s == "informing" {
		return et.LifecycleInforming
	}
	return et.LifecycleBlocking
}

// limitedBuffer is a bytes.Buffer that stops accepting writes after reaching max bytes.
// This prevents unbounded memory growth from verbose script output (set -x).
type limitedBuffer struct {
	buf       bytes.Buffer
	max       int
	truncated bool
}

func (lb *limitedBuffer) Write(p []byte) (n int, err error) {
	if lb.truncated {
		return len(p), nil // discard
	}
	available := lb.max - lb.buf.Len()
	if available <= 0 {
		lb.truncated = true
		return len(p), nil
	}
	if len(p) > available {
		lb.buf.Write(p[:available])
		lb.truncated = true
		return len(p), nil
	}
	return lb.buf.Write(p)
}

func (lb *limitedBuffer) String() string {
	s := lb.buf.String()
	if lb.truncated {
		s += fmt.Sprintf("\n[... output truncated at %d bytes]", lb.max)
	}
	return s
}

// runScenario execs the scenario's command and maps the outcome to an OTE result.
func runScenario(ctx context.Context, sc ScenarioSpec) *et.ExtensionTestResult {
	start := time.Now()

	// Skip if a required env var is missing.
	for _, k := range sc.SkipIfUnset {
		if os.Getenv(k) == "" {
			return result(sc, start, time.Now(), et.ResultSkipped,
				fmt.Sprintf("%s not set; skipping", k), "")
		}
	}

	runCtx := ctx
	if sc.Timeout != "" {
		if d, err := time.ParseDuration(sc.Timeout); err == nil {
			var cancel context.CancelFunc
			runCtx, cancel = context.WithTimeout(ctx, d)
			defer cancel()
		}
	}

	// Resolve OTE__TS__DIR first (before any expansion), so it's available for
	// both command arg expansion and workDir expansion.  A scenario-level env
	// override wins: the same resolved value is used for the placeholder
	// expansion and injected into the child environment, so a script cannot
	// execute from one asset tree and load helpers from another.
	tsDir := ""
	if v, ok := sc.Env["OTE__TS__DIR"]; ok && v != "" {
		tsDir = v
	} else {
		tsDir = getTestSuitesDir()
	}
	if tsDir == "" && (sc.WorkDir != "" || len(sc.Command) > 0) {
		return result(sc, start, time.Now(), et.ResultFailed,
			"", "OTE__TS__DIR could not be determined (not set, no scenario override, and executable path unavailable)")
	}

	// Expand the adapter-owned asset placeholder in command args and workDir
	// (e.g., ${OTE__TS__DIR}/utils/check-harness.sh) without touching the
	// process environment: runScenario can run concurrently (RunParallel), so
	// mutating os.Environ here would race with parallel scenarios.  Only the
	// ${OTE__TS__DIR} placeholder is substituted: every other $ expression
	// reaches the child verbatim, so shell constructs like ${VAR:-default} or
	// positional parameters are evaluated by the child shell against the child
	// environment (which carries the scenario's env overrides), not silently
	// replaced from the parent's environment.
	expandedCmd := make([]string, len(sc.Command))
	for i, arg := range sc.Command {
		expandedCmd[i] = expandTSDir(arg, tsDir)
	}
	expandedWorkDir := expandTSDir(sc.WorkDir, tsDir)

	cmd := exec.CommandContext(runCtx, expandedCmd[0], expandedCmd[1:]...)

	var groupTermMu sync.Mutex
	var groupTermTime time.Time
	// recordGroupTerm remembers when the process group received SIGTERM.
	// Cancel runs on the exec package's goroutine while the Done branch
	// below runs here, so the shared value is guarded by a mutex.
	recordGroupTerm := func() {
		groupTermMu.Lock()
		defer groupTermMu.Unlock()
		if groupTermTime.IsZero() {
			groupTermTime = time.Now()
		}
	}
	groupTermDeadline := func() time.Time {
		groupTermMu.Lock()
		defer groupTermMu.Unlock()
		if groupTermTime.IsZero() {
			return time.Now().Add(groupCleanupGrace)
		}
		return groupTermTime.Add(gracefulKillDelay)
	}

	// On timeout, the default Cancel SIGKILLs the direct child immediately,
	// before the script's TERM/EXIT traps can run. Send SIGTERM to the whole
	// process group instead; the runCtx.Done() branch below escalates to
	// SIGKILL after gracefulKillDelay.
	cmd.Cancel = func() error {
		if cmd.Process == nil {
			return os.ErrProcessDone
		}
		recordGroupTerm()
		if err := syscall.Kill(-cmd.Process.Pid, syscall.SIGTERM); err != nil && err != syscall.ESRCH {
			return err
		}
		return nil
	}

	// Set up environment: start with current environ, ensure OTE__TS__DIR is set,
	// then apply scenario-specific overrides.
	cmd.Env = os.Environ()
	if tsDir != "" {
		cmd.Env = append(cmd.Env, "OTE__TS__DIR="+tsDir)
	}
	for k, v := range sc.Env {
		cmd.Env = append(cmd.Env, k+"="+v)
	}

	cmd.Dir = expandedWorkDir

	// Set process group so we can kill the whole tree on timeout. This prevents
	// orphaned oc/curl/skopeo processes when a scenario times out.
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}

	// Bound the post-exit wait for output pipes: a child that starts its own
	// session and keeps stdout/stderr open would otherwise hold cmd.Wait (and
	// the final <-done receive in the timeout path) open past every signal.
	cmd.WaitDelay = gracefulKillDelay

	// Bounded buffer to prevent memory exhaustion on long scripts with set -x.
	buf := &limitedBuffer{max: maxOutputBytes}
	cmd.Stdout = buf
	cmd.Stderr = buf

	res := et.ResultPassed
	errMsg := ""

	if err := cmd.Start(); err != nil {
		return result(sc, start, time.Now(), et.ResultFailed,
			"", fmt.Sprintf("failed to start command: %v", err))
	}

	// Wait for command completion or context cancellation.
	done := make(chan error, 1)
	go func() {
		done <- cmd.Wait()
	}()

	select {
	case err := <-done:
		if runCtx.Err() != nil {
			// The context expired and cmd.Cancel delivered SIGTERM to the
			// process group; the group leader has exited. The os/exec watcher
			// can return before it calls Cancel, so deliver the group SIGTERM
			// here as well: it is idempotent, and it stamps the TERM time so
			// the grace below measures the full gracefulKillDelay window. A
			// descendant can still be running its TERM cleanup, so the
			// remaining members get whatever remains of gracefulKillDelay
			// measured from the group TERM before they are reaped.
			if cmd.Process != nil {
				recordGroupTerm()
				_ = syscall.Kill(-cmd.Process.Pid, syscall.SIGTERM)
			}
			reapGroupAfterGrace(cmd, groupTermDeadline())
			return result(sc, start, time.Now(), et.ResultFailed,
				buf.String(), "timeout or context cancelled")
		}
		// Command finished normally (or failed).
		if err != nil {
			if exitErr, ok := err.(*exec.ExitError); ok {
				exitCode := exitErr.ExitCode()
				// Exit code 200 is the OTE/interop convention for skip; it is
				// deliberately outside the range shells and CLI tools use for
				// their own errors (see skipExitCode).
				if exitCode == skipExitCode {
					return result(sc, start, time.Now(), et.ResultSkipped,
						buf.String(), fmt.Sprintf("exit code %d (skip)", skipExitCode))
				}
				// Any other non-zero exit is a failure.
				res = et.ResultFailed
				errMsg = failureMessage(err, buf.String())
			} else {
				res = et.ResultFailed
				errMsg = failureMessage(err, buf.String())
			}
		}
	case <-runCtx.Done():
		// Timeout or cancellation: gracefully kill the process group. The
		// first SIGTERM normally comes from cmd.Cancel (the watcher in
		// os/exec); repeat it in case Cancel could not deliver it, giving
		// scripts a chance to run their TERM/EXIT traps.
		if cmd.Process != nil {
			recordGroupTerm()
			_ = syscall.Kill(-cmd.Process.Pid, syscall.SIGTERM)

			// Wait for graceful shutdown or force kill.
			timer := time.NewTimer(gracefulKillDelay)
			select {
			case <-done:
				// Process exited gracefully. Completion of the group leader
				// does not establish completion of its process group: a
				// descendant can still be running its TERM cleanup, so the
				// remaining members get whatever remains of gracefulKillDelay
				// measured from the group TERM before they are reaped.
				timer.Stop()
				reapGroupAfterGrace(cmd, groupTermDeadline())
			case <-timer.C:
				// Graceful shutdown timed out; force kill the process group.
				_ = syscall.Kill(-cmd.Process.Pid, syscall.SIGKILL)
				<-done // bounded by cmd.WaitDelay
			}
		}
		res = et.ResultFailed
		errMsg = "timeout or context cancelled"
	}

	return result(sc, start, time.Now(), res, buf.String(), errMsg)
}

// failureMessage makes a failed scenario's JUnit entry actionable: the
// framework's JUnit rendering of a failed test carries only the error
// message (the captured output is dropped for failures), and the exit
// status alone ("exit status 1") does not say which check failed. The
// scenario scripts report their failing check on stderr, so the tail of
// the combined output travels in the error message.
func failureMessage(err error, output string) string {
	msg := err.Error()
	tail := outputTail(output, 20, 2048)
	if tail == "" {
		return msg
	}
	return msg + "\n" + tail
}

// outputTail returns the last non-empty lines of output, at most maxLines
// lines and maxBytes bytes.
func outputTail(output string, maxLines, maxBytes int) string {
	lines := strings.Split(strings.ReplaceAll(output, "\r\n", "\n"), "\n")
	for len(lines) > 0 && strings.TrimSpace(lines[len(lines)-1]) == "" {
		lines = lines[:len(lines)-1]
	}
	if len(lines) > maxLines {
		lines = lines[len(lines)-maxLines:]
	}
	tail := strings.Join(lines, "\n")
	if len(tail) > maxBytes {
		tail = tail[len(tail)-maxBytes:]
	}
	return tail
}

func result(sc ScenarioSpec, start, end time.Time, res et.Result, output, errMsg string) *et.ExtensionTestResult {
	s := dbtime.DBTime(start)
	e := dbtime.DBTime(end)
	r := &et.ExtensionTestResult{
		Name:      sc.Name,
		Lifecycle: lifecycle(sc.Lifecycle),
		Duration:  end.Sub(start).Milliseconds(),
		StartTime: &s,
		EndTime:   &e,
		Result:    res,
		Output:    output,
	}
	if errMsg != "" {
		r.Error = errMsg
	}
	return r
}

// groupHasMembers reports whether any process remains in cmd's process
// group (the group leader itself has already exited).
func groupHasMembers(cmd *exec.Cmd) bool {
	return cmd.Process != nil && syscall.Kill(-cmd.Process.Pid, 0) == nil
}

// reapGroupAfterGrace waits for remaining group members to exit on their
// own after the group SIGTERM, then SIGKILLs whatever is left so no
// orphaned oc/curl/skopeo child survives the scenario. The caller passes
// the deadline measured from the group TERM (gracefulKillDelay), with a
// bounded groupCleanupGrace fallback when no TERM time is available (leader
// exited without cancellation).
func reapGroupAfterGrace(cmd *exec.Cmd, deadline time.Time) {
	if cmd.Process == nil {
		return
	}
	for groupHasMembers(cmd) {
		if time.Now().After(deadline) {
			_ = syscall.Kill(-cmd.Process.Pid, syscall.SIGKILL)
			return
		}
		time.Sleep(100 * time.Millisecond)
	}
}

// expandTSDir substitutes the adapter-owned ${OTE__TS__DIR} placeholder with
// the scenario's resolved test-suite directory.  No other $ expression is
// touched: those belong to the child shell (see runScenario).
func expandTSDir(s, tsDir string) string {
	if tsDir == "" {
		return s
	}
	return strings.ReplaceAll(s, "${OTE__TS__DIR}", tsDir)
}
