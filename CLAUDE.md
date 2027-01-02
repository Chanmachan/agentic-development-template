# Claude Code Instructions

See: @AGENTS.md

## Workflow phases

1. **Plan** — 非自明な変更は `planner` subagent または Plan Mode (`plan-mode` skill) で計画し、計画を `tasks/{id}-todo.md`、調べと採否を `tasks/{id}-notes.md` に分けて残し、`tasks/tasks.jsonl` に状態行を追記する (`planned`/`in_progress`)。
2. **Plan review** — 実装の前に、上位モデルの planner レビュー (判断の当否・事実誤認・抜け) → `/tacit-review plan=tasks/{id}-todo.md` の 2 段を回す。**定常工程で省略しない** (`plan-mode` skill の skip 条件に当たる軽微な変更を除く)。指摘は裏取りしてから採否を決め、結論と棄却理由を記録 (`tasks/{id}-notes.md`) に書く。着手してよい時と、人間の承認が要る計画は `docs/specs/dev-flow.md` の 4 章 (`.claude/rules/model-roles.md`)。
3. **Implement** — `tdd` skill に従い、失敗するテスト → 最小実装 → リファクタの順で進める。
4. **Verify** — lint / typecheck / test を通す (`stop-check.sh` が強制)。commit した後、PR の前とレビューの直しの後に、変えた振る舞いを実際に動かして `verify` skill で証拠を残す。
5. **Commit** — `.claude/rules/git.md` に従う。`main` への直接コミットと `--no-verify` は `git-guard.sh` がブロックする。PR レビュー対応は `/fix-review`。指摘ゼロまで自動で回すなら `/review-cycle`、暗黙の前提を洗うなら `/tacit-review`。
6. **Archive** — MERGED したら `tasks/done/{id}.md` に記録を書いて開き直し、`tasks/tasks.jsonl` の当該行を `status:"done"` + `done` パスに更新してから、元の計画・記録・指示書を消す (未完の別の行が指している計画と、その記録は残す)。`/land-task` がこの順で行う。`id` は内容が一目で分かる slug。

## Task tracking

> 正本のスキーマ・ライフサイクルは `.claude/rules/tasks.md`。以下は Claude 固有の運用補足。

- セッション開始時はまず `bash scripts/sync-tasks.sh inflight` で未完の行だけを見て (`tasks/tasks.jsonl` は丸ごと読まない)、関連する `tasks/{id}-notes.md` (無ければ todo) と `tasks/done/` の最新ノートを読んで直近の経緯を掴む。
- タスクごとに計画 `tasks/{id}-todo.md`・記録 `tasks/{id}-notes.md`・指示書 `tasks/{id}-brief-{n}.md` を持つ。特権的な単一 todo.md は廃止。
- 状態が動いたら (ブランチ作成 / PR open / blocked / merged) registry の当該行を**id キーで upsert** する (`id` ごとに 1 行、重複追記しない)。書き込みは `bash scripts/sync-tasks.sh upsert <id> ...` だけで行う。
- `tasks/done/{id}.md` は self-contained に保つ (概要 / ブランチ / コミット / PR / 検証結果)。done 行は台帳として jsonl に残す。
- `tasks/` は git 管理外。分岐元 1 本を正とし (全 worktree で共有)、共有は PR 本文経由で行う。

## Context management

- 調査タスクは `investigator` subagent に委譲する (メイン文脈の汚染を防ぐ)。
- セッションが長くなったら `/compact` より `/clear` を優先する (要約より破棄のほうが文脈をクリーンに保てる)。
- 大規模リファクタはコンテキスト消費 20% 未満の段階で着手する。
- 20KB を超えるファイルは丸ごと読まない。見出しや関数の場所を `grep -n` で見てから、要る範囲だけを読む。例外はレビュー対象の計画と diff で、範囲を分けて全部読む。
- `git show <rev>:<path>` の出力も同じ。先に `grep -n` に通して場所を見てから、範囲を絞って読む。

## Skills and subagents

- `.claude/skills/` — `spec-interview`, `plan-mode`, `tdd`, `mutation-testing`, `code-review`, `repo-audit`, `orchestration`, `verify`, `context-{dev,review,research,debug}` (オンデマンドロード)
- `.agents/skills/` — `fix-review`, `handoff`, `land-task`, `multi-review`, `review-cycle`, `verify`, `verify-guide` (Codex workflow / オンデマンドロード)
- `.claude/agents/` — `planner`, `code-reviewer`, `investigator`, `enumerator` (委譲時にロード)
- `.claude/commands/` — `/fix-review`, `/review-cycle`, `/tacit-review`, `/multi-review`, `/handoff`, `/land-task`, `/verify-guide`, `/weekly-progress`, `/focus`
- `.claude/rules/` 索引: `git` / `tasks` / `pitfalls` / `model-roles` / `comments` の 5 本は path frontmatter 無しで常時ロード、`adr.md` と `pitfalls-<domain>.md` は `paths` 付き。セッション開始時に 5 本を一読 (未完タスクの確認は上記 Task tracking の明示指示)。

## Hook profiles and contexts

- フック強度は `HOOK_PROFILE` (`minimal`/`standard`/`strict`) で切り替える。詳細は README とADR 0003。
- セッション目的別のシステムプロンプトは `contexts/{dev,review,research,debug}.md`。起動時は `claude --append-system-prompt "$(cat contexts/dev.md)"`、セッション途中は `/context-dev` 等の skill で注入。

## Editing rules

- Fix code errors from hooks before proceeding.
- If the same mistake recurs, encode it as a test or hook.
