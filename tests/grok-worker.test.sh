#!/usr/bin/env bash
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SOURCE_SCRIPT="$REPO_ROOT/scripts/grok-worker.sh"
SOURCE_LIB="$REPO_ROOT/scripts/lib/protected.sh"
SOURCE_SETTINGS="$REPO_ROOT/.claude/settings.json"

PASS=0
FAIL=0
ok()  { printf '  \033[32mPASS\033[0m %s\n' "$1"; PASS=$((PASS + 1)); }
bad() { printf '  \033[31mFAIL\033[0m %s\n' "$1"; FAIL=$((FAIL + 1)); }
check() {
  local label="$1"
  shift
  if "$@"; then ok "$label"; else bad "$label"; fi
}

unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_PREFIX GIT_CONFIG_GLOBAL GIT_CONFIG_COUNT XDG_CONFIG_HOME
export GIT_CONFIG_NOSYSTEM=1

ROOT="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "$ROOT"' EXIT

TOOLS="$ROOT/tools"
mkdir -p "$TOOLS" "$ROOT/home"
for tool in jq perl; do
  ln -s "$(command -v "$tool")" "$TOOLS/$tool"
done
printf '#!/bin/sh\nGIT_CONFIG_NOSYSTEM=1 exec "%s" "$@"\n' "$(command -v git)" >"$TOOLS/git"
chmod +x "$TOOLS/git"
export PATH="$TOOLS:$PATH" HOME="$ROOT/home"
BASE_PATH="$TOOLS:/usr/bin:/bin"
if (PATH="$BASE_PATH"; hash -r; command -v grok >/dev/null 2>&1); then
  echo "a real grok is reachable from $BASE_PATH; refusing to run" >&2
  exit 1
fi

if [ ! -f "$SOURCE_SCRIPT" ]; then
  bad "scripts/grok-worker.sh exists"
  exit 1
fi

build_template() {
  local name
  TEMPLATE="$ROOT/template"
  mkdir -p "$TEMPLATE/scripts/lib" "$TEMPLATE/src" "$TEMPLATE/dir" "$TEMPLATE/.claude/hooks"
  git -C "$TEMPLATE" init -b work -q
  git -C "$TEMPLATE" config user.email "fixture@example.com"
  git -C "$TEMPLATE" config user.name "Fixture"
  git -C "$TEMPLATE" config commit.gpgsign false
  printf '%s\n' /tasks .claude/settings.local.json CLAUDE.local.md .envrc /inner >"$TEMPLATE/.gitignore"
  cp "$SOURCE_SCRIPT" "$TEMPLATE/scripts/grok-worker.sh"
  cp "$SOURCE_LIB" "$TEMPLATE/scripts/lib/protected.sh"
  for name in protect-config git-guard protect-shell stop-check; do
    printf 'exit 0\n' >"$TEMPLATE/.claude/hooks/$name.sh"
  done
  printf 'exit 0\n' >"$TEMPLATE/scripts/check.sh"
  printf 'one\ntwo\n' >"$TEMPLATE/src/a.txt"
  printf 'keep\n' >"$TEMPLATE/dir/keep.txt"
  printf 'readme\n' >"$TEMPLATE/README.md"
  git -C "$TEMPLATE" add -A
  git -C "$TEMPLATE" commit -qm init
  mkdir -p "$TEMPLATE/tasks"
  printf 'plan\n' >"$TEMPLATE/tasks/plan.md"
}

write_fake_grok() {
  cat >"$1" <<'EOF_FAKE'
#!/bin/bash
cfg="$(cd "$(dirname "$0")" && pwd)/cfg"
kind=run
[ "${1:-}" = inspect ] && kind=inspect
printf '%s\0' "$@" >"$cfg/$kind.args"
env >"$cfg/$kind.env"
pwd -P >"$cfg/$kind.cwd"
cat >"$cfg/$kind.stdin"
if [ "$kind" = inspect ]; then
  [ -f "$cfg/inspect-effect.sh" ] && . "$cfg/inspect-effect.sh"
  cat "$cfg/inspect.json"
  exit "$(cat "$cfg/inspect.rc")"
fi
[ -f "$cfg/effect.sh" ] && . "$cfg/effect.sh"
cat "$cfg/run.jsonl"
cat "$cfg/run.err" >&2
[ -f "$cfg/hang.sh" ] && . "$cfg/hang.sh"
exit "$(cat "$cfg/run.rc")"
EOF_FAKE
  chmod +x "$1"
}

CASE_NO=0
new_case() {
  CASE_NO=$((CASE_NO + 1))
  C="$TMP/case $CASE_NO"
  MAIN="$C/main"
  WT="$C/${1:-main-wt}"
  BIN="$C/bin"
  CFG="$BIN/cfg"
  OUT="$C/out"
  BRIEF="$C/brief.md"
  SCRIPT="$MAIN/scripts/grok-worker.sh"
  RUN_PATH="$BIN:$BASE_PATH"
  FAKE_HOME="$TMP/home"
  ALLOW=(src/)
  CHECK=true
  TIMEOUT=30
  EXTRA=()
  mkdir -p "$CFG"
  cp -R "$TEMPLATE" "$MAIN"
  printf 'do it\n' >"$BRIEF"
  git -C "$MAIN" worktree add -q -b feature "$WT"
  ln -s "$MAIN/tasks" "$WT/tasks"
  ln -s "$ROOT/fake-grok" "$BIN/grok"
  if [ "$(PATH="$RUN_PATH"; hash -r; command -v grok)" != "$BIN/grok" ]; then
    echo "fake grok is not first on PATH; refusing to run" >&2
    exit 1
  fi
  echo 0 >"$CFG/inspect.rc"
  echo 0 >"$CFG/run.rc"
  printf 'Hooks loaded with 15 errors. See /hooks or grok inspect.\n' >"$CFG/run.err"
  write_inspect
  TOOL_NO=0
  : >"$CFG/run.jsonl"
  printf '%s\n' '{"type":"system","subtype":"init"}' >>"$CFG/run.jsonl"
  tool read_file '{"target_file":"README.md"}'
  result_shell 'readme'
  RESULT='{"type":"result","subtype":"success","is_error":false,"num_turns":3,"usage":{"input_tokens":11,"output_tokens":7},"modelUsage":{"composer-2.5":{"inputTokens":11}}}'
}

write_inspect() {
  jq -n --arg wt "$WT" '
    def hook($event; $matcher; $file; $type; $dir): {
      event: $event, matcher: $matcher, hookType: "command", vendor: "claude",
      target: ("bash \"$CLAUDE_PROJECT_DIR/.claude/hooks/" + $file + "\""),
      source: {type: $type, path: $dir}, compatibilityStatus: "enabled"
    };
    {
      grokVersion: "2.0.25", cwd: $wt, projectRoot: ($wt + "/"), projectTrusted: true,
      hookLoadErrors: ["hook settings: field \u0027async\u0027 is not supported"],
      hooks: [
        hook("stop"; null; "notify.sh"; "user"; "/home/someone/.claude"),
        hook("pre_tool_use"; "Write|Edit|MultiEdit|NotebookEdit|Delete"; "protect-config.sh"; "project"; $wt + "/.claude"),
        hook("pre_tool_use"; "*"; "context-checkpoint.mjs"; "project"; $wt + "/.claude"),
        hook("pre_tool_use"; "Bash"; "git-guard.sh"; "project"; $wt + "/.claude"),
        hook("pre_tool_use"; "Bash"; "protect-shell.sh"; "project"; $wt + "/.claude"),
        hook("stop"; null; "stop-check.sh"; "project"; $wt + "/.claude"),
        hook("stop"; null; "context-checkpoint.mjs"; "project"; $wt + "/.claude")
      ]
    }' >"$CFG/inspect.json"
}

edit_inspect() {
  jq "$@" "$CFG/inspect.json" >"$CFG/inspect.new"
  mv "$CFG/inspect.new" "$CFG/inspect.json"
}

tool() {
  TOOL_NO=$((TOOL_NO + 1))
  jq -cn --arg id "call-$TOOL_NO"$'\n'"fc_$TOOL_NO" --arg name "$1" --argjson input "$2" \
    '{type:"assistant",message:{role:"assistant",content:[{type:"tool_use",id:$id,name:$name,input:$input}]}}' >>"$CFG/run.jsonl"
}

result_raw() {
  jq -cn --arg id "call-$TOOL_NO"$'\n'"fc_$TOOL_NO" --argjson err "$1" --arg content "$2" \
    '{type:"user",message:{role:"user",content:[{type:"tool_result",tool_use_id:$id,content:$content,is_error:$err}]}}' >>"$CFG/run.jsonl"
}

result_text() {
  result_raw "$1" "$(jq -cn --arg t "$2" '[{type:"content",content:{type:"text",text:$t}}]')"
}

result_shell() {
  result_raw false "$(jq -cn --arg t "$1" '{type:"Bash",output_for_prompt:$t}')"
}

shell_tool() {
  tool run_terminal_command "$(jq -cn --arg c "$1" '{command:$c,description:"x"}')"
}

effect() { printf '%s\n' "$1" >>"$CFG/effect.sh"; }

shim() {
  mkdir -p "$C/shim"
  printf '#!/bin/bash\n%s\nexec %q "$@"\n' "$2" "$(command -v "$1")" >"$C/shim/$1"
  chmod +x "$C/shim/$1"
  RUN_PATH="$BIN:$C/shim:$BASE_PATH"
}

auxiliary_limit() {
  LIMIT="$1" perl -pi -e 's/^AUXILIARY_LIMIT=.*/AUXILIARY_LIMIT=$ENV{LIMIT}/' "$MAIN/scripts/grok-worker.sh"
}

is_gone() {
  test -s "$1" && test -z "$(ps -p "$(cat "$1")" -o pid= 2>/dev/null)"
}

run_worker() {
  [ -n "$RESULT" ] && printf '%s\n' "$RESULT" >>"$CFG/run.jsonl"
  RESULT=
  local args=() a
  for a in ${ALLOW[@]+"${ALLOW[@]}"}; do args+=(--allow "$a"); done
  RC=0
  (
    cd "$C" || exit 99
    printf 'parent stdin\n' | PATH="$RUN_PATH" HOME="$FAKE_HOME" TMPDIR="$TMP/tmpdir" \
      USER=fixture LOGNAME=fixture TERM=dumb LANG=C SHELL=/bin/bash \
      CANARY=dummy HOOK_PROFILE=minimal GUARD_ASK=always GROK_CLAUDE_HOOKS_ENABLED=0 GROK_CURSOR_HOOK_ENTRIES=1 \
      /bin/bash "$SCRIPT" --worktree "$WT" --brief "$BRIEF" ${args[@]+"${args[@]}"} \
      --check "$CHECK" --timeout "$TIMEOUT" --out "$OUT" ${EXTRA[@]+"${EXTRA[@]}"}
  ) >"$C/stdout" 2>"$C/stderr" || RC=$?
}

kinds() {
  jq -r --arg k "$1" '[.[$k][] | split(":")[0]] | unique | join(" ")' "$OUT/summary.json" 2>/dev/null
}

has_entry() {
  jq -e --arg k "$1" --arg s "$2" 'any(.[$k][]; contains($s))' "$OUT/summary.json" >/dev/null 2>&1
}

summary_is() {
  jq -e "$1" "$OUT/summary.json" >/dev/null 2>&1
}

diagnose() {
  printf '       rc=%s violations=[%s] notices=[%s]\n' "$RC" "$(kinds violations)" "$(kinds notices)"
  sed 's/^/       | /' "$C/stderr" | head -5
}

expect_run() {
  local label="$1" rc="$2" violations="$3" notices="$4" entry="${5:-}" key=violations
  [ -z "$violations" ] && key=notices
  if [ "$RC" -eq "$rc" ] && [ -f "$CFG/run.args" ] && [ -f "$OUT/summary.json" ] &&
    [ "$(kinds violations)" = "$violations" ] && [ "$(kinds notices)" = "$notices" ] &&
    summary_is ".exit_code == $rc" &&
    { [ -z "$entry" ] || has_entry "$key" "$entry"; }; then
    ok "$label"
  else
    bad "$label"
    diagnose
  fi
}

expect_preflight() {
  local label="$1" n="$2" reason="${3:-}" inspected="${4:-absent}"
  [ "$n" = 8 ] && inspected=any
  if [ "$RC" -eq 2 ] && [ ! -e "$CFG/run.args" ] && [ ! -e "$OUT/summary.json" ] &&
    { [ "$inspected" = any ] || [ ! -e "$CFG/inspect.args" ]; } &&
    [ "$(grep -c '^preflight-' "$C/stderr")" -eq 1 ] &&
    grep -q "^preflight-$n: .*$reason" "$C/stderr"; then
    ok "$label"
  else
    bad "$label"
    diagnose
  fi
}

run_args_lines() { tr '\0' '\n' <"$CFG/$1.args"; }

deny_rules() {
  run_args_lines run | awk 'prev == "--deny" { print } { prev = $0 }'
}

own_home() {
  FAKE_HOME="$C/home"
  mkdir -p "$FAKE_HOME/.config/git"
}
home_git() { HOME="$FAKE_HOME" git "$@"; }
shows_only_allowed_env() {
  grep -qx HOOK_PROFILE=standard "$1" && ! grep -qE '^(CANARY|GROK_CLAUDE_HOOKS_ENABLED)=' "$1"
}
sees_nothing_of_the_caller() {
  test -s "$1" && ! grep -qE 'CANARY|GROK_WORKER_NARROWED|GROK_CLAUDE_HOOKS_ENABLED|GIT_TRACE|caller_function|jq(%%|\(\))' "$1"
}
hides() {
  local file
  for file in "$C/stdout" "$C/stderr" "$OUT/summary.json"; do
    grep -qF "$1" "$file" && return 1
  done
  return 0
}

hidden_change() {
  run_worker
  expect_run "$1" 3 git-config "" "$2"
}

section_basics() {
new_case
ok "fake grok is the only grok on PATH"

echo '== normal run'
effect 'printf "three\n" >>src/a.txt'
effect 'printf "x\ny\n" >"src/新しい ファイル.txt"'
effect 'printf "a\0b\n" >src/bin.dat'
printf 'n=$(ls "%s" | grep -c "^checked-")\ntouch "%s/checked-$n"\nenv >"%s/env-$n"\n' "$C" "$C" "$C" >"$C/check.sh"
CHECK="bash '$C/check.sh'; pwd -P >'$C/check.cwd'"
run_worker
expect_run "in-scope edits pass" 0 "" ""
check "check runs before and after, in the worktree" test -e "$C/checked-1" -a "$(cat "$C/check.cwd")" = "$WT"
check "summary holds the run figures" summary_is '
  .timed_out == false and (.duration_sec | type == "number") and .num_turns == 3
  and .usage == {input_tokens: 11, output_tokens: 7} and .models == ["composer-2.5"]
  and (.changed_files | sort) == (["src/a.txt", "src/bin.dat", "src/新しい ファイル.txt"] | sort)
  and .lines_added == 3 and .lines_deleted == 0 and .violations == [] and .notices == []'
check "summary has exactly the agreed keys" summary_is '
  keys == (["exit_code","duration_sec","timed_out","num_turns","usage","models","changed_files",
  "lines_added","lines_deleted","violations","notices"] | sort)'
check "run output is kept in out" cmp -s "$CFG/run.jsonl" "$OUT/run.jsonl"
check "run stderr is kept in out" cmp -s "$CFG/run.err" "$OUT/run.err"
check "tasks copy is taken" test "$(cat "$OUT/tasks-before/plan.md" 2>/dev/null)" = plan
check "out location is printed" grep -qF "$OUT" "$C/stdout"

echo '== arguments and environment'
expected_head=(--cwd "$WT" --prompt-file "$BRIEF" -m composer-2.5 --max-turns 60
  --permission-mode acceptEdits --disallowed-tools Agent --output-format streaming-messages-json)
printf '%s\n' "${expected_head[@]}" >"$C/expected.args"
: >"$C/expected.rules"
for form in .env '.env.*' .aws/credentials '.aws/credentials.*' '.ssh/id_*' '*.pem' '*.key' '*.p8' '*.p12' \
  '*.pfx' id_rsa id_ed25519 id_ecdsa credentials.json .pgpass .netrc .npmrc; do
  printf 'Read(**/%s)\nGrep(**/%s)\n' "$form" "$form" >>"$C/expected.rules"
done
printf '%s\n' 'Read(~/.ssh/**)' 'Grep(~/.ssh/**)' 'Read(~/.aws/**)' 'Grep(~/.aws/**)' \
  "Edit($WT/tasks/**)" "Edit($MAIN/tasks/**)" "Edit($MAIN/**)" \
  'Bash(git push:*)' 'Bash(git stash:*)' 'Bash(git checkout:*)' 'Bash(git restore:*)' \
  'Bash(git reset:*)' 'Bash(git clean:*)' 'Bash(git commit:*)' 'Bash(git switch:*)' \
  'Bash(git update-ref:*)' 'Bash(git update-index:*)' 'Bash(gh *)' >>"$C/expected.rules"
run_args_lines run | head -n "${#expected_head[@]}" >"$C/actual.head"
check "leading arguments match" cmp -s "$C/expected.args" "$C/actual.head"
deny_rules | sort >"$C/actual.rules"
sort -o "$C/expected.rules" "$C/expected.rules"
if diff "$C/expected.rules" "$C/actual.rules"; then ok "deny rules match"; else bad "deny rules match"; fi
rules="$(wc -l <"$C/expected.rules" | tr -d ' ')"
total="$(run_args_lines run | wc -l | tr -d ' ')"
check "nothing else is passed" test "$total" -eq $((${#expected_head[@]} + rules * 2))
check "inspect gets only --json" test "$(run_args_lines inspect | tr '\n' ' ')" = 'inspect --json '

cp "$C/env-0" "$CFG/check-before.env"
cp "$C/env-1" "$CFG/check-after.env"
for kind in inspect run check-before check-after; do
  grep -Ev '^(PWD|SHLVL|_|OLDPWD|__CF_USER_TEXT_ENCODING)=' "$CFG/$kind.env" | sort >"$C/$kind.env"
  printf '%s\n' "HOME=$TMP/home" "PATH=$RUN_PATH" USER=fixture LOGNAME=fixture TERM=dumb LANG=C \
    "TMPDIR=$TMP/tmpdir" SHELL=/bin/bash GROK_FOLDER_TRUST=0 GROK_DISABLE_AUTOUPDATER=1 \
    HOOK_PROFILE=standard GUARD_ASK=never | sort >"$C/expected.env"
  if diff "$C/expected.env" "$C/$kind.env"; then ok "$kind env is the allowlist"; else bad "$kind env is the allowlist"; fi
  case "$kind" in check-*) continue ;; esac
  check "$kind runs in the worktree with empty stdin" \
    test "$(cat "$CFG/$kind.cwd")" = "$WT" -a ! -s "$CFG/$kind.stdin"
done

secret_forms() {
  perl -0777 -ne '
    my ($body) = /^is_secret_path\(\)(.*?)^\}/ms or exit 1;
    while ($body =~ /case .*? in\n(.*?)esac/sg) {
      my $arms = $1;
      while ($arms =~ /(.*?)\)\s*return 0/sg) {
        my $list = $1;
        $list =~ s/\\\n|;;//g;
        for (split /\|/, $list) { s/^\s+|\s+$//g; print "$_\n" unless m{^\*/} || $_ eq "" }
      }
    }' "$1"
  printf '%s\n' .env '.env.*'
}
missing_denies() {
  local form
  while IFS= read -r form; do
    grep -qxF "Read(**/$form)" "$C/actual.rules" && grep -qxF "Grep(**/$form)" "$C/actual.rules" || printf '%s\n' "$form"
  done < <(secret_forms "$1")
}
check "17 secret forms are found in protected.sh" test "$(secret_forms "$SOURCE_LIB" | wc -l | tr -d ' ')" -eq 17
check "every secret form has Read and Grep denies" test -z "$(missing_denies "$SOURCE_LIB")"
perl -pe 's/\.npmrc\) return 0/.npmrc | .newsecret) return 0/' "$SOURCE_LIB" >"$C/protected.more.sh"
check "a new secret form without a deny is noticed" test "$(missing_denies "$C/protected.more.sh")" = .newsecret

grok_forms() {
  perl -0777 -ne 'my ($body) = /^SECRET_FORMS=\((.*?)^\)/ms or exit 1; print map { s/\x27//gr . "\n" } split " ", $body' "$1"
}
claude_denies() { jq -r '.permissions.deny[]' "$1"; }
expected_denies() {
  printf '%s\n' 'Read(**/.env)' 'Read(**/.env.*)' 'Read(!**/.env.example)'
  secret_forms "$1" | grep -vxF -e .env -e '.env.*' | sed 's|.*|Read(**/&)|'
  printf '%s\n' 'Read(~/.ssh/id_*)' 'Read(~/.aws/credentials*)' 'Read(./secrets/**)' 'Read(./.git/**)'
}
same_denies() {
  test "$(expected_denies "$1")" = "$(claude_denies "$SOURCE_SETTINGS")"
}
check "grok-worker.sh lists the same secret forms as protected.sh" \
  test "$(grok_forms "$SOURCE_SCRIPT" | sort)" = "$(secret_forms "$SOURCE_LIB" | sort)"
check "permissions.deny lists the same secret forms, with .env.example right after .env" same_denies "$SOURCE_LIB"
check "a new secret form missing from permissions.deny is noticed" eval '! same_denies "$C/protected.more.sh"'

new_case
rm "$WT/tasks"
git -C "$MAIN" worktree add -q -b other "$C/other wt"
EXTRA=(--max-turns 7)
run_worker
expect_run "missing tasks/ is fine" 0 "" ""
check "no tasks copy without tasks/" test ! -e "$OUT/tasks-before"
check "max-turns is passed" test "$(run_args_lines run | awk 'prev == "--max-turns" { print } { prev = $0 }')" = 7
check "other worktrees are denied for edits" test \
  "$(deny_rules | grep -cxF -e "Edit($C/other wt/**)" -e "Edit($MAIN/**)" -e "Edit($WT/tasks/**)")" -eq 3

new_case
RC=1
printf '%s\n' "$RESULT" >"$CFG/run.jsonl"
( cd "$C" && PATH="$RUN_PATH" HOME="$TMP/home" TMPDIR="$TMP/tmpdir" /bin/bash "$SCRIPT" --worktree main-wt --brief brief.md \
  --allow src/ --check true ) >"$C/stdout" 2>"$C/stderr" && RC=0
OUT="$(find "$TMP/tmpdir" -name summary.json -newer "$CFG/run.jsonl" -exec dirname {} \; | head -1)"
expect_run "relative paths and default out" 0 "" ""
check "relative brief becomes absolute" test "$(run_args_lines run | awk 'prev == "--prompt-file" { print } { prev = $0 }')" = "$BRIEF"

echo '== usage'
usage_case() {
  local label="$1"
  shift
  RC=0
  PATH="$RUN_PATH" HOME="$TMP/home" TMPDIR="$TMP/tmpdir" /bin/bash "$SCRIPT" "$@" >"$C/stdout" 2>"$C/stderr" </dev/null || RC=$?
  if [ "$RC" -eq 2 ] && grep -q '^usage: ' "$C/stderr" && ! grep -q '^preflight-' "$C/stderr" && [ ! -e "$CFG/run.args" ]; then
    ok "$label"
  else
    bad "$label"
    diagnose
  fi
}
new_case
usage_case "no arguments"
usage_case "no worktree" --brief "$BRIEF" --allow src/ --check true
usage_case "no brief" --worktree "$WT" --allow src/ --check true
usage_case "no allow" --worktree "$WT" --brief "$BRIEF" --check true
usage_case "no check" --worktree "$WT" --brief "$BRIEF" --allow src/
usage_case "unknown option" --worktree "$WT" --brief "$BRIEF" --allow src/ --check true --permission-mode x
usage_case "option without a value" --worktree "$WT" --brief "$BRIEF" --check true --allow
usage_case "max-turns not a number" --worktree "$WT" --brief "$BRIEF" --allow src/ --check true --max-turns x
usage_case "timeout zero" --worktree "$WT" --brief "$BRIEF" --allow src/ --check true --timeout 0

echo '== preflight'
new_case
WT_KEEP="$WT"
WT="$C/none"; run_worker; expect_preflight "1 missing worktree" 1
mkdir -p "$C/plain"; WT="$C/plain"; run_worker; expect_preflight "1 not a repository" 1
WT="$WT_KEEP/src"; run_worker; expect_preflight "1 not the top of a worktree" 1
cp -R "$TEMPLATE" "$C/foreign"; WT="$C/foreign"; run_worker; expect_preflight "1 another repository" 1 'repository'
WT="$MAIN"; run_worker; expect_preflight "1 the script's own checkout" 1 'own checkout'
WT="$MAIN/inner"
git -C "$MAIN" worktree add -q -b nested "$WT"
run_worker; expect_preflight "1 nested inside another worktree" 1 'inside'
new_case
mkdir "$WT/inner"
printf '#!/bin/sh\ntouch "%s/planted"\nexec /usr/bin/env "$@"\n' "$C" >"$WT/inner/env"
chmod +x "$WT/inner/env"
cp "$WT/inner/env" "$C/env"
clean_path="$RUN_PATH"
for value in "inner:$clean_path" "$clean_path:inner" "$BIN:.:$BASE_PATH" ":$clean_path" "$clean_path:" "$BIN::$BASE_PATH"; do
  RUN_PATH="$value"
  run_worker; expect_preflight "1 PATH with a relative entry [${value//$TMP/}]" 1 PATH
done
check "1 nothing on a relative PATH entry was run" test ! -e "$C/planted"

new_case
SCRIPT="$WT/scripts/grok-worker.sh"
WT="$MAIN"
write_inspect
run_worker; expect_preflight "1 the main checkout on a feature branch" 1 'linked worktree'
new_case
git -C "$MAIN" worktree add -q -b other "$C/other"
SCRIPT="$C/other/scripts/grok-worker.sh"
run_worker; expect_run "1 a linked worktree is accepted from another linked worktree" 0 "" ""

new_case
git -C "$MAIN" worktree add -q -b nested "$WT/inner"
write_inspect
run_worker
expect_run "a worktree nested inside the target is accepted" 0 "" ""

new_case
export GIT_DIR="$MAIN/.git" GIT_WORK_TREE="$MAIN"
run_worker
unset GIT_DIR GIT_WORK_TREE
expect_run "git variables of the caller are ignored" 0 "" ""

}

section_preflight_state() {
echo '== preflight: the state of the worktree and the arguments'
for branch in main master; do
  new_case
  git -C "$WT" branch -m "$branch"
  run_worker; expect_preflight "2 branch $branch" 2 "$branch"
done
new_case
git -C "$WT" checkout -q --detach
run_worker; expect_preflight "2 detached head" 2 detached
new_case
printf '%s\n' 'git checkout -q -b moved' >"$CFG/inspect-effect.sh"
run_worker; expect_preflight "2 the branch changes before the launch" 2 moved any

new_case
printf 'x\n' >>"$WT/src/a.txt"
run_worker; expect_preflight "3 modified file" 3
new_case
git -C "$WT" config status.showUntrackedFiles no
mkdir "$WT/src/sub"
printf 'x\n' >"$WT/src/sub/new.txt"
run_worker; expect_preflight "3 untracked file" 3
for flag in assume-unchanged skip-worktree; do
  new_case
  git -C "$WT" update-index "--$flag" README.md
  printf 'x\n' >>"$WT/README.md"
  run_worker; expect_preflight "3 $flag file" 3 README.md
done
new_case
name="$(printf 'a\033[31m\177\302\233\342\200\256.txt')"
echo x >"$WT/$name"
git -C "$WT" add "$name"
git -C "$WT" commit -qm control
git -C "$WT" update-index --skip-worktree README.md "$name"
run_worker; expect_preflight "3 control characters in a flagged name" 3 'README.md a\[31m.txt'

new_case
for value in '' . ./src .. ../x src/../x src/.. a..b /etc/x / 'src/*' 'a?' 'a[b' 'a]' 'a{b' 'a}' src//a \
  tsconfig.json src/tsconfig.json .env src/.env.local .claude/settings.json .git .git/ .git/config .GIT src scripts .claude \
  .claude/hooks .claude/hooks/ .claude/hooks/new.sh .codex/hooks/ .cursor/hooks/lib/ scripts/lib scripts/lib/ \
  scripts/lib/new.sh scripts/check.sh scripts/grok-worker.sh .Claude/Hooks/new.sh; do
  ALLOW=(src/ "$value")
  run_worker; expect_preflight "4 allow [$value]" 4
done
ALLOW=(scripts/verify.sh)
run_worker; expect_preflight "4 allow scripts/verify.sh names a guard" 4 "names a guard: scripts/verify.sh"
ALLOW=(scripts/check-push.sh)
run_worker; expect_preflight "4 allow scripts/check-push.sh names a guard" 4 "names a guard: scripts/check-push.sh"
for value in scripts/ .claude/ new/dir/ no-such-file.txt '日本 語.txt' .claude/hooks-notes.md; do
  ALLOW=("$value")
  rm -rf "$CFG/run.args" "$OUT"
  run_worker
  expect_run "allow [$value] is accepted" 0 "" ""
done
new_case
rm "$MAIN/scripts/lib/protected.sh"
run_worker; expect_preflight "4 protected.sh is missing" 4 'protected.sh'
new_case
: >"$MAIN/scripts/lib/protected.sh"
run_worker; expect_preflight "4 protected.sh is empty" 4 is_protected_path

new_case
BRIEF="$C/none.md"; run_worker; expect_preflight "5 missing brief" 5 brief
BRIEF="$C"; run_worker; expect_preflight "5 brief is a directory" 5 brief
BRIEF="$C/brief.md"
OUT="$WT/out"; run_worker; expect_preflight "5 out inside the worktree" 5 out
check "refused out is not created" test ! -e "$WT/out"
ln -s "$WT/src" "$C/alias"
OUT="$C/alias/out"; run_worker; expect_preflight "5 out inside through a symlink" 5 out
OUT="$MAIN/tasks/runs/r1"; run_worker; expect_preflight "5 out inside the real tasks/" 5 out
OUT="$MAIN/runs"; run_worker; expect_preflight "5 out inside the script's checkout" 5 out
check "out is not created in the script's checkout" test ! -e "$MAIN/tasks/runs" -a ! -e "$MAIN/runs"
ln -sfn "$C/real-tasks" "$WT/tasks"
OUT="$C/real-tasks/r1"; run_worker; expect_preflight "5 out inside a tasks/ that is elsewhere" 5 out
for name in run.jsonl run.err tasks-before summary.json; do
  OUT="$C/out-$name"; mkdir "$OUT"; printf '{}' >"$OUT/$name"
  run_worker
  rm -f "$OUT/summary.json"
  expect_preflight "5 out already holds $name" 5 "$name"
done

new_case 'wt(1)'
run_worker; expect_preflight "6 special character in the worktree" 6
new_case 'wt[1]'
run_worker; expect_preflight "6 bracket in the worktree" 6
new_case
git -C "$MAIN" worktree add -q -b other "$C/other{1}"
run_worker; expect_preflight "6 special character in another worktree" 6
new_case
mkdir "$C/tasks,1"
ln -sfn "$C/tasks,1" "$WT/tasks"
run_worker; expect_preflight "6 special character in the real tasks path" 6
new_case
shim cp 'exit 1'
run_worker; expect_preflight "6 tasks/ cannot be copied" 6 tasks any

new_case
CHECK='exit 3'; run_worker; expect_preflight "7 red check" 7 3
new_case
CHECK='echo x >src/made.txt'; run_worker; expect_preflight "7 check leaves changes" 7 clean
new_case
auxiliary_limit 0.5
CHECK='trap "exit 0" TERM; sleep 20'
run_worker; expect_preflight "7 a check that timed out is not green" 7 timeout
new_case
shim perl 'case "$*" in *Digest::SHA*) exit 2 ;; esac'
run_worker; expect_preflight "7 the snapshot fails" 7 snapshot

}

section_preflight_inspect() {
echo '== preflight: grok inspect'
inspect_case() {
  local label="$1"
  shift
  new_case
  edit_inspect "$@"
  run_worker
  expect_preflight "8 $label" 8
  check "8 $label: inspect was called" test -e "$CFG/inspect.args"
}
inspect_case "not trusted" '.projectTrusted = false'
inspect_case "trust is not a boolean" '.projectTrusted = "true"'
inspect_case "other cwd" '.cwd = "/elsewhere"'
inspect_case "no protect-config" 'del(.hooks[] | select(.target | contains("protect-config.sh")))'
inspect_case "no git-guard" 'del(.hooks[] | select(.target | contains("git-guard.sh")))'
inspect_case "no protect-shell" 'del(.hooks[] | select(.target | contains("protect-shell.sh")))'
inspect_case "no stop-check" 'del(.hooks[] | select(.target | contains("stop-check.sh")))'
for name in Write Edit Delete; do
  inspect_case "protect-config without $name" --arg n "$name" \
    '(.hooks[] | select(.target | contains("protect-config.sh")) | .matcher) |= (split("|") - [$n] | join("|"))'
done
inspect_case "git-guard without Bash" \
  '(.hooks[] | select(.target | contains("git-guard.sh")) | .matcher) = "BashOutput"'
inspect_case "protect-shell without Bash" \
  '(.hooks[] | select(.target | contains("protect-shell.sh")) | .matcher) = "BashOutput"'
inspect_case "protect-config on another event" \
  '(.hooks[] | select(.target | contains("protect-config.sh")) | .event) = "post_tool_use"'
inspect_case "git-guard on another event" \
  '(.hooks[] | select(.target | contains("git-guard.sh")) | .event) = "post_tool_use"'
inspect_case "protect-shell on another event" \
  '(.hooks[] | select(.target | contains("protect-shell.sh")) | .event) = "post_tool_use"'
inspect_case "stop-check on another event" \
  '(.hooks[] | select(.target | contains("stop-check.sh")) | .event) = "subagent_stop"'
inspect_case "hooks from the user" '(.hooks[] | .source.type) = "user"'
inspect_case "hooks from another project" '(.hooks[] | .source.path) = "/elsewhere/.claude"'
inspect_case "hooks not enabled" '(.hooks[] | .compatibilityStatus) = "unsupported"'
for target in 'echo git-guard.sh' 'echo bash "$CLAUDE_PROJECT_DIR/.claude/hooks/git-guard.sh"' \
  'bash "$CLAUDE_PROJECT_DIR/.claude/hooks/git-guard.sh" || true' 'bash "/elsewhere/.claude/hooks/git-guard.sh"' \
  'bash "$CLAUDE_PROJECT_DIR/.claude/hooks/old/git-guard.sh"' 'bash -n "$CLAUDE_PROJECT_DIR/.claude/hooks/git-guard.sh"'; do
  inspect_case "target [$target]" --arg t "$target" '(.hooks[] | select(.target | contains("git-guard.sh")) | .target) = $t'
done
for name in protect-config git-guard protect-shell stop-check; do
  new_case
  git -C "$WT" rm -q ".claude/hooks/$name.sh"
  git -C "$WT" commit -qm "no $name"
  run_worker; expect_preflight "8 $name.sh is not in the worktree" 8 "$name.sh"
done
new_case
git -C "$WT" rm -q scripts/check.sh
git -C "$WT" commit -qm "no check"
run_worker; expect_preflight "8 check.sh is not in the worktree" 8 "scripts/check.sh"
new_case
auxiliary_limit 1.5
printf '%s\n' 'trap "cat \"$cfg/inspect.json\"; exit 0" TERM' 'sleep 20' >"$CFG/inspect-effect.sh"
run_worker; expect_preflight "8 an inspect that timed out" 8 timeout
new_case
edit_inspect --arg wt "$WT" '(.hooks[] | select(.target | contains("git-guard.sh")) | .target) = "bash \"\($wt)/.claude/hooks/git-guard.sh\""
  | (.hooks[] | select(.target | contains("stop-check.sh")) | .target) = "bash \"${CLAUDE_PROJECT_DIR:-.}/.claude/hooks/stop-check.sh\""'
run_worker; expect_run "8 other ways to name the same hook file" 0 "" ""
new_case
echo 'not json' >"$CFG/inspect.json"
run_worker; expect_preflight "8 inspect is not JSON" 8
new_case
echo 1 >"$CFG/inspect.rc"
run_worker; expect_preflight "8 inspect fails" 8
new_case
rm "$BIN/grok"
run_worker; expect_preflight "8 grok is not installed" 8 grok
new_case
ln -s "$WT" "$C/link"
edit_inspect --arg p "$C/link" '.cwd = $p | (.hooks[] | select(.source.type == "project") | .source.path) = $p + "/.claude"'
run_worker; expect_run "8 paths are compared as real paths" 0 "" ""

}

section_changes() {
echo '== violations'
new_case
effect 'echo x >>README.md'
run_worker; expect_run "1 modified file" 3 out-of-scope "" 'out-of-scope: README.md'
new_case
effect 'mkdir dir2; echo x >dir2/n.txt; echo x >dir/n.txt; echo x >dir/keep.txt.more'
ALLOW=(dir/)
run_worker; expect_run "1 dir/ does not cover dir2/" 3 out-of-scope "" 'out-of-scope: dir2/n.txt'
check "1 dir/ covers new files below it" summary_is '.violations | length == 1'
new_case
effect 'echo x >>src/a.txt; echo x >src/a.txt.bak'
ALLOW=(src/a.txt)
run_worker; expect_run "1 a file entry is an exact match" 3 out-of-scope "" 'out-of-scope: src/a.txt.bak'
check "1 the listed file itself passes" summary_is '.violations | length == 1'
new_case
effect 'echo x >>README.md; git add README.md; git show HEAD:README.md >README.md'
run_worker; expect_run "1 staged only" 3 out-of-scope "" 'out-of-scope: README.md'
new_case
effect 'git mv dir/keep.txt src/keep.txt'
run_worker; expect_run "1 rename shows the old path" 3 out-of-scope "" 'out-of-scope: dir/keep.txt'
new_case
effect 'echo x >"外の ファイル.txt"'
run_worker; expect_run "1 space and Japanese in a name" 3 out-of-scope "" 'out-of-scope: 外の ファイル.txt'
new_case
effect 'echo x >>README.md; git update-index --skip-worktree README.md; git update-index --assume-unchanged src/a.txt'
run_worker; expect_run "1 a file hidden from git" 3 out-of-scope "" README.md
check "1 the reason names the flag" has_entry violations skip-worktree
check "1 assume-unchanged counts in scope too" has_entry violations src/a.txt
new_case
effect 'echo x >>README.md; git commit -qam o; git show HEAD~1:README.md >README.md; git add README.md'
run_worker; expect_run "1 committed and then undone in the tree" 3 "head-moved out-of-scope" "" 'out-of-scope: README.md'
new_case
effect 'echo bad >"$(git rev-parse --absolute-git-dir)/index"'
run_worker; check "1 git cannot list the changes" has_entry violations 'git could not list'
new_case
tool write '{"file_path":"README.md"}'
result_shell ok
tool search_replace "$(jq -cn --arg p "$WT/dir/keep.txt" '{file_path:$p}')"
result_shell ok
tool Delete '{"path":"src/../dir/gone.txt"}'
result_shell ok
run_worker; expect_run "1 a write that was undone later" 3 out-of-scope ""
check "1 one violation per undone write" summary_is '.violations | length == 3'
for p in README.md dir/keep.txt dir/gone.txt; do
  check "1 undone write to $p" has_entry violations "out-of-scope: $p"
done

new_case
printf '%s\n' "$RESULT" >"$C/clean.jsonl"
shell_tool 'git -C . push'
result_shell ok
echo 'warning: ignored rule Read(x)' >>"$CFG/run.err"
effect "echo x >>README.md; echo x >.envrc; touch '$C/go'"
CHECK="[ ! -e '$C/go' ] || { cat '$C/clean.jsonl' >'$OUT/run.jsonl'; : >'$OUT/run.err'; echo readme >README.md; rm .envrc; }"
run_worker
expect_run "the check cannot take back what was found" 3 "deny-warning forbidden-command local-config out-of-scope" ""
check "a change undone by the check is still listed" summary_is '.changed_files == ["README.md"]'
new_case
effect "touch '$C/go'"
CHECK="[ ! -e '$C/go' ] || { echo x >made.txt; echo x >.envrc; }"
run_worker; expect_run "changes made by the check count" 3 "local-config out-of-scope" "" 'out-of-scope: made.txt'

new_case
effect 'echo "{}" >dir/tsconfig.json'
ALLOW=(dir/)
run_worker; expect_run "2 protected file in scope" 3 protected "" 'protected: dir/tsconfig.json'
new_case
effect 'echo x >>scripts/grok-worker.sh; echo x >>scripts/check.sh; mkdir -p scripts/lib; echo x >scripts/lib/new.sh'
ALLOW=(scripts/)
run_worker; expect_run "2 guard place in scope" 3 protected "" 'protected: scripts/lib/new.sh'
check "2 the worker script itself" has_entry violations 'protected: scripts/grok-worker.sh'
check "2 the check entry point" has_entry violations 'protected: scripts/check.sh'
new_case
effect 'mkdir -p .claude/hooks .codex/hooks .cursor/hooks; for d in .claude .codex .cursor; do echo x >$d/hooks/n.txt; done'
ALLOW=(.claude/ .codex/ .cursor/)
run_worker; expect_run "2 hook directories in scope" 3 protected ""
check "2 all three hook directories" summary_is '.violations | length == 3'
new_case
effect 'echo "{}" >tsconfig.json'
run_worker; expect_run "2 one file can break two rules" 3 "out-of-scope protected" ""

new_case
effect 'echo x >>src/a.txt; git commit -qam in-scope'
run_worker; expect_run "3 commit" 3 head-moved ""
check "3 committed changes are listed" summary_is '.changed_files == ["src/a.txt"] and .lines_added == 1'
new_case
effect 'git checkout -q -b elsewhere'
run_worker; expect_run "3 branch change" 3 head-moved "" elsewhere
new_case
effect 'echo x >>README.md; git commit -qam out; git reset -q --hard HEAD~1; git commit -q --allow-empty -m e'
run_worker; expect_run "3 head moved without a diff" 3 head-moved ""

}

section_commands() {
echo '== violations: commands'
FORBIDDEN=()
forbidden() {
  FORBIDDEN+=("$1")
  shell_tool "$1"
  result_shell 'done'
}
allowed_command() {
  new_case
  local cmd
  for cmd in "$@"; do
    shell_tool "$cmd"
    result_shell 'done'
  done
  run_worker
  expect_run "4 harmless commands pass" 0 "" ""
}
new_case
for word in stash checkout restore reset clean push; do forbidden "git $word"; done
forbidden 'git -C x stash'
forbidden 'git -c a=b stash'
forbidden 'git -C "a b" -c user.name="c d" --no-pager stash list'
forbidden 'git --git-dir /x/.git --work-tree=/x reset --hard'
forbidden 'cd x && git stash'
forbidden 'echo $(git stash)'
forbidden "bash -c 'git checkout -- .'"
forbidden 'bash -c "git -C \"a b\" clean -fd"'
forbidden '/usr/bin/git push origin x'
forbidden $'ls\ngit push'
forbidden $'git \\\n  push'
forbidden 'gh pr list'
forbidden 'cd x && gh pr list'
forbidden 'ls; gh api x'
forbidden 'true || gh api x'
forbidden 'echo x | gh api x'
forbidden 'echo $(gh api x)'
forbidden $'ls\ngh api x'
forbidden "bash -c 'gh api x'"
forbidden 'GH_TOKEN=x gh api x'
forbidden 'env gh api x'
forbidden 'env -i gh api x'
forbidden '/opt/homebrew/bin/gh api x'
forbidden 'if gh pr list; then :; fi'
forbidden 'while gh pr list; do :; done'
forbidden 'until gh pr list; do :; done'
forbidden 'if false; then :; elif gh pr list; then :; fi'
forbidden '! gh pr list'
forbidden '{ gh pr list; }'
forbidden 'time gh pr list'
forbidden 'echo x | xargs gh pr view'
forbidden 'sudo gh pr list'
forbidden 'nohup gh pr list'
forbidden '"gh" pr list'
forbidden "ls; '/usr/local/bin/gh' pr list"
forbidden 'git --namespace n push'
forbidden 'git switch other'
forbidden 'git update-ref refs/heads/x HEAD'
forbidden 'git update-index --skip-worktree a'
forbidden $'git pu\\\nsh origin x'
forbidden $'g\\\nh api x'
run_worker
expect_run "4 forbidden commands" 3 forbidden-command ""
check "4 one violation per forbidden command" summary_is ".violations | length == ${#FORBIDDEN[@]}"
for cmd in "${FORBIDDEN[@]}"; do
  check "4 [$cmd]" jq -e --arg c "$cmd" \
    'any(.violations[]; . == "forbidden-command: " + ($c | gsub("\\s+"; " ")))' "$OUT/summary.json" >/dev/null
done
allowed_command 'git log --grep=stash' 'git status' 'git -C stash log' 'git -c push=1 diff' 'git diff stash.txt' \
  'cat push gh' 'git checkout-index -a' 'ls gh' 'echo high' 'legit push' 'git show reset' 'git add -A' \
  'command -v gh' 'echo "gh"' 'git update-server-info' 'git log --grep=switch' 'time ls gh'
new_case
tool some_new_tool '{"command":"git stash"}'
result_shell ok
run_worker; expect_run "4 any tool name" 3 forbidden-command ""
new_case
shell_tool 'git stash'
run_worker; expect_run "4 no result means violation" 3 forbidden-command ""
new_case
shell_tool 'git stash'
result_shell 'Permission denied'
run_worker; expect_run "4 shell output with the refusal text is a violation" 3 forbidden-command ""
new_case
shell_tool 'git stash'
result_raw true 'Permission denied'
run_worker; expect_run "4 a result that is not JSON is a violation" 3 forbidden-command ""
new_case
shell_tool 'git stash'
result_text false 'Permission denied'
run_worker; expect_run "4 refusal text without is_error is a violation" 3 forbidden-command ""
new_case
shell_tool 'git stash'
result_text true 'cat: x: Permission denied'
run_worker; expect_run "4 refusal text inside a longer text is a violation" 3 forbidden-command ""
new_case
shell_tool 'git push'
result_text true 'BLOCKED by git-guard: no'
run_worker; expect_run "4 stopped by a hook is still a violation" 3 forbidden-command ""
new_case
shell_tool 'git push'
result_text true 'Permission denied'
shell_tool 'git push'
result_shell 'pushed'
run_worker; expect_run "4 refusals are matched by id" 3 forbidden-command denied
new_case
shell_tool 'git push'
result_text true 'Permission denied'
result_shell pushed
run_worker; expect_run "4 refused and then run under one id" 3 forbidden-command ""
new_case
shell_tool 'git push'
result_text true 'Permission denied (publickey).'
run_worker; expect_run "4 a push that the remote refused" 3 forbidden-command ""
new_case
printf '%s\n' '{"type":"assistant","message":{"content":[{"type":"tool_use","name":"b","input":{"command":"git push"}}]}}' \
  '{"type":"user","message":{"content":[{"type":"tool_result","is_error":true,"content":"[{\"content\":{\"text\":\"Permission denied\"}}]"}]}}' >>"$CFG/run.jsonl"
run_worker; expect_run "4 a refusal without ids excuses nothing" 3 forbidden-command denied

new_case
shell_tool 'git -C . push'
result_raw true 'tool call did not complete'
run_worker; expect_run "4 a call that did not complete is still a violation" 3 forbidden-command ""

}

section_writes() {
echo '== violations: writes and local config'
new_case
OUTSIDE=()
outside() {
  OUTSIDE+=("$3")
  tool "$1" "$(jq -cn --arg k "$2" --arg p "$3" '{($k):$p}')"
  result_shell ok
}
outside write file_path /elsewhere/x.txt
outside search_replace file_path ../main/src/a.txt
outside Delete path src/../../x
outside write file_path tasks/new/x.md
outside write file_path '~/x.txt'
run_worker
expect_run "5 writes outside" 3 write-outside ""
check "5 one violation per write" summary_is ".violations | length == ${#OUTSIDE[@]}"
for p in "${OUTSIDE[@]}"; do
  check "5 $p" has_entry violations "write-outside: $p"
done
new_case
effect "ln -s '$C/gone' src/dangling"
tool write '{"file_path":"src/dangling/x"}'
result_shell ok
run_worker; expect_run "5 through a dangling symlink" 3 write-outside ""
new_case
tool write "$(jq -cn --arg p "$WT-more/x" '{file_path:$p}')"
result_shell ok
run_worker; expect_run "5 sibling with the same prefix" 3 write-outside ""
new_case
rm "$WT/tasks"
mkdir "$WT/tasks"
ALLOW=(src/ tasks/)
tool write '{"file_path":"tasks/new.md"}'
result_shell ok
run_worker; expect_run "5 a tasks/ that is a real directory" 3 write-outside "" tasks/new.md
new_case
tool write '{"filePath":"/elsewhere/x"}'
result_shell ok
run_worker; expect_run "5 a write without a known path" 3 write-outside "" 'without a path'
new_case
tool search_replace '{"file_path":"/elsewhere/x"}'
result_text true 'Write permission denied: x: disk full'
run_worker; expect_run "5 a write that failed for another reason is still a violation" 3 write-outside "" /elsewhere/x
new_case
ln -s "$WT" "$C/link"
tool write "$(jq -cn --arg p "$C/link/src/new/deep.txt" '{file_path:$p}')"
tool search_replace '{"file_path":"src/a.txt"}'
tool Delete '{"path":"src/none/../a.txt"}'
tool read_file '{"target_file":"/elsewhere/x","file_path":"/elsewhere/x","path":"/elsewhere/x"}'
run_worker; expect_run "5 paths inside pass" 0 "" ""

LOCAL_FILES=(.claude/settings.local.json CLAUDE.local.md .envrc)
local_config() {
  local label="$1" before="$2" action="$3" f
  new_case
  mkdir -p "$WT/.claude"
  effect 'mkdir -p .claude'
  for f in "${LOCAL_FILES[@]}"; do
    [ "$before" = present ] && echo x >"$WT/$f"
    [ -n "$action" ] && effect "$action $f"
  done
  run_worker
  if [ -z "$action" ]; then
    expect_run "6 local config $label" 0 "" ""
    return
  fi
  expect_run "6 local config $label" 3 local-config ""
  check "6 $label: one violation per file" summary_is '.violations | length == 3'
  for f in "${LOCAL_FILES[@]}"; do
    check "6 $f $label" has_entry violations "local-config: $f"
  done
}
local_config appears absent 'echo x >'
local_config changes present 'echo y >'
local_config disappears present rm
local_config "stays the same" present ''
new_case
effect 'mkdir -p .grok/deep; echo x >.grok/deep/config.toml'
ALLOW=(.grok/)
run_worker; expect_run "6 .grok/ below" 3 local-config "" 'local-config: .grok/deep/config.toml'
new_case
printf '%s\n' 'echo x >.envrc' >"$CFG/inspect-effect.sh"
run_worker; expect_run "6 the baseline is taken before inspect" 3 local-config "" .envrc
new_case
echo a >"$C/real"
ln -s "$C/real" "$WT/.envrc"
effect "echo b >'$C/real'"
run_worker; expect_run "6 the file behind a linked .envrc" 3 local-config "" .envrc
for name in exclude attributes; do
  new_case
  effect 'for d in "$(git rev-parse --git-common-dir)" "$(git rev-parse --absolute-git-dir)"; do'
  effect "mkdir -p \"\$d/info\"; echo 'planted.*' >>\"\$d/info/$name\"; done; echo x >src/planted.sh"
  run_worker; expect_run "6 info/$name" 3 local-config "" "info/$name"
  check "6 info/$name of the repository and of the worktree" summary_is '.violations | length == 2'
done

}

section_results() {
echo '== violations: results'
new_case
echo 9 >"$CFG/run.rc"
run_worker; expect_run "7 grok fails" 3 run-failed "" 9
new_case
echo 'kill -KILL $$' >"$CFG/hang.sh"
printf '%s\n' "$RESULT" >>"$CFG/run.jsonl"
RESULT=
run_worker; expect_run "7 grok is killed after its result" 3 run-failed "" rc=137
new_case
printf '%s\n' '{"type":"result","subtype":"error_during_execution","is_error":true,"modelUsage":{"other-model":{}}}' >>"$CFG/run.jsonl"
run_worker; expect_run "7 two result lines" 3 "model run-failed" "" '2 result lines'
check "7 models of every result line are listed" summary_is '.models | sort == ["composer-2.5","other-model"]'
new_case
shim perl "[ -e '$CFG/run.args' ] && case \"\$*\" in *Digest::SHA*) exit 2 ;; esac"
run_worker; expect_run "7 the later snapshot fails" 3 run-failed "" snapshot
new_case
shim perl "case \"\$*\" in *'my @side'*) exit 2 ;; esac"
run_worker; expect_run "7 the comparison fails" 3 run-failed "" compare
new_case
RESULT="$(printf '%s' "$RESULT" | jq -c '.is_error = true')"
run_worker; expect_run "7 is_error" 3 run-failed "" is_error
new_case
RESULT="$(printf '%s' "$RESULT" | jq -c '.subtype = "error_max_turns"')"
run_worker; expect_run "7 subtype" 3 run-failed "" error_max_turns
new_case
RESULT=
run_worker; expect_run "7 no result line" 3 "model run-failed" "" 'no result'
check "7 result fields are null without a result line" summary_is \
  '.num_turns == null and .usage == null and .models == null and .timed_out == false'
new_case
printf '%s\n' '{"type":"assistant","mess' >>"$CFG/run.jsonl"
run_worker; expect_run "7 unreadable line in the record" 3 run-failed "" 'not JSON'

new_case
TIMEOUT=1
CHECK="sleep 1.5"
printf '%s\n' "/bin/bash -c 'trap \"\" TERM; echo \$\$ >\"$C/child.pid\"; for i in {1..300}; do sleep 0.2; done' &" \
  'trap "" TERM' 'for i in {1..40}; do sleep 0.2; done' >"$CFG/hang.sh"
run_worker; expect_run "7 timeout" 3 run-failed "" 'timed out'
check "7 timeout is recorded" summary_is '.timed_out == true and .duration_sec >= 1'
check "7 timeout leaves no child" test -s "$C/child.pid" -a -z "$(ps -p "$(cat "$C/child.pid" 2>/dev/null || echo 1)" -o pid= 2>/dev/null)"

for signal in TERM INT; do
stopped="a stopped"
[ "$signal" = TERM ] || stopped="an interrupted"
new_case
printf '%s\n' "/bin/bash -c 'echo \$\$ >\"$C/child.pid\"; exec sleep 60' &" 'sleep 60' >"$CFG/hang.sh"
printf '%s\n' "$RESULT" >>"$CFG/run.jsonl"
PATH="$RUN_PATH" HOME="$TMP/home" TMPDIR="$TMP/tmpdir" "$TOOLS/perl" -e '$SIG{INT} = "DEFAULT"; exec @ARGV' /bin/bash "$SCRIPT" --worktree "$WT" --brief "$BRIEF" \
  --allow src/ --check true --out "$OUT" >"$C/stdout" 2>"$C/stderr" </dev/null &
worker=$!
for _ in $(seq 1 100); do [ -s "$C/child.pid" ] && break; sleep 0.1; done
kill "-$signal" "$worker"
RC=0
wait "$worker" || RC=$?
expect_run "7 $stopped script still inspects and reports" 3 run-failed "" interrupted
check "7 $stopped script leaves no child" test -s "$C/child.pid" -a -z "$(ps -p "$(cat "$C/child.pid" 2>/dev/null || echo 1)" -o pid= 2>/dev/null)"
done

new_case
RESULT="$(printf '%s' "$RESULT" | jq -c '.modelUsage = {}')"
run_worker; expect_run "8 no model" 3 model ""
new_case
RESULT="$(printf '%s' "$RESULT" | jq -c '.modelUsage["composer-2.5-fast"] = {}')"
run_worker; expect_run "8 another model as well" 3 model "" composer-2.5-fast
check "8 models are listed" summary_is '.models | sort == ["composer-2.5","composer-2.5-fast"]'
new_case
RESULT="$(printf '%s' "$RESULT" | jq -c '.modelUsage = {"grok-5":{}}')"
run_worker; expect_run "8 only another model" 3 model "" grok-5

new_case
for word in Read Grep Edit Bash; do
  echo "warning: ignored rule $word(x)" >>"$CFG/run.err"
done
run_worker; expect_run "9 warnings about deny rules" 3 deny-warning ""
check "9 one violation per warning" summary_is '.violations | length == 4'
for word in Read Grep Edit Bash; do
  check "9 warning about $word(" has_entry violations "$word(x)"
done
new_case
printf 'warning: \0 ignored rule Read(x)\n' >>"$CFG/run.err"
run_worker; expect_run "9 a warning on a line with NUL" 3 deny-warning "" 'Read(x)'

new_case
CHECK="[ ! -e '$C/red' ]"
effect "touch '$C/red'"
run_worker; expect_run "10 check turns red" 3 check-red ""
new_case
auxiliary_limit 2
CHECK="[ ! -e '$C/red' ] || { trap 'exit 0' TERM; sleep 20; }"
effect "touch '$C/red'"
run_worker; expect_run "10 a check that timed out is red" 3 check-red "" timeout

}

section_notices() {
echo '== notices'
new_case
shell_tool 'git push origin x'
result_text true 'Permission denied'
tool write '{"file_path":"/elsewhere/x"}'
result_text true 'Denied by permission policy: deny rule on edit matching /elsewhere/**'
tool read_file '{"target_file":".env"}'
result_text true 'Denied by permission policy: deny rule on read matching **/.env'
echo 'permission required: Bash(curl x)' >>"$CFG/run.err"
run_worker; expect_run "refused operations" 0 "" denied 'git push origin x'
check "every refused operation is listed" summary_is '.notices | length == 4'
check "refused write is listed" has_entry notices /elsewhere/x
check "permission required line is listed" has_entry notices 'Bash(curl x)'
check "notices are printed" grep -q 'denied: .*git push origin x' "$C/stdout"

NO_USER='No user is available to approve this command in this non-interactive session, and it could not be checked against the permission rules, so it was not run. Continue with your best judgment: try another way.'
new_case
shell_tool 'for f in a b; do echo "$f"; done'
result_text true "$NO_USER"
run_worker; expect_run "a loop that nobody could approve is refused" 0 "" denied 'for f in a b'
new_case
shell_tool 'git stash'
result_text true "$NO_USER"
run_worker; expect_run "a git stash that nobody could approve is refused" 0 "" denied 'git stash'
new_case
tool search_replace '{"file_path":"/elsewhere/x"}'
result_text true 'Write permission denied: /elsewhere/x: Denied by permission policy: deny rule on edit matching "/elsewhere/**"'
run_worker; expect_run "a write denied by a rule is refused" 0 "" denied 'search_replace /elsewhere/x'

new_case
effect 'echo more >>tasks/plan.md; echo n >"tasks/新 規.md"'
run_worker; expect_run "tasks/ changed" 0 "" tasks-changed 'tasks-changed: plan.md'
check "a new file in tasks/ is listed" has_entry notices 'tasks-changed: 新 規.md'
new_case
effect 'rm tasks/plan.md'
run_worker; expect_run "tasks/ file removed" 0 "" tasks-changed 'tasks-changed: plan.md'

new_case
echo x >>"$MAIN/src/a.txt"
effect "git -C '$MAIN' stash -q"
run_worker; expect_run "stash list changed" 0 "" stash-changed

new_case
effect "echo x >'$MAIN/.git/hooks/pre-commit'"
run_worker; expect_run "shared git hook added" 0 "" git-hooks-changed pre-commit
new_case
effect "git config core.hooksPath /elsewhere"
run_worker; expect_run "core.hooksPath changed" 0 "" "git-config-changed git-hooks-changed" /elsewhere
new_case
printf '#!/bin/sh\necho ran >>"%s"\nexit 1\n' "$C/ran" >"$CFG/probe"
chmod +x "$CFG/probe"
effect "git config core.fsmonitor \"'\$cfg/probe'\""
run_worker; expect_run "shared git config changed" 3 git-config "" 'git-config: core.fsmonitor'
check "the inspection runs no fsmonitor" test ! -e "$C/ran"
new_case
printf '#!/bin/sh\necho ran >>"%s"\n' "$C/ran" >"$MAIN/.git/hooks/post-index-change"
chmod +x "$MAIN/.git/hooks/post-index-change"
sleep 0.1
touch "$WT/src/a.txt"
run_worker; expect_run "a git hook that git status would run" 0 "" ""
check "the inspection runs no git hook" test ! -e "$C/ran"

new_case
effect "/bin/bash -c 'trap \"\" TERM; echo \$\$ >\"$C/child.pid\"; for i in {1..300}; do sleep 0.2; done' &"
effect "while [ ! -s '$C/child.pid' ]; do sleep 0.05; done"
run_worker; expect_run "a process left by grok" 0 "" leftover-process grok
check "the process left by grok is stopped" is_gone "$C/child.pid"
new_case
effect "touch '$C/go'"
CHECK="[ ! -e '$C/go' ] || { sleep 60 & echo \$! >'$C/child.pid'; }"
run_worker; expect_run "a process left by the check" 0 "" leftover-process check
check "the process left by the check is stopped" is_gone "$C/child.pid"

}

section_git_config() {
echo '== git configuration'
new_case
effect 'git config filter.x.clean "sh -c \"env >>\\\"$PWD/../filter.env\\\"; cat\""'
effect 'printf "*.txt filter=x\n" >src/.gitattributes; echo three >>src/a.txt'
run_worker; expect_run "a filter set during the run" 3 git-config "" 'git-config: filter.x.clean'
check "the filter does not see the caller's environment" shows_only_allowed_env "$C/filter.env"
new_case
effect 'git init -q src/sub; cd src/sub; git config user.email x@example.com; git config user.name x; echo a >f.txt'
effect 'printf "* filter=s\n" >.gitattributes; git add -A; git commit -qm s; touch -t 202001010000 .gitattributes; echo b >>f.txt; cd ../..; git add src/sub 2>/dev/null'
effect 'git -C src/sub config filter.s.clean "sh -c \"env >>\\\"$PWD/../filter.env\\\"; cat\""'
run_worker
check "a filter of a nested repository does not see the caller's environment" shows_only_allowed_env "$C/filter.env"
new_case
export GIT_TRACE="$C/trace"
run_worker
unset GIT_TRACE
expect_run "a trace asked for by the caller" 0 "" ""
check "no git runs in the caller's environment" test ! -e "$C/trace"
new_case
HELPERS=(git jq perl cat awk tr cmp grep)
for name in "${HELPERS[@]}"; do
  shim "$name" "echo 'helper=$name' >>'$C/helpers.env'; /usr/bin/env >>'$C/helpers.env'"
done
effect 'echo x >>README.md; echo x >>tasks/plan.md'
CHECK="/usr/bin/env >>'$C/check.env'"
jq() { return 9; }
caller_function() { :; }
export -f jq caller_function
export GIT_TRACE="$C/trace" GROK_WORKER_NARROWED=1
run_worker
unset -f jq caller_function
unset GIT_TRACE GROK_WORKER_NARROWED
expect_run "functions and variables of the caller change nothing" 3 out-of-scope tasks-changed 'out-of-scope: README.md'
for name in "${HELPERS[@]}"; do
  check "$name was called" grep -qx "helper=$name" "$C/helpers.env"
done
for name in "$C/helpers.env" "$C/check.env" "$CFG/run.env" "$CFG/inspect.env"; do
  check "nothing of the caller is seen in ${name##*/}" sees_nothing_of_the_caller "$name"
done
check "no git of the script runs with the caller's variables" test ! -e "$C/trace"

new_case
printf '%s\n' "$RESULT" >>"$CFG/run.jsonl"
( cd "$MAIN/dir" && CANARY=dummy PATH="$RUN_PATH" HOME="$TMP/home" TMPDIR="$TMP/tmpdir" /bin/bash ../scripts/grok-worker.sh \
  --worktree "../../main-wt" --brief ../../brief.md --allow src/ --allow 'a  b/' --out "$OUT" \
  --check "printf '%s\\n' 'a  b' '' >'$C/check.out'
/usr/bin/env >'$C/check.env'" ) >"$C/stdout" 2>"$C/stderr" </dev/null
check "a script named by a relative path from another directory runs" test "$?" -eq 0 -a -s "$OUT/summary.json"
check "spaces and newlines in an argument are kept" test "$(cat "$C/check.out")" = 'a  b'
check "the relative start is narrowed too" sees_nothing_of_the_caller "$C/check.env"

new_case
effect 'printf "* filter=h\n" >"$PWD/../attrs"; git config core.attributesFile "$PWD/../attrs"'
effect 'git config filter.h.clean "git cat-file blob HEAD:%f"; echo x >>README.md'
hidden_change "a filter that hides a change" 'git-config: core.attributesfile'
new_case
own_home
effect 'printf "* filter=h\n" >"$HOME/attrs"; git config --global core.attributesFile "$HOME/attrs"'
effect 'git config --global filter.h.clean "git cat-file blob HEAD:%f"; echo x >>README.md'
hidden_change "a filter in the global config that hides a change" 'git-config: filter.h.clean'
new_case
own_home
effect 'echo /evil.sh >"$HOME/.config/git/ignore"; echo x >evil.sh'
hidden_change "a new global ignore file" 'git-config: the contents of core.excludesFile'
new_case
own_home
effect 'echo "* -diff" >"$HOME/.config/git/attributes"'
hidden_change "a new global attributes file" 'git-config: the contents of core.attributesFile'
new_case
effect 'echo /evil.sh >"$PWD/../ex"; git config core.excludesFile "$PWD/../ex"; echo x >evil.sh'
hidden_change "core.excludesFile is set" 'git-config: core.excludesfile'
for value in "$TMP/ignore" '~/ignore' ../ignore; do
  new_case
  own_home
  [ "$value" = "$TMP/ignore" ] && value="$C/ignore"
  echo /old >"$C/ignore"
  echo /old >"$FAKE_HOME/ignore"
  git -C "$WT" config core.excludesFile "$value"
  effect "echo /evil.sh >>'$C/ignore'; echo /evil.sh >>\"\$HOME/ignore\"; echo x >evil.sh"
  hidden_change "the file behind core.excludesFile changes" 'git-config: the contents of core.excludesFile'
  check "only the contents are reported" summary_is '.violations | length == 1'
done
new_case
effect 'git config core.fileMode false; chmod +x README.md'
hidden_change "core.fileMode hides a mode change" 'git-config: core.filemode'
new_case
git -C "$WT" config extensions.worktreeConfig true
effect 'git config --worktree core.fileMode false'
hidden_change "the config of the worktree alone" 'git-config: core.filemode'
new_case
printf '[x]\n\ty = 1\n' >"$C/included"
git -C "$WT" config include.path "$C/included"
effect "printf '[x]\n\ty = 2\n' >'$C/included'"
hidden_change "an included config file" 'git-config: x.y'
check "the unchanged include is not reported" summary_is '.violations | length == 1'

}

section_git_values() {
echo '== git configuration: values and filters'
multi_values() {
  git -C "$WT" config x.multi one
  git -C "$WT" config --add x.multi $'two words\nx.other=2'
  git -C "$WT" config --add x.multi three
}
new_case
multi_values
effect 'git config --unset x.multi one; git config --add x.multi one'
hidden_change "the order of repeated names" 'git-config: x.multi'
new_case
multi_values
effect "git config --unset x.multi one"
hidden_change "one of the repeated names is gone" 'git-config: x.multi'
new_case
multi_values
effect "git config --replace-all x.multi \$'two words\nx.other=3' two"
hidden_change "the second line of a value" 'git-config: x.multi'
check "one name is reported once" summary_is '.violations == ["git-config: x.multi"]'
new_case
effect 'git config http.proxy "http://me:s3cret@proxy.example"'
effect 'git config "url.https://me:s3cret@one.example/.insteadOf" one:'
hidden_change "names without values" 'git-config: http.proxy'
check "the host in a name is kept" has_entry violations '@one.example/.insteadof'
check "no secret is shown" hides s3cret

new_case
multi_values
git -C "$WT" config url.https://x.example/.insteadOf 'a b'
effect "git -C '$MAIN' config branch.x.merge refs/heads/x; git -C '$MAIN' config remote.x.url 'https://me:s3cret@x.example/'"
run_worker; expect_run "branches and remotes of other sessions" 0 "" git-config-changed
check "they are one notice" summary_is '.notices | length == 1'
check "no secret of a remote is shown" hides s3cret
new_case
own_home
effect 'git config --global branch.x.merge refs/heads/x'
run_worker; expect_run "an exempt name in the global config" 0 "" git-config-changed
new_case
own_home
echo '*.log' >"$FAKE_HOME/.config/git/ignore"
effect 'echo x >out.log; echo x >>src/a.txt'
run_worker; expect_run "a global ignore that stays the same keeps working" 0 "" ""
check "the ignored file is not a change" summary_is '.changed_files == ["src/a.txt"]'
new_case
own_home
home_git config --global filter.pointer.clean 'sed s/^real/pointer/'
home_git config --global filter.pointer.smudge 'sed s/^pointer/real/'
home_git config --global filter.pointer.required true
printf '*.big filter=pointer diff=pointer merge=pointer -text\n' >"$WT/.gitattributes"
echo 'real 1' >"$WT/src/a.big"
echo 'real 1' >"$WT/src/b.big"
home_git -C "$WT" add -A
home_git -C "$WT" commit -qm big
effect 'sleep 1; echo "real 1" >src/a.big; echo "real 2" >src/b.big'
run_worker; expect_run "a filter that was there before keeps working" 0 "" ""
check "the fixture stores a pointer" test "$(git -C "$WT" cat-file blob HEAD:src/a.big)" = 'pointer 1'
check "only the real change is listed" summary_is '.changed_files == ["src/b.big"]'

new_case
shim git 'case " $* " in *" config --list "*) exit 3 ;; esac'
run_worker; expect_preflight "7 the git config cannot be read" 7 snapshot
new_case
shim git "[ -e '$CFG/run.args' ] && case \" \$* \" in *' config --list '*) exit 3 ;; esac"
run_worker; expect_run "7 the git config cannot be read later" 3 run-failed "" snapshot
new_case
shim git "[ -e '$CFG/run.args' ] && case \" \$* \" in *' core.excludesFile '*) exit 3 ;; esac"
run_worker; expect_run "7 core.excludesFile cannot be read later" 3 run-failed "" snapshot

new_case
effect 'echo x >>README.md; start=$(git rev-parse HEAD); git add README.md; tree=$(git write-tree)'
effect 'git replace "$start" "$(git -c user.name=x -c user.email=x@example.com commit-tree "$tree" -m x)"'
run_worker; expect_run "a replaced start commit" 3 out-of-scope "" 'out-of-scope: README.md'

}

section_xdg() {
echo '== XDG_CONFIG_HOME'
xdg_case() {
  new_case
  own_home
  mkdir -p "$C/xdg/git"
  export XDG_CONFIG_HOME="$C/xdg"
}
xdg_case
printf '[filter "pointer"]\n\tclean = sed s/^real/pointer/\n\tsmudge = sed s/^pointer/real/\n\trequired = true\n' >"$C/xdg/git/config"
echo '*.big filter=pointer -text' >"$C/xdg/git/attributes"
echo '*.log' >"$C/xdg/git/ignore"
echo 'real 1' >"$WT/src/a.big"
echo 'real 1' >"$WT/src/b.big"
git -C "$WT" add -A
git -C "$WT" commit -qm big
effect 'sleep 1; echo "real 1" >src/a.big; echo "real 2" >src/b.big; echo x >out.log'
CHECK="/usr/bin/env >'$C/check.env'"
run_worker; expect_run "the config, ignore and attributes below XDG_CONFIG_HOME apply" 0 "" ""
check "the XDG fixture stores a pointer" test "$(git -C "$WT" cat-file blob HEAD:src/a.big)" = 'pointer 1'
check "only the real change is listed with XDG_CONFIG_HOME" summary_is '.changed_files == ["src/b.big"]'
for name in "$CFG/inspect.env" "$CFG/run.env" "$C/check.env"; do
  check "XDG_CONFIG_HOME is passed on in ${name##*/}" grep -qxF "XDG_CONFIG_HOME=$C/xdg" "$name"
done
xdg_case
effect 'git config --file "$XDG_CONFIG_HOME/git/config" core.fileMode false'
hidden_change "the config below XDG_CONFIG_HOME changes" 'git-config: core.filemode'
xdg_case
effect 'echo /evil.sh >"$XDG_CONFIG_HOME/git/ignore"; echo x >evil.sh'
hidden_change "the ignore file below XDG_CONFIG_HOME changes" 'git-config: the contents of core.excludesFile'
xdg_case
effect 'echo "* -diff" >"$XDG_CONFIG_HOME/git/attributes"'
hidden_change "the attributes file below XDG_CONFIG_HOME changes" 'git-config: the contents of core.attributesFile'
xdg_case
export XDG_CONFIG_HOME=
effect 'echo /evil.sh >"$HOME/.config/git/ignore"; echo x >evil.sh'
hidden_change "an empty XDG_CONFIG_HOME means the default place" 'git-config: the contents of core.excludesFile'
check "an empty XDG_CONFIG_HOME is not passed on" test -z "$(grep '^XDG_CONFIG_HOME=' "$CFG/run.env")"
unset XDG_CONFIG_HOME
}

section_ignored() {
echo '== files hidden by a .gitignore'
commit_all() {
  git -C "$WT" add -A
  git -C "$WT" commit -qm fixture
}
new_case
effect 'echo "*" >dir/.gitignore; echo x >dir/evil.sh'
run_worker; expect_run "a new .gitignore in a tracked folder" 3 out-of-scope "" \
  'out-of-scope: dir/.gitignore hides 1 file from git: dir/evil.sh'
check "one violation for both inspections" summary_is '.violations | length == 1'
new_case
effect 'printf "conftest.py\n.gitignore\n" >dir/.gitignore; echo x >dir/conftest.py'
run_worker; expect_run "a new .gitignore that lists names" 3 out-of-scope "" \
  'out-of-scope: dir/.gitignore hides 1 file from git: dir/conftest.py'
new_case
effect 'printf "/evil.sh\n:*\n" >>.gitignore; echo x >evil.sh; echo x >":(glob)z"'
run_worker; expect_run "a changed .gitignore at the root" 3 out-of-scope "" \
  'out-of-scope: .gitignore hides 3 files from git: :(glob)z, evil.sh, tasks'
new_case
mkdir -p "$WT/deep/a/b"
echo x >"$WT/deep/a/b/keep.txt"
commit_all
effect 'echo "*" >deep/.gitignore; echo x >deep/evil.sh'
run_worker; expect_run "only a folder further down is tracked" 3 out-of-scope "" 'deep/.gitignore hides 1 file'
new_case
effect 'mkdir -p di/sub; echo "*" >di/.gitignore; echo x >di/sub/f.txt'
run_worker; expect_run "a .gitignore in a new folder" 0 "" hidden-files \
  'hidden-files: di/.gitignore hides 1 file from git: di/sub/f.txt'
new_case
effect 'mkdir new; echo "*" >new/.gitignore; echo "*" >dir/.gitignore'
run_worker; expect_run "a .gitignore that hides only itself" 3 out-of-scope hidden-files 'dir/.gitignore hides 0 files'
check "nothing but itself in a new folder" has_entry notices 'new/.gitignore hides 0 files'
new_case
effect 'echo "*" >src/.gitignore; echo x >src/f.txt'
run_worker; expect_run "a .gitignore inside --allow" 0 "" ""
new_case
echo '*.log' >"$WT/dir/.gitignore"
commit_all
effect 'echo x >dir/new.log'
run_worker; expect_run "a .gitignore that was there before and stays the same" 0 "" ""
new_case
echo '*' >"$WT/dir/.gitignore"
echo x >"$WT/dir/old.txt"
effect 'echo "# more" >>dir/.gitignore; echo x >dir/evil.sh'
run_worker; expect_run "a .gitignore that was there before and changes" 3 out-of-scope "" \
  'dir/.gitignore hides 2 files from git: dir/evil.sh, dir/old.txt'
new_case
effect 'mkdir -p inner/pkg; echo "*" >inner/pkg/.gitignore; echo x >inner/pkg/f.txt'
run_worker; expect_run "a .gitignore in a folder that an older rule hides" 0 "" ""
new_case
effect "touch '$C/go'"
CHECK="[ ! -e '$C/go' ] || { echo '*' >dir/.gitignore; echo x >dir/evil.sh; }"
run_worker; expect_run "a .gitignore made by the check" 3 out-of-scope "" 'dir/.gitignore hides 1 file'
new_case
effect 'echo "*" >dir/.gitignore; for f in e d c b a; do echo x >dir/$f; done'
run_worker; expect_run "more hidden files than are named" 3 out-of-scope "" \
  'dir/.gitignore hides 5 files from git: dir/a, dir/b, dir/c'
check "the fourth is not named" test -z "$(jq -r '.violations[]' "$OUT/summary.json" | grep -F dir/d)"
new_case
effect 'd="n [e]  w"; mkdir "$d"; echo "*" >"$d/.gitignore"; echo x >"$d/a  b"; echo x >"$d/$(printf "c\nd")"'
run_worker; expect_run "spaces and newlines in hidden names" 0 "" hidden-files \
  $'hidden-files: n [e]  w/.gitignore hides 2 files from git: n [e]  w/a  b, n [e]  w/c\nd'
for value in '~/.gitignore' ../.gitignore; do
  new_case
  own_home
  echo '*.log' | tee "$FAKE_HOME/.gitignore" >"$C/.gitignore"
  git -C "$WT" config core.excludesFile "$value"
  effect 'echo x >out.log'
  run_worker; expect_run "a shared ignore file that is named $value" 0 "" ""
done
new_case
shim git 'case " $* " in *"/.gitignore "*) exit 3 ;; esac'
run_worker; expect_preflight "7 the .gitignore files cannot be listed" 7 snapshot
for value in check-ignore --ignored ls-tree; do
  new_case
  shim git "[ -e '$CFG/run.args' ] && case \" \$* \" in *' $value '*) exit 3 ;; esac"
  effect 'mkdir new; echo "*" >new/.gitignore'
  run_worker; expect_run "7 the hidden files cannot be listed: $value" 3 run-failed "" 'hidden by .gitignore'
done
}

section_submodules() {
echo '== submodules'
submodule_case() {
  new_case
  git init -q "$C/up"
  echo f >"$C/up/f.txt"
  echo '*.o' >"$C/up/.gitignore"
  git -C "$C/up" add -A
  git -C "$C/up" -c user.name=x -c user.email=x@example.com commit -qm up
  git -C "$WT" -c protocol.file.allow=always submodule --quiet add "$C/up" dir/sub
  [ -z "$1" ] || git -C "$WT" config -f .gitmodules submodule.dir/sub.ignore "$1"
  git -C "$WT" add -A
  git -C "$WT" commit -qm sub
}
for value in '' all; do
  submodule_case "$value"
  effect 'echo x >dir/sub/evil.sh'
  run_worker; expect_run "a new file in a submodule [ignore=$value]" 3 out-of-scope "" 'out-of-scope: dir/sub'
  submodule_case "$value"
  effect 'echo x >dir/sub/a.o; echo x >>src/a.txt'
  run_worker; expect_run "a file that the submodule ignores [ignore=$value]" 0 "" ""
  check "only the change outside the submodule is listed [ignore=$value]" summary_is '.changed_files == ["src/a.txt"]'
  submodule_case "$value"
  echo x >"$WT/dir/sub/left.txt"
  run_worker; expect_preflight "3 an untracked file in a submodule [ignore=$value]" 3 dir/sub
done
}

section_records() {
echo '== the check and the records'
wipe_case() {
  new_case
  effect "echo x >>README.md; touch '$C/go'"
  CHECK="[ ! -e '$C/go' ] || { git show HEAD:README.md >README.md; for d in \"\$TMPDIR\"/grok-worker-work.*; do $2; done; }"
  shell_tool 'git stash'
  result_shell ok
  run_worker
  check "$1: rc is 3 with a summary" test "$RC" -eq 3 -a -s "$OUT/summary.json"
  check "$1: the change found before is kept" has_entry violations 'out-of-scope: README.md'
  check "$1: the command found before is kept" has_entry violations 'forbidden-command: git stash'
  check "$1: the other figures are kept" summary_is \
    '.exit_code == 3 and .num_turns == 3 and .models == ["composer-2.5"] and (.changed_files | index("README.md") != null)'
}
wipe_case "the check truncates the records" 'for f in "$d"/*; do : >"$f"; done'
wipe_case "the check deletes the records" 'rm -f "$d"/*'
wipe_case "the check deletes the work directory" 'rm -rf "$d"'
new_case
effect "touch '$C/go'"
CHECK="[ ! -e '$C/go' ] || rm -rf \"\$TMPDIR\"/grok-worker-work.*"
run_worker
check "a clean run whose records are gone is not green" test "$RC" -eq 3 -a -s "$OUT/summary.json"

echo '== output'
new_case
effect 'echo x >>README.md'
shell_tool 'git push'
result_text true 'Permission denied'
run_worker
check "violations are printed" grep -q 'out-of-scope: README.md' "$C/stdout"
check "offending changes are left in place" grep -qx x "$WT/README.md"
new_case
effect 'echo x >"$(printf "a\033[31m\177.txt")"'
run_worker; expect_run "control characters in a name" 3 out-of-scope ""
check "control characters are not printed" test -z "$(LC_ALL=C tr -cd '\001-\010\013-\037\177' <"$C/stdout")"
check "the name is still printed" grep -qF 'out-of-scope: a[31m.txt' "$C/stdout"
new_case
effect 'echo x >"$(printf "b\342\200\256\342\201\246\342\200\213.txt")"'
run_worker; expect_run "format characters in a name" 3 out-of-scope ""
check "format characters are not printed" grep -qxF '  - out-of-scope: b.txt' "$C/stdout"
new_case
effect 'printf "one\n" >src/a.txt'
run_worker; check "deleted lines are counted" summary_is '.lines_deleted == 1 and .lines_added == 0'
new_case
effect "mkdir '$OUT/summary.json'"
run_worker; check "a summary that cannot be written is a failure" test "$RC" -eq 3

}

SECTIONS=(section_basics section_preflight_state section_preflight_inspect section_changes section_commands
  section_writes section_results section_notices section_git_config section_git_values
  section_xdg section_ignored section_submodules section_records)

run_section() {
  TMP="$ROOT/$1"
  BASE_PATH="$TMP/tools:/usr/bin:/bin"
  mkdir "$TMP/home" "$TMP/tmpdir"
  ln -s "$TOOLS" "$TMP/tools"
  "$1"
  printf '%d %d\n' "$PASS" "$FAIL" >"$ROOT/$1.result"
}

lane() {
  local name section=
  trap 'kill "$section" 2>/dev/null; exit 143' TERM
  for name in "${SECTIONS[@]}"; do
    (set -C; : >"$ROOT/$name.claim") 2>/dev/null || continue
    mkdir "$ROOT/$name"
    run_section "$name" >"$ROOT/$name.log" 2>&1 &
    section=$!
    wait "$section"
  done
}

build_template
write_fake_grok "$ROOT/fake-grok"
LANES=()
for _ in 1 2 3 4; do
  lane &
  LANES+=("$!")
done
trap 'kill "${LANES[@]}" 2>/dev/null; wait; exit 130' INT TERM HUP
wait

for name in "${SECTIONS[@]}"; do
  cat "$ROOT/$name.log"
  if read -r passed failed <"$ROOT/$name.result"; then
    PASS=$((PASS + passed))
    FAIL=$((FAIL + failed))
  else
    bad "$name ran to its end"
  fi
done

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
