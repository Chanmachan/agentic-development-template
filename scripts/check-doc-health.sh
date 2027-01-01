#!/usr/bin/env bash

FAILED=0
MAX_LINES=50

# 1. AGENTS.md / CLAUDE.md の行数チェック
for file in AGENTS.md CLAUDE.md; do
  if [ -f "$file" ]; then
    lines=$(wc -l < "$file")
    if [ "$lines" -gt "$MAX_LINES" ]; then
      echo "ERROR: $file has $lines lines. Keep it under $MAX_LINES."
      FAILED=1
    fi
  fi
done

# 2. 壊れたファイルパス参照チェック
# grep -oP は macOS 非対応のため grep -oE を使用
# バッククォート内に書かれた "/" を含む文字列のうち、明らかにファイルパスでない
# パターン (slash command / brace 展開 / shell スニペット / プレースホルダ) はスキップする。
# 対象は AGENTS.md / CLAUDE.md に加え、skills/agents/commands/rules/contexts 配下。
POINTER_FILES=(AGENTS.md CLAUDE.md)
for pattern in \
  ".claude/skills/*/SKILL.md" \
  ".claude/agents/*.md" \
  ".claude/agents/reviewers/*.md" \
  ".claude/commands/*.md" \
  ".claude/rules/*.md" \
  "contexts/*.md"
do
  for f in $pattern; do
    [ -f "$f" ] && POINTER_FILES+=("$f")
  done
done

for file in "${POINTER_FILES[@]}"; do
  [ -f "$file" ] || continue
  grep -oE '`[^`]+`' "$file" | tr -d '`' | while read -r path; do
    # Skip slash commands like /clear, /compact, /fix-review (single segment after /)
    [[ "$path" =~ ^/[A-Za-z][A-Za-z0-9_-]*$ ]] && continue
    # Skip brace expansion patterns like contexts/{dev,review}.md
    [[ "$path" == *"{"* || "$path" == *"}"* ]] && continue
    # Skip glob patterns like tasks/done/*.md (pattern reference, not a literal pointer)
    [[ "$path" == *"*"* ]] && continue
    # Skip shell snippets (whitespace or command substitution inside backticks)
    [[ "$path" == *[[:space:]]* ]] && continue
    [[ "$path" == *'$('* ]] && continue
    # Skip placeholder paths like tasks/<id>-todo.md, docs/specs/<feature>/
    [[ "$path" == *"<"* || "$path" == *">"* ]] && continue
    # Skip URIs (e.g. GitHub PR links in command docs)
    [[ "$path" == *"://"* ]] && continue
    # Skip line-number annotations like path/to/file.ext:42
    [[ "$path" =~ :[0-9]+$ ]] && continue
    # Skip ellipsis examples like feature/..., fix/...
    [[ "$path" == *"..."* ]] && continue
    # Skip placeholder path prefixes used in agent/review templates
    [[ "$path" =~ ^path/to/ ]] && continue
    # Skip branch-name examples without a file extension (git.md, plan-mode)
    [[ "$path" =~ ^(feature|fix|update|refactor|chore)/ ]] && [[ "$path" != *.* ]] && continue
    # Skip .git/ — in worktrees .git is a file, so .git/ does not exist
    [[ "$path" == .git/ || "$path" == */.git/ ]] && continue
    # Skip known example directory references with trailing slash (e.g. __tests__/)
    case "$path" in
      __tests__/) continue ;;
    esac

    if [[ "$path" == */* ]] && [ ! -e "$path" ]; then
      echo "WARN: Broken pointer in $file: $path"
    fi
  done
done

exit $FAILED