#!/usr/bin/env bash
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RULESET="$REPO_ROOT/.github/rulesets/main.json"
WORKFLOW="$REPO_ROOT/.github/workflows/ci.yml"

PASS=0
FAIL=0
ok()  { printf '  \033[32mPASS\033[0m %s\n' "$1"; PASS=$((PASS + 1)); }
bad() { printf '  \033[31mFAIL\033[0m %s\n' "$1"; FAIL=$((FAIL + 1)); }

job_names() {
  awk '
    /^[^ #]/ { in_jobs = ($0 ~ /^jobs:/) }
    in_jobs && /^    name:/ {
      sub(/^    name:[ ]*/, ""); sub(/[ ]+#.*$/, ""); sub(/[ ]+$/, "")
      gsub(/^["\047]|["\047]$/, "")
      print
    }
  ' "$WORKFLOW"
}

echo "ruleset"
jq -e 'type == "object"' "$RULESET" >/dev/null 2>&1 && ok "the JSON can be read" || bad "the JSON cannot be read"
jq -e '.enforcement == "active"' "$RULESET" >/dev/null 2>&1 && ok "it is active" || bad "it is not active"
jq -e '.bypass_actors == []' "$RULESET" >/dev/null 2>&1 && ok "nobody can bypass it" || bad "bypass_actors is not an empty list"
for rule in deletion non_fast_forward pull_request required_status_checks; do
  jq -e --arg rule "$rule" 'any(.rules[]; .type == $rule)' "$RULESET" >/dev/null 2>&1 \
    && ok "has the rule $rule" || bad "the rule $rule is missing"
done

echo "required checks are CI jobs"
names="$(job_names)"
[ -n "$names" ] && ok "job names were read" || bad "no job name was read from $WORKFLOW"
checked=0
while IFS= read -r context; do
  [ -n "$context" ] || continue
  checked=$((checked + 1))
  grep -Fxq -- "$context" <<<"$names" && ok "$context is a job" || bad "$context is not the name of a job in $WORKFLOW"
done < <(jq -r '.rules[] | select(.type == "required_status_checks") | .parameters.required_status_checks[].context' "$RULESET" 2>/dev/null)
[ "$checked" -ge 1 ] && ok "$checked required checks compared" || bad "no required check was compared"

echo
echo "----------------------------------------"
echo "PASS=$PASS  FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
