#!/bin/bash
# Utility: Verify generic test harness prerequisites for the named harness.
# Probes the actual prerequisites: the oc client is in PATH, OTE__TS__DIR
# resolves to the test-suite assets, and the cluster is reachable. Fails
# with a clear message when any prerequisite is missing.
set -euxo pipefail; shopt -s inherit_errexit

typeset harnessName="${1:?Harness name required (e.g. acm-policy)}"

fail () {
    echo "FAIL: prerequisites for the ${harnessName} harness: $*" >&2
    exit 1
}

command -v oc >/dev/null 2>&1 || fail "oc client not found in PATH"

typeset tsDir="${OTE__TS__DIR:-}"
[[ -n "${tsDir}" ]] || fail "OTE__TS__DIR is not set"
[[ -d "${tsDir}" ]] || fail "test-suite directory not found: ${tsDir}"
[[ -d "${tsDir}/utils" ]] || fail "utils directory not found: ${tsDir}/utils"
# A runnable suite asset, not just the directory: the scenarios exec these
# scripts, so an empty utils tree is not a wired harness.
typeset checkScript=''
typeset foundScript=''
for checkScript in "${tsDir}"/utils/check-*.sh; do
    [[ "${checkScript}" == *"/check-harness.sh" ]] && { checkScript=''; continue; }
    [[ -r "${checkScript}" ]] || { checkScript=''; continue; }
    foundScript="${checkScript}"
    break
done
[[ -r "${foundScript}" ]] || fail "no readable check script under ${tsDir}/utils"

oc whoami >/dev/null 2>&1 || fail "cluster not reachable (oc whoami failed)"

: "PASS: prerequisites for the ${harnessName} harness are available (oc in PATH, cluster reachable, suites at ${tsDir})"

true
