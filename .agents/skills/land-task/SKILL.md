---
name: land-task
description: Use after the user approves merge, to perform the mechanical landing of a task — verify CI green, squash-merge the PR, archive the todo to done/, mark tasks.jsonl done, and prune. Merge approval stays a human gate; never run before it.
---

# Land Task（タスク着地）

ユーザーが **merge を承認した後**の定型作業（merge と後片付け、todo の archive、台帳更新）を 1 つにまとめる。
毎回手で叩いていた手順を機械化して、完了処理のミスと手間を減らす。

## 前提（重要）
- **merge 承認は人間ゲート**。このスキルは「ユーザーが merge OK と言った後」にのみ実行する。
  スキル自身が承認の代わりにはならない。承認がまだなら実行しない。
- 動作確認・レビューが終わっていること(`review-cycle` が clean、`verify-guide` の手元確認 OK)。

## 引数
- `<task-id>`(必須) — `tasks/tasks.jsonl` の `id`。todo/done ファイル名と同一。
- `[PR番号]`(任意) — 省略時は tasks.jsonl の当該行の `pr` から解決する。

## 手順

1. **対象タスクを解決** — `bash scripts/sync-tasks.sh get <task-id>` で行を引き、`pr` / `branch` / `todo` を取得。
   PR 番号が引数にあればそれを優先。

2. **マージ可否を確認**（安全弁）
   - まず `gh pr view <pr> --json headRefOid --jq .headRefOid` で head の **full sha** を固定する。
   - 承認依頼に sha が書かれていて、それと違うなら **merge せず停止**して報告する(承認後に commit が積まれている)。
   - `gh pr view <pr> --json state,mergeStateStatus,mergeable` と `gh pr checks <pr>` で
     **CI が全 green** かつ未マージであることを確認。
   - green でない / すでに closed 等なら **merge せず停止**して状況を報告する。
   - `git fetch origin` の後、`git merge-base --is-ancestor origin/main <full sha>` が **rc 0** であること。
     rc 1 は枝が最新の main を含まない。**merge も枝の更新もせず**停止して報告する。

3. **squash merge**（main の履歴慣習に合わせる）
   - `gh pr merge <pr> --squash --match-head-commit <full sha>`
   - `--delete-branch` は付けない(local 後始末が worktree に及ぶ恐れがある)。
   - `gh pr view <pr> --json state,mergedAt,mergeCommit` で `state=MERGED` を確かめる。確かめるまで先へ進まない。
   - 確かめた後に remote の枝だけを消す: `git push origin --delete <branch>`。既に無いというエラーは無視してよい。

4. **記録を done/ へ写す**（self-contained に）
   - `tasks/done/<task-id>.md` に、**完了サマリ**(MERGED 日付 / PR / merge commit / 概要 / 主要コミット / 検証結果)と todo の内容を書く。
   - todo を別の task と共有しているとき(子スライスが親の todo を指す場合)は、完了サマリと、todo の中の**該当スライスの節だけ**を写す。
   - done を開き直し、完了サマリと写した節が在ることを確かめる。確かめるまで手順 5 に進まない。

5. **台帳(tasks.jsonl)を done に更新し、元の todo を消す**
   - `bash scripts/sync-tasks.sh upsert <task-id> status=done branch=null todo=null done=tasks/done/<task-id>.md updated=<今日の日付> note="MERGED <日付> PR#<pr> squash (<merge commit 短縮>)"`
   - `updated` は今日の日付(`YYYY-MM-DD`)。
   - 台帳の中に、同じ `todo` を指す `status` が done でない別の行があれば、todo は消さない。無ければ消す。
   - `tasks/` は git 管理外で、消すと戻せない。迷ったら残して報告する。

6. **ローカル同期**
   - `git fetch --prune origin` で削除済み remote ブランチを掃除し、`origin/main` を最新化。

7. **報告** — merge commit / done パス / 台帳更新内容に加え、消したパスと、残したパス・理由を 1 つにまとめて返す。

## 原則
- **merge 承認が無ければ走らせない**(人間ゲートを飛ばさない)。
- **CI green を確認してから merge**(UNSTABLE のまま merge しない)。
- コマンドの出力ではなく `state=MERGED` を真実とする。
- `git commit`/merge 出力を `tail`/`head` パイプに通さない(SIGPIPE 無言失敗に注意)。
- archive 後の `tasks/done/<id>.md` は **single-sourced な main checkout** の `tasks/` に書かれる(worktree は symlink)。

## 使い方
```
land-task payments-checkout-flow        # tasks.jsonl から PR を解決して着地
land-task payments-checkout-flow 110    # PR 番号を明示
```

## 関連
- `review-cycle` — 着地の前にレビューを clean まで収束させる
- `verify-guide` — 着地の前に手元動作確認の runbook を出す
- `handoff` — 着地後、次タスクへの引き継ぎプロンプトを生成 → clear
