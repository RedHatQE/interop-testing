package adapter

import (
	"context"
	"errors"
	"os/exec"
	"runtime"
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

// The descendant is started under a distinctive argv[0] (via exec -a) so
// the probe cannot match unrelated processes (or a wrapper shell whose
// command line happens to contain the pattern).
const descendantProbe = "ote-adapter-descendant-probe"

// descendantGone polls for the placeholder descendant used by the
// cancellation tests and reports whether it exited. A bare elapsed-time
// assertion cannot distinguish group cancellation from WaitDelay closing
// the pipes while the descendant lives on.
func descendantGone(t *testing.T) bool {
	t.Helper()
	if runtime.GOOS != "linux" {
		return true
	}
	deadline := time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) {
		// The pattern is anchored: a wrapper shell whose command line
		// merely mentions the probe name must not count as a live
		// descendant.
		out, err := exec.Command("pgrep", "-f", "^"+descendantProbe).Output()
		if err == nil {
			// Exit status 1 with no output is "no matching process";
			// any other failure is a probe error and must not read as
			// confirmed termination.
			if len(out) == 0 {
				return true
			}
			time.Sleep(100 * time.Millisecond)
			continue
		}
		var ee *exec.ExitError
		if errors.As(err, &ee) && ee.ExitCode() == 1 {
			return true
		}
		t.Fatalf("pgrep probe failed: %v", err)
	}
	return false
}

// TestSpecRunTimeout verifies that a scenario timeout produces a failure,
// not a hang, that the whole process group dies with the child, and that
// the duration is recorded in milliseconds (the framework's JUnit
// conversion divides by 1000).
func TestSpecRunTimeout(t *testing.T) {
	manifest := `{"scenarios":[
		{"name":"[sig-x] slow","product":"x","command":["bash","-c","exec -a ote-adapter-descendant-probe sleep 259 & wait"],"timeout":"200ms"}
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
	if !descendantGone(t) {
		t.Errorf("sleep descendant still alive after cancellation; the process group was not killed")
	}
	// Duration is milliseconds: a sub-second run must not look like hours.
	if duration < 0 || duration > 60_000 {
		t.Errorf("duration = %d ms; expected a milliseconds-scale value", duration)
	}
}

// TestSpecRunOrphanedDescendant covers a command that exits successfully
// while a background descendant keeps holding the output pipe: Run ends
// with the WaitDelay expiry, the scenario reports failed, and the
// descendant does not outlive the run.
func TestSpecRunOrphanedDescendant(t *testing.T) {
	if runtime.GOOS != "linux" {
		t.Skip("orphan probe relies on bash and pgrep")
	}
	manifest := `{"scenarios":[
		{"name":"[sig-x] orphan","product":"x","command":["bash","-c","exec -a ote-adapter-descendant-probe sleep 259 & echo started"]}
	]}`
	specs, err := BuildSpecsByProduct([]byte(manifest))
	if err != nil {
		t.Fatalf("BuildSpecsByProduct: %v", err)
	}
	var got string
	var output string
	specs["x"].Walk(func(spec *et.ExtensionTestSpec) {
		res := spec.Run(context.Background())
		got = string(res.Result)
		output = res.Output
	})
	if got != "failed" {
		t.Errorf("orphaning scenario result = %q, want failed (WaitDelay expiry)", got)
	}
	if !strings.Contains(output, "started") {
		t.Errorf("orphaning scenario output = %q, want the child output before the delay expiry", output)
	}
	if !descendantGone(t) {
		t.Errorf("background sleep still alive after Run; the orphaned group was not cleaned up")
	}
}

// The leader exits before the deadline in both cases; only the descendant
// keeping the output pipe open can delay Wait.
func TestSpecRunDeadlineAfterLeaderExits(t *testing.T) {
	if runtime.GOOS != "linux" {
		t.Skip("process group probe relies on bash and pgrep")
	}
	t.Run("descendant times out", func(t *testing.T) {
		sc := ScenarioSpec{Command: []string{"bash", "-c",
			"exec -a " + descendantProbe + " sleep 259 & echo started"}}
		start := time.Now()
		res := runScenario(context.Background(), sc, time.Second)
		if res.Result != et.ResultFailed || !strings.Contains(res.Output, "started") {
			t.Errorf("result = %q, output = %q; want failure after the leader exits", res.Result, res.Output)
		}
		if wall := time.Since(start); wall >= 5*time.Second {
			t.Errorf("run took %v; expected the deadline to interrupt output draining before WaitDelay", wall)
		}
		if !descendantGone(t) {
			t.Error("background sleep survived the deadline")
		}
	})
	t.Run("descendant finishes", func(t *testing.T) {
		sc := ScenarioSpec{Command: []string{"bash", "-c", "(sleep 0.1; echo finished) &"}}
		res := runScenario(context.Background(), sc, 4*time.Second)
		if res.Result != et.ResultPassed || !strings.Contains(res.Output, "finished") {
			t.Errorf("result = %q, output = %q; want success with descendant output", res.Result, res.Output)
		}
	})
	t.Run("leader skip code is not honored when the deadline interrupts draining", func(t *testing.T) {
		sc := ScenarioSpec{Command: []string{"bash", "-c",
			"exec -a " + descendantProbe + " sleep 259 & exit 2"}}
		res := runScenario(context.Background(), sc, time.Second)
		// The leader exited 2 before the deadline, but the deadline fired
		// while a descendant still held the output pipe: the run did not
		// complete inside its budget, so the skip code must not apply.
		if res.Result != et.ResultFailed {
			t.Errorf("result = %q; want failed, not skipped, when the deadline interrupts draining", res.Result)
		}
		if !descendantGone(t) {
			t.Error("background sleep survived the deadline")
		}
	})
}
