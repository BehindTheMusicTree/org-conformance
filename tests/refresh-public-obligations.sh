#!/usr/bin/env bash
# Offline fixtures for refresh-public-obligations.sh. A bare github-config remote, a fake export (a test double for
# scripts/export-public-obligations.sh) and a fake curl stand in for the producer and GitHub. Nothing leaves tmp.
set -euo pipefail
project="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
failed=0
fx="$project/tests/fixtures/public-obligations"

export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.invalid
export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.invalid
export FAKE_FIXTURE="$project/tests/fixtures/obligations/exported-9a939cb.json"
export FAKE_EXPORT_STATE="$tmp/export-state" FAKE_API="$tmp/api" GITHUB_API_URL=https://api.github.test
mkdir -p "$FAKE_API" "$tmp/bin"
cp "$fx/fake-curl" "$tmp/bin/curl"
export PATH="$tmp/bin:$PATH"

# api_answer <repo> <http-code> [body]: the fake API's answer for one repository
api_answer() {
  local body=${3:-'{"private": false}'}
  printf '%s' "$2" >"$FAKE_API/$1.code"
  printf '%s\n' "$body" >"$FAKE_API/$1.body"
}
reset_api() {
  rm -f "$FAKE_API"/*
  api_answer agent-config-public 200
  api_answer github-workflows 200
}

# The producer: a bare remote named like the real one, whose main holds the fake export.
srv=$tmp/srv/BehindTheMusicTree/github-config.git
src=$tmp/src
git init -q --bare -b main "$srv"
git init -q -b main "$src"
mkdir -p "$src/scripts"
cp "$fx/fake-export.sh" "$src/scripts/export-public-obligations.sh"
chmod +x "$src/scripts/export-public-obligations.sh"
git -C "$src" add -A
git -C "$src" commit -qm "producer at reviewed revision"
git -C "$src" remote add origin "$srv"
git -C "$src" push -q origin main

# new_install: a copy of the org-conformance files under git, so a refused run can be shown to leave them untouched
install=$tmp/install
new_install() {
  rm -rf "$install"
  mkdir -p "$install/checks"
  cp "$project/refresh-public-obligations.sh" "$project/check-public-obligations.sh" "$install/"
  cp "$project/checks/policy-pin.sh" "$project/checks/workflow-obligations.jq" "$project/checks/workflow-graph.jq" \
    "$install/checks/"
  jq 'del(.policy)' "$project/rules.json" >"$install/rules.json"
  git init -q -b main "$install"
  git -C "$install" add -A
  git -C "$install" commit -qm "org-conformance at reviewed revision"
}
# new_checkout: a fresh clone of the producer, with the export state reset
checkout=$tmp/checkout
new_checkout() {
  rm -rf "$checkout" "$FAKE_EXPORT_STATE"
  git clone -q "$srv" "$checkout"
}

# refresh <label> <want-exit> <needle> [export-mode]: refreshes the prepared checkout into the prepared install.
# A refused run must leave the install's tracked files exactly as committed.
refresh() {
  local label=$1 want=$2 needle=$3 mode=${4:-} out rc=0
  out=$(env FAKE_EXPORT_MODE="$mode" "$install/refresh-public-obligations.sh" "$checkout" 2>&1) || rc=$?
  if [[ "$rc" != "$want" ]] || { [[ -n "$needle" ]] && ! grep -qF -- "$needle" <<<"$out"; }; then
    echo "FAIL $label: exit $rc (want $want), output: $out" >&2
    failed=1
  else
    echo "ok   $label"
  fi
  if ((want != 0)) && [[ -n $(git -C "$install" status --porcelain) ]]; then
    echo "FAIL $label: tracked files changed" >&2
    failed=1
  fi
}

reset_api
new_install
new_checkout
head=$(git -C "$checkout" rev-parse HEAD)
refresh "clean checkout writes the pair" 0 "written: source_sha $head"
expected=$tmp/expected.json
jq --arg sha "$head" '.source_sha = $sha' "$FAKE_FIXTURE" >"$expected"
if cmp -s "$expected" "$install/checks/public-obligations.json"; then
  echo "ok   snapshot is the export byte for byte, pinned to HEAD"
else
  echo "FAIL snapshot differs from the export" >&2
  failed=1
fi
if "$install/check-public-obligations.sh" >/dev/null 2>&1; then
  echo "ok   written pair passes the consumer check"
else
  echo "FAIL written pair fails the consumer check" >&2
  failed=1
fi
refresh "same export again is unchanged" 0 "unchanged"

new_install
new_checkout
echo dirty >"$checkout/untracked"
refresh "dirty checkout is refused" 1 "checkout is dirty"

new_install
new_checkout
git -C "$checkout" commit -q --allow-empty -m "not reviewed"
refresh "HEAD off origin/main is refused" 1 "HEAD is not on origin/main"

new_install
new_checkout
git -C "$checkout" remote set-url origin "$tmp/srv/Other/github-config.git"
refresh "wrong remote is refused" 1 "not a github-config checkout"

new_install
new_checkout
refresh "non-deterministic export is refused" 1 "export is not deterministic" nondet

new_install
new_checkout
refresh "export of another revision is refused" 1 "export source_sha differs from HEAD" other-sha

new_install
new_checkout
refresh "failing export keeps its exit code" 2 "FAIL public obligations: fake failure" fail

new_install
new_checkout
api_answer github-workflows 200 '{"private": true}'
refresh "private repository in the export is refused" 1 "repo github-workflows is not a public BehindTheMusicTree repository"
reset_api

exit "$failed"
