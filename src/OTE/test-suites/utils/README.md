# OTE Utility Scripts

Reusable test utility scripts referenced by scenario JSON files via `${OTE__TS__DIR}/utils/`.

## Available Scripts

| Script | Purpose | Usage Example |
|--------|---------|---------------|
| `check-harness.sh` | Verify test harness is wired correctly | `check-harness.sh acm-policy` |
| `check-crd-exists.sh` | Verify a CRD is installed | `check-crd-exists.sh policysets.policy.open-cluster-management.io` |
| `check-resource-status.sh` | Check K8s resource status/readiness | `check-resource-status.sh deployment my-app default` |
| `check-resource-exists.sh` | Verify a resource exists via oc get | `check-resource-exists.sh "managedclusters -o name"` |
| `check-csv-exists.sh` | Verify CSV exists matching pattern | `check-csv-exists.sh kubevirt` |

## Usage in Scenarios

```json
{
  "name": "[sig--acm--e2e] ACM managed cluster import workflow succeeds",
  "command": [
    "bash",
    "${OTE__TS__DIR}/utils/check-resource-exists.sh",
    "managedclusters -o name"
  ]
}
```

## Exit Codes

All scripts follow OTE conventions:
- `0` = test passed
- `2` = test skipped
- Other = test failed

## Best Practices

- **No inline bash -c**: Always use utils scripts instead of `["bash", "-c", "..."]`
- **Reusable**: Extract common patterns into new utils scripts
- **Documented**: Add new scripts to this README
- **Testable**: Scripts should be runnable standalone for debugging
