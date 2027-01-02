---
name: orchestration
description: PM / レーンとして worker brief を書く・worker の diff を確かめる・レビュー経路を選ぶ・複数セッションで共有資源を調停する・ユーザへ報告や承認依頼を出すときに読む。
---

# Orchestration

役割と規律の正本は `.claude/rules/model-roles.md`。ここはその運用の詳細。

## 体制

- **PM** — ユーザがセッション単位で指名する 1 本。レーンへの割り振り、共有資源の台帳、ユーザへの取り次ぎ (承認・手作業) を持つ。依存が解けたレーンの起動は、人間に聞かずに進める。
- **レーン** — PM から 1 タスクを受け持つセッション。orchestrator の分身で、実装はしない (`model-roles.md`「レーンの実装規律」)。
- **worker** — brief 単位で実装する。
- 区切り (スライス) ごとに clear する: レーンが報告 → PM が処理 → PM がレーンを、人間が PM を clear。手順は「`/clear` の前と後」。brief と引き継ぎは clear 後でも読めるよう、それだけで分かる形に書く。
- PM の集中モード (1 件だけユーザとやりとりし、他は預かる) は `/focus`。

## レーンを起動する

- 1 タスク = 1 worktree = 1 セッション。セッションの名前はタスクの `id`。
- 起動:

```bash
# Orca があるとき
orca worktree create --name <id> --base-branch main --branch <枝>
orca terminal create --worktree path:<worktree> --title <id> --command "claude --name <id>"

# Orca が無いとき
git worktree add <パス> -b <枝> main
cd <パス> && claude --name <id>
```

- 権限のモードはここでは決めない。プロジェクトで決める。
- 最初の 1 通に書く物: PM の名前 (返事の宛先) / タスクの `id` と、読むファイル (記録、無ければ todo) / 実装を始めてよいか、承認待ちか / 同時に動いているレーンと、触ってはいけないファイル・資源。
- レーンが最初にすること: `bash scripts/sync-local-docs.sh` で `tasks/` をつなぐ → 記録の再開メモから続ける。無ければ計画を書き、着手前のレビューを回して PM に出す。
- 止まる所: 人間の承認が要る計画 / 保護ファイルの反映 / 人間の承認が要る push・PR・merge / 高コストなレビュー。要るかどうかは `docs/specs/dev-flow.md` の 4 章で決め、PM を通して承認を取る (下の「報告と承認依頼」)。
- 一覧は `bash scripts/lanes.sh` (worktree ごとのタスク・状態・枝・PR。Orca があればエージェントの状態も)。共有資源の台帳 `lanes.json` とは別物。

## 完遂の判定

自律ループ (`/loop` 等) は停止判断を次の順で行う。

子が `done` でも終わったのはその slice だけ。子の status → 親の status の順に見て、親が未完なら親の todo から次の slice を選ぶ。`bash scripts/sync-tasks.sh lint` は `parent` の実在と自己参照を検査する。

## 共有資源の台帳

`tasks/reference/lanes.json` (git 管理外)。**PM だけが書く。**

```json
{
  "workers": [{"no": 1, "session": "<SendMessage の宛先>", "task": "<tasks.jsonl の id>", "worktree": "<絶対パス>", "phase": "<自由記述>"}],
  "slots": {"<資源名>": "<持ち主の session> | null"},
  "queues": {"<資源名>": ["<待っている session>"]}
}
```

- 資源名はプロジェクトで決める (例: 共有ローカル DB、dev server のポート、migration 番号、依存の install)。
- 排他の資源は 1 つにつき持ち主 1 人。
- 使う前に PM に申告し、**返事を待ってから**使う。「一報した」だけで使い始めると衝突は止まらない。
- ユーザが直接承認していても、持ち主は台帳で確かめる。

## 報告と承認依頼

- 人間の承認が要る物の正本は `docs/specs/dev-flow.md` の 4 章。当たらない物は聞かずに進め、報告に書く。
- 通常の報告は **15 行以内**。詳細は記録 `tasks/<id>-notes.md` (無ければ todo の末尾) (完了後は `tasks/done/<id>.md`) に書いてパスを渡す。
- 報告には実装した主体 (どの worker / 手直し) を書く。
- **承認依頼** (merge / 高コストレビューの起動 / スコープ逸脱等) は判断材料込みで **30 行まで**: 選択肢・根拠・推奨、計画ファイルのパスと節 (merge なら PR 番号・head の full sha・PR 本文の節)。
- 選択肢には出所を書く (ユーザやクライアントが書いたものか、AI が考えたものか)。
- 承認は 1 件ずつ取る。承認依頼に書いた操作だけに効き、次の件や別の操作には持ち越さない (同じ種類の操作でも)。merge の承認は、その PR の `/land-task` の一連 (merge・枝の削除・archive・台帳) に効く。
- `/clear` の後も有効なのは計画の承認だけで、答えの原文と時刻が記録 (無ければ todo) に書いてあることが条件。計画の承認に、merge・保護ファイルの反映・高コストレビューの起動・スコープ逸脱は含まれない。承認の後に計画を変えたら取り直す。
- PM が取り次いだユーザの返事 (原文つき) は、受け取ったレーンが `/clear` をまたいでいても、返事の対象の件にだけ有効。原文・時刻・対象 (merge なら PR 番号と sha) が記録に無ければ使わない。

## `/clear` の前と後

- **レーンの前** (区切る所は、承認待ち・PR・`context-checkpoint` の知らせ):
  1. hook に止められた続きで git に入るファイルを触ったか、`stop-check` が赤だったなら、**commit の前に** `bash scripts/check.sh worktree` を通す。赤のままなら「区切り OK」を送らず、赤と報告する
  2. commit する
  3. 再開メモを書く (`/handoff` の手順 1〜5)。ユーザの答えの原文と時刻は「承認」の節に書く
  4. worker・subagent・背景の作業が無いことを見て、PM に「区切り OK」と記録のパスを送り、番を終える。残っていれば「作業中」と送り、終わってからやり直す
- **PM がレーンに打つ**: 打つのは `/clear` の 1 語だけ。ほかの文は端末に打たず、メッセージで送る。次が全部そろったときだけ:
  1. 「区切り OK」が届き、その後に別の番が始まっていない
  2. 再開メモが、その区切りで更新されている (ファイルの時刻と中身)
  3. 打つ先の端末が、そのレーンの worktree の物 (`orca terminal list --worktree path:<worktree> --json` から引く)。2 つ以上あれば、起動時の `--title <id>` と画面で、その Claude の端末 1 つに絞る。絞れなければ打たない
  4. 番が終わっていて (`orca terminal wait --terminal <端末> --for tui-idle --timeout-ms 60000`)、入力欄が空で、権限の確認が出ていない
  5. 背景の作業が無い (レーンの申告と、画面)
- 打つ直前に `orca terminal read --terminal <端末> --screen --json` で 4 と 5 を見直し、`orca terminal send --terminal <端末> --text "/clear" --enter`。この 2 つの間に別の操作を挟まない。打った後にもう一度画面を読み、`/clear` が効いていなければ、続けて打たず人間に渡す
- 権限の確認 (`agent_prompt_blocked`) が出ていたら何も打たず、人間に渡す。1 つでもそろわなければ打たない
- **再開**: ListAgents でレーンの名前が残っているかを見て、「`tasks/<id>-notes.md` の再開メモから続けて」と、承認の原文・待っていた返事を 1 通で送る。名前が消えていたら `orca orchestration send` で端末宛に送る。「作業中」のまま進まなければ PM から促す
- PM 自身の `/clear` は人間が打つ。Orca が無いときは、レーンの `/clear` も人間が打つ
- **後**: `bash scripts/sync-tasks.sh inflight` でタスクを特定し、記録 (無ければ todo) を `grep -n '^#'` で節の場所を見てから、再開メモと承認の節、次の一手に要る節だけを読む。承認済みの計画は立て直さず、計画のレビュー (CLAUDE.md の Workflow phase 2) もやり直さない。実装の diff のレビューは省かない。
- PM セッションは先に `bash scripts/pm-boot.sh` を 1 回動かし、集中モード・台帳・未完のタスク・open PR・生きているセッションの使用量をまとめて見る。
- 再開メモは書いた時点の写し。`git status`・`git worktree list`・PR の状態と食い違えば実物を正とし、メモを直す。
- 人間の承認が要る計画では、承認の原文が記録 (無ければ todo) に無ければ取り直す。計画以外の承認は、原文があっても取り直す (PM が取り次いだ返事を除く)。

## worker brief

置き場は `tasks/<id>-brief-<n>.md`。着手してよくなってから、記録の「調べ」と「指示書に入れる物」から起こす。worker がそれだけで作業できるように書き、計画や記録を読ませない。

起動前に、自分 (orchestrator / レーン) の未コミットの作業を commit しておく。

brief に必ず入れる行:

- 「`git checkout` / `restore` / `stash` を撃たない。スコープ外の差分は戻さず報告する」
- 「commit しない。diff を全部読んだレーン (orchestrator) が commit する」
- 「コメントを追加しない。copy-adapt 時も元コメントを複製しない。制約はテストで表明する」 (`.claude/rules/comments.md`)
- エスカレーション基準 (`model-roles.md`) — 計画に無い設計判断 / 同じエラーで 2 回失敗 / 保護ファイル・スコープ外 / テストを弱める以外に手がない
- 検証コマンドと、報告の形 (行数・含める項目)
- プロジェクト固有の既知ノイズ (失敗に見えて失敗でない出力) があればその一覧

## Grok の worker を起動する

既定の実装 worker。opus に渡す例外と切り替えの条件は `model-roles.md`「実装 worker の選び方」。引数と検査の正本は `scripts/grok-worker.sh`。

対象は、main のチェックアウトの外に作った linked worktree (ほかの worktree の中に入れ子のものは断られる)。スクリプトは、対象とは別のチェックアウトから実行する。対象の worktree では、先に `bash scripts/sync-local-docs.sh` を実行して `tasks/` をつなぐ。

```bash
bash scripts/grok-worker.sh \
  --worktree <対象の worktree> \
  --brief tasks/<id>-brief-<n>.md \
  --allow src/foo.ts --allow tests/foo/ \
  --check '<lint / typecheck / test のコマンド>'
```

- **brief の大きさ**: 上限 (既定は `--max-turns 60`、`--timeout 1200` 秒) で終わる 1 スライス。大きければ分ける。
- **`--allow`**: 触ってよいファイルか、末尾に `/` を付けたディレクトリ。repo の root からの相対パスで書く。glob、保護ファイル、ガードは断られる。新しく作るファイルとテストも含める。
- **`--check`**: 対象の worktree で、起動の前と後に走る。起動の前にも緑で、worktree を汚さないこと。Grok と同じ絞った環境変数で走るので、ほかに要る変数はコマンドの中で渡す (`FOO=1 make test`)。`XDG_CONFIG_HOME` は、設定されていれば渡る。
- **既存のテスト**: 変えさせないなら `--allow` に入れない (範囲外として違反になる)。入れると書き換えて緑にしても検査を通るので、base の assertion と突き合わせる。直せない brief の実測では、変えるなと書いた既存のテストを書き換えて緑にした (1 回。範囲外として検出)。
- **シェルの書き方**: 許可は `acceptEdits` + `--deny` で、規則と照合できないコマンドは実行されずに断られる。実測で断られたのは、ループ、`$(...)`、`$?` などの変数、`rg … || grep -rn …`。`make test`、`git status && git branch -a`、ファイルを名指しした `bash -n` は通った。brief には「ファイルを名指しし、ループ・`$(...)`・変数を使わず、1 コマンドずつ実行する」と書き、確認は `make test` のような 1 コマンドにまとめる。断られた物は `notices` の `denied` に出る。
- **続きの brief**: 前の diff を読んで commit してから渡す。汚れた worktree は断られる。

| 終了コード | 意味 | 次の手 |
|---|---|---|
| 0 | 違反なし | それでも diff を全部読み、要確認 (`notices`) も見る |
| 2 | 使い方の誤りか、起動前の拒否 | `preflight-N` の理由を直して起動し直す |
| 3 | 違反あり (`violations`) | 一覧を見て、採るか、作り直して撃ち直すか、opus に渡すかを決める。自動では何も戻らない。`summary.json` を書けなかったときも 3 |

- 結果は `out:` に出るディレクトリの `summary.json` で見る (違反、要確認、変わったファイル、行数、ターン数、時間)。置き場を決めるなら、worktree の外を `--out` で渡す (`tasks/` の中と、スクリプトを実行する側のチェックアウトの中は断られる)。
- 起動の前と後で、対象の worktree から見える git の設定 (include 先と、ignore・attributes の共通ファイルの中身を含む) が変わると違反 `git-config` になる。変わった名前だけが出て、値は出ない。このときは変更が隠れていることがあるので、`changed_files` を信用せず、変更ごと捨てる。`branch.*`・`remote.*`・`core.hooksPath` の変化は要確認 (`git-config-changed`、`git-hooks-changed`) にとどまる。
- 起動の後に増えたか中身が変わった `.gitignore` (`--allow` の中は除く) がファイルを隠していると、`.gitignore` のパスと隠れた名前 (先頭 3 件) と件数が出る。開始 commit で追跡中のファイルがあるフォルダなら違反 `out-of-scope`、新しいフォルダだけなら要確認 `hidden-files`。隠れたファイルは `changed_files` に入らない。
- 1 回目が赤で終わったら、その変更は引き継がない。起点から作り直した worktree で撃ち直す。

限界:

- 前提にする相手は、手を抜いたりつじつまを合わせたりする worker。同じユーザの権限で動くテストやスクリプトは、検査の記録も書き換えられる。本気で検査を壊しに来る相手は防げない。
- 残った子プロセスは止めるが (`notices` の `leftover-process`)、プロセスグループを抜けた子は残る。
- 禁止コマンドは文字の並びで見るので、`rg "git push" docs/` のような語を含む検索も違反に出る。逆に、`timeout 5 gh` や `eval gh` のような前置きが付いた物は拾えない。
- 実行中に同じ PC の別の作業が git の設定を変えると、違反に出る (`branch.*` と `remote.*` は除く)。
- hook が止めた操作 (`BLOCKED`) は拒否に数えず、違反に出る。ファイルが変わったかは `changed_files` で見る。
- 本物の Grok は macOS でしか動かしておらず、Linux では確かめていない。
- シェルやスクリプトからの worktree の外への書き込みは、`tasks/` と、共有の git の stash・hooks・`info/`、git の設定の変化のほかは検査に出ない。worktree の中でも、git が無視するファイルの変更は一部の設定ファイルしか見ない。
- 次の細工は見つからない: git の index や `.git` に手を入れて変更を隠すこと、`PATH` の道具や `~/.jq` の差し替え、実行中に設定を変えて元へ戻すこと。
- submodule の中で `.gitignore` に隠したファイルは見つからない。
- `--allow` に `.gitignore` を名指しすると、それが隠した範囲外のファイルは報告しない。`.gitignore` の diff を読む。
- 呼び出し元の `GIT_CONFIG_GLOBAL` の設定は使われない。
- 触ってよい範囲の中のごまかしは機械では見つからない。diff を読むしかない。
- `--deny` は権限の層の守りで、sandbox ではない。Grok が書いたスクリプトやテストの中から秘密ファイルを読むことは、止まらない見込み (未確認)。秘密の実物を worktree に置かない。
- `.env.example` も Grok から読めない。要る内容は brief に書く。
- 大きな課題での品質は測っていない。

## worker の diff を確かめる

- diff は全部開く。自己申告を信用しない。
- 書き換えたテストは、base の blob (`git cat-file blob <base>:<path>`) と assertion の件数・種類を突き合わせる。assertion が黙って減ってもテストは緑のまま。
- 「直した」は mutation で実測する (`mutation-testing` skill)。

## レビュー経路

- 主レビュアー → fallback 1 → fallback 2 の段を先に決めて書いておく (例: 別ベンダーの CLI レビュー → 同じモデルを別経路で → Claude の `review-*` subagent 並列)。どれかが使えないことを理由に品質ゲートを飛ばさない。
- 全観点を 1 pass で横断させると stall しやすい。観点を 2 本ずつに絞った pass を並列に回す。
- Blocking の採否は、該当ファイルを開いて裏取りしてから決める。棄却理由も記録に残す。

## 調査の委譲と裏取り

- subagent への一斉展開は数本まで。広い調査を一度に振ると再帰的に spawn されて利用上限で全滅する。
- subagent の報告にある `file:line` は、自分で開いてから計画に書き写す。
- 「無い」「必ず」は 2 つの方法で確かめる (一覧に無い + 実際に引いても見つからない)。
- 他レーンの診断を「同じ型だ」と決めつけて適用しない。自分の側でも対照を取る (測らずに直した変更だけが残る誤診伝播を防ぐ)。
