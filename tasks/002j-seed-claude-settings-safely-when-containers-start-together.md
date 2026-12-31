# 002j — Seed Claude's `settings.json` safely when containers start together

**Relates to:** 002h (which serialized the statusline's part of the same hook and left the rest of it unserialized), `merge_json_files` and the instruction and settings block that follows `statusline_seed_step` in `docker/shared/entrypoint-claude-hook.sh`, its suite `scripts/test-claude-hook-skew.sh`, the paragraph on Claude's `settings.json` and `respondToBashCommands` in the README, and the Claude seeding bullets in `docs/entrypoint-and-runtime.md`, which do not describe the settings merges yet.

## Why this task exists

Two containers that start at nearly the same moment can break `~/.claude/settings.json`. Where the file already existed it can end up empty, and on a volume that had none yet it can end up as garbled text: the seeded object followed by the tail of a longer copy. The file lives on the `claude-config` volume, which every powbox container shares, so the user's Claude settings are lost for all of them. No later start repairs either form: `merge_json_files` finds invalid JSON, warns, and leaves the file as it is.

The cause is that `merge_json_files` writes through one fixed temporary name beside the destination. Two hooks truncate and rename the same temporary file under each other. The loser can also find its temporary file gone, and the failed `mv` then ends the hook. For the primary agent, `entrypoint-core.sh` runs the hook unguarded, so that ends the container's startup too.

It needs no version skew. The block runs on every start whose image is at least as new as the volume, so two starts from the same image are enough. The 2026-12-31 task sweep reproduced it by running two copies of the hook against one scratch config directory: most simultaneous pairs left the file broken, empty or garbled as above, and some hooks exited non-zero. One after the other, they never did.

The window is small. Starts 20 ms apart still failed some hooks but almost always left the file valid, and starts 50 ms or more apart came through clean. So it takes containers launched together, by a script for example, and the reason to fix it is what it costs rather than how often it happens.

## Goal

Starting any number of powbox containers at once leaves `settings.json` as one start alone would have: valid, with `statusLine` set by the image and every other key the user set kept. None of the starts fails because of the others. A `settings.json` that an earlier race already broke, whether empty or garbled, does not stay broken forever.

## Scope

- Make the settings merges safe against a peer container running the same block, whether from the same image or another one. Both merges and the first-time copy count: each reads the file and then replaces it, so a safe temporary name alone still lets one hook drop what a peer just wrote.
- Keep a failure in this block from ending container startup, as the statusline step already does.
- Make a start recover from a `settings.json` that is empty or does not parse. An empty file holds nothing to lose. Text that does not parse may be what a race left or a user's half-finished edit, and a start cannot always tell which, so it must neither throw the text away nor leave Claude without working settings. Keeping the text aside under another name is one way.
- Decide whether the instruction file and `.instruction-epoch` belong under the same protection, and say why if not.
- Check whether the Codex hook's edits of its shared `config.toml` have the same fault. Fix it here if the fix is the same small one, and otherwise report it.
- Out of scope: Claude Code's own writes to `settings.json`, which take no powbox lock. State what remains of that gap rather than claiming it is closed.

## Implementation notes

- `statusline_lock` already answers how long to wait on the startup path and what to do when the lock is held or unavailable. Reuse its reasoning, or say why the settings need a different answer: skipping a statusline refresh is cosmetic, and skipping the settings merge may not be.
- The lock is held by the statusline step's subshell and released when it ends, so it does not cover this block today.
- A test that races two hooks proves little when it passes. Inject the peer deterministically, as the suite's statusline cases do.

## Acceptance criteria

- With a peer writing at each point where this block reads and then replaces `settings.json`, and with no `settings.json` there at first as well as with one, the file ends valid and the user's keys survive, `statusLine` excepted, which the image sets on purpose. The hook exits 0. The suite pins this, and the new cases fail against the hook as it was.
- The hook exits 0 when a merge cannot be written.
- After a start that found an empty or unparseable file, `settings.json` is valid, and any text the old one held can still be found. The suite pins both cases, and the documentation says what happens in them.
- The residual gap against writers that take no lock is stated beside the code.

## Validation

- `bash scripts/test-claude-hook-skew.sh` and `./scripts/run-pure-shell-tests.sh`
- `shellcheck` and `shfmt -d` on the hook and its suite
- As a sanity check beside the pinned cases, race two copies of the hook against one scratch config directory and confirm that every round ends with a valid file, starting both from an empty directory and from one that already holds settings.

## Review plan

Check each read-then-replace of `settings.json` for a window a peer can still reach, and check that no path discards text the user wrote.
