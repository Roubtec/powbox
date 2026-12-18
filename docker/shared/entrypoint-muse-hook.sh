#!/usr/bin/env bash
set -euo pipefail

# Setup hook for Muse Code, run by entrypoint-agent.sh only in an image that
# bakes the opt-in `muse` binary. Muse needs far less than the other two agents:
# its login and settings are its own to manage (docs/muse-code-notes.md), and it
# already reads the Codex skill palette from ~/.agents/skills as user skills, so
# the one thing seeded here is the container instruction file.

AGENT_CONFIG_DIR="${AGENT_CONFIG_DIR:?AGENT_CONFIG_DIR must be set}"
# Directory holding this agent's image-baked seed assets (instruction template,
# build epoch); entrypoint-agent.sh points it at /home/node/.agent-container/muse.
AGENT_SEED_DIR="${AGENT_SEED_DIR:-/home/node/.agent-container/muse}"

# The directory holds auth.json. The image creates it 0700, and the muse-config
# volume mounted over it inherits that; this covers a volume that predates it.
chmod 700 "$AGENT_CONFIG_DIR" 2>/dev/null || true

# Muse reads <config dir>/AGENTS.md as its user-level rules in every session,
# and once that file exists it no longer falls back to the personal rules of
# the other harnesses (~/.claude/CLAUDE.md, which would tell it that it is
# Claude). Rendered on the same build-epoch gate as the other hooks.
AGENT_TMPL="$AGENT_SEED_DIR/agent.md.tmpl"

# muse-config is one volume shared by every container, and the block below reads
# the pair it writes: a rules file with no epoch beside it is taken for the
# user's, and the epoch decides whether to render at all. Both readings are
# wrong while another start is between its own render and its stamp, so the
# whole of it (gate, backup, render, stamp) runs under this lock.
INSTRUCTION_LOCK="$AGENT_CONFIG_DIR/.powbox-instruction.lock"
INSTRUCTION_LOCK_WAIT="${POWBOX_INSTRUCTION_LOCK_WAIT:-10}"
[[ "$INSTRUCTION_LOCK_WAIT" =~ ^[0-9]+([.][0-9]+)?$ ]] || INSTRUCTION_LOCK_WAIT=10

# instruction_lock — take INSTRUCTION_LOCK on fd 9 for the rest of the calling
# subshell. Non-zero only when another container still holds it after the wait:
# that start is mid-render, and this one then renders nothing and leaves the
# next start to decide again. A lock that is merely unavailable (no flock
# binary, a lockfile that cannot be opened, a filesystem refusing flock(2))
# proceeds unlocked instead, since skipping there would leave that image or
# volume without rules for good. Unlocked, a user's file is still safe (see the
# link below); what can go wrong is confined to powbox's own render, kept as if
# it were a user's backup or paired with another image's epoch.
instruction_lock() {
	local rc=0
	command -v flock >/dev/null 2>&1 || return 0
	{ exec 9>>"$INSTRUCTION_LOCK"; } 2>/dev/null || return 0
	# -E gives the timeout its own status, so flock failing outright reads as
	# "unavailable" rather than as "held".
	flock -E 75 -w "$INSTRUCTION_LOCK_WAIT" 9 2>/dev/null || rc=$?
	[ "$rc" -eq 75 ] || return 0
	echo "[muse-hook] another container held $INSTRUCTION_LOCK for over ${INSTRUCTION_LOCK_WAIT}s, so $AGENT_CONFIG_DIR/${AGENT_INSTRUCTION_FILE:?} was left as found this start." >&2
	return 1
}

render_instructions() {
	IMAGE_EPOCH=$(cat "$AGENT_SEED_DIR/build-epoch" 2>/dev/null || echo 0)
	[[ "$IMAGE_EPOCH" =~ ^[0-9]+$ ]] || IMAGE_EPOCH=0
	VOLUME_EPOCH=$(cat "$AGENT_CONFIG_DIR/.instruction-epoch" 2>/dev/null || echo 0)
	[[ "$VOLUME_EPOCH" =~ ^[0-9]+$ ]] || VOLUME_EPOCH=0
	[ "$IMAGE_EPOCH" -ge "$VOLUME_EPOCH" ] || return 0
	INSTRUCTION_FILE="$AGENT_CONFIG_DIR/${AGENT_INSTRUCTION_FILE:?}"
	# A rules file with no epoch beside it may be the user's own: Muse's
	# `/rules import` writes to this path, on a volume that only ever served
	# Muse as a reviewer. No finished render left it, so keep it once, beside
	# the rendered file, instead of silently replacing it.
	BACKUP_FILE="$INSTRUCTION_FILE.pre-powbox.bak"
	if [ -f "$INSTRUCTION_FILE" ] && [ ! -e "$AGENT_CONFIG_DIR/.instruction-epoch" ] &&
		[ ! -e "$BACKUP_FILE" ]; then
		# The user's file must survive without the lock too. Copied aside and
		# then linked, the backup's name never holds a copy cut short, and `ln`
		# refuses a name that exists: an unlocked start that copies after
		# another has rendered cannot put that render over the first link.
		BACKUP_TMP=$(mktemp "$BACKUP_FILE.XXXXXX")
		cp -p "$INSTRUCTION_FILE" "$BACKUP_TMP"
		if ln "$BACKUP_TMP" "$BACKUP_FILE" 2>/dev/null; then
			rm -f "$BACKUP_TMP"
			echo "[muse-hook] kept the existing $INSTRUCTION_FILE as $BACKUP_FILE before rendering the container instructions over it." >&2
		elif [ -e "$BACKUP_FILE" ]; then
			rm -f "$BACKUP_TMP"
		else
			echo "[muse-hook] kept the existing $INSTRUCTION_FILE as $BACKUP_TMP before rendering the container instructions over it (it could not be linked to $BACKUP_FILE)." >&2
		fi
	fi
	# shellcheck disable=SC2016
	# envsubst needs literal ${VAR} names.
	envsubst '${AGENT_NAME} ${AGENT_AUTONOMY_FLAG} ${AGENT_CONFIG_DIR} ${AGENT_PEERS}' \
		<"$AGENT_TMPL" >"$INSTRUCTION_FILE"
	# Stamped only once the render is down: an epoch with no rules file would
	# tell the next start that a file the user makes in between is powbox's.
	echo "$IMAGE_EPOCH" >"$AGENT_CONFIG_DIR/.instruction-epoch"
}

if [ -f "$AGENT_TMPL" ]; then
	# The subshell is what releases the lock, however the render ends.
	(
		instruction_lock || exit 0
		render_instructions
	)
fi
