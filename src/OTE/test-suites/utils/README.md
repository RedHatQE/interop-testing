# OTE Utility Scripts

Reusable test utility scripts referenced by scenario JSON files via `${OTE__TS__DIR}/utils/`.

## Available Scripts

| Script | Purpose | Usage Example |
|--------|---------|---------------|
| `check-harness.sh` | Verify generic prerequisites (oc present, cluster reachable, suite assets present) | `check-harness.sh acm-policy` |
| `check-crd-exists.sh` | Verify a CRD is installed | `check-crd-exists.sh policysets.policy.open-cluster-management.io` |
| `check-resource-status.sh` | Check K8s resource status phase | `check-resource-status.sh pods Running default` |
| `check-resource-field.sh` | Check a K8s resource field equals a value | `check-resource-field.sh cephcluster "{.status.ceph.health}" HEALTH_OK openshift-storage` |
| `check-resource-exists.sh` | Verify a resource exists via oc get | `check-resource-exists.sh managedclusters -o name` |
| `check-csv-exists.sh` | Verify CSV exists matching pattern | `check-csv-exists.sh kubevirt` |
| `roll-deployment-to-digest.sh` | Sourced library (not a command): roll a Deployment to a specific image digest and verify the ready pods run it; used by scenario runners for the build-to-deployment correspondence check | source it, then `RollDeploymentToDigest <namespace> <deployment> <digest> <timeoutSeconds>` |

## Usage in Scenarios

```json
{
  "name": "[sig--acm--e2e] a managed cluster exists",
  "command": [
    "bash",
    "${OTE__TS__DIR}/utils/check-resource-exists.sh",
    "managedclusters -o name"
  ]
}
```

## Exit Codes

The check scripts exit 0 on pass and nonzero on fail, typically 1. Skipping is expressed at the runner level: `ote.sh` scripts exit 200 as the adapter skip signal, which does not itself create JUnit XML; scenario runners produce their JUnit reports separately through their own report generation, such as `GenerateJunit` and `RecordResult` in the `ote.sh` runners, and record skipped cases in JUnit XML (`<skipped>`).

## Best Practices

- **No inline bash -c**: Always use utils scripts instead of `["bash", "-c", "..."]`
- **Reusable**: Extract common patterns into new utils scripts
- **Documented**: Add new scripts to this README
- **Testable**: Scripts should be runnable standalone for debugging
- **Regression-tested**: `roll-deployment-to-digest.test.sh` runs the sourced
  roll helper against a mock oc (no cluster needed) and covers the
  rebuild-with-an-existing-pod case; run it with
  `bash src/OTE/test-suites/utils/roll-deployment-to-digest.test.sh` or via
  `make test` from `src/OTE`
