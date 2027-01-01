#!/usr/bin/env bash
set -uo pipefail

unset ALLOW_MAIN_COMMIT
unset CLAUDE_PROJECT_DIR
unset CHECK_TIMEOUT

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CLAUDE_SETTINGS="$REPO_ROOT/.claude/settings.json"
CODEX_HOOKS="$REPO_ROOT/.codex/hooks.json"

PASS=0
FAIL=0
ok()  { printf '  \033[32mPASS\033[0m %s\n' "$1"; PASS=$((PASS + 1)); }
bad() { printf '  \033[31mFAIL\033[0m %s\n' "$1"; FAIL=$((FAIL + 1)); }

git_quiet() { git -c user.email=test@example.com -c user.name=test "$@" >/dev/null 2>&1; }

CLAUDE_EXPECT=(
  'bash "$CLAUDE_PROJECT_DIR/.claude/hooks/protect-config.sh"'
  'node "$CLAUDE_PROJECT_DIR/.claude/hooks/context-checkpoint.mjs"'
  'bash "$CLAUDE_PROJECT_DIR/.claude/hooks/git-guard.sh"'
  'bash "$CLAUDE_PROJECT_DIR/.claude/hooks/protect-shell.sh"'
  'bash "$CLAUDE_PROJECT_DIR/.claude/hooks/post-lint.sh"'
  'bash "$CLAUDE_PROJECT_DIR/.claude/hooks/stop-check.sh"'
  'node "$CLAUDE_PROJECT_DIR/.claude/hooks/context-checkpoint.mjs"'
)

CODEX_EXPECT=(
  'bash "$(git rev-parse --show-toplevel)/.codex/hooks/protect-config.sh"'
  'node "$(git rev-parse --show-toplevel)/.codex/hooks/context-checkpoint.mjs"'
  'bash "$(git rev-parse --show-toplevel)/.codex/hooks/git-guard.sh"'
  'bash "$(git rev-parse --show-toplevel)/.codex/hooks/protect-shell.sh"'
  'bash "$(git rev-parse --show-toplevel)/.codex/hooks/post-lint.sh"'
  'bash "$(git rev-parse --show-toplevel)/.codex/hooks/stop-check.sh"'
)

WORKTREE_EXPECT='bash "${CLAUDE_PROJECT_DIR:-.}/.claude/hooks/worktree-setup.sh"'
CODEX_SESSION_EXPECT="bash \"\$(git rev-parse --show-toplevel)/scripts/sync-local-docs.sh\" 2>&1 | grep -A1 '実ディレクトリ' || true"

CLAUDE_WIRING_EXPECT=(
  'SessionStart|startup|fork|bash "${CLAUDE_PROJECT_DIR:-.}/.claude/hooks/worktree-setup.sh"'
  'PreToolUse|Write|Edit|MultiEdit|NotebookEdit|Delete|bash "$CLAUDE_PROJECT_DIR/.claude/hooks/protect-config.sh"'
  'PreToolUse|*|node "$CLAUDE_PROJECT_DIR/.claude/hooks/context-checkpoint.mjs"'
  'PreToolUse|Bash|bash "$CLAUDE_PROJECT_DIR/.claude/hooks/git-guard.sh"'
  'PreToolUse|Bash|bash "$CLAUDE_PROJECT_DIR/.claude/hooks/protect-shell.sh"'
  'PostToolUse|Write|Edit|MultiEdit|bash "$CLAUDE_PROJECT_DIR/.claude/hooks/post-lint.sh"'
  'Stop||bash "$CLAUDE_PROJECT_DIR/.claude/hooks/stop-check.sh"'
  'Stop||node "$CLAUDE_PROJECT_DIR/.claude/hooks/context-checkpoint.mjs"'
)

CODEX_WIRING_EXPECT=(
  "SessionStart|startup|fork|$CODEX_SESSION_EXPECT"
  'PreToolUse|Write|Edit|MultiEdit|Bash|bash "$(git rev-parse --show-toplevel)/.codex/hooks/protect-config.sh"'
  'PreToolUse|*|node "$(git rev-parse --show-toplevel)/.codex/hooks/context-checkpoint.mjs"'
  'PreToolUse|Bash|bash "$(git rev-parse --show-toplevel)/.codex/hooks/git-guard.sh"'
  'PreToolUse|Bash|bash "$(git rev-parse --show-toplevel)/.codex/hooks/protect-shell.sh"'
  'PostToolUse|Write|Edit|MultiEdit|bash "$(git rev-parse --show-toplevel)/.codex/hooks/post-lint.sh"'
  'Stop||bash "$(git rev-parse --show-toplevel)/.codex/hooks/stop-check.sh"'
)

usage_line() {
  printf '{"type":"assistant","message":{"usage":{"input_tokens":%s,"cache_read_input_tokens":%s,"cache_creation_input_tokens":%s}}}\n' \
    "$1" "$2" "$3"
}

collect_claude_commands() {
  jq -r '
    .hooks.PreToolUse[]?.hooks[]?.command,
    .hooks.PostToolUse[]?.hooks[]?.command,
    .hooks.Stop[]?.hooks[]?.command
  ' "$CLAUDE_SETTINGS"
}

collect_codex_commands() {
  jq -r '
    .hooks.PreToolUse[]?.hooks[]?.command,
    .hooks.PostToolUse[]?.hooks[]?.command,
    .hooks.Stop[]?.hooks[]?.command
  ' "$CODEX_HOOKS"
}

collect_claude_wiring() {
  jq -r '
    .hooks | to_entries[] | .key as $event | .value[] |
    ((.matcher // "") | tostring) as $matcher |
    .hooks[] | "\($event)|\($matcher)|\(.command)"
  ' "$CLAUDE_SETTINGS"
}

collect_codex_wiring() {
  jq -r '
    .hooks | to_entries[] | .key as $event | .value[] |
    ((.matcher // "") | tostring) as $matcher |
    .hooks[] | "\($event)|\($matcher)|\(.command)"
  ' "$CODEX_HOOKS"
}

compare_wiring_lines() { # $1=label $2=collector fn $3..=expected lines
  local label="$1" collector="$2"
  shift 2
  local -a expect=("$@")
  local got=() line i
  while IFS= read -r line; do got+=("$line"); done < <("$collector")
  if [ "${#got[@]}" -ne "${#expect[@]}" ]; then
    bad "$label wiring line count want ${#expect[@]} got ${#got[@]}"
    return
  fi
  for i in "${!expect[@]}"; do
    [ "${got[$i]}" = "${expect[$i]}" ] && ok "$label wiring line $((i + 1))" \
      || bad "$label wiring line $((i + 1)) want=${expect[$i]} got=${got[$i]:-}"
  done
}

echo "wiring shape"
relative_claude=0
while IFS= read -r cmd; do
  case "$cmd" in
    'bash .'*|'node .'*) bad "Claude relative command: $cmd"; relative_claude=1 ;;
  esac
done < <(collect_claude_commands)
[ "$relative_claude" -eq 0 ] && ok "Claude hooks have no bash/node relative wiring"

relative_codex=0
while IFS= read -r cmd; do
  case "$cmd" in
    'bash .'*|'node .'*) bad "Codex relative command: $cmd"; relative_codex=1 ;;
  esac
done < <(collect_codex_commands)
[ "$relative_codex" -eq 0 ] && ok "Codex hooks have no bash/node relative wiring"

compare_wiring_lines "Claude" collect_claude_wiring "${CLAUDE_WIRING_EXPECT[@]}"
compare_wiring_lines "Codex" collect_codex_wiring "${CODEX_WIRING_EXPECT[@]}"

claude_cmds=()
while IFS= read -r line; do claude_cmds+=("$line"); done < <(collect_claude_commands)
if [ "${#claude_cmds[@]}" -eq 7 ]; then
  ok "Claude hook command count is 7"
else
  bad "Claude hook command count want 7 got ${#claude_cmds[@]}"
fi
idx=0
for want in "${CLAUDE_EXPECT[@]}"; do
  got="${claude_cmds[$idx]:-}"
  [ "$got" = "$want" ] && ok "Claude command $((idx + 1)) exact match" \
    || bad "Claude command $((idx + 1)) want=$want got=$got"
  idx=$((idx + 1))
done

codex_cmds=()
while IFS= read -r line; do codex_cmds+=("$line"); done < <(collect_codex_commands)
if [ "${#codex_cmds[@]}" -eq 6 ]; then
  ok "Codex hook command count is 6"
else
  bad "Codex hook command count want 6 got ${#codex_cmds[@]}"
fi
idx=0
for want in "${CODEX_EXPECT[@]}"; do
  got="${codex_cmds[$idx]:-}"
  [ "$got" = "$want" ] && ok "Codex command $((idx + 1)) exact match" \
    || bad "Codex command $((idx + 1)) want=$want got=$got"
  idx=$((idx + 1))
done

on_failure() {
  jq -r --arg file "/$2" '[.hooks[][].hooks[] | select(.command | contains($file)) | .onFailure // "absent"] | join(" ")' "$1"
}
pc_of="$(on_failure "$CLAUDE_SETTINGS" protect-config.sh)"
gg_of="$(on_failure "$CLAUDE_SETTINGS" git-guard.sh)"
ps_of="$(on_failure "$CLAUDE_SETTINGS" protect-shell.sh)"
other_of="$(on_failure "$CLAUDE_SETTINGS" context-checkpoint.mjs)"
pl_of="$(on_failure "$CLAUDE_SETTINGS" post-lint.sh)"
sc_of="$(on_failure "$CLAUDE_SETTINGS" stop-check.sh)"
[ "$pc_of" = "block" ] && ok "protect-config onFailure block" || bad "protect-config onFailure want block got $pc_of"
[ "$gg_of" = "block" ] && ok "git-guard onFailure block" || bad "git-guard onFailure want block got $gg_of"
[ "$ps_of" = "block" ] && ok "protect-shell onFailure block" || bad "protect-shell onFailure want block got $ps_of"
[ "$other_of" = "absent absent" ] && ok "context-checkpoint has no onFailure" || bad "context-checkpoint onFailure should be absent got $other_of"
[ "$pl_of" = absent ] && ok "post-lint has no onFailure" || bad "post-lint onFailure should be absent got $pl_of"
[ "$sc_of" = absent ] && ok "stop-check has no onFailure" || bad "stop-check onFailure should be absent got $sc_of"

got="$(jq -c '[.hooks.Stop[].hooks[] | select(.command | contains("/context-checkpoint.mjs")) | .timeout]' "$CLAUDE_SETTINGS")"
[ "$got" = "[10]" ] && ok "the context-checkpoint Stop hook has timeout 10" || bad "context-checkpoint Stop timeout want [10] got $got"

codex_of_count="$(jq '[.. | objects | select(has("onFailure"))] | length' "$CODEX_HOOKS")"
[ "$codex_of_count" -eq 3 ] && ok "Codex has exactly three onFailure keys" \
  || bad "Codex onFailure count want 3 got $codex_of_count"
for guard in protect-config git-guard protect-shell; do
  got="$(on_failure "$CODEX_HOOKS" "$guard.sh")"
  [ "$got" = "block" ] && ok "Codex $guard onFailure block" || bad "Codex $guard onFailure want block got $got"
done
[ "$(jq -c 'keys' "$CODEX_HOOKS")" = '["hooks"]' ] && ok "Codex hooks.json has no top-level key besides hooks" \
  || bad "Codex hooks.json top-level keys: $(jq -c 'keys' "$CODEX_HOOKS")"

ss_cmd="$(jq -r '.hooks.SessionStart[0].hooks[0].command' "$CLAUDE_SETTINGS")"
[ "$ss_cmd" = "$WORKTREE_EXPECT" ] && ok "SessionStart worktree-setup unchanged" \
  || bad "SessionStart want $WORKTREE_EXPECT got $ss_cmd"
jq -e '.hooks | has("SubagentStart") | not' "$CLAUDE_SETTINGS" >/dev/null && ok "Claude has no SubagentStart wiring" \
  || bad "Claude SubagentStart would sync the parent checkout, not the subagent worktree"
jq -e '.worktree.symlinkDirectories == ["tasks"]' "$CLAUDE_SETTINGS" >/dev/null && ok "Claude worktrees symlink tasks" \
  || bad "worktree.symlinkDirectories: $(jq -c '.worktree' "$CLAUDE_SETTINGS")"
while IFS='|' read -r key want; do
  got="$(jq -c --arg key "$key" 'if .attribution | has($key) then .attribution[$key] else "missing" end' "$CLAUDE_SETTINGS" 2>/dev/null)"
  [ "$got" = "$want" ] && ok "attribution.$key is $want" || bad "attribution.$key want $want got $got"
done <<'CASES'
commit|""
pr|""
sessionUrl|false
CASES

block_commands() {
  local file="$1" top="$2" second="$3"
  awk -v top="$top:" -v second="  $second:" '
    { sub(/\r$/, "") }
    /^[^ #]/ { in_top = ($0 == top); in_second = 0; next }
    /^  [^ #]/ { in_second = (in_top && $0 == second); next }
    in_second && /^ +(- )?run: / { sub(/^ +(- )?run: /, ""); print }
  ' "$file"
}

echo "git hook and CI wiring"
got="$(block_commands "$REPO_ROOT/lefthook.yml" pre-commit commands)"
[ "$got" = "bash scripts/check.sh staged" ] && ok "Lefthook pre-commit runs check.sh staged" \
  || bad "Lefthook pre-commit commands: [$got]"
got="$(block_commands "$REPO_ROOT/.github/workflows/ci.yml" jobs checks)"
printf '%s\n' "$got" | grep -qxF "bash scripts/check.sh all" && ok "the CI checks job runs check.sh all" \
  || bad "CI checks job commands: [$got]"

make_exec_fixture() {
  local base dir
  base="$(mktemp -d)"
  dir="$base/repo with spaces"
  mkdir -p "$dir/.claude" "$dir/.codex" "$dir/scripts"
  cp -R "$REPO_ROOT/.claude/hooks" "$dir/.claude/"
  cp "$REPO_ROOT/.claude/settings.json" "$dir/.claude/"
  cp -R "$REPO_ROOT/.codex/hooks" "$dir/.codex/"
  cp "$REPO_ROOT/.codex/hooks.json" "$dir/.codex/"
  cp -R "$REPO_ROOT/scripts/lib" "$dir/scripts/"
  cp "$REPO_ROOT/scripts/check.sh" "$dir/scripts/"
  echo '{}' > "$dir/package.json"
  : > "$dir/pnpm-lock.yaml"
  mkdir -p "$dir/bin"
  printf '#!/usr/bin/env bash\nfor i in $(seq -w 1 40); do echo "OUT_$i"; done\nexit 1\n' > "$dir/bin/pnpm"
  chmod +x "$dir/bin/pnpm"
  git_quiet -C "$dir" init -b main
  git_quiet -C "$dir" add -A
  git_quiet -C "$dir" commit -m seed
  mkdir -p "$dir/sub"
  echo "$dir"
}

run_wired_merged() { # $1=fixture $2=command $3=stdin -> RC, OUT
  OUT="$(cd "$1/sub" && printf '%s' "$3" | PATH="$1/bin:$PATH" bash -c "$2" 2>&1)"
  RC=$?
}

run_wired_stdout() { # $1=fixture $2=command $3=stdin -> RC, OUT (stdout only)
  OUT="$(cd "$1/sub" && printf '%s' "$3" | PATH="$1/bin:$PATH" bash -c "$2" 2>/dev/null)"
  RC=$?
}

echo "Claude wired execution from subfolder"
FIX="$(make_exec_fixture)"
export HOOK_PROFILE=strict
export CLAUDE_PROJECT_DIR="$FIX"
unset CONTEXT_CHECKPOINT_SOFT CONTEXT_CHECKPOINT_HARD CONTEXT_CHECKPOINT_RESET
export CONTEXT_CHECKPOINT_STATE_DIR="$(dirname "$FIX")/state"
mkdir "$CONTEXT_CHECKPOINT_STATE_DIR"

wired_command() {
  jq -r --arg file "/$2" --arg event "${3:-}" '.hooks | to_entries[] | select($event == "" or .key == $event)
    | .value[].hooks[].command | select(contains($file))' "$1"
}
PC_CMD="$(wired_command "$CLAUDE_SETTINGS" protect-config.sh)"
GG_CMD="$(wired_command "$CLAUDE_SETTINGS" git-guard.sh)"
PS_CMD="$(wired_command "$CLAUDE_SETTINGS" protect-shell.sh)"
SC_CMD="$(wired_command "$CLAUDE_SETTINGS" context-checkpoint.mjs PreToolUse)"
SC_STOP_CMD="$(wired_command "$CLAUDE_SETTINGS" context-checkpoint.mjs Stop)"
PL_CMD="$(wired_command "$CLAUDE_SETTINGS" post-lint.sh)"
STOP_CMD="$(wired_command "$CLAUDE_SETTINGS" stop-check.sh)"

run_wired_merged "$FIX" "$PC_CMD" '{"tool_input":{"file_path":"/repo/biome.json"}}'
[ "$RC" -eq 2 ] && ok "Claude protect-config biome.json blocks from sub" \
  || bad "Claude protect-config biome.json rc=$RC out=$OUT"
run_wired_merged "$FIX" "$PC_CMD" '{"tool_input":{"file_path":"/repo/src/app.ts"}}'
[ "$RC" -eq 0 ] && ok "Claude protect-config app.ts allows from sub" \
  || bad "Claude protect-config app.ts rc=$RC out=$OUT"

run_wired_merged "$FIX" "$GG_CMD" "$(printf '{"tool_input":{"command":%s}}' "$(printf '%s' 'git commit -m "feat: x"' | jq -Rs .)")"
[ "$RC" -eq 2 ] && ok "Claude git-guard commit on main blocks from sub" \
  || bad "Claude git-guard commit rc=$RC out=$OUT"
run_wired_stdout "$FIX" "$GG_CMD" "$(printf '{"tool_input":{"command":%s}}' "$(printf '%s' 'git status' | jq -Rs .)")"
[ "$RC" -eq 0 ] && ok "Claude git-guard git status allows from sub" \
  || bad "Claude git-guard status rc=$RC out=$OUT"

run_wired_merged "$FIX" "$PS_CMD" '{"tool_input":{"command":"cat .env"}}'
{ [ "$RC" -eq 2 ] && [[ "$OUT" == *"names a secret file"* ]]; } && ok "Claude protect-shell blocks a secret from sub" \
  || bad "Claude protect-shell secret rc=$RC out=$OUT"
run_wired_merged "$FIX" "$PS_CMD" '{"tool_input":{"command":"git status"}}'
{ [ "$RC" -eq 0 ] && [ -z "$OUT" ]; } && ok "Claude protect-shell allows git status from sub" \
  || bad "Claude protect-shell status rc=$RC out=$OUT"

TRANSCRIPT="$FIX/over.jsonl"
usage_line 0 900000 0 >"$TRANSCRIPT"
run_wired_stdout "$FIX" "$SC_CMD" "$(printf '{"hook_event_name":"PreToolUse","session_id":"claude","transcript_path":"%s"}' "$TRANSCRIPT")"
echo "$OUT" | grep -q 'context-checkpoint' \
  && ok "Claude context-checkpoint warns at 900k from sub" \
  || bad "Claude context-checkpoint rc=$RC out=$OUT"
run_wired_stdout "$FIX" "$SC_STOP_CMD" "$(printf '{"hook_event_name":"Stop","session_id":"claude","transcript_path":"%s"}' "$TRANSCRIPT")"
printf '%s' "$OUT" | jq -e '.decision == "block"' >/dev/null 2>&1 \
  && ok "Claude context-checkpoint stops at 900k from sub" \
  || bad "Claude context-checkpoint Stop rc=$RC out=$OUT"

run_wired_stdout "$FIX" "$PL_CMD" '{}'
[ "$RC" -eq 0 ] && ok "Claude post-lint empty input from sub" \
  || bad "Claude post-lint rc=$RC out=$OUT"

echo 'x' > "$FIX/src.ts"
run_wired_stdout "$FIX" "$STOP_CMD" '{"stop_hook_active":false}'
{ echo "$OUT" | grep -qE '"decision": *"block"' && echo "$OUT" | grep -q 'lint failed'; } \
  && ok "Claude stop-check blocks failing gate from sub" \
  || bad "Claude stop-check block rc=$RC out=$OUT"

unset CLAUDE_PROJECT_DIR
echo "Codex wired execution from subfolder"
CODEX_PC_CMD="$(wired_command "$CODEX_HOOKS" protect-config.sh)"
CODEX_SC_CMD="$(wired_command "$CODEX_HOOKS" context-checkpoint.mjs)"
CODEX_GG_CMD="$(wired_command "$CODEX_HOOKS" git-guard.sh)"
CODEX_PS_CMD="$(wired_command "$CODEX_HOOKS" protect-shell.sh)"
CODEX_PL_CMD="$(wired_command "$CODEX_HOOKS" post-lint.sh)"
CODEX_STOP_CMD="$(wired_command "$CODEX_HOOKS" stop-check.sh)"
run_wired_merged "$FIX" "$CODEX_PC_CMD" '{"tool_input":{"file_path":"/repo/biome.json"}}'
[ "$RC" -eq 2 ] && ok "Codex protect-config biome.json blocks from sub" \
  || bad "Codex protect-config biome.json rc=$RC out=$OUT"
run_wired_merged "$FIX" "$CODEX_PC_CMD" '{"tool_input":{"file_path":"/repo/src/app.ts"}}'
[ "$RC" -eq 0 ] && ok "Codex protect-config app.ts allows from sub" \
  || bad "Codex protect-config app.ts rc=$RC out=$OUT"

run_wired_merged "$FIX" "$CODEX_GG_CMD" "$(printf '{"tool_input":{"command":%s}}' "$(printf '%s' 'git commit -m "feat: x"' | jq -Rs .)")"
[ "$RC" -eq 2 ] && ok "Codex git-guard commit on main blocks from sub" \
  || bad "Codex git-guard commit rc=$RC out=$OUT"
run_wired_stdout "$FIX" "$CODEX_GG_CMD" "$(printf '{"tool_input":{"command":%s}}' "$(printf '%s' 'git status' | jq -Rs .)")"
[ "$RC" -eq 0 ] && ok "Codex git-guard git status allows from sub" \
  || bad "Codex git-guard status rc=$RC out=$OUT"

run_wired_merged "$FIX" "$CODEX_PS_CMD" '{"tool_input":{"command":"cat .env"}}'
{ [ "$RC" -eq 2 ] && [[ "$OUT" == *"names a secret file"* ]]; } && ok "Codex protect-shell blocks a secret from sub" \
  || bad "Codex protect-shell secret rc=$RC out=$OUT"
run_wired_merged "$FIX" "$CODEX_PS_CMD" '{"tool_input":{"command":"git status"}}'
{ [ "$RC" -eq 0 ] && [ -z "$OUT" ]; } && ok "Codex protect-shell allows git status from sub" \
  || bad "Codex protect-shell status rc=$RC out=$OUT"

printf '{"type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":900000}}}}\n' >"$TRANSCRIPT"
run_wired_stdout "$FIX" "$CODEX_SC_CMD" "$(printf '{"hook_event_name":"PreToolUse","session_id":"codex","transcript_path":"%s"}' "$TRANSCRIPT")"
echo "$OUT" | grep -q 'context-checkpoint' \
  && ok "Codex context-checkpoint warns at 900k from sub" \
  || bad "Codex context-checkpoint rc=$RC out=$OUT"

run_wired_stdout "$FIX" "$CODEX_PL_CMD" '{}'
[ "$RC" -eq 0 ] && ok "Codex post-lint empty input from sub" \
  || bad "Codex post-lint rc=$RC out=$OUT"

run_wired_merged "$FIX" "$CODEX_PC_CMD" '{"tool_name":"Bash","tool_input":{"command":"cd .. && apply_patch < p.txt"}}'
{ [ "$RC" -eq 2 ] && [[ "$OUT" == *"through the shell"* ]]; } && ok "Codex protect-config blocks shell apply_patch from sub" \
  || bad "Codex protect-config shell apply_patch rc=$RC out=$OUT"
run_wired_merged "$FIX" "$CODEX_PC_CMD" '{"tool_name":"Bash","tool_input":{"command":"git status"}}'
[ "$RC" -eq 0 ] && ok "Codex protect-config allows an ordinary shell command from sub" \
  || bad "Codex protect-config git status rc=$RC out=$OUT"

echo 'y' > "$FIX/src2.ts"
run_wired_stdout "$FIX" "$CODEX_STOP_CMD" '{"stop_hook_active":false}'
{ echo "$OUT" | grep -qE '"decision": *"block"' && echo "$OUT" | grep -q 'lint failed'; } \
  && ok "Codex stop-check blocks failing gate from sub" \
  || bad "Codex stop-check block rc=$RC out=$OUT"

rm -rf "$(dirname "$FIX")"

echo "Codex SessionStart from linked worktrees"
SESSION_CMD="$(jq -r '.hooks.SessionStart[0].hooks[0].command' "$CODEX_HOOKS")"
make_session_fixture() {
  BASE="$(mktemp -d)"
  MAIN="$BASE/main repo"
  mkdir -p "$MAIN/scripts" "$MAIN/sub"
  cp "$REPO_ROOT/scripts/sync-local-docs.sh" "$MAIN/scripts/"
  echo '/tasks' > "$MAIN/.gitignore"
  : > "$MAIN/sub/.keep"
}

seed_session_worktrees() {
  git_quiet -C "$MAIN" init -b main
  git_quiet -C "$MAIN" add -A
  git_quiet -C "$MAIN" commit -m seed
  for wt in fresh real; do git_quiet -C "$MAIN" worktree add -b "$wt" "$BASE/$wt wt"; done
  mkdir -p "$BASE/real wt/tasks"
}

make_session_fixture
seed_session_worktrees
[ -f "$BASE/fresh wt/scripts/sync-local-docs.sh" ] && ok "worktree fixture has the sync script" || bad "worktree fixture is incomplete"

run_wired_stdout "$MAIN" "$SESSION_CMD" '{}'
{ [ "$RC" -eq 0 ] && [ -z "$OUT" ]; } && ok "Codex SessionStart is silent in the main checkout" \
  || bad "Codex SessionStart main rc=$RC out=$OUT"
run_wired_stdout "$BASE/fresh wt" "$SESSION_CMD" '{}'
{ [ "$RC" -eq 0 ] && [ -z "$OUT" ]; } && ok "Codex SessionStart is silent in a fresh worktree" \
  || bad "Codex SessionStart fresh worktree rc=$RC out=$OUT"
{ [ -L "$BASE/fresh wt/tasks" ] && [ "$BASE/fresh wt/tasks" -ef "$MAIN/tasks" ]; } && ok "Codex SessionStart links tasks to the main checkout" \
  || bad "Codex SessionStart did not link tasks"
run_wired_stdout "$BASE/real wt" "$SESSION_CMD" '{}'
{ [ "$RC" -eq 0 ] && [[ "$OUT" == *"実ディレクトリ"* ]] && [ "$(printf '%s\n' "$OUT" | wc -l)" -eq 2 ]; } \
  && ok "Codex SessionStart prints only the two-line warning for a real tasks directory" \
  || bad "Codex SessionStart real tasks rc=$RC out=$OUT"
rm -rf "$BASE"

echo "Claude SessionStart from linked worktrees"
make_session_fixture
mkdir -p "$MAIN/.claude/hooks"
cp "$REPO_ROOT/.claude/hooks/worktree-setup.sh" "$MAIN/.claude/hooks/"
seed_session_worktrees
{ [ -f "$BASE/fresh wt/.claude/hooks/worktree-setup.sh" ] && [ ! -e "$BASE/fresh wt/tasks" ]; } && ok "Claude worktree fixture has the hook and no tasks yet" \
  || bad "Claude worktree fixture is incomplete"

run_claude_session() {
  OUT="$(cd "$1/sub" && printf '{}' | CLAUDE_PROJECT_DIR="$1" bash -c "$ss_cmd" 2>"$BASE/stderr")"
  RC=$?
  ERR="$(cat "$BASE/stderr")"
}

run_claude_session "$MAIN"
{ [ "$RC" -eq 0 ] && [ -z "$OUT$ERR" ] && [ ! -e "$MAIN/tasks" ]; } && ok "Claude SessionStart does nothing in the main checkout" \
  || bad "Claude SessionStart main rc=$RC out=$OUT err=$ERR"
run_claude_session "$BASE/fresh wt"
{ [ "$RC" -eq 0 ] && [ -z "$OUT$ERR" ]; } && ok "Claude SessionStart is silent in a fresh worktree" \
  || bad "Claude SessionStart fresh worktree rc=$RC out=$OUT err=$ERR"
{ [ -L "$BASE/fresh wt/tasks" ] && [ "$BASE/fresh wt/tasks" -ef "$MAIN/tasks" ]; } && ok "Claude SessionStart links tasks to the main checkout" \
  || bad "Claude SessionStart did not link tasks"
run_claude_session "$BASE/real wt"
{ [ "$RC" -eq 0 ] && [ -z "$OUT" ] && [[ "$ERR" == *"実ディレクトリ"* ]] && [ "$(printf '%s\n' "$ERR" | wc -l)" -eq 2 ]; } \
  && ok "Claude SessionStart prints only the two-line warning to stderr for a real tasks directory" \
  || bad "Claude SessionStart real tasks rc=$RC out=$OUT err=$ERR"
rm -rf "$BASE"

echo
echo "----------------------------------------"
echo "PASS=$PASS  FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
