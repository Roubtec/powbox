#!/usr/bin/env bash
# Hermetic tests for launching Muse Code as the primary agent through
# scripts/launch-agent.sh and its twin scripts/launch-agent.ps1 (the `cm`
# shortcut's path), driven end to end against a fake `docker`.
#
# Muse is an opt-in build input, so the image may not carry it. The fake docker
# answers `image inspect` for the powbox.muse.version label from a file, which
# holds the label value, or `absent` for a missing image, and for the
# powbox.muse.launchable label from a second file. A third file holds the state
# of the launch's container: `absent`, or the powbox.continue label of a stopped
# one, which `docker rm` turns back into `absent`.
#
# Pinned here:
# - an image whose label is `none`, empty or missing is refused before any
#   container is created, with the build command that adds Muse;
# - an image that bakes Muse but predates `cm` (no powbox.muse.launchable label)
#   is refused too, with the rebuild that keeps its Muse version choice;
# - an image that bakes Muse gets a muse-<project> container, PRIMARY_AGENT=muse
#   and the `muse --yolo` command;
# - a Muse container, and no other agent's, mounts its own agent-muse-<container>
#   volume over Muse's data directory, chowned to node by the volume-prep run;
# - --continue probes for a retained session with `muse export --last` and only
#   then resumes, because `muse resume --last` exits instead of starting fresh;
# - a self-hosted (--isolated) Muse instance gets the same volume;
# - `cm --continue` against a stopped container created without the flag
#   recreates the container, as it must to change the frozen command, and the
#   new one mounts the same session volume, so the session it resumes survives;
# - --shell opens zsh, and --exec stays Codex-only;
# - a missing image is left to the build/compose flow, as for the other agents;
# - the agent Dockerfile declares that label and creates the directory the
#   session volume mounts over.
#
# Whether the launched session works needs a rebuilt image and a Muse login and
# is not covered here. Without pwsh the PowerShell half reports an honest skip.
# shellcheck disable=SC2030,SC2031 # PATH is only ever changed inside subshells.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

pass=0
fail=0
skip=0
WORK_ROOT="$(mktemp -d)"
trap 'rm -rf "$WORK_ROOT"' EXIT

ok() {
	pass=$((pass + 1))
	printf '  ok   %s\n' "$1"
}

ko() {
	fail=$((fail + 1))
	printf '  FAIL %s\n' "$1"
	if [ "$#" -gt 1 ]; then
		printf '       %s\n' "${@:2}"
	fi
}

skipped() {
	skip=$((skip + 1))
	printf '  skip %s\n' "$1"
}

assert_eq() {
	if [ "$2" = "$3" ]; then
		ok "$1"
	else
		ko "$1" "expected: $3" "actual:   $2"
	fi
}

assert_contains() {
	if [[ "$2" == *"$3"* ]]; then
		ok "$1"
	else
		ko "$1" "expected to contain: $3" "actual: $2"
	fi
}

HAVE_PWSH=false
if command -v pwsh >/dev/null 2>&1; then
	HAVE_PWSH=true
fi

# PowerShell error records are colored and wrapped at the console width; strip
# both so a message can be matched as one line.
norm() {
	sed -e 's/\x1b\[[0-9;]*[A-Za-z]//g' | tr '\r\n' '  ' | sed -e 's/ *| */ /g' -e 's/  */ /g'
}

# A fixture checkout, so the real checkout's .powbox-egress never leaks in.
CHECKOUT="$WORK_ROOT/checkout"
mkdir -p "$CHECKOUT/scripts" "$CHECKOUT/docker/shared" "$WORK_ROOT/ws"
cp "${ROOT_DIR}/scripts/launch-agent.sh" "${ROOT_DIR}/scripts/launch-agent.ps1" "$CHECKOUT/scripts/"
cp "${ROOT_DIR}/docker/shared/egress-rules.sh" "$CHECKOUT/docker/shared/"
cp "${ROOT_DIR}"/compose*.yml "$CHECKOUT/"
WS="$(cd "$WORK_ROOT/ws" && pwd -P)"

FAKE_BIN="$WORK_ROOT/fake-bin"
mkdir -p "$FAKE_BIN"
cat >"$FAKE_BIN/docker" <<'SH'
#!/bin/sh
printf '%s\n' "$*" >>"$FAKE_LOG"
muse="$(cat "$FAKE_MUSE")"
launchable="$(cat "$FAKE_LAUNCHABLE")"
container="$(cat "$FAKE_CONTAINER")"
case "$1" in
rm) echo absent >"$FAKE_CONTAINER" ;;
container | inspect)
	if [ "$container" = absent ]; then
		case "$*" in
		*"--format"*) ;;
		*) exit 1 ;;
		esac
	else
		# A stopped container that differs from this launch in nothing but its
		# powbox.continue label.
		case "$*" in
		*State.Running*) echo false ;;
		*powbox.continue*) printf '%s\n' "$container" ;;
		*/home/node/.local/share/containers*) echo yes ;;
		esac
	fi
	;;
image)
	[ "$muse" != absent ] || exit 1
	case "$*" in
	*powbox.muse.version*) [ "$muse" = unlabeled ] && echo "<no value>" || printf '%s\n' "$muse" ;;
	*powbox.muse.launchable*) [ "$launchable" = unlabeled ] && echo "<no value>" || printf '%s\n' "$launchable" ;;
	*powbox.base.selfhosted*) echo 1 ;;
	esac
	;;
esac
exit 0
SH
chmod +x "$FAKE_BIN/docker"
FAKE_LOG="$WORK_ROOT/docker.log"
FAKE_MUSE="$WORK_ROOT/muse-label"
FAKE_LAUNCHABLE="$WORK_ROOT/muse-launchable-label"
FAKE_CONTAINER="$WORK_ROOT/container-state"
export FAKE_LOG FAKE_MUSE FAKE_LAUNCHABLE FAKE_CONTAINER
echo 1 >"$FAKE_LAUNCHABLE"
echo absent >"$FAKE_CONTAINER"

# launch <sh|ps1> <agent> <args...>: run the fixture checkout's launcher against
# the fake docker; leaves L_RC, L_OUT (normalized output) and L_LOG (docker
# calls). Bash-style flags are translated for the PowerShell launcher.
launch() {
	local which="$1" agent="$2"
	shift 2
	local -a args=("$@")
	: >"$FAKE_LOG"
	set +e
	if [ "$which" = sh ]; then
		L_OUT="$(PATH="$FAKE_BIN:$PATH" POWBOX_PODMAN=off \
			GIT_CONFIG_PATH="$WORK_ROOT/no-gitconfig" GH_HOST_CONFIG_DIR="$WORK_ROOT/no-gh" \
			bash "$CHECKOUT/scripts/launch-agent.sh" "$agent" "${args[@]}" </dev/null 2>&1)"
		L_RC=$?
	else
		local i
		for i in "${!args[@]}"; do
			case "${args[$i]}" in
			--continue) args[i]=-Continue ;;
			--shell) args[i]=-Shell ;;
			--exec) args[i]=-Exec ;;
			--isolated) args[i]=-Isolated ;;
			--name) args[i]=-Name ;;
			esac
		done
		L_OUT="$(PATH="$FAKE_BIN:$PATH" POWBOX_PODMAN=off \
			GIT_CONFIG_PATH="$WORK_ROOT/no-gitconfig" GH_HOST_CONFIG_DIR="$WORK_ROOT/no-gh" \
			pwsh -NoProfile -NonInteractive -File "$CHECKOUT/scripts/launch-agent.ps1" "$agent" "${args[@]}" </dev/null 2>&1)"
		L_RC=$?
	fi
	set -e
	L_OUT="$(printf '%s' "$L_OUT" | norm)"
	L_LOG="$(cat "$FAKE_LOG")"
}

# The agent's own `compose ... run ... --name` call (not a volume-prep run).
agent_run() {
	printf '%s\n' "$L_LOG" | grep -E '^compose .* run .*--name ' || true
}

# What follows the compose service name `agent` in that call: the container's CMD.
agent_cmd() {
	agent_run | sed -n 's/^.* agent \(.*\)$/\1/p'
}

# The volume-prep run that precedes it (a root shell, no --name).
prep_run() {
	printf '%s\n' "$L_LOG" | grep -E '^compose .* run .*--user root ' || true
}

# The session volume mounted over Muse's data directory in the agent's run.
muse_data_mount() {
	agent_run | grep -oE 'agent-muse-[^ :]+:/home/node/\.local/share/muse( |$)' | tr -d ' ' || true
}

# shellcheck disable=SC2016 # the launcher passes this text to the container unexpanded
RESUME_PROBE='muse export --last --out "$probe/session.json" </dev/null >/dev/null 2>&1; then rm -rf "$probe"; exec muse resume --last --yolo; else rm -rf "$probe"; exec muse --yolo; fi'

run_cases() {
	local which="$1" label
	[ "$which" = sh ] && label="launch-agent.sh" || label="launch-agent.ps1"
	echo "Test: $label launches Muse as the primary agent"

	local value
	for value in none "" unlabeled; do
		printf '%s\n' "$value" >"$FAKE_MUSE"
		launch "$which" muse "$WS"
		assert_eq "[$label] an image with the muse label '${value}' is refused" "$L_RC" 1
		assert_contains "[$label] ...saying the image carries no Muse Code" "$L_OUT" "carries no Muse Code"
		assert_contains "[$label] ...and how to add it" "$L_OUT" "muse-version latest"
		assert_eq "[$label] ...before any container is created" "$(agent_run)" ""
	done

	echo "1.5.0-R11039.1" >"$FAKE_MUSE"
	echo unlabeled >"$FAKE_LAUNCHABLE"
	launch "$which" muse "$WS"
	assert_eq "[$label] an image that bakes Muse but predates cm is refused" "$L_RC" 1
	assert_contains "[$label] ...as carrying Muse for reviews only" "$L_OUT" "as a peer reviewer only"
	assert_contains "[$label] ...with the rebuild that fixes it" "$L_OUT" "Rebuild the agent image"
	assert_eq "[$label] ...before any container is created" "$(agent_run)" ""
	echo 1 >"$FAKE_LAUNCHABLE"

	launch "$which" muse "$WS"
	assert_eq "[$label] an image that bakes Muse launches" "$L_RC" 0
	assert_contains "[$label] the container is named for the agent" "$(agent_run)" " --name muse-ws-"
	assert_contains "[$label] the entrypoint is told Muse is primary" "$(agent_run)" "PRIMARY_AGENT=muse"
	assert_eq "[$label] the command is muse with full autonomy" "$(agent_cmd)" "muse --yolo"
	local container volume
	container="$(agent_run | sed -n 's/^.* --name \(muse-ws-[^ ]*\) .*$/\1/p')"
	volume="agent-muse-${container}:/home/node/.local/share/muse"
	assert_eq "[$label] Muse's data directory is on the container's own volume" "$(muse_data_mount)" "$volume"
	assert_contains "[$label] the prep run mounts that volume" "$(prep_run)" "agent-muse-${container}:/mnt/muse-data"
	assert_contains "[$label] ...and hands it to node" "$(prep_run)" "chown node:node /mnt/muse-data "

	launch "$which" muse "$WS" --continue
	assert_eq "[$label] --continue launches" "$L_RC" 0
	assert_contains "[$label] --continue probes for a retained session before resuming" "$(agent_cmd)" "$RESUME_PROBE"
	assert_contains "[$label] --continue runs the probe through sh -c" "$(agent_cmd)" "sh -c "

	echo false >"$FAKE_CONTAINER"
	launch "$which" muse "$WS"
	assert_eq "[$label] a stopped container created with the same flag is reused" "$L_RC" 0
	assert_contains "[$label] ...by starting it" "$L_LOG" "start -ai $container"
	assert_eq "[$label] ...without creating another" "$(agent_run)" ""

	launch "$which" muse "$WS" --continue
	assert_eq "[$label] --continue against a container created without it launches" "$L_RC" 0
	assert_contains "[$label] ...recreating the container for the new command" "$L_OUT" "Continue flag changed"
	assert_contains "[$label] ...which removes the old one" "$L_LOG" "rm $container"
	assert_eq "[$label] ...and mounts the same session volume in the new one" "$(muse_data_mount)" "$volume"
	assert_contains "[$label] ...where the resume probe then looks" "$(agent_cmd)" "$RESUME_PROBE"
	echo absent >"$FAKE_CONTAINER"

	launch "$which" muse --isolated owner/repo --name sessions
	assert_eq "[$label] a self-hosted Muse instance launches" "$L_RC" 0
	container="$(agent_run | sed -n 's/^.* --name \(muse-[^ ]*\) .*$/\1/p')"
	assert_eq "[$label] ...with its own session volume" "$(muse_data_mount)" "agent-muse-${container}:/home/node/.local/share/muse"
	assert_contains "[$label] ...which its prep run mounts" "$(prep_run)" "agent-muse-${container}:/mnt/muse-data"
	assert_contains "[$label] ...and hands to node" "$(prep_run)" "&& chown node:node /mnt/muse-data"

	launch "$which" muse "$WS" --shell
	assert_eq "[$label] --shell opens a plain zsh" "$(agent_cmd)" "zsh"

	launch "$which" muse "$WS" --exec "do something"
	assert_eq "[$label] --exec is refused for muse" "$L_RC" 1
	assert_contains "[$label] ...as Codex-only" "$L_OUT" "only supported for codex"

	echo absent >"$FAKE_MUSE"
	launch "$which" muse "$WS"
	assert_eq "[$label] a missing image is not mistaken for one without Muse" "$L_RC" 0
	assert_eq "[$label] ...and the launch goes on to compose" "$(agent_cmd)" "muse --yolo"

	echo none >"$FAKE_MUSE"
	launch "$which" claude "$WS"
	assert_eq "[$label] the other agents never consult the muse label" "$L_RC" 0
	if grep -q 'powbox.muse' <<<"$L_LOG"; then
		ko "[$label] a claude launch inspected the muse labels"
	else
		ok "[$label] a claude launch leaves the muse labels alone"
	fi
	if grep -q 'agent-muse-' <<<"$L_LOG"; then
		ko "[$label] a claude launch mounted a Muse session volume"
	else
		ok "[$label] a claude launch mounts no Muse session volume"
	fi
}

# The launchers and the image meet in two places that no launch against a fake
# docker exercises: the label the guard reads, and the directory the session
# volume is mounted over, which must exist in the image for a fresh volume to
# start out owned by node.
echo "Test: the agent image provides what a Muse launch relies on"
AGENT_DOCKERFILE="${ROOT_DIR}/docker/agent/Dockerfile"
if grep -Eq '^[[:space:]]+powbox\.muse\.launchable="1"' "$AGENT_DOCKERFILE"; then
	ok "the agent Dockerfile declares the powbox.muse.launchable label"
else
	ko "the agent Dockerfile declares the powbox.muse.launchable label"
fi
if grep -Eq 'mkdir -p /home/node/\.local/share/muse$' "$AGENT_DOCKERFILE"; then
	ok "the agent Dockerfile creates Muse's data directory"
else
	ko "the agent Dockerfile creates Muse's data directory"
fi

run_cases sh
if [ "$HAVE_PWSH" = true ]; then
	run_cases ps1
else
	skipped "pwsh unavailable - launch-agent.ps1 muse cases not run"
fi

echo ""
echo "launcher-muse tests: $pass passed, $fail failed, $skip skipped"
if [ "$fail" -gt 0 ]; then
	exit 1
fi
