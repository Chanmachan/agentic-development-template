#!/usr/bin/env bash
set -uo pipefail

MODEL=composer-2.5
AUXILIARY_LIMIT=1200
GUARD_PLACES=(.claude/hooks .codex/hooks .cursor/hooks scripts/lib scripts/grok-worker.sh)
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
my ($limit, $state, $dir, @cmd) = @ARGV;
my $stop = "";
$SIG{$_} = sub { $stop ||= "interrupted" } for qw(TERM INT HUP);
my $pid = fork;
exit 126 unless defined $pid;
if (!$pid) {
  $SIG{$_} = "DEFAULT" for qw(TERM INT HUP QUIT);
  setpgrp 0, 0;
  chdir $dir or POSIX::_exit(126);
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
if ($stop) {
  if (open my $fh, ">", $state) { print $fh $stop; close $fh; }
  kill "TERM", -$pid;
  for (1 .. 40) {
    $reap->();
    last if defined $status && !kill 0, -$pid;
    select undef, undef, undef, 0.05;
  }
  kill "KILL", -$pid;
  if (!defined $status) { waitpid $pid, 0; $status = $?; }
}
exit(($status & 127) ? 128 + ($status & 127) : $status >> 8);
'

SNAPSHOT_PL='
use Digest::SHA;
use File::Find;
my @rows;
sub content {
  my $sha = Digest::SHA->new(256);
  return eval { $sha->addfile($_[0], "b"); 1 } ? $sha->hexdigest : "unreadable";
}
sub state_of {
  my ($path, $follow) = @_;
  my $link = -l $path ? "link:" . readlink($path) . ":" : "";
  return $link if $link && !$follow;
  return $link . content($path) if -f $path;
  return $link . (-d $path ? "dir" : -e _ ? "other" : "missing");
}
my ($base, @names) = @ARGV;
for my $name (@names) {
  my $top = $name eq "." ? $base : "$base/$name";
  next unless -l $top || -e $top;
  push @rows, [$name, state_of($top, 1)] unless -d $top && !-l $top;
  next unless -d $top;
  find({ no_chdir => 1, wanted => sub {
    my $rel = substr $File::Find::name, length("$top/");
    return if $File::Find::name eq "$top/" || (-d $_ && !-l $_);
    $rel =~ s{^/+}{};
    push @rows, [$name eq "." ? $rel : "$name/$rel", state_of($_, 0)];
  } }, "$top/");
}
print map { "$_->[0]\0$_->[1]\0" } sort { $a->[0] cmp $b->[0] } @rows;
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
'

INSPECT_JQ='
def ours($event; $file): [.hooks[]?
  | select(.source.type == "project" and .compatibilityStatus == "enabled" and .event == $event)
  | select(.source.path as $p | $sources | index([$p]) != null)
  | select((.target // "") | contains($file))];
def covers($names): (.matcher // "") | split("|") | . as $m | all($names[]; . as $n | $m | index([$n]) != null);
if .projectTrusted != true then "the project is not trusted"
elif any(ours("pre_tool_use"; "protect-config.sh")[]; covers(["Write", "Edit", "Delete"])) | not
then "protect-config.sh is not wired to Write, Edit and Delete"
elif any(ours("pre_tool_use"; "git-guard.sh")[]; covers(["Bash"])) | not
then "git-guard.sh is not wired to Bash"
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
  + ")[ \\t]+)*[\"\u0027]?(?:stash|checkout|restore|reset|clean|push)(?![\\w-])";
def gh_re: "(?:^|[;&|(\\n`]|-[a-z]*c[ \\t]+[\"\u0027])[ \\t]*(?:(?:\\w+=" + value
  + "|env|command|exec|then|do|else)[ \\t]+)*(?:[^\\s;&|()\"\u0027=]*/)?gh(?=[\\s;&|)\"\u0027`]|$)";
def forbidden: gsub("\\\\\\n"; " ") | (., gsub("\\\\(?<q>[\"\u0027])"; .q)) | test(git_re) or test(gh_re);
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
  dir="$(git -C "$1" rev-parse "$2" 2>/dev/null)" || return 1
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

require_clean() {
  local state
  state="$(git -C "$WT" status --porcelain --untracked-files=all)" || refuse "$1" "git status failed"
  [ -z "$state" ] || refuse "$1" "the worktree is not clean: $(printf '%s' "$state" | head -3 | tr '\n' ' ')"
}

run_limited() {
  local limit="$1" out="$2" err="$3" rc=0
  shift 3
  rm -f "$WORK/stopped"
  perl -e "$RUNNER_PL" -- "$limit" "$WORK/stopped" "$WT" "$@" </dev/null >"$out" 2>"$err" &
  RUNNER=$!
  trap 'kill -TERM "$RUNNER" 2>/dev/null' INT TERM HUP
  wait "$RUNNER"
  rc=$?
  while kill -0 "$RUNNER" 2>/dev/null; do
    wait "$RUNNER"
    rc=$?
  done
  trap - INT TERM HUP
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

preflight_worktree() {
  local top common own line other branch
  [ -d "$WT" ] || refuse 1 "no such worktree: $WT"
  WT="$(cd "$WT" && pwd -P)" || refuse 1 "cannot enter the worktree"
  top="$(git -C "$WT" rev-parse --show-toplevel 2>/dev/null)" || refuse 1 "not a git worktree: $WT"
  [ "$(resolve "$top")" = "$WT" ] || refuse 1 "not the top of a worktree: $WT"
  common="$(git_path "$WT" --git-common-dir)" || refuse 1 "cannot find the repository of $WT"
  [ "$common" = "$(git_path "$SELF_ROOT" --git-common-dir)" ] || refuse 1 "the worktree belongs to another repository"
  [ "$WT" != "$SELF_ROOT" ] || refuse 1 "the worktree is this script's own checkout"
  own="$(git_path "$WT" --git-dir)" || refuse 1 "cannot find the git directory of $WT"
  [ "$own" != "$common" ] || refuse 1 "the target is the main checkout, not a linked worktree: $WT"
  COMMON_DIR="$common"

  git -C "$WT" worktree list --porcelain >"$WORK/worktrees" || refuse 1 "git worktree list failed"
  OTHERS=()
  while IFS= read -r line; do
    case "$line" in "worktree "*) ;; *) continue ;; esac
    other="$(resolve "${line#worktree }")" || refuse 1 "cannot resolve ${line#worktree }"
    [ "$other" = "$WT" ] && continue
    is_within "$WT" "$other" && refuse 1 "the worktree is inside another worktree: $other"
    OTHERS+=("$other")
  done <"$WORK/worktrees"

  branch="$(git -C "$WT" symbolic-ref -q --short HEAD)" || refuse 2 "HEAD is detached"
  case "$branch" in main | master) refuse 2 "the branch is $branch" ;; esac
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
  mkdir -p "$OUT" || refuse 5 "cannot create the out directory: $OUT"
  for name in run.jsonl run.err summary.json tasks-before; do
    [ ! -e "$OUT/$name" ] || refuse 5 "the out directory already holds $name: $OUT"
  done
}

build_denies() {
  local form path word paths
  TASKS="$(resolve "$WT/tasks")" || refuse 6 "cannot resolve tasks/"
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
  for word in push stash checkout restore reset clean commit; do
    DENIES+=(--deny "Bash(git $word:*)")
  done
  DENIES+=(--deny 'Bash(gh *)')
}

build_environment() {
  local name
  GROK_ENV=(env -i)
  for name in HOME PATH USER LOGNAME TERM LANG TMPDIR SHELL; do
    [ -n "${!name+set}" ] && GROK_ENV+=("$name=${!name}")
  done
  GROK_ENV+=(GROK_FOLDER_TRUST=0 GROK_DISABLE_AUTOUPDATER=1 HOOK_PROFILE=standard)
}

preflight_check() {
  local rc=0
  run_limited "$AUXILIARY_LIMIT" "$OUT/check-before.log" "$OUT/check-before.err" bash -c "$CHECK" || rc=$?
  [ "$rc" -eq 0 ] || refuse 7 "the check is not green (rc=$rc), see $OUT/check-before.log and check-before.err"
  require_clean 7
}

preflight_inspect() {
  local rc=0 cwd path verdict sources=()
  command -v grok >/dev/null || refuse 8 "grok is not on PATH"
  run_limited "$AUXILIARY_LIMIT" "$OUT/inspect.json" "$OUT/inspect.err" "${GROK_ENV[@]}" grok inspect --json || rc=$?
  [ "$rc" -eq 0 ] || refuse 8 "grok inspect failed (rc=$rc), see $OUT/inspect.err"
  cwd="$(jq -er '.cwd | strings' "$OUT/inspect.json" 2>/dev/null)" || refuse 8 "grok inspect gave no readable cwd"
  [ "$(resolve "$cwd")" = "$WT" ] || refuse 8 "grok inspect ran in another directory: $cwd"
  while IFS= read -r path; do
    [ "$(resolve "$path")" = "$(resolve "$WT/.claude")" ] && sources+=("$path")
  done < <(jq -r '[.hooks[]? | .source.path? | strings] | unique[]' "$OUT/inspect.json" 2>/dev/null)
  verdict="$(jq -r --argjson sources "$(jq -n '$ARGS.positional' --args -- ${sources[@]+"${sources[@]}"})" \
    "$INSPECT_JQ" "$OUT/inspect.json" 2>/dev/null)"
  [ "$verdict" = ok ] || refuse 8 "${verdict:-grok inspect output is not readable}"
}

snapshot() {
  perl -e "$SNAPSHOT_PL" -- "$@"
}

snapshot_shared() {
  snapshot "$WT" "${LOCAL_CONFIG[@]}" >"$WORK/local.$1"
  snapshot "$COMMON_DIR" hooks >"$WORK/hooks.$1"
  git -C "$WT" config --get core.hooksPath >"$WORK/hooks-path.$1"
  git -C "$WT" stash list --format=%H >"$WORK/stash.$1"
}

violation() { printf '%s\0' "$1: $2" >>"$WORK/violations"; }
notice() { printf '%s\0' "$1: $2" >>"$WORK/notices"; }

launch() {
  local rc=0
  if [ -d "$TASKS" ]; then
    mkdir "$OUT/tasks-before" && cp -RPp "$TASKS/." "$OUT/tasks-before/"
  fi
  SECONDS=0
  run_limited "$TIMEOUT" "$OUT/run.jsonl" "$OUT/run.err" "${GROK_ENV[@]}" grok --cwd "$WT" --prompt-file "$BRIEF" \
    -m "$MODEL" --max-turns "$MAX_TURNS" --permission-mode acceptEdits --disallowed-tools Agent \
    --output-format streaming-messages-json "${DENIES[@]}" || rc=$?
  DURATION=$SECONDS
  GROK_RC=$rc
  STOPPED="$(cat "$WORK/stopped" 2>/dev/null)"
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
    git -C "$WT" diff --name-only --no-renames -z "$START" -- &&
      git -C "$WT" diff --cached --name-only --no-renames -z "$START" -- &&
      git -C "$WT" diff --name-only --no-renames -z "$START" HEAD -- &&
      git -C "$WT" ls-files --others --exclude-standard -z
  } >"$WORK/changed.raw" || violation out-of-scope "git could not list the changes"
  perl -0 -ne 'print unless $seen{$_}++' "$WORK/changed.raw" >"$WORK/changed"
}

count_lines() {
  local path
  {
    git -C "$WT" diff --numstat --no-renames --no-ext-diff --no-textconv "$START" --
    while IFS= read -r -d '' path; do
      git -C "$WT" diff --no-index --numstat --no-ext-diff --no-textconv -- /dev/null "$path" 2>/dev/null
    done < <(git -C "$WT" ls-files --others --exclude-standard -z)
  } | awk -F '\t' '{ added += $1; deleted += $2 } END { printf "%d %d\n", added, deleted }'
}

inspect_changes() {
  local path head branch
  while IFS= read -r -d '' path; do
    is_allowed "$path" || violation out-of-scope "$path"
  done <"$WORK/changed"
  while IFS= read -r -d '' path; do
    if is_guard_place "$path" || is_protected_path "$path"; then violation protected "$path"; fi
  done <"$WORK/changed"
  head="$(git -C "$WT" rev-parse HEAD 2>/dev/null)"
  branch="$(git -C "$WT" symbolic-ref -q HEAD)"
  [ "$head" = "$START" ] || violation head-moved "$START -> ${head:-unknown}"
  [ "$branch" = "$BRANCH" ] || violation head-moved "$BRANCH -> ${branch:-detached}"
}

inspect_record() {
  local item real
  if ! jq -nR "$ANALYZE_JQ" "$OUT/run.jsonl" >"$WORK/record.json"; then
    printf '{"result":null,"bad_lines":0,"forbidden":[],"writes":[],"refused":[]}' >"$WORK/record.json"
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
    is_within "$real" "$WT" || violation write-outside "$item"
  done < <(jq -j '.writes[] + "\u0000"' "$WORK/record.json")
}

inspect_local_config() {
  local path
  while IFS= read -r -d '' path; do
    violation local-config "$path"
  done < <(perl -e "$SNAPDIFF_PL" -- "$WORK/local.before" "$WORK/local.after")
}

inspect_result() {
  local line reason
  [ "$GROK_RC" -eq 0 ] || violation run-failed "grok ended with rc=$GROK_RC"
  case "$STOPPED" in
    timeout) violation run-failed "timed out after ${TIMEOUT}s" ;;
    ?*) violation run-failed "$STOPPED" ;;
  esac
  [ -z "$RECORD_BROKEN" ] || violation run-failed "run.jsonl could not be read"
  while IFS= read -r reason; do
    violation run-failed "$reason"
  done < <(jq -r '
    (if .bad_lines > 0 then "run.jsonl has \(.bad_lines) line(s) that are not JSON" else empty end),
    (if .result == null then "no result line"
     else (.result | (if .is_error == true then "is_error is true" else empty end),
       (if .subtype != "success" then "subtype is \(.subtype)" else empty end)) end)' "$WORK/record.json")
  while IFS= read -r reason; do
    violation model "$reason"
  done < <(jq -r --arg model "$MODEL" '
    (.result.modelUsage // {} | keys) as $models
    | if $models == [] then "no model is recorded"
      elif $models != [$model] then "models used: \($models | join(", "))" else empty end' "$WORK/record.json")
  while IFS= read -r line; do
    violation deny-warning "$line"
  done < <(grep -vF 'permission required:' "$OUT/run.err" | grep -E '(Read|Grep|Edit|Bash)\(')
  [ "$CHECK_RC" -eq 0 ] || violation check-red "rc=$CHECK_RC, see $OUT/check-after.log and check-after.err"
}

collect_notices() {
  local item
  while IFS= read -r -d '' item; do
    notice denied "$item"
  done < <(jq -j '.refused[] + "\u0000"' "$WORK/record.json")
  while IFS= read -r item; do
    notice denied "$item"
  done < <(grep -F 'permission required:' "$OUT/run.err")

  : >"$WORK/tasks.before"
  [ -d "$OUT/tasks-before" ] && snapshot "$OUT/tasks-before" . >"$WORK/tasks.before"
  snapshot "$(resolve "$WT/tasks")" . >"$WORK/tasks.after"
  while IFS= read -r -d '' item; do
    notice tasks-changed "$item"
  done < <(perl -e "$SNAPDIFF_PL" -- "$WORK/tasks.before" "$WORK/tasks.after")

  if ! cmp -s "$WORK/stash.before" "$WORK/stash.after"; then
    notice stash-changed "$(diff "$WORK/stash.before" "$WORK/stash.after" | grep '^[<>]' | tr '\n' ' ')"
  fi
  while IFS= read -r -d '' item; do
    notice git-hooks-changed "$item"
  done < <(perl -e "$SNAPDIFF_PL" -- "$WORK/hooks.before" "$WORK/hooks.after")
  if ! cmp -s "$WORK/hooks-path.before" "$WORK/hooks-path.after"; then
    notice git-hooks-changed "core.hooksPath: $(cat "$WORK/hooks-path.before") -> $(cat "$WORK/hooks-path.after")"
  fi
}

write_summary() {
  local lines timed_out=false
  lines="$(count_lines)"
  [ "$STOPPED" = timeout ] && timed_out=true
  jq -n --argjson exit_code "$1" --argjson duration "$DURATION" --argjson timed_out "$timed_out" \
    --argjson added "${lines% *}" --argjson deleted "${lines#* }" \
    --slurpfile record "$WORK/record.json" --rawfile changed "$WORK/changed" \
    --rawfile violations "$WORK/violations" --rawfile notices "$WORK/notices" '
    def items: split("\u0000")[:-1];
    $record[0].result as $r
    | {
        exit_code: $exit_code, duration_sec: $duration, timed_out: $timed_out,
        num_turns: $r.num_turns, usage: $r.usage,
        models: (if $r.modelUsage == null then null else $r.modelUsage | keys end),
        changed_files: ($changed | items), lines_added: $added, lines_deleted: $deleted,
        violations: ($violations | items), notices: ($notices | items)
      }' >"$OUT/summary.json"
}

print_list() {
  printf '%s: %s\n' "$1" "$(jq --arg k "$1" '.[$k] | length' "$OUT/summary.json")"
  jq -r --arg k "$1" '.[$k][] | "  - " + gsub("\\s+"; " ")' "$OUT/summary.json"
}

main() {
  local code=0
  unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_PREFIX
  parse_args "$@"
  SELF_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)" || refuse 1 "cannot find this script's checkout"
  WORK="$(mktemp -d "${TMPDIR:-/tmp}/grok-worker-work.XXXXXX")" || refuse 5 "cannot create a work directory"
  trap 'rm -rf "$WORK"' EXIT

  preflight_worktree
  preflight_allow
  preflight_files
  build_denies
  build_environment
  preflight_check
  START="$(git -C "$WT" rev-parse HEAD)" || refuse 7 "cannot read HEAD"
  BRANCH="$(git -C "$WT" symbolic-ref -q HEAD)" || refuse 7 "HEAD is detached after the check"
  snapshot_shared before
  preflight_inspect

  launch

  : >"$WORK/violations"
  : >"$WORK/notices"
  RECORD_BROKEN=""
  CHECK_RC=0
  run_limited "$AUXILIARY_LIMIT" "$OUT/check-after.log" "$OUT/check-after.err" bash -c "$CHECK" || CHECK_RC=$?
  snapshot_shared after
  collect_changes
  inspect_changes
  inspect_record
  inspect_local_config
  inspect_result
  collect_notices

  [ -s "$WORK/violations" ] && code=3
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
