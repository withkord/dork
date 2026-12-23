#!/usr/bin/env bash
# One command that verifies the repo: `npm test` (or ./test/run.sh).
#
#   1. bash -n on every shell script, py_compile on the hook
#   2. shellcheck on every shell script (skipped with a notice if it is not
#      installed; DORK_TEST_STRICT=1 makes that a failure)
#   3. the offline tests - throwaway repos under a temp dir, no network
#   4. test/db-catchup.sh, only when docker is reachable (it starts a
#      throwaway Postgres container); DORK_TEST_SKIP_DOCKER=1 skips it
set -uo pipefail

cd "$(dirname "$0")/.." || exit 1
SCRIPTS=(bin/dork bin/dork-db install.sh test/*.sh)
FAILED=()
SKIPPED=()

step() {   # step <name> <command...>
  local name="$1"; shift
  printf '\n=== %s\n' "$name"
  if "$@"; then echo "--- ok: $name"; else echo "--- FAILED: $name"; FAILED+=("$name"); fi
}
syntax() {
  local f rc=0
  for f in "${SCRIPTS[@]}"; do bash -n "$f" || rc=1; done
  python3 -c 'import sys; compile(open(sys.argv[1]).read(), sys.argv[1], "exec")' hooks/block-main-repo-edits.py || rc=1
  python3 -c 'import json,sys; json.load(open(sys.argv[1]))' claude/permissions.json || rc=1
  return "$rc"
}
version_in_step() {   # package.json and bin/dork must agree before a publish
  local v
  v="$(sed -n 's/^[[:space:]]*"version":[[:space:]]*"\([^"]*\)".*/\1/p' package.json | head -1)"
  grep -q "^DORK_VERSION=\"$v\"$" bin/dork || { echo "package.json version $v != DORK_VERSION in bin/dork" >&2; return 1; }
}

step "syntax (bash -n, python, json)" syntax
step "version: package.json == DORK_VERSION" version_in_step
if command -v shellcheck >/dev/null 2>&1; then
  step "shellcheck" shellcheck "${SCRIPTS[@]}"
elif [[ -n "${DORK_TEST_STRICT:-}" ]]; then
  echo "shellcheck not installed"; FAILED+=("shellcheck (not installed)")
else
  SKIPPED+=("shellcheck (not installed: brew install shellcheck / apt install shellcheck)")
fi

for t in install-detect hook-guard installer worktree-lifecycle db-report; do
  step "test/$t.sh" bash "test/$t.sh"
done

if [[ -n "${DORK_TEST_SKIP_DOCKER:-}" ]]; then
  SKIPPED+=("test/db-catchup.sh (DORK_TEST_SKIP_DOCKER set)")
elif docker info >/dev/null 2>&1; then
  step "test/db-catchup.sh" bash test/db-catchup.sh
else
  SKIPPED+=("test/db-catchup.sh (docker not reachable)")
fi

echo
[[ ${#SKIPPED[@]} -eq 0 ]] || printf 'skipped: %s\n' "${SKIPPED[@]}"
if [[ ${#FAILED[@]} -gt 0 ]]; then
  printf 'FAILED: %s\n' "${FAILED[@]}"
  exit 1
fi
echo "all checks passed"
