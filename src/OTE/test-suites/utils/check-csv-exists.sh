#!/bin/bash
# Check if a CSV (ClusterServiceVersion) exists matching a pattern
set -euxo pipefail; shopt -s inherit_errexit

typeset pattern="${1}"

if oc get csv -A -o name | grep -qi "${pattern}"; then
    : "PASS: CSV found matching pattern: ${pattern}"
    exit 0
else
    : "FAIL: No CSV found matching pattern: ${pattern}"
    exit 1
fi

true
