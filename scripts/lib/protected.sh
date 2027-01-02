#!/usr/bin/env bash
# Shared protected-path CLASSIFICATION logic. Single source of truth for
# PROTECTED_PATTERNS and the path-classification functions, consumed by all
# three harnesses (.claude, .codex, .cursor). Response SHAPING (deny JSON vs.
# exit-2/stderr, etc.) is intentionally NOT here — it stays per-harness because
# each tool's hook contract differs (see .claude/hooks/protect-config.sh,
# .codex/hooks/protect-config.sh, .cursor/hooks/lib/protected.sh).
#
# Two notions of "protected":
#   - is_protected_path : config integrity + secrets. Used to block WRITES
#     (editing tsconfig/lockfiles/.env etc. is refused).
#   - is_secret_path    : secrets only. Used to block READS and shell access —
#     reading tsconfig.json is legitimate, reading .env is a leak.

# Config/integrity files whose EDIT we refuse (case-insensitive
# substring match on full path).
PROTECTED_PATTERNS=(
  ".eslintrc"
  "eslint.config"
  "biome.json"
  "tsconfig.json"
  "tsconfig.base.json"
  "pyproject.toml"
  "lefthook.yml"
  ".prettierrc"
  ".golangci.yml"
  "Cargo.toml"
  ".swiftlint.yml"
  ".pre-commit-config.yaml"
  "pnpm-lock.yaml"
  "package-lock.json"
  "yarn.lock"
  "Cargo.lock"
  "poetry.lock"
  "Pipfile.lock"
  "Gemfile.lock"
  "go.sum"
  ".node-version"
  ".python-version"
  ".ruby-version"
  ".tool-versions"
  ".git/"
  # Guard self-protection (ADR 0008 (f)): refuse edits to the guard's own
  # files so a single edit can't neuter every write-protection check. These
  # are substring matches, so each pattern covers all three harnesses' copies
  # in one line (e.g. "protect-config.sh" matches .claude/, .codex/, AND
  # .cursor/hooks/protect-config.sh) plus the shared lib itself.
  "lib/protected.sh"
  "protect-config.sh"
  "stop-check.sh"
  "scripts/check.sh"
  "scripts/verify.sh"
  "scripts/check-push.sh"
  "scripts/lib/merge-approver.sh"
  ".claude/merge-approver.conf"
  "tasks/reference/private-names.txt"
  "verify-gate.sh"
  # ADR 0009 (self-protection perimeter): the rest of the hook perimeter --
  # every remaining hook script, the shared profile-gating lib, and the
  # hook-WIRING files (.claude/settings.json, .cursor/hooks.json,
  # .codex/hooks.json) that decide which scripts run at all. A single
  # unguarded edit to any of these is equally a persistence/neutering path
  # as editing protect-config.sh itself: e.g. rewriting .claude/settings.json
  # to drop the PreToolUse entry disables every guard without touching a
  # single guard file. ".claude/settings.json", ".codex/hooks.json", and
  # ".cursor/hooks.json" are all FULL relative paths, not bare
  # "settings.json" / "hooks.json" substrings, so this does not over-match
  # unrelated files a downstream project might have (e.g. a
  # .vscode/settings.json, or some unrelated tool's own hooks.json outside
  # .codex/ and .cursor/) -- verified against this repo's tree at the time
  # this was added; re-check if a new settings.json- or hooks.json-named
  # file is introduced elsewhere in the repo.
  "worktree-setup.sh"
  "post-lint.sh"
  "protect-read.sh"
  "protect-shell.sh"
  "enforce-model.sh"
  "lib/profile.sh"
  "context-checkpoint.mjs"
  "git-guard.sh"
  "grok-worker.sh"
  "shell-scan.sh"
  ".codex/hooks.json"
  ".cursor/hooks.json"
  ".claude/settings.json"
  ".claude/settings.local.json"
  ".codex/config.toml"
  "lefthook-local.yml"
)

PROTECTED_FOLDERS=(
  ".git"
  ".claude"
  ".claude/hooks"
  ".claude/hooks/lib"
  ".codex"
  ".codex/hooks"
  ".codex/hooks/lib"
  ".cursor"
  ".cursor/hooks"
  ".cursor/hooks/lib"
  "scripts/lib"
  ".ssh"
  ".aws"
)

# Normalize a path so trivial variants can't dodge the basename and pattern
# checks: strip trailing slashes (".env/") and trailing whitespace (".env "),
# then lexically fold repeated slashes, "." and ".." segments.
_normalize_path() { # $1=path -> echoes normalized
  local rest root="" out="" seg
  rest="$(_strip_path_tail "$1")"
  [ -z "$rest" ] && return 0
  case "$rest" in /*) root="/" ;; esac
  while [ -n "$rest" ]; do
    seg="${rest%%/*}"
    case "$rest" in
      */*) rest="${rest#*/}" ;;
      *) rest="" ;;
    esac
    case "$seg" in
      '' | .) ;;
      ..)
        case "$out" in
          '') if [ -z "$root" ]; then out=".."; fi ;;
          .. | */..) out="$out/.." ;;
          */*) out="${out%/*}" ;;
          *) out="" ;;
        esac
        ;;
      *) out="${out:+$out/}$seg" ;;
    esac
  done
  out="$root$out"
  _strip_path_tail "${out:-.}"
}

_strip_path_tail() {
  local fp="$1" prev=""
  while [ "$fp" != "$prev" ]; do
    prev="$fp"
    fp="${fp%/}"
    fp="${fp%"${fp##*[![:space:]]}"}"
  done
  printf '%s' "$fp"
}

# True (0) if the basename is a secret env file: .env or .env.* EXCEPT
# .env.example. Case-insensitive (macOS APFS resolves .ENV to .env).
_is_env_secret() { # $1=lowercased basename
  local b="$1"
  [ "$b" = ".env.example" ] && return 1
  [ "$b" = ".env" ] && return 0
  [ "${b#.env.}" != "$b" ] && return 0
  return 1
}

# True (0) if reading/exposing this path leaks a secret.
is_secret_path() { # $1=path
  local fp fp_lc base_lc
  fp="$(_normalize_path "$1")"
  [ -z "$fp" ] && return 1
  fp_lc="$(printf '%s' "$fp" | tr '[:upper:]' '[:lower:]')"
  base_lc="${fp_lc##*/}"

  _is_env_secret "$base_lc" && return 0

  # Cloud/SSH credential material identified by directory + name (bare
  # "credentials" is intentionally NOT matched — it is a common non-file word).
  # Both the anchored (leading dir, e.g. "/home/u/.aws/credentials") and bare
  # relative (e.g. ".aws/credentials") forms are matched — a relative reference
  # has no leading "/" for "*/..." to catch.
  case "$fp_lc" in
    .aws/credentials | */.aws/credentials | \
    .aws/credentials.* | */.aws/credentials.* | \
    .ssh/id_* | */.ssh/id_*) return 0 ;;
  esac

  case "$base_lc" in
    *.pem | *.key | *.p8 | *.p12 | *.pfx | id_rsa | id_ed25519 | id_ecdsa | \
    credentials.json | .pgpass | .netrc | .npmrc) return 0 ;;
  esac
  return 1
}

# True (0) if editing this path must be refused (config integrity OR secret).
is_protected_path() { # $1=path
  local fp base base_lc pattern nocase=off rc=1
  fp="$(_normalize_path "$1")"
  [ -z "$fp" ] && return 1
  base="${fp##*/}"
  base_lc="$(printf '%s' "$base" | tr '[:upper:]' '[:lower:]')"

  # Secrets first, before the template suffixes below can exempt them.
  is_secret_path "$fp" && return 0

  # Generic safe-to-share template suffixes for non-env config.
  case "$base_lc" in
    *.example | *.sample | *.template) return 1 ;;
  esac

  if shopt -q nocasematch; then nocase=on; fi
  shopt -s nocasematch
  for pattern in "${PROTECTED_PATTERNS[@]}"; do
    case "$fp" in
      *"$pattern"*) rc=0; break ;;
    esac
  done
  [ "$nocase" = on ] || shopt -u nocasematch
  return "$rc"
}

holds_protected_path() {
  local fp folder
  fp="$(_normalize_path "$1" | tr '[:upper:]' '[:lower:]')"
  case "$fp" in
    */*)
      case "${fp##*/}" in *[*?]*) fp="${fp%/*}" ;; esac
      ;;
  esac
  case "$fp" in
    '') return 1 ;;
    scripts | . | .. | */.. | '*') return 0 ;;
  esac
  for folder in "${PROTECTED_FOLDERS[@]}"; do
    case "$fp" in
      "$folder" | */"$folder") return 0 ;;
    esac
  done
  return 1
}
