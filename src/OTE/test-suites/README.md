# Test Suites - Runtime Assets

This directory contains the **runtime test assets** (scripts, manifests, configs) referenced by scenarios in `../scenarios/`.

## Directory Structure

Each test is a **leaf directory** containing an `ote.sh` script:

```
test-suites/
├── utils/                 ← reusable utility scripts
│   ├── check-harness.sh
│   ├── check-resource-status.sh
│   ├── check-crd-exists.sh
│   ├── check-resource-exists.sh
│   ├── check-csv-exists.sh
│   └── README.md
├── acm/
│   └── policy-set/
│       ├── opp-bundle/
│       │   └── deployment/
│       │       └── ote.sh          ← test runner script
│       └── security-scan/
│           └── ctr-img/
│               └── acs/
│                   └── app-deployment/
│                       └── ote.sh
├── acs/
├── cnv/
├── odf/
└── quay/
    └── smoke/
        └── acs-odf/
            └── registry/
                └── ote.sh
```

## Naming Convention

**Use `ote.sh` for all test scripts** (not duplicated long names).

✅ **Correct:**
```
deployment/
└── ote.sh
```

❌ **Avoid (duplication):**
```
deployment/
├── interop-acm-policy-set-opp-bundle-deployment-commands.sh
└── interop-acm-policy-set-opp-bundle-deployment-ref.yaml
```

**Rationale:** The directory path already encodes the test identity. Using the same script name (`ote.sh`) eliminates duplication and follows DRY principles.

## Wiring Scenarios to Test Suites

Scenarios reference test-suites via `workDir` and `command`:

```json
{
  "name": "[sig-acm-policy-set] PolicySet applies grouped policies",
  "product": "acm",
  "category": "acm-policy-set",
  "workDir": "${OTE__TS__DIR}/acm/policy-set/opp-bundle/deployment",
  "command": ["bash", "ote.sh"],
  "skipIfEnvUnset": ["KUBECONFIG"]
}
```

## Runtime Environment

**`OTE__TS__DIR`** must point to this directory at runtime:

```bash
# Local development
export OTE__TS__DIR="/home/user/ote-interop/test-suites"
make test

# CI (Dockerfile.ci should copy test-suites to this location)
COPY test-suites /opt/ote/test-suites
ENV OTE__TS__DIR=/opt/ote/test-suites
```

`OTE__TS__DIR` resolution, in order:

1. A scenario-level `env` override (`OTE__TS__DIR` in the scenario JSON).
2. The `OTE__TS__DIR` environment variable (the Makefile exports
   `$(CURDIR)/test-suites` for `make`-driven runs).
3. Fallback: `test-suites` beside the executable binary (the container image
   sets `OTE__TS__DIR=/home/ote/test-suites`, so the fallback matters for
   manually extracted binaries).

## Script Requirements

Each `ote.sh` must:

1. ✅ **Exit 0 on success**, `200` to report a skip, any other non-zero on failure
   (`200` is the adapter's skip signal; codes 1-2 are treated as failures)
2. ✅ **Print clear status messages** (INFO/PASS/FAIL/SKIP)
3. ✅ **Handle missing dependencies gracefully** (skip if not applicable)
4. ✅ **Be idempotent** (safe to run multiple times)
5. ✅ **Follow bash best practices** (`set -euo pipefail`)

**Example:**

```bash
#!/bin/bash
set -euo pipefail

echo "INFO: Checking for ACM PolicySet CRD..."

crdOut="$(oc get crd policysets.policy.open-cluster-management.io 2>&1)" || {
    if grep -q "NotFound" <<<"${crdOut}"; then
        echo "SKIP: PolicySet CRD not found (policy framework not installed)"
        exit 200
    fi
    echo "FAIL: CRD query failed: ${crdOut}"
    exit 1
}

echo "PASS: PolicySet CRD is installed"
exit 0
```

## Adding a New Test

1. **Create directory structure:**
   ```bash
   mkdir -p test-suites/acm/new-area/new-test
   ```

2. **Create `ote.sh`:**
   ```bash
   cat > test-suites/acm/new-area/new-test/ote.sh << 'EOF'
   #!/bin/bash
   set -euo pipefail
   echo "INFO: Running new test..."
   # test logic here
   exit 0
   EOF
   chmod +x test-suites/acm/new-area/new-test/ote.sh
   ```

3. **Add scenario** in `scenarios/acm/<test-area>.json`:
   ```json
   {
     "name": "[sig-acm-new-area] Description",
     "product": "acm",
     "category": "acm-new-area",
     "workDir": "${OTE__TS__DIR}/acm/new-area/new-test",
     "command": ["bash", "ote.sh"]
   }
   ```

4. **Rebuild:**
   ```bash
   make build
   ```

## Testing Locally

```bash
# Set environment
export OTE__TS__DIR="$(pwd)/test-suites"
export KUBECONFIG=~/.kube/config

# Run specific test
./ote--interop run-test "[sig--acm--policy-set] PolicySet applies grouped policies"

# Run suite (suite names come from `list suites`)
./ote--interop run-suite tag//acm//TestGroup//policy-set/opp-bundle/deployment
```

## See Also

- `../scenarios/` - Embedded test catalogs (JSON)
- `../IMPLEMENTATION.md` - Complete architecture reference
- `../README.md` - Quick start guide
