#!/usr/bin/env bash
set -uo pipefail

unset ALLOW_MAIN_COMMIT
unset CLAUDE_PROJECT_DIR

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
  'node "$CLAUDE_PROJECT_DIR/.claude/hooks/suggest-compact.mjs"'
  'bash "$CLAUDE_PROJECT_DIR/.claude/hooks/git-guard.sh"'
  'bash "$CLAUDE_PROJECT_DIR/.claude/hooks/post-lint.sh"'
  'bash "$CLAUDE_PROJECT_DIR/.claude/hooks/stop-check.sh"'
)

CODEX_EXPECT=(
  'bash "$(git rev-parse --show-toplevel)/.codex/hooks/protect-config.sh"'
  'node "$(git rev-parse --show-toplevel)/.codex/hooks/suggest-compact.mjs"'
  'bash "$(git rev-parse --show-toplevel)/.codex/hooks/git-guard.sh"'
  'bash "$(git rev-parse --show-toplevel)/.codex/hooks/post-lint.sh"'
  'bash "$(git rev-parse --show-toplevel)/.codex/hooks/stop-check.sh"'
)

WORKTREE_EXPECT='bash "${CLAUDE_PROJECT_DIR:-.}/.claude/hooks/worktree-setup.sh"'

CLAUDE_WIRING_EXPECT=(
  'SessionStart|startup|bash "${CLAUDE_PROJECT_DIR:-.}/.claude/hooks/worktree-setup.sh"'
  'SubagentStart||bash "${CLAUDE_PROJECT_DIR:-.}/.claude/hooks/worktree-setup.sh"'
  'PreToolUse|Write|Edit|MultiEdit|bash "$CLAUDE_PROJECT_DIR/.claude/hooks/protect-config.sh"'
  'PreToolUse|*|node "$CLAUDE_PROJECT_DIR/.claude/hooks/suggest-compact.mjs"'
  'PreToolUse|Bash|bash "$CLAUDE_PROJECT_DIR/.claude/hooks/git-guard.sh"'
  'PostToolUse|Write|Edit|MultiEdit|bash "$CLAUDE_PROJECT_DIR/.claude/hooks/post-lint.sh"'
  'Stop||bash "$CLAUDE_PROJECT_DIR/.claude/hooks/stop-check.sh"'
)

CODEX_WIRING_EXPECT=(
  'PreToolUse|Write|Edit|MultiEdit|bash "$(git rev-parse --show-toplevel)/.codex/hooks/protect-config.sh"'
  'PreToolUse|*|node "$(git rev-parse --show-toplevel)/.codex/hooks/suggest-compact.mjs"'
  'PreToolUse|Bash|bash "$(git rev-parse --show-toplevel)/.codex/hooks/git-guard.sh"'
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
if [ "${#claude_cmds[@]}" -eq 5 ]; then
  ok "Claude hook command count is 5"
else
  bad "Claude hook command count want 5 got ${#claude_cmds[@]}"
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
if [ "${#codex_cmds[@]}" -eq 5 ]; then
  ok "Codex hook command count is 5"
else
  bad "Codex hook command count want 5 got ${#codex_cmds[@]}"
fi
idx=0
for want in "${CODEX_EXPECT[@]}"; do
  got="${codex_cmds[$idx]:-}"
  [ "$got" = "$want" ] && ok "Codex command $((idx + 1)) exact match" \
    || bad "Codex command $((idx + 1)) want=$want got=$got"
  idx=$((idx + 1))
done

pc_of="$(jq -r '.hooks.PreToolUse[] | select(.matcher == "Write|Edit|MultiEdit") | .hooks[0].onFailure // empty' "$CLAUDE_SETTINGS")"
gg_of="$(jq -r '.hooks.PreToolUse[] | select(.matcher == "Bash") | .hooks[0].onFailure // empty' "$CLAUDE_SETTINGS")"
other_of="$(jq -r '.hooks.PreToolUse[] | select(.matcher == "*") | .hooks[0].onFailure // empty' "$CLAUDE_SETTINGS")"
pl_of="$(jq -r '.hooks.PostToolUse[0].hooks[0].onFailure // empty' "$CLAUDE_SETTINGS")"
sc_of="$(jq -r '.hooks.Stop[0].hooks[0].onFailure // empty' "$CLAUDE_SETTINGS")"
[ "$pc_of" = "block" ] && ok "protect-config onFailure block" || bad "protect-config onFailure want block got $pc_of"
[ "$gg_of" = "block" ] && ok "git-guard onFailure block" || bad "git-guard onFailure want block got $gg_of"
[ -z "$other_of" ] && ok "suggest-compact has no onFailure" || bad "suggest-compact onFailure should be absent got $other_of"
[ -z "$pl_of" ] && ok "post-lint has no onFailure" || bad "post-lint onFailure should be absent got $pl_of"
[ -z "$sc_of" ] && ok "stop-check has no onFailure" || bad "stop-check onFailure should be absent got $sc_of"

codex_of_count="$(jq '[.. | objects | select(has("onFailure"))] | length' "$CODEX_HOOKS")"
[ "$codex_of_count" -eq 0 ] && ok "Codex has no onFailure keys" \
  || bad "Codex onFailure count want 0 got $codex_of_count"

ss_cmd="$(jq -r '.hooks.SessionStart[0].hooks[0].command' "$CLAUDE_SETTINGS")"
sa_cmd="$(jq -r '.hooks.SubagentStart[0].hooks[0].command' "$CLAUDE_SETTINGS")"
[ "$ss_cmd" = "$WORKTREE_EXPECT" ] && ok "SessionStart worktree-setup unchanged" \
  || bad "SessionStart want $WORKTREE_EXPECT got $ss_cmd"
[ "$sa_cmd" = "$WORKTREE_EXPECT" ] && ok "SubagentStart worktree-setup unchanged" \
  || bad "SubagentStart want $WORKTREE_EXPECT got $sa_cmd"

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
unset SUGGEST_COMPACT_THRESHOLD SUGGEST_COMPACT_THRESHOLD_2 SUGGEST_COMPACT_WINDOW

PC_CMD="${claude_cmds[0]}"
GG_CMD="${claude_cmds[2]}"
SC_CMD="${claude_cmds[1]}"
PL_CMD="${claude_cmds[3]}"
STOP_CMD="${claude_cmds[4]}"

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

TRANSCRIPT="$FIX/over.jsonl"
usage_line 0 900000 0 >"$TRANSCRIPT"
run_wired_stdout "$FIX" "$SC_CMD" "$(printf '{"transcript_path":"%s"}' "$TRANSCRIPT")"
echo "$OUT" | grep -q 'suggest-compact' \
  && ok "Claude suggest-compact warns at 900k from sub" \
  || bad "Claude suggest-compact rc=$RC out=$OUT"

run_wired_stdout "$FIX" "$PL_CMD" '{}'
[ "$RC" -eq 0 ] && ok "Claude post-lint empty input from sub" \
  || bad "Claude post-lint rc=$RC out=$OUT"

echo 'x' > "$FIX/src.ts"
run_wired_stdout "$FIX" "$STOP_CMD" '{"stop_hook_active":false}'
echo "$OUT" | grep -qE '"decision": *"block"' \
  && ok "Claude stop-check blocks failing gate from sub" \
  || bad "Claude stop-check block rc=$RC out=$OUT"

unset CLAUDE_PROJECT_DIR
echo "Codex wired execution from subfolder"
run_wired_merged "$FIX" "${codex_cmds[0]}" '{"tool_input":{"file_path":"/repo/biome.json"}}'
[ "$RC" -eq 2 ] && ok "Codex protect-config biome.json blocks from sub" \
  || bad "Codex protect-config biome.json rc=$RC out=$OUT"
run_wired_merged "$FIX" "${codex_cmds[0]}" '{"tool_input":{"file_path":"/repo/src/app.ts"}}'
[ "$RC" -eq 0 ] && ok "Codex protect-config app.ts allows from sub" \
  || bad "Codex protect-config app.ts rc=$RC out=$OUT"

run_wired_merged "$FIX" "${codex_cmds[2]}" "$(printf '{"tool_input":{"command":%s}}' "$(printf '%s' 'git commit -m "feat: x"' | jq -Rs .)")"
[ "$RC" -eq 2 ] && ok "Codex git-guard commit on main blocks from sub" \
  || bad "Codex git-guard commit rc=$RC out=$OUT"
run_wired_stdout "$FIX" "${codex_cmds[2]}" "$(printf '{"tool_input":{"command":%s}}' "$(printf '%s' 'git status' | jq -Rs .)")"
[ "$RC" -eq 0 ] && ok "Codex git-guard git status allows from sub" \
  || bad "Codex git-guard status rc=$RC out=$OUT"

usage_line 0 900000 0 >"$TRANSCRIPT"
run_wired_stdout "$FIX" "${codex_cmds[1]}" "$(printf '{"transcript_path":"%s"}' "$TRANSCRIPT")"
echo "$OUT" | grep -q 'suggest-compact' \
  && ok "Codex suggest-compact warns at 900k from sub" \
  || bad "Codex suggest-compact rc=$RC out=$OUT"

run_wired_stdout "$FIX" "${codex_cmds[3]}" '{}'
[ "$RC" -eq 0 ] && ok "Codex post-lint empty input from sub" \
  || bad "Codex post-lint rc=$RC out=$OUT"

echo 'y' > "$FIX/src2.ts"
run_wired_stdout "$FIX" "${codex_cmds[4]}" '{"stop_hook_active":false}'
echo "$OUT" | grep -qE '"decision": *"block"' \
  && ok "Codex stop-check blocks failing gate from sub" \
  || bad "Codex stop-check block rc=$RC out=$OUT"

rm -rf "$(dirname "$FIX")"

echo
echo "----------------------------------------"
echo "PASS=$PASS  FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
