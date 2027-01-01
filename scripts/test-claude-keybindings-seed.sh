#!/usr/bin/env bash
# Pure-shell suite for the key bindings entrypoint-claude-hook.sh seeds into
# ~/.claude/keybindings.json: seeded only where nothing exists, never merged into
# or replaced, and never able to end container startup.
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HOOK="$REPO_DIR/docker/shared/entrypoint-claude-hook.sh"
DEFAULTS="$REPO_DIR/docker/claude/agent-container/keybindings-defaults.json"

WORK_ROOT="$(mktemp -d)"
trap 'rm -rf "${WORK_ROOT:?}"' EXIT

pass=0
fail=0
check() {
	local label="$1"
	shift
	if "$@"; then
		echo "  ok   $label"
		pass=$((pass + 1))
	else
		echo "  FAIL $label" >&2
		fail=$((fail + 1))
	fi
}

SEED="$WORK_ROOT/seed"
mkdir -p "$SEED" "$WORK_ROOT/no-boot-bin"
cp -R "$REPO_DIR/docker/claude/agent-container/." "$SEED/"
cp "$REPO_DIR/docker/shared/container-agent.md.tmpl" "$SEED/agent.md.tmpl"
echo 1 >"$SEED/build-epoch"

# run_hook <config dir> [<dir to put first on PATH>]
run_hook() {
	AGENT_CONFIG_DIR="$1" AGENT_SEED_DIR="$SEED" AGENT_INSTRUCTION_FILE=CLAUDE.md \
		PRIMARY_AGENT=claude POWBOX_PLUGIN_BOOTSTRAP=core POWBOX_CODEX_SYNC_BOOTSTRAP=core \
		POWBOX_BOOT_BIN="$WORK_ROOT/no-boot-bin" PATH="${2:+$2:}$PATH" \
		bash "$HOOK" </dev/null >"$1.out" 2>&1
}
new_config() {
	mkdir -p "$WORK_ROOT/$1"
	echo "$WORK_ROOT/$1"
}
no_temp_left() { [ -z "$(find "$1" -name 'keybindings.json.*')" ]; }
absent() { [ ! -e "$1" ] && [ ! -L "$1" ]; }
binding_is_newline() {
	jq -e '[.bindings[] | select(.context == "Chat") | .bindings["ctrl+enter"]] == ["chat:newline"]' "$1" >/dev/null
}

echo "Fresh config"
check "the defaults bind Ctrl+Enter to a new line" binding_is_newline "$DEFAULTS"
cfg="$(new_config fresh)"
check "the hook exits 0" run_hook "$cfg"
check "the file is the baked copy" cmp -s "$DEFAULTS" "$cfg/keybindings.json"
check "no temporary file is left" no_temp_left "$cfg"

echo "Independent of the instruction step"
cfg="$(new_config newer-stamp)"
echo 2 >"$cfg/.instruction-epoch"
check "the hook exits 0 on a volume a newer image stamped" run_hook "$cfg"
check "the file is the baked copy" cmp -s "$DEFAULTS" "$cfg/keybindings.json"
check "the newer stamp is kept" grep -qx 2 "$cfg/.instruction-epoch"
cfg="$(new_config no-template)"
mv "$SEED/agent.md.tmpl" "$WORK_ROOT/agent.md.tmpl"
check "the hook exits 0 without an instruction template" run_hook "$cfg"
mv "$WORK_ROOT/agent.md.tmpl" "$SEED/agent.md.tmpl"
check "the file is the baked copy" cmp -s "$DEFAULTS" "$cfg/keybindings.json"

echo "Existing file"
cfg="$(new_config existing)"
echo '{"bindings":[]}' >"$cfg/keybindings.json"
cp "$cfg/keybindings.json" "$WORK_ROOT/before"
check "the hook exits 0" run_hook "$cfg"
check "the user's file is unchanged" cmp -s "$WORK_ROOT/before" "$cfg/keybindings.json"

echo "Dangling symlink"
cfg="$(new_config dangling)"
ln -s "$WORK_ROOT/absent-target" "$cfg/keybindings.json"
check "the hook exits 0" run_hook "$cfg"
check "the link is kept" test -L "$cfg/keybindings.json"
check "its target is not created" absent "$WORK_ROOT/absent-target"

echo "File created between the check and the publish"
cfg="$(new_config raced)"
mkdir -p "$WORK_ROOT/race-bin"
cat >"$WORK_ROOT/race-bin/mktemp" <<STUB
#!/usr/bin/env bash
case "\${1:-}" in
*/keybindings.json.*) echo peer >"$cfg/keybindings.json" ;;
esac
exec $(command -v mktemp) "\$@"
STUB
chmod +x "$WORK_ROOT/race-bin/mktemp"
check "the hook exits 0" run_hook "$cfg" "$WORK_ROOT/race-bin"
check "the newcomer is kept" grep -qx peer "$cfg/keybindings.json"
check "no temporary file is left" no_temp_left "$cfg"

echo "Publish failure"
cfg="$(new_config broken)"
mkdir -p "$WORK_ROOT/broken-bin"
printf '#!/bin/sh\nexit 1\n' >"$WORK_ROOT/broken-bin/ln"
chmod +x "$WORK_ROOT/broken-bin/ln"
check "the hook exits 0" run_hook "$cfg" "$WORK_ROOT/broken-bin"
check "it warns" grep -q "could not seed $cfg/keybindings.json" "$cfg.out"
check "no file is left behind" absent "$cfg/keybindings.json"
check "no temporary file is left" no_temp_left "$cfg"
check "the rest of the hook still ran" test -f "$cfg/.instruction-epoch"

echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
