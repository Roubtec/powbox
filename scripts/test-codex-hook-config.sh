#!/usr/bin/env bash
# Pins that docker/shared/entrypoint-codex-hook.sh stages its config.toml edits
# beside the file rather than in the temporary directory (task 002j). There the
# final `mv` crosses filesystems, which is no longer a rename, and two containers
# starting together on the shared codex-config volume could fail each other's
# startup or lose part of the file. A race cannot show that reliably, so the hook
# runs with a temporary directory that does not exist: only an edit that never uses
# it succeeds.
#
# Usage: scripts/test-codex-hook-config.sh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
HOOK="$SCRIPT_DIR/../docker/shared/entrypoint-codex-hook.sh"

WORK_ROOT="$(mktemp -d)"
trap 'rm -rf "$WORK_ROOT"' EXIT
CFG="$WORK_ROOT/config"
mkdir "$CFG" "$WORK_ROOT/seed" "$WORK_ROOT/home"

pass=0
fail=0
# check <name> — run the hook, then compare config.toml to stdin.
check() {
	local rc=0 want
	want="$(cat)"
	env -i HOME="$WORK_ROOT/home" PATH=/usr/bin:/bin TMPDIR="$WORK_ROOT/no-such-dir" \
		AGENT_CONFIG_DIR="$CFG" AGENT_SEED_DIR="$WORK_ROOT/seed" PRIMARY_AGENT=claude \
		bash "$HOOK" 2>"$WORK_ROOT/stderr" || rc=$?
	if [ "$rc" -eq 0 ] && [ "$(cat "$CFG/config.toml" 2>/dev/null)" = "$want" ] &&
		[ -z "$(find "$CFG" -name 'config.toml.*' -print -quit)" ]; then
		pass=$((pass + 1))
		echo "ok   - $1"
	else
		fail=$((fail + 1))
		echo "FAIL - $1 (rc=$rc, stderr=$(cat "$WORK_ROOT/stderr"))"
	fi
}

check "no config.toml: status line seeded without the temporary directory" <<'WANT'
[tui]
status_line = [
  "model-with-reasoning",
  "current-dir",
  "context-remaining",
  "five-hour-limit",
  "weekly-limit",
  "used-tokens"
]
WANT

printf 'model = "mine"\n\n[tui]\nstatus_line = ["context-remaining-percent", "used-tokens"]\n' >"$CFG/config.toml"
check "existing config.toml: retired item migrated, the user's settings kept" <<'WANT'
model = "mine"

[tui]
status_line = ["context-remaining", "used-tokens"]
WANT

echo
echo "codex-hook config.toml tests: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
