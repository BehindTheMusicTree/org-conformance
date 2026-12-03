#!/usr/bin/env bash
set -euo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
config=${EXEMPTIONS_FILE:-$root/exemptions.json}
org=${ORG:-BehindTheMusicTree}
gh=${GH:-gh}
usage() { echo "usage: $0 --local <dir> --repo <name> | --snapshot <dir> | --org | --config-only" >&2; exit 2; }
fail() { echo "ERROR: $*" >&2; exit 2; }
case "${1:-}" in
  --local) [[ $# == 4 && $3 == --repo && -n $4 && -d $2 ]] || usage ;;
  --snapshot) [[ $# == 2 && -f $2/repos.tsv ]] || usage ;;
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
read_checkout() { # <dir> <repo>
  local path
  repo=$2
  : >"$tmp/jobs"
  shopt -s nullglob dotglob
  for path in "$1"/.github/workflows/*.{yml,yaml}; do
    [[ -f $path ]] && parse "${path##*/}" "$path"
  done
  shopt -u nullglob dotglob
  report
}
if [[ $1 == --local ]]; then
  read_checkout "$2" "$4"
  exit "$violations"
fi

snapshot=${2:-}
if [[ $1 == --org ]]; then
  snapshot=$tmp/snapshot
  ORG=$org GH=$gh "$root/fetch-workflows.sh" --out "$snapshot" || exit 2
fi
[[ -s $snapshot/repos.tsv ]] || fail "no visible repositories in $org"
while IFS=$'\t' read -r repo branch; do
  if [[ -n $branch ]]; then read_checkout "$snapshot/$repo@$branch" "$repo"; else : >"$tmp/jobs"; report; fi
done <"$snapshot/repos.tsv"
jq -r '.timeouts.exemptions | keys[]' "$config" >"$tmp/exempted" || fail "cannot read exemption owners"
while IFS= read -r repo; do
  cut -f1 "$snapshot/repos.tsv" | grep -Fqx -- "$repo" || echo "FAIL $repo: exemptions: unknown or archived repository"
done <"$tmp/exempted"
# Like the former REST --org, the org-wide modes report violations without failing the run.
exit 0
