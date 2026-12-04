package adapter

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	et "github.com/openshift-eng/openshift-tests-extension/pkg/extension/extensiontests"
)

func TestBuildSpecs_ValidScenarios(t *testing.T) {
	scenarios := []ScenarioSpec{
		{
			Name:     "[sig-test] test one",
			Product:  "testproduct",
			Category: "test-category",
			Labels:   []string{"SMOKE"},
			Command:  []string{"echo", "hello"},
		},
		{
			Name:    "[sig-test] test two",
			Product: "testproduct",
			Command: []string{"true"},
		},
	}

	specs, err := buildSpecs(scenarios)
	if err != nil {
		t.Fatalf("buildSpecs failed: %v", err)
	}

	if len(specs) != 1 {
		t.Fatalf("expected 1 product, got %d", len(specs))
	}

	prodSpecs, ok := specs["testproduct"]
	if !ok {
		t.Fatal("expected testproduct in specs")
	}

	if len(prodSpecs) != 2 {
		t.Fatalf("expected 2 specs for testproduct, got %d", len(prodSpecs))
	}

	// Check first spec
	spec1 := prodSpecs[0]
	if spec1.Name != "[sig-test] test one" {
		t.Errorf("unexpected name: %s", spec1.Name)
	}
	if spec1.Tags["product"] != "testproduct" {
		t.Errorf("expected product tag, got %s", spec1.Tags["product"])
	}
	if spec1.Tags["category"] != "test-category" {
		t.Errorf("expected category tag, got %s", spec1.Tags["category"])
	}
	if !spec1.Labels.Has("SMOKE") {
		t.Error("expected SMOKE label")
	}
}

func TestBuildSpecs_DuplicateName(t *testing.T) {
	scenarios := []ScenarioSpec{
		{Name: "[sig-test] dupe", Product: "prod1", Command: []string{"true"}},
		{Name: "[sig-test] dupe", Product: "prod2", Command: []string{"true"}},
	}

	_, err := buildSpecs(scenarios)
	if err == nil {
		t.Fatal("expected error for duplicate name")
	}
	if !strings.Contains(err.Error(), "duplicate") {
		t.Errorf("expected duplicate error, got: %v", err)
	}
}

func TestBuildSpecs_MissingRequired(t *testing.T) {
	tests := []struct {
		name     string
		scenario ScenarioSpec
		errMatch string
	}{
		{
			name:     "missing name",
			scenario: ScenarioSpec{Product: "prod", Command: []string{"true"}},
			errMatch: "name is required",
		},
		{
			name:     "missing product",
			scenario: ScenarioSpec{Name: "[sig-test] test", Command: []string{"true"}},
			errMatch: "product is required",
		},
		{
			name:     "missing command",
			scenario: ScenarioSpec{Name: "[sig-test] test", Product: "prod"},
			errMatch: "command is required",
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			_, err := buildSpecs([]ScenarioSpec{tt.scenario})
			if err == nil {
				t.Fatal("expected error")
			}
			if !strings.Contains(err.Error(), tt.errMatch) {
				t.Errorf("expected error containing %q, got: %v", tt.errMatch, err)
			}
		})
	}
}

func TestToSpec_TimeoutParsing(t *testing.T) {
	tests := []struct {
		timeout string
		valid   bool
		want    time.Duration
	}{
		{"30m", true, 30 * time.Minute},
		{"2h", true, 2 * time.Hour},
		{"invalid", false, 0},
		// Zero and negative durations parse but expire the run context at
		// once, so they are rejected like unparsable values.
		{"0s", false, 0},
		{"-5m", false, 0},
	}

	for _, tt := range tests {
		t.Run(tt.timeout, func(t *testing.T) {
			sc := ScenarioSpec{
				Name:    "[sig-test] timeout test",
				Product: "prod",
				Command: []string{"true"},
				Timeout: tt.timeout,
			}

			spec, err := toSpec(sc)
			if tt.valid {
				if err != nil {
					t.Fatalf("unexpected error: %v", err)
				}
				if spec.Timeout != tt.want {
					t.Errorf("expected timeout %v, got %v", tt.want, spec.Timeout)
				}
			} else {
				if err == nil {
					t.Fatal("expected error for invalid timeout")
				}
			}
		})
	}
}

func TestToSpec_InvalidLifecycle(t *testing.T) {
	// An unrecognized lifecycle value must be rejected at build time, not
	// silently mapped to blocking.
	_, err := toSpec(ScenarioSpec{
		Name:      "[sig-test] bad lifecycle",
		Product:   "prod",
		Command:   []string{"true"},
		Lifecycle: "Informing",
	})
	if err == nil || !strings.Contains(err.Error(), "lifecycle") {
		t.Errorf("expected lifecycle validation error, got: %v", err)
	}
}

func TestLifecycle(t *testing.T) {
	tests := []struct {
		input string
		want  et.Lifecycle
	}{
		{"informing", et.LifecycleInforming},
		{"blocking", et.LifecycleBlocking},
		{"", et.LifecycleBlocking}, // default
		{"unknown", et.LifecycleBlocking},
	}

	for _, tt := range tests {
		t.Run(tt.input, func(t *testing.T) {
			got := lifecycle(tt.input)
			if got != tt.want {
				t.Errorf("lifecycle(%q) = %v, want %v", tt.input, got, tt.want)
			}
		})
	}
}

func TestRunScenario_SkipIfEnvUnset(t *testing.T) {
	sc := ScenarioSpec{
		Name:        "[sig-test] skip test",
		Product:     "prod",
		Command:     []string{"true"},
		SkipIfUnset: []string{"NONEXISTENT_VAR_12345"},
	}

	result := runScenario(context.Background(), sc)
	if result.Result != et.ResultSkipped {
		t.Errorf("expected skipped, got %v", result.Result)
	}
	if !strings.Contains(result.Output, "NONEXISTENT_VAR_12345") {
		t.Errorf("expected skip message to mention var, got: %s", result.Output)
	}
}

func TestRunScenario_SkipExitCode(t *testing.T) {
	sc := ScenarioSpec{
		Name:    "[sig-test] skip exit code test",
		Product: "prod",
		Command: []string{"sh", "-c", fmt.Sprintf("exit %d", skipExitCode)},
	}

	result := runScenario(context.Background(), sc)
	if result.Result != et.ResultSkipped {
		t.Errorf("expected skipped for exit %d, got %v", skipExitCode, result.Result)
	}
}

func TestRunScenario_ExitCodeTwoIsFailure(t *testing.T) {
	// Exit code 2 is what bash uses for syntax errors and builtin misuse;
	// it must NOT be reported as a skip (regression: a broken script used to
	// pass as skipped).
	sc := ScenarioSpec{
		Name:    "[sig-test] exit 2 test",
		Product: "prod",
		Command: []string{"sh", "-c", "exit 2"},
	}

	result := runScenario(context.Background(), sc)
	if result.Result != et.ResultFailed {
		t.Errorf("expected failed for exit 2, got %v", result.Result)
	}
}

func TestRunScenario_Pass(t *testing.T) {
	sc := ScenarioSpec{
		Name:    "[sig-test] pass test",
		Product: "prod",
		Command: []string{"echo", "success"},
	}

	result := runScenario(context.Background(), sc)
	if result.Result != et.ResultPassed {
		t.Errorf("expected passed, got %v: %s", result.Result, result.Error)
	}
	if !strings.Contains(result.Output, "success") {
		t.Errorf("expected output to contain 'success', got: %s", result.Output)
	}
}

func TestRunScenario_Fail(t *testing.T) {
	sc := ScenarioSpec{
		Name:    "[sig-test] fail test",
		Product: "prod",
		Command: []string{"sh", "-c", "echo 'FAIL: the check exploded' >&2; exit 1"},
	}

	result := runScenario(context.Background(), sc)
	if result.Result != et.ResultFailed {
		t.Errorf("expected failed, got %v", result.Result)
	}
	// The framework's JUnit rendering drops Output for failed tests, so the
	// scenario's failure reason must travel in the error message.
	if !strings.Contains(result.Error, "exit status 1") {
		t.Errorf("expected exit status in error, got: %s", result.Error)
	}
	if !strings.Contains(result.Error, "FAIL: the check exploded") {
		t.Errorf("expected the scenario's failure reason in error, got: %s", result.Error)
	}
}

func TestFailureMessage(t *testing.T) {
	err := fmt.Errorf("exit status 1")
	if got := failureMessage(err, ""); got != "exit status 1" {
		t.Errorf("empty output should keep the bare error, got %q", got)
	}
	got := failureMessage(err, "line1\nFAIL: something\n\n")
	if !strings.Contains(got, "exit status 1") || !strings.Contains(got, "FAIL: something") {
		t.Errorf("expected error plus output tail, got %q", got)
	}
	if got != "exit status 1\nline1\nFAIL: something" {
		t.Errorf("trailing blank lines should be dropped, got %q", got)
	}
}

func TestOutputTail(t *testing.T) {
	if got := outputTail("", 5, 100); got != "" {
		t.Errorf("empty output, got %q", got)
	}
	var sb strings.Builder
	for i := 1; i <= 10; i++ {
		fmt.Fprintf(&sb, "line%d\n", i)
	}
	got := outputTail(sb.String(), 3, 1000)
	if got != "line8\nline9\nline10" {
		t.Errorf("expected the last 3 lines, got %q", got)
	}
	got = outputTail("abcdef\nghijkl", 10, 4)
	if got != "ijkl" {
		t.Errorf("expected the byte cap to keep the tail, got %q", got)
	}
	got = outputTail("crlf\r\nlines\r\n", 10, 1000)
	if got != "crlf\nlines" {
		t.Errorf("expected CRLF normalization and trailing blank drop, got %q", got)
	}
}

func TestRunScenario_Timeout(t *testing.T) {
	if testing.Short() {
		t.Skip("skipping timeout test in short mode")
	}

	sc := ScenarioSpec{
		Name:    "[sig-test] timeout test",
		Product: "prod",
		Command: []string{"sleep", "30"},
		Timeout: "100ms",
	}

	result := runScenario(context.Background(), sc)
	if result.Result != et.ResultFailed {
		t.Errorf("expected failed on timeout, got %v", result.Result)
	}
	if !strings.Contains(result.Error, "timeout") {
		t.Errorf("expected timeout in error, got: %s", result.Error)
	}
}

func TestRunScenario_TimeoutRunsTermTrap(t *testing.T) {
	if testing.Short() {
		t.Skip("skipping timeout test in short mode")
	}

	// Regression test: on timeout the adapter used to SIGKILL the script's
	// shell immediately (default exec.Cancel), so a `trap ... TERM` cleanup
	// never ran. The timeout must deliver SIGTERM to the process group first.
	sc := ScenarioSpec{
		Name:    "[sig-test] timeout term trap test",
		Product: "prod",
		Command: []string{"sh", "-c", "trap 'echo CLEANED' TERM; sleep 30"},
		Timeout: "500ms",
	}

	result := runScenario(context.Background(), sc)
	if result.Result != et.ResultFailed {
		t.Errorf("expected failed on timeout, got %v", result.Result)
	}
	if !strings.Contains(result.Error, "timeout") {
		t.Errorf("expected timeout in error, got: %s", result.Error)
	}
	if !strings.Contains(result.Output, "CLEANED") {
		t.Errorf("TERM trap did not run before the kill; output: %q", result.Output)
	}
}

func TestRunScenario_PreservesShellExpressions(t *testing.T) {
	// The adapter substitutes only the ${OTE__TS__DIR} placeholder: a shell
	// construct like ${VAR:-default} belongs to the child shell and must reach
	// it verbatim (regression: os.Expand used to replace the whole expression
	// with empty text).
	sc := ScenarioSpec{
		Name:    "[sig-test] shell expression preservation test",
		Product: "prod",
		Command: []string{"sh", "-c", `v="${MISSING_VAR_12345:-fallback}"; printf '%s' "$v"`},
	}

	result := runScenario(context.Background(), sc)
	if result.Result != et.ResultPassed {
		t.Fatalf("expected passed, got %v: %s", result.Result, result.Error)
	}
	if got := strings.TrimSpace(result.Output); got != "fallback" {
		t.Errorf("shell default expression was not preserved for the child shell; output: %q", got)
	}
}

func TestRunScenario_ScenarioEnvOverridesTSDir(t *testing.T) {
	// A scenario-level OTE__TS__DIR override must drive the placeholder
	// expansion and the child environment alike: expansion must not silently
	// use the parent's value while the child sees the override.
	tsDir := t.TempDir()
	parentDir := t.TempDir()

	orig := os.Getenv("OTE__TS__DIR")
	t.Cleanup(func() {
		if orig != "" {
			os.Setenv("OTE__TS__DIR", orig)
		} else {
			os.Unsetenv("OTE__TS__DIR")
		}
	})
	os.Setenv("OTE__TS__DIR", parentDir)

	sc := ScenarioSpec{
		Name:    "[sig-test] scenario env tsdir override",
		Product: "prod",
		Command: []string{"printf", "%s", "${OTE__TS__DIR}"},
		WorkDir: "${OTE__TS__DIR}",
		Env:     map[string]string{"OTE__TS__DIR": tsDir},
	}

	result := runScenario(context.Background(), sc)
	if result.Result != et.ResultPassed {
		t.Fatalf("expected passed, got %v: %s", result.Result, result.Error)
	}
	if got := strings.TrimSpace(result.Output); got != tsDir {
		t.Errorf("scenario env override not used for expansion: got %q, want %q", got, tsDir)
	}
}

func TestRunScenario_RunsWithTSDirUnset(t *testing.T) {
	// This test verifies that a scenario still runs when OTE__TS__DIR is not
	// set: the fallback resolution must not break execution.  The WorkDir is
	// a literal path (the fallback directory itself does not exist in the
	// test environment), so this covers command execution only, not a
	// fallback-expanded WorkDir.

	// Save and restore original env
	orig := os.Getenv("OTE__TS__DIR")
	defer func() {
		if orig != "" {
			os.Setenv("OTE__TS__DIR", orig)
		} else {
			os.Unsetenv("OTE__TS__DIR")
		}
	}()

	os.Unsetenv("OTE__TS__DIR")

	// With the fallback mechanism, this scenario should work even without OTE__TS__DIR set
	sc := ScenarioSpec{
		Name:    "[sig-test] runs with OTE__TS__DIR unset",
		Product: "prod",
		Command: []string{"/usr/bin/true"}, // Use absolute path
		WorkDir: "/tmp",                    // Use a path that exists
	}

	result := runScenario(context.Background(), sc)
	if result.Result != et.ResultPassed {
		t.Errorf("expected passed with fallback, got %v: %s", result.Result, result.Error)
	}
}

func TestRunScenario_OTETSDirExpansionWithFallback(t *testing.T) {
	// Regression test for: https://github.com/RedHatQE/interop-testing/pull/13#discussion_r4754874468
	// Verifies that when OTE__TS__DIR is not set in the environment, the fallback
	// is resolved BEFORE expanding command args and workDir, so expansion succeeds.

	// Save and restore original env
	orig := os.Getenv("OTE__TS__DIR")
	defer func() {
		if orig != "" {
			os.Setenv("OTE__TS__DIR", orig)
		} else {
			os.Unsetenv("OTE__TS__DIR")
		}
	}()

	// Unset the variable to force fallback
	os.Unsetenv("OTE__TS__DIR")

	// printf receives ${OTE__TS__DIR} as a direct argument: no shell is
	// involved, so this only passes if the adapter expanded the argument
	// itself (the child environment is not consulted).
	sc := ScenarioSpec{
		Name:    "[sig-test] fallback expansion test",
		Product: "prod",
		Command: []string{"printf", "%s", "${OTE__TS__DIR}"},
	}

	result := runScenario(context.Background(), sc)

	if result.Result != et.ResultPassed {
		t.Fatalf("expected passed, got %v: %s", result.Result, result.Error)
	}

	// The fallback value: executable directory + /test-suites.
	exe, err := os.Executable()
	if err != nil {
		t.Fatalf("os.Executable: %v", err)
	}
	want := filepath.Join(filepath.Dir(exe), "test-suites")

	output := strings.TrimSpace(result.Output)
	if output != want {
		t.Errorf("adapter-side expansion: got %q, want %q", output, want)
	}
}

func TestRunScenario_ExpansionUsesScenarioTSDir(t *testing.T) {
	// Verifies adapter-side expansion of ${OTE__TS__DIR} in both a command
	// argument and WorkDir, using a shell-free command so only the adapter's
	// expansion can satisfy the assertion.
	tsDir := t.TempDir()

	orig := os.Getenv("OTE__TS__DIR")
	defer func() {
		if orig != "" {
			os.Setenv("OTE__TS__DIR", orig)
		} else {
			os.Unsetenv("OTE__TS__DIR")
		}
	}()
	os.Setenv("OTE__TS__DIR", tsDir)

	sc := ScenarioSpec{
		Name:    "[sig-test] scenario tsdir expansion test",
		Product: "prod",
		Command: []string{"printf", "%s", "${OTE__TS__DIR}"},
		WorkDir: "${OTE__TS__DIR}",
	}

	result := runScenario(context.Background(), sc)
	if result.Result != et.ResultPassed {
		t.Fatalf("expected passed, got %v: %s", result.Result, result.Error)
	}
	if got := strings.TrimSpace(result.Output); got != tsDir {
		t.Errorf("command argument expansion: got %q, want %q", got, tsDir)
	}
}

func TestRunScenario_ParallelExpansionNoEnvRace(t *testing.T) {
	// Regression test: runScenario used to expand ${OTE__TS__DIR} by mutating
	// the process-wide environment, which raced between parallel scenarios.
	// Every parallel run must resolve the same fallback value.
	orig := os.Getenv("OTE__TS__DIR")
	defer func() {
		if orig != "" {
			os.Setenv("OTE__TS__DIR", orig)
		} else {
			os.Unsetenv("OTE__TS__DIR")
		}
	}()
	os.Unsetenv("OTE__TS__DIR")

	const n = 8
	results := make([]*et.ExtensionTestResult, n)
	var wg sync.WaitGroup
	for i := 0; i < n; i++ {
		wg.Add(1)
		go func(i int) {
			defer wg.Done()
			sc := ScenarioSpec{
				Name:    fmt.Sprintf("[sig-test] parallel expansion %d", i),
				Product: "prod",
				Command: []string{"printf", "%s", "${OTE__TS__DIR}"},
			}
			results[i] = runScenario(context.Background(), sc)
		}(i)
	}
	wg.Wait()

	exe, err := os.Executable()
	if err != nil {
		t.Fatalf("os.Executable: %v", err)
	}
	want := filepath.Join(filepath.Dir(exe), "test-suites")
	for i, r := range results {
		if r.Result != et.ResultPassed {
			t.Errorf("scenario %d: expected passed, got %v: %s", i, r.Result, r.Error)
			continue
		}
		if got := strings.TrimSpace(r.Output); got != want {
			t.Errorf("scenario %d: expansion got %q, want %q", i, got, want)
		}
	}
}

func TestBuildSpecsByProduct_UnknownKeyRejected(t *testing.T) {
	// An unknown manifest key is a build error, not a silently ignored
	// field: a typo would otherwise drop data without a trace.
	_, err := BuildSpecsByProduct([]byte(`{
		"scenarios": [
			{
				"name": "[sig-test] unknown key",
				"product": "prod",
				"labes": ["SMOKE"],
				"command": ["true"]
			}
		]
	}`))
	if err == nil {
		t.Fatal("expected error for unknown manifest key")
	}
	if !strings.Contains(err.Error(), "labes") {
		t.Errorf("expected the error to name the unknown key, got: %v", err)
	}
}

func TestBuildSpecsByProduct_JSONParsing(t *testing.T) {
	manifestJSON := `{
		"scenarios": [
			{
				"name": "[sig-test] json test",
				"product": "testprod",
				"command": ["echo", "test"]
			}
		]
	}`

	specs, err := BuildSpecsByProduct([]byte(manifestJSON))
	if err != nil {
		t.Fatalf("BuildSpecsByProduct failed: %v", err)
	}

	if len(specs) != 1 {
		t.Fatalf("expected 1 product, got %d", len(specs))
	}

	prodSpecs, ok := specs["testprod"]
	if !ok {
		t.Fatal("expected testprod in specs")
	}

	if len(prodSpecs) != 1 {
		t.Fatalf("expected 1 spec, got %d", len(prodSpecs))
	}
}

func TestBuildSpecsByProduct_InvalidJSON(t *testing.T) {
	_, err := BuildSpecsByProduct([]byte("invalid json"))
	if err == nil {
		t.Fatal("expected error for invalid JSON")
	}
}

func TestLimitedBuffer(t *testing.T) {
	lb := &limitedBuffer{max: 10}

	// Write less than max
	n, err := lb.Write([]byte("hello"))
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if n != 5 {
		t.Errorf("expected 5 bytes written, got %d", n)
	}
	if lb.String() != "hello" {
		t.Errorf("unexpected content: %s", lb.String())
	}

	// Write more than remaining capacity
	n, err = lb.Write([]byte("world!"))
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if n != 6 {
		t.Errorf("expected 6 bytes written (discarded), got %d", n)
	}

	s := lb.String()
	if !strings.Contains(s, "hello") {
		t.Error("expected buffer to contain 'hello'")
	}
	if !strings.Contains(s, "truncated") {
		t.Error("expected truncation message")
	}
	if !strings.Contains(s, "10 bytes") {
		t.Error("expected truncation message to mention 10 bytes")
	}
}

func TestManifest_UnmarshalJSON(t *testing.T) {
	jsonData := `{
		"scenarios": [
			{
				"name": "test1",
				"product": "prod1",
				"command": ["cmd1"]
			},
			{
				"name": "test2",
				"product": "prod2",
				"command": ["cmd2"],
				"tags": {"key": "value"}
			}
		]
	}`

	var m Manifest
	if err := json.Unmarshal([]byte(jsonData), &m); err != nil {
		t.Fatalf("failed to unmarshal: %v", err)
	}

	if len(m.Scenarios) != 2 {
		t.Fatalf("expected 2 scenarios, got %d", len(m.Scenarios))
	}

	if m.Scenarios[1].Tags["key"] != "value" {
		t.Error("expected tags to be parsed")
	}
}
