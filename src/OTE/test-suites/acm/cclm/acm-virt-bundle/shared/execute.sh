#!/bin/bash
#
# Execute MTV cross-cluster live migration (CCLM) for one spoke leg.
#
# The forward and return launchers both exec this file. Spoke indexes, plan
# names, map names, MTV__MIGRATION_SUFFIX, and destination cleanup come from
# the scenario env.
#
set -Eeuxo pipefail; shopt -s inherit_errexit

# Topology-agnostic helpers (see cclm-common.sh header for the full Cclm* list).
# 2spoke orchestration stays in this file; hub-spoke uses hub-spoke.sh (separate CI job).
# shellcheck disable=SC1091
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/cclm-common.sh"
CclmInitTempDir

# Step-ref defaults. A value already set by the job or the scenario is kept.
: "${MTV__CLEANUP_DEST_BEFORE_MIGRATION:=false}"
: "${MTV__CNV_NAMESPACE:=openshift-cnv}"
: "${MTV__DESTINATION_PROVIDER:=}"
: "${MTV__DEST__SPOKE_INDEX:=2}"
: "${MTV__DEST__SPOKE_KUBECONFIG:=}"
: "${MTV__ENSURE_DECENTRALIZED_LIVE_MIGRATION:=true}"
: "${MTV__FORKLIFT_CONTROLLER_NAME:=forklift-controller}"
: "${MTV__HCO_NAME:=kubevirt-hyperconverged}"
: "${MTV__KUBEVIRT_NAME:=kubevirt-kubevirt-hyperconverged}"
: "${MTV__MIGRATION_NAME:=cclm-run-1}"
: "${MTV__MIGRATION_POLL_INTERVAL_SECONDS:=30}"
: "${MTV__MIGRATION_SUFFIX:=}"
: "${MTV__MIGRATION_TIMEOUT:=15m}"
: "${MTV__NAMESPACE:=openshift-mtv}"
: "${MTV__NETWORK_MAP_NAME:=spoke-network-map}"
: "${MTV__PLAN_KUBECONFIG:=}"
: "${MTV__PLAN_NAME:=cclm-plan}"
: "${MTV__PLAN_READY_TIMEOUT:=15m}"
: "${MTV__PLAN_REQUIRE_SYSTEM_ADMIN_DENY:=false}"
: "${MTV__PLAN_TYPE:=live}"
: "${MTV__PLAN_WEBHOOK_CONFIG_NAME:=mtv-plan-webhook-validating-configuration}"
: "${MTV__PLAN_WEBHOOK_IDENTITY_TEST:=true}"
: "${MTV__PROVIDER_INVENTORY_REFRESH_WAIT:=5m}"
: "${MTV__PROVIDER_NAMESPACE:=mtv-integrations}"
: "${MTV__SOURCE_PROVIDER:=}"
: "${MTV__SOURCE_SPOKE_INDEX:=1}"
: "${MTV__SOURCE_SPOKE_KUBECONFIG:=}"
: "${MTV__STORAGE_MAP_NAME:=spoke-storage-map}"
: "${MTV__SYNC_CONTROLLER_WAIT:=10m}"
# Must be < MTV__MIGRATION_TIMEOUT (15m) or the stuck detector never fires before
# the generic migration deadline.
: "${MTV__SYNC_STUCK_MINUTES:=10}"
: "${MTV__TEST_VM_COUNT:=1}"
: "${MTV__TEST_VM_NAME:=test-vm-1}"
: "${MTV__TEST_VM_NAMESPACE:=vm-migration-test}"
: "${MTV__TEST_VM_TARGET_NAMESPACE:=}"
: "${MTV__VM_SSH_VERIFY:=true}"
: "${P2P__CCLM__DEBUG_MODE:=false}"
: "${P2P__HS__SPOKE_VM_PREFIX:=test-vm}"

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
    # Disable xtrace: proxy-conf.sh may set HTTP_PROXY with embedded credentials.
    typeset _wasTracing=''
    [[ $- == *x* ]] && _wasTracing=true || _wasTracing=false
    set +x
    # shellcheck disable=SC1090
    source "${SHARED_DIR}/proxy-conf.sh"
    [[ "${_wasTracing}" == "true" ]] && set -x
fi

[[ -n "${KUBECONFIG:-}" ]]
[[ -r "${KUBECONFIG}" ]]

typeset -i migrationPollInterval="${MTV__MIGRATION_POLL_INTERVAL_SECONDS}"
typeset -i sourceSpokeIndex="${MTV__SOURCE_SPOKE_INDEX}"
typeset -i destSpokeIndex="${MTV__DEST__SPOKE_INDEX}"
typeset -i syncStuckMinutes="${MTV__SYNC_STUCK_MINUTES}"
typeset -i vmCount="${MTV__TEST_VM_COUNT}"
typeset cclmDebugMode="${P2P__CCLM__DEBUG_MODE}"
typeset vmSshVerify="${MTV__VM_SSH_VERIFY}"
# Suffix applied to all artifact names (status file, diag dir, JUnit XML, JUnit suite name).
# Empty string for the forward leg; "-return" for the return leg.
typeset migrationSuffix="${MTV__MIGRATION_SUFFIX}"
# When true, clean up stale VM/DV/PVC on the destination before Plan creation.
# Required for the return leg (destination may still hold the pre-forward-migration VM).
typeset cleanupDestBeforeMigration="${MTV__CLEANUP_DEST_BEFORE_MIGRATION}"

(( vmCount >= 1 )) \
    || { printf 'ERROR: MTV__TEST_VM_COUNT must be a positive integer (got: %s)\n' "${MTV__TEST_VM_COUNT}" >&2; false; }

# Per-VM Synchronization start times (1-based). -1 = not in Running sync.
# Use -1 (not 0): SECONDS can be 0 early in the process, and `(( t )) || t=$SECONDS`
# would keep resetting a 0 start time. A shared timer would also let VM 2 inherit
# VM 1's elapsed time when they enter/leave Synchronization on adjacent polls.
typeset -a syncPhaseStartedAtByVm
typeset -i _syncIdx
for (( _syncIdx = 1; _syncIdx <= vmCount; _syncIdx++ )); do
    syncPhaseStartedAtByVm[_syncIdx]=-1
done
unset _syncIdx

# Temp file accumulating tab-separated JUnit records (PASS/FAIL/WARN\tname\telapsed\t[msg]).
typeset -r junitFile="${TMPDIR:-/tmp}/cclm${migrationSuffix}-junit-$$.tsv"

typeset sourceKubeconfig="${MTV__SOURCE_SPOKE_KUBECONFIG}"
typeset destKubeconfig="${MTV__DEST__SPOKE_KUBECONFIG}"
typeset targetNs="${MTV__TEST_VM_TARGET_NAMESPACE}"
typeset diagDir=""
typeset sourceProvider="${MTV__SOURCE_PROVIDER}"
typeset destinationProvider="${MTV__DESTINATION_PROVIDER}"

# VmName — return the VM name for a 1-based index.
# When vmCount=1 returns MTV__TEST_VM_NAME unchanged (backward compat).
# Multi-VM uses P2P__HS__SPOKE_VM_PREFIX (same as verify.sh / hub-spoke.sh).
function VmName () {
    typeset -i idx="${1:?}"; (($#)) && shift
    if (( vmCount == 1 )); then
        printf '%s' "${MTV__TEST_VM_NAME}"
    else
        printf '%s-%d' "${P2P__HS__SPOKE_VM_PREFIX:-test-vm}" "${idx}"
    fi
    true
}

# HubOc — run oc against the ACM hub.
function HubOc () {
    oc --kubeconfig="${KUBECONFIG}" "$@"
}

# planKubeconfig — optional override for Plan/Migration create (MTV__PLAN_KUBECONFIG).
# Defaults to hub KUBECONFIG. ACM-52415 is hard-fail (ProbePlanCreateAsSystemAdmin);
# there is no kube:admin workaround path.
typeset planKubeconfig="${MTV__PLAN_KUBECONFIG:-${KUBECONFIG}}"

# PlanHubOc — hub oc for Plan/Migration create (may use MTV__PLAN_KUBECONFIG).
function PlanHubOc () {
    oc --kubeconfig="${planKubeconfig}" "$@"
}

# SourceOc — run oc against the source spoke.
function SourceOc () {
    oc --kubeconfig="${sourceKubeconfig}" "$@"
}

# DestOc — run oc against the destination spoke.
function DestOc () {
    oc --kubeconfig="${destKubeconfig}" "$@"
}

# BuildPlanJson — Plan CR JSON for name $1 (same shape as ApplyPlan).
function BuildPlanJson () {
    typeset planName="${1:?}"
    typeset -i i
    typeset vmsJson="[]"

    for (( i = 1; i <= vmCount; i++ )); do
        vmsJson="$(jq -cn \
            --argjson vms "${vmsJson}" \
            --arg name "$(VmName "${i}")" \
            --arg ns "${MTV__TEST_VM_NAMESPACE}" \
            '$vms + [{"name": $name, "namespace": $ns}]')"
    done

    jq -cn \
        --arg planName "${planName}" \
        --arg ns "${MTV__PROVIDER_NAMESPACE}" \
        --arg srcProvider "${sourceProvider}" \
        --arg dstProvider "${destinationProvider}" \
        --arg tgtNs "${targetNs}" \
        --arg netMap "${MTV__NETWORK_MAP_NAME}" \
        --arg storMap "${MTV__STORAGE_MAP_NAME}" \
        --argjson vms "${vmsJson}" \
        --arg planType "${MTV__PLAN_TYPE}" \
        '{
            "apiVersion": "forklift.konveyor.io/v1beta1",
            "kind": "Plan",
            "metadata": {"name": $planName, "namespace": $ns},
            "spec": {
                "provider": {
                    "source": {"name": $srcProvider, "namespace": $ns},
                    "destination": {"name": $dstProvider, "namespace": $ns}
                },
                "targetNamespace": $tgtNs,
                "map": {
                    "network": {"name": $netMap, "namespace": $ns},
                    "storage": {"name": $storMap, "namespace": $ns}
                },
                "vms": $vms,
                "type": $planType
            }
        }'
}

# AssertPlanWebhookPresent — TC-B5: do not green the job by deleting/disabling the webhook.
# Object presence alone is not enough: a mis-scoped or Ignore-policy webhook leaves
# Plan CREATE unguarded. Require a Fail-policy webhook whose rules cover
# forklift.konveyor.io plans CREATE for namespaced Plans (empty namespaceSelector
# matches all namespaces, including MTV__PROVIDER_NAMESPACE).
function AssertPlanWebhookPresent () {
    typeset whName="${MTV__PLAN_WEBHOOK_CONFIG_NAME:-mtv-plan-webhook-validating-configuration}"
    typeset whJson
    typeset -i ok=0

    whJson="$(HubOc get "validatingwebhookconfiguration/${whName}" -o json)" || {
        printf 'ERROR: %s missing; Plan admission webhook must stay enabled\n' "${whName}" >&2
        return 1
    }

    # Evaluate namespaceSelector against the provider namespace's real label set
    # (admission matches the full object, not a synthetic name-only map).
    typeset nsLabelsJson
    nsLabelsJson="$(HubOc get "namespace/${MTV__PROVIDER_NAMESPACE}" -o json \
        | jq -c '.metadata.labels // {}')" || {
        printf 'ERROR: failed to get labels for namespace %s\n' \
            "${MTV__PROVIDER_NAMESPACE}" >&2
        return 1
    }

    # Accept resources plans, *, and */* (all resources + subresources).
    ok="$(jq -r --argjson ns_labels "${nsLabelsJson}" '
        def labels_match($want; $have):
          all(($want // {}) | to_entries[]; $have[.key] == .value);
        def expr_match($e; $have):
          if $e.operator == "In" then
            ($have[$e.key] as $v | $v != null and (($e.values // []) | index($v) != null))
          elif $e.operator == "NotIn" then
            ($have[$e.key] as $v | $v == null or (($e.values // []) | index($v) == null))
          elif $e.operator == "Exists" then
            ($have | has($e.key))
          elif $e.operator == "DoesNotExist" then
            ($have | has($e.key) | not)
          else false end;
        def ns_selected:
          (.namespaceSelector // {}) as $sel
          | labels_match($sel.matchLabels; $ns_labels)
            and all(($sel.matchExpressions // [])[]; expr_match(.; $ns_labels));
        def resources_cover_plans:
          ((.resources // [])
           | (index("plans") != null or index("*") != null or index("*/*") != null));
        [.webhooks[]?
         | select((.failurePolicy // "") == "Fail")
         | select(ns_selected)
         | select(
             any(.rules[]?;
               ((.apiGroups // []) | (index("forklift.konveyor.io") != null or index("*") != null))
               and resources_cover_plans
               and ((.operations // []) | (index("CREATE") != null or index("*") != null))
               and ((.scope // "*") == "*" or .scope == "Namespaced")
             )
           )
        ] | length
        ' <<<"${whJson}")"

    if (( ok < 1 )); then
        printf 'ERROR: %s exists but does not enforce Plan CREATE (forklift.konveyor.io/plans) ' "${whName}" >&2
        printf 'with failurePolicy=Fail in namespace %s\n' "${MTV__PROVIDER_NAMESPACE}" >&2
        printf 'webhooks=%s\n' "$(jq -c '[.webhooks[]? | {name, failurePolicy, namespaceSelector, rules}]' \
            <<<"${whJson}")" >&2
        return 1
    fi
}

# ProbePlanCreateAsSystemAdmin — installer system:admin Plan create under validate.mtv.plan.
# ACM-52415 hard-fail: if system:admin is denied (Constrained Impersonation /
# Authorization check for cluster access failed), abort immediately — no kube:admin
# workaround. If admission allows system:admin, return 0 and continue. Skip when identity
# is not system:admin unless MTV__PLAN_REQUIRE_SYSTEM_ADMIN_DENY=true.
function ProbePlanCreateAsSystemAdmin () {
    typeset whoami probeName planJson errFile outFile
    typeset -i rc=0

    [[ "${MTV__PLAN_WEBHOOK_IDENTITY_TEST}" == "true" ]] || {
        : "MTV__PLAN_WEBHOOK_IDENTITY_TEST!=true; skipping system:admin Plan admission probe"
        return 0
    }

    whoami="$(HubOc whoami)"
    if [[ "${whoami}" != "system:admin" ]]; then
        if [[ "${MTV__PLAN_REQUIRE_SYSTEM_ADMIN_DENY}" == "true" ]]; then
            printf 'ERROR: hub whoami=%s but MTV__PLAN_REQUIRE_SYSTEM_ADMIN_DENY=true\n' "${whoami}" >&2
            exit 1
        fi
        : "Hub whoami=${whoami}; skip system:admin Plan webhook probe"
        return 0
    fi

    probeName="${MTV__PLAN_NAME}-webhook-deny-probe"
    planJson="$(BuildPlanJson "${probeName}")"
    errFile="$(CclmMktemp)"
    outFile="$(CclmMktemp)"
    # dry-run=server still hits validating admission; leaves no Plan object behind.
    set +e
    printf '%s\n' "${planJson}" | HubOc create -f - --dry-run=server >"${outFile}" 2>"${errFile}"
    rc=$?
    set -e

    if [[ -n "${ARTIFACT_DIR:-}" ]]; then
        mkdir -p "${ARTIFACT_DIR}/plan-webhook-identity"
        {
            printf 'whoami=%s\nrc=%d\n' "${whoami}" "${rc}"
            printf '--- stderr ---\n'
            cat "${errFile}"
            printf '\n--- stdout ---\n'
            cat "${outFile}"
        } | CclmRedactDiagText \
            > "${ARTIFACT_DIR}/plan-webhook-identity/system-admin-plan-probe${migrationSuffix}.txt"
    fi

    if (( rc == 0 )); then
        : "Plan create as system:admin allowed by validate.mtv.plan"
        rm -f "${errFile}" "${outFile}"
        return 0
    fi

    if grep -qE 'validate\.mtv\.plan|Authorization check for cluster access failed' "${errFile}"; then
        printf 'ERROR: ACM-52415 — ACM MTV Plan admission denied system:admin ' >&2
        printf '(validate.mtv.plan / Constrained Impersonation; Authorization check for cluster access failed). Hard-fail; no kube:admin workaround.\n' >&2
        CclmRedactDiagText < "${errFile}" >&2
        rm -f "${errFile}" "${outFile}"
        return 1
    fi

    printf 'ERROR: system:admin Plan create failed with unexpected error:\n' >&2
    CclmRedactDiagText < "${errFile}" >&2
    rm -f "${errFile}" "${outFile}"
    return 1
}

# ResolveSpokeKubeconfigs — source and destination spoke admin kubeconfigs.
# Two-spoke only (indexes ≥ 1). Hub-spoke verify uses verify.sh, which treats
# index 0 as the hub KUBECONFIG sentinel.
function ResolveSpokeKubeconfigs () {
    [[ -n "${SHARED_DIR}" ]]

    if [[ -z "${sourceKubeconfig}" ]]; then
        if [[ -r "${SHARED_DIR}/managed-cluster-kubeconfig-${sourceSpokeIndex}" ]]; then
            sourceKubeconfig="${SHARED_DIR}/managed-cluster-kubeconfig-${sourceSpokeIndex}"
        elif (( sourceSpokeIndex == 1 )) && [[ -r "${SHARED_DIR}/managed-cluster-kubeconfig" ]]; then
            sourceKubeconfig="${SHARED_DIR}/managed-cluster-kubeconfig"
        else
            printf 'ERROR: Source spoke kubeconfig not found for index %d\n' "${sourceSpokeIndex}" >&2
            return 1
        fi
    fi
    [[ -r "${sourceKubeconfig}" ]] || return 1

    if [[ -z "${destKubeconfig}" ]]; then
        if [[ -r "${SHARED_DIR}/managed-cluster-kubeconfig-${destSpokeIndex}" ]]; then
            destKubeconfig="${SHARED_DIR}/managed-cluster-kubeconfig-${destSpokeIndex}"
        elif (( destSpokeIndex == 1 )) && [[ -r "${SHARED_DIR}/managed-cluster-kubeconfig" ]]; then
            destKubeconfig="${SHARED_DIR}/managed-cluster-kubeconfig"
        else
            printf 'ERROR: Destination spoke kubeconfig not found for index %d\n' "${destSpokeIndex}" >&2
            return 1
        fi
    fi
    [[ -r "${destKubeconfig}" ]] || return 1
}

# ResolveProviderName — read a provider name resolved by p2p-mtv-wait-acm-providers from
# SHARED_DIR/mtv-acm-provider-name-<spokeIndex> when the caller did not pin an explicit name.
function ResolveProviderName () {
    typeset -n _out="${1:?}"; (($#)) && shift
    typeset spokeIndex="${1:?}"; (($#)) && shift
    typeset sharedFile="${SHARED_DIR}/mtv-acm-provider-name-${spokeIndex}"

    [[ -n "${_out}" ]] && return 0
    [[ -s "${sharedFile}" ]] || {
        printf 'ERROR: no provider name for spoke index %s (set MTV__SOURCE_PROVIDER/' "${spokeIndex}" >&2
        printf 'MTV__DESTINATION_PROVIDER, or run p2p-mtv-wait-acm-providers first)\n' >&2
        return 1
    }
    _out="$(tr -d '[:space:]' < "${sharedFile}")"
}

# ResolveProviderNames — fill in sourceProvider/destinationProvider from ACM discovery
# (p2p-mtv-wait-acm-providers), keyed by the same spoke index used for kubeconfig resolution,
# unless MTV__SOURCE_PROVIDER/MTV__DESTINATION_PROVIDER pinned them explicitly.
function ResolveProviderNames () {
    ResolveProviderName sourceProvider "${sourceSpokeIndex}" || return 1
    ResolveProviderName destinationProvider "${destSpokeIndex}" || return 1
}

# DumpDiagnostics — write MTV and VM state to ARTIFACT_DIR on failure.
# Spoke kubeconfigs/targetNs are resolved in the parent before the migration
# subshell so this still sees real paths after `(...) || cclmStepRc=$?`.
# Skip spoke queries when a path is empty/unreadable (resolution never ran or
# failed) instead of dumping against the wrong/empty kubeconfig.
# ARTIFACT_DIR is publicly readable: every dump is passed through CclmRedactDiagText
# (IPs/URLs/token=/password=); avoid -o wide so pod/VMI IPs and nodenames stay out.
function DumpDiagnostics () {
    [[ -n "${ARTIFACT_DIR:-}" ]] || return 0
    diagDir="${ARTIFACT_DIR}/mtv-live-migration${migrationSuffix}-diagnostics"
    mkdir -p "${diagDir}"
    HubOc get plan,migration,networkmap,storagemap,provider -n "${MTV__PROVIDER_NAMESPACE}" \
        2>&1 | CclmRedactDiagText > "${diagDir}/hub-mtv-resources.txt" || true
    HubOc describe "plan/${MTV__PLAN_NAME}" -n "${MTV__PROVIDER_NAMESPACE}" \
        2>&1 | CclmRedactDiagText > "${diagDir}/plan-describe.txt" || true
    HubOc describe "migration/${MTV__MIGRATION_NAME}" -n "${MTV__PROVIDER_NAMESPACE}" \
        2>&1 | CclmRedactDiagText > "${diagDir}/migration-describe.txt" || true
    HubOc get events -n "${MTV__PROVIDER_NAMESPACE}" --sort-by='.lastTimestamp' \
        2>&1 | CclmRedactDiagText > "${diagDir}/hub-mtv-events.txt" || true

    typeset canSource=false canDest=false
    if [[ -n "${sourceKubeconfig}" && -r "${sourceKubeconfig}" ]]; then
        canSource=true
    else
        printf 'skip source spoke diagnostics: sourceKubeconfig unset or unreadable (%q)\n' \
            "${sourceKubeconfig:-}" > "${diagDir}/source-spoke-skipped.txt"
    fi
    if [[ -n "${destKubeconfig}" && -r "${destKubeconfig}" && -n "${targetNs}" ]]; then
        canDest=true
    else
        printf 'skip dest spoke diagnostics: destKubeconfig/targetNs unset or unreadable (kc=%q ns=%q)\n' \
            "${destKubeconfig:-}" "${targetNs:-}" > "${diagDir}/dest-spoke-skipped.txt"
    fi

    typeset -i k
    for (( k = 1; k <= vmCount; k++ )); do
        typeset vn
        vn="$(VmName "${k}")"
        if [[ "${canSource}" == true ]]; then
            SourceOc get "virtualmachine/${vn}" "virtualmachineinstance/${vn}" \
                -n "${MTV__TEST_VM_NAMESPACE}" \
                -o custom-columns=KIND:.kind,NAME:.metadata.name,PHASE:.status.phase \
                2>&1 | CclmRedactDiagText > "${diagDir}/source-vm-${vn}.txt" || true
            SourceOc get vmim -n "${MTV__TEST_VM_NAMESPACE}" -o json 2>/dev/null \
                | jq 'del(.items[].metadata.annotations,
                          .items[].metadata.managedFields)' \
                | CclmRedactDiagText > "${diagDir}/source-vmim-${vn}.yaml" || true
        fi
        if [[ "${canDest}" == true ]]; then
            DestOc get "virtualmachine/${vn}" "virtualmachineinstance/${vn}" \
                -n "${targetNs}" \
                -o custom-columns=KIND:.kind,NAME:.metadata.name,PHASE:.status.phase \
                2>&1 | CclmRedactDiagText > "${diagDir}/dest-vm-${vn}.txt" || true
            DestOc get vmim -n "${targetNs}" -o json 2>/dev/null \
                | jq 'del(.items[].metadata.annotations,
                          .items[].metadata.managedFields)' \
                | CclmRedactDiagText > "${diagDir}/dest-vmim-${vn}.yaml" || true
        fi
    done
    if [[ "${canDest}" == true ]]; then
        DestOc get datavolume,pvc,pods -n "${targetNs}" \
            2>&1 | CclmRedactDiagText > "${diagDir}/dest-storage.txt" || true
        DestOc get pods -n "${MTV__CNV_NAMESPACE}" \
            2>&1 | CclmRedactDiagText > "${diagDir}/dest-cnv-pods.txt" || true
        DestOc logs -n "${MTV__CNV_NAMESPACE}" \
            -l kubevirt.io=virt-controller --tail=100 \
            2>&1 | CclmRedactDiagText > "${diagDir}/dest-virt-controller.log" || true
    fi
    if [[ "${canSource}" == true ]]; then
        SourceOc get pods -n "${MTV__CNV_NAMESPACE}" \
            2>&1 | CclmRedactDiagText > "${diagDir}/source-cnv-pods.txt" || true
        SourceOc logs -n "${MTV__CNV_NAMESPACE}" \
            -l kubevirt.io=virt-controller --tail=100 \
            2>&1 | CclmRedactDiagText > "${diagDir}/source-virt-controller.log" || true
    fi
}

# OnError — dump diagnostics before propagating failure.
function OnError () {
    typeset -i ec=$?
    DumpDiagnostics
    exit "${ec}"
}

# WaitProviderReady — gate until MTV Provider is Ready.
function WaitProviderReady () {
    typeset providerName="${1:?}"; (($#)) && shift
    HubOc wait "provider/${providerName}" -n "${MTV__PROVIDER_NAMESPACE}" \
        --for=condition=Ready --timeout="${MTV__PLAN_READY_TIMEOUT}"
}

# WaitMapReady — gate until NetworkMap or StorageMap is Ready.
function WaitMapReady () {
    typeset kind="${1:?}"; (($#)) && shift
    typeset name="${1:?}"; (($#)) && shift
    HubOc wait "${kind}/${name}" -n "${MTV__PROVIDER_NAMESPACE}" \
        --for=condition=Ready --timeout="${MTV__PLAN_READY_TIMEOUT}"
}

# PreflightSourceVm — all source VMs must exist and be Running (live plan).
function PreflightSourceVm () {
    typeset -i i
    typeset vmName phase

    for (( i = 1; i <= vmCount; i++ )); do
        vmName="$(VmName "${i}")"
        # Explicit returns: JStep disables errexit via "$@" || rc=$?.
        SourceOc get "virtualmachine/${vmName}" -n "${MTV__TEST_VM_NAMESPACE}" || return 1

        if [[ "${MTV__PLAN_TYPE}" == "live" ]]; then
            phase="$(SourceOc get "virtualmachineinstance/${vmName}" -n "${MTV__TEST_VM_NAMESPACE}" \
                -o jsonpath='{.status.phase}')" || return 1
            if [[ "${phase}" != "Running" ]]; then
                printf 'ERROR: VMI %s not Running on source (phase=%s)\n' "${vmName}" "${phase}" >&2
                return 1
            fi
        fi
    done
}

# GetVmRootDiskStorageClass — resolve root disk StorageClass from source VM.
# Only the named PVC for this VM is used. Never fall back to another PVC in the
# namespace (multi-VM plans would validate the wrong disk against StorageMap).
function GetVmRootDiskStorageClass () {
    typeset vmName="${1:?}"; (($#)) && shift
    CclmGetVmRootDiskStorageClass "${sourceKubeconfig}" "${vmName}" "${MTV__TEST_VM_NAMESPACE}"
}

# PreflightVmStorageMapped — all source VM root disks must appear in StorageMap.
function PreflightVmStorageMapped () {
    typeset -i i
    typeset vmName vmSc scUid mapJson mapped

    mapJson="$(HubOc get "storagemap/${MTV__STORAGE_MAP_NAME}" -n "${MTV__PROVIDER_NAMESPACE}" -o json)"

    for (( i = 1; i <= vmCount; i++ )); do
        vmName="$(VmName "${i}")"
        # Explicit returns: JStep disables errexit via "$@" || rc=$?.
        vmSc="$(GetVmRootDiskStorageClass "${vmName}")" || return 1
        [[ -n "${vmSc}" ]] || {
            printf 'ERROR: No StorageClass found for %s\n' "${vmName}" >&2
            return 1
        }

        scUid="$(SourceOc get "storageclass/${vmSc}" -o jsonpath='{.metadata.uid}' || true)"
        mapped="$(jq -r --arg sc "${vmSc}" --arg uid "${scUid}" \
            '[.spec.map[]? | select(.source.name == $sc or (.source.id != null and .source.id == $uid))] | length > 0' \
            <<<"${mapJson}")"
        [[ "${mapped}" == "true" ]] || {
            printf 'ERROR: VM %s root disk StorageClass %s not mapped in %s\n' \
                "${vmName}" "${vmSc}" "${MTV__STORAGE_MAP_NAME}" >&2
            return 1
        }
    done
}

# PreflightHub — providers and maps must be Ready before Plan creation.
function PreflightHub () {
    # Explicit returns: JStep disables errexit via "$@" || rc=$?.
    WaitProviderReady "${sourceProvider}" || return 1
    WaitProviderReady "${destinationProvider}" || return 1
    WaitMapReady networkmap "${MTV__NETWORK_MAP_NAME}" || return 1
    WaitMapReady storagemap "${MTV__STORAGE_MAP_NAME}" || return 1
}

# HasDecentralizedLiveMigrationGate — KubeVirt must list DecentralizedLiveMigration.
function HasDecentralizedLiveMigrationGate () {
    typeset kc="${1:?}"; (($#)) && shift
    CclmHasDecentralizedLiveMigrationGate "${kc}"
}

# EnsureDecentralizedLiveMigrationGate — enable CCLM via HCO featureGates.
# Shared helper does not fall back to patching KubeVirt directly (HCO-only).
function EnsureDecentralizedLiveMigrationGate () {
    typeset kc="${1:?}"; (($#)) && shift
    typeset clusterLabel="${2:-spoke}"
    CclmEnsureDecentralizedLiveMigrationGate "${kc}" "${clusterLabel}"
}

# WaitForDecentralizedLiveMigrationGate — poll KubeVirt until gate appears.
function WaitForDecentralizedLiveMigrationGate () {
    typeset kc="${1:?}"; (($#)) && shift
    CclmWaitForDecentralizedLiveMigrationGate "${kc}"
}

# MaybeEnsureDecentralizedLiveMigration — enable CCLM gate on both spokes.
function MaybeEnsureDecentralizedLiveMigration () {
    # Explicit returns: JStep disables errexit via "$@" || rc=$?.
    CclmMaybeEnsureDecentralizedLiveMigration "${sourceKubeconfig}" "${destKubeconfig}" || return 1
}

# PreflightCclm — verify MTV controller and KubeVirt gates.
function PreflightCclm () {
    typeset fcGate envVal

    [[ "${MTV__PLAN_TYPE}" != "live" ]] && return 0

    # Explicit returns: JStep disables errexit via "$@" || rc=$?.
    fcGate="$(HubOc get "forkliftcontroller/${MTV__FORKLIFT_CONTROLLER_NAME}" -n "${MTV__NAMESPACE}" \
        -o jsonpath='{.spec.feature_ocp_live_migration}')" || return 1
    [[ "${fcGate}" == "true" ]] || {
        printf 'ERROR: ForkliftController feature_ocp_live_migration=%q (want true)\n' "${fcGate}" >&2
        return 1
    }

    envVal="$(HubOc get "deployment/${MTV__FORKLIFT_CONTROLLER_NAME}" -n "${MTV__NAMESPACE}" \
        -o jsonpath='{.spec.template.spec.containers[*].env[?(@.name=="FEATURE_OCP_LIVE_MIGRATION")].value}')" \
        || return 1
    [[ "${envVal}" == "true" ]] || {
        printf 'ERROR: FEATURE_OCP_LIVE_MIGRATION env=%q (want true)\n' "${envVal}" >&2
        return 1
    }

    HasDecentralizedLiveMigrationGate "${sourceKubeconfig}" || return 1
    HasDecentralizedLiveMigrationGate "${destKubeconfig}" || return 1
}

# WaitForSyncControllerReady — CCLM requires sync controller on both spokes.
function WaitForSyncControllerReady () {
    typeset kc="${1:?}"; (($#)) && shift
    CclmWaitForSyncControllerReady "${kc}" ''
}

# MaybeWaitForSyncControllers — wait for sync controller deployments on both spokes.
# Local Available only; cross-cluster TCP to the peer sync-controller (pod IP:8443)
# is asserted by acm-interop-p2p-submariner-verify before this OTE suite runs.
function MaybeWaitForSyncControllers () {
    # Explicit returns: JStep disables errexit via "$@" || rc=$?.
    CclmMaybeWaitForSyncControllers "${sourceKubeconfig}" "${destKubeconfig}" || return 1
}

# PreflightSubmarinerNoGlobalnet — Globalnet breaks pod IP CCLM sync routing.
# NotFound (daemonset or namespace) means Globalnet is absent → OK.
# Any other oc error (auth, network, bad kubeconfig) is a preflight failure.
function PreflightSubmarinerNoGlobalnet () {
    typeset kc="${1:?}"; (($#)) && shift
    CclmPreflightSubmarinerNoGlobalnet "${kc}" ''
}

# MaybePreflightSubmarinerNoGlobalnet — both spokes must not run Globalnet.
function MaybePreflightSubmarinerNoGlobalnet () {
    [[ "${MTV__PLAN_TYPE}" != "live" ]] && return 0

    # Explicit returns: JStep disables errexit via "$@" || rc=$?.
    PreflightSubmarinerNoGlobalnet "${sourceKubeconfig}" || return 1
    PreflightSubmarinerNoGlobalnet "${destKubeconfig}" || return 1
}

# MigrationPipelinePhase — read one pipeline step phase for a VM from Migration status.
# Non-zero on get/jq failure (do not treat as empty phase).
# Optional 3rd arg: oc --request-timeout (poll-loop remaining budget).
function MigrationPipelinePhase () {
    typeset vmName="${1:?}"; (($#)) && shift
    typeset stepName="${1:?}"; (($#)) && shift
    typeset reqTimeout="${1:-}"
    typeset migJson phase
    typeset -a ocExtra=()

    [[ -n "${reqTimeout}" ]] && ocExtra+=(--request-timeout="${reqTimeout}")

    migJson="$(HubOc "${ocExtra[@]}" get "migration/${MTV__MIGRATION_NAME}" \
        -n "${MTV__PROVIDER_NAMESPACE}" -o json)" \
        || return 1

    phase="$(jq -r --arg vm "${vmName}" --arg step "${stepName}" \
        '.status.vms[]? | select(.name == $vm) | .pipeline[]? | select(.name == $step) | .phase' \
        <<<"${migJson}" | head -1)" || return 1
    [[ -n "${phase}" && "${phase}" != "null" ]] && printf '%s' "${phase}"
    return 0
}

# VmimPhase — read VirtualMachineInstanceMigration phase for a specific VM on a spoke.
# Filters by .spec.vmiName (multi-VM plans) and picks the newest matching VMIM by
# creationTimestamp so retries / prior legs cannot hide the current phase.
# Empty stdout + rc=0 means no matching VMIM (expected after cleanup).
# oc/jq failure returns non-zero — callers must not treat that as "no VMIM".
function VmimPhase () {
    typeset kc="${1:?}"; (($#)) && shift
    typeset ns="${1:?}"; (($#)) && shift
    typeset vmName="${1:?}"; (($#)) && shift
    CclmVmimPhase "${kc}" "${ns}" "${vmName}"
}

# CheckSyncStuck — fail when the stuck VMIM pair holds past syncStuckMinutes.
# Per-VM timers start when Synchronization=Running AND (Synchronizing,
# WaitingForSync) is observed — pair age, not pipeline-step age.
# Optional 1st arg: oc --request-timeout for Migration pipeline reads.
function CheckSyncStuck () {
    typeset reqTimeout="${1:-}"
    typeset -i i
    typeset syncPhase vmName srcVmimPhase destVmimPhase

    [[ "${MTV__PLAN_TYPE}" != "live" ]] && return 0
    (( syncStuckMinutes > 0 )) || return 0

    for (( i = 1; i <= vmCount; i++ )); do
        vmName="$(VmName "${i}")"
        if ! syncPhase="$(MigrationPipelinePhase "${vmName}" "Synchronization" "${reqTimeout}")"; then
            # Keep pair timer across transient Migration read failures.
            continue
        fi
        if [[ "${syncPhase}" != "Running" ]]; then
            syncPhaseStartedAtByVm[i]=-1
            continue
        fi

        srcVmimPhase="$(VmimPhase "${sourceKubeconfig}" "${MTV__TEST_VM_NAMESPACE}" "${vmName}")" \
            || return 1
        destVmimPhase="$(VmimPhase "${destKubeconfig}" "${targetNs}" "${vmName}")" \
            || return 1

        if [[ "${srcVmimPhase}" == "Synchronizing" && "${destVmimPhase}" == "WaitingForSync" ]]; then
            if (( syncPhaseStartedAtByVm[i] < 0 )); then
                syncPhaseStartedAtByVm[i]="${SECONDS}"
            fi
            if (( SECONDS - syncPhaseStartedAtByVm[i] >= syncStuckMinutes * 60 )); then
                printf 'ERROR: Synchronization pair stuck >%dm on %s (source=%s, dest=%s)\n' \
                    "${syncStuckMinutes}" "${vmName}" "${srcVmimPhase}" "${destVmimPhase}" >&2
                DumpDiagnostics
                return 1
            fi
        else
            syncPhaseStartedAtByVm[i]=-1
        fi
    done
    return 0
}

# RefreshProviderInventory — re-scan spoke KubeVirt inventory before live Plan validation.
function RefreshProviderInventory () {
    typeset providerName="${1:?}"; (($#)) && shift
    typeset ts

    ts="$(date -u +%s)"
    HubOc annotate "provider/${providerName}" -n "${MTV__PROVIDER_NAMESPACE}" \
        "forklift.konveyor.io/inventory-refresh=${ts}" --overwrite
}

# RefreshProvidersForLivePlan — both providers must reflect current KubeVirt feature gates.
function RefreshProvidersForLivePlan () {
    [[ "${MTV__PLAN_TYPE}" != "live" ]] && return 0

    # Explicit returns: JStep disables errexit via "$@" || rc=$?.
    RefreshProviderInventory "${sourceProvider}" || return 1
    RefreshProviderInventory "${destinationProvider}" || return 1
    HubOc wait "provider/${sourceProvider}" -n "${MTV__PROVIDER_NAMESPACE}" \
        --for=condition=Ready --timeout="${MTV__PROVIDER_INVENTORY_REFRESH_WAIT}" || return 1
    HubOc wait "provider/${destinationProvider}" -n "${MTV__PROVIDER_NAMESPACE}" \
        --for=condition=Ready --timeout="${MTV__PROVIDER_INVENTORY_REFRESH_WAIT}" || return 1
}

# CleanupDestinationStaleResources — remove stale VM/DV/PVC artifacts on the destination.
# Required before a return-leg Plan when the destination may still hold the original
# pre-migration VMs (MTV leaves them in Stopped state after the forward migration).
# Uses hardened CclmCleanupDestinationStaleResources (VMI Running skip, finalizers,
# NotFound vs real get errors). Multi-VM uses P2P__HS__SPOKE_VM_PREFIX-N (VmName).
# Single-VM passes MTV__TEST_VM_NAME as an exact name so prefix-2 is not rewritten
# to prefix-1.
function CleanupDestinationStaleResources () {
    if (( vmCount == 1 )); then
        CclmCleanupDestinationStaleResources "${destKubeconfig}" '' \
            "${targetNs}" 1 "${MTV__TEST_VM_NAME}"
    else
        CclmCleanupDestinationStaleResources "${destKubeconfig}" \
            "${P2P__HS__SPOKE_VM_PREFIX:-test-vm}" \
            "${targetNs}" "${vmCount}"
    fi
}

# ApplyPlan — create or update MTV Plan CR including all VMs via jq marshalling.
# Uses PlanHubOc (hub KUBECONFIG, or MTV__PLAN_KUBECONFIG when set).
function ApplyPlan () {
    typeset planJson

    planJson="$(BuildPlanJson "${MTV__PLAN_NAME}")"
    printf '%s\n' "${planJson}" | {
        PlanHubOc create -f - --dry-run=client -o json --save-config |
        jq -c .
    } | PlanHubOc apply -f -
}

# WaitPlanReady — wait for Plan Ready condition.
function WaitPlanReady () {
    HubOc wait "plan/${MTV__PLAN_NAME}" -n "${MTV__PROVIDER_NAMESPACE}" \
        --for=condition=Ready --timeout="${MTV__PLAN_READY_TIMEOUT}"
}

# ApplyMigration — create Migration CR referencing the Plan.
function ApplyMigration () {
    # jq marshalling avoids raw heredoc expansion of YAML-special chars,
    # consistent with ApplyNetworkMap / ApplyStorageMap / ApplyPlan.
    jq -cn \
        --arg migName  "${MTV__MIGRATION_NAME}" \
        --arg ns       "${MTV__PROVIDER_NAMESPACE}" \
        --arg planName "${MTV__PLAN_NAME}" \
        '{
            "apiVersion": "forklift.konveyor.io/v1beta1",
            "kind": "Migration",
            "metadata": {"name": $migName, "namespace": $ns},
            "spec": {"plan": {"name": $planName, "namespace": $ns}}
        }' \
    | {
        PlanHubOc create -f - --dry-run=client -o yaml --save-config
      } \
    | PlanHubOc apply -f -
}

# ParseOcWaitDurationSeconds — convert oc wait duration (e.g. 2h, 15m) to seconds.
function ParseOcWaitDurationSeconds () {
    typeset duration="${1:?}"; (($#)) && shift
    CclmParseOcWaitDurationSeconds "${duration}"
}

# PrintMigrationPipeline — log migration VM pipeline phases.
# Optional 1st arg: oc --request-timeout (same budget as the poll loop).
function PrintMigrationPipeline () {
    typeset reqTimeout="${1:-}"
    typeset -a ocExtra=()

    [[ -n "${reqTimeout}" ]] && ocExtra+=(--request-timeout="${reqTimeout}")

    HubOc "${ocExtra[@]}" get "migration/${MTV__MIGRATION_NAME}" -n "${MTV__PROVIDER_NAMESPACE}" \
        -o jsonpath='{range .status.vms[*]}{.name}{"\n"}{range .pipeline[*]}  {.name}: {.phase}{"\n"}{end}{"\n"}{end}' \
        || true
}

# WaitMigrationSucceeded — poll until Migration Succeeded or Failed.
function WaitMigrationSucceeded () {
    typeset -i deadline remain
    typeset succeededStatus failedStatus reqTimeout

    deadline=$((SECONDS + $(ParseOcWaitDurationSeconds "${MTV__MIGRATION_TIMEOUT}")))

    remain=$(( deadline - SECONDS ))
    (( remain > 0 )) || return 1
    # Existence probe: short timeout so a hung API does not burn the full migration
    # budget before the poll loop. Caps at remain when the deadline is already near.
    # Explicit return: JStep runs this on the LHS of || so errexit is disabled in the body.
    typeset -i existTimeout=30
    (( remain < existTimeout )) && existTimeout=remain
    HubOc --request-timeout="${existTimeout}s" get "migration/${MTV__MIGRATION_NAME}" \
        -n "${MTV__PROVIDER_NAMESPACE}" -o name >/dev/null || return 1

    # Refresh remain/reqTimeout before every oc read so a slow first call cannot
    # leave a stale budget for the next (same pattern as CclmWaitMigrationSucceeded).
    # Check Succeeded immediately after its read so a deadline expiry between
    # reads cannot discard an already-observed success.
    while (( SECONDS < deadline )); do
        remain=$(( deadline - SECONDS ))
        (( remain > 0 )) || return 1
        reqTimeout="${remain}s"
        succeededStatus="$(HubOc --request-timeout="${reqTimeout}" \
            get "migration/${MTV__MIGRATION_NAME}" -n "${MTV__PROVIDER_NAMESPACE}" \
            -o jsonpath='{.status.conditions[?(@.type=="Succeeded")].status}' || true)"
        [[ "${succeededStatus}" == "True" ]] && return 0

        remain=$(( deadline - SECONDS ))
        (( remain > 0 )) || return 1
        reqTimeout="${remain}s"
        failedStatus="$(HubOc --request-timeout="${reqTimeout}" \
            get "migration/${MTV__MIGRATION_NAME}" -n "${MTV__PROVIDER_NAMESPACE}" \
            -o jsonpath='{.status.conditions[?(@.type=="Failed")].status}' || true)"

        if [[ "${failedStatus}" == "True" ]]; then
            remain=$(( deadline - SECONDS ))
            (( remain > 0 )) || return 1
            reqTimeout="${remain}s"
            HubOc --request-timeout="${reqTimeout}" \
                get "migration/${MTV__MIGRATION_NAME}" -n "${MTV__PROVIDER_NAMESPACE}" \
                -o jsonpath='{range .status.conditions[*]}{.type}{": "}{.status}{" — "}{.message}{"\n"}{end}' \
                1>&2 || true
            PrintMigrationPipeline "${reqTimeout}" 1>&2
            return 1
        fi

        # Explicit return: JStep runs WaitMigrationSucceeded on the LHS of ||,
        # so errexit is off here and a bare CheckSyncStuck failure would be ignored.
        remain=$(( deadline - SECONDS ))
        (( remain > 0 )) || return 1
        reqTimeout="${remain}s"
        CheckSyncStuck "${reqTimeout}" || return 1

        remain=$(( deadline - SECONDS ))
        (( remain > 0 )) || return 1
        reqTimeout="${remain}s"
        # Pipeline print is the per-poll status breadcrumb (no extra Succeeded-message GET).
        PrintMigrationPipeline "${reqTimeout}"
        : "Migration in progress (${SECONDS}/${deadline}s)"
        sleep "${migrationPollInterval}"
    done

    return 1
}

# VerifyMigration — all destination VMIs must be Running after migration.
function VerifyMigration () {
    typeset -i i
    typeset vmName destPhase

    for (( i = 1; i <= vmCount; i++ )); do
        vmName="$(VmName "${i}")"
        # Explicit returns: JStep disables errexit via "$@" || rc=$?. A bare
        # `false` here would let a later Running VM mask an earlier failure.
        destPhase="$(DestOc get "virtualmachineinstance/${vmName}" -n "${targetNs}" \
            -o jsonpath='{.status.phase}')" || return 1
        if [[ "${destPhase}" != "Running" ]]; then
            printf 'ERROR: VMI %s not Running on destination (phase=%s)\n' \
                "${vmName}" "${destPhase}" >&2
            return 1
        fi
    done
}

# VerifyDestVmsRunStrategy — destination VMs must have runStrategy=Always after migration.
# Guards against OCPBUGS-101771 where Forklift leaves runStrategy=Halted, silently breaking
# VM auto-restart (the migrated VM will not recover from a pod crash without manual start).
function VerifyDestVmsRunStrategy () {
    typeset -i i
    typeset vmName strategy

    for (( i = 1; i <= vmCount; i++ )); do
        vmName="$(VmName "${i}")"
        # Explicit returns: JStep disables errexit; trailing `true` used to mask failures.
        strategy="$(DestOc get "virtualmachine/${vmName}" -n "${targetNs}" \
            -o jsonpath='{.spec.runStrategy}')" || return 1
        if [[ "${strategy}" != "Always" ]]; then
            printf 'ERROR: VM %s runStrategy=%q, expected Always (OCPBUGS-101771)\n' \
                "${vmName}" "${strategy}" >&2
            return 1
        fi
    done
}

# VerifySourceVmimNotFailed — source VMIMs must not be in Failed phase after migration.
# Guards against OCPBUGS-99403 where a mid-migration QEMU socket disruption causes the
# guest to crash on source while Forklift reports Succeeded based on target-side status only.
# An absent VMIM (phase="") means it was cleaned up after success — that is expected.
# A failed VMIM list/query must fail this check (not look like "absent").
function VerifySourceVmimNotFailed () {
    typeset -i i
    typeset vmName srcVmimPhase

    for (( i = 1; i <= vmCount; i++ )); do
        vmName="$(VmName "${i}")"
        # Explicit returns: JStep disables errexit via "$@" || rc=$?.
        srcVmimPhase="$(VmimPhase "${sourceKubeconfig}" "${MTV__TEST_VM_NAMESPACE}" "${vmName}")" \
            || return 1
        if [[ "${srcVmimPhase}" == "Failed" ]]; then
            printf 'ERROR: Source VMIM for %s is Failed — false-positive migration (OCPBUGS-99403)\n' \
                "${vmName}" >&2
            return 1
        fi
    done
}

# VerifyAllVmsSsh — probe SSH port 22 on each migrated VM via a peer virt-launcher.
# Uses cross-VM probing: VM[i] is probed from VM[(i+1)%N]'s virt-launcher, so
# the anchor pod differs from the target VM (avoids hairpin NAT in masquerade mode).
# Skipped for vmCount=1 (no peer launcher; self-probe is meaningless).
# Best-effort: caller wraps with || true so failure is logged but doesn't block.
function VerifyAllVmsSsh () {
    [[ "${vmSshVerify}" == "true" ]] || return 0
    [[ "${MTV__PLAN_TYPE}" == "live" ]] || return 0
    # Self-probe with vmCount=1 would use the same pod as both anchor and target.
    (( vmCount > 1 )) || return 0

    typeset -i i
    typeset -a vmNamesArr=()
    typeset -a launcherPodsArr=()

    # Collect virt-launcher pods for all migrated VMs on destination.
    # VM IPs and pod names are resolved inside set +x to avoid tracing
    # internal cluster endpoint identifiers into CI logs.
    for (( i = 1; i <= vmCount; i++ )); do
        typeset vmn pod
        vmn="$(VmName "${i}")"
        vmNamesArr+=("${vmn}")
        pod="$(DestOc get pods -n "${targetNs}" -o json \
            | jq -r --arg d "${vmn}" \
                'first(.items[]
                 | select(.metadata.labels["kubevirt.io/domain"]==$d)
                 | select(.status.phase=="Running")
                 | .metadata.name) // ""' \
            || true)"
        launcherPodsArr+=("${pod}")
    done

    typeset -i failed=0
    for (( i = 0; i < vmCount; i++ )); do
        typeset vmName
        vmName="${vmNamesArr[${i}]}"

        typeset -i anchorIdx=$(( (i + 1) % vmCount ))

        if [[ -z "${launcherPodsArr[${anchorIdx}]}" ]]; then
            : "No probe anchor available for SSH check on ${vmName}; skipping"
            continue
        fi

        # Resolve VM IP and exec the probe inside a set +x subshell to prevent
        # internal endpoint identifiers from appearing in the xtrace log.
        typeset probeRc=0
        ( set +x
          vmIp="$(DestOc get "virtualmachineinstance/${vmName}" -n "${targetNs}" \
              -o jsonpath='{.status.interfaces[0].ipAddress}' || true)"
          anchorPod="${launcherPodsArr[${anchorIdx}]}"
          [[ -n "${vmIp}" ]] || exit 2
          # Pass IP as argv ($1), not interpolated into bash -c, so it is data
          # not code. virt-launcher compute images ship bash (used by CNV scripts).
          DestOc exec -n "${targetNs}" "${anchorPod}" -c compute -- \
              timeout 15 bash -c 'echo > /dev/tcp/$1/22' _ "${vmIp}"
        ) || probeRc=$?

        case "${probeRc}" in
            0) : "SSH port 22 reachable on ${vmName}" ;;
            2) : "No IP on VMI ${vmName}; skipping SSH probe" ;;
            *) : "SSH port 22 not reachable on ${vmName} (rc=${probeRc})"
               (( ++failed )) ;;
        esac
    done

    (( failed == 0 ))
}

# JStep — run a function, append PASS/FAIL record to junitFile.
# On failure, exit the enclosing subshell (do not return): with an ERR trap set,
# a non-zero return from a function does not reliably stop later steps under set -e,
# which previously let WaitMigrationSucceeded spin for hours after ApplyPlan failed.
# Use --allow-fail to record FAIL and continue (return 0): SSH probe only.
# ACM-52415 Plan webhook deny is a hard fail (no kube:admin workaround).
function JStep () {
    typeset isFailAllowed=false
    if [[ "${1:-}" == '--allow-fail' ]]; then
        isFailAllowed=true
        shift
    fi
    typeset name="${1:?}"; shift
    typeset -i t0=$SECONDS rc=0
    "$@" || rc=$?
    typeset -i elapsed=$(( SECONDS - t0 ))
    if (( rc == 0 )); then
        printf 'PASS\t%s\t%d\t\n' "${name}" "${elapsed}" >> "${junitFile}"
        return 0
    fi
    printf 'FAIL\t%s\t%d\tFailed (rc=%d); see diagnostics in mtv-live-migration%s-diagnostics/\n' \
        "${name}" "${elapsed}" "${rc}" "${migrationSuffix}" >> "${junitFile}"
    if [[ "${isFailAllowed}" == 'true' ]]; then
        # FAIL already recorded; return 0 so set -e / ERR does not abort remaining steps.
        return 0
    fi
    exit "${rc}"
}

# XmlEscape — replace XML special characters for attribute/text values.
function XmlEscape () {
    CclmXmlEscape "$@"
}

# WriteJunit — emit JUnit XML from accumulated junitFile records.
function WriteJunit () {
    [[ -n "${ARTIFACT_DIR:-}" ]] || return 0
    [[ -f "${junitFile}" ]] || return 0

    typeset xmlFile="${ARTIFACT_DIR}/junit_cclm_live_migration${migrationSuffix//-/_}.xml"
    mkdir -p "${ARTIFACT_DIR}"

    typeset -i total=0 failures=0 totalTime=0
    typeset status name elapsed failMsg

    while IFS=$'\t' read -r status name elapsed failMsg; do
        (( total++ )) || true
        (( totalTime += elapsed )) || true
        [[ "${status}" == "FAIL" ]] && (( failures++ )) || true
    done < "${junitFile}"

    {
        typeset suiteName="${LP_QE__CR__TS_NAME__PFX__ACM:+${LP_QE__CR__TS_NAME__PFX__ACM}--}cclm-live-migration${migrationSuffix}"
        typeset escapedSuiteName; escapedSuiteName="$(XmlEscape "${suiteName}")"
        printf '<?xml version="1.0" encoding="UTF-8"?>\n'
        printf '<testsuite name="%s" tests="%d" failures="%d" errors="0" skipped="0" time="%d">\n' \
            "${escapedSuiteName}" "${total}" "${failures}" "${totalTime}"
        while IFS=$'\t' read -r status name elapsed failMsg; do
            typeset escapedName; escapedName="$(XmlEscape "${name}")"
            printf '  <testcase name="%s" classname="%s" time="%d">\n' \
                "${escapedName}" "${escapedSuiteName}" "${elapsed}"
            if [[ "${status}" == "FAIL" ]]; then
                typeset escapedMsg; escapedMsg="$(XmlEscape "${failMsg}")"
                printf '    <failure message="%s">%s</failure>\n' \
                    "${escapedMsg}" "${escapedMsg}"
            fi
            printf '  </testcase>\n'
        done < "${junitFile}"
        printf '</testsuite>\n'
    } > "${xmlFile}"

    : "JUnit XML written -> ${xmlFile} (${total} tests, ${failures} failures, ${totalTime}s total)"
    rm -f "${junitFile}"
}

trap - ERR

# Early gates + endpoint/provider resolution run in the parent. The migration
# body is wrapped in `(...) || cclmStepRc=$?`, which disables errexit inside the
# subshell (and suppresses the ERR trap), so a soft failure there would continue
# into preflight with empty kubeconfigs/providers. Fail here instead — also so
# post-failure DumpDiagnostics still sees resolved paths.
[[ "${MTV__PLAN_TYPE}" == "live" || "${MTV__PLAN_TYPE}" == "cold" ]] || {
    printf 'ERROR: MTV__PLAN_TYPE must be live or cold (got %q)\n' "${MTV__PLAN_TYPE}" >&2
    exit 1
}
ResolveSpokeKubeconfigs || exit 1
ResolveProviderNames || exit 1
targetNs="${targetNs:-${MTV__TEST_VM_NAMESPACE}}"
[[ -n "${targetNs}" ]] || {
    printf 'ERROR: target namespace is empty (set MTV__TEST_VM_TARGET_NAMESPACE or MTV__TEST_VM_NAMESPACE)\n' >&2
    exit 1
}

typeset -i cclmStepRc=0
(
    trap OnError ERR

    JStep "Preflight: Providers and Maps Ready"          PreflightHub
    JStep "Preflight: DecentralizedLiveMigration Gates"  MaybeEnsureDecentralizedLiveMigration
    JStep "Preflight: Sync Controllers Available"        MaybeWaitForSyncControllers
    JStep "Preflight: MTV CCLM Feature Gate Active"      PreflightCclm
    JStep "Preflight: Submariner No Globalnet"           MaybePreflightSubmarinerNoGlobalnet
    JStep "Preflight: Provider Inventory Refresh"        RefreshProvidersForLivePlan
    JStep "Preflight: Source VMs Running"                PreflightSourceVm
    JStep "Preflight: VM Storage Classes Mapped"         PreflightVmStorageMapped
    JStep "Preflight: Plan webhook ValidatingWebhook present" AssertPlanWebhookPresent
    # ACM-52415: hard-fail immediately if system:admin Plan create is denied by validate.mtv.plan.
    # No kube:admin / impersonation workaround — product must allow the CI caller.
    JStep "Plan webhook: system:admin Plan admission (ACM-52415)" \
        ProbePlanCreateAsSystemAdmin
    [[ "${cleanupDestBeforeMigration}" == "true" ]] && \
        JStep "Pre-migration: Cleanup stale destination resources" CleanupDestinationStaleResources
    JStep "Migration: Apply Plan"                        ApplyPlan
    JStep "Migration: Plan Ready"                        WaitPlanReady
    JStep "Migration: Apply Migration"                   ApplyMigration
    JStep "Migration: Succeeded"                         WaitMigrationSucceeded
    JStep "Verification: Destination VMIs Running"       VerifyMigration
    JStep "Verification: Destination VM runStrategy"     VerifyDestVmsRunStrategy
    JStep "Verification: Source VMIM Not Failed"         VerifySourceVmimNotFailed

    # SSH port probe is best-effort: failure is recorded in JUnit but does not
    # block overall migration success (--allow-fail keeps JStep from exiting).
    JStep --allow-fail "Verification: VM SSH Port Probe" VerifyAllVmsSsh

    if [[ -n "${ARTIFACT_DIR:-}" ]]; then
        mkdir -p "${ARTIFACT_DIR}"
        # Public artifacts: redact IPs/URLs; omit -o wide (VMI IP / nodename columns).
        set +x
        {
            # Best-effort status dump: || true so a transient HubOc blip cannot
            # flip a green leg red under set -euo pipefail + inherit_errexit
            # (outer ( … ) || cclmStepRc=$?). Matches Source/Dest lines below.
            HubOc get "plan/${MTV__PLAN_NAME}" "migration/${MTV__MIGRATION_NAME}" \
                -n "${MTV__PROVIDER_NAMESPACE}" || true
            HubOc get "plan/${MTV__PLAN_NAME}" -n "${MTV__PROVIDER_NAMESPACE}" \
                -o jsonpath='{range .status.conditions[*]}{.type}{": "}{.status}{" — "}{.message}{"\n"}{end}' \
                || true
            HubOc get "migration/${MTV__MIGRATION_NAME}" -n "${MTV__PROVIDER_NAMESPACE}" \
                -o jsonpath='{range .status.conditions[*]}{.type}{": "}{.status}{" — "}{.message}{"\n"}{end}' \
                || true
            PrintMigrationPipeline || true
            typeset -i m
            for (( m = 1; m <= vmCount; m++ )); do
                typeset vn
                vn="$(VmName "${m}")"
                SourceOc get "virtualmachine/${vn}" "virtualmachineinstance/${vn}" \
                    -n "${MTV__TEST_VM_NAMESPACE}" \
                    -o custom-columns=KIND:.kind,NAME:.metadata.name,PHASE:.status.phase || true
                DestOc get "virtualmachine/${vn}" "virtualmachineinstance/${vn}" \
                    -n "${targetNs}" \
                    -o custom-columns=KIND:.kind,NAME:.metadata.name,PHASE:.status.phase || true
            done
        } 2>&1 | CclmRedactDiagText \
            > "${ARTIFACT_DIR}/mtv-live-migration${migrationSuffix}-status.txt"
        set -x
    fi
    true
) || cclmStepRc=$?

# Always write JUnit XML — on success and on failure.
WriteJunit

if (( cclmStepRc != 0 )); then
    DumpDiagnostics
    if [[ "${cclmDebugMode}" == "true" ]]; then
        printf 'WARNING: p2p-mtv-execute-live-migration%s failed (rc=%d); not failing job (debug mode)\n' \
            "${migrationSuffix}" "${cclmStepRc}" >&2
    else
        exit "${cclmStepRc}"
    fi
fi

true
