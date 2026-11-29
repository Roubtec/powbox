# 091c — `pg-dev-up` creates a cluster on a chosen installed major

**Relates to:** 091a (which moved the `full` set to the newest PostgreSQL major and left this out as scope creep), `docker/layers/full/pg-dev-up` (`find_bindir`, `NEWEST_MAJOR`), `docker/layers/full/agent-reference/local-postgresql.md`, and `scripts/test-pg-dev-up-scoped.sh`.

## Why this task exists

`find_bindir` gives a new cluster the highest major installed under `/usr/lib/postgresql`. Task 091a taught `pg-dev-up` to start an existing cluster with its own major's server when that server is installed. It added no way to create a new cluster on an older major. A project whose CI pins an older server, such as `postgres:16`, gets a newer local server. Its tests can then behave differently from CI: `pg_dump` output and restore compatibility, removed features, changed defaults. Installing the older server with `sudo apt-get install postgresql-<N>` does not help, because creation still picks the newest. The workaround today is to run the project's own `postgres:<N>` container.

## When it becomes actionable

When a project working in a powbox container needs `pg-dev-up` to match an older pinned major and the container workaround is not good enough. Until then, the maintainer's stance on pins (move forward, fix projects up afterwards) makes the override unneeded weight.

## Goal

An environment setting, such as `POWBOX_PG_MAJOR=<N>`, makes `pg-dev-up` create a new cluster with that installed major's server. A requested major that is not installed refuses clearly and names the `apt-get` line that installs it. Without the setting, behaviour is exactly today's. An existing cluster keeps starting under its own major, whatever the setting says.

## Notes

- Decide how the setting interacts with an existing cluster of a different major: ignore it, or refuse. Do not let it recreate or upgrade a cluster.
- Name the setting in the variable list in `pg-dev-up`'s header and in `local-postgresql.md`.
- The scoped suite already runs with several majors visible in a namespace (see 091a's PR #217 for how it was done in-container). That is where the new cases belong.

## Acceptance criteria

- With two majors installed, the setting creates the cluster on the requested one, and `status` reports it.
- A requested major that is not installed refuses with the install line, leaves nothing behind, and exits non-zero.
- Without the setting, every existing case in `scripts/test-pg-dev-up-scoped.sh` passes unchanged.
