#!/usr/bin/env bash
set -euo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
config=${EXEMPTIONS_FILE:-$root/exemptions.json}
org=${ORG:-BehindTheMusicTree}
gh=${GH:-gh}
usage() { echo "usage: $0 --local <dir> --repo <name> | --org | --config-only" >&2; exit 2; }
fail() { echo "ERROR: $*" >&2; exit 2; }
case "${1:-}" in
  --local) [[ $# == 4 && $3 == --repo && -n $4 && -d $2 ]] || usage ;;
  --org|--config-only) [[ $# == 1 ]] || usage ;;
  *) usage ;;
esac
[[ -f $config ]] || fail "missing $config"
issues=$(jq -rs -f "$root/checks/timeout-config.jq" "$config") || fail "cannot parse $config"
if [[ -n $issues ]]; then echo "$issues" >&2; exit 1; fi
[[ $1 != --config-only ]] || exit 0

tmp=$(mktemp -d) || exit 2
trap 'rm -rf "$tmp"' EXIT
violations=0
parse() {
  local file=$1 path=$2
  # Keep the YAML tag before JSON conversion collapses integer-valued floats.
  yq -o=json 'explode(.) | {"valid": ((.jobs | tag) == "!!map"), "jobs": [.jobs | to_entries | .[] |
    {"job": .key, "runner": (.value | has("runs-on")), "uses": .value.uses,
     "limit": .value.timeout-minutes, "kind": (.value.timeout-minutes | tag)}]}' "$path" |
    jq -ces --arg file "$file" 'if length == 1 and .[0].valid then .[0].jobs | map(. + {$file})
      else error("expected one workflow with a jobs mapping") end' >>"$tmp/jobs" || fail "cannot read $repo/$file"
}
report() {
  local out
  out=$(jq -s 'add // []' "$tmp/jobs" | jq -r --arg repo "$repo" --arg org "$org" --slurpfile config "$config" \
    -f "$root/checks/timeouts.jq") || fail "cannot evaluate $repo"
  if [[ -n $out ]]; then
    while IFS= read -r line; do echo "FAIL $repo: $line"; done <<<"$out"
    violations=1
  else echo "ok   $repo"; fi
}

: >"$tmp/jobs"
if [[ $1 == --local ]]; then
  repo=$4
  shopt -s nullglob dotglob
  for path in "$2"/.github/workflows/*.{yml,yaml}; do
    [[ -f $path ]] && parse "${path##*/}" "$path"
  done
  report
  exit "$violations"
fi

"$gh" api --paginate "orgs/$org/repos?type=all&per_page=100" --jq '.[] | select(.archived == false) | .name' >"$tmp/repos" || fail "cannot list $org repositories"
[[ -s $tmp/repos ]] || fail "no visible repositories in $org"
while IFS= read -r repo; do
  : >"$tmp/jobs"
  if "$gh" api "repos/$org/$repo/contents/.github/workflows" >"$tmp/list" 2>"$tmp/err"; then
    # The Contents API caps a directory response at 1,000 entries.
    jq -e 'type == "array" and length < 1000' "$tmp/list" >/dev/null || fail "incomplete workflow listing for $repo"
    jq -c '.[] | select(.type == "file" and (.name | test("\\.ya?ml$"))) | {name,sha}' "$tmp/list" >"$tmp/files" || fail "invalid listing for $repo"
    while IFS= read -r record; do
      file=$(jq -er .name <<<"$record") || fail "missing workflow name"
      sha=$(jq -er .sha <<<"$record") || fail "missing blob SHA"
      "$gh" api -H 'Accept: application/vnd.github.raw+json' "repos/$org/$repo/git/blobs/$sha" >"$tmp/workflow" || fail "cannot fetch $repo/$file"
      parse "$file" "$tmp/workflow"
    done <"$tmp/files"
  elif ! grep -q 'HTTP 404' "$tmp/err"; then fail "cannot list workflows in $repo: $(cat "$tmp/err")"; fi
  report
done <"$tmp/repos"
jq -r '.timeouts.exemptions | keys[]' "$config" >"$tmp/exempted" || fail "cannot read exemption owners"
while IFS= read -r repo; do
  grep -Fqx -- "$repo" "$tmp/repos" || echo "FAIL $repo: exemptions: unknown or archived repository"
done <"$tmp/exempted"
