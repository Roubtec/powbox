# Agent Instructions

This file holds the directives every task needs. The deeper architecture/runtime detail is split into chapter docs so it does not weigh on every task's context — see [Where to read more](#where-to-read-more) and load only the chapter your task touches.

## Documentation Practices

Update [README.md](README.md) if there are any changes to the project overview, tech stack, or development practices.
When you change behavior described in a chapter doc (see the table below), update that chapter too.

Use one line per paragraph in Markdown if possible.

## Code Review Guidelines

Before doing a code review, read ALL existing review comments and threads on the PR for context before making suggestions. Findings previously delegated to follow-up work need not be re-raised unless the facts changed since the delegation.

## Git History Rewrites

Never rewrite published history with raw `git push --force`/`-f`. Use `git push --force-with-lease` (ideally the exact form `--force-with-lease=<branch>:<sha>`) so a concurrent push to the old tip is not silently clobbered.
The container sets `push.useForceIfIncludes=true` (in `docker/shared/entrypoint-core.sh`), which further requires that the remote tip you are overwriting was actually integrated locally — this only hardens `--force-with-lease` and does nothing for raw `--force`, so the no-raw-force rule above is what carries the protection. Keep one writer per PR branch; that remains the strongest safeguard against lost pushes.

## Key Paths

| Path | Purpose |
|------|---------|
| `/workspace/<project-slug>` | Project directory (working directory). Dir-mounted mode (default): a host bind mount, slug `<name>-<hash>`. Self-hosted (`--isolated`): a container-local volume, see the last row |
| `/ctx` | Optional context mount root; external folders are mounted under `/ctx/<name>` via `--ctx` or `ctx:` config |
| `/home/node/.claude` | Claude config volume (`claude-config`); always mounted regardless of primary agent |
| `/home/node/.codex` | Codex config volume (`codex-config`); always mounted regardless of primary agent |
| `/home/node/.config/muse` | Muse Code config volume (`muse-config`): login, settings and the rendered instruction file; always mounted, used only by an image that bakes Muse |
| `/home/node/.local/share/muse` | Muse Code's data directory (sessions and their index). A per-container volume (`agent-muse-<container>`) in a Muse container (`cm`); container-lifetime in a Claude or Codex container, where only Muse reviews write to it |
| `/home/node/.gemini` | Antigravity CLI config volume (`gemini-config`): sign-in, settings and conversations; always mounted, used only by an image that bakes `agy` |
| `/home/node/.agent-container/<agent>` | Per-agent image-baked seed assets (template, skills, statusline, build epoch); read via `AGENT_SEED_DIR` |
| `/home/node/.config/gh` | Shared GitHub CLI auth volume |
| `/workspace/<project-slug>/node_modules` | Per-container package volume (`agent-nm-<agent>-<project>`); dir-mounted JS/powbox projects only |
| `/workspace/<project-slug>/.worktrees` | Per-container worktrees volume (`agent-wt-<agent>-<project>`); also holds durable per-worktree git metadata at `.worktrees/.gitworktrees` (bind-mounted over `.git/worktrees`), the per-container pnpm store at `.worktrees/.pnpm-store` (JS/powbox gate only), Go caches (`.worktrees/.gomodcache`, `.worktrees/.gocache`, per-worktree `.worktrees/.golangci-cache/…`), the shared NuGet packages folder (`.worktrees/.nuget`), the shared Playwright browsers cache (`.worktrees/.ms-playwright`), and opt-in ccache (`.worktrees/.ccache`); dir-mounted JS/powbox, `go.mod`, or boundedly detected .NET projects |
| `/workspace/<repo-slug>[-<name-slug>]-<instance-hash>` | Self-hosted (`--isolated`) per-instance workspace volume (`agent-ws-<container>`) — the clone plus `node_modules`, `.worktrees`, and the pnpm store / Go caches / NuGet packages / Playwright browsers / ccache as subdirs; replaces the bind mount and the two volumes above |

Both config volumes are always mounted (not just the primary agent's) so the primary agent can invoke the other in-container; see README "Cross-Agent Delegation".

## File Conventions

- Default to LF across the repo.
- Keep Windows-specific files (`.ps1`, `.bat`, `.cmd`) in CRLF.
- Save `.ps1` files that contain non-ASCII characters as UTF-8 **with BOM**, so Windows PowerShell 5.1 does not mangle them (the CRLF rule above is orthogonal to the BOM).

## PowerShell Linting

- Lint with `pwsh -Command "Invoke-ScriptAnalyzer -Path . -Recurse"` from the repo root. `Invoke-ScriptAnalyzer` is a `pwsh` cmdlet, not a shell command on `PATH`. `-Recurse` is required: without it only the scripts directly in the given directory are analyzed (here just `build.ps1`), so the run reports nothing while `commands/`, `scripts/` and `shell/` go unchecked. Tier 0 runs the same recursive pass and blocks on error-severity findings.
- `pwsh` and PSScriptAnalyzer ship only in images built with the `full` layer set; see [Validating Changes](#validating-changes) for working on the lean image.
- The repo-root `PSScriptAnalyzerSettings.psd1` is auto-applied (PSScriptAnalyzer discovers it in the analyzed directory). The `full` layer set bakes it as the house default at `/usr/local/share/powershell/PSScriptAnalyzerSettings.psd1` from its own byte-identical copy, `docker/layers/full/PSScriptAnalyzerSettings.psd1`, because a set's build context is its own directory; edit the root file and copy it over, since `scripts/test-layer-sets.sh` fails while the two differ. It excludes rules that clash with these CLI-style scripts — see the file for the per-rule rationale.
- To override the config for a single run, pass an explicit `-Settings`: `-Settings @{}` for a full unfiltered pass against all default rules, or e.g. `-Settings @{IncludeRules=@('PSReviewUnusedParameter')}` to run one otherwise-excluded rule across the tree. Note that `-IncludeRule` alone does **not** override `ExcludeRules` — the auto-discovered config wins.

## Validating Changes

When you develop powbox from **inside** a powbox container, the validation surface is split: static checks and pure-shell tests run here, but anything that needs a built image runs on the host or in CI.

Developing powbox in-container needs an image built with the `full` layer set, because `pwsh` and PSScriptAnalyzer ship only there: PSScriptAnalyzer lints the `.ps1` files, and the pure-shell suites that cover a PowerShell twin run it under `pwsh`, skipping that half honestly without it, except `test-context-mount-config.sh`, which fails. On the lean image, rely on Tier 0, which runs the same recursive PSScriptAnalyzer pass and every pure-shell suite on each eligible PR.

Shell formatting convention: among the extensionless shell helpers (`docker/shared/`'s `wt-bootstrap`, `wt-enter`, `wt-remove`, `gitcat`, `peer-review-run`, `pnpm-shadow-doctor`, `cid`, and `powbox-provenance`, plus `docker/layers/full/pg-dev-up`), only `pg-dev-up` currently differs from default `shfmt`; its indented `case` bodies are accepted house style, and additions should match that existing style. CI's advisory `shfmt` check selects only changed `*.sh` files, so reviewers should not raise pre-existing default-`shfmt` diffs in extensionless helpers.

Runs in-container (do these before handing off):

- Static lint gates: `shellcheck` (Tier 0 CI blocks at `--severity=error`; run the default severity locally), `shfmt -d`, and PSScriptAnalyzer — see [PowerShell Linting](#powershell-linting). `shfmt` reads the repo-root `.editorconfig`, which records the tab indentation `shfmt` already defaults to, so editors follow the same convention the local run and CI's advisory step check.
- Markdown lint: `markdownlint-cli2 "**/*.md"`, configured by `.markdownlint.jsonc` (rules) and `.markdownlint-cli2.jsonc` (ignores). No workflow lints this repo's Markdown, so its findings are advisory; Tier 1's smoke test invokes `markdownlint-cli2` only to probe the baked binary's pinned version. The tree is not clean under it yet (81 findings across 26 files), so compare against the base branch rather than expecting a zero exit. See README "House Lint and Format Configuration".
- Pure-shell source suites: `./scripts/run-pure-shell-tests.sh` auto-discovers and runs the native-Linux-hermetic `scripts/test-*.sh` set in parallel, with isolated logs and suite-named failures; Tier 0 runs the same entry point on every eligible PR, so a new suite joins automatically.
- Four environment-dependent suites stay out of that source runner and run in the smoke test instead: `test-gh-review-threads.sh` and `test-dc-helpers.sh` need their separately fetched/baked helpers (`gh-review-threads`, and the `dc-enter`/`dc-remove` pair), `test-pnpm-shadow-wrapper.sh` needs the image's writable `/workspace` production root, and `test-pg-dev-up-scoped.sh` starts real PostgreSQL daemons using the server binaries only the `full` layer set bakes. Tier 1 smoke runs the first three automatically; it builds no image with PostgreSQL, so only the maintainer's host smoke run against a `full` image runs the fourth.
- Individual suites may honestly skip an optional platform/dependency case (for example `flock` or a newer Git ref backend); their own summary is the source of truth, while any non-zero suite exit still fails the runner loudly.

Needs the host or CI (cannot run here):

- Full image builds (`./build.sh base|layers|agent|all`). The in-container `docker` is a Podman shim with no `buildx bake`, so `scripts/build-image.sh` fails fast with host-build guidance rather than emitting a confusing `unknown flag: --file`.
- `commands/smoke-test.sh` and the per-stage smokes (`scripts/smoke-test-image.sh`, `scripts/smoke-test-dirmount.sh`, `scripts/smoke-test-podman.sh`, `scripts/smoke-test-selfhosted.sh`, `scripts/smoke-test-worktree-metadata.sh`) — they need a real built image and, in some cases, a relaunchable container that the running agent container cannot provide.

When validating a change requires a rebuilt image or a smoke run, stop and ask the user to build on the host (`./build.sh all`, or `build.ps1`) and restart the container from the rebuilt image — do not attempt an in-container build. Tier 1 CI also builds and smoke-tests image-affecting PRs targeting main (unless the PR is labeled `non-code`), both the lean image and lean + the committed `browser` layer set, so such a PR is normally covered. CI never builds the maintainer's `full` set: a change to it is validated by the maintainer's host build, and a PR that changes only `docker/layers/full/` does not start Tier 1. Tier 0 runs the layer-set contract scan (`scripts/layers-digest.sh`) over every committed set, `full` included, without a build.

The gates live in `.github/workflows/native-linux-ci.yml` (Tier 0 static guards) and `.github/workflows/native-linux-build.yml` (Tier 1 build + smoke).

## Security

- Firewall rules allow loopback and block private/local networks for both IPv4 and IPv6.
- `/etc/sudoers.d/node` must stay scoped to `/usr/local/bin/init-firewall.sh`, `/usr/local/bin/shadow-mounts.sh`, `/usr/local/bin/fix-workspace-perms.sh`, and the apt-get wrapper `/usr/local/libexec/powbox-sudo/apt-get` only (mode `0440`), plus a node-only `secure_path` that puts the wrapper's directory first so `sudo apt-get` resolves to it. Never grant `/usr/bin/apt-get` itself, and never put that directory on a `PATH`: root's `PATH` must keep reaching the real binary for build-time `RUN apt-get`. The wrapper (`docker/shared/apt-get-wrapper.sh`, pinned by `scripts/test-apt-get-wrapper.sh`) admits an allowlist of verbs, flags and package names and refuses everything else, such as `-o`/`-c` and local `.deb` files; keep it an allowlist. `fix-workspace-perms.sh` is root-owned and immutable and refuses to act outside `/workspace/`, like `shadow-mounts.sh`.
- Egress exceptions come only from the gitignored `.powbox-egress` in the powbox checkout, never from a workspace or `.powbox.yml`. `init-firewall.sh` reads them only from the container's creation-time environment (`/proc/1/environ`, read under PID 1's own uid and gid), revalidates them with the grammar it shares with `launch-agent.sh` (`docker/shared/egress-rules.sh`; `launch-agent.ps1` is held to it by `scripts/test-egress-allow-list.sh`), and inserts them only after the full default policy, so no input can remove a DROP. This is accident-grade protection against a mistaken or casual widening, not a determined agent. See README "Egress Firewall".
- The base image includes `bubblewrap` for sandboxing.

See README "Workspace Shadow Mounts → Security" for the `shadow-mounts.sh` / `CAP_SYS_ADMIN` rationale.

## Where to read more

The deep architecture/runtime detail lives in chapter docs under `docs/` so it does not load on every task. Read the chapter that matches what you are touching:

| When your task touches… | Read |
|---|---|
| Image layering (Codex-below-Claude), the optional layer-set image, per-agent seed assets, skill/workflow seeding, the worktree-helper three-layer split, provenance, obsolete-image cleanup | [docs/architecture.md](docs/architecture.md) → "Rules the file map does not state" |
| Launch modes & container/volume naming (dir-mounted vs. `--isolated` identity) | [docs/architecture.md](docs/architecture.md) → "Project Identity" · README "Self-Hosted Mode" |
| Volumes, the pnpm store, worktree `node_modules` hardlinking | [docs/architecture.md](docs/architecture.md) → "Volumes and Stores" · [docs/worktree-node-modules-hardlinks.md](docs/worktree-node-modules-hardlinks.md) |
| Bundled PostgreSQL build rationale | [docs/architecture.md](docs/architecture.md) → "Bundled PostgreSQL" |
| Bundled Go toolchain rationale (version pinning, GOTOOLCHAIN, golangci-lint) | [docs/architecture.md](docs/architecture.md) → "Bundled Go toolchain" |
| Bundled Playwright rationale (why browsers are not baked, why system chromium cannot substitute, persistent browsers cache) | [docs/architecture.md](docs/architecture.md) → "Bundled Playwright" |
| Bundled .NET SDK rationale (band pinning, env opt-outs, first-use sentinels, persistent NuGet packages) | [docs/architecture.md](docs/architecture.md) → "Bundled .NET SDK" |
| Container startup: entrypoint chain, per-agent hooks, ordering, workspace-perms healing, the mid-session pnpm/shadow wrapper, the bash/zsh split | [docs/entrypoint-and-runtime.md](docs/entrypoint-and-runtime.md) |
| The unified image spec / migration order | [docs/unified-agent-image.md](docs/unified-agent-image.md) |
| Skill refresh, ownership markers, pruning, provenance internals | [docs/skills-refresh-and-provenance.md](docs/skills-refresh-and-provenance.md) |
| Rootless Podman / nested containers / the shared image store | [docs/rootless-podman.md](docs/rootless-podman.md) · [docs/podman-shared-image-store.md](docs/podman-shared-image-store.md) |
| Adding, changing, or interpreting a smoke-test stage: what each one is for, host source vs. baked artifact, which stages need the network, the skip variables and what the partial-run banner cannot see | [docs/smoke-tests.md](docs/smoke-tests.md) |
| The agents' instruction template or a layer set's notes (what stays always loaded and what moves out), the on-demand agent reference files (`/usr/local/share/agent-reference/`), the known-limitations document and its tool-neutral convention, how a layer set contributes | README "What Belongs in the Instruction File" · [docs/agent-reference.md](docs/agent-reference.md) |
| The optional Muse Code harness: diagnosing an `unavailable` result, its settings file, headless `muse exec` pitfalls, what it reads when launched with `cm` | [docs/muse-code-notes.md](docs/muse-code-notes.md) |
| The optional Antigravity CLI peer (`agy`): what was observed signed in and signed out and what is still open, signing in from a container, how `peer-review-run` runs it and what that leaves open, what to try next, diagnosing a failed review | [docs/antigravity-notes.md](docs/antigravity-notes.md) |
| Egress exceptions in practice: reaching a tailnet forward proxy from containers, where each limit is enforced (in-container firewall, tailnet policy, proxy filter), host VPNs and Docker Desktop, Muse's proxy setting | [docs/tailnet-proxy-guide.md](docs/tailnet-proxy-guide.md) · README "Egress Firewall" |
