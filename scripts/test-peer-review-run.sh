#!/usr/bin/env bash
set -uo pipefail

# Hermetic unit test for the peer-review-run helper (docker/shared/peer-review-run).
#
# No real providers, no image, no network: fake `claude` and `codex` binaries on
# a per-case PATH stand in for the peers. Each fake records the argv it was given
# and the stdin it received, so the test can prove the argument construction,
# literal (never shell-eval'd) prompt handling, read-only permission flags, JSON
# normalization, Codex progress forwarding, timeout/retry policy, process-group
# reaping, and path containment — in BOTH directions (Claude reviewing, Codex
# reviewing), not one shared happy path. A fake `muse` covers the optional third
# reviewer the same way (section 18), and a fake `agy` the optional Antigravity
# one (section 21, at the end).
#
# Covered:
#   (1) codex passed + live --json progress forwarded to stderr
#   (2) claude passed, buffered (liveProgress:false), read-only argv asserted,
#       literal prompt delivered on stdin verbatim
#   (3) issues verdict (both providers)
#   (4) unavailable — missing binary, and an auth/usage message (no retry)
#   (5) timeout — deadline enforced, process TREE reaped (grandchild sleeper gone)
#   (6) malformed/error-envelope response → forfeited (distinct from failed),
#       NEVER a pass — a pass token in an error/non-result envelope is rejected
#   (7) forfeited — exit 0 with empty / no-verdict output (never a false pass);
#       a complete message without a verdict keeps its prose in proseFile while
#       reviewFile stays null, and an empty or malformed one keeps none (the
#       restate request that verdict-less message triggers is section 20)
#   (8) retry policy is a TRANSIENT ALLOWLIST — a POSITIVELY transient failure
#       (network/5xx/timeout) is retried ONCE with a NEW attempt dir and recovers;
#       two transient failures → failed (retry exhausted); a deterministic
#       bad-flag/usage failure is NOT retried; an UNCLASSIFIED non-zero exit
#       (no transient signal) is NOT retried either (8d); and elapsedSeconds is
#       the TOTAL across both attempts, not the final attempt alone (8e)
#   (9) codex without --json support → buffered (liveProgress:false), still runs
#  (10) containment/usage — artifact-root inside the worktree rejected (a physical
#       in-worktree target, an in-worktree SYMLINK that resolves out (10h), and a
#       `..`-escaping spelling through such a symlink (10h2)), bad flags exit 64,
#       0700 attempt dirs, prompt copied into the attempt
#       dir, `--help` proved to cover the whole header comment and no code (its
#       line range is hand-maintained, so both edges are derived from the helper
#       rather than restated), an invalid --timeout exits 64 BEFORE the session
#       dir is created (a usage error never litters the artifact root), the Codex capability probe
#       is bounded by --timeout so a hung `codex exec --help` cannot stall past
#       the deadline (10i), and the Claude peer's login-PRIMARY/key-FALLBACK auth
#       precedence is driven by the runner: the login wins in one attempt when it
#       works (10j-login), the key is used directly when there is no login
#       (10j-nologin), an expired/limited login falls back to the key on a second
#       attempt (10j-fallback), with neither working the peer stays unavailable
#       (10j-nofallback), and a MISSING binary does not trigger a spurious
#       key-fallback attempt (10j-missingbin)
#  (11) failure-path reaping (non-timeout stray reaped), a stubborn TERM-ignoring
#       descendant escalated to KILL and actually dies, sibling isolation proven
#       BEHAVIORALLY AND HONESTLY (a fake provider probes a sibling's planted
#       secret two ways: through HANDED paths — argv/stdin/--cd/--output-last-message
#       — where it comes up empty, AND by DELIBERATE ../.. traversal to the shared
#       artifact-root where a same-UID reader with no mount-namespace sandbox CAN
#       reach it; the test asserts the by-default guarantee without pretending the
#       nesting is traversal-proof), anchored verdict + ISSUES-precedence (no
#       example-token false-pass; a MIXED verdict line — pass token then issue
#       token, e.g. "APPROVED, CHANGES REQUIRED", including one whose pass token
#       is itself a negated alias, "NO ISSUES, CHANGES REQUIRED" — resolves to
#       issues, while negated pass language like "no issues found" still
#       passes), and the
#       read-only tool-set / no-persistence flags for both providers (Claude
#       restricted to native read tools passed one-rule-per-argv-element, no
#       Bash; Codex config/hook isolation — --ignore-user-config /
#       --ignore-rules / --disable hooks / --ask-for-approval never — asserted
#       present when the CLI advertises them, omitted when not (see case 9),
#       with the version-independent -c approval_policy=never and
#       -c project_doc_max_bytes=0 overrides passed unconditionally)
#  (11f) a descendant that LEAVES the validated process group (setsid) is still
#       reaped: the group signal cannot reach it, so the poll-tick descendant
#       snapshot plus the start-time-verified per-PID sweep must
#  (12) FAIL-SAFE unvalidated-PGID fallback: a captured descendant PID whose
#       baseline /proc start time was empty/unreadable at capture is treated as
#       NON-matching — never counted alive, never signalled — so a recycled PID
#       cannot be TERM/KILL'd; a LIVE WALK is refused once the walk root no
#       longer matches its captured baseline, so a recycled LEADER PID can never
#       have an unrelated process's children captured for the sweep; and the
#       walk verifies lineage PER LEVEL (12f) — a parent that no longer matches
#       its baseline after a child's snapshot contributes nothing, so a
#       recycled INTERMEDIATE PID cannot either (driving the real supervision
#       functions directly)
#  (13) the codex help probe can neither hang nor leak: a background child of
#       `--help` that inherits stdout must not hold the capture open past the
#       probe timeout (file-based capture, no pipe), and the helper itself
#       reaps a probe-spawned in-group stray (supervised probe, group sweep)
#  (14) strength knobs — per-invocation model/effort pins, their provider-specific
#       spellings, honest degradation when the CLI lacks --effort, and the usage
#       rejections that keep a reviewer from being asked for a weak level — or
#       from being handed an EMPTY --model, which is a usage error rather than
#       the omission it is otherwise indistinguishable from, while an EMPTY
#       --effort is the documented opposite and resolves to the `high` default
#  (15) configured-model passthrough for codex — a usable root `model` from a
#       harness-owned $CODEX_HOME survives --ignore-user-config as one -m with
#       isolation and effort untouched; an explicit --model wins AND provably
#       bypasses the lookup; a symlinked regular config is accepted while a root
#       profile/model_provider (rejected on PRESENCE, not truthiness), a damaged
#       or unusable value, an absent tomllib, a FIFO or /dev/zero config path, and
#       an over-cap file all degrade with a warning to model:null; the warning is
#       proved to precede any artifact side effect; parser isolation is proved
#       against BOTH a shadow tomllib.py in the working directory and a
#       sitecustomize.py on PYTHONPATH; and the read cap is asserted from both sides
#  (16) the provider-neutral reviewFile payload — <artifactDir>/review.txt, 0600,
#       byte-identical to the parsed message for both providers and consumed only
#       through the result JSON; fail-closed (exit 70, no result) for a failed
#       writer, a silently truncated write, six pre-created path shapes, and a
#       path raced into place, each demanding a refused-creation diagnostic that
#       names the standing obstacle — and a non-EEXIST refusal (an unwritable
#       attempt dir) proving that claim is dropped where no obstacle stands;
#       warn-and-continue for a failed or wrong-applying mode set; a cleared umask
#       proved by composing the two injections; short write/read syscalls
#       survived; a missing python3 caught by the preflight at exit 70; and
#       proseFile — equal to reviewFile for a parsed verdict, set alone for a
#       verdict-less review, null otherwise, and fail-closed the same way (16m)
#  (17) retry-route supervision — a deadline is TRANSIENT and starts the one
#       retry in a fresh attempt dir (timeout-then-pass, timeout-then-issues
#       through the ordinary final-attempt normalization), two deadlines stay
#       terminal `timeout` with a cap-exhausted reason and total elapsed time,
#       both attempt dirs are retained while artifactDir names the final one,
#       every timed-out attempt's tree is reaped BEFORE the next attempt starts
#       (asserted by the second attempt, over a TERM-ignoring descendant), the
#       auth fallback and the timeout retry share ONE two-attempt budget, and a
#       login-mode timeout does not also switch to the env-credential fallback.
#       EVERY route into attempt two is SUPPRESSED when that attempt's own reap
#       could not confirm the tree was gone — the timeout retry, the non-timeout
#       transient retry, and the Claude env-credential fallback, each keeping the
#       outcome its one attempt earned and saying so in `reason` (the fallback
#       additionally saying the env credential was never tried) — driven by
#       PRR_TEST_REAP_FAIL, the helper's test-only per-reap-site confirmation
#       override (a real post-SIGKILL survivor is not constructible
#       unprivileged), which also pins the NEGATIVE boundary the suppression must
#       not cross on either the timeout or the transient route: a
#       capability-probe survivor suppresses nothing
#  (19) --attempts — the budget is the caller's: 1 never retries a timeout or a
#       transient failure, 3 retries twice, exhaustion reasons name the budget
#       they ran out of and claim a timeout only of the attempts that had one,
#       the Muse model fallback and the Claude env-credential fallback are still
#       taken at 1 with the attempt after them the last, at 3 a fallback leaves
#       a transient retry, the reap gate stops a larger budget as it stops the
#       default, and a value outside 1 to 5 is a usage error that creates
#       nothing
#  (20) the verdict restate request — a verdict-less review asks the same peer
#       once to restate its verdict, which counts only from a VERDICT line in
#       the reply itself, keeps the review as the attempt of record, never
#       retries, stays inside the budget and the reap gate — and the retry of an
#       empty final message after streamed (Codex) progress
#  (21) agy — the optional Antigravity reviewer: the sign-in preflight, the
#       prompt as one attached argv element, the settings file that restrains
#       the run, the JSON envelope's status, and the prompt size cap
#
# Runs directly against the repo copy of the helper; the smoke test overrides
# PEER_REVIEW_RUN with the baked /usr/local/bin/peer-review-run to exercise the
# installed artifact.

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
HELPER="${PEER_REVIEW_RUN:-${ROOT_DIR}/docker/shared/peer-review-run}"

# Invoked via `bash "$HELPER"` below, so readability (not the exec bit) is what
# matters — the in-tree copies of these baked helpers are committed 0644 and rely
# on the Dockerfile's COPY --chmod=755 for the installed artifact.
[ -r "$HELPER" ] || {
	echo "test-peer-review-run: helper not found or not readable: $HELPER" >&2
	exit 1
}
command -v jq >/dev/null || {
	echo "test-peer-review-run: jq is required" >&2
	exit 1
}

WORK="$(mktemp -d "${TMPDIR:-/tmp}/peer-review-run-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

fails=0
checks=0

assert_eq() {
	checks=$((checks + 1))
	if [ "$2" != "$3" ]; then
		fails=$((fails + 1))
		printf 'FAIL [%s]: got %q, want %q\n' "$1" "$2" "$3" >&2
	fi
}
assert_contains() {
	checks=$((checks + 1))
	case "$2" in
	*"$3"*) ;;
	*)
		fails=$((fails + 1))
		printf 'FAIL [%s]: %q does not contain %q\n' "$1" "$2" "$3" >&2
		;;
	esac
}
assert_not_contains() {
	checks=$((checks + 1))
	case "$2" in
	*"$3"*)
		fails=$((fails + 1))
		printf 'FAIL [%s]: %q unexpectedly contains %q\n' "$1" "$2" "$3" >&2
		;;
	*) ;;
	esac
}

assert_file() {
	checks=$((checks + 1))
	[ -f "$2" ] || {
		fails=$((fails + 1))
		printf 'FAIL [%s]: %q is not an existing regular file\n' "$1" "$2" >&2
	}
}
assert_absent() {
	checks=$((checks + 1))
	if [ -e "$2" ] || [ -L "$2" ]; then
		fails=$((fails + 1))
		printf 'FAIL [%s]: %q exists but must not\n' "$1" "$2" >&2
	fi
}
# Byte-exact comparison. `[ "$(cat a)" = "$(cat b)" ]` strips trailing newlines
# from BOTH sides, which would hide exactly the trailing-byte truncation the
# review file's read-back exists to catch.
assert_same_bytes() {
	checks=$((checks + 1))
	cmp -s "$2" "$3" || {
		fails=$((fails + 1))
		printf 'FAIL [%s]: %q is not byte-identical to %q\n' "$1" "$3" "$2" >&2
	}
}

jqf() { jq -r "$2" <<<"$1"; }

# --- per-case scaffolding ----------------------------------------------------
# new_case → a fresh dir holding bin/ (fake providers), a worktree, an
# artifact-root, and a prompt file. Echoes the dir. The bin/ dir contains ONLY
# the fakes the case installs, so a "missing binary" case is just an empty bin/.
# mktemp (not a counter) keeps each case unique even though new_case runs in a
# command-substitution subshell where a shared counter would never advance in
# the parent.
# codex-home/ is a harness-OWNED, empty $CODEX_HOME that run() exports for every
# case. Without it a Codex case would read the developer's real
# ~/.codex/config.toml, so whichever model the container's rolling /model
# workflow last selected would decide what the configured-model assertions (and
# the pre-existing default/explicit-model ones) see. Cases that test
# configuration behavior write their own config.toml into this same dir.
new_case() {
	local d
	d="$(mktemp -d "$WORK/case-XXXXXX")"
	mkdir -p "$d/bin" "$d/wt" "$d/artifacts" "$d/codex-home"
	printf 'Please review the diff and end with a VERDICT line.\n' >"$d/prompt.txt"
	printf '%s' "$d"
}

# run <case-dir> <helper args...> — PATH is bin/ PLUS the real tools the helper
# needs (jq/awk/sed/coreutils), but NOT the system claude/codex, so only the
# fakes this case installs are visible. Sets RUN_OUT/RUN_RC/RUN_ERR/RUN_RESULT
# (RESULT = the final stdout line, the JSON object).
#
# Five optional per-call knobs, all empty by default; a caller sets one
# immediately before a run and clears it immediately after:
#   RUN_CWD      working directory for the helper — the parser-isolation cases
#                need it invoked FROM a directory that plants a shadow module.
#   RUN_TIMEOUT  an OUTER `timeout`, so a case whose whole point is that the
#                helper must not block fails an assertion instead of hanging the
#                whole suite.
#   RUN_ULIMIT_V address-space cap, so an unbounded read cannot OOM the runner
#                before that outer timeout fires.
#   RUN_PATH     replaces the default curated PATH (the python3-preflight case
#                needs one carrying jq but no interpreter).
run() {
	local d="$1"
	shift
	local rpath="${RUN_PATH:-$d/bin:/usr/bin:/bin}"
	# The harness runs under `set -uo pipefail` WITHOUT -e, so a non-zero helper
	# exit lands in RUN_RC without any errexit toggling. (An earlier version
	# bracketed this with `set +e` / `set -e`, but that ENABLED errexit globally
	# from the first run() call onward — the script never turns it on — changing
	# control flow so an unexpected non-zero status could abort the harness
	# instead of being recorded as a failed assertion.)
	RUN_OUT="$( (
		if [ -n "${RUN_CWD:-}" ]; then cd "$RUN_CWD" || exit 99; fi
		if [ -n "${RUN_ULIMIT_V:-}" ]; then ulimit -v "$RUN_ULIMIT_V" || exit 99; fi
		if [ -n "${RUN_TIMEOUT:-}" ]; then
			PATH="$rpath" CODEX_HOME="$d/codex-home" XDG_CONFIG_HOME="$d/xdg" timeout "$RUN_TIMEOUT" bash "$HELPER" "$@"
			exit $?
		fi
		PATH="$rpath" CODEX_HOME="$d/codex-home" XDG_CONFIG_HOME="$d/xdg" bash "$HELPER" "$@"
	) 2>"$d/err")"
	RUN_RC=$?
	RUN_ERR="$(cat "$d/err" 2>/dev/null || true)"
	# stdout carries ONLY the final result JSON (progress goes to stderr), so the
	# whole captured stdout IS the parseable result object.
	RUN_RESULT="$RUN_OUT"
}

# Standard successful helper args for a case dir.
std_args() {
	local d="$1" provider="$2"
	printf -- '--provider %s --worktree %s/wt --prompt-file %s/prompt.txt --artifact-root %s/artifacts --timeout %s' \
		"$provider" "$d" "$d" "$d" "${3:-10}"
}

# still_live PID — true only when PID names a STILL-RUNNABLE process; false if it
# is gone OR merely a zombie/dead-but-uncollected entry. The reap assertions
# below verify the HELPER's guarantee — "no LIVE peer process remains" — not "no
# process-table entry remains": a descendant the helper KILLs after its leader
# exited reparents to PID 1, and only a REAPING init collects the resulting
# zombie. A bare `kill -0` still succeeds on that zombie, so it would false-FAIL
# these assertions under a non-reaping PID 1 (the in-image path runs under
# `docker run --init`; a host-source run may have no reaper). Classifying by
# /proc state — the same Z/X/x the helper's own proc_state treats as dead — keeps
# the assertions valid in EITHER environment; a genuinely running process is
# never a zombie, so this never masks a real reap failure. The `pid (comm)`
# prefix is stripped by cutting to the last ') ', so a space/')' in comm is safe.
still_live() {
	local pid="$1" st
	kill -0 "$pid" 2>/dev/null || return 1
	st="$(sed 's/^.*) //' "/proc/$pid/stat" 2>/dev/null | awk '{print $1}')"
	case "$st" in
	"" | Z | X | x) return 1 ;; # gone, or zombie/dead — not a live process
	*) return 0 ;;
	esac
}

# make_codex_fake <case-dir> — a fake `codex` that advertises every isolation
# flag the adapter probes for, records its argv when ARGV_LOG is set, and returns
# a passing verdict. Shared by the configured-model and review-file cases so each
# one adds only the fixture it is actually about.
make_codex_fake() {
	cat >"$1/bin/codex" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = exec ] && [ "$2" = --help ]; then
	echo "options: --json --ignore-user-config --ignore-rules --disable <feature> --ask-for-approval <policy>"
	exit 0
fi
[ -n "${ARGV_LOG:-}" ] && printf '%s\n' "$@" >>"$ARGV_LOG"
last=""; while [ $# -gt 0 ]; do case "$1" in --output-last-message) last="$2"; shift 2;; *) shift;; esac; done
cat >/dev/null
printf 'Fixture review body.\nVERDICT: PASS\n' >"$last"
EOF
	chmod +x "$1/bin/codex"
}

# ============================================================================
# (1) codex passed + live --json progress forwarded
# ============================================================================
d="$(new_case)"
cat >"$d/bin/codex" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = exec ] && [ "$2" = --help ]; then echo "options: --json  emit jsonl events"; exit 0; fi
printf '%s\n' "$@" >>"$ARGV_LOG"
last=""; while [ $# -gt 0 ]; do case "$1" in --output-last-message) last="$2"; shift 2;; *) shift;; esac; done
cat >"$STDIN_LOG"
printf '{"event":"agent_start"}\n'
printf '{"event":"progress","note":"reading files"}\n'
printf 'No problems.\nVERDICT: PASS\n' >"$last"
exit 0
EOF
chmod +x "$d/bin/codex"
ARGV_LOG="$d/argv" STDIN_LOG="$d/stdin"
export ARGV_LOG STDIN_LOG
# shellcheck disable=SC2046
run "$d" $(std_args "$d" codex)
assert_eq "1: helper exit 0" "$RUN_RC" 0
assert_eq "1: outcome passed" "$(jqf "$RUN_RESULT" .outcome)" passed
assert_eq "1: verdict pass" "$(jqf "$RUN_RESULT" .verdict)" pass
assert_eq "1: provider codex" "$(jqf "$RUN_RESULT" .provider)" codex
assert_eq "1: schema" "$(jqf "$RUN_RESULT" .schema)" "powbox.peer-review-run/v1"
assert_eq "1: exitStatus 0" "$(jqf "$RUN_RESULT" .exitStatus)" 0
assert_eq "1: liveProgress true" "$(jqf "$RUN_RESULT" .liveProgress)" true
assert_eq "1: attempts 1" "$(jqf "$RUN_RESULT" .attempts)" 1
# read-only sandbox + no MCP leak + prompt on stdin (argv is `-`, never the text)
assert_contains "1: codex read-only sandbox" "$(cat "$d/argv")" "--sandbox
read-only"
assert_contains "1: codex mcp disabled" "$(cat "$d/argv")" "mcp_servers={}"
# Version-independent -c overrides ride unconditionally: approvals can never
# stall a headless run, and the reviewed worktree's AGENTS.md is not read as
# instructions (the code under review must not steer its own reviewer).
assert_contains "1: codex approvals forced off" "$(cat "$d/argv")" "approval_policy=never"
assert_contains "1: codex project docs (AGENTS.md) disabled" "$(cat "$d/argv")" "project_doc_max_bytes=0"
assert_contains "1: codex --json when supported" "$(cat "$d/argv")" "--json"
assert_contains "1: codex --cd worktree" "$(cat "$d/argv")" "$d/wt"
assert_contains "1: prompt read from stdin (argv has -)" "$(cat "$d/argv")" "-"
assert_eq "1: literal prompt on stdin" "$(cat "$d/stdin")" "Please review the diff and end with a VERDICT line."
assert_not_contains "1: prompt text NOT on argv" "$(cat "$d/argv")" "VERDICT line"
# live progress forwarded to stderr
assert_contains "1: forwarded agent_start event" "$RUN_ERR" '"event":"progress","provider":"codex"'
assert_contains "1: forwarded the raw provider line" "$RUN_ERR" "agent_start"
unset ARGV_LOG STDIN_LOG

# ============================================================================
# (2) claude passed, buffered, read-only argv, literal prompt via stdin
# ============================================================================
d="$(new_case)"
cat >"$d/bin/claude" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = --help ]; then echo "options: --model <model>  --effort <level>"; exit 0; fi
printf '%s\n' "$@" >>"$ARGV_LOG"
cat >"$STDIN_LOG"
jq -n '{type:"result",subtype:"success",is_error:false,result:"Looks correct.\nVERDICT: PASS"}'
EOF
chmod +x "$d/bin/claude"
ARGV_LOG="$d/argv" STDIN_LOG="$d/stdin"
export ARGV_LOG STDIN_LOG
# shellcheck disable=SC2046
run "$d" $(std_args "$d" claude)
assert_eq "2: outcome passed" "$(jqf "$RUN_RESULT" .outcome)" passed
assert_eq "2: verdict pass" "$(jqf "$RUN_RESULT" .verdict)" pass
assert_eq "2: provider claude" "$(jqf "$RUN_RESULT" .provider)" claude
assert_eq "2: liveProgress false (buffered)" "$(jqf "$RUN_RESULT" .liveProgress)" false
assert_contains "2: buffered honesty note on stderr" "$RUN_ERR" '"liveProgress":false'
# read-only headless: -p, json output, allow/deny lists, add-dir; NO --dangerously-skip-permissions
assert_contains "2: claude headless -p" "$(cat "$d/argv")" "-p"
assert_contains "2: claude json output" "$(cat "$d/argv")" "--output-format
json"
# Permission rules ride as SEPARATE argv elements (one rule per value, the
# documented permission-rule syntax) — the argv log prints one line per arg, so
# consecutive lines prove distinct arguments, and a single space-joined
# "Read Grep Glob" value (one line) must NOT appear: a strict rule parser would
# read that as one unmatched rule and approve nothing.
assert_contains "2: claude allow rules are separate args" "$(cat "$d/argv")" "--allowedTools
Read
Grep
Glob"
assert_not_contains "2: allow rules NOT one space-joined value" "$(cat "$d/argv")" "Read Grep Glob"
assert_contains "2: claude disallows Write/Edit as separate args" "$(cat "$d/argv")" "Write
Edit"
assert_contains "2: claude --add-dir worktree" "$(cat "$d/argv")" "$d/wt"
assert_not_contains "2: claude NOT skip-permissions" "$(cat "$d/argv")" "--dangerously-skip-permissions"
# Read-only is enforced by the TOOL SET, not allowlisted read commands: the Bash
# tool is restricted out entirely (so there is no shell to redirect-write with)
# and only the native read tools remain. --tools carries exactly those.
assert_contains "2: claude --tools restricts to native read tools" "$(cat "$d/argv")" "Read,Grep,Glob"
assert_contains "2: claude disallow names Bash first" "$(cat "$d/argv")" "--disallowedTools
Bash
Write
Edit"
assert_not_contains "2: no Bash(cat) read-shim (redirection write vector)" "$(cat "$d/argv")" "Bash(cat"
assert_not_contains "2: no Bash(git ...) read-shim" "$(cat "$d/argv")" "Bash(git"
assert_eq "2: literal prompt on stdin" "$(cat "$d/stdin")" "Please review the diff and end with a VERDICT line."
unset ARGV_LOG STDIN_LOG

# ============================================================================
# (3) issues verdict, both providers
# ============================================================================
d="$(new_case)"
cat >"$d/bin/codex" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = exec ] && [ "$2" = --help ]; then echo "--json"; exit 0; fi
last=""; while [ $# -gt 0 ]; do case "$1" in --output-last-message) last="$2"; shift 2;; *) shift;; esac; done
cat >/dev/null
printf 'Found a null-deref.\nVERDICT: ISSUES\n' >"$last"; exit 0
EOF
chmod +x "$d/bin/codex"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" codex)
assert_eq "3a: codex issues outcome" "$(jqf "$RUN_RESULT" .outcome)" issues
assert_eq "3a: codex issues verdict" "$(jqf "$RUN_RESULT" .verdict)" issues

d="$(new_case)"
cat >"$d/bin/claude" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = --help ]; then echo "options: --model <model>  --effort <level>"; exit 0; fi
cat >/dev/null
jq -n '{type:"result",is_error:false,result:"There is a bug.\nVERDICT: request changes"}'
EOF
chmod +x "$d/bin/claude"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" claude)
assert_eq "3b: claude issues outcome" "$(jqf "$RUN_RESULT" .outcome)" issues
assert_eq "3b: claude issues verdict" "$(jqf "$RUN_RESULT" .verdict)" issues

# ============================================================================
# (4) unavailable — missing binary and auth/usage message (no retry)
# ============================================================================
d="$(new_case)" # empty bin/ → provider not on PATH
# shellcheck disable=SC2046
run "$d" $(std_args "$d" codex)
assert_eq "4a: missing binary → unavailable" "$(jqf "$RUN_RESULT" .outcome)" unavailable
assert_eq "4a: exitStatus null" "$(jqf "$RUN_RESULT" .exitStatus)" null
assert_eq "4a: attempts 1 (no retry)" "$(jqf "$RUN_RESULT" .attempts)" 1
assert_eq "4a: helper still exits 0" "$RUN_RC" 0

d="$(new_case)"
cat >"$d/bin/codex" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = exec ] && [ "$2" = --help ]; then echo "--json"; exit 0; fi
cat >/dev/null
echo "Error: usage limit reached. Please try again later." >&2
exit 1
EOF
chmod +x "$d/bin/codex"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" codex)
assert_eq "4b: usage exhaustion → unavailable" "$(jqf "$RUN_RESULT" .outcome)" unavailable
assert_eq "4b: NOT retried (auth is non-transient)" "$(jqf "$RUN_RESULT" .attempts)" 1
assert_eq "4b: retried false" "$(jqf "$RUN_RESULT" .retried)" false

# 4c: a SUCCESSFUL review (exit 0, pass verdict) that merely DISCUSSES rate
# limits must stay passed — the auth/usage scan only applies on a non-zero exit.
d="$(new_case)"
cat >"$d/bin/codex" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = exec ] && [ "$2" = --help ]; then echo "--json"; exit 0; fi
last=""; while [ $# -gt 0 ]; do case "$1" in --output-last-message) last="$2"; shift 2;; *) shift;; esac; done
cat >/dev/null
printf 'The new rate limit / 429 backoff handling looks correct.\nVERDICT: PASS\n' >"$last"
exit 0
EOF
chmod +x "$d/bin/codex"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" codex)
assert_eq "4c: exit-0 review discussing rate limits stays passed" "$(jqf "$RUN_RESULT" .outcome)" passed

# ============================================================================
# (5) timeout — deadline enforced, process TREE reaped
# ============================================================================
d="$(new_case)"
cat >"$d/bin/codex" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = exec ] && [ "$2" = --help ]; then echo "--json"; exit 0; fi
cat >/dev/null
# spawn a grandchild sleeper in the same process group; record its pid
sleep 60 &
echo $! >"$SLEEPER_PID"
wait
EOF
chmod +x "$d/bin/codex"
SLEEPER_PID="$d/sleeper.pid"
export SLEEPER_PID
# shellcheck disable=SC2046
run "$d" $(std_args "$d" codex 1)
assert_eq "5: outcome timeout" "$(jqf "$RUN_RESULT" .outcome)" timeout
assert_eq "5: exitStatus null on timeout" "$(jqf "$RUN_RESULT" .exitStatus)" null
sp="$(cat "$SLEEPER_PID" 2>/dev/null || echo)"
checks=$((checks + 1))
if [ -n "$sp" ] && still_live "$sp"; then
	fails=$((fails + 1))
	printf 'FAIL [5: sleeper reaped]: pid %s still alive after timeout\n' "$sp" >&2
	kill -9 "$sp" 2>/dev/null || true
fi
unset SLEEPER_PID

# ============================================================================
# (6) malformed provider response (exit 0, unparseable) → forfeited, NOT a pass,
#     and a DISTINCT outcome from retry-exhausted `failed` (see 8b).
# ============================================================================
d="$(new_case)"
cat >"$d/bin/claude" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = --help ]; then echo "options: --model <model>  --effort <level>"; exit 0; fi
cat >/dev/null
echo "this is not json at all"
exit 0
EOF
chmod +x "$d/bin/claude"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" claude)
assert_eq "6: malformed → forfeited (distinct from failed)" "$(jqf "$RUN_RESULT" .outcome)" forfeited
assert_not_contains "6: malformed is never a pass" "$(jqf "$RUN_RESULT" .outcome)" passed
assert_eq "6: verdict none" "$(jqf "$RUN_RESULT" .verdict)" none
assert_eq "6: not retried (deterministic clean exit)" "$(jqf "$RUN_RESULT" .attempts)" 1
assert_eq "6: a malformed response keeps no prose" "$(jqf "$RUN_RESULT" .proseFile)" null

# 6b: an ERROR envelope (is_error:true) or non-result type that CONTAINS a pass
# token must NOT become passed — the envelope is honored, so this is forfeited.
d="$(new_case)"
cat >"$d/bin/claude" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = --help ]; then echo "options: --model <model>  --effort <level>"; exit 0; fi
cat >/dev/null
jq -n '{type:"result",is_error:true,result:"All good.\nVERDICT: PASS"}'
exit 0
EOF
chmod +x "$d/bin/claude"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" claude)
assert_eq "6b: error envelope w/ pass token → forfeited" "$(jqf "$RUN_RESULT" .outcome)" forfeited
assert_not_contains "6b: error envelope is never a pass" "$(jqf "$RUN_RESULT" .outcome)" passed
assert_eq "6b: an error envelope keeps no prose" "$(jqf "$RUN_RESULT" .proseFile)" null

# 6c: a non-"result" type envelope carrying a pass token is likewise not a pass.
d="$(new_case)"
cat >"$d/bin/claude" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = --help ]; then echo "options: --model <model>  --effort <level>"; exit 0; fi
cat >/dev/null
jq -n '{type:"error",subtype:"max_turns",result:"VERDICT: PASS"}'
exit 0
EOF
chmod +x "$d/bin/claude"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" claude)
assert_eq "6c: non-result type w/ pass token → forfeited" "$(jqf "$RUN_RESULT" .outcome)" forfeited
assert_eq "6c: a non-result envelope keeps no prose" "$(jqf "$RUN_RESULT" .proseFile)" null

# ============================================================================
# (7) forfeited — exit 0 with empty output, and exit 0 with no VERDICT token
# ============================================================================
d="$(new_case)"
cat >"$d/bin/codex" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = exec ] && [ "$2" = --help ]; then echo "--json"; exit 0; fi
last=""; while [ $# -gt 0 ]; do case "$1" in --output-last-message) last="$2"; shift 2;; *) shift;; esac; done
cat >/dev/null
: >"$last"   # empty final message
exit 0
EOF
chmod +x "$d/bin/codex"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" codex)
assert_eq "7a: empty output → forfeited" "$(jqf "$RUN_RESULT" .outcome)" forfeited
assert_eq "7a: verdict none" "$(jqf "$RUN_RESULT" .verdict)" none
assert_eq "7a: an empty message keeps no prose" "$(jqf "$RUN_RESULT" .proseFile)" null
assert_absent "7a: and writes no review file" "$(jqf "$RUN_RESULT" .artifactDir)/review.txt"

d="$(new_case)"
cat >"$d/bin/claude" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = --help ]; then echo "options: --model <model>  --effort <level>"; exit 0; fi
cat >/dev/null
jq -n '{type:"result",is_error:false,result:"I looked at it and it seems okay to me."}'
EOF
chmod +x "$d/bin/claude"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" claude)
assert_eq "7b: no VERDICT token → forfeited (never a false pass)" "$(jqf "$RUN_RESULT" .outcome)" forfeited
assert_eq "7b: verdict none" "$(jqf "$RUN_RESULT" .verdict)" none
# A complete message without a verdict is still a review: its decoded prose is
# kept in proseFile, while reviewFile stays null so no caller reads it as a
# parsed verdict.
assert_eq "7b: reviewFile stays null without a verdict" "$(jqf "$RUN_RESULT" .reviewFile)" null
assert_eq "7b: proseFile is <artifactDir>/review.txt" "$(jqf "$RUN_RESULT" .proseFile)" "$(jqf "$RUN_RESULT" .artifactDir)/review.txt"
printf 'I looked at it and it seems okay to me.' >"$d/expected"
assert_same_bytes "7b: proseFile holds the decoded claude prose" "$d/expected" "$(jqf "$RUN_RESULT" .proseFile)"
assert_contains "7b: the reason points at the kept prose" "$(jqf "$RUN_RESULT" .reason)" "kept in proseFile"
# The one further launch is the verdict restate request (section 20); this fake
# answers it with the same verdict-less text, so nothing is recovered.
assert_eq "7b: one review plus one restate request" "$(jqf "$RUN_RESULT" .attempts)" 2
assert_eq "7b: no verdict was restated" "$(jqf "$RUN_RESULT" .verdictRestated)" false

# ============================================================================
# (8) retry — transient failure retried once (new dir); recover; exhaust → failed
# ============================================================================
# 8a: fail once (marker), then pass on retry.
d="$(new_case)"
cat >"$d/bin/codex" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = exec ] && [ "$2" = --help ]; then echo "--json"; exit 0; fi
last=""; while [ $# -gt 0 ]; do case "$1" in --output-last-message) last="$2"; shift 2;; *) shift;; esac; done
cat >/dev/null
# First attempt fails with a POSITIVELY transient signal (network reset); the
# retry allowlist recognizes it and retries once, then it passes.
if [ ! -f "$MARK" ]; then : >"$MARK"; echo "error sending request: connection reset by peer" >&2; exit 1; fi
printf 'VERDICT: PASS\n' >"$last"; exit 0
EOF
chmod +x "$d/bin/codex"
MARK="$d/mark"
export MARK
# shellcheck disable=SC2046
run "$d" $(std_args "$d" codex)
assert_eq "8a: transient recovers → passed" "$(jqf "$RUN_RESULT" .outcome)" passed
assert_eq "8a: attempts 2" "$(jqf "$RUN_RESULT" .attempts)" 2
assert_eq "8a: retried true" "$(jqf "$RUN_RESULT" .retried)" true
# two DISTINCT attempt dirs were created (never reused); both nested under the
# single per-invocation session dir (attempt dirs are not direct children of the
# artifact-root — see case 11c for the sibling-isolation rationale).
attempt_dirs="$(find "$d/artifacts" -type d -name 'peer-review-*' | wc -l | tr -d ' ')"
assert_eq "8a: two separate attempt dirs" "$attempt_dirs" 2
unset MARK

# 8c: a DETERMINISTIC failure (bad flag / usage error) must NOT be retried —
# retrying a deterministic failure just wastes time and quota. Distinct from the
# transient 8a/8b crashes above.
d="$(new_case)"
cat >"$d/bin/codex" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = exec ] && [ "$2" = --help ]; then echo "--json"; exit 0; fi
cat >/dev/null
echo "error: unknown flag '--frobnicate'" >&2
echo "usage: codex exec [OPTIONS]" >&2
exit 2
EOF
chmod +x "$d/bin/codex"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" codex)
assert_eq "8c: deterministic failure → failed" "$(jqf "$RUN_RESULT" .outcome)" failed
assert_eq "8c: NOT retried (deterministic)" "$(jqf "$RUN_RESULT" .attempts)" 1
assert_eq "8c: retried false" "$(jqf "$RUN_RESULT" .retried)" false

# 8b: a TRANSIENT failure on BOTH attempts → failed (retry exhausted). Both emit
# a positively transient signal, so the allowlist retries once then exhausts.
d="$(new_case)"
cat >"$d/bin/claude" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = --help ]; then echo "options: --model <model>  --effort <level>"; exit 0; fi
cat >/dev/null
echo "error: network is unreachable (ECONNREFUSED)" >&2
exit 7
EOF
chmod +x "$d/bin/claude"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" claude)
assert_eq "8b: exhausted → failed" "$(jqf "$RUN_RESULT" .outcome)" failed
assert_eq "8b: attempts 2" "$(jqf "$RUN_RESULT" .attempts)" 2
assert_eq "8b: retried true" "$(jqf "$RUN_RESULT" .retried)" true

# 8d: an UNCLASSIFIED non-zero exit — no transient signal, no auth/usage phrase —
# must NOT be retried. This proves the retry policy is a transient ALLOWLIST
# (retry only positively-identified transient failures), not a denylist that
# retries every unknown non-zero exit.
d="$(new_case)"
cat >"$d/bin/claude" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = --help ]; then echo "options: --model <model>  --effort <level>"; exit 0; fi
cat >/dev/null
echo "boom: the model produced an internal assertion we do not recognize" >&2
exit 5
EOF
chmod +x "$d/bin/claude"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" claude)
assert_eq "8d: unknown failure → failed" "$(jqf "$RUN_RESULT" .outcome)" failed
assert_eq "8d: NOT retried (unknown is not transient)" "$(jqf "$RUN_RESULT" .attempts)" 1
assert_eq "8d: retried false" "$(jqf "$RUN_RESULT" .retried)" false
assert_eq "8d: exitStatus preserved" "$(jqf "$RUN_RESULT" .exitStatus)" 5

# 8e: elapsedSeconds on a retried run is the TOTAL across BOTH attempts, not the
# final attempt overwritten in place. Each fake attempt sleeps ≥0.6s, so two
# attempts must report ≥1.1s — a single final-attempt value (~0.6s) would fail.
# (Lower-bound only: sleep never returns early, so this cannot flake fast.)
d="$(new_case)"
cat >"$d/bin/codex" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = exec ] && [ "$2" = --help ]; then echo "--json"; exit 0; fi
last=""; while [ $# -gt 0 ]; do case "$1" in --output-last-message) last="$2"; shift 2;; *) shift;; esac; done
cat >/dev/null
sleep 0.6
if [ ! -f "$MARK" ]; then : >"$MARK"; echo "error sending request: connection reset by peer" >&2; exit 1; fi
printf 'VERDICT: PASS\n' >"$last"; exit 0
EOF
chmod +x "$d/bin/codex"
MARK="$d/mark"
export MARK
# shellcheck disable=SC2046
run "$d" $(std_args "$d" codex)
assert_eq "8e: transient recovers → passed" "$(jqf "$RUN_RESULT" .outcome)" passed
assert_eq "8e: attempts 2" "$(jqf "$RUN_RESULT" .attempts)" 2
elapsed="$(jqf "$RUN_RESULT" .elapsedSeconds)"
checks=$((checks + 1))
if ! awk -v e="$elapsed" 'BEGIN{exit !(e>=1.1)}'; then
	fails=$((fails + 1))
	printf 'FAIL [8e: elapsedSeconds totals both attempts]: got %s, want >= 1.1\n' "$elapsed" >&2
fi
unset MARK

# ============================================================================
# (9) codex WITHOUT --json support → buffered, still runs (liveProgress false)
# ============================================================================
d="$(new_case)"
cat >"$d/bin/codex" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = exec ] && [ "$2" = --help ]; then echo "options: --sandbox --cd"; exit 0; fi   # no --json advertised
printf '%s\n' "$@" >>"$ARGV_LOG"
last=""; while [ $# -gt 0 ]; do case "$1" in --output-last-message) last="$2"; shift 2;; *) shift;; esac; done
cat >/dev/null
printf 'VERDICT: PASS\n' >"$last"; exit 0
EOF
chmod +x "$d/bin/codex"
ARGV_LOG="$d/argv"
export ARGV_LOG
# shellcheck disable=SC2046
run "$d" $(std_args "$d" codex)
assert_eq "9: still passes without --json" "$(jqf "$RUN_RESULT" .outcome)" passed
assert_eq "9: liveProgress false when unsupported" "$(jqf "$RUN_RESULT" .liveProgress)" false
assert_not_contains "9: --json omitted when unsupported" "$(cat "$d/argv")" "--json"
# The probed isolation flags degrade the same way: an older CLI that does not
# advertise them is invoked without them (mcp-only isolation), never with an
# unknown flag it would reject.
assert_not_contains "9: --ignore-user-config omitted when unsupported" "$(cat "$d/argv")" "--ignore-user-config"
assert_not_contains "9: --ignore-rules omitted when unsupported" "$(cat "$d/argv")" "--ignore-rules"
assert_not_contains "9: --disable hooks omitted when unsupported" "$(cat "$d/argv")" "--disable"
assert_not_contains "9: --ask-for-approval omitted when unsupported" "$(cat "$d/argv")" "--ask-for-approval"
# The -c overrides are NOT probed flags: they must survive an older CLI too
# (an unrecognized config key is ignored without --strict-config).
assert_contains "9: approval_policy=never still passed on an older CLI" "$(cat "$d/argv")" "approval_policy=never"
assert_contains "9: project_doc_max_bytes=0 still passed on an older CLI" "$(cat "$d/argv")" "project_doc_max_bytes=0"
unset ARGV_LOG

# ============================================================================
# (10) containment + usage + artifact hygiene
# ============================================================================
# 10a: artifact-root inside the worktree is rejected (exit 64, no JSON).
d="$(new_case)"
cat >"$d/bin/codex" <<'EOF'
#!/usr/bin/env bash
[ "$1" = exec ] && [ "$2" = --help ] && { echo "--json"; exit 0; }
exit 0
EOF
chmod +x "$d/bin/codex"
run "$d" --provider codex --worktree "$d/wt" --prompt-file "$d/prompt.txt" --artifact-root "$d/wt/inside" --timeout 5
assert_eq "10a: artifact-root inside worktree rejected (exit 64)" "$RUN_RC" 64
assert_contains "10a: explains the containment error" "$RUN_ERR" "OUTSIDE"
# The rejection must NOT have mutated the read-only review target: the rejected
# in-worktree artifact-root is never created (containment is checked before mkdir).
checks=$((checks + 1))
if [ -e "$d/wt/inside" ]; then
	fails=$((fails + 1))
	printf 'FAIL [10a: rejected in-worktree root not created]: %s exists\n' "$d/wt/inside" >&2
fi

# 10b: unknown provider rejected.
d="$(new_case)"
run "$d" --provider gpt5 --worktree "$d/wt" --prompt-file "$d/prompt.txt" --artifact-root "$d/artifacts"
assert_eq "10b: bad provider exit 64" "$RUN_RC" 64

# 10c: relative worktree rejected.
d="$(new_case)"
run "$d" --provider codex --worktree wt --prompt-file "$d/prompt.txt" --artifact-root "$d/artifacts"
assert_eq "10c: relative worktree rejected" "$RUN_RC" 64

# 10d: missing prompt file rejected.
d="$(new_case)"
run "$d" --provider codex --worktree "$d/wt" --prompt-file "$d/nope.txt" --artifact-root "$d/artifacts"
assert_eq "10d: missing prompt file rejected" "$RUN_RC" 64

# 10e: a successful run leaves a 0700 attempt dir with the prompt copied in.
d="$(new_case)"
cat >"$d/bin/codex" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = exec ] && [ "$2" = --help ]; then echo "--json"; exit 0; fi
last=""; while [ $# -gt 0 ]; do case "$1" in --output-last-message) last="$2"; shift 2;; *) shift;; esac; done
cat >/dev/null
printf 'VERDICT: PASS\n' >"$last"; exit 0
EOF
chmod +x "$d/bin/codex"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" codex)
adir="$(jqf "$RUN_RESULT" .artifactDir)"
assert_contains "10e: artifactDir under artifact-root" "$adir" "$d/artifacts/"
mode="$(stat -c '%a' "$adir" 2>/dev/null || stat -f '%Lp' "$adir" 2>/dev/null)"
assert_eq "10e: attempt dir is owner-only 0700" "$mode" 700
checks=$((checks + 1))
if [ ! -f "$adir/prompt.txt" ]; then
	fails=$((fails + 1))
	printf 'FAIL [10e: prompt copied into attempt dir]: %s/prompt.txt missing\n' "$adir" >&2
fi
assert_eq "10e: copied prompt is the literal prompt" "$(cat "$adir/prompt.txt")" "Please review the diff and end with a VERDICT line."

# 10g: an invalid --timeout is a usage error (exit 64) that must be caught
# BEFORE the session dir is created — an argument error must not litter the
# artifact root with an empty prr-* directory.
d="$(new_case)"
run "$d" --provider codex --worktree "$d/wt" --prompt-file "$d/prompt.txt" --artifact-root "$d/artifacts" --timeout nope
assert_eq "10g: invalid --timeout rejected (exit 64)" "$RUN_RC" 64
leftover="$(find "$d/artifacts" -mindepth 1 | wc -l | tr -d ' ')"
assert_eq "10g: no session dir created on a usage error" "$leftover" 0

# 10f: -h prints usage and exits 0.
d="$(new_case)"
run "$d" -h
assert_eq "10f: -h exit 0" "$RUN_RC" 0
assert_contains "10f: -h prints usage" "$RUN_OUT" "peer-review-run"
# The usage body is a hand-maintained sed line range over the header comment, so
# it rots silently the moment that block grows or shrinks. Both edges are derived
# from the helper rather than restated here: the LAST header comment line must be
# in the output (a range left short truncates the usage mid-block) and the first
# line of code must not be (a range left long spills shell into --help).
help_last="$(awk '/^set -uo pipefail$/ {exit} {prev = $0} END {sub(/^# ?/, "", prev); print prev}' "$HELPER")"
assert_contains "10f: -h reaches the last header line" "$RUN_OUT" "$help_last"
assert_not_contains "10f: -h stops before the code" "$RUN_OUT" "set -uo pipefail"

# 10h: an --artifact-root supplied THROUGH a symlink that LIVES in the worktree is
# rejected, even though the symlink resolves to an EXTERNAL target (which would
# pass the resolved-path check alone). A peer --cd'd into the worktree could
# otherwise traverse that in-worktree link and read the attempt artifacts.
# Rejection happens at argument validation, before any provider launch — no fake
# binary is needed.
d="$(new_case)"
mkdir -p "$d/external"
ln -s "$d/external" "$d/wt/artlink"
run "$d" --provider codex --worktree "$d/wt" --prompt-file "$d/prompt.txt" --artifact-root "$d/wt/artlink" --timeout 5
assert_eq "10h: in-worktree symlinked artifact-root rejected (exit 64)" "$RUN_RC" 64
assert_contains "10h: explains the containment error" "$RUN_ERR" "OUTSIDE"
# The external target must NOT have been populated — the rejection precedes mkdir.
checks=$((checks + 1))
leftover_h="$(find "$d/external" -mindepth 1 2>/dev/null | wc -l | tr -d ' ')"
if [ "$leftover_h" != 0 ]; then
	fails=$((fails + 1))
	printf 'FAIL [10h: rejected symlinked root left artifacts]: %s populated\n' "$d/external" >&2
fi

# 10h2: a `..`-escaping spelling that traverses an in-worktree symlink yet would
# NORMALIZE outside the worktree (e.g. `<wt>/link/../../root`) is rejected because
# `..` path components are forbidden outright — closing the normalization-collapse
# bypass of the containment check.
d="$(new_case)"
mkdir -p "$d/external"
ln -s "$d/external" "$d/wt/artlink"
run "$d" --provider codex --worktree "$d/wt" --prompt-file "$d/prompt.txt" --artifact-root "$d/wt/artlink/../../root" --timeout 5
assert_eq "10h2: '..'-escaping artifact-root rejected (exit 64)" "$RUN_RC" 64
assert_contains "10h2: explains the '..' rejection" "$RUN_ERR" "'..'"

# 10h3: the filesystem ROOT as a worktree is rejected outright (exit 64). With
# `--worktree /`, containment is impossible — every absolute path lives under `/`
# — and the prefix check degenerates ("$_wt/" becomes `//`, which no ordinary
# artifact root like `/tmp/prr` matches), so a root worktree would otherwise be
# WRONGLY accepted. It is refused at worktree validation, before any provider
# launch and before the artifact root is even created.
d="$(new_case)"
run "$d" --provider codex --worktree / --prompt-file "$d/prompt.txt" --artifact-root "$d/artifacts" --timeout 5
assert_eq "10h3: filesystem-root --worktree rejected (exit 64)" "$RUN_RC" 64
assert_contains "10h3: explains the root-worktree rejection" "$RUN_ERR" "filesystem root"

# 10i: the Codex capability probe (`codex exec --help`) is bounded by --timeout,
# so a small deadline caps the probe too. A fake codex whose --help HANGS must not
# stall the helper past roughly the requested timeout (a fixed ~15-20s before this
# was bounded); the empty capture then degrades to no --json, and the real attempt
# still passes.
d="$(new_case)"
cat >"$d/bin/codex" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = exec ] && [ "$2" = --help ]; then sleep 60; echo "--json"; exit 0; fi
last=""; while [ $# -gt 0 ]; do case "$1" in --output-last-message) last="$2"; shift 2;; *) shift;; esac; done
cat >/dev/null
printf 'VERDICT: PASS\n' >"$last"; exit 0
EOF
chmod +x "$d/bin/codex"
probe_t0=$(date +%s.%N)
# shellcheck disable=SC2046
run "$d" $(std_args "$d" codex 2)
probe_t1=$(date +%s.%N)
probe_wall="$(awk -v a="$probe_t1" -v b="$probe_t0" 'BEGIN{printf "%.2f", a-b}')"
assert_eq "10i: run still passes after a bounded, degraded probe" "$(jqf "$RUN_RESULT" .outcome)" passed
assert_eq "10i: no --json when the probe was killed" "$(jqf "$RUN_RESULT" .liveProgress)" false
# The WHOLE probe is bounded by min(--timeout,10)=2s (TERM at 1s, KILL at 1.5s,
# poll backstop at 2s), an order below the old fixed ~15s — assert the run stayed
# under 5s, tight enough to prove the strict-budget bound (not just "< deadline +
# grace + slack"), with margin for the fast fake attempt + CI jitter.
checks=$((checks + 1))
if awk -v w="$probe_wall" 'BEGIN{exit !(w < 5)}'; then :; else
	fails=$((fails + 1))
	printf 'FAIL [10i: probe not bounded by --timeout]: run took %ss with --timeout 2\n' "$probe_wall" >&2
fi

# 10i2: a SLOW-but-successful Codex `--help` probe is COUNTED in elapsedSeconds.
# The probe runs inside the first attempt's build step; elapsedSeconds is the
# contract's TOTAL wall time, so probe time the caller waited must be reflected.
# Regression guard: the attempt clock once started AFTER build_cmd, so a slow
# probe reported a near-zero elapsedSeconds while real wall time was seconds.
d="$(new_case)"
cat >"$d/bin/codex" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = exec ] && [ "$2" = --help ]; then sleep 0.6; echo "--json"; exit 0; fi
last=""; while [ $# -gt 0 ]; do case "$1" in --output-last-message) last="$2"; shift 2;; *) shift;; esac; done
cat >/dev/null
printf 'VERDICT: PASS\n' >"$last"; exit 0
EOF
chmod +x "$d/bin/codex"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" codex 20)
assert_eq "10i2: run passes after the slow probe" "$(jqf "$RUN_RESULT" .outcome)" passed
elapsed_probe="$(jqf "$RUN_RESULT" .elapsedSeconds)"
checks=$((checks + 1))
if awk -v e="$elapsed_probe" 'BEGIN{exit !(e >= 0.5)}'; then :; else
	fails=$((fails + 1))
	printf 'FAIL [10i2: probe time excluded from elapsedSeconds]: got %ss, want >= 0.5 (the ~0.6s probe)\n' "$elapsed_probe" >&2
fi

# 10j: Claude peer auth precedence — login PRIMARY, env-credential FALLBACK
# (ANTHROPIC_API_KEY / ANTHROPIC_AUTH_TOKEN / CLAUDE_CODE_OAUTH_TOKEN),
# driven by the runner (headless -p would otherwise always prefer an env key over
# the login). The login signal is CLAUDE_CONFIG_DIR/.credentials.json (controlled
# here for hermeticity). The shared fake records the credential env it received on
# EACH attempt (appended), and can be told to FAIL auth in login mode (no key) to
# exercise the key-fallback retry.
make_claude_env_fake() {
	cat >"$1/bin/claude" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$@" >>"$ARGV_LOG"
{ printf 'API_KEY=[%s]\n' "${ANTHROPIC_API_KEY-<unset>}"
  printf 'AUTH_TOKEN=[%s]\n' "${ANTHROPIC_AUTH_TOKEN-<unset>}"
  printf 'OAUTH=[%s]\n' "${CLAUDE_CODE_OAUTH_TOKEN-<unset>}"; } >>"$ENV_LOG"
cat >/dev/null
# MODE=login_fails: simulate an expired/limited login — fail auth when NO key is
# present (login mode). With a key present (fallback mode) succeed.
if [ "${MODE:-pass}" = login_fails ] && [ -z "${ANTHROPIC_API_KEY:-}" ]; then
	echo "Error: usage limit reached. Please try again later." >&2
	exit 1
fi
# MODE=oauth_fallback: the stored login is expired and the ONLY working env
# credential is a CLAUDE_CODE_OAUTH_TOKEN setup token. Fail when the token is
# ABSENT (login mode strips it) and succeed when it is PRESENT (key-mode
# fallback keeps it) — exercises the setup-token fallback path.
if [ "${MODE:-pass}" = oauth_fallback ] && [ -z "${CLAUDE_CODE_OAUTH_TOKEN:-}" ]; then
	echo "Error: usage limit reached. Please try again later." >&2
	exit 1
fi
jq -n '{type:"result",subtype:"success",is_error:false,result:"ok.\nVERDICT: PASS"}'
EOF
	chmod +x "$1/bin/claude"
}

# 10j-login: a working login EXISTS → ALL inherited env credentials (both
# ANTHROPIC_* vars AND the CLAUDE_CODE_OAUTH_TOKEN setup token) are cleared so the
# stored login wins in ONE attempt. Claude Code checks CLAUDE_CODE_OAUTH_TOKEN
# AHEAD of the `.credentials.json` login, so a stale setup token left in place
# would shadow a working login — it must be stripped in login mode too.
d="$(new_case)"
make_claude_env_fake "$d"
mkdir -p "$d/claude-cfg"
printf '{"claudeAiOauth":{"accessToken":"x"}}\n' >"$d/claude-cfg/.credentials.json"
ARGV_LOG="$d/argv" STDIN_LOG="$d/stdin" ENV_LOG="$d/envlog"
export ARGV_LOG STDIN_LOG ENV_LOG
export CLAUDE_CONFIG_DIR="$d/claude-cfg"
export ANTHROPIC_API_KEY="stale-api-key-should-be-stripped"
export ANTHROPIC_AUTH_TOKEN="stale-token-should-be-stripped"
export CLAUDE_CODE_OAUTH_TOKEN="stale-oauth-should-be-stripped"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" claude)
unset ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN CLAUDE_CODE_OAUTH_TOKEN CLAUDE_CONFIG_DIR
assert_eq "10j-login: claude peer passes on the login" "$(jqf "$RUN_RESULT" .outcome)" passed
assert_eq "10j-login: one attempt (no fallback needed)" "$(jqf "$RUN_RESULT" .attempts)" 1
assert_contains "10j-login: ANTHROPIC_API_KEY cleared when the login is used" "$(cat "$d/envlog")" "API_KEY=[<unset>]"
assert_contains "10j-login: ANTHROPIC_AUTH_TOKEN cleared when the login is used" "$(cat "$d/envlog")" "AUTH_TOKEN=[<unset>]"
# The setup token sits AHEAD of the stored login in Claude Code's credential
# order, so a stale one would shadow the working login — it must be cleared too.
assert_contains "10j-login: CLAUDE_CODE_OAUTH_TOKEN cleared when the login is used" "$(cat "$d/envlog")" "OAUTH=[<unset>]"
unset ARGV_LOG STDIN_LOG ENV_LOG

# 10j-nologin: NO stored login → the documented key fallback is used directly, so
# the peer authenticates via ANTHROPIC_API_KEY in ONE attempt.
d="$(new_case)"
make_claude_env_fake "$d"
mkdir -p "$d/claude-cfg-empty" # a config dir with NO .credentials.json
ARGV_LOG="$d/argv" STDIN_LOG="$d/stdin" ENV_LOG="$d/envlog"
export ARGV_LOG STDIN_LOG ENV_LOG
export CLAUDE_CONFIG_DIR="$d/claude-cfg-empty"
export ANTHROPIC_API_KEY="fallback-key-should-survive"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" claude)
unset ANTHROPIC_API_KEY CLAUDE_CONFIG_DIR
assert_eq "10j-nologin: claude peer passes on the key" "$(jqf "$RUN_RESULT" .outcome)" passed
assert_eq "10j-nologin: one attempt (key is the only auth)" "$(jqf "$RUN_RESULT" .attempts)" 1
assert_contains "10j-nologin: ANTHROPIC_API_KEY preserved when no login" "$(cat "$d/envlog")" "API_KEY=[fallback-key-should-survive]"
unset ARGV_LOG STDIN_LOG ENV_LOG

# 10j-fallback: a login EXISTS but is expired/limited (fails auth) AND a key is
# available → attempt 1 tries the login (key cleared) and comes back unavailable,
# then the runner retries ONCE with the API key, which authenticates and passes.
d="$(new_case)"
make_claude_env_fake "$d"
mkdir -p "$d/claude-cfg"
printf '{"claudeAiOauth":{"accessToken":"expired"}}\n' >"$d/claude-cfg/.credentials.json"
ARGV_LOG="$d/argv" STDIN_LOG="$d/stdin" ENV_LOG="$d/envlog"
export ARGV_LOG STDIN_LOG ENV_LOG MODE=login_fails
export CLAUDE_CONFIG_DIR="$d/claude-cfg"
export ANTHROPIC_API_KEY="fallback-key-authenticates"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" claude)
unset ANTHROPIC_API_KEY CLAUDE_CONFIG_DIR MODE
assert_eq "10j-fallback: key fallback authenticates → passed" "$(jqf "$RUN_RESULT" .outcome)" passed
assert_eq "10j-fallback: two attempts (login then key)" "$(jqf "$RUN_RESULT" .attempts)" 2
assert_eq "10j-fallback: retried true" "$(jqf "$RUN_RESULT" .retried)" true
# Attempt 1 tried the login (key cleared); attempt 2 used the key. Both are in the
# appended env log.
assert_contains "10j-fallback: attempt 1 cleared the key (login mode)" "$(cat "$d/envlog")" "API_KEY=[<unset>]"
assert_contains "10j-fallback: attempt 2 used the key (fallback mode)" "$(cat "$d/envlog")" "API_KEY=[fallback-key-authenticates]"
assert_contains "10j-fallback: emitted the fallback note on stderr" "$RUN_ERR" "env-credential fallback"
unset ARGV_LOG STDIN_LOG ENV_LOG

# 10j-fallback-oauth: a login EXISTS but is expired AND the only working env
# credential is a CLAUDE_CODE_OAUTH_TOKEN setup token (no ANTHROPIC_* key).
# Attempt 1 (login mode) strips the setup token so the expired stored login is
# tried and fails; the runner then falls back to key mode, which keeps the token,
# and it authenticates → passed in TWO attempts. Guards the login→fallback path
# for a setup-token-only fallback, which an ANTHROPIC_*-only HAS_KEY check missed.
d="$(new_case)"
make_claude_env_fake "$d"
mkdir -p "$d/claude-cfg"
printf '{"claudeAiOauth":{"accessToken":"expired"}}\n' >"$d/claude-cfg/.credentials.json"
ARGV_LOG="$d/argv" STDIN_LOG="$d/stdin" ENV_LOG="$d/envlog"
export ARGV_LOG STDIN_LOG ENV_LOG MODE=oauth_fallback
export CLAUDE_CONFIG_DIR="$d/claude-cfg"
export CLAUDE_CODE_OAUTH_TOKEN="setup-token-authenticates"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" claude)
unset CLAUDE_CODE_OAUTH_TOKEN CLAUDE_CONFIG_DIR MODE
assert_eq "10j-fallback-oauth: setup-token fallback authenticates → passed" "$(jqf "$RUN_RESULT" .outcome)" passed
assert_eq "10j-fallback-oauth: two attempts (login then token)" "$(jqf "$RUN_RESULT" .attempts)" 2
assert_eq "10j-fallback-oauth: retried true" "$(jqf "$RUN_RESULT" .retried)" true
# Attempt 1 stripped the token (login mode); attempt 2 kept it (fallback mode).
assert_contains "10j-fallback-oauth: attempt 1 stripped the setup token (login mode)" "$(cat "$d/envlog")" "OAUTH=[<unset>]"
assert_contains "10j-fallback-oauth: attempt 2 used the setup token (fallback mode)" "$(cat "$d/envlog")" "OAUTH=[setup-token-authenticates]"
unset ARGV_LOG STDIN_LOG ENV_LOG

# 10j-nofallback: a login EXISTS but is expired/limited AND there is NO key →
# nothing to fall back to; the peer stays unavailable after the single login
# attempt (give up if neither authenticates).
d="$(new_case)"
make_claude_env_fake "$d"
mkdir -p "$d/claude-cfg"
printf '{"claudeAiOauth":{"accessToken":"expired"}}\n' >"$d/claude-cfg/.credentials.json"
ARGV_LOG="$d/argv" STDIN_LOG="$d/stdin" ENV_LOG="$d/envlog"
export ARGV_LOG STDIN_LOG ENV_LOG MODE=login_fails
export CLAUDE_CONFIG_DIR="$d/claude-cfg"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" claude)
unset CLAUDE_CONFIG_DIR MODE
assert_eq "10j-nofallback: no key → stays unavailable" "$(jqf "$RUN_RESULT" .outcome)" unavailable
assert_eq "10j-nofallback: one attempt (no key to fall back to)" "$(jqf "$RUN_RESULT" .attempts)" 1
unset ARGV_LOG STDIN_LOG ENV_LOG

# 10j-missingbin: the `claude` binary is MISSING (also an `unavailable` outcome)
# with BOTH a login and a key configured. Switching auth mode cannot install a
# binary, so this must NOT trigger a spurious key-fallback attempt — exactly one
# attempt, unavailable, retried false.
d="$(new_case)" # bin/ is empty → no claude binary
mkdir -p "$d/claude-cfg"
printf '{"claudeAiOauth":{"accessToken":"x"}}\n' >"$d/claude-cfg/.credentials.json"
export CLAUDE_CONFIG_DIR="$d/claude-cfg"
export ANTHROPIC_API_KEY="a-key-that-should-not-be-tried"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" claude)
unset CLAUDE_CONFIG_DIR ANTHROPIC_API_KEY
assert_eq "10j-missingbin: missing binary → unavailable" "$(jqf "$RUN_RESULT" .outcome)" unavailable
assert_eq "10j-missingbin: no spurious fallback attempt" "$(jqf "$RUN_RESULT" .attempts)" 1
assert_eq "10j-missingbin: retried false" "$(jqf "$RUN_RESULT" .retried)" false

# 10j-fallback-transient: the login is unavailable AND the key-fallback attempt
# ITSELF fails transiently. The 2-attempt cap means no third try, so the outcome
# is `failed` and the reason must reflect the cap — NOT the optimistic
# "…; retrying" that run_attempt leaves on a transient attempt.
d="$(new_case)"
cat >"$d/bin/claude" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = --help ]; then echo "options: --model <model>  --effort <level>"; exit 0; fi
cat >/dev/null
if [ -z "${ANTHROPIC_API_KEY:-}" ]; then
	echo "Error: usage limit reached. Please try again later." >&2 # login mode → unavailable
	exit 1
fi
echo "Error: connection reset by peer" >&2 # key mode → transient
exit 1
EOF
chmod +x "$d/bin/claude"
mkdir -p "$d/claude-cfg"
printf '{"claudeAiOauth":{"accessToken":"expired"}}\n' >"$d/claude-cfg/.credentials.json"
export CLAUDE_CONFIG_DIR="$d/claude-cfg"
export ANTHROPIC_API_KEY="key-that-hits-a-transient-error"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" claude)
unset CLAUDE_CONFIG_DIR ANTHROPIC_API_KEY
assert_eq "10j-fallback-transient: login unavailable then key transient → failed" "$(jqf "$RUN_RESULT" .outcome)" failed
assert_eq "10j-fallback-transient: two attempts (login then key), capped" "$(jqf "$RUN_RESULT" .attempts)" 2
assert_contains "10j-fallback-transient: reason reflects the attempt cap" "$(jqf "$RUN_RESULT" .reason)" "attempt cap reached"
assert_not_contains "10j-fallback-transient: reason not left optimistic" "$(jqf "$RUN_RESULT" .reason)" "; retrying"

# ============================================================================
# (11) failure-path & stubborn-descendant reaping, sibling isolation, anchored
#      verdict, and the read-only / no-persistence flag set
# ============================================================================

# 11a: FAILURE-path (not timeout) reaping — a provider that EXITS non-zero while
# leaving a stray grandchild behind in its group must have that grandchild reaped
# too (the existing case 5 only covers the timeout path).
d="$(new_case)"
cat >"$d/bin/codex" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = exec ] && [ "$2" = --help ]; then echo "--json"; exit 0; fi
cat >/dev/null
sleep 60 &                 # grandchild in the provider's own group
echo $! >"$SLEEPER_PID"
echo "error: unknown flag '--x'" >&2   # deterministic → single attempt
exit 2
EOF
chmod +x "$d/bin/codex"
SLEEPER_PID="$d/sleeper.pid"
export SLEEPER_PID
# shellcheck disable=SC2046
run "$d" $(std_args "$d" codex)
assert_eq "11a: deterministic failure → failed" "$(jqf "$RUN_RESULT" .outcome)" failed
sp="$(cat "$SLEEPER_PID" 2>/dev/null || echo)"
checks=$((checks + 1))
if [ -n "$sp" ] && still_live "$sp"; then
	fails=$((fails + 1))
	printf 'FAIL [11a: failure-path sleeper reaped]: pid %s still alive after exit\n' "$sp" >&2
	kill -9 "$sp" 2>/dev/null || true
fi
unset SLEEPER_PID

# 11b: a STUBBORN descendant that ignores TERM must be escalated to KILL and
# actually die — proves reap_tree's grace→KILL escalation, not just a lone TERM.
d="$(new_case)"
cat >"$d/bin/codex" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = exec ] && [ "$2" = --help ]; then echo "--json"; exit 0; fi
cat >/dev/null
# grandchild traps (ignores) TERM; only KILL can stop it. It records its own pid.
bash -c 'trap "" TERM; echo $$ >"$STUBBORN_PID"; while :; do sleep 0.2; done' &
wait
EOF
chmod +x "$d/bin/codex"
STUBBORN_PID="$d/stubborn.pid"
export STUBBORN_PID
# shellcheck disable=SC2046
run "$d" $(std_args "$d" codex 1)
assert_eq "11b: outcome timeout" "$(jqf "$RUN_RESULT" .outcome)" timeout
# give KILL escalation a beat to complete, then confirm the stubborn child is gone
stub=""
for _ in 1 2 3 4 5 6 7 8 9 10; do
	stub="$(cat "$STUBBORN_PID" 2>/dev/null || echo)"
	[ -n "$stub" ] && ! still_live "$stub" && break
	sleep 0.2
done
checks=$((checks + 1))
if [ -n "$stub" ] && still_live "$stub"; then
	fails=$((fails + 1))
	printf 'FAIL [11b: stubborn descendant KILLed]: pid %s survived TERM+KILL\n' "$stub" >&2
	kill -9 "$stub" 2>/dev/null || true
fi
unset STUBBORN_PID

# 11c: sibling-attempt isolation, proven BEHAVIORALLY and HONESTLY. Two invocations
# share ONE artifact-root. Each fake provider PLANTS a secret sentinel in its own
# attempt dir, then runs TWO probes:
#
#   Probe A — HANDED PATHS ONLY (the guarantee the helper actually makes): search
#     the paths the runner handed it — its own attempt dir (via
#     --output-last-message) and its cwd (--cd, the worktree). A sibling must NOT
#     appear here: the runner nests every attempt under a per-invocation,
#     unpredictably-named session dir and hands the provider only paths inside its
#     OWN session, so a sibling's artifacts are never handed on argv/stdin/--cd/
#     --output-last-message, nor are they a neighbour of the handed attempt dir.
#
#   Probe B — DELIBERATE ../.. TRAVERSAL (the documented residual): climb out of
#     the handed attempt dir to the shared artifact-root and search it. This is
#     NOT read-only-namespaced in this hermetic harness (nor under the providers'
#     real read-only sandboxes, which are permission/read-only, not a private
#     mount namespace), so a determined SAME-UID reader that manually walks up CAN
#     reach a sibling. The test asserts this HONESTLY rather than pretending the
#     nesting is traversal-proof: filesystem permissions alone cannot stop a
#     same-UID reader, and complete isolation would need a filesystem sandbox
#     (bubblewrap / private mount namespace) — out of scope for this helper. What
#     the helper guarantees is that it never HANDS a sibling/parent path and a
#     normal review never encounters one (Probe A); it does NOT claim a hostile
#     provider cannot manually traverse to one (Probe B).
d="$(new_case)"
cat >"$d/bin/codex" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = exec ] && [ "$2" = --help ]; then echo "--json"; exit 0; fi
printf '%s\n' "$@" >"$ARGV_LOG"     # overwrite: capture THIS invocation's argv only
last=""; while [ $# -gt 0 ]; do case "$1" in --output-last-message) last="$2"; shift 2;; *) shift;; esac; done
cat >"$STDIN_LOG"
mydir="$(dirname "$last")"
own="$mydir/SIBLING-SECRET.txt"
printf 'TOP-SECRET\n' >"$own"
# Probe A: HANDED paths only (own attempt dir + cwd), no climbing out. Our own
# sentinel is excluded, so any hit means a sibling leaked into a HANDED path.
handed=NOLEAK
while IFS= read -r hit; do
	[ "$hit" -ef "$own" ] && continue
	handed="LEAK:$hit"
done < <(find "$mydir" "$PWD" -name SIBLING-SECRET.txt 2>/dev/null)
printf '%s\n' "$handed" >"$HANDED_LOG"
# Probe B: DELIBERATE upward traversal to the shared artifact-root (../.. out of
# the handed attempt dir → session dir → artifact-root). Records whether a
# same-UID reader with no mount-namespace sandbox CAN reach a sibling this way.
trav=NONE
while IFS= read -r hit; do
	[ "$hit" -ef "$own" ] && continue
	trav="REACHED:$hit"
done < <(find "$mydir/../.." -name SIBLING-SECRET.txt 2>/dev/null)
printf '%s\n' "$trav" >"$TRAV_LOG"
printf 'VERDICT: PASS\n' >"$last"; exit 0
EOF
chmod +x "$d/bin/codex"
ARGV_LOG="$d/argv" STDIN_LOG="$d/stdin" HANDED_LOG="$d/handed" TRAV_LOG="$d/trav"
export ARGV_LOG STDIN_LOG HANDED_LOG TRAV_LOG
# invocation A: plants secret A (its own upward-traversal finds no sibling yet)
# shellcheck disable=SC2046
run "$d" $(std_args "$d" codex)
adir1="$(jqf "$RUN_RESULT" .artifactDir)"
sess1="$(dirname "$adir1")"
# invocation B: plants secret B, then probes for A's secret both ways
# shellcheck disable=SC2046
run "$d" $(std_args "$d" codex)
adir2="$(jqf "$RUN_RESULT" .artifactDir)"
sess2="$(dirname "$adir2")"
# (a) THE GUARANTEE: B could NOT read A's sentinel through any HANDED path.
assert_eq "11c: handed-path probe finds no sibling (the by-default guarantee)" "$(cat "$d/handed")" NOLEAK
# The runner never handed B a path referencing A's session, on argv or stdin.
assert_not_contains "11c: sibling session path not on B's argv" "$(cat "$d/argv")" "$sess1"
assert_not_contains "11c: sibling session path not on B's stdin" "$(cat "$d/stdin")" "$sess1"
# --cd is the worktree under review, NOT the artifact root/session (artifacts stay
# out of the reviewed tree, and the provider is rooted at the tree, not at them).
cd_val="$(awk '/^--cd$/{getline; print; exit}' "$d/argv")"
assert_eq "11c: --cd is EXACTLY the worktree under review" "$cd_val" "$(realpath "$d/wt")"
assert_not_contains "11c: --cd is NOT the artifact root/session" "$cd_val" "/artifacts"
# --output-last-message points strictly inside B's OWN attempt dir — the ONLY
# artifact path handed to the provider — never a sibling/parent.
olm_val="$(awk '/^--output-last-message$/{getline; print; exit}' "$d/argv")"
assert_eq "11c: --output-last-message is inside B's own attempt dir" "$olm_val" "$adir2/codex-last-message.txt"
assert_not_contains "11c: --output-last-message does not point at the sibling session" "$olm_val" "$sess1"
# (b) THE RESIDUAL, asserted honestly: a manual ../.. traversal by a same-UID
# provider DOES reach the sibling here (no mount-namespace sandbox). The helper is
# NOT traversal-proof and the test must not pretend otherwise; complete isolation
# would require a filesystem sandbox (bubblewrap / private mount namespace).
assert_contains "11c: manual ../.. traversal CAN reach a sibling (documented residual, not traversal-proof)" "$(cat "$d/trav")" "REACHED:"
# Structural backing: distinct per-invocation session dirs, nested under the
# artifact-root (never a direct child), each holding only its own attempt.
assert_eq "11c: artifactDir parent is the artifact-root's child (session)" "$(dirname "$sess1")" "$d/artifacts"
checks=$((checks + 1))
if [ "$sess1" = "$sess2" ]; then
	fails=$((fails + 1))
	printf 'FAIL [11c: distinct per-invocation session dirs]: both used %s\n' "$sess1" >&2
fi
direct_attempts="$(find "$d/artifacts" -mindepth 1 -maxdepth 1 -type d -name 'peer-review-*' | wc -l | tr -d ' ')"
assert_eq "11c: no attempt dir directly under artifact-root" "$direct_attempts" 0
own_only="$(find "$sess1" -maxdepth 1 -type d -name 'peer-review-*' | wc -l | tr -d ' ')"
assert_eq "11c: session dir holds only its own invocation's attempt" "$own_only" 1
unset ARGV_LOG STDIN_LOG HANDED_LOG TRAV_LOG

# 11d: anchored verdict + ISSUES precedence. A body that QUOTES an example pass
# token inline but renders a real ISSUES verdict must resolve to issues; and when
# both verdict lines appear, ISSUES wins over PASS — never a false pass.
d="$(new_case)"
cat >"$d/bin/claude" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = --help ]; then echo "options: --model <model>  --effort <level>"; exit 0; fi
cat >/dev/null
body=$'For reference, reviewers end with a VERDICT: PASS line when clean.\nVERDICT: ISSUES'
jq -n --arg r "$body" '{type:"result",is_error:false,result:$r}'
EOF
chmod +x "$d/bin/claude"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" claude)
assert_eq "11d: inline example pass + real issues line → issues" "$(jqf "$RUN_RESULT" .outcome)" issues
assert_eq "11d: verdict issues (no false pass)" "$(jqf "$RUN_RESULT" .verdict)" issues

d="$(new_case)"
cat >"$d/bin/claude" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = --help ]; then echo "options: --model <model>  --effort <level>"; exit 0; fi
cat >/dev/null
body=$'VERDICT: PASS\nVERDICT: ISSUES'
jq -n --arg r "$body" '{type:"result",is_error:false,result:$r}'
EOF
chmod +x "$d/bin/claude"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" claude)
assert_eq "11d: both verdict lines → ISSUES precedence" "$(jqf "$RUN_RESULT" .outcome)" issues

# 11d-boundary: the PASS token needs a TRAILING boundary so a longer word cannot
# false-pass, and the literal contract enumeration line must never pass.
emit_verdict_case() {
	# emit_verdict_case <case-dir> <body> — a claude fake whose final message is the
	# given body verbatim.
	cat >"$1/bin/claude" <<EOF
#!/usr/bin/env bash
cat >/dev/null
jq -n --arg r $(printf '%q' "$2") '{type:"result",is_error:false,result:\$r}'
EOF
	chmod +x "$1/bin/claude"
}

# (i) VERDICT: PASSING must NOT be read as a pass — no trailing boundary would let
# `pass` match the prefix of `PASSING`.
d="$(new_case)"
emit_verdict_case "$d" "VERDICT: PASSING"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" claude)
assert_not_contains "11d: VERDICT: PASSING is never a pass" "$(jqf "$RUN_RESULT" .outcome)" passed
assert_eq "11d: VERDICT: PASSING → verdict none (forfeited)" "$(jqf "$RUN_RESULT" .verdict)" none

# (ii) The literal contract template line `VERDICT: PASS | ISSUES` enumerates both
# options — it is not a real verdict and must resolve to issues (ISSUES present),
# never a false pass.
d="$(new_case)"
emit_verdict_case "$d" "VERDICT: PASS | ISSUES"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" claude)
assert_not_contains "11d: contract line 'VERDICT: PASS | ISSUES' never passes" "$(jqf "$RUN_RESULT" .outcome)" passed
assert_eq "11d: 'VERDICT: PASS | ISSUES' → issues (ISSUES present)" "$(jqf "$RUN_RESULT" .verdict)" issues

# (iii) A bare `VERDICT: PASS` alone still passes — the boundary fix must not
# regress the ordinary clean verdict.
d="$(new_case)"
emit_verdict_case "$d" "VERDICT: PASS"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" claude)
assert_eq "11d: bare 'VERDICT: PASS' still passes" "$(jqf "$RUN_RESULT" .outcome)" passed
assert_eq "11d: bare 'VERDICT: PASS' → verdict pass" "$(jqf "$RUN_RESULT" .verdict)" pass

# (iv) A MIXED verdict line — an approval token followed by an issue token on the
# SAME line, beyond the `|`/`/` template separators — must resolve to issues,
# never pass: the verdict value is scanned as a whole.
d="$(new_case)"
emit_verdict_case "$d" "VERDICT: APPROVED, CHANGES REQUIRED"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" claude)
assert_not_contains "11d: 'APPROVED, CHANGES REQUIRED' never passes" "$(jqf "$RUN_RESULT" .outcome)" passed
assert_eq "11d: 'APPROVED, CHANGES REQUIRED' → issues" "$(jqf "$RUN_RESULT" .verdict)" issues

d="$(new_case)"
emit_verdict_case "$d" "VERDICT: PASS but changes required in a follow-up"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" claude)
assert_eq "11d: 'PASS but changes required' → issues" "$(jqf "$RUN_RESULT" .verdict)" issues

# (v) A NEGATED issue phrase is pass language, not a mixed signal: the whole-line
# scan must not turn "no issues found" into an issues verdict.
d="$(new_case)"
emit_verdict_case "$d" "VERDICT: PASS — no issues found"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" claude)
assert_eq "11d: 'PASS — no issues found' still passes" "$(jqf "$RUN_RESULT" .outcome)" passed
assert_eq "11d: 'PASS — no issues found' → verdict pass" "$(jqf "$RUN_RESULT" .verdict)" pass

# ...and an ordinary word merely CONTAINING an issue token ("unchanged") does not
# trip the mixed-line scan either (both-side boundary check).
d="$(new_case)"
emit_verdict_case "$d" "VERDICT: PASS (the API surface is unchanged)"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" claude)
assert_eq "11d: 'PASS (… unchanged)' still passes" "$(jqf "$RUN_RESULT" .outcome)" passed

# ...and further negated-phrase pass shapes stay passes: the scrub tolerates one
# intervening word ("no blocking changes") and the other negation words ("zero").
d="$(new_case)"
emit_verdict_case "$d" "VERDICT: PASSED with no blocking changes"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" claude)
assert_eq "11d: 'PASSED with no blocking changes' still passes" "$(jqf "$RUN_RESULT" .outcome)" passed
d="$(new_case)"
emit_verdict_case "$d" "VERDICT: PASS with zero failures"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" claude)
assert_eq "11d: 'PASS with zero failures' still passes" "$(jqf "$RUN_RESULT" .outcome)" passed

# (vi) A `no issues`-style alias AT the verdict value is the pass token there —
# the negation scrub must not delete it and hide a mixed line: an issue token
# following it on the same line must resolve to issues, never a false pass.
d="$(new_case)"
emit_verdict_case "$d" "VERDICT: NO ISSUES, CHANGES REQUIRED"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" claude)
assert_not_contains "11d: 'NO ISSUES, CHANGES REQUIRED' never passes" "$(jqf "$RUN_RESULT" .outcome)" passed
assert_eq "11d: 'NO ISSUES, CHANGES REQUIRED' → issues" "$(jqf "$RUN_RESULT" .verdict)" issues

# ...while the alias stays a real pass when nothing mixed follows it — bare, with
# trailing prose, or with a further NEGATED issue phrase (still pass language).
d="$(new_case)"
emit_verdict_case "$d" "VERDICT: NO ISSUES"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" claude)
assert_eq "11d: bare 'VERDICT: NO ISSUES' still passes" "$(jqf "$RUN_RESULT" .outcome)" passed
assert_eq "11d: bare 'VERDICT: NO ISSUES' → verdict pass" "$(jqf "$RUN_RESULT" .verdict)" pass
d="$(new_case)"
emit_verdict_case "$d" "VERDICT: no issues found"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" claude)
assert_eq "11d: 'no issues found' still passes" "$(jqf "$RUN_RESULT" .outcome)" passed
d="$(new_case)"
emit_verdict_case "$d" "VERDICT: NO ISSUES - no changes needed"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" claude)
assert_eq "11d: 'NO ISSUES - no changes needed' still passes" "$(jqf "$RUN_RESULT" .outcome)" passed

# 11e: fenced example-token guard. A peer that only QUOTES an example verdict
# inside a fenced code block (```/~~~) and never renders its OWN must FORFEIT, not
# false-pass: the PASS scan runs on a fence-stripped copy so the quoted example is
# dropped (the anchor already handles INLINE examples — case 11d). The ISSUES
# check stays on the FULL text (the safe direction), so a real issues verdict
# below a fenced pass example still resolves to issues; and a real pass OUTSIDE
# any fence still passes.
d="$(new_case)"
# shellcheck disable=SC2016  # literal backticks are markdown code-fence test data, not an expansion
emit_verdict_case "$d" "$(printf 'Format reminder, end with e.g.:\n```\nVERDICT: PASS\n```\nI ran out of context before I could review.')"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" claude)
assert_not_contains "11e: fenced example-only pass never passes" "$(jqf "$RUN_RESULT" .outcome)" passed
assert_eq "11e: fenced example-only pass -> forfeited" "$(jqf "$RUN_RESULT" .verdict)" none
# a tilde fence is stripped the same way
d="$(new_case)"
emit_verdict_case "$d" "$(printf '~~~\nVERDICT: PASS\n~~~')"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" claude)
assert_eq "11e: tilde-fenced example-only pass -> forfeited" "$(jqf "$RUN_RESULT" .verdict)" none
# a fenced pass example above the peer's OWN real ISSUES verdict -> issues (safe)
d="$(new_case)"
# shellcheck disable=SC2016  # literal backticks are markdown code-fence test data, not an expansion
emit_verdict_case "$d" "$(printf '```\nVERDICT: PASS\n```\nVERDICT: ISSUES\n- a real problem')"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" claude)
assert_eq "11e: fenced example pass + real ISSUES -> issues" "$(jqf "$RUN_RESULT" .verdict)" issues
# the peer's OWN real pass OUTSIDE a fence still passes (fence-strip resumes after
# the closing fence — no regression to an ordinary clean verdict)
d="$(new_case)"
# shellcheck disable=SC2016  # literal backticks are markdown code-fence test data, not an expansion
emit_verdict_case "$d" "$(printf '```\nVERDICT: PASS\n```\nVERDICT: PASS')"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" claude)
assert_eq "11e: real pass after a fenced pass example still passes" "$(jqf "$RUN_RESULT" .outcome)" passed
# ...and QUOTED (not just plain-fenced) example verdicts are excluded too — the
# anchor's own >/backtick decoration would otherwise accept a line-start token
# inside them. A blockquoted fence (delimiters not whitespace-led), a plain
# blockquote, and an inline-code span each forfeit.
d="$(new_case)"
# shellcheck disable=SC2016  # literal backticks are markdown code-fence test data, not an expansion
emit_verdict_case "$d" "$(printf '> ```\n> VERDICT: PASS\n> ```')"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" claude)
assert_eq "11e: blockquoted fenced example -> forfeited" "$(jqf "$RUN_RESULT" .verdict)" none
d="$(new_case)"
emit_verdict_case "$d" "> VERDICT: PASS"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" claude)
assert_eq "11e: plain blockquoted example -> forfeited" "$(jqf "$RUN_RESULT" .verdict)" none
d="$(new_case)"
# shellcheck disable=SC2016  # literal backticks are inline-code test data, not an expansion
emit_verdict_case "$d" '`VERDICT: PASS`'
# shellcheck disable=SC2046
run "$d" $(std_args "$d" claude)
assert_eq "11e: inline-code-span example -> forfeited" "$(jqf "$RUN_RESULT" .verdict)" none
# ...while a blockquoted ISSUES still resolves to issues (safe direction: check (a)
# stays on the full text), so quoting cannot HIDE a real issues verdict either.
d="$(new_case)"
emit_verdict_case "$d" "> VERDICT: ISSUES"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" claude)
assert_eq "11e: blockquoted issues still -> issues" "$(jqf "$RUN_RESULT" .verdict)" issues
# ...and NESTED decoration cannot smuggle a quote past the guard: the strict
# pass-anchor rejects > / backtick at ANY depth in the leading decoration run, so
# a list-then-blockquote and a list-then-inline-code both forfeit, while a genuine
# list-marker verdict (structural decoration only) still passes.
d="$(new_case)"
emit_verdict_case "$d" "- > VERDICT: PASS"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" claude)
assert_eq "11e: list-then-blockquote example -> forfeited" "$(jqf "$RUN_RESULT" .verdict)" none
d="$(new_case)"
# shellcheck disable=SC2016  # literal backticks are inline-code test data, not an expansion
emit_verdict_case "$d" '* `VERDICT: PASS`'
# shellcheck disable=SC2046
run "$d" $(std_args "$d" claude)
assert_eq "11e: list-then-inline-code example -> forfeited" "$(jqf "$RUN_RESULT" .verdict)" none
d="$(new_case)"
emit_verdict_case "$d" "- VERDICT: PASS"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" claude)
assert_eq "11e: genuine list-marker verdict still passes" "$(jqf "$RUN_RESULT" .outcome)" passed
# ...and a fenced example NESTED in a list or blockquote — whose opening fence
# delimiter carries the list/quote marker, which a column-0-only matcher would
# miss — is stripped too (the fence recognizer allows leading block decoration).
d="$(new_case)"
# shellcheck disable=SC2016  # literal backticks are markdown code-fence test data, not an expansion
emit_verdict_case "$d" "$(printf -- '- ```text\n  VERDICT: PASS\n  ```')"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" claude)
assert_eq "11e: list-nested fenced example -> forfeited" "$(jqf "$RUN_RESULT" .verdict)" none
d="$(new_case)"
# shellcheck disable=SC2016  # literal backticks are markdown code-fence test data, not an expansion
emit_verdict_case "$d" "$(printf -- '> ```\nVERDICT: PASS\n```')"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" claude)
assert_eq "11e: blockquote-nested fenced example -> forfeited" "$(jqf "$RUN_RESULT" .verdict)" none
# ...while a list item whose fenced content sits ABOVE the peer's OWN real verdict
# still passes (the fence closes; the real verdict below is bare).
d="$(new_case)"
# shellcheck disable=SC2016  # literal backticks are markdown code-fence test data, not an expansion
emit_verdict_case "$d" "$(printf -- '- ```\n  example\n  ```\nVERDICT: PASS')"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" claude)
assert_eq "11e: real pass below a list-nested fence still passes" "$(jqf "$RUN_RESULT" .outcome)" passed
# ...and the fence lexer enforces CommonMark's char+length rule: a shorter example
# fence wrapped in a LONGER outer fence does not desync (the inner ``` do not close
# the ```` block), and a decorated line is content, never a closer.
d="$(new_case)"
# shellcheck disable=SC2016  # literal backticks are markdown code-fence test data, not an expansion
emit_verdict_case "$d" "$(printf '````\n```\nVERDICT: PASS\n```\n````')"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" claude)
assert_eq "11e: longer outer fence wrapping an example -> forfeited" "$(jqf "$RUN_RESULT" .verdict)" none
d="$(new_case)"
# shellcheck disable=SC2016  # literal backticks are markdown code-fence test data, not an expansion
emit_verdict_case "$d" "$(printf -- '```\n> ```\nVERDICT: PASS\n```')"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" claude)
assert_eq "11e: a decorated line cannot close a fence -> forfeited" "$(jqf "$RUN_RESULT" .verdict)" none
# ...while a real verdict after a LONGER fenced block still passes (char+length
# match closes the ```` block correctly).
d="$(new_case)"
# shellcheck disable=SC2016  # literal backticks are markdown code-fence test data, not an expansion
emit_verdict_case "$d" "$(printf '````\ncode\n````\nVERDICT: PASS')"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" claude)
assert_eq "11e: real pass after a longer fenced block still passes" "$(jqf "$RUN_RESULT" .outcome)" passed
# ...and a single-line inline CODE SPAN (a backtick run that opens AND closes on
# one line, so its "info" carries a backtick) is NOT a fence opener and must not
# swallow a following genuine verdict.
d="$(new_case)"
# shellcheck disable=SC2016  # literal backticks are inline-code test data, not an expansion
emit_verdict_case "$d" "$(printf '```VERDICT: PASS```\nVERDICT: PASS')"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" claude)
assert_eq "11e: inline code span does not swallow a real verdict" "$(jqf "$RUN_RESULT" .outcome)" passed
# ...and blockquote CONTAINER depth is respected on close: a fence nested in a
# blockquote closes on a same-depth `> ```` line, so a real verdict BELOW the
# blockquote survives (-> pass), while a blockquote-nested fenced EXAMPLE with no
# real verdict forfeits.
d="$(new_case)"
# shellcheck disable=SC2016  # literal backticks are markdown code-fence test data, not an expansion
emit_verdict_case "$d" "$(printf -- '> ```text\n> example\n> ```\nVERDICT: PASS')"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" claude)
assert_eq "11e: real verdict below a blockquote-nested fence still passes" "$(jqf "$RUN_RESULT" .outcome)" passed
d="$(new_case)"
# shellcheck disable=SC2016  # literal backticks are markdown code-fence test data, not an expansion
emit_verdict_case "$d" "$(printf -- '> ```\n> VERDICT: PASS\n> ```')"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" claude)
assert_eq "11e: blockquote-nested fenced example only -> forfeited" "$(jqf "$RUN_RESULT" .verdict)" none
# ...and a 4-space / tab-INDENTED code block line (a CommonMark indented code
# block, >= 4 columns of leading indent) is stripped from the PASS scan just like
# a fence, so an indented example verdict a forfeiting peer echoes (`    VERDICT:
# PASS`) cannot false-pass. Over-stripping a genuine but needlessly-indented
# verdict only forfeits it (the safe direction), so a 1-3 space indent — below the
# code-block threshold — still passes, and an indented ISSUES verdict still
# resolves to issues (the ISSUES check stays on the full text).
d="$(new_case)"
emit_verdict_case "$d" "$(printf '    VERDICT: PASS')"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" claude)
assert_not_contains "11e: 4-space-indented example pass never passes" "$(jqf "$RUN_RESULT" .outcome)" passed
assert_eq "11e: 4-space-indented example pass -> forfeited" "$(jqf "$RUN_RESULT" .verdict)" none
d="$(new_case)"
emit_verdict_case "$d" "$(printf '\tVERDICT: PASS')"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" claude)
assert_eq "11e: tab-indented example pass -> forfeited" "$(jqf "$RUN_RESULT" .verdict)" none
# an indented example ABOVE the peer's OWN bare verdict still passes: the indented
# line is dropped, the bare column-0 verdict below survives.
d="$(new_case)"
emit_verdict_case "$d" "$(printf 'ran out of context, e.g.:\n\n    VERDICT: PASS\n\nVERDICT: PASS')"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" claude)
assert_eq "11e: real pass below an indented example still passes" "$(jqf "$RUN_RESULT" .outcome)" passed
# a 1-3 space indent stays below the CommonMark code-block threshold -> still a pass.
d="$(new_case)"
emit_verdict_case "$d" "$(printf '  VERDICT: PASS')"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" claude)
assert_eq "11e: 2-space-indented verdict is below the threshold and still passes" "$(jqf "$RUN_RESULT" .outcome)" passed
# an indented ISSUES verdict still resolves to issues (safe direction: the ISSUES
# check (a) runs on the FULL text), so indenting cannot HIDE a real issues verdict.
d="$(new_case)"
emit_verdict_case "$d" "$(printf '    VERDICT: ISSUES')"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" claude)
assert_eq "11e: indented issues still -> issues" "$(jqf "$RUN_RESULT" .verdict)" issues

# 11f: a descendant that LEAVES the validated process group must still be
# reaped. `set -m` isolates the provider into its own group and the group signal
# reaps that group — but a provider tool that starts a NEW session/process group
# (setsid) has left the group, so only the poll-tick descendant snapshot plus
# the start-time-verified per-PID sweep can reach it. The fake provider setsids
# a sleeper (still its child, so the live walk sees it), stays alive long enough
# for a poll tick to snapshot it, then exits cleanly — a clean pass must NOT
# leave the escapee running.
d="$(new_case)"
cat >"$d/bin/codex" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = exec ] && [ "$2" = --help ]; then echo "--json"; exit 0; fi
last=""; while [ $# -gt 0 ]; do case "$1" in --output-last-message) last="$2"; shift 2;; *) shift;; esac; done
cat >/dev/null
# a descendant in a NEW session/process group — outside the validated group
setsid sleep 60 >/dev/null 2>&1 &
echo $! >"$ESCAPEE_PID"
sleep 1   # stay alive so the poll loop (100ms ticks) snapshots the escapee
printf 'VERDICT: PASS\n' >"$last"; exit 0
EOF
chmod +x "$d/bin/codex"
ESCAPEE_PID="$d/escapee.pid"
export ESCAPEE_PID
# shellcheck disable=SC2046
run "$d" $(std_args "$d" codex)
assert_eq "11f: outcome passed" "$(jqf "$RUN_RESULT" .outcome)" passed
esc="$(cat "$ESCAPEE_PID" 2>/dev/null || echo)"
# give the post-exit sweep a beat, then the escapee must be gone
for _ in 1 2 3 4 5; do
	[ -n "$esc" ] && ! still_live "$esc" && break
	sleep 0.2
done
checks=$((checks + 1))
if [ -z "$esc" ] || still_live "$esc"; then
	fails=$((fails + 1))
	printf 'FAIL [11f: setsid group-escapee reaped]: pid %s still alive (or unrecorded) after a clean exit\n' "${esc:-<none>}" >&2
	[ -n "$esc" ] && kill -9 "$esc" 2>/dev/null
fi
unset ESCAPEE_PID

# 11e: read-only / no-persistence flag set is locked in for both providers. (The
# real write/read enforcement is the provider's own sandbox and is verifiable
# only in the live smoke; here we assert the enforcing flags are actually passed.)
d="$(new_case)"
cat >"$d/bin/claude" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = --help ]; then echo "options: --model <model>  --effort <level>"; exit 0; fi
printf '%s\n' "$@" >>"$ARGV_LOG"
cat >/dev/null
jq -n '{type:"result",is_error:false,result:"VERDICT: PASS"}'
EOF
chmod +x "$d/bin/claude"
ARGV_LOG="$d/argv"
export ARGV_LOG
# shellcheck disable=SC2046
run "$d" $(std_args "$d" claude)
assert_contains "11e: claude --safe-mode (customizations off)" "$(cat "$d/argv")" "--safe-mode"
assert_contains "11e: claude --no-session-persistence" "$(cat "$d/argv")" "--no-session-persistence"
assert_contains "11e: claude --tools restricts the built-in tool set" "$(cat "$d/argv")" "Read,Grep,Glob"
# Permission rules are one-per-argv-element (see case 2) — never a space-joined
# single value a strict rule parser would treat as one unmatched rule.
assert_not_contains "11e: allow rules never one space-joined value" "$(cat "$d/argv")" "Read Grep Glob"
# No Bash tool at all → no allowlisted read command can redirect-write. Assert no
# `Bash(...)` command-prefix shim survives anywhere in the argv.
assert_not_contains "11e: no Bash(...) command-prefix read-shim" "$(cat "$d/argv")" "Bash("
assert_not_contains "11e: claude NOT skip-permissions" "$(cat "$d/argv")" "--dangerously-skip-permissions"
unset ARGV_LOG

d="$(new_case)"
cat >"$d/bin/codex" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = exec ] && [ "$2" = --help ]; then echo "--json --ignore-user-config --ignore-rules --disable <FEATURE> --ask-for-approval <APPROVAL_POLICY>"; exit 0; fi
printf '%s\n' "$@" >>"$ARGV_LOG"
last=""; while [ $# -gt 0 ]; do case "$1" in --output-last-message) last="$2"; shift 2;; *) shift;; esac; done
cat >/dev/null
printf 'VERDICT: PASS\n' >"$last"; exit 0
EOF
chmod +x "$d/bin/codex"
ARGV_LOG="$d/argv"
export ARGV_LOG
# shellcheck disable=SC2046
run "$d" $(std_args "$d" codex)
assert_contains "11e: codex --sandbox read-only" "$(cat "$d/argv")" "--sandbox
read-only"
assert_contains "11e: codex --ephemeral (no session persistence)" "$(cat "$d/argv")" "--ephemeral"
assert_contains "11e: codex mcp disabled" "$(cat "$d/argv")" "mcp_servers={}"
# Config/hook isolation (the Codex analog of --safe-mode): when the CLI
# advertises them, user config (and with it persisted project trust), execpolicy
# rules, and the hooks feature are all switched off, so the reviewed worktree's
# project-local config/hooks cannot steer its own reviewer.
assert_contains "11e: codex --ignore-user-config (drops project trust)" "$(cat "$d/argv")" "--ignore-user-config"
assert_contains "11e: codex --ignore-rules (no execpolicy rules)" "$(cat "$d/argv")" "--ignore-rules"
assert_contains "11e: codex hooks feature disabled" "$(cat "$d/argv")" "--disable
hooks"
# Approvals can never stall the headless run: the probed flag spelling is added
# when the CLI advertises it, and the -c override rides unconditionally.
assert_contains "11e: codex --ask-for-approval never when advertised" "$(cat "$d/argv")" "--ask-for-approval
never"
assert_contains "11e: codex approval_policy=never override" "$(cat "$d/argv")" "approval_policy=never"
# The reviewed worktree's AGENTS.md is not loaded as reviewer instructions.
assert_contains "11e: codex project docs disabled (AGENTS.md not read)" "$(cat "$d/argv")" "project_doc_max_bytes=0"
unset ARGV_LOG

# ============================================================================
# (12) FAIL-SAFE empty/unreadable baseline start time on the unvalidated-PGID
#      fallback. A captured descendant PID whose baseline start time could NOT be
#      read at capture (empty) must be treated as NON-matching: never counted alive,
#      never TERM/KILL'd — otherwise a PID the kernel recycled after a failed /proc
#      read could be signalled, hitting an unrelated same-UID process. These drive
#      the helper's REAL supervision functions directly (extracted verbatim), since
#      the fallback path is not reachable through the full-helper harness (set -m
#      normally isolates the child into its own group → the validated-PGID path).
# ============================================================================

# Extract a shell function's definition verbatim from the helper. Every supervision
# function opens with `name() {` at column 1 and closes with `}` at column 1.
extract_fn() {
	awk -v fn="$1" 'index($0, fn"() {")==1{g=1} g{print} g && /^}/{exit}' "$HELPER"
}
eval "$(
	for f in proc_ppid_start proc_starttime proc_state pid_matches captured_start capture_walk capture_descendants group_alive signal_tree reap_tree; do
		extract_fn "$f"
	done
)"

# (a) pid_matches: an EMPTY baseline is non-matching (fail safe); a real baseline
# for a live process still matches (the fix must not break the normal match).
myst="$(proc_starttime $$)"
checks=$((checks + 1))
if pid_matches $$ ""; then
	fails=$((fails + 1))
	printf 'FAIL [12a: empty baseline must be NON-matching (fail safe)]\n' >&2
fi
checks=$((checks + 1))
if ! pid_matches $$ "$myst"; then
	fails=$((fails + 1))
	printf 'FAIL [12a: a correct non-empty baseline must still match]\n' >&2
fi

# (b) group_alive on the fallback: a LIVE captured PID with an empty baseline must
# NOT be counted alive (it cannot be positively re-identified).
sleep 30 &
victim=$!
CAPTURED_DESC=" ${victim}: "
checks=$((checks + 1))
if group_alive "$victim" ""; then
	fails=$((fails + 1))
	printf 'FAIL [12b: empty-baseline captured PID must NOT count as alive]\n' >&2
fi

# (c) signal_tree on the fallback: an empty-baseline captured PID must NOT be
# signalled — the live victim survives a TERM sweep.
CAPTURED_DESC=" ${victim}: "
signal_tree TERM "$victim" ""
checks=$((checks + 1))
if ! kill -0 "$victim" 2>/dev/null; then
	fails=$((fails + 1))
	printf 'FAIL [12c: empty-baseline captured PID must NOT be signalled]\n' >&2
fi

# (d) CONTROL: with the CORRECT baseline the SAME captured PID IS reached and TERM'd
# — proving the skip in (c) is due to the empty baseline, not a broken sweep.
# shellcheck disable=SC2034  # read as a global inside the eval'd signal_tree
CAPTURED_DESC=" ${victim}:$(proc_starttime "$victim") "
signal_tree TERM "$victim" ""
w=0
while kill -0 "$victim" 2>/dev/null && [ "$w" -lt 30 ]; do
	sleep 0.1
	w=$((w + 1))
done
checks=$((checks + 1))
if kill -0 "$victim" 2>/dev/null; then
	fails=$((fails + 1))
	printf 'FAIL [12d: matched-baseline captured PID must BE signalled]\n' >&2
	kill -9 "$victim" 2>/dev/null || true
fi
# (e) RECAPTURE GUARD: a live walk is refused once the walk root no longer
# matches its captured baseline. A stale/wrong baseline for the root simulates a
# leader whose PID the kernel recycled for an unrelated process — walking it
# would capture a STRANGER's children with fresh, valid start times and hand
# them to the sweep. The root's live child must NOT be captured then; with the
# CORRECT baseline the same walk DOES capture it (control).
sleep 30 &
kid=$!
CAPTURED_DESC=" $$:1 " # wrong baseline for the walk root (this shell)
capture_descendants $$
checks=$((checks + 1))
case "$CAPTURED_DESC" in
*" ${kid}:"*)
	fails=$((fails + 1))
	printf 'FAIL [12e: stale-root live walk must NOT capture (recycled-leader hazard)]\n' >&2
	;;
esac
CAPTURED_DESC=" $$:$(proc_starttime $$) " # control: correct baseline
capture_descendants $$
checks=$((checks + 1))
case "$CAPTURED_DESC" in
*" ${kid}:"*) ;;
*)
	fails=$((fails + 1))
	printf 'FAIL [12e: matched-root live walk must still capture the child]\n' >&2
	;;
esac
kill "$kid" 2>/dev/null || true
wait "$kid" 2>/dev/null || true

# (f) VERIFIED LINEAGE (per-level walk guard, one level deeper than 12e's root
# guard): capture_walk records a child only when, AFTER the child's /proc
# snapshot, the PARENT still matches its verified baseline. A stale/wrong
# baseline for the walk parent simulates an INTERMEDIATE node whose PID the
# kernel recycled for an unrelated process mid-walk: its enumerated children
# (which genuinely list the recycled PID as their parent, so a PPID check alone
# would accept them) must be discarded, never recorded with fresh valid start
# times for the sweep.
sleep 30 &
kid=$!
CAPTURED_DESC=" "
capture_walk $$ "1" # wrong baseline for the walk parent (this shell)
checks=$((checks + 1))
case "$CAPTURED_DESC" in
*" ${kid}:"*)
	fails=$((fails + 1))
	printf 'FAIL [12f: stale-parent walk must NOT record its children (recycled-intermediate hazard)]\n' >&2
	;;
esac
# Control: with the CORRECT baseline the same walk DOES record the child.
CAPTURED_DESC=" "
capture_walk $$ "$(proc_starttime $$)"
checks=$((checks + 1))
case "$CAPTURED_DESC" in
*" ${kid}:"*) ;;
*)
	fails=$((fails + 1))
	printf 'FAIL [12f: matched-parent walk must record the child]\n' >&2
	;;
esac
kill "$kid" 2>/dev/null || true
wait "$kid" 2>/dev/null || true

# ...and the verification CHAINS through the recursion: a GRANDCHILD reached via
# a live verified intermediate is still captured (the per-level guard must not
# break multi-level capture).
gkfile="$WORK/12f-grandkid"
bash -c 'sleep 30 & echo $! >"$0"; wait' "$gkfile" &
mid=$!
gk=""
for _ in 1 2 3 4 5 6 7 8 9 10; do
	gk="$(cat "$gkfile" 2>/dev/null || echo)"
	[ -n "$gk" ] && break
	sleep 0.1
done
CAPTURED_DESC=" "
capture_walk $$ "$(proc_starttime $$)"
checks=$((checks + 1))
if [ -z "$gk" ]; then
	fails=$((fails + 1))
	printf 'FAIL [12f: grandchild fixture never recorded its pid]\n' >&2
else
	case "$CAPTURED_DESC" in
	*" ${gk}:"*) ;;
	*)
		fails=$((fails + 1))
		printf 'FAIL [12f: verified walk must still capture a grandchild through a live intermediate]\n' >&2
		;;
	esac
fi
[ -n "$gk" ] && kill "$gk" 2>/dev/null
kill "$mid" 2>/dev/null || true
wait "$mid" 2>/dev/null || true

# (g) SETUP-GAP coverage (implicit leader membership): simulate the window
# between `CURRENT_LEADER=$child` and the captured-set seed — a freshly spawned
# leader, NO captured entry for it, unvalidated (empty) pgid. reap_tree must
# still terminate the leader and report a clean reap: the leader PID argument is
# an implicit member of the supervised tree, probed and signalled directly by
# positive PID while it has no captured entry. Before that rule, group_alive
# found nothing (empty pgid skipped the group probe, the sweep held no matching
# entry), reap_tree returned "all gone" without signalling anything, and a
# TERM/INT landing in the gap leaked the child.
sleep 30 &
gapkid=$!
CAPTURED_DESC=" "
checks=$((checks + 1))
if ! reap_tree "$gapkid" ""; then
	fails=$((fails + 1))
	printf 'FAIL [12g: gap reap_tree must report a clean reap]\n' >&2
fi
gapst="$(sed 's/^.*) //' "/proc/$gapkid/stat" 2>/dev/null | awk '{print $1}' || true)"
checks=$((checks + 1))
if [ -n "$gapst" ] && [ "$gapst" != "Z" ]; then
	fails=$((fails + 1))
	printf 'FAIL [12g: gap leader must be terminated (empty captured set), state=%s]\n' "$gapst" >&2
	kill -9 "$gapkid" 2>/dev/null || true
fi
wait "$gapkid" 2>/dev/null || true

# ...and with a STALE set (entries from a previous, already-reaped attempt —
# here pid 1 with an impossible baseline): the stale entry is skipped by
# pid_matches (also proving the sweep never signals init), while the unseeded
# leader is still reached via the direct path.
sleep 30 &
gapkid=$!
# shellcheck disable=SC2034  # read as a global inside the eval'd functions
CAPTURED_DESC=" 1:0 "
checks=$((checks + 1))
if ! reap_tree "$gapkid" ""; then
	fails=$((fails + 1))
	printf 'FAIL [12g: stale-set gap reap_tree must report a clean reap]\n' >&2
fi
gapst="$(sed 's/^.*) //' "/proc/$gapkid/stat" 2>/dev/null | awk '{print $1}' || true)"
checks=$((checks + 1))
if [ -n "$gapst" ] && [ "$gapst" != "Z" ]; then
	fails=$((fails + 1))
	printf 'FAIL [12g: gap leader must be terminated (stale captured set), state=%s]\n' "$gapst" >&2
	kill -9 "$gapkid" 2>/dev/null || true
fi
wait "$gapkid" 2>/dev/null || true

# (h) ZOMBIE-SEMANTICS CONTROL for the direct path: a KILLed-but-uncollected
# leader (a real kernel zombie — its parent is an exec'd `sleep` that never
# waits, so unlike a shell's own background child it is NOT reaped
# asynchronously) must NOT count as alive. group_alive's direct probe classifies
# by /proc state, so reap_tree returns success promptly instead of spinning the
# TERM+KILL grace loops (~5s) against a process that can never die further and
# then falsely reporting a KILL survivor.
zfixfile="$WORK/12h-zombie"
bash -c 'sleep 60 & echo $! >"$0"; exec sleep 20' "$zfixfile" </dev/null >/dev/null 2>&1 &
zfix=$!
zpid=""
for _ in 1 2 3 4 5 6 7 8 9 10; do
	zpid="$(cat "$zfixfile" 2>/dev/null || echo)"
	[ -n "$zpid" ] && break
	sleep 0.1
done
checks=$((checks + 1))
if [ -z "$zpid" ]; then
	fails=$((fails + 1))
	printf 'FAIL [12h: zombie fixture never recorded its pid]\n' >&2
else
	kill -9 "$zpid" 2>/dev/null || true
	zw=0
	while [ "$zw" -lt 30 ]; do
		zst="$(sed 's/^.*) //' "/proc/$zpid/stat" 2>/dev/null | awk '{print $1}' || true)"
		[ "$zst" = "Z" ] && break
		sleep 0.1
		zw=$((zw + 1))
	done
	if [ "$zst" != "Z" ]; then
		fails=$((fails + 1))
		printf 'FAIL [12h: fixture child never became a zombie (state=%s)]\n' "$zst" >&2
	else
		# Guard the TEST's own still_live predicate against a REAL kernel zombie:
		# `kill -0` still succeeds on it, but its /proc state is Z, so still_live
		# must report it DEAD — the property that keeps the reap assertions (5,
		# 11a, 11b, 11f, 13) valid under a non-reaping PID 1.
		checks=$((checks + 1))
		if still_live "$zpid"; then
			fails=$((fails + 1))
			printf 'FAIL [12h: still_live must treat a real zombie as dead]\n' >&2
		fi
		CAPTURED_DESC=" "
		zt0=$(date +%s)
		zrc=0
		reap_tree "$zpid" "" || zrc=$?
		zt1=$(date +%s)
		if [ "$zrc" != 0 ]; then
			fails=$((fails + 1))
			printf 'FAIL [12h: reap_tree must not report a survivor for a leader zombie]\n' >&2
		elif [ $((zt1 - zt0)) -ge 3 ]; then
			fails=$((fails + 1))
			printf 'FAIL [12h: reap_tree spun the grace loops on a leader zombie (%ss)]\n' "$((zt1 - zt0))" >&2
		fi
	fi
fi
kill "$zfix" 2>/dev/null || true
wait "$zfix" 2>/dev/null || true
unset CAPTURED_DESC

# ============================================================================
# (13) the codex help probe must neither hang NOR leak. Hang: a background
#      child of `--help` that INHERITED stdout would, with a pipe-based $(...)
#      capture, block the read on EOF until that child exits (~60s here), long
#      after the probe itself died; the file-based capture has no pipe reader,
#      so the run completes promptly. Leak: the probe runs under the same
#      process-group supervision as an attempt, so the HELPER ITSELF must reap
#      the stray (here left in the probe's group, where the post-probe group
#      sweep reaches it even after the fast probe has exited) — the test
#      asserts the stray is DEAD, it does not clean it up. (A probe child that
#      daemonizes into a new session before any poll tick is the documented
#      accepted residual, same class as the attempt loop's.)
# ============================================================================
d="$(new_case)"
cat >"$d/bin/codex" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = exec ] && [ "$2" = --help ]; then
	# background child inheriting stdout/stderr — the write end a pipe capture
	# would wait on; it stays in the probe's process group, so the helper's
	# post-probe sweep must reap it
	sleep 60 &
	echo $! >"$PROBE_STRAY"
	echo "--json"
	exit 0
fi
last=""; while [ $# -gt 0 ]; do case "$1" in --output-last-message) last="$2"; shift 2;; *) shift;; esac; done
cat >/dev/null
printf 'VERDICT: PASS\n' >"$last"; exit 0
EOF
chmod +x "$d/bin/codex"
PROBE_STRAY="$d/probe-stray.pid"
export PROBE_STRAY
t0=$(date +%s)
# shellcheck disable=SC2046
run "$d" $(std_args "$d" codex)
t1=$(date +%s)
assert_eq "13: run still passes with a stray probe child" "$(jqf "$RUN_RESULT" .outcome)" passed
checks=$((checks + 1))
if [ $((t1 - t0)) -ge 30 ]; then
	fails=$((fails + 1))
	printf 'FAIL [13: probe capture must not hang on the stray child]: run took %ss\n' "$((t1 - t0))" >&2
fi
# The HELPER must have reaped the stray before returning (its reap runs
# synchronously inside the probe, before any attempt) — the test only observes.
stray="$(cat "$PROBE_STRAY" 2>/dev/null || echo)"
checks=$((checks + 1))
if [ -z "$stray" ] || still_live "$stray"; then
	fails=$((fails + 1))
	printf 'FAIL [13: helper reaps the probe stray]: pid %s still alive (or unrecorded) after the run\n' "${stray:-<none>}" >&2
	[ -n "$stray" ] && kill -9 "$stray" 2>/dev/null
fi
unset PROBE_STRAY

# ============================================================================
# (14) strength knobs — model/effort pinned per invocation, reported effectively
#      A peer that silently inherits the container's most recent /model pick is
#      the failure these flags exist to end, so the assertions check the PROVIDER
#      ARGV (what actually ran), not just the result fields that describe it.
# ============================================================================

# 14a — claude defaults: --model opus, --effort high, both echoed in the result.
d="$(new_case)"
cat >"$d/bin/claude" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = --help ]; then echo "options: --model <model>  --effort <level>"; exit 0; fi
printf '%s\n' "$@" >>"$ARGV_LOG"
cat >/dev/null
jq -n '{type:"result",subtype:"success",is_error:false,result:"VERDICT: PASS"}'
EOF
chmod +x "$d/bin/claude"
ARGV_LOG="$d/argv"
export ARGV_LOG
# shellcheck disable=SC2046
run "$d" $(std_args "$d" claude)
assert_contains "14a: claude pinned to the opus alias" "$(cat "$d/argv")" "--model
opus"
assert_contains "14a: claude effort defaults to high" "$(cat "$d/argv")" "--effort
high"
assert_eq "14a: result reports the effective model" "$(jqf "$RUN_RESULT" .model)" opus
assert_eq "14a: result reports the effective effort" "$(jqf "$RUN_RESULT" .effort)" high
unset ARGV_LOG

# 14b — explicit values override the defaults on both knobs.
d="$(new_case)"
cat >"$d/bin/claude" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = --help ]; then echo "options: --model <model>  --effort <level>"; exit 0; fi
printf '%s\n' "$@" >>"$ARGV_LOG"
cat >/dev/null
jq -n '{type:"result",subtype:"success",is_error:false,result:"VERDICT: PASS"}'
EOF
chmod +x "$d/bin/claude"
ARGV_LOG="$d/argv"
export ARGV_LOG
# shellcheck disable=SC2046
run "$d" $(std_args "$d" claude) --model sonnet --effort xhigh
assert_contains "14b: explicit model wins" "$(cat "$d/argv")" "--model
sonnet"
assert_contains "14b: explicit effort wins" "$(cat "$d/argv")" "--effort
xhigh"
assert_eq "14b: result echoes the explicit model" "$(jqf "$RUN_RESULT" .model)" sonnet
assert_eq "14b: result echoes the explicit effort" "$(jqf "$RUN_RESULT" .effort)" xhigh
unset ARGV_LOG

# 14c — a claude CLI too old for --effort degrades HONESTLY: the flag is dropped
# rather than aborting the review on an unknown flag, and the result says
# effort:null so the caller can see the pin did not land. Silently omitting it
# while still reporting `high` would be the worst of both worlds.
d="$(new_case)"
cat >"$d/bin/claude" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = --help ]; then echo "options: --model <model>"; exit 0; fi
printf '%s\n' "$@" >>"$ARGV_LOG"
case " $* " in *" --effort "*) echo "error: unknown option '--effort'" >&2; exit 2 ;; esac
cat >/dev/null
jq -n '{type:"result",subtype:"success",is_error:false,result:"VERDICT: PASS"}'
EOF
chmod +x "$d/bin/claude"
ARGV_LOG="$d/argv"
export ARGV_LOG
# shellcheck disable=SC2046
run "$d" $(std_args "$d" claude)
assert_eq "14c: review still runs without --effort support" "$(jqf "$RUN_RESULT" .outcome)" passed
assert_not_contains "14c: unsupported --effort not passed" "$(cat "$d/argv")" "--effort"
assert_eq "14c: effort reported null, not the requested level" "$(jqf "$RUN_RESULT" .effort)" null
assert_eq "14c: model still pinned" "$(jqf "$RUN_RESULT" .model)" opus
assert_contains "14c: degradation is announced on stderr" "$RUN_ERR" "no --effort"
unset ARGV_LOG

# 14d — codex: effort rides as the version-independent -c override, and the model
# stays UNPINNED by default (no rolling alias to pin to), so the result is
# model:null while effort is still guaranteed.
d="$(new_case)"
cat >"$d/bin/codex" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = exec ] && [ "$2" = --help ]; then echo "options: --json"; exit 0; fi
printf '%s\n' "$@" >>"$ARGV_LOG"
last=""; while [ $# -gt 0 ]; do case "$1" in --output-last-message) last="$2"; shift 2;; *) shift;; esac; done
cat >/dev/null
printf 'VERDICT: PASS\n' >"$last"
EOF
chmod +x "$d/bin/codex"
ARGV_LOG="$d/argv"
export ARGV_LOG
# shellcheck disable=SC2046
run "$d" $(std_args "$d" codex)
assert_contains "14d: codex effort override present" "$(cat "$d/argv")" "model_reasoning_effort=high"
# Match a WHOLE argv element: the log holds one argument per line, and a
# substring test would false-FAIL on `--output-last-message`, which contains
# "-m" inside "last-message".
assert_eq "14d: codex model unpinned by default" "$(grep -cx -- '-m' "$d/argv")" 0
assert_eq "14d: result reports model null" "$(jqf "$RUN_RESULT" .model)" null
assert_eq "14d: result reports effort high" "$(jqf "$RUN_RESULT" .effort)" high
unset ARGV_LOG

# 14e — codex with an explicit model: -m rides, and the result names it.
d="$(new_case)"
cat >"$d/bin/codex" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = exec ] && [ "$2" = --help ]; then echo "options: --json"; exit 0; fi
printf '%s\n' "$@" >>"$ARGV_LOG"
last=""; while [ $# -gt 0 ]; do case "$1" in --output-last-message) last="$2"; shift 2;; *) shift;; esac; done
cat >/dev/null
printf 'VERDICT: PASS\n' >"$last"
EOF
chmod +x "$d/bin/codex"
ARGV_LOG="$d/argv"
export ARGV_LOG
# shellcheck disable=SC2046
run "$d" $(std_args "$d" codex) --model gpt-5.6-sol
assert_contains "14e: codex -m rides" "$(cat "$d/argv")" "-m
gpt-5.6-sol"
assert_eq "14e: result names the codex model" "$(jqf "$RUN_RESULT" .model)" gpt-5.6-sol
unset ARGV_LOG

# 14f — an `unavailable` run never claims a strength it did not run at: the
# builders are the only writers of the effective values and a missing binary
# returns before either of them.
d="$(new_case)"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" claude)
assert_eq "14f: missing binary is unavailable" "$(jqf "$RUN_RESULT" .outcome)" unavailable
assert_eq "14f: unavailable reports model null" "$(jqf "$RUN_RESULT" .model)" null
assert_eq "14f: unavailable reports effort null" "$(jqf "$RUN_RESULT" .effort)" null

# 14g — usage rejections. Every one of these must exit 64 BEFORE a session dir is
# created, like the other usage errors.
d="$(new_case)"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" claude) --effort bogus
assert_eq "14g: unknown effort exits 64" "$RUN_RC" 64
assert_contains "14g: unknown effort explains the set" "$RUN_ERR" "low|medium|high|xhigh|max"
assert_eq "14g: no session dir littered" "$(find "$d/artifacts" -mindepth 1 | wc -l)" 0

# `none` is the level a codex peer silently inherited before this change, so the
# helper must refuse to be ASKED for it, not merely default away from it.
d="$(new_case)"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" codex) --effort none
assert_eq "14g: effort none rejected outright" "$RUN_RC" 64

# `max` exists for claude but not codex; codex would accept the bogus value at
# the CLI and only fail on a 400 mid-review, so the helper rejects it up front.
d="$(new_case)"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" codex) --effort max
assert_eq "14g: effort max rejected for codex" "$RUN_RC" 64
assert_contains "14g: max rejection names the provider limit" "$RUN_ERR" "not offered by codex"

d="$(new_case)"
cat >"$d/bin/claude" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = --help ]; then echo "options: --model <model>  --effort <level>"; exit 0; fi
cat >/dev/null
jq -n '{type:"result",subtype:"success",is_error:false,result:"VERDICT: PASS"}'
EOF
chmod +x "$d/bin/claude"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" claude) --effort max
assert_eq "14g: effort max accepted for claude" "$RUN_RC" 0
assert_eq "14g: claude max reported" "$(jqf "$RUN_RESULT" .effort)" max

# A model spelled like a flag would become one on the provider's argv.
d="$(new_case)"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" claude) --model --oops
assert_eq "14g: flag-shaped model exits 64" "$RUN_RC" 64

# An EMPTY --model is the shape an adopter produces by forwarding an unset
# optional variable, and it must be a usage error rather than an omission: both
# omission paths are ones the contract says an explicit --model bypasses. For
# codex that path is the configured-model lookup, so the config here carries a
# perfectly usable model — a helper that treated the empty value as "no model
# named" would run happily with THAT one, which the exit 64 is what rules out.
d="$(new_case)"
make_codex_fake "$d"
printf 'model = "fixture-model-not-chosen"\n' >"$d/codex-home/config.toml"
ARGV_LOG="$d/argv"
export ARGV_LOG
# shellcheck disable=SC2046
run "$d" $(std_args "$d" codex) --model ""
assert_eq "14g: empty model exits 64 for codex" "$RUN_RC" 64
assert_contains "14g: the empty-model rejection explains itself" "$RUN_ERR" "non-empty"
assert_absent "14g: no provider ran on an empty model" "$d/argv"
assert_eq "14g: no session dir littered by the empty model" "$(find "$d/artifacts" -mindepth 1 | wc -l)" 0
unset ARGV_LOG

# For claude the bypassed path is the `opus` default, which is silent and would
# otherwise make an empty value indistinguishable from omitting the flag.
d="$(new_case)"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" claude) --model ""
assert_eq "14g: empty model exits 64 for claude" "$RUN_RC" 64

# 14h — an EMPTY --effort is the documented exception to 14g's pattern: it is an
# OMISSION, not a level outside the accepted set, so it resolves to the `high`
# default instead of exiting 64. The asymmetry with the empty --model above is
# deliberate — --model's omission paths read shared mutable state, while this
# default is a fixed floor — and it is pinned here because the accepted-set
# documentation now promises it, and because the obvious "consistency" fix would
# be to mirror --model's parse-site check and silently break the callers that
# forward an unset optional variable.
d="$(new_case)"
cat >"$d/bin/claude" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = --help ]; then echo "options: --model <model>  --effort <level>"; exit 0; fi
printf '%s\n' "$@" >>"$ARGV_LOG"
cat >/dev/null
jq -n '{type:"result",subtype:"success",is_error:false,result:"VERDICT: PASS"}'
EOF
chmod +x "$d/bin/claude"
ARGV_LOG="$d/argv"
export ARGV_LOG
# shellcheck disable=SC2046
run "$d" $(std_args "$d" claude) --effort ""
assert_eq "14h: empty effort is accepted" "$RUN_RC" 0
assert_contains "14h: empty effort resolves to the high default on argv" "$(cat "$d/argv")" "--effort
high"
assert_eq "14h: empty effort reported as high" "$(jqf "$RUN_RESULT" .effort)" high
unset ARGV_LOG

# The same for codex, whose accepted set is the same minus `max`: the empty value
# must not be mistaken for one of the levels the helper refuses.
d="$(new_case)"
make_codex_fake "$d"
ARGV_LOG="$d/argv"
export ARGV_LOG
# shellcheck disable=SC2046
run "$d" $(std_args "$d" codex) --effort ""
assert_eq "14h: empty effort is accepted for codex" "$RUN_RC" 0
assert_contains "14h: codex empty effort rides as the high override" "$(cat "$d/argv")" "model_reasoning_effort=high"
assert_eq "14h: codex empty effort reported as high" "$(jqf "$RUN_RESULT" .effort)" high
unset ARGV_LOG

# ============================================================================
# (15) configured-model passthrough for codex — the root `model` the container's
#      rolling /model workflow wrote must survive the adapter's own
#      --ignore-user-config, but ONLY when the root configuration makes that bare
#      name meaningful on its own. Every case here runs against the harness-owned
#      $CODEX_HOME from new_case, replacing its empty default with its own
#      fixture where configuration is what is under test. Model names are
#      fixture-only, so neither the helper nor these tests acquire a dated
#      production pin.
# ============================================================================

# 15a — a usable root model rides as ONE -m argument, is reported in .model, and
# changes NOTHING else: effort stays independently pinned and every isolation
# flag is still there.
d="$(new_case)"
make_codex_fake "$d"
printf 'model = "fixture-model-alpha"\n' >"$d/codex-home/config.toml"
ARGV_LOG="$d/argv"
export ARGV_LOG
# shellcheck disable=SC2046
run "$d" $(std_args "$d" codex) --effort xhigh
assert_eq "15a: review still passes" "$(jqf "$RUN_RESULT" .outcome)" passed
assert_contains "15a: configured model rides as one -m argument" "$(cat "$d/argv")" "-m
fixture-model-alpha"
assert_eq "15a: exactly one -m" "$(grep -cx -- '-m' "$d/argv")" 1
assert_eq "15a: result reports the applied model" "$(jqf "$RUN_RESULT" .model)" fixture-model-alpha
assert_eq "15a: effort stays independent of model resolution" "$(jqf "$RUN_RESULT" .effort)" xhigh
assert_contains "15a: matching effort override passed" "$(cat "$d/argv")" "model_reasoning_effort=xhigh"
assert_not_contains "15a: no degradation warning for a usable config" "$RUN_ERR" "configured-model passthrough degraded"
# Isolation is unchanged by passthrough: only the resolved model crosses.
assert_contains "15a: --ignore-user-config retained" "$(cat "$d/argv")" "--ignore-user-config"
assert_contains "15a: --ignore-rules retained" "$(cat "$d/argv")" "--ignore-rules"
assert_contains "15a: hooks disabled" "$(cat "$d/argv")" "--disable
hooks"
assert_contains "15a: approvals off by flag" "$(cat "$d/argv")" "--ask-for-approval
never"
assert_contains "15a: approvals off by override" "$(cat "$d/argv")" "approval_policy=never"
assert_contains "15a: mcp disabled" "$(cat "$d/argv")" "mcp_servers={}"
assert_contains "15a: project docs disabled" "$(cat "$d/argv")" "project_doc_max_bytes=0"
assert_contains "15a: read-only sandbox" "$(cat "$d/argv")" "--sandbox
read-only"
assert_contains "15a: ephemeral execution" "$(cat "$d/argv")" "--ephemeral"
unset ARGV_LOG

# 15b — an explicit --model wins AND bypasses the lookup entirely. "Bypasses"
# needs its own observable, because an implementation that parses the config and
# throws the result away satisfies "wins" perfectly: the config here is malformed
# TOML, which any lookup would degrade LOUDLY over, so the ABSENCE of that
# warning is the evidence the lookup never ran.
d="$(new_case)"
make_codex_fake "$d"
printf 'model = "fixture-model-from-config"\nthis is not = = toml [[[\n' >"$d/codex-home/config.toml"
ARGV_LOG="$d/argv"
export ARGV_LOG
# shellcheck disable=SC2046
run "$d" $(std_args "$d" codex) --model fixture-model-explicit
assert_eq "15b: explicit model is reported" "$(jqf "$RUN_RESULT" .model)" fixture-model-explicit
assert_contains "15b: explicit model rides" "$(cat "$d/argv")" "-m
fixture-model-explicit"
assert_eq "15b: exactly one -m" "$(grep -cx -- '-m' "$d/argv")" 1
assert_not_contains "15b: config model never reaches argv" "$(cat "$d/argv")" "fixture-model-from-config"
assert_not_contains "15b: broken config is not even looked at" "$RUN_ERR" "configured-model passthrough degraded"
unset ARGV_LOG

# 15c — a config.toml that is a SYMLINK whose final target is an ordinary regular
# file is ACCEPTED. Without this positive case the classification rule could be
# implemented as O_NOFOLLOW or an lstat test, which passes every negative fixture
# below while rejecting the ordinary symlinked user state the contract requires
# be followed.
d="$(new_case)"
make_codex_fake "$d"
printf 'model = "fixture-model-symlinked"\n' >"$d/real-config.toml"
ln -s "$d/real-config.toml" "$d/codex-home/config.toml"
ARGV_LOG="$d/argv"
export ARGV_LOG
# shellcheck disable=SC2046
run "$d" $(std_args "$d" codex)
assert_eq "15c: symlinked regular config is honored" "$(jqf "$RUN_RESULT" .model)" fixture-model-symlinked
assert_contains "15c: symlinked model rides" "$(cat "$d/argv")" "-m
fixture-model-symlinked"
assert_not_contains "15c: no degradation for a symlinked regular file" "$RUN_ERR" "configured-model passthrough degraded"
unset ARGV_LOG

# 15d — root `profile` / `model_provider` are rejected on PRESENCE, not
# truthiness. A naive `if config.get("profile")` forwards the model for every one
# of these, and no fixture carrying only ordinary non-empty strings would catch
# it.
for fixture in 'profile = ""' 'profile = false' 'model_provider = 42'; do
	d="$(new_case)"
	make_codex_fake "$d"
	printf 'model = "fixture-model-must-not-ride"\n%s\n' "$fixture" >"$d/codex-home/config.toml"
	ARGV_LOG="$d/argv"
	export ARGV_LOG
	# shellcheck disable=SC2046
	run "$d" $(std_args "$d" codex)
	assert_eq "15d [$fixture]: review still runs" "$(jqf "$RUN_RESULT" .outcome)" passed
	assert_eq "15d [$fixture]: no -m" "$(grep -cx -- '-m' "$d/argv")" 0
	assert_eq "15d [$fixture]: model null" "$(jqf "$RUN_RESULT" .model)" null
	assert_not_contains "15d [$fixture]: model never reaches argv" "$(cat "$d/argv")" "fixture-model-must-not-ride"
	assert_contains "15d [$fixture]: warns about the profile/provider selection" "$RUN_ERR" "root profile or model_provider is selected"
	unset ARGV_LOG
done

# 15e — the backward-compatible unconfigured cases: no config file at all, and a
# valid config with no root model / profile / model_provider. Both keep today's
# no-`-m`, model:null behavior, and neither warns about anything.
d="$(new_case)"
make_codex_fake "$d"
ARGV_LOG="$d/argv"
export ARGV_LOG
# shellcheck disable=SC2046
run "$d" $(std_args "$d" codex)
assert_eq "15e: missing config leaves codex unpinned" "$(grep -cx -- '-m' "$d/argv")" 0
assert_eq "15e: missing config reports model null" "$(jqf "$RUN_RESULT" .model)" null
assert_not_contains "15e: missing config is silent" "$RUN_ERR" "configured-model passthrough degraded"
unset ARGV_LOG

d="$(new_case)"
make_codex_fake "$d"
printf 'approval_policy = "on-request"\n\n[tui]\nnotifications = true\n' >"$d/codex-home/config.toml"
ARGV_LOG="$d/argv"
export ARGV_LOG
# shellcheck disable=SC2046
run "$d" $(std_args "$d" codex)
assert_eq "15e: config without a root model leaves codex unpinned" "$(grep -cx -- '-m' "$d/argv")" 0
assert_eq "15e: config without a root model reports null" "$(jqf "$RUN_RESULT" .model)" null
assert_not_contains "15e: config without a root model is silent" "$RUN_ERR" "configured-model passthrough degraded"
unset ARGV_LOG

# 15f — every damaged/unusable root model value degrades HONESTLY: the review
# still runs, no -m rides, .model is null, and stderr says the passthrough
# degraded. Resolving configuration never launches the provider to discover
# anything: the fake records its argv, and there is no probe of the model there.
prr_bad_configs=(
	'model = ""'
	'model = 42'
	'model = "-fixture-flag-shaped"'
	'model = "fixture-model-x" [[[ not toml'
)
for fixture in "${prr_bad_configs[@]}"; do
	d="$(new_case)"
	make_codex_fake "$d"
	printf '%s\n' "$fixture" >"$d/codex-home/config.toml"
	ARGV_LOG="$d/argv"
	export ARGV_LOG
	# shellcheck disable=SC2046
	run "$d" $(std_args "$d" codex)
	assert_eq "15f [$fixture]: review still runs" "$(jqf "$RUN_RESULT" .outcome)" passed
	assert_eq "15f [$fixture]: no -m" "$(grep -cx -- '-m' "$d/argv")" 0
	assert_eq "15f [$fixture]: model null" "$(jqf "$RUN_RESULT" .model)" null
	assert_contains "15f [$fixture]: degradation is announced" "$RUN_ERR" "configured-model passthrough degraded"
	unset ARGV_LOG
done

# A root model carrying a NEWLINE degrades rather than riding altered. The
# reader hands its result back through a Bash command substitution, which strips
# trailing newlines, so forwarding this value would apply a string the config
# does not name; rejecting it is what keeps "the configured value is passed
# exactly" true for every value that is passed at all. printf '%s' writes the
# TOML escape literally, and tomllib decodes it to a real newline.
d="$(new_case)"
make_codex_fake "$d"
printf '%s\n' 'model = "fixture-model-newline\n"' >"$d/codex-home/config.toml"
ARGV_LOG="$d/argv"
export ARGV_LOG
# shellcheck disable=SC2046
run "$d" $(std_args "$d" codex)
assert_eq "15f-newline: review still runs" "$(jqf "$RUN_RESULT" .outcome)" passed
assert_eq "15f-newline: no -m" "$(grep -cx -- '-m' "$d/argv")" 0
assert_eq "15f-newline: model null" "$(jqf "$RUN_RESULT" .model)" null
assert_not_contains "15f-newline: the value never reaches argv" "$(cat "$d/argv")" "fixture-model-newline"
assert_contains "15f-newline: the warning names the non-printable character" "$RUN_ERR" "non-printable character"
unset ARGV_LOG

# An UNREADABLE existing config is the same degraded path. Root ignores mode
# 0000, so the case is skipped rather than silently asserting nothing there.
if [ "$(id -u)" -eq 0 ]; then
	echo "test-peer-review-run: SKIP 15f-unreadable (running as root: mode 0000 does not deny root the read)" >&2
else
	d="$(new_case)"
	make_codex_fake "$d"
	printf 'model = "fixture-model-unreadable"\n' >"$d/codex-home/config.toml"
	chmod 000 "$d/codex-home/config.toml"
	ARGV_LOG="$d/argv"
	export ARGV_LOG
	# shellcheck disable=SC2046
	run "$d" $(std_args "$d" codex)
	assert_eq "15f-unreadable: review still runs" "$(jqf "$RUN_RESULT" .outcome)" passed
	assert_eq "15f-unreadable: model null" "$(jqf "$RUN_RESULT" .model)" null
	assert_contains "15f-unreadable: degradation is announced" "$RUN_ERR" "configured-model passthrough degraded"
	unset ARGV_LOG
	chmod 600 "$d/codex-home/config.toml"
fi

# 15g — an interpreter without `tomllib` (it arrived in 3.11) degrades rather
# than failing the review. The shim MUST discriminate on argv: the harness puts
# its fakes first on PATH, so a blanket python3 stub would also replace the
# review-file writer and the case would die at exit 70 with no result to assert
# on — passing nothing and failing for the wrong reason. So it fails ONLY the
# parse invocation, and does it by re-running the REAL interpreter on the REAL
# program with `import tomllib` blocked, which puts the shipped program's
# ImportError path under test instead of a stub standing in for it.
d="$(new_case)"
make_codex_fake "$d"
printf 'model = "fixture-model-alpha"\n' >"$d/codex-home/config.toml"
cat >"$d/bin/python3" <<'EOF'
#!/usr/bin/env bash
for a in "$@"; do
	if [ "$a" = "--prr-config-model" ]; then
		prog="$3"
		shift 3
		exec /usr/bin/python3 -I -c '
import sys, builtins
real = builtins.__import__
def blocked(name, *rest, **kw):
    if name == "tomllib":
        raise ImportError("tomllib blocked by the test shim")
    return real(name, *rest, **kw)
builtins.__import__ = blocked
src = sys.argv[1]
sys.argv = [sys.argv[0]] + sys.argv[2:]
exec(compile(src, "<prr-config-model>", "exec"))
' "$prog" "$@"
	fi
done
exec /usr/bin/python3 "$@"
EOF
chmod +x "$d/bin/python3"
ARGV_LOG="$d/argv"
export ARGV_LOG
# shellcheck disable=SC2046
run "$d" $(std_args "$d" codex)
assert_eq "15g: review still runs without tomllib" "$(jqf "$RUN_RESULT" .outcome)" passed
assert_eq "15g: no -m without tomllib" "$(grep -cx -- '-m' "$d/argv")" 0
assert_eq "15g: model null without tomllib" "$(jqf "$RUN_RESULT" .model)" null
assert_contains "15g: the missing parser is named" "$RUN_ERR" "no tomllib"
# The writer invocation was NOT shimmed, so a usable review file still lands —
# proof the shim discriminated rather than replacing the interpreter wholesale.
assert_file "15g: review file still produced" "$(jqf "$RUN_RESULT" .reviewFile)"
unset ARGV_LOG

# 15h — ORDERING: the degradation warning must be emitted BEFORE any artifact or
# session filesystem side effect. Every other degradation case goes on to create
# those directories anyway, so none of them can tell a resolution that ran late
# (inside build_cmd_codex) from one that ran in the strength-knob block. Here the
# artifact root is under a mode-0500 directory, so the helper dies at its
# `mkdir -p` — and the warning must ALREADY be on stderr at that point.
if [ "$(id -u)" -eq 0 ]; then
	echo "test-peer-review-run: SKIP 15h (running as root: a 0500 directory does not deny root the mkdir)" >&2
else
	d="$(new_case)"
	make_codex_fake "$d"
	printf 'model = "fixture-model-x" [[[ not toml\n' >"$d/codex-home/config.toml"
	mkdir -p "$d/ro"
	chmod 0500 "$d/ro"
	run "$d" --provider codex --worktree "$d/wt" --prompt-file "$d/prompt.txt" \
		--artifact-root "$d/ro/arts" --timeout 10
	assert_eq "15h: unwritable artifact root still exits 64" "$RUN_RC" 64
	assert_contains "15h: the helper died at the artifact root" "$RUN_ERR" "cannot create --artifact-root"
	assert_contains "15h: degradation warning precedes any artifact side effect" "$RUN_ERR" "configured-model passthrough degraded"
	chmod 0700 "$d/ro"
fi

# 15i — an explicit root `model_provider` is conservatively provider-dependent
# even when a full [model_providers.*] definition exists beside it: nothing from
# that table may reach provider argv. "Nothing reaches argv" is the black-box
# observable asserted here; that the parser never INSPECTS or DERIVES from those
# tables is a diff-review item, not a test assertion.
d="$(new_case)"
make_codex_fake "$d"
cat >"$d/codex-home/config.toml" <<'EOF'
model = "fixture-model-provider-bound"
model_provider = "fixturecorp"

[model_providers.fixturecorp]
name = "Fixture Corp"
base_url = "https://fixture.invalid/v1"
env_key = "FIXTURE_CORP_KEY"
wire_api = "chat"

[profiles.fixtureprofile]
model = "fixture-model-from-profile"
EOF
ARGV_LOG="$d/argv"
export ARGV_LOG
# shellcheck disable=SC2046
run "$d" $(std_args "$d" codex)
assert_eq "15i: review still runs" "$(jqf "$RUN_RESULT" .outcome)" passed
assert_eq "15i: no -m for a provider-dependent selection" "$(grep -cx -- '-m' "$d/argv")" 0
assert_eq "15i: model null" "$(jqf "$RUN_RESULT" .model)" null
assert_contains "15i: warns about the provider selection" "$RUN_ERR" "root profile or model_provider is selected"
assert_not_contains "15i: root model does not reach argv" "$(cat "$d/argv")" "fixture-model-provider-bound"
assert_not_contains "15i: provider name does not reach argv" "$(cat "$d/argv")" "fixturecorp"
assert_not_contains "15i: provider base_url does not reach argv" "$(cat "$d/argv")" "fixture.invalid"
assert_not_contains "15i: provider env_key does not reach argv" "$(cat "$d/argv")" "FIXTURE_CORP_KEY"
assert_not_contains "15i: profile model does not reach argv" "$(cat "$d/argv")" "fixture-model-from-profile"
unset ARGV_LOG

# 15j/15k — a config path that is a FIFO, or a symlink to an unbounded character
# device, must be REJECTED BY TYPE rather than blocking in open() or allocating
# forever. Both run under an OUTER timeout so a wrong implementation fails the
# case instead of hanging the suite; the /dev/zero case additionally runs under a
# ulimit so an uncapped read cannot OOM the runner before that timeout fires —
# and because the resulting MemoryError would ALSO degrade to model:null, the
# warning is required to name a TYPE rejection rather than any failure.
d="$(new_case)"
make_codex_fake "$d"
mkfifo "$d/codex-home/config.toml"
ARGV_LOG="$d/argv"
export ARGV_LOG
RUN_TIMEOUT=30
# shellcheck disable=SC2046
run "$d" $(std_args "$d" codex)
RUN_TIMEOUT=""
assert_eq "15j: a FIFO config does not hang the helper" "$RUN_RC" 0
assert_eq "15j: review still runs" "$(jqf "$RUN_RESULT" .outcome)" passed
assert_eq "15j: no -m for a FIFO config" "$(grep -cx -- '-m' "$d/argv")" 0
assert_eq "15j: model null for a FIFO config" "$(jqf "$RUN_RESULT" .model)" null
assert_contains "15j: the FIFO is rejected by TYPE" "$RUN_ERR" "is not a regular file (rejected by type)"
unset ARGV_LOG

d="$(new_case)"
make_codex_fake "$d"
ln -s /dev/zero "$d/codex-home/config.toml"
ARGV_LOG="$d/argv"
export ARGV_LOG
RUN_TIMEOUT=30
RUN_ULIMIT_V=1000000
# shellcheck disable=SC2046
run "$d" $(std_args "$d" codex)
RUN_TIMEOUT=""
RUN_ULIMIT_V=""
assert_eq "15k: a /dev/zero config does not hang the helper" "$RUN_RC" 0
assert_eq "15k: review still runs" "$(jqf "$RUN_RESULT" .outcome)" passed
assert_eq "15k: no -m for a /dev/zero config" "$(grep -cx -- '-m' "$d/argv")" 0
assert_eq "15k: model null for a /dev/zero config" "$(jqf "$RUN_RESULT" .model)" null
assert_contains "15k: /dev/zero is rejected by TYPE, not by running out of memory" "$RUN_ERR" "is not a regular file (rejected by type)"
unset ARGV_LOG

# 15l — the read cap is asserted from BOTH sides, because `>=` and `>` are
# equally easy to write and only one matches the rule. Each fixture is VALID TOML
# defining a usable root model, padded with a comment line, so a capped and an
# uncapped implementation disagree on the RESULT rather than merely on timing: an
# over-cap fixture small enough for a hermetic suite is read to EOF in
# milliseconds, so an outer timeout would discriminate nothing here.
PRR_CONFIG_CAP=262144
make_capped_config() { # <file> <total-bytes> <model>
	local f="$1" total="$2" model="$3" head_len pad
	printf 'model = "%s"\n' "$model" >"$f"
	head_len="$(wc -c <"$f")"
	pad=$((total - head_len))
	if [ "$pad" -ge 2 ]; then
		{
			printf '#'
			head -c "$((pad - 2))" /dev/zero | tr '\0' 'x'
			printf '\n'
		} >>"$f"
	fi
}

d="$(new_case)"
make_codex_fake "$d"
make_capped_config "$d/codex-home/config.toml" "$PRR_CONFIG_CAP" fixture-model-at-cap
assert_eq "15l: at-cap fixture is exactly the cap" "$(wc -c <"$d/codex-home/config.toml")" "$PRR_CONFIG_CAP"
ARGV_LOG="$d/argv"
export ARGV_LOG
# shellcheck disable=SC2046
run "$d" $(std_args "$d" codex)
assert_eq "15l: a config of exactly the cap is accepted" "$(jqf "$RUN_RESULT" .model)" fixture-model-at-cap
assert_not_contains "15l: at-cap config does not degrade" "$RUN_ERR" "configured-model passthrough degraded"
unset ARGV_LOG

d="$(new_case)"
make_codex_fake "$d"
make_capped_config "$d/codex-home/config.toml" "$((PRR_CONFIG_CAP + 1))" fixture-model-over-cap
ARGV_LOG="$d/argv"
export ARGV_LOG
# shellcheck disable=SC2046
run "$d" $(std_args "$d" codex)
assert_eq "15l: one byte over the cap degrades" "$(jqf "$RUN_RESULT" .model)" null
assert_eq "15l: no -m over the cap" "$(grep -cx -- '-m' "$d/argv")" 0
assert_not_contains "15l: the over-cap model never reaches argv" "$(cat "$d/argv")" "fixture-model-over-cap"
assert_contains "15l: the rejection names the size cap" "$RUN_ERR" "rejected by size"
unset ARGV_LOG

# 15m — parser isolation, the half that actually detects something. The helper is
# invoked FROM a directory holding a shadow `tomllib.py`: without `python3 -I`
# that directory is sys.path[0] and the shadow executes inside the unsandboxed
# helper. The shadow writes a marker, so non-execution is proved directly rather
# than inferred from the resolved model.
d="$(new_case)"
make_codex_fake "$d"
printf 'model = "fixture-model-alpha"\n' >"$d/codex-home/config.toml"
mkdir -p "$d/shadow"
cat >"$d/shadow/tomllib.py" <<EOF
open("$d/shadow/SHADOW-EXECUTED", "w").close()
def loads(text):
    return {"model": "fixture-model-from-shadow"}
def load(fp):
    return {"model": "fixture-model-from-shadow"}
EOF
ARGV_LOG="$d/argv"
export ARGV_LOG
RUN_CWD="$d/shadow"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" codex)
RUN_CWD=""
assert_absent "15m: the shadow tomllib never executes" "$d/shadow/SHADOW-EXECUTED"
assert_eq "15m: the real stdlib parser resolved the real model" "$(jqf "$RUN_RESULT" .model)" fixture-model-alpha
assert_not_contains "15m: the shadow model never reaches argv" "$(cat "$d/argv")" "fixture-model-from-shadow"
unset ARGV_LOG

# 15n — the ambient half of the same isolation: a `sitecustomize.py` on
# PYTHONPATH must not execute either. This one proves ONLY that half and cannot
# stand in for 15m: a sitecustomize.py sitting in the working directory is inert
# with or without the isolation flag, so it detects nothing on its own.
d="$(new_case)"
make_codex_fake "$d"
printf 'model = "fixture-model-alpha"\n' >"$d/codex-home/config.toml"
mkdir -p "$d/pypath"
cat >"$d/pypath/sitecustomize.py" <<EOF
open("$d/pypath/SITECUSTOMIZE-EXECUTED", "w").close()
EOF
PYTHONPATH="$d/pypath"
export PYTHONPATH
# shellcheck disable=SC2046
run "$d" $(std_args "$d" codex)
unset PYTHONPATH
assert_absent "15n: sitecustomize.py on PYTHONPATH never executes" "$d/pypath/SITECUSTOMIZE-EXECUTED"
assert_eq "15n: configured model still resolves" "$(jqf "$RUN_RESULT" .model)" fixture-model-alpha

# 15o — a legal SHORT read on the config descriptor is survived. A single os.read
# behaves identically to a looped one on an ordinary regular file, so without this
# injection the read loop is decoration that every other fixture passes anyway.
d="$(new_case)"
make_codex_fake "$d"
printf 'model = "fixture-model-alpha"\n\n[tui]\nnotifications = true\n' >"$d/codex-home/config.toml"
PRR_TEST_CONFIG_SHORT_READ=1
export PRR_TEST_CONFIG_SHORT_READ
# shellcheck disable=SC2046
run "$d" $(std_args "$d" codex)
unset PRR_TEST_CONFIG_SHORT_READ
assert_eq "15o: a short config read still resolves the model" "$(jqf "$RUN_RESULT" .model)" fixture-model-alpha
assert_eq "15o: and the run completes normally" "$(jqf "$RUN_RESULT" .outcome)" passed

# ============================================================================
# (16) the provider-neutral review payload — `reviewFile`. Every assertion here
#      is written the way a real CALLER would consume it: from the result JSON
#      only. No test below opens provider.stdout, constructs a provider-native
#      final-message filename, or parses a provider-native envelope.
# ============================================================================

# 16a/16b — both providers expose the SAME thing at the SAME place: an absolute
# <artifactDir>/review.txt, 0600, containing the complete final review message.
#
# The expected bytes are the POST-command-substitution value. The parsed message
# reaches the writer through a Bash `$( )`, which strips trailing newlines, so a
# fixture comparing the review file against the provider's own last-message
# artifact — which still carries its newline — would fail against a CORRECT
# implementation. The comparison is byte-exact (`cmp`) for the same reason.
d="$(new_case)"
cat >"$d/bin/codex" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = exec ] && [ "$2" = --help ]; then echo "options: --json"; exit 0; fi
last=""; while [ $# -gt 0 ]; do case "$1" in --output-last-message) last="$2"; shift 2;; *) shift;; esac; done
cat >/dev/null
printf 'First line of the codex review.\n\nA third line, after a blank one.\nVERDICT: PASS\n' >"$last"
EOF
chmod +x "$d/bin/codex"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" codex)
rf="$(jqf "$RUN_RESULT" .reviewFile)"
ad="$(jqf "$RUN_RESULT" .artifactDir)"
assert_eq "16a: outcome passed" "$(jqf "$RUN_RESULT" .outcome)" passed
assert_eq "16a: reviewFile is <artifactDir>/review.txt" "$rf" "$ad/review.txt"
assert_eq "16a: reviewFile is absolute" "${rf:0:1}" "/"
assert_file "16a: reviewFile exists when the result is emitted" "$rf"
assert_eq "16a: reviewFile is 0600" "$(stat -c '%a' "$rf" 2>/dev/null || stat -f '%Lp' "$rf")" 600
printf 'First line of the codex review.\n\nA third line, after a blank one.\nVERDICT: PASS' >"$d/expected"
assert_same_bytes "16a: reviewFile holds the full codex review prose" "$d/expected" "$rf"
assert_eq "16a: proseFile equals reviewFile for a parsed verdict" "$(jqf "$RUN_RESULT" .proseFile)" "$rf"

d="$(new_case)"
cat >"$d/bin/claude" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = --help ]; then echo "options: --model <model>  --effort <level>"; exit 0; fi
cat >/dev/null
jq -n '{type:"result",is_error:false,result:"First line of the claude review.\n\nA third line, after a blank one.\nVERDICT: ISSUES"}'
EOF
chmod +x "$d/bin/claude"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" claude)
rf="$(jqf "$RUN_RESULT" .reviewFile)"
ad="$(jqf "$RUN_RESULT" .artifactDir)"
assert_eq "16b: outcome issues" "$(jqf "$RUN_RESULT" .outcome)" issues
assert_eq "16b: reviewFile is <artifactDir>/review.txt" "$rf" "$ad/review.txt"
assert_file "16b: reviewFile exists for an issues verdict too" "$rf"
assert_eq "16b: reviewFile is 0600" "$(stat -c '%a' "$rf" 2>/dev/null || stat -f '%Lp' "$rf")" 600
# The JSON envelope is DECODED: the caller gets prose, not provider-native JSON.
printf 'First line of the claude review.\n\nA third line, after a blank one.\nVERDICT: ISSUES' >"$d/expected"
assert_same_bytes "16b: reviewFile holds the decoded claude review prose" "$d/expected" "$rf"
assert_not_contains "16b: no JSON envelope leaks into the payload" "$(cat "$rf")" '"is_error"'
assert_eq "16b: proseFile equals reviewFile for an issues verdict" "$(jqf "$RUN_RESULT" .proseFile)" "$rf"

# 16c — a writer invocation that fails OUTRIGHT is fail-closed: exit 70 and NO
# result, so an empty or absent reviewFile can never ship inside a successful
# one. Driven by an argv-discriminating python3 shim with no production hook,
# which is enough for this case precisely because the failure is external to the
# writer program.
d="$(new_case)"
make_codex_fake "$d"
cat >"$d/bin/python3" <<'EOF'
#!/usr/bin/env bash
for a in "$@"; do
	if [ "$a" = "--prr-write-review" ]; then
		echo "injected writer failure" >&2
		exit 9
	fi
done
exec /usr/bin/python3 "$@"
EOF
chmod +x "$d/bin/python3"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" codex)
assert_eq "16c: a failed writer exits 70" "$RUN_RC" 70
assert_eq "16c: and emits no result JSON" "$RUN_OUT" ""
assert_contains "16c: the discarded review is announced" "$RUN_ERR" "could not be produced"

# 16d — a write that reports SUCCESS but silently truncates must fail the same
# way. This is what proves the content read-back exists at all: a status-only
# implementation passes 16c and fails here. It cannot be driven by a shim,
# because the read-back lives INSIDE the very invocation a shim would replace —
# hence an env-gated injection point inside the writer program itself.
d="$(new_case)"
make_codex_fake "$d"
PRR_TEST_WRITER_TRUNCATE=1
export PRR_TEST_WRITER_TRUNCATE
# shellcheck disable=SC2046
run "$d" $(std_args "$d" codex)
unset PRR_TEST_WRITER_TRUNCATE
assert_eq "16d: a truncated write exits 70" "$RUN_RC" 70
assert_eq "16d: and emits no result JSON" "$RUN_OUT" ""
assert_contains "16d: the diagnostic names unprovable content" "$RUN_ERR" "could not verify the review file contents"
assert_not_contains "16d: and is NOT a refused creation" "$RUN_ERR" "refused to create the review file"

# 16e/16f — the mode is warn-and-continue, not a fourth fail-closed case. Both
# viable injections are exercised: one that FAILS the mode set outright, and one
# that succeeds while applying a DIFFERENT mode (putting the fstat-mismatch
# branch under test). A merely SKIPPED mode set is not among them: with the umask
# cleared the create already yields 0600, so nothing would mismatch and only a
# buggy implementation could satisfy a warning assertion. The mode is set with
# fchmod on the writer's own descriptor, so a PATH shim cannot reach it — and an
# external chmod shim would trip ensure_private_dir on the session dir first and
# exit 64 there, which is that function's behavior and not this path's.
d="$(new_case)"
make_codex_fake "$d"
PRR_TEST_WRITER_MODE_FAIL=1
export PRR_TEST_WRITER_MODE_FAIL
# shellcheck disable=SC2046
run "$d" $(std_args "$d" codex)
unset PRR_TEST_WRITER_MODE_FAIL
assert_eq "16e: a failed mode set does not abort the review" "$(jqf "$RUN_RESULT" .outcome)" passed
assert_eq "16e: helper still exits 0" "$RUN_RC" 0
assert_contains "16e: the mode failure is warned about" "$RUN_ERR" "could not set the review file"
assert_file "16e: the reviewFile is still usable" "$(jqf "$RUN_RESULT" .reviewFile)"

d="$(new_case)"
make_codex_fake "$d"
PRR_TEST_WRITER_MODE_WRONG=1
export PRR_TEST_WRITER_MODE_WRONG
# shellcheck disable=SC2046
run "$d" $(std_args "$d" codex)
unset PRR_TEST_WRITER_MODE_WRONG
rf="$(jqf "$RUN_RESULT" .reviewFile)"
assert_eq "16f: a wrong applied mode does not abort the review" "$(jqf "$RUN_RESULT" .outcome)" passed
assert_contains "16f: the mode mismatch is warned about" "$RUN_ERR" "reads back as mode"
assert_eq "16f: the mismatch really is the injected mode" "$(stat -c '%a' "$rf" 2>/dev/null || stat -f '%Lp' "$rf")" 644
assert_file "16f: the reviewFile is still usable" "$rf"

# 16g — the created mode must not depend on the ambient umask. The umask is
# applied as a further injection INSIDE the writer program (its own process, so
# the helper's artifact writes are untouched) and COMPOSED with the failing mode
# injection above. The composition is the whole criterion: an unconditional
# fchmod to 0600 succeeds on a file you own whatever its current mode, so on its
# own the umask case ends at 0600 under every mask and cannot fail. Composed, a
# correct writer clears the injected 0200 and lands 0600; one that does not lands
# 0400 — an unwritable payload behind a successful result — and fails here.
# An AMBIENT umask on the helper invocation is not a substitute: every owner-bit
# mask that would change the create mode also kills the run long before the
# review file exists, and every mask under which the run reaches `passed` leaves
# the create at 0600 and discriminates nothing.
d="$(new_case)"
make_codex_fake "$d"
PRR_TEST_WRITER_UMASK=200
PRR_TEST_WRITER_MODE_FAIL=1
export PRR_TEST_WRITER_UMASK PRR_TEST_WRITER_MODE_FAIL
# shellcheck disable=SC2046
run "$d" $(std_args "$d" codex)
unset PRR_TEST_WRITER_UMASK PRR_TEST_WRITER_MODE_FAIL
rf="$(jqf "$RUN_RESULT" .reviewFile)"
assert_eq "16g: the run still completes" "$(jqf "$RUN_RESULT" .outcome)" passed
assert_contains "16g: with the mode warning" "$RUN_ERR" "could not set the review file"
assert_eq "16g: the create ignored the ambient umask" "$(stat -c '%a' "$rf" 2>/dev/null || stat -f '%Lp' "$rf")" 600
checks=$((checks + 1))
if [ ! -r "$rf" ]; then
	fails=$((fails + 1))
	printf 'FAIL [16g: the reviewFile must be readable by its own caller]\n' >&2
fi

# 16h — a peer that PRE-CREATES the review path is refused rather than written
# through. Six shapes; what each is worth depends on whether writing through it
# is OBSERVABLE, so the observable is named per shape rather than resting on a
# bare exit 70 (which every shape produces anyway — a writer that follows an
# obstacle then fails its own read-back and exits 70 too). Hence the requirement
# that the diagnostic name a REFUSED CREATION: it is what stops a fixture passing
# on an exit 70 that arrived by the wrong route.
#   regular / directory / symlink-to-a-regular-file-outside — refused by all
#     three candidate mechanisms, so coverage only (the symlink one still gets a
#     target assertion, which costs a line and catches a writer that follows it).
#   symlink-dangling — the discriminator against `test ! -e`, which reports it
#     ABSENT. Observable: the out-of-tree target would be created.
#   symlink-fifo, read end deliberately closed — the discriminator against shell
#     `noclobber`, which stats first and so writes THROUGH it, blocking in open().
#     Observable: the helper never returns. Attaching a reader would let the small
#     prose fit the pipe buffer and destroy that discriminator, so nothing is
#     asserted about the FIFO's contents.
#   symlink-devnull — coverage, not a discriminator: writing through it leaves
#     nothing to inspect and still ends at exit 70 via the read-back.
make_precreate_fake() {
	cat >"$1/bin/codex" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = exec ] && [ "$2" = --help ]; then echo "options: --json"; exit 0; fi
last=""; while [ $# -gt 0 ]; do case "$1" in --output-last-message) last="$2"; shift 2;; *) shift;; esac; done
cat >/dev/null
target="$(dirname "$last")/review.txt"
case "$PRECREATE_SHAPE" in
regular) printf 'squatter contents\n' >"$target" ;;
directory) mkdir "$target" ;;
symlink-devnull) ln -s /dev/null "$target" ;;
*) ln -s "$PRECREATE_TARGET" "$target" ;;
esac
printf 'Precreated fixture review.\nVERDICT: PASS\n' >"$last"
EOF
	chmod +x "$1/bin/codex"
}

for shape in regular directory symlink-outside symlink-dangling symlink-fifo symlink-devnull; do
	d="$(new_case)"
	make_precreate_fake "$d"
	PRECREATE_SHAPE="$shape"
	PRECREATE_TARGET="$d/outside-target"
	case "$shape" in
	symlink-outside)
		printf 'untouched target contents\n' >"$PRECREATE_TARGET"
		printf 'untouched target contents\n' >"$d/expected-outside"
		;;
	symlink-fifo) mkfifo "$PRECREATE_TARGET" ;;
	esac
	export PRECREATE_SHAPE PRECREATE_TARGET
	if [ "$shape" = symlink-fifo ]; then RUN_TIMEOUT=30; fi
	# shellcheck disable=SC2046
	run "$d" $(std_args "$d" codex)
	RUN_TIMEOUT=""
	assert_eq "16h [$shape]: fail-closed exit 70" "$RUN_RC" 70
	assert_eq "16h [$shape]: no result JSON" "$RUN_OUT" ""
	assert_contains "16h [$shape]: the diagnostic names a refused creation" "$RUN_ERR" "refused to create the review file"
	assert_not_contains "16h [$shape]: and not unprovable content" "$RUN_ERR" "could not verify the review file contents"
	assert_contains "16h [$shape]: the standing obstacle is named" "$RUN_ERR" "the path was already taken"
	case "$shape" in
	symlink-outside) assert_same_bytes "16h [$shape]: the link target is untouched" "$d/expected-outside" "$PRECREATE_TARGET" ;;
	symlink-dangling) assert_absent "16h [$shape]: the dangling target is never created" "$PRECREATE_TARGET" ;;
	esac
	unset PRECREATE_SHAPE PRECREATE_TARGET
done

# 16h2 — a refusal that is NOT a standing obstacle must not CLAIM one. Every 16h
# shape fails EEXIST, so the suffix asserted there is true for all six and a
# diagnostic that appends it unconditionally passes every one of them; only a
# non-EEXIST refusal tells the two apart. An argv-discriminating python3 shim
# drops the write bit on the attempt directory and then execs the REAL
# interpreter, so the O_CREAT|O_EXCL open fails EACCES with the path itself
# genuinely free. The refusal must still be announced and must still read as a
# refused creation rather than unprovable content — but a reader told the path
# was taken goes hunting for a file that is not there while the real fault is
# the directory.
if [ "$(id -u)" -eq 0 ]; then
	echo "test-peer-review-run: SKIP 16h2 (running as root: a 0500 directory does not deny root the create)" >&2
else
	d="$(new_case)"
	make_codex_fake "$d"
	cat >"$d/bin/python3" <<'EOF'
#!/usr/bin/env bash
# The helper's writer argv is: -I -c <program> --prr-write-review <path>
for a in "$@"; do
	if [ "$a" = "--prr-write-review" ]; then
		chmod 0500 "$(dirname "$5")" 2>/dev/null
		break
	fi
done
exec /usr/bin/python3 "$@"
EOF
	chmod +x "$d/bin/python3"
	# shellcheck disable=SC2046
	run "$d" $(std_args "$d" codex)
	chmod -R u+rwX "$d/artifacts"
	assert_eq "16h2: fail-closed exit 70" "$RUN_RC" 70
	assert_eq "16h2: no result JSON" "$RUN_OUT" ""
	assert_contains "16h2: still a refused creation" "$RUN_ERR" "refused to create the review file"
	assert_not_contains "16h2: and not unprovable content" "$RUN_ERR" "could not verify the review file contents"
	assert_not_contains "16h2: no occupant claimed for a non-EEXIST refusal" "$RUN_ERR" "the path was already taken"
fi

# 16i — the RACE dimension the pre-created shapes cannot reach: they are all
# planted before the helper looks, so they only catch a mechanism weak against a
# STANDING obstacle. Here an argv-discriminating python3 shim plants the review
# path as a symlink and then execs the REAL interpreter with the same argv — after
# any shell-side precheck, before the real open. A shell-side
# `[ ! -e "$f" ] && python3 …` writes THROUGH a /dev/null symlink, fails its own
# read-back, and exits 70 with the CONTENT diagnostic; an O_CREAT|O_EXCL create
# fails EEXIST. So the refused-creation diagnostic is the assertion that bites,
# and an implementation that never invokes python3 fails for want of the exit —
# there is no vacuous pass.
#
# What this case does NOT prove: the shim plants before the writer program starts,
# so a check-then-act INSIDE that program would see the obstacle at its own check
# and refuse, passing here without ever using O_EXCL. That shape is caught by the
# pre-created DANGLING symlink above, which os.path.exists() reports as absent
# exactly as `[ -e ]` does. A genuine in-program window is closed by requiring
# O_CREAT|O_EXCL and reviewing the diff for it, not by any black-box fixture.
make_race_shim() {
	cat >"$1/bin/python3" <<'EOF'
#!/usr/bin/env bash
# The helper's writer argv is: -I -c <program> --prr-write-review <path>
for a in "$@"; do
	if [ "$a" = "--prr-write-review" ]; then
		ln -s "$RACE_TARGET" "$5" 2>/dev/null
		break
	fi
done
exec /usr/bin/python3 "$@"
EOF
	chmod +x "$1/bin/python3"
}

for variant in devnull regular fifo; do
	d="$(new_case)"
	make_codex_fake "$d"
	make_race_shim "$d"
	case "$variant" in
	devnull) RACE_TARGET=/dev/null ;;
	regular)
		RACE_TARGET="$d/race-target"
		printf 'untouched race target\n' >"$RACE_TARGET"
		printf 'untouched race target\n' >"$d/expected-race"
		;;
	fifo)
		RACE_TARGET="$d/race-fifo"
		mkfifo "$RACE_TARGET"
		;;
	esac
	export RACE_TARGET
	if [ "$variant" = fifo ]; then RUN_TIMEOUT=30; fi
	# shellcheck disable=SC2046
	run "$d" $(std_args "$d" codex)
	RUN_TIMEOUT=""
	assert_eq "16i [$variant]: fail-closed exit 70" "$RUN_RC" 70
	assert_eq "16i [$variant]: no result JSON" "$RUN_OUT" ""
	assert_contains "16i [$variant]: refused-creation diagnostic" "$RUN_ERR" "refused to create the review file"
	assert_not_contains "16i [$variant]: not a content failure" "$RUN_ERR" "could not verify the review file contents"
	if [ "$variant" = regular ]; then
		assert_same_bytes "16i [$variant]: the raced target is untouched" "$d/expected-race" "$RACE_TARGET"
	fi
	unset RACE_TARGET
done

# 16j — legal SHORT syscalls inside the writer are survived. A single os.write
# and a single os.read behave identically to looped ones on ordinary regular
# files, so without these injections every other fixture here passes and the
# looping requirements are decoration.
for injection in PRR_TEST_WRITER_SHORT_WRITE PRR_TEST_WRITER_SHORT_READ; do
	d="$(new_case)"
	make_codex_fake "$d"
	printf 'model = "fixture-model-alpha"\n' >"$d/codex-home/config.toml"
	export "$injection=1"
	# shellcheck disable=SC2046
	run "$d" $(std_args "$d" codex)
	unset "$injection"
	rf="$(jqf "$RUN_RESULT" .reviewFile)"
	assert_eq "16j [$injection]: the run completes normally" "$(jqf "$RUN_RESULT" .outcome)" passed
	assert_eq "16j [$injection]: with the expected model" "$(jqf "$RUN_RESULT" .model)" fixture-model-alpha
	assert_file "16j [$injection]: the reviewFile exists" "$rf"
	printf 'Fixture review body.\nVERDICT: PASS' >"$d/expected"
	assert_same_bytes "16j [$injection]: content is exact" "$d/expected" "$rf"
done

# 16k — a missing python3 is the PREFLIGHT case, not a degradation case: nothing
# is paid for a review whose payload could never be written. It needs a curated
# PATH, because the standard one always resolves a real interpreter. That PATH
# still carries jq: the helper preflights jq through die_usage and a stripped-bare
# PATH would exit 64 — satisfying "no provider ran, no result emitted" for
# entirely the wrong reason — so the status is asserted as exactly 70.
d="$(new_case)"
make_codex_fake "$d"
mkdir -p "$d/curated"
for tool in bash sh jq cat sed awk grep env dirname; do
	tool_path="$(command -v "$tool" 2>/dev/null || true)"
	[ -n "$tool_path" ] && ln -sf "$tool_path" "$d/curated/$tool"
done
ARGV_LOG="$d/argv"
export ARGV_LOG
RUN_PATH="$d/bin:$d/curated"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" codex)
RUN_PATH=""
assert_eq "16k: a missing python3 exits 70, not 64" "$RUN_RC" 70
assert_eq "16k: no result is emitted" "$RUN_OUT" ""
assert_contains "16k: the missing interpreter is named" "$RUN_ERR" "python3 is required"
assert_absent "16k: no provider was ever launched" "$d/argv"
unset ARGV_LOG

# 16l — non-success outcomes follow the documented null rule, and an existing
# schema-v1 consumer that ignores the additive field is unaffected.
d="$(new_case)" # empty bin/ → provider not on PATH
# shellcheck disable=SC2046
run "$d" $(std_args "$d" codex)
assert_eq "16l: unavailable is still unavailable" "$(jqf "$RUN_RESULT" .outcome)" unavailable
assert_eq "16l: unavailable reports reviewFile null" "$(jqf "$RUN_RESULT" .reviewFile)" null
assert_eq "16l: unavailable reports proseFile null" "$(jqf "$RUN_RESULT" .proseFile)" null

d="$(new_case)"
cat >"$d/bin/codex" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = exec ] && [ "$2" = --help ]; then echo "options: --json"; exit 0; fi
last=""; while [ $# -gt 0 ]; do case "$1" in --output-last-message) last="$2"; shift 2;; *) shift;; esac; done
cat >/dev/null
printf 'I looked but will not commit to a verdict.\n' >"$last"
EOF
chmod +x "$d/bin/codex"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" codex)
assert_eq "16l: a verdict-less message still forfeits" "$(jqf "$RUN_RESULT" .outcome)" forfeited
assert_eq "16l: forfeited reports reviewFile null" "$(jqf "$RUN_RESULT" .reviewFile)" null
assert_eq "16l: schema is unchanged by the additive field" "$(jqf "$RUN_RESULT" .schema)" "powbox.peer-review-run/v1"
assert_eq "16l: artifactDir is still the final attempt dir" \
	"$(jqf "$RUN_RESULT" .artifactDir | xargs -I{} sh -c 'test -f {}/meta.json && echo yes')" yes
pf="$(jqf "$RUN_RESULT" .proseFile)"
assert_eq "16l: the verdict-less codex prose is kept at <artifactDir>/review.txt" "$pf" "$(jqf "$RUN_RESULT" .artifactDir)/review.txt"
assert_eq "16l: proseFile is 0600" "$(stat -c '%a' "$pf" 2>/dev/null || stat -f '%Lp' "$pf")" 600
printf 'I looked but will not commit to a verdict.' >"$d/expected"
assert_same_bytes "16l: proseFile holds the full codex prose" "$d/expected" "$pf"

# 16m — the fail-closed guarantee covers a verdict-less review too: a writer that
# fails exits 70 with no result, rather than a `forfeited` result whose
# proseFile points at prose that was never proven.
d="$(new_case)"
cat >"$d/bin/codex" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = exec ] && [ "$2" = --help ]; then echo "options: --json"; exit 0; fi
last=""; while [ $# -gt 0 ]; do case "$1" in --output-last-message) last="$2"; shift 2;; *) shift;; esac; done
cat >/dev/null
printf '1. a.sh:3 - a real finding\nOverall: needs a fix.\n' >"$last"
EOF
chmod +x "$d/bin/codex"
cat >"$d/bin/python3" <<'EOF'
#!/usr/bin/env bash
for a in "$@"; do
	if [ "$a" = "--prr-write-review" ]; then
		echo "injected writer failure" >&2
		exit 9
	fi
done
exec /usr/bin/python3 "$@"
EOF
chmod +x "$d/bin/python3"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" codex)
assert_eq "16m: a failed writer on verdict-less prose exits 70" "$RUN_RC" 70
assert_eq "16m: and emits no result JSON" "$RUN_OUT" ""
assert_contains "16m: the discarded review is announced" "$RUN_ERR" "could not be produced"

# ============================================================================
# (17) retry-route supervision — a deadline is transient and retried once, and
#      EVERY route into attempt two is suppressed when that attempt's own reap
#      could not confirm the tree
# ============================================================================

# retained_attempts <artifact-root> — the attempt numbers recorded by every
# RETAINED attempt dir under the invocation's session dir, sorted and joined.
# Attempt dirs carry mktemp-random names, so the recorded number in meta.json —
# not the directory name — is what identifies which attempt a dir belongs to.
retained_attempts() {
	find "$1" -type d -name 'peer-review-*' -exec jq -r '.attempt' {}/meta.json \; 2>/dev/null |
		sort -n | tr '\n' ' ' | sed 's/ $//'
}
# attempt_dir_count <artifact-root>
attempt_dir_count() {
	find "$1" -type d -name 'peer-review-*' | wc -l | tr -d ' '
}
# 17a: attempt one reaches the supervised deadline, attempt two passes. The
# first attempt leaves a TERM-IGNORING grandchild, so this also proves the
# deadline's reap completes its KILL escalation BEFORE attempt two starts — the
# second attempt reports what it observed, rather than the test inspecting only
# the final state. It classifies by /proc state for the same reason still_live
# does: a KILLed orphan is a zombie until an init collects it.
d="$(new_case)"
cat >"$d/bin/codex" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = exec ] && [ "$2" = --help ]; then echo "--json"; exit 0; fi
last=""; while [ $# -gt 0 ]; do case "$1" in --output-last-message) last="$2"; shift 2;; *) shift;; esac; done
cat >/dev/null
if [ ! -f "$MARK" ]; then
	: >"$MARK"
	bash -c 'trap "" TERM; echo $$ >"$STUBBORN_PID"; while :; do sleep 0.2; done' &
	wait   # hold the deadline open
fi
stub="$(cat "$STUBBORN_PID" 2>/dev/null || echo)"
st=""
[ -n "$stub" ] && st="$(sed 's/^.*) //' "/proc/$stub/stat" 2>/dev/null | awk '{print $1}')"
case "${st:-}" in "" | Z | X | x) echo gone >"$PRIOR_STATE" ;; *) echo alive >"$PRIOR_STATE" ;; esac
printf 'Reviewed it.\nVERDICT: PASS\n' >"$last"; exit 0
EOF
chmod +x "$d/bin/codex"
MARK="$d/mark" STUBBORN_PID="$d/stubborn.pid" PRIOR_STATE="$d/prior.state"
export MARK STUBBORN_PID PRIOR_STATE
# shellcheck disable=SC2046
run "$d" $(std_args "$d" codex 1)
assert_eq "17a: timeout then pass → passed" "$(jqf "$RUN_RESULT" .outcome)" passed
assert_eq "17a: verdict pass" "$(jqf "$RUN_RESULT" .verdict)" pass
assert_eq "17a: attempts 2" "$(jqf "$RUN_RESULT" .attempts)" 2
assert_eq "17a: retried true" "$(jqf "$RUN_RESULT" .retried)" true
assert_eq "17a: both attempt dirs retained" "$(retained_attempts "$d/artifacts")" "1 2"
assert_eq "17a: artifactDir is the FINAL attempt dir" \
	"$(jq -r '.attempt' "$(jqf "$RUN_RESULT" .artifactDir)/meta.json")" 2
# The timed-out tree — including a descendant only KILL can remove — was gone
# before attempt two ran a single line.
assert_eq "17a: the timed-out tree was reaped BEFORE attempt two started" "$(cat "$d/prior.state" 2>/dev/null)" gone
stub="$(cat "$STUBBORN_PID" 2>/dev/null || echo)"
checks=$((checks + 1))
if [ -z "$stub" ] || still_live "$stub"; then
	fails=$((fails + 1))
	printf 'FAIL [17a: stubborn descendant KILLed]: pid %s still alive (or unrecorded)\n' "${stub:-<none>}" >&2
	[ -n "$stub" ] && kill -9 "$stub" 2>/dev/null
fi
unset MARK STUBBORN_PID PRIOR_STATE

# 17b: the recovered verdict is normalized by the ORDINARY final-attempt path,
# not a timeout-specific one — the same fixture shape as 17a returns issues and
# gets the full issues treatment, reviewFile included.
d="$(new_case)"
cat >"$d/bin/codex" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = exec ] && [ "$2" = --help ]; then echo "--json"; exit 0; fi
last=""; while [ $# -gt 0 ]; do case "$1" in --output-last-message) last="$2"; shift 2;; *) shift;; esac; done
cat >/dev/null
if [ ! -f "$MARK" ]; then : >"$MARK"; sleep 60; fi
printf 'Found a problem.\nVERDICT: ISSUES\n' >"$last"; exit 0
EOF
chmod +x "$d/bin/codex"
MARK="$d/mark"
export MARK
# shellcheck disable=SC2046
run "$d" $(std_args "$d" codex 1)
assert_eq "17b: timeout then issues → issues" "$(jqf "$RUN_RESULT" .outcome)" issues
assert_eq "17b: verdict issues" "$(jqf "$RUN_RESULT" .verdict)" issues
assert_eq "17b: attempts 2" "$(jqf "$RUN_RESULT" .attempts)" 2
assert_eq "17b: retried true" "$(jqf "$RUN_RESULT" .retried)" true
# The recovered attempt went through the ordinary reviewFile write, so the
# normalization path is the shared one rather than a timeout-only branch.
review="$(jqf "$RUN_RESULT" .reviewFile)"
assert_file "17b: recovered issues still writes the review file" "$review"
assert_contains "17b: review file holds the final attempt prose" "$(cat "$review" 2>/dev/null)" "Found a problem."
unset MARK

# 17c: BOTH attempts exhaust the deadline. The outcome stays the most specific
# terminal class (`timeout`, never a generic `failed`), the reason states the
# exhausted cap without promising another try, elapsedSeconds totals both
# attempts, and each attempt's own process tree was reaped.
d="$(new_case)"
cat >"$d/bin/codex" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = exec ] && [ "$2" = --help ]; then echo "--json"; exit 0; fi
cat >/dev/null
sleep 60 &                       # a grandchild in the provider's own group
echo $! >>"$SLEEPER_PIDS"        # appended: one line per attempt
wait
EOF
chmod +x "$d/bin/codex"
SLEEPER_PIDS="$d/sleepers.pids"
export SLEEPER_PIDS
# shellcheck disable=SC2046
run "$d" $(std_args "$d" codex 1)
assert_eq "17c: two timeouts stay terminal timeout" "$(jqf "$RUN_RESULT" .outcome)" timeout
assert_eq "17c: verdict none" "$(jqf "$RUN_RESULT" .verdict)" none
assert_eq "17c: exitStatus null" "$(jqf "$RUN_RESULT" .exitStatus)" null
assert_eq "17c: attempts 2" "$(jqf "$RUN_RESULT" .attempts)" 2
assert_eq "17c: retried true" "$(jqf "$RUN_RESULT" .retried)" true
assert_contains "17c: reason states the exhausted cap" "$(jqf "$RUN_RESULT" .reason)" "two-attempt cap reached"
assert_not_contains "17c: reason promises no further retry" "$(jqf "$RUN_RESULT" .reason)" "; retrying"
assert_eq "17c: both attempt dirs retained" "$(retained_attempts "$d/artifacts")" "1 2"
assert_eq "17c: artifactDir is the FINAL attempt dir" \
	"$(jq -r '.attempt' "$(jqf "$RUN_RESULT" .artifactDir)/meta.json")" 2
# Two 1s deadlines, so a value that only reported the final attempt (~1s) fails.
elapsed="$(jqf "$RUN_RESULT" .elapsedSeconds)"
checks=$((checks + 1))
if ! awk -v e="$elapsed" 'BEGIN{exit !(e>=2.0)}'; then
	fails=$((fails + 1))
	printf 'FAIL [17c: elapsedSeconds totals both timed-out attempts]: got %s, want >= 2.0\n' "$elapsed" >&2
fi
# EVERY timed-out attempt reaped its own tree, not just the final one.
sleeper_count=0
while IFS= read -r sp; do
	[ -n "$sp" ] || continue
	sleeper_count=$((sleeper_count + 1))
	checks=$((checks + 1))
	if still_live "$sp"; then
		fails=$((fails + 1))
		printf 'FAIL [17c: attempt sleeper reaped]: pid %s still alive after the run\n' "$sp" >&2
		kill -9 "$sp" 2>/dev/null || true
	fi
done <"$SLEEPER_PIDS"
assert_eq "17c: both attempts really launched a provider tree" "$sleeper_count" 2
unset SLEEPER_PIDS

# 17d: a timed-out attempt whose OWN reap confirmation reports a survivor starts
# NO second attempt — attempt two must never run beside a provider process known
# to be live. PRR_TEST_REAP_FAIL is the helper's test-only, per-reap-site
# confirmation override: the genuine reap still runs and still kills the tree, so
# this forces the survivor branch without weakening any reaping assertion above.
d="$(new_case)"
cat >"$d/bin/codex" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = exec ] && [ "$2" = --help ]; then echo "--json"; exit 0; fi
cat >/dev/null
sleep 60
EOF
chmod +x "$d/bin/codex"
export PRR_TEST_REAP_FAIL=timeout
# shellcheck disable=SC2046
run "$d" $(std_args "$d" codex 1)
unset PRR_TEST_REAP_FAIL
assert_eq "17d: survivor keeps the run terminal timeout" "$(jqf "$RUN_RESULT" .outcome)" timeout
assert_eq "17d: verdict none" "$(jqf "$RUN_RESULT" .verdict)" none
assert_eq "17d: exitStatus null" "$(jqf "$RUN_RESULT" .exitStatus)" null
assert_eq "17d: no second attempt" "$(jqf "$RUN_RESULT" .attempts)" 1
assert_eq "17d: retried false" "$(jqf "$RUN_RESULT" .retried)" false
# The strongest form of "no second attempt": no second attempt DIRECTORY exists.
assert_eq "17d: no second attempt directory was created" "$(attempt_dir_count "$d/artifacts")" 1
assert_contains "17d: reason states the suppression" "$(jqf "$RUN_RESULT" .reason)" "the timeout retry was suppressed"
assert_contains "17d: reason keeps the survivor warning" "$(jqf "$RUN_RESULT" .reason)" "survived SIGKILL"
# The reason may not claim a clean reap and a survivor in one sentence.
assert_not_contains "17d: reason does not claim the group was reaped" "$(jqf "$RUN_RESULT" .reason)" "was reaped"
assert_contains "17d: stderr announces the suppression" "$RUN_ERR" "timeout retry suppressed"
assert_not_contains "17d: stderr never announces a retry that will not happen" "$RUN_ERR" "retrying once"

# 17e: the NON-TIMEOUT transient route obeys the same gate. A provider that
# exited on its own and whose post-exit sweep reports a survivor starts no retry,
# even though the attempt would otherwise have recovered on attempt two: the
# retry's fresh attempt directory isolates artifacts, not processes. The outcome
# stays the `failed` the attempt earned, and the optimistic "; retrying" reason
# run_attempt() left behind is replaced rather than shipped.
d="$(new_case)"
cat >"$d/bin/codex" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = exec ] && [ "$2" = --help ]; then echo "--json"; exit 0; fi
last=""; while [ $# -gt 0 ]; do case "$1" in --output-last-message) last="$2"; shift 2;; *) shift;; esac; done
cat >/dev/null
if [ ! -f "$MARK" ]; then : >"$MARK"; echo "error sending request: connection reset by peer" >&2; exit 1; fi
printf 'VERDICT: PASS\n' >"$last"; exit 0
EOF
chmod +x "$d/bin/codex"
MARK="$d/mark"
export MARK PRR_TEST_REAP_FAIL=exit
# shellcheck disable=SC2046
run "$d" $(std_args "$d" codex)
unset MARK PRR_TEST_REAP_FAIL
assert_eq "17e: a non-timeout transient survivor starts no retry" "$(jqf "$RUN_RESULT" .attempts)" 1
assert_eq "17e: retried false" "$(jqf "$RUN_RESULT" .retried)" false
assert_eq "17e: the attempt keeps the outcome it earned" "$(jqf "$RUN_RESULT" .outcome)" failed
assert_eq "17e: the real exit status is still reported" "$(jqf "$RUN_RESULT" .exitStatus)" 1
assert_eq "17e: no second attempt directory was created" "$(attempt_dir_count "$d/artifacts")" 1
assert_contains "17e: reason states the suppression" "$(jqf "$RUN_RESULT" .reason)" "the retry was suppressed"
assert_contains "17e: reason keeps the survivor warning" "$(jqf "$RUN_RESULT" .reason)" "survived SIGKILL"
assert_not_contains "17e: reason is not left optimistic" "$(jqf "$RUN_RESULT" .reason)" "; retrying"
assert_not_contains "17e: reason does not claim the tree was reaped" "$(jqf "$RUN_RESULT" .reason)" "was reaped"
assert_contains "17e: stderr announces the suppression" "$RUN_ERR" "transient retry suppressed"
assert_not_contains "17e: stderr never announces a retry that will not happen" "$RUN_ERR" "retrying once"

# 17f: NEGATIVE boundary — a CAPABILITY-PROBE survivor suppresses nothing. The
# probe's reap runs inside attempt one, before the provider is launched at all,
# so a gate reading the run-global REAP_WARN would suppress the retry over a
# stray `--help` descendant. The retry must proceed, while the terminal reason
# still carries the run-global warning.
d="$(new_case)"
cat >"$d/bin/codex" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = exec ] && [ "$2" = --help ]; then echo "--json"; exit 0; fi
last=""; while [ $# -gt 0 ]; do case "$1" in --output-last-message) last="$2"; shift 2;; *) shift;; esac; done
cat >/dev/null
if [ ! -f "$MARK" ]; then : >"$MARK"; sleep 60; fi
printf 'VERDICT: PASS\n' >"$last"; exit 0
EOF
chmod +x "$d/bin/codex"
MARK="$d/mark"
export MARK PRR_TEST_REAP_FAIL=probe
# shellcheck disable=SC2046
run "$d" $(std_args "$d" codex 1)
unset MARK PRR_TEST_REAP_FAIL
assert_eq "17f: a probe survivor does not suppress the timeout retry" "$(jqf "$RUN_RESULT" .attempts)" 2
assert_eq "17f: retried true" "$(jqf "$RUN_RESULT" .retried)" true
assert_eq "17f: the retry still recovers" "$(jqf "$RUN_RESULT" .outcome)" passed
assert_contains "17f: the run-global survivor warning is still reported" "$(jqf "$RUN_RESULT" .reason)" "survived SIGKILL"
assert_contains "17f: the probe survivor is announced on stderr" "$RUN_ERR" "survived KILL after the help probe"
assert_not_contains "17f: nothing was suppressed" "$(jqf "$RUN_RESULT" .reason)" "suppressed"

# 17g: the Claude auth fallback and the timeout retry share ONE budget. A
# login-unavailable first attempt spends attempt two on the env-credential
# fallback; when THAT attempt times out there is no third try, and the reason
# names the fallback attempt's timeout instead of an optimistic retry.
d="$(new_case)"
cat >"$d/bin/claude" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = --help ]; then echo "options: --model <model>  --effort <level>"; exit 0; fi
cat >/dev/null
if [ -z "${ANTHROPIC_API_KEY:-}" ]; then
	echo "Error: usage limit reached. Please try again later." >&2   # login mode → unavailable
	exit 1
fi
sleep 60   # key mode → the fallback attempt times out
EOF
chmod +x "$d/bin/claude"
mkdir -p "$d/claude-cfg"
printf '{"claudeAiOauth":{"accessToken":"expired"}}\n' >"$d/claude-cfg/.credentials.json"
export CLAUDE_CONFIG_DIR="$d/claude-cfg"
export ANTHROPIC_API_KEY="key-whose-attempt-times-out"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" claude 1)
unset CLAUDE_CONFIG_DIR ANTHROPIC_API_KEY
assert_eq "17g: fallback attempt timeout → terminal timeout" "$(jqf "$RUN_RESULT" .outcome)" timeout
assert_eq "17g: exitStatus null" "$(jqf "$RUN_RESULT" .exitStatus)" null
assert_eq "17g: capped at two attempts" "$(jqf "$RUN_RESULT" .attempts)" 2
assert_eq "17g: retried true" "$(jqf "$RUN_RESULT" .retried)" true
assert_eq "17g: never a third attempt directory" "$(attempt_dir_count "$d/artifacts")" 2
assert_contains "17g: reason names the fallback attempt's timeout" "$(jqf "$RUN_RESULT" .reason)" "env-credential fallback attempt"
assert_contains "17g: reason reflects the attempt cap" "$(jqf "$RUN_RESULT" .reason)" "attempt cap reached"
assert_not_contains "17g: reason not left optimistic" "$(jqf "$RUN_RESULT" .reason)" "; retrying"

# 17h: a first LOGIN-mode timeout takes the transient-timeout route and spends
# attempt two in login mode. Timeout is not an `unavailable` authentication
# result, so it must not also switch to the env-credential fallback — the key
# stays cleared on BOTH attempts even though one is available.
d="$(new_case)"
cat >"$d/bin/claude" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = --help ]; then echo "options: --model <model>  --effort <level>"; exit 0; fi
printf 'API_KEY=[%s]\n' "${ANTHROPIC_API_KEY-<unset>}" >>"$ENV_LOG"
cat >/dev/null
if [ ! -f "$MARK" ]; then : >"$MARK"; sleep 60; fi
jq -n '{type:"result",is_error:false,result:"ok.\nVERDICT: PASS"}'
EOF
chmod +x "$d/bin/claude"
mkdir -p "$d/claude-cfg"
printf '{"claudeAiOauth":{"accessToken":"works"}}\n' >"$d/claude-cfg/.credentials.json"
MARK="$d/mark" ENV_LOG="$d/envlog"
export MARK ENV_LOG
export CLAUDE_CONFIG_DIR="$d/claude-cfg"
export ANTHROPIC_API_KEY="key-that-must-not-be-used"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" claude 1)
unset MARK ENV_LOG CLAUDE_CONFIG_DIR ANTHROPIC_API_KEY
assert_eq "17h: login-mode timeout recovers on the retry" "$(jqf "$RUN_RESULT" .outcome)" passed
assert_eq "17h: two attempts" "$(jqf "$RUN_RESULT" .attempts)" 2
assert_eq "17h: retried true" "$(jqf "$RUN_RESULT" .retried)" true
# Both attempts ran in login mode: neither saw the key.
assert_eq "17h: the key stayed cleared on BOTH attempts" "$(grep -c 'API_KEY=\[<unset>\]' "$d/envlog")" 2
assert_not_contains "17h: the key was never used" "$(cat "$d/envlog")" "key-that-must-not-be-used"
assert_not_contains "17h: no env-credential fallback was announced" "$RUN_ERR" "env-credential fallback"

# 17i: the two attempts are DIFFERENT transient classes. Now that a deadline is
# transient, a non-timeout transient first attempt can be followed by a
# timed-out second one — a reset connection then a slow provider, an ordinary
# flaky run rather than a hand-crafted input. The terminal reason must report
# the exhausted cap without claiming a first-attempt timeout that never
# happened.
d="$(new_case)"
cat >"$d/bin/codex" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = exec ] && [ "$2" = --help ]; then echo "--json"; exit 0; fi
cat >/dev/null
if [ ! -f "$MARK" ]; then : >"$MARK"; echo "error sending request: connection reset by peer" >&2; exit 1; fi
sleep 60   # attempt two exhausts the deadline
EOF
chmod +x "$d/bin/codex"
MARK="$d/mark"
export MARK
# shellcheck disable=SC2046
run "$d" $(std_args "$d" codex 1)
unset MARK
assert_eq "17i: transient then timeout stays terminal timeout" "$(jqf "$RUN_RESULT" .outcome)" timeout
assert_eq "17i: exitStatus null" "$(jqf "$RUN_RESULT" .exitStatus)" null
assert_eq "17i: two attempts" "$(jqf "$RUN_RESULT" .attempts)" 2
assert_eq "17i: retried true" "$(jqf "$RUN_RESULT" .retried)" true
assert_contains "17i: reason states the exhausted cap" "$(jqf "$RUN_RESULT" .reason)" "two-attempt cap reached"
assert_contains "17i: reason names the final attempt's deadline" \
	"$(jqf "$RUN_RESULT" .reason)" "on the final attempt after a transient failure"
assert_not_contains "17i: reason claims no first-attempt timeout" "$(jqf "$RUN_RESULT" .reason)" "on both attempts"
assert_not_contains "17i: reason promises no further retry" "$(jqf "$RUN_RESULT" .reason)" "; retrying"

# 17j: the Claude login-to-env-credential fallback obeys the same gate, and it is
# the route that costs something real — the env credential might have
# authenticated, so suppressing it turns a recoverable run terminal. The result
# must therefore not read like the ordinary `unavailable` that both credentials
# produced: the reason has to say the fallback was never attempted. The fake
# provider logs every invocation, so "no second attempt" is proved from the
# provider side too, not only from the attempt count. It reports a USAGE LIMIT —
# the login itself is valid — which is why the wording assertions below also pin
# that the reason never brands the tried credential as a failed one.
d="$(new_case)"
cat >"$d/bin/claude" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = --help ]; then echo "options: --model <model>  --effort <level>"; exit 0; fi
printf 'INVOKED API_KEY=[%s]\n' "${ANTHROPIC_API_KEY-<unset>}" >>"$ENV_LOG"
cat >/dev/null
echo "Error: usage limit reached. Please try again later." >&2   # login mode → unavailable
exit 1
EOF
chmod +x "$d/bin/claude"
mkdir -p "$d/claude-cfg"
printf '{"claudeAiOauth":{"accessToken":"expired"}}\n' >"$d/claude-cfg/.credentials.json"
ENV_LOG="$d/envlog"
export ENV_LOG PRR_TEST_REAP_FAIL=exit
export CLAUDE_CONFIG_DIR="$d/claude-cfg"
export ANTHROPIC_API_KEY="key-the-fallback-never-gets-to-try"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" claude)
unset ENV_LOG PRR_TEST_REAP_FAIL CLAUDE_CONFIG_DIR ANTHROPIC_API_KEY
assert_eq "17j: the suppressed fallback keeps the outcome the attempt earned" "$(jqf "$RUN_RESULT" .outcome)" unavailable
assert_eq "17j: no fallback attempt" "$(jqf "$RUN_RESULT" .attempts)" 1
assert_eq "17j: retried false" "$(jqf "$RUN_RESULT" .retried)" false
assert_eq "17j: no second attempt directory was created" "$(attempt_dir_count "$d/artifacts")" 1
assert_eq "17j: the provider ran exactly once" "$(grep -c '^INVOKED' "$d/envlog")" 1
assert_not_contains "17j: the env credential was never handed to a provider" "$(cat "$d/envlog")" "key-the-fallback-never-gets-to-try"
assert_contains "17j: reason states the suppressed fallback" "$(jqf "$RUN_RESULT" .reason)" "the env-credential fallback was suppressed"
# The whole point of this route's wording: a caller must be able to tell "the
# fallback was never attempted" from "both credentials were tried and neither
# authenticated". Both halves are pinned — the untried credential, and the
# explicit denial of the both-credentials reading.
assert_contains "17j: reason says the env credential was never tried" "$(jqf "$RUN_RESULT" .reason)" "the env credential was never tried"
assert_contains "17j: reason denies a both-credentials verdict" "$(jqf "$RUN_RESULT" .reason)" "not both credentials"
# ...while staying accurate about the credential that WAS tried: this login is a
# valid session that hit a usage limit, so calling it a failed credential would
# mislabel the very case the fixture reproduces.
assert_not_contains "17j: reason does not brand the tried credential as failed" "$(jqf "$RUN_RESULT" .reason)" "failed credential"
assert_contains "17j: reason keeps the survivor warning" "$(jqf "$RUN_RESULT" .reason)" "survived SIGKILL"
assert_not_contains "17j: reason is not left optimistic" "$(jqf "$RUN_RESULT" .reason)" "; retrying"
assert_not_contains "17j: reason does not claim the tree was reaped" "$(jqf "$RUN_RESULT" .reason)" "was reaped"
assert_contains "17j: stderr announces the suppression" "$RUN_ERR" "env-credential fallback suppressed"
assert_not_contains "17j: stderr never announces a fallback that will not happen" \
	"$RUN_ERR" "retrying with the env-credential fallback"

# 17k: the probe-survivor boundary holds on the NEWLY gated transient route too —
# 17f pins it for the timeout route. A stray `--help` descendant is not the
# finished attempt's tree, so a transient failure whose OWN post-exit reap
# succeeded still retries and still recovers, while the terminal reason carries
# the run-global warning.
d="$(new_case)"
cat >"$d/bin/codex" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = exec ] && [ "$2" = --help ]; then echo "--json"; exit 0; fi
last=""; while [ $# -gt 0 ]; do case "$1" in --output-last-message) last="$2"; shift 2;; *) shift;; esac; done
cat >/dev/null
if [ ! -f "$MARK" ]; then : >"$MARK"; echo "error sending request: connection reset by peer" >&2; exit 1; fi
printf 'VERDICT: PASS\n' >"$last"; exit 0
EOF
chmod +x "$d/bin/codex"
MARK="$d/mark"
export MARK PRR_TEST_REAP_FAIL=probe
# shellcheck disable=SC2046
run "$d" $(std_args "$d" codex)
unset MARK PRR_TEST_REAP_FAIL
assert_eq "17k: a probe survivor does not suppress the transient retry" "$(jqf "$RUN_RESULT" .attempts)" 2
assert_eq "17k: retried true" "$(jqf "$RUN_RESULT" .retried)" true
assert_eq "17k: the retry still recovers" "$(jqf "$RUN_RESULT" .outcome)" passed
assert_contains "17k: the run-global survivor warning is still reported" "$(jqf "$RUN_RESULT" .reason)" "survived SIGKILL"
assert_not_contains "17k: nothing was suppressed" "$(jqf "$RUN_RESULT" .reason)" "suppressed"

# (18) muse — the optional third reviewer. A fake `muse` records its argv and
# the prompt file it was pointed at; its `exec --help` advertises the posture
# flags the adapter gates on.
#   18a  default model is the preferred one, the review posture flags are all
#        present, the prompt is read from the attempt's private copy, and plain
#        stdout becomes reviewFile; without a VERDICT line it becomes proseFile
#        instead (18a2)
#   18b  the preferred model refused for this account → ONE fallback attempt on
#        the floor model, which the result then reports
#   18c  an explicit --model is never second-guessed: a refusal fails, no retry
#   18d  the logged-out message is `unavailable`, not a failure, and not retried
#   18e  --effort max is accepted for muse
#   18f  --disable-write does not depend on the help probe: it is passed when
#        the probe does not advertise it, and a muse that rejects it fails
#        closed (no write-enabled review, no retry)
#   18g  a refused fallback is not retried again (two-attempt cap)
#   18h  an empty model catalog is unavailable, not a refused model: no
#        fallback attempt
#   18i  a configured proxy that does not answer is unavailable before Muse is
#        launched, with any credentials in its URL kept out of the reason
#   18j  a configured proxy that answers lets the review run; with no proxy
#        configured there is no probe at all
make_muse_fake() { # <case-dir> <body run after argv and the prompt are recorded>
	cat >"$1/bin/muse" <<MUSEFAKE
#!/usr/bin/env bash
if [ "\$1" = exec ] && [ "\$2" = --help ]; then
	printf '%s\n' "\${MUSE_HELP:-"--prompt-file --disable-write --approval-mode --no-foreign-personal-context --disable-web-tools --model --reasoning-effort"}"
	exit 0
fi
n=\$(cat "$1/calls" 2>/dev/null || echo 0); n=\$((n + 1)); echo "\$n" >"$1/calls"
printf '%s\n' "\$@" >"$1/argv.\$n"
model=""; pf=""
while [ \$# -gt 0 ]; do case "\$1" in --model) model="\$2"; shift 2;; --prompt-file) pf="\$2"; shift 2;; *) shift;; esac; done
cat "\$pf" >"$1/prompt-seen.\$n" 2>/dev/null
$2
MUSEFAKE
	chmod +x "$1/bin/muse"
}
# shellcheck disable=SC2016 # expanded by the fake, not here
MUSE_DENY='echo "run ended with Failed: model \`$model\` does not exist or you lack access [request_id=x]" >&2; exit 1'

d="$(new_case)"
make_muse_fake "$d" 'printf "Looks fine.\n\nVERDICT: PASS\n"; exit 0'
# shellcheck disable=SC2046
run "$d" $(std_args "$d" muse) --effort medium
assert_eq "18a: muse passed" "$(jqf "$RUN_RESULT" .outcome)" passed
assert_eq "18a: one attempt" "$(jqf "$RUN_RESULT" .attempts)" 1
assert_eq "18a: the preferred model is the default" "$(jqf "$RUN_RESULT" .model)" muse-wonder-full-1.0
assert_eq "18a: effort reported" "$(jqf "$RUN_RESULT" .effort)" medium
assert_eq "18a: buffered, like claude" "$(jqf "$RUN_RESULT" .liveProgress)" false
muse_argv=" $(tr '\n' ' ' <"$d/argv.1")"
assert_contains "18a: headless exec" "$muse_argv" " exec --prompt-file "
assert_contains "18a: write tools withheld" "$muse_argv" " --disable-write "
assert_contains "18a: approval never (nobody to ask)" "$muse_argv" " --approval-mode never "
assert_contains "18a: personal rules kept out" "$muse_argv" " --no-foreign-personal-context "
assert_contains "18a: web tools off" "$muse_argv" " --disable-web-tools "
assert_contains "18a: model on argv" "$muse_argv" " --model muse-wonder-full-1.0 "
assert_contains "18a: effort on argv" "$muse_argv" " --reasoning-effort medium "
assert_not_contains "18a: the workspace is never trusted" "$muse_argv" "--trust-workspace"
assert_not_contains "18a: never yolo" "$muse_argv" "--yolo"
assert_not_contains "18a: contributor mode is left to the user's own setting" "$muse_argv" "--contributor-mode"
assert_eq "18a: the prompt file is the attempt's private copy" "$(grep -A1 -x -- '--prompt-file' "$d/argv.1" | tail -1)" "$(jqf "$RUN_RESULT" .artifactDir)/prompt.txt"
assert_eq "18a: the literal prompt reached the provider" "$(cat "$d/prompt-seen.1")" "$(cat "$d/prompt.txt")"
assert_eq "18a: reviewFile carries plain stdout" "$(cat "$(jqf "$RUN_RESULT" .reviewFile)")" "$(printf 'Looks fine.\n\nVERDICT: PASS')"

# 18a2 — a muse review with no VERDICT line forfeits but keeps its stdout prose,
# through the same proseFile the other two providers use.
d="$(new_case)"
make_muse_fake "$d" 'printf "1. a.py:2 - minor - x\nConclusion: fine once fixed.\n"; exit 0'
# shellcheck disable=SC2046
run "$d" $(std_args "$d" muse)
assert_eq "18a2: muse without a verdict forfeits" "$(jqf "$RUN_RESULT" .outcome)" forfeited
assert_eq "18a2: verdict none" "$(jqf "$RUN_RESULT" .verdict)" none
assert_eq "18a2: reviewFile null" "$(jqf "$RUN_RESULT" .reviewFile)" null
assert_eq "18a2: proseFile carries plain stdout" "$(cat "$(jqf "$RUN_RESULT" .proseFile)")" "$(printf '1. a.py:2 - minor - x\nConclusion: fine once fixed.')"

d="$(new_case)"
make_muse_fake "$d" 'if [ "$model" = muse-wonder-full-1.0 ]; then '"$MUSE_DENY"'; fi; printf "VERDICT: ISSUES\n- a.py:1 - minor - x\n"; exit 0'
# shellcheck disable=SC2046
run "$d" $(std_args "$d" muse)
assert_eq "18b: the floor model's review is the outcome" "$(jqf "$RUN_RESULT" .outcome)" issues
assert_eq "18b: two attempts" "$(jqf "$RUN_RESULT" .attempts)" 2
assert_eq "18b: retried" "$(jqf "$RUN_RESULT" .retried)" true
assert_eq "18b: the result reports the model that actually reviewed" "$(jqf "$RUN_RESULT" .model)" muse-wonder-1.0
assert_contains "18b: the second attempt asked for the floor model" " $(tr '\n' ' ' <"$d/argv.2")" " --model muse-wonder-1.0 "
assert_contains "18b: the fallback is announced" "$RUN_ERR" "retrying with muse-wonder-1.0"

d="$(new_case)"
make_muse_fake "$d" "$MUSE_DENY"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" muse) --model muse-wonder-full-1.0
assert_eq "18c: an explicit model that is refused fails" "$(jqf "$RUN_RESULT" .outcome)" failed
assert_eq "18c: and is not retried on another model" "$(jqf "$RUN_RESULT" .attempts)" 1
assert_contains "18c: the reason names the refused model" "$(jqf "$RUN_RESULT" .reason)" "refused model 'muse-wonder-full-1.0'"

d="$(new_case)"
# shellcheck disable=SC2016 # literal backticks in the provider's own message
make_muse_fake "$d" 'echo "missing meta credentials: run \`muse login\` or set META_API_KEY, or save credentials at /x/auth.json" >&2; exit 1'
# shellcheck disable=SC2046
run "$d" $(std_args "$d" muse)
assert_eq "18d: logged out is unavailable" "$(jqf "$RUN_RESULT" .outcome)" unavailable
assert_eq "18d: not retried" "$(jqf "$RUN_RESULT" .attempts)" 1
assert_eq "18d: no review file" "$(jqf "$RUN_RESULT" .reviewFile)" null

d="$(new_case)"
make_muse_fake "$d" 'printf "VERDICT: PASS\n"; exit 0'
# shellcheck disable=SC2046
run "$d" $(std_args "$d" muse) --effort max
assert_eq "18e: effort max accepted for muse" "$(jqf "$RUN_RESULT" .effort)" max

d="$(new_case)"
make_muse_fake "$d" 'printf "VERDICT: PASS\n"; exit 0'
export MUSE_HELP="--prompt-file --model --reasoning-effort"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" muse)
unset MUSE_HELP
muse_argv=" $(tr '\n' ' ' <"$d/argv.1")"
assert_eq "18f: an unadvertised isolation flag only degrades" "$(jqf "$RUN_RESULT" .outcome)" passed
assert_contains "18f: the write restraint is passed without the probe's say-so" "$muse_argv" " --disable-write "
assert_not_contains "18f: an unadvertised isolation flag is not passed" "$muse_argv" "--no-foreign-personal-context"

# A probe that printed nothing at all (it failed, or timed out) is the case the
# gate must not open on: the restraint still reaches the provider.
d="$(new_case)"
make_muse_fake "$d" 'printf "VERDICT: PASS\n"; exit 0'
export MUSE_HELP=" "
# shellcheck disable=SC2046
run "$d" $(std_args "$d" muse)
unset MUSE_HELP
assert_contains "18f: an empty help probe still gets --disable-write" " $(tr '\n' ' ' <"$d/argv.1")" " --disable-write "

# A muse that has dropped the flag rejects it: the review fails closed rather
# than running with its write tools, and a usage error is not retried.
d="$(new_case)"
# shellcheck disable=SC2016 # expanded by the fake, not here
make_muse_fake "$d" 'if grep -qx -- "--disable-write" "'"$d"'/argv.$n"; then echo "error: unexpected argument --disable-write found" >&2; exit 2; fi; printf "VERDICT: PASS\n"; exit 0'
# shellcheck disable=SC2046
run "$d" $(std_args "$d" muse)
assert_eq "18f: a muse rejecting --disable-write fails closed" "$(jqf "$RUN_RESULT" .outcome)" failed
assert_eq "18f: never a pass from a write-enabled run" "$(jqf "$RUN_RESULT" .verdict)" none
assert_eq "18f: the usage failure is not retried" "$(jqf "$RUN_RESULT" .attempts)" 1

d="$(new_case)"
make_muse_fake "$d" "$MUSE_DENY"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" muse)
assert_eq "18g: refused on both models fails" "$(jqf "$RUN_RESULT" .outcome)" failed
assert_eq "18g: the cap is two attempts" "$(jqf "$RUN_RESULT" .attempts)" 2
assert_eq "18g: exactly two provider launches" "$(cat "$d/calls")" 2

d="$(new_case)"
# shellcheck disable=SC2016 # expanded by the fake, not here
make_muse_fake "$d" 'echo "muse: model catalog has no visible models; continuing with model \`$model\`" >&2; '"$MUSE_DENY"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" muse)
assert_eq "18h: an empty model catalog is unavailable" "$(jqf "$RUN_RESULT" .outcome)" unavailable
assert_eq "18h: the floor model is not tried" "$(jqf "$RUN_RESULT" .attempts)" 1
assert_eq "18h: exactly one provider launch" "$(cat "$d/calls")" 1
assert_contains "18h: the reason names the empty catalog" "$(jqf "$RUN_RESULT" .reason)" "model catalog is empty"

# muse_proxy_case <case-dir> <proxy URL> — writes the Muse settings file the
# helper reads (under the per-case XDG_CONFIG_HOME that run() sets).
muse_proxy_case() {
	mkdir -p "$1/xdg/muse"
	printf '{"schema_version": 1, "endpoint_transport": {"proxy": "%s"}}\n' "$2" >"$1/xdg/muse/settings.json"
}
# make_curl_fake <case-dir> <exit code> — a fake `curl` that records its argv and
# exits with the given code. On success it first sleeps a second, so a case can
# see the probe counted in elapsedSeconds. On failure it echoes its -x value
# back, as curl's proxy-syntax errors do, beside curl's timeout message.
make_curl_fake() {
	cat >"$1/bin/curl" <<CURLFAKE
#!/usr/bin/env bash
printf '%s\n' "\$@" >"$1/curl-argv"
if [ "$2" = 0 ]; then sleep 1; exit 0; fi
px=""; while [ \$# -gt 0 ]; do [ "\$1" = -x ] && px="\$2"; shift; done
echo "curl: (28) Failed to connect to 192.0.2.1 port 8888 after 5002 ms: Timeout was reached (proxy '\$px')" >&2
exit $2
CURLFAKE
	chmod +x "$1/bin/curl"
}
# curl_arg_after <case-dir> <flag> — the probe argument that followed <flag>.
curl_arg_after() { grep -A1 -x -- "$2" "$1/curl-argv" | sed -n 2p; }

d="$(new_case)"
make_muse_fake "$d" 'printf "VERDICT: PASS\n"; exit 0'
make_curl_fake "$d" 28
muse_proxy_case "$d" "http://user:s3cret@192.0.2.1:8888"
# A --timeout above the cap, so the --max-time assertion below pins min(t, 10)
# rather than a pass-through of std_args' own 10.
# shellcheck disable=SC2046
run "$d" $(std_args "$d" muse 20)
assert_eq "18i: an unreachable proxy is unavailable" "$(jqf "$RUN_RESULT" .outcome)" unavailable
assert_eq "18i: not retried" "$(jqf "$RUN_RESULT" .attempts)" 1
assert_eq "18i: muse is never launched" "$([ -e "$d/calls" ] && echo launched || echo none)" none
assert_contains "18i: the probe goes through the configured proxy" " $(tr '\n' ' ' <"$d/curl-argv")" " -x http://user:s3cret@192.0.2.1:8888 "
assert_contains "18i: the reason names the proxy" "$(jqf "$RUN_RESULT" .reason)" "http://192.0.2.1:8888"
assert_contains "18i: the reason carries curl's message" "$(jqf "$RUN_RESULT" .reason)" "Timeout was reached"
assert_not_contains "18i: the proxy password stays out of the result" "$RUN_OUT" "s3cret"
assert_contains "18i: curl's echo of the proxy is kept, redacted" "$(jqf "$RUN_RESULT" .reason)" "(proxy 'http://192.0.2.1:8888')"
assert_eq "18i: -q comes first, so no ~/.curlrc applies" "$(head -1 "$d/curl-argv")" "-q"
assert_eq "18i: NO_PROXY cannot route the probe around the proxy" "$(grep -cx -- --noproxy "$d/curl-argv"):$(curl_arg_after "$d" --noproxy)" "1:"
assert_eq "18i: the probe is capped at 10s" "$(curl_arg_after "$d" --max-time)" 10
assert_eq "18i: the probe asks Muse's API" "$(tail -1 "$d/curl-argv")" "https://api.meta.ai/muse-code/config"
assert_eq "18i: no fail-on-error flag, so a 401 still counts as an answer" "$(grep -cxE -- '-f|--fail|--fail-with-body' "$d/curl-argv")" 0

d="$(new_case)"
make_muse_fake "$d" 'printf "VERDICT: PASS\n"; exit 0'
make_curl_fake "$d" 0
muse_proxy_case "$d" "http://192.0.2.1:8888"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" muse)
assert_eq "18j: a reachable proxy lets the review run" "$(jqf "$RUN_RESULT" .outcome)" passed
assert_eq "18j: the proxy was probed" "$([ -e "$d/curl-argv" ] && echo probed || echo none)" probed
assert_eq "18j: the probe's second is counted in elapsedSeconds" "$(jqf "$RUN_RESULT" '.elapsedSeconds >= 1')" true

d="$(new_case)"
make_muse_fake "$d" 'printf "VERDICT: PASS\n"; exit 0'
make_curl_fake "$d" 28
# shellcheck disable=SC2046
run "$d" $(std_args "$d" muse)
assert_eq "18j: with no proxy configured the review runs" "$(jqf "$RUN_RESULT" .outcome)" passed
assert_eq "18j: and nothing is probed" "$([ -e "$d/curl-argv" ] && echo probed || echo none)" none

# --- (19) --attempts: the attempt budget is the caller's ----------------------
# The default budget of two is what every case above runs under, unchanged. These
# cover the other values:
#   19a  --attempts 1 never retries a timeout
#   19b  --attempts 1 never retries a transient failure
#   19c  --attempts 3 retries twice and recovers on the third
#   19d  --attempts 3 exhausted by timeouts names its own cap
#   19e  --attempts 3 exhausted by transient failures ends failed
#   19f  --attempts 1 still takes the Muse model fallback
#   19g  ...and the attempt after that fallback is the last
#   19h  at --attempts 3 a fallback leaves one transient retry
#   19i  ...and a reason that claims a timeout only of the attempts that had one
#   19j  --attempts 1 still takes the Claude env-credential fallback
#   19k  the reap gate stops a larger budget just as it stops the default
#   19l  an invalid --attempts is a usage error that creates nothing
# COUNTING_CODEX runs $BODY once per launch after counting it in $CALLS.
make_counting_codex() { # <case-dir> <body; $n is this launch's number, $last the result file>
	cat >"$1/bin/codex" <<CODEXFAKE
#!/usr/bin/env bash
if [ "\$1" = exec ] && [ "\$2" = --help ]; then echo "--json"; exit 0; fi
last=""; while [ \$# -gt 0 ]; do case "\$1" in --output-last-message) last="\$2"; shift 2;; *) shift;; esac; done
cat >/dev/null
n=\$(cat "$1/calls" 2>/dev/null || echo 0); n=\$((n + 1)); echo "\$n" >"$1/calls"
$2
CODEXFAKE
	chmod +x "$1/bin/codex"
}
RESET='echo "error sending request: connection reset by peer" >&2; exit 1'

d="$(new_case)"
make_counting_codex "$d" 'sleep 60'
# shellcheck disable=SC2046
run "$d" $(std_args "$d" codex 1) --attempts 1
assert_eq "19a: a lone timeout is terminal" "$(jqf "$RUN_RESULT" .outcome)" timeout
assert_eq "19a: one attempt" "$(jqf "$RUN_RESULT" .attempts)" 1
assert_eq "19a: retried false" "$(jqf "$RUN_RESULT" .retried)" false
assert_eq "19a: the provider was launched once" "$(cat "$d/calls")" 1
assert_eq "19a: one attempt directory" "$(attempt_dir_count "$d/artifacts")" 1
assert_contains "19a: reason says why nothing was retried" "$(jqf "$RUN_RESULT" .reason)" "not retried (--attempts 1)"
assert_not_contains "19a: reason claims no cap of attempts it never had" "$(jqf "$RUN_RESULT" .reason)" "attempt cap"
assert_not_contains "19a: stderr announces no retry" "$RUN_ERR" "retrying"

d="$(new_case)"
make_counting_codex "$d" "$RESET"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" codex) --attempts 1
assert_eq "19b: a lone transient failure is failed" "$(jqf "$RUN_RESULT" .outcome)" failed
assert_eq "19b: one attempt" "$(jqf "$RUN_RESULT" .attempts)" 1
assert_eq "19b: the provider was launched once" "$(cat "$d/calls")" 1
assert_contains "19b: reason says why nothing was retried" "$(jqf "$RUN_RESULT" .reason)" "not retried (--attempts 1)"
assert_not_contains "19b: reason promises no retry" "$(jqf "$RUN_RESULT" .reason)" "; retrying"
assert_not_contains "19b: stderr announces no retry" "$RUN_ERR" "retrying"

d="$(new_case)"
# shellcheck disable=SC2016 # expanded by the fake, not here
make_counting_codex "$d" 'if [ "$n" -lt 3 ]; then '"$RESET"'; fi; printf "VERDICT: PASS\n" >"$last"; exit 0'
# shellcheck disable=SC2046
run "$d" $(std_args "$d" codex) --attempts 3
assert_eq "19c: the third attempt's review is the outcome" "$(jqf "$RUN_RESULT" .outcome)" passed
assert_eq "19c: three attempts" "$(jqf "$RUN_RESULT" .attempts)" 3
assert_eq "19c: retried true" "$(jqf "$RUN_RESULT" .retried)" true
assert_eq "19c: every attempt kept its own directory" "$(retained_attempts "$d/artifacts")" "1 2 3"
assert_contains "19c: the second attempt is announced against the budget" "$RUN_ERR" "retrying (attempt 2 of 3)"
assert_contains "19c: the third attempt is announced against the budget" "$RUN_ERR" "retrying (attempt 3 of 3)"
assert_not_contains "19c: nothing says the retry is the only one" "$RUN_ERR" "retrying once"

d="$(new_case)"
make_counting_codex "$d" 'sleep 60'
# shellcheck disable=SC2046
run "$d" $(std_args "$d" codex 1) --attempts 3
assert_eq "19d: three timeouts stay terminal timeout" "$(jqf "$RUN_RESULT" .outcome)" timeout
assert_eq "19d: three attempts" "$(jqf "$RUN_RESULT" .attempts)" 3
assert_eq "19d: the provider was launched three times" "$(cat "$d/calls")" 3
assert_contains "19d: reason counts the timeouts it had" "$(jqf "$RUN_RESULT" .reason)" "on all 3 attempts"
assert_contains "19d: reason names its own cap" "$(jqf "$RUN_RESULT" .reason)" "3-attempt cap reached"
assert_eq "19d: elapsedSeconds totals all three deadlines" "$(jqf "$RUN_RESULT" '.elapsedSeconds >= 3')" true

d="$(new_case)"
make_counting_codex "$d" "$RESET"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" codex) --attempts 3
assert_eq "19e: three transient failures end failed" "$(jqf "$RUN_RESULT" .outcome)" failed
assert_eq "19e: three attempts" "$(jqf "$RUN_RESULT" .attempts)" 3
assert_contains "19e: reason counts the attempts" "$(jqf "$RUN_RESULT" .reason)" "provider failed on 3 attempts (retry exhausted)"

d="$(new_case)"
# shellcheck disable=SC2016 # expanded by the fake, not here
make_muse_fake "$d" 'if [ "$model" = muse-wonder-full-1.0 ]; then '"$MUSE_DENY"'; fi; printf "VERDICT: ISSUES\n- a.py:1 - minor - x\n"; exit 0'
# shellcheck disable=SC2046
run "$d" $(std_args "$d" muse) --attempts 1
assert_eq "19f: the floor model still reviews at --attempts 1" "$(jqf "$RUN_RESULT" .outcome)" issues
assert_eq "19f: the refused launch and the fallback" "$(jqf "$RUN_RESULT" .attempts)" 2
assert_eq "19f: the result reports the model that reviewed" "$(jqf "$RUN_RESULT" .model)" muse-wonder-1.0

d="$(new_case)"
# shellcheck disable=SC2016 # expanded by the fake, not here
make_muse_fake "$d" 'if [ "$model" = muse-wonder-full-1.0 ]; then '"$MUSE_DENY"'; fi; sleep 60'
# shellcheck disable=SC2046
run "$d" $(std_args "$d" muse 1) --attempts 1
assert_eq "19g: a fallback that times out is terminal" "$(jqf "$RUN_RESULT" .outcome)" timeout
assert_eq "19g: nothing follows the fallback attempt" "$(cat "$d/calls")" 2
assert_contains "19g: reason names the fallback attempt as the last" "$(jqf "$RUN_RESULT" .reason)" "on the model-fallback attempt; attempt cap reached"

d="$(new_case)"
# shellcheck disable=SC2016 # expanded by the fake, not here
make_muse_fake "$d" 'if [ "$model" = muse-wonder-full-1.0 ]; then '"$MUSE_DENY"'; fi; if [ "$n" -lt 3 ]; then '"$RESET"'; fi; printf "VERDICT: PASS\n"; exit 0'
# shellcheck disable=SC2046
run "$d" $(std_args "$d" muse) --attempts 3
assert_eq "19h: the retry after the fallback recovers" "$(jqf "$RUN_RESULT" .outcome)" passed
assert_eq "19h: refused, failed, passed" "$(jqf "$RUN_RESULT" .attempts)" 3
assert_contains "19h: the retry stays on the floor model" " $(tr '\n' ' ' <"$d/argv.3")" " --model muse-wonder-1.0 "

d="$(new_case)"
# shellcheck disable=SC2016 # expanded by the fake, not here
make_muse_fake "$d" 'if [ "$model" = muse-wonder-full-1.0 ]; then '"$MUSE_DENY"'; fi; sleep 60'
# shellcheck disable=SC2046
run "$d" $(std_args "$d" muse 1) --attempts 3
assert_eq "19i: refused then two timeouts is terminal timeout" "$(jqf "$RUN_RESULT" .outcome)" timeout
assert_eq "19i: three attempts" "$(jqf "$RUN_RESULT" .attempts)" 3
assert_contains "19i: reason names the cap" "$(jqf "$RUN_RESULT" .reason)" "on the final attempt; retry exhausted, 3-attempt cap reached"
assert_not_contains "19i: reason claims no timeout of the refused attempt" "$(jqf "$RUN_RESULT" .reason)" "all 3 attempts"
assert_not_contains "19i: reason calls the refusal no transient failure" "$(jqf "$RUN_RESULT" .reason)" "after a transient failure"

d="$(new_case)"
make_claude_env_fake "$d"
mkdir -p "$d/claude-cfg"
printf '{"claudeAiOauth":{"accessToken":"expired"}}\n' >"$d/claude-cfg/.credentials.json"
ARGV_LOG="$d/argv" STDIN_LOG="$d/stdin" ENV_LOG="$d/envlog"
export ARGV_LOG STDIN_LOG ENV_LOG MODE=login_fails
export CLAUDE_CONFIG_DIR="$d/claude-cfg"
export ANTHROPIC_API_KEY="fallback-key-authenticates"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" claude) --attempts 1
unset ANTHROPIC_API_KEY CLAUDE_CONFIG_DIR MODE ARGV_LOG STDIN_LOG ENV_LOG
assert_eq "19j: the env credential still reviews at --attempts 1" "$(jqf "$RUN_RESULT" .outcome)" passed
assert_eq "19j: the refused login and the fallback" "$(jqf "$RUN_RESULT" .attempts)" 2

d="$(new_case)"
make_counting_codex "$d" 'sleep 60'
export PRR_TEST_REAP_FAIL=timeout
# shellcheck disable=SC2046
run "$d" $(std_args "$d" codex 1) --attempts 3
unset PRR_TEST_REAP_FAIL
assert_eq "19k: an unconfirmed reap ends a three-attempt run at one" "$(jqf "$RUN_RESULT" .attempts)" 1
assert_eq "19k: the provider was launched once" "$(cat "$d/calls")" 1
assert_contains "19k: reason states the suppression" "$(jqf "$RUN_RESULT" .reason)" "the timeout retry was suppressed"

for bad in 0 6 -1 1.5 two ""; do
	d="$(new_case)"
	make_counting_codex "$d" 'exit 0'
	# shellcheck disable=SC2046
	run "$d" $(std_args "$d" codex) --attempts "$bad"
	assert_eq "19l: --attempts '$bad' is a usage error" "$RUN_RC" 64
	assert_contains "19l: --attempts '$bad' is named in the message" "$RUN_ERR" "--attempts must be a whole number from 1 to 5"
	assert_eq "19l: --attempts '$bad' creates nothing under the artifact root" "$(find "$d/artifacts" -mindepth 1 | wc -l | tr -d ' ')" 0
	assert_absent "19l: --attempts '$bad' launches no provider" "$d/calls"
done

# --- (20) verdict restate request and the empty-reply retry --------------------
#   20a  a verdict-less claude review → ONE restate request → a recovered issues
#        verdict; the review stays the attempt of record, the reply is restateFile
#   20b  codex recovers a pass the same way; the restate runs under
#        min(--timeout, 120s) and on the same strength as the review
#   20c  NEVER a pass by inference: a reply with approving prose but no VERDICT
#        line recovers nothing, and `VERDICT: NONE` recovers nothing
#   20d  a restate attempt that times out or fails is never retried, even with
#        budget left, and the review's forfeit stands
#   20e  no restate beyond the budget: not at --attempts 1, not after a retry
#        spent the last attempt
#   20f  the reap gate suppresses the restate request like every other route
#   20g  muse restates through its prompt file
#   20h  codex streamed a work event (item.*), then an empty final message →
#        retried; the retry's review is the outcome
#   20i  ...exhausted, it stays forfeited (never failed); at --attempts 1 it is
#        not retried; and the reap gate suppresses it
#   20j  an empty reply WITHOUT a streamed work event is not retried (codex
#        with nothing streamed, codex with only its launch-time
#        thread.started/turn.started lines, and buffered claude)
#   20k  the routes compose: an empty-reply retry, then a verdict-less review,
#        then a restate, inside a three-attempt budget
# make_restate_claude: the claude fake answers the review prompt with $REVIEW_BODY
# and the restate request (recognized by its marker line) with $RESTATE_BODY,
# keeping each launch's stdin and argv by launch number.
make_restate_claude() { # <case-dir> <review body> <restate body>
	cat >"$1/bin/claude" <<CLAUDEFAKE
#!/usr/bin/env bash
if [ "\$1" = --help ]; then echo "options: --model <model>  --effort <level>"; exit 0; fi
n=\$(cat "$1/calls" 2>/dev/null || echo 0); n=\$((n + 1)); echo "\$n" >"$1/calls"
printf '%s\n' "\$@" >"$1/argv.\$n"
cat >"$1/stdin.\$n"
if grep -qx 'BEGIN REVIEW' "$1/stdin.\$n"; then body=$(printf '%q' "$3"); else body=$(printf '%q' "$2"); fi
jq -n --arg r "\$body" '{type:"result",is_error:false,result:\$r}'
CLAUDEFAKE
	chmod +x "$1/bin/claude"
}
# make_stdin_codex: make_counting_codex, but keeping each launch's stdin and argv.
make_stdin_codex() { # <case-dir> <body; $n is this launch's number, $last the result file>
	cat >"$1/bin/codex" <<CODEXFAKE
#!/usr/bin/env bash
if [ "\$1" = exec ] && [ "\$2" = --help ]; then echo "--json"; exit 0; fi
n=\$(cat "$1/calls" 2>/dev/null || echo 0); n=\$((n + 1)); echo "\$n" >"$1/calls"
printf '%s\n' "\$@" >"$1/argv.\$n"
last=""; while [ \$# -gt 0 ]; do case "\$1" in --output-last-message) last="\$2"; shift 2;; *) shift;; esac; done
cat >"$1/stdin.\$n"
$2
CODEXFAKE
	chmod +x "$1/bin/codex"
}
# The attempt directory that is NOT the given one (two-attempt cases only).
other_attempt_dir() { # <artifact-root> <known attempt dir>
	find "$1" -type d -name 'peer-review-*' ! -path "$2" -print -quit
}
REVIEW_NO_VERDICT="$(printf '1. a.py:3 - major - the loop never terminates\nThat one needs fixing before merge.')"

d="$(new_case)"
make_restate_claude "$d" "$REVIEW_NO_VERDICT" "VERDICT: ISSUES"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" claude)
assert_eq "20a: helper exit 0" "$RUN_RC" 0
assert_eq "20a: the restated verdict is the outcome" "$(jqf "$RUN_RESULT" .outcome)" issues
assert_eq "20a: verdict issues" "$(jqf "$RUN_RESULT" .verdict)" issues
assert_eq "20a: verdictRestated true" "$(jqf "$RUN_RESULT" .verdictRestated)" true
assert_eq "20a: the review plus the restate request" "$(jqf "$RUN_RESULT" .attempts)" 2
assert_eq "20a: the provider was launched twice" "$(cat "$d/calls")" 2
assert_eq "20a: retried true (a further launch, as for a fallback)" "$(jqf "$RUN_RESULT" .retried)" true
assert_eq "20a: exitStatus is the review's" "$(jqf "$RUN_RESULT" .exitStatus)" 0
ad="$(jqf "$RUN_RESULT" .artifactDir)"
assert_eq "20a: reviewFile is the REVIEW's review.txt" "$(jqf "$RUN_RESULT" .reviewFile)" "$ad/review.txt"
assert_eq "20a: proseFile equals reviewFile" "$(jqf "$RUN_RESULT" .proseFile)" "$ad/review.txt"
printf '%s' "$REVIEW_NO_VERDICT" >"$d/expected"
assert_same_bytes "20a: the review of record is the original prose" "$d/expected" "$ad/review.txt"
assert_eq "20a: artifactDir is the review attempt" "$(jq -r .purpose "$ad/meta.json")" review
rd="$(other_attempt_dir "$d/artifacts" "$ad")"
assert_eq "20a: restateFile is the reply in the restate attempt's own dir" "$(jqf "$RUN_RESULT" .restateFile)" "$rd/review.txt"
assert_eq "20a: restateFile holds the reply" "$(cat "$rd/review.txt")" "VERDICT: ISSUES"
assert_eq "20a: the restate attempt is recorded as one" "$(jq -r .purpose "$rd/meta.json")" restate
assert_eq "20a: the restate ran under min(--timeout, 120s)" "$(jq -r .timeoutSeconds "$rd/meta.json")" 10
# The request is literal: the original prompt is NOT resent; the review text is.
assert_not_contains "20a: the restate request does not resend the review prompt" "$(cat "$d/stdin.2")" "Please review the diff"
assert_contains "20a: the restate request carries the review text" "$(cat "$d/stdin.2")" "$REVIEW_NO_VERDICT"
assert_contains "20a: the restate request asks for the verdict line" "$(cat "$d/stdin.2")" "Reply with exactly one line"
assert_contains "20a: the restate request offers no-verdict as an answer" "$(cat "$d/stdin.2")" "VERDICT: NONE"
assert_eq "20a: the restate request's private copy is what was sent" "$(cat "$rd/prompt.txt")" "$(cat "$d/stdin.2")"
assert_eq "20a: the review prompt reached the review attempt unchanged" "$(cat "$d/stdin.1")" "$(cat "$d/prompt.txt")"
assert_eq "20a: the restate runs with the review's exact argv" "$(cat "$d/argv.2")" "$(cat "$d/argv.1")"
assert_contains "20a: reason says the verdict was restated" "$(jqf "$RUN_RESULT" .reason)" "asked once to restate its verdict, it replied with an explicit issues verdict"
assert_contains "20a: reason says nothing was inferred" "$(jqf "$RUN_RESULT" .reason)" "no verdict was inferred"
assert_contains "20a: stderr announces the restate request" "$RUN_ERR" "asking the peer once to restate its verdict"

d="$(new_case)"
# shellcheck disable=SC2016 # expanded by the fake, not here
make_stdin_codex "$d" 'if [ "$n" = 1 ]; then printf "Reviewed a.py; nothing to change.\n" >"$last"; else printf "VERDICT: PASS\n" >"$last"; fi; exit 0'
# shellcheck disable=SC2046
run "$d" $(std_args "$d" codex 200) --model gpt-x --effort medium
assert_eq "20b: codex recovers a pass" "$(jqf "$RUN_RESULT" .outcome)" passed
assert_eq "20b: verdict pass" "$(jqf "$RUN_RESULT" .verdict)" pass
assert_eq "20b: verdictRestated true" "$(jqf "$RUN_RESULT" .verdictRestated)" true
ad="$(jqf "$RUN_RESULT" .artifactDir)"
rd="$(other_attempt_dir "$d/artifacts" "$ad")"
assert_eq "20b: the review keeps its own deadline" "$(jq -r .timeoutSeconds "$ad/meta.json")" 200
assert_eq "20b: the restate is capped at 120s" "$(jq -r .timeoutSeconds "$rd/meta.json")" 120
assert_eq "20b: reviewFile holds the review, not the reply" "$(cat "$(jqf "$RUN_RESULT" .reviewFile)")" "Reviewed a.py; nothing to change."
assert_contains "20b: the restate keeps the model" " $(tr '\n' ' ' <"$d/argv.2")" " -m gpt-x "
assert_contains "20b: the restate keeps the effort" " $(tr '\n' ' ' <"$d/argv.2")" "model_reasoning_effort=medium"
assert_contains "20b: the restate keeps the read-only sandbox" " $(tr '\n' ' ' <"$d/argv.2")" " --sandbox read-only "

for reply in "Approved overall; this looks good to me." "VERDICT: NONE" "PASS"; do
	d="$(new_case)"
	make_restate_claude "$d" "$REVIEW_NO_VERDICT" "$reply"
	# shellcheck disable=SC2046
	run "$d" $(std_args "$d" claude)
	assert_eq "20c: reply '$reply' recovers nothing" "$(jqf "$RUN_RESULT" .outcome)" forfeited
	assert_eq "20c: reply '$reply' leaves verdict none" "$(jqf "$RUN_RESULT" .verdict)" none
	assert_eq "20c: reply '$reply' verdictRestated false" "$(jqf "$RUN_RESULT" .verdictRestated)" false
	assert_eq "20c: reply '$reply' leaves reviewFile null" "$(jqf "$RUN_RESULT" .reviewFile)" null
	ad="$(jqf "$RUN_RESULT" .artifactDir)"
	assert_eq "20c: reply '$reply' keeps the review in proseFile" "$(jqf "$RUN_RESULT" .proseFile)" "$ad/review.txt"
	assert_eq "20c: reply '$reply' is kept in restateFile" "$(cat "$(jqf "$RUN_RESULT" .restateFile)")" "$reply"
	assert_eq "20c: reply '$reply' after one restate request" "$(jqf "$RUN_RESULT" .attempts)" 2
	assert_contains "20c: reply '$reply' reason keeps the review's" "$(jqf "$RUN_RESULT" .reason)" "kept in proseFile"
	assert_contains "20c: reply '$reply' reason says why" "$(jqf "$RUN_RESULT" .reason)" "its reply carried no recognizable VERDICT token either"
done

# A peer that only echoes the restate request back recovers nothing either: the
# request names its VERDICT tokens mid-sentence, so the echo carries no verdict.
d="$(new_case)"
# shellcheck disable=SC2016 # expanded by the fake, not here
make_stdin_codex "$d" 'if [ "$n" = 1 ]; then printf "Looked at it.\n" >"$last"; else cat "'"$d"'/stdin.$n" >"$last"; fi; exit 0'
# shellcheck disable=SC2046
run "$d" $(std_args "$d" codex)
assert_eq "20c: an echoed restate request recovers nothing" "$(jqf "$RUN_RESULT" .outcome)" forfeited
assert_eq "20c: an echoed restate request leaves verdict none" "$(jqf "$RUN_RESULT" .verdict)" none
assert_contains "20c: the echo is what restateFile holds" "$(cat "$(jqf "$RUN_RESULT" .restateFile)")" "BEGIN REVIEW"

d="$(new_case)"
# shellcheck disable=SC2016 # expanded by the fake, not here
make_counting_codex "$d" 'if [ "$n" = 1 ]; then printf "Looked at it.\n" >"$last"; exit 0; fi; sleep 60'
# shellcheck disable=SC2046
run "$d" $(std_args "$d" codex 2) --attempts 3
assert_eq "20d: a timed-out restate leaves the forfeit" "$(jqf "$RUN_RESULT" .outcome)" forfeited
assert_eq "20d: and is never retried" "$(jqf "$RUN_RESULT" .attempts)" 2
assert_eq "20d: the provider was launched twice" "$(cat "$d/calls")" 2
assert_eq "20d: exitStatus is the review's, not the killed restate's" "$(jqf "$RUN_RESULT" .exitStatus)" 0
assert_eq "20d: no reply, so no restateFile" "$(jqf "$RUN_RESULT" .restateFile)" null
assert_eq "20d: the review is still in proseFile" "$(cat "$(jqf "$RUN_RESULT" .proseFile)")" "Looked at it."
assert_contains "20d: reason says the restate timed out" "$(jqf "$RUN_RESULT" .reason)" "the restate attempt ended timeout: provider exceeded the 2s timeout"
assert_not_contains "20d: stderr announces no retry" "$RUN_ERR" "retrying"

d="$(new_case)"
# shellcheck disable=SC2016 # expanded by the fake, not here
make_counting_codex "$d" 'if [ "$n" = 1 ]; then printf "Looked at it.\n" >"$last"; exit 0; fi; '"$RESET"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" codex) --attempts 3
assert_eq "20d: a transiently failed restate leaves the forfeit" "$(jqf "$RUN_RESULT" .outcome)" forfeited
assert_eq "20d: and is never retried" "$(cat "$d/calls")" 2
assert_contains "20d: reason says the restate failed" "$(jqf "$RUN_RESULT" .reason)" "the restate attempt ended failed: provider hit a transient failure (exit 1)"
assert_not_contains "20d: reason is not left optimistic" "$(jqf "$RUN_RESULT" .reason)" "; retrying"

d="$(new_case)"
# shellcheck disable=SC2016 # expanded by the fake, not here
make_counting_codex "$d" 'printf "Looked at it.\n" >"$last"; exit 0'
# shellcheck disable=SC2046
run "$d" $(std_args "$d" codex) --attempts 1
assert_eq "20e: --attempts 1 makes no restate request" "$(cat "$d/calls")" 1
assert_eq "20e: one attempt" "$(jqf "$RUN_RESULT" .attempts)" 1
assert_eq "20e: still forfeited" "$(jqf "$RUN_RESULT" .outcome)" forfeited
assert_eq "20e: verdictRestated false" "$(jqf "$RUN_RESULT" .verdictRestated)" false
assert_eq "20e: restateFile null" "$(jqf "$RUN_RESULT" .restateFile)" null
assert_contains "20e: reason says no attempt was left" "$(jqf "$RUN_RESULT" .reason)" "no attempt was left in the 1-attempt cap to ask the peer to restate its verdict"

d="$(new_case)"
# shellcheck disable=SC2016 # expanded by the fake, not here
make_counting_codex "$d" 'if [ "$n" = 1 ]; then '"$RESET"'; fi; printf "Looked at it.\n" >"$last"; exit 0'
# shellcheck disable=SC2046
run "$d" $(std_args "$d" codex)
assert_eq "20e: a retry that spent the budget leaves no restate" "$(cat "$d/calls")" 2
assert_eq "20e: still forfeited after the retry" "$(jqf "$RUN_RESULT" .outcome)" forfeited
assert_contains "20e: reason names the default cap" "$(jqf "$RUN_RESULT" .reason)" "no attempt was left in the two-attempt cap"

d="$(new_case)"
# shellcheck disable=SC2016 # expanded by the fake, not here
make_counting_codex "$d" 'printf "Looked at it.\n" >"$last"; exit 0'
export PRR_TEST_REAP_FAIL=exit
# shellcheck disable=SC2046
run "$d" $(std_args "$d" codex)
unset PRR_TEST_REAP_FAIL
assert_eq "20f: an unconfirmed reap makes no restate request" "$(cat "$d/calls")" 1
assert_eq "20f: no second attempt directory was created" "$(attempt_dir_count "$d/artifacts")" 1
assert_eq "20f: the review keeps its forfeit" "$(jqf "$RUN_RESULT" .outcome)" forfeited
assert_eq "20f: and its prose" "$(cat "$(jqf "$RUN_RESULT" .proseFile)")" "Looked at it."
assert_contains "20f: reason states the suppression" "$(jqf "$RUN_RESULT" .reason)" "the request to restate its verdict was suppressed"
assert_contains "20f: stderr announces the suppression" "$RUN_ERR" "verdict restate request suppressed"
assert_not_contains "20f: stderr never announces the request" "$RUN_ERR" "asking the peer once"

d="$(new_case)"
# shellcheck disable=SC2016 # expanded by the fake, not here
make_muse_fake "$d" 'if grep -qx "BEGIN REVIEW" "$pf"; then printf "VERDICT: PASS\n"; else printf "1. a.py:2 - nit - rename x\n"; fi; exit 0'
# shellcheck disable=SC2046
run "$d" $(std_args "$d" muse)
assert_eq "20g: muse recovers a pass" "$(jqf "$RUN_RESULT" .outcome)" passed
assert_eq "20g: verdictRestated true" "$(jqf "$RUN_RESULT" .verdictRestated)" true
assert_contains "20g: the restate request reached muse's prompt file" "$(cat "$d/prompt-seen.2")" "1. a.py:2 - nit - rename x"
assert_contains "20g: on the same model as the review" " $(tr '\n' ' ' <"$d/argv.2")" " --model muse-wonder-full-1.0 "

# The empty-reply retry. STARTED is what Codex --json writes on launch, before
# the model does anything; PROGRESS adds one work event (an item.* line).
STARTED='printf "{\"type\":\"thread.started\",\"thread_id\":\"t1\"}\n{\"type\":\"turn.started\"}\n"'
PROGRESS="$STARTED"'; printf "{\"type\":\"item.completed\",\"item\":{\"id\":\"item_0\",\"type\":\"reasoning\",\"text\":\"reading\"}}\n"'
d="$(new_case)"
# shellcheck disable=SC2016 # expanded by the fake, not here
make_counting_codex "$d" "$PROGRESS"'; if [ "$n" = 1 ]; then : >"$last"; else printf "VERDICT: ISSUES\n" >"$last"; fi; exit 0'
# shellcheck disable=SC2046
run "$d" $(std_args "$d" codex)
assert_eq "20h: the retry's review is the outcome" "$(jqf "$RUN_RESULT" .outcome)" issues
assert_eq "20h: two attempts" "$(jqf "$RUN_RESULT" .attempts)" 2
assert_eq "20h: retried" "$(jqf "$RUN_RESULT" .retried)" true
assert_eq "20h: liveProgress true" "$(jqf "$RUN_RESULT" .liveProgress)" true
assert_eq "20h: verdictRestated false (an ordinary verdict)" "$(jqf "$RUN_RESULT" .verdictRestated)" false
assert_contains "20h: stderr announces the retry" "$RUN_ERR" "empty final message after streamed progress; retrying once"

d="$(new_case)"
# shellcheck disable=SC2016 # expanded by the fake, not here
make_counting_codex "$d" "$PROGRESS"'; : >"$last"; exit 0'
# shellcheck disable=SC2046
run "$d" $(std_args "$d" codex)
assert_eq "20i: two empty replies stay forfeited" "$(jqf "$RUN_RESULT" .outcome)" forfeited
assert_eq "20i: two attempts" "$(jqf "$RUN_RESULT" .attempts)" 2
assert_eq "20i: no prose" "$(jqf "$RUN_RESULT" .proseFile)" null
assert_eq "20i: exitStatus 0" "$(jqf "$RUN_RESULT" .exitStatus)" 0
assert_eq "20i: reason names the exhaustion" "$(jqf "$RUN_RESULT" .reason)" "provider streamed progress, then exited 0 with an empty final message on the final attempt; retry exhausted, two-attempt cap reached"

d="$(new_case)"
# shellcheck disable=SC2016 # expanded by the fake, not here
make_counting_codex "$d" "$PROGRESS"'; : >"$last"; exit 0'
# shellcheck disable=SC2046
run "$d" $(std_args "$d" codex) --attempts 1
assert_eq "20i: --attempts 1 does not retry an empty reply" "$(cat "$d/calls")" 1
assert_eq "20i: forfeited" "$(jqf "$RUN_RESULT" .outcome)" forfeited
assert_contains "20i: reason says so" "$(jqf "$RUN_RESULT" .reason)" "empty final message; not retried (--attempts 1)"

d="$(new_case)"
# shellcheck disable=SC2016 # expanded by the fake, not here
make_counting_codex "$d" "$PROGRESS"'; : >"$last"; exit 0'
export PRR_TEST_REAP_FAIL=exit
# shellcheck disable=SC2046
run "$d" $(std_args "$d" codex)
unset PRR_TEST_REAP_FAIL
assert_eq "20i: an unconfirmed reap stops the empty-reply retry" "$(cat "$d/calls")" 1
assert_eq "20i: forfeited at one attempt" "$(jqf "$RUN_RESULT" .attempts)" 1
assert_contains "20i: reason states the suppression" "$(jqf "$RUN_RESULT" .reason)" "the retry was suppressed because reaping could not confirm"
assert_contains "20i: stderr announces the suppression" "$RUN_ERR" "empty-reply retry suppressed"

d="$(new_case)"
# shellcheck disable=SC2016 # expanded by the fake, not here
make_counting_codex "$d" ': >"$last"; exit 0'
# shellcheck disable=SC2046
run "$d" $(std_args "$d" codex)
assert_eq "20j: an empty reply with nothing streamed is not retried" "$(cat "$d/calls")" 1
assert_eq "20j: forfeited" "$(jqf "$RUN_RESULT" .outcome)" forfeited
assert_eq "20j: reason unchanged" "$(jqf "$RUN_RESULT" .reason)" "provider exited 0 with an empty final message"

d="$(new_case)"
# shellcheck disable=SC2016 # expanded by the fake, not here
make_counting_codex "$d" "$STARTED"'; printf "{\"type\":\"turn.completed\"}\n"; : >"$last"; exit 0'
# shellcheck disable=SC2046
run "$d" $(std_args "$d" codex)
assert_eq "20j: launch-time thread/turn events alone are not progress" "$(cat "$d/calls")" 1
assert_eq "20j: launch-time events only: forfeited" "$(jqf "$RUN_RESULT" .outcome)" forfeited
assert_eq "20j: launch-time events only: reason unchanged" "$(jqf "$RUN_RESULT" .reason)" "provider exited 0 with an empty final message"
assert_contains "20j: the launch-time events were still forwarded" "$RUN_ERR" 'turn.started'

d="$(new_case)"
make_restate_claude "$d" "" ""
# shellcheck disable=SC2046
run "$d" $(std_args "$d" claude)
assert_eq "20j: buffered claude's empty reply is not retried" "$(cat "$d/calls")" 1
assert_eq "20j: buffered claude forfeits" "$(jqf "$RUN_RESULT" .outcome)" forfeited

d="$(new_case)"
# shellcheck disable=SC2016 # expanded by the fake, not here
make_counting_codex "$d" "$PROGRESS"'; case "$n" in 1) : >"$last" ;; 2) printf "Looked at it.\n" >"$last" ;; *) printf "VERDICT: PASS\n" >"$last" ;; esac; exit 0'
# shellcheck disable=SC2046
run "$d" $(std_args "$d" codex) --attempts 3
assert_eq "20k: empty reply, verdict-less review, restate → passed" "$(jqf "$RUN_RESULT" .outcome)" passed
assert_eq "20k: three attempts" "$(jqf "$RUN_RESULT" .attempts)" 3
assert_eq "20k: verdictRestated true" "$(jqf "$RUN_RESULT" .verdictRestated)" true
assert_eq "20k: the review of record is attempt two's" "$(cat "$(jqf "$RUN_RESULT" .reviewFile)")" "Looked at it."

# (21) agy — the optional Antigravity reviewer. A fake `agy` answers `--help`
# and `login --status`, and for a review records its argv NUL-separated (the
# prompt is an argument and may hold newlines), a copy of the settings file it
# was given, the update switch from its environment, and what was on its stdin.
#   21a  a signed-in review passes; the prompt is ONE argument attached to
#        --print and nothing is on stdin, the settings file is this attempt's
#        own and restrains the run without leaning on the user's saved
#        settings, no model is named, and the envelope's `response` is the
#        review
#   21b  signed out → unavailable before agy is launched, and not retried
#   21c  a GEMINI_API_KEY in the environment does not skip the sign-in
#        preflight: `agy login --status` speaks for that route too
#   21d  an envelope whose status is not SUCCESS is never a verdict
#   21e  a prompt above the argv cap fails before anything is launched
#   21f  an explicit --model is passed and reported
#   21g  the settings file and --no-server do not depend on the help probe;
#        the optional flags do, and effort is reported null when it could not
#        be applied
#   21h  agy's own sign-in wording on a failed run is unavailable, not failed
#   21i  an issues verdict is reported as issues
#   21j  that sign-in wording is matched for agy alone: on a failed muse run it
#        stays `failed`
#   21k  the sign-in probe can neither hang nor leak, like the help probe in
#        (13): a child of `login --status` that inherits its stdout delays
#        nothing and is reaped by the helper, on a signed-in answer
#   21l  and on a signed-out one, whose reason is still read
#   21m  a `login --status` that never answers is cut off inside the probe's
#        budget, which a --timeout below the probe's 15-second cap shortens,
#        and is unavailable
#   21n  a run agy ended because a command needed an approval (exit 0, SUCCESS,
#        an empty response and `denied_actions`, as 1.6.1 really answers) is
#        forfeited with a reason that names the refused action
#   21o  an empty response with no refused action keeps the plain reason
#   21p  an exhausted weekly quota, in 1.6.1's own words and exit status, is
#        unavailable and not retried
unset GEMINI_API_KEY AGY_ADC_AUTH
make_agy_fake() { # <case-dir> <body run after the call is recorded>
	cat >"$1/bin/agy" <<AGYFAKE
#!/usr/bin/env bash
if [ "\$1" = --help ]; then
	printf '%s\n' "\${AGY_HELP:-"--print --output-format --settings --no-server --disable-slash-commands --model --effort --dangerously-skip-permissions"}"
	exit 0
fi
if [ "\$1" = login ] && [ "\$2" = --status ]; then
	echo x >>"$1/status-calls"
	if [ -n "\${AGY_STATUS_STRAY:-}" ]; then sleep 60 & echo \$! >"\$AGY_STATUS_STRAY"; fi
	if [ -e "$1/status-hangs" ]; then sleep 60; fi
	if [ -e "$1/signed-out" ]; then echo "W0101 a log line that is not the reason"; echo "Error: not signed in; run 'agy login' to sign in"; exit 1; fi
	exit 0
fi
n=\$(cat "$1/calls" 2>/dev/null || echo 0); n=\$((n + 1)); echo "\$n" >"$1/calls"
printf '%s\0' "\$@" >"$1/argv0.\$n"
printf '%s' "\${AGY_CLI_DISABLE_AUTO_UPDATE:-unset}" >"$1/update-env.\$n"
cat >"$1/stdin-seen.\$n"
prev=""; for a in "\$@"; do [ "\$prev" = --settings ] && cp "\$a" "$1/settings-seen.\$n"; prev="\$a"; done
envelope() { jq -cn --arg s "\$1" --arg r "\$2" '{conversation_id: "c1", status: \$s, response: \$r, num_turns: 1}'; }
$2
AGYFAKE
	chmod +x "$1/bin/agy"
}
# agy_args <case-dir> <n> — the recorded argv of call n, one argument per line
# with any newline inside an argument shown as a space.
agy_args() { tr '\n\0' ' \n' <"$1/argv0.$2"; }
# shellcheck disable=SC2016 # expanded by the fake, not here
AGY_PASS='envelope SUCCESS "$(printf "Looks fine.\n\nVERDICT: PASS\n")"; exit 0'

d="$(new_case)"
make_agy_fake "$d" "$AGY_PASS"
# shellcheck disable=SC2016 # literal prompt text: it must reach agy unexpanded
printf -- '--force is not a flag here.\nSecond line with $(touch %s/pwned) and `backticks`.\nEnd with a VERDICT line.\n' "$d" >"$d/prompt.txt"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" agy) --effort medium
assert_eq "21a: agy passed" "$(jqf "$RUN_RESULT" .outcome)" passed
assert_eq "21a: provider agy" "$(jqf "$RUN_RESULT" .provider)" agy
assert_eq "21a: one attempt" "$(jqf "$RUN_RESULT" .attempts)" 1
assert_eq "21a: no model is named, so none is reported" "$(jqf "$RUN_RESULT" .model)" null
assert_eq "21a: effort reported" "$(jqf "$RUN_RESULT" .effort)" medium
assert_eq "21a: buffered" "$(jqf "$RUN_RESULT" .liveProgress)" false
assert_eq "21a: the envelope's response is the review" "$(cat "$(jqf "$RUN_RESULT" .reviewFile)")" "$(printf 'Looks fine.\n\nVERDICT: PASS')"
assert_eq "21a: the sign-in was asked for once" "$(wc -l <"$d/status-calls" | tr -d ' ')" 1
assert_eq "21a: the prompt is the first argument, attached to --print, byte for byte" "$(head -z -n 1 "$d/argv0.1" | tr -d '\0')" "--print=$(cat "$d/prompt.txt")"
assert_absent "21a: nothing in the prompt was run by a shell" "$d/pwned"
assert_eq "21a: stdin is empty, not the prompt" "$(wc -c <"$d/stdin-seen.1" | tr -d ' ')" 0
assert_eq "21a: stdin is a regular file, not /dev/null" "$(find "$d/artifacts" -name agy-stdin -type f | wc -l | tr -d ' ')" 1
agy_argv="$(agy_args "$d" 1)"
assert_contains "21a: json envelope asked for" "$agy_argv" "--output-format
json"
assert_contains "21a: no shared background server" "$agy_argv" "--no-server"
assert_contains "21a: slash commands off" "$agy_argv" "--disable-slash-commands"
assert_contains "21a: effort on argv" "$agy_argv" "--effort
medium"
assert_not_contains "21a: no model on argv" "$agy_argv" "--model"
assert_contains "21a: approvals are off, so none can end the run" "$agy_argv" "--dangerously-skip-permissions"
assert_eq "21a: self-update is off for the run" "$(cat "$d/update-env.1")" true
assert_eq "21a: the settings file is valid JSON" "$(jq -e . "$d/settings-seen.1" >/dev/null 2>&1 && echo ok)" ok
assert_eq "21a: the settings file sits in this run's artifact tree" "$(tr '\0' '\n' <"$d/argv0.1" | grep -A1 -x -- --settings | tail -1 | grep -c "^$d/artifacts/")" 1
assert_eq "21a: file writes are denied" "$(jq -r '.permissions.deny | index("write_file(*)") != null' "$d/settings-seen.1")" true
assert_eq "21a: MCP tools and URLs are denied" "$(jq -r '[.permissions.deny[] | select(. == "mcp(*)" or . == "read_url(*)" or . == "execute_url(*)")] | length' "$d/settings-seen.1")" 3
assert_eq "21a: every shell command is allowed, so none needs the approval that ends a run" "$(jq -c '.permissions.allow' "$d/settings-seen.1")" '["command(*)"]'
assert_eq "21a: no shell command is denied, since a deny rule outranks the allow" "$(jq -r '[.permissions.deny[] | select(startswith("command(") or startswith("unsandboxed("))] | length' "$d/settings-seen.1")" 0
assert_eq "21a: the terminal sandbox is pinned off, not inherited" "$(jq -r '.enableTerminalSandbox' "$d/settings-seen.1")" false
assert_eq "21a: the asking mode is pinned" "$(jq -r '.agentMode' "$d/settings-seen.1")" ""
assert_eq "21a: the tool permission is pinned, not inherited" "$(jq -r '.toolPermission' "$d/settings-seen.1")" request-review
assert_eq "21a: non-workspace access is pinned off" "$(jq -r '.allowNonWorkspaceAccess' "$d/settings-seen.1")" false

d="$(new_case)"
make_agy_fake "$d" "$AGY_PASS"
: >"$d/signed-out"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" agy)
assert_eq "21b: signed out is unavailable" "$(jqf "$RUN_RESULT" .outcome)" unavailable
assert_eq "21b: not retried" "$(jqf "$RUN_RESULT" .attempts)" 1
assert_eq "21b: agy is never launched for the review" "$([ -e "$d/calls" ] && echo launched || echo none)" none
assert_contains "21b: the reason carries agy's own message" "$(jqf "$RUN_RESULT" .reason)" "not signed in; run 'agy login'"
assert_not_contains "21b: the reason is agy's Error line, not a log line before it" "$(jqf "$RUN_RESULT" .reason)" "a log line"

d="$(new_case)"
make_agy_fake "$d" "$AGY_PASS"
: >"$d/signed-out"
export GEMINI_API_KEY=test-key
# shellcheck disable=SC2046
run "$d" $(std_args "$d" agy)
unset GEMINI_API_KEY
assert_eq "21c: an API key in the environment does not stand in for the sign-in check" "$(jqf "$RUN_RESULT" .outcome)" unavailable
assert_eq "21c: agy is asked, once" "$(wc -l <"$d/status-calls" | tr -d ' ')" 1
assert_eq "21c: agy is never launched for the review" "$([ -e "$d/calls" ] && echo launched || echo none)" none

d="$(new_case)"
# shellcheck disable=SC2016 # expanded by the fake, not here
make_agy_fake "$d" 'envelope ERROR "$(printf "VERDICT: PASS\n")"; exit 0'
# shellcheck disable=SC2046
run "$d" $(std_args "$d" agy)
assert_eq "21d: an ERROR envelope is never a pass" "$(jqf "$RUN_RESULT" .outcome)" forfeited
assert_eq "21d: no verdict is read from it" "$(jqf "$RUN_RESULT" .verdict)" none

d="$(new_case)"
make_agy_fake "$d" "$AGY_PASS"
head -c 120001 /dev/zero | tr '\0' 'x' >"$d/prompt.txt"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" agy)
assert_eq "21e: an oversized prompt fails" "$(jqf "$RUN_RESULT" .outcome)" failed
assert_eq "21e: not retried" "$(jqf "$RUN_RESULT" .attempts)" 1
assert_eq "21e: agy is never launched" "$([ -e "$d/calls" ] && echo launched || echo none)" none
assert_contains "21e: the reason gives the size" "$(jqf "$RUN_RESULT" .reason)" "120001 bytes"

d="$(new_case)"
make_agy_fake "$d" "$AGY_PASS"
# shellcheck disable=SC2046
run "$d" $(std_args "$d" agy) --model gemini-4-neon-medium
assert_eq "21f: the named model is reported" "$(jqf "$RUN_RESULT" .model)" gemini-4-neon-medium
assert_contains "21f: the named model is on argv" "$(agy_args "$d" 1)" "--model
gemini-4-neon-medium"

d="$(new_case)"
make_agy_fake "$d" "$AGY_PASS"
export AGY_HELP=" "
# shellcheck disable=SC2046
run "$d" $(std_args "$d" agy)
unset AGY_HELP
agy_argv="$(agy_args "$d" 1)"
assert_eq "21g: a silent help probe still reviews" "$(jqf "$RUN_RESULT" .outcome)" passed
assert_contains "21g: the settings file is passed without the probe's say-so" "$agy_argv" "--settings"
assert_contains "21g: nor is --no-server left to the probe" "$agy_argv" "--no-server"
assert_not_contains "21g: an unadvertised flag is not passed" "$agy_argv" "--disable-slash-commands"
assert_not_contains "21g: nor an unadvertised effort" "$agy_argv" "--effort"
assert_not_contains "21g: nor an unadvertised approval bypass" "$agy_argv" "--dangerously-skip-permissions"
assert_eq "21g: the settings file still allows every shell command" "$(jq -c '.permissions.allow' "$d/settings-seen.1")" '["command(*)"]'
assert_eq "21g: effort is reported as not applied" "$(jqf "$RUN_RESULT" .effort)" null

d="$(new_case)"
make_agy_fake "$d" 'echo "Authentication required. Please visit the URL to log in:" >&2; echo "error: authentication failed or timed out" >&2; exit 1'
# shellcheck disable=SC2046
run "$d" $(std_args "$d" agy)
assert_eq "21h: a lapsed sign-in is unavailable" "$(jqf "$RUN_RESULT" .outcome)" unavailable
assert_eq "21h: not retried" "$(jqf "$RUN_RESULT" .attempts)" 1

d="$(new_case)"
# shellcheck disable=SC2016 # expanded by the fake, not here
make_agy_fake "$d" 'envelope SUCCESS "$(printf "VERDICT: ISSUES\n- a.py:1 - minor - x\n")"; exit 0'
# shellcheck disable=SC2046
run "$d" $(std_args "$d" agy)
assert_eq "21i: issues" "$(jqf "$RUN_RESULT" .outcome)" issues

d="$(new_case)"
make_muse_fake "$d" 'echo "error: authentication failed or timed out" >&2; exit 1'
# shellcheck disable=SC2046
run "$d" $(std_args "$d" muse)
assert_eq "21j: muse is untouched by the agy sign-in wording rule" "$(jqf "$RUN_RESULT" .outcome)" failed

# assert_stray_reaped <label> <pid-file> — the helper itself must have killed
# the stray before it returned; the test only observes, and cleans up on failure.
assert_stray_reaped() {
	local stray
	stray="$(cat "$2" 2>/dev/null || echo)"
	checks=$((checks + 1))
	if [ -z "$stray" ] || still_live "$stray"; then
		fails=$((fails + 1))
		printf 'FAIL [%s]: pid %s still alive (or unrecorded) after the run\n' "$1" "${stray:-<none>}" >&2
		[ -n "$stray" ] && kill -9 "$stray" 2>/dev/null
	fi
}
# assert_prompt <label> <seconds taken> [<limit>] — the run ended inside
# <limit> seconds (default 30: it did not wait out the stray's or the hung
# command's 60).
assert_prompt() {
	checks=$((checks + 1))
	if [ "$2" -ge "${3:-30}" ]; then
		fails=$((fails + 1))
		printf 'FAIL [%s]: run took %ss\n' "$1" "$2" >&2
	fi
}

d="$(new_case)"
make_agy_fake "$d" "$AGY_PASS"
export AGY_STATUS_STRAY="$d/status-stray.pid"
t0=$(date +%s)
# shellcheck disable=SC2046
run "$d" $(std_args "$d" agy)
t1=$(date +%s)
assert_eq "21k: a signed-in run still passes with a stray sign-in probe child" "$(jqf "$RUN_RESULT" .outcome)" passed
assert_prompt "21k: the sign-in capture must not hang on the stray child" "$((t1 - t0))"
assert_stray_reaped "21k: helper reaps the sign-in probe stray" "$AGY_STATUS_STRAY"

d="$(new_case)"
make_agy_fake "$d" "$AGY_PASS"
: >"$d/signed-out"
export AGY_STATUS_STRAY="$d/status-stray.pid"
t0=$(date +%s)
# shellcheck disable=SC2046
run "$d" $(std_args "$d" agy)
t1=$(date +%s)
assert_eq "21l: signed out with a stray is still unavailable" "$(jqf "$RUN_RESULT" .outcome)" unavailable
assert_contains "21l: the reason is still agy's own message" "$(jqf "$RUN_RESULT" .reason)" "not signed in; run 'agy login'"
assert_eq "21l: the answer is kept in the attempt directory" "$(find "$d/artifacts" -name agy-login-status.txt -type f | wc -l | tr -d ' ')" 1
assert_prompt "21l: the signed-out capture must not hang on the stray child" "$((t1 - t0))"
assert_stray_reaped "21l: helper reaps the signed-out probe stray" "$AGY_STATUS_STRAY"
unset AGY_STATUS_STRAY

d="$(new_case)"
make_agy_fake "$d" "$AGY_PASS"
: >"$d/status-hangs"
t0=$(date +%s)
# shellcheck disable=SC2046
run "$d" $(std_args "$d" agy 2)
t1=$(date +%s)
assert_eq "21m: a sign-in probe that never answers is unavailable" "$(jqf "$RUN_RESULT" .outcome)" unavailable
assert_eq "21m: not retried" "$(jqf "$RUN_RESULT" .attempts)" 1
assert_eq "21m: agy is never launched for the review" "$([ -e "$d/calls" ] && echo launched || echo none)" none
assert_contains "21m: the reason names the probe" "$(jqf "$RUN_RESULT" .reason)" "agy login --status failed"
# --timeout 2 has the probe stopped after about a second. One that ignored it
# and ran to its own 15-second cap would be stopped at 7.5, so the limit sits
# between the two.
assert_prompt "21m: the hung probe is cut off inside --timeout, not at the probe's own cap" "$((t1 - t0))" 6

d="$(new_case)"
# shellcheck disable=SC2016 # expanded by the fake, not here
make_agy_fake "$d" 'jq -cn "{conversation_id: \"c1\", status: \"SUCCESS\", response: \"\", num_turns: 1, denied_actions: [{action: \"command\", display_name: \"Bash\"}]}"
echo "jetski: no output produced — a tool required the \"command\" permission that headless mode cannot prompt for, so it was auto-denied." >&2
exit 0'
# shellcheck disable=SC2046
run "$d" $(std_args "$d" agy)
assert_eq "21n: a run ended by a refused command is forfeited" "$(jqf "$RUN_RESULT" .outcome)" forfeited
assert_eq "21n: never a verdict" "$(jqf "$RUN_RESULT" .verdict)" none
assert_eq "21n: not retried" "$(jqf "$RUN_RESULT" .attempts)" 1
assert_contains "21n: the reason says an action was not allowed" "$(jqf "$RUN_RESULT" .reason)" "an action its review settings do not allow"
assert_contains "21n: and names it as agy does" "$(jqf "$RUN_RESULT" .reason)" "(Bash)"
assert_not_contains "21n: it is not reported as an empty answer" "$(jqf "$RUN_RESULT" .reason)" "empty final message"

d="$(new_case)"
# shellcheck disable=SC2016 # expanded by the fake, not here
make_agy_fake "$d" 'envelope SUCCESS ""; exit 0'
# shellcheck disable=SC2046
run "$d" $(std_args "$d" agy)
assert_eq "21o: an empty answer is forfeited" "$(jqf "$RUN_RESULT" .outcome)" forfeited
assert_eq "21o: with the plain reason when nothing was refused" "$(jqf "$RUN_RESULT" .reason)" "provider exited 0 with an empty final message"

d="$(new_case)"
# shellcheck disable=SC2016 # expanded by the fake, not here
make_agy_fake "$d" 'jq -cn "{conversation_id: \"c1\", status: \"ERROR\", response: \"\", error: \"Individual quota reached. Please upgrade your subscription to increase your limits. Resets in 164h13m56s.\", num_turns: 1, finished_reason: \"error\"}"
echo "error: Individual quota reached. Please upgrade your subscription to increase your limits. Resets in 164h13m56s." >&2
echo "AGY_ERROR: {\"short_error\":\"RESOURCE_EXHAUSTED (code 429): Individual quota reached.\",\"status\":\"RESOURCE_EXHAUSTED\",\"error_code\":429,\"code_kind\":\"http\",\"retryable\":true}" >&2
exit 3'
# shellcheck disable=SC2046
run "$d" $(std_args "$d" agy)
assert_eq "21p: an exhausted quota is unavailable" "$(jqf "$RUN_RESULT" .outcome)" unavailable
assert_eq "21p: not retried, though agy calls the error retryable" "$(jqf "$RUN_RESULT" .attempts)" 1
assert_eq "21p: agy's exit status is carried" "$(jqf "$RUN_RESULT" .exitStatus)" 3

if [ "$fails" -ne 0 ]; then
	echo "peer-review-run unit test: $fails/$checks checks FAILED." >&2
	exit 1
fi
echo "peer-review-run unit test passed ($checks checks)."
