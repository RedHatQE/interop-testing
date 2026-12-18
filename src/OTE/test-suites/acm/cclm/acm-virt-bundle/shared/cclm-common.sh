#!/bin/bash
# Topology-agnostic helpers shared by CCLM job scripts.
#
# Job entrypoints stay separate (different CI jobs / install paths):
#   2spoke   → execute.sh + verify.sh
#              ACM MTV addon path; Plans/Maps in mtv-integrations
#   hub-spoke → hub-spoke.sh + verify.sh
#              OperatorHub MTV on the hub; Plans/Maps in openshift-mtv
#
# Do not fold 2spoke and hub-spoke orchestration into one parameterized flow
# here. Only put helpers that take explicit kubeconfigs/namespaces/strings and
# do not assume spoke count, provider namespace, or migration direction.
#
# Shared API (Cclm* — callers pass kubeconfigs/namespaces; CNV/HCO names via env):
#   CclmIsApiNotFound, CclmInitTempDir, CclmMktemp, CclmRedactDiagText
#   CclmXmlEscape
#   CclmPreflightSubmarinerNoGlobalnet(kc, clusterLabel)
#   CclmVmimPhase(kc, ns, vmName)
#   CclmParseOcWaitDurationSeconds(duration)
#   CclmCleanupDestinationStaleResources(dstKc, vmPrefix, vmNs, count)
#   CclmGetVmRootDiskStorageClass(kc, vmName, vmNs)
#   CclmHasDecentralizedLiveMigrationGate(kc)
#   CclmWaitForDecentralizedLiveMigrationGate(kc)
#   CclmEnsureDecentralizedLiveMigrationGate(kc, clusterLabel)
#   CclmMaybeEnsureDecentralizedLiveMigration(srcKc, dstKc)
#   CclmWaitForSyncControllerReady(kc, clusterLabel)
#   CclmMaybeWaitForSyncControllers(srcKc, dstKc)
#   CclmApplyPlan(mgmtKc, ns, planName, srcProv, dstProv, netMap, storMap, targetNs, vmsJson, planType)
#   CclmWaitPlanReady(mgmtKc, ns, planName, timeout)
#   CclmApplyMigration(mgmtKc, ns, migName, planName)
#   CclmMigrationPipelinePhase(mgmtKc, ns, migName, vmName, stepName)
#   CclmPrintMigrationPipeline(mgmtKc, ns, migName [, reqTimeout])
#   CclmCheckSyncStuck(mgmtKc, ns, migName, vmPrefix, srcKc, srcNs, dstKc, dstNs, syncTimersNameref
#                      [, reqTimeout])
#     — requires vmCount, syncStuckMinutes in caller scope; plan type via
#       MTV__PLAN_TYPE or MTV__HS__PLAN_TYPE
#   CclmWaitMigrationSucceeded(mgmtKc, ns, migName, timeout, pollInterval,
#       vmPrefix, srcKc, srcNs, dstKc, dstNs)
#
# CNV/HCO env (topology scripts set MTV__* and/or MTV__HS__*; helpers prefer MTV__*):
#   MTV__CNV_NAMESPACE / MTV__HS__CNV_NAMESPACE
#   MTV__HCO_NAME / MTV__HS__HCO_NAME
#   MTV__KUBEVIRT_NAME / MTV__HS__KUBEVIRT_NAME
#   MTV__SYNC_CONTROLLER_WAIT / MTV__HS__SYNC_CONTROLLER_WAIT
#   MTV__PLAN_TYPE / MTV__HS__PLAN_TYPE
#   MTV__ENSURE_DECENTRALIZED_LIVE_MIGRATION / MTV__HS__ENSURE_DECENTRALIZED_LIVE_MIGRATION
#
# Sourced by execute.sh, hub-spoke.sh, and verify.sh (not executed directly).

# CclmIsApiNotFound — true when stderr is a Kubernetes API NotFound.
# Matches the server NotFound reason at the start of the error record only.
# Rejects client-go exec-plugin / PATH errors and other statuses that merely
# mention "(NotFound)" elsewhere in the text (e.g. a username).
CclmIsApiNotFound() {
    grep -Eq '^Error from server \(NotFound\)' <<<"${1:-}"
}

# CclmCleanupTempDir — EXIT handler; reads CCLM_TMPDIR at exit (safe with quoting).
CclmCleanupTempDir() {
    [[ -n "${CCLM_TMPDIR:-}" ]] || return 0
    rm -rf "${CCLM_TMPDIR}"
}

# CclmInitTempDir — one temp directory per process with EXIT cleanup.
# Eager rm -f of individual files still happens at call sites; this catches
# interrupts between mktemp and rm.
CclmInitTempDir() {
    if [[ -n "${CCLM_TMPDIR:-}" && -d "${CCLM_TMPDIR}" ]]; then
        return 0
    fi
    CCLM_TMPDIR="$(mktemp -d "${TMPDIR:-/tmp}/cclm.XXXXXX")"
    trap CclmCleanupTempDir EXIT
}

# CclmMktemp — mktemp under CCLM_TMPDIR (creates the dir on first use).
CclmMktemp() {
    CclmInitTempDir
    mktemp "${CCLM_TMPDIR}/tmp.XXXXXX"
}

# CclmRedactDiagText — mask URLs, AWS node hostnames (ip-A-B-C-D.*), IPv4,
# dotted hostnames, and common credential query/form fragments. ARTIFACT_DIR
# (and any caller piping oc stderr here) is publicly readable. Order matches
# verify.sh RedactOutput: URL/node/IP first so bare-host sed is not double-hit.
CclmRedactDiagText() {
    sed -E \
        -e 's#https?://[^[:space:]]+#<REDACTED-URL>#g' \
        -e 's#ip-[0-9]+-[0-9]+-[0-9]+-[0-9]+[.a-z0-9-]*#<REDACTED-NODE>#g' \
        -e 's#[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+#<REDACTED-IP>#g' \
        -e 's#([a-z0-9]([a-z0-9-]*[a-z0-9])?\.){2,}[a-z]+#<REDACTED-HOST>#g' \
        -e 's#token=[^&[:space:]]+#token=<REDACTED>#g' \
        -e 's#password=[^&[:space:]]+#password=<REDACTED>#g'
}

# CclmXmlEscape — replace XML special characters for attribute/text values.
CclmXmlEscape() {
    typeset s="${1}"
    s="${s//&/\&amp;}"
    s="${s//</\&lt;}"
    s="${s//>/\&gt;}"
    s="${s//\"/\&quot;}"
    s="${s//\'/\&apos;}"
    printf '%s' "${s}"
}

# --- env helpers (prefer MTV__*; fall back to hub-spoke MTV__HS__*) ------------

_CclmCnvNamespace() {
    printf '%s' "${MTV__CNV_NAMESPACE:-${MTV__HS__CNV_NAMESPACE:-openshift-cnv}}"
}

_CclmHcoName() {
    printf '%s' "${MTV__HCO_NAME:-${MTV__HS__HCO_NAME:-kubevirt-hyperconverged}}"
}

_CclmKubevirtName() {
    printf '%s' "${MTV__KUBEVIRT_NAME:-${MTV__HS__KUBEVIRT_NAME:-kubevirt-kubevirt-hyperconverged}}"
}

_CclmSyncControllerWait() {
    printf '%s' "${MTV__SYNC_CONTROLLER_WAIT:-${MTV__HS__SYNC_CONTROLLER_WAIT:-10m}}"
}

_CclmPlanType() {
    printf '%s' "${MTV__PLAN_TYPE:-${MTV__HS__PLAN_TYPE:-}}"
}

_CclmEnsureDecentralizedLiveMigration() {
    printf '%s' "${MTV__ENSURE_DECENTRALIZED_LIVE_MIGRATION:-${MTV__HS__ENSURE_DECENTRALIZED_LIVE_MIGRATION:-}}"
}

# CclmPreflightSubmarinerNoGlobalnet — Globalnet breaks raw pod-IP sync routing.
# NotFound (daemonset or namespace) means Globalnet is absent → OK.
# Any other oc error (auth, network, bad kubeconfig) is a preflight failure.
# Do not use `! oc get`: that treats every failure as absent.
# clusterLabel may be empty (2spoke); when set it is included in error text.
CclmPreflightSubmarinerNoGlobalnet() {
    typeset kc="${1:?}"
    typeset clusterLabel="${2:-}"
    typeset out err errFile
    typeset -i rc=0
    typeset where=''

    [[ -n "${clusterLabel}" ]] && where=" on ${clusterLabel}"

    errFile="$(CclmMktemp)"
    out="$(oc --kubeconfig="${kc}" get daemonset/submariner-globalnet \
        -n submariner-operator -o name 2>"${errFile}")" && {
        printf 'ERROR: Submariner Globalnet is present%s (%s); CCLM requires it absent\n' \
            "${where}" "${out}" >&2
        rm -f "${errFile}"
        return 1
    }
    rc=$?
    err="$(cat "${errFile}" 2>/dev/null || true)"
    rm -f "${errFile}"

    # Only Kubernetes API NotFound means Globalnet is absent. Do not match
    # client-go exec-plugin / PATH errors ("executable ... not found").
    if CclmIsApiNotFound "${err}"; then
        return 0
    fi

    # Redact before console: CI logs are public; err may carry URLs/IPs/hostnames.
    printf 'ERROR: failed to query submariner-globalnet%s (rc=%d): %s\n' \
        "${where}" "${rc}" \
        "$(printf '%s' "${err:-<no stderr>}" | CclmRedactDiagText)" >&2
    return 1
}

# CclmVmimPhase — newest VirtualMachineInstanceMigration phase for a VM.
# Filters by .spec.vmiName; sort_by creationTimestamp so retries/prior legs cannot
# hide the current phase. Empty stdout + rc=0 = no matching VMIM.
# oc/jq failure returns non-zero — callers must not treat that as "no VMIM".
CclmVmimPhase() {
    typeset kc="${1:?}"
    typeset ns="${2:?}"
    typeset vmName="${3:?}"
    typeset json phase

    json="$(oc --kubeconfig="${kc}" get vmim -n "${ns}" -o json)" || return 1
    phase="$(jq -r --arg vm "${vmName}" \
        '([.items[] | select(.spec.vmiName == $vm)]
          | sort_by(.metadata.creationTimestamp)
          | last
          | .status.phase) // empty' \
        <<<"${json}")" || return 1
    printf '%s' "${phase}"
}

# CclmParseOcWaitDurationSeconds — convert oc wait duration (2h, 15m) to seconds.
# Digits are forced base-10 so leading zeros are not parsed as octal (010m → 10m).
CclmParseOcWaitDurationSeconds() {
    typeset duration="${1:?}"
    typeset -i n=0
    if [[ "${duration}" =~ ^([0-9]+)h$ ]]; then
        n=$(( 10#${BASH_REMATCH[1]} * 3600 ))
        printf '%d\n' "${n}"
    elif [[ "${duration}" =~ ^([0-9]+)m$ ]]; then
        n=$(( 10#${BASH_REMATCH[1]} * 60 ))
        printf '%d\n' "${n}"
    elif [[ "${duration}" =~ ^([0-9]+)s$ ]]; then
        n=$(( 10#${BASH_REMATCH[1]} ))
        printf '%d\n' "${n}"
    else
        printf 'WARNING: unrecognised duration %q; defaulting to 7200s\n' \
            "${duration}" >&2
        printf '%d\n' 7200
    fi
}

# CclmCleanupDestinationStaleResources — remove VM/DV/PVC left on the destination
# cluster after a previous migration leg, preventing MTV PrepareTarget from
# failing with "Target VM already exists" / "MAC address conflicts" on re-runs.
# Skips per-VM cleanup when the destination VMI is already Running (idempotent).
#
# Args: dstKc, vmPrefix, vmNs, count [, exactVmName]
# When exactVmName is set, count must be 1 and that full name is cleaned (no
# ${prefix}-${i} re-append — needed for MTV__TEST_VM_NAME=test-vm-2).
#
# --ignore-not-found treats already-absent objects as success; real delete or
# wait failures are propagated so Plan creation does not run over partial cleanup.
CclmCleanupDestinationStaleResources() {
    typeset dstKc="${1:?}"
    typeset vmPrefix="${2:-}"
    typeset vmNs="${3:?}"
    typeset -i count="${4:?}"
    typeset exactVmName="${5:-}"
    typeset -i i

    if [[ -n "${exactVmName}" ]]; then
        (( count == 1 )) || {
            printf 'ERROR: exact VM name requires count=1 (got %d)\n' "${count}" >&2
            return 1
        }
    else
        [[ -n "${vmPrefix}" ]] || {
            printf 'ERROR: vmPrefix required when exactVmName is unset\n' >&2
            return 1
        }
    fi

    for ((i = 1; i <= count; i++)); do
        typeset vmName dvName
        if [[ -n "${exactVmName}" ]]; then
            vmName="${exactVmName}"
        else
            vmName="${vmPrefix}-${i}"
        fi
        dvName="${vmName}-rootdisk"

        # Distinguish NotFound (absent → clean) from API errors (must not clean).
        # `2>/dev/null || true` would treat auth/network failures as "not Running"
        # and strip finalizers / delete a VM that should have been skipped.
        typeset vmiPhase='' vmiErr='' errFile
        typeset -i vmiRc=0
        typeset vmiExists=false
        errFile="$(CclmMktemp)"
        vmiPhase="$(oc --kubeconfig="${dstKc}" get "virtualmachineinstance/${vmName}" \
            -n "${vmNs}" -o jsonpath='{.status.phase}' 2>"${errFile}")" && {
            vmiExists=true
        } || vmiRc=$?
        vmiErr="$(cat "${errFile}" 2>/dev/null || true)"
        rm -f "${errFile}"

        if (( vmiRc != 0 )); then
            # Only API NotFound means the VMI is absent. Do not match exec-plugin /
            # PATH errors ("executable ... not found") — those must fail cleanup.
            if CclmIsApiNotFound "${vmiErr}"; then
                vmiPhase=''
                vmiExists=false
            else
                printf 'ERROR: failed to get VMI %s in %s (rc=%d): %s\n' \
                    "${vmName}" "${vmNs}" "${vmiRc}" "${vmiErr:-<no stderr>}" >&2
                return 1
            fi
        fi

        [[ "${vmiPhase}" == 'Running' ]] && continue

        # Re-check immediately before mutate: VMI may have become Running since GET.
        # A failed re-read is unknown — skip this VM (do not treat empty as not-Running).
        if [[ "${vmiExists}" == true ]]; then
            typeset phaseNow=''
            typeset -i recheckRc=0
            phaseNow="$(oc --kubeconfig="${dstKc}" get "virtualmachineinstance/${vmName}" \
                -n "${vmNs}" -o jsonpath='{.status.phase}' 2>/dev/null)" || recheckRc=$?
            if (( recheckRc != 0 )); then
                : "skip cleanup mutate for ${vmName}: VMI re-check failed (rc=${recheckRc})"
                continue
            fi
            [[ "${phaseNow}" == 'Running' ]] && continue
        fi

        # VM finalizer clear is best-effort (object may already be gone).
        oc --kubeconfig="${dstKc}" patch "virtualmachine/${vmName}" -n "${vmNs}" \
            --type merge -p '{"metadata":{"finalizers":null}}' 1>/dev/null 2>/dev/null || true
        # Strip VMI finalizers only after a successful get showed a non-Running VMI.
        if [[ "${vmiExists}" == true ]]; then
            oc --kubeconfig="${dstKc}" patch "virtualmachineinstance/${vmName}" -n "${vmNs}" \
                --type merge -p '{"metadata":{"finalizers":null}}' 1>/dev/null 2>/dev/null || true
        fi

        # delete --timeout waits for removal; --ignore-not-found keeps retries safe.
        oc --kubeconfig="${dstKc}" delete "virtualmachine/${vmName}" -n "${vmNs}" \
            --ignore-not-found=true --timeout=2m 1>/dev/null || return 1
        oc --kubeconfig="${dstKc}" delete "virtualmachineinstance/${vmName}" -n "${vmNs}" \
            --ignore-not-found=true --timeout=2m 1>/dev/null || return 1
        oc --kubeconfig="${dstKc}" delete "datavolume/${dvName}" -n "${vmNs}" \
            --ignore-not-found=true --timeout=3m 1>/dev/null || return 1

        typeset pvcJson pvcName
        pvcJson="$(oc --kubeconfig="${dstKc}" get pvc -n "${vmNs}" -o json)" || return 1
        while read -r pvcName; do
            [[ -n "${pvcName}" ]] || continue
            oc --kubeconfig="${dstKc}" patch "persistentvolumeclaim/${pvcName}" -n "${vmNs}" \
                --type merge -p '{"metadata":{"finalizers":null}}' 1>/dev/null 2>/dev/null || true
            oc --kubeconfig="${dstKc}" delete "persistentvolumeclaim/${pvcName}" -n "${vmNs}" \
                --ignore-not-found=true --timeout=2m 1>/dev/null || return 1
        done < <(jq -r --arg dv "${dvName}" \
            '.items[].metadata.name | select(. == $dv or . == ("prime-" + $dv))' \
            <<<"${pvcJson}")
    done
}

# CclmGetVmRootDiskStorageClass — resolve root disk StorageClass for one VM.
# No fallback to a namespace-wide storage class: returning an unrelated SC
# would silently pass the StorageMap preflight for a different VM's disk.
# A failed VM read fails the lookup; ${vmName}-rootdisk is used only when the
# VM object exists but lacks a dataVolume volume name.
CclmGetVmRootDiskStorageClass() {
    typeset kc="${1:?}"
    typeset vmName="${2:?}"
    typeset vmNs="${3:?}"
    typeset vmJson='' dvName='' pvcName='' scName=''

    vmJson="$(oc --kubeconfig="${kc}" get "virtualmachine/${vmName}" -n "${vmNs}" -o json)" \
        || {
            printf 'ERROR: failed to get virtualmachine/%s in %s\n' "${vmName}" "${vmNs}" >&2
            return 1
        }
    dvName="$(jq -r 'first(.spec.template.spec.volumes[]?.dataVolume.name // empty) // ""' \
        <<<"${vmJson}")"
    [[ -z "${dvName}" ]] && dvName="${vmName}-rootdisk"

    pvcName="$(oc --kubeconfig="${kc}" get "datavolume/${dvName}" -n "${vmNs}" \
        -o jsonpath='{.status.claimName}' || true)"
    [[ -z "${pvcName}" ]] && pvcName="${dvName}"

    scName="$(oc --kubeconfig="${kc}" get "persistentvolumeclaim/${pvcName}" -n "${vmNs}" \
        -o jsonpath='{.spec.storageClassName}' 2>/dev/null || true)"
    if [[ -n "${scName}" ]]; then
        printf '%s' "${scName}"
        return 0
    fi

    printf 'ERROR: unable to resolve root-disk StorageClass for %s (pvc=%s) in %s\n' \
        "${vmName}" "${pvcName}" "${vmNs}" >&2
    return 1
}

# CclmHasDecentralizedLiveMigrationGate — check KubeVirt featureGate presence.
CclmHasDecentralizedLiveMigrationGate() {
    typeset kc="${1:?}"
    typeset kvName cnvNs

    kvName="$(_CclmKubevirtName)"
    cnvNs="$(_CclmCnvNamespace)"

    oc --kubeconfig="${kc}" get kubevirt "${kvName}" \
        -n "${cnvNs}" -o json \
        | jq -e '.spec.configuration.developerConfiguration.featureGates // [] | contains(["DecentralizedLiveMigration"])' \
        > /dev/null
}

# CclmWaitForDecentralizedLiveMigrationGate — poll KubeVirt until gate appears.
CclmWaitForDecentralizedLiveMigrationGate() {
    typeset kc="${1:?}"
    typeset -i deadline=$((SECONDS + 600))

    while (( SECONDS < deadline )); do
        CclmHasDecentralizedLiveMigrationGate "${kc}" && return 0
        sleep 10
    done
    return 1
}

# CclmEnsureDecentralizedLiveMigrationGate — enable CCLM gate via HCO; wait for sync.
# Do NOT fall back to patching KubeVirt directly: a merge patch would replace the
# entire featureGates array with only DecentralizedLiveMigration.
CclmEnsureDecentralizedLiveMigrationGate() {
    typeset kc="${1:?}"
    typeset clusterLabel="${2:?}"
    typeset hcoGate='' hcoName cnvNs

    CclmHasDecentralizedLiveMigrationGate "${kc}" && return 0
    : "Enabling DecentralizedLiveMigration featureGate on ${clusterLabel}"

    hcoName="$(_CclmHcoName)"
    cnvNs="$(_CclmCnvNamespace)"

    hcoGate="$(oc --kubeconfig="${kc}" get hyperconverged "${hcoName}" \
        -n "${cnvNs}" \
        -o jsonpath='{.spec.featureGates.decentralizedLiveMigration}' || true)"
    if [[ "${hcoGate}" != 'true' ]]; then
        oc --kubeconfig="${kc}" patch hyperconverged "${hcoName}" \
            -n "${cnvNs}" \
            --type merge -p '{"spec":{"featureGates":{"decentralizedLiveMigration":true}}}'
    fi

    CclmWaitForDecentralizedLiveMigrationGate "${kc}" && return 0

    printf 'ERROR: HCO did not propagate DecentralizedLiveMigration featureGate on %s\n' \
        "${clusterLabel}" >&2
    return 1
}

# CclmMaybeEnsureDecentralizedLiveMigration — enable CCLM gate on src and dst.
CclmMaybeEnsureDecentralizedLiveMigration() {
    typeset srcKc="${1:?}"
    typeset dstKc="${2:?}"
    [[ "$(_CclmPlanType)" != 'live' ]] && return 0
    [[ "$(_CclmEnsureDecentralizedLiveMigration)" != 'true' ]] && return 0

    CclmEnsureDecentralizedLiveMigrationGate "${srcKc}" 'src' || return 1
    CclmEnsureDecentralizedLiveMigrationGate "${dstKc}" 'dst' || return 1
    return 0
}

# CclmWaitForSyncControllerReady — local Deployment Available only.
# Cross-cluster TCP to the peer sync-controller is covered by
# acm-interop-p2p-submariner-verify (before the OTE suite), not repeated here.
CclmWaitForSyncControllerReady() {
    typeset kc="${1:?}"
    typeset clusterLabel="${2:-}"
    typeset cnvNs wait

    cnvNs="$(_CclmCnvNamespace)"
    wait="$(_CclmSyncControllerWait)"

    [[ -n "${clusterLabel}" ]] && : "Waiting for virt-synchronization-controller on ${clusterLabel}"
    oc --kubeconfig="${kc}" wait deployment/virt-synchronization-controller \
        -n "${cnvNs}" --for=condition=Available \
        --timeout="${wait}" 1>/dev/null
}

# CclmMaybeWaitForSyncControllers — wait for sync controllers on src and dst.
CclmMaybeWaitForSyncControllers() {
    typeset srcKc="${1:?}"
    typeset dstKc="${2:?}"
    [[ "$(_CclmPlanType)" != 'live' ]] && return 0

    CclmWaitForSyncControllerReady "${srcKc}" 'src' || return 1
    CclmWaitForSyncControllerReady "${dstKc}" 'dst' || return 1
}

# CclmApplyPlan — create or update MTV Plan CR (mgmt plane kubeconfig + namespace).
CclmApplyPlan() {
    typeset mgmtKc="${1:?}"
    typeset ns="${2:?}"
    typeset planName="${3:?}"
    typeset srcProvider="${4:?}"
    typeset dstProvider="${5:?}"
    typeset netMapName="${6:?}"
    typeset storMapName="${7:?}"
    typeset targetNs="${8:?}"
    typeset vmsJson="${9:?}"
    typeset planType="${10:?}"

    jq -cn \
        --arg name     "${planName}" \
        --arg ns       "${ns}" \
        --arg srcProv  "${srcProvider}" \
        --arg dstProv  "${dstProvider}" \
        --arg netMap   "${netMapName}" \
        --arg storMap  "${storMapName}" \
        --arg tgtNs    "${targetNs}" \
        --argjson vms  "${vmsJson}" \
        --arg planType "${planType}" \
        '{
            apiVersion: "forklift.konveyor.io/v1beta1",
            kind: "Plan",
            metadata: {name: $name, namespace: $ns},
            spec: {
                provider: {
                    source:      {name: $srcProv, namespace: $ns},
                    destination: {name: $dstProv, namespace: $ns}
                },
                targetNamespace: $tgtNs,
                map: {
                    network: {name: $netMap, namespace: $ns},
                    storage: {name: $storMap, namespace: $ns}
                },
                vms: $vms,
                type: $planType
            }
        }' | oc --kubeconfig="${mgmtKc}" create -f - --dry-run=client -o yaml --save-config \
        | oc --kubeconfig="${mgmtKc}" apply -f -
}

# CclmWaitPlanReady — wait for Plan Ready condition.
# Propagate oc wait status: a trailing `true` would record PASS on timeout.
CclmWaitPlanReady() {
    typeset mgmtKc="${1:?}"
    typeset ns="${2:?}"
    typeset planName="${3:?}"
    typeset timeout="${4:?}"

    oc --kubeconfig="${mgmtKc}" wait "plan/${planName}" -n "${ns}" \
        --for=condition=Ready --timeout="${timeout}" 1>/dev/null
}

# CclmApplyMigration — create Migration CR referencing the Plan.
CclmApplyMigration() {
    typeset mgmtKc="${1:?}"
    typeset ns="${2:?}"
    typeset migName="${3:?}"
    typeset planName="${4:?}"

    {
        oc --kubeconfig="${mgmtKc}" create -f - --dry-run=client -o yaml --save-config
    } <<EOF | oc --kubeconfig="${mgmtKc}" apply -f -
apiVersion: forklift.konveyor.io/v1beta1
kind: Migration
metadata:
  name: ${migName}
  namespace: ${ns}
spec:
  plan:
    name: ${planName}
    namespace: ${ns}
EOF
}

# CclmMigrationPipelinePhase — read one pipeline step phase for a VM.
# Returns non-zero when the Migration get/jq fails (callers must not treat that
# as an empty phase). Empty stdout + rc=0 means the step is absent/not set.
CclmMigrationPipelinePhase() {
    typeset mgmtKc="${1:?}"
    typeset ns="${2:?}"
    typeset migName="${3:?}"
    typeset vmName="${4:?}"
    typeset stepName="${5:?}"
    typeset reqTimeout="${6:-}"
    typeset migJson='' phase=''
    typeset -a ocArgs=(--kubeconfig="${mgmtKc}")

    [[ -n "${reqTimeout}" ]] && ocArgs+=(--request-timeout="${reqTimeout}")

    migJson="$(oc "${ocArgs[@]}" get "migration/${migName}" -n "${ns}" -o json)" || return 1

    phase="$(jq -r --arg vm "${vmName}" --arg step "${stepName}" \
        '.status.vms[]? | select(.name == $vm) | .pipeline[]? | select(.name == $step) | .phase' \
        <<<"${migJson}" | head -1)" || return 1
    [[ -n "${phase}" && "${phase}" != "null" ]] && printf '%s' "${phase}"
    return 0
}

# CclmPrintMigrationPipeline — log migration VM pipeline phases.
# Optional 4th arg: oc --request-timeout (same budget as the poll loop).
CclmPrintMigrationPipeline() {
    typeset mgmtKc="${1:?}"
    typeset ns="${2:?}"
    typeset migName="${3:?}"
    typeset reqTimeout="${4:-}"
    typeset -a ocArgs=(--kubeconfig="${mgmtKc}")

    [[ -n "${reqTimeout}" ]] && ocArgs+=(--request-timeout="${reqTimeout}")

    oc "${ocArgs[@]}" get "migration/${migName}" -n "${ns}" \
        -o jsonpath='{range .status.vms[*]}{.name}{"\n"}{range .pipeline[*]}  {.name}: {.phase}{"\n"}{end}{"\n"}{end}' \
        || true
}

# CclmCheckSyncStuck — fail when the stuck VMIM pair holds past syncStuckMinutes.
# Per-VM timers (nameref array, -1 = not in pair) start when both
# Synchronization=Running AND (src=Synchronizing, dst=WaitingForSync) are
# observed — not when the pipeline step alone becomes Running — so a slow but
# healthy sync is not aborted the moment the pair appears after a long step.
# Transient Migration reads keep the timer (do not reset).
# Requires caller-scope: vmCount, syncStuckMinutes.
# Plan type from MTV__PLAN_TYPE or MTV__HS__PLAN_TYPE.
# Optional 10th arg: oc --request-timeout for Migration reads (e.g. 30s).
CclmCheckSyncStuck() {
    typeset mgmtKc="${1:?}"
    typeset ns="${2:?}"
    typeset migName="${3:?}"
    typeset vmPrefix="${4:?}"
    typeset srcKc="${5:?}"
    typeset srcNs="${6:?}"
    typeset dstKc="${7:?}"
    typeset dstNs="${8:?}"
    # Distinct nameref name — same identifier as the caller array would be circular.
    typeset -n _pairTimers="${9:?}"
    typeset reqTimeout="${10:-}"
    typeset -i i
    typeset syncPhase vmName srcVmimPhase destVmimPhase

    [[ "$(_CclmPlanType)" != 'live' ]] && return 0
    (( syncStuckMinutes > 0 )) || return 0

    for (( i = 1; i <= vmCount; i++ )); do
        vmName="${vmPrefix}-${i}"
        if ! syncPhase="$(CclmMigrationPipelinePhase "${mgmtKc}" "${ns}" "${migName}" \
            "${vmName}" 'Synchronization' "${reqTimeout}")"; then
            # Keep pair timer across transient Migration read failures.
            continue
        fi
        if [[ "${syncPhase}" != 'Running' ]]; then
            _pairTimers[i]=-1
            continue
        fi

        srcVmimPhase="$(CclmVmimPhase "${srcKc}" "${srcNs}" "${vmName}")" || return 1
        destVmimPhase="$(CclmVmimPhase "${dstKc}" "${dstNs}" "${vmName}")" || return 1

        if [[ "${srcVmimPhase}" == 'Synchronizing' && "${destVmimPhase}" == 'WaitingForSync' ]]; then
            if (( _pairTimers[i] < 0 )); then
                _pairTimers[i]="${SECONDS}"
            fi
            if (( SECONDS - _pairTimers[i] >= syncStuckMinutes * 60 )); then
                printf 'ERROR: Synchronization pair stuck >%dm on %s/%s (src=%s, dst=%s)\n' \
                    "${syncStuckMinutes}" "${migName}" "${vmName}" \
                    "${srcVmimPhase}" "${destVmimPhase}" >&2
                return 1
            fi
        else
            _pairTimers[i]=-1
        fi
    done
    return 0
}

# CclmWaitMigrationSucceeded — poll until Migration Succeeded or Failed.
# Sync-stuck uses the same vmPrefix/src/dst args; requires vmCount and
# syncStuckMinutes in caller scope (same as CclmCheckSyncStuck).
CclmWaitMigrationSucceeded() {
    typeset mgmtKc="${1:?}"
    typeset ns="${2:?}"
    typeset migName="${3:?}"
    typeset timeout="${4:?}"
    typeset pollInterval="${5:?}"
    typeset vmPrefix="${6:?}"
    typeset srcKc="${7:?}"
    typeset srcNs="${8:?}"
    typeset dstKc="${9:?}"
    typeset dstNs="${10:?}"
    typeset -i deadline i remain
    # shellcheck disable=SC2034  # array passed by nameref to CclmCheckSyncStuck
    typeset -a syncPairStartedAtByVm
    typeset succeededStatus='' failedStatus='' reqTimeout=''

    for (( i = 1; i <= vmCount; i++ )); do
        syncPairStartedAtByVm[i]=-1
    done

    deadline=$((SECONDS + $(CclmParseOcWaitDurationSeconds "${timeout}")))

    remain=$(( deadline - SECONDS ))
    (( remain > 0 )) || return 1
    # Existence probe: short timeout so a hung API does not burn the full migration
    # budget before the poll loop. Caps at remain when the deadline is already near.
    # Explicit return: JStep runs this on the LHS of || so errexit is disabled in the body.
    typeset -i existTimeout=30
    (( remain < existTimeout )) && existTimeout=remain
    oc --kubeconfig="${mgmtKc}" --request-timeout="${existTimeout}s" \
        get "migration/${migName}" -n "${ns}" -o name >/dev/null || return 1

    # Refresh remain/reqTimeout before every oc read so a slow first call cannot
    # leave a stale budget for the next (amp-rh: avoid ~3x past deadline).
    # Check Succeeded immediately after its read so a deadline expiry between
    # reads cannot discard an already-observed success.
    while (( SECONDS < deadline )); do
        remain=$(( deadline - SECONDS ))
        (( remain > 0 )) || return 1
        reqTimeout="${remain}s"
        succeededStatus="$(oc --kubeconfig="${mgmtKc}" --request-timeout="${reqTimeout}" \
            get "migration/${migName}" -n "${ns}" \
            -o jsonpath='{.status.conditions[?(@.type=="Succeeded")].status}' || true)"
        [[ "${succeededStatus}" == 'True' ]] && return 0

        remain=$(( deadline - SECONDS ))
        (( remain > 0 )) || return 1
        reqTimeout="${remain}s"
        failedStatus="$(oc --kubeconfig="${mgmtKc}" --request-timeout="${reqTimeout}" \
            get "migration/${migName}" -n "${ns}" \
            -o jsonpath='{.status.conditions[?(@.type=="Failed")].status}' || true)"

        if [[ "${failedStatus}" == 'True' ]]; then
            remain=$(( deadline - SECONDS ))
            (( remain > 0 )) || return 1
            reqTimeout="${remain}s"
            oc --kubeconfig="${mgmtKc}" --request-timeout="${reqTimeout}" \
                get "migration/${migName}" -n "${ns}" \
                -o jsonpath='{range .status.conditions[*]}{.type}{": "}{.status}{" — "}{.message}{"\n"}{end}' \
                1>&2 || true
            CclmPrintMigrationPipeline "${mgmtKc}" "${ns}" "${migName}" "${reqTimeout}" 1>&2
            return 1
        fi

        # Explicit return: JStep runs WaitMigrationSucceeded on the LHS of ||,
        # so errexit is off here and a bare CheckSyncStuck failure would be ignored.
        remain=$(( deadline - SECONDS ))
        (( remain > 0 )) || return 1
        reqTimeout="${remain}s"
        CclmCheckSyncStuck "${mgmtKc}" "${ns}" "${migName}" "${vmPrefix}" \
            "${srcKc}" "${srcNs}" "${dstKc}" "${dstNs}" syncPairStartedAtByVm \
            "${reqTimeout}" \
            || return 1

        remain=$(( deadline - SECONDS ))
        (( remain > 0 )) || return 1
        reqTimeout="${remain}s"
        # Pipeline print is the per-poll status breadcrumb (no extra Succeeded-message GET).
        CclmPrintMigrationPipeline "${mgmtKc}" "${ns}" "${migName}" "${reqTimeout}"
        : "Migration ${migName} in progress (${SECONDS}/${deadline}s)"
        sleep "${pollInterval}"
    done

    return 1
}
