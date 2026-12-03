#!/usr/bin/env bash
# Offline fixtures for fetch-workflows.sh: a stub replaces `gh` and serves canned GraphQL pages.
set -euo pipefail
project="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export GH="$tmp/gh" ORG=o

# The stub reads the query from `-f query=...`: the repository query carries `repository(owner:`.
# Pages (two, to cover pagination) and callee answers come from files; STUB_FAIL fails the call.
cat >"$GH" <<'STUB'
#!/usr/bin/env bash
[[ -z ${STUB_FAIL:-} ]] || { echo "HTTP 500" >&2; exit 1; }
query=""
for a in "$@"; do [[ $a == query=* ]] && query=${a#query=}; done
printf '%s\n' "$query" >>"$STUB_LOG"
if [[ $query == *'repository(owner:'* ]]; then
  cat "$STUB_CALLEES"
  # Like gh, exit 1 after printing a partial response that carries `errors`.
  ! jq -e 'has("errors")' "$STUB_CALLEES" >/dev/null || exit 1
else cat "$STUB_PAGES"; fi
STUB
chmod +x "$GH"
export STUB_LOG="$tmp/queries.log" STUB_PAGES="$tmp/pages.json" STUB_CALLEES="$tmp/callees.json"

blob() { jq -cn --arg n "$1" --arg t "$2" --argjson bin "${3:-false}" --argjson tr "${4:-false}" \
  '{name:$n,type:"blob",object:{isBinary:$bin,isTruncated:$tr,text:$t}}'; }
page() { # <next:true|false> <nodes-json>
  jq -cn --argjson next "$1" --argjson nodes "$2" \
    '{data:{organization:{repositories:{pageInfo:{hasNextPage:$next,endCursor:"c"},nodes:$nodes}}}}'; }
tree() { jq -cn --argjson e "$1" '{entries:$e}'; }

ci=$(blob ci.yml $'jobs:\n  a: {uses: ./.github/workflows/x.yml}\n  b: {uses: Ext/wf/.github/workflows/r.yml@feature/x}\n')
# Not a workflow: ignored.
readme=$(blob README.md 'hi')
dev=$(blob dev.yaml $'jobs: {}\n')
reset_pages() {
  { page true "$(jq -cn --argjson ci "$ci" --argjson readme "$readme" --argjson dev "$dev" --argjson t1 "$(tree "[$ci,$readme]")" --argjson t2 "$(tree "[$dev]")" \
      '[{name:"alpha",isEmpty:false,defaultBranchRef:{name:"main"},head:$t1,b0ref:{name:"develop"},b0:$t2},
        {name:"beta",isEmpty:false,defaultBranchRef:{name:"develop"},head:$t2,b0ref:{name:"develop"},b0:$t2}]')"
    page false "$(jq -cn --argjson t "$(tree "[$dev]")" \
      '[{name:"empty",isEmpty:true,defaultBranchRef:null,head:null,b0ref:null,b0:null},
        {name:"gamma",isEmpty:false,defaultBranchRef:{name:"main"},head:null,b0ref:null,b0:null}]')"
  } | jq -s . >"$STUB_PAGES"
  jq -n '{data:{r1:{c1:{isBinary:false,isTruncated:false,text:"on: workflow_call\n"}}}}' >"$STUB_CALLEES"
}
failed=0
expect() { # <label> <want rc> <needle> <args...>
  local label=$1 want=$2 needle=$3 out rc=0
  shift 3
  rm -rf "$tmp/out"
  out=$("$project/fetch-workflows.sh" "$@" 2>&1) || rc=$?
  if [[ $rc != "$want" ]] || { [[ -n $needle ]] && ! grep -qF -- "$needle" <<<"$out"; }; then
    echo "FAIL $label: exit $rc (want $want), output: $out" >&2; failed=1
  else echo "ok   $label"; fi
}

reset_pages
expect "snapshot" 0 "" --out "$tmp/out" --branch develop
want="$tmp/want"
rm -rf "$want"; mkdir -p "$want/alpha@main/.github/workflows" "$want/alpha@develop/.github/workflows" \
  "$want/beta@develop/.github/workflows" "$want/gamma@main/.github/workflows" \
  "$want/callees/Ext/wf/feature%2Fx/.github/workflows"
jq -j .object.text <<<"$ci" >"$want/alpha@main/.github/workflows/ci.yml"
jq -j .object.text <<<"$dev" >"$want/alpha@develop/.github/workflows/dev.yaml"
jq -j .object.text <<<"$dev" >"$want/beta@develop/.github/workflows/dev.yaml"
printf 'on: workflow_call\n' >"$want/callees/Ext/wf/feature%2Fx/.github/workflows/r.yml"
printf 'alpha\tmain\nbeta\tdevelop\nempty\t\ngamma\tmain\n' >"$want/repos.tsv"
jq -n '{org:"o",branches:["develop"]}' >"$want/meta.json"
if ! diff -r "$want" "$tmp/out" >"$tmp/diff"; then echo "FAIL snapshot tree differs:" >&2; head -n 20 "$tmp/diff" >&2; failed=1; fi
grep -q 'refs/heads/develop' "$STUB_LOG" || { echo "FAIL the query does not ask for --branch develop" >&2; failed=1; }
# beta's default branch is develop: written once, not twice.
[[ $(find "$tmp/out" -maxdepth 1 -name 'beta@*' | wc -l | tr -d " ") == 1 ]] || { echo "FAIL a default branch was requested twice" >&2; failed=1; }

reset_pages
expect "no extra branch" 0 "" --out "$tmp/out"
[[ ! -d "$tmp/out/alpha@develop" ]] || { echo "FAIL alpha@develop written without --branch" >&2; failed=1; }

mkdir -p "$tmp/busy"; : >"$tmp/busy/file"
rm -rf "$tmp/out"; rc=0; out=$("$project/fetch-workflows.sh" --out "$tmp/busy" 2>&1) || rc=$?
[[ $rc == 2 && $out == *"must be absent or empty"* ]] || { echo "FAIL non-empty out: $rc $out" >&2; failed=1; }

STUB_FAIL=1 expect "API failure" 2 "GraphQL request failed" --out "$tmp/out"

reset_pages
jq '.[0].errors=[{"message":"boom"}]' "$STUB_PAGES" >"$tmp/e.json" && mv "$tmp/e.json" "$STUB_PAGES"
expect "errors in a page" 2 "GraphQL errors" --out "$tmp/out"

reset_pages
big=$(blob ci.yml x false true)
jq --argjson e "[$big]" '.[0].data.organization.repositories.nodes[0].head.entries=$e' "$STUB_PAGES" >"$tmp/e.json" && mv "$tmp/e.json" "$STUB_PAGES"
expect "truncated workflow" 2 "alpha@main: cannot read ci.yml" --out "$tmp/out"

reset_pages
hostile=$(blob $'x\ty.yml' 'on: push')
jq --argjson e "[$hostile]" '.[0].data.organization.repositories.nodes[0].head.entries=$e' "$STUB_PAGES" >"$tmp/e.json" && mv "$tmp/e.json" "$STUB_PAGES"
expect "tab in a workflow name" 2 "invalid workflow file name" --out "$tmp/out"

reset_pages
echo '{"data":{"r1":null},"errors":[{"type":"NOT_FOUND","message":"no repo"}]}' >"$STUB_CALLEES"
expect "callee repository not visible" 2 "cannot read reusable workflow Ext/wf/.github/workflows/r.yml@feature/x" --out "$tmp/out"

reset_pages
echo '{"data":{"r1":{"c1":null}}}' >"$STUB_CALLEES"
expect "unreadable callee" 2 "cannot read reusable workflow Ext/wf/.github/workflows/r.yml@feature/x" --out "$tmp/out"

reset_pages
jq -n '[{data:{organization:{repositories:{pageInfo:{hasNextPage:false,endCursor:null},nodes:[]}}}}]' >"$STUB_PAGES"
expect "no repositories" 2 "no repositories listed" --out "$tmp/out"

expect "missing --out" 2 "usage:"
expect "invalid branch" 2 "--branch needs a name" --out "$tmp/out" --branch 'a"b'

if [[ $failed != 0 ]]; then exit 1; fi
