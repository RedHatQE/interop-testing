#!/bin/bash
set -euxo pipefail; shopt -s inherit_errexit

# Restrictive default permissions: the credential files this step writes
# under /tmp are owner-only, whatever the image's default umask was.
umask 077

typeset _scratchDir; _scratchDir="$(mktemp -d /tmp/ote-quay-smoke.XXXXXX)" || { echo 'ERROR: cannot create scratch directory' >&2; exit 1; }

# --- Trace-to-file: always capture, dump on failure only ---
_xtrace_log="${_scratchDir}/xtrace-$(basename "$0" .sh).log"
exec {_xtrace_fd}>"${_xtrace_log}"
BASH_XTRACEFD=${_xtrace_fd}

# shellcheck disable=SC2154
_opp_cleanup() {
  typeset -i _exit_code="${1:-0}"
  set +x
  # Credential hygiene: these files must not survive the step, on the
  # success and the failure path alike.
  rm -f "${_scratchDir}/quay-auth.json" "${_scratchDir}/quay-cookies.txt" "${acsPassFile:-${_scratchDir}/acs-admin-password}" "${_scratchDir}/acs-ingress-ca.crt" "${_scratchDir}/acs-central-ca.crt"
  rm -rf "${_scratchDir}/quay-ca-candidates"
  rm -rf "${_scratchDir}/quay-skopeo-cert-dir" "${_scratchDir}/quay-pull-verify"
  # Scrub credentials into a separate file and publish only that copy: if
  # the rewrite fails, the unredacted trace is never uploaded.
  typeset _xtrace_redacted="${_xtrace_log}.redacted"
  if sed -E \
    -e 's/(password|token|secret|key|credential)=[^ ]*/\1=REDACTED/gi' \
    -e 's/Bearer [A-Za-z0-9._~+\/=-]+/Bearer [REDACTED]/g' \
    -e 's/password=[^ &]+/password=[REDACTED]/g' \
    -e 's/token=[^ &]+/token=[REDACTED]/g' \
    -e 's|://[^:@/]*:[^:@/]*@|://[REDACTED]:[REDACTED]@|g' \
    "${_xtrace_log}" >"${_xtrace_redacted}"; then
    if [[ ${_exit_code} -ne 0 && -n "${ARTIFACT_DIR:-}" ]]; then
      if cp "${_xtrace_redacted}" "${ARTIFACT_DIR}/xtrace-$(basename "$0" .sh)-${_scratchDir##*-}.log.redacted"; then
        echo ">>> TRACE: xtrace log saved to artifacts (exit code ${_exit_code})" >&2
      else
        echo '>>> TRACE: could not copy the xtrace log to artifacts' >&2
      fi
    fi
  else
    echo ">>> TRACE: redaction failed; the trace is NOT published" >&2
  fi
  rm -f "${_xtrace_redacted}"
  rm -rf "${_scratchDir}"
}

# One EXIT trap for the whole run.  The reporting functions are defined
# further down, so every call is guarded on its definition: no window of the
# run is left without cleanup.  errexit is off inside the handler so one
# failing report step cannot skip the rest of the report.
_opp_trap_handler() {
  typeset exitCode=$?
  set +e
  _opp_cleanup "${exitCode}"
  type -t GenerateJunit >/dev/null && GenerateJunit
  type -t PostProcessJunit >/dev/null && PostProcessJunit
  type -t _propagate_junit >/dev/null && _propagate_junit
  true
}
trap '_opp_trap_handler' EXIT

: "PHASE: initialization"

ARTIFACT_DIR="${ARTIFACT_DIR:=/tmp/artifacts}"
mkdir -p "${ARTIFACT_DIR}"
# Raw suite name and file name carry the step identity; ExitTrap
# post-processing renames the suite with the template composed below and
# merges this file into junit--interop-quay-smoke-acs-odf-registry.xml.
# The raw file name includes the scratch directory suffix to keep
# concurrent local runs from sharing the same path.
typeset junitFile="${ARTIFACT_DIR}/junit_interop-quay-smoke-acs-odf-registry_${_scratchDir##*-}.xml"
typeset mergedJunitFile='junit--interop-quay-smoke-acs-odf-registry.xml'
typeset mergedJunitPerRunFile="junit--interop-quay-smoke-acs-odf-registry_${_scratchDir##*-}.xml"
typeset -i _mergeSucceeded=0

# Suite naming for the JUnit post-processing library: compose its suite-name
# template from the component-suffixed prefix variable the consuming job sets.
# The step ref declares the prefix with no default on purpose, so a step-local
# value can never pin a prefix the job cannot see. When the prefix is unset
# the raw suite name is kept, so the step still reports, and the gap is called
# out loudly instead of failing the run.
if [[ -n "${LP_QE__CR__TS_NAME__PFX__QUAY:-}" ]]; then
    export LP_IO__ET_PPP__NEW_TS_NAME="${LP_QE__CR__TS_NAME__PFX__QUAY:+${LP_QE__CR__TS_NAME__PFX__QUAY}--}%s"
else
    echo ">>> WARNING: LP_QE__CR__TS_NAME__PFX__QUAY is unset or empty; keeping the raw suite name, which will not route to a component" >&2
    unset LP_IO__ET_PPP__NEW_TS_NAME
fi

typeset imageTag=''
imageTag="${BUILD_ID:-$(date +%s)}"
# Ephemeral ACS admin password file: written once by RunAcsScan inside a
# subshell with xtrace disabled, read by the ACS helpers through
# process-substitution curl configs, removed in Main.
typeset acsPassFile="${_scratchDir}/acs-admin-password"

typeset -A testStatus=()
typeset -A testDuration=()
typeset -A testFailureMsg=()
typeset -a allTests=(
    "[sig-interop][Jira:INTEROP][Feature:Quay] Push and pull image via Quay route"
    "[sig-interop][Jira:INTEROP][Feature:Quay] Verify ODF object storage integration"
    "[sig-interop][Jira:INTEROP][Feature:Quay] ACS scan of pushed Quay image"
)

for t in "${allTests[@]}"; do
    testStatus["${t}"]="skipped"
    testDuration["${t}"]=0
    testFailureMsg["${t}"]="Test did not run"
done

# Single source for the row names: the array drives the JUnit report, and the
# recorders below quote the same strings instead of repeating the literals.
typeset testNamePushPull="${allTests[0]}"
typeset testNameOdf="${allTests[1]}"
typeset testNameAcs="${allTests[2]}"

typeset -i suiteStart=0
suiteStart=$(date +%s)

function RecordResult () {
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
function GenerateJunit () {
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
  <testsuite name="interop-quay-smoke-acs-odf-registry" tests="${total}" failures="${failures}" errors="0" skipped="${skipped}" time="${elapsed}">
EOF

    for t in "${allTests[@]}"; do
        typeset escapedName=''
        escapedName="$(printf '%s' "${t}" | sed 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g; s/"/\&quot;/g')"
        typeset escapedMsg=''
        escapedMsg="$(printf '%s' "${testFailureMsg[${t}]}" | sed 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g; s/"/\&quot;/g')"

        if [[ "${testStatus[${t}]}" == "failed" ]]; then
            echo "    <testcase name=\"${escapedName}\" classname=\"interop-quay-smoke-acs-odf-registry\" time=\"${testDuration[${t}]}\"><failure message=\"${escapedMsg}\">${escapedMsg}</failure></testcase>" >> "${junitFile}"
        elif [[ "${testStatus[${t}]}" == "skipped" ]]; then
            echo "    <testcase name=\"${escapedName}\" classname=\"interop-quay-smoke-acs-odf-registry\" time=\"${testDuration[${t}]}\"><skipped message=\"${escapedMsg}\"/></testcase>" >> "${junitFile}"
        else
            echo "    <testcase name=\"${escapedName}\" classname=\"interop-quay-smoke-acs-odf-registry\" time=\"${testDuration[${t}]}\"/>" >> "${junitFile}"
        fi
    done

    cat >> "${junitFile}" <<'EOF'
  </testsuite>
</testsuites>
EOF
    cat "${junitFile}"
    true
}

# shellcheck disable=SC2317
_propagate_junit () {
    # Fallback only, run after PostProcessJunit: a successful
    # ExitTrap--PostProcessPrep merge already wrote the root-level report
    # into SHARED_DIR, and CI Operator shares root-level files only (a
    # junit/ subdirectory would never reach the downstream step).  When the
    # merged report is absent, copy this suite's raw report to the root so
    # the step still reports.
    [[ -n "${SHARED_DIR:-}" ]] || return 0
    typeset mergedReport='junit--interop-quay-smoke-acs-odf-registry.xml'
    typeset mergedPerRunReport="junit--interop-quay-smoke-acs-odf-registry_${_scratchDir##*-}.xml"
    # A usable merged report is nonempty: a yq failure after opening its
    # output can leave an empty file beside a valid raw one.
    # No early return on a pre-existing stable report: with per-run staging
    # only this function writes the stable name, so a successful merge must
    # always replace whatever a previous run left there.
    if [[ -s "${ARTIFACT_DIR:-}/${mergedPerRunReport}" ]]; then
        if (( _mergeSucceeded )) || [[ ! -f "${junitFile}" ]] || [[ "${ARTIFACT_DIR}/${mergedPerRunReport}" -nt "${junitFile}" ]]; then
            if cp "${ARTIFACT_DIR}/${mergedPerRunReport}" "${SHARED_DIR}/${mergedReport}"; then
                rm -f "${SHARED_DIR}/${mergedPerRunReport}" || true
                return 0
            fi
            # The stable copy failed: keep the per-run report in SHARED_DIR so
            # this run's result survives beside any stale stable report.
            echo "WARNING: failed to copy the merged JUnit report to SHARED_DIR; keeping the per-run report" >&2
        fi
    fi
    if [[ -f "${junitFile}" ]]; then
        cp "${junitFile}" "${SHARED_DIR}/" || true
        rm -f "${SHARED_DIR}/${mergedReport}" || true
        return 0
    fi
    rm -f "${SHARED_DIR}/${mergedReport}" || true
    echo "WARNING: no fresh JUnit report to publish; removed stale merged report from SHARED_DIR if present" >&2
    true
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

# Post-process the JUnit XML for Component Readiness routing.  Guarded on
# purpose: this runs from the EXIT trap, and an unloaded helper (download
# failure) or a post-processing failure must not overwrite the script's
# exit status (the unguarded call fails the trap with 127 and turns a
# passing run into a failure).  The merged file name is passed explicitly:
# the library default (jUnit.xml) is not picked up by the prow JUnit viewer
# (lowercase junit prefix required) and collides with other steps in
# shared storage.
PostProcessJunit () {
    # The helper is called outside a conditional list: `helper ... || warn`
    # would disable errexit inside the helper and let a failed merge continue
    # into its archive and shared-copy steps (removing the raw report).  The
    # status is inspected instead.
    typeset -i postProcessRc=0
    if type -t ExitTrap--PostProcessPrep 1>/dev/null; then
        ExitTrap--PostProcessPrep "${mergedJunitPerRunFile}" "${junitFile}"
        postProcessRc=$?
        if (( postProcessRc == 0 )); then
            _mergeSucceeded=1
        else
            _mergeSucceeded=0
            echo "WARNING: junit post-processing failed (rc=${postProcessRc}); the raw report is kept" >&2
        fi
    else
        _mergeSucceeded=0
        echo "WARNING: ExitTrap--PostProcessPrep not available, skipping junit remapping" >&2
    fi
    true
}

function DiscoverQuay () {
    # Branch on API discovery instead of matching the error text: the CRD
    # being absent is an environment limitation, while a failed discovery
    # call is an error that must not read as "Quay is not deployed".
    typeset apiOutput=""
    typeset -i apiRc=0
    apiOutput="$(oc api-resources --api-group=quay.redhat.com 2>&1)" || apiRc=$?
    if (( apiRc != 0 )); then
        echo "ERROR: oc api-resources failed (rc=${apiRc}); cannot determine whether the QuayRegistry CRD is installed: ${apiOutput}" >&2
        return 2
    fi
    if ! grep -qi quayregistry <<< "${apiOutput}"; then
        : "INFO: QuayRegistry CRD absent; Quay is not deployed"
        return 1
    fi

    typeset registryJson="" discoverErr=""
    if ! registryJson="$(oc get quayregistry --all-namespaces -o json 2>&1)"; then
        discoverErr="${registryJson}"
        echo "ERROR: Failed to query QuayRegistry: ${discoverErr}" >&2
        return 2
    fi

    # The count comes from a helper: a broken or missing helper must fail the
    # step, never compare as zero and read as "Quay is not deployed".
    typeset itemCount=""
    typeset -i countRc=0
    itemCount="$(printf '%s' "${registryJson}" | python3 -c "
import sys,json
print(len(json.load(sys.stdin).get('items',[])))
" 2>&1)" || countRc=$?
    if (( countRc != 0 )) || [[ ! "${itemCount}" =~ ^[0-9]+$ ]]; then
        echo "ERROR: Could not count QuayRegistry items (helper exited ${countRc}: ${itemCount})" >&2
        return 2
    fi
    if (( itemCount == 0 )); then
        : "INFO: No QuayRegistry found; Quay is not deployed"
        return 1
    fi

    QUAY_NS="$(printf '%s' "${registryJson}" | python3 -c "import sys,json; print(json.load(sys.stdin)['items'][0]['metadata']['namespace'])")"
    QUAY_REGISTRY="$(oc get quayregistry -n "${QUAY_NS}" -o jsonpath='{.items[0].metadata.name}')"
    QUAY_HOST="$(oc get quayregistry -n "${QUAY_NS}" "${QUAY_REGISTRY}" -o jsonpath='{.status.registryEndpoint}')"
    QUAY_HOST="${QUAY_HOST#https://}"
    if [[ -z "${QUAY_HOST}" ]]; then
        echo "ERROR: QuayRegistry ${QUAY_REGISTRY} exists but its registryEndpoint is empty (route not ready)" >&2
        # rc 2: Quay is deployed but not usable: distinct from rc 1 (Quay
        # not deployed), so the caller fails instead of reporting a skip.
        return 2
    fi
    export QUAY_NS QUAY_REGISTRY QUAY_HOST
    true
}

# TLS verification for the Quay route: the route certificate is issued by
# the Quay operator's own CA and is not trusted by step pods, so the route
# certificate is resolved from cluster state (route object, operator-owned
# secrets, ingress CA, image trust store) and used as an explicit trust
# anchor for every credential-bearing request; see ResolveQuayTlsTrust.  The
# pushed image is still verified by pulling it back.
typeset QUAY_USER='' QUAY_PASSWORD='' QUAY_TOKEN=''
function GetQuayAuth () {
    # Quay credentials are exported for downstream use in the current
    # shell (Best Practices exception for variables needed downstream);
    # xtrace is disabled once for the whole credential flow and restored
    # at the single exit below, instead of toggled around each use.
    typeset xtraceOn=false
    [[ "${-}" == *x* ]] && xtraceOn=true
    typeset authOk=false
    set +x

    QUAY_USER=""
    QUAY_PASSWORD=""
    QUAY_TOKEN=""

    typeset _quaySecretExists=false
    if oc get secret quayadmin -n "${QUAY_NS}" -o name 1>/dev/null 2>&1; then
        _quaySecretExists=true
    fi
    if [[ "${_quaySecretExists}" == true ]]; then
        QUAY_TOKEN="$(oc get secret quayadmin -n "${QUAY_NS}" -o jsonpath='{.data.token}' 2>/dev/null | base64 -d)" || QUAY_TOKEN=""
        QUAY_PASSWORD="$(oc get secret quayadmin -n "${QUAY_NS}" -o jsonpath='{.data.password}' 2>/dev/null | base64 -d)" || QUAY_PASSWORD=""
        QUAY_USER="quayadmin"
        if [[ -n "${QUAY_TOKEN}" ]]; then
            authOk=true
            echo "INFO: Quay credentials obtained from quayadmin secret" >&2
        fi
    fi

    if [[ "${authOk}" == false ]]; then
        if oc get secret quaydevel -n "${QUAY_NS}" -o name 1>/dev/null; then
            QUAY_PASSWORD="$(oc get secret quaydevel -n "${QUAY_NS}" -o jsonpath='{.data.password}' | base64 -d)" || QUAY_PASSWORD=""
            QUAY_USER="quaydevel"
            if [[ -n "${QUAY_PASSWORD}" ]]; then
                authOk=true
                echo "INFO: Quay credentials obtained from quaydevel secret" >&2
            fi
        fi
    fi

    if [[ "${authOk}" == false ]]; then
        typeset initPassword=''
        if [[ "${_quaySecretExists}" == false ]]; then
            initPassword="$(python3 -c "import secrets,string; print(''.join(secrets.choice(string.ascii_letters+string.digits) for _ in range(20)))")"
            # Persist the generated credential with create-only so a
            # concurrent run that already reserved the Secret is not
            # overwritten.
            typeset _createErrFile="${_scratchDir}/quayadmin-create.err"
            typeset -i _createRc=0
            ( QUAY_PASSWORD="${initPassword}" QUAY_NS="${QUAY_NS}" python3 -c "
import base64, json, os
print(json.dumps({
    'apiVersion': 'v1',
    'kind': 'Secret',
    'metadata': {'name': 'quayadmin', 'namespace': os.environ['QUAY_NS']},
    'type': 'Opaque',
    'data': {
        'username': base64.b64encode(b'quayadmin').decode(),
        'password': base64.b64encode(os.environ['QUAY_PASSWORD'].encode()).decode(),
    }}))
" | oc create -f - >/dev/null 2>"${_createErrFile}" ) || _createRc=$?
            if (( _createRc == 0 )); then
                rm -f "${_createErrFile}"
            fi
            if (( _createRc != 0 )); then
                typeset _createErr=''
                _createErr="$(cat "${_createErrFile}" 2>/dev/null || true)"
                rm -f "${_createErrFile}"
                if grep -qi "AlreadyExists" <<< "${_createErr}" || grep -qi "already exists" <<< "${_createErr}"; then
                    QUAY_TOKEN="$(oc get secret quayadmin -n "${QUAY_NS}" -o jsonpath='{.data.token}' 2>/dev/null | base64 -d 2>/dev/null)" || QUAY_TOKEN=""
                    QUAY_PASSWORD="$(oc get secret quayadmin -n "${QUAY_NS}" -o jsonpath='{.data.password}' 2>/dev/null | base64 -d 2>/dev/null)" || QUAY_PASSWORD=""
                    QUAY_USER="quayadmin"
                    if [[ -n "${QUAY_TOKEN}" ]]; then
                        authOk=true
                        echo "INFO: Quay credentials obtained from quayadmin secret" >&2
                    elif [[ -n "${QUAY_PASSWORD}" ]]; then
                        initPassword="${QUAY_PASSWORD}"
                        echo "INFO: concurrent credential reservation detected; using the existing reservation" >&2
                    else
                        echo "ERROR: concurrent credential reservation found but the persisted password could not be read" >&2
                        export QUAY_USER QUAY_PASSWORD QUAY_TOKEN
                        "${xtraceOn}" && set -x
                        return 1
                    fi
                else
                    echo "ERROR: could not persist the Quay admin credential Secret; initialization aborted so the instance remains recoverable" >&2
                    export QUAY_USER QUAY_PASSWORD QUAY_TOKEN
                    "${xtraceOn}" && set -x
                    return 1
                fi
            else
                QUAY_USER="quayadmin"
                QUAY_PASSWORD="${initPassword}"
            fi
        else
            # Secret present but token missing: pending reservation,
            # resume initialization with the pending password.
            if [[ -z "${QUAY_PASSWORD}" ]]; then
                echo "ERROR: the persisted Quay credential Secret is present but contains no password and no token; the instance needs manual recovery" >&2
                export QUAY_USER QUAY_PASSWORD QUAY_TOKEN
                "${xtraceOn}" && set -x
                return 1
            fi
            initPassword="${QUAY_PASSWORD}"
            QUAY_USER="quayadmin"
            echo "INFO: found pending Quay credential without token; resuming initialization" >&2
        fi
        if [[ "${authOk}" == false ]]; then
        typeset initResult=''
        typeset initHttp='000'
        typeset -i initRc=0
        typeset initRaw=''
        # The payload is built by json.dumps and piped in via stdin, so the
        # generated password is safely escaped and never part of any argv.
        initRaw="$(printf '%s' "${initPassword}" | python3 -c "
import json, sys
print(json.dumps({'username': 'quayadmin', 'password': sys.stdin.read().strip(), 'email': 'quayadmin@example.com', 'access_token': True}))
" | curl -sSL --fail-with-body "${quayTlsOpts[@]}" --connect-timeout 15 --max-time 60 -X POST "https://${QUAY_HOST}/api/v1/user/initialize" \
                -H "Content-Type: application/json" \
                -d @- -w '\n%{http_code}' 2>&1)" || initRc=$?
        typeset -a initLines=()
        mapfile -t initLines <<< "${initRaw}"
        typeset -i initLineCount=${#initLines[@]}
        if (( initLineCount > 0 )) && [[ "${initLines[initLineCount-1]}" =~ ^[0-9]{3}$ ]]; then
            initHttp="${initLines[initLineCount-1]}"
            initResult="$(printf '%s\n' "${initLines[@]:0:initLineCount-1}")"
        else
            initResult="${initRaw}"
        fi
        if [[ "${initHttp}" =~ ^2[0-9]{2}$ ]]; then
            QUAY_TOKEN="$(printf '%s' "${initResult}" | python3 -c "import sys,json; print(json.load(sys.stdin).get('access_token',''))")" || QUAY_TOKEN=""
            if [[ -n "${QUAY_TOKEN}" ]]; then
                QUAY_USER="quayadmin"
                QUAY_PASSWORD="${initPassword}"
                authOk=true
                echo "INFO: Quay admin user initialized via /api/v1/user/initialize" >&2
                # Re-apply the Secret including the token; failure is a warning
                # only because the password is already persisted.
                ( QUAY_TOKEN="${QUAY_TOKEN}" QUAY_PASSWORD="${QUAY_PASSWORD}" QUAY_NS="${QUAY_NS}" python3 -c "
import base64, json, os
print(json.dumps({
    'apiVersion': 'v1',
    'kind': 'Secret',
    'metadata': {'name': 'quayadmin', 'namespace': os.environ['QUAY_NS']},
    'type': 'Opaque',
    'data': {
        'username': base64.b64encode(b'quayadmin').decode(),
        'password': base64.b64encode(os.environ['QUAY_PASSWORD'].encode()).decode(),
        'token': base64.b64encode(os.environ['QUAY_TOKEN'].encode()).decode(),
    }}))
" | oc apply -f - ) >/dev/null 2>&1 || \
                    echo "WARNING: could not persist the quayadmin credential with token; the password is already persisted" >&2
            fi
        fi
        if [[ "${authOk}" == false ]]; then
            # The initialize call may report already initialized; the
            # pending password may have been accepted by an earlier run
            # whose token write failed. Verify the password works.
            if grep -qi "already initialized" <<< "${initResult}" || grep -qi "already initialized" <<< "${initRaw}" || grep -qi "Cannot initialize user in a non-empty database" <<< "${initResult}" || grep -qi "Cannot initialize user in a non-empty database" <<< "${initRaw}" || [[ "${initHttp}" == "400" && "${initResult}" == *"already"* ]] || [[ "${initHttp}" == "400" && "${initResult}" == *"non-empty database"* ]]; then
                typeset _verifyCookie="${_scratchDir}/quay-verify-cookies.txt"
                typeset _verifyCsrf=''
                typeset _verifyOk=false
                _verifyCsrf="$(curl -fsSL "${quayTlsOpts[@]}" --connect-timeout 15 --max-time 30 "https://${QUAY_HOST}/csrf_token" -c "${_verifyCookie}" | python3 -c "import sys,json; print(json.load(sys.stdin).get('csrf_token',''))" 2>/dev/null)" || _verifyCsrf=""
                if [[ -n "${_verifyCsrf}" ]]; then
                    typeset _signinResult=''
                    _signinResult="$( QUAY_USER="${QUAY_USER}" QUAY_PASSWORD="${QUAY_PASSWORD}" python3 -c "import json, os; print(json.dumps({'username': os.environ['QUAY_USER'], 'password': os.environ['QUAY_PASSWORD']}))" | curl -fsSL "${quayTlsOpts[@]}" --connect-timeout 15 --max-time 30 -X POST "https://${QUAY_HOST}/api/v1/signin" -H "Content-Type: application/json" -H "X-CSRF-Token: ${_verifyCsrf}" -b "${_verifyCookie}" -c "${_verifyCookie}" -d @- 2>&1)" || _signinResult=""
                    typeset _signinOk=''
                    _signinOk="$(printf '%s' "${_signinResult}" | python3 -c "import sys,json; print(json.load(sys.stdin).get('success',''))" 2>/dev/null)" || _signinOk=""
                    if [[ "${_signinOk}" == "True" ]]; then
                        _verifyOk=true
                        typeset _verifyToken=''
                        _verifyToken="$(printf '%s' "${_signinResult}" | python3 -c "import sys,json; print(json.load(sys.stdin).get('token',''))" 2>/dev/null)" || _verifyToken=""
                        if [[ -n "${_verifyToken}" ]]; then
                            QUAY_TOKEN="${_verifyToken}"
                            ( QUAY_TOKEN="${QUAY_TOKEN}" QUAY_PASSWORD="${QUAY_PASSWORD}" QUAY_NS="${QUAY_NS}" python3 -c "
import base64, json, os
print(json.dumps({
    'apiVersion': 'v1',
    'kind': 'Secret',
    'metadata': {'name': 'quayadmin', 'namespace': os.environ['QUAY_NS']},
    'type': 'Opaque',
    'data': {
        'username': base64.b64encode(b'quayadmin').decode(),
        'password': base64.b64encode(os.environ['QUAY_PASSWORD'].encode()).decode(),
        'token': base64.b64encode(os.environ['QUAY_TOKEN'].encode()).decode(),
    }}))
" | oc apply -f - ) >/dev/null 2>&1 || echo "WARNING: could not persist the quayadmin credential with token after verification; the password is already persisted" >&2
                        fi
                        QUAY_USER="quayadmin"
                        QUAY_PASSWORD="${initPassword}"
                        authOk=true
                        echo "INFO: Quay credential verified via signin; the persisted password was already accepted by Quay" >&2
                    fi
                fi
                rm -f "${_verifyCookie}"
                if [[ "${authOk}" == false ]]; then
                    echo "ERROR: Quay reports already initialized but the persisted credential was not accepted by Quay and the instance needs manual recovery" >&2
                fi
            fi
        fi
        fi
    fi

    export QUAY_USER QUAY_PASSWORD QUAY_TOKEN
    "${xtraceOn}" && set -x

    if [[ "${authOk}" == true ]]; then
        return 0
    fi
    echo "ERROR: Could not obtain Quay credentials from any source" >&2
    return 1
}

# Quay route TLS trust.  Every credential-bearing request in this step runs
# over a connection whose certificate is verified, so the trust anchor is
# resolved before the first such request.  Only cluster state supplies it: the
# certificate the route publishes for QUAY_HOST, certificates the Quay
# operator owns for this QuayRegistry, the ingress CA, and the image's own
# trust store.  Each candidate is proved against the registry endpoint and the
# first that verifies wins.  There is no -k fallback: when no candidate
# verifies the route, the step fails before a password, token or session
# cookie is sent.
typeset quayCaFile=''
typeset -a quayTlsOpts=()
typeset quayCaDir="${_scratchDir}/quay-ca-candidates"
# skopeo cert directory for the push and pull-back: --dest-cert-dir and
# --src-cert-dir ADD this CA to the system trust pool for the endpoint, where
# SSL_CERT_FILE would REPLACE the system trust store entirely and break the
# pull from registry.access.redhat.com on any cluster whose Quay serves a
# private CA.
typeset quaySkopeoCertDir="${_scratchDir}/quay-skopeo-cert-dir"

function ResolveQuayTlsTrust () {
    rm -rf "${quayCaDir}"
    mkdir -p "${quayCaDir}"

    # The route that serves QUAY_HOST: a re-encrypt or edge route carries the
    # certificate the cluster publishes for that host.
    typeset routeCert=''
    routeCert="$(oc get routes -n "${QUAY_NS}" -o json | \
        QUAY_HOST_NAME="${QUAY_HOST}" python3 -c "
import json, os, sys
try:
    items = json.load(sys.stdin).get('items', [])
except Exception:
    items = []
for r in items:
    if ((r.get('spec') or {}).get('host')) != os.environ['QUAY_HOST_NAME']:
        continue
    sys.stdout.write(((r.get('spec') or {}).get('tls') or {}).get('certificate') or '')
    break
")" || routeCert=''
    if [[ -n "${routeCert}" ]]; then
        printf '%s\n' "${routeCert}" > "${quayCaDir}/10-route.pem"
    fi

    # Certificates the Quay operator publishes for this QuayRegistry: any
    # secret it owns that carries a ca.crt, tls.crt or ssl.cert payload, plus
    # the ssl.cert a Quay configured to serve its own TLS keeps in its config
    # secret (spec.configBundleSecret, falling back to spec.configSecret).
    # A Quay that serves its own certificate sits behind a passthrough route,
    # so the route carries no certificate and only these payloads can verify
    # it.  A non-owner secret's ssl.cert is accepted only when the registry's
    # own configuration references that secret: a successful TLS probe proves a
    # candidate verifies the endpoint, not that it is authorized for this
    # registry.  Each candidate is proved against the endpoint below, so
    # widening the sources cannot admit an anchor that does not fit.
    typeset quayRegistryJson=''
    quayRegistryJson="$(oc get quayregistry "${QUAY_REGISTRY}" -n "${QUAY_NS}" -o json 2>&1)" || quayRegistryJson=''
    typeset quayConfigSecret='' quayOwnerUid=''
    typeset _quayRegistryFields=''
    _quayRegistryFields="$(printf '%s' "${quayRegistryJson}" | python3 -c "
import json, sys
try:
    data = json.load(sys.stdin)
except Exception:
    sys.exit(1)
spec = data.get('spec') or {}
config = spec.get('configBundleSecret') or spec.get('configSecret') or ''
uid = (data.get('metadata') or {}).get('uid') or ''
print(config)
print(uid)
" 2>&1)" || _quayRegistryFields=''
    quayConfigSecret="$(printf '%s' "${_quayRegistryFields}" | sed -n '1p')"
    quayOwnerUid="$(printf '%s' "${_quayRegistryFields}" | sed -n '2p')"
    if [[ -z "${quayOwnerUid}" ]]; then
        echo "ERROR: could not read uid for QuayRegistry ${QUAY_REGISTRY} in namespace ${QUAY_NS}; refusing to resolve Quay TLS trust without owner identity" >&2
        return 1
    fi
    oc get secrets -n "${QUAY_NS}" -o json | \
        QUAY_OWNER="${QUAY_REGISTRY}" QUAY_OWNER_UID="${quayOwnerUid}" CA_DIR="${quayCaDir}" \
        QUAY_CONFIG_SECRET="${quayConfigSecret}" python3 -c "
import base64, json, os, sys

try:
    items = json.load(sys.stdin).get('items', [])
except Exception:
    items = []

owner = os.environ['QUAY_OWNER']
owner_uid = os.environ.get('QUAY_OWNER_UID', '')
ca_dir = os.environ['CA_DIR']
config_secret = os.environ.get('QUAY_CONFIG_SECRET', '')
counts = {'20-owned': 0, '25-ssl': 0}


def write(prefix, payload):
    counts[prefix] += 1
    path = os.path.join(ca_dir, '%s-%02d.pem' % (prefix, counts[prefix]))
    with open(path, 'wb') as fh:
        fh.write(payload)


for s in items:
    refs = (s.get('metadata') or {}).get('ownerReferences') or []
    owned = any(r.get('kind') == 'QuayRegistry' and (r.get('name') or '') == owner and (r.get('uid') or '') == owner_uid for r in refs)
    data = s.get('data') or {}
    if not owned:
        # A non-owner secret is only consulted when the registry's own
        # configuration names it as its config secret.
        if config_secret and (s.get('metadata') or {}).get('name') == config_secret \
                and data.get('ssl.cert'):
            write('25-ssl', base64.b64decode(data['ssl.cert']))
        continue
    for key in ('ca.crt', 'tls.crt'):
        if data.get(key):
            write('20-owned', base64.b64decode(data[key]))
    if data.get('ssl.cert'):
        write('25-ssl', base64.b64decode(data['ssl.cert']))
" || true

    # The ingress CA signs route certificates that no operator issued.
    typeset ingressCa=''
    ingressCa="$(oc get configmap default-ingress-cert -n openshift-config-managed -o jsonpath='{.data.ca-bundle\.crt}')" || ingressCa=''
    if [[ -n "${ingressCa}" ]]; then
        printf '%s\n' "${ingressCa}" > "${quayCaDir}/30-ingress.pem"
    fi

    # The image trust store covers a route with a publicly trusted
    # certificate.
    typeset systemBundle=''
    for systemBundle in /etc/pki/tls/certs/ca-bundle.crt /etc/ssl/certs/ca-certificates.crt; do
        if [[ -f "${systemBundle}" ]]; then
            cp "${systemBundle}" "${quayCaDir}/40-system.pem"
            break
        fi
    done

    typeset candidate=''
    typeset probe=''
    for candidate in "${quayCaDir}"/*.pem; do
        [[ -f "${candidate}" ]] || continue
        probe="$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 15 --max-time 30 --cacert "${candidate}" "https://${QUAY_HOST}/v2/")" || probe='000'
        if [[ -n "${probe}" && "${probe}" != '000' ]]; then
            quayCaFile="${candidate}"
            break
        fi
    done
    if [[ -z "${quayCaFile}" ]]; then
        echo "ERROR: no cluster-published certificate verifies the Quay route at ${QUAY_HOST}; refusing to send credentials over unverified TLS" >&2
        return 1
    fi
    quayTlsOpts=( --cacert "${quayCaFile}" )
    # The skopeo trust install is checked explicitly: this function runs
    # inside an `if` condition (errexit suspended), so a failed directory
    # creation or copy must not read as success and break the push later.
    # The file name must carry a .crt suffix: containers/image loads a
    # --dest-cert-dir/--src-cert-dir directory by suffix (*.crt = root CA,
    # *.cert/*.key = client credentials) and ignores anything else.
    rm -rf "${quaySkopeoCertDir}"
    mkdir -p "${quaySkopeoCertDir}" || return 1
    cp "${quayCaFile}" "${quaySkopeoCertDir}/quay-ca.crt" || return 1
    : "INFO: Quay route TLS verified against ${quayCaFile}"
    return 0
}

function PreflightCheck () {
    # Capture the body first, then grep: grep -q closes the pipe on the
    # first match while curl (streaming, --max-time 30) can still be
    # writing, so a direct `curl | grep -q` can fail the pipeline on
    # SIGPIPE under pipefail even when the endpoint answered (the
    # INTEROP-9670 hazard class, fixed repo-wide for `jq | head`).
    typeset probe=''
    if ! probe="$(curl -fsSL "${quayTlsOpts[@]}" --connect-timeout 15 --max-time 30 "https://${QUAY_HOST}/api/v1/discovery")" \
        || ! grep -qi "quay" <<< "${probe}"; then
        echo "ERROR: Quay registry endpoint not reachable" >&2
        return 1
    fi
    true
}

function CreateTestOrg () {
    # Creates the interop-smoke-test organization the push test writes to.
    # A re-run against an existing organization answers with an HTTP error and
    # that does not fail the step, because the organization the push needs is
    # there; every other failure is recorded and reported.  The signin token
    # exchange sets QUAY_TOKEN for downstream use in the current shell (Best
    # Practices exception), so xtrace is disabled once here and restored at
    # each exit below.
    typeset xtraceOn=false
    [[ "${-}" == *x* ]] && xtraceOn=true
    set +x

    # The signin session (cookie jar plus CSRF token) is what authenticates
    # the organization request below, so both outlive the block that creates
    # them and are removed at the single exit of this function.
    typeset cookieFile="${_scratchDir}/quay-cookies.txt"
    typeset csrf=''

    if [[ -z "${QUAY_TOKEN}" && -n "${QUAY_PASSWORD}" ]]; then
        # Password-only auth: exchange the password for a session via the
        # signin endpoint.  The payload is piped in via stdin so the
        # password is never part of the curl argv.
        csrf="$(curl -fsSL "${quayTlsOpts[@]}" --connect-timeout 15 --max-time 30 "https://${QUAY_HOST}/csrf_token" -c "${cookieFile}" | \
            python3 -c "import sys,json; print(json.load(sys.stdin).get('csrf_token',''))")" || csrf=""

        if [[ -n "${csrf}" ]]; then
            typeset signinResult=''
            # The payload is built inside the helper from the environment
            # (the variables are exported above), and piped in via stdin, so
            # the password appears in neither the helper's argv nor the curl
            # command line.
            signinResult="$(python3 -c "
import json, os
print(json.dumps({'username': os.environ['QUAY_USER'], 'password': os.environ['QUAY_PASSWORD']}))
" | curl -fsSL "${quayTlsOpts[@]}" --connect-timeout 15 --max-time 30 -X POST "https://${QUAY_HOST}/api/v1/signin" \
                -H "Content-Type: application/json" \
                -H "X-CSRF-Token: ${csrf}" \
                -b "${cookieFile}" -c "${cookieFile}" \
                -d @-)" || signinResult=""
            # /api/v1/signin answers {"success": true} and sets the session
            # cookie; it does not return a token.  Read the success flag too,
            # and keep the cookie jar for the organization request.
            QUAY_TOKEN="$(printf '%s' "${signinResult}" | \
                python3 -c "import sys,json; print(json.load(sys.stdin).get('token',''))")" || QUAY_TOKEN=""
            export QUAY_TOKEN
            typeset signinOk=''
            signinOk="$(printf '%s' "${signinResult}" | \
                python3 -c "import sys,json; print(json.load(sys.stdin).get('success',''))")" || signinOk=""
            if [[ "${signinOk}" == "True" ]]; then
                # Signin rotates the session CSRF token (Quay replaces it from
                # common_login), so the token read before signin is stale: the
                # organization request below would be rejected with HTTP 403
                # and the push would run without an organization.  Read the
                # token that belongs to the session signin just created, over
                # the same cookie jar, and send that one.
                csrf="$(curl -fsSL "${quayTlsOpts[@]}" --connect-timeout 15 --max-time 30 \
                    -b "${cookieFile}" -c "${cookieFile}" \
                    "https://${QUAY_HOST}/csrf_token" | \
                    python3 -c "import sys,json; print(json.load(sys.stdin).get('csrf_token',''))")" || csrf=""
                if [[ -z "${csrf}" ]]; then
                    echo "ERROR: the CSRF token refresh after signin returned no token; skipping the organization request" >&2
                    RecordResult "${testNamePushPull}" "failed" "Could not refresh the Quay CSRF token after signin; the organization request would send a stale token" "0"
                    rm -f "${cookieFile}"
                    "${xtraceOn}" && set -x
                    return 1
                fi
            else
                echo "WARNING: Quay signin did not report success; the organization request has no session to use" >&2
            fi
        fi
    fi

    if [[ -z "${QUAY_TOKEN}" ]]; then
        echo "WARNING: No Quay token available; org creation may fail" >&2
    fi

    typeset -a orgPayloadOpts=( -H "Content-Type: application/json"
        -d '{"name":"interop-smoke-test","email":"interop-test@example.com"}' )
    # The organization request is reported, not swallowed: the response body
    # and the HTTP status are both kept, so a rejected request cannot continue
    # as a success and leave the push lane without an organization.  The body
    # of a rejected request names the rejection, so this request fails with
    # --fail-with-body (never -f, which drops it) and -w keeps the status.
    typeset orgRaw=''
    typeset orgResponse=''
    typeset orgHttp='000'
    typeset -i orgRc=0
    if [[ -z "${QUAY_TOKEN}" && -f "${cookieFile}" && -n "${csrf}" ]]; then
        # Password-only signin produced a session, not a token: send the
        # session cookie and the CSRF token refreshed for that session,
        # otherwise this request goes out with an empty bearer header and the
        # push below has no organization.
        orgRaw="$(curl -sSL --fail-with-body "${quayTlsOpts[@]}" --connect-timeout 15 --max-time 60 -X POST \
            -w '\n%{http_code}' \
            "https://${QUAY_HOST}/api/v1/organization/" \
            -b "${cookieFile}" \
            -H "X-CSRF-Token: ${csrf}" \
            "${orgPayloadOpts[@]}")" || orgRc=$?
    else
        # The bearer token is handed to curl through a process-substitution
        # config, so it never appears in the curl argv. set +x disables xtrace
        # inside the substitution to prevent the token from being traced to STDERR.
        orgRaw="$(curl -sSL --fail-with-body "${quayTlsOpts[@]}" --connect-timeout 15 --max-time 60 -X POST \
            -w '\n%{http_code}' \
            "https://${QUAY_HOST}/api/v1/organization/" \
            --config <(set +x; printf 'header = "Authorization: Bearer %s"\n' "${QUAY_TOKEN}") \
            "${orgPayloadOpts[@]}")" || orgRc=$?
    fi
    typeset -a orgRawLines=()
    mapfile -t orgRawLines <<< "${orgRaw}"
    typeset -i orgLineCount=${#orgRawLines[@]}
    if (( orgLineCount > 0 )) && [[ "${orgRawLines[orgLineCount-1]}" =~ ^[0-9]{3}$ ]]; then
        orgHttp="${orgRawLines[orgLineCount-1]}"
        orgResponse="$(printf '%s\n' "${orgRawLines[@]:0:orgLineCount-1}")"
    else
        orgResponse="${orgRaw}"
    fi

    # Quay's organization-creation endpoint answers 201 with the bare body
    # "Created"; a 2xx status is the success signal, and anything else falls
    # into the readback below.
    if (( orgRc != 0 )) || [[ ! "${orgHttp}" =~ ^2[0-9]{2}$ ]]; then
        # A re-run against an existing organization answers with an HTTP
        # error, and that must not fail the step: the organization the push
        # needs is already there.  Read it back instead of matching error
        # text, so only a genuinely missing organization is reported.
        typeset orgPresentHttp=''
        if [[ -z "${QUAY_TOKEN}" && -f "${cookieFile}" && -n "${csrf}" ]]; then
            orgPresentHttp="$(curl -sSL "${quayTlsOpts[@]}" --connect-timeout 15 --max-time 30 -o /dev/null \
                -w '%{http_code}' \
                -b "${cookieFile}" \
                "https://${QUAY_HOST}/api/v1/organization/interop-smoke-test")" || orgPresentHttp=''
        else
            orgPresentHttp="$(curl -sSL "${quayTlsOpts[@]}" --connect-timeout 15 --max-time 30 -o /dev/null \
                -w '%{http_code}' \
                --config <(set +x; printf 'header = "Authorization: Bearer %s"\n' "${QUAY_TOKEN}") \
                "https://${QUAY_HOST}/api/v1/organization/interop-smoke-test")" || orgPresentHttp=''
        fi
        if [[ "${orgPresentHttp}" != "200" ]]; then
            typeset orgError=''
            orgError="$(printf '%s' "${orgResponse}" | \
                python3 -c "import sys,json; d=json.load(sys.stdin); print(d.get('error') or d.get('error_message') or d.get('message') or '')")" || orgError=''
            echo "ERROR: organization creation failed (http ${orgHttp}, curl rc=${orgRc}${orgError:+: ${orgError}}); the push test has no organization" >&2
            RecordResult "${testNamePushPull}" "failed" "Could not create the interop-smoke-test organization (http ${orgHttp}, curl rc=${orgRc}): ${orgError:-the response carried no error field}" "0"
            rm -f "${cookieFile}"
            "${xtraceOn}" && set -x
            return 1
        fi
        echo "INFO: organization interop-smoke-test already exists; continuing without creating it" >&2
    fi
    rm -f "${cookieFile}"

    "${xtraceOn}" && set -x
    true
}

################################################################################
# Test Case 1: Push and pull image via Quay route
################################################################################
function RunPushPull () {
    typeset testName="${testNamePushPull}"
    typeset -i start=0 elapsed=0
    start=$(date +%s)

    typeset pushTarget="${QUAY_HOST}/interop-smoke-test/ubi-smoke:${imageTag}"
    typeset pushRepo="${QUAY_HOST}/interop-smoke-test/ubi-smoke"
    typeset digestFile="${_scratchDir}/quay-push.digest"
    typeset authFile="${_scratchDir}/quay-auth.json"

    # The credential check and the auth file are handled inside subshells
    # with xtrace disabled (Best Practices secret handling): the values
    # are never expanded in a trace.  skopeo reads the auth file, so no
    # credential appears in the command lines either.
    if ! ( set +x
           [[ -n "${QUAY_TOKEN}" || -n "${QUAY_PASSWORD}" ]]
         ); then
        elapsed=$(( $(date +%s) - start ))
        RecordResult "${testName}" "failed" "No valid Quay authentication token or password available" "${elapsed}"
        return 1
    fi

    ( set +x
      typeset registryAuth=''
      if [[ -n "${QUAY_TOKEN}" ]]; then
          registryAuth="$(printf '%s' "\$oauthtoken:${QUAY_TOKEN}" | base64 -w0)"
      else
          registryAuth="$(printf '%s' "${QUAY_USER}:${QUAY_PASSWORD}" | base64 -w0)"
      fi
      printf '{"auths":{"%s":{"auth":"%s"}}}\n' "${QUAY_HOST}" "${registryAuth}" >"${authFile}"
    true )

    if ! skopeo copy --dest-tls-verify=true \
        --dest-cert-dir="${quaySkopeoCertDir}" \
        --dest-authfile="${authFile}" \
        --digestfile="${digestFile}" \
        docker://registry.access.redhat.com/ubi9-minimal:latest \
        "docker://${pushTarget}" 2>&1; then
        elapsed=$(( $(date +%s) - start ))
        RecordResult "${testName}" "failed" "skopeo push to Quay failed" "${elapsed}"
        return 1
    fi

    # A pull has to read the layers, not only the manifest and config:
    # `skopeo inspect` stops at the manifest, so a registry that serves
    # manifests but cannot return a layer blob from object storage would
    # still pass.  Copy the image into a local dir transport instead.
    # The manifest digest of the image this run pushed: the ACS scan check
    # anchors on it, so a rerun that overwrites the same tag cannot reuse the
    # previous run's scan evidence.  The digest is taken from the push's
    # digestfile, falling back to an inspect of the tag.
    typeset -g pushedImageDigest=''
    typeset -g pushedImageRef=''
    if [[ -f "${digestFile}" ]]; then
        pushedImageDigest="$(tr -d ' \t\r\n' < "${digestFile}" 2>/dev/null || true)"
        pushedImageDigest="$(printf '%s' "${pushedImageDigest}" | tr -d '[:space:]')"
    fi
    if [[ -z "${pushedImageDigest}" ]]; then
        pushedImageDigest="$(skopeo inspect --tls-verify=true \
            --cert-dir="${quaySkopeoCertDir}" \
            --authfile="${authFile}" \
            --format '{{.Digest}}' "docker://${pushTarget}")" || pushedImageDigest=''
    fi
    if [[ -n "${pushedImageDigest}" ]]; then
        pushedImageRef="${pushRepo}@${pushedImageDigest}"
    else
        pushedImageRef="${pushTarget}"
    fi
    typeset pullDir="${_scratchDir}/quay-pull-verify"
    rm -rf "${pullDir}"
    typeset pullSrcRef="docker://${pushTarget}"
    if [[ -n "${pushedImageDigest}" ]]; then
        pullSrcRef="docker://${pushRepo}@${pushedImageDigest}"
    fi
    if ! skopeo copy --src-tls-verify=true \
        --src-cert-dir="${quaySkopeoCertDir}" \
        --src-authfile="${authFile}" \
        "${pullSrcRef}" \
        "dir:${pullDir}"; then
        elapsed=$(( $(date +%s) - start ))
        RecordResult "${testName}" "failed" "Image layers not pullable from Quay after push" "${elapsed}"
        return 1
    fi

    elapsed=$(( $(date +%s) - start ))
    RecordResult "${testName}" "passed" "" "${elapsed}"
    true
}

################################################################################
# Test Case 2: Verify ODF object storage integration
################################################################################
function RunOdfStorageCheck () {
    typeset testName="${testNameOdf}"
    typeset -i start=0 elapsed=0
    start=$(date +%s)

    # Both readiness checks below are waits, not samples: a fresh ODF install
    # answers the first query long before NooBaa reports Ready or the Quay OBC
    # binds.  The NooBaa CR can still be under creation on a fresh install, and
    # a plain condition wait fails fast on NotFound (Best Practices), so await
    # its creation first.
    if ! oc wait noobaa/noobaa -n openshift-storage --for=create --timeout=2m; then
        elapsed=$(( $(date +%s) - start ))
        RecordResult "${testName}" "failed" "NooBaa noobaa object not found in namespace openshift-storage within 2 minutes" "${elapsed}"
        return 1
    fi
    if ! oc wait noobaa/noobaa -n openshift-storage \
        --for=jsonpath='{.status.phase}'=Ready --timeout=10m; then
        typeset noobaaPhase=''
        noobaaPhase=$(oc get noobaa noobaa -n openshift-storage \
            -o jsonpath='{.status.phase}' 2>&1) || noobaaPhase="unknown"
        elapsed=$(( $(date +%s) - start ))
        RecordResult "${testName}" "failed" "NooBaa noobaa in namespace openshift-storage did not reach phase Ready within 10 minutes (observed phase: ${noobaaPhase:-not set})" "${elapsed}"
        return 1
    fi

    typeset obcJson=''
    if ! obcJson=$(oc get objectbucketclaim -n "${QUAY_NS}" -o json 2>&1); then
        elapsed=$(( $(date +%s) - start ))
        RecordResult "${testName}" "failed" "Failed to list ObjectBucketClaims in namespace ${QUAY_NS}: ${obcJson}" "${elapsed}"
        return 1
    fi

    # Helper exit codes are branched on: 0 is "claim picked", 1 is the
    # expected "no matching claim", any other is a helper error and must
    # not read as absence.  The helper's stderr stays out of the picked
    # name: stdout is consumed as a resource name only on success and is
    # validated before it reaches `oc wait`.
    # The claim has to belong to the discovered QuayRegistry: a claim whose
    # owner reference names another QuayRegistry is never picked, and the
    # name-prefix fallback applies only to claims without a QuayRegistry
    # owner reference (otherwise another registry's claim in the same
    # namespace would be waited on and reported as this registry's ODF
    # integration).
    typeset quayObc='' obcPickErr=''
    typeset -i obcPickRc=0
    typeset obcErrFile=''
    if ! obcErrFile="$(mktemp "${_scratchDir}/ote-obc-pick.XXXXXX")"; then
        elapsed=$(( $(date +%s) - start ))
        RecordResult "${testName}" "failed" "helper error: mktemp failed" "${elapsed}"
        return 1
    fi
    quayObc=$(printf '%s' "${obcJson}" | \
        python3 -c "
import sys, json, os, traceback
registry = os.environ.get('QUAY_REGISTRY', '')
try:
    data = json.load(sys.stdin)
except Exception:
    traceback.print_exc()
    sys.exit(2)
owned = []
hinted = []
for item in data.get('items', []):
    meta = item.get('metadata') or {}
    name = meta.get('name') or ''
    if not name:
        continue
    refs = [r for r in (meta.get('ownerReferences') or [])
            if r.get('kind') == 'QuayRegistry']
    bound = ((item.get('status') or {}).get('phase') == 'Bound')
    if refs:
        # An owner reference decides ownership outright: only the registry
        # it names may pick the claim, a name prefix never overrides it.
        if registry and any(r.get('name') == registry for r in refs):
            owned.append((0 if bound else 1, name))
    elif registry and name.startswith(registry + '-'):
        # No owner reference: the name prefix is the only hint.
        hinted.append((0 if bound else 1, name))
pick = sorted(owned) or sorted(hinted)
if pick:
    print(pick[0][1])
    sys.exit(0)
sys.exit(1)
" 2>"${obcErrFile}") || obcPickRc=$?
    obcPickErr="$(cat "${obcErrFile}" 2>/dev/null || true)"
    rm -f "${obcErrFile}"

    if (( obcPickRc != 0 && obcPickRc != 1 )); then
        elapsed=$(( $(date +%s) - start ))
        RecordResult "${testName}" "failed" "Could not select a Quay ObjectBucketClaim in namespace ${QUAY_NS} (helper error: ${obcPickErr:-<no stderr>})" "${elapsed}"
        return 1
    fi
    if (( obcPickRc == 1 )); then
        elapsed=$(( $(date +%s) - start ))
        RecordResult "${testName}" "failed" "No ObjectBucketClaim found in Quay namespace ${QUAY_NS}" "${elapsed}"
        return 1
    fi
    if [[ ! "${quayObc}" =~ ^[A-Za-z0-9._-]+$ ]]; then
        elapsed=$(( $(date +%s) - start ))
        RecordResult "${testName}" "failed" "The selected ObjectBucketClaim name is not a valid resource name: ${quayObc}" "${elapsed}"
        return 1
    fi

    if ! oc wait "objectbucketclaim/${quayObc}" -n "${QUAY_NS}" \
        --for=jsonpath='{.status.phase}'=Bound --timeout=10m; then
        typeset obcPhase=''
        obcPhase=$(oc get objectbucketclaim "${quayObc}" -n "${QUAY_NS}" \
            -o jsonpath='{.status.phase}' 2>&1) || obcPhase="unknown"
        elapsed=$(( $(date +%s) - start ))
        RecordResult "${testName}" "failed" "ObjectBucketClaim ${quayObc} in namespace ${QUAY_NS} did not reach phase Bound within 10 minutes (observed phase: ${obcPhase:-not set})" "${elapsed}"
        return 1
    fi

    typeset obcScName=''
    if ! obcScName="$(oc get obc "${quayObc}" -n "${QUAY_NS}" -o jsonpath='{.spec.storageClassName}' 2>&1)"; then
        elapsed=$(( $(date +%s) - start ))
        RecordResult "${testName}" "failed" "Could not read storageClassName for OBC ${quayObc}: ${obcScName}" "${elapsed}"
        return 1
    fi
    if [[ -z "${obcScName}" ]]; then
        elapsed=$(( $(date +%s) - start ))
        RecordResult "${testName}" "failed" "Could not read storageClassName for OBC ${quayObc}: empty" "${elapsed}"
        return 1
    fi
    typeset obcProvisioner=''
    if ! obcProvisioner="$(oc get sc "${obcScName}" -o jsonpath='{.provisioner}' 2>&1)"; then
        elapsed=$(( $(date +%s) - start ))
        RecordResult "${testName}" "failed" "Could not read provisioner for StorageClass ${obcScName}: ${obcProvisioner}" "${elapsed}"
        return 1
    fi
    if [[ "${obcProvisioner}" != openshift-storage.* ]]; then
        elapsed=$(( $(date +%s) - start ))
        RecordResult "${testName}" "failed" "ODF provisioner mismatch for OBC ${quayObc}: StorageClass ${obcScName} has provisioner ${obcProvisioner:-<empty>}, expected openshift-storage.*" "${elapsed}"
        return 1
    fi

    typeset obJson=''
    if ! obJson=$(oc get objectbucket -o json 2>&1); then
        elapsed=$(( $(date +%s) - start ))
        RecordResult "${testName}" "failed" "Failed to list ObjectBuckets: ${obJson}" "${elapsed}"
        return 1
    fi

    typeset obName='' obPickErr=''
    typeset -i obPickRc=0
    typeset obErrFile=''
    if ! obErrFile="$(mktemp "${_scratchDir}/ote-ob-pick.XXXXXX")"; then
        elapsed=$(( $(date +%s) - start ))
        RecordResult "${testName}" "failed" "helper error: mktemp failed" "${elapsed}"
        return 1
    fi
    obName=$(printf '%s' "${obJson}" | \
        python3 -c "
import sys, json, traceback
obc_name, obc_ns = sys.argv[1], sys.argv[2]
try:
    data = json.load(sys.stdin)
except Exception:
    traceback.print_exc()
    sys.exit(2)
for item in data.get('items', []):
    ref = item.get('spec', {}).get('claimRef', {})
    if ref.get('name') == obc_name and ref.get('namespace') == obc_ns:
        print(item['metadata']['name'])
        sys.exit(0)
sys.exit(1)
" "${quayObc}" "${QUAY_NS}" 2>"${obErrFile}") || obPickRc=$?
    obPickErr="$(cat "${obErrFile}" 2>/dev/null || true)"
    rm -f "${obErrFile}"

    if (( obPickRc != 0 && obPickRc != 1 )); then
        elapsed=$(( $(date +%s) - start ))
        RecordResult "${testName}" "failed" "Could not resolve the ObjectBucket for Quay OBC ${quayObc} (helper error: ${obPickErr:-<no stderr>})" "${elapsed}"
        return 1
    fi
    if (( obPickRc == 1 )); then
        elapsed=$(( $(date +%s) - start ))
        RecordResult "${testName}" "failed" "No ObjectBucket found for Quay OBC ${quayObc}" "${elapsed}"
        return 1
    fi
    if [[ ! "${obName}" =~ ^[A-Za-z0-9._-]+$ ]]; then
        elapsed=$(( $(date +%s) - start ))
        RecordResult "${testName}" "failed" "The resolved ObjectBucket name is not a valid resource name: ${obName}" "${elapsed}"
        return 1
    fi

    typeset pvcJson=''
    if ! pvcJson=$(oc get pvc -n "${QUAY_NS}" -o json 2>&1); then
        elapsed=$(( $(date +%s) - start ))
        RecordResult "${testName}" "failed" "Failed to list PVCs: ${pvcJson}" "${elapsed}"
        return 1
    fi

    # Only PVCs that belong to the selected QuayRegistry: an unbound PVC of
    # another registry in the same namespace must not fail this row.  A PVC
    # with a QuayRegistry owner reference belongs to the registry it names;
    # the name prefix is a fallback only for PVCs without one.
    typeset unboundPvcs=''
    unboundPvcs=$(printf '%s' "${pvcJson}" | QUAY_REGISTRY="${QUAY_REGISTRY}" python3 -c "
import sys, json, os
try:
    data = json.load(sys.stdin)
except Exception:
    sys.exit(1)
registry = os.environ.get('QUAY_REGISTRY', '')
unbound = []
for i in data.get('items', []):
    meta = i.get('metadata') or {}
    name = meta.get('name') or ''
    refs = [r for r in (meta.get('ownerReferences') or [])
            if r.get('kind') == 'QuayRegistry']
    if refs:
        if not (registry and any(r.get('name') == registry for r in refs)):
            continue
    elif not (registry and name.startswith(registry + '-')):
        continue
    if (i.get('status') or {}).get('phase') != 'Bound':
        unbound.append(name)
print(' '.join(unbound))
") || { elapsed=$(( $(date +%s) - start )); RecordResult "${testName}" "failed" "PVC filter script error" "${elapsed}"; return 1; }

    if [[ -n "${unboundPvcs}" ]]; then
        elapsed=$(( $(date +%s) - start ))
        RecordResult "${testName}" "failed" "Unbound Quay PVCs: ${unboundPvcs}" "${elapsed}"
        return 1
    fi

    elapsed=$(( $(date +%s) - start ))
    RecordResult "${testName}" "passed" "" "${elapsed}"
    true
}

################################################################################
# Test Case 3: ACS scan of pushed Quay image
################################################################################
# Configure ACS to verify the Quay registry certificate instead of storing an
# integration that disables verification.  The RHACS operator Central CR
# accepts additional trusted root CAs (spec.tls.additionalCAs) that Central
# and Scanner use for outgoing connections, so the Quay CA that
# ResolveQuayTlsTrust proved against the registry endpoint is installed there
# (idempotently) before the integration is registered with insecure: False.
# When the CA cannot be installed (no Central CR, patch or rollout failure)
# the check fails: an unverifiable Quay must not become an insecure
# integration.
function ConfigureAcsQuayTrust () {
    typeset acsHost="${1}"
    typeset centralName=''
    centralName="$(oc get central -n stackrox -o jsonpath='{.items[0].metadata.name}')" || centralName=''
    if [[ -z "${centralName}" ]]; then
        echo "ERROR: no Central CR found in namespace stackrox; cannot add the Quay CA to the ACS trust configuration" >&2
        return 1
    fi
    typeset caPem=''
    caPem="$(cat "${quayCaFile}")" || {
        echo "ERROR: could not read the Quay CA ${quayCaFile}" >&2
        return 1
    }

    # Build the patch from a fresh read: keep every additional CA already
    # configured, add or refresh the quay-interop-ca entry.  Exit 3 means the
    # entry is already present verbatim, so no patch and no rollout is needed.
    # The patch carries the resourceVersion it was built from as a JSON-patch
    # test operation: if a concurrent reconciliation changed the Central CR
    # between the read and the patch, the test fails and the read is retried
    # instead of silently overwriting the concurrent change.
    # Generation baseline of the Central Deployment, read before the patch
    # below changes the Central CR: reading it after the patch could already
    # hold the new generation, and the wait would never observe a move.
    typeset -i centralGenBefore=0
    centralGenBefore="$(oc get deployment central -n stackrox -o jsonpath='{.metadata.generation}')" || centralGenBefore=0

    typeset patchJson=''
    typeset -i buildRc=0
    typeset -i buildAttempt=0
    for (( buildAttempt = 1; buildAttempt <= 3; ++buildAttempt )); do
        patchJson=''
        buildRc=0
        typeset buildErrFile=''
        buildErrFile="${_scratchDir}/quay-trust-build-${buildAttempt}.err"
        patchJson="$( { oc get central "${centralName}" -n stackrox -o json | CA_PEM="${caPem}" python3 -c "
import json, os, sys, traceback
try:
    cr = json.load(sys.stdin)
except Exception:
    traceback.print_exc()
    sys.exit(1)
cas = ((cr.get('spec') or {}).get('tls') or {}).get('additionalCAs') or []
entry = {'name': 'quay-interop-ca', 'content': os.environ['CA_PEM']}
if any(c.get('name') == entry['name'] and c.get('content') == entry['content'] for c in cas):
    sys.exit(3)
kept = [c for c in cas if c.get('name') != entry['name']]
kept.append(entry)
ops = [{'op': 'test', 'path': '/metadata/resourceVersion',
        'value': (cr.get('metadata') or {}).get('resourceVersion', '')}]
# JSON-patch add needs the parent path to exist: create the missing
# intermediate objects explicitly.
if ((cr.get('spec') or {}).get('tls')) is None:
    ops.append({'op': 'add', 'path': '/spec/tls', 'value': {'additionalCAs': kept}})
elif 'additionalCAs' not in ((cr.get('spec') or {}).get('tls') or {}):
    ops.append({'op': 'add', 'path': '/spec/tls/additionalCAs', 'value': kept})
else:
    ops.append({'op': 'replace', 'path': '/spec/tls/additionalCAs', 'value': kept})
print(json.dumps(ops))
" ; } 2>"${buildErrFile}")" || buildRc=$?
        if (( buildRc == 3 )); then
            rm -f "${buildErrFile}"
            break
        fi
        if (( buildRc == 0 )) && [[ -n "${patchJson}" ]]; then
            rm -f "${buildErrFile}"
        else
            typeset buildErr=''
            buildErr="$(cat "${buildErrFile}" 2>/dev/null || true)"
            echo "ERROR: could not build the Central trust patch (rc=${buildRc}): ${buildErr:-<no stderr>}" >&2
            rm -f "${buildErrFile}"
            return 1
        fi
        typeset patchErrFile=''
        patchErrFile="${_scratchDir}/quay-trust-patch-${buildAttempt}.err"
        typeset -i patchRc=0
        oc patch central "${centralName}" -n stackrox --type json -p "${patchJson}" 2>"${patchErrFile}" || patchRc=$?
        if (( patchRc == 0 )); then
            rm -f "${patchErrFile}"
            break
        fi
        typeset patchErr=''
        patchErr="$(cat "${patchErrFile}" 2>/dev/null || true)"
        if grep -q "the object has been modified" <<< "${patchErr}" || { grep -q "resourceVersion" <<< "${patchErr}" && { grep -q "testing value" <<< "${patchErr}" || grep -q "Invalid value" <<< "${patchErr}"; }; }; then
            if (( buildAttempt == 3 )); then
                echo "ERROR: the Central trust patch kept conflicting with concurrent updates (3 attempts)" >&2
                rm -f "${patchErrFile}"
                return 1
            fi
            echo "WARNING: the Central CR changed while the trust patch was built; retrying (attempt ${buildAttempt}/3)" >&2
            rm -f "${patchErrFile}"
            sleep 5
        else
            echo "ERROR: failed to patch Central trust configuration (rc=${patchRc}): ${patchErr:-<no stderr>}" >&2
            rm -f "${patchErrFile}"
            return 1
        fi
    done

    if [[ -n "${patchJson}" ]] && (( buildRc != 3 )); then
        # The operator applies the CR change to the Central Deployment
        # asynchronously: until it does, the Deployment generation is
        # unchanged and `oc rollout status` would report the old ReplicaSet
        # as complete.  The generation baseline was recorded above, before
        # the JSON patch changed the CR; wait for the generation to move
        # (and for the observed generation to catch up) before checking the
        # rollout.
        typeset -i genWaits=0 maxGenWaits=30
        typeset -i centralGenNow=0 centralObservedGen=0
        while (( genWaits < maxGenWaits )); do
            centralGenNow="$(oc get deployment central -n stackrox -o jsonpath='{.metadata.generation}')" || centralGenNow=0
            centralObservedGen="$(oc get deployment central -n stackrox -o jsonpath='{.status.observedGeneration}')" || centralObservedGen=0
            if (( centralGenNow > centralGenBefore && centralObservedGen >= centralGenNow )); then
                break
            fi
            genWaits=$(( genWaits + 1 ))
            sleep 10
        done
        if (( genWaits >= maxGenWaits )); then
            echo "ERROR: the Central deployment did not pick up the trust configuration change within $((maxGenWaits * 10 / 60)) minutes (generation stayed at ${centralGenBefore})" >&2
            return 1
        fi
    else
        : "INFO: Quay CA already present in the Central trust configuration"
    fi
    # The readiness checks run in both cases: a rollout that was interrupted
    # leaves the CA in the CR but not yet applied to the workloads.
    if ! oc rollout status deployment/central -n stackrox --timeout=300s; then
        echo "ERROR: Central did not roll out after the trust configuration change" >&2
        return 1
    fi
    oc rollout status deployment/scanner -n stackrox --timeout=300s || \
        echo "WARNING: scanner deployment did not report a completed rollout (absent or renamed); the scan may fail TLS verification" >&2
    typeset -i pingAttempts=0 maxPing=30
    while (( pingAttempts < maxPing )); do
        curl -fsS "${acsTlsOpts[@]}" --connect-timeout 5 --max-time 10 \
            "https://${acsHost}/v1/ping" >/dev/null 2>&1 && break
        pingAttempts=$((pingAttempts + 1))
        sleep 10
    done
    if (( pingAttempts >= maxPing )); then
        echo "ERROR: Central did not answer /v1/ping within $((maxPing * 10 / 60)) minutes after the trust rollout" >&2
        return 1
    fi
    true
}

function RegisterQuayInAcs () {
    typeset acsHost="${1}"
    # Runs in a subshell with xtrace disabled: the registration payload
    # embeds the Quay credentials, and the ACS admin password is read
    # from the ephemeral file into a process-substitution curl config, so
    # neither appears in a trace or in argv.
    ( set +x
      typeset response=''
      if ! response=$(curl -fsSL "${acsTlsOpts[@]}" --connect-timeout 15 --max-time 60 \
          --config <(printf 'user = "admin:%s"\n' "$(cat "${acsPassFile}")") \
          "https://${acsHost}/v1/imageintegrations"); then
          echo "ERROR: Failed to query ACS image integrations" >&2
          exit 1
      fi

      # An existing integration is reused only when its endpoint matches the
      # discovered registry exactly (same host and port after normalizing the
      # scheme): a substring match would treat an integration for
      # mirror-quay.example.test as one for quay.example.test.  Exit 3 marks
      # an existing integration that disables certificate verification: it is
      # updated in place to a verified one.
      typeset existing=''
      typeset -i existingRc=0
      existing=$(printf '%s' "${response}" | QUAY_HOST="${QUAY_HOST}" python3 -c "
import sys, json, os, traceback
from urllib.parse import urlsplit

def norm(endpoint):
    if '://' not in endpoint:
        endpoint = 'https://' + endpoint
    parsed = urlsplit(endpoint)
    return (parsed.hostname or '').lower(), parsed.port

want = norm(os.environ['QUAY_HOST'])
try:
    data = json.load(sys.stdin)
except Exception:
    traceback.print_exc()
    sys.exit(2)
for i in data.get('integrations', []):
    docker = i.get('docker') or {}
    if norm(docker.get('endpoint', '')) == want and i.get('name') == 'interop-quay-smoke':
        print(i['id'])
        sys.exit(0 if not docker.get('insecure') else 3)
sys.exit(1)
" 2>/dev/null) || existingRc=$?
      if (( existingRc == 2 )); then
          echo "ERROR: Could not parse the ACS image integrations response" >&2
          exit 1
      fi
      # Trust is reconciled before an integration is stored or reused: if the
      # Quay CA rotated, the already-registered secure integration would
      # otherwise keep scanning against an old CA.  The reconciliation is a
      # no-op (no patch, no rollout) when the CA entry already matches.
      if ! ConfigureAcsQuayTrust "${acsHost}"; then
          echo "ERROR: could not configure ACS to verify the Quay certificate" >&2
          exit 1
      fi

      typeset regUser='' regPass=''
      if [[ -n "${QUAY_TOKEN}" ]]; then
          regUser="\$oauthtoken"
          regPass="${QUAY_TOKEN}"
      else
          regUser="${QUAY_USER}"
          regPass="${QUAY_PASSWORD}"
      fi

      # The registration credentials reach the helper through its environment
      # and the payload reaches curl on stdin, so the values appear in neither
      # the helper's argv nor the curl command line.
      typeset regPayload=''
      regPayload=$(QUAY_REG_USER="${regUser}" QUAY_REG_PASSWORD="${regPass}" python3 -c "
import json, os
payload = {
    'name': 'interop-quay-smoke',
    'type': 'docker',
    'categories': ['REGISTRY'],
    'docker': {
        'endpoint': os.environ['QUAY_HOST'],
        'username': os.environ['QUAY_REG_USER'],
        'password': os.environ['QUAY_REG_PASSWORD'],
        'insecure': False
    },
    # False: the integration test runs, so a scan request that succeeds
    # proves the TLS-verified path to Quay works; a broken trust
    # configuration fails the request instead of producing results.
    'skipTestIntegration': False
}
print(json.dumps(payload))
")

      # A matching secure integration is re-put with the integration test
      # enabled: reuse must prove the current Quay trust and credentials,
      # not assume the registration from an earlier run still verifies.
      if (( existingRc == 0 )); then
          typeset reusePayload=''
          reusePayload=$(printf '%s' "${regPayload}" | QUAY_INTEGRATION_ID="${existing}" python3 -c "
import json, os, sys
payload = json.load(sys.stdin)
payload['id'] = os.environ['QUAY_INTEGRATION_ID']
print(json.dumps(payload))
") || exit 1
          typeset -i reuseRc=0
          printf '%s' "${reusePayload}" | curl -fsSL "${acsTlsOpts[@]}" --connect-timeout 15 --max-time 60 \
              --config <(printf 'user = "admin:%s"\n' "$(cat "${acsPassFile}")") \
              -X PUT "https://${acsHost}/v1/imageintegrations/${existing}" \
              -H "Content-Type: application/json" \
              -d @- >/dev/null || reuseRc=$?
          if (( reuseRc != 0 )); then
              echo "ERROR: the existing Quay integration ${existing} failed its integration test; the Quay trust or credentials are broken" >&2
              exit 1
          fi
          : "INFO: Reused the existing Quay integration and verified its Quay trust"
          exit 0
      fi

      # An existing insecure integration is updated in place (PUT): deleting
      # first would leave the cluster without an integration when Central
      # refuses the replacement.
      typeset -i regRc=0
      if (( existingRc == 3 )); then
          regPayload=$(printf '%s' "${regPayload}" | QUAY_INTEGRATION_ID="${existing}" python3 -c "
import json, os, sys
payload = json.load(sys.stdin)
payload['id'] = os.environ['QUAY_INTEGRATION_ID']
print(json.dumps(payload))
") || exit 1
          regRc=0
          printf '%s' "${regPayload}" | curl -fsSL "${acsTlsOpts[@]}" --connect-timeout 15 --max-time 60 \
              --config <(printf 'user = "admin:%s"\n' "$(cat "${acsPassFile}")") \
              -X PUT "https://${acsHost}/v1/imageintegrations/${existing}" \
              -H "Content-Type: application/json" \
              -d @- >/dev/null || regRc=$?
          if (( regRc != 0 )); then
              echo "ERROR: Failed to update the existing Quay integration ${existing} to a verified one; the previous integration is left in place" >&2
              exit 1
          fi
          : "INFO: Updated the existing Quay integration to a verified one"
          exit 0
      fi

      typeset regCode=""
      regCode=$(printf '%s' "${regPayload}" | curl -s "${acsTlsOpts[@]}" -o /dev/null -w '%{http_code}' \
          --connect-timeout 15 --max-time 60 \
          -X POST "https://${acsHost}/v1/imageintegrations" \
          --config <(printf 'user = "admin:%s"\n' "$(cat "${acsPassFile}")") \
          -H "Content-Type: application/json" \
          -d @-) || regCode="000"
      if [[ "${regCode}" != 2* ]]; then
          echo "ERROR: Failed to register Quay in ACS (HTTP ${regCode})" >&2
          exit 1
      fi

      : "INFO: Registered Quay as ACS image integration"
    )
}

function RequestAcsScan () {
    typeset acsHost="${1}" imageName="${2}" reqTimeout="${3:-60}"
    if ! [[ "${reqTimeout}" =~ ^[0-9]+$ ]]; then
        reqTimeout=60
    fi
    if (( reqTimeout <= 0 )); then
        echo "WARNING: ACS scan request skipped: no time remains in the polling phase" >&2
        return 1
    fi
    if (( reqTimeout > 60 )); then
        reqTimeout=60
    fi
    # Runs in a subshell with xtrace disabled; the ACS admin password is
    # read from the ephemeral file into a process-substitution curl
    # config (never in a trace or in argv).
    ( set +x
      typeset scanPayload=''
      scanPayload=$(python3 -c "
import json, sys
payload = {'imageName': sys.argv[1], 'force': True}
print(json.dumps(payload))
" "${imageName}")

      typeset scanCode=""
      scanCode=$(curl -s "${acsTlsOpts[@]}" -o /dev/null -w '%{http_code}' \
          --connect-timeout 15 --max-time "${reqTimeout}" \
          -X POST "https://${acsHost}/v1/images/scan" \
          --config <(printf 'user = "admin:%s"\n' "$(cat "${acsPassFile}")") \
          -H "Content-Type: application/json" \
          -d "${scanPayload}") || scanCode="000"
      if [[ "${scanCode}" != 2* ]]; then
          echo "ERROR: ACS scan request failed (HTTP ${scanCode})" >&2
          exit 1
      fi

      : "INFO: Requested ACS scan for pushed image"
    )
}

function RunAcsScan () {
    typeset testName="${testNameAcs}"
    typeset -i start=0 elapsed=0
    start=$(date +%s)

    typeset acsHost=''
    # Only an explicit not-found may record the ACS test as skipped: a route
    # read that fails on a timeout or an authorization error leaves the
    # deployment state unknown, and treating it as absent would let the step
    # pass without scanning an installed ACS.
    typeset -i routeRc=0
    acsHost="$(oc get route -n stackrox central -o jsonpath='{.spec.host}' --ignore-not-found)" || routeRc=$?
    if (( routeRc != 0 )); then
        elapsed=$(( $(date +%s) - start ))
        RecordResult "${testName}" "failed" "Could not read the Central route (rc=${routeRc}); the ACS deployment state is unknown, so the scan cannot be classified as skipped" "${elapsed}"
        return 1
    fi
    if [[ -z "${acsHost}" ]]; then
        elapsed=$(( $(date +%s) - start ))
        RecordResult "${testName}" "skipped" "ACS not deployed (Central route not found)" "${elapsed}"
        return 0
    fi

    # The ACS admin password is required once Central is deployed: an
    # unreadable or empty credential is a broken deployment, not an absent one,
    # and must not turn the ACS test into a successful skip.
    typeset -i passRc=0
    ( set +x
      oc get secret -n stackrox central-htpasswd -o jsonpath='{.data.password}' | base64 -d >"${acsPassFile}"
    ) || passRc=$?
    if (( passRc != 0 )) || [[ ! -s "${acsPassFile}" ]]; then
        elapsed=$(( $(date +%s) - start ))
        rm -f "${acsPassFile}"
        RecordResult "${testName}" "failed" "ACS Central is deployed but its admin credential (secret stackrox/central-htpasswd) could not be read (rc=${passRc}); the scan cannot run" "${elapsed}"
        return 1
    fi

    typeset pushTarget="${QUAY_HOST}/interop-smoke-test/ubi-smoke:${imageTag}"
    typeset pushRepo="${QUAY_HOST}/interop-smoke-test/ubi-smoke"
    if [[ -z "${pushedImageDigest:-}" ]]; then
        elapsed=$(( $(date +%s) - start ))
        RecordResult "${testName}" "failed" "Could not read the digest of the pushed image ${pushTarget}; the ACS scan match cannot be anchored to this run's image" "${elapsed}"
        return 1
    fi
    # Use the immutable digest reference for scan and verification.
    typeset scanTarget="${pushRepo}@${pushedImageDigest}"
    if [[ -n "${pushedImageRef:-}" ]]; then
        scanTarget="${pushedImageRef}"
    fi

    # TLS verification for the ACS Central API.  The admin credential, and the
    # Quay credential carried in the registration body, are only ever sent
    # over a connection whose certificate is verified: resolve a CA that
    # checks the Central route before the first such request, trying Central's
    # own serving CA (the central route terminates TLS in the pod, so the
    # client sees Central's certificate rather than a router certificate), the
    # ingress router CA, and the service CA bundle mounted in the pod (pattern
    # from interop-opp-must-gather-acs).  There is deliberately no -k
    # fallback: an unverifiable route is recorded failed and no credential is
    # sent.
    # Declared here so the helper functions called below (dynamic scoping)
    # share the same options.
    typeset centralCa=''
    centralCa="$(oc get secret central-tls -n stackrox -o jsonpath='{.data.ca\.pem}' | base64 -d)" || centralCa=''
    typeset -a acsCaCandidates=()
    if [[ -n "${centralCa}" ]]; then
        printf '%s\n' "${centralCa}" > "${_scratchDir}/acs-central-ca.crt"
        acsCaCandidates+=( "${_scratchDir}/acs-central-ca.crt" )
    fi
    typeset ingressCaBundle=''
    ingressCaBundle="$(oc get configmap default-ingress-cert -n openshift-config-managed -o jsonpath='{.data.ca-bundle\.crt}')" || ingressCaBundle=''
    if [[ -n "${ingressCaBundle}" ]]; then
        printf '%s\n' "${ingressCaBundle}" > "${_scratchDir}/acs-ingress-ca.crt"
        acsCaCandidates+=( "${_scratchDir}/acs-ingress-ca.crt" )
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
        elapsed=$(( $(date +%s) - start ))
        RecordResult "${testName}" "failed" "Could not verify the ACS Central route certificate for ${acsHost} with Central's serving CA (secret stackrox/central-tls), the ingress router CA or the service CA bundle; refusing to send the admin credential over unverified TLS" "${elapsed}"
        rm -f "${acsPassFile}" "${_scratchDir}/acs-ingress-ca.crt" "${_scratchDir}/acs-central-ca.crt"
        return 1
    fi
    typeset -a acsTlsOpts=( --cacert "${acsCaFile}" )

    if ! RegisterQuayInAcs "${acsHost}"; then
        elapsed=$(( $(date +%s) - start ))
        RecordResult "${testName}" "failed" "Failed to register Quay in ACS" "${elapsed}"
        return 1
    fi
    typeset -i attempts=0 maxAttempts=40 retryInterval=15
    typeset -i waitMinutes=$(( maxAttempts * retryInterval / 60 ))
    # One wall-clock deadline for the whole polling phase: the attempts and
    # sleeps alone are reported as ${waitMinutes} minutes, but the queries
    # (30s each) and the rescan requests (60s each) can add far more, so the
    # phase is stopped at the deadline and the elapsed time is recorded.
    typeset -i acsPollDeadline=$(( $(date +%s) + maxAttempts * retryInterval ))
    typeset -i acsScanRequestedAt=0
    acsScanRequestedAt=$(date +%s)
    typeset -i acsScanFirstRequestedAt=0
    acsScanFirstRequestedAt="${acsScanRequestedAt}"
    # A scan result is only attributable to this run's TLS-verified
    # integration after at least one scan request from this run succeeded;
    # a fresh timestamp alone could come from a scan another trigger
    # produced.
    typeset -i acsScanRequestOk=0
    # The freshness floor is the FIRST SUCCESSFUL request time, not the first
    # attempt: a record refreshed by another trigger between a failed
    # request and a later successful one must not pass the floor. The floor
    # base is the SEND time of the first successful request: the scan a
    # request triggers is stamped at or after ACS receives it, so a
    # response-time base would falsely reject the scan the request itself
    # produced, while a send-time base with a small skew tolerance rejects
    # everything refreshed before the request was sent.
    typeset -i acsScanFirstSuccessSentAt=0
    typeset -i _initialRemaining=$(( acsPollDeadline - $(date +%s) ))
    typeset -i _initialReqTimeout=60
    (( _initialRemaining < _initialReqTimeout )) && _initialReqTimeout="${_initialRemaining}"
    typeset -i _initialSentAt=0
    _initialSentAt=$(date +%s)
    if RequestAcsScan "${acsHost}" "${scanTarget}" "${_initialReqTimeout}"; then
        acsScanRequestOk=1
        acsScanFirstSuccessSentAt="${_initialSentAt}"
    else
        typeset -i _postReqRemaining=$(( acsPollDeadline - $(date +%s) ))
        if (( _postReqRemaining <= 0 )) || (( attempts >= maxAttempts )); then
            elapsed=$(( $(date +%s) - start ))
            RecordResult "${testName}" "failed" "ACS scan request failed" "${elapsed}"
            return 1
        fi
        echo "WARNING: initial ACS scan request failed; proceeding to polling loop, a later rescan will retry the request" >&2
    fi
    typeset -i answeredAttempts=0
    typeset lastQueryError=''
    typeset -i staleCount=0
    typeset lastStaleScanTime=''
    typeset -i lastStaleRequiredFloor=0

    while (( attempts < maxAttempts )); do
        typeset scanResult='' scanErrFile="${_scratchDir}/acs-query.err"
        typeset -i scanRc=0
        typeset -i pollRemaining=$(( acsPollDeadline - $(date +%s) ))
        if (( pollRemaining <= 0 )); then
            : "ACS polling phase deadline reached"
            break
        fi
        typeset -i queryMaxTime=30
        (( pollRemaining < queryMaxTime )) && queryMaxTime="${pollRemaining}"
        scanResult="$(
            set +x
            curl -fsSL "${acsTlsOpts[@]}" --connect-timeout 15 --max-time "${queryMaxTime}" \
                --config <(printf 'user = "admin:%s"\n' "$(cat "${acsPassFile}")") \
                "https://${acsHost}/v1/images?query=Image:${scanTarget}" 2>"${scanErrFile}"
        )" || scanRc=$?

        # The helper answers 0 (image present), 1 (image absent) or anything
        # else (helper or parse failure).  A failure must not read as "ACS did
        # not detect the image", so the three outcomes are tracked apart.
        # parseRc starts at 2: a helper that neither succeeds nor reports a
        # status is a failure, not an answered query.
        typeset -i parseRc=2
        typeset matchedImageId=''
        if (( scanRc == 0 )); then
            parseRc=0
            matchedImageId="$(printf '%s' "${scanResult}" | PUSHED_IMAGE_DIGEST="${pushedImageDigest}" python3 -c "
import sys, json
try:
    data = json.load(sys.stdin)
except Exception:
    sys.exit(2)
import os
digest = os.environ.get('PUSHED_IMAGE_DIGEST', '')
images = data.get('images') or []
for img in images:
    if digest and not (img.get('id') == digest or digest in (img.get('name') or '')):
        continue
    if isinstance(img.get('cves'), int):
        print(img.get('id') or '')
        sys.exit(0)
sys.exit(1)
" )" || parseRc=$?
            if (( parseRc == 0 )) && [[ -z "${matchedImageId}" ]]; then
                parseRc=2
            fi
        fi

        if (( scanRc == 0 && parseRc == 0 )); then
            typeset -i requiredFloor=$(( acsScanFirstSuccessSentAt - 2 ))
            typeset detailResult='' detailErrFile="${_scratchDir}/acs-image-detail.err"
            typeset -i detailRc=0
            typeset -i detailRemaining=$(( acsPollDeadline - $(date +%s) ))
            if (( detailRemaining <= 0 )); then
                lastQueryError="polling deadline reached before freshness check for ${matchedImageId}"
                if (( attempts % 8 == 0 )); then
                    echo "WARNING: ACS polling deadline reached before freshness check for ${matchedImageId}: ${lastQueryError}" >&2
                fi
            else
                typeset -i detailMaxTime=30
                (( detailRemaining < detailMaxTime )) && detailMaxTime="${detailRemaining}"
                detailResult="$(
                    set +x
                    curl -fsSL "${acsTlsOpts[@]}" --connect-timeout 15 --max-time "${detailMaxTime}" \
                        --config <(printf 'user = "admin:%s"\n' "$(cat "${acsPassFile}")") \
                        "https://${acsHost}/v1/images/${matchedImageId}" 2>"${detailErrFile}"
                )" || detailRc=$?
                if (( detailRc == 0 )); then
                    typeset -i freshRc=2
                    typeset freshScanTime=''
                    freshScanTime="$(printf '%s' "${detailResult}" | SCAN_FLOOR="${requiredFloor}" python3 -c "
import json, sys, os, traceback
from datetime import datetime, timezone
try:
    data = json.load(sys.stdin)
except Exception:
    traceback.print_exc()
    sys.exit(2)
scan = data.get('scan') or {}
scanTime = scan.get('scanTime') or data.get('scanTime') or ''
if not scanTime:
    print('missing scanTime', file=sys.stderr)
    sys.exit(2)
ts = scanTime.strip()
if ts.endswith('Z'):
    ts = ts[:-1] + '+00:00'
try:
    dt = datetime.fromisoformat(ts)
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=timezone.utc)
    epoch = int(dt.timestamp())
except Exception:
    traceback.print_exc()
    sys.exit(2)
floor = int(os.environ.get('SCAN_FLOOR', '0'))
if epoch >= floor:
    print(scanTime)
    sys.exit(0)
else:
    print(scanTime)
    sys.exit(1)
" 2>"${detailErrFile}")" || freshRc=$?
                    if (( freshRc == 0 )) && (( acsScanRequestOk )); then
                        elapsed=$(( $(date +%s) - start ))
                        RecordResult "${testName}" "passed" "" "${elapsed}"
                        return 0
                    elif (( freshRc == 0 )); then
                        staleCount=$(( staleCount + 1 ))
                        echo "INFO: ACS image ${matchedImageId} has a fresh scanTime ${freshScanTime} but no scan request from this run has succeeded yet; waiting for a successful request" >&2
                    elif (( freshRc == 1 )); then
                        staleCount=$(( staleCount + 1 ))
                        lastStaleScanTime="${freshScanTime}"
                        lastStaleRequiredFloor="${requiredFloor}"
                        echo "INFO: ACS image ${matchedImageId} scanTime ${freshScanTime} is before required floor ${requiredFloor} (first successful request sent ${acsScanFirstSuccessSentAt} minus 2s tolerance); waiting for fresh scan" >&2
                    else
                        lastQueryError="$(cat "${detailErrFile}" 2>/dev/null || true)"
                        if [[ -z "${lastQueryError}" ]]; then
                            lastQueryError="freshness check helper exited ${freshRc} without error output"
                        fi
                        if (( attempts % 8 == 0 )); then
                            echo "WARNING: ACS image freshness check failed on attempt ${attempts} of ${maxAttempts}: ${lastQueryError}" >&2
                        fi
                    fi
                else
                    lastQueryError="$(cat "${detailErrFile}" 2>/dev/null || true)"
                    if [[ -z "${lastQueryError}" ]]; then
                        lastQueryError="curl exited ${detailRc} without error output (detail fetch for ${matchedImageId})"
                    fi
                    if (( attempts % 8 == 0 )); then
                        echo "WARNING: ACS image detail query failed on attempt ${attempts} of ${maxAttempts}: ${lastQueryError}" >&2
                    fi
                fi
            fi
        elif (( scanRc == 0 && parseRc == 1 )); then
            answeredAttempts=$(( answeredAttempts + 1 ))
        else
            lastQueryError=$(cat "${scanErrFile}") || lastQueryError=''
            if [[ -z "${lastQueryError}" ]]; then
                if (( scanRc != 0 )); then
                    lastQueryError="curl exited ${scanRc} without error output"
                else
                    lastQueryError="helper exited ${parseRc} without error output"
                fi
            fi
            if (( attempts % 8 == 0 )); then
                echo "WARNING: ACS image query failed on attempt ${attempts} of ${maxAttempts}: ${lastQueryError}" >&2
            fi
        fi

        if (( attempts % 4 == 3 )); then
            typeset -i _rescanRemaining=$(( acsPollDeadline - $(date +%s) ))
            typeset -i _nextAttempt=$(( attempts + 1 ))
            if (( _nextAttempt < maxAttempts )) && (( _rescanRemaining > 10 )); then
                typeset -i _rescanTimeout=60
                typeset -i _rescanBudget=$(( _rescanRemaining - 10 ))
                (( _rescanBudget < _rescanTimeout )) && _rescanTimeout="${_rescanBudget}"
                typeset -i _rescanSentAt=0
                _rescanSentAt=$(date +%s)
                if RequestAcsScan "${acsHost}" "${scanTarget}" "${_rescanTimeout}"; then
                    acsScanRequestOk=1
                    if (( acsScanFirstSuccessSentAt == 0 )); then
                        acsScanFirstSuccessSentAt="${_rescanSentAt}"
                    fi
                fi
                acsScanRequestedAt=$(date +%s)
            elif (( _nextAttempt < maxAttempts )); then
                : "ACS polling phase has too little time left for a rescan; skipping it so a query can still run"
            else
                : "ACS polling phase attempt limit reached; skipping final rescan"
                break
            fi
        fi

        attempts=$((attempts + 1))
        typeset -i _sleepCheckRemaining=$(( acsPollDeadline - $(date +%s) ))
        if (( attempts >= maxAttempts )) || (( _sleepCheckRemaining <= 0 )); then
            : "ACS polling phase deadline reached or attempt budget exhausted; skipping sleep"
            break
        fi
        typeset -i sleepRemaining=$(( acsPollDeadline - $(date +%s) ))
        if (( sleepRemaining <= 0 )); then
            : "ACS polling phase deadline reached"
            break
        fi
        typeset -i _queryReserve=10
        typeset -i _maxSleepWithReserve=$(( sleepRemaining - _queryReserve ))
        if (( _maxSleepWithReserve <= 0 )); then
            : "ACS polling phase has no time for a sleep that preserves a query window; proceeding to the next query"
            continue
        fi
        (( sleepRemaining > _maxSleepWithReserve )) && sleepRemaining="${_maxSleepWithReserve}"
        (( sleepRemaining > retryInterval )) && sleepRemaining="${retryInterval}"
        sleep "${sleepRemaining}"
    done

    elapsed=$(( $(date +%s) - start ))
    if (( acsScanRequestOk == 0 )); then
        RecordResult "${testName}" "failed" "No scan request from this run succeeded within ${waitMinutes} minutes (last error: ${lastQueryError:-unknown}); a matching result could not be attributed to the TLS-verified Quay integration" "${elapsed}"
    elif (( staleCount > 0 )); then
        typeset floorIso=''
        floorIso="$(date -u -d "@${lastStaleRequiredFloor}" +"%Y-%m-%dT%H:%M:%SZ" 2>/dev/null || printf '%s' "${lastStaleRequiredFloor}")"
        RecordResult "${testName}" "failed" "ACS scan is stale: scanTime ${lastStaleScanTime} is before required floor ${floorIso} (epoch ${lastStaleRequiredFloor}, first successful request sent ${acsScanFirstSuccessSentAt} minus 2s tolerance); no fresh scan appeared within ${waitMinutes} minutes (${staleCount} stale results)" "${elapsed}"
    elif (( answeredAttempts == 0 )); then
        RecordResult "${testName}" "failed" "ACS never answered the image query within ${waitMinutes} minutes (last error: ${lastQueryError:-unknown}); this is a query failure, not a missing image" "${elapsed}"
    else
        RecordResult "${testName}" "failed" "ACS did not detect pushed image within ${waitMinutes} minutes (${answeredAttempts} answered queries)" "${elapsed}"
    fi
    return 1
}

################################################################################
# Main execution
################################################################################

function Main () {
    # python3 carries every JSON filter in this step: without it the
    # discovery and polling helpers cannot tell "absent" from "broken", so
    # fail hard here instead of degrading into a false green.
    if ! command -v python3 >/dev/null 2>&1; then
        echo "FATAL: python3 is required for the Quay, ODF and ACS checks but is not installed in this image" >&2
        for t in "${allTests[@]}"; do
            RecordResult "${t}" "failed" "python3 not available in the step image"
        done
        exit 1
    fi

    typeset -i discoverRc=0
    DiscoverQuay || discoverRc=$?
    if (( discoverRc == 1 )); then
        for t in "${allTests[@]}"; do
            RecordResult "${t}" "skipped" "Quay not deployed"
        done
        # 200 is the adapter's skip signal: an absent Quay is a skip, not a
        # pass, even though every row is skipped and the report is complete.
        exit 200
    elif (( discoverRc != 0 )); then
        for t in "${allTests[@]}"; do
            RecordResult "${t}" "failed" "Quay discovery failed (rc=${discoverRc})"
        done
        exit 1
    fi
    if ! ResolveQuayTlsTrust; then
        for t in "${allTests[@]}"; do
            RecordResult "${t}" "failed" "Quay route TLS could not be verified; no credential was sent"
        done
        exit 1
    fi
    if ! GetQuayAuth; then
        for t in "${allTests[@]}"; do
            RecordResult "${t}" "failed" "Quay credential retrieval failed"
        done
        exit 1
    fi
    if ! PreflightCheck; then
        echo "FATAL: Quay not reachable; skipping all tests" >&2
        RecordResult "${testNamePushPull}" "failed" "Quay registry discovery endpoint not reachable"
        RecordResult "${testNameOdf}" "skipped" "Skipped: Quay preflight (discovery endpoint) failed"
        RecordResult "${testNameAcs}" "skipped" "Skipped: Quay preflight (discovery endpoint) failed"
        exit 1
    fi
    # The organization request is what makes the push target writable, so a
    # recorded organization failure is why the push lane is skipped: running
    # the push would only overwrite that reason with a symptom of it.
    typeset -i orgRc=0
    CreateTestOrg || orgRc=$?

    typeset -i status=0 pushPassed=0
    if (( orgRc == 0 )); then
        RunPushPull && pushPassed=1 || status=1
    else
        status=1
    fi
    RunOdfStorageCheck || status=1
    if (( pushPassed )); then
        RunAcsScan || status=1
    else
        RecordResult "${testNameAcs}" "skipped" "Skipped: push-pull test failed; no image available to scan"
    fi

    exit "${status}"
}

Main "$@"


true

true
