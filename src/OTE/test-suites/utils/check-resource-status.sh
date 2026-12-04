#!/bin/bash
# Utility: Check that a Kubernetes resource reports the expected status phase.
# Each resource's phase is compared as a complete value: an expected status of
# `Run` does not match a phase of `Running`, and a phase that itself contains
# a space (`Not Running`) is kept as one value by reading the phases
# newline-separated.
set -euxo pipefail; shopt -s inherit_errexit

typeset resourceType="${1:?Resource type required (e.g., multiclusterhub)}"
typeset expectedStatus="${2:?Expected status required (e.g., Running)}"
typeset namespace="${3:--A}"  # Default to all namespaces

typeset phases=""
typeset -i phasesRc=0
if [[ "${namespace}" == "-A" ]]; then
    phases="$(oc get "${resourceType}" -A -o jsonpath='{range .items[*]}{.status.phase}{"\n"}{end}' 2>&1)" || phasesRc=$?
else
    phases="$(oc get "${resourceType}" -n "${namespace}" -o jsonpath='{range .items[*]}{.status.phase}{"\n"}{end}' 2>&1)" || phasesRc=$?
fi
if (( phasesRc != 0 )); then
    echo "FAIL: Could not query ${resourceType} (oc get failed): ${phases}" >&2
    exit 1
fi

typeset phase=""
typeset found=""
while IFS= read -r phase; do
    [[ -z "${phase}" ]] && continue
    if [[ "${phase}" == "${expectedStatus}" ]]; then
        found=1
        break
    fi
done <<<"${phases}"

if [[ -z "${found}" ]]; then
    echo "FAIL: ${resourceType} does not have status: ${expectedStatus} (phases: ${phases//$'\n'/, })" >&2
    exit 1
fi

: "PASS: ${resourceType} has status: ${expectedStatus}"

true
