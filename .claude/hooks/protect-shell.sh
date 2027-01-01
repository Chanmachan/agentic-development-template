#!/usr/bin/env bash
set -euo pipefail

DIR="$(dirname "${BASH_SOURCE[0]}")"
source "$DIR/lib/profile.sh"
hook_profile_skip protect-shell
LIB_DIR="$DIR/../../scripts/lib"

block() {
  echo "BLOCKED: $1" >&2
  exit 2
}

set +e
source "$LIB_DIR/protected.sh" 2>/dev/null && source "$LIB_DIR/shell-scan.sh" 2>/dev/null
LIB_RC=$?
set -e
if [ "$LIB_RC" -ne 0 ] || ! declare -F is_protected_path shell_segments scan_secret_ref scan_guarded_write >/dev/null 2>&1; then
  block "failed to load the shared shell-scanning libs ($LIB_DIR); failing closed."
fi

command -v jq >/dev/null 2>&1 || block "jq is required to inspect the shell command; failing closed."

INPUT="$(cat)"
COMMAND="$(printf '%s' "$INPUT" | jq -er '
  .tool_input.command | if . == null then "" elif type == "string" then . else error("not a string") end
' 2>/dev/null)" || block "could not read the shell command from the hook input; failing closed."
[ -n "$COMMAND" ] || exit 0

shell_segments "$COMMAND" >/dev/null 2>&1 || block "could not parse the shell command (does awk run?); failing closed."

scan() {
  local rc=0
  HIT="$("$1" "$COMMAND" 2>/dev/null)" || rc=$?
  [ "$rc" -le 1 ] || block "could not decide whether the shell command touches a guarded file ($1 returned $rc); failing closed."
  return "$rc"
}

real_dir() {
  local file="${BASH_SOURCE[0]}" target
  while [ -L "$file" ]; do
    target="$(readlink "$file")" || return 1
    case "$target" in
      /*) file="$target" ;;
      *) file="$(dirname "$file")/$target" ;;
    esac
  done
  (CDPATH='' cd "$(dirname "$file")" && pwd -P)
}

can_ask() {
  local place
  [ "${GUARD_ASK:-}" != never ] || return 1
  place="$(real_dir)" || return 1
  case "$place/" in */.codex/*) return 1 ;; esac
  printf '%s' "$INPUT" | jq -e '
    .tool_name == "Bash"
    and (.tool_use_id | type == "string" and startswith("toolu_"))
    and (.transcript_path | type == "string" and contains("/.claude/projects/"))
  ' >/dev/null 2>&1
}

if scan scan_secret_ref; then
  block "the command names a secret file ($HIT). Writing the name is enough to be stopped, even inside text. If you need what is in the file, ask a human."
fi

if scan scan_guarded_write; then
  can_ask || block "the command writes to a protected file ($HIT). Propose the change to a human instead of applying it."
  jq -n --arg path "$HIT" '{hookSpecificOutput: {
    hookEventName: "PreToolUse",
    permissionDecision: "ask",
    permissionDecisionReason: ("The command writes to a protected file (" + $path + "). Allow it only to apply a diff that a human has approved.")
  }}' || block "could not ask a human about a write to a protected file ($HIT); failing closed."
fi

exit 0
