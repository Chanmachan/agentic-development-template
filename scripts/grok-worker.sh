#!/usr/bin/env bash
set -uo pipefail

MODEL=composer-2.5
AUXILIARY_LIMIT=1200
GUARD_PLACES=(.claude/hooks .codex/hooks .cursor/hooks scripts/lib scripts/check.sh scripts/verify.sh scripts/check-push.sh scripts/grok-worker.sh)
HOOK_FILES=(protect-config.sh git-guard.sh protect-shell.sh stop-check.sh)
LOCAL_CONFIG=(.claude/settings.local.json .grok CLAUDE.local.md .envrc)
SECRET_FORMS=(
  .env '.env.*' .aws/credentials '.aws/credentials.*' '.ssh/id_*'
  '*.pem' '*.key' '*.p8' '*.p12' '*.pfx'
  id_rsa id_ed25519 id_ecdsa credentials.json .pgpass .netrc .npmrc
)

RESOLVE_PL='
my @todo = split m{/+}, $ARGV[0];
my ($cur, $links) = ("", 0);
while (@todo) {
  my $seg = shift @todo;
  next if $seg eq "" || $seg eq ".";
  if ($seg eq "..") { $cur =~ s{/[^/]*\z}{}; next }
  my $next = "$cur/$seg";
  if (-l $next) {
    exit 1 if ++$links > 64;
    my $target = readlink $next;
    $cur = "" if $target =~ m{^/};
    unshift @todo, split m{/+}, $target;
    next;
  }
  $cur = $next;
}
print $cur eq "" ? "/" : $cur;
'

RUNNER_PL='
use POSIX ();
use Time::HiRes qw(time);
my ($limit, $state, $left, $dir, @cmd) = @ARGV;
my $stop = "";
$SIG{$_} = sub { $stop ||= "interrupted" } for qw(TERM INT HUP);
my $pid = fork;
exit 126 unless defined $pid;
if (!$pid) {
  $SIG{$_} = "DEFAULT" for qw(TERM INT HUP QUIT);
  setpgrp 0, 0;
  chdir $dir or POSIX::_exit(126);
  delete @ENV{qw(_ PWD OLDPWD SHLVL)};
  { no warnings; exec { $cmd[0] } @cmd; }
  POSIX::_exit(127);
}
setpgrp $pid, $pid;
my ($status, $end, $nap) = (undef, time + $limit, 0.002);
my $reap = sub {
  $status = $? if !defined $status && waitpid($pid, POSIX::WNOHANG()) == $pid;
};
while (1) {
  $reap->();
  last if defined $status;
  $stop ||= "timeout" if time >= $end;
  last if $stop;
  select undef, undef, undef, $nap;
  $nap = $nap < 0.05 ? $nap * 1.3 : 0.05;
}
my $note = sub {
  open my $fh, ">", $_[0] or return;
  print $fh $_[1];
  close $fh;
};
my $gone = sub {
  for (1 .. $_[0]) {
    $reap->();
    return 1 if defined $status && !kill 0, -$pid;
    select undef, undef, undef, 0.05;
  }
  return 0;
};
if ($stop || !$gone->(10)) {
  $note->($left, "left") if !$stop;
  kill "TERM", -$pid;
  if (!$gone->(40)) {
    kill "KILL", -$pid;
    if (!defined $status) { waitpid $pid, 0; $status = $?; }
    $gone->(40);
  }
}
$note->($state, $stop) if $stop;
exit(($status & 127) ? 128 + ($status & 127) : $status >> 8);
'

CONTENT_PL='
use Digest::SHA;
sub content {
  my $sha = Digest::SHA->new(256);
  return eval { $sha->addfile($_[0], "b"); 1 } ? $sha->hexdigest : "unreadable";
}
'

SNAPSHOT_PL="$CONTENT_PL"'
use File::Find;
my @rows;
sub state_of {
  my ($path, $follow) = @_;
  my $link = -l $path ? "link:" . readlink($path) . ":" : "";
  return $link if $link && !$follow;
  return $link . content($path) if -f $path;
  return $link . (-d $path ? "dir" : -e _ ? "other" : "missing");
}
while (@ARGV) {
  my ($format, $base) = splice @ARGV, 0, 2;
  while (@ARGV) {
    my $name = shift @ARGV;
    last if $name eq "--";
    my $add = sub { push @rows, [sprintf($format, $_[0]), $_[1]] };
    my $top = $name eq "." ? $base : "$base/$name";
    next unless -l $top || -e $top;
    $add->($name, state_of($top, 1)) unless -d $top && !-l $top;
    next unless -d $top;
    find({ no_chdir => 1, wanted => sub {
      my $rel = substr $File::Find::name, length("$top/");
      return if $File::Find::name eq "$top/" || (-d $_ && !-l $_);
      $rel =~ s{^/+}{};
      $add->($name eq "." ? $rel : "$name/$rel", state_of($_, 0));
    } }, "$top/");
  }
}
print map { "$_->[0]\0$_->[1]\0" } sort { $a->[0] cmp $b->[0] } @rows;
close STDOUT or die;
'

SNAPDIFF_PL='
my @side;
for my $file (@ARGV) {
  open my $fh, "<", $file or die;
  local $/;
  my @f = split /\0/, scalar(<$fh>) // "";
  push @side, { @f };
}
my %all = (%{ $side[0] }, %{ $side[1] });
for (sort keys %all) {
  print "$_\0" if ($side[0]{$_} // "") ne ($side[1]{$_} // "");
}
close STDOUT or die;
'

IGNORES_PL="$CONTENT_PL"'
my $top = shift;
local $/ = "\0";
while (my $name = <STDIN>) {
  chomp $name;
  print "$name\0", content("$top/$name"), "\0";
}
close STDOUT or die;
'

HIDDEN_PL="$CONTENT_PL"'
my ($top, @files) = @ARGV;
my ($before, $tracked, $rules) = map {
  open my $fh, "<", $_ or die;
  local $/;
  [split /\0/, scalar(<$fh>) // ""];
} @files;
my %before = @$before;
my %hidden;
while (my ($source, $line, $rule, $name) = splice @$rules, 0, 4) {
  next if $source =~ m{\A(?:/|\.\./)} || $source !~ m{(?:\A|/)\.gitignore\z};
  $name =~ s{\A\./}{};
  $hidden{$source} ||= [];
  push @{ $hidden{$source} }, $name if $name ne $source;
}
for my $source (sort keys %hidden) {
  next if ($before{$source} // "") eq content("$top/$source");
  my $folder = substr $source, 0, -length ".gitignore";
  my $kind = (grep { index($_, $folder) == 0 } @$tracked) ? "out-of-scope" : "hidden-files";
  my @names = sort @{ $hidden{$source} };
  my $text = sprintf "%s hides %d file%s from git", $source, scalar @names, @names == 1 ? "" : "s";
  $text .= ": " . join ", ", grep { defined } @names[0 .. 2] if @names;
  print "$source\0$kind\0$text\0";
}
close STDOUT or die;
'

CONFIG_PL='
use Digest::SHA qw(sha256_hex);
my ($hooks_path, %file) = @ARGV;
local $/;
my @f = split /\0/, scalar(<STDIN>) // "", -1;
pop @f;
my (%entries, $last);
while (my ($scope, $entry) = splice @f, 0, 2) {
  next if $scope eq "command";
  my ($name) = $entry =~ /\A([^\n]*)/;
  $last = substr $entry, length($name) + 1 if $name eq "core.hookspath";
  my $exempt = $name =~ /\A(?:(?:branch|remote)\.|core\.hookspath\z)/;
  $name =~ s{://.*@}{://***@};
  push @{ $entries{$exempt ? "git-config-changed: branch.*, remote.* or core.hooksPath" : "git-config: $name"} }, $entry;
}
open my $fh, ">", $hooks_path or die;
print $fh $last // "";
close $fh or die;
print "$_\0", sha256_hex(pack "(N/a*)*", @{ $entries{$_} }), "\0" for sort keys %entries;
for (sort keys %file) {
  my $sha = Digest::SHA->new(256);
  my $state = !-e $file{$_} ? "missing" : !-f _ ? "other"
    : eval { $sha->addfile($file{$_}, "b"); 1 } ? $sha->hexdigest : "unreadable";
  print "git-config: the contents of $_\0$state\0";
}
close STDOUT or die;
'

SHOWN_JQ='def shown: gsub("\\s+"; " ") | gsub("[\\p{Cc}\\p{Cf}]"; "");'

INSPECT_JQ='
def runs($file): (.target // "") as $target
  | ["$CLAUDE_PROJECT_DIR", "${CLAUDE_PROJECT_DIR}", "${CLAUDE_PROJECT_DIR:-.}", (.source.path | rtrimstr("/.claude"))]
  | any(.[]; . as $root | any("bash ", "/bin/bash ", "/usr/bin/env bash ";
      $target == . + "\"" + $root + "/.claude/hooks/" + $file + "\""
      or $target == . + "\"" + $root + "\"/.claude/hooks/" + $file));
def ours($event; $file): [.hooks[]?
  | select(.source.type == "project" and .compatibilityStatus == "enabled" and .event == $event)
  | select(.source.path as $p | $sources | index([$p]) != null)
  | select(runs($file))];
def covers($names): (.matcher // "") | split("|") | . as $m | all($names[]; . as $n | $m | index([$n]) != null);
if .projectTrusted != true then "the project is not trusted"
elif any(ours("pre_tool_use"; "protect-config.sh")[]; covers(["Write", "Edit", "Delete"])) | not
then "protect-config.sh is not wired to Write, Edit and Delete"
elif any(ours("pre_tool_use"; "git-guard.sh")[]; covers(["Bash"])) | not
then "git-guard.sh is not wired to Bash"
elif any(ours("pre_tool_use"; "protect-shell.sh")[]; covers(["Bash"])) | not
then "protect-shell.sh is not wired to Bash"
elif ours("stop"; "stop-check.sh") | length == 0
then "stop-check.sh is not wired to stop"
else "ok" end
'

ANALYZE_JQ='
def refusal: .is_error == true and (
  (try (.content | fromjson) catch null)
  | if type == "array" then (try .[0].content.text catch null) else null end
  | type == "string" and (. == "Permission denied" or startswith("Denied by permission policy")
    or startswith("No user is available to approve this command")
    or (startswith("Write permission denied: ") and contains(": Denied by permission policy"))));
def value: "(?:\"(?:[^\"\\\\]|\\\\.)*\"|\u0027[^\u0027]*\u0027|\\\\.|[^\\s\"\u0027\\\\])+";
def git_re: "(?<![\\w.-])git[\"\u0027]?[ \\t]+(?:(?:(?:-[Cc]|--git-dir|--work-tree|--namespace|--config-env)[ \\t]+"
  + value + "|(?!(?:-[Cc]|--git-dir|--work-tree|--namespace|--config-env)[ \\t])-" + value
  + ")[ \\t]+)*[\"\u0027]?(?:stash|checkout|restore|reset|clean|push|switch|update-ref|update-index)(?![\\w-])";
def gh_re: "(?:^|[;&|(\\n`]|-[a-z]*c[ \\t]+[\"\u0027])[ \\t]*(?:(?:\\w+=" + value
  + "|command|exec|then|do|else|if|while|until|elif|!|\\{"
  + "|(?:env|time|xargs|sudo|nohup)(?:[ \\t]+(?:-[^\\s;&|]+|\\d+|\\{\\}))*)[ \\t]+)*[\"\u0027]?(?:[^\\s;&|()\"\u0027=]*/)?gh(?=[\\s;&|)\"\u0027`]|$)";
def forbidden: (gsub("\\\\\\n"; " "), gsub("\\\\\\n"; "")) | (., gsub("\\\\(?<q>[\"\u0027])"; .q)) | test(git_re) or test(gh_re);
def oneline: tostring | gsub("\\s+"; " ") | .[0:300];
def target: .input | if type != "object" then tostring
  else (.command // .file_path // .path // .target_file // tostring) end;

[inputs | select(test("\\S")) | (try {line: fromjson} catch {bad: true})] as $rows
| [$rows[].line | objects] as $lines
| [$lines[] | .message? | objects | .content | arrays | .[] | objects] as $items
| [$items[] | select(.type == "tool_use")] as $uses
| ($items | map(select(.type == "tool_result")) | group_by(.tool_use_id)
   | map({id: .[0].tool_use_id, refused: all(.[]; refusal)})) as $results
| def refused: .id as $id | $id != null and any($results[]; .id == $id and .refused);
{
  bad_lines: ([$rows[] | select(.bad)] | length),
  result: ([$lines[] | select(.type == "result")] | last),
  results: ([$lines[] | select(.type == "result")] | length),
  models: ([$lines[] | select(.type == "result") | .modelUsage | objects | keys] | if . == [] then null else add | unique end),
  forbidden: [$uses[] | select((.input | objects | .command | strings | any(forbidden; .)) and (refused | not))
    | .input.command | oneline],
  writes: [$uses[] | select(refused | not)
    | if .name == "write" or .name == "search_replace" then .input.file_path
      elif .name == "Delete" then .input.path
      else empty end | if type == "string" then . else "" end],
  refused: [$results[] | select(.refused) | .id as $id
    | ([$uses[] | select(.id == $id)] | first) as $use
    | if $use then "\($use.name) \($use | target | oneline)" else "unknown operation" end]
}
'

usage() {
  [ $# -gt 0 ] && printf 'grok-worker: %s\n' "$1" >&2
  printf '%s\n' "usage: grok-worker.sh --worktree <dir> --brief <file> --allow <path> [--allow <path>...] --check '<command>' [--max-turns N] [--timeout seconds] [--out <dir>]" >&2
  exit 2
}

refuse() {
  printf 'preflight-%s: %s\n' "$1" "$2" >&2
  exit 2
}

resolve() {
  case "$1" in
    /*) perl -e "$RESOLVE_PL" -- "$1" ;;
    *) perl -e "$RESOLVE_PL" -- "$(pwd -P)/$1" ;;
  esac
}

is_within() {
  case "$1/" in "${2%/}/"*) return 0 ;; esac
  return 1
}

git_path() {
  local dir
  dir="$(quiet_git -C "$1" rev-parse "$2" 2>/dev/null)" || return 1
  (cd "$1" && cd "$dir" && pwd -P)
}

is_guard_place() {
  local path place
  path="$(printf '%s' "${1%/}" | tr '[:upper:]' '[:lower:]')"
  for place in "${GUARD_PLACES[@]}"; do
    is_within "$path" "$place" && return 0
  done
  return 1
}

has_rule_characters() {
  case "$1" in *[]\*\?\[{}\(\),]*) return 0 ;; esac
  return 1
}

quiet_git() {
  git --no-replace-objects -c core.fsmonitor=false -c core.hooksPath=/dev/null "$@"
}

list_hidden() {
  quiet_git -C "$WT" ls-files -v -z >"$WORK/index" &&
    perl -0 -ne 'print "$2\0" if /^([a-z]|S) (.*)\0/s' "$WORK/index" >"$WORK/hidden"
}

require_clean() {
  local state
  state="$(quiet_git -C "$WT" status --porcelain --untracked-files=all --ignore-submodules=none)" || refuse "$1" "git status failed"
  [ -z "$state" ] || refuse "$1" "the worktree is not clean: $(printf '%s' "$state" | head -3 | tr '\n' ' ')"
  list_hidden || refuse "$1" "git ls-files failed"
  [ ! -s "$WORK/hidden" ] ||
    refuse "$1" "files are marked assume-unchanged or skip-worktree: $(jq -nr --rawfile hidden "$WORK/hidden" \
      "$SHOWN_JQ"' $hidden | split("\u0000")[:-1][:3] | map(shown) | join(" ")')"
}

run_limited() {
  local label="$1" limit="$2" out="$3" err="$4" rc=0
  shift 4
  rm -f "$WORK/stopped" "$WORK/leftover"
  perl -e "$RUNNER_PL" -- "$limit" "$WORK/stopped" "$WORK/leftover" "$WT" "$@" </dev/null >"$out" 2>"$err" &
  RUNNER=$!
  trap 'kill -TERM "$RUNNER" 2>/dev/null' INT TERM HUP
  wait "$RUNNER"
  rc=$?
  while kill -0 "$RUNNER" 2>/dev/null; do
    wait "$RUNNER"
    rc=$?
  done
  trap - INT TERM HUP
  STOPPED="$(cat "$WORK/stopped" 2>/dev/null)"
  [ ! -e "$WORK/leftover" ] || notice leftover-process "$label left processes running, they were stopped"
  return "$rc"
}

parse_args() {
  WT="" BRIEF="" CHECK="" MAX_TURNS=60 TIMEOUT=1200 OUT="" ALLOW=()
  while [ $# -gt 0 ]; do
    case "$1" in
      --worktree | --brief | --allow | --check | --max-turns | --timeout | --out)
        [ $# -ge 2 ] || usage "$1 needs a value"
        ;;
      *) usage "unknown argument: $1" ;;
    esac
    case "$1" in
      --worktree) WT="$2" ;;
      --brief) BRIEF="$2" ;;
      --allow) ALLOW+=("$2") ;;
      --check) CHECK="$2" ;;
      --max-turns) MAX_TURNS="$2" ;;
      --timeout) TIMEOUT="$2" ;;
      --out) OUT="$2" ;;
    esac
    shift 2
  done
  [ -n "$WT" ] || usage "--worktree is required"
  [ -n "$BRIEF" ] || usage "--brief is required"
  [ "${#ALLOW[@]}" -gt 0 ] || usage "--allow is required"
  [ -n "$CHECK" ] || usage "--check is required"
  local number
  for number in "$MAX_TURNS" "$TIMEOUT"; do
    case "$number" in
      '' | 0* | *[!0-9]*) usage "--max-turns and --timeout take a positive integer" ;;
    esac
  done
}

preflight_path() {
  case ":${PATH:-}:" in *:[!/]*) refuse 1 "PATH has an entry that is not an absolute path" ;; esac
}

narrow_environment() {
  local name allowed=()
  if [ "${GROK_WORKER_NARROWED:-}" = "$$" ]; then
    unset GROK_WORKER_NARROWED
    return
  fi
  for name in HOME PATH USER LOGNAME TERM LANG TMPDIR SHELL; do
    [ -n "${!name+set}" ] && allowed+=("$name=${!name}")
  done
  [ -z "${XDG_CONFIG_HOME:-}" ] || allowed+=("XDG_CONFIG_HOME=$XDG_CONFIG_HOME")
  exec env -i ${allowed[@]+"${allowed[@]}"} GROK_FOLDER_TRUST=0 GROK_DISABLE_AUTOUPDATER=1 HOOK_PROFILE=standard GUARD_ASK=never \
    GROK_WORKER_NARROWED="$$" "$BASH" "${BASH_SOURCE[0]}" "$@"
}

preflight_worktree() {
  local top common own line other
  [ -d "$WT" ] || refuse 1 "no such worktree: $WT"
  WT="$(cd "$WT" && pwd -P)" || refuse 1 "cannot enter the worktree"
  top="$(quiet_git -C "$WT" rev-parse --show-toplevel 2>/dev/null)" || refuse 1 "not a git worktree: $WT"
  [ "$(resolve "$top")" = "$WT" ] || refuse 1 "not the top of a worktree: $WT"
  common="$(git_path "$WT" --git-common-dir)" || refuse 1 "cannot find the repository of $WT"
  [ "$common" = "$(git_path "$SELF_ROOT" --git-common-dir)" ] || refuse 1 "the worktree belongs to another repository"
  [ "$WT" != "$SELF_ROOT" ] || refuse 1 "the worktree is this script's own checkout"
  own="$(git_path "$WT" --git-dir)" || refuse 1 "cannot find the git directory of $WT"
  [ "$own" != "$common" ] || refuse 1 "the target is the main checkout, not a linked worktree: $WT"
  COMMON_DIR="$common"
  OWN_DIR="$own"

  quiet_git -C "$WT" worktree list --porcelain >"$WORK/worktrees" || refuse 1 "git worktree list failed"
  OTHERS=()
  while IFS= read -r line; do
    case "$line" in "worktree "*) ;; *) continue ;; esac
    other="$(resolve "${line#worktree }")" || refuse 1 "cannot resolve ${line#worktree }"
    [ "$other" = "$WT" ] && continue
    is_within "$WT" "$other" && refuse 1 "the worktree is inside another worktree: $other"
    OTHERS+=("$other")
  done <"$WORK/worktrees"

  BRANCH="$(quiet_git -C "$WT" symbolic-ref -q HEAD)" || refuse 2 "HEAD is detached"
  case "$BRANCH" in refs/heads/main | refs/heads/master) refuse 2 "the branch is ${BRANCH#refs/heads/}" ;; esac
  require_clean 3
}

preflight_allow() {
  local entry
  [ -r "$SELF_ROOT/scripts/lib/protected.sh" ] || refuse 4 "cannot read scripts/lib/protected.sh"
  # shellcheck disable=SC1091
  source "$SELF_ROOT/scripts/lib/protected.sh" || refuse 4 "cannot load scripts/lib/protected.sh"
  declare -F is_protected_path >/dev/null || refuse 4 "scripts/lib/protected.sh has no is_protected_path"
  for entry in "${ALLOW[@]}"; do
    case "$entry" in
      '') refuse 4 "--allow is empty" ;;
      /*) refuse 4 "--allow must be relative to the repository: $entry" ;;
      *[]\*\?\[{}]*) refuse 4 "--allow does not take patterns: $entry" ;;
    esac
    case "/$entry/" in
      *..* | */./*) refuse 4 "--allow must not contain . or .. : $entry" ;;
    esac
    case "$entry" in *//*) refuse 4 "--allow must not contain // : $entry" ;; esac
    case "$(printf '%s' "$entry" | tr '[:upper:]' '[:lower:]')" in
      .git | .git/*) refuse 4 "--allow must not name .git: $entry" ;;
    esac
    is_guard_place "$entry" && refuse 4 "--allow names a guard: $entry"
    is_protected_path "$entry" && refuse 4 "--allow names a protected path: $entry"
    case "$entry" in
      */) ;;
      *) [ ! -d "$WT/$entry" ] || refuse 4 "--allow names a directory, end it with / : $entry" ;;
    esac
  done
  return 0
}

preflight_files() {
  local name
  { [ -f "$BRIEF" ] && [ -r "$BRIEF" ]; } || refuse 5 "cannot read the brief: $BRIEF"
  BRIEF="$(resolve "$BRIEF")" || refuse 5 "cannot resolve the brief"
  if [ -z "$OUT" ]; then
    OUT="$(mktemp -d "${TMPDIR:-/tmp}/grok-worker.XXXXXX")" || refuse 5 "cannot create the out directory"
  fi
  OUT="$(resolve "$OUT")" || refuse 5 "cannot resolve the out directory"
  is_within "$OUT" "$WT" && refuse 5 "the out directory is inside the worktree: $OUT"
  is_within "$OUT" "$SELF_ROOT" && refuse 5 "the out directory is inside this script's checkout: $OUT"
  TASKS="$(resolve "$WT/tasks")" || refuse 5 "cannot resolve tasks/"
  is_within "$OUT" "$TASKS" && refuse 5 "the out directory is inside tasks/: $OUT"
  mkdir -p "$OUT" || refuse 5 "cannot create the out directory: $OUT"
  for name in run.jsonl run.err summary.json tasks-before; do
    [ ! -e "$OUT/$name" ] || refuse 5 "the out directory already holds $name: $OUT"
  done
}

build_denies() {
  local form path word paths
  DENIES=()
  for form in "${SECRET_FORMS[@]}"; do
    DENIES+=(--deny "Read(**/$form)" --deny "Grep(**/$form)")
  done
  for path in '~/.ssh/**' '~/.aws/**'; do
    DENIES+=(--deny "Read($path)" --deny "Grep($path)")
  done
  paths=("$WT/tasks")
  [ "$TASKS" = "$WT/tasks" ] || paths+=("$TASKS")
  paths+=(${OTHERS[@]+"${OTHERS[@]}"})
  for path in "$WT" "${paths[@]}"; do
    has_rule_characters "$path" && refuse 6 "a path has characters that deny rules cannot hold: $path"
  done
  for path in "${paths[@]}"; do
    DENIES+=(--deny "Edit($path/**)")
  done
  for word in push stash checkout restore reset clean commit switch update-ref update-index; do
    DENIES+=(--deny "Bash(git $word:*)")
  done
  DENIES+=(--deny 'Bash(gh *)')
}

preflight_check() {
  local rc=0
  run_limited "the check before the run" "$AUXILIARY_LIMIT" "$OUT/check-before.log" "$OUT/check-before.err" \
    bash -c "$CHECK" || rc=$?
  [ "$rc" -eq 0 ] && [ -z "$STOPPED" ] ||
    refuse 7 "the check is not green (rc=$rc${STOPPED:+, $STOPPED}), see $OUT/check-before.log and check-before.err"
  require_clean 7
}

preflight_inspect() {
  local rc=0 cwd path claude verdict name sources=()
  command -v grok >/dev/null || refuse 8 "grok is not on PATH"
  run_limited "grok inspect" "$AUXILIARY_LIMIT" "$OUT/inspect.json" "$OUT/inspect.err" \
    grok inspect --json || rc=$?
  [ "$rc" -eq 0 ] && [ -z "$STOPPED" ] || refuse 8 "grok inspect failed (rc=$rc${STOPPED:+, $STOPPED}), see $OUT/inspect.err"
  cwd="$(jq -er '.cwd | strings' "$OUT/inspect.json" 2>/dev/null)" || refuse 8 "grok inspect gave no readable cwd"
  [ "$(resolve "$cwd")" = "$WT" ] || refuse 8 "grok inspect ran in another directory: $cwd"
  claude="$(resolve "$WT/.claude")" || refuse 8 "cannot resolve .claude"
  while IFS= read -r path; do
    [ "$(resolve "$path")" = "$claude" ] && sources+=("$path")
  done < <(jq -r '[.hooks[]? | .source.path? | strings] | unique[]' "$OUT/inspect.json" 2>/dev/null)
  verdict="$(jq -r --argjson sources "$(jq -n '$ARGS.positional' --args -- ${sources[@]+"${sources[@]}"})" \
    "$INSPECT_JQ" "$OUT/inspect.json" 2>/dev/null)"
  [ "$verdict" = ok ] || refuse 8 "${verdict:-grok inspect output is not readable}"
  for name in "${HOOK_FILES[@]}"; do
    [ -f "$WT/.claude/hooks/$name" ] || refuse 8 "the worktree has no .claude/hooks/$name"
  done
  [ -f "$WT/scripts/check.sh" ] || refuse 8 "the worktree has no scripts/check.sh"
}

config_file() {
  local path rc=0
  path="$(quiet_git -C "$WT" config --type=path --get "$1")" || rc=$?
  [ "$rc" -le 1 ] || return 1
  [ "$rc" -eq 0 ] || path="${XDG_CONFIG_HOME:-${HOME:-}/.config}/git/$2"
  case "$path" in
    '' | /*) printf '%s' "$path" ;;
    *) printf '%s' "$WT/$path" ;;
  esac
}

snapshot_shared() {
  local excludes attributes
  excludes="$(config_file core.excludesFile ignore)" &&
    attributes="$(config_file core.attributesFile attributes)" || return 1
  perl -e "$SNAPSHOT_PL" -- \
    'local-config: %s' "$WT" "${LOCAL_CONFIG[@]}" -- \
    'local-config: %s of the repository' "$COMMON_DIR" info/exclude info/attributes -- \
    'local-config: %s of the worktree' "$OWN_DIR" info/exclude info/attributes -- \
    'git-config-changed: %s of the main checkout' "$COMMON_DIR" config.worktree -- \
    'git-hooks-changed: %s' "$COMMON_DIR" hooks >"$WORK/shared.$1" &&
    quiet_git -C "$WT" config --list --show-scope -z |
    perl -e "$CONFIG_PL" -- "$WORK/hooks-path.$1" core.excludesFile "$excludes" core.attributesFile "$attributes" \
      >>"$WORK/shared.$1" &&
    quiet_git -C "$WT" stash list --format=%H >"$WORK/stash.$1"
}

snapshot_ignores() {
  quiet_git -C "$WT" ls-files --cached --others -z -- ':(glob)**/.gitignore' |
    perl -e "$IGNORES_PL" -- "$WT" >"$WORK/ignores"
}

snapshot_tasks() {
  local dir
  dir="$(resolve "$WT/tasks")" &&
    perl -e "$SNAPSHOT_PL" -- 'tasks-changed: %s' "$dir" . >"$WORK/tasks.$1"
}

violation() { VIOLATIONS+=("$1: $2"); }
notice() { NOTICES+=("$1: $2"); }

report_changes() {
  local item
  if ! perl -e "$SNAPDIFF_PL" -- "$WORK/$1.before" "$WORK/$1.after" >"$WORK/differences"; then
    violation run-failed "could not compare the snapshots of $1"
    return
  fi
  while IFS= read -r -d '' item; do
    case "$item" in
      "local-config: "* | "git-config: "*) violation "${item%%: *}" "${item#*: }" ;;
      *) notice "${item%%: *}" "${item#*: }" ;;
    esac
  done <"$WORK/differences"
}

launch() {
  local rc=0
  if [ -d "$TASKS" ]; then
    mkdir "$OUT/tasks-before" && cp -RPp "$TASKS/." "$OUT/tasks-before/" || refuse 6 "tasks/ could not be copied: $TASKS"
  fi
  snapshot_tasks before || refuse 6 "the snapshot of tasks/ failed: $TASKS"
  [ "$(quiet_git -C "$WT" symbolic-ref -q HEAD)" = "$BRANCH" ] || refuse 2 "the branch moved away from ${BRANCH#refs/heads/}"
  SECONDS=0
  run_limited grok "$TIMEOUT" "$OUT/run.jsonl" "$OUT/run.err" grok --cwd "$WT" --prompt-file "$BRIEF" \
    -m "$MODEL" --max-turns "$MAX_TURNS" --permission-mode acceptEdits --disallowed-tools Agent \
    --output-format streaming-messages-json "${DENIES[@]}" || rc=$?
  DURATION=$SECONDS
  GROK_RC=$rc
  GROK_STOPPED="$STOPPED"
}

is_allowed() {
  local entry
  for entry in "${ALLOW[@]}"; do
    case "$entry" in
      */) case "$1" in "$entry"*) return 0 ;; esac ;;
      *) [ "$1" = "$entry" ] && return 0 ;;
    esac
  done
  return 1
}

collect_changes() {
  {
    quiet_git -C "$WT" diff --name-only --no-renames --ignore-submodules=none -z "$START" -- &&
      quiet_git -C "$WT" diff --cached --name-only --no-renames -z "$START" -- &&
      quiet_git -C "$WT" diff --name-only --no-renames -z "$START" HEAD -- &&
      quiet_git -C "$WT" ls-files --others --exclude-standard -z
  } >"$WORK/changed.raw" && list_hidden || violation out-of-scope "git could not list the changes"
  unique <"$WORK/changed.raw" >"$WORK/changed" || violation run-failed "the list of changes could not be read"
}

unique() {
  perl -0 -ne 'print unless $seen{$_}++'
}

records() {
  [ $# -eq 0 ] || printf '%s\0' "$@" | unique
}

count_lines() {
  local path
  {
    quiet_git -C "$WT" diff --numstat --no-renames --no-ext-diff --no-textconv "$START" --
    while IFS= read -r -d '' path; do
      quiet_git -C "$WT" diff --no-index --numstat --no-ext-diff --no-textconv -- /dev/null "$path" 2>/dev/null
    done < <(quiet_git -C "$WT" ls-files --others --exclude-standard -z)
  } | awk -F '\t' '{ added += $1; deleted += $2 } END { printf "%d %d\n", added, deleted }'
}

inspect_changes() {
  local path head branch
  while IFS= read -r -d '' path; do
    CHANGED+=("$path")
    is_allowed "$path" || violation out-of-scope "$path"
  done <"$WORK/changed"
  while IFS= read -r -d '' path; do
    if is_guard_place "$path" || is_protected_path "$path"; then violation protected "$path"; fi
  done <"$WORK/changed"
  while IFS= read -r -d '' path; do
    violation out-of-scope "$path is marked assume-unchanged or skip-worktree, git does not show its changes"
  done <"$WORK/hidden"
  head="$(quiet_git -C "$WT" rev-parse HEAD 2>/dev/null)"
  branch="$(quiet_git -C "$WT" symbolic-ref -q HEAD)"
  [ "$head" = "$START" ] || violation head-moved "$START -> ${head:-unknown}"
  [ "$branch" = "$BRANCH" ] || violation head-moved "$BRANCH -> ${branch:-detached}"
}

find_hidden() {
  quiet_git -C "$WT" ls-files --others --ignored --exclude-standard -z >"$WORK/ignored" &&
    perl -0 -pe 's{\A}{./}' "$WORK/ignored" >"$WORK/ignored.paths" &&
    { quiet_git -C "$WT" check-ignore -v -z --stdin <"$WORK/ignored.paths" >"$WORK/rules" || [ $? -eq 1 ]; } &&
    quiet_git -C "$WT" ls-tree -r -z --name-only "$START" >"$WORK/tracked" &&
    perl -e "$HIDDEN_PL" -- "$WT" "$WORK/ignores" "$WORK/tracked" "$WORK/rules" >"$WORK/hiding"
}

inspect_hidden() {
  local source kind text
  if ! find_hidden; then
    violation run-failed "the files hidden by .gitignore could not be listed"
    return
  fi
  while IFS= read -r -d '' source && IFS= read -r -d '' kind && IFS= read -r -d '' text; do
    is_allowed "$source" && continue
    case "$kind" in
      out-of-scope) violation "$kind" "$text" ;;
      *) notice "$kind" "$text" ;;
    esac
  done <"$WORK/hiding"
}

inspect_record() {
  local item real
  if ! jq -nR "$ANALYZE_JQ" "$OUT/run.jsonl" >"$WORK/record.json"; then
    printf '{"result":null,"results":0,"models":null,"bad_lines":0,"forbidden":[],"writes":[],"refused":[]}' >"$WORK/record.json"
    RECORD_BROKEN=1
  fi
  while IFS= read -r -d '' item; do
    violation forbidden-command "$item"
  done < <(jq -j '.forbidden[] + "\u0000"' "$WORK/record.json")
  while IFS= read -r -d '' item; do
    case "$item" in
      '') violation write-outside "a write without a path"; continue ;;
      /*) real="$item" ;;
      '~' | '~/'*) real="${HOME:-/}${item#\~}" ;;
      *) real="$WT/$item" ;;
    esac
    real="$(resolve "$real")" || real="unresolved"
    if ! is_within "$real" "$WT" || is_within "$real" "$TASKS"; then
      violation write-outside "$item"
    elif ! is_allowed "${real#"$WT"/}"; then
      violation out-of-scope "${real#"$WT"/}"
    fi
  done < <(jq -j '.writes[] + "\u0000"' "$WORK/record.json")
  RECORD="$(cat "$WORK/record.json")"
}

inspect_result() {
  local line reason
  [ "$GROK_RC" -eq 0 ] || violation run-failed "grok ended with rc=$GROK_RC"
  case "$GROK_STOPPED" in
    timeout) violation run-failed "timed out after ${TIMEOUT}s" ;;
    ?*) violation run-failed "$GROK_STOPPED" ;;
  esac
  [ -z "$RECORD_BROKEN" ] || violation run-failed "run.jsonl could not be read"
  while IFS= read -r reason; do
    violation run-failed "$reason"
  done < <(jq -r '
    (if .bad_lines > 0 then "run.jsonl has \(.bad_lines) line(s) that are not JSON" else empty end),
    (if .results > 1 then "\(.results) result lines" else empty end),
    (if .result == null then "no result line"
     else (.result | (if .is_error == true then "is_error is true" else empty end),
       (if .subtype != "success" then "subtype is \(.subtype)" else empty end)) end)' "$WORK/record.json")
  while IFS= read -r reason; do
    violation model "$reason"
  done < <(jq -r --arg model "$MODEL" '
    (.models // []) as $models
    | if $models == [] then "no model is recorded"
      elif $models != [$model] then "models used: \($models | join(", "))" else empty end' "$WORK/record.json")
  while IFS= read -r line; do
    violation deny-warning "$line"
  done < <(LC_ALL=C grep -avF 'permission required:' "$WORK/run.err" | LC_ALL=C grep -aE '(Read|Grep|Edit|Bash)\(')
}

collect_denied() {
  local item
  while IFS= read -r -d '' item; do
    notice denied "$item"
  done < <(jq -j '.refused[] + "\u0000"' "$WORK/record.json")
  while IFS= read -r item; do
    notice denied "$item"
  done < <(LC_ALL=C grep -aF 'permission required:' "$WORK/run.err")
}

inspect_state() {
  collect_changes
  inspect_changes
  inspect_hidden
  if ! snapshot_shared after || ! snapshot_tasks after; then
    violation run-failed "the snapshot after the run failed"
    return
  fi
  report_changes shared
  report_changes tasks
  if ! cmp -s "$WORK/hooks-path.before" "$WORK/hooks-path.after"; then
    notice git-hooks-changed "core.hooksPath: $(cat "$WORK/hooks-path.before") -> $(cat "$WORK/hooks-path.after")"
  fi
  if ! cmp -s "$WORK/stash.before" "$WORK/stash.after"; then
    notice stash-changed "$(diff "$WORK/stash.before" "$WORK/stash.after" | grep '^[<>]' | tr '\n' ' ')"
  fi
}

check_again() {
  local rc=0
  run_limited "the check after the run" "$AUXILIARY_LIMIT" "$OUT/check-after.log" "$OUT/check-after.err" \
    bash -c "$CHECK" || rc=$?
  [ "$rc" -eq 0 ] && [ -z "$STOPPED" ] ||
    violation check-red "rc=$rc${STOPPED:+, $STOPPED}, see $OUT/check-after.log and check-after.err"
}

write_summary() {
  local lines timed_out=false
  lines="$(count_lines)"
  [ "$GROK_STOPPED" = timeout ] && timed_out=true
  jq -n --argjson exit_code "$1" --argjson duration "$DURATION" --argjson timed_out "$timed_out" \
    --argjson added "${lines% *}" --argjson deleted "${lines#* }" \
    --slurpfile record <(printf '%s' "$RECORD") \
    --rawfile changed <(records ${CHANGED[@]+"${CHANGED[@]}"}) \
    --rawfile violations <(records ${VIOLATIONS[@]+"${VIOLATIONS[@]}"}) \
    --rawfile notices <(records ${NOTICES[@]+"${NOTICES[@]}"}) '
    def items: split("\u0000")[:-1];
    $record[0].result as $r | $record[0].models as $models
    | {
        exit_code: $exit_code, duration_sec: $duration, timed_out: $timed_out,
        num_turns: $r.num_turns, usage: $r.usage,
        models: $models,
        changed_files: ($changed | items), lines_added: $added, lines_deleted: $deleted,
        violations: ($violations | items), notices: ($notices | items)
      }' >"$OUT/summary.json"
}

print_list() {
  jq -r --arg k "$1" "$SHOWN_JQ"' .[$k] | "\($k): \(length)", (.[] | "  - " + shown)' "$OUT/summary.json"
}

main() {
  local code=0
  parse_args "$@"
  preflight_path
  narrow_environment "$@"
  SELF_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)" || refuse 1 "cannot find this script's checkout"
  WORK="$(mktemp -d "${TMPDIR:-/tmp}/grok-worker-work.XXXXXX")" || refuse 5 "cannot create a work directory"
  trap 'rm -rf "$WORK"' EXIT
  VIOLATIONS=() NOTICES=() CHANGED=()

  preflight_worktree
  preflight_allow
  preflight_files
  build_denies
  preflight_check
  START="$(quiet_git -C "$WT" rev-parse HEAD)" || refuse 7 "cannot read HEAD"
  snapshot_shared before && snapshot_ignores || refuse 7 "the snapshot before the run failed"
  preflight_inspect

  launch

  RECORD_BROKEN=""
  LC_ALL=C tr -d '\000' <"$OUT/run.err" >"$WORK/run.err" || violation run-failed "run.err could not be read"
  inspect_record
  inspect_result
  collect_denied
  inspect_state
  check_again
  inspect_state

  [ "${#VIOLATIONS[@]}" -eq 0 ] || code=3
  if ! write_summary "$code"; then
    printf 'grok-worker: summary.json could not be written: %s\n' "$OUT" >&2
    exit 3
  fi
  print_list violations
  print_list notices
  printf 'out: %s\n' "$OUT"
  exit "$code"
}

main "$@"
