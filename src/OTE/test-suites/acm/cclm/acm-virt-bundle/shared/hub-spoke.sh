#!/bin/bash
#
# Execute bi-directional MTV cross-cluster live migration (CCLM) between the ACM hub and a spoke.
#
# The hub is simultaneously the MTV management plane (where Plans and Migrations are created)
# and a KubeVirt cluster that serves as a migration endpoint. The hub "host" provider
# (auto-created by MTV) represents the hub cluster itself.
#
# Two sequential directions:
#   Hub’Spoke: P2P__HS__VM_COUNT VMs (prefix MTV__HS__HUB_VM_PREFIX) from hub cluster ’ spoke.
#   Spoke’Hub: P2P__HS__VM_COUNT VMs (prefix MTV__HS__SPOKE_VM_PREFIX) from spoke ’ hub cluster.
#
# Each direction runs full CCLM preflights: providers and maps Ready, DecentralizedLiveMigration
# featureGate on both hub and spoke (patched via HCO when missing), virt-synchronization-controller
# Available on both, Submariner no-Globalnet check, inventory refresh, all source VMs Running,
# storage class mapped. Cross-cluster TCP reachability to the destination sync controller
# (pod IP:8443 via Submariner) is asserted earlier by acm-interop-p2p-submariner-verify —
# this script only waits for local Deployment Available, not a second path probe.
#
# ACM hub kubeconfig (KUBECONFIG from ci-operator) is used for both MTV API operations and
# hub cluster KubeVirt/VM operations.
#
set -Eeuxo pipefail; shopt -s inherit_errexit

# Topology-agnostic helpers (see cclm-common.sh header for the full Cclm* list).
# Hub-spoke orchestration stays in this file; 2spoke uses execute.sh (separate CI job).
# shellcheck disable=SC1091
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/cclm-common.sh"
CclmInitTempDir

# Step-ref defaults. A value already set by the job or the scenario is kept.
: "${MTV__DST__PROVIDER:=}"
: "${MTV__FWD__MIGRATION:=}"
: "${MTV__FWD__NETWORK_MAP:=}"
: "${MTV__FWD__PLAN:=}"
: "${MTV__FWD__STORAGE_MAP:=}"
: "${MTV__FWD__VM_NAMESPACE:=}"
: "${MTV__FWD__VM_PREFIX:=}"
: "${MTV__HS__CNV_NAMESPACE:=openshift-cnv}"
: "${MTV__HS__ENSURE_DECENTRALIZED_LIVE_MIGRATION:=true}"
: "${MTV__HS__FORKLIFT_CONTROLLER_NAME:=forklift-controller}"
: "${MTV__HS__HCO_NAME:=kubevirt-hyperconverged}"
: "${MTV__HS__HUB_PROVIDER:=host}"
: "${MTV__HS__HUB_TO_SPOKE_MIGRATION:=cclm-hub-to-spoke-run-1}"
: "${MTV__HS__HUB_TO_SPOKE_NETWORK_MAP:=hub-to-spoke-network-map}"
: "${MTV__HS__HUB_TO_SPOKE_PLAN:=cclm-hub-to-spoke-plan}"
: "${MTV__HS__HUB_TO_SPOKE_STORAGE_MAP:=hub-to-spoke-storage-map}"
: "${MTV__HS__HUB_TO_SPOKE_TARGET_NAMESPACE:=}"
: "${MTV__HS__HUB_VM_NAMESPACE:=vm-migration-test}"
: "${MTV__HS__HUB_VM_PREFIX:=hub-vm}"
: "${MTV__HS__KUBEVIRT_NAME:=kubevirt-kubevirt-hyperconverged}"
: "${MTV__HS__MIGRATION_POLL_INTERVAL_SECONDS:=30}"
: "${MTV__HS__MIGRATION_TIMEOUT:=15m}"
: "${MTV__HS__PLAN_READY_TIMEOUT:=15m}"
: "${MTV__HS__PLAN_TYPE:=live}"
# Shared helpers prefer MTV__PLAN_TYPE; keep HS and generic in sync so gates/waits
# cannot mix live vs cold when a job inherits only one of the two.
: "${MTV__PLAN_TYPE:=${MTV__HS__PLAN_TYPE}}"
MTV__HS__PLAN_TYPE="${MTV__PLAN_TYPE}"
: "${MTV__HS__PROVIDER_INVENTORY_REFRESH_WAIT:=5m}"
: "${MTV__HS__SPOKE_INDEX:=1}"
: "${MTV__HS__SPOKE_KUBECONFIG:=}"
: "${MTV__HS__SPOKE_PROVIDER:=spoke-1}"
: "${MTV__HS__SPOKE_TO_HUB_MIGRATION:=cclm-spoke-to-hub-run-1}"
: "${MTV__HS__SPOKE_TO_HUB_NETWORK_MAP:=spoke-to-hub-network-map}"
: "${MTV__HS__SPOKE_TO_HUB_PLAN:=cclm-spoke-to-hub-plan}"
: "${MTV__HS__SPOKE_TO_HUB_STORAGE_MAP:=spoke-to-hub-storage-map}"
: "${MTV__HS__SPOKE_TO_HUB_TARGET_NAMESPACE:=}"
: "${MTV__HS__SPOKE_VM_NAMESPACE:=vm-migration-test}"
: "${MTV__HS__SPOKE_VM_PREFIX:=test-vm}"
: "${MTV__HS__SYNC_CONTROLLER_WAIT:=10m}"
# Must be < MTV__HS__MIGRATION_TIMEOUT (15m) or the stuck detector never fires
# before the generic migration deadline.
: "${MTV__HS__SYNC_STUCK_MINUTES:=10}"
: "${MTV__NAMESPACE:=openshift-mtv}"
# Suffix for the JUnit XML basename only. Empty → junit_hub_spoke_cclm_migration.xml
# (step-registry name). OTE return leg sets "-return" so the second WriteJunit does
# not overwrite the forward file under a shared ARTIFACT_DIR. Suite/classname stay
# hub-spoke-cclm-migration (step-registry); legs differ via [direction] testcase names.
: "${MTV__MIGRATION_SUFFIX:=}"
: "${MTV__REV__DST_PROVIDER:=}"
: "${MTV__REV__MIGRATION:=}"
: "${MTV__REV__NETWORK_MAP:=}"
: "${MTV__REV__PLAN:=}"
: "${MTV__REV__SRC_PROVIDER:=}"
: "${MTV__REV__STORAGE_MAP:=}"
: "${MTV__REV__VM_NAMESPACE:=}"
: "${MTV__REV__VM_PREFIX:=}"
: "${MTV__SRC__PROVIDER:=}"
: "${P2P__CCLM__DEBUG_MODE:=false}"
: "${P2P__DEST__KUBECONFIG:=}"
: "${P2P__DEST__SPOKE_INDEX:=}"
: "${P2P__HS__VM_COUNT:=2}"
: "${P2P__MIGRATION_DIRECTION:=both}"
# Fail-closed for the dedicated return leg if the scenario omitted the suffix.
if [[ -z "${MTV__MIGRATION_SUFFIX}" && "${P2P__MIGRATION_DIRECTION}" == 'hub-to-spoke-return' ]]; then
    MTV__MIGRATION_SUFFIX='-return'
fi

if [[ -z "${SHARED_DIR:-}" ]]; then
    printf 'ERROR: SHARED_DIR is not set\n' >&2
    exit 1
fi


eval "$(
    typeset -a _fURL=()
    type -t wget 1>/dev/null && _fURL=(wget -nv -O-) || _fURL=(curl -fsSL)
    "${_fURL[@]}" https://raw.githubusercontent.com/RedHatQE/OpenShift-LP-QE--Tools/f63f1f606b1d76f6ef2a3e78b4ec1ad7362d4fac/libs/bash/common/EnsureReqs.sh
)"; EnsureReqs jq

if [[ -n "${SHARED_DIR}" && -s "${SHARED_DIR}/proxy-conf.sh" ]]; then
    [[ $- == *x* ]] && isTracing=true || isTracing=false
    set +x
    # shellcheck disable=SC1090
    source "${SHARED_DIR}/proxy-conf.sh"
    [[ "${isTracing}" == 'true' ]] && set -x
fi

[[ -n "${KUBECONFIG:-}" ]]
[[ -r "${KUBECONFIG}" ]]

typeset -i vmCount="${P2P__HS__VM_COUNT}"
typeset -i migrationPollInterval="${MTV__HS__MIGRATION_POLL_INTERVAL_SECONDS}"
typeset -i syncStuckMinutes="${MTV__HS__SYNC_STUCK_MINUTES}"
typeset isCclmDebugMode="${P2P__CCLM__DEBUG_MODE:-false}"
# spokeKubeconfig the source (spoke-1) cluster kubeconfig for hub->spoke topologies.
# For spoke-spoke topologies this is the first spoke (source cluster).
typeset spokeKubeconfig=""
# destKubeconfig the destination cluster kubeconfig for spoke-spoke topologies.
# For hubspoke topologies this is always KUBECONFIG (the hub); resolved by ResolveSpokeKubeconfig.
typeset destKubeconfig=""

# Suffix applied to the JUnit XML basename (suite name stays step-registry).
typeset migrationSuffix="${MTV__MIGRATION_SUFFIX}"

# Temp file for JUnit records (PASS/FAIL\tname\telapsed\t[msg]).
typeset -r junitFile="${TMPDIR:-/tmp}/hub-spoke-cclm${migrationSuffix}-junit-$$.tsv"

# MgmtOc ” run oc against the ACM hub, which is always the MTV management plane.
# The hub hosts Plans, Migrations, Providers, and Maps regardless of which clusters are
# the actual migration endpoints (hubspoke or spokespoke).
MgmtOc() {
    oc --kubeconfig="${KUBECONFIG}" "$@"
}
# SpokeOc ” run oc against spoke-1 (the source spoke for hubspoke or spoke-spoke topologies).
SpokeOc() {
    oc --kubeconfig="${spokeKubeconfig}" "$@"
}

# DestOc ” run oc against the destination cluster.
# For hubspoke: hub (KUBECONFIG) for spoke’hub, spoke (spokeKubeconfig) for hub’spoke.
# For spoke-spoke: spoke-2 (destKubeconfig).
# Note: for per-direction operations use the explicit srcKc/dstKc parameters instead.
DestOc() {
    oc --kubeconfig="${destKubeconfig}" "$@"
}

# ResolveSpokeKubeconfig ” resolve the source spoke kubeconfig from explicit env or SHARED_DIR index.
ResolveSpokeKubeconfig() {
    [[ -n "${SHARED_DIR}" ]]

    if [[ -n "${MTV__HS__SPOKE_KUBECONFIG}" ]]; then
        spokeKubeconfig="${MTV__HS__SPOKE_KUBECONFIG}"
    elif [[ -r "${SHARED_DIR}/managed-cluster-kubeconfig-${MTV__HS__SPOKE_INDEX}" ]]; then
        spokeKubeconfig="${SHARED_DIR}/managed-cluster-kubeconfig-${MTV__HS__SPOKE_INDEX}"
    elif [[ "${MTV__HS__SPOKE_INDEX}" == '1' && -r "${SHARED_DIR}/managed-cluster-kubeconfig" ]]; then
        spokeKubeconfig="${SHARED_DIR}/managed-cluster-kubeconfig"
    else
        printf 'ERROR: Spoke kubeconfig not found for index %s
' "${MTV__HS__SPOKE_INDEX}" >&2
        return 1
    fi
    # Explicit return: callers invoke this left of || / under JStep (errexit off).
    [[ -r "${spokeKubeconfig}" ]] || return 1
}

# ResolveDestKubeconfig ” resolve the destination cluster kubeconfig for spoke-spoke topologies.
# For hubspoke topologies the destination is the hub (KUBECONFIG), which is always available.
# For spoke-spoke, P2P__DEST__KUBECONFIG or P2P__DEST__SPOKE_INDEX must be set.
ResolveDestKubeconfig() {
    [[ -n "${SHARED_DIR}" ]]

    if [[ -n "${P2P__DEST__KUBECONFIG}" ]]; then
        destKubeconfig="${P2P__DEST__KUBECONFIG}"
    elif [[ -n "${P2P__DEST__SPOKE_INDEX}" ]]; then
        if [[ -r "${SHARED_DIR}/managed-cluster-kubeconfig-${P2P__DEST__SPOKE_INDEX}" ]]; then
            destKubeconfig="${SHARED_DIR}/managed-cluster-kubeconfig-${P2P__DEST__SPOKE_INDEX}"
        else
            printf 'ERROR: Destination spoke kubeconfig not found for index %s
' "${P2P__DEST__SPOKE_INDEX}" >&2
            return 1
        fi
    else
        printf 'ERROR: spoke-spoke direction requires P2P__DEST__KUBECONFIG or P2P__DEST__SPOKE_INDEX
' >&2
        return 1
    fi
    # Explicit return: a bare [[ -r ]] under JStep/errexit-off would soft-pass.
    [[ -r "${destKubeconfig}" ]] || {
        printf 'ERROR: Destination kubeconfig is not readable: %s
' "${destKubeconfig}" >&2
        return 1
    }
}

# ----------------------------- Preflight functions ----------------------------

# WaitProviderReady ” gate until MTV Provider is Ready.
WaitProviderReady() {
    typeset providerName="${1:?}"
    # Explicit return: JStep disables errexit via "$@" || rc=$?; a trailing
    # `true` would PASS PreflightHub when oc wait fails (NotFound/timeout).
    MgmtOc wait "provider/${providerName}" -n "${MTV__NAMESPACE}" \
        --for=condition=Ready --timeout="${MTV__HS__PLAN_READY_TIMEOUT}" 1>/dev/null \
        || return 1
}

# WaitMapReady ” gate until NetworkMap or StorageMap is Ready.
WaitMapReady() {
    typeset kind="${1:?}"
    typeset name="${2:?}"
    MgmtOc wait "${kind}/${name}" -n "${MTV__NAMESPACE}" \
        --for=condition=Ready --timeout="${MTV__HS__PLAN_READY_TIMEOUT}" 1>/dev/null \
        || return 1
}

# PreflightHub ” both providers and both maps must be Ready before Plan creation.
PreflightHub() {
    typeset srcProvider="${1:?}"
    typeset dstProvider="${2:?}"
    typeset netMapName="${3:?}"
    typeset storMapName="${4:?}"

    # Explicit returns: JStep disables errexit via "$@" || rc=$?.
    WaitProviderReady "${srcProvider}" || return 1
    WaitProviderReady "${dstProvider}" || return 1
    WaitMapReady networkmap "${netMapName}" || return 1
    WaitMapReady storagemap "${storMapName}" || return 1
}

# HasDecentralizedLiveMigrationGate — check KubeVirt featureGate presence on a cluster.
HasDecentralizedLiveMigrationGate() {
    CclmHasDecentralizedLiveMigrationGate "$@"
}

# WaitForDecentralizedLiveMigrationGate — poll KubeVirt until gate appears.
WaitForDecentralizedLiveMigrationGate() {
    CclmWaitForDecentralizedLiveMigrationGate "$@"
}

# EnsureDecentralizedLiveMigrationGate — enable CCLM gate via HCO; wait for KubeVirt sync.
EnsureDecentralizedLiveMigrationGate() {
    CclmEnsureDecentralizedLiveMigrationGate "$@"
}

# MaybeEnsureDecentralizedLiveMigration — enable CCLM gate on both source and destination clusters.
# Takes srcKc and dstKc so the function is topology-agnostic (hubspoke or spokespoke).
MaybeEnsureDecentralizedLiveMigration() {
    CclmMaybeEnsureDecentralizedLiveMigration "$@"
}

# WaitForSyncControllerReady — local Deployment Available only.
# Cross-cluster TCP to the peer sync-controller is covered by
# acm-interop-p2p-submariner-verify (before the OTE suite), not repeated here.
WaitForSyncControllerReady() {
    CclmWaitForSyncControllerReady "$@"
}

# MaybeWaitForSyncControllers — wait for sync controllers on both source and destination clusters.
# Takes srcKc and dstKc so the function is topology-agnostic (hubspoke or spokespoke).
MaybeWaitForSyncControllers() {
    CclmMaybeWaitForSyncControllers "$@"
}

# PreflightCclm ” verify ForkliftController CCLM gate and KubeVirt featureGates.
PreflightCclm() {
    typeset srcKc="${1:?}"
    typeset dstKc="${2:?}"
    typeset fcGate='' envVal=''

    [[ "${MTV__HS__PLAN_TYPE}" != 'live' ]] && return 0

    fcGate="$(MgmtOc get "forkliftcontroller/${MTV__HS__FORKLIFT_CONTROLLER_NAME}" \
        -n "${MTV__NAMESPACE}" \
        -o jsonpath='{.spec.feature_ocp_live_migration}' || true)"
    [[ "${fcGate}" == 'true' ]] || {
        printf 'ERROR: ForkliftController feature_ocp_live_migration is not enabled (got %q)
' "${fcGate}" >&2
        return 1
    }

    envVal="$(MgmtOc get "deployment/${MTV__HS__FORKLIFT_CONTROLLER_NAME}" \
        -n "${MTV__NAMESPACE}" \
        -o jsonpath='{.spec.template.spec.containers[*].env[?(@.name=="FEATURE_OCP_LIVE_MIGRATION")].value}' \
        || true)"
    [[ "${envVal}" == 'true' ]] || {
        printf 'ERROR: ForkliftController deployment FEATURE_OCP_LIVE_MIGRATION env is not true (got %q)
' "${envVal}" >&2
        return 1
    }

    # Explicit returns: JStep disables errexit via "$@" || rc=$?.
    HasDecentralizedLiveMigrationGate "${srcKc}" || return 1
    HasDecentralizedLiveMigrationGate "${dstKc}" || return 1
}

# PreflightSubmarinerNoGlobalnet — Globalnet breaks raw pod-IP sync routing.
# NotFound (daemonset or namespace) means Globalnet is absent → OK.
# Any other oc error (auth, network, bad kubeconfig) is a preflight failure.
PreflightSubmarinerNoGlobalnet() {
    CclmPreflightSubmarinerNoGlobalnet "$@"
}

# MaybePreflightSubmarinerNoGlobalnet — check both source and destination clusters.
# Takes srcKc and dstKc so the function is topology-agnostic (hubspoke or spokespoke).
MaybePreflightSubmarinerNoGlobalnet() {
    typeset srcKc="${1:?}"
    typeset dstKc="${2:?}"
    [[ "${MTV__HS__PLAN_TYPE}" != 'live' ]] && return 0

    # Explicit returns: JStep disables errexit via "$@" || rc=$?.
    PreflightSubmarinerNoGlobalnet "${srcKc}" 'src' || return 1
    PreflightSubmarinerNoGlobalnet "${dstKc}" 'dst' || return 1
}

# RefreshProviderInventory ” re-scan cluster KubeVirt inventory before live Plan validation.
RefreshProviderInventory() {
    typeset providerName="${1:?}"
    typeset ts=''

    ts="$(date -u +%s)"
    MgmtOc annotate "provider/${providerName}" -n "${MTV__NAMESPACE}" \
        "forklift.konveyor.io/inventory-refresh=${ts}" --overwrite
}

# RefreshProvidersForLivePlan ” providers must reflect current KubeVirt feature gates.
RefreshProvidersForLivePlan() {
    typeset srcProvider="${1:?}"
    typeset dstProvider="${2:?}"

    [[ "${MTV__HS__PLAN_TYPE}" != 'live' ]] && return 0

    # Explicit returns: JStep disables errexit via "$@" || rc=$?.
    RefreshProviderInventory "${srcProvider}" || return 1
    RefreshProviderInventory "${dstProvider}" || return 1
    MgmtOc wait "provider/${srcProvider}" -n "${MTV__NAMESPACE}" \
        --for=condition=Ready --timeout="${MTV__HS__PROVIDER_INVENTORY_REFRESH_WAIT}" \
        1>/dev/null || return 1
    MgmtOc wait "provider/${dstProvider}" -n "${MTV__NAMESPACE}" \
        --for=condition=Ready --timeout="${MTV__HS__PROVIDER_INVENTORY_REFRESH_WAIT}" \
        1>/dev/null || return 1
}

# PreflightAllSourceVmsRunning ” all source VMs must be Running for live migration.
PreflightAllSourceVmsRunning() {
    typeset kc="${1:?}"
    typeset vmPrefix="${2:?}"
    typeset vmNs="${3:?}"
    typeset -i i
    typeset phase

    for ((i = 1; i <= vmCount; i++)); do
        typeset vmName="${vmPrefix}-${i}"
        # Explicit return: cold plans skip the phase re-check below; without
        # || return 1 a missing VM is swallowed under JStep (errexit off).
        oc --kubeconfig="${kc}" get "virtualmachine/${vmName}" -n "${vmNs}" 1>/dev/null \
            || return 1

        if [[ "${MTV__HS__PLAN_TYPE}" == 'live' ]]; then
            phase="$(oc --kubeconfig="${kc}" get "virtualmachineinstance/${vmName}" -n "${vmNs}" \
                -o jsonpath='{.status.phase}' || true)"
            [[ "${phase}" == 'Running' ]] || {
                printf 'ERROR: Source VM %s is not Running (phase=%q)
' "${vmName}" "${phase}" >&2
                return 1
            }
        fi
    done
}

# GetVmRootDiskStorageClass — resolve root disk StorageClass for one source VM.
GetVmRootDiskStorageClass() {
    CclmGetVmRootDiskStorageClass "$@"
}

# PreflightVmStorageMapped — every Plan VM's root disk StorageClass must be in StorageMap.
# Checking only ${vmPrefix}-1 would miss a different SC on VM 2..N.
PreflightVmStorageMapped() {
    typeset srcKc="${1:?}"
    typeset vmPrefix="${2:?}"
    typeset vmNs="${3:?}"
    typeset storMapName="${4:?}"
    typeset -i i
    typeset vmName vmSc scUid mapJson mapped

    mapJson="$(MgmtOc get "storagemap/${storMapName}" -n "${MTV__NAMESPACE}" -o json)"

    for ((i = 1; i <= vmCount; i++)); do
        vmName="${vmPrefix}-${i}"
        # Explicit returns: JStep disables errexit via "$@" || rc=$?.
        vmSc="$(GetVmRootDiskStorageClass "${srcKc}" "${vmName}" "${vmNs}")" || return 1
        [[ -n "${vmSc}" ]] || {
            printf 'ERROR: No StorageClass found for %s\n' "${vmName}" >&2
            return 1
        }

        scUid="$(oc --kubeconfig="${srcKc}" get "storageclass/${vmSc}" \
            -o jsonpath='{.metadata.uid}' || true)"
        mapped="$(jq -r --arg sc "${vmSc}" --arg uid "${scUid}" \
            '[.spec.map[]? | select(.source.name == $sc or (.source.id != null and .source.id == $uid))] | length > 0' \
            <<<"${mapJson}")"
        [[ "${mapped}" == 'true' ]] || {
            printf 'ERROR: VM %s root disk StorageClass %s not mapped in %s\n' \
                "${vmName}" "${vmSc}" "${storMapName}" >&2
            return 1
        }
    done
}

# ----------------------------- Plan / Migration functions ---------------------

# CleanupDestinationStaleResources — remove VM/DV/PVC left on the destination
# cluster after a previous migration leg. Hardened body lives in cclm-common.sh.
CleanupDestinationStaleResources() {
    CclmCleanupDestinationStaleResources "$@"
}

# RequireHubSourceVmsForReturn — hub must hold the spoke-prefix VMs before
# return-leg spoke cleanup. Avoids deleting the only remaining copy when a
# standalone return runs after a failed/incomplete spoke→hub.
RequireHubSourceVmsForReturn() {
    typeset vmPrefix="${1:?}"
    typeset hubNs="${2:?}"
    typeset -i count="${3:?}"
    typeset -i i
    typeset vmName

    for ((i = 1; i <= count; i++)); do
        vmName="${vmPrefix}-${i}"
        MgmtOc get "virtualmachine/${vmName}" -n "${hubNs}" 1>/dev/null || {
            printf 'ERROR: return source virtualmachine/%s missing in hub ns %s; refusing spoke cleanup\n' \
                "${vmName}" "${hubNs}" >&2
            return 1
        }
    done
}

# BuildVmsJson — build the Plan spec.vms JSON array from VM prefix, ns, and count.
BuildVmsJson() {
    typeset vmPrefix="${1:?}"
    typeset vmNs="${2:?}"
    typeset -i count="${3:?}"
    typeset -i i
    typeset vmsJson='[]'

    for ((i = 1; i <= count; i++)); do
        vmsJson="$(jq -c \
            --arg name "${vmPrefix}-${i}" \
            --arg ns   "${vmNs}" \
            '. += [{"name": $name, "namespace": $ns}]' <<< "${vmsJson}")"
    done
    printf '%s' "${vmsJson}"
}

# ApplyPlan — create or update MTV Plan CR with multiple VMs on the hub.
ApplyPlan() {
    typeset planName="${1:?}"
    typeset srcProvider="${2:?}"
    typeset dstProvider="${3:?}"
    typeset netMapName="${4:?}"
    typeset storMapName="${5:?}"
    typeset targetNs="${6:?}"
    typeset vmsJson="${7:?}"

    CclmApplyPlan "${KUBECONFIG}" "${MTV__NAMESPACE}" "${planName}" \
        "${srcProvider}" "${dstProvider}" "${netMapName}" "${storMapName}" \
        "${targetNs}" "${vmsJson}" "${MTV__HS__PLAN_TYPE}"
}

# WaitPlanReady — wait for Plan Ready condition.
WaitPlanReady() {
    typeset planName="${1:?}"
    CclmWaitPlanReady "${KUBECONFIG}" "${MTV__NAMESPACE}" "${planName}" \
        "${MTV__HS__PLAN_READY_TIMEOUT}"
}

# ApplyMigration — create Migration CR referencing the Plan.
ApplyMigration() {
    typeset migName="${1:?}"
    typeset planName="${2:?}"

    CclmApplyMigration "${KUBECONFIG}" "${MTV__NAMESPACE}" "${migName}" "${planName}"
}

# ParseOcWaitDurationSeconds — convert oc wait duration (2h, 15m) to seconds.
ParseOcWaitDurationSeconds() {
    CclmParseOcWaitDurationSeconds "$@"
}

# PrintMigrationPipeline — log migration VM pipeline phases.
# Optional 2nd arg: oc --request-timeout (poll-loop remaining budget).
PrintMigrationPipeline() {
    typeset migName="${1:?}"
    typeset reqTimeout="${2:-}"
    CclmPrintMigrationPipeline "${KUBECONFIG}" "${MTV__NAMESPACE}" "${migName}" "${reqTimeout}"
}

# WaitMigrationSucceeded — poll until Migration Succeeded or Failed.
WaitMigrationSucceeded() {
    typeset migName="${1:?}"
    typeset vmPrefix="${2:?}"
    typeset srcKc="${3:?}"
    typeset srcNs="${4:?}"
    typeset dstKc="${5:?}"
    typeset dstNs="${6:?}"

    CclmWaitMigrationSucceeded "${KUBECONFIG}" "${MTV__NAMESPACE}" "${migName}" \
        "${MTV__HS__MIGRATION_TIMEOUT}" "${migrationPollInterval}" \
        "${vmPrefix}" "${srcKc}" "${srcNs}" "${dstKc}" "${dstNs}"
}

# VerifyAllVmsMigrated ” all destination VMIs must be Running after migration.
VerifyAllVmsMigrated() {
    typeset dstKc="${1:?}"
    typeset vmPrefix="${2:?}"
    typeset vmNs="${3:?}"
    typeset -i i
    typeset phase

    for ((i = 1; i <= vmCount; i++)); do
        typeset vmName="${vmPrefix}-${i}"
        phase="$(oc --kubeconfig="${dstKc}" get "virtualmachineinstance/${vmName}" -n "${vmNs}" \
            -o jsonpath='{.status.phase}' || true)"
        [[ "${phase}" == 'Running' ]] || {
            printf 'ERROR: Migrated VM %s not Running on destination (phase=%q)
' "${vmName}" "${phase}" >&2
            return 1
        }
    done
}

# ----------------------------- JUnit helpers ----------------------------------

# On failure, exit the enclosing subshell (do not return): with an ERR trap set,
# a non-zero return from a function does not reliably stop later steps under set -e.
JStep() {
    typeset name="${1:?}"; shift
    typeset -i t0=$SECONDS rc=0
    "$@" || rc=$?
    typeset -i elapsed=$(( SECONDS - t0 ))
    if (( rc == 0 )); then
        printf 'PASS\t%s\t%d\t\n' "${name}" "${elapsed}" >> "${junitFile}"
        return 0
    fi
    printf 'FAIL\t%s\t%d\tFailed (rc=%d); see diagnostics in hub-spoke-migration-diagnostics/\n' \
        "${name}" "${elapsed}" "${rc}" >> "${junitFile}"
    exit "${rc}"
}

# XmlEscape — replace XML special characters for attribute/text values.
XmlEscape() {
    CclmXmlEscape "$@"
}

WriteJunit() {
    [[ -n "${ARTIFACT_DIR:-}" ]] || return 0
    [[ -f "${junitFile}" ]] || return 0

    # Filename may include MTV__MIGRATION_SUFFIX so OTE forward/return legs that share
    # ARTIFACT_DIR do not overwrite each other. Suite/classname stay exactly the
    # step-registry name (hub-spoke-cclm-migration): legs are distinguished by the
    # existing [direction] testcase prefixes, same as classic both-directions output.
    typeset xmlFile="${ARTIFACT_DIR}/junit_hub_spoke_cclm_migration${migrationSuffix//-/_}.xml"
    mkdir -p "${ARTIFACT_DIR}"

    typeset -i total=0 failures=0 totalTime=0
    typeset status name elapsed failMsg

    while IFS=$'\t' read -r status name elapsed failMsg; do
        (( total++ )) || true
        (( totalTime += elapsed )) || true
        [[ "${status}" == 'FAIL' ]] && (( failures++ )) || true
    done < "${junitFile}"

    {
        typeset suiteName="${LP_QE__CR__TS_NAME__PFX__ACM:+${LP_QE__CR__TS_NAME__PFX__ACM}--}hub-spoke-cclm-migration"
        typeset escapedSuiteName; escapedSuiteName="$(XmlEscape "${suiteName}")"
        printf '<?xml version="1.0" encoding="UTF-8"?>\n'
        printf '<testsuite name="%s" tests="%d" failures="%d" errors="0" skipped="0" time="%d">\n' \
            "${escapedSuiteName}" "${total}" "${failures}" "${totalTime}"
        while IFS=$'\t' read -r status name elapsed failMsg; do
            typeset escapedName; escapedName="$(XmlEscape "${name}")"
            printf '  <testcase name="%s" classname="%s" time="%d">\n' \
                "${escapedName}" "${escapedSuiteName}" "${elapsed}"
            if [[ "${status}" == 'FAIL' ]]; then
                typeset escapedMsg; escapedMsg="$(XmlEscape "${failMsg}")"
                printf '    <failure message="%s">%s</failure>\n' \
                    "${escapedMsg}" "${escapedMsg}"
            fi
            printf '  </testcase>\n'
        done < "${junitFile}"
        printf '</testsuite>\n'
    } > "${xmlFile}"

    : "JUnit XML written ’ ${xmlFile} (${total} tests, ${failures} failures, ${totalTime}s total)"
    rm -f "${junitFile}"
}

# ----------------------------- Diagnostics ------------------------------------

# RedactDiagText — alias to shared helper (kept for call-site clarity).
RedactDiagText() {
    CclmRedactDiagText
}

DumpDirectionDiagnostics() {
    typeset direction="${1:?}"
    typeset planName="${2:?}"
    typeset migName="${3:?}"
    typeset srcKc="${4:?}"
    typeset dstKc="${5:?}"
    typeset srcNs="${6:?}"
    typeset dstNs="${7:?}"
    typeset vmPrefix="${8:?}"

    [[ -n "${ARTIFACT_DIR:-}" ]] || return 0
    typeset dirDiag="${ARTIFACT_DIR}/hub-spoke-migration-diagnostics/${direction}"
    mkdir -p "${dirDiag}"

    set +x
    MgmtOc get plan,migration,networkmap,storagemap,provider -n "${MTV__NAMESPACE}" -o json \
        | jq '[.items[]? | {name: .metadata.name, kind: .kind, namespace: .metadata.namespace, phase: (.status.phase // null), conditions: [.status.conditions[]? | {type, status, reason}], created: .metadata.creationTimestamp}]' \
        > "${dirDiag}/hub-mtv-resources.json" 2>&1 || true
    # (.message // "") so a null message cannot empty the artifact behind || true.
    MgmtOc get "plan/${planName}" -n "${MTV__NAMESPACE}" -o json \
        | jq '{name: .metadata.name, phase: (.status.phase // null), conditions: [.status.conditions[]? | {type, status, reason, message: ((.message // "") | gsub("\\b[0-9]+\\.[0-9]+\\.[0-9]+\\.[0-9]+\\b"; "<REDACTED-IP>") | gsub("https?://[^\\s\"]+"; "<REDACTED-URL>"))}], vms: [.spec.vms[]? | {name: .name}], targetNamespace: .spec.targetNamespace}' \
        > "${dirDiag}/plan-status.json" 2>&1 || true
    MgmtOc get "migration/${migName}" -n "${MTV__NAMESPACE}" -o json \
        | jq '{name: .metadata.name, phase: (.status.phase // null), conditions: [.status.conditions[]? | {type, status, reason, message: ((.message // "") | gsub("\\b[0-9]+\\.[0-9]+\\.[0-9]+\\.[0-9]+\\b"; "<REDACTED-IP>") | gsub("https?://[^\\s\"]+"; "<REDACTED-URL>"))}], started: .metadata.creationTimestamp}' \
        > "${dirDiag}/migration-status.json" 2>&1 || true
    MgmtOc get events -n "${MTV__NAMESPACE}" --sort-by='.lastTimestamp' -o json \
        | jq '[.items[]? | {type, reason, regarding: (.regarding.name // .involvedObject.name), message: ((.message // "") | gsub("\\b[0-9]+\\.[0-9]+\\.[0-9]+\\.[0-9]+\\b"; "<REDACTED-IP>") | gsub("https?://[^\\s\"]+"; "<REDACTED-URL>") | gsub("token=[^&\\s]+"; "token=<REDACTED>"))}]' \
        > "${dirDiag}/hub-mtv-events.json" 2>&1 || true
    set -x

    typeset -i i
    for ((i = 1; i <= vmCount; i++)); do
        typeset vmName="${vmPrefix}-${i}"
        set +x
        {
            oc --kubeconfig="${srcKc}" get "virtualmachine/${vmName}" \
                -n "${srcNs}" -o json 2>/dev/null \
                | jq '{name: .metadata.name, kind: .kind, phase: (.status.phase // null), ready: (.status.ready // null), created: .metadata.creationTimestamp}' || true
            oc --kubeconfig="${srcKc}" get "virtualmachineinstance/${vmName}" \
                -n "${srcNs}" -o json 2>/dev/null \
                | jq '{name: .metadata.name, kind: .kind, phase: (.status.phase // null), nodeName: "<REDACTED>", created: .metadata.creationTimestamp}' || true
            oc --kubeconfig="${dstKc}" get "virtualmachine/${vmName}" \
                -n "${dstNs}" -o json 2>/dev/null \
                | jq '{name: .metadata.name, kind: .kind, phase: (.status.phase // null), ready: (.status.ready // null), created: .metadata.creationTimestamp}' || true
            oc --kubeconfig="${dstKc}" get "virtualmachineinstance/${vmName}" \
                -n "${dstNs}" -o json 2>/dev/null \
                | jq '{name: .metadata.name, kind: .kind, phase: (.status.phase // null), nodeName: "<REDACTED>", created: .metadata.creationTimestamp}' || true
        } > "${dirDiag}/vm-${i}-status.json" 2>&1
        set -x
    done

    # VMIM status: allowlist only name/phase/conditions — no podIPs, node names, or annotations.
    oc --kubeconfig="${srcKc}" get vmim -n "${srcNs}" -o json 2>/dev/null \
        | jq '[.items[] | {name: .metadata.name, phase: .status.phase, conditions: (.status.conditions // [])}]' \
        > "${dirDiag}/source-vmim-status.json" 2>&1 || true
    oc --kubeconfig="${dstKc}" get vmim -n "${dstNs}" -o json 2>/dev/null \
        | jq '[.items[] | {name: .metadata.name, phase: .status.phase, conditions: (.status.conditions // [])}]' \
        > "${dirDiag}/dest-vmim-status.json" 2>&1 || true
    # virt-controller: errors/warnings only, then redact IPs/URLs (grep alone
    # keeps full lines — without RedactDiagText endpoints would land in artifacts).
    oc --kubeconfig="${srcKc}" logs -n "${MTV__HS__CNV_NAMESPACE}" \
        -l kubevirt.io=virt-controller --tail=200 2>/dev/null \
        | grep -E '^[EW][0-9]' \
        | RedactDiagText \
        > "${dirDiag}/source-virt-controller-errors.log" 2>&1 || true
    oc --kubeconfig="${dstKc}" logs -n "${MTV__HS__CNV_NAMESPACE}" \
        -l kubevirt.io=virt-controller --tail=200 2>/dev/null \
        | grep -E '^[EW][0-9]' \
        | RedactDiagText \
        > "${dirDiag}/dest-virt-controller-errors.log" 2>&1 || true
}

DumpDiagnostics() {
    typeset fwdTargetNs="${1:-${_fwdVmNs:-${MTV__HS__HUB_VM_NAMESPACE}}}"
    typeset revTargetNs="${2:-${_revVmNs:-${MTV__HS__SPOKE_VM_NAMESPACE}}}"
    # Plan/migration names always resolve via MTV__FWD__/MTV__HS__ defaults above;
    # no empty-string guards here (they could never fire).

    case "${cclmDirection}" in
    (both)
        # Leg 1 spoke→hub: same spoke-VM set, source on spoke.
        DumpDirectionDiagnostics "spoke-to-hub" \
            "${_revPlan:-${MTV__HS__SPOKE_TO_HUB_PLAN}}" "${_revMig:-${MTV__HS__SPOKE_TO_HUB_MIGRATION}}" \
            "${spokeKubeconfig}" "${KUBECONFIG}" \
            "${_revVmNs:-${MTV__HS__SPOKE_VM_NAMESPACE}}" "${revTargetNs}" \
            "${_revVmPrefix:-${MTV__HS__SPOKE_VM_PREFIX}}" || true
        # Leg 2 hub→spoke return: same spoke VMs now on hub after leg 1.
        # Use _revVmPrefix (spoke-vm prefix) and revTargetNs (where VMs landed on hub)
        # not _fwdVmPrefix (hub-vm) which only exists when P2P__HS__CREATE_HUB_VMS=true.
        DumpDirectionDiagnostics "hub-to-spoke-return" \
            "${_fwdPlan:-${MTV__HS__HUB_TO_SPOKE_PLAN}}" "${_fwdMig:-${MTV__HS__HUB_TO_SPOKE_MIGRATION}}" \
            "${KUBECONFIG}" "${spokeKubeconfig}" \
            "${revTargetNs}" "${fwdTargetNs}" \
            "${_revVmPrefix:-${MTV__HS__SPOKE_VM_PREFIX}}" || true
        ;;
    (spoke-to-hub)
        DumpDirectionDiagnostics "spoke-to-hub" \
            "${_revPlan:-${MTV__HS__SPOKE_TO_HUB_PLAN}}" "${_revMig:-${MTV__HS__SPOKE_TO_HUB_MIGRATION}}" \
            "${spokeKubeconfig}" "${KUBECONFIG}" \
            "${_revVmNs:-${MTV__HS__SPOKE_VM_NAMESPACE}}" "${revTargetNs}" \
            "${_revVmPrefix:-${MTV__HS__SPOKE_VM_PREFIX}}" || true
        ;;
    (hub-to-spoke)
        DumpDirectionDiagnostics "hub-to-spoke" \
            "${_fwdPlan:-${MTV__HS__HUB_TO_SPOKE_PLAN}}" "${_fwdMig:-${MTV__HS__HUB_TO_SPOKE_MIGRATION}}" \
            "${KUBECONFIG}" "${spokeKubeconfig}" \
            "${_fwdVmNs:-${MTV__HS__HUB_VM_NAMESPACE}}" "${fwdTargetNs}" \
            "${_fwdVmPrefix:-${MTV__HS__HUB_VM_PREFIX}}" || true
        ;;
    (hub-to-spoke-return)
        # Dedicated return leg (hub-spoke--return): spoke VMs now live on hub.
        DumpDirectionDiagnostics "hub-to-spoke-return" \
            "${_fwdPlan:-${MTV__HS__HUB_TO_SPOKE_PLAN}}" "${_fwdMig:-${MTV__HS__HUB_TO_SPOKE_MIGRATION}}" \
            "${KUBECONFIG}" "${spokeKubeconfig}" \
            "${revTargetNs}" "${fwdTargetNs}" \
            "${_revVmPrefix:-${MTV__HS__SPOKE_VM_PREFIX}}" || true
        ;;
    (spoke-to-spoke)
        DumpDirectionDiagnostics "spoke-to-spoke" \
            "${_fwdPlan}" "${_fwdMig}" \
            "${spokeKubeconfig}" "${destKubeconfig}" \
            "${_fwdVmNs}" "${fwdTargetNs}" \
            "${_fwdVmPrefix}" || true
        ;;
    (spoke-round-trip-ss)
        DumpDirectionDiagnostics "spoke-to-spoke-fwd" \
            "${_fwdPlan}" "${_fwdMig}" \
            "${spokeKubeconfig}" "${destKubeconfig}" \
            "${_fwdVmNs}" "${fwdTargetNs}" \
            "${_fwdVmPrefix}" || true
        DumpDirectionDiagnostics "spoke-to-spoke-rev" \
            "${_revPlan}" "${_revMig}" \
            "${destKubeconfig}" "${spokeKubeconfig}" \
            "${fwdTargetNs}" "${revTargetNs}" \
            "${_fwdVmPrefix}" || true
        ;;
    esac
    true
}

OnError() {
    typeset -i ec=$?
    DumpDiagnostics
    exit "${ec}"
}

# ----------------------------- Per-direction migration orchestrator ------------

RunOneMigrationDirection() {
    typeset direction="${1:?}"
    typeset srcProvider="${2:?}"
    typeset dstProvider="${3:?}"
    typeset netMapName="${4:?}"
    typeset storMapName="${5:?}"
    typeset planName="${6:?}"
    typeset migName="${7:?}"
    typeset vmPrefix="${8:?}"
    typeset vmNs="${9:?}"
    typeset targetNs="${10:?}"
    typeset srcKc="${11:?}"
    typeset dstKc="${12:?}"
    typeset vmsJson=''

    : "=== Starting ${direction} migration: ${srcProvider} ’ ${dstProvider} (${vmCount} VMs) ==="

    JStep "[${direction}] Preflight: Providers and Maps Ready" \
        PreflightHub "${srcProvider}" "${dstProvider}" "${netMapName}" "${storMapName}"
    JStep "[${direction}] Preflight: DecentralizedLiveMigration Gates" \
        MaybeEnsureDecentralizedLiveMigration "${srcKc}" "${dstKc}"
    JStep "[${direction}] Preflight: Sync Controllers Available (src + dst)" \
        MaybeWaitForSyncControllers "${srcKc}" "${dstKc}"
    JStep "[${direction}] Preflight: MTV CCLM Feature Gate Active" \
        PreflightCclm "${srcKc}" "${dstKc}"
    JStep "[${direction}] Preflight: Submariner No Globalnet" \
        MaybePreflightSubmarinerNoGlobalnet "${srcKc}" "${dstKc}"
    JStep "[${direction}] Preflight: Provider Inventory Refresh" \
        RefreshProvidersForLivePlan "${srcProvider}" "${dstProvider}"
    JStep "[${direction}] Preflight: All Source VMs Running" \
        PreflightAllSourceVmsRunning "${srcKc}" "${vmPrefix}" "${vmNs}"
    JStep "[${direction}] Preflight: VM Storage Class Mapped" \
        PreflightVmStorageMapped "${srcKc}" "${vmPrefix}" "${vmNs}" "${storMapName}"

    vmsJson="$(BuildVmsJson "${vmPrefix}" "${vmNs}" "${vmCount}")"

    # Always clean up stale VM/DV/PVC on the destination before Plan creation.
    # CleanupDestinationStaleResources skips any VMI already Running (idempotent).
    # On a clean first run the oc get calls return not-found and the function no-ops;
    # on re-runs or return legs it removes leftover objects that would cause
    # MTV PrepareTarget to reject the Plan with "Target VM already exists".
    JStep "[${direction}] Pre-migration: Cleanup stale destination resources" \
        CleanupDestinationStaleResources "${dstKc}" "${vmPrefix}" "${targetNs}" "${vmCount}"

    JStep "[${direction}] Migration: Apply Plan (${vmCount} VMs)" \
        ApplyPlan "${planName}" "${srcProvider}" "${dstProvider}" \
            "${netMapName}" "${storMapName}" "${targetNs}" "${vmsJson}"
    JStep "[${direction}] Migration: Plan Ready" \
        WaitPlanReady "${planName}"
    JStep "[${direction}] Migration: Apply Migration" \
        ApplyMigration "${migName}" "${planName}"
    JStep "[${direction}] Migration: Succeeded" \
        WaitMigrationSucceeded "${migName}" "${vmPrefix}" \
            "${srcKc}" "${vmNs}" "${dstKc}" "${targetNs}"
    JStep "[${direction}] Verification: All Destination VMIs Running" \
        VerifyAllVmsMigrated "${dstKc}" "${vmPrefix}" "${targetNs}"

    if [[ -n "${ARTIFACT_DIR:-}" ]]; then
        mkdir -p "${ARTIFACT_DIR}"
        set +x
        {
            MgmtOc get "plan/${planName}" -n "${MTV__NAMESPACE}" -o json \
                | jq '{name: .metadata.name, kind: .kind,
                       phase: (.status.phase // null),
                       conditions: [.status.conditions[]? |
                         {type, status, reason,
                          message: (.message
                            | gsub("\\b[0-9]+\\.[0-9]+\\.[0-9]+\\.[0-9]+\\b"; "<REDACTED-IP>")
                            | gsub("https?://[^\\s\"]+"; "<REDACTED-URL>"))}],
                       vms: [.spec.vms[]? | {name: .name}],
                       targetNamespace: .spec.targetNamespace}' || true
            MgmtOc get "migration/${migName}" -n "${MTV__NAMESPACE}" -o json \
                | jq '{name: .metadata.name, kind: .kind,
                       phase: (.status.phase // null),
                       conditions: [.status.conditions[]? |
                         {type, status, reason,
                          message: (.message
                            | gsub("\\b[0-9]+\\.[0-9]+\\.[0-9]+\\.[0-9]+\\b"; "<REDACTED-IP>")
                            | gsub("https?://[^\\s\"]+"; "<REDACTED-URL>"))}],
                       created: .metadata.creationTimestamp}' || true
            PrintMigrationPipeline "${migName}"
            typeset -i i
            for ((i = 1; i <= vmCount; i++)); do
                typeset vmName="${vmPrefix}-${i}"
                oc --kubeconfig="${srcKc}" get "virtualmachine/${vmName}" \
                    -n "${vmNs}" -o json 2>/dev/null \
                    | jq '{name: .metadata.name, kind: .kind, phase: (.status.phase // null),
                           ready: (.status.ready // null), created: .metadata.creationTimestamp}' || true
                oc --kubeconfig="${srcKc}" get "virtualmachineinstance/${vmName}" \
                    -n "${vmNs}" -o json 2>/dev/null \
                    | jq '{name: .metadata.name, kind: .kind, phase: (.status.phase // null),
                           nodeName: "<REDACTED>", created: .metadata.creationTimestamp}' || true
                oc --kubeconfig="${dstKc}" get "virtualmachine/${vmName}" \
                    -n "${targetNs}" -o json 2>/dev/null \
                    | jq '{name: .metadata.name, kind: .kind, phase: (.status.phase // null),
                           ready: (.status.ready // null), created: .metadata.creationTimestamp}' || true
                oc --kubeconfig="${dstKc}" get "virtualmachineinstance/${vmName}" \
                    -n "${targetNs}" -o json 2>/dev/null \
                    | jq '{name: .metadata.name, kind: .kind, phase: (.status.phase // null),
                           nodeName: "<REDACTED>", created: .metadata.creationTimestamp}' || true
            done
        } > "${ARTIFACT_DIR}/hub-spoke-${direction}-migration-status.txt" 2>&1 || true
        set -x
    fi
    true
}

# ----------------------------- Main -------------------------------------------

trap - ERR

typeset hubToSpokeTargetNs="${MTV__HS__HUB_TO_SPOKE_TARGET_NAMESPACE}"
typeset spokeToHubTargetNs="${MTV__HS__SPOKE_TO_HUB_TARGET_NAMESPACE}"

typeset -i cclmStepRc=0
# P2P__MIGRATION_DIRECTION controls which directions to run:
#   both                 — spoke→hub then hub→spoke return (default; classic single-step)
#   hub-to-spoke         — hub VMs (FWD/hub-vm-*) → spoke only
#   hub-to-spoke-return  — cleanup spoke sources, then return spoke-prefix VMs from hub → spoke
#                          (OTE return leg after spoke-to-hub; same VM set as "both" leg 2)
#   spoke-to-hub         — spoke VMs → hub only (OTE first execute leg)
#   spoke-to-spoke       — spoke-1 → spoke-2 (requires P2P__DEST__SPOKE_INDEX)
#   spoke-round-trip-ss  — spoke-1→spoke-2, cleanup spoke-1, then spoke-2→spoke-1 return
#
# The p2p-mtv-spoke-to-hub-migration wrapper step hardcodes this to "spoke-to-hub" so it can
# appear after a spoke upgrade in the same chain without conflicting with a prior hub-to-spoke step.
typeset cclmDirection="${P2P__MIGRATION_DIRECTION:-both}"

# Generalized provider / map names ” topology-agnostic aliases for spoke-spoke support.
# For hubspoke topologies these default to the MTV__HS* env vars (backward-compatible).
# For spoke-spoke topologies set MTV__SRC__PROVIDER / MTV__DST__PROVIDER and MTV__FWD* / MTV__REV*
# in the calling chain or workflow; hub/spoke-specific names are then unused.
#
# Forward direction: source cluster ’ destination cluster (hub-to-spoke OR spoke-to-spoke fwd)
typeset _fwdSrcProv="${MTV__SRC__PROVIDER:-${MTV__HS__HUB_PROVIDER}}"
typeset _fwdDstProv="${MTV__DST__PROVIDER:-${MTV__HS__SPOKE_PROVIDER}}"
typeset _fwdNetMap="${MTV__FWD__NETWORK_MAP:-${MTV__HS__HUB_TO_SPOKE_NETWORK_MAP}}"
typeset _fwdStorMap="${MTV__FWD__STORAGE_MAP:-${MTV__HS__HUB_TO_SPOKE_STORAGE_MAP}}"
typeset _fwdPlan="${MTV__FWD__PLAN:-${MTV__HS__HUB_TO_SPOKE_PLAN}}"
typeset _fwdMig="${MTV__FWD__MIGRATION:-${MTV__HS__HUB_TO_SPOKE_MIGRATION}}"
typeset _fwdVmPrefix="${MTV__FWD__VM_PREFIX:-${MTV__HS__HUB_VM_PREFIX}}"
typeset _fwdVmNs="${MTV__FWD__VM_NAMESPACE:-${MTV__HS__HUB_VM_NAMESPACE}}"
# Reverse direction: destination cluster ’ source cluster (spoke-to-hub OR spoke-to-spoke rev)
typeset _revSrcProv="${MTV__REV__SRC_PROVIDER:-${MTV__HS__SPOKE_PROVIDER}}"
typeset _revDstProv="${MTV__REV__DST_PROVIDER:-${MTV__HS__HUB_PROVIDER}}"
typeset _revNetMap="${MTV__REV__NETWORK_MAP:-${MTV__HS__SPOKE_TO_HUB_NETWORK_MAP}}"
typeset _revStorMap="${MTV__REV__STORAGE_MAP:-${MTV__HS__SPOKE_TO_HUB_STORAGE_MAP}}"
typeset _revPlan="${MTV__REV__PLAN:-${MTV__HS__SPOKE_TO_HUB_PLAN}}"
typeset _revMig="${MTV__REV__MIGRATION:-${MTV__HS__SPOKE_TO_HUB_MIGRATION}}"
typeset _revVmPrefix="${MTV__REV__VM_PREFIX:-${MTV__HS__SPOKE_VM_PREFIX}}"
typeset _revVmNs="${MTV__REV__VM_NAMESPACE:-${MTV__HS__SPOKE_VM_NAMESPACE}}"

# Early gates + endpoint resolution run in the parent. The migration body is
# wrapped in `(...) || cclmStepRc=$?`, which disables errexit inside the
# subshell, so soft failures there would continue into dispatch with empty
# endpoints. Fail here (before any marker / migration) instead.
[[ "${MTV__HS__PLAN_TYPE}" == 'live' || "${MTV__HS__PLAN_TYPE}" == 'cold' ]] || {
    printf 'ERROR: MTV__HS__PLAN_TYPE must be live or cold (got %q)\n' "${MTV__HS__PLAN_TYPE}" >&2
    exit 1
}
(( vmCount >= 1 )) || {
    printf 'ERROR: P2P__HS__VM_COUNT must be a positive integer (got %s)\n' "${P2P__HS__VM_COUNT}" >&2
    exit 1
}
[[ "${cclmDirection}" == 'both' \
|| "${cclmDirection}" == 'hub-to-spoke' \
|| "${cclmDirection}" == 'hub-to-spoke-return' \
|| "${cclmDirection}" == 'spoke-to-hub' \
|| "${cclmDirection}" == 'spoke-to-spoke' \
|| "${cclmDirection}" == 'spoke-round-trip-ss' ]] || {
    printf 'ERROR: P2P__MIGRATION_DIRECTION must be one of: both, hub-to-spoke, hub-to-spoke-return, spoke-to-hub, spoke-to-spoke, spoke-round-trip-ss (got %q)\n' "${cclmDirection}" >&2
    exit 1
}
# Paths from SHARED_DIR managed-cluster-kubeconfig-*; resolving in the parent
# also keeps DumpDiagnostics usable after the subshell exits.
ResolveSpokeKubeconfig || exit 1
if [[ "${cclmDirection}" == 'spoke-to-spoke' || "${cclmDirection}" == 'spoke-round-trip-ss' ]]; then
    ResolveDestKubeconfig || exit 1
else
    # Hub-spoke topologies: destination (fwd leg) defaults to the hub.
    destKubeconfig="${KUBECONFIG}"
fi
[[ -r "${destKubeconfig}" ]] || {
    printf 'ERROR: destination kubeconfig is not readable: %q\n' "${destKubeconfig}" >&2
    exit 1
}

(
    trap OnError ERR

    hubToSpokeTargetNs="${hubToSpokeTargetNs:-${_fwdVmNs}}"
    spokeToHubTargetNs="${spokeToHubTargetNs:-${_revVmNs}}"

    # Explicit exit: ) || disables errexit inside this subshell.
    MgmtOc get ns "${MTV__NAMESPACE}" 1>/dev/null || exit 1

    # Bidirectional hubspoke CCLM test:
    # Leg 1: Spoke’Hub (spoke-vm-* from spoke to hub), then cleanup on spoke.
    # Leg 2: Hub’Spoke return (same VMs, now hub-sourced, back to spoke).
    # This tests spoke’hub first to exercise both network directions and stress Submariner routing.
    
    if [[ "${cclmDirection}" == 'spoke-to-hub' || "${cclmDirection}" == 'both' ]]; then
        # Leg 1: Spoke’Hub
        RunOneMigrationDirection "spoke-to-hub" \
            "${_revSrcProv}" "${_revDstProv}" \
            "${_revNetMap}" "${_revStorMap}" \
            "${_revPlan}" "${_revMig}" \
            "${_revVmPrefix}" "${_revVmNs}" "${spokeToHubTargetNs}" \
            "${spokeKubeconfig}" "${KUBECONFIG}"

        # If "both", cleanup on spoke and run return leg
        if [[ "${cclmDirection}" == 'both' ]]; then
            JStep "[both] Post-leg-1: Hub source VMs present for return" \
                RequireHubSourceVmsForReturn \
                    "${_revVmPrefix}" "${spokeToHubTargetNs}" "${vmCount}"
            JStep "[both] Post-leg-1: Cleanup source spoke VM resources" \
                CleanupDestinationStaleResources \
                    "${spokeKubeconfig}" "${_revVmPrefix}" \
                    "${_revVmNs}" "${vmCount}"

            # Leg 2: Hub’Spoke return (same VMs, now in spokeToHubTargetNs on hub)
            RunOneMigrationDirection "hub-to-spoke-return" \
                "${_fwdSrcProv}" "${_fwdDstProv}" \
                "${_fwdNetMap}" "${_fwdStorMap}" \
                "${_fwdPlan}" "${_fwdMig}" \
                "${_revVmPrefix}" "${spokeToHubTargetNs}" "${hubToSpokeTargetNs}" \
                "${KUBECONFIG}" "${spokeKubeconfig}"
        fi
    fi

    # Hub→Spoke: forward hub-vm-* migrate from hub to spoke (not the round-trip return).
    if [[ "${cclmDirection}" == 'hub-to-spoke' ]]; then
        RunOneMigrationDirection "hub-to-spoke" \
            "${_fwdSrcProv}" "${_fwdDstProv}" \
            "${_fwdNetMap}" "${_fwdStorMap}" \
            "${_fwdPlan}" "${_fwdMig}" \
            "${_fwdVmPrefix}" "${_fwdVmNs}" "${hubToSpokeTargetNs}" \
            "${KUBECONFIG}" "${spokeKubeconfig}"
    fi

    # Hub→Spoke return: same spoke-prefix VMs that landed on the hub after spoke-to-hub.
    # OTE fourth-leg suite runs this as a separate execute after mid-suite verify.
    if [[ "${cclmDirection}" == 'hub-to-spoke-return' ]]; then
        # Refuse cleanup when hub lacks the return sources (failed/absent forward leg).
        JStep "[hub-to-spoke-return] Hub source VMs present for return" \
            RequireHubSourceVmsForReturn \
                "${_revVmPrefix}" "${spokeToHubTargetNs}" "${vmCount}"
        JStep "[hub-to-spoke-return] Cleanup source spoke VM resources" \
            CleanupDestinationStaleResources \
                "${spokeKubeconfig}" "${_revVmPrefix}" \
                "${_revVmNs}" "${vmCount}"

        RunOneMigrationDirection "hub-to-spoke-return" \
            "${_fwdSrcProv}" "${_fwdDstProv}" \
            "${_fwdNetMap}" "${_fwdStorMap}" \
            "${_fwdPlan}" "${_fwdMig}" \
            "${_revVmPrefix}" "${spokeToHubTargetNs}" "${hubToSpokeTargetNs}" \
            "${KUBECONFIG}" "${spokeKubeconfig}"
    fi
    # Spoke-to-spoke: spoke-1 VMs ’ spoke-2 (single direction).
    # Requires P2P__DEST__SPOKE_INDEX (or P2P__DEST__KUBECONFIG) to identify spoke-2.
    # MTV management plane (MgmtOc / KUBECONFIG) remains the ACM hub regardless of topology.
    if [[ "${cclmDirection}" == 'spoke-to-spoke' ]]; then
        RunOneMigrationDirection "spoke-to-spoke" \
            "${_fwdSrcProv}" "${_fwdDstProv}" \
            "${_fwdNetMap}" "${_fwdStorMap}" \
            "${_fwdPlan}" "${_fwdMig}" \
            "${_fwdVmPrefix}" "${_fwdVmNs}" "${hubToSpokeTargetNs}" \
            "${spokeKubeconfig}" "${destKubeconfig}"
    fi

    # Spoke-round-trip-ss: spoke-1 VMs ’ spoke-2, cleanup spoke-1, then spoke-2 ’ spoke-1 return.
    # Requires P2P__DEST__SPOKE_INDEX (or P2P__DEST__KUBECONFIG) to identify spoke-2.
    if [[ "${cclmDirection}" == 'spoke-round-trip-ss' ]]; then
        # Leg 1: spoke-1 ’ spoke-2
        RunOneMigrationDirection "spoke-to-spoke-fwd" \
            "${_fwdSrcProv}" "${_fwdDstProv}" \
            "${_fwdNetMap}" "${_fwdStorMap}" \
            "${_fwdPlan}" "${_fwdMig}" \
            "${_fwdVmPrefix}" "${_fwdVmNs}" "${hubToSpokeTargetNs}" \
            "${spokeKubeconfig}" "${destKubeconfig}"

        JStep "[spoke-round-trip-ss] Post-leg-1: Cleanup spoke-1 source VM resources" \
            CleanupDestinationStaleResources \
                "${spokeKubeconfig}" "${_fwdVmPrefix}" \
                "${_fwdVmNs}" "${vmCount}"

        # Leg 2: spoke-2 ’ spoke-1 return (same VMs, now in hubToSpokeTargetNs on spoke-2)
        RunOneMigrationDirection "spoke-to-spoke-rev" \
            "${_revSrcProv}" "${_revDstProv}" \
            "${_revNetMap}" "${_revStorMap}" \
            "${_revPlan}" "${_revMig}" \
            "${_fwdVmPrefix}" "${hubToSpokeTargetNs}" "${spokeToHubTargetNs}" \
            "${destKubeconfig}" "${spokeKubeconfig}"
    fi

    true
) || cclmStepRc=$?

WriteJunit

if (( cclmStepRc != 0 )); then
    DumpDiagnostics "${hubToSpokeTargetNs:-${_fwdVmNs:-${MTV__HS__HUB_VM_NAMESPACE}}}" \
                    "${spokeToHubTargetNs:-${_revVmNs:-${MTV__HS__SPOKE_VM_NAMESPACE}}}"
    if [[ "${isCclmDebugMode}" == 'true' ]]; then
        printf 'WARNING: p2p-mtv-execute-hub-spoke-migration failed (rc=%d); not failing job (debug mode)
' "${cclmStepRc}" >&2
    else
        exit "${cclmStepRc}"
    fi
fi

true
