#!/usr/bin/env bash
set -uo pipefail
unset CONTEXT_CHECKPOINT_SOFT CONTEXT_CHECKPOINT_HARD CONTEXT_CHECKPOINT_RESET CONTEXT_CHECKPOINT_STATE_DIR HOOK_PROFILE CLAUDE_PROJECT_DIR

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
NODE="${NODE:-node}"
CLAUDE_HOOK="$REPO_ROOT/.claude/hooks/context-checkpoint.mjs"
CODEX_HOOK="$REPO_ROOT/.codex/hooks/context-checkpoint.mjs"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
export TMPDIR="$TMP/os-tmp"
LANE="$TMP/lane"
MAIN="$TMP/main"
NO_GIT="$TMP/no-git"
mkdir -p "$TMPDIR" "$LANE" "$MAIN/.git" "$NO_GIT"
echo 'gitdir: elsewhere' >"$LANE/.git"
LOG="$TMP/log.jsonl"
SID=s1

PASS=0
FAIL=0
ok()  { printf '  \033[32mPASS\033[0m %s\n' "$1"; PASS=$((PASS + 1)); }
bad() { printf '  \033[31mFAIL\033[0m %s\n' "$1"; FAIL=$((FAIL + 1)); }

usage_line() {
  printf '{"type":"assistant"%s,"message":{"model":"m","usage":{"input_tokens":%s,"cache_read_input_tokens":%s,"cache_creation_input_tokens":%s}}}\n' \
    "${4:-}" "$1" "$2" "$3"
}

usage_line_iters() {
  printf '{"type":"assistant","message":{"usage":{"input_tokens":%s,"cache_read_input_tokens":0,"cache_creation_input_tokens":0,"iterations":%s}}}\n' "$1" "$2"
}

filler_line() {
  printf '{"type":"user","message":{"content":"%s"}}\n' "$(head -c "$1" /dev/zero | tr '\0' 'x')"
}

codex_line() {
  printf '{"type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":9000000},"last_token_usage":{"input_tokens":%s,"cached_input_tokens":%s},"model_context_window":%s}}}\n' \
    "$1" "${2:-0}" "${3:-null}"
}

fresh() {
  CONTEXT_CHECKPOINT_STATE_DIR="$(mktemp -d "$TMP/state.XXXXXX")"
  export CONTEXT_CHECKPOINT_STATE_DIR
}

send() {
  OUT="$(printf '%s' "$2" | "$NODE" "$1" 2>"$TMP/stderr")"
  RC=$?
  ERR="$(cat "$TMP/stderr")"
}

fire() {
  local extra="${2:-}"
  send "$HOOK" "{\"hook_event_name\":\"$1\",\"session_id\":\"$SID\",\"transcript_path\":\"$LOG\"${extra:+,$extra}}"
}

at() {
  if [ "$HOOK" = "$CODEX_HOOK" ]; then codex_line "$1" >"$LOG"; else usage_line 0 "$1" 0 >"$LOG"; fi
}
mid() { at "$1"; fire PreToolUse "${2:-}"; }
end() { at "$1"; fire Stop "${2:-}"; }

clean() { [ "$RC" -eq 0 ] && [ -z "$ERR" ]; }
seen() { printf 'rc=%s out=%s err=%s' "$RC" "$OUT" "$ERR"; }
silent() {
  if clean && [ -z "$OUT" ]; then ok "$1"; else bad "$1: $(seen)"; fi
}
told() {
  local text
  text="$(printf '%s' "$OUT" | jq -r 'select(keys == ["hookSpecificOutput"]) | .hookSpecificOutput | select(.hookEventName == "PreToolUse" and keys == ["additionalContext","hookEventName"]) | .additionalContext' 2>/dev/null)"
  if clean && [[ "$text" == "[context-checkpoint]"*"$2 段目"* ]]; then ok "$1"; else bad "$1: want stage $2, $(seen)"; fi
}
stopped() {
  local text
  text="$(printf '%s' "$OUT" | jq -r 'select(keys == ["decision","reason"] and .decision == "block") | .reason' 2>/dev/null)"
  if clean && [[ "$text" == "[context-checkpoint]"*"$2 段目"* ]]; then ok "$1"; else bad "$1: want a stop at stage $2, $(seen)"; fi
}
stamps() {
  local got
  got="$(ls "$CONTEXT_CHECKPOINT_STATE_DIR" | wc -l | tr -d ' ')"
  if [ "$got" = "$2" ]; then ok "$1"; else bad "$1: want $2 stamps got $(ls "$CONTEXT_CHECKPOINT_STATE_DIR")"; fi
}
contains() {
  if [[ "$OUT" == *"$2"* ]]; then ok "$1"; else bad "$1: $(seen)"; fi
}
lacks() {
  if [ -n "$OUT" ] && [[ "$OUT" != *"$2"* ]]; then ok "$1"; else bad "$1: $(seen)"; fi
}
says_stage() {
  if [ "$2" -eq 0 ]; then silent "$1"; else told "$1" "$2"; fi
}

thresholds() {
  local label="$1" window="$2" soft="$3" hard="$4" extra="" used stage
  for used in $((soft - 1)):0 "$soft:1" $((soft + 1)):1 $((hard - 1)):1 "$hard:2" $((hard + 1)):2; do
    stage="${used#*:}"
    used="${used%:*}"
    fresh
    if [ "$HOOK" = "$CODEX_HOOK" ]; then
      codex_line "$used" 0 "$window" >"$LOG"
    else
      usage_line 0 "$used" 0 >"$LOG"
      extra="\"context_window\":{\"context_window_size\":$window}"
    fi
    fire PreToolUse "$extra"
    says_stage "$label: $used -> stage $stage" "$stage"
  done
}

reset_at() {
  local label="$1" value="$2" window="${3:-}"
  local extra=""
  fresh
  reset_mid() {
    local used="$1"
    if [ -n "$window" ]; then
      if [ "$HOOK" = "$CODEX_HOOK" ]; then
        codex_line "$used" 0 "$window" >"$LOG"
      else
        usage_line 0 "$used" 0 >"$LOG"
        extra='"context_window":{"context_window_size":'"$window"'}'
      fi
      fire PreToolUse "$extra"
    else
      mid "$used"
    fi
  }
  reset_mid 900000
  reset_mid "$value"
  reset_mid 900000
  silent "$label: $value does not reset"
  reset_mid $(($2 - 1))
  reset_mid 900000
  told "$label: $(($2 - 1)) resets" 2
}

export CLAUDE_PROJECT_DIR="$LANE"

for HOOK in "$CLAUDE_HOOK" "$CODEX_HOOK"; do
  name=Claude
  [ "$HOOK" = "$CODEX_HOOK" ] && name=Codex
  export HOOK_PROFILE=strict
  echo "$name thresholds"
  thresholds "$name window 200k" 200000 100000 140000
  thresholds "$name window 1M" 1000000 200000 280000
  thresholds "$name window unknown" null 200000 280000
  thresholds "$name window is text" '"100000"' 200000 280000
  thresholds "$name window is zero" 0 200000 280000
  thresholds "$name window is negative" -100000 200000 280000

  export CONTEXT_CHECKPOINT_SOFT=50000 CONTEXT_CHECKPOINT_HARD=60000
  thresholds "$name both overridden" 1000000 50000 60000
  unset CONTEXT_CHECKPOINT_HARD
  thresholds "$name soft alone keeps the default hard" null 50000 280000
  for value in 280000 300000; do
    export CONTEXT_CHECKPOINT_SOFT=$value
    thresholds "$name soft $value not below hard" null "$value" $((value * 7 / 5))
  done
  export CONTEXT_CHECKPOINT_SOFT=100001 CONTEXT_CHECKPOINT_HARD=100000
  thresholds "$name raised hard is rounded down" null 100001 140001
  for value in '' abc 0 -5 Infinity; do
    export CONTEXT_CHECKPOINT_SOFT="$value" CONTEXT_CHECKPOINT_HARD="$value"
    thresholds "$name broken value [$value]" null 200000 280000
  done
  unset CONTEXT_CHECKPOINT_SOFT CONTEXT_CHECKPOINT_HARD

  echo "$name reset"
  reset_at "$name default reset" 160000
  export CONTEXT_CHECKPOINT_RESET=50000
  reset_at "$name overridden reset" 50000
  for value in 200000 250000; do
    export CONTEXT_CHECKPOINT_RESET=$value
    reset_at "$name reset $value not below soft" 160000
  done
  export CONTEXT_CHECKPOINT_RESET=abc
  reset_at "$name broken reset" 160000
  export CONTEXT_CHECKPOINT_SOFT=100000
  unset CONTEXT_CHECKPOINT_RESET
  reset_at "$name default reset above a lowered soft" 80000
  unset CONTEXT_CHECKPOINT_SOFT
  reset_at "$name window 200k reset boundary" 80000 200000

  echo "$name once per stage"
  fresh
  mid 250000
  told "$name stage 1 speaks" 1
  contains "$name tells the usage and the limit with separators" '250,000 tokens になり、1 段目 (200,000)'
  lacks "$name writes no percentage" '%'
  mid 250000
  silent "$name stage 1 speaks once"
  mid 170000
  mid 250000
  silent "$name between reset and soft nothing is re-armed"
  mid 300000
  told "$name stage 2 speaks" 2
  contains "$name stage 2 names its own limit" '2 段目 (280,000)'
  mid 300000
  silent "$name stage 2 speaks once"
  SID=s2
  mid 250000
  told "$name another session is independent" 1
  SID=s1
  fresh
  mid 300000
  told "$name going straight to stage 2 speaks" 2
  mid 250000
  silent "$name stage 1 is used up by stage 2"
  fresh
  SID='a/../b c'
  mid 250000
  told "$name a session id with unsafe characters works" 1
  [ -e "$CONTEXT_CHECKPOINT_STATE_DIR/context-checkpoint-a____b_c-mid-1" ] && ok "$name the stamp name is sanitized" \
    || bad "$name stamp: $(ls "$CONTEXT_CHECKPOINT_STATE_DIR")"
  SID=s1

  echo "$name subagent"
  fresh
  mid 300000 '"agent_id":"a1"'
  silent "$name subagent is silent"
  stamps "$name subagent leaves no stamp" 0
  mid 300000
  told "$name the main session still hears it" 2
  mid 1000 '"agent_id":"a1"'
  stamps "$name a small subagent does not clear stamps" 2
  mid 300000
  silent "$name the main session is not told again"

  echo "$name run by Grok"
  fresh
  mid 300000 '"hookEventName":"pre_tool_use"'
  silent "$name Grok midway is silent"
  stamps "$name Grok midway leaves no stamp" 0

  echo "$name unreadable input"
  fresh
  at 300000
  for raw in '' 'not json' null '[]' 7 '{}' \
    "{\"hook_event_name\":\"PreToolUse\",\"transcript_path\":\"$LOG\"}" \
    "{\"hook_event_name\":\"PreToolUse\",\"transcript_path\":\"$LOG\",\"session_id\":\"\"}" \
    '{"hook_event_name":"PreToolUse","session_id":"s1"}' \
    '{"hook_event_name":"PreToolUse","session_id":"s1","transcript_path":"/no/such/file"}' \
    "{\"hook_event_name\":\"PreToolUse\",\"session_id\":\"s1\",\"transcript_path\":\"$TMP\"}"; do
    send "$HOOK" "$raw"
    silent "$name input [${raw:0:24}] (${#raw} chars)"
  done
  : >"$LOG"
  fire PreToolUse
  silent "$name empty transcript"
  filler_line 100 >"$LOG"
  fire PreToolUse
  silent "$name transcript without usage"
  mid 300000 '"hook_event_name":"PostToolUse"'
  silent "$name unknown event"
  stamps "$name none of these leaves a stamp" 0
  for dir in "$TMP/no-such-dir" "$LOG"; do
    export CONTEXT_CHECKPOINT_STATE_DIR="$dir"
    mid 250000
    silent "$name state dir ${dir##*/} cannot be used: stage 1"
    mid 300000
    silent "$name state dir ${dir##*/} cannot be used: stage 2"
  done
  unset CONTEXT_CHECKPOINT_STATE_DIR
  SID="os-$name"
  mid 250000
  told "$name falls back to the OS temp folder" 1
  [ -e "$TMPDIR/context-checkpoint-os-$name-mid-1" ] && ok "$name the stamp is in the OS temp folder" || bad "$name OS temp: $(ls "$TMPDIR")"
  SID=s1

  echo "$name transcript tail"
  fresh
  { at 300000; cat "$LOG"; filler_line 1500000; } >"$TMP/big"
  cp "$TMP/big" "$LOG"
  fire PreToolUse
  told "$name usage behind a 1.5 MB line is found" 2
  fresh
  { filler_line 2000000; at 41500; cat "$LOG"; } >"$TMP/big"
  cp "$TMP/big" "$LOG"
  fire PreToolUse
  silent "$name a big file with small usage is silent"
  at 900000; cp "$LOG" "$TMP/peak"
  at 30000; cat "$TMP/peak" "$LOG" >"$TMP/big"
  cp "$TMP/big" "$LOG"
  fire PreToolUse
  silent "$name the latest usage counts, not the peak"

  echo "$name profiles"
  for profile in minimal standard strict other unset; do
    if [ "$profile" = unset ]; then unset HOOK_PROFILE; else export HOOK_PROFILE=$profile; fi
    want=1
    [ "$profile" = minimal ] && want=0
    if [ "$name" = Codex ] && [ "$profile" != strict ]; then want=0; fi
    fresh
    mid 250000
    says_stage "$name HOOK_PROFILE $profile -> stage $want" "$want"
  done
  unset HOOK_PROFILE
done

HOOK="$CLAUDE_HOOK"
echo "Claude usage lines"
read_case() {
  fresh
  fire PreToolUse
  says_stage "$1" "$2"
}
for line in '210000 0 0' '0 210000 0' '0 0 210000' '70000 70000 70000'; do
  read -r a b c <<<"$line"
  usage_line "$a" "$b" "$c" >"$LOG"
  read_case "input, cache read and cache creation add up: $line" 1
done
{ usage_line 0 250000 0; usage_line 0 900000 0 ',"isSidechain":true'; } >"$LOG"
read_case "a sidechain line is skipped" 1
{ usage_line 0 250000 0; usage_line 0 900000 0 | sed 's/"model":"m"/"model":"<synthetic>"/'; } >"$LOG"
read_case "a synthetic line is skipped" 1
{ usage_line 0 250000 0; usage_line 0 0 0; } >"$LOG"
read_case "a line that adds up to 0 is skipped" 1
{ usage_line 0 250000 0; usage_line 0 900000 0 | sed 's/"type":"assistant"/"type":"progress"/'; } >"$LOG"
read_case "a line of another type is skipped" 1
{ usage_line 0 250000 0; printf '{"type":"assistant","mess'; } >"$LOG"
read_case "a half-written line is skipped" 1

m() { printf '{"type":"%s","input_tokens":0,"cache_read_input_tokens":%s,"cache_creation_input_tokens":0}' "$1" "$2"; }
usage_line_iters 400000 "[$(m message 250000),$(m message 150000)]" >"$LOG"
read_case "iterations: the last message counts, not the sum or the first" 0
usage_line_iters 100000 "[$(m message 100000),$(m message 210000)]" >"$LOG"
read_case "iterations: the last message over the limit speaks" 1
usage_line_iters 100000 "[$(m message 150000),$(m advisor_message 300000)]" >"$LOG"
read_case "iterations: another type at the tail is ignored" 0
usage_line_iters 250000 '[]' >"$LOG"
read_case "iterations: empty falls back to the top level" 1
usage_line_iters 250000 "[$(m advisor_message 100000),null]" >"$LOG"
read_case "iterations: no message falls back to the top level" 1

echo "Claude end of turn"
fresh
mid 250000
end 250000
stopped "the end stops after the midway notice" 1
end 250000
silent "stage 1 stops once"
end 300000
stopped "stage 2 stops" 2
contains "the stop names the usage and the limit" '300,000 tokens になり、2 段目 (280,000)'
lacks "the stop writes no percentage" '%'
end 300000
silent "stage 2 stops once"
end 1000
stamps "falling below reset clears all stamps" 0
end 250000
stopped "the end stops again after a reset" 1

fresh
end 250000
stopped "the end stops without a midway notice" 1
mid 250000
silent "a stop at stage 1 uses up the stage 1 notice"
mid 300000
told "a stop at stage 1 leaves the stage 2 notice" 2
fresh
end 300000
stopped "the end goes straight to stage 2" 2
end 250000
silent "stage 1 stop is used up by stage 2"
mid 250000
silent "a stop at stage 2 uses up the stage 1 notice"
fresh
end 300000
mid 300000
silent "a stop at stage 2 uses up the stage 2 notice"
fresh
mid 300000
end 250000
stopped "a stage 2 notice does not use up the stage 1 stop" 1
fresh
end 300000 '"agent_id":"a1"'
silent "a subagent end is silent"
stamps "a subagent end leaves no stamp" 0

echo "Claude continued turn"
fresh
end 250000 '"stop_hook_active":true'
silent "a continued turn is not stopped"
stamps "a continued turn leaves no stamp" 0
end 250000 '"stop_hook_active":false'
stopped "crossed while another hook continued the turn: the next end stops" 1
end 300000 '"stop_hook_active":true'
silent "stage 2 crossed while stage 1 continued the turn is not stopped there"
end 300000 '"stop_hook_active":false'
stopped "stage 2 is stopped at the next end" 2

echo "Claude background tasks"
fresh
end 250000 '"background_tasks":[{"id":"b1"}]'
silent "stage 1 waits for background tasks"
stamps "waiting leaves no stamp" 0
end 250000 '"background_tasks":[]'
stopped "stage 1 stops once they are gone" 1
end 300000 '"background_tasks":[{"id":"b1"}]'
stopped "stage 2 stops with background tasks" 2
fresh
end 250000 '"background_tasks":"b1"'
stopped "background_tasks that is not a list is ignored" 1

echo "Claude end run by Grok"
fresh
end 300000 '"hookEventName":"stop"'
silent "Grok end is silent"
stamps "Grok end leaves no stamp" 0

echo "Claude messages"
fresh
end 250000
contains "lane: stop-check red comes first" '1. 同時に stop-check も止めているなら、その赤を先に直す'
contains "lane: stop-check not at end" 'この続きの終わりでは stop-check は走らない'
contains "lane: no tracked edits except fixes" '検査の直しのほかは、git に入るファイルの中身を変えない'
contains "lane: the check command" '`bash scripts/check.sh worktree`'
contains "lane: git touch or red triggers check" 'この続きで git に入るファイルを触ったか、stop-check が赤だったなら、'
contains "lane: no OK until green" '緑になるまで「区切り OK」を送らない'
contains "lane: red without OK" '直せなければ、送らずに赤と報告する'
contains "lane: green is confirmed before the OK" '緑だったと確かめる。それから PM に「区切り OK」'
contains "lane: working if background left" '背景の作業が残っていれば、代わりに「作業中」と送る'
contains "lane: no duplicate OK" 'この区切りでもう送っていれば送らない'
contains "lane: ask human clear if no PM" 'PM がいなければ、人間に `/clear` を頼む'
contains "lane: commit by project rules" 'プロジェクトの決まりに従って commit する'
contains "lane: notes" 'tasks/<id>-notes.md'
contains "lane: roles stay" '役割や承認は変わらない'
before="${OUT%%3. 残っている変更*}"
if [ "$before" != "$OUT" ] && [[ "$before" == *'check.sh worktree'* ]]; then ok "lane: the check comes before the commit"; else bad "lane order: $(seen)"; fi
fresh
CLAUDE_PROJECT_DIR="$MAIN"
end 250000
stopped "main checkout stops" 1
contains "main: stop-check red comes first" '1. 同時に stop-check も止めているなら、その赤を先に直す'
contains "main: stop-check not at end" 'この続きの終わりでは stop-check は走らない'
contains "main: no tracked edits except fixes" '検査の直しのほかは、git に入るファイルの中身を変えない'
contains "main: the check command" '`bash scripts/check.sh worktree`'
contains "main: git touch or red triggers check" 'この続きで git に入るファイルを触ったか、stop-check が赤だったなら、'
contains "main: no clear until green" '緑になるまで `/clear` を頼まない'
contains "main: red without asking clear" '直せなければ、頼まずに赤と報告する'
contains "main: commit by project rules" 'プロジェクトの決まりに従って commit する'
contains "main: handover without notes" '無ければ会話に'
contains "main: ends by asking for clear" '人間に `/clear` を頼んで終える'
lacks "main: nothing about the OK message" '区切り OK'
for dir in "$NO_GIT" "$TMP/no-such-project" ''; do
  fresh
  CLAUDE_PROJECT_DIR="$dir"
  end 300000
  silent "no .git in [${dir##*/}]: the end is silent"
  stamps "no .git in [${dir##*/}]: no stamp" 0
  mid 300000
  told "no .git in [${dir##*/}]: the midway notice still speaks" 2
done
unset CLAUDE_PROJECT_DIR
fresh
end 300000
silent "no CLAUDE_PROJECT_DIR: the end is silent"
mid 250000
told "no CLAUDE_PROJECT_DIR: the midway notice still speaks" 1
contains "midway: work goes on" '作業は止めなくてよい'
fresh
CLAUDE_PROJECT_DIR="$LANE"
mid 250000
told "lane midway speaks" 1
contains "midway: slice boundary" '今のスライスを終えた所で区切る'
contains "midway: no new slice" '新しいスライスは始めず'
contains "midway: roles unchanged" '役割や承認は変わらない'

HOOK="$CODEX_HOOK"
export HOOK_PROFILE=strict
echo "Codex only"
fresh
mid 250000
told "Codex speaks without CLAUDE_PROJECT_DIR" 1
contains "Codex asks for the notes" '今のスライスで区切り、記録の「再開メモ」に続きを書く'
fresh
end 300000
silent "Codex never answers Stop"
stamps "Codex Stop leaves no stamp" 0
fresh
codex_line 150000 140000 >"$LOG"
fire PreToolUse
silent "Codex does not add cached tokens"
{ codex_line 250000; printf '{"type":"event_msg","payload":{"type":"token_count","info":null}}\n'; } >"$LOG"
fire PreToolUse
told "Codex skips info null" 1
fresh
{ codex_line 250000; codex_line 900000 | sed 's/"token_count"/"other"/'; codex_line 900000 | sed 's/"event_msg"/"response_item"/'; } >"$LOG"
fire PreToolUse
told "Codex skips lines of other types" 1
fresh
{ codex_line 900000 0 200000; codex_line 150000 0 1000000; } >"$LOG"
fire PreToolUse
silent "Codex takes the window from the same line"

echo
printf 'context-checkpoint: %d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
