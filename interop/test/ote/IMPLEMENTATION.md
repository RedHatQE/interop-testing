# Implementation

This module is the ACM+Virt OTE binary. Catalogs live in `scenarios/` and launchers live in `test-suites/`. `pkg/adapter` parses a scenario and execs its command. It does not branch on product.

The binary name stays `acm-virt-tests`. The module path stays `github.com/RedHatQE/interop-testing/interop/test/ote`. Quay, ACS, and ODF are not registered here.

## Components

`cmd/acm-virt-tests/main.go` registers two layered-product extensions, in this order:

| Component | Owns |
|---|---|
| `acm:layered-product:interop-test` | The CCLM bundle: hub-spoke, two-spoke, and their smoke checks |
| `cnv:layered-product:interop-test` | The OpenShift Virtualization upgrade, plus the spoke-1 checks that must run before it |

ACM is registered first, so `info` and `list` without `--component` show the ACM component. The CNV suites need `--component cnv:layered-product:interop-test`.

A scenario that carries both an ACM suite label and a CNV suite label is added to both components. Each copy sets `tags["product"]` to the component that owns it. Spoke-1 OCS and spoke-1 CNV are the shared checks.

## Suites

Curated suites are the only ones written in Go. The `preset//<product>//` prefix is added at registration. Each preset uses parallelism 1. `run-suite` copies the suite timeout onto a spec only when that spec omits `timeout`, so the suite value is also the published ceiling.

| Suite | Timeout | Selects |
|---|---|---|
| `preset//acm//cclm` | 45m | `acm-virt-cclm` |
| `preset//acm//cclm--smoke` | 10m | `SMOKE` and `acm-virt-cclm` |
| `preset//acm//cclm-2spoke` | 90m | `acm-virt-cclm-2spoke` |
| `preset//cnv//upgrade` | 4h | `acm-virt-cnv-upgrade` |

Every other suite is discovered from the loaded specs:

- `tag//<product>//<key>//<value>` for each non-empty tag, including `category` and `TestGroup`
- `label//<label>` for each label

`product`, `category`, and `TestGroup` are always set. An omitted category or test group is an empty string, so a preset can compare the tag without an existence check. `category` uses `--` between parts (`acm--cclm`, `cnv--upgrade`). `TestGroup` is the launcher directory under `test-suites/`.

Smoke specs are registered before the other specs. With parallelism 1, that listed order is the order `openshift-tests` runs.

## Catalogs

`scenarios/embed.go` embeds `scenarios/acm` and `scenarios/cnv`. `main.go` walks every `*.json` file in those directories.

| File | Contents |
|---|---|
| `scenarios/acm/smoke.json` | ACM hub and OCS storage smoke |
| `scenarios/acm/hub-spoke.json` | Hub-spoke migration and verify |
| `scenarios/acm/two-spokes.json` | Two-spoke forward, return, and both verify legs |
| `scenarios/cnv/smoke.json` | CNV installed checks |
| `scenarios/cnv/upgrade.json` | OpenShift Virtualization upgrade |

The OCS checks are ACM+Virt smoke. ODF does not emit JUnit for this binary.

## Launchers

`test-suites/embed.go` embeds the ACM and CNV trees. A scenario `args` entry uses `${OTE__TS__DIR}/` plus the path relative to `test-suites/`. The adapter expands that variable before it starts the process.

`OTE__TS__DIR` is resolved in this order:

1. The environment variable, when it names a directory.
2. `test-suites` next to the executable.
3. The embedded tree, extracted to a temp directory and removed when the process exits.

Hub-spoke and its verify cases share `test-suites/acm/cclm/acm-virt-bundle/hub-spoke/ote.sh`. The four two-spoke legs share `test-suites/acm/cclm/acm-virt-bundle/two-spokes/ote.sh`. `CCLM__CASE` selects the recorded result, so the first process runs the migration once per pod and later processes exit with the recorded code. A case with no record exits 1. A check that returns 77 is recorded as skip (200). Results default to `/tmp/cclm-ote-results` and `/tmp/cclm-2spoke-ote-results`. Delete that directory before a local rerun.

The upgrade launcher is `test-suites/cnv/upgrade/ote.sh`. It runs one pytest `--upgrade=cnv` session.

## Environment and output

Names exported by the ACM+Virt steps stay as they are: `MTV__HS__MIGRATION_TIMEOUT`, `P2P__DEST__KUBECONFIG`, `P2P__CCLM__DEBUG_MODE`. Names this binary sets itself use the same double-underscore form: `CCLM__CASE`, `CCLM__RESULTS_DIR`, `CNV__UPGRADE_DEBUG`, `OTE__TS__DIR`.

`P2P__CCLM__DEBUG_MODE=true` and `CNV__UPGRADE_DEBUG=true` turn on xtrace. The default leaves it off. The adapter redacts URLs, addresses, hostnames, kubeconfig paths, and credentials from the combined stdout and stderr before the result is stored.

## Image

`images/Dockerfile.ci` builds `./cmd/acm-virt-tests` and does both of these:

- Copies the binary to `/usr/bin/openshift-tests-extension` and gzips it. `--extension-local-binaries` scans `/usr/bin/openshift-tests-extension.gz`.
- Copies `test-suites/` to `/home/ote/test-suites` and sets `OTE__TS__DIR` to that path.

The build context is this directory. The test step container still supplies `SHARED_DIR`, `ARTIFACT_DIR`, `BW_PATH` (`/bw`), `oc`, and the openshift-virtualization-tests checkout. That wiring is the follow-up openshift/release change.
