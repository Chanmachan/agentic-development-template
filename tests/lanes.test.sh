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
      wait
      exit 0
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
printf 'x feature/foo/x y\n' >"$REPO/tasks/done/nope2.md"
printf 'x feature/foo.md y\n' >"$REPO/tasks/done/nope3.md"
run_lanes "$MAIN" "$BIN" "partial"
assert_line_contains "foo-bar skip" "$FIX/wt-foo" "by=-"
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
echo "$OUT" | grep -q 'orca: not running' && ok "orca down"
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
echo "$OUT" | grep -q 'orca: ok' && ok "orca ok line"
assert_line_contains "orca agent" "$RP" "agent=claude:working"

FIX="$TMP/fix-orc3"
init_repo "$FIX"
export ORCA_ARGS_FILE="$TMP/orca-args3"
export ORCA_STATUS_JSON='{"result":{"runtime":{"reachable":true}}}'
export ORCA_PS_JSON='not-json'
run_lanes "$MAIN" "$BIN" "orca bad ps"
echo "$OUT" | grep -q 'orca: unreadable' && ok "orca unreadable"

FIX="$TMP/fix-orc4"
init_repo "$FIX"
export ORCA_STATUS_JSON='{"result":{"runtime":{"reachable":true}}}'
export ORCA_PS_JSON='{"result":{"truncated":true,"worktrees":[]}}'
run_lanes "$MAIN" "$BIN" "orca truncated"
echo "$OUT" | grep -q 'orca: partial' && ok "orca partial"

FIX="$TMP/fix-orc5"
init_repo "$FIX"
export ORCA_ARGS_FILE="$TMP/orca-args5"
export ORCA_STATUS_JSON='{"result":{"runtime":{"reachable":true}}}'
export ORCA_PS_MODE=grandchild
export LANES_ORCA_TIMEOUT=1
START=$(date +%s)
run_lanes "$MAIN" "$BIN" "orca timeout"
END=$(date +%s)
EL=$((END - START))
[ "$EL" -le 8 ] && echo "$OUT" | grep -q 'orca: timed out' && ok "orca timeout ${EL}s" || bad "timeout el=$EL out=$OUT"
unset LANES_ORCA_TIMEOUT ORCA_PS_MODE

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
case "$line" in *"task=x y status=planned"*) ok "sanitize field" ;; *) bad "sanitize: $line" ;; esac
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

echo "read-only"

FIX="$TMP/fix-ro"
init_repo "$FIX"
git -c user.name=t -c user.email=t@t -C "$REPO" worktree add -q "$FIX/wt-ro" -b feature/ro
printf '%s\n' '{"id":"wt-ro","status":"planned","branch":"feature/ro","pr":null}' >"$REPO/tasks/tasks.jsonl"
SNAP_L="$TMP/ro.list" SNAP_H="$TMP/ro.hash"
write_tree_inventory "$REPO" "$SNAP_L" "$SNAP_H"
run_lanes "$MAIN" "$BIN" "readonly"
assert_tree_unchanged "$REPO" "repo" "$SNAP_L" "$SNAP_H"

echo
printf 'passed %d, failed %d\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]