# Unified agent image: both Claude Code and Codex are installed in one image.
# Which one runs is chosen at container start via PRIMARY_AGENT; the other stays
# installed and seeded so either agent can invoke the other in-container (e.g.
# delegated reviews) without Docker-in-Docker. See docs/unified-agent-image.md.
#
# Layer order is deliberate. Codex (updated less often, smaller) is installed
# BELOW Claude (updated most often, larger). Bumping CLAUDE_CODE_VERSION then
# busts only the Claude layer plus the cheap asset/metadata/entrypoint layers
# above it, so the common case reuses the Codex and stable shared-linter
# layers below it while pulling Claude plus the changed cheap upper layers.
# Bumping CODEX_VERSION rebuilds the stable shared-linter layers and Claude
# layer on top as a side effect — an accepted, rarer cost. `agent-update` pins
# concrete versions per agent binary so Docker rebuilds the minimum set of
# layers for those updates.
#
# The parent is powbox-agent-base:latest, or powbox-agent-layers:latest when a
# layer set is selected (scripts/build-image.{sh,ps1} pass BASE_IMAGE).
ARG BASE_IMAGE=powbox-agent-base:latest

# --- Muse Code fetch stage (opt-in third harness) -----------------------------
# Meta's Muse Code CLI is an OPTIONAL third harness: MUSE_VERSION defaults to
# `none`, which leaves /out empty so the COPY further down adds nothing and the
# image carries no `muse` at all. Opting in costs ~0.5 GB (one statically linked
# binary), which is why it is not a default. Where it is baked it is a full
# harness: launchable as the primary agent (`cm`) and callable as a peer.
#
# It is fetched in its own stage rather than in a RUN of the main chain so its
# cost is keyed on MUSE_VERSION and the base image alone: this stage's cache does
# not depend on the Codex, linter or Claude layers, so bumping either other agent
# never downloads Muse again, and bumping Muse never reinstalls them. That makes
# Muse's position in the release-cadence ordering above irrelevant (its cadence
# sits near Codex's, well under Claude's).
#
# The stage is built FROM the base image by its fixed tag, deliberately NOT from
# ${BASE_IMAGE}: that is the layer-set image when a set is selected, and a stage
# parented on it would download the binary again on every layer-set edit and on
# every switch between the lean image and a set, for a download that uses
# nothing a set adds. The base carries the curl, jq and sha256sum this needs and
# is rebuilt far less often. Both build drivers build or verify that tag before
# any agent bake, the same guarantee the layer-set image's own FROM relies on.
#
# MUSE_VERSION is `none`, `latest`, or a full release id as the channel manifest
# prints it (e.g. 1.4.18-R8587.1). `latest` is resolved here from the stable
# channel; like the other agents' `latest`, Docker then caches the result until
# the value changes or the build runs with --no-cache, so pin the full id to
# move to a specific release. The official installer is deliberately not used:
# it installs a self-updating launcher into $HOME and edits shell profiles,
# whereas the release manifest gives a versioned URL, a size and a sha256 for
# the binary itself, all verified below. No sign-in is needed for the download.
FROM powbox-agent-base:latest AS muse-fetch
ARG MUSE_VERSION=none
USER root
RUN mkdir -p /out \
    && if [ "${MUSE_VERSION}" != none ]; then \
        case "$(dpkg --print-architecture)" in \
            amd64) muse_platform=x86_linux ;; \
            arm64) muse_platform=aarch64_linux ;; \
            *) echo "no Muse Code build for architecture: $(dpkg --print-architecture)" >&2; exit 1 ;; \
        esac \
        && muse_version="${MUSE_VERSION}" \
        && if [ "$muse_version" = latest ]; then \
            muse_version="$(curl -fsSL --retry 5 --retry-delay 2 --retry-all-errors https://api.meta.ai/muse-code/channels/muse-stable | jq -er .version)"; \
        fi \
        && { printf '%s\n' "$muse_version" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+-R[0-9]+(\.[0-9]+)?$' \
            || { echo "MUSE_VERSION must be none, latest, or a full release id like 1.4.18-R8587.1 (got: $muse_version)" >&2; exit 1; }; } \
        && muse_download="https://lookaside.facebook.com/lookaside/muse/download/?channel=muse&version=${muse_version}" \
        && curl -fsSL --retry 5 --retry-delay 2 --retry-all-errors -o /tmp/muse-manifest.json "${muse_download}&file=manifest.json" \
        && muse_url="$(jq -er --arg p "$muse_platform" '.artifacts[$p].url' /tmp/muse-manifest.json)" \
        && muse_sha256="$(jq -er --arg p "$muse_platform" '.artifacts[$p].checksum' /tmp/muse-manifest.json)" \
        && [ "$(jq -er .checksum_algorithm /tmp/muse-manifest.json)" = sha256 ] \
        && case "$muse_url" in https://lookaside.facebook.com/*) ;; *) echo "unexpected Muse Code download host: $muse_url" >&2; exit 1 ;; esac \
        && curl -fsSL --retry 5 --retry-delay 2 --retry-all-errors -o /out/muse "$muse_url" \
        && echo "${muse_sha256}  /out/muse" | sha256sum -c - \
        && chmod 0755 /out/muse \
        && /out/muse --version \
        && rm /tmp/muse-manifest.json; \
    fi

# --- Antigravity CLI fetch stage (opt-in peer harness) -------------------------
# Google's Antigravity CLI (`agy`) is a second OPTIONAL harness, opt-in the same
# way and fetched in its own stage for the same reasons as Muse above:
# AGY_VERSION defaults to `none`, which leaves /out empty. Opting in costs about
# 370 MB (one dynamically linked glibc binary). Where it is baked it is a
# callable peer only: there is no launcher for it, and the entrypoint lists it
# among the peers without accepting it as PRIMARY_AGENT.
#
# AGY_VERSION is `none`, `latest`, or a release tag as GitHub lists it (e.g.
# 1.6.0; the tags carry no `v`). The binary comes from the project's GitHub
# releases rather than from Google's install script, which cannot pin a version,
# installs a self-updating launcher and edits shell profiles. The release's own
# metadata names the asset's sha256 digest, verified below. Upstream publishes
# almost daily, which is why nothing here follows it: `latest` is resolved once
# and Docker then caches the result until the value changes or the build runs
# with --no-cache, so name a newer tag to move to it.
FROM powbox-agent-base:latest AS agy-fetch
ARG AGY_VERSION=none
USER root
RUN mkdir -p /out \
    && if [ "${AGY_VERSION}" != none ]; then \
        case "$(dpkg --print-architecture)" in \
            amd64) agy_asset=agy_cli_linux_x64.tar.gz ;; \
            arm64) agy_asset=agy_cli_linux_arm64.tar.gz ;; \
            *) echo "no Antigravity CLI build for architecture: $(dpkg --print-architecture)" >&2; exit 1 ;; \
        esac \
        && agy_releases=https://api.github.com/repos/google-antigravity/antigravity-cli/releases \
        && if [ "${AGY_VERSION}" = latest ]; then \
            agy_release="${agy_releases}/latest"; \
        else \
            { printf '%s\n' "${AGY_VERSION}" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$' \
                || { echo "AGY_VERSION must be none, latest, or a release tag like 1.6.0 (got: ${AGY_VERSION})" >&2; exit 1; }; } \
            && agy_release="${agy_releases}/tags/${AGY_VERSION}"; \
        fi \
        && curl -fsSL --retry 5 --retry-delay 2 --retry-all-errors -H 'Accept: application/vnd.github+json' -o /tmp/agy-release.json "$agy_release" \
        && agy_url="$(jq -er --arg a "$agy_asset" '.assets[] | select(.name == $a) | .browser_download_url' /tmp/agy-release.json)" \
        && agy_sha256="$(jq -er --arg a "$agy_asset" '.assets[] | select(.name == $a) | .digest | select(startswith("sha256:")) | ltrimstr("sha256:")' /tmp/agy-release.json)" \
        && case "$agy_url" in https://github.com/google-antigravity/antigravity-cli/releases/download/*) ;; *) echo "unexpected Antigravity CLI download URL: $agy_url" >&2; exit 1 ;; esac \
        && curl -fsSL --retry 5 --retry-delay 2 --retry-all-errors -o /tmp/agy.tar.gz "$agy_url" \
        && echo "${agy_sha256}  /tmp/agy.tar.gz" | sha256sum -c - \
        && tar -xzf /tmp/agy.tar.gz -C /tmp antigravity \
        && install -m 0755 /tmp/antigravity /out/agy \
        && AGY_CLI_DISABLE_AUTO_UPDATE=true /out/agy --version \
        && rm /tmp/agy-release.json /tmp/agy.tar.gz /tmp/antigravity; \
    fi

FROM ${BASE_IMAGE}

# --- Codex (lower layer: updated less often) ---------------------------------
ARG CODEX_VERSION=latest
ENV CODEX_CONFIG_DIR=/home/node/.codex
USER root
# The npm package is only a JS launcher; the real binary ships as a per-platform
# optionalDependency (@openai/codex-linux-<arch>, ~450 MB unpacked). npm treats
# a failed fetch of an OPTIONAL dependency as non-fatal: it silently drops the
# platform package, exits 0, and the layer ships a codex that dies with "Missing
# optional dependency @openai/codex-linux-x64". Probe it with `codex --version`,
# reinstall once (the failure is a transient download error), and fail the
# build if it is still missing rather than cache a broken layer.
RUN npm install -g @openai/codex@${CODEX_VERSION} \
    && { codex --version >/dev/null 2>&1 \
        || { echo "codex platform binary missing after install; retrying once" >&2 \
            && npm install -g @openai/codex@${CODEX_VERSION} \
            && codex --version >/dev/null; }; }
USER node

# --- Shared linters (stable layers between the agent installs) ---------------
# Keep these above Codex so its cache parent remains this image's parent (the
# base or the layer-set image); the provenance resolver deliberately models that
# exact parent plus CODEX_VERSION.
# actionlint follows upstream releases. Fetch its static Linux tarball directly
# from GitHub and verify the per-architecture SHA256 published in the release's
# actionlint_<version>_checksums.txt before extracting anything onto PATH. Bump
# the version, both checksums, the tooling-table row
# (docker/shared/agent-reference/tooling.md), and the exact Bash and PowerShell
# Stage 1 smoke assertions together.
USER root
RUN ACTIONLINT_VERSION=1.7.12 \
    && arch="$(dpkg --print-architecture)" \
    && case "$arch" in \
        amd64) actionlint_sha256=8aca8db96f1b94770f1b0d72b6dddcb1ebb8123cb3712530b08cc387b349a3d8 ;; \
        arm64) actionlint_sha256=325e971b6ba9bfa504672e29be93c24981eeb1c07576d730e9f7c8805afff0c6 ;; \
        *) echo "no pinned actionlint checksum for architecture: $arch" >&2; exit 1 ;; \
    esac \
    && curl -fsSL --retry 5 --retry-delay 2 --retry-all-errors --http1.1 -o /tmp/actionlint.tar.gz \
        "https://github.com/rhysd/actionlint/releases/download/v${ACTIONLINT_VERSION}/actionlint_${ACTIONLINT_VERSION}_linux_${arch}.tar.gz" \
    && echo "${actionlint_sha256}  /tmp/actionlint.tar.gz" | sha256sum -c - \
    && tar -C /usr/local/bin --no-same-owner -xzf /tmp/actionlint.tar.gz actionlint \
    && chmod 0755 /usr/local/bin/actionlint \
    && rm /tmp/actionlint.tar.gz

# ShellCheck is pinned to the version the `ubuntu-latest` runner image ships
# (Tier 0 uses that image's shellcheck), not to upstream, so a clean local pass
# predicts a clean Tier 0 shellcheck step; move it when that image moves
# (actions/runner-images lists it). Debian trixie's apt package lags at 0.10.0,
# which misses checks such as SC2329. Fetch the statically
# linked release tarball and verify the per-architecture SHA256 (the digests
# GitHub lists on the v0.11.0 release assets) before extracting only the binary.
# Bump the version, both checksums, the tooling-table row
# (docker/shared/agent-reference/tooling.md), and the exact Bash and PowerShell
# Stage 1 smoke assertions together.
RUN SHELLCHECK_VERSION=0.11.0 \
    && case "$(dpkg --print-architecture)" in \
        amd64) shellcheck_arch=x86_64 \
               shellcheck_sha256=8c3be12b05d5c177a04c29e3c78ce89ac86f1595681cab149b65b97c4e227198 ;; \
        arm64) shellcheck_arch=aarch64 \
               shellcheck_sha256=12b331c1d2db6b9eb13cfca64306b1b157a86eb69db83023e261eaa7e7c14588 ;; \
        *) echo "no pinned ShellCheck checksum for architecture: $(dpkg --print-architecture)" >&2; exit 1 ;; \
    esac \
    && curl -fsSL --retry 5 --retry-delay 2 --retry-all-errors --http1.1 -o /tmp/shellcheck.tar.xz \
        "https://github.com/koalaman/shellcheck/releases/download/v${SHELLCHECK_VERSION}/shellcheck-v${SHELLCHECK_VERSION}.linux.${shellcheck_arch}.tar.xz" \
    && echo "${shellcheck_sha256}  /tmp/shellcheck.tar.xz" | sha256sum -c - \
    && tar -C /usr/local/bin --strip-components=1 --no-same-owner \
        -xJf /tmp/shellcheck.tar.xz "shellcheck-v${SHELLCHECK_VERSION}/shellcheck" \
    && chmod 0755 /usr/local/bin/shellcheck \
    && rm /tmp/shellcheck.tar.xz

# markdownlint-cli2 follows upstream releases, pinned so the global default is
# reproducible; optional dependencies are omitted, and repository wrappers and
# CI pins remain authoritative when they require another version. Its version
# is also stated in the tooling-table row of
# docker/shared/agent-reference/tooling.md, the exact Bash and PowerShell Stage 1
# smoke assertions (commands/smoke-test.{sh,ps1}) and README "House Lint and
# Format Configuration"; bump them together.
#
# wf-check uses private Acorn and acorn-walk installs that mirror the copies
# bundled in Claude Code, not upstream: the Workflow loader parses with them,
# and the native Claude executable does not expose its copies to Node. Checked
# against Claude Code 2.1.332, whose bundled parser is Acorn 8.15.x (it lacks
# the messages Acorn 8.16 added) and whose walker carries acorn-walk 8.3.5's
# missing-walker error. Check Claude Code's own copies by their behaviour, not
# by grepping version strings: the binary also embeds Bun's internal REPL
# copies (Acorn 8.16.0, acorn-walk 8.3.5 under internal/repl/), which a
# version grep finds first. Move them only when a Claude Code release moves
# its copies. The same literals sit in docker/shared/wf-check (Acorn only), the
# Bash and PowerShell Stage 1 smoke assertions, the Tier 0 wf-check step in
# .github/workflows/native-linux-ci.yml, README and docs/architecture.md.
RUN npm install -g --omit=optional markdownlint-cli2@0.24.2 \
    && npm install --prefix /usr/local/lib/wf-check --omit=dev --omit=optional --ignore-scripts acorn@8.15.0 acorn-walk@8.3.5
USER node

# --- Claude (upper layer: updated most often) --------------------------------
ARG CLAUDE_CODE_VERSION=latest
ENV CLAUDE_CONFIG_DIR=/home/node/.claude
ENV DISABLE_AUTOUPDATER=1
# Intentionally runs the remote install script without pinning a checksum.
# These images are built locally by each user as a personal harness and the
# goal is always the latest agent tooling. Pinning a concrete
# CLAUDE_CODE_VERSION (which agent-update does) gives this install layer its own
# cache key: it changes only for a Claude release, though the cheap asset,
# metadata, and entrypoint layers above it rebuild too. Downloaded to a
# file first (not `curl | bash`) so a failed download fails the build instead
# of being masked by the pipeline's exit status. --retry ... --retry-all-errors
# --http1.1 rides out the same transient HTTP/2 stream resets / CDN blips that
# flake the pinned toolchain downloads in the base image (see docker/base/Dockerfile).
RUN curl -fsSL --retry 5 --retry-delay 2 --retry-all-errors --http1.1 -o /tmp/claude-install.sh https://claude.ai/install.sh \
    && bash /tmp/claude-install.sh "${CLAUDE_CODE_VERSION}" \
    && rm /tmp/claude-install.sh
RUN rm -rf /home/node/.claude/downloads

# --- Muse Code (optional third harness; see the muse-fetch stage) ------------
# Copies nothing when MUSE_VERSION=none. --link keeps this layer independent of
# the ones under it, so a Claude or Codex bump reuses it as-is instead of
# re-materializing ~0.5 GB. The config directory is created here so the
# muse-config volume mounted over it (compose.agent.yml) starts out owned by
# node; it is created unconditionally so the mount is valid on an image built
# without Muse too. Muse keeps its login (auth.json) and settings there. Its
# data directory, ~/.local/share/muse, holds its sessions; it is created for
# the same reason, since a Muse container mounts a per-container volume over
# it (agent-muse-<container>, scripts/launch-agent.{sh,ps1}).
ARG MUSE_VERSION=none
COPY --link --from=muse-fetch /out/ /usr/local/bin/
RUN mkdir -m 700 -p /home/node/.config/muse \
    && mkdir -p /home/node/.local/share/muse

# --- Antigravity CLI (optional peer harness; see the agy-fetch stage) ---------
# The same shape as Muse: nothing is copied when AGY_VERSION=none, and --link
# keeps the layer independent of those under it. ~/.gemini is where `agy` keeps
# its sign-in, settings and conversations, and is the gemini-config volume's
# mount point, created here so the volume starts out owned by node. Background
# self-update is switched off for every session in the image: the baked binary
# is root-owned, and the image is what decides the version.
ARG AGY_VERSION=none
COPY --link --from=agy-fetch /out/ /usr/local/bin/
RUN mkdir -m 700 -p /home/node/.gemini
ENV AGY_CLI_DISABLE_AUTO_UPDATE=true

# --- Per-agent seed assets ---------------------------------------------------
# Each agent gets its own seed directory under /home/node/.agent-container/<agent>
# so the two never collide. The setup hooks read their assets from there via
# AGENT_SEED_DIR. Kept above both install layers and keyed only on file content,
# so editing skills/statusline rebuilds just this cheap layer.
# agent.md.tmpl is not docker/shared/container-agent.md.tmpl itself but the
# gitignored .powbox-staging/agent.md.tmpl, which scripts/build-image.{sh,ps1}
# compose from it plus the selected layer set's agent-notes.md
# (scripts/stage-agent-template.{sh,ps1}). These COPYs come before the
# build-epoch RUN further down (an earlier layer, under it in the stack), so
# changed notes rerun that RUN and containers re-render the instruction file
# on their next start. A standalone `docker build` without the staging step
# fails here, like the .agent-skills-src COPY below.
COPY --chown=node:node .powbox-staging/agent.md.tmpl /home/node/.agent-container/claude/agent.md.tmpl
COPY --chown=node:node docker/claude/agent-container/ /home/node/.agent-container/claude/
COPY --chown=node:node .powbox-staging/agent.md.tmpl /home/node/.agent-container/codex/agent.md.tmpl
# Muse's seed directory holds only the instruction template and the build
# stamps. It is created whether or not the opt-in binary is baked (a few
# kilobytes), so opting in later changes no layer but the binary's own;
# entrypoint-agent.sh runs the Muse hook only where `muse` is on PATH.
COPY --chown=node:node .powbox-staging/agent.md.tmpl /home/node/.agent-container/muse/agent.md.tmpl

# The Codex seed dir's skills come ENTIRELY from Roubtec/agent-skills
# (codex/dev-skills/skills/ — the shared dev-workflow skills plus the relocated
# enable-worktrees and session-learnings; powbox keeps no in-tree skills of its
# own, and Claude's skills and workflows all arrive via the dev-skills@roubtec
# plugin channel instead of the bake). The agent-skills tree is fetched
# host-side by scripts/build-image.{sh,ps1} into the gitignored
# .agent-skills-src staging dir (that repo is public, so the fetch is an
# anonymous HTTPS clone and no credential can enter the image). A standalone
# `docker build` without a populated .agent-skills-src will fail at this COPY,
# which is intentional: the documented build path is `./build.sh agent`.
COPY --chown=node:node .agent-skills-src/codex/dev-skills/skills/ /home/node/.agent-container/codex/skills/
# build-epoch is a monotonic stamp that gates instruction/skill re-seeding.
# build-commit records the powbox commit that built these top (asset/claude)
# layers; the .powbox-seeded skill marker copies it so a seeded skill can be
# traced back to its source. Referencing POWBOX_COMMIT here busts only this
# metadata layer (and the cheap entrypoint COPY above it) when the commit
# changes — the expensive Codex/linter/Claude install layers sit BELOW and are
# never affected. POWBOX_COMMIT is supplied by scripts/build-image.{sh,ps1}; the
# default keeps standalone `docker build` working.
#
# /home/node/.powbox/{base,claude,codex}.commit are the in-container provenance
# surface. base.commit is POWBOX_COMMIT_BASE, the powbox.commit.base label of
# the base image as the build script reads it, which the label block at the end
# also stamps on this image, so the two always agree; the base image carries
# its commit as a label only,
# because a file written there would give the base a new layer at every commit.
# POWBOX_COMMIT_BASE is declared here, below every install layer, so it keys
# only this metadata layer. claude.commit equals
# POWBOX_COMMIT (this top layer); codex.commit is POWBOX_COMMIT_CODEX, which the
# build script carries forward when the Codex install layer is reused so it
# reflects the commit that actually built Codex — not this build's commit. It is
# NOT stamped inside the Codex layer itself, which would bust that layer's cache.
# AGENT_SKILLS_COMMIT is the HEAD SHA of the agent-skills snapshot whose Codex
# skills were baked above; /home/node/.powbox/agent-skills.commit is its
# in-container provenance surface (read by powbox-provenance), so a container can
# tell which snapshot it carries. Recorded in this cheap metadata layer, never
# stamped inside the Codex install layer (which would bust its cache).
ARG POWBOX_COMMIT=unknown
ARG POWBOX_COMMIT_CODEX=unknown
ARG POWBOX_COMMIT_BASE=unknown
ARG AGENT_SKILLS_COMMIT=unknown
RUN date +%s%N | tee /home/node/.agent-container/claude/build-epoch /home/node/.agent-container/codex/build-epoch /home/node/.agent-container/muse/build-epoch >/dev/null \
    && printf '%s\n' "${POWBOX_COMMIT}" | tee /home/node/.agent-container/claude/build-commit /home/node/.agent-container/codex/build-commit /home/node/.agent-container/muse/build-commit >/dev/null \
    && mkdir -p /home/node/.powbox \
    && printf '%s\n' "${POWBOX_COMMIT_BASE}" > /home/node/.powbox/base.commit \
    && printf '%s\n' "${POWBOX_COMMIT}" > /home/node/.powbox/claude.commit \
    && printf '%s\n' "${POWBOX_COMMIT_CODEX}" > /home/node/.powbox/codex.commit \
    && printf '%s\n' "${AGENT_SKILLS_COMMIT}" > /home/node/.powbox/agent-skills.commit

# --- On-demand agent reference -----------------------------------------------
# Read straight from the image by both agents, never seeded into a config
# volume, so it describes the image the session runs in (docs/agent-reference.md).
# Staged host-side from docker/shared/agent-reference/ plus the selected layer
# set's agent-reference/ by scripts/stage-agent-reference.{sh,ps1}, which also
# fixes the modes; no --chown, so the files stay root-owned. It comes after the
# build-epoch RUN (above it in the stack), so a changed reference file
# re-renders no instruction file.
COPY .powbox-staging/agent-reference/ /usr/local/share/agent-reference/
# The known-limitations convention (docs/agent-reference.md) has a reader find
# the document through this variable, so the image names its own here. An
# image ENV reaches the entrypoint, the agent it execs, the peer that agent
# starts and every shell under them. Pinned by a Stage 1 smoke probe and by
# scripts/test-agent-instructions.sh.
ENV AGENT_KNOWN_LIMITATIONS=/usr/local/share/agent-reference/known-limitations.md

# --- Entrypoint, setup hooks, and worktree helpers ---------------------------
# The unified entrypoint seeds every agent at startup, then execs the primary.
# Each agent's hook is baked here so editing a hook rebuilds only this layer.
# The wt-* worktree helpers (plus the gitcat cross-branch reader,
# peer-review-run bidirectional peer-review runner, and wf-check/wf-status
# workflow debugging helpers) are baked here too — not in the base image —
# because they evolve in lockstep with the
# agent-layer assets that reference them (the worktree-running skills and the
# dev-skills wf-* workflows, both sourced from Roubtec/agent-skills). Keeping
# them in this layer
# means the documented `agent-update` / `build.sh agent` path (which reuses an
# existing base image unless --pull) refreshes the helpers along with the
# skills/workflows, instead of leaving stale /usr/local/bin copies behind a base
# that was not rebuilt.
COPY --chmod=755 \
    docker/shared/entrypoint-agent.sh \
    docker/shared/entrypoint-claude-hook.sh \
    docker/shared/entrypoint-codex-hook.sh \
    docker/shared/entrypoint-muse-hook.sh \
    docker/shared/seed-skills.sh \
    docker/shared/seed-claude-plugins.sh \
    docker/shared/sync-codex-skills.sh \
    docker/shared/powbox-provenance \
    docker/shared/gitcat \
    docker/shared/peer-review-run \
    docker/shared/wf-check \
    docker/shared/wf-status \
    docker/shared/wt-common.sh \
    docker/shared/wt-bootstrap \
    docker/shared/wt-enter \
    docker/shared/wt-remove \
    /usr/local/bin/

# Claude Code takes Docker Desktop's WSL2 kernel for WSL and then reads Windows
# admin policy by running this hard-coded reg.exe path; with nothing there the
# read goes unanswered and the rm waiver entrypoint-agent.sh exports stays inert.
# The stub answers "no policy" (README "`rm` prompts under bypass mode"). No
# --chown: it and the directories COPY creates for it stay root-owned, so node
# cannot replace the answer. A real mount at /mnt/c hides it.
COPY --chmod=755 docker/shared/wsl-reg-stub.sh /mnt/c/Windows/System32/reg.exe

# The helpers below are NOT kept in-tree: the dev-skills plugin ships the same
# files to non-powbox users, so agent-skills is their single source of truth and
# the COPY below takes them from the staging clone that feeds the Codex palette
# above. Powbox carries exactly one copy of each, refreshed whenever that clone
# is re-fetched — which is every agent build, since the builders fetch a moving
# ref. .dockerignore re-includes exactly these paths from the otherwise-excluded
# tree, and both build drivers refuse to build when one is missing (so a staging
# snapshot predating a helper fails by name rather than as a cryptic BuildKit
# cache-key error here).
#   - gh-review-threads: the concurrency-safe PR review-thread fetcher.
#   - dc-enter / dc-remove: the disposable-clone pair. Baking them serves the
#     CODEX flavor, whose palette is seeded from .agent-skills-src/codex/… and
#     carries no bin/; a Claude container may resolve the plugin's own copy on
#     PATH first, which tracks the same upstream file and can only be staler,
#     never divergent. Both halves are baked deliberately: dc-remove is how a
#     slug is freed, and shipping the creator without the reaper would leave
#     agents to `rm -rf` the path themselves — the exact class of command the
#     pair exists to keep them away from.
# scripts/check-exec-bits.sh has nothing to assert about any of these: they are
# not tracked in this repo, and --chmod=755 sets the bit at COPY time.
COPY --chmod=755 .agent-skills-src/plugins/dev-skills/bin/gh-review-threads \
    .agent-skills-src/plugins/dev-skills/bin/dc-enter \
    .agent-skills-src/plugins/dev-skills/bin/dc-remove \
    /usr/local/bin/

# --- Provenance labels -------------------------------------------------------
# Host-side introspection surface (docker image inspect / docker inspect). The
# base commit is restamped from POWBOX_COMMIT_BASE rather than inherited, since
# a layer set's own LABEL could override the inherited copy; with a layer set
# selected the powbox.layers.* and powbox.commit.layers labels
# are inherited from the layer-set image. powbox.parent.signature describes the
# image this one was built FROM, the Codex install layer's parent (its layer
# chain plus the environment, SHELL, WORKDIR and USER a RUN inherits): the build
# script compares it against the next build's parent to tell whether that layer
# will be reused (same parent signature AND same Codex version) and thus whether
# to carry its commit forward. powbox.muse.launchable is static: it says this
# image's entrypoint can run Muse as the primary agent, which powbox.muse.version
# cannot, because images built before `cm` carry that label too; the launcher
# refuses `cm` without it. Declared last so they only rebuild this trivial
# metadata layer.
ARG POWBOX_PARENT_SIGNATURE=""
LABEL powbox.commit.base="${POWBOX_COMMIT_BASE}" \
      powbox.commit.claude="${POWBOX_COMMIT}" \
      powbox.commit.codex="${POWBOX_COMMIT_CODEX}" \
      powbox.parent.signature="${POWBOX_PARENT_SIGNATURE}" \
      powbox.codex.version="${CODEX_VERSION}" \
      powbox.claude.version="${CLAUDE_CODE_VERSION}" \
      powbox.muse.version="${MUSE_VERSION}" \
      powbox.muse.launchable="1" \
      powbox.agy.version="${AGY_VERSION}" \
      powbox.agent-skills.commit="${AGENT_SKILLS_COMMIT}"

ENTRYPOINT ["/usr/local/bin/entrypoint-agent.sh"]
CMD ["claude", "--dangerously-skip-permissions"]
