#!/usr/bin/env bash
# Offline fixtures for check-workflow-obligations.sh. Each case stages a snapshot pin in a copy of the
# checker, as the reviewed rules.json would record it, then checks a synthetic target. Target code is
# never run: a sentinel that a target script would create must stay absent.
set -euo pipefail
project="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
failed=0
fx="$project/tests/fixtures/obligations"
install="$tmp/install"
repo=agent-config-public
report="$fx/manifest.json"

mkdir -p "$install/checks"
cp "$project/check-workflow-obligations.sh" "$install/"
cp "$project/checks/policy-pin.sh" "$project/checks/workflow-graph.jq" "$project/checks/workflow-obligations.jq" "$install/checks/"

# pin <manifest> [source_sha]: stage rules.json with the manifest's digest and source SHA
pin() {
  local digest sha=${2:-}
  digest=$(shasum -a 256 "$1" | cut -d' ' -f1)
  [[ -n $sha ]] || sha=$(jq -r .source_sha "$1")
  jq --arg sha "$sha" --arg digest "$digest" '. + {policy: {source_sha: $sha, sha256: $digest}}' \
    "$project/rules.json" >"$install/rules.json"
}
# variant <name> <jq-filter>: a manifest derived from the reviewed fixture
variant() { jq "$2" "$report" >"$tmp/$1.json"; echo "$tmp/$1.json"; }
# place <name> <fixture>: a checkout whose CI workflow is the named fixture
place() {
  local d="$tmp/target/$1"
  mkdir -p "$d/.github/workflows"
  cp "$fx/$2" "$d/.github/workflows/ci.yml"
  echo "$d"
}
# target <name> [yq-edit]: a checkout whose CI workflow is the reviewed fixture plus one edit
target() {
  local d
  d=$(place "$1" ci.yml)
  if [[ -n ${2:-} ]]; then yq -i "$2" "$d/.github/workflows/ci.yml"; fi
  echo "$d"
}

# run_case <label> <want-exit> <needle> <target> <manifest> [branch]: pins <manifest> unless NO_PIN is set
run_case() {
  local label=$1 want=$2 needle=$3 dir=$4 manifest=$5 out rc=0
  if [[ -z ${NO_PIN:-} ]]; then pin "$manifest" "${PIN_SHA:-}"; fi
  out=$("$install/check-workflow-obligations.sh" --local "$dir" --repo "$repo" --branch "${6:-main}" \
    --manifest "$manifest" 2>&1) || rc=$?
  if [[ "$rc" != "$want" ]] || { [[ -n "$needle" ]] && ! grep -qF -- "$needle" <<<"$out"; }; then
    echo "FAIL $label: exit $rc (want $want), output: $out" >&2
    failed=1
  else
    echo "ok   $label"
  fi
}

block=$(variant block '.adopted[0].mode = "block" | .records[0].mode = "block"')
ok=$(target ok)
mkdir -p "$ok/scripts"
printf 'touch "%s"\n' "$tmp/sentinel" >"$ok/scripts/check.sh"

# Snapshot and policy: every failure here is ERROR policy, in both modes
cp "$project/rules.json" "$install/rules.json"
NO_PIN=1 run_case "no policy pin fails closed" 2 "ERROR policy" "$ok" "$report"
pin "$report"
NO_PIN=1 run_case "tampered manifest fails the digest" 2 "digest" "$ok" \
  "$(variant tampered '.evidence.commands[0].argv_prefix = ["ruff", "format"]')"
PIN_SHA=1111111111111111111111111111111111111111 run_case "source SHA mismatch fails" 2 "source_sha" "$ok" "$report"
run_case "unsupported manifest version fails" 2 "unsupported manifest version" "$ok" \
  "$(variant v2 '.version = 2')"
run_case "unknown adoption mode fails" 2 "invalid adoption entry" "$ok" \
  "$(variant badmode '.adopted[0].mode = "enforce"')"
run_case "adoption without record fails" 2 "each adoption needs exactly one record" "$ok" \
  "$(variant norecord '.records = []')"
run_case "record mode differing from adoption fails" 2 "same mode" "$ok" \
  "$(variant modemismatch '.records[0].mode = "block"')"
run_case "unsupported evidence profile fails" 2 "unsupported evidence schema" "$ok" \
  "$(variant profile '.evidence.profile = "node"')"
run_case "non-adopted branch is off without reading the target" 0 "NOTICE off" \
  "$(place malformed malformed.yml)" "$report" dev

# The real export of agent-config-public at 9a939cb, checked against its routed CI form
routed=$(place routed routed-ci.yml)
run_case "real export, routed CI, report" 0 "REPORT unmet coverage:" "$routed" "$fx/exported-9a939cb.json"

# Outcomes: the same inputs in report and block mode
run_case "all obligations met, report" 0 "met lint:" "$ok" "$report"
run_case "all obligations met, block" 0 "met tests:" "$ok" "$block"

nolint=$(target no-lint 'del(.jobs.lint) | .jobs.ci-success.needs |= map(select(. != "lint"))')
run_case "missing lint, report" 0 "REPORT unmet lint:" "$nolint" "$report"
run_case "missing lint, block" 1 "unmet lint:" "$nolint" "$block"

run_case "fake gate, block" 1 "CI success does not check" \
  "$(target fake-gate '.jobs.ci-success.steps = [{"name": "check", "run": "echo ok"}]')" "$block"
run_case "conditional lint, block" 1 "unmet lint:" \
  "$(target conditional-lint '.jobs.lint.if = "github.event_name == '\''push'\''"')" "$block"
run_case "continue-on-error lint, block" 1 "unmet lint:" \
  "$(target soft-lint '.jobs.lint.continue-on-error = true')" "$block"
run_case "static matrix tests, block" 1 "unmet tests:" \
  "$(target matrix-tests '.jobs.tests.strategy.matrix.python = ["3.12"]')" "$block"
run_case "different lint command, block" 1 "unmet lint:" \
  "$(target other-lint '.jobs.lint.steps[1].run = "ruff format --check ."')" "$block"
run_case "chained lint command, block" 1 "unmet lint:" \
  "$(target chained-lint '.jobs.lint.steps[1].run = "ruff check . || true"')" "$block"
run_case "changed trusted tool rule, block" 1 "unmet typecheck:" "$ok" \
  "$(variant strict '.adopted[0].mode = "block" | .records[0].mode = "block" | .evidence.commands[1].required_flags = [{"flag": "--strict", "form": "bare"}]')"
run_case "branch containing a slash is adopted" 0 "met lint:" "$ok" \
  "$(variant release '.adopted[0].branch = "release/1.x" | .records[0].branch = "release/1.x"')" "release/1.x"

mkdir -p "$tmp/target/no-ci"
run_case "missing CI workflow, block" 1 "no job named CI success" "$tmp/target/no-ci" "$block"

symlink="$tmp/target/symlink"
mkdir -p "$symlink/.github/workflows"
cp "$fx/ci.yml" "$symlink/.github/workflows/real.yml"
ln -s real.yml "$symlink/.github/workflows/ci.yml"
run_case "symlinked CI workflow, report" 0 "REPORT analysis error:" "$symlink" "$report"
run_case "symlinked CI workflow, block" 2 "analysis error:" "$symlink" "$block"

malformed=$(place malformed malformed.yml)
run_case "malformed YAML, report" 0 "REPORT analysis error:" "$malformed" "$report"
run_case "malformed YAML, block" 2 "analysis error:" "$malformed" "$block"

# A second YAML document is an analysis error in report mode too, not an evaluator failure
multi=$(place multi ci.yml)
printf -- '---\nname: extra\n' >>"$multi/.github/workflows/ci.yml"
run_case "multi-document YAML, report" 0 "REPORT analysis error:" "$multi" "$report"
run_case "multi-document YAML, block" 2 "analysis error:" "$multi" "$block"

# Run defaults and working directories change what a proving command does; the gate is refused the same way
run_case "shell default on the workflow, block" 1 "CI success runs with defaults.run" \
  "$(target default-shell '.defaults.run.shell = "true {0}"')" "$block"
run_case "working directory on a proving step, block" 1 "unmet lint:" \
  "$(target step-directory '.jobs.lint.steps[1].working-directory = "/nonexistent"')" "$block"

# The gate must be the literal github-config program, unconditional and not continue-on-error
run_case "gate step skipped by if, block" 1 "CI success does not check" \
  "$(target gate-if '.jobs.ci-success.steps[0].if = "false"')" "$block"
run_case "gate step continue-on-error, block" 1 "CI success does not check" \
  "$(target gate-soft '.jobs.ci-success.steps[0].continue-on-error = true')" "$block"
run_case "gate text under echo, block" 1 "CI success does not check" \
  "$(target gate-echo '.jobs.ci-success.steps[0].run = "echo " + .jobs.ci-success.steps[0].run')" "$block"

# Consumer evidence (calls-consumer.md, step 6): invalid evidence is ERROR policy in both modes
policy_n=0
policy_case() {
  local n=$((++policy_n))
  jq "$2" "$report" >"$tmp/policy-$n.json"
  jq "$2"' | .adopted[0].mode = "block" | .records[0].mode = "block"' "$report" >"$tmp/policy-$n-block.json"
  run_case "policy: $1, report" 2 "ERROR policy: $1" "$ok" "$tmp/policy-$n.json"
  run_case "policy: $1, block" 2 "ERROR policy: $1" "$ok" "$tmp/policy-$n-block.json"
}
policy_case "unsupported evidence schema" 'del(.evidence.calls)'
policy_case "invalid command evidence" '.evidence.commands[3].required_flags = ["--cov"]'
policy_case "invalid call evidence" '.evidence.calls[0].purpose = "other"'
policy_case "invalid call evidence" '.evidence.calls[0].path = ".github/workflows/coverage.yml"'
policy_case "invalid call evidence" '.evidence.calls[0].refs = []'
policy_case "invalid call evidence" '.evidence.calls[0].refs = ["b6b1f39"]'
policy_case "invalid call evidence" '.evidence.calls[0].extra = 1'
policy_case "invalid call evidence" '.evidence.calls[1].inputs[0].require = "default"'
policy_case "duplicate call purpose" '.evidence.calls[1] = .evidence.calls[0]'
policy_case "coverage-gate needs a report-artifacts input linked to coverage" 'del(.evidence.calls[1].inputs[0].links)'
policy_case "role coverage requires a coverage-gate call" '.evidence.calls = [.evidence.calls[0]]'
policy_case "invalid build evidence" '.evidence.builds[0].required_flags = []'

# Coverage (C2 to C4): collection job, approved coverage-gate call, literal report-artifacts link that matches
run_case "coverage met, block" 0 "met coverage: jobs tests, coverage" "$ok" "$block"
run_case "coverage gate removed, block" 1 "no approved coverage-gate call" \
  "$(target no-gate 'del(.jobs.coverage) | .jobs.ci-success.needs |= map(select(. != "coverage"))')" "$block"
run_case "coverage ref absent from evidence, block" 1 "no approved coverage-gate call" "$ok" \
  "$(variant cov-evidence-ref '.adopted[0].mode = "block" | .records[0].mode = "block" | .evidence.calls[1].refs = ["1111111111111111111111111111111111111111"]')"
run_case "coverage ref not approved, block" 1 "no approved coverage-gate call" "$ok" \
  "$(variant cov-record-ref '.adopted[0].mode = "block" | .records[0].mode = "block" | .records[0].approved_reusables[1].refs = ["1111111111111111111111111111111111111111"]')"
# The ${{ }} is a literal workflow expression that yq must write, not a shell expansion.
# shellcheck disable=SC2016
run_case "coverage input not literal, block" 1 "coverage-gate input report-artifacts is not a literal" \
  "$(target cov-input '.jobs.coverage.with.report-artifacts = "${{ inputs.x }}"')" "$block"
cov_pattern=$(target cov-pattern '.jobs.coverage.with.report-artifacts = "cov-?"')
run_case "unsupported pattern, block" 2 "unsupported report-artifacts pattern" "$cov_pattern" "$block"
run_case "unsupported pattern, report" 0 "REPORT analysis error:" "$cov_pattern" "$report"
run_case "collection uploads another name, block" 1 "does not match an artifact uploaded" \
  "$(target cov-junit '.jobs.tests.steps[2].with.name = "junit"')" "$block"
run_case "gate without the collection need, block" 1 "does not match an artifact uploaded" \
  "$(target cov-no-need '.jobs.coverage.needs = []')" "$block"
run_case "upload before the coverage run, block" 1 "does not match an artifact uploaded" \
  "$(target cov-order '.jobs.tests.steps |= [.[0], .[2], .[1]]')" "$block"
run_case "coverage run without --cov, block" 1 "unmet coverage: no literal coverage command" \
  "$(target cov-no-flag '.jobs.tests.steps[1].run = "pytest"')" "$block"
run_case "coverage gate under an if, block" 1 "no approved coverage-gate call" \
  "$(target cov-if '.jobs.coverage.if = "needs.tests.outputs.applicable"')" "$block"
valued=$(variant cov-valued '.adopted[0].mode = "block" | .records[0].mode = "block" | .evidence.commands[3].required_flags = [{"flag": "--cov", "form": "valued"}]')
run_case "valued coverage flag met, block" 0 "met coverage: jobs tests, coverage" \
  "$(target cov-valued-met '.jobs.tests.steps[1].run = "pytest --cov=src"')" "$valued"
run_case "valued coverage flag empty, block" 1 "unmet coverage: no literal coverage command" \
  "$(target cov-valued-empty '.jobs.tests.steps[1].run = "pytest --cov="')" "$valued"
run_case "valued coverage flag in bare form, block" 1 "unmet coverage: no literal coverage command" \
  "$(target cov-valued-bare '.jobs.tests.steps[1].run = "pytest --cov"')" "$valued"

# Builds: the id flag takes the build id as a separate token or as --flag=id
run_case "wheel with --out-dir=value, block" 0 "met wheel:pkg: job build" \
  "$(target build-eq '.jobs.build.steps[1].run = "uv build --wheel --out-dir=pkg"')" "$block"
run_case "wheel with another --out-dir, block" 1 "unmet wheel:pkg" \
  "$(target build-other '.jobs.build.steps[1].run = "uv build --wheel --out-dir other"')" "$block"

# Routed tests: the sub-gate proves unittest only through the approved routing call and its exact text (C2, C5)
routed_target() { # <name> [yq-edit]: the routed fixture running pytest in unittest, plus one edit
  local d
  d=$(place "$1" routed-ci.yml)
  yq -i '.jobs.unittest.steps[4].run = "pytest"' "$d/.github/workflows/ci.yml"
  if [[ -n ${2:-} ]]; then yq -i "$2" "$d/.github/workflows/ci.yml"; fi
  echo "$d"
}
run_case "routed tests proven through the sub-gate, report" 0 "met tests: job unittest" \
  "$(routed_target rt-ok)" "$report"
run_case "routed scope ref not approved, report" 0 "REPORT unmet tests:" "$(routed_target rt-ref)" \
  "$(variant rt-ref '.records[0].approved_reusables[0].refs = ["1111111111111111111111111111111111111111"]')"
run_case "routed routing call removed, report" 0 "REPORT unmet tests:" "$(routed_target rt-norouting)" \
  "$(variant rt-norouting '.evidence.calls |= map(select(.purpose != "routing"))')"
rtext=$(routed_target rt-text)
sed -i.bak 's/[$]s[.]result == "success"/$s.result == "succes"/' "$rtext/.github/workflows/ci.yml"
run_case "routed sub-gate text changed by one character, report" 0 "REPORT unmet tests:" "$rtext" "$report"
run_case "routed sub-gate without NEEDS, report" 0 "REPORT unmet tests:" \
  "$(routed_target rt-env 'del(.jobs.tests-success.steps[0].env)')" "$report"
run_case "routed member if names another job, report" 0 "REPORT unmet tests:" \
  "$(routed_target rt-if ".jobs.unittest.if = \"needs.validate.outputs.applicable == 'true'\"")" "$report"

# The real export reports exactly these four lines, in this order
pin "$fx/exported-9a939cb.json"
expected='REPORT unmet coverage: no literal coverage command in a job that CI success needs
REPORT unmet lint: no literal lint command in a job that CI success needs
REPORT unmet tests: no literal tests command in a job that CI success needs
REPORT unmet typecheck: no literal typecheck command in a job that CI success needs'
rc=0
out=$("$install/check-workflow-obligations.sh" --local "$routed" --repo "$repo" --branch main \
  --manifest "$fx/exported-9a939cb.json" 2>&1) || rc=$?
if [[ "$rc" != 0 || "$out" != "$expected" ]]; then
  echo "FAIL real export, exact report lines: exit $rc, output: $out" >&2
  failed=1
else
  echo "ok   real export, exact report lines"
fi

rc=0
out=$("$install/check-workflow-obligations.sh" --local "$ok" 2>&1) || rc=$?
if [[ "$rc" != 2 ]] || ! grep -qF usage <<<"$out"; then
  echo "FAIL usage: exit $rc (want 2), output: $out" >&2
  failed=1
else
  echo "ok   usage"
fi

if [[ -e $tmp/sentinel ]]; then
  echo "FAIL sentinel: target code ran" >&2
  failed=1
else
  echo "ok   target code never runs"
fi
exit "$failed"
