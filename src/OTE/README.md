# OTE Interop Binary (`ote--interop`)

A single [OpenShift Tests Extension (OTE)](https://github.com/openshift-eng/openshift-tests-extension)
binary that hosts the interop test catalogs for multiple Red Hat layered
products — **ACM, Quay, ACS, ODF, and CNV** — in one process.

It follows the **scenario‑JSON‑driven** model (as in
[`RedHatQE/chaos-tests-extension`](https://github.com/oharan2/chaos-tests-extension)):
every test is a JSON `ScenarioSpec` that a generic exec adapter turns into an OTE
test spec and runs as a subprocess. There is **no Ginkgo** and no per‑product Go
test code — products are *data*.

- **Module:** `github.com/RedHatQE/interop-testing/src/OTE`
- **Binary:** `ote--interop`
- **Project root:** `src/OTE/`
- **Go:** 1.23+

---

## Table of contents

1. [Architecture](#architecture)
2. [Directory layout](#directory-layout)
3. [Components (products)](#components-products)
4. [Scenario JSON schema](#scenario-json-schema)
5. [The exec adapter](#the-exec-adapter)
6. [Selection model: tags, labels, qualifiers, suites](#selection-model-tags-labels-qualifiers-suites)
7. [Suites reference](#suites-reference)
8. [Building](#building)
9. [Running & listing (CLI)](#running--listing-cli)
10. [Adding tests and products](#adding-tests-and-products)
11. [How origin/openshift-tests uses this binary](#how-originopenshift-tests-uses-this-binary)
12. [Remaining work to be production/CI ready](#remaining-work-to-be-productionci-ready)

---

## Architecture

```
scenarios/<product>/<area>.json   (data: the test catalogs, embedded)
            │
            │  //go:embed  (scenarios/embed.go  ->  ScenarioFS)
            ▼
pkg/adapter.BuildSpecsByProductFS(ScenarioFS)
            │  walks and merges every *.json catalog, groups by "product"
            ▼
map[product] -> []*ExtensionTestSpec     (each spec's Run execs the scenario's command)
            │
            │  cmd/ote--interop/main.go
            ▼
one e.Extension per product (+ its suites)  ->  registry  ->  OTE CLI
```

Three ideas:

1. **Data, not code.** Tests live in JSON, one `scenarios/<product>/<area>.json`
   file per product and test area. Adding/removing a test is a JSON edit.
2. **One generic adapter.** `pkg/adapter` turns any `ScenarioSpec` into an OTE
   spec whose `Run` execs `command` as a subprocess, mapping exit code →
   passed/failed and honoring skips/timeouts/env‑gating. No per‑product
   branching.
3. **One binary, many components.** Each product is registered as its own OTE
   **component** (`<product>:layered-product:interop-test`) with its own
   suites, so origin can target each independently.

---

## Directory layout

```
src/OTE/                                  # PROJECT ROOT (go.mod here)
├── ote--interop                          # the compiled binary (build artifact)
├── go.mod / go.sum
├── Makefile                              # build / test / list / validate targets
├── cmd/
│   └── ote--interop/
│       └── main.go                       # registers the 5 extensions + all suites
├── pkg/
│   └── adapter/
│       └── adapter.go                    # generic exec adapter (ScenarioSpec -> OTE spec)
└── scenarios/
    ├── embed.go                      # //go:embed acm acs cnv odf quay
    ├── acm/
    │   ├── cclm.json
    │   ├── cnv.json
    │   ├── e2e.json
    │   ├── gre.json
    │   ├── hub.json
    │   ├── lifecycle.json
    │   ├── policy.json
    │   ├── policy-set.json
    │   ├── storage.json
    │   └── upgrade.json
    ├── quay/
    ├── acs/
    ├── odf/
    └── cnv/
```

| Path                                 | Purpose                                                                                                                    |
|--------------------------------------|----------------------------------------------------------------------------------------------------------------------------| 
| `cmd/ote--interop/main.go`           | Declares each product's **component identity** and **suites**; wires specs from the adapter. The only per‑product Go left. |
| `pkg/adapter/adapter.go`             | Product‑agnostic: parse JSON → `ExtensionTestSpec`, exec subprocess, map results.                                          |
| `scenarios/<product>/<area>.json` | That product's test catalog, split by functional area.                                                                 |
| `scenarios/embed.go`                 | Embeds the whole scenario tree into the binary.                                                                            |

---

## Components (products)

Five OTE components are registered. The identifier (`product:type:name`) is what
you pass to `--component`. **ACM is registered first, so it is the default**
component; the others require `--component`.

| Component (`--component`)                     | Tests | Upstream reference                            |
|-----------------------------------------------|-------|-----------------------------------------------|
| `acm:layered-product:interop-test`  (default) | 25    | ACM / `RedHatQE`; OPP upgrade and ACM+Virt CCLM step scripts |
| `quay:layered-product:interop-test`           | 8     | `quay/quay` web Playwright e2e                |
| `acs:layered-product:interop-test`            | 8     | `stackrox/stackrox` qa-tests-backend          |
| `odf:layered-product:interop-test`            | 9     | `red-hat-storage/ocs-ci` (pytest)             |
| `cnv:layered-product:interop-test`            | 7     | Container‑native Virtualization / KubeVirt    |

> The upstream repos are **references** used to model the scenarios. No upstream
> code is pulled or built; the scenario `command`s are placeholders (see
> [Remaining work](#remaining-work-to-be-productionci-ready)).

---

## Scenario JSON schema

Each `scenarios/<product>/<area>.json` is:

```json
{ "scenarios": [ { /* ScenarioSpec */ }, ... ] }
```

A `ScenarioSpec`:

| Field            | Type              | Required | Meaning                                                                                       |
|------------------|-------------------|----------|-----------------------------------------------------------------------------------------------|
| `name`           | string            | ✅       | OTE test name. Convention: `[sig--<product>--<area>] description`.                           |
| `originalName`   | string            |          | Previous name when a test is renamed (provenance for consumers tracking the rename).          |
| `product`        | string            | ✅       | Routes the spec to a component (`acm`,`quay`,`acs`,`odf`,`cnv`). → tag `product`.            |
| `category`       | string            |          | Functional area. → tag `category`. **Convention:** use `--` separator (`acm--policy`, not `acm-policy`). |
| `labels`         | []string          |          | Membership flags: scenario (`OPP`,`ACM-VIRT`), depth (`SMOKE`), product (`QUAY-E2E`, …).     |
| `lifecycle`      | string            |          | `informing` or `blocking`; the default is `blocking`. Unrecognized values are rejected at build time. Contract: real workflow tests are `blocking` (a failure fails the suite and gates CI); harness-wiring and installation probes are `informing` (reported, not gating). |
| `tags`           | map[string]string |          | Arbitrary extra key/value tags (e.g. `{"tier":"0","TestGroup":"…"}`). `product`/`category` are reserved and always win. |
| `timeout`        | string            |          | Go duration, e.g. `"30m"`.                                                                    |
| `include`        | string            |          | CEL env gate, e.g. `platform=="aws"`. Spec runs only when true.                              |
| `command`        | []string          | ✅       | argv executed as a subprocess. `command[0]` is the binary.                                    |
| `env`            | map[string]string |          | Extra env for the subprocess (merged over the inherited env).                                 |
| `workDir`        | string            |          | Working directory for the subprocess.                                                         |
| `skipIfEnvUnset` | []string          |          | Skip the test if **any** listed env var is unset.                                            |

Example (`acm/upgrade.json`):

```json
{
  "name": "[sig--acm--upgrade] ACM subscription targets an upgrade channel",
  "product": "acm",
  "category": "acm--upgrade",
  "labels": ["OPP"],
  "lifecycle": "informing",
  "timeout": "30m",
  "include": "platform==\"aws\"",
  "skipIfEnvUnset": ["KUBECONFIG"],
  "command": ["bash", "-c", "oc get subscription -n ${ACM_SUBSCRIPTION_NAMESPACE:-open-cluster-management} advanced-cluster-management -o jsonpath='{.spec.channel}'"]
}
```

---

## The exec adapter

`pkg/adapter/adapter.go` exposes:

- `BuildSpecsByProductFS(fsys fs.FS) (map[string]ExtensionTestSpecs, error)` —
  walks a filesystem, merges every `*.json` manifest, returns specs grouped by
  `product`. Used with the embedded `ScenarioFS`.
- `BuildSpecsByProduct(data []byte) (...)` — same, for a single manifest.

For each scenario it builds an `ExtensionTestSpec` whose `Run`/`RunParallel`:

1. **Skips** if any `skipIfEnvUnset` var is missing → `skipped`.
2. Applies `timeout` via `context.WithTimeout`.
3. Expands the `${OTE__TS__DIR}` placeholder in `command` args and `workDir`
   (and injects `OTE__TS__DIR` into the child environment).  No other `$`
   expression is expanded by the adapter: shell constructs like
   `${VAR:-default}` reach the child verbatim and are evaluated by the child
   shell against `os.Environ()` + `env`, in `workDir`, capturing
   combined stdout/stderr into the result `Output`.
4. Maps exit code: `0` → `passed`, `200` → `skipped`, any other non-zero →
   `failed` (error recorded). `200` is the scenario skip signal; it is
   deliberately outside the range shells and CLI tools use for their own
   errors (bash exits 1/2/126/127/128+n), so a broken script is reported as
   a failure, never as a skip.

It also sets `Lifecycle`, `Timeout`, tags (`product`,`category`), `Labels`, and
`Include` (env gating) from the JSON. Validation: `name`, `product`, and
`command` are required; duplicate names are rejected.

---

## Selection model: tags, labels, qualifiers, suites

Tests are classified on **three independent axes**, then suites select across them.

| Axis                   | Mechanism | Examples                               | How to query (CEL: Common Expression Language) |
|------------------------|-----------|----------------------------------------|------------------------------------------------|
| **Product / area**     | **tag**   | `product=acm`, `category=acm--policy` | `tags["category"] == "acm--policy"`             |
| **Scenario / bundle**  | **label** | `OPP`, `ACM-VIRT`                      | `labels.exists(l, l=="OPP")`                   |
| **Depth**              | **label** | `SMOKE`                                | `labels.exists(l, l=="SMOKE")`                 |

- **Tags** are key/value (`map[string]string`) — good for dimensions with values.
- **Labels** are flat membership flags that stack — a test can be both `OPP` and
  `SMOKE`. Use labels when a test can belong to several groups at once.

A **suite** is a named set of CEL **qualifiers** (OR'd). `AddSuite` automatically
AND‑s in a `source == "<component-id>"` guard, so a suite only ever selects its
own component's tests. (`AddGlobalSuite` omits the guard.)

Combine axes with `&&` in one qualifier, e.g. policy‑area smoke:

```
tags["category"] == "acm--policy" && labels.exists(l, l=="SMOKE")
```

CEL variables available to qualifiers: `source`, `name`, `originalName`,
`labels` (list), `tags` (map), `codeLocations` (list).

---

## Suites reference

Qualifiers below omit the auto‑added `source == "<component-id>"` guard.

### Suite Examples (ACM component)

Suites are **dynamically generated** at runtime from scenario metadata. Here are examples from the ACM component (`acm:layered-product:interop-test`):

| Suite Type | Example Suite Name                                      | Qualifier                                                                        |
|------------|---------------------------------------------------------|----------------------------------------------------------------------------------|
| **Preset** | `preset//acm//opp`                                      | `labels.exists(l, (l == "OPP"))`                                                 |
| **Preset** | `preset//acm//policy--smoke`                            | `(tags["category"] == "acm--policy") && labels.exists(l, (l == "SMOKE"))`        |
| **Preset** | `preset//acm//cclm--2spoke`                             | `labels.exists(l, (l == "CCLM-2SPOKE"))`, parallelism 1                          |
| **Preset** | `preset//acm//cclm--hub-spoke`                          | `labels.exists(l, (l == "CCLM-HUB-SPOKE"))`, parallelism 1                       |
| **Tag**    | `tag//acm//category//acm--upgrade`                      | `tags["category"] == "acm--upgrade"`                                             |
| **Tag**    | `tag//acm//category//acm--policy`                       | `tags["category"] == "acm--policy"`                                              |
| **Tag**    | `tag//acm//TestGroup//policy-set/opp-bundle/deployment` | `"TestGroup" in tags && tags["TestGroup"] == "policy-set/opp-bundle/deployment"` |
| **Label**  | `label//CCLM-2SPOKE`                                    | `labels.exists(l, (l == "CCLM-2SPOKE"))`, parallelism 1                          |
| **Label**  | `label//CCLM-HUB-SPOKE`                                 | `labels.exists(l, (l == "CCLM-HUB-SPOKE"))`, parallelism 1                       |
| **Label**  | `label//OPP`                                            | `labels.exists(l, (l == "OPP"))`                                                 |
| **Label**  | `label//SMOKE`                                          | `labels.exists(l, (l == "SMOKE"))`                                               |

**To see all suites for a component:**
```bash
./ote--interop list suites --component <component-id>
```

**Example:**
```bash
./ote--interop list suites --component acm:layered-product:interop-test
./ote--interop list suites --component quay:layered-product:interop-test
```

Each component auto-generates its own `tag//` and `label//` suites from its test catalog.

---

## Building

```bash
cd src/OTE
make build        # -> ./ote--interop
```

The Makefile runs:

```bash
GO_COMPLIANCE_POLICY="exempt_all" go build -ldflags "$(LDFLAGS)" -o ote--interop ./cmd/ote--interop/...
```

`GO_COMPLIANCE_POLICY="exempt_all"` disables FIPS policies for this test
binary — **do not set it globally**.

Other targets: `make clean`, `make test` (Go unit tests), `make test-suite`
(cluster-facing smoke run), `make list`, `make validate` (info + list tests +
list suites).

---

## Running & listing (CLI)

The binary speaks the standard OTE verbs: `info`, `list`, `run-suite`,
`run-test`, `update`, `images`.

```bash
# list all registered components
./ote--interop list components

# per component (ACM is the default, so --component is optional for ACM)
./ote--interop info        --component acm:layered-product:interop-test
./ote--interop list suites --component quay:layered-product:interop-test
./ote--interop list tests  --component odf:layered-product:interop-test --output names

# list tests selected by a suite (suite names come from `list suites`)
./ote--interop list tests  --component acm:layered-product:interop-test --suite preset//acm//policy--smoke --output names

# run a suite (default component is acm)
./ote--interop run-suite tag//acm//category//acm--gre
./ote--interop run-suite preset//quay//opp --component quay:layered-product:interop-test
./ote--interop run-suite label//SMOKE --component cnv:layered-product:interop-test

# run a single test by exact name
./ote--interop run-test "[sig--acm--gre] ACM GRE harness is wired"
```

**Everything but `list components` operates on one component**, defaulting to the
first registered (ACM). To reach quay/acs/odf/cnv you must pass `--component`.

List all tests across every component:

```bash
for c in $(./ote--interop list components | jq -r '.[]|"\(.product):\(.type):\(.name)"'); do
  ./ote--interop list tests --component "$c" --output names
done
```

### Environment that makes tests actually run

Most non‑"wired" scenarios `skipIfEnvUnset` and skip offline. Provide the env to
run them:

| Product | Needs |
|---------|-------|
| acm, odf, cnv | `KUBECONFIG` (a cluster) |
| quay | `QUAY_URL` (and `QUAY_WEB_DIR` for the Playwright scenario) |
| acs | `ROX_ENDPOINT` (an ACS Central) |

---

## Adding tests and products

### Add a test to an existing product

1. Add a `ScenarioSpec` object to `scenarios/<product>/<area>.json`.
2. `make build`.

That's it — no Go changes if it reuses existing categories/labels/suites.

### Add a new label (e.g. tag Quay into the OPP bundle)

1. Add the label string to the relevant scenarios' `labels` in their
   per-area JSON files. A `label//<name>` suite is auto-discovered at
   runtime, so no registration is needed.
2. (Optional) add a curated `preset//<product>//<name>` suite in `main.go`
   when the label needs a hand-picked compound selection.
3. `make build`.

### Add a new functional area (category)

1. Give the new tests a new `category` value in the JSON (in their own
   `<area>.json` file). A `tag//<product>//category//<new>` suite is
   auto-discovered at runtime, so no registration is needed.
2. `make build`.

### Add a whole new product

1. Create `scenarios/<new>/<area>.json` files (scenarios with
   `"product":"<new>"`).
2. Add `<new>` to the `//go:embed` line in `scenarios/embed.go`.
3. Add an entry to the `products` slice in `main.go`; the registration loop
   builds the extension from it, so the new component gets the auto-discovered
   tag and label suites plus whatever curated presets the entry lists:
   ```go
   {
       product: "<new>",
       name:    "interop-test",
       presets: []suite{
           {name: "e2e", qualifiers: []string{`labels.exists(l, l == "<NEW>-E2E")`}},
       },
   },
   ```
4. `make build`.

---

## How origin/openshift-tests uses this binary

OTE binaries are orchestrated by origin (`openshift-tests`). It does **not**
receive a pre‑baked catalog file; it asks the live binary:

1. Extracts/sets up the binary (in CI, typically from an image‑stream tag).
2. `<bin> info` — component metadata and suites.
3. `<bin> list` — the test catalog (names, labels, tags, lifecycle).
4. For each selected test: `<bin> run-test "<name>"` → the adapter execs the
   scenario's `command` in the test‑step pod.

The adapter inherits the test‑step pod's filesystem and environment
(`os.Environ()`), so kubeconfig/credentials/tooling (oc, pnpm, roxctl, …) must
already be present on that image/pod — origin does not supply them.

---

## Remaining work to be production/CI ready

This project implements the OTE protocol and the scenario‑JSON model, but a few
items from the `chaos-tests-extension` reference are not done yet:

- [x] **Published OTE pin** — `go.mod` pins a published
      `openshift-eng/openshift-tests-extension` version (no local `replace`).
- [ ] **`update` snapshots** — not adopted: no `ote update` build check and
      no checked-in `.openshift-tests-extension/*.json` snapshots. Retiring a
      test must not require hard-coding its name in the runner; catalog
      integrity is covered by the startup product check and by listing the
      tests of the suite a CI job runs.
- [ ] **Real runners** — the Quay/ACS/ODF registry, ACM policy-set deployment
      and ACS app-deployment scenarios run real `ote.sh` scripts; the
      remaining `command`s are placeholders (`echo`/sample `oc`/`pnpm`/
      `roxctl`). Replace those with the real upstream invocations.
- [x] **CI packaging** — `images/Dockerfile.ci` builds the image
      from the repository-root context; the `openshift/release` ci-operator +
      Prow wiring is tracked separately.
- [x] **`OWNERS`** per the external‑repo conventions.

---

## Quick reference

```bash
make build                                   # build ./ote--interop
./ote--interop list components               # 5 components
./ote--interop run-suite label//SMOKE                                      # default component = acm
./ote--interop run-suite tag//cnv//category//cnv--vm --component cnv:layered-product:interop-test
./ote--interop list tests --suite preset//acm//opp --component acm:layered-product:interop-test --output names
```

| Thing | Where |
|-------|-------|
| A product's tests | `scenarios/<product>/<area>.json` |
| A product's component + suites | `cmd/ote--interop/main.go` |
| The exec adapter | `pkg/adapter/adapter.go` |
| Scenario embedding | `scenarios/embed.go` |
