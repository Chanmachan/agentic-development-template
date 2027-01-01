---
name: verify
description: Use after implementing and committing, before opening a PR or claiming that something works, and again after review fixes. Runs the changed behavior for real and records the full output as evidence tied to the commit (scripts/verify.sh). Trigger on "動作確認", "証拠", "verify", "PR を出す".
---

# Verify

検査が通っただけでは完了ではない。変更した振る舞いを実際に動かし、期待した結果を見て、その記録を commit に結びつけて残す。

`/verify-guide` は、人間が手元で試すための手順書を作る。こちらは、動かした証拠を残す。

## 手順

1. 変更を commit する。未 commit の変更があると記録できない
2. 計画の「Verification」を、動かせるコマンドか操作に直す
3. 実際に動かして記録する (どちらか、または両方)

   ```bash
   bash scripts/verify.sh <id> run -- <コマンド>
   bash scripts/verify.sh <id> manual "<何を見て、どうだったか>" <スクリーンショットなどのファイル>
   ```

4. 出力を自分で読む。終了コードが 0 でも、期待した値が出ていなければ不合格
5. PR 本文の「動作確認方法」に、commit の sha・コマンド・結果の要点を書く。`tasks/` と `.evidence/` は PR から見えない
6. レビューの指摘を直して commit したら、撮り直す。前の commit の証拠は、新しい commit の証拠にならない

## 何を動かすか

| 変えた所 | 動かし方の例 |
|---|---|
| API・サーバー | 一時的なデータで起動し、`curl -f` などで応答を見る。失敗する入力も 1 つ |
| 画面 | 操作してスクリーンショットを撮り、`manual` で残す |
| コマンド・スクリプト | 本物の引数で動かす。失敗する使い方も 1 つ |
| hook・設定 | 本物のツールから起動し、止まる場合と通る場合を見る |
| skill・指示文 | その指示で本物のエージェントを 1 回動かす |
| DB・取り込み | 一時的な DB で 2 回続けて動かし、結果が重ならないことを見る |

## 決まり

- `run` には、失敗したら終了コードが 0 以外になるコマンドを渡す。長い手順はスクリプトにして渡し、使い回すスクリプトは git に入れる
- `git` と `gh` は直に渡せない。要るときはスクリプトの中で使う
- 時間のかかるコマンドは、ツールの時間切れを延ばすか、背景で動かす。途中で止めると `index.md` に行が残らず、証拠にならない。log だけが残ることがあるが、`index.md` に載る log だけが証拠
- サーバーなどを裏に残すコマンドは、終わるときに自分で止める。残っている間は記録が終わらない
- 記録を手で書かない。FAIL の記録を消さず、直して撮り直す
- 秘密・token・実データ・個人の情報を出力に出さない。伏せ字になるのは `Bearer` の token とメールアドレスの形だけで、添付・計画の写し (`plan.md`)・画面の出力は伏せない
- 証拠があるかは、その commit の**最後の記録**で決まる (タスクの id が違っても同じ)。確かめる事がいくつかあるときは、1 本のスクリプトにまとめて 1 回で撮る。FAIL が出たら、直して全部撮り直す
- 失敗する使い方を確かめるときは、「期待どおり失敗したら 0 を返す」形に包んで渡す。例: `bash -c '! bash scripts/foo.sh --bad'`。直に渡すと FAIL として残る
- 実行中に commit や作業フォルダのファイルが変わると、コマンドが成功しても FAIL になる。生成物と `manual` の添付は、作業フォルダの外か、git が無視する場所に置く
- 結果は終了コードではなく、最後に出る `verify.sh: PASS` / `verify.sh: FAIL` の行で見る。この行が無ければ記録されていない
- CI が検査を省く変更 (`docs/`・`idea/`・`research/` と、最上位の `.md` だけ) には、証拠は要らない
- 確かめられなかった事は、確かめたことにせず PR の「備考」に書く

## レビュー役に渡す

レビュー役は作業フォルダの外を開かないことがあり、`.evidence/` は検索にも出ない。**正確なパスを渡す**: `.evidence/<id>/index.md`、そこに載る log、計画の写し `.evidence/<id>/plan.md`。証拠を別の worktree で撮ったときは、レビュー役を起動する側が、先に `bash scripts/verify.sh <id> pull` を動かす。
