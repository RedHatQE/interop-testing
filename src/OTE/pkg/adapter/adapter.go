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
	Name     string   `json:"name"`               // OTE test name, e.g. "[sig-acm-policy] ..."
	Product  string   `json:"product"`            // routes the spec to an extension (acm|quay|acs|odf|cnv)
	Category string   `json:"category,omitempty"` // -> tags["category"] (functional area)
	Labels   []string `json:"labels,omitempty"`   // scenario/depth labels, e.g. OPP, ACM-VIRT, SMOKE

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

// BuildSpecsByProductFS walks a filesystem (e.g. the embedded per-product
// scenario tree), merges every *.json manifest it finds, and returns specs
// grouped by product. Each product's directory owns its scenarios.json.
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
		var m Manifest
		if err := json.Unmarshal(b, &m); err != nil {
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
	var m Manifest
	if err := json.Unmarshal(data, &m); err != nil {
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
		timeout = d
	}

	scCopy := sc // capture by value for the closure
	run := func(ctx context.Context) *et.ExtensionTestResult {
		return runScenario(ctx, scCopy)
	}

	spec := &et.ExtensionTestSpec{
		Name:        sc.Name,
		Labels:      sets.New(sc.Labels...),
		Tags:        tags,
		Lifecycle:   lifecycle(sc.Lifecycle),
		Timeout:     timeout,
		Run:         run,
		RunParallel: run,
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
	// both command arg expansion and workDir expansion.
	tsDir := getTestSuitesDir()
	if tsDir == "" && (sc.WorkDir != "" || len(sc.Command) > 0) {
		return result(sc, start, time.Now(), et.ResultFailed,
			"", "OTE__TS__DIR could not be determined (not set and executable path unavailable)")
	}

	// Temporarily set OTE__TS__DIR in the current process environment for expansion.
	// This allows os.ExpandEnv to resolve ${OTE__TS__DIR} in both command args and workDir.
	if tsDir != "" {
		oldVal := os.Getenv("OTE__TS__DIR")
		os.Setenv("OTE__TS__DIR", tsDir)
		defer func() {
			if oldVal == "" {
				os.Unsetenv("OTE__TS__DIR")
			} else {
				os.Setenv("OTE__TS__DIR", oldVal)
			}
		}()
	}

	// Expand env vars in command args (e.g., ${OTE__TS__DIR}/utils/check-harness.sh).
	expandedCmd := make([]string, len(sc.Command))
	for i, arg := range sc.Command {
		expandedCmd[i] = os.ExpandEnv(arg)
	}

	// Expand environment variables in workDir (e.g., ${OTE__TS__DIR}).
	expandedWorkDir := os.ExpandEnv(sc.WorkDir)

	cmd := exec.CommandContext(runCtx, expandedCmd[0], expandedCmd[1:]...)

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
		// Command finished normally (or failed).
		if err != nil {
			if exitErr, ok := err.(*exec.ExitError); ok {
				exitCode := exitErr.ExitCode()
				// Exit code 2 is the OTE/interop convention for skip.
				if exitCode == 2 {
					return result(sc, start, time.Now(), et.ResultSkipped,
						buf.String(), "exit code 2 (skip)")
				}
				// Any other non-zero exit is a failure.
				res = et.ResultFailed
				errMsg = err.Error()
			} else {
				res = et.ResultFailed
				errMsg = err.Error()
			}
		}
	case <-runCtx.Done():
		// Timeout or cancellation: gracefully kill the process group.
		if cmd.Process != nil {
			// Send SIGTERM to the process group, giving scripts a chance to clean up.
			_ = syscall.Kill(-cmd.Process.Pid, syscall.SIGTERM)

			// Wait for graceful shutdown or force kill.
			timer := time.NewTimer(gracefulKillDelay)
			select {
			case <-done:
				// Process exited gracefully.
				timer.Stop()
			case <-timer.C:
				// Graceful shutdown timed out; force kill the process group.
				_ = syscall.Kill(-cmd.Process.Pid, syscall.SIGKILL)
				<-done // wait for the forced termination
			}
		}
		res = et.ResultFailed
		errMsg = "timeout or context cancelled"
	}

	return result(sc, start, time.Now(), res, buf.String(), errMsg)
}

func result(sc ScenarioSpec, start, end time.Time, res et.Result, output, errMsg string) *et.ExtensionTestResult {
	s := dbtime.DBTime(start)
	e := dbtime.DBTime(end)
	r := &et.ExtensionTestResult{
		Name:      sc.Name,
		Lifecycle: lifecycle(sc.Lifecycle),
		Duration:  int64(end.Sub(start)),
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
