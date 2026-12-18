#!/bin/bash
# Run a check against spoke kubeconfigs in SHARED_DIR.
#
# Indexes:
#   - If CCLM__CHECK_SPOKE_INDEXES is set (non-empty), use that list strictly.
#   - If unset, discover managed-cluster-kubeconfig-<N> files in SHARED_DIR
#     (numeric suffix). If none exist, accept bare managed-cluster-kubeconfig
#     (symlink or file) as index 1 — same fallback ResolveSpokeKubeconfig uses.
#   - Empty CCLM__CHECK_SPOKE_INDEXES is an error.
#
# Discovery keeps two-spoke lanes strict when both kubeconfigs are present, and
# avoids false-failing single-spoke (hub-spoke) lanes that only ship the bare
# managed-cluster-kubeconfig (or only index 1). Shared CCLM-PREFLIGHT scenarios
# (cnv/storage) cannot set a static env that is correct for both topologies.
set -Eeuxo pipefail; shopt -s inherit_errexit

if [[ -z "${SHARED_DIR:-}" ]]; then
    printf 'ERROR: SHARED_DIR is not set\n' >&2
    exit 1
fi

util="${1:?check script required}"
shift

DiscoverSpokeIndexes() {
    typeset -a found=()
    typeset f base idx sorted

    for f in "${SHARED_DIR}"/managed-cluster-kubeconfig-*; do
        [[ -e "${f}" ]] || continue
        base="${f##*/}"
        idx="${base#managed-cluster-kubeconfig-}"
        [[ "${idx}" =~ ^[0-9]+$ ]] || continue
        found+=("${idx}")
    done

    # Single-spoke lanes may ship only the bare managed-cluster-kubeconfig.
    if (( ${#found[@]} < 1 )) && [[ -r "${SHARED_DIR}/managed-cluster-kubeconfig" ]]; then
        found+=('1')
    fi

    if (( ${#found[@]} < 1 )); then
        printf 'ERROR: no managed-cluster-kubeconfig-<N> (or bare managed-cluster-kubeconfig) in %s\n' \
            "${SHARED_DIR}" >&2
        exit 1
    fi

    # Numeric sort; mapfile keeps indexes as separate array elements.
    sorted="$(printf '%s\n' "${found[@]}" | sort -n | uniq)"
    mapfile -t indexes <<<"${sorted}"
}

if [[ -n "${CCLM__CHECK_SPOKE_INDEXES+x}" ]]; then
    if [[ -z "${CCLM__CHECK_SPOKE_INDEXES}" ]]; then
        printf 'ERROR: CCLM__CHECK_SPOKE_INDEXES is empty\n' >&2
        exit 1
    fi
    # shellcheck disable=SC2206
    indexes=( ${CCLM__CHECK_SPOKE_INDEXES} )
else
    DiscoverSpokeIndexes
fi

if (( ${#indexes[@]} < 1 )); then
    printf 'ERROR: CCLM__CHECK_SPOKE_INDEXES resolved to no indexes\n' >&2
    exit 1
fi

for index in "${indexes[@]}"; do
    kubeconfig="${SHARED_DIR}/managed-cluster-kubeconfig-${index}"
    if [[ ! -e "${kubeconfig}" && "${index}" == '1' \
            && -e "${SHARED_DIR}/managed-cluster-kubeconfig" ]]; then
        kubeconfig="${SHARED_DIR}/managed-cluster-kubeconfig"
    fi
    if [[ ! -e "${kubeconfig}" ]]; then
        printf 'ERROR: missing spoke kubeconfig %s\n' "${kubeconfig}" >&2
        exit 1
    fi
    if [[ ! -r "${kubeconfig}" ]]; then
        printf 'ERROR: unreadable spoke kubeconfig %s\n' "${kubeconfig}" >&2
        exit 1
    fi
    printf 'INFO: checking spoke %s\n' "${index}" >&2
    KUBECONFIG="${kubeconfig}" bash "${util}" "$@"
done
