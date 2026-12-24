# ADR 0013: 実案件で育ったハーネス改善の 3 回目の逆流

- Status: Accepted
- Date: 2026-12-24
- Last-validated: 2026-12-24

## Context

ADR 0011 (2026-10-19) の後も、派生先の実プロジェクト 2 件でハーネスが育ち続けた。突き合わせると、差は 2 種類あった。

- **テンプレートに残っていた不具合**: hook を相対パスで起動していたので、サブフォルダに `cd` した後はガードが起動せず素通りする。`suggest-compact` が使用量を多く数えることがある。`sync-local-docs.sh` が追跡中のファイルを上書きする
- **長いセッションと複数セッションの運用で効いた工夫**: 計画・記録・指示書を分ける、生きているセッションの文脈使用量を見る、PM セッションの立ち上げに要る状況を 1 回で出す

番号 0012 は、並行して進めている 2026-11 のツール更新の記録に予約してあり、本 ADR が先に入る。

## Decision

**ADR 0010 / 0011 の方針 (汎用と判断できる物だけを、具体名を落として取り込む) を続ける。** 同じ不具合がテンプレートにもあれば、派生先の直しを写すのではなく、テンプレートで再現してから直す。

取り込んだもの:

- **hook の起動パスとガードの失敗時の動き**: Claude / Codex の配線を絶対パスにし、Claude の `protect-config` と `git-guard` に `onFailure: "block"` を付けた。`stop-check` は cwd の属する repo / worktree の最上位で判定する。詳細は ADR 0005 / 0009 の追記
- **`suggest-compact` の閾値と数え方**: 2 段の既定を 70 万 / 85 万から 20 万 / 28 万トークンに下げ、`usage.iterations` があれば最後の message だけを数える。詳細は ADR 0003
- **`sync-local-docs.sh`**: 同期先の git index に無いファイルだけを 1 件ずつ写す。大文字小文字だけが違う綴り・`..`・submodule の下は写さずに知らせる。コピーの失敗は残りを続けてから非 0 で終え、git index を読めないときはその場で止まる
- **`tasks.md` の常時ロード**: 本文を細くして `paths` を外した。詳細は ADR 0009 の追記
- **`/land-task` の安全化**: 承認された head の sha だけを merge し、記録を写して開き直してから元を消す。途中で止まってもやり直せる
- **計画の 3 分割**: 計画 (`-todo.md`、承認する人向け) / 記録 (`-notes.md`、再開する人向け) / 指示書 (`-brief-<n>.md`、worker 向け)。1 つのファイルに全部を書くと、承認する人が読む量も、再開のたびに読み込む量も増え続ける
- **`scripts/ctx-now.mjs` と `scripts/pm-boot.sh`**: 読むだけで常に rc 0。「無い」「0 件」「読めない」を別の文で出し、読めないことを正常に見せない
- **文脈の節約・承認の範囲・`/clear` 後の再開手順の文書化**: 承認は次の操作へ持ち越さない。PR テンプレートの見出しは `git.md` に揃えた

既定にせず手順だけを書いたもの:

- **文脈を減らす設定** (`disableWorkflows` / `skillOverrides` / `ReportFindings` の deny) — `repo-audit` skill が動かなくなる等の副作用があり、隠してよい skill も人によって違う。`docs/adopt-existing-project.md` に効果と止まる物を書いた

取り込まなかったものと理由:

- **文脈の残量に応じて commit を促す hook** — 派生先でも配線した直後で、効果が未確認。文面も PM 運用に固有
- **セッションの状態をワークスペース名へ写す hook** — 派生先でも未実装で、個人のツールの形に依存する
- **`git-guard` の守りの追加** — 派生先では、直しの commit の多くが新しい退行を入れた。今の守りの範囲を保つ
- **PR の CI を減らし、手元のゲートに寄せる変更** — ADR 0007 の CI backstop と逆になる
- **`.codex` / `.agents` を保守しない判断** — ADR 0005 / 0011 のとおり維持する
- **plan review を任意にする変更** — ADR 0011 で定常工程と決めており、覆す材料が無い
- **checkout ごとの DB・deploy・依存監査、課題管理ツールとの連携** — 基盤か個人の環境に固有

**保護ファイルの扱い**は ADR 0011 と同じ (worker は案を別パスに書き、orchestrator が diff を確かめ、ユーザの承認を得て反映する)。保護の仕組みは変えていない。

## Consequences

### Positive

- サブフォルダで作業していても、Claude のガードと Stop の検査が効く。ガードの起動や実行に失敗したときも、素通りせず止まる (Claude Code v2.1.295 以降。`jq` が無い環境では今も素通りする)。manifest が最上位に無い repo では、Stop の検査は何も調べずに通る
- 常に載る文書とタスクごとに読む文書の役割が分かれ、再開のときに読む量を絞れる
- 着地の手順は、承認されていない commit の merge と、git 管理外の記録の消失を防ぐ手順になった

### Negative / Tradeoffs

- `onFailure: "block"` により、ガードの内部エラーでも対象のツールが止まる。復旧の手順は README に書いた。このキーを知らない古い Claude Code での動きは未確認
- ADR 0011 が Out of scope に残した「`git-guard` の fail-open 契約の徹底」は採らず、Claude では内部エラーを止める側にした。`onFailure` を付けていない Codex の配線では、この点は変わらない
- `ctx-now.mjs` は Claude Code の文書化されていない内部ファイルに依存する。形が変われば「読めない」と出る。段の計算は `suggest-compact.mjs` の写しで、ずれはテストで検出する
- 環境変数を設定していない利用者は、`suggest-compact` の通知が早まる (`SUGGEST_COMPACT_WINDOW=1000000` で元の 70 万 / 85 万に戻る)。`SUGGEST_COMPACT_THRESHOLD` だけを設定している利用者は、2 段目の位置が変わる
- タスクごとのファイルが増える。3 分割のひな形と、分けた記録を着地させる手順は、まだ実際のタスクで通していない

### Out of scope (handle in a future ADR)

- Codex の `protect-config` が `apply_patch` の編集を止められない件 (パスが `file_path` に入らず、hook が読めない)。Codex の新しい配線は、サブフォルダから command を実行するテストまでで、実機では未確認
- 逆流の自動化。今回も手動の突き合わせと仕分けだった

## References

- ADR 0003: hook の profile と `suggest-compact` の閾値
- ADR 0005: Codex 互換 (起動パスと `/hooks` の信頼の追記)
- ADR 0007: CI backstop
- ADR 0009: Claude Code の機能の採用 (`tasks.md` の常時ロードと hook の起動パスの追記)
- ADR 0010 / ADR 0011: 1 回目と 2 回目の逆流
- `README.md` (hook の起動と復旧、Worktree setup) / `.claude/commands/land-task.md` / `docs/adopt-existing-project.md` / `scripts/ctx-now.mjs` / `scripts/pm-boot.sh`
