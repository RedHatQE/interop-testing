# `ote--interop` — Implementation Details

Complete reference for the OpenShift Tests Extension (OTE) interop binary: a
single Go binary that exposes the interop test catalogs for five Red Hat layered
products — **ACM, Quay, ACS, ODF, CNV** — using a **scenario‑JSON‑driven**
architecture with a generic exec adapter (no Ginkgo).

- **Module:** `github.com/RedHatQE/interop-testing/src/OTE`
- **Binary / project root:** `ote--interop` / `src/OTE/`
- **Go:** 1.23+ · **OTE framework:** `github.com/openshift-eng/openshift-tests-extension`
- **Totals:** 5 components · **55 tests** · **64 suites**

> Companion doc: `README.md` (quick‑start oriented). This file is the deep
> implementation reference and the current source‑of‑truth catalog snapshot.

---

## 1. Design summary

| Principle | Implementation |
|-----------|----------------|
| Tests are **data, not code** | Each product has `scenarios/<product>/<testArea>.json` catalogs (one file per test area); a test = one JSON `ScenarioSpec`. |
| **One generic adapter** | `pkg/adapter` turns any `ScenarioSpec` into an OTE spec whose `Run` execs `command` as a subprocess. No per‑product branching. |
| **One binary, many components** | `main.go` registers one OTE extension per product (`<product>:layered-product:interop-test`), each with its own suites. |
| **No Ginkgo** | Specs are built from JSON; results come from subprocess exit codes. |
| **Embedded catalogs** | `//go:embed` ships every per-area scenario catalog inside the binary. |

Data flow:

```
scenarios/<product>/<testArea>.json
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
src/OTE/                                   # PROJECT ROOT (go.mod)
├── ote--interop                           # compiled binary (build artifact)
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
│   ├── acm/    # 25 scenarios, one <testArea>.json per area (cclm, cnv, e2e, gre, hub, lifecycle, policy, policy-set, storage, upgrade)
│   ├── quay/   # 8  (organization, repository, robot, smoke)
│   ├── acs/    # 8  (admission, compliance, network, vulnerability)
│   ├── odf/    # 9  (block, cephhealth, file, object)
│   └── cnv/    # 7  (migration, network, storage, vm)
└── test-suites/                      # per-product runner assets, exec'd by scenarios via ${OTE__TS__DIR}
    ├── acm/cclm/acm-virt-bundle/{execute,verify,execute--return,verify--return,hub-spoke,hub-spoke--verify,hub-spoke--return,hub-spoke--verify--return}/
    ├── acm/policy-set/opp-bundle/deployment/
    ├── acm/policy-set/security-scan/ctr-img/acs/app-deployment/
    ├── acs/   cnv/   odf/
    └── quay/smoke/acs-odf/registry/
```

> `scenarios/` is embedded and drives the binary. `test-suites/` holds on-disk
> runner assets (scripts, configs) that scenario `command`s exec through the
> adapter-expanded `${OTE__TS__DIR}` placeholder; it is **not** embedded. Its
> runtime location is given by `OTE__TS__DIR` (see §9).

---

## 3. Components

Registered in `main.go` in this order; **ACM is first → it is the `default`
component** (used when `--component` is omitted). All others require
`--component`.

| Component identifier (`--component`) | Dir | Tests | Suites | Upstream reference (modeled, not pulled) |
|--------------------------------------|-----|-------|--------|------------------------------------------|
| `acm:layered-product:interop-test` (default) | `scenarios/acm/` | 27 | 33 | ACM / `RedHatQE`; OPP upgrade commands script; ACM+Virt CCLM step scripts |
| `quay:layered-product:interop-test` | `scenarios/quay/` | 8 | 10 | `quay/quay` web Playwright e2e |
| `acs:layered-product:interop-test` | `scenarios/acs/` | 8 | 7 | `stackrox/stackrox` qa-tests-backend |
| `odf:layered-product:interop-test` | `scenarios/odf/` | 9 | 7 | `red-hat-storage/ocs-ci` (pytest) |
| `cnv:layered-product:interop-test` | `scenarios/cnv/` | 7 | 7 | KubeVirt / OpenShift Virtualization |

`list components` prints these five.

---

## 4. Scenario JSON schema

File shape: `{ "scenarios": [ ScenarioSpec, ... ] }`.

| Field | Type | Req | Meaning / effect |
|-------|------|-----|------------------|
| `name` | string | ✅ | OTE test name; convention `[sig--<product>--<testArea>] description`. Must be unique across the whole binary. |
| `originalName` | string | | Previous name when a test is renamed; `./ote--interop update` refuses silent removals, so a rename records its old name here. |
| `product` | string | ✅ | Routes to a component. → tag `product`. |
| `category` | string | | Functional area. → tag `category`. |
| `labels` | []string | | Membership flags (scenario/depth/product): `OPP`, `ACM-VIRT`, `SMOKE`, `QUAY-E2E`, … |
| `tags` | map[string]string | | Arbitrary extra key/value tags, merged into the spec tags (e.g. `{"tier":"0","TestGroup":"policy-set/opp-bundle/deployment"}`). `product`/`category` are reserved and always win. |
| `lifecycle` | string | | `informing` or `blocking`. Real workflow tests are `blocking` (a failure fails the suite and gates CI); harness-wiring and installation probes are `informing` (reported, not gating). |
| `timeout` | string | | Go duration (`"30m"`); wraps the exec in a context timeout. |
| `include` | string | | CEL env gate (`platform=="aws"`); test runs only where true. |
| `command` | []string | ✅ | argv executed as a subprocess. |
| `env` | map[string]string | | Extra env for the subprocess. |
| `workDir` | string | | Subprocess working directory. |
| `skipIfEnvUnset` | []string | | Skip if any listed env var is unset. |

Example:

```json
{
  "name": "[sig--acm--upgrade] ACM subscription targets an upgrade channel",
  "product": "acm", "category": "acm--upgrade",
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
3. Expands the `${OTE__TS__DIR}` placeholder in `command` args and
   `workDir` (nothing else: other `$` expressions reach the child verbatim),
   then `exec.CommandContext(command[0], command[1:]...)` with
   `cmd.Dir = workDir`, `cmd.Env = os.Environ()` + `env` + the resolved
   `OTE__TS__DIR`; combined stdout/stderr captured into `Output`, capped at
   10 MB.
4. Exit `0` → `passed`; exit `200` → `skipped`; any other non‑zero → `failed`
   (error recorded). On timeout the process group gets SIGTERM first and
   SIGKILL after a grace period, so script TERM/EXIT traps can run.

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
| Scenario / bundle | **label** | `OPP`, `ACM-VIRT`, `CCLM-2SPOKE`, `CCLM-HUB-SPOKE`, `CCLM-PREFLIGHT`, plus product markers `QUAY-E2E`/`ACS-E2E`/`ODF-E2E`/`CNV-E2E` | `labels.exists(l, l=="OPP")` |
| Depth | **label** | `SMOKE` | `labels.exists(l, l=="SMOKE")` |

- **Tags** = key/value (dimensions with values).
- **Labels** = flat, stackable membership flags (a test can be `OPP` **and**
  `SMOKE`).
- A **suite** = named CEL qualifiers (OR'd). `AddSuite` auto‑ANDs a
  `source == "<component-id>"` guard so a suite only selects its own component's
  tests.
- Combine axes with `&&` in one qualifier (e.g. `acm/policy-smoke`).
- `preset//acm//cclm--2spoke`, `preset//acm//cclm--hub-spoke`, `label//CCLM-2SPOKE`, `label//CCLM-HUB-SPOKE`, `tag//acm//category//acm--cclm-2spoke`, and `tag//acm//category//acm--cclm-hub-spoke` set `Parallelism` to 1. On the pinned OTE runner (`openshift-tests-extension` @ `8782e72e5a1f`), `run-suite` sets `concurrency = min(max-concurrency, Parallelism)`, so `1` means a single worker. The scheduler keeps the filtered-spec queue in catalog order and always dispatches the first runnable entry; with one worker that is strict catalog order (2-spoke: execute → verify → execute--return → verify--return; hub-spoke: execute → verify → return → verify--return). CI invokes `ote--interop run-suite` (not a separate origin scheduler). Each leg also writes `${SHARED_DIR}/ote-cclm-<leg>.ok` and the next leg refuses to start unless that marker exists (defense in depth if order ever broke). Other suites leave parallelism at 0 (uncapped → default `--max-concurrency`). Cutover jobs use the CCLM presets (not `tag//acm//product//acm`); that product suite can still select CCLM legs under default concurrency.
CEL variables: `source`, `name`, `originalName`, `labels` (list), `tags` (map),
`codeLocations` (list).

---

## 7. Suites reference (qualifiers shown without the auto `source==` guard)

Suite names are the full OTE identifiers `list suites` prints: curated presets
are registered in `main.go` as `preset//<product>//<name>`, and every tag and
label axis is auto-discovered from the loaded scenarios at runtime as
`tag//<product>//<key>//<value>` and `label//<name>`. Pass these names to
`--suite` / `run-suite`.

### ACM — `acm:layered-product:interop-test` (33 suites, 27 tests)
| Suite | Qualifier |
|-------|-----------|
| `label//ACM-VIRT` | `labels.exists(l, l=="ACM-VIRT")` |
| `label//OPP` | `labels.exists(l, l=="OPP")` |
| `label//SMOKE` | `labels.exists(l, l=="SMOKE")` |
| `label//CCLM-2SPOKE` | `labels.exists(l, l=="CCLM-2SPOKE")`; parallelism 1 |
| `label//CCLM-HUB-SPOKE` | `labels.exists(l, l=="CCLM-HUB-SPOKE")`; parallelism 1 |
| `label//CCLM-PREFLIGHT` | `labels.exists(l, l=="CCLM-PREFLIGHT")` |
| `preset//acm//cclm--2spoke` | curated in `main.go`; parallelism 1; catalog order execute → verify → execute--return → verify--return |
| `preset//acm//cclm--hub-spoke` | curated in `main.go`; parallelism 1; catalog order hub-spoke → hub-spoke--verify → hub-spoke--return → hub-spoke--verify--return |
| `preset//acm//opp` | curated in `main.go` (product-scoped qualifier added at registration) |
| `preset//acm//policy--smoke` | curated in `main.go` (product-scoped qualifier added at registration) |
| `tag//acm//TestGroup//cclm/acm-virt-bundle/execute` | `"TestGroup" in tags && tags["TestGroup"] == "cclm/acm-virt-bundle/execute"` |
| `tag//acm//TestGroup//cclm/acm-virt-bundle/execute--return` | `"TestGroup" in tags && tags["TestGroup"] == "cclm/acm-virt-bundle/execute--return"` |
| `tag//acm//TestGroup//cclm/acm-virt-bundle/hub-spoke` | `"TestGroup" in tags && tags["TestGroup"] == "cclm/acm-virt-bundle/hub-spoke"` |
| `tag//acm//TestGroup//cclm/acm-virt-bundle/hub-spoke--verify` | `"TestGroup" in tags && tags["TestGroup"] == "cclm/acm-virt-bundle/hub-spoke--verify"` |
| `tag//acm//TestGroup//cclm/acm-virt-bundle/hub-spoke--return` | `"TestGroup" in tags && tags["TestGroup"] == "cclm/acm-virt-bundle/hub-spoke--return"` |
| `tag//acm//TestGroup//cclm/acm-virt-bundle/hub-spoke--verify--return` | `"TestGroup" in tags && tags["TestGroup"] == "cclm/acm-virt-bundle/hub-spoke--verify--return"` |
| `tag//acm//TestGroup//cclm/acm-virt-bundle/verify` | `"TestGroup" in tags && tags["TestGroup"] == "cclm/acm-virt-bundle/verify"` |
| `tag//acm//TestGroup//cclm/acm-virt-bundle/verify--return` | `"TestGroup" in tags && tags["TestGroup"] == "cclm/acm-virt-bundle/verify--return"` |
| `tag//acm//TestGroup//utils` | `"TestGroup" in tags && tags["TestGroup"] == "utils"` |
| `tag//acm//category//acm--cclm-2spoke` | `tags["category"] == "acm--cclm-2spoke"`; parallelism 1 |
| `tag//acm//category//acm--cclm-hub-spoke` | `tags["category"] == "acm--cclm-hub-spoke"`; parallelism 1 |
| `tag//acm//category//acm--cnv` | `tags["category"] == "acm--cnv"` |
| `tag//acm//category//acm--hub` | `tags["category"] == "acm--hub"` |
| `tag//acm//category//acm--storage` | `tags["category"] == "acm--storage"` |
| `tag//acm//TestGroup//policy-set/opp-bundle/deployment` | `"TestGroup" in tags && tags["TestGroup"] == "policy-set/opp-bundle/deployment"` |
| `tag//acm//TestGroup//policy-set/security-scan/ctr-img/acs/app-deployment` | `"TestGroup" in tags && tags["TestGroup"] == "policy-set/security-scan/ctr-img/acs/app-deployment"` |
| `tag//acm//category//acm--e2e` | `tags["category"] == "acm--e2e"` |
| `tag//acm//category//acm--gre` | `tags["category"] == "acm--gre"` |
| `tag//acm//category//acm--lifecycle` | `tags["category"] == "acm--lifecycle"` |
| `tag//acm//category//acm--policy` | `tags["category"] == "acm--policy"` |
| `tag//acm//category//acm--policy-set` | `tags["category"] == "acm--policy-set"` |
| `tag//acm//category//acm--upgrade` | `tags["category"] == "acm--upgrade"` |
| `tag//acm//owner//interop-qe` | `"owner" in tags && tags["owner"] == "interop-qe"` |
| `tag//acm//product//acm` | `tags["product"] == "acm"` |
| `tag//acm//tier//0` | `"tier" in tags && tags["tier"] == "0"` |

### Quay — `quay:layered-product:interop-test` (10 suites, 5 tests)
| Suite | Qualifier |
|-------|-----------|
| `label//OPP` | `labels.exists(l, l=="OPP")` |
| `label//QUAY-E2E` | `labels.exists(l, l=="QUAY-E2E")` |
| `label//SMOKE` | `labels.exists(l, l=="SMOKE")` |
| `preset//quay//opp` | curated in `main.go` (product-scoped qualifier added at registration) |
| `tag//quay//TestGroup//smoke/acs-odf/registry` | `"TestGroup" in tags && tags["TestGroup"] == "smoke/acs-odf/registry"` |
| `tag//quay//category//quay--organization` | `tags["category"] == "quay--organization"` |
| `tag//quay//category//quay--repository` | `tags["category"] == "quay--repository"` |
| `tag//quay//category//quay--robot` | `tags["category"] == "quay--robot"` |
| `tag//quay//category//quay--smoke` | `tags["category"] == "quay--smoke"` |
| `tag//quay//product//quay` | `tags["product"] == "quay"` |

### ACS — `acs:layered-product:interop-test` (7 suites, 8 tests)
| Suite | Qualifier |
|-------|-----------|
| `label//ACS-E2E` | `labels.exists(l, l=="ACS-E2E")` |
| `label//SMOKE` | `labels.exists(l, l=="SMOKE")` |
| `tag//acs//category//acs--admission` | `tags["category"] == "acs--admission"` |
| `tag//acs//category//acs--compliance` | `tags["category"] == "acs--compliance"` |
| `tag//acs//category//acs--network` | `tags["category"] == "acs--network"` |
| `tag//acs//category//acs--vulnerability` | `tags["category"] == "acs--vulnerability"` |
| `tag//acs//product//acs` | `tags["product"] == "acs"` |

### ODF — `odf:layered-product:interop-test` (7 suites, 8 tests)
| Suite | Qualifier |
|-------|-----------|
| `label//ODF-E2E` | `labels.exists(l, l=="ODF-E2E")` |
| `label//SMOKE` | `labels.exists(l, l=="SMOKE")` |
| `tag//odf//category//odf--block` | `tags["category"] == "odf--block"` |
| `tag//odf//category//odf--cephhealth` | `tags["category"] == "odf--cephhealth"` |
| `tag//odf//category//odf--file` | `tags["category"] == "odf--file"` |
| `tag//odf//category//odf--object` | `tags["category"] == "odf--object"` |
| `tag//odf//product//odf` | `tags["product"] == "odf"` |

### CNV — `cnv:layered-product:interop-test` (7 suites, 7 tests)
| Suite | Qualifier |
|-------|-----------|
| `label//CNV-E2E` | `labels.exists(l, l=="CNV-E2E")` |
| `label//SMOKE` | `labels.exists(l, l=="SMOKE")` |
| `tag//cnv//category//cnv--migration` | `tags["category"] == "cnv--migration"` |
| `tag//cnv//category//cnv--network` | `tags["category"] == "cnv--network"` |
| `tag//cnv//category//cnv--storage` | `tags["category"] == "cnv--storage"` |
| `tag//cnv//category//cnv--vm` | `tags["category"] == "cnv--vm"` |
| `tag//cnv//product//cnv` | `tags["product"] == "cnv"` |

> Optional tags (everything except the always-present `product` and `category`)
> must be guarded in hand-written qualifiers, e.g.
> `"TestGroup" in tags && tags["TestGroup"] == "…"`, because a bare
> `tags["TestGroup"] == …` errors with `no such key: TestGroup` on specs that
> lack it. The auto-discovered `tag//` suites add the guard themselves.

---

## 8. Full test catalog (current snapshot — 55 tests)

Format: `category | labels | name` (custom tags in trailing parentheses).
Generated from `./ote--interop list tests` at this head. Real workflow tests
(the `ote.sh` and playwright runners) are `blocking`; the harness-wiring and
installation probes are `informing`.

### ACM (27)
```
acm--cclm-2spoke	CCLM-2SPOKE	[sig--acm--cclm-2spoke] Two-spoke execute   (TestGroup=cclm/acm-virt-bundle/execute)
acm--cclm-2spoke	CCLM-2SPOKE	[sig--acm--cclm-2spoke] Two-spoke verify   (TestGroup=cclm/acm-virt-bundle/verify)
acm--cclm-2spoke	CCLM-2SPOKE	[sig--acm--cclm-2spoke] Two-spoke execute return   (TestGroup=cclm/acm-virt-bundle/execute--return)
acm--cclm-2spoke	CCLM-2SPOKE	[sig--acm--cclm-2spoke] Two-spoke verify return   (TestGroup=cclm/acm-virt-bundle/verify--return)
acm--cclm-hub-spoke	CCLM-HUB-SPOKE	[sig--acm--cclm-hub-spoke] Hub-spoke execute   (TestGroup=cclm/acm-virt-bundle/hub-spoke)
acm--cclm-hub-spoke	CCLM-HUB-SPOKE	[sig--acm--cclm-hub-spoke] Hub-spoke verify   (TestGroup=cclm/acm-virt-bundle/hub-spoke--verify)
acm--cclm-hub-spoke	CCLM-HUB-SPOKE	[sig--acm--cclm-hub-spoke] Hub-spoke execute return   (TestGroup=cclm/acm-virt-bundle/hub-spoke--return)
acm--cclm-hub-spoke	CCLM-HUB-SPOKE	[sig--acm--cclm-hub-spoke] Hub-spoke verify return   (TestGroup=cclm/acm-virt-bundle/hub-spoke--verify--return)
acm--cnv	CCLM-PREFLIGHT	[sig--acm--cnv] OpenShift Virtualization CSV is installed   (TestGroup=utils)
acm--e2e	OPP,SMOKE	[sig--acm--e2e] ACM e2e harness is wired
acm--e2e	OPP	[sig--acm--e2e] a managed cluster exists
acm--e2e	ACM-VIRT	[sig--acm--e2e] the KubeVirt operator is installed
acm--gre	OPP,SMOKE	[sig--acm--gre] ACM GRE harness is wired
acm--gre	OPP	[sig--acm--gre] GRE reporting harness is wired
acm--hub	CCLM-PREFLIGHT	[sig--acm--hub] MultiClusterHub is Running   (TestGroup=utils)
acm--lifecycle	OPP,SMOKE	[sig--acm--lifecycle] lifecycle harness is wired
acm--lifecycle	OPP	[sig--acm--lifecycle] a managed cluster exists
acm--policy-set	OPP,SMOKE	[sig--acm--policy-set] policy-set harness is wired   (TestGroup=policy-set/opp-bundle/deployment)
acm--policy-set	OPP	[sig--acm--policy-set] PolicySet applies grouped policies   (TestGroup=policy-set/opp-bundle/deployment)
acm--policy-set	OPP	[sig--acm--policy-set] Security scan of container images in ACS app deployment   (TestGroup=policy-set/security-scan/ctr-img/acs/app-deployment)
acm--policy	OPP,SMOKE	[sig--acm--policy] ACM policy harness is wired
acm--policy	OPP	[sig--acm--policy] ACM governance policy framework is installed
acm--policy	ACM-VIRT	[sig--acm--policy] VirtualMachine governance harness is wired
acm--storage	CCLM-PREFLIGHT	[sig--acm--storage] StorageCluster is Ready   (TestGroup=utils)
acm--upgrade	OPP,SMOKE	[sig--acm--upgrade] ACM upgrade harness is wired   (owner=interop-qe, tier=0)
acm--upgrade	OPP	[sig--acm--upgrade] ACM subscription has a channel set
acm--upgrade	OPP	[sig--acm--upgrade] MultiClusterHub status phase is Running
```

### QUAY (5)
```
quay--organization	OPP,QUAY-E2E	[sig--quay--organization] organization harness is wired
quay--repository	OPP,QUAY-E2E,SMOKE	[sig--quay--repository] Quay web e2e harness is wired
quay--repository	OPP,QUAY-E2E	[sig--quay--repository] create and browse a repository
quay--robot	OPP,QUAY-E2E	[sig--quay--robot] robot-account harness is wired
quay--smoke	OPP,SMOKE	[sig--quay--smoke] Quay registry integration with ACS and ODF   (TestGroup=smoke/acs-odf/registry)
```

### ACS (8)
```
acs--admission	ACS-E2E,SMOKE	[sig--acs--admission] admission harness is wired
acs--admission	ACS-E2E	[sig--acs--admission] admission enforcement harness is wired
acs--compliance	ACS-E2E,SMOKE	[sig--acs--compliance] compliance harness is wired
acs--compliance	ACS-E2E	[sig--acs--compliance] compliance scan harness is wired
acs--network	ACS-E2E	[sig--acs--network] network graph harness is wired
acs--network	ACS-E2E	[sig--acs--network] network policy simulation harness is wired
acs--vulnerability	ACS-E2E,SMOKE	[sig--acs--vulnerability] ACS e2e harness is wired
acs--vulnerability	ACS-E2E	[sig--acs--vulnerability] Scanner reports image vulnerabilities
```

### ODF (8)
```
odf--block	ODF-E2E,SMOKE	[sig--odf--block] block harness is wired
odf--block	ODF-E2E	[sig--odf--block] RBD storage class is available
odf--cephhealth	ODF-E2E,SMOKE	[sig--odf--cephhealth] ODF e2e harness is wired
odf--cephhealth	ODF-E2E	[sig--odf--cephhealth] Ceph cluster reports HEALTH_OK
odf--file	ODF-E2E	[sig--odf--file] CephFS storage class is available
odf--file	ODF-E2E	[sig--odf--file] CephFS harness is wired
odf--object	ODF-E2E,SMOKE	[sig--odf--object] object harness is wired
odf--object	ODF-E2E	[sig--odf--object] ObjectBucketClaim CRD is installed
```

### CNV (7)
```
cnv--migration	CNV-E2E	[sig--cnv--migration] live migration harness is wired
cnv--network	CNV-E2E,SMOKE	[sig--cnv--network] network harness is wired
cnv--network	CNV-E2E	[sig--cnv--network] secondary network attachment API is installed
cnv--storage	CNV-E2E,SMOKE	[sig--cnv--storage] storage harness is wired
cnv--storage	CNV-E2E	[sig--cnv--storage] DataVolume CRD is installed
cnv--vm	CNV-E2E,SMOKE	[sig--cnv--vm] CNV e2e harness is wired
cnv--vm	CNV-E2E	[sig--cnv--vm] a VirtualMachine reports phase Running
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
- Other targets: `make clean`, `make test` (Go unit tests), `make test-suite`
  (cluster-facing smoke run), `make list`, `make validate`.

**Runtime assets (`OTE__TS__DIR`):** the Makefile exports
`OTE__TS__DIR ?= $(CURDIR)/test-suites` (override with `make OTE__TS__DIR=/path …`).
It's the base directory where `test-suites/<product>/…` runner assets are expected
at runtime; scenario `command`/`workDir` reference it (e.g.
`${OTE__TS__DIR}/acm/policy-set/opp-bundle/deployment`). In CI the image
should copy `test-suites/` to that path. Only `make`-driven runs inherit the
export — for a direct `./ote--interop` run, export it in your shell.

**go.mod note:** pins a published `openshift-eng/openshift-tests-extension`
pseudo-version; there is no local `replace`, so the tree is CI-cloneable.

---

## 10. CLI usage

Verbs: `info`, `list`, `run-suite`, `run-test`, `update`, `images`.
All except `list components` operate on one component (default = ACM).

```bash
./ote--interop list components

# metadata / catalog for a component
./ote--interop info        --component acs:layered-product:interop-test
./ote--interop list suites --component cnv:layered-product:interop-test
./ote--interop list tests  --component odf:layered-product:interop-test --output names

# list by suite (names come from `list suites`)
./ote--interop list tests  --component acm:layered-product:interop-test --suite label//SMOKE --output names
./ote--interop list tests  --component acm:layered-product:interop-test --suite tag//acm//category//acm--policy-set --output names

# run
./ote--interop run-suite tag//acm//category//acm--lifecycle             # ACM = default component
./ote--interop run-suite preset//quay//opp  --component quay:layered-product:interop-test
./ote--interop run-test  "[sig--cnv--vm] CNV e2e harness is wired" --component cnv:layered-product:interop-test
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
| Add a test | Add a `ScenarioSpec` to `scenarios/<product>/<testArea>.json` (new file for a new area); `make build`. |
| Add a label (e.g. `OPP`) | Add the string to the scenarios' `labels` (a `label//…` suite is auto-discovered); optionally add a curated `preset//<product>//…` suite in `main.go`; `make build`. |
| Add a functional area | New `category` value in JSON (a `tag//<product>//category//<new>` suite is auto-discovered); `make build`. |
| Add a product | New `scenarios/<new>/<testArea>.json` files; add `<new>` to `//go:embed` in `embed.go`; add the extension + curated presets in `main.go`; `make build`. |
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

- [x] Pin a published OTE version in `go.mod` (no local `replace`;
      CI-cloneable).
- [ ] Adopt `ote update` snapshots — intentionally not adopted: no build
      check and no checked-in `.openshift-tests-extension/*.json` guards,
      because retiring a test from an accepted baseline would require
      hard-coding its name in `main.go`. The startup product check and
      `list tests` for the suite a CI job runs cover the verification needs.
- [ ] Replace the remaining placeholder `command`s with real upstream runners
      (the Quay/ACS/ODF registry, ACM policy-set deployment and ACS
      app-deployment scenarios already run real `ote.sh` scripts).
- [x] CI packaging: `images/Dockerfile.ci` builds the image from the
      repository-root context; the `openshift/release` ci-operator + Prow
      wiring is tracked separately.
- [x] `OWNERS` per the external-repo conventions.
- [x] Custom JSON tags beyond `product`/`category` (the `tags` field) — **done**.
- [x] Wire `test-suites/<product>/…` into scenario `command`/`workDir` via
      `OTE__TS__DIR`, and copy `test-suites/` into the CI image.

---

*Snapshot generated from the live binary: 5 components, 55 tests, 64 suites.*
