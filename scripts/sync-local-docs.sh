#!/usr/bin/env bash
# 新しい worktree の初期セットアップ:
#   (1) tasks/ を分岐元（main チェックアウト）への symlink にする、
#   (2) (任意) git-ignore 済みのローカル限定 docs を分岐元からコピー同期する。
#
# 背景: `tasks/` は git 管理外（.gitignore の "Task tracking" 参照）なので、
# `git worktree add` で新しい worktree を切っても付いてこない。tasks/ は分岐元 1 本を
# 正とし（todo / tasks.jsonl / done を全 worktree で共有し、どの worktree の作業も
# 1 か所で把握できる）、symlink なので相対パス tasks/... がそのまま分岐元を指す。
#
# プロジェクトによっては spec / 事業系 docs なども .gitignore してローカル限定にする
# 場合がある。その場合は下の PATHS 配列に列挙すると、worktree へコピー同期される。
# テンプレート初期状態では tasks/ 以外に git-ignore された docs は無いため PATHS は空。
#
# 使い方:
#   bash scripts/sync-local-docs.sh            # 同期実行
#   bash scripts/sync-local-docs.sh --dry-run  # 何をするか表示のみ
#
# 注意:
#   - tasks/ はコピーせず分岐元への symlink を張る（分岐元 1 本が canonical）。
#   - docs は分岐元が canonical。worktree の未追跡の同名ファイルは上書きし、追跡中のファイルは写さない。
#   - 追加・上書きのみ（mirror ではない）。分岐元で削除されたファイルは worktree 側に残る。
#   - 同期後、ignore されていないファイルが無いか git status で安全確認する（末尾の警告）。

set -euo pipefail

DRY_RUN=0
[ "${1:-}" = "--dry-run" ] && DRY_RUN=1

# 現在の worktree のルート
DST="$(git rev-parse --show-toplevel)"

# 分岐元（main チェックアウト）= 共有 .git ディレクトリの親
COMMON_DIR="$(git rev-parse --git-common-dir)"
case "$COMMON_DIR" in
  /*) ;;                          # 既に絶対パス
  *) COMMON_DIR="$DST/$COMMON_DIR" ;;
esac
SRC="$(cd "$COMMON_DIR/.." && pwd)"

if [ "$SRC" = "$DST" ]; then
  echo "ここは分岐元（main チェックアウト）です。同期は不要なので終了します。"
  exit 0
fi

echo "分岐元: $SRC"
echo "同期先: $DST"
echo ""

# コピー同期対象（git-ignore 済みのローカル限定 docs / scratch）。
# 末尾にスラッシュなし。ファイル・ディレクトリどちらも可。
# このリポを使うプロジェクトで spec / 事業系 docs などを .gitignore した場合に列挙する。
# 例:
#   "docs/spec.local.md"
#   "docs/private"
#   "idea"
#   "research"
PATHS=(
)

# 件数は「同期対象として選ばれた数」(dry-run では実コピーしないが選択数を表示)。
matched=0
failed=0
SYNC_TMP=""
trap '[ -z "$SYNC_TMP" ] || rm -rf "$SYNC_TMP"' EXIT

tracked_in_dst() {
  git --literal-pathspecs -C "$DST" ls-files -z -- "$1" | tr -dc '\0' | wc -c | tr -d ' '
}

tracked_in_dst_fs() {
  git -C "$DST" ls-files -z -- ":($MATCH_MAGIC)$1" >"$SYNC_TMP/icase" || return 1
  tr -dc '\0' <"$SYNC_TMP/icase" | wc -c | tr -d ' '
}

dst_parent_is_submodule() {
  local p="$1" rest="$p" parent="" plen entry mode path
  while [ "$rest" != "${rest#*/}" ]; do
    parent="$parent${rest%%/*}"
    plen=${#parent}
    if ! git -C "$DST" ls-files -s -z -- ":($MATCH_MAGIC)$parent" >"$SYNC_TMP/submods"; then
      return 2
    fi
    while IFS= read -r -d '' entry; do
      mode="${entry%% *}"
      path="${entry#*$'\t'}"
      if [ "$mode" = "160000" ] && [ "${#path}" -eq "$plen" ]; then
        return 0
      fi
    done <"$SYNC_TMP/submods"
    rest="${rest#*/}"
    parent="$parent/"
  done
  return 1
}

copy_file() {
  local item="$1" rel="$2" rest="$2" parent="" target=""
  while [ "$rest" != "${rest#*/}" ]; do
    parent="$parent${rest%%/*}"
    rest="${rest#*/}"
    if [ -L "$DST/$parent" ] || { [ -e "$DST/$parent" ] && [ ! -d "$DST/$parent" ]; }; then
      echo "    $rel は写しません (同期先の $parent がフォルダではありません)"
      return 0
    fi
    parent="$parent/"
  done
  if [ -d "$DST/$rel" ] && [ ! -L "$DST/$rel" ]; then
    echo "    $rel は写しません (同期先ではフォルダです)"
    return 0
  fi
  [ -z "$parent" ] || [ -d "$DST/$parent" ] || mkdir -p "$DST/$parent" || return 1
  if [ -L "$SRC/$rel" ] && [ "$rel" != "$item" ]; then
    target="$(readlink "$SRC/$rel")" || return 1
    ln -sfn "$target" "$DST/$rel" || return 1
  else
    if [ -L "$DST/$rel" ]; then
      rm "$DST/$rel" || return 1
    fi
    cp -f "$SRC/$rel" "$DST/$rel" || return 1
  fi
}

copy_entry() {
  local item="$1" rel="${2%/}" child failed=0 n child_rel
  if [ ! -d "$SRC/$rel" ] || { [ -L "$SRC/$rel" ] && [ "$rel" != "$item" ]; }; then
    copy_file "$item" "$rel" || {
      echo "    $rel を写せませんでした" >&2
      return 1
    }
    return 0
  fi
  n="$(tracked_in_dst_fs "$rel")" || return 1
  if [ "$n" -gt 0 ]; then
    echo "    $rel/ には追跡中のファイルがあるので、フォルダごと写しません"
    return 0
  fi
  if ! (cd "$SRC/$rel" && find . \( -type f -o -type l \) -print0) >"$SYNC_TMP/children"; then
    failed=1
  fi
  while IFS= read -r -d '' child; do
    child_rel="$rel/${child#./}"
    if ! copy_file "$item" "$child_rel"; then
      echo "    $child_rel を写せませんでした" >&2
      failed=1
    fi
  done <"$SYNC_TMP/children"
  if [ "$failed" -ne 0 ]; then
    return 1
  fi
}

# tasks/ を分岐元への symlink にする（分岐元 1 本を正とする集中運用）。
echo "tasks/ symlink:"
[ "$DRY_RUN" -eq 0 ] && mkdir -p "$SRC/tasks"
if [ -L "$DST/tasks" ]; then
  current="$(readlink "$DST/tasks")"
  if [ "$current" = "$SRC/tasks" ]; then
    echo "  = 既に分岐元を指しています ($DST/tasks → $SRC/tasks)"
  else
    echo "  ~ 貼り直し ($current → $SRC/tasks)"
    [ "$DRY_RUN" -eq 0 ] && ln -sfn "$SRC/tasks" "$DST/tasks"
  fi
elif [ ! -e "$DST/tasks" ]; then
  echo "  + tasks → $SRC/tasks"
  [ "$DRY_RUN" -eq 0 ] && ln -s "$SRC/tasks" "$DST/tasks"
else
  echo "  ⚠️  $DST/tasks が実ディレクトリ/ファイルです。中身を分岐元 tasks/ へ移してから"
  echo "      削除し、本スクリプトを再実行してください（symlink 化されず集中運用から外れます）。"
fi

echo ""

# 空配列 + `set -u` は bash 3.2 (macOS 既定) で "unbound variable" となり worktree で
# 即クラッシュするため、要素がある場合のみループする。
if [ ${#PATHS[@]} -gt 0 ]; then
  DST_INDEX="$(git -C "$DST" rev-parse --absolute-git-dir)/index"
  SYNC_TMP="$(mktemp -d "${TMPDIR:-/tmp}/sync-local-docs.XXXXXX")"
  if [ "$DST/.GIT" -ef "$DST/.git" ]; then
    MATCH_MAGIC="icase,literal"
    FS_IGNORECASE=true
  else
    MATCH_MAGIC="literal"
    FS_IGNORECASE=false
  fi
  for p in "${PATHS[@]}"; do
    while [ "$p" != "${p%%//*}" ]; do p="${p%%//*}/${p#*//}"; done
    while [ "$p" != "${p#./?}" ]; do p="${p#./}"; done
    p="${p%/}"
    if [ ! -e "$SRC/$p" ]; then
      continue  # 分岐元に無いものはスキップ
    fi
    echo "  + $p"
    case "/$p/" in
      */../*)
        echo "    $p は写しません (.. を含む綴りは使えません)"
        matched=$((matched + 1))
        continue
        ;;
    esac
    sub_rc=0
    dst_parent_is_submodule "$p" || sub_rc=$?
    if [ "$sub_rc" -eq 2 ]; then
      exit 1
    fi
    if [ "$sub_rc" -eq 0 ]; then
      echo "    $p は写しません (親フォルダが submodule です)"
      matched=$((matched + 1))
      continue
    fi
    tracked="$(tracked_in_dst "$p")"
    tracked_fs="$(tracked_in_dst_fs "$p")" || exit 1
    if [ "$tracked_fs" -gt "$tracked" ]; then
      echo "    $p は写しません (大文字小文字だけが違う追跡中のファイルがあります。PATHS の綴りを確かめてください)"
      matched=$((matched + 1))
      continue
    fi
    [ "$tracked" -eq 0 ] || echo "    追跡中の $tracked 件は写しません"
    if [ "$DRY_RUN" -eq 0 ]; then
      if GIT_INDEX_FILE="$DST_INDEX" git -c core.ignorecase="$FS_IGNORECASE" \
        --literal-pathspecs -C "$SRC" \
        ls-files --others -z -- "$p" >"$SYNC_TMP/list" 2>"$SYNC_TMP/giterr"; then
        git_ls_rc=0
      else
        git_ls_rc=$?
      fi
      if [ "$git_ls_rc" -ne 0 ]; then
        [ -s "$SYNC_TMP/giterr" ] && cat "$SYNC_TMP/giterr" >&2
        exit "$git_ls_rc"
      fi
      if [ -s "$SYNC_TMP/giterr" ]; then
        cat "$SYNC_TMP/giterr" >&2
        failed=1
      fi
      if [ ! -s "$SYNC_TMP/list" ] && [ "$tracked" -eq 0 ]; then
        printf '%s\0' "$p" >"$SYNC_TMP/list"
      fi
      while IFS= read -r -d '' f; do
        copy_entry "$p" "$f" || failed=1
      done <"$SYNC_TMP/list"
    fi
    matched=$((matched + 1))
  done
  echo ""
fi

if [ "$DRY_RUN" -eq 1 ]; then
  echo "[dry-run] 上記 $matched 項目のコピーと tasks symlink を実行します（実行はしていません）。"
  exit 0
fi

echo "$matched 項目を同期し、tasks/ symlink を設定しました。"

# 安全確認: コピー同期したパス配下に git-ignore されていないファイルが無いか検出する。
# このスクリプトは「ignore 済み docs だけを持ち込む」前提なので、ここに現れる = 追跡対象になりうる。
if [ ${#PATHS[@]} -gt 0 ]; then
  leaked="$(git -C "$DST" status --porcelain --untracked-files=all -- "${PATHS[@]}" 2>/dev/null | grep '^??' || true)"
  if [ -n "$leaked" ]; then
    echo ""
    echo "⚠️  警告: 同期したファイルの一部が git-ignore されていません（コミット禁止）:"
    echo "$leaked" | sed 's/^/    /'
    echo "  → .gitignore に追記するか、これらをコミットしないこと。"
  fi
fi

if [ "$failed" -ne 0 ]; then
  echo "⚠️  写せなかったか、確かめられなかったものがあります (上の表示を見てください)" >&2
  exit 1
fi
