package scenarios

import "embed"

// FS holds the ACM and CNV catalogs. main.go decides the registration order.
//
//go:embed acm/scenarios.json cnv/scenarios.json
var FS embed.FS
