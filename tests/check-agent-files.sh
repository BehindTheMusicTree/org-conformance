#!/usr/bin/env bash
# Offline fixtures for check-agent-files.sh: a root AGENTS.md and no other instruction file.
set -euo pipefail
project="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
failed=0

# run_case <label> <expected-exit> <expected-output-substring-or-empty> [dir]
run_case() {
  local label=$1 want=$2 needle=$3 dir=${4:-$tmp/fx} out rc=0
  out=$("$project/check-agent-files.sh" --local "$dir" --repo r 2>&1) || rc=$?
  if [[ "$rc" != "$want" ]] || { [[ -n "$needle" ]] && ! LC_ALL=C grep -qF -- "$needle" <<<"$out"; }; then
    echo "FAIL $label: exit $rc (want $want), output: $out" >&2
    failed=1
  else
    echo "ok   $label"
  fi
}
reset() {
  rm -rf "$tmp/fx"
  git init -q "$tmp/fx"
  track AGENTS.md
}
# track <path>: write a file and add it to the index
track() {
  mkdir -p "$(dirname "$tmp/fx/$1")"
  echo x > "$tmp/fx/$1"
  git -C "$tmp/fx" add -f -- "$1"
}

reset
track .agents/rules/a.md
track .github/workflows/ci.yml
track docs/claude.md
run_case "compliant repository" 0 "ok   r"

reset
git -C "$tmp/fx" rm -qf AGENTS.md
run_case "missing AGENTS.md" 1 "FAIL AGENTS.md"
echo x > "$tmp/fx/AGENTS.md"
run_case "untracked AGENTS.md" 1 "FAIL AGENTS.md"
track docs/AGENTS.md
run_case "nested AGENTS.md only" 1 "FAIL AGENTS.md"
rm "$tmp/fx/AGENTS.md"
ln -s docs/AGENTS.md "$tmp/fx/AGENTS.md"
git -C "$tmp/fx" add AGENTS.md
run_case "AGENTS.md is a link" 1 "FAIL AGENTS.md"

for path in CLAUDE.md GEMINI.md .claude/settings.json .github/copilot-instructions.md \
  .github/instructions/a.instructions.md .cursorrules .cursor/rules/a.mdc .windsurfrules \
  .windsurf/rules/a.md .clinerules .clinerules/a.md; do
  for at in "$path" "pkg/sub dir/$path"; do
    reset
    track "$at"
    run_case "forbidden $at" 1 "FAIL $at:"
  done
done

reset
# Added to the index only: not every filesystem accepts such a name.
git -C "$tmp/fx" update-index --add --cacheinfo "100644,$(git -C "$tmp/fx" rev-parse :AGENTS.md),"$'\377/CLAUDE.md'
LC_ALL=en_US.UTF-8 run_case "forbidden path that is not UTF-8" 1 "CLAUDE.md:"

reset
ln -s .agents "$tmp/fx/.claude"
git -C "$tmp/fx" add .claude
run_case ".claude link" 1 "FAIL .claude:"

reset
echo '.claude/worktrees/' > "$tmp/fx/.gitignore"
git -C "$tmp/fx" add .gitignore
mkdir -p "$tmp/fx/.claude/worktrees/w"
echo x > "$tmp/fx/.claude/worktrees/w/CLAUDE.md"
run_case "ignored .claude/worktrees is not reported" 0 "ok   r"

mkdir -p "$tmp/fx/sub" "$tmp/plain"
run_case "subdirectory of a repository" 2 "not the root" "$tmp/fx/sub"
run_case "not a git repository" 2 "not the root" "$tmp/plain"
run_case "missing directory" 2 "usage:" "$tmp/absent"

exit "$failed"
