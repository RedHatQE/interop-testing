package main

import (
	"fmt"
	"io/fs"
	"os"
	"strings"
	"time"

	"github.com/spf13/cobra"

	"github.com/RedHatQE/interop-testing/interop/test/ote/pkg/adapter"
	"github.com/RedHatQE/interop-testing/interop/test/ote/scenarios"
	"github.com/RedHatQE/interop-testing/interop/test/ote/test-suites"
	"github.com/openshift-eng/openshift-tests-extension/pkg/cmd"
	e "github.com/openshift-eng/openshift-tests-extension/pkg/extension"
	"github.com/openshift-eng/openshift-tests-extension/pkg/extension/extensiontests"
)

// suite is one curated preset. The preset//<product>// prefix is added at registration.
type suite struct {
	name        string
	description string
	qualifiers  []string
	timeout     time.Duration
}

type product struct {
	product string
	name    string
	presets []suite
}

func main() {
	smokeTimeout := 10 * time.Minute
	hubSpokeTimeout := 45 * time.Minute
	twoSpokeTimeout := 90 * time.Minute
	upgradeTimeout := 4 * time.Hour

	products := []product{
		{
			product: "acm",
			name:    "interop-test",
			presets: []suite{
				{
					name:        "cclm",
					description: "All ACM+Virt hub-spoke CCLM tests",
					qualifiers:  []string{`labels.exists(l, l=="acm-virt-cclm")`},
					timeout:     hubSpokeTimeout,
				},
				{
					name:        "cclm--smoke",
					description: "ACM+Virt hub-spoke CCLM smoke tests",
					qualifiers:  []string{`labels.exists(l, l=="SMOKE") && labels.exists(l, l=="acm-virt-cclm")`},
					timeout:     smokeTimeout,
				},
				{
					name:        "cclm-2spoke",
					description: "ACM+Virt two-spoke CCLM forward and return tests",
					qualifiers:  []string{`labels.exists(l, l=="acm-virt-cclm-2spoke")`},
					timeout:     twoSpokeTimeout,
				},
			},
		},
		{
			product: "cnv",
			name:    "interop-test",
			presets: []suite{
				{
					name:        "upgrade",
					description: "OpenShift Virtualization upgrade tests",
					qualifiers:  []string{`labels.exists(l, l=="acm-virt-cnv-upgrade")`},
					timeout:     upgradeTimeout,
				},
			},
		},
	}

	scriptsDir, cleanup, err := adapter.ResolveScriptsDir(testsuites.FS)
	if err != nil {
		panic(fmt.Sprintf("couldn't resolve scripts: %s", err))
	}
	if cleanup {
		defer os.RemoveAll(scriptsDir)
	}

	loaded, err := loadSpecs(scriptsDir)
	if err != nil {
		panic(fmt.Sprintf("couldn't build extension test specs: %s", err))
	}

	registry := e.NewRegistry()
	for _, p := range products {
		productSpecs := specsForProduct(loaded, p.product)
		ext := e.NewExtension(p.product, "layered-product", p.name)
		registerPresets(ext, p)
		registerDiscoveredSuites(ext, p.product, productSpecs)
		ext.AddSpecs(productSpecs)
		registry.Register(ext)
	}

	root := &cobra.Command{
		Use:   "acm-virt-tests",
		Short: "ACM and CNV interop tests",
		Long:  "OpenShift Tests Extension binary. ACM owns the CCLM bundle. CNV owns the upgrade. Suites use the preset//, tag//, and label// names.",
	}
	root.AddCommand(cmd.DefaultExtensionCommands(registry)...)
	if err := root.Execute(); err != nil {
		os.Exit(1)
	}
}

// suiteNameComponentErr reports why value cannot be a suite-name piece.
// Suite names are <facet>//<piece>//<piece>, so a piece that contains "//"
// shifts every facet after it.
func suiteNameComponentErr(field, value string) error {
	if strings.Contains(value, "//") {
		return fmt.Errorf("%s %q contains the reserved %q suite-name separator", field, value, "//")
	}
	return nil
}

func mustSuiteNameComponent(field, value string) {
	if err := suiteNameComponentErr(field, value); err != nil {
		fmt.Fprintf(os.Stderr, "invalid suite name component: %v\n", err)
		os.Exit(1)
	}
}

func registerPresets(ext *e.Extension, p product) {
	mustSuiteNameComponent("product id", p.product)
	for _, s := range p.presets {
		mustSuiteNameComponent("preset suite name", s.name)
		timeout := s.timeout
		qualifiers := make([]string, 0, len(s.qualifiers))
		for _, qualifier := range s.qualifiers {
			qualifiers = append(qualifiers, fmt.Sprintf(`(tags["product"] == %q) && (%s)`, p.product, qualifier))
		}
		ext.AddSuite(e.Suite{
			Name:             fmt.Sprintf("preset//%s//%s", p.product, s.name),
			Description:      s.description,
			Qualifiers:       qualifiers,
			ClusterStability: e.ClusterStabilityStable,
			Parallelism:      1,
			// run-suite copies this onto a spec only when that spec omits timeout.
			// The value is also the published ceiling for the migration owner.
			TestTimeout: &timeout,
		})
	}
}

func registerDiscoveredSuites(ext *e.Extension, productName string, specs extensiontests.ExtensionTestSpecs) {
	seen := map[string]bool{}
	for _, spec := range specs {
		for key, value := range spec.Tags {
			if value == "" {
				continue
			}
			mustSuiteNameComponent("tag key", key)
			mustSuiteNameComponent("tag value", value)
			name := fmt.Sprintf("tag//%s//%s//%s", productName, key, value)
			if seen[name] {
				continue
			}
			seen[name] = true
			ext.AddSuite(e.Suite{
				Name: name,
				Qualifiers: []string{fmt.Sprintf(
					`(tags["product"] == %q) && (%q in tags) && (tags[%q] == %q)`,
					productName, key, key, value,
				)},
				ClusterStability: e.ClusterStabilityStable,
				Parallelism:      1,
			})
		}
		for label := range spec.Labels {
			mustSuiteNameComponent("label", label)
			name := fmt.Sprintf("label//%s", label)
			if seen[name] {
				continue
			}
			seen[name] = true
			ext.AddSuite(e.Suite{
				Name:             name,
				Qualifiers:       []string{fmt.Sprintf(`labels.exists(l, (l == %q))`, label)},
				ClusterStability: e.ClusterStabilityStable,
				Parallelism:      1,
			})
		}
	}
}

// loadSpecs reads every scenarios/<product>/*.json catalog. Smoke scenarios stay
// ahead of the migration cases. openshift-tests runs that listed order when
// parallelism is 1.
func loadSpecs(scriptsDir string) (extensiontests.ExtensionTestSpecs, error) {
	var smoke, rest extensiontests.ExtensionTestSpecs
	err := fs.WalkDir(scenarios.FS, ".", func(path string, entry fs.DirEntry, walkErr error) error {
		if walkErr != nil {
			return walkErr
		}
		if entry.IsDir() || !isJSON(path) {
			return nil
		}
		metadata, err := fs.ReadFile(scenarios.FS, path)
		if err != nil {
			return fmt.Errorf("read %s: %w", path, err)
		}
		specs, err := adapter.BuildExtensionTestSpecs(metadata, scriptsDir)
		if err != nil {
			return fmt.Errorf("parse %s: %w", path, err)
		}
		for _, spec := range specs {
			if spec.Labels.Has("SMOKE") {
				smoke = append(smoke, spec)
			} else {
				rest = append(rest, spec)
			}
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	return append(smoke, rest...), nil
}

func isJSON(path string) bool {
	return len(path) > 5 && path[len(path)-5:] == ".json"
}

// specsForProduct returns the specs that belong to one component. A check that
// carries both an ACM suite label and a CNV suite label is returned for both,
// with tags["product"] set to the component that is selecting it.
func specsForProduct(specs extensiontests.ExtensionTestSpecs, productName string) extensiontests.ExtensionTestSpecs {
	selected := make(extensiontests.ExtensionTestSpecs, 0)
	for _, spec := range specs {
		if !belongsTo(spec, productName) {
			continue
		}
		selected = append(selected, withProduct(spec, productName))
	}
	return selected
}

func belongsTo(spec *extensiontests.ExtensionTestSpec, productName string) bool {
	switch productName {
	case "acm":
		return spec.Labels.Has("acm-virt-cclm") || spec.Labels.Has("acm-virt-cclm-2spoke")
	case "cnv":
		return spec.Labels.Has("acm-virt-cnv-upgrade")
	default:
		return false
	}
}

func withProduct(spec *extensiontests.ExtensionTestSpec, productName string) *extensiontests.ExtensionTestSpec {
	cloned := *spec
	tags := make(map[string]string, len(spec.Tags))
	for key, value := range spec.Tags {
		tags[key] = value
	}
	tags["product"] = productName
	cloned.Tags = tags
	return &cloned
}
