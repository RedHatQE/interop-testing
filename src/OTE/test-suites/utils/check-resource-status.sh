#!/usr/bin/env bash
# Utility: Check if a Kubernetes resource has expected status
set -euo pipefail

RESOURCE_TYPE="${1:?Resource type required (e.g., multiclusterhub)}"
EXPECTED_STATUS="${2:?Expected status required (e.g., Running)}"
NAMESPACE="${3:--A}"  # Default to all namespaces

if [[ "$NAMESPACE" == "-A" ]]; then
  oc get "$RESOURCE_TYPE" -A -o jsonpath='{.items[*].status.phase}' | grep -q "$EXPECTED_STATUS"
else
  oc get "$RESOURCE_TYPE" -n "$NAMESPACE" -o jsonpath='{.items[*].status.phase}' | grep -q "$EXPECTED_STATUS"
fi

echo "✓ $RESOURCE_TYPE has status: $EXPECTED_STATUS"
