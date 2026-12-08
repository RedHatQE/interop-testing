// Command ote--interop hosts the interop test catalogs for five Red Hat
// layered products (ACM, Quay, ACS, ODF, CNV) in a single OpenShift Tests
// Extension binary.
//
// Products are data: each product's scenarios.json is embedded (scenarios/)
// and turned into OTE test specs by the generic exec adapter (pkg/adapter).
// This file is the only per-product Go: it declares each product's OTE
// component identity and the preset (curated compound) suites it advertises.
// Label and tag suites are auto-discovered from loaded scenarios at runtime.
package main

import (
	"fmt"
	"os"
	"strings"

	"github.com/openshift-eng/openshift-tests-extension/pkg/cmd"
	e "github.com/openshift-eng/openshift-tests-extension/pkg/extension"
	"github.com/spf13/cobra"

	"github.com/RedHatQE/interop-testing/src/OTE/pkg/adapter"
	"github.com/RedHatQE/interop-testing/src/OTE/scenarios"
)

// suite is one named CEL test selection (preset/curated compound suites only).
// Qualifiers are OR'd; AddSuite additionally ANDs in a source == "<component>"
// guard, so a suite only selects its own component's tests. The product-scoped
// qualifier is added automatically during registration.
type suite struct {
	name        string   // Relative preset name, e.g. `policy-smoke`
	qualifiers  []string // CEL qualifiers (product scope added automatically)
	parallelism int      // 1 → run-suite concurrency 1 (catalog order on pinned OTE)
}

// product declares one layered-product component and its curated preset suites.
// The OTE component identifier is <product>:layered-product:<name>.
// Tag and label suites are auto-discovered from scenarios at runtime.
type product struct {
	product string  // OTE component product, e.g. "acm"
	name    string  // OTE component name, e.g. "interop-test"
	presets []suite // Curated / compound suites (preset//<product>//<name>)
}

// products lists every component in registration order. ACM is registered
// first, so it is the default component when --component is omitted.
var products = []product{
	{
		product: "acm",
		name:    "interop-test",
		presets: []suite{
			{
				name: "policy--smoke",
				qualifiers: []string{
					`(tags["category"] == "acm--policy") && labels.exists(l, (l == "SMOKE"))`,
				},
			},
			{
				name: "opp",
				qualifiers: []string{
					`labels.exists(l, (l == "OPP"))`,
				},
			},
			{
				name: "cclm--2spoke",
				qualifiers: []string{
					`labels.exists(l, (l == "CCLM-2SPOKE"))`,
				},
				parallelism: 1,
			},
			{
				name: "cclm--hub-spoke",
				qualifiers: []string{
					`labels.exists(l, (l == "CCLM-HUB-SPOKE"))`,
				},
				parallelism: 1,
			},
		},
	},
	{
		product: "quay",
		name:    "interop-test",
		presets: []suite{
			{
				name: "opp",
				qualifiers: []string{
					`labels.exists(l, (l == "OPP"))`,
				},
			},
		},
	},
	{
		product: "acs",
		name:    "interop-test",
		presets: []suite{},
	},
	{
		product: "odf",
		name:    "interop-test",
		presets: []suite{},
	},
	{
		product: "cnv",
		name:    "interop-test",
		presets: []suite{},
	},
}

// suiteNameComponentErr reports why value cannot be used as a suite-name
// component, or nil when it can. Suite names are
// <facet>//<component>//<component>..., so "//" is the reserved facet
// separator: a component containing it would shift every facet after it and
// silently change what a suite selects.
func suiteNameComponentErr(field, value string) error {
	if strings.Contains(value, "//") {
		return fmt.Errorf("%s %q contains the reserved %q suite-name separator", field, value, "//")
	}
	return nil
}

// mustSuiteNameComponent aborts registration when value cannot be used as a
// suite-name component, naming the offending field and value.
func mustSuiteNameComponent(field, value string) {
	if err := suiteNameComponentErr(field, value); err != nil {
		fmt.Fprintf(os.Stderr, "invalid suite name component: %v\n", err)
		os.Exit(1)
	}
}

// cclmSuiteParallelism serializes suites that select more than one CCLM leg.
// A single TestGroup tag selects one leg, so it keeps the default.
func cclmSuiteParallelism(name string) int {
	switch name {
	case "label//CCLM-2SPOKE", "label//CCLM-HUB-SPOKE",
		"tag//acm//category//acm--cclm-2spoke",
		"tag//acm//category//acm--cclm-hub-spoke":
		return 1
	default:
		return 0
	}
}

// tagSuiteQualifier builds the CEL for an auto-discovered tag suite.
func tagSuiteQualifier(product, key, value string) string {
	return fmt.Sprintf(
		`(tags["product"] == %q) && (%q in tags) && (tags[%q] == %q)`,
		product, key, key, value,
	)
}

func main() {
	specs, err := adapter.BuildSpecsByProductFS(scenarios.ScenarioFS)
	if err != nil {
		fmt.Fprintf(os.Stderr, "loading scenario catalogs: %v\n", err)
		os.Exit(1)
	}

	registry := e.NewRegistry()
	for _, p := range products {
		productSpecs, ok := specs[p.product]
		if !ok {
			fmt.Fprintf(os.Stderr, "no scenarios found for product %q\n", p.product)
			os.Exit(1)
		}

		ext := e.NewExtension(p.product, "layered-product", p.name)

		// A suite name is <facet>//<component>//..., so no component may
		// itself contain "//": it would shift every facet after it.
		mustSuiteNameComponent("product id", p.product)

		// Register curated preset suites with automatic `preset//<lp>//` prefix.
		for _, s := range p.presets {
			mustSuiteNameComponent("preset suite name", s.name)
			var qualifiers []string
			for _, q := range s.qualifiers {
				// Wrap each qualifier with product scope
				qualifiers = append(qualifiers, fmt.Sprintf(
					`(tags["product"] == %q) && (%s)`,
					p.product, q,
				))
			}
			ext.AddSuite(e.Suite{
				Name:        fmt.Sprintf("preset//%s//%s", p.product, s.name),
				Qualifiers:  qualifiers,
				Parallelism: s.parallelism,
			})
		}

		// Auto-discover and register `tag//` and `label//` suites from loaded scenarios.
		seenSuites := map[string]bool{}
		for _, spec := range productSpecs {
			// Tag: tag//<lp>//<tagKey>//<tagVal>
			for k, v := range spec.Tags {
				// Skip empty values
				if v == "" {
					continue
				}
				mustSuiteNameComponent("tag key", k)
				mustSuiteNameComponent("tag value", v)
				sName := fmt.Sprintf("tag//%s//%s//%s", p.product, k, v)
				if !seenSuites[sName] {
					seenSuites[sName] = true
					ext.AddSuite(e.Suite{
						Name:        sName,
						Qualifiers:  []string{tagSuiteQualifier(p.product, k, v)},
						Parallelism: cclmSuiteParallelism(sName),
					})
				}
			}
			// Label: label//<labelStrings>
			// spec.Labels is a sets.Set[string] (map[string]struct{}), so range over keys only
			for lbl := range spec.Labels {
				mustSuiteNameComponent("label", lbl)
				sName := fmt.Sprintf("label//%s", lbl)
				if !seenSuites[sName] {
					seenSuites[sName] = true
					ext.AddSuite(e.Suite{
						Name:        sName,
						Qualifiers:  []string{fmt.Sprintf(`labels.exists(l, (l == %q))`, lbl)},
						Parallelism: cclmSuiteParallelism(sName),
					})
				}
			}
		}

		ext.AddSpecs(productSpecs)
		registry.Register(ext)
	}

	// A scenario whose "product" matches no registered entry would never
	// reach any extension: it silently disappears from the catalog (a typo
	// like "quya" reads as a missing product). Fail at startup instead.
	registered := map[string]bool{}
	for _, p := range products {
		registered[p.product] = true
	}
	for product := range specs {
		if !registered[product] {
			fmt.Fprintf(os.Stderr, "scenarios found for unregistered product %q (no entry in the products list of main.go)\n", product)
			os.Exit(1)
		}
	}

	root := &cobra.Command{
		Use:   "ote--interop",
		Short: "OpenShift Tests Extension binary for interop layered-product test catalogs",
	}
	root.AddCommand(cmd.DefaultExtensionCommands(registry)...)

	if err := root.Execute(); err != nil {
		os.Exit(1)
	}
}
