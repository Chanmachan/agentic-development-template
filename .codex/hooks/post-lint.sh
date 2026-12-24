#!/usr/bin/env bash
set -euo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/lib/profile.sh"
hook_profile_skip post-lint

input="$(cat)"
files="$(jq -r '
  def patch_ops:
    reduce split("\n")[] as $raw ({update: false, ops: []};
      (if .update then $raw else ($raw | sub("^\\s+"; "")) end | sub("\\s+$"; "")) as $line
      | ($line | capture("^\\*\\*\\* (?<op>Add File|Delete File|Update File): (?<path>.+)$") // null) as $header
      | if $header then .update = ($header.op == "Update File") | .ops += [$header]
        elif .update and ($line | startswith("*** Move to: ")) then .ops += [{op: "Move to", path: $line[13:]}]
        else . end
    ) | .ops;
  if .tool_name == "apply_patch" then
    (.tool_input.command | strings | patch_ops) as $ops
    | range($ops | length) as $i
    | $ops[$i]
    | select(.op != "Delete File")
    | select((.op == "Update File" and $ops[$i + 1].op == "Move to") | not)
    | .path
  else
    .tool_input.file_path // .tool_input.path // empty
  end
' <<< "$input")"
[ -z "$files" ] && exit 0

base="$(jq -r '.cwd // empty' <<< "$input")"
[ -d "$base" ] || base="$PWD"
repo_root="$(git rev-parse --show-toplevel 2>/dev/null || true)"
diag=""

# Skip files that resolve outside this repo (e.g. scratchpad/session temp
# dirs). Compare physical paths: `git rev-parse --show-toplevel` resolves
# symlinks, so the file's directory (`cd -P`: physical traversal, a logical
# `cd` would let `in-repo-link/../` escape undetected) and any symlinked
# final component (readlink loop) must be resolved the same way — otherwise
# macOS's /var -> /private/var symlink makes in-repo files look "outside",
# and an in-repo symlink to an outside file would look "inside". Relative
# paths resolve against the payload's cwd (the hook's own cwd when that is not
# a directory), so `../escape.ts`-style paths are caught too. Unresolvable
# paths fail closed (skip): a missing directory can't be linted, and a final
# component still symlinked after the hop bound (long chain / cycle) has an
# unknown true target that must not be linted under its in-repo name.
lint_file() {
  local file="$1" real_dir real_file hops target file_diag=""
  case "$file" in
    /*) ;;
    *) file="$base/$file" ;;
  esac

  if [ -n "$repo_root" ]; then
    real_dir="$(cd -P "$(dirname -- "$file")" 2>/dev/null && pwd -P)" || real_dir=""
    [ -z "$real_dir" ] && return 0
    real_file="$real_dir/$(basename -- "$file")"
    hops=0
    while [ -L "$real_file" ] && [ "$hops" -lt 8 ]; do
      target="$(readlink "$real_file")" || break
      case "$target" in
        /*) ;;
        *) target="$(dirname -- "$real_file")/$target" ;;
      esac
      real_dir="$(cd -P "$(dirname -- "$target")" 2>/dev/null && pwd -P)" || real_dir=""
      [ -z "$real_dir" ] && return 0
      real_file="$real_dir/$(basename -- "$target")"
      hops=$((hops + 1))
    done
    [ -L "$real_file" ] && return 0
    # A final `.`/`..` component is a directory reference, never a lintable
    # file — and "$repo_root/.." would string-prefix-match "$repo_root"/* while
    # physically resolving to a parent (potentially outside), so skip it.
    case "$(basename -- "$real_file")" in .|..) return 0 ;; esac
    case "$real_file" in
      "$repo_root"/*) ;;
      *) return 0 ;;
    esac
  fi

  case "$file" in
    # -------------------------------------------------------
    # TypeScript / JavaScript (enabled by default)
    # Requires: biome, oxlint
    #   npm install -D @biomejs/biome oxlint
    # -------------------------------------------------------
    *.ts|*.tsx|*.js|*.jsx)
      if ! command -v biome &>/dev/null; then
        echo "ERROR: biome is not installed. Run: npm install -D @biomejs/biome" >&2
        exit 1
      fi
      if ! command -v oxlint &>/dev/null; then
        echo "ERROR: oxlint is not installed. Run: npm install -D oxlint" >&2
        exit 1
      fi
      biome format --write "$file" >/dev/null 2>&1 || true
      oxlint --fix "$file" >/dev/null 2>&1 || true
      file_diag="$(oxlint "$file" 2>&1 | head -20 || true)"
      ;;

    # -------------------------------------------------------
    # Python (uncomment to enable)
    # Requires: ruff
    #   pip install ruff
    # -------------------------------------------------------
    # *.py)
    #   if ! command -v ruff &>/dev/null; then
    #     echo "ERROR: ruff is not installed. Run: pip install ruff" >&2
    #     exit 1
    #   fi
    #   ruff format "$file" >/dev/null 2>&1 || true
    #   ruff check --fix "$file" >/dev/null 2>&1 || true
    #   file_diag="$(ruff check "$file" 2>&1 | head -20 || true)"
    #   ;;

    # -------------------------------------------------------
    # Go (uncomment to enable)
    # Requires: gofumpt, golangci-lint
    #   brew install gofumpt golangci-lint
    # -------------------------------------------------------
    # *.go)
    #   if ! command -v gofumpt &>/dev/null; then
    #     echo "ERROR: gofumpt is not installed. Run: brew install gofumpt" >&2
    #     exit 1
    #   fi
    #   gofumpt -w "$file" >/dev/null 2>&1 || true
    #   file_diag="$(golangci-lint run "$file" 2>&1 | head -20 || true)"
    #   ;;

    # -------------------------------------------------------
    # Rust (uncomment to enable)
    # Requires: rustfmt, cargo (via rustup)
    #   curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh
    # -------------------------------------------------------
    # *.rs)
    #   rustfmt "$file" >/dev/null 2>&1 || true
    #   file_diag="$(cargo clippy 2>&1 | head -20 || true)"
    #   ;;

    *) return 0 ;;
  esac

  [ -z "$file_diag" ] || diag="${diag:+$diag$'\n'}$file_diag"
}

while IFS= read -r file; do
  [ -z "$file" ] || lint_file "$file" </dev/null
done <<< "$files"

if [ -n "$diag" ]; then
  jq -Rn --arg msg "$diag" '{
    hookSpecificOutput: {
      hookEventName: "PostToolUse",
      additionalContext: $msg
    }
  }'
fi