# Implementation

This module is the ACM+Virt OTE binary. Catalogs live in `scenarios/` and launchers live in `test-suites/`. `pkg/adapter` only parses a scenario and execs its command.

## Module

The Go module path is `github.com/RedHatQE/interop-testing/interop/test/ote`. The extension registered with `openshift-tests` is `acm-virt:external:acm-virt-tests`. Suite names are `acm-virt/cclm/all` (45m), `acm-virt/cclm/smoke` (10m), `acm-virt/cclm-2spoke/all` (90m), and `acm-virt/cnv-upgrade/all` (4h).

Environment variables match the names exported by the ACM+Virt steps (`MTV__HS__MIGRATION_TIMEOUT`, `P2P__DEST__KUBECONFIG`, `P2P__CCLM__DEBUG_MODE`). `CCLM__CASE`, `CCLM__RESULTS_DIR`, and `CNV__UPGRADE_DEBUG` are set by this binary.

The adapter redacts the combined stdout and stderr it records. `P2P__CCLM__DEBUG_MODE=true` and `CNV__UPGRADE_DEBUG=true` turn on xtrace. The default leaves it off.

`images/Dockerfile.ci` builds `./cmd/acm-virt-tests`, copies it to `/usr/bin/openshift-tests-extension`, and runs `gzip -f -k` so the image contains `/usr/bin/openshift-tests-extension.gz`. That is the path `--extension-local-binaries` scans. The build context is this directory.

## Catalogs

`cmd/acm-virt-tests/main.go` loads `scenarios/acm`, then `scenarios/cnv`, and registers every `SMOKE` scenario before any other scenario.

| File | Contents |
|---|---|
| `scenarios/acm/scenarios.json` | ACM hub smoke, OCS storage smoke, hub-spoke, hub-spoke verify, two-spoke forward, return, and both verify legs |
| `scenarios/cnv/scenarios.json` | CNV installed checks, then the OpenShift Virtualization upgrade scenario |

Tags select the suite. The OCS checks are ACM+Virt smoke. ODF does not emit JUnit for this binary.

## Launchers

`test-suites/embed.go` embeds the ACM and CNV trees. Scenario `args` use `${INTEROP_SCRIPTS_DIR}/` plus the path relative to `test-suites/`.

Hub-spoke and its verify cases share `test-suites/acm/cclm/acm-virt-bundle/hub-spoke/ote.sh`. The four two-spoke legs share `test-suites/acm/cclm/acm-virt-bundle/two-spokes/ote.sh`. `CCLM__CASE` selects the recorded result, so those scripts run the migration once per pod. The OCS checks live under `test-suites/acm/cclm/acm-virt-bundle/smoke/`.
