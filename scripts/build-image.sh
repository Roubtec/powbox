#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

TARGET="${1:-all}"
shift || true

CLAUDE_CODE_VERSION="latest"
CODEX_VERSION="latest"
# Muse Code is an opt-in harness. --muse-version sets it for one build;
# without it, resolve_muse_version (scripts/build-image-lib.sh) falls back to the
# standing POWBOX_MUSE_VERSION, then to what powbox-agent:latest was built with,
# and only then to `none` — so a wrapper that never passes the flag (agent-update
# from a shell holding stale functions, agent-full-rebuild) keeps the image's Muse.
MUSE_FLAG=""
# The Antigravity CLI (`agy`) is opt-in the same way: --agy-version, then
# POWBOX_AGY_VERSION, then the image's own label, then `none`
# (resolve_agy_version). No update check tracks it, so a newer release is
# baked only when one of the first two names it.
AGY_FLAG=""
NO_CACHE=false
PULL=false

while [ "$#" -gt 0 ]; do
	case "$1" in
	--claude-version)
		shift
		CLAUDE_CODE_VERSION="${1:?missing value for --claude-version}"
		;;
	--codex-version)
		shift
		CODEX_VERSION="${1:?missing value for --codex-version}"
		;;
	--muse-version)
		shift
		MUSE_FLAG="${1:?missing value for --muse-version}"
		;;
	--agy-version)
		shift
		AGY_FLAG="${1:?missing value for --agy-version}"
		;;
	--no-cache)
		NO_CACHE=true
		;;
	--pull)
		PULL=true
		;;
	*)
		echo "Unknown build option: $1" >&2
		exit 1
		;;
	esac
	shift
done

case "$TARGET" in
base | layers | agent | all) ;;
*)
	echo "Unknown build target: $TARGET" >&2
	exit 1
	;;
esac

# Fail fast when `docker` is a Podman shim (the agent container ships one). This
# sits AFTER argument parsing so a bad flag/target still errors normally first,
# and BEFORE any build, pull, or image-inspection side effect below. `podman
# buildx` has no `bake` subcommand, so a bake here dies with a confusing
# `unknown flag: --file`; and even a build that somehow succeeded could not be
# validated, since the running container cannot be relaunched from the image it
# just built. Full image builds are a host/CI concern. Detection is a version
# probe, not a `buildx bake` invocation, precisely to avoid surfacing that
# confusing failure. No `build-image.ps1` parity by design: the in-container
# agent path is `./build.sh`; `build.ps1` runs on the host by convention, where
# this guard is moot (real Docker) — the AGENTS.md rule covers it either way.
if docker --version 2>/dev/null | grep -qi podman; then
	cat >&2 <<'EOF'
This `docker` is backed by Podman, and `podman buildx` has no `bake` subcommand,
so a full image build here would fail. Full image builds are a host/CI concern.

Ask the user to run `./build.sh all` (or `build.ps1`) on the host, then restart
the container from the rebuilt image. Tier 1 CI also builds and smoke-tests
image-affecting PRs to main, unless the PR is labeled `non-code`.
EOF
	exit 1
fi

# shellcheck source=scripts/build-image-lib.sh
. "${ROOT_DIR}/scripts/build-image-lib.sh"

MUSE_VERSION="$(resolve_muse_version "$MUSE_FLAG" "${POWBOX_MUSE_VERSION:-}")"
if [ -z "$MUSE_FLAG" ] && [ -z "${POWBOX_MUSE_VERSION:-}" ] && [ "$MUSE_VERSION" != none ]; then
	case "$TARGET" in
	agent | all)
		echo "Muse Code: keeping MUSE_VERSION=$MUSE_VERSION from $POWBOX_AGENT_TAG (pass --muse-version none to drop it)."
		;;
	esac
fi

AGY_VERSION="$(resolve_agy_version "$AGY_FLAG" "${POWBOX_AGY_VERSION:-}")"
if [ -z "$AGY_FLAG" ] && [ -z "${POWBOX_AGY_VERSION:-}" ] && [ "$AGY_VERSION" != none ]; then
	case "$TARGET" in
	agent | all)
		echo "Antigravity CLI: keeping AGY_VERSION=$AGY_VERSION from $POWBOX_AGENT_TAG (pass --agy-version none to drop it)."
		;;
	esac
fi

# Upstream base image, parsed from the base Dockerfile's FROM so it never drifts
# from what is actually built. BASE_SOURCE_DIGEST is resolved lazily just before
# the base target is built and stamped onto the image as a label (see
# docker/base/Dockerfile) so agent-check-updates can detect a newer base.
BASE_SOURCE_IMAGE="$(sed -n 's/^FROM[[:space:]]\+\([^[:space:]]\+\).*/\1/p' "${ROOT_DIR}/docker/base/Dockerfile" | head -1)"
BASE_SOURCE_DIGEST=""

# Powbox commit that built this image, baked into the agent's top layers and the
# skill ownership marker for provenance. A `-dirty` suffix flags an uncommitted
# worktree so a stamped commit is never silently misleading. Falls back to
# "unknown" outside a git checkout.
powbox_commit() {
	local sha
	sha="$(git -C "$ROOT_DIR" rev-parse --short HEAD 2>/dev/null)" || {
		echo unknown
		return
	}
	if [ -n "$(git -C "$ROOT_DIR" status --porcelain 2>/dev/null)" ]; then
		sha="${sha}-dirty"
	fi
	echo "$sha"
}
POWBOX_COMMIT="$(powbox_commit)"

# Digest over the base layer's powbox SOURCE inputs (the base Dockerfile plus the
# files it COPYs; see scripts/base-source-digest.sh). Stamped as
# powbox.base.recipe.digest on the base image so check-updates.sh can flag a stale
# base when powbox's own base recipe changes — the powbox-source analogue of the
# existing upstream node:24-trixie-slim digest trigger. Only consumed by the base
# target. Empty on the rare failure (no sha256 tool, or the manifest is gone); an
# empty label just means check-updates cannot detect recipe staleness, never a
# false rebuild.
POWBOX_BASE_RECIPE_DIGEST="$("${ROOT_DIR}/scripts/base-source-digest.sh" 2>/dev/null || true)"

# The layer set named by .powbox-layers (empty: none, the lean image), its
# directory, which is the layers bake's whole build context, and its digest.
# Resolved for every target that builds above the base, before any fetch or
# build, so an invalid selector or a set that breaks the layer Dockerfile
# contract stops the run before it changes anything.
LAYERS_SET=""
LAYERS_DIR=""
LAYERS_DIGEST=""
if [ "$TARGET" != base ]; then
	LAYERS_SET="$("${ROOT_DIR}/scripts/layers-select.sh")" || exit 1
	if [ -n "$LAYERS_SET" ]; then
		LAYERS_DIR="docker/layers/${LAYERS_SET}"
		digest_rc=0
		LAYERS_DIGEST="$("${ROOT_DIR}/scripts/layers-digest.sh" "$LAYERS_DIR")" || digest_rc=$?
		case "$digest_rc" in
		0) ;;
		3)
			# No sha256 tool: the image can still be built, but without a digest it
			# is never judged current, and the update check cannot see set edits.
			echo "warning: the digest of layer set '${LAYERS_SET}' cannot be computed; ${POWBOX_LAYERS_TAG} will be baked on every build." >&2
			;;
		*) exit 1 ;;
		esac
	fi
fi
if [ "$TARGET" = layers ] && [ -z "$LAYERS_SET" ]; then
	echo "No layer set is selected, so there is nothing for the layers target to build." >&2
	echo "Name one in .powbox-layers (see .powbox-layers.example)." >&2
	exit 1
fi

# --- agent-skills fetch (host-side, credentials never enter the image) --------
# The Codex skill palette baked into the agent image comes ENTIRELY from
# Roubtec/agent-skills (task 015b moved the shared skills there; the forfeit
# moved the last powbox-specific ones too). We fetch that repo HERE, on the
# host — never with a `RUN git clone` inside the Dockerfile. The repo is PUBLIC
# (it started out private and was flipped in task 015e), so the clone below
# needs no credentials at all; the container-side plugin channel relies on that
# same public visibility to clone the marketplace anonymously. Fetching
# host-side into a gitignored staging dir under the build context, which the
# Dockerfile COPYs, is still what we want: the fetch runs on every AGENT build
# (never the base-only target — see the dispatch below) and records the
# resulting HEAD SHA as AGENT_SKILLS_COMMIT (stamped on the image), so a moved
# agent-skills tip is always picked up and provenanced instead of being hidden
# behind a cached `RUN git clone` layer — and no GitHub token can ever land in
# a layer or the build cache should the repo be re-privatized.
AGENT_SKILLS_REPO_URL="https://github.com/Roubtec/agent-skills.git"
AGENT_SKILLS_REF="main"
AGENT_SKILLS_STAGING="${ROOT_DIR}/.agent-skills-src"
AGENT_SKILLS_COMMIT="unknown"

fetch_agent_skills() {
	# Shallow-clone (or refresh an existing shallow clone of) agent-skills main
	# into the staging dir, then record its HEAD SHA. FAILS LOUDLY: any fetch
	# error aborts the build with a clear message rather than baking a stale or
	# empty seed dir. Called only for targets that build the agent image.
	local err="agent-skills fetch failed; cannot build the Codex skill palette.
Ensure this host can reach ${AGENT_SKILLS_REPO_URL} (${AGENT_SKILLS_REF}). The
repo is public, so the clone is anonymous and needs no GitHub auth — check the
network/proxy first (auth would only matter if the repo were re-privatized).
No image was built."

	echo "Fetching Roubtec/agent-skills (${AGENT_SKILLS_REF}) for the Codex skill bake..."
	if [ -d "$AGENT_SKILLS_STAGING/.git" ] &&
		[ "$(git -C "$AGENT_SKILLS_STAGING" config --get remote.origin.url 2>/dev/null)" = "$AGENT_SKILLS_REPO_URL" ]; then
		# Refresh the existing shallow clone to the tip of the ref, then hard-clean
		# it: reset --hard only rewinds TRACKED files, so a stray dir left in the
		# gitignored staging checkout (a local test, an interrupted manual edit)
		# would otherwise survive into codex/dev-skills/skills/ and be baked as a
		# phantom skill. `git clean -ffdx` removes every untracked/ignored path so
		# Docker consumes exactly the fetched tree. Any step failing (fetch, reset,
		# or clean) is fatal, so guard the whole sequence with an if.
		if ! { git -C "$AGENT_SKILLS_STAGING" fetch --depth 1 origin "$AGENT_SKILLS_REF" >/dev/null 2>&1 &&
			git -C "$AGENT_SKILLS_STAGING" reset --hard FETCH_HEAD >/dev/null 2>&1 &&
			git -C "$AGENT_SKILLS_STAGING" clean -ffdx >/dev/null 2>&1; }; then
			echo "$err" >&2
			exit 1
		fi
	else
		# Fresh (or mismatched) staging dir: clone shallow from scratch.
		rm -rf "$AGENT_SKILLS_STAGING"
		git clone --depth 1 --branch "$AGENT_SKILLS_REF" \
			"$AGENT_SKILLS_REPO_URL" "$AGENT_SKILLS_STAGING" >/dev/null 2>&1 || {
			echo "$err" >&2
			exit 1
		}
	fi

	AGENT_SKILLS_COMMIT="$(git -C "$AGENT_SKILLS_STAGING" rev-parse HEAD 2>/dev/null)" || {
		echo "$err" >&2
		exit 1
	}

	# The Dockerfile COPYs exactly this path; if it is missing the union bake
	# would silently produce an empty set, so fail here instead.
	if [ ! -d "$AGENT_SKILLS_STAGING/codex/dev-skills/skills" ]; then
		echo "agent-skills fetch succeeded but codex/dev-skills/skills/ is missing" >&2
		echo "at ${AGENT_SKILLS_COMMIT}; refusing to build an empty Codex skill bake." >&2
		exit 1
	fi
	# ...and it must actually hold at least one skill sub-directory. An existing
	# but EMPTY tree (an unexpected upstream prune, a bad partial fetch) would
	# otherwise pass the -d check yet bake nothing, since the Dockerfile RUN loops
	# the child dirs. Fail loudly here instead, matching the whole function's
	# no-silent-empty-seed contract.
	if [ -z "$(find "$AGENT_SKILLS_STAGING/codex/dev-skills/skills" -mindepth 1 -maxdepth 1 -type d -print -quit)" ]; then
		echo "agent-skills at ${AGENT_SKILLS_COMMIT} has an empty codex/dev-skills/skills/;" >&2
		echo "refusing to build an empty Codex skill bake." >&2
		exit 1
	fi
	# The agent image also bakes these helpers straight from this clone (their
	# single source of truth — powbox keeps no in-tree copy). The Dockerfile COPYs
	# exactly these paths; a missing file would otherwise fail the build with a
	# cryptic BuildKit cache-key error, so check each here loudly. A tip predating
	# the commit that added one is the realistic case, and it must name the file.
	local helper
	for helper in gh-review-threads dc-enter dc-remove; do
		if [ ! -f "$AGENT_SKILLS_STAGING/plugins/dev-skills/bin/$helper" ] || [ ! -x "$AGENT_SKILLS_STAGING/plugins/dev-skills/bin/$helper" ]; then
			echo "agent-skills at ${AGENT_SKILLS_COMMIT} is missing an executable" >&2
			echo "plugins/dev-skills/bin/${helper}; refusing to build without the baked helper." >&2
			exit 1
		fi
	done
	echo "agent-skills at ${AGENT_SKILLS_COMMIT}"
}

# The agent image bakes .powbox-staging/agent.md.tmpl for both agents: the core
# instruction template plus the selected layer set's agent-notes.md (see
# scripts/stage-agent-template.sh). Staged before every agent bake, so it
# always describes the set this run builds on, and never for the base or
# layers targets, which do not read it.
stage_agent_template() {
	echo "Staging the agent instruction template (layer set: ${LAYERS_SET:-none})..."
	"${ROOT_DIR}/scripts/stage-agent-template.sh" "$LAYERS_SET" "$ROOT_DIR"
	# The on-demand reference directory, staged under the same rules
	# (docs/agent-reference.md).
	"${ROOT_DIR}/scripts/stage-agent-reference.sh" "$LAYERS_SET" "$ROOT_DIR"
}

# Values the bake steps below fill in for the agent and layers targets.
# BASE_IMAGE is the agent's parent: the base, or the layer-set image when a set
# is selected.
BASE_IMAGE="$POWBOX_BASE_TAG"
POWBOX_COMMIT_CODEX="$POWBOX_COMMIT"
POWBOX_COMMIT_BASE="unknown"
POWBOX_PARENT_SIGNATURE=""
POWBOX_LAYERS_BASE_ID=""

registry_base_digest() {
	docker buildx imagetools inspect "$BASE_SOURCE_IMAGE" --format '{{.Manifest.Digest}}' 2>/dev/null || true
}

local_base_digest() {
	# Must return empty -- never fail -- when the image is absent (fresh host
	# that has not pulled the upstream base yet): under set -euo pipefail a
	# failing `docker image inspect` would otherwise abort the whole script
	# with no output. The caller falls back to registry_base_digest.
	docker image inspect "$BASE_SOURCE_IMAGE" --format '{{range .RepoDigests}}{{println .}}{{end}}' 2>/dev/null |
		sed -n 's/.*@\(sha256:[0-9a-f]\{64\}\).*/\1/p' | head -1 || true
}

resolve_base_source_digest() {
	# Usage: resolve_base_source_digest <with_pull>. --pull refreshes the upstream
	# tag in the LOCAL IMAGE STORE via `docker pull`. buildx's own --pull only
	# updates BuildKit's separate build cache, leaving the `docker images` entry
	# stale; pulling into the store means this bake builds FROM the refreshed image
	# AND the next no-pull rebuild reuses it, so the stamped digest always matches
	# what we actually built from. Read it back from the store afterwards, falling
	# back to the registry digest only when the base is absent locally (e.g. the
	# pull failed offline) — buildx pulls it at bake time.
	if [ "$1" = true ]; then
		docker pull "$BASE_SOURCE_IMAGE" >/dev/null 2>&1 || true
	fi
	BASE_SOURCE_DIGEST="$(local_base_digest)"
	[ -n "$BASE_SOURCE_DIGEST" ] || BASE_SOURCE_DIGEST="$(registry_base_digest)"
}

run_bake() {
	# Usage: run_bake <with_pull> <with_no_cache> <targets...>
	local with_pull="$1"
	shift
	local with_no_cache="$1"
	shift
	local target_args=("$@")

	case " ${target_args[*]} " in
	*" base "*) resolve_base_source_digest "$with_pull" ;;
	esac

	local cmd=(docker buildx bake --file "${ROOT_DIR}/docker-bake.hcl")

	# No --pull here: resolve_base_source_digest already pulled the upstream base
	# into the local image store when --pull was requested, and this bake builds
	# FROM that store image. A bake --pull would re-resolve from the registry into
	# BuildKit's cache instead, re-introducing the store/cache split.
	if [ "$with_no_cache" = true ]; then
		cmd+=(--no-cache)
	fi

	cmd+=("${target_args[@]}")

	local env_args=(
		BASE_IMAGE="$BASE_IMAGE"
		CLAUDE_CODE_VERSION="$CLAUDE_CODE_VERSION"
		CODEX_VERSION="$CODEX_VERSION"
		MUSE_VERSION="$MUSE_VERSION"
		AGY_VERSION="$AGY_VERSION"
		BASE_SOURCE_IMAGE="$BASE_SOURCE_IMAGE"
		BASE_SOURCE_DIGEST="$BASE_SOURCE_DIGEST"
		POWBOX_BASE_RECIPE_DIGEST="$POWBOX_BASE_RECIPE_DIGEST"
		POWBOX_COMMIT="$POWBOX_COMMIT"
		POWBOX_COMMIT_CODEX="$POWBOX_COMMIT_CODEX"
		POWBOX_COMMIT_BASE="$POWBOX_COMMIT_BASE"
		POWBOX_PARENT_SIGNATURE="$POWBOX_PARENT_SIGNATURE"
		AGENT_SKILLS_COMMIT="$AGENT_SKILLS_COMMIT"
	)
	if [ -n "$LAYERS_SET" ]; then
		env_args+=(
			POWBOX_LAYERS_DIR="$LAYERS_DIR"
			POWBOX_LAYERS_SET="$LAYERS_SET"
			POWBOX_LAYERS_DIGEST="$LAYERS_DIGEST"
			POWBOX_LAYERS_BASE_ID="$POWBOX_LAYERS_BASE_ID"
		)
	fi

	echo "Running: ${env_args[*]} ${cmd[*]}"
	env "${env_args[@]}" "${cmd[@]}"
}

ensure_base_image() {
	if docker image inspect "$POWBOX_BASE_TAG" >/dev/null 2>&1; then
		return
	fi

	# Build the base image without --no-cache. That flag applies to the
	# top-layer agent build only (i.e. "don't reuse cached agent layers"). When
	# the base image is simply absent locally there is nothing to skip caching
	# for, and rebuilding it fresh unconditionally on every no-cache top-layer
	# build would be unnecessarily slow. Use `build.sh base --no-cache` if you
	# explicitly want a fresh base.
	echo "Base image $POWBOX_BASE_TAG was not found locally. Building it first."
	run_bake false false base
}

# The base step of the layers and agent targets: refresh the base under --pull,
# otherwise build it only when it is missing.
prepare_base() {
	if [ "$PULL" = true ]; then
		run_bake true false base
	else
		ensure_base_image
	fi
}

bake_layers() {
	# Usage: bake_layers <with_no_cache>
	# Records the base this bake builds FROM, read now, after the run's base
	# step, for the next run's currency test.
	POWBOX_LAYERS_BASE_ID="$(image_id "$POWBOX_BASE_TAG")"
	run_bake false "$1" layers
	# The bake labels the image with that base whatever the set built on, so
	# check its layers, and that it records no ONBUILD trigger, before anything
	# is built on it.
	local mismatch
	mismatch="$(layers_base_mismatch)"
	if [ -n "$mismatch" ]; then
		echo "error: ${mismatch}." >&2
		echo "The final stage of ${LAYERS_DIR}/Dockerfile must be built FROM \${BASE_IMAGE}." >&2
		exit 1
	fi
	mismatch="$(layers_onbuild_triggers)"
	if [ -n "$mismatch" ]; then
		echo "error: ${mismatch}." >&2
		echo "Remove every ONBUILD from ${LAYERS_DIR}/Dockerfile." >&2
		exit 1
	fi
}

# Bake the layer-set image only when it is not current for the selected set
# (see layers_stale_reason). Always from cache, like ensure_base_image: the
# agent target's --no-cache is about the agent's own layers. Tier 1's full-image
# step in .github/workflows/native-linux-build.yml matches both echo lines
# verbatim to tell a reuse from a bake, so reword them there too.
ensure_layers_image() {
	local reason
	reason="$(layers_stale_reason "$LAYERS_SET" "$LAYERS_DIGEST")"
	if [ -z "$reason" ]; then
		echo "Layer-set image $POWBOX_LAYERS_TAG is current for set '${LAYERS_SET}'; reusing it."
		return
	fi
	echo "Baking $POWBOX_LAYERS_TAG: ${reason}."
	bake_layers false
}

bake_agent() {
	# Usage: bake_agent <with_no_cache>
	# Everything read off the parent here describes the image the agent is
	# actually built FROM, so it runs after the base and layer-set steps.
	BASE_IMAGE="$POWBOX_BASE_TAG"
	if [ -n "$LAYERS_SET" ]; then
		BASE_IMAGE="$POWBOX_LAYERS_TAG"
	fi
	POWBOX_PARENT_SIGNATURE="$(parent_signature "$BASE_IMAGE")"
	POWBOX_COMMIT_CODEX="$(resolve_codex_commit "$POWBOX_COMMIT" "$CODEX_VERSION" "$POWBOX_PARENT_SIGNATURE" "$1")"
	# The agent's top metadata layer writes the base commit to its file and
	# stamps it as the agent's own label, so the two always agree. It is read off
	# the base itself, which a layer-set image is proven to be built on: a set's
	# own LABEL could override the copy the layer-set image inherits.
	POWBOX_COMMIT_BASE="$(image_label "$POWBOX_BASE_TAG" powbox.commit.base)"
	[ -n "$POWBOX_COMMIT_BASE" ] || POWBOX_COMMIT_BASE="unknown"
	run_bake false "$1" agent
}

# --pull only makes sense for the base image (whose FROM is an upstream
# registry image); it re-pulls that upstream tag into the local image store
# (see resolve_base_source_digest). The layer-set and agent images build FROM
# local images, not registry ones, so --pull on those targets refreshes the base
# first; the layer-set image is then not current (its recorded base ID no
# longer matches) and is baked again on the new base, and the agent follows it.
# Without a selected set the agent sits directly on the refreshed base.
# The agent image bakes its whole Codex skill palette from the fetched
# agent-skills clone, so fetch it before any agent bake. Done
# here (not for the base-only target) so `build.sh base` never needs network
# access to agent-skills, and so the fetch fails the build BEFORE the base build
# when it is going to fail at all.
case "$TARGET" in
all)
	fetch_agent_skills
	stage_agent_template
	run_bake "$PULL" "$NO_CACHE" base
	if [ -n "$LAYERS_SET" ]; then
		bake_layers "$NO_CACHE"
	fi
	bake_agent "$NO_CACHE"
	;;
agent)
	fetch_agent_skills
	stage_agent_template
	prepare_base
	if [ -n "$LAYERS_SET" ]; then
		ensure_layers_image
	fi
	bake_agent "$NO_CACHE"
	;;
layers)
	prepare_base
	bake_layers "$NO_CACHE"
	;;
base)
	run_bake "$PULL" "$NO_CACHE" base
	;;
esac
