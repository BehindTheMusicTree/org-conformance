#!/usr/bin/env bash
# Verify every workflow triggered by push or pull_request declares the canonical workflow-level
# concurrency, so superseded runs stop consuming Actions minutes. Read-only: it never writes to a repo.
#
# `<stem>` is the workflow file name without `.yml`/`.yaml`; it is used instead of `github.workflow`,
# which holds the caller's name when the workflow runs through `workflow_call` and would collide with
# the caller's group.
#   CI form:      group: <stem>-${{ github.event_name == 'pull_request' && format('pr-{0}', github.event.pull_request.number) || github.ref }}
#                 cancel-in-progress: ${{ github.event_name == 'pull_request' }}
#   Event form:   group: <stem>-${{ github.sha }}
#                 cancel-in-progress: false
#   Recovery form:  group: <stem>-${{ inputs.release-commit || github.sha }}
#                 cancel-in-progress: false
#                 Event form of a workflow that declares the `release-commit` workflow_dispatch input
#                 (recovery of a release push that produced no run). Keyed on the replayed commit, so a
#                 dispatch cannot replace the pending push run of main's head.
#   Queue form:   group: <stem>-${{ github.ref }}
#                 cancel-in-progress: false
# The event form also requires that its push trigger name exactly one branch or tag pattern: with several
# refs, two runs of the same commit on different refs share a group and one would replace the other.
# With a ref group, GitHub keeps one pending run and replaces it with the next one. release-tag only
# validates `before..after` of the run it is called from, so a version bump carried by a replaced run
# would never be tagged. The event form gives each push its own group: nothing is cancelled or
# replaced. It applies to workflows in which any job calls one of RULES_FILE's `release_workflows`
# (matched without the `@ref`; the other jobs of such a workflow, builds, publications and
# verifications, share its per-commit group) and to exemptions declared with `"form": "event"`. The queue form
# serializes runs of a ref (deploys, publications) and applies to exemptions declared with
# `"form": "queue"`.
# Exemptions of every repository live in EXEMPTIONS_FILE:
#   {"concurrency": {"exemptions": {"<repo>": [{"workflow": "deploy.yml", "form": "queue", "reason": "..."}]}}}
# Every exemption needs a reason and a form; there is no default. An unlisted repository has none.
# Values are compared as text after YAML parsing. A workflow triggered
# only by workflow_call must not declare workflow-level concurrency: its callers do.
# Stale (missing workflow, no push/pull_request trigger, already a release caller), duplicate or
# reasonless exemptions and unknown keys are violations. With --org, so are the exemptions of an
# unknown or archived repository.
#
# Usage:
#   check-concurrency.sh --local <dir> --repo <name>   checkout of one repo (pull request check)
#   check-concurrency.sh --snapshot <dir>              default branch of every repo of a fetch-workflows.sh snapshot
#   check-concurrency.sh --org                         fetch-workflows.sh snapshot of ORG, then --snapshot
#   check-concurrency.sh --config-only                 RULES_FILE and EXEMPTIONS_FILE
# Requires jq, and yq (mikefarah) except for --config-only; --org also needs fetch-workflows.sh next to this script. RULES_FILE and EXEMPTIONS_FILE default to the
# files next to this script. GH overrides the `gh` command (fixtures).
# Exit codes: 0 ok, 1 violation found, 2 API, tooling or usage failure.
set -euo pipefail
shopt -s inherit_errexit 2>/dev/null || true

ORG="${ORG:-BehindTheMusicTree}"
RULES_FILE="${RULES_FILE:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/rules.json}"
EXEMPTIONS_FILE="${EXEMPTIONS_FILE:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/exemptions.json}"
GH="${GH:-gh}"

usage() { echo "usage: $0 --local <dir> --repo <name> | --snapshot <dir> | --org | --config-only" >&2; exit 2; }

mode="" local_dir="" repo_name=""
case "${1:-}" in
  --local)
    mode=local local_dir=${2:-}
    [[ "${3:-}" == "--repo" && -n "${4:-}" && -n "$local_dir" && $# -eq 4 ]] || usage
    repo_name=$4
    [[ -d "$local_dir" ]] || { echo "FAIL: $local_dir is not a directory" >&2; exit 2; }
    ;;
  --snapshot)
    [[ $# -eq 2 && -n "${2:-}" ]] || usage
    mode=snapshot local_dir=$2
    [[ -f "$local_dir/repos.tsv" ]] || { echo "FAIL: $local_dir is not a workflows snapshot" >&2; exit 2; }
    ;;
  --org) [[ $# -eq 1 ]] || usage; mode=org ;;
  --config-only) [[ $# -eq 1 ]] || usage; mode=config ;;
  *) usage ;;
esac

command -v jq >/dev/null || { echo "FAIL: jq is required" >&2; exit 2; }

violations=0
errors=0

rules_errors=$(jq -r '
  def nonblank: type == "string" and test("\\S");
  (if (.release_workflows | type) == "array" and all(.release_workflows[]; nonblank and (contains("@") | not)) then empty
   else "release_workflows must be an array of owner/repo/path strings without @ref" end),
  (if (.agent_config | type) == "object" and (.agent_config.repo | nonblank) and (.agent_config.tag | nonblank)
      and (.agent_config.sha | type == "string" and test("^[0-9a-f]{40}$")) then empty
   else "agent_config needs a nonblank repo and tag and a 40-hex sha" end)
' "$RULES_FILE") || { echo "FAIL: cannot parse $RULES_FILE" >&2; exit 2; }
if [[ -n "$rules_errors" ]]; then
  while IFS= read -r line; do echo "FAIL config: $line"; done <<<"$rules_errors"
  exit 1
fi

# Slurped so that an empty file or several documents are rejected instead of read as no exemption.
read -r -d '' EXEMPTIONS_CHECK <<'JQ' || true
def nonblank: type == "string" and test("\\S");
def entries($at):
  if type != "array" then "\($at) must be an array"
  elif any(.[]; type != "object") then "\($at) entries must be objects"
  else
    (.[] | (keys - ["workflow", "form", "reason"])[] as $k | "\($at): unknown key \($k | tojson)"),
    (.[] | select(((.workflow | nonblank) and (.reason | nonblank)) | not)
     | "\($at): entry \(tojson) needs a workflow and a nonblank reason"),
    (.[] | select((.form == "queue" or .form == "event") | not)
     | "\($at): entry \(tojson) needs form \"queue\" or \"event\""),
    (group_by(.workflow)[] | select(length > 1) | "\($at): duplicate entry \(.[0].workflow)")
  end;
if length != 1 or (.[0] | type) != "object" then "must hold a single JSON object"
else .[0]
  | ((keys - ["concurrency", "timeouts"])[] | "unknown top-level key \(tojson)"),
    (.concurrency
     | if type != "object" then "concurrency must be an object"
       else ((keys - ["exemptions"])[] | "unknown key concurrency.\(.)"),
         (.exemptions
          | if type != "object" then "concurrency.exemptions must be an object keyed by repository"
            else to_entries[] | .key as $repo | .value | entries("concurrency.exemptions.\($repo)")
            end)
       end)
end
JQ

[[ -f "$EXEMPTIONS_FILE" ]] || { echo "FAIL: $EXEMPTIONS_FILE is missing" >&2; exit 2; }
exemption_errors=$(jq -rs "$EXEMPTIONS_CHECK" "$EXEMPTIONS_FILE" 2>/dev/null) || exemption_errors="not valid JSON"
if [[ -n "$exemption_errors" ]]; then
  while IFS= read -r line; do echo "FAIL config: $EXEMPTIONS_FILE: $line"; done <<<"$exemption_errors"
  exit 1
fi

if [[ "$mode" == config ]]; then
  echo "ok   $RULES_FILE"
  echo "ok   $EXEMPTIONS_FILE"
  exit 0
fi

yq --version 2>/dev/null | grep -q mikefarah || { echo "FAIL: yq (mikefarah) is required" >&2; exit 2; }
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

read -r -d '' ANALYSIS <<'JQ' || true
def triggers: (.on // .["true"] // {})
  | if type == "string" then [.] elif type == "array" then . elif type == "object" then keys else [] end;
# A pattern may be written as a scalar or a list.
def patterns: if . == null then [] elif type == "array" then . else [.] end;
# "absent": no push trigger; "all": push without a branch or tag pattern (unfiltered, or paths only);
# "one": exactly one pattern; "many": several.
def push_filter:
  (.on // .["true"] // {}) as $on
  | if ($on | type) == "object" and ($on | has("push")) then
      if ($on.push | type) != "object" or ($on.push | has("branches-ignore") or has("tags-ignore")) then "all"
      else ((($on.push.branches | patterns) + ($on.push.tags | patterns)) | length)
        | if . == 1 then "one" elif . == 0 then "all" else "many" end
      end
    elif (triggers | index("push")) != null then "all"
    else "absent" end;
def ci_triggered: triggers | any(. == "push" or . == "pull_request");
def stem: sub("\\.ya?ml$"; "");
def recovers:
  (.on // .["true"] // {}) | objects | .workflow_dispatch | objects | .inputs | objects | has("release-commit");
def release_caller:
  any((.jobs // {})[]; (.uses // "" | sub("@.*$"; "")) as $u | ($rules.release_workflows | index($u)) != null);
($wfs[] as $w
 | ($w.file | stem) as $s
 | if ($w.doc | ci_triggered) then
     ([$ex[] | select(.workflow == $w.file)][0]) as $x
     | (if ($w.doc | release_caller) or ($x != null and $x.form == "event")
      then {kind: "event",
            groups: ((if any($w.doc | recovers; .) then ["\($s)-${{ inputs.release-commit || github.sha }}"] else [] end)
                     + ["\($s)-${{ github.sha }}"]),
            cancel: false}
      elif $x != null
      then {kind: "queue", groups: ["\($s)-${{ github.ref }}"], cancel: false}
      else {kind: "CI",
            groups: ["\($s)-${{ github.event_name == 'pull_request' && format('pr-{0}', github.event.pull_request.number) || github.ref }}"],
            cancel: "${{ github.event_name == 'pull_request' }}"} end) as $e
     | $w.doc.concurrency as $c
     | "expected \($e.kind) form: group \($e.groups[0] | tojson), cancel-in-progress \($e.cancel | tojson)" as $want
     | (if $c == null then "\($w.file): no workflow-level concurrency (\($want))"
        elif ($c | type) != "object" or all($e.groups[]; . != $c.group) or $c["cancel-in-progress"] != $e.cancel
        then "\($w.file): concurrency \($c | tojson) (\($want))"
        else empty end),
       (if $e.kind == "event" and (($w.doc | push_filter) as $p | $p == "all" or $p == "many")
        then "\($w.file): event form needs a push trigger on exactly one branch or tag pattern"
        else empty end)
   elif ($w.doc | triggers) == ["workflow_call"] and $w.doc.concurrency != null
   then "\($w.file): reusable workflow declares workflow-level concurrency, which collides with its callers (declare it in the callers)"
   else empty end),
($ex[] as $x
 | [$wfs[] | select(.file == $x.workflow)][0] as $w
 | if $w == null then "exemption \($x.workflow): no such workflow"
   elif ($w.doc | ci_triggered | not) then "exemption \($x.workflow): not triggered by push or pull_request"
   elif ($w.doc | release_caller) then "exemption \($x.workflow): already a release by its uses: target"
   else empty end)
JQ

# parse_workflow <name> <yaml-file>: append {file, doc} to $tmp/docs.jsonl.
parse_workflow() {
  yq -o=json '.' "$2" | jq -c --arg f "$1" '{file:$f, doc:.}' >>"$tmp/docs.jsonl"
}

# evaluate <repo> <workflows.json>: print ok or the repo's violations.
evaluate() {
  local repo=$1 wfs=$2 ex out
  ex=$(jq -c --arg r "$repo" '.concurrency.exemptions[$r] // []' "$EXEMPTIONS_FILE") \
    || { echo "FAIL $repo: cannot read exemptions" >&2; errors=1; return 0; }
  out=$(jq -rn --slurpfile rules "$RULES_FILE" --argjson ex "$ex" --slurpfile wfs "$wfs" \
    "\$rules[0] as \$rules | \$wfs[0] as \$wfs | $ANALYSIS") \
    || { echo "FAIL $repo: analysis error" >&2; errors=1; return 0; }
  if [[ -n "$out" ]]; then
    while IFS= read -r line; do echo "FAIL $repo: $line"; done <<<"$out"
    violations=1
  else
    echo "ok   $repo"
  fi
}

read_checkout() { # <dir> <repo> -> $tmp/workflows.json; return 2 on a parse failure
  local dir=$1 repo=$2 path
  : >"$tmp/docs.jsonl"
  shopt -s nullglob
  for path in "$dir"/.github/workflows/*.yml "$dir"/.github/workflows/*.yaml; do
    parse_workflow "${path##*/}" "$path" || { shopt -u nullglob; echo "FAIL $repo: cannot parse ${path##*/}" >&2; return 2; }
  done
  shopt -u nullglob
  jq -cs . "$tmp/docs.jsonl" >"$tmp/workflows.json"
}

if [[ "$mode" == local ]]; then
  read_checkout "$local_dir" "$repo_name" || exit 2
  evaluate "$repo_name" "$tmp/workflows.json"
  ((errors)) && exit 2
  ((violations)) && exit 1
  exit 0
fi

snapshot=$local_dir
if [[ "$mode" == org ]]; then
  snapshot="$tmp/snapshot"
  ORG="$ORG" GH="$GH" "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/fetch-workflows.sh" --out "$snapshot" || exit 2
fi
[[ -s "$snapshot/repos.tsv" ]] || { echo "FAIL $ORG: no repositories listed (check ORG and the token's access)" >&2; exit 2; }

repos=""
while IFS=$'\t' read -r repo branch; do
  repos+="$repo"$'\n'
  [[ -n "$branch" ]] || { evaluate "$repo" <(echo '[]'); continue; }
  if ! read_checkout "$snapshot/$repo@$branch" "$repo"; then errors=1; continue; fi
  evaluate "$repo" "$tmp/workflows.json"
done <"$snapshot/repos.tsv"

exempted=$(jq -r '.concurrency.exemptions | keys[]' "$EXEMPTIONS_FILE") \
  || { echo "FAIL $ORG: cannot read exemptions" >&2; exit 2; }
for repo in $exempted; do
  grep -qxF -- "$repo" <<<"$repos" && continue
  echo "FAIL $repo: exemptions: unknown or archived repository"
  violations=1
done

((errors)) && exit 2
((violations)) && exit 1
exit 0
