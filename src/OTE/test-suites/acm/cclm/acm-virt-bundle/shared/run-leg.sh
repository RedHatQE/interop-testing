#!/bin/bash
# Run one CCLM leg and record success for the next leg.
# CCLM__REQUIRE_LEG, when set, names the previous leg that must already
# have passed. CCLM__PASS_LEG is the marker this leg writes on success.
# Markers live in SHARED_DIR so a failed leg stops the rest of the chain.
set -euo pipefail

target="${1:?CCLM leg script required}"

if [[ -z "${SHARED_DIR:-}" ]]; then
    printf 'ERROR: SHARED_DIR is not set\n' >&2
    exit 1
fi

if [[ -n "${CCLM__REQUIRE_LEG:-}" ]]; then
    required="${SHARED_DIR}/ote-cclm-${CCLM__REQUIRE_LEG}.ok"
    if [[ ! -f "${required}" ]]; then
        printf 'ERROR: previous CCLM leg %s did not pass; refusing to start\n' "${CCLM__REQUIRE_LEG}" >&2
        exit 1
    fi
fi

set +e
bash "${target}"
rc=$?
set -e

if (( rc == 0 )) && [[ -n "${CCLM__PASS_LEG:-}" ]]; then
    : > "${SHARED_DIR}/ote-cclm-${CCLM__PASS_LEG}.ok"
fi
exit "${rc}"
