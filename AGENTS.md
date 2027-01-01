# Repository Instructions

## Source of truth
- Code, tests, schemas, ADRs, and CI are truth. Prose docs are not.
- Requirements: `docs/spec.md`
- Architecture decisions: `docs/adr/` (how to write: `.claude/rules/adr.md`)

## Workflow
- In a fresh worktree, run `bash scripts/sync-local-docs.sh` first: `tasks/` is git-ignored and does not come with the branch (see README "Worktree setup"). Claude Code and Codex do this automatically (ADR 0009); Cursor, and any worktree where `tasks/` is still missing, needs the manual step.
- Do not start implementation before reading:
    - `docs/spec.md`
    - relevant ADRs in `docs/adr/`
- Plan → plan review → implement. Never start coding without a plan, except for the small changes the `plan-mode` skill exempts. When you may start, what a human must approve, and the check before a push: `docs/specs/dev-flow.md` chapter 4.
- Implementation work goes on a feature branch (see `.claude/rules/git.md`), never directly on `main`.
- Track every task per `.claude/rules/tasks.md`: each task has its own plan (`tasks/{id}-todo.md`), notes (`tasks/{id}-notes.md`) and worker briefs (`tasks/{id}-brief-{n}.md`), and `tasks/tasks.jsonl` is the status registry. There is no privileged single todo.md. Out-of-scope gaps: see backlog conventions in `.claude/rules/tasks.md`.

## Quality gates
- Run lint, typecheck, and tests before finishing.
- Before opening a PR, run the changed behavior for real and record it with `bash scripts/verify.sh <id> run -- <command>` (see the `verify` skill). Passing checks alone is not completion.
- Never modify lint/type/test config to make errors disappear.
- Never use `git commit --no-verify`.

## Guardrails
- Do not edit `.env*`, lockfiles, or `.git/`.
- Add or update tests for every behavior change.

## Repo map
- ideas: `idea/`
- research: `research/`
- specs/docs: `docs/`
- tasks: `tasks/`
- Claude hooks/skills/subagents/rules: `.claude/`
- Codex hooks/agents: `.codex/`
- Codex skills: `.agents/skills/`
- Cursor implementer harness: `.cursor/`
- session contexts: `contexts/`
