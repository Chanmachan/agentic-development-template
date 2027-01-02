#!/usr/bin/env bash
set -uo pipefail
SECONDS=0
for name in CDPATH ${!GIT_@}; do
  case "$name" in GIT_SSH* | GIT_SSL_* | GIT_ASKPASS | GIT_CONFIG*) ;; *) unset "$name" ;; esac
done
export LC_ALL=C GH_HOST=github.com GIT_NO_REPLACE_OBJECTS=1 GIT_TERMINAL_PROMPT=0

NL=$'\n'
TIME_LIMIT=240
NAMES=""
LIST=""
HAS_LIST=0
UNPUSHED=0
ADDRESS=""
ANSWER=""
RANGE=""
COUNT=0

without_controls() {
  printf '%s' "$1" | tr -d '\000-\037\177' |
    sed $'s/\302[\200-\237]//g; s/\342\200[\250-\256]//g; s/\342\201[\246-\251]//g'
}

stop() {
  printf 'check-push: 検査できない: %s\n' "$1" >&2
  exit 2
}

stop_usage() {
  stop "$1。使い方: check-push.sh <sha> [<枝名>] / check-push.sh --unpushed <remote> <sha> <先の枝名>"
}

stop_without_list() {
  stop "$1固有名の一覧が無いか、読めません: $(without_controls "$LIST")
載せる名前を人間に聞いてから、1 行に 1 語で作ってください (AI が自分の判断で空の一覧を作らない)。
載せる名前が無ければ、# で始まる注釈を 1 行書いてください。"
}

find_list() {
  local shared
  shared="$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" ||
    stop "ここは git の repo ではありません。push する repo のフォルダで動かしてください"
  LIST="${shared%/*}/tasks/reference/private-names.txt"
}

read_list() {
  local line notes=0
  [ -f "$LIST" ] && [ -r "$LIST" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line#$'\357\273\277'}"
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"
    case "$line" in
      '') ;;
      '#'*) notes=1 ;;
      *) NAMES="$NAMES$line$NL" ;;
    esac
  done <"$LIST" || return 0
  HAS_LIST=1
  [ -n "$NAMES" ] || [ "$notes" -eq 1 ] ||
    stop "固有名の一覧が空で、作りかけに見えます: $(without_controls "$LIST")
載せる名前を人間に聞いて書くか、無ければ # で始まる注釈を 1 行書いてください"
}

resolve_commit() {
  local sha
  sha="$(git rev-parse --verify --quiet "$1^{commit}" 2>/dev/null)" && [[ "$sha" =~ ^[0-9a-f]{40,64}$ ]] || return 1
  printf '%s\n' "$sha"
}

find_repo() {
  local form='^(https://github\.com/|git@github\.com:|ssh://git@github\.com/)([A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9._-]+)$'
  [[ "$ADDRESS" =~ $form ]] || return 1
  printf '%s\n' "${BASH_REMATCH[2]%.git}"
}

run_limited() {
  local limit="$1" left=$((TIME_LIMIT - SECONDS)) answer job watcher rc=0
  shift
  [ "$limit" -lt "$left" ] || limit="$left"
  ANSWER=""
  answer="$(mktemp)" || return 1
  {
    set -m
    "$@" >"$answer" 2>/dev/null </dev/null &
    job=$!
    (sleep "$limit"; kill -KILL -- "-$job") >/dev/null 2>&1 </dev/null &
    watcher=$!
    set +m
    trap 'kill -KILL -- "-$job" "-$watcher"; rm -f "${answer:?}"; exit 2' HUP INT TERM
    wait "$job" || rc=$?
    kill -KILL -- "-$watcher" "-$job"
    wait "$watcher"
    trap - HUP INT TERM
  } 2>/dev/null
  ANSWER="$(cat "$answer")" || rc=1
  rm -f "${answer:?}"
  if [ "$rc" -eq 137 ] && [ "$limit" -eq "$left" ]; then
    stop "始めてから $TIME_LIMIT 秒たったので打ち切りました。push する commit を減らすか、人間に相談してください"
  fi
  return "$rc"
}

require_private() {
  local repo rc=0
  repo="$(find_repo)" || stop_without_list "push 先が非公開の GitHub の repo か分かりません。"
  run_limited 10 gh repo view "$repo" --json visibility --jq .visibility || rc=$?
  [ "$rc" -ne 137 ] || stop_without_list "push 先が非公開かを gh に聞きましたが、10 秒で打ち切りました。"
  [ "$rc" -eq 0 ] || stop_without_list "push 先が非公開かを gh で確かめられません (gh auth status で確かめてください)。"
  [ "$ANSWER" = PRIVATE ] || stop_without_list "push 先は非公開ではありません。"
}

ask_remote() {
  local rc=0
  case "$ADDRESS" in
    '') stop "push 先が分かりません。git remote -v で、登録した remote の名前か確かめてください" ;;
    *"$NL"*) stop "push 先が 2 つ以上あります。宛先が 1 つの remote を登録して、そこへ push してください" ;;
  esac
  [ "$(git ls-remote --get-url -- "$ADDRESS" 2>/dev/null)" = "$ADDRESS" ] ||
    stop "push 先の URL が git の設定 (insteadOf) で別の宛先に変わるので、push 先に聞けません。設定を直してください"
  run_limited 30 git ls-remote --heads -- "$ADDRESS" || rc=$?
  [ "$rc" -ne 137 ] || stop "push 先に今の枝を聞きましたが、30 秒で打ち切りました。つながるか確かめて、やり直してください"
  [ "$rc" -eq 0 ] || stop "push 先に今の枝を聞けません。宛先と権限を git ls-remote で確かめてください"
}

list_known_commits() {
  sed $'s/\t.*//' <<<"$1" | GIT_NO_LAZY_FETCH=1 git cat-file --batch-check='%(objectname) %(objecttype)' 2>/dev/null |
    sed -n 's/^\([0-9a-f]*\) commit$/^\1/p'
}

show_log() {
  git --no-pager -c core.quotePath=false -c log.showRoot=true log \
    --no-color --no-show-signature --no-notes --no-decorate --encoding=UTF-8 "$@" --stdin -- <<<"$RANGE" 2>/dev/null
}

count_commits() {
  git rev-list --count --stdin -- <<<"$RANGE" 2>/dev/null
}

show_range() {
  show_log --no-patch --format='%x00%H%n%B' &&
    printf '\0diffs\n' &&
    show_log --format='commit %H %P' --raw -p -U0 --inter-hunk-context=0 --diff-merges=separate -M -l1000 --text \
      --no-ext-diff --no-textconv --no-relative --src-prefix=a/ --dst-prefix=b/ -O/dev/null \
      --submodule=short --ignore-submodules=none --diff-algorithm=default --ws-error-highlight=none &&
    printf 'finished\n'
}

scan() {
  { [ "$COUNT" -eq 0 ] || show_range; } | tr '\000' '\001' | PRIVATE_NAMES="$NAMES" BRANCH="$1" awk '
    function add_form(prefix, chars, min_length) {
      forms++
      form_prefix[forms] = prefix
      form_chars[forms] = "^[" chars "]+"
      form_min_length[forms] = min_length
    }
    function is_inside_word(text, at,    from, before) {
      if (at == 1 || substr(text, at - 1, 1) !~ /[A-Za-z0-9]/) return 0
      from = at > LOOK_BACK ? at - LOOK_BACK : 1
      before = substr(text, from, at - from)
      return before !~ /(\\[ntr]|%[0-9A-Fa-f][0-9A-Fa-f])$/
    }
    function matches_form(text, form, first,    prefix, start, at) {
      prefix = form_prefix[form]
      start = 1
      while ((at = index(substr(text, start), prefix)) > 0) {
        at += start - 1
        start = at + length(prefix)
        if (at < first || is_inside_word(text, at)) continue
        if (match(substr(text, start, form_min_length[form]), form_chars[form]) && RLENGTH == form_min_length[form]) return 1
      }
      return 0
    }
    function has_secret(text,    form, at, first, part) {
      if (text !~ /-----BEGIN |A[KS]IA|gh[pousr]_|github_pat_|glpat-|xox[abprs]-|hooks\.slack|AIza|sk-|[sr]k_live_|npm_/) return 0
      if (text ~ /(^|[^A-Za-z0-9]|\\[ntr]|%[0-9A-Fa-f][0-9A-Fa-f])-----BEGIN [A-Z0-9 ]*PRIVATE KEY/) return 1
      first = 1
      for (at = 1; ; at += WINDOW - OVERLAP) {
        part = substr(text, at, WINDOW)
        for (form = 1; form <= forms; form++) if (matches_form(part, form, first)) return 1
        if (length(part) < WINDOW) return 0
        first = LOOK_BACK + 1
      }
    }
    function has_name(text,    i) {
      if (names == 0) return 0
      text = tolower(text)
      for (i = 1; i <= names; i++) if (name[i] != "" && index(text, name[i])) return 1
      return 0
    }
    function without_controls(text) {
      gsub(/[\001-\037\177]/, "", text)
      gsub(/\302[\200-\237]/, "", text)
      gsub(/\342\200[\250-\256]/, "", text)
      gsub(/\342\201[\246-\251]/, "", text)
      return text
    }
    function unquote(text,    out, at, letter) {
      if (text !~ /^".*"$/) return text
      text = substr(text, 2, length(text) - 2)
      out = ""
      while ((at = index(text, "\\")) > 0) {
        out = out substr(text, 1, at - 1)
        letter = substr(text, at + 1, 1)
        if (letter ~ /[0-7]/) {
          out = out sprintf("%c", substr(text, at + 1, 1) * 64 + substr(text, at + 2, 1) * 8 + substr(text, at + 3, 1))
          text = substr(text, at + 4)
        } else {
          out = out (letter in escaped ? escaped[letter] : letter)
          text = substr(text, at + 2)
        }
      }
      return out text
    }
    function report(text) {
      total++
      if (total <= SHOWN) print text
    }
    function mark(key, text) {
      if (!(key in seen)) {
        order[++marks] = key
        shown[key] = text
      }
      seen[key]++
    }
    function flush(    i) {
      for (i = 1; i <= marks; i++) if (seen[order[i]] >= parents) report(shown[order[i]])
      marks = 0
      split("", seen)
      split("", shown)
    }
    function check_path(path,    clean) {
      clean = without_controls(path)
      path_secret = has_secret(path) || has_secret(clean)
      path_name = has_name(path) || has_name(clean)
      place = (path_secret || path_name) ? "(伏せたパス)" : clean
    }
    function check_line(text) {
      if (has_secret(text)) mark("s" line " " path, "secret " sha " " place ":" line)
      if (has_name(text)) mark("n" line " " path, "private-name " sha " " place ":" line)
    }
    function check_new_path(path) {
      check_path(path)
      if (path_secret) mark("S" path, "secret " sha " path")
      if (path_name) mark("N" path, "private-name " sha " path")
    }
    function finish_message() {
      if (message_secret) report("secret " sha " message")
      if (message_name) report("private-name " sha " message")
      message_secret = message_name = 0
    }
    function fail() {
      broken = 1
      exit
    }
    BEGIN {
      SHOWN = 50
      WINDOW = 4096
      OVERLAP = 128
      LOOK_BACK = 3
      add_form("AKIA", "A-Z0-9", 16)
      add_form("ASIA", "A-Z0-9", 16)
      count = split("ghp_ gho_ ghu_ ghs_ ghr_ npm_", prefixes, " ")
      for (i = 1; i <= count; i++) add_form(prefixes[i], "A-Za-z0-9", 36)
      add_form("github_pat_", "A-Za-z0-9_", 50)
      add_form("glpat-", "A-Za-z0-9_-", 20)
      count = split("xoxa- xoxb- xoxp- xoxr- xoxs-", prefixes, " ")
      for (i = 1; i <= count; i++) add_form(prefixes[i], "A-Za-z0-9-", 10)
      add_form("hooks.slack.com/services/T", "A-Za-z0-9/", 20)
      add_form("AIza", "A-Za-z0-9_-", 35)
      add_form("sk-ant-", "A-Za-z0-9_-", 20)
      add_form("sk-proj-", "A-Za-z0-9_-", 20)
      add_form("sk-", "A-Za-z0-9", 40)
      add_form("sk_live_", "A-Za-z0-9", 16)
      add_form("rk_live_", "A-Za-z0-9", 16)
      escaped["a"] = "\007"; escaped["b"] = "\010"; escaped["t"] = "\t"; escaped["n"] = "\n"
      escaped["v"] = "\013"; escaped["f"] = "\014"; escaped["r"] = "\r"
      names = split(tolower(ENVIRON["PRIVATE_NAMES"]), name, "\n")
      if (has_secret(ENVIRON["BRANCH"])) report("secret - branch")
      if (has_name(ENVIRON["BRANCH"])) report("private-name - branch")
    }
    !in_diffs && substr($0, 1, 1) == "\001" {
      finish_message()
      if ($0 == "\001diffs") {
        in_diffs = 1
        sha = ""
        next
      }
      messages++
      sha = substr($0, 2, 12)
      next
    }
    !in_diffs {
      if (!message_secret) message_secret = has_secret($0)
      if (!message_name) message_name = has_name($0)
      next
    }
    old_left > 0 || new_left > 0 {
      first = substr($0, 1, 1)
      if (first == "+") {
        check_line(substr($0, 2))
        line++
        new_left--
      } else if (first == "-") {
        old_left--
      } else if (first == " " || first == "") {
        line++
        old_left--
        new_left--
      } else if (first != "\\") fail()
      next
    }
    $0 == "\001diffs" { fail() }
    /^@@ / {
      split($2, old, ",")
      split($3, new, ",")
      old_left = ($2 ~ /,/) ? old[2] + 0 : 1
      new_left = ($3 ~ /,/) ? new[2] + 0 : 1
      line = new[1] + 0
      next
    }
    /^\+\+\+ / {
      path = substr($0, 5)
      sub(/\t$/, "", path)
      path = substr(unquote(path), 3)
      check_path(path)
      next
    }
    /^:/ {
      fields = split($0, field, "\t")
      if (field[1] ~ / [ACR][0-9]*$/) check_new_path(unquote(field[fields]))
      next
    }
    /^commit / {
      if (substr($2, 1, 12) != sha) {
        flush()
        commits++
        sha = substr($2, 1, 12)
        parents = NF > 3 ? NF - 2 : 1
      }
      next
    }
    /^Binary files / { fail() }
    $0 == "finished" { finished = 1 }
    END {
      if (broken || old_left > 0 || new_left > 0) {
        print "broken"
        exit
      }
      flush()
      if (total > SHOWN) print "ほか " (total - SHOWN) " 件"
      print "end " messages + 0 " " commits + 0 " " finished + 0 " " total + 0
    }'
}

check() {
  local report word messages commits finished hits
  run_limited "$TIME_LIMIT" count_commits && [[ "$ANSWER" =~ ^[0-9]+$ ]] ||
    stop "調べる commit を数えられません。git fsck で repo が壊れていないか確かめてください"
  COUNT="$ANSWER"
  if [ "$COUNT" -eq 0 ] && [ "$UNPUSHED" -eq 0 ]; then
    stop "origin/main に無い commit が 1 つもありません。渡した sha が合っているか確かめてください"
  fi
  run_limited "$TIME_LIMIT" scan "$1" ||
    stop "commit の中身を読む途中で失敗しました。git fsck で repo が壊れていないか確かめてください"
  report="$ANSWER"
  read -r word messages commits finished hits <<<"${report##*"$NL"}"
  [ "$word $messages $commits $finished" = "end $COUNT $COUNT $((COUNT > 0))" ] && [[ "$hits" =~ ^[0-9]+$ ]] ||
    stop "commit の中身を最後まで読めませんでした。git fsck で repo が壊れていないか確かめてください"
  if [ "$hits" -gt 0 ]; then
    printf '%s\n' "${report%"$NL"*}"
    [ "$UNPUSHED" -eq 0 ] ||
      printf '手元が古いと、push 先にもうある行も出ます。git fetch %s の後で、やり直してください\n' "$(without_controls "$2")"
    exit 1
  fi
  [ "$HAS_LIST" -eq 1 ] || printf 'note: 固有名の一覧が無いので、秘密だけを調べました (%s)\n' "$(without_controls "$LIST")"
  echo ok
}

main() {
  local word sha base remote="" branch="" rc=0
  if [ "${1:-}" = --unpushed ]; then
    UNPUSHED=1
    shift
    [ $# -eq 3 ] || stop_usage "--unpushed の引数の数が違います"
    remote="$1"
    shift
  fi
  [ $# -eq 1 ] || [ $# -eq 2 ] || stop_usage "引数の数が違います"
  for word in ${remote:+"$remote"} "$@"; do
    case "$word" in '' | -*) stop_usage "空の引数か、- で始まる引数があります" ;; esac
  done
  if [ "$UNPUSHED" -eq 1 ]; then
    case "$remote" in '' | *['*?[\']*) stop_usage "remote 名が空か、* ? [ \\ のどれかを含んでいます" ;; esac
  fi

  find_list
  sha="$(resolve_commit "$1")" || stop "渡した sha は、この repo の commit ではありません"
  if [ $# -eq 2 ]; then
    branch="$2"
  else
    branch="$(git symbolic-ref --quiet --short HEAD 2>/dev/null)" || rc=$?
    [ "$rc" -le 1 ] || stop "今の枝の名前を読めません。枝名を 2 つ目の引数で渡してください"
  fi

  read_list
  if [ "$UNPUSHED" -eq 1 ]; then
    ADDRESS="$(git remote get-url --push --all "$remote" 2>/dev/null)" || ADDRESS=""
    [ "$HAS_LIST" -eq 1 ] || require_private
    ask_remote
    run_limited "$TIME_LIMIT" list_known_commits "$ANSWER" ||
      stop "push 先の枝が手元にあるか調べられません。git fsck で repo が壊れていないか確かめてください"
    RANGE="$sha$NL$ANSWER"
  else
    [ "$HAS_LIST" -eq 1 ] || stop_without_list ""
    base="$(resolve_commit refs/remotes/origin/main)" ||
      stop "origin/main が手元にありません。git fetch origin で取ってから、やり直してください"
    RANGE="$sha$NL^$base"
  fi
  check "$branch" "$remote"
}

{ main "$@"; exit; } </dev/null
