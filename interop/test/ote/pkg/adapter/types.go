// Package adapter provides a generic exec adapter for OTE extensions.
//
// The adapter is scenario-agnostic: every scenario is a JSON ScenarioSpec.
package adapter

// ScenarioSpec is the only per-scenario input the adapter understands.
//
// The adapter is scenario-agnostic: it must not branch on Name, Tags, or any
// product type. Adding a scenario is another JSON object, not a new Go file.
type ScenarioSpec struct {
	// Name is the full OTE test name, e.g. "[sig-acm] ACM Policy CRD is installed".
	Name string `json:"name"`

	// Entrypoint is the program to exec (typically "/bin/bash").
	Entrypoint string `json:"entrypoint,omitempty"`

	// Args are extra argv passed to Entrypoint.
	// Example: ["-c", "${OTE__TS__DIR}/check-acm-policy-crd.sh"]
	// OTE__TS__DIR is the test-suites directory, from the environment, the
	// binary's directory, or the embedded script tree.
	Args []string `json:"args,omitempty"`

	// WorkDir is an optional chdir before exec.
	WorkDir string `json:"workDir,omitempty"`

	// Tags become ExtensionTestSpec.Labels.
	// Use them for suite membership ("acm-virt-cclm") and filters ("SMOKE").
	Tags []string `json:"tags,omitempty"`

	// Category is the functional area, using "--" between components.
	// It is always published as tags["category"].
	Category string `json:"category,omitempty"`

	// TestGroup is the directory under test-suites that holds the launcher.
	// It is always published as tags["TestGroup"].
	TestGroup string `json:"testGroup,omitempty"`

	// EnvVars is the scenario parameter surface.
	// Values override ambient env.
	EnvVars map[string]string `json:"envVars,omitempty"`

	// EnvFrom copies an ambient env key onto another name before EnvVars apply.
	EnvFrom map[string]string `json:"envFrom,omitempty"`

	// IncludeCEL / ExcludeCEL restrict when the spec is selected.
	IncludeCEL string `json:"includeCEL,omitempty"`
	ExcludeCEL string `json:"excludeCEL,omitempty"`

	// Informing marks lifecycle=informing so failures do not fail the job.
	Informing bool `json:"informing,omitempty"`

	// Timeout is the adapter-enforced deadline (time.ParseDuration, e.g. "5m").
	Timeout string `json:"timeout,omitempty"`
}
