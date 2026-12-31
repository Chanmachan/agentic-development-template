#!/usr/bin/env bash
# Cursor stop adapter: run `scripts/check.sh worktree` when the agent tries to
# finish; if anything fails, tell it to keep going.
#
# Same flow as .claude/hooks/stop-check.sh. Two contract differences vs Claude:
#   1. Output: Cursor's stop hook injects extra instructions via
#      {"followup_message": "..."} (Claude used {"decision":"block","reason":...}).
#   2. Loop guard: Cursor re-fires this hook after each injected followup, so we
#      guard with the input's `loop_count` (Claude used `stop_hook_active`).
#      At/over CURSOR_STOP_LOOP_LIMIT we stay silent so the agent can actually
#      stop, instead of looping forever on a gate it cannot satisfy.
#
# What gets checked is decided by scripts/check.sh, shared with the Claude/Codex
# hooks, lefthook and CI (ADR 0015); this file only shapes the result for Cursor.
set -euo pipefail

DIR="$(dirname "${BASH_SOURCE[0]}")"
hook_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "$DIR/lib/profile.sh"
hook_profile_skip stop-check
source "$DIR/lib/protected.sh"

input="$(cat)"
hook_debug stop "$input"

# Prevent infinite followup loops: once we have nudged the agent
# CURSOR_STOP_LOOP_LIMIT times, let it stop even if checks still fail.
LOOP_LIMIT="${CURSOR_STOP_LOOP_LIMIT:-2}"
# A non-numeric override (e.g. "abc") would otherwise reach the `-ge` integer
# comparison below and abort with "integer expression expected"; fall back to
# the default instead, mirroring how loop_count itself is validated.
[[ "$LOOP_LIMIT" =~ ^[0-9]+$ ]] || LOOP_LIMIT=2
# `|| loop_count=0` so a jq parse error (malformed stdin) reaches the numeric
# fallback below instead of aborting under `set -e`. The regex then guards
# against valid-but-non-numeric values (e.g. "abc", null) before the integer
# comparison, which would otherwise be a fatal arithmetic error.
loop_count="$(echo "$input" | jq -r '.loop_count // 0' 2>/dev/null)" || loop_count=0
[[ "$loop_count" =~ ^[0-9]+$ ]] || loop_count=0
if [ "$loop_count" -ge "$LOOP_LIMIT" ]; then
  exit 0
fi

top="$(git rev-parse --show-toplevel 2>/dev/null || true)"
[ -n "$top" ] || exit 0
cd "$top"

check=""
for candidate in "$top/scripts/check.sh" "$hook_root/scripts/check.sh"; do
  if [ -f "$candidate" ]; then
    check="$candidate"
    break
  fi
done

if [ -n "$check" ]; then
  output="$(bash "$check" worktree 2>&1)" && exit 0
else
  output="scripts/check.sh not found in $top or $hook_root, so nothing was checked."
fi

reason="Do not stop yet:"$'\n'"$output"$'\n\n'"lint/typecheck/test の設定を緩めたりテストを削除して通すのは禁止。コードを直すこと。直せない場合は原因を報告して停止してよい。"
jq -n --arg msg "$reason" '{ followup_message: $msg }'
