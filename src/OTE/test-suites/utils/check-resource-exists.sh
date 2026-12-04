#!/bin/bash
# Check that a Kubernetes resource query returns at least one resource.
# Usage: check-resource-exists.sh <oc get arguments...>
#   check-resource-exists.sh managedclusters -o name
#   check-resource-exists.sh pods -l "app in (api,web)"
# A single string argument is split into words for backward compatibility.
# The script fails when the query errors or returns no resources: `oc get`
# exits 0 for an empty list, so the returned objects are checked as well.
set -euxo pipefail; shopt -s inherit_errexit

if (( $# == 0 )); then
    echo "FAIL: resource query required (e.g. managedclusters -o name)" >&2
    exit 1
fi

typeset -a queryArr=()
if (( $# == 1 )); then
    # Legacy single-string form.
    read -r -a queryArr <<<"$1"
else
    queryArr=("$@")
fi

typeset names=""
typeset -i queryRc=0
names="$(oc get "${queryArr[@]}" -o name 2>/dev/null)" || queryRc=$?
if (( queryRc != 0 )); then
    echo "FAIL: Resource query failed: ${queryArr[*]}" >&2
    exit 1
fi

if [[ -n "${names}" ]]; then
    : "PASS: Resource found: ${queryArr[*]}"
    exit 0
fi

echo "FAIL: No resources returned by query: ${queryArr[*]}" >&2
exit 1

true
