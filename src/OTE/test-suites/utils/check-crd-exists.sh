#!/usr/bin/env bash
# Utility: Check if a CRD exists
set -euo pipefail

CRD_NAME="${1:?CRD name required}"

oc get crd "$CRD_NAME" >/dev/null 2>&1
echo "✓ CRD exists: $CRD_NAME"
