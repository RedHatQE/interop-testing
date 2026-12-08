#!/bin/bash
set -euxo pipefail; shopt -s inherit_errexit
shared="$(cd "$(dirname "${BASH_SOURCE[0]}")/../shared" && pwd)" || exit 1
exec bash "${shared}/run-leg.sh" "${shared}/hub-spoke.sh"
