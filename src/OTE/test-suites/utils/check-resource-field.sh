#!/bin/bash
# Check that a Kubernetes resource field, given as a JSONPath, equals an
# expected value.  Each item's field is compared as a complete value, read
# newline-separated so a value containing a space stays one value.
# Usage: check-resource-field.sh <resourceType> <jsonpath> <expected> [namespace]
#   check-resource-field.sh cephcluster '{.status.ceph.health}' HEALTH_OK openshift-storage
set -euxo pipefail; shopt -s inherit_errexit

typeset resourceType="${1:?Resource type required (e.g., cephcluster)}"
typeset fieldPath="${2:?Field JSONPath required, e.g., .status.ceph.health}"
typeset expected="${3:?Expected value required (e.g., HEALTH_OK)}"
typeset namespace="${4:--A}"  # Default to all namespaces
typeset resourceName="${5:-}"

typeset values=""
if [[ -n "${resourceName}" ]]; then
    typeset singleValue=""
    typeset ocStderrFile=""
    ocStderrFile="$(mktemp)" || exit 1
    typeset ocStderr=""
    if ! singleValue="$(oc get "${resourceType}" "${resourceName}" -n "${namespace}" -o jsonpath="${fieldPath}" 2>"${ocStderrFile}")"; then
        ocStderr="$(cat "${ocStderrFile}" 2>/dev/null || true)"
        rm -f "${ocStderrFile}"
        if [[ -n "${ocStderr}" ]]; then
            echo "FAIL: ${resourceType} ${resourceName} not found in namespace ${namespace}: ${singleValue}; stderr: ${ocStderr}" >&2
        else
            echo "FAIL: ${resourceType} ${resourceName} not found in namespace ${namespace}: ${singleValue}" >&2
        fi
        exit 1
    fi
    if [[ "${singleValue}" != "${expected}" ]]; then
        ocStderr="$(cat "${ocStderrFile}" 2>/dev/null || true)"
        rm -f "${ocStderrFile}"
        if [[ -n "${ocStderr}" ]]; then
            echo "FAIL: ${resourceType} ${resourceName} ${fieldPath} is not ${expected} (observed: ${singleValue}); stderr: ${ocStderr}" >&2
        else
            echo "FAIL: ${resourceType} ${resourceName} ${fieldPath} is not ${expected} (observed: ${singleValue})" >&2
        fi
        exit 1
    fi
    rm -f "${ocStderrFile}"
    : "PASS: ${resourceType} ${resourceName} ${fieldPath} is ${expected}"
    exit 0
fi

if [[ "${namespace}" == "-A" ]]; then
    values="$(oc get "${resourceType}" -A -o jsonpath="{range .items[*]}${fieldPath}{\"\n\"}{end}")"
else
    values="$(oc get "${resourceType}" -n "${namespace}" -o jsonpath="{range .items[*]}${fieldPath}{\"\n\"}{end}")"
fi

typeset value=""
typeset found=""
while IFS= read -r value; do
    [[ -z "${value}" ]] && continue
    if [[ "${value}" == "${expected}" ]]; then
        found=1
        break
    fi
done <<<"${values}"

if [[ -z "${found}" ]]; then
    echo "FAIL: ${resourceType} ${fieldPath} is not ${expected} (observed: ${values//$'\n'/, })" >&2
    exit 1
fi

: "PASS: ${resourceType} ${fieldPath} is ${expected}"

true
