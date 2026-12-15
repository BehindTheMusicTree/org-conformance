#!/usr/bin/env bash
# Test double for github-config's scripts/export-public-obligations.sh: emits the reviewed fixture pinned to the
# checkout's HEAD. FAKE_EXPORT_MODE selects a failure: nondet (the second call differs), other-sha, or fail.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
calls=$(cat "$FAKE_EXPORT_STATE" 2>/dev/null || echo 0)
echo $((calls + 1)) >"$FAKE_EXPORT_STATE"
mode=${FAKE_EXPORT_MODE:-}
case $mode in
  fail) echo "FAIL public obligations: fake failure" >&2; exit 2 ;;
  other-sha) sha=0000000000000000000000000000000000000000 ;;
  *) sha=$(git -C "$root" rev-parse HEAD) ;;
esac
jq --arg sha "$sha" '.source_sha = $sha' "${FAKE_FIXTURE:?}"
if [[ $mode == nondet && $calls -ge 1 ]]; then echo; fi
