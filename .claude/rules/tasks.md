# Task Tracking Rules

`tasks/` is git-ignored local state, single-sourced in the main checkout (worktrees symlink to it; setup: README "Worktree setup"). Share with reviewers via the PR body. This file is the canonical spec.

## Layout

- `tasks/tasks.jsonl` — status registry. One JSON object per line, one line per task; `done` lines stay as the ledger.
- `tasks/<id>-todo.md` — plan / checklist of one task. No privileged single `todo.md`.
- `tasks/done/<id>.md` — self-contained record once MERGED (概要 / branch / commits / PR / 検証結果).
- `tasks/reference/` — briefs, conventions, check scripts. Not tasks, not in the registry.
- `tasks/backlog.md` — out-of-scope gaps, one `- [ ]` line each with its source (file:line or PR comment). Log them, don't drop them. Read-only agents report gaps instead of writing here.

## Registry

- Session start: read in-flight lines only (`bash scripts/sync-tasks.sh inflight`), then open the todo you need. Don't lose sight of top-level lines (`parent` is null).
- Write only with `bash scripts/sync-tasks.sh upsert <id> key=value ...`: one line per `id`, updated in place, serialized with a lock. Check with `lint`.

| field | meaning |
|-------|---------|
| `id` | unique kebab-case slug, same as the todo / done filenames. On a non-main track, prefix it with the track name (`payments-<slug>`). |
| `title` / `note` | short label / optional one-liner (`null` if unused). |
| `status` | `planned` → `in_progress` → `review` → `done`, or `blocked`. |
| `branch` / `pr` | branch name / PR number, or `null`. |
| `parent` | parent task `id`, or `null`. A child slice may point `todo` at the parent's todo; its `done` file still uses the child's own `id`. |
| `todo` / `done` | path to the todo / path to the done file once MERGED, else `null`. |
| `updated` | `YYYY-MM-DD` of the last change. |

## Lifecycle

1. Plan approved → write the todo, add a `planned` or `in_progress` line.
2. Branch cut → `in_progress` + `branch`. PR opened → `review` + `pr`. Stuck → `blocked` + the reason in `note`.
3. MERGED → write `tasks/done/<id>.md` and reopen it to check, then set `done` in the registry, then remove the todo unless another unfinished line points at it (`land-task` skill).

A `done` child does not finish its parent: see "完遂の判定" in the `orchestration` skill.
