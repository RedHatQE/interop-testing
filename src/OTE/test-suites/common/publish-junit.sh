#!/bin/bash
# Preserve the suite status: the EXIT trap logs a nonzero reporting status.
set -u
raw=$1
merged=$2
artifactDir=$(dirname "${raw}")
rc=0
python3 "$(dirname "${BASH_SOURCE[0]}")/publish-junit.py" "${raw}" "${merged}" || rc=$?
if (( rc != 0 )); then
    # Keep the current raw artifact and retire any merged artifact left by a
    # previous run. The shared collector always uses the canonical merged
    # name, so a stale report must not survive even when this run produced
    # no (or an empty) raw report.
    rm -f -- "${artifactDir}/${merged}" || exit 1
    if [[ -n "${SHARED_DIR:-}" ]]; then
        rm -f -- "${SHARED_DIR}/${merged}" || exit 1
        if [[ -s "${raw}" ]]; then
            cp -- "${raw}" "${SHARED_DIR}/${merged}" || exit 1
        fi
    fi
fi
# Older runners sometimes published the raw basename alongside the merged one.
if [[ -n "${SHARED_DIR:-}" && ! "${SHARED_DIR}" -ef "${artifactDir}" ]]; then
    rm -f -- "${SHARED_DIR}/${raw##*/}" || exit 1
fi
exit "${rc}"
