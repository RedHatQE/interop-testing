package adapter

import (
	"context"
	"encoding/json"
	"os"
	"strings"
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

func TestRunScenario_ExitCodeTwo(t *testing.T) {
	sc := ScenarioSpec{
		Name:    "[sig-test] exit 2 test",
		Product: "prod",
		Command: []string{"sh", "-c", "exit 2"},
	}

	result := runScenario(context.Background(), sc)
	if result.Result != et.ResultSkipped {
		t.Errorf("expected skipped for exit 2, got %v", result.Result)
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
		Command: []string{"sh", "-c", "exit 1"},
	}

	result := runScenario(context.Background(), sc)
	if result.Result != et.ResultFailed {
		t.Errorf("expected failed, got %v", result.Result)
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

func TestRunScenario_OTETSDirValidation(t *testing.T) {
	// This test verifies that when OTE__TS__DIR is not set, the fallback mechanism
	// kicks in and allows scenarios with workDir to run successfully.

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
		Name:    "[sig-test] workdir with fallback",
		Product: "prod",
		Command: []string{"/usr/bin/true"}, // Use absolute path
		WorkDir: "/tmp", // Use a path that exists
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

	// This scenario uses ${OTE__TS__DIR} in both command and workDir
	sc := ScenarioSpec{
		Name:    "[sig-test] fallback expansion test",
		Product: "prod",
		Command: []string{"sh", "-c", "echo ${OTE__TS__DIR}"},
	}

	result := runScenario(context.Background(), sc)

	// The command should run successfully (echo always passes)
	if result.Result != et.ResultPassed {
		t.Errorf("expected passed, got %v: %s", result.Result, result.Error)
	}

	// The expansion should have resolved to an actual path in the child environment,
	// not the literal string "${OTE__TS__DIR}"
	output := strings.TrimSpace(result.Output)
	if strings.Contains(output, "${OTE__TS__DIR}") || output == "" {
		t.Errorf("OTE__TS__DIR was not available to child process; output: %q", output)
	}

	// Verify the output is a plausible path
	if !strings.Contains(output, "/") {
		t.Errorf("OTE__TS__DIR value doesn't look like a path: %q", output)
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
