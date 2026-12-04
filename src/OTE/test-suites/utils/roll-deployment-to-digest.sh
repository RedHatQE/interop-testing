#!/bin/bash
# Roll a Deployment to a specific image digest and verify the ready pods.
#
# Sourced library, not a command: the scenario runners source this file and
# call RollDeploymentToDigest.  The regression test
# roll-deployment-to-digest.test.sh, placed beside this file, exercises the
# function against a mock oc and covers the rebuild-with-an-existing-pod
# case this helper exists for: the fixture Deployment pins a floating tag
# with no image-change trigger, so a completed rebuild never replaces the
# running pod on its own and the roll has to be initiated explicitly.
#
# Usage: RollDeploymentToDigest <namespace> <deployment> <selectedDigest> <timeoutSeconds>
#
# The application container is the deployment's first container.  The pinned
# reference is derived from that container's current image reference with its
# tag (or digest) replaced by <selectedDigest>, so the roll stays inside the
# repository the deployment already pulls from.  On success the function
# returns 0 and sets:
#   ROLLED_DIGEST  the digest the ready pods were verified to run
#   ROLLED_IMAGE   the image reference reported by those same ready pods
# Both values come from one pods snapshot, so the pair cannot describe two
# deployment revisions.  On failure the function returns nonzero and sets
# rollFailureMsg to the reason.

RollDeploymentToDigest () {
    typeset rollNs="$1"
    typeset rollDeployment="$2"
    typeset rollSelectedDigest="$3"
    typeset -i rollTimeoutSeconds="$4"

    # Read the application container, its current image reference and the
    # pod selector from one deployment response, so the roll and the
    # verification describe the same object.
    typeset rollFacts=''
    rollFacts="$(oc get deployment "${rollDeployment}" -n "${rollNs}" --request-timeout=60s -o json | python3 -c "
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
")" || rollFacts=''
    if [[ -z "${rollFacts}" ]]; then
        typeset -g rollFailureMsg="Could not read the container, image reference or pod selector of deployment ${rollNs}/${rollDeployment}"
        printf '%s\n' "ERROR: ${rollFailureMsg}" >&2
        return 1
    fi
    typeset rollImage=''
    typeset rollContainer=''
    typeset rollSelector=''
    IFS=$'\t' read -r rollImage rollContainer rollSelector <<< "${rollFacts}"

    # Derive the digest-pinned reference from the current reference: an
    # existing digest is dropped, and a tag is stripped only from the last
    # path segment, so a registry port is never mistaken for a tag.
    typeset rollPinnedImage="${rollImage%%@*}"
    typeset rollLastSegment="${rollPinnedImage##*/}"
    if [[ "${rollLastSegment}" == *:* ]]; then
        rollPinnedImage="${rollPinnedImage%:*}"
    fi
    rollPinnedImage="${rollPinnedImage}@${rollSelectedDigest}"

    # Initiate the roll explicitly: without an image-change trigger nothing
    # else replaces the running pod after a rebuild.
    if ! oc set image "deployment/${rollDeployment}" -n "${rollNs}" "${rollContainer}=${rollPinnedImage}" 1>/dev/null; then
        typeset -g rollFailureMsg="Rolling deployment ${rollNs}/${rollDeployment} to ${rollPinnedImage} failed (oc set image)"
        printf '%s\n' "ERROR: ${rollFailureMsg}" >&2
        return 1
    fi

    typeset -i rollRolloutRc=0
    oc rollout status "deployment/${rollDeployment}" -n "${rollNs}" --timeout="${rollTimeoutSeconds}s" 1>/dev/null || rollRolloutRc=$?
    if (( rollRolloutRc != 0 )); then
        typeset -g rollFailureMsg="Deployment ${rollNs}/${rollDeployment} did not complete its rollout to ${rollPinnedImage} within ${rollTimeoutSeconds}s (oc rollout status exited ${rollRolloutRc})"
        printf '%s\n' "ERROR: ${rollFailureMsg}" >&2
        return 1
    fi

    # Verify the ready pods run the selected digest, and read the image
    # reference from the same snapshot: the digest proves which build is
    # running, the reference anchors the downstream ACS match on this
    # deployment's image.  Terminating pods are excluded because Kubernetes
    # removes them from the Deployment replica counts before they exit.
    typeset rollSnapshot=''
    rollSnapshot="$(oc get pods -n "${rollNs}" -l "${rollSelector}" --request-timeout=60s -o json | python3 -c "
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
        if not containerStatus.get('ready'):
            continue
        match = re.search(r'sha256:[0-9a-f]{64}', containerStatus.get('imageID') or '')
        if match:
            digests.add(match.group(0))
            images.add(containerStatus.get('image') or '')
sys.stdout.write('\n'.join(sorted(digests)))
sys.stdout.write('\n@@REF@@\n')
sys.stdout.write(next(iter(images)) if len(images) == 1 else '')
" "${rollContainer}")" || rollSnapshot=''
    typeset rollDigestList=''
    typeset rollImageRef=''
    rollDigestList="$(printf '%s\n' "${rollSnapshot%%@@REF@@*}" | sed '/^$/d')"
    rollImageRef="$(printf '%s\n' "${rollSnapshot##*@@REF@@}" | sed '/^$/d')"
    typeset -i rollDigestCount=0
    rollDigestCount=$(printf '%s\n' "${rollDigestList}" | sed '/^$/d' | wc -l)
    if (( rollDigestCount == 0 )); then
        typeset -g rollFailureMsg="No ready pod of deployment ${rollNs}/${rollDeployment} reports an image digest after the rollout to ${rollPinnedImage}"
        printf '%s\n' "ERROR: ${rollFailureMsg}" >&2
        return 1
    fi
    if (( rollDigestCount > 1 )); then
        typeset -g rollFailureMsg="The ready pods of deployment ${rollNs}/${rollDeployment} report ${rollDigestCount} different image digests (${rollDigestList//$'\n'/ }) after the rollout to ${rollPinnedImage}"
        printf '%s\n' "ERROR: ${rollFailureMsg}" >&2
        return 1
    fi
    if [[ "${rollDigestList}" != "${rollSelectedDigest}" ]]; then
        typeset -g rollFailureMsg="The ready pods of deployment ${rollNs}/${rollDeployment} run digest ${rollDigestList} after the rollout, not the selected digest ${rollSelectedDigest}"
        printf '%s\n' "ERROR: ${rollFailureMsg}" >&2
        return 1
    fi
    if [[ -z "${rollImageRef}" ]]; then
        typeset -g rollFailureMsg="Could not read a consistent image reference for the ready pods running digest ${rollSelectedDigest} in deployment ${rollNs}/${rollDeployment}"
        printf '%s\n' "ERROR: ${rollFailureMsg}" >&2
        return 1
    fi

    # Set for the caller (sourced library): shellcheck cannot see the
    # consumer of these globals.
    # shellcheck disable=SC2034
    typeset -g ROLLED_DIGEST="${rollDigestList}"
    # shellcheck disable=SC2034
    typeset -g ROLLED_IMAGE="${rollImageRef}"
    return 0
}
