#!/usr/bin/env bash
# PreToolUse(Bash) guard: block a small set of git footguns that AGENTS.md
# already forbids in prose (AUD-9-08) but had no machine enforcement for:
#   (a) `git commit --no-verify` / `git commit -n` (skips lefthook), and the
#       settings that switch the hooks off (LEFTHOOK=0, core.hooksPath)
#   (b) direct `git commit` while on `main` (unless ALLOW_MAIN_COMMIT=1,
#       either in the hook's env or as an env-assignment prefix on the command)
#   (c) `git push` that force-updates or deletes `main`, uses --mirror, or
#       forces anything while `main` is checked out
#
# Detection is segment-based: scripts/lib/shell-scan.sh splits the command
# outside quotes and here-documents and finds the command position, and the
# rules read the words of that segment. A commit message that mentions a flag
# or a git command is one word, so it does not false-positive.
#
# Segments whose command position is `cd` move the directory the branch is read
# from, so `cd <worktree> && git commit ...` is judged against the branch that
# will actually receive the commit rather than the hook's own cwd. `git -C`
# does the same for its own segment only.
#
# Also blocks `gh pr …` bodies that carry a PR_BODY_FORBIDDEN pattern
# (see .claude/rules/git.md); scans the raw command string and body-file paths.
# Once everything passes, `gh pr create` goes through scripts/lib/verify-gate.sh
# (ADR 0017): it blocks a broken `--head` branch; otherwise, even if the gate
# itself fails, it only adds a message (exit 0 + JSON).
#
# Input it cannot judge (missing jq or shared lib, unparseable JSON, a failed
# scan) blocks with exit 2; an empty command passes. Outside a git repo the
# checks on the current branch are skipped.
set -euo pipefail

DIR="$(dirname "${BASH_SOURCE[0]}")"
source "$DIR/lib/profile.sh"
hook_profile_skip git-guard
LIB_DIR="$DIR/../../scripts/lib"

block() {
  echo "BLOCKED by git-guard: $1" >&2
  exit 2
}

set +e
source "$LIB_DIR/protected.sh" 2>/dev/null && source "$LIB_DIR/shell-scan.sh" 2>/dev/null
LIB_RC=$?
set -e
if [ "$LIB_RC" -ne 0 ] || ! declare -F shell_segments segment_words strip_command_prefix >/dev/null 2>&1; then
  block "failed to load the shared shell-scan lib ($LIB_DIR); failing closed."
fi
command -v jq >/dev/null 2>&1 || block "jq is required to inspect the command; failing closed."

input="$(cat)"
raw_command="$(jq -rn 'input | .tool_input.command // empty' <<< "$input" 2>/dev/null)" \
  || block "could not read the hook input as JSON; failing closed."
[ -z "$raw_command" ] && exit 0

PR_BODY_FORBIDDEN=(
  'Generated with [Claude Code]'
  'Generated with Claude Code'
  'Generated with Cursor'
  'claude.ai/code/session_'
)
gh_pr_trigger=0
gh_pr_dir="."
gh_pr_block_msg="BLOCKED by git-guard: PR body contains an agent tool signature / session URL (.claude/rules/git.md). Remove the footer; if you only need to mention it, paraphrase."

pr_body_has_signature() {
  local pat
  for pat in "${PR_BODY_FORBIDDEN[@]}"; do
    printf '%s' "$1" | grep -Fiq -- "$pat" && return 0
  done
  return 1
}

join_continued_lines() {
  printf '%s\n' "$1" | LC_ALL=C awk '
    NR > 1 { printf "%s", continued ? " " : "\n" }
    { continued = sub(/\\$/, ""); printf "%s", $0 }
    END { if (continued) printf "\\" }
  '
}

read_segment_words() {
  local out line
  WORDS=()
  out="$(segment_words "$1")" || block "could not read the words of the command; failing closed."
  while IFS= read -r line; do
    case "$line" in
      =*) WORDS+=("${line#=}") ;;
      *) OPENS="${line% *}"; CLOSES="${line#* }" ;;
    esac
  done <<< "$out"
}

GATE_DIRS=()
GATE_SIZES=()
GATE_WORDS=()
remember_pr_create() {
  GATE_DIRS+=("$branch_dir")
  GATE_SIZES+=("$((${#WORDS[@]} - 1))")
  GATE_WORDS+=("${WORDS[@]:1}")
}

words_trigger_gh_pr_body_check() {
  local i=1
  while :; do
    case "${WORDS[i]:-}" in
      -R|--repo) i=$((i + 2)) ;;
      -R?*|--repo=*) i=$((i + 1)) ;;
      *) break ;;
    esac
  done
  [ "${WORDS[i]:-}" = "pr" ] || return 1
  if [ "${WORDS[i+1]:-}" = "create" ]; then remember_pr_create; fi
  case "${WORDS[i+1]:-}" in
    create|edit|comment|review|merge) return 0 ;;
  esac
  return 1
}

strip_quotes_path() {
  local p="$1"
  p="${p#"${p%%[![:space:]]*}"}"
  p="${p%"${p##*[![:space:]]}"}"
  case "$p" in
    \"*\") p="${p#\"}"; p="${p%\"}" ;;
    \'*\') p="${p#\'}"; p="${p%\'}" ;;
  esac
  printf '%s' "$p"
}

read_body_file_at_branch_dir() {
  local raw="$1"
  local p content
  p="$(strip_quotes_path "$raw")"
  case "$p" in
    ''|'-'|'$'*|'~'*) return 1 ;;
  esac
  if [[ "$p" != /* ]]; then
    p="$gh_pr_dir/$p"
  fi
  [ -r "$p" ] || return 1
  content="$(cat "$p")"
  printf '%s' "$content"
}

collect_body_file_paths() { # $1=command
  local -a words
  local w next_bf=0 next_f=0
  read -ra words <<< "$(printf '%s' "$1" | tr '\n' ' ')"
  for w in "${words[@]}"; do
    case "$w" in
      --body-file) next_bf=1 ;;
      --body-file=*)
        printf '%s\n' "${w#--body-file=}"
        ;;
      -F) next_f=1 ;;
      -F=*)
        printf '%s\n' "${w#-F=}"
        ;;
      -F[^=]*)
        if [ "$w" != "-F-" ]; then
          local attached="${w#-F}"
          [ -n "$attached" ] && printf '%s\n' "$attached"
        fi
        ;;
      *)
        if [ "$next_bf" -eq 1 ]; then
          printf '%s\n' "$w"
          next_bf=0
        elif [ "$next_f" -eq 1 ]; then
          printf '%s\n' "$w"
          next_f=0
        fi
        ;;
    esac
  done
}

check_gh_pr_body_signatures() {
  local joined_command path content sub p
  joined_command="$(join_continued_lines "$raw_command")" || block "could not read the command of 'gh pr'; failing closed."
  if pr_body_has_signature "$joined_command"; then
    echo "$gh_pr_block_msg" >&2
    exit 2
  fi

  while IFS= read -r path; do
    [ -z "$path" ] && continue
    content="$(read_body_file_at_branch_dir "$path")" || continue
    if pr_body_has_signature "$content"; then
      echo "$gh_pr_block_msg" >&2
      exit 2
    fi
  done < <(collect_body_file_paths "$joined_command")

  while IFS= read -r sub; do
    [ -z "$sub" ] && continue
    p=""
    case "$sub" in
      '$(cat '*)
        p="${sub#\$(cat }"
        p="${p%)}"
        ;;
      *)
        sub_redir_prefix='$(< '
        if [ "${sub#"$sub_redir_prefix"}" != "$sub" ]; then
          p="${sub#"$sub_redir_prefix"}"
          p="${p%)}"
        fi
        ;;
    esac
    [ -z "$p" ] && continue
    content="$(read_body_file_at_branch_dir "$p")" || continue
    if pr_body_has_signature "$content"; then
      echo "$gh_pr_block_msg" >&2
      exit 2
    fi
  done < <(printf '%s' "$joined_command" | grep -oE '\$\(cat[[:space:]]+[^)]+\)|\$\(<[[:space:]]+[^)]+\)' || true)
}

ask_verify_gate() {
  local reason rc=0
  {
    reason="$(bash "$LIB_DIR/verify-gate.sh" "$@" 2>&1 >&3 3>&- </dev/null)" || rc=$?
  } 3>&1
  if [ "$rc" -eq 2 ]; then printf '%s' "$reason"; fi
  return "$rc"
}

check_evidence() {
  local n=0 at=0 rc answer message=""
  while [ "$n" -lt "${#GATE_DIRS[@]}" ]; do
    rc=0
    answer="$(ask_verify_gate "${GATE_DIRS[n]}" "${GATE_WORDS[@]:at:GATE_SIZES[n]}")" || rc=$?
    if [ "$rc" -eq 2 ] && [[ "$answer" == "verify-gate: "* ]]; then
      block "${answer#verify-gate: }"
    fi
    if [ "$rc" -ne 0 ]; then
      answer="証拠の門が動かなかったので、証拠を確かめていません (scripts/lib/verify-gate.sh, rc $rc)"
    fi
    if [ -n "$answer" ]; then message+="$answer"$'\n'; fi
    at=$((at + GATE_SIZES[n]))
    n=$((n + 1))
  done
  [ -n "$message" ] || return 0
  jq -cn --arg text "${message%$'\n'}" \
    '{systemMessage: $text, hookSpecificOutput: {hookEventName: "PreToolUse", additionalContext: $text}}'
}

enter_dir() { # $1=current dir, $2=target -> ENTERED (unresolvable targets stay at $1)
  local candidate
  case "$2" in
    '')  candidate="" ;;
    /*)  candidate="$2" ;;
    *)   candidate="$1/$2" ;;
  esac
  ENTERED="$1"
  if [ -n "$candidate" ] && [ -d "$candidate" ]; then
    ENTERED="$candidate"
  fi
}

on_main() {
  [ "$(git -C "$git_dir" branch --show-current 2>/dev/null || true)" = "main" ]
}

is_hooks_path_key() {
  [[ "${1%%=*}" == [Cc][Oo][Rr][Ee].[Hh][Oo][Oo][Kk][Ss][Pp][Aa][Tt][Hh] ]]
}

LEFTHOOK_OFF_RE="(^|[[:space:](])LEFTHOOK=[\"']?(0|false)[\"']?([[:space:]]|\$)"
prefix_turns_lefthook_off() { # $1=segment, $2=the same segment without its prefix
  local prefix="$1" rest="${2#git}"
  [[ "$1" == *LEFTHOOK=* ]] || return 1
  if [[ "$1" == *"$rest" ]]; then
    prefix="${1:0:${#1}-${#rest}}"
  fi
  [[ "$prefix" =~ $LEFTHOOK_OFF_RE ]]
}

check_hooks_stay_on() {
  if [ "$lefthook_off" -eq 1 ] || [ "$hooks_path_override" -eq 1 ]; then
    block "switching the git hooks off for 'git $1' (LEFTHOOK=0 / core.hooksPath) is forbidden (AGENTS.md Quality gates: never skip hooks). Remove LEFTHOOK=0 / -c core.hooksPath from the command and fix the underlying lint/typecheck/test failure instead."
  fi
}

commit_skips_verify() { # $1=index of the first word after `commit`
  local i="$1" cluster
  while [ "$i" -lt "${#WORDS[@]}" ]; do
    case "${WORDS[i]}" in
      --) return 1 ;;
      --no-v|--no-ve|--no-ver|--no-veri*) return 0 ;;
      --message|--file|--author|--date|--template|--reuse-message|--reedit-message|--fixup|--squash|--trailer|--cleanup|--pathspec-from-file)
        i=$((i + 1))
        ;;
      -[!-]*)
        cluster="${WORDS[i]#-}"
        while [ -n "$cluster" ]; do
          case "$cluster" in
            n*) return 0 ;;
            [mFCct]) i=$((i + 1)); break ;;
            [mFCctuS]*) break ;;
          esac
          cluster="${cluster#?}"
        done
        ;;
    esac
    i=$((i + 1))
  done
  return 1
}

check_commit() { # $1=index of the first word after `commit`
  local allow_main="${ALLOW_MAIN_COMMIT:-}"
  if commit_skips_verify "$1"; then
    block "'git commit --no-verify'/'-n' is forbidden (AGENTS.md Quality gates: never skip hooks). Fix the underlying lint/typecheck/test failure instead."
  fi
  check_hooks_stay_on commit
  if [[ "$seg" =~ (^|[[:space:]])ALLOW_MAIN_COMMIT=1([[:space:]]|$) ]]; then
    allow_main=1
  fi
  if [ "$allow_main" != "1" ] && on_main; then
    block "direct 'git commit' on main is forbidden (AGENTS.md: implementation work goes on a feature branch). Prefix the command with ALLOW_MAIN_COMMIT=1 to override for an intentional docs/chore commit on main."
  fi
}

check_config() { # $1=index of the first word after `config`
  local i="$1" key_at=-1
  case "${WORDS[i]:-}" in
    get|unset|list) return 0 ;;
    set) i=$((i + 1)) ;;
  esac
  while [ "$i" -lt "${#WORDS[@]}" ]; do
    case "${WORDS[i]}" in
      --get*|--unset*|--list|-l) return 0 ;;
      -f|--file|--blob|--type|--default|--comment|--value) i=$((i + 1)) ;;
      -*) ;;
      *)
        if [ "$key_at" -ge 0 ]; then
          block "writing core.hooksPath with 'git config' is forbidden: it switches the git hooks off (AGENTS.md Quality gates: never skip hooks). If the path really has to change, ask a human."
        fi
        is_hooks_path_key "${WORDS[i]}" || return 0
        key_at="$i"
        ;;
    esac
    i=$((i + 1))
  done
}

check_push() { # $1=index of the first word after `push`
  local i="$1" options=1 force=0 delete=0 seen_remote=0 to_main=0 word cluster target
  check_hooks_stay_on push
  while [ "$i" -lt "${#WORDS[@]}" ]; do
    word="${WORDS[i]}"
    i=$((i + 1))
    if [ "$options" -eq 1 ]; then
      case "$word" in
        --) options=0; continue ;;
        --mirror) block "'git push --mirror' is forbidden: it force-updates and deletes every remote branch, main included. Push your feature branch instead." ;;
        --force*) force=1; continue ;;
        --delete) delete=1; continue ;;
        --repo|--receive-pack|--exec|--push-option|--recurse-submodules) i=$((i + 1)); continue ;;
        --*) continue ;;
        -*)
          cluster="${word#-}"
          while [ -n "$cluster" ]; do
            case "$cluster" in
              f*) force=1 ;;
              d*) delete=1 ;;
              o) i=$((i + 1)); break ;;
              o*) break ;;
            esac
            cluster="${cluster#?}"
          done
          continue
          ;;
      esac
    fi
    if [ "$seen_remote" -eq 0 ]; then
      seen_remote=1
      continue
    fi
    target="${word#+}"
    target="${target##*:}"
    target="${target#refs/}"
    target="${target#heads/}"
    case "$word" in
      +*) force=1 ;;
    esac
    [ "$target" = "main" ] || continue
    to_main=1
    case "$word" in
      :*|+:*) delete=1 ;;
    esac
  done
  if [ "$delete" -eq 1 ] && [ "$to_main" -eq 1 ]; then
    block "deleting 'main' on the remote is forbidden. If main really must go, stop and ask the user."
  fi
  if [ "$force" -eq 1 ] && { [ "$to_main" -eq 1 ] || on_main; }; then
    block_force_push
  fi
}

block_force_push() {
  block "force-push targeting 'main' (or issued while on main) is forbidden. Push to your feature branch instead; if main history must be rewritten, stop and ask the user."
}

check_git() {
  local i=1 git_dir="$branch_dir" hooks_path_override=0 lefthook_off="$exported_lefthook_off"
  while [ "$i" -lt "${#WORDS[@]}" ]; do
    case "${WORDS[i]}" in
      -C)
        enter_dir "$git_dir" "${WORDS[i+1]:-}"
        git_dir="$ENTERED"
        i=$((i + 1))
        ;;
      -c|--config-env)
        if is_hooks_path_key "${WORDS[i+1]:-}"; then hooks_path_override=1; fi
        i=$((i + 1))
        ;;
      --config-env=*)
        if is_hooks_path_key "${WORDS[i]#--config-env=}"; then hooks_path_override=1; fi
        ;;
      --git-dir|--work-tree|--namespace) i=$((i + 1)) ;;
      -*) ;;
      *) break ;;
    esac
    i=$((i + 1))
  done
  if prefix_turns_lefthook_off "$seg" "$stripped"; then lefthook_off=1; fi
  case "${WORDS[i]:-}" in
    commit) check_commit "$((i + 1))" ;;
    config) check_config "$((i + 1))" ;;
    push) check_push "$((i + 1))" ;;
  esac
}

# Virtual cwd for the segments that follow, so the branch is read where the git
# command will ACTUALLY run. Commands here often take the form
# `cd <worktree> && git commit ...`; the hook's own cwd stays the checkout it was
# launched from, so reading the branch there misreads a nested-worktree commit as
# a commit on main and false-blocks it. Only `cd` in *command position* moves
# this, so a path mentioned inside a commit message never does.
# Unresolvable targets (bare `cd`, a variable, a dir that does not exist) leave
# it alone.
branch_dir="."
exported_lefthook_off=0

check_cd() {
  local i=1
  while [[ "${WORDS[i]:-}" == -?* ]]; do i=$((i + 1)); done
  enter_dir "$branch_dir" "${WORDS[i]:-}"
  branch_dir="$ENTERED"
}

check_export() {
  local word
  for word in "${WORDS[@]}"; do
    case "$word" in
      LEFTHOOK=0|LEFTHOOK=false) exported_lefthook_off=1 ;;
      LEFTHOOK=*) exported_lefthook_off=0 ;;
    esac
  done
}

DIR_STACK=()
enter_subshells() { # $1=how many
  local n="$1"
  while [ "$n" -gt 0 ]; do
    DIR_STACK[${#DIR_STACK[@]}]="$branch_dir"
    n=$((n - 1))
  done
}

leave_subshells() { # $1=how many
  local n="$1" top
  while [ "$n" -gt 0 ] && [ "${#DIR_STACK[@]}" -gt 0 ]; do
    top=$((${#DIR_STACK[@]} - 1))
    branch_dir="${DIR_STACK[top]}"
    unset "DIR_STACK[top]"
    n=$((n - 1))
  done
}

came_from_substitution() { # $1=segment, $2=the command found in it
  [[ "$1" != *"${2#*[[:blank:]]}" ]]
}

check_segment() { # $1=segment
  local seg="$1" stripped outer_dir
  stripped="$(strip_command_prefix "$seg")" || block "could not find the command position; failing closed."
  case "${stripped%%[[:blank:]]*}" in
    git|gh|cd|export) ;;
    *) return 0 ;;
  esac
  if came_from_substitution "$seg" "$stripped"; then
    outer_dir="$branch_dir"
    check_segments "$stripped"
    branch_dir="$outer_dir"
    return 0
  fi
  read_segment_words "$stripped"
  case "${WORDS[0]}" in
    git) check_git ;;
    cd) check_cd ;;
    export) check_export ;;
    gh)
      if words_trigger_gh_pr_body_check; then
        if [ "$gh_pr_trigger" -eq 0 ]; then
          gh_pr_dir="$branch_dir"
        fi
        gh_pr_trigger=1
      fi
      ;;
  esac
}

check_segments() { # $1=command
  local segments seg closes track_subshells=0
  segments="$(shell_segments "$1")" || block "could not split the command into segments; failing closed."
  case "$1" in
    *\(*cd*) track_subshells=1 ;;
  esac
  while IFS= read -r seg; do
    closes=0
    if [ "$track_subshells" -eq 1 ] && [[ "$seg" == *[\(\)]* ]]; then
      read_segment_words "$seg"
      closes="$CLOSES"
      enter_subshells "$OPENS"
    fi
    case "$seg" in
      *git*|*gh*|*cd*|*export*) check_segment "$seg" ;;
    esac
    leave_subshells "$closes"
  done <<< "$segments"
}

check_segments "$raw_command"

if [ "$gh_pr_trigger" -eq 1 ]; then
  check_gh_pr_body_signatures
fi
check_evidence

exit 0
