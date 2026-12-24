#!/usr/bin/env bash
set -uo pipefail
unset SUGGEST_COMPACT_THRESHOLD SUGGEST_COMPACT_THRESHOLD_2 SUGGEST_COMPACT_WINDOW HOOK_PROFILE CLAUDE_CONFIG_DIR GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PM_BOOT="$REPO_ROOT/scripts/pm-boot.sh"
CTX_NOW="$REPO_ROOT/scripts/ctx-now.mjs"
NODE="${NODE:-node}"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
export HOME="$TMP/isolated-home"
export CLAUDE_CONFIG_DIR="$TMP/isolated-claude"
mkdir -p "$HOME" "$CLAUDE_CONFIG_DIR"

PASS=0
FAIL=0
ok()  { printf '  \033[32mPASS\033[0m %s\n' "$1"; PASS=$((PASS + 1)); }
bad() { printf '  \033[31mFAIL\033[0m %s\n' "$1"; FAIL=$((FAIL + 1)); }

section_of() {
  local heading="$1"
  echo "$OUT" | awk -v h="$heading" '
    $0 == h { cap = 1; next }
    cap && /^## / { exit }
    cap { buf[++n] = $0 }
    END {
      while (n > 0 && buf[n] == "") n--
      for (i = 1; i <= n; i++) print buf[i]
    }
  '
}

assert_section_eq() {
  local label="$1" heading="$2" want="$3"
  local got
  got="$(section_of "$heading")"
  [ "$got" = "$want" ] && ok "$label" || bad "$label
--- want ---
$want
--- got ---
$got"
}

link_tools() {
  local bindir="$1"
  shift
  mkdir -p "$bindir"
  local t
  for t in "$@"; do
    ln -sf "$(command -v "$t")" "$bindir/$t"
  done
}

write_fake_gh() {
  local bindir="$1"
  cat >"$bindir/gh" <<'EOF'
#!/usr/bin/env bash
if [ -n "${GH_ARGS_FILE:-}" ]; then
  printf '%s\n' "$@" >"$GH_ARGS_FILE"
fi
if [ -n "${GH_ENV_FILE:-}" ]; then
  printf '%s\n' "GH_PROMPT_DISABLED=${GH_PROMPT_DISABLED:-}" >"$GH_ENV_FILE"
fi
if [ -n "${GH_STDIN_FILE:-}" ]; then
  cat >"$GH_STDIN_FILE" || true
fi
printf '%s' "${GH_FAKE_OUT-[]}"
exit "${GH_FAKE_RC:-0}"
EOF
  chmod +x "$bindir/gh"
}

run_pm_stdin() {
  local cwd="$1"
  local bindir="$2"
  local data="$3"
  local label="${4:-pm}"
  ERR="$TMP/err.out"
  OUT="$(printf '%s' "$data" | (cd "$cwd" && env PATH="$bindir" HOME="$HOME" CLAUDE_CONFIG_DIR="$CLAUDE_CONFIG_DIR" bash "$PM_BOOT" 2>"$ERR"))"
  RC=$?
  [ "$RC" -eq 0 ] && [ -z "$(cat "$ERR" 2>/dev/null)" ] && ok "$label rc=0 empty stderr" \
    || bad "$label rc=$RC stderr=$(cat "$ERR" 2>/dev/null)"
}

wt_lane() {
  git -C "$1" worktree list --porcelain | awk '/^worktree / { sub(/^worktree /, ""); print }' | sed -n '2p'
}

setup_fixture() {
  local fix="$1"
  export CLAUDE_CONFIG_DIR="$fix/claude"
  mkdir -p "$CLAUDE_CONFIG_DIR/sessions" "$CLAUDE_CONFIG_DIR/projects/p"
  REPO="$fix/repo"
  git -c user.name=t -c user.email=t@t init -q "$REPO"
  git -c user.name=t -c user.email=t@t -C "$REPO" commit -q --allow-empty -m init
  git -c user.name=t -c user.email=t@t -C "$REPO" worktree add -q "$fix/lane" -b lane
  LANE="$fix/lane"
  mkdir -p "$REPO/tasks/reference/focus" "$REPO/sub"
  ln -sfn "$REPO/tasks" "$LANE/tasks"
  ROOT="$(git -C "$REPO" rev-parse --show-toplevel)"
}

run_pm() {
  local cwd="$1"
  local bindir="$2"
  local label="${3:-pm}"
  ERR="$TMP/err.out"
  OUT="$(cd "$cwd" && env PATH="$bindir" HOME="$HOME" CLAUDE_CONFIG_DIR="$CLAUDE_CONFIG_DIR" bash "$PM_BOOT" 2>"$ERR")"
  RC=$?
  [ "$RC" -eq 0 ] && [ -z "$(cat "$ERR" 2>/dev/null)" ] && ok "$label rc=0 empty stderr" \
    || bad "$label rc=$RC stderr=$(cat "$ERR" 2>/dev/null)"
}

assert_eq() {
  local label="$1"
  local want="$2"
  [ "$OUT" = "$want" ] && ok "$label" || bad "$label
--- want ---
$want
--- got ---
$OUT"
}

tasks_snapshot() {
  SNAP_LIST="$TMP/snap.list"
  SNAP_HASH="$TMP/snap.hash"
  find "$REPO/tasks" -type f 2>/dev/null | sort >"$SNAP_LIST"
  while IFS= read -r f; do
    [ -z "$f" ] && continue
    cksum "$f"
  done <"$SNAP_LIST" >"$SNAP_HASH"
}

assert_tasks_unchanged() {
  local list="$TMP/snap2.list"
  local hash="$TMP/snap2.hash"
  find "$REPO/tasks" -type f 2>/dev/null | sort >"$list"
  while IFS= read -r f; do
    [ -z "$f" ] && continue
    cksum "$f"
  done <"$list" >"$hash"
  if diff -q "$SNAP_LIST" "$list" >/dev/null 2>&1 && diff -q "$SNAP_HASH" "$hash" >/dev/null 2>&1; then
    ok "tasks/ unchanged"
  else
    bad "tasks/ changed after pm-boot"
  fi
}

BASE_TOOLS=(bash env git jq python3 node dirname basename cat sed awk grep tr head printf cksum find diff mktemp)

BIN_SHARED="$TMP/bin-shared"
link_tools "$BIN_SHARED" "${BASE_TOOLS[@]}"
write_fake_gh "$BIN_SHARED"

echo "pm-boot basics"

BIN="$BIN_SHARED"
export GH_FAKE_OUT='[]' GH_FAKE_RC=0 GH_ARGS_FILE=""

NOGIT="$TMP/nogit"
mkdir -p "$NOGIT"
ERR="$TMP/err-nogit"
OUT="$(cd "$NOGIT" && env PATH="$BIN" bash "$PM_BOOT" 2>"$ERR")"
RC=$?
[ "$RC" -eq 0 ] && [ -z "$(cat "$ERR")" ] && [ "$OUT" = "pm-boot: cannot read: git rev-parse failed (not in a git repository?)" ] \
  && ok "outside git -> one line" || bad "outside git rc=$RC stderr=$(cat "$ERR") out=$OUT"

FIX="$TMP/fix-full"
setup_fixture "$FIX"
BIN="$BIN_SHARED"
mkdir -p "$REPO/tasks/reference/focus"
cat >"$REPO/tasks/reference/focus/focus.json" <<'EOF'
{"on": true, "topic": "harness", "tasks": ["a", "b"], "workers": [{"no": 3, "session": "s3"}, {"no": 4, "session": "s4"}], "since": "2026-01-01 12:00"}
EOF
cat >"$REPO/tasks/reference/lanes.json" <<'EOF'
{"workers": [{"no": 1, "session": "s", "task": "tid", "worktree": "/abs/wt", "phase": "impl"}], "slots": {"gpu": null, "db": "s1"}, "queues": {"gpu": ["s2", "s3"], "db": []}}
EOF
mkdir -p "$REPO/tasks"
touch "$REPO/tasks/todo-a.md"
cat >"$REPO/tasks/tasks.jsonl" <<'EOF'
{"id": "done-x", "status": "done", "done": "tasks/done/x.md", "todo": null}
{"id": "fly-1", "title": "t", "status": "in_progress", "branch": "feature/x", "pr": 12, "parent": null, "todo": "tasks/todo-a.md", "updated": "2026-01-02", "note": "n1"}
EOF
export GH_FAKE_OUT='[{"number":12,"author":{"login":"alice"},"isDraft":false,"reviewDecision":"APPROVED","mergeable":"MERGEABLE","headRefName":"feature/x"}]'
export GH_ARGS_FILE="$TMP/gh-args-full"
run_pm "$ROOT" "$BIN" "full from root"
CTX_EXPECT="$(cd "$ROOT" && env PATH="$BIN" HOME="$HOME" CLAUDE_CONFIG_DIR="$CLAUDE_CONFIG_DIR" "$NODE" "$CTX_NOW" 2>/dev/null)"
WANT="$(printf 'pm-boot: %s\n\n## focus\non: harness (since 2026-01-01 12:00)\ntasks: a, b\nworkers: no=3 session=s3, no=4 session=s4\n\n## lanes\nworkers: 1\n- no=1 session=s task=tid worktree=/abs/wt phase=impl\nslots: 2\n- gpu: free\n- db: held by s1\nqueues: 2\n- gpu: s2, s3\n- db: empty\n\n## in-flight\n1 in flight\n- [in_progress] fly-1 parent=- branch=feature/x pr=12 updated=2026-01-02 note=n1\n\n## open PRs\n1 open\n- #12 feature/x by alice review=APPROVED mergeable=MERGEABLE\n\n## live sessions\n%s\n\n' "$ROOT" "$CTX_EXPECT")"
assert_eq "full happy path" "$WANT"
ROOT_OUT="$OUT"
run_pm "$ROOT/sub" "$BIN" "full from subdir"
[ "$OUT" = "$ROOT_OUT" ] && ok "full from subdir same output" || bad "full from subdir differs from root"

LANE_ROOT="$(git -C "$(wt_lane "$REPO")" rev-parse --show-toplevel)"
run_pm "$(wt_lane "$REPO")" "$BIN" "lane from worktree"
[ "$RC" -eq 0 ] && [ "${OUT%%$'\n'*}" = "pm-boot: $LANE_ROOT" ] \
  && ok "lane first line differs" || bad "lane first line"
REST="${OUT#*$'\n'}"
REST_WANT="${WANT#*$'\n'}"
[ "$REST" = "$REST_WANT" ] && ok "lane rest matches root" || bad "lane body differs"

FIX2="$TMP/fix-lane-no-tasks"
setup_fixture "$FIX2"
rm "$LANE/tasks"
export GH_FAKE_OUT='[]' GH_ARGS_FILE="$TMP/gh2"
run_pm "$LANE" "$BIN_SHARED" "lane without tasks symlink"
LANE_ROOT2="$(git -C "$LANE" rev-parse --show-toplevel)"
CTX_LANE="$(cd "$LANE" && env PATH="$BIN_SHARED" HOME="$HOME" CLAUDE_CONFIG_DIR="$CLAUDE_CONFIG_DIR" "$NODE" "$CTX_NOW" 2>/dev/null)"
LANE_WANT="$(printf 'pm-boot: %s\n\n## focus\nmissing: tasks/reference/focus/focus.json (focus mode is off)\n\n## lanes\nmissing: tasks/reference/lanes.json\n\n## in-flight\nmissing: tasks/tasks.jsonl (in a new worktree, run: bash scripts/sync-local-docs.sh)\n\n## open PRs\n0 open\n\n## live sessions\n%s\n\n' "$LANE_ROOT2" "$CTX_LANE")"
assert_eq "lane missing tasks" "$LANE_WANT"

echo "empty repo"

FIXE="$TMP/fix-empty"
setup_fixture "$FIXE"
BIN="$BIN_SHARED"
export GH_FAKE_OUT='[]'
CTX_EMPTY="$(cd "$ROOT" && env PATH="$BIN" HOME="$HOME" CLAUDE_CONFIG_DIR="$CLAUDE_CONFIG_DIR" "$NODE" "$CTX_NOW" 2>/dev/null)"
run_pm "$ROOT" "$BIN" "empty repo"
EMPTY_WANT="$(printf 'pm-boot: %s\n\n## focus\nmissing: tasks/reference/focus/focus.json (focus mode is off)\n\n## lanes\nmissing: tasks/reference/lanes.json\n\n## in-flight\nmissing: tasks/tasks.jsonl (in a new worktree, run: bash scripts/sync-local-docs.sh)\n\n## open PRs\n0 open\n\n## live sessions\n%s\n\n' "$ROOT" "$CTX_EMPTY")"
assert_eq "empty repo full output" "$EMPTY_WANT"
ORDER="$(echo "$OUT" | grep '^## ' | tr '\n' ' ')"
[ "$ORDER" = "## focus ## lanes ## in-flight ## open PRs ## live sessions " ] && ok "five section headings in order" || bad "heading order: $ORDER"

echo "focus variants"

FIX_FOCUS="$TMP/fix-focus"
setup_fixture "$FIX_FOCUS"
mkdir -p "$REPO/tasks/reference/focus"
BIN="$BIN_SHARED"
export GH_FAKE_OUT='[]'

test_focus_section() {
  local label="$1"
  local body="$2"
  local expect="$3"
  rm -rf "$REPO/tasks/reference/focus/focus.json"
  mkdir -p "$REPO/tasks/reference/focus"
  printf '%s' "$body" >"$REPO/tasks/reference/focus/focus.json"
  run_pm "$ROOT" "$BIN" "$label"
  assert_section_eq "$label focus section" "## focus" "$expect"
}

test_focus_section "focus off" '{"on": false}' 'off'
test_focus_section "focus bad json" '{' 'unreadable: tasks/reference/focus/focus.json is not a single JSON value'
test_focus_section "focus zero bytes" '' 'unreadable: tasks/reference/focus/focus.json is not a single JSON value'
test_focus_section "focus two json" $'{"on": true}\n{"on": false}' 'unreadable: tasks/reference/focus/focus.json is not a single JSON value'
test_focus_section "focus array" '[]' 'unreadable: tasks/reference/focus/focus.json has an unexpected shape'
test_focus_section "focus on string" '{"on": "yes"}' 'unreadable: tasks/reference/focus/focus.json has an unexpected shape'
test_focus_section "focus on no tasks workers" '{"on": true, "topic": "t", "since": "x"}' $'on: t (since x)\ntasks: -\nworkers: -'
test_focus_section "focus mixed tasks" '{"on": true, "topic": "t", "since": "x", "tasks": ["a", 1, "b"], "workers": []}' $'on: t (since x)\ntasks: a, -, b\nworkers: -'
test_focus_section "focus mixed workers" '{"on": true, "topic": "t", "since": "x", "tasks": [], "workers": [1, {"no": 1, "session": "s"}]}' $'on: t (since x)\ntasks: -\nworkers: unreadable entry, no=1 session=s'

test_focus_section "focus worker no newline" '{"on": true, "topic": "t", "since": "x", "tasks": [], "workers": [{"no": "1\n## open PRs", "session": "s"}]}' $'on: t (since x)\ntasks: -\nworkers: no=1 ## open PRs session=s'
test_focus_section "focus worker no missing" '{"on": true, "topic": "t", "since": "x", "tasks": [], "workers": [{"session": "s"}]}' $'on: t (since x)\ntasks: -\nworkers: no=- session=s'

test_focus_section "focus topic 201" "$(python3 -c 'import json; print(json.dumps({"on":True,"topic":"あ"*201,"since":"s","tasks":[],"workers":[]}))')" "$(python3 -c 't="あ"*200+"..."; print(f"on: {t} (since s)\ntasks: -\nworkers: -")')"

rm -rf "$REPO/tasks/reference/focus/focus.json"
mkdir -p "$REPO/tasks/reference/focus/focus.json"
run_pm "$ROOT" "$BIN" "focus is directory"
assert_section_eq "focus is directory" "## focus" 'unreadable: tasks/reference/focus/focus.json is not a readable file'
rm -rf "$REPO/tasks/reference/focus/focus.json"
mkdir -p "$REPO/tasks/reference/focus"

echo "lanes variants"

FIX_LANES="$TMP/fix-lanes"
setup_fixture "$FIX_LANES"
mkdir -p "$REPO/tasks/reference"
BIN="$BIN_SHARED"
export GH_FAKE_OUT='[]'

lanes_run() {
  local label="$1"
  local body="$2"
  local expect="$3"
  printf '%s' "$body" >"$REPO/tasks/reference/lanes.json"
  run_pm "$ROOT" "$BIN" "$label"
  assert_section_eq "$label lanes section" "## lanes" "$expect"
}

lanes_run "lanes zero byte" '' 'unreadable: tasks/reference/lanes.json is not a single JSON value'
lanes_run "lanes array top" '[]' 'unreadable: tasks/reference/lanes.json has an unexpected shape'
lanes_run "lanes top string" '"x"' 'unreadable: tasks/reference/lanes.json has an unexpected shape'
lanes_run "lanes top number" '42' 'unreadable: tasks/reference/lanes.json has an unexpected shape'
lanes_run "lanes top null" 'null' 'unreadable: tasks/reference/lanes.json has an unexpected shape'
lanes_run "lanes all missing" '{}' $'workers: missing\nslots: missing\nqueues: missing'
lanes_run "lanes empty counts" '{"workers":[],"slots":{},"queues":{}}' $'workers: 0\nslots: 0\nqueues: 0'
lanes_run "lanes workers bad" '{"workers":"x","slots":{},"queues":{}}' $'workers: unreadable\nslots: 0\nqueues: 0'
lanes_run "lanes slots bad" '{"workers":[],"slots":null,"queues":{}}' $'workers: 0\nslots: unreadable\nqueues: 0'
lanes_run "lanes queues bad" '{"workers":[],"slots":{},"queues":[]}' $'workers: 0\nslots: 0\nqueues: unreadable'
lanes_run "lanes entries" '{"workers":[1],"slots":{"r":null,"s":"a","n":1,"e":""},"queues":{"q":[],"m":["a","b"],"b":[1]}}' $'workers: 1\n- unreadable entry\nslots: 4\n- r: free\n- s: held by a\n- n: unreadable entry\n- e: unreadable entry\nqueues: 3\n- q: empty\n- m: a, b\n- b: unreadable entry'

lanes_run "lanes worker no variants" '{"workers":[{"session":"s"},{"no":"1\n2","session":"s2"},{"no":"x","session":"s3"}],"slots":{},"queues":{"q":["a",""]}}' $'workers: 3\n- no=- session=s task=- worktree=- phase=-\n- no=1 2 session=s2 task=- worktree=- phase=-\n- no=x session=s3 task=- worktree=- phase=-\nslots: 0\nqueues: 1\n- q: a, -'

python3 - "$TMP" <<'PY'
import json, os, sys
tmp = sys.argv[1]
wt = "W" * 300
task = "T" * 300
body = json.dumps({
  "workers": [{"no": 1, "session": "s", "task": task, "worktree": wt, "phase": "-"}],
  "slots": {"gpu\n## open PRs": None, "db\u2028hold": "owner\u2029## open PRs"},
  "queues": {"q\n## open PRs": [], "wait\u2029q": ["sess\u2028## open PRs"]},
}, ensure_ascii=False)
path = os.path.join(tmp, "lanes-inject.json")
open(path, "w", encoding="utf-8").write(body)
open(os.path.join(tmp, "lanes-inject-expect.txt"), "w", encoding="utf-8").write(
  f"workers: 1\n- no=1 session=s task={task} worktree={wt} phase=-\n"
  "slots: 2\n- gpu ## open PRs: free\n- db hold: held by owner ## open PRs\n"
  "queues: 2\n- q ## open PRs: empty\n- wait q: sess ## open PRs"
)
PY
INJECT_BODY="$(cat "$TMP/lanes-inject.json")"
INJECT_EXPECT="$(cat "$TMP/lanes-inject-expect.txt")"
lanes_run "lanes inject headings" "$INJECT_BODY" "$INJECT_EXPECT"

printf '%s' "$INJECT_BODY" >"$REPO/tasks/reference/lanes.json"
run_pm "$ROOT" "$BIN" "lanes inject count"
H="$(echo "$OUT" | grep -c '^## ')"
[ "$H" -eq 5 ] && ok "lanes inject five headings" || bad "lanes inject headings count=$H"

echo "in-flight variants"

FIXI="$TMP/fix-if"
setup_fixture "$FIXI"
BIN="$BIN_SHARED"
export GH_FAKE_OUT='[]'
mkdir -p "$REPO/tasks"
touch "$REPO/tasks/t1-todo.md"
cat >"$REPO/tasks/tasks.jsonl" <<'EOF'
{"id": "d", "status": "done", "done": "tasks/d.md", "todo": null}
EOF
run_pm "$ROOT" "$BIN" "inflight zero"
assert_section_eq "inflight zero section" "## in-flight" '0 in flight'
! echo "$OUT" | grep -q 'registry lint failed' && ok "no lint line when ok" || bad "unexpected lint"

cat >"$REPO/tasks/tasks.jsonl" <<'EOF'
{"id": "a", "status": "planned", "todo": "tasks/t1-todo.md", "updated": "2026-01-01", "note": null}
{"id": "b", "status": "review", "todo": "tasks/t1-todo.md", "updated": "2026-01-02", "note": "x"}
EOF
run_pm "$ROOT" "$BIN" "inflight two"
assert_section_eq "inflight two section" "## in-flight" $'2 in flight\n- [planned] a parent=- branch=- pr=- updated=2026-01-01 note=-\n- [review] b parent=- branch=- pr=- updated=2026-01-02 note=x'

printf '%s\n' '{ bad' '{"id": "a", "status": "planned", "todo": "tasks/t1-todo.md", "updated": "2026-01-01"}' >>"$REPO/tasks/tasks.jsonl"
run_pm "$ROOT" "$BIN" "inflight lint"
assert_section_eq "inflight lint section" "## in-flight" $'3 in flight\n- [planned] a parent=- branch=- pr=- updated=2026-01-01 note=-\n- [review] b parent=- branch=- pr=- updated=2026-01-02 note=x\n- [planned] a parent=- branch=- pr=- updated=2026-01-01 note=-\nregistry lint failed: run bash scripts/sync-tasks.sh lint'

cat >"$REPO/tasks/tasks.jsonl" <<'EOF'
{"id": "s", "status": "in_progress", "todo": "tasks/t1-todo.md", "updated": "u", "pr": "42\nx", "note": null}
EOF
run_pm "$ROOT" "$BIN" "inflight pr string"
assert_section_eq "inflight pr string section" "## in-flight" $'1 in flight\n- [in_progress] s parent=- branch=- pr=42 x updated=u note=-'

BIN_NO_PY="$TMP/bin-nopy"
link_tools "$BIN_NO_PY" bash env git jq node dirname basename cat sed awk grep tr head printf cksum find diff mktemp
write_fake_gh "$BIN_NO_PY"
run_pm "$ROOT" "$BIN_NO_PY" "no python3"
assert_section_eq "no python3 inflight" "## in-flight" 'unreadable: sync-tasks.sh inflight failed (rc=127)'
echo "$OUT" | grep -q '## open PRs' && ok "other sections after inflight fail" || bad "sections"

rm -f "$REPO/tasks/tasks.jsonl"
mkdir "$REPO/tasks/tasks.jsonl"
run_pm "$ROOT" "$BIN" "registry is dir"
assert_section_eq "registry is dir" "## in-flight" 'unreadable: tasks/tasks.jsonl is not a readable file'

echo "PR variants"

BIN="$BIN_SHARED"
export GH_FAKE_OUT='[]' GH_ARGS_FILE="$TMP/gh-args"
run_pm "$ROOT" "$BIN" "pr zero"
assert_section_eq "pr zero section" "## open PRs" '0 open'

export GH_FAKE_OUT='[{"number":1,"author":{"login":"u"},"isDraft":true,"reviewDecision":"","mergeable":"MERGEABLE","headRefName":"b"},{"number":2,"author":{"login":"v"},"isDraft":false,"reviewDecision":"APPROVED","mergeable":"CONFLICTING","headRefName":"c"}]'
run_pm "$ROOT" "$BIN" "pr two"
assert_section_eq "pr two section" "## open PRs" $'2 open\n- #1 b by u review=- mergeable=MERGEABLE draft\n- #2 c by v review=APPROVED mergeable=CONFLICTING'

build_pr_json() {
  local n="$1"
  local i=0
  printf '['
  while [ "$i" -lt "$n" ]; do
    [ "$i" -gt 0 ] && printf ','
    printf '{"number":%s,"author":{"login":"u"},"isDraft":false,"reviewDecision":"APPROVED","mergeable":"MERGEABLE","headRefName":"b%s"}' "$i" "$i"
    i=$((i + 1))
  done
  printf ']'
}
export GH_FAKE_OUT="$(build_pr_json 100)"
run_pm "$ROOT" "$BIN" "pr 100 limit"
assert_section_eq "pr 100 header" "## open PRs" "$(printf '100 open (limit reached; there may be more)\n%s' "$(build_pr_json 100 | jq -r '.[] | "- #\(.number) \(.headRefName) by u review=APPROVED mergeable=MERGEABLE"')")"

export GH_FAKE_OUT="$(build_pr_json 99)"
run_pm "$ROOT" "$BIN" "pr 99"
PR99_BODY="$(build_pr_json 99 | jq -r '.[] | "- #\(.number) \(.headRefName) by u review=APPROVED mergeable=MERGEABLE"')"
assert_section_eq "pr 99 section" "## open PRs" "$(printf '99 open\n%s' "$PR99_BODY")"
! echo "$OUT" | grep -q 'limit reached' && ok "pr 99 no limit line" || bad "pr 99 limit leaked"

export GH_FAKE_RC=4 GH_FAKE_OUT='[]'
run_pm "$ROOT" "$BIN" "gh rc 4"
assert_section_eq "gh rc 4 section" "## open PRs" 'unreadable: gh pr list failed (rc=4)'

export GH_FAKE_RC=0 GH_FAKE_OUT='not json'
run_pm "$ROOT" "$BIN" "gh bad json"
assert_section_eq "gh bad json section" "## open PRs" 'unreadable: gh pr list returned unexpected output'

export GH_FAKE_OUT='{}'
run_pm "$ROOT" "$BIN" "gh object"
assert_section_eq "gh object section" "## open PRs" 'unreadable: gh pr list returned unexpected output'

export GH_FAKE_OUT=''
run_pm "$ROOT" "$BIN" "gh empty out"
assert_section_eq "gh empty section" "## open PRs" 'unreadable: gh pr list returned unexpected output'

export GH_FAKE_OUT='[1]'
run_pm "$ROOT" "$BIN" "gh scalar array"
assert_section_eq "gh scalar array section" "## open PRs" 'unreadable: gh pr list returned unexpected output'
PRSEC="$(section_of "## open PRs")"
echo "$PRSEC" | grep -qE '^[0-9]+ open' && bad "gh scalar leaked open count" || ok "gh scalar no open line"

export GH_FAKE_OUT='[{"number":3,"author":null,"isDraft":false,"reviewDecision":"X","mergeable":"M","headRefName":"br"}]'
run_pm "$ROOT" "$BIN" "pr author null"
assert_section_eq "pr author null section" "## open PRs" $'1 open\n- #3 br by - review=X mergeable=M'

BIN_NO_GH="$TMP/bin-nogh"
link_tools "$BIN_NO_GH" "${BASE_TOOLS[@]}"
run_pm "$ROOT" "$BIN_NO_GH" "no gh"
assert_section_eq "no gh section" "## open PRs" 'unreadable: gh not found'

export GH_FAKE_RC=0 GH_FAKE_OUT='[]' GH_ARGS_FILE="$TMP/gh-arg-check"
run_pm "$ROOT" "$BIN" "gh args"
ARGS="$(cat "$TMP/gh-arg-check")"
want_args=(pr list --state open --limit 100 --json number,author,isDraft,reviewDecision,mergeable,headRefName)
args_ok=1
i=0
while IFS= read -r a; do
  [ -z "$a" ] && continue
  if [ "${want_args[$i]:-}" != "$a" ]; then args_ok=0; break; fi
  i=$((i + 1))
done <<EOF
$ARGS
EOF
[ "$args_ok" -eq 1 ] && [ "$i" -eq "${#want_args[@]}" ] \
  && ! echo "$ARGS" | grep -F -e '-R' >/dev/null 2>&1 \
  && ! echo "$ARGS" | grep -F -e '--jq' >/dev/null 2>&1 \
  && ok "gh args" || bad "gh args: $ARGS"

export GH_ENV_FILE="$TMP/gh-env-check" GH_STDIN_FILE="$TMP/gh-stdin-check"
run_pm_stdin "$ROOT" "$BIN" 'stdin-should-not-reach-gh' "gh stdin"
[ "$(cat "$TMP/gh-env-check" 2>/dev/null)" = "GH_PROMPT_DISABLED=1" ] && ok "gh GH_PROMPT_DISABLED" || bad "gh env: $(cat "$TMP/gh-env-check" 2>/dev/null)"
[ ! -s "$TMP/gh-stdin-check" ] && ok "gh stdin empty" || bad "gh stdin not empty: $(cat "$TMP/gh-stdin-check" 2>/dev/null)"

export GH_FAKE_OUT='[{"number":9,"author":{"login":"u\n## x"},"isDraft":false,"reviewDecision":"R","mergeable":"M","headRefName":"br\n## y"}]'
run_pm "$ROOT" "$BIN" "pr newline fields"
assert_section_eq "pr newline fields section" "## open PRs" $'1 open\n- #9 br ## y by u ## x review=R mergeable=M'

export GH_FAKE_OUT=$'[]\n[]'
run_pm "$ROOT" "$BIN" "gh two arrays"
assert_section_eq "gh two arrays section" "## open PRs" 'unreadable: gh pr list returned unexpected output'

export GH_FAKE_OUT='[{"number":5,"author":"alice","isDraft":false,"reviewDecision":"X","mergeable":"M","headRefName":"h"}]'
run_pm "$ROOT" "$BIN" "pr author string"
assert_section_eq "pr author string section" "## open PRs" $'1 open\n- #5 h by - review=X mergeable=M'

export GH_FAKE_RC=0 GH_FAKE_OUT='[]' GH_ENV_FILE="" GH_STDIN_FILE=""

echo "unreadable chmod"

rm -rf "$REPO/tasks/tasks.jsonl"
mkdir -p "$REPO/tasks/reference/focus" "$REPO/tasks/reference" "$REPO/tasks"
printf '{"on":false}\n' >"$REPO/tasks/reference/focus/focus.json"
printf '{}\n' >"$REPO/tasks/reference/lanes.json"
printf '{"id":"x","status":"done","done":"tasks/d.md","todo":null}\n' >"$REPO/tasks/tasks.jsonl"

if [ "$(id -u)" -eq 0 ]; then
  printf '  SKIP chmod unreadable (running as root)\n'
else
  chmod 000 "$REPO/tasks/reference/focus/focus.json"
  run_pm "$ROOT" "$BIN" "chmod focus"
  assert_section_eq "chmod focus section" "## focus" 'unreadable: tasks/reference/focus/focus.json is not a readable file'
  chmod 644 "$REPO/tasks/reference/focus/focus.json"

  chmod 000 "$REPO/tasks/reference/lanes.json"
  run_pm "$ROOT" "$BIN" "chmod lanes"
  assert_section_eq "chmod lanes section" "## lanes" 'unreadable: tasks/reference/lanes.json is not a readable file'
  chmod 644 "$REPO/tasks/reference/lanes.json"

  chmod 000 "$REPO/tasks/tasks.jsonl"
  run_pm "$ROOT" "$BIN" "chmod tasks"
  assert_section_eq "chmod tasks section" "## in-flight" 'unreadable: tasks/tasks.jsonl is not a readable file'
  chmod 644 "$REPO/tasks/tasks.jsonl"
fi

echo "isolated sibling scripts"

ISOL="$TMP/isol-scripts"
mkdir -p "$ISOL/scripts"
cp "$PM_BOOT" "$ISOL/scripts/pm-boot.sh"
chmod +x "$ISOL/scripts/pm-boot.sh"
cat >"$ISOL/scripts/sync-tasks.sh" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = inflight ]; then printf 'not json\n'; exit 0; fi
if [ "$1" = lint ]; then exit 0; fi
exit 0
EOF
chmod +x "$ISOL/scripts/sync-tasks.sh"
printf '#!/usr/bin/env node\nprocess.exit(0);\n' >"$ISOL/scripts/ctx-now.mjs"

FIX_ISO="$TMP/fix-iso"
setup_fixture "$FIX_ISO"
mkdir -p "$REPO/tasks/reference/focus" "$REPO/tasks/reference" "$REPO/tasks"
printf '{"on":false}\n' >"$REPO/tasks/reference/focus/focus.json"
printf '{}\n' >"$REPO/tasks/reference/lanes.json"
touch "$REPO/tasks/tasks.jsonl"

ERR="$TMP/err-iso"
OUT="$(cd "$ROOT" && env PATH="$BIN_SHARED" HOME="$HOME" CLAUDE_CONFIG_DIR="$CLAUDE_CONFIG_DIR" bash "$ISOL/scripts/pm-boot.sh" 2>"$ERR")"
RC=$?
[ "$RC" -eq 0 ] && [ -z "$(cat "$ERR" 2>/dev/null)" ] && ok "isol inflight bad rc=0 empty stderr" || bad "isol inflight rc=$RC"
assert_section_eq "isol inflight bad output" "## in-flight" 'unreadable: sync-tasks.sh inflight returned unexpected output'
echo "$OUT" | grep -q 'not json' && bad "isol inflight leaked body" || ok "isol inflight no leak"

printf '#!/usr/bin/env node\nconsole.log("leak");\nprocess.exit(3);\n' >"$ISOL/scripts/ctx-now.mjs"
OUT="$(cd "$ROOT" && env PATH="$BIN_SHARED" HOME="$HOME" CLAUDE_CONFIG_DIR="$CLAUDE_CONFIG_DIR" bash "$ISOL/scripts/pm-boot.sh" 2>"$ERR")"
RC=$?
[ "$RC" -eq 0 ] && ok "isol ctx rc3 pm rc=0" || bad "isol ctx rc3 pm rc=$RC"
assert_section_eq "isol ctx rc3 live" "## live sessions" 'unreadable: ctx-now.mjs failed (rc=3)'
echo "$OUT" | grep -q leak && bad "isol ctx rc3 leaked output" || ok "isol ctx rc3 no leak"

printf '#!/usr/bin/env node\nprocess.exit(0);\n' >"$ISOL/scripts/ctx-now.mjs"
OUT="$(cd "$ROOT" && env PATH="$BIN_SHARED" HOME="$HOME" CLAUDE_CONFIG_DIR="$CLAUDE_CONFIG_DIR" bash "$ISOL/scripts/pm-boot.sh" 2>"$ERR")"
assert_section_eq "isol ctx rc0 empty live" "## live sessions" 'unreadable: ctx-now.mjs failed (rc=0)'

echo "jq and node missing"

BIN_NO_JQ="$TMP/bin-nojq"
link_tools "$BIN_NO_JQ" bash env git python3 node dirname basename cat sed awk grep tr head printf cksum find diff mktemp
write_fake_gh "$BIN_NO_JQ"
FIXJ="$TMP/fix-jq"
setup_fixture "$FIXJ"
mkdir -p "$REPO/tasks/reference/focus" "$REPO/tasks/reference"
echo '{"on":false}' >"$REPO/tasks/reference/focus/focus.json"
echo '{}' >"$REPO/tasks/reference/lanes.json"
touch "$REPO/tasks/tasks.jsonl"
export GH_FAKE_OUT='[]'
run_pm "$ROOT" "$BIN_NO_JQ" "no jq"
assert_section_eq "no jq focus" "## focus" 'unreadable: jq not found'
assert_section_eq "no jq lanes" "## lanes" 'unreadable: jq not found'
assert_section_eq "no jq inflight" "## in-flight" 'unreadable: jq not found'
assert_section_eq "no jq pr" "## open PRs" 'unreadable: jq not found'
echo "$OUT" | grep -q '## live sessions' && ok "live with no jq" || bad "live no jq"

BIN_NO_NODE="$TMP/bin-nonode"
link_tools "$BIN_NO_NODE" bash env git jq python3 dirname basename cat sed awk grep tr head printf cksum find diff mktemp
write_fake_gh "$BIN_NO_NODE"
run_pm "$ROOT" "$BIN_NO_NODE" "no node"
assert_section_eq "no node live" "## live sessions" 'unreadable: node not found'

echo "sanitize and truncate"

FIXS="$TMP/fix-san"
setup_fixture "$FIXS"
SAN_REPO="$REPO"
BIN="$BIN_SHARED"
export GH_FAKE_OUT='[]'
mkdir -p "$REPO/tasks/reference"
python3 - "$REPO" <<'PY'
import json, os, sys
repo = sys.argv[1]
phase = "あ" * 200
topic = "あ" * 200
note = "あ" * 201
session = "S" * 300
lanes = {"workers":[{"no":1,"session":session,"task":"t","worktree":"/w","phase":phase}],"slots":{},"queues":{}}
focus = {"on":True,"topic":topic,"tasks":[],"workers":[],"since":"s"}
open(os.path.join(repo,"tasks/reference/lanes.json"),"w",encoding="utf-8").write(json.dumps(lanes,ensure_ascii=False))
open(os.path.join(repo,"tasks/reference/focus/focus.json"),"w",encoding="utf-8").write(json.dumps(focus,ensure_ascii=False))
os.makedirs(os.path.join(repo,"tasks"), exist_ok=True)
open(os.path.join(repo,"tasks/todo.md"),"w").write("x")
reg = {"id":"x","status":"planned","todo":"tasks/todo.md","updated":"u","note":note}
open(os.path.join(repo,"tasks/tasks.jsonl"),"w",encoding="utf-8").write(json.dumps(reg,ensure_ascii=False)+"\n")
PY
TOPIC200=$(python3 -c 'print("あ"*200)')
NOTE201=$(python3 -c 'print("あ"*200+"...")')
SESSION300=$(python3 -c 'print("S"*300)')
PHASE200=$(python3 -c 'print("あ"*200)')
run_pm "$ROOT" "$BIN" "sanitize run"
assert_section_eq "topic 200 exact focus" "## focus" "$(printf 'on: %s (since s)\ntasks: -\nworkers: -' "$TOPIC200")"
assert_section_eq "note 201 inflight" "## in-flight" "$(printf '1 in flight\n- [planned] x parent=- branch=- pr=- updated=u note=%s' "$NOTE201")"
echo "$OUT" | grep -Fq "session=$SESSION300" && ok "session not truncated" || bad "session trunc"
LANES_PHASE="$(section_of "## lanes")"
echo "$LANES_PHASE" | grep -Fq "phase=$PHASE200" && ! echo "$LANES_PHASE" | grep -Fq "${PHASE200}..." && ok "phase 200 exact" || bad "phase 200 trunc"

printf '%s' '{"workers":[{"no":1,"session":"s","task":"t","worktree":"/w","phase":"line1\nline2\u001bred\u2028sep"}],"slots":{},"queues":{}}' >"$REPO/tasks/reference/lanes.json"
run_pm "$ROOT" "$BIN" "phase ctrl"
PHASE_SAN="$(section_of "## lanes")"
echo "$PHASE_SAN" | grep -q 'line1 line2' && ! echo "$PHASE_SAN" | grep -q $'\x1b' && ok "phase sanitized" || bad "phase sanitize"

echo "read-only"

REPO="$SAN_REPO"
ROOT="$(git -C "$REPO" rev-parse --show-toplevel)"
tasks_snapshot
run_pm "$ROOT" "$BIN" "read-only rerun"
assert_tasks_unchanged

echo
printf 'passed %d, failed %d\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
