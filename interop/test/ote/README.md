# ACM+Virt OpenShift Tests Extension

`acm-virt-tests` is the binary `openshift-tests` runs for ACM+Virt hub-spoke CCLM, two-spoke CCLM, and OpenShift Virtualization upgrade. One image carries both catalogs. A job selects its suite by name. The suite selects scenarios by tag.

The binary does not install clusters and does not write JUnit. Install and prep steps stay in the job. `openshift-tests` records each scenario from the process result.

## Layout

```
interop/test/ote/
  cmd/acm-virt-tests/main.go          registers acm and cnv components
  pkg/adapter/                        execs a scenario; no product branches
  scenarios/acm/                      CCLM bundle catalogs, split by area
  scenarios/cnv/                      CNV install checks and the upgrade
  test-suites/acm/cclm/.../ote.sh     CCLM launchers
  test-suites/cnv/upgrade/ote.sh      upgrade launcher
  images/Dockerfile.ci                writes /usr/bin/openshift-tests-extension.gz
```

`scenarios/embed.go` embeds the ACM and CNV catalogs. `test-suites/embed.go` embeds the launcher tree. The built binary is still named `acm-virt-tests`.

## What runs in CI

`openshift-tests --extension-local-binaries` scans `/usr/bin/openshift-tests-extension.gz`. The image build compiles this module, copies `acm-virt-tests` to that path, and gzips it in place. The test step then runs `openshift-tests run <suite>`. `openshift-tests` unpacks the gzip and calls this binary:

1. `info` and `list tests` so the suite qualifier can filter scenarios.
2. `run-test <name>` once per selected scenario. Suites here use parallelism 1, so scenarios run one at a time in registration order.

| Job | `TEST_SUITE` |
|---|---|
| Hub-spoke CCLM | `preset//acm//cclm` |
| Hub-spoke smoke only | `preset//acm//cclm--smoke` |
| Two-spoke CCLM | `preset//acm//cclm-2spoke` |
| CNV upgrade | `preset//cnv//upgrade` |

A scenario timeout in JSON is the deadline the adapter enforces. `run-suite` copies the suite timeout onto a spec only when that spec omits `timeout`. `preset//acm//cclm` publishes 45m, the same value as the hub-spoke scenarios, so a runner that uses the suite value does not stop the migration owner at 10m.

## Order of files

`main.go` reads every JSON file under `scenarios/acm`, then `scenarios/cnv`. Scenarios tagged `SMOKE` are registered before the rest. Within each group the catalog order is preserved. The ACM component owns the CCLM bundle. The CNV component owns the upgrade. A spoke check that carries both labels is registered on both components.

For the hub-spoke suite that order is the hub and spoke-1 smoke checks, then the hub-spoke cases, then the verify cases. For two-spoke it is both spokes' smoke checks, then forward, return, and both verify legs. For upgrade it is the spoke-1 OCS and CNV checks, then the pytest scenario.

The adapter resolves `OTE__TS__DIR` and execs the scenario entrypoint. Exit `0` is pass, `200` is skip, and anything else is fail. A shell status of `2` is a failure. A timeout or cancel is a failure.

## How a scenario reaches a script

`args` is the path under `test-suites/`:

```json
{
  "name": "[sig--cnv--install] CNV installed on spoke-1",
  "entrypoint": "/bin/bash",
  "args": ["-c", "${OTE__TS__DIR}/acm/cclm/acm-virt-bundle/smoke/check-cnv-installed.sh"],
  "tags": ["SMOKE", "acm-virt-cclm", "acm-virt-cclm-2spoke", "acm-virt-cnv-upgrade"],
  "envVars": { "SPOKE_INDEX": "1" },
  "timeout": "5m"
}
```

| Catalog | Launcher | What distinguishes each case |
|---|---|---|
| `scenarios/acm` hub-spoke and verify | `test-suites/acm/cclm/acm-virt-bundle/hub-spoke/ote.sh` | `CCLM__CASE` |
| `scenarios/acm` two-spoke legs | `test-suites/acm/cclm/acm-virt-bundle/two-spokes/ote.sh` | `CCLM__CASE` |
| `scenarios/cnv` upgrade | `test-suites/cnv/upgrade/ote.sh` | One pytest `--upgrade=cnv` session |
| smoke checks | `test-suites/acm/cclm/acm-virt-bundle/smoke/check-*.sh` | `SPOKE_INDEX` selects the spoke. Unset checks the hub. |

CCLM cases share one migration. The first process takes a lock, runs the migration and verification once, and writes each case result. Later processes exit with the recorded code. A case with no record exits 1, because the owner stopped before it ran. An optional check that returns 77 is recorded as skip (200). Running one migration case runs the whole migration. Hub-spoke and two-spoke must each stay a single test step: the lock and result files are on that pod's `/tmp`. Delete `/tmp/cclm-ote-results` or `/tmp/cclm-2spoke-ote-results` before a local rerun.

The extension image carries only the binary. The test step container supplies `SHARED_DIR`, `ARTIFACT_DIR`, `BW_PATH` (`/bw`), `oc`, and the openshift-virtualization-tests checkout. That wiring is the follow-up openshift/release change.

A scenario can belong to several suites by carrying several tags. The same spoke-1 checks run in hub-spoke, two-spoke, and upgrade because their tags include all three.
