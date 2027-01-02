#!/usr/bin/env bash
set -uo pipefail
unset CDPATH ${!GIT_@}
export GIT_CONFIG_NOSYSTEM=1

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$REPO_ROOT/scripts/check-push.sh"
RAW_TMP="$(mktemp -d)"
TMP="$(cd -P "$RAW_TMP" && pwd -P)"
trap 'rm -rf "${TMP:?}"' EXIT
export HOME="$TMP/home" XDG_CONFIG_HOME="$TMP/home"
mkdir "$HOME"
REAL_GIT="$(command -v git)"
REAL_SLEEP="$(command -v sleep)"
REAL_MKTEMP="$(command -v mktemp)"
NL=$'\n'
NAME=Examplecorp
JA=例示商店
LIST=tasks/reference/private-names.txt

ok()  { printf '  \033[32mPASS\033[0m %s\n' "$1"; echo P >>"$TALLY"; }
bad() { printf '  \033[31mFAIL\033[0m %s\n' "$1"; echo F >>"$TALLY"; }
check() {
  local name="$1"
  shift
  if "$@"; then ok "$name"; else bad "$name (rc=$RC out=${OUT:0:400} err=${ERR:0:400})"; fi
}

rep() { printf "%$2s" '' | tr ' ' "$1"; }
fake_key() { echo "AKIA$(rep Q 16)"; }

short() { git -C "$REPO" rev-parse --short=12 "$1"; }
save() {
  git -C "$REPO" add -A
  git -C "$REPO" commit -q --allow-empty -m "${1:-change}"
  H="$(short HEAD)"
}
squash() {
  git -C "$REPO" reset -q --soft main
  save
}
put() {
  mkdir -p "$(dirname "$REPO/$1")"
  printf -- "$2" >"$REPO/$1"
}

make_template() {
  REPO="$TMP/template/main"
  mkdir -p "$REPO"
  git -C "$REPO" init -q -b main
  git -C "$REPO" config user.email "fixture@example.com"
  git -C "$REPO" config user.name "Fixture"
  echo /tasks >"$REPO/.gitignore"
  put src/base.txt 'one\ntwo\nthree\nfour\nfive\nsix\n'
  put src/old.txt "a\n$NAME\nb\nc\nd\ne\nf\ng\n"
  save base
  git init -q --bare -b main "$TMP/template/origin.git"
  git -C "$REPO" remote add origin ../origin.git
  git -C "$REPO" push -q origin main
  git -C "$REPO" checkout -q -b feature/x
  mkdir -p "$REPO/tasks/reference"
  printf '# names\n%s\n%s\n' "$NAME" "$JA" >"$REPO/$LIST"
}

new_repo() {
  N=$((N + 1))
  CASE="$TMP/$GROUP $N"
  cp -R "$TMP/template" "$CASE"
  REPO="$CASE/main"
  BIN="$CASE/bin"
  mkdir "$BIN"
  git -C "$REPO" remote set-url origin "$CASE/origin.git"
}
drop_list() { rm -f "${REPO:?}/${LIST:?}"; }

run_in() {
  local dir="$1"
  shift
  STALE=()
  if [ "${1:-}" = --unpushed ]; then
    STALE=("手元が古いと、push 先にもうある行も出ます。git fetch ${2:-} の後で、やり直してください")
  fi
  OUT="$(cd "$dir" && "$BASH" "$SCRIPT" "$@" 2>"$TMP/$GROUP.err" </dev/null)"
  RC=$?
  ERR="$(cat "$TMP/$GROUP.err")"
}
push_check() { run_in "$REPO" "$@"; }
pr() { push_check HEAD "$@"; }
unpushed() { push_check --unpushed "${1:-origin}" HEAD "${2:-feature/x}"; }

has_ok_line() { printf '%s\n%s\n' "$OUT" "$ERR" | grep -qx ok; }
quiet_about_words() {
  ! printf '%s\n%s\n' "$OUT" "$ERR" | LC_ALL=C grep -qiE "$NAME|$JA|(AKIA|ASIA)[A-Z0-9]{16}"
}
passes() { [ "$RC" -eq 0 ] && [ "$OUT" = ok ] && [ -z "$ERR" ]; }
passes_with_note() {
  [ "$RC" -eq 0 ] && [ -z "$ERR" ] &&
    [ "$OUT" = "note: 固有名の一覧が無いので、秘密だけを調べました ($REPO/$LIST)${NL}ok" ]
}
hits() {
  local want
  want="$(printf '%s\n' "$@" ${STALE[@]+"${STALE[@]}"} | LC_ALL=C sort)"
  [ "$RC" -eq 1 ] && [ -z "$ERR" ] && [ "$(printf '%s\n' "$OUT" | LC_ALL=C sort)" = "$want" ] &&
    ! has_ok_line && quiet_about_words
}
cannot() {
  local text
  [ "$RC" -eq 2 ] && [ -z "$OUT" ] && [[ "$ERR" == "check-push: "* ]] && ! has_ok_line && quiet_about_words || return 1
  for text in "$@"; do [[ "$ERR" == *"$text"* ]] || return 1; done
}
asks_human() { cannot "$REPO/$LIST" "人間に聞いて" "空の一覧を作らない" "#" "$@"; }

fake() {
  printf '#!/bin/sh\n%s\n' "$2" >"$BIN/$1"
  chmod +x "$BIN/$1"
}
unfake() { rm -f "${BIN:?}/${1:?}"; }
fake_git() { fake git "case \" \$* \" in $1 esac; exec '$REAL_GIT' \"\$@\""; }
remote_answers() { fake_git "*' --get-url '*) ;; *' ls-remote '*) $1 ;;"; }
empty_remote() {
  git init -q --bare "$CASE/$1.git"
  git -C "$REPO" remote add "$1" "$CASE/$1.git"
}

group_usage() {
  new_repo
  put a.txt 'x\n'; save
  push_check; check "no argument" cannot
  push_check HEAD x y; check "three arguments" cannot
  push_check --unpushed origin HEAD; check "--unpushed without the branch" cannot
  push_check --unpushed origin HEAD x y; check "--unpushed with one too many" cannot
  push_check --unpushed origin HEAD ''; check "--unpushed with an empty branch" cannot
  push_check --unpushed '' HEAD x; check "--unpushed with an empty remote" cannot
  push_check --help; check "unknown option" cannot
  push_check --all; check "--all is not a commit" cannot
  push_check HEAD --all; check "a branch beginning with -" cannot
  push_check --unpushed --all HEAD x; check "a remote beginning with -" cannot
  push_check --unpushed origin --all x; check "a commit beginning with -" cannot
  push_check nowhere; check "an unknown commit" cannot
  push_check "$NAME"; check "an unknown commit is not repeated" cannot
  push_check ''; check "an empty commit" cannot
  push_check '^HEAD'; check "a negated commit" cannot
  push_check 'main..HEAD'; check "a range is not a commit" cannot
  push_check 'HEAD^{tree}'; check "a tree is not a commit" cannot
  push_check "$(rep 0 40)"; check "the zero sha" cannot
  for word in '^HEAD' 'main..HEAD' 'HEAD^{tree}' "$(rep 0 40)"; do
    push_check --unpushed origin "$word" x; check "--unpushed with $word" cannot
  done
  for remote in 'or*' 'origi?' 'orig[i]n' 'orig\in'; do
    unpushed "$remote"; check "remote $remote has glob characters" cannot
  done
  pr; check "a plain commit passes" passes
  OUT="$(cd "$REPO" && env SECONDS=9999 "$BASH" "$SCRIPT" HEAD 2>"$TMP/$GROUP.err")"; RC=$?; ERR="$(cat "$TMP/$GROUP.err")"
  check "SECONDS from outside does not count" passes
  pr feature/x; check "the branch can be given" passes
  push_check "$(git -C "$REPO" rev-parse HEAD)"; check "a full sha works" passes
  mkdir "$CASE/plain"
  run_in "$CASE/plain" HEAD; check "outside a repo" cannot
  git -C "$REPO" tag origin/main HEAD
  pr; check "a tag named origin/main does not move the base" passes
  git -C "$REPO" update-ref -d refs/remotes/origin/main
  git -C "$REPO" tag -d origin/main >/dev/null
  pr; check "no origin/main" cannot "git fetch origin"
}

group_range() {
  new_repo
  local first base
  base="$(short main)"
  pr; check "an empty range cannot be checked" cannot
  unpushed; check "an empty unpushed range passes" passes
  unpushed origin "feature/$NAME"; check "an empty unpushed range still checks the branch" hits "private-name - branch"
  put a.txt "$NAME\n"; save; first="$H"
  git -C "$REPO" push -q origin feature/x
  put b.txt 'x\n'; save
  pr; check "the PR form looks at pushed commits too" hits "private-name $first a.txt:1"
  unpushed; check "the unpushed form skips pushed commits" passes
  unpushed elsewhere; check "an unregistered remote cannot be asked" cannot "push 先が分かりません"
  empty_remote elsewhere
  unpushed elsewhere
  check "a remote without refs means the whole history" hits "private-name $base src/old.txt:2" "private-name $first a.txt:1"
  git -C "$REPO" worktree add -q "$CASE/tree" -b feature/y
  run_in "$CASE/tree" HEAD; check "a worktree reads the list of the main checkout" hits "private-name $first a.txt:1"
}

group_stdin() {
  new_repo
  git -C "$REPO" checkout -q main
  mkdir "$REPO/scripts"
  cp "$SCRIPT" "$REPO/scripts/"
  save tool
  git -C "$REPO" push -q origin main
  git -C "$REPO" checkout -q feature/x
  git -C "$REPO" merge -q main
  piped() {
    OUT="$(cd "$REPO" && git cat-file blob origin/main:scripts/check-push.sh | "$BASH" -s -- "$@" 2>"$TMP/$GROUP.err")"
    RC=$?
    ERR="$(cat "$TMP/$GROUP.err")"
  }
  put a.txt 'x\n'; save
  piped HEAD; check "read from stdin, passes" passes
  put a.txt "x\n$NAME\n"; save
  piped HEAD; check "read from stdin, hits" hits "private-name $H a.txt:2"
  piped; check "read from stdin, usage" cannot
  drop_list
  git -C "$REPO" remote set-url origin https://github.com/o/r
  fake gh 'cat >"$0.in"; echo PRIVATE'
  remote_answers 'cat >"$0.in"; exit 0'
  PATH="$BIN:$PATH" piped --unpushed origin HEAD feature/x
  check "children do not eat the script" passes_with_note
  check "gh gets no input" [ -f "$BIN/gh.in" -a ! -s "$BIN/gh.in" ]
  check "git ls-remote gets no input" [ -f "$BIN/git.in" -a ! -s "$BIN/git.in" ]
}

group_list() {
  new_repo
  put a.txt "pre${NAME}post\n"; save
  write() { printf -- "$1" >"$REPO/$LIST"; }
  found() { hits "private-name $H a.txt:1"; }
  pr; check "a word inside a line" found
  write 'EXAMPLECORP\n'; pr; check "letter case is ignored" found
  write '  Examplecorp\t \r\n'; pr; check "blanks and CR are trimmed" found
  write 'Examplecorp'; pr; check "the last line needs no newline" found
  write '\357\273\277Examplecorp\n'; pr; check "a BOM is ignored" found
  write '\n\n# x\n\nExamplecorp\n'; pr; check "empty lines and comments are skipped" found
  put a.txt '#Examplecorp\n'; squash
  write '#Examplecorp\n'; pr; check "a comment is not a word" passes
  write '# none\n'; pr; check "only a comment passes" passes
  write ''; pr; check "a 0 byte list" cannot "$REPO/$LIST"
  write '\n \n\r\n'; pr; check "a list of empty lines" cannot "$REPO/$LIST"
  unpushed; check "a 0 word list stops the unpushed form too" cannot
  write 'E.*corp\n[a-z]\n^pre\n'; pr; check "regex characters are plain" passes
  put a.txt 'x a.b*[c]\\\\d$ y\n'; squash
  write 'A.B*[C]\\\\D$\n'; pr; check "plain match of regex characters" found
  put a.txt "これは${JA}です\n"; squash
  write "$JA\n"; pr; check "Japanese words" found
  write '例示書店\n'; pr; check "another Japanese word does not match" passes
  write 'Example corp\n'
  put a.txt 'Example corp\n'; squash
  pr; check "a blank inside a word is kept" found

  write 'x\n'; chmod 000 "$REPO/$LIST"
  if [ -r "$REPO/$LIST" ]; then echo "  skipped: root can read every file"; else pr; check "the list cannot be read" asks_human; fi
  drop_list; pr; check "no list" asks_human
  mkdir "$REPO/$LIST"; pr; check "the list is a folder" asks_human
}

group_lines() {
  new_repo
  local first
  put a.txt "x\ny\n$NAME and $NAME\n"; save; first="$H"
  git -C "$REPO" rm -q a.txt; save
  pr; check "added and removed again" hits "private-name $first a.txt:3"

  new_repo
  put src/old.txt 'a\nb\nc\nd\ne\nf\ng\n'; save
  pr; check "removing a public name passes" passes
  git -C "$REPO" rm -q src/old.txt; save
  pr; check "removing the file passes" passes
  git -C "$REPO" reset -q --hard main
  git -C "$REPO" rm -q src/old.txt; save
  pr; check "removing a file with a public name passes" passes

  new_repo
  put src/old.txt "a\n$NAME\nb\nc\nd\ne\nf\ng\nh\n"; save
  pr; check "an edit near a public name passes" passes
  put src/old.txt "a\n$NAME\nb\nc\nd\n$(fake_key) $JA\ne\nf\ng\nh\n$NAME"; save
  pr; check "line numbers of several hunks, both kinds on a line" \
    hits "secret $H src/old.txt:6" "private-name $H src/old.txt:6" "private-name $H src/old.txt:11"

  new_repo
  put 'dir/日本 語.txt' "-- a/x\n++ b/fake.txt\n@@ -1 +900 @@\ndiff --git a/q b/q\ncommit $(rep a 40)\n$NAME\n"; save; first="$H"
  pr; check "content that looks like a diff, a path with blanks" hits "private-name $H dir/日本 語.txt:6"
  put 'dir/日本 語.txt' "$JA\n"; save
  pr; check "removed lines that look like a header" \
    hits "private-name $first dir/日本 語.txt:6" "private-name $H dir/日本 語.txt:1"

  new_repo
  put src/old.txt 'x'; save
  put src/old.txt "$NAME"; save
  pr; check "replacing a line when neither side ends in a newline" hits "private-name $H src/old.txt:1"

  new_repo
  put 'q" b\s.txt' "$NAME\n"
  put "$(printf 'tab\there.txt')" "x\n$NAME\n"; save
  pr; check "quoted paths are restored, controls are dropped" \
    hits "private-name $H q\" b\\s.txt:1" "private-name $H tabhere.txt:2"

  new_repo
  put bin.dat "\\000\\001\\377\n\\000x${NAME}\\000\n"
  put hidden.txt "$JA\n"
  echo 'hidden.txt -diff' >"$REPO/.gitattributes"; save
  pr; check "binary and -diff files are read" hits "private-name $H bin.dat:2" "private-name $H hidden.txt:1"
}

group_merges() {
  new_repo
  local side
  git -C "$REPO" checkout -q main
  put src/base.txt "$NAME\none\ntwo\nthree\nfour\nfive\nsix\n"; put "$NAME.txt" "$NAME\n"; save
  git -C "$REPO" push -q origin main
  git -C "$REPO" checkout -q feature/x
  put src/base.txt 'one\ntwo\nthree\nfour\nfive\nsix\nseven\n'; save
  git -C "$REPO" merge -q --no-edit main
  pr; check "lines and files taken from main pass" passes
  git -C "$REPO" reset -q --hard HEAD~1
  git -C "$REPO" merge -q --no-commit main >/dev/null 2>&1
  put src/base.txt "$NAME\none\ntwo\nthree\nfour $JA\nfive\nsix\nseven\n"
  put "made $JA.txt" ''
  put new.dat "\\000\n\\000$NAME\n"; save
  pr; check "lines and files made in a merge" \
    hits "private-name $H src/base.txt:5" "private-name $H path" "private-name $H new.dat:2"

  new_repo
  git -C "$REPO" checkout -q -b side
  put "$NAME.txt" "$NAME\n"; save; side="$H"
  git -C "$REPO" checkout -q feature/x
  put b.txt 'x\n'; save
  git -C "$REPO" merge -q --no-edit side
  pr; check "a line from a parent counts once" hits "private-name $side path" "private-name $side (伏せたパス):1"

  new_repo
  for side in s1 s2; do
    git -C "$REPO" checkout -q -b "$side" main
    put "$side.txt" 'x\n'; save
  done
  git -C "$REPO" checkout -q feature/x
  put b.txt 'x\n'; save
  git -C "$REPO" merge -q --no-edit s1 s2 >/dev/null
  put s1.txt "x\n$NAME\n"
  git -C "$REPO" add -A
  git -C "$REPO" commit -q --amend --no-edit
  H="$(short HEAD)"
  check "the merge has three parents" [ "$(git -C "$REPO" rev-list --parents -n 1 HEAD | wc -w)" -eq 4 ]
  pr; check "a merge of three parents" hits "private-name $H s1.txt:2"

  new_repo
  for side in s1 s2; do
    git -C "$REPO" checkout -q -b "$side" main
    put "$side.txt" "$NAME\n"; save "$side"
  done
  git -C "$REPO" checkout -q feature/x
  put b.txt 'x\n'; save
  git -C "$REPO" merge -q --no-edit s1 s2 >/dev/null
  check "the second merge has three parents" [ "$(git -C "$REPO" rev-list --parents -n 1 HEAD | wc -w)" -eq 4 ]
  pr; check "lines taken from one of three parents count once" \
    hits "private-name $(short s1) s1.txt:1" "private-name $(short s2) s2.txt:1"
}

group_paths() {
  new_repo
  local first
  put "$NAME/empty" ''; save; first="$H"
  pr; check "an empty new file" hits "private-name $H path"
  put "$NAME/empty" 'x\n'; save
  put "$NAME/empty" "$JA\n"; save
  pr; check "editing a file does not report its path again" \
    hits "private-name $first path" "private-name $H (伏せたパス):1"

  new_repo
  git -C "$REPO" mv src/old.txt "src/$JA.txt"; save; first="$H"
  pr; check "the new name of a renamed file, its old lines are not added" hits "private-name $H path"
  git -C "$REPO" mv "src/$JA.txt" src/plain.txt; save
  pr; check "the old name of a renamed file is not new" hits "private-name $first path"

  new_repo
  put "$NAME.bin" '\000\001'; save
  pr; check "a new binary" hits "private-name $H path"

  new_repo
  put "$(fake_key).txt" "$(fake_key)\n"; save
  pr; check "a secret as a path" hits "secret $H path" "secret $H (伏せたパス):1"

  new_repo
  put "$(printf 'Example\tcorp.txt')" "$JA\n"; save
  pr; check "dropping controls does not build a word" hits "private-name $H path" "private-name $H (伏せたパス):1"

  new_repo
  put "$(printf 'AKIA\tQQQQ%s.txt' "$(rep Q 12)")" 'x\n'; save
  pr; check "a control character does not hide a secret in a path" hits "secret $H path"

  new_repo
  put "$(printf 'a\033[31m\302\233b\342\200\256c.txt')" "$NAME\n"; save
  pr; check "escape sequences are dropped" hits "private-name $H a[31mbc.txt:1"
}

group_texts() {
  new_repo
  put a.txt 'x\n'; save "about $NAME"
  pr; check "the title" hits "private-name $H message"
  git -C "$REPO" commit -q --amend -m "title" -m "body$NL$NL$(fake_key)$NL$JA $NAME"
  H="$(short HEAD)"
  pr; check "the body, once per kind" hits "private-name $H message" "secret $H message"
  git -C "$REPO" reset -q --hard main
  save "empty $NAME"
  pr; check "a commit without changes" hits "private-name $H message"
  git -C "$REPO" reset -q --hard main
  git -C "$REPO" config user.name "$NAME"
  put a.txt 'x\n'; save
  pr; check "the author is not checked" passes
  pr "x/$JA"; check "the given branch" hits "private-name - branch"
  pr "x/$(fake_key)"; check "a secret in the branch" hits "secret - branch"
  git -C "$REPO" checkout -q -b "x/$NAME"
  pr; check "the current branch" hits "private-name - branch"
  pr fine; check "the given branch wins over the current one" passes
  git -C "$REPO" checkout -q --detach
  pr; check "detached: no branch" passes
}

group_config() {
  new_repo
  local want guilty base tree other
  base="$(short main)"
  tree="$(git -C "$REPO" rev-parse 'main^{tree}')"
  other="$(git -C "$REPO" commit-tree -p main -m other "$tree")"
  put 'src/日本 語.txt' "x\n$NAME\n"; put bin.dat "\\000$NAME\n"; put top.txt "$JA\n"
  echo '*.txt diff=odd' >"$REPO/.gitattributes"
  save title; guilty="$H"
  want=("private-name $base src/old.txt:2" "private-name $H src/日本 語.txt:2" "private-name $H bin.dat:1" "private-name $H top.txt:1")
  empty_remote none
  git -C "$REPO" update-index --add --cacheinfo 160000 "$other" "$NAME-module"
  git -C "$REPO" commit -q --amend --no-edit
  mkdir "$REPO/$NAME-module"
  guilty="$(short HEAD)"
  want=("${want[@]/$H/$guilty}" "private-name $guilty path")
  H="$guilty"
  unpushed none; check "plain settings" hits "${want[@]}"
  mkdir "$CASE/home"
  cat >"$CASE/home/.gitconfig" <<'END'
[diff]
  external = true
  noprefix = true
  mnemonicPrefix = true
  relative = true
  renames = copies
  context = 9
  interHunkContext = 9
  orderFile = /nowhere/order
  submodule = log
  algorithm = patience
  wsErrorHighlight = all
  colorMoved = zebra
  ignoreSubmodules = all
[diff "odd"]
  textconv = true
  command = true
  binary = true
[color]
  ui = always
  diff = always
[log]
  showSignature = true
  showRoot = false
  diffMerges = off
  decorate = full
  follow = true
  date = relative
[format]
  pretty = oneline
[core]
  quotePath = true
  bigFileThreshold = 1
  pager = false
[i18n]
  logOutputEncoding = UTF-16
END
  git -C "$REPO" merge -q --no-commit "$other" >/dev/null 2>&1
  put m.txt "$JA\n"; save merge
  want+=("private-name $H m.txt:1")
  check "the fixture ends in a merge" [ -n "$(git -C "$REPO" rev-parse -q --verify 'HEAD^2')" ]
  (
    export HOME="$CASE/home" XDG_CONFIG_HOME="$CASE/home" GIT_EXTERNAL_DIFF=true GIT_DIFF_OPTS=--unified=5
    check "the odd settings are in place" [ "$(git -C "$REPO" config diff.submodule)" = log ]
    run_in "$REPO/src" --unpushed none HEAD feature/x
    check "odd settings, from a subfolder" hits "${want[@]}"
  )
  (
    count=0
    while IFS= read -r -d '' setting; do
      export "GIT_CONFIG_KEY_$count=${setting%%"$NL"*}" "GIT_CONFIG_VALUE_$count=${setting#*"$NL"}"
      count=$((count + 1))
    done < <(git config -f "$CASE/home/.gitconfig" --list -z)
    export GIT_CONFIG_COUNT="$count"
    check "the odd settings are in the environment" [ "$(git -C "$REPO" config log.showRoot)" = false ]
    unpushed none; check "odd settings from the environment" hits "${want[@]}"
  )
  git -C "$REPO" replace "$guilty" "$other"
  unpushed none; check "a replace ref hides nothing" hits "${want[@]}"
}

group_signature() {
  new_repo
  fake gpg "cat >/dev/null
case \" \$* \" in
  *--verify*) echo '$NAME' >&2; echo '[GNUPG:] GOODSIG 0 $NAME' ;;
  *) echo '[GNUPG:] SIG_CREATED ' >&2; printf '%s\n' '-----BEGIN PGP SIGNATURE-----' x '-----END PGP SIGNATURE-----' ;;
esac"
  git -C "$REPO" config gpg.program "$BIN/gpg"
  put a.txt 'x\n'; save
  git -C "$REPO" commit -q --amend -S -m signed
  git -C "$REPO" config log.showSignature true
  check "the fixture shows a signature" [ "$(git -C "$REPO" log -1 --format= | grep -c "$NAME")" -gt 0 ]
  pr; check "signatures are not read as text" passes
}

group_secrets() {
  new_repo
  local whole=() less=() forms prefix char count i text front want=() sk=sk gh=gh
  forms="AKIA Q 16|ASIA 7 16|${gh}p_ a 36|${gh}o_ B 36|${gh}u_ 1 36|${gh}s_ a 36|${gh}r_ a 36|github_pat_ _ 50
glpat- - 20|xoxa- 1 10|xoxb- - 10|xoxp- a 10|xoxr- a 10|xoxs- a 10|hooks.slack.com/services/T / 20|AIza _ 35
$sk-ant- _ 20|$sk-proj- - 20|$sk- a 40|${sk}_live_ a 16|rk_live_ a 16|npm_ a 36"
  while read -r prefix char count; do
    whole+=("$prefix$(rep "$char" "$count")")
    less+=("$prefix$(rep "$char" $((count - 1)))")
  done <<<"${forms//|/$NL}"
  whole+=("-----BEGIN ""PRIVATE KEY-----" "-----BEGIN ""RSA 2 PRIVATE KEY")
  less+=("-----BEGIN ""PRIVATE KE" "-----BEGIN ""rsa PRIVATE KEY")
  check "22 forms and 2 keys are built" [ "${#whole[@]}" -eq 24 ]

  for ((i = 1; i <= ${#whole[@]}; i++)); do want+=("secret HASH all.txt:$i"); done
  printf '%s\n' "${whole[@]}" >"$REPO/all.txt"; save
  pr; check "every form is found" hits "${want[@]/HASH/$H}"
  for text in "${whole[@]}"; do
    if [[ "$OUT$ERR" == *"$text"* ]]; then bad "a secret was printed"; fi
  done

  printf '%s\n' "${less[@]}" >"$REPO/all.txt"; squash
  pr; check "one character less is not a secret" passes

  printf 'x%s\n' "${whole[@]}" >"$REPO/all.txt"
  printf '9%s\n' "${whole[@]}" >>"$REPO/all.txt"; squash
  pr; check "a letter or digit in front is not a secret" passes

  for text in "${whole[@]}"; do printf 'x%s "%s" z\n' "$text" "$text"; done >"$REPO/all.txt"; squash
  pr; check "a later match on the same line is found" hits "${want[@]/HASH/$H}"

  for front in '\n' '\t' '\r' '%0A' '%3d'; do
    for text in "${whole[@]}"; do printf 'x%s%s\n' "$front" "$text"; done >"$REPO/all.txt"; squash
    pr; check "a written $front in front is a boundary" hits "${want[@]/HASH/$H}"
  done
  for front in '\a' n '%0' '%g0' '0A'; do
    for text in "${whole[@]}"; do printf -- '-%s%s\n' "$front" "$text"; done >"$REPO/all.txt"; squash
    pr; check "a written $front in front is not a boundary" passes
  done
}

group_long_lines() {
  new_repo
  local form i took many=313 front
  lines() {
    for ((i = 3900; i < 3900 + many; i++)); do printf "%${i}s%s%s%300s\n" '' "$1" "$2" ''; done
    for ((i = 7868; i < 7868 + many; i++)); do printf "%${i}s%s%s%300s\n" '' "$1" "$2" ''; done
  }
  all_found() { [ "$RC" -eq 1 ] && [ -z "$ERR" ] && [[ "$OUT" == *"${NL}ほか $((many * 2 - 50)) 件" ]]; }
  for form in "$(fake_key)" "github_pat_$(rep a 50)" "-----BEGIN ""RSA PRIVATE KEY"; do
    for front in '' '\n' '%0A'; do
      lines "$front" "$form" >"$REPO/a.txt"; squash
      pr; check "${form:0:11} after [$front] at every place around a window edge" all_found
    done
    lines x "$form" >"$REPO/a.txt"; squash
    pr; check "${form:0:11} inside a word around a window edge" passes
  done
  put a.txt "-----BEGIN $(rep A 9000) ""PRIVATE KEY-----\n"; squash
  pr; check "a key name longer than two windows" hits "secret $H a.txt:1"
  put a.txt "-----BEGIN $(rep A 9000)a ""PRIVATE KEY-----\n"; squash
  pr; check "a long name with a small letter is not a key" passes
  awk 'BEGIN { for (i = 0; i < 8000000; i += 17) printf "{\"id\":\"task-1234\"}," }' </dev/null >"$REPO/a.txt"; squash
  took=$SECONDS
  pr; took=$((SECONDS - took))
  check "a line of 8MB passes" passes
  check "a line of 8MB does not take long (took $took)" [ "$took" -lt 20 ]
  fake_key >>"$REPO/a.txt"; squash
  pr; check "a secret at the end of a line of 8MB" hits "secret $H a.txt:1"
}

group_marks() {
  new_repo
  put a.txt 'x\n'
  save "title$NL$NL"$'\001'"diffs$NL$NAME"
  check "the fixture keeps the mark" [ "$(git -C "$REPO" log -1 --format=%B | grep -c $'^\001diffs$')" -eq 1 ]
  pr; check "a message that looks like the start of the diffs" cannot
  save later
  pr; check "the same in an older commit" cannot
  git -C "$REPO" reset -q --hard main
  put a.txt 'x\n'
  save "title$NL$NL"$'\001'"$(rep a 40)$NL$NAME"
  pr; check "a message that looks like another commit" cannot
  save "title$NL${NL}x"$'\001'"diffs $NAME"
  git -C "$REPO" reset -q --soft main
  save "title$NL${NL}x"$'\001'"diffs $NAME"
  pr; check "the mark inside a line is plain text" hits "private-name $H message"
}

group_remote() {
  new_repo
  local first base old="$CASE/origin.git" way
  base="$(short main)"
  put a.txt "$NAME\n"; save; first="$H"
  git -C "$REPO" push -q origin feature/x
  unpushed; check "what the remote has is not checked again" passes
  git init -q --bare "$CASE/new.git"
  for way in set-url pushurl pushInsteadOf; do
    case "$way" in
      set-url) git -C "$REPO" remote set-url origin "$CASE/new.git" ;;
      pushurl) git -C "$REPO" config remote.origin.pushurl "$CASE/new.git" ;;
      pushInsteadOf) git -C "$REPO" config "url.$CASE/new.git.pushInsteadOf" "$old" ;;
    esac
    unpushed
    check "the new place after $way has nothing yet" hits "private-name $base src/old.txt:2" "private-name $first a.txt:1"
    git -C "$REPO" remote set-url origin "$old"
    git -C "$REPO" config --unset-all remote.origin.pushurl
    git -C "$REPO" config --unset-all "url.$CASE/new.git.pushInsteadOf"
  done
  unpushed; check "back at the old place" passes
  git -C "$old" update-ref -d refs/heads/feature/x
  unpushed; check "a branch deleted on the remote is checked again" hits "private-name $first a.txt:1"
  git -C "$REPO" push -q origin feature/x
  git -C "$REPO" update-ref -d refs/remotes/origin/feature/x
  unpushed; check "the remote counts, not the local copy of its branches" passes

  git clone -q "$old" "$CASE/other"
  git -C "$CASE/other" -c user.name=x -c user.email=x@example.com commit -q --allow-empty -m other
  git -C "$CASE/other" push -q origin main
  put b.txt "$JA\n"; save
  unpushed; check "a commit that is only on the remote is no trouble" hits "private-name $H b.txt:1"

  git -C "$REPO" remote set-url --add --push origin "$old"
  git -C "$REPO" remote set-url --add --push origin "$CASE/new.git"
  unpushed; check "two push addresses" cannot "2 つ以上"
  git -C "$REPO" config --unset-all remote.origin.pushurl
  git -C "$REPO" config "url.$CASE/new.git.insteadOf" "$old"
  git -C "$REPO" config remote.origin.pushurl "$CASE/away"
  git -C "$REPO" config "url.$old.insteadOf" "$CASE/away"
  unpushed; check "an address that is rewritten twice" cannot insteadOf
  git -C "$REPO" config --unset-all remote.origin.pushurl
  git -C "$REPO" config --unset-all "url.$CASE/new.git.insteadOf"
  git -C "$REPO" remote set-url origin "$CASE/gone.git"
  unpushed; check "an address that does not answer" cannot "聞けません"
  git -C "$REPO" remote set-url origin "$old"
  remote_answers "'$REAL_GIT' \"\$@\"; exit 1"
  PATH="$BIN:$PATH" unpushed; check "an answer that fails at the end" cannot "聞けません"
  fake_git "*' cat-file '*) exit 1 ;;"
  PATH="$BIN:$PATH" unpushed; check "git cat-file fails" cannot
  awk -v sha="$(git -C "$REPO" rev-parse main)" 'BEGIN { for (i = 0; i < 60000; i++) print sha "\trefs/heads/b" i }' \
    </dev/null >"$CASE/heads"
  remote_answers "cat '$CASE/heads'; exit 0"
  PATH="$BIN:$PATH" unpushed
  check "a remote with 60000 branches" hits "private-name $first a.txt:1" "private-name $H b.txt:1"
}

group_partial() {
  new_repo
  local old="$CASE/origin.git" before
  commits() {
    git -C "$REPO" cat-file --batch-all-objects --batch-check='%(objecttype)' | grep -c commit
  }
  git -C "$old" config uploadpack.allowFilter true
  git -C "$old" config uploadpack.allowAnySHA1InWant true
  git clone -q "$old" "$CASE/other"
  git clone -q --filter=blob:none "file://$old" "$CASE/partial"
  REPO="$CASE/partial"
  check "the clone is partial" [ "$(git -C "$REPO" config remote.origin.promisor)" = true ]
  git -C "$REPO" config user.email "fixture@example.com"
  git -C "$REPO" config user.name "Fixture"
  mkdir -p "$REPO/tasks/reference"
  echo "$NAME" >"$REPO/$LIST"
  put a.txt "$NAME\n"; save
  git -C "$CASE/other" -c user.name=x -c user.email=x@example.com commit -q --allow-empty -m other
  git -C "$CASE/other" push -q origin main
  before="$(commits)"
  unpushed; check "a partial clone is checked" hits "private-name $(short origin/main) src/old.txt:2" "private-name $H a.txt:1"
  check "a commit that is only on the remote is not fetched" [ "$before" -eq 2 -a "$(commits)" -eq 2 ]
  git -C "$REPO" fetch -q origin
  unpushed; check "after git fetch only the new line is left" hits "private-name $H a.txt:1"
}

group_environment() {
  new_repo
  local other="$REPO/.git" place first
  fake ssh 'for last; do :; done; echo "${GIT_TERMINAL_PROMPT-unset}" >"$0.prompt"; exec sh -c "$last"'
  new_repo
  put a.txt "$NAME\n"; save
  place="$CASE/origin.git"
  (
    export GIT_DIR="$other" GIT_OBJECT_DIRECTORY="$other/objects" GIT_INDEX_FILE=/nowhere GIT_NAMESPACE=x \
      GIT_COMMON_DIR="$other"
    H="$H" unpushed; check "git variables from outside" hits "private-name $H a.txt:1"
  )
  (
    export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=remote.origin.pushurl GIT_CONFIG_VALUE_0=/nowhere
    unpushed; check "a place from the environment that does not answer" cannot "聞けません"
  )
  printf '[url "%s"]\n  insteadOf = gone:x\n' "$place" >"$CASE/global"
  git -C "$REPO" remote set-url origin gone:x
  GIT_CONFIG_GLOBAL="$CASE/global" unpushed
  check "a place that only GIT_CONFIG_GLOBAL can reach" hits "private-name $H a.txt:1"
  git -C "$REPO" remote set-url origin "$place"
  first="$H"
  git -C "$REPO" push -q origin feature/x
  unpushed; check "the remote has all of it" passes
  git init -q --bare "$CASE/new.git"
  (
    export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="url.$CASE/new.git.pushInsteadOf" GIT_CONFIG_VALUE_0="$place"
    unpushed
    check "another place from the environment" hits "private-name $(short main) src/old.txt:2" "private-name $first a.txt:1"
  )
  git -C "$REPO" push -q origin --delete feature/x
  (
    remote_answers 'env >"$0.env"; exit 0'
    export GIT_SSH=a GIT_SSH_COMMAND=b GIT_SSH_VARIANT=ssh GIT_SSL_NO_VERIFY=1 GIT_SSL_CAINFO=c GIT_ASKPASS=d \
      GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_SYSTEM=/dev/null GIT_TRACE=0 GIT_PROXY_COMMAND=e
    PATH="$BIN:$PATH" unpushed
    check "only what decides the place and the way to it is kept" [ "$(grep -o '^GIT_[A-Z_]*' "$BIN/git.env" | sort | tr '\n' ' ')" = \
      "GIT_ASKPASS GIT_CONFIG_NOSYSTEM GIT_CONFIG_SYSTEM GIT_NO_REPLACE_OBJECTS GIT_SSH GIT_SSH_COMMAND GIT_SSH_VARIANT GIT_SSL_CAINFO GIT_SSL_NO_VERIFY GIT_TERMINAL_PROMPT " ]
  )
  git -C "$REPO" remote set-url origin "ssh://git@host.example$place"
  GIT_SSH_COMMAND="'$TMP/$GROUP 1/bin/ssh'" unpushed
  check "GIT_SSH_COMMAND is kept" hits "private-name $H a.txt:1"
  check "git does not ask on the terminal" [ "$(cat "$TMP/$GROUP 1/bin/ssh.prompt")" = 0 ]
  GIT_SSH="$TMP/$GROUP 1/bin/ssh" unpushed
  check "GIT_SSH is kept" hits "private-name $H a.txt:1"
}

group_visibility() {
  new_repo
  local address answer tool
  drop_list
  put a.txt "$NAME\n"; save
  remote_answers 'cat "$0.heads" 2>/dev/null; exit 0'
  url() { git -C "$REPO" remote set-url origin "$1"; }
  asked() { [ "$(cat "$BIN/gh.args" 2>/dev/null)" = "${1:-}" ]; }
  ask() {
    unfake gh.args
    PATH="$BIN:$PATH" unpushed "$@"
  }
  fake gh 'echo "$*" >>"$0.args"; [ "$GH_HOST" = github.com ] || exit 1; echo PRIVATE'
  for address in https://github.com/o-1/r.x https://github.com/o-1/r.x.git git@github.com:o-1/r.x \
    git@github.com:o-1/r.x.git ssh://git@github.com/o-1/r.x ssh://git@github.com/o-1/r.x.git; do
    url "$address"
    GH_HOST=other.example ask; check "$address is private" passes_with_note
    check "gh is asked about $address" asked "repo view o-1/r.x --json visibility --jq .visibility"
  done
  for address in https://gitlab.com/o/r http://github.com/o/r https://github.com.example.com/o/r https://github.com/o \
    https://github.com/o/r/x https://u@github.com/o/r git@example.com:o/r https://github.com/-o/r "$CASE/origin.git"; do
    url "$address"
    ask; check "$address is unknown" asks_human
    check "gh is not asked about $address" asked
  done
  ask nowhere; check "an unregistered remote is unknown" asks_human
  url https://github.com/o/r
  git -C "$REPO" remote set-url --add --push origin https://github.com/o/r
  ask; check "one push address" passes_with_note
  git -C "$REPO" remote set-url --add --push origin https://github.com/o/r2
  ask; check "two push addresses" asks_human
  git -C "$REPO" config --unset-all remote.origin.pushurl
  git -C "$REPO" config remote.origin.pushurl https://gitlab.com/o/r
  ask; check "the push address is the one that counts" asks_human
  url https://gitlab.com/o/r
  git -C "$REPO" config remote.origin.pushurl https://github.com/o/push
  ask; check "only the push address is on GitHub" passes_with_note
  check "gh is asked about the push address" asked "repo view o/push --json visibility --jq .visibility"
  git -C "$REPO" config --unset-all remote.origin.pushurl
  url https://github.com/o/r

  for answer in PUBLIC INTERNAL private '' 'PRIVATE x' 'PRIVATE\nPUBLIC'; do
    fake gh "printf '$answer\n'"
    ask; check "the answer [$answer] is not private" asks_human
  done
  fake gh 'echo PRIVATE; exit 1'
  ask; check "gh fails" asks_human

  fake gh 'echo PRIVATE'
  PATH="$BIN:$PATH" pr; check "the PR form needs the list" asks_human
  printf '%s\trefs/heads/feature/x\n' "$(git -C "$REPO" rev-parse HEAD)" >"$BIN/git.heads"
  ask; check "private, nothing to push" passes_with_note
  ask origin "x/$(fake_key)"; check "private, a secret in the branch" hits "secret - branch"
  put a.txt "$(fake_key)\n"; save
  ask; check "private, a secret" hits "secret $H a.txt:1"

  echo '# none' >"$REPO/$LIST"
  fake gh 'echo "$*" >>"$0.args"; echo PRIVATE'
  ask; check "with the list, a secret" hits "secret $H a.txt:1"
  check "with the list gh is not asked" asked
  drop_list

  unfake gh
  unfake git
  for tool in git awk tr cat mktemp rm sleep sed; do ln -s "$(command -v "$tool")" "$BIN/$tool"; done
  PATH="$BIN" unpushed; check "no gh" asks_human
}

group_wait() {
  new_repo
  local start took
  drop_list
  put a.txt 'x\n'; save
  git -C "$REPO" remote set-url origin https://github.com/o/r
  remote_answers 'exit 0'
  watch_processes
  fake gh "'$REAL_SLEEP' 60 & echo \$! >>'$CASE/pids'; '$REAL_SLEEP' 0.5; echo PRIVATE"
  PATH="$BIN:$PATH" unpushed; check "a first run leaves no process" all_gone
  : >"$CASE/pids"
  start=$SECONDS
  PATH="$BIN:$PATH" unpushed
  took=$((SECONDS - start))
  check "a quick answer" passes_with_note
  check "both processes of a quick answer are known" [ "$(wc -l <"$CASE/pids")" -eq 2 ]
  check "a quick answer leaves no process" all_gone
  check "a quick answer leaves no file" no_files
  : >"$CASE/pids"
  fake gh "echo \$\$ >>'$CASE/pids'; echo PRIVATE; '$REAL_SLEEP' 60 & echo \$! >>'$CASE/pids'; wait"
  check "a quick answer is not held until the cut (took $took)" [ "$took" -lt 7 ]
  start=$SECONDS
  PATH="$BIN:$PATH" unpushed
  took=$((SECONDS - start))
  check "no answer" asks_human "10 秒"
  check "the wait is set to 10 seconds" grep -qx 10 "$CASE/sleeps"
  check "the wait is about 10 seconds (took $took)" [ "$took" -ge 9 -a "$took" -le 30 ]
  check "the three processes of the cut are known" [ "$(wc -l <"$CASE/pids")" -eq 3 ]
  check "the cut leaves no process" all_gone
  check "the cut leaves no file" no_files
}

watch_processes() {
  : >"$CASE/pids"
  : >"$CASE/sleeps"
  mkdir "$CASE/files"
  fake mktemp "exec '$REAL_MKTEMP' '$CASE/files/XXXXXX'"
  fake sleep "echo \"\$1\" >>'$CASE/sleeps'
[ \"\$1\" != '${1:-10}' ] || echo \$\$ >>'$CASE/pids'
exec '$REAL_SLEEP' \"\$@\""
}
all_gone() {
  local p gone=0
  "$REAL_SLEEP" 0.3
  for p in $(cat "$CASE/pids"); do if kill -0 "$p" 2>/dev/null; then gone=1; kill "$p"; fi; done
  return "$gone"
}
no_files() { [ -d "$CASE/files" ] && [ -z "$(ls -A "$CASE/files")" ]; }

HANGS="'$REAL_SLEEP' 60 & echo \$! >>"
group_cuts() {
  local command limit
  for command in ls-remote cat-file rev-list log; do
    new_repo
    put a.txt 'x\n'; save
    watch_processes none
    fake sleep "echo \"\$1\" >>'$CASE/sleeps'; echo \$\$ >>'$CASE/pids'; exec '$REAL_SLEEP' 1"
    fake_git "*' --get-url '*) ;; *' $command '*) echo \$\$ >>'$CASE/pids'; $HANGS'$CASE/pids'; wait ;;"
    PATH="$BIN:$PATH" unpushed
    limit="$(tail -n 1 "$CASE/sleeps")"
    if [ "$command" = ls-remote ]; then
      check "git $command does not end" cannot "30 秒"
      check "git $command has 30 seconds" [ "$limit" -eq 30 ]
    else
      check "git $command does not end" cannot "240 秒"
      check "git $command has what is left of 240 seconds ($limit)" [ "$limit" -ge 200 -a "$limit" -le 240 ]
    fi
    check "the cut of git $command leaves no process" all_gone
    check "the cut of git $command leaves no file" no_files
  done
}

group_stopped() {
  local command job tries
  for command in gh ls-remote cat-file rev-list log; do
    new_repo
    put a.txt 'x\n'; save
    watch_processes none
    fake sleep "echo \$\$ >>'$CASE/pids'; exec '$REAL_SLEEP' \"\$@\""
    if [ "$command" = gh ]; then
      drop_list
      git -C "$REPO" remote set-url origin https://github.com/o/r
      fake gh "$HANGS'$CASE/hung'; wait"
    else
      fake_git "*' --get-url '*) ;; *' $command '*) $HANGS'$CASE/hung'; wait ;;"
    fi
    (cd "$REPO" && PATH="$BIN:$PATH" exec "$BASH" "$SCRIPT" --unpushed origin HEAD x >/dev/null 2>&1 </dev/null) &
    job=$!
    for ((tries = 0; tries < 200; tries++)); do
      [ ! -s "$CASE/hung" ] || break
      "$REAL_SLEEP" 0.1
    done
    check "$command hangs" [ -s "$CASE/hung" ]
    "$REAL_SLEEP" 0.5
    cat "$CASE/hung" >>"$CASE/pids"
    kill -TERM "$job"
    wait "$job"
    RC=$?
    check "TERM during $command ends the check" [ "$RC" -eq 2 ]
    check "TERM during $command leaves no process" all_gone
    check "TERM during $command leaves no file" no_files
  done
}

group_failures() {
  new_repo
  local blob command
  put a.txt 'x\n'; save
  put b.txt "$NAME\n"; save
  blob="$(git -C "$REPO" rev-parse HEAD~1:a.txt)"
  mv "$REPO/.git/objects/${blob:0:2}/${blob:2}" "$CASE/taken"
  pr; check "a missing object" cannot

  new_repo
  put a.txt 'x\n'; save
  for command in log rev-list; do
    fake git "case \" \$* \" in *' $command '*) '$REAL_GIT' \"\$@\"; exit 1 ;; esac; exec '$REAL_GIT' \"\$@\""
    PATH="$BIN:$PATH" pr; check "git $command fails at the end" cannot
    fake git "case \" \$* \" in *' $command '*) exit 0 ;; esac; exec '$REAL_GIT' \"\$@\""
    PATH="$BIN:$PATH" pr; check "git $command says nothing" cannot
  done
  fake git "case \" \$* \" in *' -p '*) '$REAL_GIT' \"\$@\" | sed '\$d'; exit 0 ;; esac; exec '$REAL_GIT' \"\$@\""
  PATH="$BIN:$PATH" pr; check "a diff cut short" cannot
  fake git "case \" \$* \" in *' -p '*) exit 0 ;; esac; exec '$REAL_GIT' \"\$@\""
  PATH="$BIN:$PATH" pr; check "the diff says nothing" cannot
  fake git "case \" \$* \" in *' symbolic-ref '*) exit 128 ;; esac; exec '$REAL_GIT' \"\$@\""
  PATH="$BIN:$PATH" pr; check "the current branch cannot be read" cannot
  unfake git
  fake tr "'$(command -v tr)' \"\$@\"; exit 1"
  PATH="$BIN:$PATH" pr; check "tr fails at the end" cannot
  for command in awk tr; do
    fake "$command" 'cat >/dev/null; exit 1'
    PATH="$BIN:$PATH" pr; check "$command fails" cannot
    fake "$command" 'cat >/dev/null'
    PATH="$BIN:$PATH" pr; check "$command says nothing" cannot
    unfake "$command"
  done
  PATH="$BIN:$PATH" pr; check "the same repo passes without the fakes" passes
}

group_limit() {
  new_repo
  local i want=()
  for ((i = 1; i <= 50; i++)); do want+=("private-name HASH a.txt:$i"); echo "$NAME"; done >"$REPO/a.txt"
  save
  pr; check "50 hits are all shown" hits "${want[@]/HASH/$H}"
  printf '%s\n' "$NAME" "$NAME" "$NAME" >>"$REPO/a.txt"; squash
  pr; check "the rest is only counted" hits "${want[@]/HASH/$H}" "ほか 3 件"
}

GROUPS_TO_RUN=(usage range stdin list lines merges paths texts config signature secrets long_lines marks remote partial
  environment visibility wait cuts stopped failures limit)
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
