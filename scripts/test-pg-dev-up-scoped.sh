#!/usr/bin/env bash
# Unit/integration tests for docker/layers/full/pg-dev-up scoped mode (task 027).
#
# Focus: the opt-in worktree/profile isolation. Two different Git worktrees must
# run `pg-dev-up --worktree` CONCURRENTLY and receive distinct data directories
# and ports, create/connect to their own configured databases, resolve the same
# instance on re-invocation, and stop INDEPENDENTLY — with `down` never touching
# an unrelated cluster. Also guards: explicit env overrides stay authoritative,
# `--profile <id>` works outside Git, `--worktree` outside Git fails loudly
# instead of guessing, and (task 035) the emitted DATABASE_URL carries
# `?sslmode=disable` on BOTH the scoped and the default path — including through
# the `eval "$(pg-dev-up url --export)"` round-trip, where `%q` escapes the `?`.
# Task 088: clusters are non-durable by default and say so, POWBOX_PG_DURABLE=1
# keeps full durability, a non-durable leftover that cannot start is recreated
# (a durable or unrecorded one never is), and a new cluster goes to RAM-backed
# storage when it is available and roomy enough, else to disk — including after
# its RAM data vanished under a surviving scoped marker.
# Task 089: `up` records its credentials so a later `url`/`status` from a fresh
# shell describes the cluster (and a disagreeing environment is reported, not
# silently used), `list` shows every cluster read-only with its owner, and
# `destroy` removes a cluster completely but only one pg-dev-up created and
# marked — never an arbitrary directory an explicit PGDATA names.
# Task 091a: a cluster another major created is started by that major's server
# when it is installed, recreated when non-durable and none is, and otherwise
# refused with how to keep its data, before any start is attempted.
#
# Runs the real repo copy of pg-dev-up directly against the baked PostgreSQL
# server binaries — no image build. Everything is confined to a private temp
# SCOPED_ROOT via POWBOX_PG_SCOPED_ROOT and throwaway git repos, so it never
# sees or sweeps a real /tmp cluster. Skips ONLY when the server binaries are
# absent (never to hide a collision); a genuine isolation break is a FAIL.
#
# Usage: scripts/test-pg-dev-up-scoped.sh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PG="$SCRIPT_DIR/../docker/layers/full/pg-dev-up"

if [ ! -f "$PG" ]; then
	echo "FATAL: pg-dev-up not found at $PG" >&2
	exit 1
fi

# Locate the server binaries the way pg-dev-up does; skip (do not fail) if the
# PostgreSQL server is not installed on this host.
find_bindir() {
	local d best=""
	for d in /usr/lib/postgresql/*/bin; do
		[ -x "$d/initdb" ] || continue
		if [ -z "$best" ] || [ "$(printf '%s\n%s\n' "$best" "$d" | sort -V | tail -1)" = "$d" ]; then
			best="$d"
		fi
	done
	[ -n "$best" ] || return 1
	printf '%s\n' "$best"
}
if ! BINDIR="$(find_bindir)"; then
	echo "pg-dev-up scoped test skipped: PostgreSQL server binaries not found (install a postgresql-<major> server package to run it)."
	exit 0
fi

WORK="$(mktemp -d)"
SCOPED_ROOT="$WORK/scoped-root"
NO_RAM_ROOT="$WORK/no-ram-root"
RAM_ROOT="$WORK/ram-root"
mkdir -p "$RAM_ROOT"
export POWBOX_PG_SCOPED_ROOT="$SCOPED_ROOT"
export CONTAINER_NAME="pg-scoped-test-$$"

# Stop any cluster we started and remove the sandbox, whatever happens.
STARTED_DATADIRS=()
LISTENER_PIDS=()
cleanup() {
	local d p
	for p in "${LISTENER_PIDS[@]:-}"; do
		[ -n "$p" ] || continue
		kill "$p" >/dev/null 2>&1 || true
	done
	for d in "${STARTED_DATADIRS[@]:-}"; do
		[ -n "$d" ] || continue
		[ -f "$d/postmaster.pid" ] || continue
		"$BINDIR/pg_ctl" -D "$d" -m immediate -w stop >/dev/null 2>&1 || true
	done
	rm -rf "$WORK"
}
trap cleanup EXIT

pass=0
fail=0
ok() {
	pass=$((pass + 1))
	printf '  ok   %s\n' "$1"
}
ko() {
	fail=$((fail + 1))
	printf '  FAIL %s\n' "$1"
}
# try <desc> <cmd...>      -> ok if cmd succeeds, ko otherwise
# try_not <desc> <cmd...>  -> ok if cmd FAILS, ko otherwise (negative assertion)
try() {
	local desc="$1"
	shift
	if "$@"; then ok "$desc"; else ko "$desc"; fi
}
try_not() {
	local desc="$1"
	shift
	if "$@"; then ko "$desc"; else ok "$desc"; fi
}

# Run pg-dev-up from inside a given directory with a HERMETIC, explicit env.
# We strip any PGDATA/PGPORT/POSTGRES_* the caller's shell might have exported
# (e.g. from an `eval "$(pg-dev-up url --export)"`) so the test can never touch
# or stop a caller-configured cluster; each case that needs an override sets it
# explicitly AFTER the -u strips, and env's later assignment wins. The RAM root
# defaults to a path that does not exist, so a container that really has the
# launcher's /run/pg-dev-up tmpfs never receives this suite's clusters; the
# RAM-backed cases point it at a sandbox directory instead.
# Usage: pg <cwd> [ENV=VAL ...] -- <pg-dev-up args...>
pg() {
	local cwd="$1"
	shift
	local -a envs=()
	while [ "$1" != "--" ]; do
		envs+=("$1")
		shift
	done
	shift # drop --
	(cd "$cwd" && env -u PGDATA -u PGPORT -u POSTGRES_USER -u POSTGRES_PASSWORD -u POSTGRES_DB \
		-u POWBOX_PG_DURABLE -u POWBOX_PG_RAM_MIN_FREE_MB POWBOX_PG_RAM_ROOT="$NO_RAM_ROOT" "${envs[@]}" bash "$PG" "$@")
}

# Perform the documented `eval "$(pg-dev-up url --export)"` round-trip on an
# export line ($1) and print the resulting DATABASE_URL. Runs in a CLEAN child
# shell (DATABASE_URL stripped) so a no-op export cannot be mistaken for a
# successful round-trip, and so this suite never mutates its own environment.
# The single quotes are deliberate: the body must expand in the CHILD, not here.
# shellcheck disable=SC2016
eval_export() { env -u DATABASE_URL bash -c 'eval "$1"; printf %s "${DATABASE_URL-}"' _ "$1"; }

# Pick a free loopback TCP port from a high range OUTSIDE the scoped allocator's
# 5433-6432 window (so an explicit-port case can never collide with an
# auto-allocated scoped port), probing each candidate so a pre-existing listener
# on the host does not make the test flaky. Ports handed out this run are tracked
# in a file, not a shell array, because callers run this in a `$(...)` subshell:
# an array would forget every pick, and a later case could be handed the port a
# deliberately busy listener from an earlier case still holds.
PICKED_PORTS_FILE="$WORK/picked-ports"
pick_free_port() {
	local p picked=""
	[ ! -f "$PICKED_PORTS_FILE" ] || picked=" $(tr '\n' ' ' <"$PICKED_PORTS_FILE")"
	for ((p = 6500; p <= 6999; p++)); do
		case "$picked " in *" $p "*) continue ;; esac
		(exec 3<>"/dev/tcp/127.0.0.1/$p") 2>/dev/null && continue
		printf '%s\n' "$p" >>"$PICKED_PORTS_FILE"
		printf '%s\n' "$p"
		return 0
	done
	echo "FATAL: no free loopback port in 6500-6999 for the explicit-port test" >&2
	return 1
}

# Start a background LISTENER occupying loopback port $1 until the test exits, so
# a scoped `up` that targets it hits pg-dev-up's "port in use; refusing to start"
# path deterministically. Returns once the socket is actually accepting. The
# listener has no fixed lifetime (a timed sleep could lapse mid-run on a slow
# host and make the "busy port" cases flaky): it stays up until the EXIT cleanup
# kills it, and self-exits if it is ever reparented (the test died without its
# cleanup) so it can never linger.
occupy_port() {
	local port="$1" i
	python3 -c "
import os, socket, time
s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(('127.0.0.1', $port))
s.listen(1)
ppid = os.getppid()
while os.getppid() == ppid:
    time.sleep(1)
" &
	LISTENER_PIDS+=("$!")
	for ((i = 0; i < 100; i++)); do
		(exec 3<>"/dev/tcp/127.0.0.1/$port") 2>/dev/null && return 0
		sleep 0.05
	done
	return 1
}

# Create a throwaway git repo with one commit.
make_repo() {
	local dir="$1"
	mkdir -p "$dir"
	git -C "$dir" init -q
	git -C "$dir" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
}

# Add a LINKED worktree of an existing repo. This is the identity case the task
# actually requires: two checkouts that SHARE one common Git dir but have
# distinct toplevels, so the scope key must be derived from the (common git dir,
# toplevel) pair — a plain path basename would be ambiguous, and two separate
# repos would not exercise the shared-common-dir derivation at all.
add_worktree() {
	local repo="$1" path="$2" branch="$3"
	git -C "$repo" -c user.email=t@t -c user.name=t worktree add -q -b "$branch" "$path" >/dev/null
}

# ONE repository (REPO_A is its main checkout); REPO_B is a LINKED worktree of it.
# They share REPO_A/.git as their common Git dir yet have different toplevels,
# so scoped mode must still hand them distinct data dirs and ports.
MAIN_REPO="$WORK/repo-main"
REPO_A="$MAIN_REPO"
REPO_B="$WORK/wt-b"
make_repo "$MAIN_REPO"
add_worktree "$MAIN_REPO" "$REPO_B" wt-b

# Sanity: the two checkouts genuinely share one common Git dir but differ in
# toplevel — otherwise the isolation below would be testing the wrong thing.
common_a="$(git -C "$REPO_A" rev-parse --path-format=absolute --git-common-dir)"
common_b="$(git -C "$REPO_B" rev-parse --path-format=absolute --git-common-dir)"
top_a="$(git -C "$REPO_A" rev-parse --show-toplevel)"
top_b="$(git -C "$REPO_B" rev-parse --show-toplevel)"
try "linked worktrees share one common Git dir" test "$common_a" = "$common_b"
try "linked worktrees have distinct toplevels" test "$top_a" != "$top_b"

echo "== two concurrent worktree-scoped instances (linked worktrees of one repo) =="

# Bring both up with distinct configured databases (exercise createdb per side).
# Register each cluster for teardown IMMEDIATELY after it starts (before the next
# `up`), so an early failure never leaves a postmaster running while the EXIT trap
# deletes its data directory.
url_a="$(pg "$REPO_A" POSTGRES_DB=app_a -- --worktree up | tail -1)"
data_a="$(pg "$REPO_A" -- --worktree status 2>&1 | sed -n 's/.*PGDATA=\([^)]*\)).*/\1/p')"
STARTED_DATADIRS+=("$data_a")
url_b="$(pg "$REPO_B" POSTGRES_DB=app_b -- --worktree up | tail -1)"
data_b="$(pg "$REPO_B" -- --worktree status 2>&1 | sed -n 's/.*PGDATA=\([^)]*\)).*/\1/p')"
STARTED_DATADIRS+=("$data_b")

port_a="${url_a##*:}"
port_a="${port_a%%/*}"
port_b="${url_b##*:}"
port_b="${port_b%%/*}"

if [ -n "$port_a" ] && [ -n "$port_b" ]; then ok "both instances reported a URL/port"; else ko "missing URL/port (a='$url_a' b='$url_b')"; fi
try "distinct ports ($port_a vs $port_b)" test "$port_a" != "$port_b"
# Task 035: the DSN must state sslmode=disable. The cluster has no SSL, and
# Go's lib/pq does not fall back to plaintext when the parameter is absent, so a
# bare URL fails Go integration suites with "SSL is not enabled on the server".
# Assert it on the SCOPED `up` output here; the unscoped/default path is
# asserted in the "unscoped invocations" section at the end.
case "$url_a" in
*'?sslmode=disable') ok "scoped up URL carries ?sslmode=disable" ;;
*) ko "scoped up URL missing ?sslmode=disable: $url_a" ;;
esac
case "$url_b" in
*'?sslmode=disable') ok "second scoped up URL carries ?sslmode=disable" ;;
*) ko "second scoped up URL missing ?sslmode=disable: $url_b" ;;
esac
try "distinct data dirs" test "$data_a" != "$data_b"
case "$data_a" in "$SCOPED_ROOT"/*) ok "A data dir under scoped root" ;; *) ko "A data dir not under scoped root: $data_a" ;; esac

# Each connects to ITS OWN configured database.
db_a="$(psql "$url_a" -tAc 'select current_database()' 2>/dev/null || true)"
db_b="$(psql "$url_b" -tAc 'select current_database()' 2>/dev/null || true)"
try "A connects to app_a (got '$db_a')" test "$db_a" = "app_a"
try "B connects to app_b (got '$db_b')" test "$db_b" = "app_b"

echo "== re-invocation resolves the SAME instance =="
url_a2="$(pg "$REPO_A" POSTGRES_DB=app_a -- --worktree url)"
try "repeat url matches ($port_a)" test "$url_a2" = "$url_a"
try "status reports running" pg "$REPO_A" -- --worktree status
exp_a="$(pg "$REPO_A" POSTGRES_DB=app_a -- --worktree url --export)"
if [[ $exp_a == *"export DATABASE_URL=postgresql://postgres:postgres@127.0.0.1:${port_a}/app_a"* ]]; then
	ok "url --export emits the scoped DATABASE_URL"
else
	ko "url --export wrong: $exp_a"
fi
# Task 035: `%q` backslash-escapes the `?` (a glob character), so the emitted
# line is not literally comparable to the plain URL — assert the value SURVIVES
# the documented `eval` round-trip instead of pattern-matching the escaped text.
# A quoting regression that swallowed or mangled the query string shows up here.
rt_a="$(eval_export "$exp_a")"
try "scoped url --export round-trips through eval with the query string" test "$rt_a" = "$url_a2"
case "$rt_a" in
*'?sslmode=disable') ok "eval'ed scoped DATABASE_URL keeps ?sslmode=disable" ;;
*) ko "eval'ed scoped DATABASE_URL lost the query string: $rt_a" ;;
esac

echo "== independent teardown (down must not touch the other) =="
pg "$REPO_A" -- --worktree down >/dev/null 2>&1 || true
try_not "A stopped by its own down" pg "$REPO_A" -- --worktree status
try "B untouched by A's down (still running)" pg "$REPO_B" -- --worktree status
# B must still be reachable.
try "B still serves queries after A's down" test "$(psql "$url_b" -tAc 'select 1' 2>/dev/null || true)" = "1"
pg "$REPO_B" -- --worktree down >/dev/null 2>&1 || true
try_not "B stopped by its own down" pg "$REPO_B" -- --worktree status

echo "== explicit env overrides stay authoritative =="
# Explicit PGPORT wins over allocation and is recorded for later resolution.
# Probe for a genuinely free port rather than hard-coding one an unrelated
# listener might already hold.
free_port="$(pick_free_port)"
url_p="$(pg "$REPO_A" PGPORT="$free_port" POSTGRES_DB=app_a -- --worktree up | tail -1)"
STARTED_DATADIRS+=("$data_a")
port_p="${url_p##*:}"
port_p="${port_p%%/*}"
try "explicit PGPORT honored ($free_port)" test "$port_p" = "$free_port"
# A later read (no PGPORT) resolves the explicit port that up recorded.
url_pr="$(pg "$REPO_A" POSTGRES_DB=app_a -- --worktree url)"
try "recorded explicit port resolved on read" test "$url_pr" = "$url_p"
pg "$REPO_A" -- --worktree down >/dev/null 2>&1 || true

# A running scoped cluster must NOT be silently retargeted by a mismatched explicit
# PGPORT. Since an explicit override is authoritative, `up` with an explicit PGPORT
# different from the port the cluster is ACTUALLY running on FAILS SAFELY (finding
# #2) rather than adopting the running port and ignoring the override. The cluster
# stays up on its real port, untouched.
url_pm="$(pg "$REPO_A" PGPORT="$free_port" POSTGRES_DB=app_a -- --worktree up | tail -1)"
STARTED_DATADIRS+=("$data_a")
try "still on real port after up" test "${url_pm##*:}" = "${free_port}/app_a?sslmode=disable"
mismatch_port="$(pick_free_port)"
try_not "explicit PGPORT conflicting with a running scope fails" pg "$REPO_A" PGPORT="$mismatch_port" POSTGRES_DB=app_a -- --worktree up
# The conflict must NOT have stopped, retargeted, or corrupted the running cluster:
# a later read still resolves the real port and it still serves queries.
url_pc="$(pg "$REPO_A" POSTGRES_DB=app_a -- --worktree url)"
try "running cluster still on its real port after the conflict" test "$url_pc" = "$url_pm"
try "running cluster still serves queries after the conflict" test "$(psql "$url_pm" -tAc 'select 1' 2>/dev/null || true)" = "1"
pg "$REPO_A" -- --worktree down >/dev/null 2>&1 || true

# Explicit PGDATA replaces the scoped data dir but keeps scoped port allocation,
# and is RECORDED so a later `down` (without repeating PGDATA) stops that cluster.
alt_data="$WORK/alt-pgdata"
url_d="$(pg "$REPO_B" PGDATA="$alt_data" POSTGRES_DB=app_b -- --worktree up | tail -1)"
STARTED_DATADIRS+=("$alt_data")
try "explicit PGDATA used as data dir" test -s "$alt_data/PG_VERSION"
port_d="${url_d##*:}"
port_d="${port_d%%/*}"
try "scoped port still allocated with explicit PGDATA ($port_d)" test "$port_d" != "5432"
# down WITHOUT repeating PGDATA must resolve the recorded data dir and stop it.
rec_data="$(pg "$REPO_B" -- --worktree status 2>&1 | sed -n 's/.*PGDATA=\([^)]*\)).*/\1/p')"
try "read path resolves the recorded explicit data dir" test "$rec_data" = "$alt_data"
pg "$REPO_B" -- --worktree down >/dev/null 2>&1 || true
try_not "down without PGDATA stopped the recorded explicit cluster" test -f "$alt_data/postmaster.pid"

# An empty PGDATA/PGPORT in the environment must NOT count as an explicit override
# (else scoped resolution would silently fall back to /tmp/pgdata:5432).
url_e="$(pg "$REPO_A" PGDATA= PGPORT= POSTGRES_DB=app_a -- --worktree up | tail -1)"
STARTED_DATADIRS+=("$data_a")
try "empty PGDATA/PGPORT still resolves the scoped instance" test "${url_e%/*}" != "postgresql://postgres:postgres@127.0.0.1:5432"
case "$(pg "$REPO_A" PGDATA= -- --worktree status 2>&1)" in
*"PGDATA=$SCOPED_ROOT/"*) ok "empty PGDATA reads the scoped data dir, not /tmp/pgdata" ;;
*) ko "empty PGDATA leaked to a non-scoped data dir" ;;
esac
pg "$REPO_A" -- --worktree down >/dev/null 2>&1 || true

echo "== explicit POSTGRES_USER / POSTGRES_PASSWORD stay authoritative (scoped) =="
# The acceptance criterion requires ALL POSTGRES_* overrides to remain
# authoritative in scoped mode. Use a password full of URL metacharacters to also
# confirm the scoped URL percent-encodes it. REPO_A keeps its scoped default data
# dir here (no explicit PGDATA), so it reuses data_a and its recorded port.
up_user="appu"
up_pass='p@ss:w/rd'
url_u="$(pg "$REPO_A" POSTGRES_USER="$up_user" POSTGRES_PASSWORD="$up_pass" POSTGRES_DB=app_a -- --worktree up | tail -1)"
STARTED_DATADIRS+=("$data_a")
role_present="$(psql "$url_u" -tAc "select rolname from pg_roles where rolname = '$up_user'" 2>/dev/null || true)"
try "explicit POSTGRES_USER role created ($up_user)" test "$role_present" = "$up_user"
# The URL must carry the explicit user and the percent-encoded password.
case "$url_u" in
postgresql://appu:p%40ss%3Aw%2Frd@127.0.0.1:*/'app_a?sslmode=disable') ok "scoped URL reflects explicit user + encoded password" ;;
*) ko "scoped URL missing explicit user/password: $url_u" ;;
esac
# The connection actually authenticates AS the configured role.
who="$(psql "$url_u" -tAc 'select current_user' 2>/dev/null || true)"
try "connects as the explicit user ($who)" test "$who" = "$up_user"
# A later read keeps the explicit user/password authoritative (unchanged URL).
url_u2="$(pg "$REPO_A" POSTGRES_USER="$up_user" POSTGRES_PASSWORD="$up_pass" POSTGRES_DB=app_a -- --worktree url)"
try "read path keeps explicit user/password authoritative" test "$url_u2" = "$url_u"
pg "$REPO_A" -- --worktree down >/dev/null 2>&1 || true

echo "== relative explicit PGDATA is canonicalized so down from another CWD resolves it =="
# up from a SUBDIR of the repo with a RELATIVE PGDATA; the recorded marker must be
# ABSOLUTE, so status/down from a DIFFERENT working directory (the repo top)
# resolve the SAME cluster rather than a relative path re-anchored to the new CWD
# (which could stop an unrelated cluster). Same worktree => same scope.
SUBDIR="$REPO_A/sub"
mkdir -p "$SUBDIR"
pg "$SUBDIR" PGDATA=rel-pgdata POSTGRES_DB=app_a -- --worktree up >/dev/null
abs_rel="$SUBDIR/rel-pgdata"
STARTED_DATADIRS+=("$abs_rel")
try "relative PGDATA initialized at its absolute location" test -s "$abs_rel/PG_VERSION"
rec_abs="$(pg "$REPO_A" -- --worktree status 2>&1 | sed -n 's/.*PGDATA=\([^)]*\)).*/\1/p')"
try "recorded explicit data dir is absolute ($rec_abs)" test "$rec_abs" = "$abs_rel"
# down from the repo top (a different CWD than the up) must stop the SAME cluster.
pg "$REPO_A" -- --worktree down >/dev/null 2>&1 || true
try_not "down from repo top stopped the relative-PGDATA cluster" test -f "$abs_rel/postmaster.pid"

echo "== --profile works outside Git; --worktree outside Git fails =="
NONGIT="$WORK/nongit"
mkdir -p "$NONGIT"
url_prof="$(pg "$NONGIT" POSTGRES_DB=app_p -- --profile ci-lane-1 up | tail -1)"
data_prof="$(pg "$NONGIT" -- --profile ci-lane-1 status 2>&1 | sed -n 's/.*PGDATA=\([^)]*\)).*/\1/p')"
STARTED_DATADIRS+=("$data_prof")
try "--profile instance connects (outside Git)" test "$(psql "$url_prof" -tAc 'select current_database()' 2>/dev/null || true)" = "app_p"
pg "$NONGIT" -- --profile ci-lane-1 down >/dev/null 2>&1 || true

try_not "--worktree outside Git fails cleanly" pg "$NONGIT" -- --worktree up
try_not "--profile rejects an invalid identifier" pg "$NONGIT" -- --profile 'bad id!' up

echo "== genuinely parallel up: the port lock prevents a collision =="
# Launch two fresh scoped instances at the SAME time so their port allocations
# race; the flock on the shared root must still hand out two DISTINCT ports.
# Use two more LINKED worktrees of the one repo so four distinct worktrees of a
# SINGLE repository each land in their own instance.
REPO_C="$WORK/wt-c"
REPO_D="$WORK/wt-d"
add_worktree "$MAIN_REPO" "$REPO_C" wt-c
add_worktree "$MAIN_REPO" "$REPO_D" wt-d
pg "$REPO_C" POSTGRES_DB=app_c -- --worktree up >"$WORK/c.out" 2>/dev/null &
pid_c=$!
pg "$REPO_D" POSTGRES_DB=app_d -- --worktree up >"$WORK/d.out" 2>/dev/null &
pid_d=$!
# Reap BOTH jobs errexit-safely before anything else: a bare `wait` under
# `set -e` would abort on the first failing job, skipping the discovery and
# registration of the OTHER job's cluster — the EXIT trap would then rm -rf
# $WORK without stopping that postmaster, orphaning a live server whose data
# dir was deleted. Collect both statuses, register whatever actually started
# (the status probes tolerate a side that never came up), and only then assert
# both ups succeeded.
status_c=0
wait "$pid_c" || status_c=$?
status_d=0
wait "$pid_d" || status_d=$?
url_c="$(tail -1 "$WORK/c.out")"
url_d="$(tail -1 "$WORK/d.out")"
data_c="$(pg "$REPO_C" -- --worktree status 2>&1 | sed -n 's/.*PGDATA=\([^)]*\)).*/\1/p' || true)"
data_d="$(pg "$REPO_D" -- --worktree status 2>&1 | sed -n 's/.*PGDATA=\([^)]*\)).*/\1/p' || true)"
STARTED_DATADIRS+=("$data_c" "$data_d")
if [ "$status_c" -eq 0 ] && [ "$status_d" -eq 0 ]; then
	ok "both parallel ups succeeded"
else
	ko "parallel up failed (c=$status_c d=$status_d)"
fi
port_c="${url_c##*:}"
port_c="${port_c%%/*}"
port_d="${url_d##*:}"
port_d="${port_d%%/*}"
if [ -n "$port_c" ] && [ -n "$port_d" ] && [ "$port_c" != "$port_d" ]; then
	ok "parallel up produced distinct ports ($port_c vs $port_d)"
else
	ko "parallel up port collision (c='$url_c' d='$url_d')"
fi
try "C reachable after parallel up" test "$(psql "$url_c" -tAc 'select 1' 2>/dev/null || true)" = "1"
try "D reachable after parallel up" test "$(psql "$url_d" -tAc 'select 1' 2>/dev/null || true)" = "1"
pg "$REPO_C" -- --worktree down >/dev/null 2>&1 || true
pg "$REPO_D" -- --worktree down >/dev/null 2>&1 || true

echo "== same-scope up rollback safety: a failed up restores the prior markers =="
# Finding #1/#2: the marker snapshot is taken UNDER the per-scope .uplock, and the
# port-marker rollback runs UNDER the .portlock. So a same-scope `up` that fails
# after taking the lock must restore the previously-recorded port — never wipe the
# marker (which would orphan later url/status/down) and never leave the transient
# port it briefly reserved. Drive it deterministically on a FRESH worktree (no
# explicit-port history): bring the scope up (auto port, 5433-6432), down it
# (markers kept), then run a same-scope `up` with an explicit PGPORT pinned to a
# foreign listener in the disjoint 6500-6999 range so it fails at "port in use;
# refusing to start" AFTER the snapshot+trap, exercising the rollback.
REPO_E="$WORK/wt-e"
add_worktree "$MAIN_REPO" "$REPO_E" wt-e
url_r="$(pg "$REPO_E" POSTGRES_DB=app_e -- --worktree up | tail -1)"
data_e="$(pg "$REPO_E" -- --worktree status 2>&1 | sed -n 's/.*PGDATA=\([^)]*\)).*/\1/p')"
STARTED_DATADIRS+=("$data_e")
prior_port="${url_r##*:}"
prior_port="${prior_port%%/*}"
pg "$REPO_E" -- --worktree down >/dev/null 2>&1 || true
busy_port="$(pick_free_port)"
try "foreign listener occupies a port ($busy_port)" occupy_port "$busy_port"
try "busy port differs from the prior recorded port" test "$busy_port" != "$prior_port"
try_not "same-scope up with a busy explicit PGPORT fails" pg "$REPO_E" PGPORT="$busy_port" POSTGRES_DB=app_e -- --worktree up
url_rr="$(pg "$REPO_E" POSTGRES_DB=app_e -- --worktree url)"
rr_port="${url_rr##*:}"
rr_port="${rr_port%%/*}"
try "rollback restored the prior recorded port ($prior_port), not wiped" test "$rr_port" = "$prior_port"
try "rollback did not leave the transient busy port ($busy_port)" test "$rr_port" != "$busy_port"
# The instance is still fully usable: bring it back up on its restored port.
url_rb="$(pg "$REPO_E" POSTGRES_DB=app_e -- --worktree up | tail -1)"
STARTED_DATADIRS+=("$data_e")
try "instance still startable on its restored port after rollback" test "${url_rb##*:}" = "${prior_port}/app_e?sslmode=disable"
try "instance reachable after rollback" test "$(psql "$url_rb" -tAc 'select 1' 2>/dev/null || true)" = "1"
pg "$REPO_E" -- --worktree down >/dev/null 2>&1 || true

echo "== finding #2: a post-start marker-write failure must NOT orphan a live server =="
# The rollback trap is armed BEFORE the server starts and cleared only AFTER the
# datadir/port markers are written. If a marker write fails in the window while the
# postmaster is already LIVE (a start timeout that still leaves it running, or the
# atomic_write itself failing), rollback must STOP that newly-started server — never
# restore/remove markers and leave a live cluster that scoped status/down can no
# longer resolve. Force exactly that failure: pre-create the scoped DATADIR marker
# as an unwritable (0000) DIRECTORY, so pg-dev-up's atomic_write (mktemp + mv) fails
# when it records the datadir AFTER pg_ctl start has brought the server up. Use
# --profile for a deterministic instance key we can pre-seed.
orphan_prof="orphan-marker-lane"
orphan_key="$(printf 'profile\0%s\0%s\0' "${CONTAINER_NAME:-}" "$orphan_prof" | sha256sum | cut -c1-16)"
orphan_inst="$SCOPED_ROOT/$orphan_key"
orphan_pgd="$orphan_inst/pgdata"
mkdir -p "$orphan_inst/datadir"
chmod 000 "$orphan_inst/datadir"
STARTED_DATADIRS+=("$orphan_pgd")
try_not "up fails when the post-start marker write fails" pg "$NONGIT" -- --profile "$orphan_prof" up
if [ -f "$orphan_pgd/postmaster.pid" ] && "$BINDIR/pg_ctl" -D "$orphan_pgd" status >/dev/null 2>&1; then
	ko "rollback ORPHANED a live server at $orphan_pgd"
	"$BINDIR/pg_ctl" -D "$orphan_pgd" -m immediate -w stop >/dev/null 2>&1 || true
else
	ok "rollback stopped the newly-started server (no live orphan)"
fi
# Restore the marker dir's perms so the EXIT cleanup can rm -rf the sandbox.
chmod 700 "$orphan_inst/datadir" 2>/dev/null || true

echo "== a WRITABLE directory squatting on a marker path fails the write (no orphan) =="
# Codex review: atomic_write must never "succeed" by moving its temp file INSIDE
# a directory squatting at the marker path (plain `mv -f` would): cmd_up would
# then clear the rollback trap believing the datadir marker was recorded, while
# the marker path stays unreadable as a file — leaving a live server that
# status/down can no longer resolve. With `mv -T` the rename fails while the
# rollback trap is still armed, so `up` fails loudly and the newly-started
# server is stopped. Unlike the 0000-dir case above, this directory is WRITABLE,
# so only the -T refusal (not a permission error) makes the write fail.
squat_prof="squat-marker-lane"
squat_key="$(printf 'profile\0%s\0%s\0' "${CONTAINER_NAME:-}" "$squat_prof" | sha256sum | cut -c1-16)"
squat_inst="$SCOPED_ROOT/$squat_key"
squat_pgd="$squat_inst/pgdata"
mkdir -p "$squat_inst/datadir"
STARTED_DATADIRS+=("$squat_pgd")
try_not "up fails when a writable directory squats on the datadir marker" pg "$NONGIT" -- --profile "$squat_prof" up
if [ -f "$squat_pgd/postmaster.pid" ] && "$BINDIR/pg_ctl" -D "$squat_pgd" status >/dev/null 2>&1; then
	ko "marker-dir squat ORPHANED a live server at $squat_pgd"
	"$BINDIR/pg_ctl" -D "$squat_pgd" -m immediate -w stop >/dev/null 2>&1 || true
else
	ok "no live server left behind (rollback stopped it)"
fi

echo "== finding #1: rollback must not double-reserve a prior port another scope now holds =="
# When a scoped `up` uses an override/allocated port DIFFERENT from the one this
# scope recorded, it FREES the prior port. If that `up` then fails and ANOTHER scope
# has meanwhile claimed the freed port, rollback must NOT blindly recreate this
# scope's reservation for it — a duplicate cross-scope reservation could make a later
# scoped url resolve to the OTHER scope's server. It must leave the other reservation
# intact and drop its own marker, loudly.
claim_prof="port-claim-lane"
claim_key="$(printf 'profile\0%s\0%s\0' "${CONTAINER_NAME:-}" "$claim_prof" | sha256sum | cut -c1-16)"
claim_inst="$SCOPED_ROOT/$claim_key"
# Bring the scope up (auto port), record its port, then down (reservation kept).
pg "$NONGIT" POSTGRES_DB=app_cl -- --profile "$claim_prof" up >/dev/null
STARTED_DATADIRS+=("$claim_inst/pgdata")
claim_prior="$(cat "$claim_inst/port")"
pg "$NONGIT" -- --profile "$claim_prof" down >/dev/null 2>&1 || true
# Simulate ANOTHER scope having grabbed the prior port (as would happen if it were
# freed mid-`up` by an override): plant a foreign scope reservation holding it.
# port_reserved() scans every */port under the shared root, so this stands in for
# the concurrent claimant deterministically.
foreign_inst="$SCOPED_ROOT/foreign-claimant"
mkdir -p "$foreign_inst"
chmod 700 "$foreign_inst"
printf '%s\n' "$claim_prior" >"$foreign_inst/port"
# Drive a same-scope `up` with an explicit PGPORT pinned to a BUSY foreign listener:
# it overwrites this scope's PORT_FILE (freeing the prior port) then fails at "port
# in use", exercising rollback while the prior port is foreign-held.
claim_busy="$(pick_free_port)"
try "foreign listener occupies the override port ($claim_busy)" occupy_port "$claim_busy"
try "override port differs from the prior recorded port" test "$claim_busy" != "$claim_prior"
try_not "same-scope up with a busy override PGPORT fails" pg "$NONGIT" PGPORT="$claim_busy" -- --profile "$claim_prof" up
try "the other scope's reservation for the prior port is left intact" test "$(cat "$foreign_inst/port")" = "$claim_prior"
try_not "rollback did NOT recreate this scope's reservation for the foreign-held port" test -e "$claim_inst/port"
# The dropped port marker must NOT block teardown: `down` stops via the recorded
# data dir alone (the datadir marker survived the rollback), so it still
# succeeds — reporting "Not running." here, since the cluster was downed above —
# instead of failing on the missing port marker the rollback message tells the
# user to recover with ("run the scoped 'down' then 'up'").
try "scoped down still works after rollback dropped the port marker" pg "$NONGIT" -- --profile "$claim_prof" down
# Housekeeping: drop the planted foreign reservation so it cannot fence a port off
# from the remaining tests' auto-allocation.
rm -rf "$foreign_inst"

echo "== scoped dirs are forced owner-only; a pre-existing wide-open root is locked down =="
# Finding #3 (positive): a pre-existing, world-accessible scoped root must be
# corrected to 0700 before PostgreSQL serves its data/socket from it, and `up`
# proceeds. REPO_A under a fresh root is a fresh instance.
WIDE_ROOT="$WORK/wide-root"
mkdir -p "$WIDE_ROOT"
chmod 0777 "$WIDE_ROOT"
url_w="$(pg "$REPO_A" POWBOX_PG_SCOPED_ROOT="$WIDE_ROOT" POSTGRES_DB=app_a -- --worktree up | tail -1)"
data_w="$(pg "$REPO_A" POWBOX_PG_SCOPED_ROOT="$WIDE_ROOT" -- --worktree status 2>&1 | sed -n 's/.*PGDATA=\([^)]*\)).*/\1/p')"
STARTED_DATADIRS+=("$data_w")
try "up under a pre-existing 0777 scoped root succeeds" test -n "$url_w"
try "scoped root locked down to owner-only (got $(stat -c '%a' "$WIDE_ROOT"))" test "$(stat -c '%a' "$WIDE_ROOT")" = 700
inst_w="$(dirname "$data_w")"
try "instance dir owner-only (got $(stat -c '%a' "$inst_w"))" test "$(stat -c '%a' "$inst_w")" = 700
pg "$REPO_A" POWBOX_PG_SCOPED_ROOT="$WIDE_ROOT" -- --worktree down >/dev/null 2>&1 || true

echo "== refuse to start when a scoped dir cannot be secured (chmod fails) =="
# Finding #3 (refusal): a root-owned scoped root cannot be chmod'ed by this
# unprivileged user, so `up` must FAIL rather than serve the cluster from a
# world-accessible directory. /var/tmp is root-owned + world-writable here, so the
# instance dir mkdir succeeds but the enforce-owner-only chmod on the root fails.
# --profile lets us predict the single leftover dir and clean it.
# Probe chmod-ability WITHOUT side effects: re-applying the dir's CURRENT mode is
# a no-op on success but still requires ownership/CAP_FOWNER, so it decides
# whether pg-dev-up could secure this root while never altering /var/tmp — a real
# `chmod 700` probe would strip the world-writable sticky mode for every other
# user/process whenever the test runs as root (or any user that can chmod it).
RO_ROOT="/var/tmp"
ro_mode="$(stat -c '%a' "$RO_ROOT" 2>/dev/null || true)"
if [ -n "$ro_mode" ] && ! chmod "$ro_mode" "$RO_ROOT" 2>/dev/null; then
	refuse_key="$(printf 'profile\0%s\0%s\0' "${CONTAINER_NAME:-}" "refuse-lane" | sha256sum | cut -c1-16)"
	try_not "up refuses on a root-owned scoped root it cannot secure" pg "$NONGIT" POWBOX_PG_SCOPED_ROOT="$RO_ROOT" -- --profile refuse-lane up
	try "refusal left no running cluster" test ! -f "$RO_ROOT/$refuse_key/pgdata/postmaster.pid"
	rm -rf "${RO_ROOT:?}/$refuse_key" 2>/dev/null || true
else
	echo "  skip refusal case: no un-chmod-able root-owned dir available here"
fi

echo "== PGPORT is validated as a bare TCP integer (injection/malformed rejected) =="
# Finding #4: $PGPORT is interpolated into the pg_ctl -o option string, which pg_ctl
# runs through a shell, so a non-integer PGPORT must be rejected BEFORE use rather
# than splicing extra options / shell metacharacters into the postmaster command.
# `url` exercises the same validation hermetically (no cluster touched).
pwn_marker="$WORK/pgport-pwn"
try_not "scoped up rejects a shell-injection PGPORT" pg "$REPO_A" PGPORT="5432; touch $pwn_marker" POSTGRES_DB=app_a -- --worktree up
try_not "scoped up rejects an option-injection PGPORT" pg "$REPO_A" PGPORT="5432 -k /tmp" POSTGRES_DB=app_a -- --worktree up
try_not "scoped up rejects a non-numeric PGPORT" pg "$REPO_A" PGPORT="abc" POSTGRES_DB=app_a -- --worktree up
try_not "scoped up rejects an out-of-range PGPORT" pg "$REPO_A" PGPORT="99999" POSTGRES_DB=app_a -- --worktree up
try_not "scoped up rejects PGPORT 0" pg "$REPO_A" PGPORT="0" POSTGRES_DB=app_a -- --worktree up
try_not "unscoped url rejects a malformed PGPORT" pg "$WORK" PGPORT="5432; id" -- url
try "the injection PGPORT never ran its shell payload" test ! -e "$pwn_marker"

echo "== POWBOX_PG_SCOPED_ROOT rejects whitespace / shell metacharacters =="
# Finding #4: the scoped root becomes the socket dir ($PG_SOCKDIR) interpolated
# UNQUOTED into pg_ctl -o (shell-executed), so a root with a space or a
# metacharacter must be rejected up front.
root_pwn="$WORK/root-pwn"
try_not "scoped up rejects a scoped root with a space" pg "$REPO_A" POWBOX_PG_SCOPED_ROOT="$WORK/bad root" POSTGRES_DB=app_a -- --worktree up
try_not "scoped up rejects a scoped root with shell metacharacters" pg "$REPO_A" POWBOX_PG_SCOPED_ROOT="\$(touch $root_pwn)" POSTGRES_DB=app_a -- --worktree up
try "the metacharacter scoped root never ran its shell payload" test ! -e "$root_pwn"

echo "== orphan prevention: up with a NEW explicit PGDATA while the scope's prior server runs FAILS =="
# Finding #3: a scope already has a running recorded cluster; a new `up` with a
# DIFFERENT explicit PGDATA would start a second server and orphan the prior one
# from scoped down/status (which resolve only the recorded markers). It must refuse
# (require an explicit stop) and leave both the running prior server and the markers
# intact — never start the new cluster.
REPO_F="$WORK/wt-f"
add_worktree "$MAIN_REPO" "$REPO_F" wt-f
url_f="$(pg "$REPO_F" POSTGRES_DB=app_f -- --worktree up | tail -1)"
data_f="$(pg "$REPO_F" -- --worktree status 2>&1 | sed -n 's/.*PGDATA=\([^)]*\)).*/\1/p')"
STARTED_DATADIRS+=("$data_f")
orphan_data="$WORK/orphan-pgdata"
try_not "up with a new explicit PGDATA while the scope runs is refused" pg "$REPO_F" PGDATA="$orphan_data" POSTGRES_DB=app_f -- --worktree up
try "refusal did not initialize the new cluster" test ! -e "$orphan_data/PG_VERSION"
rec_f="$(pg "$REPO_F" -- --worktree status 2>&1 | sed -n 's/.*PGDATA=\([^)]*\)).*/\1/p')"
try "prior server's markers untouched by the refusal" test "$rec_f" = "$data_f"
try "prior server still serves queries after the refusal" test "$(psql "$url_f" -tAc 'select 1' 2>/dev/null || true)" = "1"
pg "$REPO_F" -- --worktree down >/dev/null 2>&1 || true

echo "== plain scoped up RESUMES the recorded explicit data dir (running and after down) =="
# Codex review: after an explicit-PGDATA scoped `up`, the restart recipe `down`
# advertises is a PLAIN scoped `up`. It must resume the RECORDED instance — both
# while it still runs (no orphan refusal, same URL) and after a `down` (restart
# at the recorded data dir on the recorded port) — never fall back to the scoped
# default pgdata, which would strand the recorded cluster's data and reuse its
# port for a different cluster.
REPO_G="$WORK/wt-g"
add_worktree "$MAIN_REPO" "$REPO_G" wt-g
resume_data="$WORK/resume-pgdata"
url_g="$(pg "$REPO_G" PGDATA="$resume_data" POSTGRES_DB=app_g -- --worktree up | tail -1)"
STARTED_DATADIRS+=("$resume_data")
# Plain up while the recorded cluster RUNS resumes it rather than refusing.
url_g2="$(pg "$REPO_G" POSTGRES_DB=app_g -- --worktree up | tail -1)"
try "plain up resumes the running recorded instance (same URL)" test "$url_g2" = "$url_g"
rec_g="$(pg "$REPO_G" -- --worktree status 2>&1 | sed -n 's/.*PGDATA=\([^)]*\)).*/\1/p')"
try "plain up kept the recorded explicit data dir" test "$rec_g" = "$resume_data"
pg "$REPO_G" -- --worktree down >/dev/null 2>&1 || true
# Plain up after down RESTARTS the recorded data dir on the recorded port.
url_g3="$(pg "$REPO_G" POSTGRES_DB=app_g -- --worktree up | tail -1)"
try "plain up after down restarts on the recorded port (same URL)" test "$url_g3" = "$url_g"
try "restart serves from the recorded data dir" test -f "$resume_data/postmaster.pid"
rec_g2="$(pg "$REPO_G" -- --worktree status 2>&1 | sed -n 's/.*PGDATA=\([^)]*\)).*/\1/p')"
try "restart re-recorded the explicit data dir" test "$rec_g2" = "$resume_data"
try "restarted instance serves queries" test "$(psql "$url_g3" -tAc 'select 1' 2>/dev/null || true)" = "1"
pg "$REPO_G" -- --worktree down >/dev/null 2>&1 || true

# Durability settings of the server behind URL $1, as "fsync=..,full_page_writes=..,synchronous_commit=..".
durability_settings() {
	psql "$1" -tAc "select string_agg(name || '=' || setting, ',' order by name) from pg_settings where name in ('fsync', 'full_page_writes', 'synchronous_commit')" 2>/dev/null || true
}
NONDURABLE_SETTINGS="fsync=off,full_page_writes=off,synchronous_commit=off"
DURABLE_SETTINGS="fsync=on,full_page_writes=on,synchronous_commit=on"
status_datadir() { sed -n 's/.*PGDATA=\([^)]*\)).*/\1/p' <<<"$1"; }

echo "== task 088: a new cluster is non-durable by default, and says so =="
REPO_H="$WORK/wt-h"
add_worktree "$MAIN_REPO" "$REPO_H" wt-h
url_h="$(pg "$REPO_H" POSTGRES_DB=app_h -- --worktree up | tail -1)"
data_h="$(status_datadir "$(pg "$REPO_H" -- --worktree status 2>&1)")"
STARTED_DATADIRS+=("$data_h")
settings_h="$(durability_settings "$url_h")"
try "default cluster runs without durable writes ($settings_h)" test "$settings_h" = "$NONDURABLE_SETTINGS"
try "the cluster records itself as non-durable" grep -qx 'durability=nondurable' "$data_h/pg-dev-up.cluster"
status_h="$(pg "$REPO_H" -- --worktree status 2>&1)"
if [[ $status_h == *"cluster: non-durable"*"data on disk"* ]]; then ok "status reports a non-durable cluster on disk"; else ko "status does not report the cluster kind: $status_h"; fi
try_not "an explicit durability request on an existing non-durable cluster is refused" pg "$REPO_H" POWBOX_PG_DURABLE=1 POSTGRES_DB=app_h -- --worktree up
durable_h_err="$WORK/durable-h.err"
pg "$REPO_H" POWBOX_PG_DURABLE=1 POSTGRES_DB=app_h -- --worktree up >/dev/null 2>"$durable_h_err" || true
if grep -q "Remove it with 'pg-dev-up --worktree destroy'.*'pg-dev-up list' shows every cluster.*or give it another PGDATA" "$durable_h_err"; then ok "the refusal names the scoped destroy and list, and keeps the other remedy"; else ko "the refusal lacks destroy/list: $(cat "$durable_h_err")"; fi
try "the refused request left the cluster running" pg "$REPO_H" -- --worktree status
try_not "an invalid POWBOX_PG_DURABLE value is rejected" pg "$WORK" POWBOX_PG_DURABLE=maybe -- url

echo "== task 088: a non-durable leftover that cannot start is recreated, not a confusing failure =="
psql "$url_h" -qc 'create table leftover_marker (i int)' >/dev/null 2>&1 || true
# An unclean stop, then damage only a crash could explain: the next start fails.
"$BINDIR/pg_ctl" -D "$data_h" -m immediate -w stop >/dev/null 2>&1 || true
rm -f "$data_h/global/pg_control"
url_h2="$(pg "$REPO_H" POSTGRES_DB=app_h -- --worktree up 2>/dev/null | tail -1)"
try "up recreated the unstartable non-durable cluster (same URL)" test "$url_h2" = "$url_h"
try "the recreated cluster serves queries" test "$(psql "$url_h2" -tAc 'select 1' 2>/dev/null || true)" = "1"
try "the recreated cluster is empty (old table gone)" test "$(psql "$url_h2" -tAc "select count(*) from pg_class where relname = 'leftover_marker'" 2>/dev/null || true)" = "0"
try "the recreated cluster recorded its credentials afresh (task 089)" grep -qx 'database=app_h' "$data_h/pg-dev-up.cluster"
pg "$REPO_H" -- --worktree down >/dev/null 2>&1 || true

echo "== task 088: POWBOX_PG_DURABLE=1 keeps full durability, on disk, and is never discarded =="
REPO_I="$WORK/wt-i"
add_worktree "$MAIN_REPO" "$REPO_I" wt-i
url_i="$(pg "$REPO_I" POWBOX_PG_DURABLE=1 POWBOX_PG_RAM_ROOT="$RAM_ROOT" POSTGRES_DB=app_i -- --worktree up | tail -1)"
data_i="$(status_datadir "$(pg "$REPO_I" -- --worktree status 2>&1)")"
STARTED_DATADIRS+=("$data_i")
settings_i="$(durability_settings "$url_i")"
try "durable cluster keeps durable writes ($settings_i)" test "$settings_i" = "$DURABLE_SETTINGS"
case "$data_i" in "$SCOPED_ROOT"/*) ok "durable cluster lives on disk even with RAM available" ;; *) ko "durable cluster not on disk: $data_i" ;; esac
status_i="$(pg "$REPO_I" -- --worktree status 2>&1)"
if [[ $status_i == *"cluster: durable, data on disk"* ]]; then ok "status reports a durable cluster"; else ko "status does not report durability: $status_i"; fi
pg "$REPO_I" -- --worktree down >/dev/null 2>&1 || true
# The durability is the cluster's own: a later plain up keeps it.
url_i2="$(pg "$REPO_I" POWBOX_PG_RAM_ROOT="$RAM_ROOT" POSTGRES_DB=app_i -- --worktree up | tail -1)"
try "a plain up keeps the recorded durability" test "$(durability_settings "$url_i2")" = "$DURABLE_SETTINGS"
"$BINDIR/pg_ctl" -D "$data_i" -m immediate -w stop >/dev/null 2>&1 || true
rm -f "$data_i/global/pg_control"
try_not "an unstartable durable cluster fails up" pg "$REPO_I" POSTGRES_DB=app_i -- --worktree up
try "the unstartable durable cluster's data is left in place" test -s "$data_i/PG_VERSION"
# A cluster created before the record existed counts as durable: never discarded.
REPO_L="$WORK/wt-l"
add_worktree "$MAIN_REPO" "$REPO_L" wt-l
pg "$REPO_L" POSTGRES_DB=app_l -- --worktree up >/dev/null 2>&1
data_l="$(status_datadir "$(pg "$REPO_L" -- --worktree status 2>&1)")"
STARTED_DATADIRS+=("$data_l")
pg "$REPO_L" -- --worktree down >/dev/null 2>&1 || true
rm -f "$data_l/pg-dev-up.cluster"
url_l="$(pg "$REPO_L" POSTGRES_DB=app_l -- --worktree up | tail -1)"
try "a cluster without a record starts durable" test "$(durability_settings "$url_l")" = "$DURABLE_SETTINGS"
"$BINDIR/pg_ctl" -D "$data_l" -m immediate -w stop >/dev/null 2>&1 || true
rm -f "$data_l/global/pg_control"
try_not "an unstartable cluster without a record fails up" pg "$REPO_L" POSTGRES_DB=app_l -- --worktree up
try "the unrecorded cluster's data is left in place" test -s "$data_l/PG_VERSION"

echo "== task 088: RAM-backed storage holds a new cluster when available, else disk =="
REPO_J="$WORK/wt-j"
add_worktree "$MAIN_REPO" "$REPO_J" wt-j
url_j="$(pg "$REPO_J" POWBOX_PG_RAM_ROOT="$RAM_ROOT" POSTGRES_DB=app_j -- --worktree up | tail -1)"
data_j="$(status_datadir "$(pg "$REPO_J" POWBOX_PG_RAM_ROOT="$RAM_ROOT" -- --worktree status 2>&1)")"
STARTED_DATADIRS+=("$data_j")
case "$data_j" in "$RAM_ROOT/$(id -u)/"*/pgdata) ok "data dir in the per-user RAM base" ;; *) ko "data dir not in RAM: $data_j" ;; esac
try "per-user RAM base is owner-only (got $(stat -c '%a' "$RAM_ROOT/$(id -u)"))" test "$(stat -c '%a' "$RAM_ROOT/$(id -u)")" = 700
try "the RAM cluster runs non-durable" test "$(durability_settings "$url_j")" = "$NONDURABLE_SETTINGS"
status_j="$(pg "$REPO_J" POWBOX_PG_RAM_ROOT="$RAM_ROOT" -- --worktree status 2>&1)"
if [[ $status_j == *"non-durable"*"data in RAM"* ]]; then ok "status reports the RAM-backed cluster"; else ko "status does not report RAM storage: $status_j"; fi
printf '%s\n' "FATAL:  could not write to file \"pg_wal/xlogtemp\": No space left on device" >>"$data_j/server.log"
status_full="$(pg "$REPO_J" POWBOX_PG_RAM_ROOT="$RAM_ROOT" -- --worktree status 2>&1)"
# The sandbox RAM root has room, so only the log line speaks: past tense.
if [[ $status_full == *"THE RAM DISK WAS FULL"* ]]; then ok "status names a past full RAM disk as such"; else ko "status missed the full RAM disk: $status_full"; fi
if [[ $status_full == *"'pg-dev-up list' shows each one"*"for this one, 'pg-dev-up --worktree destroy'"*"larger POWBOX_PG_RAM_SIZE"*"POWBOX_PG_DURABLE=1"* ]]; then ok "the RAM-full remedy names list, the scoped destroy and the other remedies"; else ko "the RAM-full remedy lacks list/destroy: $status_full"; fi
pg "$REPO_J" -- --worktree down >/dev/null 2>&1 || true
# A container restart empties the RAM disk while the scoped marker (on disk)
# survives: status says so, and up recreates instead of failing.
rm -rf "${data_j:?}"
status_gone="$(pg "$REPO_J" POWBOX_PG_RAM_ROOT="$RAM_ROOT" -- --worktree status 2>&1 || true)"
if [[ $status_gone == *"data directory is gone"* ]]; then ok "status reports the vanished RAM data"; else ko "status missed the vanished data: $status_gone"; fi
url_j2="$(pg "$REPO_J" POWBOX_PG_RAM_ROOT="$RAM_ROOT" POSTGRES_DB=app_j -- --worktree up | tail -1)"
try "up recreates a cluster whose RAM data vanished (same URL)" test "$url_j2" = "$url_j"
try "the recreated RAM cluster serves queries" test "$(psql "$url_j2" -tAc 'select 1' 2>/dev/null || true)" = "1"
pg "$REPO_J" -- --worktree down >/dev/null 2>&1 || true
# Relaunched without RAM-backed storage at all: the same RAM root no longer
# exists, so the recorded RAM path cannot be recreated and up falls back to
# disk, still non-durable.
rm -rf "${data_j:?}"
mv "$RAM_ROOT" "$RAM_ROOT.away"
url_j3="$(pg "$REPO_J" POWBOX_PG_RAM_ROOT="$RAM_ROOT" POSTGRES_DB=app_j -- --worktree up | tail -1)"
data_j3="$(status_datadir "$(pg "$REPO_J" POWBOX_PG_RAM_ROOT="$RAM_ROOT" -- --worktree status 2>&1)")"
mv "$RAM_ROOT.away" "$RAM_ROOT"
STARTED_DATADIRS+=("$data_j3")
case "$data_j3" in "$SCOPED_ROOT"/*) ok "without RAM storage the cluster falls back to disk" ;; *) ko "no disk fallback: $data_j3" ;; esac
try "the disk fallback is still non-durable" test "$(durability_settings "$url_j3")" = "$NONDURABLE_SETTINGS"
pg "$REPO_J" -- --worktree down >/dev/null 2>&1 || true
check_small="$(pg "$WORK" POWBOX_PG_RAM_ROOT="$RAM_ROOT" POWBOX_PG_RAM_MIN_FREE_MB=999999999 -- check 2>&1 || true)"
if [[ $check_small == *"not available"*"MB free"* ]]; then ok "a RAM disk with too little room is not used"; else ko "too-small RAM disk not refused: $check_small"; fi
check_none="$(pg "$WORK" -- check 2>&1 || true)"
if [[ $check_none == *"not available"*"no RAM-backed storage"* ]]; then ok "missing RAM storage is reported"; else ko "missing RAM storage not reported: $check_none"; fi
try_not "a non-numeric POWBOX_PG_RAM_MIN_FREE_MB is rejected" pg "$WORK" POWBOX_PG_RAM_MIN_FREE_MB=lots -- url

echo "== task 088: a new cluster whose record cannot be written is recreated, on disk =="
# A full RAM disk can let initdb succeed and then fail the record write, leaving
# a cluster that reads as unrecorded (durable). Inject that one failure with an
# exported printf override that fails the record write once.
REPO_K="$WORK/wt-k"
add_worktree "$MAIN_REPO" "$REPO_K" wt-k
record_flag="$WORK/record-write-failed"
up_k_err="$WORK/up-k.err"
url_k="$(pg "$REPO_K" "BASH_FUNC_printf%%=() { if [[ \$1 == format=* ]] && [ ! -e '$record_flag' ]; then : >'$record_flag'; return 1; fi; builtin printf \"\$@\"; }" \
	POWBOX_PG_RAM_ROOT="$RAM_ROOT" POSTGRES_DB=app_k -- --worktree up 2>"$up_k_err" | tail -1 || true)"
data_k="$(status_datadir "$(pg "$REPO_K" POWBOX_PG_RAM_ROOT="$RAM_ROOT" -- --worktree status 2>&1)")"
STARTED_DATADIRS+=("$data_k")
try "the record write failure was injected" test -e "$record_flag"
ram_k="$(sed -n "s/.*just created at \(.*\) could not be recorded.*/\1/p" "$up_k_err")"
case "$ram_k" in "$RAM_ROOT"/*) ok "up recognised the half-made RAM cluster as its own" ;; *) ko "no recovery of the half-made cluster: $(cat "$up_k_err")" ;; esac
try "the half-made RAM cluster was discarded" test ! -e "${ram_k:-$RAM_ROOT/missing}/PG_VERSION"
case "$data_k" in "$SCOPED_ROOT"/*) ok "the retry put the cluster on disk" ;; *) ko "retry not on disk: $data_k" ;; esac
try "the recreated cluster is non-durable" test "$(durability_settings "$url_k")" = "$NONDURABLE_SETTINGS"
pg "$REPO_K" -- --worktree down >/dev/null 2>&1 || true

echo "== task 088: a non-empty directory that holds no cluster is left alone =="
user_dir="$WORK/not-a-cluster"
mkdir -p "$user_dir"
printf 'keep me\n' >"$user_dir/notes.txt"
up_nc_err="$WORK/up-nc.err"
try_not "up refuses a non-empty PGDATA without a cluster" pg "$WORK" PGDATA="$user_dir" -- --profile not-a-cluster up 2>"$up_nc_err"
if grep -q "not one pg-dev-up created; it was left alone" "$up_nc_err"; then ok "the refusal says the directory is not a pg-dev-up cluster"; else ko "misleading refusal: $(cat "$up_nc_err")"; fi
try "the user's file is intact" test "$(cat "$user_dir/notes.txt")" = "keep me"

echo "== task 088: the unscoped cluster gets the same non-durable mode =="
unscoped_data="$WORK/unscoped-pgdata"
unscoped_port="$(pick_free_port)"
url_un="$(pg "$WORK" PGDATA="$unscoped_data" PGPORT="$unscoped_port" -- up | tail -1)"
STARTED_DATADIRS+=("$unscoped_data")
try "unscoped cluster runs non-durable" test "$(durability_settings "$url_un")" = "$NONDURABLE_SETTINGS"
status_un="$(pg "$WORK" PGDATA="$unscoped_data" PGPORT="$unscoped_port" -- status 2>&1)"
if [[ $status_un == *"cluster: non-durable"* ]]; then ok "unscoped status reports the cluster kind"; else ko "unscoped status missing the kind: $status_un"; fi
pg "$WORK" PGDATA="$unscoped_data" PGPORT="$unscoped_port" -- down >/dev/null 2>&1 || true
help_text="$(pg "$WORK" -- help)"
if [[ $help_text == *POWBOX_PG_DURABLE* ]]; then ok "help documents POWBOX_PG_DURABLE"; else ko "help lost the durability section"; fi

# The `list --porcelain` row (tab-separated) of the cluster whose field $1 is $2.
list_row() {
	local rows
	rows="$(pg "$WORK" -- list --porcelain 2>/dev/null || true)"
	awk -F '\t' -v f="$1" -v want="$2" '$f == want && !done { print; done = 1 }' <<<"$rows"
}
# Field $2 of porcelain row $1.
row_field() { awk -F '\t' -v f="$2" '{ print $f }' <<<"$1"; }

echo "== task 089: url and status describe the credentials up recorded =="
REPO_M="$WORK/wt-m"
add_worktree "$MAIN_REPO" "$REPO_M" wt-m
top_m="$(git -C "$REPO_M" rev-parse --show-toplevel)"
url_m="$(pg "$REPO_M" POSTGRES_USER=appm POSTGRES_PASSWORD='s3c:r/t' POSTGRES_DB=app_m -- --worktree up | tail -1)"
data_m="$(status_datadir "$(pg "$REPO_M" -- --worktree status 2>&1)")"
STARTED_DATADIRS+=("$data_m")
try "a fresh shell's url prints the credentials up was given" test "$(pg "$REPO_M" -- --worktree url)" = "$url_m"
try "the remembered URL connects as the recorded role" test "$(psql "$(pg "$REPO_M" -- --worktree url)" -tAc 'select current_user || current_database()' 2>/dev/null || true)" = "appmapp_m"
try "the record moved to format 2" grep -qx 'format=2' "$data_m/pg-dev-up.cluster"
try "the record keeps the role and database" grep -qx 'user=appm' "$data_m/pg-dev-up.cluster"
try "the record keeps the password, percent-encoded" grep -qx 'password=s3c%3Ar%2Ft' "$data_m/pg-dev-up.cluster"
try "the record kept its durability through the rewrite" grep -qx 'durability=nondurable' "$data_m/pg-dev-up.cluster"
try "the data directory holding the password is owner-only" test "$(stat -c '%a' "$data_m")" = 700
url_conflict_err="$WORK/url-conflict.err"
try_not "url refuses when POSTGRES_DB disagrees with the record" pg "$REPO_M" POSTGRES_DB=other -- --worktree url 2>"$url_conflict_err"
if grep -q "POSTGRES_DB=other, but the cluster's database is app_m" "$url_conflict_err"; then ok "the refusal names both databases"; else ko "unclear refusal: $(cat "$url_conflict_err")"; fi
try "url with agreeing values still prints the URL" test "$(pg "$REPO_M" POSTGRES_USER=appm POSTGRES_DB=app_m -- --worktree url)" = "$url_m"
status_m="$(pg "$REPO_M" POSTGRES_PASSWORD=wrong -- --worktree status 2>&1)" || ko "status of the running cluster failed"
if [[ $status_m == *"credentials: role appm, database app_m"*"POSTGRES_PASSWORD differs"* ]]; then ok "status reports the recorded credentials and the disagreement"; else ko "status missed the credentials or the disagreement: $status_m"; fi
try "a plain up in a fresh shell keeps the recorded credentials" test "$(pg "$REPO_M" -- --worktree up 2>/dev/null | tail -1)" = "$url_m"
url_m2="$(pg "$REPO_M" POSTGRES_DB=app_m2 -- --worktree up 2>/dev/null | tail -1)"
try "up with a new database records it" test "$(pg "$REPO_M" -- --worktree url)" = "$url_m2"
case "$url_m2" in postgresql://appm:s3c%3Ar%2Ft@*/'app_m2?sslmode=disable') ok "the recorded role and password carry over to the new database" ;; *) ko "credentials did not carry over: $url_m2" ;; esac
try "the new database exists" test "$(psql "$url_m2" -tAc 'select current_database()' 2>/dev/null || true)" = "app_m2"
up_pw_err="$WORK/up-pw.err"
pg "$REPO_M" POSTGRES_PASSWORD=n3w-pass -- --worktree up >/dev/null 2>"$up_pw_err" || ko "up with a new password failed"
if grep -q "Recorded new credentials.*(replacing the previous password)" "$up_pw_err"; then ok "up says it recorded a changed password"; else ko "a changed password was recorded silently: $(cat "$up_pw_err")"; fi
if grep -q n3w-pass "$up_pw_err"; then ko "the notice prints the password"; else ok "the notice does not print the password"; fi
try "the record keeps the new password" grep -qx 'password=n3w-pass' "$data_m/pg-dev-up.cluster"
pg "$REPO_M" POSTGRES_PASSWORD='s3c:r/t' -- --worktree up >/dev/null 2>&1 || ko "restoring the password failed"
# A cluster recorded before task 089 (format 1, no credentials) remembers none.
sed -i '/^user=/d; /^password=/d; /^database=/d; s/^format=2$/format=1/' "$data_m/pg-dev-up.cluster"
try "a record without credentials leaves url to the environment" test "$(pg "$REPO_M" POSTGRES_USER=appm POSTGRES_PASSWORD='s3c:r/t' POSTGRES_DB=app_m2 -- --worktree url)" = "$url_m2"
if [[ "$(pg "$REPO_M" -- --worktree status 2>&1)" == *"credentials: not recorded"* ]]; then ok "status says the credentials are not recorded"; else ko "status claims recorded credentials"; fi
pg "$REPO_M" POSTGRES_USER=appm POSTGRES_PASSWORD='s3c:r/t' POSTGRES_DB=app_m2 -- --worktree up >/dev/null 2>&1
try "the next up records them into the old record" grep -qx 'user=appm' "$data_m/pg-dev-up.cluster"
# The unscoped cluster has the same memory: it keeps the record in its data dir.
unscoped_cred_data="$WORK/unscoped-cred-pgdata"
unscoped_cred_port="$(pick_free_port)"
url_uc="$(pg "$WORK" PGDATA="$unscoped_cred_data" PGPORT="$unscoped_cred_port" POSTGRES_USER=unu POSTGRES_DB=und -- up | tail -1)"
STARTED_DATADIRS+=("$unscoped_cred_data")
try "an unscoped url from a fresh shell prints the recorded credentials" test "$(pg "$WORK" PGDATA="$unscoped_cred_data" PGPORT="$unscoped_cred_port" -- url)" = "$url_uc"
pg "$WORK" PGDATA="$unscoped_cred_data" -- down >/dev/null 2>&1 || true

echo "== task 089: list shows every cluster, whose it is and whether it runs =="
row_m="$(list_row 11 "$data_m")"
try "list shows the worktree-scoped cluster" test -n "$row_m"
try "its kind is worktree" test "$(row_field "$row_m" 1)" = worktree
try "it is running" test "$(row_field "$row_m" 3)" = running
try "its owner is the worktree's toplevel" test "$(row_field "$row_m" 8)" = "$top_m"
try "its owner is present" test "$(row_field "$row_m" 7)" = present
try "it shows the recorded role and database" test "$(row_field "$row_m" 9)/$(row_field "$row_m" 10)" = "appm/app_m2"
key_m="$(row_field "$row_m" 2)"
try "it names the instance by its 16-hex key" test "${#key_m}" = 16
row_prof="$(list_row 8 ci-lane-1)"
try "a stopped profile instance is listed as such" test "$(row_field "$row_prof" 1)/$(row_field "$row_prof" 3)" = "profile/stopped"
row_l="$(list_row 11 "$data_l")"
try "a cluster without a pg-dev-up record is listed as unrecorded" test "$(row_field "$row_l" 5)" = unrecorded
human_list="$(pg "$WORK" -- list 2>/dev/null)"
if [[ $human_list == *"scoped instance $key_m, worktree $top_m"*"running on 127.0.0.1:"*"remove: pg-dev-up --instance $key_m destroy"* ]]; then ok "the human list names the owner, the state and the removal command"; else ko "human list unclear: $human_list"; fi
git -C "$MAIN_REPO" worktree remove --force "$REPO_M"
try "once the worktree is gone, list says so" test "$(row_field "$(list_row 11 "$data_m")" 7)" = gone
if [[ "$(pg "$WORK" -- list 2>/dev/null)" == *"worktree $top_m (which no longer exists)"* ]]; then ok "the human list flags the gone worktree"; else ko "gone worktree not flagged"; fi
# Read-only: list neither creates its roots nor touches existing markers.
pg "$WORK" POWBOX_PG_SCOPED_ROOT="$WORK/never-root" POWBOX_PG_RAM_ROOT="$WORK/never-ram" -- list >/dev/null 2>&1
try "list creates no scoped root" test ! -e "$WORK/never-root"
try "list creates no RAM base" test ! -e "$WORK/never-ram"
markers_state() { find "$SCOPED_ROOT" -maxdepth 2 -not -name pgdata -printf '%P %s %T@ %m\n' | sort; }
before_list="$(markers_state)"
pg "$WORK" -- list >/dev/null 2>&1
try "list leaves every marker as it was" test "$(markers_state)" = "$before_list"
# A concurrent up is not disturbed by repeated listing.
REPO_N="$WORK/wt-n"
add_worktree "$MAIN_REPO" "$REPO_N" wt-n
pg "$REPO_N" POSTGRES_DB=app_n -- --worktree up >"$WORK/n.out" 2>/dev/null &
pid_n=$!
for _ in 1 2 3 4 5 6; do pg "$WORK" -- list --porcelain >/dev/null 2>&1 || true; done
status_n=0
wait "$pid_n" || status_n=$?
data_n="$(status_datadir "$(pg "$REPO_N" -- --worktree status 2>&1 || true)")"
STARTED_DATADIRS+=("$data_n")
try "an up racing repeated lists succeeds" test "$status_n" -eq 0
try "and serves its database" test "$(psql "$(tail -1 "$WORK/n.out")" -tAc 'select current_database()' 2>/dev/null || true)" = "app_n"

echo "== task 089: an up that waited on a destroy finds the scope gone =="
# Stand in for a destroy holding the scope's .uplock: once the up blocks on the
# lock, remove the instance as destroy does, then release it.
wait_prof="destroyed-while-waiting"
wait_key="$(printf 'profile\0%s\0%s\0' "${CONTAINER_NAME:-}" "$wait_prof" | sha256sum | cut -c1-16)"
wait_inst="$SCOPED_ROOT/$wait_key"
(umask 077 && mkdir -p "$wait_inst")
lock_held="$WORK/wait-lock-held"
lock_release="$WORK/wait-lock-release"
(
	exec 9>"$wait_inst/.uplock"
	flock 9
	: >"$lock_held"
	# No child of the holder may inherit fd 9 (hence the fork-free loop and the
	# 9>&- on sleep): the blocked check below counts open descriptors on the lock
	# file, and a second one must be the up's.
	for ((i = 0; i < 300; i++)); do
		[ ! -e "$lock_release" ] || break
		sleep 0.1 9>&-
	done
	rm -f "$wait_inst/.uplock" 9>&-
	rmdir "$wait_inst" 9>&-
) &
pid_holder=$!
for _ in $(seq 100); do
	[ ! -e "$lock_held" ] || break
	sleep 0.1
done
STARTED_DATADIRS+=("$wait_inst/pgdata")
wait_err="$WORK/wait-up.err"
pg "$NONGIT" -- --profile "$wait_prof" up >/dev/null 2>"$wait_err" &
pid_wait_up=$!
# The up is blocked once a second process holds the lock file open.
blocked=""
for _ in $(seq 100); do
	if [ "$(find /proc/[0-9]*/fd -lname "$wait_inst/.uplock" 2>/dev/null | wc -l)" -ge 2 ]; then
		blocked=yes
		break
	fi
	sleep 0.1
done
try "the up blocked on the scope's lock" test -n "$blocked"
: >"$lock_release"
wait "$pid_holder" || true
status_wait=0
wait "$pid_wait_up" || status_wait=$?
try "the up that waited fails" test "$status_wait" -ne 0
if grep -q "destroyed while this 'up' waited for it" "$wait_err"; then ok "it says the scope was destroyed meanwhile"; else ko "unclear failure: $(cat "$wait_err")"; fi
try "it did not re-create the instance" test ! -e "$wait_inst"

echo "== task 089: destroy removes only what pg-dev-up created and marked =="
try_not "destroy refuses a non-empty PGDATA that holds no cluster" pg "$WORK" PGDATA="$user_dir" -- destroy
try "the user's file survives" test "$(cat "$user_dir/notes.txt")" = "keep me"
ln -s "$data_n" "$WORK/link-to-cluster"
try_not "destroy refuses a PGDATA that is a symbolic link" pg "$WORK" PGDATA="$WORK/link-to-cluster" -- destroy
try_not "an unscoped destroy refuses a scoped instance's data dir" pg "$WORK" PGDATA="$data_n" -- destroy
case "$data_n" in "$SCOPED_ROOT"/*) ok "the scoped data dir is under the scoped root" ;; *) ko "scoped data dir elsewhere: $data_n" ;; esac
try_not "it refuses one spelled with // and ." pg "$WORK" PGDATA="$SCOPED_ROOT/.//${data_n#"$SCOPED_ROOT"/}" -- destroy
try_not "a scoped destroy refuses an explicit PGDATA naming another directory" pg "$REPO_N" PGDATA="$user_dir" -- --worktree destroy
try "the refused destroys left the cluster running" pg "$REPO_N" -- --worktree status
destroy_l_err="$WORK/destroy-l.err"
try_not "destroy refuses a cluster without pg-dev-up's record" pg "$REPO_L" -- --worktree destroy 2>"$destroy_l_err"
if grep -q "nothing proves pg-dev-up created it" "$destroy_l_err"; then ok "the refusal says why"; else ko "unclear refusal: $(cat "$destroy_l_err")"; fi
try "the unrecorded cluster's data is untouched" test -s "$data_l/PG_VERSION"
try "its scope's markers are untouched" test -s "$(dirname "$data_l")/datadir"
try_not "--instance cannot create a cluster" pg "$WORK" -- --instance "$key_m" up
try_not "--instance rejects a malformed key" pg "$WORK" -- --instance not-a-key destroy
port_m="$(row_field "$row_m" 4)"
pid_m="$(sed -n 1p "$data_m/postmaster.pid")"
try "a running cluster whose worktree is gone is destroyed by its key" pg "$WORK" -- --instance "$key_m" destroy
try_not "its postmaster was stopped" kill -0 "$pid_m"
try_not "its port no longer answers" bash -c "exec 3<>/dev/tcp/127.0.0.1/$port_m" 2>/dev/null
try "its data directory is gone" test ! -e "$data_m"
try "its instance markers are gone" test ! -e "$SCOPED_ROOT/$key_m"
try "list no longer shows it" test -z "$(list_row 2 "$key_m")"
try "destroying it again is a no-op success" pg "$WORK" -- --instance "$key_m" destroy
try "a worktree's own scoped destroy removes it" pg "$REPO_N" -- --worktree destroy
try "its data directory is gone too" test ! -e "$data_n"
try_not "and scoped status no longer finds it" pg "$REPO_N" -- --worktree status
ln -s "$unscoped_cred_data" "$WORK/link-to-unscoped"
try_not "destroy refuses a symbolic link spelled with a trailing slash" pg "$WORK" PGDATA="$WORK/link-to-unscoped/" -- destroy
try_not "destroy refuses a symbolic link given as a relative path" pg "$WORK" PGDATA=link-to-unscoped -- destroy
try "the linked cluster survives" test -s "$unscoped_cred_data/PG_VERSION"
try "an unscoped destroy removes the cluster at its explicit PGDATA" pg "$WORK" PGDATA="$unscoped_cred_data" -- destroy
try "that data directory is gone" test ! -e "$unscoped_cred_data"
mkdir "$WORK/empty-explicit"
try "destroy of an empty explicit PGDATA succeeds" pg "$WORK" PGDATA="$WORK/empty-explicit" -- destroy
try "and leaves that directory in place" test -d "$WORK/empty-explicit"
# A scope's recorded explicit data dir lies outside the scoped root, but is still
# the scope's: only its scoped destroy, which removes the markers too, takes it.
REPO_P="$WORK/wt-p"
add_worktree "$MAIN_REPO" "$REPO_P" wt-p
explicit_p="$WORK/explicit-p-pgdata"
STARTED_DATADIRS+=("$explicit_p")
pg "$REPO_P" PGDATA="$explicit_p" POSTGRES_DB=app_p -- --worktree up >/dev/null 2>&1 || ko "scoped up with an explicit PGDATA failed"
try_not "an unscoped destroy refuses the data dir a scope recorded" pg "$WORK" PGDATA="$explicit_p" -- destroy
try "the scope's cluster survives" test -s "$explicit_p/PG_VERSION"
try "the scope's own destroy removes it" pg "$REPO_P" -- --worktree destroy
try "its explicit data dir is gone" test ! -e "$explicit_p"
# A scope can record an unscoped DEFAULT location as its explicit PGDATA (here
# the sandboxed RAM default; the disk default is the real /tmp/pgdata, which
# this suite never touches). A plain destroy must refuse it rather than take the
# scope's cluster and strand its markers, and list must show it once, as the
# scope's. Skipped while a real /tmp/pgdata exists, since a plain destroy also
# judges that location.
REPO_Q="$WORK/wt-q"
add_worktree "$MAIN_REPO" "$REPO_Q" wt-q
default_ram="$RAM_ROOT/$(id -u)/pgdata"
STARTED_DATADIRS+=("$default_ram")
pg "$REPO_Q" PGDATA="$default_ram" POWBOX_PG_RAM_ROOT="$RAM_ROOT" POSTGRES_DB=app_q -- --worktree up >/dev/null 2>&1 || ko "scoped up at the unscoped RAM default failed"
rows_q="$(pg "$WORK" POWBOX_PG_RAM_ROOT="$RAM_ROOT" -- list --porcelain 2>/dev/null | awk -F '\t' -v d="$default_ram" '$11 == d')"
try "list shows a scope's cluster at an unscoped default once" test "$(grep -c . <<<"$rows_q")" -eq 1
try "and as the scope's, not unscoped" test "$(row_field "$rows_q" 1)" = worktree
if [ -e /tmp/pgdata ] || [ -L /tmp/pgdata ]; then
	echo "  skip: a plain destroy is not exercised while /tmp/pgdata exists"
else
	destroy_q_err="$WORK/destroy-q.err"
	try_not "a plain destroy refuses a scope's cluster at an unscoped default" pg "$WORK" POWBOX_PG_RAM_ROOT="$RAM_ROOT" -- destroy 2>"$destroy_q_err"
	if grep -q -- "--instance $(row_field "$rows_q" 2) destroy" "$destroy_q_err"; then ok "the refusal names the scoped destroy"; else ko "unclear refusal: $(cat "$destroy_q_err")"; fi
	try "the scope's cluster survives" test -s "$default_ram/PG_VERSION"
	# The non-destroying unscoped verbs leave a scope's cluster alone too: `down`
	# would stop it, `status`/`url` would describe it on 5432, and `up` would
	# take it over there. Each refuses and names how to reach it instead.
	key_q="$(row_field "$rows_q" 2)"
	verb_q_err="$WORK/verb-q.err"
	try_not "a plain down refuses a scope's cluster at an unscoped default" pg "$WORK" POWBOX_PG_RAM_ROOT="$RAM_ROOT" -- down 2>"$verb_q_err"
	if grep -q -- "--instance $key_q down" "$verb_q_err"; then ok "the refusal names the scoped command"; else ko "unclear refusal: $(cat "$verb_q_err")"; fi
	try "the scope's cluster still runs" pg "$REPO_Q" POWBOX_PG_RAM_ROOT="$RAM_ROOT" -- --worktree status
	try_not "a plain status refuses it" pg "$WORK" POWBOX_PG_RAM_ROOT="$RAM_ROOT" -- status
	try_not "a plain url refuses it" pg "$WORK" POWBOX_PG_RAM_ROOT="$RAM_ROOT" -- url
	try_not "a plain up refuses to take it over" pg "$WORK" POWBOX_PG_RAM_ROOT="$RAM_ROOT" -- up
	try "--instance status still reaches it" pg "$WORK" POWBOX_PG_RAM_ROOT="$RAM_ROOT" -- --instance "$key_q" status
fi
# An explicit unscoped PGDATA naming a scope's data dir is refused the same way.
try_not "an unscoped status refuses an explicit PGDATA naming a scope's data" pg "$WORK" PGDATA="$default_ram" POWBOX_PG_RAM_ROOT="$RAM_ROOT" -- status
try_not "an unscoped down refuses it" pg "$WORK" PGDATA="$default_ram" POWBOX_PG_RAM_ROOT="$RAM_ROOT" -- down
try_not "an unscoped up refuses it" pg "$WORK" PGDATA="$default_ram" POWBOX_PG_RAM_ROOT="$RAM_ROOT" -- up
try "the scope's cluster survives them" pg "$REPO_Q" POWBOX_PG_RAM_ROOT="$RAM_ROOT" -- --worktree status
try "the scope's own destroy removes it" pg "$REPO_Q" POWBOX_PG_RAM_ROOT="$RAM_ROOT" -- --worktree destroy
try "the unscoped RAM default is gone" test ! -e "$default_ram"
# A scope whose RAM cluster was stopped and which then came up on an explicit
# disk PGDATA still leaves that RAM data behind, holding memory: list shows it
# beside the scope's recorded cluster, under the same worktree, and the scoped
# destroy removes both.
REPO_R="$WORK/wt-r"
add_worktree "$MAIN_REPO" "$REPO_R" wt-r
pg "$REPO_R" POWBOX_PG_RAM_ROOT="$RAM_ROOT" POSTGRES_DB=app_r -- --worktree up >/dev/null 2>&1 || ko "RAM-backed scoped up failed"
ram_r="$(status_datadir "$(pg "$REPO_R" POWBOX_PG_RAM_ROOT="$RAM_ROOT" -- --worktree status 2>&1)")"
STARTED_DATADIRS+=("$ram_r")
pg "$REPO_R" POWBOX_PG_RAM_ROOT="$RAM_ROOT" -- --worktree down >/dev/null 2>&1 || true
explicit_r="$WORK/explicit-r-pgdata"
STARTED_DATADIRS+=("$explicit_r")
pg "$REPO_R" PGDATA="$explicit_r" POWBOX_PG_RAM_ROOT="$RAM_ROOT" POSTGRES_DB=app_r -- --worktree up >/dev/null 2>&1 || ko "scoped up on an explicit disk PGDATA failed"
rows_r="$(pg "$WORK" POWBOX_PG_RAM_ROOT="$RAM_ROOT" -- list --porcelain 2>/dev/null)"
try "the RAM cluster is under the scoped RAM base" test "${ram_r#"$RAM_ROOT"/}" != "$ram_r"
try "list shows the scope's recorded disk cluster" test -n "$(awk -F '\t' -v d="$explicit_r" '$11 == d' <<<"$rows_r")"
try "and the RAM data it left behind" test "$(awk -F '\t' -v d="$ram_r" '$11 == d { print $6 }' <<<"$rows_r")" = ram
row_r_ram="$(awk -F '\t' -v d="$ram_r" '$11 == d' <<<"$rows_r")"
row_r_disk="$(awk -F '\t' -v d="$explicit_r" '$11 == d' <<<"$rows_r")"
try "the RAM leftover is listed under its scope's worktree" test "$(row_field "$row_r_ram" 1)/$(row_field "$row_r_ram" 7)/$(row_field "$row_r_ram" 8)" = "worktree/present/$(git -C "$REPO_R" rev-parse --show-toplevel)"
try "under the same key as the scope's recorded cluster" test "$(row_field "$row_r_ram" 2)" = "$(row_field "$row_r_disk" 2)"
try "the recorded disk cluster is running" test "$(row_field "$row_r_disk" 3)" = running
try "the RAM leftover is stopped" test "$(row_field "$row_r_ram" 3)" = stopped
try "the scoped destroy removes both" pg "$REPO_R" POWBOX_PG_RAM_ROOT="$RAM_ROOT" -- --worktree destroy
try "the explicit disk cluster is gone" test ! -e "$explicit_r"
try "the RAM leftover is gone" test ! -e "$ram_r"
# RAM-backed data that no instance under this scoped root records (here: made
# under another scoped root) is listed and destroyable by its key.
REPO_O="$WORK/wt-o"
add_worktree "$MAIN_REPO" "$REPO_O" wt-o
pg "$REPO_O" POWBOX_PG_SCOPED_ROOT="$WORK/other-root" POWBOX_PG_RAM_ROOT="$RAM_ROOT" POSTGRES_DB=app_o -- --worktree up >/dev/null 2>&1
data_o="$(status_datadir "$(pg "$REPO_O" POWBOX_PG_SCOPED_ROOT="$WORK/other-root" POWBOX_PG_RAM_ROOT="$RAM_ROOT" -- --worktree status 2>&1)")"
STARTED_DATADIRS+=("$data_o")
row_o="$(pg "$WORK" POWBOX_PG_RAM_ROOT="$RAM_ROOT" -- list --porcelain 2>/dev/null | awk -F '\t' -v d="$data_o" '$11 == d')"
try "RAM data without an instance here is listed with an unknown owner" test "$(row_field "$row_o" 1)/$(row_field "$row_o" 7)" = "scoped/unknown"
try "it is destroyable by its key" pg "$WORK" POWBOX_PG_RAM_ROOT="$RAM_ROOT" -- --instance "$(row_field "$row_o" 2)" destroy
try "its RAM data is gone" test ! -e "$data_o"
echo "== task 089a: remedy messages name the destroy form that fits the cluster =="
# An unscoped cluster at an explicit PGDATA is removed by the unscoped destroy
# given that PGDATA; a profile's by its own scoped destroy.
explicit_ram="$WORK/ram-root/explicit ram"
explicit_port="$(pick_free_port)"
STARTED_DATADIRS+=("$explicit_ram")
pg "$WORK" PGDATA="$explicit_ram" PGPORT="$explicit_port" POWBOX_PG_RAM_ROOT="$RAM_ROOT" -- up >/dev/null 2>&1 || ko "unscoped up at an explicit RAM PGDATA failed"
printf '%s\n' "FATAL:  could not write to file \"pg_wal/xlogtemp\": No space left on device" >>"$explicit_ram/server.log"
status_xr="$(pg "$WORK" PGDATA="$explicit_ram" PGPORT="$explicit_port" POWBOX_PG_RAM_ROOT="$RAM_ROOT" -- status 2>&1 || true)"
explicit_destroy="PGDATA=$(printf '%q' "$explicit_ram") pg-dev-up destroy"
if [[ $status_xr == *"for this one, '$explicit_destroy'"* ]]; then ok "the RAM-full remedy names the destroy with the explicit PGDATA"; else ko "the RAM-full remedy misses the explicit form: $status_xr"; fi
durable_xr_err="$WORK/durable-xr.err"
try_not "a durable up on the explicit non-durable cluster is refused" pg "$WORK" PGDATA="$explicit_ram" PGPORT="$explicit_port" POWBOX_PG_DURABLE=1 POWBOX_PG_RAM_ROOT="$RAM_ROOT" -- up 2>"$durable_xr_err"
if grep -qF "Remove it with '$explicit_destroy'" "$durable_xr_err"; then ok "the durability refusal names the destroy with the explicit PGDATA"; else ko "the durability refusal misses the explicit form: $(cat "$durable_xr_err")"; fi
try "the named destroy removes it" pg "$WORK" PGDATA="$explicit_ram" POWBOX_PG_RAM_ROOT="$RAM_ROOT" -- destroy
try "its data directory is gone" test ! -e "$explicit_ram"
pg "$NONGIT" POSTGRES_DB=app_pa -- --profile p089a up >/dev/null 2>&1 || ko "profile up failed"
data_pa="$(status_datadir "$(pg "$NONGIT" -- --profile p089a status 2>&1)")"
STARTED_DATADIRS+=("$data_pa")
durable_pa_err="$WORK/durable-pa.err"
try_not "a durable up on a non-durable profile cluster is refused" pg "$NONGIT" POWBOX_PG_DURABLE=1 -- --profile p089a up 2>"$durable_pa_err"
if grep -qF "Remove it with 'pg-dev-up --profile p089a destroy'" "$durable_pa_err"; then ok "the durability refusal names the profile's destroy"; else ko "the durability refusal misses the profile form: $(cat "$durable_pa_err")"; fi
try "the profile's destroy removes it" pg "$NONGIT" -- --profile p089a destroy
try "its data directory is gone" test ! -e "$data_pa"
help_089="$(pg "$WORK" -- help)"
if [[ $help_089 == *"pg-dev-up destroy"*"pg-dev-up list"* ]]; then ok "help documents destroy and list"; else ko "help lacks destroy/list"; fi

echo "== task 091a: a cluster another PostgreSQL major created =="
# A data directory starts only under the major that created it. No installed
# server can start one whose PG_VERSION names an absent major, which stands in
# for a cluster that outlived an image with an older major.
newest_major="${BINDIR%/bin}"
newest_major="${newest_major##*/}"
absent_major=99
if [ -e "/usr/lib/postgresql/$absent_major" ]; then
	ko "PostgreSQL $absent_major is installed, so it cannot stand in for an absent major"
fi
other_nd="$WORK/other-major-nondurable"
other_nd_port="$(pick_free_port)"
STARTED_DATADIRS+=("$other_nd")
url_ond="$(pg "$WORK" PGDATA="$other_nd" PGPORT="$other_nd_port" -- up 2>/dev/null | tail -1)"
psql "$url_ond" -qc 'create table old_major_marker (i int)' >/dev/null 2>&1 || ko "could not write to the cluster made for the other-major case"
pg "$WORK" PGDATA="$other_nd" PGPORT="$other_nd_port" -- down >/dev/null 2>&1 || true
printf '%s\n' "$absent_major" >"$other_nd/PG_VERSION"
status_ond="$(pg "$WORK" PGDATA="$other_nd" PGPORT="$other_nd_port" -- status 2>&1 || true)"
if [[ $status_ond == *"created by PostgreSQL $absent_major, whose server this container does not have; the next 'up' recreates it empty with PostgreSQL $newest_major."* ]]; then ok "status says a non-durable cluster of an absent major is recreated by the next up"; else ko "status does not explain the other major: $status_ond"; fi
ond_err="$WORK/other-major-nd.err"
url_ond2="$(pg "$WORK" PGDATA="$other_nd" PGPORT="$other_nd_port" -- up 2>"$ond_err" | tail -1)"
if grep -qF "The non-durable cluster at $other_nd was created by PostgreSQL $absent_major, whose server this container does not have" "$ond_err" && grep -qF "so recreating it empty with PostgreSQL $newest_major." "$ond_err"; then ok "up says why it recreates the non-durable cluster"; else ko "up does not explain the recreation: $(cat "$ond_err")"; fi
try "the recreated cluster is the newest major's" test "$(cat "$other_nd/PG_VERSION" 2>/dev/null)" = "$newest_major"
try "the recreated cluster is empty (old table gone)" test "$(psql "$url_ond2" -tAc "select count(*) from pg_class where relname = 'old_major_marker'" 2>/dev/null || true)" = "0"
pg "$WORK" PGDATA="$other_nd" PGPORT="$other_nd_port" -- down >/dev/null 2>&1 || true

other_d="$WORK/other-major-durable"
other_d_port="$(pick_free_port)"
STARTED_DATADIRS+=("$other_d")
pg "$WORK" PGDATA="$other_d" PGPORT="$other_d_port" POWBOX_PG_DURABLE=1 -- up >/dev/null 2>&1 || ko "durable up for the other-major case failed"
pg "$WORK" PGDATA="$other_d" PGPORT="$other_d_port" -- down >/dev/null 2>&1 || true
printf '%s\n' "$absent_major" >"$other_d/PG_VERSION"
od_err="$WORK/other-major-d.err"
try_not "up refuses a durable cluster of an absent major" pg "$WORK" PGDATA="$other_d" PGPORT="$other_d_port" -- up 2>"$od_err"
if grep -qF "The durable cluster at $other_d was created by PostgreSQL $absent_major, whose server this container does not have" "$od_err" &&
	grep -qF "sudo apt-get update && sudo apt-get install -y postgresql-$absent_major" "$od_err" &&
	grep -qF "remove it with 'PGDATA=$(printf '%q' "$other_d") pg-dev-up destroy'" "$od_err"; then
	ok "the refusal names the major, the old server's install and the destroy that fits"
else
	ko "the refusal lacks the major, the install or the destroy: $(cat "$od_err")"
fi
try "the refused cluster's data is left in place" test "$(cat "$other_d/PG_VERSION" 2>/dev/null)" = "$absent_major"
try "the refusal started no server" test ! -e "$other_d/postmaster.pid"
status_od="$(pg "$WORK" PGDATA="$other_d" PGPORT="$other_d_port" -- status 2>&1 || true)"
if [[ $status_od == *"created by PostgreSQL $absent_major, whose server this container does not have, so 'up' cannot start it."* ]]; then ok "status says up cannot start the durable cluster"; else ko "status does not explain the durable other-major cluster: $status_od"; fi
rm -f "$other_d/pg-dev-up.cluster"
pg "$WORK" PGDATA="$other_d" PGPORT="$other_d_port" -- up >/dev/null 2>"$od_err" || true
if grep -qF "delete $other_d yourself" "$od_err"; then ok "for an unrecorded cluster the refusal says destroy cannot remove it"; else ko "the unrecorded refusal names a destroy that would refuse: $(cat "$od_err")"; fi

# Scoped: the refusal comes after the scope's rollback trap is armed, and must
# leave the scope's markers describing the same cluster.
pg "$NONGIT" POWBOX_PG_DURABLE=1 -- --profile p091a up >/dev/null 2>&1 || ko "durable profile up for the other-major case failed"
data_om="$(status_datadir "$(pg "$NONGIT" -- --profile p091a status 2>&1)")"
STARTED_DATADIRS+=("$data_om")
pg "$NONGIT" -- --profile p091a down >/dev/null 2>&1 || true
printf '%s\n' "$absent_major" >"$data_om/PG_VERSION"
om_err="$WORK/other-major-profile.err"
try_not "a scoped up refuses a durable cluster of an absent major" pg "$NONGIT" -- --profile p091a up 2>"$om_err"
if grep -qF "remove it with 'pg-dev-up --profile p091a destroy'" "$om_err"; then ok "the scoped refusal names the profile's destroy"; else ko "the scoped refusal misses the profile form: $(cat "$om_err")"; fi
try "the scope still resolves the same data directory" test "$(status_datadir "$(pg "$NONGIT" -- --profile p091a status 2>&1)")" = "$data_om"
try "the profile's destroy removes the other-major cluster" pg "$NONGIT" -- --profile p091a destroy

# With an older major's server installed beside the newest, up starts that
# major's cluster with it; only a host with two majors can show this.
older_major=""
for d in /usr/lib/postgresql/*/bin; do
	[ -x "$d/initdb" ] && [ "$d" != "$BINDIR" ] || continue
	m="${d%/bin}"
	older_major="${m##*/}"
done
if [ -z "$older_major" ]; then
	echo "  skip an older installed major's cluster starts with that major (only PostgreSQL $newest_major is installed)"
else
	older_dir="$WORK/older-major"
	older_port="$(pick_free_port)"
	STARTED_DATADIRS+=("$older_dir")
	"/usr/lib/postgresql/$older_major/bin/initdb" -D "$older_dir" -U postgres --auth=trust --locale=C --encoding=UTF8 >/dev/null 2>&1 || ko "initdb $older_major failed"
	older_err="$WORK/older-major.err"
	url_older="$(pg "$WORK" PGDATA="$older_dir" PGPORT="$older_port" -- up 2>"$older_err" | tail -1)"
	if grep -qF "created by PostgreSQL $older_major; starting it with that major's server" "$older_err"; then ok "up says it starts the PostgreSQL $older_major cluster with that major"; else ko "up does not name the older major: $(cat "$older_err")"; fi
	try "the running server is PostgreSQL $older_major" test "$(psql "$url_older" -tAc 'show server_version_num' 2>/dev/null | cut -c1-2)" = "$older_major"
	status_older="$(pg "$WORK" PGDATA="$older_dir" PGPORT="$older_port" -- status 2>&1 || true)"
	if [[ $status_older == *"created by PostgreSQL $older_major and starts with that major's server"* ]]; then ok "status says which major's server starts it"; else ko "status does not name the older major: $status_older"; fi
	try "the newest major's tools stop the older server" pg "$WORK" PGDATA="$older_dir" PGPORT="$older_port" -- down
	try "the older server is stopped" test ! -e "$older_dir/postmaster.pid"
fi

echo "== unscoped invocations keep the historical port and credentials =="
# PGDATA names an empty spot, so a real unscoped cluster in this container (and
# the credentials it recorded) can never leak into the expected default URL.
url_plain="$(pg "$WORK" PGDATA="$WORK/no-cluster-here" -- url)"
try "unscoped URL keeps port 5432 and the default credentials, and adds sslmode=disable" test "$url_plain" = "postgresql://postgres:postgres@127.0.0.1:5432/postgres?sslmode=disable"
# Task 035, DEFAULT (unscoped) path: the same single construction site feeds
# `up`, `url`, and `url --export`, so the parameter and its eval round-trip must
# hold here too — `url` alone is hermetic (it touches no cluster).
exp_plain="$(pg "$WORK" PGDATA="$WORK/no-cluster-here" -- url --export)"
rt_plain="$(eval_export "$exp_plain")"
try "unscoped url --export round-trips through eval" test "$rt_plain" = "$url_plain"

echo
echo "pg-dev-up scoped: $pass passed, $fail failed."
[ "$fail" -eq 0 ]
