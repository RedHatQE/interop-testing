# Test suites

Each directory under `test-suites/` is a launcher. `embed.go` embeds the tree, and a scenario names one file through `${INTEROP_SCRIPTS_DIR}/<path-from-here>`.

A launcher can back many scenarios. `envVars` in the scenario tells the script which case it is. `CCLM__CASE` does that for the CCLM scripts. `SPOKE_INDEX` does that for the smoke checks.

| Path | Used by |
|---|---|
| `acm/cclm/acm-virt-bundle/hub-spoke/ote.sh` | Hub-spoke migration and verify scenarios |
| `acm/cclm/acm-virt-bundle/two-spokes/ote.sh` | Two-spoke forward, return, and both verify legs |
| `acm/cclm/acm-virt-bundle/smoke/` | ACM, CNV, and OCS health checks |
| `cnv/upgrade/ote.sh` | OpenShift Virtualization upgrade pytest |

These directories are the ACM and CNV launchers used by the ACM+Virt suites. The OCS storage check is one of the smoke scripts under `acm/cclm/acm-virt-bundle/smoke/`.
