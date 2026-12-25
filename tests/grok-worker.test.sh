#!/usr/bin/env bash
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SOURCE_SCRIPT="$REPO_ROOT/scripts/grok-worker.sh"
SOURCE_LIB="$REPO_ROOT/scripts/lib/protected.sh"

PASS=0
FAIL=0
ok()  { printf '  \033[32mPASS\033[0m %s\n' "$1"; PASS=$((PASS + 1)); }
bad() { printf '  \033[31mFAIL\033[0m %s\n' "$1"; FAIL=$((FAIL + 1)); }
check() {
  local label="$1"
  shift
  if "$@"; then ok "$label"; else bad "$label"; fi
}

unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_PREFIX
export GIT_CONFIG_NOSYSTEM=1

TMP="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "$TMP"' EXIT

TOOLS="$TMP/tools"
mkdir -p "$TOOLS" "$TMP/home" "$TMP/tmpdir"
for tool in git jq perl; do
  ln -s "$(command -v "$tool")" "$TOOLS/$tool"
done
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
  TEMPLATE="$TMP/template"
  mkdir -p "$TEMPLATE/scripts/lib" "$TEMPLATE/src" "$TEMPLATE/dir"
  git -C "$TEMPLATE" init -b work -q
  git -C "$TEMPLATE" config user.email "fixture@example.com"
  git -C "$TEMPLATE" config user.name "Fixture"
  git -C "$TEMPLATE" config commit.gpgsign false
  printf '%s\n' /tasks .claude/settings.local.json CLAUDE.local.md .envrc /inner >"$TEMPLATE/.gitignore"
  cp "$SOURCE_SCRIPT" "$TEMPLATE/scripts/grok-worker.sh"
  cp "$SOURCE_LIB" "$TEMPLATE/scripts/lib/protected.sh"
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
  ALLOW=(src/)
  CHECK=true
  TIMEOUT=30
  EXTRA=()
  mkdir -p "$CFG"
  cp -R "$TEMPLATE" "$MAIN"
  printf 'do it\n' >"$BRIEF"
  git -C "$MAIN" worktree add -q -b feature "$WT"
  ln -s "$MAIN/tasks" "$WT/tasks"
  write_fake_grok "$BIN/grok"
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
        hook("pre_tool_use"; "*"; "suggest-compact.mjs"; "project"; $wt + "/.claude"),
        hook("pre_tool_use"; "Bash"; "git-guard.sh"; "project"; $wt + "/.claude"),
        hook("stop"; null; "stop-check.sh"; "project"; $wt + "/.claude")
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

run_worker() {
  [ -n "$RESULT" ] && printf '%s\n' "$RESULT" >>"$CFG/run.jsonl"
  local args=() a
  for a in ${ALLOW[@]+"${ALLOW[@]}"}; do args+=(--allow "$a"); done
  RC=0
  (
    cd "$C" || exit 99
    printf 'parent stdin\n' | PATH="$RUN_PATH" HOME="$TMP/home" TMPDIR="$TMP/tmpdir" \
      USER=fixture LOGNAME=fixture TERM=dumb LANG=C SHELL=/bin/bash \
      HOOK_PROFILE=minimal GROK_CLAUDE_HOOKS_ENABLED=0 GROK_CURSOR_HOOK_ENTRIES=1 \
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
  local label="$1" n="$2" reason="${3:-}" inspected=absent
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

build_template

new_case
found="$(PATH="$RUN_PATH"; hash -r; command -v grok)"
if [ "$found" != "$BIN/grok" ]; then
  echo "fake grok is not first on PATH (found: $found); refusing to run" >&2
  exit 1
fi
ok "fake grok is the only grok on PATH"

echo '== normal run'
effect 'printf "three\n" >>src/a.txt'
effect 'printf "x\ny\n" >"src/新しい ファイル.txt"'
effect 'printf "a\0b\n" >src/bin.dat'
printf 'touch "%s"\n' "$C/checked-\$(ls '$C' | grep -c '^checked-')" >"$C/check.sh"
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
  'Bash(git reset:*)' 'Bash(git clean:*)' 'Bash(git commit:*)' 'Bash(gh *)' >>"$C/expected.rules"
run_args_lines run | head -n "${#expected_head[@]}" >"$C/actual.head"
check "leading arguments match" cmp -s "$C/expected.args" "$C/actual.head"
deny_rules | sort >"$C/actual.rules"
sort -o "$C/expected.rules" "$C/expected.rules"
if diff "$C/expected.rules" "$C/actual.rules"; then ok "deny rules match"; else bad "deny rules match"; fi
rules="$(wc -l <"$C/expected.rules" | tr -d ' ')"
total="$(run_args_lines run | wc -l | tr -d ' ')"
check "nothing else is passed" test "$total" -eq $((${#expected_head[@]} + rules * 2))
check "inspect gets only --json" test "$(run_args_lines inspect | tr '\n' ' ')" = 'inspect --json '

for kind in inspect run; do
  grep -Ev '^(PWD|SHLVL|_|OLDPWD|__CF_USER_TEXT_ENCODING)=' "$CFG/$kind.env" | sort >"$C/$kind.env"
  printf '%s\n' "HOME=$TMP/home" "PATH=$RUN_PATH" USER=fixture LOGNAME=fixture TERM=dumb LANG=C \
    "TMPDIR=$TMP/tmpdir" SHELL=/bin/bash GROK_FOLDER_TRUST=0 GROK_DISABLE_AUTOUPDATER=1 \
    HOOK_PROFILE=standard | sort >"$C/expected.env"
  if diff "$C/expected.env" "$C/$kind.env"; then ok "$kind env is the allowlist"; else bad "$kind env is the allowlist"; fi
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
( cd "$C" && PATH="$RUN_PATH" HOME="$TMP/home" TMPDIR="$TMP/tmpdir" /bin/bash "$SCRIPT" --worktree main-wt --brief brief.md \
  --allow src/ --check true ) >"$C/stdout" 2>"$C/stderr"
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

for branch in main master; do
  new_case
  git -C "$WT" branch -m "$branch"
  run_worker; expect_preflight "2 branch $branch" 2 "$branch"
done
new_case
git -C "$WT" checkout -q --detach
run_worker; expect_preflight "2 detached head" 2 detached

new_case
printf 'x\n' >>"$WT/src/a.txt"
run_worker; expect_preflight "3 modified file" 3
new_case
git -C "$WT" config status.showUntrackedFiles no
mkdir "$WT/src/sub"
printf 'x\n' >"$WT/src/sub/new.txt"
run_worker; expect_preflight "3 untracked file" 3

new_case
for value in '' . ./src .. ../x src/../x src/.. a..b /etc/x / 'src/*' 'a?' 'a[b' 'a]' 'a{b' 'a}' src//a \
  tsconfig.json src/tsconfig.json .env src/.env.local .claude/settings.json .git .git/ .git/config \
  .claude/hooks .claude/hooks/ .claude/hooks/new.sh .codex/hooks/ .cursor/hooks/lib/ scripts/lib scripts/lib/ \
  scripts/lib/new.sh scripts/grok-worker.sh .Claude/Hooks/new.sh; do
  ALLOW=(src/ "$value")
  run_worker; expect_preflight "4 allow [$value]" 4
done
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
BRIEF="$C/none.md"; run_worker; expect_preflight "5 missing brief" 5 brief
BRIEF="$C"; run_worker; expect_preflight "5 brief is a directory" 5 brief
BRIEF="$C/brief.md"
OUT="$WT/out"; run_worker; expect_preflight "5 out inside the worktree" 5 out
check "refused out is not created" test ! -e "$WT/out"
ln -s "$WT/src" "$C/alias"
OUT="$C/alias/out"; run_worker; expect_preflight "5 out inside through a symlink" 5 out
OUT="$C/out"; mkdir "$OUT"; printf '{}' >"$OUT/run.jsonl"
run_worker; expect_preflight "5 out already holds a run" 5 out

new_case 'wt(1)'
run_worker; expect_preflight "6 special character in the worktree" 6
new_case
git -C "$MAIN" worktree add -q -b other "$C/other{1}"
run_worker; expect_preflight "6 special character in another worktree" 6
new_case
mkdir "$C/tasks,1"
ln -sfn "$C/tasks,1" "$WT/tasks"
run_worker; expect_preflight "6 special character in the real tasks path" 6

new_case
CHECK='exit 3'; run_worker; expect_preflight "7 red check" 7 3
new_case
CHECK='echo x >src/made.txt'; run_worker; expect_preflight "7 check leaves changes" 7 clean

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
inspect_case "no stop-check" 'del(.hooks[] | select(.target | contains("stop-check.sh")))'
for name in Write Edit Delete; do
  inspect_case "protect-config without $name" --arg n "$name" \
    '(.hooks[] | select(.target | contains("protect-config.sh")) | .matcher) |= (split("|") - [$n] | join("|"))'
done
inspect_case "git-guard without Bash" \
  '(.hooks[] | select(.target | contains("git-guard.sh")) | .matcher) = "BashOutput"'
inspect_case "protect-config on another event" \
  '(.hooks[] | select(.target | contains("protect-config.sh")) | .event) = "post_tool_use"'
inspect_case "git-guard on another event" \
  '(.hooks[] | select(.target | contains("git-guard.sh")) | .event) = "post_tool_use"'
inspect_case "stop-check on another event" \
  '(.hooks[] | select(.target | contains("stop-check.sh")) | .event) = "subagent_stop"'
inspect_case "hooks from the user" '(.hooks[] | .source.type) = "user"'
inspect_case "hooks from another project" '(.hooks[] | .source.path) = "/elsewhere/.claude"'
inspect_case "hooks not enabled" '(.hooks[] | .compatibilityStatus) = "unsupported"'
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
effect 'echo "{}" >dir/tsconfig.json'
ALLOW=(dir/)
run_worker; expect_run "2 protected file in scope" 3 protected "" 'protected: dir/tsconfig.json'
new_case
effect 'echo x >>scripts/grok-worker.sh; mkdir -p scripts/lib; echo x >scripts/lib/new.sh'
ALLOW=(scripts/)
run_worker; expect_run "2 guard place in scope" 3 protected "" 'protected: scripts/lib/new.sh'
check "2 the worker script itself" has_entry violations 'protected: scripts/grok-worker.sh'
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
run_worker
expect_run "4 forbidden commands" 3 forbidden-command ""
check "4 one violation per forbidden command" summary_is ".violations | length == ${#FORBIDDEN[@]}"
for cmd in "${FORBIDDEN[@]}"; do
  check "4 [$cmd]" jq -e --arg c "$cmd" \
    'any(.violations[]; . == "forbidden-command: " + ($c | gsub("\\s+"; " ")))' "$OUT/summary.json" >/dev/null
done
allowed_command 'git log --grep=stash' 'git status' 'git -C stash log' 'git -c push=1 diff' 'git diff stash.txt' \
  'cat push gh' 'git checkout-index -a' 'ls gh' 'echo high' 'legit push' 'git show reset' 'git add -A'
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
shell_tool 'git -C . push'
result_raw true 'tool call did not complete'
run_worker; expect_run "4 a call that did not complete is still a violation" 3 forbidden-command ""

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
echo 9 >"$CFG/run.rc"
run_worker; expect_run "7 grok fails" 3 run-failed "" 9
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

new_case
printf '%s\n' "/bin/bash -c 'echo \$\$ >\"$C/child.pid\"; exec sleep 60' &" 'sleep 60' >"$CFG/hang.sh"
printf '%s\n' "$RESULT" >>"$CFG/run.jsonl"
PATH="$RUN_PATH" HOME="$TMP/home" TMPDIR="$TMP/tmpdir" /bin/bash "$SCRIPT" --worktree "$WT" --brief "$BRIEF" \
  --allow src/ --check true --out "$OUT" >"$C/stdout" 2>"$C/stderr" </dev/null &
worker=$!
for _ in $(seq 1 100); do [ -s "$C/child.pid" ] && break; sleep 0.1; done
kill -TERM "$worker"
RC=0
wait "$worker" || RC=$?
expect_run "7 a stopped script still inspects and reports" 3 run-failed "" interrupted
check "7 a stopped script leaves no child" test -s "$C/child.pid" -a -z "$(ps -p "$(cat "$C/child.pid" 2>/dev/null || echo 1)" -o pid= 2>/dev/null)"

new_case
RESULT="$(printf '%s' "$RESULT" | jq -c '.modelUsage = {}')"
run_worker; expect_run "8 no model" 3 model ""
new_case
RESULT="$(printf '%s' "$RESULT" | jq -c '.modelUsage["composer-2.5-fast"] = {}')"
run_worker; expect_run "8 another model as well" 3 model "" composer-2.5-fast
check "8 models are listed" summary_is '.models | sort == ["composer-2.5","composer-2.5-fast"]'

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
CHECK="[ ! -e '$C/red' ]"
effect "touch '$C/red'"
run_worker; expect_run "10 check turns red" 3 check-red ""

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
run_worker; expect_run "core.hooksPath changed" 0 "" git-hooks-changed /elsewhere

echo '== output'
new_case
effect 'echo x >>README.md'
shell_tool 'git push'
result_text true 'Permission denied'
run_worker
check "violations are printed" grep -q 'out-of-scope: README.md' "$C/stdout"
check "offending changes are left in place" grep -qx x "$WT/README.md"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
