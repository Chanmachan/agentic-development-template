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

echo
echo "----------------------------------------"
echo "PASS=$PASS  FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
