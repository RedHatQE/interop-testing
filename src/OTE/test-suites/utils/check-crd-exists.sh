#!/bin/bash
# Utility: Check if a CRD exists
set -euxo pipefail; shopt -s inherit_errexit

typeset crdName="${1:?CRD name required}"

oc get crd "${crdName}"
: "✓ CRD exists: ${crdName}"

true
