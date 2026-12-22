#!/usr/bin/env bash
# Keep the root AGENTS.md the only instruction source among the files git tracks.
set -euo pipefail
shopt -s extglob
# Match bytes: in a UTF-8 locale a path that is not valid UTF-8 can escape the patterns.
export LC_ALL=C
[[ ${1:-} == --local && -d ${2:-} && ${3:-} == --repo && -n ${4:-} && $# == 4 ]] || { echo 'usage: check-agent-files.sh --local <dir> --repo <name>' >&2; exit 2; }
root=$2 repo=$4
# A subdirectory of a checkout would list only its own files and could pass wrongly.
prefix=$(git -C "$root" rev-parse --show-prefix) && [[ -z "$prefix" ]] || { echo "FAIL: $root is not the root of a git work tree" >&2; exit 2; }
files=$(mktemp)
trap 'rm -f "$files"' EXIT
git -C "$root" ls-files --stage -z >"$files" || { echo "FAIL: cannot list the files of $root" >&2; exit 2; }

errors=0
agents=0
while IFS= read -r -d '' entry; do
  mode=${entry%% *} path=${entry#*$'\t'}
  [[ "$path" == AGENTS.md && "$mode" == 100@(644|755) ]] && agents=1
  if [[ "/$path" =~ /(CLAUDE\.md|GEMINI\.md)$ ||
        "/$path/" =~ /(\.claude|\.github/instructions|\.cursor/rules|\.windsurf/rules|\.github/copilot-instructions\.md|\.cursorrules|\.windsurfrules|\.clinerules)/ ]]; then
    echo "FAIL $path: instructions belong in AGENTS.md"; errors=1
  fi
done <"$files"
if [[ $agents == 0 ]]; then echo 'FAIL AGENTS.md: the root file must be a tracked regular file'; errors=1; fi

if [[ $errors == 0 ]]; then echo "ok   $repo"; fi
exit "$errors"
