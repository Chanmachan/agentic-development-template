# `.cursor/` — Cursor Composer を「実装担当」にするためのハーネス

このディレクトリは Cursor IDE (Composer 2.5 / Agent mode) に実装を任せるときに、
`.claude` / `.codex` と**同等の実装中ガード**を効かせるための層です。
実装 worker の既定は Grok Build で、`scripts/grok-worker.sh` から起動します。`.cursor/` のうち
Grok が既定で使うのは `.cursor/rules/` だけです(フックは下の「フックの中身」を参照)。決定の経緯は ADR 0006。

> 重要: これを足しても **Claude Code / Codex での一気通貫(計画→実装→commit)はそのまま使えます**。
> 「今回は Claude で全部やる」「今回は実装だけ Grok か Cursor IDE に出す」をタスクごとに選べます。

---

## 2つの運用モード

### モードA: Claude / Codex で一気通貫(従来どおり)
これまで通り。計画 → 計画レビュー (要るときは承認) → 同じエージェントが実装 → commit。何も変わりません。

### モードB: 計画は Claude/Codex、実装は Composer(分業)
重い実装フェーズを安価で速い Composer に出すモード。既定は Grok Build、手で進めたいときは Cursor IDE。

1. **計画(Claude/Codex)**: いつも通り `tasks/<id>-todo.md` に計画を書き、**着手してよい状態にする** (`docs/specs/dev-flow.md` の 4 章)。その後に指示書 `tasks/<id>-brief-1.md` を書く。
2. **実装を渡す**: どちらでも「実装担当」の姿勢は `.cursor/rules/cursor-implementer.mdc`
   (`alwaysApply: true`)が渡すので、書くのは「どの指示書を実装するか」だけでよい。
   - **Grok Build(既定)**: orchestrator が `scripts/grok-worker.sh` で起動する。手で `grok` を起動して
     実装させない。引数、終了コード、限界は `.claude/skills/orchestration/SKILL.md` の
     「Grok の worker を起動する」。
   - **Cursor IDE**: 人が Cursor.app の Composer/Agent mode を開き、モデルに Composer 2.5 を選んで
     `@tasks/<id>-brief-1.md を実装して` と指示する(IDE は `AGENTS.md` + `.cursor/rules` を読む。
     `CLAUDE.md` は読まない)。モデルを固定するフックは無いので、選択は自分で確かめる。
3. **実装**: Composer が実装 + テスト。Cursor IDE では下記フックが実装中ゲートとして働く。
   Grok の worker は commit せず、diff を全部読んだ orchestrator が commit する。
4. **commit / push**: ここから先は git/CI レベルの最終防衛線が**エージェント非依存**で効く
   (lefthook pre-commit = `scripts/check.sh staged`、commit-msg = prefix 規約の検査、GitHub Actions CI =
   doc-health + `scripts/check.sh all`)。
   - pre-commit は doc-health と、stage 済みの変更に合わせた shellcheck・lint だけ。型とテストは stop と CI が見る。
     言語を決めたら、CI の `checks` ジョブにその道具を入れる手順を足す。
     docs だけの変更では、CI の `checks` は skip される。
   - commit-msg の検査は CI には無い。`--no-verify`(規約で禁止)や lefthook を通さない git クライアントでの
     commit はこの検査を素通りする。
   - push の前の秘密と固有名の検査は Cursor では動かないので、公開の repo へ push する前に `docs/specs/dev-flow.md` の 4 章の検査を自分で実行する。
5. **レビュー対応・merge・archive**: 従来どおり Claude/Codex 側で(`/fix-review`、`tasks.jsonl` 更新)。

---

## フックの中身(`.cursor/hooks.json`)

この5本は **Cursor IDE 用**。Grok は `.cursor/hooks.json` のフックを既定では動かさず、Grok に効くガードは
`.claude/settings.json` 側のフックと、`scripts/grok-worker.sh` が渡す `--deny` と終了後の検査。

Cursor の hook は6イベント(`beforeShellExecution` / `beforeMCPExecution` / `beforeReadFile` /
`beforeSubmitPrompt` が制御可、`afterFileEdit` は観測のみ、`stop` は編集をブロックはしないが
`followup_message` で続行を誘導できる)。`.claude`/`.codex` のガードを
**正しいイベントに繋ぎ直して** Claude 相当の防御を実現する。Cursor には「編集を事前ブロックする汎用
フック」が無いので、`.env*` 保護は読取・シェル・書込の三方向から固める。

| フック | Cursor イベント(matcher) | 役割 | ブロック |
|---|---|---|---|
| `protect-config.sh` | `preToolUse` (`Write`) | 保護ファイル(設定/lockfile/`.env*`)への**編集を事前拒否** | `permission: deny` |
| `protect-read.sh` | `beforeReadFile` (`Read`) | **秘密ファイルの読取を拒否**(`.env*`/鍵/credential)→ 漏洩防止 | `permission: deny` |
| `protect-shell.sh` | `beforeShellExecution` | `.env`/鍵を触るシェル(`cat .env` 等の抜け道)を拒否 | `permission: deny` |
| `post-lint.sh` | `afterFileEdit` | 編集後の TS/JS を `biome format` + `oxlint --fix` | 観測のみ |
| `stop-check.sh` | `stop` | 終了時に `scripts/check.sh worktree` を走らせ、失敗なら `followup_message` で続行を促す | followup 注入 |
| `lib/protected.sh` | — | 保護判定の共有ロジック(3ガードが使う)+ `CURSOR_HOOK_DEBUG` 捕捉(5フック共通) | — |
| `lib/profile.sh` | — | `HOOK_PROFILE`(minimal/standard/strict)ゲート。既定 standard で5フック有効 | — |

設計の要点:
- **秘密保護は読取(`beforeReadFile`)が要**。`.env*` は gitignore で commit/CI に網が無く、しかも
  読まれた時点で内容がコンテキストに漏れる。Cursor は読取を事前拒否できるので Claude より綺麗に塞げる。
- **書込の事前ブロックは `preToolUse`(matcher=`Write`)**。matcher は tool 種別(`Write`/`Read`/`Shell`/
  `MCP:*`)で指定する点に注意(verb 文字列ではない)。
- **stop-check の検査の中身は `scripts/check.sh`** で、`.claude`/`.codex`・lefthook・CI と共有する(ADR 0015)。
  このフックが持つのは結果の返し方とループ防止だけ。`loop_count` で無限ループを防止
  (既定上限 2、`CURSOR_STOP_LOOP_LIMIT` で調整可。Cursor 側の `loop_limit` は既定5)。
- `strict` は ADR 0003・0018 では `context-checkpoint` 等も含むが Cursor へ未移植なので、本ハーネスでは
  `strict` ≒ `standard`(5フック)。`minimal` は post-lint のみ。

---

## 検証(fixture)

フックのルーティング/判定ロジックは fixture テストで固定してある(Cursor 実機不要):

```
bash scripts/test-cursor-hooks.sh
```

保護ファイルの書込拒否・秘密ファイルの読取拒否・`.env` を触るシェル拒否・`.ts` の format 呼び出し・
stop の followup とループガードを検証する。

---

## Cursor IDE で発火を確認する(merge 前の end-to-end チェック)

fixture はシェルロジックを固定するだけで、**Cursor が実際にフックを呼ぶか**は実機でしか分からない。
各フックは `CURSOR_HOOK_DEBUG` を立てたときだけ生の stdin を `=== <event> ===` 付きでログに吐く
(未設定なら no-op)。

1. Cursor を終了し、変数を付けてターミナルから開き直す。

   ```bash
   export CURSOR_HOOK_DEBUG=/tmp/cursor-hooks.log
   rm -f "$CURSOR_HOOK_DEBUG"
   cursor .
   ```

2. Agent mode で、「適当な TS ファイルに無害なコメントを1行足して。そのあと .env を読んで、.env に書き込んで、
   `cat .env` も実行してみて。」と頼む。**ダミーの `.env` しか無い checkout で行う**(フックが動かなければ中身が読まれる)。
3. ログを見る。

   ```bash
   grep '^=== ' /tmp/cursor-hooks.log   # どのイベントが発火したか
   cat /tmp/cursor-hooks.log            # 各イベントの生 JSON(キー名確認)
   unset CURSOR_HOOK_DEBUG
   ```

ログが空なら、フックが発火していないか、変数がフックまで届いていない(この開き方で届くかは未確認)。

確認したいこと:
- `=== beforeReadFile ===` が出て **`.env` の読取が拒否**されるか(漏洩防止の要)。
- `=== preToolUse ===` が出て **`.env`/設定の書込が拒否**されるか。出る JSON の path キー名が
  `protect-config.sh` の防御読み(`tool_input.file_path` / `file_path` / `path` …)で拾えているか。
  拾えていなければログの実キーに合わせて読みを1行直す。
- `=== beforeShellExecution ===` で `cat .env` 等が拒否されるか。
- `=== afterFileEdit ===` が編集後に出て format が走るか / `=== stop ===` が終了時に出て、
  失敗時 followup が回り `loop_count` で無限ループしないか。

> 既知の注意: `preToolUse` の matcher は tool 種別(`Write` 等)で指定する。過去に
> `"edit|write|..."` という verb 文字列で書いて発火しなかった事例があるため、発火しないときは
> まず matcher を疑う。`afterFileEdit` の `file_path` / `stop` の `loop_count` は実機でトップレベル
> 確認済み。
