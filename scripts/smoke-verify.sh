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

RAW_TMP="$(mktemp -d)"
TMP="$(cd -P "$RAW_TMP" && pwd -P)"
trap 'rm -rf "$RAW_TMP"' EXIT
BARE="$TMP/origin.git"
CLONE="$TMP/clone"
OUTSIDE="$TMP/outside"
WT2="$TMP/wt2"
RUN_OUT="$TMP/run.out"
RUN_ERR="$TMP/run.err"
SHA_FILE="$TMP/sha"

mkdir -p "$OUTSIDE"
printf 'smoke-manual-attachment\n' >"$OUTSIDE/manual.txt"

section 'setup: bare origin and clone from HEAD'
show_run "git init --bare -b main $BARE"
git init -q --bare -b main "$BARE"
show_run "git clone --no-hardlinks $REPO_ROOT $CLONE"
git clone -q --no-hardlinks "$REPO_ROOT" "$CLONE"
show_run "git -C $CLONE remote set-url origin $BARE"
git -C "$CLONE" remote set-url origin "$BARE"
git -C "$CLONE" config user.email smoke@test.example
git -C "$CLONE" config user.name smoke
show_run "git -C $CLONE push origin HEAD:main"
git -C "$CLONE" push -q origin HEAD:main
mkdir -p "$CLONE/tasks"
printf 'demo plan for smoke\n' >"$CLONE/tasks/demo-todo.md"
show_run "cd $CLONE && bash scripts/sync-tasks.sh upsert demo status=in_progress todo=tasks/demo-todo.md"
bash -c "cd '$CLONE' && bash scripts/sync-tasks.sh upsert demo status=in_progress todo=tasks/demo-todo.md" >/dev/null
show_run "git -C $CLONE checkout -b feature/smoke"
git -C "$CLONE" checkout -q -b feature/smoke
mkdir -p "$CLONE/src"
printf 'smoke-code\n' >"$CLONE/src/smoke.txt"
git -C "$CLONE" add -A
git -C "$CLONE" commit -qm 'smoke: code file'
show_run "git -C $CLONE push -u origin feature/smoke"
git -C "$CLONE" push -q -u origin feature/smoke
git -C "$CLONE" rev-parse HEAD >"$SHA_FILE"
SHA=""
read -r SHA <"$SHA_FILE"
printf 'feature/smoke HEAD sha=%s\n' "$SHA"

section 'step 1: verify.sh status (no evidence yet)'
CMD="bash scripts/verify.sh status $SHA"
show_run "$CMD"
: >"$RUN_OUT"
: >"$RUN_ERR"
set +e
bash -c "cd '$CLONE' && $CMD" >"$RUN_OUT" 2>"$RUN_ERR"
RC=$?
set -e
printf 'exit: %s\n' "$RC"
printf '%s\n' '--- stdout ---'
cat "$RUN_OUT"
printf '%s\n' '--- stderr ---'
cat "$RUN_ERR"
if [ "$RC" -eq 1 ] && [ ! -s "$RUN_OUT" ]; then
  ok 'step 1'
else
  ng 'step 1 expected rc 1 and empty stdout'
fi

section 'step 2: verify.sh run (FAIL exit 3) and status still none'
CMD="bash scripts/verify.sh demo run -- bash -c 'echo hello; exit 3'"
show_run "$CMD"
: >"$RUN_OUT"
: >"$RUN_ERR"
set +e
bash -c "cd '$CLONE' && $CMD" >"$RUN_OUT" 2>"$RUN_ERR"
RC=$?
set -e
printf 'exit: %s\n' "$RC"
printf '%s\n' '--- stdout ---'
cat "$RUN_OUT"
printf '%s\n' '--- stderr ---'
cat "$RUN_ERR"
STEP2_OK=1
if [ "$RC" -ne 3 ]; then
  STEP2_OK=0
fi
if ! grep -q 'status=FAIL' "$CLONE/tasks/evidence/demo/index.md" 2>/dev/null; then
  STEP2_OK=0
fi
: >"$RUN_OUT"
: >"$RUN_ERR"
set +e
bash -c "cd '$CLONE' && bash scripts/verify.sh status $SHA" >"$RUN_OUT" 2>"$RUN_ERR"
RC_STATUS=$?
set -e
printf '$ bash scripts/verify.sh status %s\n' "$SHA"
printf 'exit: %s\n' "$RC_STATUS"
printf '%s\n' '--- stdout ---'
cat "$RUN_OUT"
printf '%s\n' '--- stderr ---'
cat "$RUN_ERR"
if [ "$RC_STATUS" -ne 1 ]; then
  STEP2_OK=0
fi
if [ "$STEP2_OK" -eq 1 ]; then
  ok 'step 2'
else
  ng 'step 2 expected run rc 3, FAIL row, status rc 1'
fi

section 'step 3: verify.sh run (PASS) and status finds it'
CMD="bash scripts/verify.sh demo run -- echo ok"
show_run "$CMD"
: >"$RUN_OUT"
: >"$RUN_ERR"
set +e
bash -c "cd '$CLONE' && $CMD" >"$RUN_OUT" 2>"$RUN_ERR"
RC=$?
set -e
printf 'exit: %s\n' "$RC"
printf '%s\n' '--- stdout ---'
cat "$RUN_OUT"
printf '%s\n' '--- stderr ---'
cat "$RUN_ERR"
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
LOG_N=0
LOG_N="$(find "$CLONE/.evidence/demo" -maxdepth 1 -name '*.log' 2>/dev/null | wc -l | tr -d ' ')"
if [ "$LOG_N" -lt 1 ]; then
  STEP3_OK=0
fi
: >"$RUN_OUT"
: >"$RUN_ERR"
set +e
bash -c "cd '$CLONE' && bash scripts/verify.sh status $SHA" >"$RUN_OUT" 2>"$RUN_ERR"
RC_STATUS=$?
set -e
printf '$ bash scripts/verify.sh status %s\n' "$SHA"
printf 'exit: %s\n' "$RC_STATUS"
printf '%s\n' '--- stdout ---'
cat "$RUN_OUT"
printf '%s\n' '--- stderr ---'
cat "$RUN_ERR"
if [ "$RC_STATUS" -ne 0 ]; then
  STEP3_OK=0
fi
if [ "$STEP3_OK" -eq 1 ]; then
  ok 'step 3'
else
  ng 'step 3 expected run rc 0, PASS, .evidence/demo files, status rc 0'
fi

section 'step 4: dirty tree refused, manual PASS, worktree pull'
printf 'dirty\n' >>"$CLONE/src/smoke.txt"
CMD="bash scripts/verify.sh demo run -- echo should-not-run"
show_run "$CMD"
: >"$RUN_OUT"
: >"$RUN_ERR"
set +e
bash -c "cd '$CLONE' && $CMD" >"$RUN_OUT" 2>"$RUN_ERR"
RC=$?
set -e
printf 'exit: %s\n' "$RC"
printf '%s\n' '--- stdout ---'
cat "$RUN_OUT"
printf '%s\n' '--- stderr ---'
cat "$RUN_ERR"
STEP4_OK=1
if [ "$RC" -ne 2 ]; then
  STEP4_OK=0
fi
git -C "$CLONE" checkout -q -- src/smoke.txt
CMD="bash scripts/verify.sh demo manual \"画面を見た\" $OUTSIDE/manual.txt"
show_run "$CMD"
: >"$RUN_OUT"
: >"$RUN_ERR"
set +e
bash -c "cd '$CLONE' && $CMD" >"$RUN_OUT" 2>"$RUN_ERR"
RC=$?
set -e
printf 'exit: %s\n' "$RC"
printf '%s\n' '--- stdout ---'
cat "$RUN_OUT"
printf '%s\n' '--- stderr ---'
cat "$RUN_ERR"
if [ "$RC" -ne 0 ]; then
  STEP4_OK=0
fi
if ! grep -q 'kind=manual' "$CLONE/tasks/evidence/demo/index.md" 2>/dev/null; then
  STEP4_OK=0
fi
ATTACH_N=0
ATTACH_N="$(find "$CLONE/tasks/evidence/demo" -maxdepth 1 -name '*-attachment*' 2>/dev/null | wc -l | tr -d ' ')"
if [ "$ATTACH_N" -lt 1 ]; then
  STEP4_OK=0
fi
show_run "git -C $CLONE worktree add -b feature/smoke-wt $WT2 feature/smoke"
git -C "$CLONE" worktree add -q -b feature/smoke-wt "$WT2" feature/smoke
ln -s "$CLONE/tasks" "$WT2/tasks"
CMD="bash scripts/verify.sh demo pull"
show_run "$CMD"
: >"$RUN_OUT"
: >"$RUN_ERR"
set +e
bash -c "cd '$WT2' && $CMD" >"$RUN_OUT" 2>"$RUN_ERR"
RC=$?
set -e
printf 'exit: %s\n' "$RC"
printf '%s\n' '--- stdout ---'
cat "$RUN_OUT"
printf '%s\n' '--- stderr ---'
cat "$RUN_ERR"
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
  ng 'step 4 expected run rc 2 when dirty, manual PASS + attachment, pull in worktree'
fi

guard_hook() {
  HOOK_LABEL="$1"
  HOOK_PATH="$2"
  HOOK_CMD="$3"
  EXPECT="$4"
  EXTRA="$5"
  section "$HOOK_LABEL"
  JSON_IN="$TMP/guard.in"
  JSON_OUT="$TMP/guard.out"
  JSON_ERR="$TMP/guard.err"
  jq -n --arg command "$HOOK_CMD" '{tool_input: {command: $command}}' >"$JSON_IN"
  show_run "jq -n --arg command '…' '{tool_input: {command: \$command}}' | bash $HOOK_PATH"
  printf 'command string: %s\n' "$HOOK_CMD"
  : >"$JSON_OUT"
  : >"$JSON_ERR"
  set +e
  bash -c "cd '$CLONE' && bash '$HOOK_PATH'" <"$JSON_IN" >"$JSON_OUT" 2>"$JSON_ERR"
  GRC=$?
  set -e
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

printf 'more-smoke\n' >>"$CLONE/src/smoke.txt"
git -C "$CLONE" add -A
git -C "$CLONE" commit -qm 'smoke: after evidence'
git -C "$CLONE" push -q origin feature/smoke

guard_hook 'step 6 (.claude): gh pr create after new commit without evidence' "$CLAUDE_GUARD" \
  'gh pr create --title t' warn '証拠が無い'
guard_hook 'step 6 (.codex): gh pr create after new commit without evidence' "$CODEX_GUARD" \
  'gh pr create --title t' warn '証拠が無い'

PUSHED_SHA="$(git -C "$CLONE" rev-parse HEAD~1)"
git -C "$CLONE" branch -f feature/mismatch "$PUSHED_SHA"
git -C "$CLONE" push -q -f origin feature/mismatch
git -C "$CLONE" checkout -q feature/mismatch
printf 'ahead\n' >>"$CLONE/src/smoke.txt"
git -C "$CLONE" add -A
git -C "$CLONE" commit -qm 'smoke: local ahead of origin'

guard_hook 'step 7 (.claude): gh pr create --head feature/mismatch (local ahead)' "$CLAUDE_GUARD" \
  'gh pr create --head feature/mismatch --title t' block '違います'
guard_hook 'step 7 (.codex): gh pr create --head feature/mismatch (local ahead)' "$CODEX_GUARD" \
  'gh pr create --head feature/mismatch --title t' block '違います'

guard_hook 'step 8 (.claude): gh pr create --head no-such-branch' "$CLAUDE_GUARD" \
  'gh pr create --head no-such-branch --title t' block 'no-such-branch'
guard_hook 'step 8 (.codex): gh pr create --head no-such-branch' "$CODEX_GUARD" \
  'gh pr create --head no-such-branch --title t' block 'no-such-branch'

git -C "$CLONE" fetch -q origin
git -C "$CLONE" checkout -q -b docs-only origin/main
printf 'smoke docs-only\n' >>"$CLONE/docs/smoke-verify-note.md"
git -C "$CLONE" add docs/smoke-verify-note.md
git -C "$CLONE" commit -qm 'smoke: docs only'
git -C "$CLONE" push -q -u origin docs-only

guard_hook 'step 9 (.claude): gh pr create on docs-only branch' "$CLAUDE_GUARD" \
  'gh pr create --title t' silent ''
guard_hook 'step 9 (.codex): gh pr create on docs-only branch' "$CODEX_GUARD" \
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