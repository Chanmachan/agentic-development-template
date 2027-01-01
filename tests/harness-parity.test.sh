#!/usr/bin/env bash
# Drift gate for files that are intentionally kept byte-identical across the
# .claude and .codex harnesses (ADR 0006 §2: each harness keeps its own copy
# of these scripts for standalone readability, rather than sharing a single
# file — but that only stays safe if the copies never diverge).
#
# If this test fails, someone edited one copy without updating its sibling.
# Fix: copy the file you intended to change over its pair (or vice versa) so
# both harnesses stay in sync, then re-run this test.
#
# Also enforces .claude/rules/tasks.md shape: no YAML frontmatter, at most 40 lines, required headings.
# Also checks that PR template headings match across three files, and that the handoff / investigator / plan-mode / planner copies share the same section.
#
# Run: bash tests/harness-parity.test.sh
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

PASS=0
FAIL=0
ok()  { printf '  \033[32mPASS\033[0m %s\n' "$1"; PASS=$((PASS + 1)); }
bad() { printf '  \033[31mFAIL\033[0m %s\n' "$1"; FAIL=$((FAIL + 1)); }

PAIRS=(
  ".claude/hooks/post-lint.sh:.codex/hooks/post-lint.sh"
  ".claude/hooks/stop-check.sh:.codex/hooks/stop-check.sh"
  ".claude/hooks/protect-config.sh:.codex/hooks/protect-config.sh"
  ".claude/hooks/lib/profile.sh:.codex/hooks/lib/profile.sh"
  ".claude/hooks/git-guard.sh:.codex/hooks/git-guard.sh"
  ".claude/hooks/protect-shell.sh:.codex/hooks/protect-shell.sh"
)

# suggest-compact.mjs is deliberately NOT paired: the two harnesses gate it at
# different profiles (.claude = standard and strict, .codex = strict only), so
# byte-equality would be the wrong invariant. Any other divergence between the
# two copies is unguarded — check it by hand when editing either one.

for pair in "${PAIRS[@]}"; do
  a="${pair%%:*}"
  b="${pair#*:}"
  a_path="$REPO_ROOT/$a"
  b_path="$REPO_ROOT/$b"

  if [ ! -f "$a_path" ]; then
    bad "$a is missing"
    continue
  fi
  if [ ! -f "$b_path" ]; then
    bad "$b is missing"
    continue
  fi

  if diff -q "$a_path" "$b_path" >/dev/null 2>&1; then
    ok "$a and $b are byte-identical"
  else
    bad "$a and $b have drifted — update both copies to match, then re-run this test. diff:
$(diff "$a_path" "$b_path")"
  fi
done


# .codex/rules/ must not contain .md (ADR 0008 (d)); missing dir PASSes.
CODEX_RULES_DIR="$REPO_ROOT/.codex/rules"
CODEX_RULES_HINT="Codex .codex/rules/ is for .rules (Starlark execpolicy) only — .md is not read. Keep rules in .claude/rules/ and reference them from AGENTS.md."

if [ -d "$CODEX_RULES_DIR" ]; then
  found_md=0
  _codex_rules_find="$(mktemp)"
  if find -L "$CODEX_RULES_DIR/" -iname '*.md' -print0 >"$_codex_rules_find"; then
    while IFS= read -r -d '' md; do
      found_md=1
      bad "unexpected .md under .codex/rules/: $md — $CODEX_RULES_HINT"
    done <"$_codex_rules_find"
    if [ "$found_md" -eq 0 ]; then
      ok ".codex/rules/ has no .md files"
    fi
  else
    bad "find failed while scanning .codex/rules/ — $CODEX_RULES_HINT"
  fi
  rm -f "$_codex_rules_find"
else
  ok ".codex/rules/ absent (expected)"
fi

TASKS_RULE="$REPO_ROOT/.claude/rules/tasks.md"
TASKS_RULE_HINT="Keep the body short (always loaded); move detail to README or a skill. See ADR 0009 (a)."
if [ -f "$TASKS_RULE" ]; then
  first_line="$(head -n 1 "$TASKS_RULE")"
  if [ "$first_line" = "---" ]; then
    bad ".claude/rules/tasks.md must not start with YAML frontmatter (first line is ---). $TASKS_RULE_HINT"
  else
    ok ".claude/rules/tasks.md has no YAML frontmatter"
  fi
  line_count="$(wc -l <"$TASKS_RULE" | tr -d ' ')"
  if [ "$line_count" -le 40 ]; then
    ok ".claude/rules/tasks.md is at most 40 lines ($line_count)"
  else
    bad ".claude/rules/tasks.md exceeds 40 lines ($line_count). $TASKS_RULE_HINT"
  fi
  tasks_headings_ok=1
  for heading in "## Layout" "## Registry" "## Lifecycle"; do
    if ! grep -Fxq "$heading" "$TASKS_RULE"; then
      bad ".claude/rules/tasks.md is missing required heading (full line): $heading"
      tasks_headings_ok=0
    fi
  done
  if [ "$tasks_headings_ok" -eq 1 ]; then
    ok ".claude/rules/tasks.md has required headings ## Layout, ## Registry, ## Lifecycle"
  fi
else
  bad ".claude/rules/tasks.md is missing. Derived projects that store this rule elsewhere may remove this check from harness-parity.test.sh."
fi

PR_HEADINGS_EXPECTED="$(printf '%s\n' \
  '## 概要' \
  '## 変更内容' \
  '## 変更理由' \
  '## 動作確認方法' \
  '## 備考（任意）')"

pr_template_headings() {
  local path="$1"
  local start_line="${2:-1}"
  awk -v start="$start_line" 'NR >= start && /^## / { print }' "$path"
}

check_pr_template_headings() {
  local rel="$1"
  local path="$REPO_ROOT/$rel"
  local start_line="${2:-1}"

  if [ ! -f "$path" ]; then
    bad "$rel: PR template headings — file missing"
    return
  fi

  local actual
  actual="$(pr_template_headings "$path" "$start_line")"
  if [ -z "$actual" ]; then
    bad "$rel: PR template headings — no headings found"
    return
  fi

  if [ "$actual" = "$PR_HEADINGS_EXPECTED" ]; then
    ok "$rel: PR template headings match"
  else
    bad "$rel: PR template headings mismatch — got:
$actual"
  fi
}

git_md_pr_start=1
git_md_path="$REPO_ROOT/.claude/rules/git.md"
if [ -f "$git_md_path" ]; then
  _git_pr_tpl_line="$(grep -n '^## Pull Request Template$' "$git_md_path" | head -1 | cut -d: -f1)"
  if [ -n "$_git_pr_tpl_line" ]; then
    git_md_pr_start=$((_git_pr_tpl_line + 1))
  fi
fi

check_pr_template_headings ".github/pull_request_template.md"
check_pr_template_headings ".cursor/rules/pull-request.mdc"
check_pr_template_headings ".claude/rules/git.md" "$git_md_pr_start"

extract_markdown_section() {
  local path="$1"
  local heading="$2"
  local start_line end_rel last_line

  start_line="$(grep -Fxn "$heading" "$path" | head -1 | cut -d: -f1)"
  if [ -z "$start_line" ]; then
    return
  fi

  end_rel="$(tail -n +"$((start_line + 1))" "$path" | grep -n '^## ' | head -1 | cut -d: -f1)"
  if [ -n "$end_rel" ]; then
    last_line=$((start_line + end_rel - 1))
    sed -n "${start_line},${last_line}p" "$path"
  else
    tail -n +"$start_line" "$path"
  fi
}

compare_sections() {
  local label="$1"
  local path_a="$2"
  local path_b="$3"
  local heading="$4"

  if [ ! -f "$path_a" ]; then
    bad "$label: $path_a is missing"
    return
  fi
  if [ ! -f "$path_b" ]; then
    bad "$label: $path_b is missing"
    return
  fi

  local sec_a sec_b
  sec_a="$(extract_markdown_section "$path_a" "$heading")"
  sec_b="$(extract_markdown_section "$path_b" "$heading")"

  if [ -z "$sec_a" ] || [ -z "$sec_b" ]; then
    bad "$label: empty section ($heading)"
    return
  fi

  if [ "$sec_a" = "$sec_b" ]; then
    ok "$label: $heading sections match"
  else
    bad "$label: $heading sections differ —
$(diff -u <(printf '%s\n' "$sec_a") <(printf '%s\n' "$sec_b") || true)"
  fi
}

compare_between_markers() {
  local label="$1"
  local path_a="$2"
  local path_b="$3"
  local start_marker="$4"
  local end_marker="$5"

  if [ ! -f "$path_a" ]; then
    bad "$label: $path_a is missing"
    return
  fi
  if [ ! -f "$path_b" ]; then
    bad "$label: $path_b is missing"
    return
  fi

  local start_a end_a start_b end_b
  start_a="$(grep -Fxn "$start_marker" "$path_a" | head -1 | cut -d: -f1)"
  end_a="$(grep -Fxn "$end_marker" "$path_a" | head -1 | cut -d: -f1)"
  start_b="$(grep -Fxn "$start_marker" "$path_b" | head -1 | cut -d: -f1)"
  end_b="$(grep -Fxn "$end_marker" "$path_b" | head -1 | cut -d: -f1)"

  if [ -z "$start_a" ] || [ -z "$end_a" ] || [ -z "$start_b" ] || [ -z "$end_b" ]; then
    bad "$label: missing start or end marker (start_a=$start_a end_a=$end_a start_b=$start_b end_b=$end_b)"
    return
  fi

  if [ "$start_a" -ge "$end_a" ] || [ "$start_b" -ge "$end_b" ]; then
    bad "$label: start marker must precede end marker"
    return
  fi

  local block_a block_b
  block_a="$(sed -n "${start_a},$((end_a - 1))p" "$path_a")"
  block_b="$(sed -n "${start_b},$((end_b - 1))p" "$path_b")"

  if [ -z "$block_a" ] || [ -z "$block_b" ]; then
    bad "$label: empty range between markers"
    return
  fi

  if [ "$block_a" = "$block_b" ]; then
    ok "$label: range between markers matches"
  else
    bad "$label: range between markers differs —
$(diff -u <(printf '%s\n' "$block_a") <(printf '%s\n' "$block_b") || true)"
  fi
}

compare_sections \
  "handoff 手順" \
  "$REPO_ROOT/.claude/commands/handoff.md" \
  "$REPO_ROOT/.agents/skills/handoff/SKILL.md" \
  "## 手順"

compare_sections \
  "investigator Rules" \
  "$REPO_ROOT/.claude/agents/investigator.md" \
  "$REPO_ROOT/.codex/agents/investigator.toml" \
  "## Rules"

compare_between_markers \
  "plan-mode draft section" \
  "$REPO_ROOT/.claude/skills/plan-mode/SKILL.md" \
  "$REPO_ROOT/.agents/skills/plan-mode/SKILL.md" \
  "### 2. 計画と記録を書く" \
  "### 3. 承認を得る"

compare_between_markers \
  "planner draft section" \
  "$REPO_ROOT/.claude/agents/planner.md" \
  "$REPO_ROOT/.codex/agents/planner.toml" \
  "3. **Draft the plan**" \
  "## Rules"

plan_mode_approval_list_path_a="$REPO_ROOT/.claude/skills/plan-mode/SKILL.md"
plan_mode_approval_list_path_b="$REPO_ROOT/.agents/skills/plan-mode/SKILL.md"
plan_mode_approval_list_start_pat='- 記録に .承認の一覧: 当たる'
plan_mode_approval_list_end_pat='- 計画への指摘があれば'
if [ ! -f "$plan_mode_approval_list_path_a" ] || [ ! -f "$plan_mode_approval_list_path_b" ]; then
  bad "plan-mode approval list section: plan-mode SKILL.md missing"
else
  plan_mode_approval_list_start_a="$(grep -n -e "$plan_mode_approval_list_start_pat" "$plan_mode_approval_list_path_a" | head -1 | cut -d: -f1)"
  plan_mode_approval_list_end_a="$(grep -n -e "$plan_mode_approval_list_end_pat" "$plan_mode_approval_list_path_a" | head -1 | cut -d: -f1)"
  plan_mode_approval_list_start_b="$(grep -n -e "$plan_mode_approval_list_start_pat" "$plan_mode_approval_list_path_b" | head -1 | cut -d: -f1)"
  plan_mode_approval_list_end_b="$(grep -n -e "$plan_mode_approval_list_end_pat" "$plan_mode_approval_list_path_b" | head -1 | cut -d: -f1)"
  if [ -z "$plan_mode_approval_list_start_a" ] || [ -z "$plan_mode_approval_list_end_a" ] \
    || [ -z "$plan_mode_approval_list_start_b" ] || [ -z "$plan_mode_approval_list_end_b" ]; then
    bad "plan-mode approval list section: missing approval-list bullets (start_a=$plan_mode_approval_list_start_a end_a=$plan_mode_approval_list_end_a start_b=$plan_mode_approval_list_start_b end_b=$plan_mode_approval_list_end_b)"
  elif [ "$plan_mode_approval_list_start_a" -gt "$plan_mode_approval_list_end_a" ] \
    || [ "$plan_mode_approval_list_start_b" -gt "$plan_mode_approval_list_end_b" ]; then
    bad "plan-mode approval list section: start line must precede end line"
  else
    plan_mode_approval_list_block_a="$(sed -n "${plan_mode_approval_list_start_a},${plan_mode_approval_list_end_a}p" "$plan_mode_approval_list_path_a")"
    plan_mode_approval_list_block_b="$(sed -n "${plan_mode_approval_list_start_b},${plan_mode_approval_list_end_b}p" "$plan_mode_approval_list_path_b")"
    if [ -z "$plan_mode_approval_list_block_a" ] || [ -z "$plan_mode_approval_list_block_b" ]; then
      bad "plan-mode approval list section: empty range"
    elif [ "$plan_mode_approval_list_block_a" = "$plan_mode_approval_list_block_b" ]; then
      ok "plan-mode approval list section: bullets match"
    else
      bad "plan-mode approval list section: bullets differ —
$(diff -u <(printf '%s\n' "$plan_mode_approval_list_block_a") <(printf '%s\n' "$plan_mode_approval_list_block_b") || true)"
    fi
  fi
fi

DEV_FLOW_REF="docs/specs/dev-flow.md"
for dev_flow_doc in \
  "AGENTS.md" \
  "CLAUDE.md" \
  ".claude/rules/tasks.md" \
  ".claude/rules/model-roles.md" \
  ".claude/skills/plan-mode/SKILL.md" \
  ".agents/skills/plan-mode/SKILL.md" \
  ".claude/skills/orchestration/SKILL.md" \
  ".cursor/README.md"
do
  dev_flow_path="$REPO_ROOT/$dev_flow_doc"
  if [ ! -f "$dev_flow_path" ]; then
    bad "$dev_flow_doc: missing — expected reference to $DEV_FLOW_REF"
    continue
  fi
  if grep -Fq "$DEV_FLOW_REF" "$dev_flow_path"; then
    ok "$dev_flow_doc: references $DEV_FLOW_REF"
  else
    bad "$dev_flow_doc: missing reference to $DEV_FLOW_REF"
  fi
done

echo
echo "----------------------------------------"
echo "PASS=$PASS  FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
