#!/usr/bin/env bash
# install.sh against a throwaway HOME and a local stand-in for the GitHub
# repo: nothing is fetched from the network and nothing outside the temp dir
# is written. Needs only git. Run: ./test/installer.sh
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
WORK="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "$WORK"' EXIT
PASS=0; FAIL=0

export GIT_CONFIG_GLOBAL="$WORK/gitconfig" GIT_CONFIG_NOSYSTEM=1
git config --global user.name t
git config --global user.email t@example.com
git config --global init.defaultBranch main

ok()   { PASS=$((PASS + 1)); echo "ok   $1"; }
fail() { FAIL=$((FAIL + 1)); echo "FAIL $1"; shift; [[ $# -eq 0 ]] || printf '  %s\n' "$@"; }

# The "remote": the files under test, committed twice so there is an older
# commit to pin to.
SRC="$WORK/src"
mkdir -p "$SRC"
cp -R "$ROOT/bin" "$ROOT/hooks" "$ROOT/claude" "$ROOT/install.sh" "$SRC/"
git -C "$SRC" init -q
git -C "$SRC" add -A
git -C "$SRC" commit -qm one
FIRST="$(git -C "$SRC" rev-parse HEAD)"
echo second > "$SRC/marker"
git -C "$SRC" add -A
git -C "$SRC" commit -qm two

# install <home> [VAR=value ...] : pipe the installer into bash, as the README does
install() {
  local home="$1"; shift
  mkdir -p "$home"
  env -u DORK_HOME -u DORK_REF -u DORK_LAUNCHER_NAME HOME="$home" PATH="$home/.local/bin:$PATH" \
    DORK_REPO_URL="$SRC" "$@" "${BASH:-bash}" < "$ROOT/install.sh" 2>&1
}

H="$WORK/home1"
out="$(install "$H")" || fail "piped install exits 0" "$out"
if [[ -x "$H/.local/bin/dork" && -f "$H/.dork/bin/dork" ]]; then ok "piped install clones and writes the launcher"; else fail "piped install clones and writes the launcher" "$out"; fi
if [[ "$(HOME="$H" "$H/.local/bin/dork" version)" == dork\ * ]]; then ok "launcher runs dork"; else fail "launcher runs dork"; fi
out="$(install "$H")" || fail "re-install exits 0" "$out"
if grep -q "Updating existing install" <<<"$out"; then ok "re-running updates in place"; else fail "re-running updates in place" "$out"; fi

out="$(install "$H" DORK_REF="$FIRST")" || fail "pinned install exits 0" "$out"
if [[ "$(git -C "$H/.dork" rev-parse HEAD)" == "$FIRST" && ! -e "$H/.dork/marker" ]]; then ok "DORK_REF pins an existing install to a commit"; else fail "DORK_REF pins an existing install to a commit" "$out"; fi
if out="$(HOME="$H" "$H/.local/bin/dork" update 2>&1)"; then
  fail "update on a pinned install refuses" "$out"
elif grep -q "pinned" <<<"$out"; then
  ok "update on a pinned install refuses, and says why"
else
  fail "update on a pinned install refuses, and says why" "$out"
fi

H="$WORK/home2"
out="$(install "$H" DORK_REF="$FIRST")" || fail "fresh pinned install exits 0" "$out"
if [[ "$(git -C "$H/.dork" rev-parse HEAD)" == "$FIRST" ]]; then ok "DORK_REF pins a fresh install"; else fail "DORK_REF pins a fresh install" "$out"; fi
if out="$(install "$WORK/home3" DORK_REF=no-such-ref)"; then fail "an unknown DORK_REF fails" "$out"; else ok "an unknown DORK_REF fails"; fi

# A DORK_HOME with shell metacharacters must reach the launcher as data.
H="$WORK/home4"
ODD="$H/od d\"\$(touch $WORK/pwned)\`touch $WORK/pwned\`"
out="$(install "$H" DORK_HOME="$ODD")" || fail "install into an odd DORK_HOME exits 0" "$out"
ver="$(HOME="$H" "$H/.local/bin/dork" version 2>&1 || true)"
if [[ "$ver" == dork\ * && ! -e "$WORK/pwned" ]]; then ok "odd DORK_HOME is quoted in the launcher"; else fail "odd DORK_HOME is quoted in the launcher" "$ver" "$(cat "$H/.local/bin/dork")"; fi

# Never overwrite a file the installer did not write.
H="$WORK/home5"
mkdir -p "$H/.local/bin"; echo '#!/bin/sh' > "$H/.local/bin/dork"
if out="$(install "$H")"; then
  fail "refuses to overwrite a foreign 'dork'" "$out"
elif [[ "$(cat "$H/.local/bin/dork")" == '#!/bin/sh' ]]; then
  ok "refuses to overwrite a foreign 'dork'"
else
  fail "refuses to overwrite a foreign 'dork'" "the file was changed"
fi
out="$(install "$H" DORK_LAUNCHER_NAME=dork2)" || fail "DORK_LAUNCHER_NAME exits 0" "$out"
if [[ "$(HOME="$H" "$H/.local/bin/dork2" help 2>&1 | head -1)" == "Usage: dork2 <command>" ]]; then ok "DORK_LAUNCHER_NAME installs under another name"; else fail "DORK_LAUNCHER_NAME installs under another name" "$out"; fi
if out="$(install "$WORK/home6" DORK_LAUNCHER_NAME='../evil')"; then fail "rejects a launcher name with a slash" "$out"; else ok "rejects a launcher name with a slash"; fi

# A download cut off part-way must do nothing at all.
H="$WORK/home7"; mkdir -p "$H"
head -c "$(( $(wc -c < "$ROOT/install.sh") * 2 / 3 ))" "$ROOT/install.sh" > "$WORK/truncated.sh"
HOME="$H" DORK_REPO_URL="$SRC" "${BASH:-bash}" < "$WORK/truncated.sh" >/dev/null 2>&1 || true
if [[ -z "$(ls -A "$H")" ]]; then ok "a truncated download changes nothing"; else fail "a truncated download changes nothing" "$(ls -A "$H")"; fi

# From a checkout: uses that checkout, no clone.
H="$WORK/home8"; mkdir -p "$H"
out="$(env -u DORK_HOME HOME="$H" PATH="$H/.local/bin:$PATH" "${BASH:-bash}" "$SRC/install.sh" 2>&1)" || fail "install from a checkout exits 0" "$out"
if grep -qF "$SRC/bin/dork" "$H/.local/bin/dork" && [[ ! -e "$H/.dork" ]]; then ok "running from a checkout uses that checkout"; else fail "running from a checkout uses that checkout" "$out"; fi

echo "$PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
