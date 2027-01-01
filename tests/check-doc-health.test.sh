#!/usr/bin/env bash
# Test for scripts/check-doc-health.sh broken-pointer detection.
# Runs the hook against fixture AGENTS.md/CLAUDE.md in a temp dir and asserts
# that slash commands, brace expansion, and shell snippets are not reported,
# while truly missing path-like references still are.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HOOK="$REPO_ROOT/scripts/check-doc-health.sh"

CLEANUP_DIRS=""
cleanup() { rm -rf $CLEANUP_DIRS; }
trap cleanup EXIT

TMP="$(mktemp -d)"
CLEANUP_DIRS="$CLEANUP_DIRS $TMP"

cat >"$TMP/AGENTS.md" <<'EOF'
# Fixture
- ideas: `idea/`
- existing: `docs/`
EOF

cat >"$TMP/CLAUDE.md" <<'EOF'
# Fixture
- Slash command: `/clear`
- Slash command: `/compact`
- Slash command: `/fix-review`
- Brace expansion: `contexts/{a,b,c}.md`
- Shell snippet: `claude --append-system-prompt "$(cat contexts/dev.md)"`
- Real broken pointer: `nonexistent/dir/file.md`
EOF

# Ensure idea/ and docs/ exist relative to TMP so the fixture refs resolve
mkdir -p "$TMP/idea" "$TMP/docs"

cd "$TMP"
output="$(bash "$HOOK" 2>&1 || true)"

fail=0
assert_no_match() {
  local pattern="$1"
  if grep -qF "$pattern" <<<"$output"; then
    echo "FAIL: expected no match for: $pattern"
    fail=1
  fi
}
assert_match() {
  local pattern="$1"
  if ! grep -qF "$pattern" <<<"$output"; then
    echo "FAIL: expected match for: $pattern"
    fail=1
  fi
}

assert_no_match "Broken pointer in CLAUDE.md: /clear"
assert_no_match "Broken pointer in CLAUDE.md: /compact"
assert_no_match "Broken pointer in CLAUDE.md: /fix-review"
assert_no_match "Broken pointer in CLAUDE.md: contexts/{a,b,c}.md"
assert_no_match 'Broken pointer in CLAUDE.md: claude --append-system-prompt'
assert_match "Broken pointer in CLAUDE.md: nonexistent/dir/file.md"

if [ "$fail" -ne 0 ]; then
  echo "---"
  echo "Actual output:"
  echo "$output"
  exit 1
fi
echo "OK: doc-health pointer check filters slash commands / brace / shell snippets"

# ── Section 2: ADR Last-validated dates are not checked ──────────────────────
TMP2="$(mktemp -d)"
CLEANUP_DIRS="$CLEANUP_DIRS $TMP2"

mkdir -p "$TMP2/docs/adr"

cat >"$TMP2/docs/adr/0001-old.md" <<'EOF'
# ADR 0001
- Last-validated: 2000-01-01
EOF

fail_2=0
assert_adr_date_ignored() {
  local label="$1"
  shift
  local rc=0 out case_fail=0
  out="$(cd "$TMP2" && env "$@" bash "$HOOK" 2>&1)" || rc=$?

  [ "$rc" -eq 0 ] || { echo "FAIL [2 $label]: expected exit 0 (rc=$rc)"; case_fail=1; }
  if grep -qi "last-validated" <<<"$out"; then
    echo "FAIL [2 $label]: output should not mention last-validated"
    case_fail=1
  fi
  if grep -qF "DOC_HEALTH" <<<"$out"; then
    echo "FAIL [2 $label]: output should not mention DOC_HEALTH"
    case_fail=1
  fi

  if [ "$case_fail" -ne 0 ]; then
    echo "---"
    echo "Actual output [2 $label]:"
    echo "$out"
    fail_2=1
  fi
}

assert_adr_date_ignored "no env" -u DOC_HEALTH_WARN_DAYS -u DOC_HEALTH_ERROR_DAYS
assert_adr_date_ignored "env=abc" DOC_HEALTH_WARN_DAYS=abc DOC_HEALTH_ERROR_DAYS=abc

[ "$fail_2" -eq 0 ] || exit 1
echo "OK: ADR Last-validated dates and DOC_HEALTH_* env vars are ignored"

# ── Section 6: extended pointer scan (skills/rules/contexts) ─────────────────
TMP6="$(mktemp -d)"
CLEANUP_DIRS="$CLEANUP_DIRS $TMP6"

mkdir -p "$TMP6/.claude/skills/demo" "$TMP6/.claude/rules" "$TMP6/contexts" "$TMP6/docs"

cat >"$TMP6/.claude/skills/demo/SKILL.md" <<'EOF'
# Demo skill
- Placeholder: `tasks/<id>-todo.md`
- Glob pattern: `tasks/done/*.md`
- Broken: `missing/skill-ref.md`
- Existing: `docs/`
EOF

cat >"$TMP6/.claude/rules/tasks.md" <<'EOF'
# Rules fixture
- Upsert: `bash scripts/sync-tasks.sh upsert <id> status=...`
- Existing: `docs/`
EOF

cat >"$TMP6/contexts/dev.md" <<'EOF'
# Context fixture
- Brace: `contexts/{dev,review}.md`
- Broken: `missing/context-ref.md`
EOF

output6="$(cd "$TMP6" && bash "$HOOK" 2>&1)"; rc6=$?
fail_6=0

[ "$rc6" -eq 0 ] || { echo "FAIL [6]: pointer WARN should not fail (rc=$rc6)"; fail_6=1; }
assert_no_match6() {
  local pattern="$1"
  if grep -qF "$pattern" <<<"$output6"; then
    echo "FAIL [6]: expected no match for: $pattern"
    fail_6=1
  fi
}
assert_match6() {
  local pattern="$1"
  if ! grep -qF "$pattern" <<<"$output6"; then
    echo "FAIL [6]: expected match for: $pattern"
    fail_6=1
  fi
}

assert_no_match6 "Broken pointer in .claude/skills/demo/SKILL.md: tasks/<id>-todo.md"
assert_no_match6 "Broken pointer in .claude/skills/demo/SKILL.md: tasks/done/*.md"
assert_no_match6 "Broken pointer in .claude/rules/tasks.md: bash scripts/sync-tasks.sh upsert <id> status=..."
assert_no_match6 "Broken pointer in contexts/dev.md: contexts/{dev,review}.md"
assert_match6 "Broken pointer in .claude/skills/demo/SKILL.md: missing/skill-ref.md"
assert_match6 "Broken pointer in contexts/dev.md: missing/context-ref.md"

if [ "$fail_6" -ne 0 ]; then
  echo "---"
  echo "Actual output [6]:"
  echo "$output6"
  exit 1
fi
echo "OK: extended pointer scan hits broken refs and skips glob/placeholder patterns"

# ── Section 7: skip URI, line-number annotations, and example patterns ────────
TMP7="$(mktemp -d)"
CLEANUP_DIRS="$CLEANUP_DIRS $TMP7"

mkdir -p "$TMP7/docs"

cat >"$TMP7/AGENTS.md" <<'EOF'
# Fixture
- URI: `https://github.com/owner/repo/pull/123`
- Branch ellipsis: `feature/...`
- Branch ellipsis: `fix/...`
- Line-number annotation: `missing/file.md:42`
- Example directory: `__tests__/`
- Branch example: `feature/issue_234/custom-notification-timing`
- Branch example: `chore/add-cursor-rules`
- Placeholder: `path/to/file.ext`
- Real broken pointer: `missing/example-ref.md`
- Broken directory pointer: `missing/directory/`
- Broken docs path: `docs/missing-directory/`
EOF

output7="$(cd "$TMP7" && bash "$HOOK" 2>&1)"; rc7=$?
fail_7=0

[ "$rc7" -eq 0 ] || { echo "FAIL [7]: pointer WARN should not fail (rc=$rc7)"; fail_7=1; }
assert_no_match7() {
  local pattern="$1"
  if grep -qF "$pattern" <<<"$output7"; then
    echo "FAIL [7]: expected no match for: $pattern"
    fail_7=1
  fi
}
assert_match7() {
  local pattern="$1"
  if ! grep -qF "$pattern" <<<"$output7"; then
    echo "FAIL [7]: expected match for: $pattern"
    fail_7=1
  fi
}

assert_no_match7 "Broken pointer in AGENTS.md: https://github.com/owner/repo/pull/123"
assert_no_match7 "Broken pointer in AGENTS.md: feature/..."
assert_no_match7 "Broken pointer in AGENTS.md: fix/..."
assert_no_match7 "Broken pointer in AGENTS.md: missing/file.md:42"
assert_no_match7 "Broken pointer in AGENTS.md: __tests__/"
assert_no_match7 "Broken pointer in AGENTS.md: feature/issue_234/custom-notification-timing"
assert_no_match7 "Broken pointer in AGENTS.md: chore/add-cursor-rules"
assert_no_match7 "Broken pointer in AGENTS.md: path/to/file.ext"
assert_match7 "Broken pointer in AGENTS.md: missing/example-ref.md"
assert_match7 "Broken pointer in AGENTS.md: missing/directory/"
assert_match7 "Broken pointer in AGENTS.md: docs/missing-directory/"

if [ "$fail_7" -ne 0 ]; then
  echo "---"
  echo "Actual output [7]:"
  echo "$output7"
  exit 1
fi
echo "OK: pointer scan skips URI / line-number / example patterns"
