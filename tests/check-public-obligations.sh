#!/usr/bin/env bash
# Offline fixtures for check-public-obligations.sh. A fake curl first on PATH answers the repository lookups from
# a table and logs every call, so no case reaches the network.
set -euo pipefail
project="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
failed=0
fx="$project/tests/fixtures/obligations"
real="$fx/exported-9a939cb.json"
api="$tmp/api"
bin="$tmp/bin"
mkdir -p "$api" "$bin"

cp "$project/tests/fixtures/public-obligations/fake-curl" "$bin/curl"
export PATH="$bin:$PATH" FAKE_API="$api" GITHUB_API_URL=https://api.github.test
unset GITHUB_TOKEN

# reset_api: both repositories of the reviewed export answer as public
reset_api() {
  rm -f "$api"/*
  api_answer agent-config-public 200
  api_answer github-workflows 200
}
# api_answer <repo> <http-code> [body]: the fake API's answer for one repository
api_answer() {
  local body=${3:-'{"private": false}'}
  printf '%s' "$2" >"$api/$1.code"
  printf '%s\n' "$body" >"$api/$1.body"
}
# pin <rules-out> <manifest> [source_sha]: a rules.json whose policy pin matches the manifest, unless a SHA is forced
pin() {
  local out=$1 manifest=$2 digest sha=${3:-}
  digest=$(shasum -a 256 "$manifest" | cut -d' ' -f1)
  [[ -n $sha ]] || sha=$(jq -r .source_sha "$manifest")
  jq --arg sha "$sha" --arg digest "$digest" '. + {policy: {source_sha: $sha, sha256: $digest}}' \
    "$project/rules.json" >"$out"
}
# variant <name> <jq-filter>: a snapshot derived from the reviewed export
variant() { jq "$2" "$real" >"$tmp/$1.json"; echo "$tmp/$1.json"; }

# check <label> <want-exit> <needle> <rules> <manifest>: runs the checker against the fake API
check() {
  local label=$1 want=$2 needle=$3 rules=$4 manifest=$5 out rc=0
  rm -f "$api/calls"
  out=$("$project/check-public-obligations.sh" --rules "$rules" --manifest "$manifest" 2>&1) || rc=$?
  if [[ "$rc" != "$want" ]] || { [[ -n "$needle" ]] && ! grep -qF -- "$needle" <<<"$out"; }; then
    echo "FAIL $label: exit $rc (want $want), output: $out" >&2
    failed=1
  else
    echo "ok   $label"
  fi
}
# no_call <label>: the fake API must not have been reached
no_call() {
  if [[ -s $api/calls ]]; then
    echo "FAIL $1: the API was called" >&2
    failed=1
  else
    echo "ok   $1"
  fi
}

reset_api
pinned="$tmp/rules-real.json"
pin "$pinned" "$real"
check "real export, both repositories public" 0 "OK public-obligations: 2 repositories verified public" "$pinned" "$real"

jq 'del(.policy)' "$project/rules.json" >"$tmp/rules-nopolicy.json"
check "no snapshot and no pin, notice" 0 "NOTICE no snapshot published" "$tmp/rules-nopolicy.json" "$tmp/absent.json"
check "snapshot without pin fails" 1 "must be published together" "$tmp/rules-nopolicy.json" "$real"
check "pin without snapshot fails" 1 "must be published together" "$pinned" "$tmp/absent.json"

tampered="$tmp/tampered.json"
cp "$real" "$tampered"
echo >>"$tampered"
check "edited snapshot fails the digest" 1 "digest does not match" "$pinned" "$tampered"

wrong_sha="$tmp/rules-wrong-sha.json"
pin "$wrong_sha" "$real" 0000000000000000000000000000000000000000
check "source_sha mismatch fails" 1 "source_sha does not match" "$wrong_sha" "$real"

unknown=$(variant unknown '.evidence.unexpected = true')
pin "$tmp/rules-unknown.json" "$unknown"
check "unknown evidence key fails the schema" 1 "invalid snapshot" "$tmp/rules-unknown.json" "$unknown"

api_answer github-workflows 200 '{"private": true}'
check "private repository fails" 1 "repo github-workflows is not a public BehindTheMusicTree repository" "$pinned" "$real"
api_answer github-workflows 404 '{"message": "Not Found"}'
check "repository answering 404 fails" 1 "repo github-workflows is not a public BehindTheMusicTree repository" "$pinned" "$real"
api_answer github-workflows 500 '{}'
check "server error, exit 2" 2 "cannot verify repo github-workflows (HTTP 500)" "$pinned" "$real"
reset_api
touch "$api/github-workflows.fail"
check "curl failure, exit 2" 2 "cannot verify repo github-workflows (curl failed)" "$pinned" "$real"
reset_api

bad=$(variant bad-name '.records[0].approved_reusables[0].repo = "a/b"')
pin "$tmp/rules-bad.json" "$bad"
check "repository name with a slash fails the name check" 1 "invalid repository name in snapshot: a/b" "$tmp/rules-bad.json" "$bad"
no_call "invalid repository name never reaches the API"
reset_api

saved_api=$GITHUB_API_URL
unset GITHUB_API_URL
check "missing GITHUB_API_URL, exit 2" 2 "GITHUB_API_URL is required" "$pinned" "$real"
export GITHUB_API_URL=$saved_api

export GITHUB_TOKEN=test-token
check "token is sent when set" 0 "OK public-obligations" "$pinned" "$real"
if grep -qF 'Authorization: Bearer test-token' "$api/calls"; then
  echo "ok   token header reaches curl"
else
  echo "FAIL token header reaches curl" >&2
  failed=1
fi
unset GITHUB_TOKEN
check "no token, no authorization header" 0 "OK public-obligations" "$pinned" "$real"
if grep -qF 'Authorization' "$api/calls"; then
  echo "FAIL no token: authorization header sent" >&2
  failed=1
else
  echo "ok   no token, no authorization header"
fi

exit "$failed"
