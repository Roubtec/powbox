# 002j — Seed Claude's `settings.json` safely when containers start together

**Relates to:** 002h (which serialized the statusline's part of the same hook and left the rest of it unserialized), `merge_json_files` and the instruction and settings block that follows `statusline_seed_step` in `docker/shared/entrypoint-claude-hook.sh`, its suite `scripts/test-claude-hook-skew.sh`, and the settings-seeding text in `docs/entrypoint-and-runtime.md`.

## Why this task exists

Two containers that start at nearly the same moment can leave `~/.claude/settings.json` empty. The file lives on the `claude-config` volume, which every powbox container shares, so the user's Claude settings are lost for all of them. No later start repairs it: `merge_json_files` finds invalid JSON, warns, and leaves the file as it is.

The cause is that `merge_json_files` writes through one fixed temporary name beside the destination. Two hooks truncate and rename the same temporary file under each other. The loser can also find its temporary file gone, and the failed `mv` then ends the hook. For the primary agent, `entrypoint-core.sh` runs the hook unguarded, so that ends the container's startup too.

It needs no version skew. The block runs on every start whose image is at least as new as the volume, so two starts from the same image are enough. The 2026-12-31 task sweep reproduced it by running two copies of the hook against one scratch config directory: most simultaneous pairs left the file empty, and some exited non-zero. One after the other, they never did.

The window is small. Starts 20 ms apart still failed some hooks but left the file valid, and starts 50 ms or more apart came through clean. So it takes containers launched together, by a script for example, and the reason to fix it is what it costs rather than how often it happens.

## Goal

Starting any number of powbox containers at once leaves `settings.json` valid, with every key the user set, and none of the starts fails because of it. A `settings.json` that an earlier race already emptied does not stay broken forever.

## Scope

- Make the settings merges safe against a peer container running the same block, whether from the same image or another one. Both merges and the first-time copy count: each reads the file and then replaces it, so a safe temporary name alone still lets one hook drop what a peer just wrote.
- Keep a failure in this block from ending container startup, as the statusline step already does.
- Decide what a start does with a `settings.json` that is empty, and what it does with one that holds text that is not valid JSON. An empty file holds nothing to lose. Text that does not parse may be a user's half-finished edit and must not be thrown away.
- Decide whether the instruction file and `.instruction-epoch` belong under the same protection, and say why if not.
- Check whether the Codex hook's edits of its shared `config.toml` have the same fault. Fix it here if the fix is the same small one, and otherwise report it.
- Out of scope: Claude Code's own writes to `settings.json`, which take no powbox lock. State what remains of that gap rather than claiming it is closed.

## Implementation notes

- `statusline_lock` already answers how long to wait on the startup path and what to do when the lock is held or unavailable. Reuse its reasoning, or say why the settings need a different answer: skipping a statusline refresh is cosmetic, and skipping the settings merge may not be.
- The lock is held by the statusline step's subshell and released when it ends, so it does not cover this block today.
- A test that races two hooks proves little when it passes. Inject the peer deterministically, as the suite's statusline cases do.

## Acceptance criteria

- With a peer writing at each point where this block reads and then replaces `settings.json`, the file ends valid and keeps the user's keys, and the hook exits 0. The suite pins this, and the new cases fail against the hook as it was.
- The hook exits 0 when a merge cannot be written.
- The suite pins the chosen handling of an empty file and of a file that does not parse, and the documentation describes both.
- The residual gap against writers that take no lock is stated beside the code.

## Validation

- `bash scripts/test-claude-hook-skew.sh` and `./scripts/run-pure-shell-tests.sh`
- `shellcheck` and `shfmt -d` on the hook and its suite
- As a sanity check beside the pinned cases, race two copies of the hook against one scratch config directory and confirm the file survives every round.

## Review plan

Check each read-then-replace of `settings.json` for a window a peer can still reach, and check that no path discards text the user wrote.
