# `ote--interop` — Implementation Details

Complete reference for the OpenShift Tests Extension (OTE) interop binary: a
single Go binary that exposes the interop test catalogs for five Red Hat layered
products — **ACM, Quay, ACS, ODF, CNV** — using a **scenario‑JSON‑driven**
architecture with a generic exec adapter (no Ginkgo).

- **Module:** `github.com/RedHatQE/interop-testing/src/OTE`
- **Binary / project root:** `ote--interop` / `src/OTE/` (in this repository)
- **Go:** 1.23+ · **OTE framework:** `github.com/openshift-eng/openshift-tests-extension` (published pseudo‑version pin)
- **Totals:** 5 components · **49 tests** · **35 suites**

> Companion doc: `README.md` (quick‑start oriented). This file is the deep
> implementation reference and the current source‑of‑truth catalog snapshot.

---

## 1. Design summary

| Principle | Implementation |
|-----------|----------------|
| Tests are **data, not code** | Each product has `scenarios/<product>/scenarios.json`; a test = one JSON `ScenarioSpec`. |
| **One generic adapter** | `pkg/adapter` turns any `ScenarioSpec` into an OTE spec whose `Run` execs `command` as a subprocess. No per‑product branching. |
| **One binary, many components** | `main.go` registers one OTE extension per product (`<product>:layered-product:<product>-tests`), each with its own suites. |
| **No Ginkgo** | Specs are built from JSON; results come from subprocess exit codes. |
| **Embedded catalogs** | `//go:embed` ships all `scenarios.json` inside the binary. |

Data flow:

```
scenarios/<product>/scenarios.json
        │  //go:embed  (embed.go -> ScenarioFS)
        ▼
pkg/adapter.BuildSpecsByProductFS(ScenarioFS)     # walk + merge all JSON, group by "product"
        ▼
map[product] -> []*ExtensionTestSpec              # Run = exec(command)
        ▼
cmd/ote--interop/main.go                          # NewExtension + AddSuite + AddSpecs per product
        ▼
registry -> DefaultExtensionCommands              # info / list / run-suite / run-test / update / images
```

---

## 2. Repository layout

```
src/OTE/                                  # PROJECT ROOT (go.mod)
├── go.mod / go.sum
├── Makefile
├── README.md                              # quick-start
├── IMPLEMENTATION.md                      # this file
├── cmd/
│   └── ote--interop/
│       └── main.go                        # extensions + suites + wiring
├── pkg/
│   └── adapter/
│       └── adapter.go                     # generic exec adapter
├── scenarios/                        # embedded test catalogs (drives the binary)
│   ├── embed.go                       # //go:embed acm acs cnv odf quay
│   ├── acm/scenarios.json             # 17 scenarios
│   ├── quay/scenarios.json            # 8
│   ├── acs/scenarios.json             # 8
│   ├── odf/scenarios.json             # 9
│   └── cnv/scenarios.json             # 7
└── test-suites/                      # per-product runner assets (3 production
    │                                 # runners wired; the rest is scaffold)
    ├── acm/policy-set/opp-bundle/deployment/
    ├── acm/policy-set/security-scan/ctr-img/acs/app-deployment/
    ├── acs/   cnv/   odf/
    └── quay/smoke/acs-odf/registry/
```

> `scenarios/` is embedded and drives the binary. `test-suites/` holds on-disk
> runner assets (scripts, configs) that scenario `command`s will exec; it is
> **not** embedded. The three production runners are referenced by their
> scenarios via `workDir` under `OTE__TS__DIR` (see §9); the remaining
> directories are scaffold.

---

## 3. Components

Registered in `main.go` in this order; **ACM is first → it is the `default`
component** (used when `--component` is omitted). All others require
`--component`.

| Component identifier (`--component`) | Dir | Tests | Suites | Upstream reference (modeled, not pulled) |
|--------------------------------------|-----|-------|--------|------------------------------------------|
| `acm:layered-product:acm-tests` (default) | `scenarios/acm/` | 17 | 11 | ACM / `stolostron`; OPP upgrade commands script |
| `quay:layered-product:quay-tests` | `scenarios/quay/` | 8 | 6 | `quay/quay` web Playwright e2e |
| `acs:layered-product:acs-tests` | `scenarios/acs/` | 8 | 6 | `stackrox/stackrox` qa-tests-backend |
| `odf:layered-product:odf-tests` | `scenarios/odf/` | 9 | 6 | `red-hat-storage/ocs-ci` (pytest) |
| `cnv:layered-product:cnv-tests` | `scenarios/cnv/` | 7 | 6 | KubeVirt / OpenShift Virtualization |

`list components` prints these five.

---

## 4. Scenario JSON schema

File shape: `{ "scenarios": [ ScenarioSpec, ... ] }`.

| Field | Type | Req | Meaning / effect |
|-------|------|-----|------------------|
| `name` | string | ✅ | OTE test name; convention `[sig-<product>-<area>] description`. Must be unique across the whole binary. |
| `product` | string | ✅ | Routes to a component. → tag `product`. |
| `category` | string | | Functional area. → tag `category`. |
| `labels` | []string | | Membership flags (scenario/depth/product): `OPP`, `ACM-VIRT`, `SMOKE`, `QUAY-E2E`, … |
| `tags` | map[string]string | | Arbitrary extra key/value tags, merged into the spec tags (e.g. `{"tier":"0","TS":"policy-set/opp-bundle/deployment"}`). `product`/`category` are reserved and always win. |
| `lifecycle` | string | | `informing` (used throughout) or `blocking`. |
| `timeout` | string | | Go duration (`"30m"`); wraps the exec in a context timeout. |
| `include` | string | | CEL env gate (`platform=="aws"`); test runs only where true. |
| `command` | []string | ✅ | argv executed as a subprocess. |
| `env` | map[string]string | | Extra env for the subprocess. |
| `workDir` | string | | Subprocess working directory. |
| `skipIfEnvUnset` | []string | | Skip if any listed env var is unset. |

Example:

```json
{
  "name": "[sig-acm-upgrade] ACM subscription targets an upgrade channel",
  "product": "acm", "category": "acm-upgrade",
  "labels": ["OPP"], "lifecycle": "informing", "timeout": "30m",
  "include": "platform==\"aws\"", "skipIfEnvUnset": ["KUBECONFIG"],
  "command": ["bash","-c","oc get subscription -n ${ACM_SUBSCRIPTION_NAMESPACE:-open-cluster-management} advanced-cluster-management -o jsonpath='{.spec.channel}'"]
}
```

---

## 5. The exec adapter (`pkg/adapter/adapter.go`)

**Public API**

| Func | Purpose |
|------|---------|
| `BuildSpecsByProductFS(fsys fs.FS) (map[string]et.ExtensionTestSpecs, error)` | Walk a filesystem, merge every `*.json` manifest, group specs by `product`. Used with `ScenarioFS`. |
| `BuildSpecsByProduct(data []byte) (map[string]et.ExtensionTestSpecs, error)` | Same for a single manifest buffer. |

**Validation:** `name`, `product`, `command` required; duplicate `name` rejected;
invalid `timeout` rejected.

**Per‑scenario `Run`/`RunParallel` behavior**

1. If any `skipIfEnvUnset` var is empty → `skipped` (reason recorded).
2. Apply `timeout` via `context.WithTimeout`.
3. `exec.CommandContext(command[0], command[1:]...)` with `cmd.Dir = workDir`,
   `cmd.Env = os.Environ()` + `env`; combined stdout/stderr captured into
   `Output`.
4. Exit `0` → `passed`; exit `2` → `skipped` (the runner's skip signal for a
   test that legitimately cannot run); any other non‑zero → `failed` (error
   recorded). A timed-out subprocess is killed together with its process
   group and reports `failed`.

It also sets `Lifecycle`, `Timeout`, tags, `Labels`, and `Include` (env gating)
on the spec. Tags are built by **merging the scenario's `tags` object first,
then applying the reserved keys `product` and `category` last** (so they always
win over a custom tag of the same name). The adapter is deliberately generic —
adding a product, test, or custom tag requires **no adapter changes**.

---

## 6. Selection model

Three independent axes; suites select across them.

| Axis | Mechanism | Values seen in this binary | CEL form |
|------|-----------|----------------------------|----------|
| Functional area | **tag** `category` | `acm-policy`, `odf-block`, `cnv-vm`, … | `tags["category"] == "..."` |
| Scenario / bundle | **label** | `OPP`, `ACM-VIRT`, plus product markers `QUAY-E2E`/`ACS-E2E`/`ODF-E2E`/`CNV-E2E` | `labels.exists(l, l=="OPP")` |
| Depth | **label** | `SMOKE` | `labels.exists(l, l=="SMOKE")` |

- **Tags** = key/value (dimensions with values).
- **Labels** = flat, stackable membership flags (a test can be `OPP` **and**
  `SMOKE`).
- A **suite** = named CEL qualifiers (OR'd). `AddSuite` auto‑ANDs a
  `source == "<component-id>"` guard so a suite only selects its own component's
  tests.
- Combine axes with `&&` in one qualifier (e.g. `acm/policy-smoke`).

CEL variables: `source`, `name`, `originalName`, `labels` (list), `tags` (map),
`codeLocations` (list).

---

## 7. Suites reference (qualifiers shown without the auto `source==` guard)

### ACM — `acm:layered-product:acm-tests` (11)
| Suite | Qualifier |
|-------|-----------|
| `acm/opp` | `labels.exists(l, l=="OPP")` |
| `acm/virt` | `labels.exists(l, l=="ACM-VIRT")` |
| `acm/upgrade` | `"category" in tags && tags["category"] == "acm-upgrade"` |
| `acm/policy` | `"category" in tags && tags["category"] == "acm-policy"` |
| `acm/policy-set` | `"category" in tags && tags["category"] == "acm-policy-set"` |
| `acm/policy-set/opp-bundle/deployment` | `"TS" in tags && tags["TS"] == "policy-set/opp-bundle/deployment"` |
| `acm/lifecycle` | `"category" in tags && tags["category"] == "acm-lifecycle"` |
| `acm/e2e` | `"category" in tags && tags["category"] == "acm-e2e"` |
| `acm/gre` | `"category" in tags && tags["category"] == "acm-gre"` |
| `acm/smoke` | `labels.exists(l, l=="SMOKE")` |
| `acm/policy-smoke` | `"category" in tags && tags["category"]=="acm-policy" && labels.exists(l,l=="SMOKE")` |

> The `acm/policy-set/opp-bundle/deployment` suite selects on a **custom tag**
> (`TS`). Because `TS` is an *optional* tag (not on every spec), its qualifier
> must guard key existence with `"TS" in tags && …` — a bare `tags["TS"] == …`
> errors with `no such key: TS` on specs that lack it. `category` is optional
> too, so every category-based qualifier carries the same `"category" in tags`
> guard; only `product` is always present and needs none.

### Quay — `quay:layered-product:quay-tests` (6)
| Suite | Qualifier |
|-------|-----------|
| `quay/web-e2e` | `labels.exists(l, l=="QUAY-E2E")` |
| `quay/opp` | `labels.exists(l, l=="OPP")` |
| `quay/repository` | `"category" in tags && tags["category"] == "quay-repository"` |
| `quay/organization` | `"category" in tags && tags["category"] == "quay-organization"` |
| `quay/robot` | `"category" in tags && tags["category"] == "quay-robot"` |
| `quay/smoke` | `"category" in tags && tags["category"] == "quay-smoke"` |

### ACS — `acs:layered-product:acs-tests` (6)
| Suite | Qualifier |
|-------|-----------|
| `acs/qa-e2e` | `labels.exists(l, l=="ACS-E2E")` |
| `acs/vulnerability` | `"category" in tags && tags["category"] == "acs-vulnerability"` |
| `acs/compliance` | `"category" in tags && tags["category"] == "acs-compliance"` |
| `acs/network` | `"category" in tags && tags["category"] == "acs-network"` |
| `acs/admission` | `"category" in tags && tags["category"] == "acs-admission"` |
| `acs/smoke` | `labels.exists(l, l=="SMOKE")` |

### ODF — `odf:layered-product:odf-tests` (6)
| Suite | Qualifier |
|-------|-----------|
| `odf/ocs-ci` | `labels.exists(l, l=="ODF-E2E")` |
| `odf/block` | `"category" in tags && tags["category"] == "odf-block"` |
| `odf/file` | `"category" in tags && tags["category"] == "odf-file"` |
| `odf/object` | `"category" in tags && tags["category"] == "odf-object"` |
| `odf/cephhealth` | `"category" in tags && tags["category"] == "odf-cephhealth"` |
| `odf/smoke` | `labels.exists(l, l=="SMOKE")` |

### CNV — `cnv:layered-product:cnv-tests` (6)
| Suite | Qualifier |
|-------|-----------|
| `cnv/e2e` | `labels.exists(l, l=="CNV-E2E")` |
| `cnv/vm` | `"category" in tags && tags["category"] == "cnv-vm"` |
| `cnv/storage` | `"category" in tags && tags["category"] == "cnv-storage"` |
| `cnv/network` | `"category" in tags && tags["category"] == "cnv-network"` |
| `cnv/migration` | `"category" in tags && tags["category"] == "cnv-migration"` |
| `cnv/smoke` | `labels.exists(l, l=="SMOKE")` |

---

## 8. Full test catalog (current snapshot — 49 tests)

Format: `category | labels | name`.

### ACM (17)
```
acm-upgrade     OPP,SMOKE        [sig-acm-upgrade] ACM upgrade harness is wired
acm-upgrade     OPP              [sig-acm-upgrade] ACM subscription targets an upgrade channel
acm-upgrade     OPP              [sig-acm-upgrade] MultiClusterHub reports healthy after upgrade
acm-policy      OPP,SMOKE        [sig-acm-policy] ACM policy harness is wired
acm-policy      OPP              [sig-acm-policy] ACM governance policy framework is installed
acm-e2e         OPP,SMOKE        [sig-acm-e2e] ACM e2e harness is wired
acm-e2e         OPP              [sig-acm-e2e] ACM managed cluster import workflow succeeds
acm-gre         OPP,SMOKE        [sig-acm-gre] ACM GRE harness is wired
acm-gre         OPP              [sig-acm-gre] ACM GRE reporting is enabled
acm-e2e         ACM-VIRT,SMOKE   [sig-acm-e2e] ACM+Virt harness is wired
acm-e2e         ACM-VIRT         [sig-acm-e2e] ACM imports a cluster running OpenShift Virtualization
acm-policy      ACM-VIRT         [sig-acm-policy] ACM policy governs VirtualMachine resources
acm-lifecycle   OPP,SMOKE        [sig-acm-lifecycle] lifecycle harness is wired
acm-lifecycle   OPP              [sig-acm-lifecycle] managed cluster create and destroy
acm-policy-set  OPP,SMOKE        [sig-acm-policy-set] policy-set harness is wired
acm-policy-set  OPP              [sig-acm-policy-set] PolicySet applies grouped policies
acm-policy-set  OPP,SMOKE        [sig-acm-policy-set] Security scan of container images in ACS app deployment
```

> Custom tags on ACM specs (not shown above): the `acm-upgrade` wired test carries
> `tier=0, owner=interop-qe`; the `acm-policy-set` tests carry
> `TS=policy-set/opp-bundle/deployment` (two) and
> `TS=policy-set/security-scan/ctr-img/acs/app-deployment` (the security-scan
> runner; it `skipIfEnvUnset` `KUBECONFIG`).

### Quay (8) — `OPP`,`QUAY-E2E` unless noted
```
quay-repository    [sig-quay-repository] Quay web e2e harness is wired   (+SMOKE)
quay-repository    [sig-quay-repository] create and browse a repository
quay-repository    [sig-quay-repository] push and list image tags
quay-organization  [sig-quay-organization] create an organization
quay-organization  [sig-quay-organization] manage team membership
quay-robot         [sig-quay-robot] create a robot account
quay-robot         [sig-quay-robot] grant robot repository permissions
quay-smoke         [sig-quay-smoke] Quay registry integration with ACS and ODF   (OPP,SMOKE; real runner)
```

### ACS (8) — all `ACS-E2E`
```
acs-vulnerability  [sig-acs-vulnerability] ACS e2e harness is wired   (+SMOKE)
acs-vulnerability  [sig-acs-vulnerability] Scanner reports image vulnerabilities
acs-compliance     [sig-acs-compliance] compliance harness is wired   (+SMOKE)
acs-compliance     [sig-acs-compliance] compliance scan produces results
acs-network        [sig-acs-network] network graph renders flows
acs-network        [sig-acs-network] network policy simulation applies
acs-admission      [sig-acs-admission] admission harness is wired      (+SMOKE)
acs-admission      [sig-acs-admission] admission controller blocks a violating deployment
```

### ODF (9) — all `ODF-E2E`
```
odf-cephhealth  [sig-odf-cephhealth] ODF e2e harness is wired          (+SMOKE)
odf-cephhealth  [sig-odf-cephhealth] Ceph cluster reports HEALTH_OK
odf-block       [sig-odf-block] block harness is wired                 (+SMOKE)
odf-block       [sig-odf-block] RBD PVC provisions and binds
odf-file        [sig-odf-file] CephFS PVC provisions and binds
odf-file        [sig-odf-file] CephFS supports ReadWriteMany
odf-object      [sig-odf-object] object harness is wired               (+SMOKE)
odf-object      [sig-odf-object] NooBaa object bucket claim provisions
odf-object      [sig-odf-object] RGW S3 endpoint is reachable
```

### CNV (7) — all `CNV-E2E`
```
cnv-vm         [sig-cnv-vm] CNV e2e harness is wired                   (+SMOKE)
cnv-vm         [sig-cnv-vm] a VirtualMachine starts and reaches Running
cnv-storage    [sig-cnv-storage] storage harness is wired             (+SMOKE)
cnv-storage    [sig-cnv-storage] a DataVolume imports and binds
cnv-network    [sig-cnv-network] network harness is wired             (+SMOKE)
cnv-network    [sig-cnv-network] a VM attaches to a secondary network
cnv-migration  [sig-cnv-migration] live migration completes
```

---

## 9. Build

```bash
cd src/OTE
make build         # -> ./ote--interop
```

Underlying command (Makefile):

```bash
GO_COMPLIANCE_POLICY="exempt_all" go build -ldflags "$(LDFLAGS)" -o ote--interop ./cmd/ote--interop/...
```

- `GO_COMPLIANCE_POLICY="exempt_all"` disables FIPS policies for this **test**
  binary; never set it globally.
- `LDFLAGS` stamp version metadata into the OTE framework's `pkg/version`.
- Other targets: `make clean`, `make test`, `make list`, `make validate`.

**Runtime assets (`OTE__TS__DIR`):** the Makefile exports
`OTE__TS__DIR ?= $(CURDIR)/test-suites` (override with `make OTE__TS__DIR=/path …`).
It's the base directory where `test-suites/<product>/…` runner assets are expected
at runtime; scenario `command`/`workDir` reference it (e.g.
`${OTE__TS__DIR}/acm/policy-set/opp-bundle/deployment`). The CI image ships
`test-suites/` at `/home/ote/test-suites` with `OTE__TS__DIR` set accordingly.
Only `make`-driven runs inherit the export — for a direct `./ote--interop` run,
export it in your shell. The three production runners are wired; the remaining
directories are scaffold.

**go.mod note:** `github.com/openshift-eng/openshift-tests-extension` is pinned
to a published pseudo‑version (no local `replace`); the tree is CI‑cloneable.

---

## 10. CLI usage

Verbs: `info`, `list`, `run-suite`, `run-test`, `update`, `images`.
All except `list components` operate on one component (default = ACM).

```bash
./ote--interop list components

# metadata / catalog for a component
./ote--interop info        --component acs:layered-product:acs-tests
./ote--interop list suites --component cnv:layered-product:cnv-tests
./ote--interop list tests  --component odf:layered-product:odf-tests --output names

# list by qualifier (use the suite whose qualifier you want)
./ote--interop list tests  --component acm:layered-product:acm-tests --suite acm/smoke --output names
./ote--interop list tests  --component acm:layered-product:acm-tests --suite acm/policy-set --output names

# run
./ote--interop run-suite acm/lifecycle                                   # ACM = default component
./ote--interop run-suite quay/opp  --component quay:layered-product:quay-tests
./ote--interop run-test  "[sig-cnv-vm] CNV e2e harness is wired" --component cnv:layered-product:cnv-tests
```

List every test across all components:

```bash
for c in $(./ote--interop list components | jq -r '.[]|"\(.product):\(.type):\(.name)"'); do
  ./ote--interop list tests --component "$c" --output names
done
```

**Env to actually run (otherwise `skipIfEnvUnset` skips):**

| Product | Env |
|---------|-----|
| acm, odf, cnv | `KUBECONFIG` |
| quay | `QUAY_URL` (`QUAY_WEB_DIR` for Playwright) |
| acs | `ROX_ENDPOINT` |

---

## 11. Maintenance recipes

| Task | Steps |
|------|-------|
| Add a test | Add a `ScenarioSpec` to `scenarios/<product>/scenarios.json`; `make build`. |
| Add a label (e.g. `OPP`) | Add the string to the scenarios' `labels`; optionally add a `*/opp` suite in `main.go`; `make build`. |
| Add a functional area | New `category` value in JSON + a suite in `main.go` with `"category" in tags && tags["category"]=="<new>"`; `make build`. |
| Add a product | New `scenarios/<new>/scenarios.json`; add `<new>` to `//go:embed` in `embed.go`; add the extension + suites in `main.go`; `make build`. |
| Wire a real runner | Replace the scenario `command` with the real invocation (Playwright/pytest/roxctl/oc/script); ensure its tooling is on the test‑step image. |

---

## 12. How origin consumes it

Origin (`openshift-tests`) does not get a pre‑baked catalog; it queries the live
binary: `info` → suites/metadata, `list` → catalog, then `run-test "<name>"` per
selected test. The adapter execs the scenario `command` inheriting the
test‑step pod's filesystem/env (`os.Environ()`), so kubeconfig, credentials, and
tooling (oc, pnpm, roxctl, …) must already be present on that image/pod — origin
does not provide them.

---

## 13. Gaps to production/CI parity

Relative to the `chaos-tests-extension` reference:

- [x] Pin a published OTE version in `go.mod` (no local `replace`);
      CI‑cloneable.
- [ ] Generate and commit `update` snapshots
      (`.openshift-tests-extension/*.json` integrity guards) via
      `./ote--interop update`.
- [ ] Replace placeholder `command`s with real upstream runners (the three
      `test-suites/**/ote.sh` production runners are wired).
- [ ] `openshift/release` ci-operator config to build and publish the
      `ote-interop` image from `context_dir: src/OTE`.
- [x] Custom JSON tags beyond `product`/`category` (the `tags` field) — **done**.
- [x] Wire `test-suites/<product>/…` into scenario `command`/`workDir` via
      `OTE__TS__DIR`, and copy `test-suites/` into the CI image — **done**
      (`images/Dockerfile.ci`).

---

*Snapshot generated from the live binary: 5 components, 49 tests, 35 suites.*
