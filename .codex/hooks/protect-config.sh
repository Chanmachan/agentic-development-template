#!/usr/bin/env bash
set -euo pipefail

DIR="$(dirname "${BASH_SOURCE[0]}")"
source "$DIR/lib/profile.sh"
hook_profile_skip protect-config
LIB="$DIR/../../scripts/lib/protected.sh"

# Fail CLOSED (not open) if the shared classification lib can't be loaded: a
# missing/broken lib means we can no longer tell protected paths from ordinary
# ones, and this hook's whole job is refusing edits — silently allowing
# everything through would defeat it. exit 2 is Claude Code's blocking signal
# (exit 1 here would be treated as non-blocking and the edit would proceed).
#
# `set +e`/`set -e` bracket the source call because bash treats "file not
# found" in a special builtin like `source` as a fatal shell error that
# exits immediately under `set -e` even inside an `if !`/`||` guard (a
# long-standing bash quirk, reproducible on the bash 3.2 shipped with macOS) —
# so the failure has to be caught with errexit off, not with a conditional.
set +e
source "$LIB" 2>/dev/null
LIB_RC=$?
set -e
if [ "$LIB_RC" -ne 0 ] || ! declare -F is_protected_path >/dev/null 2>&1; then
  echo "BLOCKED: failed to load shared protected-path lib ($LIB); failing closed." >&2
  exit 2
fi

# Block edits to lint/type/format/build configs, secrets, lockfiles, and version
# pins. Judged input: file_path / path / notebook_path, plus every Add / Update /
# Delete / Move to path of a patch. A Bash command that calls apply_patch is
# blocked even when every path in its patch is allowed.
# Intent: "Fix the code, not the config." — never silence errors by loosening
# config; never edit machine-managed files.
#
# Classification is delegated to is_protected_path() (scripts/lib/protected.sh),
# the shared source of truth also used by the other two harnesses. It evaluates:
#   1. secret files (is_secret_path: .env / .env.<env> except .env.example,
#      keys, credentials; case-insensitive, normalized) → block, even with a
#      suffix from 2
#   2. *.example / *.sample / *.template suffix → allow (industry-standard
#      template files, e.g. tsconfig.json.example)
#   3. PROTECTED_PATTERNS substring (case-insensitive) → block (configs,
#      lockfiles, version pins)
#   4. otherwise → allow

INPUT="$(cat)"

case "$INPUT" in
  *apply_patch* | *applypatch* | *codex-run-as-apply-patch* | *'*** Begin Patch'*) MENTIONS_PATCH=1 ;;
  *) MENTIONS_PATCH=0 ;;
esac

BASH_TOOL_RE='"tool_name"[[:space:]]*:[[:space:]]*"Bash"'
PATH_KEY_RE='"(file_path|path|notebook_path)"'
if [ "$MENTIONS_PATCH" -eq 0 ] && [[ "$INPUT" =~ $BASH_TOOL_RE ]] && ! [[ "$INPUT" =~ $PATH_KEY_RE ]]; then
  exit 0
fi

if ! command -v jq >/dev/null 2>&1; then
  echo "BLOCKED: jq is required to inspect the edit target; failing closed." >&2
  exit 2
fi

if ! TOOL_NAME="$(printf '%s' "$INPUT" | jq -r '.tool_name // empty' 2>/dev/null)"; then
  TOOL_NAME=""
  if [[ "$INPUT" =~ $BASH_TOOL_RE ]]; then TOOL_NAME="Bash"; fi
fi
FILE_PATHS="$(printf '%s' "$INPUT" | jq -r '
  .tool_input | (.file_path, .path, .notebook_path) | select(. != null)
' 2>/dev/null)" || FILE_PATHS=""
CWD="$(printf '%s' "$INPUT" | jq -r '.cwd | strings' 2>/dev/null)" || CWD=""
PATCH_PATHS="$(printf '%s' "$INPUT" | jq -r '
  def patch_ops($tool):
    reduce split("\n")[] as $raw ({update: false, ops: []};
      (if $tool == "apply_patch" and .update then $raw else ($raw | sub("^\\s+"; "")) end | sub("\\s+$"; "")) as $line
      | ($line | capture("^\\*\\*\\* (?<op>Add File|Delete File|Update File): (?<path>.+)$") // null) as $header
      | if $header then .update = ($header.op == "Update File") | .ops += [$header]
        elif .update and ($line | startswith("*** Move to: ")) then .ops += [{op: "Move to", path: $line[13:]}]
        else . end
    ) | .ops;
  .tool_name as $tool
  | .tool_input.command
  | strings
  | select($tool == "apply_patch" or ($tool == "Bash" and contains("*** Begin Patch")))
  | patch_ops($tool)[].path
  | if any(explode[]; . < 32 or (. >= 127 and . < 160)) then "\t" else . end
' 2>/dev/null)" || PATCH_PATHS=""

case "$PATCH_PATHS" in
  *$'\t'*)
    echo "BLOCKED: a file path in the patch contains a control character (tab, CR, etc.); failing closed." >&2
    exit 2
    ;;
esac

if [ "$TOOL_NAME" = "apply_patch" ] && [ -z "$PATCH_PATHS" ]; then
  echo "BLOCKED: could not find any file path in the apply_patch input; failing closed." >&2
  exit 2
fi

NL=$'\n'
REMAINING="$FILE_PATHS$NL$PATCH_PATHS$NL"
while [ -n "$REMAINING" ]; do
  FILE_PATH="${REMAINING%%"$NL"*}"
  REMAINING="${REMAINING#*"$NL"}"
  [ -z "$FILE_PATH" ] && continue
  RESOLVED="$FILE_PATH"
  case "$FILE_PATH" in
    /*) ;;
    *) [ -z "$CWD" ] || RESOLVED="$CWD/$FILE_PATH" ;;
  esac
  if is_protected_path "$RESOLVED"; then
    echo "BLOCKED: $FILE_PATH is a protected config/secret file. Fix the code, not the config." >&2
    exit 2
  fi
done

is_shell_patch_call() {
  local command="$1"
  local quotes=$'[\\"\']*'
  local dir_prefix='([^[:space:];&|()<>=]*/)?'
  local assignment=$'[[:alpha:]_][[:alnum:]_]*=("[^"]*"|\'[^\']*\'|[^[:space:];&|"\'])*'
  local launcher="$quotes$dir_prefix(env|command|exec|nohup|time|sudo)([[:space:]]+-[^[:space:]]*)*"
  local keyword='then|do|else|elif|if|while|until'
  local command_start="(^|[;&|(){\`!$NL])[[:space:]]*(($keyword|$assignment|$launcher)[[:space:]]+)*"
  local codex_call=$'codex[\\"\'[:space:]]+--codex-run-as-apply-patch'
  local shell_patch_re="$command_start$quotes$dir_prefix$quotes(apply_patch|applypatch|$codex_call)$quotes([[:space:];&|()<>\`]|\$)"
  [[ "$command" =~ $shell_patch_re ]]
}

if [ "$TOOL_NAME" = "Bash" ] && [ "$MENTIONS_PATCH" -eq 1 ]; then
  if ! COMMAND="$(printf '%s' "$INPUT" | jq -er '.tool_input.command | strings' 2>/dev/null)"; then
    echo "BLOCKED: could not read the shell command of a Bash call that mentions apply_patch; failing closed." >&2
    exit 2
  fi
  if is_shell_patch_call "$COMMAND"; then
    echo "BLOCKED: apply_patch was run through the shell. Use the apply_patch tool directly so its target paths can be checked." >&2
    exit 2
  fi
fi

exit 0
