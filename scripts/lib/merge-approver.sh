#!/usr/bin/env bash
# 環境から入った関数で判定を変えられないようにする
POSIXLY_CORRECT=1
unset -f builtin
unset -f $(builtin compgen -A function)
unset POSIXLY_CORRECT
set -uo pipefail
unset CDPATH ${!GIT_@}
export LC_ALL=C GIT_NO_REPLACE_OBJECTS=1

NL=$'\n'
CONF=.claude/merge-approver.conf
GUARD=scripts/lib/protected.sh
PM_ANSWER="pm${NL}保護ファイルも決まりのファイルも変わっていません"

without_controls() {
  printf '%s' "$1" | tr -d '\000-\037\177' |
    sed $'s/\302[\200-\237]//g; s/\342\200[\250-\256]//g; s/\342\201[\246-\251]//g'
}

human() {
  printf 'human\n%s\n' "$(without_controls "$1")"
  exit 0
}

resolve_commit() {
  local sha
  sha="$(git rev-parse --verify --quiet "$1^{commit}" 2>/dev/null)" && [[ "$sha" =~ ^[0-9a-f]{40,64}$ ]] || return 1
  printf '%s\n' "$sha"
}

read_setting() {
  local value
  value="$(git cat-file blob "$1:$CONF" 2>/dev/null | tr '\000' '?')" || return 1
  value="${value#"${value%%[![:space:]]*}"}"
  printf '%s\n' "${value%"${value##*[![:space:]]}"}"
}

load_guard() {
  local text
  text="$(git cat-file blob "$1:$GUARD" 2>/dev/null)" || return 1
  eval "$text" >/dev/null 2>&1 || return 1
  declare -F is_protected_path >/dev/null
}

is_rule_file() {
  local rc=1
  shopt -s nocasematch
  case "/$1" in
    */.claude | */.agents | */.codex | */.cursor | */.grok | /.github | /scripts | /contexts | \
      */.claude/* | */.agents/* | */.codex/* | */.cursor/* | */.grok/* | /.github/* | /scripts/* | /contexts/* | \
      */AGENTS.md | */CLAUDE.md | */CLAUDE.local.md | */.gitignore | */Makefile | */GNUmakefile | */.envrc | */.mcp.json | \
      /docs/specs/dev-flow.md) rc=0 ;;
  esac
  shopt -u nocasematch
  return "$rc"
}

examine_paths() {
  local path rc count=0 found=""
  while IFS= read -r -d '' path; do
    count=$((count + 1))
    [ -z "$found" ] || continue
    if is_rule_file "$path"; then
      found="決まりのファイルが変わっています: $path"
      continue
    fi
    rc=0
    is_protected_path "$path" </dev/null >/dev/null 2>&1 || rc=$?
    case "$rc" in
      0) found="保護ファイルが変わっています: $path" ;;
      1) ;;
      *) found="保護ファイルかどうか確かめられません: $path" ;;
    esac
  done
  if [ "$count" -eq 0 ]; then found="変わったファイルがありません"; fi
  printf '%s\n' "${found:-clean}"
}

judge() {
  local sha base value result
  [ $# -eq 1 ] || human "引数は <sha> の 1 つだけにしてください"
  sha="$(resolve_commit "$1")" || human "渡した sha は、この repo の commit ではありません"
  base="$(resolve_commit refs/remotes/origin/main)" || human "origin/main が手元にありません"
  value="$(read_setting "$base")" || human "origin/main の $CONF を読めません"
  [ "$value" != human ] || human "設定は human です"
  [ "$value" = pm ] || human "設定の値が pm でも human でもありません"
  git merge-base "$base" "$sha" >/dev/null 2>&1 || human "origin/main との共通の祖先がありません"
  load_guard "$base" || human "origin/main の $GUARD を読めません"
  result="$(git diff --no-renames --name-only -z --no-color --no-ext-diff --no-relative --ignore-submodules=none \
    -O/dev/null "$base...$sha" -- 2>/dev/null | examine_paths)" || human "変わったファイルを調べられません"
  [ "$result" = clean ] || human "$result"
  printf '%s\n' "$PM_ANSWER"
}

main() {
  local answer
  answer="$(judge "$@")"
  case "$answer" in
    "$PM_ANSWER" | "human$NL"*) printf '%s\n' "$answer" ;;
    *) printf 'human\n%s\n' "途中で止まったため、確かめられません" ;;
  esac
}

{ main "$@"; exit 0; } </dev/null
