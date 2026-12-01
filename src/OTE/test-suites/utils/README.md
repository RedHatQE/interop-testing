# Test Utilities

Reusable scripts for common test operations. These utilities follow the Best Practices pattern and can be called from scenario JSON files.

## Available Utils

### `check-harness.sh <harness-name>`
Verifies a test harness is wired (placeholder for framework verification).

**Usage in scenarios.json:**
```json
{
  "command": ["bash", "${OTE__TS__DIR}/utils/check-harness.sh", "acm-upgrade"]
}
```

### `check-resource-status.sh <resource-type> <expected-status> [namespace]`
Checks if a Kubernetes resource has the expected status.

**Usage in scenarios.json:**
```json
{
  "command": ["bash", "${OTE__TS__DIR}/utils/check-resource-status.sh", "multiclusterhub", "Running"]
}
```

### `check-crd-exists.sh <crd-name>`
Verifies a CRD exists in the cluster.

**Usage in scenarios.json:**
```json
{
  "command": ["bash", "${OTE__TS__DIR}/utils/check-crd-exists.sh", "policies.policy.open-cluster-management.io"]
}
```

## Best Practices

- All utils follow bash errexit pattern (`set -euo pipefail`)
- Utils are modular and reusable
- Utils take parameters instead of hardcoding values
- Utils output success messages for clarity
- Utils use `${OTE__TS__DIR}` for portability
