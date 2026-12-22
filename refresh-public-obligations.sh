#!/usr/bin/env bash
# Refreshes the published public obligations snapshot from a github-config checkout (org-conformance#23). It exports
# twice, proves the export describes that checkout's HEAD on origin/main, pins it in rules.json, and writes both
# files only when check-public-obligations.sh accepts the pair. It never commits or pushes.
#   refresh-public-obligations.sh <github-config-checkout>
# Exit: 0 written or unchanged; 1 refused (checkout, determinism, provenance or policy); 2 usage, tool or export failure.
set -euo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
fail() { echo "ERROR refresh-public-obligations: $*" >&2; exit 1; }
die() { echo "ERROR refresh-public-obligations: $*" >&2; exit 2; }

(($# == 1)) && [[ -n $1 ]] || { echo "usage: $0 <github-config-checkout>" >&2; exit 2; }
for tool in jq git shasum cmp; do
  command -v "$tool" >/dev/null || die "missing tool: $tool"
done
[[ -d $1 ]] || die "not a directory: $1"
dir=$(cd "$1" && pwd)

# The checkout must be github-config, clean, and at a revision that was reviewed on origin/main.
url=$(git -C "$dir" remote get-url origin) || fail "not a github-config checkout"
[[ $url =~ [/:]BehindTheMusicTree/github-config(\.git)?$ ]] || fail "not a github-config checkout"
status=$(git -C "$dir" status --porcelain) || die "cannot read checkout status"
[[ -z $status ]] || fail "checkout is dirty"
git -C "$dir" fetch -q origin main || die "cannot fetch origin/main"
head=$(git -C "$dir" rev-parse HEAD) || die "cannot read HEAD"
git -C "$dir" merge-base --is-ancestor "$head" origin/main || fail "HEAD is not on origin/main"

# Two exports of the same revision must be byte-identical. A failing export ends the refresh with its own code.
export_script=$dir/scripts/export-public-obligations.sh
[[ -x $export_script ]] || die "no export script at scripts/export-public-obligations.sh"
tmp=$(mktemp -d) || die "cannot create a temporary directory"
trap 'rm -rf "$tmp"' EXIT
for n in 1 2; do
  rc=0
  (cd "$dir" && "$export_script") >"$tmp/export$n.json" 2>"$tmp/export$n.err" || rc=$?
  if ((rc != 0)); then cat "$tmp/export$n.err" >&2; exit "$rc"; fi
done
cmp -s "$tmp/export1.json" "$tmp/export2.json" || fail "export is not deterministic"

source_sha=$(jq -er '.source_sha' "$tmp/export1.json") || fail "export has no source_sha"
[[ $source_sha == "$head" ]] || fail "export source_sha differs from HEAD"

# The pair is prepared outside the tracked files: the export byte for byte, and rules.json with its pin.
pair=$tmp/pair
mkdir -p "$pair/checks"
cp "$tmp/export1.json" "$pair/checks/public-obligations.json"
digest=$(shasum -a 256 "$pair/checks/public-obligations.json") || die "cannot hash the snapshot"
digest=${digest%% *}
jq --arg source "$source_sha" --arg digest "$digest" '.policy = {source_sha: $source, sha256: $digest}' \
  "$root/rules.json" >"$pair/rules.json" || die "cannot pin rules.json"

# Nothing is written unless the prepared pair passes the consumer check; its exit code is kept.
rc=0
"$root/check-public-obligations.sh" --manifest "$pair/checks/public-obligations.json" --rules "$pair/rules.json" || rc=$?
((rc == 0)) || exit "$rc"

snapshot=$root/checks/public-obligations.json
if cmp -s "$snapshot" "$pair/checks/public-obligations.json" && cmp -s "$root/rules.json" "$pair/rules.json"; then
  echo "unchanged"
  exit 0
fi
mkdir -p "$root/checks"
cp "$pair/checks/public-obligations.json" "$snapshot"
cp "$pair/rules.json" "$root/rules.json"
echo "written: source_sha $source_sha, sha256 $digest"
if git -C "$root" rev-parse --git-dir >/dev/null 2>&1; then
  git -C "$root" status --short -- checks/public-obligations.json rules.json
  git -C "$root" diff --stat -- rules.json
fi
