#!/usr/bin/env bash

_SHELL_SCAN_AWK='
BEGIN {
  SQ = "\047"; NL = "\001"; BLANK = " \t\n" NL; NESTING = 2
  NAME = "[A-Za-z0-9._/~+-]"
  SECRET_HINT = "\\.(env|key|netrc|npmrc|p[egf18]|ssh/)|id_(rsa|e[dc])|credentials"
  patterns = split(tolower(ENVIRON["SCAN_PATTERNS"]), PATTERN, "\n")
  for (n = 1; n <= patterns; n++) if (PATTERN[n] !~ /\/$/) PATTERN[n] = base(PATTERN[n])
  n = split("scripts\n.\n..\n*\n" tolower(ENVIRON["SCAN_FOLDERS"]), list, "\n")
  for (; n > 0; n--) FOLDER[base(list[n])] = 1
}
{ input = input (NR > 1 ? NL : "") $0 }
END {
  if (mode == "strip") { gsub(NL, " ", input); print strip(input); exit }
  if (mode == "words") {
    gsub(NL, " ", input); read_words(input)
    print opens, closes
    for (n = 1; n <= words; n++) {
      if (HOME_AT[n] && ENVIRON["HOME"] != "") WORD[n] = ENVIRON["HOME"] substr(WORD[n], 2)
      if (ROLE[n] == "arg") print "=" WORD[n]
    }
    exit
  }
  if (mode == "segments") {
    split_segments(input)
    for (n = 1; n <= segments; n++) { gsub(NL, " ", SEGMENT[n]); print SEGMENT[n] }
    exit
  }
  push(input, 0)
  while (done++ < queued) {
    split_segments(QUEUE[done])
    for (n = 1; n <= codes; n++) if (mode == "secret") scan_code(CODE[n])
    for (n = 1; n <= segments; n++) {
      read_words(SEGMENT[n])
      for (s = 1; s <= subs; s++) push(SUB[s], DEPTH[done])
      read_command()
      if (mode == "secret") secret_segment(DEPTH[done]); else write_segment(DEPTH[done])
    }
  }
}

function push(text, depth) { QUEUE[++queued] = text; DEPTH[queued] = depth }
function base(path) { sub(/^.*\//, "", path); return path }
function emit(kind, path, name,   record) {
  gsub(/[\t\001]/, " ", path)
  record = kind "\t" path (name == "" ? "" : "\t" name)
  if (!(record in SEEN)) { SEEN[record] = 1; print record }
}

function mark_start() { FROM[level] = length(current) + 1 }
function enter(state) { STATE[++level] = state; mark_start(); if (state == "quote") quotes++ }
function cut(   k) {
  sub(/^[ \t]+/, "", current); sub(/[ \t]+$/, "", current)
  if (current != "") SEGMENT[++segments] = current
  current = ""
  for (k = 1; k <= level; k++) FROM[k] = 1
}
function load_text(text,   k, m, n, part) {
  lines = split(text, LINE, NL)
  split("", LINE_AT); split("", JUMP); chars = 0
  for (k = 1; k <= lines; k++) {
    START[k] = chars + 1; LINE_AT[chars + 1] = k
    m = split(LINE[k], part, "")
    for (n = 1; n <= m; n++) T[++chars] = part[n]
    T[++chars] = "\n"
  }
  START[lines + 1] = chars + 1
  T[0] = "\n"; T[chars + 1] = ""; T[chars + 2] = ""
}
function split_segments(text,   k, m, n, part) {
  load_text(text)
  if (split_quoted()) return
  segments = codes = 0; current = ""
  for (k = 1; k <= lines; k++) {
    m = split(LINE[k], part, /[;&|]/)
    for (n = 1; n <= m; n++) { current = part[n]; cut() }
  }
}
function split_quoted(   i, c, d, before) {
  segments = codes = heredocs = quotes = 0
  current = ""; level = 1; STATE[1] = "plain"; FROM[1] = i = 1
  while (i <= chars) {
    if (i in JUMP) { i = JUMP[i]; continue }
    c = T[i]; d = T[i + 1]; before = T[i - 1]
    if (c == "\\") { if (d != "\n") current = current c d; i += 2; continue }
    if (STATE[level] == "quote") {
      current = current (c == "\n" ? NL : c)
      if (c == "\"") { level--; quotes-- }
      else if (c == "`") enter("tick")
      else if (c == "$" && d == "(") { current = current d; enter("plain"); i++ }
      i++; continue
    }
    if (c == SQ) {
      do { current = current (T[i] == "\n" ? NL : T[i]); i++ } while (i <= chars && T[i] != SQ)
      if (i > chars) return 0
    }
    if (c == "#" && index(BLANK ";&|()", before)) { while (T[i] != "\n") i++; continue }
    if (c == "<" && d == "<") {
      if (T[i + 2] == "<") { current = current "<<<"; i += 3 } else i = put_heredoc(i)
      continue
    }
    if (c == "\n") {
      if (heredocs) place_bodies(i)
      if (quotes) { current = current NL; mark_start() } else cut()
    } else if (index(";&|", c) && !(c == "&" && (before == ">" || before == "<" || d == ">")) && !(c == "|" && before == ">")) {
      if (quotes) { current = current c; mark_start() } else cut()
    } else {
      current = current c
      if (c == "\"") enter("quote")
      else if (c == "(") enter("plain")
      else if (c == ")" && level > 1 && STATE[level] == "plain") level--
      else if (c == "`") { if (STATE[level] == "tick") level--; else enter("tick") }
    }
    i++
  }
  cut()
  return quotes == 0
}
function put_heredoc(i,   j, k, c, quote, word, tabs, named) {
  j = i + 2
  if (T[j] == "-") { tabs = 1; j++ }
  while (T[j] == " " || T[j] == "\t") j++
  for (; j <= chars; j++) {
    c = T[j]
    if (c == "\n") break
    if (quote != "") { if (c == quote) quote = ""; else word = word c; continue }
    if (c == SQ || c == "\"") { quote = c; named = 1; continue }
    if (c == "\\") { word = word T[++j]; continue }
    if (index(" \t;&|<>()`", c)) break
    word = word c
  }
  if (quote != "" || (word == "" && !named)) { current = current "<<"; return i + 2 }
  heredocs++
  WORD_END[heredocs] = word; TABS[heredocs] = tabs
  read_words(substr(current, FROM[level])); read_command()
  RECEIVER[heredocs] = kind_of(command)
  for (k = i; k < j; k++) current = current T[k]
  return j
}
function place_bodies(i,   h, first, last, k, text) {
  first = (i + 1) in LINE_AT ? LINE_AT[i + 1] : lines + 1
  for (h = 1; h <= heredocs; h++) {
    for (last = first; last <= lines; last++) {
      text = LINE[last]
      if (TABS[h]) sub(/^\t+/, "", text)
      if (text == WORD_END[h]) break
    }
    if (last > lines) continue
    JUMP[START[RECEIVER[h] == "shell" ? last : first]] = START[last + 1]
    if (RECEIVER[h] == "code") {
      text = ""
      for (k = first; k < last; k++) text = text LINE[k] NL
      CODE[++codes] = text
    }
    first = last + 1
  }
  heredocs = 0
}
function kind_of(name) {
  if (name ~ /^(bash|sh|zsh)$/) return "shell"
  if (name ~ /^(python[0-9.]*|node|ruby|perl)$/) return "code"
}

function add(text) { opened = 1; word = word text; plain = plain text }
function end_word(last) {
  if (!opened) return
  WORD[++words] = word; PLAIN[words] = plain; ROLE[words] = role; LAST[words] = last
  HOME_AT[words] = from_home
  word = plain = ""; opened = from_home = 0; role = "arg"
}
function read_words(text,   i, c) {
  SOURCE = text
  size = split(text, C, ""); C[size + 1] = ""; C[size + 2] = ""
  words = subs = opened = from_home = broken = quoted = opens = closes = 0
  word = plain = ""; role = "arg"
  for (i = 1; i <= size;) {
    c = C[i]
    if (c == "\"") { quoted = !quoted; opened = 1; i++ }
    else if (c == "\\") { add((quoted && !index("$`\"\\", C[i + 1]) ? c : "") C[i + 1]); i += 2 }
    else if (c == "`") i = read_sub(i, 1, "`")
    else if (c == "$" && C[i + 1] == "(") i = read_sub(i, 2, ")")
    else if (quoted) { add(c); i++ }
    else if (c == SQ) i = read_single(i)
    else if (c == "(" && C[i + 1] == ")") { word = plain = ""; opened = from_home = 0; opens++; closes++; i += 2 }
    else if (index(BLANK "()", c)) { end_word(i - 1); opens += c == "("; closes += c == ")"; i++ }
    else if (c == "<" || c == ">" || (c == "&" && C[i + 1] == ">")) i = read_redirect(i)
    else { if (c == "~" && !opened && C[i + 1] == "/") from_home = 1; add(c); i++ }
  }
  end_word(size)
  if (broken || quoted) { gsub(/\\?["\047]/, "", text); read_words(text); broken = 1 }
}
function read_single(i,   n) {
  n = index(substr(SOURCE, i + 1), SQ)
  if (!n) { broken = 1; return size + 1 }
  add(substr(SOURCE, i + 1, n - 1))
  return i + n + 1
}
function read_sub(i, skip, closer,   last) {
  last = find_closer(i + skip, closer)
  if (last > size && mode == "words") { if (!quoted) end_word(i - 1); return i + 1 }
  SUB[++subs] = substr(SOURCE, i + skip, last - i - skip)
  word = word substr(SOURCE, i, last - i + 1); plain = plain "$"; opened = 1
  return last + 1
}
function find_closer(i, closer,   c) {
  while (i <= size) {
    c = C[i]
    if (c == closer) return i
    if (c == "\\") i++
    else if (c == "`") i = find_closer(i + 1, c)
    else if (c == "$" && C[i + 1] == "(") i = find_closer(i + 2, ")")
    else if (closer != "\"" && c == SQ) i += index(substr(SOURCE, i + 1), SQ)
    else if (closer != "\"" && (c == "\"" || c == "(")) i = find_closer(i + 1, c == "(" ? ")" : c)
    i++
  }
  return size + 1
}
function read_redirect(i,   c, d) {
  c = C[i]; d = C[i + 1]
  if (d == "(") return read_sub(i, 2, ")")
  if (word ~ /^[0-9]+$/) { word = plain = ""; opened = 0 } else end_word(i - 1)
  if (c == "<" && d != ">") {
    role = "read"
    while (C[i] == "<") i++
    return C[i] == "&" || C[i] == "-" ? i + 1 : i
  }
  role = "write"
  while (index("<>&|", C[i]) && C[i] != "") i++
  return i
}

function read_command(   k) {
  at = command_at()
  command = at <= words ? base(WORD[at]) : ""
  args = 0; split("", ARG)
  for (k = at + 1; k <= words; k++) if (ROLE[k] == "arg") { ARG[++args] = WORD[k]; ARG_AT[args] = k }
}
function command_at(   k, name, option) {
  k = 1
  while (k <= words) {
    name = base(WORD[k])
    if (ROLE[k] != "arg" || WORD[k] ~ /^([A-Za-z_][A-Za-z0-9_]*\+?=|(!|[{]|then|do|else|elif|if|while|until)$)/) { k++; continue }
    if (name !~ /^(env|command|exec|nohup|time|sudo|timeout|nice|noglob)$/) return k
    if (name == "command" && WORD[k + 1] ~ /^-[vV]/ && k < words) return k
    for (k++; k <= words && WORD[k] ~ /^-/; k++) {
      option = name " " WORD[k]
      if (option ~ /^(env (-[uC]|--unset|--chdir)|sudo -[ugCDRThpr]|exec -a|timeout (-[sk]|--signal|--kill-after)|nice (-n|--adjustment))$/) k++
    }
    if (name == "timeout") k++
  }
  return k
}
function strip(text,   k) {
  read_words(text)
  k = command_at()
  if (k <= words) {
    text = WORD[k] ~ /[$`]/ ? WORD[k] : base(WORD[k])
    return text substr(SOURCE, LAST[k] + 1)
  }
  if (words && WORD[words] ~ /^[A-Za-z_][A-Za-z0-9_]*=(\$\(|`)/) return strip(SUB[subs])
  return ""
}
function git_verb(   k) {
  for (k = 1; k <= args && ARG[k] ~ /^-/; k++) if (ARG[k] ~ /^(-C|-c|--git-dir|--work-tree|--namespace|--config-env)$/) k++
  return k
}
function shell_code_at(   k) {
  if (kind_of(command) != "shell") return 0
  for (k = 1; k < args; k++) if (ARG[k] ~ /^-[A-Za-z]*c[A-Za-z]*$/) return k + 1
  return 0
}
function args_from(k,   text) { for (; k <= args; k++) text = text " " ARG[k]; return text }

function secret_segment(depth,   k, code) {
  split("", USE)
  k = git_verb()
  if (command == "git" && ARG[k] == "commit") mark(k + 1, "^(--message|-[apsvqenzio]*m)$", "^(--message=|-[apsvqenzio]*m)", "message")
  if (command == "gh") mark(1, "^(--body|--title|-b|-t)$", "^--(body|title)=", "message")
  if (command == "gh") mark(1, "^(--jq|-q)$", "^(--jq=|-q)", "jq")
  if (kind_of(command) == "code") mark(1, "^(-[A-Za-z0-9]*[ceEp]|--eval|--print)$", "^$", "code")
  code = shell_code_at()
  if (code && depth < NESTING && !broken) { USE[ARG_AT[code]] = "shell"; push(ARG[code], depth + 1) }
  for (k = 1; k <= words; k++) {
    if (USE[k] == "shell" || (USE[k] == "message" && WORD[k] !~ /\$\(|`/)) continue
    if (USE[k] == "code") scan_code(PLAIN[k])
    else {
      if (USE[k] == "jq") sub(/^-q/, "", PLAIN[k])
      scan_names(PLAIN[k], USE[k] == "jq" || command ~ /^(jq|yq)$/ ? "jq" : "")
    }
  }
}
function mark(k, before_value, with_value, use) {
  for (; k <= args && ARG[k] != "--"; k++) {
    if (ARG[k] ~ before_value) USE[ARG_AT[++k]] = use
    else if (ARG[k] ~ with_value) USE[ARG_AT[k]] = use
  }
}
function scan_names(text, language,   k, n, part, name) {
  if (tolower(text) !~ SECRET_HINT) return
  n = split(text, part, "[^" substr(NAME, 2) "+")
  for (k = 1; k <= n; k++) {
    name = tolower(part[k])
    if (name !~ SECRET_HINT) continue
    if (language == "jq" && name ~ /^\.([^\/]*\.)?key$/) continue
    if (language == "code" && name ~ /\.key$/) continue
    emit("secret", part[k])
  }
}
function scan_code(text,   k, n, part) {
  scan_names(text, "code")
  n = split(text, part, /\\?["\047`]/)
  for (k = 2; k < n; k++) if (tolower(part[k]) ~ /\.key$/ && part[k] ~ ("^" NAME "+$")) emit("secret", part[k])
}

function write_segment(depth,   k, code) {
  for (k = 1; k <= words; k++) if (ROLE[k] == "write") file(WORD[k])
  if (command ~ /^(tee|truncate|unlink)$/) files(1, 0)
  else if (command == "rm") files(1, 1)
  else if (command ~ /^(cp|install|ln|rsync|mv)$/) copy(1, command)
  else if (command == "sed") edited("^(-[nErsuz]*[iI]|--in-place)", "^(-[nErsuz]*[ef]|--expression|--file)", 1)
  else if (command == "perl") edited("^-[0-9acFlnpstuwWX]*i", "^-[0-9acFilnpstuwWX]*[eE]$", 0)
  else if (command == "dd") { for (k = 1; k <= args; k++) if (sub(/^of=/, "", ARG[k])) file(ARG[k]) }
  else if (command == "git") {
    k = git_verb()
    if (ARG[k] ~ /^(checkout|restore|rm)$/ && !only_unstages(k)) files(k + 1, 1)
    if (ARG[k] == "mv") copy(k + 1, "mv")
  }
  if (depth >= NESTING) return
  if (command == "eval") push(args_from(1), depth + 1)
  code = shell_code_at()
  if (code) push(broken ? args_from(code) : ARG[code], depth + 1)
}
function only_unstages(k,   staged) {
  if (ARG[k] != "restore") return 0
  for (k++; k <= args && ARG[k] != "--"; k++) {
    if (ARG[k] ~ /^(--worktree|-[A-Za-z]*W[A-Za-z]*)$/) return 0
    if (ARG[k] ~ /^(--staged|-[A-Za-z]*S[A-Za-z]*)$/) staged = 1
  }
  return staged
}
function may_protect(path,   k) {
  path = tolower(path)
  if (path ~ SECRET_HINT) return 1
  for (k = 1; k <= patterns; k++) if (index(path, PATTERN[k])) return 1
  return 0
}
function file(path) { if (may_protect(path)) emit("file", path) }
function folder(path,   name) {
  name = tolower(path)
  sub(/[\/ \t]+$/, "", name); sub(/\/+[^\/]*[*?][^\/]*$/, "", name)
  if (base(name) in FOLDER) emit("folder", path)
}
function files(k, whole) {
  for (; k <= args; k++) if (ARG[k] !~ /^-/) { file(ARG[k]); if (whole) folder(ARG[k]) }
}
function edited(in_place, script, script_first,   k, found, seen) {
  for (k = 1; k <= args; k++) {
    if (ARG[k] ~ in_place) found = 1
    if (ARG[k] ~ script) {
      script_first = 0
      if (ARG[k] ~ /^-[A-Za-z0-9]*[efE]$/) ARG[++k] = ""
    }
  }
  if (!found) return
  for (k = 1; k <= args; k++) {
    if (ARG[k] ~ /^-/ || ARG[k] == "") continue
    if (script_first && !seen) seen = 1
    else file(ARG[k])
  }
}
function copy(k, name,   n, from, target, is_folder, joined) {
  for (; k <= args; k++) {
    if (name != "rsync" && ARG[k] ~ /^(-t|--target-directory)$/) target = ARG[++k]
    else if (sub(/^--target-directory=/, "", ARG[k])) target = ARG[k]
    else if (name == "install" && ARG[k] ~ /^-[mog]$/) k++
    else if (name == "rsync" && ARG[k] ~ /^(-[ef]|--rsh|--filter|--(in|ex)clude(-from)?|--files-from)$/) k++
    else if (ARG[k] !~ /^-/) from[++n] = ARG[k]
  }
  if (target == "" && n == 1 && name == "ln") target = "."
  is_folder = target != ""
  if (!is_folder && n > 1) { target = from[n--]; file(target); is_folder = n > 1 || target ~ /\/$/ }
  sub(/\/+$/, "", target)
  for (k = 1; k <= n; k++) {
    if (name == "mv") { file(from[k]); folder(from[k]) }
    if (gives_contents(from[k], name)) folder(target)
    joined = from[k]
    sub(/\/+$/, "", joined)
    joined = target "/" base(joined)
    if (is_folder) { file(joined); folder(joined) }
    else if (may_protect(joined) || base(joined) in FOLDER) emit("into", target, base(joined))
  }
}
function gives_contents(path, name) {
  return path ~ /(^|\/)\.\/*$/ || base(path) ~ /[*?]/ || (name ~ /^(cp|rsync)$/ && path ~ /\/$/)
}
'

_shell_scan() {
  local IFS=$'\n'
  printf '%s\n' "$2" | SCAN_PATTERNS="${PROTECTED_PATTERNS[*]}" SCAN_FOLDERS="${PROTECTED_FOLDERS[*]}" \
    LC_ALL=C awk -v mode="$1" "$_SHELL_SCAN_AWK"
}

_first_guarded() {
  local found kind path name
  found="$(_shell_scan "$1" "$2")" || return 2
  while IFS=$'\t' read -r kind path name; do
    case "$kind" in
      secret) is_secret_path "$path" || continue ;;
      file) is_protected_path "$path" || continue ;;
      folder) holds_protected_path "$path" || continue ;;
      into)
        [ -d "$path" ] || holds_protected_path "$path" || continue
        path="$path/$name"
        is_protected_path "$path" || holds_protected_path "$path" || continue
        ;;
      *) continue ;;
    esac
    printf '%s' "$path"
    return 0
  done < <(printf '%s\n' "$found")
  return 1
}

shell_segments() { _shell_scan segments "$1"; }
segment_words() { _shell_scan words "$1"; }
strip_command_prefix() { _shell_scan strip "$1"; }
scan_secret_ref() { _first_guarded secret "$1"; }
scan_guarded_write() { _first_guarded write "$1"; }
