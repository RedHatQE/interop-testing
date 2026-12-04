#!/bin/bash
# VENDORED COPY (see vendor/README.md in this repository): this file is
# loaded with `source`, not eval'd from a remote URL, so BASH_SOURCE[0]
# names this file.  EnsureReqs.sh is not vendored; the body loads it from
# the library repository at a pinned commit.
function ExitTrap--PostProcessPrep () {(
################################################################################
#   Exit Trap for CI Operator Step that executes the actual Test Cases.
#
#   CI Operator Step Script Trap Function to perform required actions necessary
#   for post-processing.
#
#   Workflow:
#    1. Collect and merge all jUnit XML Test Results from the executed Test
#       Cases.
#    2. If the Env. Var. `LP_IO__ET_PPP__NEW_TS_NAME` is set to non-empty, then
#       the Test Suite Name is set to it.
#    3. Archive the original jUnit XMLs into `${ARTIFACT_DIR}/`
#    4. Put the merged jUnit XML into `${SHARED_DIR}/` for consumption of
#       subsequent Step.
#
#   Usage:
#       source "$(dirname "${BASH_SOURCE[0]}")/vendor/ExitTrap--PostProcessPrep.sh"
#       trap '
#           ExitTrap--PostProcessPrep jUnit--<unique-merge-filename>.xml
#       ' EXIT
#       Optional explicit JUnit XML paths may follow the merged filename;
#       when given, only those files are merged and the ARTIFACT_DIR scan is skipped.
#
#       Note: the upstream remote-fetch eval pattern is intentionally not
#       supported by this vendored copy.
#
#   Required Env. Var. from Step Configuration:
#       LP_IO__ET_PPP__NEW_TS_NAME
#           The new Test Suite Name. Use `%s` as a placeholder for the
#           original name (use `%%` for a literal `%`).
#           This can be used to set the Test Suite Name to a specific
#           searchable pattern, say for Component Readiness input
#           filtering.
#
#   Used CI Operator default Env. Var.:
#       ARTIFACT_DIR
#       SHARED_DIR
################################################################################
    set -euxo pipefail; shopt -s inherit_errexit
    if [[ -z "${ARTIFACT_DIR:-}" ]]; then echo 'WARNING: ARTIFACT_DIR is not set; skipping junit merge' >&2; return 1; fi
    typeset mergedFN="${1:-jUnit.xml}"; (($#)) && shift

    typeset resultFile=''
    typeset -a xmlFiles=()

    # Ensure requirements are met.  EnsureReqs.sh is not vendored (see
    # vendor/README.md in this repository): it is loaded from the library
    # repository at a pinned, reviewed commit, following the library's
    # documented usage.  The fetch is guarded: a failure returns from this
    # helper instead of continuing without the tools it needs.  The pin
    # keeps this credential-holding shell off the library's moving branch.
    typeset -a _fURL=()
    type -t wget 1>/dev/null && _fURL=(wget -nv -O-) || _fURL=(curl -fsSL)
    typeset _ensureReqsSrc=''
    _ensureReqsSrc="$(
        "${_fURL[@]}" \
https://raw.githubusercontent.com/RedHatQE/OpenShift-LP-QE--Tools/f63f1f606b1d76f6ef2a3e78b4ec1ad7362d4fac/libs/bash/common/EnsureReqs.sh
    )" || {
        echo 'WARNING: could not load EnsureReqs.sh from the library repository' >&2
        return 1
    }
    eval "${_ensureReqsSrc}"
    EnsureReqs yq

    typeset destPath="${ARTIFACT_DIR}/${mergedFN}"
    typeset destCanonical=""
    destCanonical="$(readlink -f "${destPath}" 2>/dev/null || realpath -m "${destPath}" 2>/dev/null || printf '%s' "${destPath}")"

    if (( $# )); then
        typeset explicitFile=''
        for explicitFile in "$@"; do
            if [[ ! -r "${explicitFile}" ]]; then
                echo "WARNING: explicit JUnit input not found or not readable: ${explicitFile}" >&2
                return 1
            fi
            typeset explicitCanonical=""
            explicitCanonical="$(readlink -f "${explicitFile}" 2>/dev/null || realpath -m "${explicitFile}" 2>/dev/null || printf '%s' "${explicitFile}")"
            if [[ "${explicitCanonical}" == "${destCanonical}" ]]; then
                echo "WARNING: explicit JUnit input equals output destination: ${explicitFile}" >&2
                return 1
            fi
            xmlFiles+=("${explicitFile}")
        done
    else
        while IFS= read -r -d '' resultFile; do
            grep -qE '<testsuites?\b' "${resultFile}" && xmlFiles+=("${resultFile}")
        done 0< <(
            find "${ARTIFACT_DIR}/" \
                -type f -iname "*.xml" ! -name "${mergedFN}" \
                -print0
        )
    fi

    ((${#xmlFiles[@]})) || {
        : 'WARNING: No jUnit XML file found to process!'
        return
    }

    # Collect all jUnit XMLs, set TS Name if applicable, and merge them to one.
    typeset tmpFile=""
    tmpFile="$(mktemp "${ARTIFACT_DIR}/.${mergedFN}.tmp.XXXXXX")" || return 1
    if ! yq eval-all -px -ox -I2 '
        [.] | {
            "+p_xml": "version=\"1.0\" encoding=\"UTF-8\"",
            "testsuites": {"testsuite": [
                .[][] |
                select(kind == "map") |
                ((select(has("testsuite")) | .testsuite) // .) |
                (([] + .)[] | (
                    select(strenv(LP_IO__ET_PPP__NEW_TS_NAME) != "") |
                    (
                        (."+@name" // "") |
                        sub("^\\s+", "") |
                        sub("\\s+$", "")
                    ) as $oldName |
                    ."+@name" = (
                        strenv(LP_IO__ET_PPP__NEW_TS_NAME) |
                        sub("(^|[^%])((%%)*)%s", "${1}${2}\($oldName)") |
                        sub("%%", "%")
                    )
                ) // .) |
                ([] + (.testcase // [])) as $tc |
                ."+@tests" = ($tc | length | tostring) |
                ."+@failures" = ([$tc[] | select(.failure)] | length | tostring) |
                ."+@errors" = ([$tc[] | select(.error)] | length | tostring)
            ]}
        }
    ' "${xmlFiles[@]}" 1> "${tmpFile}"; then
        rm -f "${tmpFile}"
        return 1
    fi
    mv -f "${tmpFile}" "${destPath}"

    # Archive the original jUnit XMLs (best effort: LOCAL MODIFICATION, see
    # vendor/README.md).  The SHARED_DIR copy below is what the next CI step
    # consumes, so an archive failure must not block it.
    {
        tar \
            zcf "${ARTIFACT_DIR}/jUnit-original.tgz" \
            -C "${ARTIFACT_DIR}/" \
            "${xmlFiles[@]#${ARTIFACT_DIR}/}" &&
        rm -f "${xmlFiles[@]}"
    } || echo "WARNING: could not archive the original jUnit XMLs" >&2

    # The Data Router Step needs to be able to fetch the merged jUnit XML.
    cp "${ARTIFACT_DIR}/${mergedFN}" "${SHARED_DIR}/"

    true
)}
