#!/usr/bin/env bash
# The worktree lifecycle end to end - init, new, sync, pr, kill - against a
# throwaway repo whose `origin` is a local bare repo. No terminal is split and
# no agent is launched: DORK_TERMINAL=none, the agent command is `true`, and
# gh / osascript / tmux are stubs that only record how they were called.
# Needs git and python3 (lsof for the dev-server check). Run:
#   ./test/worktree-lifecycle.sh
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
DORK="$(cd "$HERE/../bin" && pwd)/dork"
WORK="$(cd "$(mktemp -d)" && pwd -P)"
SERVER_PID=""
cleanup() {
  [[ -n "$SERVER_PID" ]] && kill -9 "$SERVER_PID" 2>/dev/null
  rm -rf "$WORK"
}
trap cleanup EXIT
PASS=0; FAIL=0

# Hermetic git: no user/system config, so a personal dork.agent or
# dork.branch-prefix cannot leak in.
export GIT_CONFIG_GLOBAL="$WORK/gitconfig" GIT_CONFIG_NOSYSTEM=1
git config --global user.name t
git config --global user.email t@example.com
git config --global init.defaultBranch main
unset TMUX TERM_PROGRAM DORK_TERMINAL DORK_AGENT DORK_WORKTREE_DIR 2>/dev/null || true

# Stubs: record the call, do nothing real.
mkdir -p "$WORK/bin"
cat > "$WORK/bin/gh" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$WORK/gh.log"
case "\$1 \$2" in
  "pr create") echo "https://example.invalid/pr/1" ;;
  "pr list")   ;;
esac
EOF
cat > "$WORK/bin/open" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$WORK/open.log"
EOF
cat > "$WORK/bin/osascript" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$2" >> "$WORK/osascript.log"
EOF
cat > "$WORK/bin/tmux" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$WORK/tmux.log"
case "\$1" in display-message|split-window) echo "%1" ;; esac
EOF
chmod +x "$WORK/bin/"*
export PATH="$WORK/bin:$PATH"

ok()   { PASS=$((PASS + 1)); echo "ok   $1"; }
fail() { FAIL=$((FAIL + 1)); echo "FAIL $1"; shift; [[ $# -eq 0 ]] || printf '  %s\n' "$@"; }
check() {   # check <name> <command...> : passes when the command succeeds
  local name="$1"; shift
  if "$@" >/dev/null 2>&1; then ok "$name"; else fail "$name" "failed: $*"; fi
}
refute() {
  local name="$1"; shift
  if "$@" >/dev/null 2>&1; then fail "$name" "unexpectedly succeeded: $*"; else ok "$name"; fi
}
has() { grep -qF -- "$2" <<<"$1"; }
dork() { "${BASH:-bash}" "$DORK" "$@"; }

BASE=47311; MAX=47314

# new_repo <name> : a repo with one commit on main, pushed to a bare origin
new_repo() {
  local dir="$WORK/$1"
  git init -q --bare "$WORK/$1-origin.git"
  git init -q "$dir"
  git -C "$dir" remote add origin "$WORK/$1-origin.git"
  echo one > "$dir/a.txt"
  cat > "$dir/.dork.sh" <<EOF
DORK_TERMINAL=none
DORK_AGENT_CMD='true'
DORK_BASE_PORT=$BASE
DORK_MAX_PORT=$MAX
EOF
  git -C "$dir" config dork.branch-prefix t
  git -C "$dir" add -A
  git -C "$dir" commit -qm init
  git -C "$dir" push -q -u origin main
  echo "$dir"
}

# --- version / help --------------------------------------------------------
check  "version prints" dork version
check  "help exits 0" dork help
refute "no command exits non-zero" dork

# --- init ------------------------------------------------------------------
I="$(new_repo init-flow)"
cd "$I"
out="$(dork init --no-permissions 2>&1)"
check "init wires the guard hook" grep -q block-main-repo-edits .claude/settings.json
check "init installs the hook file" cmp -s "$HERE/../hooks/block-main-repo-edits.py" .claude/hooks/block-main-repo-edits.py
check "init gitignores the worktree dir" grep -qxF ".dork/worktrees/" .gitignore
check "init leaves an existing .dork.sh alone" grep -q "DORK_BASE_PORT=$BASE" .dork.sh
out="$(dork init --no-permissions 2>&1)"
if has "$out" "Already set up"; then ok "init is idempotent"; else fail "init is idempotent" "$out"; fi
out="$(dork init --permissions 2>&1)"
check "init --permissions merges deny rules" grep -q 'git push' .claude/settings.json
check "settings.json is still valid JSON" python3 -c 'import json,sys; json.load(open(".claude/settings.json"))'
echo '{ not json' > .claude/settings.json
out="$(dork init --permissions 2>&1 || true)"
if has "$out" "not valid JSON" && [[ "$(cat .claude/settings.json)" == '{ not json' ]]; then
  ok "a broken settings.json is reported and left untouched"
else
  fail "a broken settings.json is reported and left untouched" "$out"
fi

# --- new -------------------------------------------------------------------
R="$(new_repo main-flow)"
cd "$R"
out="$(dork new 2>&1)"
WT="$R/.dork/worktrees/$BASE"
check "new creates the worktree" test -d "$WT"
check "new records the port" grep -qx "$BASE" "$WT/.worktree-port"
check "new creates the branch <prefix>/<port>" git -C "$R" rev-parse --verify -q "t/$BASE"
if has "$out" "Starting claude: true"; then ok "new launches the (stubbed) agent"; else fail "new launches the (stubbed) agent" "$out"; fi
dork new >/dev/null 2>&1
check "a second new takes the next port" test -d "$R/.dork/worktrees/$((BASE + 1))"

# --- sync ------------------------------------------------------------------
# Trunk moves on origin; one worktree has nothing (fast-forward), the other
# has an unpushed commit (rebase).
git clone -q "$WORK/main-flow-origin.git" "$WORK/other"
(cd "$WORK/other" && echo two >> a.txt && git commit -qam "trunk moves" && git push -q origin main)
(cd "$R/.dork/worktrees/$((BASE + 1))" && echo local > b.txt && git add b.txt && git commit -qm "local work")
out="$(dork sync all 2>&1)" || fail "sync all exits 0" "$out"
TRUNK="$(git -C "$WORK/other" rev-parse HEAD)"
if [[ "$(git -C "$WT" rev-parse HEAD)" == "$TRUNK" ]]; then ok "sync fast-forwards an idle worktree"; else fail "sync fast-forwards an idle worktree" "$out"; fi
if [[ "$(git -C "$R/.dork/worktrees/$((BASE + 1))" rev-parse HEAD~1)" == "$TRUNK" ]]; then
  ok "sync rebases unpushed work onto the trunk"
else
  fail "sync rebases unpushed work onto the trunk" "$out"
fi
refute "sync refuses a path-traversal id" dork sync ../..

# --- pr --------------------------------------------------------------------
: > "$WORK/gh.log"
(cd "$R/.dork/worktrees/$((BASE + 1))" && echo more >> b.txt && dork pr Fix the thing >/dev/null 2>&1) || fail "pr exits 0"
check "pr pushes the branch to origin" git -C "$WORK/main-flow-origin.git" rev-parse --verify -q "t/$((BASE + 1))"
if [[ "$(git -C "$R/.dork/worktrees/$((BASE + 1))" log -1 --format=%s)" == "Fix the thing" ]]; then
  ok "pr commits pending changes under the whole title"
else
  fail "pr commits pending changes under the whole title" "$(git -C "$R/.dork/worktrees/$((BASE + 1))" log -1 --format=%s)"
fi
check "pr passes the title to gh as one argument" grep -qF -- "pr create --base main --title Fix the thing --body" "$WORK/gh.log"
# A title that looks like shell must stay data.
# shellcheck disable=SC2016  # the $(...) is the payload, meant to arrive unexpanded
(cd "$R/.dork/worktrees/$((BASE + 1))" && echo more >> b.txt && dork pr 'x"; touch '"$WORK"'/pwned; $(touch '"$WORK"'/pwned2)' >/dev/null 2>&1) || true
refute "a hostile PR title is not executed" test -e "$WORK/pwned" -o -e "$WORK/pwned2"

# --- kill ------------------------------------------------------------------
mkdir -p "$R/src" && echo keep > "$R/src/keep.txt"
refute "kill refuses ../../src" dork kill ../../src
check  "…and leaves the directory alone" test -f "$R/src/keep.txt"
refute "kill refuses '.'" dork kill .
refute "kill refuses an id with a slash" dork kill "$BASE/../$((BASE + 1))"
check  "…and both worktrees survive" test -d "$WT" -a -d "$R/.dork/worktrees/$((BASE + 1))"

# A .worktree-port that is not a port must not pick a process to kill.
echo "1; echo nope" > "$WT/.worktree-port"
out="$(dork kill "$BASE" 2>&1)"
if has "$out" "not a port number"; then ok "kill ignores a garbage .worktree-port"; else fail "kill ignores a garbage .worktree-port" "$out"; fi
refute "kill removes the worktree" test -d "$WT"
refute "kill deletes the branch" git -C "$R" rev-parse --verify -q "t/$BASE"

# kill from inside the worktree, with the dev server listening on its port.
WT2="$R/.dork/worktrees/$((BASE + 1))"
if command -v lsof >/dev/null 2>&1; then
  (cd "$WT2" && exec python3 -m http.server "$((BASE + 1))" --bind 127.0.0.1 >/dev/null 2>&1) &
  SERVER_PID=$!
  disown "$SERVER_PID"
  for _ in $(seq 1 50); do lsof -ti :"$((BASE + 1))" -sTCP:LISTEN >/dev/null 2>&1 && break; sleep 0.1; done
  check "test dev server is listening" lsof -ti :"$((BASE + 1))" -sTCP:LISTEN
else
  echo "skip dev-server check (no lsof)"
fi
out="$(cd "$WT2" && dork kill 2>&1)"
refute "kill (no args, from inside) removes the worktree" test -d "$WT2"
if [[ -n "$SERVER_PID" ]]; then
  for _ in $(seq 1 30); do kill -0 "$SERVER_PID" 2>/dev/null || break; sleep 0.1; done
  refute "kill stops the dev server on the worktree's port" kill -0 "$SERVER_PID"
  SERVER_PID=""
fi
refute "kill reports an unknown worktree" dork kill "$BASE"

# git refusing `worktree remove` (a locked worktree) must not strand the branch.
cd "$R"
dork new >/dev/null 2>&1
git worktree lock "$R/.dork/worktrees/$BASE"
dork kill "$BASE" >/dev/null 2>&1 || true
refute "kill removes a worktree git would not" test -d "$R/.dork/worktrees/$BASE"
refute "…and its branch" git -C "$R" rev-parse --verify -q "t/$BASE"
check  "…so the port can be reused" dork new

# Parallel kill of several worktrees.
dork new >/dev/null 2>&1
dork kill "$BASE" "$((BASE + 1))" >/dev/null 2>&1 || fail "parallel kill exits 0"
if [[ -z "$(ls -A "$R/.dork/worktrees" 2>/dev/null)" && -z "$(git -C "$R" branch --list 't/*')" ]]; then
  ok "parallel kill removes every worktree and branch"
else
  fail "parallel kill removes every worktree and branch" "$(git -C "$R" worktree list)"
fi

# --- a repo path with a space, reached through a symlink --------------------
S="$(new_repo "with space")"
ln -s "$S" "$WORK/link"
(cd "$WORK/link" && dork new >/dev/null 2>&1) || fail "new works in a path with a space"
check "new works in a path with a space" test -d "$S/.dork/worktrees/$BASE"
(cd "$WORK/link/.dork/worktrees/$BASE" && dork kill >/dev/null 2>&1) || true
refute "kill finds its worktree through a symlinked cwd" test -d "$S/.dork/worktrees/$BASE"

# --- pane command lines (stubbed terminals) ---------------------------------
# What gets typed into a new pane must survive a path with a space and a dev
# command with quotes in it.
cat > "$S/.dork.sh" <<EOF
DORK_AGENT_CMD='true'
DORK_BASE_PORT=$BASE
DORK_MAX_PORT=$MAX
DORK_DEV_CMD='PORT={port} sh -c "echo \\"hi\\" && sleep 1"'
EOF
: > "$WORK/osascript.log"
(cd "$S" && DORK_TERMINAL=ghostty dork new >/dev/null 2>&1) || fail "new (ghostty, stubbed) exits 0"
# Expected: `cd <shell-quoted path> && <dev command>`, then every backslash
# and double quote escaped once more for the AppleScript string literal.
Q="$(printf '%q' "$S/.dork/worktrees/$BASE" | sed 's/[\\"]/\\&/g')"
WANT='input text "cd '"$Q"' && PORT='"$BASE"' sh -c \"echo \\\"hi\\\" && sleep 1\"" & return to devTerm'
if grep -qF -- "$WANT" "$WORK/osascript.log"; then
  ok "ghostty: path is shell-quoted and the line is AppleScript-escaped"
else
  fail "ghostty: path is shell-quoted and the line is AppleScript-escaped" "$(grep 'input text' "$WORK/osascript.log")"
fi
(cd "$S" && dork kill "$BASE" >/dev/null 2>&1) || true
: > "$WORK/tmux.log"
(cd "$S" && DORK_TERMINAL=tmux dork new 2 >/dev/null 2>&1) || fail "new 2 (tmux, stubbed) exits 0"
if grep -qF -- "-l $(printf '%q' "$DORK") _init-port $((BASE + 1)) '' - claude" "$WORK/tmux.log" \
   && grep -qF -- '-l PORT='"$BASE"' sh -c "echo \"hi\" && sleep 1"' "$WORK/tmux.log"; then
  ok "tmux: commands are typed literally, with the dork path quoted"
else
  fail "tmux: commands are typed literally, with the dork path quoted" "$(cat "$WORK/tmux.log")"
fi
(cd "$S" && dork kill "$BASE" >/dev/null 2>&1) || true

echo "$PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
