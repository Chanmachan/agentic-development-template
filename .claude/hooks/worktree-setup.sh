#!/usr/bin/env bash
# SessionStart hook: auto-run sync-local-docs.sh so a session started in a
# fresh git worktree gets its tasks/ symlink without the manual step documented
# in AGENTS.md / README ("Worktree setup"). See ADR 0009.
#
# Scope: only the checkout the session was started in. Worktrees that Claude
# Code creates itself (`--worktree`, `isolation: "worktree"` subagents) get
# tasks/ from `worktree.symlinkDirectories` in .claude/settings.json. This
# script is not wired to SubagentStart: there CLAUDE_PROJECT_DIR points at the
# parent checkout, so it would sync the parent, not the subagent's worktree.
#
# Not WorktreeCreate either: that hook REPLACES Claude Code's own worktree
# creation (it must run `git worktree add` and print the path), and any
# non-zero exit fails the creation. SessionStart is purely additive, so a
# failure here cannot affect the session.
#
# The worktree root is derived from this script's own location, not from cwd.
# That is only as good as the path it is invoked by: with CLAUDE_PROJECT_DIR
# unset, the wiring falls back to "." and needs cwd to be the repo root.
#
# `matcher: "startup|fork"` leaves out "resume"/"clear": both imply a prior
# session already ran this setup in the same worktree.
#
# Deliberately NOT profile-gated (runs in every HOOK_PROFILE, unlike the
# other hooks in this directory): this is one-time environment setup
# (symlinking tasks/), not a behavior guardrail. Skipping it in `minimal`
# would leave prototyping worktrees without task tracking, defeating the
# point of automating the step.

# No `set -e`: a failure anywhere in this script must never surface as a
# non-zero exit. SessionStart can't block regardless, but a
# non-zero exit still renders a "hook error" notice in the transcript, and
# silent, best-effort setup is the whole point here.
set -u

# Drain stdin so Claude Code never blocks on an unread hook input pipe.
cat >/dev/null 2>&1

# Resolve the worktree root from this script's own path (two levels up from
# .claude/hooks/), not from $PWD — this makes the sync target correct
# regardless of what cwd the hook was actually invoked with.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)"
if [ -z "$SCRIPT_DIR" ]; then
  exit 0
fi
WORKTREE_ROOT="$(cd "$SCRIPT_DIR/../.." 2>/dev/null && pwd)"
if [ -z "$WORKTREE_ROOT" ] || [ ! -f "$WORKTREE_ROOT/scripts/sync-local-docs.sh" ]; then
  exit 0
fi

# Run sync-local-docs.sh, but surface its one actionable warning instead of
# fully discarding output: if the worktree already has a real tasks/
# directory (not a symlink), the script skips the symlink and warns --
# silently swallowing that leaves a developer with a broken tasks/ setup and
# no signal why. Everything else sync-local-docs.sh prints (progress lines,
# sync counts) is routine and stays suppressed. Matching on the warning's
# distinctive Japanese substring is fine here since it's the same script's
# own literal string, not user input. Still fail-open: no match is not an
# error, just nothing to surface.
SYNC_OUTPUT="$(cd "$WORKTREE_ROOT" && bash scripts/sync-local-docs.sh 2>&1)"
printf '%s\n' "$SYNC_OUTPUT" | grep -A1 '実ディレクトリ' >&2 || true

exit 0
