#!/usr/bin/env bash
# Snapshot the GitHub Actions workflows of every non-archived repository of ORG through the GraphQL API,
# so audits read files from disk instead of spending REST calls per repository and per file
# (the whole organization costs one GraphQL point and no REST call). Read-only.
#
# Usage: fetch-workflows.sh --out <dir> [--branch <name>]...
#   <dir> must be absent or empty. The default branch of each repository is always fetched; each
#   --branch adds that branch for the repositories that have it.
# Snapshot layout:
#   meta.json                                 {"org": "...", "branches": [...]}  (the --branch values)
#   repos.tsv                                 <repo>\t<default branch>, sorted (branch empty for an empty repo)
#   <repo>@<branch>/.github/workflows/<file>  *.yml and *.yaml blobs, raw text; the directory exists even when empty
#   callees/<owner>/<repo>/<ref @uri>/<path>  external reusable workflows called by the files above
# Requires gh (GH overrides the command), jq and yq (mikefarah). ORG defaults to BehindTheMusicTree.
# Exit codes: 0 ok, 2 API, tooling or usage failure.
set -euo pipefail
shopt -s inherit_errexit 2>/dev/null || true

ORG="${ORG:-BehindTheMusicTree}"
GH="${GH:-gh}"

usage() { echo "usage: $0 --out <dir> [--branch <name>]..." >&2; exit 2; }
die() { echo "FAIL $*" >&2; exit 2; }

command -v jq >/dev/null || die "jq is required"
yq_version=$(yq --version 2>&1) || true
[[ $yq_version == *mikefarah* ]] || die "yq (mikefarah) is required"

out="" branches=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --out) [[ $# -ge 2 ]] || usage; out=$2; shift 2 ;;
    --branch)
      [[ $# -ge 2 && "$2" =~ ^[A-Za-z0-9_-][A-Za-z0-9._-]*$ ]] || die "--branch needs a name of letters, digits, '.', '_' or '-'"
      branches+=("$2"); shift 2 ;;
    *) usage ;;
  esac
done
[[ -n "$out" ]] || usage
if [[ -e "$out" ]]; then
  [[ -d "$out" && -z "$(ls -A "$out")" ]] || die "$out must be absent or empty"
fi
mkdir -p "$out"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# Pages of GraphQL responses -> fail on a transport or `errors` failure.
# GRAPHQL_TOLERATE_ERRORS=1 keeps `errors` for the caller (a callee the token cannot see is reported by name).
graphql() { # <output file> <gh args...>
  local dest=$1; shift
  if ! $GH api graphql "$@" >"$dest" 2>"$tmp/err"; then
    # gh exits 1 on a partial response (`data` plus `errors`) but still prints it: keep it when tolerated.
    if [[ -n "${GRAPHQL_TOLERATE_ERRORS:-}" ]] && jq -e 'type == "object" and (.data | type == "object")' "$dest" >/dev/null 2>&1; then
      echo "WARN $ORG: GraphQL errors: $(jq -c '.errors' "$dest")" >&2
      return 0
    fi
    die "$ORG: GraphQL request failed: $(cat "$tmp/err")"
  fi
  [[ -z "${GRAPHQL_TOLERATE_ERRORS:-}" ]] || return 0
  if jq -e '(if type == "array" then . else [.] end) | any(.[]; has("errors"))' "$dest" >/dev/null; then
    die "$ORG: GraphQL errors: $(jq -c '[(if type == "array" then .[] else . end) | .errors // empty]' "$dest")"
  fi
}

wf_fragment='fragment wf on Tree { entries { name type object { ... on Blob { isBinary isTruncated text } } } }'
fields='head: object(expression:"HEAD:.github/workflows") { ...wf }'
for i in "${!branches[@]}"; do
  b=${branches[$i]}
  fields+=" b${i}ref: ref(qualifiedName:\"refs/heads/$b\") { name }"
  fields+=" b${i}: object(expression:\"refs/heads/$b:.github/workflows\") { ...wf }"
done
query="query(\$org:String!, \$endCursor:String) {
  organization(login:\$org) {
    repositories(first:25, after:\$endCursor, isArchived:false, orderBy:{field:NAME, direction:ASC}) {
      pageInfo { hasNextPage endCursor }
      nodes { name isEmpty defaultBranchRef { name } $fields }
    }
  }
}
$wf_fragment"

graphql "$tmp/pages.json" --paginate --slurp -f "org=$ORG" -f "query=$query"
jq -e '[.[].data.organization.repositories.nodes] | add | length > 0' "$tmp/pages.json" >/dev/null 2>&1 \
  || die "$ORG: no repositories listed (check ORG and the token's access)"

# One TSV record per workflow file: repo, branch, file, base64 text. `DIR` records create empty directories.
branches_json=$(jq -cn '$ARGS.positional' --args "${branches[@]+"${branches[@]}"}")
jq -r --argjson branches "$branches_json" '
  def files($repo; $branch; $tree):
    "DIR\t\($repo)\t\($branch)",
    ( $tree.entries[]? | select(.type == "blob" and (.name | test("\\.ya?ml$")))
      | if (.name | test("^\\.|[/\t\n\r]")) then "FAIL\t\($repo)@\($branch): invalid workflow file name \(.name)"
        elif (.object.isBinary or .object.isTruncated) then "FAIL\t\($repo)@\($branch): cannot read \(.name) (binary or truncated)"
        elif .object.text == null then "FAIL\t\($repo)@\($branch): cannot read \(.name)"
        else "FILE\t\($repo)\t\($branch)\t\(.name)\t\(.object.text | @base64)" end );
  [.[].data.organization.repositories.nodes[]] | sort_by(.name)[] as $r
  | ($r.defaultBranchRef.name // "") as $def
  | "REPO\t\($r.name)\t\($def)",
    ( if $r.isEmpty or $def == "" then empty
      else files($r.name; $def; $r.head) end ),
    ( range(0; $branches | length) as $i
      | $branches[$i] as $b
      | select($b != $def and $r["b\($i)ref"] != null)
      | files($r.name; $b; $r["b\($i)"]) )
' "$tmp/pages.json" >"$tmp/records.tsv" || die "$ORG: unexpected GraphQL response"

: >"$out/repos.tsv"
failed=0
while IFS=$'\t' read -r kind repo branch file text; do
  case "$kind" in
    REPO) printf '%s\t%s\n' "$repo" "$branch" >>"$out/repos.tsv" ;;
    DIR) mkdir -p "$out/$repo@$branch/.github/workflows" ;;
    FILE) printf '%s' "$text" | base64 --decode >"$out/$repo@$branch/.github/workflows/$file" ;;
    FAIL) echo "FAIL $repo" >&2; failed=1 ;; # for FAIL records the message is the second field
    *) die "unexpected record $kind" ;;
  esac
done <"$tmp/records.tsv"
((failed)) && exit 2

jq -n --arg org "$ORG" '{org: $org, branches: $ARGS.positional}' --args "${branches[@]+"${branches[@]}"}" >"$out/meta.json"

# External reusable workflows (owner/repo/path@ref) called by the snapshot: one query for all of them.
: >"$tmp/uses"
while IFS= read -r -d '' f; do
  yq -r '.jobs[]?.uses // ""' "$f" >>"$tmp/uses" || die "cannot parse ${f#"$out"/}"
done < <(find "$out" -path '*/.github/workflows/*' -type f -print0)
grep -E '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+/[A-Za-z0-9_./-]+@[A-Za-z0-9_./-]+$' "$tmp/uses" | sort -u >"$tmp/targets" || true
if grep -vE '^$|^\./|^docker://' "$tmp/uses" | grep -vxFf "$tmp/targets" >"$tmp/odd" || grep -E '(^|/)\.\.(/|@)' "$tmp/targets" >"$tmp/odd"; then
  die "unsupported reusable workflow reference: $(head -n 1 "$tmp/odd")"
fi

if [[ -s "$tmp/targets" ]]; then
  q2="query {"
  : >"$tmp/map" # <repo alias> <callee alias> <uses>
  ri=0 ci=0 prev=""
  while IFS= read -r uses; do
    path=${uses%%@*} ref=${uses#*@}
    owner=${path%%/*} rest=${path#*/} name=${rest%%/*} wpath=${rest#*/}
    key="$owner/$name"
    if [[ "$key" != "$prev" ]]; then
      [[ -z "$prev" ]] || q2+=" }"
      ((ri++)) || true
      q2+=" r$ri: repository(owner:\"$owner\", name:\"$name\") {"
      prev=$key
    fi
    ((ci++)) || true
    q2+=" c$ci: object(expression:\"$ref:$wpath\") { ... on Blob { isBinary isTruncated text } }"
    printf 'r%s\tc%s\t%s\n' "$ri" "$ci" "$uses" >>"$tmp/map"
  done <"$tmp/targets"
  q2+=" } }"
  GRAPHQL_TOLERATE_ERRORS=1 graphql "$tmp/callees.json" -f "query=$q2"
  while IFS=$'\t' read -r ra ca uses; do
    text=$(jq -r --arg r "$ra" --arg c "$ca" '
      .data[$r][$c] as $o
      | if .data[$r] == null or $o == null or $o.isBinary or $o.isTruncated or $o.text == null then empty else $o.text | @base64 end' "$tmp/callees.json") \
      || die "unexpected GraphQL response for $uses"
    [[ -n "$text" ]] || { echo "FAIL cannot read reusable workflow $uses" >&2; failed=1; continue; }
    path=${uses%%@*} ref=${uses#*@}
    owner=${path%%/*} rest=${path#*/} name=${rest%%/*} wpath=${rest#*/}
    enc=$(jq -rn --arg ref "$ref" '$ref | @uri')
    dest="$out/callees/$owner/$name/$enc/$wpath"
    mkdir -p "$(dirname "$dest")"
    printf '%s' "$text" | base64 --decode >"$dest"
  done <"$tmp/map"
  ((failed)) && exit 2
fi
exit 0
