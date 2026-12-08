#!/usr/bin/env bash
# Offline fixtures for check-concurrency.sh. Each fixture repo is a directory of $FX shaped
# like a checkout: --local reads it directly, --snapshot reads all of them as a fetch-workflows.sh snapshot,
# and --org runs the fetcher through a stub that replaces `gh`.
set -euo pipefail
project="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export FX="$tmp/fx"

cat > "$tmp/stub.sh" <<'EOF'
#!/usr/bin/env bash
# Stands in for `gh api graphql --paginate --slurp ...` (fetch-workflows.sh) with one repository `r`
# whose default branch holds an `ok.yml` workflow. STUB_FAIL fails the call; STUB_EMPTY lists no repository.
[[ -n "${STUB_FAIL:-}" ]] && { echo "HTTP 500" >&2; exit 1; }
nodes='[{"name":"r","isEmpty":false,"defaultBranchRef":{"name":"main"},"head":{"entries":[{"name":"ok.yml","type":"blob","object":{"isBinary":false,"isTruncated":false,"text":"on: {pull_request: {}}\nconcurrency:\n  group: ok-${{ github.event_name == '"'"'pull_request'"'"' && format('"'"'pr-{0}'"'"', github.event.pull_request.number) || github.ref }}\n  cancel-in-progress: ${{ github.event_name == '"'"'pull_request'"'"' }}\njobs: {a: {runs-on: x, steps: [{run: \"true\"}]}}\n"}}]}}]'
[[ -n "${STUB_EMPTY:-}" ]] && nodes='[]'
jq -cn --argjson nodes "$nodes" '[{data:{organization:{repositories:{pageInfo:{hasNextPage:false,endCursor:null},nodes:$nodes}}}}]'
EOF
chmod +x "$tmp/stub.sh"

failed=0
CI_GROUP="\${{ github.event_name == 'pull_request' && format('pr-{0}', github.event.pull_request.number) || github.ref }}"
CI_CANCEL="\${{ github.event_name == 'pull_request' }}"
BASE_RULES='{"release_workflows":["o/w/.github/workflows/release-tag.yml"],"agent_config":{"repo":"o/a","tag":"v1","sha":"0123456789abcdef0123456789abcdef01234567"}}'
rules() { printf '%s\n' "$1" > "$tmp/rules.json"; }
# exemptions_file <content>: replace the central exemptions file
exemptions_file() { printf '%s\n' "$1" > "$tmp/exemptions.json"; }
# exemptions <repo> <array-json>: exempt only this repo's workflows; empty json removes every exemption
exemptions() {
  if [[ -z "$2" ]]; then exemptions_file '{"concurrency":{"exemptions":{}}}'
  else exemptions_file "{\"concurrency\":{\"exemptions\":{\"$1\":$2}}}"; fi
}
# run_case <label> <expected-exit> <expected-output-substring-or-empty> [args...]
run_case() {
  local label=$1 want=$2 needle=$3 out rc=0
  shift 3
  out=$(RULES_FILE="$tmp/rules.json" EXEMPTIONS_FILE="$tmp/exemptions.json" GH="$tmp/stub.sh" ORG=o "$project/check-concurrency.sh" "$@" 2>&1) || rc=$?
  if [[ "$rc" != "$want" ]] || { [[ -n "$needle" ]] && ! grep -qF -- "$needle" <<<"$out"; }; then
    echo "FAIL $label: exit $rc (want $want), output: $out" >&2
    failed=1
  else
    echo "ok   $label"
  fi
}
# snapshot: expose $FX as a snapshot of the org, every repo on its default branch main
snapshot() {
  rm -rf "$tmp/snap"; mkdir -p "$tmp/snap"
  local d
  : >"$tmp/snap/repos.tsv"
  for d in "$FX"/*/; do
    [[ -d "$d" ]] || continue
    printf '%s\tmain\n' "$(basename "$d")" >>"$tmp/snap/repos.tsv"
    cp -R "$d" "$tmp/snap/$(basename "$d")@main"
  done
}
# both <label> <expected-exit> <needle> [repo]: run the case against the org and against the repo's checkout
both() {
  local repo=${4:-r}
  snapshot
  run_case "$1 (snapshot)" "$2" "$3" --snapshot "$tmp/snap"
  run_case "$1 (local)" "$2" "$3" --local "$FX/$repo" --repo "$repo"
}
# workflow <repo> <file>: write a workflow (stdin) for the repo; the repo is created on first use
workflow() { mkdir -p "$FX/$1/.github/workflows"; cat > "$FX/$1/.github/workflows/$2"; }
reset() { rm -rf "$FX"; mkdir -p "$FX"; rules "$BASE_RULES"; exemptions r ''; }

reset
workflow r ci.yml <<EOF
on: {pull_request: {}}
concurrency:
  group: ci-$CI_GROUP
  cancel-in-progress: $CI_CANCEL
jobs: {a: {runs-on: x, steps: [{run: "true"}]}}
EOF
both "canonical CI form" 0 "ok   r"

workflow r ci.yml <<'EOF'
on: {pull_request: {}}
concurrency:
  group: ci-${{ github.head_ref || github.ref }}
  cancel-in-progress: ${{ github.event_name == 'pull_request' }}
jobs: {a: {runs-on: x, steps: [{run: "true"}]}}
EOF
both "legacy CI form is rejected" 1 "expected CI form"

workflow r ci.yml <<EOF
on: {pull_request: {}}
concurrency:
  group: ci-$CI_GROUP
  cancel-in-progress: true
jobs: {a: {runs-on: x, steps: [{run: "true"}]}}
EOF
both "canonical group with unconditional cancellation" 1 "expected CI form"

reset
workflow r ci.yml <<'EOF'
on: {push: {}}
jobs: {a: {runs-on: x, steps: [{run: "true"}]}}
EOF
both "missing concurrency" 1 "r: ci.yml: no workflow-level concurrency"

reset
workflow r ci.yml <<EOF
on: {pull_request: {}}
concurrency:
  group: \${{ github.workflow }}-$CI_GROUP
  cancel-in-progress: $CI_CANCEL
jobs: {a: {runs-on: x, steps: [{run: "true"}]}}
EOF
both "wrong workflow stem" 1 "r: ci.yml: concurrency"

reset
workflow r deploy.yml <<'EOF'
on: {push: {}}
concurrency:
  group: deploy-${{ github.ref }}
  cancel-in-progress: false
jobs: {a: {runs-on: x, steps: [{run: "true"}]}}
EOF
both "queue form without exemption is rejected" 1 "expected CI form"
exemptions r '[{"workflow":"deploy.yml","form":"queue","reason":"deploys"}]'
both "queue form through a queue exemption" 0 "ok   r"
exemptions r '[{"workflow":"deploy.yml","form":"event","reason":"tags"}]'
both "ref group on an event exemption is rejected" 1 "expected event form"

reset
workflow r release.yml <<'EOF'
on: {push: {branches: [main]}}
concurrency:
  group: release-${{ github.sha }}
  cancel-in-progress: false
jobs: {a: {runs-on: x, steps: [{run: "true"}]}}
EOF
exemptions r '[{"workflow":"release.yml","form":"event","reason":"tags"}]'
both "event form through an event exemption" 0 "ok   r"
exemptions r '[{"workflow":"release.yml","form":"queue","reason":"deploys"}]'
both "sha group on a queue exemption is rejected" 1 "expected queue form"

recovery_workflow() { # <on> <group expression>
  reset
  workflow r release.yml <<EOT
on: $1
concurrency:
  group: release-\${{ $2 }}
  cancel-in-progress: false
jobs: {tag: {uses: o/w/.github/workflows/release-tag.yml@abc}}
EOT
}
RECOVERY_ON='{push: {branches: [main]}, workflow_dispatch: {inputs: {release-commit: {type: string, required: true}}}}'
recovery_workflow "$RECOVERY_ON" 'inputs.release-commit || github.sha'
both "recovery group with the release-commit input" 0 "ok   r"
recovery_workflow "$RECOVERY_ON" 'github.sha'
both "sha group is still accepted with the release-commit input" 0 "ok   r"
recovery_workflow "$RECOVERY_ON" 'github.ref'
# shellcheck disable=SC2016 # literal GitHub expression
both "wrong group recommends the recovery form" 1 'expected event form: group "release-${{ inputs.release-commit || github.sha }}"'
recovery_workflow '{push: {}, workflow_dispatch: {}}' 'inputs.release-commit || github.sha'
both "recovery group without the release-commit input is rejected" 1 "expected event form"
recovery_workflow '[push, workflow_dispatch]' 'inputs.release-commit || github.sha'
both "recovery group with list triggers is rejected" 1 "expected event form"

reset
workflow r release.yml <<'EOF'
on: {push: {branches: [main]}}
concurrency:
  group: release-${{ github.sha }}
  cancel-in-progress: false
jobs:
  tag:
    uses: o/w/.github/workflows/release-tag.yml@abc123 # v1
EOF
both "event form through uses:" 0 "ok   r"

reset
workflow r release.yml <<'EOF'
on: {push: {}}
concurrency:
  group: release-${{ github.ref }}
  cancel-in-progress: false
jobs:
  tag:
    uses: o/w/.github/workflows/release-tag.yml@abc123
EOF
both "ref group on a release caller is rejected" 1 "expected event form"

reset
workflow r release.yml <<'EOF'
on: {push: {branches: [main]}}
concurrency:
  group: release-${{ github.sha }}
  cancel-in-progress: false
jobs:
  tag:
    uses: o/w/.github/workflows/release-tag.yml@abc123
  publish:
    runs-on: x
    steps: [{run: "true"}]
EOF
both "mixed jobs with a sha group are a release caller" 0 "ok   r"

reset
workflow r release.yml <<'EOF'
on: {push: {branches: [main]}}
concurrency:
  group: release-${{ github.ref }}
  cancel-in-progress: false
jobs:
  tag:
    uses: o/w/.github/workflows/release-tag.yml@abc123
  publish:
    runs-on: x
    steps: [{run: "true"}]
EOF
both "mixed jobs with a ref group are rejected" 1 "expected event form"

reset
workflow r release.yml <<'EOF'
on: {push: {branches: [main]}}
concurrency:
  group: release-${{ github.sha }}
  cancel-in-progress: false
jobs:
  tag:
    uses: o/w/.github/workflows/release-tag.yml@abc123
  publish:
    runs-on: x
    steps: [{run: "true"}]
EOF
exemptions r '[{"workflow":"release.yml","form":"event","reason":"tags"}]'
both "event exemption on a mixed release caller is stale" 1 "already a release by its uses: target"

reset
workflow r reusable.yml <<'EOF'
on: workflow_call
concurrency:
  group: reusable
  cancel-in-progress: false
jobs: {a: {runs-on: x, steps: [{run: "true"}]}}
EOF
both "reusable workflow with concurrency" 1 "reusable workflow declares workflow-level concurrency"

reset
workflow r reusable.yaml <<'EOF'
on: workflow_call
jobs: {a: {runs-on: x, steps: [{run: "true"}]}}
EOF
both "reusable .yaml workflow without concurrency" 0 "ok   r"

reset
mkdir -p "$FX/empty"
both "repo without workflows" 0 "ok   empty" empty

reset
workflow r ci.yml <<EOF
on: {pull_request: {}}
concurrency:
  group: ci-$CI_GROUP
  cancel-in-progress: $CI_CANCEL
jobs: {a: {runs-on: x, steps: [{run: "true"}]}}
EOF
exemptions r '[{"workflow":"gone.yml","form":"queue","reason":"x"}]'
both "stale exemption (workflow missing)" 1 "exemption gone.yml: no such workflow"
exemptions r '[{"workflow":"ci.yml","form":"queue","reason":"x","note":"y"}]'
both "unknown exemption key" 1 'unknown key "note"'
exemptions r '[{"workflow":"ci.yml","form":"queue","reason":" "}]'
both "exemption without reason" 1 "needs a workflow and a nonblank reason"
exemptions r '[{"workflow":"ci.yml","form":"queue","reason":"a"},{"workflow":"ci.yml","form":"queue","reason":"b"}]'
both "duplicate exemption" 1 "duplicate entry ci.yml"
exemptions r '[{"workflow":"ci.yml","reason":"x"}]'
both "exemption without form" 1 'needs form "queue" or "event"'
exemptions r '[{"workflow":"ci.yml","form":"ref","reason":"x"}]'
both "exemption with invalid form" 1 'needs form "queue" or "event"'
exemptions r '"ci.yml"'
both "repo exemptions not an array" 1 "concurrency.exemptions.r must be an array"
exemptions r '["ci.yml"]'
both "exemption entry not an object" 1 "entries must be objects"
exemptions_file '{"concurency":{"exemptions":{}}}'
both "unknown top-level key" 1 'unknown top-level key "concurency"'
exemptions_file '{"concurrency":{"exemption":{}}}'
both "unknown concurrency key" 1 "unknown key concurrency.exemption"
exemptions_file '{"concurrency":{"exemptions":[]}}'
both "exemptions not keyed by repository" 1 "must be an object keyed by repository"
exemptions_file '{}'
both "missing concurrency section" 1 "concurrency must be an object"
exemptions_file '{'
both "exemptions file not JSON" 1 "not valid JSON"
exemptions_file ''
both "empty exemptions file" 1 "must hold a single JSON object"
rm "$tmp/exemptions.json"
both "missing exemptions file" 2 "is missing"
exemptions r ''

# Exemptions apply to their own repository only.
workflow r deploy.yml <<'EOF'
on: {push: {}}
concurrency:
  group: deploy-${{ github.ref }}
  cancel-in-progress: false
jobs: {a: {runs-on: x, steps: [{run: "true"}]}}
EOF
mkdir -p "$FX/s"
exemptions s '[{"workflow":"deploy.yml","form":"queue","reason":"x"}]'
run_case "another repo's exemption does not apply" 1 "r: deploy.yml: concurrency" --local "$FX/r" --repo r
exemptions gone '[{"workflow":"deploy.yml","form":"queue","reason":"x"}]'
snapshot
run_case "exemptions of an unknown or archived repo are stale" 1 "FAIL gone: exemptions: unknown or archived repository" --snapshot "$tmp/snap"
rm "$FX/r/.github/workflows/deploy.yml"
exemptions r ''

run_case "--org fetches then checks the snapshot" 0 "ok   r" --org
STUB_FAIL=1 run_case "API failure" 2 "GraphQL request failed" --org
STUB_EMPTY=1 run_case "an empty repository list fails" 2 "no repositories listed" --org
run_case "--snapshot without a snapshot" 2 "is not a workflows snapshot" --snapshot "$tmp/absent"

rules '{"release_workflows":["o/w/x.yml@v1"],"agent_config":{"repo":"o/a","tag":"v1","sha":"0123456789abcdef0123456789abcdef01234567"}}'
snapshot
run_case "release_workflows with @ref" 1 "without @ref" --snapshot "$tmp/snap"
rules '{"release_workflows":[],"agent_config":{"repo":"o/a","tag":"v1","sha":"v1"}}'
run_case "agent_config with an invalid sha" 1 "agent_config needs" --config-only
rules "$BASE_RULES"
run_case "--config-only skips GitHub" 0 "ok   " --config-only
exemptions r '[{"workflow":"ci.yml","form":"queue"}]'
run_case "--config-only validates the exemptions" 1 "needs a workflow and a nonblank reason" --config-only
exemptions r ''
ev_release() { # <on>: a release caller with the event form
  reset
  workflow r release.yml <<EOT
on: $1
concurrency:
  group: release-\${{ github.sha }}
  cancel-in-progress: false
jobs:
  tag:
    uses: o/w/.github/workflows/release-tag.yml@abc123
EOT
}
ev_release "{push: {branches: [main, develop]}}"
both "event form with two push branches is rejected" 1 "exactly one branch or tag pattern"
ev_release "{push: {}}"
both "event form with unfiltered push is rejected" 1 "exactly one branch or tag pattern"
ev_release "{push: {branches: [main], tags: ['v*']}}"
both "event form with a branch and a tag pattern is rejected" 1 "exactly one branch or tag pattern"
ev_release "{push: {branches-ignore: [wip]}}"
both "event form with branches-ignore is rejected" 1 "exactly one branch or tag pattern"
ev_release "{push: {tags: ['v[0-9]*']}}"
both "event form on a single tag pattern" 0 "ok   r"
ev_release "{push: {branches: main}}"
both "event form with a scalar branch" 0 "ok   r"
ev_release "{push: {paths: ['src/**']}}"
both "event form with a paths-only push is rejected" 1 "exactly one branch or tag pattern"
ev_release "[push]"
both "event form with a bare push list is rejected" 1 "exactly one branch or tag pattern"
reset
workflow r ci.yml <<'EOF'
on: {push: {branches: [main, develop]}, pull_request: {}}
concurrency:
  group: ci-${{ github.event_name == 'pull_request' && format('pr-{0}', github.event.pull_request.number) || github.ref }}
  cancel-in-progress: ${{ github.event_name == 'pull_request' }}
jobs: {a: {runs-on: x, steps: [{run: "true"}]}}
EOF
both "CI form is not limited to one push ref" 0 "ok   r"

run_case "--config-only takes no argument" 2 "usage:" --config-only "$tmp/exemptions.json"
"$project/check-concurrency.sh" --config-only >/dev/null \
  || { echo "FAIL shipped rules.json or exemptions.json is invalid" >&2; failed=1; }

run_case "missing mode" 2 "usage:"
run_case "--local without --repo" 2 "usage:" --local "$FX/r"

if [[ "$failed" != 0 ]]; then exit 1; fi
