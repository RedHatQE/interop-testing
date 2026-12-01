package main

import (
	"fmt"
	"io/fs"
	"os"
	"time"

	"github.com/spf13/cobra"

	"github.com/RedHatQE/interop-testing/interop/test/ote/pkg/adapter"
	"github.com/RedHatQE/interop-testing/interop/test/ote/scenarios"
	"github.com/RedHatQE/interop-testing/interop/test/ote/test-suites"
	"github.com/openshift-eng/openshift-tests-extension/pkg/cmd"
	e "github.com/openshift-eng/openshift-tests-extension/pkg/extension"
	"github.com/openshift-eng/openshift-tests-extension/pkg/extension/extensiontests"
)

func main() {
	defaultTimeout := 10 * time.Minute
	hubSpokeTimeout := 45 * time.Minute
	twoSpokeTimeout := 90 * time.Minute
	upgradeTimeout := 4 * time.Hour

	registry := e.NewRegistry()
	ext := e.NewExtension("acm-virt", "external", "acm-virt-tests")

	// Match the scenario label. tags["component"] keeps only the first tag,
	// so a smoke check shared by more than one topology would otherwise land in one suite.
	ext.AddSuite(e.Suite{
		Name:             "acm-virt/cclm/all",
		Description:      "All ACM+Virt hub-spoke CCLM tests",
		Qualifiers:       []string{`labels.exists(l, l=="acm-virt-cclm")`},
		ClusterStability: e.ClusterStabilityStable,
		Parallelism:      1,
		// 45m matches the hub-spoke scenario timeout. run-suite copies the suite
		// timeout onto a spec only when that spec's timeout is unset. Publishing
		// the same 45m here keeps a runner that uses the suite value from killing
		// the migration owner at 10m.
		TestTimeout: &hubSpokeTimeout,
	})

	ext.AddSuite(e.Suite{
		Name:             "acm-virt/cclm/smoke",
		Description:      "ACM+Virt hub-spoke CCLM smoke tests",
		Qualifiers:       []string{`labels.exists(l, l=="SMOKE") && labels.exists(l, l=="acm-virt-cclm")`},
		ClusterStability: e.ClusterStabilityStable,
		Parallelism:      1,
		TestTimeout:      &defaultTimeout,
	})

	ext.AddSuite(e.Suite{
		Name:             "acm-virt/cclm-2spoke/all",
		Description:      "ACM+Virt two-spoke CCLM forward and return tests",
		Qualifiers:       []string{`labels.exists(l, l=="acm-virt-cclm-2spoke")`},
		ClusterStability: e.ClusterStabilityStable,
		Parallelism:      1,
		TestTimeout:      &twoSpokeTimeout,
	})

	ext.AddSuite(e.Suite{
		Name:             "acm-virt/cnv-upgrade/all",
		Description:      "OpenShift Virtualization upgrade tests",
		Qualifiers:       []string{`labels.exists(l, l=="acm-virt-cnv-upgrade")`},
		ClusterStability: e.ClusterStabilityStable,
		Parallelism:      1,
		TestTimeout:      &upgradeTimeout,
	})

	scriptsDir, err := adapter.ExtractScripts(testsuites.FS)
	if err != nil {
		panic(fmt.Sprintf("couldn't extract scripts: %s", err))
	}
	defer os.RemoveAll(scriptsDir)

	specs, err := loadSpecs(scriptsDir)
	if err != nil {
		panic(fmt.Sprintf("couldn't build extension test specs: %s", err))
	}
	ext.AddSpecs(specs)
	registry.Register(ext)

	root := &cobra.Command{
		Use:   "acm-virt-tests",
		Short: "ACM+Virt Tests Extension for OpenShift",
		Long:  "OpenShift Tests Extension (OTE) binary for ACM+Virt hub-spoke CCLM, two-spoke CCLM, and OpenShift Virtualization upgrade.",
	}

	root.AddCommand(cmd.DefaultExtensionCommands(registry)...)

	if err := root.Execute(); err != nil {
		os.Exit(1)
	}
}

// loadSpecs reads scenarios/acm, then scenarios/cnv, against one extracted
// script directory. Smoke scenarios are registered first. Suites use
// parallelism 1, and openshift-tests runs the listed order.
func loadSpecs(scriptsDir string) (extensiontests.ExtensionTestSpecs, error) {
	var smoke, rest extensiontests.ExtensionTestSpecs
	for _, name := range []string{"acm/scenarios.json", "cnv/scenarios.json"} {
		metadata, err := fs.ReadFile(scenarios.FS, name)
		if err != nil {
			return nil, fmt.Errorf("read %s: %w", name, err)
		}
		specs, err := adapter.BuildExtensionTestSpecs(metadata, scriptsDir)
		if err != nil {
			return nil, fmt.Errorf("parse %s: %w", name, err)
		}
		for _, spec := range specs {
			if spec.Tags["SMOKE"] == "true" {
				smoke = append(smoke, spec)
			} else {
				rest = append(rest, spec)
			}
		}
	}
	return append(smoke, rest...), nil
}
