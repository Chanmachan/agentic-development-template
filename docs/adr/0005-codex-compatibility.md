# ADR 0005: Codex 互換レイヤーの追加

- Status: Accepted
- Date: 2026-06-08
- Last-validated: 2026-12-25

## Context

このテンプレートは、すでに Claude Code 向けの構成を持っている。

- 共通ルール: `AGENTS.md`
- Claude Code 固有の実行時指示: `CLAUDE.md`
- Claude Code 向けの skills / agents / commands / hooks / rules: `.claude/`
- セッション目的別プロンプト: `contexts/`

一方で、このリポジトリは Codex でも使う。運用知識が `.claude/` にだけ置かれていると、Codex セッションでは計画、TDD、レビュー agent、hook profile、git rule などの重要なワークフローを参照できない。

## Decision

Claude Code のサポートを維持したまま、Codex 互換レイヤーを追加する。

- Codex project skills は `.agents/skills/` に置く。
- Codex hooks は `.codex/hooks/` に置き、`.codex/hooks.json` で配線する。
- Codex agents は `.codex/agents/*.toml` に置く。専門 review agents は `.codex/agents/review-*.toml` として同じ階層に置く。
- Codex command 相当の workflow は `.agents/skills/` に置く (`fix-review`, `handoff`, `multi-review`, `review-cycle`)。
- 共有ルール文書は `.claude/rules/*.md` に置き、Codex は `AGENTS.md` から参照する。`.codex/rules/` は Starlark の execpolicy (`.rules`) 専用で `.md` は読まれない。(2026-11: `.codex/rules/*.md` symlink は削除。理由は ADR 0008 (d) の追記)
- `AGENTS.md` は、すべての agent が常時読むリポジトリ共通ルールの source of truth として維持する。
- `CLAUDE.md` は Claude Code 固有の指示として維持し、Codex が安全に動くための必須ファイルにはしない。

`.claude/` は削除しない。Claude Code 利用者は既存の挙動を維持し、Codex 利用者は同等の repo-local settings を使えるようにする。

### 追記 (2026-12-24): 起動パスと `/hooks`

`.codex/hooks.json` の各 `command` は `bash "$(git rev-parse --show-toplevel)/.codex/hooks/…"`（`suggest-compact` は `node … .mjs`、`SessionStart` は `scripts/sync-local-docs.sh`）の形にし、セッション cwd がサブディレクトリでもスクリプトを解決できるようにした。公式 docs (https://learn.chatgpt.com/docs/hooks) によると、新しい hook と変わった hook は `/hooks` で信頼するまで skip される。定義を変えたら信頼し直す。信頼する前に見る範囲は `.codex/hooks.json`、`.codex/hooks/`、`scripts/` (hook が `scripts/sync-local-docs.sh` と `scripts/lib/` も実行するため)。linked worktree では hook の定義が分岐元から読まれることがあり (同 docs)、worktree ごとに信頼が要るかは未確認。git の外と、`.codex/hooks/` を持たない submodule の中では、パスが解決できず hook は起動しない (exit 127、`node` の hook は 1)。

## Consequences

### Positive

- Codex でも Claude Code と同じ計画、TDD、レビュー、hook、git rule のワークフローを使える。
- Claude Code 互換性を壊さずに済む。
- ツール固有ファイルが分離されるため、将来の syntax change は該当レイヤーだけで扱いやすい。

### Negative / Tradeoffs

- `.claude/` と `.codex/` の間で一部内容が重複する。今後ワークフローを変更するときは両レイヤーを更新する必要がある。
- Codex workflow skills は Claude slash commands を写した手順書だが、正確な呼び出し方法は利用する Codex surface に依存する。
- hook schema はツールごとに独立して変わる可能性がある。`.codex/hooks.json` は Codex 固有の配線点として扱う。

## References

- ADR 0001: Template baseline for agentic development
- ADR 0002: Skills-first architecture と4層分離
- ADR 0003: Hook profiles, contexts ディレクトリ, bash/Node.js ハイブリッド
- ADR 0004: Multi-perspective PR review via specialized reviewer subagents
