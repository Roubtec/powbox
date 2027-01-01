# PowBox Dockerized Development Sandbox

PowBox builds and launches isolated Docker environments for CLI coding agents.

The repo uses a shared Docker base image for common tooling and a single unified agent image layered on top of it that ships both the Claude Code and Codex binaries. Which agent runs is chosen at container start via the `PRIMARY_AGENT` env var; both agents are seeded so either can invoke the other in-container.

Runtime orchestration is handled by shared Compose files at the repo root.

Image builds are handled by `docker buildx bake` through wrapper scripts so cached builds are the default and clean rebuilds are explicit.

## Quick Start

Get from a fresh clone to a working PowBox in three steps.

**Prerequisites:** Docker Desktop or Docker Engine with a working `docker buildx`. `npm` on the host `PATH` is recommended — it is used to check for newer agent releases (without it the agent images still build, but version-staleness checks report `(unknown)`). Codex also needs `OPENAI_API_KEY` exported before launching; Claude can optionally use `ANTHROPIC_API_KEY`.

1. **Clone the repo** somewhere stable — your shell profile will point at this path:

   ```bash
   git clone https://github.com/Roubtec/powbox.git ~/code/powbox
   ```

2. **Load the shell helpers** by adding one line to your shell profile, then reloading it. `POWBOX_ROOT` is auto-detected from the file's own location, so no extra configuration is needed.

   Bash / zsh — add to `~/.bashrc` or `~/.zshrc`, then `source` it:

   ```bash
   source "$HOME/code/powbox/shell/powbox.sh"
   ```

   PowerShell — add to `$PROFILE` (`notepad $PROFILE`), then reload with `& $PROFILE`:

   ```powershell
   . "C:\path\to\powbox\shell\powbox.ps1"
   ```

   This exposes the `cc`, `cx`, `cm`, and `agent-*` helpers in your shell.

3. **Build the images** with `agent-update`. It prints an update report and then prompts before doing anything. On a machine with no images yet, everything shows as stale, so confirming performs the first full build (base + the unified agent image):

   ```bash
   agent-update
   ```

That's it — you now have a functioning PowBox. Launch an agent in any project directory:

```bash
cc ~/projects/myapp      # Claude
cx ~/projects/myapp      # Codex
```

Re-run `agent-update` any time to pick up newer agent releases or a refreshed base image; it only rebuilds what is actually stale. See [Profile Shortcuts](#profile-shortcuts) for the full helper reference and [Build Modes](#build-modes) for invoking builds directly.

## Layout

- `docker/base/Dockerfile`: the lean base image (Node.js, Python, Git, the shell utilities, pandoc with the Typst PDF engine, and more) used by the unified agent image
- `docker/agent/Dockerfile`: the unified `powbox-agent:latest` image on top of the shared base (or of the layer-set image, when a set is selected); installs both the Codex and Claude binaries (Codex below Claude — see [Build Modes](#build-modes)) plus the per-agent seed assets and the entrypoint
- `docker/layers/<set>/`: optional [layer sets](#layer-sets), each a Dockerfile (plus any files it copies, an optional `agent-notes.md` of always-loaded notes [appended to the agents' instructions](#updating-agent-instructions), and an optional `agent-reference/` holding the set's tool details and other [reference files](#agent-reference-files)) baked into `powbox-agent-layers:latest` between the base and the agent image; `full/` is the maintainer's bundle of language toolchains, PostgreSQL, rootless Podman and the browser stack, `browser/` a smaller headless-browser set (the one CI builds), `custom/` is yours and gitignored apart from its `.gitkeep`
- `.powbox-layers.example`: template for the gitignored `.powbox-layers` selector that names the layer set to build (absent: none)
- `.powbox-egress.example`: template for the gitignored `.powbox-egress` list of [egress exceptions](#egress-exceptions-powbox-egress) every launched container allows (absent: the default firewall policy)
- `compose.shared.yml`: common runtime service and shared volumes
- `compose.agent.yml`: agent runtime overlay — mounts both config volumes and passes both API keys, `PRIMARY_AGENT` and the `POWBOX_WSL_REGISTRY_STUB` opt-out, all on a single `agent` service pointing at `powbox-agent:latest`
- `compose.selfhosted.yml`: [self-hosted mode](#self-hosted-mode---isolated) overlay — replaces the host workspace bind mount with a per-instance named volume the container clones into itself (added to the `-f` chain only with `--isolated`)
- `docker-bake.hcl`: named Bake targets for `base`, `layers`, and `agent`, plus the `all` and `default` groups (base and agent only; the build scripts bake each target on its own and bake `layers` only when a set is selected)
- `commands/`: user-facing host commands for launch, smoke-test, volume pruning, session history reset, and baked-skill refresh
- `shell/`: sourceable shell libraries (`powbox.sh`, `powbox.ps1`) that expose the short helpers (`cc`, `cx`, `cm`, `agent-*`) from a single profile line
- `scripts/`: shared internal build, launch, and smoke-test helpers
- `docker/shared/container-agent.md.tmpl`: shared agent instruction template (rendered per-agent at startup); the build stages it, plus the selected layer set's `agent-notes.md`, into the gitignored `.powbox-staging/` that the agent image copies from (`scripts/stage-agent-template.{sh,ps1}`)
- `docker/shared/agent-reference/`: on-demand [agent reference files](#agent-reference-files) baked at `/usr/local/share/agent-reference/`: the tool list, the helper and filesystem detail the instruction file only points at, and the [known-limitations document](docker/shared/agent-reference/known-limitations.md); the build stages them, plus the selected layer set's `agent-reference/` contributions, into `.powbox-staging/agent-reference/` (`scripts/stage-agent-reference.{sh,ps1}`)
- `docker/shared/entrypoint-agent.sh`: the unified entrypoint — selects the primary agent, seeds every agent at startup, then hands off to `entrypoint-core.sh`
- `docker/shared/entrypoint-{claude,codex}-hook.sh`: per-agent config-seeding hooks, run in full for every agent at startup
- `docker/claude/agent-container/`: Claude-specific seed assets baked into the image at `/home/node/.agent-container/claude/` (statusline script, statusline settings overlay, settings defaults, key-binding defaults; no skills or workflows — those all arrive via the `dev-skills@roubtec` plugin)
- (the Codex seed dir `/home/node/.agent-container/codex/` has no in-tree source anymore: its `skills/` are copied entirely from the `Roubtec/agent-skills` staging clone at build time)
- `docs/`: deep-dive design chapters (architecture, entrypoint & runtime, worktree `node_modules` hardlinks, skills refresh & provenance, rootless Podman, the [smoke tests](docs/smoke-tests.md), [agent reference files](docs/agent-reference.md)) — referenced from the relevant README section and from [AGENTS.md](AGENTS.md), read on demand rather than front-loaded

## Build Modes

Cached builds are the default.

Use the root build wrappers to rebuild the images you need. Build targets are `base`, `layers`, `agent`, and `all`:

- `base` builds `powbox-agent-base:latest` only.
- `layers` builds the selected [layer set](#layer-sets) into `powbox-agent-layers:latest`, always, building the base first when it is missing; it fails when no set is selected.
- `agent` builds `powbox-agent:latest`, first building the base when it is missing and, with a set selected, baking the layer-set image when it is not current.
- `all` builds the base, then the layer-set image when a set is selected, then the agent.

`--no-cache` applies to the images a target always builds: on `agent` it covers the agent's own layers, while a base or layer-set image it has to build on the way still comes from cache. `--pull` re-pulls the upstream image the base is built FROM; on `layers`, `agent` and `all` it refreshes the base first, and the images above follow it.

Both `--claude-version` and `--codex-version` feed the single `agent` image. The Dockerfile installs Codex directly on its parent (the base, or the layer-set image), stable shared-linter layers above it, and Claude above those, so bumping the Claude version (the common, frequent case) busts only the Claude layer and the cheap asset/entrypoint layers above it, while the Codex and linter layers underneath are reused from cache. Bumping the Codex version rebuilds the linter and Claude layers on top as a side effect — an accepted, rarer cost. `agent-update` exploits this by pinning each agent binary's version per build (see [Profile Shortcuts](#profile-shortcuts)).

Examples:

```bash
./build.sh base
./build.sh layers
./build.sh agent
./build.sh agent --claude-version latest
./build.sh agent --codex-version latest
./build.sh agent --codex-version latest --no-cache
./build.sh base --no-cache --pull
./build.sh agent --muse-version latest
```

### Optional third harness: Muse Code

Meta's [Muse Code](https://dev.meta.ai/docs/muse-code) CLI can be baked in as an optional third harness beside Claude and Codex.
It is off by default (`MUSE_VERSION=none`), because the single static binary adds about 0.5 GB to the image and is only useful with a Muse subscription or a Meta Model API key.
An image that bakes it treats it like the other two: `cm` launches it as the primary agent (see [Launching Muse](#launching-muse) below), and a Claude or Codex session can ask it for a second opinion.
An image built without it has no Muse anywhere, and `cm` refuses with the build command that adds it.
An image that baked Muse before `cm` existed carries it for reviews only, so `cm` refuses that one too until `build.sh agent` (which keeps the image's Muse version choice, `latest` or a pinned release) rebuilds it.

Opt in once with `--muse-version` (`-MuseVersion` on `build.ps1`); the image then remembers the choice. A build that is not told otherwise reads what `powbox-agent:latest` was built with (its `powbox.muse.version` label) and keeps it, so every later `build.sh`, `agent-update` or `agent-full-rebuild` keeps Muse without a flag or a variable. The fallback order is: the flag, then `POWBOX_MUSE_VERSION` if exported, then the existing image's choice, then `none`:

```bash
./build.sh agent --muse-version latest             # opt in; later builds keep it
export POWBOX_MUSE_VERSION=latest                  # optional standing override (shell profile)
./build.sh agent --muse-version 1.4.18-R8587.1     # pin a release
./build.sh agent --muse-version none               # build without it again
```

The value is `none`, `latest`, or a full release id as the stable channel prints it (`curl -fsSL https://api.meta.ai/muse-code/channels/muse-stable`).
`latest` is resolved when the fetch stage runs and Docker then caches it, so a hand-run `./build.sh agent --muse-version latest` does not by itself move to a newer release; `agent-update` does, because it pins the release id.

Once an image carries Muse, opting in is set-and-forget: `agent-check-updates` and `agent-update` show a `Muse` row beside Codex and Claude, offer the update when the stable channel publishes a newer release, and carry the baked release forward on every other rebuild — no flag or variable needed.
Because the build scripts make that decision, and they always run from disk, it holds even when `agent-update` runs in a long-lived shell that sourced `shell/powbox.sh` before Muse support existed.
`POWBOX_MUSE_VERSION` then only matters at the edges: set it to `latest` on a machine whose image has no Muse yet and the next `agent-update` adds it, set it to a full release id to hold that release, or set it to `none` to drop Muse: while the image still carries it, the update check then shows a pending `-> none (removal requested)` row, and `agent-update` rebuilds without it.
When the stable channel cannot be read, the row shows the latest release as unknown and every rebuild keeps the baked one.
`agent-image-info` shows what the image was built with, exactly as it does for Claude and Codex: the release id once `agent-update` has pinned one, or `latest` for an image hand-built with `--muse-version latest` (the update check reads the real release from the binary either way).
The binary is fetched in its own build stage, verified against the size-and-sha256 release manifest, and copied in above the Claude layer, so a Claude or Codex bump never downloads it again and a Muse bump never reinstalls them.

After the first launch of a Muse-enabled image, log in once from any container shell with `muse login` (a device-code flow: approve the printed code in a browser on any machine).
The login and Muse's settings live on the shared `muse-config` volume (`/home/node/.config/muse`), so every container and every agent reuses it; `META_API_KEY`, when exported on the host, is passed through and outranks the stored login.
Muse's own data directory, `~/.local/share/muse`, where it keeps its sessions, is per container: a Muse container (`cm`) keeps it on its own `agent-muse-<container>` volume, and in a Claude or Codex container, where only Muse reviews write to it, it lasts as long as the container.
Contributor mode (Meta may train on your content in exchange for a larger allowance) follows whatever you saved in Muse's own `/settings`; powbox does not override it.
A headless `muse exec` writes to the checkout without asking unless it is told otherwise, so the raw one-shot form the agents are given is `muse exec --prompt-file <file> --disable-write --no-foreign-personal-context < /dev/null`: no file-writing tools and a read-only instruction, with the shell still available for `git show`. That is strong encouragement rather than an enforced sandbox.
On plans that include it, `--model muse-wonder-full-1.0` selects the stronger model; `muse-wonder-1.0` is the default and the fallback.
`peer-review-run --provider muse` wraps all of that behind the same result contract as the other two reviewers: it passes those flags, prefers `muse-wonder-full-1.0` and spends its next attempt on `muse-wonder-1.0` when the plan lacks the former (also at `--attempts 1`), and reports a logged-out or exhausted account as `unavailable`, as it does an account whose model catalog comes back empty (`model catalog has no visible models`): `muse usage` can succeed while Meta serves that login no models from the network it runs on, and then no model, the fallback included, will run. When Muse's settings name a forward proxy, the helper probes it first and reports an unreachable one as `unavailable` within seconds, because `muse exec` itself keeps retrying such a proxy for many minutes. Export `MUSE_CONTRIBUTOR_MODE=0` or `=1` to override Contributor mode for one run without touching the saved setting.
[docs/muse-code-notes.md](docs/muse-code-notes.md) keeps the field notes: how to tell the `unavailable` causes apart, the network-filtered model catalog, the settings file, headless `muse exec` pitfalls, and what Muse reads when it runs as the primary agent.

#### Launching Muse

`cm` is to Muse what `cc` and `cx` are to Claude and Codex: it starts a `muse-<project>` container whose session is `muse --yolo` (approvals and Muse's own sandbox off, the workspace trusted; the container and its firewall are the boundary, as for the other two).
It takes the same flags, apart from the Codex-only `--exec`, and has the same companions: `cmi <name>` resumes a named self-hosted instance and `cm-list` lists Muse containers.
Log in once with `muse login` from any container shell (`cm --shell` works before the first login); the login is shared with every other container through the `muse-config` volume.

At startup the entrypoint renders the same container instruction file the other agents get to `~/.config/muse/AGENTS.md`, which Muse reads as its user-level rules in every session.
While that file exists Muse no longer falls back to another harness's personal rules (`~/.claude/CLAUDE.md`), which would tell it that it is Claude.
A rules file you had already created there (Muse's `/rules import` writes to that path) is kept once as `AGENTS.md.pre-powbox.bak` before the first render; like the other agents' instruction files, the rendered one is powbox's to rewrite at each image update.
The file lives on the shared volume, so a Muse peer review reads it too.

Muse needs no skill palette of its own: it reads `~/.agents/skills`, where the Codex palette is seeded, as user skills, so the `dev-skills` workflows are there, in their Codex wording.
`cm --continue` resumes the latest session for the folder when one exists and starts a fresh one otherwise.
Muse keeps its sessions under `~/.local/share/muse`, which each Muse container mounts from its own `agent-muse-<container>` volume, so they survive the container being recreated: by a `--continue` flag change (see [Resuming Sessions](#resuming-sessions)), by `--volatile`, or after `agent-prune-stopped`.
The volume is per container rather than shared like `muse-config`, because that directory also holds runtime state and a SQLite index that two running containers must not share; `agent-prune-volumes` removes it, and the history with it, once its container is gone.

### Optional peer harness: Antigravity CLI

Google's [Antigravity CLI](https://antigravity.google/docs/cli) (`agy`) can be baked in as a further optional harness, as a peer only: the other agents can call it, and `peer-review-run --provider agy` asks it for a review, but there is no launcher or shortcut that starts it as the primary agent.
It is off by default (`AGY_VERSION=none`); the binary adds about 370 MB and needs a Google AI plan that includes the CLI, or a Gemini API key.
**Mind the allowance.** One review of a real branch took about 19% of a small individual plan's weekly allowance, so check `agy usage` first. A review runs with approvals off (`--dangerously-skip-permissions`), because the CLI ends a headless run at the first command that needs one; rules in its settings file still refuse the file-writing tool, and its shell is open, like Muse's. [docs/antigravity-notes.md](docs/antigravity-notes.md) lists what the signed-in runs showed, what is still open and what to try next.

Opt in with `--agy-version` (`-AgyVersion` on `build.ps1`). As with Muse, the image remembers the choice: the fallback order is the flag, then `POWBOX_AGY_VERSION` if exported, then what `powbox-agent:latest` was built with (its `powbox.agy.version` label), then `none`.

```bash
./build.sh agent --agy-version latest     # opt in; later builds keep it
./build.sh agent --agy-version 1.6.0      # pin, or move to, a release
./build.sh agent --agy-version none       # build without it again
```

The value is `none`, `latest`, or a release tag from the project's [GitHub releases](https://github.com/google-antigravity/antigravity-cli/releases) (no `v` prefix).
Unlike Muse, nothing follows the upstream release: Antigravity publishes almost daily, so `agent-check-updates` has no row for it and `agent-update` keeps the baked release. To move to a newer one, name its tag; `latest` is resolved once and then cached by Docker.
The binary is fetched from the GitHub release in its own build stage, checked against the sha256 digest the release publishes, and copied in above the Claude layer. Its background self-update is switched off in the image.

Sign in once from any container shell with `agy login --no-browser`, which prints a URL and takes the authorization code pasted back.
The sign-in, settings and conversations live on the shared `gemini-config` volume (`/home/node/.gemini`). `GEMINI_API_KEY`, when exported on the host, is passed through, and the CLI uses it only where its settings also set `"modelProvider": "gemini"`.
`agent-image-info` shows an `agy` row for an image that bakes it.

### Layer sets

The base image is kept to what every user needs; heavier toolchains can live in an optional **layer set**, a Dockerfile under `docker/layers/<set>/` that is baked into `powbox-agent-layers:latest` between the base and the agent image. Exactly one set is selected, or none:

- No `.powbox-layers` file, or one holding only blank and `#` lines: no set. The agent image is built directly on the lean base, and no layer-set image is built.
- `full`: the maintainer's bundle in `docker/layers/full/`, the tools the lean base leaves out: the language toolchains (Go with `golangci-lint`, the .NET SDK 10, PowerShell with PSScriptAnalyzer, PHP 8.4 with composer, OPA, gitleaks, `sqlcmd`/`bcp`, and the CMake/Ninja/ccache native-build tools), PostgreSQL 19 with `pg-dev-up`, rootless Podman (see [Nested Containers](#nested-containers-rootless-podman)), and the same browser stack as `browser`. CI never builds it: the maintainer builds it by hand, and CI only checks it against the contract below.
- `browser`: a headless browser stack in `docker/layers/browser/`, for turning Marp decks, Mermaid diagrams and HTML pages into PDF or SVG: Chromium, Marp CLI, Mermaid CLI and the Playwright CLI, installed from blocks the `full` set carries identical copies of (`scripts/test-layer-sets.sh` fails when they drift), and nothing for Podman or PostgreSQL. It is a separate, smaller set, not a layer under `full`, and it is the set CI builds and smoke-tests.
- `custom`: your own set in `docker/layers/custom/`, which is gitignored apart from its `.gitkeep`. Start from a copy of a committed set; `browser` is the smaller starting point.
- Any other directory under `docker/layers/` with a `Dockerfile` can be named the same way.

Upgrading from an older checkout: tools that used to ship in the base image now live in `full`. With no set selected, the next `agent-update` or base rebuild produces the lean image without them, so if you rely on them, select `full` as shown below before you update.

```bash
# Select the maintainer's bundle (the template's one uncommented line is `full`)
cp .powbox-layers.example .powbox-layers
./build.sh agent

# Or start your own set from a copy of a committed one, and select that
cp -r docker/layers/browser/. docker/layers/custom/
echo custom > .powbox-layers
./build.sh agent
```

The selector is the first line of `.powbox-layers` that is neither blank nor a `#` comment, trimmed of whitespace; CRLF line endings and a UTF-8 BOM are accepted (in Windows PowerShell 5.1 write it with `Set-Content .powbox-layers full`, since a `>` redirect writes UTF-16). The name must match `^[a-z0-9][a-z0-9._-]*$` and `docker/layers/<name>/Dockerfile` must exist; otherwise the build and the update check fail with a message naming the value or path, rather than quietly building the lean image. The build and the update check both read the selector through `scripts/layers-select.{sh,ps1}`, so a bash shell and a PowerShell one always agree on the set.

A layer Dockerfile follows a small contract, which each committed set's Dockerfile (`docker/layers/full/Dockerfile`, `docker/layers/browser/Dockerfile`) spells out in its header:

- It declares `ARG BASE_IMAGE=powbox-agent-base:latest` before its first `FROM`, builds its final stage `FROM ${BASE_IMAGE}` (directly, or through an earlier stage that is; builder stages from other images are fine), switches to `USER root` for installs, and ends with `USER node`, the user the base ends with and the agent Dockerfile assumes. A final stage started from any other image is rejected before the build when the Dockerfile shows it plainly, and in any case right after the layer-set bake: the build checks that the image's filesystem layers start with the base's before it builds the agent on it, since the bake labels the image with the base's ID whatever it was built on. It keeps Docker's default backslash escape: an `# escape=` directive naming another character is rejected, since the check reads lines the way the default escape joins them.
- Its build context is its own directory, not the repo root, so a copied set works unchanged; a set that needs a file from the repo keeps its own copy.
- Every `COPY` and `ADD` carries `--chmod=<mode>`, no `RUN` bind-mounts the build context, and the directory holds regular files only (no symlinks and no empty directories; create those in a `RUN`). The set's digest covers file contents, not modes, link targets or empty directories, so these rules keep every build input inside what the digest sees; a violation fails the build with the offending line or path named.
- A `RUN --mount=` that is a bind mount without `from=` reads the build context, file modes included, so it is rejected. A bind is the default mount type, so `--mount=target=/ctx` counts as well as `--mount=type=bind,target=/ctx`. A bind `from=<stage-or-image>` and a `type=cache`, `tmpfs`, `secret` or `ssh` mount stay allowed; to use a set's file at build time, `COPY --chmod=<mode>` it in, or into a builder stage that a later bind mounts `from=`. The check reads the flags as BuildKit does, and treats a `type=` or `from=` it cannot settle without expanding variables or quotes as a context bind.
- It uses no `ONBUILD`. A trigger runs when the agent image is built on the layer image, from the agent build's context (the repo root), so it could read files the set's digest never sees; any `ONBUILD` line is rejected before the build, and a layer image that records a trigger anyway is refused right after the bake, before an agent is built on it.
- An optional `agent-notes.md` beside the Dockerfile is loaded into every session: it names what the set adds in a sentence and carries the set's hazards, and without it the agents find the set's tools only by probing `PATH`. See [Updating Agent Instructions](#updating-agent-instructions).
- An optional `agent-reference/` directory beside it contributes to the [agent reference files](#agent-reference-files), which the agents read on demand: the set's tool table with versions and caveats (`tooling.md`), longer guides under names of their own, and entries in the known-limitations document that hold only alongside the set's tools.
- It sets no `powbox.*` labels: the bake target stamps `powbox.layers.set`, `powbox.layers.digest` (a sha256 over every file in the set directory, from `scripts/layers-digest.{sh,ps1}`), `powbox.layers.base.id` (the ID of the base it was built on) and `powbox.commit.layers`, the base stamps its own (such as `powbox.base.selfhosted`, which the launchers read), and the agent image inherits them all. The one exception is a capability label for a tool the set installs, declared in the block that installs that tool so that deleting the block deletes the label: `full`'s Podman block declares `powbox.podman`, without which the launcher starts no image-store writer (see [Nested Containers](#nested-containers-rootless-podman)).

The `agent` target bakes the layer-set image only when it is not current: when it is missing, was built from another set, its recorded digest differs from the working tree's, or it was built on a base other than the present `powbox-agent-base:latest` (by recorded image ID, and by its filesystem layers starting with the base's). So `./build.sh base` followed by `./build.sh agent` (or `./build.sh agent --pull`) rebuilds the set on the new base before the agent, and an unchanged set is reused as is. The `all` and `layers` targets always bake it, from cache unless `--no-cache` is given.

`agent-check-updates` reports a `Layers` row comparing the set the running agent image was built from with the one selected now, and `agent-update` rebuilds a stale set through the `agent` target, from cache and without touching the base (see [Profile Shortcuts](#profile-shortcuts)).

A base baked at a new commit with an unchanged recipe changes only the base's labels, not its filesystem layers. The layer-set image built on it is then not current, because the base's ID moved, and is baked again; its steps are expected to come out of the cache with new labels only, and so are the agent's install layers when the build pins the same versions as the one before. That expectation rests on BuildKit keying a child's steps on its parent's layers and configuration rather than on the parent's image ID.

Switching from a set back to no set leaves `powbox-agent-layers:latest` behind, unused. It is not deleted automatically; remove it with `docker image rm powbox-agent-layers:latest`.

### Iterating on a baked script without a rebuild

The shared helper scripts in `docker/shared/` (e.g. `entrypoint-core.sh`, `seed-workspace.sh`, `fix-workspace-perms.sh`) are `COPY`d into the **base** image at `/usr/local/bin/`, so the normal way to test an edit is a base rebuild (~13 min). For a faster behavioral loop on a single script, bind-mount your host copy over the baked path with a raw `docker run` instead of rebuilding:

```bash
# Drive one baked script directly against the current image, with your edit live.
docker run --rm \
  -v "$PWD/docker/shared/seed-workspace.sh:/usr/local/bin/seed-workspace.sh:ro" \
  --entrypoint /usr/local/bin/seed-workspace.sh \
  powbox-agent:latest <args...>
```

This is how the self-hosted smoke test exercises `seed-workspace.sh` (`scripts/smoke-test-selfhosted.sh`, Stage B). It validates one script in isolation, not the full entrypoint chain — once the behavior looks right, do a real `./build.sh base` before relying on it.

## Updating Agent Instructions

Container instructions for both agents are generated from a single shared template (`docker/shared/container-agent.md.tmpl`).
The template is baked into the unified image once per agent (at `/home/node/.agent-container/<agent>/agent.md.tmpl`) and rendered with agent-specific variables at container start.

The core template describes the lean agent image, `powbox-agent` built with no layer set selected. A [layer set](#layer-sets) documents what it adds in a hand-written `docker/layers/<set>/agent-notes.md`, which is optional and is never derived from the set's Dockerfile. Before every `agent` or `all` build, `scripts/stage-agent-template.{sh,ps1}` writes the template the image bakes to the gitignored `.powbox-staging/agent.md.tmpl`: the core template unchanged, followed, when a set is selected and its notes hold more than whitespace, by a blank line, the heading ``## Additional tooling from the `<set>` layer set``, a blank line and the notes. The notes are normalized to LF (a leading UTF-8 BOM, leading blank lines and trailing whitespace are dropped) and the file ends with exactly one newline, so the same inputs always stage the same bytes and Docker's cache for that `COPY` stays warm. With no set selected, or a set without notes, the staged file is the core template byte for byte; the core template's "Tooling" section tells the agents that such a section may follow, and to check with `command -v` before concluding that a tool is missing, since a set without notes can add tools the agents are not told about. The `base` and `layers` targets do not stage anything, and a standalone `docker build` of the agent image fails at the `COPY` without the staging step, as it does without `.agent-skills-src`.

The hooks render the template with `envsubst` limited to `${AGENT_NAME}`, `${AGENT_AUTONOMY_FLAG}`, `${AGENT_CONFIG_DIR}` and `${AGENT_PEERS}`, so the notes can use those four on purpose (in either the `${NAME}` or the `$NAME` form), and any other `$` in them, such as `$HOME` or `${PATH}`, reaches the agents as written.

The notes live in the set directory, so editing them changes the set's digest: `agent-check-updates` reports the set as stale, and `agent-update` rebuilds through the `agent` target. The layer-set image is rebaked on the way, and its steps are expected to come out of the cache, because a set's Dockerfile has no reason to `COPY` its own notes; then only the agent's seed layers and those above them change. The rebuilt image carries a new build epoch, so the next container start re-renders both agents' instruction files.

After editing the template or a selected set's notes, rebuild the agent image for the changes to take effect:

```bash
./build.sh agent
# or rebuild everything (base, the layer-set image when a set is selected, agent)
./build.sh
```

Alternatively, pass `--build` (or `-Build` in PowerShell) to the launch command to rebuild before starting:

```bash
cc --build
cx --build
```

No volume cleanup is needed — the entrypoint conditionally re-renders the template on container start when the image epoch is greater than or equal to the last-written volume epoch.

### What Belongs in the Instruction File

The rendered instruction file is loaded into every session of both agents, in every project, so every sentence in it is paid for whether or not the session needs it. The core template and a set's notes therefore hold only two things: the hazards, meaning the places where a mistake is silent or destroys someone's work, and pointers to the [reference files](#agent-reference-files) that hold the rest. One test decides where a sentence goes: would an agent that has not read it do damage, or waste a session, with no signal that would send it looking? If so, it stays in the template or the notes, and should cost about a sentence. Material an agent would look up when the need shows itself (which tool converts a PDF, why a helper refuses a state, the shape of a helper's JSON) goes in a reference file. What the tool's own help or error message already says, and what an agent does without being told, goes nowhere.

A pointer names the situation that makes the read worthwhile, not merely the file. It must also read sensibly where the file is missing: the instruction file lives on a config volume that containers built from different images share, and whichever started last rendered it, so a session can read a pointer, or another image's set notes, in a container whose image lacks what they name. The template says so once and sends the agent to `command -v` and `--help`; the reference files are baked, so they always describe the image that holds them.

`scripts/test-agent-instructions.sh` holds the two halves together for the lean image and every committed set: every reference file the staged instruction file names is staged and every staged one is named, no reference file uses a template variable, the tool rows state the versions the Dockerfiles pin, and each hazard is still in the template or the notes, checked by one distinctive token. Dropping a hazard on purpose means removing its line from that suite, where a reviewer sees it.

### Agent Reference Files

Material the agents read only when a situation calls for it is not part of the instruction file. It is baked into the agent image at `/usr/local/share/agent-reference/`, the same path for both agents, from `docker/shared/agent-reference/` plus the selected layer set's optional `docker/layers/<set>/agent-reference/`, which `scripts/stage-agent-reference.{sh,ps1}` stage into `.powbox-staging/agent-reference/` before every `agent` or `all` build. A set's file named like a core file is appended to it under ``## Contributed by the `<set>` layer set``, and a file with a name of its own is added beside the core files. Nothing there is seeded into a config volume or rendered, so a session always reads what describes its own image; a change reaches containers through a rebuilt image. See [docs/agent-reference.md](docs/agent-reference.md) for the rules.

The core files are `tooling.md` (what is baked, with versions and caveats; a set's tool table is appended to it), `git-helpers.md` (GitHub authentication, `gitcat`, `gh-review-threads`, the disposable-clone pair), `worktree-helpers.md` (the `wt-*` helpers, what each refuses and why, and which surfaces parallel work shares), `environment.md` (the filesystem layout and the firewall) and `known-limitations.md`. The `full` set adds `local-postgresql.md` and appends to `tooling.md`, `environment.md` and `known-limitations.md`; the `browser` set appends its tool rows to `tooling.md`. These files are copied, not rendered, so they cannot use the template's variables.

One of them is the [known-limitations document](docker/shared/agent-reference/known-limitations.md): limitations that were verified and accepted on purpose (upstream behaviour, deliberate design choices, and reports never reproduced), each with why it is accepted and what would reopen it. An agent writing a retrospective or a friction report reads it and leaves out what it lists, or reports only what is new about it. It follows a tool-neutral convention, defined in [docs/agent-reference.md → "The known-limitations convention"](docs/agent-reference.md#the-known-limitations-convention), and the agent image sets `AGENT_KNOWN_LIMITATIONS` to the baked file, so a report-writing skill finds it through that variable without knowing it runs in powbox. It is not a bug list: an open gap with a trigger for revisiting belongs in `tasks/deferred/`.

## Agent Skills

Every skill both agents use lives in the [`Roubtec/agent-skills`](https://github.com/Roubtec/agent-skills) repo — the single source of truth. That includes `enable-worktrees` and `session-learnings`, which used to live in this repo as powbox-specific skills and were forfeited to agent-skills along with the `wf-*` Claude dynamic workflows. Skills still reach the agents through **two delivery channels**, split by runtime rather than by source ownership.

One skill is deliberately not part of that palette: [`.claude/skills/learnings-sweep/`](.claude/skills/learnings-sweep/SKILL.md) is a maintainer skill for this repository itself, loaded by Claude Code as a project skill when a session runs in the powbox checkout and shipped in no image. It harvests the reports `session-learnings` leaves on throwaway branches across the repositories that use powbox: its `collect.sh` gathers them into a local-only branch and deletes the source branches under a lease, and the skill then walks the triage into tasks for whichever repository each finding belongs to. `scripts/test-learnings-sweep-collect.sh` pins the collection and deletion guards.

| Channel | Delivers | Source of truth | How it updates |
|---|---|---|---|
| **Plugin** | the full shared skill palette (and the `wf-*` dynamic workflows) to Claude as the `dev-skills@roubtec` plugin, and — synced from the same marketplace clone — Codex's copies of the skills | `Roubtec/agent-skills` | `dev-skills@roubtec` marketplace plugin — installed/refreshed by a detached post-firewall bootstrap at every agent-container start (only the short-lived image-store writer skips it); on primary-Claude launches a short bounded wait before the agent launches means a warm refresh usually applies **this** session (a Codex prompt never uses the plugin, so it does not wait — the refresh lands next session; cold volume: first session needs `/reload-plugins` or a restart). The same detached bootstrap **also syncs the Codex copies** of the skills from the plugin's freshly-refreshed marketplace clone into the codex-config volume (a local, no-network sync ordered after the clone refresh; SHA-gated to a byte-for-byte no-op when unchanged), so Codex converges on the same `agent-skills` commit at the same container-recycle cadence instead of the image-bake cadence |
| **Bake + seed** | the full Codex skill palette, as the offline/first-boot baseline | `Roubtec/agent-skills` (fetched in full at build time) | baked into the image, seeded onto the codex-config volume, refreshed by `agent-update-skills` |

The shared palette is: `address-review`, `address-tasks`, `address-tasks-serialized`, `address-reviews`, `enable-worktrees`, `rebase-stack`, `resolve-open-questions`, `review-tasks`, `session-learnings`, `write-tasks`.

**Why the split:** the skills are consumed by colleagues too (outside powbox), so they are released from a single repo (`Roubtec/agent-skills`) as a Claude marketplace plugin — one source of truth, one release channel. Codex has no plugin runtime, so its copies are carried by the image bake (baseline) and kept current by the start-time clone sync.

### End state per agent

- **Claude in powbox:** the whole palette as `/dev-skills:<name>` (plugin), plus the `wf-*` workflows as `/dev-skills:wf-<name>` — nothing baked or seeded.
- **Codex in powbox:** the same palette, all seeded from the bake and refreshed by the clone sync.
- **Colleagues (Claude outside powbox):** the plugin only.

**Invocation note:** the plugin skills are namespaced — `/dev-skills:address-review`, `/dev-skills:session-learnings`, and so on. Implicit invocation is unaffected: each skill's `SKILL.md` description still drives the model-side Skill-tool match, prefix or not. On Codex the seeded skills keep their bare form (`$address-review`, `$enable-worktrees`, ...). A `claude-config` volume seeded before the forfeit can still carry the old unnamespaced Claude copies of `enable-worktrees`/`session-learnings` (and seeded `wf-*.js` workflows); `agent-update-skills --prune` retires them.

### Plugin channel — the whole Claude palette (skills and `wf-*` workflows)

At container start `entrypoint-core.sh` launches `/usr/local/bin/seed-claude-plugins.sh` (baked from `docker/shared/seed-claude-plugins.sh`; best-effort, bounded) — immediately **after** the firewall init and fully **detached**, on every launch, whether Claude is the primary agent or not (the one exception is the short-lived image-store **writer** container, `POWBOX_IMAGE_STORE_ROLE=writer`, which is reaped as soon as its seeding command exits and so never spawns it): it adds the `Roubtec/agent-skills` marketplace and installs the `dev-skills@roubtec` plugin the first time, then on every later start refreshes it to keep it current — running `claude plugin marketplace update roubtec` **and** the follow-up `claude plugin update dev-skills@roubtec` (a marketplace refresh alone only updates the catalog listing; the `plugin update` is what pulls the new skills into the installed cache). The agent-skills manifests carry no version field, so **every commit on `main` is a new SHA-version** — merging a change to `agent-skills` main *is* the release. No claude CLI invocation ever runs on the entrypoint's critical path — the detachment is load-bearing, because the claude CLI hangs when invoked with the container TTY as stdin (see `seed-claude-plugins.sh`). Freshness is still usually same-session: on primary-Claude launches the entrypoint ends with a short bounded wait (up to `POWBOX_PLUGIN_WAIT` seconds, default 4; `0` disables) polling for the detached run's done-marker, and since the refresh overlaps the rest of startup, a typical warm keep-current (~2–3s) finishes inside that window — before Claude enumerates plugins — so its updates apply **this** session. Past the cap the session starts on the volume's current plugin state: a **cold** (fresh) `claude-config` volume's install usually outlives the window, so the first session lacks the `/dev-skills:*` skills — run `/reload-plugins` (or restart) once the bootstrap finishes, typically within seconds — and a slow warm refresh lands one session late. A deliberately disabled plugin is respected and never re-enabled; an offline start logs a skip and self-heals on a later online start. Progress goes to `.powbox-plugin-bootstrap.log` on Claude's config volume (`$CLAUDE_CONFIG_DIR`, i.e. `~/.claude`).

**Codex piggybacks the same channel.** The plugin bootstrap keeps a full clone of the `Roubtec/agent-skills` marketplace on the shared `claude-config` volume (`~/.claude/plugins/marketplaces/roubtec/`) and refreshes it every start — and that clone carries `codex/dev-skills/skills/`, Codex's copies of the same shared palette (including `enable-worktrees` and `session-learnings`, which arrive via the clone like every other skill since the forfeit). So `entrypoint-core.sh` chains `/usr/local/bin/sync-codex-skills.sh` (baked from `docker/shared/sync-codex-skills.sh`) directly after the detached plugin run: a **local** sync from that freshly-refreshed clone into the codex-config volume's skill dir (`~/.codex/agents/skills/`), with no network op of its own. It runs as a **separate** process ordered after the clone refresh, so Claude's bounded plugin wait — which fires on the plugin run's own done-marker before the sync starts — never gates on it; Codex needs no wait anyway, because it observes skill-file changes live and picks up a mid-session refresh. The sync reuses the `.powbox-seeded` marker semantics of the bake + seed channel below: it only overwrites a skill powbox owns (marker present), never a user-adopted copy (marker deleted), and it only ever touches skills the clone carries. It is **SHA-gated**: each refreshed marker records the synced `agent-skills` commit as `agent_skills_commit=<sha>` plus `channel=plugin-clone`, alongside the `source=Roubtec/agent-skills#codex/dev-skills/skills/<name>` upstream path every seeded item carries, and a start where the clone HEAD already matches writes nothing (Codex warns loudly when skill files change under a running session, so an unchanged palette must be a byte-for-byte no-op). Best-effort: a cold `claude-config` volume with no clone yet logs a skip and leaves the image-baked Codex copies in place. Its progress appends to the same `.powbox-plugin-bootstrap.log`.

### Bake + seed channel — the Codex palette

The Codex skill palette is baked into the unified image as the offline/first-boot baseline (Codex has no plugin runtime). The source is `Roubtec/agent-skills` in full: `scripts/build-image.*` fetches `codex/dev-skills/skills/` from that repo's main at build time (into the gitignored `.agent-skills-src` staging dir) and copies it to `/home/node/.agent-container/codex/skills/`, which the Codex setup hook reads via `AGENT_SEED_DIR`; each skill ships an `agents/openai.yaml` for UI labels and default prompts. The agent-skills snapshot SHA is recorded on the image (`powbox-provenance` / `/home/node/.powbox/agent-skills.commit`). Nothing is baked or seeded for Claude anymore — its skills and workflows all come from the plugin channel above.

At container start, the Codex entrypoint hook seeds the baked skills into `$HOME/.agents/skills/` (backed by the `codex-config` volume via a `~/.agents → ~/.codex/agents` symlink seeded by the entrypoint) from the same epoch-gated block that re-renders the agent instruction template.

Seeding is no-clobber at the skill-directory level: existing skill folders are never overwritten, so user-modified copies are preserved.
This also means a rebuilt image with updated skill text does *not* replace the stale copies already on the volume. To push the latest baked skills onto the volume after a rebuild, run `agent-update-skills` (or `commands/update-skills.*` directly) — it copies each baked skill over the volume copy in one throwaway container, so you no longer need to enter a container, delete skills by hand, exit, and relaunch to re-seed. It works whether or not any agent containers are running (they share the volumes); skills you authored on the volume that are not baked into the image are left untouched. In practice the start-time clone sync (plugin channel above) usually refreshes the Codex copies first anyway. See [Refreshing Skills](#refreshing-skills) below.

Every skill powbox seeds carries a hidden `.powbox-seeded` ownership marker (recording the image build epoch, the powbox commit that built it, and the item's upstream source as `source=<owner>/<repo>#<path>` — e.g. `source=Roubtec/agent-skills#codex/dev-skills/skills/<name>` — so one `cat` tells you where to fix a defect you find in a seeded skill). The marker means *"powbox owns this copy"*: the refresher may overwrite or prune a marked skill, while a folder **without** the marker is treated as user-authored and is never touched. To adopt a seeded skill as your own (fork-and-keep), delete its `.powbox-seeded` (or rename the folder), and powbox leaves it alone for good. A `claude-config` volume seeded before the custody changes still carries stale marked Claude copies — the 8 shared skills (pre-015b seeds) and, since the forfeit, `enable-worktrees`, `session-learnings`, and the `wf-*.js` workflows; `agent-update-skills --prune` retires exactly them (they are marked but no longer baked), leaving the plugin as their only Claude source.

Per-repo skills (e.g. `.claude/skills/<name>/` or `.agents/skills/<name>/`) still take precedence at invoke time, so any repo can override an individual skill without losing the rest.
User-added skills in the same volume directory are unaffected by image rebuilds.

Each agent discovers its skills at startup and includes their `SKILL.md` frontmatter in the model-visible skills list, where the description drives implicit invocation. Codex accepts the explicit bare form (`$<skill-name>`); Claude invokes everything under the plugin namespace (`/dev-skills:<skill-name>`, e.g. `/dev-skills:address-review`), per the "Invocation note" above.

### Claude Dynamic Workflows

The `wf-*` Claude-only [dynamic workflows](https://code.claude.com/docs/en/workflows) — JavaScript orchestration scripts the runtime executes in the background, spawning and sequencing subagents at scale, reimagining the orchestration-heavy skills (`address-tasks`, `address-review`) as code instead of prose — live in `Roubtec/agent-skills` (`plugins/dev-skills/workflows/`) and are delivered by the `dev-skills@roubtec` plugin, invoked namespaced (`/dev-skills:wf-address-tasks`, `/dev-skills:wf-address-review`). Powbox no longer bakes or seeds them (it used to seed them into `~/.claude/workflows/`; `agent-update-skills --prune` retires those seeded copies and their `.<name>.js.powbox-seeded` sidecar markers from older volumes). Codex has no workflow runtime, so there is no Codex sibling.

What stays powbox's to document is the worktree contract the workflows depend on. The runtime's built-in `agent(..., { isolation: "worktree" })` is deliberately **not** used: it creates a fresh temporary worktree per agent at a runtime-chosen path (default `.claude/worktrees/`, a tmpfs shadow here), started from the repository's default branch — so it can't honor powbox's `.worktrees/$CONTAINER_NAME/<slug>` convention (the per-container subdir on the project's `.worktrees` storage, which on a JS/powbox launch also carries the pnpm hardlink store, and which bounds what the `wt-*` helpers reap — see [Git Worktree Parallel Development](#git-worktree-parallel-development) for what that subdir does and does not isolate), and a separate default-branch worktree per agent would hide an implementer's commits from its reviewer. Instead `wf-address-tasks` has its agents create and reuse explicit convention worktrees through the same image-baked `wt-bootstrap`/`wt-enter`/`wt-remove` helpers the `address-tasks` skill uses — the workflow owns control flow (waves, round caps, gating) as deterministic JS, spawned agents own judgment, and the baked helpers own the git/worktree mechanics — while `wf-address-review` is a single-PR sequential pipeline, so every stage shares the one checkout on the PR branch. The workflows therefore require an image new enough to bake the `wt-*` helpers; their bootstrap stage detects an older image and reports a blocker instead of hand-rolling git.

Two read-only helpers on the image's `PATH` support workflow iteration without changing the harness: `wf-check <script.js>` validates the runtime's first-statement literal `meta` contract with matching pinned parser/walker packages and compiles the rest as a strict parameterless async body whose hooks are runtime globals (so top-level `await`/`return` and local hook-name bindings are accepted while syntax errors retain source line numbers), including the compiler pass that reserves `__wRg$` identifier names and rejects `await using`; `wf-status <runId-or-transcript-dir>` combines the run snapshot, `journal.jsonl`, and agent files into best-effort phase/agent/final-return status. The snapshot and journal are Claude-owned formats, so a killed run can legitimately show unknown labels or no final return; missing and truncated artifacts become warnings rather than making status inspection fail.

### Refreshing Skills

This covers the **bake + seed channel only** — today, the Codex palette. All Claude skills and the `wf-*` workflows are delivered by the `dev-skills@roubtec` plugin (see above), which the detached entrypoint bootstrap installs on a cold volume and refreshes at each later agent-container start (a warm refresh usually finishes within the entrypoint's short bounded wait and applies to the imminent session; a cold install or slow refresh lands next session start, or after `/reload-plugins`); `update-skills.*` neither seeds nor refreshes anything for Claude, and on a `claude-config` volume seeded before the custody changes it reports every previously-seeded Claude item — the 8 shared skills, `enable-worktrees`, `session-learnings`, and the `wf-*.js` workflows — as obsolete seeds that `--prune` removes (the orphan sweep runs even though the image no longer carries any baked Claude source dirs).

Because seeding is no-clobber, editing a skill in this repo and rebuilding the image is not enough — the volumes still hold the previously-seeded copy. `commands/update-skills.*` closes that gap by copying the freshly baked skills over the volume copies in a single throwaway container, replacing the old manual dance (enter a container, delete skills, exit, relaunch to re-seed).

It seeds from whatever is in `powbox-agent:latest`, so rebuild the image first (e.g. `cc <project> --build`, `agent-update`, or `build.sh agent`) so the baked skills reflect your edits. The config volumes are shared by every agent container, so this works whether or not any containers are running — a running agent picks up a refreshed skill the next time that skill is invoked (restart it for certainty).

The command prints a plan (how many skills it will seed and refresh), then applies it. Using the `.powbox-seeded` ownership marker it also handles two edge cases:

- **Conflicts** — an *unmarked* folder whose name collides with a baked skill is ambiguous (a legacy seed from before markers, or a skill you authored/forked). It is **never overwritten silently**; it is reported and left untouched. Resolve it with `--adopt-all` (take the baked version and start tracking it) — but only if it is a stale seed, not your own work; otherwise rename your folder first.
- **Obsolete seeds** — a *marked* skill that is no longer baked into the image is reported, and removed only with `--prune`.

With a terminal attached you are prompted before adopting or pruning; the flags pre-approve those non-interactively. Skills you authored (no marker) are never reported, adopted, or pruned.

```bash
# Preview the plan (seed / refresh / conflicts / obsolete) without changing anything
./commands/update-skills.sh --dry-run

# Refresh the baked skills onto both config volumes (prompts before adopt/prune on a TTY)
./commands/update-skills.sh

# Non-interactive: also drop obsolete seeds and take baked versions of conflicts
./commands/update-skills.sh --prune --adopt-all
```

On PowerShell the flags are `-DryRun`, `-Prune`, `-AdoptAll`:

```powershell
.\commands\update-skills.ps1 -DryRun
.\commands\update-skills.ps1
.\commands\update-skills.ps1 -Prune -AdoptAll
```

If you are using the profile shortcuts described below, the same script is exposed as `agent-update-skills` (flags forwarded). `agent-update` also offers to run it for you right after a successful image rebuild.

### Image provenance

Each image records the powbox commit it was built from, so you can tell whether a running image predates repo changes even when the agent binaries themselves are current. Because the build is layered, a piecemeal-updated image can carry up to **four** distinct commits: the base image and the layer-set image (when a set is selected) each have their own, and the Claude layer can be rebuilt without touching the Codex layer below it.

The commit that built each layer is recorded two ways:

- **Image labels** `powbox.commit.{base,layers,codex,claude}` (plus `powbox.{codex,claude}.version` and the set's `powbox.layers.{set,digest}`) for host-side `docker image inspect`. The host helper `agent-image-info` prints them alongside your working-tree HEAD, and `agent-update` shows the same block before asking to rebuild. The base and layer-set commits mean "last baked at this commit", which is not always the commit that last changed their content: a cached rebake at a new commit moves them.
- **Baked files** `/home/node/.powbox/{base,codex,claude}.commit` for in-container reading, all written by the agent image's top metadata layer (`base.commit` from the base's label, which the agent also restamps as its own, so the two always agree; the base image itself carries its commit as a label only). The `powbox-provenance` command prints them; an agent in the container can diff the building commit against the powbox repo (`git -C <powbox-repo> diff <claude-commit>..HEAD`). The layer-set commit has no file and is visible host-side only.

The Codex commit is special: stamping it inside the Codex install layer would bust that layer's cache on every commit (defeating the Codex-below-Claude ordering), so the build script computes it — using `HEAD` when that layer rebuilds and carrying the previous value forward when it is reused, judged by the agent's parent's layers and inherited configuration plus the Codex version — and records it only in the top metadata layer. A `-dirty` suffix marks an image built from an uncommitted worktree. No automated decision is made from these commits; they are introspection only.

## Runtime

Both agent launch flows resolve through the same shared Compose base and the same Compose project name.

The shared GitHub and zsh-history volumes are declared once in the shared Compose configuration.

Shared volume names are kept stable to preserve existing data:

- `agent-gh-config`
- `agent-zsh-history`

The launcher also creates **per-container** volumes, keyed by the full container name (agent + project) so a project's Claude and Codex containers each get their own copy (not shared):

- `agent-nm-<agent>-<project>` → the root `node_modules` (mounted for JS/powbox projects: `package.json`, `pnpm-workspace.yaml`, committed `.powbox.yml`, or `.powbox.local.yml` with a top-level `shadow:` key; a ctx-only local config does not trigger it)
- `agent-wt-<agent>-<project>` → the `.worktrees` tree, which **also holds the durable per-worktree git metadata** (`.worktrees/.gitworktrees`, bind-mounted over `.git/worktrees` so worktrees survive container recreation), the **per-container pnpm store** (`.worktrees/.pnpm-store`, JS/powbox gate only), **the Go caches** — shared `GOMODCACHE`/`GOCACHE` (`.worktrees/.gomodcache`, `.worktrees/.gocache`) plus per-worktree golangci-lint analysis caches (`.worktrees/.golangci-cache/…`) — **the shared NuGet global packages folder** (`.worktrees/.nuget`, `NUGET_PACKAGES`), **the shared Playwright browsers cache** (`.worktrees/.ms-playwright`, `PLAYWRIGHT_BROWSERS_PATH`), and **the opt-in ccache compiler cache** (`.worktrees/.ccache`, `CCACHE_DIR`) so worktrees and expensive package/build caches survive container recreation. Mounted for the same JS/powbox gate, repos with root `go.mod`, and .NET repos with a solution/project file at the root or exactly one directory below it; matching is case-insensitive, dot-prefixed direct children count, and inaccessible, symlink, or reparse-point children are skipped. A Go- or .NET-only repo gets this volume without the `node_modules` one, so no empty `node_modules/` dir appears in the host folder. The bounded .NET predicate avoids a recursive repository scan. A layout whose only solution/project markers are deeper is not auto-detected: adding a root solution keeps the .NET-only volume shape, while opting in via `.powbox.yml` uses the broader JS/powbox gate and therefore also mounts `agent-nm-*`.

In [self-hosted mode](#self-hosted-mode---isolated) these two are replaced by a single per-**instance** `agent-ws-<container>` volume that holds the whole clone (the workspace, `node_modules`, `.worktrees`, and the stores/caches as subdirs); it is keyed per container, like the Podman storage volume below.

> The pnpm store moved from a single shared `agent-pnpm-store` volume to a per-container store inside a JS/powbox project's `agent-wt-<agent>-<project>` volume so that worktree `pnpm install` can **hardlink** package files from it instead of copying them (the store and the worktree `node_modules` must share one mount — see [Git Worktree Parallel Development](#git-worktree-parallel-development)). The old shared `agent-pnpm-store` volume is no longer mounted and can be removed with `prune-volumes`.

Agent-specific state volumes remain separate, and both are always mounted regardless of which agent is primary (required so the primary agent can invoke the other in-container — see [Cross-Agent Delegation](#cross-agent-delegation)):

- `claude-config` → `/home/node/.claude`
- `codex-config` → `/home/node/.codex`
- `muse-config` → `/home/node/.config/muse` (login, settings and rendered instruction file of the optional [Muse Code harness](#optional-third-harness-muse-code); mounted on every image, empty unless you opted in)
- `gemini-config` → `/home/node/.gemini` (sign-in, settings and conversations of the optional [Antigravity CLI](#optional-peer-harness-antigravity-cli); mounted on every image, empty unless you opted in)

A Muse container (`cm`) also mounts a per-container `agent-muse-<container>` volume at `/home/node/.local/share/muse`, Muse's data directory, which holds its session history (see [Launching Muse](#launching-muse)).

`cc` and `cx` still produce distinct, separately-resumable containers per project — the launcher selects the primary agent via `PRIMARY_AGENT` and keeps the per-agent container-name prefix (`claude-` / `codex-`, and `muse-` for `cm`), so sessions of different agents on the same repo never collide.

Both API keys are always passed through to the container — `OPENAI_API_KEY` for Codex and the optional `ANTHROPIC_API_KEY` for Claude — so that whichever agent is primary, a delegated peer invocation of the other agent can still authenticate.
Codex requires `OPENAI_API_KEY` set on the host before launching (interactively or headless); Claude optionally accepts `ANTHROPIC_API_KEY`. The key is not a *standby* credential waiting for the OAuth session to lapse: Claude Code checks `ANTHROPIC_AUTH_TOKEN`, `ANTHROPIC_API_KEY` and `CLAUDE_CODE_OAUTH_TOKEN` ahead of the stored login with no fall-through, so headless `claude -p` uses a key that merely carries a value — which is exactly why `peer-review-run` clears all three with `env -u` when it wants the subscription session. An interactive session additionally asks you to approve a detected key, so there it wins only once approved.
Claude's statusline resolves the account by asking `claude --safe-mode auth status --json` rather than reading a cached name. It shows the local part of the account address when one is available, otherwise names the credential source in play (`api key`, `env token`, `key helper`, `managed key`, or whatever else the CLI reports), and shows nothing when neither resolves — an opaque key maps to no identity without a network round trip. One caveat: the probe reports credential *precedence*, not the approval outcome described above, so a key you declined still reads as `api key` while the session actually runs on the login. It never names the wrong *account*, but the source label can overstate. The answer is cached per `session_id` (falling back to a stable key derived from which credentials are present, when a payload carries none) and refreshed at most once per ten minutes, so the ~0.5s probe does not run on every render.
That behavior — and every later statusline fix — reaches an existing container on the next start after a rebuild, on the terms below.
The seed is opinionated and yours to change, so a newer image replaces it only when the file is still byte-identical to the copy powbox wrote, proven against the `sha256=` in the sidecar marker `~/.claude/.statusline-command.sh.powbox-seeded`; an edited file is kept (with a one-line note per new image saying a newer version exists), and so is a file with no marker at all — which is every `claude-config` volume created before the marker existed.
Delete `~/.claude/statusline-command.sh` to take the baked copy in either case; the re-seed writes the marker, so subsequent rebuilds refresh it on their own.
Containers sharing the volume take turns at this through an `flock` on `~/.claude/.powbox-statusline.lock` (beside the plugin bootstrap's `.powbox-plugin-bootstrap.lock`); a start that finds another container holding it for over 2 seconds leaves the statusline as found, says so, and refreshes on the next start.
A refresh also checks again as it replaces the file, so an edit saved while it runs is normally kept: it moves the old copy aside, checks it is still the one powbox wrote, and puts it back if not; in the rare case that the path is rewritten again meanwhile, the earlier copy is kept as `~/.claude/statusline-command.sh.powbox-replaced.XXXXXX` and the start says so.
One caveat if you keep that path as a **symlink** (say, into a dotfiles checkout): a refresh moves the path aside and puts the new copy in its place, so it replaces the *link* with a regular file rather than writing through it to your target, which keeps its old contents.
That only happens when the link resolves to a file powbox can still prove is its own — an edited or unmarked target is left alone as above — but if you want the indirection preserved, re-create the symlink after a rebuild.

Either agent can be started first in a clean Docker environment.

All shared volumes are marked `external` in the Compose files and pre-created by the launch scripts on first use.

### `rm` prompts under bypass mode

`--dangerously-skip-permissions` does not cover every command: Claude Code still prompts before removing a critical path (`/`, a top-level directory, `$HOME`, the working directory or a parent of it) and before any `rm` it flags `Dangerous rm operation not ruled out`, such as a glob directly under a variable (`"$DIR"/*`), a path built from `$(pwd)` or `$(git rev-parse --show-toplevel)`, or an `rm` inside `bash -c`. An unattended session, or a background subagent, then waits on that prompt indefinitely.
On a Claude-primary launch, `entrypoint-agent.sh` therefore exports `CLAUDE_CODE_EVEN_MORE_DANGEROUSLY_SKIP_PERMISSIONS=1` into the environment `claude` starts with, which lifts those prompts in bypass mode (Claude Code 2.1.311 or later); the container is the safety boundary, and an agent may delete work in progress inside it. A value already in the container's environment is left as it is, and a Codex-primary launch does not set it, since Codex has its own approval model.
The waiver covers the launched session and its in-process subagents, not every `claude` in the container: Claude Code marks the shell its Bash tool spawns with `CLAUDE_CODE_CHILD_SESSION=1` and ignores the variable in such a child session, so a `claude -p` an agent starts from its shell (including `peer-review-run`'s Claude peer) keeps the `rm` prompts. A `claude` you start yourself in a `--shell` session is not a child session and gets the waiver.
Claude Code reads the variable only from its launch environment and ignores it in a settings `env` block, so it cannot travel through the shared `claude-config` volume, and a container started on an older image gets it only by relaunching on a rebuilt one.
It is also silently inert while any settings file or installed plugin carries a `PermissionRequest` hook, an `ask` or `deny` rule on `Bash`, `Edit` or `Read`, a `PreToolUse` hook that answers `ask`, or `blockReadsOutsideWorkingDirectories`/`blockWritesOutsideWorkingDirectories`. powbox seeds none of these, and `scripts/test-rm-prompt-bypass.sh` (Tier 0 on the source, smoke Stage 0k on the baked files) fails if a seed ever adds one; a rule you add to `~/.claude/settings.json` yourself, or a plugin you install that ships such a hook, switches the waiver off for every container sharing that volume. Claude Code's startup output says which case applies: "is set, so dangerous rm commands can run without a prompt" or "has no effect in this session".

**Docker Desktop and other WSL2 kernels.** Claude Code decides it runs on WSL when `/proc/version` names `microsoft` or `wsl` (or `WSL_DISTRO_NAME` is set), and Docker Desktop's WSL2 backend runs every container on such a kernel (`…-microsoft-standard-WSL2`), so a powbox container on a Windows host looks like WSL to it; no setting or variable turns that detection off. On WSL, Claude Code reads Windows admin policy (`HKLM` and `HKCU\SOFTWARE\Policies\ClaudeCode`) by running `/mnt/c/Windows/System32/reg.exe`, a container has no such file, and while that read goes unanswered the waiver stays inert, which the startup line reports as "has no effect while the Windows registry cannot be read for managed settings".
The agent image therefore bakes a root-owned stub at that path (`docker/shared/wsl-reg-stub.sh`) that answers every query the way `reg.exe` answers an absent key, so Claude Code concludes there is no ClaudeCode policy and the waiver applies. The claim is true of everything the container can reach, but it would also mask a ClaudeCode policy an administrator set on the Windows host, which Claude Code would otherwise fail closed on rather than read; and it relies on a path and a message hard-coded in Claude Code (2.1.332), which Stage 0k checks the installed binary still contains. A real mount at `/mnt/c` hides the stub, so a real `reg.exe` there wins.
To turn the stub off, set `POWBOX_WSL_REGISTRY_STUB=0` on the host (`$env:POWBOX_WSL_REGISTRY_STUB = '0'` in PowerShell, `export POWBOX_WSL_REGISTRY_STUB=0` in bash) before the launch that creates the container. Compose passes it in like the API keys, but only when the container is created: a launch that reuses an existing container (the default) keeps the value it was created with, so after changing it remove the stopped container (`docker rm` with the name `agent-list` shows) and launch again. Setting it for a single `claude` in a `--shell` session (`POWBOX_WSL_REGISTRY_STUB=0 claude`) works on any container. Either way the stub then answers as unreadable, and the waiver stays off just as it would without the stub. Only the exact value `0` turns it off (`off` or `false` leave it on), and the startup line shows which answer Claude Code got. Codex never runs the stub, and Claude Code runs it only on a WSL-looking kernel, so it is never run on a native-Linux host, and in a Codex-primary container only by a `claude` started there, such as a peer review, which gets the same "no policy" answer.

**Claude in Chrome.** The same variable reaches outside the container: in bypass mode it also lets Claude in Chrome act in any Chrome connected to your account without auto mode's safety check, a permission prompt, or the extension's site permissions, and Claude Code says so in a second startup line ("Claude in Chrome actions in any Chrome connected to your account can run without…"), which still appears with Chrome off. powbox therefore keeps Claude in Chrome off by default: the same Claude-primary branch exports `CLAUDE_CODE_ENABLE_CFC=0` (again keeping a value already in the container's environment), which every `claude` started through the container's entrypoint inherits (a `claude` started with `docker exec` gets neither variable, so it keeps the `rm` prompts and Chrome's safeguards), and which outranks the "Enabled by default" setting of `/chrome` and suppresses Claude Code's offer to switch Chrome on. `claude --chrome` still turns it on for one session, because Claude Code ranks the flag above the variable (read from the Claude Code 2.1.332 binary, as is the child-session rule above). The residual is that session: with Chrome on and the waiver set, Claude in Chrome runs with none of those three safeguards against your real browser and its signed-in sites, so start a session with `--chrome` only when you mean to, or start it with the waiver unset (`env -u CLAUDE_CODE_EVEN_MORE_DANGEROUSLY_SKIP_PERMISSIONS claude --chrome …`) to keep them. An `env.CLAUDE_CODE_ENABLE_CFC` you write into `~/.claude/settings.json` yourself overrides the export, so it turns Chrome back on by default, with the waiver set, for every container sharing that volume. The suite and Stage 0k also fail if the export goes missing or a seeded settings file sets `CLAUDE_CODE_ENABLE_CFC` in its `env` block.

### Shell

The default shell (`$SHELL`) is **bash**. The agent harnesses' Bash tools spawn `$SHELL` non-interactively, and the models' command prior is bash/POSIX — word-splitting on unquoted expansions, 0-indexed arrays — so running those one-shot calls under zsh just wasted turns on no-word-split and 1-indexed-array surprises. The agent path gains nothing from zsh's interactive features, so bash is the right default for it.

`zsh` is still installed and is what a human gets: it is the login shell and what `--shell` opens. The baked `~/.bashrc` and `~/.zshrc` only shape interactive sessions (history, completion, prompt) and share the `agent-zsh-history` volume; both shells inherit `PATH`, `EDITOR`, and the rest from the image environment, so changing the default shell does not change the toolchain.

### Cross-Agent Delegation

Because the unified image ships both agent binaries on `PATH` and the entrypoint seeds every agent's config at startup, the running primary agent can invoke the other agent directly inside the same container — no Docker-in-Docker, no mounted socket, no sibling container.

This is intended for delegated sub-tasks such as asking the other agent for an independent review, or handing it a self-contained piece of work.

**Credential policy for a delegated peer.** A logged-in subscription session is primary and an inherited env credential is the fallback — the reverse of the raw precedence described under [Runtime](#runtime), and powbox's own policy rather than Claude Code's behavior. `peer-review-run` is what enforces it: when a `.credentials.json` login exists it attempts that first, with `env -u` clearing all three env credentials, and retries once in key mode only if that attempt comes back `unavailable` (an expired session or a session limit) while an env credential is available. Other verdict-less outcomes — `forfeited`, `timeout`, an unclassified failure — do not switch modes: a `timeout` is retried, but in the same auth mode and out of the same two-attempt budget, so it never also becomes a credential switch. With no login on disk it starts in key mode. **One deliberate exception:** a `settings.json` `apiKeyHelper` outranks the stored login and is not cleared by `env -u`, so a configured helper still wins over the "primary" subscription session. That is left as-is on purpose. The `env -u` clearing exists to stop a *stray or stale* inherited credential from stranding an otherwise-working login as `unavailable`; a helper someone configured deliberately is not that, and honoring it is the reasonable reading of the user's intent. `docker/shared/peer-review-run` and [docs/architecture.md](docs/architecture.md) cite this paragraph as the policy's home.

The peer runs against its own seeded config (login, skills, instruction file) and shares the same `/workspace` tree — the host bind mount in dir-mounted mode, the per-instance workspace volume under [`--isolated`](#self-hosted-mode---isolated) — so it sees the same files.
The in-container instruction file (`CLAUDE.md` for Claude, `AGENTS.md` for Codex) renders a "Delegating to another agent" section listing each peer's executable and autonomy flag (e.g. `claude --dangerously-skip-permissions`, `codex --dangerously-bypass-approvals-and-sandbox`), its non-interactive one-shot form, and the best-effort semantics for delegated opinions (missing binary / failed login / exhausted usage = no opinion, not an error). Every printed one-shot form ends in `< /dev/null`, so it is safe to start as a background command exactly as written: `codex exec` reads a piped stdin into its prompt and never starts while that stdin stays open, and `claude -p` waits on it before starting. The same section names `peer-review-run` (below) as the way to run a delegated review, says to stop a peer by waiting on the helper or on a recorded PID rather than by a process-name pattern, and warns that a reviewer cannot be relied on to reach the network, so PR threads, CI logs and anything else fetched belong in its prompt.
An image built with the optional [Muse Code harness](#optional-third-harness-muse-code) lists `muse` there as a third entry, and a Muse session gets the same section listing Claude and Codex.

For the specific case of a **delegated peer review**, the baked `peer-review-run` helper (on `PATH`) wraps that invocation in one bidirectional, provider-neutral command: `peer-review-run --provider <claude|codex|muse|agy> --worktree <ABS_DIR> --prompt-file <FILE> --artifact-root <ABS_DIR> [--base <REF>] [--timeout <SECONDS>] [--attempts <N>] [--model <ID>] [--effort <LEVEL>]` runs the opposite agent read-only against a worktree with a literal prompt (fed on stdin, or as one argument for `agy`), supervises its process group under a timeout, retries a transient failure within an attempt budget (`--attempts`, two by default) — the supervised deadline itself counts as transient, so at that default a first `timeout` spends the second of the two allowed attempts in a fresh attempt directory, and a last attempt that also runs out of time stays `timeout` rather than collapsing into `failed`, with `attempts`/`retried`/`reason` carrying the exhaustion; every route into that second attempt — the non-timeout transient retry, the timeout retry, the retry of an empty final message after streamed Codex progress, the verdict restate request (see "Relaying the peer's prose" below), and the Claude login-to-env-credential fallback — shares ONE precondition rather than differing, namely that the finished attempt's own reap CONFIRMED its process tree was gone, so where it could not the run returns at one attempt instead of starting a second peer beside a process known to be live, keeping the outcome that attempt earned (`failed`, `timeout`, `unavailable`, `forfeited`) and stating the suppression in `reason`; for the fallback, which is the route that costs a recoverable path, that reason also says the env credential was never tried, so it does not read as both credentials failing — and prints one versioned JSON result (`schema powbox.peer-review-run/v1`) whose `outcome` is `passed | issues | unavailable | timeout | forfeited | failed`. **Budgeting the wait.** `--timeout` is per attempt and `--attempts` (1 to 5, default 2) sets how many there may be, so a caller that waits for the helper in one blocking call must size that wait for every attempt running to its deadline: `attempts × (timeout + ~5s to reap) + ~10s for the capability probe`. Agent harnesses cap a foreground tool call (Claude Code's Bash tool at 600 seconds), and a helper killed by that cap emits no result and may leave its provider running. Under a 600-second cap that means `--attempts 2 --timeout 260`, `--attempts 1 --timeout 540` for a slow reviewer (a retry restarts the review from nothing, so one long attempt serves it better than two short ones), or `--attempts 3 --timeout 170` for a flaky one; the default `--timeout 900` fits no such cap and is for callers that wait without one. At `--attempts 1` the formula leaves out the refused launch that precedes a fallback: providers refuse a credential or a model within seconds, but nothing bounds that launch below the timeout, so a caller that needs a hard limit budgets for two launches. At `--attempts 1` the Claude credential fallback and the Muse model fallback are still taken once, since each relaunches the same review on what the account does have rather than retrying a failure. The verdict restate request leaves the formula as it is: it is one of the counted attempts, runs under `min(--timeout, 120s)`, and is never taken beyond the budget, so `--attempts 1` forgoes it. A clean exit with an empty final message is retried like a transient failure only when the provider streamed progress first (Codex, `liveProgress: true`), where progress means a work event: a top-level `item.*` event in the `--json` stream, not the `thread.started`/`turn.started` lines Codex writes on launch, so a Codex reply that was empty before any work began is not retried; an empty reply from a buffered provider is still forfeited at once, and an empty reply that exhausts the budget stays `forfeited` rather than becoming `failed`. Review strength is pinned per invocation rather than inherited — `--effort` defaults to `high` for both providers and `--model` to `opus` for claude — because the shared Claude/Codex config volumes are rewritten by every container's `/model`, so an unpinned peer reviewed at whatever tier someone last selected elsewhere. `--effort` accepts `low|medium|high|xhigh|max` (`max` is claude-only), and an empty `--effort` — what forwarding an unset variable produces — is treated as an omission and resolves to that `high` default rather than being rejected as a level outside the set; an empty `--model` is instead a usage error, because its omission paths read the shared mutable state above while the effort default is a fixed floor. The result echoes the `model` and `effort` actually used, so a caller can verify the pin instead of assuming it. It owns the artifact/prompt/cleanup mechanics peer loops used to hand-write; a peer result supplements but does not replace a fresh reviewer, and no peer opinion is required for publication. Details and the `agent-skills` adoption boundary: [docs/architecture.md](docs/architecture.md) → "Rules the file map does not state".

**Configured Codex model, preserved.** Codex has no rolling alias to default to, and the adapter's own `--ignore-user-config` — which is what stops the reviewed worktree steering its own reviewer — also discards the top-level `model` your `/model` selection wrote into `$CODEX_HOME/config.toml`. So when you pass no `--model`, the helper reads just that root `model` back and re-applies it as `-m`, and nothing else from that file crosses. It refuses to do even that when a root `profile` or a root `model_provider` is set: the bare name is then meaningless without the configuration the helper deliberately does not forward, so the run degrades to the CLI default with a warning and `model:null` rather than reviewing with something you did not pick. Any unreadable, unparseable or unusable config degrades the same honest way instead of failing the review — including a value the reader cannot hand back verbatim, such as one carrying a newline — while no config at all, or one with no root `model`, is simply the unconfigured case: no `-m`, `model:null`, and nothing on stderr. An explicit `--model` wins and skips the lookup entirely — and an explicit *empty* one (`--model ""`, the shape a caller produces by forwarding an unset variable) is a usage error rather than an omission, so it is rejected instead of quietly taking that lookup. `--effort` stays independent of all of this: a configured `model_reasoning_effort` never overrides the level you asked for.

**Relaying the peer's prose.** For a `passed` or `issues` outcome the result carries `reviewFile`, the absolute path of `<artifactDir>/review.txt` — the peer's complete final review message as plain text, identical for both providers. Read the review from there; do not open `provider.stdout`, construct Codex's final-message filename, or parse a provider-native JSON envelope. The provider-native artifacts stay in `artifactDir` unchanged for debugging and audit — `review.txt` is an additional consumption surface, not a replacement for them. A review whose verdict cannot be read is not thrown away either: when the peer exits cleanly with a non-empty, well-formed final message that carries no `VERDICT:` line the helper recognizes, the outcome is still `forfeited` with `verdict: none` and `reviewFile: null`, but `proseFile` points at the same `review.txt`, written the same way. `proseFile` is set whenever there is prose (it equals `reviewFile` for `passed` and `issues`) and is null after an empty or malformed response and for every other outcome, so `forfeited` with a `proseFile` means "a review was produced but its verdict could not be read", and `forfeited` without one means "nothing usable was produced". No verdict is inferred from that prose. Instead, while the attempt budget has an attempt left, the helper asks the same peer once, in a fresh attempt directory and on the same model, effort and credential, to restate the verdict of the review it wrote: the request hands it the review text and asks for a single `VERDICT: PASS`, `VERDICT: ISSUES` or `VERDICT: NONE` line, and the reply is read with the same verdict rules, so a verdict counts only when the reply itself carries a recognized `VERDICT:` line. A recovered verdict makes the result `passed` or `issues` with `verdictRestated: true`; `reviewFile`, `proseFile`, `artifactDir` and `exitStatus` stay the review's, and `restateFile` points at the reply. Any other reply, or a restate attempt that fails, times out or is unavailable, leaves the review's `forfeited` result with a `reason` that says why, and the restate is never retried. `verdictRestated` (false otherwise) and `restateFile` (set whenever the restate got a non-empty, well-formed reply, null otherwise) are additive keys within `v1`. Where no verdict was recovered, weigh the prose yourself. The case is an additive key rather than a new outcome or a populated `reviewFile`, so a caller that branches on `outcome` and reads a non-null `reviewFile` as a parsed verdict keeps working unchanged. Two consequences worth knowing: the helper now needs `python3` (baked into the image; it writes and verifies that file, and its absence exits 70 before any provider is launched), and a review whose `review.txt` cannot be created or verified is **discarded**, verdict-less ones included — the helper exits 70 with no result rather than pointing you at prose it could not prove.

## Egress Firewall

Every agent container runs `init-firewall.sh` at start, as root through the scoped sudo grant. Its default policy blocks outbound traffic to private (`10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16`), link-local (`169.254.0.0/16`, `fe80::/10`), unique-local (`fc00::/7`) and CGNAT (`100.64.0.0/10`, the range Tailscale assigns) destinations, over IPv4 and IPv6 alike, and allows the rest of the internet. Loopback and replies on established connections always pass. [Nested Podman containers](#nested-containers-rootless-podman) route through the agent container's network namespace, so they inherit the same policy, exceptions included.

### Egress exceptions (`.powbox-egress`)

Some setups need a narrow hole in that policy: a forward proxy on another device of your tailnet, a development database on the LAN, a service behind a corporate VPN. List those destinations in `.powbox-egress` in the powbox checkout, beside `.powbox-layers`. The file is gitignored, and `.powbox-egress.example` documents the format. Every container the checkout launches afterwards allows exactly those protocol, destination and port combinations, on top of the unchanged default; a machine without the file behaves exactly as before. Powbox owns only this allow-list: joining the tailnet or VPN, and running the service, stay host-side.

```bash
cp .powbox-egress.example .powbox-egress
# One rule per line: <proto> <destination> <port>
echo 'tcp 100.101.102.103 3128' >> .powbox-egress
```

For the tailnet case end to end, see [docs/tailnet-proxy-guide.md](docs/tailnet-proxy-guide.md). It takes containers on a remote host to one forward-proxy port on a home machine, with Tailscale on the host, a tailnet policy that grants that one port, and a tinyproxy filter that forwards only to chosen destinations. It also shows where each limit is enforced, and covers host VPNs and Docker Desktop.

Each line is `<proto> <destination> <port>`, separated by whitespace, like a hosts file. `proto` is `tcp` or `udp`; `destination` is an IPv4 or IPv6 address (one host) or a CIDR whose host bits are zero; `port` is one port number or `any`, so several ports on one host take several lines. `#` starts a comment, and blank lines are ignored; a UTF-8 BOM and CRLF line endings are accepted. Hostnames, ICMP, port ranges, and IPv6 written with an embedded dotted quad or a zone (`%eth0`) are not supported.

A malformed line stops the launch with a message that names the file and line, since launching with a different policy than the one written would be worse than not launching; a `/0` is refused outright. A rule that looks like a mistake rather than a policy warns and is kept: a destination outside every blocked range (the default already allows it, so the rule does nothing), or one that reopens at least half of a blocked range.

The file is read only from the powbox checkout, never from a workspace. A committed `.powbox.yml` therefore cannot widen egress, which matters under `--isolated`, where the launcher works on arbitrary cloned repos. One case blurs that line: when the powbox checkout is itself the dir-mounted workspace (developing powbox in powbox), the agent can write the host's `.powbox-egress`, which takes effect at the next launch. That is no wider than what the agent can already do there, since it could edit the launcher just as well.

The rules are fixed when a container is created. The launcher passes them in canonical form as the `POWBOX_EGRESS_ALLOW` variable and records their hash in a `powbox.egress-hash` label, and on every reuse it compares that label with the current file. A stopped container whose rules differ is recreated; a running one is refused with an error that says to stop it first, because attaching would keep a removed exception open in a session you believe is back on the default; `--resume` refuses a mismatch instead of restarting the old rules. Reordering lines or editing comments changes nothing, and a container created before this feature, or without rules, carries no label and counts as having none. Inside the container, `$POWBOX_EGRESS_ALLOW` lists the active exceptions (`proto,destination,port` entries separated by `;`), and the firewall's start banner names them.

The firewall validates the rules again on its own, skipping with a warning any entry it rejects, and adds them only after the full default policy is in place, so a bad entry can leave a destination blocked but never remove a block. Exceptions need a base image built with this feature (`./build.sh all`); an older base ignores the variable, which fails closed: the destinations stay blocked.

The trust model is accident-grade, like the scoped sudo grant it runs under. `init-firewall.sh` reads the rules only from the container's creation-time environment (PID 1's `/proc/1/environ`), never from its own arguments or environment, so an agent that re-runs `sudo init-firewall.sh` re-applies the launch-time policy rather than one it passes in. That stops a mistaken or casual widening, not a determined agent: the scoped sudo grant and the firewall it loads are accident guards, not a security boundary, so a limit that must hold against the agent itself belongs outside the container, on the host or network side. The creation-time environment also stays trustworthy only while the `node` user cannot write PID 1's memory, which holds when the host kernel's Yama `ptrace_scope` is 1 or higher (a running container on a WSL2 kernel with 1 refuses `node` access to `/proc/1/mem`) and not when it is 0, a value that varies by distribution and host: check `/proc/sys/kernel/yama/ptrace_scope` on the host.

## Nested Containers (rootless Podman)

An image built with the `full` [layer set](#layer-sets) ships **rootless [Podman](https://podman.io/)** so an in-sandbox agent can build, run, and orchestrate its own containers — databases, Adminer, whole service stacks — for projects whose dev workflow depends on them. A `docker` shim and `podman compose` mean `docker` / `docker compose` commands and project scripts work unchanged. The lean base and the `browser` set do not ship Podman; the engine config drop-in (`docker/layers/full/containers.conf`), the short-name registry drop-in (`docker/layers/full/registries.conf`), the conmon wrapper it selects (`docker/layers/full/conmon-wrapper.sh`) and the image-store seeder (`docker/layers/full/seed-image-store.sh`) live in the `full` set beside its Podman block.

This is deliberately **not** Docker-in-Docker or a mounted host socket — both of which would hand a runaway agent the keys to the host. Podman runs as the unprivileged `node` user through a user namespace, so the blast radius stays inside the container: no privileged daemon, no host socket. As a bonus, rootless Podman NATs nested containers' outbound traffic through this container's network namespace, so they **inherit the egress firewall** — nested containers reach the public internet but not your LAN or host, just like the agent.

- **Persistence:** a per-container `agent-podman-<agent>-<project>` volume backs Podman's storage at `/home/node/.local/share/containers`, so pulled images and `podman volume`s (e.g. a database's data) survive container restarts. It's keyed per outer container (agent + project), not just per project, so a project's Claude and Codex containers can run concurrently without two Podman instances sharing — and corrupting — one graphroot.
- **Shared image cache:** a single global `agent-podman-imagestore` volume (layered under every per-container graphroot via Podman's `additionalimagestores`) holds a small curated set of common dev images — `postgres`, `redis`, `mariadb`, `adminer` — so they resolve instantly without a per-container pull. Agent containers mount it **read-only**; it is populated by a dedicated, short-lived writer the launcher spawns on each launch that creates a container (the only context that mounts it read-write), so a runaway agent in one project can't poison the cache every other project reads. The launcher starts that writer only when the host passes `/dev/fuse` and the agent image carries the `powbox.podman` label, which `full`'s Podman block declares; the writer runs with the container label `powbox.image-store-role=writer`, so `docker events --filter label=powbox.image-store-role=writer` shows whether one started. Seeding is idempotent and quick once populated. Override the curated set with `POWBOX_IMAGE_STORE_IMAGES`; to force a refresh, remove the `agent-podman-imagestore` volume and relaunch.
- **Access pattern:** reach a nested service from the agent via its **published port on `localhost`**; container-to-container (e.g. within a compose stack) uses service names over netavark/aardvark-dns.
- **Restarts:** Podman's runtime state lives on the container's writable layer, so the entrypoint clears what an earlier container start left there, and the first `podman` command after a restart or host crash works. Containers that were running come back stopped, not removed (`podman ps -a`); ones started with `--rm` are removed instead. Without systemd, restart policies bring none of them back. See [docs/rootless-podman.md](docs/rootless-podman.md) "Restarts and stale runtime state".
- **Unqualified image names** resolve against Docker Hub alone, as with Docker, except for the names containers-common aliases. See [docs/rootless-podman.md](docs/rootless-podman.md) "Unqualified image names".
- **Container health checks:** Compose/`podman run` health checks are supported, but the sandbox has **no systemd**, so Podman never fires the *periodic* check on its own — a service's health status stays at `starting` until the check is run explicitly (`podman healthcheck run <container>`). `docker compose up` therefore waits at a `depends_on` with `condition: service_healthy` until you do that. Exec-form checks (`["CMD", …]`) run without a shell, so they work in **distroless** images; the Podman smoke stage fails if Compose rewrites one. See [docs/rootless-podman.md](docs/rootless-podman.md) "Compose health-check behavior".
- **No stray `oom` files:** conmon, which monitors each nested container, drops an empty `oom` marker into its working directory whenever the agent container's shared cgroup has ever recorded an OOM kill: once the container exits or is stopped, and again on any change to the cgroup's memory events while it runs. A wrapper starts it from the persist directory Podman keeps for the container or exec session, so the marker no longer lands in the checkout the container was started from; `podman inspect`'s `OOMKilled` stays unreliable for the same reason. See [docs/rootless-podman.md](docs/rootless-podman.md) "conmon's `oom` markers".
- **Storage driver:** fuse-overlayfs when `/dev/fuse` is available, otherwise the slower `vfs` driver. The driver is **pinned per `agent-podman-*` volume on first init** (recorded on the volume) and honoured on every later launch — it is not re-chosen each start, so a store first initialised on `vfs` (or moved to a host without `/dev/fuse`) won't silently flip; switching needs a clean store (`podman system reset` or dropping the volume).
- **Devices:** rootless Podman needs two host devices — `/dev/fuse` (overlay storage driver) and `/dev/net/tun` (nested-container networking; without it default `podman run` can't bring up its network). Both are passed through under the single `POWBOX_PODMAN` gate: `auto` attaches each when the host exposes it, `on` forces both (Docker Desktop), `off` skips both. The launcher passes them whatever the image holds, an image without Podman included: the device set is frozen when a container is created, so gating it on the image would recreate containers on every switch of layer set. The devices alone do not make a session-time `apt-get install podman` usable on an image without Podman: `node`'s subuid/subgid ranges, `XDG_RUNTIME_DIR` and the engine drop-in come from `full`'s Podman block, the entrypoint skips its Podman preparation when no `podman` is present at start, and the `sudo` allowlist (`apt-get` and the startup scripts) offers no supported way to add the ranges. For nested containers, build with `full` or a custom set that keeps its Podman block.

If `auto` cannot see devices that the Docker daemon or VM can still expose, force the Podman device overlays from your PowerShell profile before sourcing the PowBox helpers:

```powershell
$env:POWBOX_PODMAN = 'on'
```

There is no reliable host-wide environment variable for `/dev/fuse`; the thorough check is to ask Docker to pass the device into a throwaway container and verify it is a character device:

```bash
docker run --rm --device /dev/fuse alpine sh -lc 'test -c /dev/fuse && echo yes || echo no'
```

The ceiling: GUI apps, phone emulators, and non-headless browsers are the signal to move that workload to a dedicated VM. See [docs/rootless-podman.md](docs/rootless-podman.md) for design notes and a validation procedure.

## Per-Project Workspace Paths

Each project is mounted at `/workspace/<project-slug>` inside the container instead of a shared `/workspace` path.
This gives every project a unique absolute path, which prevents tools that cache by path (Claude project memory, build caches, etc.) from colliding across projects.
The container's working directory is set to the project-specific path automatically.

## Host File Ownership (dir-mounted mode)

In dir-mounted mode the agent runs as the in-container `node` user (uid 1000) but edits the host tree in place. On **Windows/WSL and macOS** this just works — those bind mounts honour writes from any container uid regardless of the displayed owner. On a **native-Linux host** the bind mount keeps its host uid/gid, so if the repo is owned by someone other than uid 1000 the agent cannot write the working tree or `.git`, and every `git pull`/`commit`/`checkout` and file edit fails with `EACCES`.

PowBox heals this automatically at container start with a narrowly-scoped, sudo-allowlisted root helper (`docker/shared/fix-workspace-perms.sh`), gated on a write-probe **plus** a scan for nested `root`-owned (uid 0) files so it stays a no-op whenever `node` can already write the whole tree (every Windows/WSL/macOS launch, and uid-matched Linux hosts):

- **Root-owned tree** (a repo under `/root`, or powbox run as root) — the first launch `chown`s it to `node:node`; safe and one-time (root keeps host-side access, later launches skip the step).
- **Mixed ownership** (a `node`-owned root hiding nested `root`-owned files, e.g. after a host-side `sudo git pull`) — a nested-uid-0 scan catches what the write-probe misses and re-owns only those entries, so `git commit`/`add` self-heal without a manual `chown -R`.
- **Tree owned by another non-root host uid** — **not** chowned (that would strip a real host user of their own repo): the launch warns and leaves host state untouched. Resolve it by `chown`-ing the repo to uid 1000 on the host, or use [self-hosted mode](#self-hosted-mode---isolated) (`--isolated`), which clones into a private node-owned volume and never touches the host tree.
- **Host source is a system or home directory** (`/`, `/root`, `/home/<user>`, your `$HOME`, a bare `/etc`/`/usr`/`/var`/…) — **the startup ownership heal is skipped** (not chowned). A `cc`/`cx`/`cm` accidentally launched from `~` bind-mounts your whole home tree as the "project"; chowning it to `node` would re-own `~/.ssh` and its parent and break `sshd`'s StrictModes chain, locking you out of the host. The mount still happens (so a deliberate launch there isn't blocked), but the ownership heal is skipped with a loud warning — node may be unable to write that tree, a recoverable inconvenience rather than a host lockout. A genuine project *nested* under such a directory (`/home/you/code/app`, `/opt/app`, `/var/www/html`) is unaffected and heals normally.

In every case the chown claims only `root`-owned entries and never descends into the nested `node_modules` / `.worktrees` volumes. The full probe-and-call decision (and the extracted `heal-workspace-perms.sh` unit that the dir-mount smoke stage exercises) is detailed in [docs/entrypoint-and-runtime.md](docs/entrypoint-and-runtime.md); the behavior is regression-guarded by the dir-mount stage of the smoke test (see [Host Validation](#host-validation)).

## Self-Hosted Mode (`--isolated`)

By default PowBox runs in **dir-mounted** mode: it bind-mounts your host working directory at `/workspace/<slug>` and the agent edits it in place, so you watch and co-edit live.
**Self-hosted** mode (`--isolated`) is an opt-in second mode in which the container **clones the repo into a private per-instance volume itself** instead of bind-mounting a host directory.

The point is to run **many containers for the same repo at once**, each on its own independent checkout — isolation stronger than git worktrees, with no host filesystem shared between containers. Because the host never sees the working tree, the deliverable is a **pushed branch / PR** via the container's `gh` auth (egress = push/PR).

| Aspect | Dir-mounted (default) | Self-hosted (`--isolated`) |
|---|---|---|
| Workspace source | Host bind mount at `/workspace/<slug>` | `git clone` into a per-instance volume |
| Identity discriminator | `SHA256(host path)` | `--name <label>`, else a timestamp |
| Many per repo at once | No (same path → same container) | Yes (each `--name`/timestamp is a new instance) |
| How work leaves | Host sees edits live | `git push` / open a PR from inside |
| node_modules / .worktrees | Separate shadow volumes | Plain subdirs of the one workspace volume |
| Session history | Per host path | Per instance (distinct cwd slug) |

### Usage

The repo is a **required** input in this mode (the container must know what to clone) — an `owner/repo` slug or a clone URL. Give it as the positional argument or with `--repo`; if you omit it while standing inside a git repo, the launcher infers it from `git remote get-url origin`.

Concrete recipe — self-hosted `--isolated` launch against the `main` branch of `Roubtec/agent-skills`, named `skills` (substitute repo/branch/name for your own; run either command as needed):

```bash
cc --isolated Roubtec/agent-skills --name skills --ref main
cx --isolated Roubtec/agent-skills --name skills --ref main
```

```bash
# Two named instances of the same repo, running concurrently on independent checkouts:
cc --isolated owner/repo --name feature-a
cc --isolated owner/repo --name feature-b

# Explicit --repo form (and an unnamed, ephemeral-by-nature instance):
cc --isolated --repo https://github.com/owner/repo.git

# Infer the repo from the origin of the repo you are standing in:
cd ~/code/myrepo && cc --isolated

# Start on a non-default branch; the agent then cuts its own task branch:
cc --isolated owner/repo --name hotfix --ref release/2.x

# Re-seed an existing named instance from a fresh clone (wipes its working tree):
cc --isolated owner/repo --name feature-a --reclone
```

Flags (`cc`/`cx`/`cm`, the `commands/*-container.*` scripts, and `scripts/launch-agent.*`):

- `--isolated` / `-Isolated` — select self-hosted mode (default stays dir-mounted).
- `--repo <spec>` / `-Repo <spec>` — the repo to clone (`owner/repo` or a URL). The positional argument is re-interpreted as this in self-hosted mode; `--repo` is the explicit form and wins.
- `--name <label>` / `-Name <label>` — instance discriminator. **Named instances are deterministic and reusable**: the same `--name` re-attaches the same clone and the same Claude session history across launches (amortising the clone). **Unnamed instances get a fresh timestamp every launch** — a new clone and fresh history each time (inherently single-session).
- `--ref <ref>` / `-Ref <ref>` — branch, tag, **or commit SHA** to check out on first clone (default: the repo's default branch). Applied as a post-clone `git checkout`, so an unresolvable ref does not fail the clone — the container stays on the default branch and prints a warning to confirm where you landed. Only the **first** clone honours it; a reused/`--resume`d container keeps whatever is checked out (use `--reclone` to re-clone at a new ref, or just switch branches inside the container).
- `--reclone` / `-Reclone` (alias `--fresh` / `-Fresh`) — wipe the instance's working tree and re-seed from a fresh clone. On an existing stopped container this recreates it so the clone step re-runs; the `agent-ws-*` volume itself is kept and re-cloned into.

### How it works

- **One workspace volume.** A per-instance `agent-ws-<container>` volume is mounted at `/workspace/<slug>` and holds the clone plus `node_modules`, `.worktrees`, and the pnpm store, Go/NuGet/Playwright caches, and ccache as ordinary subdirectories. The separate `agent-nm-*` / `agent-wt-*` shadow volumes are **not** created in this mode (there is no host filesystem underneath to shadow). Because the store, the worktrees, and the root `node_modules` now share **one** mount, `pnpm install` **hardlinks** everywhere — including the root `node_modules`, which falls back to copying in dir-mounted mode (separate mount → `link(2)` `EXDEV`).
- **Identity.** `PROJECT_NAME = <repo-slug>[-<name-slug>]-<instance-hash>` (`instance-hash = SHA256(label-or-timestamp)[:12]`, the same hash shape as the dir-mounted name). The `name-slug` is cosmetic legibility for `cc-list`; the hash — which folds in the **raw** `--name`, the repo, and the **agent** — owns identity, so names that slugify alike stay distinct and a `cc`/`cx` pair on the same repo + name gets distinct clones and session history (no peer agent can resume one clone's history against the other's tree). `--ref` is **excluded** from the hash (volatile — relaunching the same name with a new ref reuses the one container). Containers carry `powbox.instance-name` / `powbox.repo` / `powbox.ref` labels so `cc-list` can reconstruct the resume command. Full rationale: [docs/architecture.md](docs/architecture.md) → "Project Identity".
- **Shared auth, isolated workspace.** The config volumes (`claude-config`, `codex-config`, `muse-config`, `gemini-config`, `agent-gh-config`, `agent-zsh-history`) stay globally shared — no re-auth per container, skills seeded once. Only the workspace, the per-container Podman storage and a Muse container's session volume are per-instance.
- **Worktrees still work.** The `.worktrees/<container>/<slug>` convention and the `wt-bootstrap`/`wt-enter`/`wt-remove` helpers work unchanged; they just root in the one workspace volume (which hardlinks better). `wt-bootstrap`'s root-safety check recognises self-hosted mode and verifies the workspace volume itself is container-local rather than expecting per-directory tmpfs shadows.

### Upgrading an existing install needs a base-image rebuild

The clone helper (`seed-workspace.sh`) and the entrypoint logic that runs it live in the **base** image layer (`docker/base/Dockerfile`), not the agent layer.

Rebuilding only the agent image — the common `cc --build` / `cx --build` path, and `agent-update` when just an agent binary changed — therefore layers a new agent on an **old base** that has no clone step, so `--isolated` would create the workspace volume but the entrypoint never clones into it (you land in an empty checkout).

This is detected automatically. The base image records a digest over its own powbox build inputs — the base Dockerfile plus every file it `COPY`s (`powbox.base.recipe.digest`; see `scripts/base-source-files.txt`). `agent-check-updates` recomputes that digest from the working tree and flags the base **stale** whenever a base-layer source file changed (adopting self-hosted mode, or any future base-layer change), exactly like a stale **upstream** base; `agent-update` then offers the full base + agent rebuild with no manual step. Editing only an agent-layer file does not trigger it, so ordinary agent updates are not forced into a needless full rebuild. A first-time build (`agent-update` on a machine with no images) already builds base + agent, so it is unaffected.

As a backstop, `--isolated` / `-Isolated` also refuses to launch against an image whose base lacks the self-hosted capability label (`powbox.base.selfhosted`, inherited from the base) — it fails fast with a rebuild instruction (`agent-full-rebuild` / `build.sh all`) instead of starting you in an empty workspace, so even a launch that bypasses `agent-update` fails loudly rather than silently.

### gh auth must be ready before the clone

The clone (and any private-repo access) depends on `gh` credentials, so the entrypoint establishes `gh auth` **before** cloning. There is deliberately **no clone/auth failsafe and no retry** — `gh auth` is a one-time manual setup that holds until the token expires. If `gh` is not authenticated when a self-hosted launch needs to clone, the container **announces it loudly** and drops to a plain `zsh` (rather than execing the agent into an empty workspace), stating the three remedies:

1. use normal (dir-mounted) mode instead, or
2. fix it once in that shell (`gh auth login`) and relaunch the same command, or
3. seed the shared `agent-gh-config` volume from an already-authenticated machine.

### Lifecycle and cleanup

Self-hosted containers are **not** auto-removed (`--rm`) by default — an ephemeral container removed before the agent pushes would lose work. They and their `agent-ws-*` / `agent-podman-*` volumes (and `agent-muse-*` for Muse instances) accumulate, especially unnamed/timestamped ones, so tear down with the prune tooling: `agent-prune-stopped` removes stopped agent containers, and `agent-prune-volumes` then drops orphaned `agent-ws-*` volumes whose container is gone (alongside the existing `agent-nm-*` / `agent-wt-*` / `agent-podman-*` / `agent-muse-*` pruning). `agent-prune` does both.

Self-hosted containers are flagged in `cc-list` / `cx-list` / `cm-list` / `agent-list` with a trailing `[self-hosted name=<--name as entered> repo=<spec> ref=<ref>]` marker (they otherwise share the `claude-` / `codex-` / `muse-` name prefix with dir-mounted ones) — enough to read off the instance and reconstruct its resume command (`cc --isolated <repo> --name <name>`) without an inspect. The `cci <name>` / `cxi <name>` / `cmi <name>` shortcuts do that lookup for named Claude, Codex and Muse instances and complain if the name matches more than one repo. The `name=` is the **raw** `--name` (from the `powbox.instance-name` label), so two names that slugify to the same container-name shape are still told apart; empty fields are omitted, and a pre-label container shows a bare `[self-hosted]`. They also carry a `powbox.self-hosted=true` label, so `docker ps --filter label=powbox.self-hosted=true` lists just them.

### Known limitations

- A local-only repo with no fetchable remote cannot be used in this mode — the container clones over the network via `gh`/HTTPS, so there must be something to clone. Use dir-mounted mode for purely-local trees.
- There is no host⇄container sync; egress is push/PR by design (syncing back to the host would defeat the isolation goal).

## Context Mounts

Pass `--ctx <path>` to mount host directories under `/ctx/<basename>` inside the container.
This is useful for giving the agent access to reference code, data sources, or other content as read-only by default; add `:rw` only when the agent should be allowed to modify that source.

```bash
./commands/claude-container.sh ~/projects/myapp --ctx ~/datasets/reference
./commands/claude-container.sh ~/projects/myapp --ctx ~/datasets/reference --ctx specs=~/docs/specs:rw
```

```powershell
.\commands\claude-container.ps1 C:\Code\myapp -Ctx C:\Data\reference,specs=C:\Docs\specs:rw
```

The first bash example makes the host folder available read-only at `/ctx/reference`.
Repeat `--ctx` in bash, or pass a native PowerShell string array with `-Ctx A,B`.
Each CLI value uses `[name=]path[:ro|:rw]`: the mode defaults to `ro`, and `name=` sets the `/ctx/<name>` target alias.
The CLI form overrides any configured context for that launch.
CLI relative paths resolve from the caller's current directory, not from the workspace root.
If a path contains `=`, prefix it with a separator such as `./fixtures=a`, `/data/run=1/refs`, or `C:\x=y`; a bare single segment like `fixtures=a` is interpreted as alias `fixtures` pointing at path `a`.

For persistent per-workspace context, add a `ctx:` list to `.powbox.local.yml` in the workspace root.
The file is user-local and should be ignored by git; the launcher warns if it exists in a git repo and `git check-ignore -q .powbox.local.yml` does not ignore it.

```yaml
# .powbox.local.yml
ctx:
  - ~/projects/reference-repo:rw
  - docs/specs
  - path: ../shared-style-guide
    name: style-guide
    mode: ro
```

Each entry mounts at `/ctx/<name>` where `name:` is the explicit alias or the source folder basename.
Short form accepts a trailing `:ro` or `:rw` mode suffix and defaults to `ro`; long form accepts `path:`, optional `name:`, and optional `mode:`.
Config paths may start with `~` and relative paths resolve from the workspace root; environment variables are left literal.
Missing configured paths warn and are skipped, and duplicate target names warn and skip later entries; use `name:` to disambiguate.

Committed `.powbox.yml` can also contain `ctx:` using the same schema.
Top-level sections merge by clobber: `.powbox.local.yml` replaces `.powbox.yml` for any section it defines, so local `ctx: []` is an explicit empty context set rather than an append.

### Context Changes on Resume

When reusing a stopped container (the default, or with `--persist`), the launcher compares a hash of the derived ctx mount set against the `powbox.ctx-hash` label recorded when the container was created.
If the desired set differs (including switching paths, aliases, modes, CLI/config source, or going to explicit `ctx: []`), the stopped container is removed and recreated with the updated mounts.
Persistent state in named volumes (agent config, GitHub CLI, pnpm store, etc.) is unaffected by this recreation.

Omitting `--ctx` and having no effective `ctx:` key is treated as "keep whatever is already mounted" — the container is reused as-is without recreation.
To explicitly clear a previously mounted context on a stopped container, use `ctx: []`; use `--volatile` when you want a fresh container regardless of labels (it replaces the stopped container; see [Volatile Containers](#volatile-containers)).

Using the explicit `--resume` / `-Resume` flag always resumes the container exactly as originally created — any `--ctx` / `-Ctx` value or configured `ctx:` is ignored, and launcher migrations for frozen mounts or environment (including persistent `NUGET_PACKAGES` / `PLAYWRIGHT_BROWSERS_PATH` wiring) are skipped (warnings are printed).
To apply a ctx change, omit `--resume` and let the script auto-detect and recreate as needed.

## Workspace Shadow Mounts

When the host OS differs from the container OS (e.g. Windows host, Linux container), build output produced for one platform breaks on the other.
The root `node_modules` is already handled by a per-container Docker volume, but monorepo subpackages each have their own `node_modules` that would otherwise be shared through the bind mount.
.NET projects have the same problem for a different reason: MSBuild bakes **absolute** paths into `obj/`, so a container restore writes `/workspace/<slug>/.worktrees/.nuget/` into `obj/project.assets.json` while a host Visual Studio build writes `C:\Users\<user>\.nuget\packages\` — each silently clobbering the other's restore graph.

At container start, the entrypoint auto-detects these directories and mounts tmpfs over each one.
This shadows the host content inside the container so that `pnpm install` (or `dotnet build`) writes Linux-native output into an ephemeral filesystem that never touches the host.

### Auto-Detection

The entrypoint scans for project declarations in this order:

1. **pnpm** — reads `pnpm-workspace.yaml` `packages` globs → each package's `node_modules`
2. **npm / yarn** — reads `package.json` `workspaces` array (or `workspaces.packages`) → each package's `node_modules`
3. **.NET** — finds `*.csproj` / `*.fsproj` / `*.vbproj` (case-insensitively, so a Windows-authored `Legacy.CSPROJ` counts) → each project's `bin` and `obj`
4. **`.powbox.yml` / `.powbox.local.yml` with `shadow:`** — reads custom `shadow` glob patterns (see below)

All matched directories get a tmpfs overlay.
If none of these declarations exist, the feature is a no-op.

The .NET scan prunes `node_modules`, `.git`, `.worktrees`, `.claude`, and `bin`/`obj` themselves, so it stays cheap (~0.16s on a 1700-directory monorepo) and skips both worktree roots (`.worktrees` and `.claude/worktrees`) — those live in container-local mounts with no host counterpart to collide with.
Unlike the workspace globs, `bin`/`obj` are emitted as **literal** paths, so they are created and shadowed even on a fresh clone where no build has run yet; the cost is an empty `bin`/`obj` mountpoint dir appearing for a project that has never been built (or one that redirects output via `ArtifactsPath`), which every standard .NET template already gitignores.
An existing `bin`/`obj` that is a **symlink** is skipped rather than followed — this scan is derived from repo content rather than declared by you, so resolving `app/bin -> ../src` would let the tree itself decide to mask real source for the whole session. Declare such a path in `.powbox.yml` if you genuinely want its target shadowed.
For the same reason an existing `bin`/`obj` holding **Git-tracked** files is left alone: a project that redirects its output (`ArtifactsPath`, `OutputPath`) can legitimately keep tracked scripts or fixtures there, and masking them would make them read as deleted for the session while any edit landed in a tmpfs that dies with the container. Real build output is gitignored by every standard .NET template, so only genuinely disposable directories are shadowed. A `bin`/`obj` that belongs to a repository nested inside the workspace — a submodule, or a nested clone, whether it sits at the `bin` itself or above it — is judged by that repository rather than by the outer one. If the workspace is a Git repo whose index cannot be read, existing `bin`/`obj` are left alone rather than masked on a guess; a folder that is not a repo at all shadows as usual. (Declare the path in `.powbox.yml` if you want it shadowed anyway.)
A .NET project added mid-session is picked up by re-running `shadow-refresh.sh` in dir-mounted mode (there is no `dotnet` wrapper equivalent to the `pnpm` one below), so run it before your first build of a new project.

### Mid-Session Packages

Auto-detection runs once, at container start, so it only shadows the subpackages that exist then.
A package scaffolded *during* a session (create `packages/foo`, write its `package.json`, then `pnpm install`) is not shadowed yet, so its `node_modules` would be created and populated straight onto the host bind mount — re-introducing the exact Linux/host binary and ownership mix this feature exists to prevent, and breaking the host's own `pnpm install` with `EACCES`.

To close that race, `pnpm` (and its `pn` short alias) is a thin wrapper baked into the image: before any node_modules-writing subcommand (`install`, `add`, `update`, …) it re-runs detection so a freshly added package's `node_modules` is tmpfs-shadowed *before* pnpm writes into it, then delegates to the real pnpm.
Detection is idempotent, so already-shadowed paths are skipped and the steady-state cost is one cheap scan; the wrapper always execs the real pnpm, so neither a shadow failure (e.g. no mount capability) nor a deliberate skip ever blocks the command — self-hosted mode is the latter: there is no host filesystem to shadow, so the wrapper returns before refreshing and `shadow-refresh.sh` itself exits 0 without mounting.
You can still run `shadow-refresh.sh` by hand at any time — it mirrors the entrypoint's own skip conditions, exiting 0 without mounting when `POWBOX_SELF_HOSTED=1` (`--isolated`) or `POWBOX_IMAGE_STORE_ROLE=writer`, so it is always safe to run. That safety rests on those explicit guards: the container holds `CAP_SYS_ADMIN` in both modes and nothing downstream re-checks emptiness, so an unguarded hand-run would successfully tmpfs over a populated directory rather than fail ([docs/entrypoint-and-runtime.md](docs/entrypoint-and-runtime.md)).

One case the wrapper cannot fully fix is scaffolding a JS project mid-session in a folder that was launched as **non-dev** (no `package.json`, `pnpm-workspace.yaml`, committed `.powbox.yml`, or `.powbox.local.yml` with a top-level `shadow:` key at launch, so the launcher mounted no isolated root `node_modules` volume for it; a local config with only `ctx:` still counts as non-dev). The wrapper can re-shadow a new subpackage but cannot retrofit the missing **root** mount, so a root `pnpm install` there would still land `node_modules` on the host bind mount. Rather than do this silently, the wrapper prints one loud warning and proceeds — relaunch the agent (the folder now has a `package.json`, so the next launch mounts an isolated volume).

### Custom Shadow Paths (`.powbox.yml` / `.powbox.local.yml`)

For paths that auto-detection does not cover, add a `.powbox.yml` to the project root:

```yaml
shadow:
  - packages/*/node_modules       # same as what auto-detect would find
  - tools/legacy-build/vendor     # non-standard path
```

Use `.powbox.local.yml` for machine-local experiments or overrides that should not be committed.
If `.powbox.local.yml` has a top-level `shadow:` key, its list replaces the committed `.powbox.yml` shadow list wholesale; `shadow: []` locally disables committed custom shadows while leaving auto-detection active — from `pnpm-workspace.yaml` and `package.json`, and from `*.csproj`/`*.fsproj`/`*.vbproj` (matched case-insensitively) for the .NET `bin`/`obj` scan.

Patterns are resolved relative to the project root.
A pattern containing glob metacharacters (`*`, `?`, `[`, `]`) is expanded as a glob, and only directories that exist at container start are shadowed.
A literal path (no glob metacharacters) is shadowed even if it does not exist yet — it is created and tmpfs-mounted at startup. This lets committed declarations for gitignored, fresh-checkout-absent directories take effect without a manual `mkdir`.
In both cases a pattern that resolves outside the workspace root is rejected.

Auto-detection and the effective custom shadow list are merged and deduplicated.

### Git Worktree Parallel Development

Shadowed literal paths make the container a clean home for git-worktree-based parallel development — for example an orchestrator that creates one worktree per task under `.worktrees/`. Declare the worktree scaffolding in `.powbox.yml`:

```yaml
shadow:
  - .worktrees          # worktree working trees
  - .claude/worktrees   # harness-native worktrees (EnterWorktree / agent isolation)
  - .git/worktrees      # per-worktree git metadata
```

These directories are gitignored and absent on a fresh checkout. `.claude/worktrees` and `.git/worktrees` are literal shadow paths, so they are auto-created and container-localized at startup — no manual `mkdir` or `shadow-refresh.sh` needed. (Literal paths under `.git/` are only auto-created when `.git` is a real directory — the normal main checkout. If the container's workspace is itself a *linked* worktree, where `.git` is a file pointing into the main repo, the `.git/worktrees` entry is skipped with a diagnostic instead of creating a bogus `.git/` tree.)

**`.worktrees` is a volume, not tmpfs — and its git metadata rides along.** The launcher mounts the per-container `agent-wt-<agent>-<project>` ext4 volume at `.worktrees` (it also holds the pnpm store at `.worktrees/.pnpm-store`), so worktree `pnpm install` **hardlinks** from the store instead of copying — installs drop from a full ~425 MB–1.1 GB copy to tens of MB, with no shared 2 GB cap, and many worktrees install concurrently. The `.worktrees` line in `.powbox.yml` is then a harmless fallback (tmpfs only if launched without the volume). `.git/worktrees` is **bind-mounted from `.worktrees/.gitworktrees` inside that same volume**, so per-worktree git administrative metadata shares the working trees' durability: a linked worktree — including its uncommitted changes — survives a container stop/recreate, and `git status` still works after recycle, instead of the working dir surviving while its metadata (formerly tmpfs) was discarded. The bind stays container-local: it hides the host's own `.git/worktrees` and keeps container registrations off the host. Only `.claude/worktrees` (harness-native working trees) stays a tmpfs shadow under the per-mount size cap (see [Configuration](#configuration)). Without the volume (the fallback launch) `.git/worktrees` falls back to tmpfs too.

**Discipline.** Commit and push often. Uncommitted changes in a worktree now survive a container recycle (its metadata is durable), but only the common `.git` syncs to the **host** — so push committed work to the remote and `git pull` on the host to make it visible there.

**Rewriting history.** Never force-push with raw `git push --force`/`-f`; use `git push --force-with-lease` (ideally the exact `--force-with-lease=<branch>:<sha>`) so a concurrent push to the old tip isn't silently clobbered. The entrypoint additionally sets `push.useForceIfIncludes=true` in the container-local git config (never the host's `.gitconfig-host`), which requires the remote tip being overwritten to have actually been integrated locally first — closing a gap where a background fetch in this shared clone silently advances a remote-tracking ref and defeats a bare lease. It hardens `--force-with-lease` only and does nothing for raw `--force`, so the no-raw-force rule above is what carries the protection; keeping one writer per PR branch remains the strongest safeguard. See [AGENTS.md](AGENTS.md) "Git History Rewrites" for the full convention.

**Shared-checkout boundaries.** The per-`$CONTAINER_NAME` subdir scopes the *worktrees*, not the main working tree: two agent harnesses invoked inside one container (e.g. Claude delegating to its in-container Codex peer) share that container's `.worktrees` volume **and** the repository's main checkout. Two *separate* agent containers instead get separate per-container `.worktrees` volumes, and [`--isolated`](#self-hosted-mode---isolated) gives each instance a full private clone when a stronger boundary is wanted. Because the main checkout is shared, a broad recovery command run there — `git reset --hard`, or especially `git clean -fdx`, which ignores `.gitignore` and so would also wipe another in-container worker's `.worktrees` scaffolding along with any uncommitted main-checkout files — can discard a concurrent peer's work. Such commands are not prohibited; the safe habit is to scope cleanup to your own worktree (`git -C <your-worktree> …`), commit meaningful checkpoints, and, if you must reset or clean the shared main checkout, pause or finish sibling work first. The `wf-address-tasks` workflow adds a non-destructive backstop: it snapshots the main checkout's `git status --porcelain` at its start and end and reports any dirt without ever modifying it.

The mechanical lifecycle is handled by image-baked helpers on `PATH` — `wt-bootstrap`, `wt-enter`, `wt-remove` (plus `gitcat` for cross-branch reads, `gh-review-threads` for a concurrency-safe, PR-scope-checked review-thread fetch, and `dc-enter`/`dc-remove` for a **disposable clone** — the safe-to-wreck place to verify a claim empirically, which a worktree cannot be because it shares `.git`) — which the worktree skills and workflows call rather than re-deriving git plumbing. Orphan reaping never deletes work: a dir that is no longer a live worktree is removed only when empty, and otherwise preserved under `.worktrees/.orphaned/`. The measured copy→hardlink rationale, the durable-metadata/orphan-handling model, and tmpfs sizing are detailed in [docs/worktree-node-modules-hardlinks.md](docs/worktree-node-modules-hardlinks.md).

`wt-remove` removes a worktree but never work, and that guarantee holds **with `--force` too** — the inversion of vanilla `git worktree remove --force`. It refuses whenever git has left an operation *it itself tracks* in progress in that worktree (a rebase on either backend, a `git am`, a merge, a cherry-pick, a revert, a multi-commit cherry-pick/revert sequence, a bisect, or a conflicted `git notes merge`), refuses on uncommitted changes, and refuses when the worktree's own git metadata cannot be located or read, or when `git status` itself fails, so its state cannot be established — an unknown state is treated as unsafe to delete, and a status command that fails is not evidence of a clean tree merely because it printed nothing. `git status` is clean for several of those operations (a bisect, an `am`, a rebase paused at a `break`, a sequence stopped on an empty patch, any conflict resolved back to HEAD's content) and reports nothing whatsoever for a notes merge, whose conflict lives entirely in the worktree's administrative git dir, so they are detected from the same per-worktree state git itself consults rather than from the porcelain, and they are checked *before* the uncommitted-changes case so that a worktree stopped on an open conflict is told which operation it is in rather than just that it is dirty. "The same state git consults" means both of the places git keeps it: the on-disk state files, *and* the ref backend, because `CHERRY_PICK_HEAD`, `REVERT_HEAD`, `NOTES_MERGE_PARTIAL` and `NOTES_MERGE_REF` are pseudo-refs and leave no file at all under the `reftable` ref storage — a file-only probe fails open there, and did (measured: a conflicted `git notes merge` in a `reftable` worktree was removed). The ref lookup is itself two questions, because one of those markers is a *symbolic* ref: `NOTES_MERGE_REF` points at the notes ref being merged, and `show-ref --verify` answers what a name resolves to rather than whether it exists, so a notes ref deleted while the merge is unconcluded reads as "absent" — with no marker file to fall back on under `reftable`, that fell open too (measured), and `git symbolic-ref` is asked alongside it. Neither lookup DWIMs the way `rev-parse` would, so a repository that merely holds a *branch* named after one of these markers is not refused for it; and a lookup that fails outright — a ref storage git cannot read at all, *or* a marker name that is there while the object it points at is not (a pseudo-ref outliving a `git gc --prune=now` makes `show-ref` exit 128 in an otherwise perfectly readable repository) — is refused under its own name, as an unknown state, rather than reaching the uncommitted-changes case and being reported as dirt. Both the state and the porcelain are read through the worktree's own git dir, resolved from the repository's registrations — never as `git -C <worktree>`, which resolves upward into the enclosing checkout for a worktree that has lost its `.git` pointer and would then report on a different tree entirely. A refusal names which operation is in flight, and the state marker it was found by, and points at inspection only — `git -C <path> status`, plus `git -C <path> bisect log` when a bisect is what was found — never at `--abort`, `bisect reset`, `git notes merge --commit/--abort` or anything else that would discard or conclude it; vanilla `git worktree remove --force` remains the honest way to ask for a mid-operation worktree to be thrown away. `--force` is still passed through to git once those checks pass, for e.g. ignored build artifacts. The guard set and its git-source justification are pinned case by case, against real git, in `scripts/test-wt-orphan-safety.sh`.

"What git tracks" is the exact limit of that promise, and one shape falls outside it: an unconcluded `git merge --squash`, which git does not record as an operation at all — there is no `MERGE_HEAD`, and `git merge --abort` answers "There is no merge to abort". Guarding its `SQUASH_MSG` marker was measured and rejected, because the marker *outlives* the operation: `git restore --staged --worktree .` abandons a squash merge without clearing `SQUASH_MSG`, leaving it beside a fully clean tree that git treats as idle — a fresh `git merge` from there starts and succeeds — so guarding it would refuse worktrees holding nothing in flight, which is the failure mode the whole exclusion list exists to prevent. In practice a squash's staged result makes the porcelain non-empty and the uncommitted-changes refusal holds it; only a squash whose result equals HEAD's own content slips through with a clean status, and what is lost there is its pending commit message, not work. Both directions — the false refusal avoided and the one shape knowingly removed — are pinned in `scripts/test-wt-orphan-safety.sh`, so changing the trade-off means changing a test.

A worktree whose **branch was deleted** (typically a merged PR's branch, removed host-side) is not reported as dirty, although its unborn `HEAD` makes every tracked file read as a staged addition: the refusal names the branch and the commit the worktree was last on, read from its `HEAD` reflog. When the index, the tracked files and the untracked set all match that commit and a remote-tracking ref contains it, `wt-remove` removes the worktree without `--force`; ignored files are not part of that check, as they are not part of the clean-tree one. A commit no remote-tracking ref contains (rebased, squash-merged or force-pushed before the deletion), any difference from it, a submodule in the index or a submodule repository under its admin dir, an index entry flagged assume-unchanged or skip-worktree (whose contents git does not compare), or a reflog that cannot be read (always the case under `reftable`) is refused instead, naming which part of the proof failed; an operation in flight is still named first. `wt-bootstrap` leaves such a worktree in place, since it is still a live worktree. These cases are pinned in `scripts/test-wt-orphan-safety.sh` too.

A clean worktree on a **detached `HEAD`** at a commit that no branch, tag or remote-tracking ref contains is refused, with and without `--force`, and so is one whose own `refs/worktree/` holds a ref at such a commit: both live in the worktree's admin dir and go with it, which would leave the commit unreachable for a later `gc`. The refusal names the ref and the commit, suggests creating a branch at it, and changes nothing; a ref or a containment query that cannot be read is refused the same way, and an operation in flight or uncommitted changes are still named first. A worktree detached at a commit something else contains is removed, and the success line names that commit and the ref containing it instead of saying a branch was kept. Commits reachable only from the worktree's `HEAD` reflog are not checked: every amend and rebase leaves some, so guarding them would refuse almost every worktree. These cases are pinned in `scripts/test-wt-orphan-safety.sh` too.

A `pg-dev-up --worktree` cluster (images built with the `full` layer set) lives outside its worktree, so removing the worktree does not remove it: `wt-remove` says so when the worktree it removed leaves one behind, and `wt-bootstrap` lists clusters whose worktree is gone in its JSON's `pgLeftovers`. Neither destroys one, since its data may be durable; `pg-dev-up list` shows them and the `pg-dev-up --instance <key> destroy` that removes one. Both helpers stay silent where `pg-dev-up` is absent.

### Mid-Session Refresh

If you add a new workspace package after the container has started, its `node_modules` will not be shadowed until you run:

```bash
shadow-refresh.sh
```

This re-runs detection and mounts tmpfs over any new directories that were not previously shadowed.
Already-mounted paths are skipped.
It has an effect only where startup would have shadowed: in the two modes that decline to shadow — `--isolated`, and the dir-mounted image-store **writer** container — it skips itself and exits 0 without mounting, so running it there is a harmless no-op ([Mid-Session Packages](#mid-session-packages)).

### Lifecycle

Subpackage shadow mounts are **ephemeral** — they use tmpfs (memory-backed) and are lost when the container stops.
After restarting (or resuming) a container, run `pnpm install` to repopulate subpackage `node_modules` from the per-container pnpm store.
With a warm store this typically takes only a few seconds.

The root `node_modules` (`agent-nm-<agent>-<project>`) and the `.worktrees` tree with its pnpm store (`agent-wt-<agent>-<project>`) are **Docker volumes**, not tmpfs — they persist across restarts, so the store stays warm and worktree installs stay cheap.

A shadow whose target does not exist yet (a `.powbox.yml` literal, or any `bin`/`obj` on a never-built .NET project) needs a **mountpoint directory** underneath the tmpfs, and only that directory outlives the container.
`shadow-mounts.sh` runs as root, so it hands each directory it creates the uid/gid of the nearest existing ancestor — the host owner of the checkout on a bind mount.
Without that, a native-Linux host would be left with empty root-owned `bin`/`obj` directories it could neither populate nor delete after the container stopped, breaking the next host-side `dotnet build`.

Because those subpackage shadows come back **empty** after a restart while the persistent root `node_modules` still carries pnpm's workspace-state cache (`.pnpm-workspace-state-v1.json`), pnpm would otherwise report "Already up to date" and skip relinking them — leaving `vitest`/`tsc`/`eslint` and other per-package `.bin` entries unresolvable until a manual fix. To avoid this **empty-shadow trap**, the entrypoint drops that cache file at container start, so the first `pnpm install` after a restart does a real, relinking install and self-heals automatically. If subpackage binaries are ever still missing — a `pnpm install` reports "Already up to date" yet the per-package `.bin` entries don't resolve, e.g. because something repopulated the cache mid-session — run `pnpm-shadow-doctor` to detect the trap and `pnpm-shadow-doctor --fix` to repair it (it removes the stale cache file and reinstalls to relink the shadows).

### Configuration

Each tmpfs mount is capped at **2 GB**.
Because tmpfs allocates lazily, this ceiling bounds the worst case and does not reserve memory up front — an empty or lightly used mount costs almost nothing.
There is no runtime override: `shadow-mounts.sh` runs as root through a sudo grant that passes none of the caller's environment, so it has no channel to receive one, and keeping it that way means no caller-supplied value reaches its root-run `mount -o` string.
If a mount fills up, `pnpm install` will fail with a clear `ENOSPC` error; to raise the cap, edit `TMPFS_SIZE` in `docker/shared/shadow-mounts.sh` and rebuild the image.

### Security

`shadow-mounts.sh` is a root-owned, immutable script invoked via scoped sudo.
It refuses to mount outside `/workspace/`.
It reaches each target by walking down from `/workspace` one directory at a time, through a workspace that must be its own mount, and creates, chowns and mounts only the directory it holds, so a path component swapped for a symlink or renamed mid-run cannot redirect it outside the workspace (see [docs/entrypoint-and-runtime.md](docs/entrypoint-and-runtime.md)).
tmpfs mounts are container-namespace-scoped and invisible to the host — not an escape vector.

The container requires **`CAP_SYS_ADMIN`** (granted in `compose.shared.yml`) because Docker's default seccomp profile blocks the `mount` syscall without it.
Note that `CAP_SYS_ADMIN` is granted to the container as a whole by Docker — sudoers restricts which commands may be run via `sudo`, but does not scope a Linux capability to a single script.
The `node` user cannot invoke arbitrary commands as root (sudo is scoped), but any process in the container holds `CAP_SYS_ADMIN` for its lifetime.
`shadow-refresh.sh` requires this capability mid-session, so it cannot be dropped after startup.

## Commands

The user-facing command surface lives at the repo root and in `commands/`:

- `build.sh` and `build.ps1` at the repo root for image builds
- `commands/claude-container.*`, `commands/codex-container.*` and `commands/muse-container.*` for launches
- `commands/smoke-test.*` for smoke-testing the unified agent image
- `commands/prune-volumes.*` for orphaned `agent-nm-*` / `agent-wt-*` / `agent-ws-*` / `agent-podman-*` / `agent-muse-*` cleanup
- `commands/reset-claude-history.*` for wiping Claude session history from the shared `claude-config` volume
- `commands/update-skills.*` for re-seeding the image-baked skills onto the `claude-config` / `codex-config` volumes, with `--prune`/`--adopt-all` to drop obsolete seeds and resolve unmarked name-collisions (its in-container worker is `docker/shared/update-skills-incontainer.sh`; the shared copy logic and `.powbox-seeded` marker live in `docker/shared/seed-skills.sh`, also used by the entrypoint hooks)
- `commands/check-updates.*` for checking whether newer agent releases are available

## Volatile Containers

By default a launch keeps one persistent container per project and agent and reuses it; `--volatile` / `-Volatile` instead starts a fresh container and removes it when it exits.
Both use the same deterministic container name, so a volatile launch **replaces** a stopped container of that name: it removes it with `docker rm` (and says so), then creates the fresh one.
As on every other recreate, named volumes (agent config, GitHub CLI, `node_modules`, `.worktrees`, Podman storage, a Muse container's sessions, a self-hosted `agent-ws-*` workspace) are kept; the old container's writable layer, meaning anything written outside those volumes such as `apt-get` packages, is lost.
A **running** container is never replaced: the launch refuses and asks you to stop it first, or to relaunch without `--volatile` to attach to it.
Once the volatile container exits it is gone, so the next default launch creates a new persistent container.

With other flags:

- `--persist` / `-Persist` — the stopped container is still replaced, but the fresh one is kept on exit instead of removed, so later default launches reuse it.
- `--detach` / `-Detach` — the fresh container runs in the background and is still removed when it exits; add `--persist` to keep it. A default launch while it runs attaches to it.
- `--resume` / `-Resume` — refused before anything is touched: resuming restarts the existing container as created, which contradicts replacing it.
- `--isolated` — a named instance is replaced like a dir-mounted container, and its `agent-ws-*` volume keeps the checkout, so the fresh container starts on the same working tree (add `--reclone` to wipe it and clone again). An unnamed instance gets a new name every launch, so there is nothing to replace. The `agent-ws-*` volume outlives the volatile container; `agent-prune-volumes` drops it once no container uses it, and any unpushed work in that checkout is lost then, so push before pruning.

## Resuming Sessions

Session resumption is opt-in via `--continue` / `-Continue` on `cc`, `cx` and `cm` (and on the underlying `commands/*-container.*` scripts).
Without the flag, every agent starts a fresh session — useful because resumed sessions inherit the prior run's inference-duration stats and other counters that `/clear` does not reset.
Pass the flag when you want to pick up an interrupted session (for example after a forced reboot or crash).

The flag decision is baked into the container's CMD at creation time.
When the requested flag value differs from what the stopped container was created with, the launcher recreates the container — the same recycling mechanism used for `--ctx` / `-Ctx` changes.
Persistent state in named volumes (agent config, GitHub CLI, pnpm store, etc.) is unaffected by this recreation.
That includes the session history the flag is about: Claude and Codex keep theirs on their config volumes and a Muse container on its `agent-muse-<container>` volume, so `--continue` after a plain launch recreates the container and still finds the session.
If the container is already running with a different flag value, the launcher attaches to the existing process and warns that the flag is ignored; stop and relaunch to apply the change.

Per-agent behavior when `--continue` is set:

- **Claude** — the launcher checks `~/.claude/projects/<slug>/` inside the container and passes `--continue` when history is present; when no history exists it falls back to a plain `claude` launch (bare `claude --continue` would otherwise exit with "No conversation found").
- **Codex** — the launcher passes `resume --last`. Codex filters that to the current working directory and falls through to a fresh interactive session when no resumable session exists there.
- **Muse** — the launcher runs `muse export --last` inside the container as a probe and passes `resume --last` when it finds a session for the working directory; when it finds none it falls back to a plain `muse` launch (bare `muse resume --last` would otherwise exit with "no retained sessions found for this workspace"). Muse's sessions are per container, so this resumes what that project's Muse container ran, not a Muse review made from its Claude or Codex container.

The `codex exec ...` path (`--exec` / `-Exec`) stays non-resuming regardless of `--continue`, so one-shot tasks do not unexpectedly attach to prior interactive history.
`--shell` / `-Shell` likewise ignores `--continue` — the container opens a plain zsh.

Use `/clear` inside Claude to discard the resumed context without touching other projects, or run the reset script below for a full wipe across all projects.

Using the explicit `--resume` / `-Resume` flag always restarts the container exactly as originally created — any `--continue` value passed alongside is ignored (a warning is printed), same as `--ctx`.

### Wiping Session History

`commands/reset-claude-history.*` prunes per-project conversation history, todo state, and shell snapshots from the shared `claude-config` volume.
Credentials (`.credentials.json`) and user settings (`settings.json`) are preserved, so no re-auth is required after a reset.

The script refuses to run if any container currently has the `claude-config` volume mounted — stop running Claude containers first (`agent-list` / `cc-list` help identify them).

```bash
# Preview what would be deleted
./commands/reset-claude-history.sh --dry-run

# Prune with a confirmation prompt
./commands/reset-claude-history.sh

# Prune without prompting (for scripted use)
./commands/reset-claude-history.sh --force
```

On PowerShell, use `-WhatIf` for a preview and `-Force` to skip the confirmation prompt:

```powershell
.\commands\reset-claude-history.ps1 -WhatIf
.\commands\reset-claude-history.ps1
.\commands\reset-claude-history.ps1 -Force
```

If you are using the profile shortcuts described below, the same script is exposed as `agent-reset-claude-history` — all flags (`--dry-run`/`--force` on bash, `-WhatIf`/`-Force` in PowerShell) are forwarded.

## Profile Shortcuts

The repo ships a pair of shell libraries — `shell/powbox.sh` (bash/zsh) and `shell/powbox.ps1` (PowerShell) — that define all the short commands (`cc`, `cx`, `cm`, `agent-prune`, `agent-list`, etc.). Dot-source or `source` the appropriate file from your shell profile and pull updates with `git pull`; there is nothing to copy-paste per release.

Functions exposed by both libraries:

- `cc`, `cx`, `cm` — launch Claude, Codex or Muse (where the image [bakes it](#optional-third-harness-muse-code)) in the current directory (or a given path), forwarding every flag to the underlying `commands/*-container.*` script. Add `--isolated`/`-Isolated` (with a repo positional or `--repo`/`-Repo`) for [self-hosted mode](#self-hosted-mode---isolated); the positional is then a repo spec, not a path, so the cd-after-launch is suppressed
- `cci`, `cxi`, `cmi` — resume a named self-hosted Claude, Codex or Muse instance by `--name`/`-Name` alone, using the stored repo label to reconstruct the isolated launch; if the name is ambiguous across repos, they list the matches and stop
- `cc-list`, `cx-list`, `cm-list`, `agent-list` — list agent containers (self-hosted ones get a trailing `[self-hosted name=… repo=… ref=…]` marker so you can resume an instance by its `--name` without an inspect)
- `agent-volumes` — list agent-related Docker volumes
- `agent-prune-stopped`, `agent-prune-volumes`, `agent-prune` — cleanup helpers
- `agent-check-updates` — compare baked agent versions against the latest npm releases, the base image's recorded source digest against the current `node:26-trixie-slim` registry digest, and the [layer set](#layer-sets) the agent image was built from against the one `.powbox-layers` selects now (the `Layers` row; "none — lean image" when neither has one)
- `agent-update` — show the full update report, then (only when something is stale) prompt for confirmation before rebuilding. A stale base triggers a full `build.sh all --pull --no-cache` (base, the layer-set image when a set is selected, and the agent image on top); otherwise the unified image is rebuilt once with each binary's version pinned, so only the stale agent's layer (plus the cheap layers above it) rebuilds while the unchanged binary's layer is reused from cache — no `--no-cache`. A stale layer set (the set was edited, another was selected, or the selector was removed) rebuilds through the `agent` target from cache, without `--pull` and without touching the base: the layer-set image is rebaked when it is not current and the agent is rebuilt on it (or on the base, with no set selected), both binaries pinned to their baked versions unless they are stale too. On confirmation it re-checks, so an update you approve in another terminal while the prompt waits is still picked up. A missing or unlabeled image counts as stale, so this also bootstraps a machine that has no images yet. After a successful rebuild it offers (on a TTY) to re-seed skills from the fresh image via `agent-update-skills`.
- `agent-update --refresh` (PowerShell: `-Refresh`) — rebuild even when nothing is stale: the full stack (base, the layer-set image when a set is selected, and the agent) is rebuilt from the current repo state, cached and without `--pull`, with every current binary pinned to its baked version — the way to pick up powbox recipe changes (a changed Dockerfile layer busts its own cache by content, so no `--no-cache` is needed; unchanged layers are reused). At a new commit with an unchanged recipe, the base and the layer set are expected to come out of the cache with new labels only, and so are the agent's Codex, linter and Claude install layers when the previous build pinned the same versions, as an earlier `agent-update` leaves it; the top metadata layer and the cheap layers above it rebuild, as at every new commit. The first `--refresh` after an unpinned `./build.sh` run (both versions at `latest`) reinstalls both agents once, because the version arguments change from `latest` to numbers. When updates *are* pending, `--refresh` takes them too and widens the rebuild to the full stack.
- `agent-full-rebuild` — the nuclear option: re-pull the upstream base image and rebuild everything (base, layer-set image, agent) from scratch with the latest package and agent versions (`build.sh all --pull --no-cache`), for when the images are in an unknown state and you want a clean slate. For plain recipe changes `agent-update --refresh` is much faster. (To rebuild with one agent held at a specific version, call the build script directly: `build.sh agent --claude-version <v> --codex-version <v>`.)
- `agent-reset-claude-history` — wipe per-project Claude session history from the shared `claude-config` volume (credentials and settings preserved); forwards flags like `--dry-run`/`--force` (bash) or `-WhatIf`/`-Force` (PowerShell)
- `agent-update-skills` — re-seed the image-baked skills onto the `claude-config` / `codex-config` volumes, overriding the startup no-clobber so a rebuilt image's updated skill text replaces the stale volume copies. Skills are tracked by a `.powbox-seeded` ownership marker, so it refreshes only powbox's own copies and leaves user-authored skills alone. Flags: `--dry-run`/`-DryRun` (preview the plan), `--prune`/`-Prune` (remove obsolete seeds no longer baked), `--adopt-all`/`-AdoptAll` (take the baked version of unmarked name-collisions); on a TTY it prompts before pruning/adopting. Rebuild the image first so the baked skills are current.
- `agent-image-info` — print the powbox commit that built each layer of `powbox-agent:latest` (base / layers / codex / claude/top) from the image's `powbox.commit.*` labels, with the layer set's name and digest (or "none (lean image)"), plus your working-tree HEAD, so a stale image is obvious even when the agent binaries are current. In-container, the baked `powbox-provenance` command prints the base, Codex and Claude commits from `/home/node/.powbox/*.commit`; the layer-set commit is host-side only. See [Image provenance](#image-provenance).

### Environment Variables

Both libraries honour the same variables:

| Variable | Default | Effect |
|---|---|---|
| `POWBOX_ROOT` | auto-detected from the script's location | Path to your PowBox checkout. Only needed if auto-detection fails. |
| `POWBOX_CD_AFTER_LAUNCH` | `1` | When `cc`/`cx`/`cm` is called with an explicit project path, cd into that path after the container exits. Set to `0` (or `false`/`no`/`off`) to stay in the original directory. |
| `POWBOX_MUSE_VERSION` | unset (`none`) | Standing opt-in for baking the optional Muse Code harness: `latest` or a full release id. Read by `build.sh`/`build.ps1` when no `--muse-version`/`-MuseVersion` is passed; when it is unset too, the build keeps whatever the existing `powbox-agent:latest` was built with. See [Optional third harness](#optional-third-harness-muse-code). |
| `POWBOX_AGY_VERSION` | unset (`none`) | Standing opt-in for baking the optional Antigravity CLI (`agy`): `latest` or a release tag. Read by `build.sh`/`build.ps1` when no `--agy-version`/`-AgyVersion` is passed; when it is unset too, the build keeps whatever the existing `powbox-agent:latest` was built with. See [Optional peer harness](#optional-peer-harness-antigravity-cli). |
| `POWBOX_PODMAN` | `auto` | Whether to pass the host devices rootless Podman needs into the agent: `/dev/fuse` (fuse-overlayfs `overlay` storage driver; absence falls back to the slower `vfs`) and `/dev/net/tun` (nested-container networking; absence breaks default `podman run`). `auto` attaches each device when the launcher's host shell can see it; `on` forces both (use when the Docker daemon/VM has them but the host shell doesn't, e.g. Docker Desktop); `off` skips both. (`POWBOX_FUSE` is a deprecated alias for this variable.) |
| `POWBOX_PG_RAM_SIZE` | `2g` | Size bound of the RAM-backed tmpfs at `/run/pg-dev-up` that `compose.shared.yml` gives every agent container, where `pg-dev-up` (in images built with the `full` layer set) keeps its non-durable test clusters; all clusters in the container share it, and pages count against memory only once written. Any tmpfs size (`512m`, `4g`); never `0`, which a tmpfs reads as unlimited. Read when the container is created, so a reused container keeps its old size, and one created before this mount existed puts its clusters on disk, until it is removed and recreated. |
| `POWBOX_WSL_REGISTRY_STUB` | unset (stub on) | Set to `0` (exactly) to make the image's `reg.exe` stub answer Claude Code's Windows policy read as unreadable, which keeps the `rm`-prompt waiver off on a Docker Desktop (WSL2-kernel) host; read when the container is created, so a reused container keeps its old value until it is removed and recreated. See [`rm` prompts under bypass mode](#rm-prompts-under-bypass-mode). |

Export/assign these before sourcing the library — or before calling `cc`/`cx`/`cm` — to change behavior without editing the script.

### PowerShell

Add one line to your `$PROFILE` (`notepad $PROFILE`) and reload with `& $PROFILE`:

```powershell
# Optional: only needed if auto-detection fails.
# $env:POWBOX_ROOT = "C:\path\to\powbox"

. "C:\path\to\powbox\shell\powbox.ps1"
```

Common usage:

```powershell
# Launch Claude in the current folder
cc

# Launch Claude in a specific folder, opening a shell instead
cc C:\Projects\MyApp -Shell

# Launch Codex in the current folder
cx

# Run Codex headless
cx -Exec "fix the failing tests"

# Launch Muse in the current folder (needs an image built with Muse)
cm

# Self-hosted: clone the repo into a private volume (see "Self-Hosted Mode")
cc -Isolated owner/repo -Name feature-a

# Resume that named self-hosted Claude instance later
cci feature-a

# Launch either agent with a read-only reference folder at /ctx/specs
cc -Ctx C:\Docs\specs

# Prune orphaned node_modules volumes (dry run first)
agent-prune-volumes -WhatIf
agent-prune-volumes

# Remove all stopped agent containers
agent-prune-stopped

# Full cleanup: remove stopped containers and prune orphaned volumes
agent-prune

# Check for newer agent releases
agent-check-updates

# Review the update report and confirm before rebuilding stale images
agent-update

# Rebuild the full stack from the current repo state (cached) even with no updates
agent-update -Refresh

# Nuclear: re-pull the base and rebuild everything from scratch
agent-full-rebuild

# Re-seed updated baked skills onto the config volumes (preview, then apply)
agent-update-skills -DryRun
agent-update-skills
# Also drop obsolete seeds and take baked versions of unmarked name-collisions
agent-update-skills -Prune -AdoptAll

# List Claude containers
cc-list

# List Codex containers
cx-list

# List Muse containers
cm-list

# List all agent containers
agent-list

# List agent volumes
agent-volumes
```

All flags accepted by `commands/claude-container.ps1`, `commands/codex-container.ps1` and `commands/muse-container.ps1` are forwarded by these functions, so `-Build`, `-Detach`, `-Persist`, `-Resume`, `-Continue`, `-Volatile`, and `-Ctx` all work as documented.

### Bash / zsh

Add one line to `~/.bashrc` or `~/.zshrc` and reload with `source ~/.bashrc` (or `source ~/.zshrc`):

```bash
# Optional: only needed if auto-detection fails.
# export POWBOX_ROOT="$HOME/path/to/powbox"

source "$HOME/path/to/powbox/shell/powbox.sh"
```

Common usage:

```bash
# Launch Claude in the current folder
cc

# Launch Claude in a specific folder, opening a shell instead
cc ~/projects/myapp --shell

# Launch Codex in the current folder
cx

# Run Codex headless
cx --exec "fix the failing tests"

# Launch Muse in the current folder (needs an image built with Muse)
cm

# Self-hosted: clone the repo into a private volume (see "Self-Hosted Mode")
cc --isolated owner/repo --name feature-a

# Launch either agent with a read-only reference folder at /ctx/specs
cc --ctx ~/docs/specs

# Prune orphaned node_modules volumes (prompts for confirmation)
agent-prune-volumes

# Remove all stopped agent containers
agent-prune-stopped

# Full cleanup: remove stopped containers and prune orphaned volumes
agent-prune

# Check for newer agent releases
agent-check-updates

# Review the update report and confirm before rebuilding stale images
agent-update

# Rebuild the full stack from the current repo state (cached) even with no updates
agent-update --refresh

# Nuclear: re-pull the base and rebuild everything from scratch
agent-full-rebuild

# Re-seed updated baked skills onto the config volumes (preview, then apply)
agent-update-skills --dry-run
agent-update-skills
# Also drop obsolete seeds and take baked versions of unmarked name-collisions
agent-update-skills --prune --adopt-all

# List Claude containers
cc-list

# List Codex containers
cx-list

# List Muse containers
cm-list

# List all agent containers
agent-list

# List agent volumes
agent-volumes
```

All flags accepted by `commands/claude-container.sh`, `commands/codex-container.sh` and `commands/muse-container.sh` are forwarded, so `--build`, `--detach`, `--persist`, `--resume`, `--continue`, `--volatile`, and `--ctx` all work as documented.

To move the repo later, either rely on auto-detection (update the `source` / dot-source path) or update `POWBOX_ROOT` to the new path and reload your profile.

## Host Validation

Host-side validation requires Docker Desktop or Docker Engine with a working `docker buildx`.

Inspect the named Bake targets and tags with:

```bash
docker buildx bake --file docker-bake.hcl --print
```

Render the merged runtime config with:

```bash
docker compose -p powbox -f compose.shared.yml -f compose.agent.yml config
```

Smoke test the built image with:

```bash
./commands/smoke-test.sh
```

The run is layered: a hermetic tier of nine unit-suite entries (Stages 0a, 0b, 0d and 0f–0k, over nine distinct `scripts/test-*.sh` files) that needs no root, host database, nested engine, relaunch cycle or network but runs inside the image — eight entries target **baked** artifacts and Stage 0i targets the routed pnpm-wrapper source under its required `/workspace` contract — then six image/host stages: tool presence and key image config, a `pg-dev-up` functional test plus the daemon-backed scoped suite, the rootless-Podman engine, self-hosted (`--isolated`) launch, native-Linux dir-mount ownership, and the durable worktree-metadata recreate lifecycle.
An image built from a [layer set](#layer-sets) also runs the probes that set ships in `docker/layers/<set>/smoke-probes.txt` (Stage 1b), picked by the image's `powbox.layers.set` label; each committed set (`full`, `browser`) must keep that file, and a set of your own may delete it to opt out. The `pg-dev-up` and Podman stages run only when the image has `pg-dev-up` or `podman` on its `PATH` and are otherwise reported as not applicable, which is listed apart from skips and does not make the run partial; a presence probe, in the core list or in a set's probe file, is what fails an image that lost a tool it should have.
Stages self-skip rather than fail when the host cannot provide what they need (no `/dev/net/tun`, no root-owned fixture, no `mount --bind` privilege), and five of the six — Stages 2 through 6 — can be skipped explicitly with `POWBOX_SMOKE_SKIP_DB`, `POWBOX_SMOKE_SKIP_PODMAN`, `POWBOX_SMOKE_SKIP_SELFHOSTED`, `POWBOX_SMOKE_SKIP_DIRMOUNT`, or `POWBOX_SMOKE_SKIP_WORKTREE_META` (PowerShell: `.\commands\smoke-test.ps1 -SkipDb -SkipPodman -SkipSelfHosted -SkipDirMount -SkipWorktreeMeta`); Stage 1 has no skip variable, being the presence sweep the later stages assume and the residue that remains when all five are set — an end-of-run banner lists the skips so a partial run is not reported as a full one, with a narrow exception the chapter below names. See [docs/smoke-tests.md](docs/smoke-tests.md) for the orientation the scripts do not give you: what each stage is for, which entries run the `/repo` source and which the baked artifact, which stages reach the network and what a failed pull or clone costs, and which self-skips the banner cannot see. For what an individual stage asserts, read that stage's script.

After launching each agent at least once, `docker volume ls` should show one copy of the shared volumes `agent-gh-config` and `agent-zsh-history`, the per-container `agent-nm-<agent>-<project>` and `agent-wt-<agent>-<project>` volumes (for a dir-mounted JS/powbox project; a Go- or boundedly detected .NET-only repo gets only the latter, a non-dev folder neither, and `--isolated` an `agent-ws-<container>` volume instead), a per-container `agent-podman-<agent>-<project>` Podman store, an `agent-muse-<container>` session volume for each Muse container, plus separate `claude-config`, `codex-config`, `muse-config` and `gemini-config` volumes.

## Runtime Sanity Check

Launch an interactive shell with `--shell --volatile` to verify the container environment.
This replaces a stopped container for that project, losing anything in its writable layer such as `apt-get` packages (named volumes are kept), and removes the shell's container on exit (see [Volatile Containers](#volatile-containers)); stop a running one first.

### Claude

```bash
./commands/claude-container.sh /path/to/project --shell --volatile
```

Inside the container:

```bash
whoami
echo "$CLAUDE_CONFIG_DIR"
echo "$CLAUDE_CODE_EVEN_MORE_DANGEROUSLY_SKIP_PERMISSIONS"
echo "$CLAUDE_CODE_ENABLE_CFC"
ls -l /mnt/c/Windows/System32/reg.exe
claude --version
gh --version
pnpm config get store-dir
pwd
ls -ld node_modules
```

Expected results:

- user is `node`
- `CLAUDE_CONFIG_DIR` is `/home/node/.claude`
- `CLAUDE_CODE_EVEN_MORE_DANGEROUSLY_SKIP_PERMISSIONS` is `1`, `CLAUDE_CODE_ENABLE_CFC` is `0`, and `/mnt/c/Windows/System32/reg.exe` is the stub, `-rwxr-xr-x` and owned by `root` (see [`rm` prompts under bypass mode](#rm-prompts-under-bypass-mode))
- the pnpm store is per-container at `/workspace/<project>-<hash>/.worktrees/.pnpm-store` (co-located with worktrees so installs hardlink)
- working directory is `/workspace/<project>-<hash>`
- `node_modules` is writable by `node`

### Codex

```bash
./commands/codex-container.sh /path/to/project --shell --volatile
```

Inside the container:

```bash
whoami
echo "$CODEX_CONFIG_DIR"
codex --version
bwrap --version
gh --version
pnpm config get store-dir
pwd
ls -ld node_modules
```

Expected results:

- user is `node`
- `CODEX_CONFIG_DIR` is `/home/node/.codex`
- `bwrap` is available
- the pnpm store is per-container at `/workspace/<project>-<hash>/.worktrees/.pnpm-store` (co-located with worktrees so installs hardlink)
- working directory is `/workspace/<project>-<hash>`
- `node_modules` is writable by `node`

Codex preserves any existing `config.toml` settings in the `codex-config` volume, but the container now auto-seeds a missing `[tui].status_line` default.
The seeded status line uses Codex-native items for model, current directory, remaining context, 5-hour usage, weekly usage, and used tokens.
Terminal window/tab titles use Codex's own defaults unless you configure `[tui].terminal_title`; powbox no longer seeds the unrecognized top-level `terminal_title` key.
If an older container already seeded that top-level key, remove it from `~/.codex/config.toml` to clear the startup warning.
That means a fresh or reset Codex config starts with a richer native status line, while existing user customizations remain untouched except for compatibility migrations such as replacing Codex's removed `context-remaining-percent` status item with `context-remaining`.

Claude likewise preserves existing `settings.json` values in the `claude-config` volume, and the container seeds one no-clobber default: a missing `respondToBashCommands` is set to `false`.
That keeps a fresh Claude config's `!` bash commands context-only — their output feeds your next prompt instead of triggering a reply after each one (Claude Code's pre-2.1.186 behavior).
Unlike the status line above, this default never re-asserts: set `respondToBashCommands` to `true` yourself and your choice survives every restart.
Containers that start together take turns at this file through an `flock` on `~/.claude/.powbox-settings.lock`; a start that finds another container holding it for over 2 seconds leaves `settings.json` and the instruction file as found, says so, and does both on the next start.
A `settings.json` that is empty is seeded afresh, and one that does not hold a single JSON object, whether garbled or a half-finished edit of yours, is replaced with the seeded defaults after its text is saved as `~/.claude/settings.json.powbox-replaced.XXXXXX`; the start names that file, so you can copy your settings back.
Programs that write the file without the lock, Claude Code itself among them, can still lose a change saved at the very moment a container starts.

The container also seeds `~/.claude/keybindings.json` when that file does not exist, with one binding, which makes Ctrl+Enter insert a new line in terminals that report modified keys, such as Windows Terminal 1.25 or later.
Without it the key triggers Claude Code's "send now" there, which submits a half-written prompt.
Older Windows Terminal versions, and the current one through tmux, send a line feed for it, which is a new line already, so the key now does the same with and without tmux.
Some other terminals, gnome-terminal among them, send a plain Enter, which still submits and which no binding can change.
"Send now" stays on Ctrl+X Ctrl+S, and Ctrl+J inserts a new line in every terminal.
An existing file is never changed, so if you already have one, add `"ctrl+enter": "chat:newline"` to its `Chat` context yourself.
To get the stock behavior back, edit the binding to `"ctrl+enter": "chat:sendNow"` rather than deleting the file, which would be seeded again on the next start.

## House Lint and Format Configuration

Three repo-root files state the house Markdown and shell style instead of leaving each contributor and editor to infer it.
PowerShell's house rules live separately in `PSScriptAnalyzerSettings.psd1` — see AGENTS.md "PowerShell Linting".
The two checks below differ in reach: Markdown lint is local-only, while `shfmt` also runs as an advisory Tier 0 step — so read this section alongside "Continuous Integration" rather than as part of it.

`.markdownlint.jsonc` carries the Markdown rule set — shared in spirit with the other Roubtec projects, with powbox-specific deviations noted inline — and `.markdownlint-cli2.jsonc` carries only the ignore globs for generated, vendored and container-local trees.
One directory refines the rule set: `docker/layers/.markdownlint.jsonc` extends it and turns off MD041 (first line must be a top-level heading) for the layer sets' `agent-notes.md` fragments, which the build appends under a heading of its own; it sits above the set directories so it never enters a set's build context or digest.
Run it with `markdownlint-cli2 "**/*.md"`; the agent image bakes `markdownlint-cli2` 0.25.0, and a repository pin or wrapper stays authoritative wherever one exists.
Markdown lint is **not** a CI gate today: no workflow lints this repo's Markdown, so its findings are advisory until someone adds the step.
Tier 1's smoke test does invoke `markdownlint-cli2`, but only to probe that the binary is baked at its pinned version — it lints a throwaway file, never the repository.
The tree is not clean under this config yet (81 findings across 26 files as of this commit), so compare against the base branch rather than expecting a zero exit — the same "not yet normalized" caveat the `shfmt` step carries.

`.editorconfig` states the shell indentation convention (`indent_style = tab` for `*.sh`), which is the form `shfmt` itself reads.
Tier 0's advisory `shfmt` step runs `shfmt -d` with no style-override flags over the scripts a PR changes.
The declaration records the convention `shfmt` already applies by default rather than changing what it checks, so editors and `shfmt` agree on the same style.
See AGENTS.md "Validating Changes" for the `docker/shared/` extensionless-helper exception, and `.editorconfig`'s own comment for the handful of scripts that predate the convention.

## Continuous Integration

GitHub Actions validate powbox on `ubuntu-latest` — a hosted native-Linux VM
running a first-class Docker daemon (not Docker Desktop on Windows/WSL) — so the
build / mount / identity / exec-bit defect class that Windows/WSL masks (git there
ignores filemode, the bind mount reports `0755`, uid semantics differ) is caught
automatically on PRs instead of during a manual VPS stand-up. Two layered
workflows keep cost proportional to the change:

- **Tier 0 — every PR except a `non-code`-labelled one** (`.github/workflows/native-linux-ci.yml`, about a minute, no
  Docker): static guards — an exec-bit check (`scripts/check-exec-bits.sh`, the
  PR #51 class), `shellcheck` (error severity) over all `*.sh`, an advisory
  `shfmt` on the scripts a PR changes, and `Invoke-ScriptAnalyzer`
  (PSScriptAnalyzer, using `PSScriptAnalyzerSettings.psd1`) over all `*.ps1`,
  and a layer-set contract scan (`scripts/layers-digest.sh`) over every
  committed set under `docker/layers/` except the user-owned `custom/`, which
  fails naming the set when one breaks the contract or has no `Dockerfile` and
  is the only CI check on `full`, the set Tier 1 never builds —
  plus `scripts/run-pure-shell-tests.sh`, which discovers and runs in parallel
  every native-Linux-hermetic `scripts/test-*.sh` source suite not explicitly
  routed to the smoke test. The current 34-suite set is `test-agent-instructions.sh`,
  `test-apt-get-wrapper.sh`, `test-claude-hook-skew.sh`,
  `test-claude-keybindings-seed.sh`,
  `test-codex-hook-config.sh`, `test-context-mount-config.sh`, `test-detect-shadows.sh`,
  `test-egress-allow-list.sh`, `test-entrypoint-agent-registry.sh`,
  `test-golangci-lint-wrapper.sh`,
  `test-image-store-writer-gate.sh`, `test-launcher-muse.sh`,
  `test-launcher-tail-reread.sh`,
  `test-launcher-volatile.sh`, `test-layer-sets.sh`,
  `test-learnings-sweep-collect.sh`,
  `test-no-early-exit-pipes.sh`, `test-ownership-negative-control.sh`,
  `test-peer-review-run.sh`,
  `test-podman-compose-healthcheck.sh`, `test-podman-runtime-reset.sh`,
  `test-ps-docker-format.sh`,
  `test-rm-prompt-bypass.sh`, `test-seed-marker-source.sh`,
  `test-sensitive-host-path.sh`, `test-shadow-mounts-chown.sh`,
  `test-shadow-refresh-guard.sh`, `test-smoke-probe-wrapper.sh`,
  `test-stage-agent-reference.sh`, `test-stage-agent-template.sh`,
  `test-sync-codex-skills.sh`,
  `test-wf-check.sh`, `test-wf-status.sh`, and `test-wt-orphan-safety.sh`.
  `test-no-early-exit-pipes.sh` is itself a guard over the others: it fails when
  a suite, or a repo-local skill script under `.claude/skills/` that a suite
  runs, pipes into an early-exiting consumer (`grep -q`, `head`, …) under
  `pipefail`, a check that fails at random when the producer dies of SIGPIPE;
  its header names the in-process replacements and the
  `# early-exit-pipe-ok: <reason>` escape for a deliberate payload.
  A new suite is selected automatically; a
  suite-named log heading makes any non-zero exit obvious. The detect-shadows
  suite needs the jq-compatible filters provided by **jq-backed python-yq**, so
  the job installs it into a throwaway venv from
  `.github/requirements/python-yq.txt` — the whole dependency closure pinned and
  SHA256-verified via `pip --require-hashes`, the same pinned-and-hashed contract
  as the `shfmt` step — and puts it ahead of the runner image's preinstalled
  mikefarah Go `yq`, which cannot parse the detect-shadows filters.
  The Podman-health-check suite only requires the `yq -r` operations that its
  behavioral capability probe exercises; any implementation that passes that
  probe works, including mikefarah `yq` v4.45.1.
  The source `wf-check` suite needs the helper's exact Acorn 8.15.0 and
  acorn-walk 8.3.5 pins, so the job installs them without lifecycle scripts in a
  throwaway npm prefix and exposes only those private module paths to the test.
  Four suites are explicitly routed to the smoke test instead: `test-gh-review-threads.sh`
  and `test-dc-helpers.sh` need their separately fetched/baked helpers
  (`gh-review-threads`, and the `dc-enter`/`dc-remove` pair),
  `test-pnpm-shadow-wrapper.sh` needs the image's writable `/workspace`
  production root, and `test-pg-dev-up-scoped.sh` starts real PostgreSQL daemons
  using the server binaries only the `full` set bakes. Tier 1's smoke runs the
  first three; it builds no image with PostgreSQL, so only the maintainer's host
  smoke run against a `full` image runs the fourth. Deliberate Stage 0 repeats target baked artifacts; Tier 0
  targets `/repo` source, so those are two-target checks rather than duplicate runs.
- **Tier 1 — only on image-affecting paths** (`.github/workflows/native-linux-build.yml`):
  builds and smokes two images in two sequential passes, lean first — the lean
  image (the agent directly on the base, no `.powbox-layers`) and then lean +
  the committed `browser` layer set (`browser` written into the gitignored
  `.powbox-layers`, then `./build.sh agent`). The second pass tests the
  layer-set mechanism rather than every tool install: the layer-set bake and
  its cache, both agents' seeded instruction templates (each pass compares the
  template baked for Claude and for Codex with the expected source byte for
  byte, and the `browser` pass checks that the set's notes heading appears
  exactly when the staged template carries notes), the baked agent reference
  directory (each pass compares it with its source, file for file, and the
  `browser` pass checks that the set's tool table reached `tooling.md` under
  its heading), and Stage 1b, by running it
  against the built image with a two-probe file whose second probe fails and
  asserting that it fails naming probe 2 with the manifest. The maintainer's
  `full` set is never built in CI: the maintainer builds it by hand and fixes it
  when an upstream installer breaks, and Tier 0's contract scan is its CI
  guard. Each pass asserts the built agent image's `powbox.layers.set` label
  (none for lean, `browser` for the second pass), so a pass that built on the
  wrong parent fails rather than smoking the same image twice. Each pass runs
  `./commands/smoke-test.sh` under
  `POWBOX_SMOKE_REQUIRE_IMAGE=1`, so an absent image is a hard error instead of a
  run whose image-gated checks self-skip into a false green. Neither image has
  PostgreSQL or Podman, which only `full` installs, so both passes report
  Stage 2 (`pg-dev-up`) and Stage 3 (rootless Podman) as not applicable, which
  does not make a run partial. Stage 3's `powbox.podman` label check still
  runs on both and asserts that the image has neither Podman nor the label;
  Stages 2 and 3, `scripts/test-pg-dev-up-scoped.sh` and the label check's
  other direction (Podman together with the label) run only in the
  maintainer's host smoke run against a `full` image (see "What CI covers vs.
  what stays VPS-only" below). A
  final, stricter smoke step then runs `scripts/smoke-test-worktree-metadata.ps1`
  once, against the `browser` image, because the Bash umbrella never invokes the
  PowerShell mirror and this runner is the only automated configuration where
  its Stage 6 mountpoint-ownership assertions have teeth (see
  [docs/smoke-tests.md](docs/smoke-tests.md) → "The PowerShell mirror").
  Two last steps run `scripts/smoke-test-ownership-negative-control.sh` once
  per Stage 6 driver: against a derived image whose `shadow-mounts.sh` no
  longer chowns the mountpoint it creates, each driver's host-side ownership
  assertion must fail, so that coverage is checked in both directions (see
  [docs/smoke-tests.md](docs/smoke-tests.md) → "What each stage is for"). What
  triggers it is the workflow's `paths:` filter, which is the authoritative
  list; in summary, it covers the image's build inputs (`docker/**`,
  Dockerfiles, `compose*.yml`, `docker-bake.hcl`), the `build.*` entrypoints,
  the launch, image-build, layer-set, template-staging
  (`scripts/stage-agent-template.*`) and smoke-test scripts, three of the four
  `scripts/test-*.sh` suites routed to the smoke test above (not
  `test-pg-dev-up-scoped.sh`, which no Tier 1 image can run), and the workflow
  itself, but not anything under `docker/layers/full/**`, which the last
  `paths:` entry excludes (a PR that changes only `full` runs Tier 0 alone);
  skill/docs PRs run Tier 0 only, and Tier 1 carries the same `non-code` label
  gate as Tier 0 — though only Tier 0 subscribes to `labeled`/`unlabeled`, so
  toggling the label re-evaluates Tier 0 at once, while Tier 1 reads its gate
  only on the next `opened`/`synchronize`/`reopened` event and an already-queued
  or running Tier 1 is not called off (there the gate is belt-and-suspenders
  anyway: a docs PR never matches the paths above). The expensive base image is cached (a `docker
  save` tarball keyed on its inputs) so the common Tier-1 run rebuilds only the
  agent layers. The `browser` layer-set image is cached the same way, under a key
  that embeds the base key plus `docker/layers/browser/**`, the set's digest, the
  layer-set selector and digest scripts, and `scripts/build-image-lib.sh`, so a
  change under `docker/layers/browser/` alone misses only the layers cache. On a
  hit the job asks `build.sh`'s own currency test whether the loaded image is
  current: if it is, the `browser` pass must perform no layer-set bake, and if it is
  not, the job warns that the cache entry is stale rather than failing. That
  tarball repeats every base layer, so the two together hold the base twice in
  the repository's Actions cache quota.

### What CI covers vs. what stays VPS-only

The hosted runner is a native-Linux environment, so it covers the build,
exec-bit, file ownership, and container-identity wiring end to end. It does
**not** reproduce a few host-specific behaviors, which stay manually
VPS-validated (the VPS remains the backstop either way):

- **Egress firewall against real CGNAT ranges** and the netcup cloud-firewall
  interplay (PR #52's class) — hosted-runner networking differs.
- **FUSE / overlay storage performance** characteristics.
- **Rootless Podman and PostgreSQL** — only the `full` set installs them, and CI
  never builds it, so the smoke test's Stage 2 (`pg-dev-up`) and Stage 3 (the
  Podman engine, whose nested half also needs `/dev/net/tun` + `/dev/fuse`)
  run only in the maintainer's host smoke run against a `full` image.
- **Long-lived-host behavior** (a persistent VPS over time).

Fuller coverage of the first item is possible later by pointing the same Tier-1
workflow at a **self-hosted runner** (which, with `NET_ADMIN`, can exercise the
firewall) — more setup and a maintained runner, but the workflow itself runs
there unchanged. Covering the third would also need the workflow to build
`full`, on a runner that can expose `/dev/net/tun` + `/dev/fuse`.

## License

This project is licensed under the MIT License.

See [LICENSE](LICENSE).
