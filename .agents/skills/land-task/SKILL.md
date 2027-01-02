---
name: land-task
description: Use after the user approves merge, or when the merge approver setting is pm and its conditions are met, to perform the mechanical landing of a task — verify CI green, squash-merge the PR, archive the todo to done/, mark tasks.jsonl done, and prune. When the approver is human (the default), merge approval stays a human gate; never run before it.
---

# Land Task（タスク着地）

ユーザーが **merge を承認した後**、または承認者の設定が `pm` で条件がそろったときの定型作業（merge と後片付け、todo の archive、台帳更新）を 1 つにまとめる。
毎回手で叩いていた手順を機械化して、完了処理のミスと手間を減らす。

## 前提（重要）
- **承認者は既定で人間**(`human`)。このときは「ユーザーが merge OK と言った後」にのみ実行し、承認がまだなら実行しない。
- 承認者を `pm`(ユーザが名指しで進行役に決めた AI のセッション。以下 **PM**)に変えるのは、`origin/main` の `.claude/merge-approver.conf`(保護ファイル)。AI は変えない。
- このスキル自身は承認の代わりにならない。
- 動作確認・レビューが終わっていること(`review-cycle` が clean、`verify-guide` の手元確認 OK)。

## 引数
- `<task-id>`(必須) — `tasks/tasks.jsonl` の `id`。todo/done ファイル名と同一。
- `[PR番号]`(任意) — 省略時は tasks.jsonl の当該行の `pr` から解決する。

## 手順

1. **対象タスクを解決** — `bash scripts/sync-tasks.sh get <task-id>` で行を引き、`pr` / `branch` / `todo` を取得。
   PR 番号が引数にあればそれを優先。

2. **マージ可否を確認**（安全弁）
   - まず `gh pr view <pr> --json state,baseRefName,headRefName,headRefOid,mergeStateStatus,mergeable` を取る。`baseRefName` が `main` でなければ **merge せず停止**して報告する。`main` なら `state` で分ける。
   - `MERGED`: 前回の途中からの再開。承認者は読まない。手順 2 の残りと手順 3 の merge 行を飛ばし、手順 3 の MERGED の確認から続ける。
   - `CLOSED`: **merge せず停止**して状況を報告する。
   - `OPEN`: 次をすべて満たすこと。1 つでも満たさなければ **merge せず停止**して報告する。
     - `headRefOid`(以下 **full sha**) が、承認依頼に書かれた sha と同じこと。承認依頼に sha が無ければ、いまの full sha をユーザに示して確認を取る。承認者(下で読む)が `pm` のときは、ここでは比べず、merge の直前に、記録の「承認」に書いた sha と比べる(下の順 3)。
     - `gh pr checks <pr>` で **CI が全 green** であること。
     - `git fetch origin` の後、`git merge-base --is-ancestor origin/main <full sha>` が **rc 0** であること。0 以外(枝が最新の main を含まない、または commit が手元に無い)は **merge も枝の更新もせず**停止して報告する。
   - `OPEN` のとき、`bash scripts/verify.sh status <full sha>` で証拠を確かめる。rc 0 なら出たパスを報告に書く。rc 0 以外なら、merge の前に「この commit の証拠が無い (または判定できない)」とユーザに知らせて、進めるかを聞く。docs だけの PR (`gh pr checks` で `Checks` が skip) では要らない
   - `OPEN` のとき、上の `git fetch origin` の後に承認者を読む。`git cat-file blob origin/main:scripts/lib/merge-approver.sh | bash -s -- <full sha>` を実行し、出力の 1 行目が `pm` と完全に一致したときだけ `pm`。空、失敗、読み手が無い、ほかの答えは全部 `human`。終了コードでは判断しない(読み手が無くても 0 になる)。作業フォルダの版は動かさない。
     - `human`: 人間の承認が要る。上の sha の行のとおりに確かめる。
     - `pm`: 次をすべて満たすときだけ、人間に聞かずに merge してよい。1 つでも欠けるか、分からなければ `human` と同じに扱う。記録は手順 4 のパス(無ければ todo)。
       - 自分が PM で、指名された時のユーザの原文と時刻を、この task の記録の「承認」に書ける。推測で書かない。
       - 自分が、この PR を作ったレーンでも、実装した本人でもない。
       - 記録に `承認の一覧: 当たらない — <理由>` の行がある。`当たる` か、行が無ければ `human`。
       - 上の `verify.sh status` が rc 0。docs だけの PR では要らない。無ければ、その行のとおり人間に聞く。
       - main のチェックアウトで動かしている(PR の枝の worktree では、この手順書そのものが PR の版になる)。
     - `pm` の条件が全部そろったら、次の順で進める。書いてから merge する。
       1. `gh pr view <pr> --json headRefOid` で今の full sha を見る。上で確かめた full sha と違えば **merge せず停止**して報告する。
       2. その full sha で、記録の「承認」に 1 行書く: PR 番号、full sha、読み手の理由、`承認の一覧` の行、指名の原文と時刻。
       3. merge の直前に `headRefOid` を取り直し、記録の「承認」に書いた sha と同じことを見る。違えば **merge せず停止**して報告する。
       4. 同じなら、書いた sha を `<full sha>` にして手順 3 の merge を実行する。

3. **squash merge**（main の履歴慣習に合わせる）
   - 手順 2 で `state` が `MERGED` だった場合は merge 行を飛ばす。それ以外は `gh pr merge <pr> --squash --match-head-commit <full sha>` を実行する。
   - `--delete-branch` は付けない(local 後始末が worktree に及ぶ恐れがある)。
   - `gh pr view <pr> --json state,mergedAt,mergeCommit` で `state=MERGED` を確かめる。確かめるまで先へ進まない。
   - 確かめた後に remote の枝だけを消す。台帳の `branch` ではなく PR の `headRefName` を使う。消す前に `git ls-remote origin refs/heads/<headRefName>` の sha を見る。PR の `headRefOid` と同じなら `git push origin --delete <headRefName>`。空なら削除済みとして進む。違えば (merge 後に同名の枝で作業が始まっている) 消さずに残して報告する。

4. **記録を done/ へ写す**（self-contained に）
   - 記録のパスは、台帳の `todo` の末尾 `-todo.md` を `-notes.md` に替えた物(親の todo を共有する子スライスでは、親の記録になる)。ファイルが無ければ、記録の無いタスクとして todo だけを扱う。
   - `tasks/done/<task-id>.md` が既に在れば上書きせず開き、足りない分だけ足す。
   - 無ければ、**完了サマリ**(MERGED 日付 / PR / merge commit / 概要 / 主要コミット / 検証結果 / 証拠のパス (`tasks/evidence/<task-id>/`) / 承認の原文。記録の「着地で残す物」が空ならここで埋める)と、計画 (todo) と記録の**全文**を書く。節を選んで落とさない。
   - 指示書は写さない。指示書にしか無い決めごとがあれば、完了サマリに書く。
   - todo を別の task と共有しているとき(子スライスが親の todo を指す場合)は、完了サマリと、計画と記録の中の**該当スライスの節だけ**を写す。ただし同じ `todo` を指す未完の行がほかに無ければ(この task が最後)、どの `tasks/done/` にもまだ無い節も全部写す。
   - done を開き直し、計画と記録の見出し(`grep -n '^#'`)を 1 つずつ突き合わせて、写すはずの節が全部在ることを確かめる。確かめるまで手順 5 に進まない。

5. **台帳(tasks.jsonl)を done に更新し、元の計画・記録・指示書を消す**
   - `bash scripts/sync-tasks.sh upsert <task-id> status=done branch=null done=tasks/done/<task-id>.md updated=<今日の日付> note="MERGED <日付> PR#<pr> squash (<merge commit 短縮>)"`
   - `updated` は今日の日付(`YYYY-MM-DD`)。
   - 台帳の中に、同じ `todo` を指す `status` が done でない別の行があれば、その todo と記録(手順 4 のパス)を残す。無ければ消す対象にする。
   - この task の指示書は、`tasks/` の直下で名前が `^<task-id>-brief-[0-9]+\.md$` に一致する物だけを消す対象にする(別の id の todo を巻き込まない)。
   - 消す前に、対象のファイル名を `grep -rnF '<ファイル名>' tasks/ --exclude-dir=done --exclude-dir=evidence` で探す。台帳の自分の行と、消す対象どうしの参照は無視する。`tasks/backlog.md` と `tasks/reference/` からの参照は `tasks/done/<task-id>.md` に書き換える。
   - 未完のタスクのファイルや行から参照されている物は、消さずに残し、パスを台帳の `note` に足して報告する。
   - `tasks/` は git 管理外で、消すと戻せない。迷ったら残して報告する。
   - 最後に `bash scripts/sync-tasks.sh upsert <task-id> todo=null`。先に `todo=null` にすると途中で止まったとき消す対象が分からなくなる。

6. **ローカル同期**
   - `git fetch --prune origin` で削除済み remote ブランチを掃除し、`origin/main` を最新化。

7. **報告** — merge commit / done パス / 台帳更新内容に加え、消したパスと、残したパス・理由を 1 つにまとめて返す。`pm` で merge したときは、承認者が `pm` だったことと、記録に書いた行も、ユーザに事後報告する。

## 原則
- **`human` では人間の承認、`pm` では手順 2 の条件がそろわなければ merge しない**。迷ったら人間。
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
- `handoff` — 着地後、再開メモを書いて区切る → clear
