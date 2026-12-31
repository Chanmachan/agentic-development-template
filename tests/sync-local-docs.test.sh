#!/usr/bin/env bash
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SOURCE_SCRIPT="$REPO_ROOT/scripts/sync-local-docs.sh"

PASS=0
FAIL=0
ok()  { printf '  \033[32mPASS\033[0m %s\n' "$1"; PASS=$((PASS + 1)); }
bad() { printf '  \033[31mFAIL\033[0m %s\n' "$1"; FAIL=$((FAIL + 1)); }

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
SPACE_ROOT="$TMP/sync docs space"
mkdir -p "$SPACE_ROOT"

inject_paths() {
  local dest="$1"
  shift
  while IFS= read -r line; do
    printf '%s\n' "$line"
    if [ "$line" = 'PATHS=(' ]; then
      local p
      for p in "$@"; do
        printf '  %s\n' "$p"
      done
    fi
  done <"$SOURCE_SCRIPT" >"$dest"
  chmod +x "$dest"
  assert_injected_paths "$dest" "$@"
}

prepare_fixture() {
  FIX_MAIN="$SPACE_ROOT/fixture_$$"
  rm -rf "$FIX_MAIN"
  mkdir -p "$FIX_MAIN/main"
  git -C "$FIX_MAIN/main" init -b main -q
  git -C "$FIX_MAIN/main" config user.email "fixture@example.com"
  git -C "$FIX_MAIN/main" config user.name "Fixture"
  printf '%s\n' '/tasks' >>"$FIX_MAIN/main/.gitignore"
  git -C "$FIX_MAIN/main" add .gitignore
  git -C "$FIX_MAIN/main" commit -qm "init"
  mkdir -p "$FIX_MAIN/main/tasks"
}

add_worktree() {
  local branch="$1"
  FIX_WT="$FIX_MAIN/wt"
  git -C "$FIX_MAIN/main" worktree add -b "$branch" "$FIX_WT" -q
}

run_sync() {
  local extra_args="${1:-}"
  set +e
  if [ -n "$extra_args" ]; then
    out="$(cd "$FIX_WT" && bash "$FIX_SCRIPT" $extra_args 2>&1)"
  else
    out="$(cd "$FIX_WT" && bash "$FIX_SCRIPT" 2>&1)"
  fi
  rc=$?
  set -u
}

assert_injected_paths() {
  local script="$1"
  shift
  local n=0 p got
  for p in "$@"; do
    n=$((n + 1))
    got="$(awk -v want="$n" '
      /^PATHS=\($/ { found=1; next }
      found && /^  / { c++; if (c == want) { print; exit } }
      found && /^\)/ { exit }
    ' "$script")"
    if [ "$got" != "  $p" ]; then
      bad "PATHS injection: line $n after PATHS=( want [$p] got [$got]"
      return 1
    fi
  done
  return 0
}

prepare_fixture
add_worktree wt-case1
FIX_SCRIPT="$FIX_MAIN/sync-local-docs.sh"

mkdir -p "$FIX_MAIN/main/docs/mix"
echo 'main-tracked' >"$FIX_MAIN/main/docs/mix/tracked.md"
echo 'main-ignored' >"$FIX_MAIN/main/docs/mix/secret.local"
printf '%s\n' 'docs/mix/*.local' >>"$FIX_MAIN/main/.gitignore"
git -C "$FIX_MAIN/main" add docs/mix/tracked.md .gitignore
git -C "$FIX_MAIN/main" commit -qm "mix on main"

mkdir -p "$FIX_WT/docs/mix"
echo 'wt-tracked' >"$FIX_WT/docs/mix/tracked.md"
git -C "$FIX_WT" add docs/mix/tracked.md
git -C "$FIX_WT" commit -qm "mix on wt"

echo 'main-tracked-v2' >"$FIX_MAIN/main/docs/mix/tracked.md"
echo 'main-ignored-v2' >"$FIX_MAIN/main/docs/mix/secret.local"

inject_paths "$FIX_SCRIPT" '"docs/mix"'
run_sync
if [ "$rc" -eq 0 ] && [ "$(cat "$FIX_WT/docs/mix/tracked.md")" = 'wt-tracked' ] && \
   [ "$(cat "$FIX_WT/docs/mix/secret.local")" = 'main-ignored-v2' ] && \
   printf '%s' "$out" | grep -q '追跡中の 1 件は写しません'; then
  porcelain="$(git -C "$FIX_WT" status --porcelain -- docs/mix/tracked.md)"
  if [ -z "$porcelain" ]; then
    ok "1 mixed folder: tracked stays on wt branch, ignored syncs, clean status"
  else
    bad "1 mixed folder: tracked file shows in porcelain: $porcelain"
  fi
else
  bad "1 mixed folder: rc=$rc tracked/ignored content wrong"
fi

prepare_fixture
add_worktree wt-case2
FIX_SCRIPT="$FIX_MAIN/sync-local-docs.sh"
mkdir -p "$FIX_MAIN/main/docs/only-ignored"
echo 'tracked-main' >"$FIX_MAIN/main/docs/only-ignored/t.md"
git -C "$FIX_MAIN/main" add docs/only-ignored/t.md
git -C "$FIX_MAIN/main" commit -qm "main"

mkdir -p "$FIX_WT/docs/only-ignored"
echo 'edited-wt' >"$FIX_WT/docs/only-ignored/t.md"
git -C "$FIX_WT" add docs/only-ignored/t.md
git -C "$FIX_WT" commit -qm "wt"
echo 'dirty-edit' >"$FIX_WT/docs/only-ignored/t.md"

inject_paths "$FIX_SCRIPT" '"docs/only-ignored"'
run_sync
if [ "$rc" -eq 0 ] && [ "$(cat "$FIX_WT/docs/only-ignored/t.md")" = 'dirty-edit' ]; then
  ok "2 uncommitted edit on tracked file survives sync"
else
  bad "2 uncommitted edit lost rc=$rc"
fi

prepare_fixture
add_worktree wt-case3
FIX_SCRIPT="$FIX_MAIN/sync-local-docs.sh"
mkdir -p "$FIX_MAIN/main/docs"
echo 'main-untracked' >"$FIX_MAIN/main/docs/wt-only.md"
git -C "$FIX_MAIN/main" commit --allow-empty -qm "empty"
mkdir -p "$FIX_WT/docs"
echo 'wt-version' >"$FIX_WT/docs/wt-only.md"
git -C "$FIX_WT" add docs/wt-only.md
git -C "$FIX_WT" commit -qm "track on wt"

inject_paths "$FIX_SCRIPT" '"docs"'
run_sync
if [ "$rc" -eq 0 ] && [ "$(cat "$FIX_WT/docs/wt-only.md")" = 'wt-version' ]; then
  ok "3 untracked on main tracked on wt: wt version kept"
else
  bad "3 wt-only.md wrong rc=$rc"
fi

prepare_fixture
add_worktree wt-case4
FIX_SCRIPT="$FIX_MAIN/sync-local-docs.sh"
mkdir -p "$FIX_MAIN/main/private"
echo 'main-new' >"$FIX_MAIN/main/private/note.local"
printf '%s\n' 'private/' >>"$FIX_MAIN/main/.gitignore"
git -C "$FIX_MAIN/main" add .gitignore
git -C "$FIX_MAIN/main" commit -qm "main"
mkdir -p "$FIX_WT/private"
echo 'wt-stale' >"$FIX_WT/private/note.local"

inject_paths "$FIX_SCRIPT" '"private"'
run_sync
if [ "$rc" -eq 0 ] && [ "$(cat "$FIX_WT/private/note.local")" = 'main-new' ]; then
  ok "4 ignored stale file on wt overwritten from main"
else
  bad "4 stale not overwritten rc=$rc"
fi

prepare_fixture
add_worktree wt-case5
FIX_SCRIPT="$FIX_MAIN/sync-local-docs.sh"
mkdir -p "$FIX_MAIN/main/single"
echo 'ign-main' >"$FIX_MAIN/main/single/file.local"
printf '%s\n' 'single/file.local' >>"$FIX_MAIN/main/.gitignore"
echo 'trk-main' >"$FIX_MAIN/main/single/readme.md"
printf '%s\n' 'glob-main' >"$FIX_MAIN/main/single/[s]*.md"
printf '%s\n' 's2-main' >"$FIX_MAIN/main/single/s2.md"
printf '%s\n' 'single/file.local' 'single/[s]*.md' 'single/s2.md' >>"$FIX_MAIN/main/.gitignore"
git -C "$FIX_MAIN/main" add .gitignore single/readme.md
git -C "$FIX_MAIN/main" commit -qm "main"
mkdir -p "$FIX_WT/single"
echo 'trk-wt' >"$FIX_WT/single/readme.md"
echo 'wt-s1' >"$FIX_WT/single/s1.md"
git -C "$FIX_WT" add single/readme.md single/s1.md
git -C "$FIX_WT" commit -qm "wt"

inject_paths "$FIX_SCRIPT" '"single/file.local"' '"single/readme.md"' '"single/[s]*.md"'
run_sync
if [ "$rc" -eq 0 ] && [ "$(cat "$FIX_WT/single/file.local")" = 'ign-main' ] && \
   [ "$(cat "$FIX_WT/single/readme.md")" = 'trk-wt' ] && \
   [ "$(cat "$FIX_WT/single/[s]*.md")" = 'glob-main' ] && \
   printf '%s' "$out" | grep -q '追跡中の 1 件は写しません'; then
  inject_paths "$FIX_SCRIPT" '"single/[s]*.md"'
  run_sync
  if [ "$rc" -eq 0 ] && ! printf '%s' "$out" | grep -q '追跡中の' && \
     [ "$(cat "$FIX_WT/single/[s]*.md")" = 'glob-main' ] && \
     [ ! -e "$FIX_WT/single/s2.md" ]; then
    ok "5 single PATHS entries: ignored copies, tracked skips, literal glob path"
  else
    bad "5 literal [s]*.md path counted tracked or copy wrong"
  fi
else
  bad "5 single file paths wrong"
fi

prepare_fixture
add_worktree wt-case6
FIX_SCRIPT="$FIX_MAIN/sync-local-docs.sh"
printf '%s\n' 'weird/' >>"$FIX_MAIN/main/.gitignore"
git -C "$FIX_MAIN/main" add .gitignore
git -C "$FIX_MAIN/main" commit -qm "ignore weird"
mkdir -p "$FIX_MAIN/main/weird/dir"
printf '%s\n' 'main' >"$FIX_MAIN/main/weird/my file 日本語.md"
printf '%s\n' 'main' >"$FIX_MAIN/main/weird/dir/[s]ample.md"

inject_paths "$FIX_SCRIPT" '"weird"'
run_sync
if [ "$rc" -eq 0 ] && [ -f "$FIX_WT/weird/my file 日本語.md" ] && \
   [[ -f "$FIX_WT/weird/dir/[s]ample.md" ]]; then
  ok "6 names with space, Unicode, glob chars sync"
else
  bad "6 special names missing after sync"
fi

prepare_fixture
add_worktree wt-case7
FIX_SCRIPT="$FIX_MAIN/sync-local-docs.sh"
mkdir -p "$FIX_MAIN/main/deep/a/b/c"
echo depth >"$FIX_MAIN/main/deep/a/b/c/leaf.txt"
printf '%s\n' 'deep/' >>"$FIX_MAIN/main/.gitignore"
git -C "$FIX_MAIN/main" add .gitignore
git -C "$FIX_MAIN/main" commit -qm "deep"

inject_paths "$FIX_SCRIPT" '"deep"'
run_sync
if [ "$rc" -eq 0 ] && [ "$(cat "$FIX_WT/deep/a/b/c/leaf.txt")" = 'depth' ]; then
  ok "7 deep subfolder file syncs"
else
  bad "7 deep leaf missing"
fi

prepare_fixture
add_worktree wt-case8
FIX_SCRIPT="$FIX_MAIN/sync-local-docs.sh"
mkdir -p "$FIX_MAIN/main/withlink/target"
echo tgt >"$FIX_MAIN/main/withlink/target/x"
ln -s target "$FIX_MAIN/main/withlink/link"
ln -s target/x "$FIX_MAIN/main/withlink/filelink"
printf '%s\n' 'withlink/' >>"$FIX_MAIN/main/.gitignore"
git -C "$FIX_MAIN/main" add .gitignore
git -C "$FIX_MAIN/main" commit -qm "link"

inject_paths "$FIX_SCRIPT" '"withlink"'
run_sync
target_count="$(find "$FIX_WT/withlink/target" -mindepth 1 -maxdepth 1 2>/dev/null | wc -l | tr -d ' ')"
if [ "$rc" -eq 0 ] && [ -L "$FIX_WT/withlink/link" ] && [ "$(readlink "$FIX_WT/withlink/link")" = 'target' ] && \
   [ -L "$FIX_WT/withlink/filelink" ] && [ "$(readlink "$FIX_WT/withlink/filelink")" = 'target/x' ] && \
   [ "$target_count" -eq 1 ] && [ -f "$FIX_WT/withlink/target/x" ]; then
  run_sync
  target_count2="$(find "$FIX_WT/withlink/target" -mindepth 1 -maxdepth 1 2>/dev/null | wc -l | tr -d ' ')"
  if [ "$rc" -eq 0 ] && [ "$target_count2" -eq 1 ] && [ -L "$FIX_WT/withlink/link" ] && \
     [ -L "$FIX_WT/withlink/filelink" ]; then
    ok "8 inner symlink preserved and second run rc 0"
  else
    bad "8 second run failed or extra entries in target (rc=$rc count=$target_count2)"
  fi
else
  bad "8 symlink not preserved (rc=$rc)"
fi

prepare_fixture
add_worktree wt-case9
FIX_SCRIPT="$FIX_MAIN/sync-local-docs.sh"
mkdir -p "$FIX_MAIN/main/leak"
echo leak >"$FIX_MAIN/main/leak/exposed.md"
git -C "$FIX_MAIN/main" add leak/exposed.md
git -C "$FIX_MAIN/main" commit -qm "leak"

inject_paths "$FIX_SCRIPT" '"leak"'
run_sync
if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q '警告'; then
  ok "9 warning when synced file is not gitignored"
else
  bad "9 expected leak warning (rc=$rc)"
fi

prepare_fixture
add_worktree wt-case10
FIX_SCRIPT="$FIX_MAIN/sync-local-docs.sh"
mkdir -p "$FIX_MAIN/main/dry"
echo dry >"$FIX_MAIN/main/dry/f.local"
printf '%s\n' 'dry/' >>"$FIX_MAIN/main/.gitignore"
git -C "$FIX_MAIN/main" add .gitignore
git -C "$FIX_MAIN/main" commit -qm "dry"
mkdir -p "$FIX_MAIN/main/dry-tracked"
echo main-t >"$FIX_MAIN/main/dry-tracked/t.md"
git -C "$FIX_MAIN/main" add dry-tracked/t.md
git -C "$FIX_MAIN/main" commit -qm "dry tracked main"
mkdir -p "$FIX_WT/dry-tracked"
echo wt-t >"$FIX_WT/dry-tracked/t.md"
git -C "$FIX_WT" add dry-tracked/t.md
git -C "$FIX_WT" commit -qm "dry tracked wt"

inject_paths "$FIX_SCRIPT" '"dry"' '"dry-tracked"'
before="$(find "$FIX_WT/dry" 2>/dev/null | wc -l | tr -d ' ')"
before_t="$(cat "$FIX_WT/dry-tracked/t.md")"
run_sync --dry-run
dry_rc=$rc
after="$(find "$FIX_WT/dry" 2>/dev/null | wc -l | tr -d ' ')"
if [ "$dry_rc" -eq 0 ] && [ ! -f "$FIX_WT/dry/f.local" ] && [ "$before" = "$after" ] && \
   [ "$(cat "$FIX_WT/dry-tracked/t.md")" = "$before_t" ] && \
   printf '%s' "$out" | grep -q '追跡中の 1 件は写しません'; then
  ok "10 dry-run copies nothing with rc 0"
else
  bad "10 dry-run failed rc=$dry_rc"
fi

prepare_fixture
add_worktree wt-case11
FIX_SCRIPT="$FIX_MAIN/sync-local-docs.sh"
git -C "$FIX_MAIN/main" commit --allow-empty -qm "empty"

inject_paths "$FIX_SCRIPT" '"no/such/path"'
run_sync
if [ "$rc" -eq 0 ]; then
  ok "11 missing PATH entry skipped rc 0"
else
  bad "11 missing path should rc 0 (rc=$rc)"
fi

prepare_fixture
add_worktree wt-case12
FIX_SCRIPT="$FIX_MAIN/sync-local-docs.sh"
cp "$SOURCE_SCRIPT" "$FIX_SCRIPT"
chmod +x "$FIX_SCRIPT"
if ! grep -A1 '^PATHS=($' "$FIX_SCRIPT" | tail -1 | grep -q '^)'; then
  bad "12 could not confirm empty PATHS in pristine script copy"
fi
run_sync
main_tasks="$(cd "$FIX_MAIN/main/tasks" && pwd -P)"
wt_tasks="$(cd "$FIX_WT/tasks" && pwd -P 2>/dev/null)" || wt_tasks=""
if [ "$rc" -eq 0 ] && [ -L "$FIX_WT/tasks" ] && [ "$wt_tasks" = "$main_tasks" ]; then
  ok "12 empty PATHS rc 0 and tasks symlink to main"
else
  bad "12 empty PATHS or tasks symlink rc=$rc"
fi

prepare_fixture
add_worktree wt-case13
FIX_SCRIPT="$FIX_MAIN/sync-local-docs.sh"
mkdir -p "$FIX_MAIN/main/outer/nested"
git -C "$FIX_MAIN/main/outer/nested" init -q
echo inner >"$FIX_MAIN/main/outer/nested/inner.txt"
printf '%s\n' 'outer/' >>"$FIX_MAIN/main/.gitignore"
git -C "$FIX_MAIN/main" add .gitignore
git -C "$FIX_MAIN/main" commit -qm "nested"

inject_paths "$FIX_SCRIPT" '"outer"'
run_sync
if [ "$rc" -eq 0 ] && [ -f "$FIX_WT/outer/nested/inner.txt" ]; then
  ok "13 nested git repo folder contents sync"
else
  bad "13 nested inner.txt missing"
fi

prepare_fixture
add_worktree wt-case13b
FIX_SCRIPT="$FIX_MAIN/sync-local-docs.sh"
mkdir -p "$FIX_MAIN/main/outer2/nested"
git -C "$FIX_MAIN/main/outer2/nested" init -q
git -C "$FIX_MAIN/main/outer2/nested" config user.email "fixture@example.com"
git -C "$FIX_MAIN/main/outer2/nested" config user.name "Fixture"
echo inner2 >"$FIX_MAIN/main/outer2/nested/inner.txt"
git -C "$FIX_MAIN/main/outer2/nested" add inner.txt
git -C "$FIX_MAIN/main/outer2/nested" commit -qm "inner"
printf '%s\n' 'outer2/' >>"$FIX_MAIN/main/.gitignore"
git -C "$FIX_MAIN/main" add .gitignore
git -C "$FIX_MAIN/main" commit -qm "nested 2"
mkdir -p "$FIX_WT/outer2/nested"
echo wt-inner >"$FIX_WT/outer2/nested/inner.txt"
git -C "$FIX_WT" add outer2/nested/inner.txt
git -C "$FIX_WT" commit -qm "track nested on wt"
echo main-inner-overwrite >"$FIX_MAIN/main/outer2/nested/inner.txt"
echo other-from-main >"$FIX_MAIN/main/outer2/nested/other.txt"

inject_paths "$FIX_SCRIPT" '"outer2"'
run_sync
if [ "$rc" -eq 0 ] && [ "$(cat "$FIX_WT/outer2/nested/inner.txt")" = 'wt-inner' ] && \
   [ "$(cat "$FIX_WT/outer2/nested/other.txt")" = 'other-from-main' ]; then
  ok "13b nested folder with tracked file in wt index: branch version kept"
else
  bad "13b nested tracked inner or other.txt wrong"
fi

prepare_fixture
add_worktree wt-case14a
FIX_SCRIPT="$FIX_MAIN/sync-local-docs.sh"
mkdir -p "$FIX_MAIN/main/realdir"
echo from-main >"$FIX_MAIN/main/realdir/data.txt"
ln -s realdir "$FIX_MAIN/main/linkdir"
printf '%s\n' 'linkdir/' 'realdir/' >>"$FIX_MAIN/main/.gitignore"
git -C "$FIX_MAIN/main" add .gitignore
git -C "$FIX_MAIN/main" commit -qm "symlink dir"

inject_paths "$FIX_SCRIPT" '"linkdir"'
run_sync
if [ "$rc" -eq 0 ] && [ "$(cat "$FIX_WT/linkdir/data.txt" 2>/dev/null)" = 'from-main' ]; then
  ok "14a PATH is symlink to dir: contents sync"
else
  bad "14a symlink dir contents missing"
fi

prepare_fixture
add_worktree wt-case14b
FIX_SCRIPT="$FIX_MAIN/sync-local-docs.sh"
mkdir -p "$FIX_MAIN/main/realdir2"
echo main-data >"$FIX_MAIN/main/realdir2/data.txt"
ln -s realdir2 "$FIX_MAIN/main/linkdir2"
printf '%s\n' 'linkdir2/' 'realdir2/' >>"$FIX_MAIN/main/.gitignore"
git -C "$FIX_MAIN/main" add .gitignore
git -C "$FIX_MAIN/main" commit -qm "symlink dir 2"

mkdir -p "$FIX_WT/linkdir2"
echo wt-data >"$FIX_WT/linkdir2/data.txt"
git -C "$FIX_WT" add linkdir2/data.txt
git -C "$FIX_WT" commit -qm "track under linkdir2"
echo 'main-overwrite' >"$FIX_MAIN/main/realdir2/data.txt"

inject_paths "$FIX_SCRIPT" '"linkdir2"'
run_sync
if [ "$rc" -eq 0 ] && [ "$(cat "$FIX_WT/linkdir2/data.txt")" = 'wt-data' ] && \
   printf '%s' "$out" | grep -q 'フォルダごと写しません'; then
  ok "14b symlink PATH with tracked under: wt version kept"
else
  bad "14b tracked under symlink path overwritten"
fi

prepare_fixture
add_worktree wt-case15
FIX_SCRIPT="$FIX_MAIN/sync-local-docs.sh"
mkdir -p "$FIX_MAIN/main/idx"
echo x >"$FIX_MAIN/main/idx/a.local"
printf '%s\n' 'idx/' >>"$FIX_MAIN/main/.gitignore"
git -C "$FIX_MAIN/main" add .gitignore
git -C "$FIX_MAIN/main" commit -qm "idx"

inject_paths "$FIX_SCRIPT" '"idx"'
ls_before="$(git -C "$FIX_WT" ls-files -s)"
run_sync
ls_after="$(git -C "$FIX_WT" ls-files -s)"
if [ "$rc" -eq 0 ] && [ "$ls_before" = "$ls_after" ]; then
  ok "15 worktree git index unchanged by sync"
else
  bad "15 ls-files -s changed after sync"
fi

prepare_fixture
add_worktree wt-case16
FIX_SCRIPT="$FIX_MAIN/sync-local-docs.sh"
mkdir -p "$FIX_MAIN/main/tmpdir-test"
echo z >"$FIX_MAIN/main/tmpdir-test/z.local"
printf '%s\n' 'tmpdir-test/' >>"$FIX_MAIN/main/.gitignore"
git -C "$FIX_MAIN/main" add .gitignore
git -C "$FIX_MAIN/main" commit -qm "tmpdir"

inject_paths "$FIX_SCRIPT" '"tmpdir-test"'
empty_tmp="$(mktemp -d "$TMP/tmpdir.XXXXXX")"
TMPDIR="$empty_tmp" run_sync
tmp_left="$(find "$empty_tmp" -mindepth 1 2>/dev/null | wc -l | tr -d ' ')"
if [ "$rc" -eq 0 ] && [ "$tmp_left" -eq 0 ]; then
  ok "16 TMPDIR temp dir empty after sync"
else
  bad "16 leftovers in TMPDIR ($tmp_left items)"
fi

prepare_fixture
add_worktree wt-case17a
FIX_SCRIPT="$FIX_MAIN/sync-local-docs.sh"
mkdir -p "$FIX_MAIN/main/p"
echo 'main-x-file' >"$FIX_MAIN/main/p/x"
printf '%s\n' 'p/' >>"$FIX_MAIN/main/.gitignore"
git -C "$FIX_MAIN/main" add .gitignore
git -C "$FIX_MAIN/main" commit -qm "17a main"
mkdir -p "$FIX_WT/p/x"
echo 'wt-nested' >"$FIX_WT/p/x/x"
git -C "$FIX_WT" add p/x/x
git -C "$FIX_WT" commit -qm "17a wt"
echo 'main-x-overwrite' >"$FIX_MAIN/main/p/x"

inject_paths "$FIX_SCRIPT" '"p"'
run_sync
main_tasks="$(cd "$FIX_MAIN/main/tasks" && pwd -P)"
wt_tasks="$(cd "$FIX_WT/tasks" && pwd -P 2>/dev/null)" || wt_tasks=""
if [ "$rc" -eq 0 ] && [ "$(cat "$FIX_WT/p/x/x")" = 'wt-nested' ] && \
   [ -L "$FIX_WT/tasks" ] && [ "$wt_tasks" = "$main_tasks" ]; then
  ok "17a main file p/x vs tracked p/x/x: branch file kept"
else
  bad "17a tracked p/x/x overwritten rc=$rc"
fi

prepare_fixture
add_worktree wt-case17g
FIX_SCRIPT="$FIX_MAIN/sync-local-docs.sh"
mkdir -p "$FIX_MAIN/main/p/d"
echo 'main-dx' >"$FIX_MAIN/main/p/d/x"
echo 'main-z' >"$FIX_MAIN/main/p/z.md"
printf '%s\n' 'p/' >>"$FIX_MAIN/main/.gitignore"
git -C "$FIX_MAIN/main" add .gitignore
git -C "$FIX_MAIN/main" commit -qm "17g main"
mkdir -p "$FIX_WT/p"
rm -rf "$FIX_WT/p/d"
echo 'wt-d-file' >"$FIX_WT/p/d"
git -C "$FIX_WT" add p/d
git -C "$FIX_WT" commit -qm "17g wt"
echo 'main-dx-v2' >"$FIX_MAIN/main/p/d/x"
echo 'main-z-v2' >"$FIX_MAIN/main/p/z.md"

inject_paths "$FIX_SCRIPT" '"p"'
run_sync
main_tasks="$(cd "$FIX_MAIN/main/tasks" && pwd -P)"
wt_tasks="$(cd "$FIX_WT/tasks" && pwd -P 2>/dev/null)" || wt_tasks=""
if [ "$rc" -eq 0 ] && [ "$(cat "$FIX_WT/p/d")" = 'wt-d-file' ] && \
   printf '%s' "$out" | grep -q '写しません' && \
   [ "$(cat "$FIX_WT/p/z.md")" = 'main-z-v2' ] && \
   [ -L "$FIX_WT/tasks" ] && [ "$wt_tasks" = "$main_tasks" ]; then
  ok "17g main dir p/d vs tracked file p/d: z.md still syncs"
else
  bad "17g p/d or z.md wrong rc=$rc"
fi

prepare_fixture
add_worktree wt-case17b
FIX_SCRIPT="$FIX_MAIN/sync-local-docs.sh"
mkdir -p "$FIX_MAIN/main/p"
echo 't-main' >"$FIX_MAIN/main/t.md"
ln -s ../t.md "$FIX_MAIN/main/p/link"
printf '%s\n' 'p/' 't.md' >>"$FIX_MAIN/main/.gitignore"
git -C "$FIX_MAIN/main" add .gitignore
git -C "$FIX_MAIN/main" commit -qm "17b main"
mkdir -p "$FIX_WT/p/link"
echo 'wt-under-link' >"$FIX_WT/p/link/t.md"
git -C "$FIX_WT" add p/link/t.md
git -C "$FIX_WT" commit -qm "17b wt"
echo 't-main-v2' >"$FIX_MAIN/main/t.md"

inject_paths "$FIX_SCRIPT" '"p"'
run_sync
main_tasks="$(cd "$FIX_MAIN/main/tasks" && pwd -P)"
wt_tasks="$(cd "$FIX_WT/tasks" && pwd -P 2>/dev/null)" || wt_tasks=""
if [ "$rc" -eq 0 ] && [ "$(cat "$FIX_WT/p/link/t.md")" = 'wt-under-link' ] && \
   [ ! -L "$FIX_WT/p/link" ] && [ -L "$FIX_WT/tasks" ] && [ "$wt_tasks" = "$main_tasks" ]; then
  ok "17b symlink p/link not replacing tracked p/link/t.md"
else
  bad "17b symlink replaced tracked path rc=$rc link=$(ls -la "$FIX_WT/p/link" 2>&1)"
fi

prepare_fixture
add_worktree wt-case17c
FIX_SCRIPT="$FIX_MAIN/sync-local-docs.sh"
mkdir -p "$FIX_MAIN/main/p/sub"
echo 'main-f' >"$FIX_MAIN/main/p/sub/f"
printf '%s\n' 'p/' >>"$FIX_MAIN/main/.gitignore"
git -C "$FIX_MAIN/main" add .gitignore
git -C "$FIX_MAIN/main" commit -qm "17c main"
mkdir -p "$FIX_WT/real" "$FIX_WT/p"
echo 'wt-f' >"$FIX_WT/real/f"
ln -s ../real "$FIX_WT/p/sub"
git -C "$FIX_WT" add p/sub real/f
git -C "$FIX_WT" commit -qm "17c wt"
echo 'main-f-v2' >"$FIX_MAIN/main/p/sub/f"

inject_paths "$FIX_SCRIPT" '"p"'
run_sync
main_tasks="$(cd "$FIX_MAIN/main/tasks" && pwd -P)"
wt_tasks="$(cd "$FIX_WT/tasks" && pwd -P 2>/dev/null)" || wt_tasks=""
if [ "$rc" -eq 0 ] && [ "$(cat "$FIX_WT/real/f")" = 'wt-f' ] && \
   printf '%s' "$out" | grep -q '写しません' && \
   [ -L "$FIX_WT/tasks" ] && [ "$wt_tasks" = "$main_tasks" ]; then
  ok "17c dst symlink p/sub: tracked real/f not overwritten via main folder"
else
  bad "17c real/f overwritten rc=$rc"
fi

prepare_fixture
add_worktree wt-case17c2
FIX_SCRIPT="$FIX_MAIN/sync-local-docs.sh"
mkdir -p "$FIX_MAIN/main/p/sub"
echo 'main-f' >"$FIX_MAIN/main/p/sub/f"
printf '%s\n' 'p/' >>"$FIX_MAIN/main/.gitignore"
git -C "$FIX_MAIN/main" add .gitignore
git -C "$FIX_MAIN/main" commit -qm "17c2 main"
mkdir -p "$FIX_WT/real" "$FIX_WT/p"
echo 'wt-f2' >"$FIX_WT/real/f"
ln -s ../real "$FIX_WT/p/sub"
git -C "$FIX_WT" add real/f
git -C "$FIX_WT" commit -qm "17c2 wt"
echo 'main-f-v2' >"$FIX_MAIN/main/p/sub/f"

inject_paths "$FIX_SCRIPT" '"p"'
run_sync
main_tasks="$(cd "$FIX_MAIN/main/tasks" && pwd -P)"
wt_tasks="$(cd "$FIX_WT/tasks" && pwd -P 2>/dev/null)" || wt_tasks=""
if [ "$rc" -eq 0 ] && [ "$(cat "$FIX_WT/real/f")" = 'wt-f2' ] && \
   printf '%s' "$out" | grep -q '写しません' && \
   [ -L "$FIX_WT/tasks" ] && [ "$wt_tasks" = "$main_tasks" ]; then
  ok "17c2 untracked dst symlink p/sub: tracked real/f not overwritten"
else
  bad "17c2 real/f overwritten rc=$rc"
fi

prepare_fixture
add_worktree wt-case17d
FIX_SCRIPT="$FIX_MAIN/sync-local-docs.sh"
mkdir -p "$FIX_MAIN/main/p" "$FIX_WT/p"
echo 'wt-keep-t' >"$FIX_WT/p/t.md"
git -C "$FIX_WT" add p/t.md
git -C "$FIX_WT" commit -qm "17d wt t"
echo 't-main' >"$FIX_MAIN/main/p/t.md"
ln -s t.md "$FIX_MAIN/main/p/cur"
printf '%s\n' 'p/' >>"$FIX_MAIN/main/.gitignore"
git -C "$FIX_MAIN/main" add .gitignore
git -C "$FIX_MAIN/main" commit -qm "17d main"

inject_paths "$FIX_SCRIPT" '"p"'
run_sync
rm -f "$FIX_MAIN/main/p/cur"
echo 'cur-real-main' >"$FIX_MAIN/main/p/cur"
run_sync
main_tasks="$(cd "$FIX_MAIN/main/tasks" && pwd -P)"
wt_tasks="$(cd "$FIX_WT/tasks" && pwd -P 2>/dev/null)" || wt_tasks=""
if [ "$rc" -eq 0 ] && [ "$(cat "$FIX_WT/p/t.md")" = 'wt-keep-t' ] && \
   [ ! -L "$FIX_WT/p/cur" ] && [ "$(cat "$FIX_WT/p/cur")" = 'cur-real-main' ] && \
   [ -L "$FIX_WT/tasks" ] && [ "$wt_tasks" = "$main_tasks" ]; then
  ok "17d cur file swap after symlink sync: t.md kept"
else
  bad "17d t.md or cur wrong rc=$rc"
fi

prepare_fixture
add_worktree wt-case17e
FIX_SCRIPT="$FIX_MAIN/sync-local-docs.sh"
mkdir -p "$FIX_MAIN/main/p" "$FIX_MAIN/main/other"
echo 'canonical-other' >"$FIX_MAIN/main/other/target.md"
other_abs="$(cd "$FIX_MAIN/main/other" && pwd)/target.md"
printf '%s\n' 'p/' 'other/' >>"$FIX_MAIN/main/.gitignore"
git -C "$FIX_MAIN/main" add .gitignore
git -C "$FIX_MAIN/main" commit -qm "17e main"
echo 'main-f' >"$FIX_MAIN/main/p/f"
mkdir -p "$FIX_WT/p"
ln -s "$other_abs" "$FIX_WT/p/f"

inject_paths "$FIX_SCRIPT" '"p"'
run_sync
main_tasks="$(cd "$FIX_MAIN/main/tasks" && pwd -P)"
wt_tasks="$(cd "$FIX_WT/tasks" && pwd -P 2>/dev/null)" || wt_tasks=""
if [ "$rc" -eq 0 ] && [ "$(cat "$FIX_MAIN/main/other/target.md")" = 'canonical-other' ] && \
   [ ! -L "$FIX_WT/p/f" ] && [ "$(cat "$FIX_WT/p/f")" = 'main-f' ] && \
   [ -L "$FIX_WT/tasks" ] && [ "$wt_tasks" = "$main_tasks" ]; then
  ok "17e untracked dst symlink p/f does not alter main other file"
else
  bad "17e main other file changed rc=$rc"
fi

prepare_fixture
add_worktree wt-case17f
FIX_SCRIPT="$FIX_MAIN/sync-local-docs.sh"
mkdir -p "$FIX_MAIN/main/hold"
echo 'hold-main' >"$FIX_MAIN/main/hold/inside.md"
mkdir -p "$FIX_MAIN/main/alias"
echo 'alias-main' >"$FIX_MAIN/main/alias/inside.md"
printf '%s\n' 'hold/' 'alias/' >>"$FIX_MAIN/main/.gitignore"
git -C "$FIX_MAIN/main" add .gitignore
git -C "$FIX_MAIN/main" commit -qm "17f main"
mkdir -p "$FIX_WT/hold"
echo 'wt-inside' >"$FIX_WT/hold/inside.md"
git -C "$FIX_WT" add hold/inside.md
git -C "$FIX_WT" commit -qm "17f wt"
ln -s hold "$FIX_WT/alias"
echo 'hold-v2' >"$FIX_MAIN/main/hold/inside.md"

inject_paths "$FIX_SCRIPT" '"alias"'
run_sync
main_tasks="$(cd "$FIX_MAIN/main/tasks" && pwd -P)"
wt_tasks="$(cd "$FIX_WT/tasks" && pwd -P 2>/dev/null)" || wt_tasks=""
if [ "$rc" -eq 0 ] && [ "$(cat "$FIX_WT/hold/inside.md")" = 'wt-inside' ] && \
   printf '%s' "$out" | grep -q '写しません' && \
   [ -L "$FIX_WT/tasks" ] && [ "$wt_tasks" = "$main_tasks" ]; then
  ok "17f PATH is untracked symlink to folder with tracked files"
else
  bad "17f tracked inside overwritten rc=$rc"
fi

prepare_fixture
add_worktree wt-case18
FIX_SCRIPT="$FIX_MAIN/sync-local-docs.sh"
mkdir -p "$FIX_MAIN/main/priv"
git -C "$FIX_MAIN/main/priv" init -q
mkdir -p "$FIX_MAIN/main/priv/docs"
echo 'priv-doc' >"$FIX_MAIN/main/priv/docs/readme.md"
mkdir -p "$FIX_MAIN/main/real18/sub"
echo 'sub-data' >"$FIX_MAIN/main/real18/sub/file.txt"
ln -s real18 "$FIX_MAIN/main/link18"
mkdir -p "$FIX_MAIN/main/slash18"
echo 'slash' >"$FIX_MAIN/main/slash18/x"
ln -s slash18 "$FIX_MAIN/main/linkslash18"
printf '%s\n' 'priv/' 'link18/' 'linkslash18/' 'real18/' 'slash18/' >>"$FIX_MAIN/main/.gitignore"
git -C "$FIX_MAIN/main" add .gitignore
git -C "$FIX_MAIN/main" commit -qm "18 main"

inject_paths "$FIX_SCRIPT" '"priv/docs"' '"link18/sub"' '"linkslash18/"'
run_sync
main_tasks="$(cd "$FIX_MAIN/main/tasks" && pwd -P)"
wt_tasks="$(cd "$FIX_WT/tasks" && pwd -P 2>/dev/null)" || wt_tasks=""
if [ "$rc" -eq 0 ] && [ "$(cat "$FIX_WT/priv/docs/readme.md")" = 'priv-doc' ] && \
   [ "$(cat "$FIX_WT/link18/sub/file.txt")" = 'sub-data' ] && \
   [ "$(cat "$FIX_WT/linkslash18/x")" = 'slash' ] && \
   [ -L "$FIX_WT/tasks" ] && [ "$wt_tasks" = "$main_tasks" ]; then
  ok "18 nested priv/docs, linkdir/sub, trailing-slash symlink sync"
else
  bad "18 partial sync failed rc=$rc"
fi

prepare_fixture
add_worktree wt-case19
FIX_SCRIPT="$FIX_MAIN/sync-local-docs.sh"
mkdir -p "$FIX_MAIN/main/failcopy"
echo 'z' >"$FIX_MAIN/main/failcopy/z.local"
printf '%s\n' 'failcopy/' >>"$FIX_MAIN/main/.gitignore"
git -C "$FIX_MAIN/main" add .gitignore
git -C "$FIX_MAIN/main" commit -qm "19"

inject_paths "$FIX_SCRIPT" '"failcopy"'
TMPDIR="/no/such/synctmpdir/$$" run_sync
main_tasks="$(cd "$FIX_MAIN/main/tasks" && pwd -P)"
wt_tasks="$(cd "$FIX_WT/tasks" && pwd -P 2>/dev/null)" || wt_tasks=""
if [ "$rc" -ne 0 ] && [ -L "$FIX_WT/tasks" ] && [ "$wt_tasks" = "$main_tasks" ]; then
  ok "19 tasks symlink even when TMPDIR makes copy fail"
else
  bad "19 tasks symlink missing after copy fail rc=$rc"
fi

prepare_fixture
add_worktree wt-case20
FIX_SCRIPT="$FIX_MAIN/sync-local-docs.sh"
mkdir -p "$FIX_MAIN/main/warn20"
echo 'main-t' >"$FIX_MAIN/main/warn20/t.md"
printf '%s\n' 'warn20/' >>"$FIX_MAIN/main/.gitignore"
git -C "$FIX_MAIN/main" add .gitignore
git -C "$FIX_MAIN/main" commit -qm "20"
mkdir -p "$FIX_WT/warn20"
echo 'tracked' >"$FIX_WT/warn20/t.md"
git -C "$FIX_WT" add warn20/t.md
git -C "$FIX_WT" commit -qm "20 wt"
echo 'dirty' >"$FIX_WT/warn20/t.md"

inject_paths "$FIX_SCRIPT" '"warn20"'
run_sync
if [ "$rc" -eq 0 ] && [ "$(cat "$FIX_WT/warn20/t.md")" = 'dirty' ] && \
   ! printf '%s' "$out" | grep -q '警告'; then
  ok "20 no leak warning when only tracked file edited"
else
  bad "20 unexpected warning or edit lost rc=$rc"
fi

prepare_fixture
add_worktree wt-case21
FIX_SCRIPT="$FIX_MAIN/sync-local-docs.sh"
mkdir -p "$FIX_MAIN/main/outer21/nested"
git -C "$FIX_MAIN/main/outer21/nested" init -q
git -C "$FIX_MAIN/main/outer21/nested" config user.email "fixture@example.com"
git -C "$FIX_MAIN/main/outer21/nested" config user.name "Fixture"
echo 'inner21' >"$FIX_MAIN/main/outer21/nested/inner.txt"
git -C "$FIX_MAIN/main/outer21/nested" add inner.txt
git -C "$FIX_MAIN/main/outer21/nested" commit -qm "nested commit"
printf '%s\n' 'outer21/' >>"$FIX_MAIN/main/.gitignore"
git -C "$FIX_MAIN/main" add .gitignore
git -C "$FIX_MAIN/main" commit -qm "21"

inject_paths "$FIX_SCRIPT" '"outer21"'
run_sync
run_sync
if [ "$rc" -eq 0 ] && [ "$(cat "$FIX_WT/outer21/nested/inner.txt")" = 'inner21' ]; then
  ok "21 nested repo with commit: two syncs rc 0"
else
  bad "21 double sync failed rc=$rc"
fi

case_probe="$TMP/case-probe-$$"
mkdir -p "$case_probe/a" "$case_probe/b"
if touch "$case_probe/a/x" "$case_probe/b/Y" 2>/dev/null && \
   [ -f "$case_probe/a/x" ] && [ ! -f "$case_probe/a/X" ] && \
   touch "$case_probe/b/Y" 2>/dev/null && [ ! -f "$case_probe/b/y" ]; then
  CASE_SENSITIVE_FS=1
else
  CASE_SENSITIVE_FS=0
fi
rm -rf "$case_probe"

if [ "$(id -u)" -eq 0 ]; then
  SKIP_CHMOD=1
else
  SKIP_CHMOD=0
fi

if [ "$CASE_SENSITIVE_FS" -eq 1 ]; then
  printf '  SKIP 22a case-insensitive icase skip needs case-insensitive FS\n'
else
  prepare_fixture
  add_worktree wt-case22a
  FIX_SCRIPT="$FIX_MAIN/sync-local-docs.sh"
  mkdir -p "$FIX_MAIN/main/docs"
  echo 'main-t' >"$FIX_MAIN/main/docs/t.md"
  echo 'main-docs' >"$FIX_MAIN/main/Docs/x.local"
  printf '%s\n' 'Docs/' >>"$FIX_MAIN/main/.gitignore"
  git -C "$FIX_MAIN/main" add .gitignore
  git -C "$FIX_MAIN/main" add -f docs/t.md
  git -C "$FIX_MAIN/main" commit -qm "22a main"
  mkdir -p "$FIX_WT/docs"
  echo 'wt-t' >"$FIX_WT/docs/t.md"
  git -C "$FIX_WT" add docs/t.md
  git -C "$FIX_WT" commit -qm "22a wt"
  echo 'main-t-v2' >"$FIX_MAIN/main/docs/t.md"
  echo 'main-docs-v2' >"$FIX_MAIN/main/Docs/x.local"
  mkdir -p "$FIX_MAIN/main/tail22a"
  echo 'tail-main' >"$FIX_MAIN/main/tail22a/ok.local"
  printf '%s\n' 'tail22a/' >>"$FIX_MAIN/main/.gitignore"

  inject_paths "$FIX_SCRIPT" '"Docs"' '"tail22a"'
  run_sync
  main_tasks="$(cd "$FIX_MAIN/main/tasks" && pwd -P)"
  wt_tasks="$(cd "$FIX_WT/tasks" && pwd -P 2>/dev/null)" || wt_tasks=""
  if [ "$rc" -eq 0 ] && [ "$(cat "$FIX_WT/docs/t.md")" = 'wt-t' ] && \
     printf '%s' "$out" | grep -q '大文字小文字だけが違う' && \
     [ "$(cat "$FIX_WT/tail22a/ok.local")" = 'tail-main' ] && \
     [ -L "$FIX_WT/tasks" ] && [ "$wt_tasks" = "$main_tasks" ]; then
    ok "22a Docs PATH icase tracked docs/t.md not overwritten"
  else
    bad "22a icase skip failed rc=$rc"
  fi
fi

if [ "$CASE_SENSITIVE_FS" -eq 1 ]; then
  printf '  SKIP 22b case-insensitive icase skip needs case-insensitive FS\n'
else
  prepare_fixture
  add_worktree wt-case22b
  FIX_SCRIPT="$FIX_MAIN/sync-local-docs.sh"
  mkdir -p "$FIX_MAIN/main/docs"
  echo 'main-t' >"$FIX_MAIN/main/docs/t.md"
  echo 'main-T' >"$FIX_MAIN/main/Docs/T.md"
  printf '%s\n' 'Docs/' >>"$FIX_MAIN/main/.gitignore"
  git -C "$FIX_MAIN/main" add .gitignore
  git -C "$FIX_MAIN/main" add -f docs/t.md
  git -C "$FIX_MAIN/main" commit -qm "22b main"
  mkdir -p "$FIX_WT/docs"
  echo 'wt-t' >"$FIX_WT/docs/t.md"
  git -C "$FIX_WT" add docs/t.md
  git -C "$FIX_WT" commit -qm "22b wt"
  echo 'main-T-v2' >"$FIX_MAIN/main/Docs/T.md"
  mkdir -p "$FIX_MAIN/main/tail22b"
  echo 'tail22b-main' >"$FIX_MAIN/main/tail22b/z.local"
  printf '%s\n' 'tail22b/' >>"$FIX_MAIN/main/.gitignore"

  inject_paths "$FIX_SCRIPT" '"Docs/T.md"' '"tail22b"'
  run_sync
  if [ "$rc" -eq 0 ] && [ "$(cat "$FIX_WT/docs/t.md")" = 'wt-t' ] && \
     printf '%s' "$out" | grep -q '大文字小文字だけが違う' && \
     [ "$(cat "$FIX_WT/tail22b/z.local")" = 'tail22b-main' ]; then
    ok "22b Docs/T.md file PATH icase skip"
  else
    bad "22b file icase failed rc=$rc"
  fi
fi

prepare_fixture
add_worktree wt-case22c
FIX_SCRIPT="$FIX_MAIN/sync-local-docs.sh"
mkdir -p "$FIX_MAIN/main/real22"
echo 'main-l' >"$FIX_MAIN/main/real22/t.md"
ln -s real22 "$FIX_MAIN/main/Lnk"
printf '%s\n' 'real22/' 'Lnk' >>"$FIX_MAIN/main/.gitignore"
git -C "$FIX_MAIN/main" add .gitignore
git -C "$FIX_MAIN/main" commit -qm "22c main"
mkdir -p "$FIX_WT/lnk"
echo 'wt-l' >"$FIX_WT/lnk/t.md"
git -C "$FIX_WT" add -f lnk/t.md
git -C "$FIX_WT" commit -qm "22c wt"
echo 'main-l-v2' >"$FIX_MAIN/main/real22/t.md"
mkdir -p "$FIX_MAIN/main/tail22c"
echo 'tail22c-main' >"$FIX_MAIN/main/tail22c/u.local"
printf '%s\n' 'tail22c/' >>"$FIX_MAIN/main/.gitignore"

inject_paths "$FIX_SCRIPT" '"Lnk"' '"tail22c"'
run_sync
if [ "$CASE_SENSITIVE_FS" -eq 1 ]; then
  if [ "$rc" -eq 0 ] && [ "$(cat "$FIX_WT/Lnk/t.md")" = 'main-l-v2' ] && \
     [ "$(cat "$FIX_WT/lnk/t.md")" = 'wt-l' ] && \
     ! printf '%s' "$out" | grep -qE '大文字小文字だけが違う|フォルダごと写しません' && \
     [ "$(cat "$FIX_WT/tail22c/u.local")" = 'tail22c-main' ]; then
    ok "22c case-sensitive FS: Lnk syncs no icase notify"
  else
    bad "22c case-sensitive failed rc=$rc"
  fi
else
  if [ "$rc" -eq 0 ] && [ "$(cat "$FIX_WT/lnk/t.md")" = 'wt-l' ] && \
     printf '%s' "$out" | grep -qE '大文字小文字だけが違う|フォルダごと写しません' && \
     [ "$(cat "$FIX_WT/tail22c/u.local")" = 'tail22c-main' ]; then
    ok "22c symlink Lnk PATH icase tracked lnk/t.md"
  else
    bad "22c symlink icase failed rc=$rc"
  fi
fi

if [ "$CASE_SENSITIVE_FS" -eq 1 ]; then
  printf '  SKIP 22d icase file PATH needs case-insensitive FS\n'
else
  prepare_fixture
  add_worktree wt-case22d
  FIX_SCRIPT="$FIX_MAIN/sync-local-docs.sh"
  mkdir -p "$FIX_MAIN/main/Docs"
  echo 'main-file' >"$FIX_MAIN/main/Docs/t.md"
  printf '%s\n' 'Docs/' >>"$FIX_MAIN/main/.gitignore"
  git -C "$FIX_MAIN/main" add .gitignore
  git -C "$FIX_MAIN/main" commit -qm "22d main"
  mkdir -p "$FIX_WT/docs"
  echo 'wt-t' >"$FIX_WT/docs/t.md"
  git -C "$FIX_WT" add -f docs/t.md
  git -C "$FIX_WT" commit -qm "22d wt"
  echo 'main-file-v2' >"$FIX_MAIN/main/Docs/t.md"
  mkdir -p "$FIX_MAIN/main/tail22d"
  echo 'tail22d-main' >"$FIX_MAIN/main/tail22d/u.local"
  printf '%s\n' 'tail22d/' >>"$FIX_MAIN/main/.gitignore"

  inject_paths "$FIX_SCRIPT" '"Docs/t.md"' '"tail22d"'
  run_sync
  if [ "$rc" -eq 0 ] && [ "$(cat "$FIX_WT/docs/t.md")" = 'wt-t' ] && \
     printf '%s' "$out" | grep -q '大文字小文字だけが違う' && \
     [ "$(cat "$FIX_WT/tail22d/u.local")" = 'tail22d-main' ]; then
    ok "22d Docs/t.md file PATH disk Docs/ only icase skip"
  else
    bad "22d file PATH icase failed rc=$rc"
  fi
fi

if [ "$CASE_SENSITIVE_FS" -eq 1 ]; then
  printf '  SKIP 22e icase folder PATH needs case-insensitive FS\n'
else
  prepare_fixture
  add_worktree wt-case22e
  FIX_SCRIPT="$FIX_MAIN/sync-local-docs.sh"
  mkdir -p "$FIX_MAIN/main/Docs/s"
  echo 'main-s' >"$FIX_MAIN/main/Docs/s/t.md"
  printf '%s\n' 'Docs/' >>"$FIX_MAIN/main/.gitignore"
  git -C "$FIX_MAIN/main" add .gitignore
  git -C "$FIX_MAIN/main" commit -qm "22e main"
  mkdir -p "$FIX_WT/docs/s"
  echo 'wt-s' >"$FIX_WT/docs/s/t.md"
  git -C "$FIX_WT" add -f docs/s/t.md
  git -C "$FIX_WT" commit -qm "22e wt"
  echo 'main-s-v2' >"$FIX_MAIN/main/Docs/s/t.md"
  mkdir -p "$FIX_MAIN/main/tail22e"
  echo 'tail22e-main' >"$FIX_MAIN/main/tail22e/v.local"
  printf '%s\n' 'tail22e/' >>"$FIX_MAIN/main/.gitignore"

  inject_paths "$FIX_SCRIPT" '"Docs/s"' '"tail22e"'
  run_sync
  if [ "$rc" -eq 0 ] && [ "$(cat "$FIX_WT/docs/s/t.md")" = 'wt-s' ] && \
     printf '%s' "$out" | grep -q '大文字小文字だけが違う' && \
     [ "$(cat "$FIX_WT/tail22e/v.local")" = 'tail22e-main' ]; then
    ok "22e Docs/s folder PATH icase skip"
  else
    bad "22e folder icase failed rc=$rc"
  fi
fi

if [ "$CASE_SENSITIVE_FS" -eq 1 ]; then
  printf '  SKIP 22f dry-run icase needs case-insensitive FS\n'
else
  prepare_fixture
  add_worktree wt-case22f
  FIX_SCRIPT="$FIX_MAIN/sync-local-docs.sh"
  mkdir -p "$FIX_MAIN/main/Docs"
  echo 'main-f' >"$FIX_MAIN/main/Docs/t.md"
  printf '%s\n' 'Docs/' >>"$FIX_MAIN/main/.gitignore"
  git -C "$FIX_MAIN/main" add .gitignore
  git -C "$FIX_MAIN/main" commit -qm "22f main"
  mkdir -p "$FIX_WT/docs"
  echo 'wt-f' >"$FIX_WT/docs/t.md"
  git -C "$FIX_WT" add -f docs/t.md
  git -C "$FIX_WT" commit -qm "22f wt"
  echo 'main-f-v2' >"$FIX_MAIN/main/Docs/t.md"
  before="$(cat "$FIX_WT/docs/t.md")"

  inject_paths "$FIX_SCRIPT" '"Docs/t.md"'
  run_sync --dry-run
  if [ "$rc" -eq 0 ] && [ "$(cat "$FIX_WT/docs/t.md")" = "$before" ] && \
     printf '%s' "$out" | grep -q '大文字小文字だけが違う'; then
    ok "22f dry-run icase notify unchanged"
  else
    bad "22f dry-run icase failed rc=$rc"
  fi
fi

if [ "$CASE_SENSITIVE_FS" -eq 0 ]; then
  printf '  SKIP 22g Docs PATH copy needs case-sensitive FS\n'
else
  prepare_fixture
  add_worktree wt-case22g
  FIX_SCRIPT="$FIX_MAIN/sync-local-docs.sh"
  mkdir -p "$FIX_MAIN/main/docs" "$FIX_MAIN/main/Docs"
  echo 'wt-track' >"$FIX_MAIN/main/docs/t.md"
  echo 'main-x' >"$FIX_MAIN/main/Docs/x.md"
  printf '%s\n' 'Docs/' >>"$FIX_MAIN/main/.gitignore"
  git -C "$FIX_MAIN/main" add .gitignore
  git -C "$FIX_MAIN/main" add -f docs/t.md
  git -C "$FIX_MAIN/main" commit -qm "22g main"
  mkdir -p "$FIX_WT/docs"
  echo 'wt-t' >"$FIX_WT/docs/t.md"
  git -C "$FIX_WT" add docs/t.md
  git -C "$FIX_WT" commit -qm "22g wt"

  inject_paths "$FIX_SCRIPT" '"Docs"'
  run_sync
  if [ "$rc" -eq 0 ] && [ "$(cat "$FIX_WT/docs/t.md")" = 'wt-t' ] && \
     [ "$(cat "$FIX_WT/Docs/x.md")" = 'main-x' ] && \
     ! printf '%s' "$out" | grep -q '写しません'; then
    ok "22g case-sensitive Docs PATH copies ignore only"
  else
    bad "22g case-sensitive Docs failed rc=$rc"
  fi
fi

prepare_fixture
add_worktree wt-case23a
FIX_SCRIPT="$FIX_MAIN/sync-local-docs.sh"
mkdir -p "$FIX_MAIN/main/mod/docs"
echo 'main-mod-doc' >"$FIX_MAIN/main/mod/docs/readme.md"
printf '%s\n' 'mod/docs/' >>"$FIX_MAIN/main/.gitignore"
git -C "$FIX_MAIN/main" add .gitignore
git -C "$FIX_MAIN/main" commit -qm "23a main"
mod_sha="$(git -C "$FIX_MAIN/main" rev-parse HEAD)"
git -C "$FIX_WT" update-index --add --cacheinfo 160000,"$mod_sha",mod
git -C "$FIX_WT" commit -qm "23a submodule mod"
mkdir -p "$FIX_WT/mod/docs"
echo 'wt-mod-doc' >"$FIX_WT/mod/docs/readme.md"
echo 'main-mod-v2' >"$FIX_MAIN/main/mod/docs/readme.md"
mkdir -p "$FIX_MAIN/main/tail23a"
echo 'tail23a-main' >"$FIX_MAIN/main/tail23a/a.local"
printf '%s\n' 'tail23a/' >>"$FIX_MAIN/main/.gitignore"

inject_paths "$FIX_SCRIPT" '"mod/docs"' '"tail23a"'
run_sync
if [ "$rc" -eq 0 ] && [ "$(cat "$FIX_WT/mod/docs/readme.md" 2>/dev/null)" = 'wt-mod-doc' ] && \
   printf '%s' "$out" | grep -q '親フォルダが submodule です' && \
   [ "$(cat "$FIX_WT/tail23a/a.local")" = 'tail23a-main' ]; then
  ok "23a mod/docs skipped when mod is submodule"
else
  bad "23a submodule skip failed rc=$rc"
fi

prepare_fixture
add_worktree wt-case23b
FIX_SCRIPT="$FIX_MAIN/sync-local-docs.sh"
mkdir -p "$FIX_MAIN/main/Mod/docs"
echo 'main-modb' >"$FIX_MAIN/main/Mod/docs/t.md"
printf '%s\n' 'Mod/docs/' >>"$FIX_MAIN/main/.gitignore"
git -C "$FIX_MAIN/main" add .gitignore
git -C "$FIX_MAIN/main" commit -qm "23b main"
mod_sha="$(git -C "$FIX_MAIN/main" rev-parse HEAD)"
git -C "$FIX_WT" update-index --add --cacheinfo 160000,"$mod_sha",mod
git -C "$FIX_WT" commit -qm "23b submodule mod"
mkdir -p "$FIX_WT/Mod/docs"
echo 'wt-stale' >"$FIX_WT/Mod/docs/t.md"
mkdir -p "$FIX_MAIN/main/tail23b"
echo 'tail23b-main' >"$FIX_MAIN/main/tail23b/b.local"
printf '%s\n' 'tail23b/' >>"$FIX_MAIN/main/.gitignore"

inject_paths "$FIX_SCRIPT" '"Mod/docs"' '"tail23b"'
run_sync
if [ "$CASE_SENSITIVE_FS" -eq 1 ]; then
  if [ "$rc" -eq 0 ] && [ "$(cat "$FIX_WT/Mod/docs/t.md")" = 'main-modb' ] && \
     ! printf '%s' "$out" | grep -q '親フォルダが submodule です' && \
     [ "$(cat "$FIX_WT/tail23b/b.local")" = 'tail23b-main' ]; then
    ok "23b case-sensitive Mod/docs syncs no submodule notify"
  else
    bad "23b case-sensitive failed rc=$rc"
  fi
else
  if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q '親フォルダが submodule です' && \
     [ "$(cat "$FIX_WT/Mod/docs/t.md")" = 'wt-stale' ] && \
     [ "$(cat "$FIX_WT/tail23b/b.local")" = 'tail23b-main' ]; then
    ok "23b Mod/docs icase parent submodule mod"
  else
    bad "23b icase submodule notify failed rc=$rc"
  fi
fi

prepare_fixture
add_worktree wt-case23c
FIX_SCRIPT="$FIX_MAIN/sync-local-docs.sh"
mkdir -p "$FIX_MAIN/main/a/docs"
echo 'main-a-doc' >"$FIX_MAIN/main/a/docs/x.md"
printf '%s\n' 'a/docs/' >>"$FIX_MAIN/main/.gitignore"
git -C "$FIX_MAIN/main" add .gitignore
git -C "$FIX_MAIN/main" commit -qm "23c main"
mod_sha="$(git -C "$FIX_MAIN/main" rev-parse HEAD)"
git -C "$FIX_WT" update-index --add --cacheinfo 160000,"$mod_sha",a/mod
git -C "$FIX_WT" commit -qm "23c a/mod submodule"
mkdir -p "$FIX_WT/a/mod"
echo 'inside-sub' >"$FIX_WT/a/mod/inner.txt"

inject_paths "$FIX_SCRIPT" '"a/docs"'
run_sync
if [ "$rc" -eq 0 ] && [ "$(cat "$FIX_WT/a/docs/x.md")" = 'main-a-doc' ] && \
   ! printf '%s' "$out" | grep -q '親フォルダが submodule です'; then
  ok "23c a/docs syncs when only a/mod is submodule"
else
  bad "23c wrongly skipped a/docs rc=$rc"
fi

prepare_fixture
add_worktree wt-case23d
FIX_SCRIPT="$FIX_MAIN/sync-local-docs.sh"
mkdir -p "$FIX_MAIN/main/mod/docs"
echo 'main-d' >"$FIX_MAIN/main/mod/docs/d.md"
printf '%s\n' 'mod/docs/' >>"$FIX_MAIN/main/.gitignore"
git -C "$FIX_MAIN/main" add .gitignore
git -C "$FIX_MAIN/main" commit -qm "23d main"
mkdir -p "$FIX_WT/mod/docs"
echo 'wt-d' >"$FIX_WT/mod/docs/d.md"
mod_sha="$(git -C "$FIX_MAIN/main" rev-parse HEAD)"
git -C "$FIX_WT" update-index --add --cacheinfo 160000,"$mod_sha",mod
git -C "$FIX_WT" commit -qm "23d mod submodule"
before_d="$(cat "$FIX_WT/mod/docs/d.md")"

inject_paths "$FIX_SCRIPT" '"mod/docs"'
run_sync --dry-run
if [ "$rc" -eq 0 ] && [ "$(cat "$FIX_WT/mod/docs/d.md")" = "$before_d" ] && \
   printf '%s' "$out" | grep -q '親フォルダが submodule です'; then
  ok "23d dry-run submodule notify unchanged"
else
  bad "23d dry-run submodule failed rc=$rc"
fi

if [ "$SKIP_CHMOD" -eq 1 ]; then
  printf '  SKIP 24a chmod tests need non-root\n'
else
  prepare_fixture
  add_worktree wt-case24a
  FIX_SCRIPT="$FIX_MAIN/sync-local-docs.sh"
  mkdir -p "$FIX_MAIN/main/a" "$FIX_MAIN/main/b" "$FIX_MAIN/main/c"
  echo 'fail-a' >"$FIX_MAIN/main/a/no.read"
  chmod 000 "$FIX_MAIN/main/a/no.read"
  echo 'ok-b' >"$FIX_MAIN/main/b/b.md"
  echo 'ok-c' >"$FIX_MAIN/main/c/c.md"
  printf '%s\n' 'a/' 'b/' 'c/' >>"$FIX_MAIN/main/.gitignore"
  git -C "$FIX_MAIN/main" add .gitignore
  git -C "$FIX_MAIN/main" commit -qm "24a main"

  inject_paths "$FIX_SCRIPT" '"a/no.read"' '"b"' '"c"'
  run_sync
  chmod 644 "$FIX_MAIN/main/a/no.read" 2>/dev/null || true
  main_tasks="$(cd "$FIX_MAIN/main/tasks" && pwd -P)"
  wt_tasks="$(cd "$FIX_WT/tasks" && pwd -P 2>/dev/null)" || wt_tasks=""
  if [ "$rc" -eq 1 ] && [ "$(cat "$FIX_WT/b/b.md")" = 'ok-b' ] && \
     [ "$(cat "$FIX_WT/c/c.md")" = 'ok-c' ] && \
     printf '%s' "$out" | grep -q '写せませんでした' && \
     printf '%s' "$out" | grep -q '写せなかったか、確かめられなかったものがあります' && \
     [ -L "$FIX_WT/tasks" ] && [ "$wt_tasks" = "$main_tasks" ]; then
    ok "24a unreadable file: later PATHS sync rc 1"
  else
    bad "24a partial sync failed rc=$rc"
  fi
fi

if [ "$SKIP_CHMOD" -eq 1 ]; then
  printf '  SKIP 24b chmod tests need non-root\n'
else
  prepare_fixture
  add_worktree wt-case24b
  FIX_SCRIPT="$FIX_MAIN/sync-local-docs.sh"
  mkdir -p "$FIX_MAIN/main/syn/ok" "$FIX_MAIN/main/syn/bad" "$FIX_MAIN/main/after"
  echo 'good' >"$FIX_MAIN/main/syn/ok/g.md"
  echo 'secret' >"$FIX_MAIN/main/syn/bad/hidden.md"
  chmod 000 "$FIX_MAIN/main/syn/bad"
  ln -s syn "$FIX_MAIN/main/SynL"
  echo 'after' >"$FIX_MAIN/main/after/a.md"
  printf '%s\n' 'syn/' 'SynL' 'after/' >>"$FIX_MAIN/main/.gitignore"
  git -C "$FIX_MAIN/main" add .gitignore
  git -C "$FIX_MAIN/main" commit -qm "24b main"

  inject_paths "$FIX_SCRIPT" '"SynL"' '"after"'
  run_sync
  chmod 755 "$FIX_MAIN/main/syn/bad" 2>/dev/null || true
  if [ "$rc" -eq 1 ] && [ "$(cat "$FIX_WT/SynL/ok/g.md")" = 'good' ] && \
     [ "$(cat "$FIX_WT/after/a.md")" = 'after' ] && \
     printf '%s' "$out" | grep -q '写せなかったか、確かめられなかったものがあります'; then
    ok "24b symlink dir unreadable subfolder partial rc 1"
  else
    bad "24b symlink partial failed rc=$rc"
  fi
fi

if [ "$SKIP_CHMOD" -eq 1 ]; then
  printf '  SKIP 24c chmod tests need non-root\n'
else
  prepare_fixture
  add_worktree wt-case24c
  FIX_SCRIPT="$FIX_MAIN/sync-local-docs.sh"
  mkdir -p "$FIX_MAIN/main/q/ok" "$FIX_MAIN/main/q/noread"
  echo 'q-ok' >"$FIX_MAIN/main/q/ok/f.md"
  echo 'q-hid' >"$FIX_MAIN/main/q/noread/h.md"
  chmod 000 "$FIX_MAIN/main/q/noread"
  printf '%s\n' 'q/' >>"$FIX_MAIN/main/.gitignore"
  git -C "$FIX_MAIN/main" add .gitignore
  git -C "$FIX_MAIN/main" commit -qm "24c main"

  inject_paths "$FIX_SCRIPT" '"q"'
  run_sync
  chmod 755 "$FIX_MAIN/main/q/noread" 2>/dev/null || true
  if [ "$rc" -eq 1 ] && [ "$(cat "$FIX_WT/q/ok/f.md")" = 'q-ok' ] && \
     printf '%s' "$out" | grep -q '写せなかったか、確かめられなかったものがあります' && \
     printf '%s' "$out" | grep -qi 'permission'; then
    ok "24c folder with unreadable subdir shows git warning rc 1"
  else
    bad "24c unreadable subdir failed rc=$rc"
  fi
fi

if [ "$SKIP_CHMOD" -eq 1 ]; then
  printf '  SKIP 24d chmod tests need non-root\n'
else
  prepare_fixture
  add_worktree wt-case24d
  FIX_SCRIPT="$FIX_MAIN/sync-local-docs.sh"
  mkdir -p "$FIX_MAIN/main/q" "$FIX_MAIN/main/nxt"
  echo 'main-cur' >"$FIX_MAIN/main/q/cur.local"
  echo 'main-nxt' >"$FIX_MAIN/main/nxt/z.md"
  printf '%s\n' 'q/' 'nxt/' >>"$FIX_MAIN/main/.gitignore"
  git -C "$FIX_MAIN/main" add .gitignore
  git -C "$FIX_MAIN/main" commit -qm "24d main"
  mkdir -p "$FIX_WT/q"
  echo 'victim' >"$FIX_WT/q/victim.local"
  ln -s victim.local "$FIX_WT/q/cur.local"
  chmod 555 "$FIX_WT/q"

  inject_paths "$FIX_SCRIPT" '"q"' '"nxt"'
  run_sync
  chmod 755 "$FIX_WT/q" 2>/dev/null || true
  if [ "$rc" -eq 1 ] && [ "$(cat "$FIX_WT/q/victim.local")" = 'victim' ] && \
     [ "$(cat "$FIX_WT/nxt/z.md")" = 'main-nxt' ] && \
     printf '%s' "$out" | grep -q '写せなかったか、確かめられなかったものがあります'; then
    ok "24d cannot rm symlink under chmod 555 q next PATH syncs"
  else
    bad "24d symlink rm fail partial rc=$rc victim=$(cat "$FIX_WT/q/victim.local" 2>&1)"
  fi
fi

if [ "$SKIP_CHMOD" -eq 1 ]; then
  printf '  SKIP 24e chmod tests need non-root\n'
else
  prepare_fixture
  add_worktree wt-case24e
  FIX_SCRIPT="$FIX_MAIN/sync-local-docs.sh"
  mkdir -p "$FIX_MAIN/main/real24"
  echo 'bad-a' >"$FIX_MAIN/main/real24/a.md"
  echo 'ok-b' >"$FIX_MAIN/main/real24/b.md"
  chmod 000 "$FIX_MAIN/main/real24/a.md"
  ln -s real24 "$FIX_MAIN/main/Lk24"
  printf '%s\n' 'real24/' 'Lk24' >>"$FIX_MAIN/main/.gitignore"
  git -C "$FIX_MAIN/main" add .gitignore
  git -C "$FIX_MAIN/main" commit -qm "24e main"

  inject_paths "$FIX_SCRIPT" '"Lk24"'
  run_sync
  chmod 644 "$FIX_MAIN/main/real24/a.md" 2>/dev/null || true
  main_tasks="$(cd "$FIX_MAIN/main/tasks" && pwd -P)"
  wt_tasks="$(cd "$FIX_WT/tasks" && pwd -P 2>/dev/null)" || wt_tasks=""
  if [ "$rc" -eq 1 ] && [ "$(cat "$FIX_WT/Lk24/b.md")" = 'ok-b' ] && \
     printf '%s' "$out" | grep -q 'Lk24/a.md を写せませんでした' && \
     printf '%s' "$out" | grep -q '写せなかったか、確かめられなかったものがあります' && \
     [ -L "$FIX_WT/tasks" ] && [ "$wt_tasks" = "$main_tasks" ]; then
    ok "24e symlink PATH Lk24 unreadable a.md partial rc 1"
  else
    bad "24e symlink unreadable file failed rc=$rc"
  fi
fi

prepare_fixture
add_worktree wt-case25
FIX_SCRIPT="$FIX_MAIN/sync-local-docs.sh"
mkdir -p "$FIX_MAIN/main/x/corrupt25"
echo 'corrupt-main' >"$FIX_MAIN/main/x/corrupt25/x.local"
printf '%s\n' 'x/corrupt25/' >>"$FIX_MAIN/main/.gitignore"
git -C "$FIX_MAIN/main" add .gitignore
git -C "$FIX_MAIN/main" commit -qm "25 main"
wt_git_dir="$(git -C "$FIX_WT" rev-parse --absolute-git-dir)"
printf '%s' 'junk' >"$wt_git_dir/index"

inject_paths "$FIX_SCRIPT" '"x/corrupt25"'
run_sync
main_tasks="$(cd "$FIX_MAIN/main/tasks" && pwd -P)"
wt_tasks="$(cd "$FIX_WT/tasks" && pwd -P 2>/dev/null)" || wt_tasks=""
if [ "$rc" -ne 0 ] && [ ! -f "$FIX_WT/x/corrupt25/x.local" ] && \
   ! printf '%s' "$out" | grep -q '項目を同期し' && \
   [ -L "$FIX_WT/tasks" ] && [ "$wt_tasks" = "$main_tasks" ]; then
  ok "25 broken worktree index: no copy no success line tasks symlink"
else
  bad "25 corrupt index wrong rc=$rc synced=$([ -f "$FIX_WT/x/corrupt25/x.local" ] && echo yes || echo no)"
fi

prepare_fixture
add_worktree wt-case26a
FIX_SCRIPT="$FIX_MAIN/sync-local-docs.sh"
mkdir -p "$FIX_MAIN/main/mod/docs" "$FIX_MAIN/main/a/mod/docs"
echo 'main-mod26' >"$FIX_MAIN/main/mod/docs/a.md"
echo 'main-amod26' >"$FIX_MAIN/main/a/mod/docs/b.md"
printf '%s\n' 'mod/docs/' 'a/mod/docs/' >>"$FIX_MAIN/main/.gitignore"
git -C "$FIX_MAIN/main" add .gitignore
git -C "$FIX_MAIN/main" commit -qm "26a main"
mod_sha="$(git -C "$FIX_MAIN/main" rev-parse HEAD)"
git -C "$FIX_WT" update-index --add --cacheinfo 160000,"$mod_sha",mod
git -C "$FIX_WT" update-index --add --cacheinfo 160000,"$mod_sha",a/mod
git -C "$FIX_WT" commit -qm "26a submodules"
mkdir -p "$FIX_WT/mod/docs" "$FIX_WT/a/mod/docs"
echo 'wt-mod26' >"$FIX_WT/mod/docs/a.md"
echo 'wt-amod26' >"$FIX_WT/a/mod/docs/b.md"

inject_paths "$FIX_SCRIPT" '"./mod/docs"' '"a//mod/docs"'
run_sync
if [ "$rc" -eq 0 ] && [ "$(cat "$FIX_WT/mod/docs/a.md")" = 'wt-mod26' ] && \
   [ "$(cat "$FIX_WT/a/mod/docs/b.md")" = 'wt-amod26' ] && \
   printf '%s' "$out" | grep -q '親フォルダが submodule です'; then
  ok "26a normalized PATHS submodule skip"
else
  bad "26a submodule norm failed rc=$rc"
fi

if [ "$CASE_SENSITIVE_FS" -eq 1 ]; then
  printf '  SKIP 26b Docs// icase needs case-insensitive FS\n'
else
  prepare_fixture
  add_worktree wt-case26b
  FIX_SCRIPT="$FIX_MAIN/sync-local-docs.sh"
  mkdir -p "$FIX_MAIN/main/Docs/s"
  echo 'main-s26' >"$FIX_MAIN/main/Docs/s/t.md"
  printf '%s\n' 'Docs/' >>"$FIX_MAIN/main/.gitignore"
  git -C "$FIX_MAIN/main" add .gitignore
  git -C "$FIX_MAIN/main" commit -qm "26b main"
  mkdir -p "$FIX_WT/docs/s"
  echo 'wt-s26' >"$FIX_WT/docs/s/t.md"
  git -C "$FIX_WT" add -f docs/s/t.md
  git -C "$FIX_WT" commit -qm "26b wt tracked"

  inject_paths "$FIX_SCRIPT" '"Docs//"'
  run_sync
  if [ "$rc" -eq 0 ] && [ "$(cat "$FIX_WT/docs/s/t.md")" = 'wt-s26' ] && \
     printf '%s' "$out" | grep -q '大文字小文字だけが違う'; then
    ok "26b Docs// PATH icase tracked docs/s/t.md not overwritten"
  else
    bad "26b Docs// icase failed rc=$rc"
  fi
fi

prepare_fixture
add_worktree wt-case26e
FIX_SCRIPT="$FIX_MAIN/sync-local-docs.sh"
mkdir -p "$FIX_MAIN/main/docs/s"
echo 'main-i' >"$FIX_MAIN/main/docs/i.local"
echo 'main-s26e' >"$FIX_MAIN/main/docs/s/t.md"
printf '%s\n' 'docs/i.local' 'docs/s/' >>"$FIX_MAIN/main/.gitignore"
git -C "$FIX_MAIN/main" add .gitignore
git -C "$FIX_MAIN/main" commit -qm "26e main"
mkdir -p "$FIX_WT/docs/s"
echo 'wt-s26e' >"$FIX_WT/docs/s/t.md"
git -C "$FIX_WT" add -f docs/s/t.md
git -C "$FIX_WT" commit -qm "26e wt tracked"

inject_paths "$FIX_SCRIPT" '"docs//"'
run_sync
if [ "$rc" -eq 0 ] && [ "$(cat "$FIX_WT/docs/s/t.md")" = 'wt-s26e' ] && \
   [ "$(cat "$FIX_WT/docs/i.local")" = 'main-i' ]; then
  ok "26e docs// PATH: tracked kept ignore copied"
else
  bad "26e docs// norm failed rc=$rc"
fi

prepare_fixture
add_worktree wt-case26c
FIX_SCRIPT="$FIX_MAIN/sync-local-docs.sh"
mkdir -p "$FIX_MAIN/main/docs"
echo 'main-ign26' >"$FIX_MAIN/main/docs/only.local"
printf '%s\n' 'docs/*.local' >>"$FIX_MAIN/main/.gitignore"
git -C "$FIX_MAIN/main" add .gitignore
git -C "$FIX_MAIN/main" commit -qm "26c main"
sub_sha="$(git -C "$FIX_MAIN/main" rev-parse HEAD)"
git -C "$FIX_WT" update-index --add --cacheinfo 160000,"$sub_sha",m
git -C "$FIX_WT" commit -qm "26c submodule m"

inject_paths "$FIX_SCRIPT" '"./docs"'
run_sync
if [ "$rc" -eq 0 ] && [ "$(cat "$FIX_WT/docs/only.local")" = 'main-ign26' ] && \
   ! printf '%s' "$out" | grep -q '親フォルダが submodule です'; then
  ok "26c ./docs syncs ignore file submodule m not parent"
else
  bad "26c ./docs failed rc=$rc"
fi

if [ "$SKIP_CHMOD" -eq 1 ]; then
  printf '  SKIP 27 chmod tests need non-root\n'
else
  prepare_fixture
  add_worktree wt-case27
  FIX_SCRIPT="$FIX_MAIN/sync-local-docs.sh"
  mkdir -p "$FIX_MAIN/main/q27"
  echo 'target-t' >"$FIX_MAIN/main/q27/t"
  ln -s t "$FIX_MAIN/main/q27/ln27"
  printf '%s\n' 'q27/' >>"$FIX_MAIN/main/.gitignore"
  git -C "$FIX_MAIN/main" add .gitignore
  git -C "$FIX_MAIN/main" commit -qm "27 main"
  mkdir -p "$FIX_WT/q27"
  echo 'old-t' >"$FIX_WT/q27/t"
  chmod 555 "$FIX_WT/q27"

  inject_paths "$FIX_SCRIPT" '"q27"'
  run_sync
  chmod 755 "$FIX_WT/q27" 2>/dev/null || true
  if [ "$rc" -eq 1 ] && printf '%s' "$out" | grep -q 'q27/ln27 を写せませんでした' && \
     [ "$(cat "$FIX_WT/q27/t")" = 'target-t' ] && \
     printf '%s' "$out" | grep -q '写せなかったか、確かめられなかったものがあります'; then
    ok "27 chmod 555 q27 cannot copy symlink rc 1"
  else
    bad "27 q27 copy fail wrong rc=$rc"
  fi
fi

prepare_fixture
add_worktree wt-case26d
FIX_SCRIPT="$FIX_MAIN/sync-local-docs.sh"
echo 'main-top26' >"$FIX_MAIN/main/top26.local"
printf '%s\n' 'top26.local' >>"$FIX_MAIN/main/.gitignore"
git -C "$FIX_MAIN/main" add .gitignore
git -C "$FIX_MAIN/main" commit -qm "26d main"
mkdir -p "$FIX_MAIN/main/next26"
echo 'main-next26' >"$FIX_MAIN/main/next26/z.local"
printf '%s\n' 'next26/' >>"$FIX_MAIN/main/.gitignore"
git -C "$FIX_MAIN/main" add .gitignore
git -C "$FIX_MAIN/main" commit -qm "26d next26"

inject_paths "$FIX_SCRIPT" '"./"' '"next26"'
run_sync
if [ "$rc" -eq 0 ] && [ "$(cat "$FIX_WT/top26.local")" = 'main-top26' ] && \
   [ "$(cat "$FIX_WT/next26/z.local")" = 'main-next26' ]; then
  ok "26d ./ PATH and next26 both sync"
else
  bad "26d ./ norm failed rc=$rc"
fi

prepare_fixture
add_worktree wt-case26f
FIX_SCRIPT="$FIX_MAIN/sync-local-docs.sh"
mkdir -p "$FIX_MAIN/main/docs"
echo 'main-docs26f' >"$FIX_MAIN/main/docs/x.local"
printf '%s\n' 'docs/' >>"$FIX_MAIN/main/.gitignore"
git -C "$FIX_MAIN/main" add .gitignore
git -C "$FIX_MAIN/main" commit -qm "26f main"

inject_paths "$FIX_SCRIPT" '"/docs"'
run_sync
if [ "$rc" -ne 0 ] && [ ! -f "$FIX_WT/docs/x.local" ]; then
  ok "26f /docs PATH git failure no copy"
else
  bad "26f /docs should fail rc=$rc"
fi

prepare_fixture
add_worktree wt-case26g
FIX_SCRIPT="$FIX_MAIN/sync-local-docs.sh"
mkdir -p "$FIX_MAIN/main/x" "$FIX_MAIN/main/mod/docs"
echo 'main-x' >"$FIX_MAIN/main/x/keep.local"
echo 'main-mod26g' >"$FIX_MAIN/main/mod/docs/r.md"
printf '%s\n' 'x/' 'mod/docs/' >>"$FIX_MAIN/main/.gitignore"
git -C "$FIX_MAIN/main" add .gitignore
git -C "$FIX_MAIN/main" commit -qm "26g main"
mod_sha="$(git -C "$FIX_MAIN/main" rev-parse HEAD)"
git -C "$FIX_WT" update-index --add --cacheinfo 160000,"$mod_sha",mod
git -C "$FIX_WT" commit -qm "26g submodule mod"
mkdir -p "$FIX_WT/mod/docs"
echo 'wt-mod26g' >"$FIX_WT/mod/docs/r.md"
mkdir -p "$FIX_MAIN/main/tail26g"
echo 'tail26g-main' >"$FIX_MAIN/main/tail26g/w.local"
printf '%s\n' 'tail26g/' >>"$FIX_MAIN/main/.gitignore"

inject_paths "$FIX_SCRIPT" '"x/../mod/docs"' '"tail26g"'
run_sync
if [ "$rc" -eq 0 ] && [ "$(cat "$FIX_WT/mod/docs/r.md")" = 'wt-mod26g' ] && \
   printf '%s' "$out" | grep -qF '.. を含む綴りは使えません' && \
   [ "$(cat "$FIX_WT/tail26g/w.local")" = 'tail26g-main' ]; then
  ok "26g x/../mod/docs dotdot skip tail syncs"
else
  bad "26g dotdot skip failed rc=$rc"
fi

if [ "$CASE_SENSITIVE_FS" -eq 1 ]; then
  printf '  SKIP 22h core.ignorecase=false needs case-insensitive FS\n'
else
  prepare_fixture
  add_worktree wt-case22h
  FIX_SCRIPT="$FIX_MAIN/sync-local-docs.sh"
  git -C "$FIX_MAIN/main" config core.ignorecase false
  mkdir -p "$FIX_MAIN/main/docs/Sub"
  echo 'main-sub' >"$FIX_MAIN/main/docs/Sub/t.md"
  echo 'main-ign22h' >"$FIX_MAIN/main/docs/only22h.local"
  printf '%s\n' 'docs/*.local' 'docs/Sub/' >>"$FIX_MAIN/main/.gitignore"
  git -C "$FIX_MAIN/main" add .gitignore
  git -C "$FIX_MAIN/main" commit -qm "22h main"
  git -C "$FIX_WT" config core.ignorecase false
  mkdir -p "$FIX_WT/docs/sub"
  echo 'wt-sub22h' >"$FIX_WT/docs/sub/t.md"
  git -C "$FIX_WT" add -f docs/sub/t.md
  git -C "$FIX_WT" commit -qm "22h wt tracked"

  inject_paths "$FIX_SCRIPT" '"docs"'
  run_sync
  if [ "$rc" -eq 0 ] && [ "$(cat "$FIX_WT/docs/sub/t.md")" = 'wt-sub22h' ] && \
     [ "$(cat "$FIX_WT/docs/only22h.local")" = 'main-ign22h' ]; then
    ok "22h docs PATH ignorecase false no icase overwrite"
  else
    bad "22h ignorecase false failed rc=$rc sub=$(cat "$FIX_WT/docs/sub/t.md" 2>&1)"
  fi
fi

prepare_fixture
add_worktree wt-case26h
FIX_SCRIPT="$FIX_MAIN/sync-local-docs.sh"
mkdir -p "$FIX_MAIN/main/leak26"
echo 'main-leak-not-ignored' >"$FIX_MAIN/main/leak26/exposed.md"
printf '%s\n' 'leak26/*.local' >>"$FIX_MAIN/main/.gitignore"
git -C "$FIX_MAIN/main" add .gitignore
git -C "$FIX_MAIN/main" commit -qm "26h main"

inject_paths "$FIX_SCRIPT" '"./leak26"'
run_sync
if [ "$rc" -eq 0 ] && [ "$(cat "$FIX_WT/leak26/exposed.md")" = 'main-leak-not-ignored' ] && \
   printf '%s' "$out" | grep -q '警告'; then
  ok "26h ./leak26 leak warning for non-ignored file"
else
  bad "26h leak warning failed rc=$rc"
fi

prepare_fixture
mkdir -p "$FIX_MAIN/main/sub-call/deep"
git -C "$FIX_MAIN/main" commit --allow-empty -qm "sub-call"
FIX_SCRIPT="$FIX_MAIN/sync-local-docs.sh"
cp "$SOURCE_SCRIPT" "$FIX_SCRIPT"
chmod +x "$FIX_SCRIPT"
set +e
out_main_sub="$(cd "$FIX_MAIN/main/sub-call" && bash "$FIX_SCRIPT" 2>&1)"
rc_main_sub=$?
out_main_deep="$(cd "$FIX_MAIN/main/sub-call/deep" && bash "$FIX_SCRIPT" 2>&1)"
rc_main_deep=$?
set -u
if [ "$rc_main_sub" -eq 0 ] && [ "$rc_main_deep" -eq 0 ] && \
   printf '%s' "$out_main_sub" | grep -q '分岐元' && \
   printf '%s' "$out_main_deep" | grep -q '分岐元'; then
  ok "27 main checkout subfolder and deep: rc 0 branch-root message"
else
  bad "27 main subfolder rc=$rc_main_sub/$rc_main_deep"
fi

prepare_fixture
mkdir -p "$FIX_MAIN/main/real-sub/nested"
ln -s real-sub "$FIX_MAIN/main/link-sub"
git -C "$FIX_MAIN/main" commit --allow-empty -qm "link-sub"
FIX_SCRIPT="$FIX_MAIN/sync-local-docs.sh"
cp "$SOURCE_SCRIPT" "$FIX_SCRIPT"
chmod +x "$FIX_SCRIPT"
set +e
out_real="$(cd "$FIX_MAIN/main/real-sub/nested" && bash "$FIX_SCRIPT" 2>&1)"
rc_real=$?
out_link="$(cd "$FIX_MAIN/main/link-sub/nested" && bash "$FIX_SCRIPT" 2>&1)"
rc_link=$?
set -u
if [ "$rc_real" -eq 0 ] && [ "$rc_link" -eq 0 ] && \
   [ "$out_real" = "$out_link" ]; then
  ok "27b symlink path into main subfolder matches real path output"
else
  bad "27b symlink vs real subfolder output mismatch rc=$rc_real/$rc_link"
fi

LINK_DOCS_FIX="$TMP/link-docs-$$"
mkdir -p "$LINK_DOCS_FIX/A/docs" "$LINK_DOCS_FIX/B"
git -C "$LINK_DOCS_FIX/A" init -b main -q
git -C "$LINK_DOCS_FIX/A" config user.email "fixture@example.com"
git -C "$LINK_DOCS_FIX/A" config user.name "Fixture"
printf '%s\n' '/tasks' >>"$LINK_DOCS_FIX/A/.gitignore"
mkdir -p "$LINK_DOCS_FIX/A/tasks"
git -C "$LINK_DOCS_FIX/A" add .gitignore
git -C "$LINK_DOCS_FIX/A" commit -qm "init A"
git -C "$LINK_DOCS_FIX/B" init -q
ln -s ../A/docs "$LINK_DOCS_FIX/B/link"
mkdir -p "$LINK_DOCS_FIX/A/docs/nested"
FIX_SCRIPT="$LINK_DOCS_FIX/sync-local-docs.sh"
cp "$SOURCE_SCRIPT" "$FIX_SCRIPT"
chmod +x "$FIX_SCRIPT"
set +e
out_a="$(cd "$LINK_DOCS_FIX/A/docs/nested" && bash "$FIX_SCRIPT" 2>&1)"
rc_a=$?
out_b="$(cd "$LINK_DOCS_FIX/B/link/nested" && bash "$FIX_SCRIPT" 2>&1)"
rc_b=$?
set -u
if [ "$rc_a" -eq 0 ] && [ "$rc_b" -eq 0 ] && [ "$out_a" = "$out_b" ] && \
   printf '%s' "$out_a" | grep -q '分岐元'; then
  ok "27c B/link to A/docs nested: same output as A/docs nested"
else
  bad "27c cross-repo symlink docs path rc=$rc_a/$rc_b"
fi

prepare_fixture
add_worktree wt-case27d
FIX_SCRIPT="$FIX_MAIN/sync-local-docs.sh"
mkdir -p "$FIX_MAIN/main/wt-sub-src/deep"
echo 'wt-sub-data' >"$FIX_MAIN/main/wt-sub-src/deep/x.local"
printf '%s\n' 'wt-sub-src/' >>"$FIX_MAIN/main/.gitignore"
git -C "$FIX_MAIN/main" add .gitignore
git -C "$FIX_MAIN/main" commit -qm "27d main"
mkdir -p "$FIX_WT/wt-sub-dst"

inject_paths "$FIX_SCRIPT" '"wt-sub-src"'
set +e
out="$(cd "$FIX_WT/wt-sub-dst" && bash "$FIX_SCRIPT" 2>&1)"
rc=$?
set -u
if [ "$rc" -eq 0 ] && [ "$(cat "$FIX_WT/wt-sub-src/deep/x.local")" = 'wt-sub-data' ] && \
   [ -L "$FIX_WT/tasks" ]; then
  ok "27d linked worktree subfolder: sync rc 0"
else
  bad "27d worktree subfolder sync failed rc=$rc"
fi

echo
echo "----------------------------------------"
echo "PASS=$PASS  FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
