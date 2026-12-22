#!/usr/bin/env bash
# Usage: assert-cached.sh EXECUTION_LOG_JSON LABEL_PART
# Fails unless every action of the targets whose label holds LABEL_PART came from
# the disk cache. Bazel does not report a miss.
set -euo pipefail
jq -es --arg part "$2" '
  map(select(.targetLabel | contains($part))) | length > 0 and all(.cacheHit)
' "$1" >/dev/null || {
    echo "FAIL: no action of $2, or one that was not cached" >&2
    exit 1
}
