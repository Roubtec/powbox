# 089a — `pg-dev-up` messages point at `list` and `destroy`, and small leftovers from 088–089

**Relates to:** 088 and 089 (which added RAM-backed clusters, then `list` and `destroy`), `docker/layers/full/pg-dev-up` (`ram_full_hint`, `refuse_durability_mismatch`), `docker/shared/wt-remove` (`report_pg_clusters`), `docker/layers/full/agent-reference/local-postgresql.md`, and `scripts/test-pg-dev-up-scoped.sh`.

## Why this task exists

Task 088's remedy messages were written before task 089 gave `pg-dev-up` a safe way to find and remove clusters, so they still tell the reader to delete clusters by hand. Deleting by hand still works, but it skips `destroy`'s checks, and the reader has to work out which directory is which. The other items are optional review notes left open on PR #211. Each is small, and none fixes a fault.

## Scope

- **Remedy messages name the helper's own commands.** `ram_full_hint` asks the reader to stop and delete clusters "under" the RAM base. `refuse_durability_mismatch` says to delete `$PGDATA`. Both should point at `pg-dev-up list` to find clusters and at `destroy` to remove one, keeping the other remedies they already list. Name the `destroy` form that fits the cluster in question: the scoped one for a scope's cluster, and `PGDATA=<dir> pg-dev-up destroy` for a cluster at an explicit `PGDATA` that pg-dev-up created.
- **The RAM leftover test checks running state.** The scoped suite's RAM-backed `list` case (the `REPO_R` worktree) does not check whether the disk and RAM rows are running or stopped.
- **One note per cluster from `wt-remove`.** `report_pg_clusters` can print two notes with the same cluster key for one worktree, one for the recorded cluster and one for its RAM leftover. Both are accurate. Print one note per key that says everything, or explain why two are needed.
- **Plainer wording in `local-postgresql.md`.** "(for `up`, the cluster's own scope)" should say plainly that `up` refuses and that `pg-dev-up list` shows the scope to use.
- Out of scope: the git mode of `pg-dev-up`. It is committed as `100644` on purpose, like the other extensionless helpers, and the known-limitations document records that decision.

## Acceptance criteria

- The RAM-full and durability-mismatch messages name `pg-dev-up list` and the right `destroy` form, and still list the remedies they list today.
- The scoped suite checks the running or stopped state of the rows in the RAM-backed `list` case.
- Removing a worktree whose cluster has both a recorded entry and a RAM leftover prints one note for that key, or the suite pins two notes and the reason for two is written next to the code.
- The `local-postgresql.md` sentence says how to find the scope.
- `bash scripts/test-pg-dev-up-scoped.sh` (needs the `full` image's PostgreSQL binaries) and `bash scripts/test-wt-orphan-safety.sh` pass. `shellcheck` is clean on the touched shell files, and `shfmt -d` shows no differences beyond those already on the base. `pg-dev-up`'s indented `case` bodies are accepted house style (see AGENTS.md "Validating Changes"), and new code follows it.
