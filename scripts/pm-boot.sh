#!/usr/bin/env bash
set -uo pipefail
unset CDPATH

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SYNC_TASKS="$SCRIPT_DIR/sync-tasks.sh"
CTX_NOW="$SCRIPT_DIR/ctx-now.mjs"

ROOT="$(git rev-parse --show-toplevel 2>/dev/null)" || {
  printf '%s\n' 'pm-boot: cannot read: git rev-parse failed (not in a git repository?)'
  exit 0
}

printf 'pm-boot: %s\n\n' "$ROOT"

JQ_DEFS='def sanitize: if type == "string" then gsub("[[:cntrl:]\u2028\u2029\u202a-\u202e\u2066-\u2069]+"; " ") else . end; def ident: if type == "string" and length > 0 then sanitize else "-" end; def num: if type == "number" then tostring elif type == "string" and length > 0 then sanitize else "-" end; def free_text: if type != "string" or length == 0 then "-" else (sanitize | if length > 200 then .[0:200] + "..." else . end) end;'

JQ_FOCUS="${JQ_DEFS}"'
"on: " + (.topic | free_text) + " (since " + (.since | ident) + ")",
(if (.tasks | type) == "array" and (.tasks | length) > 0 then
  "tasks: " + ([.tasks[] | if type == "string" then ident else "-" end] | join(", "))
else "tasks: -" end),
(if (.workers | type) == "array" and (.workers | length) > 0 then
  "workers: " + ([.workers[]
    | if type == "object" then
        "no=\(.no | num) session=\(.session | ident)"
      else "unreadable entry" end] | join(", "))
else "workers: -" end)
'

JQ_LANES="${JQ_DEFS}"'
def workers_block:
  if (has("workers") | not) then ["workers: missing"]
  elif (.workers | type) != "array" then ["workers: unreadable"]
  else
    ["workers: \(.workers | length)"] +
    (.workers | map(
      if type == "object" then
        "- no=\(.no | num) session=\(.session | ident) task=\(.task | ident) worktree=\(.worktree | ident) phase=\(.phase | free_text)"
      else "- unreadable entry" end))
  end;
def slot_line($k; $v):
  if $v == null then "- \($k | ident): free"
  elif ($v | type) == "string" and ($v | length) > 0 then "- \($k | ident): held by \($v | ident)"
  else "- \($k | ident): unreadable entry"
  end;
def slots_block:
  if (has("slots") | not) then ["slots: missing"]
  elif (.slots | type) != "object" then ["slots: unreadable"]
  else
    ["slots: \(.slots | keys | length)"] +
    (.slots | to_entries | map(slot_line(.key; .value)))
  end;
def queue_line($k; $v):
  if ($v | type) != "array" then "- \($k | ident): unreadable entry"
  elif ($v | length) == 0 then "- \($k | ident): empty"
  elif ($v | all(type == "string")) then "- \($k | ident): \($v | map(ident) | join(", "))"
  else "- \($k | ident): unreadable entry"
  end;
def queues_block:
  if (has("queues") | not) then ["queues: missing"]
  elif (.queues | type) != "object" then ["queues: unreadable"]
  else
    ["queues: \(.queues | keys | length)"] +
    (.queues | to_entries | map(queue_line(.key; .value)))
  end;
if type != "object" then error("shape") else workers_block + slots_block + queues_block end | .[]
'

JQ_INFLIGHT_LINES="${JQ_DEFS}"'
select(length > 0) | fromjson | "- [\(.status | ident)] \(.id | ident) parent=\(.parent | ident) branch=\(.branch | ident) pr=\(.pr | num) updated=\(.updated | ident) note=\(.note | free_text)"
'

JQ_PRS="${JQ_DEFS}"'
.[] |
if type != "object" then error("bad") else
  "- #\(.number | num) \(.headRefName | ident) by \((if (.author | type) == "object" then .author.login else null end) | ident) review=\(.reviewDecision | ident) mergeable=\(.mergeable | ident)" +
  (if .isDraft == true then " draft" else "" end)
end
'

jq_available() {
  command -v jq >/dev/null 2>&1
}

rel_cannot_be_reached() {
  local rel="$1"
  local cur="$ROOT"
  local rest="$rel"
  while [ -n "$rest" ]; do
    local part="${rest%%/*}"
    if [ "$rest" = "$part" ]; then
      rest=""
    else
      rest="${rest#*/}"
    fi
    cur="$cur/$part"
    if [ -L "$cur" ] && [ ! -e "$cur" ]; then
      return 0
    fi
    if [ -e "$cur" ]; then
      if [ -d "$cur" ] && [ -n "$rest" ] && [ ! -x "$cur" ]; then
        return 0
      fi
    else
      return 1
    fi
  done
  return 1
}

path_absent_message() {
  local rel="$1"
  local missing_extra="${2:-}"
  if rel_cannot_be_reached "$rel"; then
    printf 'unreadable: %s cannot be reached\n' "$rel"
    return 0
  fi
  if [ -n "$missing_extra" ]; then
    printf 'missing: %s (%s)\n' "$rel" "$missing_extra"
  else
    printf 'missing: %s\n' "$rel"
  fi
}

json_file_status() {
  local rel="$1"
  local missing_extra="${2:-}"
  local path="$ROOT/$rel"
  if [ ! -e "$path" ]; then
    path_absent_message "$rel" "$missing_extra"
    return 1
  fi
  if [ ! -f "$path" ] || [ ! -r "$path" ]; then
    printf 'unreadable: %s is not a readable file\n' "$rel"
    return 1
  fi
  if ! jq_available; then
    printf 'unreadable: jq not found\n'
    return 1
  fi
  local len rc
  len="$(jq -s 'length' "$path" 2>/dev/null)" || rc=$?
  rc="${rc:-0}"
  if [ "$rc" -ne 0 ] || [ "$len" != "1" ]; then
    printf 'unreadable: %s is not a single JSON value\n' "$rel"
    return 1
  fi
  return 0
}

print_focus() {
  local rel="tasks/reference/focus/focus.json"
  printf '%s\n' '## focus'
  if ! json_file_status "$rel" 'focus mode is off'; then
    printf '\n'
    return 0
  fi
  local path="$ROOT/$rel"
  local on_type
  on_type="$(jq -r '.on | type' "$path" 2>/dev/null)" || on_type="null"
  if [ "$on_type" != "boolean" ]; then
    printf 'unreadable: %s has an unexpected shape\n\n' "$rel"
    return 0
  fi
  local on_val
  on_val="$(jq -r '.on' "$path" 2>/dev/null)"
  if [ "$on_val" = "false" ]; then
    printf 'off\n\n'
    return 0
  fi
  local focus_out focus_rc
  focus_out="$(jq -r "$JQ_FOCUS" "$path" 2>/dev/null)" || focus_rc=$?
  focus_rc="${focus_rc:-0}"
  if [ "$focus_rc" -ne 0 ]; then
    printf 'unreadable: %s has an unexpected shape\n\n' "$rel"
    return 0
  fi
  printf '%s\n' "$focus_out"
  printf '\n'
}

print_lanes() {
  local rel="tasks/reference/lanes.json"
  printf '%s\n' '## lanes'
  if ! json_file_status "$rel"; then
    printf '\n'
    return 0
  fi
  local path="$ROOT/$rel"
  local lanes_out lanes_rc
  lanes_out="$(jq -r "$JQ_LANES" "$path" 2>/dev/null)" || lanes_rc=$?
  lanes_rc="${lanes_rc:-0}"
  if [ "$lanes_rc" -ne 0 ]; then
    printf 'unreadable: %s has an unexpected shape\n\n' "$rel"
    return 0
  fi
  printf '%s\n' "$lanes_out"
  printf '\n'
}

print_inflight() {
  local rel="tasks/tasks.jsonl"
  printf '%s\n' '## in-flight'
  local path="$ROOT/$rel"
  if [ ! -e "$path" ]; then
    path_absent_message "$rel" 'in a new worktree, run: bash scripts/sync-local-docs.sh'
    printf '\n'
    return 0
  fi
  if [ ! -f "$path" ] || [ ! -r "$path" ]; then
    printf 'unreadable: %s is not a readable file\n\n' "$rel"
    return 0
  fi
  if ! jq_available; then
    printf 'unreadable: jq not found\n\n'
    return 0
  fi
  local registry_dir registry_path
  registry_dir="$(cd "$ROOT" && cd "$(git rev-parse --git-common-dir)/.." && pwd)"
  registry_path="$registry_dir/tasks/tasks.jsonl"
  if ! [ "$path" -ef "$registry_path" ]; then
    printf 'unreadable: tasks/tasks.jsonl is not the registry that sync-tasks.sh reads\n\n'
    return 0
  fi
  local inflight_rc inflight_out
  inflight_out="$(cd "$ROOT" && bash "$SYNC_TASKS" inflight 2>/dev/null)"
  inflight_rc=$?
  if [ "$inflight_rc" -ne 0 ]; then
    printf 'unreadable: sync-tasks.sh inflight failed (rc=%s)\n\n' "$inflight_rc"
    return 0
  fi
  local count inflight_body body_rc
  count="$(printf '%s\n' "$inflight_out" | jq -s 'length' 2>/dev/null)" || body_rc=$?
  body_rc="${body_rc:-0}"
  inflight_body="$(printf '%s\n' "$inflight_out" | jq -R -r "$JQ_INFLIGHT_LINES" 2>/dev/null)" || body_rc=$?
  body_rc="${body_rc:-0}"
  if [ "$body_rc" -ne 0 ] || [ -z "${count:-}" ]; then
    printf 'unreadable: sync-tasks.sh inflight returned unexpected output\n\n'
    return 0
  fi
  if [ "$count" -eq 0 ]; then
    printf '0 in flight\n'
  else
    printf '%s in flight\n' "$count"
    printf '%s\n' "$inflight_body"
  fi
  local lint_rc
  lint_rc=0
  (cd "$ROOT" && bash "$SYNC_TASKS" lint >/dev/null 2>&1) || lint_rc=$?
  if [ "$lint_rc" -ne 0 ]; then
    printf 'registry lint failed: run bash scripts/sync-tasks.sh lint\n'
  fi
  printf '\n'
}

print_prs() {
  printf '%s\n' '## open PRs'
  if ! command -v gh >/dev/null 2>&1; then
    printf 'unreadable: gh not found\n\n'
    return 0
  fi
  if ! jq_available; then
    printf 'unreadable: jq not found\n\n'
    return 0
  fi
  local gh_rc gh_out
  gh_out="$(GH_PROMPT_DISABLED=1 gh pr list --state open --limit 100 --json number,author,isDraft,reviewDecision,mergeable,headRefName </dev/null 2>/dev/null)"
  gh_rc=$?
  if [ "$gh_rc" -ne 0 ]; then
    printf 'unreadable: gh pr list failed (rc=%s)\n\n' "$gh_rc"
    return 0
  fi
  local top
  top="$(printf '%s' "$gh_out" | jq -r 'type' 2>/dev/null)" || top=""
  if [ "$top" != "array" ]; then
    printf 'unreadable: gh pr list returned unexpected output\n\n'
    return 0
  fi
  local pr_body pr_rc
  pr_body="$(printf '%s' "$gh_out" | jq -r "$JQ_PRS" 2>/dev/null)" || pr_rc=$?
  pr_rc="${pr_rc:-0}"
  if [ "$pr_rc" -ne 0 ]; then
    printf 'unreadable: gh pr list returned unexpected output\n\n'
    return 0
  fi
  local n
  n="$(printf '%s' "$gh_out" | jq -r 'length' 2>/dev/null)" || n=0
  if [ "$n" -eq 100 ]; then
    printf '100 open (limit reached; there may be more)\n'
  else
    printf '%s open\n' "$n"
  fi
  if [ -n "$pr_body" ]; then
    printf '%s\n' "$pr_body"
  fi
  printf '\n'
}

print_live_sessions() {
  printf '%s\n' '## live sessions'
  if ! command -v node >/dev/null 2>&1; then
    printf 'unreadable: node not found\n\n'
    return 0
  fi
  local ctx_rc ctx_out
  ctx_out="$(node "$CTX_NOW" 2>/dev/null)"
  ctx_rc=$?
  if [ "$ctx_rc" -ne 0 ] || [ -z "$ctx_out" ]; then
    printf 'unreadable: ctx-now.mjs failed (rc=%s)\n\n' "$ctx_rc"
    return 0
  fi
  printf '%s\n\n' "$ctx_out"
}

print_focus
print_lanes
print_inflight
print_live_sessions
print_prs

exit 0
