#!/usr/bin/env bash
set -uo pipefail
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR LANES_ORCA_TIMEOUT

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LANES="$REPO_ROOT/scripts/lanes.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

PASS=0
FAIL=0
ok()  { printf '  \033[32mPASS\033[0m %s\n' "$1"; PASS=$((PASS + 1)); }
bad() { printf '  \033[31mFAIL\033[0m %s\n' "$1"; FAIL=$((FAIL + 1)); }

link_tools() {
  local bindir="$1"
  shift
  mkdir -p "$bindir"
  local t
  for t in "$@"; do
    ln -sf "$(command -v "$t")" "$bindir/$t"
  done
}

write_fake_orca() {
  local bindir="$1"
  cat >"$bindir/orca" <<'EOF'
#!/usr/bin/env bash
if [ -n "${ORCA_ARGS_FILE:-}" ]; then
  printf '%s\n' "$*" >>"$ORCA_ARGS_FILE"
fi
case "$1" in
  status)
    if [ "${ORCA_STATUS_MODE:-}" = hang ]; then
      sleep 60
      exit 0
    fi
    if [ -n "${ORCA_STATUS_JSON:-}" ]; then
      printf '%s' "$ORCA_STATUS_JSON"
      exit 0
    fi
    exit 1
    ;;
  worktree)
    if [ "$2" = ps ]; then
    if [ "${ORCA_PS_MODE:-}" = hang ]; then
      { sleep 60; } | cat
      exit 0
    fi
    if [ "${ORCA_PS_MODE:-}" = grandchild ]; then
      ( ( sleep 60 ) | cat ) &
      gc=$!
      if [ -n "${ORCA_GRANDCHILD_PID_FILE:-}" ]; then
        printf '%s\n' "$gc" >"$ORCA_GRANDCHILD_PID_FILE"
      fi
      wait
      exit 0
    fi
    if [ "${ORCA_PS_MODE:-}" = slow ]; then
      sleep 1
    fi
    if [ -n "${ORCA_PS_JSON:-}" ]; then
      printf '%s' "$ORCA_PS_JSON"
      exit 0
    fi
      exit 1
    fi
    ;;
esac
exit 0
EOF
  chmod +x "$bindir/orca"
}

write_tree_inventory() {
  local root="$1" listf="$2" hashf="$3"
  find "$root" \( -path '*/.git' -o -path '*/.git/*' \) -prune -o \( -type f -o -type d -o -type l \) -print 2>/dev/null | sort >"$listf"
  : >"$hashf"
  while IFS= read -r p; do
    [ -z "$p" ] && continue
    if [ -L "$p" ]; then
      printf '%s\tLINK\t%s\n' "$p" "$(readlink "$p" 2>/dev/null || echo '?')" >>"$hashf"
    elif [ -f "$p" ]; then
      cksum "$p" >>"$hashf"
    else
      printf '%s\tDIR\n' "$p" >>"$hashf"
    fi
  done <"$listf"
}

assert_tree_unchanged() {
  local root="$1" label="$2" snap_list="$3" snap_hash="$4"
  local listf="$TMP/${label}-after.list" hashf="$TMP/${label}-after.hash"
  write_tree_inventory "$root" "$listf" "$hashf"
  if diff -q "$snap_list" "$listf" >/dev/null 2>&1 && diff -q "$snap_hash" "$hashf" >/dev/null 2>&1; then
    ok "$label tree unchanged"
  else
    bad "$label tree changed"
  fi
}

run_lanes() {
  local cwd="$1" bindir="$2" label="$3"
  ERR="$TMP/err.out"
  OUT="$(cd "$cwd" && env PATH="$bindir:${ORCA_PATH_EXTRA:-}" bash "$LANES" 2>"$ERR")"
  RC=$?
}

assert_rc0_silent() {
  local label="$1"
  [ "$RC" -eq 0 ] && [ ! -s "$ERR" ] && ok "$label" || bad "$label rc=$RC err=$(cat "$ERR")"
}

BASE_TOOLS=(bash env git python3 dirname basename cat sed awk grep tr head printf cksum find diff mktemp sleep)
BIN="$TMP/bin"
link_tools "$BIN" "${BASE_TOOLS[@]}"
write_fake_orca "$BIN"

init_repo() {
  local fix="$1"
  REPO="$fix/repo"
  git -c user.name=t -c user.email=t@t init -q -b main "$REPO"
  git -c user.name=t -c user.email=t@t -C "$REPO" commit -q --allow-empty -m init
  mkdir -p "$REPO/tasks/done" "$REPO/sub"
  MAIN="$(cd "$REPO" && pwd -P)"
}

line_for_path() {
  local p="$1"
  local base rp
  base="$(basename "$p")"
  rp="$(cd "$p" 2>/dev/null && pwd -P || true)"
  echo "$OUT" | awk -v b="$base" -v r="$rp" '
    $1 == "-" && $2 ~ "/" b "$" { print; next }
    r != "" && $1 == "-" && $2 == r { print }
  ' | head -1
}

assert_line_contains() {
  local label="$1" path="$2"
  shift 2
  local line need
  line="$(line_for_path "$path")"
  if [ -z "$line" ]; then
    bad "$label: no line for path"
    return
  fi
  for need in "$@"; do
    case "$line" in *"$need"*) ;; *) bad "$label: missing [$need] in [$line]"; return ;; esac
  done
  ok "$label"
}

assert_line_lacks() {
  local label="$1" path="$2" needle="$3"
  local line
  line="$(line_for_path "$path")"
  case "$line" in *"$needle"*) bad "$label: found [$needle]" ;; *) ok "$label" ;; esac
}

echo "exit codes"

NOGIT="$TMP/nogit"
mkdir -p "$NOGIT"
ERR="$TMP/err-nogit"
RC_OUT="$(cd "$NOGIT" && env PATH="$BIN" bash "$LANES" 2>"$ERR"; echo $?)"
RC="${RC_OUT##*$'\n'}"
[ "$RC" -eq 1 ] && grep -q . "$ERR" && ok "outside git rc=1 stderr line" || bad "outside git rc=$RC err=$(cat "$ERR")"

FIX="$TMP/fix-args"
init_repo "$FIX"
ERR="$TMP/err-args"
RC_OUT="$(cd "$MAIN" && env PATH="$BIN" bash "$LANES" extra 2>"$ERR"; printf '%s' "$?")"
[ "$RC_OUT" -eq 2 ] && [ "$(cat "$ERR")" = "usage: lanes.sh" ] && ok "args rc=2 usage" || bad "args rc=$RC_OUT err=$(cat "$ERR")"

BIN_NO_PY="$TMP/bin-nopy"
link_tools "$BIN_NO_PY" bash env git dirname basename cat sed awk grep tr head printf cksum find diff mktemp
write_fake_orca "$BIN_NO_PY"
ERR="$TMP/err-nopy"
RC_OUT="$(cd "$MAIN" && env PATH="$BIN_NO_PY" bash "$LANES" 2>"$ERR"; echo $?)"
RC="${RC_OUT##*$'\n'}"
[ "$RC" -eq 1 ] && grep -q python3 "$ERR" && ok "no python3 rc=1" || bad "no python3 rc=$RC"

echo "bind order"

FIX="$TMP/fix-bind"
init_repo "$FIX"
git -c user.name=t -c user.email=t@t -C "$REPO" worktree add -q "$FIX/wt-a" -b feature/add-login
printf '%s\n' \
  '{"id":"add-login","status":"in_progress","branch":"feature/add-login","pr":null}' \
  '{"id":"wt-a","status":"planned","branch":"other","pr":null}' \
  >"$REPO/tasks/tasks.jsonl"
run_lanes "$MAIN" "$BIN" "bind branch before folder"
assert_line_contains "wt-a by branch" "$FIX/wt-a" by=branch task=add-login

FIX="$TMP/fix-folder"
init_repo "$FIX"
git -c user.name=t -c user.email=t@t -C "$REPO" worktree add -q "$FIX/wt-z" -b feature/only-branch
printf '%s\n' '{"id":"wt-z","status":"review","branch":"feature/wrong","pr":9}' >"$REPO/tasks/tasks.jsonl"
run_lanes "$MAIN" "$BIN" "bind folder"
assert_line_contains "wt-z by folder" "$FIX/wt-z" by=folder task=wt-z status=review pr=9

FIX="$TMP/fix-done"
init_repo "$FIX"
git -c user.name=t -c user.email=t@t -C "$REPO" worktree add -q "$FIX/wt-old" -b feature/old
printf '%s\n' '{"id":"old-task","status":"done","branch":"feature/other","pr":12}' >"$REPO/tasks/tasks.jsonl"
printf 'merged branch feature/old\n' >"$REPO/tasks/done/old-task.md"
run_lanes "$MAIN" "$BIN" "bind done-file"
assert_line_contains "done by file" "$FIX/wt-old" by=done-file task=old-task status=done pr=12

echo "ambiguous stage"

FIX="$TMP/fix-ambig"
init_repo "$FIX"
git -c user.name=t -c user.email=t@t -C "$REPO" worktree add -q "$FIX/wt-dup" -b feature/dup
printf '%s\n' \
  '{"id":"a","status":"planned","branch":"feature/dup","pr":1}' \
  '{"id":"b","status":"review","branch":"feature/dup","pr":2}' \
  >"$REPO/tasks/tasks.jsonl"
run_lanes "$MAIN" "$BIN" "dup branch"
assert_line_contains "dup ?" "$FIX/wt-dup" task=? status=? pr=- by=branch

echo "done partial match"

FIX="$TMP/fix-part"
init_repo "$FIX"
git -c user.name=t -c user.email=t@t -C "$REPO" worktree add -q "$FIX/wt-foo" -b feature/foo
printf 'x feature/foo-bar y\n' >"$REPO/tasks/done/nope.md"
run_lanes "$MAIN" "$BIN" "partial foo-bar"
assert_line_contains "foo-bar skip" "$FIX/wt-foo" "by=-"
printf 'x feature/foo/x y\n' >"$REPO/tasks/done/nope2.md"
run_lanes "$MAIN" "$BIN" "partial foo/x"
assert_line_contains "foo/x skip" "$FIX/wt-foo" "by=-"
printf 'x feature/foo.md y\n' >"$REPO/tasks/done/nope3.md"
run_lanes "$MAIN" "$BIN" "partial foo.md"
assert_line_contains "foo.md skip" "$FIX/wt-foo" "by=-"
printf 'x x/feature/foo y\n' >"$REPO/tasks/done/nope5.md"
run_lanes "$MAIN" "$BIN" "partial x-prefix"
assert_line_contains "x/feature/foo skip" "$FIX/wt-foo" "by=-"
rm -f "$REPO/tasks/done"/nope*.md
printf 'see feature/foo.\n' >"$REPO/tasks/done/hit-dot.md"
run_lanes "$MAIN" "$BIN" "dot hit"
assert_line_contains "dot match" "$FIX/wt-foo" "by=done-file" "task=hit-dot"
rm -f "$REPO/tasks/done/hit-dot.md"
printf 'see `feature/foo`\n' >"$REPO/tasks/done/hit-bt.md"
run_lanes "$MAIN" "$BIN" "backtick hit"
assert_line_contains "backtick match" "$FIX/wt-foo" "by=done-file" "task=hit-bt"

echo "no slash branch and main"

FIX="$TMP/fix-noslash"
init_repo "$FIX"
git -c user.name=t -c user.email=t@t -C "$REPO" worktree add -q "$FIX/wt-mainb" -b simple
printf 'branch simple\n' >"$REPO/tasks/done/simple-done.md"
run_lanes "$MAIN" "$BIN" "no slash done"
assert_line_contains "simple no done bind" "$FIX/wt-mainb" by=- status=-
printf 'branch main\n' >"$REPO/tasks/done/main-done.md"
run_lanes "$MAIN" "$BIN" "main no done"
assert_line_contains "main checkout no done" "$MAIN" by=- '[main]'

echo "detached and missing"

FIX="$TMP/fix-det"
init_repo "$FIX"
git -c user.name=t -c user.email=t@t -C "$REPO" worktree add -q --detach "$FIX/wt-det" HEAD
printf '%s\n' '{"id":"wt-det","status":"in_progress","branch":"x","pr":null}' >"$REPO/tasks/tasks.jsonl"
run_lanes "$MAIN" "$BIN" "detached folder"
assert_line_contains "detached by folder" "$FIX/wt-det" by=folder 'branch=(detached)'

FIX="$TMP/fix-miss"
init_repo "$FIX"
git -c user.name=t -c user.email=t@t -C "$REPO" worktree add -q "$FIX/wt-gone" -b feature/gone
rm -rf "$FIX/wt-gone"
run_lanes "$MAIN" "$BIN" "prunable"
line="$(line_for_path "$FIX/wt-gone")"
case "$line" in *"[missing]"*) ok "prunable tag" ;; *) bad "prunable: $line" ;; esac

echo "registry variants"

FIX="$TMP/fix-noreg"
init_repo "$FIX"
git -c user.name=t -c user.email=t@t -C "$REPO" worktree add -q "$FIX/wt2" -b feature/x
run_lanes "$MAIN" "$BIN" "no registry"
[ "$RC" -eq 0 ] && echo "$OUT" | grep -q 'registry: missing:' && ok "missing registry rc0" || bad "noreg rc=$RC"

FIX="$TMP/fix-badreg"
init_repo "$FIX"
printf '{ bad\n{"id":"ok-task","status":"planned","branch":"feature/x","pr":null}\n' >"$REPO/tasks/tasks.jsonl"
git -c user.name=t -c user.email=t@t -C "$REPO" worktree add -q "$FIX/wt3" -b feature/x
run_lanes "$MAIN" "$BIN" "bad line"
[ "$RC" -eq 0 ] && echo "$OUT" | grep -q 'registry: ok (1 unreadable lines)' && ok "bad line registry" || bad "bad reg"
assert_line_contains "bad reg still binds" "$FIX/wt3" "task=ok-task"

echo "same output cwd"

FIX="$TMP/fix-cwd"
init_repo "$FIX"
git -c user.name=t -c user.email=t@t -C "$REPO" worktree add -q "$FIX/wt-cwd" -b feature/cwd
printf '%s\n' '{"id":"wt-cwd","status":"planned","branch":"feature/cwd","pr":null}' >"$REPO/tasks/tasks.jsonl"
run_lanes "$MAIN" "$BIN" "from main root"
ROOT_OUT="$OUT"
run_lanes "$MAIN/sub" "$BIN" "from subdir"
[ "$OUT" = "$ROOT_OUT" ] && ok "subdir same" || bad "subdir differs"
run_lanes "$FIX/wt-cwd" "$BIN" "from worktree"
[ "$OUT" = "$ROOT_OUT" ] && ok "worktree same" || bad "worktree differs"

echo "orca"

FIX="$TMP/fix-orc0"
init_repo "$FIX"
BIN_NO_ORCA="$TMP/bin-no-orca"
link_tools "$BIN_NO_ORCA" "${BASE_TOOLS[@]}"
run_lanes "$MAIN" "$BIN_NO_ORCA" "orca absent"
echo "$OUT" | grep -q 'orca: not installed' && ok "orca not installed" || bad "orca absent line"

FIX="$TMP/fix-orc1"
init_repo "$FIX"
export ORCA_ARGS_FILE="$TMP/orca-args1"
: >"$ORCA_ARGS_FILE"
export ORCA_STATUS_JSON='{"result":{"runtime":{"reachable":false}}}'
run_lanes "$MAIN" "$BIN" "orca down"
assert_rc0_silent "orca down silent"
echo "$OUT" | grep -q 'orca: not running' && ok "orca down" || bad "orca down missing"
! grep -q 'worktree ps' "$ORCA_ARGS_FILE" && ok "ps not called when down" || bad "ps called: $(cat "$ORCA_ARGS_FILE")"

FIX="$TMP/fix-orc2"
init_repo "$FIX"
WT_ORC="$FIX/wt-orc"
git -c user.name=t -c user.email=t@t -C "$REPO" worktree add -q "$WT_ORC" -b feature/orc
RP="$(cd "$WT_ORC" && pwd -P)"
export ORCA_ARGS_FILE="$TMP/orca-args2"
: >"$ORCA_ARGS_FILE"
export ORCA_STATUS_JSON='{"result":{"runtime":{"reachable":true}}}'
python3 - "$TMP/orc2.json" "$RP" <<'PY'
import json, os, sys
path, rp = sys.argv[1], os.path.realpath(sys.argv[2])
open(path, "w", encoding="utf-8").write(json.dumps({
    "result": {"worktrees": [{"path": rp, "agents": [{"agentType": "claude", "state": "working"}]}]}
}))
PY
export ORCA_PS_JSON="$(cat "$TMP/orc2.json")"
run_lanes "$MAIN" "$BIN" "orca ok"
assert_rc0_silent "orca ok silent"
echo "$OUT" | grep -q 'orca: ok' && ok "orca ok line" || bad "orca ok line missing"
assert_line_contains "orca agent" "$RP" "agent=claude:working"

FIX="$TMP/fix-orc3"
init_repo "$FIX"
export ORCA_ARGS_FILE="$TMP/orca-args3"
export ORCA_STATUS_JSON='{"result":{"runtime":{"reachable":true}}}'
export ORCA_PS_JSON='not-json'
run_lanes "$MAIN" "$BIN" "orca bad ps"
assert_rc0_silent "orca unreadable silent"
echo "$OUT" | grep -q 'orca: unreadable' && ok "orca unreadable" || bad "orca unreadable missing"

FIX="$TMP/fix-orc4"
init_repo "$FIX"
export ORCA_STATUS_JSON='{"result":{"runtime":{"reachable":true}}}'
export ORCA_PS_JSON='{"result":{"truncated":true,"worktrees":[]}}'
run_lanes "$MAIN" "$BIN" "orca truncated"
assert_rc0_silent "orca partial silent"
echo "$OUT" | grep -q 'orca: partial' && ok "orca partial" || bad "orca partial missing"

FIX="$TMP/fix-orc5"
init_repo "$FIX"
export ORCA_ARGS_FILE="$TMP/orca-args5"
export ORCA_STATUS_JSON='{"result":{"runtime":{"reachable":true}}}'
export ORCA_PS_MODE=grandchild
export ORCA_GRANDCHILD_PID_FILE="$TMP/grandchild.pid"
export LANES_ORCA_TIMEOUT=1
START=$(date +%s)
run_lanes "$MAIN" "$BIN" "orca timeout"
END=$(date +%s)
EL=$((END - START))
[ "$EL" -le 4 ] && echo "$OUT" | grep -q 'orca: timed out' && ok "orca timeout ${EL}s" || bad "timeout el=$EL out=$OUT"
if [ -s "$ORCA_GRANDCHILD_PID_FILE" ]; then
  gc="$(cat "$ORCA_GRANDCHILD_PID_FILE")"
  wait_dead=0
  while [ "$wait_dead" -lt 30 ]; do
    if ! kill -0 "$gc" 2>/dev/null; then
      ok "grandchild pid gone"
      wait_dead=99
    else
      wait_dead=$((wait_dead + 1))
      sleep 0.1
    fi
  done
  [ "$wait_dead" -eq 99 ] || bad "grandchild pid $gc still alive"
else
  bad "grandchild pid file missing"
fi
unset LANES_ORCA_TIMEOUT ORCA_PS_MODE ORCA_GRANDCHILD_PID_FILE

FIX="$TMP/fix-orc6"
init_repo "$FIX"
OTHER_WT="/tmp/other-proj-wt-marker"
export ORCA_STATUS_JSON='{"result":{"runtime":{"reachable":true}}}'
python3 - "$TMP/orc6.json" <<'PY'
import json, sys
open(sys.argv[1], "w", encoding="utf-8").write(json.dumps({
    "result": {"worktrees": [{
        "path": "/tmp/other-proj-wt-marker",
        "agents": [{"agentType": "secret", "state": "x"}],
        "prompt": "LEAK_PROMPT",
        "preview": "LEAK_PREVIEW",
        "lastAssistantMessage": "LEAK_MSG",
    }]}
}))
PY
export ORCA_PS_JSON="$(cat "$TMP/orc6.json")"
run_lanes "$MAIN" "$BIN" "orca filter"
! echo "$OUT" | grep -q 'LEAK_' && ! echo "$OUT" | grep -q secret && ok "orca no leak" || bad "orca leaked"

echo "sanitize"

FIX="$TMP/fix-san"
init_repo "$FIX"
git -c user.name=t -c user.email=t@t -C "$REPO" worktree add -q "$FIX/wt-san" -b feature/san
python3 - "$REPO/tasks/tasks.jsonl" <<'PY'
import json, sys
open(sys.argv[1], "w", encoding="utf-8").write(
    json.dumps({"id": "x\u2028y", "status": "planned", "branch": "feature/san", "pr": None}, ensure_ascii=False) + "\n"
)
PY
run_lanes "$MAIN" "$BIN" "sanitize"
line="$(line_for_path "$FIX/wt-san")"
case "$line" in *"task=x_y status=planned"*) ok "sanitize field" ;; *) bad "sanitize: $line" ;; esac
WT_LINES=$(printf '%s\n' "$OUT" | grep -c '^- ')
[ "$WT_LINES" -eq 2 ] && ok "sanitize row count" || bad "sanitize rows=$WT_LINES"

echo "done tag only non-main"

FIX="$TMP/fix-tag"
init_repo "$FIX"
git -c user.name=t -c user.email=t@t -C "$REPO" worktree add -q "$FIX/wt-done" -b feature/done-tag
printf 'feature/done-tag\n' >"$REPO/tasks/done/done-tag.md"
run_lanes "$MAIN" "$BIN" "done tag"
assert_line_contains "wt done tag" "$FIX/wt-done" "[done: worktree remains]"
! line_for_path "$MAIN" | grep -q 'done: worktree' && ok "main no done tag" || bad "main has done tag"

echo "resilience"

FIX="$TMP/fix-res-reg"
init_repo "$FIX"
git -c user.name=t -c user.email=t@t -C "$REPO" worktree add -q "$FIX/wt-res" -b feature/res
python3 - "$REPO/tasks/tasks.jsonl" <<'PY'
import sys
open(sys.argv[1], "wb").write(
    b"\xff\n"
    + b'{"id":"ok-res","status":"planned","branch":"feature/res","pr":null}\n'
)
PY
run_lanes "$MAIN" "$BIN" "registry non-utf8 line"
assert_rc0_silent "registry non-utf8 silent"
[ "$RC" -eq 0 ] && echo "$OUT" | grep -q 'registry: ok (1 unreadable lines)' && ok "registry non-utf8 status" || bad "registry non-utf8 status"
assert_line_contains "registry non-utf8 bind" "$FIX/wt-res" "task=ok-res"

FIX="$TMP/fix-res-done"
init_repo "$FIX"
git -c user.name=t -c user.email=t@t -C "$REPO" worktree add -q "$FIX/wt-rd" -b feature/rd
python3 - "$REPO/tasks/done/rd-hit.md" <<'PY'
import sys
open(sys.argv[1], "wb").write(b"merged feature/rd\xffrest\n")
PY
run_lanes "$MAIN" "$BIN" "done non-utf8"
assert_rc0_silent "done non-utf8 silent"
assert_line_contains "done non-utf8 bind" "$FIX/wt-rd" "by=done-file" "task=rd-hit"

FIX="$TMP/fix-res-id"
init_repo "$FIX"
git -c user.name=t -c user.email=t@t -C "$REPO" worktree add -q "$FIX/wt-id" -b feature/id
printf '%s\n' '{"id":["a"],"status":"planned","branch":"feature/id","pr":null}' \
  '{"id":"good-id","status":"review","branch":"feature/id","pr":2}' >"$REPO/tasks/tasks.jsonl"
run_lanes "$MAIN" "$BIN" "registry bad id"
assert_rc0_silent "registry bad id silent"
echo "$OUT" | grep -q 'registry: ok (1 unreadable lines)' && ok "registry bad id status" || bad "registry bad id status"
assert_line_contains "registry bad id bind" "$FIX/wt-id" "task=good-id"

FIX="$TMP/fix-res-st"
init_repo "$FIX"
export ORCA_STATUS_JSON='[]'
run_lanes "$MAIN" "$BIN" "orca status not object"
assert_rc0_silent "orca status not object silent"
echo "$OUT" | grep -q 'orca: not running' && ok "orca status array" || bad "orca status array"
unset ORCA_STATUS_JSON

FIX="$TMP/fix-res-ps"
init_repo "$FIX"
export ORCA_STATUS_JSON='{"result":{"runtime":{"reachable":true}}}'
export ORCA_PS_JSON='[]'
run_lanes "$MAIN" "$BIN" "orca ps not object"
assert_rc0_silent "orca ps not object silent"
echo "$OUT" | grep -q 'orca: unreadable' && ok "orca ps array" || bad "orca ps array"
unset ORCA_PS_JSON

FIX="$TMP/fix-res-to"
init_repo "$FIX"
export ORCA_STATUS_JSON='{"result":{"runtime":{"reachable":true}}}'
export ORCA_PS_JSON='{"result":{"worktrees":[]}}'
export LANES_ORCA_TIMEOUT=inf
run_lanes "$MAIN" "$BIN" "orca timeout inf"
assert_rc0_silent "orca timeout inf silent"
export LANES_ORCA_TIMEOUT=nan
run_lanes "$MAIN" "$BIN" "orca timeout nan"
assert_rc0_silent "orca timeout nan silent"
unset LANES_ORCA_TIMEOUT ORCA_STATUS_JSON ORCA_PS_JSON

FIX="$TMP/fix-res-cjk"
init_repo "$FIX"
git -c user.name=t -c user.email=t@t -C "$REPO" worktree add -q "$FIX/wt-cjk" -b feature/cjk
printf 'branch feature/cjk.\xe6\xac\xa1\n' >"$REPO/tasks/done/cjk-hit.md"
run_lanes "$MAIN" "$BIN" "done dot cjk suffix"
assert_rc0_silent "done dot cjk silent"
assert_line_contains "done dot cjk hit" "$FIX/wt-cjk" "by=done-file" "task=cjk-hit"

FIX="$TMP/fix-res-dup"
init_repo "$FIX"
WT_DUP="$FIX/wt-duporc"
git -c user.name=t -c user.email=t@t -C "$REPO" worktree add -q "$WT_DUP" -b feature/duporc
RP_DUP="$(cd "$WT_DUP" && pwd -P)"
export ORCA_STATUS_JSON='{"result":{"runtime":{"reachable":true}}}'
python3 - "$TMP/duporc.json" "$RP_DUP" <<'PY'
import json, os, sys
rp = sys.argv[2]
open(sys.argv[1], "w", encoding="utf-8").write(json.dumps({
    "result": {"worktrees": [
        {"path": rp, "agents": [{"agentType": "first", "state": "a"}]},
        {"path": rp, "agents": []},
    ]}
}))
PY
export ORCA_PS_JSON="$(cat "$TMP/duporc.json")"
run_lanes "$MAIN" "$BIN" "orca dup path"
assert_rc0_silent "orca dup path silent"
assert_line_contains "orca dup agents" "$WT_DUP" "agent=first:a"
unset ORCA_PS_JSON ORCA_STATUS_JSON

FIX="$TMP/fix-res-exec"
init_repo "$FIX"
BIN_BAD_ORCA="$TMP/bin-bad-orca"
link_tools "$BIN_BAD_ORCA" "${BASE_TOOLS[@]}"
printf 'not-a-valid-executable\n' >"$BIN_BAD_ORCA/orca"
chmod +x "$BIN_BAD_ORCA/orca"
run_lanes "$MAIN" "$BIN_BAD_ORCA" "orca exec error"
assert_rc0_silent "orca exec error silent"
echo "$OUT" | grep -q 'orca: not running\|orca: not installed' && ok "orca exec error status" || bad "orca exec error: $OUT"

echo "bind done precedence"

FIX="$TMP/fix-pre-a"
init_repo "$FIX"
git -c user.name=t -c user.email=t@t -C "$REPO" worktree add -q "$FIX/wt-pre" -b feature/pre
printf '%s\n' '{"id":"by-branch","status":"in_progress","branch":"feature/pre","pr":1}' >"$REPO/tasks/tasks.jsonl"
printf 'merged feature/pre\n' >"$REPO/tasks/done/pre-done.md"
run_lanes "$MAIN" "$BIN" "done name branch first"
assert_line_contains "branch beats done-file" "$FIX/wt-pre" "by=branch" "task=by-branch"

FIX="$TMP/fix-pre-b"
init_repo "$FIX"
git -c user.name=t -c user.email=t@t -C "$REPO" worktree add -q "$FIX/wt-pre2" -b feature/pre2
printf '%s\n' '{"id":"wt-pre2","status":"review","branch":"feature/wrong","pr":3}' >"$REPO/tasks/tasks.jsonl"
printf 'merged feature/pre2\n' >"$REPO/tasks/done/pre2-done.md"
run_lanes "$MAIN" "$BIN" "done name folder first"
assert_line_contains "folder beats done-file" "$FIX/wt-pre2" "by=folder" "task=wt-pre2"

FIX="$TMP/fix-pre-c"
init_repo "$FIX"
git -c user.name=t -c user.email=t@t -C "$REPO" worktree add -q "$FIX/wt-dupf" -b feature/dupf
printf '%s\n' \
  '{"id":"wt-dupf","status":"planned","branch":"feature/dupf","pr":1}' \
  '{"id":"other","status":"review","branch":"feature/dupf","pr":2}' \
  >"$REPO/tasks/tasks.jsonl"
run_lanes "$MAIN" "$BIN" "dup branch folder id"
assert_line_contains "dup branch not folder" "$FIX/wt-dupf" "task=?" "status=?" "by=branch"

FIX="$TMP/fix-pre-d"
init_repo "$FIX"
git -c user.name=t -c user.email=t@t -C "$REPO" worktree add -q "$FIX/wt-2done" -b feature/twodone
printf 'one feature/twodone\n' >"$REPO/tasks/done/a.md"
printf 'two feature/twodone\n' >"$REPO/tasks/done/b.md"
run_lanes "$MAIN" "$BIN" "two done files"
assert_line_contains "two done ambiguous" "$FIX/wt-2done" "task=?" "status=?" "by=done-file"

FIX="$TMP/fix-pre-e"
init_repo "$FIX"
printf '%s\n' '{"id":"main","status":"done","branch":"main","pr":99}' >"$REPO/tasks/tasks.jsonl"
printf 'main branch main\n' >"$REPO/tasks/done/main-row.md"
run_lanes "$MAIN" "$BIN" "main done no tag"
assert_line_contains "main done status" "$MAIN" "status=done" "[main]"
! line_for_path "$MAIN" | grep -q 'done: worktree' && ok "main done no worktree tag" || bad "main got worktree tag"

echo "orca extras"

FIX="$TMP/fix-orc-st"
init_repo "$FIX"
export ORCA_ARGS_FILE="$TMP/orca-args-st"
: >"$ORCA_ARGS_FILE"
export ORCA_STATUS_MODE=hang
export LANES_ORCA_TIMEOUT=1
START=$(date +%s)
run_lanes "$MAIN" "$BIN" "orca status timeout"
END=$(date +%s)
EL=$((END - START))
unset ORCA_STATUS_MODE LANES_ORCA_TIMEOUT
assert_rc0_silent "orca status timeout silent"
[ "$EL" -le 4 ] && echo "$OUT" | grep -q 'orca: timed out' && ok "orca status timeout ${EL}s" || bad "status timeout el=$EL"

FIX="$TMP/fix-orc-own"
init_repo "$FIX"
WT_OWN="$FIX/wt-own"
git -c user.name=t -c user.email=t@t -C "$REPO" worktree add -q "$WT_OWN" -b feature/own
RP_OWN="$(cd "$WT_OWN" && pwd -P)"
export ORCA_STATUS_JSON='{"result":{"runtime":{"reachable":true}}}'
python3 - "$TMP/orc-own.json" "$RP_OWN" <<'PY'
import json, os, sys
rp = sys.argv[2]
open(sys.argv[1], "w", encoding="utf-8").write(json.dumps({
    "result": {"worktrees": [{
        "path": rp,
        "agents": [{"agentType": "lane", "state": "on"}],
        "prompt": "LEAK_PROMPT",
        "preview": "LEAK_PREVIEW",
        "lastAssistantMessage": "LEAK_MSG",
    }]}
}))
PY
export ORCA_PS_JSON="$(cat "$TMP/orc-own.json")"
run_lanes "$MAIN" "$BIN" "orca own wt filter"
assert_rc0_silent "orca own wt silent"
! echo "$OUT" | grep -q 'LEAK_' && ok "orca own stdout no leak" || bad "orca own stdout leaked"
assert_line_lacks "orca own line no leak" "$WT_OWN" "LEAK"

FIX="$TMP/fix-orc-san"
init_repo "$FIX"
git -c user.name=t -c user.email=t@t -C "$REPO" worktree add -q "$FIX/wt-osan" -b feature/osan
RP_OSAN="$(cd "$FIX/wt-osan" && pwd -P)"
export ORCA_STATUS_JSON='{"result":{"runtime":{"reachable":true}}}'
python3 - "$TMP/orc-san.json" "$RP_OSAN" <<'PY'
import json, sys
rp = sys.argv[2]
open(sys.argv[1], "w", encoding="utf-8").write(json.dumps({
    "result": {"worktrees": [{
        "path": rp,
        "agents": [{"agentType": "a\nb", "state": "c\td"}],
    }]}
}))
PY
export ORCA_PS_JSON="$(cat "$TMP/orc-san.json")"
run_lanes "$MAIN" "$BIN" "orca agent sanitize"
assert_rc0_silent "orca agent sanitize silent"
line="$(line_for_path "$FIX/wt-osan")"
case "$line" in *"agent=a_b:c_d"*) ok "orca agent one line" ;; *) bad "orca agent line: $line" ;; esac
unset ORCA_PS_JSON ORCA_STATUS_JSON

FIX="$TMP/fix-reg-san"
init_repo "$FIX"
git -c user.name=t -c user.email=t@t -C "$REPO" worktree add -q "$FIX/wt-rsan" -b feature/rsan
python3 - "$REPO/tasks/tasks.jsonl" <<'PY'
import json, sys
obj = {"id": "i\nd", "status": "plan\nned", "branch": "feature/rsan", "pr": None}
open(sys.argv[1], "w", encoding="utf-8").write(json.dumps(obj, ensure_ascii=False) + "\n")
PY
run_lanes "$MAIN" "$BIN" "registry field sanitize"
assert_rc0_silent "registry field sanitize silent"
line="$(line_for_path "$FIX/wt-rsan")"
case "$line" in *"task=i_d status=plan_ned"*) ok "registry fields one line" ;; *) bad "registry san line: $line" ;; esac

FIX="$TMP/fix-san-c1"
init_repo "$FIX"
git -c user.name=t -c user.email=t@t -C "$REPO" worktree add -q "$FIX/wt-c1" -b feature/c1
python3 - "$REPO/tasks/tasks.jsonl" <<'PY'
import sys
open(sys.argv[1], "w", encoding="utf-8").write(
    '{"id":"a\u0085b","status":"planned","branch":"feature/c1","pr":null}\n'
)
PY
run_lanes "$MAIN" "$BIN" "sanitize c1"
line="$(line_for_path "$FIX/wt-c1")"
case "$line" in *"task=a_b"*) ok "sanitize c1 field" ;; *) bad "sanitize c1: $line" ;; esac

FIX="$TMP/fix-u2028"
init_repo "$FIX"
WT_REAL="$FIX/wt-norm"
git -c user.name=t -c user.email=t@t -C "$REPO" worktree add -q "$WT_REAL" -b feature/u2028
RP_REAL="$(cd "$WT_REAL" && pwd -P)"
export LANES_U2028_FROM="$RP_REAL"
export LANES_U2028_TO="${RP_REAL%/wt-norm}/$(printf 'wt\xe2\x80\xa8suffix')"
GIT_REAL="$(command -v git)"
BIN28="$TMP/bin28"
link_tools "$BIN28" "${BASE_TOOLS[@]}"
rm -f "$BIN28/git"
ln -sf "$BIN/orca" "$BIN28/orca"
cat >"$BIN28/git" <<EOF
#!/usr/bin/env bash
real_git='$GIT_REAL'
if [ "\$1" = worktree ] && [ "\$2" = list ]; then
  "\$real_git" "\$@" | python3 -c '
import os, sys
frm = os.environ["LANES_U2028_FROM"]
to = os.environ["LANES_U2028_TO"]
for line in sys.stdin:
    if line.startswith("worktree ") and frm in line:
        line = line.replace(frm, to, 1)
    sys.stdout.write(line)
'
else
  "\$real_git" "\$@"
fi
EOF
chmod +x "$BIN28/git"
run_lanes "$MAIN" "$BIN28" "path u2028"
assert_rc0_silent "path u2028 silent"
line="$(echo "$OUT" | awk '/wt suffix/ && /^- / { print }' | head -1)"
case "$line" in *"wt suffix"*) ok "path u2028 sanitized" ;; *) bad "path u2028 line: $line" ;; esac
n="$(echo "$OUT" | awk '/wt suffix/ && /^- / { c++ } END { print c+0 }')"
[ "$n" -eq 1 ] && ok "path u2028 one line" || bad "path u2028 count=$n"

FIX="$TMP/fix-dup-ag"
init_repo "$FIX"
WT_DAG="$FIX/wt-dupag"
git -c user.name=t -c user.email=t@t -C "$REPO" worktree add -q "$WT_DAG" -b feature/dupag
RP_DAG="$(cd "$WT_DAG" && pwd -P)"
export ORCA_STATUS_JSON='{"result":{"runtime":{"reachable":true}}}'
python3 - "$TMP/dupag.json" "$RP_DAG" <<'PY'
import json, sys
rp = sys.argv[2]
open(sys.argv[1], "w", encoding="utf-8").write(json.dumps({
    "result": {"worktrees": [
        {"path": rp, "agents": [{"agentType": "first", "state": "a"}]},
        {"path": rp, "agents": [{"agentType": "second", "state": "b"}]},
    ]}
}))
PY
export ORCA_PS_JSON="$(cat "$TMP/dupag.json")"
run_lanes "$MAIN" "$BIN" "orca dup agents merge"
assert_rc0_silent "orca dup agents merge silent"
assert_line_contains "orca dup agents merge" "$WT_DAG" "agent=first:a,second:b"
unset ORCA_PS_JSON ORCA_STATUS_JSON

FIX="$TMP/fix-main-repo-id"
init_repo "$FIX"
printf '%s\n' '{"id":"repo","status":"in_progress","branch":"feature/other","pr":null}' >"$REPO/tasks/tasks.jsonl"
run_lanes "$MAIN" "$BIN" "main folder id skip"
assert_line_contains "main folder id skip" "$MAIN" "task=-" "by=-"

echo "header and registry order"

FIX="$TMP/fix-head"
init_repo "$FIX"
git -c user.name=t -c user.email=t@t -C "$REPO" worktree add -q "$FIX/wt-head" -b feature/head
printf '%s\n' \
  '{"id":"dup-id","status":"review","branch":"feature/head","pr":1}' \
  '{"id":"dup-id","status":"planned","branch":"feature/head","pr":2}' \
  >"$REPO/tasks/tasks.jsonl"
run_lanes "$MAIN" "$BIN" "header count"
echo "$OUT" | grep -q 'lanes: 2 worktrees' && ok "lanes worktree count" || bad "header: $OUT"
assert_line_contains "dup id first row" "$FIX/wt-head" task=dup-id status=review pr=1

FIX="$TMP/fix-orc0-timeout"
init_repo "$FIX"
export LANES_ORCA_TIMEOUT=0
export ORCA_PS_MODE=slow
export ORCA_STATUS_JSON='{"result":{"runtime":{"reachable":true}}}'
export ORCA_PS_JSON='{"result":{"worktrees":[]}}'
run_lanes "$MAIN" "$BIN" "orca timeout zero default"
assert_rc0_silent "orca timeout zero silent"
echo "$OUT" | grep -q 'orca: ok' && ok "orca timeout zero uses default" || bad "timeout zero: $OUT"
unset LANES_ORCA_TIMEOUT ORCA_PS_MODE ORCA_STATUS_JSON ORCA_PS_JSON

echo "field spoof and bidi"

FIX="$TMP/fix-spoof"
init_repo "$FIX"
git -c user.name=t -c user.email=t@t -C "$REPO" worktree add -q "$FIX/wt-spoof" -b feature/spoof
python3 - "$REPO/tasks/tasks.jsonl" <<'PY'
import json, sys
obj = {
    "id": "t1 status=done, branch=main [main]",
    "status": "planned",
    "branch": "feature/spoof",
    "pr": None,
}
open(sys.argv[1], "w", encoding="utf-8").write(json.dumps(obj) + "\n")
PY
run_lanes "$MAIN" "$BIN" "registry spoof id"
assert_line_contains "spoof id escaped" "$FIX/wt-spoof" "task=t1_status_done_branch_main_main_ status=planned"
assert_line_lacks "spoof id no bracket main" "$FIX/wt-spoof" "[main]"

FIX="$TMP/fix-orca-deep-status"
init_repo "$FIX"
python3 - "$TMP/orca-deep-status.txt" <<'PY'
import sys
open(sys.argv[1], "w", encoding="utf-8").write("[" * 50000)
PY
export ORCA_STATUS_JSON="$(cat "$TMP/orca-deep-status.txt")"
run_lanes "$MAIN" "$BIN" "orca deep status json"
assert_rc0_silent "orca deep status silent"
echo "$OUT" | grep -q 'orca: not running' && ok "orca deep status not running" || bad "orca deep status: $OUT"
unset ORCA_STATUS_JSON

FIX="$TMP/fix-orca-deep-ps"
init_repo "$FIX"
python3 - "$TMP/orca-deep-ps.txt" <<'PY'
import sys
open(sys.argv[1], "w", encoding="utf-8").write("[" * 50000)
PY
export ORCA_STATUS_JSON='{"result":{"runtime":{"reachable":true}}}'
export ORCA_PS_JSON="$(cat "$TMP/orca-deep-ps.txt")"
run_lanes "$MAIN" "$BIN" "orca deep ps json"
assert_rc0_silent "orca deep ps silent"
echo "$OUT" | grep -q 'orca: unreadable' && ok "orca deep ps unreadable" || bad "orca deep ps: $OUT"
unset ORCA_STATUS_JSON ORCA_PS_JSON

FIX="$TMP/fix-bidi"
init_repo "$FIX"
BIDI=$'\xe2\x80\xae'
git -c user.name=t -c user.email=t@t -C "$REPO" worktree add -q "$FIX/wt-bidi" -b "feature/bidi${BIDI}tail"
WT_BIDI="$FIX/wt-bidi"
RP_BIDI="$(cd "$WT_BIDI" && pwd -P)"
export ORCA_STATUS_JSON='{"result":{"runtime":{"reachable":true}}}'
python3 - "$TMP/bidi.json" "$RP_BIDI" "$BIDI" <<'PY'
import json, sys
rp, bidi = sys.argv[2], sys.argv[3]
open(sys.argv[1], "w", encoding="utf-8").write(json.dumps({
    "result": {"worktrees": [{
        "path": rp,
        "agents": [{"agentType": "lane%sx" % bidi, "state": "on"}],
    }]}
}, ensure_ascii=False))
PY
export ORCA_PS_JSON="$(cat "$TMP/bidi.json")"
run_lanes "$MAIN" "$BIN" "bidi strip"
assert_rc0_silent "bidi silent"
! printf '%s' "$OUT" | grep -q $'\xe2\x80\xae' && ok "bidi absent in output" || bad "bidi leaked"
unset ORCA_PS_JSON ORCA_STATUS_JSON

echo "done dir and json errors"

FIX="$TMP/fix-done-ro"
init_repo "$FIX"
git -c user.name=t -c user.email=t@t -C "$REPO" worktree add -q "$FIX/wt-dro" -b feature/dro
if [ "$(id -u)" -eq 0 ]; then
  ok "done unreadable skipped (root)"
else
  chmod 000 "$REPO/tasks/done"
  run_lanes "$MAIN" "$BIN" "done dir unreadable"
  chmod 700 "$REPO/tasks/done"
  assert_rc0_silent "done dir unreadable silent"
  echo "$OUT" | grep -q 'lanes: 2 worktrees' && ok "done unreadable still lists" || bad "done unreadable: $OUT"
fi

FIX="$TMP/fix-deep-json"
init_repo "$FIX"
git -c user.name=t -c user.email=t@t -C "$REPO" worktree add -q "$FIX/wt-dj" -b feature/dj
python3 - "$REPO/tasks/tasks.jsonl" <<'PY'
import sys
n = 135000
line = ("[" * n) + "0" + ("]" * n) + "\n"
with open(sys.argv[1], "w", encoding="utf-8") as fp:
    fp.write(line)
    fp.write('{"id":"ok-deep","status":"planned","branch":"feature/dj","pr":null}\n')
PY
run_lanes "$MAIN" "$BIN" "registry deep json"
assert_rc0_silent "registry deep json silent"
echo "$OUT" | grep -q 'registry: ok (1 unreadable lines)' && ok "registry deep json status" || bad "deep json registry"
assert_line_contains "registry deep json bind" "$FIX/wt-dj" task=ok-deep

echo "read-only"

FIX="$TMP/fix-ro"
init_repo "$FIX"
git -c user.name=t -c user.email=t@t -C "$REPO" worktree add -q "$FIX/wt-ro" -b feature/ro
git -c user.name=t -c user.email=t@t -C "$REPO" worktree add -q "$FIX/wt-gone-ro" -b feature/gone-ro
rm -rf "$FIX/wt-gone-ro"
printf '%s\n' '{"id":"wt-ro","status":"planned","branch":"feature/ro","pr":null}' >"$REPO/tasks/tasks.jsonl"
SNAP_L="$TMP/ro.list" SNAP_H="$TMP/ro.hash"
write_tree_inventory "$REPO" "$SNAP_L" "$SNAP_H"
BEFORE_WT="$TMP/wt-before.porcelain"
AFTER_WT="$TMP/wt-after.porcelain"
git -c user.name=t -c user.email=t@t -C "$REPO" worktree list --porcelain >"$BEFORE_WT"
GH_HIT="$TMP/gh-hit"
BIN_RO="$TMP/bin-ro"
link_tools "$BIN_RO" "${BASE_TOOLS[@]}"
ln -sf "$BIN/orca" "$BIN_RO/orca"
printf '#!/usr/bin/env bash\necho gh >>%s\n' "$GH_HIT" >"$BIN_RO/gh"
chmod +x "$BIN_RO/gh"
: >"$GH_HIT"
ERR="$TMP/err-ro"
OUT="$(cd "$MAIN" && env PATH="$BIN_RO" bash "$LANES" 2>"$ERR")"
RC=$?
git -c user.name=t -c user.email=t@t -C "$REPO" worktree list --porcelain >"$AFTER_WT"
[ "$RC" -eq 0 ] && [ ! -s "$ERR" ] && ok "readonly rc0 silent" || bad "readonly rc=$RC err=$(cat "$ERR")"
diff -q "$BEFORE_WT" "$AFTER_WT" >/dev/null 2>&1 && ok "readonly porcelain unchanged" || bad "porcelain changed"
[ ! -s "$GH_HIT" ] && ok "readonly gh not called" || bad "gh was called: $(cat "$GH_HIT")"
assert_tree_unchanged "$REPO" "repo" "$SNAP_L" "$SNAP_H"

echo
printf 'passed %d, failed %d\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
