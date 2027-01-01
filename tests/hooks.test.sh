#!/usr/bin/env bash
# Fixture tests for .claude/hooks/ (and the mirrored .codex/ ports).
# Run: bash tests/hooks.test.sh
set -uo pipefail
unset SUGGEST_COMPACT_THRESHOLD SUGGEST_COMPACT_THRESHOLD_2 SUGGEST_COMPACT_WINDOW HOOK_PROFILE ALLOW_MAIN_COMMIT

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
NODE="${NODE:-node}"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

PASS=0
FAIL=0
ok()  { printf '  \033[32mPASS\033[0m %s\n' "$1"; PASS=$((PASS + 1)); }
bad() { printf '  \033[31mFAIL\033[0m %s\n' "$1"; FAIL=$((FAIL + 1)); }

# usage_line <input> <cache_read> <cache_creation> [extra_json]
usage_line() {
  printf '{"type":"assistant"%s,"message":{"usage":{"input_tokens":%s,"cache_read_input_tokens":%s,"cache_creation_input_tokens":%s}}}\n' \
    "${4:-}" "$1" "$2" "$3"
}

usage_line_iters() {
  printf '{"type":"assistant","message":{"usage":{"input_tokens":%s,"cache_read_input_tokens":%s,"cache_creation_input_tokens":%s,"iterations":%s}}}\n' \
    "$1" "$2" "$3" "$4"
}

# filler_line <bytes> — a record with no usage, used to inflate the file size
filler_line() {
  printf '{"type":"user","message":{"content":"%s"}}\n' "$(head -c "$1" /dev/zero | tr '\0' 'x')"
}

run_hook() { # $1=hook path, $2=transcript path -> $RC, $OUT
  OUT="$(printf '{"transcript_path":"%s"}' "$2" | "$NODE" "$REPO_ROOT/$1" 2>/dev/null)"
  RC=$?
}
run_sid() { # $1=hook path, $2=transcript path, $3=session id -> $RC, $OUT
  OUT="$(printf '{"transcript_path":"%s","session_id":"%s"}' "$2" "$3" | "$NODE" "$REPO_ROOT/$1" 2>/dev/null)"
  RC=$?
}
warned() { echo "$OUT" | grep -q 'suggest-compact'; }

# ---------------------------------------------------------------------------
# suggest-compact.mjs — warn on REAL context tokens, not transcript file size
# ---------------------------------------------------------------------------
for HOOK in .claude/hooks/suggest-compact.mjs .codex/hooks/suggest-compact.mjs; do
  echo "$HOOK"
  # .codex port is strict-only; .claude port runs on standard.
  export HOOK_PROFILE=strict

  T="$TMP/fat-file-small-context.jsonl"
  { filler_line 2000000; usage_line 500 40000 1000; } >"$T"
  run_hook "$HOOK" "$T"
  { [ "$RC" -eq 0 ] && ! warned; } && ok "2MB transcript, 41.5k real tokens -> silent" \
    || bad "file size must not drive the estimate, rc=$RC out=$OUT"

  T="$TMP/over.jsonl"
  usage_line 0 250000 0 >"$T"
  run_hook "$HOOK" "$T"
  { [ "$RC" -eq 0 ] && warned; } && ok "250k real tokens -> warns (default band 1)" \
    || bad "should warn over default threshold, rc=$RC out=$OUT"
  echo "$OUT" | grep -q 'band 1 of 2' && ok "250k real tokens -> band 1" \
    || bad "expected band 1 in message, out=$OUT"

  T="$TMP/under-default.jsonl"
  usage_line 0 150000 0 >"$T"
  run_hook "$HOOK" "$T"
  { [ "$RC" -eq 0 ] && ! warned; } && ok "150k -> silent (default threshold 200k)" \
    || bad "150k must not warn under default threshold, rc=$RC out=$OUT"

  T="$TMP/over-default.jsonl"
  usage_line 0 210000 0 >"$T"
  run_hook "$HOOK" "$T"
  { [ "$RC" -eq 0 ] && warned; } && ok "210k -> warns (default threshold 200k)" \
    || bad "210k must warn, rc=$RC out=$OUT"

  export SUGGEST_COMPACT_THRESHOLD=100000
  run_hook "$HOOK" "$TMP/fat-file-small-context.jsonl"
  { [ "$RC" -eq 0 ] && ! warned; } && ok "threshold override honored (41.5k < 100k)" \
    || bad "override should keep it silent, rc=$RC out=$OUT"
  export SUGGEST_COMPACT_THRESHOLD=40000
  run_hook "$HOOK" "$TMP/fat-file-small-context.jsonl"
  { [ "$RC" -eq 0 ] && warned; } && ok "threshold override honored (41.5k > 40k)" \
    || bad "override should warn, rc=$RC out=$OUT"
  unset SUGGEST_COMPACT_THRESHOLD

  export SUGGEST_COMPACT_THRESHOLD=not-a-number
  run_hook "$HOOK" "$TMP/fat-file-small-context.jsonl"
  { [ "$RC" -eq 0 ] && ! warned; } && ok "garbage threshold falls back to the default" \
    || bad "NaN threshold must not warn on everything, rc=$RC out=$OUT"
  unset SUGGEST_COMPACT_THRESHOLD

  export SUGGEST_COMPACT_WINDOW=200000
  T="$TMP/small-window.jsonl"
  usage_line 0 150000 0 >"$T"
  run_hook "$HOOK" "$T"
  { [ "$RC" -eq 0 ] && warned; } && ok "window override rescales the default (150k > 70% of 200k)" \
    || bad "200k window should warn at 150k, rc=$RC out=$OUT"
  unset SUGGEST_COMPACT_WINDOW

  T="$TMP/after-compact.jsonl"
  { usage_line 0 900000 0; usage_line 0 30000 0; } >"$T"
  run_hook "$HOOK" "$T"
  { [ "$RC" -eq 0 ] && ! warned; } && ok "post-compact drop -> silent (last usage, not peak)" \
    || bad "should read the latest usage, rc=$RC out=$OUT"

  T="$TMP/sidechain.jsonl"
  { usage_line 0 30000 0; usage_line 0 900000 0 ',"isSidechain":true'; } >"$T"
  run_hook "$HOOK" "$T"
  { [ "$RC" -eq 0 ] && ! warned; } && ok "sidechain usage ignored" \
    || bad "subagent usage must not count, rc=$RC out=$OUT"

  T="$TMP/big-tail.jsonl"
  { usage_line 0 250000 0; filler_line 900000; } >"$T"
  run_hook "$HOOK" "$T"
  { [ "$RC" -eq 0 ] && warned; } && ok "usage found behind a 900KB trailing record" \
    || bad "tail window too small, rc=$RC out=$OUT"

  T="$TMP/no-usage.jsonl"
  filler_line 100 >"$T"
  run_hook "$HOOK" "$T"
  { [ "$RC" -eq 0 ] && ! warned; } && ok "no usage record -> silent" \
    || bad "should fail quiet, rc=$RC out=$OUT"

  run_hook "$HOOK" "$TMP/does-not-exist.jsonl"
  { [ "$RC" -eq 0 ] && ! warned; } && ok "missing transcript -> silent" \
    || bad "should fail quiet, rc=$RC out=$OUT"

  OUT="$(printf 'not json' | "$NODE" "$REPO_ROOT/$HOOK" 2>/dev/null)"; RC=$?
  { [ "$RC" -eq 0 ] && ! warned; } && ok "malformed stdin -> silent" \
    || bad "should fail quiet, rc=$RC out=$OUT"

  export HOOK_PROFILE=minimal
  run_hook "$HOOK" "$TMP/over.jsonl"
  { [ "$RC" -eq 0 ] && ! warned; } && ok "HOOK_PROFILE=minimal -> silent" \
    || bad "minimal must no-op, rc=$RC out=$OUT"
  export HOOK_PROFILE=strict

  export SUGGEST_COMPACT_THRESHOLD=200000
  T="$TMP/iters-top-over-last-under.jsonl"
  usage_line_iters 400000 0 0 \
    '[{"type":"message","input_tokens":0,"cache_read_input_tokens":250000,"cache_creation_input_tokens":0},{"type":"message","input_tokens":0,"cache_read_input_tokens":150000,"cache_creation_input_tokens":0}]' \
    >"$T"
  run_hook "$HOOK" "$T"
  { [ "$RC" -eq 0 ] && ! warned; } && ok "iterations: top sum over threshold, last message under -> silent" \
    || bad "must use last message not top sum, rc=$RC out=$OUT"

  T="$TMP/iters-last-over.jsonl"
  usage_line_iters 100000 0 0 \
    '[{"type":"message","input_tokens":0,"cache_read_input_tokens":100000,"cache_creation_input_tokens":0},{"type":"message","input_tokens":0,"cache_read_input_tokens":210000,"cache_creation_input_tokens":0}]' \
    >"$T"
  run_hook "$HOOK" "$T"
  { [ "$RC" -eq 0 ] && warned; } && ok "iterations: last message over threshold -> warns" \
    || bad "last message should drive band, rc=$RC out=$OUT"

  T="$TMP/iters-first-over-last-under.jsonl"
  usage_line_iters 100000 0 0 \
    '[{"type":"message","input_tokens":0,"cache_read_input_tokens":210000,"cache_creation_input_tokens":0},{"type":"message","input_tokens":0,"cache_read_input_tokens":150000,"cache_creation_input_tokens":0}]' \
    >"$T"
  run_hook "$HOOK" "$T"
  { [ "$RC" -eq 0 ] && ! warned; } && ok "iterations: first message over, last under -> silent" \
    || bad "must not use first message, rc=$RC out=$OUT"

  T="$TMP/iters-advisor-tail.jsonl"
  usage_line_iters 100000 0 0 \
    '[{"type":"message","input_tokens":0,"cache_read_input_tokens":150000,"cache_creation_input_tokens":0},{"type":"advisor_message","input_tokens":300000,"cache_read_input_tokens":0,"cache_creation_input_tokens":0}]' \
    >"$T"
  run_hook "$HOOK" "$T"
  { [ "$RC" -eq 0 ] && ! warned; } && ok "iterations: advisor tail ignored, last message under -> silent" \
    || bad "advisor_message must not count, rc=$RC out=$OUT"

  T="$TMP/iters-empty-top-over.jsonl"
  usage_line_iters 250000 0 0 '[]' >"$T"
  run_hook "$HOOK" "$T"
  { [ "$RC" -eq 0 ] && warned; } && ok "iterations: empty array falls back to top sum -> warns" \
    || bad "empty iterations must use top, rc=$RC out=$OUT"

  T="$TMP/iters-no-message.jsonl"
  usage_line_iters 250000 0 0 \
    '[{"type":"advisor_message","input_tokens":0,"cache_read_input_tokens":100000,"cache_creation_input_tokens":0},null]' \
    >"$T"
  run_hook "$HOOK" "$T"
  { [ "$RC" -eq 0 ] && warned; } && ok "iterations: no message entries falls back to top sum -> warns" \
    || bad "missing message must use top, rc=$RC out=$OUT"
  unset SUGGEST_COMPACT_THRESHOLD

  T="$TMP/def-199999.jsonl"; usage_line 0 199999 0 >"$T"
  run_hook "$HOOK" "$T"
  { [ "$RC" -eq 0 ] && ! warned; } && ok "default 199999 -> silent" \
    || bad "199999 below default threshold, rc=$RC out=$OUT"
  T="$TMP/def-200000.jsonl"; usage_line 0 200000 0 >"$T"
  run_hook "$HOOK" "$T"
  { [ "$RC" -eq 0 ] && warned && echo "$OUT" | grep -q 'band 1 of 2'; } && ok "default 200000 -> band 1" \
    || bad "200000 must be band 1, rc=$RC out=$OUT"

  T="$TMP/def-input-210k.jsonl"; usage_line 210000 0 0 >"$T"
  run_hook "$HOOK" "$T"
  { [ "$RC" -eq 0 ] && warned && echo "$OUT" | grep -q 'band 1 of 2'; } && ok "input_tokens alone 210k -> band 1" \
    || bad "input_tokens 210k band 1, rc=$RC out=$OUT"
  T="$TMP/def-cache-read-210k.jsonl"; usage_line 0 210000 0 >"$T"
  run_hook "$HOOK" "$T"
  { [ "$RC" -eq 0 ] && warned && echo "$OUT" | grep -q 'band 1 of 2'; } && ok "cache_read alone 210k -> band 1" \
    || bad "cache_read 210k band 1, rc=$RC out=$OUT"
  T="$TMP/def-cache-create-210k.jsonl"; usage_line 0 0 210000 >"$T"
  run_hook "$HOOK" "$T"
  { [ "$RC" -eq 0 ] && warned && echo "$OUT" | grep -q 'band 1 of 2'; } && ok "cache_creation alone 210k -> band 1" \
    || bad "cache_creation 210k band 1, rc=$RC out=$OUT"
  T="$TMP/def-279999.jsonl"; usage_line 0 279999 0 >"$T"
  run_hook "$HOOK" "$T"
  { [ "$RC" -eq 0 ] && warned && echo "$OUT" | grep -q 'band 1 of 2'; } && ok "default 279999 -> band 1" \
    || bad "279999 must be band 1, rc=$RC out=$OUT"
  T="$TMP/def-280000.jsonl"; usage_line 0 280000 0 >"$T"
  run_hook "$HOOK" "$T"
  { [ "$RC" -eq 0 ] && warned && echo "$OUT" | grep -q 'band 2 of 2'; } && ok "default 280000 -> band 2" \
    || bad "280000 must be band 2, rc=$RC out=$OUT"

  export SUGGEST_COMPACT_WINDOW=1000000
  T="$TMP/win-699999.jsonl"; usage_line 0 699999 0 >"$T"
  run_hook "$HOOK" "$T"
  { [ "$RC" -eq 0 ] && ! warned; } && ok "window 1M: 699999 -> silent" \
    || bad "699999 below 700k threshold, rc=$RC out=$OUT"
  T="$TMP/win-700000.jsonl"; usage_line 0 700000 0 >"$T"
  run_hook "$HOOK" "$T"
  { [ "$RC" -eq 0 ] && warned && echo "$OUT" | grep -q 'band 1 of 2'; } && ok "window 1M: 700000 -> band 1" \
    || bad "700000 band 1, rc=$RC out=$OUT"
  T="$TMP/win-849999.jsonl"; usage_line 0 849999 0 >"$T"
  run_hook "$HOOK" "$T"
  { [ "$RC" -eq 0 ] && warned && echo "$OUT" | grep -q 'band 1 of 2'; } && ok "window 1M: 849999 -> band 1" \
    || bad "849999 band 1, rc=$RC out=$OUT"
  T="$TMP/win-850000.jsonl"; usage_line 0 850000 0 >"$T"
  run_hook "$HOOK" "$T"
  { [ "$RC" -eq 0 ] && warned && echo "$OUT" | grep -q 'band 2 of 2'; } && ok "window 1M: 850000 -> band 2" \
    || bad "850000 band 2, rc=$RC out=$OUT"
  unset SUGGEST_COMPACT_WINDOW

  export SUGGEST_COMPACT_THRESHOLD=100000
  T="$TMP/th1-139999.jsonl"; usage_line 0 139999 0 >"$T"
  run_hook "$HOOK" "$T"
  { [ "$RC" -eq 0 ] && warned && echo "$OUT" | grep -q 'band 1 of 2'; } && ok "threshold 100k only: 139999 -> band 1" \
    || bad "139999 band 1, rc=$RC out=$OUT"
  T="$TMP/th1-140000.jsonl"; usage_line 0 140000 0 >"$T"
  run_hook "$HOOK" "$T"
  { [ "$RC" -eq 0 ] && warned && echo "$OUT" | grep -q 'band 2 of 2'; } && ok "threshold 100k only: 140000 -> band 2" \
    || bad "140000 band 2, rc=$RC out=$OUT"
  unset SUGGEST_COMPACT_THRESHOLD

  export SUGGEST_COMPACT_THRESHOLD_2=250000
  T="$TMP/t2-249999.jsonl"; usage_line 0 249999 0 >"$T"
  run_hook "$HOOK" "$T"
  { [ "$RC" -eq 0 ] && warned && echo "$OUT" | grep -q 'band 1 of 2'; } && ok "threshold_2=250k: 249999 -> band 1" \
    || bad "249999 band 1, rc=$RC out=$OUT"
  T="$TMP/t2-250000.jsonl"; usage_line 0 250000 0 >"$T"
  run_hook "$HOOK" "$T"
  { [ "$RC" -eq 0 ] && warned && echo "$OUT" | grep -q 'band 2 of 2'; } && ok "threshold_2=250k: 250000 -> band 2" \
    || bad "250000 band 2, rc=$RC out=$OUT"
  unset SUGGEST_COMPACT_THRESHOLD_2
  export SUGGEST_COMPACT_WINDOW=1000000
  export SUGGEST_COMPACT_THRESHOLD_2=750000
  T="$TMP/t2-win-750k.jsonl"; usage_line 0 750000 0 >"$T"
  run_hook "$HOOK" "$T"
  { [ "$RC" -eq 0 ] && warned && echo "$OUT" | grep -q 'band 2 of 2'; } && ok "window 1M + threshold_2=750k: 750000 -> band 2" \
    || bad "750000 band 2 with explicit t2, rc=$RC out=$OUT"
  unset SUGGEST_COMPACT_WINDOW SUGGEST_COMPACT_THRESHOLD_2

  for bad_t2 in 200000 150000 not-a-number; do
    export SUGGEST_COMPACT_THRESHOLD_2=$bad_t2
    T="$TMP/t2-invalid-$bad_t2.jsonl"; usage_line 0 279999 0 >"$T"
    run_hook "$HOOK" "$T"
    { [ "$RC" -eq 0 ] && warned && echo "$OUT" | grep -q 'band 1 of 2'; } \
      && ok "invalid threshold_2=$bad_t2: 279999 -> band 1" \
      || bad "279999 band 1 with bad t2=$bad_t2, rc=$RC out=$OUT"
    T="$TMP/t2-invalid-${bad_t2}-b2.jsonl"; usage_line 0 280000 0 >"$T"
    run_hook "$HOOK" "$T"
    { [ "$RC" -eq 0 ] && warned && echo "$OUT" | grep -q 'band 2 of 2'; } \
      && ok "invalid threshold_2=$bad_t2: 280000 -> band 2" \
      || bad "280000 band 2 with bad t2=$bad_t2, rc=$RC out=$OUT"
    unset SUGGEST_COMPACT_THRESHOLD_2
  done

  export SUGGEST_COMPACT_THRESHOLD=300000
  export SUGGEST_COMPACT_WINDOW=200000
  T="$TMP/win-below-th-419999.jsonl"; usage_line 0 419999 0 >"$T"
  run_hook "$HOOK" "$T"
  { [ "$RC" -eq 0 ] && warned && echo "$OUT" | grep -q 'band 1 of 2'; } && ok "window below threshold: 419999 -> band 1" \
    || bad "419999 band 1, rc=$RC out=$OUT"
  T="$TMP/win-below-th-420000.jsonl"; usage_line 0 420000 0 >"$T"
  run_hook "$HOOK" "$T"
  { [ "$RC" -eq 0 ] && warned && echo "$OUT" | grep -q 'band 2 of 2'; } && ok "window below threshold: 420000 -> band 2" \
    || bad "420000 band 2, rc=$RC out=$OUT"
  unset SUGGEST_COMPACT_THRESHOLD SUGGEST_COMPACT_WINDOW

  export SUGGEST_COMPACT_STATE_DIR="$TMP/no-such-state-dir"
  export SUGGEST_COMPACT_THRESHOLD=200000
  T="$TMP/stamp-band1.jsonl"; usage_line 0 210000 0 >"$T"
  T2="$TMP/stamp-band2.jsonl"; usage_line 0 290000 0 >"$T2"
  run_sid "$HOOK" "$T" stamp-sid
  { [ "$RC" -eq 0 ] && ! warned; } && ok "unwritable state dir + session_id band 1 -> silent" \
    || bad "stamp failure must silence band 1, rc=$RC out=$OUT"
  run_sid "$HOOK" "$T2" stamp-sid
  { [ "$RC" -eq 0 ] && ! warned; } && ok "unwritable state dir + session_id band 2 -> silent" \
    || bad "stamp failure must silence band 2, rc=$RC out=$OUT"
  run_hook "$HOOK" "$T"
  { [ "$RC" -eq 0 ] && warned; } && ok "unwritable state dir without session_id -> warns" \
    || bad "no session_id must still warn, rc=$RC out=$OUT"
  run_hook "$HOOK" "$T2"
  { [ "$RC" -eq 0 ] && warned; } && ok "unwritable state dir without session_id band 2 -> warns" \
    || bad "no session_id must still warn band 2, rc=$RC out=$OUT"
  unset SUGGEST_COMPACT_STATE_DIR SUGGEST_COMPACT_THRESHOLD
  unset HOOK_PROFILE
done

# ---------------------------------------------------------------------------
# git-guard.sh — block main commits / --no-verify / force-push at main, and
# judge the branch where the git command will actually run (the `cd` chain),
# without letting quoted text move that judgement.
# ---------------------------------------------------------------------------

# A throwaway repo on a feature branch, standing in for a sibling worktree.
GG_WT="$TMP/gg-worktree"
mkdir -p "$GG_WT"
git -C "$GG_WT" init -q
git -C "$GG_WT" config user.email hooks@test
git -C "$GG_WT" config user.name hooks
git -C "$GG_WT" commit -q --allow-empty -m init
git -C "$GG_WT" checkout -q -b feature/probe

# A throwaway repo on main, standing in for the checkout the hook runs from.
GG_MAIN="$TMP/gg-main"
mkdir -p "$GG_MAIN"
git -C "$GG_MAIN" init -q -b main
git -C "$GG_MAIN" config user.email hooks@test
git -C "$GG_MAIN" config user.name hooks
git -C "$GG_MAIN" commit -q --allow-empty -m init

for repo in "$GG_WT" "$GG_MAIN"; do
  mkdir -p "$repo/tasks/reference"
  echo '# none' >"$repo/tasks/reference/private-names.txt"
done

guard() { # $1=hook path, $2=command string, $3=cwd (default: a main checkout) -> $RC
  OUT="$(cd "${3:-$GG_MAIN}" && printf '{"tool_input":{"command":%s}}' \
    "$(printf '%s' "$2" | jq -Rs .)" | bash "$REPO_ROOT/$1" 2>&1)"
  RC=$?
}
blocked() { [ "$RC" -eq 2 ]; }
passes() { [ "$RC" -eq 0 ]; }

gg_cases() { # $1=blocked|passes $2=cwd $3=expected reason; one command per line on stdin
  local line
  while IFS= read -r line; do
    line="${line//@WT@/$GG_WT}"
    line="${line//@MAIN@/$GG_MAIN}"
    line="${line//@TMP@/$TMP}"
    line="${line//@TAB@/$'\t'}"
    HOME="$TMP" guard "$HOOK" "$line" "$2"
    { "$1" && [[ "$OUT" == *"$3"* ]]; } && ok "$1 in ${2##*/}: $line" \
      || bad "$1 in ${2##*/}: $line (rc=$RC out=$OUT)"
  done
}

for HOOK in .claude/hooks/git-guard.sh .codex/hooks/git-guard.sh; do
  echo "$HOOK"
  export HOOK_PROFILE=strict

  guard "$HOOK" "git commit -m x"
  blocked && ok "plain commit on main -> blocked" \
    || bad "main commit must block, rc=$RC out=$OUT"

  guard "$HOOK" "git commit --no-verify -m x"
  blocked && ok "--no-verify -> blocked" || bad "must block, rc=$RC out=$OUT"

  guard "$HOOK" "git push --force origin main"
  blocked && ok "force-push at main -> blocked" || bad "must block, rc=$RC out=$OUT"

  # The false block this hook existed to fix: the commit lands in a sibling
  # worktree on a feature branch, not in the checkout the hook runs from.
  guard "$HOOK" "cd $GG_WT && git commit -m x"
  { ! blocked; } && ok "cd <feature worktree> && commit -> allowed" \
    || bad "false block on worktree commit, rc=$RC out=$OUT"

  # Relative `cd`s must compose, or the same false block comes back.
  guard "$HOOK" "cd $(dirname "$GG_WT") && cd $(basename "$GG_WT") && git commit -m x"
  { ! blocked; } && ok "relative cd chain composes -> allowed" \
    || bad "cd chain not composed, rc=$RC out=$OUT"

  # A path inside the commit message must NOT move the branch lookup, or the
  # guard can be talked out of protecting main.
  guard "$HOOK" "git commit -m 'ported from $GG_WT'"
  blocked && ok "path quoted in message does not move the lookup -> blocked" \
    || bad "quoted path moved branch resolution, rc=$RC out=$OUT"

  # Unresolvable targets must fail closed, not fall through to allow.
  guard "$HOOK" "cd $TMP/gg-does-not-exist && git commit -m x"
  blocked && ok "nonexistent cd target -> fails closed" \
    || bad "must fail closed, rc=$RC out=$OUT"

  guard "$HOOK" "cd && git commit -m x"
  blocked && ok "bare cd -> fails closed" || bad "must fail closed, rc=$RC out=$OUT"

  # Escape hatch and non-git commands stay unaffected.
  guard "$HOOK" "ALLOW_MAIN_COMMIT=1 git commit -m x"
  { ! blocked; } && ok "ALLOW_MAIN_COMMIT=1 -> allowed" \
    || bad "override ignored, rc=$RC out=$OUT"

  guard "$HOOK" "echo 'git commit --no-verify'"
  { ! blocked; } && ok "git mentioned inside echo -> allowed" \
    || bad "false positive on quoted mention, rc=$RC out=$OUT"

  guard "$HOOK" "git push --force origin main"
  grep -q 'Push to your feature branch instead' <<< "$OUT" \
    && ok "force-push block message carries remediation hint" \
    || bad "hint missing, out=$OUT"

  GG_DOC="$TMP/gg-docs"
  mkdir -p "$GG_DOC/sub"
  printf 'summary\n\nGenerated with Claude Code\n' >"$GG_DOC/sig.md"
  printf 'summary only\n' >"$GG_DOC/clean.md"
  printf 'see https://claude.ai/code/session_abc\n' >"$GG_DOC/sub/rel.md"

  pr_blocked() { # $1=label $2=command
    guard "$HOOK" "$2"
    blocked && ok "$1 -> blocked" || bad "$1 must block, rc=$RC out=$OUT"
  }
  pr_allowed() { # $1=label $2=command
    guard "$HOOK" "$2"
    [ "$RC" -eq 0 ] && ok "$1 -> allowed" || bad "$1 must exit 0, rc=$RC out=$OUT"
  }

  pr_blocked "inline signature" "gh pr create --title t --body 'x Generated with [Claude Code]'"
  pr_blocked "inline Cursor signature" "gh pr create --title t --body 'Generated with Cursor'"
  pr_blocked "inline session URL" "gh pr create --title t --body 'https://claude.ai/code/session_01abc'"
  pr_blocked "mixed-case pattern" "gh pr create --title t --body 'GENERATED WITH claude code'"
  pr_blocked "--body-file relative after cd" "cd $GG_DOC/sub && gh pr create --title t --body-file rel.md"
  pr_blocked "--body-file= absolute" "gh pr create --title t --body-file=$GG_DOC/sig.md"
  pr_blocked "-F file" "gh pr create --title t -F $GG_DOC/sig.md"
  pr_blocked "-Ffile" "gh pr create --title t -F$GG_DOC/sig.md"
  pr_blocked 'cat substitution' "gh pr create --title t --body \"\$(cat $GG_DOC/sig.md)\""
  pr_blocked 'redirect substitution' "gh pr create --title t --body \"\$(< $GG_DOC/sig.md)\""
  pr_blocked "absolute path gh" "/usr/bin/gh pr create --body 'Generated with Claude Code'"
  pr_blocked "env-prefixed gh pr edit" "env FOO=1 gh pr edit 1 --body 'Generated with Claude Code'"
  pr_blocked "gh pr comment" "gh pr comment 1 --body 'Generated with Claude Code'"

  pr_allowed "issue create with 'Improve' title" "gh issue create --title 'Improve docs' --body 'Generated with Claude Code'"
  pr_allowed "pr view --comments" "gh pr view 1 --comments 'Generated with Claude Code'"
  pr_allowed "other absolute executable wrapping gh text" "/bin/echo gh pr create --body 'Generated with Claude Code'"
  pr_blocked "-R repo flag before pr" "gh -R owner/repo pr create --body 'Generated with Claude Code'"
  pr_blocked "--repo= flag before pr" "gh --repo=owner/repo pr edit 1 --body 'Generated with Claude Code'"
  pr_blocked "continuation between gh tokens" "gh pr \\
  create --body 'Generated with Claude Code'"
  pr_blocked "continuation before --body-file" "gh pr create --title t \\
  --body-file $GG_DOC/sig.md"
  pr_blocked "cd away after the gh command" "cd $GG_DOC/sub && gh pr create -t t -F rel.md && cd $GG_DOC"
  guard "$HOOK" "cd $GG_WT && git commit \\
  --no-verify -m x"
  blocked && ok "continuation before --no-verify -> blocked" || bad "must block, rc=$RC out=$OUT"

  pr_blocked "signature joined by a continuation" "gh pr create --title t --body 'Generated with\\
Cursor'"
  pr_blocked "continuation after the body file" "gh pr create --title t --body-file $GG_DOC/sig.md \\
  --draft"
  pr_blocked "body file named on its own line" "gh pr create --title t --body 'a
b' --body-file $GG_DOC/sig.md"
  pr_blocked "tab after gh" "gh"$'\t'"pr create --body 'Generated with Claude Code'"
  pr_allowed "tab after gh, clean body" "gh"$'\t'"pr create --body 'all good'"
  pr_blocked "timeout before gh" "timeout 60 gh pr create --body 'Generated with Claude Code'"

  long_body="$(awk 'BEGIN { for (i = 0; i < 1400; i++) print "- changed `a` in (b); see note " i }')"
  for ending in "" "Generated with Cursor"; do
    started="$(perl -MTime::HiRes=time -e 'printf "%d", time * 1000')"
    guard "$HOOK" "gh pr create --title t --body '$long_body
$ending'"
    took=$(($(perl -MTime::HiRes=time -e 'printf "%d", time * 1000') - started))
    want=0
    [ -z "$ending" ] || want=2
    { [ "$RC" -eq "$want" ] && [ "$took" -lt 3000 ]; } && ok "a 50 KB body ending in [$ending] is judged in $took ms" \
      || bad "a 50 KB body ending in [$ending]: rc=$RC, $took ms"
  done

  pr_allowed "clean body" "gh pr create --title t --body 'all good'"
  pr_allowed "clean body file" "gh pr create --title t --body-file $GG_DOC/clean.md"
  pr_allowed "signature in echo" "echo 'Generated with Claude Code'"
  pr_allowed "gh issue create" "gh issue create --body 'Generated with Claude Code'"
  pr_allowed "gh pr view" "gh pr view 1 'Generated with Claude Code'"
  pr_allowed "unreadable body file" "gh pr create --title t --body-file $GG_DOC/missing.md"

  echo "$HOOK rules"
  gg_cases blocked "$GG_MAIN" 'on main is forbidden' <<'CASES'
(git commit -m x)
/usr/bin/git commit -m x
env git commit -m x
command git commit -m x
git -C . commit -m x
git -C "@WT@" -C "@MAIN@" commit -m x
git -c user.name=a commit -m x
git --no-pager commit -m x
git -P commit -m x
git --git-dir .git commit -m x
git --work-tree=. commit -m x
git --work-tree . --namespace n commit -m x
git --config-env user.name=HOME commit -m x
git --exec-path=/x --no-optional-locks commit -m x
git -C "@WT@" status; git commit -m x
git -C "@WT@/no such dir" commit -m x
git@TAB@commit -m x
/usr/bin/git@TAB@commit@TAB@-m x
git -C ~/gg-worktree -C ~/gg-main commit -m x
git -C "~/gg-worktree" commit -m x
git -C '~/gg-worktree' commit -m x
cd "~/gg-worktree" && git commit -m x
cd -P "@WT@/no such dir" && git commit -m x
timeout 5 git commit -m x
timeout -k 1 -s KILL 5 git commit -m x
nice -n 5 git commit -m x
noglob git commit -m x
if true; then git commit -m x; fi
echo done && git commit -F - <<< x
(cd "@WT@" && git status); git commit -m x
(cd "@WT@"); git commit -m x
(cd "@WT@"; (cd . && ls); ls "a)"); git commit -m x
(cd "@WT@" && ls); (cd . && git commit -m x)
out="$(cd . && git commit -m x 2>&1)"
out="$(cd "@WT@" && git status)"; git commit -m x
CASES
  gg_cases passes "$GG_MAIN" '' <<'CASES'
git -C @WT@ commit -m x
git -C "@WT@" commit -m x
git -C '@TMP@' -C gg-worktree commit -m x
git@TAB@-C@TAB@@WT@ commit -m x
git@TAB@status
cd@TAB@@WT@ && git commit -m x
git -C ~/gg-worktree commit -m x
git -C ~/"gg-worktree" commit -m x
cd ~/gg-worktree && git commit -m x
cd -P @WT@ && git commit -m x
timeout 5 git -C @WT@ commit -m x
timeout 5 git status
git --no-pager -C @WT@ -c a.b=c commit -m x
(cd "@WT@" && git commit -m x)
cd "@WT@" >/dev/null && git commit -m x
(cd "@WT@" && (ls; echo "a)") && n=$(ls) && git commit -m "x (y")
cd "@WT@" && (ls) && git commit -m x
out="$(cd "@WT@" && git commit -m x 2>&1)"
ALLOW_MAIN_COMMIT=1 git -C . commit -m x
cd @MAIN@ && ALLOW_MAIN_COMMIT=1 git commit -m x
git --no-pager log
git log --grep commit
echo 'a && git commit -m x'
echo "a; git push -f origin main"
grep -n "git commit" notes.md
CASES

  gg_cases blocked "$GG_WT" "'git commit --no-verify'/'-n' is forbidden" <<'CASES'
git commit --no-verify -m x
git commit --no-veri -m x
git commit --no-verif -m x
git commit -m x --no-verify
git commit -m "fix: a" -n
git commit -m -n -n
git commit -nm x
git commit -anm x
git commit -an
git commit --message x -n
git commit -S -n -m x
git -C . commit -n -m x
git@TAB@commit@TAB@-n -m x
timeout 5 git commit -n -m x
cd -P @MAIN@ && git commit -n -m x
git --no-pager commit --no-verify -m x
(git commit -m x --no-verify)
/usr/bin/git commit "--no-verify" -m x
git commit -F - --no-verify <<< x
git commit -m "$(printf "a b")" --no-verify
git commit -m x -n>/dev/null
ALLOW_MAIN_COMMIT=1 git commit --no-verify -m x
CASES
  gg_cases passes "$GG_WT" '' <<'CASES'
git commit -m x
git commit -mn
git commit -am n
git commit -amn
git commit -m -n
git commit -m "-n"
git commit --message --no-verify
git commit -F -n
git commit -Cn
git commit -c -n
git commit -tn
git commit -un -m x
git commit -Sn -m x
git commit --no-verbose -m x
git commit --no-verb -m x
git commit -m x -- -n
git commit -m "fix; git push -f origin main"
git commit -m "describe --no-verify and -n"
git commit -m "$(printf "%s" "a -n b")"
git commit -m "use LEFTHOOK=0 git commit"
git log -n 3
git push --no-verify origin feature/probe
git push -n origin feature/probe
CASES

  gg_cases blocked "$GG_WT" 'switching the git hooks off' <<'CASES'
LEFTHOOK=0 git commit -m x
LEFTHOOK=false git commit -m x
LEFTHOOK="0" git commit -m x
A=1 LEFTHOOK=0 git commit -m x
env LEFTHOOK=0 git commit -m x
(LEFTHOOK=0 git commit -m x)
LEFTHOOK=0 git push origin feature/probe
export LEFTHOOK=0 && git commit -m x
export LEFTHOOK=false; cd . && git push
ALLOW_MAIN_COMMIT=1 LEFTHOOK=0 git commit -m x
git -c core.hooksPath=/dev/null commit -m x
git -c CORE.HOOKSPATH= commit -m x
git -c "core.hookspath=/dev/null" push
git -c a.b=c -c core.hooksPath=x -C . commit -m x
git --config-env=core.hooksPath=X commit -m x
git --config-env core.hooksPath=X commit -m x
git --config-env=CORE.hookspath=X push
CASES
  gg_cases blocked "$GG_WT" 'Remove LEFTHOOK=0 / -c core.hooksPath from the command' <<'CASES'
LEFTHOOK=0 git commit -m x
git -c core.hooksPath=/dev/null push
CASES
  gg_cases blocked "$GG_WT" 'direct '"'git commit'"' on main' <<'CASES'
cd -P @MAIN@ && git commit -m x
cd ~/gg-main && git commit -m x
git -C ~/gg-main commit -m x
CASES
  gg_cases blocked "$GG_WT" "writing core.hooksPath" <<'CASES'
git config core.hooksPath /dev/null
git config core.hookspath ""
git config --global core.hooksPath /tmp/h
git config --local --add core.hooksPath /tmp/h
git config --type path core.hooksPath /tmp/h
git config set core.hooksPath /tmp/h
git config set --global core.hooksPath /tmp/h
git -C . config core.hooksPath x
git config -f x core.hooksPath y
git config --file x core.hooksPath y
git config --file=x core.hooksPath y
git@TAB@config core.hooksPath x
CASES
  gg_cases blocked "$GG_WT" "If the path really has to change, ask a human" <<'CASES'
git config core.hooksPath /dev/null
CASES
  gg_cases passes "$GG_WT" '' <<'CASES'
LEFTHOOK=1 git commit -m x
LEFTHOOK=0 git status
LEFTHOOK=0 pnpm install; git commit -m x
export LEFTHOOK=0; export LEFTHOOK=1; git commit -m x
git config core.hooksPath
git config core.hooksPath 2>/dev/null
git config --get core.hooksPath
git config -f x core.hooksPath
git config --file x --get core.hooksPath
git --config-env=user.name=X commit -m x
git --config-env user.name=core.hooksPath commit -m x
git --config-env=core.hooksPath=X status
git config --global --get core.hooksPath
git config get core.hooksPath
git config --unset core.hooksPath
git config unset --global core.hooksPath
git config user.name core.hooksPath
git config -l
CASES

  gg_cases blocked "$GG_WT" "force-push targeting 'main'" <<'CASES'
git push -f origin main
git push origin main -f
git push --force origin main
git push --force-with-lease origin main
git push --force-with-lease=main:abc origin HEAD:main
git push --force-if-includes origin main
git push -uf origin main
git push -fu origin main
git push origin +main
git push origin +HEAD:main
git push origin +refs/heads/main
git push origin "+HEAD:refs/heads/main"
git push origin feature/probe +main
git push -o ci.skip -f origin main
git -C . push -f origin main
(git push -f origin main)
git push -f origin main>/dev/null
git -C @MAIN@ push -f origin feature/probe
CASES
  gg_cases blocked "$GG_MAIN" "force-push targeting 'main'" <<'CASES'
git push -f
git push --force origin feature/probe
git push -uf origin feature/probe
CASES
  gg_cases blocked "$GG_WT" "deleting 'main'" <<'CASES'
git push origin --delete main
git push --delete origin main
git push -d origin main
git push origin -d feature/probe main
git push origin :main
git push origin :refs/heads/main
CASES
  gg_cases blocked "$GG_WT" "git push --mirror" <<'CASES'
git push --mirror
git push --mirror origin
CASES
  gg_cases passes "$GG_WT" '' <<'CASES'
git push
git push -f
git push -f origin feature/probe
git push -f origin feature/main-page
git push --force-with-lease origin domain
git push origin +feature/main-page
git push -f origin main:feature/probe
git push origin --delete feature/main-page
git push -o -f origin main
gh pr merge 1 --squash --delete-branch
CASES
  gg_cases passes "$GG_MAIN" '' <<'CASES'
git push origin main
git push origin HEAD:main
git push -u origin main
git push --no-verify origin main
git push -n origin main
git push origin --delete feature/probe
git -C @WT@ push -f origin feature/probe
CASES

  guard "$HOOK" "cat > n.md <<'EOF'
Never run git commit --no-verify.
git commit --no-verify
EOF"
  passes && ok "flag inside a here-document written to a file -> allowed" \
    || bad "false positive on a here-document, rc=$RC out=$OUT"

  guard "$HOOK" "bash <<EOF
git commit --no-verify -m x
EOF" "$GG_WT"
  { blocked && [[ "$OUT" == *"'git commit --no-verify'/'-n' is forbidden"* ]]; } \
    && ok "here-document fed to bash -> blocked" || bad "must block, rc=$RC out=$OUT"

  guard "$HOOK" "git commit -F - <<'EOF'
it's a note; git push -f origin main -n
EOF" "$GG_WT"
  passes && ok "message in a here-document -> allowed" \
    || bad "false positive on a message, rc=$RC out=$OUT"

  guard_raw() { # $1=stdin $2=hook path -> $RC, $OUT
    OUT="$(cd "$GG_WT" && printf '%s' "$1" | bash "$2" 2>&1)"
    RC=$?
  }
  for input in 'not json' '' '{"tool_input":'; do
    guard_raw "$input" "$REPO_ROOT/$HOOK"
    { blocked && grep -q 'JSON' <<< "$OUT"; } && ok "unreadable input [$input] -> blocked" \
      || bad "unreadable input [$input] must block, rc=$RC out=$OUT"
  done
  for input in '{}' '{"tool_input":{}}' '{"tool_input":{"command":""}}'; do
    guard_raw "$input" "$REPO_ROOT/$HOOK"
    passes && ok "no command [$input] -> allowed" || bad "[$input] must exit 0, rc=$RC out=$OUT"
  done

  GG_STATUS='{"tool_input":{"command":"git status"}}'
  GG_COPY="$TMP/gg-copy"
  rm -rf "$GG_COPY"
  mkdir -p "$GG_COPY/hooks/x" "$GG_COPY/scripts/lib"
  cp "$REPO_ROOT/$HOOK" "$GG_COPY/hooks/x/git-guard.sh"
  cp -R "$REPO_ROOT/$(dirname "$HOOK")/lib" "$GG_COPY/hooks/x/lib"
  gg_copy_blocks() { # $1=label $2=expected reason
    guard_raw "$GG_STATUS" "$GG_COPY/hooks/x/git-guard.sh"
    { blocked && grep -q "$2" <<< "$OUT"; } && ok "$1 -> blocked" || bad "$1 must block, rc=$RC out=$OUT"
  }
  gg_copy_blocks "shared libs are missing" 'failed to load'
  cp "$REPO_ROOT/scripts/lib/protected.sh" "$GG_COPY/scripts/lib/"
  gg_copy_blocks "shell-scan lib is missing" 'failed to load'
  : >"$GG_COPY/scripts/lib/shell-scan.sh"
  gg_copy_blocks "shell-scan lib is empty" 'failed to load'
  cp "$REPO_ROOT/scripts/lib/shell-scan.sh" "$GG_COPY/scripts/lib/"
  guard_raw "$GG_STATUS" "$GG_COPY/hooks/x/git-guard.sh"
  passes && ok "the copy with both libs -> allowed" || bad "the copy must work, rc=$RC out=$OUT"
  guard_raw '{"tool_input":{"command":"git push origin feature/probe"}}' "$GG_COPY/hooks/x/git-guard.sh"
  { blocked && [[ "$OUT" == *"テンプレートから scripts/check-push.sh を写すよう人間に頼"* ]]; } \
    && ok "push without check-push.sh -> blocked" || bad "push without the check must block, rc=$RC out=$OUT"
  for command in "git push origin no-such-branch" "git push origin :old" "git commit -m x"; do
    guard_raw "$(jq -n --arg command "$command" '{tool_input: {command: $command}}')" "$GG_COPY/hooks/x/git-guard.sh"
    passes && ok "without check-push.sh: $command -> allowed" || bad "$command must pass, rc=$RC out=$OUT"
  done
  printf 'shell_segments() { return 1; }\n' >>"$GG_COPY/scripts/lib/shell-scan.sh"
  gg_copy_blocks "splitting fails" 'split the command'
  for broken in "segment_words|read the words" "strip_command_prefix|find the command position"; do
    cp "$REPO_ROOT/scripts/lib/shell-scan.sh" "$GG_COPY/scripts/lib/"
    printf '%s() { return 1; }\n' "${broken%%|*}" >>"$GG_COPY/scripts/lib/shell-scan.sh"
    gg_copy_blocks "${broken%%|*} fails" "${broken#*|}"
  done

  mkdir -p "$TMP/gg-bin"
  for tool in bash cat dirname git awk grep sed tr; do ln -sf "$(command -v "$tool")" "$TMP/gg-bin/$tool"; done
  OUT="$(cd "$GG_WT" && printf '%s' "$GG_STATUS" | env PATH="$TMP/gg-bin" bash "$REPO_ROOT/$HOOK" 2>&1)"
  RC=$?
  { blocked && [[ "$OUT" == *"jq is required"* ]]; } && ok "jq is missing -> blocked" \
    || bad "missing jq must block, rc=$RC out=$OUT"

  unset HOOK_PROFILE
done

EV="$TMP/ev/main"
EV_WT="$TMP/ev/wt"
EV_MARKER="$TMP/ev/gate-calls"
mkdir -p "$EV/.claude" "$EV/.codex"
cp -R "$REPO_ROOT/.claude/hooks" "$EV/.claude/hooks"
cp -R "$REPO_ROOT/.codex/hooks" "$EV/.codex/hooks"
cp -R "$REPO_ROOT/scripts" "$EV/scripts"
cp "$REPO_ROOT/.gitignore" "$EV/"
git init -q --bare -b main "$TMP/ev/origin.git"
git -C "$EV" init -q -b main
git -C "$EV" config user.email hooks@test
git -C "$EV" config user.name hooks
git -C "$EV" add -A
git -C "$EV" commit -qm init
git -C "$EV" remote add origin "$TMP/ev/origin.git"
git -C "$EV" push -q origin main
mkdir "$EV/tasks"
(cd "$EV" && bash scripts/sync-tasks.sh upsert t1 status=in_progress) >/dev/null
ev_commit() {
  mkdir -p "$1/src"
  echo "$2" >>"$1/src/$2.txt"
  git -C "$1" add -A
  git -C "$1" commit -qm "$2"
}
git -C "$EV" checkout -q -b feature/bare
ev_commit "$EV" bare
git -C "$EV" worktree add -q -b feature/proved "$EV_WT" main
ln -s "$EV/tasks" "$EV_WT/tasks"
ev_commit "$EV_WT" proved
(cd "$EV_WT" && bash scripts/verify.sh t1 run -- true) >/dev/null 2>&1
git -C "$EV_WT" push -q origin feature/proved 2>/dev/null
git -C "$EV_WT" branch feature/behind main
git -C "$EV_WT" push -q origin feature/proved:refs/heads/feature/behind 2>/dev/null
EV_BARE="$(git -C "$EV" rev-parse --short=12 HEAD)"
EV_GATE="$EV/scripts/lib/verify-gate.sh"

ev_guard() {
  OUT="$(cd "${2:-$EV}" && jq -n --arg command "$1" '{tool_input: {command: $command}}' \
    | bash "$EV/$HOOK" 2>"$TMP/ev/err")"
  RC=$?
  ERR="$(cat "$TMP/ev/err")"
}
ev_check() {
  local name="$1"
  shift
  "$@" && ok "$name" || bad "$name (rc=$RC out=$OUT err=$ERR)"
}
ev_silent() { [ "$RC" -eq 0 ] && [ -z "$OUT$ERR" ]; }
ev_tells() {
  local text
  [ "$RC" -eq 0 ] && [ -z "$ERR" ] || return 1
  printf '%s' "$OUT" | jq -se 'length == 1 and (.[0]
    | keys == ["hookSpecificOutput", "systemMessage"]
    and (.hookSpecificOutput | keys == ["additionalContext", "hookEventName"])
    and .hookSpecificOutput.hookEventName == "PreToolUse"
    and .hookSpecificOutput.additionalContext == .systemMessage
    and ([.. | objects | has("permissionDecision")] | any | not))' >/dev/null || return 1
  for text in "$@"; do
    printf '%s' "$OUT" | jq -e --arg text "$text" '.systemMessage | contains($text)' >/dev/null || return 1
  done
}
ev_stops() {
  [ "$RC" -eq 2 ] && [ -z "$OUT" ] && [[ "$ERR" == "BLOCKED by git-guard: "* && "$ERR" == *"$1"* ]]
}

PG="$(cd -P "$TMP" && pwd -P)/pg"
PG_WT="$PG/tree"
PG_LIST="$PG/main/tasks/reference/private-names.txt"
PG_CHECK="$EV/scripts/check-push.sh"
PG_CALLS="$PG/calls"
PG_KEY="AKIA$(printf '%16s' '' | tr ' ' Q)"
mkdir -p "$PG/bin" "$PG/plain"
git init -q --bare -b main "$PG/origin.git"
for repo in main other; do
  git init -q -b main "$PG/$repo"
  git -C "$PG/$repo" config user.email hooks@test
  git -C "$PG/$repo" config user.name hooks
  echo /tasks >"$PG/$repo/.gitignore"
  ev_commit "$PG/$repo" base
  git -C "$PG/$repo" remote add origin "$PG/origin.git"
  git -C "$PG/$repo" checkout -q -b "feature/$repo"
  ev_commit "$PG/$repo" "$repo"
done
git -C "$PG/main" branch tip main
git -C "$PG/main" branch feature/Examplecorp main
git -C "$PG/main" tag light main
git -C "$PG/main" tag -a noted -m noted main
git -C "$PG/main" worktree add -q -b feature/tree "$PG_WT" main
ev_commit "$PG_WT" tree
git -C "$PG/main" worktree add -q --detach "$PG/detached" main
printf '#!/bin/sh\necho PRIVATE\n' >"$PG/bin/gh"
chmod +x "$PG/bin/gh"

pg_guard() {
  OUT="$(cd "${2:-$PG/main}" && jq -n --arg command "$1" '{tool_input: {command: $command}}' \
    | HOME="$PG" GIT_CONFIG_NOSYSTEM=1 PATH="$PG/bin:$PATH" bash "$EV/$HOOK" 2>"$TMP/ev/err")"
  RC=$?
  ERR="$(cat "$TMP/ev/err")"
}
pg_fill() {
  local line="$1"
  line="${line//@PG@/$PG}"
  printf '%s' "${line//@TAB@/$'\t'}"
}
pg_stops() { # $1=expected reason $2=cwd; one command per line on stdin
  local line
  while IFS= read -r line; do
    line="$(pg_fill "$line")"
    rm -f "$PG_CALLS"
    pg_guard "$line" "${2:-}"
    ev_check "stops: $line" ev_stops "$1"
    [ ! -e "$PG_CALLS" ] && ok "  before the check runs" || bad "the check ran: $line"
  done
}
pg_skips() { # $1=cwd; one command per line on stdin
  local line
  while IFS= read -r line; do
    line="$(pg_fill "$line")"
    rm -f "$PG_CALLS"
    pg_guard "$line" "${1:-}"
    { ev_silent && [ ! -e "$PG_CALLS" ]; } && ok "passes unchecked: $line" \
      || bad "passes unchecked: $line (rc=$RC out=$OUT err=$ERR calls=$(cat "$PG_CALLS" 2>/dev/null))"
  done
}
pg_checks() { # $1=repo folder under $PG $2=cwd; "command => remote commit branch[, ...]" per line on stdin
  local line call want remote commit name
  while IFS= read -r line; do
    line="$(pg_fill "$line")"
    want=""
    while read -r remote commit name; do
      want+="$PG/$1|--unpushed|$remote|$(git -C "$PG/$1" rev-parse "$commit")|$name"$'\n'
    done < <(printf '%s\n' "${line##* => }" | tr ',' '\n')
    rm -f "$PG_CALLS"
    pg_guard "${line% => *}" "${2:-}"
    call="$(cat "$PG_CALLS" 2>/dev/null)"
    { ev_silent && [ "$call" = "${want%$'\n'}" ]; } && ok "checks: $line" \
      || bad "checks: $line (rc=$RC err=$ERR calls=$call)"
  done
}
pg_config() { # $1=key $2=value $3...=what to run with it
  local key="$1"
  git -C "$PG/main" config "$key" "$2"
  shift 2
  "$@"
  git -C "$PG/main" config --unset-all "$key"
}
pg_quiet() { ! printf '%s\n%s\n' "$OUT" "$ERR" | grep -qiE 'examplecorp|AKIA[A-Z]'; }

for HOOK in .claude/hooks/git-guard.sh .codex/hooks/git-guard.sh; do
  echo "$HOOK (evidence gate)"
  unset HOOK_PROFILE
  ev_guard "gh pr create --title t --body b"
  ev_check "no evidence, HOOK_PROFILE unset -> told, not blocked" ev_tells "証拠が無い" "$EV_BARE"
  ev_guard "gh pr create --title t --body b" "$EV_WT"
  ev_check "evidence -> no output" ev_silent
  ev_guard "cd $EV_WT && gh pr create --title t"
  ev_check "cd <worktree with evidence> && gh pr create -> no output" ev_silent
  ev_guard "cd $EV && gh pr create --title t" "$EV_WT"
  ev_check "cd <checkout without evidence> && gh pr create -> told" ev_tells "$EV_BARE"
  ev_guard "(cd $EV_WT && git status); gh pr create --title t"
  ev_check "a cd inside a subshell does not move the gate" ev_tells "$EV_BARE"
  ev_guard "url=\$(cd $EV_WT && gh pr create --title t)"
  ev_check "inside an assigned substitution -> no output" ev_silent
  ev_guard "gh pr create --head feature/proved --title t"
  ev_check "--head with evidence -> no output" ev_silent
  ev_guard "gh pr create --head feature/behind --title t"
  ev_check "--head that differs from GitHub -> blocked" ev_stops "feature/behind"
  ev_guard "gh pr create --head feature/none --title t"
  ev_check "--head that is missing -> blocked" ev_stops "feature/none"
  ev_guard "gh -R o/r pr create --title t"
  ev_check "-R right after gh -> cannot be judged" ev_tells "証拠があるか判定できない"
  ev_guard "gh pr create --title 'a b' --body \"\$(cat <<'BODY'
it's --head feature/none
BODY
)\" --head feature/proved"
  ev_check "a here-document body is not read as flags" ev_silent
  ev_guard "cd $EV_WT && gh pr create -t a; cd $EV && gh pr create -t b"
  ev_check "the second gh pr create is judged too" ev_tells "$EV_BARE"
  ev_guard "gh pr create -t a; gh pr create -t b -R o/r"
  ev_check "two messages are both told" ev_tells "$EV_BARE" $'\n証拠があるか判定できない'
  ev_guard "gh pr create -t a && gh pr create -t b -H feature/none"
  ev_check "the second gh pr create can block" ev_stops "feature/none"
  ev_guard "gh pr create --head feature/none --body 'Generated with Claude Code'"
  { [ "$RC" -eq 2 ] && [[ "$ERR" == *"agent tool signature"* && "$ERR" != *"feature/none"* ]]; } \
    && ok "the signature check comes first" || bad "signature first (rc=$RC out=$OUT err=$ERR)"
  ev_guard "gh pr create -t t && git push -f origin main"
  ev_check "a later forbidden command still blocks" ev_stops "force-push"

  cp "$EV_GATE" "$TMP/ev/gate"
  printf 'printf "[%%s]" "$@" >>"%s"\necho >>"%s"\n' "$EV_MARKER" "$EV_MARKER" >"$EV_GATE"
  rm -f "$EV_MARKER"
  for command in "gh pr edit 1 --title t" "gh pr view 1" "gh pr comment 1 --body 'gh pr create'" "gh issue create" \
    "echo gh pr create" "git status" "gh pr create --body 'Generated with Claude Code'"; do
    ev_guard "$command"
    [ ! -e "$EV_MARKER" ] && ok "the gate does not run: $command" || bad "the gate ran: $command"
  done
  ev_guard "cd $EV_WT && gh -R o/r pr create -t 'a b' -b ''"
  [ "$(cat "$EV_MARKER" 2>/dev/null)" = "[$EV_WT][-R][o/r][pr][create][-t][a b][-b][]" ] \
    && ok "the gate gets the folder and the words after gh" || bad "gate words: $(cat "$EV_MARKER" 2>/dev/null)"

  while IFS='|' read -r name body; do
    printf '%b' "$body" >"$EV_GATE"
    ev_guard "gh pr create -t t"
    ev_check "gate that $name -> told, not blocked" ev_tells "証拠の門が動かなかった"
  done <<'GATES'
has a syntax error|if (\n
exits 7|echo noise\nexit 7\n
exits 1|exit 1\n
exits 2 without a reason|exit 2\n
GATES
  printf 'echo warning >&2\n' >"$EV_GATE"
  ev_guard "gh pr create -t t"
  ev_check "stderr of a gate that says nothing is dropped" ev_silent
  rm "$EV_GATE"
  ev_guard "gh pr create -t t"
  ev_check "missing gate -> told, not blocked" ev_tells "証拠の門が動かなかった"
  ev_guard "git status"
  ev_check "missing gate does not touch other commands" ev_silent
  cp "$TMP/ev/gate" "$EV_GATE"

  echo "$HOOK (push check: what is read)"
  cp "$PG_CHECK" "$PG/check"
  printf '{ pwd -P | tr -d "\\n"; printf "|%%s" "$@"; echo; } >>"%s"\necho ok\n' "$PG_CALLS" >"$PG_CHECK"
  pg_checks main <<'CASES'
git push => origin HEAD feature/main
git push origin => origin HEAD feature/main
git push origin HEAD => origin HEAD feature/main
git push origin @ => origin HEAD feature/main
git push origin +HEAD => origin HEAD feature/main
git push origin tip => origin tip tip
git push origin +tip => origin tip tip
git push origin refs/heads/tip => origin tip tip
git push origin tip:refs/heads/public => origin tip public
git push origin HEAD:public => origin HEAD public
git push origin HEAD~1:public => origin HEAD~1 public
git push origin light => origin light light
git push origin tip feature/main:b => origin tip tip, origin feature/main b
git push origin :old tip => origin tip tip
git push origin no-such-branch tip => origin tip tip
git push plain-name tip => plain-name tip tip
git push -u origin tip => origin tip tip
git push --set-upstream origin tip => origin tip tip
git push -f origin tip => origin tip tip
git push --force --force-with-lease --force-if-includes origin tip => origin tip tip
git push --force-with-lease=tip:abc origin tip => origin tip tip
git push -n origin tip => origin tip tip
git push --dry-run --quiet --verbose -q -v origin tip => origin tip tip
git push -o tip origin feature/main => origin feature/main feature/main
git push -otip origin feature/main => origin feature/main feature/main
git push --push-option tip origin feature/main => origin feature/main feature/main
git push --push-option=x origin tip => origin tip tip
git push -uf origin tip => origin tip tip
git push -ufo x origin tip => origin tip tip
git push origin tip --force => origin tip tip
git@TAB@push@TAB@origin@TAB@tip => origin tip tip
git push origin "tip" => origin tip tip
git --no-pager -c user.name=a push origin tip => origin tip tip
GIT_SSH_COMMAND=ssh git push origin tip => origin tip tip
timeout 60 git push origin tip => origin tip tip
git push origin tip 2>&1 | tail -5 => origin tip tip
git push origin tip && git status; echo done => origin tip tip
git push origin tip && gh pr view 1 => origin tip tip
git push origin tip # $(note) => origin tip tip
cd . && export A=b && git push origin tip => origin tip tip
(git push origin tip) => origin tip tip
{ git push origin tip; } => origin tip tip
if git push origin tip; then echo yes; fi => origin tip tip
out=$(git push origin tip 2>&1) => origin tip tip
out="$(git push origin tip 2>&1)" => origin tip tip
out="$(git push origin tip 2>&1 | tail -3)"; echo "$out" => origin tip tip
out=`git push origin tip` => origin tip tip
cd "$NOWHERE"; cd @PG@/main && git push origin tip => origin tip tip
(cd "$NOWHERE"); git push origin tip => origin tip tip
git -C "$NOWHERE" -C @PG@/main push origin tip => origin tip tip
CASES
  pg_checks tree <<'CASES'
cd @PG@/tree && git push => origin HEAD feature/tree
cd @PG@ && cd tree && git push origin HEAD => origin HEAD feature/tree
git -C @PG@/tree push => origin HEAD feature/tree
git -C @PG@ -C tree push origin HEAD => origin HEAD feature/tree
(cd @PG@/tree && git push) => origin HEAD feature/tree
out="$(cd @PG@/tree && git push 2>&1)" => origin HEAD feature/tree
CASES
  pg_checks other <<'CASES'
cd @PG@/other && git push origin HEAD => origin HEAD feature/other
git -C ../other push => origin HEAD feature/other
CASES
  pg_checks detached "$PG/detached" <<'CASES'
git push origin HEAD:public => origin HEAD public
CASES

  pg_config branch.feature/main.remote third pg_checks main <<<"git push => third HEAD feature/main"
  git -C "$PG/main" config branch.feature/main.remote third
  pg_config remote.pushDefault second pg_checks main <<<"git push => second HEAD feature/main"
  git -C "$PG/main" config remote.pushDefault second
  pg_config branch.feature/main.pushRemote first pg_checks main <<<"git push => first HEAD feature/main"
  pg_config branch.feature/main.pushRemote first pg_checks main <<<"git push origin => origin HEAD feature/main"
  git -C "$PG/main" config --unset branch.feature/main.remote
  git -C "$PG/main" config --unset remote.pushDefault
  git -C "$PG/main" remote add team/fork "$PG/origin.git"
  pg_checks main <<<"git push team/fork tip => team/fork tip tip"
  git -C "$PG/main" remote remove team/fork

  pg_skips <<'CASES'
git push origin --delete old
git push --delete origin tip
git push -d origin tip
git push -fd origin tip
git push origin :old
git push origin +:old
git push origin :old :older
git push "$REMOTE" --delete "$OLD"
git push "$REMOTE" :old
echo done && git push origin :old
git push origin no-such-branch
git push -f origin no-such-branch:public
CASES
  pg_skips "$PG/detached" <<<"git push"
  pg_skips "$PG/plain" <<<"git push origin tip"

  pg_unreadable() { pg_stops "remote と枝の名前をそのまま書いて、push だけを打" "$@"; }
  pg_unreadable <<'CASES'
git push origin "$BRANCH"
git push "$REMOTE" tip
git push origin `git branch --show-current`
git push origin "$(git branch --show-current)"
git push origin 'ti*'
git push origin ti?
git push origin refs/heads/*:refs/heads/*
git push origin t[i]p
git push origin {tip,main}
git push origin ~/tip
git push origin ~tip
git push ~/repo tip
git push origin :old "$BRANCH"
git push https://example.com/a/b.git tip
git push git@example.com:a/b.git tip
git push ../origin.git tip
git push . tip
git push /srv/a.git tip
git push origin :
git push origin +:
git push origin tip:
git push origin tag light
git push origin noted
git push origin noted:refs/tags/noted
git push origin HEAD:src:x
git push origin ^tip
git push --all
git push --branches origin
git push --tags
git push origin tip --tags
git push --tags origin :old
git push --follow-tags origin tip
git push --repo=origin tip
git push --repo origin
git push --repo -d origin tip
git push --exec --delete origin tip
git push --receive-pack -d origin tip
git push --atomic origin tip
git push -4 origin tip
git push -u4 origin tip
git push -- origin tip
git push "" tip
cd "$SOMEWHERE" && git push origin tip
cd @PG@/nowhere && git push origin tip
cd && git push origin tip
cd - && git push origin tip
cd "$SOMEWHERE" && cd . && git push origin tip
(cd "$SOMEWHERE" && git push origin tip)
git -C "$SOMEWHERE" push origin tip
git -C @PG@/nowhere push origin tip
git --git-dir=@PG@/other/.git push origin tip
git --git-dir @PG@/other/.git push origin tip
git --work-tree=. push origin tip
git --work-tree . push origin tip
GIT_DIR=@PG@/other/.git git push origin tip
env GIT_DIR=@PG@/other/.git git push origin tip
env "GIT_DIR=@PG@/other/.git" git push origin tip
out="$(GIT_DIR=@PG@/other/.git git push origin tip)"
GIT_WORK_TREE=. git push origin tip
GIT_CONFIG_COUNT=1 git push origin tip
GIT_CONFIG_GLOBAL=x git push origin tip
export GIT_DIR=@PG@/other/.git; git push origin tip
export GIT_WORK_TREE=.; git push origin tip
export GIT_CONFIG_PARAMETERS=x && git push origin tip
env -C @PG@/other git push origin tip
env --chdir=@PG@/other git push origin tip
git -c remote.origin.url=x push origin tip
git -c Remote.origin.pushurl=x push origin tip
git -c push.default=matching push origin
git -c url.x.insteadOf=y push origin tip
git -c branch.tip.remote=x push
git --config-env=url.x.insteadOf=HOME push origin tip
git --config-env remote.origin.url=HOME push origin tip
A=$(git commit -m x) git push origin tip
out=$(A=$(git commit -m x) git push origin tip)
git push origin tip >"$(git commit -m x)"
echo first; git push origin "$BRANCH"
CASES
  pg_config push.default matching pg_unreadable <<<"git push"
  pg_config push.default current pg_checks main <<<"git push => origin HEAD feature/main"
  pg_config remote.origin.push refs/heads/tip pg_unreadable <<<"git push origin"
  pg_config remote.origin.push refs/heads/tip pg_checks main <<<"git push origin HEAD:b => origin HEAD b"
  pg_config remote.origin.mirror true pg_unreadable <<<"git push"
  pg_config branch.feature/main.remote . pg_unreadable <<<"git push"
  pg_config push.default matching pg_unreadable "$PG/detached" <<<"git push"

  pg_stops "push は分けて打" <<'CASES'
git commit -m x && git push origin tip
git add . ; git push
echo done && git push origin tip
npm test && git push origin tip
echo done | git push origin tip
git commit -m x & git push origin tip
A=b; git push origin tip
out="$(git commit -m x && git push origin tip)"
export A=$(git commit -m x) && git push origin tip
(git commit -m x); git push origin tip
A=$(date) B=$(cd . && pwd) && git push origin tip
A=$(date) B=$(cd .) && git push origin tip
for i in 1 2; do git push origin tip; done
gh pr view 1; git push origin tip
git push origin tip && git push origin feature/main
echo done && git push origin no-such-branch
git push origin :old && git push origin tip
CASES
  pg_guard $'git commit -m x\ngit push origin tip'
  ev_check "a commit on the line before the push -> stops" ev_stops "push は分けて打"
  pg_guard $'bash <<EOF\ngit push origin tip\nEOF'
  ev_check "a push fed to bash -> stops" ev_stops "push は分けて打"
  for command in "git push --tags; git commit --no-verify -m x|--no-verify" "git push --mirror|git push --mirror" \
    "git push origin \"\$B\" && git push -f origin main|force-push" "echo x; git push origin :main|deleting 'main'" \
    "git push origin tip; gh pr create --body 'Generated with Claude Code'|agent tool signature"; do
    rm -f "$PG_CALLS"
    pg_guard "${command%|*}"
    { [ "$RC" -eq 2 ] && [[ "$ERR" == *"${command##*|}"* ]] && [ ! -e "$PG_CALLS" ]; } \
      && ok "the older rule comes first: ${command%|*}" || bad "older rule first: $command (rc=$RC err=$ERR)"
  done

  echo "$HOOK (push check: answers)"
  while IFS='|' read -r name body want; do
    printf '%b' "$body" >"$PG_CHECK"
    pg_guard "git push origin tip"
    ev_check "check that $name -> stops" ev_stops "$want"
  done <<'ANSWERS'
says nothing|exit 0\n|何も言わずに終わりました
has a syntax error|if (\n|syntax error
finds something|echo "secret abc a.txt:1"; exit 1\n|secret abc a.txt:1
fails on stderr|echo "check-push: broken" >&2; exit 2\n|check-push: broken
says ok but fails|echo ok; exit 1\n|rc 1
does not end in ok|echo ok; echo more\n|more
ends in a longer line|echo "not ok"\n|not ok
ANSWERS
  printf 'case "$4" in tip) echo ok ;; *) echo "secret second"; exit 1 ;; esac\n' >"$PG_CHECK"
  pg_guard "git push origin tip feature/main"
  ev_check "the second branch is judged too" ev_stops "secret second"
  printf 'echo "note: read this"\necho ok\n' >"$PG_CHECK"
  pg_guard "git push origin tip feature/main"
  ev_check "a note -> told once, not stopped" ev_tells "read this"
  [ "$(printf '%s' "$OUT" | jq -r .systemMessage)" = "read this" ] && ok "the note is told as it is" || bad "note text: $OUT"
  pg_guard "git push origin tip && cd $EV && gh pr create --title t --body b"
  ev_check "a note and the evidence gate come as one JSON" ev_tells "read this" "証拠が無い"
  printf 'echo "note: read this"\necho "private-name abc a.txt:1"\nexit 1\n' >"$PG_CHECK"
  pg_guard "git push origin tip && cd $EV && gh pr create --title t --body b"
  ev_check "a failed check stops before the evidence gate" ev_stops "private-name abc a.txt:1"
  cp "$PG/check" "$PG_CHECK"

  echo "$HOOK (push check: for real)"
  rm -rf "${PG:?}/main/tasks"
  pg_guard "git push origin tip"
  ev_check "a fresh copy without a list -> stops" ev_stops "$PG_LIST"
  mkdir -p "$PG/main/tasks/reference"
  echo '# none' >"$PG_LIST"
  pg_guard "git push origin tip"
  ev_check "a list with only a comment -> passes" ev_silent
  OUT="$(cd "$PG/main" && printf '{"tool_input":{"command":"cd %s && git push"}}' "$PG_WT" \
    | (cd "$EV" && CDPATH="$PG" HOME="$PG" bash "$HOOK") 2>&1)"; RC=$?; ERR=""
  ev_check "the hook can be started by a relative path" ev_silent
  echo Examplecorp >"$PG_LIST"
  pg_guard "git push origin tip"
  ev_check "a list without a hit -> passes" ev_silent
  pg_guard "git push origin feature/Examplecorp"
  ev_check "a private name in the branch -> stops" ev_stops "private-name - branch"
  ev_check "  and is not repeated" pg_quiet
  pg_guard "git push origin tip:refs/heads/x-examplecorp"
  ev_check "a private name in the target branch -> stops" ev_stops "private-name - branch"
  ev_check "  and is not repeated" pg_quiet
  git -C "$PG_WT" checkout -q -b probe
  echo "for Examplecorp" >"$PG_WT/name.txt"
  git -C "$PG_WT" add name.txt
  git -C "$PG_WT" commit -qm name
  pg_guard "git push" "$PG_WT"
  ev_check "a push from a worktree reads the list of the main checkout" ev_stops "private-name "
  ev_check "  and the name is not repeated" pg_quiet
  echo '# none' >"$PG_LIST"
  echo "$PG_KEY" >"$PG_WT/key.txt"
  git -C "$PG_WT" add key.txt
  git -C "$PG_WT" commit -qm key
  pg_guard "cd $PG_WT && git push"
  ev_check "a secret -> stops" ev_stops "key.txt:1"
  ev_check "  and is not repeated" pg_quiet
  git -C "$PG_WT" checkout -q feature/tree
  git -C "$PG_WT" branch -qD probe
  pg_guard "cd $PG/other && git push origin HEAD"
  ev_check "cd to another repo -> that repo is checked" ev_stops "$PG/other/tasks/reference/private-names.txt"
  rm -rf "${PG:?}/main/tasks"
  git -C "$PG/main" remote set-url origin https://github.com/o/r
  pg_guard "git push origin tip"
  ev_check "a private GitHub repo without a list -> told" ev_tells "固有名の一覧が無い"
  pg_guard "git push origin tip && cd $EV && gh pr create --title t --body b"
  ev_check "  with the evidence gate, one JSON" ev_tells "固有名の一覧が無い" "証拠が無い"
  git -C "$PG/main" remote set-url origin "$PG/origin.git"
done

# ---------------------------------------------------------------------------
# suggest-compact profile gate — the two ports are deliberately NOT identical
# (and so are excluded from tests/harness-parity.test.sh): .claude runs on
# standard and strict, .codex on strict only. The suite above pins both to
# strict, which would hide a regression in exactly that difference.
# ---------------------------------------------------------------------------
echo "suggest-compact profile gate"

T="$TMP/profile-gate.jsonl"
usage_line 0 210000 0 >"$T"

export HOOK_PROFILE=standard
run_hook .claude/hooks/suggest-compact.mjs "$T"
{ [ "$RC" -eq 0 ] && warned; } && ok ".claude at standard -> warns" \
  || bad ".claude must run on standard, rc=$RC out=$OUT"

run_hook .codex/hooks/suggest-compact.mjs "$T"
{ [ "$RC" -eq 0 ] && ! warned; } && ok ".codex at standard -> silent (strict-only port)" \
  || bad ".codex must be gated off on standard, rc=$RC out=$OUT"
unset HOOK_PROFILE

# ---------------------------------------------------------------------------
# suggest-compact once-per-band — speaks once per (session, band), not per call
# ---------------------------------------------------------------------------
B1="$TMP/band1.jsonl"; usage_line 0 250000 0 >"$B1"
B2="$TMP/band2.jsonl"; usage_line 0 300000 0 >"$B2"
B0="$TMP/band0.jsonl"; usage_line 0 30000 0 >"$B0"

for HOOK in .claude/hooks/suggest-compact.mjs .codex/hooks/suggest-compact.mjs; do
  echo "$HOOK once per band"
  export HOOK_PROFILE=strict
  export SUGGEST_COMPACT_STATE_DIR="$(mktemp -d "$TMP/state.XXXXXX")"

  run_sid "$HOOK" "$B1" s1
  { [ "$RC" -eq 0 ] && warned; } && ok "first band-1 call speaks" || bad "band 1 first call, rc=$RC out=$OUT"
  echo "$OUT" | grep -q 'band 1 of 2' && ok "message names the band" || bad "expected 'band 1 of 2', out=$OUT"
  run_sid "$HOOK" "$B1" s1
  { [ "$RC" -eq 0 ] && ! warned; } && ok "second band-1 call is silent" || bad "band 1 repeat, rc=$RC out=$OUT"

  run_sid "$HOOK" "$B2" s1
  { [ "$RC" -eq 0 ] && warned; } && ok "band 2 speaks once" || bad "band 2 first call, rc=$RC out=$OUT"
  run_sid "$HOOK" "$B2" s1
  { [ "$RC" -eq 0 ] && ! warned; } && ok "second band-2 call is silent" || bad "band 2 repeat, rc=$RC out=$OUT"
  run_sid "$HOOK" "$B1" s1
  { [ "$RC" -eq 0 ] && ! warned; } && ok "band 1 after band 2 stays silent" || bad "band 1 after band 2, rc=$RC out=$OUT"

  run_sid "$HOOK" "$B0" s1
  { [ "$RC" -eq 0 ] && ! warned; } && ok "below threshold -> silent" || bad "band 0, rc=$RC out=$OUT"
  run_sid "$HOOK" "$B1" s1
  { [ "$RC" -eq 0 ] && warned; } && ok "rising again after a drop speaks again" || bad "re-arm after drop, rc=$RC out=$OUT"

  run_sid "$HOOK" "$B1" s2
  { [ "$RC" -eq 0 ] && warned; } && ok "a distinct session is independent" || bad "session s2, rc=$RC out=$OUT"

  run_hook "$HOOK" "$B1"
  { [ "$RC" -eq 0 ] && warned; } && ok "no session id: speaks (1st)" || bad "no sid 1st, rc=$RC out=$OUT"
  run_hook "$HOOK" "$B1"
  { [ "$RC" -eq 0 ] && warned; } && ok "no session id: speaks every time" || bad "no sid 2nd, rc=$RC out=$OUT"

  run_sid "$HOOK" "$B2" s-skip-b1
  { [ "$RC" -eq 0 ] && warned && echo "$OUT" | grep -q 'band 2 of 2'; } && ok "new session: band 2 first speaks" \
    || bad "band 2 first must speak, rc=$RC out=$OUT"
  run_sid "$HOOK" "$B1" s-skip-b1
  { [ "$RC" -eq 0 ] && ! warned; } && ok "after band 2 first, band 1 silent" \
    || bad "band 1 after consumed band 2, rc=$RC out=$OUT"

  run_sid "$HOOK" "$B2" s-rearm-b2
  { [ "$RC" -eq 0 ] && warned && echo "$OUT" | grep -q 'band 2 of 2'; } && ok "re-arm session: band 2 speaks" \
    || bad "re-arm band 2 first, rc=$RC out=$OUT"
  run_sid "$HOOK" "$B0" s-rearm-b2
  { [ "$RC" -eq 0 ] && ! warned; } && ok "drop to band 0 -> silent" \
    || bad "band 0 after band 2, rc=$RC out=$OUT"
  run_sid "$HOOK" "$B2" s-rearm-b2
  { [ "$RC" -eq 0 ] && warned && echo "$OUT" | grep -q 'band 2 of 2'; } && ok "after drop, band 2 speaks again" \
    || bad "band 2 re-arm after drop, rc=$RC out=$OUT"

  unset HOOK_PROFILE SUGGEST_COMPACT_STATE_DIR
done

PL_REPO="$TMP/pl-repo"
PL_OUT="$TMP/pl-outside"
PL_BIN="$TMP/pl-bin"
mkdir -p "$PL_REPO/sub/deep" "$PL_OUT" "$PL_BIN"
git -C "$PL_REPO" init -q
PL_REPO="$(cd -P "$PL_REPO" && pwd -P)"
for f in a.ts b.ts "sp ace.ts" -dash.ts sub/a.ts sub/only.ts; do echo 'const x=1' >"$PL_REPO/$f"; done
echo 'const y=2' >"$PL_OUT/escape.ts"
ln -s "$PL_OUT/escape.ts" "$PL_REPO/link.ts"
ln -s missing/x.ts "$PL_REPO/dead.ts"
ln -s loop.ts "$PL_REPO/loop.ts"
cat >"$PL_BIN/biome" <<'SH'
#!/usr/bin/env bash
cat >/dev/null
SH
cat >"$PL_BIN/oxlint" <<'SH'
#!/usr/bin/env bash
cat >/dev/null
[ "$1" = "--fix" ] && exit 0
printf '%s\n' "$1" >>"$PL_LOG"
[ -n "${PL_QUIET:-}" ] || printf 'diag:%s\n' "$1"
SH
chmod +x "$PL_BIN/biome" "$PL_BIN/oxlint"
export PL_LOG="$TMP/pl.log"

run_pl() {
  : >"$PL_LOG"
  OUT="$(cd "${3:-$PL_REPO}" && printf '%s' "$2" | PATH="$PL_BIN:$PATH" bash "$REPO_ROOT/$1" 2>/dev/null)"
  RC=$?
  LINTED="$(sed "s|^$PL_REPO/||" "$PL_LOG" | tr '\n' ',')"
}
patch_json() {
  jq -n --arg cwd "$1" --arg body "$2" \
    '{cwd: $cwd, tool_name: "apply_patch", tool_input: {command: "*** Begin Patch\n\($body)\n*** End Patch"}}'
}
expect_linted() {
  { [ "$RC" -eq 0 ] && [ "$LINTED" = "$2" ]; } && ok "$1" \
    || bad "$1: expected '$2', rc=$RC linted='$LINTED' out=$OUT"
}

for HOOK in .claude/hooks/post-lint.sh .codex/hooks/post-lint.sh; do
  echo "$HOOK"

  run_pl "$HOOK" "$(jq -n --arg f "$PL_REPO/a.ts" '{tool_input: {file_path: $f}}')"
  expect_linted "file_path is linted" "a.ts,"
  run_pl "$HOOK" "$(jq -n --arg f "$PL_REPO/a.ts" '{tool_input: {path: $f}}')"
  expect_linted "path is linted" "a.ts,"
  run_pl "$HOOK" '{"tool_name":"Bash","tool_input":{"command":"pwd"}}'
  expect_linted "plain shell lints nothing" ""
  run_pl "$HOOK" '{"tool_name":"apply_patch","tool_input":{}}'
  expect_linted "apply_patch without a command lints nothing" ""

  run_pl "$HOOK" "$(patch_json "$PL_REPO" $'*** Add File: a.ts\n+x\n*** Update File: b.ts\n@@\n-x\n+y')"
  expect_linted "added and updated files are linted" "a.ts,b.ts,"
  [ "$(printf '%s' "$OUT" | jq -s 'length')" = 1 ] && ok "diagnostics come as one JSON document" \
    || bad "expected one JSON document, out=$OUT"
  ctx="$(printf '%s' "$OUT" | jq -r '.hookSpecificOutput.additionalContext')"
  { [ "$(printf '%s\n' "$ctx" | wc -l | tr -d ' ')" = 2 ] \
    && [ "$(printf '%s' "$OUT" | jq -r '.hookSpecificOutput.hookEventName')" = PostToolUse ] \
    && printf '%s\n' "$ctx" | grep -q '^diag:.*/a\.ts$' && printf '%s\n' "$ctx" | grep -q '^diag:.*/b\.ts$'; } \
    && ok "diagnostics cover both files" || bad "both files should be reported, out=$OUT"

  run_pl "$HOOK" "$(patch_json "$PL_REPO" $'*** Update File: a.ts\n*** Move to: b.ts\n@@\n-x\n+y')"
  expect_linted "rename lints the destination only" "b.ts,"
  run_pl "$HOOK" "$(patch_json "$PL_REPO" $'*** Update File: a.ts\n *** Move to: b.ts\n-x\n+y')"
  expect_linted "indented move line is context, not a rename" "a.ts,"
  run_pl "$HOOK" "$(patch_json "$PL_REPO" $'*** Update File: a.ts\n@@\n *** Update File: b.ts\n-x\n+y')"
  expect_linted "indented header inside an update is context" "a.ts,"
  run_pl "$HOOK" "$(patch_json "$PL_REPO" $'*** Add File: a.ts\n+x\n  *** Update File: b.ts\n@@\n-x\n+y')"
  expect_linted "indented header after an add is a header" "a.ts,b.ts,"
  run_pl "$HOOK" "$(patch_json "$PL_REPO" $'*** Delete File: a.ts\n*** Update File: b.ts\n@@\n-x\n+y')"
  expect_linted "deleted file is not linted" "b.ts,"
  run_pl "$HOOK" "$(patch_json "$PL_REPO" $'  *** Update File: sp ace.ts \r\n@@\r\n-x\r\n+y\r')"
  expect_linted "path with a space, indent and CR is linted" "sp ace.ts,"
  run_pl "$HOOK" "$(patch_json "$PL_REPO" $'*** Update File: -dash.ts\n@@\n-x\n+y')"
  expect_linted "dash-prefixed path is not passed as an option" "-dash.ts,"

  run_pl "$HOOK" "$(patch_json "$PL_REPO/sub" $'*** Update File: a.ts\n@@\n-x\n+y')"
  expect_linted "relative path resolves against the payload cwd" "sub/a.ts,"
  run_pl "$HOOK" '{"cwd":"'"$PL_REPO"'/sub","tool_input":{"file_path":"a.ts"}}'
  expect_linted "relative file_path resolves against the payload cwd" "sub/a.ts,"
  for cwd in '' /no/such/dir "$PL_REPO/a.ts"; do
    run_pl "$HOOK" "$(patch_json "$cwd" $'*** Update File: only.ts\n@@\n-x\n+y')" "$PL_REPO/sub"
    expect_linted "cwd '${cwd#"$PL_REPO"/}' falls back to the process cwd" "sub/only.ts,"
  done
  run_pl "$HOOK" "$(patch_json x $'*** Update File: only.ts\n@@\n-x\n+y' | jq 'del(.cwd)')" "$PL_REPO/sub"
  expect_linted "absent cwd falls back to the process cwd" "sub/only.ts,"

  run_pl "$HOOK" "$(patch_json "$PL_REPO" "*** Update File: $PL_OUT/escape.ts"$'\n@@\n-x\n+y\n*** Update File: link.ts\n@@\n-x\n+y\n*** Update File: missing/x.ts\n@@\n-x\n+y\n*** Update File: dead.ts\n@@\n-x\n+y\n*** Update File: loop.ts\n@@\n-x\n+y\n*** Update File: sub/..\n@@\n-x\n+y\n*** Update File: notes.md\n@@\n-x\n+y\n*** Update File: a.ts\n@@\n-x\n+y')"
  expect_linted "skipped files do not stop later ones" "a.ts,"

  export PL_QUIET=1
  run_pl "$HOOK" "$(patch_json "$PL_REPO" $'*** Update File: a.ts\n@@\n-x\n+y')"
  { [ "$RC" -eq 0 ] && [ "$LINTED" = "a.ts," ] && [ -z "$OUT" ]; } && ok "clean lint prints nothing" \
    || bad "clean lint should be silent, rc=$RC linted=$LINTED out=$OUT"
  unset PL_QUIET

  PL_NOLINT="$TMP/pl-nolint"
  mkdir -p "$PL_NOLINT"
  for tool in bash dirname basename cat git jq; do ln -sf "$(command -v "$tool")" "$PL_NOLINT/$tool"; done
  OUT="$(cd "$PL_REPO" && patch_json "$PL_REPO" '*** Update File: a.ts' | PATH="$PL_NOLINT" bash "$REPO_ROOT/$HOOK" 2>&1)"; RC=$?
  { [ "$RC" -eq 1 ] && echo "$OUT" | grep -q 'biome is not installed'; } && ok "missing formatter exits 1" \
    || bad "missing formatter should exit 1, rc=$RC out=$OUT"
  rm "$PL_NOLINT/jq"
  (cd "$PL_REPO" && printf '{}' | PATH="$PL_NOLINT" bash "$REPO_ROOT/$HOOK" >/dev/null 2>&1); RC=$?
  [ "$RC" -eq 127 ] && ok "missing jq exits 127" || bad "missing jq behavior changed, rc=$RC"
done

echo
printf 'passed %d, failed %d\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
