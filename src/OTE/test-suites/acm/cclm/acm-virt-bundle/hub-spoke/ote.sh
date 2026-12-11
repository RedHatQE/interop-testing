#!/bin/bash
exec bash "$(cd "$(dirname "${BASH_SOURCE[0]}")/../shared" && pwd)/run-leg.sh" "$(cd "$(dirname "${BASH_SOURCE[0]}")/../shared" && pwd)/hub-spoke.sh"
