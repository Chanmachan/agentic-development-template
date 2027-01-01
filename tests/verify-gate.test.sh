#!/usr/bin/env bash
set -uo pipefail
unset CDPATH MISSING_EVIDENCE GIT_SSH_COMMAND GIT_SSH

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RAW_TMP="$(mktemp -d)"
TMP="$(cd -P "$RAW_TMP" && pwd -P)"
trap 'rm -rf "$TMP"' EXIT
REAL_SLEEP="$(command -v sleep)"
RUN_HINT='bash scripts/verify.sh <id> run -- <コマンド>'

ok()  { printf '  \033[32mPASS\033[0m %s\n' "$1"; echo P >>"$TALLY"; }
bad() { printf '  \033[31mFAIL\033[0m %s\n' "$1"; echo F >>"$TALLY"; }
check() {
  local name="$1"
  shift
  if "$@"; then ok "$name"; else bad "$name (rc=$RC out=${OUT:0:300} err=${ERR:0:300})"; fi
}

commit_file() {
  mkdir -p "$(dirname "$1/$2")"
  echo "$RANDOM $2" >>"$1/$2"
  git -C "$1" add -A
  git -C "$1" commit -qm "$2"
}

make_template() {
  local repo="$TMP/template/main"
  mkdir -p "$repo/scripts/lib"
  cp "$REPO_ROOT/.gitignore" "$repo/"
  cp "$REPO_ROOT"/scripts/{verify,sync-tasks,ci-detect-code-changes}.sh "$repo/scripts/"
  cp "$REPO_ROOT/scripts/lib/verify-gate.sh" "$repo/scripts/lib/"
  git -C "$repo" init -q -b main
  git -C "$repo" config user.email "fixture@example.com"
  git -C "$repo" config user.name "Fixture"
  commit_file "$repo" src/base.txt
  git init -q --bare -b main "$TMP/template/origin.git"
  git -C "$repo" remote add origin ../origin.git
  git -C "$repo" push -q origin main
  git -C "$repo" remote set-head origin main
  mkdir "$repo/tasks"
  (cd "$repo" && bash scripts/sync-tasks.sh upsert t1 status=in_progress) >/dev/null
  git -C "$repo" checkout -q -b feature/x
  commit_file "$repo" src/x.txt
  git -C "$repo" push -q -u origin feature/x 2>/dev/null
}

new_repo() {
  N=$((N + 1))
  CASE="$TMP/$GROUP $N"
  cp -R "$TMP/template" "$CASE"
  MAIN="$CASE/main"
  GATE="$MAIN/scripts/lib/verify-gate.sh"
  git -C "$MAIN" remote set-url origin "$CASE/origin.git"
}

gate() {
  local dir="$1"
  shift
  OUT="$(bash "$GATE" "$dir" "$@" 2>"$TMP/$GROUP.err" </dev/null)"
  RC=$?
  ERR="$(cat "$TMP/$GROUP.err")"
}
create() { gate "$MAIN" pr create "$@"; }

prove() { (cd "$1" && bash scripts/verify.sh t1 run -- true) >/dev/null 2>&1; }
short() { git -C "$MAIN" rev-parse --short=12 "$1"; }

silent() { [ "$RC" -eq 0 ] && [ -z "$OUT$ERR" ]; }
lines() { [ "$(printf '%s\n' "$OUT" | wc -l)" -eq "$1" ]; }
notes() {
  local text
  [ "$RC" -eq 0 ] && [ -z "$ERR" ] || return 1
  for text in "$@"; do [[ "$OUT" == *"$text"* ]] || return 1; done
}
only_note() { lines 1 && notes "$@"; }
stops() {
  local text
  [ "$RC" -eq 2 ] && [ -z "$OUT" ] && [[ "$ERR" == "verify-gate: "* ]] || return 1
  for text in "$@"; do [[ "$ERR" == *"$text"* ]] || return 1; done
}
undecided() { only_note "証拠があるか判定できない" "$@"; }
missing() { only_note "証拠が無い" "$(short "${1:-HEAD}")" "$RUN_HINT"; }

group_words() {
  new_repo
  create; check "no evidence is told" missing
  gate "$MAIN" pr edit --title x; check "pr edit is silent" silent
  gate "$MAIN" pr view; check "pr view is silent" silent
  gate "$MAIN" issue create; check "issue create is silent" silent
  gate "$MAIN"; check "gh without words is silent" silent
  create --help; check "--help is silent" silent
  create -h; check "-h is help, not head" silent
  create --title --help; check "--help as a title is not help" missing
  create --title -h -b --head; check "values of other flags are not flags" missing
  create --title x --body '-R o/r'; check "-R inside a body is not a repo" missing
  create -aHanako; check "-aHanako is judged as create" missing
  create -Fhelp.md; check "-Fhelp.md is judged as create" missing

  for words in "-R o/r pr create" "--repo o/r pr create" "-Ro/r pr create" "--repo=o/r pr create" \
    "pr create -R o/r" "pr create --repo o/r" "pr create -Ro/r" "pr create --repo=o/r" "pr create -dR o/r"; do
    read -ra list <<<"$words"
    gate "$MAIN" "${list[@]}"; check "[$words] cannot be judged" undecided
  done
  gate "$MAIN" -R o/r pr view; check "-R with pr view is silent" silent

  MISSING_EVIDENCE=block create; check "the environment cannot change the strength" missing
  for value in 'feature/$X' '`echo x`' 'o:feature/x' 'feature/*'; do
    create --head "$value"; check "--head $value cannot be judged" undecided
  done
  create --base '$B'; check "--base with a variable cannot be judged" undecided
  git -C "$MAIN" config branch.feature/x.merge refs/heads/main
  git -C "$MAIN" fetch -q origin
  create --base '$B'; check "an unjudged base keeps the push note" notes "push していない commit がある" "証拠があるか判定できない"
}

group_repos() {
  new_repo
  local other="$CASE/other" clone="$CASE/clone"
  create; check "same repo speaks" missing
  git init -q -b main "$other"
  git -C "$other" config user.email a@example.com
  git -C "$other" config user.name a
  commit_file "$other" a.txt
  gate "$other" pr create; check "another repo is silent" silent
  gate "$other" pr create -R o/r; check "another repo with -R is silent" silent
  git clone -q "$MAIN" "$clone" 2>/dev/null
  gate "$clone" pr create; check "a separate clone is silent" silent
  mkdir "$CASE/plain"
  gate "$CASE/plain" pr create; check "a folder outside git cannot be judged" undecided
  gate "$CASE/none" pr create; check "a missing folder cannot be judged" undecided
  gate "$MAIN/src" pr create; check "a subfolder of the repo speaks" missing

  git -C "$MAIN" worktree add -q -b feature/wt "$CASE/wt" main
  commit_file "$CASE/wt" src/wt.txt
  git -C "$CASE/wt" push -q origin feature/wt 2>/dev/null
  printf 'exit 0\n' >"$CASE/wt/scripts/verify.sh"
  printf 'echo code=false\n' >"$CASE/wt/scripts/ci-detect-code-changes.sh"
  gate "$CASE/wt" pr create; check "a worktree is judged by the gate's own scripts" missing feature/wt
  create --head feature/wt; check "--head takes a branch of another worktree" missing feature/wt
  git -C "$CASE/wt" add -A
  git -C "$CASE/wt" commit -qm scripts
  cp "$MAIN/scripts/verify.sh" "$CASE/wt/scripts/verify.sh"
  git -C "$CASE/wt" commit -qam verify
  ln -s "$MAIN/tasks" "$CASE/wt/tasks"
  prove "$CASE/wt"
  git -C "$CASE/wt" push -q origin feature/wt 2>/dev/null
  create --head feature/wt; check "evidence made in the other worktree is found" silent
  create; check "and does not cover this branch" missing

  git init -q "$CASE/empty"
  cp -R "$MAIN/scripts" "$CASE/empty/"
  GATE="$CASE/empty/scripts/lib/verify-gate.sh"
  gate "$CASE/empty" pr create; check "a repo without commits cannot be judged" undecided
  cp -R "$MAIN/scripts" "$CASE/plain/"
  GATE="$CASE/plain/scripts/lib/verify-gate.sh"
  gate "$MAIN" pr create; check "a gate outside git cannot judge" undecided
}

group_head() {
  new_repo
  local flags name
  git -C "$MAIN" checkout -q main
  for flags in "-H feature/x" "-Hfeature/x" "-H=feature/x" "--head feature/x" "--head=feature/x" "-dH feature/x" \
    "--title t --head feature/x" "--head none --head feature/x"; do
    read -ra list <<<"$flags"
    create "${list[@]}"; check "[$flags] is judged by the branch" missing feature/x
  done
  SECONDS=0
  create --head feature/x
  check "a quick answer does not wait" [ "$SECONDS" -lt 6 ]
  create --head feature/none; check "branch missing here stops" stops feature/none fetch
  create --head "$(printf 'a\033\177\302\233\342\200\256z')"
  check "control characters are removed from the reason" stops " az "

  git -C "$MAIN" branch feature/local feature/x
  create --head feature/local; check "branch missing on GitHub stops" stops feature/local "GitHub にありません" "git push -u origin feature/local だけ" "1 行に並べると push の前に判定"
  git -C "$MAIN" push -q origin feature/x:refs/heads/deep/refs/heads/feature/local 2>/dev/null
  create --head feature/local; check "a longer ref with the same tail does not count" stops feature/local "GitHub にありません"

  git -C "$MAIN" checkout -q feature/x
  prove "$MAIN"
  create --head feature/x; check "matching branch with evidence is silent" silent
  commit_file "$MAIN" src/more.txt
  prove "$MAIN"
  create --head feature/x
  check "different heads stop even with evidence" stops "$(short HEAD)" "$(short HEAD~1)" "違います" push fetch "1 行に並べると push の前に判定"
  create --head feature/x --base '$B'; check "a stop wins over an unjudged base" stops push

  new_repo
  git -C "$MAIN" remote set-url origin "$CASE/gone.git"
  create --head feature/x
  check "a failed connection is told and the local commit is used" notes "通信の失敗" "証拠が無い" "$(short HEAD)"
  prove "$MAIN"
  create --head feature/x; check "a failed connection with evidence" only_note "通信の失敗" "$(short HEAD)"
  git -C "$MAIN" remote remove origin
  create --head feature/x; check "no origin is a failed connection" notes "通信の失敗"
}

group_current() {
  new_repo
  prove "$MAIN"
  create; check "evidence at HEAD is silent" silent
  create --head ''; check "an empty --head means HEAD" silent
  commit_file "$MAIN" src/more.txt
  create; check "an unpushed commit without evidence" notes "push していない commit がある" "origin/feature/x" "証拠が無い" "$(short HEAD)"
  prove "$MAIN"
  create; check "an unpushed commit with evidence" only_note "push していない commit がある"
  git -C "$MAIN" branch --unset-upstream
  create; check "no upstream says nothing" silent
  (cd "$MAIN" && bash scripts/verify.sh t1 run -- false) >/dev/null 2>&1
  create; check "a later FAIL is not evidence" missing

  new_repo
  printf 'exit 3\n' >"$MAIN/scripts/verify.sh"
  create; check "verify.sh that cannot judge" undecided
  rm "$MAIN/scripts/verify.sh"
  create; check "verify.sh is missing" undecided
}

group_block() {
  new_repo
  sed 's/^MISSING_EVIDENCE=warn$/MISSING_EVIDENCE=block/' "$GATE" >"$CASE/gate" && cp "$CASE/gate" "$GATE"
  git -C "$MAIN" commit -qam block
  git -C "$MAIN" push -q origin feature/x 2>/dev/null
  create; check "block stops when there is no evidence" stops "証拠が無い" "$(short HEAD)" "$RUN_HINT"
  MISSING_EVIDENCE=warn create; check "the environment cannot weaken block" stops "証拠が無い"
  create -R o/r; check "block does not stop what cannot be judged" undecided
  git -C "$MAIN" remote set-url origin "$CASE/gone.git"
  create --head feature/x; check "block keeps the connection note" stops "通信の失敗" "証拠が無い"
  prove "$MAIN"
  create; check "block is silent with evidence" silent
  create --head feature/x; check "block does not stop a failed connection" only_note "通信の失敗"
  printf 'exit 3\n' >"$MAIN/scripts/verify.sh"
  create; check "block does not stop a broken verify.sh" undecided
}

group_docs() {
  new_repo
  git -C "$MAIN" checkout -q -b docs/a main
  commit_file "$MAIN" docs/a.md
  commit_file "$MAIN" README.md
  git -C "$MAIN" push -q -u origin docs/a 2>/dev/null
  create; check "docs only needs no evidence" silent
  create --head docs/a; check "docs only through --head" silent
  create --head feature/x; check "a code branch named from a docs branch needs evidence" missing feature/x
  git -C "$MAIN" checkout -q feature/x
  create --head docs/a; check "a docs branch named from a code branch is silent" silent
  git -C "$MAIN" checkout -q docs/a
  create --base feature/x; check "docs only against --base" silent
  commit_file "$MAIN" docs/b.md
  create; check "docs only keeps the push note" only_note "push していない commit がある"
  create --head docs/a; check "docs only still stops on different heads" stops docs/a

  git -C "$MAIN" checkout -q feature/x
  git -C "$MAIN" checkout -q -b docs/on-x
  commit_file "$MAIN" docs/c.md
  create; check "code below the docs needs evidence" missing
  for flags in "-B feature/x" "-Bfeature/x" "--base feature/x" "--base=feature/x" "-fB feature/x"; do
    read -ra list <<<"$flags"
    create "${list[@]}"; check "[$flags] moves the base" silent
  done
  create --base no-such; check "an unknown base falls back to origin/HEAD" missing
  git -C "$MAIN" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/feature/x
  create; check "origin/HEAD is the default base" silent
  create --base main; check "--base comes before origin/HEAD" missing
  git -C "$MAIN" remote set-head origin --delete
  create; check "without origin/HEAD the base is origin/main" missing
  git -C "$MAIN" checkout -q docs/a
  create --base no-such; check "origin/main finds docs only" only_note "push していない commit がある"
  git -C "$MAIN" update-ref -d refs/remotes/origin/main
  git -C "$MAIN" branch --unset-upstream
  create; check "without any base evidence is asked for" missing
}

group_silent_transport() {
  new_repo
  local bin="$CASE/bin" p left=0
  mkdir "$bin"
  printf '#!/bin/bash\necho $$ >>"%s/pids"\n"%s" 120 &\necho $! >>"%s/pids"\nwait\n' "$CASE" "$REAL_SLEEP" "$CASE" >"$bin/ssh-stub"
  printf '#!/bin/bash\necho $$ >>"%s/sleeps"\nexec "%s" "$@"\n' "$CASE" "$REAL_SLEEP" >"$bin/sleep"
  printf '#!/bin/bash\n"%s" 1\nexec git-upload-pack "%s/origin.git"\n' "$REAL_SLEEP" "$CASE" >"$bin/ssh-slow"
  chmod +x "$bin"/*
  git -C "$MAIN" remote set-url origin ssh://host.invalid/repo.git
  git -C "$MAIN" config ssh.variant ssh
  git -C "$MAIN" config core.sshCommand "'$bin/ssh-slow'"
  SECONDS=0
  PATH="$bin:$PATH" create --head feature/x
  check "an answer after 1 second is used" missing
  check "and is not held until the cut" [ "$SECONDS" -lt 7 ]
  check "the fixture can see the waiting process" [ -s "$CASE/sleeps" ]
  for p in $(cat "$CASE/sleeps"); do if kill -0 "$p" 2>/dev/null; then left=1; fi; done
  check "a quick answer leaves no process" [ "$left" -eq 0 ]

  git -C "$MAIN" config core.sshCommand "'$bin/ssh-stub'"
  SECONDS=0
  create --head feature/x
  local took="$SECONDS"
  check "a silent transport is cut and the local commit is used" notes "10 秒で打ち切り" "証拠が無い" "$(short HEAD)"
  check "the wait is about 10 seconds (took $took)" [ "$took" -ge 9 -a "$took" -le 14 ]
  "$REAL_SLEEP" 0.2
  left=0
  for p in $(cat "$CASE/pids"); do if kill -0 "$p" 2>/dev/null; then left=1; kill "$p"; fi; done
  check "the cut leaves no process" [ "$(wc -l <"$CASE/pids")" -eq 2 -a "$left" -eq 0 ]
}

GROUPS_TO_RUN=(words repos head current block docs silent_transport)
make_template
for name in "${GROUPS_TO_RUN[@]}"; do
  (
    GROUP="$name" TALLY="$TMP/$name.tally" N=0 RC=0 OUT="" ERR=""
    : >"$TALLY"
    "group_$name"
    echo end >>"$TALLY"
  ) >"$TMP/$name.out" 2>&1 &
done
wait

TALLY="$TMP/summary.tally"
for name in "${GROUPS_TO_RUN[@]}"; do
  echo "$name"
  cat "$TMP/$name.out"
  [ "$(tail -n 1 "$TMP/$name.tally")" = end ] || bad "the $name group stopped halfway"
done
PASSED="$(cat "$TMP"/*.tally | grep -c '^P$')"
FAILED="$(cat "$TMP"/*.tally | grep -c '^F$')"
echo
printf 'passed %d, failed %d\n' "$PASSED" "$FAILED"
[ "$PASSED" -gt 0 ] && [ "$FAILED" -eq 0 ]
