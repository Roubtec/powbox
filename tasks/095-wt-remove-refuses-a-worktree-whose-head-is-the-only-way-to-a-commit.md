# 095 — `wt-remove` refuses a worktree whose HEAD is the only way to a commit

**Relates to:** 082 (the deleted-branch proof in the same helper), `docker/shared/wt-remove`, its suite `scripts/test-wt-orphan-safety.sh`, README and `docker/shared/agent-reference/worktree-helpers.md` where they describe what `wt-remove` refuses.

## Why this task exists

`wt-remove` promises never to remove work: it refuses an in-progress operation, an unreadable state, or uncommitted changes, and otherwise runs `git worktree remove`. It never asks whether the commit a worktree is on can be reached from anywhere else.

Two kinds of state live only in a worktree and go with it: a detached HEAD, and per-worktree refs under `refs/worktree/`. A clean worktree on a detached HEAD at a commit no branch contains is removed with exit 0, and that commit is then unreachable, so a later `gc` deletes it. This was reproduced in a disposable clone during the 2026-11-28 task sweep: commit on a branch, `git checkout --detach`, delete the branch, `wt-remove <slug>`. The success line even says "(branch kept)", which is wrong for a detached HEAD.

It is an edge case: workflows always create a branch through `wt-enter`, so it needs an agent that detaches and commits on its own. The fix is cheap, though, and it closes a real gap in the helper's core promise.

## Goal

Before removing a worktree, `wt-remove` refuses when its detached HEAD, or any ref under its `refs/worktree/`, points at a commit that no branch, tag or remote-tracking ref contains. The refusal names the ref and the commit, says how to keep it (for example by creating a branch at it), and says that nothing was changed. A worktree detached at a commit that is already reachable, such as one checked out from `origin/main`, is removed exactly as today.

## Scope

- The reachability check covers HEAD when it is detached, and every ref under the worktree's own `refs/worktree/`. Read both through the worktree's own git dir, as the rest of the helper does, never through `git -C <wt>`.
- An unknown answer refuses, as everywhere else in the helper: a ref or a containment query that cannot be read is not proof that nothing is stranded.
- The success message names the detached commit rather than claiming a branch was kept.
- Out of scope: commits reachable only from the worktree's HEAD reflog. Every amend and rebase leaves such commits, so guarding them would refuse almost every worktree.
- Out of scope: the short gap between the checks and the removal, which is recorded in the known-limitations document.

## Implementation notes

- Where the check sits relative to the existing checks matters for which message wins. An in-progress operation and uncommitted changes should still be reported as they are today. A deleted-branch worktree that passed 082's proof has an unborn HEAD, so it is not detached and its proof already requires a remote-tracking ref to contain its commit.
- A bisect is already refused, and so are `refs/bisect/*`, which are also per-worktree. Do not report them twice.
- Keep it light: a single containment query per ref is enough. This is not a reason to add a new mechanism.

## Acceptance criteria

- A clean worktree on a detached HEAD at a commit no branch, tag or remote-tracking ref contains is refused, the commit is named, and the worktree and repository are unchanged.
- A clean worktree whose `refs/worktree/<name>` points at such a commit is refused the same way.
- A clean worktree detached at a reachable commit is removed, and the success line names the commit rather than a branch.
- Every existing case in `scripts/test-wt-orphan-safety.sh` still passes, and the new cases are pinned there.
- README and the `worktree-helpers.md` reference say what the new refusal covers and what it does not (the reflog).

## Validation

- `bash scripts/test-wt-orphan-safety.sh`
- `shellcheck docker/shared/wt-remove` and `shfmt -d docker/shared/wt-remove`
