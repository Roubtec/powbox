# 096 — Finish the signed-in Antigravity checks

**Relates to:** `docs/antigravity-notes.md`, `docker/shared/peer-review-run` (`agy_write_settings`, `build_cmd_agy`, the "Antigravity specifics" comment) and its suite `scripts/test-peer-review-run.sh`, README "Optional peer harness: Antigravity CLI", and the `agy` paragraph of the agents' instruction template in `docker/shared/entrypoint-agent.sh`.

**Depends on:** nothing in the repository. It needs a container whose image bakes `agy`, a signed-in CLI, and allowance left, which `agy usage` reports.

## Why this task exists

`peer-review-run --provider agy` reviews a real branch, and its restraint rests on a settings file of its own. Whether the user's saved settings and permission rules can still reach such a run was never observed: a saved deny rule could hobble a review without anyone noticing why, and on a CLI without the approval bypass a saved tool permission could loosen what the helper meant to pin. Nor is it known whether a reviewed branch can have its own hooks executed, which would be code running and not only a rule steering the review. And the helper passes a model name on without anyone having seen the CLI take one.

## Goal

Each of those questions has an observed answer in `docs/antigravity-notes.md`, and what the helper, the README and the instruction template say agrees with it.

## Scope

- Run the checks under "What to try next" in `docs/antigravity-notes.md`, which says how to run each one and how to read its result. That list decides what is owed; a check whose result the notes already record is not repeated.
- Record each result in the notes, taking it out of "Still not observed" and "What to try next", and bring the other texts named above in line where the result contradicts or settles something they say.
- Where a saved setting turns out to reach a run, or a hook turns out to run, change the helper if it can simply prevent that, and otherwise state it as a known residual.
- The maintainer has decided that the reviewer's shell may stay open: the prompt's instruction is what keeps a review from writing, and an orchestrator notices a diff or a commit that a review round left behind. Do not add sandboxing or deny rules to stop writes.
- Out of scope: the other entries under "Still not observed", unless a run happens to settle one; a launcher or shortcut that starts `agy` as the primary agent; and the `agent-skills` side that puts `agy` on a review cycle's roster.

## Implementation notes

- A small plan's weekly allowance covers only a few reviews of a real branch. Read `agy usage` first, and use the smallest prompt that shows the answer.
- Run the checks in a disposable clone.
- The checks on saved settings write to `~/.gemini`, which is the shared `gemini-config` volume: take each saved key out again before moving on, also when a run fails.
- A spent allowance looks like an adapter fault at first sight. The notes say how to tell them apart.

## Acceptance criteria

- "What to try next" holds no check that this task ran, and each one's result stands in the notes with the CLI version it was seen on.
- No text named above still calls a settled question open, or states an expectation that a check contradicted.
- The saved settings on the shared volume are as they were before the checks.

## Validation

- `markdownlint-cli2` on the changed Markdown.
- Where the helper changed: `bash scripts/test-peer-review-run.sh`, `shellcheck` and `shfmt -d` on it, with a case that pins the change.
