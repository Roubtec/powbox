#!/usr/bin/env bash
# Unit tests for docker/shared/entrypoint-claude-hook.sh, in seven groups:
#
#   1. the build-skew shim (tests 1-5),
#   2. the statusline seed's digest-marker gating (tests 6-15, task 002e),
#   3. that same seed's ERROR paths (tests 16-28), which must degrade rather
#      than abort: the hook runs under `set -euo pipefail` and entrypoint-core.sh
#      invokes it UNGUARDED, so a non-zero exit here ends container startup, and
#   4. the two SYMLINK shapes at the destination (tests 29-30), each decided by a
#      guard no other case reaches, and
#   5. the cross-container LOCK around that seed's transaction (tests 31-33, task
#      002h): each fallback shape, asserted against the outcome it documents, and
#   6. a destination that CHANGES between the decision and the publish (tests
#      34-38, task 002i), with the writer injected deterministically inside the
#      gap by a stub for a command that runs there, and
#   7. the settings.json merge (tests 39-47, task 002j): peers injected the same
#      way, a merge that cannot be written, and recovery from a broken file.
#
# Test numbers are assertion numbers: every numbered block makes exactly one
# ok/no/sk call, so passed+failed+skipped in the summary line equals the highest
# label.
#
# Group 1 covers the two INDEPENDENT handshake markers (task 021 fix-up) that decide
# which detached convergence duties the hook must cover for primary Claude:
#   POWBOX_PLUGIN_BOOTSTRAP=core     -> core owns the dev-skills plugin bootstrap
#   POWBOX_CODEX_SYNC_BOOTSTRAP=core -> core owns the Codex shared-skill sync
# The hook launches whichever duty's marker is ABSENT. Reusing a single marker was
# the bug: the current-main base core sets the PLUGIN marker but never chained the
# Codex sync, so a shared marker made an agent-only rebuild skip the sync entirely.
#
# We drive the REAL hook with POWBOX_BOOT_BIN pointed at stub bootstrap scripts (so
# no root-writable /usr/local/bin is needed) and assert which stubs the detached
# sequence invoked: each stub appends its tag to a shared sentinel file.
#
# Group 2 drives the same hook against a fake AGENT_SEED_DIR/AGENT_CONFIG_DIR pair
# and asserts the three transitions the seed must distinguish: untouched -> refreshed,
# customized -> preserved, and unmarked-pre-existing -> preserved (the upgrade path
# for every claude-config volume that predates the marker).
#
# Group 3 breaks the volume in every way that has ever made this block misbehave:
# the four that used to abort the hook outright (an unreadable marker, a read-only
# statusline, no sha256sum on PATH, a directory where the file belongs), a marker
# carrying no `sha256=` key, a copy that fails after truncating its destination, a
# peer container truncating the marker mid-rewrite, a closed fd 2, a marker that
# cannot be written in place, a read-only statusline restarted on the SAME image
# (the note must be throttled per image, not repeated per start), and a directory
# where the MARKER belongs (a plain `mv` moves the temp inside it and reports
# success). Each case asserts the same three things: the hook exits
# 0, the on-disk statusline is left as it was (or, where a refresh was due, is whole
# and correctly marked), AND the instruction file and settings.json still refresh.
# That last one is the point: the independence the decision path promises must hold
# on the error path too, or a cosmetic asset still decides whether the rest of the
# volume converges. Test 28 closes the group by breaking the CODE rather than the
# volume — a fatal shell error injected into a copy of the hook, inside the step —
# so invariant B is pinned as a property of the call site's structure and not only
# as a list of shapes that happen to survive.
#
# Group 4 covers the two shapes the shape cases in group 3 cannot reach, because a
# DIFFERENT guard decides each: a dangling symlink is kept out of the fresh-seed
# branch by the `[ ! -L ]` conjunct alone (`-e` is false for one, so the `[ ! -f ]`
# test this grew out of wrote straight THROUGH it and created the missing target),
# and a symlink to a marked, digest-matching file is RESOLVED by `-f` and then
# replaced by a regular file rather than written through — the caveat the README
# states for anyone linking this path into a dotfiles checkout.
#
# Runs against the repo copy of the hook — no image build needed. Requires bash;
# setsid is optional (the hook falls back to a plain background detach without it).
#
# Usage: scripts/test-claude-hook-skew.sh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
HOOK="$SCRIPT_DIR/../docker/shared/entrypoint-claude-hook.sh"

if [ ! -f "$HOOK" ]; then
	echo "FATAL: hook not found at $HOOK" >&2
	exit 1
fi

pass=0
fail=0
skip=0
ok() {
	pass=$((pass + 1))
	printf 'ok   - %s\n' "$1"
}
no() {
	fail=$((fail + 1))
	printf 'FAIL - %s\n' "$1"
}
# sk <reason> — a case that cannot be MEANINGFULLY run here. Loud on purpose: a
# permission-denial case is vacuous under root/CAP_DAC_OVERRIDE, and silently
# counting it as a pass would report coverage the run does not have.
sk() {
	skip=$((skip + 1))
	printf 'SKIP - %s\n' "$1"
}

# chmod 000/444 deny nothing to root. The pure-shell suite runs as uid 1000 in
# the container and on CI, so the denial cases below normally execute.
if [ "$(id -u)" -eq 0 ]; then
	RUNNING_AS_ROOT=yes
else
	RUNNING_AS_ROOT=no
fi

WORK_ROOT="$(mktemp -d)"
trap 'rm -rf "$WORK_ROOT"' EXIT

# make_bootbin <dir> <with-sync> — a stub boot-script dir whose seed-claude-plugins.sh
# / sync-codex-skills.sh append their tag to $TEST_SENTINEL, plus a stub `claude` so
# `command -v claude` succeeds. Omit the sync stub (with-sync=no) to exercise the
# sync-script-presence gate.
make_bootbin() {
	local dir="$1" with_sync="$2"
	mkdir -p "$dir"
	cat >"$dir/seed-claude-plugins.sh" <<'EOF'
#!/usr/bin/env bash
printf 'plugin\n' >>"$TEST_SENTINEL"
EOF
	if [ "$with_sync" = yes ]; then
		cat >"$dir/sync-codex-skills.sh" <<'EOF'
#!/usr/bin/env bash
printf 'sync\n' >>"$TEST_SENTINEL"
EOF
	fi
	cat >"$dir/claude" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
	chmod +x "$dir"/*
}

BOOT_BIN="$WORK_ROOT/bootbin"
make_bootbin "$BOOT_BIN" yes
BOOT_BIN_NOSYNC="$WORK_ROOT/bootbin-nosync"
make_bootbin "$BOOT_BIN_NOSYNC" no

# run_hook <sentinel> <boot-bin> [env assignments...] — invoke the real hook with a
# fresh temp config/seed dir (no agent.md.tmpl, so the epoch-gated seeding is skipped
# and only the build-skew block runs). PATH is prefixed with the stub bin so
# `command -v claude` resolves to the stub. Extra args are VAR=VAL env overrides.
run_hook() {
	local sentinel="$1" bootbin="$2"
	shift 2
	local cfg seed
	cfg="$(mktemp -d "$WORK_ROOT/cfg.XXXXXX")"
	seed="$(mktemp -d "$WORK_ROOT/seed.XXXXXX")"
	env -i \
		HOME="$WORK_ROOT" \
		PATH="$bootbin:/usr/bin:/bin" \
		AGENT_CONFIG_DIR="$cfg" \
		AGENT_SEED_DIR="$seed" \
		AGENT_INSTRUCTION_FILE="CLAUDE.md" \
		POWBOX_BOOT_BIN="$bootbin" \
		TEST_SENTINEL="$sentinel" \
		"$@" \
		bash "$HOOK"
}

# wait_for_content <sentinel> <expected> — poll up to ~5s until the sentinel holds
# exactly <expected> (the detached sequence appends sequentially, so the final state
# is deterministic). Returns nonzero on timeout.
wait_for_content() {
	local sentinel="$1" expected="$2" actual
	for _ in $(seq 1 50); do
		actual="$(cat "$sentinel" 2>/dev/null || true)"
		[ "$actual" = "$expected" ] && return 0
		sleep 0.1
	done
	return 1
}

# assert_stays_empty <sentinel> — the block was expected NOT to spawn anything; give
# any (erroneous) detached spawn ample time to appear, then assert nothing did.
assert_stays_empty() {
	local sentinel="$1"
	sleep 1.2
	[ ! -s "$sentinel" ]
}

# ================================================================================
# Test 1: NEW core (both markers=core) — hook covers NEITHER duty (no double-run).
# ================================================================================
S="$WORK_ROOT/s1"
: >"$S"
run_hook "$S" "$BOOT_BIN" PRIMARY_AGENT=claude POWBOX_PLUGIN_BOOTSTRAP=core POWBOX_CODEX_SYNC_BOOTSTRAP=core
if assert_stays_empty "$S"; then
	ok "both markers=core: hook runs neither duty (new core, no double-run)"
else
	no "both markers=core: hook runs neither duty (new core, no double-run)"
fi

# ================================================================================
# Test 2: CURRENT-main base skew (plugin marker=core, sync marker ABSENT) — the key
#         fix: the hook must still run the Codex sync, and ONLY the sync.
# ================================================================================
S="$WORK_ROOT/s2"
: >"$S"
run_hook "$S" "$BOOT_BIN" PRIMARY_AGENT=claude POWBOX_PLUGIN_BOOTSTRAP=core
if wait_for_content "$S" "sync"; then
	ok "plugin=core, sync marker absent: hook runs ONLY the Codex sync"
else
	no "plugin=core, sync marker absent: hook runs ONLY the Codex sync (got: $(cat "$S" 2>/dev/null))"
fi

# ================================================================================
# Test 3: ancient base (NEITHER marker set) — hook runs BOTH, plugin first so the
#         sync then reads the just-refreshed clone.
# ================================================================================
S="$WORK_ROOT/s3"
: >"$S"
run_hook "$S" "$BOOT_BIN" PRIMARY_AGENT=claude
if wait_for_content "$S" "$(printf 'plugin\nsync')"; then
	ok "neither marker: hook runs plugin then Codex sync, in order"
else
	no "neither marker: hook runs plugin then Codex sync, in order (got: $(cat "$S" 2>/dev/null))"
fi

# ================================================================================
# Test 4: Codex-PRIMARY (neither marker) — the documented residual gap: the hook is
#         gated on PRIMARY_AGENT=claude, so it runs nothing on a Codex-primary launch.
# ================================================================================
S="$WORK_ROOT/s4"
: >"$S"
run_hook "$S" "$BOOT_BIN" PRIMARY_AGENT=codex
if assert_stays_empty "$S"; then
	ok "PRIMARY_AGENT=codex: hook runs nothing (documented residual gap)"
else
	no "PRIMARY_AGENT=codex: hook runs nothing (documented residual gap)"
fi

# ================================================================================
# Test 5: sync-script-presence gate — neither marker set, but sync-codex-skills.sh
#         is NOT baked (older agent layer): the plugin still runs, the sync does not.
# ================================================================================
S="$WORK_ROOT/s5"
: >"$S"
run_hook "$S" "$BOOT_BIN_NOSYNC" PRIMARY_AGENT=claude
if wait_for_content "$S" "plugin"; then
	ok "sync script absent: hook runs the plugin only, never the missing sync"
else
	no "sync script absent: hook runs the plugin only, never the missing sync (got: $(cat "$S" 2>/dev/null))"
fi

# ================================================================================
# Statusline seeding (task 002e). The baked statusline is opinionated and users
# edit it, so a newer image may overwrite only a copy still byte-identical to what
# powbox seeded — proven by the sha256 in the .statusline-command.sh.powbox-seeded
# sidecar, since a running container has no copy of the previous image's file.
# ================================================================================

# sl_seed <dir> <epoch> <body> — a fake AGENT_SEED_DIR holding just the baked
# statusline plus build metadata. No agent.md.tmpl, so the instruction/settings
# block stays out of the way; the independence tests add one deliberately.
sl_seed() {
	local dir="$1" epoch="$2" body="$3"
	mkdir -p "$dir"
	printf '%s\n' "$body" >"$dir/statusline-command.sh"
	printf '%s\n' "$epoch" >"$dir/build-epoch"
	printf 'c0ffee1\n' >"$dir/build-commit"
}

# sl_new_cfg — print the path of a fresh empty config dir. mktemp, not a counter:
# this runs inside `$(…)`, so a counter would increment in the subshell only and
# every case would silently share one dir.
sl_new_cfg() {
	mktemp -d "$WORK_ROOT/slcfg.XXXXXX"
}

SL_PATH="/usr/bin:/bin"

# sl_invoke <cfg> <seed> <path> [stderr-mode] — drive the REAL hook against an
# explicit config/seed pair with BOTH convergence handshakes claimed by core, so the
# detached build-skew block never spawns and only the seeding path runs. stderr lands
# in <cfg>.stderr, unless <stderr-mode> is `closed`, which runs the hook with fd 2
# CLOSED so every `echo … >&2` in the block fails with EBADF. <path> is explicit so a
# group-3 case can hand the hook a PATH with one tool taken away or stubbed, and
# <hook> so test 28 can drive a deliberately sabotaged COPY of the hook instead of
# the repo file; the hook's own exit status is this function's status. SL_ENV holds
# extra VAR=VAL assignments for the hook (the lock cases shorten its wait); a case
# that sets it empties it again.
SL_ENV=()
sl_invoke() {
	local cfg="$1" seed="$2" path="$3" stderr_mode="${4:-file}" hook="${5:-$HOOK}"
	local -a cmd=(
		env -i
		HOME="$WORK_ROOT"
		PATH="$path"
		AGENT_CONFIG_DIR="$cfg"
		AGENT_SEED_DIR="$seed"
		AGENT_INSTRUCTION_FILE="CLAUDE.md"
		AGENT_NAME="Claude"
		AGENT_AUTONOMY_FLAG="--yolo"
		AGENT_PEERS="none"
		PRIMARY_AGENT=claude
		POWBOX_PLUGIN_BOOTSTRAP=core
		POWBOX_CODEX_SYNC_BOOTSTRAP=core
		"${SL_ENV[@]}"
		bash "$hook"
	)
	if [ "$stderr_mode" = closed ]; then
		"${cmd[@]}" 2>&-
	else
		"${cmd[@]}" 2>"$cfg.stderr"
	fi
}

# sl_run <cfg> <seed> — the happy-path form: a hook failure propagates and this
# suite (also `set -e`) stops, which is what a broken decision path deserves.
sl_run() {
	sl_invoke "$1" "$2" "$SL_PATH"
}

# sl_rc <cfg> <seed> [path] [stderr-mode] [hook] — PRINTS the hook's exit status
# instead of propagating it. Group 3 asserts that status, so it must survive to be
# compared: a non-zero one is precisely the entrypoint-killing bug those cases exist
# to catch, and letting it abort this suite would report the bug as a missing test
# rather than a failing one.
sl_rc() {
	local rc=0
	sl_invoke "$1" "$2" "${3:-$SL_PATH}" "${4:-file}" "${5:-$HOOK}" || rc=$?
	printf '%s\n' "$rc"
}

# sl_key <marker> <key> — read one key from a key=value marker (by key, never by
# line position: the .powbox-seeded parsing contract).
#
# The trailing `|| true` on both readers is not decoration: this suite also runs
# under `set -euo pipefail`, and these are called in bare command substitutions
# (`X="$(sl_key …)"`). Without it, a missing or unreadable marker takes the whole
# suite down mid-run — no summary line, no idea which cases never ran.
sl_key() {
	grep -m1 "^$2=" "$1" 2>/dev/null | sed "s/^$2=//" || true
}

sl_sha() {
	sha256sum "$1" 2>/dev/null | cut -d' ' -f1 || true
}

# sl_flip_byte <file> <offset> <char> — overwrite exactly one byte in place,
# leaving the length and every other byte untouched. The acceptance criterion
# words the customization case as "verified by editing one byte", so it is
# tested with a real one-byte edit rather than a rewritten line.
sl_flip_byte() {
	printf '%s' "$3" | dd of="$1" bs=1 seek="$2" conv=notrunc status=none 2>/dev/null
}

# sl_tmpl <seed-dir> <version> — write the instruction template. Its ${AGENT_NAME}
# placeholder must reach envsubst literally, hence the single quotes.
# shellcheck disable=SC2016
sl_tmpl() {
	printf 'instruction %s for ${AGENT_NAME}\n' "$2" >"$1/agent.md.tmpl"
}

# sl_seed_full <dir> <epoch> <body> <tmpl-version> — sl_seed plus the two OTHER
# epoch-gated assets, so a case can watch them converge while the statusline
# decision goes the other way (or goes wrong).
sl_seed_full() {
	sl_seed "$1" "$2" "$3"
	sl_tmpl "$1" "$4"
	printf '{"statusLine":{"type":"command","command":"x"}}\n' >"$1/statusline-settings.json"
}

# sl_independent <cfg> <tmpl-version> — assert the two assets the statusline must
# never gate did land: the instruction file rendered at <tmpl-version> and the
# statusLine key merged into settings.json.
sl_independent() {
	[ "$(cat "$1/CLAUDE.md" 2>/dev/null)" = "instruction $2 for Claude" ] &&
		[ "$(jq -r '.statusLine.command' "$1/settings.json" 2>/dev/null)" = "x" ]
}

SL_SEED="$WORK_ROOT/slseed"

# --- Test 6: absent statusline -> seeded AND marked ----------------------------
CFG="$(sl_new_cfg)"
sl_seed "$SL_SEED" 100 'v1'
sl_run "$CFG" "$SL_SEED"
DST="$CFG/statusline-command.sh"
MK="$CFG/.statusline-command.sh.powbox-seeded"
if [ "$(cat "$DST" 2>/dev/null)" = "v1" ] &&
	[ "$(sl_key "$MK" epoch)" = "100" ] &&
	[ "$(sl_key "$MK" commit)" = "c0ffee1" ] &&
	[ "$(sl_key "$MK" sha256)" = "$(sl_sha "$DST")" ] &&
	[ "$(sl_key "$MK" source)" = "Roubtec/powbox#docker/claude/agent-container/statusline-command.sh" ]; then
	ok "statusline absent: seeded and marked with epoch/commit/sha256/source"
else
	no "statusline absent: seeded and marked with epoch/commit/sha256/source"
fi

# --- Test 7: untouched + newer image epoch -> REFRESHED, marker rewritten -------
sl_seed "$SL_SEED" 200 'v2'
sl_run "$CFG" "$SL_SEED"
if [ "$(cat "$DST" 2>/dev/null)" = "v2" ] &&
	[ "$(sl_key "$MK" epoch)" = "200" ] &&
	[ "$(sl_key "$MK" sha256)" = "$(sl_sha "$DST")" ]; then
	ok "untouched statusline, newer epoch: refreshed and re-marked"
else
	no "untouched statusline, newer epoch: refreshed and re-marked (got: $(cat "$DST" 2>/dev/null))"
fi

# --- Test 8: marker present, image epoch NOT newer -> left alone ----------------
# Same epoch and then an OLDER image; neither may re-copy.
SL_SEED_SAME="$WORK_ROOT/slseed-same"
sl_seed "$SL_SEED_SAME" 200 'v3-same-epoch'
sl_run "$CFG" "$SL_SEED_SAME"
SL_SEED_OLD="$WORK_ROOT/slseed-old"
sl_seed "$SL_SEED_OLD" 150 'v3-older-epoch'
sl_run "$CFG" "$SL_SEED_OLD"
if [ "$(cat "$DST" 2>/dev/null)" = "v2" ] && [ "$(sl_key "$MK" epoch)" = "200" ]; then
	ok "marked statusline, epoch not newer: left alone (same and older image)"
else
	no "marked statusline, epoch not newer: left alone (got: $(cat "$DST" 2>/dev/null))"
fi

# --- Test 9: customized by ONE BYTE -> PRESERVED, with a note -------------------
# The acceptance criterion says "verified by editing one byte", so the edit is
# literally one byte: same length, same every-other-byte, different digest.
CFG="$(sl_new_cfg)"
DST="$CFG/statusline-command.sh"
MK="$CFG/.statusline-command.sh.powbox-seeded"
sl_seed "$SL_SEED" 100 'v1 baseline statusline'
sl_run "$CFG" "$SL_SEED"
SEEDED_SHA="$(sl_key "$MK" sha256)"
SEEDED_SIZE="$(wc -c <"$DST")"
sl_flip_byte "$DST" 3 B # 'v1 baseline …' -> 'v1 Baseline …'
sl_seed "$SL_SEED" 200 'v2'
sl_run "$CFG" "$SL_SEED"
if [ "$(cat "$DST" 2>/dev/null)" = "v1 Baseline statusline" ] &&
	[ "$(wc -c <"$DST")" = "$SEEDED_SIZE" ] &&
	[ "$(sl_sha "$DST")" != "$SEEDED_SHA" ] &&
	[ "$(sl_key "$MK" epoch)" = "100" ] &&
	[ "$(sl_key "$MK" sha256)" = "$SEEDED_SHA" ] &&
	grep -q 'differs from the copy powbox seeded' "$CFG.stderr"; then
	ok "one-byte-edited statusline, newer epoch: preserved, marker untouched, one note"
else
	no "one-byte-edited statusline, newer epoch: preserved, marker untouched, one note (got: $(cat "$DST" 2>/dev/null))"
fi

# --- Test 10: restarting on the SAME image must not nag again -------------------
sl_run "$CFG" "$SL_SEED"
if [ ! -s "$CFG.stderr" ] && [ "$(sl_key "$MK" notified_epoch)" = "200" ]; then
	ok "customized statusline, same image again: silent (no nag per start)"
else
	no "customized statusline, same image again: silent (got: $(cat "$CFG.stderr" 2>/dev/null))"
fi

# --- Test 11: ...but a NEWER image is a new offer, so it says so once more ------
# The rewrite that records the new notified_epoch must PRESERVE the other keys:
# a marker reduced to notified_epoch= alone would unmark the file for good.
sl_seed "$SL_SEED" 300 'v3'
sl_run "$CFG" "$SL_SEED"
if [ "$(cat "$DST" 2>/dev/null)" = "v1 Baseline statusline" ] &&
	[ "$(sl_key "$MK" notified_epoch)" = "300" ] &&
	grep -q 'differs from the copy powbox seeded' "$CFG.stderr"; then
	ok "customized statusline, next image: preserved and noted once more"
else
	no "customized statusline, next image: preserved and noted once more"
fi

# --- Test 12: UNMARKED pre-existing file -> preserved (today's upgrade path) ----
# Every claude-config volume in existence right now is in this state: powbox
# cannot prove the file is unmodified, so it must never be overwritten.
CFG="$(sl_new_cfg)"
DST="$CFG/statusline-command.sh"
MK="$CFG/.statusline-command.sh.powbox-seeded"
printf 'seeded by an older powbox, possibly edited\n' >"$DST"
sl_seed "$SL_SEED" 400 'v4'
sl_run "$CFG" "$SL_SEED"
if [ "$(cat "$DST" 2>/dev/null)" = "seeded by an older powbox, possibly edited" ] &&
	[ ! -e "$MK" ] && [ ! -s "$CFG.stderr" ]; then
	ok "unmarked pre-existing statusline: preserved, still unmarked, silent"
else
	no "unmarked pre-existing statusline: preserved, still unmarked, silent (got: $(cat "$DST" 2>/dev/null))"
fi

# --- Test 13: deleting the file re-seeds it AND adopts the marker ---------------
# The documented escape hatch, now self-healing: the next rebuild refreshes it.
rm -f "$DST"
sl_run "$CFG" "$SL_SEED"
if [ "$(cat "$DST" 2>/dev/null)" = "v4" ] &&
	[ "$(sl_key "$MK" epoch)" = "400" ] &&
	[ "$(sl_key "$MK" sha256)" = "$(sl_sha "$DST")" ]; then
	ok "deleted statusline: re-seeded and now marked (adopts the mechanism)"
else
	no "deleted statusline: re-seeded and now marked (got: $(cat "$DST" 2>/dev/null))"
fi

# --- Test 14: a held-back statusline does not hold back the instruction file ----
CFG="$(sl_new_cfg)"
DST="$CFG/statusline-command.sh"
MK="$CFG/.statusline-command.sh.powbox-seeded"
SL_SEED_FULL="$WORK_ROOT/slseed-full"
sl_seed_full "$SL_SEED_FULL" 100 'v1' v1
sl_run "$CFG" "$SL_SEED_FULL"
printf 'my own statusline\n' >"$DST"
sl_seed_full "$SL_SEED_FULL" 200 'v2' v2
sl_run "$CFG" "$SL_SEED_FULL"
if [ "$(cat "$DST" 2>/dev/null)" = "my own statusline" ] &&
	[ "$(cat "$CFG/.instruction-epoch" 2>/dev/null)" = "200" ] &&
	sl_independent "$CFG" v2; then
	ok "customized statusline does not block the instruction file or settings.json"
else
	no "customized statusline does not block the instruction file or settings.json"
fi

# --- Test 15: ...and a skipped instruction render does not block the statusline -
# A volume stamped by a NEWER image than the one now running skips the instruction
# block entirely (VOLUME_EPOCH > IMAGE_EPOCH); the statusline still refreshes on
# its own marker's epoch.
CFG="$(sl_new_cfg)"
DST="$CFG/statusline-command.sh"
MK="$CFG/.statusline-command.sh.powbox-seeded"
sl_seed_full "$SL_SEED_FULL" 100 'v1' v1
sl_run "$CFG" "$SL_SEED_FULL"
printf '999\n' >"$CFG/.instruction-epoch"
sl_seed_full "$SL_SEED_FULL" 200 'v2' v2
sl_run "$CFG" "$SL_SEED_FULL"
if [ "$(cat "$DST" 2>/dev/null)" = "v2" ] &&
	[ "$(sl_key "$MK" epoch)" = "200" ] &&
	[ "$(cat "$CFG/CLAUDE.md" 2>/dev/null)" = "instruction v1 for Claude" ] &&
	[ "$(cat "$CFG/.instruction-epoch" 2>/dev/null)" = "999" ]; then
	ok "skipped instruction render does not block the statusline refresh"
else
	no "skipped instruction render does not block the statusline refresh"
fi

# ================================================================================
# Statusline seeding, ERROR paths. Tests 16-20 each ABORTED the hook of their day
# (exit 2, 1, 127, 127 and 1 in order), as does test 24, and entrypoint-core.sh
# invokes this hook UNGUARDED under `set -euo pipefail`, so each was a dead
# container: no instruction file, no settings.json, no CMD, because a cosmetic asset
# could not be digested, written or even complained about. Tests 21-23, 25 and 27 are
# the odd ones out — they exited 0 but LIED, silently and permanently (27's `mv`
# reported a marker published having published nowhere) — and test 26 is neither: it
# exited 0 and told the truth, once per start forever. That is why every case here
# asserts the hook exited 0 AND that the other two seeded assets landed anyway AND
# what it left on disk and said on stderr. A status-only check would pass a hook that
# survives by skipping the rest of its work, and would miss the five lying cases
# entirely.
# ================================================================================

SL_SEED_ERR="$WORK_ROOT/slseed-err"

# sl_bin_mirror <dir> — mirror the real PATH into <dir> as symlinks, so a case can
# then drop one tool or shadow it with a stub while the hook's own PATH search
# behaves exactly as it does here. Returns nonzero (and the case skips) if the
# mirror did not come out usable.
sl_bin_mirror() {
	local dir="$1" t
	mkdir -p "$dir"
	ln -s /usr/bin/* "$dir/" 2>/dev/null || true
	ln -s /bin/* "$dir/" 2>/dev/null || true
	for t in bash cat cp sed head cut mktemp grep mv rm chmod envsubst jq sha256sum; do
		[ -x "$dir/$t" ] || return 1
	done
}

# sl_bin_without_sha256 <dir> — a mirror with exactly one tool dropped. An honest
# stand-in for an image built without coreutils' sha256sum: the hook's PATH search
# fails there just as it does here, which a stub exiting 127 would only imitate.
sl_bin_without_sha256() {
	local dir="$1"
	sl_bin_mirror "$dir" || return 1
	rm -f "$dir/sha256sum"
	[ ! -e "$dir/sha256sum" ]
}

# sl_bin_with_stub <dir> <tool> <body> — a mirror in which <tool> is shadowed by a
# bash stub. The stub reaches the genuine tool through $REAL, resolved here, so it
# can sabotage the ONE call a case is about and pass every other one through: the
# hook runs cp and grep for more than the statusline, and a blanket break would
# make the independence assertions pass (or fail) for the wrong reason.
sl_bin_with_stub() {
	sl_bin_mirror "$1" || return 1
	sl_add_stub "$@"
}

# sl_add_stub <dir> <tool> <body> — shadow one more tool in a mirror that
# sl_bin_with_stub already built, for a case that needs two stubs at once.
sl_add_stub() {
	local dir="$1" tool="$2" body="$3" real
	real="$(command -v "$tool")" || return 1
	rm -f "$dir/$tool"
	{
		printf '#!/usr/bin/env bash\n'
		printf 'REAL=%q\n' "$real"
		printf '%s\n' "$body"
	} >"$dir/$tool" || return 1
	chmod +x "$dir/$tool"
}

SL_NOSHA_BIN="$WORK_ROOT/bin-nosha"
if sl_bin_without_sha256 "$SL_NOSHA_BIN"; then
	SL_NOSHA_OK=yes
else
	SL_NOSHA_OK=no
fi

# --- Test 16: UNREADABLE marker, newer epoch -> kept, silent, hook survives -----
# Pre-fix this was exit 2: sed could not open the marker, and with `pipefail` the
# unguarded reader carried that status out of a bare command substitution.
CFG="$(sl_new_cfg)"
DST="$CFG/statusline-command.sh"
MK="$CFG/.statusline-command.sh.powbox-seeded"
sl_seed_full "$SL_SEED_ERR" 100 'v1' v1
sl_run "$CFG" "$SL_SEED_ERR"
sl_seed_full "$SL_SEED_ERR" 200 'v2' v2
if [ "$RUNNING_AS_ROOT" = yes ]; then
	sk "unreadable marker, newer epoch: keeps the file and survives (root ignores chmod 000)"
else
	chmod 000 "$MK"
	RC="$(sl_rc "$CFG" "$SL_SEED_ERR")"
	chmod 600 "$MK"
	if [ "$RC" = 0 ] &&
		[ "$(cat "$DST" 2>/dev/null)" = "v1" ] &&
		sl_independent "$CFG" v2; then
		ok "unreadable marker, newer epoch: keeps the file and survives, others still refresh"
	else
		no "unreadable marker, newer epoch: keeps the file and survives, others still refresh (rc=$RC, statusline=$(cat "$DST" 2>/dev/null))"
	fi
fi

# --- Test 17: READ-ONLY statusline, digest matches -> kept, noted, hook survives -
# The cruellest shape: the file is byte-identical, so the hook DECIDES to refresh
# and only then finds it cannot write. Pre-fix the unguarded `cp` exited 1.
CFG="$(sl_new_cfg)"
DST="$CFG/statusline-command.sh"
sl_seed_full "$SL_SEED_ERR" 100 'v1' v1
sl_run "$CFG" "$SL_SEED_ERR"
sl_seed_full "$SL_SEED_ERR" 200 'v2' v2
if [ "$RUNNING_AS_ROOT" = yes ]; then
	sk "read-only statusline, newer epoch: kept with a note (root ignores chmod 444)"
else
	chmod 444 "$DST"
	RC="$(sl_rc "$CFG" "$SL_SEED_ERR")"
	chmod 644 "$DST"
	if [ "$RC" = 0 ] &&
		[ "$(cat "$DST" 2>/dev/null)" = "v1" ] &&
		grep -q 'could not write' "$CFG.stderr" &&
		sl_independent "$CFG" v2; then
		ok "read-only statusline, newer epoch: kept with a note, others still refresh"
	else
		no "read-only statusline, newer epoch: kept with a note, others still refresh (rc=$RC, statusline=$(cat "$DST" 2>/dev/null))"
	fi
fi

# --- Test 18: NO sha256sum, absent statusline -> seeded but NOT marked ----------
# Pre-fix exit 127, and notably AFTER the copy landed: the file was replaced and
# the container then died on digesting it. The fix keeps the copy and writes no
# marker, because an identity it cannot prove must never license a later refresh.
if [ "$SL_NOSHA_OK" != yes ]; then
	sk "no sha256sum, absent statusline: seeded without a marker (no usable stub PATH here)"
else
	CFG="$(sl_new_cfg)"
	DST="$CFG/statusline-command.sh"
	MK="$CFG/.statusline-command.sh.powbox-seeded"
	sl_seed_full "$SL_SEED_ERR" 100 'v1' v1
	RC="$(sl_rc "$CFG" "$SL_SEED_ERR" "$SL_NOSHA_BIN")"
	if [ "$RC" = 0 ] &&
		[ "$(cat "$DST" 2>/dev/null)" = "v1" ] &&
		[ ! -e "$MK" ] &&
		sl_independent "$CFG" v1; then
		ok "no sha256sum, absent statusline: seeded but left unmarked, others still refresh"
	else
		no "no sha256sum, absent statusline: seeded but left unmarked, others still refresh (rc=$RC, marker=$([ -e "$MK" ] && echo present || echo absent))"
	fi
fi

# --- Test 19: NO sha256sum, MARKED statusline, newer epoch -> kept, silent ------
# The other half of the same outage, and the only case that exercises an empty
# `_sl_have` (test 21 covers an empty `_sl_want`): the marker names a digest the
# hook cannot compute, so there is no proof either way and the file stays.
if [ "$SL_NOSHA_OK" != yes ]; then
	sk "no sha256sum, marked statusline: kept unprovable-so-untouched (no usable stub PATH here)"
else
	CFG="$(sl_new_cfg)"
	DST="$CFG/statusline-command.sh"
	MK="$CFG/.statusline-command.sh.powbox-seeded"
	sl_seed_full "$SL_SEED_ERR" 100 'v1' v1
	sl_run "$CFG" "$SL_SEED_ERR"
	MK_BEFORE="$(cat "$MK")"
	sl_seed_full "$SL_SEED_ERR" 200 'v2' v2
	RC="$(sl_rc "$CFG" "$SL_SEED_ERR" "$SL_NOSHA_BIN")"
	if [ "$RC" = 0 ] &&
		[ "$(cat "$DST" 2>/dev/null)" = "v1" ] &&
		[ "$(cat "$MK")" = "$MK_BEFORE" ] &&
		[ ! -s "$CFG.stderr" ] &&
		sl_independent "$CFG" v2; then
		ok "no sha256sum, marked statusline: kept silently, marker intact, others still refresh"
	else
		no "no sha256sum, marked statusline: kept silently, marker intact, others still refresh (rc=$RC, stderr=$(cat "$CFG.stderr" 2>/dev/null))"
	fi
fi

# --- Test 20: a DIRECTORY where the statusline belongs -> untouched -------------
# Pre-fix, `[ ! -f ]` was true for a directory, so the hook copied the baked file
# INTO it and then exited 1 digesting the directory. The emptiness assertion is
# what catches that copy; the status alone would not.
CFG="$(sl_new_cfg)"
DST="$CFG/statusline-command.sh"
MK="$CFG/.statusline-command.sh.powbox-seeded"
mkdir -p "$DST"
sl_seed_full "$SL_SEED_ERR" 100 'v1' v1
RC="$(sl_rc "$CFG" "$SL_SEED_ERR")"
if [ "$RC" = 0 ] &&
	[ -d "$DST" ] &&
	[ -z "$(find "$DST" -mindepth 1 -print -quit 2>/dev/null)" ] &&
	[ ! -e "$MK" ] &&
	sl_independent "$CFG" v1; then
	ok "directory at the statusline path: left untouched and unmarked, others still refresh"
else
	no "directory at the statusline path: left untouched and unmarked, others still refresh (rc=$RC, entries=$(find "$DST" -mindepth 1 2>/dev/null | tr '\n' ' '))"
fi

# --- Test 21: marker with NO sha256= key -> kept SILENTLY -----------------------
# Not a crash, a lie: pre-fix an absent `sha256=` fell through to the "differs"
# branch, so powbox asserted a difference it had not established and invited the
# user to delete a file that may never have been touched — then stamped
# notified_epoch onto the marker to make sure it only said so once.
CFG="$(sl_new_cfg)"
DST="$CFG/statusline-command.sh"
MK="$CFG/.statusline-command.sh.powbox-seeded"
printf 'v1\n' >"$DST"
printf 'epoch=100\ncommit=c0ffee1\nsource=Roubtec/powbox#x\n' >"$MK"
MK_BEFORE="$(cat "$MK")"
sl_seed_full "$SL_SEED_ERR" 200 'v2' v2
RC="$(sl_rc "$CFG" "$SL_SEED_ERR")"
if [ "$RC" = 0 ] &&
	[ "$(cat "$DST" 2>/dev/null)" = "v1" ] &&
	[ "$(cat "$MK")" = "$MK_BEFORE" ] &&
	[ ! -s "$CFG.stderr" ] &&
	sl_independent "$CFG" v2; then
	ok "marker without sha256=: kept silently, marker intact, others still refresh"
else
	no "marker without sha256=: kept silently, marker intact, others still refresh (rc=$RC, stderr=$(cat "$CFG.stderr" 2>/dev/null))"
fi

# --- Test 22: a copy that fails MID-WRITE leaves the destination intact ---------
# `cp SRC DST` opens DST with O_TRUNC, so a failure after that open (a full or
# failing volume) used to leave a truncated statusline behind — while the marker
# still named the OLD digest, so every later start read the wreckage as a user
# customization and never repaired it. Invariant A: the copy lands in a temp
# sibling and a failure renames nothing, which is what makes "left as found" true.
SL_CP_FAIL_STUB="$(
	cat <<'STUB'
# Reproduce what a copy failing AFTER it opened the destination does (ENOSPC,
# EIO): the destination is left truncated and cp exits nonzero. ONLY the
# statusline copy is sabotaged — settings.json is copied with the same cp, and
# breaking that too would make the independence assertion meaningless.
case "$1" in
*/statusline-command.sh)
	: >"$2" 2>/dev/null || true
	exit 1
	;;
esac
exec "$REAL" "$@"
STUB
)"
SL_CP_FAIL_BIN="$WORK_ROOT/bin-cp-fails"
if ! sl_bin_with_stub "$SL_CP_FAIL_BIN" cp "$SL_CP_FAIL_STUB"; then
	sk "copy fails mid-write: statusline intact (no usable stub PATH here)"
else
	CFG="$(sl_new_cfg)"
	DST="$CFG/statusline-command.sh"
	MK="$CFG/.statusline-command.sh.powbox-seeded"
	sl_seed_full "$SL_SEED_ERR" 100 'v1' v1
	sl_run "$CFG" "$SL_SEED_ERR"
	MK_BEFORE="$(cat "$MK")"
	sl_seed_full "$SL_SEED_ERR" 200 'v2' v2
	RC="$(sl_rc "$CFG" "$SL_SEED_ERR" "$SL_CP_FAIL_BIN")"
	# The proof of the OLD file must survive verbatim; the only permitted change
	# is the `notified_epoch=` the note's own throttle stamps (see test 26).
	if [ "$RC" = 0 ] &&
		[ "$(cat "$DST" 2>/dev/null)" = "v1" ] &&
		[ "$(grep -v '^notified_epoch=' "$MK")" = "$MK_BEFORE" ] &&
		[ "$(sl_key "$MK" notified_epoch)" = "200" ] &&
		grep -q 'could not write' "$CFG.stderr" &&
		[ -z "$(find "$CFG" -name 'statusline-command.sh.*' -print -quit 2>/dev/null)" ] &&
		sl_independent "$CFG" v2; then
		ok "copy fails mid-write: statusline and marker intact, temp cleaned up, others still refresh"
	else
		no "copy fails mid-write: statusline and marker intact, temp cleaned up, others still refresh (rc=$RC, statusline=$(cat "$DST" 2>/dev/null))"
	fi
fi

# --- Test 23: a marker that changes UNDER the rewrite is not published over -----
# The claude-config volume is shared by every powbox container, so a peer can
# truncate the marker between this hook reading `sha256=` out of it and the grep
# that filters it. grep then reports "no lines" (status 1), and treating that as
# "nothing to keep" published a marker holding `notified_epoch=` alone — no
# `epoch=`, no `sha256=` — which unmarks the file for good: never refreshed and
# never noted again, in perfect silence. Reaching this branch PROVES the marker
# carried a `sha256=` line moments ago, so status 1 can only mean it changed.
SL_GREP_RACE_STUB="$(
	cat <<'STUB'
# Simulate that peer's truncating write landing in exactly that window: empty the
# marker, let the real grep read it (no output, status 1), then let the peer's
# write complete so the marker is whole again. Any non-marker grep passes through.
mk=""
for a in "$@"; do
	case "$a" in
	*.powbox-seeded) mk="$a" ;;
	esac
done
if [ -n "$mk" ] && [ -f "$mk" ]; then
	saved="$(cat "$mk")"
	: >"$mk"
	rc=0
	"$REAL" "$@" || rc=$?
	printf '%s\n' "$saved" >"$mk"
	exit "$rc"
fi
exec "$REAL" "$@"
STUB
)"
SL_GREP_RACE_BIN="$WORK_ROOT/bin-grep-race"
if ! sl_bin_with_stub "$SL_GREP_RACE_BIN" grep "$SL_GREP_RACE_STUB"; then
	sk "marker truncated under the rewrite: epoch=/sha256= survive (no usable stub PATH here)"
else
	CFG="$(sl_new_cfg)"
	DST="$CFG/statusline-command.sh"
	MK="$CFG/.statusline-command.sh.powbox-seeded"
	sl_seed_full "$SL_SEED_ERR" 100 'v1' v1
	sl_run "$CFG" "$SL_SEED_ERR"
	MK_BEFORE="$(cat "$MK")"
	printf 'my own statusline\n' >"$DST"
	sl_seed_full "$SL_SEED_ERR" 200 'v2' v2
	RC="$(sl_rc "$CFG" "$SL_SEED_ERR" "$SL_GREP_RACE_BIN")"
	if [ "$RC" = 0 ] &&
		[ "$(cat "$MK")" = "$MK_BEFORE" ] &&
		[ "$(sl_key "$MK" epoch)" = "100" ] &&
		[ -n "$(sl_key "$MK" sha256)" ] &&
		[ -z "$(sl_key "$MK" notified_epoch)" ] &&
		[ "$(cat "$DST" 2>/dev/null)" = "my own statusline" ] &&
		[ -z "$(find "$CFG" -name '.statusline-command.sh.powbox-seeded.*' -print -quit 2>/dev/null)" ] &&
		sl_independent "$CFG" v2; then
		ok "marker truncated under the rewrite: abandoned, epoch=/sha256= survive, others still refresh"
	else
		no "marker truncated under the rewrite: abandoned, epoch=/sha256= survive, others still refresh (rc=$RC, marker=$(tr '\n' ' ' <"$MK" 2>/dev/null))"
	fi
fi

# --- Test 24: fd 2 CLOSED -> the block still cannot end startup -----------------
# Both notes in the block are bare `echo … >&2`, which return 1 with stderr closed
# and, as the last command of their branch under `set -e`, used to abort the hook.
# Not a realistic container runtime, but the block's contract is absolute — see
# invariant B — and the customized branch is the one that always reaches an echo.
CFG="$(sl_new_cfg)"
DST="$CFG/statusline-command.sh"
MK="$CFG/.statusline-command.sh.powbox-seeded"
sl_seed_full "$SL_SEED_ERR" 100 'v1' v1
sl_run "$CFG" "$SL_SEED_ERR"
printf 'my own statusline\n' >"$DST"
sl_seed_full "$SL_SEED_ERR" 200 'v2' v2
RC="$(sl_rc "$CFG" "$SL_SEED_ERR" "$SL_PATH" closed)"
if [ "$RC" = 0 ] &&
	[ "$(cat "$DST" 2>/dev/null)" = "my own statusline" ] &&
	[ "$(sl_key "$MK" notified_epoch)" = "200" ] &&
	[ "$(sl_key "$MK" epoch)" = "100" ] &&
	[ -n "$(sl_key "$MK" sha256)" ] &&
	sl_independent "$CFG" v2; then
	ok "stderr closed, note undeliverable: hook still exits 0, others still refresh"
else
	no "stderr closed, note undeliverable: hook still exits 0, others still refresh (rc=$RC)"
fi

# --- Test 25: no stale proof outlives a refreshed file --------------------------
# The user deleted the statusline (the documented escape hatch) but the marker
# stayed, and that marker cannot be written in place. Re-seeding the file while
# leaving the old marker behind strands a `sha256=` naming bytes that are gone, so
# every later start reads powbox's OWN fresh copy as a user edit and nags about it
# forever. Invariant A fixes this by construction — a rename needs the DIRECTORY's
# permission, not the file's, so the marker is replaced anyway — and if even that
# fails the marker is removed, leaving the honest unmarked state instead of a lie.
if [ "$RUNNING_AS_ROOT" = yes ]; then
	sk "unwritable marker on re-seed: no stale proof survives (root ignores chmod 444)"
else
	CFG="$(sl_new_cfg)"
	DST="$CFG/statusline-command.sh"
	MK="$CFG/.statusline-command.sh.powbox-seeded"
	sl_seed_full "$SL_SEED_ERR" 100 'v1' v1
	sl_run "$CFG" "$SL_SEED_ERR"
	rm -f "$DST"
	chmod 444 "$MK"
	sl_seed_full "$SL_SEED_ERR" 200 'v2' v2
	RC="$(sl_rc "$CFG" "$SL_SEED_ERR")"
	chmod 644 "$MK" 2>/dev/null || true
	# Second start on the SAME image: the proof must agree with the file, so this
	# one has nothing to say. A stale marker nags here.
	RC2="$(sl_rc "$CFG" "$SL_SEED_ERR")"
	if [ "$RC" = 0 ] && [ "$RC2" = 0 ] &&
		[ "$(cat "$DST" 2>/dev/null)" = "v2" ] &&
		{ [ ! -e "$MK" ] || [ "$(sl_key "$MK" sha256)" = "$(sl_sha "$DST")" ]; } &&
		[ ! -s "$CFG.stderr" ] &&
		sl_independent "$CFG" v2; then
		ok "unwritable marker on re-seed: proof matches the new file (or is gone), no false nag"
	else
		no "unwritable marker on re-seed: proof matches the new file (or is gone), no false nag (rc=$RC/$RC2, marker=$(tr '\n' ' ' <"$MK" 2>/dev/null))"
	fi
fi

# --- Test 26: the read-only note is throttled per IMAGE, not fired per start ----
# This branch stays true forever once the image is newer: nothing is published, so
# the marker's `epoch=` never advances and the refresh is re-decided (and re-denied)
# on every single start. An unthrottled note therefore printed on each one, which is
# exactly the per-start nagging the design forbids. `notified_epoch=` throttles it —
# writable in this shape because only the FILE is read-only, not the marker.
if [ "$RUNNING_AS_ROOT" = yes ]; then
	sk "read-only statusline, same image again: noted once, not once per start (root ignores chmod 444)"
else
	CFG="$(sl_new_cfg)"
	DST="$CFG/statusline-command.sh"
	MK="$CFG/.statusline-command.sh.powbox-seeded"
	sl_seed_full "$SL_SEED_ERR" 100 'v1' v1
	sl_run "$CFG" "$SL_SEED_ERR"
	sl_seed_full "$SL_SEED_ERR" 200 'v2' v2
	chmod 444 "$DST"
	RC="$(sl_rc "$CFG" "$SL_SEED_ERR")"
	SL_NOTE_FIRST="$(cat "$CFG.stderr" 2>/dev/null || true)"
	RC2="$(sl_rc "$CFG" "$SL_SEED_ERR")"
	SL_NOTE_SECOND="$(cat "$CFG.stderr" 2>/dev/null || true)"
	chmod 644 "$DST"
	if [ "$RC" = 0 ] && [ "$RC2" = 0 ] &&
		[ "$(cat "$DST" 2>/dev/null)" = "v1" ] &&
		[[ $SL_NOTE_FIRST == *'could not write'* ]] &&
		[ -z "$SL_NOTE_SECOND" ] &&
		[ "$(sl_key "$MK" notified_epoch)" = "200" ] &&
		[ "$(sl_key "$MK" epoch)" = "100" ] &&
		[ -n "$(sl_key "$MK" sha256)" ] &&
		sl_independent "$CFG" v2; then
		ok "read-only statusline, same image again: noted once, marker keeps epoch/sha256"
	else
		no "read-only statusline, same image again: noted once, marker keeps epoch/sha256 (rc=$RC/$RC2, second start said: $SL_NOTE_SECOND)"
	fi
fi

# --- Test 27: a DIRECTORY where the MARKER belongs -> failure, not a stray file -
# `mv tmp DIR` moves the temp INSIDE the directory and exits 0, so the writer
# reported "published" having published nowhere — and deposited a stray file in a
# directory the user owns. `mv -T` makes it the failure it is, and the caller then
# answers as it does for any unpublishable marker: leave no proof at all.
CFG="$(sl_new_cfg)"
DST="$CFG/statusline-command.sh"
MK="$CFG/.statusline-command.sh.powbox-seeded"
mkdir -p "$MK"
sl_seed_full "$SL_SEED_ERR" 100 'v1' v1
RC="$(sl_rc "$CFG" "$SL_SEED_ERR")"
if [ "$RC" = 0 ] &&
	[ "$(cat "$DST" 2>/dev/null)" = "v1" ] &&
	[ -d "$MK" ] &&
	[ -z "$(find "$MK" -mindepth 1 -print -quit 2>/dev/null)" ] &&
	[ -z "$(find "$CFG" -maxdepth 1 -name '.statusline-command.sh.powbox-seeded.*' -print -quit 2>/dev/null)" ] &&
	sl_independent "$CFG" v1; then
	ok "directory at the marker path: nothing deposited inside it, no temp left behind"
else
	no "directory at the marker path: nothing deposited inside it, no temp left behind (rc=$RC, entries=$(find "$CFG" -name '.statusline-command.sh.powbox-seeded*' 2>/dev/null | tr '\n' ' '))"
fi

# --- Test 28: a FATAL shell error inside the step cannot end startup ------------
# Invariant B's structural half. Every case above breaks the volume; this one breaks
# the CODE, injecting a `set -u` read of an unset variable as the step's first
# statement in a COPY of the hook (the repo file is never touched). That is a fatal
# shell error, not an exit status, so both halves of the old `statusline_seed_step
# || true` are blind to it: `set -e` suspension only covers failing commands, and
# `|| true` only discards a status that was returned. It kills the shell it runs in
# outright, straight through an AND-OR list — so this case exits 1 with nothing
# rendered on the direct form, and exits 0 on `(statusline_seed_step) || true`,
# where the parentheses make that shell a child.
SL_HOOK_FATAL="$WORK_ROOT/hook-with-fatal.sh"
SL_FATAL_OK=yes

# sl_inject_fatal <step> <out> — write a copy of the hook to <out> whose <step>
# starts with the fatal statement. The awk exits non-zero unless the anchor matched
# EXACTLY once, so a renamed or reshaped step turns into a loud failure below rather
# than a case that silently runs an unsabotaged hook and passes for the wrong reason.
sl_inject_fatal() {
	awk -v anchor="$1() {" '
		{ print }
		$0 == anchor {
			print "\t: \"${POWBOX_TEST_NEVER_SET}\""
			injected++
		}
		END { exit(injected == 1 ? 0 : 1) }
	' "$HOOK" >"$2"
}
sl_inject_fatal statusline_seed_step "$SL_HOOK_FATAL" || SL_FATAL_OK=no
CFG="$(sl_new_cfg)"
DST="$CFG/statusline-command.sh"
MK="$CFG/.statusline-command.sh.powbox-seeded"
sl_seed_full "$SL_SEED_ERR" 100 'v1' v1
if [ "$SL_FATAL_OK" != yes ]; then
	no "fatal error inside the step: contained by the subshell (could not inject it: the statusline_seed_step anchor moved)"
else
	RC="$(sl_rc "$CFG" "$SL_SEED_ERR" "$SL_PATH" file "$SL_HOOK_FATAL")"
	# The stderr check keeps the case honest: without it an injection that never
	# executed would pass on rc=0 alone.
	if [ "$RC" = 0 ] &&
		grep -q 'POWBOX_TEST_NEVER_SET' "$CFG.stderr" 2>/dev/null &&
		[ ! -e "$DST" ] && [ ! -e "$MK" ] &&
		sl_independent "$CFG" v1; then
		ok "fatal error inside the step: contained by the subshell, hook exits 0, others still refresh"
	else
		no "fatal error inside the step: contained by the subshell, hook exits 0, others still refresh (rc=$RC, stderr=$(tr '\n' ' ' <"$CFG.stderr" 2>/dev/null))"
	fi
fi

# ================================================================================
# Statusline seeding, SYMLINK shapes at the destination. Both are load-bearing and
# neither is reachable from the group-3 shapes: see the group 4 note at the top.
# ================================================================================

# --- Test 29: a DANGLING symlink at the statusline path -> left untouched -------
# The `[ ! -L ]` conjunct is the SOLE guard keeping this out of the fresh-seed
# branch: `-e` is false for a dangling link, so a `[ ! -f ]`- or `[ ! -e ]`-only
# test publishes over it. Both the link and its target are asserted, because the
# ways in differ — a rename-based publish DESTROYED the link, while the `cp` this
# grew out of followed it and CREATED the target the user pointed at. The target's
# parent therefore exists, or that second assertion would be holding on this setup
# rather than on the hook. The no-clobber link the publish now uses refuses the
# path too, but reports a writer that never existed: the silence assertion is
# what still catches a missing guard.
CFG="$(sl_new_cfg)"
DST="$CFG/statusline-command.sh"
MK="$CFG/.statusline-command.sh.powbox-seeded"
SL_DANGLING_TARGET="$CFG/dotfiles-statusline.sh"
ln -s "$SL_DANGLING_TARGET" "$DST"
sl_seed_full "$SL_SEED_ERR" 100 'v1' v1
RC="$(sl_rc "$CFG" "$SL_SEED_ERR")"
if [ "$RC" = 0 ] &&
	[ -L "$DST" ] &&
	[ "$(readlink "$DST")" = "$SL_DANGLING_TARGET" ] &&
	[ ! -e "$SL_DANGLING_TARGET" ] &&
	[ ! -e "$MK" ] &&
	[ -z "$(find "$CFG" -maxdepth 1 -name 'statusline-command.sh.*' -print -quit 2>/dev/null)" ] &&
	[ ! -s "$CFG.stderr" ] &&
	sl_independent "$CFG" v1; then
	ok "dangling symlink at the statusline path: link kept, target not created, unmarked, others still refresh"
else
	no "dangling symlink at the statusline path: link kept, target not created, unmarked, others still refresh (rc=$RC, link=$(readlink "$DST" 2>/dev/null), target=$([ -e "$SL_DANGLING_TARGET" ] && echo created || echo absent))"
fi

# --- Test 30: a symlink to a MARKED, matching file -> REPLACED by a real file ---
# The README promises exactly this to anyone keeping the path as a link into a
# dotfiles checkout: `-f` resolves the link, so the refresh is decided against the
# TARGET's digest, and the publish then replaces the LINK — the target keeps its old
# contents rather than being written through. Nothing else in the suite reaches the
# publish with a symlink at the destination.
CFG="$(sl_new_cfg)"
DST="$CFG/statusline-command.sh"
MK="$CFG/.statusline-command.sh.powbox-seeded"
SL_LINK_TARGET="$CFG/dotfiles-statusline.sh"
sl_seed_full "$SL_SEED_ERR" 100 'v1' v1
sl_run "$CFG" "$SL_SEED_ERR"
# Move powbox's own seeded copy aside and point the path at it, so the marker's
# `sha256=` still names exactly the bytes the link now resolves to.
mv "$DST" "$SL_LINK_TARGET"
ln -s "$SL_LINK_TARGET" "$DST"
sl_seed_full "$SL_SEED_ERR" 200 'v2' v2
RC="$(sl_rc "$CFG" "$SL_SEED_ERR")"
if [ "$RC" = 0 ] &&
	[ ! -L "$DST" ] && [ -f "$DST" ] &&
	[ "$(cat "$DST" 2>/dev/null)" = "v2" ] &&
	[ "$(cat "$SL_LINK_TARGET" 2>/dev/null)" = "v1" ] &&
	[ "$(sl_key "$MK" epoch)" = "200" ] &&
	[ "$(sl_key "$MK" sha256)" = "$(sl_sha "$DST")" ] &&
	[ ! -s "$CFG.stderr" ] &&
	sl_independent "$CFG" v2; then
	ok "symlink to a marked, matching file: link replaced by a regular file, target untouched, re-marked"
else
	no "symlink to a marked, matching file: link replaced by a regular file, target untouched, re-marked (rc=$RC, dst=$(cat "$DST" 2>/dev/null), target=$(cat "$SL_LINK_TARGET" 2>/dev/null))"
fi

# ================================================================================
# Statusline seeding, the CROSS-CONTAINER LOCK (task 002h). STATUSLINE_LOCK
# serializes the whole read/decide/publish/mark transaction against peer
# containers on the shared volume. None of these cases has a second publisher —
# that needs two containers against one volume, a host step — so each pins the
# fallback its shape takes: a lock that is UNAVAILABLE proceeds unlocked, so the
# ordinary refresh runs and leaves the file under its own marker; a lock that is
# HELD past the wait skips the step, leaving file and marker exactly as found.
# ================================================================================

SL_LOCK_NAME=".powbox-statusline.lock"

# sl_lock_case_setup — a seeded v1 on a fresh volume plus a v2 image, so the hook
# about to run is due an ordinary refresh. Sets CFG/DST/MK.
sl_lock_case_setup() {
	CFG="$(sl_new_cfg)"
	DST="$CFG/statusline-command.sh"
	MK="$CFG/.statusline-command.sh.powbox-seeded"
	sl_seed_full "$SL_SEED_ERR" 100 'v1' v1
	sl_run "$CFG" "$SL_SEED_ERR"
	sl_seed_full "$SL_SEED_ERR" 200 'v2' v2
}

# sl_refreshed_and_paired <cfg> — the unlocked fallback's outcome: the refresh
# landed and the marker describes exactly the bytes now on disk.
sl_refreshed_and_paired() {
	[ "$(cat "$1/statusline-command.sh" 2>/dev/null)" = "v2" ] &&
		[ "$(sl_key "$1/.statusline-command.sh.powbox-seeded" epoch)" = "200" ] &&
		[ "$(sl_key "$1/.statusline-command.sh.powbox-seeded" sha256)" = "$(sl_sha "$1/statusline-command.sh")" ]
}

# --- Test 31: NO flock on PATH -> proceeds unlocked, ordinary refresh -----------
# An image without util-linux's flock still has to seed and refresh: skipping
# here would disable the statusline for good on that image, not defer it.
SL_NOFLOCK_BIN="$WORK_ROOT/bin-noflock"
if ! sl_bin_mirror "$SL_NOFLOCK_BIN" || ! rm -f "$SL_NOFLOCK_BIN/flock" || [ -e "$SL_NOFLOCK_BIN/flock" ]; then
	sk "no flock on PATH: refreshes unlocked, paired with its own marker (no usable stub PATH here)"
else
	sl_lock_case_setup
	RC="$(sl_rc "$CFG" "$SL_SEED_ERR" "$SL_NOFLOCK_BIN")"
	if [ "$RC" = 0 ] &&
		sl_refreshed_and_paired "$CFG" &&
		[ ! -s "$CFG.stderr" ] &&
		sl_independent "$CFG" v2; then
		ok "no flock on PATH: refreshes unlocked, paired with its own marker, others still refresh"
	else
		no "no flock on PATH: refreshes unlocked, paired with its own marker, others still refresh (rc=$RC, statusline=$(cat "$DST" 2>/dev/null), stderr=$(cat "$CFG.stderr" 2>/dev/null))"
	fi
fi

# --- Test 32: a lockfile that CANNOT be opened -> proceeds unlocked ------------
# A directory at the lock path refuses the open even to root, so this shape runs
# everywhere. Same answer as a missing flock, for the same reason.
sl_lock_case_setup
rm -f "$CFG/$SL_LOCK_NAME"
mkdir "$CFG/$SL_LOCK_NAME"
RC="$(sl_rc "$CFG" "$SL_SEED_ERR")"
if [ "$RC" = 0 ] &&
	sl_refreshed_and_paired "$CFG" &&
	[ -d "$CFG/$SL_LOCK_NAME" ] &&
	[ -z "$(find "$CFG/$SL_LOCK_NAME" -mindepth 1 -print -quit 2>/dev/null)" ] &&
	[ ! -s "$CFG.stderr" ] &&
	sl_independent "$CFG" v2; then
	ok "unopenable lockfile: refreshes unlocked, paired with its own marker, others still refresh"
else
	no "unopenable lockfile: refreshes unlocked, paired with its own marker, others still refresh (rc=$RC, statusline=$(cat "$DST" 2>/dev/null), stderr=$(cat "$CFG.stderr" 2>/dev/null))"
fi

# --- Test 33: a peer HOLDING the lock past the wait -> skipped, left as found ---
# A synthetic holder stands in for a peer frozen mid-transaction. The hook must
# give up after its (shortened) wait rather than sit out the holder, change
# neither the file nor its marker, and say so — while the instruction file and
# settings.json still refresh on that SAME contended start, checked before the
# next one re-renders them anyway. The NEXT start, with the lock free, takes the
# refresh it deferred — a deferral, not a disablement.
if ! command -v flock >/dev/null 2>&1; then
	sk "lock held past the wait: skipped, file and marker as found (no flock here to hold it with)"
else
	sl_lock_case_setup
	MK_BEFORE="$(cat "$MK")"
	SL_LOCK_READY="$CFG.holder-ready"
	# `exec sleep` makes $! the very process holding fd 9, so killing it frees the lock.
	(exec 9>>"$CFG/$SL_LOCK_NAME" && flock 9 && : >"$SL_LOCK_READY" && exec sleep 60) &
	SL_HOLDER=$!
	# A suite that dies before the kill below must not leave the holder behind.
	trap 'kill "$SL_HOLDER" 2>/dev/null || true; rm -rf "$WORK_ROOT"' EXIT
	for _ in $(seq 1 50); do
		[ -e "$SL_LOCK_READY" ] && break
		sleep 0.1
	done
	SL_ENV=(POWBOX_SEED_LOCK_WAIT=0.3)
	SL_T0="$(date +%s)"
	RC="$(sl_rc "$CFG" "$SL_SEED_ERR")"
	SL_ELAPSED=$(($(date +%s) - SL_T0))
	SL_NOTE="$(cat "$CFG.stderr" 2>/dev/null || true)"
	SL_DST_HELD="$(cat "$DST" 2>/dev/null || true)"
	SL_MK_HELD="$(cat "$MK" 2>/dev/null || true)"
	if sl_independent "$CFG" v2; then SL_INDEP_HELD=yes; else SL_INDEP_HELD=no; fi
	kill "$SL_HOLDER" 2>/dev/null || true
	wait "$SL_HOLDER" 2>/dev/null || true
	trap 'rm -rf "$WORK_ROOT"' EXIT
	RC2="$(sl_rc "$CFG" "$SL_SEED_ERR")"
	SL_ENV=()
	if [ -e "$SL_LOCK_READY" ] &&
		[ "$RC" = 0 ] && [ "$RC2" = 0 ] &&
		[ "$SL_ELAPSED" -lt 20 ] &&
		[ "$SL_DST_HELD" = "v1" ] &&
		[ "$SL_MK_HELD" = "$MK_BEFORE" ] &&
		[[ $SL_NOTE == *'held '*"$SL_LOCK_NAME"* ]] &&
		[ "$SL_INDEP_HELD" = yes ] &&
		sl_refreshed_and_paired "$CFG" &&
		sl_independent "$CFG" v2; then
		ok "lock held past the wait: skipped with a note, file and marker as found, others still refresh, next start refreshes"
	else
		no "lock held past the wait: skipped with a note, file and marker as found, others still refresh, next start refreshes (rc=$RC/$RC2, ${SL_ELAPSED}s, statusline=$SL_DST_HELD, others-while-held=$SL_INDEP_HELD, stderr=$SL_NOTE)"
	fi
fi

# ================================================================================
# Statusline seeding, a destination that CHANGES under the publish (task 002i).
# The gap cannot be hit by racing a writer, so each case injects one through a
# stub for a command that runs inside it: `chmod --reference` runs after the
# decision and before the destination is touched, and the digest of the copy
# taken aside runs after the take and before the new copy is linked in. The
# refresh must never discard what such a writer left, and the fresh seed must
# never replace a file that appeared after its existence test.
# ================================================================================

# Writes "edit-1" IN PLACE into the destination while the staged copy's mode is
# being set — a writer landing after the hook's proof and before its take.
SL_GAP_CHMOD_STUB="$(
	cat <<'STUB'
case "$1" in
--reference=*)
	case "$2" in
	*/statusline-command.sh.*) printf 'edit-1\n' >"${2%.*}" ;;
	esac
	;;
esac
exec "$REAL" "$@"
STUB
)"
# RECREATES the destination as "edit-2" while the taken copy is being digested —
# a writer saving to the path after the take left it empty.
SL_GAP_SHA_STUB="$(
	cat <<'STUB'
case "$1" in
*/statusline-command.sh.powbox-replaced.*) printf 'edit-2\n' >"${1%.powbox-replaced.*}" ;;
esac
exec "$REAL" "$@"
STUB
)"
SL_GAP_PRE_BIN="$WORK_ROOT/bin-gap-pre"
SL_GAP_POST_BIN="$WORK_ROOT/bin-gap-post"
SL_GAP_BOTH_BIN="$WORK_ROOT/bin-gap-both"
SL_GAP_OK=yes
sl_bin_with_stub "$SL_GAP_PRE_BIN" chmod "$SL_GAP_CHMOD_STUB" || SL_GAP_OK=no
sl_bin_with_stub "$SL_GAP_POST_BIN" sha256sum "$SL_GAP_SHA_STUB" || SL_GAP_OK=no
{ sl_bin_with_stub "$SL_GAP_BOTH_BIN" chmod "$SL_GAP_CHMOD_STUB" &&
	sl_add_stub "$SL_GAP_BOTH_BIN" sha256sum "$SL_GAP_SHA_STUB"; } || SL_GAP_OK=no

# sl_no_leftovers <cfg> — no staged temp and no copy taken aside survived.
sl_no_leftovers() {
	[ -z "$(find "$1" -maxdepth 1 -name 'statusline-command.sh.*' -print -quit 2>/dev/null)" ]
}

# --- Test 34: refresh, file edited AFTER the proof -> the edit is kept ---------
# Pre-fix the rename replaced the edited file and the marker then certified the
# overwrite: silent, unrecoverable. The take hands the hook the edited inode, its
# digest no longer matches, and it goes back where it was.
if [ "$SL_GAP_OK" != yes ]; then
	sk "refresh, edited after the proof: edit kept, marker untouched (no usable stub PATH here)"
else
	sl_lock_case_setup
	MK_BEFORE="$(cat "$MK")"
	RC="$(sl_rc "$CFG" "$SL_SEED_ERR" "$SL_GAP_PRE_BIN")"
	if [ "$RC" = 0 ] &&
		[ "$(cat "$DST" 2>/dev/null)" = "edit-1" ] &&
		[ "$(grep -v '^notified_epoch=' "$MK")" = "$MK_BEFORE" ] &&
		grep -q 'written by something else' "$CFG.stderr" &&
		sl_no_leftovers "$CFG" &&
		sl_independent "$CFG" v2; then
		ok "refresh, edited after the proof: edit put back, marker keeps the old proof, noted, others still refresh"
	else
		no "refresh, edited after the proof: edit put back, marker keeps the old proof, noted, others still refresh (rc=$RC, statusline=$(cat "$DST" 2>/dev/null), stderr=$(cat "$CFG.stderr" 2>/dev/null))"
	fi
fi

# --- Test 35: refresh, path RECREATED after the take -> the new file is kept ---
# The taken copy is powbox's own, so the hook goes on to install — and the
# no-clobber link finds the writer's file there and leaves it. The taken copy
# held nothing anyone wrote, so it is dropped.
if [ "$SL_GAP_OK" != yes ]; then
	sk "refresh, recreated after the take: writer's file kept (no usable stub PATH here)"
else
	sl_lock_case_setup
	MK_BEFORE="$(cat "$MK")"
	RC="$(sl_rc "$CFG" "$SL_SEED_ERR" "$SL_GAP_POST_BIN")"
	if [ "$RC" = 0 ] &&
		[ "$(cat "$DST" 2>/dev/null)" = "edit-2" ] &&
		[ "$(grep -v '^notified_epoch=' "$MK")" = "$MK_BEFORE" ] &&
		grep -q 'written by something else' "$CFG.stderr" &&
		sl_no_leftovers "$CFG" &&
		sl_independent "$CFG" v2; then
		ok "refresh, recreated after the take: writer's file kept, marker keeps the old proof, noted, others still refresh"
	else
		no "refresh, recreated after the take: writer's file kept, marker keeps the old proof, noted, others still refresh (rc=$RC, statusline=$(cat "$DST" 2>/dev/null), stderr=$(cat "$CFG.stderr" 2>/dev/null))"
	fi
fi

# --- Test 36: refresh, edited AND recreated -> newer kept, earlier saved -------
# The one path that leaves a copy aside: the taken copy is the user's edit, and
# putting it back finds a newer file at the path. Neither may be discarded, so the
# newer stays and the earlier is kept beside it — and the hook says where.
if [ "$SL_GAP_OK" != yes ]; then
	sk "refresh, edited then recreated: both copies kept, aside announced (no usable stub PATH here)"
else
	sl_lock_case_setup
	MK_BEFORE="$(cat "$MK")"
	RC="$(sl_rc "$CFG" "$SL_SEED_ERR" "$SL_GAP_BOTH_BIN")"
	SL_ASIDE="$(find "$CFG" -maxdepth 1 -name 'statusline-command.sh.powbox-replaced.*' -print 2>/dev/null)"
	if [ "$RC" = 0 ] &&
		[ "$(cat "$DST" 2>/dev/null)" = "edit-2" ] &&
		[ -n "$SL_ASIDE" ] && [ "$(printf '%s\n' "$SL_ASIDE" | wc -l)" -eq 1 ] &&
		[ "$(cat "$SL_ASIDE" 2>/dev/null)" = "edit-1" ] &&
		grep -qF "saved as $SL_ASIDE" "$CFG.stderr" &&
		[ "$(grep -v '^notified_epoch=' "$MK")" = "$MK_BEFORE" ] &&
		[ -z "$(find "$CFG" -maxdepth 1 -name 'statusline-command.sh.*' ! -name 'statusline-command.sh.powbox-replaced.*' -print -quit 2>/dev/null)" ] &&
		sl_independent "$CFG" v2; then
		ok "refresh, edited then recreated: newer kept, earlier saved aside and announced, others still refresh"
	else
		no "refresh, edited then recreated: newer kept, earlier saved aside and announced, others still refresh (rc=$RC, statusline=$(cat "$DST" 2>/dev/null), aside=$SL_ASIDE, stderr=$(cat "$CFG.stderr" 2>/dev/null))"
	fi
fi

# --- Test 37: fresh seed, file CREATED after the existence test -> kept --------
# The `[ ! -e ] && [ ! -L ]` test and the publish are two steps too, and pre-fix
# the rename replaced a file created between them. The no-clobber link cannot:
# whoever got there first keeps the path, and no marker is written for bytes
# powbox did not place.
if [ "$SL_GAP_OK" != yes ]; then
	sk "fresh seed, created after the existence test: writer's file kept, unmarked (no usable stub PATH here)"
else
	CFG="$(sl_new_cfg)"
	DST="$CFG/statusline-command.sh"
	MK="$CFG/.statusline-command.sh.powbox-seeded"
	sl_seed_full "$SL_SEED_ERR" 100 'v1' v1
	RC="$(sl_rc "$CFG" "$SL_SEED_ERR" "$SL_GAP_PRE_BIN")"
	if [ "$RC" = 0 ] &&
		[ "$(cat "$DST" 2>/dev/null)" = "edit-1" ] &&
		[ ! -e "$MK" ] &&
		grep -q 'written by something else' "$CFG.stderr" &&
		sl_no_leftovers "$CFG" &&
		sl_independent "$CFG" v1; then
		ok "fresh seed, created after the existence test: writer's file kept, unmarked, noted, others still refresh"
	else
		no "fresh seed, created after the existence test: writer's file kept, unmarked, noted, others still refresh (rc=$RC, statusline=$(cat "$DST" 2>/dev/null), marker=$([ -e "$MK" ] && echo present || echo absent))"
	fi
fi

# --- Test 38: no hard links, path RECREATED before the put-back -> kept --------
# On a volume refusing hard links the install fails and the taken copy goes back
# by rename, the one put-back that is not a link. A writer recreating the path
# just before that rename must keep its file — pre-fix a plain `mv -T` replaced
# it — and the taken copy then stays aside, named. The `ln` stub refuses every
# link as such a volume would; the `mv` stub writes "edit-3" to the path right
# before the put-back rename runs.
SL_GAP_NOLINK_BIN="$WORK_ROOT/bin-gap-nolink"
SL_NOLINK_LN_STUB='exit 1'
SL_PUTBACK_MV_STUB="$(
	cat <<'STUB'
case "$2" in
*/statusline-command.sh.powbox-replaced.*) printf 'edit-3\n' >"$3" ;;
esac
exec "$REAL" "$@"
STUB
)"
if ! { sl_bin_with_stub "$SL_GAP_NOLINK_BIN" ln "$SL_NOLINK_LN_STUB" &&
	sl_add_stub "$SL_GAP_NOLINK_BIN" mv "$SL_PUTBACK_MV_STUB"; }; then
	sk "no hard links, recreated before the put-back: writer's file kept, taken copy saved (no usable stub PATH here)"
else
	sl_lock_case_setup
	MK_BEFORE="$(cat "$MK")"
	RC="$(sl_rc "$CFG" "$SL_SEED_ERR" "$SL_GAP_NOLINK_BIN")"
	SL_ASIDE="$(find "$CFG" -maxdepth 1 -name 'statusline-command.sh.powbox-replaced.*' -print 2>/dev/null)"
	if [ "$RC" = 0 ] &&
		[ "$(cat "$DST" 2>/dev/null)" = "edit-3" ] &&
		[ -n "$SL_ASIDE" ] && [ "$(printf '%s\n' "$SL_ASIDE" | wc -l)" -eq 1 ] &&
		[ "$(cat "$SL_ASIDE" 2>/dev/null)" = "v1" ] &&
		grep -qF "saved as $SL_ASIDE" "$CFG.stderr" &&
		[ "$(grep -v '^notified_epoch=' "$MK")" = "$MK_BEFORE" ] &&
		[ -z "$(find "$CFG" -maxdepth 1 -name 'statusline-command.sh.*' ! -name 'statusline-command.sh.powbox-replaced.*' -print -quit 2>/dev/null)" ] &&
		sl_independent "$CFG" v2; then
		ok "no hard links, recreated before the put-back: writer's file kept, taken copy saved and announced, others still refresh"
	else
		no "no hard links, recreated before the put-back: writer's file kept, taken copy saved and announced, others still refresh (rc=$RC, statusline=$(cat "$DST" 2>/dev/null), aside=$SL_ASIDE, stderr=$(cat "$CFG.stderr" 2>/dev/null))"
	fi
fi

# ================================================================================
# The settings.json merge (task 002j). Racing two hooks proves little when it
# passes, so each peer runs from a stub for a command the merge itself runs: `jq`
# sits between the read and the replace, and the replace is an `ln` where there was
# no file and an `mv` where there was one.
# ================================================================================

ST_SEED="$WORK_ROOT/stseed"
sl_seed_full "$ST_SEED" 100 'v1' v1
printf '{"respondToBashCommands":false}\n' >"$ST_SEED/settings-defaults.json"
ST_LOCK_NAME=".powbox-settings.lock"

# st_valid <cfg> <jq-filter> — settings.json is exactly one object carrying the
# image's statusLine, and <jq-filter> holds for it.
st_valid() {
	jq -es "length == 1 and (.[0] | type == \"object\" and .statusLine.command == \"x\" and ($2))" \
		"$1/settings.json" >/dev/null 2>&1
}

# st_no_leftovers <cfg> — no temporary and no saved copy beside settings.json.
st_no_leftovers() {
	[ -z "$(find "$1" -maxdepth 1 -name 'settings.json.*' -print -quit 2>/dev/null)" ]
}

# st_jq_peer <option-glob> — a jq stub body: before a call whose first option
# matches, a writer that takes no lock replaces settings.json, as Claude Code or a
# container from an older image would. Its statusLine is not the image's, so that
# st_valid also shows which of the two wins.
st_jq_peer() {
	cat <<STUB
case "\$1" in
$1)
	printf '{"mine":1,"respondToBashCommands":true,"peer":1,"statusLine":{"command":"theirs"}}\n' >"\$ST_CFG/settings.json.peer"
	mv "\$ST_CFG/settings.json.peer" "\$ST_CFG/settings.json"
	;;
esac
exec "\$REAL" "\$@"
STUB
}
ST_BIN_CHECK="$WORK_ROOT/bin-st-check"
ST_BIN_MERGE="$WORK_ROOT/bin-st-merge"
ST_JQ_OK=yes
sl_bin_with_stub "$ST_BIN_CHECK" jq "$(st_jq_peer '-e*')" || ST_JQ_OK=no
sl_bin_with_stub "$ST_BIN_MERGE" jq "$(st_jq_peer '-s*')" || ST_JQ_OK=no

# --- Test 39: existing file, rewritten after the read -> the new keys survive ---
# Once before the validity check and once before the merge, the two places a write
# can land between the read and the replace.
if [ "$ST_JQ_OK" != yes ]; then
	sk "settings rewritten after the read: the writer's keys survive (no usable stub PATH here)"
else
	ST_BAD=""
	for ST_BIN in "$ST_BIN_CHECK" "$ST_BIN_MERGE"; do
		CFG="$(sl_new_cfg)"
		printf '{"mine":1,"respondToBashCommands":true}\n' >"$CFG/settings.json"
		SL_ENV=("ST_CFG=$CFG")
		RC="$(sl_rc "$CFG" "$ST_SEED" "$ST_BIN")"
		SL_ENV=()
		[ "$RC" = 0 ] && st_valid "$CFG" '.mine == 1 and .peer == 1 and .respondToBashCommands == true' &&
			st_no_leftovers "$CFG" && sl_independent "$CFG" v1 ||
			ST_BAD+=" ${ST_BIN##*/}(rc=$RC, $(tr -d '\n' <"$CFG/settings.json" 2>/dev/null))"
	done
	if [ -z "$ST_BAD" ]; then
		ok "settings rewritten after the read: merged again, the writer's keys survive"
	else
		no "settings rewritten after the read: merged again, the writer's keys survive:$ST_BAD"
	fi
fi

# --- Test 40: no file at first, one CREATED before the replace -> kept too ------
# Once during the merge and once as the replacing command itself starts, after every
# check the hook could make. That one twice: with hard links, and on a volume that
# refuses them, where an `mv` replaces the `ln`.
ST_BIN_PUBLISH="$WORK_ROOT/bin-st-publish"
ST_PUBLISH_PEER_STUB="$(
	cat <<'STUB'
if [ "${!#}" = "$ST_CFG/settings.json" ] && [ ! -e "$ST_CFG.peer-done" ]; then
	: >"$ST_CFG.peer-done"
	printf '{"mine":1,"respondToBashCommands":true,"peer":1}\n' >"$ST_CFG/settings.json"
fi
exec "$REAL" "$@"
STUB
)"
{ sl_bin_with_stub "$ST_BIN_PUBLISH" mv "$ST_PUBLISH_PEER_STUB" &&
	sl_add_stub "$ST_BIN_PUBLISH" ln "$ST_PUBLISH_PEER_STUB"; } || ST_JQ_OK=no
ST_BIN_NOLINK="$WORK_ROOT/bin-st-nolink"
# shellcheck disable=SC2016 # expanded by the stub, not here
{ sl_bin_with_stub "$ST_BIN_NOLINK" mv "$ST_PUBLISH_PEER_STUB" &&
	sl_add_stub "$ST_BIN_NOLINK" ln 'case "${!#}" in */settings.json) exit 1 ;; esac
exec "$REAL" "$@"'; } || ST_JQ_OK=no
if [ "$ST_JQ_OK" != yes ]; then
	sk "settings created during the first seed: the writer's keys survive (no usable stub PATH here)"
else
	ST_BAD=""
	for ST_BIN in "$ST_BIN_MERGE" "$ST_BIN_PUBLISH" "$ST_BIN_NOLINK"; do
		CFG="$(sl_new_cfg)"
		SL_ENV=("ST_CFG=$CFG")
		RC="$(sl_rc "$CFG" "$ST_SEED" "$ST_BIN")"
		SL_ENV=()
		[ "$RC" = 0 ] && st_valid "$CFG" '.mine == 1 and .peer == 1 and .respondToBashCommands == true' &&
			st_no_leftovers "$CFG" && sl_independent "$CFG" v1 ||
			ST_BAD+=" ${ST_BIN##*/}(rc=$RC, $(tr -d '\n' <"$CFG/settings.json" 2>/dev/null))"
	done
	if [ -z "$ST_BAD" ]; then
		ok "settings created during the first seed: merged into, the writer's keys survive"
	else
		no "settings created during the first seed: merged into, the writer's keys survive:$ST_BAD"
	fi
fi

# --- Test 41: a second HOOK starting at the replace -> held off by the lock -----
# The one gap the re-check cannot see is the rename itself, so a peer that does take
# the lock has to be kept out of it. The peer here is the real hook, run to its end
# from inside the first one's `mv` or `ln`; it must defer, and neither may fail.
ST_BIN_HOOK="$WORK_ROOT/bin-st-hook"
ST_HOOK_PEER_STUB="$(
	cat <<'STUB'
if [ "${!#}" = "$ST_CFG/settings.json" ] && [ ! -e "$ST_CFG.peer-rc" ]; then
	: >"$ST_CFG.peer-rc"
	rc=0
	PATH=/usr/bin:/bin POWBOX_SEED_LOCK_WAIT=0.2 bash "$ST_HOOK" 2>"$ST_CFG.peer-err" || rc=$?
	echo "$rc" >"$ST_CFG.peer-rc"
fi
exec "$REAL" "$@"
STUB
)"
if ! command -v flock >/dev/null 2>&1 ||
	! sl_bin_with_stub "$ST_BIN_HOOK" mv "$ST_HOOK_PEER_STUB" ||
	! sl_add_stub "$ST_BIN_HOOK" ln "$ST_HOOK_PEER_STUB"; then
	sk "second hook starting at the replace: held off, both succeed (no flock or no usable stub PATH here)"
else
	ST_BAD=""
	for ST_START in absent existing; do
		CFG="$(sl_new_cfg)"
		ST_WANT='.respondToBashCommands == false'
		if [ "$ST_START" = existing ]; then
			printf '{"mine":1,"respondToBashCommands":true}\n' >"$CFG/settings.json"
			ST_WANT='.mine == 1 and .respondToBashCommands == true'
		fi
		SL_ENV=("ST_CFG=$CFG" "ST_HOOK=$HOOK")
		RC="$(sl_rc "$CFG" "$ST_SEED" "$ST_BIN_HOOK")"
		SL_ENV=()
		[ "$RC" = 0 ] && [ "$(cat "$CFG.peer-rc" 2>/dev/null)" = 0 ] &&
			grep -q "held .*$ST_LOCK_NAME" "$CFG.peer-err" &&
			st_valid "$CFG" "$ST_WANT" && st_no_leftovers "$CFG" && sl_independent "$CFG" v1 ||
			ST_BAD+=" $ST_START(rc=$RC, peer=$(cat "$CFG.peer-rc" 2>/dev/null), $(tr -d '\n' <"$CFG/settings.json" 2>/dev/null))"
	done
	if [ -z "$ST_BAD" ]; then
		ok "second hook starting at the replace: held off, both succeed, file valid"
	else
		no "second hook starting at the replace: held off, both succeed, file valid:$ST_BAD"
	fi
fi

# --- Test 42: the merge CANNOT BE WRITTEN -> file as found, hook survives -------
ST_BIN_NOMV="$WORK_ROOT/bin-st-nomv"
# shellcheck disable=SC2016 # expanded by the stub, not here
if ! sl_bin_with_stub "$ST_BIN_NOMV" mv 'case "${!#}" in */settings.json) exit 1 ;; esac
exec "$REAL" "$@"'; then
	sk "settings merge cannot be written: file as found (no usable stub PATH here)"
else
	CFG="$(sl_new_cfg)"
	printf '{"mine":1}\n' >"$CFG/settings.json"
	RC="$(sl_rc "$CFG" "$ST_SEED" "$ST_BIN_NOMV")"
	if [ "$RC" = 0 ] && [ "$(cat "$CFG/settings.json")" = '{"mine":1}' ] &&
		grep -q 'could not merge' "$CFG.stderr" && st_no_leftovers "$CFG" &&
		[ "$(cat "$CFG/CLAUDE.md" 2>/dev/null)" = "instruction v1 for Claude" ]; then
		ok "settings merge cannot be written: file as found, noted, instruction file still refreshes"
	else
		no "settings merge cannot be written: file as found, noted, instruction file still refreshes (rc=$RC, stderr=$(cat "$CFG.stderr" 2>/dev/null))"
	fi

	# With nothing left to merge the same `mv` is never called, so nothing is noted.
	RC="$(sl_rc "$CFG" "$ST_SEED")"
	RC2="$(sl_rc "$CFG" "$ST_SEED" "$ST_BIN_NOMV")"
	if [ "$RC" = 0 ] && [ "$RC2" = 0 ] && st_valid "$CFG" '.mine == 1' && [ ! -s "$CFG.stderr" ]; then
		ok "settings already merged: the file is not replaced"
	else
		no "settings already merged: the file is not replaced (rc=$RC/$RC2, stderr=$(cat "$CFG.stderr" 2>/dev/null))"
	fi
fi

# --- Test 43: an EMPTY settings.json -> seeded afresh, nothing saved ------------
CFG="$(sl_new_cfg)"
: >"$CFG/settings.json"
RC="$(sl_rc "$CFG" "$ST_SEED")"
if [ "$RC" = 0 ] && st_valid "$CFG" '.respondToBashCommands == false' &&
	st_no_leftovers "$CFG" && [ ! -s "$CFG.stderr" ]; then
	ok "empty settings.json: seeded afresh, nothing to save"
else
	no "empty settings.json: seeded afresh, nothing to save (rc=$RC, $(tr -d '\n' <"$CFG/settings.json"))"
fi

# --- Test 44: a GARBLED settings.json -> replaced, its text saved and named -----
# The seeded object followed by the tail of a longer copy, as the race left it, and
# two whole objects in a row, which parse one after the other and so pass a check
# that asks only for valid JSON. The next start must find nothing left to do.
ST_BAD=""
for ST_TEXT in '{"statusLine":{}}ine":1}' '{"mine":1}{"mine":2}'; do
	CFG="$(sl_new_cfg)"
	printf '%s\n' "$ST_TEXT" >"$CFG/settings.json"
	RC="$(sl_rc "$CFG" "$ST_SEED")"
	ST_NOTE="$(cat "$CFG.stderr" 2>/dev/null || true)"
	RC2="$(sl_rc "$CFG" "$ST_SEED")"
	ST_SAVED="$(find "$CFG" -maxdepth 1 -name 'settings.json.*' 2>/dev/null)"
	[ "$RC" = 0 ] && [ "$RC2" = 0 ] && st_valid "$CFG" '.respondToBashCommands == false' &&
		[ -f "$ST_SAVED" ] && [ "$(cat "$ST_SAVED")" = "$ST_TEXT" ] &&
		[[ $ST_NOTE == *"saved as $ST_SAVED."* ]] && [ ! -s "$CFG.stderr" ] ||
		ST_BAD+=" $ST_TEXT(rc=$RC/$RC2, saved=$ST_SAVED, stderr=$ST_NOTE)"
done
if [ -z "$ST_BAD" ]; then
	ok "garbled settings.json: replaced, the old text saved once and named"
else
	no "garbled settings.json: replaced, the old text saved once and named:$ST_BAD"
fi

# --- Test 45: a peer HOLDING the settings lock -> deferred to the next start ----
if ! command -v flock >/dev/null 2>&1; then
	sk "settings lock held past the wait: deferred (no flock here to hold it with)"
else
	CFG="$(sl_new_cfg)"
	printf '{"mine":1}\n' >"$CFG/settings.json"
	# Held on this shell's own descriptor, closed again below; the hook must not
	# inherit it, or it would be waiting for itself.
	exec 8>>"$CFG/$ST_LOCK_NAME"
	flock 8
	SL_ENV=(POWBOX_SEED_LOCK_WAIT=0.3)
	RC="$(sl_rc "$CFG" "$ST_SEED" 8>&-)"
	SL_ENV=()
	ST_NOTE="$(cat "$CFG.stderr" 2>/dev/null || true)"
	ST_HELD="$(cat "$CFG/settings.json")"
	exec 8>&-
	RC2="$(sl_rc "$CFG" "$ST_SEED")"
	if [ "$RC" = 0 ] && [ "$RC2" = 0 ] && [ "$ST_HELD" = '{"mine":1}' ] &&
		[[ $ST_NOTE == *'held '*"$ST_LOCK_NAME"* ]] &&
		[ "$(cat "$CFG/statusline-command.sh" 2>/dev/null)" = v1 ] &&
		st_valid "$CFG" '.mine == 1' && sl_independent "$CFG" v1; then
		ok "settings lock held past the wait: deferred with a note, statusline still seeds, next start merges"
	else
		no "settings lock held past the wait: deferred with a note, statusline still seeds, next start merges (rc=$RC/$RC2, held=$ST_HELD, stderr=$ST_NOTE)"
	fi
fi

# --- Test 46: a FATAL shell error in the step -> contained ----------------------
# Test 28 for the other step, with the same injected statement: it ends the hook
# without the parentheses at the call site, and without the `|| true` behind them.
ST_HOOK_FATAL="$WORK_ROOT/hook-with-fatal-settings.sh"
CFG="$(sl_new_cfg)"
if ! sl_inject_fatal instructions_settings_step "$ST_HOOK_FATAL"; then
	no "fatal error in the instruction/settings step: contained (could not inject it: the instructions_settings_step anchor moved)"
else
	RC="$(sl_rc "$CFG" "$ST_SEED" "$SL_PATH" file "$ST_HOOK_FATAL")"
	if [ "$RC" = 0 ] &&
		grep -q 'POWBOX_TEST_NEVER_SET' "$CFG.stderr" 2>/dev/null &&
		[ ! -e "$CFG/settings.json" ] && [ ! -e "$CFG/CLAUDE.md" ] &&
		[ "$(cat "$CFG/statusline-command.sh" 2>/dev/null)" = v1 ]; then
		ok "fatal error in the instruction/settings step: contained by the subshell, hook exits 0"
	else
		no "fatal error in the instruction/settings step: contained by the subshell, hook exits 0 (rc=$RC, stderr=$(tr '\n' ' ' <"$CFG.stderr" 2>/dev/null))"
	fi
fi

# --- Test 47: an image OLDER than the volume -> repairs a broken file, no more --
# Broken either way, the file is seeded; a healthy one stays byte for byte as it is,
# and the newer image's instruction file and epoch stay in all three cases.
ST_BAD=""
for ST_TEXT in '' '{"mine":1' '{"mine":1}'; do
	CFG="$(sl_new_cfg)"
	printf '%s' "$ST_TEXT" >"$CFG/settings.json"
	echo 200 >"$CFG/.instruction-epoch"
	echo newer >"$CFG/CLAUDE.md"
	RC="$(sl_rc "$CFG" "$ST_SEED")"
	ST_SAVED="$(find "$CFG" -maxdepth 1 -name 'settings.json.*' 2>/dev/null)"
	ST_RIGHT=no
	case "$ST_TEXT" in
	'{"mine":1}') [ "$(cat "$CFG/settings.json")" = "$ST_TEXT" ] && [ -z "$ST_SAVED" ] && ST_RIGHT=yes ;;
	'') st_valid "$CFG" '.respondToBashCommands == false' && [ -z "$ST_SAVED" ] && ST_RIGHT=yes ;;
	*) st_valid "$CFG" '.respondToBashCommands == false' && [ "$(cat "$ST_SAVED" 2>/dev/null)" = "$ST_TEXT" ] && ST_RIGHT=yes ;;
	esac
	[ "$RC" = 0 ] && [ "$ST_RIGHT" = yes ] && [ "$(cat "$CFG/CLAUDE.md")" = newer ] &&
		[ "$(cat "$CFG/.instruction-epoch")" = 200 ] ||
		ST_BAD+=" '$ST_TEXT'(rc=$RC, saved=$ST_SAVED, $(tr -d '\n' <"$CFG/settings.json" 2>/dev/null))"
done
if [ -z "$ST_BAD" ]; then
	ok "image older than the volume: broken settings.json repaired, everything else as found"
else
	no "image older than the volume: broken settings.json repaired, everything else as found:$ST_BAD"
fi

echo
echo "claude-hook build-skew + statusline-seed + settings-merge tests: $pass passed, $fail failed, $skip skipped"
[ "$fail" -eq 0 ]
