#!/bin/bash
set -euxo pipefail; shopt -s inherit_errexit

# Restrictive default permissions: anything this step writes is owner-only.
umask 077

# Hard wall-clock budget for the whole step.  The ref timeout is 2h with a
# 5m grace period; the budget stops short of it so a phase that hits the
# limit can record its failure row and let the EXIT trap write the JUnit
# report, instead of the pod being terminated mid-wait with no report at
# all.
typeset -i stepStartBudget=0
stepStartBudget=$(date +%s)
typeset -i stepDeadline=$(( stepStartBudget + 115 * 60 ))
# Longest single compliance pass (the oc wait timeout below), so a pass is
# only started when a full pass still fits inside the step budget.
typeset -i compliancePassBudget=$(( 40 * 60 ))

# --- JUnit carrier ---------------------------------------------------
# Every assertion this step performs is reported as one JUnit testcase.
# The carrier runs from the EXIT trap, so the report is written on both
# the success and the failure path.  Rows start as skipped and are
# recorded as the script reaches each check: a row that never runs stays
# visible as a skip instead of silently disappearing from the report.
ARTIFACT_DIR="${ARTIFACT_DIR:=/tmp/artifacts}"
mkdir -p "${ARTIFACT_DIR}"
# Raw suite name and file name carry the step identity; ExitTrap
# post-processing renames the suite and merges this file into
# junit--interop-acm-policy-set-opp-bundle-deployment.xml.
typeset _junitRawSuffix=''
_junitRawSuffix="$(basename "$(mktemp -u /tmp/junit-opp-bundle-deployment.XXXXXX)")"
typeset junitFile="${ARTIFACT_DIR}/junit_interop-acm-policy-set-opp-bundle-deployment-${_junitRawSuffix}.xml"
# Report name the post-processing helper merges into and writes to the
# SHARED_DIR root; the EXIT-trap fallback copy looks for it there.
typeset mergedJunitFile='junit--interop-acm-policy-set-opp-bundle-deployment.xml'
typeset mergedJunitFilePerRun="${mergedJunitFile%.xml}-${_junitRawSuffix}.xml"
typeset -i mergeSucceeded=0

# Suite naming for the JUnit post-processing library: compose its suite-name
# template from the component-suffixed prefix variable the consuming job sets.
# The step ref declares the prefix with no default on purpose, so a step-local
# value can never pin a prefix the job cannot see. When the prefix is unset
# the raw suite name is kept, so the step still reports, and the gap is called
# out loudly instead of failing the run.
if [[ -n "${LP_QE__CR__TS_NAME__PFX__ACM:-}" ]]; then
    export LP_IO__ET_PPP__NEW_TS_NAME="${LP_QE__CR__TS_NAME__PFX__ACM:+${LP_QE__CR__TS_NAME__PFX__ACM}--}%s"
else
    echo ">>> WARNING: LP_QE__CR__TS_NAME__PFX__ACM is unset or empty; keeping the raw suite name, which will not route to a component" >&2
    unset LP_IO__ET_PPP__NEW_TS_NAME
fi

typeset -A testStatus=()
typeset -A testDuration=()
typeset -A testFailureMsg=()
typeset -a allTests=(
    "openshift-plus-policy-set-deployed"
    "subscription-channel-pin-local-quay-quay-operator"
    "subscription-channel-pin-openshift-storage-odf-operator"
    "local-cluster-placement-predicate-removed"
    "quay-registry-available"
    "policies-compliant"
)

for t in "${allTests[@]}"; do
    testStatus["${t}"]="skipped"
    testDuration["${t}"]=0
    testFailureMsg["${t}"]="Test did not run"
done

typeset -i suiteStart=0
suiteStart=$(date +%s)

RecordResult () {
    typeset name="${1}"; shift
    typeset status="${1}"; shift
    typeset msg="${1:-}"; shift || true
    typeset dur="${1:-0}"; shift || true
    testStatus["${name}"]="${status}"
    testDuration["${name}"]="${dur}"
    testFailureMsg["${name}"]="${msg}"
    true
}

# shellcheck disable=SC2317,SC2329
GenerateJunit () {
    typeset -i total=${#allTests[@]}
    typeset -i failures=0 skipped=0
    typeset -i elapsed=0
    elapsed=$(( $(date +%s) - suiteStart ))

    for t in "${allTests[@]}"; do
        [[ "${testStatus[${t}]}" == "failed" ]] && failures=$((failures + 1))
        [[ "${testStatus[${t}]}" == "skipped" ]] && skipped=$((skipped + 1))
    done

    cat > "${junitFile}" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<testsuites>
  <testsuite name="interop-acm-policy-set-opp-bundle-deployment" tests="${total}" failures="${failures}" errors="0" skipped="${skipped}" time="${elapsed}">
EOF

    for t in "${allTests[@]}"; do
        typeset escapedName=''
        escapedName="$(printf '%s' "${t}" | sed 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g; s/"/\&quot;/g')"
        typeset escapedMsg=''
        escapedMsg="$(printf '%s' "${testFailureMsg[${t}]}" | sed 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g; s/"/\&quot;/g')"

        if [[ "${testStatus[${t}]}" == "failed" ]]; then
            echo "    <testcase name=\"${escapedName}\" classname=\"interop-acm-policy-set-opp-bundle-deployment\" time=\"${testDuration[${t}]}\"><failure message=\"${escapedMsg}\">${escapedMsg}</failure></testcase>" >> "${junitFile}"
        elif [[ "${testStatus[${t}]}" == "skipped" ]]; then
            echo "    <testcase name=\"${escapedName}\" classname=\"interop-acm-policy-set-opp-bundle-deployment\" time=\"${testDuration[${t}]}\"><skipped message=\"${escapedMsg}\"/></testcase>" >> "${junitFile}"
        else
            echo "    <testcase name=\"${escapedName}\" classname=\"interop-acm-policy-set-opp-bundle-deployment\" time=\"${testDuration[${t}]}\"/>" >> "${junitFile}"
        fi
    done

    cat >> "${junitFile}" <<'EOF'
  </testsuite>
</testsuites>
EOF
    cat "${junitFile}"
    true
}

# Put this step's report where CI-operator collects it.  CI-operator supports
# a flat SHARED_DIR only: its state collector reads the files directly under
# it and skips directories, so a raw copy into ${SHARED_DIR}/junit/ is never
# picked up.  On success the post-processing helper has already written the
# merged report to the SHARED_DIR root and this returns without copying; when
# the helper was unavailable or failed, the raw report goes to that root
# instead, so a failing run still carries its evidence.
# shellcheck disable=SC2317
_propagate_junit () {
    [[ -n "${SHARED_DIR:-}" ]] || return 0
    # No early return on a pre-existing stable report: with per-run staging
    # only this function writes the stable name, so a successful merge must
    # always replace whatever a previous run left there.
    if [[ -s "${ARTIFACT_DIR}/${mergedJunitFilePerRun}" ]] && { (( mergeSucceeded )) || [[ ! -e "${junitFile}" ]] || [[ "${ARTIFACT_DIR}/${mergedJunitFilePerRun}" -nt "${junitFile}" ]]; }; then
        if cp "${ARTIFACT_DIR}/${mergedJunitFilePerRun}" "${SHARED_DIR}/${mergedJunitFile}"; then
            rm -f "${SHARED_DIR}/${mergedJunitFilePerRun}" || true
            return 0
        fi
        # The stable copy failed: keep the per-run report in SHARED_DIR so
        # this run's result survives beside any stale stable report.
        printf '%s\n' "WARNING: failed to copy ${ARTIFACT_DIR}/${mergedJunitFilePerRun} to ${SHARED_DIR}/; keeping the per-run report" >&2
    fi
    if [[ -e "${junitFile}" ]]; then
        cp "${junitFile}" "${SHARED_DIR}/" || printf '%s\n' "WARNING: failed to copy ${junitFile} to ${SHARED_DIR}/" >&2
        rm -f "${SHARED_DIR}/${mergedJunitFile}" || true
        return 0
    fi
    printf '%s\n' "WARNING: no report from this invocation could be published to ${SHARED_DIR}/" >&2
    rm -f "${SHARED_DIR}/${mergedJunitFile}" || true
}

# Load the ExitTrap library for JUnit XML post-processing from the vendored,
# reviewed copy next to the test-suites root (see
# test-suites/vendor/README.md); when the vendor directory is absent the
# post-processing is skipped with a warning.  The vendored and pinned copy
# exists because this code runs in a shell with cluster credentials: an
# unreviewed push to the library's main branch must not change this step's
# behavior.
typeset _exitTrapVendorDir=''
typeset _exitTrapScriptDir=''
_exitTrapScriptDir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
_exitTrapVendorDir="${_exitTrapScriptDir}"
while [[ -n "${_exitTrapVendorDir}" && ! -f "${_exitTrapVendorDir}/vendor/ExitTrap--PostProcessPrep.sh" ]]; do
    [[ "${_exitTrapVendorDir}" == "/" ]] && { _exitTrapVendorDir=''; break; }
    _exitTrapVendorDir="$(dirname "${_exitTrapVendorDir}")"
done
if [[ -n "${_exitTrapVendorDir}" ]]; then
    source "${_exitTrapVendorDir}/vendor/ExitTrap--PostProcessPrep.sh"
else
    echo 'WARNING: vendored ExitTrap--PostProcessPrep.sh not found; junit post-processing skipped' >&2
fi

# Post-process the JUnit XML for Component Readiness routing.  This runs from
# the EXIT trap, which clears errexit first, so the helper is called
# unguarded: `helper ... || warn` would disable errexit inside the helper and
# let a failed merge continue into its archive and shared-copy steps.  The
# status is inspected instead, and an unloaded helper (download failure) or a
# post-processing failure is warned about without overwriting the script's
# exit status.  The merged file name is passed explicitly: the library default
# (jUnit.xml) is not picked up by the prow JUnit viewer (lowercase junit
# prefix required) and collides with other steps in shared storage.
PostProcessJunit () {
    typeset -i postProcessRc=0
    if type -t ExitTrap--PostProcessPrep 1>/dev/null; then
        ExitTrap--PostProcessPrep "${mergedJunitFilePerRun}" "${junitFile}"
        postProcessRc=$?
        if (( postProcessRc != 0 )); then
            echo "WARNING: junit post-processing failed (rc=${postProcessRc})" >&2
        fi
        if (( postProcessRc == 0 )); then
            mergeSucceeded=1
        else
            mergeSucceeded=0
        fi
    else
        echo "WARNING: ExitTrap--PostProcessPrep not available, skipping junit remapping" >&2
        mergeSucceeded=0
    fi
    true
}

# Order matters: the raw report is generated first, the helper merges it and
# writes the merged report to the SHARED_DIR root, and the fallback copy runs
# last so it can tell whether that merged report is there.
trap '{(
    set +e
    GenerateJunit
    PostProcessJunit
    _propagate_junit
    rm -rf "${policyCloneDir:-}"
    true
)}' EXIT

policyCloneDir="$(mktemp -d /tmp/policy-collection.XXXXXX)"
git clone --depth 1 https://github.com/stolostron/policy-collection.git "${policyCloneDir}"
cd "${policyCloneDir}/deploy"

# Optional step inputs: default them so the script also runs under `set -u`
# when the step ref or a local run leaves them unset (local runs set only
# OTE__TS__DIR and KUBECONFIG per the README); without the defaults bash
# stops at the first reference with "unbound variable", before any row is
# recorded.
: "${LPC_LP_OPP__QUAY__OPERATOR_CHANNEL:=}"
: "${LPC_LP_OPP__ODF__OPERATOR_CHANNEL:=}"
: "${LPC_LP_OPP__ACM_PS__SKIP_POLICIES:=}"

# Channel overrides are applied to the deployed OLM Subscription objects
# in-cluster (see PinSubscriptionChannel below).  Patching the local clone
# has no effect: deploy.sh creates a GitOps Subscription that syncs the
# upstream repository content, so local edits never reach the cluster.
for _channelVar in LPC_LP_OPP__QUAY__OPERATOR_CHANNEL LPC_LP_OPP__ODF__OPERATOR_CHANNEL; do
  typeset _channelVal="${!_channelVar}"
  if [[ -n "${_channelVal}" ]] && [[ ! "${_channelVal}" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
    echo "Invalid ${_channelVar}: ${_channelVal}" >&2
    exit 1
  fi
done

# Pin an OLM Subscription channel in-cluster.  The subscription objects
# are created by the openshift-plus policies (enforce, musthave
# compliance): an in-cluster merge patch only adds spec.channel, which the
# musthave check does not consider a violation, so the pin persists
# without triggering policy remediation.
PinSubscriptionChannel () {
  typeset subNamespace="${1}" subName="${2}" channel="${3}"
  # Best Practices: wait with `oc wait --for=create` (plain condition
  # waits fail fast on NotFound, so the object must be awaited for
  # creation first); then pin the channel on the existing subscription.
  if ! oc wait "subscription/${subName}" -n "${subNamespace}" \
      --for=create --timeout=600s 1>/dev/null; then
    printf '%s\n' "Error: subscription ${subNamespace}/${subName} not found after 10 minutes; cannot pin channel ${channel}" >&2
    return 1
  fi
  if ! oc patch subscription "${subName}" -n "${subNamespace}" --type merge \
    -p "$(jq -cn --arg ch "${channel}" '{spec:{channel:$ch}}')"; then
    printf '%s\n' "Error: failed to patch subscription ${subNamespace}/${subName} to channel ${channel}" >&2
    return 1
  fi
  : "Pinned subscription ${subNamespace}/${subName} to channel ${channel}"
}

# A nonzero deploy.sh status exits here under errexit, before the deployment
# row is recorded, which would leave the JUnit trap reporting the check as
# skipped with no failure row.  Record the failure, then exit as before.
typeset -i deployStart=0
deployStart=$(date +%s)
if ! echo 'y' | ./deploy.sh -p policygenerator/policy-sets/stable/openshift-plus -n policies -u https://github.com/stolostron/policy-collection.git -a openshift-plus; then
  RecordResult "openshift-plus-policy-set-deployed" "failed" "deploy.sh returned a nonzero status; the openshift-plus policy set was not submitted" "$(( $(date +%s) - deployStart ))"
  exit 1
fi

# openshift-plus generates ~25 policies; require 4+ before oc wait to avoid
# racing the GitOps Subscription propagation (stolostron/policy-collection#174)
typeset -i expectedMinPolicies=4
typeset -i pollDeadline=$((SECONDS + 600))
typeset -i policyGateStart=0
policyGateStart=$(date +%s)
typeset policyCountJson=''
typeset -i policyCountRc=0
until policyCountJson="$(oc get policies -n policies --request-timeout=60s -o jsonpath-as-json='{.items[*].metadata.name}' | jq 'length')" || policyCountRc=$?; (( policyCountRc != 0 )) && { printf '%s\n' "Error: failed to query policies (rc=${policyCountRc})" >&2; RecordResult "openshift-plus-policy-set-deployed" "failed" "oc get policies query failed with exit code ${policyCountRc}; the policy set state is unknown" "$(( $(date +%s) - policyGateStart ))"; exit 1; }; (( policyCountJson >= expectedMinPolicies )); do
  ((SECONDS > pollDeadline)) && {
    printf '%s\n' "Error: fewer than ${expectedMinPolicies} policies after 10 minutes" >&2
    RecordResult "openshift-plus-policy-set-deployed" "failed" "Fewer than ${expectedMinPolicies} policies in namespace policies after 10 minutes" "$(( $(date +%s) - policyGateStart ))"
    exit 1
  }
  sleep 5
done
RecordResult "openshift-plus-policy-set-deployed" "passed" "" "$(( $(date +%s) - policyGateStart ))"

# Apply requested channel overrides to the deployed OLM subscriptions.  The
# ODF pin runs before the Quay pin on purpose: an ODF subscription installed
# from the catalog default channel has to be corrected before the Quay pin
# (whose wait can take up to ten minutes and exits on failure) and before the
# Quay readiness wait below, so a default-channel ODF install failure cannot
# hold the ODF correction behind either of them.
if [[ -n "${LPC_LP_OPP__ODF__OPERATOR_CHANNEL}" ]]; then
  typeset -i odfPinStart=0
  odfPinStart=$(date +%s)
  if PinSubscriptionChannel openshift-storage odf-operator "${LPC_LP_OPP__ODF__OPERATOR_CHANNEL}"; then
    RecordResult "subscription-channel-pin-openshift-storage-odf-operator" "passed" "" "$(( $(date +%s) - odfPinStart ))"
  else
    RecordResult "subscription-channel-pin-openshift-storage-odf-operator" "failed" "Could not pin subscription openshift-storage/odf-operator to channel ${LPC_LP_OPP__ODF__OPERATOR_CHANNEL}" "$(( $(date +%s) - odfPinStart ))"
    exit 1
  fi
else
  RecordResult "subscription-channel-pin-openshift-storage-odf-operator" "skipped" "LPC_LP_OPP__ODF__OPERATOR_CHANNEL not set"
fi
if [[ -n "${LPC_LP_OPP__QUAY__OPERATOR_CHANNEL}" ]]; then
  typeset -i quayPinStart=0
  quayPinStart=$(date +%s)
  if PinSubscriptionChannel local-quay quay-operator "${LPC_LP_OPP__QUAY__OPERATOR_CHANNEL}"; then
    RecordResult "subscription-channel-pin-local-quay-quay-operator" "passed" "" "$(( $(date +%s) - quayPinStart ))"
  else
    RecordResult "subscription-channel-pin-local-quay-quay-operator" "failed" "Could not pin subscription local-quay/quay-operator to channel ${LPC_LP_OPP__QUAY__OPERATOR_CHANNEL}" "$(( $(date +%s) - quayPinStart ))"
    exit 1
  fi
else
  RecordResult "subscription-channel-pin-local-quay-quay-operator" "skipped" "LPC_LP_OPP__QUAY__OPERATOR_CHANNEL not set"
fi

# Remove the local-cluster exclusion from the clusters placement in-cluster
# so SecuredCluster policies can target local-cluster.  In OPP single-cluster
# test environments local-cluster is the only managed cluster, and the
# default NotIn rule prevents the SecuredCluster CR from being created:
# causing stackrox-opp-readiness to timeout.  Best effort: if the placement
# shape differs or the appsub resync restores the predicate, behaviour falls
# back to the upstream default.
# Best Practices: wait with `oc wait --for=create` instead of a polling
# loop (plain condition waits fail fast on NotFound).
typeset -i placementStart=0
placementStart=$(date +%s)
if oc wait "placement/placement-openshift-plus-clusters" -n policies \
    --for=create --timeout=300s 1>/dev/null; then
  if oc patch placement placement-openshift-plus-clusters -n policies --type json \
    -p '[{"op":"test","path":"/spec/predicates/0/requiredClusterSelector/labelSelector/matchExpressions/1/key","value":"local-cluster"},{"op":"remove","path":"/spec/predicates/0/requiredClusterSelector/labelSelector/matchExpressions/1"}]'; then
    RecordResult "local-cluster-placement-predicate-removed" "passed" "" "$(( $(date +%s) - placementStart ))"
  else
    printf '%s\n' "Warning: could not remove local-cluster NotIn predicate from placement (continuing with upstream default)" >&2
    RecordResult "local-cluster-placement-predicate-removed" "skipped" "Placement patch did not apply; upstream default predicate retained" "$(( $(date +%s) - placementStart ))"
  fi
else
  printf '%s\n' "Warning: placement placement-openshift-plus-clusters not found after 5 minutes; skipping local-cluster predicate removal" >&2
  RecordResult "local-cluster-placement-predicate-removed" "skipped" "Placement placement-openshift-plus-clusters not found after 5 minutes" "$(( $(date +%s) - placementStart ))"
fi

# Wait for Quay registry to be ready (checks operator-deployed Quay)
typeset -a quayNamespacesArr=(quay openshift-quay quay-enterprise local-quay)
typeset quayFound=false
typeset quaySearchIncomplete=false
typeset -i quayStart=0
quayStart=$(date +%s)
typeset ns=''
for ns in "${quayNamespacesArr[@]}"; do
  # Branch on the query's exit status: an API or RBAC failure must not read
  # as "no QuayRegistry in this namespace".  Only the CRD-absent and
  # empty-list answers are expected, and those stay quiet.
  typeset quayJson="" quayQueryErr=""
  typeset -i quayQueryRc=0
  quayJson="$(oc get quayregistry -n "${ns}" --request-timeout=60s -o json 2>&1)" || quayQueryRc=$?
  if (( quayQueryRc != 0 )); then
    quayQueryErr="${quayJson}"
    if [[ "${quayQueryErr}" == *"doesn't have a resource type"* || "${quayQueryErr}" == *"No resources found"* ]]; then
      : "No QuayRegistry API or objects in namespace ${ns}"
    else
      printf '%s\n' "Warning: could not query QuayRegistry in namespace ${ns} (rc=${quayQueryRc}): ${quayQueryErr}" >&2
      quaySearchIncomplete=true
    fi
    continue
  fi
  typeset -i quayItemCount=0
  if ! quayItemCount="$(printf '%s' "${quayJson}" | jq '.items | length')"; then
    printf '%s\n' "Warning: could not count QuayRegistry objects in namespace ${ns}; skipping it" >&2
    quaySearchIncomplete=true
    continue
  fi
  if (( quayItemCount > 0 )); then
    : "Found Quay Operator deployment in namespace ${ns}, waiting for ready condition"
    if ! oc wait quayregistry --all -n "${ns}" \
      --for condition=Available=True \
      --timeout=10m; then
      RecordResult "quay-registry-available" "failed" "QuayRegistry in namespace ${ns} did not become Available within 10 minutes" "$(( $(date +%s) - quayStart ))"
      # Diagnostics: the resource type without a name lists the namespace's
      # registries (`--all` is not a supported `oc get` form here), and each
      # command is best effort so one failure does not suppress the next.
      oc get quayregistry -n "${ns}" --ignore-not-found -o yaml || true
      oc describe quayregistry -n "${ns}" || true
      exit 1
    fi
    RecordResult "quay-registry-available" "passed" "" "$(( $(date +%s) - quayStart ))"
    quayFound=true
    break
  fi
done
if [[ "${quayFound}" == "false" ]]; then
  # The list above ran moments after deploy.sh made the openshift-plus
  # policies compliant, and the Quay policy may still be creating the
  # QuayRegistry: an empty list is not yet absence.  Wait bounded for its
  # creation in the namespace the openshift-plus policies target (Best
  # Practices: `oc wait --for=create`; plain condition waits fail fast on
  # NotFound), and only record the skip when nothing appears.
  typeset _quayWaitErr=""
  typeset -i _quayWaitRc=0
  typeset -i _quayWaitStart=0
  _quayWaitStart=$(date +%s)
  typeset -i _quayWaitElapsed=0
  _quayWaitErr="$(oc wait quayregistry --all -n local-quay --for=create --timeout=120s 2>&1 1>/dev/null)" || _quayWaitRc=$?
  _quayWaitElapsed=$(( $(date +%s) - _quayWaitStart ))
  if (( _quayWaitRc == 0 )); then
    if ! oc wait quayregistry --all -n local-quay \
      --for condition=Available=True \
      --timeout=10m; then
      RecordResult "quay-registry-available" "failed" "QuayRegistry in namespace local-quay did not become Available within 10 minutes" "$(( $(date +%s) - quayStart ))"
      oc get quayregistry -n local-quay --ignore-not-found -o yaml || true
      oc describe quayregistry -n local-quay || true
      exit 1
    fi
    RecordResult "quay-registry-available" "passed" "" "$(( $(date +%s) - quayStart ))"
  else
    if [[ "${_quayWaitErr,,}" == *"doesn't have a resource type"* ]]; then
      typeset -i _quayPollDeadline=$(( _quayWaitStart + 120 ))
      typeset _quayPollJson=""
      typeset -i _quayPollRc=0
      typeset -i _quayPollCount=0
      typeset _quayPollHandled=false
      while (( $(date +%s) < _quayPollDeadline )); do
        typeset -i _quayPollNow=0
        _quayPollNow=$(date +%s)
        typeset -i _quayPollRemaining=$(( _quayPollDeadline - _quayPollNow ))
        if (( _quayPollRemaining <= 0 )); then
          break
        fi
        typeset -i _quayPollSleep=15
        if (( _quayPollSleep > _quayPollRemaining )); then
          _quayPollSleep=${_quayPollRemaining}
        fi
        sleep "${_quayPollSleep}"
        # Query after every sleep, including the last one: a registry that
        # appears after the final poll but before the deadline must still be
        # checked before absence is recorded (the loop-top check ends the
        # polling after this query).
        _quayPollJson="$(oc get quayregistry -n local-quay --request-timeout=60s -o json 2>&1)" || _quayPollRc=$?
        if (( _quayPollRc != 0 )); then
          if [[ "${_quayPollJson,,}" == *"doesn't have a resource type"* ]] || [[ "${_quayPollJson,,}" == *"no resources found"* ]]; then
            _quayPollRc=0
            continue
          else
            printf '%s\n' "Warning: could not query QuayRegistry in namespace local-quay (rc=${_quayPollRc}): ${_quayPollJson}" >&2
            quaySearchIncomplete=true
            break
          fi
        fi
        if ! _quayPollCount="$(printf '%s' "${_quayPollJson}" | jq '.items | length')"; then
          printf '%s\n' "Warning: could not count QuayRegistry objects in namespace local-quay after wait failure" >&2
          quaySearchIncomplete=true
          break
        fi
        if (( _quayPollCount > 0 )); then
          if ! oc wait quayregistry --all -n local-quay --for condition=Available=True --timeout=10m; then
            RecordResult "quay-registry-available" "failed" "QuayRegistry in namespace local-quay did not become Available within 10 minutes" "$(( $(date +%s) - quayStart ))"
            oc get quayregistry -n local-quay --ignore-not-found -o yaml || true
            oc describe quayregistry -n local-quay || true
            exit 1
          fi
          RecordResult "quay-registry-available" "passed" "" "$(( $(date +%s) - quayStart ))"
          _quayPollHandled=true
          break
        fi
        _quayPollRc=0
      done
      if [[ "${_quayPollHandled}" == "true" ]]; then
        : "QuayRegistry appeared during polling and was handled"
      else
        # One final query at the deadline: the last in-loop query's snapshot
        # can predate the deadline, so a registry that appeared in that gap
        # must still be checked before absence is recorded.
        _quayPollJson="$(oc get quayregistry -n local-quay --request-timeout=60s -o json 2>&1)" || _quayPollRc=$?
        if (( _quayPollRc != 0 )); then
          if [[ "${_quayPollJson,,}" != *"doesn't have a resource type"* ]] && [[ "${_quayPollJson,,}" != *"no resources found"* ]]; then
            printf '%s\n' "Warning: could not query QuayRegistry in namespace local-quay at the deadline (rc=${_quayPollRc}): ${_quayPollJson}" >&2
            quaySearchIncomplete=true
          fi
        elif ! _quayPollCount="$(printf '%s' "${_quayPollJson}" | jq '.items | length')"; then
          printf '%s\n' "Warning: could not count QuayRegistry objects in namespace local-quay at the deadline" >&2
          quaySearchIncomplete=true
        elif (( _quayPollCount > 0 )); then
          if ! oc wait quayregistry --all -n local-quay --for condition=Available=True --timeout=10m; then
            RecordResult "quay-registry-available" "failed" "QuayRegistry in namespace local-quay did not become Available within 10 minutes" "$(( $(date +%s) - quayStart ))"
            oc get quayregistry -n local-quay --ignore-not-found -o yaml || true
            oc describe quayregistry -n local-quay || true
            exit 1
          fi
          RecordResult "quay-registry-available" "passed" "" "$(( $(date +%s) - quayStart ))"
          _quayPollHandled=true
        fi
      fi
      if [[ "${_quayPollHandled}" == "true" ]]; then
        : "QuayRegistry appeared during polling or at the deadline and was handled"
      else
        printf '%s\n' "Warning: no QuayRegistry found in namespaces: ${quayNamespacesArr[*]} after waiting 2 minutes for its creation in local-quay" >&2
        if [[ "${quaySearchIncomplete}" == "true" ]]; then
          RecordResult "quay-registry-available" "failed" "No QuayRegistry found in namespaces: ${quayNamespacesArr[*]} (waited 2 minutes for creation in local-quay) but the search was incomplete due to one or more query failures" "$(( $(date +%s) - quayStart ))"
          exit 1
        else
          RecordResult "quay-registry-available" "skipped" "No QuayRegistry found in namespaces: ${quayNamespacesArr[*]} (waited 2 minutes for creation in local-quay)" "$(( $(date +%s) - quayStart ))"
        fi
      fi
    else
      if [[ "${_quayWaitErr,,}" != *"timed out"* ]]; then
        printf '%s\n' "Warning: could not wait for QuayRegistry creation in namespace local-quay (rc=${_quayWaitRc}): ${_quayWaitErr}" >&2
        quaySearchIncomplete=true
      fi
      typeset _quayFollowJson=""
      typeset -i _quayFollowRc=0
      typeset -i _quayFollowCount=0
      typeset _quayFollowHandled=false
      if [[ "${_quayWaitErr,,}" == *"timed out"* ]]; then
        _quayFollowJson="$(oc get quayregistry -n local-quay --request-timeout=60s -o json 2>&1)" || _quayFollowRc=$?
        if (( _quayFollowRc != 0 )); then
          printf '%s\n' "Warning: could not query QuayRegistry in namespace local-quay after wait failure (rc=${_quayFollowRc}): ${_quayFollowJson}" >&2
          quaySearchIncomplete=true
        else
          if ! _quayFollowCount="$(printf '%s' "${_quayFollowJson}" | jq '.items | length')"; then
            printf '%s\n' "Warning: could not count QuayRegistry objects in namespace local-quay after wait failure" >&2
            quaySearchIncomplete=true
          elif (( _quayFollowCount > 0 )); then
            if ! oc wait quayregistry --all -n local-quay --for condition=Available=True --timeout=10m; then
              RecordResult "quay-registry-available" "failed" "QuayRegistry in namespace local-quay did not become Available within 10 minutes" "$(( $(date +%s) - quayStart ))"
              oc get quayregistry -n local-quay --ignore-not-found -o yaml || true
              oc describe quayregistry -n local-quay || true
              exit 1
            fi
            RecordResult "quay-registry-available" "passed" "" "$(( $(date +%s) - quayStart ))"
            _quayFollowHandled=true
          fi
        fi
      fi
      if [[ "${_quayFollowHandled}" == "false" ]]; then
        if (( _quayWaitElapsed < 110 )) && (( _quayFollowRc == 0 )); then
          if (( _quayFollowCount == 0 )); then
            if [[ "${quaySearchIncomplete}" != "true" ]]; then
              printf '%s\n' "Warning: could not wait for QuayRegistry creation in namespace local-quay (rc=${_quayWaitRc}): ${_quayWaitErr}" >&2
            fi
            quaySearchIncomplete=true
          fi
        fi
        printf '%s\n' "Warning: no QuayRegistry found in namespaces: ${quayNamespacesArr[*]} after waiting 2 minutes for its creation in local-quay" >&2
        if [[ "${quaySearchIncomplete}" == "true" ]]; then
          RecordResult "quay-registry-available" "failed" "No QuayRegistry found in namespaces: ${quayNamespacesArr[*]} (waited 2 minutes for creation in local-quay) but the search was incomplete due to one or more query failures" "$(( $(date +%s) - quayStart ))"
          exit 1
        else
          RecordResult "quay-registry-available" "skipped" "No QuayRegistry found in namespaces: ${quayNamespacesArr[*]} (waited 2 minutes for creation in local-quay)" "$(( $(date +%s) - quayStart ))"
        fi
      fi
    fi
  fi
fi

# ── LPC_LP_OPP__ACM_PS__SKIP_POLICIES handling ──────────────────────────────────────────
# LPC_LP_OPP__ACM_PS__SKIP_POLICIES: comma-separated policy names to exclude
# from the compliance wait.  Empty (default) means wait for ALL policies.
# Non-existent policy names produce a warning, not a failure.
typeset -a skipPoliciesArr=()
if [[ -n "${LPC_LP_OPP__ACM_PS__SKIP_POLICIES}" ]]; then
  IFS=',' read -ra _skipRawArr <<< "${LPC_LP_OPP__ACM_PS__SKIP_POLICIES}"
  for _skipEntry in "${_skipRawArr[@]}"; do
    # Trim surrounding whitespace: an untrimmed entry ("a, b" yields " b")
    # would never match a policy name and would silently skip nothing.
    _skipEntry="${_skipEntry#"${_skipEntry%%[![:space:]]*}"}"
    _skipEntry="${_skipEntry%"${_skipEntry##*[![:space:]]}"}"
    if [[ -z "${_skipEntry}" ]]; then
      printf '[%s] WARNING: ignoring empty entry in LPC_LP_OPP__ACM_PS__SKIP_POLICIES\n' \
        "$(date -u +%FT%TZ)" >&2
      continue
    fi
    skipPoliciesArr+=("${_skipEntry}")
  done
  printf '[%s] LPC_LP_OPP__ACM_PS__SKIP_POLICIES set: will skip %d polic(ies):\n' \
    "$(date -u +%FT%TZ)" "${#skipPoliciesArr[@]}" >&2
  for p in "${skipPoliciesArr[@]}"; do
    printf '  - %s\n' "${p}" >&2
  done
fi

# Write the full skip manifest for auditing / artifact collection
{
  printf '# skip-policies manifest: generated %s\n' "$(date -u +%FT%TZ)"
  printf '# LPC_LP_OPP__ACM_PS__SKIP_POLICIES=%s\n' "${LPC_LP_OPP__ACM_PS__SKIP_POLICIES}"
  printf '# Total policies to skip: %d\n' "${#skipPoliciesArr[@]}"
  for p in "${skipPoliciesArr[@]}"; do
    printf '%s\n' "${p}"
  done
} > "${ARTIFACT_DIR}/skip-policies.txt"

# Filter skipped policies by literal name match.  Policy names are matched
# as fixed strings (not regexes) so a name containing regex metacharacters
# cannot widen the match to unrelated policies.
FilterSkippedPolicies () {
  typeset line='' p='' skip=false
  while IFS= read -r line; do
    [[ -z "${line}" ]] && continue
    skip=false
    for p in "${skipPoliciesArr[@]}"; do
      [[ "${line}" == */"${p}" ]] && { skip=true; break; }
    done
    if [[ "${skip}" == false ]]; then
      printf '%s\n' "${line}" || return 1
    fi
  done
}

if (( ${#skipPoliciesArr[@]} > 0 )); then
  # Validate that skip-listed policies actually exist in the cluster
  # (literal, per-line suffix match on the <resource>[.<group>]/<name> form)
  PolicyExists () {
    typeset policyName="${1}" line=''
    while IFS= read -r line; do
      [[ "${line}" == */"${policyName}" ]] && return 0
    done
    return 1
  }
  typeset allPolicies=""
  allPolicies="$(oc get policies -n policies -o name)" || true
  for p in "${skipPoliciesArr[@]}"; do
    if ! PolicyExists "${p}" <<< "${allPolicies}"; then
      printf '[%s] WARNING: policy "%s" from LPC_LP_OPP__ACM_PS__SKIP_POLICIES not found in cluster (ignoring)\n' \
        "$(date -u +%FT%TZ)" "${p}" >&2
    fi
  done
fi

# Wait for the (non-skipped) policies to become Compliant.  `oc wait --all`
# (and the xargs variant) only considers policies that exist when it
# starts, and the GitOps Subscription propagates the set progressively:
# the first policies can appear and become compliant long before the rest
# of the set is created, so a single wait can succeed on a partial set.
# Re-run the compliance wait whenever new policies appeared during the
# previous pass.  An equal count across one pass only proves that the count
# stopped moving for the duration of that pass, not that GitOps finished
# creating the set: the set can stall below its final size for longer than
# a pass, and a pass over an already-compliant partial set returns at once.
# Succeed only after a pass ran against a set carrying the same names that
# then stayed unchanged across several spaced polls.  A same-size swap is not
# completion either: when one policy is replaced while the pass runs, the
# count is unchanged but the replacement was never waited on.
typeset -i compliancePollTarget=3
typeset -i compliancePollIntervalSeconds=30
typeset complianceStableSet=''
typeset -i complianceStableCount=0

# Request timeout for the compliance phase's blocking reads: capped by the
# time the step budget has left (minus a reserve so the EXIT trap can still
# write the JUnit report), with a floor and a ceiling so a nearly-spent
# budget still gets a usable timeout.  Without it an API that stops
# responding can hold a read past the pod deadline, and the report is never
# written.
typeset -i reportReserveSeconds=120
typeset -i minRequestTimeoutSeconds=30
typeset -i maxRequestTimeoutSeconds=300
OcRequestTimeout () {
  typeset -i now=0 timeout=0
  now=$(date +%s)
  timeout=$(( stepDeadline - now - reportReserveSeconds ))
  if (( timeout > maxRequestTimeoutSeconds )); then
    timeout="${maxRequestTimeoutSeconds}"
  fi
  if (( timeout < minRequestTimeoutSeconds )); then
    timeout=$(( stepDeadline - now - reportReserveSeconds ))
    if (( timeout < 5 )); then
      timeout=5
    fi
  fi
  printf '%ds' "${timeout}"
}

# Read the policy name set, sorted so that two reads compare equal
# regardless of the order the API returns list items in.  A read that fails
# is not an unchanged set, so it returns non-zero instead of printing an
# empty set.
PolicyNameSet () {
  typeset namesJson=''
  typeset -i namesRc=0
  namesJson="$(oc get policies -n policies --request-timeout="$(OcRequestTimeout)" -o jsonpath-as-json='{.items[*].metadata.name}')" || namesRc=$?
  if (( namesRc != 0 )) || [[ -z "${namesJson}" ]]; then
    printf '[%s] ERROR: failed to read the policy name set (rc=%d)\n' \
      "$(date -u +%FT%TZ)" "${namesRc}" >&2
    return 1
  fi
  printf '%s' "${namesJson}" | jq -r '.[]' | LC_ALL=C sort
}

# Policy count, with the read failure surfaced: a failed query is not a
# stable count.
PolicyCount () {
  typeset countJson=''
  typeset -i countRc=0
  countJson="$(oc get policies -n policies --request-timeout="$(OcRequestTimeout)" -o jsonpath-as-json='{.items[*].metadata.name}' | jq 'length')" || countRc=$?
  if (( countRc != 0 )) || [[ -z "${countJson}" ]]; then
    return 1
  fi
  printf '%s' "${countJson}"
}

# Poll until the policy name set has not changed across
# compliancePollTarget consecutive polls spaced by
# compliancePollIntervalSeconds, so a GitOps set that is still propagating is
# not accepted as complete.  On success complianceStableSet and
# complianceStableCount carry the observation.  Returns 1 when a poll fails
# and 2 when the step budget runs out while polling.
ReadStablePolicySet () {
  typeset phase="${1}"
  typeset nextSet=''
  typeset -i unchangedPolls=0
  complianceStableSet=''
  complianceStableCount=0
  while (( unchangedPolls < compliancePollTarget )); do
    if ! nextSet="$(PolicyNameSet)"; then
      printf '[%s] ERROR: could not read the policy name set while proving set stability %s\n' \
        "$(date -u +%FT%TZ)" "${phase}" >&2
      return 1
    fi
    if [[ -z "${nextSet}" ]]; then
      printf '[%s] ERROR: the policy name set is empty while proving set stability %s\n' \
        "$(date -u +%FT%TZ)" "${phase}" >&2
      return 1
    fi
    if [[ "${nextSet}" == "${complianceStableSet}" ]]; then
      unchangedPolls=$(( unchangedPolls + 1 ))
    else
      # A changed set restarts the count: the earlier observations say
      # nothing about the set that exists now.
      complianceStableSet="${nextSet}"
      unchangedPolls=1
    fi
    if (( unchangedPolls < compliancePollTarget )); then
      typeset -i pollNow=0
      pollNow=$(date +%s)
      if (( pollNow + compliancePollIntervalSeconds > stepDeadline )); then
        printf '[%s] ERROR: the step time budget ran out while proving the policy set stable %s\n' \
          "$(date -u +%FT%TZ)" "${phase}" >&2
        return 2
      fi
      sleep "${compliancePollIntervalSeconds}"
    fi
  done
  complianceStableCount=$(printf '%s\n' "${complianceStableSet}" | wc -l)
  return 0
}

# The openshift-plus generator declares exactly two PolicySets
# (openshift-plus-hub and openshift-plus-clusters); their objects are part
# of the applied bundle and must exist before the compliance result is
# accepted.  Policies can be applied, and be compliant, before either
# PolicySet object is created, and the membership reads then succeed with an
# empty list: without this requirement the row would pass with no
# bundle-membership coverage at all.  A missing PolicySet is a deployment
# gap, deliberately kept apart from explicit policy skips.
typeset -a requiredPolicySetsArr=( openshift-plus-hub openshift-plus-clusters )

# Fetch the PolicySets JSON once per check cycle, with the same request
# timeout and retry semantics as the previous per-consumer fetches, so the
# acceptance check derives both membership and presence from a single
# snapshot.
FetchPolicySetsJson () {
  typeset phase="${1}"
  typeset setsJson=''
  typeset -i try=0 rc=0
  for try in 1 2 3; do
    if setsJson="$(oc get policysets.policy.open-cluster-management.io -n policies --request-timeout="$(OcRequestTimeout)" -o json)"; then
      if [[ -n "${setsJson}" ]]; then
        printf '%s' "${setsJson}"
        return 0
      else
        rc=1
      fi
    else
      rc=$?
    fi
    if (( try < 3 )); then
      typeset -i _fetchRemaining=0
      _fetchRemaining=$(( stepDeadline - $(date +%s) - reportReserveSeconds ))
      if (( _fetchRemaining <= 0 )); then
        printf '[%s] ERROR: no time left in the step budget for another compliance pass\n' "$(date -u +%FT%TZ)" >&2
        RecordResult "policies-compliant" "failed" "Compliance wait stopped after $(( ($(date +%s) - complianceStart) / 60 )) minutes: the step time budget was exhausted before the policy set stabilized${missingExpectedNote}${complianceSkipNote}" "$(( $(date +%s) - complianceStart ))"
        exit 1
      fi
      printf '[%s] WARNING: could not read PolicySet membership %s (attempt %d/3), retrying\n' "$(date -u +%FT%TZ)" "${phase}" "${try}" >&2
      sleep 10
    fi
  done
  printf '[%s] ERROR: could not read PolicySet membership %s (rc=%d)\n' "$(date -u +%FT%TZ)" "${phase}" "${rc}" >&2
  return "${rc}"
}

# Names of the required openshift-plus PolicySets that are absent from the
# namespace.  Takes the JSON snapshot as input; a parse failure returns 2
# instead of reading as "all present".
RequiredPolicySetsMissing () {
  typeset setsJson="${1}"
  typeset setsList=''
  if ! setsList="$(printf '%s' "${setsJson}" | jq -r '.items[]? | "policyset.policy.open-cluster-management.io/" + .metadata.name')"; then
    return 2
  fi
  typeset missing=''
  typeset s=''
  for s in "${requiredPolicySetsArr[@]}"; do
    if ! grep -qx "policyset.policy.open-cluster-management.io/${s}" <<< "${setsList}"; then
      missing+="${s} "
    fi
  done
  printf '%s' "${missing% }"
  [[ -z "${missing}" ]]
}

# Count-based gates cannot see a bundle that stalls below its final size, so
# the expected membership comes from the applied PolicySets: every policy a
# PolicySet lists has to be present before compliance is accepted.  The list
# is read once per acceptance check, and a PolicySet-as-read failure retries and
# then fails the row: without the membership the stable set cannot be compared
# against the applied PolicySets, which is the only signal that closes the
# stall-below-final-size race.
ExpectedPolicyNames () {
  typeset setsJson="${1}"
  if [[ -z "${setsJson}" ]]; then
    return 1
  fi
  printf '%s' "${setsJson}" | jq -r --argjson sets "$(printf '%s\n' "${requiredPolicySetsArr[@]}" | jq -R . | jq -s .)" '
    [ .items[]?
      | select(.metadata.name as $n | $sets | index($n))
      | .spec.policies[]?
      | if type == "string"
          then .
          else (select(.kind == "Policy")
                | select((.namespace // "policies") == "policies")
                | .name)
        end ]
    | unique
    | .[]
  '
}

# Membership read with retries.  A read that cannot be completed fails the
# row instead of falling back to count and stability alone: a partial set that
# stops changing is indistinguishable from a complete one, which is the race
# this membership check exists to close.
ExpectedPolicyNamesRetry () {
  typeset phase="${1}"
  typeset setsJson=''
  typeset names=''
  typeset -i try=0 rc=0
  setsJson="$(FetchPolicySetsJson "${phase}")" || rc=$?
  if (( rc != 0 )); then
    return "${rc}"
  fi
  names="$(ExpectedPolicyNames "${setsJson}")" || rc=$?
  if (( rc != 0 )); then
    printf '[%s] ERROR: could not read PolicySet membership %s (rc=%d)\n' "$(date -u +%FT%TZ)" "${phase}" "${rc}" >&2
    return "${rc}"
  fi
  printf '%s' "${names}"
}

# Membership the observed set is missing: expected names (minus the skip list)
# that the observed set does not carry.  Both lists are passed as arguments
# and compared as sorted name sets.  A failed filter or comparison returns 2:
# only a successful comparison whose result is empty may let the row pass.
MissingExpectedPolicies () {
  typeset expectedRaw="${1}"
  typeset observedRaw="${2}"
  typeset expectedFiltered=''
  if ! expectedFiltered="$(printf '%s\n' "${expectedRaw}" | sed 's|^|policy/|' | FilterSkippedPolicies | sed 's|^policy/||')"; then
    return 2
  fi
  if [[ -z "${expectedFiltered}" ]]; then
    return 0
  fi
  typeset _mepExpectedTmp="" _mepObservedTmp=""
  _mepExpectedTmp="$(mktemp)"
  _mepObservedTmp="$(mktemp)"
  set +e
  printf '%s\n' "${expectedFiltered}" | LC_ALL=C sort > "${_mepExpectedTmp}"
  typeset -a _mepExpectedStatus=("${PIPESTATUS[@]}")
  printf '%s\n' "${observedRaw}" | LC_ALL=C sort > "${_mepObservedTmp}"
  typeset -a _mepObservedStatus=("${PIPESTATUS[@]}")
  set -e
  if (( _mepExpectedStatus[0] != 0 || _mepExpectedStatus[1] != 0 )); then
    printf '[%s] ERROR: failed to sort expected policy list for membership comparison (rc=%s)\n' "$(date -u +%FT%TZ)" "${_mepExpectedStatus[*]}" >&2
    rm -f "${_mepExpectedTmp}" "${_mepObservedTmp}"
    return 2
  fi
  if (( _mepObservedStatus[0] != 0 || _mepObservedStatus[1] != 0 )); then
    printf '[%s] ERROR: failed to sort observed policy list for membership comparison (rc=%s)\n' "$(date -u +%FT%TZ)" "${_mepObservedStatus[*]}" >&2
    rm -f "${_mepExpectedTmp}" "${_mepObservedTmp}"
    return 2
  fi
  if ! LC_ALL=C comm -23 "${_mepExpectedTmp}" "${_mepObservedTmp}" | sed '/^$/d'; then
    rm -f "${_mepExpectedTmp}" "${_mepObservedTmp}"
    return 2
  fi
  rm -f "${_mepExpectedTmp}" "${_mepObservedTmp}"
}

typeset -i policyCount=0
typeset -i prevCount=0
typeset prevSet=''
typeset -i complianceStart=0
complianceStart=$(date +%s)
typeset complianceAllSkipped=false
# The skip list is carried into the compliance row so a passing or failing
# run records which policies were excluded from the wait (the full
# manifest stays in skip-policies.txt).
typeset complianceSkipNote=''
if (( ${#skipPoliciesArr[@]} > 0 )); then
  complianceSkipNote=" (skipped by LPC_LP_OPP__ACM_PS__SKIP_POLICIES: ${skipPoliciesArr[*]})"
fi
# The stability evidence that let the compliance row pass is carried into the
# row itself, so a green run records which observation it was accepted on.
typeset complianceStabilityNote=''
# Carried into the budget-exhaustion row: a set that stabilized below the
# applied PolicySet membership is a different failure from a set that never
# stabilized, and the row has to say which one it was.
typeset missingExpectedNote=''

# Require the set to stop growing before the first compliance pass, and
# start the pass loop from the count observed there instead of -1: a pass
# against an already-stable set must be able to finish the phase on its own,
# and forcing a second pass by seeding prevCount with a sentinel charged the
# step budget for a pass the stability evidence already covered.
typeset -i stableRc=0
ReadStablePolicySet "before the first compliance pass" || stableRc=$?
if (( stableRc != 0 )); then
  RecordResult "policies-compliant" "failed" "Could not observe a stable policy set before the first compliance pass (rc=${stableRc}): the set may still be growing, so compliance cannot be accepted${complianceSkipNote}" "$(( $(date +%s) - complianceStart ))"
  exit 1
fi
policyCount="${complianceStableCount}"
prevCount="${policyCount}"
: "Policy set stable at ${policyCount} policies before the first compliance pass"

while :; do
  # Hard deadline: two 40m passes plus the earlier phases have to fit inside
  # the step timeout.  Without this check an overrunning compliance phase
  # leaves the pod to be terminated mid-wait, and the EXIT trap that writes
  # the JUnit report never runs.
  typeset -i passNow=0
  passNow=$(date +%s)
  if (( passNow + compliancePassBudget > stepDeadline )); then
    printf '[%s] ERROR: no time left in the step budget for another compliance pass\n' \
      "$(date -u +%FT%TZ)" >&2
    RecordResult "policies-compliant" "failed" "Compliance wait stopped after $(( (passNow - complianceStart) / 60 )) minutes: the step time budget was exhausted before the policy set stabilized${missingExpectedNote}${complianceSkipNote}" "$(( $(date +%s) - complianceStart ))"
    exit 1
  fi
  prevCount="${policyCount}"
  # Budget check before the membership read: the read itself is bounded by
  # OcRequestTimeout, but the remaining budget must still allow the
  # following wait and report to complete.
  typeset -i remainingBeforeExpected=0
  remainingBeforeExpected=$(( stepDeadline - $(date +%s) - reportReserveSeconds ))
  if (( remainingBeforeExpected <= 0 )); then
    printf '[%s] ERROR: no time left in the step budget for another compliance pass\n' "$(date -u +%FT%TZ)" >&2
    RecordResult "policies-compliant" "failed" "Compliance wait stopped after $(( ($(date +%s) - complianceStart) / 60 )) minutes: the step time budget was exhausted before the policy set stabilized${missingExpectedNote}${complianceSkipNote}" "$(( $(date +%s) - complianceStart ))"
    exit 1
  fi
  # Expected bundle membership, read before the pass: a set that is stable at
  # a smaller size than the applied PolicySets list is not a complete
  # deployment, whatever its count.  A read that cannot be completed is
  # retried and then fails the row: accepting on count and stability alone is
  # exactly the race this membership check exists to close, because a partial
  # set that stops changing is indistinguishable from a complete one.
  typeset expectedPolicies=''
  if ! expectedPolicies="$(ExpectedPolicyNamesRetry "before the compliance pass")"; then
    RecordResult "policies-compliant" "failed" "Could not read PolicySet membership before the compliance pass; the stable set cannot be compared against the applied PolicySets${complianceSkipNote}" "$(( $(date +%s) - complianceStart ))"
    exit 1
  fi
  # Names the pass below actually covers.  `oc wait --all` and the explicit
  # name list both only consider policies that exist when the wait starts, so
  # a policy replaced by another during the pass leaves the count unchanged
  # while the replacement policy was never waited on.  Capture the identities
  # so the post-pass comparison can tell an unchanged set from a swap.
  typeset -i remainingBeforePrevSet=0
  remainingBeforePrevSet=$(( stepDeadline - $(date +%s) - reportReserveSeconds ))
  if (( remainingBeforePrevSet <= 0 )); then
    printf '[%s] ERROR: no time left in the step budget for another compliance pass\n' "$(date -u +%FT%TZ)" >&2
    RecordResult "policies-compliant" "failed" "Compliance wait stopped after $(( ($(date +%s) - complianceStart) / 60 )) minutes: the step time budget was exhausted before the policy set stabilized${missingExpectedNote}${complianceSkipNote}" "$(( $(date +%s) - complianceStart ))"
    exit 1
  fi
  if ! prevSet="$(PolicyNameSet)"; then
    RecordResult "policies-compliant" "failed" "Failed to read the policy name set before the compliance pass; the set the wait covers is unknown${complianceSkipNote}" "$(( $(date +%s) - complianceStart ))"
    exit 1
  fi
  complianceAllSkipped=false

  if (( ${#skipPoliciesArr[@]} > 0 )); then
    # Build the wait arguments from the same snapshot the comparison uses
    # (prevSet): fetching a second policy list here would let a policy that
    # is replaced between the two reads be waited on under one name and
    # compared under another, and the row could pass on evidence the wait
    # never collected.
    typeset -a applyPoliciesArr=()
    typeset _applyFilterTmp="$(mktemp)"
    set +e
    printf '%s\n' "${prevSet}" | sed 's|^|policy/|' | FilterSkippedPolicies > "${_applyFilterTmp}"
    typeset -a _applyPipeStatus=("${PIPESTATUS[@]}")
    set -e
    if (( _applyPipeStatus[0] != 0 || _applyPipeStatus[1] != 0 || _applyPipeStatus[2] != 0 )); then
      printf '[%s] ERROR: failed to filter policy list before the compliance wait (rc=%s)\n' "$(date -u +%FT%TZ)" "${_applyPipeStatus[*]}" >&2
      RecordResult "policies-compliant" "failed" "Failed to build the filtered policy list for the compliance wait: the filter pipeline failed (rc=${_applyPipeStatus[*]})${complianceSkipNote}" "$(( $(date +%s) - complianceStart ))"
      rm -f "${_applyFilterTmp}"
      exit 1
    fi
    mapfile -t applyPoliciesArr < "${_applyFilterTmp}"
    rm -f "${_applyFilterTmp}"

    if (( ${#applyPoliciesArr[@]} > 0 )); then
      : "Waiting for ${#applyPoliciesArr[@]} non-skipped polic(ies) to become Compliant…"
      typeset -i remainingApply=0
      remainingApply=$(( stepDeadline - $(date +%s) - reportReserveSeconds ))
      if (( remainingApply <= 0 )); then
        printf '[%s] ERROR: no time left in the step budget for another compliance pass\n' "$(date -u +%FT%TZ)" >&2
        RecordResult "policies-compliant" "failed" "Compliance wait stopped after $(( ($(date +%s) - complianceStart) / 60 )) minutes: the step time budget was exhausted before the policy set stabilized${missingExpectedNote}${complianceSkipNote}" "$(( $(date +%s) - complianceStart ))"
        exit 1
      fi
      typeset -i applyWaitTimeout="${remainingApply}"
      if (( applyWaitTimeout > 2400 )); then
        applyWaitTimeout=2400
      fi
      if ! oc wait -n policies \
        --for jsonpath='{.status.compliant}'=Compliant \
        --request-timeout=60s \
        --timeout=${applyWaitTimeout}s "${applyPoliciesArr[@]}"; then
        printf '%s\n' "Non-skipped policies failed to become compliant:" >&2
        RecordResult "policies-compliant" "failed" "Non-skipped policies failed to become compliant within the remaining step budget of ${applyWaitTimeout}s${complianceSkipNote}" "$(( $(date +%s) - complianceStart ))"
        # Diagnostics are request-bounded so a failed wait still leaves the
        # step budget time for the EXIT trap to write the JUnit report.
        oc get policies -n policies --request-timeout=30s --ignore-not-found | FilterSkippedPolicies
        oc get policies -n policies --request-timeout=30s --ignore-not-found -o yaml
        oc describe policies -n policies --request-timeout=30s
        exit 1
      fi
    else
      : "All policies are in the skip list: no policies to wait for"
      complianceAllSkipped=true
    fi
  else
    : "No policies to skip: waiting for ALL policies to become Compliant…"
    typeset -i remainingAll=0
    remainingAll=$(( stepDeadline - $(date +%s) - reportReserveSeconds ))
    if (( remainingAll <= 0 )); then
      printf '[%s] ERROR: no time left in the step budget for another compliance pass\n' "$(date -u +%FT%TZ)" >&2
      RecordResult "policies-compliant" "failed" "Compliance wait stopped after $(( ($(date +%s) - complianceStart) / 60 )) minutes: the step time budget was exhausted before the policy set stabilized${missingExpectedNote}${complianceSkipNote}" "$(( $(date +%s) - complianceStart ))"
      exit 1
    fi
    typeset -i allWaitTimeout="${remainingAll}"
    if (( allWaitTimeout > 2400 )); then
      allWaitTimeout=2400
    fi
    if ! oc wait policies --all -n policies \
      --for jsonpath='{.status.compliant}'=Compliant \
      --request-timeout=60s \
      --timeout=${allWaitTimeout}s; then
      printf '%s\n' "Policies failed to become compliant:" >&2
      RecordResult "policies-compliant" "failed" "Policies failed to become compliant within the remaining step budget of ${allWaitTimeout}s" "$(( $(date +%s) - complianceStart ))"
      # Diagnostics are request-bounded so a failed wait still leaves the
      # step budget time for the EXIT trap to write the JUnit report.
      oc get policies -n policies --request-timeout=30s --ignore-not-found
      oc get policies -n policies --request-timeout=30s --ignore-not-found -o yaml
      oc describe policies -n policies --request-timeout=30s
      exit 1
    fi
  fi

  typeset -i _remainingBeforeCount=0
  _remainingBeforeCount=$(( stepDeadline - $(date +%s) - reportReserveSeconds ))
  if (( _remainingBeforeCount <= 0 )); then
    printf '[%s] ERROR: no time left in the step budget for another compliance pass\n' "$(date -u +%FT%TZ)" >&2
    RecordResult "policies-compliant" "failed" "Compliance wait stopped after $(( ($(date +%s) - complianceStart) / 60 )) minutes: the step time budget was exhausted before the policy set stabilized${missingExpectedNote}${complianceSkipNote}" "$(( $(date +%s) - complianceStart ))"
    exit 1
  fi
  # Count after the pass.  A failed query is not a stable count: fail the
  # row, so a broken API cannot record a pass for a policy set that was
  # never observed.
  typeset policyCountOut=""
  typeset -i countRc=0
  policyCountOut="$(PolicyCount)" || countRc=$?
  if (( countRc != 0 )) || [[ -z "${policyCountOut}" ]]; then
    printf '[%s] ERROR: failed to count policies in namespace "policies" (rc=%d)\n' \
      "$(date -u +%FT%TZ)" "${countRc}" >&2
    RecordResult "policies-compliant" "failed" "Failed to count policies in namespace policies (rc=${countRc}); the policy set state is unknown${complianceSkipNote}" "$(( $(date +%s) - complianceStart ))"
    exit 1
  fi
  policyCount="${policyCountOut}"
  : "Compliance pass complete: ${policyCount} policies in the set"

  # A pass is the final one only when it ran against a set of the same size
  # and that set then stopped changing across the spaced polls.  Either
  # signal alone is not completion: a growing set means the pass never
  # covered the policies that appeared, and an equal count over one pass can
  # be a set that stalled below its final size.
  if (( policyCount != prevCount )); then
    : "Policy set changed during the pass (${prevCount} -> ${policyCount} policies); re-running the compliance wait"
    continue
  fi
  typeset -i _remainingBeforeStable=0
  _remainingBeforeStable=$(( stepDeadline - $(date +%s) - reportReserveSeconds ))
  if (( _remainingBeforeStable <= 0 )); then
    printf '[%s] ERROR: no time left in the step budget for another compliance pass\n' "$(date -u +%FT%TZ)" >&2
    RecordResult "policies-compliant" "failed" "Compliance wait stopped after $(( ($(date +%s) - complianceStart) / 60 )) minutes: the step time budget was exhausted before the policy set stabilized${missingExpectedNote}${complianceSkipNote}" "$(( $(date +%s) - complianceStart ))"
    exit 1
  fi
  typeset -i passStableRc=0
  ReadStablePolicySet "after the compliance pass" || passStableRc=$?
  if (( passStableRc != 0 )); then
    RecordResult "policies-compliant" "failed" "Could not observe a stable policy set after the compliance pass (rc=${passStableRc}): the set may still be growing, so compliance cannot be accepted${complianceSkipNote}" "$(( $(date +%s) - complianceStart ))"
    exit 1
  fi
  if [[ "${complianceStableSet}" != "${prevSet}" ]] || (( complianceStableCount != prevCount )); then
    : "Policy set changed while proving stability (${prevCount} -> ${complianceStableCount} policies, or the names differ from the set the pass covered); re-running the compliance wait"
    policyCount="${complianceStableCount}"
    continue
  fi
  policyCount="${complianceStableCount}"
  # The membership the coverage check uses was read before the pass, so a
  # PolicySet applied during the pass is not in it: its policies could stay
  # absent through the stability window and the row would be accepted with them
  # missing.  Re-read the membership, and wait again when it changed.
  typeset refreshedPolicies=''
  if ! refreshedPolicies="$(ExpectedPolicyNamesRetry "after the compliance pass")"; then
    RecordResult "policies-compliant" "failed" "Could not re-read PolicySet membership after the compliance pass; the pass may have run against an older bundle${complianceSkipNote}" "$(( $(date +%s) - complianceStart ))"
    exit 1
  fi
  if [[ "${refreshedPolicies}" != "${expectedPolicies}" ]]; then
    : "PolicySet membership changed during the pass; re-running the compliance wait"
    continue
  fi

  # Recheck compliance on the final snapshot: the wait above only proves the
  # state at the time it ran, so a policy deleted and recreated under the
  # same name (same name set, new object) could otherwise reuse the pass's
  # evidence while being noncompliant now.  The recheck is a bounded wait
  # over the stable set itself; a failure re-runs the compliance wait.
  typeset -a recheckPoliciesArr=()
  typeset _recheckFilterTmp="$(mktemp)"
  set +e
  printf '%s\n' "${complianceStableSet}" | sed 's|^|policy/|' | FilterSkippedPolicies > "${_recheckFilterTmp}"
  typeset -a _recheckPipeStatus=("${PIPESTATUS[@]}")
  set -e
  if (( _recheckPipeStatus[0] != 0 || _recheckPipeStatus[1] != 0 || _recheckPipeStatus[2] != 0 )); then
    printf '[%s] ERROR: failed to filter policy list for the recheck wait (rc=%s)\n' "$(date -u +%FT%TZ)" "${_recheckPipeStatus[*]}" >&2
    RecordResult "policies-compliant" "failed" "Failed to build the filtered policy list for the recheck wait: the filter pipeline failed (rc=${_recheckPipeStatus[*]})${complianceSkipNote}" "$(( $(date +%s) - complianceStart ))"
    rm -f "${_recheckFilterTmp}"
    exit 1
  fi
  mapfile -t recheckPoliciesArr < "${_recheckFilterTmp}"
  rm -f "${_recheckFilterTmp}"
  if (( ${#recheckPoliciesArr[@]} > 0 )); then
    typeset -i _recheckRemaining=0
    _recheckRemaining=$(( stepDeadline - $(date +%s) - reportReserveSeconds ))
    if (( _recheckRemaining <= 0 )); then
      printf '[%s] ERROR: no time left in the step budget for another compliance pass\n' "$(date -u +%FT%TZ)" >&2
      RecordResult "policies-compliant" "failed" "Compliance wait stopped after $(( ($(date +%s) - complianceStart) / 60 )) minutes: the step time budget was exhausted before the policy set stabilized${missingExpectedNote}${complianceSkipNote}" "$(( $(date +%s) - complianceStart ))"
      exit 1
    fi
    typeset -i _recheckTimeout="${_recheckRemaining}"
    if (( _recheckTimeout > 300 )); then
      _recheckTimeout=300
    fi
    if ! oc wait -n policies \
      --for jsonpath='{.status.compliant}'=Compliant \
      --request-timeout=60s \
      --timeout=${_recheckTimeout}s "${recheckPoliciesArr[@]}"; then
      : "The final snapshot is not compliant; re-running the compliance wait"
      policyCount="${complianceStableCount}"
      continue
    fi
  fi
  # The gate is complete only when the set is stable, covers the names the
  # pass covered, is compliant on the final snapshot, and carries every
  # policy the applied PolicySets list.  A failed comparison must not read
  # as complete coverage: only a successful comparison with an empty result
  # may let the row pass.
  # Both openshift-plus PolicySet objects must exist regardless of what the
  # membership read returned: policies can be applied before the PolicySets
  # are created, and a membership built from a partial PolicySet list would
  # otherwise pass the row without full bundle coverage.
  # Acceptance check uses a single PolicySets snapshot for both presence
  # and membership, so the two values cannot come from different API
  # responses.
  typeset policySetsJson=''
  typeset -i policySetsFetchRc=0
  policySetsJson="$(FetchPolicySetsJson "for the acceptance check")" || policySetsFetchRc=$?
  if (( policySetsFetchRc != 0 )); then
    RecordResult "policies-compliant" "failed" "Could not read the PolicySet objects to verify the openshift-plus bundle membership${complianceSkipNote}" "$(( $(date +%s) - complianceStart ))"
    exit 1
  fi
  typeset -i requiredSetsRc=0
  typeset missingRequiredSets=''
  missingRequiredSets="$(RequiredPolicySetsMissing "${policySetsJson}")" || requiredSetsRc=$?
  if (( requiredSetsRc == 2 )); then
    RecordResult "policies-compliant" "failed" "Could not read the PolicySet objects to verify the openshift-plus bundle membership${complianceSkipNote}" "$(( $(date +%s) - complianceStart ))"
    exit 1
  fi
  if [[ -n "${missingRequiredSets}" ]]; then
    : "openshift-plus PolicySet objects still absent (${missingRequiredSets}); re-running the compliance wait"
    missingExpectedNote="; the set stayed stable without the openshift-plus PolicySet objects: ${missingRequiredSets}"
    policyCount="${complianceStableCount}"
    continue
  fi
  typeset acceptanceExpectedPolicies=''
  typeset -i acceptanceExpectedRc=0
  acceptanceExpectedPolicies="$(ExpectedPolicyNames "${policySetsJson}")" || acceptanceExpectedRc=$?
  if (( acceptanceExpectedRc != 0 )); then
    RecordResult "policies-compliant" "failed" "Could not read PolicySet membership for the acceptance check; the stable set cannot be compared against the applied PolicySets${complianceSkipNote}" "$(( $(date +%s) - complianceStart ))"
    exit 1
  fi
  typeset missingPolicies=''
  typeset -i missingRc=0
  missingPolicies="$(MissingExpectedPolicies "${acceptanceExpectedPolicies}" "${complianceStableSet}")" || missingRc=$?
  if (( missingRc == 2 )); then
    RecordResult "policies-compliant" "failed" "The PolicySet membership comparison failed; only a successful comparison with no missing policies may pass${complianceSkipNote}" "$(( $(date +%s) - complianceStart ))"
    exit 1
  fi
  if [[ -n "${missingPolicies}" ]]; then
    : "Policy set stable at ${complianceStableCount} policies but incomplete: $(printf '%s\n' "${missingPolicies}" | wc -l) expected polic(ies) absent ($(printf '%s' "${missingPolicies}" | tr '\n' ' ')); re-running the compliance wait"
    missingExpectedNote="; the set stayed stable at ${complianceStableCount} policies without $(printf '%s\n' "${missingPolicies}" | wc -l) expected polic(ies): $(printf '%s' "${missingPolicies}" | tr '\n' ' ')"
    policyCount="${complianceStableCount}"
    continue
  fi
  if [[ -n "${acceptanceExpectedPolicies}" ]]; then
    complianceStabilityNote="${policyCount} policies, same name set as the compliance pass, expected PolicySet membership covered, unchanged across ${compliancePollTarget} consecutive ${compliancePollIntervalSeconds}s polls"
  else
    # The read succeeded and listed no policies.  The required-PolicySet
    # existence was already verified above (both objects exist), so an empty
    # membership means the PolicySets exist but list nothing: a generation
    # gap that cannot be accepted, kept apart from the explicit policy skip
    # list.
    RecordResult "policies-compliant" "failed" "The openshift-plus PolicySets exist but list no policies; the bundle membership cannot be verified${complianceSkipNote}" "$(( $(date +%s) - complianceStart ))"
    exit 1
  fi
  break
done

if [[ "${complianceAllSkipped}" == "true" ]]; then
  RecordResult "policies-compliant" "skipped" "All policies are in the skip list: ${skipPoliciesArr[*]}" "$(( $(date +%s) - complianceStart ))"
else
  : "Policy set complete: ${complianceStabilityNote}${complianceSkipNote}"
  RecordResult "policies-compliant" "passed" "${complianceStabilityNote}${complianceSkipNote}" "$(( $(date +%s) - complianceStart ))"
fi

true
