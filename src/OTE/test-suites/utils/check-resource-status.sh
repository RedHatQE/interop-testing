#!/bin/bash
# Utility: Check that a Kubernetes resource reports the expected status phase.
# Each resource's phase is compared as a complete value: an expected status of
# `Run` does not match a phase of `Running`.
set -euxo pipefail; shopt -s inherit_errexit

typeset resourceType="${1:?Resource type required (e.g., multiclusterhub)}"
typeset expectedStatus="${2:?Expected status required (e.g., Running)}"
typeset namespace="${3:--A}"  # Default to all namespaces

typeset phases=""
if [[ "${namespace}" == "-A" ]]; then
    phases="$(oc get "${resourceType}" -A -o jsonpath='{.items[*].status.phase}')"
else
    phases="$(oc get "${resourceType}" -n "${namespace}" -o jsonpath='{.items[*].status.phase}')"
fi

typeset phase=""
typeset found=""
for phase in ${phases}; do
    if [[ "${phase}" == "${expectedStatus}" ]]; then
        found=1
        break
    fi
done

if [[ -z "${found}" ]]; then
    echo "FAIL: ${resourceType} does not have status: ${expectedStatus} (phases: ${phases:-<none>})" >&2
    exit 1
fi

: "PASS: ${resourceType} has status: ${expectedStatus}"

true
