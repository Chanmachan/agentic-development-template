#!/usr/bin/env bash
set -uo pipefail
unset SUGGEST_COMPACT_THRESHOLD SUGGEST_COMPACT_THRESHOLD_2 SUGGEST_COMPACT_WINDOW HOOK_PROFILE CLAUDE_CONFIG_DIR GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
NODE="${NODE:-node}"
CTX_NOW="$REPO_ROOT/scripts/ctx-now.mjs"
HOOK="$REPO_ROOT/.claude/hooks/suggest-compact.mjs"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
export HOME="$TMP/isolated-home"
export CLAUDE_CONFIG_DIR="$TMP/isolated-claude"
mkdir -p "$HOME" "$CLAUDE_CONFIG_DIR"

PASS=0
FAIL=0
ok()  { printf '  \033[32mPASS\033[0m %s\n' "$1"; PASS=$((PASS + 1)); }
bad() { printf '  \033[31mFAIL\033[0m %s\n' "$1"; FAIL=$((FAIL + 1)); }

usage_line() {
  printf '{"type":"assistant"%s,"message":{"usage":{"input_tokens":%s,"cache_read_input_tokens":%s,"cache_creation_input_tokens":%s}}}\n' \
    "${4:-}" "$1" "$2" "$3"
}

usage_line_iters() {
  printf '{"type":"assistant","message":{"usage":{"input_tokens":%s,"cache_read_input_tokens":%s,"cache_creation_input_tokens":%s,"iterations":%s}}}\n' \
    "$1" "$2" "$3" "$4"
}

filler_line() {
  printf '{"type":"user","message":{"content":"%s"}}\n' "$(head -c "$1" /dev/zero | tr '\0' 'x')"
}

run_ctx() {
  OUT="$(cd "$1" && "$NODE" "$CTX_NOW" 2>/dev/null)"
  RC=$?
  [ "$RC" -eq 0 ] || bad "ctx-now rc=$RC cwd=$1"
}

write_session() {
  local file="$1"
  shift
  printf '%s\n' "$@" >"$file"
}

wt_paths() {
  git -C "$1" worktree list --porcelain | awk '/^worktree / { sub(/^worktree /, ""); print }'
}

setup_repo_fixture() {
  FIX="$1"
  export CLAUDE_CONFIG_DIR="$FIX/claude"
  mkdir -p "$CLAUDE_CONFIG_DIR/sessions" "$CLAUDE_CONFIG_DIR/projects/p"
  REPO="$FIX/repo"
  git -c user.name=t -c user.email=t@t init -q "$REPO"
  git -c user.name=t -c user.email=t@t -C "$REPO" commit -q --allow-empty -m init
  git -c user.name=t -c user.email=t@t -C "$REPO" worktree add -q "$FIX/repo-wt/lane" -b lane
  mkdir -p "$FIX/repo-other" "$FIX/repo/sub" "$FIX/repo-wt"
}

write_transcript() {
  local sid="$1"
  shift
  local dest="$CLAUDE_CONFIG_DIR/projects/p/${sid}.jsonl"
  : >"$dest"
  for line in "$@"; do
    printf '%s\n' "$line" >>"$dest"
  done
}

band_from_hook() {
  if echo "$OUT" | grep -q 'band 2 of 2'; then echo 2
  elif echo "$OUT" | grep -q 'band 1 of 2'; then echo 1
  else echo 0
  fi
}

run_hook_transcript() {
  OUT="$(printf '{"transcript_path":"%s"}' "$1" | HOOK_PROFILE=strict "$NODE" "$HOOK" 2>/dev/null)"
  RC=$?
}

parity_case() {
  local label="$1"
  local tokens_line="$2"
  local expected_band="$3"
  local sid="${4:-parity-sid}"
  eval "$tokens_line" >"$TMP/parity.jsonl"
  run_hook_transcript "$TMP/parity.jsonl"
  local hb
  hb="$(band_from_hook)"
  [ "$RC" -eq 0 ] && [ "$hb" = "$expected_band" ] && ok "$label hook band $expected_band" \
    || bad "$label hook expected band $expected_band got $hb rc=$RC out=$OUT"

  FIX_P="$(mktemp -d "$TMP/parity.XXXXXX")"
  setup_repo_fixture "$FIX_P"
  local repo_root
  repo_root="$(wt_paths "$REPO" | head -1)"
  write_session "$CLAUDE_CONFIG_DIR/sessions/${sid}.json" \
    "{\"pid\":$$,\"sessionId\":\"$sid\",\"cwd\":\"$repo_root\",\"status\":\"busy\"}"
  cp "$TMP/parity.jsonl" "$CLAUDE_CONFIG_DIR/projects/p/${sid}.jsonl"
  run_ctx "$repo_root"
  [ "$RC" -eq 0 ] || bad "$label ctx-now rc=$RC"
  local cb
  cb="$(echo "$OUT" | grep "^[0-9?]" | sed -n 's/.* band=\([0-2?]\) .*/\1/p' | head -1)"
  [ "$cb" = "$expected_band" ] && ok "$label ctx-now band $expected_band" \
    || bad "$label ctx-now expected band $expected_band got $cb out=$OUT"
}

echo "ctx-now basics"

OUT="$(cd "$TMP" && "$NODE" "$CTX_NOW" 2>/dev/null)"; RC=$?
[ "$RC" -eq 0 ] && [ "$OUT" = "ctx-now: cannot read: git worktree list failed (not in a git repository?)" ] \
  && ok "outside git -> fixed message" || bad "outside git rc=$RC out=$OUT"

FIX1="$TMP/fix1"
setup_repo_fixture "$FIX1"
run_ctx "$(wt_paths "$REPO" | head -1)"
[ "$RC" -eq 0 ] && [ "$OUT" = "ctx-now: 0 live session(s), thresholds 200000 / 280000" ] \
  && ok "0 sessions -> header only" || bad "0 sessions out=$OUT"

export SUGGEST_COMPACT_WINDOW=1000000
run_ctx "$(wt_paths "$REPO" | head -1)"
[ "$RC" -eq 0 ] && [ "$OUT" = "ctx-now: 0 live session(s), thresholds 700000 / 850000" ] \
  && ok "0 sessions window thresholds" || bad "0 sessions window out=$OUT"
unset SUGGEST_COMPACT_WINDOW

rm -rf "$CLAUDE_CONFIG_DIR/sessions"
run_ctx "$REPO"
[ "$RC" -eq 0 ] && [ "$OUT" = "ctx-now: cannot read: no sessions directory in the Claude config directory" ] \
  && ok "no sessions dir" || bad "no sessions dir out=$OUT"

echo "worktree filtering and dirs"

FIX2="$TMP/fix2"
setup_repo_fixture "$FIX2"
ROOT_WT=""
LANE_WT=""
while IFS= read -r p; do
  [ -z "$p" ] && continue
  [ -z "$ROOT_WT" ] && ROOT_WT="$p"
  case "$p" in */repo-wt/lane) LANE_WT="$p" ;; esac
done < <(wt_paths "$REPO")
SUB="${ROOT_WT}/sub"
OTHER="${FIX2}/repo-other"
OTHER_WT_PARENT="${FIX2}/repo-wt"
SID_MAIN="aaaaaaaa11111111111111111111111"
SID_SUB="bbbbbbbb22222222222222222222222"
SID_LANE="cccccccc33333333333333333333333"
write_session "$CLAUDE_CONFIG_DIR/sessions/a.json" \
  "{\"pid\":$$,\"sessionId\":\"$SID_MAIN\",\"cwd\":\"$ROOT_WT\",\"status\":\"busy\",\"name\":\"main\"}"
write_session "$CLAUDE_CONFIG_DIR/sessions/b.json" \
  "{\"pid\":$$,\"sessionId\":\"$SID_SUB\",\"cwd\":\"$SUB\",\"status\":\"idle\",\"name\":\"sub\"}"
write_session "$CLAUDE_CONFIG_DIR/sessions/c.json" \
  "{\"pid\":$$,\"sessionId\":\"$SID_LANE\",\"cwd\":\"$LANE_WT\",\"status\":\"busy\",\"name\":\"lane\"}"
write_session "$CLAUDE_CONFIG_DIR/sessions/d.json" \
  "{\"pid\":$$,\"sessionId\":\"dddddddd44444444444444444444444\",\"cwd\":\"$OTHER\",\"status\":\"busy\",\"name\":\"other\"}"
write_session "$CLAUDE_CONFIG_DIR/sessions/e.json" \
  "{\"pid\":$$,\"sessionId\":\"eeeeeeee55555555555555555555555\",\"cwd\":\"$OTHER_WT_PARENT\",\"status\":\"busy\",\"name\":\"parent\"}"
for s in "$SID_MAIN" "$SID_SUB" "$SID_LANE"; do
  usage_line 0 1000 0 >"$CLAUDE_CONFIG_DIR/projects/p/${s}.jsonl"
done
usage_line 0 1000 0 >"$CLAUDE_CONFIG_DIR/projects/p/dddddddd44444444444444444444444.jsonl"
usage_line 0 1000 0 >"$CLAUDE_CONFIG_DIR/projects/p/eeeeeeee55555555555555555555555.jsonl"

run_ctx "$ROOT_WT"
[ "$RC" -eq 0 ] || bad "filter rc=$RC"
echo "$OUT" | grep -q 'session=aaaaaaaa' && echo "$OUT" | grep -q 'session=bbbbbbbb' \
  && echo "$OUT" | grep -q 'session=cccccccc' && ok "three in-repo sessions listed" \
  || bad "missing expected sessions out=$OUT"
echo "$OUT" | grep -q 'dddddddd' && bad "repo-other must not appear" || ok "repo-other excluded"
echo "$OUT" | grep -q 'eeeeeeee' && bad "repo-wt parent must not appear" || ok "repo-wt parent excluded"
echo "$OUT" | grep -q 'dir=repo name=main' && ok "dir repo for main" || bad "dir main out=$OUT"
echo "$OUT" | grep -q 'dir=repo name=sub' && ok "dir repo for sub path" || bad "dir sub out=$OUT"
echo "$OUT" | grep -q 'dir=lane name=lane' && ok "dir lane for lane" || bad "dir lane out=$OUT"
EXPECTED_LINE="1000 band=0 session=aaaaaaaa pid=$$ status=busy dir=repo name=main"
echo "$OUT" | grep -qxF "$EXPECTED_LINE" && ok "exact main line" || bad "exact line want=$EXPECTED_LINE out=$OUT"

run_ctx "$LANE_WT"
echo "$OUT" | grep -q 'session=aaaaaaaa' && ok "from lane still sees repo session" \
  || bad "from lane out=$OUT"

echo "nested worktree deepest dir"

FIX3="$TMP/fix3"
setup_repo_fixture "$FIX3"
ROOT3="$(wt_paths "$REPO" | head -1)"
NEST="$ROOT3/nested"
git -c user.name=t -c user.email=t@t -C "$REPO" worktree add -q "$NEST" -b nested
SID_N="nested1111111111111111111111111"
write_session "$CLAUDE_CONFIG_DIR/sessions/n.json" \
  "{\"pid\":$$,\"sessionId\":\"$SID_N\",\"cwd\":\"$NEST\",\"status\":\"busy\"}"
usage_line 0 5000 0 >"$CLAUDE_CONFIG_DIR/projects/p/${SID_N}.jsonl"
run_ctx "$NEST"
echo "$OUT" | grep -q 'dir=nested' && ok "nested dir basename" || bad "nested dir out=$OUT"

echo "symlink cwd"

FIX4="$TMP/fix4"
setup_repo_fixture "$FIX4"
ROOT4="$(wt_paths "$REPO" | head -1)"
mkdir -p "$FIX4/links"
ln -s "$ROOT4" "$FIX4/links/repo-link"
SID_L="symlink111111111111111111111111"
write_session "$CLAUDE_CONFIG_DIR/sessions/sy.json" \
  "{\"pid\":$$,\"sessionId\":\"$SID_L\",\"cwd\":\"$FIX4/links/repo-link\",\"status\":\"busy\"}"
usage_line 0 8000 0 >"$CLAUDE_CONFIG_DIR/projects/p/${SID_L}.jsonl"
run_ctx "$ROOT4"
echo "$OUT" | grep -q 'session=symlink1' && ok "symlink cwd matches" || bad "symlink out=$OUT"

echo "pid alive/dead"

FIX5="$TMP/fix5"
setup_repo_fixture "$FIX5"
ROOT5="$(wt_paths "$REPO" | head -1)"
true & DEAD=$!
wait "$DEAD"
write_session "$CLAUDE_CONFIG_DIR/sessions/dead.json" \
  "{\"pid\":$DEAD,\"sessionId\":\"dead00001111111111111111111111\",\"cwd\":\"$ROOT5\"}"
if [ "$(id -u)" -eq 0 ]; then
  ok "pid 1 skipped (root)"
else
  write_session "$CLAUDE_CONFIG_DIR/sessions/init.json" \
    "{\"pid\":1,\"sessionId\":\"init00001111111111111111111111\",\"cwd\":\"$ROOT5\",\"status\":\"busy\"}"
  usage_line 0 100 0 >"$CLAUDE_CONFIG_DIR/projects/p/init00001111111111111111111111.jsonl"
fi
run_ctx "$ROOT5"
echo "$OUT" | grep -q 'dead0000' && bad "dead pid listed" || ok "dead pid omitted"
if [ "$(id -u)" -ne 0 ]; then
  echo "$OUT" | grep -q 'init0000' && ok "pid 1 listed (EPERM)" || bad "pid 1 missing out=$OUT"
fi
echo "$OUT" | grep -q 'unreadable' && bad "dead pid counted unreadable" || ok "dead not unreadable"

echo "unreadable session files"

FIX6="$TMP/fix6"
setup_repo_fixture "$FIX6"
ROOT6="$(wt_paths "$REPO" | head -1)"
GOOD="good000011111111111111111111111"
write_session "$CLAUDE_CONFIG_DIR/sessions/g.json" \
  "{\"pid\":$$,\"sessionId\":\"$GOOD\",\"cwd\":\"$ROOT6\",\"name\":\"ok\"}"
usage_line 0 2000 0 >"$CLAUDE_CONFIG_DIR/projects/p/${GOOD}.jsonl"
printf 'not json\n' >"$CLAUDE_CONFIG_DIR/sessions/bad.json"
printf 'null\n' >"$CLAUDE_CONFIG_DIR/sessions/nul.json"
write_session "$CLAUDE_CONFIG_DIR/sessions/strpid.json" '{"pid":"x","sessionId":"x11111111111111111111111111111","cwd":"/x"}'
write_session "$CLAUDE_CONFIG_DIR/sessions/nosid.json" "{\"pid\":$$,\"cwd\":\"$ROOT6\"}"
write_session "$CLAUDE_CONFIG_DIR/sessions/badsid.json" "{\"pid\":$$,\"sessionId\":\"../x\",\"cwd\":\"$ROOT6\"}"
write_session "$CLAUDE_CONFIG_DIR/sessions/nocwd.json" "{\"pid\":$$,\"sessionId\":\"nocwd11111111111111111111111\"}"
printf 'secret\n' >"$CLAUDE_CONFIG_DIR/sessions/ignore.key"
run_ctx "$ROOT6"
echo "$OUT" | grep -qxF "ctx-now: 6 session file(s) unreadable" && ok "6 unreadable" \
  || bad "unreadable count out=$OUT"
echo "$OUT" | grep -q "session=good0000" && ok "good session still listed" || bad "good missing out=$OUT"

echo "transcript reasons"

FIX7="$TMP/fix7"
setup_repo_fixture "$FIX7"
ROOT7="$(wt_paths "$REPO" | head -1)"
S1="notrans111111111111111111111111"
S2="nousage111111111111111111111111"
S3="unread1111111111111111111111111"
write_session "$CLAUDE_CONFIG_DIR/sessions/t1.json" "{\"pid\":$$,\"sessionId\":\"$S1\",\"cwd\":\"$ROOT7\"}"
write_session "$CLAUDE_CONFIG_DIR/sessions/t2.json" "{\"pid\":$$,\"sessionId\":\"$S2\",\"cwd\":\"$ROOT7\"}"
write_session "$CLAUDE_CONFIG_DIR/sessions/t3.json" "{\"pid\":$$,\"sessionId\":\"$S3\",\"cwd\":\"$ROOT7\"}"
filler_line 50 >"$CLAUDE_CONFIG_DIR/projects/p/${S2}.jsonl"
mkdir -p "$CLAUDE_CONFIG_DIR/projects/p/${S3}.jsonl"
run_ctx "$ROOT7"
echo "$OUT" | grep -qxF "? band=? session=notrans1 pid=$$ status=- dir=repo name=- (no transcript yet)" \
  && ok "no transcript" || bad "no transcript out=$OUT"
echo "$OUT" | grep -qxF "? band=? session=nousage1 pid=$$ status=- dir=repo name=- (no usage found)" \
  && ok "no usage" || bad "no usage out=$OUT"
echo "$OUT" | grep -qxF "? band=? session=unread11 pid=$$ status=- dir=repo name=- (transcript unreadable)" \
  && ok "unreadable transcript" || bad "unreadable out=$OUT"

echo "transcript pick and depth"

FIX8="$TMP/fix8"
setup_repo_fixture "$FIX8"
ROOT8="$(wt_paths "$REPO" | head -1)"
S_AAA="mtimeaaa11111111111111111111111"
write_session "$CLAUDE_CONFIG_DIR/sessions/ma.json" "{\"pid\":$$,\"sessionId\":\"$S_AAA\",\"cwd\":\"$ROOT8\"}"
mkdir -p "$CLAUDE_CONFIG_DIR/projects/aaa" "$CLAUDE_CONFIG_DIR/projects/zzz"
usage_line 0 10000 0 >"$CLAUDE_CONFIG_DIR/projects/zzz/${S_AAA}.jsonl"
usage_line 0 99999 0 >"$CLAUDE_CONFIG_DIR/projects/aaa/${S_AAA}.jsonl"
touch -t 202001010000 "$CLAUDE_CONFIG_DIR/projects/zzz/${S_AAA}.jsonl"
touch -t 203001010000 "$CLAUDE_CONFIG_DIR/projects/aaa/${S_AAA}.jsonl"
run_ctx "$ROOT8"
echo "$OUT" | grep -q '^99999 band=' && ok "newest in aaa beats older zzz" || bad "mtime aaa out=$OUT"

S_ZZZ="mtimezzz11111111111111111111111"
write_session "$CLAUDE_CONFIG_DIR/sessions/mz.json" "{\"pid\":$$,\"sessionId\":\"$S_ZZZ\",\"cwd\":\"$ROOT8\"}"
usage_line 0 10000 0 >"$CLAUDE_CONFIG_DIR/projects/aaa/${S_ZZZ}.jsonl"
usage_line 0 88888 0 >"$CLAUDE_CONFIG_DIR/projects/zzz/${S_ZZZ}.jsonl"
touch -t 202001010000 "$CLAUDE_CONFIG_DIR/projects/aaa/${S_ZZZ}.jsonl"
touch -t 203001010000 "$CLAUDE_CONFIG_DIR/projects/zzz/${S_ZZZ}.jsonl"
run_ctx "$ROOT8"
echo "$OUT" | grep -q '^88888 band=' && ok "newest in zzz beats older aaa" || bad "mtime zzz out=$OUT"

SD="deep111111111111111111111111111"
write_session "$CLAUDE_CONFIG_DIR/sessions/dp.json" "{\"pid\":$$,\"sessionId\":\"$SD\",\"cwd\":\"$ROOT8\"}"
mkdir -p "$CLAUDE_CONFIG_DIR/projects/p/sub"
usage_line 0 50000 0 >"$CLAUDE_CONFIG_DIR/projects/p/sub/${SD}.jsonl"
run_ctx "$ROOT8"
echo "$OUT" | grep -q "(no transcript yet)" && ok "one level only under projects" \
  || bad "deep transcript out=$OUT"

echo "compact boundary flag"

FIX9="$TMP/fix9"
setup_repo_fixture "$FIX9"
ROOT9="$(wt_paths "$REPO" | head -1)"
SC1="cmpafter11111111111111111111111"
SC2="cmpbefore1111111111111111111111"
SC3="cmpstring1111111111111111111111"
SC4="cmpside111111111111111111111111"
write_session "$CLAUDE_CONFIG_DIR/sessions/c1.json" "{\"pid\":$$,\"sessionId\":\"$SC1\",\"cwd\":\"$ROOT9\"}"
write_session "$CLAUDE_CONFIG_DIR/sessions/c2.json" "{\"pid\":$$,\"sessionId\":\"$SC2\",\"cwd\":\"$ROOT9\"}"
write_session "$CLAUDE_CONFIG_DIR/sessions/c3.json" "{\"pid\":$$,\"sessionId\":\"$SC3\",\"cwd\":\"$ROOT9\"}"
write_session "$CLAUDE_CONFIG_DIR/sessions/c4.json" "{\"pid\":$$,\"sessionId\":\"$SC4\",\"cwd\":\"$ROOT9\"}"
{
  usage_line 0 30000 0
  printf '{"type":"system","subtype":"compact_boundary"}\n'
} >"$CLAUDE_CONFIG_DIR/projects/p/${SC1}.jsonl"
{
  printf '{"type":"system","subtype":"compact_boundary"}\n'
  usage_line 0 30000 0
} >"$CLAUDE_CONFIG_DIR/projects/p/${SC2}.jsonl"
printf '{"type":"user","message":{"content":"compact_boundary"}}\n' >"$CLAUDE_CONFIG_DIR/projects/p/${SC3}.jsonl"
usage_line 0 30000 0 >>"$CLAUDE_CONFIG_DIR/projects/p/${SC3}.jsonl"
{
  usage_line 0 30000 0
  printf '{"type":"system","subtype":"compact_boundary","isSidechain":true}\n'
} >"$CLAUDE_CONFIG_DIR/projects/p/${SC4}.jsonl"
run_ctx "$ROOT9"
echo "$OUT" | grep -qxF "30000 band=0 session=cmpafter pid=$$ status=- dir=repo name=- (compacted since; actual is smaller)" \
  && ok "compact after usage" || bad "compact after out=$OUT"
! echo "$OUT" | grep 'session=cmpbefor' | grep -q 'compacted since' && ok "compact before usage no flag" \
  || bad "compact before out=$OUT"
! echo "$OUT" | grep 'session=cmpstrin' | grep -q 'compacted since' && ok "user string no flag" \
  || bad "string compact out=$OUT"
! echo "$OUT" | grep 'session=cmpside1' | grep -q 'compacted since' && ok "sidechain boundary no flag" \
  || bad "sidechain out=$OUT"

echo "sort order"

FIX10="$TMP/fix10"
setup_repo_fixture "$FIX10"
ROOT10="$(wt_paths "$REPO" | head -1)"
write_session "$CLAUDE_CONFIG_DIR/sessions/hi.json" \
  "{\"pid\":$$,\"sessionId\":\"zzzzzzzz11111111111111111111111\",\"cwd\":\"$ROOT10\"}"
write_session "$CLAUDE_CONFIG_DIR/sessions/md.json" \
  "{\"pid\":$$,\"sessionId\":\"mmmmmmmm22222222222222222222222\",\"cwd\":\"$ROOT10\"}"
write_session "$CLAUDE_CONFIG_DIR/sessions/lo.json" \
  "{\"pid\":$$,\"sessionId\":\"llllllll33333333333333333333333\",\"cwd\":\"$ROOT10\"}"
write_session "$CLAUDE_CONFIG_DIR/sessions/un.json" \
  "{\"pid\":$$,\"sessionId\":\"uuuuuuuu44444444444444444444444\",\"cwd\":\"$ROOT10\"}"
write_session "$CLAUDE_CONFIG_DIR/sessions/tt.json" \
  "{\"pid\":$$,\"sessionId\":\"tttttttt55555555555555555555555\",\"cwd\":\"$ROOT10\"}"
usage_line 0 50000 0 >"$CLAUDE_CONFIG_DIR/projects/p/zzzzzzzz11111111111111111111111.jsonl"
usage_line 0 30000 0 >"$CLAUDE_CONFIG_DIR/projects/p/mmmmmmmm22222222222222222222222.jsonl"
usage_line 0 30000 0 >"$CLAUDE_CONFIG_DIR/projects/p/llllllll33333333333333333333333.jsonl"
run_ctx "$ROOT10"
SESSION_ORDER="$(echo "$OUT" | awk '/^[0-9?]/ {
  for (i = 1; i <= NF; i++) if ($i ~ /^session=/) { sub(/^session=/, "", $i); print $i; break }
}' | tr '\n' ' ' | sed 's/ $//')"
[ "$SESSION_ORDER" = "zzzzzzzz llllllll mmmmmmmm tttttttt uuuuuuuu" ] \
  && ok "sort session id" || bad "sort order got=[$SESSION_ORDER]"

echo "name newline sanitized"

FIX11="$TMP/fix11"
setup_repo_fixture "$FIX11"
ROOT11="$(wt_paths "$REPO" | head -1)"
"$NODE" -e "require('fs').writeFileSync('$CLAUDE_CONFIG_DIR/sessions/nl.json', JSON.stringify({pid:$$, sessionId:'newline1111111111111111111111', cwd:'$ROOT11', name:'a\nb'}));"
usage_line 0 1000 0 >"$CLAUDE_CONFIG_DIR/projects/p/newline1111111111111111111111.jsonl"
run_ctx "$ROOT11"
[ "$(echo "$OUT" | grep -c '^')" -eq 2 ] && echo "$OUT" | grep -q 'name=a b' && ok "name one line" \
  || bad "newline name out=$OUT"

echo "CLAUDE_CONFIG_DIR vs HOME"

FIX12="$TMP/fix12"
setup_repo_fixture "$FIX12"
ROOT12="$(wt_paths "$REPO" | head -1)"
export HOME="$FIX12/fakehome"
mkdir -p "$HOME/.claude/sessions" "$HOME/.claude/projects/p"
write_session "$HOME/.claude/sessions/h.json" \
  "{\"pid\":$$,\"sessionId\":\"homeonly111111111111111111111\",\"cwd\":\"$ROOT12\"}"
usage_line 0 4000 0 >"$HOME/.claude/projects/p/homeonly111111111111111111111.jsonl"
unset CLAUDE_CONFIG_DIR
run_ctx "$ROOT12"
echo "$OUT" | grep -q 'homeonly' && ok "reads HOME/.claude" || bad "HOME read out=$OUT"

export CLAUDE_CONFIG_DIR="$FIX12/claude"
write_session "$CLAUDE_CONFIG_DIR/sessions/cfg.json" \
  "{\"pid\":$$,\"sessionId\":\"cfgonly1111111111111111111111\",\"cwd\":\"$ROOT12\"}"
usage_line 0 4000 0 >"$CLAUDE_CONFIG_DIR/projects/p/cfgonly1111111111111111111111.jsonl"
run_ctx "$ROOT12"
echo "$OUT" | grep -q 'cfgonly' && ok "CLAUDE_CONFIG_DIR session" || bad "cfg session out=$OUT"
echo "$OUT" | grep -q 'homeonly' && bad "HOME leaked when CLAUDE_CONFIG_DIR set" || ok "HOME ignored when env set"

echo "big tail"

FIX13="$TMP/fix13"
setup_repo_fixture "$FIX13"
ROOT13="$(wt_paths "$REPO" | head -1)"
ST="bigtail111111111111111111111111"
write_session "$CLAUDE_CONFIG_DIR/sessions/bt.json" "{\"pid\":$$,\"sessionId\":\"$ST\",\"cwd\":\"$ROOT13\"}"
{
  usage_line 0 250000 0
  filler_line 900000
} >"$CLAUDE_CONFIG_DIR/projects/p/${ST}.jsonl"
run_ctx "$ROOT13"
echo "$OUT" | grep -q '250000 band=1' && ok "900KB tail still finds usage" || bad "big tail out=$OUT"

echo "hook parity"
unset SUGGEST_COMPACT_THRESHOLD SUGGEST_COMPACT_THRESHOLD_2 SUGGEST_COMPACT_WINDOW
parity_case "default 199999" "usage_line 0 199999 0" 0
parity_case "default 200000" "usage_line 0 200000 0" 1
parity_case "default 279999" "usage_line 0 279999 0" 1
parity_case "default 280000" "usage_line 0 280000 0" 2

unset SUGGEST_COMPACT_THRESHOLD SUGGEST_COMPACT_THRESHOLD_2
export SUGGEST_COMPACT_WINDOW=1000000
parity_case "win 699999" "usage_line 0 699999 0" 0
parity_case "win 700000" "usage_line 0 700000 0" 1
parity_case "win 849999" "usage_line 0 849999 0" 1
parity_case "win 850000" "usage_line 0 850000 0" 2
unset SUGGEST_COMPACT_WINDOW SUGGEST_COMPACT_THRESHOLD SUGGEST_COMPACT_THRESHOLD_2
export SUGGEST_COMPACT_THRESHOLD=100000
parity_case "th 139999" "usage_line 0 139999 0" 1
parity_case "th 140000" "usage_line 0 140000 0" 2
unset SUGGEST_COMPACT_THRESHOLD SUGGEST_COMPACT_WINDOW
export SUGGEST_COMPACT_THRESHOLD_2=150000
parity_case "t2 low 279999" "usage_line 0 279999 0" 1
parity_case "t2 low 280000" "usage_line 0 280000 0" 2
unset SUGGEST_COMPACT_THRESHOLD_2 SUGGEST_COMPACT_WINDOW SUGGEST_COMPACT_THRESHOLD
export SUGGEST_COMPACT_THRESHOLD_2=250000
parity_case "t2 250000" "usage_line 0 250000 0" 2
unset SUGGEST_COMPACT_THRESHOLD_2 SUGGEST_COMPACT_WINDOW SUGGEST_COMPACT_THRESHOLD

parity_case "iters top450 last225" \
  "usage_line_iters 450000 0 0 '[{\"type\":\"message\",\"input_tokens\":0,\"cache_read_input_tokens\":225000,\"cache_creation_input_tokens\":0},{\"type\":\"advisor_message\",\"input_tokens\":300000,\"cache_read_input_tokens\":0,\"cache_creation_input_tokens\":0}]'" \
  1
parity_case "iters last226" \
  "usage_line_iters 100000 0 0 '[{\"type\":\"message\",\"input_tokens\":0,\"cache_read_input_tokens\":150000,\"cache_creation_input_tokens\":0},{\"type\":\"message\",\"input_tokens\":0,\"cache_read_input_tokens\":226000,\"cache_creation_input_tokens\":0}]'" \
  1
parity_case "iters empty" "usage_line_iters 250000 0 0 '[]'" 1
parity_case "iters no message" \
  "usage_line_iters 250000 0 0 '[{\"type\":\"advisor_message\",\"input_tokens\":0,\"cache_read_input_tokens\":100000,\"cache_creation_input_tokens\":0}]'" \
  1

SIDE_TMP="$TMP/sidechain-parity.jsonl"
{ usage_line 0 30000 0; usage_line 0 900000 0 ',"isSidechain":true'; } >"$SIDE_TMP"
run_hook_transcript "$SIDE_TMP"
hb="$(band_from_hook)"
[ "$hb" = "0" ] && ok "sidechain hook band 0" || bad "sidechain hook got $hb"
FIX_SC="$TMP/parity-side"
setup_repo_fixture "$FIX_SC"
ROOT_SC="$(wt_paths "$REPO" | head -1)"
SID_SC="sidechain11111111111111111111111"
write_session "$CLAUDE_CONFIG_DIR/sessions/side.json" \
  "{\"pid\":$$,\"sessionId\":\"$SID_SC\",\"cwd\":\"$ROOT_SC\"}"
cp "$SIDE_TMP" "$CLAUDE_CONFIG_DIR/projects/p/${SID_SC}.jsonl"
run_ctx "$ROOT_SC"
cb="$(echo "$OUT" | sed -n 's/.* band=\([0-2]\) .*/\1/p' | head -1)"
[ "$cb" = "0" ] && ok "sidechain ctx-now band 0" || bad "sidechain ctx-now got $cb out=$OUT"

parity_case "sum 70k each" "usage_line 70000 70000 70000" 1

echo "usage format recognition"

usage_format_case() {
  local sid="$1"
  local expect="$2"
  shift 2
  local fix="$(mktemp -d "$TMP/usage.XXXXXX")"
  setup_repo_fixture "$fix"
  local root_u
  root_u="$(wt_paths "$REPO" | head -1)"
  local prefix="${sid:0:8}"
  write_session "$CLAUDE_CONFIG_DIR/sessions/${prefix}.json" \
    "{\"pid\":$$,\"sessionId\":\"$sid\",\"cwd\":\"$root_u\"}"
  : >"$CLAUDE_CONFIG_DIR/projects/p/${sid}.jsonl"
  for line in "$@"; do
    printf '%s\n' "$line" >>"$CLAUDE_CONFIG_DIR/projects/p/${sid}.jsonl"
  done
  run_ctx "$root_u"
  echo "$OUT" | grep -qxF "$expect" && ok "usage fmt $prefix" || bad "usage fmt $prefix want=$expect out=$OUT"
}

usage_format_case "fmtempty11111111111111111111111" \
  "? band=? session=fmtempty pid=$$ status=- dir=repo name=- (usage format not recognized)" \
  '{"type":"assistant","message":{"usage":{}}}'

usage_format_case "fmtcamel11111111111111111111111" \
  "? band=? session=fmtcamel pid=$$ status=- dir=repo name=- (usage format not recognized)" \
  '{"type":"assistant","message":{"usage":{"inputTokens":1,"cache_read_input_tokens":100,"cache_creation_input_tokens":0}}}'

usage_format_case "fmtstr111111111111111111111111" \
  "? band=? session=fmtstr11 pid=$$ status=- dir=repo name=- (usage format not recognized)" \
  '{"type":"assistant","message":{"usage":"x"}}'

usage_format_case "fmtarr1111111111111111111111111" \
  "? band=? session=fmtarr11 pid=$$ status=- dir=repo name=- (usage format not recognized)" \
  '{"type":"assistant","message":{"usage":[]}}'

usage_format_case "fmtnum1111111111111111111111111" \
  "? band=? session=fmtnum11 pid=$$ status=- dir=repo name=- (usage format not recognized)" \
  '{"type":"assistant","message":{"usage":7}}'

usage_format_case "fmtzero1111111111111111111111111" \
  "? band=? session=fmtzero1 pid=$$ status=- dir=repo name=- (usage format not recognized)" \
  '{"type":"assistant","message":{"usage":0}}'

usage_format_case "fmtempt1111111111111111111111111" \
  "? band=? session=fmtempt1 pid=$$ status=- dir=repo name=- (usage format not recognized)" \
  '{"type":"assistant","message":{"usage":""}}'

usage_format_case "fmtfals1111111111111111111111111" \
  "? band=? session=fmtfals1 pid=$$ status=- dir=repo name=- (usage format not recognized)" \
  '{"type":"assistant","message":{"usage":false}}'

usage_format_case "fmtneg111111111111111111111111" \
  "? band=? session=fmtneg11 pid=$$ status=- dir=repo name=- (usage format not recognized)" \
  "$(usage_line -5 100 0)"

usage_format_case "fmtqstr1111111111111111111111111" \
  "? band=? session=fmtqstr1 pid=$$ status=- dir=repo name=- (usage format not recognized)" \
  '{"type":"assistant","message":{"usage":{"input_tokens":"x","cache_read_input_tokens":100,"cache_creation_input_tokens":0}}}'

usage_format_case "fmtmsg1111111111111111111111111" \
  "? band=? session=fmtmsg11 pid=$$ status=- dir=repo name=- (usage format not recognized)" \
  "$(usage_line_iters 100 200 300 '[{"type":"message","input_tokens":"bad","cache_read_input_tokens":0,"cache_creation_input_tokens":0}]')"

usage_format_case "fmtmiss111111111111111111111111" \
  "? band=? session=fmtmiss1 pid=$$ status=- dir=repo name=- (usage format not recognized)" \
  '{"type":"assistant","message":{"usage":{"input_tokens":1,"cache_read_input_tokens":100}}}'

usage_format_case "fmtz25011111111111111111111111" \
  "250000 band=1 session=fmtz2501 pid=$$ status=- dir=repo name=-" \
  "$(usage_line 0 250000 0)" "$(usage_line 0 0 0)"

usage_format_case "fmtzonly111111111111111111111111" \
  "? band=? session=fmtzonly pid=$$ status=- dir=repo name=- (no usage found)" \
  "$(usage_line 0 0 0)"

usage_format_case "fmtzgood11111111111111111111111" \
  "5000 band=0 session=fmtzgood pid=$$ status=- dir=repo name=-" \
  "$(usage_line 0 5000 0)" "$(usage_line 0 0 0)"

usage_format_case "fmtzbad111111111111111111111111" \
  "? band=? session=fmtzbad1 pid=$$ status=- dir=repo name=- (usage format not recognized)" \
  "$(usage_line 0 5000 0)" '{"type":"assistant","message":{"usage":"broken"}}'

usage_format_case "fmtznull111111111111111111111111" \
  "6000 band=0 session=fmtznull pid=$$ status=- dir=repo name=-" \
  "$(usage_line 0 6000 0)" '{"type":"assistant","message":{"usage":null}}'

usage_format_case "fmtitop1111111111111111111111111" \
  "7000 band=0 session=fmtitop1 pid=$$ status=- dir=repo name=-" \
  '{"type":"assistant","message":{"usage":{"input_tokens":"bad","cache_read_input_tokens":0,"cache_creation_input_tokens":0,"iterations":[{"type":"message","input_tokens":0,"cache_read_input_tokens":7000,"cache_creation_input_tokens":0}]}}}'

echo "transcript and sessions readability"

FIX_R="$TMP/fix-read"
setup_repo_fixture "$FIX_R"
ROOT_R="$(wt_paths "$REPO" | head -1)"
SID_RM="noproj111111111111111111111111"
rm -rf "$CLAUDE_CONFIG_DIR/projects"
write_session "$CLAUDE_CONFIG_DIR/sessions/np.json" \
  "{\"pid\":$$,\"sessionId\":\"$SID_RM\",\"cwd\":\"$ROOT_R\"}"
run_ctx "$ROOT_R"
echo "$OUT" | grep -qxF "? band=? session=noproj11 pid=$$ status=- dir=repo name=- (transcript unreadable)" \
  && ok "missing projects dir" || bad "missing projects out=$OUT"

if [ "$(id -u)" -ne 0 ]; then
  FIX_RW="$TMP/fix-readw"
  setup_repo_fixture "$FIX_RW"
  ROOT_RW="$(wt_paths "$REPO" | head -1)"
  SID_RW="unreadw111111111111111111111111"
  write_session "$CLAUDE_CONFIG_DIR/sessions/rw.json" \
    "{\"pid\":$$,\"sessionId\":\"$SID_RW\",\"cwd\":\"$ROOT_RW\"}"
  chmod 000 "$CLAUDE_CONFIG_DIR/projects"
  run_ctx "$ROOT_RW"
  chmod 755 "$CLAUDE_CONFIG_DIR/projects"
  echo "$OUT" | grep -q "transcript unreadable" && ok "chmod projects" || bad "chmod projects out=$OUT"
else
  ok "chmod projects skipped (root)"
fi

FIX_SF="$TMP/fix-sessfile"
setup_repo_fixture "$FIX_SF"
ROOT_SF="$(wt_paths "$REPO" | head -1)"
rm -rf "$CLAUDE_CONFIG_DIR/sessions"
printf '[]' >"$CLAUDE_CONFIG_DIR/sessions"
run_ctx "$ROOT_SF"
[ "$OUT" = "ctx-now: cannot read: sessions directory is not readable" ] \
  && ok "sessions is file" || bad "sessions file out=$OUT"

FIX_BD="$TMP/fix-bothdir"
setup_repo_fixture "$FIX_BD"
ROOT_BD="$(wt_paths "$REPO" | head -1)"
SID_BD="bothdir111111111111111111111111"
write_session "$CLAUDE_CONFIG_DIR/sessions/bd.json" \
  "{\"pid\":$$,\"sessionId\":\"$SID_BD\",\"cwd\":\"$ROOT_BD\"}"
mkdir -p "$CLAUDE_CONFIG_DIR/projects/good" "$CLAUDE_CONFIG_DIR/projects/bad"
usage_line 0 7777 0 >"$CLAUDE_CONFIG_DIR/projects/good/${SID_BD}.jsonl"
mkdir -p "$CLAUDE_CONFIG_DIR/projects/bad/${SID_BD}.jsonl"
if [ "$(id -u)" -ne 0 ]; then
  chmod 000 "$CLAUDE_CONFIG_DIR/projects/bad"
  run_ctx "$ROOT_BD"
  chmod 755 "$CLAUDE_CONFIG_DIR/projects/bad"
else
  run_ctx "$ROOT_BD"
fi
echo "$OUT" | grep -q '^7777 band=' && ok "readable candidate wins" || bad "both dir out=$OUT"

if [ "$(id -u)" -ne 0 ]; then
  FIX_BO="$TMP/fix-badonly"
  setup_repo_fixture "$FIX_BO"
  ROOT_BO="$(wt_paths "$REPO" | head -1)"
  SID_BO="badonly111111111111111111111111"
  write_session "$CLAUDE_CONFIG_DIR/sessions/bo.json" \
    "{\"pid\":$$,\"sessionId\":\"$SID_BO\",\"cwd\":\"$ROOT_BO\"}"
  mkdir -p "$CLAUDE_CONFIG_DIR/projects/bad"
  chmod 000 "$CLAUDE_CONFIG_DIR/projects/bad"
  run_ctx "$ROOT_BO"
  chmod 755 "$CLAUDE_CONFIG_DIR/projects/bad"
  echo "$OUT" | grep -qxF "? band=? session=badonly1 pid=$$ status=- dir=repo name=- (transcript unreadable)" \
    && ok "unreadable candidate only" || bad "bad only out=$OUT"
else
  ok "unreadable candidate only skipped (root)"
fi

FIX_SL="$TMP/fix-symlink"
setup_repo_fixture "$FIX_SL"
ROOT_SL="$(wt_paths "$REPO" | head -1)"
SID_SL="sesslnk11111111111111111111111"
write_session "$CLAUDE_CONFIG_DIR/sessions/gone.json" \
  "{\"pid\":$$,\"sessionId\":\"$SID_SL\",\"cwd\":\"$ROOT_SL\"}"
ln -s "$ROOT_SL/no-such-session.json" "$CLAUDE_CONFIG_DIR/sessions/x.json"
run_ctx "$ROOT_SL"
echo "$OUT" | grep -q 'session=sesslnk' \
  && ! echo "$OUT" | grep -q 'session file(s) unreadable' && ok "broken session symlink ignored" \
  || bad "session symlink out=$OUT"

echo "cwd status sanitize thresholds"

FIX_C="$TMP/fix-cwd"
setup_repo_fixture "$FIX_C"
ROOT_C="$(wt_paths "$REPO" | head -1)"
REL="relcwd1111111111111111111111111"
write_session "$CLAUDE_CONFIG_DIR/sessions/rel.json" \
  "{\"pid\":$$,\"sessionId\":\"$REL\",\"cwd\":\"sub/dir\"}"
usage_line 0 1000 0 >"$CLAUDE_CONFIG_DIR/projects/p/${REL}.jsonl"
run_ctx "$ROOT_C"
echo "$OUT" | grep -qxF "ctx-now: 1 session file(s) unreadable" && ok "relative cwd unreadable" \
  || bad "relative cwd out=$OUT"

FIX_ST="$TMP/fix-status"
setup_repo_fixture "$FIX_ST"
ROOT_ST="$(wt_paths "$REPO" | head -1)"
SID_ST="status1111111111111111111111111"
write_session "$CLAUDE_CONFIG_DIR/sessions/st.json" \
  "{\"pid\":$$,\"sessionId\":\"$SID_ST\",\"cwd\":\"$ROOT_ST\",\"status\":\"ok:busy\",\"name\":\"n\"}"
usage_line 0 1000 0 >"$CLAUDE_CONFIG_DIR/projects/p/${SID_ST}.jsonl"
run_ctx "$ROOT_ST"
echo "$OUT" | grep -q 'status=- ' && ok "bad status dash" || bad "status out=$OUT"

name_sanitize_case() {
  local sid="$1"
  local esc_name="$2"
  local fix="$(mktemp -d "$TMP/name.XXXXXX")"
  setup_repo_fixture "$fix"
  local root_st
  root_st="$(wt_paths "$REPO" | head -1)"
  local prefix="${sid:0:8}"
  "$NODE" -e "require('fs').writeFileSync('$CLAUDE_CONFIG_DIR/sessions/${prefix}.json', JSON.stringify({pid:$$, sessionId:'$sid', cwd:'$root_st', name:$esc_name}));"
  usage_line 0 1000 0 >"$CLAUDE_CONFIG_DIR/projects/p/${sid}.jsonl"
  run_ctx "$root_st"
  echo "$OUT" | grep -qxF "1000 band=0 session=${prefix} pid=$$ status=- dir=repo name=a b" \
    && ok "name sanitize $prefix" || bad "name sanitize $prefix out=$OUT"
}

name_sanitize_case "namesep1111111111111111111111111" '"a\u2028b"'
name_sanitize_case "namenel1111111111111111111111111" '"a\u0085b"'
name_sanitize_case "namebidi1111111111111111111111111" '"a\u202eb"'
name_sanitize_case "namelis111111111111111111111111111" '"a\u2066b"'

export SUGGEST_COMPACT_WINDOW=333333
unset SUGGEST_COMPACT_THRESHOLD SUGGEST_COMPACT_THRESHOLD_2
FIX_TH="$TMP/fix-thresh"
setup_repo_fixture "$FIX_TH"
run_ctx "$(wt_paths "$REPO" | head -1)"
echo "$OUT" | head -1 | grep -qxF 'ctx-now: 0 live session(s), thresholds 233333 / 283333' \
  && ok "window 333333 thresholds" || bad "window thresh out=$OUT"
unset SUGGEST_COMPACT_WINDOW
export SUGGEST_COMPACT_THRESHOLD=100001
FIX_TH2="$TMP/fix-thresh2"
setup_repo_fixture "$FIX_TH2"
run_ctx "$(wt_paths "$REPO" | head -1)"
echo "$OUT" | head -1 | grep -qxF 'ctx-now: 0 live session(s), thresholds 100001 / 140001' \
  && ok "threshold 100001" || bad "threshold out=$OUT"
unset SUGGEST_COMPACT_THRESHOLD SUGGEST_COMPACT_THRESHOLD_2 SUGGEST_COMPACT_WINDOW

FIX_MB="$TMP/fix-3mb"
setup_repo_fixture "$FIX_MB"
ROOT_MB="$(wt_paths "$REPO" | head -1)"
SID_MB="big3mb111111111111111111111111"
write_session "$CLAUDE_CONFIG_DIR/sessions/mb.json" \
  "{\"pid\":$$,\"sessionId\":\"$SID_MB\",\"cwd\":\"$ROOT_MB\"}"
{
  usage_line 0 123456 0
  filler_line 3000000
} >"$CLAUDE_CONFIG_DIR/projects/p/${SID_MB}.jsonl"
run_ctx "$ROOT_MB"
echo "$OUT" | grep -q '^123456 band=' && ok "3MB after usage" || bad "3mb out=$OUT"

echo
printf 'passed %d, failed %d\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
