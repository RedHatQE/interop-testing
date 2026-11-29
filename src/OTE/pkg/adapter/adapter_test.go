package adapter

import (
	"context"
	"strings"
	"testing"
	"testing/fstest"
	"time"

	et "github.com/openshift-eng/openshift-tests-extension/pkg/extension/extensiontests"
)

func TestBuildSpecsByProduct(t *testing.T) {
	manifest := `{"scenarios":[
		{"name":"[sig-x] pass","product":"x","command":["true"]},
		{"name":"[sig-x] fail","product":"x","command":["false"]}
	]}`
	specs, err := BuildSpecsByProduct([]byte(manifest))
	if err != nil {
		t.Fatalf("BuildSpecsByProduct: %v", err)
	}
	if len(specs["x"]) != 2 {
		t.Fatalf("expected 2 specs for product x, got %d", len(specs["x"]))
	}
}

func TestBuildSpecsValidation(t *testing.T) {
	cases := []struct {
		name     string
		manifest string
		wantErr  string
	}{
		{"missing name", `{"scenarios":[{"product":"x","command":["true"]}]}`, "name is required"},
		{"missing product", `{"scenarios":[{"name":"n","command":["true"]}]}`, "product is required"},
		{"missing command", `{"scenarios":[{"name":"n","product":"x"}]}`, "command is required"},
		{"duplicate name", `{"scenarios":[{"name":"n","product":"x","command":["true"]},{"name":"n","product":"x","command":["true"]}]}`, "duplicate scenario name"},
		{"bad timeout", `{"scenarios":[{"name":"n","product":"x","command":["true"],"timeout":"nope"}]}`, "invalid timeout"},
		{"bad json", `{`, "parsing scenarios manifest"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			_, err := BuildSpecsByProduct([]byte(tc.manifest))
			if err == nil {
				t.Fatalf("expected error containing %q, got nil", tc.wantErr)
			}
			if !strings.Contains(err.Error(), tc.wantErr) {
				t.Fatalf("expected error containing %q, got %q", tc.wantErr, err.Error())
			}
		})
	}
}

func TestBuildSpecsByProductFS(t *testing.T) {
	fsys := fstest.MapFS{
		"a/scenarios.json": &fstest.MapFile{Data: []byte(`{"scenarios":[{"name":"[sig-a] one","product":"a","command":["true"]}]}`)},
		"b/scenarios.json": &fstest.MapFile{Data: []byte(`{"scenarios":[{"name":"[sig-b] two","product":"b","command":["true"]}]}`)},
	}
	specs, err := BuildSpecsByProductFS(fsys)
	if err != nil {
		t.Fatalf("BuildSpecsByProductFS: %v", err)
	}
	if len(specs["a"]) != 1 || len(specs["b"]) != 1 {
		t.Fatalf("expected 1 spec per product, got %d and %d", len(specs["a"]), len(specs["b"]))
	}
}

// TestSpecRunExitCodeMapping locks in the subprocess exit code contract:
// 0 -> passed, 2 -> skipped, anything else -> failed.
func TestSpecRunExitCodeMapping(t *testing.T) {
	manifest := `{"scenarios":[
		{"name":"[sig-x] pass","product":"x","command":["true"]},
		{"name":"[sig-x] fail","product":"x","command":["sh","-c","exit 1"]},
		{"name":"[sig-x] skip","product":"x","command":["sh","-c","exit 2"]}
	]}`
	specs, err := BuildSpecsByProduct([]byte(manifest))
	if err != nil {
		t.Fatalf("BuildSpecsByProduct: %v", err)
	}
	results := map[string]string{}
	specs["x"].Walk(func(spec *et.ExtensionTestSpec) {
		results[spec.Name] = string(spec.Run(context.Background()).Result)
	})
	want := map[string]string{
		"[sig-x] pass": "passed",
		"[sig-x] fail": "failed",
		"[sig-x] skip": "skipped",
	}
	for name, w := range want {
		if got := results[name]; got != w {
			t.Errorf("%s: result = %q, want %q", name, got, w)
		}
	}
}

// TestSkipIfEnvUnset verifies the env-gated skip path.
func TestSkipIfEnvUnset(t *testing.T) {
	manifest := `{"scenarios":[
		{"name":"[sig-x] gated","product":"x","command":["false"],"skipIfEnvUnset":["OTE_TEST_UNSET_ENV_VAR"]}
	]}`
	specs, err := BuildSpecsByProduct([]byte(manifest))
	if err != nil {
		t.Fatalf("BuildSpecsByProduct: %v", err)
	}
	var got string
	specs["x"].Walk(func(spec *et.ExtensionTestSpec) {
		got = string(spec.Run(context.Background()).Result)
	})
	if got != "skipped" {
		t.Errorf("gated scenario result = %q, want skipped", got)
	}
}

// TestSpecRunTimeout verifies that a scenario timeout produces a failure,
// not a hang, and that the duration is recorded in milliseconds (the
// framework's JUnit conversion divides by 1000).
func TestSpecRunTimeout(t *testing.T) {
	manifest := `{"scenarios":[
		{"name":"[sig-x] slow","product":"x","command":["bash","-c","sleep 30; echo done"],"timeout":"200ms"}
	]}`
	specs, err := BuildSpecsByProduct([]byte(manifest))
	if err != nil {
		t.Fatalf("BuildSpecsByProduct: %v", err)
	}
	var got string
	var duration int64
	wallStart := time.Now()
	specs["x"].Walk(func(spec *et.ExtensionTestSpec) {
		res := spec.Run(context.Background())
		got = string(res.Result)
		duration = res.Duration
	})
	if got != "failed" {
		t.Errorf("timed-out scenario result = %q, want failed", got)
	}
	// The subprocess (and its sleep descendant) must be killed at the
	// timeout, not waited out: the whole run stays well under the sleep.
	if wall := time.Since(wallStart); wall > 10*time.Second {
		t.Errorf("run took %v; cancellation did not reach the subprocess", wall)
	}
	// Duration is milliseconds: a sub-second run must not look like hours.
	if duration < 0 || duration > 60_000 {
		t.Errorf("duration = %d ms; expected a milliseconds-scale value", duration)
	}
}
