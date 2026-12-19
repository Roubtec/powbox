#!/usr/bin/env bash
set -euo pipefail

# Unified entrypoint for the multi-agent image. The Claude and Codex binaries
# are always present, an optional agent's where the build opted in;
# PRIMARY_AGENT selects which one this container runs. Every agent is seeded at
# startup so a non-primary agent can be invoked in-container (delegated reviews,
# etc.) with its config, skills, and instruction file already in place.
#
# The non-primary agents are seeded here directly. The primary agent's env is
# exported and handed to entrypoint-core.sh, which runs its setup hook (so the
# hook is not run twice) alongside firewall/git/shadow setup before execing the
# CMD. See docs/unified-agent-image.md.

# Every agent the image always carries. Adding a harness = extend agent_env
# (and the registry comment in the Dockerfile / docs) and add it here, or to
# OPTIONAL_AGENTS when its binary is an opt-in build input.
ALL_AGENTS="claude codex"

# Agents whose binary is baked only when the build opts in (Muse Code:
# MUSE_VERSION). Where the binary is on PATH such an agent is a full member:
# seeded at startup, a valid PRIMARY_AGENT and listed as a peer. Where it is
# not, it is skipped everywhere, so an image built without it behaves exactly
# as if the agent did not exist.
OPTIONAL_AGENTS="muse"

# Agents that are also opt-in build inputs but can only be CALLED, never
# launched (the Antigravity CLI: AGY_VERSION). Where the binary is on PATH such
# an agent is listed among the peers in every instruction file and nothing
# else: it has no setup hook and no seed directory, and it is not a valid
# PRIMARY_AGENT, because no launcher starts it.
PEER_ONLY_AGENTS="agy"

# The agents this image can actually run.
ACTIVE_AGENTS="$ALL_AGENTS"
for agent in $OPTIONAL_AGENTS; do
	if command -v "$agent" >/dev/null 2>&1; then
		ACTIVE_AGENTS="$ACTIVE_AGENTS $agent"
	fi
done

# The agents this image can call as a peer: the ones it can run, then the
# peer-only ones it carries.
PEER_AGENTS="$ACTIVE_AGENTS"
for agent in $PEER_ONLY_AGENTS; do
	if command -v "$agent" >/dev/null 2>&1; then
		PEER_AGENTS="$PEER_AGENTS $agent"
	fi
done

PRIMARY_AGENT="${PRIMARY_AGENT:-claude}"
case " $ACTIVE_AGENTS " in
*" $PRIMARY_AGENT "*) ;;
*)
	case " $OPTIONAL_AGENTS $PEER_ONLY_AGENTS " in
	*" $PRIMARY_AGENT "*)
		case " $PEER_AGENTS " in
		*" $PRIMARY_AGENT "*)
			echo "entrypoint-agent: PRIMARY_AGENT '$PRIMARY_AGENT' can be called as a peer but not launched; falling back to claude." >&2
			;;
		*)
			echo "entrypoint-agent: PRIMARY_AGENT '$PRIMARY_AGENT' is not baked into this image; falling back to claude." >&2
			;;
		esac
		;;
	*)
		echo "entrypoint-agent: unknown PRIMARY_AGENT '$PRIMARY_AGENT'; falling back to claude." >&2
		;;
	esac
	PRIMARY_AGENT="claude"
	;;
esac
export PRIMARY_AGENT

# Populate the AGENT_* variables for the named agent. AGENT_BINARY, AGENT_LABEL,
# and AGENT_ONESHOT feed the peer list rendered into each agent's instruction
# file; AGENT_ONESHOT is a Markdown fragment describing the peer's
# non-interactive one-shot invocation for fire-and-collect sub-tasks. Reviews go
# through peer-review-run, which the shared template names, so a fragment keeps
# only what a raw launch needs. Every form ends in `< /dev/null` so it is safe to
# background as printed: `codex exec` reads a piped stdin into its prompt and
# never starts while that stdin stays open, and `claude -p` waits on it first.
agent_env() {
	case "$1" in
	claude)
		AGENT_CONFIG_DIR="${CLAUDE_CONFIG_DIR:-/home/node/.claude}"
		AGENT_SETUP_HOOK="/usr/local/bin/entrypoint-claude-hook.sh"
		AGENT_SEED_DIR="/home/node/.agent-container/claude"
		AGENT_NAME="Claude"
		AGENT_BINARY="claude"
		AGENT_AUTONOMY_FLAG="--dangerously-skip-permissions"
		AGENT_INSTRUCTION_FILE="CLAUDE.md"
		AGENT_LABEL="Claude Code (Anthropic)"
		# shellcheck disable=SC2016
		AGENT_ONESHOT='One-shot: `claude -p "<prompt>" < /dev/null` prints the final answer on stdout (`--output-format json` for machine-readable output; `--model <alias>` / `--effort <level>` to pick strength). Print mode permits reads but denies Bash/Edit by default; add `--dangerously-skip-permissions` only when the sub-task must run commands or write.'
		;;
	codex)
		AGENT_CONFIG_DIR="${CODEX_CONFIG_DIR:-/home/node/.codex}"
		AGENT_SETUP_HOOK="/usr/local/bin/entrypoint-codex-hook.sh"
		AGENT_SEED_DIR="/home/node/.agent-container/codex"
		AGENT_NAME="Codex"
		AGENT_BINARY="codex"
		AGENT_AUTONOMY_FLAG="--dangerously-bypass-approvals-and-sandbox"
		AGENT_INSTRUCTION_FILE="AGENTS.md"
		AGENT_LABEL="Codex (OpenAI)"
		# shellcheck disable=SC2016
		AGENT_ONESHOT='One-shot: `codex exec --sandbox read-only -o <file> "<prompt>" < /dev/null` for read-only work; that sandbox has no network, so put anything the sub-task needs from the network into the prompt; use `codex exec --dangerously-bypass-approvals-and-sandbox` in place of `--sandbox read-only` only when the sub-task must write. `-m <model>` / `-c model_reasoning_effort=<level>` pick strength. Preflight with `codex login status` (non-zero exit = not logged in) — an unauthenticated `codex exec` burns ~30s of retries before failing.'
		;;
	muse)
		# The config directory is the muse-config volume's mount point
		# (compose.agent.yml), which is also where Muse keeps its user-level
		# rules file, AGENTS.md.
		AGENT_CONFIG_DIR="${XDG_CONFIG_HOME:-/home/node/.config}/muse"
		AGENT_SETUP_HOOK="/usr/local/bin/entrypoint-muse-hook.sh"
		AGENT_SEED_DIR="/home/node/.agent-container/muse"
		AGENT_NAME="Muse"
		AGENT_BINARY="muse"
		AGENT_AUTONOMY_FLAG="--yolo"
		AGENT_INSTRUCTION_FILE="AGENTS.md"
		AGENT_LABEL="Muse Code (Meta) — optional; use it only when it is logged in"
		# shellcheck disable=SC2016
		AGENT_ONESHOT='One-shot: `muse exec --prompt-file <file> --disable-write --no-foreign-personal-context < /dev/null` prints only the final answer on stdout. `--disable-write` withholds the file-writing tools and tells the model the session is read-only, while the shell stays available for `git show` and the like — without it a headless run writes to the checkout unprompted. It is an instruction, not an enforced sandbox, so a prompt should still say the checkout is shared with other agents and that builds, tests and file changes are out of scope. `--no-foreign-personal-context` stops it loading your own personal rules and skills. Preflight with `muse usage` (non-zero exit = not logged in; otherwise it prints the plan tier and remaining allowance), but a successful `muse usage` does not prove models are served: a run that reports `model catalog has no visible models` means this login gets no models from this network, so treat Muse as unavailable and do not retry with another model. Contributor mode follows the saved Muse setting; pass `--contributor-mode on|off` only when the user asked for a per-run override.'
		;;
	agy)
		# Peer-only: no hook and no seed directory. ~/.gemini is the
		# gemini-config volume's mount point (compose.agent.yml).
		AGENT_CONFIG_DIR="/home/node/.gemini"
		AGENT_SETUP_HOOK=""
		AGENT_SEED_DIR=""
		AGENT_NAME="Antigravity"
		AGENT_BINARY="agy"
		AGENT_AUTONOMY_FLAG="--dangerously-skip-permissions"
		AGENT_INSTRUCTION_FILE="AGENTS.md"
		AGENT_LABEL="Antigravity CLI (Google) — optional; use it only when it is signed in"
		# shellcheck disable=SC2016
		AGENT_ONESHOT='One-shot: `agy -p <prompt> --output-format json --no-server < /dev/null` prints one JSON object whose `response` is the answer when its `status` is `SUCCESS` (leave out `--output-format json` for plain text). `-p` takes the prompt as its own value, so keep it well under 128 KB. That raw form is not read-only, with or without `--dangerously-skip-permissions`: Google documents that a headless run with no mode set picks `auto` where it can, which edits workspace files and runs the commands it judges safe, and the flag only adds approval of everything else. For a review use `peer-review-run --provider agy`: it passes `--dangerously-skip-permissions` where the CLI has it, so that no approval ends the run, and its settings file carries rules against the file-writing tool, MCP tools and the URL tools (not yet seen to hold under that flag) and leaves the shell open, so the prompt must say that file changes are out of scope. `--model <slug>` / `--effort <level>` pick strength (`agy models` lists the slugs). Preflight with `agy login --status` (non-zero exit = no usable credential), because a signed-out `agy -p` with its stdin on `/dev/null` waits a minute for a sign-in before it fails. Do not run `agy install` or `agy update`. Signed in, it has so far managed only small reviews through `peer-review-run`, so check its results with care, and check `agy usage` first: about 25 short runs spent what was left of the weekly allowance of a small plan.'
		;;
	*)
		echo "entrypoint-agent: unknown agent '$1'" >&2
		return 1
		;;
	esac
}

# Render the Markdown bullet list of peer agents (every agent this image can
# call except $1) that the instruction template substitutes via ${AGENT_PEERS}.
peer_list() {
	local self="$1" other
	for other in $PEER_AGENTS; do
		[ "$other" = "$self" ] && continue
		(
			agent_env "$other" || exit 0
			# Backticks here are literal Markdown for the instruction file, not a
			# command substitution; the %s placeholders carry the real values.
			# shellcheck disable=SC2016
			printf -- '- `%s %s` — %s\n  %s\n' "$AGENT_BINARY" "$AGENT_AUTONOMY_FLAG" "$AGENT_LABEL" "$AGENT_ONESHOT"
		)
	done
}

# Export everything a setup hook (and the instruction template) needs for $1.
export_agent_env() {
	agent_env "$1" || return 1
	AGENT_PEERS="$(peer_list "$1")"
	export AGENT_CONFIG_DIR AGENT_SETUP_HOOK AGENT_SEED_DIR \
		AGENT_NAME AGENT_BINARY AGENT_AUTONOMY_FLAG \
		AGENT_INSTRUCTION_FILE AGENT_LABEL AGENT_ONESHOT AGENT_PEERS
}

# Seed every non-primary agent now. Hooks are idempotent and epoch-gated, and
# each writes only into its own config dir, so this never clobbers the primary.
for agent in $ACTIVE_AGENTS; do
	[ "$agent" = "$PRIMARY_AGENT" ] && continue
	export_agent_env "$agent" || continue
	mkdir -p "$AGENT_CONFIG_DIR"
	if [ -x "$AGENT_SETUP_HOOK" ]; then
		"$AGENT_SETUP_HOOK" || echo "entrypoint-agent: seeding $agent failed; continuing." >&2
	fi
done

# Configure the primary agent and hand off to the shared core entrypoint, which
# runs its setup hook plus firewall/git/shadow setup and finally execs the CMD.
export_agent_env "$PRIMARY_AGENT"

# Bypass mode still prompts for some `rm` commands (critical paths, and the
# "Dangerous rm operation not ruled out" class), and an unattended session waits
# on such a prompt indefinitely; this variable lifts both. Claude Code reads it
# only from the launch environment, never from a settings `env` block, so it
# cannot be seeded into the shared claude-config volume and has to be set here.
# A value already in the container's environment is left alone. Any
# PermissionRequest hook, an ask/deny rule on Bash, Edit or Read, a PreToolUse
# hook answering "ask", or either block*OutsideWorkingDirectories setting makes
# it inert; scripts/test-rm-prompt-bypass.sh keeps those out of the seed. So
# does an unanswered Windows policy read on a kernel Claude Code takes for WSL,
# such as Docker Desktop's, which the image's reg.exe stub answers
# (docker/shared/wsl-reg-stub.sh).
#
# The same variable also lifts Claude in Chrome's safeguards (auto mode's check,
# the permission prompt, the extension's site permissions) for any Chrome linked
# to the account, which reaches outside the container. So Claude in Chrome
# defaults off here: CLAUDE_CODE_ENABLE_CFC=0 is the only off switch every
# `claude` started through this entrypoint sees, including one typed in a
# --shell session, since --no-chrome would bind only the image CMD and the
# "Enabled by default" setting lives in Claude Code's lock-guarded .claude.json on
# the shared volume. Claude Code ranks --chrome above the variable, so
# `claude --chrome` still turns it on for one session (Claude Code 2.1.332).
if [ "$PRIMARY_AGENT" = claude ]; then
	export CLAUDE_CODE_EVEN_MORE_DANGEROUSLY_SKIP_PERMISSIONS="${CLAUDE_CODE_EVEN_MORE_DANGEROUSLY_SKIP_PERMISSIONS-1}"
	export CLAUDE_CODE_ENABLE_CFC="${CLAUDE_CODE_ENABLE_CFC-0}"
fi

exec /usr/local/bin/entrypoint-core.sh "$@"
