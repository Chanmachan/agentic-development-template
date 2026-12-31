#!/usr/bin/env bash
set -euo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/lib/profile.sh"
hook_profile_skip stop-check

hook_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

# Prevent infinite loop when stop hook re-triggers itself
input="$(cat)"
if echo "$input" | jq -e '.stop_hook_active // false' >/dev/null 2>&1; then
  active="$(echo "$input" | jq -r '.stop_hook_active // false')"
  [ "$active" = "true" ] && exit 0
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
jq -n --arg reason "$reason" '{
  decision: "block",
  reason: $reason
}'
