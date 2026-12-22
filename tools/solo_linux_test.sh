#!/usr/bin/env bash
set -euo pipefail
# Includes the Phase 7B 35094439 and Phase 8A 303529895 fixed-Q and rate-controlled cases.
exec python3 "$(dirname -- "$0")/solo_linux_test.py" "$@"
