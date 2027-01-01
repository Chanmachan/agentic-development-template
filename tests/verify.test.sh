#!/usr/bin/env bash
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SOURCE_SCRIPT="$REPO_ROOT/scripts/verify.sh"

PASS=0
FAIL=0
ok()  { printf '  \033[32mPASS\033[0m %s\n' "$1"; PASS=$((PASS + 1)); }
bad() { printf '  \033[31mFAIL\033[0m %s\n' "$1"; FAIL=$((FAIL + 1)); }
check() {
  local name="$1"
  shift
  if "$@"; then ok "$name"; else bad "$name (rc=$RC out=${OUT:0:300})"; fi
}

RAW_TMP="$(mktemp -d)"
TMP="$(cd -P "$RAW_TMP" && pwd -P)"
trap 'rm -rf "$TMP"' EXIT

OUTSIDE="$TMP/outside"
MARKER="$OUTSIDE/marker"
mkdir -p "$OUTSIDE"
RC=0
OUT=""
N=0

new_repo() {
  N=$((N + 1))
  MAIN="$TMP/repo $N/main"
  WT="$TMP/repo $N/wt"
  mkdir -p "$MAIN/scripts" "$MAIN/sub"
  cp "$REPO_ROOT/.gitignore" "$MAIN/.gitignore"
  cp "$SOURCE_SCRIPT" "$REPO_ROOT/scripts/sync-tasks.sh" "$MAIN/scripts/" 2>/dev/null
  echo base >"$MAIN/sub/file.txt"
  git -C "$MAIN" init -q -b main
  git -C "$MAIN" config user.email "fixture@example.com"
  git -C "$MAIN" config user.name "Fixture"
  git -C "$MAIN" add -A
  git -C "$MAIN" commit -qm init
  mkdir -p "$MAIN/tasks"
  echo "plan v1" >"$MAIN/tasks/t1-todo.md"
  (cd "$MAIN" && bash scripts/sync-tasks.sh upsert t1 status=in_progress todo=tasks/t1-todo.md &&
    bash scripts/sync-tasks.sh upsert t2 status=in_progress) >/dev/null
  add_worktree "$WT" feature
  EVID="$MAIN/tasks/evidence/t1"
  COPY="$WT/.evidence/t1"
  rm -f "$MARKER"
}

add_worktree() {
  git -C "$MAIN" worktree add -q -b "$2" "$1"
  ln -s "$MAIN/tasks" "$1/tasks"
}

verify_in() {
  local dir="$1"
  shift
  OUT="$(cd "$dir" && bash "$(git rev-parse --show-toplevel)/scripts/verify.sh" "$@" 2>&1 </dev/null)"
  RC=$?
}
verify() { verify_in "$WT" "$@"; }

head_of() { git -C "$1" rev-parse HEAD; }
rows() { if [ -f "$EVID/index.md" ]; then grep -c '^- result: ' "$EVID/index.md"; else echo 0; fi; }
last_row() { tail -n 1 "$EVID/index.md" 2>/dev/null; }
last_log() { last_row | sed -n 's/.* log=\([^ ]*\) cmd=.*/\1/p'; }
log_has() { [ -n "$(last_log)" ] && grep -qF -- "$1" "$EVID/$(last_log)"; }
log_lacks() { [ -s "$EVID/$(last_log)" ] && [ -n "$(last_log)" ] && ! grep -qF -- "$1" "$EVID/$(last_log)"; }
rc_is() { [ "$RC" -eq "$1" ]; }
row_has() { case "$(last_row)" in *"$1"*) ;; *) return 1 ;; esac; }
result_is() { rc_is "$1" && row_has " exit=$2 status=$3 "; }
refused() { rc_is 2 && [ ! -e "$MARKER" ] && [ "$(rows)" -eq 0 ] && grep -qF -- "$1" <<<"$OUT"; }
status_finds() { rc_is 0 && [ "$OUT" = "t1 $EVID/$(last_log)" ] && [ -s "$EVID/$(last_log)" ]; }
status_none() { rc_is 1 && [ -z "$OUT" ]; }
same_copy() { [ -s "$EVID/index.md" ] && diff -r "$EVID" "$1" >/dev/null; }
hand_row() {
  mkdir -p "$MAIN/tasks/evidence/$1"
  printf -- '- result: kind=run sha=%s exit=0 status=%s at=%s log=%s cmd=true\n' \
    "$SHA" "$2" "$3" "${4:-$HAND_LOG}" >>"$MAIN/tasks/evidence/$1/index.md"
}
next_second() {
  local now
  now="$(date +%s)"
  while [ "$(date +%s)" = "$now" ]; do sleep 0.1; done
}
real_copy() { [ -d "$COPY" ] && [ ! -L "$WT/.evidence" ] && [ "$(cd -P "$COPY" && pwd -P)" = "$COPY" ]; }

echo "run: PASS"
new_repo
verify t1 run -- bash -c 'i=1; while [ $i -le 1000 ]; do echo "line $i"; i=$((i+1)); done; echo to-stderr >&2'
check "rc 0 is recorded as PASS" result_is 0 0 PASS
check "the row holds the full sha" row_has "- result: kind=run sha=$(head_of "$WT") exit=0 status=PASS at=20"
seq_lines="$(sed -n 's/^line //p' "$EVID/$(last_log)" 2>/dev/null)"
expected="$(i=1; while [ $i -le 1000 ]; do echo "$i"; i=$((i + 1)); done)"
check "all 1000 lines are in the log" [ "$seq_lines" = "$expected" ]
check "stderr is in the log" log_has to-stderr
check "the output is also shown" grep -qx 'line 1000' <<<"$OUT"
check "stderr is also shown" grep -qx 'to-stderr' <<<"$OUT"
short="$(head_of "$WT" | cut -c1-12)"
check "the log is named sha-time-kind" grep -qE "^$short-[0-9]{8}T[0-9]{6}-run\.log$" <<<"$(last_log)"
check "the copy equals the original" same_copy "$COPY"
check "the copy is a real folder in the worktree" real_copy
check "the plan is copied" [ "$(cat "$COPY/plan.md" 2>/dev/null)" = "plan v1" ]

verify t1 run -- echo second
check "a second run is not blocked by the copy" result_is 0 0 PASS
verify t1 run -- echo third
logs="$(find "$EVID" -name '*-run.log' 2>/dev/null | wc -l | tr -d ' ')"
check "runs in a row keep separate logs" [ "$(rows) $logs" = "3 3" ]

verify_in "$WT/sub" t1 run -- cat file.txt
check "the command runs in the caller's folder" log_has base
verify_in "$MAIN" t1 run -- echo from-main
check "the main checkout gets a copy too" same_copy "$MAIN/.evidence/t1"
verify t2 run -- echo no-plan
check "a task without a plan still passes" [ "$RC" -eq 0 -a -s "$WT/.evidence/t2/index.md" -a ! -e "$WT/.evidence/t2/plan.md" ]

new_repo
verify t1 run -- printf '%s' $'a\n- result: kind=run sha=x'
check "a newline in an argument stays on one row" [ "$RC $(rows) $(wc -l <"$EVID/index.md" 2>/dev/null | tr -d ' ')" = "0 1 1" ]
verify t1 run -- printf '%s\n' "two words" plain
check "the row holds the command and its arguments" row_has " cmd=printf '%s\\n' 'two words' plain"
i=1
while [ $i -le 40000 ]; do printf '%s ' "$i"; i=$((i + 1)); done >"$OUTSIDE/long"
verify t1 run -- cat "$OUTSIDE/long"
check "the fixture is longer than one read" [ "$(wc -c <"$OUTSIDE/long")" -gt 196608 ]
check "long output without a newline is kept byte for byte" cmp -s "$OUTSIDE/long" "$EVID/$(last_log)"
echo 'raise SystemExit("hijacked")' >"$WT/shlex.py"
git -C "$WT" add shlex.py
git -C "$WT" commit -qm "add shlex.py"
verify t1 run -- echo safe
check "a python file in the repo does not replace the standard one" result_is 0 0 PASS

echo "run: FAIL"
new_repo
verify t1 run -- bash -c 'echo broken; exit 7'
check "the command's rc is passed on" result_is 7 7 FAIL
check "a failed run is copied too" same_copy "$COPY"
verify t1 run -- no-such-command-here
check "a missing command is rc 127" result_is 127 127 FAIL
verify t1 run -- usage
check "a function of the script is not a command" result_is 127 127 FAIL

new_repo
before="$(head_of "$WT")"
verify t1 run -- bash -c 'printf partial; git commit -q --allow-empty -m moved'
check "a commit during the run is FAIL" result_is 1 0 FAIL
check "the row keeps the sha from before the run" row_has " sha=$before "
check "the log ends with the reason" grep -q 'HEAD' <<<"$(tail -n 1 "$EVID/$(last_log)" 2>/dev/null)"
check "the reason does not join the output" grep -qx partial "$EVID/$(last_log)"

new_repo
verify t1 run -- bash -c 'echo x >new.txt'
check "a file made during the run is FAIL" result_is 1 0 FAIL
check "the log names the dirty tree" grep -q '作業ツリー' <<<"$(tail -n 1 "$EVID/$(last_log)" 2>/dev/null)"

echo "the plan cannot be copied"
new_repo
mkdir "$TMP/repo $N/bin"
printf '#!/bin/bash\ncase "$*" in *t1-todo.md*) exit 1 ;; esac\nexec "%s" "$@"\n' "$(command -v cp)" >"$TMP/repo $N/bin/cp"
chmod +x "$TMP/repo $N/bin/cp"
verify t1 run -- true
next_second
PATH="$TMP/repo $N/bin:$PATH" verify t1 run -- false
check "the FAIL is still recorded" [ "$RC $(rows)" = "1 2" ]
check "the row says FAIL" row_has " exit=1 status=FAIL "
check "the plan is named" grep -qF "計画を写せません: $MAIN/tasks/t1-todo.md " <<<"$OUT"
check "the evidence is copied anyway" cmp -s "$EVID/index.md" "$COPY/index.md"
verify status "$(head_of "$WT")"
check "the earlier PASS does not hide it" status_none
PATH="$TMP/repo $N/bin:$PATH" verify t1 run -- true
check "a PASS stays PASS but the call fails" result_is 1 0 PASS

echo ".evidence copy failure"
new_repo
mkdir "$TMP/repo $N/bin"
printf '#!/bin/bash\ncase "$*" in *".copy."*) exit 1 ;; esac\nexec "%s" "$@"\n' "$(command -v cp)" >"$TMP/repo $N/bin/cp"
chmod +x "$TMP/repo $N/bin/cp"
PATH="$TMP/repo $N/bin:$PATH" verify t1 run -- true
check "copy failure keeps the row as PASS" row_has " status=PASS "
check "copy failure is rc 1" rc_is 1
check "copy failure mentions pull" grep -qF pull <<<"$OUT"

echo "status"
new_repo
sha="$(head_of "$WT")"
verify status "$sha"
check "no evidence folder is rc 1 and silent" status_none
verify t1 run -- true
echo filler >>"$EVID/$(last_log)"
verify status "$sha"
check "PASS is found" status_finds
verify status 0123456789012345678901234567890123456789
check "another sha is rc 1" status_none
verify t1 run -- false
verify status "$sha"
check "PASS then FAIL is rc 1" status_none
next_second
verify t2 run -- true
verify status "$sha"
check "another id with PASS is enough" [ "$RC" -eq 0 -a "${OUT%% *}" = t2 ]
verify status "${sha%?}"
check "a short sha is rc 2" rc_is 2
verify status "$(tr 'a-f' 'A-F' <<<"$sha")"
check "an upper-case sha is rc 2" rc_is 2
verify status
check "a missing sha is rc 2" rc_is 2

new_repo
verify t1 run -- false
verify t1 run -- echo now-good
verify status "$(head_of "$WT")"
check "FAIL then PASS is rc 0" status_finds
verify t1 run -- bash -c "echo 'sha=$(head_of "$WT") status=PASS'; exit 1" "x sha=$(head_of "$WT") exit=0 status=PASS at=1 log=x cmd="
verify status "$(head_of "$WT")"
check "text inside the command is not read as a result" status_none

new_repo
SHA="$(head_of "$WT")"
HAND_LOG="${SHA:0:12}-20270101T000000-run.log"
hand_row t1 PASS 2027-01-01T00:00:01Z
hand_row t2 FAIL 2027-01-01T00:00:02Z
verify status "$SHA"
check "a later FAIL of another id is rc 1" status_none
hand_row t1 PASS 2027-01-01T00:00:03Z
verify status "$SHA"
check "a PASS after that is rc 0" [ "$RC" -eq 0 -a "$OUT" = "t1 $EVID/$HAND_LOG" ]
hand_row t2 FAIL 2027-01-01T00:00:03Z
verify status "$SHA"
check "PASS and FAIL at the same time is rc 1" status_none
hand_row t2 PASS 2027-01-01T00:00:02Z
verify status "$SHA"
check "every id that ends in PASS is listed" [ "$RC" -eq 0 -a "$OUT" = "t1 $EVID/$HAND_LOG"$'\n'"t2 $MAIN/tasks/evidence/t2/$HAND_LOG" ]
mkdir -p "$MAIN/tasks/evidence/t3/index.md"
verify status "$SHA"
check "PASS next to an unreadable index is rc 0" rc_is 0
hand_row t2 FAIL 2027-01-01T00:00:04Z
verify status "$SHA"
check "a latest FAIL next to an unreadable index is rc 1" status_none

new_repo
SHA="$(head_of "$WT")"
for name in ../../../x.log x.log "${SHA:0:12}-20270101T000000-other.log" "${SHA:0:11}-20270101T000000-run.log" \
  "${SHA:0:12}-20270101-run.log" "${SHA:0:12}-20270101T000000-run.log.txt" "/${SHA:0:12}-20270101T000000-run.log"; do
  rm -rf "$EVID"
  hand_row t1 PASS 2027-01-01T00:00:01Z "$name"
  verify status "$SHA"
  check "a row with log=$name is not a record" status_none
done
rm -rf "$EVID"
hand_row t1 PASS 2027-01-01T00:00:01Z "${SHA:0:12}-20270101T000000-manual.log"
verify status "$SHA"
check "a manual log name is a record" rc_is 0

new_repo
first="$(head_of "$WT")"
verify t1 run -- true
git -C "$WT" commit -q --allow-empty -m second
verify t1 run -- false
verify status "$(head_of "$WT")"
check "FAIL on the second commit is rc 1" status_none
verify status "$first"
check "and the first commit keeps its PASS" [ "$RC" -eq 0 -a "${OUT%-*}" = "t1 $EVID/$(grep -F " sha=$first " "$EVID/index.md" | sed -n 's/.* log=\(.*\)-run\.log cmd=.*/\1/p')" ]

new_repo
mkdir -p "$MAIN/tasks"
echo file >"$MAIN/tasks/evidence"
verify status "$(head_of "$WT")"
check "an unreadable evidence folder is rc 3 with a reason" [ "$RC" -eq 3 -a -n "$OUT" ]
rm "$MAIN/tasks/evidence"
mkdir -p "$EVID/index.md"
verify status "$(head_of "$WT")"
check "an unreadable index is rc 3 with a reason" [ "$RC" -eq 3 -a -n "$OUT" ]
OUT="$(cd "$OUTSIDE" && bash "$WT/scripts/verify.sh" status "$(head_of "$WT")" 2>&1)"
RC=$?
check "outside a repository is rc 3" rc_is 3

echo "two worktrees"
new_repo
WT2="$TMP/repo $N/wt2"
add_worktree "$WT2" other
sha="$(head_of "$WT")"
verify t1 run -- echo shared
verify_in "$WT2" status "$sha"
check "status works from another worktree" status_finds
verify_in "$WT2" t1 pull
check "pull copies the evidence" [ "$RC" -eq 0 -a -d "$WT2/.evidence/t1" ]
check "the pulled copy is the same" same_copy "$WT2/.evidence/t1"
echo "plan v2" >"$MAIN/tasks/t1-todo.md"
verify_in "$WT2" t1 pull
check "pull refreshes the plan" [ "$RC $(cat "$WT2/.evidence/t1/plan.md" 2>/dev/null)" = "0 plan v2" ]
git -C "$MAIN" worktree remove --force "$WT"
verify_in "$WT2" status "$sha"
check "evidence outlives its worktree" status_finds
verify_in "$WT2" t2 pull
check "pull without evidence fails" [ "$RC" -ne 0 -a "$RC" -ne 127 -a ! -e "$WT2/.evidence/t2" ]

echo "refusals"
new_repo
echo change >>"$WT/sub/file.txt"
verify t1 run -- touch "$MARKER"
check "a tracked change is refused" refused "commit"
echo base >"$WT/sub/file.txt"
echo new >"$WT/sub/untracked.txt"
git -C "$WT" config status.showUntrackedFiles no
verify t1 run -- touch "$MARKER"
check "an untracked file is refused even when git hides it" refused "commit"
rm "$WT/sub/untracked.txt"
verify nope run -- touch "$MARKER"
check "an id not in the registry is refused" refused "台帳"
for id in ../t1 T1 -t1 ""; do
  verify "$id" run -- touch "$MARKER"
  check "the id '$id' is refused" refused "id"
done
for tool in git /usr/bin/git gh Git; do
  verify t1 run -- "$tool" --version
  check "$tool is refused" refused "git-guard"
done
verify t1 run touch "$MARKER"
check "run without -- shows the usage" refused "usage"
verify t1 run --
check "run without a command shows the usage" refused "usage"
verify t1 other
check "an unknown action shows the usage" refused "usage"
verify
check "no arguments show the usage" refused "usage"

mkdir "$OUTSIDE/target"
ln -s "$OUTSIDE/target" "$WT/.evidence"
verify t1 run -- touch "$MARKER"
check ".evidence as a symlink is refused" refused "symlink"
rm "$WT/.evidence"
mkdir "$WT/.evidence"
ln -s "$OUTSIDE/target" "$WT/.evidence/t1"
verify t1 run -- touch "$MARKER"
check ".evidence/<id> as a symlink is refused" refused "symlink"
rm "$WT/.evidence/t1"
ln -s "$OUTSIDE/target" "$MAIN/tasks/evidence"
verify t1 run -- touch "$MARKER"
check "tasks/evidence as a symlink is refused" refused "symlink"
rm "$MAIN/tasks/evidence"
mkdir "$MAIN/tasks/evidence"
ln -s "$OUTSIDE/target" "$MAIN/tasks/evidence/t1"
verify t1 run -- touch "$MARKER"
check "tasks/evidence/<id> as a symlink is refused" refused "symlink"
rm "$MAIN/tasks/evidence/t1"
verify t1 run -- touch "$MARKER"
check "the same call runs once nothing is wrong" [ "$RC" -eq 0 -a -e "$MARKER" ]

echo ".evidence is not ignored"
new_repo
verify t1 run -- echo before
sed '/^\/\.evidence$/d' "$MAIN/.gitignore" >"$WT/.gitignore"
git -C "$WT" commit -qam "drop the ignore line"
git -C "$WT" config core.excludesFile /dev/null
echo seen >"$OUTSIDE/seen.txt"
rm -rf "$WT/.evidence"
not_ignored() { rc_is 2 && [ ! -e "$WT/.evidence" ] && grep -qF ".gitignore" <<<"$OUT" && grep -qF ".git/info/exclude" <<<"$OUT" && grep -qF "/.evidence を" <<<"$OUT"; }
echo "plan v2" >"$MAIN/tasks/t1-todo.md"
verify t1 pull
check "pull is refused" not_ignored
check "pull leaves the original as it was" [ "$(cat "$EVID/plan.md")" = "plan v1" ]
rm -r "$MAIN/tasks/evidence"
verify t1 run -- touch "$MARKER"
check "run is refused" not_ignored
check "run starts and makes nothing" [ ! -e "$MARKER" -a ! -e "$MAIN/tasks/evidence" ]
verify t1 manual "saw it" "$OUTSIDE/seen.txt"
check "manual is refused" not_ignored
check "manual makes nothing" [ ! -e "$MAIN/tasks/evidence" ]
mkdir -p "$MAIN/.git/info"
echo /.evidence >>"$MAIN/.git/info/exclude"
verify t1 run -- true
check "the line in info/exclude is enough" result_is 0 0 PASS

echo "manual"
new_repo
printf 'PNG\377 user@example.com' >"$OUTSIDE/shot.png"
: >"$OUTSIDE/empty.png"
verify t1 manual "saw it"
check "manual without a file is refused" refused "usage"
verify t1 manual "" "$OUTSIDE/shot.png"
check "manual without words is refused" refused "usage"
verify t1 manual "saw it" "$OUTSIDE/empty.png"
check "an empty file is refused" refused "空"
verify t1 manual "saw it" "$OUTSIDE/target"
check "a folder is refused" refused "ファイル"
verify t1 manual "saw it" "$OUTSIDE/shot.png"
check "manual is recorded as PASS" result_is 0 0 PASS
verify status "$(head_of "$WT")"
check "manual alone is found by status" status_finds
check "the row says manual" row_has "kind=manual"
check "the words are in the log" log_has "saw it"
hash="$( (shasum -a 256 "$OUTSIDE/shot.png" 2>/dev/null || sha256sum "$OUTSIDE/shot.png") | cut -d' ' -f1)"
check "the sha256 is in the log" log_has "$hash"
saved="$(find "$COPY" -name '*.png' 2>/dev/null)"
check "the file is copied unchanged" cmp -s "$OUTSIDE/shot.png" "${saved:-/nonexistent}"
check "the log names the copy" log_has "$(basename "${saved:-nonexistent}")"
echo "a log" >"$OUTSIDE/server.log"
verify t1 manual "saw a log" "$OUTSIDE/server.log"
check "a .log file does not replace the record" log_has "saw a log"
check "the original and copy agree" same_copy "$COPY"
echo "dash content" >"$WT/-n.log"
verify t1 manual "saw a dash" -n.log
check "a name that starts with - is attached" result_is 0 0 PASS
check "and its content is saved" grep -qx "dash content" "$EVID/$(last_log | sed 's/\.log$//')-attachment.log"

echo "masking"
new_repo
verify t1 run -- bash -c 'echo "Authorization: Bearer 12|abc.DEF-9"; echo "mail a.b+c@example.co.jp end"; printf "bad \377\376 byte\n"; echo react@18.2.0; printf "tail Bearer lasttoken"' _ "Bearer argtoken" me@example.com
check "output that is not UTF-8 is recorded" result_is 0 0 PASS
check "the raw bytes are kept" env LC_ALL=C grep -q "$(printf 'bad \377\376 byte')" "$EVID/$(last_log)"
for secret in "12|abc" DEF-9 a.b+c example.co.jp lasttoken; do
  check "'$secret' is not in the log" log_lacks "$secret"
done
check "the words around a mask are kept" log_has " end"
check "the last line without a newline is kept" [ "$(tail -n 1 "$EVID/$(last_log)")" = "tail Bearer [masked]" ]
check "the index keeps the words around a mask" row_has "_ 'Bearer [masked]' [masked-email]"
check "a package version is not an address" log_has "react@18.2.0"
check "the index masks arguments" [ "$(rows)" -eq 1 -a "$(grep -cE 'argtoken|me@example|lasttoken' "$EVID/index.md" 2>/dev/null)" = 0 ]
verify t1 manual "Bearer seen by me@example.com" "$OUTSIDE/shot.png"
check "manual words are masked in the log" log_lacks "me@example.com"
check "manual words are masked in the index" [ "$(rows)" -eq 2 -a "$(grep -c 'me@example' "$EVID/index.md" 2>/dev/null)" = 0 ]
verify t1 manual "header Bearer s3cret-m here" "$OUTSIDE/shot.png"
check "a manual token is masked in the log" log_has "見た事: header Bearer [masked] here"
check "a manual token is masked in the index" row_has " cmd=header Bearer [masked] here"
while IFS='|' read -r text masked; do
  text="${text//<TAB>/$'\t'}"
  masked="${masked//<TAB>/$'\t'}"
  verify t1 run -- printf '%s\n' "$text"
  check "the log masks [$masked]" grep -qxF -- "$masked" "$EVID/$(last_log)"
  check "the index masks [$masked]" [ "$RC $(last_row | grep -c s3cret)" = "0 0" ]
  check "the index shows the mask for [$masked]" row_has "[masked]"
done <<'TXT'
a Bearer "s3cret" z|a Bearer "[masked]" z
a Bearer 's3cret' z|a Bearer '[masked]' z
a Bearer<TAB>s3cret z|a Bearer<TAB>[masked] z
a bearer <TAB> s3cret z|a bearer <TAB> [masked] z
{\"a\":\"Bearer \\\"s3cret\\\"\"}|{\"a\":\"Bearer \\\"[masked]\\\"\"}
a Bearer s3\s3cret z|a Bearer [masked] z
TXT
verify t1 run -- bash -c 'printf Bear; sleep 0.5; printf "er s3c"; sleep 0.5; printf "ret123 end\n"'
check "a slowly streamed token is not left raw in the log" log_lacks s3c
check "a slowly streamed token is one mask" log_has "Bearer [masked] end"

echo "early pipe close"
new_repo
(cd "$WT" && bash scripts/verify.sh t1 run -- bash -c 'echo first; sleep 1; echo PIPELAST') | head -1 >/dev/null
RC=${PIPESTATUS[0]}
check "verify finishes when stdout is piped to head" [ "$RC" -eq 0 ]
check "the piped run is PASS" row_has " status=PASS "
check "the log keeps the last line when stdout is piped" grep -qx PIPELAST "$EVID/$(last_log)"

echo "interrupted"
new_repo
for signal in TERM KILL; do
  rm -f "$OUTSIDE/started" "$OUTSIDE/finished"
  (cd "$WT" && exec bash scripts/verify.sh t1 run -- bash -c "echo begun; echo \$\$ >'$OUTSIDE/started'; sleep 2; touch '$OUTSIDE/finished'") >/dev/null 2>&1 &
  pid=$!
  i=0
  while [ ! -s "$OUTSIDE/started" ] && [ $i -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
  inner="$(cat "$OUTSIDE/started" 2>/dev/null)"
  check "$signal arrives while the command runs" [ -n "$inner" -a ! -e "$OUTSIDE/finished" ]
  kill -"$signal" "$pid" 2>/dev/null
  RC=$?
  check "$signal is sent" rc_is 0
  wait "$pid" 2>/dev/null
  i=0
  while [ ! -e "$OUTSIDE/finished" ] && kill -0 "${inner:-none}" 2>/dev/null && [ $i -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
  check "$signal: the command is over" [ $i -lt 100 ]
  check "$signal leaves no row" [ -s "$OUTSIDE/started" -a "$(rows)" -eq 0 ]
done
OUT="$(cd "$WT" && python3 - "$OUTSIDE/int" <<'PY' 2>&1
import os, signal, subprocess, sys, time
mark = sys.argv[1]
p = subprocess.Popen(["bash", "scripts/verify.sh", "t1", "run", "--", "bash", "-c", "trap 'exit 0' INT; touch '%s'; sleep 5" % mark],
                     start_new_session=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                     preexec_fn=lambda: signal.signal(signal.SIGINT, signal.SIG_DFL))
for _ in range(100):
    if os.path.exists(mark):
        break
    time.sleep(0.1)
os.killpg(p.pid, signal.SIGINT)
print("stopped" if p.wait() != 0 else "finished")
PY
)"
check "Ctrl-C leaves no row" [ "$OUT $(rows)" = "stopped 0" -a -e "$OUTSIDE/int" ]
verify t1 run -- echo after
check "a run after an interruption passes" result_is 0 0 PASS

echo
echo "----------------------------------------"
echo "PASS=$PASS  FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
