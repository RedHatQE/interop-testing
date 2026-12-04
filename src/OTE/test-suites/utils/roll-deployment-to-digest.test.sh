#!/bin/bash
# Regression test for RollDeploymentToDigest (sourced from
# roll-deployment-to-digest.sh), running against a mock oc so no cluster is
# needed.
#
# The case this guards against: a rebuild completes while a pod from the
# previous build is still running, and the fixture Deployment pins a
# floating tag with no image-change trigger, so nothing replaces the running
# pod on its own.  The roll must be initiated explicitly (oc set image with
# the digest-pinned reference) and the ready pods must then be verified to
# run the selected digest, with the image reference read from the same pods
# snapshot.
#
# Usage: bash roll-deployment-to-digest.test.sh
# Exits 0 when every case passes, 1 otherwise.

set -uo pipefail

typeset _testDir=''
_testDir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=roll-deployment-to-digest.sh
source "${_testDir}/roll-deployment-to-digest.sh"

if ! command -v python3 1>/dev/null 2>&1; then
    echo "ERROR: python3 is required to run this test" >&2
    exit 1
fi

typeset -i _failures=0
_report () {
    if (( $1 == 0 )); then
        printf 'PASS %s\n' "$2"
    else
        printf 'FAIL %s: %s\n' "$2" "$3"
        _failures=$(( _failures + 1 ))
    fi
}
_assert_eq () {
    typeset _actual="$1"
    typeset _expected="$2"
    typeset _name="$3"
    if [[ "${_actual}" == "${_expected}" ]]; then
        _report 0 "${_name}"
    else
        _report 1 "${_name}" "expected [${_expected}], got [${_actual}]"
    fi
}

typeset _tmp=''
_tmp="$(mktemp -d /tmp/roll-deployment-to-digest.test.XXXXXX)" || exit 1
trap 'rm -rf "${_tmp}"' EXIT
mkdir -p "${_tmp}/bin"

typeset -r OLD_DIGEST='sha256:0011223344556677889900aabbccddeeff00112233445566778899aabbccddee'
typeset -r NEW_DIGEST='sha256:ffddeeff00112233445566778899aabbccddeeff00112233445566778899aabb'
typeset -r REPO='quay.example.com/openshift_e2e-opp/httpd-example'
typeset -r PORT_REPO='registry.example.com:5000/openshift_e2e-opp/httpd-example'

# Mock oc: the deployment and pods responses live in ${_tmp}, every
# invocation is appended to ${_tmp}/oc.log, and `set image` flips the pods
# from the old digest to the new one (the rebuild landed while the old pod
# kept running).  OC_MOCK_FAIL_SET_IMAGE=1 makes `set image` fail, and
# OC_MOCK_NO_FLIP=1 keeps the pods on the old digest after the roll.
cat > "${_tmp}/bin/oc" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >> "${_tmp}/oc.log"
case "\$1 \$2" in
  'get deployment')
    cat "${_tmp}/deployment.json"
    ;;
  'set image')
    if [[ -n "\${OC_MOCK_FAIL_SET_IMAGE:-}" ]]; then
        echo 'mock oc: set image failed' >&2
        exit 3
    fi
    if [[ -z "\${OC_MOCK_NO_FLIP:-}" ]]; then
        printf 'new' > "${_tmp}/pods-state"
    fi
    exit 0
    ;;
  'rollout status')
    exit 0
    ;;
  'get pods')
    if [[ "\$(cat "${_tmp}/pods-state")" == 'new' ]]; then
        cat "${_tmp}/pods-new.json"
    else
        cat "${_tmp}/pods-old.json"
    fi
    ;;
  *)
    echo "mock oc: unexpected arguments: \$*" >&2
    exit 9
    ;;
esac
EOF
chmod +x "${_tmp}/bin/oc"

# The fixture Deployment: a floating tag, no image-change trigger.  The
# registry-port variant reuses the same mock with a different repository.
_write_deployment () {
    cat > "${_tmp}/deployment.json" <<EOF
{
  "spec": {
    "selector": {"matchLabels": {"app": "httpd-example"}},
    "template": {"spec": {"containers": [
      {"name": "httpd-example", "image": "${1}:latest"}
    ]}}
  }
}
EOF
}
_write_pods () {
    # One ready Running pod on digest ${1}, reporting image reference ${2}.
    cat > "${_tmp}/pods-${3}.json" <<EOF
{
  "items": [{
    "metadata": {"name": "httpd-example-1", "labels": {"app": "httpd-example"}},
    "status": {
      "phase": "Running",
      "containerStatuses": [{
        "name": "httpd-example",
        "image": "${2}",
        "imageID": "${2%@*}@${1}",
        "ready": true
      }]
    }
  }]
}
EOF
}

export PATH="${_tmp}/bin:${PATH}"

################################################################################
# Case 1: rebuild completed while a pod of the previous build kept running.
# The roll is initiated explicitly and the ready pod is verified.
################################################################################
_write_deployment "${REPO}"
_write_pods "${OLD_DIGEST}" "${REPO}:latest" old
_write_pods "${NEW_DIGEST}" "${REPO}@${NEW_DIGEST}" new
printf 'old' > "${_tmp}/pods-state"
: > "${_tmp}/oc.log"

typeset -i rc1=0
RollDeploymentToDigest e2e-opp httpd-example "${NEW_DIGEST}" 120 || rc1=$?
_assert_eq "${rc1}" 0 'case1: rebuild with existing pod rolls and verifies (rc)'
_assert_eq "${ROLLED_DIGEST:-}" "${NEW_DIGEST}" 'case1: verified digest is the selected build digest'
_assert_eq "${ROLLED_IMAGE:-}" "${REPO}@${NEW_DIGEST}" 'case1: image reference comes from the pods snapshot'
_assert_eq "$(grep -c '^set image deployment/httpd-example -n e2e-opp httpd-example='"${REPO}"'@'"${NEW_DIGEST}"'$' "${_tmp}/oc.log")" 1 'case1: deployment rolled to the digest-pinned reference explicitly'
_assert_eq "$(grep -c '^rollout status deployment/httpd-example -n e2e-opp --timeout=120s$' "${_tmp}/oc.log")" 1 'case1: rollout completion waited for with the given budget'

################################################################################
# Case 2: the roll cannot be initiated; the failure names the operation.
################################################################################
: > "${_tmp}/oc.log"
rc2=0
OC_MOCK_FAIL_SET_IMAGE=1 RollDeploymentToDigest e2e-opp httpd-example "${NEW_DIGEST}" 120 || rc2=$?
_assert_eq "${rc2}" 1 'case2: failed oc set image fails the roll (rc)'
_assert_eq "$(grep -c 'set image' "${_tmp}/oc.log")" 1 'case2: the roll was attempted'
if [[ "${rollFailureMsg:-}" == *'oc set image'* ]]; then
    _report 0 'case2: failure message names the failed operation'
else
    _report 1 'case2: failure message names the failed operation' "got [${rollFailureMsg:-}]"
fi

################################################################################
# Case 3: the rollout reports completion but the ready pod still runs the
# previous build's digest; the verification must reject it.
################################################################################
printf 'old' > "${_tmp}/pods-state"
: > "${_tmp}/oc.log"
typeset -i rc3=0
OC_MOCK_NO_FLIP=1 RollDeploymentToDigest e2e-opp httpd-example "${NEW_DIGEST}" 120 || rc3=$?
_assert_eq "${rc3}" 1 'case3: stale running digest fails the verification (rc)'
if [[ "${rollFailureMsg:-}" == *"run digest ${OLD_DIGEST}"* ]]; then
    _report 0 'case3: failure message names the stale running digest'
else
    _report 1 'case3: failure message names the stale running digest' "got [${rollFailureMsg:-}]"
fi

################################################################################
# Case 4: a registry host with a port is not mistaken for a tag when the
# pinned reference is derived.
################################################################################
_write_deployment "${PORT_REPO}"
printf 'old' > "${_tmp}/pods-state"
_write_pods "${OLD_DIGEST}" "${PORT_REPO}:latest" old
_write_pods "${NEW_DIGEST}" "${PORT_REPO}@${NEW_DIGEST}" new
: > "${_tmp}/oc.log"
typeset -i rc4=0
RollDeploymentToDigest e2e-opp httpd-example "${NEW_DIGEST}" 120 || rc4=$?
_assert_eq "${rc4}" 0 'case4: registry port preserved in the pinned reference (rc)'
_assert_eq "${ROLLED_IMAGE:-}" "${PORT_REPO}@${NEW_DIGEST}" 'case4: pinned reference keeps the registry port'

if (( _failures == 0 )); then
    printf 'All roll-deployment-to-digest regression cases passed.\n'
    exit 0
fi
printf '%s regression case(s) failed.\n' "${_failures}" >&2
exit 1
