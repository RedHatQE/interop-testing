#!/bin/bash
# Check if a Kubernetes resource exists by running oc get
set -euxo pipefail; shopt -s inherit_errexit

typeset resourceQuery="${1}"

if oc get ${resourceQuery}; then
    : "PASS: Resource found: ${resourceQuery}"
    exit 0
else
    : "FAIL: Resource not found: ${resourceQuery}"
    exit 1
fi

true
