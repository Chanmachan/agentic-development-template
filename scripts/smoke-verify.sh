#!/usr/bin/env bash
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
START_SEC="$(date +%s)"
NG=0
OK_COUNT=0

ng() {
  printf 'NG: %s\n' "$1"
  NG=$((NG + 1))
}

ok() {
  printf 'OK: %s\n' "$1"
  OK_COUNT=$((OK_COUNT + 1))
}

section() {
  printf '\n=== %s ===\n' "$1"
}

show_run() {
  printf '$ %s\n' "$1"
}

run_setup() {
  local cmd="$1"
  show_run "$cmd"
  if ! bash -c "$cmd"; then
    ng "setup failed: $cmd"
    exit 1
  fi
}

run_in() {
  local dir="$1"
  local cmd="$2"
  show_run "$cmd"
  bash -c "cd '$dir' && $cmd" >"$RUN_OUT" 2>"$RUN_ERR"
  RC=$?
  printf 'exit: %s\n' "$RC"
  printf '%s\n' '--- stdout ---'
  cat "$RUN_OUT"
  printf '%s\n' '--- stderr ---'
  cat "$RUN_ERR"
}

RAW_TMP="$(mktemp -d)" || exit 1
TMP="$(cd -P "$RAW_TMP" && pwd -P)"
trap 'rm -rf "$RAW_TMP"' EXIT
BARE="$TMP/origin.git"
CLONE="$TMP/clone"
OUTSIDE="$TMP/outside"
WT2="$TMP/wt2"
RUN_OUT="$TMP/run.out"
RUN_ERR="$TMP/run.err"

run_setup "mkdir -p '$OUTSIDE' && printf 'smoke-manual-attachment\n' >'$OUTSIDE/manual.txt'"

section 'setup: bare origin and clone from HEAD'
run_setup "git init --bare -b main '$BARE'"
run_setup "git clone --no-hardlinks '$REPO_ROOT' '$CLONE'"
run_setup "cd '$CLONE' && git remote set-url origin '$BARE'"
run_setup "cd '$CLONE' && git config user.email smoke@test.example && git config user.name smoke"
run_setup "cd '$CLONE' && git push origin HEAD:main"
run_setup "cd '$CLONE' && mkdir -p tasks && printf 'demo plan for smoke\n' >tasks/demo-todo.md"
run_setup "cd '$CLONE' && bash scripts/sync-tasks.sh upsert demo status=in_progress todo=tasks/demo-todo.md"
run_setup "cd '$CLONE' && git checkout -b feature/smoke"
run_setup "cd '$CLONE' && mkdir -p src && printf 'smoke-code\n' >src/smoke.txt && git add -A && git commit -qm 'smoke: code file'"
run_setup "cd '$CLONE' && git push -u origin feature/smoke"
SHA="$(git -C "$CLONE" rev-parse HEAD)"
if [ -z "$SHA" ]; then
  ng 'HEAD sha empty'
  exit 1
fi
printf 'feature/smoke HEAD sha=%s\n' "$SHA"

section 'step 1: verify.sh status (no evidence yet)'
run_in "$CLONE" "bash scripts/verify.sh status $SHA"
if [ "$RC" -eq 1 ] && [ ! -s "$RUN_OUT" ]; then
  ok 'step 1'
else
  ng 'step 1 expected rc 1 and empty stdout'
fi

section 'step 2: verify.sh run (FAIL exit 3) and status still none'
run_in "$CLONE" "bash scripts/verify.sh demo run -- bash -c 'echo hello; exit 3'"
STEP2_OK=1
if [ "$RC" -ne 3 ]; then
  STEP2_OK=0
fi
if ! grep -q 'status=FAIL' "$CLONE/tasks/evidence/demo/index.md" 2>/dev/null; then
  STEP2_OK=0
fi
STEP2_LOG="$(grep 'kind=run' "$CLONE/tasks/evidence/demo/index.md" 2>/dev/null | tail -1 | sed -n 's/.* log=\([^ ]*\) cmd=.*/\1/p')"
if [ -z "$STEP2_LOG" ] || [ ! -f "$CLONE/.evidence/demo/$STEP2_LOG" ]; then
  STEP2_OK=0
else
  printf '%s\n' '--- .evidence/demo log ---'
  cat "$CLONE/.evidence/demo/$STEP2_LOG"
  if ! grep -qF hello "$CLONE/.evidence/demo/$STEP2_LOG"; then
    STEP2_OK=0
  fi
fi
run_in "$CLONE" "bash scripts/verify.sh status $SHA"
if [ "$RC" -ne 1 ]; then
  STEP2_OK=0
fi
if [ "$STEP2_OK" -eq 1 ]; then
  ok 'step 2'
else
  ng 'step 2 expected run rc 3, FAIL row, hello in log, status rc 1'
fi

section 'step 3: verify.sh run (PASS) and status finds it'
run_in "$CLONE" "bash scripts/verify.sh demo run -- echo ok"
STEP3_OK=1
if [ "$RC" -ne 0 ]; then
  STEP3_OK=0
fi
if ! grep -q 'status=PASS' "$CLONE/tasks/evidence/demo/index.md" 2>/dev/null; then
  STEP3_OK=0
fi
if [ ! -f "$CLONE/.evidence/demo/index.md" ]; then
  STEP3_OK=0
fi
if [ ! -f "$CLONE/.evidence/demo/plan.md" ]; then
  STEP3_OK=0
fi
LOG_N="$(find "$CLONE/.evidence/demo" -maxdepth 1 -name '*.log' 2>/dev/null | wc -l | tr -d ' ')"
if [ "$LOG_N" -lt 1 ]; then
  STEP3_OK=0
fi
STEP3_LOG="$(grep 'kind=run' "$CLONE/tasks/evidence/demo/index.md" 2>/dev/null | grep 'status=PASS' | tail -1 | sed -n 's/.* log=\([^ ]*\) cmd=.*/\1/p')"
if [ -z "$STEP3_LOG" ] || [ ! -f "$CLONE/.evidence/demo/$STEP3_LOG" ]; then
  STEP3_OK=0
else
  printf '%s\n' '--- .evidence/demo log ---'
  cat "$CLONE/.evidence/demo/$STEP3_LOG"
  if ! grep -qF ok "$CLONE/.evidence/demo/$STEP3_LOG"; then
    STEP3_OK=0
  fi
fi
run_in "$CLONE" "bash scripts/verify.sh status $SHA"
if [ "$RC" -ne 0 ]; then
  STEP3_OK=0
fi
if [ "$STEP3_OK" -eq 1 ]; then
  ok 'step 3'
else
  ng 'step 3 expected run rc 0, PASS, .evidence/demo files, ok in log, status rc 0'
fi

section 'step 4: dirty tree refused, manual PASS, worktree pull'
run_setup "cd '$CLONE' && printf 'dirty\n' >>src/smoke.txt"
run_in "$CLONE" "bash scripts/verify.sh demo run -- echo should-not-run"
STEP4_OK=1
if [ "$RC" -ne 2 ]; then
  STEP4_OK=0
fi
if grep -qF should-not-run "$RUN_OUT"; then
  STEP4_OK=0
fi
run_setup "cd '$CLONE' && git checkout -q -- src/smoke.txt"
run_in "$CLONE" "bash scripts/verify.sh demo manual \"画面を見た\" '$OUTSIDE/manual.txt'"
if [ "$RC" -ne 0 ]; then
  STEP4_OK=0
fi
if ! grep -q 'kind=manual' "$CLONE/tasks/evidence/demo/index.md" 2>/dev/null; then
  STEP4_OK=0
fi
ATTACH_N="$(find "$CLONE/tasks/evidence/demo" -maxdepth 1 -name '*-attachment*' 2>/dev/null | wc -l | tr -d ' ')"
if [ "$ATTACH_N" -lt 1 ]; then
  STEP4_OK=0
fi
run_setup "cd '$CLONE' && git worktree add -b feature/smoke-wt '$WT2' feature/smoke"
run_setup "ln -s '$CLONE/tasks' '$WT2/tasks'"
run_in "$WT2" "bash scripts/verify.sh demo pull"
if [ "$RC" -ne 0 ]; then
  STEP4_OK=0
fi
if [ ! -f "$WT2/.evidence/demo/index.md" ]; then
  STEP4_OK=0
fi
show_run "cat .evidence/demo/index.md"
cat "$WT2/.evidence/demo/index.md" || STEP4_OK=0
if [ "$STEP4_OK" -eq 1 ]; then
  ok 'step 4'
else
  ng 'step 4 expected run rc 2 when dirty, no should-not-run, manual PASS + attachment, pull in worktree'
fi

guard_hook() {
  local HOOK_LABEL="$1"
  local HOOK_PATH="$2"
  local HOOK_CMD="$3"
  local EXPECT="$4"
  local EXTRA="$5"
  local JSON_IN="$TMP/guard.in"
  local JSON_OUT="$TMP/guard.out"
  local JSON_ERR="$TMP/guard.err"
  local GRC=0
  section "$HOOK_LABEL"
  jq -n --arg command "$HOOK_CMD" '{tool_input: {command: $command}}' >"$JSON_IN"
  show_run "jq -n --arg command '…' '{tool_input: {command: \$command}}' | HOOK_PROFILE=standard bash $HOOK_PATH"
  printf 'command string: %s\n' "$HOOK_CMD"
  bash -c "cd '$CLONE' && HOOK_PROFILE=standard bash '$HOOK_PATH'" <"$JSON_IN" >"$JSON_OUT" 2>"$JSON_ERR"
  GRC=$?
  printf 'exit: %s\n' "$GRC"
  printf '%s\n' '--- stdout ---'
  cat "$JSON_OUT"
  printf '%s\n' '--- stderr ---'
  cat "$JSON_ERR"
  case "$EXPECT" in
    silent)
      if [ "$GRC" -eq 0 ] && [ ! -s "$JSON_OUT" ] && [ ! -s "$JSON_ERR" ]; then
        ok "$HOOK_LABEL"
      else
        ng "$HOOK_LABEL expected rc 0 and no output"
      fi
      ;;
    warn)
      if [ "$GRC" -ne 0 ]; then
        ng "$HOOK_LABEL expected rc 0"
        return
      fi
      if [ -s "$JSON_ERR" ]; then
        ng "$HOOK_LABEL expected empty stderr"
        return
      fi
      if ! jq -se 'length == 1 and (.[0]
        | keys == ["hookSpecificOutput", "systemMessage"]
        and (.hookSpecificOutput | keys == ["additionalContext", "hookEventName"])
        and .hookSpecificOutput.hookEventName == "PreToolUse"
        and .hookSpecificOutput.additionalContext == .systemMessage
        and ([.. | objects | has("permissionDecision")] | any | not))' "$JSON_OUT" >/dev/null 2>&1; then
        ng "$HOOK_LABEL expected JSON warn shape without permissionDecision"
        return
      fi
      if ! jq -e --arg text "$EXTRA" '.systemMessage | contains($text)' "$JSON_OUT" >/dev/null 2>&1; then
        ng "$HOOK_LABEL expected systemMessage to contain required text"
        return
      fi
      ok "$HOOK_LABEL"
      ;;
    block)
      if [ "$GRC" -ne 2 ]; then
        ng "$HOOK_LABEL expected rc 2"
        return
      fi
      if [ -s "$JSON_OUT" ]; then
        ng "$HOOK_LABEL expected empty stdout"
        return
      fi
      if [[ "$(cat "$JSON_ERR")" != BLOCKED* ]]; then
        ng "$HOOK_LABEL expected BLOCKED on stderr"
        return
      fi
      if ! grep -qF "$EXTRA" "$JSON_ERR"; then
        ng "$HOOK_LABEL expected stderr to contain block reason"
        return
      fi
      ok "$HOOK_LABEL"
      ;;
  esac
}

CLAUDE_GUARD="$CLONE/.claude/hooks/git-guard.sh"
CODEX_GUARD="$CLONE/.codex/hooks/git-guard.sh"

guard_hook 'step 5 (.claude): gh pr create with evidence' "$CLAUDE_GUARD" 'gh pr create --title t' silent ''
guard_hook 'step 5 (.codex): gh pr create with evidence' "$CODEX_GUARD" 'gh pr create --title t' silent ''

section 'prepare step 6: a new commit without evidence'
run_setup "cd '$CLONE' && printf 'more-smoke\n' >>src/smoke.txt && git add -A && git commit -qm 'smoke: after evidence' && git push -q origin feature/smoke"

guard_hook 'step 6 (.claude): gh pr create after new commit without evidence' "$CLAUDE_GUARD" \
  'gh pr create --title t' warn '証拠が無い'
guard_hook 'step 6 (.codex): gh pr create after new commit without evidence' "$CODEX_GUARD" \
  'gh pr create --title t' warn '証拠が無い'

section 'prepare step 7: feature/mismatch local ahead of origin'
EVIDENCE_SHA="$(git -C "$CLONE" rev-parse HEAD~1)"
if [ -z "$EVIDENCE_SHA" ]; then
  ng 'EVIDENCE_SHA empty'
  exit 1
fi
run_setup "cd '$CLONE' && git branch -f feature/mismatch '$EVIDENCE_SHA' && git push -f origin feature/mismatch"
run_setup "cd '$CLONE' && git checkout -q feature/mismatch && printf 'ahead\n' >>src/smoke.txt && git add -A && git commit -qm 'smoke: local ahead of origin'"

guard_hook 'step 7 (.claude): gh pr create --head feature/mismatch (local ahead)' "$CLAUDE_GUARD" \
  'gh pr create --head feature/mismatch --title t' block '違います'
guard_hook 'step 7 (.codex): gh pr create --head feature/mismatch (local ahead)' "$CODEX_GUARD" \
  'gh pr create --head feature/mismatch --title t' block '違います'

guard_hook 'step 8 (.claude): gh pr create --head no-such-branch' "$CLAUDE_GUARD" \
  'gh pr create --head no-such-branch --title t' block '手元にありません'
guard_hook 'step 8 (.codex): gh pr create --head no-such-branch' "$CODEX_GUARD" \
  'gh pr create --head no-such-branch --title t' block '手元にありません'

section 'prepare step 9: feature/smoke-unpushed not on GitHub'
run_setup "cd '$CLONE' && git checkout -q feature/smoke && git branch feature/smoke-unpushed"

guard_hook 'step 9 (.claude): gh pr create --head feature/smoke-unpushed (not on GitHub)' "$CLAUDE_GUARD" \
  'gh pr create --head feature/smoke-unpushed --title t' block 'GitHub にありません'
guard_hook 'step 9 (.codex): gh pr create --head feature/smoke-unpushed (not on GitHub)' "$CODEX_GUARD" \
  'gh pr create --head feature/smoke-unpushed --title t' block 'GitHub にありません'

section 'prepare step 10: docs-only branch'
run_setup "cd '$CLONE' && git fetch -q origin && git checkout -q -b docs-only origin/main && printf 'smoke docs-only\n' >>docs/smoke-verify-note.md && git add docs/smoke-verify-note.md && git commit -qm 'smoke: docs only' && git push -u origin docs-only"

guard_hook 'step 10 (.claude): gh pr create on docs-only branch' "$CLAUDE_GUARD" \
  'gh pr create --title t' silent ''
guard_hook 'step 10 (.codex): gh pr create on docs-only branch' "$CODEX_GUARD" \
  'gh pr create --title t' silent ''

END_SEC="$(date +%s)"
ELAPSED=$((END_SEC - START_SEC))
printf '\n=== summary ===\n'
printf 'elapsed: %s seconds\n' "$ELAPSED"
if [ "$NG" -gt 0 ]; then
  printf 'NG count: %s\n' "$NG"
  exit 1
fi
printf 'all steps as expected (%s)\n' "$OK_COUNT"
exit 0