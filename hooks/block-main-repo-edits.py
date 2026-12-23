#!/usr/bin/env python3
"""PreToolUse guard: block edits that leak out of the active git worktree.

When the session runs inside a linked git worktree, an Edit/Write whose target
path lives in the MAIN checkout (or a sibling worktree) instead of this worktree
lands the work on the wrong branch. This hook blocks that.

Exit codes: 2 = block the tool call (stderr is shown to Claude); 0 = allow.

Fails OPEN (exit 0) on any error or ambiguity - malformed input, no git, not a
repository - so a hiccup never wedges editing. That is the right way round
because this is a guard against MISTAKES, not a security boundary: it only
sees the file tools (Edit/Write/NotebookEdit), and a shell command can write
anywhere. Deny rules and the agent's sandbox are what constrain a hostile or
confused agent; this hook only keeps honest edits on the right branch.

Paths are compared with symlinks resolved, so reaching the main checkout
through a symlink (or /tmp vs /private/tmp on macOS) does not slip past.
"""

import json
import os
import subprocess
import sys


def git(cwd, *args):
    out = subprocess.run(
        ["git", "-C", cwd, *args],
        capture_output=True,
        text=True,
        check=True,
    )
    return out.stdout.strip()


def under(child, parent):
    """True if `child` is `parent` itself or a path beneath it."""
    parent = parent.rstrip(os.sep)
    return child == parent or child.startswith(parent + os.sep)


def other_worktrees(cwd, worktree_top):
    """Roots of every other checkout of this repo, wherever it lives."""
    roots = []
    try:
        listing = git(cwd, "worktree", "list", "--porcelain")
    except Exception:
        return roots
    for line in listing.splitlines():
        if line.startswith("worktree "):
            root = os.path.realpath(line[len("worktree "):])
            if root != worktree_top:
                roots.append(root)
    return roots


def main():
    try:
        payload = json.load(sys.stdin)
    except Exception:
        return 0
    if not isinstance(payload, dict):
        return 0

    tool_input = payload.get("tool_input")
    if not isinstance(tool_input, dict):
        return 0
    target = tool_input.get("file_path") or tool_input.get("notebook_path")
    if not target or not isinstance(target, str):
        return 0

    cwd = payload.get("cwd")
    if not cwd or not isinstance(cwd, str):
        cwd = os.getcwd()
    if not os.path.isabs(target):
        target = os.path.join(cwd, target)
    # realpath, not normpath: resolve symlinks (it copes with a file that does
    # not exist yet), so the comparison below is between physical paths.
    target = os.path.realpath(target)

    try:
        worktree_top = os.path.realpath(git(cwd, "rev-parse", "--show-toplevel"))
        common = git(cwd, "rev-parse", "--path-format=absolute", "--git-common-dir")
    except Exception:
        return 0  # not a git repo / git unavailable — never block

    common = os.path.realpath(common)
    main_root = os.path.dirname(common) if os.path.basename(common) == ".git" else common

    # Not a linked worktree (we're in the main checkout) — nothing to guard.
    if worktree_top == main_root:
        return 0

    # Block edits that land in another checkout of this repo: the main one, or
    # a sibling worktree (including one kept outside the main checkout). The
    # deepest root containing the target is the checkout it belongs to, which
    # keeps a worktree nested under the main root (.dork/worktrees/<port>)
    # distinct from the main checkout around it. Edits inside the active
    # worktree, /tmp, or anywhere else are allowed.
    owner = ""
    for root in [main_root, worktree_top] + other_worktrees(cwd, worktree_top):
        if under(target, root) and len(root) > len(owner):
            owner = root
    if owner and owner != worktree_top:
        rel = os.path.relpath(target, owner)
        suggested = os.path.join(worktree_top, rel)
        sys.stderr.write(
            "BLOCKED: this edit targets the main checkout / another worktree, "
            "not the active worktree — it would leak onto the wrong branch.\n"
            f"  attempted: {target}\n"
            f"  worktree:  {worktree_top}\n"
            f"  remap to:  {suggested}\n"
            "Re-issue the edit against the worktree path above. Search tools and "
            "sub-agents return main-repo paths; always remap the prefix first.\n"
        )
        return 2

    return 0


if __name__ == "__main__":
    sys.exit(main())
