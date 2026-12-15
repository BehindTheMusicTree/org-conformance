#!/usr/bin/env bash
# Checks that a pull request keeps the workflow obligations its base branch requires (org-conformance#23).
#   check-workflow-obligations.sh --local <dir> --repo <name> --branch <base> --manifest <file>
# The manifest is trusted only when its digest and source SHA match rules.json "policy" next to this script,
# never the target. The target's CI workflow is read as data; its commands are compared as tokens and never run.
# Exit: 0 pass, non-adoption or report-mode findings; 1 unmet obligation in block mode; 2 policy or analysis error.
set -euo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
usage() { echo "usage: $0 --local <dir> --repo <name> --branch <base> --manifest <file>" >&2; exit 2; }
policy_error() { echo "ERROR policy: $*" >&2; exit 2; }
evaluator_error() { echo "ERROR evaluator: $*" >&2; exit 2; }

[[ $# == 8 && $1 == --local && $3 == --repo && $5 == --branch && $7 == --manifest ]] || usage
target=$2 repo=$4 branch=$6 manifest=$8
[[ -d $target && -n $repo && -n $branch && -f $manifest ]] || usage
for tool in jq yq shasum; do
  command -v "$tool" >/dev/null || { echo "ERROR tool: missing $tool" >&2; exit 2; }
done

tmp=$(mktemp -d) || exit 2
trap 'rm -rf "$tmp"' EXIT

# Snapshot first: the manifest must be the one this checkout's rules.json pins.
# shellcheck disable=SC1091 # sourced by path; checks/policy-pin.sh is linted by the CI shellcheck step
source "$root/checks/policy-pin.sh"
reason=$(verify_policy_pin "$root/rules.json" "$manifest") || policy_error "$reason"
manifest_json=$(jq -c . "$manifest") || policy_error "manifest is not JSON"

# Select the pair before opening any target file: policy errors and non-adoption end here.
select_rows=$(jq -n --argjson m "$manifest_json" --arg repo "$repo" --arg branch "$branch" \
  '{manifest: $m, repo: $repo, branch: $branch}' | jq -r -f "$root/checks/workflow-obligations.jq") ||
  evaluator_error "cannot select $repo@$branch"
[[ -n $select_rows ]] || evaluator_error "no selection rows"
IFS=$'\t' read -r kind obligation detail <<<"$select_rows"
case $kind in
  policy) policy_error "$detail" ;;
  off) echo "NOTICE off: $detail"; exit 0 ;;
  mode) mode=$obligation ;;
  *) evaluator_error "unexpected selection row $kind" ;;
esac

# Read the target's pull request workflow as data. Unreadable or malformed input is an analysis error;
# a missing file is no evidence, which the evaluator reports as unmet.
graph=null graph_error=
ci=$target/.github/workflows/ci.yml
if [[ -L $target/.github || -L $target/.github/workflows || -L $ci ]]; then
  graph_error=".github/workflows/ci.yml is reached through a symbolic link"
elif [[ -e $ci ]]; then
  if [[ ! -f $ci ]]; then
    graph_error=".github/workflows/ci.yml is not a regular file"
  elif ! workflow=$(yq -o=json 'explode(.)' "$ci" 2>/dev/null); then
    graph_error="cannot parse .github/workflows/ci.yml"
  elif [[ $(jq -s length <<<"$workflow") != 1 ]]; then
    graph_error=".github/workflows/ci.yml must hold exactly one YAML document"
  elif ! graph=$(jq -c --arg file .github/workflows/ci.yml -f "$root/checks/workflow-graph.jq" \
      <<<"$workflow" 2>"$tmp/graph.err"); then
    graph=null
    graph_error="malformed .github/workflows/ci.yml: $(sed -n '1p' "$tmp/graph.err")"
  fi
  [[ -n $graph ]] || graph=null
fi
# A file, not an argument: a large normalized graph exceeds the argument size limit.
printf '%s\n' "$graph" >"$tmp/graph.json"

input=$(jq -cn --argjson m "$manifest_json" --arg repo "$repo" --arg branch "$branch" \
  --slurpfile graph "$tmp/graph.json" --arg graph_error "$graph_error" \
  '{manifest: $m, repo: $repo, branch: $branch, graph: $graph[0],
    graph_error: (if $graph_error == "" then null else $graph_error end)}') ||
  evaluator_error "cannot build the input for $repo@$branch"
rows=$(jq -r -f "$root/checks/workflow-obligations.jq" <<<"$input") ||
  evaluator_error "cannot evaluate $repo@$branch"

prefix=
if [[ $mode == report ]]; then prefix="REPORT "; fi
violations=0 analysis=0
while IFS=$'\t' read -r kind obligation detail; do
  case $kind in
    mode) ;;
    met) echo "met $obligation: $detail" ;;
    unmet) violations=1; echo "${prefix}unmet $obligation: $detail" ;;
    analysis) analysis=1; echo "${prefix}analysis error: $detail" ;;
    *) evaluator_error "unexpected row $kind" ;;
  esac
done <<<"$rows"

# Analysis errors take precedence over violations in block mode.
if [[ $mode == block && $analysis == 1 ]]; then exit 2; fi
if [[ $mode == block && $violations == 1 ]]; then exit 1; fi
exit 0
