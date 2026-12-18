# Muse Code operational notes

These are field notes on getting Muse Code to behave in powbox containers the way Codex and Claude already do, first as a peer reviewer and then as a launchable harness (`cm`). The opt-in build, the login, the launcher and the review command are covered in the README's [Optional third harness: Muse Code](../README.md#optional-third-harness-muse-code) section; this chapter keeps what was learned the hard way and is not obvious from Muse's own help.

The reviewer observations were made with Muse 1.4.20 in November 2026 and the primary-agent ones with Muse 1.5.0 in December 2026. Muse changes quickly, so re-check anything here against the binary in front of you before building on it.

## Telling the "unavailable" causes apart

`peer-review-run --provider muse` reports several different failures as `unavailable`, and they need different fixes. `muse usage` is the first thing to run, but a passing `muse usage` proves only that the login works.

- **Logged out:** `muse usage` exits non-zero. Run `muse login` once from any container; the login lives on the shared `muse-config` volume.
- **Allowance exhausted:** `muse usage` succeeds but shows the window or the weekly allowance at or near 100%. Reviews then fail with what `peer-review-run` reports as an authentication or usage/quota problem. Wait for the reset or raise the plan.
- **No models served:** `muse usage` succeeds with allowance to spare, yet a bare `muse` exits with `failed to fetch model catalog: model catalog has no visible models`. With an explicit `--model`, Muse warns `model catalog has no visible models; continuing with model …` and the server then refuses every model with `does not exist or you lack access`, contributor variants included. Retrying with another model does not help. See the next section.
- **Proxy unreachable:** Muse's settings name a forward proxy, and `peer-review-run` reports that it `could not reach api.meta.ai through Muse's configured proxy`, with curl's error. The helper probes the proxy before launching Muse because `muse exec` does not fail on a proxy that never answers; it retries for many minutes instead. Check that the proxy machine is up and that `curl -x <proxy> https://api.meta.ai/muse-code/config` answers from the container (an HTTP 401 there is fine). See the [tailnet proxy guide](tailnet-proxy-guide.md).

A cheap end-to-end probe that separates the first three is a one-word prompt, run from a scratch directory:

```bash
printf 'Reply with the single word: hello\n' > prompt.md
muse exec --prompt-file prompt.md --disable-write --no-foreign-personal-context
```

A reply of `hello` means models are served and the allowance has room. On stderr, a scratch directory also draws harmless notes that agent delegation is unavailable and project MCP servers are not loaded because the workspace is untrusted.

## The model catalog is filtered by network

The "no models served" case is not a login or subscription problem. Calling `GET https://api.meta.ai/v1/models` with the account's API key returns HTTP 200 with an empty `data` list, so the account is authenticated and the catalog is filtered on the server per request.

What decides the filter appears to be the network a request comes from, not the account or the country:

- The same account, at the same time, is served every model from a residential connection and none from a datacenter VPS.
- A fresh `muse login` approved through a VPN exiting in the VPS's own country changed nothing, and the residential network is in a different country with no visible difference in policy.
- Codex and Claude run without trouble on that same VPS, so nothing powbox does on the network side is involved.

Routing only Muse's traffic through a residential connection later confirmed that the network decides it. On 2026-11-23, with Muse 1.4.25, the same login in the same VPS container got no models over the VPS's own connection and was served normally through a forward proxy on a home machine. Why the network matters is still unpublished. Filtering of datacenter address space remains the most likely explanation, and Meta support could clarify it for a specific account, given the request IDs Muse prints on failing runs. Expect GitHub-hosted Actions runners to be filtered too, since they also run on datacenter networks.

The way around it that works is to send only Muse's model traffic out through a residential connection you own: a forward proxy on a home machine, reached over a tailnet, opened in powbox with an egress exception and set as Muse's `endpoint_transport.proxy`. The [tailnet proxy guide](tailnet-proxy-guide.md) walks through the setup. Running Muse on a machine that sits on a residential network, such as a self-hosted Actions runner, would also avoid the filter, but it needs a dedicated machine for something the proxy already solves.

## Settings and contributor mode

- Muse's saved settings are `~/.config/muse/settings.json`, which on powbox lives on the shared `muse-config` volume, so a change applies to every container on the machine.
- The file is a flat JSON document that must carry `"schema_version": 1`. Without it Muse refuses to start with `malformed settings file … no schema_version member`, which matters when writing the file by hand or from a script.
- `"contributor_mode_enabled": true` turns contributor mode on. Requests then go to the `-contributor` variant of the chosen model (for example `muse-wonder-1.0-contributor`). Muse may ask once, interactively, for the contributor disclosure to be acknowledged (`contributor_mode_disclosure_acknowledged`), so do that from an interactive shell before relying on it headlessly.
- `MUSE_CONTRIBUTOR_MODE=0` or `=1` overrides the saved setting for one `peer-review-run` without touching the file.
- `"endpoint_transport": {"proxy": "http://<host>:<port>"}` sends Muse's model requests through a forward proxy; `muse exec -c 'endpoint_transport.proxy="…"'` does the same for one run. Muse's public docs do not describe it; the [tailnet proxy guide](tailnet-proxy-guide.md#muse) says how it was confirmed and what it was not shown to cover.

## Headless `muse exec` pitfalls

- **Working directory under `~/.config/muse`:** `muse exec` fails with `policy store path must not be under a protected root`. Run it from the checkout under review or a scratch directory.
- **The caller's personal instructions:** without `--no-foreign-personal-context`, Muse loads the invoking user's `~/.claude/CLAUDE.md` and truncates it past 32,000 bytes. The review form always passes the flag.
- **`--disable-write` is an instruction, not a sandbox:** it withholds the file-writing tools and tells the model the session is read-only, while the shell stays available. A review prompt should still say that builds, tests and file changes are out of scope.
- **The exit status does not show whether a review succeeded.** Read the verdict from the answer text, as `peer-review-run` does. `--json` streams JSONL events, and the `run.terminal.completed` record carries the final answer as `text`.

## Running as the primary agent

None of this is in Muse's help or bundled skills; it was established by running Muse 1.5.0 against an isolated copy of its config directory with marker files in each candidate location.

- **User-level rules live at `<config dir>/AGENTS.md`**, so `~/.config/muse/AGENTS.md` on powbox. It loads in every session, trusted workspace or not, and also under `--no-foreign-personal-context`, so a Muse peer review reads it too.
- **Other harnesses' personal rules are a fallback only.** With no Muse rules file, Muse loads `~/.claude/CLAUDE.md` (truncated past 32,000 bytes), which on powbox tells it that it is Claude. Once `<config dir>/AGENTS.md` exists, neither `~/.claude/CLAUDE.md` nor `~/.codex/AGENTS.md` is loaded. That is why the setup hook renders the container instructions there.
- **Project rules need a trusted workspace.** `AGENTS.md` at the workspace root loads only with `--trust-workspace` or `--yolo` (which implies it); an untrusted run warns that the file exists and skips it. Where both exist, `CLAUDE.md` is ignored in favor of `AGENTS.md`.
- **User skills come from `~/.agents/skills`**, the Codex location, which `muse skills list --source user` shows under the `user` scope. On powbox that is the seeded Codex palette, so the `dev-skills` workflows are present in their Codex wording; nothing Muse-specific is seeded.
- **`muse resume --last` does not fall back to a fresh session.** With no retained session for the workspace it prints `no retained sessions found for this workspace` and exits 1. `muse export --last --out <file>` performs the same lookup without a terminal and without the session picker, exiting 1 with the same message, so `cm --continue` runs it as a probe and discards the export.
- **Sessions are stored under `${XDG_DATA_HOME:-~/.local/share}/muse`** (`sessions/` with one `session.jsonl` tree per session, `session-index.db`, and runtime state such as `session-server/`). The index is SQLite in WAL mode and records each session's `workspace_root` and an absolute `session_log_path`; pointed at a directory holding only a copy of `sessions/`, Muse rebuilt it and `muse export --last` found the session.
- **A Muse container keeps that directory on its own volume**, `agent-muse-<container>`, mounted at the same path in every incarnation of the container, so the index's absolute paths stay valid. In the container's writable layer the sessions were deleted by every recreate, including the one a `--continue` flag change causes, so `cm` followed by `cm --continue` removed the session it was asked to resume. The volume is per container rather than shared like `muse-config` because the directory also holds per-machine runtime state and the WAL-mode index, which two running containers should not share. The agent image creates the directory so the volume starts out owned by `node`.
- **Reviews write sessions too.** `peer-review-run` runs `muse exec` with session logging on, so each Muse review adds a session under the same directory: in a Claude or Codex container that is the writable layer and goes with the container, and in a Muse container it lands on the volume, where a review run from the workspace may be what `--last` finds.
- **Not yet observed:** an interactive `muse --yolo` session inside a powbox container, including any first-run prompt (the contributor disclosure, an update notice) and whether the binary, which sits root-owned in `/usr/local/bin`, tries to update itself.

## Models

`muse-wonder-1.0` is the default and the fallback. `muse-wonder-full-1.0` is stronger and only available on plans that include it; a run that exits within seconds saying the model `does not exist or you lack access` while other models work means the plan lacks it. `muse-spark-1.3` also exists. `peer-review-run` prefers the full model and spends its second attempt on the default one.
