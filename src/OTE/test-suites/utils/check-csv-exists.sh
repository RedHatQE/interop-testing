#!/bin/bash
# Check that a CSV (ClusterServiceVersion) exists matching a pattern.  The
# CSV list is captured before searching, so an early grep match cannot lose
# to a SIGPIPE from a still-writing `oc` under pipefail.  A failed listing
# is reported as a query failure, distinct from a successful empty result.
# The pattern is matched against the CSV name only (the `-o name` group
# prefix is stripped), as a fixed string.
set -euxo pipefail; shopt -s inherit_errexit

typeset pattern="${1:?CSV pattern required}"

typeset csvStderr="$(mktemp)"
typeset csvNames=""
typeset -i csvRc=0
csvNames="$(oc get csv -A -o name 2>"${csvStderr}" | sed 's|^.*/||')" || csvRc=$?
if (( csvRc != 0 )); then
    typeset csvErr=""
    csvErr="$(cat "${csvStderr}" 2>/dev/null || true)"
    echo "FAIL: Could not list CSVs (oc get csv -A failed): ${csvErr} ${csvNames}" >&2
    rm -f "${csvStderr}"
    exit 1
fi
rm -f "${csvStderr}"

if grep -qiF -e "${pattern}" <<<"${csvNames}"; then
    : "PASS: CSV found matching pattern: ${pattern}"
    exit 0
fi

echo "FAIL: No CSV found matching pattern: ${pattern}" >&2
exit 1

true
