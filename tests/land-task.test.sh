#!/usr/bin/env bash
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

PASS=0
FAIL=0
ok()  { printf '  \033[32mPASS\033[0m %s\n' "$1"; PASS=$((PASS + 1)); }
bad() { printf '  \033[31mFAIL\033[0m %s\n' "$1"; FAIL=$((FAIL + 1)); }

FILES=(
  ".claude/commands/land-task.md"
  ".agents/skills/land-task/SKILL.md"
)

MEMORY_NAMES=(
  local-dev-ports-owned-by-worktree
  approval-and-handoff-discipline
  git-commit-no-tail-pipe
)

PROCEDURE_STRINGS=(
  '記録のパスは、台帳の `todo` の末尾 `-todo.md` を `-notes.md` に替えた物'
  '計画 (todo) と記録の**全文**を書く。節を選んで落とさない。'
  '指示書は写さない。'
  'どの `tasks/done/` にもまだ無い節も全部写す'
  'done を開き直し、計画と記録の見出し'
  '確かめるまで手順 5 に進まない'
  'その todo と記録(手順 4 のパス)を残す'
  '名前が `^<task-id>-brief-[0-9]+\.md$` に一致する物だけを消す対象にする'
  '消す前に、対象のファイル名を `grep -rnF '\''<ファイル名>'\'' tasks/ --exclude-dir=done --exclude-dir=evidence` で探す'
  'bash scripts/verify.sh status <full sha>'
  '未完のタスクのファイルや行から参照されている物は、消さずに残し'
  '迷ったら残して報告する'
)

APPROVER_STRINGS=(
  '`git cat-file blob origin/main:scripts/lib/merge-approver.sh | bash -s -- <full sha>`'
  '出力の 1 行目が `pm` と完全に一致したときだけ `pm`'
  '空、失敗、読み手が無い、ほかの答えは全部 `human`'
  '終了コードでは判断しない'
  '作業フォルダの版は動かさない'
  '`human`: 人間の承認が要る'
  '`pm`: 次をすべて満たすときだけ、人間に聞かずに merge してよい'
  '1 つでも欠けるか、分からなければ `human` と同じ'
  '自分が PM で、指名された時のユーザの原文と時刻を'
  '推測で書かない'
  'この PR を作ったレーンでも、実装した本人でもない'
  '`承認の一覧: 当たらない — <理由>` の行がある'
  '`当たる` か、行が無ければ `human`'
  '上の `verify.sh status` が rc 0'
  'main のチェックアウトで動かしている'
  '記録の「承認」に 1 行書く: PR 番号、full sha、読み手の理由、`承認の一覧` の行、指名の原文と時刻'
  '書いてから merge する'
  'ここでは比べず、merge の直前に、記録の「承認」に書いた sha と比べる'
  'merge の直前に `headRefOid` を取り直し、記録の「承認」に書いた sha と同じことを見る。違えば **merge せず停止**して報告する'
  '承認者は読まない'
  '承認者が `pm` だったことと、記録に書いた行も、ユーザに事後報告する'
)

extract_section() {
  awk -v heading="## $2" '/^## / { inside = (index($0, heading) == 1) } inside' "$1"
}

extract_procedure_block() {
  local path="$1"
  awk '/^## 手順$/,/^## 使い方$/ { if ($0 ~ /^## 使い方$/) exit; print }' "$path"
}

line_no_in_procedure() {
  local path="$1"
  local pattern="$2"
  local procedure_start
  procedure_start="$(grep -n '^## 手順$' "$path" | head -1 | cut -d: -f1)"
  if [ -z "$procedure_start" ]; then
    echo ""
    return
  fi
  tail -n +"$procedure_start" "$path" | grep -n -e "$pattern" | head -1 | cut -d: -f1
}

check_file() {
  local rel="$1"
  local path="$REPO_ROOT/$rel"

  if [ ! -f "$path" ]; then
    bad "$rel is missing"
    return
  fi

  local merge_lines
  merge_lines="$(grep -n 'gh pr merge' "$path" || true)"
  if [ -z "$merge_lines" ]; then
    bad "$rel: no gh pr merge line"
  else
    local line_no content line
    while IFS= read -r line; do
      line_no="${line%%:*}"
      content="${line#*:}"
      if [[ "$content" == *--match-head-commit* ]]; then
        ok "$rel:$line_no gh pr merge includes --match-head-commit"
      else
        bad "$rel:$line_no gh pr merge missing --match-head-commit"
      fi
      if [[ "$content" == *--delete-branch* ]]; then
        bad "$rel:$line_no gh pr merge must not include --delete-branch"
      else
        ok "$rel:$line_no gh pr merge has no --delete-branch"
      fi
    done <<<"$merge_lines"
  fi

  if grep -q 'git merge-base --is-ancestor origin/main' "$path"; then
    ok "$rel includes merge-base ancestor check"
  else
    bad "$rel missing git merge-base --is-ancestor origin/main"
  fi

  local procedure_start done_line upsert_line
  procedure_start="$(grep -n '^## 手順' "$path" | head -1 | cut -d: -f1)"
  if [ -z "$procedure_start" ]; then
    bad "$rel: ## 手順 section not found"
  else
    done_line="$(tail -n +"$procedure_start" "$path" | grep -n 'tasks/done/<task-id>\.md' | head -1 | cut -d: -f1)"
    upsert_line="$(tail -n +"$procedure_start" "$path" | grep -n 'sync-tasks.sh upsert' | head -1 | cut -d: -f1)"
    if [ -z "$done_line" ] || [ -z "$upsert_line" ]; then
      bad "$rel: could not find done path or upsert in 手順 (done=$done_line upsert=$upsert_line)"
    elif [ "$done_line" -lt "$upsert_line" ]; then
      ok "$rel: tasks/done before sync-tasks upsert in 手順 ($done_line < $upsert_line)"
    else
      bad "$rel: tasks/done must appear before sync-tasks upsert in 手順 ($done_line >= $upsert_line)"
    fi
  fi

  if grep -q 'headRefOid' "$path" && grep -q 'baseRefName' "$path"; then
    ok "$rel includes headRefOid and baseRefName"
  else
    bad "$rel missing headRefOid and/or baseRefName"
  fi

  if grep -q 'rc 0' "$path"; then
    ok "$rel mentions rc 0"
  else
    bad "$rel missing rc 0"
  fi

  local merged_line delete_line done_proc_line done_upsert_line sibling_line null_line
  merged_line="$(line_no_in_procedure "$path" 'state=MERGED')"
  delete_line="$(line_no_in_procedure "$path" 'git push origin --delete')"
  done_proc_line="$(line_no_in_procedure "$path" 'tasks/done/<task-id>\.md')"
  done_upsert_line="$(line_no_in_procedure "$path" 'status=done')"
  sibling_line="$(line_no_in_procedure "$path" 'done でない別の行')"
  null_line="$(line_no_in_procedure "$path" 'todo=null')"

  if [ -n "$merged_line" ] && [ -n "$delete_line" ] && [ -n "$done_proc_line" ] &&
    [ -n "$done_upsert_line" ] && [ -n "$sibling_line" ] && [ -n "$null_line" ]; then
    if [ "$merged_line" -lt "$delete_line" ] &&
      [ "$delete_line" -lt "$done_proc_line" ] &&
      [ "$done_proc_line" -lt "$done_upsert_line" ] &&
      [ "$done_upsert_line" -lt "$sibling_line" ] &&
      [ "$sibling_line" -lt "$null_line" ]; then
      ok "$rel: procedure order MERGED < delete < done < done-upsert < sibling < todo=null ($merged_line<$delete_line<$done_proc_line<$done_upsert_line<$sibling_line<$null_line)"
    else
      bad "$rel: procedure order violated (MERGED=$merged_line delete=$delete_line done=$done_proc_line done-upsert=$done_upsert_line sibling=$sibling_line todo=null=$null_line)"
    fi
  else
    bad "$rel: could not find all order anchors in 手順 (MERGED=$merged_line delete=$delete_line done=$done_proc_line done-upsert=$done_upsert_line sibling=$sibling_line todo=null=$null_line)"
  fi

  local status_done_upsert
  status_done_upsert="$(tail -n +"$procedure_start" "$path" | grep -n 'sync-tasks.sh upsert.*status=done' | head -1 || true)"
  if [ -z "$status_done_upsert" ]; then
    bad "$rel: no status=done upsert line in 手順"
  elif [[ "${status_done_upsert#*:}" == *todo=null* ]]; then
    bad "$rel: status=done upsert must not include todo=null"
  else
    ok "$rel: status=done upsert has no todo=null"
  fi

  local proc
  proc="$(extract_procedure_block "$path")"

  if echo "$proc" | grep -q '`MERGED`:'; then
    ok "$rel: 手順 has MERGED resume line"
  else
    bad "$rel: 手順 missing MERGED resume line"
  fi

  if echo "$proc" | grep -q '承認依頼に書かれた sha と同じ'; then
    ok "$rel: 手順 mentions approval-request sha match"
  else
    bad "$rel: 手順 missing 承認依頼に書かれた sha と同じ"
  fi

  if echo "$proc" | grep -q 'git push origin --delete <headRefName>'; then
    ok "$rel: 手順 has git push origin --delete <headRefName>"
  else
    bad "$rel: 手順 missing git push origin --delete <headRefName>"
  fi

  local ls_remote_line head_delete_line
  ls_remote_line="$(line_no_in_procedure "$path" 'git ls-remote origin refs/heads/<headRefName>')"
  head_delete_line="$(line_no_in_procedure "$path" 'git push origin --delete <headRefName>')"
  if [ -n "$ls_remote_line" ] && [ -n "$head_delete_line" ]; then
    if [ "$ls_remote_line" -le "$head_delete_line" ]; then
      ok "$rel: git ls-remote before or same line as delete headRefName ($ls_remote_line<=$head_delete_line)"
    else
      bad "$rel: git ls-remote must be before or on same line as delete headRefName ($ls_remote_line>$head_delete_line)"
    fi
  else
    bad "$rel: could not find ls-remote or delete headRefName in 手順 (ls-remote=$ls_remote_line delete=$head_delete_line)"
  fi

  local landing_line status_done_proc_line brief_line null_proc_line
  landing_line="$(line_no_in_procedure "$path" '着地で残す物')"
  status_done_proc_line="$(line_no_in_procedure "$path" 'status=done')"
  brief_line="$(line_no_in_procedure "$path" '-brief-\[0-9\]\+')"
  null_proc_line="$(line_no_in_procedure "$path" 'todo=null')"

  if [ -n "$landing_line" ] && [ -n "$status_done_proc_line" ] && [ -n "$brief_line" ] &&
    [ -n "$null_proc_line" ]; then
    if [ "$landing_line" -lt "$status_done_proc_line" ] &&
      [ "$status_done_proc_line" -lt "$brief_line" ] &&
      [ "$brief_line" -lt "$null_proc_line" ]; then
      ok "$rel: procedure order 着地で残す物 < status=done < brief < todo=null ($landing_line<$status_done_proc_line<$brief_line<$null_proc_line)"
    else
      bad "$rel: procedure order 着地/brief violated (landing=$landing_line status=done=$status_done_proc_line brief=$brief_line todo=null=$null_proc_line)"
    fi
  else
    bad "$rel: could not find landing/brief order anchors in 手順 (landing=$landing_line status=done=$status_done_proc_line brief=$brief_line todo=null=$null_proc_line)"
  fi

  local s
  for s in "${PROCEDURE_STRINGS[@]}"; do
    if echo "$proc" | grep -qF -e "$s"; then
      ok "$rel: 手順 contains: ${s:0:48}…"
    else
      bad "$rel: 手順 missing: $s"
    fi
  done

  local name
  for name in "${MEMORY_NAMES[@]}"; do
    if grep -qF "$name" "$path"; then
      bad "$rel must not contain memory name: $name"
    else
      ok "$rel has no memory name: $name"
    fi
  done

  local verify_proc_line merge_squash_proc_line verify_full_line
  verify_proc_line="$(line_no_in_procedure "$path" 'bash scripts/verify.sh status <full sha>')"
  merge_squash_proc_line="$(line_no_in_procedure "$path" 'gh pr merge <pr> --squash')"
  if [ -n "$verify_proc_line" ] && [ -n "$merge_squash_proc_line" ]; then
    if [ "$verify_proc_line" -lt "$merge_squash_proc_line" ]; then
      ok "$rel: verify.sh status before gh pr merge in 手順 ($verify_proc_line<$merge_squash_proc_line)"
    else
      bad "$rel: verify.sh status must be before gh pr merge in 手順 ($verify_proc_line>=$merge_squash_proc_line)"
    fi
  else
    bad "$rel: could not find verify.sh status or gh pr merge in 手順 (verify=$verify_proc_line merge=$merge_squash_proc_line)"
  fi

  verify_full_line="$(grep -F 'bash scripts/verify.sh status <full sha>' "$path" | head -1)"
  if [ -z "$verify_full_line" ]; then
    bad "$rel: no line with bash scripts/verify.sh status <full sha>"
  elif [[ "$verify_full_line" == *'rc 0 なら出たパスを報告に書く'* ]] &&
    [[ "$verify_full_line" == *'rc 0 以外なら、merge の前に'* ]] &&
    [[ "$verify_full_line" == *'進めるかを聞く'* ]] &&
    [[ "$verify_full_line" == *'docs だけの PR'* ]]; then
    ok "$rel: verify status line has rc0 report, ask before merge, and docs-only PR"
  else
    bad "$rel: verify status line missing required phrases on same line"
  fi

  check_approver "$rel" "$path"
}

expect_in() {
  if grep -qF -e "$3" <<<"$2"; then
    ok "$1 contains: $3"
  else
    bad "$1 missing: $3"
  fi
}

check_approver() {
  local rel="$1"
  local path="$2"
  local steps premise principles s
  steps="$(extract_section "$path" '手順')"
  premise="$(extract_section "$path" '前提')"
  principles="$(extract_section "$path" '原則')"

  for s in "${APPROVER_STRINGS[@]}"; do
    expect_in "$rel: 手順" "$steps" "$s"
  done

  if grep -qE 'bash +([^ |]*/)?scripts/lib/merge-approver\.sh' "$path"; then
    bad "$rel must not run the working copy of merge-approver.sh"
  else
    ok "$rel does not run the working copy of merge-approver.sh"
  fi

  local fetch_line reader_line record_line again_line squash_line
  fetch_line="$(line_no_in_procedure "$path" 'git fetch origin')"
  reader_line="$(line_no_in_procedure "$path" 'git cat-file blob origin/main:scripts/lib/merge-approver\.sh')"
  record_line="$(line_no_in_procedure "$path" '記録の「承認」に 1 行書く')"
  again_line="$(line_no_in_procedure "$path" 'merge の直前に `headRefOid` を取り直し')"
  squash_line="$(line_no_in_procedure "$path" 'gh pr merge <pr> --squash')"
  if [ -n "$fetch_line" ] && [ -n "$reader_line" ] && [ -n "$record_line" ] && [ -n "$again_line" ] && [ -n "$squash_line" ] &&
    [ "$fetch_line" -lt "$reader_line" ] &&
    [ "$reader_line" -lt "$record_line" ] &&
    [ "$record_line" -lt "$again_line" ] &&
    [ "$again_line" -lt "$squash_line" ]; then
    ok "$rel: procedure order fetch < reader < record < sha again < merge ($fetch_line<$reader_line<$record_line<$again_line<$squash_line)"
  else
    bad "$rel: procedure order fetch/reader/record/sha again/merge violated (fetch=$fetch_line reader=$reader_line record=$record_line again=$again_line merge=$squash_line)"
  fi

  local sha_line
  sha_line="$(grep -F '承認依頼に書かれた sha と同じ' <<<"$steps" | head -1)"
  expect_in "$rel: sha line" "$sha_line" '`pm` のときは、ここでは比べず'

  expect_in "$rel: 前提" "$premise" '承認者は既定で人間'
  expect_in "$rel: 前提" "$premise" '`origin/main` の `.claude/merge-approver.conf`'
  expect_in "$rel: 原則" "$principles" '`human` では人間の承認、`pm` では手順 2 の条件がそろわなければ merge しない'
  expect_in "$rel: 原則" "$principles" '迷ったら人間'
}

for f in "${FILES[@]}"; do
  check_file "$f"
done

cmd_path="$REPO_ROOT/.claude/commands/land-task.md"
skill_path="$REPO_ROOT/.agents/skills/land-task/SKILL.md"
cmd_proc="$(extract_procedure_block "$cmd_path")"
skill_proc="$(extract_procedure_block "$skill_path")"
if [ "$cmd_proc" = "$skill_proc" ]; then
  ok "land-task command and skill: 手順 sections identical"
else
  bad "land-task command and skill: 手順 sections differ"
fi

echo
echo "----------------------------------------"
echo "PASS=$PASS  FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
