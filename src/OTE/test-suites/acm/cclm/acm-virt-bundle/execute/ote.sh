#!/bin/bash
exec bash "$(cd "$(dirname "${BASH_SOURCE[0]}")/../shared" && pwd)/execute.sh" "$@"
