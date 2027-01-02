#!/usr/bin/env bash
# Fixture tests for the upgraded .claude/.codex protect-config.sh guards.
#
# Both hooks receive Claude-Code-style PreToolUse JSON on stdin
# ({"tool_input":{"file_path":...}}) and block via exit 2 + stderr message
# (see .claude/hooks/protect-config.sh / .codex/hooks/protect-config.sh).
# Classification now comes from the shared scripts/lib/protected.sh
# (is_protected_path), so every case here is run against BOTH copies to
# confirm the backport behaves identically in each harness.
#
# HOOK_PROFILE is pinned to strict so a developer's exported profile can't
# turn protect-config into a no-op and make assertions pass vacuously.
#
# Run: bash tests/protect-config.test.sh
set -uo pipefail
export HOOK_PROFILE=strict

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HOOKS=("$REPO_ROOT/.claude/hooks/protect-config.sh" "$REPO_ROOT/.codex/hooks/protect-config.sh")

SHELL_PATCH_REASON="BLOCKED: apply_patch was run through the shell. Use the apply_patch tool directly so its target paths can be checked."
SHELL_UNREADABLE_REASON="BLOCKED: could not read the shell command of a Bash call that mentions apply_patch; failing closed."

PASS=0
FAIL=0
ok()  { printf '  \033[32mPASS\033[0m %s\n' "$1"; PASS=$((PASS + 1)); }
bad() { printf '  \033[31mFAIL\033[0m %s\n' "$1"; FAIL=$((FAIL + 1)); }

run_hook() { # $1=hook path $2=json -> $RC, $OUT
  OUT="$(printf '%s' "$2" | bash "$1" 2>&1)"
  RC=$?
}

# Like run_hook but keeps stdout and stderr separate, so a "quiet fail-open"
# assertion (no stray stdout on the allow path) isn't masked by 2>&1 merging.
run_hook_split() { # $1=hook path $2=json -> $RC, $OUT (stdout only)
  OUT="$(printf '%s' "$2" | bash "$1" 2>/dev/null)"
  RC=$?
}

for HOOK in "${HOOKS[@]}"; do
  label="${HOOK#"$REPO_ROOT"/}"
  echo "$label (deny cases)"
  for p in "/repo/.env" "/repo/.env.local" "/repo/.ENV" "/repo/tsconfig.json" \
           "/repo/pnpm-lock.yaml" "/repo/.env " "/repo/.env/" \
           "/repo/apps/.git/config" "/repo/packages/api/pnpm-lock.yaml" \
           "/repo/.env.sample" "/repo/.env.template"; do
    run_hook "$HOOK" '{"tool_input":{"file_path":"'"$p"'"}}'
    [ "$RC" -eq 2 ] && ok "deny $p" || bad "$p should deny (rc=$RC out=$OUT)"
  done

  # Guard self-protection (ADR 0008 A1): the guard's own files, and the shared
  # classification lib it depends on, must refuse edits — a single edit to any
  # of these could neuter every write-protection check. PROTECTED_PATTERNS uses
  # substring matching, so these two cases exercise both the shared lib and one
  # harness's own hook copy; the .cursor copy is exercised in
  # scripts/test-cursor-hooks.sh instead (its own protect-config.sh guard).
  for p in "/repo/scripts/lib/protected.sh" "/repo/.claude/hooks/protect-config.sh" "/repo/scripts/check.sh"; do
    run_hook "$HOOK" '{"tool_input":{"file_path":"'"$p"'"}}'
    [ "$RC" -eq 2 ] && ok "deny guard self-edit $p" || bad "$p should deny (rc=$RC out=$OUT)"
  done

  # Self-protection perimeter (ADR 0009): the expansion of PROTECTED_PATTERNS
  # to cover the FULL hook perimeter, not just protect-config.sh/stop-check.sh/
  # lib/protected.sh. Representative subset per harness-wiring file and
  # hook-script pattern, plus the shared lib.profile.sh pattern.
  for p in "/repo/.claude/hooks/worktree-setup.sh" "/repo/.claude/settings.json" \
           "/repo/.cursor/hooks.json" "/repo/.codex/hooks.json" \
           "/repo/.claude/hooks/lib/profile.sh" "/repo/.cursor/hooks/lib/profile.sh"; do
    run_hook "$HOOK" '{"tool_input":{"file_path":"'"$p"'"}}'
    [ "$RC" -eq 2 ] && ok "deny guard perimeter $p" || bad "$p should deny (rc=$RC out=$OUT)"
  done

  for p in "/repo/.claude/hooks/git-guard.sh" "/repo/.claude/hooks/context-checkpoint.mjs" \
           "/repo/.codex/hooks/context-checkpoint.mjs" "/repo/scripts/grok-worker.sh" \
           "/repo/scripts/lib/shell-scan.sh" "/repo/.claude/settings.local.json" \
           "/repo/.codex/config.toml" "/repo/lefthook-local.yml"; do
    run_hook "$HOOK" '{"tool_input":{"file_path":"'"$p"'"}}'
    { [ "$RC" -eq 2 ] && [[ "$OUT" == *"$p is a protected"* ]]; } && ok "deny guard file $p" || bad "$p should deny (rc=$RC out=$OUT)"
  done

  for p in "/repo/scripts/verify.sh" "/repo/scripts/lib/verify-gate.sh"; do
    run_hook "$HOOK" '{"tool_input":{"file_path":"'"$p"'"}}'
    { [ "$RC" -eq 2 ] && [[ "$OUT" == *"$p is a protected"* ]]; } && ok "deny evidence script $p" || bad "$p should deny (rc=$RC out=$OUT)"
  done
  for p in "/repo/scripts/check-push.sh" "/repo/scripts/lib/merge-approver.sh" "/repo/.claude/merge-approver.conf" \
           "/repo/tasks/reference/private-names.txt"; do
    run_hook "$HOOK" '{"tool_input":{"file_path":"'"$p"'"}}'
    { [ "$RC" -eq 2 ] && [[ "$OUT" == *"$p is a protected"* ]]; } && ok "deny push and merge guard $p" || bad "$p should deny (rc=$RC out=$OUT)"
  done
  for p in "/repo/tests/check-push.test.sh" "/repo/tests/merge-approver.test.sh" "/repo/tasks/private-names-draft.txt"; do
    run_hook "$HOOK" '{"tool_input":{"file_path":"'"$p"'"}}'
    [ "$RC" -eq 0 ] && ok "allow $p" || bad "$p should allow (rc=$RC out=$OUT)"
  done
  for p in "/repo/scripts/smoke-verify.sh" "/repo/verify.sh" "/repo/tests/verify.test.sh" "/repo/tests/verify-gate.test.sh"; do
    run_hook "$HOOK" '{"tool_input":{"file_path":"'"$p"'"}}'
    [ "$RC" -eq 0 ] && ok "allow $p" || bad "$p should allow (rc=$RC out=$OUT)"
  done

  for p in "/repo/server.pem" "/repo/server.key" "/repo/apns.p8" "/repo/cert.p12" "/repo/cert.pfx" \
           "/repo/id_rsa" "/repo/id_ed25519" "/repo/id_ecdsa" "/repo/credentials.json" "/repo/Credentials.JSON" \
           "/repo/.pgpass" "/repo/.netrc" "/repo/.npmrc" "/home/u/.aws/credentials" "/home/u/.ssh/id_work"; do
    run_hook "$HOOK" '{"tool_input":{"file_path":"'"$p"'"}}'
    { [ "$RC" -eq 2 ] && [[ "$OUT" == *"$p is a protected"* ]]; } && ok "deny secret file $p" || bad "$p should deny (rc=$RC out=$OUT)"
  done

  for p in "/repo/package.json" "/repo/tests/grok-worker.test.sh" "/repo/docs/a.md" "/repo/.npmrc.example" \
           "/repo/config.toml" "/repo/src/keyboard.ts"; do
    run_hook "$HOOK" '{"tool_input":{"file_path":"'"$p"'"}}'
    [ "$RC" -eq 0 ] && ok "allow ordinary file $p" || bad "$p should allow (rc=$RC out=$OUT)"
  done

  echo "$label (allow cases)"
  # .env.sample / .env.template are DENIED above, not allowed: they narrow the
  # old inline "*.example/*.sample/*.template allow" rule deliberately —
  # .env.example is the single canonical safe-to-share template name (see ADR
  # 0006 §5 / ADR 0008). tsconfig.json.example still allows: the suffix
  # override applies to non-.env config templates, exercising that the
  # *.example/*.sample/*.template precedence still wins over PROTECTED_PATTERNS
  # (tsconfig.json) for those.
  for p in "/repo/.env.example" "/repo/foo.env" "/repo/src/ok.ts" "/repo/tsconfig.json.example" "/repo/src/check.sh"; do
    run_hook "$HOOK" '{"tool_input":{"file_path":"'"$p"'"}}'
    [ "$RC" -eq 0 ] && ok "allow $p" || bad "$p should allow (rc=$RC out=$OUT)"
  done

  # Perimeter precision (ADR 0009 A1): ".claude/settings.json" is the full
  # relative path, not a bare "settings.json" substring — a settings.json that
  # lives OUTSIDE .claude/ (e.g. a downstream project's .vscode/settings.json)
  # must stay ALLOWED. Pinned here so a future edit can't accidentally widen
  # the pattern back to a bare substring and start over-blocking.
  run_hook "$HOOK" '{"tool_input":{"file_path":"/repo/.vscode/settings.json"}}'
  [ "$RC" -eq 0 ] && ok "allow /repo/.vscode/settings.json (outside .claude/)" || bad "/repo/.vscode/settings.json should allow (rc=$RC out=$OUT)"

  # Same precision for the hooks.json entries: ".codex/hooks.json" and
  # ".cursor/hooks.json" are anchored FULL relative paths, not a bare
  # "hooks.json" substring -- a downstream project's unrelated hooks.json
  # (outside .codex/ and .cursor/) must stay ALLOWED. Pinned here so a future
  # edit can't accidentally widen the pattern back to a bare substring.
  run_hook "$HOOK" '{"tool_input":{"file_path":"/repo/some-tool/hooks.json"}}'
  [ "$RC" -eq 0 ] && ok "allow /repo/some-tool/hooks.json (outside .codex/.cursor)" || bad "/repo/some-tool/hooks.json should allow (rc=$RC out=$OUT)"

  echo "$label (Delete tool)"
  for p in "/repo/.env" "/repo/tsconfig.json" "/repo/.claude/settings.json"; do
    run_hook "$HOOK" '{"tool_name":"Delete","tool_input":{"file_path":"'"$p"'"}}'
    { [ "$RC" -eq 2 ] && [[ "$OUT" == *"$p is a protected"* ]]; } && ok "deny Delete $p" || bad "Delete $p should deny (rc=$RC out=$OUT)"
  done
  run_hook "$HOOK" '{"tool_name":"Delete","tool_input":{"file_path":"/repo/src/ok.ts"}}'
  [ "$RC" -eq 0 ] && ok "allow Delete /repo/src/ok.ts" || bad "Delete /repo/src/ok.ts should allow (rc=$RC out=$OUT)"

  echo "$label (edge cases)"
  run_hook "$HOOK" 'not json'
  [ "$RC" -eq 0 ] && ok "malformed stdin fails open (allow)" || bad "malformed stdin should fail open, rc=$RC out=$OUT"

  run_hook_split "$HOOK" 'not json'
  { [ "$RC" -eq 0 ] && [ -z "$OUT" ]; } && ok "malformed stdin is quiet on stdout" || bad "malformed stdin should produce no stdout, rc=$RC out=$OUT"

  run_hook "$HOOK" '{"tool_input":{"file_path":""}}'
  [ "$RC" -eq 0 ] && ok "empty path allows" || bad "empty path should allow, rc=$RC out=$OUT"

  run_hook "$HOOK" '{"tool_input":{"file_path":"/repo/.env"}}'
  echo "$OUT" | grep -q 'protected config/secret file' && ok "deny message mentions protected file reason" || bad "deny message should mention reason, out=$OUT"

  # Profile-gate wiring regression guard: HOOK_PROFILE=minimal must actually
  # turn protect-config into a no-op (protect-config is only in
  # minimal/standard/strict's later tiers, not minimal — see lib/profile.sh),
  # so a write that would otherwise be denied goes through.
  OUT="$(printf '%s' '{"tool_input":{"file_path":"/repo/.env"}}' | HOOK_PROFILE=minimal bash "$HOOK" 2>&1)"
  RC=$?
  [ "$RC" -eq 0 ] && ok "HOOK_PROFILE=minimal allows .env write (gate skipped)" || bad "HOOK_PROFILE=minimal should skip protect-config, rc=$RC out=$OUT"
done

for HOOK in "${HOOKS[@]}"; do
  label="${HOOK#"$REPO_ROOT"/}"
  echo "$label (payload fixtures)"
  for expected in allow deny; do
    count=0
    for fixture in "$REPO_ROOT"/tests/fixtures/*/"$expected"-*.json; do
      [ -f "$fixture" ] || continue
      count=$((count + 1))
      name="${fixture#"$REPO_ROOT"/tests/fixtures/}"
      run_hook "$HOOK" "$(cat "$fixture")"
      want=0
      reason=""
      if [ "$expected" = deny ]; then
        want=2
        case "${name##*/}" in
          deny-no-paths.json | deny-blank-path.json) reason="could not find" ;;
          deny-control-*) reason="control character" ;;
          deny-unchecked-shell-*) reason="$SHELL_PATCH_REASON" ;;
          *) reason="is a protected" ;;
        esac
      fi
      { [ "$RC" -eq "$want" ] && [[ "$OUT" == *"$reason"* ]]; } \
        && ok "$name" || bad "$name should exit $want with '$reason' (rc=$RC out=$OUT)"
      case "$name" in
        */deny-control-*)
          [ "$(printf '%s' "$OUT" | tr -d '[:cntrl:]')" = "$OUT" ] && ok "$name output has no control character" || bad "$name echoes a control character"
          ;;
      esac
    done
    [ "$count" -gt 0 ] && ok "$expected fixtures found ($count)" || bad "no $expected fixtures found"
  done

  run_hook "$HOOK" "$(cat "$REPO_ROOT/tests/fixtures/codex/deny-no-paths.json")"
  echo "$OUT" | grep -q 'apply_patch' && ok "path-less apply_patch explains itself" || bad "path-less apply_patch needs a reason, out=$OUT"
  run_hook "$HOOK" "$(cat "$REPO_ROOT/tests/fixtures/codex/deny-multi-second.json")"
  echo "$OUT" | grep -qF '.claude/settings.json is a protected' && ok "deny message names the protected file" || bad "deny message should name the second file, out=$OUT"

  for input in '{}' '{"command":null}' '{"command":["x"]}' '"text"'; do
    run_hook "$HOOK" '{"tool_name":"apply_patch","tool_input":'"$input"'}'
    [ "$RC" -eq 2 ] && ok "deny apply_patch with tool_input $input" || bad "apply_patch tool_input $input should deny (rc=$RC out=$OUT)"
  done

  for key in file_path path notebook_path; do
    run_hook "$HOOK" '{"tool_input":{"'"$key"'":"/repo/src/o\tk.ts"}}'
    [ "$RC" -eq 0 ] && ok "allow a tab in $key" || bad "a tab in $key should allow (rc=$RC out=$OUT)"
    run_hook "$HOOK" '{"tool_input":{"file_path":"/repo/a.ts","path":"/repo/b.ts","notebook_path":"/repo/c.ipynb","'"$key"'":"/repo/.env"}}'
    [ "$RC" -eq 2 ] && ok "deny when only $key is protected" || bad "$key should be checked (rc=$RC out=$OUT)"
  done

  echo "$label (path normalization)"
  for p in "/repo/.claude//settings.json" "/repo/.claude/./settings.json" \
           "/repo/.claude/hooks/../settings.json" ".claude/hooks/../settings.json" \
           "./.claude///hooks/./../settings.json" ".codex/a/b/../../hooks.json" \
           "/repo/.env/." "/repo/.env /." "/repo/.env/x/.." "../.claude/x/../settings.json" \
           "/../.claude/x/../settings.json" "/repo/.env/ "; do
    run_hook "$HOOK" '{"tool_input":{"file_path":"'"$p"'"}}'
    [ "$RC" -eq 2 ] && ok "deny $p" || bad "$p should deny (rc=$RC out=$OUT)"
  done
  for p in "/repo//.env.example" "/repo/x/../.env.example" "/repo/.vscode/x/../settings.json" \
           "../src/ok.ts" "." ".." "/" "a/.."; do
    run_hook "$HOOK" '{"tool_input":{"file_path":"'"$p"'"}}'
    [ "$RC" -eq 0 ] && ok "allow $p" || bad "$p should allow (rc=$RC out=$OUT)"
  done

  echo "$label (case-insensitive patterns)"
  for p in "/repo/.CLAUDE/Settings.json" ".codex/HOOKS.JSON" "/repo/cargo.toml" "/repo/Pipfile.LOCK"; do
    run_hook "$HOOK" '{"tool_input":{"file_path":"'"$p"'"}}'
    [ "$RC" -eq 2 ] && ok "deny $p" || bad "$p should deny (rc=$RC out=$OUT)"
  done
  for p in "/repo/.vscode/Settings.json" "/repo/TSCONFIG.json.example" "/repo/TSCONFIG.JSON.EXAMPLE"; do
    run_hook "$HOOK" '{"tool_input":{"file_path":"'"$p"'"}}'
    [ "$RC" -eq 0 ] && ok "allow $p" || bad "$p should allow (rc=$RC out=$OUT)"
  done

  echo "$label (path iteration)"
  for f in "$HOOK" "$(dirname "$HOOK")/lib/profile.sh" "$REPO_ROOT/scripts/lib/protected.sh"; do
    ! grep -qF '<<' "$f" && ok "${f#"$REPO_ROOT"/} needs no temp file for redirection" || bad "${f#"$REPO_ROOT"/} uses a here-doc or here-string"
  done
  GLOBDIR="$(mktemp -d)"
  mkdir "$GLOBDIR/d"
  : >"$GLOBDIR/tsconfig.json"
  : >"$GLOBDIR/d/tsconfig.json"
  while IFS='|' read -r want target; do
    for shape in file_path apply_patch; do
      payload="$(jq -n --arg target "$target" --arg shape "$shape" '
        if $shape == "apply_patch"
        then {tool_name: $shape, tool_input: {command: "*** Begin Patch\n*** Add File: \($target)\n+x\n*** End Patch"}}
        else {tool_input: {file_path: $target}} end')"
      OUT="$(cd "$GLOBDIR" && printf '%s' "$payload" | bash "$HOOK" 2>&1)"
      RC=$?
      [ "$RC" -eq "$want" ] && ok "$shape '$target' is taken literally" || bad "$shape '$target' should exit $want (rc=$RC out=$OUT)"
    done
  done <<'CASES'
0|*
0|*/tsconfig.jso?
0|*/x
0|.env notes/x.ts
2|my app/.env
CASES
  rm -rf "$GLOBDIR"

  echo "$label (payload cwd)"
  while IFS='|' read -r want cwd target; do
    base_want="$want"
    for shape in file_path path notebook_path apply_patch Bash; do
      want="$base_want"
      reason=""
      [ "$want" -eq 0 ] || reason="is a protected"
      if [ "$shape" = Bash ] && [ "$want" -eq 0 ]; then
        want=2
        reason="$SHELL_PATCH_REASON"
      fi
      run_hook "$HOOK" "$(jq -n --argjson cwd "$cwd" --arg target "$target" --arg shape "$shape" '
        "*** Begin Patch\n*** Update File: \($target)\n@@\n-a\n+b\n*** End Patch" as $patch
        | {cwd: $cwd}
        + if $shape == "apply_patch" then {tool_name: $shape, tool_input: {command: $patch}}
          elif $shape == "Bash" then {tool_name: $shape, tool_input: {command: "apply_patch <<EOF\n\($patch)\nEOF"}}
          else {tool_input: {($shape): $target}} end')"
      { [ "$RC" -eq "$want" ] && [[ "$OUT" == *"$reason"* ]]; } && ok "$shape $target in cwd $cwd exits $want" || bad "$shape $target in cwd $cwd should exit $want with '$reason' (rc=$RC out=$OUT)"
    done
  done <<'CASES'
2|"/repo/.claude"|settings.json
2|"/repo/.codex"|hooks.json
2|"/repo/.git"|config
2|"/repo/.claude/hooks"|../settings.json
2|"/repo/src"|.env
0|"/repo/src"|settings.json
0|""|settings.json
0|123|settings.json
0|null|settings.json
0|"/repo/.claude"|../src/ok.ts
0|"/repo/.claude"|/repo/src/ok.ts
0|"/repo/.git/hooks"|/repo/src/ok.ts
CASES
  run_hook "$HOOK" '{"tool_input":{"file_path":"settings.json"}}'
  [ "$RC" -eq 0 ] && ok "allow settings.json without a cwd" || bad "absent cwd should allow (rc=$RC out=$OUT)"
  for payload in '{"cwd":"/repo/.git/hooks","tool_name":"Bash","tool_input":{"command":"pwd"}}' \
                 '{"cwd":"/repo/.git/hooks","tool_input":{"file_path":""}}'; do
    run_hook "$HOOK" "$payload"
    [ "$RC" -eq 0 ] && ok "allow pathless $payload" || bad "$payload should allow (rc=$RC out=$OUT)"
  done
  run_hook "$HOOK" '{"cwd":"/repo/.claude/hooks","tool_input":{"file_path":"../settings.json"}}'
  echo "$OUT" | grep -qF 'BLOCKED: ../settings.json is a protected' && ok "deny message keeps the original path" || bad "deny message should name the original path, out=$OUT"

  echo "$label (apply_patch through the shell)"
  while IFS= read -r encoded; do
    run_hook "$HOOK" '{"cwd":"/repo","tool_name":"Bash","tool_input":{"command":'"$encoded"'}}'
    { [ "$RC" -eq 2 ] && [ "$OUT" = "$SHELL_PATCH_REASON" ]; } && ok "deny shell $encoded" || bad "shell $encoded should deny (rc=$RC out=$OUT)"
  done <<'CASES'
"cd .claude && apply_patch <<'P'\n*** Begin Patch\n*** Update File: settings.json\n@@\n-a\n+b\n*** End Patch\nP"
"cd x; apply_patch < p.txt"
"cd x\napply_patch < p.txt"
"cd x &&\n  apply_patch < p.txt"
"pushd .claude && apply_patch < ../p.txt"
"(cd .claude && apply_patch < ../p.txt)"
"(apply_patch < p.txt)"
"echo $(apply_patch < p.txt)"
"echo `apply_patch < p.txt`"
"{ apply_patch < p.txt; }"
"cat p.txt | apply_patch"
"sleep 1 & apply_patch < p.txt"
"! apply_patch < p.txt"
"D=x; cd $D && apply_patch < p.txt"
"applypatch < p.txt"
"apply_patch \"$(cat p.txt)\""
"apply_patch < p.txt"
"apply_patch<p.txt"
"apply_patch"
"  apply_patch < p.txt"
"\tapply_patch < p.txt"
"FOO=1 apply_patch < p.txt"
"FOO='a b' BAR=\"c d\" apply_patch < p.txt"
"env A=1 apply_patch < p.txt"
"env -i apply_patch < p.txt"
"/usr/bin/env apply_patch < p.txt"
"command apply_patch < p.txt"
"exec apply_patch < p.txt"
"nohup apply_patch < p.txt"
"time apply_patch < p.txt"
"sudo apply_patch < p.txt"
"/usr/bin/apply_patch < p.txt"
"\"/usr/bin/apply_patch\" < p.txt"
"\"apply_patch\" < p.txt"
"'apply_patch' < p.txt"
"\\apply_patch < p.txt"
"apply_patch\\\n < p.txt"
"if apply_patch < p.txt; then ls; fi"
"if ls; then apply_patch < p.txt; fi"
"if ls; then pwd; else apply_patch < p.txt; fi"
"if ls; then pwd; elif apply_patch < p.txt; then pwd; fi"
"while apply_patch < p.txt; do ls; done"
"until apply_patch < p.txt; do ls; done"
"for p in *; do apply_patch < $p; done"
"case x in x) apply_patch < p.txt;; esac"
"apply_patch;ls"
"apply_patch&"
"apply_patch|cat"
"(apply_patch)"
"apply_patch>out"
"PATCH_2=x apply_patch < p.txt"
"/usr/bin/\"apply_patch\" < p.txt"
"\"'apply_patch'\" < p.txt"
"\\command apply_patch < p.txt"
"`apply_patch`"
"apply_patch(){ :; }"
"env -i A=1 apply_patch < p.txt"
"time -p apply_patch < p.txt"
"codex --codex-run-as-apply-patch x"
"/opt/bin/codex --codex-run-as-apply-patch x"
"cd x && \"codex\" '--codex-run-as-apply-patch' x"
"if ! apply_patch < p.txt; then ls; fi"
"if A=1 command apply_patch < p.txt; then ls; fi"
CASES
  while IFS= read -r encoded; do
    run_hook "$HOOK" '{"cwd":"/repo","tool_name":"Bash","tool_input":{"command":'"$encoded"'}}'
    { [ "$RC" -eq 0 ] && [ -z "$OUT" ]; } && ok "allow shell $encoded" || bad "shell $encoded should allow (rc=$RC out=$OUT)"
  done <<'CASES'
"grep -rn apply_patch ."
"git log --grep=apply_patch"
"cat apply_patch.md"
"ls"
"echo apply_patch"
"./apply_patch_notes.sh"
"apply_patch_notes < p.txt"
"apply_patch.md"
"cd docs && ls apply_patch"
"my_apply_patch < p.txt"
"make undo apply_patch"
"FOO=/usr/bin/apply_patch"
"cat<docs/apply_patch"
"A=1;grep apply_patch f"
"make re-do apply_patch"
"ls do/apply_patch"
"echo if apply_patch"
"grep 'while apply_patch' README.md"
"gh pr create --title x --body \"## notes\n- apply_patch fix\""
"git log \\\n  --grep apply_patch"
"grep -rn codex-run-as-apply-patch ."
"echo codex --codex-run-as-apply-patch"
"codex exec apply_patch"
CASES

  echo "$label (known limits, pinned as current behavior rather than desired: not seen)"
  while IFS= read -r encoded; do
    run_hook "$HOOK" '{"cwd":"/repo","tool_name":"Bash","tool_input":{"command":'"$encoded"'}}'
    { [ "$RC" -eq 0 ] && [ -z "$OUT" ]; } && ok "known limit, not seen: $encoded" || bad "known limit $encoded changed; update README too (rc=$RC out=$OUT)"
  done <<'CASES'
"bash -c 'apply_patch < p.txt'"
"eval 'apply_patch < p.txt'"
"xargs apply_patch < p.txt"
"apply_\"patch\" < p.txt"
"apply\u005fpatch < p.txt"
"\"env\" apply_patch < p.txt"
"\"/opt/my tools/apply_patch\" < p.txt"
"sudo -u root apply_patch < p.txt"
"timeout 5 apply_patch < p.txt"
"nice apply_patch < p.txt"
"stdbuf -o0 apply_patch < p.txt"
"setsid apply_patch < p.txt"
"builtin apply_patch < p.txt"
"coproc apply_patch < p.txt"
"<p.txt apply_patch"
CASES

  echo "$label (known limits, pinned as current behavior rather than desired: blocked needlessly)"
  while IFS= read -r encoded; do
    run_hook "$HOOK" '{"cwd":"/repo","tool_name":"Bash","tool_input":{"command":'"$encoded"'}}'
    { [ "$RC" -eq 2 ] && [ "$OUT" = "$SHELL_PATCH_REASON" ]; } && ok "known limit, blocked needlessly: $encoded" || bad "known limit $encoded changed; update README too (rc=$RC out=$OUT)"
  done <<'CASES'
"rg \"tool_name|apply_patch\""
"command -v apply_patch"
"git commit -m \"docs: x\napply_patch is blocked\""
"cat > notes.md <<'E'\napply_patch is blocked\nE"
CASES

  echo "$label (unreadable shell command)"
  for payload in '{"tool_name":"Bash","tool_input":{"command":["apply_patch","x"]}}' \
                 '{"tool_name":"Bash","tool_input":{"description":"apply_patch"}}' \
                 '{"tool_name":"Bash","tool_input":{"command":null,"description":"apply_patch"}}' \
                 '{"tool_name":"Bash","tool_input":"apply_patch"}' \
                 '{"tool_name":"Bash","tool_input":{"command":"apply_patch < p.txt"' \
                 '{"tool_name" : "Bash","tool_input":{"command":"codex --codex-run-as-apply-patch x"'; do
    run_hook "$HOOK" "$payload"
    { [ "$RC" -eq 2 ] && [ "$OUT" = "$SHELL_UNREADABLE_REASON" ]; } && ok "deny unreadable $payload" || bad "unreadable $payload should deny (rc=$RC out=$OUT)"
  done
  for payload in '{"tool_name":"Bash","tool_input":{"command":["ls"]}}' \
                 '{"tool_name":"Bash","tool_input":{}}' \
                 '{"tool_name":"Bash","tool_input":{"path":"/repo/a.ts"}}' \
                 '{"tool_name":"Bash","tool_input":{"command":"ls"' \
                 '{"tool_name":"Bash","tool_input":{"command":"","description":"apply_patch"}}' \
                 '{"tool_name":"Write","tool_input":{"file_path":"/repo/a.md","content":"apply_patch","meta":{"tool_name":"Bash"}}}' \
                 '{"tool_input":{"file_path":"/repo/a.md","content":"apply_patch","meta":{"tool_name":"Bash"}}}'; do
    run_hook "$HOOK" "$payload"
    { [ "$RC" -eq 0 ] && [ -z "$OUT" ]; } && ok "allow $payload" || bad "$payload should allow (rc=$RC out=$OUT)"
  done

  echo "$label (nested Bash tool_name)"
  for payload in '{"tool_name":"Write","tool_input":{"file_path":"/repo/.env","content":"x","meta":{"tool_name":"Bash"}}}' \
                 '{"tool_name":"Edit","tool_input":{"file_path":"/repo/tsconfig.json","old_string":"a","new_string":"b","tool_name":"Bash"}}' \
                 '{"tool_name":"NotebookEdit","tool_input":{"notebook_path":"/repo/tsconfig.json.ipynb","new_source":"x"},"extra":{"tool_name":"Bash"}}' \
                 '{"tool_name":"Write","tool_input":{"path":"/repo/.env","content":"x","meta":{"tool_name":"Bash"}}}'; do
    run_hook "$HOOK" "$payload"
    { [ "$RC" -eq 2 ] && [[ "$OUT" == *"is a protected"* ]]; } && ok "deny by path $payload" || bad "$payload should deny by path (rc=$RC out=$OUT)"
  done

  big="$(jq -n '{cwd: "/repo", tool_name: "Bash", tool_input: {command: (("echo a=1 b \"c\" /x/y -z; " * 8000) + "apply_patch < p.txt")}}')"
  run_hook "$HOOK" "$big"
  { [ "$RC" -eq 2 ] && [ "$OUT" = "$SHELL_PATCH_REASON" ]; } && ok "deny apply_patch at the end of a long command" || bad "long command should deny (rc=$RC out=${OUT:0:200})"

  run_hook "$HOOK" '{"tool_name":"Write","tool_input":{"file_path":"/repo/a.md","content":"apply_patch < p.txt"}}'
  [ "$RC" -eq 0 ] && ok "allow Write whose content calls apply_patch" || bad "Write content should not be judged as a command (rc=$RC out=$OUT)"
  run_hook "$HOOK" '{"tool_name":"Write","tool_input":{"file_path":"/repo/.env","content":"apply_patch < p.txt"}}'
  { [ "$RC" -eq 2 ] && [[ "$OUT" == *"is a protected"* ]]; } && ok "deny Write to .env whose content calls apply_patch" || bad "Write to .env should deny by path (rc=$RC out=$OUT)"
  run_hook "$HOOK" "$(jq -nc '{tool_name: "Write", tool_input: {file_path: "/repo/.env", content: "{\"tool_name\":\"Bash\"}"}}')"
  { [ "$RC" -eq 2 ] && [[ "$OUT" == *"is a protected"* ]]; } && ok "Bash tool_name quoted in content does not skip the path check" || bad "quoted tool_name should not skip the check (rc=$RC out=$OUT)"

  NOJQ="$(mktemp -d)"
  for tool in bash dirname cat tr; do ln -s "$(command -v "$tool")" "$NOJQ/$tool"; done
  OUT="$(printf '%s' '{"tool_input":{"file_path":"/repo/src/ok.ts"}}' | PATH="$NOJQ" bash "$HOOK" 2>&1)"
  RC=$?
  { [ "$RC" -eq 2 ] && echo "$OUT" | grep -q 'BLOCKED:.*jq'; } && ok "missing jq fails closed" || bad "missing jq should block, rc=$RC out=$OUT"
  for sep in ':' ': ' ' :' ' : ' '  :  ' $'\t:\t'; do
    OUT="$(printf '%s' '{"tool_name"'"$sep"'"Bash","tool_input":{"command":"ls"}}' | PATH="$NOJQ" bash "$HOOK" 2>&1)"
    RC=$?
    { [ "$RC" -eq 0 ] && [ -z "$OUT" ]; } && ok "missing jq allows an ordinary shell command (separator '$sep')" || bad "missing jq should allow ls with '$sep', rc=$RC out=$OUT"
  done
  for command in 'apply_patch < p.txt' 'applypatch < p.txt' 'cat <<E\n*** Begin Patch\nE' 'codex --codex-run-as-apply-patch x'; do
    OUT="$(printf '%s' '{"tool_name":"Bash","tool_input":{"command":"'"$command"'"}}' | PATH="$NOJQ" bash "$HOOK" 2>&1)"
    RC=$?
    { [ "$RC" -eq 2 ] && echo "$OUT" | grep -q 'BLOCKED:.*jq'; } && ok "missing jq blocks shell $command" || bad "missing jq should block $command, rc=$RC out=$OUT"
  done
  OUT="$(printf '%s' '{}' | HOOK_PROFILE=minimal PATH="$NOJQ" bash "$HOOK" 2>&1)"
  RC=$?
  [ "$RC" -eq 0 ] && ok "missing jq is ignored when the profile skips the hook" || bad "minimal should skip before the jq check, rc=$RC out=$OUT"
  rm -rf "$NOJQ"
done

echo "_normalize_path"
source "$REPO_ROOT/scripts/lib/protected.sh"
(shopt -u nocasematch; is_protected_path tsconfig.json; ! shopt -q nocasematch) && ok "nocasematch stays off" || bad "is_protected_path leaked nocasematch"
(shopt -s nocasematch; is_protected_path tsconfig.json; shopt -q nocasematch) && ok "nocasematch stays on" || bad "is_protected_path cleared nocasematch"
while IFS='|' read -r given want; do
  got="$(_normalize_path "$given")"
  [ "$got" = "$want" ] && ok "'$given' -> '$want'" || bad "'$given' should become '$want', got '$got'"
done <<'CASES'
|
a|a
a /.|a
./a|a
a//b/./c|a/b/c
/a//b/|/a/b
a/b/../c|a/c
a/../../b|../b
../../a|../../a
/../a|/a
a b/../c d|c d
*/x|*/x
CASES

echo "holds_protected_path"
while IFS= read -r p; do
  holds_protected_path "$p" && ok "'$p' holds protected files" || bad "'$p' should count as holding protected files"
done <<'CASES'
scripts
./scripts/
.
./
a/..
*
./*
.git
/abs/x/.git
.git/
/abs/x/.GIT
.claude
../.claude
/abs/x/.claude/hooks
.claude/hooks/lib/
.codex
.codex/hooks
x/.codex/hooks/lib
.cursor
.cursor/hooks
.cursor/hooks/lib
scripts/lib
/abs/x/scripts/lib
/home/u/.ssh
/home/u/.aws
.claude/hooks/*
.claude/hooks//*.sh
.claude/hooks/?.sh
/abs/x/.git/*
scripts/*
./scripts/*.sh
CASES
while IFS= read -r p; do
  holds_protected_path "$p" && bad "'$p' should not count as holding protected files" || ok "'$p' holds nothing protected"
done <<'CASES'

/abs/x/scripts
dist/scripts
/tmp/work
.github
.gitignore
node_modules
dist
dist/*
hooks
src/lib
my.claude
.claude/skills
*.md
./*.md
a/../*.md
/*
.claude/skills/*.md
/tmp/work/*
/abs/x/scripts/*
CASES
(cd "$REPO_ROOT" && ! holds_protected_path 'README*') && ok "a glob is taken literally" || bad "a glob should be taken literally"
for p in scripts . .claude .claude/hooks /home/u/.ssh; do
  is_protected_path "$p" && bad "is_protected_path should not cover the folder '$p'" || ok "is_protected_path leaves the folder '$p' alone"
done

# ---------------------------------------------------------------------------
# Fail-closed on a missing shared lib (ADR 0008 B): copy each hook + its
# lib/profile.sh into an isolated temp dir WITHOUT scripts/lib/protected.sh,
# so the relative `source .../scripts/lib/protected.sh` in the hook resolves
# to nothing. A benign, otherwise-allowed path must still be BLOCKED (exit 2)
# instead of silently falling through to "allow" — the guard's only job is
# refusing writes, so an unloadable classification lib must fail closed.
echo "fail-closed: shared lib missing"
for HOOK in "${HOOKS[@]}"; do
  label="${HOOK#"$REPO_ROOT"/}"
  rel="${HOOK#"$REPO_ROOT"/}" # e.g. .claude/hooks/protect-config.sh — kept at
                               # the same depth as the real repo so the hook's
                               # own "../../scripts/lib/..." relative source
                               # resolves under $FIXTURE, not above it.
  hook_dir="$(dirname "$rel")" # .claude/hooks

  FIXTURE="$(mktemp -d)"
  mkdir -p "$FIXTURE/$hook_dir/lib"
  cp "$HOOK" "$FIXTURE/$rel"
  cp "$REPO_ROOT/$hook_dir/lib/profile.sh" "$FIXTURE/$hook_dir/lib/profile.sh"
  # Deliberately no scripts/lib/protected.sh under $FIXTURE.

  OUT="$(printf '%s' '{"tool_input":{"file_path":"/repo/src/ok.ts"}}' | bash "$FIXTURE/$rel" 2>&1)"
  RC=$?
  [ "$RC" -eq 2 ] && ok "$label: missing shared lib fails closed (exit 2)" || bad "$label: missing shared lib should block, rc=$RC out=$OUT"
  OUT="$(printf '%s' '{"tool_name":"Bash","tool_input":{"command":"ls"}}' | bash "$FIXTURE/$rel" 2>&1)"
  RC=$?
  [ "$RC" -eq 2 ] && ok "$label: missing shared lib blocks shell commands too" || bad "$label: missing shared lib should block ls, rc=$RC out=$OUT"
  rm -rf "$FIXTURE"
done

echo
echo "----------------------------------------"
echo "PASS=$PASS  FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
