#!/usr/bin/env bash
# The Claude Code worktree guard (hooks/block-main-repo-edits.py), fed the
# PreToolUse JSON Claude Code sends. Exit 2 = blocked, 0 = allowed.
# Builds a throwaway repo with two linked worktrees; needs git and python3.
# Run: ./test/hook-guard.sh
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
HOOK="$HERE/../hooks/block-main-repo-edits.py"
WORK="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "$WORK"' EXIT
PASS=0; FAIL=0

export GIT_CONFIG_GLOBAL="$WORK/gitconfig" GIT_CONFIG_NOSYSTEM=1
git config --global user.name t
git config --global user.email t@example.com

MAIN="$WORK/repo"
git init -q "$MAIN"
echo x > "$MAIN/a.txt"
git -C "$MAIN" add -A
git -C "$MAIN" commit -qm init
WT="$MAIN/.dork/worktrees/3001"; SIB="$MAIN/.dork/worktrees/3002"; OUT="$WORK/outside-wt"
git -C "$MAIN" worktree add -q "$WT" -b t/3001
git -C "$MAIN" worktree add -q "$SIB" -b t/3002
git -C "$MAIN" worktree add -q "$OUT" -b t/outside
ln -s "$MAIN" "$WORK/link-to-main"
ln -s "$MAIN/a.txt" "$WT/link-to-main-file"

# payload <cwd> <key> <path> : the JSON for one tool call
payload() {
  python3 -c 'import json,sys; print(json.dumps({"hook_event_name":"PreToolUse","tool_name":"Edit","cwd":sys.argv[1],"tool_input":{sys.argv[2]:sys.argv[3]}}))' "$@"
}
# expect <rc> <name> <stdin>
expect() {
  local want="$1" name="$2" got=0
  printf '%s' "$3" | python3 "$HOOK" >/dev/null 2>"$WORK/err" || got=$?
  if [[ "$got" == "$want" ]]; then
    PASS=$((PASS + 1)); echo "ok   $name"
  else
    FAIL=$((FAIL + 1)); echo "FAIL $name (exit $got, want $want)"; sed 's/^/  /' "$WORK/err"
  fi
}

expect 0 "edit inside the active worktree"          "$(payload "$WT" file_path "$WT/a.txt")"
expect 0 "new file inside the active worktree"      "$(payload "$WT" file_path "$WT/new/dir/b.txt")"
expect 0 "relative path resolves against cwd"       "$(payload "$WT" file_path "a.txt")"
expect 0 "edit outside the repo entirely"           "$(payload "$WT" file_path "$WORK/elsewhere.txt")"
expect 0 "session in the main checkout is unguarded" "$(payload "$MAIN" file_path "$MAIN/a.txt")"
expect 2 "edit in the main checkout"                "$(payload "$WT" file_path "$MAIN/a.txt")"
expect 2 "notebook edit in the main checkout"       "$(payload "$WT" notebook_path "$MAIN/n.ipynb")"
expect 2 "edit in a sibling worktree"               "$(payload "$WT" file_path "$SIB/a.txt")"
expect 2 "edit in a worktree kept outside the repo" "$(payload "$WT" file_path "$OUT/a.txt")"
expect 2 "../ traversal out of the worktree"        "$(payload "$WT" file_path "$WT/../../../a.txt")"
expect 2 "relative traversal out of the worktree"   "$(payload "$WT" file_path "../../../a.txt")"
expect 2 "main checkout reached through a symlink"  "$(payload "$WT" file_path "$WORK/link-to-main/a.txt")"
expect 2 "symlink inside the worktree pointing at the main checkout" "$(payload "$WT" file_path "$WT/link-to-main-file")"
if grep -q "remap to:  $WT/a.txt" "$WORK/err"; then
  PASS=$((PASS + 1)); echo "ok   block message names the path to use instead"
else
  FAIL=$((FAIL + 1)); echo "FAIL block message names the path to use instead"; sed 's/^/  /' "$WORK/err"
fi

# Malformed input fails open: the guard prevents mistakes, it must never
# wedge every edit because of a payload it does not understand.
expect 0 "empty stdin"                 ""
expect 0 "not JSON"                    "{ nope"
expect 0 "JSON that is not an object"  '["a"]'
expect 0 "tool_input is not an object" '{"cwd":"'"$WT"'","tool_input":"x"}'
expect 0 "file_path is not a string"   '{"cwd":"'"$WT"'","tool_input":{"file_path":7}}'
expect 0 "no path at all (e.g. Bash)"  '{"cwd":"'"$WT"'","tool_input":{"command":"ls"}}'
expect 0 "cwd is not a git repo"       "$(payload "$WORK" file_path "$MAIN/a.txt")"

echo "$PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
