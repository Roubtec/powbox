# 096 — Finish the signed-in Antigravity checks and settle its review settings

**Relates to:** `docker/shared/peer-review-run` (`agy_write_settings`, `build_cmd_agy`), its suite `scripts/test-peer-review-run.sh`, `docs/antigravity-notes.md`, README "Optional peer harness: Antigravity CLI", and the `agy` paragraph of the agents' instruction template in `docker/shared/entrypoint-agent.sh`.

**Depends on:** nothing in the repository. It needs a container whose image bakes `agy`, a signed-in CLI, and allowance left, which `agy usage` reports.

## Why this task exists

The first signed-in runs of the Antigravity CLI showed that a small review works end to end through `peer-review-run --provider agy`, and that the CLI ends a headless run at the first command that needs an approval. Under the settings file the helper first wrote, which allowed only a few read-only `git` subcommands, that lost every review of a real branch within seconds.

The settings file was then changed to allow every shell command, and the plan's weekly allowance ran out before that form could be run once. So the helper ships a settings file nobody has seen complete a real review, and several questions about what reaches a headless run are still open.

## Goal

`peer-review-run --provider agy` returns `passed` or `issues` for a review of a real branch, both in a plain clone and in a git worktree, and the notes, the README and the instruction template say what was observed instead of what is expected.

## Scope

- The checks to run are the list under "What to try next" in `docs/antigravity-notes.md`. In short: a full-size review in a clone and in a worktree; a named `--model`; whether a saved `toolPermission` or saved `permissions` rules reach a run despite `--settings`; and whether the reviewed checkout's own `.agents/` rules and hooks are loaded.
- Where the full-size review is still refused commands, settle the settings file on something that completes one. The notes name the fallback that was seen to work, an explicit list of the tools a reviewer reaches for.
- Record each result in the notes, moving it out of "Still not observed", and bring the README paragraph, the helper's "Antigravity specifics" comment and the template paragraph in line.
- The maintainer has decided that the reviewer's shell may stay open: the prompt's instruction is what keeps a review from writing, and an orchestrator notices a diff or a commit that a review round left behind. Do not add sandboxing or deny rules to stop writes.
- Out of scope: a launcher or shortcut that starts `agy` as the primary agent, and the `agent-skills` side that puts `agy` on a review cycle's roster.

## Implementation notes

- An individual plan's week of allowance went on about 25 short runs, so check `agy usage` first, run the full-size review before anything else, and stop while enough is left to repeat it after a settings change.
- Run the checks in a disposable clone. Running the helper's command by hand with `--output-format stream-json`, on the attempt directory's `prompt.txt` and `agy-settings.json`, shows every tool call and the refusal it met; the JSON envelope alone names only the kind of action.
- The checks on saved settings write to `~/.gemini`, which is the shared `gemini-config` volume: take each saved key out again before moving on.
- With the allowance spent, a run answers within seconds with a 429 that the helper reports as `unavailable`, while `agy login --status` still says signed in. That is the allowance and not the adapter.
