// Command ote--interop hosts the interop test catalogs for five Red Hat
// layered products (ACM, Quay, ACS, ODF, CNV) in a single OpenShift Tests
// Extension binary.
//
// Products are data: each product's scenarios.json is embedded (scenarios/)
// and turned into OTE test specs by the generic exec adapter (pkg/adapter).
// This file is the only per-product Go: it declares each product's OTE
// component identity and the suites it advertises, then hands everything to
// the standard OTE command set (info, list, run-suite, run-test, ...).
package main

import (
	"fmt"
	"os"

	"github.com/openshift-eng/openshift-tests-extension/pkg/cmd"
	e "github.com/openshift-eng/openshift-tests-extension/pkg/extension"
	"github.com/spf13/cobra"

	"github.com/RedHatQE/interop-testing/src/OTE/pkg/adapter"
	"github.com/RedHatQE/interop-testing/src/OTE/scenarios"
)

// suite is one named CEL test selection. Qualifiers are OR'd; AddSuite
// additionally ANDs in a source == "<component>" guard, so a suite only
// ever selects its own component's tests.
type suite struct {
	name       string
	qualifiers []string
}

// product declares one layered-product component and its suites. The OTE
// component identifier is <product>:layered-product:<name>.
type product struct {
	product string // OTE component product, e.g. "acm"
	name    string // OTE component name, e.g. "acm-tests"
	suites  []suite
}

// products lists every component in registration order. ACM is registered
// first, so it is the default component when --component is omitted.
var products = []product{
	{
		product: "acm",
		name:    "acm-tests",
		suites: []suite{
			{name: "acm/opp", qualifiers: []string{`labels.exists(l, l=="OPP")`}},
			{name: "acm/virt", qualifiers: []string{`labels.exists(l, l=="ACM-VIRT")`}},
			{name: "acm/upgrade", qualifiers: []string{`"category" in tags && tags["category"] == "acm-upgrade"`}},
			{name: "acm/policy", qualifiers: []string{`"category" in tags && tags["category"] == "acm-policy"`}},
			{name: "acm/policy-set", qualifiers: []string{`"category" in tags && tags["category"] == "acm-policy-set"`}},
			{name: "acm/policy-set/opp-bundle/deployment",
				qualifiers: []string{`"TS" in tags && tags["TS"] == "policy-set/opp-bundle/deployment"`}},
			{name: "acm/lifecycle", qualifiers: []string{`"category" in tags && tags["category"] == "acm-lifecycle"`}},
			{name: "acm/e2e", qualifiers: []string{`"category" in tags && tags["category"] == "acm-e2e"`}},
			{name: "acm/gre", qualifiers: []string{`"category" in tags && tags["category"] == "acm-gre"`}},
			{name: "acm/smoke", qualifiers: []string{`labels.exists(l, l=="SMOKE")`}},
			{name: "acm/policy-smoke",
				qualifiers: []string{`"category" in tags && tags["category"]=="acm-policy" && labels.exists(l,l=="SMOKE")`}},
		},
	},
	{
		product: "quay",
		name:    "quay-tests",
		suites: []suite{
			{name: "quay/web-e2e", qualifiers: []string{`labels.exists(l, l=="QUAY-E2E")`}},
			{name: "quay/opp", qualifiers: []string{`labels.exists(l, l=="OPP")`}},
			{name: "quay/repository", qualifiers: []string{`"category" in tags && tags["category"] == "quay-repository"`}},
			{name: "quay/organization", qualifiers: []string{`"category" in tags && tags["category"] == "quay-organization"`}},
			{name: "quay/robot", qualifiers: []string{`"category" in tags && tags["category"] == "quay-robot"`}},
			{name: "quay/smoke", qualifiers: []string{`"category" in tags && tags["category"] == "quay-smoke"`}},
		},
	},
	{
		product: "acs",
		name:    "acs-tests",
		suites: []suite{
			{name: "acs/qa-e2e", qualifiers: []string{`labels.exists(l, l=="ACS-E2E")`}},
			{name: "acs/vulnerability", qualifiers: []string{`"category" in tags && tags["category"] == "acs-vulnerability"`}},
			{name: "acs/compliance", qualifiers: []string{`"category" in tags && tags["category"] == "acs-compliance"`}},
			{name: "acs/network", qualifiers: []string{`"category" in tags && tags["category"] == "acs-network"`}},
			{name: "acs/admission", qualifiers: []string{`"category" in tags && tags["category"] == "acs-admission"`}},
			{name: "acs/smoke", qualifiers: []string{`labels.exists(l, l=="SMOKE")`}},
		},
	},
	{
		product: "odf",
		name:    "odf-tests",
		suites: []suite{
			{name: "odf/ocs-ci", qualifiers: []string{`labels.exists(l, l=="ODF-E2E")`}},
			{name: "odf/block", qualifiers: []string{`"category" in tags && tags["category"] == "odf-block"`}},
			{name: "odf/file", qualifiers: []string{`"category" in tags && tags["category"] == "odf-file"`}},
			{name: "odf/object", qualifiers: []string{`"category" in tags && tags["category"] == "odf-object"`}},
			{name: "odf/cephhealth", qualifiers: []string{`"category" in tags && tags["category"] == "odf-cephhealth"`}},
			{name: "odf/smoke", qualifiers: []string{`labels.exists(l, l=="SMOKE")`}},
		},
	},
	{
		product: "cnv",
		name:    "cnv-tests",
		suites: []suite{
			{name: "cnv/e2e", qualifiers: []string{`labels.exists(l, l=="CNV-E2E")`}},
			{name: "cnv/vm", qualifiers: []string{`"category" in tags && tags["category"] == "cnv-vm"`}},
			{name: "cnv/storage", qualifiers: []string{`"category" in tags && tags["category"] == "cnv-storage"`}},
			{name: "cnv/network", qualifiers: []string{`"category" in tags && tags["category"] == "cnv-network"`}},
			{name: "cnv/migration", qualifiers: []string{`"category" in tags && tags["category"] == "cnv-migration"`}},
			{name: "cnv/smoke", qualifiers: []string{`labels.exists(l, l=="SMOKE")`}},
		},
	},
}

func main() {
	specs, err := adapter.BuildSpecsByProductFS(scenarios.ScenarioFS)
	if err != nil {
		fmt.Fprintf(os.Stderr, "loading scenario catalogs: %v\n", err)
		os.Exit(1)
	}

	registry := e.NewRegistry()
	for _, p := range products {
		ext := e.NewExtension(p.product, "layered-product", p.name)
		for _, s := range p.suites {
			ext.AddSuite(e.Suite{
				Name:       s.name,
				Qualifiers: s.qualifiers,
			})
		}
		productSpecs, ok := specs[p.product]
		if !ok {
			fmt.Fprintf(os.Stderr, "no scenarios found for product %q\n", p.product)
			os.Exit(1)
		}
		ext.AddSpecs(productSpecs)
		registry.Register(ext)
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
