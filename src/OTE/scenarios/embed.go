// Package scenarios embeds every layered product's scenario manifest so they
// ship inside the binary. Each product owns a directory (acm/, acs/, cnv/,
// odf/, quay/) containing per-area files such as acm/policy.json. The
// adapter (pkg/adapter) merges them.
package scenarios

import "embed"

//go:embed acm acs cnv odf quay
var ScenarioFS embed.FS
