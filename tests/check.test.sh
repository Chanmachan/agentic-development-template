#!/usr/bin/env bash
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CHECK="$REPO_ROOT/scripts/check.sh"
unset $(git rev-parse --local-env-vars) CHECK_TIMEOUT

PASS=0
FAIL=0
ok()  { printf '  \033[32mPASS\033[0m %s\n' "$1"; PASS=$((PASS + 1)); }
bad() { printf '  \033[31mFAIL\033[0m %s\n' "$1"; FAIL=$((FAIL + 1)); }

git_quiet() { git -c user.email=test@example.com -c user.name=test -c commit.gpgsign=false "$@" >/dev/null 2>&1; }

ROOT="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "$ROOT"' EXIT

TOOLS="$ROOT/tools"
mkdir "$TOOLS"
for tool in awk bash cat dirname env find git grep ls mkdir mktemp ps rm sed seq sleep tail tee touch; do
  ln -s "$(command -v "$tool")" "$TOOLS/$tool"
done

GIT_IGNORE=".git""ignore"
LEFTHOOK_YML="lefthook"".yml"
CI_YML="ci"".yml"
SETTINGS_JSON="settings"".json"
HOOKS_JSON="hooks"".json"

CASE_NO=0
new_repo() {
  CASE_NO=$((CASE_NO + 1))
  BASE="$ROOT/case $CASE_NO"
  REPO="$BASE/repo"
  CALLS="$BASE/calls"
  mkdir -p "$BASE/bin" "$REPO"
  : >"$CALLS"
  for tool in shellcheck make pnpm npm ruff python golangci-lint go cargo; do fake "$tool"; done
  git_quiet -C "$REPO" init -b work
}
fake() { # $1=tool $2=exit code $3=body
  printf '#!/usr/bin/env bash\necho "%s $*" >>"%s"\n%s\nexit %s\n' "$1" "$CALLS" "${3:-}" "${2:-0}" >"$BASE/bin/$1"
  chmod +x "$BASE/bin/$1"
}
put() { # $1=path $2=content
  case "$1" in */*) mkdir -p "$REPO/${1%/*}" ;; esac
  printf '%s\n' "${2-x}" >"$REPO/$1"
}
put_test() { # $1=path $2=names it mentions $3=exit code
  put "$1" "echo 'ran $1' >>'$CALLS'
: '$2'
exit ${3:-0}"
}
put_doc_health() { put scripts/check-doc-health.sh "echo 'doc-health' >>'$CALLS'; echo 'WARN: doc notice'; exit ${1:-0}"; }
commit() { git_quiet -C "$REPO" add -A; git_quiet -C "$REPO" commit --allow-empty -m "${1:-seed}"; }
stage() { git_quiet -C "$REPO" add -A; }
run_in() { # $1=cwd, rest=arguments
  local cwd="$1"
  shift
  : >"$CALLS"
  OUT="$(cd "$cwd" && PATH="$BASE/bin:$TOOLS" bash "$CHECK" "$@" 2>&1)"
  RC=$?
  RAN="$(cat "$CALLS")"
}
run() { run_in "$REPO" "$@"; }

report() { printf '%s' "(rc=$RC ran=[$RAN] out=[$OUT])"; }
expect() { # $1=label $2=rc $3=calls, exact ("*" skips) $4..=output must contain
  local label="$1" rc="$2" calls="$3" text
  shift 3
  [ "$RC" -eq "$rc" ] || { bad "$label: rc want $rc $(report)"; return; }
  [ "$calls" = "*" ] || [ "$RAN" = "$calls" ] || { bad "$label: calls want [$calls] $(report)"; return; }
  for text in "$@"; do
    case "$OUT" in *"$text"*) ;; *) bad "$label: output lacks [$text] $(report)"; return ;; esac
  done
  ok "$label"
}
expect_silent() { # $1=label
  { [ "$RC" -eq 0 ] && [ -z "$OUT" ] && [ -z "$RAN" ]; } && ok "$1" || bad "$1: should be silent $(report)"
}
lacks() { # $1=label $2=text
  case "$OUT" in *"$2"*) bad "$1: output has [$2] $(report)" ;; *) ok "$1" ;; esac
}

PNPM_ALL=$'pnpm lint\npnpm typecheck\npnpm test'
use_pnpm() { put package.json '{}'; put pnpm-lock.yaml ''; }

echo "arguments"
new_repo
for args in "" "bogus" "worktree extra" "--help"; do
  run $args
  expect "arguments [$args]" 2 "" "usage: check.sh <worktree|staged|all>"
done
mkdir "$BASE/plain"
run_in "$BASE/plain" worktree
expect_silent "worktree outside git"
for mode in staged all; do
  LC_ALL=C run_in "$BASE/plain" "$mode"
  expect "$mode outside git fails with git's reason and a way out" 1 "" "nothing was checked" "not a git repository" "Fix what git reports"
done
put src/a.ts
stage
export GIT_TEST_ASSUME_DIFFERENT_OWNER=1 GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
run worktree
expect_silent "worktree in a repository git refuses to read"
for mode in staged all; do
  run "$mode"
  expect "$mode in a repository git refuses to read" 1 "" "nothing was checked" "safe.directory" "Fix what git reports"
done
unset GIT_TEST_ASSUME_DIFFERENT_OWNER GIT_CONFIG_GLOBAL GIT_CONFIG_NOSYSTEM

echo "worktree: a quick check"
new_repo
put Makefile 'test:'
started=$SECONDS
CHECK_TIMEOUT=30 run worktree
took=$((SECONDS - started))
if [ "$took" -lt 20 ]; then
  ok "a quick check does not wait for the time limit"
else
  bad "a quick check waited $took seconds for the time limit $(report)"
  echo "stopped here: every later check would wait for its limit too"
  exit 1
fi
expect "a quick check passes" 0 "make test" "ok: make test"

echo "standard input"
fake make 0 "while read -r -t 10 line; do echo \"read \$line\" >>'$CALLS'; done"
put scripts/check-doc-health.sh ''
stage
mkfifo "$BASE/open"
exec 3<>"$BASE/open"
for mode in worktree all; do
  echo LEAKED >&3
  run "$mode" <&3
  expect "$mode gives its checks an empty stdin" 0 $'shellcheck --severity=error scripts/check-doc-health.sh\nmake test' "ok: make test"
done
exec 3>&-

echo "temporary folder"
new_repo
put_doc_health
put Makefile 'test:'
stage
mkdir "$BASE/tmp"
printf '#!/usr/bin/env bash\nexec "%s/mktemp" -d "%s/tmp/work.XXXXXX"\n' "$TOOLS" "$BASE" >"$BASE/bin/mktemp"
chmod +x "$BASE/bin/mktemp"
fake shellcheck 0 "ls -d '$BASE'/tmp/work.*/files >>'$BASE/seen'"
for pair in worktree=0 staged=0 all=0 worktree=1 staged=1 all=1; do
  fake make "${pair#*=}"
  put_doc_health "${pair#*=}"
  stage
  : >"$BASE/seen"
  run "${pair%=*}"
  [ "$RC" -eq "${pair#*=}" ] && [ -s "$BASE/seen" ] && [ -z "$(ls -A "$BASE/tmp")" ] \
    && ok "${pair%=*} ending with ${pair#*=} removes its temporary folder" \
    || bad "${pair%=*} ending with ${pair#*=}: left [$(ls -A "$BASE/tmp")] $(report)"
done

echo "worktree: docs"
new_repo
use_pnpm
put seed.md
commit
run worktree
expect_silent "no change"
for p in note.md scripts/note.md .claude/skills/a/SKILL.md docs/a.txt tasks/a.txt idea/a.txt research/a.py "a b.md" "日本語 メモ.md"; do put "$p"; done
run worktree
expect_silent "docs only"
put src/a.ts
run worktree
expect "docs and one project file" 0 "$PNPM_ALL"

echo "worktree: harness"
new_repo
use_pnpm
put scripts/run.sh
put scripts/other.sh
put tests/run.test.sh ''
put_test tests/run.test.sh 'scripts/run.sh'
put_test tests/pre-run.test.sh 'scripts/pre-run.sh pre_run.sh xrun.sh .run.sh run.sh.bak run.sh-x runXsh'
put_test tests/other.test.sh 'other.sh'
put_test tests/quoted.test.sh 'pre-run.sh "run.sh"'
put_test scripts/test-cursor-hooks.sh '/run.sh:'
commit
put scripts/run.sh changed
run worktree
expect "only the tests that name the file" 0 \
  $'shellcheck --severity=error scripts/other.sh scripts/run.sh scripts/test-cursor-hooks.sh\nran tests/quoted.test.sh\nran tests/run.test.sh\nran scripts/test-cursor-hooks.sh'
commit
put_test tests/other.test.sh 'other.sh' 1
run worktree
expect "a changed test runs itself" 1 $'shellcheck --severity=error scripts/other.sh scripts/run.sh scripts/test-cursor-hooks.sh\nran tests/other.test.sh' \
  "--- tests/other.test.sh failed. Last 30 lines of output: ---"
commit
rm "$REPO/scripts/run.sh"
run worktree
expect "a deleted script still runs its tests" 0 \
  $'shellcheck --severity=error scripts/other.sh scripts/test-cursor-hooks.sh\nran tests/quoted.test.sh\nran tests/run.test.sh\nran scripts/test-cursor-hooks.sh'
commit
rm "$REPO/tests/other.test.sh"
run worktree
expect "a deleted test falls back to the project checks" 0 \
  $'shellcheck --severity=error scripts/other.sh scripts/test-cursor-hooks.sh\n'"$PNPM_ALL" "tests/other.test.sh"

new_repo
put_test tests/protect-config.test.sh 'x'
put_test tests/zzz.test.sh 'x'
put tests/fixtures/codex/a.json
put tests/fixtures/claude/a.json
put tests/fixtures/mine/a.json
commit
for d in codex claude; do
  put "tests/fixtures/$d/a.json" changed
  run worktree
  expect "$d fixtures map to the test that reads them" 0 "ran tests/protect-config.test.sh"
  commit
done
put tests/fixtures/mine/a.json changed
run worktree
expect "other fixtures are project files" 1 "" "tests/fixtures/mine/a.json"

new_repo
commit
for p in ".claude/$SETTINGS_JSON" ".codex/$HOOKS_JSON" ".cursor/$HOOKS_JSON" .agents/x.yaml ".github/workflows/$CI_YML" "$LEFTHOOK_YML" "$GIT_IGNORE"; do
  put "$p"
  run worktree
  expect "$p without a test" 0 "" "$p"
  commit
done
for p in scripts/a.sh scripts/deep/b.sh scripts/c.mjs tests/d.test.sh; do
  put "$p" ''
  run worktree
  expect "$p with no known language" 0 "*"
  lacks "$p needs no language" "Makefile"
  commit
done
use_pnpm
commit
put scripts/a.sh changed
run worktree
expect "scripts without a test run the project checks" 0 $'shellcheck --severity=error scripts/a.sh\n'"$PNPM_ALL" "scripts/a.sh"
commit
put ".github/workflows/$CI_YML" changed
run worktree
expect "other harness files without a test do not" 0 "shellcheck --severity=error scripts/a.sh" ".github/workflows/$CI_YML"
commit
put .claude/hooks/new/deep.sh
put .claude/hooks/lib/l.sh
put .claude/hooks/h.sh
put .codex/hooks/h.sh
put .codex/hooks/lib/l.sh
put .cursor/hooks/a/b/c.sh
put scripts/lib/l.sh
run worktree
expect "shellcheck covers the same files as before" 0 \
  "shellcheck --severity=error scripts/a.sh scripts/lib/l.sh .claude/hooks/h.sh .claude/hooks/lib/l.sh .codex/hooks/h.sh .codex/hooks/lib/l.sh .cursor/hooks/a/b/c.sh"$'\n'"$PNPM_ALL"
fake shellcheck 1 'echo SC_FAIL'
run worktree
expect "shellcheck failure" 1 "*" "--- shellcheck failed. Last 30 lines of output: ---" SC_FAIL
rm "$BASE/bin/shellcheck"
for mode in worktree staged; do
  stage
  run "$mode"
  expect "$mode without shellcheck fails" 1 "*" "--- shellcheck failed." "not installed"
done

echo "worktree: project"
new_repo
commit
for i in 1 2 3 4 5 6 7; do put "src/f$i.rb"; done
run worktree
expect "unknown language fails with a way out" 1 "" "failed. Last 30 lines" src/f1.rb src/f5.rb "ほか 2 件" \
  Makefile "test:" scripts/check.sh "人間の承認" "中身の無い"
lacks "the file list is cut" src/f6.rb
put src/Makefile 'test:'
put src/package.json '{}'
run worktree
expect "only the top level is searched for a language" 1 ""
put Makefile 'build:'
run worktree
expect "a Makefile without test: is not a language" 1 ""

language_case() { # $1=label $2=calls in worktree $3=calls in staged, then path=content...
  local label="$1" full="$2" lint="$3" pair
  shift 3
  new_repo
  put_doc_health
  commit
  put src/x
  for pair in "$@"; do put "${pair%%=*}" "${pair#*=}"; done
  run worktree
  expect "$label: worktree" 0 "$full"
  stage
  run staged
  expect "$label: staged" 0 "doc-health${lint:+$'\n'$lint}"
  run all
  expect "$label: all" 0 $'doc-health\nshellcheck --severity=error scripts/check-doc-health.sh\n'"$full"
}
NPM_ALL=$'npm run lint\nnpm run typecheck\nnpm test'
language_case "Makefile" "make test" "" "Makefile=test:"
expect "Makefile: all names the check" 0 "*" "make test"
run staged
expect "Makefile: staged says that lint is skipped" 0 "doc-health" Makefile lint
language_case "Makefile before package.json" "make test" "" "Makefile=test:" "package.json={}"
language_case "pnpm lockfile" "$PNPM_ALL" "pnpm lint" "package.json={}" "pnpm-lock.yaml="
language_case "pnpm field" "$PNPM_ALL" "pnpm lint" 'package.json={"packageManager": "pnpm@9.0.0"}'
language_case "npm" "$NPM_ALL" "npm run lint" "package.json={}" "pyproject.toml="
language_case "pyproject" $'ruff check .\npython -m pytest' "ruff check ." "pyproject.toml=" "go.mod="
language_case "setup.py" $'ruff check .\npython -m pytest' "ruff check ." "setup.py="
language_case "go" $'golangci-lint run\ngo test ./...' "golangci-lint run" "go.mod=" "Cargo.toml="
language_case "cargo" $'cargo clippy\ncargo test' "cargo clippy" "Cargo.toml="

new_repo
use_pnpm
put src/a.ts
fake pnpm 1 'for i in $(seq -w 1 40); do echo "OUT_$1_$i"; done'
run worktree
expect "every failing check is reported, in a repo without commits" 1 "$PNPM_ALL" \
  "--- lint failed. Last 30 lines of output: ---" "--- typecheck failed." "--- tests failed." OUT_lint_11 OUT_test_40
lacks "only the last 30 lines" OUT_lint_10
rm "$REPO/pnpm-lock.yaml" "$REPO/package.json"
put Makefile 'test:'
fake make 1
run worktree
expect "make test failure" 1 "make test" "--- make test failed."

echo "worktree: time limit"
family() { # $1=pid -> its living descendants
  ps -Ao pid=,ppid= | awk -v root="$1" '
    { parent[$1 + 0] = $2 + 0 }
    END { for (p in parent) { q = parent[p]; while (q > 1 && q != root) q = parent[q]; if (q == root + 0) print p } }'
}
write_clock() {
  cat >"$FAKE_CLOCK" <<'CLOCK'
unset BASH_ENV SECONDS
CLOCK_SEEN=0
follow_clock() {
  local now
  now="$(cat "$CLOCK")"
  now="${now:-$CLOCK_SEEN}"
  SECONDS=$((SECONDS + now - CLOCK_SEEN))
  CLOCK_SEEN="$now"
}
sleep() { env sleep 0.1; follow_clock; }
wait() {
  local status=0
  builtin wait "$@" || status=$?
  follow_clock
  return "$status"
}
kill() {
  local i
  if [ "$1" = -TERM ] && [ -n "${LAST_MOMENT:-}" ]; then
    echo late >"$LAST_MOMENT"
    for i in $(seq 1 200); do [ ! -s "$LOG.status" ] || break; env sleep 0.1; done
  fi
  builtin kill "$@"
}
CLOCK
}
run_with_clock() {
  local start="$1"
  echo "$start" >"$CLOCK"
  shift
  BASH_ENV="$FAKE_CLOCK" run "$@"
}
expect_gone() { # $1=label $2=least number of pids, rest=pids
  local label="$1" least="$2" pid i left=""
  shift 2
  [ $# -ge "$least" ] || { bad "$label: only [$*] seen"; return; }
  for i in $(seq 1 200); do
    left=""
    for pid in "$@"; do if kill -0 "$pid" 2>/dev/null; then left="$left $pid"; fi; done
    [ -n "$left" ] || { ok "$label"; return; }
    sleep 0.1
  done
  bad "$label: still alive:$left"
  kill -KILL $left 2>/dev/null
}
use_make() { new_repo; put Makefile 'test:'; put src/a; fake make "$@"; }
LEAVE_PIDS="trap 'exit 0' TERM; echo \$\$ >>\"\$PIDS\"; (trap '' TERM; echo started | tee \"\$PIDS.ready\"; sleep 60; sleep 60) & echo \$! >>\"\$PIDS\"; wait"

FAKE_CLOCK="$ROOT/fake-clock"
export CLOCK="$ROOT/clock"
write_clock

use_make 0 'for i in $(seq -w 1 40); do echo "OUT_$i"; done; sleep 60'
started=$SECONDS
CHECK_TIMEOUT=10 run worktree
took=$((SECONDS - started))
expect "a slow check fails with its name, the limit and its last output" 1 "make test" \
  "--- make test failed (timed out: 10 seconds for all checks). Last 30 lines of output: ---" OUT_11 OUT_40
lacks "a timeout shows only the last 30 lines" OUT_10
for text in Terminated Killed; do lacks "a timeout does not show the shell's own message" "$text"; done
[ "$took" -lt 40 ] && ok "a timeout returns to the caller at once" || bad "a timeout took $took seconds"

new_repo
use_pnpm
put src/a.ts
fake pnpm 0 'case "$1" in lint) echo 2 >"$CLOCK" ;; typecheck) echo 5 >"$CLOCK"; sleep 20 ;; esac'
CHECK_TIMEOUT=4 run_with_clock 0 worktree
expect "the limit covers all checks together" 1 $'pnpm lint\npnpm typecheck' \
  "ok: lint" "--- typecheck failed (timed out: 4 seconds for all checks)." "not run (4 seconds for all checks are used up): tests"

export PIDS="$ROOT/pids"
: >"$PIDS"
use_make 0 "${LEAVE_PIDS%wait}for i in \$(seq 1 200); do [ ! -s \"\$PIDS.ready\" ] || break; sleep 0.1; done; echo 2 >\"\$CLOCK\"; wait"
CHECK_TIMEOUT=2 run_with_clock 0 worktree
expect "a check that answers TERM with success still times out" 1 "make test" "timed out"
expect_gone "a timeout leaves no process, even one that ignores TERM" 2 $(cat "$PIDS")

: >"$PIDS"
use_make 0 "$LEAVE_PIDS"
set -m
(cd "$REPO" && PATH="$BASE/bin:$TOOLS" exec bash "$CHECK" worktree) >/dev/null 2>&1 </dev/null &
checker=$!
set +m
for i in $(seq 1 200); do
  processes="$(family "$checker")"
  [ "$(printf '%s\n' "$processes" | wc -l)" -ge 5 ] && [ "$(wc -l <"$PIDS")" -eq 2 ] && break
  sleep 0.1
done
kill -KILL -- "-$checker"
wait "$checker" 2>/dev/null
expect_gone "killing check.sh leaves neither the check nor the watcher" 7 $processes $(cat "$PIDS")

use_make 0 'sleep 20'
for pair in =540 0=540 -1=540 541=540 abc=540 1.0=540 +1=540 " 1=540" 0x1=540 18446744073709551617=540 99999999999999999999=540 540=540 08=8 010=10 0000000540=540; do
  CHECK_TIMEOUT="${pair%=*}" run_with_clock 541 worktree
  expect "CHECK_TIMEOUT=[${pair%=*}] means ${pair#*=} seconds" 1 "*" "(timed out: ${pair#*=} seconds for all checks)"
  lacks "CHECK_TIMEOUT=[${pair%=*}] is read without an error" "check.sh: line"
done
run_with_clock 541 worktree
expect "the limit is 540 seconds by default" 1 "*" "(timed out: 540 seconds for all checks)"
export LAST_MOMENT="$ROOT/last-moment"
: >"$LAST_MOMENT"
use_make 0 'for i in $(seq 1 200); do [ ! -s "$LAST_MOMENT" ] || exit 0; sleep 0.1; done; echo "the time never ran out"; exit 3'
run_with_clock 541 worktree
expect "a check that passes just as the time runs out passes" 0 "make test" "ok: make test"
: >"$LAST_MOMENT"
use_make 0 'for i in $(seq 1 200); do [ ! -s "$LAST_MOMENT" ] || exit 1; sleep 0.1; done; echo "the time never ran out"; exit 3'
run_with_clock 541 worktree
expect "a check that fails just as the time runs out is a normal failure" 1 "make test" "--- make test failed. Last"
lacks "the check above ended because the time ran out" "the time never ran out"
unset LAST_MOMENT
use_make 0 'kill -TERM $$'
run worktree
expect "a check killed by a signal is not a timeout" 1 "make test" "--- make test failed. Last"

new_repo
put_doc_health
use_pnpm
put src/a.ts
stage
fake pnpm 0 'case "$1" in lint) sleep 2 ;; esac'
for mode in staged all; do
  CHECK_TIMEOUT=1 run "$mode"
  expect "$mode has no time limit" 0 "*" "ok: lint"
done

new_repo
use_pnpm
put src/a.ts
put scripts/x.sh
fake pnpm 0 '[ "$1" = lint ] || exit 0
echo "$PPID" >"$PIDS.parent"
for i in $(seq 1 200); do
  ps -Ao pid=,ppid= >"$PIDS"
  children="$(awk -v job="$PPID" "NR == FNR { if (\$1 == job) checker = \$2; next } \$2 == checker" "$PIDS" "$PIDS" | grep -c .)"
  [ "$children" -lt 2 ] || break
  sleep 0.1
done'
run worktree
[ "$OUT" = $'ok: shellcheck\nno test names scripts/x.sh\nok: lint\nok: typecheck\nok: tests' ] && [ "$RC" -eq 0 ] \
  && ok "passing checks print one line each" || bad "output of passing checks $(report)"
checker="$(awk -v pid="$(cat "$PIDS.parent")" '$1 == pid { print $2 }' "$PIDS")"
expect_gone "passing checks leave no watcher" 2 $(awk -v pid="$checker" '$2 == pid { print $1 }' "$PIDS")
unset PIDS

new_repo
put scripts/x.sh
for i in $(seq 1 20); do put "tests/t$i.test.sh" ': x.sh'; done
run worktree
expect "many quick checks pass" 0 "*"
[ -z "$(printf '%s\n' "$OUT" | grep -v '^ok: ')" ] && ok "quick checks print nothing else" || bad "extra output of quick checks $(report)"

echo "worktree: how changes are read"
new_repo
use_pnpm
put src/a.ts
put "src/日本 語.ts"
commit
mkdir "$REPO/docs"
git_quiet -C "$REPO" mv src/a.ts docs/a.md
run worktree
expect "rename from project to docs" 0 "$PNPM_ALL"
commit
git_quiet -C "$REPO" mv docs/a.md docs/b.md
run worktree
expect_silent "rename from docs to docs"
commit
put "src/日本 語.ts" changed
run worktree
expect "a path with spaces and Japanese" 0 "$PNPM_ALL"
commit
put scripts/new/deep.sh
put_test tests/deep.test.sh deep.sh
rm "$BASE/bin/pnpm"
run worktree
expect "a new folder is read file by file" 0 "ran tests/deep.test.sh"
commit
git -C "$REPO" config status.showUntrackedFiles no
put "a b/new.ts"
fake pnpm
run worktree
expect "untracked files count whatever git is configured to show" 0 "$PNPM_ALL"
commit
mkdir "$REPO/sub"
put src/n.ts
run_in "$REPO/sub" worktree
expect "from a subfolder" 0 "$PNPM_ALL"
commit
fake pnpm 0 "pwd -P >>'$CALLS'"
git_quiet -C "$REPO" worktree add "$BASE/linked" -b linked
echo x >"$BASE/linked/new.ts"
run_in "$BASE/linked/src" worktree
expect "a linked worktree checks itself" 0 $'pnpm lint\n'"$BASE/linked"$'\npnpm typecheck\n'"$BASE/linked"$'\npnpm test\n'"$BASE/linked"
run worktree
expect_silent "the main checkout is not affected"
printf 'broken' >"$REPO/.git/index"
for mode in worktree staged all; do
  run "$mode"
  [ "$RC" -ne 0 ] && [ -n "$OUT" ] && ok "$mode fails when git cannot list the files" || bad "$mode with a broken index $(report)"
done

echo "staged"
new_repo
put_doc_health
use_pnpm
put_test tests/x.test.sh x.sh
commit
run staged
expect "nothing staged still runs doc-health and shows its warnings" 0 "doc-health" "WARN: doc notice"
put docs/a.md
stage
run staged
expect "docs only" 0 "doc-health"
put src/a.ts
run staged
expect "unstaged changes do not count" 0 "doc-health"
stage
run staged
expect "project runs lint only" 0 $'doc-health\npnpm lint'
fake pnpm 1
run staged
expect "lint failure stops the commit" 1 "*" "--- lint failed."
fake pnpm
commit
put scripts/x.sh
stage
run staged
expect "harness runs shellcheck only" 0 $'doc-health\nshellcheck --severity=error scripts/check-doc-health.sh scripts/x.sh'
commit
git_quiet -C "$REPO" mv src/a.ts docs/a2.md
run staged
expect "rename from project to docs" 0 $'doc-health\npnpm lint'
commit
put "src/日本 語.ts"
stage
run staged
expect "a path with spaces and Japanese" 0 $'doc-health\npnpm lint'
put_doc_health 1
run staged
expect "doc-health failure" 1 "*" "--- doc-health failed." "WARN: doc notice"
put scripts/check-doc-health.sh 'echo "ERROR: the cause"; for i in $(seq 1 40); do echo "WARN: $i"; done; exit 1'
run staged
expect "doc-health errors show even above the last 30 lines" 1 "*" "ERROR: the cause" "WARN: 40"

new_repo
put_doc_health
put src/a.rb
stage
run staged
expect "unknown language only warns, in a repo without commits" 0 $'doc-health\nshellcheck --severity=error scripts/check-doc-health.sh' "commit は止めません" src/a.rb Makefile
rm "$REPO/scripts/check-doc-health.sh"
run staged
expect "a missing doc-health script fails" 1 "" "--- doc-health failed."

echo "all"
new_repo
put_doc_health
put README.md
put "$GIT_IGNORE" ''
put_test tests/a.test.sh none
put_test tests/b.test.sh none 1
put_test tests/c.test.sh none
put_test scripts/test-cursor-hooks.sh none
stage
run all
expect "every test runs even after a failure, in a repo without commits" 1 \
  $'doc-health\nshellcheck --severity=error scripts/check-doc-health.sh scripts/test-cursor-hooks.sh\nran tests/a.test.sh\nran tests/b.test.sh\nran tests/c.test.sh\nran scripts/test-cursor-hooks.sh' \
  "--- tests/b.test.sh failed."
lacks "harness and docs only need no language" "test:"
put tests/b.test.sh 'for i in $(seq -w 1 40); do echo "OUT_$i"; done; exit 1'
run all
expect "all shows the whole output of a failing check" 1 "*" "--- tests/b.test.sh failed. Output: ---" OUT_01 OUT_40
put scripts/check-doc-health.sh 'echo "ERROR: the cause"; for i in $(seq 1 40); do echo "WARN: $i"; done; exit 1'
run all
expect "all shows doc-health errors" 1 "*" "--- doc-health failed. Output: ---" "ERROR: the cause" "WARN: 40"
[ "$(printf '%s\n' "$OUT" | grep -c 'ERROR: the cause')" -eq 1 ] && ok "all shows a doc-health error once" || bad "doc-health error count $(report)"
put_doc_health
put_test tests/b.test.sh none
commit
run all
expect "a clean tree still runs everything" 0 "*" "WARN: doc notice" tests/a.test.sh
put untracked.rb
run all
expect "untracked project files do not count" 0 "*"
stage
run all
expect "unknown language fails" 1 "*" untracked.rb Makefile scripts/check.sh
put Makefile 'test:'
run all
expect "project checks run on a clean or dirty tree" 0 "*" "make test"
rm "$BASE/bin/shellcheck"
run all
expect "all without shellcheck fails" 1 "*" "--- shellcheck failed."

new_repo
put_doc_health
put docs/a.md
rm "$REPO/scripts/check-doc-health.sh"
stage
run all
expect "a missing doc-health script fails" 1 "" "--- doc-health failed."

echo "git environment"
new_repo
put_doc_health
use_pnpm
commit
put src/a.ts
fake pnpm 0 "env | grep -E '^GIT_(INDEX_FILE|DIR|PREFIX)=' >>'$CALLS'"
GIT_INDEX_FILE="$BASE/other-index" git_quiet -C "$REPO" add -A
export GIT_INDEX_FILE="$BASE/other-index" GIT_DIR="$REPO/.git" GIT_PREFIX=
run staged
unset GIT_INDEX_FILE GIT_DIR GIT_PREFIX
expect "the index git passes is read, then hidden from the checks" 0 $'doc-health\npnpm lint'

commit
put scripts/x.sh
put tests/x.test.sh ": x.sh
d=\"\$(mktemp -d)\"; cd \"\$d\" && git init -q . && echo y >only-here && git add only-here && [ -d \"\$d/.git\" ]
rc=\$?; rm -rf \"\$d\"; exit \$rc"
stage
before="$(git -C "$REPO" ls-files -s)"
export GIT_INDEX_FILE="$REPO/.git/index" GIT_DIR="$REPO/.git"
run worktree
unset GIT_INDEX_FILE GIT_DIR
expect "a test that creates a repository passes" 0 "*"
[ "$(git -C "$REPO" ls-files -s)" = "$before" ] && ok "the real index is untouched" || bad "a test wrote to the real index"

echo
echo "----------------------------------------"
echo "PASS=$PASS  FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
