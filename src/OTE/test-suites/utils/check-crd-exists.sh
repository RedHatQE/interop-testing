#!/bin/bash
# Utility: Check if a CRD exists.  A failed query is reported as a query
# failure, distinct from an absent CRD.
set -euxo pipefail; shopt -s inherit_errexit

typeset crdName="${1:?CRD name required}"

typeset crdOut=""
typeset -i crdRc=0
crdOut="$(oc get crd "${crdName}" 2>&1)" || crdRc=$?
if (( crdRc != 0 )); then
    if grep -q "NotFound" <<<"${crdOut}"; then
        echo "FAIL: CRD not found: ${crdName}" >&2
    else
        echo "FAIL: CRD query failed (rc=${crdRc}): ${crdOut}" >&2
    fi
    exit 1
fi

: "PASS: CRD exists: ${crdName}"

true
