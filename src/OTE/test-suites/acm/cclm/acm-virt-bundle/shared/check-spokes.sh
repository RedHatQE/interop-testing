#!/bin/bash
# Run a check against each spoke kubeconfig in SHARED_DIR.
# Missing indexes are skipped. The check fails when no spoke kubeconfig exists
# or when a present spoke fails the check.
set -euo pipefail
shopt -s inherit_errexit

if [[ -z "${SHARED_DIR:-}" ]]; then
    printf 'ERROR: SHARED_DIR is not set\n' >&2
    exit 1
fi

util="${1:?check script required}"
shift

found=0
for index in 1 2; do
    kubeconfig="${SHARED_DIR}/managed-cluster-kubeconfig-${index}"
    [[ -r "${kubeconfig}" ]] || continue
    found=1
    printf 'INFO: checking spoke %s\n' "${index}" >&2
    KUBECONFIG="${kubeconfig}" bash "${util}" "$@"
done

if (( found == 0 )); then
    printf 'ERROR: no managed-cluster-kubeconfig-1 or -2 in SHARED_DIR\n' >&2
    exit 1
fi
