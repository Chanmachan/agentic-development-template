#!/usr/bin/env bash
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

PASS=0
FAIL=0
ok()  { printf '  \033[32mPASS\033[0m %s\n' "$1"; PASS=$((PASS + 1)); }
bad() { printf '  \033[31mFAIL\033[0m %s\n' "$1"; FAIL=$((FAIL + 1)); }

FILES=(
  ".claude/commands/land-task.md"
  ".agents/skills/land-task/SKILL.md"
)

MEMORY_NAMES=(
  local-dev-ports-owned-by-worktree
  approval-and-handoff-discipline
  git-commit-no-tail-pipe
)

check_file() {
  local rel="$1"
  local path="$REPO_ROOT/$rel"

  if [ ! -f "$path" ]; then
    bad "$rel is missing"
    return
  fi

  local merge_lines
  merge_lines="$(grep -n 'gh pr merge' "$path" || true)"
  if [ -z "$merge_lines" ]; then
    bad "$rel: no gh pr merge line"
  else
    local line_no content line
    while IFS= read -r line; do
      line_no="${line%%:*}"
      content="${line#*:}"
      if [[ "$content" == *--match-head-commit* ]]; then
        ok "$rel:$line_no gh pr merge includes --match-head-commit"
      else
        bad "$rel:$line_no gh pr merge missing --match-head-commit"
      fi
      if [[ "$content" == *--delete-branch* ]]; then
        bad "$rel:$line_no gh pr merge must not include --delete-branch"
      else
        ok "$rel:$line_no gh pr merge has no --delete-branch"
      fi
    done <<<"$merge_lines"
  fi

  if grep -q 'git merge-base --is-ancestor origin/main' "$path"; then
    ok "$rel includes merge-base ancestor check"
  else
    bad "$rel missing git merge-base --is-ancestor origin/main"
  fi

  local procedure_start done_line upsert_line
  procedure_start="$(grep -n '^## 手順' "$path" | head -1 | cut -d: -f1)"
  if [ -z "$procedure_start" ]; then
    bad "$rel: ## 手順 section not found"
  else
    done_line="$(tail -n +"$procedure_start" "$path" | grep -n 'tasks/done/<task-id>\.md' | head -1 | cut -d: -f1)"
    upsert_line="$(tail -n +"$procedure_start" "$path" | grep -n 'sync-tasks.sh upsert' | head -1 | cut -d: -f1)"
    if [ -z "$done_line" ] || [ -z "$upsert_line" ]; then
      bad "$rel: could not find done path or upsert in 手順 (done=$done_line upsert=$upsert_line)"
    elif [ "$done_line" -lt "$upsert_line" ]; then
      ok "$rel: tasks/done before sync-tasks upsert in 手順 ($done_line < $upsert_line)"
    else
      bad "$rel: tasks/done must appear before sync-tasks upsert in 手順 ($done_line >= $upsert_line)"
    fi
  fi

  local name
  for name in "${MEMORY_NAMES[@]}"; do
    if grep -qF "$name" "$path"; then
      bad "$rel must not contain memory name: $name"
    else
      ok "$rel has no memory name: $name"
    fi
  done
}

for f in "${FILES[@]}"; do
  check_file "$f"
done

echo
echo "----------------------------------------"
echo "PASS=$PASS  FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
