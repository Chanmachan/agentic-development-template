# Task Tracking Rules

`tasks/` is git-ignored local state, single-sourced in the main checkout (worktrees symlink to it; setup: README "Worktree setup"). Share with reviewers via the PR body. This file is the canonical spec.

## Layout

- `tasks/tasks.jsonl` — status registry. One JSON object per line, one line per task; `done` lines stay as the ledger.
- `tasks/<id>-todo.md` — the plan, written for the approver: design, scope, decisions needed, what approval accepts. Aim for about 3,000 characters. No privileged single `todo.md`.
- `tasks/<id>-notes.md` — the notes, written for whoever resumes: current state, approval quotes with time, findings, review outcomes, what to keep at landing. A task without one keeps all of this in its todo.
- `tasks/<id>-brief-<n>.md` — one worker brief (`<n>` = 1, 2, …), written once work may start (`docs/specs/dev-flow.md` chapter 4): line numbers, functions, tests.
- Notes and briefs are not in the registry; find them by name. A child slice that shares the parent's todo also shares the parent's notes, and names its briefs with its own `id`.
- `tasks/done/<id>.md` — self-contained record once MERGED (概要 / branch / commits / PR / 検証結果).
- `tasks/evidence/<id>/` — evidence recorded by `scripts/verify.sh` (`index.md`, full logs, attachments), shared by all worktrees. Never edit it by hand; `.evidence/<id>/` in a worktree is a copy for reviewers.
- `tasks/reference/` — conventions, check scripts. Not tasks, not in the registry.
- `tasks/backlog.md` — out-of-scope gaps, one `- [ ]` line each with its source (file:line or PR comment). Log them, don't drop them; fix one now only if it belongs in the current change. Read-only agents report gaps and the orchestrator or implementer records them.

## Registry

- Session start: read in-flight lines only (`bash scripts/sync-tasks.sh inflight`), then open the notes you need (the todo if there are none) and the recent `tasks/done/*.md`. Don't lose sight of top-level lines (`parent` is null).
- Write only with `bash scripts/sync-tasks.sh upsert <id> key=value ...`: one line per `id`, updated in place, serialized with a lock. Check with `lint`.

| field | meaning |
|-------|---------|
| `id` | unique kebab-case slug, same as the todo / done filenames. On a non-main track, prefix it with the track name (`payments-<slug>`). |
| `title` / `note` | short label / optional one-liner (`null` if unused). |
| `status` | `planned` → `in_progress` → `review` → `done`, or `blocked`. |
| `branch` / `pr` | branch name / PR number, or `null`. |
| `parent` | parent task `id`, or `null`. A child slice may point `todo` at the parent's todo; its `done` file still uses the child's own `id`. |
| `todo` / `done` | path to the todo (`null` once it is archived) / path to the done file once MERGED, else `null`. |
| `updated` | `YYYY-MM-DD` of the last change. |

## Lifecycle

1. Write the `承認の一覧` line in the notes during plan review, and quote the approval if one is needed. Once work may start (`docs/specs/dev-flow.md` chapter 4), add a `planned` or `in_progress` line.
2. Branch cut → `in_progress` + `branch`. PR opened → `review` + `pr`. Stuck → `blocked` + the reason in `note`.
3. MERGED → write `tasks/done/<id>.md` with the full plan and notes and reopen it to check, then set `done` in the registry, then remove the todo and notes unless another unfinished line points at that todo, remove the task's own briefs, and set `todo` to `null` (`land-task` skill).

A `done` child does not finish its parent. Before an autonomous loop stops, check the parent's `status`: if it is not `done`, pick the next slice from the parent's todo instead of stopping.
