#!/bin/bash
# Utility: Check if a Kubernetes resource has expected status
set -euxo pipefail; shopt -s inherit_errexit

typeset resourceType="${1:?Resource type required (e.g., multiclusterhub)}"
typeset expectedStatus="${2:?Expected status required (e.g., Running)}"
typeset namespace="${3:--A}"  # Default to all namespaces

if [[ "${namespace}" == "-A" ]]; then
  oc get "${resourceType}" -A -o jsonpath='{.items[*].status.phase}' | grep -q "${expectedStatus}"
else
  oc get "${resourceType}" -n "${namespace}" -o jsonpath='{.items[*].status.phase}' | grep -q "${expectedStatus}"
fi

: "✓ ${resourceType} has status: ${expectedStatus}"

true
