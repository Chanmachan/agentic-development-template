#!/usr/bin/env bash
set -euo pipefail

SECONDS=0
MAX_SECONDS=540
FIXTURE_READER="tests/protect-config.test.sh"
SHOWN_FILES=5

usage() {
  echo "usage: check.sh <worktree|staged|all>" >&2
  exit 2
}

[ $# -eq 1 ] || usage
MODE="$1"
case "$MODE" in worktree | staged | all) ;; *) usage ;; esac

if ! TOP="$(git rev-parse --show-toplevel 2>/dev/null)"; then
  [ "$MODE" != worktree ] || exit 0
  echo "git could not find the repository, so nothing was checked:"
  git rev-parse --show-toplevel 2>&1 || true
  echo "Fix what git reports above, or run this inside a git repository."
  exit 1
fi
cd "$TOP"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

FAILED=0
CHECK_NO=0
HARNESS=()
PROJECT=()
TESTS=()

classify() {
  case "$1" in
    *.md | docs/* | tasks/* | idea/* | research/*) ;;
    .claude/* | .codex/* | .cursor/* | .agents/* | .github/* | \
      scripts/*.sh | scripts/*.mjs | tests/*.test.sh | \
      tests/fixtures/claude/* | tests/fixtures/codex/* | \
      lefthook.yml | .gitignore) HARNESS+=("$1") ;;
    *) PROJECT+=("$1") ;;
  esac
}

list_files() {
  case "$MODE" in
    worktree) git status --porcelain -z --untracked-files=all ;;
    staged) git diff --cached --name-only --no-renames -z ;;
    all) git ls-files -z ;;
  esac
}

read_files() {
  local entry source
  while IFS= read -r -d '' entry; do
    if [ "$MODE" != worktree ]; then
      classify "$entry"
      continue
    fi
    classify "${entry:3}"
    case "${entry:0:2}" in
      [RC]? | ?[RC])
        IFS= read -r -d '' source || break
        classify "$source"
        ;;
    esac
  done <"$WORK/files"
}

read_time_limit() {
  TIME_LIMIT="$MAX_SECONDS"
  if [[ "${CHECK_TIMEOUT:-}" =~ ^0*([1-9][0-9]{0,2})$ ]] && [ "${BASH_REMATCH[1]}" -lt "$MAX_SECONDS" ]; then
    TIME_LIMIT="${BASH_REMATCH[1]}"
  fi
}

record_status() {
  local status=0
  "$@" || status=$?
  echo "$status" >"$LOG.status"
}

stop_when_late() {
  set +e
  while [ "$SECONDS" -lt "$TIME_LIMIT" ] && kill -0 "$$"; do sleep 1; done
  : >"$LOG.late"
  kill -TERM -- "-$1"
  sleep 1
  kill -KILL -- "-$1"
}

run_limited() {
  local group watcher
  {
    set -m
    record_status "$@" >"$LOG" 2>&1 </dev/null &
    group=$!
    stop_when_late "$group" >/dev/null 2>&1 </dev/null &
    watcher=$!
    set +m
    wait "$group" || true
    if [ ! -e "$LOG.late" ]; then kill -KILL -- "-$watcher" || true; fi
    wait "$watcher" || true
  } 2>/dev/null
  if [ -s "$LOG.status" ]; then return "$(cat "$LOG.status")"; fi
  if [ -e "$LOG.late" ]; then LATE=" (timed out: $TIME_LIMIT seconds for all checks)"; fi
  return 1
}

run_command() {
  if [ "$MODE" = worktree ]; then
    run_limited "$@"
  else
    "$@" >"$LOG" 2>&1 </dev/null
  fi
}

run_check() {
  local name="$1" LATE=""
  shift
  if [ "$MODE" = worktree ] && [ "$SECONDS" -ge "$TIME_LIMIT" ]; then
    FAILED=1
    echo "not run ($TIME_LIMIT seconds for all checks are used up): $name"
    return
  fi
  CHECK_NO=$((CHECK_NO + 1))
  LOG="$WORK/$CHECK_NO.log"
  if run_command "$@"; then
    echo "ok: $name"
  else
    FAILED=1
    if [ "$MODE" = all ]; then
      printf '\n--- %s failed. Output: ---\n' "$name"
      cat "$LOG"
      return
    fi
    printf '\n--- %s failed%s. Last 30 lines of output: ---\n' "$name" "$LATE"
    tail -30 "$LOG"
  fi
}

check_doc_health() {
  local failed_before="$FAILED"
  FAILED=0
  run_check doc-health bash scripts/check-doc-health.sh
  if [ "$FAILED" -eq 0 ]; then
    cat "$LOG"
    FAILED="$failed_before"
  elif [ "$MODE" != all ]; then
    grep '^ERROR' "$LOG" || true
  fi
}

run_shellcheck() {
  if ! command -v shellcheck >/dev/null; then
    echo "shellcheck is not installed, so the shell scripts cannot be checked. Install it (macOS: brew install shellcheck)."
    return 1
  fi
  shellcheck --severity=error "$@"
}

check_shell() {
  local file files=()
  shopt -s nullglob
  files=(scripts/*.sh scripts/lib/*.sh .claude/hooks/*.sh .claude/hooks/lib/*.sh .codex/hooks/*.sh .codex/hooks/lib/*.sh)
  shopt -u nullglob
  if [ -d .cursor/hooks ]; then
    while IFS= read -r -d '' file; do files+=("$file"); done < <(find .cursor/hooks -name '*.sh' -print0)
  fi
  [ "${#files[@]}" -eq 0 ] || run_check shellcheck run_shellcheck "${files[@]}"
}

find_tests() {
  shopt -s nullglob
  TESTS=(tests/*.test.sh)
  shopt -u nullglob
  if [ -f scripts/test-cursor-hooks.sh ]; then TESTS+=(scripts/test-cursor-hooks.sh); fi
}

tests_naming() {
  [ "${#TESTS[@]}" -gt 0 ] || return 0
  NAME="${1##*/}" LC_ALL=C awk '
    BEGIN { name = ENVIRON["NAME"]; part = "[A-Za-z0-9_.-]" }
    {
      rest = $0
      before = ""
      while ((at = index(rest, name)) > 0) {
        if (at > 1) before = substr(rest, at - 1, 1)
        if (before !~ part && substr(rest, at + length(name), 1) !~ part) {
          if (!(FILENAME in seen)) print FILENAME
          seen[FILENAME] = 1
          break
        }
        before = substr(rest, at, 1)
        rest = substr(rest, at + 1)
      }
    }' "${TESTS[@]}"
}

tests_for() {
  local test
  case "$1" in
    tests/fixtures/*)
      if [ -f "$FIXTURE_READER" ]; then echo "$FIXTURE_READER"; fi
      return
      ;;
  esac
  for test in ${TESTS[@]+"${TESTS[@]}"}; do
    if [ "$test" = "$1" ]; then echo "$test"; fi
  done
  tests_naming "$1"
}

run_tests() {
  local test
  for test in ${TESTS[@]+"${TESTS[@]}"}; do
    if [ "$1" = all ] || grep -qxF -- "$test" "$WORK/related"; then run_check "$test" bash "$test"; fi
  done
}

check_related() {
  local file
  : >"$WORK/related"
  for file in "${HARNESS[@]}"; do
    tests_for "$file" >"$WORK/found"
    if [ -s "$WORK/found" ]; then
      cat "$WORK/found" >>"$WORK/related"
      continue
    fi
    echo "no test names $file"
    case "$file" in scripts/* | tests/*) UNTESTED=1 ;; esac
  done
  run_tests related
}

detect_language() {
  if [ -f Makefile ] && grep -q "^test:" Makefile; then
    echo make
  elif [ -f package.json ]; then
    if [ -f pnpm-lock.yaml ] || grep -q '"packageManager"\s*:\s*"pnpm@' package.json 2>/dev/null; then
      echo pnpm
    else
      echo npm
    fi
  elif [ -f pyproject.toml ] || [ -f setup.py ]; then
    echo python
  elif [ -f go.mod ]; then
    echo go
  elif [ -f Cargo.toml ]; then
    echo rust
  fi
}

lint_project() {
  case "$LANGUAGE" in
    make) echo "lint skipped: the Makefile only offers make test, which does not run before a commit" ;;
    pnpm) run_check lint pnpm lint ;;
    npm) run_check lint npm run lint ;;
    python) run_check lint ruff check . ;;
    go) run_check lint golangci-lint run ;;
    rust) run_check lint cargo clippy ;;
  esac
}

check_project() {
  if [ "$LANGUAGE" = make ]; then
    run_check "make test" make test
    return
  fi
  lint_project
  case "$LANGUAGE" in
    pnpm)
      run_check typecheck pnpm typecheck
      run_check tests pnpm test
      ;;
    npm)
      run_check typecheck npm run typecheck
      run_check tests npm test
      ;;
    python) run_check tests python -m pytest ;;
    go) run_check tests go test ./... ;;
    rust) run_check tests cargo test ;;
  esac
}

explain_unknown_language() {
  local count="${#PROJECT[@]}"
  echo "最上位から言語を見分けられないので、次のファイルを検査できません:"
  printf '  %s\n' "${PROJECT[@]:0:$SHOWN_FILES}"
  if [ "$count" -gt "$SHOWN_FILES" ]; then echo "  ほか $((count - SHOWN_FILES)) 件"; fi
  echo "対処法 (どちらか):"
  echo "  - 最上位に、本物のテストを走らせる test: のある Makefile を置く"
  echo "  - scripts/check.sh に言語を足す (保護ファイルなので、人間の承認が要る)"
  echo "中身の無い test: で通すのは禁止です。"
}

fail_unknown_language() {
  explain_unknown_language
  return 1
}

if ! list_files >"$WORK/files" 2>"$WORK/error"; then
  echo "git could not list the files to check:"
  cat "$WORK/error"
  exit 1
fi
read_files
unset $(git rev-parse --local-env-vars)

read_time_limit
LANGUAGE="$(detect_language)"
UNTESTED=0

if [ "$MODE" != worktree ]; then check_doc_health; fi

if [ "$MODE" = all ] || [ "${#HARNESS[@]}" -gt 0 ]; then check_shell; fi

if [ "$MODE" != staged ]; then
  find_tests
  if [ "$MODE" = all ]; then
    run_tests all
  elif [ "${#HARNESS[@]}" -gt 0 ]; then
    check_related
  fi
fi

if [ "${#PROJECT[@]}" -gt 0 ]; then
  if [ "$MODE" = staged ]; then
    if [ -n "$LANGUAGE" ]; then
      lint_project
    else
      echo "警告 (commit は止めません):"
      explain_unknown_language
    fi
  elif [ -n "$LANGUAGE" ]; then
    check_project
  else
    run_check "language detection" fail_unknown_language
  fi
elif [ "$UNTESTED" -eq 1 ] && [ -n "$LANGUAGE" ]; then
  check_project
fi

exit "$FAILED"
