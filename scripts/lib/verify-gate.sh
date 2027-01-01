#!/usr/bin/env bash
MISSING_EVIDENCE=warn
set -uo pipefail
unset CDPATH

NL=$'\n'
NOTES=""
HEAD_NAME=""
BASE_NAME=""
OTHER_REPO=0
HELP=0

without_controls() {
  printf '%s' "$1" | LC_ALL=C tr -d '\000-\037\177' |
    LC_ALL=C sed $'s/\302[\200-\237]//g; s/\342\200[\250-\256]//g; s/\342\201[\246-\251]//g'
}

note() {
  local text
  text="$(without_controls "$1")"
  if [ -n "$NOTES" ]; then NOTES="$NOTES$NL"; fi
  NOTES="$NOTES$text"
}

finish() {
  [ -z "$NOTES" ] || printf '%s\n' "$NOTES"
  exit 0
}

stop() {
  note "$1"
  printf 'verify-gate: %s\n' "$NOTES" >&2
  exit 2
}

undecided() {
  note "証拠があるか判定できない: $1"
  finish
}

expands() {
  case "$1" in *['$`*?[{~']*) return 0 ;; esac
  return 1
}

take_flag() {
  case "$1" in
    -H | --head) HEAD_NAME="$2" ;;
    -B | --base) BASE_NAME="$2" ;;
    -R | --repo) OTHER_REPO=1 ;;
  esac
}

read_flags() {
  local word letters letter value
  while [ $# -gt 0 ]; do
    word="$1"
    shift
    case "$word" in
      --) return ;;
      --help) HELP=1 ;;
      --*=*) take_flag "${word%%=*}" "${word#*=}" ;;
      --assignee | --attach | --base | --body | --body-file | --head | --label | --milestone | --project | \
        --recover | --repo | --reviewer | --template | --title)
        take_flag "$word" "${1:-}"
        [ $# -eq 0 ] || shift
        ;;
      -[!-]*)
        letters="${word#-}"
        while [ -n "$letters" ]; do
          letter="${letters:0:1}"
          letters="${letters:1}"
          case "$letter" in
            h) HELP=1 ;;
            [aBbFHlmpRrTt])
              if [ -n "$letters" ]; then
                value="${letters#=}"
              else
                value="${1:-}"
                [ $# -eq 0 ] || shift
              fi
              take_flag "-$letter" "$value"
              letters=""
              ;;
          esac
        done
        ;;
    esac
  done
}

shared_git_dir() {
  local dir
  dir="$(git -C "$1" rev-parse --git-common-dir 2>/dev/null)" && (cd -- "$1" && cd -- "$dir" && pwd -P) 2>/dev/null
}

ask_github() {
  local answer job watcher rc=0 sha ref
  REMOTE_SHA=""
  answer="$(mktemp)" || return 1
  {
    set -m
    GIT_TERMINAL_PROMPT=0 git ls-remote origin "$1" >"$answer" 2>/dev/null </dev/null &
    job=$!
    (sleep 10; kill -KILL -- "-$job") >/dev/null 2>&1 </dev/null &
    watcher=$!
    set +m
    trap 'kill -KILL -- "-$job" "-$watcher"; rm -f "$answer"; exit 3' HUP INT TERM
    wait "$job" || rc=$?
    kill -KILL -- "-$watcher"
    wait "$watcher"
    trap - HUP INT TERM
  } 2>/dev/null
  while read -r sha ref; do
    if [ "$ref" = "$1" ]; then REMOTE_SHA="$sha"; fi
  done <"$answer"
  rm -f "$answer"
  return "$rc"
}

pick_named_head() {
  local name="$1" ref="refs/heads/$1" rc=0 reason="通信の失敗"
  case "$name" in *:*) undecided "--head $name はほかの持ち主の枝です" ;; esac
  if expands "$name"; then undecided "--head $name は実行するまで決まりません"; fi
  SHA="$(git show-ref --verify --hash "$ref" 2>/dev/null)" ||
    stop "--head の枝 $name が手元にありません。git fetch origin で取り、手元に枝を作って確かめてから、PR を作ってください"
  ask_github "$ref" || rc=$?
  if [ "$rc" -ne 0 ]; then
    if [ "$rc" -eq 137 ]; then reason="10 秒で打ち切り"; fi
    note "GitHub の枝 $name を確かめられない ($reason)。手元の ${SHA:0:12} で続けます"
    return
  fi
  [ -n "$REMOTE_SHA" ] ||
    stop "--head の枝 $name が GitHub にありません。先に git push -u origin $name だけを実行し、終わってから PR を作ってください (1 行に並べると push の前に判定します)"
  [ "$REMOTE_SHA" = "$SHA" ] ||
    stop "--head の枝 $name の先頭が、手元 (${SHA:0:12}) と GitHub (${REMOTE_SHA:0:12}) で違います。先に push か fetch だけを実行して揃え、終わってから PR を作ってください (1 行に並べると push の前に判定します)"
}

pick_current_head() {
  local upstream
  SHA="$(git rev-parse --verify --quiet 'HEAD^{commit}')" || undecided "まだ commit がありません"
  upstream="$(git rev-parse --verify --quiet '@{u}^{commit}' 2>/dev/null)" || return 0
  [ "$upstream" = "$SHA" ] ||
    note "push していない commit があるかもしれません: HEAD が $(git rev-parse --abbrev-ref '@{u}' 2>/dev/null) と違います"
}

find_base() {
  local ref
  for ref in "${BASE_NAME:-HEAD}" HEAD main; do
    git show-ref --verify --hash "refs/remotes/origin/$ref" 2>/dev/null && return
  done
}

is_docs_only() {
  local answer
  answer="$(GITHUB_EVENT_NAME=pull_request BASE_SHA="$(find_base)" HEAD_SHA="$SHA" GITHUB_OUTPUT=/dev/null \
    bash "$ROOT/scripts/ci-detect-code-changes.sh" 2>/dev/null)"
  [[ "$NL$answer" == *"${NL}code=false"* ]]
}

check_evidence() {
  local rc=0 text
  bash "$ROOT/scripts/verify.sh" status "$SHA" >/dev/null 2>&1 || rc=$?
  case "$rc" in
    0) ;;
    1)
      text="証拠が無い: ${SHA:0:12} を動かして確かめた記録がありません。次で残せます: bash scripts/verify.sh <id> run -- <コマンド>"
      if [ "$MISSING_EVIDENCE" = block ]; then stop "$text"; fi
      note "$text"
      ;;
    *) undecided "scripts/verify.sh status が rc $rc で終わりました" ;;
  esac
}

main() {
  local folder="$1" mine theirs
  shift
  while :; do
    case "${1:-}" in
      -R | --repo) shift; [ $# -eq 0 ] || shift ;;
      -R?* | --repo=*) shift ;;
      *) break ;;
    esac
    OTHER_REPO=1
  done
  [ "${1:-}" = pr ] && [ "${2:-}" = create ] || exit 0
  shift 2
  read_flags "$@"
  [ "$HELP" -eq 0 ] || exit 0

  ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)"
  theirs="$(shared_git_dir "$folder")" || undecided "$folder は git の repo ではありません"
  mine="$(shared_git_dir "$ROOT")" || undecided "$ROOT は git の repo ではありません"
  [ "$mine" = "$theirs" ] || exit 0
  [ "$OTHER_REPO" -eq 0 ] || undecided "-R / --repo で repo を指定しています"
  cd -- "$folder" || undecided "$folder に入れません"

  if [ -n "$HEAD_NAME" ]; then pick_named_head "$HEAD_NAME"; else pick_current_head; fi
  if expands "$BASE_NAME"; then undecided "--base $BASE_NAME は実行するまで決まりません"; fi
  is_docs_only || check_evidence
  finish
}

main "$@"; exit
