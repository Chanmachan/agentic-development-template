---
name: plan-mode
description: Use before starting non-trivial implementation work — anything touching multiple files, introducing new abstractions, or with unclear requirements. Guides how to produce a written plan in tasks/<id>-todo.md and decide whether it needs user approval before coding. Trigger when the user asks to "plan", "design", "figure out how to", or when a request is ambiguous enough that jumping to code would be premature.
---

# Plan Mode Skill

## When to use

plan 必須 (いずれか該当したら計画フェーズを挟む):

- (a) テスト以外の変更ファイルが 2 個以上
- (b) 新規ファイル追加
- (c) DB migration・認証/認可・push 通知基盤に触れる
- (d) 公開 API・アプリ間契約 (server エンドポイント / スキーマ) のシグネチャ変更
- (e) ユーザ要求が複数解釈できる

全て非該当なら skip 可 (1 ファイル内の typo・明確な 1 行修正・ドキュメント修正)。**迷ったら plan**。

## How to plan

### 1. Inputs を揃える

- `docs/spec.md` の関連セクション
- 関連 ADR
- 既存コードの該当箇所 (調査が広範なら `investigator` / `planner` subagent に委譲)
- ユーザの要求文 (曖昧な部分は質問するか、合理的判断で進めて transparent に伝える)

### 2. 計画と記録を書く

読む人ごとにファイルを分ける (リポジトリ規約: `id` は内容が分かる kebab-case slug。置き場の正本は `.claude/rules/tasks.md`)。

- **計画** `tasks/<id>-todo.md` — 承認する人が読む。3,000 字を目安に、判断に要ることだけを書く
- **記録** `tasks/<id>-notes.md` — 続きをやる人が読む。調べた事実、レビューの採否、承認の原文、今の状態
- **指示書** `tasks/<id>-brief-<n>.md` — worker が読む。行番号・関数・テスト。着手してよくなってから、記録から起こす

計画のひな形:

```markdown
# <タスク名>

## Goal
1〜2 文で達成したい状態を書く。

## Approach
- 取るアプローチを 3〜5 個の bullet で
- 採用しなかった選択肢と理由も 1 行で

## Scope
- やること / やらないこと

## Steps
1. <最小の変更単位>
2. <最小の変更単位>

## Verification
- 自動で確認できる手段 (テスト、lint、typecheck)
- 手動で確認すべき項目 (UI 変更ならブラウザ確認手順)

## Risks
- 想定される失敗モードと、検知方法

## 決めてほしいこと
- <選択肢・推奨・理由。無ければ「なし」>

## 承認すると受け入れること
- <挙動の変化、消える物、未確認のまま進む点>
```

記録のひな形:

```markdown
# <タスク名> — 記録

## 再開メモ
- 今の状態 / 最後の commit / 次の一手 / 待っている物

## 承認
- <日時> <承認した物>: 「<答えの原文>」

## 調べ
- <事実> — path/to/file.ext:42

## レビューの採否
- <指摘> → 採用 / 棄却 (理由)

## 指示書に入れる物
- <worker が手を動かすのに要る細部>

## 着地で残す物
- 概要・決めた事と理由・検証結果・残り
```

着手してよくなったら `tasks/tasks.jsonl` へ状態行を追記する (`todo` には計画のパスを書く。記録と指示書は台帳に載せず、名前で辿る)。

### 3. 着手してよいかを決める

- 提示の前に Plan review (CLAUDE.md Workflow phase 2: 計画レビュアー → `/tacit-review`) を回し、指摘の採否と棄却理由を記録に書く。上の skip 条件に当たる軽微な変更は plan review も不要
- 記録に `承認の一覧: 当たる — <理由>` か `承認の一覧: 当たらない — <理由>` を 1 行書く。一覧と、着手してよい時の正本は `docs/specs/dev-flow.md` の 4 章。迷ったら「当たる」
- **当たる**: 計画をユーザに提示し、明示的な OK を得るまで実装に入らない。答えの原文と時刻を記録の「承認」に書く (`/clear` の後も計画の承認が有効である条件)
- **当たらない**: 計画レビューの指摘の採否を記録に書いたら、承認を待たずに実装へ進む。別の文脈の `planner` に計画を見せるのが計画レビュー
- ユーザが「先に見せて」と言ったときは、当たらない計画でも OK を待つ
- 計画への指摘があれば `tasks/<id>-todo.md` を更新する。当たる計画は再承認を取る

### 4. 実装前に feature ブランチを切る

着手してよくなった後、最初の Edit / Write の前に、`.claude/rules/git.md` の命名規則に従って feature ブランチを作成する (`feature/...`, `fix/...` 等)。`main` 上で直接コミットしない。後追いでブランチを切ると履歴が分岐しづらく、PR 単位の差分も汚れる。

### 5. 実装中の計画更新

- 計画と実態が乖離したら、コードを書く前に直す。設計・範囲・受け入れることが変わるなら計画を直し、「3.」をやり直す。事実や進み具合が変わっただけなら記録だけを直す
- 「メモリに保存」ではなく計画か記録を更新するのが原則 (現在の会話のスコープなので)

## Delegating to planner subagent

調査範囲が広い / 設計案を複数比較したい場合は `planner` subagent に委譲する。planner は Read / Grep / Glob / Bash のみを持ち Write / Edit を持たないため、誤って実装に手を出さない保証がある。planner は「計画」と「調べ」を 1 つの応答で返すので、呼び出した側が `tasks/<id>-todo.md` と `tasks/<id>-notes.md` に分けて書く。

## Anti-patterns

- 計画なしで非自明な変更を始める
- `tasks/<id>-todo.md` に書かず、会話文脈にだけ計画を残す (`/clear` で消える、Plan と Implement の境界が曖昧になり承認の所在も失われる)
- 着手してよくなる前に Edit を実行する
- 計画と実装の乖離を放置する
