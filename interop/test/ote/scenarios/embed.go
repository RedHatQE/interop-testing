package scenarios

import "embed"

// FS holds every ACM and CNV catalog file. main.go walks the tree.
//
//go:embed all:acm all:cnv
var FS embed.FS
