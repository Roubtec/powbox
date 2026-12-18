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
if [ -f "$AGENT_TMPL" ]; then
	IMAGE_EPOCH=$(cat "$AGENT_SEED_DIR/build-epoch" 2>/dev/null || echo 0)
	[[ "$IMAGE_EPOCH" =~ ^[0-9]+$ ]] || IMAGE_EPOCH=0
	VOLUME_EPOCH=$(cat "$AGENT_CONFIG_DIR/.instruction-epoch" 2>/dev/null || echo 0)
	[[ "$VOLUME_EPOCH" =~ ^[0-9]+$ ]] || VOLUME_EPOCH=0
	if [ "$IMAGE_EPOCH" -ge "$VOLUME_EPOCH" ]; then
		INSTRUCTION_FILE="$AGENT_CONFIG_DIR/${AGENT_INSTRUCTION_FILE:?}"
		# A rules file with no epoch beside it was not written by this hook: the
		# user made it (Muse's `/rules import` writes to this path) on a volume
		# that only ever served Muse as a reviewer. Keep it once, beside the
		# rendered file, instead of silently replacing it.
		if [ -f "$INSTRUCTION_FILE" ] && [ ! -e "$AGENT_CONFIG_DIR/.instruction-epoch" ] &&
			[ ! -e "$INSTRUCTION_FILE.pre-powbox.bak" ]; then
			cp -p "$INSTRUCTION_FILE" "$INSTRUCTION_FILE.pre-powbox.bak"
			echo "[muse-hook] kept the existing $INSTRUCTION_FILE as $INSTRUCTION_FILE.pre-powbox.bak before rendering the container instructions over it." >&2
		fi
		# shellcheck disable=SC2016
		# envsubst needs literal ${VAR} names.
		envsubst '${AGENT_NAME} ${AGENT_AUTONOMY_FLAG} ${AGENT_CONFIG_DIR} ${AGENT_PEERS}' \
			<"$AGENT_TMPL" >"$INSTRUCTION_FILE"
		echo "$IMAGE_EPOCH" >"$AGENT_CONFIG_DIR/.instruction-epoch"
	fi
fi
