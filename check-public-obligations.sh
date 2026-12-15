#!/usr/bin/env bash
# Checks the published public obligations snapshot (org-conformance#23): it must match its rules.json pin, pass
# the workflow obligations schema, and name only public BehindTheMusicTree repositories.
#   check-public-obligations.sh [--manifest <file>] [--rules <file>]
# Exit: 0 conforming, or no snapshot published; 1 violation; 2 usage, missing tool or API error.
set -euo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
usage() { echo "usage: $0 [--manifest <file>] [--rules <file>]" >&2; exit 2; }
fail() { echo "ERROR public-obligations: $*" >&2; exit 1; }
die() { echo "ERROR public-obligations: $*" >&2; exit 2; }

manifest=$root/checks/public-obligations.json rules=$root/rules.json
while (($#)); do
  case $1 in
    --manifest) (($# >= 2)) || usage; manifest=$2 ;;
    --rules) (($# >= 2)) || usage; rules=$2 ;;
    *) usage ;;
  esac
  shift 2
done

for tool in jq curl shasum; do
  command -v "$tool" >/dev/null || die "missing tool: $tool"
done
[[ -f $rules ]] || die "cannot read $rules"
has_policy=$(jq -r 'has("policy")' "$rules") || die "$rules is not JSON"

# The snapshot and its pin are published together: both absent is the explicit "not published yet" state.
if [[ ! -f $manifest && $has_policy == false ]]; then
  echo "NOTICE no snapshot published"
  exit 0
fi
[[ -f $manifest && $has_policy == true ]] || fail "snapshot and rules.json policy must be published together"

# shellcheck disable=SC1091 # sourced by path; checks/policy-pin.sh is linted by the CI shellcheck step
source "$root/checks/policy-pin.sh"
reason=$(verify_policy_pin "$rules" "$manifest") || fail "$reason"

# The schema check is the workflow obligations evaluator on an empty target: it yields a policy row or the off row.
manifest_json=$(jq -c . "$manifest") || fail "manifest is not JSON"
select_rows=$(jq -n --argjson m "$manifest_json" '{manifest: $m, repo: "", branch: ""}' |
  jq -r -f "$root/checks/workflow-obligations.jq") || die "cannot validate $manifest"
IFS=$'\t' read -r kind _ detail <<<"$select_rows"
[[ $kind != policy ]] || fail "invalid snapshot: $detail"
[[ $kind == off ]] || die "unexpected selection row $kind"

# Visibility is checked on every repository the snapshot names, before any of them is trusted in a report.
repos=$(jq -r '[.. | objects | .repo? | strings] | unique | .[]' "$manifest") || die "cannot list repositories in $manifest"
[[ -n ${GITHUB_API_URL:-} ]] || die "GITHUB_API_URL is required to verify repository visibility"

tmp=$(mktemp -d) || die "cannot create a temporary directory"
trap 'rm -rf "$tmp"' EXIT
auth=()
if [[ -n ${GITHUB_TOKEN:-} ]]; then auth=(-H "Authorization: Bearer $GITHUB_TOKEN"); fi

count=0
while IFS= read -r repo; do
  [[ -n $repo ]] || continue
  [[ $repo =~ ^[A-Za-z0-9._-]+$ ]] || fail "invalid repository name in snapshot: $repo"
  if ! code=$(curl -sS --retry 3 -o "$tmp/body" -w '%{http_code}' -H 'Accept: application/vnd.github+json' \
      ${auth[@]+"${auth[@]}"} "$GITHUB_API_URL/repos/BehindTheMusicTree/$repo"); then
    die "cannot verify repo $repo (curl failed)"
  fi
  case $code in
    200)
      private=$(jq -r '.private' "$tmp/body") || die "cannot read the response for repo $repo"
      [[ $private == false ]] || fail "repo $repo is not a public BehindTheMusicTree repository" ;;
    # GitHub answers 404 for a private repository the caller cannot see, so it fails the same way.
    404) fail "repo $repo is not a public BehindTheMusicTree repository" ;;
    *) die "cannot verify repo $repo (HTTP $code)" ;;
  esac
  count=$((count + 1))
done <<<"$repos"

echo "OK public-obligations: $count repositories verified public"
