#!/bin/bash
# ODF is ready when StorageCluster status.phase is Ready and the virtualization
# StorageClass exists with a provisioner and is not being deleted.
# SPOKE_INDEX, when set, checks that spoke via SHARED_DIR. Unset checks the hub KUBECONFIG.
# Hub-spoke creates this StorageClass on the hub and spoke-1 after CNV is installed.
# Spoke-to-spoke creates it on spoke-1 and spoke-2.
# Exit 0 pass, 1 fail, 2 skip. Does not print kubeconfigs, tokens, or passwords.
set -euo pipefail
shopt -s inherit_errexit

storageClusterName="${ODF_STORAGE_CLUSTER_NAME:-ocs-storagecluster}"
storageNamespace="${ODF_INSTALL_NAMESPACE:-openshift-storage}"
virtStorageClass="${ODF_VIRT_STORAGE_CLASS:-ocs-storagecluster-ceph-rbd-virtualization}"

# Resolve the target before xtrace so the kubeconfig path is not logged.
targetKubeconfig=''
if [[ -n "${SPOKE_INDEX:-}" ]]; then
  if [[ -n "${SHARED_DIR:-}" && -r "${SHARED_DIR}/managed-cluster-kubeconfig-${SPOKE_INDEX}" ]]; then
    targetKubeconfig="${SHARED_DIR}/managed-cluster-kubeconfig-${SPOKE_INDEX}"
  elif [[ "${SPOKE_INDEX}" == '1' && -n "${SHARED_DIR:-}" && -r "${SHARED_DIR}/managed-cluster-kubeconfig" ]]; then
    targetKubeconfig="${SHARED_DIR}/managed-cluster-kubeconfig"
  else
    printf 'ERROR: Spoke kubeconfig not found for index %s\n' "${SPOKE_INDEX}" >&2
    exit 2
  fi
elif [[ -z "${KUBECONFIG:-}" || ! -r "${KUBECONFIG}" ]]; then
  printf 'KUBECONFIG not set, skipping\n' >&2
  exit 2
else
  targetKubeconfig="${KUBECONFIG}"
fi
export KUBECONFIG="${targetKubeconfig}"

set -x

if ! oc get crd storageclusters.ocs.openshift.io 1>/dev/null 2>&1; then
  printf 'WARN: StorageCluster CRD is not installed\n' >&2
  exit 2
fi

typeset phase=''
if ! phase="$(oc get "storagecluster/${storageClusterName}" -n "${storageNamespace}" \
  -o jsonpath='{.status.phase}')"; then
  printf 'WARN: StorageCluster %s not found in %s\n' "${storageClusterName}" "${storageNamespace}" >&2
  exit 2
fi
if [[ "${phase}" != 'Ready' ]]; then
  printf 'FAIL: StorageCluster %s phase is %s, expected Ready\n' "${storageClusterName}" "${phase:-missing}" >&2
  exit 1
fi

typeset provisioner='' deletionTimestamp=''
if ! provisioner="$(oc get "storageclass/${virtStorageClass}" \
  -o jsonpath='{.provisioner}')"; then
  printf 'FAIL: StorageClass %s is not available\n' "${virtStorageClass}" >&2
  exit 1
fi
deletionTimestamp="$(oc get "storageclass/${virtStorageClass}" \
  -o jsonpath='{.metadata.deletionTimestamp}' 2>/dev/null || true)"
if [[ -n "${deletionTimestamp}" ]]; then
  printf 'FAIL: StorageClass %s is being deleted\n' "${virtStorageClass}" >&2
  exit 1
fi
if [[ -z "${provisioner}" ]]; then
  printf 'FAIL: StorageClass %s has no provisioner\n' "${virtStorageClass}" >&2
  exit 1
fi

true
