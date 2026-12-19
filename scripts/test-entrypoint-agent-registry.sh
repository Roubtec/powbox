#!/usr/bin/env bash
# Unit tests for the agent registry in entrypoint-agent.sh and for the Muse
# setup hook, in two groups:
#
#   1. the registry. Claude and Codex are always present. Muse Code is baked
#      only when the build opts in, and where its binary is on PATH it is a full
#      member: seeded at startup when it is not the primary, a valid
#      PRIMARY_AGENT, and listed as a peer. Where the binary is absent it is
#      skipped everywhere, and PRIMARY_AGENT=muse falls back to claude saying
#      that the image does not bake it.
#   2. entrypoint-muse-hook.sh renders the container instruction file to Muse's
#      user-level rules file on the build-epoch gate, keeps a rules file the
#      user made before powbox ever wrote one, and holds a lock on the shared
#      config volume while it does both.
#
# Group 1 runs a copy of the entrypoint whose /usr/local/bin/ references point at
# a stub dir: fake setup hooks that record the environment they ran with and a
# fake entrypoint-core.sh that records what it was exec'd with. PATH is rebuilt
# without any directory that holds a real `muse`, so the result does not depend
# on whether the image running the suite bakes Muse.
#
# Whether a real Muse session picks the rendered file up needs a logged-in
# session in a rebuilt image and is not covered here.
#
# Usage: scripts/test-entrypoint-agent-registry.sh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_DIR="$SCRIPT_DIR/.."
ENTRYPOINT="$REPO_DIR/docker/shared/entrypoint-agent.sh"
MUSE_HOOK="$REPO_DIR/docker/shared/entrypoint-muse-hook.sh"

for f in "$ENTRYPOINT" "$MUSE_HOOK"; do
	if [ ! -f "$f" ]; then
		echo "FATAL: not found: $f" >&2
		exit 1
	fi
done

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
is() {
	if [ "$2" = "$3" ]; then
		ok "$1"
	else
		ko "$1: expected '$3', got '$2'"
	fi
}

WORK_ROOT="$(mktemp -d)"
WORK_ROOT="$(realpath "$WORK_ROOT")"
trap 'rm -rf "$WORK_ROOT"' EXIT

# The stub dir is spliced into the entrypoint's shell text, including one
# unquoted `exec` word, so the path must need no quoting at all.
case "$WORK_ROOT" in
*[!A-Za-z0-9/._-]*)
	echo "FATAL: the temporary directory '$WORK_ROOT' contains characters this suite cannot splice into shell text unquoted; set TMPDIR to a plain path." >&2
	exit 1
	;;
esac

# --- Group 1: the registry ----------------------------------------------------
echo "Group 1: the agent registry (entrypoint: $ENTRYPOINT)"

STUB="$WORK_ROOT/stub-bin"
MUSE_BIN="$WORK_ROOT/muse-bin"
AGY_BIN="$WORK_ROOT/agy-bin"
mkdir -p "$STUB" "$MUSE_BIN" "$AGY_BIN"

# A setup hook stand-in: appends one line naming the agent it was run for and
# what the registry exported for it.
for agent in claude codex muse; do
	cat >"$STUB/entrypoint-$agent-hook.sh" <<'EOF'
#!/usr/bin/env bash
printf 'hook=%s|config=%s|seed=%s|file=%s|flag=%s\n' "$AGENT_BINARY" "$AGENT_CONFIG_DIR" "$AGENT_SEED_DIR" \
	"$AGENT_INSTRUCTION_FILE" "$AGENT_AUTONOMY_FLAG" >>"$REGISTRY_TEST_OUT"
EOF
	chmod +x "$STUB/entrypoint-$agent-hook.sh"
done

cat >"$STUB/entrypoint-core.sh" <<'EOF'
#!/usr/bin/env bash
{
	printf 'primary=%s\n' "${PRIMARY_AGENT:-}"
	printf 'core-hook=%s\n' "${AGENT_SETUP_HOOK:-}"
	printf 'core-config=%s\n' "${AGENT_CONFIG_DIR:-}"
	printf 'core-seed=%s\n' "${AGENT_SEED_DIR:-}"
	printf 'core-file=%s\n' "${AGENT_INSTRUCTION_FILE:-}"
	printf 'core-flag=%s\n' "${AGENT_AUTONOMY_FLAG:-}"
	printf 'argv=%s\n' "$*"
	printf '%s\n' "${AGENT_PEERS:-}" | sed -n 's/^- `\([a-z]*\) .*/peer=\1/p'
} >>"$REGISTRY_TEST_OUT"
EOF
chmod +x "$STUB/entrypoint-core.sh"

printf '#!/bin/sh\nexit 0\n' >"$MUSE_BIN/muse"
chmod +x "$MUSE_BIN/muse"
printf '#!/bin/sh\nexit 0\n' >"$AGY_BIN/agy"
chmod +x "$AGY_BIN/agy"

SUT="$WORK_ROOT/entrypoint-agent.sh"
: >"$SUT"
while IFS= read -r line || [ -n "$line" ]; do
	printf '%s\n' "${line//\/usr\/local\/bin\//"$STUB/"}" >>"$SUT"
done <"$ENTRYPOINT"
if grep -q '/usr/local/bin/' "$SUT"; then
	echo "FATAL: a /usr/local/bin/ reference survived relocation; refusing to run an entrypoint that could reach the real hooks." >&2
	exit 1
fi

# PATH without any directory that carries a real muse or agy.
CLEAN_PATH=""
IFS=: read -r -a path_dirs <<<"$PATH"
for dir in "${path_dirs[@]}"; do
	[ -n "$dir" ] || continue
	[ -x "$dir/muse" ] && continue
	[ -x "$dir/agy" ] && continue
	CLEAN_PATH="${CLEAN_PATH:+$CLEAN_PATH:}$dir"
done
if ! PATH="$CLEAN_PATH" command -v bash >/dev/null 2>&1; then
	echo "FATAL: no bash on PATH once the directories holding muse are left out ($CLEAN_PATH)." >&2
	exit 1
fi

OUT=""
ERR=""
# run <with-muse|without-muse|with-agy|with-both> <env assignment>... -- <cmd>...
run() {
	local path="$CLEAN_PATH"
	case "$1" in
	with-muse) path="$MUSE_BIN:$CLEAN_PATH" ;;
	with-agy) path="$AGY_BIN:$CLEAN_PATH" ;;
	with-both) path="$MUSE_BIN:$AGY_BIN:$CLEAN_PATH" ;;
	esac
	shift
	local envs=()
	while [ "$1" != "--" ]; do
		envs+=("$1")
		shift
	done
	shift
	OUT="$WORK_ROOT/out.$pass.$fail"
	ERR="$OUT.err"
	rm -f "$OUT" "$ERR"
	env -u PRIMARY_AGENT -u CLAUDE_CODE_EVEN_MORE_DANGEROUSLY_SKIP_PERMISSIONS -u CLAUDE_CODE_ENABLE_CFC \
		PATH="$path" \
		CLAUDE_CONFIG_DIR="$WORK_ROOT/claude-config" \
		CODEX_CONFIG_DIR="$WORK_ROOT/codex-config" \
		XDG_CONFIG_HOME="$WORK_ROOT/xdg-config" \
		REGISTRY_TEST_OUT="$OUT" \
		"${envs[@]}" bash "$SUT" "$@" </dev/null >/dev/null 2>"$ERR"
}
field() { sed -n "s/^$1=//p" "$OUT" | tr '\n' ' ' | sed 's/ $//'; }

if run without-muse PRIMARY_AGENT=claude -- claude --dangerously-skip-permissions; then
	is "no muse baked, claude primary: codex alone is seeded" "$(field hook | cut -d'|' -f1)" "codex"
	is "no muse baked, claude primary: codex is the only peer" "$(field peer)" "codex"
else
	ko "no muse baked, claude primary: the entrypoint exited non-zero"
fi

if run without-muse PRIMARY_AGENT=muse -- muse --yolo; then
	is "no muse baked, muse asked for: falls back to claude" "$(field primary)" "claude"
	is "no muse baked, muse asked for: claude's hook goes to the core" "$(field core-hook)" "$STUB/entrypoint-claude-hook.sh"
	if grep -q "PRIMARY_AGENT 'muse' is not baked into this image" "$ERR"; then
		ok "no muse baked, muse asked for: the fallback says the image does not bake it"
	else
		ko "no muse baked, muse asked for: expected the not-baked message, got: $(cat "$ERR")"
	fi
	is "no muse baked, muse asked for: the muse hook never runs" "$(field hook | cut -d'|' -f1)" "codex"
else
	ko "no muse baked, muse asked for: the entrypoint exited non-zero"
fi

if run without-muse PRIMARY_AGENT=bogus -- claude; then
	is "an unknown agent falls back to claude" "$(field primary)" "claude"
	if grep -q "unknown PRIMARY_AGENT 'bogus'" "$ERR"; then
		ok "an unknown agent is called unknown, not unbaked"
	else
		ko "an unknown agent: expected the unknown-agent message, got: $(cat "$ERR")"
	fi
else
	ko "an unknown agent: the entrypoint exited non-zero"
fi

if run with-muse PRIMARY_AGENT=muse -- muse --yolo; then
	is "muse baked, muse primary: stays muse" "$(field primary)" "muse"
	is "muse baked, muse primary: the CMD reaches the core unchanged" "$(field argv)" "muse --yolo"
	is "muse baked, muse primary: its hook goes to the core" "$(field core-hook)" "$STUB/entrypoint-muse-hook.sh"
	is "muse baked, muse primary: config dir is the muse-config mount" "$(field core-config)" "$WORK_ROOT/xdg-config/muse"
	is "muse baked, muse primary: seed dir" "$(field core-seed)" "/home/node/.agent-container/muse"
	is "muse baked, muse primary: instruction file" "$(field core-file)" "AGENTS.md"
	is "muse baked, muse primary: autonomy flag" "$(field core-flag)" "--yolo"
	is "muse baked, muse primary: the other two are seeded, muse is left to the core" \
		"$(sed -n 's/^hook=\([a-z]*\)|.*/\1/p' "$OUT" | tr '\n' ' ' | sed 's/ $//')" "claude codex"
	is "muse baked, muse primary: its peers are the other two" "$(field peer)" "claude codex"
	if [ -d "$WORK_ROOT/xdg-config/muse" ]; then
		ko "muse baked, muse primary: the entrypoint created the primary's config dir itself (the core does that)"
	else
		ok "muse baked, muse primary: the primary's config dir is left to the core"
	fi
else
	ko "muse baked, muse primary: the entrypoint exited non-zero ($(cat "$ERR"))"
fi

if run with-muse PRIMARY_AGENT=claude -- claude --dangerously-skip-permissions; then
	is "muse baked, claude primary: codex and muse are seeded" \
		"$(sed -n 's/^hook=\([a-z]*\)|.*/\1/p' "$OUT" | tr '\n' ' ' | sed 's/ $//')" "codex muse"
	is "muse baked, claude primary: the muse hook gets muse's registry values" \
		"$(grep '^hook=muse|' "$OUT")" \
		"hook=muse|config=$WORK_ROOT/xdg-config/muse|seed=/home/node/.agent-container/muse|file=AGENTS.md|flag=--yolo"
	is "muse baked, claude primary: muse is listed as a peer" "$(field peer)" "codex muse"
else
	ko "muse baked, claude primary: the entrypoint exited non-zero ($(cat "$ERR"))"
fi

if run with-muse PRIMARY_AGENT=codex -- codex; then
	is "muse baked, codex primary: claude and muse are peers" "$(field peer)" "claude muse"
else
	ko "muse baked, codex primary: the entrypoint exited non-zero ($(cat "$ERR"))"
fi

# The Antigravity CLI is peer-only: listed where its binary is baked, never
# seeded (it has no hook) and never the primary agent.
if run with-agy PRIMARY_AGENT=claude -- claude --dangerously-skip-permissions; then
	is "agy baked, claude primary: agy is listed as a peer" "$(field peer)" "codex agy"
	is "agy baked, claude primary: codex alone is seeded" "$(field hook | cut -d'|' -f1)" "codex"
	if grep -q agy "$ERR"; then
		ko "agy baked, claude primary: the entrypoint reported something about agy: $(cat "$ERR")"
	else
		ok "agy baked, claude primary: nothing is reported for agy"
	fi
else
	ko "agy baked, claude primary: the entrypoint exited non-zero ($(cat "$ERR"))"
fi

if run with-agy PRIMARY_AGENT=agy -- agy --dangerously-skip-permissions; then
	is "agy baked, agy asked for: falls back to claude" "$(field primary)" "claude"
	if grep -q "PRIMARY_AGENT 'agy' can be called as a peer but not launched" "$ERR"; then
		ok "agy baked, agy asked for: the fallback says it is peer-only"
	else
		ko "agy baked, agy asked for: expected the peer-only message, got: $(cat "$ERR")"
	fi
	is "agy baked, agy asked for: agy stays a peer of the fallback" "$(field peer)" "codex agy"
else
	ko "agy baked, agy asked for: the entrypoint exited non-zero"
fi

if run without-muse PRIMARY_AGENT=agy -- agy; then
	is "no agy baked, agy asked for: falls back to claude" "$(field primary)" "claude"
	is "no agy baked, agy asked for: agy is not a peer" "$(field peer)" "codex"
	if grep -q "PRIMARY_AGENT 'agy' is not baked into this image" "$ERR" && ! grep -q "can be called as a peer" "$ERR"; then
		ok "no agy baked, agy asked for: the fallback says it is not baked, not that it can be called"
	else
		ko "no agy baked, agy asked for: expected the not-baked message alone, got: $(cat "$ERR")"
	fi
else
	ko "no agy baked, agy asked for: the entrypoint exited non-zero"
fi

if run with-both PRIMARY_AGENT=muse -- muse --yolo; then
	is "muse and agy baked, muse primary: the peers are the other two and agy" "$(field peer)" "claude codex agy"
	is "muse and agy baked, muse primary: only the launchable agents are seeded" \
		"$(sed -n 's/^hook=\([a-z]*\)|.*/\1/p' "$OUT" | tr '\n' ' ' | sed 's/ $//')" "claude codex"
else
	ko "muse and agy baked, muse primary: the entrypoint exited non-zero ($(cat "$ERR"))"
fi

# --- Group 2: the Muse hook ---------------------------------------------------
echo "Group 2: the Muse setup hook ($MUSE_HOOK)"

if ! command -v envsubst >/dev/null 2>&1; then
	echo "  skip envsubst is not installed: the hook's render runs in the image"
else
	SEED="$WORK_ROOT/seed"
	CFG="$WORK_ROOT/muse-config"
	mkdir -p "$SEED"
	# shellcheck disable=SC2016  # literal template placeholders
	printf '%s\n' 'name=${AGENT_NAME} flag=${AGENT_AUTONOMY_FLAG} dir=${AGENT_CONFIG_DIR}' 'peers:' '${AGENT_PEERS}' 'left alone: $HOME ${PATH}' >"$SEED/agent.md.tmpl"

	# hook <epoch>: run the hook against $CFG with the image epoch set to <epoch>.
	# HOOK_PATH, where set, goes ahead of PATH for that run.
	hook() {
		echo "$1" >"$SEED/build-epoch"
		PATH="${HOOK_PATH:+$HOOK_PATH:}$PATH" \
			AGENT_CONFIG_DIR="$CFG" AGENT_SEED_DIR="$SEED" AGENT_NAME=Muse AGENT_AUTONOMY_FLAG=--yolo \
			AGENT_INSTRUCTION_FILE=AGENTS.md AGENT_PEERS='- peer one' bash "$MUSE_HOOK" 2>"$WORK_ROOT/hook.err"
	}
	# Names the hook's backup step left behind besides the backup itself.
	backup_strays() {
		find "$CFG" -maxdepth 1 -name 'AGENTS.md.pre-powbox.bak.*' | wc -l | tr -d ' '
	}

	mkdir -p "$CFG"
	if hook 100; then
		# shellcheck disable=SC2016  # the expected text keeps the unsubstituted names
		is "a fresh config dir gets the rendered rules file" "$(cat "$CFG/AGENTS.md")" \
			"name=Muse flag=--yolo dir=$CFG"$'\n''peers:'$'\n''- peer one'$'\n''left alone: $HOME ${PATH}'
		is "the epoch is recorded beside it" "$(cat "$CFG/.instruction-epoch")" "100"
		if [ -e "$CFG/AGENTS.md.pre-powbox.bak" ]; then
			ko "a fresh config dir: a backup was made of a file that did not exist"
		else
			ok "a fresh config dir: no backup is made"
		fi
		is "the config dir is owner-only" "$(stat -c %a "$CFG")" "700"
	else
		ko "a fresh config dir: the hook exited non-zero ($(cat "$WORK_ROOT/hook.err"))"
	fi

	echo "edited by hand" >"$CFG/AGENTS.md"
	if hook 50; then
		is "an image older than the volume's epoch renders nothing" "$(cat "$CFG/AGENTS.md")" "edited by hand"
	else
		ko "an older image: the hook exited non-zero"
	fi
	if hook 200; then
		is "a newer image renders again" "$(head -n 1 "$CFG/AGENTS.md")" "name=Muse flag=--yolo dir=$CFG"
		is "...and records its epoch" "$(cat "$CFG/.instruction-epoch")" "200"
		if [ -e "$CFG/AGENTS.md.pre-powbox.bak" ]; then
			ko "a file this hook wrote earlier was backed up as if the user had made it"
		else
			ok "a file this hook wrote earlier is replaced without a backup"
		fi
	else
		ko "a newer image: the hook exited non-zero"
	fi

	rm -rf "$CFG"
	mkdir -p "$CFG"
	echo "my own muse rules" >"$CFG/AGENTS.md"
	if hook 300; then
		is "a rules file the user made first is kept beside the rendered one" \
			"$(cat "$CFG/AGENTS.md.pre-powbox.bak" 2>/dev/null)" "my own muse rules"
		is "...and the rendered file takes its place" "$(head -n 1 "$CFG/AGENTS.md")" "name=Muse flag=--yolo dir=$CFG"
		if grep -q 'pre-powbox.bak' "$WORK_ROOT/hook.err"; then
			ok "...and the hook says where it went"
		else
			ko "the hook kept the user's file without saying so"
		fi
		is "...and leaves no working copy beside it" "$(backup_strays)" "0"
	else
		ko "a user-made rules file: the hook exited non-zero ($(cat "$WORK_ROOT/hook.err"))"
	fi
	echo "second hand edit" >"$CFG/AGENTS.md"
	if hook 400; then
		is "the kept copy is never overwritten by a later render" "$(cat "$CFG/AGENTS.md.pre-powbox.bak")" "my own muse rules"
	else
		ko "a later render: the hook exited non-zero"
	fi

	# muse-config is one volume shared by every container, so two first starts
	# can run this hook at once, and the user's file has to survive even where
	# the hook's lock does not keep them apart. The stand-in `cp` plays such an
	# unlocked start at the worst moment: after this hook has seen that no
	# backup exists, and before it copies the file, the other one keeps the
	# user's file and renders over it. What this hook then copies is the
	# rendered file, and it must not land on the backup.
	rm -rf "$CFG"
	mkdir -p "$CFG" "$WORK_ROOT/race-bin"
	echo "my own muse rules" >"$CFG/AGENTS.md"
	REAL_CP="$(command -v cp)"
	cat >"$WORK_ROOT/race-bin/cp" <<EOF
#!/usr/bin/env bash
if [ ! -e "$CFG/AGENTS.md.pre-powbox.bak" ]; then
	"$REAL_CP" -p "$CFG/AGENTS.md" "$CFG/AGENTS.md.pre-powbox.bak"
	echo "rendered by the other start" >"$CFG/AGENTS.md"
fi
exec "$REAL_CP" "\$@"
EOF
	chmod +x "$WORK_ROOT/race-bin/cp"
	if HOOK_PATH="$WORK_ROOT/race-bin" hook 300; then
		is "a concurrent first start: the user's file survives in the backup" \
			"$(cat "$CFG/AGENTS.md.pre-powbox.bak" 2>/dev/null)" "my own muse rules"
		is "...the rendered file is in place" "$(head -n 1 "$CFG/AGENTS.md")" "name=Muse flag=--yolo dir=$CFG"
		is "...and the copy that lost the race is removed" "$(backup_strays)" "0"
	else
		ko "a concurrent first start: the hook exited non-zero ($(cat "$WORK_ROOT/hook.err"))"
	fi

	# The same pair of first starts on a volume with no rules file. The stand-in
	# `envsubst` runs the other start's whole hook once this one's render has
	# created the file and before it has written a byte of it. The other start
	# must not take that file for one the user made: this one's lock keeps it
	# out, and it gives up after its wait having changed nothing.
	rm -rf "$CFG"
	mkdir -p "$CFG" "$WORK_ROOT/render-bin"
	REAL_ENVSUBST="$(command -v envsubst)"
	cat >"$WORK_ROOT/render-bin/envsubst" <<EOF
#!/usr/bin/env bash
POWBOX_INSTRUCTION_LOCK_WAIT=0.2 PATH="\${PATH#$WORK_ROOT/render-bin:}" \\
	bash "$MUSE_HOOK" </dev/null >/dev/null 2>"$WORK_ROOT/other-hook.err" ||
	echo "exit \$?" >>"$WORK_ROOT/other-hook.err"
exec "$REAL_ENVSUBST" "\$@"
EOF
	chmod +x "$WORK_ROOT/render-bin/envsubst"
	if ! command -v flock >/dev/null 2>&1; then
		echo "  skip flock is not installed: nothing keeps a concurrent first start on an empty volume out"
	elif HOOK_PATH="$WORK_ROOT/render-bin" hook 300; then
		if [ -e "$CFG/AGENTS.md.pre-powbox.bak" ]; then
			ko "a concurrent first start on an empty volume: the file being rendered was kept as if the user had made it"
		else
			ok "a concurrent first start on an empty volume: no backup is made"
		fi
		is "...the other start found the lock held, said so and did not fail" \
			"$(grep -c . "$WORK_ROOT/other-hook.err" 2>&1):$(grep -c 'another container held .*/\.powbox-instruction\.lock for over 0\.2s' "$WORK_ROOT/other-hook.err" 2>&1)" "1:1"
		is "...the rendered file is in place" "$(head -n 1 "$CFG/AGENTS.md")" "name=Muse flag=--yolo dir=$CFG"
		is "...and the epoch is recorded" "$(cat "$CFG/.instruction-epoch" 2>/dev/null)" "300"
	else
		ko "a concurrent first start on an empty volume: the hook exited non-zero ($(cat "$WORK_ROOT/hook.err"))"
	fi

	# Two images of different builds starting at once. The older one has to read
	# the volume's epoch only once it holds the lock: read any earlier, the gate
	# passes on a volume the newer one is about to stamp, and the older rules
	# then land over the newer ones. The stand-in `envsubst` starts the older
	# image's hook while the newer one holds the lock mid-render, and lets that
	# render go on only once the older hook has got as far as its `flock`, which
	# the stand-in for that on its PATH reports. That wait is bounded, and a
	# render let go without the report tests nothing: an older hook that has
	# yet to start finds the newer epoch stamped whether it reads it before the
	# lock or under it. So the stand-in records having seen the report, and the
	# case fails without that record.
	rm -rf "$CFG"
	mkdir -p "$CFG" "$WORK_ROOT/older-seed" "$WORK_ROOT/gate-bin" "$WORK_ROOT/wait-bin"
	echo 100 >"$WORK_ROOT/older-seed/build-epoch"
	echo "rendered by the older image" >"$WORK_ROOT/older-seed/agent.md.tmpl"
	if ! command -v flock >/dev/null 2>&1; then
		echo "  skip flock is not installed: nothing makes an older image's start wait for a newer one's"
	else
		REAL_FLOCK="$(command -v flock)"
		cat >"$WORK_ROOT/wait-bin/flock" <<EOF
#!/usr/bin/env bash
: >"$WORK_ROOT/older.waiting"
exec "$REAL_FLOCK" "\$@"
EOF
		# The stand-in runs with the newer hook's lock descriptor open. Passed on
		# to the older hook's wrapper, it would keep the lock held until that
		# hook had given up waiting for it.
		cat >"$WORK_ROOT/gate-bin/envsubst" <<EOF
#!/usr/bin/env bash
exec 9>&-
(
	AGENT_SEED_DIR="$WORK_ROOT/older-seed" PATH="$WORK_ROOT/wait-bin:\${PATH#$WORK_ROOT/gate-bin:}" \\
		bash "$MUSE_HOOK"
	echo "exit \$?" >"$WORK_ROOT/older.done"
) </dev/null >/dev/null 2>"$WORK_ROOT/older-hook.err" &
for ((i = 0; i < 200; i++)); do
	if [ -e "$WORK_ROOT/older.waiting" ]; then
		: >"$WORK_ROOT/older.seen"
		break
	fi
	sleep 0.05
done
exec "$REAL_ENVSUBST" "\$@"
EOF
		chmod +x "$WORK_ROOT/wait-bin/flock" "$WORK_ROOT/gate-bin/envsubst"
		if HOOK_PATH="$WORK_ROOT/gate-bin" hook 200; then
			# The older hook outlives the newer one; its own lock wait bounds it.
			for ((i = 0; i < 300; i++)); do
				[ -s "$WORK_ROOT/older.done" ] && break
				sleep 0.05
			done
			if [ -e "$WORK_ROOT/older.seen" ]; then
				ok "an older image starting beside a newer one: it reached the lock while the newer one was rendering"
			else
				ko "an older image starting beside a newer one: it had not reached the lock when the newer one's render went on, so the case proves nothing"
			fi
			is "...it took the lock in its turn and ended without a word or a failure" \
				"$(cat "$WORK_ROOT/older.done" 2>/dev/null):$(grep -c . "$WORK_ROOT/older-hook.err" 2>&1)" "exit 0:0"
			is "...the newer image's rules stay in place" "$(head -n 1 "$CFG/AGENTS.md")" "name=Muse flag=--yolo dir=$CFG"
			is "...under the newer image's epoch" "$(cat "$CFG/.instruction-epoch" 2>/dev/null)" "200"
		else
			ko "an older image starting beside a newer one: the newer hook exited non-zero ($(cat "$WORK_ROOT/hook.err"))"
		fi
	fi

	# A lock that cannot be taken at all is not a held one: the start still
	# renders.
	rm -rf "$CFG"
	mkdir -p "$CFG/.powbox-instruction.lock"
	if hook 300; then
		is "a lockfile that cannot be opened: the rules file is still rendered" "$(head -n 1 "$CFG/AGENTS.md" 2>/dev/null)" "name=Muse flag=--yolo dir=$CFG"
		is "...and the epoch is recorded" "$(cat "$CFG/.instruction-epoch" 2>/dev/null)" "300"
	else
		ko "a lockfile that cannot be opened: the hook exited non-zero ($(cat "$WORK_ROOT/hook.err"))"
	fi

	# A first start whose render fails must not leave the volume looking as if
	# powbox had already rendered there: rules the user makes before the next
	# start are still theirs to keep.
	rm -rf "$CFG"
	mkdir -p "$CFG" "$WORK_ROOT/fail-bin"
	printf '#!/bin/sh\nexit 1\n' >"$WORK_ROOT/fail-bin/envsubst"
	chmod +x "$WORK_ROOT/fail-bin/envsubst"
	if HOOK_PATH="$WORK_ROOT/fail-bin" hook 300; then
		ko "a render that fails: the hook exited zero"
	else
		if [ -e "$CFG/.instruction-epoch" ]; then
			ko "a render that fails: the epoch was recorded all the same"
		else
			ok "a render that fails: no epoch is recorded"
		fi
		echo "my own muse rules" >"$CFG/AGENTS.md"
		if hook 300; then
			is "...and rules the user makes before the next start are kept" \
				"$(cat "$CFG/AGENTS.md.pre-powbox.bak" 2>/dev/null)" "my own muse rules"
			is "...beside the rendered file" "$(head -n 1 "$CFG/AGENTS.md")" "name=Muse flag=--yolo dir=$CFG"
		else
			ko "the start after a failed render: the hook exited non-zero ($(cat "$WORK_ROOT/hook.err"))"
		fi
	fi

	rm -rf "$CFG"
	mkdir -p "$CFG"
	rm -f "$SEED/agent.md.tmpl"
	if hook 500 && [ ! -e "$CFG/AGENTS.md" ]; then
		ok "no template in the seed dir: nothing is rendered and the hook still succeeds"
	else
		ko "no template in the seed dir: the hook failed or wrote a rules file"
	fi
fi

echo ""
echo "Results: $pass passed, $fail failed."
if [ "$fail" -gt 0 ]; then
	exit 1
fi
