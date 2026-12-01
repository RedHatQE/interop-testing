package testsuites

import "embed"

// FS holds the ACM+Virt launchers. Scenario args use the path relative to this
// directory, and the adapter extracts that path under INTEROP_SCRIPTS_DIR.
//
//go:embed all:acm all:cnv
var FS embed.FS
