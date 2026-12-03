#!/bin/bash
set -euxo pipefail; shopt -s inherit_errexit

# Restrictive default permissions: the credential file this step writes is
# owner-only.
umask 077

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
    if [[ -s "${ARTIFACT_DIR}/${mergedJunitFilePerRun}" ]]; then
        if (( postProcessRc == 0 )) || [[ ! -f "${junitFile}" ]] || [[ "${ARTIFACT_DIR}/${mergedJunitFilePerRun}" -nt "${junitFile}" ]]; then
            if cp "${ARTIFACT_DIR}/${mergedJunitFilePerRun}" "${SHARED_DIR}/${mergedJunitFile}"; then
                rm -f "${SHARED_DIR}/${mergedJunitFilePerRun}" || true
                return 0
            fi
            # The stable copy failed: keep the per-run report in SHARED_DIR so
            # this run's result survives beside any stale stable report.
            echo "WARNING: failed to copy the merged JUnit report to SHARED_DIR; keeping the per-run report" >&2
        fi
        fi
    fi
    if [[ -f "${junitFile}" ]]; then
        cp "${junitFile}" "${SHARED_DIR}/" || echo "WARNING: Failed to copy JUnit report to SHARED_DIR" >&2
        rm -f "${SHARED_DIR}/${mergedJunitFile}" || true
        return 0
    fi
    rm -f "${SHARED_DIR}/${mergedJunitFile}" || true
    echo "WARNING: no JUnit report from this invocation to publish to SHARED_DIR" >&2
}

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

################################################################################
# Test Overview
################################################################################
# This script deploys a sample OPP application and validates the integration
# with OPP bundle components (Quay, ACS).
#
# Test Cases:
#   1. Deploy OPP Application
#      - Deploys httpd-example application via deploy.sh
#      - Waits for deployment availability (implicitly waits for build)
#      - Verifies deployment is running successfully
#      - If ANY step fails, test fails and subsequent cases are skipped
#
#   2. Test ACS Integration
#      - Queries ACS API for httpd-example image
#      - Validates image appears in ACS with CVE scanning results
#      - Only runs if Case 1 passes
#
# Test Reporting:
#   - Results are recorded in JUnit XML format
#   - JUnit XML is generated on exit (via trap) regardless of test results
#   - The script exits 1 when any test case fails, 0 otherwise; per-case
#     results are visible in the Prow UI via JUnit reporting.  The step is
#     configured with best_effort: true, so a non-zero exit does not block
#     subsequent Prow test steps from running.
################################################################################

typeset _scriptDir; _scriptDir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# cd to writable directory
cd /tmp/ || { echo "ERROR: Cannot cd to /tmp" >&2; exit 1; }

# --- JUnit carrier ---------------------------------------------------
# Artifact directory the raw report is written to; CI-operator sets it.
ARTIFACT_DIR="${ARTIFACT_DIR:=/tmp/artifacts}"
mkdir -p "${ARTIFACT_DIR}"
# Raw suite name and file name carry the step identity; ExitTrap
# post-processing renames the suite and merges this file into
# junit--interop-acm-security-scan-ctr-img-acs-app-deployment.xml.
typeset _junitRawSuffix=''
_junitRawSuffix="$(basename "$(mktemp -u /tmp/junit-acs-app-deployment.XXXXXX)")"
typeset junitFile="${ARTIFACT_DIR}/junit_interop-acm-security-scan-ctr-img-acs-app-deployment-${_junitRawSuffix}.xml"
# Report name the post-processing helper merges into and writes to the
# SHARED_DIR root; the EXIT-trap fallback copy looks for it there.
typeset mergedJunitFile='junit--interop-acm-security-scan-ctr-img-acs-app-deployment.xml'
typeset mergedJunitFilePerRun="${mergedJunitFile%.xml}-${_junitRawSuffix}.xml"
# Post-processing result for this invocation; _propagate_junit prefers the
# merged report only when this is zero.
typeset -i postProcessRc=0

# Define all test cases with initial "skipped" status
typeset -A testStatus
typeset -A testDuration
typeset -A testFailureMsg

# All test cases that should appear in JUnit XML
typeset -a allTestCasesArr=(
    "deploy-opp-application"
    "test-acs-integration"
)

# Initialize all tests as failed (will be updated to passed if they succeed)
typeset test=""
for test in "${allTestCasesArr[@]}"; do
    testStatus["${test}"]="failed"
    testDuration["${test}"]=0
    testFailureMsg["${test}"]="Test did not run"
done

typeset -i startTime=0
startTime=$(date +%s)

# The ACS case records its own failure detail: the top-level caller cannot see
# which precondition failed, so RunTestCase2 leaves the reason here and the
# caller records the row with it.
typeset -g acsFailureMsg='ACS integration test failed'

# Function to record test result
function RecordTestResult () {
    typeset testName="${1:-}"; (($#)) && shift
    typeset status="${1:-}"; (($#)) && shift
    typeset failureMessage="${1:-}"; (($#)) && shift
    typeset duration="${1:-0}"; (($#)) && shift

    testStatus["${testName}"]="${status}"
    testDuration["${testName}"]="${duration}"
    testFailureMsg["${testName}"]="${failureMessage}"
    true
}

# Function to generate JUnit XML
function GenerateJunitXml () {
    typeset -i totalDuration=0
    totalDuration=$(( $(date +%s) - startTime ))

    # Count test results
    typeset -i totalTests=${#allTestCasesArr[@]}
    typeset -i failedTests=0
    typeset -i skippedTests=0
    typeset test=""

    for test in "${allTestCasesArr[@]}"; do
        if [ "${testStatus[${test}]}" = "failed" ]; then
            failedTests=$((failedTests + 1))
        elif [ "${testStatus[${test}]}" = "skipped" ]; then
            skippedTests=$((skippedTests + 1))
        fi
    done

    : "Generating JUnit XML Report"
    : "Total Tests: ${totalTests}"
    : "Failed Tests: ${failedTests}"
    : "Skipped Tests: ${skippedTests}"
    : "Passed Tests: $((totalTests - failedTests - skippedTests))"
    : "Duration: ${totalDuration}s"

    cat > "${junitFile}" << EOF
<?xml version="1.0" encoding="UTF-8"?>
<testsuites>
  <testsuite name="interop-acm-security-scan-ctr-img-acs-app-deployment" tests="${totalTests}" failures="${failedTests}" errors="0" skipped="${skippedTests}" time="${totalDuration}">
EOF

    # Generate XML for each test case
    for test in "${allTestCasesArr[@]}"; do
        typeset status="${testStatus[${test}]}"
        typeset duration="${testDuration[${test}]}"
        typeset failureMsg="${testFailureMsg[${test}]}"

        if [ "${status}" = "failed" ]; then
            typeset escapedMsg=""
            escapedMsg=$(printf '%s\n' "${failureMsg}" | sed 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g; s/"/\&quot;/g')
            echo "    <testcase name=\"${test}\" classname=\"interop-acm-security-scan-ctr-img-acs-app-deployment\" time=\"${duration}\"><failure message=\"${escapedMsg}\"/></testcase>" >> "${junitFile}"
        elif [ "${status}" = "skipped" ]; then
            typeset escapedMsg=""
            escapedMsg=$(printf '%s\n' "${failureMsg}" | sed 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g; s/"/\&quot;/g')
            echo "    <testcase name=\"${test}\" classname=\"interop-acm-security-scan-ctr-img-acs-app-deployment\" time=\"${duration}\"><skipped message=\"${escapedMsg}\"/></testcase>" >> "${junitFile}"
        else
            echo "    <testcase name=\"${test}\" classname=\"interop-acm-security-scan-ctr-img-acs-app-deployment\" time=\"${duration}\"/>" >> "${junitFile}"
        fi
    done

    cat >> "${junitFile}" << EOF
  </testsuite>
</testsuites>
EOF

    : "JUnit XML generated at: ${junitFile}"
    cat "${junitFile}"
    true
}

################################################################################
# Test Case 1: Deploy OPP Application and Wait for Build/Deployment
################################################################################
function RunTestCase1 () {
    : "====== Test Case 1: Deploy OPP Application ======"
    # Raised to the caller so the deploy row names the failure it recorded.
    typeset -g case1FailureMsg=''

    # Download jq and verify it against the pinned SHA-256 before it is
    # executed: the ACS credential flow depends on this binary, and an
    # intercepted or corrupted download (for example an HTML error page)
    # must fail here instead of misbehaving inside the secret handling.
    typeset -r jqSha256='af986793a515d500ab2d35f8d2aecd656e764504b789b66d7e1a0b727a124c44'
    curl -fsSL https://github.com/stedolan/jq/releases/download/jq-1.6/jq-linux64 -o /tmp/jq || return 1
    if [[ "$(sha256sum /tmp/jq | cut -d' ' -f1)" != "${jqSha256}" ]]; then
        echo "ERROR: jq download failed checksum verification" >&2
        return 1
    fi
    chmod +x /tmp/jq || return 1

    # A fresh checkout on every run: a leftover clone from an earlier attempt
    # in the same pod makes `git clone` fail before the deployment is retried
    # (the test-suite README requires every ote.sh to be safe to re-run), so
    # the clone goes into a unique temporary directory that the EXIT trap
    # removes.
    typeset -g policyCollectionDir=''
    policyCollectionDir="$(mktemp -d /tmp/policy-collection.XXXXXX)"
    git clone --depth 1 https://github.com/stolostron/policy-collection.git "${policyCollectionDir}" || return 1
    cd "${policyCollectionDir}/deploy/" || return 1
    echo 'y' | ./deploy.sh -p httpd-example -n policies -u https://github.com/gparvin/grc-demo.git -a e2e-opp || return 1

    # Wait for the e2e-opp namespace the policy deployment creates
    # (Best Practices: `oc wait --for=create` instead of a fixed sleep;
    # plain condition waits fail fast on NotFound).
    oc wait namespace/e2e-opp --for=create --timeout=5m || return 1

    # The policies create the BuildConfig and the Deployment after the
    # namespace: await their creation before using them.  Without this,
    # `oc start-build` has no BuildConfig to start, and the condition wait
    # below fails fast on a Deployment that does not exist yet (same Best
    # Practice as the namespace wait above).
    oc wait buildconfig/httpd-example -n e2e-opp --for=create --timeout=10m || return 1
    oc wait deployment/httpd-example -n e2e-opp --for=create --timeout=10m || return 1

    # RunTestCase1 executes under an if condition, so errexit is suspended
    # here: every failure must return explicitly.
    oc label managedcluster local-cluster oppapps=httpd-example --overwrite || return 1

    # Check initial status
    oc get policies -n policies | sed -n '/example/p'
    oc get build -n e2e-opp || true
    oc get po -n e2e-opp || true
    oc get deployment -n e2e-opp || true

    # Trigger a build when there is none to reuse: a rerun finds the previous
    # run's build, and a Failed, Cancelled or Errored build must be replaced
    # (waiting on it would only burn the deployment timeout), while a Complete
    # or in-flight build can be monitored as-is.
    typeset latestBuildName=""
    typeset latestBuildPhase=""
    latestBuildName=$(oc get builds -n e2e-opp --sort-by=.metadata.creationTimestamp -o jsonpath='{.items[-1].metadata.name}' || echo "")
    if [ -n "${latestBuildName}" ]; then
        latestBuildPhase=$(oc get build "${latestBuildName}" -n e2e-opp -o jsonpath='{.status.phase}' || echo "")
    fi
    case "${latestBuildPhase}" in
      Complete|New|Pending|Running)
        : "Reusing build ${latestBuildName} (phase: ${latestBuildPhase})"
        ;;
      *)
        latestBuildName=$(oc start-build httpd-example -n e2e-opp -o name | cut -d'/' -f2) || return 1
        ;;
    esac
    : "Monitoring build: ${latestBuildName}"

    if [[ -n "${latestBuildName}" ]]; then
        if ! oc wait --for=jsonpath='{.status.phase}'=Complete build/${latestBuildName} -n e2e-opp --timeout=10m; then
            printf '%s\n' "ERROR: Build ${latestBuildName} in namespace e2e-opp did not complete" >&2
            case1FailureMsg="Build ${latestBuildName} in namespace e2e-opp did not complete"
            return 1
        fi
    fi

    # Wait for deployment (which implicitly waits for build to complete)
    : "Waiting for deployment to be available (timeout: 10m)..."
    if ! oc wait --for=condition=Available deployment/httpd-example -n e2e-opp --timeout=10m; then
        printf '%s\n' "ERROR: Deployment did not become available" >&2

        # Collect diagnostics to understand why deployment failed
        : "=== Build Status ==="
        typeset latestBuild=""
        latestBuild=$(oc get builds -n e2e-opp --sort-by=.metadata.creationTimestamp -o jsonpath='{.items[-1].metadata.name}' || echo "")
        if [ -n "${latestBuild}" ]; then
            typeset buildStatus=""
            buildStatus=$(oc get build "${latestBuild}" -n e2e-opp -o jsonpath='{.status.phase}' || echo "Unknown")
            : "Latest build: ${latestBuild}"
            : "Build status: ${buildStatus}"

            if [ "${buildStatus}" != "Complete" ]; then
                : "=== Build Details ==="
                oc get build "${latestBuild}" -n e2e-opp -o yaml --ignore-not-found || true
                oc describe build "${latestBuild}" -n e2e-opp || true
                (oc get buildconfig httpd-example -n e2e-opp -o json --ignore-not-found | python3 -c "
import sys,json
bc=json.load(sys.stdin)
for t in bc.get('spec',{}).get('triggers',[]):
    for k in ('secret','secretReference'):
        t.pop(k,None)
        if 'generic' in t: t['generic'].pop(k,None)
        if 'github' in t: t['github'].pop(k,None)
json.dump(bc,sys.stdout,indent=2)
" ) || true
                (oc describe buildconfig httpd-example -n e2e-opp | sed -E 's#(/webhooks/)[^/[:space:]]+#\1REDACTED#g') || true
            fi
        fi

        : "=== Events ==="
        oc get event -n e2e-opp || true

        : "=== Deployment Status ==="
        oc get deployment -n e2e-opp || true
        oc get deployment httpd-example -n e2e-opp -o yaml --ignore-not-found || true
        oc describe deployment httpd-example -n e2e-opp || true

        : "=== Pod Status ==="
        oc get po -n e2e-opp || true

        : "=== ImageStream Status ==="
        oc get is -n e2e-opp httpd-example -o yaml --ignore-not-found | awk '/status:/{n=11} n>0{print; n--}'

        : "=== Quay Integration Status ==="
        oc get quayintegration quay -o yaml || true
        oc get cm -n openshift-config opp-ingres-ca -o yaml || true
        oc get secret -n policies quay-integration --no-headers || true

        : "=== Quay Bridge Operator Logs ==="
        typeset operatorPod=""
        operatorPod=$(oc get pod -n openshift-operators -l name=quay-bridge-operator -o jsonpath='{.items[0].metadata.name}' || echo "")
        [ -n "${operatorPod}" ] && oc logs -n openshift-operators "${operatorPod}" -c manager --tail=100 || true

        return 1
    fi

    : "Deployment is available"

    # Wait for the rollout to finish before reading the deployment.  The
    # Available wait above is satisfied by the previous ReplicaSet, so an
    # Available deployment can still be mid-rollout; reading the image
    # reference first and the running digest later would compare a pre-rollout
    # reference against a post-rollout digest and fail a healthy deployment.
    # A rollout that did not finish is a deployment failure, not a detail to
    # record: continuing would report a completed deployment whose own rollout
    # check failed.
    typeset -i rolloutRc=0
    oc rollout status deployment/httpd-example -n e2e-opp --timeout=10m 1>/dev/null || rolloutRc=$?
    if (( rolloutRc != 0 )); then
        case1FailureMsg="Deployment e2e-opp/httpd-example did not complete its rollout (oc rollout status exited ${rolloutRc})"
        printf '%s\n' "ERROR: ${case1FailureMsg}" >&2
        return 1
    fi

    # Capture the exact image reference the deployment runs, the application
    # container's identity and the pod selector in one read, taken after the
    # rollout completed, so all three belong to the same finished revision: a
    # digest that moves from build A to build B during the rollout cannot be
    # paired with a pre-rollout reference any more.  The reference anchors the
    # ACS query in Test Case 2 on this deployment's image and not any other
    # image with a similar name.
    #
    # The digest the running container actually pulled is what the ACS match
    # anchors on: a tag can be reused by a later build while ACS still holds
    # the older build's record under that tag, and the deployment spec alone
    # carries the reference that was requested, not the build that is running.
    # The selector comes from matchLabels, so it matches the pods of every
    # ReplicaSet of the deployment; the digest is required to be single instead
    # of taking the first digest listed.
    #
    # The values are read as JSON and rendered here: JSONPath has no
    # `$k, $v :=` form, and an oc call that cannot parse its own output would
    # leave the selector empty and silently skip the digest read.  The
    # application container's name is read in the same call, because the digest
    # has to come from that container: an injected sidecar runs a different
    # image, and reading every container status would make a single-digest
    # deployment report two.
    typeset -g deployedImage=''
    typeset -g deployedImageDigest=''
    typeset -g deployedDigestNote=''
    typeset podSelector=''
    typeset appContainer=''
    typeset deploymentFacts=''
    deploymentFacts="$(oc get deployment httpd-example -n e2e-opp -o json | python3 -c "
import json, sys

try:
    spec = json.load(sys.stdin).get('spec') or {}
    containers = ((spec.get('template') or {}).get('spec') or {}).get('containers') or []
    labels = (spec.get('selector') or {}).get('matchLabels') or {}
except Exception:
    sys.exit(1)
if not labels or not containers:
    sys.exit(1)
sys.stdout.write('%s\t%s\t%s' % ((containers[0].get('image') or ''),
                                 (containers[0].get('name') or ''),
                                 ','.join('%s=%s' % (k, labels[k]) for k in sorted(labels))))
")" || deploymentFacts=''
    if [[ -n "${deploymentFacts}" ]]; then
        IFS=$'\t' read -r deployedImage appContainer podSelector <<< "${deploymentFacts}"
    fi
    typeset digestList=''
    typeset -i digestCount=0
    if [[ -z "${podSelector}" ]]; then
        deployedDigestNote="the pod selector could not be read"
    else
        # Terminating pods are left out of the digest snapshot: Kubernetes
        # removes them from the Deployment replica counts before they exit, so
        # a pod that still reports Running with the previous build's digest
        # would otherwise make the snapshot ambiguous and fail the digest read
        # of a rollout that did complete.
        digestList="$(oc get pods -n e2e-opp -l "${podSelector}" -o json | python3 -c "
import json, re, sys

application = sys.argv[1] if len(sys.argv) > 1 else ''
try:
    items = (json.load(sys.stdin).get('items') or [])
except Exception:
    sys.exit(1)
digests = set()
for pod in items:
    if (pod.get('metadata') or {}).get('deletionTimestamp'):
        continue
    status = pod.get('status') or {}
    if status.get('phase') != 'Running':
        continue
    for containerStatus in status.get('containerStatuses') or []:
        if application and containerStatus.get('name') != application:
            continue
        match = re.search(r'sha256:[0-9a-f]{64}', containerStatus.get('imageID') or '')
        if match:
            digests.add(match.group(0))
sys.stdout.write('\n'.join(sorted(digests)))
" "${appContainer}")" || digestList=''
        digestCount=$(printf '%s\n' "${digestList}" | sed '/^$/d' | wc -l)
        if (( digestCount == 1 )); then
            deployedImageDigest="${digestList}"
        elif (( digestCount > 1 )); then
            deployedDigestNote="the running pods report ${digestCount} different image digests (${digestList//$'\n'/ })"
        else
            deployedDigestNote="no running pod reports an image digest"
        fi
    fi

    # Verify build to deployment correspondence: the rollout can pass for
    # the previous build while the selected build completes, so the running
    # digest must equal the selected build output digest. On mismatch, wait
    # briefly for the deployment to roll to the selected digest.
    if [[ -n "${latestBuildName:-}" && -n "${deployedImageDigest}" ]]; then
        typeset selectedBuildDigest=""
        selectedBuildDigest="$(oc get build "${latestBuildName}" -n e2e-opp -o jsonpath='{.status.output.to.imageDigest}' || echo "")"
        if [[ -z "${selectedBuildDigest}" ]]; then
            selectedBuildDigest="$(oc get build "${latestBuildName}" -n e2e-opp -o jsonpath='{.status.output.imageDigest}' || echo "")"
        fi
        if [[ "${selectedBuildDigest}" == *"sha256:"* && "${selectedBuildDigest}" != sha256:* ]]; then
            selectedBuildDigest="$(printf '%s' "${selectedBuildDigest}" | grep -o 'sha256:[0-9a-f]\{64\}' || echo "${selectedBuildDigest}")"
        fi
        if [[ -n "${selectedBuildDigest}" && "${deployedImageDigest}" != "${selectedBuildDigest}" ]]; then
            : "Selected build ${latestBuildName} output digest ${selectedBuildDigest} does not match running digest ${deployedImageDigest}; waiting for deployment to roll to selected build"
            typeset -i buildToDeployWaitSeconds=120
            typeset -i buildToDeployDeadline=$(( $(date +%s) + buildToDeployWaitSeconds ))
            while (( $(date +%s) < buildToDeployDeadline )); do
                typeset -i _buildToDeployRemaining=$(( buildToDeployDeadline - $(date +%s) ))
                if (( _buildToDeployRemaining <= 0 )); then
                    break
                fi
                typeset -i _buildToDeploySleep=5
                (( _buildToDeploySleep > _buildToDeployRemaining )) && _buildToDeploySleep="${_buildToDeployRemaining}"
                sleep "${_buildToDeploySleep}"
                _buildToDeployRemaining=$(( buildToDeployDeadline - $(date +%s) ))
                if (( _buildToDeployRemaining <= 0 )); then
                    break
                fi
                typeset -i _buildToDeployRequestTimeout=60
                (( _buildToDeployRequestTimeout > _buildToDeployRemaining )) && _buildToDeployRequestTimeout="${_buildToDeployRemaining}"
                typeset retryOut=""
                typeset retryImageRef=""
                # The digest and the image reference come from this one pods
                # snapshot, so the pair cannot mix two deployment revisions.
                retryOut="$(oc get pods -n e2e-opp -l "${podSelector}" --request-timeout="${_buildToDeployRequestTimeout}s" -o json | python3 -c "
import json, re, sys
application = sys.argv[1] if len(sys.argv) > 1 else ''
try:
    items = (json.load(sys.stdin).get('items') or [])
except Exception:
    sys.exit(1)
digests = set()
images = set()
for pod in items:
    if (pod.get('metadata') or {}).get('deletionTimestamp'):
        continue
    status = pod.get('status') or {}
    if status.get('phase') != 'Running':
        continue
    for containerStatus in status.get('containerStatuses') or []:
        if application and containerStatus.get('name') != application:
            continue
        match = re.search(r'sha256:[0-9a-f]{64}', containerStatus.get('imageID') or '')
        if match:
            digests.add(match.group(0))
            images.add(containerStatus.get('image') or '')
image = next(iter(images)) if len(images) == 1 else ''
sys.stdout.write('\n'.join(sorted(digests)))
sys.stdout.write('\n@@REF@@\n')
sys.stdout.write(image)
" "${appContainer}")" || retryOut=""
                retryDigestList="$(printf '%s\n' "${retryOut%%@@REF@@*}" | sed '/^$/d')"
                retryImageRef="$(printf '%s\n' "${retryOut##*@@REF@@}" | sed '/^$/d')"
                if (( $(date +%s) >= buildToDeployDeadline )); then
                    break
                fi
                typeset -i retryDigestCount=0
                retryDigestCount=$(printf '%s\n' "${retryDigestList}" | sed '/^$/d' | wc -l)
                if (( retryDigestCount == 1 )); then
                    if (( $(date +%s) >= buildToDeployDeadline )); then
                        break
                    fi
                    deployedImageDigest="${retryDigestList}"
                    if [[ "${deployedImageDigest}" == "${selectedBuildDigest}" ]]; then
                        break
                    fi
                fi
            done
            if [[ "${deployedImageDigest}" == "${selectedBuildDigest}" ]]; then
                if [[ -z "${retryImageRef}" ]]; then
                    case1FailureMsg="Could not read a consistent image reference for the pods running build ${latestBuildName} digest ${selectedBuildDigest}"
                    printf '%s\n' "ERROR: ${case1FailureMsg}" >&2
                    return 1
                fi
                deployedImage="${retryImageRef}"
                typeset -i _retryRolloutRc=0
                oc rollout status deployment/httpd-example -n e2e-opp --timeout=60s 1>/dev/null || _retryRolloutRc=$?
                if (( _retryRolloutRc != 0 )); then
                    case1FailureMsg="Deployment e2e-opp/httpd-example did not complete its rollout after rolling to build ${latestBuildName} digest ${selectedBuildDigest} within 60s (oc rollout status exited ${_retryRolloutRc})"
                    printf '%s\n' "ERROR: ${case1FailureMsg}" >&2
                    return 1
                fi
            fi
            if [[ "${deployedImageDigest}" != "${selectedBuildDigest}" ]]; then
                case1FailureMsg="Deployment e2e-opp/httpd-example still runs digest ${deployedImageDigest} but selected build ${latestBuildName} output digest is ${selectedBuildDigest}; the deployment did not roll to the selected build within ${buildToDeployWaitSeconds}s"
                printf '%s\n' "ERROR: ${case1FailureMsg}" >&2
                return 1
            fi
        fi
    fi

    # Collect final status
    oc get build,po,deployment -n e2e-opp || true
    oc get is -n e2e-opp httpd-example -o yaml --ignore-not-found | awk '/status:/{n=6} n>0{print; n--}'

    return 0
}

################################################################################
# List the ACS image records that match the deployed repository and digest
################################################################################
# StackRox caps one /v1/images answer at 1000 records, so a single unpaginated
# request silently truncates the listing and the deployed image is never seen in
# a registry that holds more than that.  The listing is walked with
# pagination.limit/pagination.offset instead, and the walk stops when a page
# comes back short (end of the listing) or when two records match (enough for
# the single-record guard in Test Case 2 to fail).  A server that ignores
# pagination.offset answers a full page forever, so the walk also stops at a
# page cap and reports that as a failed request.  The matching records are
# written as one JSON array; a failed request returns nonzero without output.
AcsListMatchingImages () {
    # The walk runs with xtrace disabled for its whole body: a full page
    # carries up to 1000 image records, and the pageJson assignment trace
    # plus every jq pipeline would print the entire page into the trace log
    # several times per attempt.  This function runs inside a
    # command-substitution subshell, so the caller's trace settings are
    # unaffected.  Page counts and errors are what the trace needs.
    set +x
    typeset host="${1}"; shift
    typeset passFile="${1}"; shift
    typeset filter="${1}"; shift
    typeset repo="${1}"; shift
    typeset depth="${1}"; shift
    typeset digest="${1}"; shift
    typeset -i deadline="${1}"; shift
    typeset -a tlsOpts=( "$@" )
    typeset -i pageLimit=1000
    typeset -i pageCap=100
    typeset -i page=0
    typeset -i offset=0
    typeset -i pageRecords=0
    typeset -i matchTotal=0
    typeset -i fetchRc=0
    typeset -i remaining=0
    typeset -i requestTimeout=0
    typeset -i connectTimeout=0
    typeset pageJson=''
    typeset pageMatches=''
    typeset matches='[]'
    # The walk is bounded by the listing, by a page cap and by the phase
    # deadline: every request is capped by the time the deadline has left,
    # so a slow or stalling server cannot spend more than the phase budget
    # inside one attempt.  The cap fails
    # closed: a bare break would end the loop silently and answer [] with
    # success for an image past the last page reviewed, so the capped walk
    # records a failed request that the caller retries and finally reports as
    # a failed test.  Without the cap a server that ignores pagination.offset
    # spins here until the step timeout.
    while :; do
        if (( page >= pageCap )); then
            fetchRc=1
            break
        fi
        remaining=$(( deadline - $(date +%s) ))
        if (( remaining <= 0 )); then
            fetchRc=3
            break
        fi
        requestTimeout=60
        connectTimeout=15
        (( remaining < requestTimeout )) && requestTimeout="${remaining}"
        (( remaining < connectTimeout )) && connectTimeout="${remaining}"
        offset=$(( page * pageLimit ))
        # Each page runs in a command-substitution subshell with xtrace
        # disabled and curl reads the password from a process-substitution
        # config, so the credential appears in neither the trace nor argv.
        pageJson="$(
            set +x
            curl -fsSL "${tlsOpts[@]}" --connect-timeout "${connectTimeout}" --max-time "${requestTimeout}" \
                --config <(printf 'user = "admin:%s"\n' "$(cat "${passFile}")") \
                "https://${host}/v1/images?pagination.limit=${pageLimit}&pagination.offset=${offset}"
        )" || { fetchRc=$?; break; }
        pageRecords=$(printf '%s' "${pageJson}" | /tmp/jq '.images | length') || { fetchRc=1; break; }
        pageMatches=$(printf '%s' "${pageJson}" | /tmp/jq --arg repo "${repo}" \
            --argjson depth "${depth}" --arg digest "${digest}" "${filter}") || { fetchRc=1; break; }
        matches=$(/tmp/jq -c --argjson matched "${pageMatches}" '. + $matched' <<< "${matches}") || { fetchRc=1; break; }
        matchTotal=$(/tmp/jq 'length' <<< "${matches}") || { fetchRc=1; break; }
        if (( matchTotal >= 2 )); then
            break
        fi
        if (( pageRecords < pageLimit )); then
            break
        fi
        page+=1
    done
    (( fetchRc == 0 )) || return "${fetchRc}"
    printf '%s\n' "${matches}"
}

################################################################################
# Test Case 2: Test ACS Integration
################################################################################
function RunTestCase2 () {
    : "====== Test Case 2: Test ACS Integration ======"
    : "NOTE: Waiting for ACS to scan the httpd-example image built in Test Case 1."
    acsFailureMsg='ACS integration test failed'

    # Fetch ACS credentials.  The admin password is written to an
    # ephemeral file inside a subshell with xtrace disabled (Best
    # Practices secret handling): it is never set as a main-shell
    # variable, never expanded in a trace, and never passed as a command
    # argument.  acsHost is a route name, not a credential.  Both reads are
    # checked here so a missing secret fails in seconds instead of burning
    # the ACS retry budget on an empty host or password.
    typeset acsHost=""
    # Run-private credential file: a private per-run directory holds the
    # password so a leftover file from an interrupted run cannot satisfy the
    # check after a failed read.
    typeset -g acsPassDir=''
    acsPassDir="$(mktemp -d /tmp/ote-acs-pass.XXXXXX)" || { echo "ERROR: Could not create temporary directory for ACS password" >&2; return 1; }
    typeset acsPassFile="${acsPassDir}/acs-admin-password"
    # The secret fields are required to be nonempty JSON strings before they
    # are decoded: a missing field makes jq -r print the literal "null",
    # which is valid base64 and would otherwise decode to nonempty garbage
    # bytes that pass the emptiness checks below.
    typeset acsHostB64=''
    if ! acsHostB64=$(oc get secret -n stackrox sensor-tls -o json | /tmp/jq -r 'if ((.data."acs-host" // "") | type) == "string" and ((.data."acs-host" // "") | length) > 0 then .data."acs-host" else "" end'); then
        echo "ERROR: Could not read the ACS host from secret stackrox/sensor-tls" >&2
        return 1
    fi
    if [[ -z "${acsHostB64}" ]]; then
        echo "ERROR: Secret stackrox/sensor-tls carries no acs-host value" >&2
        return 1
    fi
    if ! acsHost=$(printf '%s' "${acsHostB64}" | base64 -d) || [[ -z "${acsHost}" ]]; then
        echo "ERROR: The acs-host value in secret stackrox/sensor-tls is empty or not valid base64" >&2
        return 1
    fi
    typeset -i acsPassFetchRc=0
    ( set +x
      typeset passB64=''
      passB64=$(oc get secret -n stackrox central-htpasswd -o json | /tmp/jq -r 'if ((.data.password // "") | type) == "string" and ((.data.password // "") | length) > 0 then .data.password else "" end') || exit 1
      if [[ -z "${passB64}" ]]; then
          exit 1
      fi
      printf '%s' "${passB64}" | base64 -d >"${acsPassFile}" || exit 1
    ) || acsPassFetchRc=$?
    if (( acsPassFetchRc != 0 )) || [[ ! -s "${acsPassFile}" ]]; then
        echo "ERROR: Could not read the ACS admin password from secret stackrox/central-htpasswd" >&2
        rm -rf "${acsPassDir}"
        return 1
    fi

    # Query ACS for the image deployed by Test Case 1.  Match on the exact
    # repository and on the reference the deployment runs, so an older build
    # of the same application cannot satisfy the check.
    #
    # An unreadable deployment image used to leave the fallback repository
    # name in place, which turned the ACS match into a substring test over
    # every image in the registry.  Fail the case instead: without the
    # reference there is nothing to anchor the match to.
    if [[ -z "${deployedImage:-}" ]]; then
        acsFailureMsg="Could not read the image reference of deployment e2e-opp/httpd-example; the ACS image match has no reference to anchor on"
        printf '%s\n' "ERROR: ${acsFailureMsg}" >&2
        RecordTestResult "test-acs-integration" "failed" "${acsFailureMsg}" "0"
        return 1
    fi

    # Split the deployed reference into repository path and digest.  An
    # @-pinned image carries a digest; otherwise the tag is whatever follows
    # the last colon when that colon comes after the last slash, so a registry
    # port is not mistaken for a tag and is stripped from the repository path
    # before the name comparison.
    typeset deployedRepoPath="${deployedImage%%@*}"
    typeset deployedDigest=''
    typeset deployedLastSegment="${deployedRepoPath##*/}"
    if [[ "${deployedLastSegment}" == *:* ]]; then
        deployedRepoPath="${deployedRepoPath%:*}"
    fi
    if [[ "${deployedImage}" == *@* ]]; then
        deployedDigest="${deployedImage#*@}"
    fi
    # The running digest is required for both reference forms: a tag is not
    # evidence of which build was scanned (the deployment may run a tag whose
    # earlier build ACS already holds), and a digest-pinned reference is only
    # what was requested, so it is the running container that shows which build
    # is deployed.  The rollout completed above and its pods reported a single
    # digest, so an empty digest here means the read failed, not that the
    # deployment is unusual.
    if [[ -z "${deployedImageDigest:-}" ]]; then
        acsFailureMsg="Could not read the digest of the running image in deployment e2e-opp/httpd-example: ${deployedDigestNote:-no digest observed}; a tag alone cannot anchor the ACS image match"
        printf '%s\n' "ERROR: ${acsFailureMsg}" >&2
        RecordTestResult "test-acs-integration" "failed" "${acsFailureMsg}" "0"
        return 1
    fi
    # A digest-pinned reference that does not match the running build means the
    # ACS check would verify a different image than the one deployed.
    if [[ -n "${deployedDigest}" && "${deployedDigest}" != "${deployedImageDigest}" ]]; then
        acsFailureMsg="Deployment e2e-opp/httpd-example requests digest ${deployedDigest} but its running pods report ${deployedImageDigest}"
        printf '%s\n' "ERROR: ${acsFailureMsg}" >&2
        RecordTestResult "test-acs-integration" "failed" "${acsFailureMsg}" "0"
        return 1
    fi
    deployedDigest="${deployedImageDigest}"
    # Compare the repository by its last two path components on both sides
    # (or the whole path when it is shorter): the same application seen from a
    # registry host, a namespace or a route host has the same trailing path,
    # while an unrelated repository that merely contains this name does not
    # match.  ACS record names always carry at least a namespace and a
    # repository, so the depth is capped at two.
    typeset -a deployedRepoParts=()
    IFS='/' read -ra deployedRepoParts <<< "${deployedRepoPath}"
    typeset -i deployedRepoCount=${#deployedRepoParts[@]}
    typeset -i deployedRepoDepth=2
    (( deployedRepoCount < 2 )) && deployedRepoDepth=${deployedRepoCount}
    (( deployedRepoDepth > 0 )) || deployedRepoDepth=1
    typeset deployedRepo=''
    typeset -i repoPart=0
    for (( repoPart = deployedRepoCount - deployedRepoDepth; repoPart < deployedRepoCount; repoPart++ )); do
        deployedRepo+="${deployedRepoParts[repoPart]}/"
    done
    deployedRepo="${deployedRepo%/}"

    # The repository and reference values are passed with --arg/--argjson, so
    # a name carrying jq quoting characters cannot rewrite the program.  A
    # digest-pinned deployment must find that digest (ACS reports it as the
    # image id) and a tag-pinned deployment must find that tag: a
    # repository-only match also accepts an older build of the same
    # application, which is a record ACS may have scanned long ago.
    # The matches are wrapped in an array so the caller always sees how many
    # records the filter produced.  The single record is read out of that
    # array only when its length is exactly one: reading `.id` and `.cves`
    # from a stream of records concatenated them, so two records could satisfy
    # the guard below between them even when neither carried a CVE count.
    # The jq programs are single-quoted on purpose: they are not shell
    # expansions, and every value reaches jq as an argument.
    # shellcheck disable=SC2016
    typeset jqFilter='
def repopath: sub("@.*$"; "") | sub(":[^/]*$"; "");
def lastn($d): split("/") | .[-$d:] | join("/");
[ .images[]
  | select((((.name // "") | repopath | lastn($depth)) == $repo))
'
    if [[ -n "${deployedDigest}" ]]; then
        # shellcheck disable=SC2016
        jqFilter+='  | select(((.name // "") | contains("@" + $digest)) or ((.id // "") == $digest))
'
    fi
    # shellcheck disable=SC2016
    jqFilter+=']
'

    # TLS verification for the ACS Central API.  The admin credential is only
    # ever sent over a connection whose certificate is verified, so a CA that
    # checks the route is resolved before the first credential-bearing
    # request: Central's own serving CA first (the central route terminates TLS
    # in the pod, so the client sees Central's certificate rather than a router
    # certificate), then the ingress router CA, then the service CA bundle
    # mounted in the pod.  There is deliberately no -k fallback: an unverified
    # connection would hand the admin password to an on-path attacker, and an
    # unverifiable route fails the case instead.
    typeset centralCa=''
    centralCa="$(oc get secret central-tls -n stackrox -o jsonpath='{.data.ca\.pem}' | base64 -d)" || centralCa=''
    typeset -a acsCaCandidates=()
    if [[ -n "${centralCa}" ]]; then
        printf '%s\n' "${centralCa}" > "${acsPassDir}/acs-central-ca.crt"
        acsCaCandidates+=( "${acsPassDir}/acs-central-ca.crt" )
    fi
    typeset ingressCaBundle=''
    ingressCaBundle="$(oc get configmap default-ingress-cert -n openshift-config-managed -o jsonpath='{.data.ca-bundle\.crt}')" || ingressCaBundle=''
    if [[ -n "${ingressCaBundle}" ]]; then
        printf '%s\n' "${ingressCaBundle}" > "${acsPassDir}/acs-ingress-ca.crt"
        acsCaCandidates+=( "${acsPassDir}/acs-ingress-ca.crt" )
    fi
    typeset saCaBundle='/var/run/secrets/kubernetes.io/serviceaccount/ca.crt'
    if [[ -f "${saCaBundle}" ]]; then
        acsCaCandidates+=( "${saCaBundle}" )
    fi
    typeset acsCaFile=''
    typeset candidateCa=''
    typeset tlsProbe=''
    if (( ${#acsCaCandidates[@]} > 0 )); then
        for candidateCa in "${acsCaCandidates[@]}"; do
            tlsProbe="$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 15 --max-time 30 --cacert "${candidateCa}" "https://${acsHost}/v1/ping")" || tlsProbe='000'
            if [[ -n "${tlsProbe}" && "${tlsProbe}" != '000' ]]; then
                acsCaFile="${candidateCa}"
                break
            fi
        done
    fi
    if [[ -z "${acsCaFile}" ]]; then
        acsFailureMsg="Could not verify the ACS Central route certificate for ${acsHost} with Central's serving CA (secret stackrox/central-tls), the ingress router CA or the service CA bundle; refusing to send the admin credential over unverified TLS"
        printf '%s\n' "ERROR: ${acsFailureMsg}" >&2
        rm -rf "${acsPassDir}"
        RecordTestResult "test-acs-integration" "failed" "${acsFailureMsg}" "0"
        return 1
    fi
    typeset -a acsTlsOpts=( --cacert "${acsCaFile}" )

    typeset -i retryInterval=30
    # Hard budget for the whole ACS polling phase, covering retry sleeps and
    # page requests alike: a single attempt can walk up to 100 pages with a
    # 60-second request timeout each, which on its own can outlast the step
    # budget without ever recording the ACS failure.  Every request and sleep
    # in the phase is capped by the time this budget has left, and exhausting
    # it stops the phase so the failure row is recorded.
    typeset -i acsPhaseBudgetSeconds=600
    typeset -i acsPhaseStart=$(date +%s)
    typeset -i acsPhaseDeadline=$(( acsPhaseStart + acsPhaseBudgetSeconds ))
    typeset -i maxAttempts=100
    typeset isImageFound=false
    typeset httpdImageJson="" cves="" image="" recordValid=""
    typeset -i matchCount=0
    typeset -i multiMatchCount=0

    : "Waiting for httpd-example image to appear in ACS (max ${acsPhaseBudgetSeconds}s)..."
    typeset -i attempt=0
    for ((attempt = 1; attempt <= maxAttempts; ++attempt)); do
        if (( $(date +%s) >= acsPhaseDeadline )); then
            : "ACS polling phase budget exhausted; stopping the wait"
            break
        fi
        : "Attempt ${attempt}/${maxAttempts}: Querying ACS for httpd-example image..."
        # The listing is paged inside the helper: one request answers at most
        # 1000 records, so a single unpaginated query misses the image in a
        # large registry.  A failed listing (including a page walk that ran
        # out of phase budget, exit code 3) is retried like an empty answer.
        httpdImageJson='[]'
        httpdImageJson="$(AcsListMatchingImages "${acsHost}" "${acsPassFile}" "${jqFilter}" \
            "${deployedRepo}" "${deployedRepoDepth}" "${deployedDigest}" "${acsPhaseDeadline}" "${acsTlsOpts[@]}")" \
            || httpdImageJson='[]'
        # Read the record only out of a single-element answer.  Two or more
        # matching records are named and retried instead of being read: jq
        # would otherwise concatenate their fields, and a record whose cves is
        # null could satisfy the guard below through a sibling record.
        matchCount=$(echo "${httpdImageJson}" | /tmp/jq 'length')
        if (( matchCount > 1 )); then
            multiMatchCount="${matchCount}"
            cves=''
            : "Attempt ${attempt}/${maxAttempts}: ${matchCount} ACS records match ${deployedRepo}; waiting for a single matching record"
        elif (( matchCount == 1 )); then
            # The record is validated on its own fields, by type: an id must
            # be a non-empty JSON string (a `// ""` read turned a missing id
            # into text that no longer says what it is) and the CVE count must
            # be a JSON number, so a value such as "pending" cannot stand in
            # for a completed scan.  A completed scan with zero CVEs is
            # accepted, because 0 is a number.
            recordValid=$(echo "${httpdImageJson}" | /tmp/jq -r '
                .[0]
                | ((.id | type) == "string") and ((.id | length) > 0) and ((.cves | type) == "number")')
            if [ "${recordValid}" = "true" ]; then
                cves=$(echo "${httpdImageJson}" | /tmp/jq -r '.[0].cves')
                image=$(echo "${httpdImageJson}" | /tmp/jq '.[0].name // ""')
                : "Success: Found ${cves} CVEs for image ${image}"
                isImageFound=true
                break
            fi
        fi

        typeset -i sleepRemaining=$(( acsPhaseDeadline - $(date +%s) ))
        if (( sleepRemaining <= 0 )); then
            : "ACS polling phase budget exhausted; stopping the wait"
            break
        fi
        (( sleepRemaining > retryInterval )) && sleepRemaining="${retryInterval}"
        sleep "${sleepRemaining}"
    done

    rm -rf "${acsPassDir}"

    if [ "${isImageFound}" != true ]; then
        typeset -i elapsed=$(( $(date +%s) - acsPhaseStart ))
        # Name the multi-match condition on exhaustion: a registry that keeps
        # answering with several records is a different fault from a scan that
        # never happened, and the row has to say which one it was.
        if (( multiMatchCount > 1 )); then
            acsFailureMsg="ACS returned ${multiMatchCount} matching records for ${deployedRepo} after ${elapsed}s (${attempt} attempts); the check accepts exactly one record"
            printf '%s\n' "ERROR: ${acsFailureMsg}" >&2
        else
            acsFailureMsg="ACS did not report the httpd-example image with scan results within ${elapsed}s (${attempt} attempts)"
            printf '%s\n' "ERROR: ${acsFailureMsg}" >&2
        fi
        return 1
    fi

    return 0
}

################################################################################
# Test Execution Setup
################################################################################
# Load the ExitTrap library for JUnit XML post-processing.  The vendored,
# reviewed copy next to the test-suites root is preferred (see
# test-suites/vendor/README.md); the pinned-commit download is only a fallback
# for layouts without the vendor directory.  The pin exists because this code
# runs in a shell with cluster credentials: an unreviewed push to the
# library's main branch must not change this step's behavior.
typeset _exitTrapVendorDir=''
_exitTrapVendorDir="${_scriptDir}"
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
# the EXIT trap, which clears errexit first, so the helper is called unguarded:
# `helper ... || warn` would disable errexit inside the helper and let a failed
# merge continue into its archive and shared-copy steps.  The status is
# inspected instead, and an unloaded helper (download failure) or a
# post-processing failure is warned about without overwriting the script's
# exit status.  The merged file name is passed explicitly: the library default
# (jUnit.xml) is not picked up by the prow JUnit viewer (lowercase junit prefix
# required) and collides with other steps in shared storage.
PostProcessJunit () {
    postProcessRc=0
    if type -t ExitTrap--PostProcessPrep 1>/dev/null; then
        ExitTrap--PostProcessPrep "${mergedJunitFilePerRun}" "${junitFile}"
        postProcessRc=$?
        if (( postProcessRc != 0 )); then
            printf '%s\n' "WARNING: junit post-processing failed (rc=${postProcessRc})" >&2
        fi
    else
        printf '%s\n' "WARNING: ExitTrap--PostProcessPrep not available, skipping junit remapping" >&2
        postProcessRc=1
    fi
    true
}

# Set trap to generate JUnit XML and remap for Component Readiness
# Integrates existing GenerateJunitXml function with ExitTrap library
# errexit is off inside the trap so one failing report step cannot skip the
# rest, and the credential file is removed here so it does not survive an
# early return.
trap '{(
    set +e
    GenerateJunitXml
    # The credential file is removed before the post-processing helper runs:
    # the helper is external code, and it must not execute while an admin
    # credential sits on disk.
    rm -rf "${acsPassDir:-}"
    PostProcessJunit
    _propagate_junit
    rm -rf "${policyCollectionDir:-}"
    true
)}' EXIT

################################################################################
# Pre-flight Checks
################################################################################
: "====== Pre-flight Check: QuayIntegration ======"

# Distinguish between "CRD not installed" (skip) and "CRD exists but CR
# missing" (fail).  On OCP versions where the Quay Bridge Operator is not
# available in the catalog the QuayIntegration CRD will be absent entirely;
# that is an environment limitation, not a test failure.
typeset apiOutput=""
typeset -i apiRc=0
apiOutput=$(oc api-resources --api-group=quay.redhat.com) || apiRc=$?

if ((apiRc != 0)); then
    printf '%s\n' "WARNING: oc api-resources failed (rc=${apiRc}) - cannot determine CRD presence, falling through to CR check" >&2
elif ! grep -qi quayintegration <<< "${apiOutput}"; then
    : "QuayIntegration CRD is not installed on this cluster."
    : "Quay Bridge Operator is not available - skipping OPP app tests."

    for test in "${allTestCasesArr[@]}"; do
        testStatus["${test}"]="skipped"
        testFailureMsg["${test}"]="QuayIntegration CRD not available - Quay Bridge Operator not installed"
    done

    # 200 is the adapter's skip signal: an absent CRD is an environment
    # limitation, not a pass, even though every row is skipped.
    exit 200
fi

typeset getOutput=""
typeset -i getRc=0
getOutput=$(oc get quayintegration quay --ignore-not-found -o name) || getRc=$?

if ((getRc != 0)); then
    printf '%s\n' "WARNING: oc get quayintegration failed (rc=${getRc}) - cluster API error" >&2
    printf '%s\n' "Marking all test cases as failed." >&2

    for test in "${allTestCasesArr[@]}"; do
        testStatus["${test}"]="failed"
        testFailureMsg["${test}"]="oc get quayintegration failed (rc=${getRc}) - cluster API error"
    done

    exit 1
elif [[ -z "${getOutput}" ]]; then
    printf '%s\n' "ERROR: QuayIntegration CRD exists but CR 'quay' not found!" >&2
    printf '%s\n' "OPP bundle components are not properly configured." >&2
    printf '%s\n' "Cannot proceed with testing - marking all test cases as failed." >&2

    for test in "${allTestCasesArr[@]}"; do
        testStatus["${test}"]="failed"
        testFailureMsg["${test}"]="QuayIntegration CR 'quay' not found - OPP bundle not configured"
    done

    exit 1
fi

: "QuayIntegration quay found"
oc get quayintegration quay -o yaml --ignore-not-found

################################################################################
# Execute Test Cases
################################################################################
# Run Test Case 1
typeset -i case1Start=0
case1Start=$(date +%s)
if RunTestCase1; then
    typeset -i case1Duration=0
    case1Duration=$(( $(date +%s) - case1Start ))
    RecordTestResult "deploy-opp-application" "passed" "" "${case1Duration}"
    : "Test Case 1 (Deploy OPP Application) Result: PASSED"

    # Run Test Case 2 (ACS Integration)
    typeset -i case2Start=0
    case2Start=$(date +%s)
    if RunTestCase2; then
        typeset -i case2Duration=0
        case2Duration=$(( $(date +%s) - case2Start ))
        RecordTestResult "test-acs-integration" "passed" "" "${case2Duration}"
        : "Test Case 2 (Test ACS Integration) Result: PASSED"
    else
        typeset -i case2Duration=0
        case2Duration=$(( $(date +%s) - case2Start ))
        RecordTestResult "test-acs-integration" "failed" "${acsFailureMsg}" "${case2Duration}"
        : "Test Case 2 (Test ACS Integration) Result: FAILED"
    fi
else
    typeset -i case1Duration=0
    case1Duration=$(( $(date +%s) - case1Start ))
    : "Test Case 1 (Deploy OPP Application) Result: FAILED"
    : "Test Case 1 failed, skipping remaining test cases..."
    RecordTestResult "deploy-opp-application" "failed" "${case1FailureMsg:-OPP application deployment failed}" "${case1Duration}"
    RecordTestResult "test-acs-integration" "skipped" "Skipped: prerequisite Test Case 1 (deploy) failed" "0"
fi

: "====== Test Summary ======"
: "All test results will be available in JUnit XML report"

# Exit based on whether any test failed
typeset _overall_status="PASS"
for test in "${allTestCasesArr[@]}"; do
    if [[ "${testStatus[${test}]}" == "failed" ]]; then
        _overall_status="FAIL"
        break
    fi
done

if [[ "${_overall_status}" == "PASS" ]]; then
    exit 0
else
    exit 1
fi

true

true
