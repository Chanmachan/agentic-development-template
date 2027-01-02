# Agentic Development Template

A template repository for AI-assisted development with [Claude Code](https://code.claude.com) / Codex.  
Harness Engineering best practices — Hooks, Linter, ADR, CI, and guardrails — are built in from day one.

> ⚠️ Update this README as your project evolves.

---

## Prerequisites

Install the following tools before starting:

**Required (all projects)**

```bash
# Lefthook — pre-commit hook runner
brew install lefthook

# jq — JSON processor used in hooks
brew install jq

# shellcheck — used by scripts/check.sh whenever a harness file changes
brew install shellcheck

# gh — GitHub CLI (used by /fix-review and /multi-review for PR operations)
brew install gh && gh auth login
```

**Optional**

- `grok` (Grok Build CLI) and `perl` — needed only to run the default implementation worker through `scripts/grok-worker.sh`. macOS already ships `perl`.

**Required per language — install for your stack before running Claude Code or Codex**

| Language | Tools | Install |
|----------|-------|---------|
| TypeScript / JavaScript | `biome`, `oxlint` | `npm install -D @biomejs/biome oxlint` |
| Python | `ruff` | `pip install ruff` |
| Go | `gofumpt`, `golangci-lint` | `brew install gofumpt golangci-lint` |
| Rust | `rustfmt`, `cargo` | `curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs \| sh` |

> Hooks will exit with an error and tell you what's missing if a required tool is not found.  
> **Do not skip this step** — the PostToolUse hook can block Claude Code or Codex if tools are absent.

---

## Getting Started

Adding this harness to an **existing** repository instead (shared with the team, or as a personal overlay that leaves no trace in tracked files)? See [`docs/adopt-existing-project.md`](docs/adopt-existing-project.md) — it also ends with a prompt you can hand to an agent.

### 1. Copy this repository

```bash
# Click "Use this template" on GitHub, or:
git clone https://github.com/Chanmachan/agentic-development-template.git your-project
cd your-project
```

### 2. Install Lefthook

```bash
lefthook install
```

### 3. Configure hooks for your language

**`scripts/check.sh`** — the one entry point for the project's checks. The stop hooks, Lefthook, and CI all call it. It picks the commands from the first of these found at the repository root: a `Makefile` with a `test:` target, `package.json` (pnpm or npm), `pyproject.toml` / `setup.py`, `go.mod`, `Cargo.toml`. What runs depends on which one it finds: npm and pnpm run lint, typecheck, and tests; Python, Go, and Rust run lint and tests; a `Makefile` runs only `make test`.  
For any other language, or to run different commands, put a `Makefile` whose `test:` target runs your real tests at the root, or change `scripts/check.sh` (a protected file: agents need your approval).

**`.claude/hooks/post-lint.sh` / `.codex/hooks/post-lint.sh`** — TS/JS is enabled by default.  
For other languages, uncomment the relevant block and comment out the TS/JS block.

### 4. Fill in `docs/spec.md`

Write the purpose, goals, and constraints of your project.  
Claude Code and Codex read this first before starting any implementation.

```
docs/spec.md  ← fill this in
```

### 5. Create your first ADR

```bash
cp docs/adr/0000-adr-template.md docs/adr/0001-tech-stack.md
# Record your tech stack decisions
```

### 6. Start an agent session

```bash
cd your-project
claude   # Claude Code
codex    # Codex
```

Codex runs commands from this repo's `.codex/hooks.json` and its MCP settings only when the project's `.codex/` is **trusted** — a persistent decision, so review `.codex/hooks.json`, everything under `.codex/hooks/`, and `scripts/` before trusting (the hooks also run `scripts/sync-local-docs.sh` and `scripts/lib/`). From **0.150.0** onward, untrusted projects also skip project `AGENTS.md`. From **0.169.0** onward, `codex exec` disables project config and MCP in untrusted directories; `codex exec --trust` saves project trust but not per-hook trust (seen once on 0.180.0) — check that hooks actually fire. Codex skips new or changed hooks until you review and trust them in `/hooks` ([Codex hooks docs](https://learn.chatgpt.com/docs/hooks)), so do this after every `.codex/hooks.json` change. In a linked worktree, Codex can read hook definitions from the main checkout, while the commands run the worktree's scripts; whether each worktree needs its own trust is unverified.

---

## Repository Structure

```
.
├── AGENTS.md              # Universal agent instructions (keep under 50 lines)
├── CLAUDE.md              # Claude Code-specific instructions
├── CLAUDE.local.md        # (optional, gitignored) personal project notes
├── lefthook.yml           # Pre-commit hook configuration
│
├── .github/
│   ├── workflows/ci.yml   # CI: doc-health and scripts/check.sh all (see ADR 0007, 0015)
│   ├── rulesets/main.json # Branch protection to import into GitHub (see "Protect main on GitHub")
│   ├── dependabot.yml     # Weekly github-actions dependency updates
│   └── pull_request_template.md
│
├── .claude/
│   ├── settings.json      # Claude Code Hook & permission settings
│   ├── rules/             # git.md / tasks.md / comments.md / pitfalls.md / model-roles.md (always-loaded),
│   │                      # adr.md (paths-scoped), pitfalls-<domain>.md (paths-scoped, when present)
│   ├── agents/            # Subagents (planner, code-reviewer, investigator, enumerator)
│   │   └── reviewers/     # Per-perspective review subagents (correctness, security, tests, performance, readability, docs-adr)
│   ├── skills/            # On-demand skills (spec-interview, plan-mode, tdd, mutation-testing, code-review,
│   │                      # repo-audit, orchestration, verify, context-dev/review/research/debug)
│   ├── commands/          # Slash commands (/fix-review, /review-cycle, /tacit-review, /multi-review,
│   │                      # /handoff, /land-task, /verify-guide, /weekly-progress, /focus)
│   └── hooks/
│       ├── lib/profile.sh     # HOOK_PROFILE gating (sourced by other hooks; copy kept in sync with .codex, see ADR 0008)
│       ├── protect-config.sh  # Block edits to configs/secrets (PreToolUse) — classification via scripts/lib/protected.sh
│       ├── post-lint.sh       # Auto-lint after every file edit (PostToolUse)
│       │                      # ★ Edit this to match your language
│       ├── stop-check.sh      # Block completion once per response if scripts/check.sh worktree fails (Stop)
│       ├── git-guard.sh       # Block main commits / skipped git hooks / force-push at main / pushes with secrets or private names / PR body signatures (PreToolUse:Bash)
│       ├── protect-shell.sh   # Block shell commands that name secrets; ask or block on writes to protected files (PreToolUse:Bash)
│       ├── worktree-setup.sh  # Auto-sync tasks/ symlink on SessionStart (all profiles, see ADR 0009)
│       └── context-checkpoint.mjs # Ask for a handover when context fills (PreToolUse, Stop; standard and strict)
│
├── .codex/
│   ├── hooks.json         # Codex hook settings
│   ├── agents/            # Codex subagent TOML files
│   │                      # Includes review-*.toml perspective reviewers
│   └── hooks/             # Codex hook scripts mirroring .claude/hooks (parity enforced by tests/harness-parity.test.sh)
│
├── .agents/
│   └── skills/            # Codex skills (spec-interview, plan-mode, tdd, code-review, fix-review, handoff, land-task, multi-review, review-cycle, verify, verify-guide)
│
├── .cursor/               # Cursor IDE implementer harness; Grok Build also reads rules/ (see ADR 0006)
│   ├── hooks.json         # Cursor hook settings
│   ├── hooks/             # Cursor hook scripts (protect-config/read/shell, post-lint, stop-check)
│   │                      # lib/protected.sh is a thin wrapper over scripts/lib/protected.sh (see ADR 0008)
│   └── rules/             # cursor-implementer.mdc (alwaysApply implementer stance),
│                          # branch.mdc / commit.mdc / pull-request.mdc (mirror .claude/rules/git.md)
│
├── contexts/              # Session-purpose system prompts (dev/review/research/debug)
│
├── docs/
│   ├── spec.md            # ★ Project specification (edit this first)
│   ├── architecture.md    # System architecture notes
│   └── adr/               # Architecture Decision Records
│       └── 0000-adr-template.md
│
├── idea/                  # Raw ideas and brainstorming (keep it messy)
├── research/              # Research notes (no design decisions here)
│
├── tasks/                 # (gitignored) Local task tracking — convention: .claude/rules/tasks.md
│   ├── tasks.jsonl        # Status registry (one line per task)
│   ├── <id>-todo.md       # Plan, for the approver
│   ├── <id>-notes.md      # Findings, review outcomes, resume memo
│   ├── <id>-brief-<n>.md  # Worker brief
│   └── done/<id>.md       # Archived task records (once merged)
│
├── scripts/
│   ├── check.sh             # ★ The one entry point for project checks, harness tests, and shellcheck (ADR 0015)
│   ├── check-push.sh        # Looks for secrets and private names in the commits about to be pushed
│   ├── check-doc-health.sh  # Checks AGENTS.md / CLAUDE.md line counts & broken file references
│   ├── ctx-now.mjs          # Live Claude Code sessions in this repo and their context usage
│   ├── grok-worker.sh       # Launch the default implementation worker (Grok Build) and check what it changed
│   ├── lanes.sh             # Optional: list this repo's worktrees with their task, status, branch and PR
│   ├── pm-boot.sh           # One-shot status for a PM session: focus, lanes, in-flight tasks, open PRs, live sessions
│   ├── sync-tasks.sh        # Read/upsert the tasks.jsonl registry (locked, atomic)
│   ├── sync-local-docs.sh   # Worktree setup: symlink tasks/ + copy gitignored docs
│   ├── verify.sh            # Record behavioral verification evidence tied to commits
│   ├── smoke-verify.sh      # End-to-end check of verify.sh run and the evidence gate (disposable repo)
│   ├── lib/protected.sh     # Shared protected-path classification, used by all 3 harnesses (ADR 0008)
│   ├── lib/shell-scan.sh    # Reads shell commands for git-guard and protect-shell (ADR 0016)
│   ├── lib/verify-gate.sh   # Evidence lookup for git-guard on gh pr create
│   └── lib/merge-approver.sh # Tells /land-task who approves a merge (setting: .claude/merge-approver.conf)
│
├── src/                   # Your application code — add this once you start building
└── tests/                 # Test code, incl. protect-config.test.sh and harness-parity.test.sh (drift gate, ADR 0008)
```

---

## Built-in Guardrails

These run automatically when the configured agent writes code:

| Trigger | Behavior |
|---------|----------|
| After file edit (PostToolUse) | Runs linter/formatter and feeds violations back to the agent |
| Before config file edit (PreToolUse) | Blocks changes to configs, secrets, lockfiles, and version pins via the shared `scripts/lib/protected.sh` classification (ADR 0008). `*.example` / `*.sample` / `*.template` are allowlisted |
| On completion (Stop) | Runs `scripts/check.sh worktree` on the uncommitted changes. If it fails, the agent is sent back to fix it once per response (Cursor: twice by default); after that the session can end even if the check still fails. Project files run the language's checks (see "Configure hooks for your language"); harness files run shellcheck and the tests that name them; docs-only changes run nothing. It fails after 540 seconds in total. If the language cannot be detected, it blocks and explains what to do |
| Before any tool use (PreToolUse, standard and strict) | `context-checkpoint` tells the agent once per stage that its context has grown and that it should wrap up at the end of the current slice. Work is not interrupted. It reads the **real token usage** recorded in the transcript, not the transcript's byte size, and stays silent inside subagents and Grok Build |
| On completion (Stop, standard and strict; Claude Code only) | `context-checkpoint` sends the agent back once per stage to write a handover before it ends: a lane (a session started in a linked worktree) updates its resume memo and reports to the PM, and a session started in the main checkout asks you to run `/clear`. See "Context checkpoint" and ADR 0018 |
| Before a Bash tool call (PreToolUse) | `git-guard` blocks commits on `main`, skipping the git hooks (`--no-verify` and its short forms, `LEFTHOOK=0`, `core.hooksPath`), and force-pushing, deleting, or mirroring over `main`, and blocks `gh pr` bodies/comments carrying an agent tool signature or session URL. It resolves the `cd` chain and `git -C` to judge the branch the command will actually run on, so a sibling worktree on a feature branch is allowed. Escape hatch: `ALLOW_MAIN_COMMIT=1`. Before `git push` it runs `scripts/check-push.sh` on the commits the remote does not have yet, and blocks the push if they contain a secret or a private name (see "Check before a push"). On `gh pr create` it also looks for evidence recorded by `scripts/verify.sh` for the PR's commit: missing evidence only produces a warning, while a `--head` branch that is missing or differs between local and GitHub is blocked |
| Before a Bash tool call (PreToolUse) | `protect-shell` blocks any command that names a secret file (`cat .env`, `bash -c 'cat .env'`), even one that only mentions the name; commit messages and `gh` titles and bodies are exempt. For a command that writes to a protected file, Claude Code asks you first, and Codex and Grok block. Cursor's own hook covers secret files only. Allow it only to apply a change you have already approved. See ADR 0016 |
| On session start or fork (SessionStart — all profiles) | Runs `sync-local-docs.sh` (Claude Code: through `worktree-setup.sh`; Codex: directly) so a fresh worktree's `tasks/` symlink is set up without a manual step — see "Worktree setup" and ADR 0009 |
| Before a shell command on Codex (PreToolUse) | `protect-config` blocks `apply_patch` (and `codex --codex-run-as-apply-patch`) run through the shell; the dedicated `apply_patch` tool goes through once its target paths pass the check. This guards against misuse and is not a boundary — see "Known limits" below |
| Before commit (Lefthook `pre-commit`) | `bash scripts/check.sh staged`: doc-health every time, plus shellcheck for staged harness files and lint for staged project files. An undetected language only warns here, and a project detected through its `Makefile` skips lint |
| Before commit (Lefthook `commit-msg`) | `bash scripts/check-commit-msg.sh` rejects commit messages that don't follow `.claude/rules/git.md` (`prefix: description`, single line, no agent trailers; editor comment lines ignored; `Merge`/`Revert` exempted) |
| On every PR / push to `main` (GitHub Actions) | Agent-independent backstop: doc-health and `bash scripts/check.sh all` run in CI regardless of whether local hooks ran — see ADR 0007 and ADR 0015 |

`check-doc-health.sh` fails when `AGENTS.md` or `CLAUDE.md` has more than 50 lines. Broken file references only print a WARN and do not fail the check.

---

## Continuous Integration

`.github/workflows/ci.yml` runs on pull requests targeting `main` and pushes to `main`, independent of whether the agent's local hooks fired:

| Job | What it checks |
|-----|-----------------|
| `changes` | `scripts/ci-detect-code-changes.sh` — plain-git check of whether the change set is docs-only (`docs/`, `idea/`, `research/`, root `*.md`); fails safe to running everything on any doubt. Edit `is_docs_only` in the script to adapt it |
| `doc-health` | `bash scripts/check-doc-health.sh` — runs on docs-only changes too |
| `checks` | `bash scripts/check.sh all` — doc-health; shellcheck at `--severity=error` over `scripts/*.sh`, `scripts/lib/*.sh`, `.claude/hooks/` and `.codex/hooks/` (each with its `lib/`), and everything under `.cursor/hooks/`; every `tests/*.test.sh` and `scripts/test-cursor-hooks.sh`; and the language's checks if project files are tracked |

`checks` is skipped on docs-only changes via a job-level `if:`. A job skipped that way reports as success and does not block a required check, whereas a workflow skipped by `on.<event>.paths` filters leaves required checks pending forever — so use job-level `if:`, not path filters. The condition is `!cancelled() && needs.changes.outputs.code != 'false'`, so a failed or crashed `changes` job runs everything instead of skipping it.

This is a language-agnostic template with no application code yet, so CI only covers the template's own testable surface. Once project files are tracked, `checks` also runs the language's checks, and stays red until you add the steps that install your language's tools to that job (see the Checklist below). See ADR 0007 and ADR 0015 for the rationale.

### Protect `main` on GitHub

The local guards only see commands an agent runs. The protection that holds is a ruleset on GitHub, once you have imported it. `.github/rulesets/main.json` requires a pull request (no approvals, so that a solo maintainer can merge their own) and the `Checks` and `Doc Health` jobs, and forbids force-pushing and deleting the default branch. GitHub does not read the file by itself; import it once per repository, under Settings → Rules → Rulesets → New ruleset → Import a ruleset, or with:

```bash
gh api --method POST 'repos/{owner}/{repo}/rulesets' --input .github/rulesets/main.json
```

Then confirm that a direct push to `main` is refused. From that point a commit made with `ALLOW_MAIN_COMMIT=1` cannot be pushed directly either. If you rename a CI job, change the ruleset too, or pull requests wait forever. A pull request can also change the CI jobs it is checked by, so read changes under `.github/` before you merge. Whether rulesets work on a private repository depends on your GitHub plan.

### Check before a push

A pushed commit cannot be taken back, so `scripts/check-push.sh` looks for secrets (private keys and common token formats) and for names you do not want to publish. It reads added lines, new paths, commit messages, and the branch name, in every commit of the range. It prints only the kind and the place of a hit, never the text. `git-guard` runs it on every `git push` that Claude Code or Codex makes.

Write the private names, such as client names, in `tasks/reference/private-names.txt` in the main checkout: one per line, `#` for comments. Upper and lower case are treated as the same for ASCII letters only. The file is not tracked by git, so **each clone needs its own**; the worktrees of a clone share it. If you have no names to list, leave one comment line:

```bash
mkdir -p tasks/reference
echo '# no private names' > tasks/reference/private-names.txt
```

Without the file, a push to a public repository, or to one that `gh` cannot confirm as private, is blocked. A push to a private repository is checked for secrets only. The file is protected, so an agent cannot empty it on its own. If a hit is fine to publish, push from your own terminal.

Each push first asks its destination, with one `git ls-remote`, which commits it already has, and every other commit is checked. If the destination cannot be reached, does not answer in time, or is more than one URL, the push is blocked.

Write the push as a command of its own, with the remote and branch names spelled out. `git commit … && git push`, `git push origin "$BRANCH"`, and `git push --all` are blocked, because the hook runs before the line does and cannot tell what would be pushed. Annotated tags are blocked too; push them from your own terminal.

### Choose who approves a merge

`.claude/merge-approver.conf` holds one word. `human` (the default) means that you approve every merge. `pm` lets the session you named as the PM merge ordinary pull requests through `/land-task` and report to you afterwards.

To switch, change the word in a pull request and merge it yourself. Only the version on `origin/main` counts, so a pull request cannot approve itself. Even with `pm`, you still approve some pull requests, for example those that touch protected files or the rules and scripts of this harness, that fall under the approval list, or that have no evidence. The full list and the conditions are in `docs/specs/dev-flow.md`, chapter 4. This is a written procedure, not a lock: running `gh pr merge` directly bypasses it.

---

## Hook Profiles

Hooks are gated by `HOOK_PROFILE` (default `standard`). Set it per session to dial guardrail strength up or down without disabling hooks entirely. See ADR 0003 for rationale.

| Profile | Active hooks | Use when |
|---------|--------------|----------|
| `minimal` | post-lint | Prototyping, demos, external repos |
| `standard` (default) | post-lint, protect-config, protect-shell, stop-check, context-checkpoint, git-guard | Day-to-day development |
| `strict` | all of standard (+ future hooks) | Pre-release, hardening branches |

The SessionStart `tasks/` setup runs on all profiles (ADR 0009), independent of `HOOK_PROFILE`. On Codex, `context-checkpoint` runs only under the `strict` profile.

```bash
HOOK_PROFILE=minimal claude     # loosen Claude Code
HOOK_PROFILE=strict claude      # tighten Claude Code
HOOK_PROFILE=minimal codex      # loosen Codex
HOOK_PROFILE=strict codex       # tighten Codex
```

### Context checkpoint

`context-checkpoint.mjs` reads **real token usage** from the transcript (`message.usage`, sidechains excluded). When one response called the model more than once (`usage.iterations`), the top-level usage is a sum over those calls, so only the last `type: "message"` entry is counted.

It has two stages. At each one it speaks once while the agent is working, and once more when the agent tries to finish, where it sends the agent back to write a handover:

| Variable | Effect |
|----------|--------|
| `CONTEXT_CHECKPOINT_SOFT` | First stage, in tokens. Unset: `200000` or 50% of the model's context window, whichever is smaller |
| `CONTEXT_CHECKPOINT_HARD` | Second stage. Unset: `280000` or 70% of the window, whichever is smaller. If it is not above the first stage, 1.4 × the first stage is used |
| `CONTEXT_CHECKPOINT_RESET` | Dropping below this re-arms both stages. Unset: `160000` or 40% of the window, whichever is smaller. If it is not below the first stage, 0.8 × the first stage is used |
| `CONTEXT_CHECKPOINT_STATE_DIR` | Where the once-per-stage stamp files go. Unset: the OS temp directory |

The window size comes from the hook input. If it is missing, the token numbers are used as they are. The old `SUGGEST_COMPACT_*` variables no longer have any effect, and `SUGGEST_COMPACT_WINDOW` has no replacement.

What to expect:

- **A session started in a linked worktree counts as a lane.** The hook tells it to report to its PM, or to ask you for `/clear` when there is none. A session started in the main checkout is told to ask for `/clear` directly, even if it moves to a worktree later.
- **It never stops the agent twice in a row.** The end of the extra turn always goes through, and `stop-check` does not run there either. The message therefore tells the agent to run `bash scripts/check.sh worktree` itself if it touched files that go into git (new ones included) or `stop-check` had failed.
- **Interrupting the extra turn uses up that stage.** The next one comes at the second stage, or after usage has dropped below the reset point.
- **The first stage does not stop a session with background work still running.** The second stage does.
- **With `claude -p`, the final output can become the handover message** instead of the answer. For long unattended runs, raise the stages: `CONTEXT_CHECKPOINT_SOFT=900000 claude -p "..."`.
- If the usage cannot be read, the stamp file cannot be created, or the input has no `session_id`, the hook stays silent. If it cannot tell a worktree from the main checkout, it does not stop the end of a turn.

On Codex the hook only speaks while the agent is working; it does not stop the end of a turn. It reads the usage and the window from Codex's own session records. Codex runs project hooks only after you trust them: `codex exec --trust` trusts the project but not its hooks, so open `/hooks` in an interactive Codex session to review and trust them. Codex skips a new or changed hook until you do. Codex does not tell hooks whether they run inside a subagent, so a subagent can still use up the notice there.

`ctx-now.mjs` lists **live** Claude Code sessions that were started in any worktree of this repository and prints their context usage. It uses `CONTEXT_CHECKPOINT_SOFT` and `CONTEXT_CHECKPOINT_HARD` when they are set (with the same 1.4 × adjustment); otherwise it marks 200k and 280k, because it does not know each session's window size. `pm-boot.sh` shows the same numbers. It always exits 0 and reports unreadable state on stdout instead of failing. Sessions are selected by their initial working directory (not the current `cd`). It reads Claude Code’s undocumented on-disk session files (`sessions/*.json` and `projects/*/*.jsonl`), so a Claude Code upgrade can break it; the shape was checked on 2.1.357. Codex and Cursor sessions are not shown.

The listing is scoped to the **repository you run the command in** (via `git worktree list`). A session counts as live when its stored pid still exists; if a stale session file’s pid was reused by another process, that row can be a false positive. Sessions started in a **nested git repo** inside that tree still appear when their initial cwd falls under a worktree root.

```bash
node scripts/ctx-now.mjs
```

### Hook paths and startup failures

Claude Code hooks in `.claude/settings.json` invoke scripts via `$CLAUDE_PROJECT_DIR` (absolute). Codex hooks in `.codex/hooks.json` build paths with `git rev-parse --show-toplevel`. Either way, hooks keep working when the session `cd`s into a subdirectory. `stop-check` resolves the repo/worktree root the same way, then runs that checkout's `scripts/check.sh`. If it has none, the copy next to the hook is used; if neither exists, it blocks.

On Claude Code **v2.1.295+**, `onFailure: "block"` on **protect-config**, **protect-shell**, and **git-guard** also stops the tool when the hook itself fails: any non-zero exit other than 2, a timeout, or a script that cannot start. How older Claude Code versions treat unknown keys is unverified. **Recovery:** if a guard hook is missing or broken, fix the hook file from a normal terminal (or restore from git); a broken **git-guard** or **protect-shell** can block all Bash tools, and broken **protect-config** can block Write/Edit.

The same three guards carry `onFailure: "block"` on **Codex**, where `protect-config` also runs before shell commands: if any of these scripts is missing or broken, shell commands stop, and a broken `protect-config` stops edits too. How older Codex versions treat `onFailure`, and what Codex does when a guard runs out of time, have not been measured. **Recovery**, from a normal terminal:

```bash
git checkout <ref> -- .claude/hooks .codex/hooks scripts/lib
```

This overwrites uncommitted changes under those paths, and git cannot bring them back. Copy them somewhere else first.

Two things to know when changing `.codex/hooks.json`:

- Codex asks for the hooks to be reviewed again (`/hooks`) after the file changes.
- In a linked worktree, Codex uses the main checkout's `.codex/hooks.json`, so a wiring change on a worktree branch has no effect until it reaches the main checkout. The scripts themselves come from the worktree: when the main checkout wires a new guard, a worktree on an older branch does not have that script, and its shell commands are expected to stop (not measured). Bring the branch up to date with `main` first.

`$CLAUDE_PROJECT_DIR` points at where the session started, not necessarily the active worktree — editing hooks on a worktree branch does not change which copy runs until you start a new session from that worktree.

**Known limits:**

- Without `jq`, protect-config blocks every edit and git-guard and protect-shell block every shell command on Claude Code and Codex (exit 2; to recover, install `jq` from a normal terminal), while the Cursor protect-config lets everything through (exit 0), and `stop-check` cannot report failures (exit 127, no block decision).
- `protect-shell` and `git-guard` catch slips, not someone working around them. They read the command text:
  - **Not seen by `protect-shell`:** a name hidden behind a glob or a variable (`.en?`), `grep -r`, writes made inside a program (`python3`) or by tools it does not know as writers (`git apply`, `patch`, `curl -o`, `wget -O`, `tar -C`, `find -delete`), some relative paths after `cd`, a folder reached through a glob in the middle (`rm .claude/*/x.sh`), writes behind `xargs`, and here-doc text that is not fed directly to a shell or a script interpreter (`cat <<EOF | bash` counts as text, and so does a `$(…)` inside that text).
  - **Not seen by `git-guard`:** git run inside `bash -c '…'`, `eval`, `xargs`, `cat <<EOF | bash`, a `case` branch, or a substitution in another command (`echo "$(git commit …)"`, `A=$(git push …) ls`); a commit on `main` from a feature worktree when the folder is a variable or `--git-dir` (`git -C "$M" commit`), or after `git checkout main &&` in the same command; `git push -f --all` from a feature branch; and `ALLOW_MAIN_COMMIT=1` counts even when it only appears in the commit message. The check before a push has the same blind spots, misses a destination changed in the command itself by `HOME=…`, `XDG_CONFIG_HOME=…`, or an ssh setting (`GIT_SSH_COMMAND=…`, `-c core.sshCommand=…`), and it does not run for Cursor, for your own terminal, with `HOOK_PROFILE=minimal`, or for tools that push by themselves (`gh repo create --push`).
  - **Not found by `check-push.sh`:** secret formats it does not know, names missing from your list, author names and emails, text in UTF-16 files, a name that differs only in the case of a non-ASCII letter, and a token with a letter or digit right before it. It can also report a public line again when a commit or a merge moves it. Submodules and worktrees of a bare repository are not supported. With `push.followTags=true` or `push.recurseSubmodules` set in your git config, a push also sends annotated tags or submodule commits, and their messages and contents are not read. A commit pushed to a private repository without the list is not checked again if you make the repository public later.
  - **Blocked needlessly:** a command that only names a secret file (`test -f .env`, `rg "id_rsa" scripts`), `cd "$W" && git commit` run from `main` (write the path out), a commit in a repository that the same command creates, whole-folder writes at the repository root or into `scripts/` (`git checkout .`, `cp docs/*.md .`), and writes to a copy in a temp folder that has the same name as a protected file.
- `protect-shell` asks only when the hook input shows that Claude Code is calling, because Codex runs the command when a hook answers "ask". A Claude Code with a changed `CLAUDE_CONFIG_DIR` is not recognized and gets a block. `scripts/grok-worker.sh` sets `GUARD_ASK=never`, which always turns the question into a block. In `claude -p` nobody can answer, so asking means refusing.
- Claude Code reads hooks from the `.claude/settings.json` of the folder it was started in. Started in a subfolder, it does not load these guards.
- The shell check for `apply_patch` on Codex guards against misuse and is not a boundary: a shell can write files in many other ways. It reads the command text without parsing quotes, so it errs in both directions:
  - **Not seen:** `bash -c 'apply_patch …'`, `eval`, and `xargs`; quotes or a JSON escape inside the word (`apply_"patch"`, `apply\u005fpatch`); a quoted prefix (`"env" apply_patch`); a path containing spaces (`"/opt/my tools/apply_patch"`); a prefix whose option takes a value (`sudo -u root apply_patch`); other prefixes (`timeout`, `nice`, `stdbuf`, `setsid`, `builtin`, `coproc`); a leading redirect (`<p.txt apply_patch`).
  - **Blocked needlessly:** `rg "tool_name|apply_patch"`, `command -v apply_patch`, and a commit message or here-doc with a line that starts with `apply_patch`. Reword the command, or run it from a normal terminal.
- Codex hooks do not start outside a git repository, or when the session cwd is inside a submodule that has no `.codex/hooks/` of its own: the script path does not resolve (exit 127, or 1 for the `node` hook). `onFailure: "block"` on the three guards then stops shell commands and edits, so start Codex from a checkout that has the hooks. Older Codex versions have not been measured.
- `scripts/check.sh` looks for `Makefile` / `package.json` etc. only at the repo root. If manifests exist only in subfolders, or the language is not one it knows, changed project files fail the check; add a root `Makefile` whose `test:` target runs your real tests. It cannot tell an empty `test:` target from a real one.
- `stop-check` only looks at uncommitted changes, and for harness files it only runs the tests that name them. CI runs everything.
- `check.sh worktree` fails once its checks have taken 540 seconds in total, and names the check it stopped and the ones it did not run. Claude Code and Codex cut a stop hook off at about 600 seconds and let the session end without a word, so the script gives up first. If you set the hook's `timeout` below 540 seconds, a slow check still passes silently. In a project whose checks take longer than that, every stop is blocked once. What Cursor does when its stop hook runs out of time has not been measured.
- When `check.sh worktree` stops a check at the time limit, it kills that check's process group. A child that moved itself into another process group can keep running.
- Outside a git repository, or when git itself fails to find the repository (for example, because of `safe.directory`), the stop check does nothing and lets the session end. `check.sh staged` and `check.sh all` fail there and show git's error.
- Inside a submodule, `stop-check` checks the submodule, not the parent repo.
- The evidence gate warns after the fact: the warning arrives together with the result of `gh pr create`. How Codex shows it has not been measured. It lets the command through when it cannot judge, and it reads only the command text:
  - **Not seen:** `gh` behind an alias or a variable, `bash -c 'gh pr create …'`, `gh pr new`, and `gh pr -R o/r create`.
  - **Judged from the wrong place:** a one-line `git commit … && gh pr create` is checked against the commit before the new one; `cd "$VAR" && gh pr create` is judged from the folder where the command started.
  - **Blocked needlessly (only with `--head`):** a one-line `git push … && gh pr create --head …` (it is judged before the push; run the two commands separately), `GH_REPO=o/r gh pr create --head …` (`-R o/r` goes through), `cd "$VAR" && gh pr create --head …` when the branch belongs to another repository, a body written as `$'…\'…'` that contains `--head <word>`, and `gh pr create --dry-run --head …` when the branch is missing or differs.
  - **Silent when it should warn:** when `--base` names a branch that has no local `origin/<base>`, the gate compares with the default branch instead, so a change that contains code against the real base can pass as docs-only.
- `scripts/verify.sh status` picks the last record of a commit by start time when the records are under different ids, so a run that started earlier and failed later does not hide a PASS. With `CDPATH` exported it can report that there is no evidence.
- Evidence proves that something ran, not that it was the right thing: a meaningless command passes, and the files can be written by hand. Reviewers judge the content.
- `scripts/verify.sh run` refuses `git` and `gh` as the command, but not when they are wrapped (`bash -c`, `env`, a script), and the other guards do not see inside it.

See ADR 0009 for what was measured and what remains unverified.

---

## Session Contexts

`contexts/*.md` are purpose-specific system prompts. For Claude Code they complement `CLAUDE.md`; for Codex they complement `AGENTS.md` and project skills. `contexts/*.md` stays the single source; two ways to load one, depending on when you need it:

**Session start / automation** — inject at launch when your tool supports an appended system prompt:

```bash
claude --append-system-prompt "$(cat contexts/dev.md)"
```

Suggested shell aliases:

```bash
alias cc-dev='claude --append-system-prompt "$(cat contexts/dev.md)"'
alias cc-review='HOOK_PROFILE=strict claude --append-system-prompt "$(cat contexts/review.md)"'
alias cc-research='claude --append-system-prompt "$(cat contexts/research.md)"'
alias cc-debug='claude --append-system-prompt "$(cat contexts/debug.md)"'
```

**Mid-session (Claude Code only)** — load a context interactively without restarting, via a `disable-model-invocation` skill that dynamically injects the matching `contexts/*.md` file (see ADR 0009):

```
/context-dev
/context-review
/context-research
/context-debug
```

| Context | Focus | Interactive skill |
|---------|-------|--------------------|
| `dev.md` | Plan → TDD → Verify, subagent delegation rules | `/context-dev` |
| `review.md` | Read-only stance, Blocking/Suggestion/Nit categorization | `/context-review` |
| `research.md` | Comparing options, writing to `research/`, promoting to ADR | `/context-research` |
| `debug.md` | Reproduce → hypothesize → verify → fix loop | `/context-debug` |

---

## Code Review

Five mechanisms with different cost/depth trade-offs. Pick by context, not habit.

| Mechanism | Where | When to use |
|-----------|-------|-------------|
| `code-review` skill | Main conversation | Short diffs (~few hundred lines), inline self-review before commit |
| `code-reviewer` subagent | Isolated read-only context | Single-perspective review of a large diff that would pollute the main context |
| `multi-review` workflow | 6 isolated contexts in parallel | Full PR review. 6 specialists (correctness / security / tests / performance / readability / docs-adr) evaluate independently and a coordinator merges findings |
| `review-cycle` command | Main conversation, orchestrates subagents | Run review→fix→re-review automatically until no actionable findings remain (max 3 rounds) |
| External independent review | Tool-dependent | Pre-merge final gate when independent verification is needed |

`multi-review` is the default for PR review. Each reviewer lives in `.claude/agents/reviewers/<angle>.md` for Claude Code and `.codex/agents/review-<angle>.toml` for Codex, with read-only intent and a fixed-shape body (Mission / Checklist / Process / Output / Rules). The `docs-adr` reviewer is adaptive: it auto-skips ADR/spec/rule checks when those files are absent, so the reviewer setup is portable to other repositories.

```bash
/multi-review                # local HEAD vs main
/multi-review 123            # PR #123
/multi-review 123 --skip=performance,docs-adr
/multi-review 123 --only=security,correctness
```

See ADR 0004 for the design rationale.

---

## Task Tracking

`tasks/` is **git-ignored local working state** (like `tmp/` and `log/`), not shipped to teammates — share via the PR body. The convention itself lives in committed docs, so it travels with every clone:

- `.claude/rules/tasks.md` — canonical schema and lifecycle (Codex: see `AGENTS.md` → `.claude/rules/`). Always loaded in Claude Code sessions (no `paths` frontmatter); see the 2026-12-24 addendum in ADR 0009 (a).
- Each task gets its own plan (`tasks/<id>-todo.md`), notes (`tasks/<id>-notes.md`) and worker briefs (`tasks/<id>-brief-<n>.md`); `tasks/tasks.jsonl` is the status registry (one line per task, upserted by `id`). There is no privileged single `todo.md`.

Update a registry line safely (locked, atomic write) with the helper:

```bash
bash scripts/sync-tasks.sh list                          # show all tasks
bash scripts/sync-tasks.sh get <id>                      # show one task
bash scripts/sync-tasks.sh inflight                      # tasks with status≠done
bash scripts/sync-tasks.sh upsert <id> status=in_progress branch=feature/x pr=12
bash scripts/sync-tasks.sh lint                          # validate registry schema
```

At the start of a PM orchestration session, run `bash scripts/pm-boot.sh` for a read-only snapshot in five sections: focus mode, lane registry, in-flight tasks, live session context usage, and open PRs. It always exits 0 and distinguishes missing files, zero rows, and unreadable sections. It needs `git`, and uses `jq`, `python3` (via `sync-tasks.sh`), `gh`, and `node` (`ctx-now.mjs`); if one of those is missing, only the sections that need it are marked unreadable. Shapes for `tasks/reference/lanes.json` and `tasks/reference/focus/focus.json` match the orchestration skill and `/focus`.

```bash
bash scripts/pm-boot.sh
```

To see which worktree belongs to which task, run `bash scripts/lanes.sh`. It prints one line per worktree of this repository with its task, status, branch, and PR, and marks worktrees that remain after their task is done. It only reads. If Orca (an external app that runs several sessions and worktrees side by side) is running, each agent's state is added; without it that column is `-`. It is optional, and it is separate from `tasks/reference/lanes.json`, which tracks shared resources.

`by=` shows how the task was found: `branch` (the registry's `branch`), `folder` (the worktree folder is named after the task `id`), or `done-file` (the branch name appears in `tasks/done/`). `?` means that more than one task matched. `[missing]` marks a worktree whose folder is gone, and `orca: partial` means that Orca returned only part of its list.

```bash
bash scripts/lanes.sh
```

Implementation briefs go to Grok Build by default, launched only through `scripts/grok-worker.sh`. Usage, exit codes, and known limits are in the orchestration skill (`.claude/skills/orchestration/SKILL.md`); the exceptions that go to a Claude subagent are in `.claude/rules/model-roles.md`.

### Worktree setup

`tasks/` is **single-sourced in the main checkout (分岐元)**. Because it is git-ignored, a fresh `git worktree` starts without it. Whether that is set up for you depends on the tool (all `HOOK_PROFILE` levels — see ADR 0009):

| Tool | Setup |
|------|-------|
| Claude Code, session started or forked in the worktree | Automatic: SessionStart hook (`worktree-setup.sh`) |
| Claude Code, worktree it creates itself (`--worktree`, `isolation: "worktree"` subagents) | Automatic: `worktree.symlinkDirectories` in `.claude/settings.json` |
| Codex, session started or forked in the worktree | Automatic: SessionStart hook in `.codex/hooks.json` |
| Cursor | Manual |

Where none of these applies (for example a worktree you add with `git worktree add` in the middle of a session), run it once in the new worktree:

```bash
bash scripts/sync-local-docs.sh            # symlink tasks/ to the main checkout (+ copy any gitignored docs)
bash scripts/sync-local-docs.sh --dry-run  # preview without changing anything
```

It auto-detects the main checkout via `git rev-parse --git-common-dir`, no-ops when run from the main checkout itself, and symlinks the worktree's `tasks/` to the shared one. If the worktree already has a real `tasks/` directory (not a symlink), the script skips creating the symlink and warns — move that directory's contents into the main checkout's `tasks/` first, then delete the empty directory, and run sync again. So every worktree reads/writes one `tasks/tasks.jsonl` registry, todo files, and `tasks/done/` — all worktrees' work is visible in one place, and nothing is lost when a worktree is deleted (no copy-back step). Use `bash scripts/sync-tasks.sh upsert <id> ...` to update the shared registry safely, and give non-main-track task ids a namespace prefix (e.g. `payments-<slug>`) so the shared registry has no id collisions. If your project also git-ignores some docs (spec, business notes), list them in the `PATHS` array of `sync-local-docs.sh` to have them copied in too. Files tracked on the worktree's branch are never overwritten; untracked files with the same name are replaced by the main checkout's version on every sync, so `git add` anything you want to keep. PATHS entries that hit tracked files whose spelling differs only by ASCII letter case, paths whose spelling contains `..`, or whose parent folder is a git submodule (mode 160000) on the worktree index, are reported and skipped without changing the exit code for that skip alone. For any other copy failure the script keeps syncing the remaining entries and exits non-zero at the end; failures to read the git index (for example a corrupt index) still stop the script immediately. Non-ASCII case differences (such as `é` vs `É`) are not detected as case-only collisions.

---

## Checklist: What to Edit When Starting a New Project

Files you **must** edit:

- [ ] Install language tools (see Prerequisites above)
- [ ] `docs/spec.md` — Write project purpose and goals
- [ ] `docs/adr/000*-*.md` — Record your tech stack decisions
- [ ] `scripts/check.sh` — Confirm it detects your language; if not, add a root `Makefile` with a real `test:` target
- [ ] `.github/workflows/ci.yml` — Add the steps that install your language's tools to the `checks` job
- [ ] `tasks/reference/private-names.txt` — List the names that must not be published (see "Check before a push")
- [ ] `.github/rulesets/main.json` — Import it into GitHub (see "Protect `main` on GitHub")
- [ ] `.claude/hooks/post-lint.sh` / `.codex/hooks/post-lint.sh` — Uncomment the block for your language
- [ ] `tasks/<id>-todo.md` + `tasks/tasks.jsonl` — Add your first task (see `.claude/rules/tasks.md`)
- [ ] `AGENTS.md` — Add project-specific rules if needed (keep under 50 lines)

Files you should **not** change (they are the guardrails themselves):

- `.claude/settings.json`
- `.codex/hooks.json`
- `.claude/hooks/protect-config.sh` / `.codex/hooks/protect-config.sh`
- `.claude/hooks/protect-shell.sh` / `.codex/hooks/protect-shell.sh`
- `.claude/hooks/git-guard.sh` / `.codex/hooks/git-guard.sh`
- `.claude/hooks/stop-check.sh` / `.codex/hooks/stop-check.sh`
- `scripts/lib/protected.sh` / `scripts/lib/shell-scan.sh`
- `scripts/check.sh` (except to add or change a language's commands)
- `scripts/check-push.sh`
- `scripts/lib/merge-approver.sh` / `.claude/merge-approver.conf` (except to switch the approver yourself)
- `scripts/check-doc-health.sh`

---

## Development Flow

```
1. Dump all ideas into idea/
2. Research and explore in research/
3. Consolidate into docs/spec.md  ← use the `spec-interview` skill to drive this interactively
4. Record decisions in docs/adr/
5. Break work into `tasks/<id>-todo.md` + a `tasks/tasks.jsonl` line  ← use the `plan-mode` skill
6. Run `claude` or `codex` and start building (TDD via the `tdd` skill)
```

**Write the spec before writing code.** Claude Code and Codex read `docs/spec.md` and `docs/adr/` before implementing anything.

The `spec-interview` skill uses `AskUserQuestion` to walk you through purpose / scope / acceptance criteria / constraints / trade-offs, then writes the result to `docs/spec.md`. Run it in its own session, then `/clear` and start a fresh session for implementation — this keeps specification bias from leaking into implementation decisions.

---

## References

- [Coding Agent Workflow (2026)](https://nyosegawa.github.io/posts/coding-agent-workflow-2026/)
- [Harness Engineering Best Practices](https://nyosegawa.com/posts/harness-engineering-best-practices-2026/)
