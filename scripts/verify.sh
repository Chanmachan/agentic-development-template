#!/usr/bin/env bash
set -uo pipefail

usage() {
  cat >&2 <<'TXT'
usage:
  verify.sh <id> run -- <コマンド> [引数…]     実行して全文を記録する
  verify.sh <id> manual "<見た事>" <ファイル>  目で見た結果を添付つきで記録する
  verify.sh <id> pull                          記録をこの worktree の .evidence/<id>/ へ写す
  verify.sh status <sha 40 桁>                 その commit の PASS の記録を探す
                                               終了コード: 0 = あり、1 = 無い、2 = 使い方の誤り、3 = 判定できない
TXT
  exit 2
}

refuse() {
  printf 'verify.sh: %s\n' "$@" >&2
  exit 2
}

fail() {
  printf 'verify.sh: %s\n' "$@" >&2
  exit 1
}

MASK_PY='
import os, re, shlex, signal, sys

TOKEN = re.compile(rb"(?i)(bearer[ \t]+(?:\\*[\"\x27])*)(?:[^\s\"\x27\\]|\\+(?![\"\x27\\]))+")
LOCAL = rb"[A-Za-z0-9._%+-]"
EMAIL = re.compile(rb"(?<!" + LOCAL + rb")" + LOCAL + rb"+@(?:[A-Za-z0-9-]+\.)+[A-Za-z]{2,}")

def mask(data):
    return EMAIL.sub(b"[masked-email]", TOKEN.sub(rb"\1[masked]", data))

def one_line(text):
    return re.sub(r"[\x00-\x1f\x7f\x85\u2028\u2029]+", " ", text)
'

RECORD_PY="$MASK_PY"'
signal.signal(signal.SIGINT, signal.SIG_IGN)
screen = True
pending = []
with open(sys.argv[1], "ab", buffering=0) as log:
    def write(data):
        view = memoryview(mask(data))
        while view:
            view = view[log.write(view):]

    while True:
        chunk = os.read(0, 65536)
        if not chunk:
            break
        if screen:
            try:
                view = memoryview(chunk)
                while view:
                    view = view[os.write(1, view):]
            except OSError:
                screen = False
        end = chunk.rfind(b"\n") + 1
        if end:
            pending.append(chunk[:end])
            write(b"".join(pending))
            pending = []
        pending.append(chunk[end:])
    write(b"".join(pending))
'

LINE_PY="$MASK_PY"'
words = sys.argv[2:]
text = " ".join(map(shlex.quote, words)) if sys.argv[1] == "command" else " ".join(words)
sys.stdout.buffer.write(mask(os.fsencode(one_line(text))))
'

TODO_PY='
import json, os, sys
todo = json.loads(sys.argv[2]).get("todo")
if isinstance(todo, str) and todo:
    sys.stdout.buffer.write(os.fsencode(os.path.join(sys.argv[1], todo)))
'

STATUS_PY='
import os, re, sys

NOT_FOUND = 4
ROW = re.compile(rb"- result: kind=(?:run|manual) sha=([0-9a-f]{40}) exit=\d+ status=(PASS|FAIL) at=(\S+) log=([0-9a-f]{12}-\d{8}T\d{6}-(?:run|manual)\.log) cmd=")

def search(root, sha):
    try:
        ids = sorted(os.listdir(root))
    except FileNotFoundError:
        if os.path.islink(root):
            raise
        return NOT_FOUND
    lasts, problem = [], None
    for name in ids:
        folder = os.path.join(root, name)
        if not os.path.isdir(folder):
            continue
        last = None
        try:
            with open(os.path.join(folder, "index.md"), "rb") as index:
                for line in index:
                    row = ROW.match(line)
                    if row and row.group(1) == sha:
                        last = row
        except FileNotFoundError:
            continue
        except OSError as error:
            problem = error
            continue
        if last:
            lasts.append((name, folder, *last.groups()[1:]))
    if not lasts:
        if problem:
            raise problem
        return NOT_FOUND
    newest = max(at for _, _, _, at, _ in lasts)
    if any(at == newest and result == b"FAIL" for _, _, result, at, _ in lasts):
        return NOT_FOUND
    for name, folder, result, _, log in lasts:
        if result == b"PASS":
            sys.stdout.buffer.write(os.fsencode(name) + b" " + os.path.join(os.fsencode(folder), log) + b"\n")
    return 0

try:
    code = search(sys.argv[1], sys.argv[2].encode())
    sys.stdout.flush()
except Exception as error:
    print("verify.sh: 証拠を読めないので判定できません:", ascii(str(error)), file=sys.stderr)
    code = 3
sys.exit(code)
'

main_checkout() {
  local common
  common="$(git rev-parse --git-common-dir)" && (cd -P "$common/.." && pwd -P)
}

status() {
  local sha="$1" main rc=0
  [[ "$sha" =~ ^[0123456789abcdef]{40}$ ]] || refuse "sha は 40 桁の小文字の 16 進で指定してください (git rev-parse HEAD)"
  if ! main="$(main_checkout)"; then
    echo "verify.sh: git の repo が見つからないので判定できません" >&2
    exit 3
  fi
  python3 -I -c "$STATUS_PY" "$main/tasks/evidence" "$sha" || rc=$?
  case "$rc" in
    0) exit 0 ;;
    4) exit 1 ;;
    *) exit 3 ;;
  esac
}

refuse_symlinks() {
  local p
  for p in "$MAIN/tasks/evidence" "$EVIDENCE" "$TOP/.evidence" "$COPY"; do
    [ ! -L "$p" ] || refuse "$p が symlink です。実フォルダに置くため断りました" "symlink を外してからやり直してください"
  done
}

refuse_unignored_copy() {
  git -C "$TOP" check-ignore -q ".evidence/$ID/index.md" ||
    refuse ".evidence が git に無視されていません。写しを置くと作業ツリーが汚れるため断りました" \
      ".gitignore か $MAIN/.git/info/exclude に /.evidence を足してください"
}

locate() {
  ID="$1"
  [[ "$ID" =~ ^[abcdefghijklmnopqrstuvwxyz0123456789][abcdefghijklmnopqrstuvwxyz0123456789_-]*$ ]] ||
    refuse "id は英小文字・数字・_・- だけで、先頭は英小文字か数字です: $ID"
  TOP="$(git rev-parse --show-toplevel)" && MAIN="$(main_checkout)" ||
    refuse "git の作業フォルダの中で動かしてください"
  EVIDENCE="$MAIN/tasks/evidence/$ID"
  COPY="$TOP/.evidence/$ID"
  refuse_symlinks
  refuse_unignored_copy
  local entry
  entry="$(bash "$(dirname "${BASH_SOURCE[0]}")/sync-tasks.sh" get "$ID")" || refuse "台帳を読めません (scripts/sync-tasks.sh get $ID)"
  [ -n "$entry" ] || refuse "台帳に $ID がありません" "bash scripts/sync-tasks.sh upsert $ID … で行を足してください"
  TODO="$(python3 -I -c "$TODO_PY" "$MAIN" "$entry")" || refuse "台帳の $ID の行を読めません"
}

tree_is_clean() {
  local changes
  changes="$(git status --porcelain --untracked-files=all)" && [ -z "$changes" ]
}

prepare() {
  tree_is_clean || refuse "未 commit の変更 (untracked も含む) があるので、記録を commit に結びつけられません" \
    "commit するか、要らないファイルを作業フォルダの外へ移してください"
  SHA="$(git rev-parse --verify --quiet 'HEAD^{commit}')" || refuse "まだ commit がありません。先に commit してください"
  mkdir -p "$EVIDENCE" "$COPY" || refuse "証拠の置き場を作れません"
}

reserve_log() {
  local kind="$1" stamp
  while :; do
    stamp="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    STEM="$(printf '%s-%s-%s' "${SHA:0:12}" "$(tr -d ':Z-' <<<"$stamp")" "$kind")"
    LOG="$EVIDENCE/$STEM.log"
    AT="$stamp"
    if (set -C && : >"$LOG") 2>/dev/null; then return; fi
    [ -e "$LOG" ] || fail "記録を作れません: $LOG"
    sleep 1
  done
}

copy_plan() {
  [ -n "$TODO" ] && [ -f "$TODO" ] || return 0
  cp "$TODO" "$EVIDENCE/.plan.$$" && mv -f "$EVIDENCE/.plan.$$" "$EVIDENCE/plan.md"
}

copy_evidence() {
  local file
  refuse_symlinks
  mkdir -p "$COPY" || return 1
  for file in "$EVIDENCE"/*; do
    [ -f "$file" ] || continue
    cp "$file" "$COPY/.copy.$$" && mv -f "$COPY/.copy.$$" "$COPY/${file##*/}" || return 1
  done
}

finish() {
  local kind="$1" rc="$2" line="$3" reasons="$4" result=PASS
  [ "$(git rev-parse --verify --quiet 'HEAD^{commit}')" = "$SHA" ] ||
    reasons="$reasons"$'\n'"FAIL の理由: 実行中に HEAD が変わりました"
  tree_is_clean || reasons="$reasons"$'\n'"FAIL の理由: 実行中に作業ツリーが変わりました"
  if [ -n "$reasons" ]; then
    printf '%s\n' "$reasons" >>"$LOG" || fail "記録を書けません: $LOG"
  fi
  if [ "$rc" -ne 0 ] || [ -n "$reasons" ]; then result=FAIL; fi
  printf -- '- result: kind=%s sha=%s exit=%s status=%s at=%s log=%s cmd=%s\n' \
    "$kind" "$SHA" "$rc" "$result" "$AT" "$STEM.log" "$line" >>"$EVIDENCE/index.md" ||
    fail "index.md に書けません: $EVIDENCE/index.md"
  printf 'verify.sh: %s (exit=%s) %s%s\n' "$result" "$rc" "$LOG" "$reasons" >&2
  if ! copy_plan; then
    echo "verify.sh: 計画を写せません: $TODO 直してから verify.sh $ID pull を動かしてください" >&2
    result=FAIL
  fi
  if ! copy_evidence; then
    echo "verify.sh: $COPY へ写せません。直してから verify.sh $ID pull を動かしてください" >&2
    result=FAIL
  fi
  if [ "$rc" -eq 0 ] && [ "$result" = FAIL ]; then rc=1; fi
  exit "$rc"
}

run() {
  local line codes reasons=""
  case "${1##*/}" in
    [Gg][Ii][Tt] | [Gg][Hh]) refuse "git と gh は直に渡せません。包むと git-guard から見えなくなるためです" \
      "要るときは、スクリプトに書いてそれを渡してください" ;;
  esac
  prepare
  line="$(python3 -I -c "$LINE_PY" command "$@")" || refuse "コマンドを 1 行に直せません"
  reserve_log run
  trap 'exit 130' INT
  (exec -- "$@") 2>&1 | python3 -I -c "$RECORD_PY" "$LOG"
  codes=("${PIPESTATUS[@]}")
  [ "${codes[1]}" -eq 0 ] || reasons=$'\n'"FAIL の理由: 出力を最後まで記録できませんでした"
  finish run "${codes[0]}" "$line" "$reasons"
}

sha256_of() {
  if command -v shasum >/dev/null; then shasum -a 256 <"$1"; else sha256sum <"$1"; fi | cut -d' ' -f1
}

manual() {
  local seen="$1" file="$2" line name ext hash original
  [ -f "$file" ] || refuse "添付が普通のファイルではありません: $file"
  [ -s "$file" ] || refuse "添付が空です: $file"
  prepare
  line="$(python3 -I -c "$LINE_PY" text "$seen")" && original="$(python3 -I -c "$LINE_PY" text "${file##*/}")" ||
    refuse "見た事を 1 行に直せません"
  reserve_log manual
  name="$STEM-attachment"
  ext="${file##*.}"
  if [[ "$ext" =~ ^[A-Za-z0-9]{1,10}$ ]]; then name="$name.$ext"; fi
  cp -- "$file" "$EVIDENCE/$name" && hash="$(sha256_of "$EVIDENCE/$name")" || fail "添付を写せません: $file"
  printf '見た事: %s\n添付: %s (元の名前: %s)\nsha256: %s\n' "$line" "$name" "$original" "$hash" >"$LOG" ||
    fail "記録を書けません: $LOG"
  finish manual 0 "$line" ""
}

pull() {
  [ -d "$EVIDENCE" ] || refuse "$EVIDENCE がありません。先に run か manual で記録してください"
  copy_plan || fail "計画を写せません: $TODO"
  copy_evidence || fail "$COPY へ写せません"
  echo "verify.sh: $COPY へ写しました" >&2
}

main() {
  if [ "${1:-}" = status ]; then
    [ $# -eq 2 ] || usage
    status "$2"
  fi
  [ $# -ge 2 ] || usage
  local id="$1" action="$2"
  shift 2
  case "$action" in
    run)
      [ $# -ge 2 ] && [ "$1" = -- ] && [ -n "$2" ] || usage
      shift
      locate "$id"
      run "$@"
      ;;
    manual)
      [ $# -eq 2 ] && [[ "$1" =~ [^[:space:]] ]] || usage
      locate "$id"
      manual "$@"
      ;;
    pull)
      [ $# -eq 0 ] || usage
      locate "$id"
      pull
      ;;
    *) usage ;;
  esac
}

main "$@"; exit
