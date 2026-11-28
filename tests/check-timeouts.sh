#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export EXEMPTIONS_FILE="$tmp/exemptions.json" GH="$tmp/gh" ORG=Example
local_args=(--local "$tmp" --repo demo)
wf="$tmp/.github/workflows"
mkdir -p "$wf"
check() {
  local want=$1 needle=$2 got=0 output
  shift 2
  output=$("$root/check-timeouts.sh" "$@" 2>&1) || got=$?
  if [[ $got != "$want" || $output != *"$needle"* ]]; then
    echo "expected $want / $needle, got $got / $output" >&2; exit 1
  fi
}
config() { jq -n --argjson entries "$1" '{timeouts:{exemptions:{demo:$entries}}}' >"$EXEMPTIONS_FILE"; }
config '[]'
cat >"$wf/ci.yaml" <<'YAML'
jobs:
  lower: {runs-on: linux, timeout-minutes: 1}
  upper: {runs-on: linux, timeout-minutes: 120}
  local: {uses: ./.github/workflows/build.yml}
  owned: {uses: eXample/other/.github/workflows/build.yml@main}
YAML
check 0 'ok   demo' "${local_args[@]}"
# The expression is workflow syntax passed literally to the YAML fixture.
# shellcheck disable=SC2016
for value in 0 -1 121 1.0 '"5"' true 'null' '"${{ inputs.minutes }}"'; do
  echo "  check: {runs-on: linux, timeout-minutes: $value}" >"$tmp/job"
  { echo 'jobs:'; cat "$tmp/job"; } >"$wf/bad.yml"
  check 1 'bad.yml/check' "${local_args[@]}"
done
echo 'jobs: {missing: {runs-on: linux}, external: {uses: elsewhere/demo/.github/workflows/w.yml@main}}' >"$wf/bad.yml"
check 1 'bad.yml/missing' "${local_args[@]}"
check 1 'external reusable workflow' "${local_args[@]}"
echo 'jobs: {build: {runs-on: linux, timeout-minutes: 180}}' >"$wf/bad.yml"
entry='{"workflow":"bad.yml","job":"build","max":180,"reason":"Full rebuild"}'
config "[$entry]"
check 0 'ok   demo' "${local_args[@]}"
config "[${entry/180/179}]"
check 1 '1..179' "${local_args[@]}"
config "[$entry,$entry]"
check 1 'duplicate' --config-only
for invalid in "${entry/Full rebuild/ }" "${entry/180/120}" "${entry/180/180.5}"; do
  config "[$invalid]"; check 1 'invalid timeout exemption' --config-only
done
config "[$entry]"
rm "$wf/bad.yml"
check 1 'stale timeout exemption' "${local_args[@]}"
echo 'jobs: {build: {runs-on: linux, timeout-minutes: 5}}' >"$wf/bad.yml"
check 1 'stale timeout exemption' "${local_args[@]}"
echo 'jobs: [' >"$wf/bad.yml"
check 2 'cannot read demo/bad.yml' "${local_args[@]}"
cat >"$GH" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  *orgs/Example/repos*) echo demo ;;
  *contents/.github/workflows)
    if [[ -n ${FULL_LIST:-} ]]; then jq -n '[range(1000) | {}]'; exit; fi
    echo '[{"type":"file","name":"space name.yml","sha":"abc"}]' ;;
  *git/blobs/abc) [[ -z ${FAIL_API:-} ]] || exit 1; echo 'jobs: {job: {runs-on: linux}}' ;;
  *) exit 1 ;;
esac
STUB
chmod +x "$GH"
check 0 'space name.yml/job' --org
echo '{"timeouts":{"exemptions":{"gone":[]}}}' >"$EXEMPTIONS_FILE"
check 0 'unknown or archived repository' --org
FULL_LIST=1 check 2 'incomplete workflow listing' --org
FAIL_API=1 check 2 'cannot fetch demo/space name.yml' --org
echo 'ok   timeout fixtures'
