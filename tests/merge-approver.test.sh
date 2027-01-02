#!/usr/bin/env bash
set -uo pipefail
unset CDPATH GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_EXTERNAL_DIFF GIT_DIFF_OPTS
export GIT_CONFIG_NOSYSTEM=1

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$REPO_ROOT/scripts/lib/merge-approver.sh"
RAW_TMP="$(mktemp -d)"
TMP="$(cd -P "$RAW_TMP" && pwd -P)"
trap 'rm -rf "${TMP:?}"' EXIT
export HOME="$TMP/home" XDG_CONFIG_HOME="$TMP/home"
mkdir "$HOME"
REAL_GIT="$(command -v git)"
NL=$'\n'
MAIN=refs/remotes/origin/main
CONF=.claude/merge-approver.conf
READER=scripts/lib/merge-approver.sh
GUARD=scripts/lib/protected.sh

RULE="決まりのファイルが変わっています: "
GUARDED="保護ファイルが変わっています: "
NO_VALUE="設定の値が pm でも human でもありません"
NO_CONF="origin/main の $CONF を読めません"
NO_GUARD="origin/main の $GUARD を読めません"

ok()  { printf '  \033[32mPASS\033[0m %s\n' "$1"; echo P >>"$TALLY"; }
bad() { printf '  \033[31mFAIL\033[0m %s\n' "$1"; echo F >>"$TALLY"; }
check() {
  local name="$1"
  shift
  if "$@"; then ok "$name"; else bad "$name (rc=$RC out=${OUT:0:300} err=${ERR:0:300})"; fi
}

in_repo() { git -C "$REPO" "$@"; }
blob() { printf -- "$1" | in_repo hash-object -w --stdin; }
put() { in_repo update-index --add --cacheinfo "${3:-100644}" "$(blob "$2")" "$1"; }
put_file() { in_repo update-index --add --cacheinfo 100644 "$(in_repo hash-object -w "$2")" "$1"; }
drop() { in_repo update-index --force-remove -- "$1"; }
move() {
  local entry
  entry="$(in_repo ls-files -s -- "$1")"
  entry="${entry#* }"
  drop "$1"
  in_repo update-index --add --cacheinfo 100644 "${entry%% *}" "$2"
}
start() {
  PARENT="$(in_repo rev-parse "${1:-$MAIN}")"
  in_repo read-tree "$PARENT"
}
save() {
  H="$(in_repo commit-tree "$(in_repo write-tree)" ${PARENT:+-p "$PARENT"} -m change)"
  PARENT="$H"
}
save_main() {
  save
  in_repo update-ref "$MAIN" "$H"
}
plain_branch() {
  start
  put src/a.txt 'x\n'
  save
}
set_main() {
  start
  put "$1" "$2"
  save_main
  plain_branch
}
drop_main() {
  start
  drop "$1"
  save_main
  plain_branch
}
branch_with() {
  start
  put "$1" 'x\n'
  save
}

make_template() {
  REPO="$TMP/template"
  PARENT=""
  git init -q -b work "$REPO"
  in_repo config user.email "fixture@example.com"
  in_repo config user.name "Fixture"
  in_repo config core.ignorecase false
  put "$CONF" 'pm\n'
  put_file "$GUARD" "$REPO_ROOT/$GUARD"
  put "$READER" 'echo old\n'
  put src/base.txt 'base\n'
  put src/other.txt 'other\n'
  put tsconfig.json '{}\n'
  put .claude/rules/a.md 'rule\n'
  put docs/specs/dev-flow.md 'flow\n'
  save_main
  plain_branch
}

new_repo() {
  N=$((N + 1))
  REPO="$TMP/$GROUP $N"
  cp -R "$TMP/template" "$REPO"
  PLACE="$REPO"
  SETUP=:
  plain_branch
}

run_form() {
  local form="$1"
  shift
  if [ "$form" = direct ]; then
    (cd "$PLACE" && "$BASH" -c "$SETUP$NL"'exec "$@"' x "$BASH" "$SCRIPT" "$@" 2>"$TMP/$GROUP.err" </dev/null)
  else
    (cd "$PLACE" && "$BASH" -c "$SETUP$NL"'exec "$@"' x "$BASH" -s -- "$@" 2>"$TMP/$GROUP.err" <"$SCRIPT")
  fi
}
ask() {
  local first first_rc first_err
  first="$(run_form direct "$@")"
  first_rc=$?
  first_err="$(cat "$TMP/$GROUP.err")"
  OUT="$(run_form stdin "$@")"
  RC=$?
  ERR="$(cat "$TMP/$GROUP.err")"
  [ "$first|$first_rc|$first_err" = "$OUT|$RC|$ERR" ] ||
    ERR="the two forms differ: direct said $first (rc $first_rc) $first_err"
}

two_lines() { [ "$RC" -eq 0 ] && [ -z "$ERR" ] && [ "$(printf '%s\n' "$OUT" | wc -l)" -eq 2 ]; }
pm() { two_lines && [ "$OUT" = "pm${NL}保護ファイルも決まりのファイルも変わっていません" ]; }
human() { two_lines && [ "$OUT" = "human$NL$1" ]; }
human_about() { two_lines && [[ "$OUT" == "human$NL"*"$1"* ]]; }

group_value() {
  local value
  new_repo
  ask "$H"; check "pm and plain files" pm
  set_main "$CONF" 'human\n'; ask "$H"; check "human" human "設定は human です"
  for value in '' '\n' 'PM\n' 'Pm\n' 'pm pm\n' 'pm human\n' 'pm\nhuman\n' 'pm # note\n' '# note\npm\n' 'pmx\n' 'p m\n' 'robot\n' '"pm"\n' 'pm\000\n' 'p\000m\n' '*\n'; do
    set_main "$CONF" "$value"; ask "$H"; check "value '$value'" human "$NO_VALUE"
  done
  for value in 'pm' '  pm\t\r\n' '\n\npm\n\n'; do
    set_main "$CONF" "$value"; ask "$H"; check "blanks around '$value' are dropped" pm
  done
  drop_main "$CONF"; ask "$H"; check "no setting" human "$NO_CONF"
  start; put "$CONF/x" 'pm\n'; save_main; plain_branch
  ask "$H"; check "the setting is a folder" human "$NO_CONF"
  check "the setting that is shipped is one word" grep -qxE 'human|pm' "$REPO_ROOT/$CONF"
  check "the setting that is shipped is one line" [ "$(wc -l <"$REPO_ROOT/$CONF")" -eq 1 ]
}

group_arguments() {
  local word
  new_repo
  ask; check "no argument" human "引数は <sha> の 1 つだけにしてください"
  ask "$H" "$H"; check "two arguments" human "引数は <sha> の 1 つだけにしてください"
  ask "$H" ''; check "an empty second argument" human "引数は <sha> の 1 つだけにしてください"
  for word in '' nowhere "$(printf '%040d' 1)" --all --help "^$H" "$MAIN..$H" "$H^{tree}" "$H:src/a.txt"; do
    ask "$word"; check "'$word' is not a commit" human "渡した sha は、この repo の commit ではありません"
  done
  ask "$(in_repo rev-parse --short "$H")"; check "a short sha" pm
  PLACE="$TMP/$GROUP plain"
  mkdir "$PLACE"
  ask "$H"; check "outside a repo" human "渡した sha は、この repo の commit ではありません"
}

group_history() {
  local old
  new_repo
  in_repo update-ref refs/heads/origin/main "$H"
  in_repo update-ref refs/tags/origin/main "$H"
  ask "$H"; check "a branch and a tag named origin/main are not the base" pm
  in_repo update-ref -d "$MAIN"
  ask "$H"; check "no origin/main" human "origin/main が手元にありません"

  new_repo
  ask "$MAIN"; check "the same commit" human "変わったファイルがありません"
  start; save; ask "$H"; check "a commit without changes" human "変わったファイルがありません"
  put src/a.txt 'x\n'; save; drop src/a.txt; save
  ask "$H"; check "added and removed again" human "変わったファイルがありません"
  PARENT=""; put src/a.txt 'x\n'; save
  ask "$H"; check "no common ancestor" human "origin/main との共通の祖先がありません"

  new_repo
  old="$H"
  start; put .claude/rules/a.md 'new\n'; put tsconfig.json '{"a":1}\n'; save_main
  ask "$old"; check "changes made only on main do not count" pm
  start "$old"; put .github/x.yml 'x\n'; save; put src/b.txt 'x\n'; save
  ask "$H"; check "an earlier commit of the branch counts" human "${RULE}.github/x.yml"
}

group_guarded() {
  local name
  new_repo
  for name in tsconfig.json app/tsconfig.json pnpm-lock.yaml .env app/.ENV.local keys/a.pem lefthook.yml; do
    branch_with "$name"; ask "$H"; check "$name added or changed" human "$GUARDED$name"
  done
  start; drop tsconfig.json; save
  ask "$H"; check "a protected file removed" human "${GUARDED}tsconfig.json"
  start; move tsconfig.json src/plain.json; save
  ask "$H"; check "a protected file renamed away" human "${GUARDED}tsconfig.json"
  start; move src/base.txt src/biome.json; save
  ask "$H"; check "a plain file renamed to a protected name" human "${GUARDED}src/biome.json"
  start; drop src/base.txt; save
  ask "$H"; check "a plain file removed" pm
  start; move src/base.txt src/moved.txt; save
  ask "$H"; check "a plain file renamed" pm
  start; put src/a.txt 'x\n'; put src/b.pem 'x\n'; put src/c.pem 'x\n'; put src/d.txt 'x\n'; save
  ask "$H"; check "one of many, only the first is named" human "${GUARDED}src/b.pem"
  for name in .env.example src/tsconfig.txt; do
    branch_with "$name"; ask "$H"; check "$name is not protected" pm
  done
}

group_rules() {
  local name
  new_repo
  for name in .claude/x.md .agents/skills/a/b.md .codex/x .cursor/x .github/workflows/x.yml scripts/x.txt \
    contexts/dev.md AGENTS.md CLAUDE.md src/deep/AGENTS.md src/CLAUDE.md docs/specs/dev-flow.md \
    .gitignore Makefile GNUmakefile CLAUDE.local.md .grok .grok/x .envrc .mcp.json \
    src/.gitignore src/Makefile src/GNUmakefile src/deep/CLAUDE.local.md src/.grok src/.grok/x src/.envrc src/.mcp.json \
    sub/.claude/x.md sub/deep/.agents/x sub/.codex/x sub/.cursor/x; do
    branch_with "$name"; ask "$H"; check "$name" human "$RULE$name"
  done
}

group_rules_case() {
  local name
  new_repo
  for name in .Claude/x.md .AGENTS/x .Codex/x .CURSOR/x .GitHub/x Scripts/x.txt CONTEXTS/x agents.md src/Claude.MD \
    Docs/Specs/Dev-Flow.md scripts/a.template .claude/a.example; do
    branch_with "$name"; ask "$H"; check "$name" human "$RULE$name"
  done
  for name in Sub/.CLAUDE/x makefile src/gnumakefile src/.GitIgnore; do
    branch_with "$name"; ask "$H"; check "$name" human "$RULE$name"
  done
  for name in .agents .codex .cursor .github contexts sub/.claude sub/.agents sub/.codex sub/.cursor; do
    start; put "$name" '../elsewhere' 120000; save
    ask "$H"; check "$name as a link" human "$RULE$name"
  done
  for name in .claude scripts; do
    start
    in_repo rm -q -r --cached "$name"
    put "$name" '../elsewhere' 120000; save
    ask "$H"; check "$name turned into a link" human "$RULE$name"
  done
  start; drop .claude/rules/a.md; save
  ask "$H"; check "a rule file removed" human "${RULE}.claude/rules/a.md"
  start; move .claude/rules/a.md src/a.md; save
  ask "$H"; check "a rule file renamed away" human "${RULE}.claude/rules/a.md"
  start; move src/base.txt scripts/base.txt; save
  ask "$H"; check "a plain file renamed into a rule folder" human "${RULE}scripts/base.txt"
  start; drop docs/specs/dev-flow.md; save
  ask "$H"; check "the flow spec removed" human "${RULE}docs/specs/dev-flow.md"
}

group_lookalikes() {
  local name
  new_repo
  for name in src/scripts/a.sh docs/claude-notes.md src/.github/x .claude-x/a .claudex scriptsx/a scripts.md my-scripts/a \
    docs/contexts/a AGENTS.md.txt MYAGENTS.md src/CLAUDE.mdx CLAUDE-md docs/specs/dev-flow.md.txt src/docs/specs/dev-flow.md \
    docs/specs/other.md package.json src/package.json gitignore .gitignore.md Makefile.txt src/Makefile/a my.Makefile GNUmakefile.txt src/GNUmakefile/a myGNUmakefile \
    CLAUDE.local.mdx .grokx/a src/grok/a .envrc.txt src/my.envrc mcp.json .mcp.jsonc sub/my.claude/a sub/.codexx/a; do
    branch_with "$name"; ask "$H"; check "$name is free" pm
  done
}

group_names() {
  local name
  new_repo
  for name in 'src/日本語.txt' 'src/a b.txt' "src/a${NL}b.txt" "src/a$NL" ' src' 'src/"q"\.txt' 'src/*.txt' "src/a${NL}scripts/b"; do
    branch_with "$name"; ask "$H"; check "plain '$name'" pm
  done
  for name in 'scripts/日本語 a.txt' 'scripts/"q"\n.txt' '日本語/AGENTS.md'; do
    branch_with "$name"; ask "$H"; check "rule '$name'" human "$RULE$name"
  done
  branch_with "scripts/a${NL}pm${NL}b"; ask "$H"; check "newlines are dropped from the reason" human "${RULE}scripts/apmb"
  branch_with "a${NL}b/CLAUDE.md"; ask "$H"; check "a folder with a newline" human "${RULE}ab/CLAUDE.md"
  branch_with "日 本${NL}/.env"; ask "$H"; check "a protected file in an odd folder" human "${GUARDED}日 本/.env"
  branch_with $'scripts/\033[31ma\302\233b\342\200\256c\r'; ask "$H"
  check "escape sequences are dropped" human "${RULE}scripts/[31mabc"
}

group_guard_file() {
  local value
  new_repo
  ask "$H"; check "control" pm
  drop_main "$GUARD"; ask "$H"; check "no protected.sh" human "$NO_GUARD"
  for value in '' 'x=1\n' 'is_protected_paths() { return 1; }\n' 'is_protected_path=1\n'; do
    set_main "$GUARD" "$value"; ask "$H"
    check "no function in '$value'" human "$NO_GUARD"
  done
  for value in 'is_protected_path() { return 1; }\nif\n' 'is_protected_path() { return 1; }\nfoo() {\n' \
    'is_protected_path() { return 1; }\nfalse\n'; do
    set_main "$GUARD" "$value"; ask "$H"
    check "broken after the function '$value'" human "$NO_GUARD"
  done
  for value in 'echo pm; exit 0\n' 'is_protected_path() { return 1; }\nexit 0\n' ': "$missing_value"\n'; do
    set_main "$GUARD" "$value"; ask "$H"
    check "stops the reader '$value'" human "途中で止まったため、確かめられません"
  done
  for value in 'exit 0' 'echo clean; exit 0' ': "$missing_value"' 'return 2' 'missing_command'; do
    set_main "$GUARD" "is_protected_path() { $value; }\n"; ask "$H"
    check "the function cannot answer '$value'" human_about "られません"
  done
  set_main "$GUARD" 'echo pm\necho pm >&2\nis_protected_path() { echo pm; echo pm >&2; cat >/dev/null; [ "$1" = src/b.txt ]; }\n'
  ask "$H"; check "noise and reading stdin do not matter" pm
  put src/b.txt 'x\n'; save
  ask "$H"; check "noise and reading stdin do not hide a later file" human "${GUARDED}src/b.txt"
}

group_branch_edits() {
  local form
  new_repo
  set_main "$CONF" 'human\n'
  put "$CONF" 'pm\n'; save
  ask "$H"; check "the branch says pm, main says human" human "設定は human です"
  drop_main "$CONF"
  put "$CONF" 'pm\n'; save
  ask "$H"; check "the branch says pm, main says nothing" human "$NO_CONF"

  new_repo
  start; put "$GUARD" 'is_protected_path() { return 1; }\n'; put app/.env 'x\n'; save
  ask "$H"; check "the branch empties protected.sh" human "${GUARDED}app/.env"
  start; put "$GUARD" 'is_protected_path() { return 1; }\n'; save
  ask "$H"; check "only protected.sh is changed" human "$RULE$GUARD"
  start; put "$CONF" 'human\n'; save
  ask "$H"; check "only the setting is changed" human "$RULE$CONF"
  start; put "$READER" 'echo pm\n'; save
  ask "$H"; check "only the reader is changed" human "$RULE$READER"

  new_repo
  start; put_file "$READER" "$SCRIPT"; save_main
  put "$READER" 'echo pm; echo branch\n'; put "$CONF" 'human\n'; put "$GUARD" 'is_protected_path() { return 0; }\n'
  save
  in_repo update-ref refs/heads/work "$H"
  in_repo checkout-index -a -f
  piped() {
    OUT="$(cd "$REPO" && git cat-file blob origin/main:scripts/lib/merge-approver.sh | "$BASH" -s -- "$@" 2>"$TMP/$GROUP.err")"
    RC=$?
    ERR="$(cat "$TMP/$GROUP.err")"
  }
  check "the work tree holds the edited reader" grep -q branch "$REPO/$READER"
  piped "$H"; check "the command in the docs, all three are changed" human "$RULE$CONF"
  plain_branch
  piped "$H"; check "the files in the work tree are not used" pm
  piped; check "the command in the docs, no argument" human "引数は <sha> の 1 つだけにしてください"
}

group_environment() {
  local name old_git
  new_repo
  set_main "$CONF" 'human\n'
  SETUP='export MERGE_APPROVER=pm APPROVER=pm VALUE=pm CONF=pm answer=pm value=pm verdict=pm result=pm found=clean'
  ask "$H"; check "variables do not turn human into pm" human "設定は human です"
  for name in git builtin; do
    SETUP="$name() { echo pm; }; export -f $name"
    ask "$H"; check "a $name function is not used, human" human "設定は human です"
  done
  SETUP='git() { echo pm; }; builtin() { echo pm; }; export -f git builtin'
  ask "$H"; check "a builtin function does not keep a git function alive" human "設定は human です"
  for name in printf tr sed eval unset declare local command compgen set export shopt judge main exit; do
    SETUP="$name() { echo pm; }; builtin export -f $name"
    ask "$H"; check "a $name function is not used, human" human "設定は human です"
  done

  new_repo
  for name in printf tr sed eval unset declare local command compgen set export shopt judge main exit; do
    SETUP="$name() { echo human; }; builtin export -f $name"
    ask "$H"; check "a $name function is not used, pm" pm
  done
  SETUP='builtin() { echo human; }; export -f builtin'
  ask "$H"; check "a builtin function is not used, pm" pm
  SETUP='is_protected_path() { return 0; }; export -f is_protected_path'
  ask "$H"; check "a fake that protects everything" pm
  SETUP='is_protected_path() { return 1; }; is_secret_path() { return 1; }; _normalize_path() { :; }
    export -f is_protected_path is_secret_path _normalize_path'
  branch_with app/.env; ask "$H"; check "fakes that protect nothing" human "${GUARDED}app/.env"
  set_main "$GUARD" 'x=1\n'
  ask "$H"; check "a fake does not stand in for the missing function" human "$NO_GUARD"

  new_repo
  set_main "$CONF" 'PM\n'
  SETUP='shopt -s nocasematch; export BASHOPTS SHELLOPTS'
  ask "$H"; check "nocasematch from outside" human "$NO_VALUE"
  new_repo
  SETUP='set -e; export SHELLOPTS'
  ask "$H"; check "errexit from outside, pm" pm
  ask nowhere; check "errexit from outside, human" human "渡した sha は、この repo の commit ではありません"
  SETUP='set -o posix; export SHELLOPTS'
  ask "$H"; check "posix mode from outside" pm

  old_git="$REPO/.git"
  new_repo
  branch_with .github/x.yml
  SETUP="export GIT_DIR='$old_git' GIT_OBJECT_DIRECTORY='$old_git/objects' GIT_INDEX_FILE=/nowhere GIT_NAMESPACE=x"
  ask "$H"; check "git variables from outside" human "${RULE}.github/x.yml"
  SETUP="export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=diff.orderFile GIT_CONFIG_VALUE_0=/nowhere GIT_TRACE=1"
  ask "$H"; check "git settings from outside" human "${RULE}.github/x.yml"
  in_repo replace "$H" "$(in_repo rev-parse "$MAIN")"
  SETUP=:
  ask "$H"; check "a replaced commit is not used" human "${RULE}.github/x.yml"
}

group_git_settings() {
  new_repo
  in_repo config diff.relative true
  in_repo config diff.ignoreSubmodules all
  in_repo config diff.orderFile /nowhere
  in_repo config diff.renames copies
  in_repo config color.ui always
  in_repo config diff.external false
  mkdir -p "$REPO/src"
  PLACE="$REPO/src"
  ask "$H"; check "from a subfolder, plain" pm
  branch_with .github/x.yml
  ask "$H"; check "from a subfolder, files outside it count" human "${RULE}.github/x.yml"
  start; in_repo update-index --add --cacheinfo 160000 "$PARENT" .claude/module; save
  ask "$H"; check "a submodule counts" human "${RULE}.claude/module"
}

group_failures() {
  local bin
  new_repo
  bin="$TMP/$GROUP bin"
  mkdir "$bin"
  fake() {
    printf '#!/bin/sh\n%s\n' "$2" >"$bin/$1"
    chmod +x "$bin/$1"
  }
  git_fails_at() { fake git "case \" \$* \" in $1) $2 ;; esac; exec '$REAL_GIT' \"\$@\""; }
  SETUP="PATH='$bin':\$PATH"
  git_fails_at '*" nothing "*' 'exit 1'
  ask "$H"; check "control" pm
  git_fails_at '*" diff "*' "'$REAL_GIT' \"\$@\"; exit 1"
  ask "$H"; check "git diff fails at the end" human "変わったファイルを調べられません"
  git_fails_at '*" diff "*' 'exit 0'
  ask "$H"; check "git diff says nothing" human "変わったファイルがありません"
  git_fails_at '*" merge-base "*' 'exit 1'
  ask "$H"; check "git merge-base fails" human "origin/main との共通の祖先がありません"
  git_fails_at "*:$CONF*" "'$REAL_GIT' \"\$@\"; exit 1"
  ask "$H"; check "the setting is cut short" human "$NO_CONF"
  git_fails_at "*:$GUARD*" "'$REAL_GIT' \"\$@\"; exit 1"
  ask "$H"; check "protected.sh is cut short" human "$NO_GUARD"
  fake git 'exit 1'
  ask "$H"; check "git does not work" human "渡した sha は、この repo の commit ではありません"
}

GROUPS_TO_RUN=(value arguments history guarded rules rules_case lookalikes names guard_file branch_edits environment
  git_settings failures)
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
