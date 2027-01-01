#!/usr/bin/env bash
set -uo pipefail

unset HOOK_PROFILE GUARD_ASK CLAUDECODE CDPATH

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CLAUDE_HOOK=".claude/hooks/protect-shell.sh"
CODEX_HOOK=".codex/hooks/protect-shell.sh"

PASS=0
FAIL=0
ok()  { printf '  \033[32mPASS\033[0m %s\n' "$1"; PASS=$((PASS + 1)); }
bad() { printf '  \033[31mFAIL\033[0m %s\n' "$1"; FAIL=$((FAIL + 1)); }

TMP="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "$TMP"' EXIT

make_tree() {
  local dir
  for dir in .claude .codex; do
    mkdir -p "$1/$dir/hooks/lib"
    cp "$REPO_ROOT/$dir/hooks/protect-shell.sh" "$1/$dir/hooks/"
    cp "$REPO_ROOT/$dir/hooks/lib/profile.sh" "$1/$dir/hooks/lib/"
  done
  mkdir -p "$1/scripts/lib"
  cp "$REPO_ROOT/scripts/lib/protected.sh" "$REPO_ROOT/scripts/lib/shell-scan.sh" "$1/scripts/lib/"
}

claude_input() {
  jq -cn --arg command "$1" '{
    tool_name: "Bash", tool_use_id: "toolu_01abc",
    transcript_path: "/home/someone/.claude/projects/repo/session.jsonl",
    tool_input: {command: $command}
  }'
}

run_hook() {
  printf '%s' "$2" | bash "$1" >"$TMP/out" 2>"$TMP/err"
  RC=$?
  OUT="$(cat "$TMP/out")"
  ERR="$(cat "$TMP/err")"
}

expect_pass() {
  { [ "$RC" -eq 0 ] && [ -z "$OUT$ERR" ]; } && ok "$1" || bad "$1 (rc=$RC out=$OUT err=$ERR)"
}
expect_block() {
  { [ "$RC" -eq 2 ] && [ -z "$OUT" ] && [[ "$ERR" == "BLOCKED: "* ]] && [[ "$ERR" == *"$2"* ]]; } \
    && ok "$1" || bad "$1 (rc=$RC out=$OUT err=$ERR)"
}
expect_ask() {
  { [ "$RC" -eq 0 ] && [ -z "$ERR" ] && printf '%s' "$OUT" | jq -e --arg path "$2" '
    keys == ["hookSpecificOutput"] and (.hookSpecificOutput
      | keys == ["hookEventName", "permissionDecision", "permissionDecisionReason"]
      and .hookEventName == "PreToolUse" and .permissionDecision == "ask"
      and (.permissionDecisionReason | contains($path) and contains("a human has approved")))
  ' >/dev/null; } && ok "$1" || bad "$1 (rc=$RC out=$OUT err=$ERR)"
}

WRITE="rm lefthook.yml"

for rel in "$CLAUDE_HOOK" "$CODEX_HOOK"; do
  hook="$REPO_ROOT/$rel"

  echo "$rel: ordinary commands"
  for command in "ls -la" "git status" "cat .env.example" "cat lefthook.yml" "echo hi > notes.md"; do
    run_hook "$hook" "$(claude_input "$command")"
    expect_pass "passes $command"
  done
  for input in '{}' '{"tool_input":{}}' '{"tool_input":{"command":""}}' '{"tool_input":{"command":null}}'; do
    run_hook "$hook" "$input"
    expect_pass "passes $input"
  done

  echo "$rel: unreadable input"
  for input in 'not json' '' '{"tool_input":{"command":' '{"tool_input":{"command":["cat","x"]}}' '{"tool_input":{"command":false}}'; do
    run_hook "$hook" "$input"
    expect_block "blocks input [$input]" "could not read"
  done

  echo "$rel: secret files"
  while IFS='|' read -r name command; do
    run_hook "$hook" "$(claude_input "$command")"
    expect_block "blocks $command" "($name)"
    [[ "$ERR" == *"Writing the name is enough"*"rewrite the command without that name"*"ask a human"* ]] && ok "explains why $command is stopped" \
      || bad "explains why $command is stopped (err=$ERR)"
  done <<'CASES'
.env|cat .env
apps/api/.env.local|wc -l < apps/api/.env.local
server.pem|bash -c 'cat server.pem'
.env|echo secret > .env
.env|rm lefthook.yml; cat .env
CASES
  run_hook "$hook" "$(claude_input 'TOKEN=hunter2 cat .env')"
  { [ "$RC" -eq 2 ] && [[ "$ERR" != *hunter2* ]]; } && ok "the whole command is not shown for a secret" \
    || bad "the whole command is shown (rc=$RC err=$ERR)"
  GUARD_ASK=never run_hook "$hook" '{"tool_input":{"command":"cat .env"}}'
  expect_block "blocks a secret whoever calls" "(.env)"

  echo "$rel: profiles"
  HOOK_PROFILE=minimal run_hook "$hook" "$(claude_input 'cat .env')"
  expect_pass "minimal does nothing"
  for profile in standard strict; do
    HOOK_PROFILE="$profile" run_hook "$hook" "$(claude_input 'cat .env')"
    expect_block "$profile blocks a secret" "(.env)"
  done
  HOOK_PROFILE=typo run_hook "$hook" "$(claude_input 'cat .env')"
  { [ "$RC" -eq 2 ] && [ -z "$OUT" ] && [[ "$ERR" == *"unknown HOOK_PROFILE='typo'"*"BLOCKED: "*"(.env)"* ]]; } \
    && ok "an unknown profile blocks a secret" || bad "an unknown profile blocks a secret (rc=$RC out=$OUT err=$ERR)"
done

echo "protected files, called by Claude Code"
hook="$REPO_ROOT/$CLAUDE_HOOK"
while IFS='|' read -r file command; do
  run_hook "$hook" "$(claude_input "$command")"
  expect_ask "asks about $command" "$file"
done <<'CASES'
lefthook.yml|rm lefthook.yml
.claude/settings.json|echo '{}' > .claude/settings.json
scripts/lib/protected.sh|cp /tmp/x scripts/lib/protected.sh
CASES
for profile in standard strict; do
  HOOK_PROFILE="$profile" run_hook "$hook" "$(claude_input "$WRITE")"
  expect_ask "$profile asks" lefthook.yml
done
GUARD_ASK=always run_hook "$hook" "$(claude_input "$WRITE")"
expect_ask "asks when GUARD_ASK is something other than never" lefthook.yml
run_hook "$hook" "$(claude_input "TOKEN=hunter2 $WRITE")"
{ [ "$RC" -eq 0 ] && [[ "$OUT" == *'"ask"'* && "$OUT" != *hunter2* ]]; } && ok "the whole command is not shown when asking" \
  || bad "the whole command is shown when asking (rc=$RC out=$OUT)"

echo "protected files, one condition missing"
expect_refused_write() { expect_block "$1" "(lefthook.yml)"; }
while IFS='|' read -r label change; do
  input="$(claude_input "$WRITE" | jq -c "$change")"
  run_hook "$hook" "$input"
  expect_refused_write "blocks with $label"
  CLAUDECODE=1 run_hook "$hook" "$input"
  expect_refused_write "blocks with $label even under CLAUDECODE=1"
done <<'CASES'
another tool_name|.tool_name = "Shell"
no tool_name|del(.tool_name)
another tool_use_id|.tool_use_id = "call_1"
toolu_ inside the tool_use_id|.tool_use_id = "call_toolu_1"
no tool_use_id|del(.tool_use_id)
a tool_use_id that is not a string|.tool_use_id = ["toolu_1"]
another transcript_path|.transcript_path = "/home/someone/.codex/sessions/a.jsonl"
no transcript_path|del(.transcript_path)
a transcript_path that is null|.transcript_path = null
CASES
for flag in "" 1; do
  GUARD_ASK=never CLAUDECODE="$flag" run_hook "$hook" "$(claude_input "$WRITE")"
  expect_refused_write "blocks with GUARD_ASK=never (CLAUDECODE=[$flag])"
  CLAUDECODE="$flag" run_hook "$REPO_ROOT/$CODEX_HOOK" "$(claude_input "$WRITE")"
  expect_refused_write "the .codex copy blocks (CLAUDECODE=[$flag])"
done
run_hook "$REPO_ROOT/$CODEX_HOOK" "$(claude_input "TOKEN=hunter2 $WRITE")"
{ [ "$RC" -eq 2 ] && [[ "$ERR" != *hunter2* ]]; } && ok "the whole command is not shown when blocking a write" \
  || bad "the whole command is shown when blocking a write (rc=$RC err=$ERR)"

echo "links are followed to the real place"
make_tree "$TMP/file link"
ln -sf ../../.codex/hooks/protect-shell.sh "$TMP/file link/$CLAUDE_HOOK"
run_hook "$TMP/file link/$CLAUDE_HOOK" "$(claude_input "$WRITE")"
expect_refused_write "blocks when .claude links to the .codex file"
make_tree "$TMP/absolute link"
ln -sf "$TMP/absolute link/$CODEX_HOOK" "$TMP/absolute link/$CLAUDE_HOOK"
run_hook "$TMP/absolute link/$CLAUDE_HOOK" "$(claude_input "$WRITE")"
expect_refused_write "blocks when the link is absolute"
make_tree "$TMP/folder link"
rm -r "$TMP/folder link/.claude"
ln -s .codex "$TMP/folder link/.claude"
run_hook "$TMP/folder link/$CLAUDE_HOOK" "$(claude_input "$WRITE")"
expect_refused_write "blocks when the .claude folder links to .codex"
make_tree "$TMP/other way"
ln -sf ../../.claude/hooks/protect-shell.sh "$TMP/other way/$CODEX_HOOK"
run_hook "$TMP/other way/$CODEX_HOOK" "$(claude_input "$WRITE")"
expect_ask "asks when the real file is under .claude" lefthook.yml

echo "a guard that cannot decide blocks"
for rel in "$CLAUDE_HOOK" "$CODEX_HOOK"; do
  for lib in protected.sh shell-scan.sh; do
    tree="$TMP/no $lib ${rel%%/*}"
    make_tree "$tree"
    rm "$tree/scripts/lib/$lib"
    run_hook "$tree/$rel" "$(claude_input ls)"
    expect_block "$rel without $lib" "failed to load"
  done

  tree="$TMP/empty lib ${rel%%/*}"
  make_tree "$tree"
  : >"$tree/scripts/lib/shell-scan.sh"
  run_hook "$tree/$rel" "$(claude_input ls)"
  expect_block "$rel with a lib that defines nothing" "failed to load"

  tree="$TMP/stub ${rel%%/*}"
  make_tree "$tree"
  for scan in scan_secret_ref scan_guarded_write; do
    for code in 2 3 127; do
      {
        printf '%s\n' 'scan_secret_ref() { return 1; }' 'scan_guarded_write() { return 1; }'
        printf '%s() { return %s; }\n' "$scan" "$code"
      } >"$tree/scripts/lib/shell-scan.sh"
      run_hook "$tree/$rel" "$(claude_input ls)"
      expect_block "$rel when $scan returns $code" "could not decide"
    done
  done

  mkdir -p "$TMP/bin ${rel%%/*}"
  printf '#!/bin/sh\nexit 2\n' >"$TMP/bin ${rel%%/*}/awk"
  chmod +x "$TMP/bin ${rel%%/*}/awk"
  PATH="$TMP/bin ${rel%%/*}:$PATH" run_hook "$REPO_ROOT/$rel" "$(claude_input ls)"
  expect_block "$rel when awk fails" "could not decide"

  mkdir -p "$TMP/no jq"
  for tool in bash dirname cat awk tr readlink; do ln -sf "$(command -v "$tool")" "$TMP/no jq/$tool"; done
  input="$(claude_input ls)"
  PATH="$TMP/no jq" run_hook "$REPO_ROOT/$rel" "$input"
  expect_block "$rel without jq" "jq is required"
done

echo
echo "----------------------------------------"
echo "PASS=$PASS  FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
